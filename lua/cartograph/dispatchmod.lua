-- dispatchmod — A REQUIRED MODULE INDEXED BY A COMPUTED KEY IS A DISPATCH TABLE: its arms are what the file returns
-- (CART-2348).
-- @langs lua
--
--     local optapply = require 'cartograph.optapply'
--     local plan = optapply[OPT_KIND[args.kind]](store, id)
--
-- dispatchtab reads a table's arms off its literal; here the table is another file's return value. The base of every form
-- dispatchtab reads (`X[k](…)`, `pcall(X[k], …)`, a once-assigned local) is a local whose ONE value is a `require` the
-- graph resolved to a file (its import edge, by position), and the arms are the functions that file returns
-- (dispatchload.fields_of: a literal, or `return M` with M's literal, `M.f = …` and `function M.f`).
-- THE KEY NARROWS THEM where the source states it: a string literal is one arm, and `KIND[x]` — KIND a file-level literal
-- of strings, assigned once and written nowhere else in its file — is the arms those strings name.
-- WHAT IT WRITES: hedged `ref` edges, `pop = { rule = 'module-record', tables = { <module file> }, closed = false }`.
-- ALWAYS OPEN: any file can write a module's table. NOT HERE: a call at the chunk level, `X[k].run(…)` (a field of an arm).
local M = {}

local atr = require 'cartograph.at'
local tsutil = require 'cartograph.spec.tsutil'

local LUA_CALL = { function_call = true }
local LUA_IDENT = { identifier = true }
local LUA_IDX = { bracket_index_expression = true }
local LUA_DOT = { dot_index_expression = true }
local LUA_TABLE = { table_constructor = true }
local LUA_FIELD = { field = true }
local LUA_STRING = { string = true }
local LUA_ASSIGN = { assignment_statement = true }

local function text(n, src) return vim.treesitter.get_node_text(n, src) end
local function strval(n, src)
    if not (n and LUA_STRING[n:type()]) then return nil end
    local c = n:field('content')[1]
    return c and text(c, src) or ''
end

-- the strings key expression `k` can be | nil (not stated)
local function keys_of(T, k)
    local LP, DT = require 'cartograph.loadpath', require 'cartograph.dispatchtab'
    k = DT._strip(k)
    local one = strval(k, T.src)
    if one then return { [one] = true } end
    if not (k and LUA_IDX[k:type()]) then return nil end
    local b = DT._strip(k:field('table')[1])
    local nm = b and LUA_IDENT[b:type()] and text(b, T.src)
    local lit = nm and DT._strip(LP.value_of(T, b, nm))
    if not (lit and LUA_TABLE[lit:type()]) then return nil end
    local out = {}
    for _, f in tsutil.inamed, lit, -1 do
        local v = LUA_FIELD[f:type()] and strval(DT._strip(f:field('value')[1]), T.src)
        if not v then return nil end
        out[v] = true
    end
    -- (`KIND.x = …` / `KIND[y] = …` anywhere in the file: the literal is not all of it; so is KIND handed on whole)
    local whole = true
    local function walk(n)
        if LUA_IDENT[n:type()] and text(n, T.src) == nm then
            local p = n:parent()
            local idx = p and (LUA_IDX[p:type()] or LUA_DOT[p:type()]) and p
            if idx and idx:field('table')[1]:equal(n) then
                local l = idx:parent()
                if l and l:parent() and LUA_ASSIGN[l:parent():type()] and l:parent():named_child(0):equal(l) then whole = false end
            elseif not (idx or (p and p:parent() and LUA_ASSIGN[p:parent():type()] and p:parent():named_child(0):equal(p))) then whole = false end
        end
        for _, c in tsutil.inamed, n, -1 do walk(c) end
    end
    walk(T.root)
    return whole and out or nil
end

--- mint the module-record edges over dispatchtab's shared state `st` -> { sites, rows }
function M.attach(data, st)
    local DT, LP, DL = require 'cartograph.dispatchtab', require 'cartograph.loadpath', require 'cartograph.dispatchload'
    local s = { sites = 0, rows = {} }
    -- a file's requires: by the path argument's position, and the names bound to one
    local at, bound = {}, {}
    for _, e in ipairs(data.edges or {}) do
        local a = e.kind == 'import' and e.bind and e.at and e.at[1]
        if a and type(e.from) == 'string' and e.from:match('%.lua$') and tostring(e.to):match('%.lua$') then
            at[e.from .. ':' .. atr.sl(a) .. ':' .. atr.sc(a)] = e.to
            local b = bound[e.from]; if not b then b = {}; bound[e.from] = b end
            b[e.bind] = true
        end
    end
    -- the calls that may index one: `X[…](…)` as written, and any call of a function that reads a bound name by a computed key
    local reads = {}
    for _, e in ipairs(data.edges or {}) do
        local v = e.kind == 'use' and e.flds and e.flds['[]'] and st.vars[e.to]
        if v and bound[v.file] and bound[v.file][v.name] then reads[e.from] = true end
    end
    local files, byfile = {}, {}
    for _, c in ipairs(data.calls) do
        local b = c.fn and c.at and bound[c.file]
        local full = c.full or c.callee
        local root = b and type(full) == 'string' and full:match('^([%a_][%w_]*)%[')
        if b and (not c.to or c.inferred) and ((root and b[root]) or reads[c.fn]) then
            if not byfile[c.file] then byfile[c.file] = {}; files[#files + 1] = c.file end
            table.insert(byfile[c.file], c)
        end
    end
    if #files == 0 then return s end
    local read = require('cartograph.source').text_reader(data)
    local rs = { read = read, fns = {}, calls = {} }
    for file, l in pairs(st.fns) do rs.fns[file] = l._all end
    local records = {}
    for _, file in ipairs(files) do
        local T = LP.parse(read, file)
        for _, c in ipairs(T and byfile[file] or {}) do
            local fnode = st.fn_node(T, st.byid[c.fn])
            local l, c0 = atr.sl(c.at), atr.sc(c.at)
            local call = fnode and T.root:named_descendant_for_range(l, c0, l, c0)
            while call and not LUA_CALL[call:type()] do call = call:parent() end
            local names = call and T.scans[fnode:id()]
            if call and not names then names = DT._scan_names(fnode, T.src); T.scans[fnode:id()] = names end
            local d = call and DT._dispatch_expr(call, names, T.src, true, fnode)
            local base = d and not d.each and not d.member and d.base
            local init = base and LUA_IDENT[base:type()] and DT._strip(LP.value_of(T, base, text(base, T.src)))
            -- (the import edge sits on its path argument, so the position alone says this call is the require)
            local arg = init and LUA_CALL[init:type()] and init:field('arguments')[1]
            arg = arg and arg:named_child(0)
            local mod
            if arg then local al, ac = arg:start(); mod = at[file .. ':' .. al .. ':' .. ac] end
            if mod then
                if not records[mod] then records[mod] = DL.fields_of(rs, mod) end
                local want, n, total = keys_of(T, d.key), 0, 0
                local fs = vim.tbl_keys(records[mod]); table.sort(fs)
                for _, f in ipairs(fs) do
                    total = total + 1
                    if not want or want[f] then n = n + 1; st.mint(c, records[mod][f], mod, 'module-record', false, d.via) end
                end
                if n > 0 then
                    s.sites = s.sites + 1
                    s.rows[#s.rows + 1] = { file = file, line = c.line, call = c.full or c.callee, module = mod, arms = total, named = n,
                        keys = want and vim.tbl_count(want) or nil }
                end
            end
        end
    end
    return s
end

return M
