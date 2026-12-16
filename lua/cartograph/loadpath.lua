-- loadpath — A FILE LOADED BY A PATH BUILT FROM THE LOADER'S OWN LOCATION (CART-2344).
-- @langs lua
--
--     local here = debug.getinfo(1, 'S').source:sub(2):match('^(.*)/[^/]*$')
--     local bench = dofile(here .. '/bench.lua')
--     bench.bootstrap()
--
-- `debug.getinfo(1, 'S').source` is `@` and the file's own path: a constant per file. So the argument folds — through
-- locals assigned once, `..`, `:sub` / `:match` / `:gsub` / `or`, vim.fn.fnamemodify / vim.fs.dirname — to a file of this tree:
--   the load        an `import` edge, `inferred`, `via = 'self-path'`, with the name it is bound to
--   `bench.f()`     where bench is that local, assigned once, or the load itself (`dofile(here .. 'x.lua').f()`): the
--                   one function `M.f` of the loaded file, M the name the file returns. A call the graph left without a
--                   target gets it (`c.to`, inferred, prov `self-path`) and a hedged `ref` edge; one the name join
--                   linked ELSEWHERE is counted (`disagree`) and left as it is.
-- HEDGED because the chunk's name is what the loader was given: every fold here assumes the file was loaded by its path.
-- NOT FOLDED, AND COUNTED by reason: `cwd` (vim.fn.getcwd(), a relative path: known only when it runs), `outside` (a
-- path that leaves the tree, or names no file of the graph), `unknown` (anything else: a parameter, arg[1], a glob).
--   A call THROUGH a load that did not fold is a `loader-unfolded` gap (`gaps`, shown by edges_callers as a note, CART-2345)
--   where the path's written end (`vim.fn.getcwd() .. '/tools/bench.lua'`) is a file of the tree that returns that
--   function. A path with no written end points at nothing, and makes no note.
-- ⚠ SESSION-LIVE, a post-pass (cartograph.postpass), before dispatchtab: folding in extraction would move every lua pin.
local M = {}

local atr = require 'cartograph.at'
local tsutil = require 'cartograph.spec.tsutil'

local LUA_CALL = { function_call = true }
local LUA_IDENT = { identifier = true }
local LUA_DOT = { dot_index_expression = true }
local LUA_METHOD = { method_index_expression = true }
local LUA_STRING = { string = true }
local LUA_NUMBER = { number = true }
local LUA_BINARY = { binary_expression = true }
local LUA_FUNCTION = { function_declaration = true, function_definition = true }
local LUA_DECL = { variable_declaration = true }
local LUA_ASSIGN = { assignment_statement = true }
local LUA_RETURN = { return_statement = true }

-- the tree's root in a folded path: never the real one, so an answer does not depend on where the checkout sits
local ROOT = '/@root@'

local function text(n, src) return vim.treesitter.get_node_text(n, src) end

-- vim's filename modifiers, the ones a path idiom uses; nil for any other
local function modify(p, mods)
    local rest = mods
    while rest ~= '' do
        local m; m, rest = rest:match('^:(%a)(.*)$')
        if m == 'p' then if p:sub(1, 1) ~= '/' then return nil end
        elseif m == 'h' then p = p:match('^(.*)/[^/]*$') or '.'; if p == '' then p = '/' end
        elseif m == 't' then p = p:match('[^/]*$')
        elseif m == 'r' then p = p:match('^(.*[^/])%.[^./]*$') or p
        else return nil end
    end
    return p
end

