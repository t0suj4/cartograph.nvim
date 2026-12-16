-- dispatchgaps — THE DISPATCH READS dispatchtab COULD NOT FOLLOW, each with the functions it MAY reach (CART-2345).
-- @langs lua python
--
-- dispatchtab joins a `T[k](...)` to T's arms, or says nothing: an arm with no node was a count, a read through a local
-- assigned again was a count, and a root that is no table of this function was not seen. So a function behind one of
-- them answered `escapes` with no site, and the reader fell back to grep. A GAP IS A POINTER, NEVER AN EDGE: it names the
-- site, the table, what is missing, and the step that would decide it. edges_callers shows them as notes.
--
--   unnamed-arm                T is read, and its arm `k = mod.f` has no node in T's file (an import, or two same-named
--                              candidates). `to` = f in the module `mod` is bound to (decided), else every function
--                              spelled f (not decided). A `lambda` arm has no name to look for: no gap.
--   dispatch-alias-unfollowed  `local h = T[k]; if .. then h = other end; h(x)`: h has several values, T's arms are some
--   dispatch-root-untyped      `t[k](x)` where t is a PARAMETER, a CALL's result or a REQUIRE. Made only where a table of
--                              functions is seen to arrive: T passed at that parameter, returned by that function, or
--                              returned by that module. Everything else would put every such site on every function.
--   registry-unkeyed           a registrar APPENDS this function to a list (`table.insert(X, fn)`, dispatchreg.lua) and no
--                              read of X that calls an entry was followed: no key tells the entries apart, so whoever
--                              runs the list may call it. A list with a followed loop has rows instead (CART-2343).
--
-- LUA ONLY for the last three (dispatchtab reads those forms off the lua tree). ⚠ SESSION-LIVE, like dispatchtab.
local M = {}

local atr = require 'cartograph.at'
local callrec = require 'cartograph.callrec'
local argv = require 'cartograph.argv'
local tsutil = require 'cartograph.spec.tsutil'

--- what would decide each kind: the note says it, so "missing" is a pointer
M.STEP = {
    import = 'an arm bound to its import (dispatchtab joins same-file arms only)',
    alias = 'flow-sensitive values for the local (dispatchtab follows a local assigned once)',
    param = 'receiver typing: flowtype on demand (CART-1621)',
    call = 'receiver typing: flowtype on demand (CART-1621)',
    registry = 'the reader of the list: a loop or an index in the table\'s own file is followed, any other is not',
    require = 'the module\'s returned record, read where the call is a form dispatchmod follows (CART-2348)',
}

local LUA_IDENT = { identifier = true }
local LUA_CALL = { function_call = true }
local LUA_RETURN = { return_statement = true }
local LUA_FUNCTION = { function_declaration = true, function_definition = true }
local LUA_TABLE = { table_constructor = true }
local LUA_FIELD = { field = true }
local LUA_DOT = { dot_index_expression = true }
local LUA_ASSIGN = { assignment_statement = true }

local function tail(name) return type(name) == 'string' and name:match('([%a_][%w_]*)$') or nil end

--- file -> bound name -> the module file it is bound to (false: bound to two)
local function imports(data)
    local out = {}
    for _, e in ipairs(data.edges or {}) do
        if e.kind == 'import' and e.bind and e.from and e.to then
            local f = out[e.from]; if not f then f = {}; out[e.from] = f end
            if f[e.bind] == nil then f[e.bind] = e.to elseif f[e.bind] ~= e.to then f[e.bind] = false end
        end
    end
    return out
end

