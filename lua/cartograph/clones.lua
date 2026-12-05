-- Exact-structural clone detection ([[cartograph-record-fold-arc]] near-clone arc,
-- the EXACT tier). Rides the shipped expression-IR (cartograph.expr): two functions
-- are exact-structural clones iff their per-row canonical key SEQUENCES are equal.
--
-- The key is ALPHA-INVARIANT on locals: a `name` node whose name is a param or a
-- df-def of the function is renamed to a first-occurrence positional slot (#1, #2, …),
-- numbered over the whole function so a given local is one slot everywhere. Callees,
-- globals, field names, operators, and literals are kept VERBATIM — they are the
-- discriminating signal, so `f(a,b)` and `g(a,b)` never collide (unlike the df-shape
-- signature in greenspun.clones, which sees only def/use counts + deps + callees and
-- needs a heuristic gate to suppress coincidences). This tier is exact — a difference of
-- one statement makes the sequences differ; catching those is the banked NEAR-clone tier
-- (AST anti-unification), which this substrate feeds.
--
-- SCOPE (honest): (1) re-uses expr.of per function (one whole-file re-parse each —
-- ~5ms/fn, fine for an on-demand tool, not a hot path). (2) locals = params ∪ df-defs ∪
-- the spec-declared LOOP BINDERS (`with_binders`, the anti-unifier's walk since CART-0876
-- and the row key's since CART-0705). A language that declares no `binders` (python,
-- CART-1973) still keys its loop variable as a literal name: that only SPLITS a real
-- clone, never merges — a missed local keeps its NAME. (3)
-- FUNCTION-granular; block/window granularity (a clone inside one function, e.g. the
-- provider's resolve logic shared by extract & relink) is M.blocks, keyed by the same
-- variant relation over a window of rows (CART-1412).

local expr = require 'cartograph.expr'
local at = require 'cartograph.at'
local shortlist = require 'cartograph.shortlist'

local M = {}

local with_binders -- (defined with binder_rule below; fn_rows widens its locals with it, CART-0705)
local field_bound -- (likewise; the tree-side half for field-declared binders, CART-1973)

-- a function body's ROWS: (nrows, lines, nparams, exprs, locals, params) or nil when it has none. exprs/locals feed
-- the variant key, the near tier's relative keys and the anti-unifier.
-- ★ ROWS ARE A VIEW (CART-1412, USER 2026-10-03: "keeping rows as a view"): a row is a kid of the function's term
-- (`alg.fn_term`), keyed by what reads it — the exact tier by the variant relation over the whole function, the near
-- tier by its relative key (equal to the row term's id: partition-join, 3 corpora). The per-row keys this used to
-- build — canon over a slot map SHARED across the function, so a row's key depended on the rows before it — had no
-- reader left once the exact tier moved, and the inverted index built from them was never read at all.
local function fn_rows(eo)
    local stmts = eo and eo.fl and eo.fl.stmts
    if not stmts or #stmts == 0 then return nil end
    local locals, params = {}, {}
    -- ⚠ THE PARAMS ARE KEPT APART AS WELL AS MERGED. `locals` answers "is this name
    -- bound in the body"; `params` answers "does the CALL SITE hold this value" — a
    -- different question, and the one an extraction has to ask, because a helper
    -- carrying the shared statements takes a body local WITH it (CART-0876 item 2).
    --
    -- ⚠⚠ AND IT IS "ASSIGNED ONCE", NOT "IS A PARAMETER". `opts = opts or {}` on the
    -- first line is the commonest idiom in this language — 230 of our own 4138
    -- functions (5.6%) redefine a parameter. If that row is inside the lifted region
    -- the helper carries the reassignment, while the call site would pass the INCOMING
    -- value: the hole would read one thing and the original another. A parameter the
    -- body ever redefines therefore drops out of the call-site-safe set. This is
    -- conservative — a redefinition AFTER the hole's row is harmless and still drops
    -- it — and conservative here means falling back to the struct hole and the
    -- function parameter Mer-S derives, which is the safe direction.
    for _, p in ipairs(eo.fl.params or {}) do locals[p] = true; params[p] = true end
    for _, s in ipairs(stmts) do
        for _, d in ipairs(s.def or {}) do locals[d] = true; params[d] = nil end
    end
    local lines, exprs, spans, parents, pols = {}, {}, {}, {}, {}
    for _, s in ipairs(stmts) do
        lines[#lines + 1] = s.l
        -- (the row's statement span and its parent row, CART-1155: a repetition hole's run is spliced by them —
        -- `false` where a row has none, so the lists stay aligned with `exprs`)
        spans[#spans + 1] = s.at or false
        parents[#parents + 1] = s.parent or 0
        -- (and its REGION under that parent: an `if`'s then- and else-rows share the parent, told apart by pol)
        pols[#pols + 1] = s.pol or false
        -- ⚠ `or false`, NEVER A HOLE (CART-1417): a statement with no expression appended NOTHING, so `exprs` came out
        -- shorter than `keys`/`lines` and every later row was index-shifted — near_report printed the wrong line as
        -- "differs", rel_keys (ipairs) stopped at the gap, and the variant key dropped the row canon kept as '~'.
        -- MEASURED: 31 of 6061 functions on our tree, 183 of 3047 on elasticsearch's `common`. Every reader tests a
        -- row for truth (rel_keys' '~', row_term -> 'row~', anti_unify_row's norow guard, ho_row_parts).
        exprs[#exprs + 1] = s.expr or false
    end
    -- ★ THE LOOP BINDERS ARE LOCALS IN THE KEY TOO (CART-0705, CART-0962). df records `for i, item in …` as USES only,
    -- so a loop variable stayed a literal name in every row key and two loops differing only in its spelling SPLIT —
    -- selectively against the query agents send most ("two loops over the same structure that drifted"). The same
    -- spec-declared walk the anti-unifier has read since CART-0876, so key and hole agree on what a binder is; it
    -- never takes the iterated expression or a numeric bound, the one error that would MERGE. A binder that rebinds a
    -- parameter's name is a redefinition: it leaves the call-site-safe set like any other.
    local wb = with_binders(exprs, eo.lang, locals)
    if wb ~= locals then
        for n in pairs(wb) do locals[n] = true; params[n] = nil end
    end
    -- ★ AND THE BINDERS ONLY THE TREE CAN SEE (CART-1973): a FIELD-declared binder names its bound child by grammar
    -- field, which the IR drops — and python's IR has no loop node at all (the header is flattened into rows), so the
    -- walk above finds nothing there. These come from the tree, the field honoured, and from field-declared binders
    -- and `tree = true` ones (lua's generic for, whose one-variable list the IR collapses, CART-2328) ONLY: an
    -- unfielded one (js `for (const g of xs)`) would also bind the iterated bare name on the tree.
    for n in pairs(field_bound(eo)) do locals[n] = true; params[n] = nil end
    return #stmts, lines, #(eo.fl.params or {}), exprs, locals, params, { spans = spans, parents = parents, pols = pols }
end

--- ★ THE EXACT TIER'S KEY IS THE ALGEBRA'S VARIANT RELATION (CART-1412): the function as ONE term, its locals as
--- holes named after them (`alg.term`'s `lmode = 'holes'`), hashed modulo a consistent renaming of those holes —
--- which is what `canon`'s first-occurrence slots computed by hand. ACCEPTED as PARTITIONS (the keys differ by
--- construction) before the swap: the same exact-clone classes as canon on 4 corpora — lua/cartograph 77 classes /
--- 190 fns, Skada 60/163, TSM 146/322, discourse 28/88 — 0 split, 0 merged.
--- ⚠ COST, ACCEPTED BY THE USER (2026-10-03): 5.6-7x canon per function, paid once per function per index
--- generation (cached on the index record), never per query. Interning and fusion are CART-1412 / CART-1416.
--- ⚠ IT RAISES when the algebra cannot build the term: `hash(nil)` is one fixed id, and every function would key alike.
local function variant_key(f)
    if f.vkey then return f.vkey end
    local alg = require 'cartograph.algebra'
    local A = alg.load()
    local t = A and alg.fn_term { exprs = f.exprs, locals = f.locals, lmode = 'holes' }
    if not t then error('clones: the algebra cannot build a function term: ' .. tostring(select(2, alg.available()))) end
    -- (interned in the index generation's ID SCOPE when the record carries one — every key exact() groups by comes
    -- from that one scope; an ad-hoc record (M.signature) keeps the digest — CART-1412)
    f.vkey = ('p%d|%s'):format(f.nparams or 0, A.equality('variant').hash(t, nil, f.idscope))
    return f.vkey
end

--- The alpha-invariant structural signature of a function's body: its parameter count and its body modulo a
--- consistent renaming of locals (`variant_key`). `eo` is the result of expr.of(store, id). Returns (sig_string,
--- nrows) or nil when the body has no harvestable rows.
function M.signature(eo)
    local nrows, _, nparams, exprs, locals = fn_rows(eo)
    if not nrows then return nil end
    return variant_key({ exprs = exprs, locals = locals, nparams = nparams }), nrows
end

-- The per-fn key index is the costly part of clone detection (one expr.of per function
-- ~5ms → seconds repo-wide). Build it ONCE and cache by store.generation so every tier
-- (exact / block / near) and every focused/repeat query is instant after the first build
-- — the interactivity pattern ([[cartograph-interactive-analysis]]: amortize costly
-- analysis so the on-demand path is cheap). Generation bumps on any graph change (store
-- ingest) → sound eviction. Floored at 2 rows (a 0-1 stmt body can't be any tier's clone);
-- each tier applies its own min_rows over the cached fns. Each fn record carries keys +
-- lines + the row exprs (near anti-unifier) + locals + nparams + def line.
-- ⚠ ON THE STORE, NOT A MODULE UPVALUE (CART-0822). A module-level cache is
-- INVISIBLE to session.capture()/restore(), which iterate the store's own
-- fields, so two bands whose per-band generations collided read each other's
-- answer. A store field listed in store.BAND_TRANSIENT is dropped on every band
-- swap, with no registration beyond that one line.
-- ★ ON THE AGENT PATH TOO (agent.lua requires cartograph.clones), and this is
-- the ticket's named instance: build_index returning the PREVIOUS root's
-- function set, which every clone tier then reports pairs over.
local INDEX_FLOOR = 2

-- ★ `all` (CART-1427): every function with a row, the index's records below its floor included — what collect_fns
-- reads (the block, subterm and row-drift tiers) instead of calling expr.of again per function per tier. expr.of was
-- 51% of a warm clone workload on TSM, each function derived three times; the floor still filters what exact / near see
-- ★★ WHAT THE INDEX COULD NOT SEE IS PART OF THE INDEX (CART-0733). A function in a language with no expression IR
-- (expr.lang_of nil: haskell's df is a custom hook with no body, scheme has neither) never reaches fn_rows, and every
-- tier then answered ZERO for it -- 1693 of 1696 haskell functions, 2212 of 2212 scheme, read as "no clones here".
-- `cov` counts them per parse language, so a reader can tell "nothing matched" from "nothing was compared".
local function build_index(store)
    local c = store._clone_idx
    if c and c.gen == store.generation then
        return c.fns, c.all, c.cov
    end
    local fns, all = {}, {}
    local cov = { functions = 0, indexed = 0, uncovered = {}, n_uncovered = 0 }
    local ts
    -- ★ ONE ID SCOPE PER INDEX GENERATION (CART-1412): the exact tier's variant keys and the near tier's row keys are
    -- compared ACROSS functions, so they are interned in one scope, which dies with the generation's index
    local idscope = require('cartograph.algebra').load().id_scope()
    for _, n in ipairs(store.data.nodes) do
        if (n.kind == 'function' or n.kind == 'method') and n.file then
            cov.functions = cov.functions + 1
            if not expr.lang_of(n.file) then
                ts = ts or require 'cartograph.providers.treesitter'
                local k = (ts.is_container(n.file) and 'container') or ts.parse_lang(n.file) or 'unparsed'
                cov.uncovered[k] = (cov.uncovered[k] or 0) + 1
                cov.n_uncovered = cov.n_uncovered + 1
            end
            local ok, eo = pcall(expr.of, store, n.id)
            if ok and eo then
                local nrows, lines, nparams, exprs, locals, params, pos = fn_rows(eo)
                if nrows then
                    local rec = { id = n.id, name = n.name, file = n.file,
                        nrows = nrows, lines = lines, exprs = exprs, locals = locals, idscope = idscope,
                        params = params, spans = pos.spans, parents = pos.parents, pols = pos.pols,
                        nparams = nparams, line = n.range and (at.sl(n.range) + 1) or 0 }
                    all[#all + 1] = rec
                    if nrows >= INDEX_FLOOR then fns[#fns + 1] = rec end
                end
            end
        end
    end
    cov.indexed = #all
    store._clone_idx = { gen = store.generation, fns = fns, all = all, cov = cov }
    return fns, all, cov
end

--- What the clone index SAW (CART-0733): { functions, indexed, uncovered = { [parse lang] = n }, n_uncovered }.
--- `indexed` = functions with at least one row (every tier's population); `uncovered` = functions whose language has
--- no expression IR, so no tier compared them. Rides the generation-cached index.
function M.coverage(store)
    local _, _, cov = build_index(store)
    return cov
end

--- Exact-structural clone GROUPS across the store's functions. Returns a list of groups,
--- each { nrows = N, [1..] = {id, name, file, line} }, sorted by (size desc, nrows desc).
--- opts.min_rows (default 3) filters trivial bodies. Rides the generation-cached index.
function M.exact(store, opts)
    local min_rows = (opts and opts.min_rows) or 3
    local groups = {}
    local fns = build_index(store)
    for _, f in ipairs(fns) do
        if f.nrows >= min_rows then
            local sig = variant_key(f)
            local g = groups[sig]
            if not g then g = { nrows = f.nrows }; groups[sig] = g end
            g[#g + 1] = { id = f.id, name = f.name, file = f.file, line = f.line }
        end
    end
    local out = {}
    for _, g in pairs(groups) do
        if #g >= 2 then
            table.sort(g, function (a, b)
                if a.file ~= b.file then return a.file < b.file end
                return (a.line or 0) < (b.line or 0)
            end)
            out[#out + 1] = g
        end
    end
    -- ⚠ A TOTAL ORDER (CART-1412): size and row count tie often, and the tie fell to pairs() over the signature keys —
    -- so the report's order depended on how a key is SPELLED (a digest, an interned id). The first member breaks it:
    -- each group's members are already sorted by file and line.
    table.sort(out, function (a, b)
        if #a ~= #b then return #a > #b end
        if a.nrows ~= b.nrows then return a.nrows > b.nrows end
        if a[1].file ~= b[1].file then return a[1].file < b[1].file end
        return (a[1].line or 0) < (b[1].line or 0)
    end)
    return out
end

-- ── block/window tier ───────────────────────────────────────────────────────
-- A block clone is a contiguous run of statements duplicated INSIDE functions
-- (the extract↔relink four-site resolve dup is a block, not a named fn — the
-- function tier is blind to it). The window's locals are numbered WINDOW-LOCALLY:
-- fresh at each window, so two structurally-identical blocks match regardless of
-- what locals their surrounding functions introduced first (function-global
-- numbering would shift them and miss the clone).

--- the key of rows[s .. s+len-1]: the algebra's VARIANT relation over the window's rows as terms, locals as holes —
--- holes renamed by first occurrence WITHIN the window is exactly the window-local slot map canon kept (CART-1412).
--- ACCEPTED by partition-join against canon's window key over every 6-row window: lua/cartograph 1203 classes / 79949
--- windows, TSM 773 / 13190, elasticsearch common 139 / 8229 — 0 split, 0 merged; and blocks() itself unchanged on
--- all three. A row's term is built once per function (`f._rt`). Cost, accepted: ~8x canon per window — then ~30% of
--- blocks() won back by the compositional variant id (CART-1426: each row's summary is reused by every window over it).
local function window_key(f, s, len, scope)
    local alg = require 'cartograph.algebra'
    local A = alg.load()
    if not A then error('clones: the algebra cannot key a window: ' .. tostring(select(2, alg.available()))) end
    f._rt = f._rt or {}
    local kids = {}
    for i = s, s + len - 1 do
        local t = f._rt[i]
        if t == nil then
            local e = f.rows[i].expr
            t = (e and alg.row_term(e, f.locals, nil, nil, 'holes')) or A.node('row~')
            f._rt[i] = t
        end
        kids[#kids + 1] = t
    end
    return A.equality('variant').hash(A.seq(kids), nil, scope) -- (one blocks() run's ID SCOPE, CART-1412)
end

-- collect every function's harvestable rows + its locals set (params ∪ df-defs)
-- read off the generation's index (CART-1427): a fresh record per call, so what a tier caches on it (window_key's row
-- terms) lives as long as the call, as before
local function collect_fns(store)
    local out = {}
    for _, f in ipairs(select(2, build_index(store))) do
        local rows = {}
        for i = 1, f.nrows do rows[i] = { expr = f.exprs[i] or nil, l = f.lines[i] } end
        out[#out + 1] = { name = f.name, file = f.file, locals = f.locals, rows = rows }
    end
    return out
end

-- ── SUBTERM tier (CART-1426) ─────────────────────────────────────────────────
--- SUBTERM clones: an expression, a condition, a constructor — any subterm BELOW statement level — that is a variant
--- (locals renamed consistently) of one in another function. Every tier above keys a statement, a window of them or a
--- whole function; this one reads the algebra's per-subterm variant ids (A.variant_ids: hashing modulo
--- alpha-equivalence, one pass per function) in ONE scope across the tree. MEASURED before shipping (>= 12 nodes):
--- TSM 458 classes in 2+ of 2273 functions (`not TSM.db.profile.groups[path]` in 10, a 60-node IsDuplicatePage
--- condition in two files), elasticsearch libs/core 97 in 600.
--- Only MAXIMAL classes: a class whose every occurrence sits under an occurrence of a class found in as many functions
--- is that class's part and is not reported (one condition reached as `if X` and `return X` is reported at each
--- wrapper, never also bare).
--- ★ RANKED BY DISTINCTIVENESS × SPREAD (CART-1428): spread alone put idioms first — a counting for-loop header in 7
--- Java functions topped elasticsearch core, LibStub's `not self.libs[major] and not silent` TSM. A class's ANCHORS are
--- its distinct leaves a reader would search for: names that are not locals (calls, fields, types, globals) and
--- literals other than 0 / 1 / true / false / nil / "" — operators, holes and `#` markers (`#prim`) are structure.
--- Groups rank by files × anchors; a class with fewer than opts.min_anchors (default 2) is pure structure and is
--- dropped, counted in `out.idioms`. MEASURED 2026-10-04: TSM 265 groups + 17 idioms (316 before, the rest removed by
--- the maximality fix; LibStub's lookup gone), SetFont(… GetContentFont() …) first at 15 files x 6 anchors; elasticsearch
--- libs/core 55 groups + 1 idiom — the counting for-loop header that used to top it.
--- opts.min_nodes (default 12). -> groups, each { size, nfns, nfiles, anchors, show, members = { { name, file, line } } }
-- the ANCHORS of a term (CART-1428): distinct leaves a reader would search for — a name that is not a local (holes are
-- the locals) and is not an operator (a bin / un node's first kid), a literal other than 0 / 1 / true / false / nil / ""
local TRIVIAL_LIT = { ['number:0'] = true, ['number:1'] = true, ['boolean:true'] = true, ['boolean:false'] = true, ['string:'] = true }
local function anchors_of(t)
    local seen, n = {}, 0
    local function walk(u, parent, i)
        if u.k == 'name' and type(u.n) == 'string' then
            local op = parent and (parent.k == 'bin' or parent.k == 'un') and i == 1
            if not op and u.n:sub(1, 1) ~= '#' and not seen['n:' .. u.n] then seen['n:' .. u.n] = true; n = n + 1 end
        elseif u.k == 'lit' then
            local key = type(u.v) .. ':' .. tostring(u.v)
            if u.v ~= nil and not TRIVIAL_LIT[key] and not seen['l:' .. key] then seen['l:' .. key] = true; n = n + 1 end
        end
        for j, c in ipairs(u.kids or {}) do walk(c, u, j) end
    end
    walk(t)
    return n
end

function M.subterms(store, opts)
    local min = (opts and opts.min_nodes) or 12
    local min_anchors = (opts and opts.min_anchors) or 2
    local alg = require 'cartograph.algebra'
    local A = alg.load()
    if not A then error('clones: the algebra cannot key a subterm: ' .. tostring(select(2, alg.available()))) end
    local scope = A.id_scope()
    local classes, parent_of = {}, {}
    for _, f in ipairs(collect_fns(store)) do
        local exprs = {}
        for i, r in ipairs(f.rows) do exprs[i] = r.expr end
        local ft = alg.fn_term { exprs = exprs, locals = f.locals, lmode = 'holes' }
        if ft then
            local ids = A.variant_ids(ft, scope)
            local size = {}
            local function sz(u) local s = 1; for _, c in ipairs(u.kids or {}) do s = s + sz(c) end; size[u] = s; return s end
            sz(ft)
            local function walk(u, up, row, depth)
                -- (depth 2 and deeper: the function term's kids are its statements, which the other tiers key)
                if depth >= 2 and size[u] >= min and u.k ~= 'hole' then
                    local c = classes[ids[u]]
                    if not c then c = { size = size[u], sample = u, occ = {}, fns = {} }; classes[ids[u]] = c end
                    c.occ[#c.occ + 1] = { f = f, row = row, node = u }
                    c.fns[f] = true
                    parent_of[u] = up and up.k ~= nil and depth >= 3 and ids[up] or false
                end
                for _, k in ipairs(u.kids or {}) do walk(k, u, row or k, depth + 1) end
            end
            for i, r in ipairs(ft.kids or {}) do walk(r, ft, i, 1) end
        end
    end
    local function nf(c) local n = 0; for _ in pairs(c.fns) do n = n + 1 end; return n end
    local out, idioms = {}, 0
    for _, c in pairs(classes) do
        local n = nf(c)
        if n >= 2 then
            -- maximal: dominated when EVERY occurrence sits under an occurrence of a class found in as many functions
            local dominated = true
            for _, o in ipairs(c.occ) do
                local p = parent_of[o.node]
                if not (p and classes[p] and nf(classes[p]) >= n) then dominated = false; break end
            end
            local anchors = not dominated and anchors_of(c.sample) or 0
            if not dominated and anchors < min_anchors then idioms = idioms + 1
            elseif not dominated then
                local members, files, seen = {}, {}, {}
                for _, o in ipairs(c.occ) do
                    if not seen[o.f] then
                        seen[o.f] = true
                        local r = type(o.row) == 'number' and o.f.rows[o.row]
                        members[#members + 1] = { name = o.f.name, file = o.f.file, line = r and r.l }
                        files[o.f.file] = true
                    end
                end
                table.sort(members, function (a, b)
                    if a.file ~= b.file then return a.file < b.file end
                    return (a.line or 0) < (b.line or 0)
                end)
                local nfiles = 0
                for _ in pairs(files) do nfiles = nfiles + 1 end
                out[#out + 1] = { size = c.size, nfns = n, nfiles = nfiles, anchors = anchors, show = A.show(c.sample), members = members }
            end
        end
    end
    table.sort(out, function (a, b)
        local sa, sb = a.nfiles * a.anchors, b.nfiles * b.anchors
        if sa ~= sb then return sa > sb end
        if a.nfns ~= b.nfns then return a.nfns > b.nfns end
        if a.size ~= b.size then return a.size > b.size end
        return a.show < b.show
    end)
    out.idioms = idioms
    return out
end

function M.subterms_report(groups)
    local idioms = groups.idioms and groups.idioms > 0
        and (' — %d more with fewer than 2 anchors left out as idioms'):format(groups.idioms) or ''
    if #groups == 0 then return { 'subterm clones: none' .. idioms } end
    local lines = { ('subterm clones: %d groups (variants below statement level, in 2+ functions, by files x anchors)%s'):format(#groups, idioms) }
    for k, g in ipairs(groups) do
        lines[#lines + 1] = ('[%d] %d functions / %d files, %d nodes: %s'):format(k, g.nfns, g.nfiles, g.size,
            (g.show:gsub('%s+', ' ')):sub(1, 160))
        for _, m in ipairs(g.members) do
            lines[#lines + 1] = ('    %s:%s  %s'):format(m.file, m.line and tostring(m.line) or '?', m.name)
        end
    end
    return lines
end

--- Block/window clones: contiguous statement runs (≥ opts.min_len, default 4)
--- duplicated across (or within) functions. Seeds at min_len then EXTENDS each
--- matching bucket maximally to the right; contained spans are dropped so a long
--- shared block is reported once at its true length, not as overlapping windows.
--- Returns groups { len = N, [1..] = {name, file, from_line, to_line} }.
function M.blocks(store, opts)
    local min_len = (opts and opts.min_len) or 6
    local fns = collect_fns(store)
    local idscope = require('cartograph.algebra').load().id_scope() -- one scope per run: buckets compare across windows
    -- seed: bucket every min_len-window by its window-local key
    local buckets = {}
    for fi, f in ipairs(fns) do
        for s = 1, #f.rows - min_len + 1 do
            local key = window_key(f, s, min_len, idscope)
            buckets[key] = buckets[key] or {}
            buckets[key][#buckets[key] + 1] = { fi = fi, s = s }
        end
    end
    -- extend a seed bucket maximally to the right: at each step re-key the
    -- occurrences one row longer and keep the largest sub-bucket that stays >=2
    local function extend(occ, len)
        while true do
            local grow = {}
            for _, o in ipairs(occ) do
                local f = fns[o.fi]
                if o.s + len <= #f.rows then -- room for one more row
                    local key = window_key(f, o.s, len + 1, idscope)
                    grow[key] = grow[key] or {}
                    grow[key][#grow[key] + 1] = o
                end
            end
            -- ★ THE TIE MUST BE BROKEN BY THE KEY, NOT BY HASH ORDER. `pairs` visits
            -- `grow` in whatever order the table happens to hash, so with a bare
            -- `#sub > #best` two equally-large extensions are decided by which one came
            -- up first — and that decides which span is maximal, which decides what the
            -- containment pass drops. Measured before this fix: the same tree at
            -- `51e3c4a^` reported 482 groups on three runs and 481 on a fourth, same
            -- code, same input. A detector whose OUTPUT SET moves between identical runs
            -- cannot have a rank quoted against it. Keying the tie makes M.blocks a pure
            -- function of its input again. (CART-0348)
            -- ⚠ A TIE BETWEEN EQUAL-SIZE GROUPS IS BROKEN BY POSITION, NOT BY THE KEY (CART-1412): it read `k < bestk`,
            -- an order over canon's TEXT, so the answer depended on how a key is spelled — swapping canon for the variant
            -- relation's hash changed one group on our tree (6 rows -> 7) with the window partitions identical at 6, 7
            -- and 8 rows. The group whose earliest occurrence comes first wins: deterministic, and blind to the key.
            local function first(sub)
                local m = math.huge
                for _, o in ipairs(sub) do m = math.min(m, o.fi * 1000000 + o.s) end
                return m
            end
            local best
            for _, sub in pairs(grow) do
                if #sub >= 2 and (not best or #sub > #best
                    or (#sub == #best and first(sub) < first(best))) then best = sub end
            end
            if best then occ, len = best, len + 1 else return occ, len end
        end
    end
    -- extend each seed bucket, collect maximal spans, then drop contained ones
    local spans = {}
    for _, occ in pairs(buckets) do
        if #occ >= 2 then
            local eocc, len = extend(occ, min_len)
            for _, o in ipairs(eocc) do
                spans[#spans + 1] = { fi = o.fi, s = o.s, len = len, group = eocc }
            end
        end
    end
    -- a span is CONTAINED if another span in the same fn covers [s, s+len)
    local keep = {}
    for _, sp in ipairs(spans) do
        local contained = false
        for _, ot in ipairs(spans) do
            if ot ~= sp and ot.fi == sp.fi and ot.s <= sp.s
                and (sp.s + sp.len) <= (ot.s + ot.len) and ot.len > sp.len then
                contained = true; break
            end
        end
        if not contained then keep[sp.group] = sp.len end
    end
    -- one report row per surviving group (dedup groups by identity)
    local out, seen = {}, {}
    for group, len in pairs(keep) do
        if not seen[group] then
            seen[group] = true
            local g = { len = len }
            for _, o in ipairs(group) do
                local f = fns[o.fi]
                g[#g + 1] = { name = f.name, file = f.file,
                    from_line = f.rows[o.s].l,
                    to_line = f.rows[math.min(o.s + len - 1, #f.rows)].l }
            end
            if #g >= 2 then
                table.sort(g, function (a, b)
                    if a.file ~= b.file then return a.file < b.file end
                    return a.from_line < b.from_line
                end)
                out[#out + 1] = g
            end
        end
    end
    -- (a TOTAL order — CART-1434: `out` is filled from pairs() over table-keyed groups, so equal-ranked groups came out
    -- in address order and two runs printed them differently; the first member breaks the tie, as members are ordered)
    table.sort(out, function (a, b)
        if a.len ~= b.len then return a.len > b.len end
        if #a ~= #b then return #a > #b end
        if a[1].file ~= b[1].file then return a[1].file < b[1].file end
        return (a[1].from_line or 0) < (b[1].from_line or 0)
    end)
    return out
end

--- CLASSIFY block groups by whether they can actually be EXTRACTED, and how narrow the
--- helper's signature would be (CART-0341). Annotates each group in place with
---   g.extract = { ok = bool, iface = #params + #returns, reason = <why not> }
---   g.nfiles  = how many distinct files the copies span
--- and returns `groups`.
---
--- ★ WHY THIS AND NOT A LENGTH FLOOR. blocks_report has tiered on `len >= 10` because
--- length was the only signal the block tier had. Length is the WRONG axis: measured on
--- this repo, the real extractions in its own git history (bytecol's LE-u32 primitives
--- across at/csr/fold, the scratch-window helper, `write` x10 across 14 spec files) are
--- all 5-25 duplicated lines per site — at or UNDER the floor. Meanwhile extractability
--- removes 501 of 586 groups (86%) on its own, which no threshold ever did: a block
--- carrying a return/break, or nested inside a loop, is not a candidate at ANY similarity.
---
--- ★★ AND analyze_pair CANNOT DO THIS JOB, which is worth stating where someone would
--- reach for it: M.blocks buckets windows by an EXACT window_key, so a group's members
--- are structurally identical by construction and the anti-unifier would answer `exact`
--- for every group. The divergence classifier belongs to the NEAR tier; the block tier's
--- question is extractability.
---
--- Needs the store (extract.plan reads df / reaching / file content), which is why it is
--- separate from M.blocks — that stays PURE and store-free.
function M.classify_blocks(store, groups)
    local dfmod = require 'cartograph.df'
    local flowmod = require 'cartograph.flow'
    local extract = require 'cartograph.extract'
    local byname = {}
    for _, n in ipairs(store.data.nodes or {}) do
        if n.kind == 'function' or n.kind == 'method' then
            byname[(n.file or '') .. '\31' .. (n.name or '')] = n
        end
    end
    for _, g in ipairs(groups) do
        local files, nf = {}, 0
        for _, occ in ipairs(g) do
            if not files[occ.file] then files[occ.file] = true; nf = nf + 1 end
        end
        g.nfiles = nf
        -- ★ A REFUSAL MUST NAME ITS REASON, and there are TWO kinds here — the
        -- transport layer's split, one level up. `reason` is the PLANNER declining
        -- ("contains return/break"); `asked` false means we could not even put the
        -- question (no node, no df, no rows). Leaving the second as a nil reason
        -- would render an absence as silence, which is the defect this repo keeps
        -- finding — and this comment exists because the test below caught me doing it.
        local best, reason, asked = nil, nil, false
        for _, occ in ipairs(g) do
            local node = byname[(occ.file or '') .. '\31' .. (occ.name or '')]
            -- ★ NOT `node and pcall(...)`. In Lua an `and` TRUNCATES a multi-value
            -- expression to ONE value, so `local a, b = node and pcall(f)` binds b to
            -- nil however well the call went — every occurrence then looked
            -- unaskable and the whole report came back "could not ask" on 180 of 180
            -- groups. The guard has to be a statement, not an operand.
            local fl, df
            if node then
                local eok, eo = pcall(expr.of, store, node.id)
                fl = eok and eo and eo.fl or nil
                df = dfmod.get(node)
            end
            -- (the body's frame read off the tree, never the range's 0-based end in a 1-based field, CART-2094)
            local bf = fl and df and df.stmts and expr.body_frame(store, node.id)
            if bf then
                local pok, plan = pcall(extract.plan, {
                    df = df, sel = { first = occ.from_line, last = occ.to_line },
                    fn_start = bf.fn_start, body_end = bf.body_end,
                    file_lines = store.content(node),
                    reaching = flowmod.reaching_cfg(fl),
                    flow_rows = fl.stmts, fn_params = fl.params, name = 'candidate',
                    lang = require('cartograph.providers.treesitter').lang_of(node.file) })
                asked = true
                if pok and plan then
                    if plan.ok then
                        local iface = #(plan.params or {}) + #(plan.returns or {})
                        if not best or iface < best then best = iface end
                    elseif not reason then reason = plan.reason end
                end
            end
        end
        g.extract = { ok = best ~= nil, iface = best,
            reason = best ~= nil and nil
                or reason
                or (asked and 'the planner returned no reason'
                    or 'could not ask: no node, no df or no rows for any copy') }
    end
    return groups
end

--- Human-readable report lines for M.blocks groups.
function M.blocks_report(groups)
    if #groups == 0 then return { 'block-structural clones: none' } end
    -- ── CLASSIFIED: tier by EXTRACTABILITY, not length (CART-0341) ───────────
    -- When the caller has run M.classify_blocks, length stops being the tier and
    -- becomes a detail. A block carrying a return/break, or nested in a loop, is not
    -- a candidate at any similarity — and the narrow-interface short ones the length
    -- floor used to bury are exactly the shape this repo's own extraction commits
    -- have (5-25 duplicated lines per site).
    if groups[1] and groups[1].extract then
        -- ★★ EXTRACTABILITY IS AN ANNOTATION, NOT A SORT KEY — CORRECTED AGAINST THE
        -- ANSWER KEY. Ranking `ok` first sank the very seam this repo's own history
        -- says was real: at `c2a4158^` the LE-u32 pack loop is duplicated across
        -- at.lua / csr.lua / fold.lua, and BOTH groups landed at ranks 183 and 384 of
        -- 479, refused with "the selection contains return/break/goto".
        --
        -- That refusal is CORRECT for its own question and the wrong question here.
        -- extract.plan asks "can this FRAGMENT be lifted out in place", and a `return`
        -- mid-function genuinely cannot. But the duplication here is a whole function
        -- BODY, where the return IS the helper's return — which is exactly what the
        -- human did, moving it into bytecol.M.pack_u32. A seam is duplication worth
        -- sharing; auto-extractability is whether one particular verb can do it for
        -- you. Conflating them hides real seams behind a tool limitation.
        --
        -- So: SPREAD first (a shape repeated across modules is the signal), then how
        -- many copies, and extractability only as a tie-break and a label.
        local NARROW = 3
        table.sort(groups, function (a, b)
            if (a.nfiles or 0) ~= (b.nfiles or 0) then
                return (a.nfiles or 0) > (b.nfiles or 0)
            end
            if #a ~= #b then return #a > #b end
            if a.extract.ok ~= b.extract.ok then return a.extract.ok end
            if a.extract.ok and a.extract.iface ~= b.extract.iface then
                return a.extract.iface < b.extract.iface
            end
            if a.len ~= b.len then return a.len > b.len end
            -- ★ TOTAL ORDER — and the tie band here is WIDER than it looks. `iface` is
            -- only consulted when BOTH groups are extractable, so every DECLINED group
            -- is ordered by (nfiles, copies, len) alone — and most groups are 2 copies
            -- in 2 files. Without this key their relative order is whatever table.sort
            -- happened to do. Same reasoning as sort_pairs: determinism, not opinion.
            local ka = a[1] and ('%s:%d'):format(a[1].file, a[1].from_line or 0) or ''
            local kb = b[1] and ('%s:%d'):format(b[1].file, b[1].from_line or 0) or ''
            return ka < kb
        end)
        local crossfile, auto = 0, 0
        for _, g in ipairs(groups) do
            if (g.nfiles or 0) > 1 then crossfile = crossfile + 1 end
            if g.extract.ok then auto = auto + 1 end
        end
        local L = {
            ('block-structural clones — %d group(s): %d span MORE THAN ONE FILE;'
                .. ' %d the extract verb can lift automatically'):format(#groups,
                crossfile, auto),
            '(ranked by how many files the copies span, then how many copies. LENGTH is',
            ' a detail, not the tier: this repo\'s own extraction commits are 5-25',
            ' duplicated lines per site. And AUTO-EXTRACTABILITY is a label, not a rank —',
            ' the LE-u32 seam it once buried was a whole function body the verb refuses',
            ' and a human lifted in one commit.)',
            '(* = spans >1 file   + = one file   [auto] = the verb can lift it,'
                .. ' ≤' .. NARROW .. ' params   [manual] = a human can, the verb cannot)', '' }
        for _, g in ipairs(groups) do
            local mark = (g.nfiles or 0) > 1 and '*' or '+'
            if g.extract.ok then
                L[#L + 1] = ('%s %d copies in %d file(s), %d-statement block'
                    .. '  [auto, helper takes %d]'):format(mark, #g, g.nfiles or 0,
                    g.len, g.extract.iface)
            else
                L[#L + 1] = ('%s %d copies in %d file(s), %d-statement block'
                    .. '  [manual — the verb declines: %s]'):format(mark, #g,
                    g.nfiles or 0, g.len, g.extract.reason or 'no plan')
            end
            for _, m in ipairs(g) do
                L[#L + 1] = ('    %s  %s:%d-%d'):format(m.name, m.file, m.from_line,
                    m.to_line)
            end
        end
        return L
    end
    -- CONFIDENCE TIER (honesty): block matching is looser than whole-function, so a
    -- SHORT shared run is often coincidental structural rhyme (a guard+loop+return
    -- shape two unrelated functions happen to share). Measured on this codebase, blocks
    -- ≥ SOLID_BLOCK statements are the stable real-duplication signal; shorter ones are
    -- marked `~` (worth a glance, likely coincidence). Groups are already length-sorted.
    local SOLID_BLOCK = 10
    local solid = 0
    for _, g in ipairs(groups) do if g.len >= SOLID_BLOCK then solid = solid + 1 end end
    local L = {
        ('block-structural clones — %d group(s) (%d solid ≥%d stmts, %d shorter ~)')
            :format(#groups, solid, SOLID_BLOCK, #groups - solid),
        '(contiguous statement runs shared across/within functions; window-local alpha-invariance)',
        '(* = solid; ~ = short block, likely coincidental structural rhyme — glance, don\'t trust)', '' }
    for _, g in ipairs(groups) do
        local mark = g.len >= SOLID_BLOCK and '*' or '~'
        L[#L + 1] = ('%s %d copies, %d-statement block:'):format(mark, #g, g.len)
        for _, m in ipairs(g) do
            L[#L + 1] = ('    %s  %s:%d-%d'):format(m.name, m.file, m.from_line, m.to_line)
        end
    end
    return L
end

-- ── near-clone tier (AST anti-unification over row sequences) ────────────────
-- Two functions are NEAR-clones when their canonical row-key sequences differ by
-- only a few edits (Levenshtein ≤ opts.max_dist). The alignment IS the anti-unifier:
-- the matched rows are the shared TEMPLATE, and each substituted / inserted / deleted
-- row is a HOLE — a parameter of the helper the two copies could factor into. Distance
-- 0 is an exact clone (M.exact owns it); this tier reports distance 1..max_dist.
--
-- Candidate pairs come from a shared-distinctive-key inverted index (a key present in
-- ≤ POST_CAP functions is distinctive; a pair sharing ≥ opts.min_shared of them is a
-- candidate), so we run the O(n·m) alignment only on the handful of real candidates,
-- never on all C(nfns,2) pairs. LIMITATION (documented, sound — like the block tier):
-- the row keys use function-global slots, so a near-clone that INSERTS a local used by
-- many later rows renumbers the slots and drifts out of alignment — an honest
-- under-report, never a false merge. Relative (position-independent) local naming is
-- the banked precision refinement.
local POST_CAP = 30

--- ★★★ THE RESCUE CAP (CART-0999). `POST_CAP` is a COST guard on the common case: a key
--- in hundreds of functions would make hundreds of candidates and say nothing. But a
--- function whose EVERY key is over it generates no candidates AT ALL — and that is not a
--- cost problem, it is a coverage hole, because absence and "no near-clone" render
--- identically.
---
--- ⚠ AND THE HOLE IS ANTI-CORRELATED WITH GENERICITY, so it hides exactly what is most
--- worth de-duplicating. A small general-purpose helper is MADE of the commonest row
--- shapes; being duplicated is the property that conceals it. MEASURED on lua/cartograph:
--- 527 of 3335 indexed functions (15.8%) are blind this way, 133 of them legitimately
--- (they share no key with anyone at any cap) and 394 only because of the constant.
--- THE WITNESS: `untangle.range_contains` and `hoistclosure.contains` are byte-identical
--- but for one free name, and each needs a cap of 45 to be seen at all. Once seen they
--- align at distance 0 into a `value` pair with ONE `name` hole.
---
--- ⇒ SO THE REPAIR IS NOT A BIGGER CAP, IT IS A FLOOR. A key over `POST_CAP` still yields
--- no candidates — EXCEPT where it is the only thing a function has, in which case its
--- rarest keys up to `RESCUE_CAP` are admitted. Every function that had candidates before
--- has exactly the same ones; the pair set is a SUPERSET.
--- ⚠ NOT A RAISED POST_CAP, AND CART-0949 IS WHY. That ticket rejected raising it — "293
--- members would become mutually candidate for pairs whose difference the key still
--- cannot represent: cost without information". That argument holds for ITS population
--- (table literals collapsing to one token) and NOT for this one, where the key
--- represents the difference perfectly. A floor keeps the rejection intact.
local RESCUE_CAP = 64

-- Levenshtein distance + backtrace over two arrays of atomic row-keys.
-- Returns (dist, ops) where ops is the alignment [{op, i, j}] in forward order
-- (op ∈ match|sub|del|ins; i indexes a, j indexes b).
-- ★★★ HOW MUCH DO TWO ROWS AGREE? The COMMON PREFIX LENGTH of their terms in PREORDER
-- (align_relative's `sim`, CART-1412; it was the common prefix of rcanon's key strings,
-- the same question asked of text): a preorder is HEAD-FIRST — the kind, then the
-- callee/operator, then the children — so a shared prefix IS shared top-level
-- structure, and two rows that are different statements diverge within a node or two.
-- Measured on the pair that motivated this (CART-0875), in the old key's characters:
--     a[7] =CFNvim.notify(Lstr:'cartograph: focus a function first',…WARN)
--     b[7] =CFNvim.notify(Lstr:'cartograph: focus a method first',…WARN)   -> ~40
--     a[8] =CNmat_df(L,FL.file)          against b[7] above                ->   2
-- ⚠ It is a TIE-BREAK ONLY. It never enters the DP, so the edit DISTANCE is
-- untouched and every `max_dist` threshold, tier count and baseline is unchanged.
--- `sim(i, j)`: how much row i of `a` and row j of `b` have in common — consulted only to break a TIE (below).
local function align(a, b, sim)
    local la, lb = #a, #b
    local d = {}
    for i = 0, la do d[i] = { [0] = i } end
    for j = 0, lb do d[0][j] = j end
    for i = 1, la do
        for j = 1, lb do
            local cost = (a[i] == b[j]) and 0 or 1
            local del, ins, sub = d[i - 1][j] + 1, d[i][j - 1] + 1, d[i - 1][j - 1] + cost
            d[i][j] = math.min(del, ins, sub)
        end
    end
    local ops, i, j = {}, la, lb
    while i > 0 or j > 0 do
        if i > 0 and j > 0 and a[i] == b[j] and d[i][j] == d[i - 1][j - 1] then
            ops[#ops + 1] = { op = 'match', i = i, j = j }; i = i - 1; j = j - 1
        elseif i > 0 and j > 0 and d[i][j] == d[i - 1][j - 1] + 1
            -- ★★★ A TIE MUST NOT DEFAULT TO `sub` (CART-0875). Several branches can
            -- satisfy the same DP cell, and the FIRST LISTED WINS, so an unconditional
            -- `sub` here meant the aligner would always rather PAIR TWO UNRELATED ROWS
            -- than leave an insertion. Measured cost of that: for every near pair where
            -- one side inserts a row NEXT TO a row that also differs, analyze_pair
            -- reported a parameter between two rows that have nothing to do with each
            -- other — `n.file ⇄ vim.log.levels.WARN` on 7 of the 22 structural pairs
            -- carrying dependent holes, and any extract built on those params would
            -- have taken a `store` where a message belongs.
            -- ⚠ THE TWO ALIGNMENTS COST THE SAME. It was never a cheaper path winning;
            -- it was an arbitrary order deciding. So the fix belongs HERE and not in
            -- the cost function: giving `sub` a cost of 2 (the Levenshtein→LCS variant)
            -- would also fix it and would move `dist` for EVERY pair, changing what
            -- `max_dist` means and every near-tier count with it.
            -- ONE STEP OF LOOKAHEAD IS ENOUGH: if the row this `sub` would consume on
            -- one side agrees BETTER with the other side's NEXT row, take the deletion
            -- (or insertion) and let the better pairing happen.
            and not (d[i][j] == d[i - 1][j] + 1 and sim(i - 1, j) > sim(i, j))
            and not (d[i][j] == d[i][j - 1] + 1 and sim(i, j - 1) > sim(i, j))
        then
            ops[#ops + 1] = { op = 'sub', i = i, j = j }; i = i - 1; j = j - 1
        elseif i > 0 and d[i][j] == d[i - 1][j] + 1 then
            ops[#ops + 1] = { op = 'del', i = i }; i = i - 1
        else
            ops[#ops + 1] = { op = 'ins', j = j }; j = j - 1
        end
    end
    for x = 1, math.floor(#ops / 2) do ops[x], ops[#ops - x + 1] = ops[#ops - x + 1], ops[x] end
    return d[la][lb], ops
end

-- RELATIVE-LOCAL row keys: every local is the one shared symbol (so the row shape is independent of how many locals
-- were introduced before it — insertion-stable, unlike a function-global numbering, which drifts when a near-clone
-- inserts a local used downstream), and the local NAMES are collected in a fixed traversal order so the alignment can
-- check a consistent local bijection (the soundness guard — see align_relative). [[cartograph-record-fold-arc]]
-- (relative row-keys, per-row local-name sequences) for a fn, memoized on its index entry
local function rel_keys(f)
    if f._rk then return f._rk, f._rseq, f._rterm end
    -- ★ THE ROW AS A VIEW (CART-1412): the key is the row TERM's content id with every local as the one shared symbol
    -- (`alg.row_term`'s default), and the row's locals in order come from walking that same term through its source
    -- map — one build gives both halves. ACCEPTED by partition-join against rcanon's key (lua 6491 classes / 39587
    -- rows, TSM 3117 / 14286, java 1998 / 11651: 0 split, 0 merged) and by near()'s pair set, identical before and
    -- after. The ORDER of the locals is the term's preorder, not rcanon's (which visited a call's arguments before its
    -- callee): align_relative pairs two matched rows position by position, and two rows with one key are walked alike.
    local alg = require 'cartograph.algebra'
    local A = alg.load()
    if not A then error('clones: the algebra cannot key a row: ' .. tostring(select(2, alg.available()))) end
    local keys, seqs, terms = {}, {}, {}
    for i, e in ipairs(f.exprs or {}) do
        local acc = {}
        if e then
            local src = {}
            local t = alg.row_term(e, f.locals, nil, src)
            if not t then error('clones: a row the algebra cannot build') end
            keys[i], terms[i] = A.content_id(t, f.idscope), t
            local function walk(u)
                local x = u.k == 'name' and src[u]
                if x and x.k == 'name' and f.locals[x.n] then acc[#acc + 1] = x.n end
                for _, c in ipairs(u.kids or {}) do walk(c) end
            end
            walk(t)
        else
            keys[i] = '~'
        end
        seqs[i] = acc
    end
    f._rk, f._rseq, f._rterm = keys, seqs, terms
    return keys, seqs, terms
end

-- align two fns on RELATIVE keys, then verify matched rows admit a CONSISTENT local
-- bijection; a matched row whose locals conflict is reclassified as a difference (sound —
-- rejects coarse over-matches). Returns (distance, ops, consistent_match_count).
local function align_relative(fa, fb)
    local ak, aseq, aterm = rel_keys(fa)
    local bk, bseq, bterm = rel_keys(fb)
    -- ★ THE TIE-BREAK ASKS THE TERMS (CART-1412): how many nodes the two rows share in PREORDER before they first
    -- differ — the question `keysim` asked of two key strings, whose common prefix a content id no longer has.
    -- ⚠ NOT `A.zhang` (the largest common subforest), though it is the principled similarity: MEASURED, near() over
    -- our own tree did not finish in 10 minutes with it (it was 43 s), because a tie-break runs per DP cell and a
    -- big table constructor is a big tree. A row with no term (`~`) shares nothing.
    local label = require('cartograph.algebra').load().node_label
    local function shared_prefix(x, y)
        local n = 0
        local function go(u, v)
            if label(u) ~= label(v) then return false end
            n = n + 1
            local ku, kv = u.kids or {}, v.kids or {}
            for c = 1, math.max(#ku, #kv) do
                if not (ku[c] and kv[c] and go(ku[c], kv[c])) then return false end
            end
            return true
        end
        go(x, y)
        return n
    end
    local function sim(i, j)
        local x, y = aterm[i], bterm[j]
        if not x or not y then return -1 end
        return shared_prefix(x, y)
    end
    local dist, ops = align(ak, bk, sim)
    local mapAB, mapBA = {}, {}
    local nmatch, extra = 0, 0
    for _, o in ipairs(ops) do
        if o.op == 'match' then
            local sa, sb = aseq[o.i], bseq[o.j]
            local ok = #sa == #sb
            if ok then
                for p = 1, #sa do
                    local la, lb = sa[p], sb[p]
                    if (mapAB[la] and mapAB[la] ~= lb) or (mapBA[lb] and mapBA[lb] ~= la) then
                        ok = false; break
                    end
                end
            end
            if ok then
                for p = 1, #sa do mapAB[sa[p]] = sb[p]; mapBA[sb[p]] = sa[p] end
                nmatch = nmatch + 1
            else
                o.op = 'sub'; extra = extra + 1 -- an inconsistent match IS a real difference
            end
        end
    end
    return dist + extra, ops, nmatch
end

-- align one candidate pair; return a near-clone record or nil. Uses relative-local
-- alignment: insertion-stable + bijection-consistent, so a near-clone that inserts a
-- local (which drifted the function-global slots) is found without over-matching.
local function try_pair(fns, i, j, max_dist, min_rows)
    local fa, fb = fns[i], fns[j]
    local dist, ops, nmatch = align_relative(fa, fb)
    if dist < 1 or dist > max_dist then return nil end
    if nmatch < min_rows then return nil end
    return { dist = dist, shared = nmatch, a = fa, b = fb, ops = ops }
end

-- A pair's identity, purely for making the order TOTAL. See sort_pairs.
local function pair_key(p)
    return ('%s:%d\0%s:%d'):format(p.a.file, p.a.lines[1] or 0, p.b.file, p.b.lines[1] or 0)
end

local function sort_pairs(out)
    table.sort(out, function (x, y)
        if x.shared ~= y.shared then return x.shared > y.shared end
        if x.dist ~= y.dist then return x.dist < y.dist end
        -- ★ TOTAL ORDER, or the rank is not a fact. (shared, dist) leaves WIDE ties —
        -- measured on this repo at `51e3c4a^`: 36 pairs, and the (shared=9, dist=1)
        -- band alone holds 5. table.sort is not stable, so the same pair came back at
        -- rank 13 and rank 14 on two runs of the same input. A report that prints an
        -- arbitrary order and calls it a ranking is asserting a comparison it never
        -- made. This last key adds no ranking OPINION — it only makes the tie
        -- deterministic, so "rank N" means the same thing twice. When it decides, the
        -- honest reading is a BAND, which near_report now prints.
        return pair_key(x) < pair_key(y)
    end)
    return out
end

-- inverted index over RELATIVE row-keys (locals abstracted) — the candidate index for
-- near-clone pairing, so an insertion-drifted pair still shares distinctive keys. Memoized
-- alongside the generation-cached fn index (rebuilds when build_index does).
-- ⚠ ON THE STORE, NOT A MODULE UPVALUE (CART-0822). A module-level cache is
-- INVISIBLE to session.capture()/restore(), which iterate the store's own
-- fields, so two bands whose per-band generations collided read each other's
-- answer. A store field listed in store.BAND_TRANSIENT is dropped on every band
-- swap, with no registration beyond that one line.
local function rel_post(store, fns)
    local c = store._clone_relpost
    if c and c.gen == store.generation then return c.post end
    local post = {}
    for i, f in ipairs(fns) do
        local ks = rel_keys(f)
        local seen = {}
        for _, k in ipairs(ks) do
            if not seen[k] then seen[k] = true; post[k] = post[k] or {}; post[k][#post[k] + 1] = i end
        end
    end
    store._clone_relpost = { gen = store.generation, post = post }
    return post
end

--- Near-clone PAIRS across the store's functions. Returns a list of pairs, each
--- { dist, shared, a = {name,file,id,lines,keys}, b = {…}, ops }, sorted by
--- (shared desc, dist asc). opts.max_dist (default 2), opts.min_rows (default 6),
--- opts.min_shared (default 3). The per-fn index is generation-cached (see build_index).
--- Keys admitted ONLY to rescue a function that has no distinctive key of its own.
--- ⚠ IT IS KEYED BY THE KEY, NOT BY THE FUNCTION, so a rescue key also pairs up the other
--- members of its posting list. That is a widening beyond the strict intent and it is
--- kept deliberately: restricting each rescued key to pairs that INCLUDE a blind function
--- would make the candidate set depend on which side you ask from, and `near` and
--- `near_of` would then disagree about the same pair.
--- ⚠⚠ AND `min_shared` IS THE SECOND HALF OF THE SAME BLINDNESS, WHICH COST A MEASUREMENT
--- TO SEE. Admitting the rescued keys was not enough: the witness pair shares exactly ONE
--- of them (its other rows' keys are in the hundreds, far over `RESCUE_CAP`), and the
--- default `min_shared = 2` then dropped it again. Requiring two distinctive keys of a
--- function that by construction has almost none re-imposes the hole one level down.
--- ⇒ SO A PAIR WITH A BLIND ENDPOINT NEEDS ONE SHARED KEY, NOT TWO. ⚠ THE TEST IS ON THE
--- PAIR, NOT ON A SIDE — "either endpoint is blind" is symmetric, so `near` and `near_of`
--- cannot disagree about the same pair, which a "the focus is blind" rule would allow.
--- @return table keys  rescued key -> true
--- @return table blind index -> true
--- ★★ THE ROW-RUN ESCALATION (CART-2329). A function blind at the row level whose keys are all over `RESCUE_CAP` too is
--- not rescued by any count: CART-2328 made every one-variable `for k in pairs(x)` row ONE key whatever its variable's
--- spelling, the collect-keys rows went from 36-58 functions to 349-1126, and `algebra/core.lua::setkey` lost its four
--- distance-1 partners — still distance 1 by `try_pair`, never a candidate. THE BETTER THE KEY NORMALIZES, THE MORE
--- GENERIC HELPERS A FIXED COUNT HIDES, so the floor is not a bigger count: it is a LONGER KEY. Such a function
--- escalates to RUNS of n consecutive row keys, n = 2, 3, … `RUN_MAX`: a run is rarer than any of its rows
--- (`local t = {}; for …; t[#t + 1] = k; table.sort(t)` is a few helpers, each row of it hundreds). A run held by
--- 2..`RESCUE_CAP` functions is admitted and, like a rescued row key, pairs up its whole posting list — KEYED BY THE
--- RUN, so `near` and `near_of` agree. The postings count every function's runs; only the runs some blind function
--- holds are kept.
--- ⚠ EVERY LENGTH, NOT THE FIRST THAT ADMITS ONE. A function rescued at n = 2 by one partner can share with ANOTHER only
--- a longer run; stopping there hid `core.has_keyed ~ derive.has_hole` (d=2) on lua/. Measured: 178 -> 179 pairs.
local RUN_MAX = 8
local function rescue_runs(fns, post, still)
    local runs, held = {}, {}
    for n = 2, RUN_MAX do
        if next(still) == nil then break end
        local want = {}
        local function each_run(f, fn)
            local ks = rel_keys(f)
            for s = 1, #ks - n + 1 do fn(n .. ':' .. table.concat(ks, ',', s, s + n - 1)) end
        end
        for i in pairs(still) do each_run(fns[i], function (g) want[g] = true end) end
        local gpost = {}
        for j, f in ipairs(fns) do
            local seen = {}
            each_run(f, function (g)
                if want[g] and not seen[g] then seen[g] = true; gpost[g] = gpost[g] or {}; gpost[g][#gpost[g] + 1] = j end
            end)
        end
        for g, list in pairs(gpost) do
            if #list > 1 and #list <= RESCUE_CAP then
                runs[g] = list
                for _, j in ipairs(list) do
                    held[j] = held[j] or {}; held[j][#held[j] + 1] = g
                end
            end
        end
    end
    return runs, held
end

local function rescue_keys(fns, post, store)
    local c = store and store._clone_relpost
    if c and c.post == post and c.rescue then return c.rescue[1], c.rescue[2], c.rescue[3], c.rescue[4] end
    local blind = {}
    for i, f in ipairs(fns) do
        local ok = false
        for _, k in ipairs((rel_keys(f))) do
            local n = post[k] and #post[k] or 0
            if n > 1 and n <= POST_CAP then ok = true; break end
        end
        if not ok then blind[i] = true end
    end
    local keys, still = {}, {}
    for i in pairs(blind) do
        local got = false
        for _, k in ipairs((rel_keys(fns[i]))) do
            local n = post[k] and #post[k] or 0
            if n > 1 and n <= RESCUE_CAP then keys[k] = true; got = true end
        end
        if not got then still[i] = true end
    end
    local runs, held = rescue_runs(fns, post, still)
    if c and c.post == post then c.rescue = { keys, blind, runs, held } end
    return keys, blind, runs, held
end

function M.near(store, opts)
    local max_dist = (opts and opts.max_dist) or 2
    local min_rows = (opts and opts.min_rows) or 6
    local min_shared = (opts and opts.min_shared) or 2
    local fns = build_index(store)
    local post = rel_post(store, fns)
    -- candidate pairs = those sharing ≥ min_shared distinctive keys
    local rescued, blind, runs = rescue_keys(fns, post, store)
    local shared = {}
    local function count(list)
        for x = 1, #list do
            for y = x + 1, #list do
                local pk = list[x] * 1000000 + list[y]
                shared[pk] = (shared[pk] or 0) + 1
            end
        end
    end
    for key, list in pairs(post) do
        if #list >= 2 and (#list <= POST_CAP or rescued[key]) then count(list) end
    end
    for _, list in pairs(runs) do count(list) end -- (the row-run escalation, CART-2329)
    local out = {}
    for pk, cnt in pairs(shared) do
        local x, y = math.floor(pk / 1000000), pk % 1000000
        if cnt >= min_shared or (cnt >= 1 and (blind[x] or blind[y])) then
            local p = try_pair(fns, x, y, max_dist, min_rows)
            if p then out[#out + 1] = p end
        end
    end
    return sort_pairs(out)
end

--- Near-clone pairs INVOLVING one focused function only — the interactive-scoped query
--- (:CartographExtractHelper). Enumerates just the focus's candidate partners (functions
--- sharing its distinctive statements) instead of all C(nfns,2) pairs. The costly index
--- is generation-cached, so after the first build this is instant.
function M.near_of(store, fn_id, opts)
    local max_dist = (opts and opts.max_dist) or 2
    local min_rows = (opts and opts.min_rows) or 6
    local min_shared = (opts and opts.min_shared) or 2
    local fns = build_index(store)
    local post = rel_post(store, fns)
    local fi
    for i, f in ipairs(fns) do if f.id == fn_id then fi = i; break end end
    if not fi then return {} end
    -- partners = functions sharing the focus's distinctive keys, counted
    local rescued, blind, runs, held = rescue_keys(fns, post, store)
    local cnt, fseen = {}, {}
    for _, g in ipairs(held[fi] or {}) do -- (the row-run escalation, CART-2329)
        for _, j in ipairs(runs[g]) do
            if j ~= fi then cnt[j] = (cnt[j] or 0) + 1 end
        end
    end
    for _, k in ipairs((rel_keys(fns[fi]))) do
        if not fseen[k] then
            fseen[k] = true
            local list = post[k]
            if list and (#list <= POST_CAP or rescued[k]) then
                for _, j in ipairs(list) do
                    if j ~= fi then cnt[j] = (cnt[j] or 0) + 1 end
                end
            end
        end
    end
    local out = {}
    for j, c in pairs(cnt) do
        if c >= min_shared or (c >= 1 and (blind[fi] or blind[j])) then
            local p = try_pair(fns, math.min(fi, j), math.max(fi, j), max_dist, min_rows)
            if p then out[#out + 1] = p end
        end
    end
    return sort_pairs(out)
end

--- ★★★ WHO IS THE NEAR INDEX BLIND TO, AND BY HOW MUCH (CART-0751's question, asked of
--- this instrument). Candidate pairs come from keys present in ≤ POST_CAP functions. A
--- function whose EVERY key is over that cap generates NO candidates at all — it is not
--- reported as a weak match, it is absent, and absence and "no near-clone" render
--- identically.
---
--- ⚠ THE CAP IS ANTI-CORRELATED WITH GENERICITY, which is why this is a systematic blind
--- spot rather than a tail. A small general-purpose helper is MADE of the commonest row
--- shapes — `if not x then return false end`, `return true` — so being duplicated is
--- exactly the property that hides it. `tools/variants.lua` states the same inversion for
--- similarity search: *"rare" and "not shared with some other arbitrary function" are the
--- same property*. This is that, arriving in the near tier.
---
--- ⚠ IT IS A SECOND POPULATION, NOT CART-0949's. That ticket measured the same constant
--- hiding table-literal repetition, where the KEY IS TOO COARSE (every table collapses to
--- `T`), and rejected raising the cap because "the key still cannot represent the
--- difference — cost without information". HERE THE KEY IS FINE: the witness pair
--- (`untangle.range_contains` / `hoistclosure.contains`) aligns at distance 0 into a
--- `value` pair with ONE `name` hole once it is allowed to be a candidate. So the
--- rejection does not transfer, and telling the two apart needs this measurement.
---
--- @return table { total, blind, blind_ids, needed } — `needed` maps a function id to the
---   SMALLEST posting-list size among its keys, i.e. the cap at which it becomes visible.
function M.index_blindspot(store)
    local fns = build_index(store)
    local post = rel_post(store, fns)
    local out = { total = #fns, blind = 0, blind_ids = {}, needed = {} }
    for _, f in ipairs(fns) do
        local best
        for _, k in ipairs((rel_keys(f))) do
            local n = post[k] and #post[k] or 0
            -- ⚠ A KEY PRESENT IN ONE FUNCTION (ITSELF) IS NOT A CANDIDATE SOURCE, and
            -- counting it as the minimum would report a function as one cap-point away
            -- from visibility when no partner exists at any cap.
            if n > 1 and (best == nil or n < best) then best = n end
        end
        if best == nil or best > POST_CAP then
            out.blind = out.blind + 1
            out.blind_ids[#out.blind_ids + 1] = f.id
            out.needed[f.id] = best          -- nil = no shared key at ANY cap
        end
    end
    return out
end

-- ── anti-unification: refine a near-clone's holes into typed parameters ───────
-- The banked identify→perform close: a near-clone's TEMPLATE is the helper the two
-- copies could factor into, and its HOLES are the helper's parameters. M.near reports
-- holes at ROW granularity (a whole differing statement); anti_unify_row descends the
-- two rows' expression trees in lockstep to pinpoint the DIVERGENT LEAF and classify it:
--   value hole (lit / global-name / field / operator) — a clean parameter, extractable;
--   struct hole (different node kind or arity, or a local-vs-global mismatch) — NOT a
--     value parameter (the shapes differ), so the pair is not a clean auto-extraction.
-- Two local names differing is NOT a hole (alpha-equivalent — the copies just renamed).

local function is_local(n, locals) return locals and locals[n] or false end

--- ★★★ IS THIS NAME BOUND BY AN ENCLOSING DEFINITION (CART-0975)? `local_deps` reads
--- ONE function's locals, so a name the enclosing function binds — an UPVALUE — reads
--- as bound by nobody, and `scope = 'no-local'` then means two different things at
--- once: "a global or a free name" and "the enclosing scope's, which the CALL SITE
--- would still have". The witness is `report` in commands/analysis.lua's
--- `report_cmd#ret`, the thunk parameter landed in f68251a; it was classified right by
--- accident twice before this existed.
---
--- ⚠ IT WALKS OUT, ONE LEVEL AT A TIME, AND STOPS AT FILE SCOPE. `store.enclosing`
--- returns the innermost containing DEFINITION and nil at file scope, so the loop
--- terminates on the module boundary rather than on a depth guess.
--- ⚠ AND WITHOUT A STORE IT CANNOT ANSWER, so it says so instead of guessing: the
--- caller keeps the older, caveated `no-local`.
--- ★ THROUGH boundat's FLOW TIER (CART-2369), each enclosing level's OWN bindings (`nested = false`): its parameters,
--- its rows' defs and its spec's loop binders. Before, this read `eo.stmts` — `expr.of` keeps the rows at
--- `eo.fl.stmts` — so an enclosing function's ASSIGNMENTS were never seen, only its parameters, and a local the
--- enclosing function declared read as `no-local`. The flow tier is coarse (no position: a binding AFTER the closure
--- counts too, as it did here before) and answers the same in every language.
--- ⚠ NOT THE SCOPE TIER, even in Lua: path containment answers "bound anywhere under this function", nested siblings
--- included, which is not "bound by this enclosing definition".
local function bound_by_enclosing(node, store, fn_id, seen)
    if not (node and store and store.enclosing) then return nil end
    local free = {}
    expr.walk(node, function (n) if n.k == 'name' and n.n then free[n.n] = true end end)
    if not next(free) then return nil end
    local names = {}
    for k in pairs(free) do names[#names + 1] = k end
    table.sort(names) -- (the first bound name, deterministically)
    local ba = require 'cartograph.boundat'
    local e = store.enclosing(fn_id)
    local depth = 0
    while e and depth < 16 do
        depth = depth + 1
        local h = seen[e.id]
        if h == nil then
            local ok, r = pcall(ba.flow_of, store, e.id, { nested = false })
            h = (ok and r) or false
            seen[e.id] = h
        end
        if h then
            for _, nm in ipairs(names) do
                if h.names[nm] then return nm, e end
            end
        end
        e = store.enclosing(e.id)
    end
    return nil
end

--- ★★★ THE LOOP BINDERS df NEVER RECORDS AS A DEF (CART-0876). `for _, g in pairs(t)`
--- puts `g` in `use` and never in `def` — spec/contract.lua says exactly that where it
--- declares `binders` — so `fn_rows`' `locals` (params ∪ df-defs) MISSES every loop
--- variable and the anti-unifier below then reads one as a GLOBAL. Measured over `lua/`
--- at max_dist 20: of the 22 `localglobal` struct holes, SEVENTEEN are two loop
--- variables facing each other (`caller` ⇄ `id` in lsp.lua's two call-hierarchy
--- handlers, `T` ⇄ `b` in tai.lua, `cand` ⇄ `p` in bash.lua) — names that are
--- alpha-equivalent and should mint no hole at all. Only FIVE are the arm's real
--- population: a module upvalue (`M`, `FOLDED_FIELDS`) or a stdlib global (`table`).
--- At the SHIPPED max_dist of 2 the arm fires ZERO times; the whole population lives
--- above the default, which is why nothing gated caught it.
---
--- ⚠ A VIEW, AND THE ROW-KEY SET IS NOT TOUCHED. The prototype made the same choice
--- running this experiment (~/tools/templates NEARBINDERS.md: "Loop variables are not
--- recorded as definitions by cartograph's flow, so they are read off the `for` clause
--- nodes"; its harvester notes "a copy; cartograph's set is not touched"). `f.locals`
--- feeds every row term and key, so widening it THERE moves every exact/near tier
--- count and every clone baseline — a different change owing its own before/after. This
--- widens only what `anti_unify_row`, `local_deps` and `debruijn` read, so the pairs and
--- their distances come out bit-identical and only a hole's CLASSIFICATION moves.
---
--- ⚠ SPEC-DECLARED, NOT A NODE LIST HERE — the same declaration `expr.build` reads, for
--- the same reason (one place a grammar can be forgotten, not two). An entry carrying
--- `defs` is SKIPPED: those names already reach `s.def` through the IR's binder path
--- (bash's `local i len`), and harvesting them again would be a second, drifting copy.
--- `child` names a container holding the bound names; WITHOUT it only the FIRST name kid
--- binds and the rest are bounds — `for i = 1, n` must not bind `n`, because a name
--- wrongly called local is the one error this must never make: two differing locals are
--- alpha-equivalent, so a false local SWALLOWS a real divergence instead of reporting it.
local binder_rule_cache = {}
local function binder_rule(lang)
    if not lang then return nil end
    local hit = binder_rule_cache[lang]
    if hit ~= nil then return hit or nil end
    local rule = false
    local ok, ts = pcall(require, 'cartograph.providers.treesitter')
    local sp = ok and ts.spec and ts.spec[lang]
    if sp and sp.binders then
        rule = {}
        for _, b in ipairs(sp.binders) do
            if b.node and not b.defs then rule[b.node] = b.child or true end
        end
        if next(rule) == nil then rule = false end
    end
    binder_rule_cache[lang] = rule
    return rule or nil
end

--- The names a FIELD-declared binder binds in `eo`'s tree (CART-1973) — the binders `with_binders` cannot honour, its
--- IR having no field names — and a `tree` one's, whose container the IR collapses to a bare name (CART-2328). Empty when the language declares none or `eo` carries no tree.
local field_binders_cache = {}
function field_bound(eo) -- (the local declared above fn_rows)
    local lang = eo and eo.lang
    local tree = eo and (eo.fn or eo.root)
    if not (lang and tree and eo.src) then return {} end
    local fb = field_binders_cache[lang]
    if fb == nil then
        fb = false
        local ok, ts = pcall(require, 'cartograph.providers.treesitter')
        local sp = ok and ts.spec and ts.spec[lang]
        for _, b in ipairs(sp and sp.binders or {}) do
            -- (`tree`: a binder whose container the IR collapses when it holds one name, CART-2328)
            if (b.field or b.tree) and not b.defs then fb = fb or { stop = ts.flow_stop(lang) }; fb[#fb + 1] = b end
        end
        field_binders_cache[lang] = fb
    end
    if not fb then return {} end
    -- (not into a nested function: its rows are not these — flow's own stop set. MEASURED on lua/: without it
    -- algebra.lua's M.ho_fn_term took `n` from its inner closure's `for n = …`)
    return expr.bound_names(tree, eo.src, fb, fb.stop)
end

--- `locals` widened with the loop variables bound anywhere in `exprs` (the pair-side's
--- row expressions). Returns `locals` ITSELF when the language declares no binders or
--- the body binds none, so the common case allocates nothing; otherwise a table whose
--- `__index` is the original, which is what keeps this a view rather than a mutation.
function with_binders(exprs, lang, locals) -- (the local declared above fn_rows)
    local rule = binder_rule(lang)
    if not rule or not locals then return locals end
    local out
    local function add(n)
        out = out or setmetatable({}, { __index = locals })
        out[n] = true
    end
    local function visit(n)
        local want = n.k == '?' and n.t and rule[n.t]
        if not want then return end
        for _, c in ipairs(n.kids or {}) do
            if want ~= true then
                if c.k == '?' and c.t == want then
                    for _, g in ipairs(c.kids or {}) do
                        if g.k == 'name' then add(g.n) end
                    end
                end
            elseif c.k == 'name' then
                add(c.n)
                break -- the numeric `for`: the first name is the binder, the rest bounds
            end
        end
    end
    -- ⚠ EACH LIST WALKED SEPARATELY, never `ipairs { row.lhs, row.rhs }` — that stops at
    -- the first nil and silently drops the other side (CART-0746's copied-walker bug).
    for _, row in ipairs(exprs or {}) do
        if row then
            for _, x in ipairs(row.lhs or {}) do expr.walk(x, visit) end
            for _, x in ipairs(row.rhs or {}) do expr.walk(x, visit) end
            if row.cond then expr.walk(row.cond, visit) end
        end
    end
    return out or locals
end

--- ★★★ WHICH LOCALS DOES THIS SUBTERM ACTUALLY READ? That list IS the signature of
--- the helper parameter the hole would become (CART-0876; NEARBINDERS.md ran exactly
--- this over these pairs). A hole reading NO local is a VALUE parameter — hand it a
--- value. A hole reading locals is a FUNCTION parameter applied to them: the
--- prototype writes it `Y(c) : c.line = callrec.line(c)`, ONE parameter with EIGHT
--- sites, and that dependency list is what the extract verb must put in the helper's
--- argument list.
--- ⚠ IT NARROWS TO WHAT IS USED, not what is in scope (the prototype's `Sol` does the
--- same). A subterm sitting under ten locals but reading one takes one argument.
--- ★ `is_local` is the SAME predicate `anti_unify` uses, so a name counted here is a
--- name that function alpha-collapsed — not a second notion of localness.
local function local_deps(node, locals)
    local out = {}
    if not node or not locals then return out end
    local seen = {}
    expr.walk(node, function (n)
        if n.k == 'name' and is_local(n.n, locals) and not seen[n.n] then
            seen[n.n] = true; out[#out + 1] = n.n
        end
    end)
    table.sort(out)
    return out
end

--- ★★★ THE FIRST LOCAL A LIFTED SPAN NEEDS AND THE CALL SITE CANNOT NAME, or nil.
---
--- CART-0984: a `field` hole does NOT lift the field name — it lifts THE WHOLE ACCESS,
--- because `A.unify` and `A.join` share a base and differ in one leaf, so the value the
--- call site passes is `A.unify`. That is right whenever the base is nameable THERE, and
--- silently wrong when it is not: measured on our own tree, folding
--- `M.template_meet <-> M.template_join` emitted `template_meet_extracted(a, b, opts,
--- A.unify, …)` where `A` is `local A = alg.load()` INSIDE the body it extracted from.
--- The result parses, the helper exists, both call sites exist — every declared guard
--- passes — and the call site does a global read: "attempt to index global 'A'".
---
--- ★★ THE NAME ARM HAS ALWAYS CHECKED THIS and the field arm never did. A diverging
--- NAME that is a local outside the parameter set becomes a `localglobal` struct hole,
--- commented "a local the call site cannot name". This is the same question asked of a
--- field hole's BASE, and the answer comes from the same set: `pair.a.params`, which
--- `fn_rows` already computes as the parameters a body does not redefine.
---
--- ⚠ NO `params` SET MEANS NO CLAIM, SO ANY LOCAL IS UNNAMEABLE. The name arm behaves
--- the same way (its `ps` is nil and the local falls through to `localglobal`): without
--- the set we cannot show the call site can name it, and guessing yes is how this got
--- shipped in the first place.
local function unnameable_local(node, locals, params)
    for _, nm in ipairs(local_deps(node, locals)) do
        if not (params and params[nm]) then return nm end
    end
end

--- ★★★ Mer-S, THE MERGE RULE (Baumgartner & Kutsia 2014 §3, BK.md: "merge identical
--- stored pairs into one variable; drop empty ones"). It is the same idea as the value
--- holes' grouping one sort up, and it is NOT cosmetic: merging equal stored pairs is
--- what makes a generalization LEAST. The survey states it about this very file —
--- "analyze_pair groups holes by the pair of values, which is Plotkin's rule and gives
--- the non-linear variant ... the non-linear answer is STRICTLY more specific" — and
--- the witness runs in our own suite (tests/vendor/algebra_spec.lua, the `linear` flag:
--- instance_of holds one way and fails the other). ⇒ AN UNMERGED TEMPLATE IS STRICTLY
--- MORE GENERAL THAN THE LGG, so eight separate struct holes for one divergence were
--- not a formatting defect: they were a different, worse answer.
---
--- ⚠ AND THE KEY IS NOT LITERAL EQUALITY OF THE TWO SIDES. Higher-order Mer is done by
--- Lemmas 4-6 (HOPAU.md, hopau.lua): "each store entry's pair is closed over its
--- argument variables in FIRST-OCCURRENCE ORDER and keyed by DE BRUIJN form; equal keys
--- merge, the permuting matcher being the correspondence of the two orderings". Keying
--- on the raw text would split `nm -> #info + 1` from `out -> #stats + 1`, which are one
--- parameter applied to different arguments.
---
--- ★ AND THE KEY IS THE ALGEBRA'S VARIANT RELATION (CART-1412): the node as a term with its locals as holes named
--- after them, hashed modulo renaming those holes by first occurrence — the de Bruijn form, without the hand-rolled
--- `rcanon` shape plus index sequence it replaces. ACCEPTED by partition-join over every sub-expression of our tree
--- (9433 classes / 80218 nodes, 0 split, 0 merged).
--- ⚠ `ordered` IS THE TERM'S PREORDER, which is SOURCE order: rcanon visited a call's ARGUMENTS before its callee
--- (`store.materialize(rel)` gave `rel, store`), so 753 of those 80218 dependency lists change order — the helper's
--- parameters now read left to right. The key and the list use one traversal, so "the k-th dependency" still means
--- the same thing at every merged site.
--- @return string key, table ordered  the de Bruijn key and the first-occurrence deps
local function debruijn(e, locals)
    local alg = require 'cartograph.algebra'
    local A = alg.load()
    if not A then error('clones: the algebra cannot key a struct hole: ' .. tostring(select(2, alg.available()))) end
    local t = alg.term(e, locals or {}, nil, nil, 'holes')
    if not t then error('clones: a struct hole the algebra cannot build') end
    local ordered, seen = {}, {}
    local function walk(u)
        if u.k == 'hole' and not seen[u.h] then seen[u.h] = true; ordered[#ordered + 1] = u.h end
        for _, c in ipairs(u.kids or {}) do walk(c) end
    end
    walk(t)
    return A.equality('variant').hash(t), ordered
end

-- "nameA / nameB" for a pair, for report headers
local function p_name(pair) return ('%s / %s'):format(pair.a.name, pair.b.name) end

-- descend e1,e2 in lockstep; append {kind,a,b} per divergence to `holes`.
-- returns true iff structurally alignable (no struct hole below here).
--- ★★★ DOES ONE SIDE KEEP SOMETHING THE OTHER ALSO HAS? That is the question a
--- `kind` struct hole cannot answer from its own tag, and it is the difference
--- between ENCLOSURE and REPLACEMENT:
---     c.line   against   callrec.line(c)   share `c`   -> the wrapper's argument
---     require 'x'  against  transport      share nothing -> a whole-term swap
--- Exactly computable from the two nodes the hole already carries, using the
--- canonical walker and the canonical key — no new traversal, no new authority.
--- ⚠ IT USES `expr.key`, WHICH KEEPS REAL NAMES, not `rcanon`'s alpha-collapsed
--- form. That is deliberate and it is the conservative direction: two DIFFERENT
--- locals will not be mistaken for a shared base. The cost is that a genuinely
--- shared base which was RENAMED between the copies reads as unshared.
local function shares_subterm(x, y)
    if not x or not y then return false end
    local seen = {}
    expr.walk(x, function (n) seen[expr.key(n)] = true end)
    local hit = false
    expr.walk(y, function (n) if seen[expr.key(n)] then hit = true end end)
    return hit
end

--- ★★★ A STRUCT HOLE WITH NO SIDES IS STILL A DIVERGENCE, AND IT USED TO BE AN
--- INVISIBLE ONE (CART-0974). Three sites below mint `{ kind = 'struct' }` and
--- nothing else — no `xn`/`yn` to print, no `why` to bucket, no span to point at.
--- They are counted in `struct`, so `covered ~= struct` and the verdict is
--- `uncrossed`; they carry no cause, so they fell through the `else` into
--- `why_kind`, the number tools/algebradrive.lua scores against the prototype; and
--- the proposal's `differs:` lines cannot name them, so a reader saw parameters
--- that appear to cover everything under a blanket "something blocks this".
---
--- MEASURED over lua/cartograph BEFORE this change, traced to the mint site by
--- instrumenting each one (a guess would have been wrong: the witness pair's hole
--- reads like a missing sub-term and is a width disagreement):
---     max_dist  2    1 of 20 struct holes    rowarity 1
---     max_dist 20  611 of 2567 (24%)         rowarity 455 · absent 156 · norow 0
--- ⚠ `norow` NEVER FIRES and is kept as a guard, not a taxonomy entry with a
--- population: `anti_unify_row` is reached only from a `match` or `sub` op, both of
--- which imply two rows — a missing row is `ins`/`del` and is counted in `insdel`.
--- ⚠ `absent` HAS ONE SITE, AND ONLY ONE: all 156 come from this function's last
--- line, `anti_unify(r1.cond, r2.cond)` where exactly one control head has a
--- condition. It now carries that side's node and span, so after this change the
--- FULLY sideless population is `rowarity` alone — 455 of 2567 (18%).
---
--- ⚠ AND THEY STAY IN THE COUNT. Dropping them would flip 1 pair at max_dist 2 and
--- 11 at 20 from `uncrossed` to `covered`, and every flip would claim a helper
--- covers a divergence that has no term to stand at. The defect is the RENDERING,
--- not the verdict; what these gain here is a cause and a position. Verified: the
--- verdict histogram is byte-identical either side of this change.
---
--- ★ AND IT UN-MIXES A NUMBER THAT WAS ALREADY BEING SCORED. `why_kind` — the count
--- tools/algebradrive.lua compares against the prototype's own — goes 1975 -> 1364 at
--- max_dist 20, because 611 holes in it were never `kind` divergences at all.
--- ★★★ AN OPERAND THAT IS ONLY SOMETIMES EVALUATED CANNOT BE HOISTED TO A CALL SITE
--- (CART-0876). `tp = tp or require 'cartograph.transport'` against
--- `tp = tp or transport` is a real pair in this tree, and its divergence reads as a
--- perfect value parameter — two closed terms, nothing to abstract over. It is not
--- one: the `require` runs only when `tp` is falsy, and an argument runs always. Lift
--- it and the module loads on every call. That is a BEHAVIOUR change past every gate
--- the transaction has, because the result still parses and still passes the tests
--- that never exercised the falsy branch.
---
--- ⚠ THE SET IS THE DECLARED LANGUAGES' SPELLINGS AND ITS GAPS ARE A KNOWN ABSENCE,
--- not a claim of completeness: a grammar whose short-circuit is spelled some other
--- way gets NO caveat here, and that is the under-warning direction. Naming the set is
--- what makes the gap auditable — the alternative, treating every binary operator as
--- short-circuiting, warns on `a + b` and teaches the reader to ignore it.
local SHORTCIRCUIT = {
    ['or'] = true, ['and'] = true,     -- lua, python, ruby, php (the word forms)
    ['||'] = true, ['&&'] = true,      -- c, cpp, java, javascript, php, rust, zig, go
    ['??'] = true, ['?:'] = true,      -- php / javascript null-coalescing
}

-- ★ THE HAND-WRITTEN WALKER THAT STOOD HERE IS GONE (CART-0939). Fifteen recursion sites, one per expr kind, answered
-- "where do two expressions differ, and how"; every caller now asks the algebra — alg.anti_unify (the binary lgg read
-- back into these records), through `au_alg` below for a pair's rows (locals, the renaming context, the field-hole
-- mark) and directly for element_template / match / the census's alignment. Accepted before the swap by a ROW join,
-- every field and the renaming maps, and by analyze_pair's output on every near pair of four corpora (see the commit).

-- A hole's POSITION, as a string. `at` is either a packed integer or the
-- {start,end} table depending on where the node came from, so it goes through
-- the `at` accessors rather than being indexed — the seam `guards.lua` fences,
-- and the one `findings.record_lint` was written past.
local function span_key(a)
    if not a then return nil end
    return ('%d:%d-%d:%d'):format(at.sl(a), at.sc(a), at.el(a), at.ec(a))
end

--- THE ELEMENT TEMPLATE OF A CONTAINER — what its members have in common, and
--- where they differ (CART-0766). The first half of the insert verb's
--- disambiguation, and useful on its own: "what shape are this table's members"
--- is the question `instrumentcensus` had to answer by hand when it met a table
--- built by a loop.
---
--- ★★ THERE IS NO NEW REPRESENTATION HERE, WHICH IS THE POINT. A template IS
--- (a DONOR member, the holes across all members). Every hole record carries
--- `at_a`/`at_b` — the SOURCE SPANS — so the donor's text
--- plus the hole spans is a complete substitution recipe, and rendering never has
--- to emit source from the IR (which is lossy about surface).
---
--- ⚠ `alignable = false` IS A FIRST-CLASS ANSWER, not a failure. A `struct` hole
--- means the members do not share a shape at all — measured at 6-31% of
--- containers depending on language — and a caller must be told that rather than
--- handed a template built from one arbitrary member.
--- ★★ AND `varying` IS WHAT MAKES `M.match` DISCRIMINATE (CART-0766 step B). A
--- template's holes are the positions where the members ALREADY DISAGREE, so a
--- payload diverging THERE is instantiating the template, while a payload
--- diverging anywhere ELSE is a different shape wearing the same outline. Without
--- that split every divergence binds, the template matches everything, and
--- matching everything disambiguates nothing — `leaf-vs-tree` one layer up: a
--- predicate that fires on every shape has stopped being a predicate.
---
--- ★ THE POSITION KEY IS THE DONOR'S SOURCE SPAN, and it costs no new plumbing.
--- Every hole records `at_a` in the LEFT side's coordinates, the left side is
--- always `ms[1]`, and `M.match` walks that same donor — so `at_a` already IS
--- positional identity. MEASURED BEFORE RELYING ON IT (probe, our own lua tree,
--- 2405 containers with n>=2): 7760 of 7760 VALUE holes carry a span. The only
--- spanless ones were 85 `struct` — refusals, which need no key — and 56
--- `operator`, now given the enclosing node's span. The alternative, threading a
--- path through `anti_unify`, touches fifteen recursion sites in a walker that
--- four other flows share, to recompute a key the data already carries.
---@param container table  an expr node (`k == 'table'`)
---@return table { n, alignable, donor, holes, varying, unkeyed, why? }
function M.element_template(container)
    if type(container) ~= 'table' or container.k ~= 'table' then
        return { n = 0, alignable = false, why = 'not a container' }
    end
    local ms = container.kids or {}
    if #ms == 0 then return { n = 0, alignable = false, why = 'no members' } end
    -- ★ ONE MEMBER IS ALIGNABLE AND TEACHES NOTHING. A template needs a second
    -- instance to have any holes at all, so say so rather than imply a shape was
    -- confirmed: `holes` is empty either way and the two cases are not the same.
    if #ms == 1 then
        return { n = 1, alignable = true, donor = ms[1], holes = {},
            varying = {}, unkeyed = 0,
            why = 'a single member is a shape, not yet a template' }
    end
    local alg = require 'cartograph.algebra'
    local holes, alignable = {}, true
    for i = 2, #ms do
        -- ⚠ EMPTY LOCALS: a container's members are declarations, not a function
        -- body, so nothing here is alpha-renameable. A locals map would silently
        -- equate two DIFFERENT names as "both local".
        -- ★ THE LGG, NOT THE WALKER (CART-0939): `alg.anti_unify` is the binary
        -- generalize read back into the walker's records. ROW-JOINED against the
        -- walker before the swap — every field, node identity and order — identical
        -- on 7 corpora in 4 languages (~13.8k donor/member and donor/payload pairs).
        local ok, hs = alg.anti_unify(ms[1], ms[i], { shortcircuit = SHORTCIRCUIT })
        if not ok then alignable = false end
        for _, h in ipairs(hs) do holes[#holes + 1] = h end
    end
    local varying, unkeyed = {}, 0
    for _, h in ipairs(holes) do
        if h.kind ~= 'struct' then
            local key = span_key(h.at_a)
            -- ⚠ COUNTED, NOT SWALLOWED. A value hole with no span is a position
            -- `M.match` cannot recognise, and a template that quietly forgets one
            -- would report a legitimate instantiation as a mismatch. `M.match`
            -- refuses on a non-zero count rather than guessing; the probe above
            -- says the count is zero today, and this is what would tell us it
            -- stopped being.
            --
            -- ★ THE SPAN IS KEPT, NOT JUST THE KIND (CART-0766 step C). `M.match`
            -- only ever asks whether a key is present, but `M.render` has to
            -- SUBSTITUTE at that position, so it needs the range back — and
            -- re-deriving it from the key string would be parsing a key we
            -- formatted, which is the pattern CART-0746 cost a day to.
            if key then
                varying[key] = { kind = h.kind, at = h.at_a, encloses = h.at_encloses }
            else
                unkeyed = unkeyed + 1
            end
        end
    end
    return { n = #ms, alignable = alignable, donor = ms[1], holes = holes,
        varying = varying, unkeyed = unkeyed }
end

-- anti-unify two whole rows ({lhs, rhs, cond}); lists of differing length are structural.
--- ★★★ THE POSITIONS A RESOLVER READS AS A LITERAL — and lifting one to a VALUE
--- parameter destroys the fact it carries. Two shapes today, both the import seam:
---     require('cartograph.narrow')            the path argument
---     require('cartograph.narrow').report     the selector on the result
--- Turn either into a parameter and `require(mod)[fn]` resolves to NOTHING: the
--- import edge and the reference to the report function both stop existing.
---
--- ★★ MEASURED, ON OUR OWN TREE, BEFORE THIS EXISTED (CART-0878). Extracting six
--- command callbacks with the module and report as STRING parameters took
--- commands/analysis.lua from 17 import edges to 11, and three report functions
--- (`report_blocks`, `param_report`, `devirt_report`) became unreferenced. The same
--- six extracted with the call passed as a FUNCTION cost nothing and removed exactly
--- the same duplication — 32 near-clone pairs to 7 either way. Cross-checked by the
--- algebra's scope graph, whose `module` resolution class went 31 -> 25 -> 31 over
--- the same three variants: two analysers, different IRs, the same six facts.
---
--- ⚠ SO THIS IS NOT A REFUSAL. A hole here is still extractable; what it costs is
--- known, and the cost is zero if it is lifted as a function rather than a value.
--- The proposal says so and leaves the choice — a rule source may only refuse, and
--- this is not a rule, it is a price.
---
--- ⚠⚠ AND IT PRICES VALUE HOLES ONLY — A WRAPPER DIVERGENCE IS STRUCTURALLY OUT OF
--- REACH, NOT MERELY UNHANDLED. `c.line` against `callrec.line(c)` is a STRUCT hole
--- (`field` facing `call`, why='kind'), struct holes never become parameters, and
--- `params` drops them before any price is read. So the accessor-seam cluster
--- CART-0878 names cannot be priced by this mechanism at all. Tested 2026-09-19 by
--- going and looking, not by reasoning about it: the price has exactly two shapes,
--- both the import seam, and two instances are not a class. If a wrapper ever needs
--- a price, the struct hole already carries the two nodes (`xn`/`yn`) it would be
--- computed from — that is a design change to the price, and it is not made here.
---
--- ⚠ AND IT IS THE SPEC'S `import_call`, NOT THE STRING `require`. lua says
--- `require`, ruby says `require_relative`, php declares none and gets nothing —
--- which is honest: php's import edges come from `import_query`, a shape this test
--- does not model, so it reports no cost rather than a wrong one.
local function literal_dep_sites(r, imp, out)
    local function scan(e)
        if type(e) ~= 'table' then return end
        if e.k == 'call' and e.f and e.f.k == 'name' and e.f.n == imp then
            local a1 = e.a and e.a[1]
            if a1 and a1.k == 'lit' and a1.at then out[#out + 1] = { at = a1.at, why = 'an import path' } end
        elseif e.k == 'field' and e.at and e.b and e.b.k == 'call'
            and e.b.f and e.b.f.k == 'name' and e.b.f.n == imp then
            out[#out + 1] = { at = e.at, why = 'a member of an import' }
        end
    end
    for _, e in ipairs(r.lhs or {}) do expr.walk(e, scan) end
    for _, e in ipairs(r.rhs or {}) do expr.walk(e, scan) end
    if r.cond then expr.walk(r.cond, scan) end
end

local function same_at(x, y)
    if not x or not y then return false end
    return at.sl(x) == at.sl(y) and at.sc(x) == at.sc(y)
        and at.el(x) == at.el(y) and at.ec(x) == at.ec(y)
end

--- WHERE A ROW IS, for the two row-level struct holes below. A row is
--- `{ lhs = {…}, rhs = {…}, cond? }` and carries NO span of its own (measured) —
--- its position is its first expression's. Returns nil rather than guessing when the
--- row is empty, so a caller cannot mistake a missing span for column 1.
local function row_at(r)
    if type(r) ~= 'table' then return nil end
    local e = (r.lhs or {})[1] or (r.rhs or {})[1] or r.cond
    return e and e.at or nil
end

-- ★ THE WALKER'S PER-EXPRESSION CALL, BY THE LGG (CART-0939): alg.anti_unify with the pair's locals, the renaming
-- context threaded in place, and the field-hole mark answered here (`unnameable_local` reads clones' own scope facts).
-- anti_unify_row takes it as its last argument; the walker stays the default until the pair-level join says equal.
local function au_alg(e1, e2, la, lb, holes, ctx)
    local ok, hs = require('cartograph.algebra').anti_unify(e1, e2, { locals_a = la or {}, locals_b = lb or {}, ctx = ctx,
        shortcircuit = SHORTCIRCUIT, type_struct = true,
        unnameable = function (base, side)
            return unnameable_local(base, side == 'a' and la or lb, ctx and (side == 'a' and ctx.pa or ctx.pb))
        end })
    for _, h in ipairs(hs) do holes[#holes + 1] = h end
    return ok
end

local function anti_unify_row(r1, r2, la, lb, holes, imp, ctx, au)
    au = au or au_alg -- (the walker this replaced is gone — CART-0939; the argument stays for a differential)
    local row_start = #holes
    if not r1 or not r2 then
        -- `norow`: MEASURED UNREACHED and kept as a guard (see anti_unify's note).
        -- Both call sites pass rows an alignment op paired, so a one-sided row is an
        -- `ins`/`del` and never arrives here. Tagged so that if it ever does fire the
        -- cause is named rather than pooled into `kind`.
        holes[#holes + 1] = { kind = 'struct', why = 'norow',
            at_a = row_at(r1), at_b = row_at(r2) }
        return false
    end
    if #(r1.lhs or {}) ~= #(r2.lhs or {}) or #(r1.rhs or {}) ~= #(r2.rhs or {}) then
        -- `rowarity`: the two rows are aligned but their ASSIGNMENT WIDTHS differ —
        -- `local a = f()` against `local a, b = f()`. ⚠ ITS OWN BUCKET, NOT `arity`:
        -- that one is a call's argument list or a node's kid list, both INSIDE one
        -- expression, while this is the statement's shape. Merging distinct structural
        -- facts to save a bucket is how `why_kind` became a mixed population.
        -- ★ It is the DOMINANT sideless cause — 455 of 611 at max_dist 20, and the
        -- only one at the shipped max_dist of 2.
        holes[#holes + 1] = { kind = 'struct', why = 'rowarity',
            at_a = row_at(r1), at_b = row_at(r2) }
        return false
    end
    local ok = true
    -- ★★★ WHICH SIDE A HOLE CAME FROM, RECORDED WHERE IT IS FREE (CART-0941).
    -- This function already separates the two loops; until now it threw the
    -- distinction away, and a divergent field SELECTOR on an assignment TARGET
    -- reached `cloneextract` as an ordinary value hole. It substitutes them, so
    -- `self.alpha = alpha` became `hp1 = alpha` and THE FIELD WRITE WAS LOST —
    -- reproduced end to end, valid Lua, past the `parses` gate.
    --
    -- ⚠ TAGGED BY RANGE, NOT BY THREADING A PARAMETER. `anti_unify` appends to
    -- `holes` from fifteen recursion sites; passing a side through all of them to
    -- set one field is the change this codebase keeps paying for (CART-0928's two
    -- stop lists, CART-0932's two set-builders). The loop knows the answer for
    -- every hole it produced, so it marks the range it just appended.
    --
    -- ★ AND THE DESTINATION KIND COMES FROM THE ROW, NOT FROM THE HOLE. `r1.lhs[i]`
    -- IS the destination expression and its `k` is the kind — `name`, `field` or
    -- `index`. MEASURED on our own tree (3000 functions): 14406 name, 4822 index,
    -- 1214 field, so 29.5% of writes are not plain names. `dest` carries it so a
    -- consumer can DISPATCH rather than only refuse: a differing selector on a
    -- `field` destination factors as `self[hp] = v`, while a differing key on an
    -- `index` destination is already a value and substitutes correctly today.
    --
    -- ★★★ AND `side` ALONE OVER-REFUSES, WHICH IS WHY `target` EXISTS. Every hole
    -- BELOW a destination is on the write side, but only the one that IS the
    -- destination is dangerous: substituting `t[k] = v`'s differing KEY is correct
    -- today (the key is already an expression), while substituting `self.alpha`
    -- replaces the target and the write is gone. A refusal keyed on `side` would
    -- forbid the first along with the second.
    --
    -- ⚠ IT IS DERIVED FROM THE TWO DESTINATION NODES, NOT BY MATCHING SPANS. The
    -- obvious test -- "the hole's `at_a` IS the destination's `at`" -- fails exactly
    -- where it is needed most: a method-call `field` node carries NO span at all
    -- (CART-0940), so in ruby and php both sides would be nil and every hole would
    -- compare equal to the destination. The divergence that produces the
    -- destination's own hole is computable from `d1`/`d2` directly, and that is
    -- the same condition `anti_unify` itself uses one level down.
    for i = 1, #(r1.lhs or {}) do
        local before = #holes
        local d1, d2 = r1.lhs[i], r2.lhs[i]
        ok = au(d1, d2, la, lb, holes, ctx) and ok
        -- does the TARGET ITSELF diverge, and in what
        local tk, tn1, tn2
        if d1 and d2 and d1.k == d2.k and (d1.k == 'field' or d1.k == 'name')
            and d1.n ~= d2.n then
            tk, tn1, tn2 = d1.k, d1.n, d2.n
        end
        for j = before + 1, #holes do
            holes[j].side = 'lhs'
            holes[j].dest = d1 and d1.k or nil
            -- ★ MATCHED BY VALUE, AND THE NESTED CASES WERE MEASURED RATHER THAN
            -- REASONED ABOUT -- the first cut of this comment claimed a nested
            -- repeat would tag both holes, and it does not. Three two-level
            -- destinations, run end to end:
            --   self.c.c / self.x.c   INNER differs  -> target=nil, PLANS, and the
            --                         result is `hp1.c = v`: the BASE is the
            --                         parameter and the write survives. Correct.
            --   self.b.c / self.b.d   OUTER differs  -> target=true, refused
            --   self.c.c / self.c.d   outer differs, inner name REPEATS the outer's
            --                         old value -> target=true, refused, and the
            --                         inner position is not tagged (it has no hole:
            --                         `c` faces `c` there)
            -- ⇒ The tuple matched is (kind, d1.n, d2.n), and a hole only carries
            --   BOTH of those when it is the destination's own divergence.
            if tk and holes[j].kind == tk and holes[j].a == tn1 and holes[j].b == tn2 then
                holes[j].target = true
            end
        end
    end
    -- ⚠ WHAT `guarded` DOES NOT COVER, AND WHY THE OBVIOUS EXTENSION IS WRONG
    -- (CART-0876). A statement inside `if c then ... end` is also conditional, and
    -- the tempting tag is "every hole in a row with a `cond`". I wrote it, and a test
    -- refused it: instrumented, the row that carries such a hole reports
    -- `cond=false` — the guarded statement is its OWN row, and the ctrlhead row holds
    -- the CONDITION, which this IR deliberately carries twice (in `cond` and in
    -- `rhs`; tests/synth_spec pins that). So the tag would have marked 368 condition
    -- holes as guarded by themselves. A condition always evaluates; that is what
    -- makes it a condition.
    --
    -- ⇒ KNOWING A ROW SITS INSIDE A GUARDED BLOCK IS A CFG QUESTION, not one
    -- `anti_unify_row` can answer from two rows — and it is already answered
    -- elsewhere: flow's guard summaries (`gw`) and `effects` exist for exactly this.
    -- Wiring them in is the effects check CART-0878 asks for before a template may
    -- become a transaction, and it is not this. `guarded` today means SHORT-CIRCUIT
    -- ONLY, the tests say so, and this paragraph is the absence stated rather than
    -- an over-claim left standing.
    for i = 1, #(r1.rhs or {}) do ok = au(r1.rhs[i], r2.rhs[i], la, lb, holes, ctx) and ok end
    if r1.cond or r2.cond then ok = au(r1.cond, r2.cond, la, lb, holes, ctx) and ok end
    -- ★ TAGGED BY RANGE, the same way `side` is, and for the same reason: the cost is
    -- a property of WHERE the hole sits, the row knows every hole it just produced,
    -- and threading a sixth parameter through `anti_unify`'s fifteen recursion sites
    -- is the change this file keeps paying for.
    if imp then
        local sites = {}
        literal_dep_sites(r1, imp, sites)
        if #sites > 0 then
            for j = row_start + 1, #holes do
                for _, sd in ipairs(sites) do
                    if same_at(holes[j].at_a, sd.at) then holes[j].literal_dep = sd.why; break end
                end
            end
        end
    end
    return ok
end

--- Anti-unify a near-clone pair (from M.near) into an extraction analysis:
--- { kind = 'value'|'structural'|'exact', holes = {…}, insdel = N }.
---   value      — every divergence is a leaf value (lit/name/field/op); the holes are
---                the parameters of the helper the two copies factor into. EXTRACTABLE.
---   exact      — no real divergence survived anti-unification (the near-distance came
---                from alpha-renaming the function-global slot pass couldn't see through);
---                the pair is actually an EXACT clone → :CartographMerge applies directly.
---   structural — a shape difference or an inserted/deleted statement; not a clean
---                value-parameterization (a callback/restructure, left to the human).
--- ★★★ CAN THIS EXPRESSION BE MOVED TO A CALL SITE (CART-0876)? `scope` says the call
--- site could NAME the argument and `guarded` says it is only sometimes evaluated. This
--- is the third question and the one CART-0878 asks for before a template may become a
--- transaction: moving an expression changes WHEN and HOW OFTEN it runs, and only a
--- pure one is indifferent to both.
---
--- ⚠ ONLY A PROOF LICENSES, AND ABSENCE IS NEVER THE PROOF. Returns 'pure' when every
--- call inside the expression resolves to something PROVEN pure, and otherwise a REASON
--- naming the first thing it could not establish. A hedge does not count: `effects.purity`
--- spells its hedged tier `pure~`, and a tilde is the analysis saying it had to assume
--- something. Reading `pure~` as pure is how a hedge becomes a fact.
---
--- ⚠ AND ITS OWN FRONTIER, STATED: an expression with NO call is reported pure, which is
--- true of a literal and a local read and NOT guaranteed of a field read — lua's
--- `__index` can run code behind `a.b`. Metatable-aware field purity is the type layer's
--- question, not this one, and claiming it here would be the same over-reach the tilde
--- above refuses. `no_store` is a distinct answer from `pure`: a caller that passed no
--- store gets told so rather than defaulted.
local function move_purity(node, store, fn_id, lang)
    if not node then return nil end
    if not store then return 'no_store: the caller supplied no graph to resolve calls in' end
    local sites, byat = {}, {}
    local okt, t = pcall(function () return store.topo():sites(fn_id) end)
    if okt and t then sites = t end
    for _, c in ipairs(sites) do
        if c.at then byat[('%d:%d'):format(at.sl(c.at), at.sc(c.at))] = c end
    end
    local reason
    expr.walk(node, function (n)
        if reason or n.k ~= 'call' then return end
        local key = n.at and ('%d:%d'):format(at.sl(n.at), at.sc(n.at))
        local c = key and byat[key]
        if not c then
            reason = ('a call this graph did not record (%s)'):format(
                tostring(n.f and n.f.n or '?'))
            return
        end
        if c.to then
            local lab = require('cartograph.effects').purity(store, c.to)
            if lab ~= 'pure' then
                reason = ('`%s` is %s'):format(tostring(c.callee),
                    lab and (lab == 'pure~' and 'pure only under a HEDGE' or lab)
                        or 'unsummarized')
            end
            return
        end
        -- unresolved: the stdlib profile is the only other authority
        local sig = lang and require('cartograph.effects')
            .sig_of(lang, c.full or c.callee, c.method)
        if not sig then
            reason = ('`%s` resolves to nothing this graph knows'):format(tostring(c.callee))
        elseif not sig.pure or sig.io or sig.nondet then
            reason = ('`%s` is %s in the stdlib profile'):format(tostring(c.callee),
                sig.io and 'io' or sig.nondet and 'nondeterministic' or 'not declared pure')
        end
    end)
    return reason or 'pure'
end

function M.analyze_pair(pair, store)
    local holes, insdel, rows = {}, 0, {}
    -- the language's import verb, for the literal-dependency price (see
    -- `literal_dep_sites`). A language that declares none simply gets no price.
    local imp
    local lang = pair.a.file and expr.lang_of(pair.a.file)
    if lang then
        local sp = expr.spec_module(lang) -- (a spec that RAISED is broken, not absent — CART-1156)
        imp = sp and sp.import_call or nil
    end
    -- the locals EACH SIDE actually binds, loop variables included (see
    -- `with_binders`). Read by the anti-unifier, the dependency lists and the Mer-S
    -- key — never by a row key, so no tier count moves.
    local locals_a = with_binders(pair.a.exprs, lang, pair.a.locals)
    local locals_b = with_binders(pair.b.exprs, lang, pair.b.locals)
    -- ONE per-pair context rather than four more positional arguments: the rename maps
    -- (see the `name` arm) and each side's PARAMETER set, which decides whether a local
    -- facing a global can be lifted as a value.
    local ctx = { ra = {}, rb = {}, pa = pair.a.params, pb = pair.b.params }
    -- ★★★ SEEDED FROM THE MATCHED ROWS FIRST, and the order is the point. A `match` row
    -- pairs two locals just as firmly as a `sub` row does; seeing only the subs, the map
    -- learns `caller ⇄ src` from the one differing row and never learns the `src ⇄ src`
    -- that contradicts it. The holes are DISCARDED — a matched row has an equal row key
    -- by construction, so the only thing it can contribute is the binding.
    -- ⚠ MATCHED ROWS CANNOT MANUFACTURE A CONFLICT. Their keys are equal under the
    -- function-global slot map, which the aligner already holds to a bijection, so the
    -- pairings they add ARE that bijection; a loop binder, not being a slot, is in a
    -- matched row only when the two names are literally the same.
    for _, o in ipairs(pair.ops) do
        if o.op == 'match' then
            anti_unify_row(pair.a.exprs[o.i], pair.b.exprs[o.j], locals_a, locals_b, {}, imp, ctx)
        end
    end
    for _, o in ipairs(pair.ops) do
        if o.op == 'sub' then
            -- per-ROW hole lists, then merged. The drift test below needs to know that a
            -- row diverges in exactly ONE place, which a single shared list cannot say.
            local rh = {}
            anti_unify_row(pair.a.exprs[o.i], pair.b.exprs[o.j], locals_a, locals_b, rh, imp, ctx)
            rows[#rows + 1] = rh
            for _, h in ipairs(rh) do holes[#holes + 1] = h end
        elseif o.op == 'ins' or o.op == 'del' then
            insdel = insdel + 1
        end
    end
    -- ★★★ "structural (needs a human)" IS TWO DIFFERENT ANSWERS WEARING ONE LABEL
    -- (CART-0881 rung 2). Measured by the prototype algebra against these very pairs
    -- (~/tools/templates NEARCLONES.md, 2026-09-10): ALL 31 structural pairs have a
    -- template. Eleven are pure row insertion/deletion — a HEDGE variable and nothing
    -- else. Twenty contain a WRAPPER: one side encloses what the other has bare, which
    -- is a CONTEXT variable, and it is typically SHARED ACROSS SITES (`c.line` against
    -- `callrec.line(c)` at eight sites = ONE accessor migration, stated once).
    -- Their sentence for it: "The verdict does not distinguish them; the template does."
    --
    -- ⚠ AND THE SIGNAL WAS ALREADY COMPUTED HERE AND THROWN AWAY. `holes` carries the
    -- struct entries; `params` below drops them (`if h.kind ~= 'struct'`), so the count
    -- reached no caller and the two classes rendered identically. Counting it is the
    -- whole change — nothing new is derived.
    --
    -- WHAT EACH SIGNAL MEANS, and they are independent:
    --   insdel  a WHOLE ROW exists on one side only            -> a hedge/repetition hole
    --   nstruct a row diverges in SHAPE, not in a leaf value   -> a wrapper candidate
    -- ★★★ A STRUCT HOLE ALREADY KNOWS WHY IT FIRED — the BRANCH that emitted it is
    -- the cause — and it used to throw that away, which is the third time in this
    -- arc a computed fact reached no caller (the struct COUNT, the row-pairing
    -- tie-break, this). The four sites are not one population:
    --     'arity'        a call or kid list of differing LENGTH. A hedge inside the
    --                    list; it encloses nothing, so NEVER a wrapper.
    --     'localglobal'  a local facing a global where the local is NOT a parameter,
    --                    so the call site cannot name it (see the `name` arm). When it
    --                    IS a parameter the hole is a value parameter and never
    --                    reaches this list. TWO over `lua/` at max_dist 20 of the five
    --                    such divergences; it fires ZERO times at the shipped
    --                    max_dist of 2, and on wow 5 holes over 5291 pairs. CART-0876.
    --     'rename'       two locals that do NOT rename consistently across the body —
    --                    a SWAP, not a rename. See the `name` arm.
    --
    -- ⚠ THE PROTOTYPE'S THIRTEEN ARE THE `kind` ARM, NOT `localglobal`, and this
    -- comment said otherwise. NEARBINDERS.md counts "local on one side, an expression
    -- on the other" — `nm = #info + 1`, `base = '/' .. path` — every one of which
    -- reaches the kind branch below. Its finding (all thirteen are function
    -- PARAMETERS, not wrappers) is a claim about `kind`, and is still open.
    --     'kind'         the two nodes have different kinds. GENUINELY AMBIGUOUS —
    --                    a call wrapping a field IS enclosure, a call facing a bare
    --                    name is a whole-term replacement.
    --
    -- ⚠ MEASURED AGAINST THE ALGEBRA over the 21 over-reports, and it corrected a
    -- prediction I had just made from a single witness ("most will be arity",
    -- reasoning from a vendored library that added a parameter):
    --     kind         13     <- the MAJORITY, and the ambiguous one
    --     arity         7
    --     localglobal   1
    -- So tagging the cause fences 8 of 21 soundly and leaves 13 needing the real
    -- question: does one side CONTAIN what the other has bare? One witness is not a
    -- population, even when it is the right witness.
    -- one expr.of per ENCLOSING definition per pair, not per hole
    local encl_memo = {}
    local nstruct, why_arity, why_kind, why_lg, kind_shared = 0, 0, 0, 0, 0
    local why_rename = 0
    -- CART-0974: the three SIDELESS causes, each its own counter for the same reason
    -- `rename` got one — a new cause falling into `why_kind` moves a number
    -- tools/algebradrive.lua scores against the prototype. These were ALREADY in it:
    -- 24% of struct holes at max_dist 20 carried no `why` at all, so that comparison
    -- has been running against a mixed population.
    local why_absent, why_rowarity, why_norow = 0, 0, 0
    local structs = {}
    for _, h in ipairs(holes) do
        if h.kind == 'struct' then
            nstruct = nstruct + 1
            structs[#structs + 1] = h
            -- the helper signature this hole would carry, per side
            h.deps_a = local_deps(h.xn, locals_a)
            h.deps_b = local_deps(h.yn, locals_b)
            -- ★★★ WHAT THE CALL SITE COULD PASS (CART-0876). The prototype's reading —
            -- "a bare local one side, an expression the other, and every one is a
            -- PARAMETER whose argument is the local here and the expression there" —
            -- is decidable from what is already computed, and the answer is not one
            -- thing. MEASURED over lua/cartograph, `kind` holes only:
            --     max_dist  2   body 3   param 3   no-local 3
            --     max_dist 20   body 1158  param 127  no-local 79
            -- ⇒ 85% NEED a function parameter and the current rendering is right for
            -- them. The other 15% are values the call site can write down, and saying
            -- so is the difference between "extract by hand" and "pass this argument".
            --
            -- ⚠ `no-local` MEANS NO LOCAL OF *THIS* FUNCTION, NOT A CLOSED TERM.
            -- `local_deps` reads the function's own locals set, so an UPVALUE is
            -- invisible to it — `report` in `report_cmd#ret` reads as no-local while
            -- being the enclosing function's parameter. The rendering says which claim
            -- this is rather than promising more than the accessor can see.
            -- ⚠ BOTH SIDES OR NEITHER. A helper's argument is written at BOTH call
            -- sites, so a divergence is movable only if each side's expression is.
            -- Reporting the safer side would average two claims, which is the shape of
            -- every "mostly sound" answer this tool refuses.
            local mva = move_purity(h.xn, store, pair.a.id, lang)
            local mvb = move_purity(h.yn, store, pair.b.id, lang)
            if mva and mvb then
                h.moves = (mva == 'pure' and mvb == 'pure') and 'pure'
                    or (mva ~= 'pure' and mva or mvb)
            else
                h.moves = mva or mvb
            end
            if h.why == 'kind' then
                local da, db = h.deps_a, h.deps_b
                if #da == 0 and #db == 0 then
                    -- CART-0975: `no-local` used to cover the upvalue case too. Ask
                    -- the enclosing scopes before saying nobody binds it.
                    local ua = bound_by_enclosing(h.xn, store, pair.a.id, encl_memo)
                    local ub = bound_by_enclosing(h.yn, store, pair.b.id, encl_memo)
                    h.scope = (ua or ub) and 'upvalue' or 'no-local'
                    h.upvalue = ua or ub
                else
                    local safe = true
                    -- `pair.a.params` is the CALL-SITE-SAFE set `fn_rows` already
                    -- computes: a parameter the body does not redefine. A body-local is
                    -- not in it, and that is exactly the distinction that decides
                    -- whether the call site can write the argument down.
                    local pa, pb = pair.a.params or {}, pair.b.params or {}
                    for _, x in ipairs(da) do if not pa[x] then safe = false end end
                    for _, x in ipairs(db) do if not pb[x] then safe = false end end
                    h.scope = safe and 'param' or 'body'
                end
            end
            if h.why == 'arity' then why_arity = why_arity + 1
            elseif h.why == 'absent' then why_absent = why_absent + 1
            elseif h.why == 'rowarity' then why_rowarity = why_rowarity + 1
            elseif h.why == 'norow' then why_norow = why_norow + 1
            elseif h.why == 'localglobal' then why_lg = why_lg + 1
            -- ⚠ ITS OWN BUCKET, NOT THE `else`. `why_kind` is the number
            -- tools/algebradrive.lua scores against the prototype's own count; letting
            -- a new cause fall into it would move a comparison.
            elseif h.why == 'rename' then why_rename = why_rename + 1
            else
                why_kind = why_kind + 1
                -- measured only, so far: the verdict below still reads `struct > 0`
                if shares_subterm(h.xn, h.yn) then kind_shared = kind_shared + 1 end
            end
        else
            -- ★★★ PURITY FOR THE HOLES THAT ARE ACTUALLY LIFTED (CART-0989). `moves`
            -- was computed for STRUCT holes only, and its own argument is about lifted
            -- values: "a helper's argument is written at BOTH call sites, so a
            -- divergence is movable only if each side's expression is." Measured on our
            -- own tree, 0 of 9 lifted holes carried it — the third time in one arc that
            -- a fact was computed for the divergences that are NOT lifted and absent
            -- from the ones that ARE (CART-0984 scope, CART-0985 statement context).
            --
            -- ★★ A LITERAL IS PURE BY CONSTRUCTION and needs no analysis: it cannot
            -- have an effect, cannot raise, and its evaluation ORDER is unobservable.
            -- 8 of those 9 holes are literals, so the cheap answer is the common one.
            if h.kind == 'literal' then
                h.moves = 'pure'
            else
                local mva = move_purity(h.xn, store, pair.a.id, lang)
                local mvb = move_purity(h.yn, store, pair.b.id, lang)
                if mva and mvb then
                    h.moves = (mva == 'pure' and mvb == 'pure') and 'pure'
                        or (mva ~= 'pure' and mva or mvb)
                else
                    h.moves = mva or mvb
                end
            end
        end
    end
    -- ★★★ Mer-S OVER THE STRUCT HOLES: one FUNCTION parameter per distinct stored pair,
    -- with every site it covers (see `debruijn`). The value holes above have had this
    -- since they were written — `params` groups by (kind, a, b) and collects sites —
    -- and the struct holes never did, so `key_range` in sql.lua against xlang.lua
    -- reported ONE accessor migration as eight separate parameters and then said a
    -- single helper was blocked. Merged, it is `Y(c) : c.line = callrec.line(c)`, one
    -- hole at eight sites, which is what the algebra's own generalize returns.
    -- ⚠ ADDITIVE: `structs` stays exactly as it was. tools/algebradrive.lua scores our
    -- struct holes against the prototype's, and regrouping the list it reads would move
    -- a number that is supposed to be a comparison.
    -- ⚠ A BARE struct hole (the nil/row-shape cases, no `xn`/`yn`) cannot be keyed and
    -- is never merged — it is the absence of a pair, not a pair.
    local fparams, fbykey = {}, {}
    for _, h in ipairs(structs) do
        if h.xn and h.yn then
            local ka, orda = debruijn(h.xn, locals_a)
            local kb, ordb = debruijn(h.yn, locals_b)
            local key = ka .. '\31' .. kb
            local f = fbykey[key]
            if not f then
                f = { why = h.why, xn = h.xn, yn = h.yn, deps_a = orda, deps_b = ordb,
                    sites = {}, ranges_a = {}, ranges_b = {} }
                fbykey[key] = f; fparams[#fparams + 1] = f
            end
            -- the ARGUMENTS at this site: with the de Bruijn key the locals may differ
            -- between sites, and that is the merge working, not a collision
            f.sites[#f.sites + 1] = { a = orda, b = ordb }
            -- ★★★ AND THE SPAN AT THIS SITE, WITHOUT WHICH THE MERGE IS UNSOUND TO
            -- APPLY (CART-0878). `xn`/`yn` above are the FIRST occurrence's nodes, kept
            -- for display; an extract that substituted only those would leave every
            -- later occurrence un-parameterized. That is the same defect the value
            -- holes' comment names three paragraphs down — "a single-site dedup would
            -- leave later occurrences un-parameterized — unsound" — and `key_range` is
            -- where it would bite: ONE parameter, EIGHT sites.
            -- ⚠ `sites` HERE MEANS THE DEPENDENCY LISTS, NOT THE RANGES. The value
            -- holes below spell `sites_a`/`sites_b` for ranges, so this file gives
            -- `sites` two meanings one screen apart; the ranges get an unambiguous name
            -- rather than a third reading of an overloaded one.
            -- ⚠ INDEX-ALIGNED WITH `sites` BY CONSTRUCTION — both are appended in this
            -- one loop, and a consumer reads `sites[k]` beside `ranges_a[k]`.
            f.ranges_a[#f.ranges_a + 1] = h.xn.at
            f.ranges_b[#f.ranges_b + 1] = h.yn.at
            h.fparam = f
        end
    end
    -- ★ AN OPERATOR DIVERGENCE IS NOT A VALUE (CART-0417). `+` against `-` is a value hole by the IR's leaf rule, but
    -- Lua / C / Java cannot pass an operator as an argument, so no parameter list recovers it. It had been planned as
    -- one: the hole carries its ENCLOSING node's span (for keying), so the helper took the whole `base + w * factor`
    -- as `hp1` and each caller passed it — with `base` a local of the helper's body, unbound at the call site. A
    -- certified, unhedged, wrong plan (before the span it crashed, which was the only guard). The ticket's REFUSE
    -- branch: an operator hole makes the pair structural. Lifting it into a passed operator function is the
    -- structural-hole arc's business, not this classifier's.
    local nop = 0
    for _, h in ipairs(holes) do if h.kind == 'operator' then nop = nop + 1 end end
    local structural = insdel > 0 or nstruct > 0 or nop > 0
    -- group value holes by (kind, a, b) — one PARAMETER per distinct varying leaf, but
    -- collect EVERY occurrence's range (sites_a/sites_b) so a leaf that appears more than
    -- once in the body is substituted at all its sites (the extract transaction needs this;
    -- a single-site dedup would leave later occurrences un-parameterized — unsound). at_a/
    -- at_b stay as the FIRST site, for display.
    local params, bykey = {}, {}
    -- a range identifies a site; appending the same one twice is a double edit.
    -- ⚠ THE SEEN-SET IS A SIDE TABLE KEYED BY THE LIST, not a field on it: `sites_a` is
    -- an ARRAY that consumers iterate, and hanging a named key off it would hand every
    -- `pairs()` over the sites a bookkeeping entry that is not a site.
    local seen_sites = {}
    local function add_site(list, r)
        local seen = seen_sites[list]
        if not seen then seen = {}; seen_sites[list] = seen end
        local key = ('%d:%d:%d:%d'):format(at.sl(r), at.sc(r), at.el(r), at.ec(r))
        if seen[key] then return end
        seen[key] = true
        list[#list + 1] = r
    end
    for _, h in ipairs(holes) do
        if h.kind ~= 'struct' then
            local key = h.kind .. '\31' .. tostring(h.a) .. '\31' .. tostring(h.b)
            local p = bykey[key]
            if not p then
                p = { kind = h.kind, a = h.a, b = h.b, at_a = h.at_a, at_b = h.at_b,
                    sites_a = {}, sites_b = {} }
                bykey[key] = p; params[#params + 1] = p
            end
            -- ⚠ A PARAMETER IS ON THE WRITE SIDE IF **ANY** OF ITS SITES IS, and the
            -- grouping is by (kind, a, b) — so one parameter can hold a read site and
            -- a write site at once (`self.X = X` is exactly that shape when the two
            -- tokens group together). Taking the FIRST site's side, the way `at_a`
            -- does, would report the pair as read-only whenever the read came first.
            if h.side == 'lhs' then p.side = 'lhs'; p.dest = p.dest or h.dest end
            if h.target then p.target = true end
            -- ★ A PARAMETER IS PRICED IF **ANY** OF ITS SITES IS, the same rule `side`
            -- uses: the grouping is by (kind, a, b), so one parameter can hold a priced
            -- site and a free one, and lifting it pays for the priced one regardless.
            if h.literal_dep then p.literal_dep = p.literal_dep or h.literal_dep end
            -- ★ A PARAMETER IS GUARDED IF **ANY** OF ITS SITES IS, and it has to be the
            -- ANY rule rather than ALL: lifting the parameter lifts every site, so one
            -- conditional occurrence is enough to change when that expression runs.
            -- ⚠ FOUND BY THE TAG NOT ARRIVING. The mint set `guarded` and the value
            -- hole read nil, because `a.holes` is not the raw hole list — it is this
            -- GROUPING, built field by field, and a field nobody adds here is invisible
            -- downstream however carefully it was computed. Same shape as CART-0964.
            if h.guarded then p.guarded = p.guarded or h.guarded end
            -- ★ A PARAMETER IS UNLIFTABLE IF **ANY** OF ITS SITES IS, the same ANY rule
            -- `side`/`literal_dep`/`guarded` use: lifting the parameter lifts every
            -- site, so one site whose base the call site cannot name is enough.
            if h.unnameable then p.unnameable = p.unnameable or h.unnameable end
            -- ⚠ ANY-IMPURE, NOT ANY-PURE. Lifting the parameter lifts EVERY site, so a
            -- parameter is only movable if all of its sites are — the mirror of the
            -- `guarded`/`side` ANY rule, and the same sentence `moves` already makes
            -- about the two SIDES ("both sides or neither").
            if h.moves and (p.moves == nil or (p.moves == 'pure' and h.moves ~= 'pure')) then
                p.moves = h.moves
            end
            -- ⚠⚠ DEDUPE BY RANGE (CART-0984). The list above is deliberately EVERY
            -- occurrence — "a single-site dedup would leave later occurrences
            -- un-parameterized — unsound" — but that is a dedup by VALUE. A leaf minted
            -- TWICE AT THE SAME POSITION (the field arm re-walks a base, so one
            -- divergence can be recorded more than once) put the identical range in
            -- twice, and the substituter applied it twice: the first replacement
            -- shrinks the line, the second lands on the SHIFTED text and eats whatever
            -- now sits at those columns.
            -- MEASURED on our own tree: folding odin.lua's `body_of <-> params_of`
            -- emitted `if g:named() and g:type() == hp1n return g end` — the `then`
            -- consumed by a second substitution at stale columns. The `parses` guard
            -- refused it, so nothing was written; without that guard it would have
            -- been a silent corruption at every repeated hole.
            -- ★ SAME RANGE, NOT SAME VALUE: two genuine occurrences of the same leaf
            -- still get one site each, which is the property the comment above defends.
            if h.at_a then add_site(p.sites_a, h.at_a) end
            if h.at_b then add_site(p.sites_b, h.at_b) end
        end
    end
    local kind = structural and 'structural' or (#params == 0 and 'exact' or 'value')
    -- ★ DRIFT: one copy HARDCODES what the other one READS. A struct hole says the two
    -- copies stopped having the same shape, and the report has always read that as "a
    -- restructure, left to the human". One shape of it is not a restructure at all:
    -- exactly one side is a LITERAL and the other reads a name / field / call. Then the
    -- copies may have been the same once and one of them was updated — the classic
    -- copy-paste-and-forget. WHAT THIS CLAIMS IS ONLY WHAT IT CHECKED: a literal facing
    -- a reference. It does NOT know the two were ever equal, so it reports a QUESTION.
    -- THREE CONDITIONS, and each one was bought by a false positive on real code:
    --  · the ROW must diverge in exactly one place. `info.isTitle = 1` against
    --    `info.text = CLOSE` (Altoholic) is not one assignment with two values, it is two
    --    different assignments — and the giveaway is that the row carries a FIELD hole as
    --    well. Two holes in a row means the rows are not the same statement.
    --  · exactly one side is a literal, and the other must READ something (name / field /
    --    index / call). Literal against literal is already a clean parameter.
    --  · the literal must not be `nil`. `return nil` against `return e` is one path
    --    yielding nothing, not a constant somebody forgot to update — nil is the absence
    --    of a value, so it is never the thing a name would have supplied.
    local REF = { name = true, field = true, index = true, call = true }
    local drift = {}
    for _, rh in ipairs(rows) do
        local h = #rh == 1 and rh[1] or nil
        if h and h.kind == 'struct' and h.a_k and h.b_k then
            local la, lb = h.a_k == 'lit', h.b_k == 'lit'
            local lty = la and h.a_ty or h.b_ty
            if la ~= lb and REF[la and h.b_k or h.a_k] and lty ~= 'nil' then
                drift[#drift + 1] = { lit = la and h.a or h.b, lit_side = la and 'a' or 'b',
                    other = la and h.b_k or h.a_k, at_a = h.at_a, at_b = h.at_b }
            end
        end
    end
    -- ★ `shape` REFINES `kind`, IT DOES NOT REPLACE IT. Every existing consumer reads
    -- `kind` and keeps reading the same three values; a new field cannot break one.
    -- Only meaningful when kind == 'structural'.
    --   'rows'    pure insert/delete, no shape divergence — the cheapest class: a hedge
    --             hole is the whole story, and nothing is wrapped.
    --   'wrapper' a row diverges in shape — one side encloses the other. The class the
    --             extract/hoist verbs want, and the one worth a human's attention.
    --   'mixed'   both, so neither reading is complete on its own.
    -- ⚠ A STRUCT HOLE IS NOT THE ONLY WRAPPER SIGNAL, and my first cut said it was.
    -- Measured against the prototype's independent classification: struct-only gave
    -- 12 wrappers where it found 20. The rest are in plain sight — their finding is
    -- that "cartograph's field and operator holes ARE context variables": a field
    -- hole is `X(base)` with `field:a(◦)` against `field:b(◦)`, an operator hole is
    -- `X(l, r)`. Both are a wrapper around a base this code keeps, not a leaf value.
    -- ★ AND THEIR RULE IS NOW CLEANER THAN WHEN THEY MEASURED IT: they had 26 of 30
    -- and attributed the 4 exceptions to the row-pairing artefact, which is the bug
    -- fixed in CART-0875 — so those four were never wrappers failing the rule, they
    -- were pairings that should not have existed.
    -- ⇒ AND THAT IS NOW MEASURED, NOT ASSERTED. Scoring this rule against their
    --   oracle with the tie-break REVERTED and then restored, same pinned corpus:
    --        pre-fix aligner   agree 25 / 31
    --        post-fix aligner  agree 29 / 31
    --   The four that moved are #54 #55 #57 #58 — one family, all ctx=0 — which are
    --   EXACTLY the "other four" their write-up names. Their tree alignment had
    --   already seen through cartograph's bad row pairing, so THE ORACLE AGREED WITH
    --   THE FIX BEFORE THE FIX EXISTED: two independent routes to the same pairing.
    --
    -- ★★★ SCORED PAIR-BY-PAIR AGAINST THEIR CLASSIFICATION, on a WORKTREE PINNED to
    -- the commit they measured (so the corpus is identical, not merely similar —
    -- 59 pairs both sides, 31 structural both sides, ZERO disagreements about which
    -- pairs those are). Their per-pair context-variable count is the oracle:
    --      struct > 0 OR field/op   agree 29   disagree 2   <- this rule
    --      field/op alone           agree 21   disagree 10
    --      struct alone             agree 23   disagree 8
    -- NEITHER SIGNAL SUFFICES; the disjunction is not a hedge, it is the measured
    -- best of the three. (I shipped it before scoring the alternatives — the scoring
    -- is what makes it a choice rather than a guess.)
    --
    -- ⚠ THE TWO IT STILL GETS WRONG ARE BOTH OVER-REPORTS, AND BOTH HAND-READ:
    --   #34 `tp = tp or require 'cartograph.transport'` vs `tp = tp or transport`
    --       — a CALL against a NAME sharing no subterm. A whole-term replacement,
    --         so a plain node hole; nothing encloses anything.
    --   #47 `rec(node)` vs `rec(node, true)`
    --       — an ARITY difference in the argument list, which is a hedge INSIDE the
    --         list, not a wrapper around it.
    -- So `struct` conflates three things and only the third is a wrapper: differing
    -- list arity (hedge), a kind change with no shared subterm (plain hole), and one
    -- side ENCLOSING the other (context variable).
    -- ⇒ AND NO COUNTING RULE SEPARATES THEM: #33 has struct=1, insdel=0 and no
    --   field/op exactly like those two, and IS a wrapper. The discriminator is
    --   whether one side CONTAINS what the other has bare, which is the context
    --   variable itself — rung 3+, not a threshold that can be tuned here. 29/31 is
    --   the ceiling for a signal-counting rule and this sits on it.
    --
    -- ★★★ CONFIRMED ON A SECOND CORPUS the prototype never touched (wow addons,
    -- 2.27M lines, functions far larger than cartograph's own), by driving
    -- `A.vertical` over a strided sample so the ranked list was not read off its
    -- expensive end (tools/algebradrive.lua --rigid --stride):
    --        lua   structural  31   agree  29   93.5%
    --        wow   structural 288   agree 269   93.4%
    --        both  structural 319   agree 298   93.4%
    -- The accuracy is the same to a tenth of a point on two corpora three orders of
    -- magnitude apart in size, which is a stronger statement than either alone.
    --
    -- ★★★ AND EVERY ONE OF THE 21 ERRORS IS IN THE SAME DIRECTION: this rule said
    -- wrapper/mixed where the algebra found ctx = 0. ZERO UNDER-REPORTS — across 319
    -- structural pairs it never once MISSED a wrapper.
    -- ⇒ SO `shape` IS AN UPPER BOUND, NOT AN ESTIMATE, and that is how a consumer
    --   must read it: `wrapper`/`mixed` is a SUPERSET of the true wrappers, `rows`
    --   is trustworthy negatively. Same discipline as `tier.licenses` — an upper
    --   bound a consumer may only weaken. A caller that needs certainty a wrapper
    --   EXISTS has to run the context variable; a caller that needs to know one
    --   does NOT exist can trust `rows` today.
    --
    -- ★★★ AND THE TWO SIGNALS ARE NOT EQUALLY GOOD — ALL 21 ERRORS ARE THE STRUCT
    -- ONE. Broken down by which half of `struct > 0 OR field/op` fired:
    --        lua  2 of 2  STRUCT hole only
    --        wow 19 of 19 STRUCT hole only
    --   ⇒ THE FIELD/OP SIGNAL HAS PRODUCED ZERO FALSE POSITIVES IN 319 STRUCTURAL
    --     PAIRS. It is exact and incomplete (field/op alone scored 21 of 31 on lua,
    --     i.e. 10 wrappers it cannot see). `struct` is the RECALL half and carries
    --     100% of the error. Precision and recall live in different signals here.
    --
    -- ⚠ AND THE OVER-REPORTS HAVE A POPULATION, not just a mechanism. On wow they
    -- are overwhelmingly VENDORED LIBRARY COPIES AT DIFFERENT VERSIONS — the same
    -- AceDB-3.0 / AceGUI-3.0 file carried into many addons. Hand-read witness:
    --     LootPlan  DBObjectLib:ResetProfile(noChildren)
    --     MySales   DBObjectLib:ResetProfile(noChildren, noCallbacks)
    -- One library version added a parameter. Version drift adds parameters and
    -- statements, which is ARITY AND INSERTION — hedge territory — and never
    -- enclosure. So the struct signal over-fires exactly where a corpus vendors its
    -- dependencies, which is most Lua addon corpora.
    --
    -- ⇒ THE AVAILABLE IMPROVEMENT, not taken here: `wrapper` could be split by
    --   which signal fired — field/op is a CONFIRMED wrapper, struct alone is a
    --   POSSIBLE one. Rendering an exact signal and a heuristic one identically is
    --   the same fault this shape field was introduced to fix, one level down.
    -- ★★ THE TWO SIGNALS ARE KEPT APART BECAUSE THEY ARE NOT THE SAME CLAIM.
    -- A SELECTOR hole (field/operator) IS the wrapper: `X(base)` with `field:a(◦)`
    -- against `field:b(◦)`, the base kept on both sides. A STRUCT hole only says
    -- the two rows differ in SHAPE, which is necessary but not sufficient — the
    -- same evidence is produced by a differing list arity and by a kind change
    -- with no shared subterm, neither of which encloses anything.
    -- Merging them into one verdict renders an exact signal and a heuristic
    -- identically, which is the fault `shape` itself was introduced to fix.
    local selector = false
    for _, h in ipairs(params) do
        if h.kind == 'field' or h.kind == 'operator' then selector = true end
    end
    local wrapping = nstruct > 0 or selector
    local shape, evidence
    if kind == 'structural' then
        if not wrapping then shape = 'rows'
        elseif insdel == 0 then shape = 'wrapper'
        else shape = 'mixed' end
        -- ⚠ `evidence` IS THE FIELD A CONSUMER SHOULD GATE ON, not `shape`.
        -- MEASURED over 319 structural pairs on two corpora, against the algebra's
        -- own context variable (tools/algebradrive.lua --rigid):
        --   'selector'  a field/operator hole fired — ZERO false positives. When
        --               both signals fire this still reads `selector`, and that is
        --               measured too: no disagreement ever involved field/op.
        --   'shape'     a struct hole and nothing else — carries ALL 21 over-reports
        --               (lua 2 of 2, wow 19 of 19). On a corpus that VENDORS its
        --               dependencies this fires often and means little: two copies
        --               of one library at different versions differ by an added
        --               parameter or statement, which is arity and insertion.
        --
        -- ★★★ SCORED, and this is why the split is worth a field:
        --        rows       196 / 196   100%
        --        selector    30 /  30   100%     (0 errors — a modest sample, stated)
        --        shape       72 /  93    77.4%   (every measured error lives here)
        --        ---------------------------------------------------------------
        --        merged     298 / 319    93.4%   <- what ONE verdict reported
        -- THE MERGED FIGURE IS A BLEND OF A PERFECT SIGNAL AND A 77% ONE, and it
        -- misleads in BOTH directions: a consumer acting on "93%" is too cautious
        -- about `selector` and far too trusting of `shape`. An average over two
        -- populations with different reliability is not a property of either.
        -- ★★★ THREE RUNGS, NOT TWO, AND THE VERDICT IS NOT NARROWED.
        -- Containment on the `kind` bucket was built and scored against the algebra
        -- (tools/algebradrive.lua): as a NARROWING it takes 93.4% -> 96.9% and
        -- fixes 13 of the 21 over-reports — but it costs 2 UNDER-reports where
        -- there were none, and an under-report means a `rows` verdict HIDING a
        -- wrapper. That trades a sound bound for an accuracy gain, which is the one
        -- trade this codebase consistently refuses (`tier.licenses`, "a profile can
        -- only subtract, a false guarantee is unsound").
        -- ⇒ SO THE SIGNAL IS REPORTED, NOT ACTED ON: nothing is demoted to `rows`,
        --   the upper bound survives, and the reader gets the precision as a RUNG.
        if shape ~= 'rows' then
            if selector then evidence = 'selector'          -- 30/30 measured
            elseif why_kind > 0 and kind_shared == 0 then
                evidence = 'shape-unshared'                 -- the weakest: the two
                -- sides of every `kind` hole share NO subterm, so nothing is kept
                -- across the divergence and enclosure is unlikely. 13 of the 21
                -- measured over-reports are here.
                -- SCORED against the algebra's context variable:
                --      evidence          lua          wow           both
                --      selector        10/10  100%   20/20  100%   30/30  100%
                --      shape            5/6    83%   61/68   90%   66/74   89%
                --      shape-unshared   5/6    83%    1/13    8%    6/19   32%
                -- ⚠⚠ AND THE BOTTOM RUNG DISAGREES WITH ITSELF ACROSS CORPORA —
                -- 83% right on lua, 92% WRONG on wow. n=6 on lua is small enough
                -- that this may be noise, but it is NOT yet a stable property and
                -- must not be quoted as "32% reliable" as though that were one
                -- number. What IS stable: the rung is where the over-reports
                -- concentrate, and `selector` is exact on both.
                --
                -- ★★★ AND THE CHEAP TEST LEAVES NOTHING ON THE TABLE, which is why
                -- this rung uses it. The algebra's OWN instrument was run on the two
                -- diverging nodes -- `vertical` at NODE scale rather than function
                -- scale -- and scored beside this subterm test:
                --      node-scale vertical vs the function-scale oracle  85/90  94.4%
                --      as a narrowing, on wow:  both  280 agree / 7 over / 1 under
                -- IDENTICAL AT SCALE. On 288 pairs a canonical-key subterm test is
                -- indistinguishable from running the alignment algebra locally; the
                -- single lua pair that separated them was noise.
                --
                -- ★★ THE FINDING WORTH CARRYING: the node-scale answer reproduces the
                -- function-scale one 94% of the time. DECIDING whether a wrapper
                -- exists is affordable; only DESCRIBING it needs the function-wide
                -- alignment (0.2-12 s/pair, half of wow outside the guard).
                --
                -- ⇒ NEITHER CANDIDATE SHIPS AS A NARROWING: both still cost an
                --   under-report, so the residual is not a missing instrument. It is a
                --   boundary where node-scale evidence and function-scale alignment
                --   legitimately disagree -- which is what an evidence rung is for and
                --   a verdict change is not.
            else evidence = 'shape' end
        end
    end
    -- ★★★ THE BEHAVIOURAL RADIUS OF THIS FOLD, DECIDED BY ITS HOLES (CART-0989).
    --
    -- USER: "I think we can narrow down the what inside the blast radius." The radius is
    -- NOT the caller closure — measured on our own tree, the transitive callers of a
    -- 2-symbol fold reach 725 symbols, 17% of the tree, which is unaffordable as a
    -- certification set and wrong as a claim. An extraction's text is IDENTICAL except
    -- at its holes, so the holes are the only place a behavioural delta can enter:
    -- a value that was evaluated conditionally becomes an eager argument, or an impure
    -- value's evaluation order moves.
    --
    -- ⇒ EVERY HOLE PURE  =>  the fold cannot change behaviour, and the radius is EMPTY.
    --
    -- ★★ GUARDED ∧ PURE IS SAFE, and that is the narrowing `guarded` alone cannot make.
    -- Lifting a guarded hole makes it eager, which matters only if the value can have an
    -- EFFECT or RAISE. A pure one does neither, so eagerness is unobservable.
    -- ⚠ WHAT THIS DOES NOT CLAIM: purity here is about EFFECTS. It says nothing about
    -- non-termination or cost, so an eagerly-evaluated pure-but-divergent expression is
    -- outside what this verdict covers. Named rather than quietly folded in.
    local impure, guarded_impure
    for _, p in ipairs(params) do
        if p.moves and p.moves ~= 'pure' then
            impure = impure or { a = p.a, why = p.moves }
            if p.guarded then guarded_impure = true end
        elseif p.moves == nil then
            impure = impure or { a = p.a, why = 'purity was not established' }
        end
    end
    local behaviour
    if #params == 0 then
        behaviour = { neutral = true, why = 'no holes: the copies are identical' }
    elseif not impure then
        local all_lit = true
        for _, p in ipairs(params) do if p.kind ~= 'literal' then all_lit = false end end
        behaviour = { neutral = true, radius = 'empty',
            why = all_lit and 'every hole is a literal — pure by construction'
                or 'every hole is pure, so lifting it cannot change what runs' }
    else
        behaviour = { neutral = false, radius = 'members',
            why = ('hole `%s` is not movable: %s%s'):format(tostring(impure.a),
                tostring(impure.why),
                guarded_impure and ' — and it is GUARDED, so lifting it also makes it eager' or '') }
    end
    return { kind = kind, holes = params, insdel = insdel, drift = drift,
        behaviour = behaviour,
        struct = nstruct, shape = shape, evidence = evidence, fparams = fparams,
        struct_why = { arity = why_arity, kind = why_kind, localglobal = why_lg,
            -- CART-0974: sideless — a divergence with no term on one or both sides.
            -- Never a function parameter (there is nothing to abstract over), and
            -- never pooled into `kind`.
            absent = why_absent, rowarity = why_rowarity, norow = why_norow,
            rename = why_rename,
            kind_shared = kind_shared },
        -- ★ THE STRUCT HOLES THEMSELVES, which this function has always computed and
        -- always dropped (`params` excludes them). Exposed so a consumer can ask the
        -- question the counts cannot answer — what do the two diverging sides
        -- actually have in common. FOURTH computed-and-discarded fact in this arc.
        -- ⚠ `xn`/`yn` are LIVE REFERENCES into the expression tree, not copies, and
        -- carry the same contract as the holes list: read, never mutate through them.
        structs = structs }
end

--- does any hole of this analysis stand where the assignment TARGET is? One place,
--- because two readers want it and a second copy of the loop is the two-lists defect.
local function target_hole(a)
    for _, h in ipairs((a and a.holes) or {}) do if h.target then return h end end
    return nil
end

--- Human-readable report for M.near pairs. `store` is used to show the differing
--- (hole) source lines — the parameters the two copies would factor into.
function M.near_report(pairs_, store)
    if #pairs_ == 0 then return { 'near-clones: none' } end
    -- HONESTY: still a mild LOWER BOUND. Alignment now uses RELATIVE-local naming (locals
    -- abstracted + a bijection-consistency guard), so an inserted local no longer drifts a
    -- pair out of alignment — the main under-report is fixed. Residuals: a for-loop binder
    -- isn't a df-def (stays a literal name), and a pair differing ONLY by local reordering
    -- is left to the exact tier. Never a false match (the consistency guard).
    local L = { ('near-clones — at least %d pair(s)'):format(#pairs_),
        '(row sequences differing by ≤ max_dist edits; relative-local aligned, bijection-consistent)',
        '(matched rows = shared template, differing rows = holes/params; mild lower bound — see loop-binder residual)',
        '(#lo-hi is a rank BAND: the order ranks on (shared, dist) only, so every pair',
        ' sharing those two numbers is genuinely unranked against the others. A range is',
        ' the honest position — a point rank would be an ordering we never computed.)', '' }
    -- the contiguous run of equal (shared, dist) each pair sits in — see the note above
    local band_lo, band_hi = {}, {}
    do
        local i = 1
        while i <= #pairs_ do
            local j = i
            while j < #pairs_ and pairs_[j + 1].shared == pairs_[i].shared
                and pairs_[j + 1].dist == pairs_[i].dist do j = j + 1 end
            for k = i, j do band_lo[k], band_hi[k] = i, j end
            i = j + 1
        end
    end
    local srccache = {}
    local function srcline(f, ln)
        local lines = srccache[f.file]
        if lines == nil then
            local n = store and store.node and store.node(f.id)
            lines = (n and store.content and store.content(n)) or false
            srccache[f.file] = lines
        end
        if not lines then return '' end
        -- store.content is the whole file 1-based; trim to a short preview
        local s = lines[ln]
        return s and (s:gsub('^%s+', ''):sub(1, 68)) or ''
    end
    local TAG = { value = 'value-parameterizable', exact = 'EXACT (mergeable directly)',
        structural = 'structural (needs a human)' }
    -- ★★★ SAY WHICH KIND OF STRUCTURAL, because the one label covered two answers with
    -- different owners and different costs (CART-0881 rung 2). "needs a human" was never
    -- true of all of them: every structural pair HAS a template, and what differs is what
    -- the template needs — a hedge hole, or a context variable.
    -- ★ THE VERDICT NAMES ITS EVIDENCE, because the two are not equally good and a
    -- reader deciding where to spend attention needs to know which one they have.
    -- `selector` has zero measured false positives; `shape` carries every one.
    local SHAPE = {
        rows = 'structural: ROWS ONLY (inserted/deleted statements — a repetition hole)',
        ['wrapper/selector'] = 'structural: A WRAPPER (one side encloses the other — a context hole)',
        ['wrapper/shape'] = 'structural: MAYBE A WRAPPER (shape divergence only — may be an arity difference)',
        ['wrapper/shape-unshared'] = 'structural: PROBABLY NOT A WRAPPER (the diverging sides share nothing)',
        ['mixed/shape-unshared'] = 'structural: ROWS, and probably not a wrapper (the diverging sides share nothing)',
        ['mixed/selector'] = 'structural: WRAPPER + ROWS (one side encloses the other, and rows differ)',
        ['mixed/shape'] = 'structural: ROWS, and MAYBE a wrapper (shape divergence only)',
    }
    for i, p in ipairs(pairs_) do
        local a = M.analyze_pair(p)
        local pos = band_lo[i] == band_hi[i] and ('#%d'):format(band_lo[i])
            or ('#%d-%d'):format(band_lo[i], band_hi[i])
        L[#L + 1] = ('■ %s of %d · %d edit(s), %d shared statement(s) — %s:')
            :format(pos, #pairs_, p.dist, p.shared,
                (a.shape and (SHAPE[a.shape .. '/' .. tostring(a.evidence)] or SHAPE[a.shape]))
                -- ★★★ `value-parameterizable` IS A CLAIM AND IT CAN BE FALSE. A hole that
                -- IS an assignment target cannot become a parameter -- substituting it
                -- deletes the write (CART-0941) -- so the verb refuses and this line
                -- must not promise otherwise. It read `TAG[a.kind]` alone, which is
                -- exactly the surface a new data field does not reach on its own.
                or (target_hole(a) and 'value-shaped, but the divergence is an'
                    .. ' assignment TARGET — not parameterizable')
                or TAG[a.kind])
        L[#L + 1] = ('    %s  %s:%d'):format(p.a.name, p.a.file, p.a.lines[1] or 0)
        L[#L + 1] = ('    %s  %s:%d'):format(p.b.name, p.b.file, p.b.lines[1] or 0)
        -- ★ the divergence that may not be a parameter at all — see M.analyze_pair's
        -- drift note. Phrased as a QUESTION, because nothing here established that the
        -- two copies were ever equal; what it checked is a literal facing a read.
        for _, d in ipairs(a.drift or {}) do
            L[#L + 1] = ('      ★ one side HARDCODES %s where the other reads a %s, in an'
                .. ' otherwise identical statement —'):format(tostring(d.lit), d.other)
            L[#L + 1] = '        either that is the parameter, or the hardcoded copy is stale'
        end
        -- the refined holes (the helper's parameters), anti-unified to the leaf
        for _, h in ipairs(a.holes) do
            L[#L + 1] = ('      param (%s): %s  ⇄  %s%s'):format(h.kind,
                tostring(h.a), tostring(h.b),
                h.literal_dep and ('   ★ PRICED: this is ' .. h.literal_dep
                    .. ' — as a VALUE it costs the resolution') or '')
        end
        -- the raw differing rows (source), for the ins/del and structural cases
        for _, o in ipairs(p.ops) do
            if o.op == 'sub' and a.kind == 'structural' then
                L[#L + 1] = ('      differs: %s:%d  «%s»'):format(p.a.file, p.a.lines[o.i], srcline(p.a, p.a.lines[o.i]))
                L[#L + 1] = ('               %s:%d  «%s»'):format(p.b.file, p.b.lines[o.j], srcline(p.b, p.b.lines[o.j]))
            elseif o.op == 'del' then
                L[#L + 1] = ('      only in %s: %d  «%s»'):format(p.a.name, p.a.lines[o.i], srcline(p.a, p.a.lines[o.i]))
            elseif o.op == 'ins' then
                L[#L + 1] = ('      only in %s: %d  «%s»'):format(p.b.name, p.b.lines[o.j], srcline(p.b, p.b.lines[o.j]))
            end
        end
    end
    return L
end

--- ★★★ THE ONE VERDICT EVERY SURFACE MUST READ (CART-0964). `extract_proposal`
--- computed this inline and `agent.lua` reconstructed it from `a.kind` alone, so the
--- prose told a human "NOT blocked: 2 function parameter(s) cover all 2 shape
--- divergence(s)" while the agent verb told a machine "no parameter list recovers the
--- difference" — about the same pair, in the same second. Two renderings of one
--- analysis may differ in WORDING; they may not differ in WHAT THEY CLAIM. The fix is
--- not to copy the predicate, it is to have one.
---
--- ⚠ THE FILTER AND THE COUNT ARE DELIBERATELY ASYMMETRIC, and this is the shipped
--- behaviour rather than a tidy-up: `fn_params` keeps only the merged parameters that
--- READ A LOCAL (a dependency-less struct pair is not a helper argument you can write
--- down), while `covered` sums the sites of EVERY merged parameter. So a pair whose
--- divergences all merge into dependency-less parameters reports `uncrossed`, not
--- `covered`. Changing either half moves a verdict; do it on purpose if at all.
---
--- Returns { state, fn_params, covered, struct, insdel } where state is one of
---   'exact'      the near-distance was alpha-renaming; :CartographMerge applies
---   'value'      a clean value parameterization
---   'insdel'     rows on one side only — no single helper covers that
---   'covered'    structural, and N function parameters cover every divergence
---   'uncrossed'  structural, and a shape divergence nothing derived crosses
function M.extract_verdict(a)
    if a.kind == 'exact' then return { state = 'exact' } end
    if a.kind ~= 'structural' then
        return { state = 'value', fn_params = {}, covered = 0,
            struct = a.struct or 0, insdel = a.insdel or 0 }
    end
    local fn_params, covered = {}, 0
    for _, f in ipairs(a.fparams or {}) do
        local d = (#(f.deps_a or {}) >= #(f.deps_b or {})) and f.deps_a or f.deps_b
        if d and #d > 0 then fn_params[#fn_params + 1] = { f = f, deps = d } end
        covered = covered + #(f.sites or {})
    end
    local state = 'uncrossed'
    if (a.insdel or 0) > 0 then state = 'insdel'
    elseif #fn_params > 0 and covered == (a.struct or 0) then state = 'covered' end
    return { state = state, fn_params = fn_params, covered = covered,
        struct = a.struct or 0, insdel = a.insdel or 0 }
end

--- The TRANSPORTABLE projection of one `analyze_pair` result — what a consumer that
--- is not this module may read. Plain values only: no IR nodes, no source spans.
---
--- ★★★ IT EXISTS BECAUSE THE REBUILD WAS THE DEFECT (CART-0964). `agent.lua` copied a
--- hole field by field and said so in a warning above the loop — "every field the
--- analysis gains is invisible here until it is named — the surface a DATA FIELD has
--- and nothing enumerates". Three fields were then gained and none was named:
--- `literal_dep` (the fact price), `fparams` (Mer-S), and the struct `why` taxonomy.
--- A projection that lives HERE goes stale in one place, next to the analysis that
--- moved, instead of silently in each consumer.
---
--- ⚠ `xn`/`yn` MUST NOT CROSS. They are expression-IR nodes with parent links and
--- spans; an agent receiving them would be reading our internals as though they were
--- an interface. A struct hole exports the two sides' KINDS, their NAMES where a side
--- is a name, and the dependency lists — which is what a reader needs to know what the
--- helper would take.
function M.export_pair(a)
    local holes = {}
    for _, h in ipairs(a.holes or {}) do
        holes[#holes + 1] = { kind = h.kind, a = h.a, b = h.b,
            side = h.side, dest = h.dest, target = h.target,
            -- CART-0876: this parameter is evaluated only sometimes, so lifting it
            -- to a call site would run it always.
            guarded = h.guarded,
            -- CART-0989: 'pure' when the hole may be lifted to a call site without
            -- changing what runs. A literal is pure by construction.
            moves = h.moves,
            literal_dep = h.literal_dep }
    end
    local function sidename(n)
        if type(n) ~= 'table' then return nil end
        return n.k == 'name' and n.n or nil
    end
    local structs = {}
    for _, h in ipairs(a.structs or {}) do
        structs[#structs + 1] = { why = h.why, a = sidename(h.xn), b = sidename(h.yn),
            a_kind = h.xn and h.xn.k or nil, b_kind = h.yn and h.yn.k or nil,
            -- CART-0876: 'pure' when BOTH sides may be moved to a call site, else the
            -- reason the analysis could not establish it.
            moves = h.moves,
            -- CART-0975: the enclosing binder's name, when `scope == 'upvalue'`
            upvalue = h.upvalue,
            -- CART-0876: what the call site could pass, and whether it may.
            -- Projected HERE rather than rebuilt by each consumer — the agent
            -- surface gained `why` for free when CART-0974 added it, and gains
            -- these the same way (CART-0964's rule).
            scope = h.scope, guarded = h.guarded,
            deps_a = h.deps_a, deps_b = h.deps_b }
    end
    local fparams = {}
    for _, f in ipairs(a.fparams or {}) do
        fparams[#fparams + 1] = { why = f.why, deps_a = f.deps_a, deps_b = f.deps_b,
            sites = #(f.sites or {}) }
    end
    return { holes = holes, structs = structs, fparams = fparams,
        behaviour = a.behaviour,
        verdict = M.extract_verdict(a) }
end

--- An extraction PROPOSAL for a value-parameterizable near-clone pair: the reviewable
--- scaffold for the helper the two copies factor into. Returns report lines, or a single
--- line explaining why the pair isn't a clean value-parameterization. This is the
--- identify→PROPOSE close — a suggestion, not an auto-write: synthesizing the helper's
--- source and threading the parameters through both call sites (with visibility/scope
--- correctness) is a verified transaction of its own, deliberately NOT done here. [[cartograph-record-fold-arc]]
function M.extract_proposal(pair, store)
    local a = M.analyze_pair(pair, store)
    if a.kind == 'exact' then
        return { ('%s are an EXACT clone after anti-unification (the near-distance was'
            .. ' alpha-renaming) — :CartographMerge applies directly.'):format(p_name(pair)) }
    elseif a.kind == 'structural' then
        -- ★★★ "EXTRACT BY HAND" THREW AWAY A SIGNATURE IT COULD HAVE DERIVED
        -- (CART-0876). A structural pair is not one thing: its struct holes carry the
        -- two diverging subterms, and the LOCALS each subterm reads ARE the helper's
        -- argument list. Measured on cartograph's own tree, 14 of the 31 structural
        -- pairs carry such a hole — the prototype's binder pass, run on these same
        -- pairs, put the figure at fifteen once its row-misalignment artefact (the
        -- bug fixed in CART-0875) was discounted.
        -- ⚠ THIS STILL DOES NOT CLAIM EXTRACTABILITY. Rows present on one side only
        -- mean the bodies genuinely differ in statements, and no single helper covers
        -- that. What changes is that the reader is told WHAT THE HELPER WOULD TAKE and
        -- WHAT STILL BLOCKS IT, instead of one sentence that ends the conversation.
        local L = { ('%s differ structurally (%d inserted/deleted statement(s), %d shape'
            .. ' divergence(s)) — not a clean value-parameterization.')
            :format(p_name(pair), a.insdel, a.struct or 0) }
        -- ★ ONE ENTRY PER STORED PAIR, NOT PER SITE (Mer-S). `a.fparams` is the merged
        -- list; `a.structs` is still every occurrence, for the consumers that count them.
        local verdict = M.extract_verdict(a)
        local fn_params = verdict.fn_params
        if #a.holes > 0 or #fn_params > 0 then
            L[#L + 1] = '  the helper this WOULD take, derived:'
            for i, h in ipairs(a.holes) do
                L[#L + 1] = ('    p%d  a VALUE (%s):  %s  /  %s')
                    :format(i, h.kind, tostring(h.a), tostring(h.b))
            end
            for i, fp in ipairs(fn_params) do
                -- a hole reading locals is a FUNCTION of them, not a value
                local n = #(fp.f.sites or {})
                L[#L + 1] = ('    f%d  a FUNCTION of (%s)   [%s divergence]%s')
                    :format(i, table.concat(fp.deps, ', '), tostring(fp.f.why or 'kind'),
                        n > 1 and (', at %d sites'):format(n) or '')
            end
        end
        -- ★★★ WHAT THE CALL SITE COULD PASS, AND WHETHER IT MAY (CART-0876). The
        -- prototype read every one of these as a parameter; measured, 85% are not.
        -- A body-local cannot be written at the call site, so those really are
        -- function parameters and the line above is right. The rest are values —
        -- and a value still cannot be lifted out of a short-circuit.
        local said = {}
        for _, h in ipairs(a.structs or {}) do
            -- ⚠ THE DEDUPE KEY CARRIES EVERY AXIS IT REPORTS ON, or one classification
            -- silently hides another: two holes with the same scope and different
            -- movability are two different sentences.
            -- ⚠ THREE ORTHOGONAL AXES, PRINTED INDEPENDENTLY RATHER THAN AS AN
            -- if-CHAIN. `scope` says whether the call site could NAME the argument,
            -- `guarded` whether it is always evaluated, `moves` whether moving it is
            -- effect-safe. A chain reports whichever the author ordered first and
            -- HIDES the rest — the param line vanished behind an unresolved callee the
            -- moment `moves` landed, which is how a test caught this.
            local dk = tostring(h.scope) .. '\31' .. tostring(h.guarded)
                .. '\31' .. tostring(h.moves)
            if h.why == 'kind' and h.scope and not said[dk] then
                said[dk] = true
                if h.scope == 'param' then
                    L[#L + 1] = '    ↳ a `param` divergence: every local it reads is'
                        .. " a parameter of its own function, so the CALL SITE can"
                        .. ' write the argument — a value, not a function.'
                elseif h.scope == 'upvalue' then
                    L[#L + 1] = ('    ↳ an `upvalue` divergence: it reads `%s`, bound by'
                        .. ' an ENCLOSING definition — in scope where the call would be'
                        .. ' written, so the call site can still pass it.')
                        :format(tostring(h.upvalue))
                elseif h.scope == 'no-local' then
                    L[#L + 1] = '    ↳ a `no-local` divergence: it reads no local of'
                        .. ' its own function, so both sides are writable at the call'
                        .. ' site. ⚠ an UPVALUE is invisible here — this says nothing'
                        .. ' about the enclosing scope.'
                end
                if h.guarded then
                    L[#L + 1] = ('    ⚠ …but it sits under %s — evaluated only'
                        .. ' sometimes, so as an argument it would run always.'
                        .. ' (SHORT-CIRCUITS ONLY — a divergence inside a guarded BLOCK'
                        .. ' is not detected here; that needs the CFG.)'):format(h.guarded)
                end
                if h.moves and h.moves ~= 'pure' then
                    L[#L + 1] = ('    ⚠ …and it is not provably movable: %s. Moving an'
                        .. ' expression changes WHEN and HOW OFTEN it runs, and only a'
                        .. ' pure one is indifferent to both.'):format(h.moves)
                end
            end
        end
        -- ★★★ Mer-S CHANGED WHAT THIS SENTENCE IS ALLOWED TO SAY. It used to read "a
        -- shape divergence the value-parameterization cannot cross" whenever any struct
        -- hole survived — true, and beside the point: a VALUE parameterization cannot
        -- cross it and a FUNCTION parameter is not a value parameterization. With the
        -- pairs merged, the eight `c.line` / `callrec.line(c)` sites of key_range are
        -- ONE parameter covering every divergence, and nothing blocks the helper.
        if verdict.state == 'insdel' then
            L[#L + 1] = ('  what blocks a single helper: %d row(s) on one side only')
                :format(a.insdel)
        elseif verdict.state == 'covered' then
            L[#L + 1] = ('  NOT blocked: %d function parameter(s) cover all %d shape'
                .. ' divergence(s).'):format(#fn_params, a.struct or 0)
            L[#L + 1] = '    The value parameterization cannot cross them; a FUNCTION parameter is not one.'
        else
            -- ★★★ NAME THE DIVERGENCE THAT BLOCKS, AND SAY HOW MANY DO NOT
            -- (CART-0974). The old sentence fired whenever `covered ~= struct` and
            -- said only that something did — so a pair with four of five divergences
            -- covered by two function parameters read exactly like a pair with none,
            -- and the SIDELESS holes doing the blocking could not even be printed:
            -- they carried no cause and no span. The reader's actual question is "is
            -- this one sub-term away or not", and only a COUNT plus a POSITION
            -- answers it.
            local blocked, lines_of = {}, {}
            for _, h in ipairs(a.structs or {}) do
                if h.why == 'absent' or h.why == 'rowarity' or h.why == 'norow' then
                    blocked[h.why] = (blocked[h.why] or 0) + 1
                    local w = h.at_a or h.at_b
                    if w then
                        local side = h.at_a and pair.a or pair.b
                        lines_of[#lines_of + 1] = ('%s:%d'):format(side.file, at.sl(w) + 1)
                    end
                end
            end
            local n_blocked = 0
            for _, n in pairs(blocked) do n_blocked = n_blocked + n end
            if n_blocked > 0 then
                local parts = {}
                for _, w in ipairs { 'rowarity', 'absent', 'norow' } do
                    if blocked[w] then
                        parts[#parts + 1] = ('%d %s'):format(blocked[w],
                            w == 'rowarity' and 'assignment-width disagreement(s)'
                            or w == 'absent' and 'sub-term(s) present on one side only'
                            or 'unpaired row(s)')
                    end
                end
                L[#L + 1] = ('  what blocks a single helper: %s — nothing can be'
                    .. ' abstracted over a term that is not there%s'):format(
                    table.concat(parts, ' and '),
                    #lines_of > 0 and ('  [' .. table.concat(lines_of, ' ') .. ']') or '')
                if #fn_params > 0 then
                    L[#L + 1] = ('    the other %d divergence(s) ARE covered, by %d'
                        .. ' function parameter(s) — this is %d sub-term(s) away.')
                        :format(verdict.covered, #fn_params, n_blocked)
                end
            else
                L[#L + 1] = '  what blocks a single helper: a shape divergence the'
                    .. ' value-parameterization cannot cross'
            end
        end
        return L
    end
    local L = {
        ('helper extraction proposal — %s'):format(p_name(pair)),
        ('  value-parameterizable: %d shared statement(s), %d parameter(s)')
            :format(pair.shared, #a.holes),
        ('  copies: %s:%d  and  %s:%d'):format(pair.a.file, pair.a.lines[1] or 0,
            pair.b.file, pair.b.lines[1] or 0),
        '  parameters (the varying leaves — one per hole):',
    }
    local priced = 0
    for _, h in ipairs(a.holes) do if h.literal_dep then priced = priced + 1 end end
    for i, h in ipairs(a.holes) do
        L[#L + 1] = ('    p%d (%s):  %s  in %s   /   %s  in %s')
            :format(i, h.kind, tostring(h.a), pair.a.name, tostring(h.b), pair.b.name)
        if h.guarded then
            -- ⚠ A CLEAN VALUE PARAMETERIZATION IS STILL NOT ALWAYS LIFTABLE. This
            -- proposal's whole page says the divergence is a value; that is a claim
            -- about SHAPE. Whether the expression may be MOVED to the call site is a
            -- claim about evaluation, and a short-circuit or a guard answers it no.
            L[#L + 1] = ('         ⚠ GUARDED — this leaf sits under %s, so it is'
                .. ' evaluated only sometimes. As an argument it would run on every'
                .. ' call; check the effects before lifting.'):format(h.guarded)
        end
        if h.literal_dep then
            L[#L + 1] = ('         ★ PRICED — this leaf is %s. Passed as a VALUE the'
                .. ' resolver stops seeing it;'):format(h.literal_dep)
            L[#L + 1] = '           passed as a FUNCTION the call site keeps its literal and it costs nothing.'
        end
        -- the substitution SITE, from the expr-IR leaf range — where the rewrite lands
        if h.at_a and h.at_b then
            L[#L + 1] = ('         at %s:%d:%d  /  %s:%d:%d'):format(
                pair.a.file, at.sl(h.at_a) + 1, at.sc(h.at_a) + 1,
                pair.b.file, at.sl(h.at_b) + 1, at.sc(h.at_b) + 1)
        end
    end
    L[#L + 1] = ('  → introduce a helper carrying the %d shared statement(s) with the above')
        :format(pair.shared)
    L[#L + 1] = '    leaves as parameters, then replace each body with a call passing its filling.'
    -- ★★★ THE PRICE THE CLONE TIER CANNOT SEE (CART-0876/0878). Both shapes of this
    -- extraction remove exactly the same duplication; only one of them keeps the graph
    -- we analyse ourselves with. Measured on our own commands/analysis.lua: six
    -- callbacks lifted with STRING parameters took it from 17 import edges to 11 and
    -- left three report functions unreferenced; the same six lifted with the call as a
    -- FUNCTION cost nothing, and the near tier moved 32 -> 7 pairs either way.
    if priced > 0 then
        L[#L + 1] = ('  ★ FACT PRICE: %d of the %d parameter(s) above carry a resolution.')
            :format(priced, #a.holes)
        L[#L + 1] = '    Lifting them as VALUES makes the resolver lose what they name; lifting the'
        L[#L + 1] = '    whole call as a FUNCTION keeps every literal at its call site and costs nothing.'
        L[#L + 1] = '    Same duplication removed either way — this is a price, not a refusal.'
    end
    -- body-safety gate (prereq #3): can each whole body be lifted into a same-scope
    -- helper? (top-level, no vararg/recursion, free reads visible to the helper)
    if store then
        local un = require 'cartograph.untangle'
        local va, vb = un.body_extractable(store, pair.a.id), un.body_extractable(store, pair.b.id)
        local xfile = pair.a.file ~= pair.b.file
        if va.ok and vb.ok and not xfile then
            L[#L + 1] = '  body-safe: both bodies are cleanly liftable (top-level, no vararg/recursion).'
        else
            L[#L + 1] = '  ⚠ body lift is NOT yet clean (the parameterization is sound; the mechanical lift is gated):'
            if xfile then
                L[#L + 1] = '      cross-file — the helper needs a shared home + require wiring in both.'
            end
            if not va.ok then L[#L + 1] = ('      %s: %s'):format(pair.a.name, va.reason) end
            if not vb.ok then L[#L + 1] = ('      %s: %s'):format(pair.b.name, vb.reason) end
        end
    end
    L[#L + 1] = '  (proposal only — review the scaffold; the write is not auto-applied.)'
    return L
end

-- ── ROW-DRIFT TIER ──────────────────────────────────────────────────────────
-- The near tier finds drift only INSIDE near-clone functions: two whole bodies within
-- two edits. But "one copy hardcodes what the other reads" is a property of a single
-- STATEMENT, and the two statements need not sit in cloned functions at all. The case
-- that forced this tier is in our own fold.lua, where `Fold:tier` divides by RULE_SHIFT
-- and `Fold:refusals` divides by a literal 2 — different functions, one shared
-- statement, structurally invisible to the near tier, and the near tier found nothing
-- on this repo. (CART-0353)
--
-- ★ THE KEY IS WHAT MAKES OR BREAKS THIS. The first attempt abstracted every literal
-- AND every read, which left pure SHAPE — and `kids['cond'][1]` collided with
-- `calls[i][f]`, 8 findings on this tree, all noise. Here exactly ONE leaf is blanked
-- and everything else stays verbatim, so two rows share a bucket only if they are the
-- same statement differing at that one position.

-- The name a leaf reads a module constant under — a bare name, or the DOTTED path of a
-- table-of-constants field (CART-0355) — or nil if this leaf is not a constant read.
-- ★ BOOLEANS ARE NEVER OFFERED. A `true` in a set-membership table (`KNOWN = {x=true}`)
-- is not a value a literal can be a stale COPY of: every `true` in the tree equals it, so
-- the value half of the gate stops discriminating and only the shape half is left — which
-- the tier's own doc records as far too weak alone. The INDEX still carries booleans (it
-- is a general seam); the refusal belongs to this consumer, whose argument it is.
local function const_read(node, cd)
    if not (node and cd) then return nil end
    local key = (node.k == 'name' and node.n) or (node.k == 'field' and expr.dotted(node)) or nil
    if not key then return nil end
    local v = cd[key]
    if v == nil or type(v) == 'boolean' then return nil end
    return key, v
end

-- ★ A ROW WITH ONE LEAF BLANKED, AS A TERM (CART-1412): the row through the algebra's adapter with its locals as holes
-- renamed WITHIN the row, its blankable LEAVES enumerated with their paths — every non-local read and literal, a
-- field's selector, a resolvable constant chain as ONE leaf (`C.SHIFT` must blank whole, as a bare `SHIFT` does: the
-- position it competes with is a literal) — and `key(i)` the content id of that row with leaf i replaced by one
-- reserved hole. Locals are NEVER leaves: two copies naming a local differently is alpha-renaming, the one divergence
-- that carries no information.
-- ★ ONLY THE PATH'S SPINE IS REBUILT per blank, and the ids share one memo, so a row's untouched subtrees are hashed
-- once however many of its leaves are blanked.
-- It replaces bcanon (a string with the i-th leaf printed `?`, the ordinal appended). ACCEPTED by partition-join over
-- every (row, candidate leaf): leaf counts identical on every row (lua 109154, TSM 21134, elasticsearch common 22407);
-- 0 merged on lua and java; the SPLITS are all table constructors (lua 1459, TSM 10, java 2) — bcanon keyed a table
-- as a bare `T`, so `rows[#rows + 1] = {…}` and `notes[#notes + 1] = {…}` were "the same statement differing at the
-- `1`"; the term keeps contents, as canon's own CART-0357 rule said. TSM's one MERGE is one statement in two files
-- whose per-file constant index knew `TSM.GROUP_SEP` in one and not the other: bcanon spelled it two ways.
local BLANK = '\1blank'
local function blank_keys(rexpr, locals, cd, scope)
    local alg = require 'cartograph.algebra'
    local A = alg.load()
    if not A then error('clones: the algebra cannot key a row: ' .. tostring(select(2, alg.available()))) end
    local src = {}
    local t = alg.row_term(rexpr, locals, nil, src, 'holes')
    if not t then error('clones: a row the algebra cannot build') end
    local r = A.rename_holes(t)
    local leaves = {}
    local function walk(u, path, pe)
        local e = src[u]
        if u.k == 'hole' then return end
        if u.k == 'lit' then leaves[#leaves + 1] = { path = path, kind = 'lit', node = e }; return end
        if u.k == 'name' then
            if e then leaves[#leaves + 1] = { path = path, kind = 'read', node = e }
            elseif pe and pe.k == 'field' and path[#path] == 1 then
                leaves[#leaves + 1] = { path = path, kind = 'read', node = pe } -- a selector: the access is its node
            end
            return -- (an operator or a type's name is a discriminant, never a leaf)
        end
        if e and e.k == 'field' and cd then
            local dot = expr.dotted(e)
            if dot and cd[dot] ~= nil then leaves[#leaves + 1] = { path = path, kind = 'read', node = e }; return end
        end
        -- (a closure's leaves are not this row's.) ★ A CONSTRUCTOR'S ARE (CART-1419): bcanon printed a table as a bare
        -- `T` and could not blank inside it; the term keeps a table's contents, so a literal there is a position like
        -- any other. MEASURED before turning it on: +1 finding on our own tree (mix.lua's `{ k = 'none' }` beside
        -- mixterm's `{ k = NONE }`, a real duplicated constant), 0 on TSM / Skada / elasticsearch common, at +1-6% time.
        if e and e.k == 'fn' then return end
        for k, c in ipairs(u.kids or {}) do
            local p = {}
            for x = 1, #path do p[x] = path[x] end
            p[#p + 1] = k
            walk(c, p, e or pe)
        end
    end
    walk(t, {}, nil)
    local memo = {}
    local function with_blank(v, path, d)
        if d > #path then return A.hole(BLANK) end
        local kids = {}
        for x, c in ipairs(v.kids) do kids[x] = (x == path[d]) and with_blank(c, path, d + 1) or c end
        return A.rebuild(v, kids)
    end
    -- (in the caller's ID SCOPE when given — the buckets of one row_drift run compare keys across rows; CART-1412)
    return { leaves = leaves, key = function (i) return A.content_id(with_blank(r, leaves[i].path, 1), scope or memo) end }
end

--- ROW-DRIFT: a literal that DUPLICATES the value of a module constant, standing where
--- an otherwise identical statement elsewhere reads that constant by name.
--- Returns findings { name, value, lit_file, lit_line, lit_fn, sites = {…} }.
---
--- TWO CONDITIONS, and NEITHER is sufficient alone — that is the whole design:
---   · the statements must MATCH with one leaf blanked. On its own this is far too
---     weak: measured on this tree it yields 7 candidates of which 1 is real.
---   · the literal must EQUAL the value the name holds. On its own this is far too
---     weak too — with `RULE_SHIFT = 2` in scope, every `2` in the file "equals a
---     constant", which is most of them.
--- Together they say something narrow and checkable: this statement is written
--- elsewhere using the name, and this literal IS that name's value. Measured on this
--- repo: 7 candidates -> 1 finding, and the finding was a real defect (fold.lua:228
--- decoding rule bits by a bare 2 where its two siblings and the encoder use
--- RULE_SHIFT).
---
--- WHAT IT CANNOT SEE, and the near tier can: a literal facing an EXPRESSION rather
--- than a name (`'q'` against `require('cartograph.config').keys.close`) never shares a
--- one-leaf-blanked key, because one side is a whole call chain. The two tiers are
--- complementary, not nested — neither subsumes the other.
-- ── divergence census: WHICH HOLE KINDS ARE WE MISSING? ──────────────────────
-- analyze_pair names exactly two kinds of divergence — a VALUE hole (a clean
-- parameter) and a STRUCT hole (give up). Everything the template language
-- cannot express lands in the second bucket undifferentiated, so the question
-- "what else should a template be able to say?" has no evidence behind it.
--
-- This censuses that bucket. For every divergence the named kinds cannot take,
-- it records the node-kind pair and a set of derived FEATURES, so a further
-- hole kind is FOUND rather than guessed. CART-0349 already did this once by
-- hand — it noticed `lit` facing `name` was a class of its own and named it
-- DRIFT — and the census re-discovers that class, which is the only validation
-- available for a method like this.
--
-- ★ FEATURES, NOT KIND NAMES, ARE THE ROBUST OUTPUT. The kind-pair table is
-- contaminated wherever the expression IR falls back to `?<tree-sitter type>`
-- for a construct it does not model: on a mixed corpus (elasticsearch/libs
-- carries 28 .cc + 6 .h) that fallback dominates the table and measures IR
-- COVERAGE rather than a missing hole kind. The feature table keys on shape and
-- does not have that problem. Read features first.
--
-- ★ RETURNS ROWS, NOT STRINGS ([[cartograph-interactive-reports]] / CART-0698):
-- the caller formats. A census that renders is a census that cannot be diffed.
local function dc_kids(e)
    local o, k = {}, e.k
    if k == 'field' then o[1] = e.b
    elseif k == 'index' then o[1] = e.b; o[2] = e.i
    elseif k == 'call' then o[1] = e.f; for _, a in ipairs(e.a or {}) do o[#o + 1] = a end
    elseif k == 'un' then o[1] = e.e
    elseif k == 'bin' then o[1] = e.l; o[2] = e.r
    elseif k == 'assign' then o[1] = e.t; o[2] = e.v
    elseif k == 'table' then for _, c in ipairs(e.kids or {}) do o[#o + 1] = c end
    else
        -- ★ EVERY OTHER KIND, AND THIS WAS THE BUG. The closed schema models
        -- six shapes; everything else is a GENERIC node carrying `.kids` (see
        -- expr.children, which yields them). This branch did not exist, so
        -- dc_kids returned NOTHING for a generic node and `leaf-vs-tree` — "a
        -- bare local facing the expression it was assigned from" — fired on
        -- every generic-vs-modelled divergence instead.
        --
        -- IT IS WORST EXACTLY WHERE THE CENSUS WAS RUN. On java a method call
        -- is `?method_invocation`, not `k == 'call'` (the expression IR is a
        -- LUA IR — CART-0224), so the single largest class of java expressions
        -- read as LEAVES. The witnesses were unmistakable once printed:
        --     A ?method_invocation(L,NgetCentroidDP,?argument_list())
        --     B B*(?decimal_integer_literal(),L)
        -- tagged `leaf-vs-tree`, i.e. "extract local", for a pair that is two
        -- different distance formulas. Three of three hand-read witnesses were
        -- misclassified. See CART-0737.
        for _, c in ipairs(e.kids or {}) do o[#o + 1] = c end
    end
    local r = {}
    for _, c in ipairs(o) do if c then r[#r + 1] = c end end
    return r
end

local function dc_size(e)
    if type(e) ~= 'table' then return 0 end
    local n = 1
    for _, c in ipairs(dc_kids(e)) do n = n + dc_size(c) end
    return n
end

-- the argument/element LIST a node carries, if any — where a repetition hole
-- would sit
local function dc_list(e)
    if not e then return nil end
    if e.k == 'call' then return e.a or {} end
    if e.k == 'table' then return e.kids or {} end
    return nil
end

local function dc_align(x, y, la, lb)
    if not x or not y then return false end
    -- (does x align with y — no shape divergence — with each side's locals, no renaming context: CART-0939)
    return (require('cartograph.algebra').anti_unify(x, y, { locals_a = la or {}, locals_b = lb or {} }))
end

-- a repetition hole is only honest if the list's elements are instances of ONE
-- template; a heterogeneous list is not a repetition, it is unrelated content
local function dc_homogeneous(list, la, lb)
    if #list < 2 then return true end
    for i = 2, #list do if not dc_align(list[1], list[i], la, lb) then return false end end
    return true
end

-- does one side NEST the other (the recursion case)? Bounded depth: this is a
-- census, not a solver, and an unbounded search would dominate its cost.
local DC_WRAP_DEPTH = 2
local function dc_wraps(outer, inner, la, lb, depth)
    depth = depth or DC_WRAP_DEPTH
    if depth <= 0 then return false end
    for _, c in ipairs(dc_kids(outer)) do
        if dc_align(c, inner, la, lb) then return true end
        if dc_wraps(c, inner, la, lb, depth - 1) then return true end
    end
    return false
end

--- CLASSIFY ONE DIVERGENCE in the census's own vocabulary — extracted VERBATIM
--- from `divergence_census`'s `record`, which was its only caller until CART-0766
--- step B gave it a second one.
---
--- ★★ THE EXTRACTION IS THE POINT, NOT A TIDY-UP. `M.match` must say WHY a
--- payload failed to fit a container's members, and the honest vocabulary for
--- that already exists — it was measured, argued down twice (`call-vs-expr` was
--- ~half artifact, bare `arity` is not a refactoring) and every caveat lives in
--- the comments below. A SECOND implementation of these predicates would be the
--- copied-walker bug at the level of a taxonomy: two vocabularies drifting apart,
--- with the census's calibration attached to only one of them.
---
--- ⚠ IT IS NOT A COMPLETE VOCABULARY FOR EVERY POPULATION, and the difference
--- matters more here than it did for the census. These features were tuned on
--- NEAR-CLONE PAIRS OF FUNCTION BODIES; pointed at (container member, payload)
--- some transfer and some have no population at all — `call_arity` measured 0.0%
--- on four of five corpora. `M.match` therefore RANKS what this returns by the
--- target language and leaves the rest unranked; it does not filter it, because a
--- classification is honest even where a ranking has nothing to say. See
--- CART-0766's calibration notes for the table.
--- ★ A NODE IS ASKED AS A TERM (CART-1412): the expr node through the algebra's adapter with its locals as the
--- shared symbol — what rcanon's `L` collapse computed — and compared by content id. `dc_term` builds it; `dc_id`
--- keys it; `dc_show` prints it for a person (a witness), the local symbol shown as `L`.
local function dc_term(e, locals)
    local alg = require 'cartograph.algebra'
    local t = alg.term(e, locals or {})
    if not t then error('clones: the algebra cannot build a census node: ' .. tostring(select(2, alg.available()))) end
    return t
end
local function dc_id(e, locals) return require('cartograph.algebra').load().content_id(dc_term(e, locals)) end
local function dc_show(e, locals)
    local alg = require 'cartograph.algebra'
    return (alg.load().show(dc_term(e, locals)):gsub(alg.LOCAL_SENTINEL, 'L'))
end
--- does term `big` hold `small` as a subterm (itself included)? — by content id, over every node of `big`
local function dc_contains(big, small)
    local A = require('cartograph.algebra').load()
    local memo = {}
    A.content_id(big, memo)
    local want = A.content_id(small)
    for _, id in pairs(memo) do if id == want then return true end end
    return false
end

---@return string[] feature names, never empty ('(no feature)' is an answer)
local function dc_features(x, y, la, lb)
    local kx = x and x.k or 'NIL'
    local ky = y and y.k or 'NIL'
    local f = {}
    if not x or not y then
        f[#f + 1] = 'one-side-absent'
    else
        local sx, sy = dc_size(x), dc_size(y)
        local tx, ty = dc_term(x, la), dc_term(y, lb)
        local A = require('cartograph.algebra').load()
        if A.content_id(tx) == A.content_id(ty) then f[#f + 1] = 'canon-equal(alpha)' end
        -- one side literally contains the other: a guard/conjunct was added,
        -- or a value was wrapped
        -- ⚠ A SUBTERM, NOT A SUBSTRING (CART-1412): rcanon asked `cx:find(cy)` of two key strings, which also
        -- matched across token boundaries (`Lstr:a` inside `Lstr:ab`, `Nfoo` inside `Nfoobar`)
        if dc_contains(tx, ty) or dc_contains(ty, tx) then f[#f + 1] = 'containment' end
        -- a bare local facing the expression it was assigned from: EXTRACT LOCAL
        if (#dc_kids(x) == 0) ~= (#dc_kids(y) == 0) then f[#f + 1] = 'leaf-vs-tree' end
        -- CART-0349's class, re-found by the census
        if (kx == 'lit' and ky == 'name') or (kx == 'name' and ky == 'lit') then
            f[#f + 1] = 'drift(lit/name)'
        end
        -- a call facing something that is not one: EXTRACT/INLINE A CALL
        if (kx == 'call' or ky == 'call') and kx ~= ky then f[#f + 1] = 'call-vs-expr' end
        -- ★★ THE SAME CALLEE WITH A DIFFERENT NUMBER OF ARGUMENTS: AN
        -- OPTIONAL-ARGUMENT HOLE (CART-0742 item 4). Neither CART-0729 nor
        -- CART-0730 named this — they concluded the missing kinds were
        -- REPETITION and RECURSION — and it is a third thing: the callee
        -- agrees, only the argument LIST length differs, which is the
        -- add-parameter / remove-parameter refactoring seen from outside.
        --
        -- ★★ IT READS THE NODES, NOT THE KEY, AND THAT IS THE POINT. The
        -- prototype for this measured the class by pulling the callee out of
        -- a canon STRING with `^C([%w_%.]+)%(` — a greedy pattern that knows
        -- nothing about nesting, so a chained call `CMCMNa.b().c(x,y)` read
        -- as callee `MCMNa.b` with the arguments `).c(x,y`. A zero-argument
        -- php getter came back with TWELVE ARGUMENTS, and 88% of grocy's
        -- class was that artifact. A STRUCTURAL KEY IS A LANGUAGE AND A LUA
        -- PATTERN IS NOT A PARSER FOR IT — here the nodes are in hand, so
        -- there is nothing to parse (CART-0746).
        --
        -- ⚠ THE CALLEE IS COMPARED ALPHA-RENAMED, like every other test in
        -- this function, so `a.f(x)` and `b.f(x, y)` with `a`/`b` both local
        -- DO match. That is deliberate — it is the same receiver role — and
        -- it is also why this is a CANDIDATE, not a confirmed refactoring.
        --
        -- ⚠ AND IT CANNOT FIRE WHERE THE TAXONOMY ALREADY SPEAKS. `walk`
        -- reaches `record` for an arity difference only when the longer
        -- argument list is NOT homogeneous; a homogeneous one is a
        -- REPETITION HOLE and never gets here.
        if kx == 'call' and ky == 'call'
            and dc_id(x.f, la) == dc_id(y.f, lb)
            and #(x.a or {}) ~= #(y.a or {}) then
            f[#f + 1] = 'arity'
            -- ...and the STRONG form: the shorter argument list is an
            -- alpha-canon PREFIX of the longer, so the extra arguments were
            -- APPENDED. `f(a,b)` vs `f(a,b,delta)` is an optional argument;
            -- `f(a,b)` vs `f(x,y,z)` shares only a name. MEASURED at 36% of
            -- the class on java, 4% on C++, 0% on php.
            --
            -- ⚠⚠ AND THE PREFIX IS ALPHA-RENAMED, SO A PREFIX OF BARE
            -- LOCALS AGREES BY CONSTRUCTION. `dc_term` maps EVERY local to
            -- one shared symbol — not to a position — so `f(a)` and `f(x, y)`
            -- are an "appended" match because the symbol equals itself. MEASURED on libs: 108 of
            -- the 130 strong divergences rest on an all-locals prefix and
            -- only 22 (9 signatures) have a prefix carrying structure the
            -- canon can tell apart. The tag does NOT distinguish them, so
            -- READ 130 AS 130 CANDIDATES, NOT 130 FINDINGS. The class's own
            -- best witness sits in the weak bucket and is real anyway —
            -- `assertScoresEquals(L,L)` ⇄ `(L,L,Ndelta)` x95 over 6 owners,
            -- where `Ndelta` is a NON-local name — which is why this is not
            -- filtered here: the split is a REFINEMENT to make when someone
            -- acts on the class, not a reason to hide two thirds of it.
            -- ⚠ THE LOCALS MAP TRAVELS WITH ITS SIDE. Putting the shorter
            -- list first means swapping `la`/`lb` WITH it — the first cut
            -- swapped only the argument lists, so a right-longer pair was
            -- canonicalised with the other side's locals and a name that is
            -- local on one side read as a global on the other. It cost ONE
            -- divergence on libs, which is exactly why it is worth a
            -- comment: a silent 1-in-130 is the kind of wrong that survives.
            local sa, sb, ma, mb = x.a or {}, y.a or {}, la or {}, lb or {}
            if #sa > #sb then sa, sb, ma, mb = sb, sa, mb, ma end
            local pre = true
            for i = 1, #sa do
                if dc_id(sa[i], ma) ~= dc_id(sb[i], mb) then
                    pre = false; break
                end
            end
            if pre then f[#f + 1] = 'arity(appended)' end
        end
        local mx, my, ox, oy = {}, {}, {}, {}
        for i, c in ipairs(dc_kids(x)) do local k2 = dc_id(c, la); mx[k2] = (mx[k2] or 0) + 1; ox[i] = k2 end
        for i, c in ipairs(dc_kids(y)) do local k2 = dc_id(c, lb); my[k2] = (my[k2] or 0) + 1; oy[i] = k2 end
        local same = true
        for k2, v in pairs(mx) do if my[k2] ~= v then same = false; break end end
        if same then for k2, v in pairs(my) do if mx[k2] ~= v then same = false; break end end end
        local ordered = #ox == #oy
        if ordered then for i = 1, #ox do if ox[i] ~= oy[i] then ordered = false; break end end end
        if same and #ox > 1 and not ordered then f[#f + 1] = 'reorder' end
        if math.max(sx, sy) > 0 and math.min(sx, sy) / math.max(sx, sy) < 0.34 then
            f[#f + 1] = 'size-skew'
        end
    end
    if #f == 0 then f[1] = '(no feature)' end
    return f
end

-- ── match: does a payload instantiate a container's element template? ─────────
-- The DUAL of anti-unification, and CART-0766's step B. `anti_unify` GENERALISES
-- two instances into a skeleton plus holes; `M.match` SPECIALISES — does this one
-- expression fit the skeleton, and what does each hole bind to. Same traversal,
-- opposite direction, and it reuses that traversal rather than writing a second
-- one: a copied walker is a copied bug (CART-0746), and here the copy would also
-- fork the hole vocabulary the reports and `M.drift` already read.
--
-- ★★ THE REFUSAL IS THE MOST USEFUL ANSWER THIS PRODUCES. A match that succeeds
-- confirms what the caller already intended; a match that fails is the only thing
-- that says what the container actually holds. So the failure path is where the
-- work is: it is LOCATED (which position), CLASSIFIED (in the census's measured
-- vocabulary), and where the gap is trivially derivable it carries the PREMISE
-- that would close it — a question with an exact cost, in the shape
-- [[cartograph-hedge-resolution-writes]] names.

-- ⚠⚠ THE ORDER IS PER-LANGUAGE AND THE FEATURE SET IS SHARED — measured, and it
-- overturned the ranking this arc first wrote from one corpus. Share of
-- CONTAINERS in which the feature has at least one instance (CART-0766's
-- calibration notes hold the full table and the method):
--
--   * `containment` was ranked LAST on our own lua tree at 0.6% and is 29.1% on
--     java, the single highest figure in the table — a java array_initializer is
--     full of members that structurally contain one another and a lua spec table
--     is not.
--   * `size-skew` is 31% on php and js against ~10% on java, c++ and lua:
--     dynamic-language literals are heterogeneous.
--   * `leaf-vs-tree` is the only feature EVERY corpus supports (6-25%), which is
--     why it leads the default.
--   * C++ is uniformly thin (11/10/3/0/2.5), so a refusal there will often land
--     in `(no feature)`. That is a fact about how much this verb can say in C++,
--     and it should say that rather than reach for a feature.
--
-- ⚠⚠ TWO FEATURES ARE DELIBERATELY IN NO RANKING, FOR TWO DIFFERENT REASONS, and
-- collapsing them into one bullet is how this comment read on its first cut:
--   * `arity` — the census's CALL arity, same callee with a different argument
--     count — HAS NO POPULATION HERE. 0.0% on four calibration corpora of five,
--     0.5% on the fifth, and it did not fire ONCE across 14,184 cross-matches on
--     three languages. Container members are almost never calls. Nothing to rank.
--   * `call-vs-expr` — a call facing something that is not one — DOES have a
--     population here (8.8% of lua refusals, 10.6% php, 0.3% js) and is unranked
--     anyway, because CART-0741 measured this feature ~HALF ARTIFACT: a statement
--     wrapper made `?` face `call` and minted 1491 divergences that were not one.
--     It is classified honestly and never promoted, which is the only defensible
--     place for a feature whose own population has not been re-adjudicated on
--     THIS one. Ranking it would be the mistake this arc has now made three
--     times: promoting a feature on its name rather than on its witnesses.
--
-- ⚠ THE TABLE IS FIVE CORPORA AND FOUR LANGUAGES. Every ranking below is
-- `ranked-open` and says so in the shortlist it rides in; a language absent from
-- the table gets DEFAULT_RANK and is told that the order came from a default
-- rather than from a measurement of it.
local REFUSAL_RANK = {
    -- ★ THE LUA ROW WAS WRONG ON ITS FIRST CUT AND A SECOND CORPUS CAUGHT IT.
    -- It was built from `synlua`, where `containment` and `table-arity` both
    -- measure 0.0%, so both were dropped — and on our own lua tree they fire 278
    -- and 142 times across 11,531 refusals. A synthetic gate corpus is a corpus,
    -- and one corpus is a property of that corpus (the standing lesson, a fourth
    -- time). Both are back, ranked last, which is what 0.6% earns.
    lua        = { 'leaf-vs-tree', 'size-skew', 'drift(lit/name)', 'containment', 'table-arity' },
    java       = { 'containment', 'leaf-vs-tree', 'drift(lit/name)', 'size-skew' },
    php        = { 'size-skew', 'leaf-vs-tree', 'containment', 'drift(lit/name)', 'table-arity' },
    cpp        = { 'leaf-vs-tree', 'size-skew', 'drift(lit/name)', 'containment' },
    javascript = { 'size-skew', 'leaf-vs-tree', 'containment', 'drift(lit/name)', 'table-arity' },
}
local DEFAULT_RANK = { 'leaf-vs-tree', 'size-skew', 'containment', 'drift(lit/name)', 'table-arity' }

-- the literal-string keys a table-shaped node declares, for the PREMISE below
local function lit_keys(e)
    local out, order = {}, {}
    if not e or e.k ~= 'table' then return out, order end
    for _, m in ipairs(e.kids or {}) do
        if m.k == 'pair' and m.key and m.key.k == 'lit' and m.key.ty == 'str' then
            local s = tostring(m.key.v)
            if not out[s] then order[#order + 1] = s end
            out[s] = true
        end
    end
    return out, order
end

--- Does `payload` instantiate `tmpl`, and if not, why not.
---@param tmpl table    an `M.element_template` result
---@param payload table an expr node — the member a caller proposes to add
---@param opts table|nil { lang = 'lua'|'java'|… — ranks the refusal vocabulary }
---@return table {
---   ok, bindings, distance, weak?,
---   refusal = { why, features (a shortlist), mismatches, structs, premise? } }
function M.match(tmpl, payload, opts)
    opts = opts or {}
    -- ⚠ NO `vim.*` HERE. This module is plain Lua — its one `vim` reference was
    -- this line, and a module that runs outside an editor is worth keeping that
    -- way (the sharded-index and fold flows load it headless).
    local function no(why, extra)
        local r = { why = why }
        for k, v in pairs(extra or {}) do r[k] = v end
        return { ok = false, distance = math.huge, refusal = r }
    end
    if type(tmpl) ~= 'table' or not tmpl.donor then
        return no(tmpl and tmpl.why or 'no template')
    end
    if type(payload) ~= 'table' or not payload.k then
        return no('the payload is not an expression node')
    end
    -- ⚠ A NON-ALIGNABLE TEMPLATE IS NOT A TEMPLATE, and matching against its
    -- arbitrary first member would answer a question nobody asked. MEASURED on
    -- our own lua tree: 1731 of 2452 containers with two or more members
    -- (70.6%) are non-alignable — a spec table is `{ a = 1, b = {…}, c = function … }`,
    -- three shapes under one name. For those, "what shape should a new member
    -- take" HAS NO ANSWER, and saying so is the answer.
    if not tmpl.alignable then
        return no('the container\'s members do not share a shape', { n = tmpl.n })
    end
    if (tmpl.unkeyed or 0) > 0 then
        return no('the template has holes with no source span, so a position '
            .. 'cannot be told from a mismatch', { unkeyed = tmpl.unkeyed })
    end

    -- the same lgg `element_template` reads its members with (CART-0939)
    local _, holes = require('cartograph.algebra').anti_unify(tmpl.donor, payload,
        { shortcircuit = SHORTCIRCUIT })

    -- THE SPLIT THIS VERB EXISTS FOR: a divergence at a position the members
    -- already vary at is a BINDING; the same divergence anywhere else is a
    -- MISMATCH; a shape divergence is neither and stops the walk.
    local bindings, mismatches, structs = {}, {}, {}
    for _, h in ipairs(holes) do
        if h.kind == 'struct' then
            structs[#structs + 1] = h
        elseif tmpl.varying[span_key(h.at_a) or ''] then
            bindings[#bindings + 1] = { hole = h.kind, from = h.a, to = h.b,
                at = h.at_a, at_payload = h.at_b,
                -- an operator hole's span is its ENCLOSING expression, so it
                -- identifies a position and is NOT a place to write (step C)
                site = not h.at_encloses }
        else
            mismatches[#mismatches + 1] = { hole = h.kind, expected = h.a,
                got = h.b, at = h.at_a, at_payload = h.at_b }
        end
    end

    local distance = #mismatches + #structs
    if distance == 0 then
        return { ok = true, bindings = bindings, distance = 0, payload = payload, -- (the payload IR: subs_of reads its key forms, CART-0768)
            -- ★ n == 1 MATCHES ON ZERO HOLES BY CONSTRUCTION — `varying` is
            -- empty, so anything that differs is a mismatch. That is the right
            -- strictness, but the caller must be able to tell "fits a shape
            -- confirmed by five members" from "is identical to the only one
            -- there is", which is weaker evidence for a different reason.
            weak = tmpl.n == 1 and 'template from a single member' or nil }
    end

    -- CLASSIFY, in the vocabulary the census measured. Only STRUCT holes get a
    -- feature: they are the ones carrying both nodes, and the features are all
    -- defined on nodes. A value mismatch needs no vocabulary — "members agree on
    -- `foo` here and you supplied `bar`, at this span" IS the explanation, and
    -- [[cartograph-explaining-a-finding]]'s rule is that an explanation is the
    -- offending nodes rather than a sentence about them.
    local seen, names = {}, {}
    local function add(n) if not seen[n] then seen[n] = true; names[#names + 1] = n end end
    for _, h in ipairs(structs) do
        if h.xn and h.yn then
            for _, f in ipairs(dc_features(h.xn, h.yn, {}, {})) do
                if f ~= '(no feature)' then add(f) end
            end
            -- ★ `table-arity` IS COMPUTED HERE AND NOT IN `dc_features`, on
            -- purpose. It is not a census feature — adding it there would change
            -- the census's output and break the byte-identical gate by
            -- construction — and it is this population's OWN analogue of
            -- `arity`: two nested tables with different member counts, measured
            -- at 1.8% of member pairs where the CALL form measured 0.0%. Same
            -- intuition, different predicate; a REDEFINITION, not a transfer,
            -- and the calibration is what told the two apart.
            if h.xn.k == 'table' and h.yn.k == 'table'
                and #(h.xn.kids or {}) ~= #(h.yn.kids or {}) then
                add('table-arity')
            end
        end
    end

    local lang = opts.lang
    local rank = lang and REFUSAL_RANK[lang]
    local order = rank or DEFAULT_RANK
    local pos = {}
    for i, n in ipairs(order) do pos[n] = i end
    -- ranked features first in the measured order, then everything else in the
    -- order it was found — unranked is a real state and is labelled as one
    table.sort(names, function (a, b)
        local pa, pb = pos[a], pos[b]
        if pa and pb then return pa < pb end
        if pa then return true end
        if pb then return false end
        return a < b
    end)
    local rows = {}
    for _, n in ipairs(names) do
        rows[#rows + 1] = { feature = n, ranked = pos[n] ~= nil }
    end

    local flist = shortlist.new{
        subject = 'why the payload does not fit this container\'s members',
        scope = ('%d divergence(s) classified, ranked for %s'):format(
            distance, rank and lang or (lang and (lang .. ' (unmeasured — default order)')
                or 'no language given (default order)')),
        -- ⚠ NEVER EXHAUSTIVE, EVEN FOR A MEASURED LANGUAGE. The ranking rests on
        -- five corpora and four languages; the feature SET is what the census
        -- happens to name, and the census's own largest class is `(no feature)`.
        complete = shortlist.RANKED_OPEN,
        rows = rows,
    }

    -- THE PREMISE THAT WOULD MAKE IT MATCH — computed only where it is a lookup
    -- rather than a synthesis: both sides are keyed tables, so the missing and
    -- surplus keys are a set difference. Anywhere else this field is absent,
    -- because a plausible-sounding premise nobody checked is the fabrication
    -- failure in nicer clothes.
    local premise
    if tmpl.donor.k == 'table' and payload.k == 'table' then
        local dk, dorder = lit_keys(tmpl.donor)
        local pk = lit_keys(payload)
        local missing, surplus = {}, {}
        for _, k in ipairs(dorder) do if not pk[k] then missing[#missing + 1] = k end end
        for k in pairs(pk) do if not dk[k] then surplus[#surplus + 1] = k end end
        table.sort(surplus)
        if #missing > 0 or #surplus > 0 then
            premise = { missing = missing, surplus = surplus }
        end
    end

    return { ok = false, bindings = bindings, distance = distance,
        weak = tmpl.n == 1 and 'template from a single member' or nil,
        refusal = {
            why = #structs > 0 and 'the payload has a different shape'
                or 'the payload differs where every member agrees',
            features = flist, mismatches = mismatches, structs = structs,
            premise = premise,
        } }
end

-- ── render: instantiate a template by SUBSTITUTING INTO THE DONOR'S TEXT ──────
-- CART-0766 step C, and the cheap half of the whole design. The expression IR is
-- documented as LOSSY ABOUT SURFACE, so instantiating a template by EMITTING from
-- it is the transliteration problem — quote style, indentation, trailing comma,
-- alignment, every one of them guessed. Substituting into a real member's own
-- source text guesses none of them: the donor IS the surrounding style rather
-- than an imitation of it, and every hole already carries the exact span to write
-- at. Nothing new is needed but the slicing.
--
-- ⚠ THE SPAN CONVENTION IS DERIVED FROM ITS IMPLEMENTATION, NOT ASSUMED. Measured
-- against a known snippet: lines and columns are 0-BASED and the end is
-- EXCLUSIVE, so a span slices as `line:sub(sc + 1, ec)` — which agrees with
-- `txn.edit_file`'s `l:sub(1, sc) .. to .. l:sub(ec + 1)`. The check took one
-- throwaway render and would have been a silent off-by-one either way.

-- text is 1-based lines (as `store.content` returns) or one string
local function as_lines(src)
    if type(src) == 'table' then return src end
    if type(src) ~= 'string' then return nil end
    local out, i = {}, 1
    while true do
        local j = src:find('\n', i, true)
        if not j then out[#out + 1] = src:sub(i); return out end
        out[#out + 1] = src:sub(i, j - 1); i = j + 1
    end
end

-- the source text a span covers, or nil if the lines do not reach it
-- (the `lit` of a term whose span is `a`, or nil — a key hole's own literal)
local function lit_at(e, a)
    local want = span_key(a)
    if not (e and want) then return nil end
    local stack = { e }
    while #stack > 0 do
        local x = table.remove(stack)
        if type(x) == 'table' then
            if x.k == 'lit' and x.at and span_key(x.at) == want then return x end
            for _, c in ipairs(expr.children(x) or {}) do stack[#stack + 1] = c end
        end
    end
end

local function slice(lines, a)
    if not a then return nil end
    local sl, sc, el, ec = at.sl(a), at.sc(a), at.el(a), at.ec(a)
    if not lines[sl + 1] or not lines[el + 1] then return nil end
    if sl == el then return lines[sl + 1]:sub(sc + 1, ec) end
    local out = {}
    for ln = sl, el do
        local l = lines[ln + 1]
        if ln == sl then out[#out + 1] = l:sub(sc + 1)
        elseif ln == el then out[#out + 1] = l:sub(1, ec)
        else out[#out + 1] = l end
    end
    return table.concat(out, '\n')
end

-- does span `inner` sit inside span `outer`? (used to drop holes a wider slice
-- already carries — a `field` hole's span CONTAINS its base's holes by
-- construction, so nesting here is normal, not a malformed template)
local function spans_contain(outer, inner)
    local osl, osc, oel, oec = at.sl(outer), at.sc(outer), at.el(outer), at.ec(outer)
    local isl, isc, iel, iec = at.sl(inner), at.sc(inner), at.el(inner), at.ec(inner)
    local after_start = isl > osl or (isl == osl and isc >= osc)
    local before_end = iel < oel or (iel == oel and iec <= oec)
    return after_start and before_end and not (isl == osl and isc == osc and iel == oel and iec == oec)
end

--- The substitution map a SUCCESSFUL match implies — TOTAL over the template's
--- varying positions, sliced from real source on both sides.
---
--- ★★ THE REPLACEMENT TEXT MUST BE SLICED, NOT TAKEN FROM THE BINDING. A hole's
--- `a`/`b` are `tostring(e.v)` — the stored VALUE, not the source text.
--- ⚠ AND THE WITNESS IS NUMERIC, WHICH IS NOT WHERE THIS WAS FIRST LOOKED FOR. A
--- string literal's `v` DOES carry its quotes (`'AA'`, `"BB"`, `[[CC]]`), so a
--- string-only fixture PASSES with the binding spliced directly and proves
--- nothing — the break that should have failed did not, which is what sent me to
--- read the builder instead of trusting the claim. A NUMBER is normalised:
--- `0x1F` is stored as `31`, so splicing the value renders `31` where the source
--- wrote `0x1F`. That is a real corruption of intent for flags, masks and
--- colours, and across languages it is worse than cosmetic — go's `0755` is octal
--- 493 and rust's is decimal 755. The payload's own SPAN is the only honest
--- source of the payload's text.
---
--- ★★ AND IT MUST BE TOTAL, WHICH IS THE MISTAKE THIS FUNCTION MADE FIRST. A
--- match's BINDINGS are the positions where THIS payload differs from the donor;
--- a template's VARYING set is every position where ANY member does. Those are
--- not the same set, and a "map of what differs" is not a "map of what to write":
--- where a payload happens to agree with the donor the hole still has to be
--- filled, with the donor's own text. Rendering without that refused 37 of 1184
--- otherwise-valid instantiations, and the refusal read as a bug in the caller.
---
--- ★ A KEY KEEPS ITS VALUE, NOT ITS SPELLING (CART-0768): the payload's `['end']` substituted into a donor's bare-key
--- span was `'end' = …` — the brackets belong to neither span, and the verify refused it. Where the donor's key and
--- the payload's are written in different FORMS (expr's `form`: bare / quoted / bracketed), the key is re-spelled in
--- the donor's form by the language's own printer (spec.key_spell), which may widen it — `start`'s bare span takes
--- `['end']` — or returns nil (a form it does not know), and then the slice stands and the verify judges it as before.
---@param tmpl table     an `M.element_template` result
---@param m table        an `M.match` result with `ok == true`
---@param payload_src string|table the payload's source (string or lines)
---@param donor_src string|table   the donor's source (string or lines)
---@param opts table|nil { lang = the language of both } — else the donor's file decides (CART-0768)
---@return table|nil subs, string|nil why
function M.subs_of(tmpl, m, payload_src, donor_src, opts)
    if type(tmpl) ~= 'table' or not tmpl.varying then return nil, 'no template' end
    if type(m) ~= 'table' or not m.ok then return nil, 'the match did not succeed' end
    local plines, dlines = as_lines(payload_src), as_lines(donor_src)
    if not plines then return nil, 'no payload source' end
    if not dlines then return nil, 'no donor source' end
    local bykey = {}
    for _, b in ipairs(m.bindings or {}) do
        -- ⚠ AN OPERATOR BINDING CANNOT BE RENDERED, and says so by name rather
        -- than arriving downstream as a mysteriously unfilled hole. Its span is
        -- the ENCLOSING expression (step B's `at_encloses`), so writing there
        -- would replace the operands along with the operator.
        if b.site == false then
            return nil, 'an operator binding has no substitution site — its span '
                .. 'is the enclosing expression'
        end
        bykey[span_key(b.at)] = b
    end
    local lang = opts and opts.lang or (tmpl.donor and tmpl.donor.file and expr.lang_of(tmpl.donor.file))
    local tsm = lang and require('cartograph.providers.treesitter')
    local spell = tsm and tsm.spec[lang] and tsm.spec[lang].key_spell
    local subs = {}
    for key, v in pairs(tmpl.varying) do
        local b = bykey[key]
        local text = b and slice(plines, b.at_payload) or slice(dlines, v.at)
        if b and spell then
            local dl, pl = lit_at(tmpl.donor, v.at), lit_at(m.payload, b.at_payload)
            if dl and pl and dl.form and pl.form and dl.form ~= pl.form then
                text = spell(tostring(pl.v), pl.form, dl.form) or text
            end
        end
        if text == nil then
            return nil, 'a source does not reach one of its own spans (' .. key .. ')'
        end
        subs[key] = text
    end
    return subs
end

--- Render a NEW member from the template, by substituting into the donor's text.
---@param tmpl table    an `M.element_template` result
---@param subs table    span key (from `tmpl.varying`) -> replacement SOURCE TEXT
---@param donor_src string|table the donor's file source (string or lines)
---@param opts table|nil {
---   verify = function(text) -> expr node|nil   -- reparse the rendered member
---   unverified = true  -- render WITHOUT reparsing; display only, never a write
--- }
---@return string|nil rendered, string|nil why, table|nil detail
function M.render(tmpl, subs, donor_src, opts)
    opts = opts or {}
    if type(tmpl) ~= 'table' or not tmpl.donor or not tmpl.donor.at then
        return nil, 'no template with a located donor'
    end
    if not tmpl.alignable then
        return nil, 'the container\'s members do not share a shape'
    end
    if (tmpl.unkeyed or 0) > 0 then
        return nil, 'the template has holes with no source span'
    end
    -- ⚠⚠ AN UNVERIFIED RENDER IS A GUESS ABOUT SURFACE, so this refuses rather
    -- than relying on a caller to remember. See THE BRACKET BUG below for what
    -- the guess costs; the opt-out exists for display, where nothing is written.
    if not opts.verify and not opts.unverified then
        return nil, 'render needs `opts.verify` (a reparse) or an explicit '
            .. '`opts.unverified` — substituting into text is not a proof that '
            .. 'the result parses to the shape it was built from'
    end
    local lines = as_lines(donor_src)
    if not lines then return nil, 'no donor source' end
    subs = subs or {}

    -- EVERY VARYING HOLE MUST BE SUPPLIED. Carrying the donor's own value through
    -- an unfilled hole is not a safe default: for a KEYED container the varying
    -- position IS the key, so the render would emit a member with the donor's key
    -- and the caller's value — a DUPLICATE KEY, a bug the caller asked for and
    -- never saw. Refusing names the holes instead. (`M.subs_of` is total over
    -- exactly this set, so a match-derived render never trips it.)
    local reps, unfilled = {}, {}
    for key, v in pairs(tmpl.varying) do
        local text = subs[key]
        if text == nil then
            unfilled[#unfilled + 1] = ('%s at %s'):format(v.kind, key)
        elseif v.encloses then
            return nil, 'a hole whose span is its ENCLOSING expression cannot be '
                .. 'written to (operator holes)', { at = v.at, kind = v.kind }
        else
            -- (a MULTI-LINE span is spliced too, CART-1155: a repetition hole's run is whole statements, and an anchored
            -- run carries its separator — it was the first cut's refusal, 'a hole spanning more than one line is not
            -- renderable yet', from a splicer that rewrote ONE line; the splice below works on offsets)
            reps[#reps + 1] = { at = v.at, to = text, kind = v.kind, key = key }
        end
    end
    if #unfilled > 0 then
        table.sort(unfilled)
        return nil, 'unfilled hole(s): ' .. table.concat(unfilled, ', '),
            { unfilled = unfilled }
    end

    -- ★ NESTED HOLES: THE WIDER SPAN SUBSUMES THE NARROWER, and that is a rule
    -- rather than a preference. A `field` hole's span CONTAINS its base's holes
    -- by construction, so nesting here is normal. `varying` deliberately keeps
    -- both — dropping the inner one would make `M.match` call a payload that
    -- differs only at the base a MISMATCH, when the members demonstrably vary
    -- there — so the pruning belongs at render, where "what do I write" is the
    -- question. The subsumed keys are reported, never silently dropped.
    local subsumed = {}
    local outer = {}
    for _, r in ipairs(reps) do
        local covered = false
        for _, o in ipairs(reps) do
            if o ~= r and spans_contain(o.at, r.at) then covered = true end
        end
        if covered then subsumed[#subsumed + 1] = r.key else outer[#outer + 1] = r end
    end
    reps = outer

    -- REBASE INTO THE DONOR'S OWN COORDINATES, then splice. Cutting the donor out
    -- FIRST and rebasing is what keeps this correct: applying the replacements to
    -- the file and cutting afterwards would need the donor's end column, which the
    -- replacements have just moved.
    local dsl, dsc, del = at.sl(tmpl.donor.at), at.sc(tmpl.donor.at), at.el(tmpl.donor.at)
    local dtext = slice(lines, tmpl.donor.at)
    if not dtext then return nil, 'the donor source does not reach the donor span' end
    local dlines = as_lines(dtext)
    -- (each line's byte offset in the donor text: a span becomes [s, e) offsets, so a multi-line one splices like any)
    local lstart, acc = {}, 0
    for k, l in ipairs(dlines) do lstart[k] = acc; acc = acc + #l + 1 end
    local function offset(line, col)
        local l = line - dsl
        if l < 0 or l > del - dsl or not dlines[l + 1] then return nil end
        local c = col - ((line == dsl) and dsc or 0)
        if c < 0 or c > #dlines[l + 1] then return nil end
        return lstart[l + 1] + c
    end
    for _, r in ipairs(reps) do
        r.s, r.e = offset(at.sl(r.at), at.sc(r.at)), offset(at.el(r.at), at.ec(r.at))
        if not (r.s and r.e) or r.e < r.s then
            return nil, 'a hole lies outside its own donor', { key = r.key }
        end
    end
    -- ★ RIGHTMOST-FIRST, AND THE REASON IS WORTH KEEPING: two replacements on one
    -- line applied left to right have the first shift the second's columns and
    -- corrupt it. `txn.edit_file` carries the same rule and the same comment; this
    -- is a deliberate second, small splicer rather than a reuse, because
    -- `edit_file` splits with `vim.split` (this module is plain Lua, and the
    -- headless index flows load it) and assumes single-line reps without saying
    -- so. The oracle below verifies this one far past that.
    table.sort(reps, function (a, b)
        if a.s ~= b.s then return a.s > b.s end
        return a.e > b.e
    end)
    local out = dtext
    local floor -- (the previous splice's start: spans that overlap after the subsumption pruning cannot both be written)
    for _, r in ipairs(reps) do
        if floor and r.e > floor then return nil, 'two hole spans overlap', { key = r.key } end
        out = out:sub(1, r.s) .. r.to .. out:sub(r.e + 1)
        floor = r.s
    end
    local detail = { subsumed = subsumed, verified = false }

    -- ★★★ THE BRACKET BUG, AND WHY VERIFICATION IS NOT OPTIONAL POLISH.
    -- Substituting into the donor's text buys the surface OUTSIDE the holes for
    -- free — indentation, quote style, trailing comma — because the donor IS the
    -- surrounding style. It buys NOTHING about surface the IR erased INSIDE a
    -- hole, and there is at least one such erasure in every language here.
    -- MEASURED on our own tree: `{ start = {...}, ['end'] = {...} }` — a
    -- BRACKETED key beside an unbracketed one, because `end` is a lua keyword.
    -- The IR records both as a `lit` str key, so they anti-unify as ONE shape
    -- with ONE hole, `match` says ok, and the render substitutes `start` -> 'end'
    -- to produce
    --       'end' = { line = 9 }
    -- which is not valid Lua at all. The brackets belong to neither span. 63 of
    -- 1184 renders on our own tree (5.3%) were this, and EVERY ONE of them looked
    -- perfectly well-formed as a string.
    --
    -- ★★ THE FIX IS NOT A BRACKET RULE. Special-casing lua keys would leave the
    -- same class open in every other language and in every other erasure. Emit,
    -- REPARSE, and require the result to fit the template it was built from —
    -- which is `M.match` applied to the render's own output, so step C is
    -- verified by step B. Holes come back keyed by the DONOR's spans (the left
    -- side of `anti_unify` is always the donor), so a fresh parse in snippet
    -- coordinates compares correctly. This is the round-trip oracle the
    -- transliteration arc already relies on, and it needs no calibration: the two
    -- sides share the walk and nothing else.
    if opts.verify then
        local ok, ir = pcall(opts.verify, out)
        if not ok or not ir then
            return nil, 'the rendered member did not reparse — the substitution '
                .. 'produced text the grammar does not accept', { rendered = out }
        end
        local back = M.match(tmpl, ir)
        if not back.ok then
            return nil, 'the rendered member reparsed to a DIFFERENT shape than '
                .. 'the template it was built from', { rendered = out, refusal = back.refusal }
        end
        detail.verified = true
    end
    return out, nil, detail
end

--- Census the divergences the current hole taxonomy cannot name.
--- Scans NEAR-clone pairs beyond `below` (default: the shipped max_dist, so the
--- population is exactly what the tool declines to report today) and classifies
--- every divergence that is neither a value hole, nor a homogeneous repetition,
--- nor a bounded nesting.
---@param store table
---@param opts table|nil { max_dist = 32, below = 2, min_rows = nil, witnesses = true }
---@return table { features, kindpairs, witnesses, pairs_scanned, divergences }
-- THE THREE FEATURES THAT ARE REFACTORING RELATIONS, not structural variants
-- (CART-0732's headline). Each names a NAMING BOUNDARY THAT MOVED:
--   leaf-vs-tree   a bare name facing the expression it stands for — EXTRACT LOCAL
--   call-vs-expr   a call facing what it computes    — EXTRACT / INLINE A CALL
--   containment    one side literally inside the other — AN ADDED GUARD
-- ⚠ EACH IS A PROXY AT CENSUS GRADE AND MUST NOT BE READ AS A CONFIRMED
-- REFACTORING. dc_term ALPHA-COLLAPSES a local to one symbol; it does not substitute the
-- name's binding, so `leaf-vs-tree` says "a leaf faces a tree", not "this leaf
-- IS that tree". Confirming it needs the local's assignment row, which the
-- rollup below does not look up. Kept honest by name: these are CANDIDATES.
-- ★★ `arity(appended)` JOINS THEM AND BARE `arity` DOES NOT, WHICH IS THE
-- OPPOSITE OF HOW THIS WAS FIRST BUILT (CART-0742 item 4). Add-parameter is a
-- refactoring; "the same function called with a different number of arguments"
-- is not, and the witnesses settle it. The strong form:
--     assertScoresEquals(a, b)  ⇄  assertScoresEquals(a, b, delta)     x95
-- The weak form, on the same corpus:
--     arena.allocate(n * Integer.BYTES)  ⇄  arena.allocate(ADDRESS.byteSize() * k, …)
-- — same callee, one more argument, and NOTHING in common. That is an overload
-- or a varargs call, not a refactoring half-applied, and putting it here would
-- inflate `explained` with pairs no refactoring relates. THAT IS EXACTLY THE
-- `call-vs-expr` ERROR ONE ITEM EARLIER: a feature whose population was half
-- something else, promoted on its name rather than on its witnesses.
-- MEASURED: the strong form is 36% of the class on java, 4% on C++, 0% on php.
-- The `side` rule below needs no case for either — its generic branch picks the
-- SHORTER canon, which for an arity divergence is the side with fewer arguments.
local DC_RELATION = { ['leaf-vs-tree'] = true, ['call-vs-expr'] = true,
                      ['containment'] = true, ['arity(appended)'] = true }

function M.divergence_census(store, opts)
    local max_dist = (opts and opts.max_dist) or 32
    local below = (opts and opts.below) or 2
    -- forwarded so a caller can widen the population; M.near's default (6) is
    -- tuned for reporting, and a census may legitimately want a smaller floor
    local min_rows = opts and opts.min_rows
    local want_wit = not (opts and opts.witnesses == false)
    -- PER-PAIR ROLLUP (opt-in). The feature counts answer "which divergence
    -- classes exist"; they cannot answer "which PAIRS are fully explained by a
    -- refactoring relation", which is the actionable question and a different
    -- accumulator over the same walk. Off by default so the census's own
    -- numbers are untouched.
    local want_pairs = opts and opts.by_pair
    -- SIGNATURE COUNTS (rides the pair rollup). ★ THE PAIR IS THE WRONG UNIT
    -- FOR "ONE THING DONE TWO WAYS": the same disagreement recurs across many
    -- pairs — `Float.BYTES` facing a bare literal, `x.size()` facing a constant
    -- — and counted per pair it reads as a handful of unrelated rows. Counted
    -- per SIGNATURE it is one finding with N sites, which is the form a reader
    -- diving into an unfamiliar codebase can act on.
    local sigs = {}
    local features, kindpairs, witnesses, bypair = {}, {}, {}, {}
    local cur -- the pair being walked, when want_pairs
    local ndiv, npairs = 0, 0
    local function bump(t, k) t[k] = (t[k] or 0) + 1 end

    local function record(x, y, la, lb)
        ndiv = ndiv + 1
        local kx = x and x.k or 'NIL'
        local ky = y and y.k or 'NIL'
        local a, b = kx, ky
        if a > b then a, b = b, a end
        bump(kindpairs, a .. ' | ' .. b)
        -- the feature vocabulary now lives in `dc_features` — CART-0766 step B
        -- needed the same classification for a refusal, and one definition read
        -- twice beats two definitions drifting apart
        local f = dc_features(x, y, la, lb)
        for _, n in ipairs(f) do bump(features, n) end
        if cur then
            cur.div = cur.div + 1
            -- ★ EVERY DIVERGENCE GETS A SIGNATURE, not just the tagged ones.
            -- The first cut of this recorded only relation-tagged rows — 3623
            -- of 16198 on libs — which silently excluded `(no feature)`, the
            -- LARGEST class (52.8%) and the one nothing has ever looked at. A
            -- census that samples only what the taxonomy can already name
            -- cannot tell you what the taxonomy is missing.
            if x and y then
                local ca = dc_show(x, la)
                local cb = dc_show(y, lb)
                local s1, s2 = ca, cb
                if s1 > s2 then s1, s2 = s2, s1 end
                local key = s1 .. '  ⇄  ' .. s2
                local e = sigs[key]
                if not e then
                    e = { n = 0, where = {}, owners = {}, nowners = 0, tag = table.concat(f, '+') }
                    sigs[key] = e
                end
                e.n = e.n + 1
                -- ★ DISTINCT OWNERS, not sites. A disagreement spanning eight
                -- classes says something a codebase-wide; eight sites inside one
                -- function is a local habit. Ranking by count conflates them.
                for _, nm in ipairs({ cur.an, cur.bn }) do
                    local ow = tostring(nm):match('^(.*)::[^:]+$') or tostring(nm)
                    if not e.owners[ow] then e.owners[ow] = true; e.nowners = e.nowners + 1 end
                end
                if #e.where < 4 then
                    e.where[#e.where + 1] = (cur.an or '?') .. ' / ' .. (cur.bn or '?')
                end
            end
            local rel = false
            for _, n in ipairs(f) do
                if DC_RELATION[n] then
                    rel = true
                    bump(cur.tags, n)
                    -- WHICH SIDE HOLDS THE SHORTER FORM: for a leaf-vs-tree it
                    -- is the side that is a leaf, for call-vs-expr the side
                    -- that IS the call, for containment the side CONTAINED.
                    -- A pair pulling both ways is a murkier story than one
                    -- refactoring half-applied, and says so.
                    local side
                    if n == 'leaf-vs-tree' then
                        side = #dc_kids(x) == 0 and 'a' or 'b'
                    elseif n == 'call-vs-expr' then
                        side = kx == 'call' and 'a' or 'b'
                    else
                        -- the SMALLER side, by node count (it read the length of rcanon's string)
                        side = dc_size(x) <= dc_size(y) and 'a' or 'b'
                    end
                    if cur.dir == nil then cur.dir = side
                    elseif cur.dir ~= side then cur.dir = 'both' end
                end
            end
            if rel then
                cur.explained = cur.explained + 1
                -- ONE WITNESS PER PAIR, the canon of both sides. A pair-level
                -- verdict nobody can hand-read is the census's own mistake one
                -- level up: the tags are proxies and only the text says whether
                -- the proxy is right here.
                if not cur.wit then
                    cur.wit = { a = dc_show(x, la), b = dc_show(y, lb) }
                end
            end
        end
        if want_wit then
            local tag = table.concat(f, '+')
            if not witnesses[tag] and x and y then
                witnesses[tag] = { a = dc_show(x, la), b = dc_show(y, lb) }
            end
        end
    end

    local function walk(x, y, la, lb)
        if x == nil and y == nil then return end
        if x == nil or y == nil then record(x, y, la, lb); return end
        local lx, ly = dc_list(x), dc_list(y)
        if x.k == y.k and lx and ly and #lx ~= #ly then
            -- a list-length divergence IS a repetition hole when the elements are
            -- one template; only the heterogeneous case is unnamed
            if not dc_homogeneous(#lx > #ly and lx or ly, la, lb) then record(x, y, la, lb) end
            local n = math.min(#lx, #ly)
            for i = 1, n do walk(lx[i], ly[i], la, lb) end
            return
        end
        if x.k ~= y.k then
            if not (dc_wraps(x, y, la, lb) or dc_wraps(y, x, lb, la)) then record(x, y, la, lb) end
            return
        end
        local kx, ky = dc_kids(x), dc_kids(y)
        if #kx ~= #ky then record(x, y, la, lb); return end
        for i = 1, #kx do walk(kx[i], ky[i], la, lb) end
    end

    -- ⚠ THE RAW `p.a.locals`, DELIBERATELY, NOT `with_binders`'. This census reports a
    -- NUMBER that is compared against the prototype's own run, so widening the locals it
    -- reads would move a comparison rather than fix a verdict — the same reason
    -- `analyze_pair` leaves `structs` ungrouped. Two loop binders facing each other are
    -- therefore still counted here as a divergence; that is a known overcount with its
    -- own before/after to run, filed rather than folded into this change.
    for _, p in ipairs(M.near(store, { max_dist = max_dist, min_rows = min_rows })) do
        if p.dist > below then
            npairs = npairs + 1
            if want_pairs then
                cur = { a = p.a.id, b = p.b.id, an = p.a.name, bn = p.b.name,
                    dist = p.dist, div = 0, explained = 0, tags = {} }
            end
            for _, o in ipairs(p.ops) do
                if o.op == 'sub' then
                    local r1, r2 = p.a.exprs[o.i], p.b.exprs[o.j]
                    if r1 and r2 then
                        for _, side in ipairs({ 'lhs', 'rhs' }) do
                            local l1, l2 = r1[side] or {}, r2[side] or {}
                            local n = math.min(#l1, #l2)
                            -- a ROW's lhs/rhs length mismatch is repetition at
                            -- STATEMENT level (anti_unify_row records it as a bare
                            -- struct hole, which is why it was invisible)
                            if #l1 ~= #l2
                                and not dc_homogeneous(#l1 > #l2 and l1 or l2, p.a.locals, p.b.locals) then
                                record(l1[n + 1] or l2[n + 1], nil, p.a.locals, p.b.locals)
                            end
                            for i = 1, n do walk(l1[i], l2[i], p.a.locals, p.b.locals) end
                        end
                        if r1.cond or r2.cond then walk(r1.cond, r2.cond, p.a.locals, p.b.locals) end
                    end
                end
            end
            if cur then
                -- A ZERO-DIVERGENCE PAIR IS NOT A FINDING, it is an exact
                -- template clone the clone lint already owns; including it here
                -- would double-report. Only pairs that DIVERGED and whose every
                -- divergence carries a relation tag are candidates.
                if cur.div > 0 then bypair[#bypair + 1] = cur end
                cur = nil
            end
        end
    end
    table.sort(bypair, function (m, n)
        if m.explained ~= n.explained then return m.explained > n.explained end
        return (m.a or '') < (n.a or '')
    end)
    return { features = features, kindpairs = kindpairs, witnesses = witnesses,
        pairs_scanned = npairs, divergences = ndiv,
        by_pair = want_pairs and bypair or nil,
        sigs = want_pairs and sigs or nil }
end

---@param store table
---@param opts table|nil  { max_bucket = 5, min_other = 2 }
function M.row_drift(store, opts)
    local max_bucket = (opts and opts.max_bucket) or 5
    local min_other = (opts and opts.min_other) or 2
    local consts = require('cartograph.constfold').literal_index(store)
    local buckets = {}
    local idscope = require('cartograph.algebra').load().id_scope() -- one scope per run: buckets compare across rows
    for _, f in ipairs(collect_fns(store)) do
        local cd = consts[f.file]
        for _, rw in ipairs(f.rows) do
            if rw.expr then
                local bk = blank_keys(rw.expr, f.locals, cd, idscope)
                local nleaf = #bk.leaves
                -- a statement whose ONLY content is the varying leaf is not evidence
                if nleaf - 1 >= min_other then
                    for i = 1, nleaf do
                        -- ★ ONLY CANDIDATE POSITIONS GET A KEY. A finding needs a literal
                        -- on one side and a read of a KNOWN module constant on the other,
                        -- so any other leaf can never contribute and keying it is pure
                        -- waste. This is not a heuristic — it drops positions that are
                        -- unreachable by construction. Keying every leaf instead cost
                        -- 5.2 GB and had not finished 50 WoW addons after two minutes;
                        -- the work is O(rows x leaves) STRINGS held at once.
                        local lf = bk.leaves[i]
                        if lf.kind == 'lit' or const_read(lf.node, cd) ~= nil then
                            -- (the blank's POSITION is in the term itself, so no ordinal rides on the key)
                            local b = bk.key(i)
                            buckets[b] = buckets[b] or {}
                            table.insert(buckets[b], { hit = { kind = lf.kind, node = lf.node }, file = f.file,
                                line = rw.l, fn = f.name })
                        end
                    end
                end
            end
        end
    end
    local out = {}
    for _, rows in pairs(buckets) do
        -- a bucket collecting many sites is a language IDIOM, not a copied statement
        if #rows >= 2 and #rows <= max_bucket then
            local lits, reads = {}, {}
            for _, r in ipairs(rows) do
                if r.hit.kind == 'lit' then lits[#lits + 1] = r else reads[#reads + 1] = r end
            end
            for _, lr in ipairs(lits) do
                local known, lv = expr.eval(lr.hit.node)
                for _, rr in ipairs(reads) do
                    local nm, cv = const_read(rr.hit.node, consts[rr.file])
                    -- ★ THE GATE: the literal must BE the constant's value
                    if known and cv ~= nil and cv == lv then
                        out[#out + 1] = { name = nm, value = cv, lit_file = lr.file,
                            lit_line = lr.line, lit_fn = lr.fn,
                            sites = { { file = rr.file, line = rr.line, fn = rr.fn } } }
                        break
                    end
                end
            end
        end
    end
    table.sort(out, function (a, b)
        if a.lit_file ~= b.lit_file then return a.lit_file < b.lit_file end
        return (a.lit_line or 0) < (b.lit_line or 0)
    end)
    return out
end

--- Human-readable report lines for M.row_drift findings.
function M.row_drift_report(found)
    if #found == 0 then return { 'row-drift: none' } end
    local L = { ('row-drift — %d literal(s) that duplicate a module constant'):format(#found),
        '(the same statement is written elsewhere using the NAME, and this literal IS',
        ' that name\'s value — so the constant exists and this site bypasses it)', '' }
    for _, d in ipairs(found) do
        L[#L + 1] = ('■ %s:%d  in %s'):format(d.lit_file, d.lit_line or 0, d.lit_fn or '?')
        L[#L + 1] = ('    hardcodes %s, which is `%s`'):format(tostring(d.value), d.name)
        for _, s in ipairs(d.sites) do
            L[#L + 1] = ('    the same statement uses the name at %s:%d  in %s')
                :format(s.file, s.line or 0, s.fn or '?')
        end
    end
    return L
end

--- Human-readable report lines for M.exact groups.
function M.report(groups)
    if #groups == 0 then return { 'exact-structural clones: none' } end
    local total = 0
    for _, g in ipairs(groups) do total = total + #g - 1 end
    local L = { ('exact-structural clones — %d group(s), %d redundant definition(s)')
        :format(#groups, total),
        '(alpha-invariant on locals; callees/globals/literals kept — a real clone, not a literal match)', '' }
    for _, g in ipairs(groups) do
        L[#L + 1] = ('■ %d copies, ~%d stmts each:'):format(#g, g.nrows)
        for _, m in ipairs(g) do
            L[#L + 1] = ('    %s  %s:%d'):format(m.name, m.file, m.line or 0)
        end
    end
    return L
end

--- Clone findings as an IN-BUFFER diagnostic list (the interactive surface, [[cartograph-
--- interactive-analysis]]): each finding lands ON the code it concerns, and — crucially —
--- a value-hole finding sits at the hole's exact column (the expr-IR leaf range), so
--- `]d`/`[d` and the quickfix jump straight to the substitution site. Findings are
--- { file (rel), line (1-based), col?, severity, message } — the caller resolves abs.
--- Covers EXACT clones (a merge target) and NEAR-clone functions + their holes (an
--- extract-helper target). Block clones are omitted (function/hole findings are the
--- actionable ones; blocks stay a report). Rides the generation-cached index.
function M.findings(store, opts)
    local out = {}
    -- exact clones: one info finding per member (the whole group is mergeable)
    for _, g in ipairs(M.exact(store, opts)) do
        local names = {}
        for _, m in ipairs(g) do names[#names + 1] = m.name end
        local label = table.concat(names, ', ')
        for _, m in ipairs(g) do
            out[#out + 1] = { file = m.file, line = m.line, severity = 'info',
                message = ('exact clone (%d copies: %s) — :CartographMerge folds them')
                    :format(#g, label) }
        end
    end
    -- near clones: a function-level finding per endpoint, plus a hole finding at each
    -- value-hole's leaf column (the jump target for the extract-helper rewrite)
    for _, p in ipairs(M.near(store, opts)) do
        local a = M.analyze_pair(p)
        local sev = (a.kind == 'value' or a.kind == 'exact') and 'info' or 'hint'
        local action = a.kind == 'structural' and 'extract by hand' or ':CartographExtractHelper'
        for _, s in ipairs({ { f = p.a, other = p.b.name }, { f = p.b, other = p.a.name } }) do
            out[#out + 1] = { file = s.f.file, line = s.f.lines[1] or 0, severity = sev,
                message = ('near-clone of %s — %s, %d edit(s) · %s')
                    :format(s.other, a.kind, p.dist, action) }
        end
        if a.kind == 'value' then
            for _, h in ipairs(a.holes) do
                -- ★ THE PRICE RIDES ALONG (CART-0964, the third surface). A hole that
                -- is an import path or a member of one costs the resolver a fact when
                -- it is passed as a VALUE, and this message is read exactly where the
                -- reader is deciding how to pass it. The analysis has carried
                -- `literal_dep` since CART-0876; two of the three surfaces dropped it.
                local price = h.literal_dep
                    and (' ★ PRICED: %s — pass it as a FUNCTION and it costs nothing')
                        :format(h.literal_dep) or ''
                if h.at_a then
                    out[#out + 1] = { file = p.a.file, line = at.sl(h.at_a) + 1,
                        col = at.sc(h.at_a) + 1, severity = 'hint',
                        message = ('clone hole (%s): %s ⇄ %s — a parameter of the shared helper%s')
                            :format(h.kind, tostring(h.a), tostring(h.b), price) }
                end
                if h.at_b then
                    out[#out + 1] = { file = p.b.file, line = at.sl(h.at_b) + 1,
                        col = at.sc(h.at_b) + 1, severity = 'hint',
                        message = ('clone hole (%s): %s ⇄ %s — a parameter of the shared helper%s')
                            :format(h.kind, tostring(h.b), tostring(h.a), price) }
                end
            end
        end
    end
    return out
end

--- ★★★ NEAR-CLONE FAMILIES: partition each connected component of the near-graph
--- into families by DESCRIPTION LENGTH, through the proven algebra (CART-0888).
---
--- WHY THIS EXISTS. `near` returns PAIRS and `extract_proposal` derives ONE
--- helper per pair, so a component of N near-clones yields up to C(N,2) helper
--- proposals for what is often ONE family -- and they disagree with each other,
--- measured at 84% of wow's examined components. A family is the unit a human
--- would actually extract; a pair is an artifact of how the index finds them.
---
--- ★★ A COMPONENT IS NOT AUTOMATICALLY A FAMILY, AND THE CHEAP TEST FOR THAT IS
--- WRONG. The obvious proxy -- "is the component a clique in the near-graph" --
--- calls 87% of wow's components CHAINS and would split them. MEASURED, that
--- proxy OVER-SPLITS: on factorio all 8 components partition into ONE family
--- with 57-94 shared fixed nodes and 1-3 holes, chains included. The chain-ness
--- is an artifact of `near`'s OWN admission filter (two members 3 row-edits
--- apart are refused at max_dist=2) and says nothing about whether they are one
--- family. So the split is decided by MDL, never by graph shape.
---
--- ★★ AND MDL NEEDS AN ADMISSIBILITY FLOOR, which the algebra supplies as
--- `min_fixed`: without it, unrelated instances are "one family" under a bare
--- hole because that pays one family cost instead of N. ⚠ THE RETRACTION LAW
--- CANNOT SUBSTITUTE -- a bare-hole template retracts to every instance
--- trivially, which is how a guard meant to catch exactly this sat DEAD and
--- never fired (CART-0888).
---
--- ★★★ THE PROXY IS MEASURED, NOT ARGUED (wow, 152 components):
---       cliques 20, chains 132
---       CHAIN and ONE family      93   <- the proxy would split all of these
---       CHAIN and split           39   <- it agrees, but cannot say INTO WHAT
---       clique and ONE family     19
---       clique and split           1
---   ⇒ the clique proxy agrees with MDL on 58 of 152 = 38.2%. It is not a cheap
---   approximation of this answer; it is a different answer. And MDL is not a
---   no-op either: it SPLITS 40 of 152 (26%), so the component is neither
---   automatically one family nor reliably several.
---
--- COST, measured, and it is the reason this can be a verb at all: `generalize`
--- is ~0.001 s typical / 0.112 s worst (a simultaneous descent), and greedy
--- `partition` 0.032 s at n=8, agreeing with the brute-force optimum on 8 of 8.
--- ⚠ NOT to be confused with `vertical`'s 0.2-12 s alignment DP; they are
--- different complexity classes, and citing one for the other is what made this
--- look unaffordable before it was timed.
---
--- ⚠ BUT THE GREEDY IS O(n^3) IN THE COMPONENT, AND THAT IS THE REAL BOUND:
--- on wow the worst single component cost 15.8 s and all 152 cost 111 s total.
--- THIS IS A BATCH VERB, NOT AN INTERACTIVE ONE. `max_family` (default 40) is
--- what keeps it bounded, and components skipped by it are COUNTED in the
--- result rather than silently dropped -- wow's largest is 28, so the default
--- skips nothing there and the figure above is the whole population.
---
--- @return table|nil result, string|nil why
--- result = { families = { { members, template, values, dl, fixed, holes,
---            origin, via } }, components, examined, skipped, population }
function M.families(store, opts)
    opts = opts or {}
    local alg = require 'cartograph.algebra'
    local A, why = alg.load()
    -- ⚠ REFUSE BY NAME, NEVER FALL BACK TO THE CLIQUE PROXY. It over-splits, so
    -- a silent degrade would hand back MORE families that look like a finer
    -- answer. Absence renders as a plausible positive unless it is said aloud.
    if not A then return nil, 'algebra unavailable: ' .. tostring(why) end

    local maxn = opts.max_family or 40
    local pairs_ = M.near(store, opts)

    local up, rec = {}, {}
    local function find(x) while up[x] and up[x] ~= x do x = up[x] end return x end
    for _, p in ipairs(pairs_) do
        rec[p.a.id], rec[p.b.id] = p.a, p.b
        up[p.a.id] = up[p.a.id] or p.a.id
        up[p.b.id] = up[p.b.id] or p.b.id
        local ra, rb = find(p.a.id), find(p.b.id)
        if ra ~= rb then up[ra] = rb end
    end
    local comp = {}
    for id in pairs(up) do
        local r = find(id)
        comp[r] = comp[r] or {}
        comp[r][#comp[r] + 1] = id
    end

    local out, ncomp, examined, skipped = {}, 0, 0, 0
    local roots = {}
    for r in pairs(comp) do roots[#roots + 1] = r end
    table.sort(roots)                       -- ★ determinism: `pairs` order is not stable
    for _, r in ipairs(roots) do
        local ids = comp[r]
        ncomp = ncomp + 1
        if #ids < 2 then                    -- nothing to partition
        elseif #ids > maxn then
            skipped = skipped + 1           -- counted, never silently dropped
        else
            table.sort(ids)
            local terms = {}
            for i, id in ipairs(ids) do terms[i] = alg.fn_term(rec[id]) end
            local okp, part = pcall(A.partition, terms, opts.partition)
            if okp and part then
                examined = examined + 1
                for _, f in ipairs(part.families) do
                    local members = {}
                    for _, k in ipairs(f.members) do members[#members + 1] = rec[ids[k]] end
                    local nh = 0
                    for _ in pairs(f.template.holes or {}) do nh = nh + 1 end
                    out[#out + 1] = {
                        members = members, template = f.template, values = f.values,
                        -- (the generalizer's env, ONE PER FAMILY — never merged across families, CART-1606: a template that
                        -- claims a repetition names its unit `@h1.elem` there; without it the family cannot instantiate,
                        -- match or classify its own members, CART-1618)
                        env = f.env,
                        dl = f.dl, holes = nh,
                        fixed = alg.fixed_nodes(f.template.body),
                        collapsed = alg.is_collapsed(f.template),
                        -- ⚠ THESE ARE NOT GRAPH RECORDS, so `validate.check` never
                        -- sees them and these two fields are DESCRIPTIVE here, not
                        -- enforced. They use the registered vocabulary on purpose:
                        -- if a family ever becomes a node, the contract already
                        -- matches instead of being retrofitted.
                        origin = 'derived', via = 'algebra.partition',
                    }
                end
            end
        end
    end
    return {
        families = out, components = ncomp, examined = examined, skipped = skipped,
        -- ★ THE POPULATION RIDES WITH THE ANSWER. Every count here inherits
        -- `near`'s admission filter AND the MDL constants; a family count without
        -- them is not a property of the corpus.
        population = {
            max_dist = opts.max_dist or 2, min_rows = opts.min_rows or 6,
            min_shared = opts.min_shared or 2, max_family = maxn,
            min_fixed = (opts.partition and opts.partition.min_fixed) or 1,
            family_cost = (opts.partition and opts.partition.family_cost) or 1,
        },
    }
end

--- ★ THE FOCUSED QUERY: the family containing ONE function, without partitioning
--- the whole store. `families` is a BATCH verb (9 s on factorio, minutes on wow
--- -- it partitions every component); an interactive command cannot pay that to
--- answer a question about one function. `near_of` enumerates just one
--- function's candidate partners over the generation-cached index, so growing
--- the focus's component by BFS over it costs a handful of those instead.
---
--- ⚠ THE BFS IS BOUNDED AND SAYS SO. `max_family` stops the growth; a component
--- larger than that returns `nil` with a reason rather than a family built from
--- an arbitrary prefix of it -- a truncated component would partition into
--- confident, wrong families.
---
--- @return table|nil family, string|nil why
function M.family_of(store, fn_id, opts)
    opts = opts or {}
    local alg = require 'cartograph.algebra'
    local A, why = alg.load()
    if not A then return nil, 'algebra unavailable: ' .. tostring(why) end

    local maxn = opts.max_family or 40
    local seen, order, queue = { [fn_id] = true }, {}, { fn_id }
    local rec = {}
    while #queue > 0 do
        local id = table.remove(queue, 1)
        order[#order + 1] = id
        for _, p in ipairs(M.near_of(store, id, opts)) do
            for _, side in ipairs({ p.a, p.b }) do
                rec[side.id] = rec[side.id] or side
                if not seen[side.id] then
                    seen[side.id] = true
                    queue[#queue + 1] = side.id
                    if #order + #queue > maxn then
                        return nil, ('component larger than max_family=%d'):format(maxn)
                    end
                end
            end
        end
    end
    if #order < 2 then return nil, 'no near-clone within the admission filter' end

    table.sort(order)                    -- ★ determinism, as in `families`
    local terms = {}
    for i, id in ipairs(order) do terms[i] = alg.fn_term(rec[id]) end
    local okp, part = pcall(A.partition, terms, opts.partition)
    if not okp or not part then return nil, 'partition failed: ' .. tostring(part) end

    for _, f in ipairs(part.families) do
        for _, k in ipairs(f.members) do
            if order[k] == fn_id then
                local members, values = {}, {}
                for j, mk in ipairs(f.members) do
                    members[j] = rec[order[mk]]; values[j] = f.values[mk]
                end
                local nh = 0
                for _ in pairs(f.template.holes or {}) do nh = nh + 1 end
                return { members = members, template = f.template, values = values, env = f.env, -- (CART-1618)
                    dl = f.dl, holes = nh,
                    fixed = alg.fixed_nodes(f.template.body),
                    collapsed = alg.is_collapsed(f.template),
                    origin = 'derived', via = 'algebra.partition' }
            end
        end
    end
    return nil, 'the focused function landed in no family'
end

--- EVERY occurrence of every hole, as the DONOR's own subterm at that position.
---
--- ★★★ A HOLE IS NOT A POSITION, AND READING `values[i][h]` AS ONE SHIPS A
--- SILENTLY WRONG HELPER. `values` holds ONE value per hole per member -- the
--- thing the members disagree on -- but the template body may mention that hole
--- SEVERAL TIMES. MEASURED on our own lua tree before this existed: 8 of 25
--- holes (32%) occur more than once, up to 4 times, across 5 of 14 families
--- (36%). The witness was `ansible.lua`'s `map_of`/`seq_of`: two functions
--- differing in FOUR positions, a template with TWO holes, and a render that
--- parameterized the first `if` and left `'block_mapping'` HARD-CODED inside the
--- loop -- a helper that returns the wrong node for half its callers and looks
--- perfectly reasonable.
---
--- So the spans come from walking the template ALONGSIDE the donor's own term,
--- which is what `values_at` does in the prototype: wherever the template has a
--- hole, the donor's subterm at that position is what occupies it, and it
--- carries the span. Arity or kind disagreeing means the donor is not an
--- instance of this template, which is a refusal and never a partial answer.
---
--- ★ AND THAT IS WHERE THE HEDGE FAMILIES GO. MEASURED on our own tree after the
--- co-walk landed: 9 families render and 5 refuse -- 3 on arity, 1 on shape, 1
--- on a repetition hole. A REPETITION hole stands for a VARIABLE number of kids,
--- so a template carrying one does not align positionally with any single
--- instance, and its SIBLINGS then read as an arity disagreement. This is the
--- same boundary the prototype states for `transplant` ("transplant over a hedge
--- family waits on classify over repetition holes"), reached from the other
--- side: positional substitution and hedge structure are what does not compose.
--- It is a refusal here rather than a mis-cut.
---@return table|nil sites  { [hole] = { term, ... } }
---@return string|nil why
--- ★ A REPETITION HOLE'S RUN, AS ONE SITE (CART-1155, the user's ruling: "carry statement span and parent on the adapter's
--- row terms"). Among a list's template kids exactly ONE repetition hole aligns the instance's kids as head (front, pairwise)
--- + tail (back, pairwise) + the RUN between, which is the hole's site: a span-only `seq` (no kids, so no extent is ever
--- re-derived from the run's leaves — `log("step", 1)` hulls to `log` .. `1`, missing the `)`). The span is sound only
--- for WHOLE SIBLING STATEMENTS OF ONE BLOCK: row terms carry their statement's span (`at`) and parent row (`parent`,
--- an index into the same flattened row list) and region (`pol`), so a run of rows a..b is accepted when row a's parent
--- P and region parent every run row or a run row does (a nested statement inside a run statement), and the row after the
--- run is not inside it;
--- its span runs from row a's start to the furthest end in the run. Refused, named: a run that crosses a nesting
--- boundary; a run whose rows carry no span; a run of non-row kids (expression lists: not this ruling's). An EMPTY run
--- keeps today's refusal — its policy (refuse vs insert after the preceding sibling) is UNDECIDED.
--- ★ AN EMPTY RUN IS A DECISION, NOT A REFUSAL (the user's ruling, 2026-12-05 14:04: "emit the candidate insertion
--- positions (preceding sibling, following sibling, block start, where other members place the run) as reviewable nodes
--- with their evidence; the decider picks, even when there is only one"). With no ANCHOR chosen for the hole, an empty
--- run answers its candidates — each a zero-width position in this member with the rows that justify it — and the
--- caller turns them into decisions. An anchor names how EVERY member's run is cut, so the separator travels with the
--- run on the anchored side and an insertion lands with its layout:
---   after-preceding   the run hangs after the statement before it: [preceding's end .. run's end]
---   before-following  the run stands before the statement after it: [run's start .. following's start]
---   block-start       the run opens its block (a member whose run does not is refused): [run's start .. following's start]
local REP_EMPTY = 'an empty repetition run: the decider picks its insertion position (CART-1155)'
local ANCHORS = { ['after-preceding'] = true, ['before-following'] = true, ['block-start'] = true }
local function zero(line, char) return { start = { line = line, char = char }, ['end'] = { line = line, char = char } } end
local function row_info(r, idx)
    return r and { row = idx, line = r.at and (at.sl(r.at) + 1) or nil, parent = r.parent, pol = r.pol } or nil
end
local function run_site(ik, a, b, base, anchor)
    local prev, nxt = ik[a - 1], ik[b + 1]
    if prev and not (prev.k == 'row' and prev.at) then prev = nil end
    if nxt and not (nxt.k == 'row' and nxt.at) then nxt = nil end
    if b < a then
        -- the block the gap sits in: the following statement's region (its first statement is the block's start)
        local first
        if nxt then
            for x = 1, #ik do
                local r = ik[x]
                if r.k == 'row' and r.at and r.parent == nxt.parent and r.pol == nxt.pol then first = r; break end
            end
        end
        local pos = {
            ['after-preceding'] = prev and zero(at.el(prev.at), at.ec(prev.at)) or nil,
            ['before-following'] = nxt and zero(at.sl(nxt.at), at.sc(nxt.at)) or nil,
            ['block-start'] = first and zero(at.sl(first.at), at.sc(first.at)) or nil,
        }
        if anchor then
            if not ANCHORS[anchor] then return nil, ('unknown anchor %s'):format(tostring(anchor)) end
            if not pos[anchor] then return nil, ('an empty repetition run has no %s position here'):format(anchor) end
            return { k = 'seq', run = 0, at = pos[anchor], anchor = anchor }
        end
        local ev = { preceding = row_info(prev, base + a - 1), following = row_info(nxt, base + b + 1),
            block_first = row_info(first, nil) }
        local cands = {}
        for _, name in ipairs({ 'after-preceding', 'before-following', 'block-start' }) do
            if pos[name] then cands[#cands + 1] = { anchor = name, at = pos[name], evidence = ev } end
        end
        return nil, REP_EMPTY, cands
    end
    for x = a, b do
        local r = ik[x]
        if not (r and r.k == 'row') then return nil, 'a repetition run of non-statement kids has no single site' end
        if not r.at then return nil, 'a repetition run whose rows carry no statement span has no single site' end
    end
    -- (parents are row indices of the WHOLE function's flattened list; `base` maps the list position to that index)
    -- (the run's own level is a parent AND a region under it: an `if`'s then- and else-rows share the parent, told apart
    -- by pol, so a run straddling `else` must not pass as siblings)
    local P, R = ik[a].parent, ik[a].pol
    local function inrun(pi) return pi and pi >= base + a and pi <= base + b end
    for x = a, b do
        local pi = ik[x].parent
        if not ((pi == P and ik[x].pol == R) or inrun(pi)) then return nil, 'a repetition run crosses a nesting boundary' end
    end
    if ik[b + 1] and inrun(ik[b + 1].parent) then return nil, 'a repetition run crosses a nesting boundary' end
    local s0 = ik[a].at
    local el, ec = at.el(s0), at.ec(s0)
    for x = a + 1, b do
        local e = ik[x].at
        if at.el(e) > el or (at.el(e) == el and at.ec(e) > ec) then el, ec = at.el(e), at.ec(e) end
    end
    -- (where this member places its run, relative to its neighbours: the evidence a family reads for "where other
    -- members place the run")
    local psib = prev ~= nil and prev.parent == P and prev.pol == R
    local nsib = nxt ~= nil and nxt.parent == P and nxt.pol == R
    local rel = { ['after-preceding'] = psib or nil, ['before-following'] = nsib or nil,
        ['block-start'] = (not psib and nsib) or nil }
    local sl, sc = at.sl(s0), at.sc(s0)
    if anchor then
        if not ANCHORS[anchor] then return nil, ('unknown anchor %s'):format(tostring(anchor)) end
        if anchor == 'after-preceding' then
            if not psib then return nil, 'the run has no preceding statement in its block to hang after' end
            sl, sc = at.el(prev.at), at.ec(prev.at)
        else
            if not nsib then return nil, 'the run has no following statement in its block to stand before' end
            if anchor == 'block-start' and psib then return nil, 'the run does not open its block' end
            el, ec = at.sl(nxt.at), at.sc(nxt.at)
        end
    end
    return { k = 'seq', run = b - a + 1, rel = rel, anchor = anchor,
        at = { start = { line = sl, char = sc }, ['end'] = { line = el, char = ec } } }
end

local function hole_sites(tmpl, inst, anchors)
    local sites, cands = {}, nil
    local function walk(t, i)
        if t == nil or i == nil then return 'the donor does not reach the template' end
        if t.k == 'hole' then
            -- a repetition/context hole does not stand for ONE subterm, so there
            -- is no single span to write to -- `render` refuses these one
            -- altitude down for the same reason.
            if t.rep or t.ctx then return 'a repetition or context hole has no single site' end
            sites[t.h] = sites[t.h] or {}
            sites[t.h][#sites[t.h] + 1] = inst and i or i
            return nil
        end
        if t.k ~= i.k then return 'the donor diverges from the template shape' end
        local tk, ik = t.kids or {}, i.kids or {}
        -- (one REPETITION hole among the kids: head + run + tail, CART-1155; two or more stay an arity question)
        local rp, nrep = nil, 0
        for n = 1, #tk do
            local x = tk[n]
            if x and x.k == 'hole' and x.rep and not x.ctx then rp, nrep = rp or n, nrep + 1 end
        end
        if nrep == 1 and #ik >= #tk - 1 then
            local tail = #tk - rp
            for n = 1, rp - 1 do
                local why = walk(tk[n], ik[n])
                if why then return why end
            end
            for n = 1, tail do
                local why = walk(tk[rp + n], ik[#ik - tail + n])
                if why then return why end
            end
            -- (`base`: a kid at list position x is row x of the function only in the function's OWN row list — the
            -- top seq; a run nested deeper has no row index, and run_site refuses it as non-statement kids)
            local h = tk[rp].h
            local site, why, cs = run_site(ik, rp, #ik - tail, 0, anchors and anchors[h])
            if not site then
                if cs then cands = { hole = h, candidates = cs } end
                return why
            end
            sites[h] = sites[h] or {}
            sites[h][#sites[h] + 1] = site
            return nil
        end
        if #tk ~= #ik then return 'the donor and the template disagree on arity' end
        for n = 1, #tk do
            local why = walk(tk[n], ik[n])
            if why then return why end
        end
        return nil
    end
    local why = walk(tmpl, inst)
    if why then return nil, why, cands end
    return sites
end

M._hole_sites = hole_sites -- (the co-walk, for its unit spec: tests/repsite_spec.lua, CART-1155)

--- a family's hole names in the order its PARAMETERS are numbered. Shared with
--- `family_proposal` so `p3` means the same hole in the listing and the text --
--- `pairs` over the hole map really did come out `h5 h4 h2 h1 h3`.
local function sorted_holes(tmpl)
    local hk = {}
    for h in pairs((tmpl and tmpl.holes) or {}) do hk[#hk + 1] = h end
    table.sort(hk, function (x, y)
        local nx, ny = tonumber(x:match('%d+')), tonumber(y:match('%d+'))
        if nx and ny and nx ~= ny then return nx < ny end
        return x < y
    end)
    return hk
end

--- ★★★ ONE HELPER PROPOSAL PER FAMILY, not one per pair (CART-0888, the
--- `generalize` half). `extract_proposal` takes a PAIR and derives a signature
--- from it; over a component of N that yields up to C(N,2) proposals which
--- DISAGREE WITH EACH OTHER (84% of wow's components). A family already carries
--- ONE template and one valuation per member -- `partition` computed both -- so
--- this reads that result rather than generalizing again.
---
--- ★★ THE PER-MEMBER SPANS ARE WHAT MAKE IT ACTIONABLE, and they exist only
--- because a span rides through every arrow untouched (`rebuild` carries
--- non-child fields, `eq` ignores them -- see cartograph.algebra). The TEMPLATE
--- body has no `at` (a generalized root is in no single file); each
--- `values[i][hole]` has the span IN MEMBER i. That is N call sites for one
--- helper, and it is the whole reason the adapter carries `at` at all.
---
--- ⚠⚠ THE ALPHA-COLLAPSE BOUNDARY, AND IT MUST BE SAID OUT LOUD. The adapter
--- maps EVERY local to one symbol (mirroring `anti_unify`'s alpha rule), so a
--- hole whose value is that sentinel says "a local" and NOTHING about WHICH.
--- Reading the source at the hole's span recovers the NAME AT THAT USE -- which
--- is honest and useful -- but two members both showing a local at the same hole
--- MAY BE READING UNRELATED VARIABLES. Binding identity was erased on the way
--- in and no amount of span-reading restores it. So this reports the names it
--- found and claims no relation between them; a caller that wants "the same
--- variable in both" needs a binder pass this path does not have.
---
--- ⚠ `row~` IS THE OTHER SENTINEL: `fn_term` substitutes it for a row the
--- adapter could not build, and `fixed_nodes` counts it like any other node --
--- so a family's `fixed` is inflated by exactly the number of them. Reported,
--- never quietly folded in. (Measured 0 of 30 on factorio; not zero by
--- construction.)
---
--- @return table lines   same string-list contract as `extract_proposal`
function M.family_proposal(fam, store)
    local alg = require 'cartograph.algebra'
    local n = #fam.members

    -- ★ `pairs` over the hole map is UNORDERED -- it really came out `h5 h4 h2
    -- h1 h3` -- and a proposal whose parameters are numbered differently on
    -- every run cannot be diffed or reviewed. Sorted by the NUMERIC suffix, so
    -- h10 follows h9 rather than h1.
    local hk = sorted_holes(fam.template)

    local rt = 0
    local function count_rt(t)
        if t == nil then return end
        if t.k == 'row~' then rt = rt + 1 end
        for _, k in ipairs(t.kids or {}) do count_rt(k) end
    end
    count_rt(fam.template.body)

    local srccache = {}
    --- the SOURCE TEXT at a hole's span in one member — this is what turns the
    --- alpha-collapse sentinel back into a readable name
    local function text_at(m, rng)
        if not rng then return nil end
        local lines = srccache[m.id]
        if lines == nil then
            local nd = store and store.node and store.node(m.id)
            lines = (nd and store.content and store.content(nd)) or false
            srccache[m.id] = lines
        end
        if not lines then return nil end
        local sl, el = at.sl(rng), at.el(rng)
        if sl ~= el then return nil end            -- multi-line: not a token
        local line = lines[sl + 1]
        if not line then return nil end
        return line:sub(at.sc(rng) + 1, at.ec(rng))
    end

    --- a hole's value as the reader should see it: the recovered name where the
    --- term only says "a local", the term's own symbol otherwise
    local function shown(v, m)
        if v == nil then return '(absent)' end
        local txt = text_at(m, v.at)
        local sym = v.n or v.v or v.k
        if type(sym) == 'string' and sym:find('\1local') then
            return txt and (txt .. '  [a local]') or 'a local'
        end
        return txt or tostring(sym)
    end

    -- ⚠ A SINGLETON IS NOT "IDENTICAL COPIES", AND THE FIRST CUT SAID IT WAS.
    -- `partition`'s `family_of` gives a ONE-MEMBER family a template with NO
    -- HOLES by construction (`M.template(M.copy(instance))`), which lands in the
    -- same `#hk == 0` branch as a genuine hole-free family. Reporting "1 copies
    -- are IDENTICAL after alpha-renaming" would be nonsense, and it is exactly
    -- the kind of sentence a reader believes. A singleton means MDL refused to
    -- merge this member with anything -- a finding about the component, not an
    -- extraction.
    if n == 1 then
        local m = fam.members[1]
        return { ('%s (%s:%d) joined NO family — the partition found no'
            .. ' description-length gain in merging it with its near-clones.')
            :format(m.name, m.file, (m.lines or {})[1] or 0) }
    end

    if #hk == 0 then
        -- ★ ZERO HOLES ACROSS TWO OR MORE MEMBERS: nothing varies, so there is no
        -- parameter to lift and the verb is MERGE, not extract-helper.
        --
        -- ⚠⚠ "IDENTICAL" HERE MEANS IDENTICAL AS THE ADAPTER SEES THEM, WHICH IS
        -- WEAKER THAN IDENTICAL. `near` admitted these members at row-distance
        -- 1-2, so their canonical ROW KEYS differ while their TERMS do not --
        -- the term is lossy relative to those keys somewhere (rcanon's, then). The known mechanism
        -- is `expr.children` SKIPPING NIL CHILDREN instead of holding them as
        -- slots (CART-0882): kids (x, nil, z) and (x, z, nil) flatten to the
        -- same (x, z). That is right for a walk and wrong for a position lens.
        -- ⇒ SO THIS POINTS AT MERGE, IT DOES NOT CERTIFY IT. :CartographMerge
        -- does its own equivalence check; this must not be read as having done
        -- one. Measured 46 of 298 families on wow, 0 on factorio.
        local L = { ('%d copies have NO varying part under this analysis — nothing'
            .. ' to parameterize. :CartographMerge is the verb, and it re-checks'
            .. ' equivalence itself; the term model here is coarser than the row'
            .. ' keys that admitted them.'):format(n) }
        for _, m in ipairs(fam.members) do
            L[#L + 1] = ('    %s  %s:%d'):format(m.name, m.file, (m.lines or {})[1] or 0)
        end
        return L
    end

    local L = {
        ('helper extraction proposal — ONE helper for %d copies'):format(n),
        ('  %d shared fixed node(s), %d parameter(s), description length %s')
            :format(alg.fixed_nodes(fam.template.body) - rt, #hk, tostring(fam.dl)),
        '  the copies:',
    }
    for _, m in ipairs(fam.members) do
        L[#L + 1] = ('    %s  %s:%d'):format(m.name, m.file, (m.lines or {})[1] or 0)
    end
    L[#L + 1] = '  parameters (one per hole; each line is one call site):'
    for i, h in ipairs(hk) do
        L[#L + 1] = ('    p%d:'):format(i)
        for k, m in ipairs(fam.members) do
            local v = fam.values[k] and fam.values[k][h]
            local where = ''
            if v and v.at then
                where = ('   at %s:%d:%d'):format(m.file, at.sl(v.at) + 1, at.sc(v.at) + 1)
            end
            L[#L + 1] = ('      %s  =  %s%s'):format(m.name, shown(v, m), where)
        end
    end
    if rt > 0 then
        L[#L + 1] = ('  ⚠ %d statement(s) the extractor cannot rebuild (row~) sit in the'
            .. ' shared body — the helper is NOT complete as shown'):format(rt)
    end
    -- ★ THE HELPER AS TEXT. Everything above says WHAT varies; this says what you
    -- would actually write. It is the DONOR'S OWN SOURCE with each hole replaced
    -- by its parameter -- never a term printed back out, which the term model
    -- cannot do (see the term -> text header).
    -- ⚠ `as_lines`, not `vim.split`: this module is plain Lua and the headless
    -- index flows load it, the same reason `render` carries its own splicer.
    local body, rwhy = M.family_helper_text(fam, store)
    if body then
        L[#L + 1] = ('  the helper body, from the donor %s (%s):')
            :format(fam.members[1].name, fam.members[1].file)
        for _, line in ipairs(as_lines(body) or {}) do L[#L + 1] = '    ' .. line end
        -- ★ THE VERDICT RIDES WITH THE TEXT (CART-0893). Three answers, and the
        -- middle one is the reason this is not a boolean: a donor whose span is
        -- an anonymous function is an EXPRESSION, so its own text does not parse
        -- standalone and the oracle cannot speak either way. Printing that as a
        -- failure would be a false alarm; printing nothing would let an
        -- unverified render read exactly like a verified one.
        local vok, vwhy, vd = M.family_verify(fam, store)
        if vok then
            L[#L + 1] = '  ✓ VERIFIED: the text above reparses to exactly this template with'
            L[#L + 1] = '    each parameter at its own hole — emitted, read back, compared.'
        elseif vd and vd.verifiable == false then
            L[#L + 1] = '  ⚠ NOT VERIFIABLE: ' .. tostring(vwhy):gsub('^not verifiable: ', '')
        else
            L[#L + 1] = '  ⚠ NOT VERIFIED: ' .. tostring(vwhy)
        end
        L[#L + 1] = '  ⚠ The signature shown is the DONOR\'s, which the extraction would'
        L[#L + 1] = '    have to rename; nothing here rewrites a call site.'
    else
        -- a named refusal, because a proposal that silently omits the body reads
        -- as one where the body was not worth showing
        L[#L + 1] = ('  no helper body rendered: %s'):format(tostring(rwhy))
    end

    -- the boundary, carried with the answer rather than left to the reader
    L[#L + 1] = '  note: a parameter shown as [a local] is SOME local at that site;'
    L[#L + 1] = '        the analysis does not claim the copies read the SAME variable.'
    return L
end

-- ── TERM → TEXT AT FUNCTION ALTITUDE ────────────────────────────────────────
--
-- ★★★ A TERM IS A SELECTOR, NOT A SOURCE, so nothing here EMITS from a term.
-- The term model is lossy by construction and it was measured from both ends on
-- 2026-09-13: `algebra.term` collapses every local to one sentinel, so a term
-- cannot say WHICH variable to write (CART-0890); `row_term`, exactly like
-- `row_key`, carries no statement kind, so a term cannot say whether to write
-- `if` or `while` (CART-0892). Printing a term would have to invent both.
--
-- ⇒ THE TEXT COMES FROM THE DONOR; THE TERM ONLY SAYS WHERE TO CUT. That is
-- `M.render`'s contract one altitude down: it renders a CONTAINER member by
-- substituting at the members' varying spans, and this renders a FUNCTION by
-- substituting at a family's hole spans. The splicer, the rightmost-first rule,
-- the subsumption rule and every refusal are REUSED WHOLE — what follows is a
-- SHAPE ADAPTER, not a second renderer. `element_template` produces
-- `{donor, varying, unkeyed, alignable}` and so does this.
--
-- ★★ THE SPAN IS THERE BECAUSE `A.rebuild` CARRIES EVERY NON-CHILD FIELD and
-- `A.eq` compares only `k`/`v`/`n`/`kids`. So `at` rides through anti-unification
-- untouched: `template.body` has no spans (it is the SHARED shape, belonging to
-- no one member) but `values[i][hole]` carries member i's own span. The donor is
-- therefore a MEMBER, never the template.
--
-- ★ SYNTHETIC `seq` NODES HAVE NO SPAN, AND THE HULL RECOVERS MOST OF THEM.
-- MEASURED (our own lua tree: 14 families with holes, 25 holes) — 16 values
-- carried `at`, 9 did not, and 7 of those 9 were `seq`, the wrapper `term` and
-- `row_term` build for an lhs/rhs list. A seq is not a source node, but its
-- extent IS its kids' extent. The hull is taken ONLY when every kid yields a
-- span: a partial hull would cut a region narrower than the construct and leave
-- fragments of it behind, which reads as a successful render.
-- ⚠ The hull is a RAW range table on purpose — `at.lua` interns ranges at
-- ingest and states that post-fold arrivals stay raw and read through the same
-- accessors. There is no range constructor to call.
--
-- ⚠⚠ IT REFUSES RATHER THAN TRUSTING THE CALLER. `M.render` verifies by
-- reparsing and calling `M.match(tmpl, ir)`, which takes the `element_template`
-- shape and not this one. THE FUNCTION-ALTITUDE ORACLE IS NOW `M.family_verify`
-- (CART-0893): reparse through `expr.of_text` -> `algebra.fn_term`, then compare
-- STRUCTURALLY against the template with each hole plugged by its own parameter.
-- It caught a real one on factorio-mods the first time it ran: a hole spanning a
-- whole call statement renders as `if not f then p1 end`, which reads fine and
-- is not valid Lua -- THE BRACKET BUG's class, one altitude up. So this path
-- still passes `unverified` to `render` (that verifier cannot take this shape)
-- and the verification happens in `family_verify` instead; a caller on a WRITE
-- path must go through it, never through the raw text.

--- The source extent of a term: its own span, or the HULL of its kids'.
--- Returns nil when ANY kid is spanless — a partial hull would name a region
--- narrower than the construct, and cutting there leaves fragments behind while
--- reporting success.
--- A `row~` (the sentinel for a row the adapter could not build) has neither a
--- span nor kids, so it yields nil -- which is the right answer, and the reason
--- callers that RENDER refuse it earlier rather than discovering it here.
---@param t table|nil a prototype term
---@return table|nil range  a RAW range (post-fold arrivals stay raw, see at.lua)
function M.term_extent(t)
    if t == nil then return nil end
    if t.at then return t.at end
    local kids = t.kids or {}
    if #kids == 0 then return nil end
    local sl, sc, el, ec
    for _, c in ipairs(kids) do
        local a = M.term_extent(c)
        if not a then return nil end
        local csl, csc, cel, cec = at.sl(a), at.sc(a), at.el(a), at.ec(a)
        if sl == nil or csl < sl or (csl == sl and csc < sc) then sl, sc = csl, csc end
        if el == nil or cel > el or (cel == el and cec > ec) then el, ec = cel, cec end
    end
    if sl == nil or el == nil then return nil end
    return { start = { line = sl, char = sc }, ['end'] = { line = el, char = ec } }
end

--- Adapt one `M.families` family into the shape `M.render` accepts, with one
--- member chosen as the DONOR whose text will be spliced.
---@param fam table   a family from `M.families` / `M.family_of`
---@param store table
---@param opts table|nil { donor = index into fam.members (default 1) }
---@return table|nil tmpl, string|nil why
function M.family_template(fam, store, opts)
    opts = opts or {}
    if type(fam) ~= 'table' or type(fam.members) ~= 'table' then
        return nil, 'not a family'
    end
    if #fam.members < 2 then
        return nil, 'a one-member family has no holes to parameterize'
    end
    local body = fam.template and fam.template.body
    if body == nil then return nil, 'the family carries no template body' end

    -- ⚠ A `row~` IS A STATEMENT THE ADAPTER COULD NOT BUILD, and rendering the
    -- donor's text would silently HARD-CODE the donor's version of it. Whether
    -- that statement varies across the members is precisely what the term model
    -- failed to say, so the output would assert something nothing checked. The
    -- proposal WARNS about this (it is prose beside a list); a text artifact
    -- reads as finished, so here it refuses.
    local rt = 0
    local function count_rt(t)
        if t == nil then return end
        if t.k == 'row~' then rt = rt + 1 end
        for _, k in ipairs(t.kids or {}) do count_rt(k) end
    end
    count_rt(body)
    if rt > 0 then
        return nil, ('%d statement(s) in the shared body are `row~` — the adapter'
            .. ' could not build them, so rendering the donor would hard-code its'
            .. ' version of a statement nothing compared'):format(rt)
    end

    local di = opts.donor or 1
    local donor = fam.members[di]
    if not donor then return nil, 'no such donor member' end
    local nd = store and store.node and store.node(donor.id)
    local drng = nd and nd.range
    if not drng then return nil, 'the donor function has no source range' end

    local hk = sorted_holes(fam.template)
    if #hk == 0 then
        return nil, 'the family has no holes — nothing varies, so there is'
            .. ' nothing to parameterize (the verb is merge, not extract)'
    end

    -- ★ the donor's OWN term, walked against the template, so a hole mentioned
    -- N times yields N spans. Rebuilt rather than taken from `fam.values`,
    -- which holds one value per hole and cannot express an occurrence.
    --
    -- ⚠ THE SAME NAMED REFUSAL `families`/`family_of` OWE. A family record only
    -- exists if the algebra loaded, so this is unreachable through the shipped
    -- verbs -- but a FABRICATED family reaches it (the spec builds several), and
    -- an absent algebra must never surface as a traceback from `fn_term`.
    local alg = require 'cartograph.algebra'
    local aok, awhy = alg.available()
    if not aok then return nil, 'algebra unavailable: ' .. tostring(awhy) end
    -- (opts.anchors: how a repetition hole's run is cut, chosen by the decider for an empty run — CART-1155)
    local sites, swhy, scands = hole_sites(body, alg.fn_term(donor), opts.anchors)
    if not sites then return nil, swhy, scands end
    -- where this member places each non-empty run (the evidence for "where other members place the run")
    local runrel = {}
    for h, occs in pairs(sites) do
        for _, v in ipairs(occs) do if v.rel then runrel[h] = v.rel end end
    end

    local varying, by_hole, params = {}, {}, {}
    local unkeyed, spanless = 0, {}
    for i, h in ipairs(hk) do
        params[h] = ('p%d'):format(i)
        by_hole[h] = {}
        local occs = sites[h] or {}
        if #occs == 0 then
            unkeyed = unkeyed + 1
            spanless[#spanless + 1] = ('%s (no occurrence in the body)'):format(params[h])
        end
        for _, v in ipairs(occs) do
        local ext = M.term_extent(v)
        if not ext then
            unkeyed = unkeyed + 1
            spanless[#spanless + 1] = ('%s (%s)'):format(params[h], v and tostring(v.k) or 'no value')
        else
            -- A span outside the donor would splice text from another function
            -- entirely. `render` rebases and catches it too; catching it here
            -- names the PARAMETER rather than a rebased line offset.
            if at.sl(ext) < at.sl(drng) or at.el(ext) > at.el(drng) then
                return nil, ('%s lies outside the donor %s — its span is another'
                    .. ' member\'s'):format(params[h], donor.name or '?')
            end
            local key = span_key(ext)
            -- ⚠ THE SAME PARAMETER AT THE SAME SPAN IS NOT A COLLISION, and the
            -- first cut refused it. `row_term` mirrors `row_key`, which writes a
            -- conditional row as `lhs=rhs;C:cond` -- the CONDITION APPEARS TWICE,
            -- once as the row's value and once as its guard. So an `if` whose
            -- condition varies yields two occurrences of one hole at ONE span,
            -- and refusing there killed the render for every conditional in the
            -- corpus. Writing the same text twice into one region is what would
            -- corrupt it, so the occurrence is DROPPED, not refused.
            if varying[key] then
                if varying[key].param ~= params[h] then
                    return nil, ('%s and %s share one span in the donor, so one'
                        .. ' substitution would silently win')
                        :format(varying[key].param, params[h])
                end
            else
                varying[key] = { at = ext, kind = (v and v.k) or 'value',
                    hole = h, param = params[h] }
                by_hole[h][#by_hole[h] + 1] = key
            end
        end
        end
    end

    return {
        n = #fam.members,
        alignable = true,
        donor = { at = drng, id = donor.id, file = donor.file, name = donor.name },
        varying = varying, by_hole = by_hole, params = params, order = hk,
        unkeyed = unkeyed, spanless = spanless, runrel = runrel,
    }
end

--- The helper body as TEXT: the donor's own source, with every hole replaced by
--- its parameter name. DISPLAY ONLY — see the `unverified` note above.
---@param fam table
---@param store table
---@param opts table|nil { donor = index, subs = { [hole] = text } }
---@return string|nil text, string|nil why, table|nil detail
function M.family_helper_text(fam, store, opts)
    opts = opts or {}
    local tmpl, why = M.family_template(fam, store, opts)
    if not tmpl then return nil, why end
    if tmpl.unkeyed > 0 then
        -- `render` refuses this too, by count; naming the parameters and the term
        -- kind that lost the span is what tells a reader whether it is a `seq`
        -- the hull could not close or a hole with no value at all.
        return nil, ('%d parameter(s) have no source span in the donor: %s')
            :format(tmpl.unkeyed, table.concat(tmpl.spanless, ', '))
    end
    local nd = store and store.node and store.node(tmpl.donor.id)
    local src = nd and store.content and store.content(nd)
    if not src then return nil, 'the donor source is not available' end

    -- ★★★ THE IDENTITY RENDER, a -> a. Substitute every hole with the DONOR'S
    -- OWN text and the result must be the donor's source, byte for byte. There
    -- is no expected value to calibrate: the answer IS the input, which is the
    -- same property the transliteration round-trip oracle relies on (emit,
    -- reparse, identical IR) and the reason it needs no tuning.
    -- ⚠ WHAT IT DOES AND DOES NOT TEST. Replacing a span with the text OF that
    -- span is identity for ANY span inside the donor, so this cannot see a hole
    -- pointing at the wrong place. It exercises the parts that have offsets in
    -- them and therefore can be off by one: the rebase into donor coordinates,
    -- the rightmost-first ordering when two holes share a line, and the donor
    -- slice itself. Mutating either of those two is caught. SPAN CORRECTNESS
    -- needs the reparse oracle (CART-0893), which does not exist here.
    -- ⚠ `render`'s NESTED-SPAN SUBSUMPTION is inherited but UNREACHABLE from
    -- this caller, measured 0 of 9 renders on our own tree — and structurally
    -- so: `hole_sites` stops descending AT a hole, so two recorded spans come
    -- from disjoint template subtrees and cannot nest. It earns its keep one
    -- altitude down, where a `field` hole's span contains its base's.
    -- MEASURED: 9/9 on our own tree and 15/15 on factorio-mods reproduce their
    -- donor byte for byte.
    local ident = opts.identity and as_lines(src) or nil
    local subs = {}
    for h, keys in pairs(tmpl.by_hole) do
        for _, key in ipairs(keys) do
            if ident then
                local own = slice(ident, tmpl.varying[key].at)
                if own == nil then
                    return nil, ('the donor does not reach its own span for %s')
                        :format(tmpl.params[h])
                end
                subs[key] = own
            else
                subs[key] = (opts.subs and opts.subs[h]) or tmpl.params[h]
            end
        end
    end
    return M.render(tmpl, subs, src, { unverified = true })
end

--- ★★★ THE REPARSE ORACLE AT FUNCTION ALTITUDE (CART-0893). Render the helper,
--- READ IT BACK, and require it to match the template it was built from — step C
--- checked by step B, which is `M.render`'s own discipline one altitude down and
--- the same round-trip the transliteration arc rests on. It needs no
--- calibration: the two sides share the walk and nothing else.
---
--- ⚠ WHY IT IS NOT OPTIONAL POLISH. Substituting into the donor's text buys the
--- surface OUTSIDE the holes for free and NOTHING about surface the IR erased
--- INSIDE one. THE BRACKET BUG (see `M.render`) was 63 of 1184 renders on our own
--- tree — 5.3% — and every one of them looked perfectly well-formed as a string.
--- The identity render (`opts.identity`) cannot see this class at all: replacing
--- a span with the text OF that span is identity for any span, so it checks the
--- splicer and says nothing about whether the cut was in the right place.
---
--- ★ TWO CHECKS, AND THE SECOND IS THE ONE ABOUT SPANS. `match.ok` says the
--- rendered text still has the template's SHAPE. It does NOT say each parameter
--- landed where the template says its hole is — a render that wrote `p2` at
--- `p1`'s position still matches, with the values swapped. So every hole must
--- come back holding ITS OWN parameter name. That is the check the span
--- correctness of `hole_sites` actually rides on.
---@param fam table
---@param store table
---@param opts table|nil { donor = index }
---@return boolean|nil ok, string|nil why, table|nil detail
function M.family_verify(fam, store, opts)
    local tmpl, why = M.family_template(fam, store, opts)
    if not tmpl then return nil, why end
    local text, twhy = M.family_helper_text(fam, store, opts)
    if not text then return nil, twhy end

    local lang = expr.lang_of(tmpl.donor.file)
    if not lang then
        return nil, ('no expression spec for %s — the helper cannot be read back')
            :format(tostring(tmpl.donor.file))
    end
    -- ★★★ THE CONTROL, AND WITHOUT IT THIS ORACLE LIES. The donor's span is not
    -- always a standalone chunk: an ANONYMOUS function (`function (a, b) … end`)
    -- is an EXPRESSION, and a file containing only one is a syntax error in Lua.
    -- MEASURED before this existed: 4 of 9 rendered helpers "did not reparse",
    -- every one of them for that reason and none because the render was wrong.
    -- Reporting those as defects would have been a false alarm at 44%.
    --
    -- ⇒ Parse the DONOR'S OWN TEXT through the identical path first — which is
    --   exactly the identity render. If the control cannot parse, the frame is
    --   at fault and this family is NOT VERIFIABLE, which is a different answer
    --   from "the render is broken". If the control parses and the rendered text
    --   does not, the parameters broke the grammar and that IS the defect this
    --   oracle exists to catch.
    -- ⚠ THE METHOD FLAG MUST CROSS TOO. `expr.of` sets `method` from the node's
    -- kind, and the flow layer harvests a lua method differently (the implicit
    -- receiver). Reparsing without it harvests the SAME TEXT under a DIFFERENT
    -- config, and the mismatch would be reported against the render. Found by
    -- mutation: forcing the flag broke no test, because nothing verified a
    -- method donor.
    local dn = store and store.node and store.node(tmpl.donor.id)
    -- @langs-ok the implicit-receiver harvest the flag selects is lua's `function
    -- t:m()` alone; every other language's method carries its receiver explicitly,
    -- so setting the flag there would reparse under a config nothing produced
    -- @langs-ok lua's implicit receiver; every other method carries it explicitly
    local topts = { method = (dn and dn.kind == 'method') and lang == 'lua' }

    local control = M.family_helper_text(fam, store,
        { donor = opts and opts.donor, identity = true })
    -- ⚠ NOT `control and expr.of_text(...)`: an `and` expression yields ONE
    -- value, so the second return is discarded and every refusal below reported
    -- the fallback reason instead of the real one.
    local ceo, cwhy
    if control then ceo, cwhy = expr.of_text(control, lang, topts)
    else cwhy = 'the donor produced no identity render' end
    if not ceo then
        return nil, ('not verifiable: the donor\'s own text does not reparse'
            .. ' standalone (%s) — an anonymous function body is an expression,'
            .. ' not a chunk'):format(tostring(cwhy or 'no identity render')),
            { rendered = text, control = control, verifiable = false }
    end

    local eo, ewhy = expr.of_text(text, lang, topts)
    if not eo then
        return nil, ('the rendered helper did not reparse though the donor\'s own'
            .. ' text does: %s'):format(tostring(ewhy)), { rendered = text }
    end
    local nrows, _, _, exprs, locals = fn_rows(eo)
    if not nrows then
        return nil, 'the reparsed helper has no harvestable rows', { rendered = text }
    end

    local alg = require 'cartograph.algebra'
    local A = alg.load()
    if not A then return nil, 'algebra unavailable' end
    local term = alg.fn_term { exprs = exprs, locals = locals }

    -- ⚠ NOT `A.match`, AND THE REASON IS A DOMAIN. The template's holes carry
    -- DERIVED domains — where every member held a literal, the hole is
    -- `kinds{lit}` — and a helper's parameter is a NAME. So `match` refuses the
    -- render with "kind name not in {lit}", which is a true statement about the
    -- domain and says nothing about whether the text is right. MEASURED: 3 of 14
    -- families failed this way before the comparison moved.
    --
    -- ⇒ Compare STRUCTURALLY against the template with each hole plugged by its
    --   own parameter. That is exactly what the render claims to have produced,
    --   it needs no domain to hold, and it subsumes BOTH checks: a parameter
    --   written at the wrong hole makes the terms differ, where `match.ok` would
    --   have passed with the values merely swapped.
    -- the SAME resolution the render used, or the oracle compares the text
    -- against something the caller never asked for. ⚠ Only meaningful for
    -- identifier-like substitutions: a sub of `x + 1` reparses to a tree, not a
    -- name, and would be reported as a mismatch it is not.
    local function sub_of(h)
        return (opts and opts.subs and opts.subs[h]) or tmpl.params[h]
    end
    local function plug(t)
        if t == nil then return nil end
        if t.k == 'hole' then return A.name(sub_of(t.h) or ('?' .. tostring(t.h))) end
        local kids = {}
        for i, c in ipairs(t.kids or {}) do kids[i] = plug(c) end
        return A.rebuild(t, kids)
    end
    local want = plug(fam.template.body)
    if not A.eq(term, want) then
        return nil, 'the rendered helper reparsed to a DIFFERENT term than the'
            .. ' template it was built from',
            { rendered = text, got = A.show(term), want = A.show(want) }
    end
    return true, nil, { rendered = text, rows = nrows, holes = #tmpl.order }
end

-- ── the MEET: two templates, not a template and a payload (CART-0879 item 1) ──
--
-- ★★★ WHAT CARTOGRAPH COULD NOT ASK. `M.match` is ONE-SIDED — a template against
-- a payload — so "does this snippet instantiate that claim" had an answer and
-- "do these two claims OVERLAP" had none. Templates under instantiation form a
-- generality order: `generalize`/`join` compute the least template ABOVE two
-- (the lgg, absorbed already), and nothing computed the most general template
-- BELOW them, or said that none exists. That is unification (Martelli &
-- Montanari 1982), and the prototype exports it as `A.unify`.
--
-- ★★ THE ADAPTER IS THE REAL WORK, AND IT LIGHTS UP MORE THAN UNIFY.
-- `element_template` produces cartograph's OTHER template shape —
-- `{donor, varying, holes}`, keyed by the donor's source spans — which no
-- algebra arrow can take. `template_of` turns it into a prototype template, and
-- once a stored claim is a template record, `join`, `migrate`, `classify` and
-- `instance_of` all become askable of it, not only `unify`.
--
-- ★ IT USES `A.abstract`, NOT A HAND-BUILT RECORD. The prototype builds a
-- template from an instance plus hole SITES (paths), and going through its own
-- constructor is what keeps the domains, origins and edit log in the shape every
-- other arrow expects. Hand-assembling `{body, holes, edits}` here would be a
-- second authority for what a template IS.
--
-- ⚠ THE PATHS COME FROM THE TERM, NOT THE EXPR. `algebra.term` already carries
-- `e.at` onto the term node (the span licence), so the varying positions can be
-- located by walking the finished term — no parallel descent, and no second copy
-- of the adapter to keep in step.

--- A container's `element_template` as a PROTOTYPE template.
---@param et table an `M.element_template` result
---@return table|nil template, string|nil why
function M.template_of(et)
    local alg = require 'cartograph.algebra'
    local A, why = alg.load()
    if not A then return nil, 'algebra unavailable: ' .. tostring(why) end
    if type(et) ~= 'table' or not et.donor then return nil, 'not an element template' end
    if not et.alignable then
        return nil, 'the container\'s members do not share a shape'
    end
    if (et.n or 0) < 2 then
        return nil, 'a single member is a shape, not yet a template'
    end
    if (et.unkeyed or 0) > 0 then
        return nil, ('%d hole(s) carry no source span, so their position in the'
            .. ' term cannot be located'):format(et.unkeyed)
    end

    -- ⚠ NO LOCALS MAP, and `element_template` states why: a container's members
    -- are DECLARATIONS, not a function body, so nothing here is alpha-renameable
    -- and a locals map would silently equate two different names as "both local".
    local body = alg.term(et.donor)
    if not body then return nil, 'the donor does not adapt to a term' end

    -- ★ ONLY THE OUTERMOST VARYING SPANS BECOME HOLES, which is `M.render`'s own
    -- subsumption rule rather than a new one. `varying` deliberately keeps BOTH
    -- a field hole and its base's holes — dropping the inner one would make
    -- `M.match` call a payload that differs only at the base a mismatch — so the
    -- pruning belongs here, where "what is a hole" is the question.
    local outer = {}
    for key, v in pairs(et.varying) do
        local covered = false
        for k2, v2 in pairs(et.varying) do
            if k2 ~= key and spans_contain(v2.at, v.at) then covered = true end
        end
        if not covered then outer[key] = v end
    end

    local H, n, found = {}, 0, 0
    local function walk(t, path)
        local key = t.at and span_key(t.at)
        if key and outer[key] then
            n = n + 1
            H[('h%d'):format(n)] = { sites = { { path = path } },
                domain = A.open(), origin = 'derived' }
            found = found + 1
            return                      -- a hole's insides are not the template's
        end
        for i, c in ipairs(t.kids or {}) do
            local p = {}
            for _, x in ipairs(path) do p[#p + 1] = x end
            p[#p + 1] = i
            walk(c, p)
        end
    end
    walk(body, {})

    -- ⚠ A VARYING POSITION WITH NO NODE IN THE TERM IS A REFUSAL, NOT A SMALLER
    -- TEMPLATE. The adapter drops expression kinds it does not model, and a
    -- template missing one of the positions its members demonstrably vary at
    -- claims agreement where none was checked — the same failure `unkeyed`
    -- exists to prevent, one layer along.
    local want = 0
    for _ in pairs(outer) do want = want + 1 end
    if found < want then
        return nil, ('%d of %d varying position(s) have no node in the term — the'
            .. ' adapter does not model that expression kind'):format(want - found, want)
    end
    if want == 0 then
        return nil, 'the members vary nowhere the term can express'
    end
    return A.abstract(body, H)
end

--- Normalise whatever a caller has into a prototype template. THREE SHAPES
--- reach these verbs and they are distinguishable by construction:
---   * a PROTOTYPE TEMPLATE     — carries `.body`
---   * an `element_template`    — carries `.donor` and span-keyed `.varying`
---   * an EXPR NODE (a payload) — carries `.k`, and becomes a GROUND template,
---     which is what makes "what would this template have to become to admit
---     this payload" expressible at all.
--- Shared by `template_meet` and `template_join` deliberately: two copies of a
--- shape test is how the two verbs start disagreeing about what they accept.
local function as_template(x, side)
    local alg = require 'cartograph.algebra'
    local A = alg.load()
    if not A then return nil, 'algebra unavailable' end
    if type(x) ~= 'table' then return nil, side .. ' is not a template or a payload' end
    if x.body then return x end
    if x.donor ~= nil or x.varying ~= nil then
        local t, w = M.template_of(x)
        if not t then return nil, side .. ': ' .. tostring(w) end
        return t
    end
    if x.k ~= nil then
        local t = alg.term(x)
        if not t then return nil, side .. ': the payload does not adapt to a term' end
        return A.template(t)
    end
    return nil, side .. ' is neither a template, an element template, nor an expr node'
end

--- The MEET of two container templates: the most general template that is an
--- instance of BOTH, or a named reason there is none.
---@param a table an `M.element_template` result, or a prototype template
---@param b table likewise
---@return table|nil meet { template, left, right, renamed, fresh, free }
---@return string|nil why
function M.template_meet(a, b, opts)
    local alg = require 'cartograph.algebra'
    local A, why = alg.load()
    if not A then return nil, 'algebra unavailable: ' .. tostring(why) end
    local T1, w1 = as_template(a, 'left');  if not T1 then return nil, w1 end
    local T2, w2 = as_template(b, 'right'); if not T2 then return nil, w2 end
    local ok, r, uwhy = pcall(A.unify, T1, T2, opts)
    if not ok then return nil, 'unify failed: ' .. tostring(r) end
    if not r then return nil, tostring(uwhy) end
    return r
end

--- The JOIN: the least template ABOVE both — the dual of `template_meet`, and
--- the other half of the lattice CART-0879 said cartograph lacked.
---
--- ★★★ THE CONSUMER IS A REFUSAL THAT BECOMES AN ANSWER. `M.match` says a
--- payload does not instantiate a template and stops there. `join(T, payload)`
--- says what the template would have to BECOME to admit it, and the deltas say
--- exactly what moved:
---     kept      holes that survived unchanged, by NAME, so stored values follow
---     split     one hole that faced different partners and became several
---     widened   a hole whose domain had to grow
---     new       fixed structure that stopped being fixed
--- A widening you can read is a correctable claim; a refusal is not.
---
--- ⚠ NOT `generalize`. `generalize({instances})` rebuilds a family from scratch
--- and would not keep hole names, domains, or the operator edits a user made —
--- so every stored value would be orphaned. `join` moves a STORED template up by
--- exactly what the newcomer forces. That distinction is the whole reason this
--- is a separate arrow rather than a re-derivation.
---@param a table template | element_template | expr node
---@param b table likewise
---@return table|nil join { template, left, right, kept, split, widened, new, ... }
---@return string|nil why
function M.template_join(a, b, opts)
    local alg = require 'cartograph.algebra'
    local A, why = alg.load()
    if not A then return nil, 'algebra unavailable: ' .. tostring(why) end
    local T1, w1 = as_template(a, 'left');  if not T1 then return nil, w1 end
    local T2, w2 = as_template(b, 'right'); if not T2 then return nil, w2 end
    local ok, r, jwhy = pcall(A.join, T1, T2, opts)
    if not ok then return nil, 'join failed: ' .. tostring(r) end
    if not r then return nil, tostring(jwhy) end
    return r
end

-- ── EDITING A FAMILY'S TEMPLATE, AND CARRYING ITS VALUES (CART-0879) ─────────
--
-- ★★★ WHAT `templates.lua` EXISTS FOR AND COULD NOT DO. Its own header: "a
-- template you cannot point at cannot be CORRECTED. If the mining
-- over-generalises — a hole wider than it should be, two holes that are really
-- one — there is nothing to narrow." Storing the template made it a CLAIM; what
-- was missing is the operation that narrows it AND says who falls out.
--
-- ⚠ THE EDIT IS THE EASY HALF. Every edit moves the template in the generality
-- order, and the direction decides what can go wrong:
--     pin    narrow a hole to one value     DOWN — members CAN drop out
--     merge  two holes become one           DOWN — non-linear; members can drop
--     dig    a fixed subtree becomes a hole  UP  — nobody should drop
--     split  one site of a hole splits off   UP  — nobody should drop
--     open   undo a pin                      UP  — bounded to pinned holes
-- `A.migrate` is what makes an edit safe: it follows every member's values from
-- T0 to T1 along the edits T1 recorded beyond T0's, and returns `dropped` with a
-- REASON PER MEMBER. An edit verb without it silently keeps a family whose
-- members no longer instantiate their own template.
--
-- ★ THE DROPPED LIST IS THE ANSWER, not an error path. "Narrow this hole to
-- `nil` and three of nineteen members stop matching, here they are" is the
-- finding; the edited template alone is not.

--- Apply ONE edit to a family's template and migrate every member's values.
---@param fam table a family from `M.families` / `M.family_of`
---@param op table { edit = 'pin'|'open'|'dig'|'merge'|'split', h=, h2=, value=, path=, site= }
---@param opts table|nil { env = }
---@return table|nil result { template, values, kept, dropped, direction }
---@return string|nil why
function M.family_edit(fam, op, opts)
    opts = opts or {}
    local alg = require 'cartograph.algebra'
    local A, why = alg.load()
    if not A then return nil, 'algebra unavailable: ' .. tostring(why) end
    if type(fam) ~= 'table' or type(fam.template) ~= 'table' or not fam.template.body then
        return nil, 'not a family with a template'
    end
    if type(op) ~= 'table' or type(op.edit) ~= 'string' then
        return nil, 'no edit named'
    end

    -- ⚠ THE DIRECTION IS DECLARED HERE, NOT INFERRED. A caller that does not
    -- know whether an edit can lose members cannot read the result honestly,
    -- and the prototype states the direction per operator in its own headers.
    local DOWN = { pin = true, merge = true }
    local UP = { open = true, dig = true, split = true }
    if not (DOWN[op.edit] or UP[op.edit]) then
        return nil, ('unknown edit `%s` (pin, open, dig, merge, split)'):format(op.edit)
    end

    local T0 = fam.template
    local T1, ewhy
    if op.edit == 'pin' then
        if op.value == nil then return nil, 'pin needs a value' end
        T1, ewhy = A.pin(T0, op.h, op.value)
    elseif op.edit == 'open' then
        T1, ewhy = A.open_hole(T0, op.h)
    elseif op.edit == 'dig' then
        if type(op.path) ~= 'table' then return nil, 'dig needs a path' end
        T1, ewhy = A.dig(T0, op.path, op.h, op.domain)
    elseif op.edit == 'merge' then
        T1, ewhy = A.merge(T0, op.h, op.h2)
    else
        if type(op.site) ~= 'number' then return nil, 'split needs a site index' end
        T1, ewhy = A.split(T0, op.h, op.site, op.h2)
    end
    if not T1 then return nil, ('%s: %s'):format(op.edit, tostring(ewhy)) end

    -- the members' value maps, in member order
    --
    -- ⚠⚠ THE RESULT IS SPARSE, AND `open` DOES NOT WALK IT BACK. `migrate`
    -- returns `values` for the KEPT members only, still keyed by the ORIGINAL
    -- index, so feeding a result back in drops the already-dropped again.
    --
    -- ★★★ AND THE EDIT LOG CANNOT UNDO IT, WHICH IS NOT OBVIOUS. The template
    -- journals its edits (`T.edits`, replayable by `A.replay_edit`), so `open`
    -- restores exactly what `pin` SUPPLIED. But `migrate` ends by RE-DERIVING
    -- DOMAINS over the surviving members, and with one survivor every column
    -- holds one value — so holes nobody edited close too. MEASURED on a 3-member
    -- family, pinning h1:
    --
    --     ORIGINAL            h1={lit}    h2={lit}
    --     after A.pin(h1)     h1=="num:1" h2={lit}        <- the edit alone
    --     after migrate       h1=="num:1" h2=="str:1"     <- h2 was never edited
    --
    -- Re-opening h1 then leaves h2 closed, and a dropped member is refused on
    -- H2 — a hole no edit ever touched. The journal is complete for SUPPLIED
    -- narrowing and silent about DERIVED narrowing, because a re-derivation is
    -- not a move in the order.
    --
    -- ★ THIS IS THE PROTOTYPE'S STATED DESIGN, NOT A DEFECT (DOMAINS.md, which
    -- uses pin-then-open as its own illustration): "a derived closed domain
    -- never refuses an OBSERVATION; it widens on the next one". `match` is a
    -- strict test and refuses; `adjoin` is an observation and widens — which is
    -- why `family_adopt` takes the dropped member back.
    --
    -- ⇒ The values are NOT gone: the original family still holds them. To undo,
    --   re-edit the ORIGINAL. To bring a dropped member back into an edited
    --   family is an ADOPTION (a match), which the prototype names `adjoin` —
    --   "migration carries the family it is given and never adopts".
    local Vs, n = {}, #(fam.members or {})
    for i = 1, n do Vs[i] = (fam.values or {})[i] or {} end

    local okm, mig = pcall(A.migrate, T0, T1, Vs, opts.env or fam.env) -- (the family's own env by default, CART-1618)
    if not okm or not mig then
        return nil, 'migrate failed: ' .. tostring(mig)
    end

    -- ★ NAME THE MEMBERS THAT FELL OUT. `migrate` reports indices; a caller
    -- reading a report needs the function and the file, and resolving it here
    -- is what makes the dropped list usable rather than merely correct.
    local dropped = {}
    for _, d in ipairs(mig.dropped or {}) do
        local m = (fam.members or {})[d.i]
        dropped[#dropped + 1] = {
            i = d.i, why = d.why, op = d.op,
            name = m and m.name, file = m and m.file,
            line = m and (m.lines or {})[1],
        }
    end
    return {
        template = mig.template, values = mig.values,
        kept = mig.kept, dropped = dropped,
        direction = DOWN[op.edit] and 'down' or 'up',
        edit = op.edit,
    }
end

--- ADOPTION: a newcomer joins a family, and the family's values follow.
---
--- ★★★ THIS IS THE ARROW `family_edit` HAD NO RECOVERY PATH WITHOUT (CART-0896).
--- `migrate` carries the family it is GIVEN and never adopts, so a member
--- dropped by a narrowing edit cannot migrate back in — "adoption is a match,
--- not a migration". This is that match.
---
--- ★★ AND IT ENFORCES THE OBSERVED/SUPPLIED DISTINCTION THE CHARTER ALREADY
--- CARRIES. A newcomer is an OBSERVATION: it may widen a DERIVED domain (the
--- family simply turns out to be broader than the members seen so far) and it
--- may NOT override a SUPPLIED one — a pin is a premise, and an observation
--- does not get to overrule a premise by arriving. The refusal names the hole
--- and offers the two honest routes: open the pin, or adopt with `force`.
---
--- ⚠ WHEN THE NEWCOMER ALREADY FITS, THE TEMPLATE IS UNCHANGED. That is what
--- makes this ADOPTION rather than a re-derivation: `generalize` over the old
--- members plus the newcomer would rename every hole and orphan every stored
--- value, and a family that re-derived on every arrival would never be stable
--- enough to correct.
---@param fam table a family from `M.families` / `M.family_of`
---@param payload table a member record (`.exprs`) or an expr node
---@param opts table|nil { force = true to override a supplied domain }
---@return table|nil result { template, values, adopted, widened, join }
---@return string|nil why
function M.family_adopt(fam, payload, opts)
    opts = opts or {}
    local alg = require 'cartograph.algebra'
    local A, why = alg.load()
    if not A then return nil, 'algebra unavailable: ' .. tostring(why) end
    if type(fam) ~= 'table' or type(fam.template) ~= 'table' or not fam.template.body then
        return nil, 'not a family with a template'
    end

    -- ⚠ TWO PAYLOAD SHAPES, AND THEY ARE NOT INTERCHANGEABLE. A member record
    -- carries `.exprs` (a function's rows) and becomes a FUNCTION term; an expr
    -- node carries `.k` and becomes a single expression. Adapting one as the
    -- other yields a term of the wrong ARITY, which then fails as a mismatch
    -- against the family rather than as a bad argument.
    -- ⚠ THE ORDER IS DEFENSIVE, NOT LOAD-BEARING, and mutation says so: swapping
    -- the two branches breaks no test, because a member record has no `.k` and
    -- the shapes are disjoint TODAY. It is written `.exprs` first anyway — that
    -- is the field only one of them can have — so a record that later grows a
    -- `.k` is still read as what it is.
    local I
    if type(payload) ~= 'table' then
        return nil, 'the newcomer is not a member record or an expr node'
    elseif payload.exprs ~= nil then
        I = alg.fn_term(payload)
    elseif payload.k ~= nil then
        I = alg.term(payload)
    else
        return nil, 'the newcomer is neither a member record (.exprs) nor an expr node (.k)'
    end
    if not I then return nil, 'the newcomer does not adapt to a term' end

    local Vs, n = {}, #(fam.members or {})
    for i = 1, n do Vs[i] = (fam.values or {})[i] or {} end

    local okj, r, awhy = pcall(A.adjoin, fam.template, Vs, I, opts)
    if not okj then return nil, 'adjoin failed: ' .. tostring(r) end
    if not r then return nil, tostring(awhy) end

    -- ★ ADOPTED vs WIDENED is the answer, not a detail. "It already fitted" and
    -- "the family had to grow to take it" are different facts about the claim,
    -- and only the second one changed what the template says.
    local j = r.join or {}
    local widened = #(j.new or {}) + #(j.split or {}) + #(j.widened or {})
    return {
        template = r.template, values = r.values, join = j,
        adopted = widened == 0, widened = widened,
        new = j.new, split = j.split, grew = j.widened,
    }
end

-- ── THE PER-MEMBER VERDICT: who in this family can be extracted, and why not ──
--
-- ★★★ REFUSE-WHOLE IS TOO COARSE WHEN A HUMAN IS CHOOSING (user, 2026-09-13).
-- The N-way prereqs are the pair verb's, applied to every member, and one
-- failure currently sinks the family. MEASURED before building this — families
-- that a refuse-whole plan would reject:
--
--     self  3   factorio  2   wow  22
--     of wow's 22:  7 are "all but 1"   15 are systematic (<2 admissible)
--     biggest single loss: 0 of 25 members (AceConfigDialog:SelectGroup)
--
-- So a third of rejections lose almost a whole family to one member.
--
-- ⚠ AND THE MERGE PRECEDENT DOES NOT TRANSFER, which is why partial is even on
-- the table. `clonemerge` refuses whole because "a partial merge rewrites the
-- callers of a twin that still exists" — skipping a member there leaves
-- DANGLING REFERENCES. Extraction has no such failure: the helper exists, the
-- admissible bodies delegate to it, and a skipped member keeps its own body.
-- Nothing dangles, it parses, behaviour is identical. INCOMPLETE IS NOT UNSOUND.
--
-- ⇒ So this verb does not decide. It reports the verdict PER MEMBER and lets
--   the caller choose whole or partial — an interactive surface can say "25 of
--   26; member 14 is nested and captures `opts`" where a plan could only say no.
--
-- ⚠ COST: one `expr.of` per member (a whole-file reparse each). This is a
-- FOCUSED query about ONE family, not a corpus sweep; `families` over wow is
-- 298 families and this would reparse thousands of files.

--- Per-member extraction admissibility for one family.
---@param fam table a family from `M.families` / `M.family_of`
---@param store table
---@return table|nil verdict {members, admissible, refused, params, files, xfile, body}
---@return string|nil why  a FAMILY-level refusal (nothing per-member to report)
function M.family_admissibility(fam, store, opts)
    opts = opts or {}
    if type(fam) ~= 'table' or type(fam.members) ~= 'table' then
        return nil, 'not a family'
    end
    if #fam.members < 2 then
        return nil, 'a one-member family has nothing to share'
    end

    local un = require 'cartograph.untangle'
    local hc = require 'cartograph.hoistclosure'

    -- ★ THE FAMILY-LEVEL GATE FIRST, because it is not a member's fault. If the
    -- template cannot render a helper body at all there is no extraction to be
    -- partial ABOUT, and reporting per-member verdicts would imply otherwise.
    local body, bwhy = M.family_helper_text(fam, store)

    local out, files, nfiles = {}, {}, 0
    local counts = {}
    for i, m in ipairs(fam.members) do
        local v = un.body_extractable(store, m.id)
        local rec = {
            i = i, id = m.id, name = m.name, file = m.file,
            line = (m.lines or {})[1],
            ok = v.ok and true or false,
            reason = v.ok and nil or v.reason,
            nested = v.nested and true or false,
            nparams = v.ok and #(v.params or {}) or nil,
        }
        -- ★ WHAT IS CAPTURED, not merely THAT it captures (CART-0904). A name
        -- every member captures is a PARAMETER, indistinguishable in kind from a
        -- hole — the family already agrees on it. Reporting the name is what
        -- lets a caller see that; reporting only `nested` hides it.
        if v.nested then
            local plan, _, detail = hc.plan(store, m.id)
            rec.captures = detail and detail.captures or nil
            -- ★ THE WHOLE SET, because a member capturing two names needs two
            -- parameters and `captures` is only the first. MEASURED: 24 of 60
            -- capturing members on wow capture more than one.
            rec.captured = detail and detail.captured or (rec.captures and { rec.captures }) or {}
            rec.writes = detail and detail.writes or nil
            -- capture-FREE but nested: `body_extractable` refuses on nesting
            -- alone, yet there is nothing to lift — it hoists as it stands.
            rec.capture_free = (plan ~= nil) or nil
        end
        if rec.ok then counts[rec.nparams] = (counts[rec.nparams] or 0) + 1 end
        if not files[m.file] then files[m.file] = true; nfiles = nfiles + 1 end
        out[i] = rec
    end

    -- ⚠ THE PARAMETER COUNT IS A MAJORITY, NOT THE FIRST MEMBER'S. The pair verb
    -- compares two and either agrees or refuses; with N there is a MODE, and
    -- picking member 1's count would make the verdict depend on an ordering
    -- nobody chose.
    local majority, best = nil, -1
    for k, n in pairs(counts) do
        if n > best or (n == best and majority and k < majority) then majority, best = k, n end
    end
    local admissible, refused = {}, {}
    for _, rec in ipairs(out) do
        if rec.ok and majority and rec.nparams ~= majority then
            rec.ok = false
            rec.reason = ('takes %d parameter(s) where the family takes %d')
                :format(rec.nparams, majority)
        end
        if rec.ok then admissible[#admissible + 1] = rec.i
        else refused[#refused + 1] = rec end
    end

    -- ── THE CAPTURE LIFT (CART-0904) ────────────────────────────────────────
    --
    -- ★★★ A NAME EVERY MEMBER CAPTURES IS A PARAMETER, not a blocker. The family
    -- already agrees on it, which is the same evidence a hole rests on, and
    -- `hoistclosure`'s own refusal says so: "parameterize it first
    -- (extract-helper)". The two verbs are inverses; this is the side that can
    -- act.
    --
    -- ⚠ IT IS A SEPARATE VERDICT, NOT A PROMOTION. These members are extractable
    -- ONLY IF the captures are lifted, which changes the helper's signature —
    -- so they ride in `liftable`, not in `admissible`, and the caller decides.
    -- Silently folding them in would be this verb deciding, which is exactly
    -- what the per-member verdict exists not to do.
    --
    -- THE THREE WAYS A LIFT IS REFUSED, each measured on wow (25 families with a
    -- nested member):
    --   a WRITE capture      2   Lua parameters are by VALUE, so a lifted write
    --                            updates a copy — unsound, never lifted.
    --   DIFFERENT sets       5   a helper has ONE signature; a member cannot
    --                            pass a name it does not have in scope.
    --   the same set        14   LIFTABLE.
    --   capture-free         4   nothing to lift; these hoist as they stand.
    local liftable, lifts, lift_why = {}, nil, nil
    do
        local nested, sets, writes, freeonly = {}, {}, nil, true
        for _, rec in ipairs(out) do
            if rec.nested then
                nested[#nested + 1] = rec
                if rec.writes then writes = writes or rec.writes end
                if #rec.captured > 0 then
                    freeonly = false
                    sets[table.concat(rec.captured, '\1')] = rec.captured
                end
            end
        end
        if #nested == 0 then lift_why = nil
        elseif writes then
            lift_why = ('a member WRITES enclosing local `%s` — a lifted write would'
                .. ' update a copy'):format(writes)
        elseif freeonly then
            lifts, lift_why = {}, nil          -- nothing to lift; nesting alone
            for _, rec in ipairs(nested) do liftable[#liftable + 1] = rec.i end
        else
            local n, only = 0, nil
            for _, set in pairs(sets) do n = n + 1; only = set end
            if n > 1 then
                lift_why = ('members capture %d different sets — a helper has one'
                    .. ' signature'):format(n)
            else
                -- ⚠⚠ A CAPTURE-FREE SIBLING CANNOT RIDE ALONG ONCE THERE IS SOMETHING
                -- TO LIFT, and this comment used to say it could. A helper has ONE
                -- signature: lifting `rename` gives it a parameter, and the
                -- capture-free member's call site would have to pass a name it does
                -- not have in scope. That is the SAME refusal as "members capture
                -- different sets" — the empty set is a different set — and it did not
                -- fire only because `sets` is filled from members with a NON-EMPTY
                -- capture list.
                -- ⇒ MEASURED over lua/cartograph at max_dist 3: 11 liftable families
                -- are uniform and 1 is mixed (algebra/composition.lua:ren with
                -- algebra/eau.lua:resolve, lifts={rename}). Small, and it would have
                -- become a WRONG EDIT the moment an apply path trusted `liftable`.
                -- ⚠ AND THE CAPTURE-FREE MEMBER IS NOT REFUSED OUTRIGHT — it hoists as
                -- it stands (`capture_free`), which is a different verb. What it
                -- cannot do is join a helper whose signature it cannot fill.
                lifts = only
                for _, rec in ipairs(nested) do
                    if #(rec.captured or {}) > 0 then liftable[#liftable + 1] = rec.i end
                end
                if #liftable < #nested then
                    lift_why = ('%d member(s) capture nothing, so they cannot pass the'
                        .. ' lifted parameter(s) (%s) — a helper has one signature')
                        :format(#nested - #liftable, table.concat(only, ', '))
                end
            end
        end
    end

    return {
        members = out, admissible = admissible, refused = refused,
        params = majority, files = nfiles, xfile = nfiles > 1,
        body = body, body_why = body and nil or bwhy,
        -- ★ liftable is NOT admissible: these need the captures lifted first,
        -- and `lifts` names the parameters that would add.
        liftable = liftable, lifts = lifts, lift_why = lift_why,
        -- the numbers a caller decides on
        n = #fam.members, n_admissible = #admissible, n_liftable = #liftable,
    }
end

-- ── an edit on ONE member, propagated by COMMITMENT ─────────────────────────
--
-- ★★★ THE ARROWS ARE `classify` AND `propagate` (PROPAGATE.md). Their design
-- sentence is the user's: an edit lands on one instance; whether the abstraction
-- applies elsewhere is an OPERATOR DECISION; the machinery's job is to cluster
-- the impact and show previews so the decisions are PER CLUSTER, NOT PER MEMBER.
-- Nearest prior art is linked editing of clones (Toomim, Begel, Graham 2004).
--
-- ⚠ THIS VERB REPORTS AND DOES NOT DECIDE, and here that is the arrow's own
-- contract rather than our house style: `propagate` hands back a `commit`
-- CLOSURE and applies nothing until it is called. We carry that closure out
-- instead of calling it, so the decision stays where the design put it.
--
-- ★★ FIVE KINDS, AND ONLY ONE OF THEM PROPAGATES CLEANLY:
--      none       the edited text equals the member's instance
--      value      only values changed; T intact; scopes member / class / all
--      template   the fixed part changed, holes kept; propagates by `migrate`
--      mixed      both; the TEMPLATE part propagates, the value part stays local
--      straddle   the edit crossed a hole boundary; the abstraction must move
--                 first. Only the STORE-LAW straddle carries a PROPOSAL, because
--                 only it converges (split the changed sites, migrate, classify
--                 again); the others carry a HINT, which is a weaker thing and
--                 the prototype says so by name.
--
-- ⚠ AND `unsupported` IS NOT A STRADDLE. A repetition or context hole is outside
-- what classify models at all; rendering the two alike would turn "we do not
-- handle this shape" into "your edit was bad".

--- Classify an edit made to ONE member's text and cluster its impact over the
--- family, without writing anything.
---
--- @param fam table   a family record (`families` / `family_of`)
--- @param i number    the 1-based member index whose text was edited
--- @param text string the member's NEW source text
--- @param store table
--- @param opts table|nil
--- @return table|nil result, string|nil why
--- result = { kind, hint, proposal, holes = { {h, from, to, class, others} },
---            template = { clean, refused = { {why, members} }, drifted },
---            commit = { value = fn(h, scope), template = fn(members) } }
function M.family_propagate(fam, i, text, store, opts)
    opts = opts or {}
    if type(fam) ~= 'table' or type(fam.template) ~= 'table' then
        return nil, 'not a family record'
    end
    local Vs = fam.values
    if type(Vs) ~= 'table' then return nil, 'the family carries no values' end
    if type(i) ~= 'number' or not Vs[i] then
        return nil, ('member %s is not in this family'):format(tostring(i))
    end
    if type(text) ~= 'string' or text == '' then return nil, 'no edited text' end

    local alg = require 'cartograph.algebra'
    local A, why = alg.load()
    if not A then return nil, 'algebra unavailable: ' .. tostring(why) end
    if not (A.classify and A.propagate) then
        return nil, 'this algebra has no classify/propagate'
    end

    -- ⚠ THE EDITED TEXT IS PARSED THROUGH THE SAME PATH `family_verify` READS A
    -- RENDER BACK THROUGH, and for the same reason: a term is a SELECTOR, not a
    -- source, so the only way to turn text into one is to parse it. The member's
    -- own file decides the language -- an edit does not change it.
    local m = fam.members and fam.members[i]
    local file = m and (m.file or (m.ref and m.ref.file))
    local lang = file and expr.lang_of(file)
    if not lang then
        return nil, ('no expression spec for %s -- the edit cannot be read')
            :format(tostring(file))
    end
    local topts = { method = m and m.kind == 'method' or nil }
    local eo, ewhy = expr.of_text(text, lang, topts)
    if not eo then
        return nil, ('the edited text does not parse as %s: %s')
            :format(lang, tostring(ewhy))
    end
    local nrows, _, _, exprs, locals, _, pos = fn_rows(eo)
    if not nrows then return nil, 'the edited text has no harvestable rows' end
    -- (with its rows' statement spans, in the EDITED text's coordinates: a repetition run's new text is read there, CART-1155)
    local I2 = alg.fn_term { exprs = exprs, locals = locals, spans = pos.spans, parents = pos.parents, pols = pos.pols }
    if not I2 then return nil, 'the edited text did not convert to a term' end

    local C = A.classify(fam.template, Vs[i], I2, fam.env) -- (the family's env: a claimed repetition's unit, CART-1618)
    if not C then return nil, 'classify returned nothing' end
    local out = { kind = C.kind, why = C.why, hint = C.hint,
        proposal = C.proposal, region = C.region, hole = C.hole }
    -- ★ THE THREE NON-PROPAGATING KINDS ARE ANSWERS, NOT FAILURES. `none` means
    -- the edit was a no-op against the abstraction; a straddle means the
    -- ABSTRACTION must move first and carries the reason; `unsupported` means
    -- the shape is outside the model. Each is reported with its own word, above.
    --
    -- ⚠ AND THERE IS DELIBERATELY NO EARLY RETURN FOR THEM HERE. The first cut
    -- had one; MUTATION SHOWED IT WAS DEAD — `propagate` guards exactly those
    -- three kinds as its own first statement, so deleting our copy changed
    -- nothing the suite could see, in either direction. A second guard that
    -- cannot fail is a dead predicate, and this repo's rule is that a dead
    -- predicate passes every negative test ever written. The clusters below stay
    -- nil for those kinds because `propagate` returns them nil, which is the
    -- answer we want and the one it is contracted to give.
    local P = A.propagate(fam.template, C, Vs, i, fam.env)
    if not P then return nil, 'propagate returned nothing' end
    -- the template the edit IMPLIES (widened domains for a value edit, the new fixed part for a template one) and
    -- the parsed edit itself: what a renderer needs to turn a commit back into TEXT (txn_plan_propagate)
    out.new_template, out.edited = C.template, I2

    -- the VALUE part: per changed hole, who already holds the old value (the
    -- class) and who holds something else, grouped by what they hold.
    -- ⚠ IT IS `P.values.holes`, NOT `P.holes`. The first cut read the wrong
    -- field and got nil -- which rendered as "a value edit changed no holes", a
    -- coherent-looking answer that is not a possible one. A falsy answer is a
    -- claim about MY ACCESSOR first; the test that asserted the clusters exist
    -- is the only reason it did not ship.
    -- ★ AND THE VALUE PART CARRIES ITS OWN COMMIT, scoped: `member`, `class`,
    -- `all`, or an explicit list. A per-hole commit alone would lose the scope
    -- vocabulary the design is built on.
    local V = P.values
    if V and V.holes then
        -- ⚠ A HOLE CARRIES A `preview`, NOT A COMMIT. There is ONE commit for the
        -- value part and it is SCOPED (member / class / all / a list) -- reading
        -- a per-hole commit off these entries got nil, because committing one
        -- hole for one member is not a decision the design offers.
        out.holes = {}
        out.commit = { values = V.commit }
        for _, h in ipairs(V.holes) do
            out.holes[#out.holes + 1] = { h = h.h, from = h.from, to = h.to,
                class = h.class, others = h.others, preview = h.preview }
        end
        -- the widened template the family would adopt along with the values
        out.widened = V.widened
    end
    -- the TEMPLATE part: migrate over the recorded rewrites. `refused` is
    -- GROUPED BY REASON, which is the whole point of the clustering -- a list of
    -- N refusals is a list; three reasons over N members is a decision.
    if P.template then
        out.template = { clean = P.template.clean, refused = P.template.refused,
            drifted = P.template.drifted, preview = P.template.preview }
        out.commit = out.commit or {}
        out.commit.template = P.template.commit
    end
    return out
end

-- ── a propagated edit, rendered back to TEXT one member at a time (CART-1152 txn_plan_propagate) ──
--
-- ★ THE DONOR IS THE MEMBER'S OWN TEXT WHENEVER IT CAN BE. The renderer takes everything OUTSIDE the holes from its
-- donor, so rendering a sibling from the EDITED text would give every member the origin's comments, formatting and
-- whatever the IR erased inside spans — a silent surprise across the whole family. So:
--   a VALUE change      member j's own source, only the committed holes substituted (the new value's text is read
--                       off the edited text at that hole's span)
--   a TEMPLATE change   the edited text MUST be the donor (no member's own text has the new fixed part), so j is
--                       admitted only if its surface outside the holes equals the ORIGIN's: an identity render of j
--                       from i's ORIGINAL text, with j's own hole texts, must reproduce j byte for byte
-- ★★ AND EVERY RENDER IS CHECKED AGAINST WHAT IT CLAIMS: reparsed, it must equal instantiate(new template, j's
-- predicted values) — a value written into the wrong hole makes the terms differ, and the bracket class does not
-- reparse. `render` itself runs unverified here because its own verify is the element-template matcher.

--- member j's OWN text for each hole (the first occurrence's span), its template record, and its source lines
local function own_hole_texts(fam, store, j, anchors)
    local tmpl, why, cands = M.family_template(fam, store, { donor = j, anchors = anchors })
    if not tmpl then return nil, why, cands end
    if (tmpl.unkeyed or 0) > 0 then
        return nil, ('%d hole(s) have no source span in %s'):format(tmpl.unkeyed, tostring(tmpl.donor.name))
    end
    local nd = store.node(tmpl.donor.id)
    local src = nd and store.content and store.content(nd)
    if not src then return nil, 'the member source is not available' end
    local lines = as_lines(src)
    local own = {}
    for h, keys in pairs(tmpl.by_hole) do
        if keys[1] then own[h] = slice(lines, tmpl.varying[keys[1]].at) end
    end
    return own, tmpl, src, lines
end

--- rename a rendered function's HEADER from `from` to `to`: the name is outside every hole (the body is what the
--- family abstracts), so a text rendered from ANOTHER member's donor carries that member's name. Only the first
--- line is touched, and only a plain occurrence of the old name. -> text | nil, why
local function rename_header(text, from, to)
    if from == to then return text end
    local nl = text:find('\n', 1, true)
    local head, rest = nl and text:sub(1, nl - 1) or text, nl and text:sub(nl) or ''
    local a, b = head:find(from, 1, true)
    if not a then return nil, ('cannot locate the function name %s on its first line'):format(from) end
    return head:sub(1, a - 1) .. to .. head:sub(b + 1) .. rest
end

--- Render member j's NEW source text for a propagated edit.
---@param fam table     the family record
---@param P table       a `family_propagate` result (carries new_template and the parsed edit)
---@param i number      the member the edit was made to
---@param text string   member i's edited text
---@param j number      the member to render
---@param change table  { holes = { [h] = true } (holes j takes from the edit), template = bool, values = V (j's
---                     predicted values under the new template) }
---@return table|nil { text, at, file, id } | nil, why
function M.family_member_text(fam, P, i, text, j, store, change, anchors)
    local A = require('cartograph.algebra').load()
    if not A then return nil, 'algebra unavailable' end
    -- (an empty run answers its candidate positions as the third value: the caller makes them decisions, CART-1155)
    local own, tmpl_j, src_j, lines_j = own_hole_texts(fam, store, j, anchors)
    if not own then return nil, tmpl_j, src_j end
    local body = (P.new_template and P.new_template.body) or fam.template.body
    -- the new value texts, read off the EDITED text at each hole's span
    local etext = as_lines(text)
    local esites, ewhy, ecands = hole_sites(body, P.edited, anchors)
    if not esites then return nil, 'the edit does not walk against the template: ' .. tostring(ewhy), ecands end
    local edited = {}
    for h, occs in pairs(esites) do
        local ext = occs[1] and M.term_extent(occs[1])
        edited[h] = ext and slice(etext, ext) or nil
    end
    local out
    if not change.template then
        local subs = {}
        for key, v in pairs(tmpl_j.varying) do
            if change.holes[v.hole] then
                if not edited[v.hole] then return nil, ('the edit gives hole %s no source text'):format(v.hole) end
                subs[key] = edited[v.hole]
            else
                subs[key] = slice(lines_j, v.at)
            end
        end
        local r, rwhy = M.render(tmpl_j, subs, src_j, { unverified = true })
        if not r then return nil, rwhy end
        out = r
    else
        -- the surface check: j rendered from i's ORIGINAL text with j's own hole texts must BE j
        local _, tmpl_i, src_i = own_hole_texts(fam, store, i, anchors)
        if not tmpl_i then return nil, 'the origin has no renderable template' end
        if j ~= i then
            local isubs = {}
            for key, v in pairs(tmpl_i.varying) do
                if own[v.hole] == nil then return nil, ('member has no text for hole %s'):format(v.hole) end
                isubs[key] = own[v.hole]
            end
            local ident = M.render(tmpl_i, isubs, src_i, { unverified = true })
            ident = ident and rename_header(ident, tmpl_i.donor.name, tmpl_j.donor.name)
            local mine = slice(lines_j, tmpl_j.donor.at)
            if ident ~= mine then
                return nil, 'its text outside the holes differs from the origin\'s (comments, layout or erased surface) — '
                    .. 'rendering it from the edited text would overwrite that'
            end
        end
        -- the edited text as the donor: its holes' spans, in its own coordinates
        local varying, n = {}, #etext
        for h, occs in pairs(esites) do
            for _, o in ipairs(occs) do
                local ext = M.term_extent(o)
                if not ext then return nil, ('hole %s has no span in the edited text'):format(h) end
                local key = span_key(ext)
                if not varying[key] then varying[key] = { at = ext, kind = o.k or 'value', hole = h } end
            end
        end
        local tmpl_e = { alignable = true, unkeyed = 0, varying = varying,
            donor = { at = { start = { line = 0, char = 0 }, ['end'] = { line = n - 1, char = #(etext[n] or '') } } } }
        local subs = {}
        for key, v in pairs(varying) do
            if change.holes[v.hole] then subs[key] = slice(etext, v.at)
            elseif own[v.hole] ~= nil then subs[key] = own[v.hole]
            else return nil, ('member has no text for hole %s'):format(v.hole) end
        end
        local r, rwhy = M.render(tmpl_e, subs, text, { unverified = true })
        if not r then return nil, rwhy end
        -- the edited text is the ORIGIN's: its header names the origin
        local rn, nwhy = rename_header(r, tmpl_i.donor.name, tmpl_j.donor.name)
        if not rn then return nil, nwhy end
        out = rn
    end
    -- the check: reparsed, the render must be EXACTLY the predicted instance
    local nd = store.node(tmpl_j.donor.id)
    local lang = expr.lang_of(nd.file)
    local eo, pwhy = expr.of_text(out, lang, { method = nd.kind == 'method' or nil })
    if not eo then return nil, 'the rendered member does not reparse: ' .. tostring(pwhy) end
    local _, _, _, exprs, locals = fn_rows(eo)
    local got = require('cartograph.algebra').fn_term { exprs = exprs, locals = locals }
    local want = change.values and A.instantiate(P.new_template or fam.template, change.values, fam.env).term -- (CART-1618)
    if not (got and want and A.eq(got, want)) then
        return nil, 'the rendered member reparsed to something other than its predicted values'
    end
    return { text = out, at = tmpl_j.donor.at, file = nd.file, id = nd.id, name = nd.name }
end

-- ── the VIRTUAL-STEP LADDER: a SEQUENCE of edits, none of them written ──────
--
-- ★★★ `family_edit` APPLIES ONE EDIT; THIS FOLDS A LOG. The difference is not
-- convenience — it is the thing CART-0920 is missing. A composition needs to ask
-- "what is the state after steps 1..k", and until something folds an edit log
-- there is no such state to ask about: there is a template before, a template
-- after, and nothing in between.
--
-- ★★ THE ARROW IS `replay_edit`, AND IT READS THE ALGEBRA'S OWN LOG FORMAT. Each
-- of the five edits records its op into `T.edits` (`edited(T, op)` copies the
-- template and appends), so an op is a VALUE that can be carried, stored and
-- replayed against a different template. `replay_edit` dispatches SEVEN ops —
-- the five moves plus `rewrite` and `join` — which is two more than
-- `family_edit` can spell, so a log may legitimately contain steps this tree
-- cannot yet author.
--
-- ⚠ THE VALUES MIGRATE AT EVERY STEP, AND THE RESULT IS SPARSE. `migrate` keys
-- kept members by their ORIGINAL index, so the surviving set only ever shrinks
-- and index k means the same member at every rung. Carrying a DENSE list forward
-- would silently renumber the family halfway down the ladder.
--
-- ⚠ AND A REFUSAL STOPS THE FOLD RATHER THAN SKIPPING THE STEP. Step k+1 is
-- defined against the state step k produced; continuing past a refusal would
-- compute a rung that no sequence of edits reaches.

--- Fold a sequence of recorded edits onto a family, returning the state after
--- EACH step. Writes nothing and mutates neither the family nor its template.
---
--- @param fam table   a family record
--- @param ops table   a list of recorded ops (`T.edits` entries: {op=..., ...})
--- @param opts table|nil  { env }
--- @return table|nil steps, string|nil why
--- steps = { { i, op, template, values, kept, dropped, refused, why } }
function M.family_steps(fam, ops, opts)
    opts = opts or {}
    if type(fam) ~= 'table' or type(fam.template) ~= 'table' then
        return nil, 'not a family record'
    end
    -- ★★ A LADDER THAT CLAIMS TO BE SERIALIZED IS GATED; A BARE LIST IS NOT
    -- (CART-0922). An in-process list of ops has no provenance question — it was
    -- built by the caller a moment ago. A table carrying `ops` is an ARTIFACT,
    -- and `replay_edit` EXECUTES what it holds, so it must say which meanings it
    -- was recorded under. ⚠ `ops` present and `version` absent is the dangerous
    -- shape and is refused by name: it LOOKS serialized and cannot prove it.
    if type(ops) == 'table' and ops.ops ~= nil then
        local okv, vwhy = require('cartograph.schema').replayable('ladder', ops.version)
        if not okv then return nil, vwhy end
        ops = ops.ops
    end
    if type(ops) ~= 'table' or #ops == 0 then return nil, 'no edits to replay' end
    local alg = require 'cartograph.algebra'
    local A, why = alg.load()
    if not A then return nil, 'algebra unavailable: ' .. tostring(why) end
    if not A.replay_edit then return nil, 'this algebra has no replay_edit' end

    local T, Vs = fam.template, fam.values
    local steps = {}
    for k, op in ipairs(ops) do
        if type(op) ~= 'table' or op.op == nil then
            return nil, ('step %d is not a recorded edit (no `op` field)'):format(k)
        end
        local T2, rwhy = A.replay_edit(T, op)
        if not T2 then
            -- ★ THE REFUSAL IS A RUNG, NOT AN ERROR. The ladder up to here is
            -- real and the caller may well want it; what it may not do is
            -- pretend step k happened.
            steps[#steps + 1] = { i = k, op = op, refused = true,
                why = ('%s: %s'):format(tostring(op.op), tostring(rwhy)) }
            return steps
        end
        local okm, mig = pcall(A.migrate, T, T2, Vs, opts.env or fam.env) -- (CART-1618)
        if not okm or not mig then
            steps[#steps + 1] = { i = k, op = op, refused = true,
                why = ('%s: migrate failed: %s'):format(tostring(op.op), tostring(mig)) }
            return steps
        end
        -- name who fell out, on the same terms `family_edit` does: indices are
        -- correct and unusable
        local dropped = {}
        for _, d in ipairs(mig.dropped or {}) do
            local m = (fam.members or {})[d.i]
            dropped[#dropped + 1] = { i = d.i, why = d.why, op = d.op,
                name = m and m.name, file = m and m.file }
        end
        steps[#steps + 1] = { i = k, op = op, template = mig.template,
            values = mig.values, kept = mig.kept, dropped = dropped }
        T, Vs = mig.template, mig.values
    end
    return steps
end

--- Stamp a list of recorded edits as a LADDER, the serializable form
--- `family_steps` will accept back. One place writes the version, so a new
--- writer cannot forget the field (CART-0922).
--- @param ops table a list of recorded ops
--- @return table ladder { version, ops }
function M.ladder(ops)
    return require('cartograph.schema').stamp('ladder', { ops = ops })
end

--- ★★ THE INDEX BUILDS UNDER A TIGHTER GC PACE (CART-2330). Building the per-function index churns one expr.of per
--- function, and at LuaJIT's default pace (pause 200: the heap may DOUBLE before a cycle starts) the garbage outruns
--- the collector. MEASURED on our own lua/ (10,415 records), 3 GB cgroup:
---   live: store 180 MB, index 610 MB (exprs; their source spans alone ~350 MB), exact +60-90 MB, near +480 MB
---     (its per-row terms ~360 MB).
---   peak at the default pace: tools/clones.lua exact 2.83 GB; --near and MCP clones_find KILLED at 3.15 GB.
---   peak at pause 100 / stepmul 400: exact 1.65 GB, near ~2.2 GB, same answers.
--- ⚠ NOT A SMALLER INDEX: near reads everything the index keeps. align_relative reads the row terms for every
--- candidate pair (~47k on lua/) and the hole analysis reads the spans. What it does NOT read — lines, params — is
--- 7 MB. Dropping either big block means recomputing it per pair: a redesign, not a trim.
--- ⚠ SCOPED, AND RESTORED ON EVERY EXIT (an error too): the MCP server is a long-lived process with its own pace.
--- A nested call keeps the outer caller's saved values, so the outermost entry restores what it found.
local HEAVY = { 'coverage', 'exact', 'near', 'near_of', 'index_blindspot', 'subterms', 'blocks', 'row_drift' }
local function paced(fn)
    return function (...)
        local pause = collectgarbage('setpause', 100)
        local stepmul = collectgarbage('setstepmul', 400)
        local r = { pcall(fn, ...) }
        collectgarbage('setpause', pause)
        collectgarbage('setstepmul', stepmul)
        if not r[1] then error(r[2], 0) end
        return unpack(r, 2, table.maxn(r))
    end
end
for _, k in ipairs(HEAVY) do M[k] = paced(assert(M[k], k)) end

return M
