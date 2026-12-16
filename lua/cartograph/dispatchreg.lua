-- dispatchreg — A TABLE FILLED BY A REGISTRAR: its arms are the functions the registrar's CALLS hand it (CART-2342).
-- @langs lua
--
-- dispatchtab reads a table's arms off its literal. A REGISTRY has none: `M.OPS = {}`, and `M.register(name, def)` writes
-- `M.OPS[name] = def`; the arms are written at the call sites, often in other files. The relation is CART-0723's rung B,
-- its binding DERIVED from the registrar's own body (CART-1125), never from how a verb is spelled:
--   registrar     a function R(…, p, …, q, …) whose body writes `X[p] = q`, p and q its own parameters and neither
--                 assigned again; X a module-level local or a field of one (`M.OPS`), joined by the write's use edge.
--                 or APPENDS it: `X[#X + 1] = q`, `table.insert(X, q)` — a list, its entries under no key (CART-2343).
--   registration  a call the GRAPH resolves to R, read off its own tree: the argument at q is a function (a literal, or
--                 the name of one in that file), or a table whose fields are functions (`{ run = function … }`); a
--                 string literal at p is its key.
--   dispatch      every form dispatchtab reads (`X[k](…)`, `X[k].run(…)`, pcall, a once-assigned local, a loop's
--                 value), in X's own file. A string-literal key selects the registrations of that key, and no
--                 appended one. An appended function whose list has no read this pass follows is a `registry-unkeyed`
--                 gap (dispatchgaps.lua): where it went in, and no row.
-- WHAT IT WRITES: hedged `ref` edges, `pop = { rule = 'registry', tables = { X }, closed = false }`. ALWAYS OPEN: a
-- public registrar can be called from outside the tree.
-- REFUSED, AND COUNTED: a registrar that writes q into two tables (`multi`); an argument that names no function here — a
-- wrapper's own parameter, an import (`unread`). An own pass, not an xlang binding: the xlang edges do not move.
local M = {}

local atr = require 'cartograph.at'
local tsutil = require 'cartograph.spec.tsutil'

local LUA_CALL = { function_call = true }
local LUA_ASSIGN = { assignment_statement = true }
local LUA_IDX = { bracket_index_expression = true }
local LUA_DOT = { dot_index_expression = true }
local LUA_IDENT = { identifier = true }
local LUA_FUNCTION = { function_declaration = true, function_definition = true }
local LUA_LITFN = { function_definition = true }
local LUA_TABLE = { table_constructor = true }
local LUA_FIELD = { field = true }
local LUA_STRING = { string = true }
local LUA_BINARY = { binary_expression = true }
local LUA_UNARY = { unary_expression = true }

local function text(n, src) return vim.treesitter.get_node_text(n, src) end
local function litkey(n, src) -- a string literal's value | nil
    if not (n and LUA_STRING[n:type()]) then return nil end
    local c = n:field('content')[1]
    return c and text(c, src) or nil
end

-- the table a base expression names in function (or file) `from`: `X` / `M.X` through the use edge at its root -> id
local function table_id(T, st, from, base)
    local DT = require 'cartograph.dispatchtab'
    local field
    if base and LUA_DOT[base:type()] then
        field = text(base:field('field')[1], T.src)
        base = DT._strip(base:field('table')[1])
    end
    if not (base and LUA_IDENT[base:type()]) then return nil end
    local r, c = base:start()
    local e = st.uses[DT._pos_key(from, { start = { line = r, char = c } })]
    local v = e and st.vars[e.to]
    if not v or v.name ~= text(base, T.src) then return nil end
    return field and (v.id .. '.' .. field) or v.id, v, field
end

-- `#X + 1` over the same spelling of X
local function is_next(k, base, src)
    if not (k and LUA_BINARY[k:type()] and k:named_child_count() == 2) then return false end
    local l, r = k:named_child(0), k:named_child(1)
    return text(k, src):match('%+%s*1$') ~= nil and text(r, src) == '1' and LUA_UNARY[l:type()]
        and text(l, src):gsub('%s', '') == '#' .. text(base, src)