-- an arm `k = ref` with no node -> the functions it may name
local function unnamed_arms(data, st, binds, out)
    if #st.unrefs == 0 then return end
    local bytail = {}
    for _, n in ipairs(data.nodes or {}) do
        local t = (n.kind == 'function' or n.kind == 'method') and not n.torn and not n.decl and tail(n.name)
        if t then local l = bytail[t] or {}; bytail[t] = l; l[#l + 1] = n end
    end
    for _, u in ipairs(st.unrefs) do
        local root = u.ref:match('^([%a_][%w_]*)')
        local mod = binds[u.file] and binds[u.file][root]
        local to = {}
        for _, n in ipairs(bytail[tail(u.ref) or ''] or {}) do
            -- (bound to a module: that module's only — a same-named function elsewhere is not this arm)
            if not mod or n.file == mod then to[#to + 1] = n.id end
        end
        if #to > 0 then
            local r = u.reads[1]
            out[#out + 1] = { kind = 'unnamed-arm', file = r.file, line = r.line, call = r.call, reads = u.reads, table = u.table,
                tname = u.name, tfile = u.file, tline = u.line, key = u.key, member = u.member, ref = u.ref,
                decided = (mod and #to == 1) or false, to = to, step = M.STEP.import }
        end
    end
end

local function ids(targets)
    local to, seen = {}, {}
    for _, a in ipairs(targets) do if not seen[a.to] then seen[a.to] = true; to[#to + 1] = a.to end end
    return to
end

-- a local assigned again, one of whose values is `T[k]`
local function aliases(st, out)
    for _, a in ipairs(st.aliased) do
        local to = {}
        for _, id in ipairs(ids(a.to)) do
            local k = a.from .. '\31' .. id
            -- (a pair the graph already holds is a row: nothing is missing)
            if not (st.called[k] or st.seen[k]) then to[#to + 1] = id end
        end
        if #to > 0 then
            local also = {}
            for _, l in ipairs(a.at) do if l ~= a.read then also[#also + 1] = l end end
            out[#out + 1] = { kind = 'dispatch-alias-unfollowed', file = a.call.file, line = a.call.line,
                call = a.call.full or a.call.callee, name = a.name, why = a.why, read = a.read, also = also, member = a.member,
                table = a.table, tname = a.tname, to = to, step = M.STEP.alias }
        end
    end
end

-- what the file returns, when that is one name: `return T`
local function returned(T, node)
    local last
    for _, c in tsutil.inamed, node, -1 do if LUA_RETURN[c:type()] then last = c end end
    local l = last and last:named_child(0)
    local e = l and (LUA_IDENT[l:type()] and l or l:named_child_count() == 1 and l:named_child(0))
    return e and LUA_IDENT[e:type()] and vim.treesitter.get_node_text(e, T.src) or nil
end

-- the root's name where call `c` spells its table read: `t[k](…)` / `t[k].run(…)`. `pcall(t[k], …)` and a call through a
-- local (`local h = t[k]; h(…)`) do not spell it -> nil; a call resolved to one function is none of them -> false.
-- A COST gate: with the arrivals below it decides which files are parsed, and nothing else
local function spelled_root(c)
    local full = c.full or c.callee
    if type(full) ~= 'string' or (c.to and not c.inferred) then return false end
    return full:match('^([%a_][%w_]*)%[')
end

--- does table record { t, t2 } hold a function at all? (tables2 is every literal with a table in it: mostly plain data)
function M.callable(t, t2)
    if t then return true end
    for _, x in pairs(t2.var.data or {}) do
        for _, m in pairs(type(x) == 'table' and x or {}) do
            if type(m) == 'table' and (m.ref or m.expr == 'function') then return true end
        end
    end
    return false
end

-- a dispatch root that is a parameter, a call's result or a require, where a table of functions is seen to arrive
local function roots(data, st, binds, out)
    local DT = require 'cartograph.dispatchtab'
    -- the tables used WHOLE: from -> name -> { t, t2, vid } (from = a function, or the file for module-level code)
    local whole = {}
    for _, e in ipairs(data.edges or {}) do
        local t, t2 = nil, nil
        if e.kind == 'use' and e.from then t, t2 = st.tables[e.to], st.tables2[e.to] end
        local v = (t or t2) and (t or t2).var
        if v and type(v.file) == 'string' and v.file:match('%.lua$') and (not e.flds or e.flds['']) and M.callable(t, t2) then
            local w = whole[e.from] or {}; whole[e.from] = w
            w[v.name] = { t = t, t2 = t2, vid = e.to, var = v }
        end
    end
    if not next(whole) then return end
    -- function -> parameter name -> the calls that hand it a table there
    local arrive = {}
    for _, c in ipairs(data.calls or {}) do
        local names = c.to and whole[c.fn or c.file]
        local g = names and st.byid[c.to]
        for i = 1, g and g.params and argv.n(c) or 0 do
            local a = argv.at(c, i)
            local w = a and a.k == 'local' and names[a.name]
            if w and g.params[i] then
                local f = arrive[c.to] or {}; arrive[c.to] = f
                local l = f[g.params[i]] or {}; f[g.params[i]] = l
                l[#l + 1] = { bind = 'param', w = w, file = c.file, line = c.line }
            end
        end
    end
    -- function -> its calls to functions that use a table whole (they may RETURN it), by position
    local made = {}
    for _, c in ipairs(data.calls or {}) do
        local g = c.to and c.fn and c.at and whole[c.to] and st.byid[c.to]
        if g and g.kind ~= 'module' then
            local l = made[c.fn] or {}; made[c.fn] = l
            l[atr.sl(c.at) .. ':' .. atr.sc(c.at)] = c
        end
    end
    -- function -> it reads an IMPORT by a computed key (the extractor's own use edge on the bound local)
    local keyed = {}
    for _, e in ipairs(data.edges or {}) do
        local v = e.kind == 'use' and e.flds and e.flds['[]'] and st.vars[e.to]
        local m = v and binds[v.file] and binds[v.file][v.name]
        if m and whole[m] then keyed[e.from] = true end
    end
    -- the calls worth a parse, by file
    local byfile, files = {}, {}
    for _, c in ipairs(data.calls or {}) do
        local from, file = c.fn, c.file
        local a = from and arrive[from]
        if from and (a or made[from] or keyed[from]) and c.at and type(file) == 'string' and file:match('%.lua$') then
            local root = spelled_root(c)
            if root == nil or (root and (made[from] or keyed[from] or a[root])) then
                if not byfile[file] then byfile[file] = {}; files[#files + 1] = file end
                table.insert(byfile[file], c)
            end
        end
    end
    -- the table a function / a module returns by name, read off its tree once -> w | false. The tree is not kept
    local ret = {}
    local function returns(from)
        if ret[from] == nil then
            local n = st.byid[from]
            local fn = n and n.kind ~= 'module' -- (a file's own code: from = the file, its module node's id)
            local file = fn and n.file or from
            local T, fresh = st.tree_of(file)
            local node = T and T.root
            if T and fn then local f = st.fn_node(T, n); node = f and f:field('body')[1] end
            ret[from] = node and whole[from][returned(T, node) or ''] or false
            if fresh then st.drop_tree(file) end
        end
        return ret[from]
    end
    local function look(T, c)
        local from = c.fn
        local fnode = st.fn_node(T, st.byid[from])
        if not fnode then return end
        local l, c0 = atr.sl(c.at), atr.sc(c.at)
        local call = T.root:named_descendant_for_range(l, c0, l, c0)
        while call and not LUA_CALL[call:type()] do call = call:parent() end
        if not call then return end
        local names = T.scans[fnode:id()]
        if not names then names = DT._scan_names(fnode, T.src); T.scans[fnode:id()] = names end
        local d = DT._dispatch_expr(call, names, T.src, true)
        local root = d and d.base
        if not (root and LUA_IDENT[root:type()]) then return end
        local nm = vim.treesitter.get_node_text(root, T.src)
        local r, hits = names[nm], {}
        if not r then
            -- (no local of this function: the file's import binding)
            local m = binds[c.file] and binds[c.file][nm]
            local w = m and whole[m] and returns(m)
            if w then hits[1] = { bind = 'require', w = w, file = m, line = w.var.range and w.var.range.start.line } end
        elseif r.why == 'parameter' and r.decls == 0 and #r.at == 1 then
            hits = arrive[from] and arrive[from][nm] or hits
        elseif not r.why and r.decls == 1 and r.init and LUA_CALL[r.init:type()] then
            local sl, sc = r.init:start()
            local h = made[from] and made[from][sl .. ':' .. sc]
            local w = h and returns(h.to)
            if w then hits[1] = { bind = 'call', w = w, file = h.file, line = h.line } end
        end
        for _, h in ipairs(hits) do
            local t = (d.member and h.w.t2) or h.w.t
            local to = {}
            for _, id in ipairs(t and ids((st.arm_targets(t, d.member))) or {}) do
                local k = from .. '\31' .. id
                if not (st.called[k] or st.seen[k]) then to[#to + 1] = id end
            end
            if #to > 0 then
                out[#out + 1] = { kind = 'dispatch-root-untyped', file = c.file, line = c.line, call = c.full or c.callee,
                    root = nm, bind = h.bind, member = d.member, table = h.w.vid, tname = h.w.var.name,
                    from = { file = h.file, line = h.line }, to = to, step = M.STEP[h.bind] }
            end
        end
    end
    for _, file in ipairs(files) do
        local T, fresh = st.tree_of(file)
        for _, c in ipairs(T and byfile[file] or {}) do look(T, c) end
        if fresh then st.drop_tree(file) end
    end
end

-- the functions appended to a list that no followed read calls
local function unkeyed(reg, out)
    for id, t in pairs(reg and reg.tables or {}) do
        for _, a in ipairs(not t.read and t.arms or {}) do
            if a.list then
                local to = { a.to }
                for _, f in pairs(a.fields) do to[#to + 1] = f end
                table.sort(to)
                out[#out + 1] = { kind = 'registry-unkeyed', file = a.file, line = a.line, call = a.call, table = id,
                    tname = t.var.name .. (t.field and ('.' .. t.field) or ''), n = #t.arms,
                    from = { file = t.var.file, line = t.var.range and atr.sl(t.var.range) }, to = to, step = M.STEP.registry }
            end
        end
    end
end

--- the gaps of one dispatchtab.attach -> a list, ordered by kind, site and table (0-based lines)
function M.attach(data, st)
    local out, binds = {}, imports(data)
    unnamed_arms(data, st, binds, out)
    aliases(st, out)
    roots(data, st, binds, out)
    unkeyed(st.registry, out)
    local function key(g)
        return ('%s\31%s\31%08d\31%s\31%s\31%s\31%s:%08d'):format(g.kind, g.file, g.line or 0, g.call or '', g.table or '',
            (g.member or '') .. '.' .. (g.key or ''), g.from and g.from.file or '', g.from and g.from.line or 0)
    end
    local keys = {}
    for _, g in ipairs(out) do keys[g] = key(g) end
    table.sort(out, function (a, b) return keys[a] < keys[b] end)
    return out
end

-- ── the tables a function is stored in (asked per query, off the one file's tree) ────────────────────────────────

-- the outermost table literal around `n`, and the key path down to it -> node, { key … }
local function outermost(n, src)
    local path, top = {}, nil
    while n do
        local p = n:parent()
        if p and LUA_FIELD[p:type()] then
            local k = p:field('name')[1]
            if not k then
                local i = 0
                for _, c in tsutil.inamed, p:parent(), -1 do
                    if LUA_FIELD[c:type()] and not c:field('name')[1] then i = i + 1 end
                    if c:equal(p) then break end
                end
                table.insert(path, 1, tostring(i))
            else
                table.insert(path, 1, (vim.treesitter.get_node_text(k, src):gsub('^["\']', ''):gsub('["\']$', '')))
            end
            p = p:parent()
        end
        if not (p and LUA_TABLE[p:type()]) then break end
        top, n = p, p
    end
    return top, path
end

-- what holds a table literal: `local T = {…}` / `M.T = {…}` -> its name; an argument -> the call; a return
local function owner_of(top, src)
    local p = top:parent()
    local i = 0
    if p and p:type() == 'expression_list' then
        for _, c in tsutil.inamed, p, -1 do if c:equal(top) then break end; i = i + 1 end
        p = p:parent()
    end
    if p and LUA_ASSIGN[p:type()] then
        local v = p:named_child(0) and p:named_child(0):named_child(i)
        return 'table', v and vim.treesitter.get_node_text(v, src) or nil
    elseif p and LUA_RETURN[p:type()] then return 'returned', nil
    elseif p and p:parent() and LUA_CALL[p:parent():type()] then
        local f = p:parent():field('name')[1]
        return 'argument', f and vim.treesitter.get_node_text(f, src) or nil
    end
    return 'expression', nil
end

--- what `holders` reads of a graph, built once per graph: the nodes by id, a file's vars, a var's use edges
function M.context(data)
    local x = { byid = {}, vars = {}, uses = {} }
    for _, n in ipairs(data.nodes or {}) do
        x.byid[n.id] = n
        if n.kind == 'var' and n.file then local l = x.vars[n.file] or {}; x.vars[n.file] = l; l[#l + 1] = n end
    end
    for _, e in ipairs(data.edges or {}) do
        if e.kind == 'use' and e.to then local l = x.uses[e.to] or {}; x.uses[e.to] = l; l[#l + 1] = e end
    end
    return x
end

--- the table literals of its own file that hold function node `n` as a value, in source order -> { { table = the
--- owner's name | nil, owner = 'table' | 'argument' | 'returned' | 'expression', key = 'a.run', line, reads = { the
--- sites that index the table }, leaves = { the sites where its whole value goes on } } } (0-based lines); nil where
--- the file is not lua or cannot be read. `ctx` = M.context(data).
function M.holders(data, n, ctx)
    local src = type(n.file) == 'string' and n.file:match('%.lua$') and require('cartograph.source').text_reader(data)(n.file)
    local root = src and require('cartograph.parsecache').root(src, 'lua')
    if not root or type(n.name) ~= 'string' or not n.range then return nil end
    local DT = require 'cartograph.dispatchtab'
    local text = vim.treesitter.get_node_text
    local dotted = n.name:gsub(':', '.')
    local leaf = tail(n.name)
    local nl, nc = atr.sl(n.range), atr.sc(n.range)
    local scans, out = {}, {}
    -- (is `name` at `at` the module's own, or a local / parameter of a function between the two? A function that holds
    -- the definition too is no shadow: the definition is its local)
    local function shadowed(at, name)
        local f = at:parent()
        while f do
            if LUA_FUNCTION[f:type()] then
                local sr, sc, er, ec = f:range()
                local holds = (sr < nl or (sr == nl and sc < nc)) and (er > nl or (er == nl and ec > nc))
                if holds then return false end
                local s = scans[f:id()]
                if not s then s = DT._scan_names(f, src); scans[f:id()] = s end
                if s[name] then return true end
            end
            f = f:parent()
        end
        return false
    end
    local function value(x)
        local p = x:parent()
        if not (p and LUA_FIELD[p:type()]) then return end
        local v = p:field('value')[1]
        if not (v and v:equal(x)) then return end
        local base = text(x, src):match('^([%a_][%w_]*)')
        if not base or shadowed(x, base) then return end
        local top, path = outermost(x, src)
        if not top then return end
        local kind, name = owner_of(top, src)
        local h = { owner = kind, table = name, key = table.concat(path, '.'), line = (x:start()), reads = {}, leaves = {} }
        -- (the var, or the field of a var, the literal is stored in: its use edges say who reads it)
        local vname, field = (name or ''):match('^([%a_][%w_]*)%.?([%a_]?[%w_]*)$')
        local tl = top:start()
        for _, m in ipairs(kind == 'table' and vname and ctx.vars[n.file] or {}) do
            if m.name == vname and m.range
                and (field ~= '' or (atr.sl(m.range) <= tl and atr.el(m.range) >= tl)) then
                for _, e in ipairs(ctx.uses[m.id] or {}) do
                    local fl = e.flds
                    local f = field ~= '' and field or nil
                    local whole = not f and (not fl or fl[''])
                    local indexed = fl and ((f and fl[f] and e.from ~= n.file) or (not f and fl['[]']))
                    local from = ctx.byid[e.from] and ctx.byid[e.from].file or e.from
                    for _, at in ipairs((whole or indexed) and e.at or {}) do
                        local l = whole and h.leaves or h.reads
                        l[#l + 1] = { file = from, line = atr.sl(at) }
                    end
                end
            end
        end
        out[#out + 1] = h
    end
    -- (the candidates are the places its last word is written; the TREE decides which of them is the value of a field)
    local row = -1
    for line in (src .. '\n'):gmatch('(.-)\n') do
        row = row + 1
        local from = 1
        while leaf do
            local a, b = line:find(leaf, from, true)
            if not a then break end
            from = b + 1
            local x = root:named_descendant_for_range(row, a - 1, row, b)
            while x and (LUA_IDENT[x:type()] or LUA_DOT[x:type()]) do
                if text(x, src) == dotted then value(x); break end
                x = x:parent()
            end
        end
    end
    return out
end

return M
