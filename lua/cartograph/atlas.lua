-- The STATE ATLAS: every module var classified by its use-edge facts —
-- the write axis (rw), guard summaries (gw) and param predicates (gp)
-- composed into a state-discipline map ([[cartograph-write-axis]]):
--
--   const          no function writes it (init-time writes are not use
--                  edges, so 'const' means constant AFTER load)
--   dead           written, never read — dead state (or dynamic access
--                  the graph can't see: the ~ hedge, always spoken)
--   set-once       every write edge is all-set-once (gw=3): init-shaped
--                  state, writes COMMUTE
--   single-writer  one owning fn writes, others only read — an ownership
--                  invariant worth knowing when it breaks
--   multi-writer   contended state: the reorder/race attention list
--   unclassified   some use edge carries no rw (a language without the
--                  write classifier) — unknown, never guessed
--   unobserved     NO use edge at all, and no derived read when one was asked
--                  for: nothing was seen, so nothing is claimed (CART-0478)
--
-- Pure consumer: no extraction change, every fact already in the graph.

-- @langs any — `field_of` asks each language's spec (member / index positions), CART-1591
local M = {}

M.LABELS = { 'const', 'dead', 'set-once', 'single-writer', 'multi-writer',
    'unclassified', 'unobserved' }

-- ── WHY `unobserved` EXISTS (CART-0478) ─────────────────────────────────────
-- `nw == 0 -> const` was tested BEFORE any evidence check, so a var with NO use
-- edge of any kind -- nothing read, nothing written, nothing known -- got the
-- STRONGEST WORD ON THE LADDER. `const` is a positive claim about immutability,
-- and an empty set cannot support one: the honesty invariant is that ABSENCE IS
-- NOT EVIDENCE, violated here in the loudest possible way.
--
-- MEASURED, and the population is what makes this a fix rather than a downgrade.
-- Every zero-evidence var was labelled `const`, 605 of 605 on mantis:
--     corpus              vars   const today   zero evidence   asking keyaccess
--     mantisbt            2537   2044 (81%)         605              213
--     cartograph (lua)     847    691               1                1
--     grocy                171     92              29               29
--     jquery                41      2               0                0
-- The browser and the dead-state lint both ASK for derived reads, so what a reader
-- actually sees relabelled on mantis is 213 vars, not 605 -- the rest are `const`
-- with evidence behind them now (CART-0479 gave file-scope mentions an owner,
-- CART-0507 made string-keyed reads visible). Doing this ticket FIRST, before
-- either of those, would have hedged ~2000 knowable facts.
--
-- ★ IT IS A DIFFERENT FACT FROM `unclassified`, and the boundary is NO EDGES vs
-- UNREADABLE EDGES. jquery has 38 vars with edges whose `rw` is nil (javascript
-- ships no write classifier) -- those are `unclassified`, which already says
-- "unknown, never guessed", and NONE of them is unobserved. A probe that tested
-- `nr == 0 and nw == 0` instead conflated the two and reported jquery as 38
-- unobserved out of 41; the predicate is the EDGE COUNT, not the counters.

--- Classify one var by its use edges. Returns
--- { label, nr, nw, writers = {fn ids}, gw = min guard tier of writes }.
--- @param opts table|nil  { derived = true } -> also count STRING-KEYED reads
---   ([[cartograph-keyaccess]]). OPT-IN, and default-off is deliberate: this
---   consults an index that re-parses accessor files (~525 ms once on mantis),
---   and turning it on silently would change one caller's findings without anyone
---   deciding. A caller that wants the truth asks for it.
---
---   ★ WHAT IT ACTUALLY CHANGES, measured on mantis before it was built, because
---   the obvious guess was wrong: the ladder tests `nw == 0 -> const` BEFORE
---   `nr == 0 -> dead`, so the 392 vars whose only readers are string-keyed were
---   already `const` and STAY `const`. What they gain is EVIDENCE -- `const` on
---   nothing becomes `const` on seven reads, which is the distinction CART-0478
---   exists to make. The label-flip population (`dead` -> a writer label, i.e. a
---   var written by a fn and read only by key) is exactly ONE var on mantis.
---   Small, and still worth wiring: a promise rule that ignores refuting evidence
---   it could have consulted is wrong, not conservative.
-- ── THE INCLUDE SCOPE (CART-1903, the conditional promise's step 2) ─────────
-- In a language whose included file runs in its includer's scope (spec.include_shares_scope: php), a file-level
-- variable is shared with every file run in the SAME REQUEST: the files that include it, transitively, and everything
-- those or it include — file-site include edges only (an include inside a function makes the included file that
-- function's locals). A function there writing the same name writes this variable, though its edge lands on that file's
-- own twin node (each file mints its own). So a write claim about the variable stands on those files: the twins' writers
-- ARE its writers (found evidence: the label moves), and the files are the claim's premises (a premise record,
-- CART-1902) — never discharged from a one-file look, since not finding a write is not proof of none.
-- An APERTURE — an include import_fold could not resolve, outside an includer's body (node.incl.i, CART-2126) — may
-- include any file, so the record is INCOMPLETE where one exists: premise.promotable refuses it. The label is not wiped:
-- whether it should speak differently under an aperture is a vocabulary question, as CART-0534's was.
-- MEASURED on mantisbt (513 files): 349 file-site include edges, 2,218 variables in a shared scope; 4 write claims a
-- twin's writers contradict (3 const, 1 unobserved); 14 computed includes the fold leaves, of which those in includer
-- bodies are no aperture.
local function inc_index(store)
    local c = store._inc_scope
    if c and c.gen == store.generation then return c end
    local fwd, rev, folded = {}, {}, {}
    for _, e in ipairs(store.data.edges or {}) do
        if e.kind == 'import' then
            if e.site == 'file' then
                fwd[e.from] = fwd[e.from] or {}; fwd[e.from][e.to] = true
                rev[e.to] = rev[e.to] or {}; rev[e.to][e.from] = true
            end
            -- (an import edge AT a computed path's line: the fold resolved it, CART-0944 — no aperture)
            local a = e.at and e.at[1]
            local l = a and require('cartograph.at').sl(a) -- (a site is folded or a table: the accessor reads both)
            if l then folded[e.from .. '\31' .. l] = true end
        end
    end
    local apert = {}
    for _, n in ipairs(store.data.nodes or {}) do
        if n.kind == 'module' and n.apertures then
            for _, a in ipairs(n.apertures) do
                if a.rule == 'computed-include' and not folded[n.file .. '\31' .. a.line] then
                    -- (inside an includer's body: its calls name the path, CART-2126 — enumerable, no aperture)
                    local covered = false
                    for _, d in ipairs(store.defs_at and store.defs_at(n.file, a.line + 1) or {}) do
                        if d.incl and d.incl.i then covered = true; break end
                    end
                    if not covered then apert[#apert + 1] = { file = n.file, line = a.line + 1 } end
                end
            end
        end
    end
    c = { gen = store.generation, fwd = fwd, rev = rev, apert = apert, memo = {} }
    store._inc_scope = c
    return c
end
local function reach(start, g)
    local seen, stack = {}, {}
    for f in pairs(start) do seen[f] = true; stack[#stack + 1] = f end
    while #stack > 0 do
        local x = table.remove(stack)
        for y in pairs(g[x] or {}) do if not seen[y] then seen[y] = true; stack[#stack + 1] = y end end
    end
    return seen
end
--- the files run in the same request as `file` (itself excluded), sorted
function M.include_scope(store, file)
    local ix = inc_index(store)
    local m = ix.memo[file]
    if m then return m, ix end
    local all = reach(reach({ [file] = true }, ix.rev), ix.fwd)
    all[file] = nil
    m = {}
    for f in pairs(all) do m[#m + 1] = f end
    table.sort(m)
    ix.memo[file] = m
    return m, ix
end

function M.classify(store, id, opts)
    local nr, nw, unk, gwmin = 0, 0, false, nil
    local writers = {}
    local nedge = 0
    -- ★ A REBIND IS NOT A MUTATION THROUGH THE BINDING (CART-0534). The edge's `rw` is the union over its occurrences,
    -- so `T.x = 1` and `T = {}` were the same fact here — and 154 `final` server vars (a rebind is a compile error)
    -- read as written. The edge's `flds` (field -> packed rw + gw*4, '' = the whole var) splits them: a write on a NAMED
    -- field mutated the object; a write on '' — or an edge with no field facts at all — wrote the binding.
    local nrb, nmut = 0, 0
    for _, u in ipairs(store.topo():var_used_by_detail(id)) do
        nedge = nedge + 1
        local rw = u.rw
        if not rw then
            unk = true
        else
            if rw == 1 or rw == 3 then nr = nr + 1 end
            if rw >= 2 then
                nw = nw + 1
                writers[nw] = u.from
                local g = u.gw or 1
                if not gwmin or g < gwmin then gwmin = g end
                local whole = not u.flds or (u.flds[''] and u.flds[''] % 4 >= 2)
                if whole then nrb = nrb + 1 else nmut = nmut + 1 end
            end
        end
    end
    -- WRITERS THROUGH A PARAMETER (CART-1670): a function handing this var to a callee that mutates that param
    -- writes it, though no write edge says so — the edge is the callee's, on its own param. Counted as writers
    -- (`nwi` of them), unguarded: a const / single-writer claim that ignored them was wrong, not conservative.
    -- opts.indirect = false: the edges alone
    local nwi = 0
    if not (opts and opts.indirect == false) then
        local seenw = {}
        for _, w in ipairs(writers) do seenw[w] = true end
        for fid in pairs(require('cartograph.effects').indirect_writers(store)[id] or {}) do
            if not seenw[fid] then
                seenw[fid] = true
                nw = nw + 1; nwi = nwi + 1
                nmut = nmut + 1 -- (a callee writing through its PARAMETER mutates the object; it cannot rebind our var)
                writers[nw] = fid
                gwmin = math.min(gwmin or 1, 1)
            end
        end
    end
    -- ★ THE INCLUDE SCOPE (CART-1903, above): a twin's writers are this variable's writers; the request's files are the
    -- write claim's premises. opts.noinclude: the variable's own edges only (the twin's classification, here)
    local inc
    local node = not (opts and opts.noinclude) and store.node and store.node(id)
    if node and node.kind == 'var' and node.file then
        local ts = require 'cartograph.providers.treesitter'
        local lang = ts.lang_of(node.file)
        local sp = lang and ts.spec[lang]
        if sp and sp.include_shares_scope then
            local scope, ix = M.include_scope(store, node.file)
            if #scope > 0 or #ix.apert > 0 then
                local inscope = {}
                for _, f in ipairs(scope) do inscope[f] = true end
                local nm = (node.name or ''):gsub('^%$', '')
                local seenw, via = {}, {}
                for _, w in ipairs(writers) do seenw[w] = true end
                for _, f in ipairs(scope) do
                    for _, n2 in ipairs(store.by_file and store.by_file[f] or {}) do
                        if n2.kind == 'var' and n2.id ~= id and (n2.name or ''):gsub('^%$', '') == nm then
                            local tw = M.classify(store, n2.id, { noinclude = true, indirect = opts and opts.indirect })
                            for _, w in ipairs(tw.writers or {}) do
                                -- (a FUNCTION writes the shared variable only where it declares it `global`: the
                                -- same-file link, CART-2076, also joins a plain function local to the file's var — a
                                -- top-level writer of a shared-scope file writes the global itself)
                                local wn = store.node(w)
                                local glob = true
                                if wn and (wn.kind == 'function' or wn.kind == 'method') then
                                    glob = false
                                    for _, g in ipairs(wn.globals or {}) do if g == nm then glob = true; break end end
                                end
                                if glob and not seenw[w] then
                                    seenw[w] = true
                                    nw = nw + 1; writers[nw] = w; via[#via + 1] = w
                                    nmut = nmut + 1
                                    gwmin = math.min(gwmin or (tw.gw or 1), tw.gw or 1)
                                end
                            end
                        end
                    end
                end
                local ps = {}
                for _, f in ipairs(scope) do ps[#ps + 1] = { kind = 'include-scope', at = f, discharge = 'writes no $' .. nm .. ' in a function' } end
                local rec = require('cartograph.premise').record('no write of $' .. nm .. ' through a shared include scope', ps)
                -- (an aperture may include this file: who else shares its scope is not enumerable)
                if #ix.apert > 0 then rec.complete, rec.apertures = false, ix.apert end
                if #via > 0 then rec.refuted = via end
                nedge = nedge + #via -- (a writer found through a twin is EVIDENCE: no longer `unobserved`)
                inc = { demands = rec, via = #via > 0 and via or nil }
            end
        end
    end
    -- derived reads are READS: a call with a literal key was SEEN, so each is a
    -- witness, and they enter the ladder on the same footing. They are counted
    -- separately as well (`dnr`) because a reader is owed the difference between a
    -- read spelled as an identifier and one spelled as data -- the label does not
    -- carry it, the rows do.
    local dnr = 0
    if opts and opts.derived then
        dnr = #require('cartograph.keyaccess').reads_of(store, id)
        nr = nr + dnr
    end
    local label
    -- THE EVIDENCE CHECK COMES FIRST. Everything below it reads a COUNT, and a
    -- count of zero over an empty set is not a fact about the code.
    if nedge == 0 and dnr == 0 then label = 'unobserved'
    elseif unk then label = 'unclassified'
    elseif nw == 0 then label = 'const'
    elseif nr == 0 then label = 'dead'
    elseif gwmin == 3 then label = 'set-once'
    elseif nw == 1 then label = 'single-writer'
    else label = 'multi-writer' end
    -- NO `~` ON THE LABEL, deliberately. A derived read does not weaken `const`:
    -- reads never threaten constancy, writes do, and there are none. What the
    -- reads change is const-on-nothing -> const-with-evidence, a STRENGTHENING.
    -- So the honest surface is a count ("const · 7 reads (7 via config_get)") and
    -- per-row marks, not a hedge glyph implying doubt about the label.
    -- `rebinds` / `mutations` split `nw` (CART-0534); the LABEL is unchanged — what to call "never rebound, object
    -- mutated" is a browser vocabulary decision the ticket leaves with the user
    return { label = label, nr = nr, nw = nw, nwi = nwi > 0 and nwi or nil, writers = writers, gw = gwmin,
        dnr = dnr > 0 and dnr or nil, rebinds = nrb, mutations = nmut,
        -- (the include scope, CART-1903: `demands` is the write claim's premise record — the request's files, complete
        -- unless an aperture exists; `via` the writers found through a twin in it)
        include = inc }
end

-- ── the FIELD atlas: one var, decomposed per field, on demand ────────────
-- Fields are not nodes — the edge facts aggregate over them (`state` is
-- multi-writer even when x has one owner and y is set-once). This
-- re-parses the var's consumer files (the detail.lua pattern) and reruns
-- the SAME write/guard classifiers on the live nodes, grouped by the
-- occurrence's immediate field. Whole-var accesses (`f(state)`,
-- `pairs(state)`, rebinds) land in the '(whole)' bucket; a whole-var
-- WRITE hedges every field claim (it could have written anything).

local function ext_spec(file)
    local ts = require 'cartograph.providers.treesitter'
    local ext = file:match('%.([%w_]+)$')
    if not ext then return nil end
    for lang, spec in pairs(ts.spec) do
        for _, e in ipairs(spec.exts or {}) do
            if e == ext then return lang, spec end
        end
    end
end

-- the immediate field of a base-var occurrence, or nil for a whole-var use: the SAME accessor the use edges' flds
-- come from (providers/treesitter.lua mention_field over the spec's member / index positions). atlas kept its own
-- lua / php list, so a python / js / java / go / rust field write landed in the WHOLE bucket — read as a rebind that
-- hedges every field claim — while e.flds named the field (CART-1591)
local function field_of(c, n, src, spec)
    if not n then return nil end
    return require('cartograph.providers.treesitter')._mention_field(c, n, src, spec.member_positions, spec.index_positions)
end

--- Per-field classification of one var. `cache` (optional) shares parsed
--- trees across calls (the census sweep). Returns nil, why on refusal.
--- { fields = { name -> {label, nr, nw, writers={set}, hedged} },
---   whole = { nr, nw }, files = n }
function M.fields(store, id, cache)
    local ts = require 'cartograph.providers.treesitter'
    local atr = require 'cartograph.at'
    local uses = store.topo():var_used_by_detail(id)
    if #uses == 0 then return nil, 'no uses' end
    cache = cache or {}
    local fields, whole = {}, { nr = 0, nw = 0, writers = {} } -- (whole.writers: who REBINDS the table — CART-1447's owning scope)
    for _, u in ipairs(uses) do
        local fn = store.node(u.from)
        local file = fn and fn.file
        if file then
            local entry = cache[file]
            if entry == nil then
                local lang, spec = ext_spec(file)
                if lang and spec and spec.is_write then
                    local fd = io.open(store.abs(file), 'r')
                    if fd then
                        local src = fd:read('*a')
                        fd:close()
                        -- (repaired as extraction repaired it, CART-0441)
                        local parser = require('cartograph.providers.treesitter').repaired_parser(src, lang, store.data and store.data.packs)
                        if parser then
                            local okt, tree = pcall(function ()
                                return parser:parse()[1]
                            end)
                            if okt and tree then
                                entry = { root = tree:root(), src = src, spec = spec }
                            end
                        end
                    end
                end
                entry = entry or false
                cache[file] = entry
            end
            if entry then
                local root, src, spec = entry.root, entry.src, entry.spec
                for _, r in ipairs(u.at or {}) do
                    local sl, sc = atr.sl(r), atr.sc(r)
                    local c = root:named_descendant_for_range(sl, sc, sl, sc + 1)
                    if c then
                        local n = c:parent()
                        local f = field_of(c, n, src, spec)
                        local w, wf, wr
                        if n then w, wf, wr = spec.is_write(c, n, src) end
                        f = wf or f -- (a memo call names the field it writes: a dynamic key, CART-1585)
                        if not f then
                            if w then whole.nw = whole.nw + 1; whole.writers[u.from] = true
                            else whole.nr = whole.nr + 1 end
                            if w and wr then whole.nr = whole.nr + 1 end -- (a memo call reads the slot it tests)
                        else
                            local rec = fields[f]
                            if not rec then
                                rec = { nr = 0, nw = 0, writers = {}, gw = nil }
                                fields[f] = rec
                            end
                            if w then
                                rec.nw = rec.nw + 1
                                rec.writers[u.from] = true
                                local g = spec.guards
                                    and ts.guard_class(c, n, src, spec.guards) + 1
                                    or 1
                                if not rec.gw or g < rec.gw then rec.gw = g end
                                if wr then rec.nr = rec.nr + 1 end -- (a memo call returns the slot: it reads too)
                            else
                                rec.nr = rec.nr + 1
                            end
                        end
                    end
                end
            end
        end
    end
    local nfiles = 0
    for _, e in pairs(cache) do if e then nfiles = nfiles + 1 end end
    for _, rec in pairs(fields) do
        local nwriters = 0
        for _ in pairs(rec.writers) do nwriters = nwriters + 1 end
        if rec.nw == 0 then rec.label = rec.nr > 0 and 'const' or 'const'
        elseif rec.nr == 0 then rec.label = 'dead'
        elseif rec.gw == 3 then rec.label = 'set-once'
        elseif nwriters == 1 then rec.label = 'single-writer'
        else rec.label = 'multi-writer' end
        rec.nwriters = nwriters
        -- a whole-var write could touch ANY field: every claim hedged
        if whole.nw > 0 then rec.hedged = true end
    end
    return { fields = fields, whole = whole, files = nfiles }
end

--- The whole graph's census: counts per label + the var lists.
---
--- WHAT IT EXCLUDES IS THE TEST BELOW, AND ONLY THAT (read it, do not trust a
--- summary here): `n.sql`, `n.ctype`, and the `sql::` id prefix. That pair is
--- the RESOLVER's var vocabulary (treesitter.lua), copied here — and copying
--- it was the mistake, because the resolver runs BEFORE any post-pass adapter
--- attaches and this does not. So this is NOT "synthetic/browse-only vars are
--- excluded", as it used to claim: the adapter-minted `kind='var'` entities
--- (django `route::`, symfony `sfroute::`, ansible `handler::`/`ansvar::`,
--- dblink's imported tables) carry their own marker fields, are named in no
--- list here, and therefore ARE counted and classified on the write axis.
--- They have `use` edges and no writes by construction, so they land on
--- `const` or `unobserved` and inflate those buckets — which matters because
--- this census feeds the `dead-state` lint's population. Known wart, not a
--- design: see kb `synthetic-var-node-families` for the family roster and the
--- other two filters that each hand-list a different subset.
--- @param opts table|nil  threaded to classify (see `derived`)
function M.census(store, opts)
    local counts, vars = {}, {}
    for _, l in ipairs(M.LABELS) do counts[l] = 0; vars[l] = {} end
    local total = 0
    for _, n in ipairs(store.data.nodes) do
        if n.kind == 'var' and not n.sql and not n.ctype
            and n.id:sub(1, 5) ~= 'sql::' then
            total = total + 1
            local c = M.classify(store, n.id, opts)
            counts[c.label] = counts[c.label] + 1
            table.insert(vars[c.label], { id = n.id, name = n.name,
                file = n.file, nr = c.nr, nw = c.nw, dnr = c.dnr })
        end
    end
    return { total = total, counts = counts, vars = vars }
end

return M
