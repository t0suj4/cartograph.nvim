-- dispatchload — A DIRECTORY OF MODULES IS A DISPATCH TABLE: the functions a LOADER's records hold (CART-2344).
-- @langs lua
--
--     for _, path in ipairs(vim.fn.globpath(dir, '*.lua', false, true)) do
--         local ok, d = pcall(dofile, path); out[#out + 1] = d
--     end                                                  -- and later, through lists, returns and parameters:
--     pcall(d.derive, tree, view)
--
-- `d.derive` may be the `derive` of any file the glob lists, so the call reaches each of them: CART-1130's population,
-- its supplier a directory. FOUR PIECES:
--   the glob      `globpath(dir, '*.lua', …)` / `glob(dir .. '/*.lua', …)`: dir folds as loadpath folds (self-path),
--                 through a same-file function that returns it, through `a or b` (both), and through a FIELD: for
--                 `layer.target.dir`, every `dir = …` a table of that file writes. What does not fold is a layer
--                 OUTSIDE the tree (`outside`): a user's directory, the caller's argument.
--   the record    what each listed file returns: `return { derive = function … }`, or `return E` with E's literal, its
--                 `E.f = …` and its `function E.f`. A file returning anything else is counted (`unread` on the glob).
--   the flow      which values may be such a record: LABELS over variables, flow-insensitive, containers collapsed (a
--                 list of records is labelled like a record; `x[k]`, `ipairs(x)`, `table.insert(x, v)` carry the
--                 label; a named field does NOT: `d.fact` is no record). Across functions by return position and by
--                 argument, over calls the graph resolved. A PATH stays in its file; a record crosses files, and only
--                 the files it reaches are read.
--   the call      `d.f(…)` / `pcall(d.f, …)` with d labelled: one hedged `ref` edge per listed file holding a function f,
--                 `pop = { rule = 'loader', tables = { '<dir>/<pattern>' }, closed = false }`.
-- ALWAYS OPEN: a directory is a lower bound of itself.
-- ONE ENTRY BY NAME (CART-2410): `load('mutant').run()` reaches mutant.lua alone, where the loader is SEEN to pick by name:
-- it files each path under the path's base name (`out[vim.fn.fnamemodify(path, ':t:r')] = path`), reads that map by its
-- own parameter, never reassigned, and the call passes a known string there. Anything else (a computed name, another key, a
-- record kept in a cache or handed on inside the loader) reaches every listed file. NOT HERE: a module-name prefix (`require('x.spec.' .. lang)`),
-- a directory walked by vim.fs.dir / fs_scandir.
-- TWO GAPS (`gaps`, notes of edges_callers, CART-2345): `loader-layer-outside`, on every arm, names the directories
-- outside the tree its loader also reads, the reason its rows are open; `loader-unfolded`, on a function of a file that
-- lies where an unfolded directory's written end points (`root .. '/plugins'`), names the call that may reach it.
-- ⚠ SESSION-LIVE (cartograph.postpass). `M.refresh` re-runs it after a save that touches a listed directory or a file it
-- read: the population is the directory's contents.
local M = {}

local atr = require 'cartograph.at'
local tsutil = require 'cartograph.spec.tsutil'

local LUA_CALL = { function_call = true }
local LUA_IDENT = { identifier = true }
local LUA_DOT = { dot_index_expression = true }
local LUA_IDX = { bracket_index_expression = true }
local LUA_METHOD = { method_index_expression = true }
local LUA_BINARY = { binary_expression = true }
local LUA_TABLE = { table_constructor = true }
local LUA_FIELD = { field = true }
local LUA_FUNCTION = { function_declaration = true, function_definition = true }
local LUA_DECLFN = { function_declaration = true }
local LUA_ASSIGN = { assignment_statement = true }
local LUA_RETURN = { return_statement = true }
local LUA_FOR = { for_statement = true }
local LUA_FOR_IN = { for_generic_clause = true }

local GLOB = { ['vim.fn.globpath'] = 'globpath', ['vim.fn.glob'] = 'glob' }
local PASS = { assert = true, setmetatable = true, ['vim.deepcopy'] = true, ['vim.list_slice'] = true, ['vim.tbl_values'] = true,
    ['vim.list_extend'] = true, ['table.remove'] = true }
local CALLS_ARG = { pcall = true, xpcall = true }
local SAME = { assert = true, setmetatable = true, ['vim.deepcopy'] = true } -- (of PASS: the table itself, not an element)
local LUA_ROUND = { for_statement = true, while_statement = true, repeat_statement = true, function_declaration = true, function_definition = true }

-- A LABEL: a kind, a glob's index, and for one entry of it WHICH: `P3` a path of glob 3, `R3` a record loaded from one,
-- `K3` a map of its paths, each under its base name. After the index: ENTRY name (that entry) | PARAM function PARAM i
-- (the entry the running call of `function` was asked for by its i-th parameter).
local ENTRY, PARAM = '\30', '\29'
local function whole(l) return (l:match('^%a%d+')) end
local function element(l) if l:sub(1, 1) == 'K' then return 'P' .. l:sub(2) end return l end
-- what an operation does to one label; `put` and `element` lose a map's shape, `loose` is told of a path stored under a key
-- nobody showed to be its base name
local OPS = {
    key = function (l) if l:sub(1, 1) == 'P' then return 'K' .. whole(l):sub(2) end return element(l) end,
    put = function (l, _, loose) if l:sub(1, 1) == 'P' then loose[whole(l):sub(2)] = true end return element(l) end,
    element = element,
    pick = function (l, t) if l:sub(1, 1) == 'K' then return 'P' .. l:sub(2) .. (t.by or '') end return l end,
    call = function (l, t)
        -- (a result's PARAM label is its own function's: the solve lets it into no other)
        local i = l:match('^%a%d+' .. PARAM .. '.*' .. PARAM .. '(%d+)$')
        if not i then return l end
        return whole(l) .. (t.known[i] and ENTRY .. t.known[i] or '')
    end,
}
local function base(file) return (file:match('[^/]*$'):gsub('(.)%.[^.]*$', '%1')) end

local function text(n, src) return vim.treesitter.get_node_text(n, src) end
local function kids(n) local out = {}; if n then for _, c in tsutil.inamed, n, -1 do out[#out + 1] = c end end; return out end

-- a file's tree with the graph's name for each of its functions
local function open_file(st, file)
    local LP = require 'cartograph.loadpath'
    local T = LP.parse(st.read, file)
    if not T then return nil end
    T.gid, T.fnode, T.byat = {}, {}, {}
    local ends = {}
    for _, n in ipairs(st.fns[file] or {}) do
        local k = atr.sl(n.range) .. ':' .. atr.el(n.range) .. ':' .. atr.ec(n.range)
        ends[k] = ends[k] == nil and n or false
    end
    local function walk(n)
        if LUA_FUNCTION[n:type()] then
            local sl, _, el, ec = n:range()
            local g = ends[sl .. ':' .. el .. ':' .. ec]
            if g then T.gid[n:id()] = g.id; T.fnode[g.id] = n end
        end
        for _, c in tsutil.inamed, n, -1 do walk(c) end
    end
    walk(T.root)
    for _, c in ipairs(st.calls[file] or {}) do
        if c.at then T.byat[atr.sl(c.at) .. ':' .. atr.sc(c.at) .. ':' .. (c.callee or '')] = c end
    end
    return T
end
local function record_of(T, call)
    local f = call:field('name')[1]
    local l, c = call:start()
    local nm = f and text(f, T.src):match('([%a_][%w_]*)$')
    return nm and T.byat[l .. ':' .. c .. ':' .. nm] or nil
end

-- ── the directories an expression names ── -> { strings }, { { text, line } } (what did not fold)
local function dirs_of(T, e, depth, out, outside)
    local LP, DT = require 'cartograph.loadpath', require 'cartograph.dispatchtab'
    e = DT._strip(e)
    if not e then return end
    local function unknown() outside[#outside + 1] = { text = text(e, T.src):gsub('%s+', ' '), line = (e:start()), tail = LP.tail(T, e) } end
    if depth > 8 then return unknown() end
    local s = LP.fold(T, e, 0)
    if s then out[#out + 1] = s; return end
    if s == false then return end -- (a match that fails: no directory)
    local ty = e:type()
    if LUA_BINARY[ty] then
        local op = LP.operator(T, e)
        if op == 'or' or op == 'and' then
            if op == 'or' then dirs_of(T, e:named_child(0), depth + 1, out, outside) end
            local r = DT._strip(e:named_child(1))
            if r:type() ~= 'nil' then dirs_of(T, r, depth + 1, out, outside) end
            return
        end
    elseif LUA_IDENT[ty] then
        local v = LP.value_of(T, e, text(e, T.src))
        if v then return dirs_of(T, v, depth + 1, out, outside) end
    elseif LUA_CALL[ty] then
        local c = record_of(T, e)
        local fnode = c and c.to and T.fnode[c.to]
        if fnode then
            local rets = {}
            local function walk(n)
                for _, x in tsutil.inamed, n, -1 do
                    if LUA_RETURN[x:type()] then rets[#rets + 1] = x elseif not LUA_FUNCTION[x:type()] then walk(x) end
                end
            end
            walk(fnode)
            local l = #rets == 1 and rets[1]:named_child(0)
            if l then return dirs_of(T, l:type() == 'expression_list' and l:named_child(0) or l, depth + 1, out, outside) end
        end
    elseif LUA_DOT[ty] then
        -- (a field: every value a table of this file writes under that name)
        local f, hits = text(e:field('field')[1], T.src), {}
        local function walk(n)
            if LUA_FIELD[n:type()] then
                local k = n:field('name')[1]
                if k and LUA_IDENT[k:type()] and text(k, T.src) == f then hits[#hits + 1] = n:field('value')[1] end
            end
            for _, x in tsutil.inamed, n, -1 do walk(x) end
        end
        walk(T.root)
        if #hits > 0 then
            for _, h in ipairs(hits) do dirs_of(T, h, depth + 1, out, outside) end
            return
        end
    end
    unknown()
end

-- `*.lua` / `**/*.lua` -> a Lua pattern over a path relative to the directory (`*` does not cross a `/`) | nil
local function pattern(p)
    if not p or p:find('[%[%]{}?]') then return nil end
    local deep = p:match('^%*%*/(.*)$')
    local base = deep or p
    if base:find('/') then return nil end
    return '^' .. (deep and '.*' or '') .. base:gsub('[%-%.%+%%%(%)%^%$]', '%%%0'):gsub('%*', '[^/]*') .. '$'
end

-- the glob call `n` -> its index in st.globs
local function glob_of(st, T, n, kind)
    local LP = require 'cartograph.loadpath'
    local l = (n:start())
    local id = T.file .. ':' .. l .. ':' .. select(2, n:start())
    if st.globid[id] then return st.globid[id] end
    local a = kids(n:field('arguments')[1])
    local dirs, outside, pat, e = {}, {}, nil, a[1]
    if kind == 'globpath' then pat = a[2] and LP.fold(T, a[2], 0) or nil
    else
        -- `dir .. '/*.lua'`: the last piece is the pattern
        local DT = require 'cartograph.dispatchtab'
        local b = DT._strip(e)
        local tail = b and LUA_BINARY[b:type()] and LP.operator(T, b) == '..' and LP.fold(T, b:named_child(1), 0)
        pat = tail and tail:match('^/([^/].*)$')
        e = pat and b:named_child(0) or nil
    end
    if e then dirs_of(T, e, 0, dirs, outside) end
    local rx = pattern(pat or nil)
    local g = { file = T.file, line = l, dirs = {}, outside = outside, pat = pat or nil, rx = rx, files = {}, expr = text(n, T.src):gsub('%s+', ' ') }
    local seen = {}
    for _, d in ipairs(rx and dirs or {}) do
        local rel = LP.relative(d)
        if rel and not seen[rel] then
            seen[rel] = true; g.dirs[#g.dirs + 1] = rel
            local pre = rel == '' and '' or (rel .. '/')
            for _, f in ipairs(st.files) do
                local rest = f:sub(1, #pre) == pre and f:sub(#pre + 1)
                if rest and rest:match(rx) then g.files[#g.files + 1] = f end
            end
        elseif not rel then g.outside[#g.outside + 1] = { text = d, line = l } end
    end
    g.name = (g.dirs[1] or '?') .. '/' .. (pat or '?')
    st.globs[#st.globs + 1] = g
    st.globid[id] = #st.globs
    return #st.globs
end

-- ── one file as constraints ── `key ⊇ term`. A term: { v = key, cross } | { g = glob } | { d = term } (dofile of it) |
-- { u = { terms } } | { op = …, t = term } (what an operation does to the labels: OPS below). Keys: a variable `file|function|name`, a module path `….field`, `p:<fn>:<i>`, `r:<fn>:<i>`.
local function build(st, file)
    local DT = require 'cartograph.dispatchtab'
    local T = open_file(st, file)
    local ir = { cons = {}, sinks = {}, loads = 0 }
    if not T then return ir end
    local src = T.src
    local function var(at, nm)
        local x = at:parent()
        while x do
            if LUA_FUNCTION[x:type()] then
                local names = T.scans[x:id()]
                if not names then names = DT._scan_names(x, src); T.scans[x:id()] = names end
                if names[nm] then return file .. '|' .. select(3, x:start()) .. '|' .. nm end
            end
            x = x:parent()
        end
        return file .. '||' .. nm
    end
    local function place(n) -- the key a target or a base names | nil
        n = DT._strip(n)
        if not n then return nil end
        if LUA_IDENT[n:type()] then return var(n, text(n, src)) end
        if LUA_IDX[n:type()] then return place(n:field('table')[1]) end
        if LUA_DOT[n:type()] then
            local b = place(n:field('table')[1])
            return b and (b .. '.' .. text(n:field('field')[1], src)) or nil
        end
    end
    local function names_in(fnode)
        local names = T.scans[fnode:id()]
        if not names then names = DT._scan_names(fnode, src); T.scans[fnode:id()] = names end
        return names
    end
    local function around(n, types) -- the nearest node of `types` around n
        local x = n:parent()
        while x and not types[x:type()] do x = x:parent() end
        return x
    end
    -- is `t[k] = v` a path filed under its own base name? `v` a name bound once (a loop's or a local's), `k` the call
    -- `vim.fn.fnamemodify(v, ':t:r')` or the one local holding it, declared in the same loop round as the write
    local function keyed(target, v)
        local k = DT._strip(target:field('field')[1])
        v = DT._strip(v)
        local fnode = around(target, LUA_FUNCTION)
        if not (k and v and fnode and LUA_IDENT[v:type()]) then return false end
        local names, round = names_in(fnode), around(target, LUA_ROUND)
        local b = names[text(v, src)]
        if not b or not ((b.why == 'loop-variable' and b.decls == 0 and #b.at == 0) or (not b.why and b.decls == 1 and #b.at == 1)) then return false end
        if LUA_IDENT[k:type()] then
            local r = names[text(k, src)]
            k = r and not r.why and r.decls == 1 and #r.at == 1 and DT._strip(r.init) or nil
            if not k or around(k, LUA_ROUND):id() ~= round:id() then return false end
        end
        if not LUA_CALL[k:type()] or text(k:field('name')[1], src) ~= 'vim.fn.fnamemodify' then return false end
        local a = kids(k:field('arguments')[1])
        return #a == 2 and LUA_IDENT[a[1]:type()] ~= nil and text(a[1], src) == text(v, src)
            and require('cartograph.loadpath').fold(T, a[2], 0) == ':t:r'
    end
    -- what an index `t[k]` picks by: a known string, or the enclosing function's own parameter, never bound again
    local function picked(n)
        local k = DT._strip(n:field('field')[1])
        if not k then return nil end
        local lit = require('cartograph.loadpath').fold(T, k, 0)
        if lit then return ENTRY .. lit end
        local fnode = around(n, LUA_FUNCTION)
        local gid = fnode and T.gid[fnode:id()]
        if not gid or not LUA_IDENT[k:type()] then return nil end
        local b = names_in(fnode)[text(k, src)]
        if not b or b.why ~= 'parameter' or b.decls ~= 0 or #b.at ~= 1 then return nil end
        for i, p in ipairs(kids(fnode:field('parameters')[1])) do
            if text(p, src) == text(k, src) then return PARAM .. gid .. PARAM .. i end
        end
    end
    local function fnkey(kind, id, i)
        local n = st.byid[id]
        return kind .. ':' .. id .. ':' .. i, n and n.file ~= file or nil
    end
    local term
    local function union(l) return #l == 1 and l[1] or (#l > 0 and { u = l }) or nil end
    function term(e, pos)
        e = DT._strip(e)
        if not e then return nil end
        pos = pos or 1
        local ty = e:type()
        if LUA_CALL[ty] then
            local f, args = e:field('name')[1], kids(e:field('arguments')[1])
            local nm = f and text(f, src)
            if GLOB[nm] then return pos == 1 and { g = glob_of(st, T, e, GLOB[nm]) } or nil end
            if nm == 'dofile' then ir.loads = ir.loads + 1; local t = pos == 1 and term(args[1]); return t and { d = t } or nil end
            if CALLS_ARG[nm] then
                if pos == 2 and args[1] and text(args[1], src) == 'dofile' then
                    ir.loads = ir.loads + 1
                    local t = term(args[nm == 'pcall' and 2 or 3]); return t and { d = t } or nil
                end
                return nil
            end
            if PASS[nm] then
                local t = args[pos] and term(args[pos])
                return t and (SAME[nm] and t or { op = 'element', t = t }) or nil
            end
            local c = record_of(T, e)
            if c and c.to then
                local k, cross = fnkey('r', c.to, pos)
                local known, d = {}, st.byid[c.to]
                local shift = (LUA_METHOD[f:type()] and 1 or 0) - ((d and d.name or ''):find(':', 1, true) and 1 or 0)
                for i, a in ipairs(args) do known[tostring(i + shift)] = require('cartograph.loadpath').fold(T, a, 0) or nil end
                return { op = 'call', known = known, t = { v = k, cross = cross } }
            end
            return nil
        end
        if pos ~= 1 then return nil end
        if LUA_BINARY[ty] then
            local op = require('cartograph.loadpath').operator(T, e)
            if op ~= 'or' and op ~= 'and' then return nil end
            local l = {}
            l[#l + 1] = term(e:named_child(0)); l[#l + 1] = term(e:named_child(1))
            return union(l)
        elseif LUA_TABLE[ty] then
            local l = {}
            for _, f in ipairs(kids(e)) do
                local k = LUA_FIELD[f:type()] and f:field('name')[1]
                -- (a list's or a map's elements; a NAMED field is no element)
                if not k or text(f, src):sub(1, 1) == '[' then l[#l + 1] = term(f:field('value')[1]) end
            end
            local t = union(l)
            return t and { op = 'put', t = t } or nil
        elseif LUA_IDX[ty] then -- (an element of it: `M.files()[name]`)
            local t = term(e:field('table')[1])
            return t and { op = 'pick', by = picked(e), t = t } or nil
        end
        local k = place(e)
        return k and { v = k } or nil
    end
    local function con(key, t, cross) if key and t then ir.cons[#ir.cons + 1] = { key, t, cross } end end
    -- the values of an expression list, the last call's further results included
    local function values(list, n, put)
        local es = kids(list)
        for i = 1, math.max(n, #es) do
            if i < #es or (i == #es) then put(i, term(es[i]), es[i])
            elseif #es > 0 and LUA_CALL[DT._strip(es[#es]):type()] then put(i, term(es[#es], i - #es + 1)) end
        end
    end
    local function walk(n, gid)
        local ty = n:type()
        if LUA_FUNCTION[ty] then
            gid = T.gid[n:id()]
            if gid then st.own[gid] = file .. '|' .. select(3, n:start()) .. '|' end
            local i = 0
            for _, p in ipairs(gid and kids(n:field('parameters')[1]) or {}) do
                i = i + 1
                if LUA_IDENT[p:type()] then con(file .. '|' .. select(3, n:start()) .. '|' .. text(p, src), { v = 'p:' .. gid .. ':' .. i }) end
            end
        elseif LUA_ASSIGN[ty] then
            local l = kids(n:named_child(0))
            values(n:named_child(1), #l, function (i, t, v)
                local x = l[i] and DT._strip(l[i])
                if x and t and LUA_IDX[x:type()] then t = { op = v and keyed(x, v) and 'key' or 'put', t = t } end
                if x then con(place(x), t) end
            end)
        elseif LUA_RETURN[ty] and gid then
            local l = n:named_child(0)
            if l and l:type() == 'expression_list' then values(l, l:named_child_count() + 2, function (i, t) con('r:' .. gid .. ':' .. i, t) end)
            elseif l then con('r:' .. gid .. ':1', term(l)) end
        elseif LUA_FOR[ty] then
            local cl = n:field('clause')[1]
            if cl and LUA_FOR_IN[cl:type()] then
                local vars, it = kids(cl:named_child(0)), DT._strip(cl:named_child(1) and cl:named_child(1):named_child(0))
                local nm = it and LUA_CALL[it:type()] and text(it:field('name')[1], src)
                if (nm == 'ipairs' or nm == 'pairs') and vars[2] then
                    local t = term(kids(it:field('arguments')[1])[1])
                    con(var(n:field('body')[1] or vars[2], text(vars[2], src)), t and { op = 'element', t = t })
                end
            end
        elseif LUA_CALL[ty] then
            local f, args = n:field('name')[1], kids(n:field('arguments')[1])
            local nm = f and text(f, src)
            if nm == 'table.insert' or nm == 'vim.list_extend' then
                local t = #args >= 2 and term(args[nm == 'table.insert' and #args or 2])
                if t then con(place(args[1]), { op = 'put', t = t }) end
            end
            local c = record_of(T, n)
            local d = c and c.to and st.byid[c.to]
            if d then
                local colon = LUA_METHOD[f:type()] and 1 or 0
                local defcolon = (d.name or ''):find(':', 1, true) and 1 or 0
                for i, a in ipairs(args) do
                    local k, cross = fnkey('p', c.to, i + colon - defcolon)
                    con(k, term(a), cross)
                end
            end
            -- `d.f(…)` / `pcall(d.f, …)`
            local callee = DT._strip(CALLS_ARG[nm] and args[1] or f)
            if c and callee and LUA_DOT[callee:type()] then
                local t = term(callee:field('table')[1])
                if t then ir.sinks[#ir.sinks + 1] = { t, text(callee:field('field')[1], src), c } end
            end
        end
        for _, x in tsutil.inamed, n, -1 do walk(x, gid) end
    end
    walk(T.root, nil)
    return ir
end

-- what a listed file returns: field -> function id
local function fields_of(st, file)
    local DT = require 'cartograph.dispatchtab'
    local T = open_file(st, file)
    local out = {}
    if not T then return out end
    local function fn(v)
        v = DT._strip(v)
        if not v then return nil end
        if LUA_FUNCTION[v:type()] then return T.gid[v:id()] end
        if not LUA_IDENT[v:type()] then return nil end
        local hit
        for _, n in ipairs(st.fns[file] or {}) do
            if n.name == text(v, T.src) then if hit then return nil end; hit = n.id end
        end
        return hit
    end
    local function literal(t)
        for _, f in ipairs(kids(t)) do
            local k = LUA_FIELD[f:type()] and f:field('name')[1]
            if k and LUA_IDENT[k:type()] and text(f, T.src):sub(1, 1) ~= '[' then out[text(k, T.src)] = fn(f:field('value')[1]) end
        end
    end
    local last
    for _, c in ipairs(kids(T.root)) do if LUA_RETURN[c:type()] then last = c end end
    local l = last and last:named_child(0)
    local e = l and DT._strip(l:type() == 'expression_list' and l:named_child(0) or l)
    if not e then return out end
    if LUA_TABLE[e:type()] then literal(e)
    elseif LUA_IDENT[e:type()] then
        local nm = text(e, T.src)
        local v = DT._strip(require('cartograph.loadpath').value_of(T, e, nm))
        if v and LUA_TABLE[v:type()] then literal(v) end
        for _, c in ipairs(kids(T.root)) do
            if LUA_DECLFN[c:type()] then
                local k = text(c:field('name')[1], T.src):match('^' .. nm .. '[.:]([%a_][%w_]*)$')
                if k then out[k] = T.gid[c:id()] end
            elseif LUA_ASSIGN[c:type()] then
                local a, b = kids(c:named_child(0)), kids(c:named_child(1))
                local k = #a == 1 and #b == 1 and text(a[1], T.src):match('^' .. nm .. '%.([%a_][%w_]*)$')
                if k then out[k] = fn(b[1]) end
            end
        end
    end
    return out
end

M.fields_of = fields_of -- (state: { read, fns = { file -> function nodes }, calls = {} })

--- the loader populations of `data` -> { loaders, sites, edges, rows, globs, read = { file -> true } }
function M.attach(data)
    local s = { loaders = 0, sites = 0, edges = 0, rows = {}, globs = {}, read = {}, gaps = {} }
    data.dispatchload = s
    local keep = {}
    for _, e in ipairs(data.edges or {}) do if not (e.pop and e.pop.rule == 'loader') then keep[#keep + 1] = e end end
    if #keep < #(data.edges or {}) then
        for i = 1, #data.edges do data.edges[i] = keep[i] end
    end
    local lists, loads = {}, {}
    for _, c in ipairs(data.calls or {}) do
        if type(c.file) == 'string' and c.file:match('%.lua$') then
            if GLOB[c.full or ''] then lists[c.file] = true end
            if c.callee == 'dofile' then loads[c.file] = true
            elseif CALLS_ARG[c.callee or ''] then
                local a = require('cartograph.argv').at(c, 1)
                if a and a.name == 'dofile' then loads[c.file] = true end
            end
        end
    end
    local start = {}
    for f in pairs(lists) do if loads[f] then start[#start + 1] = f end end
    if #start == 0 then return s end
    table.sort(start)
    local st = { read = require('cartograph.source').text_reader(data), fns = {}, calls = {}, byid = {}, files = {}, globs = s.globs, globid = {}, own = {} }
    for _, n in ipairs(data.nodes) do
        st.byid[n.id] = n
        if n.kind == 'module' and type(n.file) == 'string' then st.files[#st.files + 1] = n.file
        elseif (n.kind == 'function' or n.kind == 'method') and n.file and n.range then
            local l = st.fns[n.file]; if not l then l = {}; st.fns[n.file] = l end
            l[#l + 1] = n
        end
    end
    table.sort(st.files)
    local callers = {}
    for _, c in ipairs(data.calls) do
        if type(c.file) == 'string' and c.file:match('%.lua$') then
            local l = st.calls[c.file]; if not l then l = {}; st.calls[c.file] = l end
            l[#l + 1] = c
            if c.to then local t = callers[c.to]; if not t then t = {}; callers[c.to] = t end; t[c.file] = true end
        end
    end
    -- ── solve ── (labels only grow; a file is read when a record reaches it)
    local irs, order, lab = {}, {}, {}
    local function add(f)
        if irs[f] then return false end
        irs[f] = build(st, f); order[#order + 1] = f; s.read[f] = true
        return true
    end
    for _, f in ipairs(start) do add(f) end
    local loose = {} -- glob index (text) -> a path of it was stored under some other key: no map of it is trusted
    local function eval(t, into, cross, load)
        if t.op then
            for l in pairs(eval(t.t, {}, false, false)) do
                l = OPS[t.op](l, t, loose)
                local path = l:sub(1, 1) ~= 'R'
                if load then if path then into['R' .. l:sub(2)] = true end
                elseif not (path and cross) then into[l] = true end
            end
        elseif t.u then for _, x in ipairs(t.u) do eval(x, into, cross, load) end
        elseif t.d then eval(t.d, into, cross, true)
        elseif t.g then if load then into['R' .. t.g] = true elseif not cross then into['P' .. t.g] = true end
        else
            for l in pairs(lab[t.v] or {}) do
                local path = l:sub(1, 1) ~= 'R'
                if load then if path and not t.cross then into['R' .. l:sub(2)] = true end
                elseif not (path and (cross or t.cross)) then into[l] = true end
            end
        end
        return into
    end
    local grew = true
    while grew do
        grew = false
        local moved = true
        while moved do
            moved = false
            for _, f in ipairs(order) do
                for _, k in ipairs(irs[f].cons) do
                    for l in pairs(eval(k[2], {}, k[3])) do
                        -- ("the entry THIS call was asked for" holds in the loader's own locals and results: kept anywhere
                        -- else — a module's cache, another function's argument — the next call may read it)
                        local fn = l:match(PARAM .. '(.*)' .. PARAM)
                        if fn then
                            local own, res = st.own[fn], 'r:' .. fn .. ':'
                            if not (own and k[1]:sub(1, #own) == own) and k[1]:sub(1, #res) ~= res then l = whole(l) end
                        end
                        local set = lab[k[1]]; if not set then set = {}; lab[k[1]] = set end
                        if not set[l] then set[l] = true; moved = true end
                    end
                end
            end
        end
        local want = {}
        for key, set in pairs(lab) do
            local kind, id = key:match('^([pr]):(.*):%d+$')
            local rec = false
            for l in pairs(set) do if l:sub(1, 1) == 'R' then rec = true end end
            if kind and rec then
                if kind == 'p' then want[st.byid[id].file] = true
                else for f in pairs(callers[id] or {}) do want[f] = true end end
            end
        end
        local l = vim.tbl_keys(want); table.sort(l)
        for _, f in ipairs(l) do if f:match('%.lua$') and add(f) then grew = true end end
    end
    -- ── the calls ──
    local have = {}
    for _, e in ipairs(data.edges) do if e.kind == 'ref' then have[e.from .. '\31' .. e.to] = e end end
    local members, reached = {}, {} -- glob -> field -> { ids }; glob -> the arms a call reaches
    -- the functions `field` of the files an unfolded directory's written end points at
    local maybe = {}
    local function pointed(g, field)
        local m = maybe[g]
        if not m then
            m = {}; maybe[g] = m
            local G, in_g = st.globs[g], {}
            for _, f in ipairs(G.files) do in_g[f] = true end
            for _, o in ipairs(G.rx and G.outside or {}) do
                for _, f in ipairs(o.tail and st.files or {}) do
                    local dir, base = f:match('^(.*)/([^/]*)$')
                    if dir and not in_g[f] and base:match(G.rx) and require('cartograph.loadpath').ends(dir, o.tail) then
                        in_g[f] = true
                        for k, id in pairs(fields_of(st, f)) do m[k] = m[k] or {}; table.insert(m[k], id) end
                    end
                end
            end
        end
        return m[field]
    end
    local function arms(g, field)
        local m = members[g]
        if not m then
            m = {}; members[g] = m
            for _, f in ipairs(st.globs[g].files) do
                local fs = fields_of(st, f)
                if not next(fs) then st.globs[g].unread = (st.globs[g].unread or 0) + 1 end
                for k, id in pairs(fs) do m[k] = m[k] or {}; table.insert(m[k], id) end
            end
        end
        return m[field] or {}
    end
    -- of `ids`, the functions of the entries asked for (`only` = { [name] = true } | nil, every entry)
    local function asked(ids, only)
        if not only or not ids then return ids end
        local out = {}
        for _, id in ipairs(ids) do if only[base(st.byid[id].file)] then out[#out + 1] = id end end
        return out
    end
    for _, f in ipairs(order) do
        for _, k in ipairs(irs[f].sinks) do
            local gs, only, every = {}, {}, {}
            for l in pairs(eval(k[1], {})) do
                if l:sub(1, 1) == 'R' then
                    local n, e = whole(l):sub(2), l:match('^%a%d+' .. ENTRY .. '(.*)$')
                    local g = tonumber(n)
                    if not only[g] then only[g] = {}; gs[#gs + 1] = g end
                    if e and not loose[n] then only[g][e] = true else every[g] = true end
                end
            end
            table.sort(gs)
            local c = k[3]
            -- (a link the NAME JOIN guessed settles nothing: it stays, and the arms join it; a binding's link is the answer)
            for _, g in ipairs((not c.to or c.inferred) and gs or {}) do
                local which = not every[g] and only[g] or nil
                local G, to = st.globs[g], asked(arms(g, k[2]), which)
                G.sites = (G.sites or 0) + 1
                if #to > 0 then
                    s.sites = s.sites + 1
                    s.rows[#s.rows + 1] = { file = c.file, line = c.line, call = c.full or c.callee, member = k[2], glob = G.name, arms = #to }
                end
                local may = asked(pointed(g, k[2]), which)
                if may and #may > 0 then
                    s.gaps[#s.gaps + 1] = { kind = 'loader-unfolded', file = c.file, line = c.line, call = c.full or c.callee, member = k[2],
                        path = G.expr, why = 'unknown', load = G.line, load_file = G.file, to = may, step = require('cartograph.loadpath').STEP }
                end
                for _, id in ipairs(to) do
                    local from = c.fn or c.file
                    reached[g] = reached[g] or {}; reached[g][id] = true
                    local e = have[from .. '\31' .. id]
                    if not e then
                        e = { from = from, to = id, kind = 'ref', at = { c.at }, inferred = true, dyn = true,
                            pop = { rule = 'loader', tables = { G.name }, closed = false } }
                        have[from .. '\31' .. id] = e; data.edges[#data.edges + 1] = e; s.edges = s.edges + 1
                    elseif e.pop and e.pop.rule == 'loader' then
                        local last = e.at[#e.at]
                        if not (atr.sl(last) == atr.sl(c.at) and atr.sc(last) == atr.sc(c.at)) then e.at[#e.at + 1] = c.at end
                        if not vim.tbl_contains(e.pop.tables, G.name) then table.insert(e.pop.tables, G.name) end
                    end
                end
            end
        end
    end
    for i, g in ipairs(st.globs) do
        if g.sites and #g.files > 0 then s.loaders = s.loaders + 1 end
        if reached[i] and #g.outside > 0 then
            local ids = vim.tbl_keys(reached[i]); table.sort(ids)
            s.gaps[#s.gaps + 1] = { kind = 'loader-layer-outside', file = g.file, line = g.line, call = g.expr, tname = g.name, outside = g.outside,
                to = ids, step = 'the directory\'s own files: no file there is in this graph' }
        end
    end
    require('cartograph.loadpath').sort_gaps(s.gaps)
    return s
end

--- after a save: re-run when a touched file is one the pass read, or lies in a listed directory (added, edited or gone)
--- -> true when it ran
function M.refresh(data, touched)
    local s = data.dispatchload
    if not s or #s.globs == 0 then return false end
    for _, f in ipairs(touched or {}) do
        local hit = s.read[f]
        for _, g in ipairs(hit and {} or s.globs) do
            for _, d in ipairs(g.dirs) do if d == '' or f:sub(1, #d + 1) == d .. '/' then hit = true end end
        end
        if hit then M.attach(data); return true end
    end
    return false
end

--- the open path's line (nil when no loader was followed)
function M.summary(s)
    if not s or s.edges == 0 then return nil end
    return ('loaders: %d director%s of modules reached by %d call(s) on a loaded record, %d edge(s) (a lower bound)')
        :format(s.loaders, s.loaders == 1 and 'y' or 'ies', s.sites, s.edges)
end

return M
