-- Shared state store. Panes are independent widgets that subscribe here; they
-- never talk to each other. This is seam #3 (the UI contract): panes READ state,
-- interactions WRITE it. Keeping it tiny on purpose — it's what makes swappable
-- layouts possible later without touching the panes.

local tier = require 'cartograph.tier' -- canonical ladder (edge_tier index)
local transport = require 'cartograph.transport' -- single owner of the validity key (stamp)

local M = {
    data    = nil,   -- decoded dump (GraphProvider output, schema #1)
    focused = nil,   -- focused node id (drives the source pane)
    _subs   = {},    -- focus subscribers
}

--- Load a graph dump (neutral schema) from disk.
---@param path string
function M.load(path)
    local f = assert(io.open(path, 'r'), 'cartograph: cannot open ' .. path)
    local txt = f:read('a')
    f:close()
    local data = vim.json.decode(txt)
    -- a dump written before graphs declared their position base is stamped ONCE, and SAYS so (CART-2086)
    local stamped = require('cartograph.validate').stamp_base(data, 'the dump ' .. path)
    if stamped then vim.notify('cartograph: ' .. stamped, vim.log.levels.WARN) end
    -- a dump carries no file stamps; record disk state AT LOAD. Drift
    -- between dump generation and now is undetectable (the photograph's
    -- honest limitation); drift after load is caught by stale().
    if not data.stamps and data.root then
        data.stamps = {}
        local seen = {}
        for _, n in ipairs(data.nodes or {}) do
            if n.file and not seen[n.file] then
                seen[n.file] = true
                local s = transport.stamp(M.abs_in(data, n.file))
                if s then data.stamps[n.file] = s end
            end
        end
    end
    -- and no REVISION unless the dump carries one: the checkout's commit now says nothing about when the dump was made
    -- (CART-1884) — unknown, never the current HEAD
    if data.revision == nil then data.revision = false end
    return M.ingest(data)
end

-- Per-item index builders, shared by the full ingest and the incremental
-- streaming step (M.ingest_step) so the two produce identical indexes by
-- construction — the step is just these applied to the delta on top of what's
-- already built. by_id overwrites (a real module node replaces its stub);
-- by_file/calls/edges append.
-- The builders write into T (= M for the live indexes) so M.audit can derive
-- a fresh scratch bundle through the SAME code and diff it against the live
-- tables — the derive logic exists exactly once.
local function idx_node(T, n)
    T.by_id[n.id] = n
    -- NAME axis (the LSP name→node index, [[cartograph-slice-api]]): every
    -- named node, keyed by its bare name → id list (overloads/same-named
    -- locals across files legitimately collide, so it's a list). Served
    -- through Band:named so workspaceSymbol has one home, not a special.
    if n.name then
        T.by_name[n.name] = T.by_name[n.name] or {}
        table.insert(T.by_name[n.name], n.id)
    end
    -- (a node with NO file — a resource, a service, a bean keyed by class name — is indexed by id and name only: the
    -- by-file index is one locating kind among others, cut.lua's text anchors; it had raised "table index is nil")
    if n.kind ~= 'module' and n.file then
        T.by_file[n.file] = T.by_file[n.file] or {}
        table.insert(T.by_file[n.file], n)
    end
end
local function idx_call(T, c)
    if c.to then
        T.calls_to[c.to] = T.calls_to[c.to] or {}
        table.insert(T.calls_to[c.to], c)
    end
    if c.fn then
        T.calls_by_fn[c.fn] = T.calls_by_fn[c.fn] or {}
        table.insert(T.calls_by_fn[c.fn], c)
    end
    -- FILE axis (Band:calls_of): the call rows made from a file — the
    -- refresh / LSP re-extraction unit
    if c.file then
        T.calls_by_file[c.file] = T.calls_by_file[c.file] or {}
        table.insert(T.calls_by_file[c.file], c)
    end
    -- PROV axis (Band:by_prov): which resolution pass/pack landed this call —
    -- pass-value accounting without ablation ([[cartograph-provenance-surfacing]])
    if c.prov then
        T.calls_by_prov[c.prov] = T.calls_by_prov[c.prov] or {}
        table.insert(T.calls_by_prov[c.prov], c)
    end
end
local function idx_edge(T, e)
    if e.kind == 'ref' then
        -- self edges (recursion) carry occurrences only: they must not
        -- inflate usedby/uses (dead-function lint, heat, tints)
        if e.from ~= e.to then
            T.uses[e.from]   = T.uses[e.from]   or {}; table.insert(T.uses[e.from], e.to)
            T.usedby[e.to]   = T.usedby[e.to]   or {}; table.insert(T.usedby[e.to], e.from)
        end
        T.occ[e.from .. '\31' .. e.to] = e.at
        if e.inferred then T.edge_inferred[e.from .. '\31' .. e.to] = true end
        if e.tinf then T.edge_tinf[e.from .. '\31' .. e.to] = true end
        -- the FULL tier (Band:tier fidelity) — the canonical ladder name, so
        -- the store backend surfaces proven/xlang/typed/stdlib, not the old
        -- inferred/confident coarsening ([[cartograph.tier]])
        T.edge_tier[e.from .. '\31' .. e.to] = tier.of(e)
    elseif e.kind == 'import' then
        T.imports_in[e.to] = T.imports_in[e.to] or {}
        -- WHO INCLUDES ME, AND HOW (CART-0510). The inbound record is the input
        -- to a boundary summary -- k inclusion sites aggregate here -- so the
        -- per-site facts have to survive indexing or they are extracted and
        -- immediately dropped. `sideeffect` is normalized to a boolean because it
        -- is a two-state fact; once/soft/site pass through RAW because they are
        -- TRI-STATE and nil means "this language's syntax does not discriminate".
        -- (inferred / via: a HEDGED import — a loader recognised by its name, a computed path matched by its tail —
        -- and why; nothing read it, so a hedged include counted as certain everywhere, CART-2126)
        table.insert(T.imports_in[e.to], { from = e.from,
            sideeffect = e.sideeffect == true,
            once = e.once, soft = e.soft, site = e.site, lazy = e.lazy,
            inferred = e.inferred or nil, via = e.via })
        T.imports_out[e.from] = T.imports_out[e.from] or {}
        table.insert(T.imports_out[e.from], e.to)
    elseif e.kind == 'use' then
        -- rw = the write axis (1 read / 2 write / 3 both); ABSENT when the
        -- language ships no classifier — unknown, never a claimed "read"
        T.var_usedby[e.to] = T.var_usedby[e.to] or {}
        table.insert(T.var_usedby[e.to],
            { from = e.from, at = e.at or {}, rw = e.rw, gw = e.gw, gp = e.gp,
                flds = e.flds })
        T.var_uses[e.from] = T.var_uses[e.from] or {}
        table.insert(T.var_uses[e.from],
            { to = e.to, at = e.at or {}, rw = e.rw, gw = e.gw, gp = e.gp,
                flds = e.flds })
    elseif e.kind == 'reg' then
        -- a registration: the fn is kept alive by `from` (a module,
        -- dispatch table). The alibi both ways — a fn's registrants,
        -- a registrant's roster.
        T.reg_by[e.to] = T.reg_by[e.to] or {}
        table.insert(T.reg_by[e.to], { from = e.from, at = e.at or {} })
        T.registers[e.from] = T.registers[e.from] or {}
        table.insert(T.registers[e.from], e.to)
    end
end

-- reset every derived index to empty (full ingest starts here)
--- keep_ledgers: the caller is re-indexing THE SAME graph after splicing one file in
--- (the on-demand materializers), so the materialization ledgers below stay valid. It
--- is an explicit opt, not inferred from `data == M.data`, because refresh also mutates
--- the graph in place and re-ingests it — and refresh CAN remove a file, which would
--- leave a ledger entry claiming calls that are no longer there. Only a caller that
--- knows its splice was additive may keep them.
local function reset_indexes(keep_ledgers)
    M.by_id, M.by_file, M.files = {}, {}, {}
    M.by_name = {} -- NAME axis: node name -> id list (Band:named)
    M.calls_to, M.calls_by_fn = {}, {}
    M.calls_by_file, M.calls_by_prov = {}, {} -- FILE + PROV call axes
    M.uses, M.usedby, M.occ, M.edge_inferred = {}, {}, {}, {}
    M.edge_tinf = {}
    M.edge_tier = {} -- ref-edge key -> canonical tier name (Band:tier / ref_tiers)
    M.cone, M._cone_set, M._cone_files = nil, nil, nil -- ids churn on re-ingest
    M._territory = nil
    M.marks = {} -- node marks (char -> id); ids churn, so reset with the graph
    M.var_usedby, M.var_uses = {}, {}
    M.imports_in, M.imports_out = {}, {}
    M.reg_by, M.registers = {}, {}
    -- ON-DEMAND MATERIALIZATION LEDGERS: these say "file F's df/flow (or calls) are
    -- already in THIS graph", so a NEW graph invalidates them. Surviving an ingest
    -- meant opening project B silently skipped materialization for any path project A
    -- had already materialized — a same-relative-path collision that reads as "this
    -- file has no calls". Caught by demandcalls_spec's second test.
    -- But a materializer's OWN re-ingest is not a new graph, and clearing here made the
    -- ledgers un-ACCUMULATABLE: each successful materialization wiped every earlier
    -- file's entry, leaving only the one re-set afterwards (and, when the last call
    -- materialized nothing, not even that — the ledger came back EMPTY after two
    -- successful files). They are the coverage API, so under-reporting is not cosmetic:
    -- :CartographMentions publishes per-file coverage from idpass_materialized().
    if not keep_ledgers then
        M._df_materialized, M._calls_materialized, M._idpass_materialized = {}, {}, {}
    end
end

--- Build all indexes from a decoded graph (schema #1). Split out from load() so
--- it can be driven directly from in-memory graphs (tests, non-file providers).
---@param data table
-- The observed-registration join (CART-0722); see the call site in M.ingest.
-- O(annotated nodes), and only elasticsearch-scale java corpora have many.
local function apply_observed_registration(data)
    local obs = data and data.regobs
    local nodes = data and data.nodes
    if not nodes then return end
    -- DETERMINISM: many files can observe the same annotation, and `pairs` over
    -- a set is not stable across runs — a graph that differs run to run breaks
    -- the byte-parity gates. One witness is enough (a registration is a WITNESS
    -- fact: one sighting suffices), so take the lexicographically first.
    local by_anno
    for _, r in ipairs(obs or {}) do
        if r.anno and r.file then
            by_anno = by_anno or {}
            local cur = by_anno[r.anno]
            if not cur or r.file < cur then by_anno[r.anno] = r.file end
        end
    end
    for _, n in ipairs(nodes) do
        if n.annos then
            local from
            if by_anno then
                for _, name in ipairs(n.annos) do
                    local f = by_anno[name]
                    if f and (not from or f < from) then from = f end
                end
            end
            n.regfrom = from -- nil when nothing observes it: a full recompute
        end
    end
end

function M.ingest(data, opts)
    local prev_root = M.data and M.data.root -- (the working set is per root: see below)
    M.data    = data
    -- ★ THE REVISION THIS GRAPH DESCRIBES (CART-1884): the commit its root's checkout is at as the graph arrives — a
    -- cold extract, a warm cache open (the cache keeps no revision: its stamps re-extracted what changed) or a re-open.
    -- A refresh splices a file into the SAME data and keeps it; false = not a git checkout, so a re-ingest asks once.
    if data and data.revision == nil and not (opts and opts.refresh) then
        data.revision = require('cartograph.provenance').revision(data.root) or false
    end
    -- ★ RE-ADOPT WHAT `.h` MEANT WHEN THIS GRAPH WAS BUILT (CART-0410). A cache load
    -- lands here with no tree walk behind it, and every on-demand re-parse afterwards
    -- (expr/lens/optimize) asks the provider what language a path is. Without this the
    -- analysis side would answer with the process default while the graph was built
    -- with the other one — the two-answers bug this ticket exists to remove, moved to
    -- a new seam. A graph predating the field carries none, and `set_h_lang(nil)`
    -- falls back to 'c', which is what those graphs were built with.
    pcall(function ()
        require('cartograph.providers.treesitter').set_h_lang(data and data.h_lang)
    end)
    -- and the Lua dialect it was parsed under (luadialect.lua): a later re-parse of a Lua file must read `global`
    -- the way the build did. A graph predating the field carries none: the pre-5.5 default, what built it.
    pcall(function ()
        require('cartograph.luadialect').set(data and data.lua_dialect and data.lua_dialect.version)
    end)
    M.toc     = nil -- load-order manifest; cartograph.toc.attach() sets it
    M._frontier_cache = {}
    M._content_cache = {}
    M._nav_back, M._nav_fwd = {}, {}
    -- a live sample is evidence about (this graph, that moment) — any new
    -- graph state invalidates it; :CartographLive re-samples in one command
    M.live = nil
    -- staged ids belong to the previous graph; init.open refuses to swap
    -- graphs while staged, so anything left here is a ghost — drop it
    if next(M.moveset or {}) then M.clear_stage() end
    -- ★ THE WORKING SET BELONGS TO A ROOT (CART-1293): it is persisted per root (ws_file), so a set held in memory
    -- when ANOTHER root arrives is the previous project's attention. Kept, a refresh re-resolved it against the new
    -- graph, every member landed in `pending` and the pane showed another project's names as "unresolved" — the width
    -- gate's flaky 0 in the parallel suite (a spec that marked a member, a later spec that refreshed, width_spec last).
    -- The same root re-ingested (a refresh) keeps the set: members FOLLOW their ids. init.open loads the new root's own.
    local function rootkey(r) return (tostring(r or '')):gsub('/+$', '') end
    -- ★ AND SO ARE THE PREVIEW CONTEXT AND THE HIGHLIGHT (CART-2102): ranges into another project's files. Kept, the
    -- next source pane to attach rendered them against the new graph and crashed (bytecol.lua:77). A refresh of the
    -- SAME root keeps them: their node ids follow.
    if rootkey(prev_root) ~= rootkey(data and data.root) then M.context, M.highlight = nil, nil end
    if rootkey(prev_root) ~= rootkey(data and data.root) and M.workset
        and (next(M.workset.ids) or #(M.workset.pending or {}) > 0 or #(M.workset.refs or {}) > 0) then
        M.workset = { ids = {}, refs = {}, pending = {}, last = nil }
    end
    -- REENTRANCY CONTRACT: sync waits (LSP oracle, future apply) pump the
    -- event loop, so a deferred refresh can re-ingest mid-operation. Any
    -- operation spanning a wait captures M.generation before and compares
    -- after: readers re-read on mismatch, writers ABORT loudly. (The MCP
    -- wire waits fast-only and is exempt — timers can't fire there.)
    M.generation = (M.generation or 0) + 1
    reset_indexes(opts and opts.keep_ledgers)
    -- RE-INGEST SAFETY (record-fold arc): a prior ingest may have wrapped
    -- calls/nodes/edges in a columnar view (proxies), and refresh/tests re-ingest
    -- the same graph. The folds + installs assume plain record tables, so
    -- materialize any proxy list back to records first. callrec.record is
    -- representation-generic (a shallow copy for a record; callcols.record over
    -- the proxy's own schema + residual otherwise), so it dewraps call/node/edge
    -- proxies alike. The check is one rawget on the first element — free on the
    -- default (records) path.
    do
        -- record-fold PEAK arc step 2-live: the parallel parent may hand back a
        -- columnar rescols store (data._callstore) instead of call records — it
        -- never built them at the merge peak. ingest's folds (idx_call/argv/at/
        -- refused) are record-based, so materialize once HERE (outside the measured
        -- extract window). rescols.record == the records by construction (rescolacc/
        -- rescolgate). A later step columnarizes ingest itself to skip this.
        if data._callstore then
            data.calls = require('cartograph.rescols').materialize(data._callstore)
            data._callstore = nil
        end
        local callrec = require 'cartograph.callrec'
        local function dewrap(list)
            if list and list[1] and rawget(list[1], '__cc') then
                local recs = {}
                for i = 1, #list do recs[i] = callrec.record(list[i]) end
                return recs
            end
            return list
        end
        data.calls = dewrap(data.calls)
        data.nodes = dewrap(data.nodes)
        data.edges = dewrap(data.edges)
        M._callcols, M._nodecols, M._edgecols = nil, nil, nil
        data._callcols, data._nodecols, data._edgecols = nil, nil, nil
    end
    local seen = {}
    for _, n in ipairs(M.data.nodes) do
        idx_node(M, n)
        if n.file and not seen[n.file] then seen[n.file] = true; table.insert(M.files, n.file) end
    end
    table.sort(M.files)
    M._fileset = seen -- files already in M.files (an incremental step extends it)
    for _, list in pairs(M.by_file) do
        table.sort(list, function (a, b) return a.order < b.order end)
    end
    for _, c in ipairs(M.data.calls or {}) do idx_call(M, c) end
    for _, e in ipairs(M.data.edges or {}) do idx_edge(M, e) end
    -- baseline for a subsequent incremental step (see M.ingest_step)
    M._ing = { n = #M.data.nodes, c = #(M.data.calls or {}), e = #(M.data.edges or {}) }
    -- ARGV FOLD (eager-but-folded): resolution is done by now (it runs in
    -- extract, before ingest), so a.to is set — collapse the fat per-call
    -- argv/args tables into one columnar store. Every argv reader goes
    -- through the dual-mode accessor, so post-passes (xlang/sql/… re-run on
    -- the folded graph, incl. refresh's whole-graph re-attach) read columns
    -- transparently. Idempotent; refresh's fresh per-file argv re-folds.
    -- OBSERVED REGISTRATION (CART-0722). data.regobs names, per file, the
    -- annotations THIS CORPUS is seen to read reflectively in a file that also
    -- invokes reflectively; every node carries `annos`, the annotation names no
    -- supplied list claims. Where they meet, a framework in the corpus invokes
    -- the member, and `regfrom` names the file a reader can open to check it.
    --
    -- ★ HERE AND NOT AT EXTRACT, because the reader and the annotated member
    -- are in different files: no per-file hook can see both ends. ingest is the
    -- one seam a cold extract, a warm cache load and a refresh re-attach all
    -- cross, which is what keeps this from being CART-0715 again — a pass that
    -- ran on one path and went silent on the other.
    --
    -- ★ IT WRITES ITS OWN FIELD AND NEVER `registered`. `registered` has ONE
    -- producer (the spec hook) and answers one question; a second writer is how
    -- CART-0703 got a flag that meant two things. `regfrom` is DERIVED, cleared
    -- and recomputed on every ingest, so it cannot outlive the evidence — if a
    -- registrar file stops registering, the next ingest drops the alibi.
    -- Liveness reads the union (lint.reached_from_outside).
    apply_observed_registration(M.data)
    require('cartograph.argv').fold(M.data)
    -- DF-STRANGLER STEP 6: df is now a COARSE PROJECTION OF FLOW derived AT
    -- EXTRACT (treesitter extract_defs sets n.df = flow.coarse(fl) for every
    -- generic body_field lang — no separate dfreg build, the double walk
    -- retired). So ingest no longer rebuilds df; it just folds the coarse
    -- records below. (The legacy dfreg df survives only under opts.legacy_df,
    -- the dfparity oracle path, which never runs through ingest.) `defr` is
    -- gone entirely — trace + extract.plan read flow.reaching_cfg (steps 5).
    -- DF FOLD (same lifecycle): the nested per-fn statement records — the
    -- LARGEST foldable datum — collapse into one columnar store; every df
    -- reader goes through the dual-mode df.lua accessors, so views
    -- materialize raw-shaped on demand. Cache shards encoded BEFORE ingest
    -- stay raw; refresh's fresh per-file df reads raw via dual mode.
    require('cartograph.df').fold(M.data)
    -- FLOW FOLD (df-strangler step 4, same lifecycle as df): collapse the eager
    -- per-fn fine flow rows into one shape-interned columnar store; dual-mode
    -- flow.lua accessors materialize rows raw-shaped on demand. Cache shards
    -- encoded pre-ingest stay raw; refresh's fresh per-file flow reads raw. The
    -- coarse projection of this store == df (dfgate/guards parity oracle).
    require('cartograph.flow').fold(M.data)
    -- RANGE FOLD (the 128MB half): every c.at / e.at element / n.range
    -- interns BY TABLE IDENTITY into four coordinate columns (the c.at↔e.at
    -- addref aliasing folds to one index for free) and becomes an index;
    -- e.at lists mutate in place so occ references stay valid. Readers all
    -- go through at.lua's dual-mode accessors; post-fold arrivals (refresh
    -- files, oracle callers, literal highlight ranges) stay raw tables.
    require('cartograph.at').fold(M.data)
    -- REFUSED INTERNING: identical refusals (same rule/cands/n/witness)
    -- share ONE record — 8x dedup on server, shape unchanged, readers
    -- untouched. Records are immutable post-resolution (resolution clears
    -- the FIELD, never edits the record), so sharing is safe.
    require('cartograph.refused').intern(M.data)
    -- extraction-peak Stage 0: LuaJIT traces compiled DURING a big extract
    -- pin extraction-era objects as GC trace constants — measured on the
    -- server corpus: 151.9MB of dead extraction garbage held resident,
    -- 0.8MB after a flush. Traces recompile in ms; the pinned garbage
    -- never collects on its own. Small graphs skip it (nothing pinned
    -- worth the re-warm).
    -- RESIDENT COLUMNAR CALL-STORE (record-fold arc, brick 3, gated). AFTER the
    -- detail folds (argv/at/df/flow own that data now), swap the call RECORD array
    -- for callcols.view — the scalar identity/resolution fields ride u32 columns,
    -- the post-fold detail (at/argv indices) rides the residual untouched. Runs
    -- last so the columns capture the FINAL field state; rebuilds the call indexes
    -- over the stable proxies so the record tables drop. Default off.
    do
        local cfg = require 'cartograph.config'
        if cfg.callcols_store then M._install_callcols() end
        if cfg.nodecols_store then M._install_nodecols() end
        if cfg.edgecols_store then M._install_edgecols() end
    end
    -- ⚠ NOT ON A SAVE (opts.refresh, CART-1439): a refresh re-extracts one file, which pins next to nothing, yet the
    -- flush + two full collections were ~30% of a cutoff save on our full tree (636 of 2,128 samples) — and the flush
    -- threw away every compiled trace each time. The incremental GC reclaims the previous indexes on its own.
    if not (opts and opts.refresh) and #M.data.nodes > 20000 and rawget(_G, 'jit') and jit.flush then
        jit.flush()
        collectgarbage(); collectgarbage()
    end
    -- CARRY-FORWARD: keep the whole-graph self-type map this graph's resolution
    -- produced, so a later demand materialization borrows it instead of re-deriving it
    -- from a partial call set (which over-claims — see materialize_file_calls). Guarded
    -- on graph identity and on NOT being a partial graph, so it never captures the
    -- unsound answer or another corpus's.
    M.capture_selft()
    -- ★ A SKELETON GRAPH GETS ITS ADAPTERS (CART-1160 step 8): reading a detail field of an index-only node fills that
    -- node's file on demand, instead of answering an unbuilt field with nil
    if M.data.index_only then require('cartograph.adapters').install(M) end
    return M.data
end

-- Install the columnar call-store over the finalized records (brick 3). callcols
-- owns the SCALAR fields; the detail folds keep at/argv/df/flow, so the LIVE
-- schema drops the `at` range (re-folding it would drop at.fold's index) and lets
-- the post-fold detail ride the residual. Rebuilds the 4 call indexes over the
-- stable proxy rows (view.rows[i] ↔ old data.calls[i]) so the records are freed.
function M._install_callcols()
    local callcols = require 'cartograph.callcols'
    local seg = require 'cartograph.segment'
    local syn = { strs = seg.CALL_SYNTACTIC.strs, ints = seg.CALL_SYNTACTIC.ints,
        flags = seg.CALL_SYNTACTIC.flags, ranges = {} } -- detail folds own `at`
    local view = callcols.view(M.data.calls or {}, syn, seg.CALL_RESOLUTION)
    M.data.calls = view.rows
    M._callcols = view
    M.data._callcols = view -- reachable by pure data consumers (index-form reads)
    M.calls_to, M.calls_by_fn = {}, {}
    M.calls_by_file, M.calls_by_prov = {}, {}
    for _, c in ipairs(view.rows) do idx_call(M, c) end
end

-- Install the columnar NODE store (record-fold arc; the node twin of the call
-- store above). Swaps data.nodes for nodecols.view and rebuilds the node indexes
-- (by_id/by_file/by_name) over the proxies. Runs after the folds, like the call
-- install; M.files is already built from the record files (same strings) so it
-- stays valid. Default off (config.nodecols_store).
function M._install_nodecols()
    local callcols = require 'cartograph.callcols'
    local nodecols = require 'cartograph.nodecols'
    local s = nodecols.NODE_SYN
    -- at.fold already folded n.range into a numeric index by now, so DROP the
    -- range column (like _install_callcols drops `at`) — the folded index rides
    -- the residual untouched and at.lua's accessors read it there.
    local syn = { strs = s.strs, ints = s.ints, flags = s.flags, ranges = {} }
    local view = callcols.view(M.data.nodes or {}, syn, nodecols.NODE_RES)
    M.data.nodes = view.rows
    M._nodecols = view
    M.data._nodecols = view
    M.by_id, M.by_file, M.by_name = {}, {}, {}
    for _, n in ipairs(view.rows) do idx_node(M, n) end
    for _, list in pairs(M.by_file) do
        table.sort(list, function (a, b) return a.order < b.order end)
    end
end

-- Install the columnar EDGE store. Swaps data.edges for edgecols.view and rebuilds
-- every edge-derived index over the proxies. Default off (config.edgecols_store).
function M._install_edgecols()
    local edgecols = require 'cartograph.edgecols'
    local view = edgecols.view(M.data.edges or {})
    M.data.edges = view.rows
    M._edgecols = view
    M.data._edgecols = view
    M.uses, M.usedby, M.occ, M.edge_inferred = {}, {}, {}, {}
    M.edge_tinf, M.edge_tier = {}, {}
    M.var_usedby, M.var_uses = {}, {}
    M.imports_in, M.imports_out = {}, {}
    M.reg_by, M.registers = {}, {}
    for _, e in ipairs(view.rows) do idx_edge(M, e) end
end

--- ON-DEMAND DATAFLOW MATERIALIZATION ([[cartograph-thin-index]]): fill in one file's df/flow
--- from source, over the resident (index-only) def index. df/flow are LOCAL (per-function), so a
--- file's dataflow extracted alone is BYTE-FAITHFUL to a full extract's — unlike CALL
--- materialization (a whole-graph relink fixpoint that over-resolves). Re-extracts F
--- dataflow-only (defs + df/flow, NO calls/mentions/resolution) and copies raw df/flow onto the
--- resident def nodes by id. Idempotent per file; no edges added, so topology/generation are
--- untouched. Lets the analysis/refactoring verbs run at full RAW-record speed on a bounded
--- per-file working set without holding every file's df/flow resident. Returns true iff it filled.
function M.materialize_file_dataflow(rel)
    M._df_materialized = M._df_materialized or {}
    if M._df_materialized[rel] then return false end
    -- already present (full graph, or a prior fold)? then nothing to do
    for _, rn in ipairs(M.data.nodes or {}) do
        if rn.file == rel and (rn.kind == 'function' or rn.kind == 'method') then
            -- RAW reads: on a skeleton graph these fields are adapter triggers, and this IS the producer
            if rawget(rn, 'df') or rawget(rn, '_df') or rawget(rn, 'flow') or rawget(rn, '_flow') then M._df_materialized[rel] = true; return false end
            break
        end
    end
    local ts = require 'cartograph.providers.treesitter'
    local sub = ts.extract(M.data.root, { files = { rel }, fileset = { rel }, dataflow_only = true })
    local byid = {}
    for _, n in ipairs(sub.nodes or {}) do if n.df or n.flow then byid[n.id] = n end end
    for _, rn in ipairs(M.data.nodes or {}) do
        if rn.file == rel then
            local sn = byid[rn.id]
            if sn then rn.df, rn.flow = sn.df, sn.flow end
        end
    end
    M._df_materialized[rel] = true
    return true
end

--- ON-DEMAND CALL MATERIALIZATION ([[cartograph-merging-strategies]], the calls half
--- of index-and-reduce). The sibling of materialize_file_dataflow, and a strictly
--- harder problem: df/flow are LOCAL, so a file's dataflow extracted alone is
--- byte-faithful, while calls need RESOLUTION, and resolution is where cross-file
--- evidence lives.
---
--- HOW IT AVOIDS THE FILE CUT. Extracting one file alone resolves its calls against
--- an index built from that file's nodes only — the unsound horizontal slice
--- ([[cartograph-merging-strategies]] step 2: a repo-ambiguous name looks unique in
--- the slice). So the batch's cross-file hypotheses are NULLED by parallel.audit
--- (which also recomputes the global dispatch core), the raw calls are spliced into
--- the resident graph, and RELINK re-derives them against the resident def index —
--- which on the thin index is COMPLETE, since index_only carries every file's defs.
--- The only calls relink then sees are the materialized ones, so this is a scoped
--- resolve without refactoring relink's loop out from under the critical path.
---
--- WHAT STAYS UNSOUND, measured rather than guessed (tools/demandcalls.lua): ruby
--- 4139/4139 and lua 680/680 sites reproduce the full graph exactly, but rust gives
--- 8967/8971 — 4 calls that demand RESOLVES and the full graph REFUSES. Over-
--- claiming, from the one direction a partial graph should never manage.
---
--- THE CARRIER IS `resolve_self`'s POISON, and it took ruling out everything else:
--- node sets are identical (3360 = 3360, no minted nodes), every per-language fact
--- table is identical, cbarg marks are 0 in both, the id pass is irrelevant, and
--- relink is exact on a full graph (clear all 6318 rust refusals and it re-derives
--- 6318, every rule matching). Per-pass instrumentation then named it: the `self`
--- pass overrides a `vocab` refusal, and only on the demand graph. In resolve_self,
---     elseif recv then selft[cto] = false   -- untypeable receiver → hedge
--- means a call ANYWHERE with an untypeable receiver POISONS that method id, and
--- poison makes selfclass() return nil so `self.member` stays unresolved. The full
--- call set poisons `PartialErrorBuilder::push`; one file's calls do not.
---
--- SO THE DEGRADATION IS ANTI-MONOTONE: more resident calls means more poison means
--- FEWER resolutions, so the LESS you materialize the more you over-claim. That is
--- the opposite of graceful, and it is why this is a soundness limit and not a
--- quality one. It is bounded, though: all 4 land at the HEDGED (`~`, inferred) tier,
--- never as a confirmed resolution — 3 stamped prov=`self`, 1 prov=`base`.
---
--- THE FIX, now built: CARRY the whole-graph self-type map (M.selft_map / the
--- `selft_seed` resolve_self accepts) instead of re-deriving it from a partial call
--- set. Same lesson as scopes — narrow the output, never the evidence. With the map
--- carried, rust goes 8967/8971 -> 8971/8971 EXACT, and ruby/lua stay exact.
---
--- WITHOUT a carried map (a cold thin index: the map comes from resolved calls, so a
--- graph with no calls cannot derive it) this WITHDRAWS the resolutions resolve_self
--- landed, refusing them with rule `partial-callset`. Measured on rust: 60 under-
--- resolutions and no over-claims from that pass. Under-resolution is the safe
--- direction — it refuses where the whole graph might have resolved, never the
--- reverse — and one prov=`base` over-resolution remains outside this pass's reach,
--- so a cold demand graph is still not substitutable. Carried, it is.
---
--- Does NOT clear the index_only marker: one file's calls is not a call graph, and
--- whole-graph verbs must keep refusing. Idempotent per file. Returns true iff it
--- materialized.
function M.materialize_file_calls(rel)
    M._calls_materialized = M._calls_materialized or {}
    if M._calls_materialized[rel] then return false end
    -- already present (a full graph)? nothing to do
    for _, c in ipairs((M.data or {}).calls or {}) do
        local f = require('cartograph.callrec').file(c)
        if f == rel then M._calls_materialized[rel] = true; return false end
    end
    -- THE FILE'S OWN DATAFLOW FIRST, and this was a measured bug, not caution:
    -- resolution reads it. `resolve_local_callable` (the last pass, the honesty
    -- residual) refuses a callee bound to a function VALUE, and that binding lives
    -- in df/flow — which the thin index does not carry. Splicing only the calls left
    -- those refusals underived: the full graph reported `fn-value` refusals that the
    -- demand graph silently did not (measured on ruby's jdom.rb, 5 of 473 sites).
    -- Local, so it is byte-faithful, and idempotent.
    M.materialize_file_dataflow(rel)
    local ts = require 'cartograph.providers.treesitter'
    local sub = ts.extract(M.data.root, { files = { rel }, fileset = { rel },
        skip_idpass = true, packs = M.data.packs })
    -- NULL EVERY RESOLUTION THE SUB-BATCH MADE, same-file ones included. parallel.
    -- audit is the near-miss here: it keeps same-file links, which is right for a
    -- worker slice (the slice saw the whole file, and the parent's relink is the
    -- expensive part) but wrong here, because relink only reconsiders calls with NO
    -- target — so a same-file link minted against a ONE-FILE index rides through
    -- unexamined. Measured: 4 rust calls (`self.push`, `self.is_none`, `self.build`)
    -- resolved at ~ in the demand graph that the full graph REFUSES as stdlib vocab
    -- or ambiguous. Over-claiming, from the one direction a partial graph should
    -- never manage. So the sub-batch contributes SITES ONLY, and every disposition
    -- is relink's, derived against the resident (complete) def index.
    local calls = M.data.calls or {}
    local added = 0
    for _, c in ipairs(sub.calls or {}) do
        c.to, c.inferred, c.refused, c.ext = nil, nil, nil, nil
        calls[#calls + 1] = c
        added = added + 1
    end
    M.data.calls = calls
    if added > 0 then
        -- CARRY the whole-graph self-type map if one is available, so resolve_self
        -- cannot read this partial call set's missing poison as licence to type. In
        -- session first; failing that, the PERSISTED one — which is the whole reason it
        -- is persisted, since a cold thin open has no calls to derive a map from. The
        -- cache validates it against the stamp set it was derived from and returns nil
        -- if the corpus moved, so a stale map can never be seeded.
        M.resolve_resident()
        -- keep_ledgers: this splice is ADDITIVE to the graph already resident, so every
        -- earlier file's entry is still true. Without it the re-ingest cleared them and
        -- coverage could never accumulate past the current file.
        M.ingest(M.data, { keep_ledgers = true }) -- reindex over the new calls/edges
    end
    -- after the ingest, which no longer drops what earlier files recorded. Both flags
    -- are only a cache hint — the data now carries the calls and the df, so both
    -- functions' own early-outs would reach the same verdict by scanning.
    M._df_materialized[rel] = true
    M._calls_materialized[rel] = true
    return added > 0
end

--- RE-RESOLVE the resident call set, carrying the whole-graph self-type map when one is
--- available. Shared by both materializers because RESOLUTION INPUTS ARRIVE OUT OF
--- ORDER in a demand graph: the id pass mints cbarg/dispatch marks, and extract's own
--- comment says marks "are resolution INPUT and must be complete before the pass". A
--- demand session cannot make them complete first — it does not know which files are
--- coming — so any newly arrived marks must re-resolve what is already resident.
--- Measured: skipping this left 2 calls divergent with calls-then-idpass and 5 with
--- idpass-then-calls, i.e. no per-file ordering fixes it; re-resolving does.
function M.resolve_resident()
    if not (M.data and M.data.calls and #M.data.calls > 0) then return false end
    -- the map: session first, then the PERSISTED one — the whole reason it is
    -- persisted, since a cold thin open has no calls to derive a map from. The cache
    -- validates it against the stamp set it was derived from and returns nil if the
    -- corpus moved, so a stale map can never be seeded.
    local seed = M._selft_map
    if not seed and M.data.stamps then
        seed = require('cartograph.cache').load_selft(M.data.root, M.data.stamps)
        M._selft_map = seed -- reuse across this session's materializations
    end
    M.data.selft_seed = seed
    require('cartograph.providers.treesitter').relink(M.data, {})
    M.data.selft_seed = nil -- never persist a resolution input onto the graph
    if not seed then
        -- NOTHING TO CARRY: withdraw what resolve_self landed rather than ship an
        -- over-claim. Under-resolution is the safe direction — it refuses where the
        -- whole graph might have resolved, never the reverse — and the rule names the
        -- reason instead of fabricating the refusal the oracle gave.
        local withdrawn = 0
        for _, c in ipairs(M.data.calls or {}) do
            if c.prov == 'self' and c.to then
                c.to, c.inferred = nil, nil
                c.refused = { rule = 'partial-callset' }
                withdrawn = withdrawn + 1
            end
        end
        M._selft_withdrawn = (M._selft_withdrawn or 0) + withdrawn
    end
    return true
end

--- ON-DEMAND ID-PASS MATERIALIZATION ([[cartograph-merging-strategies]]). The third
--- and last artifact `index_only` defers, and the one that made a thin index diverge
--- from a full graph even after every file's calls were materialized: convergence
--- measured nodes 0 / calls 0 / edges 164, and the 164 were the ENTIRE id-pass layer —
--- 132 `use` edges and 32 `reg`, 100% of each. One skipped pass, three missing
--- artifacts: `use`/`reg` edges, the cbarg marks, and data.names (the mention index),
--- which is why :CartographMentions could not work on a thin index either.
---
--- WHY IT IS BYTE-FAITHFUL where a naive slice would not be: the id pass resolves each
--- mention against fn_unique / var_named / scopes, and those come from M.lookups over
--- the RESIDENT def index — complete on the thin index. Only `fn_ranges` is per-file,
--- and it is derived from the resident nodes. So this is a name-keyed cut, not the
--- file-keyed one that breaks uniqueness ([[cartograph-merging-strategies]] step 2).
---
--- Mirrors refresh's own call site (the standalone id_pass path) rather than inventing
--- one, including its skip of fn-less files, which the sequential path also skips.
--- Idempotent per file. Returns true iff it materialized.
---
--- WHAT THIS CLOSES AND WHAT IT DOES NOT. With calls AND the id pass materialized for
--- every file of a 20-file corpus, and the self-type map carried: nodes 0, EDGES 0 (was
--- 164), calls 3 of ~700 divergent — one target MOVE (`kw`, a module-level bare name
--- with two same-named defs in different files, landing on lua-factorio where a full
--- extract lands on ruby-rails) and two `inferred` tier flips.
---
--- That residual is ORDER-DEPENDENT: materializing in reverse file order drops the two
--- tier flips and keeps only the move. It is NOT the documented extract-vs-relink
--- asymmetry (ctx.consts) — a plain relink of the same full graph moves 0 targets and
--- flips 0 tiers. So the cause is that calls ARRIVE INCREMENTALLY and resolution is not
--- invariant to that: the likely carrier (not yet proven) is that resolution READS
--- data.edges — resolve_module_alias takes it directly — and each relink mints ref
--- edges that the next one then sees, so N relinks over a growing call set are not the
--- same as one relink over all of it. Until that is settled, a fully materialized thin
--- index is EQUIVALENT ON EDGES AND NODES and ~99.6% equivalent on call dispositions.
function M.materialize_file_idpass(rel)
    M._idpass_materialized = M._idpass_materialized or {}
    if M._idpass_materialized[rel] then return false end
    -- the provider must HAVE an id pass: a non-parsed substrate (a DB introspector, the
    -- token provider) has no identifier mentions to reduce, and caps() takes the graph
    if not M.data then return false end
    local caps = require('cartograph.source').caps(M.data)
    if not caps.idpass then return false end
    local atr = require 'cartograph.at'
    local ranges = {}
    for _, n in ipairs((M.data or {}).nodes or {}) do
        if n.file == rel and (n.kind == 'function' or n.kind == 'method') then
            -- (the columns too: the use-edge attribution is column-aware, CART-1586 / 1590 — line-only ranges here
            -- made a materialized id pass disagree with extract on every same-line callback)
            ranges[#ranges + 1] = { s = atr.sl(n.range), sc = atr.sc(n.range), e = atr.el(n.range), ec = atr.ec(n.range), id = n.id }
        end
    end
    -- an fn-less file yields nothing and is not an error: mentions are attributed to an
    -- enclosing function, so there is nowhere to hang them (the sequential path skips
    -- these identically). Mark it done so we do not re-parse it on every ask.
    if #ranges == 0 then M._idpass_materialized[rel] = true; return false end
    local ts = require 'cartograph.providers.treesitter'
    local L = ts.lookups(M.data.nodes, M.data.root, nil, M.data.edges, require('cartograph.source').transport(M.data)) -- COMPLETE: uniqueness is global
    L.fn_ranges = { [rel] = ranges }
    ts.merge_idpass(M.data, ts.id_pass(M.data.root, { rel }, L, M.data.abs, require('cartograph.source').transport(M.data)), nil)
    -- the marks this just minted are RESOLUTION INPUT, so anything already resolved was
    -- resolved without them (see resolve_resident). No-op when no calls are resident.
    M.resolve_resident()
    -- keep_ledgers: additive splice, so earlier files' entries hold (see the calls
    -- materializer — clearing here is what made coverage un-accumulatable)
    M.ingest(M.data, { keep_ledgers = true })
    M._idpass_materialized[rel] = true
    return true
end

--- Which files have had their id pass materialized. The mention index is built by this
--- pass, so on a thin index `data.names` covers only THESE files — a consumer reporting
--- "which files mention N" must disclose that, or a partial answer reads as complete.
function M.idpass_materialized()
    local out = {}
    for f in pairs(M._idpass_materialized or {}) do out[#out + 1] = f end
    table.sort(out)
    return out
end

--- THE CARRIED SELF-TYPE MAP (the poison set, [[cartograph-merging-strategies]]).
--- resolve_self reads ABSENCE as evidence twice over — an unpoisoned method id gets
--- self-typed, an untouched one gets typed lexically — so a partial call set
--- over-claims, anti-monotonically. This is the whole-graph answer, captured so a
--- demand graph can borrow it instead of re-deriving it from calls it does not have.
---
--- IT IS A CARRY-FORWARD ARTIFACT, and that bound is the honest part: the map is
--- derived from RESOLVED CALLS, so a cold thin index cannot compute it — there are no
--- calls to compute it from. It exists only once some whole-graph pass has run (a full
--- open in this session, or a persisted one later). Without it, demand materialization
--- WITHDRAWS the resolutions this pass landed rather than shipping over-claims.
---@param map table|nil  a captured map; nil to read the current one
function M.selft_map(map)
    if map ~= nil then M._selft_map = map end
    return M._selft_map
end

--- Capture the map the provider just computed, after a WHOLE-GRAPH resolution. Called
--- where a full graph is ingested; a PARTIAL (demand) run must never overwrite it with
--- its own thinner answer, which is exactly the value being guarded against.
--- The guard is the CAPABILITY predicate, so a demand session that has materialized
--- EVERY file may now contribute a map — at total coverage the call set is complete, so
--- the map is the whole-graph one, not a thinner answer. Partial coverage still refuses.
function M.capture_selft()
    if M.is_index_only() then return false end -- partial: its map is the unsound one
    local ts = package.loaded['cartograph.providers.treesitter']
    local m = ts and ts._selft
    if not m or not next(m) then return false end
    -- IDENTITY CHECK: the map must describe THIS graph. The provider is a module, so
    -- its last map may belong to another corpus opened in the same process, and a
    -- stale self-type map is worse than none — it types against foreign classes.
    if ts._selft_root ~= (M.data or {}).root then return false end
    M._selft_map = m
    return true
end

--- Which files have had their calls materialized — so a report can say "calls exist
--- for these files ONLY" instead of implying a whole call graph.
function M.calls_materialized()
    local out = {}
    for f in pairs(M._calls_materialized or {}) do out[#out + 1] = f end
    table.sort(out)
    return out
end

--- ON-DEMAND COVERAGE: how much of the thin index has been filled in, against a roster
--- it always has — index_only carries every file's DEFS, so the module nodes ARE the
--- file roster. `complete` is the honest answer to "is this a whole graph yet?".
--- Unparsed frontiers are excluded: they can never have calls materialized, so counting
--- them would make `complete` unreachable rather than merely false.
function M.coverage()
    local cm, im = M._calls_materialized or {}, M._idpass_materialized or {}
    local files, calls, idpass = 0, 0, 0
    for _, n in ipairs((M.data or {}).nodes or {}) do
        if n.kind == 'module' and not n.unparsed then
            files = files + 1
            if cm[n.file] then calls = calls + 1 end
            if im[n.file] then idpass = idpass + 1 end
        end
    end
    return { files = files, calls = calls, idpass = idpass,
        complete = files > 0 and calls == files and idpass == files }
end

--- HONESTY ([[cartograph-thin-index]]): true when the open graph cannot answer a
--- whole-graph question — defs only, no call graph / effect PDG. Whole-graph verbs
--- consult this and refuse rather than serve a degraded/empty answer. A full
--- :Cartograph open ingests fresh data → the marker is gone.
---
--- PROVENANCE vs CAPABILITY. `data.index_only` was answering both, and they diverge the
--- moment on-demand materialization exists:
---   provenance — "this graph came from the index-only front end", which stays true
---     forever and is what the CACHE must respect (a thin cache may never be served to
---     a full open, cache.lua's warm_decision; and a partial graph's self-type map must
---     not overwrite a whole one). Those read the FIELD directly and are unaffected.
---   capability — "is there a call graph here?", which is what every honesty guard
---     actually asks, and which becomes TRUE once every file's calls and id pass have
---     been materialized. Refusing then is not honesty, it is a stale marker: the graph
---     holds the same calls a full extract does.
--- So this predicate answers the CAPABILITY question. Note what it does NOT claim: a
--- fully materialized graph can still differ from a full extract in TIER, and on a
--- polyglot root in a handful of over-resolutions (tools/demandcalls.lua's monotonicity
--- ratchet holds that). That is a quality gap, not a completeness lie — the answer is no
--- longer the empty "none" the refusal exists to prevent.
function M.is_index_only()
    if not (M.data and M.data.index_only == true) then return false end
    -- computed fresh, NOT memoized on M.generation: each materializer writes its ledger
    -- entry AFTER its re-ingest has already bumped the generation, so a verdict computed
    -- inside that window pins `incomplete` at a generation that never advances again.
    -- Cost is one pass over the node list, on a path read once per verb — and it only
    -- runs at all while the marker is set, i.e. on a thin graph.
    return not M.coverage().complete
end

-- The resident TOPOLOGY view: a fold-backed Band, built lazily on first
-- query and cached until the next ingest (generation-keyed). This is rung
-- (c) — the fold becomes the resident representation consumers read
-- topology through; the wide uses/usedby/… tables stay for the detail
-- readers (at/sideeffect) until rung (d) migrates and drops them.
--
-- LAZY, WITH A WART DURING STREAMING. The intent is that ingest_step pays
-- nothing until the graph settles and a consumer asks. That holds only if no
-- consumer asks BEFORE it settles: ingest_step deliberately does not bump
-- M.generation, so the first topo() inside the streaming window builds the
-- fold from the PARTIAL graph and PINS it — nothing invalidates it until
-- on_done's authoritative full ingest bumps the generation. Every chunk that
-- lands after that first ask is invisible to the Band's topology methods
-- (callers/callees/registered/tier/…), while its identity methods, served off
-- the store, stay current. An LSP references request or a file descend
-- (panes/symbols.lua render_file) is enough to trigger the pin. A consumer
-- that must be correct mid-stream should check M.data.partial, or read
-- topology through band.from_store(M) instead. Invalidating per chunk would
-- rebuild the fold on every query in the window, so the fix is a measurement,
-- not a one-liner. (kb note: streaming-band-half-frozen)
function M.topo()
    if M._topo_gen ~= M.generation then
        M._fold = require('cartograph.fold').build(M.data)
        -- pass the store as the identity/detail handle so the resident Band
        -- answers the name/file/site axes too (topology folded, identity wide)
        M._topo = require('cartograph.band').from_fold(M._fold, M)
        M._topo_gen = M.generation
    end
    return M._topo
end

--- Repoint the store at a growing accumulator for INCREMENTAL streaming. The
--- (stub) full ingest already built the base indexes + the complete file list;
--- this just marks the baseline so ingest_step folds in only what arrives
--- after. M.files is NOT reset — steps never shrink the roster.
function M.begin_stream(acc)
    M.data = acc
    M._ing = { n = 0, c = 0, e = 0 }
    M._fileset = {}
    for _, f in ipairs(M.files) do M._fileset[f] = true end
end

--- Fold newly-arrived nodes/edges/calls into the live indexes — O(delta), not
--- a full O(graph) rebuild every update. Identical per-item logic to M.ingest,
--- so the indexes match a full ingest of the same accumulator; the final
--- on_done still does one authoritative full ingest. Does NOT bump generation
--- or reset nav (same graph, growing).
function M.ingest_step(acc)
    M.data = acc
    local ing = M._ing or { n = 0, c = 0, e = 0 }
    M._fileset = M._fileset or {}
    local dirty, newfiles = {}, false
    for i = ing.n + 1, #acc.nodes do
        local n = acc.nodes[i]
        idx_node(M, n)
        if n.kind ~= 'module' and n.file then dirty[n.file] = true end
        if n.file and not M._fileset[n.file] then -- a file not in the roster yet: add it
            M._fileset[n.file] = true
            M.files[#M.files + 1] = n.file
            newfiles = true
        end
    end
    if newfiles then table.sort(M.files) end
    for f in pairs(dirty) do
        table.sort(M.by_file[f], function (a, b) return a.order < b.order end)
    end
    for i = (ing.c or 0) + 1, #(acc.calls or {}) do idx_call(M, acc.calls[i]) end
    for i = (ing.e or 0) + 1, #(acc.edges or {}) do idx_edge(M, acc.edges[i]) end
    M._ing = { n = #acc.nodes, c = #(acc.calls or {}), e = #(acc.edges or {}) }
    return M.data
end

-- audit comparison: a list reduced to a multiset of canonical keys, so append
-- order (which in-place writers legitimately change) never false-positives
local function audit_multiset(list, keyf)
    local m = {}
    for _, v in ipairs(list or {}) do
        local k = keyf and keyf(v) or tostring(v)
        m[k] = (m[k] or 0) + 1
    end
    return m
end
local function audit_lists(out, name, live, derived, keyf)
    local keys = {}
    for k in pairs(live or {}) do keys[k] = true end
    for k in pairs(derived or {}) do keys[k] = true end
    for k in pairs(keys) do
        local a = audit_multiset((live or {})[k], keyf)
        local b = audit_multiset((derived or {})[k], keyf)
        for kk, n in pairs(a) do
            if b[kk] ~= n then
                out[#out + 1] = ('%s[%s]: live %dx %s, derived %dx')
                    :format(name, k, n, kk, b[kk] or 0)
            end
        end
        for kk, n in pairs(b) do
            if a[kk] == nil then
                out[#out + 1] = ('%s[%s]: derived %dx %s, live 0x')
                    :format(name, k, n, kk)
            end
        end
    end
end
local function audit_keyset(out, name, live, derived)
    for k in pairs(live or {}) do
        if (derived or {})[k] == nil then
            out[#out + 1] = ('%s: live has %s, a fresh derive does not'):format(name, k)
        end
    end
    for k in pairs(derived or {}) do
        if (live or {})[k] == nil then
            out[#out + 1] = ('%s: derive produces %s, live lacks it'):format(name, k)
        end
    end
end

--- Re-derive every index from M.data into a scratch bundle through the SAME
--- per-item builders and diff against the live tables — the Log/View rule made
--- executable: any in-place writer that lets a derived View drift from what a
--- full derive produces shows up as a named divergence. Order-insensitive
--- (writers may reorder lists); presence and multiplicity are the contract.
--- Returns a list of divergence strings (empty = clean); nil, why when there
--- is no graph or a streaming extraction is mid-append.
function M.audit()
    if not M.data then return nil, 'no graph' end
    if M.data.partial then return nil, 'streaming — audit after the stream settles' end
    local T = { by_id = {}, by_file = {}, by_name = {}, calls_to = {}, calls_by_fn = {},
        calls_by_file = {}, calls_by_prov = {},
        uses = {}, usedby = {}, occ = {}, edge_inferred = {}, edge_tinf = {},
        edge_tier = {},
        var_usedby = {}, var_uses = {}, imports_in = {}, imports_out = {},
        reg_by = {}, registers = {} }
    for _, n in ipairs(M.data.nodes or {}) do idx_node(T, n) end
    for _, c in ipairs(M.data.calls or {}) do idx_call(T, c) end
    for _, e in ipairs(M.data.edges or {}) do idx_edge(T, e) end
    local out = {}
    audit_keyset(out, 'by_id', M.by_id, T.by_id)
    audit_keyset(out, 'occ', M.occ, T.occ)
    audit_keyset(out, 'edge_inferred', M.edge_inferred, T.edge_inferred)
    audit_keyset(out, 'edge_tier', M.edge_tier, T.edge_tier)
    local id = function (v) return v.id end
    audit_lists(out, 'by_file', M.by_file, T.by_file, id)
    audit_lists(out, 'by_name', M.by_name, T.by_name) -- values are id strings

    audit_lists(out, 'uses', M.uses, T.uses)
    audit_lists(out, 'usedby', M.usedby, T.usedby)
    audit_lists(out, 'imports_out', M.imports_out, T.imports_out)
    audit_lists(out, 'registers', M.registers, T.registers)
    local from = function (v) return v.from end
    audit_lists(out, 'imports_in', M.imports_in, T.imports_in,
        function (v) return v.from .. (v.sideeffect and '!' or '') end)
    audit_lists(out, 'var_usedby', M.var_usedby, T.var_usedby, from)
    audit_lists(out, 'var_uses', M.var_uses, T.var_uses, function (v) return v.to end)
    audit_lists(out, 'reg_by', M.reg_by, T.reg_by, from)
    local site = function (c) return (c.file or '?') .. ':' .. tostring(c.line) end
    audit_lists(out, 'calls_to', M.calls_to, T.calls_to, site)
    audit_lists(out, 'calls_by_fn', M.calls_by_fn, T.calls_by_fn, site)
    audit_lists(out, 'calls_by_file', M.calls_by_file, T.calls_by_file, site)
    audit_lists(out, 'calls_by_prov', M.calls_by_prov, T.calls_by_prov, site)
    table.sort(out)
    return out
end

--- Classify a file's usage. Crucially separates "loaded for side effects" from
--- "truly unused" — and, within discarded requires, a module that actually DOES
--- something at load time from a pure module whose discarded require is dead.
---   'used'       a symbol in the file is referenced somewhere
---   'value'      imported and its return value is bound (symbol uses unresolved)
---   'sideeffect' discarded require(s) only, and the module has load-time effects
---   'deadimport' discarded require(s) only, but the module is pure → the require
---                is pointless (real dead code, not a benign side-effect load)
---   'entry'      nothing imports it, but it matches a configured entry-point
---                pattern — a root the runtime loads directly, not dead
---   'orphan'     nothing imports or references it, and it is NOT an entry point
--- -> true | false | 'ambiguous' (two scoped settings that cover this file disagree ABOUT IT)
function M.is_entrypoint(file)
    local function matches(pats)
        for _, pat in ipairs(pats or {}) do if file:match(pat) then return true end end
        return false
    end
    -- the entry-point patterns for THIS file: a scoped setting covering it, else the global list (config.at, CART-1120)
    local pats, prov = require('cartograph.config').at(M.abs(file), 'entrypoints')
    if prov and prov.source == 'ambiguous' then
        -- ★ the LISTS disagree; the question is whether the ANSWERS do. Agreement for this file is an answer; a real
        -- disagreement is reported as such — never an `orphan` claim built on a configuration conflict
        local first
        for _, e in ipairs(prov.entries) do
            local m = matches(e.value)
            if first == nil then first = m elseif first ~= m then return 'ambiguous' end
        end
        return first or false
    end
    return matches(pats)
end

function M.classify(file)
    -- unparsed frontiers are deliberately opaque, not orphaned
    local mod = M.by_id[file]
    if mod and mod.unparsed then return 'used' end
    -- a manifest project (WoW .toc) has exact load knowledge: listed files
    -- ARE loaded (quiet), everything else genuinely never loads
    if M.toc then
        return M.toc.index[file] and 'used' or 'orphan'
    end
    -- entry first: an unimported file matching an entry-point pattern is a
    -- runtime-loaded root, and that's its salient fact even when its globals
    -- are also referenced cross-file (control.lua defines AND exports).
    local ins = M.imports_in[file]
    if not ins or #ins == 0 then
        local ep = M.is_entrypoint(file)
        if ep == 'ambiguous' then return 'ambiguous' end
        if ep then return 'entry' end
    end
    -- 'used' = a symbol referenced from ANOTHER file (the no-require global
    -- access pattern). Intra-file calls say nothing about how the project
    -- loads this file, so they don't count.
    for _, n in ipairs(M.by_file[file] or {}) do
        for _, from in ipairs(M.usedby[n.id] or {}) do
            local fn = M.by_id[from]
            if fn and fn.file ~= file then return 'used' end
        end
    end
    if not ins or #ins == 0 then return 'orphan' end
    for _, imp in ipairs(ins) do
        if not imp.sideeffect then return 'value' end
    end
    -- all inbound requires discard the result: a genuine side-effect load only if
    -- the module does something at load time; otherwise the require is dead.
    local mod = M.by_id[file]
    if mod and mod.effects then return 'sideeffect' end
    return 'deadimport'
end

-- ── unparsed frontiers (minified bundles) ────────────────────────────────────
-- Their content isn't in the graph; a name is found by LAZY text search on
-- demand. add_node registers the synthetic landing node so panes treat it
-- like any other. Landings are CACHE, not state: a landing is a memoized
-- text-search hit, keyed by the content of the unparsed file it points
-- into. Bundles are usually regenerated OUTSIDE nvim (no autocmd ever
-- fires), so every use revalidates: mtime+size as the fast gate, a content
-- hash as the truth. Changed content evicts the file's landings; the next
-- search re-derives them against the new bytes. Any future synthetic-node
-- type should inherit this rule: derived-on-demand nodes invalidate with
-- the content they were derived from.

M._frontier_cache = {}

local function djb2(s)
    local h = 5381
    for i = 1, #s do h = (h * 33 + s:byte(i)) % 4294967296 end
    return h
end

--- Drop one unparsed file's landing nodes (cached hits into old bytes).
--- Skipped while streaming (rebuilding data.nodes under the step's prefix
--- baseline would corrupt it; landings stay one round stale instead).
function M.frontier_evict(file)
    if M.data.partial then return end
    local keep = {}
    for _, n in ipairs(M.data.nodes) do
        if n.file == file and n.unparsed and n.kind ~= 'module' then
            M.by_id[n.id] = nil
            local b = n.name and M.by_name[n.name] -- keep the NAME axis in sync
            if b then
                for i = #b, 1, -1 do if b[i] == n.id then table.remove(b, i) end end
            end
        else
            keep[#keep + 1] = n
        end
    end
    M.data.nodes = keep
    local byf = {}
    for _, n in ipairs(M.by_file[file] or {}) do
        if M.by_id[n.id] then byf[#byf + 1] = n end
    end
    M.by_file[file] = byf
end

-- validated read of an unparsed file's text (false = unreadable)
local function frontier_text(file)
    local path = M.abs(file)
    local e = M._frontier_cache[file]
    -- through the graph's own transport: an overlay world's text, not the disk's (CART-1160 step 3)
    local T = require('cartograph.source').transport(M.data)
    local stamp = T.stamp(path) or 'gone'
    if e and e.stamp == stamp then return e.text end
    -- SOURCE text (CART-0238): this feeds parsing/serving and is hashed for the
    -- landing cache, so it must be the same string every other analysis reader sees
    local text = T.read_source(path) or false
    local hash = text and djb2(text) or nil
    if e then
        if e.hash == hash then
            -- touched but unchanged: refresh the stamp, keep the landings
            e.stamp, e.text = stamp, text
            return text
        end
        M.frontier_evict(file)
    end
    M._frontier_cache[file] = { text = text, stamp = stamp, hash = hash }
    return text
end

--- Find `name` in the unparsed files. Returns { {file, line, char}, ... }.
function M.frontier_find(name)
    local hits = {}
    if not name or #name < 2 then return hits end
    for _, file in ipairs(M.files) do
        local mod = M.by_id[file]
        if mod and mod.unparsed then
            local text = frontier_text(file)
            if text then
                local s = text:find('%f[%w_]' .. name:gsub('([^%w])', '%%%1') .. '%f[^%w_]')
                if s then
                    local before = text:sub(1, s - 1)
                    local _, nl = before:gsub('\n', '')
                    local col = s - (before:find('\n[^\n]*$') or 0) - 1
                    hits[#hits + 1] = { file = file, line = nl, char = col }
                end
            end
        end
    end
    return hits
end

-- ── the reference layer: durable, id-free node references ───────────────────

local function callee_names(id)
    local out = {}
    for _, c in ipairs(M.calls_by_fn[id] or {}) do out[#out + 1] = c.callee end
    return out
end

--- The durable reference for a node: what pins, plans and journals hold
--- instead of a raw (line-embedding, session-lived) id.
function M.ref_of(id)
    local n = M.node(id)
    if not n then return nil end
    local sibs = {}
    for _, x in ipairs(M.by_file[n.file] or {}) do
        if x.kind == n.kind and x.name == n.name then sibs[#sibs + 1] = x end
    end
    local refs = require 'cartograph.refs'
    return refs.of(n, sibs, callee_names(id), refs.body(M.node_text(n), n.name))
end

--- a node's SHAPE witness alone (refs.witness) — what a whole-graph scan compares, without the body hash ref_of pays for
function M.witness_of(id)
    local n = M.node(id)
    return n and require('cartograph.refs').witness(n, callee_names(id)) or nil
end

--- a node's source lines joined (its range, end line inclusive) -> string | nil (no content, no range)
function M.node_text(n)
    local lines = n and n.range and M.content(n)
    if not lines then return nil end
    local at = require 'cartograph.at'
    local a, b = at.sl(n.range) + 1, math.min(at.el(n.range) + 1, #lines)
    if a > b then return nil end
    return table.concat(lines, '\n', a, b)
end

--- Resolve a durable reference against the CURRENT graph. Returns
--- (id, note?) — note carries drift/rename/ordinal caveats — or
--- (nil, why) for missing/ambiguous.
function M.resolve_ref(ref)
    return require('cartograph.refs').resolve(ref, M.by_file[ref.file] or {}, {
        callees = function (n) return callee_names(n.id) end,
        all = M.by_file[ref.file],
        body = function (n) return require('cartograph.refs').body(M.node_text(n), n.name) end,
    })
end

--- ★★ A REF A CALLER BUILT (CART-0718 core, moved below the agent CART-1989). resolve_ref is EXACT on purpose: a minted
--- ref (pin, journal, staged plan) always carries the definition's own name (CART-1988 measured 508 durable refs, none a
--- tail). A ref typed by a caller — an agent argument, a tactic param over toolbelt_run — may be UNDERQUALIFIED (`foo`
--- for `M.foo`, the bare name node_find shows). On an exact `missing` the tail rule runs in the ref's file and kind, then
--- the whole graph is asked. Plain data, no envelope — agent.lua and the tactics each wrap it in their own refusal:
---   -> id, caveat?, tail?         resolved (tail = true when the caveat is a tail match)
---   -> nil, why, candidate_ids    'ambiguous…' (refs.lua's, or 'ambiguous-tail: …'), or 'missing' with the same-kind
---                                 matches in OTHER files (empty when nothing anywhere matches)
function M.resolve_caller_ref(ref)
    local id, why = M.resolve_ref(ref)
    if id then return id, why end
    why = why or 'missing'
    if why ~= 'missing' then return nil, why, {} end
    local refs = require 'cartograph.refs'
    local hits = {}
    for _, n in ipairs(M.by_file[ref.file] or {}) do
        if n.kind == ref.kind and refs.tail_match(n.name, ref.name) then hits[#hits + 1] = n.id end
    end
    table.sort(hits)
    if #hits == 1 then
        local n = M.node(hits[1])
        return hits[1], ('tail-match: the ref names %q, the definition in that file is %q — the ref was underqualified'):format(
            tostring(ref.name), tostring(n and n.name)), true
    end
    if #hits > 1 then
        return nil, ('ambiguous-tail: %d definitions in %s end with %q'):format(#hits, tostring(ref.file), tostring(ref.name)), hits
    end
    local elsewhere = {}
    for name, ids in pairs(M.by_name or {}) do
        if name == ref.name or refs.tail_match(name, ref.name) then
            for _, nid in ipairs(ids) do
                local n = M.node(nid)
                if n and n.kind == ref.kind and n.file ~= ref.file then elsewhere[#elsewhere + 1] = nid end
            end
        end
    end
    table.sort(elsewhere)
    return nil, 'missing', elsewhere
end

--- A TACTIC'S REF PARAM (CART-1989): a node id passes through; a ref table goes through resolve_caller_ref. `write` =
--- the agent's write-side rule (resolve_write_ref): ANY caveat refuses — a tail match, a drifted witness, a rename —
--- because txn.verify refuses the same caveat at apply time; the message names the qualified ref to pass instead.
--- -> id, caveat? (only without `write`) | nil, why (a sentence carrying the resolver's why and the candidates' refs)
function M.ref_param(x, write)
    if type(x) ~= 'table' then return x end
    local id, why, more = M.resolve_caller_ref(x)
    local function named(ids)
        local out = {}
        for i = 1, math.min(#ids, 5) do
            local r = M.ref_of(ids[i])
            out[i] = r and ('{ file = %q, kind = %q, name = %q }'):format(tostring(r.file), tostring(r.kind), tostring(r.name)) or tostring(ids[i])
        end
        return table.concat(out, ', ')
    end
    if id and not (write and why) then return id, why end
    local head = ('the ref %s::%s (%s)'):format(tostring(x.file), tostring(x.name), tostring(x.kind))
    if id then
        return nil, ('%s resolved only WITH A CAVEAT — %s — and a write is not made on a merely probable handle: pass %s, or the node id if you checked it'):format(
            head, why, more and named({ id }) or 'a fresh ref from node_find')
    end
    if #more > 0 then
        return nil, ('%s does not resolve: %s — %s: %s'):format(head, why,
            why == 'missing' and 'not in that file, but the same name is in another; if it moved, pass one of' or 'the name is UNDERQUALIFIED, not gone; pass one of',
            named(more))
    end
    return nil, ('%s does not resolve: %s%s'):format(head, why,
        why == 'missing' and ' — no definition of that kind is named so, exactly or as a tail, anywhere in this graph' or '')
end

-- ── the working set: what the user is working ON ────────────────────────────
-- Marked nodes, held as REFS (the durable identity — survives refresh
-- remaps, follows renames with a note) and persisted per project root in
-- the STATE dir: user intent, not derived data, so it outlives cache
-- wipes and sessions. `ids` is the session-resolved view; `pending` are
-- refs that did not resolve against the current graph (kept, reported,
-- retried after every splice).

M.workset = { ids = {}, refs = {}, pending = {}, last = nil }

--- The per-root working-set state file (public: tests, cleanup).
function M.ws_file(root)
    local dir = vim.fn.stdpath('state') .. '/cartograph'
    vim.fn.mkdir(dir, 'p')
    root = (root or (M.data and M.data.root) or ''):gsub('/+$', '')
    return dir .. '/' .. root:gsub('[/\\:]', '%%') .. '.set.json'
end
local function ws_state_file() return M.ws_file(nil) end

--- Peek the persisted working set's FILES without loading it — the
--- parallel cold open puts them at the head of the extraction queue.
function M.ws_peek(root)
    local fd = io.open(M.ws_file(root), 'r')
    if not fd then return {} end
    local txt = fd:read('a')
    fd:close()
    local ok, saved = pcall(vim.json.decode, txt)
    local out, seen = {}, {}
    if ok and type(saved) == 'table' then
        for _, r in ipairs(saved.refs or {}) do
            if r.file and not seen[r.file] then
                seen[r.file] = true
                out[#out + 1] = r.file
            end
        end
    end
    return out
end

local function ws_persist()
    local fd = io.open(ws_state_file(), 'w')
    if not fd then return end
    local refs = {}
    for _, r in ipairs(M.workset.refs) do refs[#refs + 1] = r end
    for _, r in ipairs(M.workset.pending) do refs[#refs + 1] = r end
    fd:write(vim.json.encode({ version = 1, refs = refs }))
    fd:close()
end

--- Toggle a node in/out of the working set. Returns membership.
function M.ws_toggle(id)
    local n = M.node(id)
    if not n then return nil end
    if M.workset.ids[id] then
        M.workset.ids[id] = nil
        for i, r in ipairs(M.workset.refs) do
            if r._id == id then table.remove(M.workset.refs, i) break end
        end
    else
        M.workset.ids[id] = true
        local ref = M.ref_of(id)
        ref._id = id -- session pointer; refs are the durable half
        table.insert(M.workset.refs, ref)
    end
    M.workset.rev = (M.workset.rev or 0) + 1
    ws_persist()
    return M.workset.ids[id] == true
end

function M.ws_has(id) return M.workset.ids[id] == true end

--- Members ordered by (file, source order) — the ]w/[w cycle order.
function M.ws_list()
    local out = {}
    for id in pairs(M.workset.ids) do out[#out + 1] = M.node(id) end
    table.sort(out, function (a, b)
        if a.file ~= b.file then return a.file < b.file end
        return (a.order or 0) < (b.order or 0)
    end)
    return out
end

--- Resolve refs (loaded or pending) against the CURRENT graph. Renames
--- are followed — the working set is attention, not a transaction — but
--- each note is surfaced. Returns the notes.
function M.ws_resolve()
    local refs = {}
    for _, r in ipairs(M.workset.refs) do refs[#refs + 1] = r end
    for _, r in ipairs(M.workset.pending) do refs[#refs + 1] = r end
    M.workset.ids, M.workset.refs, M.workset.pending = {}, {}, {}
    M.workset.rev = (M.workset.rev or 0) + 1
    local notes = {}
    for _, ref in ipairs(refs) do
        ref._id = nil
        local id, note = M.resolve_ref(ref)
        if id then
            if not M.workset.ids[id] then
                M.workset.ids[id] = true
                ref._id = id
                if note and note:match('^renamed') then
                    -- attention follows the rename; the ref is renewed
                    ref = M.ref_of(id)
                    ref._id = id
                end
                table.insert(M.workset.refs, ref)
            end
            if note then
                notes[#notes + 1] = ('%s %s: %s'):format(ref.name, ref.file, note)
            end
        else
            table.insert(M.workset.pending, ref)
            notes[#notes + 1] = ('%s %s: %s'):format(ref.name, ref.file,
                note or 'missing')
        end
    end
    return notes
end

--- Load the persisted set for the current root and resolve it.
function M.ws_load()
    M.workset = { ids = {}, refs = {}, pending = {}, last = nil }
    local fd = io.open(ws_state_file(), 'r')
    if not fd then return {} end
    local txt = fd:read('a')
    fd:close()
    local ok, saved = pcall(vim.json.decode, txt)
    if not (ok and type(saved) == 'table' and saved.refs) then return {} end
    M.workset.pending = saved.refs
    local notes = M.ws_resolve()
    ws_persist()
    return notes
end

--- Orientation against the index: the shortest graph route from `id`
--- to the nearest working-set member, expressed as the NAVIGATION the
--- user would perform ('→' descend into a callee, '↖' up through the
--- callers view). Multi-source BFS from all members over uses ∪ usedby,
--- cached per (graph generation, index revision).
--- Returns { dist, path = { {id, name, dir}, ... } } or nil.
function M.ws_route(id)
    if not next(M.workset.ids) then return nil end
    local key = tostring(M.generation or 0) .. ':' .. tostring(M.workset.rev or 0)
    local bfs = M._ws_bfs
    if not bfs or bfs.key ~= key then
        local dist, step, q, qi = {}, {}, {}, 1
        for mid in pairs(M.workset.ids) do
            dist[mid] = 0
            q[#q + 1] = mid
        end
        while q[qi] do
            local v = q[qi]
            qi = qi + 1
            local d = dist[v]
            for _, x in ipairs(M.usedby[v] or {}) do -- x calls v: x descends
                if not dist[x] then
                    dist[x] = d + 1
                    step[x] = { id = v, dir = '→' }
                    q[#q + 1] = x
                end
            end
            for _, x in ipairs(M.uses[v] or {}) do -- v calls x: x goes ↖
                if not dist[x] then
                    dist[x] = d + 1
                    step[x] = { id = v, dir = '↖' }
                    q[#q + 1] = x
                end
            end
        end
        bfs = { key = key, dist = dist, step = step }
        M._ws_bfs = bfs
    end
    local d = bfs.dist[id]
    if not d then return nil end
    local path, cur = {}, id
    while cur and bfs.dist[cur] > 0 do
        local s = bfs.step[cur]
        local n = M.node(s.id)
        path[#path + 1] = { id = s.id, dir = s.dir,
            name = (n and n.name or s.id):gsub('[\n\r]+', ' ') }
        cur = s.id
    end
    return { dist = d, path = path }
end

--- The RETURN path: the nearest indexed object in the jump history and
--- how many back-steps (<C-o>) lead to it. nil if no member is behind.
function M.ws_back()
    for i = #M._nav_back, 1, -1 do
        local e = M._nav_back[i]
        if e.id and M.workset.ids[e.id] then
            local n = M.node(e.id)
            return { id = e.id, steps = #M._nav_back - i + 1,
                name = (n and n.name or e.id):gsub('[\n\r]+', ' ') }
        end
    end
    return nil
end

--- Register a ref edge created after ingest (pins), mirroring the
--- indexing ingest does (self edges carry occurrences only, as at ingest).
--- Refuses (nil) while a streaming extraction is appending to the same
--- arrays — the step's prefix baseline (M._ing) can't survive interleaved
--- writers.
function M.add_edge(e)
    if M.data.partial then return nil end
    table.insert(M.data.edges, e)
    if e.kind == 'ref' then
        if e.from ~= e.to then
            M.uses[e.from] = M.uses[e.from] or {}
            table.insert(M.uses[e.from], e.to)
            M.usedby[e.to] = M.usedby[e.to] or {}
            table.insert(M.usedby[e.to], e.from)
        end
        M.occ[e.from .. '\31' .. e.to] = e.at -- raw, exactly as idx_edge derives it
        if e.inferred then M.edge_inferred[e.from .. '\31' .. e.to] = true end
        M.edge_tier[e.from .. '\31' .. e.to] = tier.of(e)
    end
    return e
end

--- Replace the ref-edges INTO `to` with a PROVEN caller set — the clangd
--- demand oracle resolving one function's callers. Drops the name-matched (~)
--- ref edges into `to` (preserving cross-language xlang refs), adds the proven
--- ones, and keeps usedby/uses/occ consistent (self-edges excluded from
--- usedby, as at ingest). callers = { {from=id, at=ranges}, ... }.
function M.set_callers(to, callers)
    if M.data.partial then return end -- streaming append owns the arrays
    local keep, survivors = {}, {}
    for _, e in ipairs(M.data.edges) do
        if e.kind == 'ref' and e.to == to and not e.xlang then
            local u = M.uses[e.from]
            if u then for i = #u, 1, -1 do if u[i] == to then table.remove(u, i) end end end
            M.occ[e.from .. '\31' .. to] = nil
            M.edge_inferred[e.from .. '\31' .. to] = nil -- the ~ dies with the edge
            M.edge_tier[e.from .. '\31' .. to] = nil
        else
            keep[#keep + 1] = e
            if e.kind == 'ref' and e.to == to and e.from ~= to then
                survivors[#survivors + 1] = e.from -- an xlang caller, kept
            end
        end
    end
    M.data.edges = keep
    M.usedby[to] = survivors
    for _, c in ipairs(callers) do
        M.data.edges[#M.data.edges + 1] = { from = c.from, to = to, kind = 'ref',
            proven = true, at = c.at, self = (c.from == to) or nil }
        if c.from ~= to then
            M.uses[c.from] = M.uses[c.from] or {}
            table.insert(M.uses[c.from], to)
            table.insert(M.usedby[to], c.from)
        end
        M.occ[c.from .. '\31' .. to] = c.at -- raw, exactly as idx_edge derives it
        M.edge_tier[c.from .. '\31' .. to] = 'proven' -- oracle-resolved
    end
end

--- Register a node created after ingest (frontier landings). Refuses (nil)
--- while a streaming extraction is appending (see add_edge).
function M.add_node(n)
    if M.data.partial then return nil end
    if M.by_id[n.id] then return n end
    table.insert(M.data.nodes, n)
    M.by_id[n.id] = n
    if n.name then
        M.by_name[n.name] = M.by_name[n.name] or {}
        table.insert(M.by_name[n.name], n.id)
    end
    if n.file then
        M.by_file[n.file] = M.by_file[n.file] or {}
        table.insert(M.by_file[n.file], n)
    end
    return n
end

---@param fn fun(id: string)
function M.on_focus(fn) table.insert(M._subs, fn) end

---@param id string?
function M.set_focus(id)
    if id == M.focused then return end
    M.focused = id
    -- the working set remembers the member you were last at, so
    -- returning from a dive lands where you left off
    if id and M.workset and M.workset.ids[id] then M.workset.last = id end
    for _, fn in ipairs(M._subs) do pcall(fn, id) end
end

-- navigation history: a jumplist over LOCATIONS. Deliberate pivots (<CR>/l in
-- the browser, source <C-]>) record where they jumped from; moving the cursor
-- doesn't — the same rule as vim's own jumplist. Each entry is a snapshot:
-- the focused node plus whatever the location provider captures (the
-- browser's level/file/cursor), so back() restores the PLACE, not just the
-- focus.
M._nav_back, M._nav_fwd = {}, {}
M.loc_provider = nil -- { get = fn() -> loc, set = fn(loc) }, set by the browser

--- A JUMPLIST entry: the FULL location, lens included. ★ SETTLED D9 (2026-11-12, kb axes-trails-review-reconciliation):
--- history restores the LENS together with the node and the axis. This used to drop the lens ("a jump lands at the
--- altitude's DEFAULT lens"), so <C-o> back to a view read in its `lints` lens came back in the default one; the h-trail
--- kept it, the jumplist did not (CART-2090). A FRESH navigation still starts at the altitude's default lens — that is
--- show()'s rule, unchanged; only RETURNING to a recorded place keeps what you were reading there.
local function loc_for_jump()
    return M.loc_provider and M.loc_provider.get() or nil
end

local function snapshot()
    return { id = M.focused, loc = loc_for_jump() }
end

local function restore(entry)
    M.set_focus(entry.id)
    -- loc AFTER focus: focus subscribers may re-scope the browser; the
    -- recorded location wins
    if M.loc_provider and entry.loc then M.loc_provider.set(entry.loc) end
end

--- A deliberate jump: remember where we came from, then focus.
function M.pivot(id)
    if not id or id == M.focused then return end
    M._nav_back[#M._nav_back + 1] = snapshot()
    M._nav_fwd = {}
    M.set_focus(id)
end

-- pop entries until one whose node still exists (refresh remaps what it
-- can; a deleted node's entry is simply gone, like a closed buffer in the
-- jumplist). id = nil entries are place-only snapshots and stay valid.
local function pop_live(stack)
    while true do
        local e = table.remove(stack)
        if not e then return nil end
        if not e.id or M.by_id[e.id] then return e end
    end
end

--- Remember the CURRENT position as a band-boundary crossing, so a later back()
--- returns here across a band switch (S2). Called before switching bands (open
--- another root / :CartographSwitch). No-op with no active band (single-band).
function M.record_crossing()
    local session = require 'cartograph.session'
    if not session.active then return end
    session.push_crossing({ band = session.active, id = M.focused,
        loc = loc_for_jump() })
end

--- <C-o> / <C-t>: return to the previous pivot. Walks the active band's history
--- first; when it is exhausted, crosses back to the band we came from (S2 —
--- one continuous trail). Single-band: no crossings, so empty = a no-op.
function M.back()
    local e = pop_live(M._nav_back)
    if e then
        M._nav_fwd[#M._nav_fwd + 1] = snapshot()
        restore(e)
        return
    end
    local session = require 'cartograph.session'
    local cr = session.pop_crossing()
    if not cr then return end
    if cr.band ~= session.active and session.bands[cr.band] then
        session.switch(cr.band)
        M.redraw() -- repaint the panes for the band we crossed back into
    end
    if cr.id then M.set_focus(cr.id) end
    if M.loc_provider and cr.loc then pcall(M.loc_provider.set, cr.loc) end
end

--- <C-i>: undo a back().
function M.forward()
    local e = pop_live(M._nav_fwd)
    if not e then return end
    M._nav_back[#M._nav_back + 1] = snapshot()
    restore(e)
end

-- occurrence highlight channel: a lighter signal than focus. Panes publish "the
-- reference sites for this uses-edge" and the source pane draws them, without
-- changing the rooted node. This drives the TOP source view (highlights the call
-- site inside the focused function, for a `uses` edge).
-- redraw channel: "the graph changed under the current view, re-render it"
-- (a background oracle splicing edges into the focused node, say). Panes
-- subscribe and re-render their CURRENT view; no focus change, no re-ingest.
M._redraw_subs = {}
--- Subscribe to redraws (fired on every navigation/re-render). Returns an
--- unsubscribe function, like M.facts — a live projection detaches with it.
function M.on_redraw(fn)
    table.insert(M._redraw_subs, fn)
    return function ()
        for i, f in ipairs(M._redraw_subs) do
            if f == fn then table.remove(M._redraw_subs, i); return end
        end
    end
end
function M.redraw()
    for _, fn in ipairs(M._redraw_subs) do pcall(fn) end
end

-- ── reachability cone (mark-a-node, follow-the-glow navigation) ─────────────
-- One transient anchored cone at a time: { id, dir }. dir 'in' = ancestors
-- (who reaches it — "the path toward it"), 'out' = descendants (what it
-- reaches — its blast radius). Toggling the same id+dir clears it; a new
-- anchor re-cones. Cleared on re-ingest (ids churn). NOT the working set —
-- that's a persistent bag; this is a throwaway highlight over the graph.
M.cone = nil

--- Toggle the cone on `id` in `dir` ('in'|'out'). Pure state — the caller
--- repaints (the glow is eol dots, not a re-render). Returns the reachable
--- count (0 when toggled off), so the caller can report it.
function M.set_cone(id, dir)
    if not (id and M.by_id[id]) then return 0 end
    if M.cone and M.cone.id == id and M.cone.dir == dir then
        M.cone, M._cone_set, M._cone_files = nil, nil, nil
        return 0
    end
    M.cone = { id = id, dir = dir }
    local adj = dir == 'in' and M.usedby or M.uses
    M._cone_set = require('cartograph.cone').reachable(id, adj)
    M._cone_files = nil -- lazily derived
    local n = 0; for _ in pairs(M._cone_set) do n = n + 1 end
    return n
end

--- Is `id` inside the active cone (excludes the anchor itself)?
function M.in_cone(id) return M._cone_set ~= nil and M._cone_set[id] == true end

-- ── node marks (vim-mark idiom, keyed by node not line) ────────────────────
M.marks = {}
--- Remember `id` under mark `ch` (m{a-z}).
function M.set_mark(ch, id) M.marks[ch] = id end
--- The node id marked `ch`, if it still exists (`{a-z} jumps to it).
function M.get_mark(ch)
    local id = M.marks[ch]
    return (id and M.by_id[id]) and id or nil
end

-- ── territorial decomposition (which entry points reach each node) ──────────
M._territory = nil

--- The territory partition, computed on demand and cached (cleared on
--- re-ingest). Roots are chosen PER LANGUAGE (territory.roots): a language with
--- a declared entry point (n.entry) is rooted in those, any other in its
--- APPARENT sources (functions, methods and top-level regions with no callers).
--- `.declared` = some language was rooted in declared entries; `.basis` says which,
--- per language. nil until a graph is open.
function M.territory()
    if M._territory then return M._territory end
    if not M.data then return nil end
    local ts = require 'cartograph.providers.treesitter'
    local lang_cache = {}
    local function lang_of(file)
        local l = lang_cache[file]
        if l == nil then l = ts.parse_lang(file) or false; lang_cache[file] = l end
        return l or nil
    end
    local TR = require 'cartograph.territory'
    -- (the handlers a platform idiom registers — the profile templates' edges, xlang's `idiom`: CART-1935)
    local registered
    for _, e in ipairs(M.data.edges or {}) do
        if e.idiom then registered = registered or {}; registered[e.to] = registered[e.to] or e.idiom end
    end
    local roots, basis = TR.roots(M.data.nodes, M.usedby, lang_of, registered)
    M._registered = registered
    local t = TR.compute(roots, M.uses, M.usedby)
    t.basis = basis
    t.declared = false
    for _, b in pairs(basis) do if b.declared then t.declared = true end end
    M._territory = t
    return t
end

--- Per-file territory class (union of the file's nodes' entry-sets), for the
--- files-level overlay. file -> { class, entry?, n }.
function M.territory_files()
    local t = M.territory(); if not t then return nil end
    if t._files then return t._files end
    local acc = {}
    for _, node in ipairs(M.data.nodes) do
        local info = t.node[node.id]
        if info and node.file then
            local s = acc[node.file]; if not s then s = {}; acc[node.file] = s end
            for e in pairs(info.entries) do s[e] = true end
        end
    end
    local files = {}
    for file, set in pairs(acc) do
        local n, only = 0, nil
        for e in pairs(set) do n = n + 1; only = e end
        files[file] = { class = (n == 1 and 'territory') or (n == t.k and 'core') or 'commons',
            entry = n == 1 and only or nil, n = n }
    end
    t._files = files
    return files
end

--- Files containing at least one cone member (for the files-level glow),
--- derived once per cone and cached.
function M.cone_files()
    if not M._cone_set then return nil end
    if not M._cone_files then
        local f = {}
        for id in pairs(M._cone_set) do
            local n = M.by_id[id]
            if n and n.file then f[n.file] = true end
        end
        M._cone_files = f
    end
    return M._cone_files
end

M._hl_subs = {}
---@param fn fun(hl: {file:string, ranges:table}?)
function M.on_highlight(fn) table.insert(M._hl_subs, fn) end
---@param hl {file:string, ranges:table}?
function M.set_highlight(hl)
    M.highlight = hl
    for _, fn in ipairs(M._hl_subs) do pcall(fn, hl) end
end

-- context channel: "the other end of the hovered edge" to show in the BOTTOM
-- source view. For a `uses` entry that's the callee's definition; for a `used by`
-- entry it's the caller's body, and `ranges` are the call site(s) inside it.
--- LABEL channel, for the browser's row-local name pick (CART-0471). Same shape as
--- the highlight channel with one difference: it COLLECTS what its subscribers
--- return, because the pick must know how many labels actually landed. A pane can
--- refuse to label (an alternate view's lines are generated; a position outside the
--- body it shows has no row), and promising a pick for a label the user cannot see
--- is "absence rendered as silence" pointed at the controls. nil clears.
--- ★ KEYED, AND IT REDUCES BY MAX -- both because this channel RETURNS something,
--- which its fire-and-forget siblings do not. Keyed: a pane re-attaches (a new
--- window, a re-open) and an append-only list would then hold several subscribers
--- for the ONE singleton pane -- harmless for highlight, but it multiplied the label
--- count by eleven in the test suite. Max, not sum: the pick asks "can the user SEE
--- these labels", so the best-served pane is the answer, and a pane that refused
--- (an alternate view, a position outside the body it shows) contributes 0 without
--- dragging the answer down.
M._label_subs = {}
---@param key string  one subscriber per key; re-registering replaces
---@param fn fun(payload:{file:string, items:table}?):integer?
function M.on_labels(key, fn) M._label_subs[key] = fn end
---@return integer landed  the best-served pane's count
function M.set_labels(payload)
    local n = 0
    for _, fn in pairs(M._label_subs) do
        local ok, got = pcall(fn, payload)
        if ok and type(got) == 'number' and got > n then n = got end
    end
    return n
end

M._ctx_subs = {}
---@param fn fun(ctx: {node:string, ranges:table?}?)
--- Subscribe to context (hover) changes. Returns an unsubscribe function,
--- like M.on_redraw / M.facts — a live projection follows the cursor with it.
function M.on_context(fn)
    table.insert(M._ctx_subs, fn)
    return function ()
        for i, f in ipairs(M._ctx_subs) do
            if f == fn then table.remove(M._ctx_subs, i); return end
        end
    end
end
---@param ctx {node:string, ranges:table?}?
function M.set_context(ctx)
    M.context = ctx
    for _, fn in ipairs(M._ctx_subs) do pcall(fn, ctx) end
end

-- ★ WHERE THE SOURCE PANE'S CURSOR IS (CART-2089). The address existed only inside a key handler (<C-]>, gf), so the
-- source pane could drive no linked pane and no gesture without a key press, while the browser publishes through
-- symbols.view / loc_provider. Published on a SETTLED cursor move (debounced, deduped, no re-render), the same channel
-- shape as context: `source_cursor` is the value (per band, like `context`), `_srccur_subs` the subscribers (session
-- wiring: SESSION_GLOBAL). An address: { node, file, cword, pos } — `pos` a typed cartograph.pos GRAPH position (0-based
-- line, 0-based byte column; CART-2086), nil on a header row.
M._srccur_subs = {}
--- Subscribe to the source pane's cursor address. Returns an unsubscribe function.
function M.on_source_cursor(fn)
    table.insert(M._srccur_subs, fn)
    return function ()
        for i, f in ipairs(M._srccur_subs) do
            if f == fn then table.remove(M._srccur_subs, i); return end
        end
    end
end
function M.set_source_cursor(addr)
    M.source_cursor = addr
    for _, fn in ipairs(M._srccur_subs) do pcall(fn, addr) end
end

--- Occurrences of `to_id` inside `from_id` (the uses-edge call sites).
function M.occurrences(from_id, to_id)
    return M.occ[(from_id or '') .. '\31' .. (to_id or '')]
end

-- staging channel: the move-set (symbols marked to move) and destination file.
-- This is what the plan bar reads; marks live in the symbol list. A separate
-- channel from focus/highlight because staging persists as you navigate.
M.moveset  = {}   -- id -> true
M._order   = {}   -- ids in staging order (for `u` / unstage-last)
M.dest     = nil  -- destination file
M._plan_subs = {}
---@param fn fun()
function M.on_plan(fn) table.insert(M._plan_subs, fn) end
local function fire_plan() for _, fn in ipairs(M._plan_subs) do pcall(fn) end end

--- The staged TRANSACTION (clone-merge etc.): at most one, freezes
--- refresh and graph swaps like the move-set does. nil clears.
M.txn = nil
function M.set_txn(plan)
    M.txn = plan
    fire_plan()
end

--- Stage `id` for moving (idempotent). Cut-into-the-move-set.
function M.stage(id)
    if not id or M.moveset[id] then return end
    M.moveset[id] = true
    M._order[#M._order + 1] = id
    fire_plan()
end

--- Unstage `id`.
function M.unstage(id)
    if not id or not M.moveset[id] then return end
    M.moveset[id] = nil
    for i = #M._order, 1, -1 do
        if M._order[i] == id then table.remove(M._order, i) end
    end
    fire_plan()
end

--- Toggle whether `id` is staged. Returns the new state.
function M.toggle_stage(id)
    if not id then return false end
    if M.moveset[id] then M.unstage(id) else M.stage(id) end
    return M.moveset[id] == true
end

--- Unstage the most recently staged symbol (the `u` / undo action).
function M.unstage_last()
    local id = M._order[#M._order]
    if id then M.unstage(id) end
    return id
end

function M.is_staged(id) return M.moveset[id] == true end

--- Ordered list of staged ids (stable: by file then name).
function M.staged_ids()
    local ids = {}
    for id in pairs(M.moveset) do ids[#ids + 1] = id end
    table.sort(ids, function (a, b)
        local na, nb = M.node(a), M.node(b)
        local fa, fb = na and na.file or a, nb and nb.file or b
        if fa ~= fb then return fa < fb end
        return (na and na.name or a) < (nb and nb.name or b)
    end)
    return ids
end

--- Set (or clear, with nil) the destination file.
function M.set_dest(file)
    if file == M.dest then return end
    M.dest = file
    fire_plan()
end

--- Clear the whole move-set and destination.
function M.clear_stage()
    M.moveset = {}
    M._order = {}
    M.dest = nil
    fire_plan()
end

function M.node(id) return id and M.by_id[id] or nil end

--- THE DEFINITIONS CONTAINING A POSITION, INNERMOST FIRST (CART-0976).
---
--- The sibling of `M.enclosing` below, and missing for the same reason: the chain
--- lived inline in `agent.v_node_at` and was owned by nobody, so nothing else could
--- ask it. `lint_run` is the consequence — the largest finding surface in the tool,
--- 11 rules, and every row carries a POSITION and no node, so `attach_refs` has
--- nothing to attach and a lint finding can address no planner at all (CART-0972's
--- measurement).
---
--- ⚠ LINE-GRANULAR WITHOUT A COLUMN, AND THAT IS A LIMIT, NOT A CHOICE. `col` is
--- optional because most callers have only a line — a lint finding does. With one,
--- containment is compared on both coordinates, which is what CART-0813 needed: a
--- callback opening on its caller's line is inside that line range, so two
--- definitions can both contain a bare line and only a column separates them. Without
--- one they are ordered by SPAN and the innermost wins, which is the best available
--- answer and exactly what v_node_at has always done.
---
--- ⚠ THE MODULE IS NOT IN THE CHAIN: `by_file` is the definitions axis. That is what
--- makes an EMPTY answer meaningful — a module spans its file, so including it would
--- put every position inside something and "outside every definition" (a comment, an
--- import, a top-level statement) could never be said.
--- ★ BOTH COORDINATES ARE 1-BASED (CART-2091), the agent's convention: `line` was compared 1-based (sl + 1) while
--- `col` was compared against the raw 0-based byte columns, so a column-qualified query was off by one at both edges
--- — the byte just before a callback opened read as inside it. The column is converted once, here (the typed
--- position that carries its base is CART-2086).
---@param line integer 1-based
---@param col integer? 1-based byte column
---@return table[] nodes, innermost first; empty when the position is in no definition
function M.defs_at(file, line, col)
    local at = require 'cartograph.at'
    local c0 = col and (col - 1) -- the stored columns are 0-based bytes
    local rows = {}
    for _, n in ipairs(M.by_file[file] or {}) do
        if n.range then
            local sl, sc = at.sl(n.range) + 1, at.sc(n.range)
            local el, ec = at.el(n.range) + 1, at.ec(n.range)
            local after_start = sl < line or (sl == line and (c0 == nil or sc <= c0))
            local before_end = el > line or (el == line and (c0 == nil or ec >= c0))
            if after_start and before_end then
                rows[#rows + 1] = { node = n,
                    span = (el - sl) * 1e6 + (ec - sc) }
            end
        end
    end
    table.sort(rows, function (a, b) return a.span < b.span end)
    local out = {}
    for i, r in ipairs(rows) do out[i] = r.node end
    return out
end

--- THE INNERMOST DEFINITION THAT LEXICALLY CONTAINS `id`, or nil (CART-0975).
---
--- WHY IT EXISTS AS AN ACCESSOR AND NOT AS A LOCAL WALK. Three analyses in one arc
--- gave the right answer for a blind reason because nothing could ask "whose scope is
--- this in?" after extraction: `clones.local_deps` reads ONE function's locals, so a
--- name bound by an enclosing function reads as bound by nobody
--- ([[cartograph-terminology]]'s upvalue). scope.lua is per-FILE and dies with the
--- parse tree by design; `store.scopes()` is the mention index's namespace axis, not a
--- lexical one; and `agent.v_node_at` computes a containment chain and keeps it
--- nowhere. Re-deriving containment in a fourth place is the copied-walker bug this
--- repo has already paid for twice in one day (CART-0746).
---
--- ⚠ POSITION-AWARE, NOT LINE-GRANULAR, AND THAT IS NOT A REFINEMENT — IT IS THE BUG
--- CART-0813 FIXED. A callback opening on its caller's line is CONTAINED by that line
--- range, so a line-only test makes a function its own parent's sibling (or worse, a
--- self-loop). Both ends are compared with their columns. The extraction-time `fn_at`
--- compares the START side only and says its END side has never been observed to need
--- it — that is an OWNER query, where a late-ending function is the opposite error;
--- CONTAINMENT is symmetric and has no reason to pick a side.
---
--- ⚠ THE MODULE IS EXCLUDED FOR FREE: `by_file` is the DEFINITIONS axis and idx_node
--- never puts a `module` in it. That exclusion is what makes a nil answer meaningful —
--- a module spans its whole file, so including it would make every node enclosed and
--- "top level" unsayable.
---
--- Returns the node, or nil when the definition is at file scope (the common case).
function M.enclosing(id)
    local at = require 'cartograph.at'
    local x = M.node(id)
    if not (x and x.range and x.file) then return nil end
    local xsl, xsc = at.sl(x.range), at.sc(x.range)
    local xel, xec = at.el(x.range), at.ec(x.range)
    local best, bspan
    for _, n in ipairs(M.by_file[x.file] or {}) do
        if n.id ~= x.id and n.range then
            local sl, sc = at.sl(n.range), at.sc(n.range)
            local el, ec = at.el(n.range), at.ec(n.range)
            local starts_at_or_before = sl < xsl or (sl == xsl and sc <= xsc)
            local ends_at_or_after = el > xel or (el == xel and ec >= xec)
            -- (an IDENTICAL range is a PEER, never an encloser: two regions over the same lines enclosed each other,
            -- and a caller walking upward — e = enclosing(e.id) — cycled forever, CART-1679)
            local same = sl == xsl and sc == xsc and el == xel and ec == xec
            if starts_at_or_before and ends_at_or_after and not same then
                -- INNERMOST = the smallest span, lines first and columns as the
                -- tie-break: two definitions can share a line range and differ only
                -- in where they open (an inline callback inside a one-line wrapper).
                local span = (el - sl) * 1e6 + (ec - sc)
                if not bspan or span < bspan then best, bspan = n, span end
            end
        end
    end
    return best
end
--- Resolve a graph file key to a real path. A multi-root corpus (self://
--- loaded) carries a `roots` map: the key's first segment is a plugin
--- label (telescope.nvim/lua/…) that names the real directory. A plain
--- single-root graph just joins the key onto the root.
function M.abs(file) return M.abs_in(M.data, file) end

--- Same resolution against an explicit graph (load-time stamping runs before
--- the graph becomes M.data).
function M.abs_in(data, file)
    local roots = data and data.roots
    if roots then
        local label, rest = file:match('^([^/]+)/(.*)$')
        local base = label and roots[label]
        -- a root value may be a DIRECTORY (a string) or a CONTAINER (a table — an
        -- archive plus an in-container prefix). transport.join composes either, so
        -- "a path" stops being assumed here. n.file is unchanged in both cases,
        -- which is what keeps the first-segment label convention intact.
        if base then return require('cartograph.transport').join(base, rest) end
    end
    return data.root .. '/' .. file
end

function M.abspath(node) return M.abs(node.file) end

--- A node's file content, as lines — the ONE seam every DISPLAY read goes
--- through, so content acquisition is a single point a transport can later plug
--- into (disk now; a fetch/stream over the wire eventually). This is the
--- synchronous, pull-once case of the planned store.facts observable: it
--- resolves NOW when the bytes are local. Cached by mtime+size (re-reads free;
--- a save re-reads via the changed stamp), nil when unreadable.
function M.content(node)
    if not (node and node.file) then return nil end
    local file = node.file
    local path = M.abs(file)
    -- ★ THROUGH THE GRAPH'S OWN TRANSPORT (CART-1160 step 3): an OVERLAY world serves its edited files from memory,
    -- and every on-demand analysis (expr.of, narrow, optimize, trace, a planner's content read) must see THAT text,
    -- not the disk's — a tactic's chained preview plans step 2 against what step 1 would write. The stamp comes from
    -- the layer that serves the path, so an overlay's content hash never passes for the disk file it replaces.
    local T = require('cartograph.source').transport(M.data)
    local served = T.for_path and T.for_path(path)
    local stamp = (served and served.stamp and served.stamp(path)) or 'gone'
    local e = M._content_cache[file]
    if e and e.stamp == stamp then return e.lines or nil end
    local lines = false
    if stamp ~= 'gone' and served and served.name ~= 'disk' then
        -- a non-disk layer: its text, split with readfile's semantics (a CR of a CRLF pair dropped, no empty line
        -- after a final newline) so both substrates hand the same lines to the same consumer
        local text = T.read_source(path)
        if text then
            lines = vim.split(text, '\n', { plain = true })
            if lines[#lines] == '' then lines[#lines] = nil end
        end
        M._content_cache[file] = { stamp = stamp, lines = lines }
        return lines or nil
    end
    -- the READ deliberately stays vim.fn.readfile rather than transport.read:
    -- readfile drops a trailing empty line where splitting on '\n' keeps it, and
    -- these lines feed DISPLAY. Routing the stamp is what this seam needed; the
    -- read would need transport to offer readfile's exact line semantics first.
    --
    -- CART-0238: these lines are ALSO what the on-demand analysis rebuild parses
    -- (expr.of, narrow, optimize, trace), so they have to agree with the text
    -- EXTRACTION parsed. They do now — readfile strips the CR of a CRLF line and
    -- transport.read_source normalizes \r\n, leaving only that trailing empty line
    -- between them, which no node range addresses. They did NOT agree before v110,
    -- and no oracle could see it because both sides of each one read through the same
    -- one of these two paths. Do not "simplify" either side back to a bare read.
    if stamp ~= 'gone' then
        local ok, r = pcall(vim.fn.readfile, path); lines = ok and r or false
    end
    M._content_cache[file] = { stamp = stamp, lines = lines }
    return lines or nil
end

-- content-type of a file, for the (future) surface router — text goes to an
-- nvim buffer, markdown/html/… to a browser, etc.
local CTYPE = {
    lua = 'text/x-lua', c = 'text/x-c', h = 'text/x-c', cpp = 'text/x-c++',
    hpp = 'text/x-c++', cc = 'text/x-c++', py = 'text/x-python',
    js = 'text/javascript', ts = 'text/typescript', rb = 'text/x-ruby',
    php = 'text/x-php', hs = 'text/x-haskell', scm = 'text/x-scheme',
    go = 'text/x-go', rs = 'text/x-rust', java = 'text/x-java',
    md = 'text/markdown', html = 'text/html', json = 'application/json',
}
local function content_type(file)
    local ext = file and file:match('%.([%w]+)$')
    return (ext and CTYPE[ext:lower()]) or 'text/plain'
end

-- ── the facts observable ─────────────────────────────────────────────────────
-- store.facts(node, on_fact) is the ONE seam a context surface subscribes to.
-- A FACT is { kind, ctype?, data, state, provenance } where state ∈ present |
-- pending | failed | stale. Producers emit facts about a node — content now,
-- later live value / callers / runtime / etc. — SYNCHRONOUSLY when the answer is
-- local (the pull-once-synchronous case) or later on the main loop when a
-- transport has to fetch. pull-once = a producer that emits then stops; push =
-- one that keeps emitting; cancellation = unsubscribe. One primitive, all cases.
M._fact_producers = {}

--- Register a fact producer: { kind, produce = fn(node, emit) -> cancel? }.
--- `produce` calls emit(fact) zero or more times and may return a cancel fn.
function M.register_fact(p) M._fact_producers[#M._fact_producers + 1] = p end

--- Observe a node's facts. on_fact(fact) fires per fact as it arrives/updates
--- (inline for synchronous producers; later on the main loop for async ones).
--- Returns an unsubscribe fn (idempotent) — which IS cancellation: after it, no
--- producer can emit (a late async emit is dropped), so navigate-away cancels
--- in-flight work for free.
function M.facts(node, on_fact)
    if not (node and on_fact) then return function () end end
    local cancels, dead = {}, false
    local function emit(fact) if not dead then on_fact(fact) end end
    for _, p in ipairs(M._fact_producers) do
        local ok, cancel = pcall(p.produce, node, emit)
        if ok and type(cancel) == 'function' then cancels[#cancels + 1] = cancel end
    end
    return function ()
        if dead then return end
        dead = true
        for _, c in ipairs(cancels) do pcall(c) end
    end
end

-- the content producer: synchronous, disk-backed — the pull-once-sync case
M.register_fact {
    kind = 'content',
    produce = function (node, emit)
        if not (node and node.file) then return end
        local lines = M.content(node)
        emit {
            kind = 'content',
            ctype = content_type(node.file),
            state = lines and 'present' or 'failed',
            data = lines or nil,
            provenance = { source = (M.data and M.data.provider) or 'disk',
                fresh = true },
        }
    end,
}

--- THE MENTION POSTINGS ([[cartograph-merging-strategies]] index-and-reduce):
--- the INVERSE of data.names. The id pass already records, per file, that file's
--- eligible identifier set (`\31`-framed, sorted) and the cache persists it in
--- each per-file shard — so the INDEX half of index-and-reduce is on disk
--- already. What was missing is the direction a query wants: data.names answers
--- "does file F mention N", while every caller asks "which files mention N", and
--- got a linear scan over every file's name string. This inverts it ONCE.
---
--- PURE (reads no store state) so a caller holding its own graph — refresh,
--- mid-cycle, after it has dropped the changed files from data.names — can build
--- one over that table instead of the resident one.
---
--- Files are INDICES into the returned `files` array, not path strings: a name in
--- K files costs K integers rather than K string references, and since the array
--- is built over SORTED keys and filled in ascending order, every posting list is
--- already ascending — so mentioning() returns files sorted with no sort of its
--- own, matching the scan's contract exactly.
---
--- DEDUPE is DEFENSIVE, not load-bearing: the producer INTERNS each name into a
--- per-file pool (treesitter's `nidx`, so occurrences share one slot), which makes
--- every file's list distinct already — measured 0 repeated names across the
--- plugin's own 423 indexed files. But the scan contract is "each file at most
--- once", and that must not depend on an invariant two modules away, so the
--- `p[#p] ~= i` guard holds it locally for one comparison. Correct regardless of
--- the producer's order, since i only ever grows.
---@param names table|nil  file -> `\31`-framed identifier set (data.names)
---@return table  { post = name -> {file index}, files = {file}, index = file -> i,
---                 n_files = integer }
function M.build_postings(names)
    local files, nf = {}, 0
    for f in pairs(names or {}) do nf = nf + 1; files[nf] = f end
    table.sort(files)
    local post, index = {}, {}
    for i = 1, nf do
        index[files[i]] = i
        for nme in (names[files[i]]):gmatch('[^\31]+') do
            local p = post[nme]
            if not p then post[nme] = { i }
            elseif p[#p] ~= i then p[#p + 1] = i end
        end
    end
    return { post = post, files = files, index = index, n_files = nf }
end

--- The resident postings, built lazily on first query and cached until the next
--- ingest (generation-keyed, like M.topo) — so a streaming ingest pays nothing
--- until the graph settles and something asks.
function M.postings()
    if M._post_gen ~= M.generation then
        M._post = M.build_postings(M.data and M.data.names)
        M._post_gen = M.generation
    end
    return M._post
end

--- THE SCOPE PARTITION: file -> resolution scope, the same map the id pass /
--- mention reduce confine their matches by. Not carried on the graph, so it is
--- computed on demand from the module roster and cached generation-keyed — the
--- same on-demand-materialization shape as materialize_file_dataflow, and it uses
--- step 2's narrowing to ask for ONLY the scope half (`names = {}` empties the
--- name-keyed tables; `files` = the whole roster keeps every scope).
--- nil when no parsed language has a resolution boundary — then nothing is
--- confined, exactly as the reduce behaves with L.scopes nil.
function M.scopes()
    if M._scopes_gen ~= M.generation then
        M._scopes = nil
        if M.data and M.data.nodes then
            local roster = {}
            for _, n in ipairs(M.data.nodes) do
                if n.kind == 'module' then roster[n.file] = true end
            end
            M._scopes = M.data.scopes
                or require('cartograph.providers.treesitter')
                    .lookups(M.data.nodes, M.data.root,
                        { names = {}, files = roster }, nil, require('cartograph.source').transport(M.data)).scopes
        end
        M._scopes_gen = M.generation
    end
    return M._scopes
end

--- SCOPE-KEYED CANDIDATES (index-and-reduce step 3): attach the scope axis to a
--- postings object. PURE, like build_postings — a caller with its own graph can
--- pair its own postings with its own scope map.
---
--- WHY an axis and not a (scope, name) KEY TABLE, which is the obvious design: the
--- cost this saves is LOADING candidate files (each one's mention buffer), not
--- scanning the index. Filtering 4648 integers down to 82 is microseconds, while
--- loading 4648 files is the thing that makes a demand query unaffordable. So one
--- parallel array of interned scope ids — bounded by the DISTINCT scope count,
--- measured 3 (ghost) to 393 (server) — buys the same candidate reduction as a
--- second index that would have roughly doubled the postings.
---
--- Scope ids, not scope strings, so the per-file cost is one integer; id 0 means
--- "no scope", which must compare EQUAL to another no-scope file because that is
--- what the reduce does (nil ~= nil is false, so it does not drop).
---@param px table  a build_postings result
---@param scopes table|nil  file -> scope (M.scopes())
function M.scope_axis(px, scopes)
    if px.fscope or px.no_scopes then return px end
    if not scopes then px.no_scopes = true; return px end
    local sid, fscope, n = {}, {}, 0
    for i = 1, px.n_files do
        local sc = scopes[px.files[i]]
        if sc == nil then
            fscope[i] = 0
        else
            local id = sid[sc]
            if not id then n = n + 1; id = n; sid[sc] = id end
            fscope[i] = id
        end
    end
    px.sid, px.fscope, px.n_scopes = sid, fscope, n
    return px
end

--- Files mentioning `name` that could resolve AGAINST `from` — the postings list
--- confined to `from`'s scope. This is not an approximation of M.mentioning: it
--- pre-applies the cut the reduce makes anyway (a candidate whose scope differs
--- from the mention's is dropped — treesitter's id pass, `L.scopes[u.file] ~=
--- L.scopes[file]`), so the same candidates survive, just without loading the ones
--- that were always going to be discarded.
---
--- MEASURED reduction in candidates per mention (mean -> mean): server 494 -> 8.5,
--- ruby 16.9 -> 1.0 (its scope IS the file, so resolution never leaves it), go
--- 38.9 -> 2.7. On javascript it is 1.0x — `package.json` boundaries put ghost's
--- 1930 files in THREE scopes, so scope buys nothing there and the plain name
--- remains the only key. That is a property of the partition, not of this axis.
function M.mentioning_in(name, from)
    local px = M.scope_axis(M.postings(), M.scopes())
    if px.no_scopes then return M.mentioning(name) end -- nothing to confine by
    local p = px.post[name]
    if not p then return {} end
    -- `from`'s own scope id: via the index when it is an indexed file, else
    -- straight off the scope map (a file may hold no eligible mentions yet still
    -- have a scope). An id of -1 = a scope no indexed file shares → no candidate.
    local want
    local i0 = px.index[from]
    if i0 then
        want = px.fscope[i0]
    else
        local sc = (M.scopes() or {})[from]
        want = (sc == nil) and 0 or (px.sid[sc] or -1)
    end
    local out, files, fscope = {}, px.files, px.fscope
    for k = 1, #p do
        local i = p[k]
        if fscope[i] == want then out[#out + 1] = files[i] end
    end
    return out
end

--- The DIRECT-comparison reference for mentioning_in, the oracle its gate runs
--- against. Deliberately a different mechanism — string equality over the scope
--- map, no interning, no index, no parallel array — so the differential tests the
--- id machinery rather than restating it.
function M.mentioning_in_scan(name, from)
    local scopes = M.scopes()
    if not scopes then return M.mentioning(name) end
    local out = {}
    for _, f in ipairs(M.mentioning(name)) do
        if scopes[f] == scopes[from] then out[#out + 1] = f end
    end
    return out
end

--- Is there a mention index at all? An EMPTY result from M.mentioning is ambiguous
--- on its own — it means either "no file mentions this name" or "this graph has no
--- mention index to consult", and those are opposite claims. Callers that surface
--- the answer to a human MUST check this first and refuse rather than report zero.
---
--- The index is absent on: the THIN INDEX (index_only sets defs_only, which skips
--- the collect pass that builds it — measured 0 files vs a full extract's 20 on the
--- same tree), graphs predating the cache field, and languages opting out
--- (spec.name_index = false).
function M.has_mention_index()
    return next((M.data or {}).names or {}) ~= nil
end

--- Files whose identifier mention-index contains `name` (the id pass
--- records each file's identifier set). Empty when no file mentions it OR when
--- there is no index — see M.has_mention_index before reporting an empty result.
--- A postings lookup, not a corpus scan; M.mentioning_scan is the oracle.
function M.mentioning(name)
    local px = M.postings()
    local p = px.post[name]
    if not p then return {} end
    local out, files = {}, px.files
    for k = 1, #p do out[k] = files[p[k]] end
    return out
end

--- The pre-postings LINEAR SCAN, retained as the reference oracle for the
--- postings differential gate (tests/postings_spec, tools/postings.lua): a
--- differential test needs the previous answer to be RUNNABLE, not
--- re-implemented inside the spec — a re-implementation only ever falsifies
--- itself. Not a query path: O(files) per call, which is why M.mentioning
--- stopped using it.
function M.mentioning_scan(name)
    local out = {}
    local needle = '\31' .. name .. '\31'
    for f, s in pairs((M.data and M.data.names) or {}) do
        if s:find(needle, 1, true) then out[#out + 1] = f end
    end
    table.sort(out)
    return out
end

--- Has a parsed file changed on disk since its graph was made?
--- true/false when a stamp exists; nil = unknown (no stamp — MCP graphs,
--- frontier files, which validate through their own machinery).
function M.stale(file)
    local s = M.data and M.data.stamps and M.data.stamps[file]
    if not s then return nil end
    -- non-filesystem substrates (mcp://…) validate through their own
    -- transport at open time; a stat against their keys means nothing
    if (M.data.root or ''):match('^%w+://') then return nil end
    -- the layer that serves the file stamps it: an overlay world's file is judged against its own text
    local now = require('cartograph.source').transport(M.data).stamp(M.abs(file)) or 'gone'
    return now ~= s
end

-- ── the ACTIVE-BAND LENS (multi-band session, [[cartograph-multiband-session]]) ──
-- The store singleton IS a lens on the ACTIVE band; session.lua swaps bands by
-- capture()-ing this state and restore()-ing another's. Per-band = every DATA
-- field on M EXCEPT (a) the session-global UI wiring — subscribers, producers,
-- loc_provider belong to the lens, not a band, so they persist across swaps;
-- (b) the generation-keyed CACHES — _topo/_fold/_ws_bfs/_post/_scopes are rebuilt on demand,
-- and per-band generations can COLLIDE, so a swapped cache would be silently
-- stale. Single-band sessions never call these, so the common path is
-- byte-identical (the gating invariant).
--
-- ⚠⚠⚠ AND THE LIST BELOW READ AS CLOSED FOR AS LONG AS BANDS HAVE EXISTED, WHICH
-- IS WHY IT WAS WRONG (CART-0822). It enumerates THIS FILE'S caches. Seven more
-- generation-keyed caches lived as MODULE-LEVEL UPVALUES in six other modules —
-- lsp, clones (x2), characterize, portflow, panes/symbols (x2) — and
-- capture()/restore() iterate `pairs(M)`, so an upvalue in another module is
-- UNREACHABLE from here. Nothing was stale-but-empty: `var_by_name('cfg')`
-- returned band A's var NODE for band B's row, and descending it navigated into
-- the other corpus. Three of the seven sat on the AGENT path (mcpserve →
-- agent → lsp/clones), which is what made this the prerequisite for giving any
-- agent surface more than one root (CART-0823).
--
-- ★★★ SO THE FIX IS PLACEMENT, NOT A BETTER KEY, AND PLACEMENT IS WHAT FLIPS THE
-- DEFAULT. A module upvalue is invisible to the band mechanism and every new one
-- has to remember; a STORE FIELD is band-correct with no registration at all,
-- because capture() copies every field it is not told to skip. The rejected
-- alternative was keying each module cache on (root, generation) — the
-- capture_selft idiom — and it has a hole placement does not: close a band on
-- root R, reopen R later, and the generation RESTARTS, so (R, gen=1) matches a
-- cache built from the earlier tree. capture_selft gets away with root-keying
-- because it captures immediately after resolution; a long-lived memo does not.
-- A band-identity TOKEN was also rejected: capture/restore already IS the band
-- identity, and a second mechanism would need threading through the single-band
-- path, cache loads and self:// bands — new surface for this exact bug class.
M.SESSION_GLOBAL = { _subs = true, _redraw_subs = true, _hl_subs = true,
    _ctx_subs = true, _plan_subs = true, _fact_producers = true, loc_provider = true,
    _srccur_subs = true, -- (the source pane's cursor subscribers, CART-2089)
    -- _label_subs belongs here for the same reason as its siblings: a pane's
    -- subscription is SESSION wiring, not graph content, and leaving it out meant a
    -- re-ingest silently unwired the name pick (found by its own spec).
    _label_subs = true,
    -- the lens hooks are session wiring too: a restore that wiped them would stop re-pointing on the next one
    LENS_HOOKS = true }

--- ★ LENS HOOKS (CART-1159, CART-1160 step 1): state DERIVED from a graph but held OUTSIDE the store's own fields — a
--- module-level pointer into the active graph — must follow every lens change, or it keeps answering for the graph
--- that was active before. `at`'s coordinate columns were the one such pointer (CART-0822 re-homed six module caches
--- into BAND_TRANSIENT; the columns were missed because they are REPRESENTATION, not cache). Each hook is
--- `fn(data)`, called with the newly active graph after every restore.
M.LENS_HOOKS = { function (data) require('cartograph.at').repoint(data) end }
-- ⚠ EVERY GENERATION-KEYED DERIVED CACHE BELONGS HERE, wherever it is COMPUTED.
-- DROPPED on swap rather than snapshotted, deliberately and uniformly: all of
-- these are derived and rebuildable, and RAM is the admission control on a
-- multi-band session ([[cartograph-sweep-memory]]) — carrying N bands' clone
-- indexes (per-fn row exprs, seconds to build repo-wide) is the wrong trade.
-- Dropping costs a recompute; keeping a stale one costs a wrong answer.
-- ★ Uniform ON PURPOSE: a per-site keep-or-drop judgement is how the last eight
-- got decided one at a time. `effects.lua` uses the other correct placement
-- (`store._fx/_fxgen`, snapshotted per band) and is left alone — it is sound,
-- it is small, and re-deciding it is not this ticket.
M.BAND_TRANSIENT = { _topo = true, _fold = true, _topo_gen = true, _ws_bfs = true,
    _inc_scope = true,      -- atlas.lua      the include-scope index: who runs in the same request (CART-1903)
    _post = true, _post_gen = true, _scopes = true, _scopes_gen = true,
    -- CART-0822: re-homed from module-level upvalues in six other modules
    _diag = true,           -- lsp.lua        the lint run behind diagnostics
    _clone_idx = true,      -- clones.lua     the per-fn key index (the costly one)
    _clone_relpost = true,  -- clones.lua     the related-post index
    _field_reach = true,    -- characterize.lua
    _portflow = true,       -- portflow.lua   the whole port-flow analysis
    _short_idx = true,      -- panes/symbols.lua  shortest unambiguous file label
    _var_idx = true,        -- panes/symbols.lua  var node by name
    -- ⚠ CART-0823 found TWO MORE in agent.lua, and the CART-0822 fence could not
    -- see them: they were MODULE-TABLE fields (`M._graph_cache = …`), not
    -- file-scope locals, and each carried a VACUOUS second key — `c.store ==
    -- store` on a singleton module table is true forever. `_graph_doc` is the
    -- worse of the two: M.graph runs on every agent answer and stamps which BAND
    -- answered, so a stale one makes the envelope lie about its own provenance.
    _graph_doc = true,      -- agent.lua      the graph_info doc
    _refs_doc = true }      -- agent.lua      externals.references (whole-corpus reparse)

--- Snapshot the active band's per-band state (shallow — each band owns distinct
--- data/index tables, so sharing refs is correct; the caches are omitted and
--- rebuild on demand).
function M.capture()
    local rec = {}
    for k, v in pairs(M) do
        if type(v) ~= 'function' and not M.SESSION_GLOBAL[k] and not M.BAND_TRANSIENT[k] then
            rec[k] = v
        end
    end
    return rec
end

--- Make the lens show `rec` (a captured band). Clears the current per-band
--- fields first (so nothing bleeds from the outgoing band) — including the
--- transient caches, which then rebuild from the restored data.
function M.restore(rec)
    local kill = {}
    for k, v in pairs(M) do
        if type(v) ~= 'function' and not M.SESSION_GLOBAL[k] then kill[#kill + 1] = k end
    end
    for _, k in ipairs(kill) do M[k] = nil end
    for k, v in pairs(rec) do M[k] = v end
    for _, hook in ipairs(M.LENS_HOOKS) do hook(M.data) end
end

--- ★ A SCOPED LENS (CART-1160 step 2 — the first value-typed step toward mounts: capture is the caller's namespace as a
--- value, restore returns to it). Run `fn` against a SCRATCH graph ingested from `data` (an extraction), then make the
--- caller's graph active again — whether fn returned or raised. Nothing of the caller's graph is re-extracted: it was
--- never destroyed, only set aside. -> fn's results (a raise is re-raised after the restore)
function M.scoped(data, fn)
    local rec = M.capture()
    local okr, res = pcall(function ()
        M.ingest(data)
        -- (packed WITH its count: a nil among the returns — ok, nil, result — must not drop the ones after it)
        return (function (...) return { n = select('#', ...), ... } end)(fn()) -- (LuaJIT has no table.pack)
    end)
    M.restore(rec)
    if not okr then error(res, 0) end
    return unpack(res, 1, res.n)
end

return M
