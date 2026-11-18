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
--   (⚠ so is a FORWARD-DECLARED table, `local h; … h = { … }`: the bare declaration is recorded as a whole-value read —
--   a use-axis wart filed on its own; until it is fixed such a table reads open, which errs toward the lower bound)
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
local M = {}

local function pos_key(from, at)
    local s = at and at.start
    return s and (tostring(from) .. '\31' .. s.line .. '\31' .. s.char) or nil
end

-- the depth-1 arms of a var's literal data: { key, ref? , fn? (a function literal) }
local function arms_of(v)
    local out = {}
    if type(v.data) ~= 'table' then return out end
    for k, x in pairs(v.data) do
        if type(x) == 'table' and (x.ref or x.expr == 'function') then
            out[#out + 1] = { key = tostring(k), ref = x.ref, fn = x.expr == 'function' or nil }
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
            if not ((e.pop and e.pop.rule == 'dispatch-table') or e.dkey) then keep[#keep + 1] = e end
        end
        data.edges = keep
    end
    -- the table vars (a DYNAMIC key needs two arms or more — one callable is a value, not a switch; a LITERAL key selects
    -- one arm, so one is enough) and every same-file function by name
    local tables, fns = {}, {}
    for _, n in ipairs(data.nodes or {}) do
        if n.kind == 'var' and type(n.data) == 'table' then
            local arms = arms_of(n)
            if #arms >= 1 then tables[n.id] = { var = n, arms = arms } end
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
    if not next(tables) then data.dispatchtab = stats; return stats end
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
    for _, e in ipairs(data.edges or {}) do
        local t = e.kind == 'use' and tables[e.to]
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
        local f = fns[v.file] or {}
        local r = v.range
        for _, a in ipairs(t.arms) do
            local to
            if a.ref then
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
            if to then out[#out + 1] = { key = a.key, to = to } else unnamed = unnamed + 1 end
        end
        t.targets, t.unnamed = out, unnamed
        return out, unnamed
    end
    local seen = {}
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
    data.dispatchtab = stats
    return stats
end

--- one line for the open path's notification
function M.summary(s)
    if not s or s.sites == 0 then return nil end
    return ('dispatch tables: %d `T[k](…)` call(s) reach the arms of %d table literal(s) — %d closed, %d open (a lower '
        .. 'bound); %d arm edge(s), %d arm(s) with no node'):format(s.sites, s.tables, s.closed, s.open, s.edges, s.unnamed)
end

return M