end
-- `table.insert(X, q)` / `table.insert(X, i, q)`, the library's -> X, q's node
local function inserted(T, st, g, names, n)
    local DT = require 'cartograph.dispatchtab'
    local f, args = n:field('name')[1], n:field('arguments')[1]
    if not (f and args and text(f, T.src) == 'table.insert') or names.table then return nil end
    local l, c = f:start()
    if st.uses[DT._pos_key(g.id, { start = { line = l, char = c } })] then return nil end -- (the file's own `table`)
    local k = args:named_child_count()
    if k ~= 2 and k ~= 3 then return nil end
    return DT._strip(args:named_child(0)), DT._strip(args:named_child(k - 1))
end

-- the registry function node `g` fills: `X[p] = q` in its own body -> { id, var, field, p (nil: no key), q, list } |
-- nil, why
local function registrar(T, st, g)
    local DT = require 'cartograph.dispatchtab'
    local fnode = st.fn_node(T, g)
    local ps, body = fnode and fnode:field('parameters')[1], fnode and fnode:field('body')[1]
    if not (ps and body) then return nil end
    local names = T.scans[fnode:id()]
    if not names then names = DT._scan_names(fnode, T.src); T.scans[fnode:id()] = names end
    local pos, i = {}, 0
    for _, p in tsutil.inamed, ps, -1 do
        i = i + 1
        local r = LUA_IDENT[p:type()] and names[text(p, T.src)]
        if r and r.why == 'parameter' and r.decls == 0 and #r.at == 1 then pos[text(p, T.src)] = i end
    end
    local hit, multi
    local function put(base, p, q)
        local id, var, field = table_id(T, st, g.id, base)
        if not id then return end
        if hit and (hit.id ~= id or hit.q ~= q) then multi = true; return end
        -- (one table, written by a key AND appended to: an entry of it may be any key's)
        local mixed = hit and hit.p ~= p
        hit = { id = id, var = var, field = field, p = not mixed and p or nil, q = q, list = p == nil and not mixed }
    end
    local function walk(n)
        if LUA_FUNCTION[n:type()] then return end -- (its writes are its own: their use edge is the nested function's, so
        -- table_id would refuse them too; this only saves the walk)
        if LUA_ASSIGN[n:type()] then
            local l, r = n:named_child(0), n:named_child(1)
            if l and r and l:named_child_count() == 1 and r:named_child_count() == 1 then
                local tg, v = l:named_child(0), DT._strip(r:named_child(0))
                local k = LUA_IDX[tg:type()] and DT._strip(tg:field('field')[1])
                local p = k and LUA_IDENT[k:type()] and pos[text(k, T.src)]
                local q = k and v and LUA_IDENT[v:type()] and pos[text(v, T.src)]
                local base = q and DT._strip(tg:field('table')[1])
                if q and p and p ~= q then put(base, p, q)
                elseif q and is_next(k, base, T.src) then put(base, nil, q) end
            end
        elseif LUA_CALL[n:type()] then
            local base, v = inserted(T, st, g, names, n)
            local q = v and LUA_IDENT[v:type()] and pos[text(v, T.src)]
            if q then put(base, nil, q) end
        end
        for _, c in tsutil.inamed, n, -1 do walk(c) end
    end
    walk(body)
    if multi then return nil, 'multi' end
    return hit
end

--- mint the registry edges over dispatchtab's shared state `st` -> { registrars, registrations, unread, multi, sites,
--- tables = { id -> { arms, var, field } }, rows }
function M.attach(data, st)
    local DT = require 'cartograph.dispatchtab'
    local s = { registrars = 0, registrations = 0, unread = 0, multi = 0, sites = 0, tables = {}, rows = {} }
    -- the functions that write into a table by a computed key (an append reads the table too), or `table.insert` one of
    -- their parameters into one; and are called
    local writes, called = {}, {}
    local function lua_fn(n) return n and n.kind ~= 'module' and type(n.file) == 'string' and n.file:match('%.lua$') end
    for _, e in ipairs(data.edges or {}) do
        local n = e.kind == 'use' and e.flds and st.vars[e.to] and st.byid[e.from]
        if lua_fn(n) and n.params and #n.params >= 1 then
            for f, m in pairs(e.flds) do
                if m >= 2 and (#n.params >= 2 or (m >= 6 and (m % 2 == 1 or (f == '[]' and e.flds[''])))) then writes[n.id] = n end
            end
        end
    end
    local argv = require 'cartograph.argv'
    for _, c in ipairs(data.calls) do
        local n = c.full == 'table.insert' and c.fn and not writes[c.fn] and st.byid[c.fn]
        if lua_fn(n) and n.params then
            local into, last = argv.at(c, 1), argv.at(c, 3) or argv.at(c, 2)
            if into and (into.k == 'local' or into.k == 'field') and last and last.k == 'local' and vim.tbl_contains(n.params, last.name) then
                writes[n.id] = n
            end
        end
    end
    local order = {}
    for _, c in ipairs(data.calls) do
        if c.to and writes[c.to] and c.at and type(c.file) == 'string' and c.file:match('%.lua$') then
            if not called[c.to] then called[c.to] = {}; order[#order + 1] = c.to end
            table.insert(called[c.to], c)
        end
    end
    -- a file's tree, dropped when this pass is the one that parsed it
    local function with_tree(file, fn)
        local T, fresh = st.tree_of(file)
        if T then fn(T) end
        if fresh then st.drop_tree(file) end
    end
    local regs, files, byfile = {}, {}, {}
    local function infile(file, x)
        if not byfile[file] then byfile[file] = {}; files[#files + 1] = file end
        table.insert(byfile[file], x)
    end
    for _, id in ipairs(order) do infile(writes[id].file, writes[id]) end
    for _, file in ipairs(files) do
        with_tree(file, function (T)
            for _, g in ipairs(byfile[file]) do
                local r, why = registrar(T, st, g)
                if why then s.multi = s.multi + 1 end
                if r then regs[g.id] = r; s.registrars = s.registrars + 1 end
            end
        end)
    end
    if not next(regs) then return s end
    -- ── registrations ──
    -- the graph's node for a function LITERAL: the one of this file that ends where it ends and starts on its line
    local function literal(file, d)
        local sr, _, er, ec = d:range()
        local hit
        for _, n in ipairs(st.fns[file] and st.fns[file]._all or {}) do
            local r = n.range
            if r and atr.sl(r) == sr and atr.el(r) == er and atr.ec(r) == ec then
                if hit then return nil end
                hit = n
            end
        end
        return hit and hit.id or nil
    end
    local function fn_of(T, c, v, names)
        v = DT._strip(v)
        if not v then return nil end
        if LUA_LITFN[v:type()] then return literal(c.file, v), true end
        if not (LUA_IDENT[v:type()] or LUA_DOT[v:type()]) then return nil, false end
        local nm = text(v, T.src)
        -- (a local or a parameter of the calling function is a value this pass does not know)
        if names and names[nm:match('^[%a_][%w_]*')] then return nil, true end
        local l = st.fns[c.file] and st.fns[c.file][nm]
        if l and #l == 1 and not st.nested(l[1]) then return l[1].id, true end
        return nil, LUA_IDENT[v:type()] and true
    end
    files, byfile = {}, {}
    for _, id in ipairs(order) do
        if regs[id] then for _, c in ipairs(called[id]) do infile(c.file, c) end end
    end
    for _, file in ipairs(files) do
        with_tree(file, function (T)
            for _, c in ipairs(byfile[file]) do
                local r = regs[c.to]
                local l, c0 = atr.sl(c.at), atr.sc(c.at)
                local call = T.root:named_descendant_for_range(l, c0, l, c0)
                while call and not LUA_CALL[call:type()] do call = call:parent() end
                local args = call and call:field('arguments')[1]
                local v = args and DT._strip(args:named_child(r.q - 1))
                if v then
                    local fnode = c.fn and st.fn_node(T, st.byid[c.fn])
                    local names = fnode and T.scans[fnode:id()]
                    if fnode and not names then names = DT._scan_names(fnode, T.src); T.scans[fnode:id()] = names end
                    local arm = { key = r.p and litkey(DT._strip(args:named_child(r.p - 1)), T.src), list = r.list, fields = {},
                        file = c.file, line = c.line, call = c.full or c.callee }
                    local got = false
                    if LUA_TABLE[v:type()] then
                        for _, f in tsutil.inamed, v, -1 do
                            local k = LUA_FIELD[f:type()] and f:field('name')[1]
                            if k and LUA_IDENT[k:type()] then
                                local to = fn_of(T, c, f:field('value')[1], names)
                                if to then arm.fields[text(k, T.src)] = to; got = true end
                            end
                        end
                    else
                        arm.to = fn_of(T, c, v, names)
                        got = arm.to ~= nil
                    end
                    if got then
                        local t = s.tables[r.id]
                        if not t then t = { arms = {}, var = r.var, field = r.field }; s.tables[r.id] = t end
                        t.arms[#t.arms + 1] = arm
                        s.registrations = s.registrations + 1
                    else s.unread = s.unread + 1 end
                end
            end
        end)
    end
    if not next(s.tables) then return s end
    -- ── dispatch ── (the functions that read a registry: `X[k]`, or X handed whole to an iterator)
    local reads = {}
    for _, e in ipairs(data.edges or {}) do
        if e.kind == 'use' and e.flds and st.byid[e.from] and st.byid[e.from].kind ~= 'module' then
            for f in pairs(e.flds) do
                if s.tables[e.to] or s.tables[e.to .. '.' .. f] then reads[e.from] = true end -- (`X['k']` is field `k` of X)
            end
        end
    end
    files, byfile = {}, {}
    for _, c in ipairs(data.calls) do
        if c.fn and reads[c.fn] and c.at and type(c.file) == 'string' then infile(c.file, c) end
    end
    for _, file in ipairs(files) do
        with_tree(file, function (T)
            for _, c in ipairs(byfile[file]) do
                local fnode = st.fn_node(T, st.byid[c.fn])
                local l, c0 = atr.sl(c.at), atr.sc(c.at)
                local call = fnode and T.root:named_descendant_for_range(l, c0, l, c0)
                while call and not LUA_CALL[call:type()] do call = call:parent() end
                local names = call and T.scans[fnode:id()]
                if call and not names then names = DT._scan_names(fnode, T.src); T.scans[fnode:id()] = names end
                local d = call and DT._dispatch_expr(call, names, T.src, true, fnode)
                if d and d.iter and st.own_iterator(c.file, c.fn, d) then d = nil end
                local id = d and table_id(T, st, c.fn, d.base)
                local t = id and s.tables[id]
                if t then
                    local key = litkey(d.key, T.src)
                    local n, seen = 0, {}
                    for _, a in ipairs(t.arms) do
                        local to = nil
                        if d.member then to = a.fields[d.member] else to = a.to end
                        -- (a registration under a key that is no literal may be any key's; an appended one has no string key)
                        if to and not seen[to] and not (key and (a.list or (a.key and a.key ~= key))) then
                            seen[to] = true
                            n = n + 1
                            st.mint(c, to, id, 'registry', false, d.via)
                        end
                    end
                    if n > 0 then
                        t.read = true
                        s.sites = s.sites + 1
                        s.rows[#s.rows + 1] = { file = c.file, line = c.line, call = c.full or c.callee, table = id, key = key,
                            member = d.member, arms = #t.arms, named = n, via = d.via }
                    end
                end
            end
        end)
    end
    return s
end

return M
