-- Live refresh: the graph follows saves. Changed files are re-extracted
-- (with the full project fileset, so their imports resolve), spliced into
-- the data, and the whole graph is relinked — calls INTO changed files
-- re-resolve through a refs-based remap, since node ids embed line numbers
-- and any edit shifts them. Navigation state survives: history, trails and
-- the browser location are carried across the re-ingest.
--
-- splice() is the PURE batch core, shared by the BufWritePost single-file
-- path and the incremental open cache (cartograph.cache): one mini-extract
-- covering every changed file, one remap, one relink.
--
-- Freeze-while-staged: a pending moveset pins the graph — refreshing under
-- a staged transaction would invalidate what the user is about to apply.

local M = {}

local refs = require 'cartograph.refs'
local atr = require 'cartograph.at'
local callrec = require 'cartograph.callrec'

local function file_of(id)
    return id:match('^(.-)::') or id
end

-- callee-name lookup over a raw calls list (pre-ingest, no store indexes)
local function callee_ctx(calls)
    local by_fn = {}
    for _, c in ipairs(calls or {}) do
        if c.fn then
            by_fn[c.fn] = by_fn[c.fn] or {}
            table.insert(by_fn[c.fn], c.callee)
        end
    end
    return function (n) return by_fn[n.id] end
end