-- `/a//b/../c` -> `/a/c`; nil when it climbs past `/`
local function normal(p)
    local out = {}
    for s in p:gmatch('[^/]+') do
        if s == '..' then if #out == 0 then return nil end; out[#out] = nil
        elseif s ~= '.' then out[#out + 1] = s end
    end
    return '/' .. table.concat(out, '/')
end

-- every name bound or assigned at a chunk, its functions' assignments included -> name -> { n, init }
local function chunk_names(root, src)
    local out = {}
    local function add(nm, init)
        local r = out[nm]; if not r then r = { n = 0 }; out[nm] = r end
        r.n, r.init = r.n + 1, init
    end
    local function walk(n, infn, declared)
        local t = n:type()
        if LUA_FUNCTION[t] then infn = true end
        if LUA_ASSIGN[t] and not (declared and infn) then
            local l, r = n:named_child(0), n:named_child(1)
            for i = 0, (l and l:named_child_count() or 0) - 1 do
                local x = l:named_child(i)
                if LUA_IDENT[x:type()] then
                    add(text(x, src), l:named_child_count() == 1 and r and r:named_child_count() == 1 and r:named_child(0) or nil)
                end
            end
        end
        for _, c in tsutil.inamed, n, -1 do walk(c, infn, LUA_DECL[t] ~= nil) end
    end
    walk(root, false, false)
    return out
end

-- the expression a name holds at node `at`: its one value in the nearest function that binds it, else at the chunk
local function value_of(T, at, nm)
    local DT = require 'cartograph.dispatchtab'
    local x = at:parent()
    while x do
        if LUA_FUNCTION[x:type()] then
            local names = T.scans[x:id()]
            if not names then names = DT._scan_names(x, T.src); T.scans[x:id()] = names end
            local r = names[nm]
            if r then return not r.why and r.decls == 1 and #r.at == 1 and r.init or nil end
        end
        x = x:parent()
    end
    local r = T.chunk[nm]
    return r and r.n == 1 and r.init or nil
end

--- a binary expression's operator, as written
function M.operator(T, e)
    return T.src:sub(select(3, e:named_child(0):end_()) + 1, select(3, e:named_child(1):start())):match('^%s*(.-)%s*$')
end

-- the string expression `e` folds to | false (a match that fails) | nil, why
local function fold(T, e, depth)
    local DT = require 'cartograph.dispatchtab'
    e = DT._strip(e)
    if not e or depth > 12 then return nil, 'unknown' end
    local ty, src = e:type(), T.src
    if LUA_STRING[ty] then
        local c = e:field('content')[1]
        local s = c and text(c, src) or ''
        if s:find('\\', 1, true) then return nil, 'unknown' end
        return s
    elseif LUA_IDENT[ty] then
        local v = value_of(T, e, text(e, src))
        if not v then return nil, 'unknown' end
        return fold(T, v, depth + 1)
    elseif LUA_BINARY[ty] then
        local l, r = e:named_child(0), e:named_child(1)
        local op = M.operator(T, e)
        if op ~= '..' and op ~= 'or' then return nil, 'unknown' end
        local a, why = fold(T, l, depth + 1)
        if a == nil then return nil, why end
        if op == 'or' then if a then return a end; return fold(T, r, depth + 1) end
        local b, whyb = fold(T, r, depth + 1)
        if not (a and b) then return nil, whyb or 'unknown' end
        return a .. b
    elseif LUA_DOT[ty] then
        -- `debug.getinfo(1, 'S').source`
        local c = DT._strip(e:field('table')[1])
        if text(e:field('field')[1], src) == 'source' and c and LUA_CALL[c:type()]
            and text(c:field('name')[1], src) == 'debug.getinfo' then
            local a = c:field('arguments')[1]
            local lv, what = a:named_child(0), a:named_child(1)
            if lv and text(lv, src) == '1' and (not what or (LUA_STRING[what:type()] and text(what, src):find('S', 1, true))) then
                return '@' .. ROOT .. '/' .. T.file
            end
        end
        return nil, 'unknown'
    elseif LUA_CALL[ty] then
        local f, args = e:field('name')[1], e:field('arguments')[1]
        local fname = f and text(f, src)
        if fname == 'vim.fn.getcwd' then return nil, 'cwd' end
        local arg = {}
        for _, a in tsutil.inamed, args, -1 do arg[#arg + 1] = a end
        if fname == 'vim.fn.fnamemodify' and #arg == 2 then
            local p, why = fold(T, arg[1], depth + 1)
            local m = p and fold(T, arg[2], depth + 1)
            return p and m and modify(p, m) or nil, why or 'unknown'
        elseif fname == 'vim.fs.dirname' and #arg == 1 then
            local p, why = fold(T, arg[1], depth + 1)
            return p and modify(p, ':h') or nil, why or 'unknown'
        elseif f and LUA_METHOD[f:type()] then
            local m = text(f:field('method')[1], src)
            local s, why = fold(T, f:field('table')[1], depth + 1)
            if not s then return nil, why or 'unknown' end
            if m == 'sub' and (#arg == 1 or #arg == 2) then
                local i, j = tonumber(text(arg[1], src)), arg[2] and tonumber(text(arg[2], src))
                if i and (j or not arg[2]) then return s:sub(i, j or -1) end
            elseif m == 'match' and #arg == 1 and LUA_STRING[arg[1]:type()] then
                local c = arg[1]:field('content')[1]
                local ok, got = pcall(string.match, s, c and text(c, src) or '')
                if ok then return type(got) == 'string' and got or false end
            elseif m == 'gsub' and #arg == 2 and LUA_STRING[arg[1]:type()] and LUA_STRING[arg[2]:type()] then
                local a, b = arg[1]:field('content')[1], arg[2]:field('content')[1]
                local ok, got = pcall(string.gsub, s, a and text(a, src) or '', b and text(b, src) or '')
                if ok then return got end
            end
        end
        return nil, 'unknown'
    end
    return nil, 'unknown'
end

--- the end of a path the source WRITES, where the whole does not fold: `E .. '/tools/x.lua'` -> `tools/x.lua` | nil
function M.tail(T, e)
    local DT = require 'cartograph.dispatchtab'
    e = DT._strip(e)
    if not e then return nil end
    local s
    if LUA_STRING[e:type()] then s = fold(T, e, 0)
    elseif LUA_BINARY[e:type()] and M.operator(T, e) == '..' then s = fold(T, e:named_child(1), 0)
    elseif LUA_IDENT[e:type()] then
        local v = value_of(T, e, text(e, T.src))
        v = v and DT._strip(v)
        if v and LUA_BINARY[v:type()] then return M.tail(T, v) end
    end
    s = s and normal('/' .. s)
    return s and #s > 1 and s:sub(2) or nil
end
--- does `file` end in the path `tail`, at a directory boundary?
function M.ends(file, tail) return file == tail or file:sub(-#tail - 1) == '/' .. tail end
M.STEP = 'the first part of the path (a working directory, an argument): known only when it runs'
--- gaps in an order that does not depend on the walk
function M.sort_gaps(l)
    local key = {}
    for _, g in ipairs(l) do key[g] = ('%s\31%08d\31%s\31%s'):format(g.file, g.line or 0, g.kind, g.call or '') end
    table.sort(l, function (a, b) return key[a] < key[b] end)
    return l
end

--- a folded path -> the path relative to the tree's root ('' the root itself) | nil (not absolute, or not under it)
function M.relative(p)
    local full = p:sub(1, 1) == '/' and normal(p)
    if full == ROOT then return '' end
    return full and full:sub(1, #ROOT + 1) == ROOT .. '/' and full:sub(#ROOT + 2) or nil
end
--- a file's tree as fold / value_of read it | nil
function M.parse(read, file)
    local src = read(file)
    local root = src and require('cartograph.parsecache').root(src, 'lua')
    return root and { root = root, src = src, file = file, scans = {}, chunk = chunk_names(root, src) } or nil
end
M.fold, M.value_of = fold, value_of

-- the name a file returns: `return M`
local function returned(root, src)
    local last
    for _, c in tsutil.inamed, root, -1 do if LUA_RETURN[c:type()] then last = c end end
    local l = last and last:named_child(0)
    local e = l and (LUA_IDENT[l:type()] and l or l:named_child_count() == 1 and l:named_child(0))
    return e and LUA_IDENT[e:type()] and text(e, src) or nil
end

--- fold every computed `dofile` of `data` -> { loads, folded, links, disagree, unfit, why = { reason -> n }, rows }
function M.attach(data)
    local DT = require 'cartograph.dispatchtab'
    local s = { loads = 0, folded = 0, links = 0, disagree = 0, unfit = 0, why = {}, rows = {}, gaps = {} }
    data.loadpath = s
    local files, want = {}, {}
    for _, c in ipairs(data.calls or {}) do
        if c.callee == 'dofile' and not c.to and c.at and type(c.file) == 'string' and c.file:match('%.lua$') and not want[c.file] then
            want[c.file] = {}; files[#files + 1] = c.file
        end
    end
    if #files == 0 then return s end
    for _, c in ipairs(data.calls) do
        if c.at and want[c.file] then table.insert(want[c.file], c) end
    end
    local modules, defs, refs, imports = {}, {}, {}, {}
    for _, n in ipairs(data.nodes) do
        if n.kind == 'module' then modules[n.id] = true
        elseif (n.kind == 'function' or n.kind == 'method') and n.name and n.file then
            local f = defs[n.file]; if not f then f = {}; defs[n.file] = f end
            local k = n.name:gsub(':', '.')
            f[k] = f[k] == nil and n or false -- (two of one name: no answer)
        end
    end
    for _, e in ipairs(data.edges or {}) do
        if e.kind == 'ref' then refs[e.from .. '\31' .. e.to] = e
        elseif e.kind == 'import' then imports[e.from .. '\31' .. e.to] = true end
    end
    local read = require('cartograph.source').text_reader(data)
    local function parse(file) return M.parse(read, file) end
    local ret = {} -- file -> the name it returns | false
    -- the one function `member` of what file `to` returns | nil
    local function member_of(to, member, T)
        if ret[to] == nil then
            local U = T and to == T.file and T or parse(to)
            ret[to] = U and returned(U.root, U.src) or false
        end
        return ret[to] and defs[to] and defs[to][ret[to] .. '.' .. member] or nil
    end
    local files_l = vim.tbl_keys(modules); table.sort(files_l)
    for _, file in ipairs(files) do
        local T = parse(file)
        if T then
            local target, reason = {}, {} -- the load's node id -> file | false, and why not
            local function load_of(call) -- a `dofile(…)` node -> the file of this tree it loads
                local id = call:id()
                if target[id] ~= nil then return target[id] end
                target[id] = false
                local args = call:field('arguments')[1]
                local a = args and args:named_child_count() == 1 and args:named_child(0)
                local p, why = nil, 'unknown'
                if a then p, why = fold(T, a, 0) end
                s.loads = s.loads + 1
                if p then
                    local rel = M.relative(p)
                    if p:sub(1, 1) ~= '/' then why = 'cwd'
                    elseif rel and modules[rel] then target[id] = rel; why = nil
                    else why = 'outside' end
                end
                if why or not p then s.why[why or 'unknown'] = (s.why[why or 'unknown'] or 0) + 1; reason[id] = why or 'unknown'
                else s.folded = s.folded + 1 end
                return target[id]
            end
            local function is_load(n) return n and LUA_CALL[n:type()] and text(n:field('name')[1], T.src) == 'dofile' end
            for _, c in ipairs(want[file]) do
                local l, c0 = atr.sl(c.at), atr.sc(c.at)
                local call = T.root:named_descendant_for_range(l, c0, l, c0)
                -- (a chain's calls start at one place: climb to the one this record names)
                while call do
                    local f = LUA_CALL[call:type()] and call:field('name')[1]
                    if f and text(f, T.src):match('([%a_][%w_]*)$') == c.callee then break end
                    call = call:parent()
                end
                if call and c.callee == 'dofile' and not c.to then
                    local to = load_of(call)
                    if to and to ~= file and not imports[file .. '\31' .. to] then
                        imports[file .. '\31' .. to] = true
                        -- (`local x = dofile(…)`: the name it is bound to)
                        local list = call:parent()
                        local asg = list and list:named_child_count() == 1 and list:parent()
                        local lhs = asg and LUA_ASSIGN[asg:type()] and asg:named_child(0)
                        local nm = lhs and lhs:named_child_count() == 1 and LUA_IDENT[lhs:named_child(0):type()] and text(lhs:named_child(0), T.src)
                        data.edges[#data.edges + 1] = { from = file, to = to, kind = 'import', inferred = true, via = 'self-path',
                            bind = nm or nil, at = { c.at } }
                    end
                elseif call then
                    local f = call:field('name')[1]
                    local base = (LUA_DOT[f:type()] or LUA_METHOD[f:type()]) and DT._strip(f:field('table')[1])
                    local ld = base and (is_load(base) and base or LUA_IDENT[base:type()] and DT._strip(value_of(T, base, text(base, T.src))))
                    local to = is_load(ld) and load_of(ld)
                    if to then
                        local d = member_of(to, c.callee, T)
                        if not d then s.unfit = s.unfit + 1
                        elseif c.to and c.to ~= d.id then s.disagree = s.disagree + 1
                        elseif not c.to then
                            c.to, c.inferred, c.refused, c.prov = d.id, true, nil, 'self-path'
                            local from = c.fn or file
                            local e = refs[from .. '\31' .. d.id]
                            if e then e.at = e.at or {}; e.at[#e.at + 1] = c.at
                            else
                                e = { from = from, to = d.id, kind = 'ref', at = { c.at }, inferred = true }
                                refs[from .. '\31' .. d.id] = e; data.edges[#data.edges + 1] = e
                            end
                            s.links = s.links + 1
                        end
                        s.rows[#s.rows + 1] = { file = file, line = l, call = c.full or c.callee, to = d and d.id, was = c.prov }
                    elseif is_load(ld) and not c.to then
                        local a = ld:field('arguments')[1]
                        a = a and a:named_child(0)
                        local tail, ids = a and M.tail(T, a), {}
                        for _, f2 in ipairs(tail and files_l or {}) do
                            local d = M.ends(f2, tail) and member_of(f2, c.callee, T)
                            if d then ids[#ids + 1] = d.id end
                        end
                        if #ids > 0 then
                            s.gaps[#s.gaps + 1] = { kind = 'loader-unfolded', file = file, line = l, call = c.full or c.callee, member = c.callee,
                                path = text(a, T.src):gsub('%s+', ' '), why = reason[ld:id()], load = (ld:start()), to = ids, step = M.STEP }
                        end
                    end
                end
            end
        end
    end
    M.sort_gaps(s.gaps)
    return s
end

--- the open path's line (nil when no load was folded)
function M.summary(s)
    if not s or s.folded == 0 then return nil end
    local why = {}
    for k, n in pairs(s.why) do why[#why + 1] = ('%d %s'):format(n, k) end
    table.sort(why)
    return ('load paths: %d of %d computed dofile(s) name a file of this tree, %d call(s) through them linked%s')
        :format(s.folded, s.loads, s.links, #why > 0 and (' (not folded: ' .. table.concat(why, ', ') .. ')') or '')
end

return M
