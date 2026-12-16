-- dispatchtab — WHAT A `T[k](...)` CAN RUN: the arms of the table literal T names (CART-0470).
-- @langs lua python
--
-- ★ A DICT OF CALLABLES IS A SWITCH (the user: "I create switch statements in python as Dict<KeyType, lambda ...>").
-- `handlers[op](x)` is a call the graph marks `dynamic` — the callee is runtime state — but the tree states the answer:
-- `handlers` is a module-level table literal whose values are functions. The literal alone is a hint (greenspun's
-- `dispatch_tables` counts those); the READ SITE that indexes it and calls the result is the evidence. Same house rule
-- as erldispatch (CART-1130): represent the SET, hedged, with its provenance — never choose one.
--
-- THE JOIN IS BY BINDING, NEVER BY SPELLING. The call is joined to the table through the extractor's own `use` edge
-- from the calling function to the var — the one whose site is the call's root and which reads it INDEXED (flds `[]`).
-- The extractor mints that edge only where the name binds to the module var: `function f(H, k) return H[k]() end`
-- (a parameter) and a python `def f(OPS, op)` make no such edge, so they join nothing.
--
-- CLOSED OR OPEN — the set is complete only when nothing else can put an arm in. The var's use edges, every file:
--   any field WRITE (`H.x = f`, `H[k] = f`: flds % 4 >= 2, or a global write) -> open
--   the whole value used (`register(H)`, `return H`, `local h = H`: flds[''] or an edge without flds) -> open
--   (a FORWARD-DECLARED table, `local h; … h = { … }`, is no exception: the bare declaration binds and reads nothing,
--   CART-2136 — it had been recorded as a whole-value read, so every such table read open)
-- An open table's arms are a LOWER BOUND; the edges say so (`pop.closed = false`).
--
-- THE ARMS. A key's value `{ ref = name }` is the unique same-file function of that name; a function literal is the
-- field def the extractor minted for it (lua's `c = function … end` -> a node named c inside the literal). Anything
-- else — python's `lambda` (never minted), a ref this file does not define (an import) — is an UNNAMED arm: counted
-- on the row, never dropped, and the set is then not complete either.
--
-- WHAT IT WRITES: one `ref` edge per (caller function, arm), site = the call, `inferred` (~: a population is not a
-- proof of which arm runs), `dyn = true`, `pop = { rule = 'dispatch-table', tables = { <var id> … }, closed }`. The CALL stays
-- dynamic: its disposition is unchanged, the edges are a relation over it. ⚠ SESSION-LIVE, a post-pass like
-- erldispatch: the gate, which reads extraction, does not see these edges.
-- NOT HERE (CART-0470's other halves): the altitude / row layout (UI), and the switch-exhaustiveness lints (dead arm,
-- missing case, two tables on one key type that disagree).
--
-- ★ THE SAME POPULATION, THREE MORE SPELLINGS (CART-2339; the dispatch-through-data report §4.1-4.3, F1-F3). The call
-- that reads the table need not BE `T[k](...)`:
--   F1  `pcall(T[k], ...)` / `xpcall(T[k], ...)` — the builtin's first argument is the callee (adapters.lua:96);
--   F2  `T[k].run(...)` — the arm is a table and the call reaches its field: agent.lua's verb table, `run = v_x` at
--       depth 2; and FIELD-DEFINED arms, `function T.x ... end` instead of a literal (libdiff's M.FAMILIES);
--   F3  `local v = T[k]; v(...)` / `v.run(...)` / `pcall(v.run, ...)` — through a local with ONE assignment in the
--       function; a local assigned again (or a parameter) is not followed, and is counted (`alias_refused`).
-- The forms are read off the EXTRACTOR'S tree at the call (the syntax: which expression is the callee, which local
-- holds which read), and joined to the table exactly as F0 is — through the indexed-read use edge at the base name's
-- own site, so a shadowing local or a parameter still joins nothing. Arms: a literal's (at depth 2, its arm's field
-- `run`), plus every top-level `function T.x` in T's file (a definition only READS T: the closed rule is unchanged). A
-- PATH table (`M.FAMILIES[k]`: no var of its own) has only field-defined arms, and is OPEN — writes into it are not
-- visible as fields of M. A literal TRUNCATED at LIT_ITEMS (the var's `dtrunc`) is no complete roster: OPEN.
--
-- ★ ITERATE AND CALL (CART-2340; the report's §4.4, FI): `for _, p in ipairs(M.PASSES) do p.run(x) end`, and `h(x)` /
-- `pcall(p.run, x)` in such a loop. No key is chosen, so the population is EVERY arm the iterator visits — `pairs` all of
-- them, `ipairs` the positional ones — under its own rule, `dispatch-table-all`. The loop is the nearest one around the
-- call that binds the name as its VALUE; a name declared or assigned anywhere else in the function is not followed. The
-- table is handed whole to the iterator, so by the rule above it reads OPEN.
--
-- ★ WHAT THIS PASS COULD NOT FOLLOW IS RECORDED, NOT ONLY COUNTED (CART-2345): `stats.gaps`, made by dispatchgaps.lua —
-- an arm whose ref has no node here, a read through a local assigned again, a root that is a parameter / a call's
-- result / a require. Each names the functions it MAY reach; none is an edge.
-- A table a REGISTRAR fills (`M.OPS = {}`, `M.OPS[name] = def`) has its arms at the registrar's calls: dispatchreg.lua,
-- run from here over the same state, rule `registry` (CART-2342). A required MODULE indexed by a key (`M[k](…)`) has what
-- its file returns: dispatchmod.lua, rule `module-record` (CART-2348).
local M = {}

--- the population rules this pass mints (a second attach drops them first)
M.RULES = { ['dispatch-table'] = true, ['dispatch-table-all'] = true, registry = true,
    ['module-record'] = true }

local atr = require 'cartograph.at'
local tsutil = require 'cartograph.spec.tsutil'
local function pos_key(from, at)
    if not at then return nil end
    return tostring(from) .. '\31' .. atr.sl(at) .. '\31' .. atr.sc(at)
end

-- the depth-1 arms of a var's literal data: { key, ref? , fn? (a function literal) }
local function arms_of(v)
    local out = {}
    if type(v.data) ~= 'table' then return out end
    for k, x in pairs(v.data) do
        if type(x) == 'table' and (x.ref or x.expr == 'function') then
            out[#out + 1] = { key = tostring(k), raw = k, ref = x.ref, fn = x.expr == 'function' or nil }
        end
    end
    table.sort(out, function (a, b) return a.key < b.key end)
    return out
end

function M.attach(data)
    local stats = { sites = 0, tables = 0, closed = 0, open = 0, edges = 0, unnamed = 0, rows = {} }
    if not data or not data.calls then data.dispatchtab = stats; return stats end
    -- idempotence: drop what a previous attach minted
    if data.dispatchtab and data.edges then
        local keep = {}
        for _, e in ipairs(data.edges) do
            if not ((e.pop and M.RULES[e.pop.rule]) or e.dkey) then keep[#keep + 1] = e end
        end
        data.edges = keep
    end
    -- the table vars (a DYNAMIC key needs two arms or more — one callable is a value, not a switch; a LITERAL key selects
    -- one arm, so one is enough) and every same-file function by name
    local tables, fns, vars, tables2 = {}, {}, {}, {}
    for _, n in ipairs(data.nodes or {}) do if n.kind == 'var' then vars[n.id] = n end end
    local owned = {} -- file -> owner path -> { function node … }: the field-defined members (`function T.x`, `T:x`)
    for _, n in ipairs(data.nodes or {}) do
        if (n.kind == 'function' or n.kind == 'method') and n.file and not n.torn and not n.decl and type(n.name) == 'string' then
            local own, mem = n.name:match('^(.+)[%.:]([%a_][%w_]*)$')
            if own then
                local f = owned[n.file] or {}; owned[n.file] = f
                local l = f[own] or {}; f[own] = l
                l[#l + 1] = { key = mem, node = n }
            end
        end
    end
    for _, n in ipairs(data.nodes or {}) do
        if n.kind == 'var' and (type(n.data) == 'table' or (owned[n.file] and owned[n.file][n.name])) then
            local arms = type(n.data) == 'table' and arms_of(n) or {}
            for _, o in ipairs(owned[n.file] and owned[n.file][n.name] or {}) do arms[#arms + 1] = { key = o.key, node = o.node } end
            if #arms >= 1 then tables[n.id] = { var = n, arms = arms } end
            -- (the DEPTH-2 roster: entries that are tables, `{ one = { run = f } }` — reached only through a field of the
            -- arm, `T[k].run(...)`; F0 never calls a table, CART-2339)
            if type(n.data) == 'table' then
                local sub = {}
                for k, x in pairs(n.data) do if type(x) == 'table' and not x.ref and not x.expr then sub[#sub + 1] = { key = tostring(k), raw = k } end end
                table.sort(sub, function (a, b) return a.key < b.key end)
                if #sub >= 1 then tables2[n.id] = { var = n, arms = sub } end
            end
        elseif (n.kind == 'function' or n.kind == 'method') and n.file and not n.torn and not n.decl then
            local f = fns[n.file] or {}
            fns[n.file] = f
            local l = f[n.name] or {}
            f[n.name] = l
            l[#l + 1] = n
            f._all = f._all or {}
            f._all[#f._all + 1] = n
        end
    end
    -- (no early exit on an empty table set: a PATH roster, `M.VERBS = { … }`, has no var to find here — _forms reads it)
    -- (a function NESTED in another is that function's local: a module-level table's `{ a = f }` cannot name it)
    local function nested(n)
        local r = n.range
        for _, o in ipairs(fns[n.file] and fns[n.file]._all or {}) do
            local q = o.range
            if o ~= n and q and r and (q.start.line < r.start.line or (q.start.line == r.start.line and q.start.char < r.start.char))
                and (q['end'].line > r['end'].line or (q['end'].line == r['end'].line and q['end'].char >= r['end'].char)) then
                return true
            end
        end
        return false
    end
    -- (a caller -> arm pair the graph ALREADY holds as a call edge gets no hedged copy: it would add nothing to the
    -- relation and lower the pair's tier)
    local called = {}
    for _, e in ipairs(data.edges or {}) do
        if e.kind == 'ref' and not e.pop then called[e.from .. '\31' .. e.to] = true end
    end
    -- closedness, and the INDEXED reads by site
    local open, reads = {}, {}
    for vid, t in pairs(tables) do if t.var.dtrunc then open[vid] = true end end -- (cut at LIT_ITEMS: CART-2339)
    for vid, t in pairs(tables2) do if t.var.dtrunc then open[vid] = true end end
    for _, e in ipairs(data.edges or {}) do
        local t = e.kind == 'use' and (tables[e.to] or tables2[e.to])
        if t then
            if not e.flds or e.gw then open[e.to] = true end
            for f, v in pairs(e.flds or {}) do
                if f == '' or v % 4 >= 2 or v >= 4 then open[e.to] = true end
            end
            -- (every site of the var, with the fields its edge reads: `[]` for a computed key, the key itself for a literal
            -- one — `OPS['add']` reads field `add`)
            for _, at in ipairs(e.at or {}) do
                local k = pos_key(e.from, at)
                if k then reads[k] = e end
            end
        end
    end
    -- each table's arm targets, resolved once
    local function targets(t)
        if t.targets then return t.targets, t.unnamed end
        local v, out, unnamed = t.var, {}, 0
        t.unref = {} -- (the arms with a REF and no node: dispatchgaps names them, CART-2345)
        local f = fns[v.file] or {}
        local r = v.range
        for _, a in ipairs(t.arms) do
            local to
            if a.node then
                -- (a field-defined arm IS its node — unless nested in another function: then it is no top-level member)
                if not nested(a.node) then to = a.node.id end
            elseif a.ref then
                -- (a dotted ref may name a method DEFINED with a colon: `{ [2] = Lib.CompressLZW }` against
                -- `function Lib:CompressLZW` — one function, two spellings)
                local l = f[a.ref] or f[(a.ref:gsub('%.([%a_][%w_]*)$', ':%1'))]
                if l and #l == 1 and not nested(l[1]) then to = l[1].id end
            else
                -- (a function literal: the field def minted INSIDE the literal under the key's name — exactly one)
                local hit
                for _, n in ipairs(f[a.key] or {}) do
                    local nl = n.range and n.range.start.line
                    if nl and r and nl >= r.start.line and nl <= r['end'].line then
                        if hit then hit = false; break end
                        hit = n
                    end
                end
                to = hit and hit.id or nil
            end
            if to then out[#out + 1] = { key = a.key, to = to } else
                unnamed = unnamed + 1
                if a.ref then t.unref[#t.unref + 1] = { key = a.key, ref = a.ref } end
            end
        end
        t.targets, t.unnamed = out, unnamed
        return out, unnamed
    end
    local seen = {}
    -- (a dispatch read of table `tid` whose arms `unref` have no node -> raw, one record per table, member and key)
    local unrefs = {}
    local function read_unref(tid, v, member, unref, c)
        for _, u in ipairs(unref or {}) do
            local k = tid .. '\31' .. (member or '') .. '\31' .. u.key
            local g = unrefs[k]
            if not g then
                g = { table = tid, name = v.name, file = v.file, line = v.range and v.range.start.line, member = member,
                    key = u.key, ref = u.ref, reads = {} }
                unrefs[k] = g; unrefs[#unrefs + 1] = g
            end
            g.reads[#g.reads + 1] = { file = c.file, line = c.line, call = c.full or c.callee }
        end
    end
    -- ★ A LITERAL KEY SELECTS ONE ARM (CART-2139). python's `OPS['add'](x)` is no dynamic call (CART-0345) and its text
    -- names no def, so extraction stamped it external no-def — a wrong fact: the arm is this file's function. Joined the
    -- same way (the indexed-read use edge at the call's root), the key's arm RESOLVES the call, hedged unless the table
    -- is closed, like xlang's single handler. A key whose arm has no node, or no arm at all, is a frontier, not external.
    -- (lua keys `t['k']` as `t.k` at extraction, d94ccb1b, so its calls never reach here.) Never over a resolution
    -- something else made.
    stats.keyed = 0
    for _, c in ipairs(data.calls) do
        local root, key = nil, nil
        if not c.dynamic and type(c.callee) == 'string' and (c.to == nil or c.prov == 'dispatch-key') then
            root, key = c.callee:match('^([%a_][%w_]*)%[["\']([^"\']+)["\']%]$')
        end
        local from = c.fn or c.file
        local ue = root and c.at and reads[pos_key(from, c.at)]
        local vid = ue and ue.to
        local t = vid and tables[vid]
        if t and t.var.name == root then
            local tg = targets(t)
            local closed = not open[vid]
            local to, present = nil, false
            for _, a in ipairs(t.arms) do if a.key == key then present = true end end
            for _, a in ipairs(tg) do if a.key == key then to = a.to end end
            stats.keyed = stats.keyed + 1
            c.refused = nil
            if to then
                c.to, c.prov, c.ext = to, 'dispatch-key', nil
                c.inferred = (not closed) or nil
                local k = from .. '\31' .. to
                if not called[k] then
                    local e = seen['k\31' .. k]
                    if not e then
                        e = { from = from, to = to, kind = 'ref', at = {}, inferred = (not closed) or nil, dkey = vid }
                        seen['k\31' .. k] = e
                        data.edges[#data.edges + 1] = e
                    end
                    e.at[#e.at + 1] = c.at
                end
            else
                c.to, c.prov, c.inferred = nil, nil, nil
                c.ext = { disp = 'frontier', why = present and 'unnamed-arm' or 'no-arm' }
                for _, u in ipairs(t.unref) do if u.key == key then read_unref(vid, t.var, nil, { u }, c) end end
            end
            stats.rows[#stats.rows + 1] = { file = c.file, line = c.line, call = c.callee, table = vid, key = key,
                to = to, closed = closed, missing = not present or nil }
        end
    end
    for _, c in ipairs(data.calls) do
        local root = c.dynamic and type(c.callee) == 'string' and c.callee:match('^([%a_][%w_]*)%[')
        local from = c.fn or c.file
        local ue = root and c.at and reads[pos_key(from, c.at)]
        local vid = ue and ue.flds and ue.flds['[]'] and ue.to
        local t = vid and tables[vid]
        if t and t.var.name == root and #t.arms >= 2 then
            local tg, unnamed = targets(t)
            local closed = not open[vid]
            stats.sites = stats.sites + 1
            stats[closed and 'closed' or 'open'] = stats[closed and 'closed' or 'open'] + 1
            read_unref(vid, t.var, nil, t.unref, c)
            if not t.counted then t.counted = true; stats.tables = stats.tables + 1; stats.unnamed = stats.unnamed + unnamed end
            -- (an arm that IS the caller stays: recursion through the table — an interpreter's eval in its own table)
            for _, a in ipairs(tg) do
                local k = from .. '\31' .. a.to
                local e = seen[k]
                if called[k] then
                    -- (already a call edge: see above)
                elseif not e then
                    e = { from = from, to = a.to, kind = 'ref', at = {}, inferred = true, dyn = true,
                        pop = { rule = 'dispatch-table', tables = { vid }, closed = closed } }
                    seen[k] = e
                    data.edges[#data.edges + 1] = e
                    stats.edges = stats.edges + 1
                elseif not vim.tbl_contains(e.pop.tables, vid) then
                    -- (one edge per caller and arm: an arm two tables share, reached through both, names both —
                    -- and is a complete population only if every one of them is closed)
                    e.pop.tables[#e.pop.tables + 1] = vid
                    e.pop.closed = e.pop.closed and closed
                end
                if e then e.at[#e.at + 1] = c.at end
            end
            stats.rows[#stats.rows + 1] = { file = c.file, line = c.line, call = c.callee, table = vid,
                arms = #t.arms, named = #tg, unnamed = unnamed, closed = closed,
                complete = closed and unnamed == 0 }
        end
    end
    local st = { tables = tables, owned = owned, open = open, called = called, seen = seen,
        targets = targets, nested = nested, fns = fns, vars = vars, tables2 = tables2, read_unref = read_unref,
        unrefs = unrefs, aliased = {} }
    -- one hedged edge per (caller, arm) pair, its sites and its tables merged; a pair the graph already holds gets none
    function st.mint(c, to, tid, rule, closed, via)
        local from = c.fn or c.file
        local k = from .. '\31' .. to
        local e = seen[k]
        if called[k] then return end -- (already a call edge)
        if not e then
            e = { from = from, to = to, kind = 'ref', at = {}, inferred = true, dyn = true,
                pop = { rule = rule, tables = { tid }, closed = closed, via = via } }
            seen[k] = e
            data.edges[#data.edges + 1] = e
            stats.edges = stats.edges + 1
        elseif not vim.tbl_contains(e.pop.tables, tid) then
            e.pop.tables[#e.pop.tables + 1] = tid
            e.pop.closed = e.pop.closed and closed
        end
        e.at[#e.at + 1] = c.at
    end
    M._forms(data, stats, st)
    stats.registry = require('cartograph.dispatchreg').attach(data, st)
    st.registry = stats.registry
    stats.modrecord = require('cartograph.dispatchmod').attach(data, st)
    stats.gaps = require('cartograph.dispatchgaps').attach(data, st)
    data.dispatchtab = stats
    return stats
end

-- (F1-F3, CART-2339 — see the header) the expression a call dispatches through: pcall's first argument, else the
-- callee; then through ONE single-assignment local. -> { base = node, member = field name | nil, via = … } | nil, why
local CALLEE_ARG = { pcall = true, xpcall = true }
-- (the lua node types F1-F3 are read off, tabled: this module also speaks python, whose forms are not handled here)
local LUA_IDX = { bracket_index_expression = true }
local LUA_DOT = { dot_index_expression = true }
local LUA_ASSIGN = { assignment_statement = true }
local LUA_VARLIST = { variable_list = true }
local LUA_TABLE = { table_constructor = true }
local LUA_CALL = { function_call = true }
local function text(n, src) return vim.treesitter.get_node_text(n, src) end
local function strip(e) -- (a parenthesized expression is its inner one)
    while e and e:type() == 'parenthesized_expression' do e = e:named_child(0) end
    return e
end
-- every name a function's body DECLARES or ASSIGNS, in one walk -> name -> { init = node | nil, decls, why, indexed }:
-- `init` the ONE `local v = <init>` when v is declared once and never assigned again; `why` names what stops it
-- (reassigned / parameter / loop-variable / redeclared); `indexed` = some assignment gives v an indexed read — only
-- those refusals are counted: a parameter or a callback local is no dispatch at all
local function scan_names(fnode, src)
    local m = {}
    -- (`at`: every line that gives the name a value or declares it; `reads`: the indexed reads among them — the
    -- binding sites a refused alias cites, CART-2345)
    local function rec(name, at)
        local r = m[name]
        if not r then r = { decls = 0, at = {}, reads = {} }; m[name] = r end
        if at then r.at[#r.at + 1] = (at:start()) end
        return r
    end
    local function idx(v) v = strip(v); return v and LUA_IDX[v:type()] and v end
    local function each_name(list, fn)
        for i = 0, (list and list:named_child_count() or 0) - 1 do
            local v = list:named_child(i)
            if v:type() == 'identifier' then fn(text(v, src), i, v) end
        end
    end
    local function walk(n)
        local t = n:type()
        if t == 'variable_declaration' then
            local asg
            for _, c in tsutil.inext, n, -1 do if LUA_ASSIGN[c:type()] then asg = c end end
            if asg then
                local vl, el = asg:named_child(0), asg:named_child(1)
                each_name(vl, function (nm, i, v)
                    local r = rec(nm, v)
                    r.decls = r.decls + 1
                    r.init = el and el:named_child(i) or nil
                    local x = r.init and idx(r.init)
                    if x then r.indexed = true; r.reads[#r.reads + 1] = x end
                end)
                if el then walk(el) end
            else
                for _, c in tsutil.inext, n, -1 do
                    if c:type() == 'identifier' then local r = rec(text(c, src), c); r.decls = r.decls + 1; r.init = nil end
                    if c:named() and c:type() ~= 'identifier' then
                        each_name(c, function (nm, _, v) local r = rec(nm, v); r.decls = r.decls + 1; r.init = nil end)
                    end
                end
            end
            return
        end
        if LUA_ASSIGN[t] then
            local el = n:named_child(1)
            each_name(n:named_child(0), function (nm, i, v)
                local r = rec(nm, v)
                r.why = 'reassigned'
                local x = el and el:named_child(i) and idx(el:named_child(i))
                if x then r.indexed = true; r.reads[#r.reads + 1] = x end
            end)
        elseif t == 'parameters' then
            each_name(n, function (nm, _, v) local r = rec(nm, v); r.why = r.why or 'parameter' end)
        elseif t == 'for_generic_clause' or t == 'for_numeric_clause' then
            for _, c in tsutil.inext, n, -1 do
                if c:type() == 'identifier' then local r = rec(text(c, src)); r.why = r.why or 'loop-variable' end
                if LUA_VARLIST[c:type()] then each_name(c, function (nm) local r = rec(nm); r.why = r.why or 'loop-variable' end) end
            end
        end
        for _, c in tsutil.inamed, n, -1 do walk(c) end
    end
    walk(fnode)
    return m
end
-- the one initializer of `name` in the scanned function -> init | nil, why (reported only for an indexed alias)
local function single_init(names, name)
    local r = names[name]
    if not r then return nil end
    if r.why then return nil, r.indexed and r.why or nil end
    if r.decls ~= 1 then return nil, (r.indexed and r.decls > 1) and 'redeclared' or nil end
    return r.init, nil
end
-- (a refused alias returns its name's record as a third value, CART-2345. `f0` = also the plain `T[k](...)` — the loop
-- above owns it; dispatchgaps asks for it. `fnode` = the function's node: also a loop over a table, CART-2340)
local LUA_FOR = { for_statement = true }
local LUA_FOR_IN = { for_generic_clause = true }
local ITER = { ipairs = true, pairs = true }
-- is `nm` the builtin in this file? It is where the file binds the name nowhere, and where its one binding is the builtin
-- itself: `local ipairs, pairs = ipairs, pairs` at the chunk, the addon idiom (CART-2409). A second declaration, an
-- assignment anywhere, a declaration with no value, or any other value: no
local LUA_FN_NODE = { function_declaration = true, function_definition = true }
local LUA_SET = { assignment_statement = true }
local LUA_LOCAL = { variable_declaration = true }
local function is_builtin(root, src, nm)
    local n, is = 0, false
    local function walk(x, infn, declared)
        local ty = x:type()
        if LUA_FN_NODE[ty] then
            local f = x:field('name')[1]
            if f and text(f, src) == nm then n = n + 2 end
            infn = true
        elseif LUA_SET[ty] and not (declared and infn) then -- (a function's own local is another name)
            local l, r = x:named_child(0), x:named_child(1)
            for i = 0, (l and l:named_child_count() or 0) - 1 do
                if text(l:named_child(i), src) == nm then
                    local v = r and r:named_child(i)
                    v = v and text(v, src)
                    n = n + 1
                    is = v == nm or v == '_G.' .. nm
                end
            end
        elseif LUA_LOCAL[ty] and not infn and x:named_child(0) and LUA_VARLIST[x:named_child(0):type()] then
            for i = 0, x:named_child(0):named_child_count() - 1 do
                if text(x:named_child(0):named_child(i), src) == nm then n = n + 2 end -- (declared with no value)
            end
        end
        for i = 0, x:named_child_count() - 1 do walk(x:named_child(i), infn, LUA_LOCAL[ty] ~= nil) end
    end
    walk(root, false, false)
    return n == 0 or (n == 1 and is)
end
-- the table a loop hands the name `nm` out of, at `call` inside function node `fnode`: the nearest enclosing
-- `for _, nm in ipairs(T)` -> T's node, the iterator's name, its node | nil. A nearer loop that binds nm any other way
-- (its key, a numeric for, another iterator) stops the search: that loop is what nm is
local function loop_table(call, nm, fnode, src)
    local x = call:parent()
    while x and not x:equal(fnode) do
        if LUA_FOR[x:type()] then
            local cl = x:field('clause')[1]
            local generic = cl and LUA_FOR_IN[cl:type()]
            local vars, exprs, at = generic and cl:named_child(0), generic and cl:named_child(1), nil
            for i = 0, (vars and vars:named_child_count() or 0) - 1 do
                if text(vars:named_child(i), src) == nm then at = i end
            end
            if at then
                local it = exprs:named_child_count() == 1 and strip(exprs:named_child(0))
                local f = at == 1 and it and LUA_CALL[it:type()] and it:field('name')[1]
                local args = f and ITER[text(f, src)] and it:field('arguments')[1]
                local t = args and args:named_child_count() == 1 and strip(args:named_child(0))
                if t then return t, text(f, src), f end
                return nil
            elseif cl and not generic then
                local v = cl:field('name')[1]
                if v and text(v, src) == nm then return nil end
            end
        end
        x = x:parent()
    end
    return nil
end
local function dispatch_expr(call, names, src, f0, fnode)
    local callee = call:field('name')[1]
    if not callee then return nil end
    local e, via = strip(callee), nil
    if e:type() == 'identifier' and CALLEE_ARG[text(e, src)] then
        local args = call:field('arguments')[1]
        e = args and strip(args:named_child(0))
        via = 'pcall'
        if not e then return nil end
    end
    local member
    if LUA_DOT[e:type()] then
        local inner = strip(e:field('table')[1])
        if inner and (LUA_IDX[inner:type()] or inner:type() == 'identifier') then
            member = text(e:field('field')[1], src)
            e = inner
        end
    end
    if e and e:type() == 'identifier' and names then
        -- (through a local: `local v = T[k]`, exactly once in this function, never assigned again)
        local nm = text(e, src)
        local rec = names[nm]
        if fnode and rec and rec.why == 'loop-variable' and rec.decls == 0 then
            local t, each, f = loop_table(call, nm, fnode, src)
            if t and not names[each] then return { base = t, member = member, via = 'each', each = each, iter = f } end
        end
        local init, why = single_init(names, nm)
        if not init then return nil, why and ('alias:' .. why) or nil, why and { name = nm, member = member, rec = names[nm], why = why } end
        e, via = strip(init), (via and (via .. '+alias') or 'alias')
    end
    if not (e and LUA_IDX[e:type()]) then return nil end
    if via == nil and member == nil and not f0 then return nil end -- (`T[k](...)` itself: F0, the loop above)
    return { base = strip(e:field('table')[1]), key = strip(e:field('field')[1]), member = member, via = via or (member and 'depth2') or 'f0' }
end
M._scan_names, M._dispatch_expr, M._strip, M._pos_key = scan_names, dispatch_expr, strip, pos_key

--- the extended forms (CART-2339) over the shared state of M.attach
function M._forms(data, stats, st)
    stats.forms, stats.alias_refused = 0, 0
    -- (candidates: the functions that READ a table's computed key — the use edge F0 joins through — or a field of a
    -- var that owns a PATH of field-defined members, `M.FAMILIES`. Only their calls are parsed)
    local uses, cand = {}, {}
    -- (a var's fields WRITTEN at file level — `M.VERBS = { … }`: the file's own use edge, a write bit — may hold a
    -- literal roster the graph did not keep)
    local filew = {}
    for _, e in ipairs(data.edges or {}) do
        local vn = e.kind == 'use' and e.flds and st.vars[e.to]
        if vn and e.from == vn.file then
            for f, m in pairs(e.flds) do
                if f ~= '' and f ~= '[]' and m % 4 >= 2 then
                    local w = filew[e.to] or {}; filew[e.to] = w; w[f] = true
                end
            end
        end
    end
    for _, e in ipairs(data.edges or {}) do
        if e.kind == 'use' and e.flds and e.from then
            local hit = (st.tables[e.to] or st.tables2[e.to]) and e.flds['[]']
            local vn = not hit and st.vars[e.to]
            if vn then
                for f in pairs(e.flds) do
                    if (st.owned[vn.file] and st.owned[vn.file][vn.name .. '.' .. f]) or (filew[e.to] and filew[e.to][f]) then hit = true end
                end
            end
            if hit then cand[e.from] = true end
            for _, at in ipairs(e.at or {}) do
                local k = pos_key(e.from, at)
                if k then uses[k] = e end
            end
        end
    end
    -- (and the functions that ITERATE one: `ipairs(T)` / `pairs(M.T)`, off the call records, where the file has a var or
    -- a path of that name that can hold functions. The name only picks who is parsed: the loop joins by its use edge)
    local argv, callable = require 'cartograph.argv', require('cartograph.dispatchgaps').callable
    local iterable = {} -- file -> `T` / `M.T` -> true
    local function may_iterate(v, path)
        local f = iterable[v.file] or {}; iterable[v.file] = f
        f[path] = true
    end
    for vid, v in pairs(st.vars) do
        local t, t2 = st.tables[vid], st.tables2[vid]
        if (t or t2) and callable(t, t2) then may_iterate(v, v.name) end
        for f in pairs(filew[vid] or {}) do may_iterate(v, v.name .. '.' .. f) end
        for own in pairs(st.owned[v.file] or {}) do
            if own:sub(1, #v.name + 1) == v.name .. '.' then may_iterate(v, own) end
        end
    end
    for _, c in ipairs(data.calls) do
        if c.fn and ITER[c.full or c.callee] and not cand[c.fn] and iterable[c.file] then
            local a = argv.at(c, 1)
            if a and (a.k == 'local' or a.k == 'field') and iterable[c.file][a.name] then cand[c.fn] = true end
        end
    end
    local read = require('cartograph.source').text_reader(data)
    local byid = {}
    for _, n in ipairs(data.nodes or {}) do byid[n.id] = n end
    local trees = {}
    local function tree_of(file)
        local t, fresh = trees[file], false
        if t == nil then
            t, fresh = false, true
            local src = file:match('%.lua$') and read(file)
            if src then
                -- (the extractor's tree when parsecache still holds it, else one parse)
                local root = require('cartograph.parsecache').root(src, 'lua')
                if root then t = { root = root, src = src, scans = {} } end
            end
            trees[file] = t
        end
        return t or nil, fresh -- (fresh: this call parsed it; a caller that is done with it drops it)
    end
    st.drop_tree = function (file) trees[file] = nil end
    -- the enclosing function's node in the tree: the innermost function at the graph node's start
    local FN = { function_declaration = true, function_definition = true }
    local function fn_node(T, n)
        if not (n and n.range) then return nil end
        local l, c0 = atr.sl(n.range), atr.sc(n.range)
        local x = T.root:named_descendant_for_range(l, c0, l, c0)
        while x and not FN[x:type()] do x = x:parent() end
        return x
    end
    -- the arms a PATH table (`M.FAMILIES`, `M.VERBS`: no var of its own) has: its field-defined members, and the
    -- literal of its ONE top-level assignment `M.VERBS = { … }` (the graph keeps no var for it: read off the tree with
    -- the extractor's own literal reader). One record per path; a member call reads the depth-2 roster
    local paths = {}
    local TS = require('cartograph.providers.treesitter')
    local function path_literal(vn, own)
        local T = tree_of(vn.file)
        if not T then return nil end
        local hit, n = nil, 0
        for _, c in tsutil.inext, T.root, -1 do
            if LUA_ASSIGN[c:type()] then
                local vl, el = c:named_child(0), c:named_child(1)
                local tg = vl and vl:named_child_count() == 1 and vl:named_child(0)
                if tg and text(tg, T.src) == own then
                    n = n + 1
                    local v = el and el:named_child_count() == 1 and strip(el:named_child(0))
                    hit = v and LUA_TABLE[v:type()] and { node = v, stmt = c } or nil
                end
            end
        end
        if n ~= 1 or not hit then return nil end
        TS._LIT_CUT = nil
        local data = TS._litval(hit.node, T.src, TS.spec.lua, 0)
        local sr, sc, er, ec = hit.stmt:range()
        return type(data) == 'table' and { id = vn.id .. '.' .. own, name = own, kind = 'var', file = vn.file,
            data = data, dtrunc = TS._LIT_CUT or nil,
            range = { start = { line = sr, char = sc }, ['end'] = { line = er, char = ec } } } or nil
    end
    local function path_table(vn, field)
        local own = vn.name .. '.' .. field
        local id = vn.id .. '.' .. field
        local t = paths[id]
        if t == nil then
            local pv = path_literal(vn, own)
            local arms, arms2 = {}, {}
            if pv then
                arms = arms_of(pv)
                for k, x in pairs(pv.data) do
                    if type(x) == 'table' and not x.ref and not x.expr then arms2[#arms2 + 1] = { key = tostring(k), raw = k } end
                end
            end
            for _, o in ipairs(st.owned[vn.file] and st.owned[vn.file][own] or {}) do
                arms[#arms + 1] = { key = o.key, node = o.node }; arms2[#arms2 + 1] = { key = o.key, node = o.node }
            end
            t = (#arms > 0 or #arms2 > 0) and { var = pv or vn, arms = arms, arms2 = arms2, path = id, own = own } or false
            paths[id] = t
        end
        return t or nil
    end
    -- the arms of table t at `member` (depth 2): a literal arm's field `member` (a ref, or a function literal minted
    -- under that name inside the literal), or a field-defined `T.x.member`
    local function arm_targets(t, member)
        if not member then
            local tg, un = st.targets(t)
            return tg, un, t.unref
        end
        local out, unnamed, lit, unref = {}, 0, 0, {}
        local v = t.var
        local f = st.fns[v.file] or {}
        for _, a in ipairs(t.arms) do
            -- (by the literal's OWN key: a positional arm's is a number, CART-2340)
            local x = type(v.data) == 'table' and v.data[a.raw ~= nil and a.raw or a.key]
            local m = type(x) == 'table' and x[member]
            if type(m) == 'table' and m.ref then
                local l = f[m.ref] or f[(m.ref:gsub('%.([%a_][%w_]*)$', ':%1'))]
                if l and #l == 1 and not st.nested(l[1]) then out[#out + 1] = { key = a.key, to = l[1].id } else
                    unnamed = unnamed + 1
                    unref[#unref + 1] = { key = a.key, ref = m.ref }
                end
            elseif type(m) == 'table' and m.expr == 'function' then
                lit = lit + 1
            else
                local own = (t.own or v.name) .. '.' .. a.key
                local sub
                for _, o in ipairs(st.owned[v.file] and st.owned[v.file][own] or {}) do if o.key == member then sub = o.node end end
                if sub and not st.nested(sub) then out[#out + 1] = { key = a.key, to = sub.id } else unnamed = unnamed + 1 end
            end
        end
        if lit > 0 then
            -- (function literals under `member` inside the literal: the set, one per arm that has one)
            local got, r = 0, v.range
            for _, n in ipairs(f[member] or {}) do
                local nl = n.range and atr.sl(n.range)
                if nl and r and nl >= atr.sl(r) and nl <= atr.el(r) then out[#out + 1] = { key = member, to = n.id }; got = got + 1 end
            end
            -- (a literal whose other arms were left out: which of its same-named functions are these? none is claimed)
            if t.cut and got ~= lit then for _ = 1, got do out[#out] = nil end; got = 0 end
            if got ~= lit then unnamed = unnamed + math.abs(lit - got) end
        end
        return out, unnamed, unref
    end
    -- the table an indexed read's base names, in function `from` -> t, its id, its var's id, the root's text; `member`
    -- = the field the call reaches on the arm (depth 2); `whole` = the base is the table handed whole to an iterator
    local function table_at(T, from, base, member, whole)
        local root = base
        local path = {}
        while root and LUA_DOT[root:type()] do
            table.insert(path, 1, text(root:field('field')[1], T.src))
            root = strip(root:field('table')[1])
        end
        if not (root and root:type() == 'identifier') then return nil end
        local sr, sc = root:start()
        local ue = uses[pos_key(from, { start = { line = sr, char = sc } })]
        local vid = ue and ue.to
        local t, tid
        if vid and #path == 0 and ue.flds[whole and '' or '[]'] then
            -- (a call through the arm's FIELD reads the depth-2 roster, merged with field-defined arms)
            tid = vid
            if member then
                local t2, t1 = st.tables2[vid], st.tables[vid]
                if t2 or t1 then
                    local arms = {}
                    for _, a in ipairs(t2 and t2.arms or {}) do arms[#arms + 1] = a end
                    for _, a in ipairs(t1 and t1.arms or {}) do if a.node then arms[#arms + 1] = a end end
                    t = { var = (t2 or t1).var, arms = arms }
                end
            else
                t = st.tables[vid]
            end
        elseif vid and #path == 1 and st.vars[vid] then
            local pt = path_table(st.vars[vid], path[1])
            if pt then t = { var = pt.var, arms = member and pt.arms2 or pt.arms, path = pt.path, own = pt.own }; tid = pt.path end
        end
        if t and (t.path or t.var.name == text(root, T.src)) and #t.arms >= 2 then return t, tid, vid end
        return nil
    end
    -- (`ipairs` visits 1, 2, … up to the first gap: no `k = …`, no field-defined `function T.x`. A literal that mixes
    -- the two keeps its integer keys as TEXT, the extractor's litval)
    local function positional(t)
        local arms, d, n = {}, type(t.var.data) == 'table' and t.var.data or {}, 0
        while d[n + 1] ~= nil or d[tostring(n + 1)] ~= nil do n = n + 1 end
        for _, a in ipairs(t.arms) do
            local i = not a.node and a.key:match('^%d+$') and tonumber(a.key)
            if i and i >= 1 and i <= n then arms[#arms + 1] = a end
        end
        if #arms == #t.arms then return t end
        return { var = t.var, arms = arms, path = t.path, own = t.own, cut = true }
    end
    -- (a loop's `ipairs` / `pairs` is the file's own, a module-level local or a function of its name: not the builtin,
    -- unless that local is the builtin under its own name)
    function st.own_iterator(file, d)
        if st.fns[file] and st.fns[file][d.each] then return true end
        local T = tree_of(file)
        if not T then return true end
        T.alias = T.alias or {}
        if T.alias[d.each] == nil then T.alias[d.each] = is_builtin(T.root, T.src, d.each) end
        return not T.alias[d.each]
    end
    st.arm_targets, st.tree_of, st.fn_node, st.byid, st.uses = arm_targets, tree_of, fn_node, byid, uses
    for _, c in ipairs(next(cand) and data.calls or {}) do
        local from = c.fn
        if from and cand[from] and not c.dynamic and c.at and type(c.file) == 'string' then
            local T = tree_of(c.file)
            local fnode = T and fn_node(T, byid[from])
            local l, c0 = atr.sl(c.at), atr.sc(c.at)
            local call = T and T.root:named_descendant_for_range(l, c0, l, c0)
            while call and not LUA_CALL[call:type()] do call = call:parent() end
            if call and fnode then
                local names = T.scans[fnode:id()]
                if not names then names = scan_names(fnode, T.src); T.scans[fnode:id()] = names end
                local d, why, al = dispatch_expr(call, names, T.src, nil, fnode)
                if why then
                    stats.alias_refused = stats.alias_refused + 1
                    -- (which table(s) the refused local reads: their arms MAY be what runs, CART-2345)
                    for _, x in ipairs(al.rec.reads) do
                        local t, tid = table_at(T, from, strip(x:field('table')[1]), al.member)
                        if t then
                            st.aliased[#st.aliased + 1] = { call = c, from = from, name = al.name, why = al.why, member = al.member,
                                table = tid, tname = t.own or t.var.name, read = (x:start()), at = al.rec.at, to = (arm_targets(t, al.member)) }
                        end
                    end
                end
                if d then
                    if d.iter then
                        if st.own_iterator(c.file, d) then d = nil end
                    end
                    local t, tid, vid
                    if d then t, tid, vid = table_at(T, from, d.base, d.member, d.each) end
                    if t and d.each == 'ipairs' then t = positional(t); if #t.arms < 2 then t = nil end end
                    if t then
                        local tg, unnamed, unref = arm_targets(t, d.member)
                        st.read_unref(tid, t.var, d.member, unref, c)
                        local closed = not t.path and not st.open[vid]
                        stats.forms = stats.forms + 1
                        for _, a in ipairs(tg) do
                            st.mint(c, a.to, tid, d.each and 'dispatch-table-all' or 'dispatch-table', closed, d.via)
                        end
                        stats.rows[#stats.rows + 1] = { file = c.file, line = c.line, call = c.full or c.callee, table = tid,
                            arms = #t.arms, named = #tg, unnamed = unnamed, closed = closed,
                            complete = closed and unnamed == 0, via = d.via, member = d.member }
                    end
                end
            end
        end
    end
end

--- one line for the open path's notification
function M.summary(s)
    if not s or s.sites == 0 then return nil end
    return ('dispatch tables: %d `T[k](…)` call(s) reach the arms of %d table literal(s) — %d closed, %d open (a lower '
        .. 'bound); %d arm edge(s), %d arm(s) with no node'):format(s.sites, s.tables, s.closed, s.open, s.edges, s.unnamed)
end

return M