--- PURE batch splice over `data`: re-extract `rels` (changed or new
--- files), drop `deleted`, remap what survives, relink once.
--- Landings in refreshed unparsed files are evicted (cache, not state);
--- sql:: entities are always dropped for the caller's re-attach.
--- Returns stats { removed, added, remapped, relinked, remap, removed_ids }.
-- a file's INTERFACE (CART-1439): its named definitions as other files link against them — kind, name, exported,
-- arity; lines are not part of it (the refs remap absorbs a shift)
local function interface_of(nodes, rel)
    local s, n = {}, 0
    for _, x in ipairs(nodes or {}) do
        if x.file == rel and x.kind ~= 'module' and x.name then
            local k = ('%s\t%s\t%s\t%d'):format(x.kind, x.name, tostring(x.exported), #(x.params or {}))
            s[k] = (s[k] or 0) + 1
            n = n + 1
        end
    end
    return s, n
end

--- opts.incremental (CART-1439): EARLY CUTOFF — when every refreshed file's interface is unchanged (and nothing was
--- deleted, no name's uniqueness flipped, the calls are plain records), relink re-resolves only the calls of the
--- files this splice touched (ts.relink opts.only). Anything else takes the full relink. stats.path says which.
function M.splice(data, rels, deleted, opts)
    local ts = require 'cartograph.providers.treesitter'
    -- the SOURCE does the re-extraction: the filesystem provider parses
    -- files, an MCP substrate re-fetches the changed keys from its
    -- server. Everything after the mini is source-agnostic.
    local p = require('cartograph.source').provider(data)
    if rels and #rels > 0 and not (p and p.refresh_slice) then
        return nil, 'this source cannot re-extract slices — re-open cold'
    end
    local relset, del = {}, {}
    for _, f in ipairs(rels or {}) do relset[f] = true end
    for _, f in ipairs(deleted or {}) do del[f] = true end

    -- fileset = surviving project files + the refreshed ones, so imports
    -- resolve project-wide inside the mini extraction
    local fileset, seenf = {}, {}
    local function addf(f)
        if f and not seenf[f] then seenf[f] = true; fileset[#fileset + 1] = f end
    end
    for _, n in ipairs(data.nodes) do
        if n.kind == 'module' and not del[n.file] then addf(n.file) end
    end
    for _, f in ipairs(rels or {}) do addf(f) end

    -- the id pass is SKIPPED in the mini extraction and re-run below
    -- against GLOBAL lookups: a mini's own index sees one file's names,
    -- and "unique across the workspace" decided against it would silently
    -- drop the refreshed file's reads of other files' globals
    local mini = (rels and #rels > 0)
        and p.refresh_slice(data, rels, fileset)
        or { nodes = {}, edges = {}, calls = {}, stamps = {} }
    if not mini then
        return nil, 'source re-extraction failed'
    end

    -- removed = sql entities (re-derived by the caller) + every node of a
    -- refreshed or deleted file. Refreshed files drop their landings too:
    -- landings are content-keyed cache and this file's content changed.
    local removed, old_by_file = {}, {}
    -- name deltas: what this splice takes away / brings in, per class —
    -- the input to global-uniqueness reconciliation below
    local rm_fn, rm_var, ad_fn, ad_var = {}, {}, {}, {}
    for _, n in ipairs(data.nodes) do
        if n.id:sub(1, 5) == 'sql::' then
            removed[n.id] = true
        elseif relset[n.file] or del[n.file] then
            removed[n.id] = true
            if n.kind == 'function' or n.kind == 'method' then
                rm_fn[n.name] = (rm_fn[n.name] or 0) + 1
            elseif n.kind == 'var' then
                rm_var[n.name] = (rm_var[n.name] or 0) + 1
            end
            if relset[n.file] and not n.unparsed then
                old_by_file[n.file] = old_by_file[n.file] or {}
                table.insert(old_by_file[n.file], n)
            end
        end
    end
    for _, n in ipairs(mini.nodes) do
        if n.kind == 'function' or n.kind == 'method' then
            ad_fn[n.name] = (ad_fn[n.name] or 0) + 1
        elseif n.kind == 'var' then
            ad_var[n.name] = (ad_var[n.name] or 0) + 1
        end
    end

    -- remap old ids -> new ids through the reference layer: witnesses
    -- disambiguate reordered same-named siblings; renames are NOT followed
    -- here (relink rebuilds those edges by the new name honestly)
    local old_callees = callee_ctx(data.calls)
    local old_calls = data.calls -- (the list before the splice replaces it: the cutoff compares its refreshed files' shapes)
    local mini_ctx = { callees = callee_ctx(mini.calls) }
    local remap = {}
    for _, olds in pairs(old_by_file) do
        for _, n in ipairs(olds) do
            local sibs = {}
            for _, x in ipairs(olds) do
                if x.kind == n.kind and x.name == n.name then sibs[#sibs + 1] = x end
            end
            local ref = refs.of(n, sibs, old_callees(n))
            local newid, note = refs.resolve(ref, mini.nodes, mini_ctx)
            -- same-id resolutions map to themselves: an inbound edge to a
            -- node whose id survived the edit must be KEPT, not dropped
            -- (relink rebuilds ref edges but not use edges)
            if newid and not (note and note:match('^renamed')) then
                remap[n.id] = newid
            end
        end
    end

    local stats = { removed = 0, added = #mini.nodes, remapped = 0,
        remap = remap, removed_ids = removed }
    -- dirty = every file whose PERSISTED contribution this splice
    -- changes: the refreshed files themselves, plus any file whose
    -- edges/calls get remapped, reopened, relinked or reconciled. The
    -- cache trusts this account for O(diff) saves — every mutation
    -- below must report here.
    local dirty = {}
    for _, f in ipairs(rels or {}) do dirty[f] = true end

    -- a reference is GONE when its node was removed — or when its id
    -- belongs to a refreshed/deleted file whose node never made it into
    -- this graph at all (a corrupted shard skipped at load): ids are
    -- file-prefixed, so the file tells us even when the node can't
    local function gone(id)
        if removed[id] then return true end
        local f = file_of(id)
        return relset[f] or del[f] or false
    end

    -- nodes: drop the removed, append the fresh
    local nodes = {}
    for _, n in ipairs(data.nodes) do
        if removed[n.id] then
            stats.removed = stats.removed + 1
        else
            nodes[#nodes + 1] = n
        end
    end
    for _, n in ipairs(mini.nodes) do nodes[#nodes + 1] = n end
    data.nodes = nodes

    -- edges: refreshed files' outgoing come fresh (mini + relink); inbound
    -- edges remap by signature or drop (relink gives their calls another chance)
    local edges = {}
    for _, e in ipairs(data.edges) do
        if gone(e.from) then
            -- fresh outgoing replaces it
        elseif gone(e.to) then
            dirty[file_of(e.from)] = true -- remapped or dropped: either way
            local to2 = remap[e.to]       -- this from-file's shard changed
            if to2 then
                -- id remap must REBUILD, not mutate: `to` is an immutable column
                -- under the columnar edge store. Materialize an editable copy
                -- (no-op for a plain record), remap, append.
                local ne = callrec.record(e)
                ne.to = to2
                stats.remapped = stats.remapped + 1
                edges[#edges + 1] = ne
            end
        else
            edges[#edges + 1] = e
        end
    end
    for _, e in ipairs(mini.edges) do edges[#edges + 1] = e end
    data.edges = edges

    -- calls: replace the refreshed files'; other files' resolved targets
    -- remap or reopen (to = nil -> relink retries against the new node set)
    local calls = {}
    for _, c in ipairs(data.calls or {}) do
        local file = callrec.file(c)
        if not (relset[file] or del[file]) then
            local to, fn = callrec.to(c), callrec.fn(c)
            local remap_to = to and gone(to)
            local remap_fn = fn and gone(fn)
            if remap_to or remap_fn then
                -- id remap must REBUILD, not mutate: fn is an immutable column
                -- under the columnar store. Materialize an editable copy, remap
                -- on it, and let the copy replace the call in the fresh list.
                local nc = callrec.record(c)
                if remap_to then nc.to = remap[to] end
                if remap_fn then nc.fn = remap[fn] end
                dirty[file] = true
                calls[#calls + 1] = nc
            else
                calls[#calls + 1] = c
            end
        end
    end
    for _, c in ipairs(mini.calls or {}) do calls[#calls + 1] = c end
    data.calls = calls

    -- stamps follow the content they key
    data.stamps = data.stamps or {}
    for f, s in pairs(mini.stamps or {}) do data.stamps[f] = s end
    for f in pairs(del) do data.stamps[f] = nil end

    -- the unparsed roster: survivors + the mini's, deleted gone
    local un, seenu = {}, {}
    for _, f in ipairs(data.unparsed or {}) do
        if not relset[f] and not del[f] and not seenu[f] then
            seenu[f] = true; un[#un + 1] = f
        end
    end
    for _, f in ipairs(mini.unparsed or {}) do
        if not seenu[f] then seenu[f] = true; un[#un + 1] = f end
    end
    table.sort(un)
    data.unparsed = #un > 0 and un or nil

    -- ★ THE RESOLVER INPUTS FOLLOW THE FILES THEY DESCRIBE (CART-2117): extends / implements / fieldtypes / … are per
    -- file (cache.RESOLVER_INPUTS: 'rows' carry `file`, 'by_file' are keyed by it). They were never spliced, so an edit
    -- that added a base or renamed a field relinked against the OLD rows until a cold re-open
    for field, shape in pairs(require('cartograph.cache').RESOLVER_INPUTS) do
        if shape == 'by_file' then
            local t = data[field]
            if t then
                for f in pairs(del) do t[f] = nil end
                for _, f in ipairs(rels or {}) do t[f] = nil end
            end
            for f, v in pairs(mini[field] or {}) do
                t = data[field] or {}; data[field] = t
                t[f] = v
            end
        else
            local keep = {}
            for _, r in ipairs(data[field] or {}) do
                if not (r.file and (relset[r.file] or del[r.file])) then keep[#keep + 1] = r end
            end
            for _, r in ipairs(mini[field] or {}) do keep[#keep + 1] = r end
            if data[field] or #keep > 0 then data[field] = keep end
        end
    end
    -- (the beans map rides the implements rows — java @stereotype classes, keyed by class: the slice's entries win)
    for c, v in pairs(mini.beans or {}) do
        data.beans = data.beans or {}
        data.beans[c] = v
    end

    -- the mention index follows the files it describes (the id pass
    -- below re-records the refreshed files')
    data.names = data.names or {}
    for f in pairs(del) do data.names[f] = nil end
    for _, f in ipairs(rels or {}) do data.names[f] = nil end

    -- ── global-uniqueness reconciliation ─────────────────────────────
    -- A touched name is RECONCILE-WORTHY when this splice flipped its
    -- uniqueness (0↔1 or 1↔2, either class): a new global's inbound uses
    -- must APPEAR in unchanged files; a name made ambiguous must lose
    -- the inferred links only its former uniqueness justified. The
    -- mention index says which files can possibly care; only those get
    -- their id-pass artifacts re-derived. Sources without an id pass
    -- (non-parsed substrates: a DB introspector) have none of these
    -- artifacts to reconcile — skip to relink.
    local can_idpass = p and p.idpass
    local fn_after, var_after = {}, {}
    for _, n in ipairs(data.nodes) do
        if n.kind == 'function' or n.kind == 'method' then
            fn_after[n.name] = (fn_after[n.name] or 0) + 1
        elseif n.kind == 'var' and not n.sql then
            var_after[n.name] = (var_after[n.name] or 0) + 1
        end
    end
    local worthy = {}
    local function judge(after_counts, rm, ad)
        local names = {}
        for nme in pairs(rm) do names[nme] = true end
        for nme in pairs(ad) do names[nme] = true end
        for nme in pairs(names) do
            if #nme >= 3 then
                local after = after_counts[nme] or 0
                local before = after - (ad[nme] or 0) + (rm[nme] or 0)
                if (before == 1) ~= (after == 1) then worthy[nme] = true end
            end
        end
    end
    judge(fn_after, rm_fn, ad_fn)
    judge(var_after, rm_var, ad_var)
    local candidates = {}
    if can_idpass and next(worthy) then
        for f, s in pairs(data.names) do
            for nme in pairs(worthy) do
                if s:find('\31' .. nme .. '\31', 1, true) then
                    candidates[f] = true
                    break
                end
            end
        end
    end

    -- candidates' id-pass artifacts are re-derived wholesale: drop their
    -- use edges and inferred ref pairs, reopen calls sharing a killed
    -- pair (relink re-adds those at full fidelity via c.at)
    if next(candidates) then
        for f in pairs(candidates) do dirty[f] = true end
        local cand_fns = {}
        for _, n in ipairs(data.nodes) do
            if candidates[n.file]
                and (n.kind == 'function' or n.kind == 'method') then
                cand_fns[n.id] = true
            end
        end
        local killpair, edges2 = {}, {}
        for _, e in ipairs(data.edges) do
            local drop = false
            if cand_fns[e.from] then
                if e.kind == 'use' then
                    drop = true
                elseif e.kind == 'ref' and e.inferred then
                    drop = true
                    killpair[e.from .. '\31' .. e.to] = true
                end
            elseif (e.kind == 'reg' or e.kind == 'use')
                and candidates[e.from] then
                -- module-level registration edges are id-pass artifacts
                -- too (from = the FILE, so cand_fns misses them); the pass
                -- below rebuilds them wholesale, and a surviving copy
                -- DOUBLES its occurrences (the refresh-sweep spec's find)
                --
                -- ★ `use` JOINED THIS BRANCH WITH CART-0479, and the hazard is
                -- the one the sentence above already names. A file-scope var
                -- mention now mints a use edge FROM THE FILE, which `cand_fns`
                -- (functions only) cannot see -- so refreshing a php config
                -- file would have kept the old module->var edge, the rebuilt
                -- pass would have added its occurrences again, and the write
                -- axis would have shown every file-scope assignment twice.
                -- Same class, same cure, and it is fenced by the same spec.
                drop = true
            end
            if not drop then edges2[#edges2 + 1] = e end
        end
        data.edges = edges2
        for _, c in ipairs(data.calls or {}) do
            if c.to and c.fn and killpair[c.fn .. '\31' .. c.to] then
                c.to = nil
                c.inferred = nil
            end
        end
    end

    -- ★ EARLY CUTOFF (CART-1439): the refreshed files' interfaces, old (the removed nodes) against new (the mini's)
    local cutoff = opts and opts.incremental and not next(del) and not next(candidates) and not data._callstore
    if cutoff then
        local old_nodes = {}
        for _, olds in pairs(old_by_file) do for _, x in ipairs(olds) do old_nodes[#old_nodes + 1] = x end end
        for _, f in ipairs(rels or {}) do
            local a, na = interface_of(old_nodes, f)
            local b, nb = interface_of(mini.nodes, f)
            if na ~= nb then cutoff = false; break end
            for k, c in pairs(a) do if b[k] ~= c then cutoff = false; break end end
            if not cutoff then break end
        end
    end
    stats.path = cutoff and 'cutoff' or 'full'
    -- ★ THE CALL SHAPES (CART-1439, rung 2): what registry discovery (greenspun.registries) reads of a call — callee,
    -- dynamic, method, and each argument's kind / literal / name — compared as a multiset, old against new, over the
    -- refreshed files. Unchanged (with an unchanged interface: the function-name set is the same) the discovered
    -- bindings cannot change, and refresh.relink may reuse them.
    if cutoff then
        local function shapes(list, from_data)
            local m = {}
            for _, c in ipairs(list or {}) do
                local f = callrec.file(c)
                if (not from_data) or relset[f] then
                    local parts = { tostring(callrec.callee(c)), tostring(c.dynamic), tostring(c.method) }
                    local av = require 'cartograph.argv'
                    for i = 1, av.n(c) do
                        local a = av.at(c, i)
                        parts[#parts + 1] = tostring(a.k) .. '\30' .. tostring(a.v) .. '\30' .. tostring(a.name)
                    end
                    local k = table.concat(parts, '\31')
                    m[k] = (m[k] or 0) + 1
                end
            end
            return m
        end
        local a, b = shapes(old_calls, true), shapes(mini.calls, false)
        local same = true
        for k, n in pairs(a) do if b[k] ~= n then same = false; break end end
        if same then for k, n in pairs(b) do if a[k] ~= n then same = false; break end end end
        stats.calls_same = same
    end
    local only, names
    if cutoff then
        only, names = {}, {}
        for f in pairs(dirty) do only[f] = true end
        -- the names the refreshed files define, before and after (and their tails): the calls whose refusals can
        -- name these files' ids
        local function add(n)
            if n.name then names[n.name] = true; local t = n.name:match('([%w_]+)$'); if t then names[t] = true end end
        end
        for _, olds in pairs(old_by_file) do for _, x in ipairs(olds) do add(x) end end
        for _, x in ipairs(mini.nodes) do add(x) end
    end
    stats.relinked = ts.relink(data, dirty, { only = only, names = names })

    -- the id pass at GLOBAL scope, over the refreshed files AND the
    -- reconciliation candidates (their fn extents come straight from the
    -- current nodes — no re-parse of anything but these files)
    local idfiles, franges = {}, {}
    -- ⚠ EVERY REFRESHED FILE, NOT ONLY THOSE WITH FUNCTIONS (CART-1393). The id pass gates a file itself — fn ranges
    -- OR a top-level var ("a var-only file has mentions") — exactly as the cold extract does; filtering here on fn
    -- ranges alone meant a var-only file's name set, cleared above, never came back, and `mentions` answered a false
    -- `absent` for every name in a file the tree gained since its cache.
    for _, f in ipairs(rels or {}) do
        idfiles[#idfiles + 1] = f
        franges[f] = mini.fn_ranges and mini.fn_ranges[f] or nil
    end
    for f in pairs(candidates) do franges[f] = {} end
    for _, n in ipairs(data.nodes) do
        if candidates[n.file]
            and (n.kind == 'function' or n.kind == 'method') then
            table.insert(franges[n.file], { s = atr.sl(n.range),
                e = atr.el(n.range), id = n.id })
        end
    end
    for f in pairs(candidates) do
        if #franges[f] > 0 then -- fn-less files match sequential's skip
            idfiles[#idfiles + 1] = f
        else
            franges[f] = nil
        end
    end
    if can_idpass and #idfiles > 0 then
        local L = ts.lookups(data.nodes, data.root, nil, data.edges, require('cartograph.source').transport(data))
        L.fn_ranges = franges
        -- ★ THROUGH THE GRAPH'S TRANSPORT (CART-1160): without it the id pass re-read the files from DISK, so an overlay
        -- world's `use` edges were derived from the OLD text against the NEW nodes (B.f moved to line 5, its use edge
        -- matched nothing) — and an archive-backed graph would read a path that is not on disk at all
        ts.merge_idpass(data, ts.id_pass(data.root, idfiles, L, data.abs, require('cartograph.source').transport(data)), dirty)
        -- ★ ONE REGISTRATION, ONE RECORD, HERE TOO (CART-2133): the id pass mints its `reg` copy (anchored at the CALL)
        -- AFTER relink's dedupe ran, beside the mention scan's (anchored at the ARGUMENT) that the re-extracted file
        -- carries — a refreshed `d.loose.map(chRow)` held both, where a cold extract keeps one (dedupe_reg's rule)
        ts.dedupe_reg(data.edges, dirty)
    end
    stats.reconciled = vim.tbl_count(candidates)
    stats.dirty = {}
    for f in pairs(dirty) do
        if not del[f] then stats.dirty[#stats.dirty + 1] = f end
    end
    table.sort(stats.dirty)
    return stats
end

--- Refresh one file (store-relative path). Returns stats or nil, reason.
function M.file(rel)
    return M.files({ rel }, { incremental = require('cartograph.config').incremental_refresh })
end

--- Refresh a batch of files (one splice, one relink) — the post-apply
--- path for transactions, and the single-file save path with one rel.
function M.files(rels, opts)
    local store = require 'cartograph.store'
    local data = store.data
    if not data or data.provider ~= 'treesitter' then
        return nil, 'not a live graph (dump-based — regenerate the dump instead)'
    end
    if data.partial then
        return nil, 'extraction in progress — refresh again when it completes'
            .. ' (the stale marker will say if this file needs it)'
    end
    if next(store.moveset or {}) or store.txn then
        return nil, 'staged changes pending — refresh is frozen until applied or cleared'
    end

    local stats, why = M.splice(data, rels, nil, opts)
    if not stats then return nil, why end
    local removed, remap = stats.removed_ids, stats.remap

    -- (the adapters' own changes join the O(diff) account: a module-level call link resolves gets its region edge now)
    local adapter_touched = {}
    stats.bindings_reused = M.relink(data, { reuse_bindings = stats.path == 'cutoff' and stats.calls_same,
        touched = adapter_touched }) or nil
    -- (a loader's population is a directory's contents: a file added, edited or gone there re-derives it, CART-2344)
    require('cartograph.dispatchload').refresh(data, rels)
    if next(adapter_touched) then
        local seen = {}
        for _, f in ipairs(stats.dirty or {}) do seen[f] = true end
        for f in pairs(adapter_touched) do if not seen[f] then stats.dirty[#stats.dirty + 1] = f end end
        table.sort(stats.dirty)
    end

    -- carry navigation across the re-ingest: history entries remap like
    -- everything else; an entry whose node is gone and unmappable is
    -- pruned (back() also skips dead ids defensively, for paths that
    -- can't remap — refresh.all, provider swaps)
    local function carry_stack(stack)
        local out = {}
        for _, e in ipairs(stack or {}) do
            local id = e.id
            if id and removed[id] then id = remap[id] end
            if id or not e.id then
                e.id = id
                out[#out + 1] = e
            end
        end
        return out
    end
    if store.focused and removed[store.focused] then
        store.focused = remap[store.focused]
    end
    local focused = store.focused
    local back, fwd = carry_stack(store._nav_back), carry_stack(store._nav_fwd)
    local loc = store.loc_provider and store.loc_provider.get()
    store.ingest(data, { refresh = true })
    store._nav_back, store._nav_fwd = back, fwd
    require('cartograph.toc').attach(store)
    -- the working set re-resolves through its refs (renames followed,
    -- with notes; unresolved members wait as pending)
    local ws_notes = store.ws_resolve()
    if #ws_notes > 0 then
        vim.notify('cartograph: working set — ' .. table.concat(ws_notes, '; '),
            vim.log.levels.INFO)
    end
    if focused and store.node(focused) then store.set_focus(focused) end
    if loc and store.loc_provider then
        pcall(store.loc_provider.set, loc)
    end
    return stats
end

--- The post-splice passes (all idempotent over existing edges): what a spliced graph needs re-derived before it is
--- read. ONE copy — refresh.files and an overlay world (world.edit) both run it (CART-1160).
-- the bindings a relink derived, per graph, with the store generation they stay valid at: the NEXT one — the ingest
-- that follows this relink in refresh.files. Anything else that moved the graph (another ingest, another source)
-- moves the generation further, and the memo is not used. Weak by the graph object.
local XL_MEMO = setmetatable({}, { __mode = 'k' })

--- opts.reuse_bindings (CART-1439, rung 2): the save left the refreshed files' interfaces AND their call shapes
--- unchanged (refresh.splice's stats.calls_same), so registry discovery — greenspun.registries, a whole-graph group-by
--- of every call (0.535 s of a save on our full tree) — would return what it returned last save; that answer is reused.
function M.relink(data, opts)
    local xl = require 'cartograph.xlang'
    local gen = require('cartograph.store').generation or 0
    local memo = XL_MEMO[data]
    local bindings
    local reused = false
    if opts and opts.reuse_bindings and memo and memo.gen == gen then bindings, reused = memo.bindings, true
    else bindings = xl.effective_bindings(data) end
    XL_MEMO[data] = { bindings = bindings, gen = gen + 1 }
    xl.link(data, bindings, { touched = opts and opts.touched })
    require('cartograph.sql').attach(data)
    require('cartograph.dblink').attach(data) -- session-cached db schema
    require('cartograph.django').attach(data)  -- routes/templates re-derive
    require('cartograph.symfony').attach(data)  -- yaml routes + twig re-derive
    require('cartograph.ansible').attach(data)  -- notify/handler + includes
    return reused
end

--- Full refresh: re-extract the whole root (small projects; the manual
--- escape hatch for big ones).
function M.all()
    local store = require 'cartograph.store'
    local data = store.data
    if not data or data.provider ~= 'treesitter' then
        return nil, 'not a live graph'
    end
    if next(store.moveset or {}) or store.txn then
        return nil, 'staged changes pending — refresh is frozen'
    end
    local ts = require 'cartograph.providers.treesitter'
    local fresh = ts.extract(data.root)
    require('cartograph.cache').save_bg(fresh)
    local xl = require 'cartograph.xlang'
    xl.link(fresh, xl.effective_bindings(fresh))
    require('cartograph.sql').attach(fresh)
    local back, fwd = store._nav_back, store._nav_fwd
    local loc = store.loc_provider and store.loc_provider.get()
    store.ingest(fresh)
    store._nav_back, store._nav_fwd = back or {}, fwd or {}
    require('cartograph.toc').attach(store)
    if loc and store.loc_provider then pcall(store.loc_provider.set, loc) end
    return { nodes = #fresh.nodes }
end

--- Hot-swap the CURRENT graph after an in-place EDGE mutation — a background
--- oracle (clangd/luals) upgrading ~ hypotheses to proven. Re-ingest the live
--- data carrying navigation, focus and the browser location, then redraw.
--- Nodes are unchanged (only edges), so every id stays valid. A no-op while a
--- transaction or move-set is staged (the graph must not shift underfoot).
function M.hotswap()
    local store = require 'cartograph.store'
    if not store.data or next(store.moveset or {}) or store.txn then return end
    local back, fwd = store._nav_back, store._nav_fwd
    local focused = store.focused
    local loc = store.loc_provider and store.loc_provider.get()
    store.ingest(store.data)
    store._nav_back, store._nav_fwd = back or {}, fwd or {}
    if focused and store.node(focused) then store.set_focus(focused) end
    require('cartograph.toc').attach(store)
    if loc and store.loc_provider then pcall(store.loc_provider.set, loc) end
    store.redraw() -- non-browser subscribers (live projections) see the upgrade too
end

return M
