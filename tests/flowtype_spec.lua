-- cartograph.flowtype — WHAT VALUE REACHES A RECEIVER, BY FLOW (CART-1621). An inclusion points-to analysis: the
-- functions / tables / types that flow to an AMBIGUOUS call's receiver decide it — one function (exact, possibly one
-- the name join never listed), a type (string), or nothing claimed when an unknown value may arrive.

local ts = require 'cartograph.providers.treesitter'
local store = require 'cartograph.store'
local flowtype = require 'cartograph.flowtype'

local function tree(files)
    local root = vim.fn.tempname()
    for rel, src in pairs(files) do
        vim.fn.mkdir((root .. '/' .. rel):match('^(.*)/[^/]+$'), 'p')
        local fd = assert(io.open(root .. '/' .. rel, 'w')); fd:write(src); fd:close()
    end
    return root
end

local FILES = {
    -- (two modules each defining `get` and `lower`: every `x.get()` / `s:lower()` below is AMBIGUOUS by name)
    ['a.lua'] = 'local A = {}\nfunction A.get(t) t.n = 1; return t end\nfunction A.lower(s) return s end\nreturn A\n',
    ['b.lua'] = 'local B = {}\nfunction B.get(t) t.m = 2; return t end\nfunction B.lower(s) return s end\nreturn B\n',
    ['main.lua'] = table.concat({
        -- a record of closures returned by a constructor: `r.get` is the closure, not A.get / B.get
        'local function reader(src)',
        '  return { get = function (i) return src:sub(i, i) end }',
        'end',
        'local function first(src)',
        '  local r = reader(src)',
        '  return r.get(1)',
        'end',
        -- a receiver only ever a string BY FLOW (the parameter of a local function its callers hand literals):
        -- name:lower() is string.lower, neither A.lower nor B.lower
        'local function shout(name)',
        '  return name:lower()',
        'end',
        'local function greet() return shout("ada"), shout("bob") end',
        -- a dispatch table called through pcall: the handler reached is the table's
        'local VERBS = { get = function (t) return t end }',
        'local function run(verb, t)',
        '  local h = VERBS[verb]',
        '  local ok, v = pcall(h, t)',
        '  return v',
        'end',
        'return { first = first, greet = greet, run = run }',
    }, '\n'),
}

test('flowtype: a returned record\'s closure, a string-only receiver — decided by what FLOWS there, not by the name', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = tree(FILES)
    store.ingest(ts.extract(root))
    local R = flowtype.of(store, { open = false })
    vim.fn.delete(root, 'rf')
    local callrec = require 'cartograph.callrec'
    local by = {}
    for _, c in ipairs(store.data.calls) do
        if callrec.file(c) == 'main.lua' then by[tostring(callrec.full(c) or callrec.callee(c))] = R.verdict(c) end
    end
    local g = by['r.get']
    eq('exact', g and g.kind, 'the record\'s closure: ' .. vim.inspect(g))
    ok(g and g.targets[1] and g.targets[1]:match('^main%.lua::'), 'a main.lua function — neither A.get nor B.get: ' .. vim.inspect(g))
    local s = by['name:lower']
    eq('string', s and s.kind, 'only a string reaches s: ' .. vim.inspect(s))
end)

test('flowtype: a store into a SCALAR writes no field — the shared string object never holds `.body`; explain names a saturation (CART-1683)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local L3 = 'local function main() put("s"); put({}) end'
    local sinks = {}
    for i = 1, 70 do sinks[i] = 'sink({})' end -- (70 tables through one parameter: past CAP)
    local root = tree({
        ['m.lua'] = table.concat({
            'local function f() return 1 end',
            'local function put(x) x.body = f end', -- x is a string at one call, a table at the other
            L3,
            'local function sink(x) return x end',
            table.concat(sinks, '\n'),
            'return main' }, '\n') .. '\n',
    })
    store.ingest(ts.extract(root))
    local R = flowtype.of(store, { open = false, explain = true, keepsat = true })
    local so = R.object('type:string')
    ok(so, 'the string type object exists')
    eq(nil, R.field_port(so, 'body'), 'a string has no field to write: `x.body = f` raises on one')
    local tb = R.object('tbl:m.lua:2:' .. (L3:find('{', 1, true) - 1)) -- (an object's key: file, 0-based line and column)
    ok(tb and R.field_port(tb, 'body'), 'the table handed to put does get .body')
    -- (explain: the first sink table escaped through sink's saturated parameter, and that port saturated past CAP)
    local path = R.escape_of(R.object('tbl:m.lua:4:5'))
    ok(path[#path]:find('[saturated]', 1, true), 'escape_of ends at a saturated port: ' .. table.concat(path, ' | '))
    local late = R.escape_of(R.object('tbl:m.lua:73:5')) -- (the last: it reached the port AFTER it saturated)
    ok(late[#late]:find('[saturated]', 1, true), 'a late arrival is recorded too: ' .. table.concat(late, ' | '))
    local why = R.taint_path(R._escport)
    eq('<- saturated (past CAP)', why[#why], 'taint_path names the seed')
    vim.fn.delete(root, 'rf')
end)

test('flowtype: a load over many objects sharing one deep prototype chain walks the chain ONCE, not once per object (CART-1686)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    -- (50 objects, each its own allocation site, all with __index = P1, the head of a 30-link prototype chain linked
    -- AFTER the loads: each object's load `o.x` is replayed onto P1 once P1 is its prototype, and P1 already holds
    -- that load — the old code re-walked the whole chain every time: 1760 load_obj calls here, 290 with the return)
    local src = { 'local ' .. table.concat(vim.tbl_map(function (k) return 'P' .. k end, vim.fn.range(1, 30)), ', '),
        'local P31 = { x = 1 }', 'local get' }
    for k = 0, 49 do src[#src + 1] = ('local o%d = setmetatable({}, { __index = P1 })'):format(k) end
    src[#src + 1] = 'get = function (o) return o.x end'
    for k = 0, 49 do src[#src + 1] = ('get(o%d)'):format(k) end
    for k = 30, 1, -1 do src[#src + 1] = ('P%d = setmetatable({}, { __index = P%d })'):format(k, k + 1) end
    src[#src + 1] = 'return get'
    local root = tree({ ['m.lua'] = table.concat(src, '\n') .. '\n' })
    store.ingest(ts.extract(root))
    local R = flowtype.of(store, { open = false, ctx = false })
    ok(R.stats.loadvisits > 0, 'the counter counts')
    ok(R.stats.loadvisits < 500, 'linear in objects + chain, not their product: ' .. R.stats.loadvisits)
    vim.fn.delete(root, 'rf')
end)

test('flowtype: a store through a SATURATED base may write any escaped object\'s field — a load through that object\'s own port is partial (CART-1643 rule 1, CART-1696)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    -- (o holds A.run; o and 70 other tables reach g's parameter, which saturates: o ESCAPES. g writes `t.run = B.run`
    -- through it, which the solve no longer follows into o. A load o.run through o's own, untainted port must not
    -- answer a whole exact A.run — at run time it may be B.run)
    local sinks = {}
    for k = 1, 70 do sinks[k] = 'g({})' end
    local root = tree({
        ['a.lua'] = 'local A = {}\nfunction A.run(self) return 1 end\nreturn A\n',
        ['b.lua'] = 'local B = {}\nfunction B.run(self) return 2 end\nreturn B\n',
        ['m.lua'] = table.concat({
            'local A, B = require("a"), require("b")',
            'local o = { run = A.run }',
            'local function g(t) t.run = B.run end',
            'g(o)',
            table.concat(sinks, '\n'),
            'return o:run()' }, '\n') .. '\n' })
    store.ingest(ts.extract(root))
    local callrec = require 'cartograph.callrec'
    local call
    for _, c in ipairs(store.data.calls) do if callrec.full(c) == 'o:run' then call = c end end
    ok(call and call.refused, 'the call is ambiguous: ' .. vim.inspect(call and call.refused and call.refused.rule))
    local v = flowtype.of(store, { open = false }).verdict(call)
    ok(not (v and v.kind == 'exact' and not v.partial), 'no WHOLE exact through the escaped object: ' .. vim.inspect(v))
    vim.fn.delete(root, 'rf')
end)

-- (CART-1726: a function stored by a COMPUTED key may be any member — `M[op] = D[op]` overrides M.generalize when op is
-- 'generalize' — and a named load reads those stores too. A KEYED COPY `T[k] = S[k]` is field-wise: T gets S's members,
-- and keeps the ones S lacks)
local function kcase(src)
    local sinks = {}
    for k = 1, 70 do sinks[k] = src.sink or '' end
    local root = tree({
        ['a.lua'] = 'local A = {}\nfunction A.run(self) return 1 end\nfunction A.stop(self) return 1 end\nreturn A\n',
        ['b.lua'] = 'local B = {}\nfunction B.run(self) return 2 end\nfunction B.stop(self) return 2 end\nreturn B\n',
        ['m.lua'] = 'local A, B = require("a"), require("b")\n' .. src.body .. '\n' .. table.concat(sinks, '\n') .. '\nreturn o:run(), o:stop()\n' })
    store.ingest(ts.extract(root))
    local callrec = require 'cartograph.callrec'
    local R = flowtype.solve(store, { open = false, order = src.order })
    local v = {}
    for _, c in ipairs(store.data.calls) do
        local f = callrec.full(c)
        if f == 'o:run' or f == 'o:stop' then ok(c.refused, f .. ' is ambiguous'); v[f:sub(3)] = R.verdict(c) end
    end
    vim.fn.delete(root, 'rf')
    return v
end
local function whole(v, m) return v and v.kind == 'exact' and not v.partial and #v.targets == 1 and tostring(v.targets[1]):match('%u%.' .. m .. '@') end

-- (CART-2004, flowpath FLOW-0170: a constructor's LAST field, a call, stores EVERY value the call returns — `{ f() }` had
-- stored only f's first, so t[5] read A where Lua gives E. The route fixture ctor_trailing_call pins the soundness; this
-- pins BOTH sides of the predicate: a call in any other position, or parenthesized, still gives one value)
test('flowtype: only a constructor\'s LAST field, an unparenthesized call, stores every value (CART-2004)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local five = 'local function f() return A, A, A, A, B end\n'
    for what, c in pairs {
        ['the last field'] = { 'local t = { A, f() }', false },
        ['the only field'] = { 'local t = { f() }', false },
        ['a call not last'] = { 'local t = { f(), A }', true },
        ['a parenthesized call'] = { 'local t = { (f()) }', true },
        ['a call before a keyed field'] = { 'local t = { f(), k = 1 }', true },
        ['a KEYED last field'] = { 'local t = { k = f() }', true, 't.k' },
    } do
        local v = kcase { body = five .. c[1] .. '\nlocal o = ' .. (c[3] or 't[1]') }
        if c[2] then ok(whole(v.run, 'run'), what .. ': one value, t holds A only: ' .. vim.inspect(v.run))
        else ok(not whole(v.run, 'run'), what .. ': f\'s fifth value B reaches t: ' .. vim.inspect(v.run)) end
    end
end)

-- (CART-2005, flowpath FLOW-0170: debug.traceback([co,] msg [, level]) returns a msg that is no string and no number
-- UNCHANGED — the route fixtures traceback_msg / traceback_co_msg pin the pass-through on every Lua; this pins the other
-- side: a string message and a level stay out, the result is the string)
-- (CART-2006, flowpath FLOW-0170: a DIRECT assert returns every argument when the first is truthy — by name only the
-- signature's generic first result had flowed: `local a, b, c = assert(A, B, E)` gave c nothing and b only a taint.
-- The route fixtures assert_* cannot see it (the answer was partial); the result SETS can)
test('flowtype: a direct assert returns every argument — spread, forwarded, and no taint; table.foreach its callback\'s result (CART-2006)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = tree({
        ['m.lua'] = table.concat({
            'local A, B, E = {}, {}, {}',
            'local function sinkc(x) return x end',
            'local function sinkb(x) return x end',
            'local function sinka(x) return x end',
            'local function sinks(x) return x end',
            'local function sinkr(x) return x end',
            'local function sinkf(x) return x end',
            'local function sinki(x) return x end',
            'local function five() return A, A, A, A, E end',
            'local function v(...) local _, _, _, _, x = ...; sinkr(x) end',
            'local function caller() local a, b, c = assert(A, B, E); sinkc(c) end',
            'local function g01() local a, b = assert(A, E); sinkb(b) end',
            'local function g1() local a = assert(A, E); sinka(a) end',
            'local function g5() local a, b, c, d, e = assert(five()); sinks(e) end',
            'local function fwd() v(assert(A, A, A, A, E)) end',
            -- (the same class: table.foreach / foreachi return their callback's result — by name an `any` taint)
            'local function fe() sinkf(table.foreach({ 1 }, function (k, v) return E end)) end',
            'local function fi() sinki(table.foreachi({ A }, function (k, v) return v end)) end',
            'caller(); g01(); g1(); g5(); fwd(); fe(); fi()' }, '\n') .. '\n',
    })
    store.ingest(ts.extract(root))
    local R = flowtype.solve(store, { open = false, argprobes = true })
    vim.fn.delete(root, 'rf')
    local objs = {}
    for _, c in ipairs(store.data.calls) do
        local nm = (c.to or ''):match('::(sink%a)@')
        if nm then local l, why = R.arg_objs(c, 1); objs[nm] = l and table.concat(vim.fn.sort(l), ' ') or why end
    end
    local A, E = 'tbl:m.lua:0:16', 'tbl:m.lua:0:24'
    eq(E, objs.sinkc, 'the third argument is the third result: ' .. vim.inspect(objs))
    eq(E, objs.sinkb, 'the second, whole — no declared-`any` taint: ' .. vim.inspect(objs))
    eq(A, objs.sinka, 'one result is the first argument only: ' .. vim.inspect(objs))
    ok(tostring(objs.sinks):find(E, 1, true), 'past a spread last argument: ' .. vim.inspect(objs))
    ok(tostring(objs.sinkr):find(E, 1, true), 'a forwarded assert hands on every argument: ' .. vim.inspect(objs))
    eq(E, objs.sinkf, 'table.foreach returns its callback\'s result, whole: ' .. vim.inspect(objs))
    eq(A, objs.sinki, 'table.foreachi\'s callback gets the elements: ' .. vim.inspect(objs))
end)

-- (CART-2007, flowpath FLOW-0170: a builtin with NO MODEL, by name, indexes its arguments — os.time reads t.year … through
-- __index, a handler h(t, k) runs; a MODELLED raw builtin does not. The route fixtures *_index pin the run; this pins the
-- gate both sides, on the handlers' parameter sets)
test('flowtype: a model-less builtin runs its argument\'s __index; a modelled raw one does not (CART-2007)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = tree({
        ['m.lua'] = table.concat({
            'local function sinkh(x) return x end',
            'local function sinkr(x) return x end',
            'local E = setmetatable({}, { __index = function (t, k) sinkh(t) end })',
            'local W = setmetatable({}, { __index = function (t, k) sinkr(t) end })',
            'local n = os.time(E)',
            'local a, b, c = select(1, W), type(W), rawequal(W, W)',
            -- (a user object's own gsub is no string method: its argument is not indexed)
            'local U = { gsub = function (self, p, r) return 1 end }',
            'local d = U:gsub("a", W)',
            'return n, a, b, c, d' }, '\n') .. '\n',
    })
    store.ingest(ts.extract(root))
    local R = flowtype.solve(store, { open = false, argprobes = true })
    vim.fn.delete(root, 'rf')
    local objs = {}
    for _, c in ipairs(store.data.calls) do
        local nm = (c.to or ''):match('::(sink%a)@')
        if nm then local l, why = R.arg_objs(c, 1); objs[nm] = l and table.concat(vim.fn.sort(l), ' ') or why end
    end
    eq('tbl:m.lua:2:23', objs.sinkh, 'os.time indexes E: its handler runs with E: ' .. vim.inspect(objs))
    eq('', objs.sinkr, 'select / type / rawequal, a user object\'s gsub run no handler: ' .. vim.inspect(objs))
end)

-- (CART-2007: gsub hands a replacement its CAPTURES — strings, or a NUMBER for a position capture `()`, one argument
-- per capture; a table replacement is indexed by the first, a number key there — checked on lua5.1, LuaJIT, 5.4)
test('flowtype: gsub passes every capture, a position capture a number, to a function or a table replacement (CART-2007)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = tree({
        ['m.lua'] = table.concat({
            'local function sinkp(x) return x end',
            'local function sinky(x) return x end',
            'local function sinkk(x) return x end',
            'local a = ("ab"):gsub("()", function (p) sinkp(p) end)',
            'local b = ("k=v"):gsub("(%w)=(%w)", function (x, y) sinky(y) end)',
            'local c = ("ab"):gsub("()", setmetatable({}, { __index = function (t, k) sinkk(k) end }))',
            'return a, b, c' }, '\n') .. '\n',
    })
    store.ingest(ts.extract(root))
    local R = flowtype.solve(store, { open = false, argprobes = true })
    vim.fn.delete(root, 'rf')
    local objs = {}
    for _, c in ipairs(store.data.calls) do
        local nm = (c.to or ''):match('::(sink%a)@')
        if nm then local l, why = R.arg_objs(c, 1); objs[nm] = l and table.concat(vim.fn.sort(l), ' ') or why end
    end
    ok(tostring(objs.sinkp):find('type:number', 1, true), 'a position capture is a number: ' .. vim.inspect(objs))
    ok(tostring(objs.sinky):find('type:string', 1, true), 'the second capture is the second argument: ' .. vim.inspect(objs))
    ok(tostring(objs.sinkk):find('type:number', 1, true), 'a table replacement is indexed by a number there: ' .. vim.inspect(objs))
end)

-- (CART-2016: getinfo's `func` at another level is UNKNOWN CODE, not every function listed — that port saturated past CAP
-- and everything in it escaped: one `getinfo(2, "f").func` read had turned an unrelated whole answer partial)
test('flowtype: a getinfo(2, "f").func read leaves an unrelated answer whole (CART-2016)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = tree({
        ['m.lua'] = table.concat({
            'local A, B = {}, {}', 'function A.m(self) return 1 end', 'function B.m(self) return 2 end', -- (p:m ambiguous by name)
            'local a = setmetatable({}, { __index = A })',
            'local function use(p) return p:m() end', 'use(a)',
            'local function g() return debug.getinfo(2, "f").func end', 'print(g())' }, '\n') .. '\n',
    })
    store.ingest(ts.extract(root))
    local callrec = require 'cartograph.callrec'
    for _, open in ipairs { false, true } do
        local R = flowtype.solve(store, { open = open })
        for _, c in ipairs(store.data.calls) do
            if callrec.full(c) == 'p:m' then
                local v = R.verdict(c)
                ok(v and v.kind == 'exact' and not v.partial, (open and 'open' or 'closed') .. ': p:m stays whole: ' .. vim.inspect(v))
            end
        end
    end
    vim.fn.delete(root, 'rf')
end)

-- (CART-2019: the VM calls a line hook with (event, line) — the line a NUMBER on lua5.1, LuaJIT and 5.4; the hook had
-- been handed the event only)
test('flowtype: a debug.sethook hook gets the event and a number line (CART-2019)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = tree({ ['m.lua'] = table.concat({
        'local function sinkl(x) return x end',
        'local function sinkm(x) return x end',
        'debug.sethook(function (ev, line) sinkl(line) end, "l")',
        'local d = debug',
        'd.sethook(function (ev, line) sinkm(line) end, "l")',
        'debug.sethook()' }, '\n') .. '\n' })
    store.ingest(ts.extract(root))
    local R = flowtype.solve(store, { open = false, argprobes = true })
    vim.fn.delete(root, 'rf')
    local objs = {}
    for _, c in ipairs(store.data.calls) do
        local nm = (c.to or ''):match('::(sink%a)@')
        if nm then local l, why = R.arg_objs(c, 1); objs[nm] = l and table.concat(vim.fn.sort(l), ' ') or why end
    end
    eq('type:number', objs.sinkl, 'by name: the line is a number: ' .. vim.inspect(objs))
    eq('type:number', objs.sinkm, 'through a library alias (the model): a number: ' .. vim.inspect(objs))
end)

-- (CART-2010: rawget, next and pairs' value are RAW — no prototype, no __index handler, also one linked AFTER the load:
-- rawget(W, "k") had run W's handler, which Lua never does — lua5.1, LuaJIT, 5.4. A plain load still runs both)
test('flowtype: a raw load runs no __index handler and reads no prototype (CART-2010)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = tree({ ['m.lua'] = table.concat({
        'local function sinkr(x) return x end', 'local function sinkl(x) return x end', 'local function sinkp(x) return x end',
        'local function sinkq(x) return x end', 'local function sinkn(x) return x end',
        'local W = setmetatable({}, { __index = function (t, k) sinkr(t) end })',
        'local k0 = ("k"):lower()',
        'local a, b = rawget(W, "k"), rawget(W, k0)',
        'local rg = rawget', 'local c = rg(W, "k")',
        -- (a handler and a prototype linked AFTER the raw loads were walked: the replay paths)
        'local L = {}', 'local d = rawget(L, "k")', 'setmetatable(L, { __index = function (t, k) sinkl(t) end })',
        'local P = { k = {} }', 'local V = {}', 'sinkq(rawget(V, "k"))', 'setmetatable(V, { __index = P })',
        'for _, v in pairs(V) do sinkp(v) end',
        'local N = setmetatable({}, { __index = function (t, k) sinkn(t) end })', 'local e = N.k',
        -- (a base that reaches the load LATE — through a call's result — whose handler / prototype is linked already:
        -- the load-time paths)
        'local function sinkg(x) return x end', 'local function sinkh(x) return x end',
        'local G = setmetatable({}, { __index = function (t, k) sinkg(t) end })', 'local function getG() return G end',
        'local f1 = rawget(getG(), "k")',
        'local Q = { k = {} }', 'local H = setmetatable({}, { __index = Q })', 'local function getH() return H end',
        -- (a LONG chain of returns: the base arrives after the prototype is linked, in every order)
        'local function h1() return getH() end', 'local function h2() return h1() end', 'local function h3() return h2() end',
        'local function h4() return h3() end', 'local function h5() return h4() end', 'local function h6() return h5() end',
        'local function h7() return h6() end', 'local function h8() return h7() end',
        'sinkh(rawget(h8(), "k"))',
        'return a, b, c, d, e, f1' }, '\n') .. '\n' })
    store.ingest(ts.extract(root))
    -- (every worklist ORDER: whether a handler / prototype is linked before or after a load registers is the schedule's)
    for _, order in ipairs { 'desc', 'asc', 'lifo', 'fifo' } do
    local R = flowtype.solve(store, { open = false, argprobes = true, order = order })
    local objs = {}
    for _, c in ipairs(store.data.calls) do
        local nm = (c.to or ''):match('::(sink%a)@')
        if nm then local l, why = R.arg_objs(c, 1); objs[nm] = l and table.concat(vim.fn.sort(l), ' ') or why end
    end
    objs.order = order
    eq('', objs.sinkr, 'rawget by name, a key literal or not, and through an alias: no handler: ' .. vim.inspect(objs))
    eq('', objs.sinkl, 'a handler linked after the raw load: not run: ' .. vim.inspect(objs))
    eq('', objs.sinkq, 'a prototype linked after the raw load: not read: ' .. vim.inspect(objs))
    eq('', objs.sinkp, 'pairs yields the raw entries, not the prototype\'s: ' .. vim.inspect(objs))
    ok(objs.sinkn ~= '' and objs.sinkn ~= nil, 'a plain load still runs the handler: ' .. vim.inspect(objs))
    eq('', objs.sinkg, 'a late base, its handler linked already: not run: ' .. vim.inspect(objs))
    eq('', objs.sinkh, 'a late base, its prototype linked already: not read: ' .. vim.inspect(objs))
    end
    vim.fn.delete(root, 'rf')
end)

-- (CART-2014: metamethods 5.2+ builtins run — pairs' __pairs and unpack / concat / insert / remove's __len (5.2+), math.max /
-- min's __lt (5.3+: and the winning argument is the result). lua5.1 / LuaJIT run none: a profile STATING an older version
-- runs none; an unstated one covers every version)
test('flowtype: __pairs, __len and math.max\'s __lt run by the Lua version the profile states (CART-2014)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = tree({ ['m.lua'] = table.concat({
        'local function sinkp(x) return x end', 'local function sinkl(x) return x end', 'local function sinkm(x) return x end',
        'local B = {}',
        'local mt = { __pairs = function (t) return function (s, k) if not k then return 1, B end end, t, nil end,',
        '  __len = function (t) sinkl(t); return 0 end, __lt = function (a, b) sinkm(a); return true end }',
        'local T = setmetatable({}, mt)',
        'for _, v in pairs(T) do sinkp(v) end',
        'table.concat(T)',
        'local x = math.max(T, setmetatable({}, mt))' }, '\n') .. '\n' })
    store.ingest(ts.extract(root))
    local P = require 'cartograph.spec.profile'
    local old, oldp = P.load, store.data.profile
    local function run(lv)
        P.load = function () return { lua_version = lv } end
        store.data.profile = lv and 'stub' or nil
        local okr, R = pcall(flowtype.solve, store, { open = false, argprobes = true })
        P.load, store.data.profile = old, oldp
        if not okr then error(R, 0) end
        local objs = {}
        for _, c in ipairs(store.data.calls) do
            local nm = (c.to or ''):match('::(sink%a)@')
            if nm then local l, why = R.arg_objs(c, 1); if l then objs[nm] = #l > 0 and 'ran' or '' else objs[nm] = why end end
        end
        return objs
    end
    local o = run(nil)
    eq({ sinkp = 'ran', sinkl = 'ran', sinkm = 'ran' }, o, 'no version stated: every version\'s behaviour')
    o = run('5.1')
    eq({ sinkp = '', sinkl = '', sinkm = '' }, o, '5.1 stated: none run')
    o = run('5.2')
    eq({ sinkp = 'ran', sinkl = 'ran', sinkm = '' }, o, '5.2 stated: __pairs and __len, not math.max\'s __lt')
    vim.fn.delete(root, 'rf')
end)

test('flowtype: debug.traceback hands back a non-string message, and only that (CART-2005)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = tree({
        ['m.lua'] = table.concat({
            'local T = {}',
            'local function sinks(x) return x end',
            'local function sinke(x) return x end',
            'local function sinkc(x) return x end',
            'local function sinkt(x) return x end',
            'sinkt(debug.traceback(coroutine.create(function () end), "m"))', -- (the thread is never handed back)
            'sinks(debug.traceback("m", 2))',
            'sinks(debug.traceback("m", math.floor(2)))', -- (a profile's declared `integer`)
            'sinke(debug.traceback(T, 2))',
            'sinkc(debug.traceback(coroutine.running(), T))',
            'return T' }, '\n') .. '\n',
    })
    store.ingest(ts.extract(root))
    local R = flowtype.solve(store, { open = false, argprobes = true })
    vim.fn.delete(root, 'rf')
    local objs = {}
    for _, c in ipairs(store.data.calls) do
        local nm = (c.to or ''):match('::(sink%a)@')
        if nm then
            local l, why = R.arg_objs(c, 1)
            objs[nm] = l and table.concat(vim.fn.sort(vim.tbl_map(function (x) return (x:gsub(':.*', '')) end, l)), ' ') or why
        end
    end
    -- (a string message and a level: the traceback's string only — the level is a number, never handed back)
    eq('type', objs.sinks, 'a string message, a level: ' .. vim.inspect(objs))
    eq('type', objs.sinkt, 'a thread and a string message: the string only: ' .. vim.inspect(objs))
    ok(tostring(objs.sinke):find('tbl', 1, true), 'a table message comes back: ' .. vim.inspect(objs))
    ok(tostring(objs.sinkc):find('tbl', 1, true), 'the message after a thread comes back: ' .. vim.inspect(objs))
end)

test('flowtype: a function stored by a computed key may be the named member — no whole exact of the named one (CART-1726)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local v = kcase { body = 'local o = { run = A.run, stop = A.stop }\nlocal k = ("run"):lower()\no[k] = B.run' }
    ok(not whole(v.run, 'run'), 'o[k] = B.run may be o.run: ' .. vim.inspect(v.run))
    ok(not whole(v.stop, 'stop'), '… or o.stop: ' .. vim.inspect(v.stop))
end)

test('flowtype: a keyed copy T[k] = S[k] gives T the source\'s members — what S lacks stays exact (CART-1726)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local v = kcase { body = 'local o = { run = A.run, stop = A.stop }\nlocal S = { run = B.run }\nfor _, op in ipairs({ "run" }) do o[op] = S[op] end' }
    ok(not whole(v.run, 'run'), 'o.run may be B.run: ' .. vim.inspect(v.run))
    ok(whole(v.stop, 'stop') and tostring(v.stop.targets[1]):match('A%.stop'), 'S has no stop: o.stop is A.stop, whole: ' .. vim.inspect(v.stop))
    -- (a member the source gains AFTER the copy is walked; a target / a source that reaches the copy through a parameter,
    -- and one stored where the call reads it only AFTER the call is walked — in every worklist ORDER: the solve's hook for
    -- a target gaining objects and the one for a source gaining them cover for each other unless one side fills only
    -- once the other's objects were processed, in asc / fifo here)
    for what, body in pairs {
        ['a later member of S'] = 'local o = { run = A.run, stop = A.stop }\nlocal S = {}\nfor _, op in ipairs({ "run" }) do o[op] = S[op] end\nS.run = B.run',
        -- (a store makes S's metatable PORT, to look for __newindex — no metatable is there)
        ['a member stored before'] = 'local o = { run = A.run, stop = A.stop }\nlocal S = {}\nS.run = B.run\nfor _, op in ipairs({ "run" }) do o[op] = S[op] end',
        ['a target by parameter'] = 'local S = { run = B.run }\nlocal function g(t) for _, op in ipairs({ "run" }) do t[op] = S[op] end end\nlocal o = { run = A.run, stop = A.stop }\ng(o)',
        ['a source by parameter'] = 'local o = { run = A.run, stop = A.stop }\nlocal function h(s) for _, op in ipairs({ "run" }) do o[op] = s[op] end end\nh({ run = B.run })',
        ['a target stored late'] = 'local S = { run = B.run }\nlocal function g(t) for _, op in ipairs({ "run" }) do t[op] = S[op] end end\nlocal box = {}\nlocal function later() g(box.v) end\nlater()\nbox.v = { run = A.run, stop = A.stop }\nlocal o = box.v',
        ['a source stored late'] = 'local o = { run = A.run, stop = A.stop }\nlocal function h(s) for _, op in ipairs({ "run" }) do o[op] = s[op] end end\nlocal box = {}\nlocal function later() h(box.v) end\nlater()\nbox.v = { run = B.run }',
    } do
        for _, order in ipairs { 'desc', 'asc', 'lifo', 'fifo' } do
            v = kcase { body = body, order = order }
            ok(not whole(v.run, 'run'), what .. ' ' .. order .. ': o.run may be B.run: ' .. vim.inspect(v.run))
            ok(whole(v.stop, 'stop'), what .. ' ' .. order .. ': o.stop is A.stop, whole: ' .. vim.inspect(v.stop))
        end
    end
end)

-- (CART-1734: a set answer is the FLOW's, whatever the name join listed — `helper` is no candidate for `o:run`, and the
-- kind was decided against the candidates: `same`, no answer)
test('flowtype: a flow set with a function the join never listed is an answer (narrowed), not dropped', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local v = kcase { body = 'local function helper(self) return 0 end\nlocal o = (#arg > 0) and { run = A.run, stop = A.stop } or { run = helper, stop = A.stop }' }
    eq('narrowed', v.run and v.run.kind, vim.inspect(v.run))
    local names = {}
    for _, t in ipairs(v.run and v.run.targets or {}) do names[#names + 1] = tostring(t):match('::(.-)@') end
    table.sort(names)
    eq('A.run,helper', table.concat(names, ','), 'the flow set')
end)

test('flowtype: a keyed copy from a source with a METATABLE is a dynamic-key store — its __index answers any key (CART-1726)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    for what, src in pairs {
        ['a prototype table'] = 'local S = setmetatable({}, { __index = { run = B.run } })',
        ['an __index function'] = 'local S = setmetatable({}, { __index = function () return B.run end })',
    } do
        local v = kcase { body = src .. '\nlocal o = { run = A.run, stop = A.stop }\nfor _, op in ipairs({ "run" }) do o[op] = S[op] end' }
        ok(not whole(v.run, 'run'), what .. ': o.run may be B.run: ' .. vim.inspect(v.run))
    end
    -- (the metatable arrives AFTER the copy is walked; the source reaches the copy only after its metatable was solved)
    for _, order in ipairs { 'desc', 'asc', 'lifo', 'fifo' } do
        local v = kcase { order = order, body = 'local S = {}\nlocal o = { run = A.run, stop = A.stop }\nfor _, op in ipairs({ "run" }) do o[op] = S[op] end\nsetmetatable(S, { __index = { run = B.run } })' }
        ok(not whole(v.run, 'run'), 'a later metatable ' .. order .. ': o.run may be B.run: ' .. vim.inspect(v.run))
        v = kcase { order = order, body = 'local o = { run = A.run, stop = A.stop }\nlocal function h(s) for _, op in ipairs({ "run" }) do o[op] = s[op] end end\nlocal box = {}\nlocal function later() h(box.v) end\nlater()\nbox.v = setmetatable({}, { __index = { run = B.run } })' }
        ok(not whole(v.run, 'run'), 'a metatable source stored late ' .. order .. ': o.run may be B.run: ' .. vim.inspect(v.run))
    end
end)

test('flowtype: a keyed copy through a port the solve lost — into any escaped object, or from anything (CART-1726)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    -- (the TARGET saturates: o escapes, and the copy may write S's members into it unseen)
    local v = kcase { body = 'local o = { run = A.run, stop = A.stop }\nlocal S = { run = B.run }\nlocal function g(t) for _, op in ipairs({ "run" }) do t[op] = S[op] end end\ng(o)', sink = 'g({})' }
    ok(not whole(v.run, 'run'), 'a lost target: o.run may be B.run: ' .. vim.inspect(v.run))
    -- (… from a source whose __index answers any key: every escaped object's computed-key port)
    v = kcase { body = 'local o = { run = A.run, stop = A.stop }\nlocal S = setmetatable({}, { __index = { run = B.run } })\nlocal function g(t) for _, op in ipairs({ "run" }) do t[op] = S[op] end end\ng(o)', sink = 'g({})' }
    ok(not whole(v.run, 'run'), 'a lost target, a metatable source: o.run may be B.run: ' .. vim.inspect(v.run))
    -- (the SOURCE saturates: what it held under any key may land in o)
    v = kcase { body = 'local o = { run = A.run, stop = A.stop }\nlocal function h(s) for _, op in ipairs({ "run" }) do o[op] = s[op] end end\nh({ run = B.run })', sink = 'h({})' }
    ok(not whole(v.run, 'run'), 'a lost source: o.run may be B.run: ' .. vim.inspect(v.run))
end)

-- (CART-1732: an object that escapes DURING the taint — here the value a store through a saturated base wrote — has
-- its DYNAMIC loads tainted once any field of escaped objects may have been written unseen: `pairs(H)` may yield `use`)
test('flowtype: an object escaping during the taint — a store\'s value — has its dynamic loads partial once a field is hit (CART-1732)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = tree({
        ['a.lua'] = 'local A = {}\nfunction A.m(self) return 1 end\nreturn A\n',
        ['b.lua'] = 'local B = {}\nfunction B.m(self) return 2 end\nreturn B\n',
        ['main.lua'] = table.concat({
            'local A, B = require "a", require "b"',
            'local a, b = setmetatable({}, { __index = A }), setmetatable({}, { __index = B })',
            'local function use(p) return p:m() end',
            'use(a)',
            'local function sink(t) t.f = use end',
            'sink({}); sink({}); sink({})',
            'local H = {}',
            'local function sink2(t) t.x = H end',
            'sink2({}); sink2({}); sink2({})',
            'for _, fn in pairs(H) do fn(b) end',
        }, '\n'),
    })
    store.ingest(ts.extract(root))
    local cap = flowtype.CAP
    flowtype.CAP = 2
    local R = flowtype.solve(store, { open = false, ctx = false })
    flowtype.CAP = cap
    vim.fn.delete(root, 'rf')
    local callrec = require 'cartograph.callrec'
    local c
    for _, x in ipairs(store.data.calls) do if callrec.file(x) == 'main.lua' and tostring(callrec.full(x)) == 'p:m' then c = x end end
    local v = R.verdict(c)
    ok(not (v and v.kind == 'exact' and not v.partial), 'H may hold use: no whole exact A.m — ' .. vim.inspect(v))
end)

test('flowtype: a loop\'s per-site instance of its iterator is walked AT ITS OWN POSITIONS — the original call\'s answer is the union (CART-1688)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    -- (the loop hands `node` to an instance of `it`; a direct call hands `other` to the original. The call n:kid inside
    -- `it` reaches BOTH — an answer naming other.kid alone was an unsound exact)
    local root = tree({ ['m.lua'] = table.concat({
        'local A, B = {}, {}',
        'function A.kid(self, i) return nil end',
        'function B.kid(self, i) return nil end',
        'local node = { kid = function (self, i) if i < 2 then return i end end }',
        'local other = { kid = function (self, i) return nil end }',
        'local function it(n, i)',
        '    local c = n:kid(i + 1)',
        '    if c then return i + 1, c end',
        'end',
        'it(other, 0)',
        'for _, c in it, node, -1 do print(c) end',
        'return A' }, '\n') .. '\n' })
    store.ingest(ts.extract(root))
    local callrec = require 'cartograph.callrec'
    local call
    for _, c in ipairs(store.data.calls) do if callrec.full(c) == 'n:kid' then call = c end end
    ok(call, 'the ambiguous call is recorded')
    for _, open in ipairs { false, true } do
        local v = flowtype.of(store, { open = open }).verdict(call)
        ok(not (v and v.kind == 'exact'), (open and 'open' or 'closed') .. ': no exact through the loop\'s instance: ' .. vim.inspect(v))
    end
    vim.fn.delete(root, 'rf')
end)

test('flowtype: a loop site minted INSIDE an instance takes no instance of its own — a chain of iterators instantiates once per original site (CART-1687)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    -- (three small closed iterators, each looping over the next; global, so each is closed. Without the bound every
    -- instance's own loop instantiated the next again — 6 instances here, a cycle of them never stopped on WoW)
    local root = tree({ ['m.lua'] = table.concat({
        'function it3(s, i) return nil end',
        'function it2(s, i) for _ in it3, s, i do end return nil end',
        'function it1(s, i) for _ in it2, s, i do end return nil end',
        'for _ in it1, {}, 0 do end',
        'return it1' }, '\n') .. '\n' })
    store.ingest(ts.extract(root))
    local R = flowtype.of(store, { open = false, ctx = false })
    eq(3, R.stats.instances, 'one instance per loop site of the original code')
    vim.fn.delete(root, 'rf')
end)

-- ★ LUA'S HIDDEN VALUE ROUTES (CART-1699): classes A and B with a method m; a function's parameter p receives `a` through
-- an ordinary call and `b` through a construct the walk did not model. At run time B.m runs; the answer for p:m() must
-- not be a WHOLE exact A.m. The routes themselves — CART-1699's, the errors of tree code a builtin runs (CART-1708),
-- varargs, code outside the tree, environments, raw access, hooks, wrap, finalizers (CART-1707), the Lean model's R1-R20
-- — are FIXTURES, run on every Lua version and analysed in every order: tests/fixtures/routes/, tests/routes_spec.lua
-- (CART-1711). The specs below use the same prologue
local CLASSES = table.concat({
    'local A, B = {}, {}',
    'function A.m(self) return "A" end',
    'function B.m(self) return "B" end',
    'local a, b = setmetatable({}, { __index = A }), setmetatable({}, { __index = B })' }, '\n') .. '\n'

-- (the same fixtures, read the other way: `t[k]` never returns a HIDDEN field — the metatable rides on t as `\1mt`. The
-- dynamic load registered BEFORE setmetatable's store got the metatable as a value, one registered after did not; mt
-- has an m of its own, so a load that returned it made p:m() a set, CART-1707)
for _, late in ipairs { false, true } do
    test(('flowtype: `t[k]` never reads the metatable — setmetatable %s the load (CART-1707)'):format(late and 'after' or 'before'), function ()
        if not parser_available('lua') then skip 'no lua parser' end
        local sm = 'setmetatable(t, mt)\n'
        local root = tree({ ['m.lua'] = CLASSES .. table.concat({
            'local function use(p) return p:m() end',
            'use(a)',
            'local mt = { __index = {}, m = function (self) return "MT" end }',
            'local t = {}',
            late and '' or sm,
            'local function rd(x, k) return x[k] end',
            'print(use(rd(t, ("q"):upper())))',
            late and sm or '' }, '\n') .. '\n' })
        store.ingest(ts.extract(root))
        local callrec = require 'cartograph.callrec'
        local call
        for _, c in ipairs(store.data.calls) do if callrec.full(c) == 'p:m' then call = c end end
        for _, order in ipairs { 'desc', 'asc', 'lifo', 'fifo' } do
            local v = flowtype.solve(store, { open = false, order = order }).verdict(call)
            ok(v and v.kind == 'exact' and not v.partial and tostring(v.targets[1]):match('A%.m'), order .. ': ' .. vim.inspect(v))
        end
        vim.fn.delete(root, 'rf')
    end)
end

-- (a metamethod is looked up in the object's OWN metatable: an __index prototype's metatable is never consulted — `o + b`
-- with __add only on o's prototype raises, so add never runs with b. A load of the hidden `\1mt` that walked the
-- prototype chain answered it did, CART-1707)
-- (both orders: `o + b` loads o's metatable at the walk, before the prototype link — a replayed load; `plus(o, b)` loads
-- it when o reaches the parameter, after the link — the chain walk)
for _, viaparam in ipairs { false, true } do
test(('flowtype: a metamethod is the object\'s own — a prototype\'s metatable is not consulted%s (CART-1707)'):format(viaparam and ', through a parameter' or ''), function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = tree({ ['m.lua'] = CLASSES .. table.concat({
        'local function add(x, p) return p:m() end',
        'add(nil, a)',
        'local base = setmetatable({}, { __add = add })',
        'local o = setmetatable({}, { __index = base })',
        viaparam and 'local function plus(x, y) return x + y end\nprint(pcall(plus, o, b))' or 'print(pcall(function () return o + b end))' }, '\n') .. '\n' })
    store.ingest(ts.extract(root))
    local callrec = require 'cartograph.callrec'
    local call
    for _, c in ipairs(store.data.calls) do if callrec.full(c) == 'p:m' then call = c end end
    for _, order in ipairs { 'desc', 'asc', 'lifo', 'fifo' } do
        local v = flowtype.solve(store, { open = false, order = order }).verdict(call)
        ok(v and v.kind == 'exact' and not v.partial and tostring(v.targets[1]):match('A%.m'), order .. ': ' .. vim.inspect(v))
    end
    vim.fn.delete(root, 'rf')
end)
end

-- (a HANDLER PORT the cap left incomplete is parked until some metatable can hold the handler — and the metatables were
-- never recorded, so it was never released: `o1 + 1` runs __add, which returns a, where the metatable parameter
-- saturated; the answer was a WHOLE exact B.m. Found by CART-1707's finalizer deferral, which reads the same list)
test('flowtype: a handler port the cap cut is RELEASED once a metatable can hold the handler — no whole exact (CART-1707)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = tree({ ['m.lua'] = CLASSES .. table.concat({
        'local function use(p) return p:m() end',
        'use(b)',
        'local function mk(mt) return setmetatable({}, mt) end',
        'local o1 = mk({ __add = function (x, y) return a end })',
        'local o2 = mk({})',
        'local o3 = mk({})',
        'print(use(o1 + 1))' }, '\n') .. '\n' })
    store.ingest(ts.extract(root))
    local callrec = require 'cartograph.callrec'
    local call
    for _, c in ipairs(store.data.calls) do if callrec.full(c) == 'p:m' then call = c end end
    local cap = flowtype.CAP
    flowtype.CAP = 2 -- (the metatable parameter saturates)
    for _, order in ipairs { 'desc', 'asc', 'lifo', 'fifo' } do
        local v = flowtype.solve(store, { open = false, order = order }).verdict(call)
        ok(not (v and v.kind == 'exact' and not v.partial), order .. ': ' .. vim.inspect(v))
    end
    flowtype.CAP = cap
    vim.fn.delete(root, 'rf')
end)

-- (the contract's third edge: _G never ESCAPES. `put` receives three tables at CAP 2, _G among them; its parameter
-- saturates, so the store `t.q = b` is not followed into _G — and _G's fields are not tainted for it. WoW passes _G as
-- an argument: an escaped _G took every addon's namespace with it, w3 308 whole answers partial. A fix that keeps the
-- precision flips this spec)
for _, held in ipairs { false, true } do
test(('flowtype: a write to _G through a value the cap cut is not followed — _G never escapes%s (CART-1707)'):format(held and ', held in a field' or ''), function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = tree({ ['m.lua'] = CLASSES .. table.concat({
        'local function use(p) return p:m() end',
        'use(a)',
        held and 'local function put(t) t.g.q = b end' or 'local function put(t) t.q = b end',
        held and 'put({ g = {} })' or 'put({})',
        held and 'put({ g = {} })' or 'put({})',
        held and 'put({ g = _G })' or 'put(_G)',
        'print(use(q))' }, '\n') .. '\n' })
    store.ingest(ts.extract(root))
    local callrec = require 'cartograph.callrec'
    local call
    for _, c in ipairs(store.data.calls) do if callrec.full(c) == 'p:m' then call = c end end
    local cap = flowtype.CAP
    flowtype.CAP = 2
    local v = flowtype.solve(store, { open = false }).verdict(call)
    flowtype.CAP = cap
    eq('exact', v and v.kind, 'the miss: ' .. vim.inspect(v))
    ok(not v.partial, 'whole: ' .. vim.inspect(v))
    vim.fn.delete(root, 'rf')
end)
end

-- (`setfenv(1, env)` at a file's top level is that CHUNK's environment — its functions' global reads, nobody else's.
-- Without the chunk, env became a prototype of _G for every global read in the tree: WoW's `setfenv(1, Prat)`)
test('flowtype: setfenv(1, env) at the top level is the file chunk\'s environment — another file\'s global read does not see env (CART-1707)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = tree({
        ['lib.lua'] = 'B2 = setmetatable({}, { __index = { m = function (self) return "B" end } })\nsetfenv(1, { q = B2 })\nprint(q)\n',
        ['m.lua'] = CLASSES .. 'local function use(p) return p:m() end\nuse(a)\nprint(use(q))\n' })
    store.ingest(ts.extract(root))
    local callrec = require 'cartograph.callrec'
    local call
    for _, c in ipairs(store.data.calls) do if callrec.full(c) == 'p:m' then call = c end end
    local v = flowtype.solve(store, { open = false }).verdict(call)
    ok(v and v.kind == 'exact' and not v.partial and tostring(v.targets[1]):match('A%.m'), vim.inspect(v))
    vim.fn.delete(root, 'rf')
end)

-- (CART-2314, flowpath FLOW-0052: a TAIL-called setfenv(1, env) — `return setfenv(1, env)` — acts on the CALLER on LuaJIT
-- and nvim, because the tail call replaced the function's frame; PUC 5.1 still sets the function itself. The dump states
-- `ver 51` for both, so the solve takes the reading that covers both: any function's environment, env a prototype of
-- _G. It had applied the call to the function itself, and certified the caller's `q` as nothing: A.m alone, while
-- LuaJIT runs B.m. A call that is NOT a tail call — a statement, or parenthesised — stays level 1, the function itself)
for _, case in ipairs({
    { 'return setfenv(1, { q = b })', true, 'a tail call: the caller\'s q is b' },
    { 'setfenv(1, { q = b }); return 1', false, 'a statement: s\'s own environment' },
    { 'return (setfenv(1, { q = b }))', false, 'parenthesised: one value, not a tail call' },
    { 'return setfenv(1, { q = b }), 1', false, 'one of two returned values: not a tail call' },
    { 'local x = setfenv(1, { q = b }); return x', false, 'a declaration\'s value: not a tail call' },
}) do
test(('flowtype: %s (CART-2314)'):format(case[3]), function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = tree({ ['m.lua'] = CLASSES .. table.concat({
        'local function use(p) return p:m() end',
        'use(a)',
        'local function s() ' .. case[1] .. ' end',
        'local function caller() s(); return use(q) end',
        'caller()' }, '\n') .. '\n' })
    store.ingest(ts.extract(root))
    local callrec = require 'cartograph.callrec'
    local call
    for _, c in ipairs(store.data.calls) do if callrec.full(c) == 'p:m' then call = c end end
    local v = flowtype.solve(store, { open = false }).verdict(call)
    local hasB = false
    for _, t in ipairs(v and v.targets or {}) do if tostring(t):match('B%.m') then hasB = true end end
    eq(case[2], hasB, vim.inspect(v))
    if not case[2] then ok(v and v.kind == 'exact' and not v.partial, 'A.m alone, whole: ' .. vim.inspect(v)) end
    vim.fn.delete(root, 'rf')
end)
end

-- (and a fourth: a call on a MEMBER of unknown code's value runs nothing — `Obj` came back from a loaded chunk, so
-- `Obj:Register(t)` does not reach Reg:Register, which writes t.m. At run time B.m runs. A member of EXT made EXT
-- was measured — 427 typed / string answers went unknown — and the name join, which named Register, is no input
-- (CART-1715). A fix that keeps the precision flips this spec)
test('flowtype: a call on a member of unknown code\'s value runs nothing — the contract\'s edge (CART-1715)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = tree({ ['m.lua'] = CLASSES .. table.concat({
        'local function use(p) return p:m() end',
        'use(a)',
        'local Reg = {}',
        'function Reg:Register(x) x.m = B.m end',
        'local Obj = loadstring(("return ..."):lower())(Reg)',
        'local t = { m = A.m }',
        'Obj:Register(t)',
        'use(t)' }, '\n') .. '\n' })
    store.ingest(ts.extract(root))
    local callrec = require 'cartograph.callrec'
    local call
    for _, c in ipairs(store.data.calls) do if callrec.full(c) == 'p:m' then call = c end end
    local v = flowtype.solve(store, { open = false }).verdict(call)
    eq('exact', v and v.kind, 'the miss: ' .. vim.inspect(v))
    vim.fn.delete(root, 'rf')
end)

-- (CART-1783: what escapes LATE in open mode is written by the outside too, under C1. `M.hook` is a data field the
-- outside may replace (O2), so `M.hook:m(cfg)` may run the outside's function, which keeps `cfg` and writes its DATA
-- field `h`: a call through it is partial. It had stayed whole — the `[]` rule fired only before the taint phase)
test('flowtype: open mode — a table handed to a call the outside may supply has its data fields written (CART-1783)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = tree({ ['lua/m/init.lua'] = table.concat({
        'local A, B = {}, {}',
        'function A.m(self) return "A" end',
        'function B.m(self) return "B" end',
        'local cfg = { h = setmetatable({}, { __index = A }) }',
        'local M = { hook = setmetatable({}, { __index = B }) }',
        'function M.run() M.hook:m(cfg); return cfg.h:m() end',
        'return M' }, '\n') .. '\n' })
    store.ingest(ts.extract(root))
    local callrec = require 'cartograph.callrec'
    local R = flowtype.solve(store, { open = true, explain = true })
    local n = 0
    for _, c in ipairs(store.data.calls) do
        if callrec.full(c) == 'cfg.h:m' then
            n = n + 1
            local v = R.verdict(c)
            ok(v and v.kind == 'exact' and v.partial, 'cfg escaped to the outside\'s m: cfg.h is outside-written: ' .. vim.inspect(v))
            local why = table.concat(R.taint_path(v.ptport), ' | ')
            ok(why:find('DATA field of what escaped', 1, true), 'by the late outside write: ' .. why)
        end
    end
    eq(1, n, 'the call is found')
    vim.fn.delete(root, 'rf')
end)

-- (CART-1783: once `[]` is hit the outside may key an escaped table by ANY escaped object — `t[obj] = v` — so a key
-- `pairs` yields of it is partial: for a table escaping LATE (a lost call's argument) and for one escaped BEFORE the
-- hit (past CAP). The solve held this already — the tainted `[]` cell reaches the loop's key; the DUMP's key set did
-- not (flowdump_spec). Pinned here)
test('flowtype: closed — with `[]` hit, an escaped table\'s keys are partial, late or early (CART-1783)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local CLS = { 'local A, B = {}, {}', 'function A.m(self) return "A" end', 'function B.m(self) return "B" end',
        'local w = setmetatable({}, { __index = B }); w:m()' }
    local function keycall(src, cap)
        local root = tree({ ['m.lua'] = table.concat(CLS, '\n') .. '\n' .. table.concat(src, '\n') .. '\n' })
        store.ingest(ts.extract(root))
        local c0 = flowtype.CAP
        if cap then flowtype.CAP = cap end
        local ok_, R = pcall(flowtype.solve, store, { open = false })
        flowtype.CAP = c0
        vim.fn.delete(root, 'rf')
        assert(ok_, R)
        local callrec = require 'cartograph.callrec'
        for _, c in ipairs(store.data.calls) do if callrec.full(c) == 'k:m' then return R.verdict(c) end end
    end
    -- late: u escapes in the taint phase, handed to t.cb, which unknown code may have replaced
    local v1 = keycall({
        'local t = { cb = function () end }', 'local f = load(("return ..."):lower())', 'f(t)',
        'local u = { [setmetatable({}, { __index = A })] = 1 }', 't.cb(u)',
        'for k in pairs(u) do k:m() end' })
    ok(v1 and v1.kind == 'exact' and v1.partial, 'late: k is partial ' .. vim.inspect(v1))
    -- early: v1 escapes past CAP before the hit
    local v2 = keycall({
        'local function lose(q) return q end',
        'local v = { [setmetatable({}, { __index = A })] = 1 }', 'lose(v)', 'lose({})', 'lose({})',
        'for k in pairs(v) do k:m() end' }, 2)
    ok(v2 and v2.kind == 'exact' and v2.partial, 'early: k is partial ' .. vim.inspect(v2))
end)

-- ★ O2 / C1 (CART-1685, the user's decision): in OPEN mode outside code may write the DATA fields of what it reaches
-- from the exports — `M.config`, `M.cache.last`, an object stored on the module — so what is read through one is
-- PARTIAL (`exact~`: the targets stay, the claim is no longer whole); it does not replace FUNCTION members (C1) — an
-- exported function, a method the prototype supplies — so an object an exported function MAKES keeps a whole answer.
-- Open answers through a reachable receiver say they rest on C1; closed mode is untouched
test('flowtype: open mode — outside code writes DATA fields (O2), not function members (C1); answers carry C1 (CART-1685)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = tree({ ['lua/m/init.lua'] = table.concat({
        'local A, B = {}, {}',
        'function A.m(self) return "A" end',
        'function B.m(self) return "B" end',
        'local M = { config = { item = setmetatable({}, { __index = A }) }, cache = {} }',
        'M.cache.last = setmetatable({}, { __index = A })',
        'function M.make() return setmetatable({}, { __index = A }) end',
        'M.obj = setmetatable({}, { __index = A })',
        'function M.run2() return M.obj:m() end',
        'function M.run() return M.config.item:m() end',
        'function M.peek() return M.cache.last:m() end',
        'local function id(x) return x end',
        'function M.fresh() local o = id(M.make()); return o:m() end',
        'return M' }, '\n') .. '\n' })
    store.ingest(ts.extract(root))
    local callrec = require 'cartograph.callrec'
    local function at(full) for _, c in ipairs(store.data.calls) do if callrec.full(c) == full then return c end end end
    local closed, open = flowtype.solve(store, { open = false }), flowtype.solve(store, { open = true })
    for _, full in ipairs { 'M.config.item:m', 'M.cache.last:m', 'M.obj:m', 'o:m' } do
        local v = closed.verdict(at(full))
        ok(v and v.kind == 'exact' and not v.partial and not v.contracts, 'closed: ' .. full .. ' ' .. vim.inspect(v))
    end
    for _, full in ipairs { 'M.config.item:m', 'M.cache.last:m', 'M.obj:m' } do
        local v = open.verdict(at(full))
        ok(v and v.kind == 'exact' and v.partial, 'O2: read through a data field outside code may write — partial: ' .. full .. ' ' .. vim.inspect(v))
    end
    local v = open.verdict(at('o:m'))
    ok(v and v.kind == 'exact' and not v.partial, 'C1: an object an exported function makes keeps a whole answer: ' .. vim.inspect(v))
    eq('C1', (v.contracts or {})[1], 'and names the contract it rests on')
    vim.fn.delete(root, 'rf')
end)

-- ★ THE CONTRACT'S EDGE, PINNED (CART-1707): a global read is a STRICT load of _G's field — it sees `_G.q = v`,
-- `rawset(_G, 'q', v)`, getfenv's table and setfenv's environments, not a DYNAMIC-key `_G[k] = v`. Reading `[]` made
-- every global read on the repo partial (typed RIGHT 121 -> 0 on the runtime oracle): mix's evaluator holds _G among
-- its values and writes `o[k] = v`. This miss is the price; a fix that keeps the precision flips this spec
test('flowtype: a dynamic-key write `_G[k] = v` is not seen by a global read — the contract\'s edge (CART-1707)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = tree({ ['m.lua'] = CLASSES .. 'local function use(p) return p:m() end\nuse(a)\nlocal k = ("q"):lower()\n_G[k] = b\nprint(use(q))\n' })
    store.ingest(ts.extract(root))
    local callrec = require 'cartograph.callrec'
    local call
    for _, c in ipairs(store.data.calls) do if callrec.full(c) == 'p:m' then call = c end end
    local v = flowtype.solve(store, { open = false }).verdict(call)
    eq('exact', v and v.kind, 'the miss: ' .. vim.inspect(v))
    vim.fn.delete(root, 'rf')
end)

-- (and its mirror: a read by COMPUTED name `_G[k]` sees what a dynamic-key write stored, and EXT — a global the host
-- defines — not the named globals: pulling every named global's set into each `_G[k]` took WoW w2 from 41 to 632 s.
-- So `_G[name](b)` does not bind the named global function; a fix that keeps the cost flips this spec)
for _, viaparam in ipairs { false, true } do
    test(('flowtype: a read by computed name `_G[k]` does not see the NAMED globals — the contract\'s edge%s (CART-1707)'):format(viaparam and ', through a parameter' or ''), function ()
        if not parser_available('lua') then skip 'no lua parser' end
        local root = tree({ ['m.lua'] = CLASSES .. table.concat({
            'function gf(p) return p:m() end',
            'gf(a)',
            'local k = ("g"):rep(1) .. "f"',
            viaparam and 'local function get(t, j) return t[j] end\nget(_G, k)(b)' or '_G[k](b)' }, '\n') .. '\n' })
        store.ingest(ts.extract(root))
        local callrec = require 'cartograph.callrec'
        local call
        for _, c in ipairs(store.data.calls) do if callrec.full(c) == 'p:m' then call = c end end
        for _, order in ipairs { 'desc', 'asc', 'lifo', 'fifo' } do
            local v = flowtype.solve(store, { open = false, order = order }).verdict(call)
            eq('exact', v and v.kind, order .. ': the miss: ' .. vim.inspect(v))
        end
        vim.fn.delete(root, 'rf')
    end)
end

test('flowtype: an error is caught only by a pcall protecting what raises it — another function\'s error() reaches no other pcall (CART-1705)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    -- (the global error set saturated on the repo and made every `local ok, v = pcall(f)` ⊤: v holds what f — and what
    -- f calls — raises, never what an unrelated function raises)
    local root = tree({ ['m.lua'] = CLASSES .. table.concat({
        'local function boom() error(b) end',                     -- raises b, protected elsewhere
        'local function make() return a end',
        'local ok, v = pcall(make)',
        'local function use(p) return p:m() end',
        'print(use(v), pcall(boom))' }, '\n') .. '\n' })
    store.ingest(ts.extract(root))
    local callrec = require 'cartograph.callrec'
    local call
    for _, c in ipairs(store.data.calls) do if callrec.full(c) == 'p:m' then call = c end end
    local v = flowtype.of(store, { open = false }).verdict(call)
    eq('exact', v and v.kind, 'v holds make\'s a (and a runtime error\'s string), never boom\'s b: ' .. vim.inspect(v))
    vim.fn.delete(root, 'rf')
end)

test('flowtype: a string is the receiver only of a string-library member — ("x"):finish() would raise (CART-1690)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = tree({ ['m.lua'] = CLASSES .. 'local function use(p) return p:m() end\nuse(a)\nuse("s")\n' })
    store.ingest(ts.extract(root))
    local callrec = require 'cartograph.callrec'
    local call
    for _, c in ipairs(store.data.calls) do if callrec.full(c) == 'p:m' then call = c end end
    local v = flowtype.of(store, { open = false }).verdict(call)
    eq('exact', v and v.kind, 'the string has no m: a, alone, is the receiver: ' .. vim.inspect(v))
    vim.fn.delete(root, 'rf')
end)

test('flowtype: a FUEL budget stops the solve and taints what it left queued — no whole answer from the unfinished work; a budget larger than needed changes nothing (CART-1706)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    -- (the methods sit on the objects, so a lookup needs no prototype link; `a` reaches p as the calls are walked,
    -- `b` only through x, which is empty when use(x) is walked and gains b later — the worklist carries it to p. At
    -- run time setx runs first: b.m runs. A cut that left x queued must not answer a whole exact a.m)
    local root = tree({ ['m.lua'] = table.concat({
        'local a, b = {}, {}',
        'function a.m(self) return 1 end',
        'function b.m(self) return 2 end',
        'local x',
        'local function main() use(a); return use(x) end',
        'local function setx() x = b end',
        'function use(p) return p:m() end',
        'setx()',
        'print(main())' }, '\n') .. '\n' })
    store.ingest(ts.extract(root))
    local callrec = require 'cartograph.callrec'
    local call
    for _, c in ipairs(store.data.calls) do if callrec.full(c) == 'p:m' then call = c end end
    local cut = flowtype.solve(store, { open = false, fuel = 0 })
    ok((cut.stats.fuel_cut or 0) > 0, 'the budget ran out with ports queued')
    local v = cut.verdict(call)
    ok(not (v and v.kind == 'exact' and not v.partial), 'no whole exact A.m from a cut solve: ' .. vim.inspect(v))
    local full, big = flowtype.solve(store, { open = false }), flowtype.solve(store, { open = false, fuel = 1e12 })
    eq(nil, big.stats.fuel_cut, 'a budget larger than needed never runs out')
    eq(vim.inspect(full.verdict(call)), vim.inspect(big.verdict(call)), 'and answers as the unbudgeted solve')
    vim.fn.delete(root, 'rf')
    -- (a STORE through a port the cut left queued: holder's table reaches put's t only through y, so `t.m = b.m` may
    -- never have reached it — the queued objects ESCAPE, and the store through the tainted t reaches their field m.
    -- Which budget leaves exactly that queued is the schedule's choice: every order, budgets 0..40)
    root = tree({ ['m.lua'] = table.concat({
        'local a, b = {}, {}',
        'function a.m(self) return 1 end',
        'function b.m(self) return 2 end',
        'local holder = { m = a.m }',
        'local y',
        'local function main() put(y); return holder:m() end',
        'local function sety() y = holder end',
        'function put(t) t.m = b.m end',
        'sety()',
        'print(main())' }, '\n') .. '\n' })
    store.ingest(ts.extract(root))
    call = nil
    for _, c in ipairs(store.data.calls) do if callrec.full(c) == 'holder:m' then call = c end end
    for _, order in ipairs { 'desc', 'asc', 'lifo', 'fifo' } do
        for fuel = 0, 40 do
            local w = flowtype.solve(store, { open = false, fuel = fuel, order = order }).verdict(call)
            ok(not (w and w.kind == 'exact' and not w.partial), ('%s fuel %d: no whole exact a.m — %s'):format(order, fuel, vim.inspect(w)))
        end
    end
    vim.fn.delete(root, 'rf')
end)

test('flowtype: an object whose __index SOURCE the cut left unfinished is prototype-incomplete — no whole answer through it (CART-1709)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    -- (one allocation site, prototypes {D, C} uncut; C still on its way to mk's parameter when D is linked: the chain
    -- the verdict walks lacks C, and y:m() runs C.m — fifo, budgets 32..36 had answered a WHOLE exact D.m. The flowpath
    -- research's fixture, ~/work/flowpath/probes/fuel/roots/protocut2)
    local root = tree({ ['m.lua'] = table.concat({
        'local C, D = {}, {}',
        'function C.m(self) return "C" end',
        'function D.m(self) return "D" end',
        'local function id(v) return v end',
        'local function mk(proto) return setmetatable({}, { __index = proto }) end',
        'local x = mk(D)',
        'local y = mk(id(id(id(id(id(id(C)))))))',
        'print(y:m())' }, '\n') .. '\n' })
    store.ingest(ts.extract(root))
    local callrec = require 'cartograph.callrec'
    local call
    for _, c in ipairs(store.data.calls) do if callrec.full(c) == 'y:m' then call = c end end
    for _, order in ipairs { 'desc', 'asc', 'lifo', 'fifo' } do
        for fuel = 0, 60 do
            local v = flowtype.solve(store, { open = false, ctx = false, fuel = fuel, order = order }).verdict(call)
            ok(not (v and v.kind == 'exact' and not v.partial), ('%s fuel %d: no whole exact D.m — %s'):format(order, fuel, vim.inspect(v)))
        end
    end
    vim.fn.delete(root, 'rf')
end)

test('flowtype: an EXPORTED function\'s parameter may hold anything (open) — no claim through it', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = tree({
        ['a.lua'] = 'local A = {}\nfunction A.get(t) t.n = 1 end\nreturn A\n',
        ['b.lua'] = 'local B = {}\nfunction B.get(t) t.m = 2 end\nreturn B\n',
        ['m.lua'] = 'local M = {}\nlocal function g() return 1 end\nfunction M.use(x) return x.get() end\nfunction M.inside() return M.use({ get = g }) end\nreturn M\n',
    })
    store.ingest(ts.extract(root))
    local callrec = require 'cartograph.callrec'
    local call
    for _, c in ipairs(store.data.calls) do if callrec.full(c) == 'x.get' then call = c end end
    ok(call, 'the ambiguous call is recorded')
    local closed = flowtype.of(store, { open = false }).verdict(call)
    eq('exact', closed and closed.kind, 'closed world: the one table that flows in decides it')
    eq(nil, flowtype.of(store).verdict(call), 'open (the default): M.use is exported — an outside caller may pass anything')
    vim.fn.delete(root, 'rf') -- (after: the analysis reads the sources)
end)

test('effects by flow: a joined call flow decides takes ITS target — not every same-named candidate\'s writes', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local effects = require 'cartograph.effects'
    local root = tree({
        ['a.lua'] = 'local A = {}\nlocal hits = 0\nfunction A.get() hits = hits + 1 end\nreturn A\n',
        ['b.lua'] = 'local B = {}\nlocal seen = 0\nfunction B.get() seen = seen + 1 end\nreturn B\n',
        ['main.lua'] = 'local function reader(src)\n  return { get = function (i) return i end }\nend\nlocal function first(src)\n  local r = reader(src)\n  return r.get(1)\nend\nreturn first\n',
    })
    store.ingest(ts.extract(root))
    local first
    for _, n in ipairs(store.data.nodes) do if n.name == 'first' then first = n end end
    store._fx = nil
    local by_name = effects.purity(store, first.id)
    store._fx = nil
    effects.FLOW = true
    local ok_, by_flow = pcall(effects.purity, store, first.id)
    effects.FLOW = nil
    store._fx = nil
    vim.fn.delete(root, 'rf')
    ok(ok_, tostring(by_flow))
    eq('writes~', by_name, 'the name join takes A.get and B.get: their writes')
    eq('pure~', by_flow, 'by flow, r.get is the record\'s closure: no write (a premise: ~)')
end)

-- ★ THE GO WALKER, the language the type checker can SCORE (tools/experiments/flowtype_oracle: on helm, 709 exact,
-- 0 wrong): declared types are ignored — an allocation names its type (`&T{…}` carries T's methods), embedding
-- promotes, the rest flows. Two types both declare `Get` / `Base` / `Run`: every call below is decided by what reaches it
test('flowtype (go): a method reached through a constructor, an embedded type, a map range, a struct field', function ()
    if not parser_available('go') then skip 'no go parser' end
    local root = tree({
        ['go.mod'] = 'module example.com/m\n\ngo 1.22\n',
        ['p/p.go'] = table.concat({
            'package p',
            'type S struct{ n int }',
            'func (s S) Base() int { return s.n }',
            'type T struct {',
            '\tS',
            '\tname string',
            '}',
            'func (t *T) Get(i int) (int, error) { return i, nil }',
            'type U struct{ S }',
            'func (u *U) Get(i int) (int, error) { return -i, nil }',
            'func (u *U) Base() int { return 0 }',
            'type Runner interface{ Run() }',
            'type R1 struct{}',
            'func (R1) Run() {}',
            'type R2 struct{}',
            'func (R2) Run() {}',
            'type Holder struct{ r Runner }',
            'func New(name string) *T { return &T{name: name} }',
            'func use() {',
            '\tt := New("x")',
            '\tv, err := t.Get(1)',
            '\t_, _ = v, err',
            '\tm := map[string]*T{"a": t}',
            '\tfor _, x := range m {',
            '\t\tx.Base()',
            '\t}',
            '\th := Holder{r: R1{}}',
            '\th.r.Run()',
            '}',
        }, '\n'),
    })
    store.ingest(ts.extract(root))
    local R = flowtype.of(store, { open = false })
    vim.fn.delete(root, 'rf')
    local by = {}
    for _, p in ipairs(R.probes) do by[p.member .. '@' .. p.line] = p end
    local function one(key, pat, why)
        local p = by[key]
        eq('exact', p and p.kind, why .. ': ' .. vim.inspect(p))
        ok(p and p.targets[1] and p.targets[1]:match(pat), why .. ': ' .. vim.inspect(p and p.targets))
    end
    one('Get@20', 'T%.Get', 't := New(...): *T\'s Get, not U\'s')
    one('Base@24', 'S%.Base', 'a *T from the map, Base promoted from the embedded S — not U.Base')
    one('Run@27', 'R1%.Run', 'the field holds an R1: R1.Run, not R2.Run (the declared type is only the interface)')
end)

-- ★ THE ALLOCATIONS A GO PROGRAM MAKES WITHOUT A LITERAL (scored on helm: exact-right 709 -> 1063, still 0 wrong): a
-- zero value `var x T`, a typed const (and its iota successors), a conversion `T(x)`, and a method's RECEIVER (a T,
-- always: Go has no struct subtyping). Two types each declare every method named below
test('flowtype (go): zero values, typed consts, conversions and the receiver are allocations of their type', function ()
    if not parser_available('go') then skip 'no go parser' end
    local root = tree({
        ['go.mod'] = 'module example.com/m\n\ngo 1.22\n',
        ['p/p.go'] = table.concat({
            'package p',
            'type labels map[string]string',
            'func (l *labels) init() { *l = labels{} }',
            'type other map[string]int',
            'func (o *other) init() {}',
            'type Status string',
            'func (s Status) String() string { return string(s) }',
            'type Kind string',
            'func (k Kind) String() string { return string(k) }',
            'const (',
            '\tDeployed Status = "deployed"',
            '\tFailed',
            ')',
            'type T struct{}',
            'func (t *T) Get() int { return 1 }',
            'func (t *T) Twice() int { return t.Get() }',
            'type U struct{}',
            'func (u *U) Get() int { return 2 }',
            'func use() {',
            '\tvar lb labels',
            '\tlb.init()',
            '\t_ = Failed.String()',
            '\t_ = Status("x").String()',
            '}',
        }, '\n'),
    })
    store.ingest(ts.extract(root))
    local R = flowtype.of(store, { open = false })
    vim.fn.delete(root, 'rf')
    local by = {}
    for _, p in ipairs(R.probes) do by[p.member .. '@' .. p.line] = p end
    local function one(key, pat, why)
        local p = by[key]
        eq('exact', p and p.kind, why .. ': ' .. vim.inspect(p))
        ok(p and p.targets[1] and p.targets[1]:match(pat), why .. ': ' .. vim.inspect(p and p.targets))
    end
    one('init@20', 'labels%.init', 'var lb labels: a zero labels value')
    one('String@21', 'Status%.String', 'Failed repeats the iota block\'s type: a Status')
    one('String@22', 'Status%.String', 'a conversion Status("x") is a Status')
    one('Get@15', 'T%.Get', 'inside T\'s method the receiver is a T')
end)

-- ★ A TYPE ASSERTION IS A RUNTIME TYPE CHECK, so it FILTERS: through an `any` both T and U arrive, and `x.(*T)` /
-- `case *T:` pass only the T (on helm, tests included: the one wrong exact — v2's Validate for a v3 call — gone)
test('flowtype (go): x.(*T) and a one-type `case *T:` keep only the T that flows through an `any`', function ()
    if not parser_available('go') then skip 'no go parser' end
    local root = tree({
        ['go.mod'] = 'module example.com/m\n\ngo 1.22\n',
        ['p/p.go'] = table.concat({
            'package p',
            'type T struct{}',
            'func (t *T) Get() int { return 1 }',
            'type U struct{}',
            'func (u *U) Get() int { return 2 }',
            'func pass(x any) any { return x }',
            'func use() {',
            '\ta := pass(&T{})',
            '\t_ = pass(&U{})',
            '\tt := a.(*T)',
            '\t_ = t.Get()',
            '\tswitch v := a.(type) {',
            '\tcase *U:',
            '\t\t_ = v.Get()',
            '\t}',
            '}',
        }, '\n'),
    })
    store.ingest(ts.extract(root))
    local R = flowtype.of(store, { open = false })
    vim.fn.delete(root, 'rf')
    local by = {}
    for _, p in ipairs(R.probes) do by[p.member .. '@' .. p.line] = p end
    local t, u = by['Get@10'], by['Get@13']
    eq('exact', t and t.kind, 'the assertion passes only the T: ' .. vim.inspect(t))
    ok(t and t.targets[1]:match('T%.Get'), vim.inspect(t and t.targets))
    eq('exact', u and u.kind, 'the case clause passes only the U: ' .. vim.inspect(u))
    ok(u and u.targets[1]:match('U%.Get'), vim.inspect(u and u.targets))
end)

-- ★ THE JS / TS WALKER (scored by the TypeScript checker, tools/experiments/flowtype_oracle/ts: on
-- typescript-language-server 661 of 759 class-method calls exact-right, 0 wrong; turborepo 213, 0 wrong). Types are
-- ignored: `new C()` takes C's prototype, `this` inside C's method is a C, a static is the class's own, an imported
-- name is the module's export. Two classes declare `get`: every call below is decided by flow
test('flowtype (ts): new, this, statics, imports and object literals decide a member call', function ()
    if not parser_available('typescript') then skip 'no typescript parser' end
    local root = tree({
        ['src/a.ts'] = table.concat({
            'export class A {',
            '  get(): number { return 1; }',
            '  run(): number { return this.get(); }',
            '  static make(): A { return new A(); }',
            '}',
            'export class B {',
            '  get(): number { return 2; }',
            '}',
        }, '\n'),
        ['src/b.ts'] = table.concat({
            "import { A } from './a';",
            'const a = A.make();',
            'a.get();',
            'const o = { get: () => 3 };',
            'o.get();',
        }, '\n'),
    })
    store.ingest(ts.extract(root))
    local R = flowtype.of(store, { open = false })
    vim.fn.delete(root, 'rf')
    local by = {}
    for _, p in ipairs(R.probes) do by[p.file .. ':' .. p.member .. '@' .. p.line] = p end
    local function one(key, pat, why)
        local p = by[key]
        eq('exact', p and p.kind, why .. ': ' .. vim.inspect(p))
        ok(p and p.targets[1] and p.targets[1]:match(pat), why .. ': ' .. vim.inspect(p and p.targets))
    end
    one('src/a.ts:get@2', 'A%.get', 'this inside A.run is an A')
    one('src/b.ts:make@1', 'make', 'A.make: the imported class\'s static')
    one('src/b.ts:get@2', 'A%.get', 'a = A.make() = new A(): A.get, not B.get')
    one('src/b.ts:get@4', 'b%.ts::', 'the object literal\'s own arrow function')
end)

-- ★ `x instanceof C` NARROWS THE FLOW, not only the verdict (arktype, scored: `if (out instanceof ArkErrors)
-- out.transform(e => e.transform(...))` had handed the callback to BaseNode.transform too, so `e` held BaseNodes and
-- `e.transform` read wrong). Inside the branch x is a port of C's instances among x's — solved to a fixpoint
test('flowtype (ts): inside `if (x instanceof B)` and `x instanceof B ? …` x holds only the B instances', function ()
    if not parser_available('typescript') then skip 'no typescript parser' end
    local root = tree({
        ['src/m.ts'] = table.concat({
            'class Leaf { visit(f: (x: Leaf) => void): void { f(this); } name(): string { return "leaf"; } }',
            'class Node2 { visit(f: (x: Node2) => void): void { f(this); } name(): string { return "node"; } }',
            'function pick(k: number) { return k > 0 ? new Leaf() : new Node2(); }',
            'const v = pick(1);',
            'if (v instanceof Leaf) {',
            '  v.visit(x => x.name());',
            '}',
            'const w = v instanceof Node2 ? v.name() : "";',
            'const u = v instanceof Node2 ? v.visit(y => y.name()) : 0;',
        }, '\n'),
    })
    store.ingest(ts.extract(root))
    local R = flowtype.of(store, { open = false })
    vim.fn.delete(root, 'rf')
    local by = {}
    for _, p in ipairs(R.probes) do by[p.member .. '@' .. p.line .. ':' .. p.col] = p end
    local function one(key, pat, why)
        local p = by[key]
        eq('exact', p and p.kind, why .. ': ' .. vim.inspect(p))
        ok(p and p.targets[1] and p.targets[1]:match(pat), why .. ': ' .. vim.inspect(p and p.targets))
    end
    one('visit@5:2', 'Leaf%.visit', 'the branch sees only the Leaf')
    one('name@5:15', 'Leaf%.name', 'and so does the callback it hands Leaf.visit: x is a Leaf, never a Node2')
    one('name@7:31', 'Node2%.name', 'the ternary consequence sees only the Node2')
    one('name@8:44', 'Node2%.name', 'and the callback it hands Node2.visit holds only Node2s')
end)

-- ★ AN instanceof GUARD NEVER NARROWS PAST WHAT IT KNOWS (CART-1914): a class the solve does not see (an unresolved
-- import: its prototype empty), a class whose STATIC `[Symbol.hasInstance]` runs instead of the chain walk — and its
-- subclasses, which inherit it — an object built by `new Proxy` (its chain is the trap's), any OTHER mention of
-- hasInstance or Proxy (every guard of the solve), and a guard still growing at the round cap. Each keeps the WHOLE
-- source where it had kept nothing or a partial set; a sibling class's guard in the same tree still narrows
test('flowtype (ts): an instanceof guard with an unknown class, a hasInstance or Proxy tree, or at the cap keeps all', function ()
    if not parser_available('typescript') then skip 'no typescript parser' end
    local LEAF = 'class Leaf { name(): string { return "leaf"; } }'
    local head = {
        LEAF,
        'class Node2 { name(): string { return "node"; } }',
        'function pick(k: number) { return k > 0 ? new Leaf() : new Node2(); }',
        'const v = pick(1);',
    }
    -- (the `name` probes' targets by line, 0-based: the head is lines 0-3)
    local function run(extra, opts, leaf)
        local lines = vim.list_extend(vim.deepcopy(head), extra)
        if leaf then lines[1] = leaf end
        local root = tree({ ['src/m.ts'] = table.concat(lines, '\n') })
        store.ingest(ts.extract(root))
        local R = flowtype.of(store, vim.tbl_extend('force', { open = false }, opts or {}))
        vim.fn.delete(root, 'rf')
        local by = {}
        for _, p in ipairs(R.probes) do
            if p.member == 'name' and p.line >= #head then
                local l = by[p.line] or {}; by[p.line] = l
                for _, t in ipairs(p.targets) do l[#l + 1] = t:match('(%w+)%.name@') end
            end
        end
        for k, l in pairs(by) do table.sort(l); by[k] = table.concat(l, ' ') end
        return by
    end
    eq('Leaf', run({ 'if (v instanceof Leaf) { v.name(); }' })[4], 'the control: a known class narrows')
    eq('Leaf Node2', run({ 'import { Ext } from "nowhere";', 'if (v instanceof Ext) { v.name(); }' }, { open = true })[5],
        'an unresolved class keeps the whole source')
    eq('Leaf Node2', run({ 'export function g(C: any) { if (v instanceof C) { v.name(); } }' }, { open = true })[4],
        'a class an exported function is handed — unknown code\'s since CART-2052 — keeps the whole source')
    local guards = {
        'class Sub extends Leaf {}',
        'if (v instanceof Leaf) { v.name(); }',
        'if (v instanceof Node2) { v.name(); }',
        'if (v instanceof Sub) { v.name(); }',
    }
    for _, leaf in ipairs({
        'class Leaf { static [Symbol.hasInstance](o: any): boolean { return true; } name(): string { return "leaf"; } }',
        'class Leaf { static get [Symbol.hasInstance]() { return (o: any) => true; } name(): string { return "leaf"; } }',
    }) do
        local by = run(guards, nil, leaf)
        eq('Leaf Node2', by[5], 'a static hasInstance: the guard on its class keeps all — ' .. leaf)
        eq('Node2', by[6], 'and a sibling class\'s guard in the same tree still narrows — ' .. leaf)
        eq('Leaf Node2', by[7], 'and a subclass inherits it — ' .. leaf)
    end
    local by = run(guards, nil, 'class Leaf { [Symbol.hasInstance](o: any): boolean { return true; } name(): string { return "leaf"; } }')
    eq('Leaf', by[5], 'an INSTANCE hasInstance is not the class\'s: its guard narrows')
    for _, other in ipairs({
        'const s = Symbol.hasInstance;',
        'Object.defineProperty(Node2, Symbol["hasInstance"], { value: () => true });',
        'const r = Proxy.revocable({}, {});',
        'const P = Proxy;',
    }) do
        eq('Leaf Node2', run({ 'if (v instanceof Node2) { v.name(); }', other })[4],
            'any other hasInstance or Proxy mention widens every guard of the solve — ' .. other)
    end
    local px = {
        'class Proxy { name(): string { return "p"; } }',
        'const w = Math.random() > 0.5 ? v : new Proxy();',
        'if (w instanceof Leaf) { w.name(); }',
        'if (v instanceof Leaf) { v.name(); }',
    }
    by = run(px)
    eq('Leaf Proxy', by[6], 'an object built by new Proxy passes every guard')
    eq('Leaf', by[7], 'and a guard its object does not reach still narrows')
    -- (the cap: the verdict at the guarded call is still filtered — over whole sets — but the FLOW out of the branch is
    -- the guard's port: a callback handed on inside it sees what the widened guard let through)
    local cb = { 'if (v instanceof Leaf) { v.visit(x => x.name()); }' }
    head[1] = 'class Leaf { visit(f: (x: Leaf) => void): void { f(this); } name(): string { return "leaf"; } }'
    head[2] = 'class Node2 { visit(f: (x: Node2) => void): void { f(this); } name(): string { return "node"; } }'
    eq('Leaf', run(cb)[4], 'the control: the callback sees only the Leaf')
    eq('Leaf Node2', run(cb, { gf_rounds = 0 })[4], 'a guard still growing at the round cap widens')
end)

-- ★ a TS NAMESPACE is an object of its exports, a barrel's `export * from` / `export { a as b } from` re-exports,
-- and a bare specifier resolves through tsconfig `paths` (typebox-codegen, scored: `Formatter.Format(…)` from
-- `export namespace Formatter`, reached via `export * from './formatter'` and `@sinclair/typebox-codegen` → src/index.ts:
-- 12 → 183 of 183 exact-right). A call inside a template string's `${…}` is a probe too

-- ★ OPEN SEEDS A TS / JS MODULE'S EXPORTS (CART-2052): the open seeding walked only Lua modules' values, so an exported
-- TS function's parameter held NOTHING under open — a call on it answered `none`, a confident "no target", and an
-- instanceof guard could never meet unknown code's class or object (G7.gfunk's / G7.gfpass's EXT clauses were
-- equivalent mutants). Each file's module object is now an export root: its functions' parameters hold unknown code's
-- value. Closed mode is unchanged (the other side)
test('flowtype (ts): open mode seeds an exported function\'s parameters with unknown code\'s value', function ()
    if not parser_available('typescript') then skip 'no typescript parser' end
    local root = tree({ ['src/m.ts'] = table.concat({
        'class Leaf { name(): string { return "leaf"; } }',
        'export function h(w: any) { return w.name(); }',
        'export function g(w: any) { if (w instanceof Leaf) { w.name(); } }',
        'function k(w: any) { return w.name(); }',
        'export default function (w: any) { return w.name(); }',
    }, '\n') })
    store.ingest(ts.extract(root))
    local function kinds(open)
        local by = {}
        for _, p in ipairs(flowtype.of(store, { open = open }).probes) do
            if p.member == 'name' then by[p.line] = p.kind end
        end
        return by
    end
    local o, c = kinds(true), kinds(false)
    vim.fn.delete(root, 'rf')
    eq('unknown', o[1], 'an exported function\'s parameter: unknown code\'s value, not nothing')
    eq('unknown', o[2], 'and it passes an instanceof guard of a known class (its chain is not ours)')
    eq('none', o[3], 'a function NOT exported is not seeded')
    eq('unknown', o[4], 'the default export too')
    eq({ 'none', 'none', 'none', 'none' }, { c[1], c[2], c[3], c[4] }, 'closed mode: unchanged')
end)

-- ★ AN UNKNOWN SOURCE IS UNKNOWN CODE'S VALUE, NOT NOTHING (CART-2155): a global the tree only READS (`JSON`,
-- `globalThis`, `window`, CommonJS `require`), a module the tree does not hold, and a dynamic import() were EMPTY ports, so
-- `k ? pick(1) : JSON.parse(s)` answered a confident set of the tree's classes and a call on one alone answered none. They
-- hold EXT now. NOT seeded: a global the tree writes, a name a file declares at its top level (a script's global: the
-- tree's own, if unlinked), a package the tree holds (a workspace's package.json `name`), a relative import
test('flowtype (ts): a global the tree only reads, an outside module and import() hold unknown code\'s value', function ()
    if not parser_available('typescript') then skip 'no typescript parser' end
    local root = tree({
        ['src/m.ts'] = table.concat({
            'import { mk } from "nowhere";',
            'import { own } from "@me/util";',
            'import { gone } from "./missing";',
            'class Leaf { name(): string { return "leaf"; } }',
            'class Node2 { name(): string { return "node"; } }',
            'function pick(k: number) { return k > 0 ? new Leaf() : new Node2(); }',
            'const a = k ? pick(1) : JSON.parse("x"); a.name();',
            'const b = k ? pick(1) : globalThis.foo; b.name();',
            'const c = k ? pick(1) : require("x").mk(); c.name();',
            'const d = k ? pick(1) : mk(); d.name();',
            'const e = pick(1); e.name();',
            'myGlobal = new Leaf(); const f = k ? pick(1) : myGlobal; f.name();',
            'const g = k ? pick(1) : shared; g.name();',
            'const h = k ? pick(1) : own(); h.name();',
            'const i = k ? pick(1) : gone(); i.name();',
            'const j = k ? pick(1) : import("x"); j.name();',
        }, '\n'),
        ['src/other.ts'] = 'let shared;\n',
        ['util/package.json'] = '{ "name": "@me/util" }',
        ['util/index.ts'] = 'export function own() { return 1; }\n',
    })
    store.ingest(ts.extract(root))
    local by = {}
    for _, p in ipairs(flowtype.of(store, { open = false }).probes) do
        if p.member == 'name' and p.file == 'src/m.ts' then by[p.line] = p.kind end
    end
    vim.fn.delete(root, 'rf')
    eq('unknown', by[6], 'JSON.parse(...): a host global\'s result')
    eq('unknown', by[7], 'globalThis.foo')
    eq('unknown', by[8], 'require(...) — a global the tree never defines')
    eq('unknown', by[9], 'an import of a module the tree does not hold')
    eq('unknown', by[15], 'a dynamic import()')
    eq('set', by[10], 'the tree\'s own value: unchanged')
    eq('set', by[11], 'a global the tree WRITES is the tree\'s')
    eq('set', by[12], 'a name another file declares at its top level is the tree\'s')
    eq('set', by[13], 'a workspace package the tree holds is no unknown code')
    eq('set', by[14], 'nor is a relative import the tree does not hold')
end)
-- ★ A WORKSPACE PACKAGE RESOLVES THROUGH ITS OWN package.json (CART-2156): arktype imports its packages by bare name
-- (`import { CastableBase } from "@ark/util"`, pnpm `workspace:*`) and the tree holds them, but resolve() read only relative
-- specs and tsconfig `paths`, so every export reached its importers empty. Node's reading: `exports` maps a subpath (an
-- exact key, else a one-`*` pattern) to the condition target the tree holds (`"ark-ts": "./index.ts"` beside a build
-- output it does not); without `exports`, `main` / `module` or the package's index, and a subpath under the package
test('flowtype (ts): a bare import of a workspace package the tree holds reaches its file', function ()
    if not parser_available('typescript') then skip 'no typescript parser' end
    local function pkg(dir, json, files)
        local t = { [dir .. '/package.json'] = json }
        for k, v in pairs(files) do t[dir .. '/' .. k] = v end
        return t
    end
    local function cls(c, f) return 'class ' .. c .. ' { m() { return 1; } }\nexport function ' .. f .. '() { return new ' .. c .. '(); }\n' end
    local files = {}
    for _, t in ipairs({
        pkg('pa', '{ "name": "@w/a", "main": "./out/index.js", "exports": { ".": { "ark-ts": "./index.ts", "default": "./out/index.js" }, "./internal/*.ts": { "ark-ts": "./*.ts", "default": "./out/*.js" }, "./*": "./other/*" } }',
            { ['index.ts'] = cls('A1', 'a1'), ['deep.ts'] = cls('A2', 'a2'), ['other/internal/deep.ts'] = cls('A3', 'a2') }),
        pkg('pb', '{ "name": "@w/b", "main": "./lib/main.ts" }', { ['lib/main.ts'] = cls('B1', 'b1'), ['index.ts'] = cls('B9', 'b1') }),
        pkg('pc', '{ "name": "wc" }', { ['index.ts'] = cls('C1', 'c1'), ['sub.ts'] = cls('C2', 'c2') }),
        pkg('pd', '{ "name": "@w/d", "exports": { ".": "./index.ts" } }', { ['index.ts'] = cls('D1', 'd1'), ['hidden.ts'] = cls('D2', 'd2') }),
        pkg('pe', '{ "name": "@w/e", "exports": { "import": "./a.ts", "require": "./b.ts" } }', { ['a.ts'] = cls('E1', 'e1'), ['b.ts'] = cls('E2', 'e1') }),
        pkg('pf', '{ "name": "@w/f", "exports": { "types": "./index.d.ts", "default": "./index.ts" } }', { ['index.ts'] = cls('F1', 'f1') }),
        pkg('pg1', '{ "name": "@w/g" }', { ['index.ts'] = cls('G1', 'g1') }),
        pkg('pg2', '{ "name": "@w/g" }', { ['index.ts'] = cls('G2', 'g1') }),
        { ['app/use.ts'] = table.concat({
            'import { a1 } from "@w/a";',
            'import { a2 } from "@w/a/internal/deep.ts";',
            'import { b1 } from "@w/b";',
            'import { c1 } from "wc";',
            'import { c2 } from "wc/sub";',
            'import { d1 } from "@w/d";',
            'import { d2 } from "@w/d/hidden";',
            'import { e1 } from "@w/e";',
            'import { f1 } from "@w/f";',
            'import { g1 } from "@w/g";',
            'a1().m(); a2().m(); b1().m(); c1().m(); c2().m(); d1().m(); d2().m(); e1().m(); f1().m(); g1().m();',
        }, '\n') },
    }) do for k, v in pairs(t) do files[k] = v end end
    local root = tree(files)
    store.ingest(ts.extract(root))
    local by = {}
    for _, p in ipairs(flowtype.of(store, { open = false }).probes) do
        if p.member == 'm' and p.file == 'app/use.ts' then by[#by + 1] = p.kind .. ':' .. table.concat(p.targets, ',') end
    end
    vim.fn.delete(root, 'rf')
    table.sort(by)
    eq({
        'exact:pa/deep.ts::A2.m@0', -- a subpath through a `*` pattern: the longest prefix of two that match
        'exact:pa/index.ts::A1.m@0', -- ".": the condition target the tree holds, not the build output
        'exact:pb/lib/main.ts::B1.m@0', -- no exports: main, before the package's index
        'exact:pc/index.ts::C1.m@0', -- no exports, no main: the index
        'exact:pc/sub.ts::C2.m@0', -- no exports: a subpath under the package
        'exact:pd/index.ts::D1.m@0', -- exports as a plain string
        'exact:pf/index.ts::F1.m@0', -- top-level conditions; the .d.ts the tree does not hold is no target
        'none:', 'none:', 'none:', -- a subpath `exports` does not map, two held condition targets, a name two packages claim
    }, by)
end)
-- ★ THE HOST'S OBJECT BUILDERS (CART-2159): `Object.assign(t, …s)` is t with s's fields, `Object.setPrototypeOf(o, p)` is o
-- with prototype p, `f.bind(t)` is f run with `this` = t. As calls of unknown code they returned EXT, and arktype's
-- Callable (`return Object.assign(Object.setPrototypeOf(fn.bind(…), this.constructor.prototype), attach)`) made every
-- subclass instance unknown. Modelled where Object is the host's; a tree that defines its own Object keeps the call.
test('flowtype (ts): Object.assign / Object.setPrototypeOf / bind are modelled, unless the tree defines Object (CART-2159)', function ()
    if not parser_available('typescript') then skip 'no typescript parser' end
    local function run(extra)
        local root = tree({ ['a.ts'] = table.concat({
            'class Callable {',
            '  constructor(fn: any, opts?: any) {',
            '    return Object.assign(Object.setPrototypeOf(fn.bind(opts?.bind ?? this), this.constructor.prototype), opts?.attach)',
            '  }',
            '}',
            'class Node2 extends Callable {',
            '  constructor() { super((x: any) => x) }',
            '  describe() { return 1 }',
            '}',
            'new Node2().describe()',                               -- 9
            'Object.assign({}, { m() { return 1 } }).m()',           -- 10
            'function g(this: any) { return this.k() }',            -- 11
            'const h = { k() { return 2 } }',
            'g.bind(h)()',
            'class K { hi() { return 4 } }',
            'Object.setPrototypeOf({}, K.prototype).hi()',          -- 15: only the prototype link names hi
            extra or '' }, '\n') })
        store.ingest(ts.extract(root))
        local by = {}
        for _, p in ipairs(flowtype.of(store, { open = false }).probes) do by[p.line .. ':' .. p.member] = p.kind .. ':' .. table.concat(p.targets, ',') end
        vim.fn.delete(root, 'rf')
        return by
    end
    local by = run()
    eq('exact:a.ts::Node2.describe@7', by['9:describe'], 'a Callable subclass instance reaches its own method')
    eq('exact:a.ts::m@10', by['10:m'], 'a field Object.assign copied in')
    eq('exact:a.ts::k@12', by['11:k'], 'bind passes its `this` to the function')
    eq('exact:a.ts::K.hi@14', by['15:hi'], 'setPrototypeOf links the prototype')
    -- (the tree's OWN Object: its assign is a real call — of a function returning a fresh literal here)
    local own = run('var Object: any = { assign: function () { return {} }, setPrototypeOf: function (o: any) { return o } }')
    ok(own['10:m'] ~= 'exact:a.ts::m@10', 'the tree\'s own Object.assign is not the host\'s: ' .. tostring(own['10:m']))
end)
-- ★ A SPREAD AND A COMPUTED-KEY COPY ARE NO CONFIDENT ABSENCE (CART-2167). `{ ...src }` copied only src's DYNAMIC key, so
-- `o.m()` answered none where src has m; and a walker probe read named fields only, so `t[k] = src[k]; t.m()` answered
-- none too. The spread links src as a prototype of the literal (a key written before the spread takes src's as well);
-- a JS probe asks, as Lua's do, whether a function sits under a key the walk could not name — then no claim.
test('flowtype (ts): a spread reaches the source\'s members; a computed-key copy answers unknown, never none (CART-2167)', function ()
    if not parser_available('typescript') then skip 'no typescript parser' end
    local root = tree({ ['b.ts'] = table.concat({
        'const src = { m() { return 1 }, n() { return 2 } }',
        'const o2 = { ...src }',
        'o2.m()',                                                     -- 2
        'const o3 = { n() { return 3 }, ...src }',
        'o3.n()',                                                     -- 4: the spread overrides the earlier n
        'const kk = "m"',
        'const t: any = {}',
        't[kk] = src.m',
        't.m()',                                                      -- 8
        'const u = { q() { return 9 } }',
        'u.q()',                                                      -- 10: nothing computed: still exact
    }, '\n') })
    store.ingest(ts.extract(root))
    local by = {}
    for _, p in ipairs(flowtype.of(store, { open = false }).probes) do by[p.line .. ':' .. p.member] = p.kind .. ':' .. table.concat(p.targets, ',') end
    vim.fn.delete(root, 'rf')
    eq('exact:b.ts::m@0', by['2:m'], 'a spread copies src.m')
    ok(by['4:n'] and by['4:n']:find('b.ts::n@0', 1, true), 'an own key before the spread includes src\'s: ' .. tostring(by['4:n']))
    eq('unknown:', by['8:m'], 'a function under a computed key: no claim, never none')
    eq('exact:b.ts::q@9', by['10:q'])
end)
-- ★ A GETTER IS READ, NOT CALLED (CART-2168): `x.throws` with `get throws() { return … }` is the getter's return value,
-- read with `this` an instance; as a method it had been the function object, so `x.throws.snap()` answered none
test('flowtype (ts): a class getter\'s property read is its return value (CART-2168)', function ()
    if not parser_available('typescript') then skip 'no typescript parser' end
    local root = tree({ ['g.ts'] = table.concat({
        'class Snapper { snap() { return 1 } }',
        'class Chain {',
        '  get throws(): Snapper { return new Snapper() }',
        '  get self(): Chain { return this }',
        '  plain() { return 2 }',
        '}',
        'const c = new Chain()',
        'c.throws.snap()',                                         -- 7
        'c.self.plain()',                                          -- 8: `this` inside the getter is an instance
    }, '\n') })
    store.ingest(ts.extract(root))
    local by = {}
    for _, p in ipairs(flowtype.of(store, { open = false }).probes) do by[p.line .. ':' .. p.member] = p.kind .. ':' .. table.concat(p.targets, ',') end
    vim.fn.delete(root, 'rf')
    eq('exact:g.ts::Snapper.snap@0', by['7:snap'])
    eq('exact:g.ts::Chain.plain@4', by['8:plain'])
end)
-- ★ AN INSTANCE OF A HOST CONSTRUCTOR (CART-2171): `new Proxy(…)`, `new Map()` — its prototype is unknown code's, so
-- a member read on it makes no claim. It had answered none, as an instance of an empty class
test('flowtype (ts): a member of a host constructor\'s instance is unknown, never none (CART-2171)', function ()
    if not parser_available('typescript') then skip 'no typescript parser' end
    local root = tree({ ['h.ts'] = table.concat({
        'class K { m() { return 1 } }',
        'const p = new Proxy(new K(), {})',
        'p.m()',                                                   -- 2
        'const d = new Map()',
        'd.get(1)',                                                -- 4
        'const k = new K()',
        'k.m()',                                                   -- 6: a tree class's instance still answers
        'k.zz()',                                                  -- 7: and its absent member is still none
    }, '\n') })
    store.ingest(ts.extract(root))
    local by = {}
    for _, p in ipairs(flowtype.of(store, { open = false }).probes) do by[p.line .. ':' .. p.member] = p.kind .. ':' .. table.concat(p.targets, ',') end
    vim.fn.delete(root, 'rf')
    eq('unknown:', by['2:m'])
    eq('unknown:', by['4:get'])
    eq('exact:h.ts::K.m@0', by['6:m'])
    eq('none:', by['7:zz'])
end)
-- ★ THE VALUE OF `new C(…)` IS WHAT C RETURNS TOO (CART-2172): an object a constructor returns replaces the instance —
-- a class's constructor, a plain function's. Read from the tree function's own returns, never the call's result, and
-- not for a global the tree only reads: `new Proxy(…)`'s value stays the instance alone (routing an unknown
-- constructor's result had saturated arktype's value ports and tainted 2,053 exact answers)
test('flowtype (ts): `new C()` is the instance and what C returns; a host constructor adds nothing (CART-2172)', function ()
    if not parser_available('typescript') then skip 'no typescript parser' end
    local root = tree({ ['c.ts'] = table.concat({
        'class K { m() { return 1 } }',
        'class R { constructor() { return new K() } }',
        'new R().m()',                                             -- 2: R's constructor returns a K
        'function Maker() { return { go() { return 1 } } }',
        'new Maker().go()',                                        -- 4: a plain function's returned object
        'new Proxy({}, {}).zz()',                                  -- 5: a host constructor: the instance alone
    }, '\n') })
    store.ingest(ts.extract(root))
    local by = {}
    for _, p in ipairs(flowtype.of(store, { open = false }).probes) do by[p.line .. ':' .. p.member] = p end
    vim.fn.delete(root, 'rf')
    eq('exact:c.ts::K.m@0', by['2:m'].kind .. ':' .. table.concat(by['2:m'].targets, ','))
    eq('exact:c.ts::go@3', by['4:go'].kind .. ':' .. table.concat(by['4:go'].targets, ','))
    eq('unknown', by['5:zz'].kind)
    eq(1, by['5:zz'].nobj, 'new Proxy(…) holds its instance only — no read of the unknown constructor')
end)
-- (a GLOBAL the tree writes is the tree's constructor: its returns are routed at the walk's finish, CART-2172)
test('flowtype (js): `new G()` of a global the tree assigns is what G returns (CART-2172)', function ()
    if not parser_available('javascript') then skip 'no javascript parser' end
    local root = tree({ ['w.js'] = 'Maker3 = function () { return { go3() { return 3 } } }\nnew Maker3().go3()\n' })
    store.ingest(ts.extract(root))
    local by = {}
    for _, p in ipairs(flowtype.of(store, { open = false }).probes) do by[p.line .. ':' .. p.member] = p end
    vim.fn.delete(root, 'rf')
    eq('exact:w.js::go3@0', by['1:go3'].kind .. ':' .. table.concat(by['1:go3'].targets, ','))
end)
-- ★ A PLAIN FUNCTION IS A CONSTRUCTOR (CART-2177): it has a default `prototype` object, and `new F(…)` runs F's body
-- with `this` = the instance. Neither existed — `F.prototype.m = …` stored into nothing, `this.v = …` in F reached no
-- instance — so a function-style class (mootools' `new Class`, jQuery's prototype methods) answered `none`
test('flowtype (js): a function-style class — F.prototype.m and this.v in F reach `new F()` (CART-2177)', function ()
    if not parser_available('javascript') then skip 'no javascript parser' end
    local root = tree({ ['k.js'] = table.concat({
        'function K() { this.v = new V() }',            -- 0
        'K.prototype.m = function km() { return 1 }',   -- 1
        'function V() {}',                              -- 2
        'V.prototype.w = function vw() { return 2 }',   -- 3
        'var k = new K()',                              -- 4
        'k.m()',                                        -- 5: the prototype's method
        'k.v.w()',                                      -- 6: the constructor body ran with this = k
        'function R() {}',                              -- 7
        'R.prototype = { r: function rr() { return 3 } }', -- 8: a replaced prototype (worked before)
        'new R().r()',                                  -- 9
        'k.zz()',                                       -- 10: nothing defines zz
        'new k.constructor().m()',                      -- 11: the default prototype's constructor is K
    }, '\n') .. '\n' })
    store.ingest(ts.extract(root))
    local by = {}
    for _, p in ipairs(flowtype.of(store, { open = false }).probes) do by[p.line .. ':' .. p.member] = p end
    vim.fn.delete(root, 'rf')
    local function shown(p) return p and (p.kind .. ':' .. table.concat(p.targets or {}, ',')) or 'no probe' end
    ok(shown(by['5:m']):match('^exact:k%.js::[^,]*@1$'), shown(by['5:m']))
    ok(shown(by['6:w']):match('^exact:k%.js::[^,]*@3$'), shown(by['6:w']))
    ok(shown(by['9:r']):match('^exact:k%.js::[^,]*@8$'), shown(by['9:r']))
    ok(by['10:zz'] and by['10:zz'].kind ~= 'exact', 'an undefined member stays unanswered: ' .. shown(by['10:zz']))
    ok(shown(by['11:m']):match('^exact:k%.js::[^,]*@1$'), 'through prototype.constructor: ' .. shown(by['11:m']))
end)
-- (and only a CONSTRUCTIBLE function: `new` of an async function, an arrow or a generator is a TypeError, and the first
-- two have no `prototype` at all — X.prototype.m stores into nothing, so new X().m() must not be answered as m)
test('flowtype (js): an async function, an arrow and a generator get no default prototype (CART-2177)', function ()
    if not parser_available('javascript') then skip 'no javascript parser' end
    local root = tree({ ['n.js'] = table.concat({
        'async function Q() {}',                         -- 0
        'Q.prototype.m = function () { return 1 }',     -- 1
        'new Q().m()',                                   -- 2
        'const A = () => 1',                             -- 3
        'A.prototype.m = function () { return 2 }',     -- 4
        'new A().m()',                                   -- 5
        'const G = function* () {}',                     -- 6
        'G.prototype.m = function () { return 3 }',     -- 7
        'new G().m()',                                   -- 8
        'const E = async function () {}',                -- 9
        'E.prototype.m = function () { return 4 }',     -- 10
        'new E().m()',                                   -- 11
    }, '\n') .. '\n' })
    store.ingest(ts.extract(root))
    local by = {}
    for _, p in ipairs(flowtype.of(store, { open = false }).probes) do by[p.line .. ':' .. p.member] = p end
    vim.fn.delete(root, 'rf')
    for _, k in ipairs({ '2:m', '5:m', '8:m', '11:m' }) do
        ok(by[k] and by[k].kind ~= 'exact', k .. ': ' .. vim.inspect(by[k] and { by[k].kind, by[k].targets }))
    end
end)

test('flowtype (ts): namespaces, re-exports, tsconfig paths and template substitutions reach the function', function ()
    if not parser_available('typescript') then skip 'no typescript parser' end
    local root = tree({
        ['tsconfig.json'] = table.concat({
            '{ "compilerOptions": {',
            '  // JSONC: a comment and a trailing comma',
            '  "paths": { "@pkg": ["src/index.ts"], "@lib/*": ["src/lib/*"], },',
            '} }',
        }, '\n'),
        ['src/lib/fmt.ts'] = 'export namespace Fmt { export function format(s: string) { return s; } }',
        ['src/lib/enc.ts'] = 'export namespace Enc { export function encode(s: string) { return s; } }',
        ['src/index.ts'] = "export * from './lib/fmt'\nexport { Enc as E } from '@lib/enc'",
        ['example/use.ts'] = table.concat({
            "import * as P from '@pkg'",
            'const a = P.Fmt.format("x")',
            'const b = `<${P.E.encode("y")}>`',
        }, '\n'),
    })
    store.ingest(ts.extract(root))
    local R = flowtype.of(store, { open = false })
    vim.fn.delete(root, 'rf')
    local by = {}
    for _, p in ipairs(R.probes) do if p.file == 'example/use.ts' then by[p.member] = p end end
    local function one(m, pat, why)
        local p = by[m]
        eq('exact', p and p.kind, why .. ': ' .. vim.inspect(p))
        ok(p and p.targets[1] and p.targets[1]:match(pat), why .. ': ' .. vim.inspect(p and p.targets))
    end
    one('format', '^src/lib/fmt%.ts::.*format', 'P.Fmt.format: paths → the barrel → export * → the namespace')
    one('encode', '^src/lib/enc%.ts::.*encode', 'P.E.encode: an aliased re-export through `@lib/*`, inside `${…}`')
end)

-- ★ OCCLUDING THE TYPES is an instrument: flowtype on a tree with every type blanked (positions kept) must answer as
-- on the typed tree — it reads no type. Its first run found two places where TYPES STILL CHANGED THE ANSWER:
-- tree-sitter-typescript parses `await c.m<T>(…)` as `(await c.m)<T>(…)`, so the typed call had no probe at all
-- (typescript-language-server: withProgress, getWorkspaceConfiguration); and a 17th parameter indexed past the fixed
-- 16 parameter ports and crashed the walk (arktype's tests)
test('flowtype (ts): a generic call under await is a probe, and a function may take more than 16 parameters', function ()
    if not parser_available('typescript') then skip 'no typescript parser' end
    local ps = {}
    for k = 1, 18 do ps[#ps + 1] = 'p' .. k end
    local root = tree({
        ['src/m.ts'] = table.concat({
            'class C { async w<T>(x: T): Promise<T> { return x; } }',
            'const c = new C();',
            'async function f() { return await c.w<number>(1); }',
            'function many(' .. table.concat(ps, ', ') .. ') { return p18; }',
            'const r = many(' .. table.concat(ps, ', '):gsub('p%d+', '0') .. ');',
        }, '\n'),
    })
    store.ingest(ts.extract(root))
    local R = flowtype.of(store, { open = false })
    vim.fn.delete(root, 'rf')
    local p
    for _, x in ipairs(R.probes) do if x.member == 'w' then p = x end end
    eq('exact', p and p.kind, 'the awaited generic call is a probe: ' .. vim.inspect(p))
    ok(p and p.targets[1]:match('C%.w'), vim.inspect(p and p.targets))
end)

-- ★ `setmetatable(t, { __index = idx })` links t's objects to idx's whichever side arrives LAST (CART-1621): the link
-- was made only when t gained an object, so an __index table whose value flowed in later was never a prototype — a
-- missed flow, and an ORDER-dependent one (here: lost under the ascending and FIFO schedules, kept under the others).
-- And `require` reaches its module at all: the import edge's range is an index once ingest FOLDS it, and a table-only
-- guard had left every require unresolved since flowtype shipped
test('flowtype: an __index table that receives its value after the object becomes its prototype, in every order', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = tree({
        ['a.lua'] = 'local A = {}\nfunction A.hello(self) return 1 end\nreturn A\n',
        ['b.lua'] = 'local B = {}\nfunction B.hello(self) return 2 end\nreturn B\n',
        ['main.lua'] = table.concat({
            'local holder = { k = 1 }',
            'local t = setmetatable({ n = 0 }, { __index = holder.base })',
            'holder.base = require "a"',
            'return t:hello()',
        }, '\n'),
    })
    store.ingest(ts.extract(root))
    local callrec = require 'cartograph.callrec'
    local got = {}
    for _, order in ipairs({ 'desc', 'asc', 'lifo', 'fifo' }) do
        local R = flowtype.solve(store, { open = false, order = order })
        for _, c in ipairs(store.data.calls) do if callrec.file(c) == 'main.lua' and c.refused then got[order] = R.verdict(c) end end
    end
    vim.fn.delete(root, 'rf')
    for _, order in ipairs({ 'desc', 'asc', 'lifo', 'fifo' }) do
        local v = got[order]
        eq('exact', v and v.kind, order .. ': t:hello() through the late __index: ' .. vim.inspect(v))
        ok(v and tostring(v.targets[1]):match('A%.hello'), order .. ': ' .. vim.inspect(v and v.targets))
    end
end)

-- ★ AN UNRELATED FILE MOVES NO ANSWER (CART-1621). A port that saturates mid-solve has handed downstream whatever it
-- held when it was processed, so the schedule decides the answer. A stack's order followed port numbers (through
-- `pairs` over integer-keyed sets), and adding ANY file shifts every number — arktype: 127 of 7917 answers in untouched
-- files moved when one 3-line file was added, and the per-process string hash moved them run to run (456 / 413 / 422
-- exact). The worklist is now a heap over a stable order. Fixture: tests/fixtures/flowsched, delta-debugged from
-- arktype to the 151 lines where a comment-only file still moved an answer under the stack
test('flowtype: adding an unrelated file moves no answer — under any worklist order (CART-1741)', function ()
    if not parser_available('typescript') then skip 'no typescript parser' end
    local FIX = vim.fn.getcwd() .. '/tests/fixtures/flowsched/ark/schema/shared/'
    local files = {}
    for _, f in ipairs({ 'errors.ts', 'traversal.ts' }) do
        files['ark/schema/shared/' .. f] = assert(io.open(FIX .. f)):read('a')
    end
    local function answers(extra, order)
        local fs = vim.deepcopy(files)
        if extra then fs['aaa_unrelated.ts'] = '// nothing\n' end
        local root = tree(fs)
        store.ingest(ts.extract(root))
        local R = flowtype.solve(store, { open = false, order = order })
        vim.fn.delete(root, 'rf')
        local out, n = {}, 0
        for _, p in ipairs(R.probes) do
            if p.file:match('^ark/') then
                out[p.file .. ':' .. p.line .. ':' .. p.col] = p.kind .. ' ' .. table.concat(p.targets, ','); n = n + 1
            end
        end
        return out, n
    end
    local function moved(a, b) local m = 0 for k, v in pairs(a) do if b[k] ~= v then m = m + 1 end end return m end
    local a, n = answers(false)
    ok(n >= 5, 'the fixture has answers: ' .. n)
    eq(0, moved(a, (answers(true))), 'the default schedule: nothing moves')
    -- (and NO order moves one: the stack order (lifo) had, through a port saturating while queued that then saturated
    -- its successors when popped — schedule-made saturation, gone with CART-1741. Restoring that spread makes lifo move
    -- an answer again here, which keeps this fixture live)
    for _, order in ipairs { 'asc', 'lifo', 'fifo' } do
        eq(0, moved((answers(false, order)), (answers(true, order))), order .. ': nothing moves')
    end
end)

-- ★ PARTIAL (CART-1643): the stable schedule made a saturated port's leak REPRODUCIBLE, not whole — what it held went
-- downstream, what came after was lost. An answer read through a port the cap may have left incomplete is `partial`;
-- one that is not is a function of the graph: the same under every schedule, and the same with a bigger cap. Measured
-- on arktype / lua/cartograph: every answer that varied by schedule was flagged (268 / 13), no unflagged answer changed
-- at CAP 256 (283 / 445), while 192 / 150 flagged ones did
test('flowtype: a non-partial answer is the same under every schedule and a bigger cap; what varies is flagged', function ()
    if not parser_available('typescript') then skip 'no typescript parser' end
    local FIX = vim.fn.getcwd() .. '/tests/fixtures/flowsched/ark/schema/shared/'
    local files = {}
    for _, f in ipairs({ 'errors.ts', 'traversal.ts' }) do files['ark/schema/shared/' .. f] = assert(io.open(FIX .. f)):read('a') end
    -- (the fixture is TRIMMED: its imports and some declarations were cut, so these names read as globals the tree never
    -- defines — unknown code's since CART-2155, and every answer here would read partial. In arktype they are the
    -- tree's own (@ark/util, locals): declared here at a top level, they stay what they were — empty)
    files['ark/schema/shared/trimmed.ts'] = 'let CastableBase, ReadonlyPath, TraversalError, basePath, byPath, existingIndex,'
        .. ' flatMorph, path, stringifyPath\n'
    local root = tree(files)
    store.ingest(ts.extract(root))
    local function rows(order)
        local out = {}
        for _, p in ipairs(flowtype.solve(store, { open = false, order = order }).probes) do
            out[p.file .. ':' .. p.line .. ':' .. p.col] = { a = p.kind .. ' ' .. table.concat(p.targets, ','), partial = p.partial }
        end
        return out
    end
    local cap = flowtype.CAP
    flowtype.CAP = 3 -- (a small cap: this fixture saturates at once)
    local runs = {}
    for _, o in ipairs({ 'desc', 'asc', 'lifo', 'fifo' }) do runs[o] = rows(o) end
    flowtype.CAP = 64
    local big = rows()
    flowtype.CAP = cap
    vim.fn.delete(root, 'rf')
    local npartial, nwhole = 0, 0
    for k, x in pairs(runs.desc) do
        if x.partial then npartial = npartial + 1 else nwhole = nwhole + 1 end
        local varies = false
        for _, o in ipairs({ 'asc', 'lifo', 'fifo' }) do
            local y = runs[o][k]
            if y and y.a ~= x.a then varies = true end
            if y and not x.partial and not y.partial then eq(x.a, y.a, k .. ': non-partial under desc and ' .. o) end
        end
        if varies then ok(x.partial, k .. ' varies by schedule, so it is partial') end
        if not x.partial and not x.a:match('^none') then eq(x.a, big[k] and big[k].a, k .. ': non-partial at CAP 3 holds at CAP 64') end
    end
    ok(npartial > 0 and nwhole > 0, ('both kinds occur: %d partial, %d whole'):format(npartial, nwhole))
end)

-- ★ THE ARRAY PART `#` (CART-1643): what a NUMBER key stores (t[i] in a numeric for, t[#t + 1], table.insert, a
-- positional constructor field) is no field NAME, so `t.handler` does not read it — while a key we cannot type (`t[k]`)
-- may be any name, and still reaches every named load. On lua/cartograph `[]` had been the commonest saturated hub
test('flowtype: a list built into a table does not reach its named fields; an untyped key still does', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = tree({
        ['a.lua'] = 'local A = {}\nfunction A.run(self) return 1 end\nreturn A\n',
        ['b.lua'] = 'local B = {}\nfunction B.run(self) return 2 end\nreturn B\n',
        ['main.lua'] = table.concat({
            'local A, B = require "a", require "b"',
            'local reg = { handler = A, B }',
            'for i = 1, 3 do reg[i] = B end',
            'reg[#reg + 1] = B; reg[#reg] = B',
            'table.insert(reg, B)',
            'local one = reg.handler:run()',
            'local dyn = { handler = A }',
            'local function put(k) dyn[k] = B end',
            'put("handler")',
            'local two = dyn.handler:run()',
        }, '\n'),
    })
    store.ingest(ts.extract(root))
    local R = flowtype.of(store, { open = false })
    local callrec, atr = require 'cartograph.callrec', require 'cartograph.at'
    local v = {}
    for _, c in ipairs(store.data.calls) do
        if callrec.file(c) == 'main.lua' and c.refused and c.at then v[atr.sl(c.at)] = R.verdict(c) end
    end
    vim.fn.delete(root, 'rf')
    eq('exact', v[5] and v[5].kind, 'reg.handler:run() — the list of Bs is not the field: ' .. vim.inspect(v[5]))
    ok(v[5] and tostring(v[5].targets[1]):match('A%.run'), vim.inspect(v[5] and v[5].targets))
    ok(not (v[9] and v[9].kind == 'exact'), 'dyn[k] = B may write `handler`: no exact claim — ' .. vim.inspect(v[9]))
end)

-- ★ A LOAD THROUGH A TAINTED FIELD IS PARTIAL (CART-1643): field reads are implicit — an object keeps the loads that
-- read it (96% of all edges were object x load, 339 MB on lua/cartograph) — so taint reaches a load through the same
-- readers. Here `put` saturates (CAP 2), box escapes into it, and box.handler may have been written there unseen
test('flowtype: a load of a field the cap may have left incomplete is partial', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = tree({
        ['a.lua'] = 'local A = {}\nfunction A.run(self) return 1 end\nreturn A\n',
        ['b.lua'] = 'local B = {}\nfunction B.run(self) return 2 end\nreturn B\n',
        ['main.lua'] = table.concat({
            'local A, B = require "a", require "b"',
            'local box = { handler = A }',
            'local function put(t, v) t.handler = v end',
            'put(box, A); put({ n = 1 }, B); put({ n = 2 }, B)',
            'local x = box.handler',
            'return x:run()',
        }, '\n'),
    })
    store.ingest(ts.extract(root))
    local cap = flowtype.CAP
    flowtype.CAP = 2
    local R = flowtype.solve(store, { open = false })
    flowtype.CAP = cap
    local callrec, atr = require 'cartograph.callrec', require 'cartograph.at'
    local v
    for _, c in ipairs(store.data.calls) do
        if callrec.file(c) == 'main.lua' and c.refused and c.at and atr.sl(c.at) == 5 then v = R.verdict(c) end
    end
    vim.fn.delete(root, 'rf')
    ok(v ~= nil, 'x:run() is answered')
    eq(true, v and v.partial, 'box.handler may hold what put wrote unseen: ' .. vim.inspect(v))
end)

-- ★ A STRING METHOD ON AN EMPTY RECEIVER (CART-1643): nothing reaches `name`, but a program past `name:lower()` had a
-- string there — the result is a string, hedged (partial). A receiver the solve DID fill keeps its own answer
test('flowtype: a string method on an empty receiver returns the string library\'s type, partial', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = tree({
        ['a.lua'] = 'local A = {}\nfunction A.find(self) return 1 end\nreturn A\n',
        ['b.lua'] = 'local B = {}\nfunction B.find(self) return 2 end\nreturn B\n',
        ['main.lua'] = 'local function f(name)\n  local l = name:lower()\n  return l:find("x")\nend\nreturn f\n',
    })
    store.ingest(ts.extract(root))
    local R = flowtype.solve(store, { open = false })
    vim.fn.delete(root, 'rf')
    local callrec = require 'cartograph.callrec'
    local v
    for _, c in ipairs(store.data.calls) do if callrec.file(c) == 'main.lua' and tostring(callrec.full(c)) == 'l:find' then v = R.verdict(c) end end
    eq('string', v and v.kind, 'what :lower() returns: ' .. vim.inspect(v))
    eq(true, v and v.partial, 'the evidence is the call, not a flow: hedged')
end)

-- ★ A GENERIC RETURN IS ITS ARGUMENT (CART-1653): `assert(v: T, …): T` returns v. Read as an object of a type named T
-- the algebra table never reached `A().node(…)` — 48 empty receivers on lua/cartograph
test('flowtype: a profile function returning its generic parameter (assert) returns the argument, not a type named T', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = tree({
        ['a.lua'] = 'local A = {}\nfunction A.run(self) return 1 end\nreturn A\n',
        ['b.lua'] = 'local B = {}\nfunction B.run(self) return 2 end\nreturn B\n',
        -- (through a table FIELD: `assert(A)` of a required A is a receiver the extractor proves since CART-1406 — the
        -- loader pass links x:run() by binding, and flow answers only what the extractor left ambiguous)
        ['main.lua'] = 'local A = require "a"\nlocal t = { a = A }\nlocal x = assert(t.a, "no a")\nreturn x:run()\n',
    })
    store.ingest(ts.extract(root))
    local R = flowtype.solve(store, { open = false })
    vim.fn.delete(root, 'rf')
    local callrec = require 'cartograph.callrec'
    local v
    for _, c in ipairs(store.data.calls) do if callrec.file(c) == 'main.lua' and tostring(callrec.full(c)) == 'x:run' then v = R.verdict(c) end end
    eq('exact', v and v.kind, 'assert hands A through: ' .. vim.inspect(v))
    ok(v and v.targets[1] == 'a.lua::A.run@1', vim.inspect(v))
end)

-- ★ SELECTIVE CONTEXT SENSITIVITY (CART-1653): a function whose parameter SATURATES upstream of an unknown answer gets
-- an instance per resolved call site, walked inside the scopes it was defined in (a closure: `use` reads `count`), and
-- a call in it is answered over its instances. At CAP 2 the merged `x` holds A and two plain tables: saturated, no
-- claim; each instance holds one, and of the three only A has `run`
test('flowtype: a closure whose parameter saturates gets an instance per call site — its call is answered over them (CART-1653)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = tree({
        ['a.lua'] = 'local A = {}\nfunction A.run(self) return 1 end\nreturn A\n',
        ['b.lua'] = 'local B = {}\nfunction B.run(self) return 2 end\nreturn B\n',
        ['main.lua'] = table.concat({
            'local A = require "a"',
            'local count = 0',
            -- (use returns its upvalue through a FIELD: `return A` of a required A is a module the extractor proves since
            -- CART-1406, and `r:run()` would be linked by binding before flow is asked)
            'local T = { a = A }',
            'local function use(x)',
            '  count = count + 1',
            '  x:run()',
            '  return T.a',
            'end',
            'use(A); use({ n = 1 })',
            'local r = use({ n = 2 })',
            'return r:run()',
        }, '\n'),
    })
    store.ingest(ts.extract(root))
    local cap = flowtype.CAP
    flowtype.CAP = 2
    local merged = flowtype.solve(store, { open = false, ctx = false })
    local split = flowtype.solve(store, { open = false })
    -- (the instances are keyed on the selecting solve's FLOW, never on the name join's c.to — CART-1715: with every
    -- claim erased the answers are the same)
    local saved = {}
    for i, x in ipairs(store.data.calls) do saved[i] = x.to; x.to = nil end
    local unjoined = flowtype.solve(store, { open = false })
    for i, x in ipairs(store.data.calls) do x.to = saved[i] end
    -- (the BUDGET, CART-1788: a selected function re-walked at every site may not cost more than the tree — scaled to 0
    -- here, `use` is cut and the answer is the one walk's)
    local cut = flowtype.solve(store, { open = false, ctxbudget = 0 })
    flowtype.CAP = cap
    vim.fn.delete(root, 'rf')
    local callrec = require 'cartograph.callrec'
    local c, rc
    for _, x in ipairs(store.data.calls) do
        if callrec.file(x) == 'main.lua' and tostring(callrec.full(x)) == 'x:run' then c = x end
        if callrec.file(x) == 'main.lua' and tostring(callrec.full(x)) == 'r:run' then rc = x end
    end
    ok(c ~= nil, 'the call x:run() is in the graph')
    eq(nil, merged.verdict(c), 'one walk: x saturates, no claim')
    local v = split.verdict(c)
    eq('exact', v and v.kind, 'instances: ' .. vim.inspect(v))
    ok(v and v.targets[1] == 'a.lua::A.run@1', 'A.run, the only receiver with run: ' .. vim.inspect(v))
    ok((split.stats.ctxfns or 0) >= 1, 'use was selected: ' .. tostring(split.stats.ctxfns))
    -- (the instance sees the scopes `use` was defined in: its upvalue A is the module, not a global)
    local rv = split.verdict(rc)
    eq('exact', rv and rv.kind, 'what an instance returns from its upvalue: ' .. vim.inspect(rv))
    eq(vim.inspect(v), vim.inspect(unjoined.verdict(c)), 'no c.to: the same instances')
    eq(vim.inspect(rv), vim.inspect(unjoined.verdict(rc)), 'no c.to: the same return')
    eq(nil, cut.verdict(c), 'over the budget: no instances, the one walk\'s answer')
end)

-- ★ WHAT AN ESCAPED OBJECT HOLDS ESCAPES WITH IT (CART-1643): a call through a tainted callee taints the parameters of
-- every escaped function — but the function is often not what escaped: here a P instance reaches `keep`'s saturated
-- parameter, and `r.go(q)` would read P's method `go` through it, binding q to its o. The instance escaped, its metatable
-- and the metatable's methods did not, so `o:hit()` read exact P:hit (uncapped: P:hit and Q:hit) — and under another
-- schedule it was not (lua/cartograph's ir.lua P:skip_group: exact under desc, saturated under asc)
test('flowtype: a method reached only through an escaped object has partial parameters', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = tree({
        ['main.lua'] = table.concat({
            'local P = {}; P.__index = P',
            'function P:hit() return 1 end',
            'function P.go(o) return o:hit() end',
            'local Q = {}; Q.__index = Q',
            'function Q:hit() return 2 end',
            'function Q.go(o) return 0 end',
            'local function keep(x) return x end',
            'keep(setmetatable({}, P)); keep({}); keep({})',
            'local q = setmetatable({}, Q)',
            'local r = keep(setmetatable({}, P))',
            'r.go(q)',
            'P.go(setmetatable({}, P))',
        }, '\n'),
    })
    store.ingest(ts.extract(root))
    local cap = flowtype.CAP
    flowtype.CAP = 2
    local R = flowtype.solve(store, { open = false })
    flowtype.CAP = cap
    local callrec, atr = require 'cartograph.callrec', require 'cartograph.at'
    local v
    for _, c in ipairs(store.data.calls) do
        if callrec.file(c) == 'main.lua' and c.refused and c.at and atr.sl(c.at) == 2 then v = R.verdict(c) end
    end
    vim.fn.delete(root, 'rf')
    ok(v ~= nil, 'o:hit() is answered')
    eq(true, v and v.partial, 'go may get q, unseen: ' .. vim.inspect(v))
end)

-- ★ DENSE SETS ARE THE SAME SETS (CART-1643): past M.BIG objects a set and its delta become bitsets, moved word by word
-- — the complete solve of arktype went 707 s -> ~186 s with every answer unchanged. Under the default cap no set gets
-- that big, so this solves uncapped with BIG forced down (dense almost everywhere) and up (never), and every answer —
-- probes and Lua verdicts — must be the same
test('flowtype: dense (bitset) sets give exactly the answers hash sets give', function ()
    if not parser_available('typescript') or not parser_available('lua') then skip 'no parsers' end
    local FIX = vim.fn.getcwd() .. '/tests/fixtures/flowsched/ark/schema/shared/'
    local files = {}
    for _, f in ipairs({ 'errors.ts', 'traversal.ts' }) do files['ark/schema/shared/' .. f] = assert(io.open(FIX .. f)):read('a') end
    -- (and a Lua part with fan-in: many tables through one helper)
    local L = { 'local M = {}', 'local function keep(x) return x end', 'local out = {}' }
    for i = 1, 40 do L[#L + 1] = ('out[%d] = keep({ id = %d, run = function () return %d end })'):format(i, i, i) end
    L[#L + 1] = 'for _, x in ipairs(out) do local r = x.run() end'
    L[#L + 1] = 'return M'
    files['lib/many.lua'] = table.concat(L, '\n')
    local root = tree(files)
    store.ingest(ts.extract(root))
    local callrec, atr = require 'cartograph.callrec', require 'cartograph.at'
    local function rows()
        local R = flowtype.solve(store, { open = false })
        local out = {}
        for _, p in ipairs(R.probes) do out[#out + 1] = p.file .. ':' .. p.line .. ':' .. p.col .. ' ' .. p.kind .. ' ' .. table.concat(p.targets, ',') end
        for _, c in ipairs(store.data.calls) do
            local v = R.verdict(c)
            if v and c.at then out[#out + 1] = callrec.file(c) .. ':' .. atr.sl(c.at) .. ' ' .. v.kind .. ' ' .. table.concat(v.targets or {}, ',') end
        end
        table.sort(out)
        return out, R.stats.ports
    end
    local cap, big = flowtype.CAP, flowtype.BIG
    flowtype.CAP = 1e9
    flowtype.BIG = 1e9
    local hashed = rows()
    flowtype.BIG = 2
    local dense = rows()
    flowtype.CAP, flowtype.BIG = cap, big
    vim.fn.delete(root, 'rf')
    ok(#hashed > 10, 'the fixture answers: ' .. #hashed)
    eq(hashed, dense, 'the same answers, dense or not')
end)

-- ★ VALUES FROM OUTSIDE THE TREE (CART-1643): on lua/cartograph most ambiguous calls with nothing at the receiver held
-- values from nvim's API — tree-sitter nodes, strings. The environment profile types them (`vim.split` -> string[]),
-- and a value read out of a container type is its ELEMENT type: `parts[1]` is a string, so `parts[1]:upper()` is the
-- string method, neither in-tree `upper`
test('flowtype: an element read out of a profile-typed container has the element type', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = tree({
        -- (laid out as an nvim plugin: that SHAPE is what composes the nvim profile in)
        ['lua/fx/a.lua'] = 'local A = {}\nfunction A.upper(s) return s end\nreturn A\n',
        ['lua/fx/b.lua'] = 'local B = {}\nfunction B.upper(s) return s end\nreturn B\n',
        ['lua/fx/main.lua'] = 'local parts = vim.split("a,b", ",")\nlocal p = parts[1]\nreturn p:upper()\n',
        ['plugin/fx.lua'] = 'require("fx.main")\n',
    })
    store.ingest(ts.extract(root))
    local R = flowtype.solve(store, { open = false })
    local callrec, atr = require 'cartograph.callrec', require 'cartograph.at'
    local v, refused
    for _, c in ipairs(store.data.calls) do
        if callrec.file(c) == 'lua/fx/main.lua' and c.at and atr.sl(c.at) == 2 then v = R.verdict(c); refused = c.refused end
    end
    vim.fn.delete(root, 'rf')
    if not refused then skip('the extractor already decides p:upper() (profile ' .. tostring(store.data.profile) .. ')') end
    eq('string', v and v.kind, 'parts[1] is a string: ' .. vim.inspect(v) .. ' profile ' .. tostring(store.data.profile))
end)

-- ★ MULTIPLE VALUES (CART-1643): Lua's walker gave every call ONE value and bound a generic for's variables to nothing
-- unless it was pairs / ipairs — so `local ok, parser = pcall(get_string_parser, …)` left parser empty, `return i, c`
-- lost c, and `for _, c in tsutil.inext, node, -1` / `for c in node:iter_children()` (the profile's `fun(): TSNode,
-- string`) left c empty. On lua/cartograph the generic for alone took the empty receivers 1441 -> 975 and the typed
-- verdicts 14 -> 381
test('flowtype: multiple values — pcall, a second return, an iterator in the tree and a typed one', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = tree({
        ['lua/fx/a.lua'] = table.concat({
            'local A = {}; A.__index = A',
            'function A:run() return 1 end',
            'function A:type() return 1 end',
            'local B = {}; B.__index = B',
            'function B:run() return 2 end',
            'function B:type() return 2 end',
            'local function two() return 1, setmetatable({}, A) end',
            'local function inext(t, i) i = i + 1; local v = t[i]; if v then return i, v end end',
            'local function scan(src)',
            '    local ok, x = pcall(function () return setmetatable({}, A) end)',
            '    local r1 = x:run()',
            '    local _, y = two()',
            '    local r2 = y:run()',
            '    for _, z in inext, { setmetatable({}, B) }, 0 do local r3 = z:run() end',
            '    local p = vim.treesitter.get_string_parser(src, "lua")',
            '    local t = p:parse()',
            '    local root = t[1]:root()',
            '    for c in root:iter_children() do local k = c:type() end',
            '    return r1, r2',
            'end',
            'return scan',
        }, '\n'),
        ['plugin/fx.lua'] = 'require("fx.a")\n',
    })
    store.ingest(ts.extract(root))
    local R = flowtype.solve(store, { open = false })
    local callrec, atr = require 'cartograph.callrec', require 'cartograph.at'
    local v = {}
    for _, c in ipairs(store.data.calls) do
        if callrec.file(c) == 'lua/fx/a.lua' and c.refused and c.at then v[atr.sl(c.at) + 1] = R.verdict(c) or false end
    end
    vim.fn.delete(root, 'rf')
    local function one(line, want, what)
        local x = v[line]
        ok(x, what .. ': answered — ' .. vim.inspect(x))
        if want == 'TSNode' then eq('typed', x and x.kind, what); eq('TSNode', x and x.type, what)
        else eq('exact', x and x.kind, what); ok(x and tostring(x.targets[1]):match(want), what .. ': ' .. vim.inspect(x)) end
    end
    one(11, 'A:run', "pcall's second value is the function's first")
    one(13, 'A:run', 'the second return')
    one(14, 'B:run', "an iterator in the tree: inext's second value")
    one(18, 'TSNode', "a typed iterator: iter_children's first value")
end)

-- ★ A REQUIRE THE GRAPH HAS NO IMPORT EDGE FOR (CART-1643): `pcall(require, 'cartograph.algebra.core')` passes require
-- as a VALUE, and cartograph.algebra's whole API comes out of that one call (M.load()). A literal module name now
-- resolves by Lua's path convention (lua/a/b.lua, lua/a/b/init.lua) to a file in the tree: on lua/cartograph exact
-- verdicts 279 -> 387, and the runtime oracle saw 57 more executed exact answers right, 0 wrong
test('flowtype: pcall(require, "m") reaches module m', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = tree({
        ['lua/fx/core.lua'] = 'local M = {}\nfunction M.run() return 1 end\nreturn M\n',
        ['lua/fx/other.lua'] = 'local O = {}\nfunction O.run() return 2 end\nreturn O\n',
        ['lua/fx/main.lua'] = table.concat({
            'local ok, A = pcall(require, "fx.core")',
            -- (through a table FIELD: `return A` of a pcall-required A is a module the extractor proves since CART-1406)
            'local H = { a = A }',
            'local function load() return H.a end',
            'return load().run()',
        }, '\n'),
        ['plugin/fx.lua'] = 'require("fx.main"); require("fx.other")\n',
    })
    store.ingest(ts.extract(root))
    local R = flowtype.solve(store, { open = false })
    local callrec, atr = require 'cartograph.callrec', require 'cartograph.at'
    local v, refused
    for _, c in ipairs(store.data.calls) do
        if callrec.file(c) == 'lua/fx/main.lua' and c.at and atr.sl(c.at) == 3 and (callrec.callee(c) == 'run') then v = R.verdict(c); refused = c.refused end
    end
    vim.fn.delete(root, 'rf')
    if not refused then skip 'the extractor already decides load().run()' end
    eq('exact', v and v.kind, vim.inspect(v))
    ok(v and tostring(v.targets[1]):match('core%.lua::M%.run'), vim.inspect(v and v.targets))
end)

-- ★ AN OBJECT WITHOUT THE MEMBER IS NOT THE RECEIVER (CART-1643): `x:upper()` on a table that has no `upper` raises,
-- so a program past the call held the string there. The exact answer always read a call that way; a string beside
-- such a table read `none` (275 of lua/cartograph's non-empty `none` receivers). A table that holds functions under a
-- key the walk could not name (`t[k] = f`) may have the member: no claim
test('flowtype: a receiver object lacking the member is excluded; one with unnamed function keys is not', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = tree({
        ['lua/fx/a.lua'] = 'local A = {}\nfunction A.upper(s) return s end\nreturn A\n',
        ['lua/fx/b.lua'] = 'local B = {}\nfunction B.upper(s) return s end\nreturn B\n',
        ['lua/fx/main.lua'] = table.concat({
            'local M = {}',
            'function M.pick(c) if c then return "text" end return { n = 1 } end',
            'local x = M.pick(true)',
            'local r1 = x:upper()',
            'local dyn = { n = 2 }',
            'function M.put(k) dyn[k] = function () return 1 end end',
            'function M.pick2(c) if c then return "text" end return dyn end',
            'local y = M.pick2(true)',
            'local r2 = y:upper()',
            'return M',
        }, '\n'),
        ['plugin/fx.lua'] = 'require("fx.main"); require("fx.a"); require("fx.b")\n',
    })
    store.ingest(ts.extract(root))
    local R = flowtype.solve(store, { open = false })
    local callrec, atr = require 'cartograph.callrec', require 'cartograph.at'
    local v, refused = {}, {}
    for _, c in ipairs(store.data.calls) do
        if callrec.file(c) == 'lua/fx/main.lua' and c.at and callrec.callee(c) == 'upper' then
            v[atr.sl(c.at) + 1] = R.verdict(c) or false; refused[atr.sl(c.at) + 1] = c.refused
        end
    end
    vim.fn.delete(root, 'rf')
    if not refused[4] or not refused[9] then skip 'the extractor already decides the upper() calls' end
    eq('string', v[4] and v[4].kind, 'the table has no upper: ' .. vim.inspect(v[4]))
    eq(false, v[9], 'dyn may hold upper under a key the walk cannot name: ' .. vim.inspect(v[9]))
end)

-- (…and an ESCAPED object without the member may have gained it where the solve no longer follows it: the answer
-- that excludes it is partial)
test('flowtype: excluding an escaped receiver object that lacks the member makes the answer partial', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = tree({
        ['lua/fx/a.lua'] = 'local A = {}\nfunction A.upper(s) return s end\nreturn A\n',
        ['lua/fx/b.lua'] = 'local B = {}\nfunction B.upper(s) return s end\nreturn B\n',
        ['lua/fx/main.lua'] = table.concat({
            'local M = {}',
            'local t = { n = 1 }',
            'local function keep(v) return v end',
            'keep(t); keep({ n = 2 }); keep({ n = 3 })',
            'function M.pick(c) if c then return "text" end return t end',
            'local x = M.pick(true)',
            'local r1 = x:upper()',
            'return M',
        }, '\n'),
        ['plugin/fx.lua'] = 'require("fx.main"); require("fx.a"); require("fx.b")\n',
    })
    store.ingest(ts.extract(root))
    local cap = flowtype.CAP
    flowtype.CAP = 2
    local R = flowtype.solve(store, { open = false })
    flowtype.CAP = cap
    local callrec, atr = require 'cartograph.callrec', require 'cartograph.at'
    local v, refused
    for _, c in ipairs(store.data.calls) do
        if callrec.file(c) == 'lua/fx/main.lua' and c.at and atr.sl(c.at) == 6 then v = R.verdict(c); refused = c.refused end
    end
    vim.fn.delete(root, 'rf')
    if not refused then skip 'the extractor already decides x:upper()' end
    eq('string', v and v.kind, vim.inspect(v))
    eq(true, v and v.partial, 't escaped into keep: it may have gained upper unseen — ' .. vim.inspect(v))
end)

-- ★ OPEN REACHES PAST THE EXPORTS (CART-1652): an outside caller can call a method on what an exported function
-- RETURNS — `M.b():go()` runs A:go with a B instance, though the tree itself only ever calls `M.a():go()`. Open, the
-- answer inside A:go is partial; closed (only the tree's own callers), it stays whole
test('flowtype: open — a method reached through an exported return has partial parameters', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = tree({
        ['lua/fx/a.lua'] = table.concat({
            'local M = {}',
            'local A = {}; A.__index = A',
            'function A:hit() return 1 end',
            'function A:go() return self:hit() end',
            'local B = setmetatable({}, { __index = A }); B.__index = B',
            'function B:hit() return 2 end',
            'function M.a() return setmetatable({}, A) end',
            'function M.b() return setmetatable({}, B) end',
            'M.a():go()',
            'return M',
        }, '\n'),
        ['plugin/fx.lua'] = 'require("fx.a")\n',
    })
    store.ingest(ts.extract(root))
    local callrec, atr = require 'cartograph.callrec', require 'cartograph.at'
    local function at3(R)
        for _, c in ipairs(store.data.calls) do
            if callrec.file(c) == 'lua/fx/a.lua' and c.at and atr.sl(c.at) == 3 and c.refused then return R.verdict(c), true end
        end
    end
    local vo, ro = at3(flowtype.solve(store, {}))
    local vc = at3(flowtype.solve(store, { open = false }))
    vim.fn.delete(root, 'rf')
    if not ro then skip 'the extractor already decides self:hit()' end
    eq('exact', vc and vc.kind, 'closed: ' .. vim.inspect(vc))
    eq(nil, vc and vc.partial, 'closed: whole')
    eq(true, vo and vo.partial, 'open: an outside caller may run go with a B — ' .. vim.inspect(vo))
end)

-- ★ A PROFILE FUNCTION AS A VALUE (CART-1643): `pcall(vim.treesitter.get_string_parser, src, lang)` — 65 of
-- lua/cartograph's tree-sitter entry points — passes the function, and a load off the global `vim` held nothing, so no
-- parser, tree or node existed downstream. A dotted reference rooted at a GLOBAL that names a profile signature holds its
-- function type; a local of the root's name is not the profile's
test('flowtype: a profile function passed as a value returns its declared type; a shadowing local does not', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = tree({
        ['lua/fx/a.lua'] = 'local A = {}\nfunction A:root() return self end\nfunction A:parse() return self end\nreturn A\n',
        ['lua/fx/b.lua'] = 'local B = {}\nfunction B:root() return self end\nfunction B:parse() return self end\nreturn B\n',
        ['lua/fx/main.lua'] = table.concat({
            'local M = {}',
            'function M.scan(src)',
            '    local ok, parser = pcall(vim.treesitter.get_string_parser, src, "lua")',
            '    local t = M.first(parser:parse())',
            '    local tree = M.first(t[1])',
            '    return tree:root()',
            'end',
            'function M.first(x) return x end',
            'function M.shadow(src)',
            '    local vim = { treesitter = { get_string_parser = function () return nil end } }',
            '    local ok, parser = pcall(vim.treesitter.get_string_parser, src, "lua")',
            '    return parser:parse()',
            'end',
            'return M',
        }, '\n'),
        ['plugin/fx.lua'] = 'require("fx.main"); require("fx.a"); require("fx.b")\n',
    })
    store.ingest(ts.extract(root))
    local R = flowtype.solve(store, { open = false })
    local callrec, atr = require 'cartograph.callrec', require 'cartograph.at'
    local v, refused = {}, {}
    for _, c in ipairs(store.data.calls) do
        if callrec.file(c) == 'lua/fx/main.lua' and c.at and (callrec.callee(c) == 'root' or atr.sl(c.at) + 1 == 12) then
            v[atr.sl(c.at) + 1] = R.verdict(c) or false; refused[atr.sl(c.at) + 1] = c.refused
        end
    end
    vim.fn.delete(root, 'rf')
    if not refused[6] then skip 'the extractor already decides tree:root()' end
    eq('typed', v[6] and v[6].kind, 'tree holds what parse() returned: ' .. vim.inspect(v[6]))
    if not refused[12] then skip 'the extractor already decides parser:parse()' end
    ok(not (v[12] and v[12].kind == 'typed'), 'the local vim is not the profile: ' .. vim.inspect(v[12]))
end)

-- ★ PER-LOOP INSTANCES OF A SMALL CLOSED ITERATOR (CART-1643): a generic for binds its iterator to an instance of its
-- own when the function is small and CLOSED (every name it reads is its own or a global, nothing nested) — so one loop's
-- values do not pour into another's. tsutil.inext took every loop's node and saturated; with instances, lua/cartograph's
-- executed WHOLE typed answers went 47 -> 126 right (runtime oracle). An iterator that reads an UPVALUE is shared
test('flowtype: a closed iterator is instantiated per loop; one reading an upvalue is shared', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = tree({
        ['lua/fx/a.lua'] = table.concat({
            'local A = {}; A.__index = A',
            'function A:run() return 1 end',
            'local B = {}; B.__index = B',
            'function B:run() return 2 end',
            'local function inext(t, i) i = i + 1; local v = t[i]; if v then return i, v end end',
            'local shift = 1',
            'local function onext(t, i) i = i + shift; local v = t[i]; if v then return i, v end end',
            'local function vals(s) s.i = s.i + 1; return s.list[s.i] end',
            'local function nnext(t, i) local function step(j) return j + 1 end; i = step(i); local v = t[i]; if v then return i, v end end',
            'local M = {}',
            'function M.more()',
            '    for a in vals, { list = { setmetatable({}, A) }, i = 0 } do a:run() end',
            '    for b in vals, { list = { setmetatable({}, B) }, i = 0 } do b:run() end',
            '    for _, c in nnext, { setmetatable({}, A) }, 0 do c:run() end',
            '    for _, d in nnext, { setmetatable({}, B) }, 0 do d:run() end',
            'end',
            'function M.go()',
            '    for _, x in inext, { setmetatable({}, A) }, 0 do x:run() end',
            '    for _, y in inext, { setmetatable({}, B) }, 0 do y:run() end',
            '    for _, z in onext, { setmetatable({}, A) }, 0 do z:run() end',
            '    for _, w in onext, { setmetatable({}, B) }, 0 do w:run() end',
            'end',
            'return M',
        }, '\n'),
        ['plugin/fx.lua'] = 'require("fx.a")\n',
    })
    store.ingest(ts.extract(root))
    local R = flowtype.solve(store, { open = false })
    local callrec, atr = require 'cartograph.callrec', require 'cartograph.at'
    local v = {}
    for _, c in ipairs(store.data.calls) do
        if callrec.file(c) == 'lua/fx/a.lua' and c.refused and c.at then v[atr.sl(c.at) + 1] = R.verdict(c) or false end
    end
    vim.fn.delete(root, 'rf')
    ok(v[18] and v[18].kind == 'exact' and tostring(v[18].targets[1]):match('A:run'), 'inext loop 1: A only — ' .. vim.inspect(v[18]))
    ok(v[19] and v[19].kind == 'exact' and tostring(v[19].targets[1]):match('B:run'), 'inext loop 2: B only — ' .. vim.inspect(v[19]))
    ok(not (v[20] and v[20].kind == 'exact'), 'onext reads `shift`: shared, both loops hold A and B — ' .. vim.inspect(v[20]))
    ok(v[12] and v[12].kind == 'exact' and tostring(v[12].targets[1]):match('A:run'), 'vals, its FIRST value: A only — ' .. vim.inspect(v[12]))
    ok(v[13] and v[13].kind == 'exact' and tostring(v[13].targets[1]):match('B:run'), 'vals loop 2: B only — ' .. vim.inspect(v[13]))
    ok(not (v[14] and v[14].kind == 'exact'), 'nnext holds a function of its own: shared — ' .. vim.inspect(v[14]))
end)

-- the walker looks its tree up by the PARSE VIEW, the key the extractor stored it under: keyed by the raw text, a file
-- that mentions `global` (the view renames it, TSGAP-0012) missed the shared tree and was parsed a second time
test('flowtype: a file that mentions `global` reuses the extractor\'s tree — no second parse', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = tree({ ['g.lua'] = 'local global = { a = 1 }\nlocal function get() return global.a end\nreturn get\n' })
    store.ingest(ts.extract(root))
    local pcache = require 'cartograph.parsecache'
    local m0 = pcache.stats.misses
    flowtype.solve(store, {})
    vim.fn.delete(root, 'rf')
    eq(0, pcache.stats.misses - m0, 'the walker parsed nothing of its own')
end)

-- an ABSENT child list — a bare `return`, `local x` with no value — is walked through EMPTY_NODE, the stand-in for
-- "no node": it must answer every iterator the walker uses (inamed asks named_child; its absence crashed the solve
-- on the 428-file corpus while the suite passed)
test('flowtype: a bare return and a valueless local walk an absent child list without crashing', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = tree({ ['e.lua'] = 'local function f() local x; return end\nlocal function g() return f() end\nreturn g\n' })
    store.ingest(ts.extract(root))
    local ok_, err = pcall(flowtype.solve, store, {})
    vim.fn.delete(root, 'rf')
    ok(ok_, tostring(err))
end)

-- (CART-1737: a PROGRAM is the files that share one globals table and string library — one for the whole tree unless
-- config says otherwise; the derived require closures are only CANDIDATES the explainer shows)
-- (an INSTANCE walked mid-file leaves the caller's environment as it was: walk_file sets a file's environment and never
-- restored it, so a call-site instance of a function from ANOTHER program's file left the rest of the caller reading
-- that program's globals — CART-1785, found through a host model's instance)
test('flowtype: a call-site instance of another program\'s function leaves the caller in its own environment', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = tree({
        ['a.lua'] = 'local A = {}\nfunction A.run(self) return 1 end\nreturn A\n',
        ['b.lua'] = 'local B = {}\nfunction B.run(self) return 2 end\nreturn B\n',
        ['helper.lua'] = 'local M = {}\nfunction M.id(x) return x end\nreturn M\n',
        ['w/caller.lua'] = 'local A = require "a"\nlocal H = require "helper"\nwobj = setmetatable({}, { __index = A })\nlocal _ = H.id(1)\nlocal o = wobj\nreturn o:run()\n',
        ['r/other.lua'] = 'local B = require "b"\nlocal _ = setmetatable({}, { __index = B }):run()\n',
    })
    store.ingest(ts.extract(root))
    local callrec = require 'cartograph.callrec'
    local c
    for _, x in ipairs(store.data.calls) do if tostring(callrec.full(x)) == 'o:run' then c = x end end
    local cfg = require 'cartograph.config'
    local saved = cfg.scoped
    cfg.scoped = { [root .. '/w'] = { program = 'per-file' } }
    store.generation = store.generation + 1
    local R = flowtype.solve(store, { open = false, exp = 'callsite' })
    cfg.scoped = saved
    vim.fn.delete(root, 'rf')
    local v = R.verdict(c)
    ok(R.stats.instances and R.stats.instances > 0, 'the helper was instanced at the call: ' .. tostring(R.stats.instances))
    eq('a.lua::A.run@1', v and v.targets and v.targets[1], 'after the instance the caller reads its OWN program\'s wobj: ' .. vim.inspect(v))
end)

test('flowtype: programs — one environment by default; a config split hides one program\'s globals from another', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = tree({
        ['a.lua'] = 'local A = {}\nfunction A.run(self) return 1 end\nreturn A\n',
        ['b.lua'] = 'local B = {}\nfunction B.run(self) return 2 end\nreturn B\n',
        ['w/writer.lua'] = 'local A = require "a"\nshared_obj = setmetatable({}, { __index = A })\nstring.objx = setmetatable({}, { __index = A })\n',
        ['r/reader.lua'] = 'local B = require "b"\nlocal o = shared_obj\nlocal k = ("OBJ"):lower() .. "x"\nlocal q = ("q")[k]\nreturn o:run(), q:run()\n',
    })
    store.ingest(ts.extract(root))
    local callrec = require 'cartograph.callrec'
    local c
    local cq
    for _, x in ipairs(store.data.calls) do if tostring(callrec.full(x)) == 'o:run' then c = x end; if tostring(callrec.full(x)) == 'q:run' then cq = x end end
    local programs = require 'cartograph.programs'
    local cfg = require 'cartograph.config'
    local saved = cfg.scoped
    local R1 = flowtype.solve(store, { open = false })
    local v1, q1 = R1.verdict(c), R1.verdict(cq)
    local e1 = programs.explain(store)
    cfg.scoped = { [root .. '/w'] = { program = 'per-file' } }
    store.generation = store.generation + 1 -- (programs.of is memoized per graph generation)
    local R2 = flowtype.solve(store, { open = false })
    local v2, q2 = R2.verdict(c), R2.verdict(cq)
    local p2 = programs.of(store)
    cfg.scoped = saved
    vim.fn.delete(root, 'rf')
    eq('a.lua::A.run@1', v1 and v1.targets and v1.targets[1], 'one program: the reader sees the writer\'s global — ' .. vim.inspect(v1))
    ok(table.concat(e1, '\n'):find('CANDIDATES, not applied', 1, true), 'the derived closures are candidates only: ' .. table.concat(e1, ' | '))
    eq('w/writer.lua', p2.env['w/writer.lua'], 'per-file: the writer is a program of its own')
    eq('default', p2.env['r/reader.lua'], 'the reader stays in the default program')
    ok(not (v2 and v2.kind == 'exact'), 'split: shared_obj is the writer program\'s — the reader holds nothing of it: ' .. vim.inspect(v2))
    -- (and its STRING LIBRARY: `("q")[k]` reads the reader's own — walked before the writer's program existed, so the
    -- solve must read the default program's, not the last walked file's)
    eq('a.lua::A.run@1', q1 and q1.targets and q1.targets[1], 'one program: string.objx is the reader\'s too — ' .. vim.inspect(q1))
    ok(not (q2 and q2.kind == 'exact'), 'split: the writer\'s string.objx is not in the reader\'s library: ' .. vim.inspect(q2))
end)

-- (CART-1715 step 1, cartograph.flowlinks: a Lua call no BINDING links takes its link from flow. byexample.lua's
-- `site.where()` was name-joined to mix.lua's cx.where; flow knows the table holds byexample's own `where`)
test('flowlinks: a wrong name-joined link becomes flow\'s target; a set is refused with flow\'s candidates; the edges follow', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = tree({
        ['a.lua'] = 'local cx = {}\nfunction cx.where() return 1 end\nfunction cx.pick() return 1 end\nreturn cx\n',
        ['b.lua'] = table.concat({
            'local function p1() return 3 end',
            'local function p2() return 4 end',
            'local site = { where = function () return 2 end }',
            'local alt = { pick = (#arg > 0) and p1 or p2 }',
            'return site.where(), alt.pick()',
        }, '\n') .. '\n',
    })
    store.ingest(ts.extract(root))
    local function call(name) for _, c in ipairs(store.data.calls) do if c.file == 'b.lua' and (c.full or c.callee) == name then return c end end end
    local w0, p0 = call('site.where'), call('alt.pick')
    eq('a.lua::cx.where@1', w0.to, 'the name join: the only `where` with that tail')
    eq(true, w0.inferred, '… inferred')
    local st = require('cartograph.flowlinks').apply(store)
    vim.fn.delete(root, 'rf')
    local w, p = call('site.where'), call('alt.pick')
    eq('b.lua::where@2', w.to, 'flow: the table holds b.lua\'s own where — ' .. vim.inspect(st))
    eq(nil, w.inferred, 'one function, whole: confirmed')
    eq('flow', w.prov)
    eq(nil, p.to, 'two functions reach alt.pick: no link …')
    eq('flow-set', p.refused and p.refused.rule)
    eq({ 'b.lua::p1@0', 'b.lua::p2@1' }, p.refused.cands, '… refused with flow\'s candidates')
    local edges = {}
    for _, e in ipairs(store.data.edges) do if e.kind == 'ref' then edges[e.to] = true end end
    ok(edges['b.lua::where@2'], 'the new edge')
    ok(not edges['a.lua::cx.where@1'], 'the name join\'s edge is gone')
    ok(not edges['a.lua::cx.pick@2'], 'and the pick guess\'s')
end)

-- (CART-1715: the SELF SEED, opts.selfseed — flowlinks. WoW w2's 11,375 name-only `self:m()` sit in methods only the
-- HOST calls; `function T:m` declares self as T or an object prototyped by T)
test('flowtype selfseed: a host-called method\'s self is an instance of T — hedged, never T itself, only where self is empty', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = tree({
        ['a.lua'] = table.concat({
            'local addon = {}',
            'function addon:OnEnable() return self:Setup() end', -- 1: no caller in the tree
            'function addon:Setup() return 1 end',
            'local Base = {}',
            'Base.__index = Base',
            'function Base:run() return self:step() end', -- 5: a subclass overrides step
            'function Base:step() return 1 end',
            'local Sub = setmetatable({}, { __index = Base })',
            'function Sub:step() return 2 end',
            'local Called = {}',
            'function Called:go() return self:there() end', -- 10: called below — no seed
            'function Called:there() return 2 end',
            'Called:go()',
            'local Lib = {}',
            'function Lib:a() return 1 end',
            'function Lib:embed(k) self[k] = function () end end', -- 15: a write through self
            'local x = Lib.a()', -- 16: stays Lib:a alone
            'local lib = Factory:NewLibrary("x")', -- 17: T from a call the solve does not follow
            'function lib:Open() return self:Close() end',
            'function lib:Close() return 1 end',
            'return addon, x',
        }, '\n') .. '\n',
    })
    store.ingest(ts.extract(root))
    local function at(line, name) for _, c in ipairs(store.data.calls) do if c.line == line and (c.full or c.callee) == name then return c end end end
    local function callee(R, line, name) local fns, how = R.callee_of(at(line, name)); return (fns and table.concat(fns, ',') or '') .. ' ' .. tostring(how) end
    local R0 = flowtype.solve(store, { open = false, ctx = false, allcallees = true })
    local R = flowtype.solve(store, { open = false, ctx = false, allcallees = true, selfseed = true })
    eq(' whole', callee(R0, 1, 'self:Setup'), 'off: no caller, an empty self')
    eq('a.lua::addon:Setup@2 partial', callee(R, 1, 'self:Setup'), 'seeded: Setup, hedged')
    eq('a.lua::Base:step@6,a.lua::Sub:step@8 partial', callee(R, 5, 'self:step'), 'a subclass instance may be self: both steps')
    eq('a.lua::Called:there@11 whole', callee(R, 10, 'self:there'), 'a method the tree calls is not seeded: still whole')
    -- (one target: the write landed on the instance, not on Lib — seeding Lib itself made it a set. Hedged: Lib may be
    -- the self the host hands in, and a store through a hedged base taints what it may write)
    eq('a.lua::Lib:a@14 partial', callee(R, 16, 'Lib.a'), 'a write through self adds nothing to Lib')
    eq('a.lua::Lib:a@14 whole', callee(R0, 16, 'Lib.a'), 'off: whole')
    eq('a.lua::lib:Close@19 partial', callee(R, 18, 'self:Close'), 'an empty T gets a stand-in table: its methods meet')
    eq(1, R.selfseed.standin, vim.inspect(R.selfseed))
    local st = require('cartograph.flowlinks').apply(store)
    vim.fn.delete(root, 'rf')
    local c = at(1, 'self:Setup')
    eq('a.lua::addon:Setup@2', c.to, 'flowlinks: the link — ' .. vim.inspect(st))
    eq(true, c.inferred, '… hedged')
end)

-- (CART-1715: a named load off the globals TABLE is a global read — strict, as the identifier read is; non-strict it read
-- every dynamic-key `_G[k] = v` in the tree: AceHook's `_G[method] = uid` reached every `_G.LibStub`-shaped read)
test('flowtype: a named load off _G is strict — a dynamic-key write into _G does not reach it', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = tree({
        ['s.lua'] = 'Stub = {}\nfunction Stub.get() return 1 end\n',
        ['h.lua'] = 'local G = _G\nlocal function hook(name, v) G[name] = v end\nhook(arg[1], { get = function () return 2 end })\n',
        ['a.lua'] = 'local G = _G\nlocal x = G.Stub.get()\nreturn x\n',
    })
    store.ingest(ts.extract(root))
    local function at(file, line, name) for _, c in ipairs(store.data.calls) do if c.file == file and c.line == line and (c.full or c.callee) == name then return c end end end
    local R = flowtype.solve(store, { open = false, ctx = false, allcallees = true })
    vim.fn.delete(root, 'rf')
    eq({ 's.lua::Stub.get@1' }, (R.callee_of(at('a.lua', 1, 'G.Stub.get'))), 'G.Stub is the global Stub alone, not the hook\'s table')
end)

-- (CART-1729, opts.litkeys: a call passing LITERALS at a small closed function's key parameters binds to one instance per
-- value — LibStub's `self.libs[major]`, flowpath FLOW-01's value-keyed instances — and a constant local is its string)
test('flowtype litkeys: value-keyed instances separate a registry by its literal keys; anything else binds the original', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = tree({
        ['stub.lua'] = table.concat({
            'local MAJOR = "Stub"',
            'local Stub = _G[MAJOR] or { libs = {} }',
            '_G[MAJOR] = Stub',
            'function Stub:New(major) self.libs[major] = self.libs[major] or {}; return self.libs[major] end',
            'function Stub:Get(major) return self.libs[major] end',
            'function Stub:Rec(major, n) if n then return self:Rec(major, nil) end return self.libs[major] end',
            'setmetatable(Stub, { __call = Stub.Get })',
            'REG = { A = function () return 3 end }',
            'function Look(k, n) if n then return Look(k, nil) end return REG[k] end', -- a GLOBAL: bound while walked
        }, '\n') .. '\n',
        ['a.lua'] = table.concat({
            'local A = Stub:New("A"); function A.hello() return 1 end',
            'local BN = "B"',
            'local B = Stub:New(BN); function B.hello() return 2 end',
            'local x = Stub("A").hello()', -- 3
            'local y = Stub("B").hello()', -- 4
            'local z = Stub(arg[1]).hello()', -- 5
            'local w = Stub:Rec("A", 1).hello()', -- 6
            'local q = Look("A", 1)()', -- 7
        }, '\n') .. '\n',
        ['r.lua'] = table.concat({
            'local T = { t = {} }',
            'function T:get(k) k = k .. "" return self.t[k] end',
            'T.t.a = function () return 1 end',
            'T.t.b = function () return 2 end',
            'local f = T:get("a")',
            'local v = f()', -- 5
        }, '\n') .. '\n',
    })
    store.ingest(ts.extract(root))
    local function at(file, line, tail) for _, c in ipairs(store.data.calls) do if c.file == file and c.line == line and tostring(c.full or c.callee):sub(-#tail) == tail then return c end end end
    local function callee(R, file, line, tail)
        local c = at(file, line, tail)
        local fns = c and R.callee_of(c) or {}
        return table.concat(fns, ',')
    end
    local R0 = flowtype.solve(store, { open = false, ctx = false, allcallees = true })
    local R = flowtype.solve(store, { open = false, ctx = false, allcallees = true, litkeys = true })
    vim.fn.delete(root, 'rf')
    eq('', callee(R0, 'a.lua', 3, 'hello'), 'off: `_G[MAJOR]` is a dynamic write, no global Stub')
    eq('a.lua::A.hello@0', callee(R, 'a.lua', 3, 'hello'), 'Stub("A") is library A alone')
    eq('a.lua::B.hello@2', callee(R, 'a.lua', 4, 'hello'), 'Stub("B") — B registered through a constant local')
    eq('a.lua::A.hello@0,a.lua::B.hello@2', callee(R, 'a.lua', 5, 'hello'), 'a computed name binds the original: every library')
    ok(callee(R, 'a.lua', 6, 'hello'):find('A.hello', 1, true), 'a recursive call binds the original: no endless instance')
    ok(R.stats.vinstances < 50, 'a recursive call to a function bound while its instance is walked: no endless instance')
    eq('r.lua::T.t.a@2,r.lua::T.t.b@3', callee(R, 'r.lua', 5, 'f'), 'k is reassigned in its file: no instance, every entry')
    ok(R.stats.vinstances >= 4, 'instances: ' .. tostring(R.stats.vinstances))
end)

-- (CART-1742: all saturated ports as ONE top node is an optimisation, never a change — with it and without it the
-- answers are the same, on a fixture whose ports saturate)
test('flowtype: one top node for every saturated port moves no answer', function ()
    if not parser_available('typescript') then skip 'no typescript parser' end
    local FIX = vim.fn.getcwd() .. '/tests/fixtures/flowsched/ark/schema/shared/'
    local files = {}
    for _, f in ipairs({ 'errors.ts', 'traversal.ts' }) do files['ark/schema/shared/' .. f] = assert(io.open(FIX .. f)):read('a') end
    local root = tree(files)
    store.ingest(ts.extract(root))
    local cap = flowtype.CAP
    flowtype.CAP = 8
    local function rows(top1)
        local R = flowtype.solve(store, { open = false, top1 = top1 })
        local out = {}
        for _, p in ipairs(R.probes) do out[#out + 1] = p.file .. ':' .. p.line .. ':' .. p.col .. ' ' .. p.kind .. ' ' .. table.concat(p.targets, ',') .. (p.partial and '~' or '') end
        table.sort(out)
        return out, R.stats
    end
    local a = rows(false)
    local b = rows(nil)
    flowtype.CAP = cap
    vim.fn.delete(root, 'rf')
    ok(#a > 5, 'answers: ' .. #a)
    eq(a, b, 'the same answers')
end)

-- (CART-1836: a dynamic `o[k]` walk into ⊤ over an object whose key set a completed ⊤ walk already fed is skipped — an
-- optimisation, never a change: twelve objects share a prototype P, each `oI[K]` saturates its destination on oI's own
-- five fields and then walks P into ⊤; every walk of P after the first is a skip, and the solution is the same without it)
test('flowtype: a dynamic walk into a saturated destination over an already-fed object is skipped, the solution unchanged (CART-1836)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local src = { 'local A, B = {}, {}', 'function A:go() return 1 end', 'function B:go() return 2 end',
        'local P = { x = function () end, y = A, z = {} }', 'local mt = { __index = P }', 'local K = UNKNOWN_KEY' }
    for i = 1, 12 do
        src[#src + 1] = ('local o%d = setmetatable({ a = {}, b = {}, c = {}, d = {}, e = B }, mt)'):format(i)
        src[#src + 1] = ('local v%d = o%d[K]'):format(i, i)
        src[#src + 1] = ('v%d:go(); o%d.y:go(); o%d.e:go()'):format(i, i, i)
    end
    -- (P gains a key DURING the solve, after walks of it: a later walk is no skip — its new field's objects arrive)
    src[#src + 1] = 'local function put(t, v) t.w = v end'
    src[#src + 1] = 'put(o12[K], { go = function () return 3 end })'
    src[#src + 1] = 'put(P, function () end)'
    src[#src + 1] = 'local L = P.w; L:go()'
    src[#src + 1] = 'return P, A, B'
    local root = tree({ ['m.lua'] = table.concat(src, '\n') .. '\n' })
    store.ingest(ts.extract(root))
    local cap = flowtype.CAP
    flowtype.CAP = 4
    local function solution(fedk)
        local R = flowtype.solve(store, { open = false, ctx = false, fedk = fedk, exp = 'expose' })
        local I, out = R.internals, {}
        for p = 1, I.NW do
            local os = {}
            if not I.top[p] then for o in I.each(p) do os[#os + 1] = tostring(I.obinfo[o]) end end
            table.sort(os)
            out[#out + 1] = p .. (I.top[p] and ' T' or '') .. (I.tainted[p] and ' ~' or '') .. ' ' .. table.concat(os, ',')
        end
        local esc = {}
        for o in pairs(I.escaped) do esc[#esc + 1] = tostring(I.obinfo[o]) end
        table.sort(esc)
        out[#out + 1] = 'escaped ' .. table.concat(esc, ',')
        for _, pr in ipairs(R.probes) do out[#out + 1] = pr.line .. ':' .. pr.col .. ' ' .. pr.kind .. ' ' .. table.concat(pr.targets, ',') .. (pr.partial and '~' or '') end
        return out, R.stats
    end
    local a, sa = solution(false)
    local b, sb = solution(nil)
    flowtype.CAP = cap
    vim.fn.delete(root, 'rf')
    eq(0, sa.fedk_skips, 'opts.fedk = false: every walk runs')
    ok(sb.fedk_skips >= 10, 'the walks of P after the first are skipped: ' .. sb.fedk_skips)
    ok(sb.probes >= 30, 'the probes: ' .. sb.probes)
    eq(a, b, 'the same ports, objects, tops, taint, escapes and answers')
end)

-- (CART-1834: LuaJIT seeds its string hash PER PROCESS, so `pairs` over field names runs in a different order in every
-- run. Where that order decides something — which port a field gets (ports are numbered as they are made), which carrier
-- an escape is recorded through — the solve walks the names SORTED, and two runs give the same dump)
test('flowtype: field names are walked in one order — a keyed copy makes the target\'s fields sorted, an escape is carried by the first field (CART-1834)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local names = { 'kilo', 'alpha', 'juliet', 'bravo', 'india', 'charlie', 'hotel', 'delta', 'golf', 'echo', 'foxtrot', 'lima' }
    local src = { 'local X = {}' }
    local hub = {}
    for i, n in ipairs(names) do
        src[#src + 1] = ('local C%d = { x = X }'):format(i)
        hub[#hub + 1] = ('%s = C%d'):format(n, i)
    end
    src[#src + 1] = 'local E = { ' .. table.concat(hub, ', ') .. ' }'
    src[#src + 1] = 'local T = {}'
    src[#src + 1] = 'for k in pairs(E) do T[k] = E[k] end' -- (a KEYED COPY, CART-1726)
    src[#src + 1] = 'local function sink(x) return x end'
    src[#src + 1] = 'sink(E)'
    for _ = 1, 70 do src[#src + 1] = 'sink({})' end -- (past CAP: sink's parameter saturates and E escapes)
    src[#src + 1] = 'return T'
    local root = tree({ ['m.lua'] = table.concat(src, '\n') .. '\n' })
    store.ingest(ts.extract(root))
    local R = flowtype.of(store, { open = false, explain = true, keepsat = true })
    local T = R.object('tbl:m.lua:' .. (#names + 2) .. ':10')
    ok(T, 'the copy target T')
    local sortedn = vim.deepcopy(names); table.sort(sortedn)
    local ports = {}
    for _, n in ipairs(sortedn) do ports[#ports + 1] = R.field_port(T, n) or -1 end
    local asc = vim.deepcopy(ports); table.sort(asc)
    ok(ports[1] > 0, 'the copy made T\'s fields: ' .. vim.inspect(ports))
    eq(asc, ports, 'T\'s field ports are made in name order')
    -- (X escapes with E's fields' objects: the carrier recorded is the one under the FIRST name, alpha = C2)
    local path = R.escape_of(R.object('tbl:m.lua:0:10'))
    local s = table.concat(path, ' | ')
    ok(s:find('m.lua:2:', 1, true) and not s:find('m.lua:1:', 1, true), 'carried through alpha\'s table (line 3): ' .. s)
    vim.fn.delete(root, 'rf')
end)

-- (GE's metatable slot, the default since CART-1837 (experiment no-ge-meta: the plain reading) — _G takes a metatable
-- only through a target that holds nothing else. On WoW w3 a debug printer's `pcall(t[k], t)` called AceDB's ResetDB with _G among t's values, initdb set dbmt on
-- it, and every undefined global read then called dbmt's __index)
test('flowtype: GE\'s metatable slot (no-ge-meta off): a setmetatable target that also holds other tables gives _G no metatable; an exact _G target does', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = tree({
        ['a.lua'] = table.concat({
            'local mt = { __index = function (t, k) return k end }',
            'local function set(x) setmetatable(x, mt) end',
            'set({})',
            'set(_G)',
            'local mt2 = { __index = function (t, k) return 2 end }',
            'local function only(g) setmetatable(g, mt2) end',
            'only(_G)',
            'return set, only' }, '\n') .. '\n',
    })
    store.ingest(ts.extract(root))
    local function g_protos(exp)
        local R = flowtype.solve(store, { open = false, ctx = false, exp = exp })
        local I, G = R.internals, nil
        for o, n in pairs(I.obinfo) do if n == '_G' then G = o end end
        local out = {}
        for c in pairs(I.protos[G] or {}) do out[#out + 1] = tostring(I.obinfo[c]) end
        table.sort(out)
        return table.concat(out, ' ')
    end
    local stock, ge = g_protos('expose,no-ge-meta'), g_protos('expose')
    vim.fn.delete(root, 'rf')
    ok(stock:find('@0', 1, true) and stock:find('@4', 1, true), 'no-ge-meta: _G has both __index functions as prototypes: ' .. stock)
    ok(not ge:find('@0', 1, true), 'default: set\'s target held {} too, so _G takes no mt: ' .. ge)
    ok(ge:find('@4', 1, true), 'default: only\'s target held exactly _G, so it does: ' .. ge)
end)

-- (CART-1838: a FUNCTION takes no metatable — setmetatable raises on one, the dump's clause function-no-metatable — so
-- a setmetatable target that may hold a function links its __index to the tables only; debug.setmetatable may set one)
test('flowtype: a setmetatable target holding a function gives the function no prototype; debug.setmetatable does (CART-1838)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    -- (two trees: debug.setmetatable on a function sets the metatable of EVERY function, CART-1957 — in one tree it
    -- would give f the prototype too, which is Lua's semantics)
    local function solve(lines)
        local root = tree({ ['a.lua'] = table.concat(lines, '\n') .. '\n' })
        store.ingest(ts.extract(root))
        local R = flowtype.solve(store, { open = false, ctx = false, exp = 'expose' })
        vim.fn.delete(root, 'rf')
        local I = R.internals
        local function obj(pat) for o, n in pairs(I.obinfo) do if tostring(n):find(pat) then return o end end end
        return I, obj
    end
    local HEAD = { 'local idx = { m = function () return 1 end }', 'local mt = { __index = idx }',
        'local function set(x) setmetatable(x, mt) end', 'local t = {}', 'local function f() end', 'set(t)', 'set(f)' }
    local plain = vim.list_extend(vim.deepcopy(HEAD), { 'return t, f' })
    local I, obj = solve(plain)
    local idx, t, f = obj('^tbl:a.lua:0:'), obj('^tbl:a.lua:3:'), obj('::f@4$')
    ok(idx and t and f, 'objects found')
    ok(I.protos[t] and I.protos[t][idx], 'the table takes __index')
    ok(not (I.protos[f] and I.protos[f][idx]), 'the function set reached does not')
    local dbg = vim.list_extend(vim.deepcopy(HEAD), { 'local function g() end', 'debug.setmetatable(g, mt)', 'return t, f, g' })
    I, obj = solve(dbg)
    idx, f = obj('^tbl:a.lua:0:'), obj('::f@4$')
    local g = obj('::g@7$')
    ok(g and I.protos[g] and I.protos[g][idx], 'debug.setmetatable\'s function does')
    ok(I.protos[f] and I.protos[f][idx], 'and so does every other function: the type\'s metatable (CART-1957)')
end)

-- (CART-1838 (experiment no-getfenv0: the plain union): getfenv(0) is the thread's environment — not every environment a setfenv set. MySales
-- on WoW w3 read `getfenv(0)` after `setfenv(1, MS)` elsewhere: every function MS held became an __index of MS's objects)
test('flowtype: getfenv(0) holds the globals table, not what setfenv(1, ...) set; setfenv(0, ...) does reach it (CART-1838)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local function held(lines, exp)
        local root = tree({ ['a.lua'] = table.concat(lines, '\n') .. '\n' })
        store.ingest(ts.extract(root))
        local R = flowtype.solve(store, { open = false, ctx = false, exp = exp })
        vim.fn.delete(root, 'rf')
        local callrec = require 'cartograph.callrec'
        local I, recv = R.internals, {}
        for _, pr in pairs(I.probes) do
            if callrec.full(pr.c) == 'G.hub' then for o in I.each(pr.recv) do recv[tostring(I.obinfo[o])] = true end end
        end
        for _, c in ipairs(store.data.calls) do
            if callrec.full(c) == 'G.hub' then return (R.verdict(c) or { kind = 'none' }).kind, recv end
        end
    end
    local one = { 'local M = { hub = function () return 1 end }',
        'local N = { hub = function () return 2 end }', -- (a second hub: the name join is ambiguous, so the call has a verdict)
        'local function f() setfenv(1, M) end',
        'local G = getfenv(0)', 'G.hub()', 'return f, N' }
    eq('exact', held(one, 'expose,no-getfenv0'), 'no-getfenv0: getfenv returns every environment set — M among them')
    ok(held(one, 'expose') ~= 'exact', 'default: getfenv(0) is _G alone, which has no hub')
    local zero = { 'local M = { hub = function () return 1 end }',
        'local N = { hub = function () return 2 end }', -- (a second hub: the name join is ambiguous, so the call has a verdict)
        'local function f() setfenv(0, M) end',
        'local G = getfenv(0)', 'G.hub()', 'return f, N' }
    -- (level 0 also makes M a prototype of _G — the walk's deeper-level reading — so the lookup alone would pass: the
    -- receiver must hold M itself, as getfenv(0) returns it)
    local k, recv = held(zero, 'expose')
    eq('exact', k, 'default: a setfenv at level 0 sets the thread\'s environment')
    ok(recv['tbl:a.lua:0:10'], 'getfenv(0) holds M itself: ' .. vim.inspect(recv))
end)

-- (CART-1784, open mode: O2 taints a prototype's DATA field the outside may write — but `M.mk_b` reads M's OWN member, a
-- function C1 says the outside does not replace, so the lookup never reaches P.mk_b. A reader of P itself keeps it)
test('flowtype open mode: a prototype field read only through a child\'s function member is not tainted by O2 (CART-1784)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = tree({ ['lua/m/init.lua'] = table.concat({
        'local A, B = {}, {}',
        'function A.m(self) return "A" end',
        'function B.m(self) return "B" end',
        'local P = {}',
        'function P.one() end',
        'local M = setmetatable({}, { __index = P })',
        'M.one = setmetatable({}, { __index = A })',
        'function M.mk_b() return setmetatable({}, { __index = B }) end',
        'function M.run() return M[("oth"):lower() .. "er"]:m() end',
        'local w = M.mk_b(); w:m()',
        'P.cfg = setmetatable({}, { __index = A })',
        'local z = P.cfg; z:m()',
        -- (the same shape, but P2.mk_b is ALSO read on P2 itself: the outside's write reaches that reader, and the
        -- taint of the one cell reaches every reader of it — w2 stays partial)
        'local P2 = {}',
        'local M2 = setmetatable({}, { __index = P2 })',
        'function M2.mk_b() return setmetatable({}, { __index = B }) end',
        'M.two = M2',
        'local raw = P2.mk_b',
        'local w2 = M2.mk_b(); w2:m()',
        'return M' }, '\n') .. '\n' })
    store.ingest(ts.extract(root))
    local R = flowtype.solve(store, { ctx = false })
    vim.fn.delete(root, 'rf')
    local callrec = require 'cartograph.callrec'
    local by = {}
    for _, c in ipairs(store.data.calls) do
        local full = callrec.full(c)
        if full == 'w:m' or full == 'z:m' or full == 'w2:m' then by[full] = R.verdict(c) or { kind = 'none' } end
    end
    local w = by['w:m']
    ok(w, 'the call w:m(): ' .. vim.inspect(by))
    eq('exact', w.kind, vim.inspect(w))
    ok(not w.partial, 'M.mk_b reads M\'s own function: P.mk_b\'s taint does not reach it — ' .. vim.inspect(w))
    local z = by['z:m']
    ok(z and z.kind == 'exact', 'the call z:m(): ' .. vim.inspect(by))
    ok(z.partial, 'P.cfg is a data field read on P ITSELF: the outside may write it, the answer stays partial — ' .. vim.inspect(z))
    local w2 = by['w2:m']
    ok(w2 and w2.kind == 'exact', 'the call w2:m(): ' .. vim.inspect(by))
    ok(w2.partial, 'P2.mk_b is also read on P2 itself: its taint reaches M2.mk_b\'s reader too — ' .. vim.inspect(w2))
end)

-- (USER 2026-10-17: "flowtype could have some experiments" — a variant of the solve is a NAMED switch, selected by opts.exp
-- or CARTOGRAPH_FLOWTYPE_EXP, recorded in R.exp; an unknown name is an error)
test('flowtype experiments: named switches from opts or the environment; an unknown name refuses; no-sinf turns the rule off', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = tree({
        ['a.lua'] = 'local A, B = {}, {}\nfunction A:upper() return 1 end\nfunction B:upper() return 2 end\nlocal s = UNDEFINED_SOURCE\nlocal x = s:lower():upper()\nreturn A, B, x\n',
    })
    store.ingest(ts.extract(root))
    local c
    -- (the rule types the RESULT of `s:lower()` on an empty s: its answer is the next call's, `:upper` on that result)
    for _, x in ipairs(store.data.calls) do if tostring(x.full or x.callee):find('upper', 1, true) then c = x end end
    ok(c, 'the call')
    local R0 = flowtype.solve(store, { open = false, ctx = false })
    eq({}, R0.exp, 'none active')
    local v0 = R0.verdict(c)
    eq('string', v0 and v0.kind, 'an empty receiver of a string method: the string rule (sinf) — ' .. vim.inspect(v0))
    local R1 = flowtype.solve(store, { open = false, ctx = false, exp = 'no-sinf,expose' })
    eq({ ['no-sinf'] = true, expose = true }, R1.exp)
    ok(R1.internals and R1.internals.pts, 'expose: the solver tables')
    local v1 = R1.verdict(c)
    ok(not (v1 and v1.kind == 'string'), 'no-sinf: the rule is off — ' .. vim.inspect(v1))
    local okk, err = pcall(flowtype.solve, store, { exp = { 'no-such-thing' } })
    ok(not okk and tostring(err):find('unknown experiment', 1, true), 'an unknown name refuses: ' .. tostring(err))
    local R3 = flowtype.solve(store, { open = false, ctx = false, exp = 'loc' })
    local seen = false
    for _, w in pairs(R3.internals.loc) do if tostring(w):match('a%.lua:%d+$') then seen = true; break end end
    ok(seen, 'loc: a port names the statement it was made at')
    vim.env.CARTOGRAPH_FLOWTYPE_EXP = 'order=asc'
    local R2 = flowtype.solve(store, { open = false, ctx = false })
    vim.env.CARTOGRAPH_FLOWTYPE_EXP = nil
    eq({ order = 'asc' }, R2.exp, 'the environment selects')
    vim.fn.delete(root, 'rf') -- (after the solves: flowtype reads the sources)
end)

-- (experiment `callsite`, CART-1697: a call binds a small closed function to an instance of its own — `id(A).go()` and
-- `id(B).go()` are A's and B's go, not both; off by default)
test('flowtype experiment callsite: per-call-site instances separate an identity helper\'s callers', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = tree({ ['m.lua'] = table.concat({
        'local function id(x) return x end',
        'local A = { go = function () return 1 end }',
        'local B = { go = function () return 2 end }',
        'local a = id(A)',
        'local b = id(B)',
        'local r1 = a.go()',
        'local r2 = b.go()',
        'return r1, r2',
    }, '\n') .. '\n' })
    store.ingest(ts.extract(root))
    local function callee(R, name)
        for _, c in ipairs(store.data.calls) do if (c.full or c.callee) == name then return table.concat(R.callee_of(c) or {}, ',') end end
    end
    local R0 = flowtype.solve(store, { open = false, ctx = false, allcallees = true })
    local R1 = flowtype.solve(store, { open = false, ctx = false, allcallees = true, exp = 'callsite' })
    vim.fn.delete(root, 'rf')
    eq('m.lua::go@1,m.lua::go@2', callee(R0, 'a.go'), 'off: one id merges both callers')
    eq('m.lua::go@1', callee(R1, 'a.go'), 'callsite: A\'s go')
    eq('m.lua::go@2', callee(R1, 'b.go'), 'callsite: B\'s go')
end)

-- (experiment `trace`, CART-1697: the solve as a bounded graph — ports folded onto their function, deliveries counted per
-- (source, destination, kind): `id(A)` / `id(B)` deliver both tables into id, whose parameter holds 2, and id returns them)
test('flowtype experiment trace: deliveries per (source, destination, kind), the largest set per node', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = tree({ ['m.lua'] = 'local function id(x) return x end\nlocal a = id({})\nlocal b = id({})\nreturn a, b\n' })
    store.ingest(ts.extract(root))
    local R = flowtype.solve(store, { open = false, ctx = false, exp = 'trace' })
    local R0 = flowtype.solve(store, { open = false, ctx = false })
    vim.fn.delete(root, 'rf')
    eq(nil, R0.trace, 'off: no trace')
    eq(2, R.trace.maxset['m.lua::id@0'], 'id merges both callers\' tables')
    eq(2, R.trace.edges['chunk:m.lua\tm.lua::id@0\tedge'], 'two objects bound into id')
    -- (id's return port is id's own: its 2 merged objects reach BOTH call results — the merge's fan-out, 4 deliveries)
    eq(4, R.trace.edges['m.lua::id@0\tchunk:m.lua\tcopy'], 'and returned to both callers')
end)

-- (CART-1745: a statement calling the GLOBAL error never returns — the rest of its block is not walked. vimruntime's LuaLS
-- stubs open with `error('Cannot require a meta file')`; a local named error is not the global)
test('flowtype: an unconditional raise ends its block — a stub chunk defines nothing; a local `error` does not count', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = tree({
        ['m.lua'] = 'local M = {}\nerror("a declaration file")\nfunction M.go() return 1 end\nreturn M\n',
        ['n.lua'] = 'local function error() end\nlocal N = {}\nerror()\nfunction N.go() return 2 end\nreturn N\n',
        ['a.lua'] = 'local M = require "m"\nlocal N = require "n"\nlocal x = M.go()\nlocal y = N.go()\nreturn x, y\n',
    })
    store.ingest(ts.extract(root))
    local R = flowtype.solve(store, { open = false, ctx = false, allcallees = true })
    vim.fn.delete(root, 'rf')
    local function callee(name) for _, c in ipairs(store.data.calls) do if c.file == 'a.lua' and (c.full or c.callee) == name then return table.concat(R.callee_of(c) or {}, ',') end end end
    eq('', callee('M.go'), 'm.lua stops at its raise: M.go is never defined')
    eq('n.lua::N.go@3', callee('N.go'), 'n.lua\'s error is a local function: the chunk runs on')
end)

-- (experiment `strict-names`, CART-1697: a named load reads only its field, never `[]` — the strict-global contract for
-- every table. `t[k] = g` with k computed no longer reaches `t.go`)
test('flowtype experiment strict-names: a named load skips the computed-key cell', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = tree({ ['m.lua'] = 'local t = {}\nfunction t.go() return 1 end\nlocal k = arg[1]\nt[k] = function () return 2 end\nreturn t.go()\n' })
    store.ingest(ts.extract(root))
    local function callee(R) for _, c in ipairs(store.data.calls) do if (c.full or c.callee) == 't.go' then return table.concat(R.callee_of(c) or {}, ',') end end end
    local R0 = flowtype.solve(store, { open = false, ctx = false, allcallees = true })
    local R1 = flowtype.solve(store, { open = false, ctx = false, allcallees = true, exp = 'strict-names' })
    vim.fn.delete(root, 'rf')
    ok(not callee(R0):find('^m%.lua::t%.go@1$'), 'off: t[k] may be go — ' .. callee(R0))
    eq('m.lua::t.go@1', callee(R1), 'strict-names: only the named go')
end)

-- (experiment `strict-records`, CART-1697: a constructor bound to a name its file indexes by computed key is a MAP site;
-- every other table is a RECORD, whose named loads skip `[]`)
test('flowtype experiment strict-records: a record skips the computed-key cell, a map keeps it', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = tree({ ['m.lua'] = table.concat({
        'local rec = { go = function () return 1 end }',
        'local function put(x, k, v) x[k] = v end',
        'put(rec, arg[1], function () return 2 end)',
        'local by_id = {}',
        'by_id[arg[1]] = function () return 3 end',
        'local a = rec.go()',
        'local b = by_id.special()',
        'return a, b',
    }, '\n') .. '\n' })
    store.ingest(ts.extract(root))
    local function callee(R, nm) for _, c in ipairs(store.data.calls) do if (c.full or c.callee) == nm then return table.concat(R.callee_of(c) or {}, ',') end end end
    local R0 = flowtype.solve(store, { open = false, ctx = false, allcallees = true })
    local R1 = flowtype.solve(store, { open = false, ctx = false, allcallees = true, exp = 'strict-records' })
    vim.fn.delete(root, 'rf')
    ok(callee(R0, 'rec.go'):find(',', 1, true), 'off: put\'s computed-key write may be rec.go — ' .. callee(R0, 'rec.go'))
    eq('m.lua::go@0', callee(R1, 'rec.go'), 'strict-records: rec is a record, only its named go')
    ok(callee(R1, 'by_id.special') ~= '', 'by_id is a map site: its computed-key entries still answer a named load')
end)

-- (CART-1754: a FUNCTION has no metatable of its own — the dump's contract function-no-metatable; calling one never
-- consults __call. A builtin's call — a generic for's iterator — goes through the __call route like a direct call, and
-- the function's `\1mt` cell, once the metatable slot and `__call` were hit through a lost base, made the loop's
-- values partial: 74 of the runtime oracle's whole answers. Pinned in the DUMP: the escaped plain iterator has NO
-- metatable cell (META, field 100) at all. Since CART-1776 its RESULTS are partial anyway — what escapes is written
-- by the outside — so the loop's answer no longer tells the two cases apart)
test('flowtype: a plain function iterator has no metatable cell, even escaped and with `\\1mt` / `__call` hit', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local sinks = {}
    for k = 1, 70 do sinks[k] = 'pick({})' end
    local root = tree({ ['m.lua'] = table.concat({
        'local A = {}', 'function A.m(self) return 1 end',
        'local a = setmetatable({}, { __index = A })',
        'local function pick(x) return x end', table.concat(sinks, '\n'),
        'local T = pick({})', 'setmetatable(T, {})', 'T.__call = 1',
        'local function it(s, c) if c == nil then return a end end',
        'pick(it)',
        'for v in it, nil do local _ = v:m() end' }, '\n') .. '\n' })
    store.ingest(ts.extract(root))
    local D = vim.json.decode(flowtype.solve(store, { open = false, dump = true }).dump)
    vim.fn.delete(root, 'rf')
    local itsite
    for _, st in ipairs(D.sites) do if st.kind == 'function' and tostring(st.label):match('::it@') then itsite = st.id end end
    ok(itsite, 'the iterator is a function site')
    local S = D.solution
    for _, l in ipairs({ S.h, S.htaint, S.htop }) do
        for _, c in ipairs(l or {}) do ok(not (c[1] == itsite and c[2] == 100), 'no metatable cell on the plain function: ' .. vim.inspect(c)) end
    end
end)

-- (CART-1761: what a HOST type is comes from the environment profile — prim / open / members. An OPEN host object is an
-- ordinary one: a field stored on it is read back. A MEMBERS one (the default for userdata, io.open's `file`) has its
-- declared members only)
test('flowtype: an OPEN host type reads back a field stored on it; a members one does not', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = tree({ ['m.lua'] = table.concat({
        'local A, B = {}, {}', 'function A.m(self) return 1 end', 'function B.m(self) return 2 end',
        'local a = setmetatable({}, { __index = A })', 'local _ = setmetatable({}, { __index = B }):m()',
        'local fh = io.open("x")', 'fh.mine = a', 'local g = fh.mine', 'return g:m()' }, '\n') .. '\n' })
    store.ingest(ts.extract(root))
    local callrec = require 'cartograph.callrec'
    local call
    for _, c in ipairs(store.data.calls) do if callrec.full(c) == 'g:m' then call = c end end
    local members = flowtype.solve(store, { open = false }).verdict(call)
    ok(not members, 'members (the default): no field is read back: ' .. vim.inspect(members))
    local open = flowtype.solve(store, { open = false, host_kinds = { file = 'open' } }).verdict(call)
    ok(open and open.kind == 'exact' and #open.targets == 1 and tostring(open.targets[1]):match('A%.m'), 'open: A.m: ' .. vim.inspect(open))
    vim.fn.delete(root, 'rf')
end)

-- (CART-1761, creation: a profile signature says what TYPE it returns, not how the value comes to be. An OPEN host type
-- is CREATED per call site by default (`creates[sig] = 'new'`): two io.open results are two objects, so a field stored
-- on one is not read from the other. Declared 'shared', they are one object again)
test('flowtype: an open host value is created per call: a field stored on one is not read from another', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = tree({ ['m.lua'] = table.concat({
        'local A, B = {}, {}', 'function A.m(self) return 1 end', 'function B.m(self) return 2 end',
        'local a = setmetatable({}, { __index = A })', 'local b = setmetatable({}, { __index = B })',
        'local f1, f2 = io.open("x"), io.open("y")', 'f1.mine = a', 'f2.mine = b',
        'local g = f1.mine', 'return g:m()' }, '\n') .. '\n' })
    store.ingest(ts.extract(root))
    local callrec = require 'cartograph.callrec'
    local call
    for _, c in ipairs(store.data.calls) do if callrec.full(c) == 'g:m' then call = c end end
    local new = flowtype.solve(store, { open = false, host_kinds = { file = 'open' } }).verdict(call)
    ok(new and new.kind == 'exact' and #new.targets == 1 and tostring(new.targets[1]):match('A%.m'), 'new per call: only A.m: ' .. vim.inspect(new))
    local shared = flowtype.solve(store, { open = false, host_kinds = { file = 'open' }, creates = { ['io#open'] = 'shared' } }).verdict(call)
    ok(shared and #(shared.targets or {}) == 2, 'shared: one object, both methods: ' .. vim.inspect(shared))
    vim.fn.delete(root, 'rf')
end)

-- (CART-1761, the user: Lua TABLE types a host function returns — `string[]`, `table<K, V>`, `table`, a `{ … }` shape —
-- take the kind of the ALIAS `table`: `members` by default (no field is read back), `open` when set — then a field
-- stored on one is read back, and it is CREATED per call, so `vim.split`'s two results are two objects)
test('flowtype: a host function\'s table type takes the `table` alias\'s kind; open, it is created per call (CART-1761)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = tree({ ['m.lua'] = table.concat({
        'local A, B = {}, {}', 'function A.m(self) return 1 end', 'function B.m(self) return 2 end',
        'local a = setmetatable({}, { __index = A })', 'local b = setmetatable({}, { __index = B })',
        'local p, q = vim.split("a b", " "), vim.split("c", " ")', 'p.mine = a', 'q.mine = b',
        'local g = p.mine', 'return g:m()' }, '\n') .. '\n' })
    store.ingest(ts.extract(root))
    store.data.profile = 'nvim'
    local callrec = require 'cartograph.callrec'
    local call
    for _, c in ipairs(store.data.calls) do if callrec.full(c) == 'g:m' then call = c end end
    -- (by the SIGNATURE: no host model — CART-1785's shared.lua is vim.split's real body)
    local v = flowtype.solve(store, { open = false, hostmodels = false, host_kinds = { table = 'open' } }).verdict(call)
    ok(v and v.kind == 'exact' and #v.targets == 1 and tostring(v.targets[1]):match('A%.m'), 'open, new per call: only A.m: ' .. vim.inspect(v))
    local m = flowtype.solve(store, { open = false, hostmodels = false }).verdict(call)
    ok(not m, 'the alias by default (members): no field is read back: ' .. vim.inspect(m))
    vim.fn.delete(root, 'rf')
end)

-- (CART-1785, the host as plain code: a host function with a Lua MODEL runs it. `debug.getregistry()` returns ONE
-- existing table — a field stored through one call is read through another; `table.move(a1, f, e, t, a2)` copies a1's
-- elements into a2 (or a1) and returns it. Without a model both return a `table` of the signature: no field is read
-- back. (rawset / rawget are the language's own: a store and a load, no model needed)
local HOSTMODEL = table.concat({
    'local REG = {}',
    'return {',
    '    ["debug#getregistry"] = function () return REG end,',
    '    ["table#move"] = function (a1, f, e, t, a2) local d = a2 or a1; for i = f, e do d[t + i - f] = a1[i] end; return d end,',
    '}' }, '\n') .. '\n'
test('flowtype: a modelled host function runs its Lua model (CART-1785)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = tree({ ['m.lua'] = table.concat({
        'local A, B = {}, {}', 'function A.m(self) return 1 end', 'function B.m(self) return 2 end',
        'local a = setmetatable({}, { __index = A })', 'local _ = setmetatable({}, { __index = B }):m()',
        'local r1 = debug.getregistry()', 'r1.x = a',
        'local r2 = debug.getregistry()', 'local g = r2.x', 'g:m()',
        'local u = table.move({ a }, 1, 1, 1, {})', 'local h = u[1]', 'h:m()' }, '\n') .. '\n' })
    store.ingest(ts.extract(root))
    local callrec = require 'cartograph.callrec'
    local at = {}
    for _, c in ipairs(store.data.calls) do local k = callrec.full(c); if k then at[k] = c end end
    local R = flowtype.solve(store, { open = false, hostmodels = { test = HOSTMODEL } })
    for _, full in ipairs { 'g:m', 'h:m' } do
        local v = R.verdict(at[full])
        ok(v and v.kind == 'exact' and #v.targets == 1 and tostring(v.targets[1]):match('A%.m'), 'modelled: ' .. full .. ' is A.m: ' .. vim.inspect(v))
    end
    local N = flowtype.solve(store, { open = false, hostmodels = false })
    -- (table.move needs no model either since CART-1814: built in, it copies the elements)
    local vh = N.verdict(at['h:m'])
    ok(vh and vh.kind == 'exact' and tostring(vh.targets[1]):match('A%.m'), 'no model, the built-in table.move: h:m is A.m: ' .. vim.inspect(vh))
    -- (the registry needs no model since CART-1811: debug.getregistry() is one table per environment, built in)
    local vg = N.verdict(at['g:m'])
    ok(vg and vg.kind == 'exact' and tostring(vg.targets[1]):match('A%.m'), 'no model, the built-in registry: g:m is A.m: ' .. vim.inspect(vg))
    -- (the model is no tree code: it records no ACCESS — an access row is about a file of the tree)
    local W = flowtype.solve(store, { open = false, accesses = true, hostmodels = { test = HOSTMODEL } })
    local nacc, inmodel = 0, 0
    for _, r in ipairs(W.accesses or {}) do nacc = nacc + 1; if tostring(r.file):find('hostmodel', 1, true) then inmodel = inmodel + 1 end end
    ok(nacc > 0, 'the tree\'s accesses are recorded')
    eq(0, inmodel, 'none in the model')
    vim.fn.delete(root, 'rf')
end)

-- (CART-1785 H1, the luajit host model that SHIPS — spec/hostmodel/luajit.lua: `table.remove` returns an element of
-- its list; `debug.getregistry()` is one table)
test('flowtype: the shipped luajit host model — table.remove returns an element, the registry is one table (CART-1785)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = tree({ ['m.lua'] = table.concat({
        'local A, B = {}, {}', 'function A.m(self) return 1 end', 'function B.m(self) return 2 end',
        'local a = setmetatable({}, { __index = A })', 'local _ = setmetatable({}, { __index = B }):m()',
        'local stack = {}', 'stack[#stack + 1] = a', 'local x = table.remove(stack)', 'x:m()',
        'debug.getregistry().mine = a', 'local g = debug.getregistry().mine', 'g:m()' }, '\n') .. '\n' })
    store.ingest(ts.extract(root))
    local callrec = require 'cartograph.callrec'
    local at = {}
    for _, c in ipairs(store.data.calls) do local k = callrec.full(c); if k then at[k] = c end end
    local R = flowtype.solve(store, { open = false, dump = true, hostmodels = true })
    for _, full in ipairs { 'x:m', 'g:m' } do
        local v = R.verdict(at[full])
        ok(v and v.kind == 'exact' and #v.targets == 1 and tostring(v.targets[1]):match('A%.m'), full .. ' is A.m: ' .. vim.inspect(v))
    end
    local keys = {}
    for _, e in ipairs(vim.json.decode(R.dump).contracts.host_models) do keys[#keys + 1] = e[1] end
    eq('debug#getregistry,table#remove', table.concat(keys, ','), 'the dump names the models the calls ran')
    vim.fn.delete(root, 'rf')
end)

-- (CART-1785 H2: where the host IS Lua its own source is the model — nvim's vim/_core/shared.lua, read under the nvim
-- profile's sig_source. `vim.tbl_map(f, t)` runs its real body: f is CALLED with t's elements, and the result is a
-- NEW table of what f returns. By the signature alone (`table`) neither is known)
test('flowtype: nvim\'s own Lua is its host model — vim.tbl_map calls the callback and builds the result (CART-1785)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local pr = require('cartograph.spec.profile').load('nvim')
    local rt = pr and require('cartograph.spec.profile').resolve_root(pr.sig_source) -- (a NAME, CART-2278)
    if not (rt and vim.uv.fs_stat(rt .. '/lua/vim/_core/shared.lua')) then skip 'the nvim runtime the profile was distilled from is not here' end
    local root = tree({ ['lua/p/init.lua'] = table.concat({
        'local A, B = {}, {}', 'function A.m(self) return 1 end', 'function B.m(self) return 2 end',
        'local a = setmetatable({}, { __index = A })', 'local _ = setmetatable({}, { __index = B }):m()',
        'local r = vim.tbl_map(function (x) x:m(); return x end, { a })', 'local y = r[1]', 'y:m()',
        'local b = setmetatable({}, { __index = B })',
        'local p, q = vim.split("a b", " "), vim.split("c", " ")', 'p.mine = a', 'q.mine = b', 'local g = p.mine', 'g:m()' }, '\n') .. '\n' })
    store.ingest(ts.extract(root))
    store.data.profile = 'nvim'
    local callrec = require 'cartograph.callrec'
    local at = {}
    for _, c in ipairs(store.data.calls) do local k = callrec.full(c); if k then at[k] = c end end
    local R = flowtype.solve(store, { open = false, hostsources = true, exp = 'host-inst' })
    -- (g: vim.split's real body allocates ONE table for every caller — instanced per call site, the two results are two)
    for _, full in ipairs { 'x:m', 'y:m', 'g:m' } do
        local v = R.verdict(at[full])
        ok(v and v.kind == 'exact' and #v.targets == 1 and tostring(v.targets[1]):match('A%.m'), 'shared.lua: ' .. full .. ' is A.m: ' .. vim.inspect(v))
    end
    -- (CART-1786: the SAME answers from shared.lua's SUMMARY applied at the calls as edges — no walk of it, no instance)
    local SM = flowtype.solve(store, { open = false, hostsummary = true })
    for _, full in ipairs { 'x:m', 'y:m', 'g:m' } do
        local v = SM.verdict(at[full])
        ok(v and v.kind == 'exact' and #v.targets == 1 and tostring(v.targets[1]):match('A%.m'), 'summary: ' .. full .. ' is A.m: ' .. vim.inspect(v))
    end
    local N = flowtype.solve(store, { open = false, hostmodels = false })
    for _, full in ipairs { 'x:m', 'y:m' } do ok(not N.verdict(at[full]), 'by the signature: ' .. full .. ' has no answer') end
    vim.fn.delete(root, 'rf')
end)

-- (CART-1790, flowpath's witness: table.remove(stack) returns the removed ELEMENT — its result had been the fixed host
-- value `any` of the signature, the element lost, and `use(p)` answered a WHOLE exact {A.m} where Lua prints B, under
-- a certified dump. And the class: a builtin declared to return `any` from arguments may return what it was handed —
-- vim.fn.get({ b }, 1) is b — so its result is TAINTED, never a fixed value)
test('flowtype: table.remove returns an element; a declared `any` result of a call with arguments is tainted (CART-1790)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local function verdict_of(src, profile, mode)
        local root = tree({ ['m.lua'] = table.concat({
            'local A, B = {}, {}', 'function A.m(self) return "A" end', 'function B.m(self) return "B" end',
            'local a, b = setmetatable({}, { __index = A }), setmetatable({}, { __index = B })',
            'local function use(p) return p:m() end', 'use(a)', src }, '\n') .. '\n' })
        store.ingest(ts.extract(root))
        store.data.profile = profile
        local callrec = require 'cartograph.callrec'
        local R = flowtype.solve(store, { open = mode })
        vim.fn.delete(root, 'rf')
        for _, c in ipairs(store.data.calls) do if callrec.full(c) == 'p:m' then return R.verdict(c) end end
    end
    for _, mode in ipairs { false, true } do
        local v = verdict_of('local stack = { b }\nlocal p = table.remove(stack)\nprint(use(p))', nil, mode)
        ok(v and v.kind == 'narrowed' and #v.targets == 2 and not v.partial, (mode and 'open' or 'closed') .. ': table.remove gives b, {A.m, B.m}, whole: ' .. vim.inspect(v))
    end
    local w = verdict_of('local y = vim.fn.get({ b }, 1)\nuse(y)', 'nvim', false)
    ok(not (w and w.kind == 'exact' and not w.partial), 'vim.fn.get\'s `any` is no fixed value: no whole exact {A.m}: ' .. vim.inspect(w))
    ok(w and w.partial, 'it is partial: ' .. vim.inspect(w))
    -- (CART-1791: the tainted `any` result holds the ESCAPED objects, so the call's arguments must escape — through an
    -- alias, `tr(s)` returns s's element b, which must be in the abstraction: no whole answer, b escaped)
    local tv = verdict_of('local tr = table.remove\nlocal s = { b }\nlocal p = tr(s)\nprint(use(p))', nil, false)
    ok(tv and tv.kind == 'narrowed' and #tv.targets == 2 and not tv.partial, 'through an alias: the model, whole {A.m, B.m} (CART-1793): ' .. vim.inspect(tv))
    do
        local root = tree({ ['m.lua'] = table.concat({
            'local B = {}', 'function B.m(self) return "B" end', 'local b = setmetatable({}, { __index = B })',
            'return vim.fn.get({ b }, 1)' }, '\n') .. '\n' })
        store.ingest(ts.extract(root))
        store.data.profile = 'nvim'
        local D = vim.json.decode(flowtype.solve(store, { open = false, dump = true }).dump)
        vim.fn.delete(root, 'rf')
        local lab = {}
        for _, x in ipairs(D.sites) do lab[x.id] = x.label end
        local esc = {}
        for _, i in ipairs(D.solution.taint.escaped) do esc[lab[i]] = true end
        ok(esc['tbl:m.lua:2:23'], 'b — the element vim.fn.get may return — is ESCAPED: ' .. vim.inspect(esc))
    end
    -- (a generic `T` of a `T[]` argument is its ELEMENT: vim.version.last({ b }) is b, not a fixed value named T)
    local g = verdict_of('local z = vim.version.last({ b })\nuse(z)', 'nvim', false)
    ok(g and g.kind == 'narrowed' and #g.targets == 2, 'vim.version.last gives b: {A.m, B.m}: ' .. vim.inspect(g))
end)

-- (CART-1791, flowpath's alias witnesses: a builtin reached by VALUE — renamed, same-name, `tinsert or table.insert`
-- — had no object, its call ran nothing, and `use(p)` answered a WRONG whole {B.m} where Lua prints A. A native object
-- now: it runs the builtin's MODEL, what the call by name runs — whole {A.m, B.m}; one with no model (ipairs) is a LOST
-- call, partial, its arguments escaped; a direct call by name keeps its own path)
test('flowtype: a builtin reached by value is a native object — its call is lost, never runs nothing (CART-1791)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local function v_of(src)
        local root = tree({ ['m.lua'] = table.concat({
            'local A, B = {}, {}', 'function A.m(self) return "A" end', 'function B.m(self) return "B" end',
            'local a, b = setmetatable({}, { __index = A }), setmetatable({}, { __index = B })',
            'local function use(p) return p:m() end', 'use(b)', src }, '\n') .. '\n' })
        store.ingest(ts.extract(root))
        local callrec = require 'cartograph.callrec'
        local R = flowtype.solve(store, { open = false })
        vim.fn.delete(root, 'rf')
        for _, c in ipairs(store.data.calls) do if callrec.full(c) == 'p:m' then return R.verdict(c) end end
    end
    for _, src in ipairs {
        'local f, t = rawget, { x = a }\nprint(use(f(t, "x")))',
        'local rawset = rawset\nlocal t = {}\nrawset(t, "x", a)\nprint(use(t.x))',
        'local tinsert = tinsert or table.insert\nlocal s = {}\ntinsert(s, a)\nprint(use(s[1]))' } do
        local v = v_of(src)
        ok(not (v and v.kind == 'exact' and not v.partial and not tostring(v.targets[1]):match('A%.m')), 'no wrong whole {B.m}: ' .. vim.inspect(v) .. '\n' .. src)
        ok(v and v.kind == 'narrowed' and #v.targets == 2 and not v.partial, 'the model: whole {A.m, B.m}: ' .. vim.inspect(v) .. '\n' .. src)
    end
    -- (no model yet: a LOST call — partial, never runs nothing)
    -- (BY VALUE: through a call, which the walk does not see through — `local w = coroutine.wrap` is an ALIAS, the
    -- builtin's own path since CART-1993)
    local lv = v_of('local w = (function (x) return x end)(coroutine.wrap)\nlocal g = w(function () return a end)\nuse(g())')
    ok(lv and lv.partial, 'coroutine.wrap by value, no model: partial: ' .. vim.inspect(lv))
    -- (CART-1793: the models run what the call by NAME runs — __lt for a comparator-less sort, __tostring for tostring
    -- and string.format, setmetatable's table, getmetatable's __metatable, ipairs' elements)
    for _, src in ipairs {
        'local f = table.sort\nlocal mt = { __index = A, __lt = function (x, y) use(x); return false end }\nf({ setmetatable({}, mt), setmetatable({}, mt) })',
        'local f = tostring\nf(setmetatable({}, { __index = A, __tostring = function (s) use(s); return "s" end }))',
        'local f = string.format\nf("%s", setmetatable({}, { __index = A, __tostring = function (s) use(s); return "s" end }))',
        'local f = setmetatable\nuse(f({}, { __index = A }))',
        'local f = getmetatable\nuse(f(setmetatable({}, { __metatable = a })))',
        'local f = ipairs\nfor _, v in f({ a }) do use(v) end',
        -- (table.insert runs __newindex as by name, 5.3's lua_seti: the handler receives the value, CART-1795)
        'local f = table.insert\nf(setmetatable({}, { __newindex = function (_, _, v) use(v) end }), a)' } do
        local mv = v_of(src)
        ok(mv and mv.kind == 'narrowed' and #mv.targets == 2 and not mv.partial, 'by value as by name, whole {A.m, B.m}: ' .. vim.inspect(mv) .. '\n' .. src)
    end
    -- (by NAME the builtin's own path runs: rawget(t, "x") is a, whole)
    local d = v_of('local t = { x = a }\nprint(use(rawget(t, "x")))')
    ok(d and d.kind == 'narrowed' and not d.partial, 'a direct call stays whole: ' .. vim.inspect(d))
end)

-- (CART-1793: a NATIVE used as a dynamic key through an escaped base with an __index handler possible — the taint
-- phase's release step escaped the key's objects, a native never escapes, and the drain ran forever: vimruntime's solve
-- hung once the string library had natives. It terminates, and the key stays unescaped)
test('flowtype: a native as a dynamic key through an escaped base does not hang the taint phase (CART-1793)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = tree({ ['m.lua'] = table.concat({
        'local function lose(q) return q end',
        'local t = setmetatable({}, { __index = function () return 1 end })',
        'lose(t)', 'lose({})', 'lose({})',
        'local k = string.format', 'local v = t[k]', 'return v' }, '\n') .. '\n' })
    store.ingest(ts.extract(root))
    local cap = flowtype.CAP
    flowtype.CAP = 2
    local t0 = vim.uv.hrtime()
    local ok_, R = pcall(flowtype.solve, store, { open = false, ctx = false })
    flowtype.CAP = cap
    vim.fn.delete(root, 'rf')
    assert(ok_, R)
    ok((vim.uv.hrtime() - t0) / 1e9 < 20, 'the solve terminates')
end)

-- (CART-1796, flowpath's witness: `loadstring("x = y")()` writes the global x from y BY NAME in the caller's
-- environment — as unknown code it was unmodelled, and `use(x)` answered a WRONG whole {B.m} where Lua prints A. A
-- literal source is walked as the body of the function load returns: {A.m, B.m}, whole, and the dump is closed)
test('flowtype: code loaded from a literal is tree code — loadstring("x = y") writes x (CART-1796)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = tree({ ['m.lua'] = table.concat({
        'local A, B = {}, {}', 'function A.m(self) return "A" end', 'function B.m(self) return "B" end',
        'local a, b = setmetatable({}, { __index = A }), setmetatable({}, { __index = B })',
        'local function use(p) return p:m() end', 'use(b)',
        'y = a', 'loadstring("x = y")()', 'print(use(x))' }, '\n') .. '\n' })
    store.ingest(ts.extract(root))
    local callrec = require 'cartograph.callrec'
    local R = flowtype.solve(store, { open = false })
    local D = vim.json.decode(flowtype.solve(store, { open = false, dump = true }).dump)
    vim.fn.delete(root, 'rf')
    local v
    for _, c in ipairs(store.data.calls) do if callrec.full(c) == 'p:m' then v = R.verdict(c) end end
    ok(v and v.kind == 'narrowed' and #v.targets == 2 and not v.partial, 'the loaded chunk writes x = y: {A.m, B.m}: ' .. vim.inspect(v))
    eq(0, require('cartograph.flowcheck').check(D).failed, 'the dump holds the chunk and is closed')
end)

-- (CART-1984, flowpath FLOW-0052: `load(lit, name, mode, e)()` runs the chunk with e as its globals — LuaJIT, nvim and
-- 5.2+ — but the literal chunk was walked with the default environment: it wrote _G.z44, e.z44 stayed empty, and
-- `use(e.z44)` answered a WRONG whole {B.m} where Lua runs A. Outside the stated-5.2 marking (CART-2061) an env load is
-- code the walk cannot place: unknown code, handed e — the answer is partial, never a certified wrong whole)
test('flowtype: a literal load HANDED AN ENV is not walked with the default environment (CART-1984)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local function verdict(loadline)
        local root = tree({ ['m.lua'] = table.concat({
            'local A, B = {}, {}', 'function A.m(self) return "A" end', 'function B.m(self) return "B" end',
            'local a, b = setmetatable({}, { __index = A }), setmetatable({}, { __index = B })',
            'local function use(p) return p:m() end', 'use(b)',
            'local e = { y = a }', 'y = a', loadline, 'print(use(e.z44 or z44))' }, '\n') .. '\n' })
        store.ingest(ts.extract(root))
        local callrec = require 'cartograph.callrec'
        local R = flowtype.solve(store, { open = false })
        local D = vim.json.decode(flowtype.solve(store, { open = false, dump = true }).dump)
        vim.fn.delete(root, 'rf')
        eq(0, require('cartograph.flowcheck').check(D).failed, 'the dump is closed')
        for _, c in ipairs(store.data.calls) do if callrec.full(c) == 'p:m' then return R.verdict(c) end end
    end
    local v = verdict('load("z44 = y", "c", "t", e)()')
    ok(v and v.partial, 'e.z44 is what unknown code put there — partial, not a whole {B.m}: ' .. vim.inspect(v))
    -- (the control: the same chunk with no env IS tree code — z44 = y in the globals, whole {A.m, B.m})
    local w = verdict('load("z44 = y", "c", "t")()')
    ok(w and not w.partial and #w.targets == 2, 'no env: walked as before: ' .. vim.inspect(w))
end)

-- (CART-1798, flowpath's c01: `l1 <= l2` with only __lt in the metatable runs __lt(l2, l1) — 5.1, LuaJIT, nvim, 5.4
-- compat — and the handler stores y.v: `use(got)` runs A. The comparison had run __le only: a WRONG whole {B.m}. And
-- `>=` falls back to __lt with the operands as written)
test('flowtype: <= / >= fall back to __lt on swapped operands when there is no __le (CART-1798)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    for _, cmp in ipairs { 'l1 <= l2', 'l2 >= l1' } do
        local root = tree({ ['m.lua'] = table.concat({
            'local A, B = {}, {}', 'function A.m(self) return "A" end', 'function B.m(self) return "B" end',
            'local a, b = setmetatable({}, { __index = A }), setmetatable({}, { __index = B })',
            'local function use(p) return p:m() end', 'use(b)', 'local got = b',
            'local mt = { __lt = function (x, y) got = y.v; return false end }',
            'local l1, l2 = setmetatable({ v = a }, mt), setmetatable({ v = a }, mt)',
            'local _ = ' .. cmp, 'print(use(got))' }, '\n') .. '\n' })
        store.ingest(ts.extract(root))
        local callrec = require 'cartograph.callrec'
        local R = flowtype.solve(store, { open = false })
        vim.fn.delete(root, 'rf')
        local v
        for _, c in ipairs(store.data.calls) do if callrec.full(c) == 'p:m' then v = R.verdict(c) end end
        ok(v and v.kind == 'narrowed' and #v.targets == 2 and not v.partial, cmp .. ': the __lt fallback runs: {A.m, B.m}: ' .. vim.inspect(v))
    end
end)

-- (CART-1797, flowpath's g07: `package.loaded._G.x = a` writes the GLOBAL x — package.loaded listed nothing, the store
-- went nowhere, and `use(x)` answered a WRONG whole {B.m}. package.loaded holds _G, the libraries and the tree's
-- modules: `package.loaded.mymod` is what `require "mymod"` returns)
test('flowtype: package.loaded holds _G; the tree\'s modules under pkg-modules (CART-1797)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local HDR = { 'local A, B = {}, {}', 'function A.m(self) return "A" end', 'function B.m(self) return "B" end',
        'local a, b = setmetatable({}, { __index = A }), setmetatable({}, { __index = B })',
        'local function use(p) return p:m() end', 'use(b)' }
    local function v_of(src, extra, exp)
        local files = { ['m.lua'] = table.concat(HDR, '\n') .. '\n' .. src .. '\n' }
        for k, v in pairs(extra or {}) do files[k] = v end
        local root = tree(files)
        store.ingest(ts.extract(root))
        local callrec = require 'cartograph.callrec'
        local R = flowtype.solve(store, { open = false, exp = exp })
        vim.fn.delete(root, 'rf')
        for _, c in ipairs(store.data.calls) do if callrec.full(c) == 'p:m' then return R.verdict(c) end end
    end
    local g = v_of('package.loaded._G.x = a\nprint(use(x))')
    ok(g and g.kind == 'narrowed' and #g.targets == 2 and not g.partial, 'package.loaded._G is the globals: {A.m, B.m}: ' .. vim.inspect(g))
    -- (the MODULE entries are the experiment pkg-modules: by default `package.loaded.mymod` is still lost — a computed-key
    -- read over every module saturates and escapes them all, a contract decision, CART-1797)
    local m = v_of('package.loaded.mymod.obj = a\nprint(use(require("mymod").obj))', { ['lua/mymod.lua'] = 'local M = {}\nreturn M\n' }, 'pkg-modules')
    ok(m and m.kind == 'narrowed' and #m.targets == 2 and not m.partial, 'package.loaded.mymod is the module: {A.m, B.m}: ' .. vim.inspect(m))
end)

-- (CART-1777, open mode: a closure the tree stores into the STRING LIBRARY is callable by every other program — one string
-- metatable per Lua state, `("x").pick(…)` reaches it from any code — so its parameters may hold anything, as an
-- export's do. Closed, nothing outside exists)
test('flowtype: open mode — a closure stored into the string library is callable from outside', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = tree({ ['m.lua'] = table.concat({
        'local A, B = {}, {}', 'function A.m(self) return 1 end', 'function B.m(self) return 2 end',
        'local a, b = setmetatable({}, { __index = A }), setmetatable({}, { __index = B })',
        'local function use(p) return p:m() end', 'use(a)',
        'string.pick_route = function (_, p) return use(p) end', 'local s = "x"', 's:pick_route(b)' }, '\n') .. '\n' })
    store.ingest(ts.extract(root))
    local callrec = require 'cartograph.callrec'
    local call
    for _, c in ipairs(store.data.calls) do if callrec.full(c) == 'p:m' then call = c end end
    local closed = flowtype.solve(store, { open = false }).verdict(call)
    ok(closed and closed.kind == 'narrowed' and not closed.partial, 'closed: complete {A, B}: ' .. vim.inspect(closed))
    local open = flowtype.solve(store, { open = true }).verdict(call)
    ok(not (open and open.kind == 'narrowed' and not open.partial and not open.contracts),
        'open: not a complete, uncontracted answer — outside code may call pick_route with anything: ' .. vim.inspect(open))
    -- (and the dump writes the mode the solve ran in)
    local D = vim.json.decode(flowtype.solve(store, { open = true, dump = true }).dump)
    eq('open', D.mode, 'the dump says open')
    ok(D.contracts.clauses['globals-per-program'] == nil, 'one program: no globals-per-program clause')
    vim.fn.delete(root, 'rf')
end)

-- (CART-1803, flowpath's GE review: the debug library rewrites tree state — each printed A at run time while the answer
-- was a certified whole {B.m}. debug.setmetatable is setmetatable; debug.getmetatable the raw slot; setupvalue /
-- getupvalue / upvaluejoin write, read and share a closure's upvalues — any captured local, whatever the index)
test('flowtype: debug.setmetatable / getmetatable / setupvalue / getupvalue reach tree state (CART-1803)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local HDR = { 'local A, B = {}, {}', 'function A.m(self) return "A" end', 'function B.m(self) return "B" end',
        'local a, b = setmetatable({}, { __index = A }), setmetatable({}, { __index = B })',
        'local function use(p) return p:m() end', 'use(b)' }
    local callrec = require 'cartograph.callrec'
    local function v_of(src)
        local root = tree({ ['m.lua'] = table.concat(HDR, '\n') .. '\n' .. src .. '\n' })
        store.ingest(ts.extract(root))
        local R = flowtype.solve(store, { open = false })
        vim.fn.delete(root, 'rf')
        for _, c in ipairs(store.data.calls) do if callrec.full(c) == 'p:m' then return R.verdict(c) end end
    end
    local function both(v) return v and v.kind == 'narrowed' and #v.targets == 2 end
    local h14b = v_of('local t = {}\ndebug.setmetatable(t, { __index = A })\nprint(use(t))')
    ok(both(h14b), 'h14b: debug.setmetatable is setmetatable: ' .. vim.inspect(h14b))
    local d01 = v_of('local t = setmetatable({}, { __index = B })\ndebug.getmetatable(t).__index = A\nprint(use(t))')
    ok(both(d01), 'd01: debug.getmetatable is the metatable slot: ' .. vim.inspect(d01))
    local d02 = v_of('local o = b\nlocal function get() return o end\ndebug.setupvalue(get, 1, a)\nprint(use(get()))')
    ok(both(d02) or (d02 and d02.partial), 'd02: setupvalue writes the captured local: ' .. vim.inspect(d02))
    ok(d02 and vim.tbl_contains(d02.targets or {}, 'm.lua::A.m@1'), 'd02 includes A.m: ' .. vim.inspect(d02))
    local gu = v_of('local o = a\nlocal function get() return o end\nlocal _, x = debug.getupvalue(get, 1)\nprint(use(x))')
    ok(both(gu), 'getupvalue reads the captured local: ' .. vim.inspect(gu))
    local bv = v_of('local o = b\nlocal function get() return o end\nlocal su = debug.setupvalue\nsu(get, 1, a)\nprint(use(get()))')
    ok(bv and vim.tbl_contains(bv.targets or {}, 'm.lua::A.m@1'), 'by value too: ' .. vim.inspect(bv))
end)

-- (CART-1806, flowpath's h16 witnesses: a store to a bare global name is `_G.zz = v` — it runs _G's __newindex. A table
-- handler receives the store, a function handler is called with it, a handler set after setmetatable(_G, mt) too)
test('flowtype: a bare global store runs _G\'s __newindex as _G.zz = v does (CART-1806)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local HDR = { 'local A, B = {}, {}', 'function A.m(self) return "A" end', 'function B.m(self) return "B" end',
        'local a, b = setmetatable({}, { __index = A }), setmetatable({}, { __index = B })',
        'local function use(p) return p:m() end', 'local P = { zz = b }' }
    local callrec = require 'cartograph.callrec'
    local function v_of(src)
        local root = tree({ ['m.lua'] = table.concat(HDR, '\n') .. '\n' .. src .. '\n' })
        store.ingest(ts.extract(root))
        local R = flowtype.solve(store, { open = false })
        vim.fn.delete(root, 'rf')
        for _, c in ipairs(store.data.calls) do if callrec.full(c) == 'p:m' then return R.verdict(c) end end
    end
    local function both(v) return v and v.kind == 'narrowed' and #v.targets == 2 end
    local h16c = v_of('setmetatable(_G, { __newindex = P })\nzz = a\nprint(use(P.zz))')
    ok(both(h16c), 'h16c: a table __newindex receives the bare store: ' .. vim.inspect(h16c))
    local h16e = v_of('setmetatable(_G, { __newindex = function (t, k, v) P.zz = v end })\nzz = a\nprint(use(P.zz))')
    ok(both(h16e), 'h16e: a function __newindex is called with it: ' .. vim.inspect(h16e))
    local h16h = v_of('local mt = {}\nsetmetatable(_G, mt)\nmt.__newindex = P\nzz = a\nprint(use(P.zz))')
    ok(both(h16h), 'h16h: a handler set after setmetatable: ' .. vim.inspect(h16h))
    local h16g = v_of('setmetatable(_G, { __newindex = P })\n_G.zz = a\nprint(use(P.zz))')
    ok(both(h16g), 'h16g: _G.zz, as before: ' .. vim.inspect(h16g))
end)

-- (CART-1804: debug.setlocal / getlocal write and read the locals of the frame their level names — a literal 1 is the
-- calling function; another level, a thread, a call by value: any function's, sound and coarse)
test('flowtype: debug.setlocal / getlocal reach the locals of the frame (CART-1804)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local HDR = { 'local A, B = {}, {}', 'function A.m(self) return "A" end', 'function B.m(self) return "B" end',
        'local a, b = setmetatable({}, { __index = A }), setmetatable({}, { __index = B })',
        'local function use(p) return p:m() end', 'local function use2(q) return q:m() end', 'use(b)' }
    local callrec = require 'cartograph.callrec'
    local function v_of(src, full)
        local root = tree({ ['m.lua'] = table.concat(HDR, '\n') .. '\n' .. src .. '\n' })
        store.ingest(ts.extract(root))
        local R = flowtype.solve(store, { open = false })
        vim.fn.delete(root, 'rf')
        for _, c in ipairs(store.data.calls) do if callrec.full(c) == (full or 'p:m') then return R.verdict(c) end end
    end
    local function hasA(v) return v and vim.tbl_contains(v.targets or {}, 'm.lua::A.m@1') end
    ok(hasA(v_of('local function f() local o = b; debug.setlocal(1, 1, a); return o end\nprint(use(f()))')), 'setlocal(1): the calling function\'s local')
    ok(hasA(v_of('local function g() local o = a; local _, x = debug.getlocal(1, 1); return x end\nprint(use(g()))')), 'getlocal(1) reads it')
    ok(hasA(v_of('local function set() debug.setlocal(2, 1, a) end\nlocal function f() local o = b; set(); return o end\nprint(use(f()))')), 'level 2: the caller\'s (coarse: any function\'s)')
    ok(hasA(v_of('local sl = debug.setlocal\nlocal function f() local o = b; sl(1, 1, a); return o end\nprint(use(f()))')), 'by value: any function\'s')
    local v = v_of('local function h() local z = b; return z end\nlocal function f() local o = b; debug.setlocal(1, 1, a); return o end\nf()\nprint(use2(h()))', 'q:m')
    ok(v and not hasA(v), 'level 1 does not reach another function\'s locals: ' .. vim.inspect(v))
end)

-- (CART-1800: only the profile's library NAMESPACES are globals — `io` holds its library, `file` (an io handle's
-- methods, `file#close` in the signatures) is no global: reading it reads nothing the profile put there)
test('flowtype: a host type\'s method table is no global; a library namespace is (CART-1800)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = tree({ ['m.lua'] = 'local f = file\nlocal i = io\nreturn f, i\n' })
    store.ingest(ts.extract(root))
    local R = flowtype.solve(store, { open = false, ctx = false, explain = true })
    vim.fn.delete(root, 'rf')
    eq({}, R.objs_of(R.port('g:file')), 'g:file holds nothing')
    ok(vim.tbl_contains(R.objs_of(R.port('g:io')), 'lib:io'), 'g:io holds the io library: ' .. vim.inspect(R.objs_of(R.port('g:io'))))
end)

-- (CART-1792: `a and b` yields a only where a is falsy — a table never is. `x and x.inner or b` is x.inner or b, never x:
-- the walk had merged both operands, and `spec and spec.fn_types` handed every language's spec module to a dynamic read)
test('flowtype: the left operand of `and` reaches the result only as false, never as a table (CART-1792)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = tree({ ['m.lua'] = table.concat({
        'local A, B, C = {}, {}, {}', 'function A.m(self) return "A" end', 'function B.m(self) return "B" end',
        'function C.m(self) return "C" end',
        'local a, b = setmetatable({}, { __index = A }), setmetatable({}, { __index = B })',
        'local x = setmetatable({ inner = a }, { __index = C })',
        'local function use(p) return p:m() end', 'use(b)',
        'print(use(x and x.inner or b))' }, '\n') .. '\n' })
    store.ingest(ts.extract(root))
    local R = flowtype.solve(store, { open = false })
    vim.fn.delete(root, 'rf')
    local callrec = require 'cartograph.callrec'
    local v
    for _, c in ipairs(store.data.calls) do if callrec.full(c) == 'p:m' then v = R.verdict(c) end end
    ok(v and #v.targets == 2 and not vim.tbl_contains(v.targets, 'm.lua::C.m@4'), 'x itself never flows: {A.m, B.m}: ' .. vim.inspect(v))
end)

-- (CART-2056: a type guard's filter passes everything where a local may be rewritten unseen — debug.setlocal, by name or
-- by value — also in a solve with no dump, whose frame calls are not listed; a debug hook alone keeps it narrowing)
test('flowtype: a guard filter widens for setlocal without a dump; a hook alone does not widen it (CART-2056)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local function run(pre, body)
        local root = tree({ ['m.lua'] = 'local T = {}\nlocal function F() end\n' .. pre
            .. '\n' .. (body or 'local function g(v) if type(v) == "table" then W = v end end\ng(T); g(F)') .. '\n' })
        store.ingest(ts.extract(root))
        local R = flowtype.solve(store, { open = false, ctx = false, explain = true })
        vim.fn.delete(root, 'rf')
        return #R.objs_of(R.port('g:W'))
    end
    eq(1, run('debug.sethook(function () error("budget") end, "", 100)'), 'a hook alone: the closure is dropped')
    eq(2, run('debug.sethook(function () debug.setlocal(2, 1, F) end, "c")'), 'a hook that sets a local: both')
    eq(2, run('local D = { s = debug.setlocal }\nlocal function k() D.s(1, 1, F) end\nk()'), 'setlocal by value: both')
    -- (a small closed function's INSTANCE is walked during the solve, after the frame write was seen: its filter passes all)
    local closed = 'local function g(v) if type(v) == "table" then return v end end\nW = g(T); W = g(F)'
    eq(1, run('', closed), 'a closed function: narrows')
    eq(2, run('local function k() debug.setlocal(1, 1, F) end\nk()', closed), 'its instance walked after a setlocal: both')
end)

-- (CART-1813: `(a and b) or c` is b where truthy, else c — the and's falsy part, a's, never reaches it. The or had read
-- the and's port, so `flag and t or u` held flag's boolean, and an escaped a tainted it)
test('flowtype: `a and b or c` holds b and c, never a (CART-1813)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = tree({ ['m.lua'] = table.concat({
        'local t, u = {}, {}', 'local flag = rawequal(t, u)',
        'v = flag and t or u', 'w = flag and t', 'x = u or (flag and t)', 'y = (flag and t) or u',
        'local s = {}', 'local z = flag and t', 'if not z then z = s end', 'q = z or u' }, '\n') .. '\n' })
    store.ingest(ts.extract(root))
    local R = flowtype.solve(store, { open = false, ctx = false, explain = true })
    vim.fn.delete(root, 'rf')
    local function has(g, o) return vim.tbl_contains(R.objs_of(R.port('g:' .. g)), o) end
    local v = R.objs_of(R.port('g:v'))
    ok(#v == 2 and not has('v', 'type:boolean'), 'v holds t and u only: ' .. vim.inspect(v))
    ok(not has('y', 'type:boolean') and #R.objs_of(R.port('g:y')) == 2, 'parenthesized too: ' .. vim.inspect(R.objs_of(R.port('g:y'))))
    ok(has('w', 'type:boolean'), 'a bare and keeps false: ' .. vim.inspect(R.objs_of(R.port('g:w'))))
    ok(has('x', 'type:boolean'), 'an and on the RIGHT of or keeps false: ' .. vim.inspect(R.objs_of(R.port('g:x'))))
    -- (a LOCAL that held an and keeps its other writers: only the expression itself is short-cut)
    ok(#R.objs_of(R.port('g:q')) == 4, 'z or u holds s too: ' .. vim.inspect(R.objs_of(R.port('g:q'))))
end)

-- (CART-1802, Lua 5.1 / LuaJIT: a comparison runs a handler only when every operand has one — `x == nil` and `x < 0`
-- never run x's __eq / __lt; `x == y` with both objects does)
test('flowtype: a comparison with a literal operand runs no handler (CART-1802)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local function v_of(cmp, profile)
        local root = tree({ ['m.lua'] = table.concat({
            'local A, B = {}, {}', 'function A.m(self) return "A" end', 'function B.m(self) return "B" end',
            'local a, b = setmetatable({}, { __index = A }), setmetatable({}, { __index = B })',
            'local function use(p) return p:m() end', 'use(b)',
            'local mt = { __index = A, __eq = function (x, y) return use(x) == 1 end, __lt = function (x, y) return use(x) == 1 end }',
            'local x, y = setmetatable({}, mt), setmetatable({}, mt)', 'local _ = ' .. cmp }, '\n') .. '\n' })
        store.ingest(ts.extract(root))
        if profile then store.data.profile = profile end
        local R = flowtype.solve(store, { open = false })
        vim.fn.delete(root, 'rf')
        local callrec = require 'cartograph.callrec'
        for _, c in ipairs(store.data.calls) do if callrec.full(c) == 'p:m' then return R.verdict(c) end end
    end
    for _, cmp in ipairs({ 'x == nil', 'x < 0', 'x == "s"', 'false == x' }) do
        local v = v_of(cmp)
        ok(v and v.kind == 'exact', cmp .. ': no handler runs, use sees only b: ' .. vim.inspect(v))
    end
    local v = v_of('x == y')
    ok(v and vim.tbl_contains(v.targets or {}, 'm.lua::A.m@1'), 'x == y: both have the handler, it runs with y: ' .. vim.inspect(v))
    -- (Lua 5.2+ — Factorio's profile, lua_version 5.2: an ordering runs either operand's __lt, the literal's partner too;
    -- == still never runs it with a literal)
    local v52 = v_of('x < 0', 'lua-factorio')
    ok(v52 and vim.tbl_contains(v52.targets or {}, 'm.lua::A.m@1'), '5.2: x < 0 runs x\'s __lt: ' .. vim.inspect(v52))
    local e52 = v_of('x == nil', 'lua-factorio')
    ok(e52 and e52.kind == 'exact', '5.2: x == nil still runs nothing: ' .. vim.inspect(e52))
end)

-- (CART-1812, flowpath's l18: a string's method is also what the tree stored in the string library — `string.m = f;
-- use("x")` runs f; the answer had kept only {B.m}, dropping a target its own solution held)
test('flowtype: a method call on a string includes what the tree stored in the string library (CART-1812)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = tree({ ['m.lua'] = table.concat({
        'local A, B = {}, {}', 'function A.m(self) return "A" end', 'function B.m(self) return "B" end',
        'local a, b = setmetatable({}, { __index = A }), setmetatable({}, { __index = B })',
        'local function use(p) return p:m() end', 'use(b)',
        'string.m = function () return "S" end', 'print(use("x"))' }, '\n') .. '\n' })
    store.ingest(ts.extract(root))
    local R = flowtype.solve(store, { open = false })
    vim.fn.delete(root, 'rf')
    local callrec = require 'cartograph.callrec'
    local v
    for _, c in ipairs(store.data.calls) do if callrec.full(c) == 'p:m' then v = R.verdict(c) end end
    ok(v and #(v.targets or {}) == 2 and vim.tbl_contains(v.targets, 'm.lua::string.m@6'), 'the string library\'s m and B.m: ' .. vim.inspect(v))
end)

-- (CART-1811, flowpath's progs-lib: a library reached WITHOUT reading its global was an empty value — a write through
-- it vanished and a certified, entailed answer was wrong. Each writes `a` into a library that way and reads it back)
test('flowtype: libraries reached by require, the registry, the string metatable and bit hold what is written (CART-1811)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local HDR = { 'local A, B = {}, {}', 'function A.m(self) return "A" end', 'function B.m(self) return "B" end',
        'local a, b = setmetatable({}, { __index = A }), setmetatable({}, { __index = B })',
        'local function use(p) return p:m() end', 'use(b)' }
    local callrec = require 'cartograph.callrec'
    local function v_of(src)
        local root = tree({ ['m.lua'] = table.concat(HDR, '\n') .. '\n' .. src .. '\n' })
        store.ingest(ts.extract(root))
        local R = flowtype.solve(store, { open = false })
        vim.fn.delete(root, 'rf')
        for _, c in ipairs(store.data.calls) do if callrec.full(c) == 'p:m' then return R.verdict(c) end end
    end
    local function hasA(v) return v and vim.tbl_contains(v.targets or {}, 'm.lua::A.m@1') end
    for name, src in pairs({
        l02 = 'require("io").zz = a\nprint(use(io.zz or b))',
        l03 = 'local ok, m = pcall(require, "io")\nm.zz = a\nprint(use(io.zz or b))',
        l36 = 'require("string").zz = a\nprint(use(string.zz or b))',
        l42 = 'require("package").loaded.io.zz = a\nprint(use(io.zz or b))',
        l22 = 'bit.zz = a\nprint(use(bit.zz or b))',
        l06 = 'debug.getregistry()._LOADED.io.zz = a\nprint(use(io.zz or b))',
        l07 = 'getmetatable("").__index.zz = a\nprint(use(string.zz or b))',
        l35 = 'getmetatable("").__index.m = A.m\nprint(use("x"))',
        l34 = 'debug.setmetatable("", { __index = { m = A.m } })\nprint(use("x"))',
    }) do
        local v = v_of(src)
        ok(hasA(v), name .. ': the write is read back — ' .. vim.inspect(v))
    end
    -- (and only for a receiver holding STRINGS ONLY: a crawl over a merged port — a string or a table — keeps the tables'
    -- metatables; AceLibrary's crawl had rewritten every string's methods, WoW w1 GE certified -> 143,157 refused)
    local mixed = v_of(table.concat({ 'local C = {}', 'function C.m(self) return "C" end',
        'local function crawl(t) local mt = getmetatable(t); if mt then mt.__index = C end end',
        'crawl("s")', 'crawl(setmetatable({}, {}))', 'print(use("x"))' }, '\n'))
    ok(not (mixed and vim.tbl_contains(mixed.targets or {}, 'm.lua::C.m@7')), 'a merged receiver leaves the strings alone: ' .. vim.inspect(mixed))
    -- (a strings-only receiver: replacing the string metatable's __index reaches every string)
    local pure = v_of(table.concat({ 'local C = {}', 'function C.m(self) return "C" end',
        'getmetatable("s").__index = C', 'print(use("x"))' }, '\n'))
    ok(pure and vim.tbl_contains(pure.targets or {}, 'm.lua::C.m@7'), 'getmetatable("").__index = C: strings get C.m: ' .. vim.inspect(pure))
end)

-- (CART-1814, flowpath's p60 / p69: table.move copies a1's elements into a2 — it had no model, and the target held
-- nothing: `table.move({ a }, 1, 1, 1, t); use(t[1])` answered without a)
test('flowtype: table.move copies the elements into its target, by name and by value (CART-1814)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local HDR = { 'local A, B = {}, {}', 'function A.m(self) return "A" end', 'function B.m(self) return "B" end',
        'local a, b = setmetatable({}, { __index = A }), setmetatable({}, { __index = B })',
        'local function use(p) return p:m() end', 'use(b)' }
    local callrec = require 'cartograph.callrec'
    local function v_of(src)
        local root = tree({ ['m.lua'] = table.concat(HDR, '\n') .. '\n' .. src .. '\n' })
        store.ingest(ts.extract(root))
        local R = flowtype.solve(store, { open = false })
        vim.fn.delete(root, 'rf')
        for _, c in ipairs(store.data.calls) do if callrec.full(c) == 'p:m' then return R.verdict(c) end end
    end
    local function hasA(v) return v and vim.tbl_contains(v.targets or {}, 'm.lua::A.m@1') end
    ok(hasA(v_of('local function put(p) table.move({ a }, 1, 1, 1, p) end\nlocal t = { b }\nput(t)\nprint(use(t[1]))')), 'p60: by name')
    ok(hasA(v_of('local mv = table.move\nlocal t = { b }\nmv({ a }, 1, 1, 1, t)\nprint(use(t[1]))')), 'by value')
    ok(hasA(v_of('local s = { b, a }\ntable.move(s, 2, 2, 1)\nprint(use(s[1]))')), 'within one table (no a2)')
    ok(hasA(v_of('local t = { b }\nlocal r = table.move({ a }, 1, 1, 1, t)\nprint(use(r[1]))')), 'it returns the target')
end)

-- (CART-1813, flowpath: `package.loaded["<module>"]` with a LITERAL name the tree holds is that module's export table —
-- or nil; a computed lookup stays the package-loaded gap, the user's decision)
test('flowtype: package.loaded with a literal module name is that module (CART-1813)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local HDR = { 'local A, B = {}, {}', 'function A.m(self) return "A" end', 'function B.m(self) return "B" end',
        'local a, b = setmetatable({}, { __index = A }), setmetatable({}, { __index = B })',
        'local function use(p) return p:m() end', 'use(b)' }
    local root = tree({ ['m.lua'] = table.concat(HDR, '\n') .. '\nlocal s = package.loaded["my.mod"]\nif s then s.obj = a end\nprint(use(require("my.mod").obj))\n',
        ['lua/my/mod.lua'] = 'local M = {}\nreturn M\n' })
    store.ingest(ts.extract(root))
    local R = flowtype.solve(store, { open = false })
    vim.fn.delete(root, 'rf')
    local callrec = require 'cartograph.callrec'
    local v
    for _, c in ipairs(store.data.calls) do if callrec.full(c) == 'p:m' then v = R.verdict(c) end end
    ok(v and vim.tbl_contains(v.targets or {}, 'm.lua::A.m@1'), 'the write through package.loaded["my.mod"] is the module\'s: ' .. vim.inspect(v))
end)

-- (CART-1817, scoped saturation: a region top escapes nothing — until the region USES what it found. A call through a
-- region port reaches the module functions it reflected; their parameters must hold its arguments. The capability gate
-- escapes what the region held, or `M.f`'s `p:m()` read a whole {B.m} while the loop handed it `a`)
test('flowtype: refl-scope — a call through the reflection region escapes what it reached (CART-1817)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local SRC = table.concat({ 'local A, B = {}, {}', 'function A.m(self) return "A" end', 'function B.m(self) return "B" end',
        'local a, b = setmetatable({}, { __index = A }), setmetatable({}, { __index = B })',
        'require("ma").f(b)',
        'for _, mod in pairs(package.loaded) do if type(mod) == "table" and mod.f then mod.f(a) end end' }, '\n') .. '\n'
    local function v_of(exp, explain)
        local root = tree({ ['m.lua'] = SRC, ['lua/ma.lua'] = 'local M = {}\nfunction M.f(p) return p:m() end\nreturn M\n',
            ['lua/mb.lua'] = 'return { x = 1 }\n', ['lua/mc.lua'] = 'return { y = 2 }\n' })
        store.ingest(ts.extract(root))
        local cap = flowtype.CAP
        flowtype.CAP = 2
        local ok_, R = pcall(flowtype.solve, store, { open = false, exp = exp, explain = explain })
        flowtype.CAP = cap
        vim.fn.delete(root, 'rf')
        assert(ok_, R)
        local callrec = require 'cartograph.callrec'
        for _, c in ipairs(store.data.calls) do if callrec.full(c) == 'p:m' then return R.verdict(c), R.stats.rcap end end
    end
    local function sound(v) return v and (v.partial or vim.tbl_contains(v.targets or {}, 'm.lua::A.m@1')) end
    local v0 = v_of('pkg-modules')
    ok(sound(v0), 'without the scope the saturated region escapes: partial or {A.m, B.m}: ' .. vim.inspect(v0))
    -- (both with opts.explain and without: explain turns off the collapse of saturated ports into one ⊤ (CART-1742),
    -- which had escaped what a region top held — the scope held, and this answer was a WHOLE {B.m}, only under explain)
    for _, explain in ipairs({ false, true }) do
        local v1, rcap = v_of('pkg-modules,refl-scope', explain)
        ok(sound(v1), 'explain=' .. tostring(explain) .. ': the call through the region escapes what it reached: ' .. vim.inspect(v1))
        ok(rcap and rcap.call >= 1, 'explain=' .. tostring(explain) .. ': the call is a capability the region used: ' .. vim.inspect(rcap))
    end
    -- (and a region that only INSPECTS what it found escapes nothing: M.f is no escaped function, its p whole {B.m})
    SRC = SRC:gsub('if type%(mod%) == "table" and mod.f then mod.f%(a%) end', 'print(type(mod))')
    local w0 = v_of('pkg-modules')
    ok(w0 and w0.partial, 'without the scope the saturated region escapes M.f: partial: ' .. vim.inspect(w0))
    for _, explain in ipairs({ false, true }) do
        local w1, rcap = v_of('pkg-modules,refl-scope', explain)
        ok(w1 and not w1.partial and #w1.targets == 1, 'explain=' .. tostring(explain) .. ': an inspecting region escapes nothing: whole {B.m}: ' .. vim.inspect(w1))
        ok(rcap and rcap.call == 0 and rcap.mutate == 0 and rcap.handout == 0, 'explain=' .. tostring(explain) .. ': no capability: ' .. vim.inspect(rcap))
    end
end)

-- (the region bit is its OWN bit: a store base that holds a region value AND an ordinary taint writes the reflected
-- modules too. Read as the ordinary taint alone — an escaped function's parameter, tainted when the phase is seeded,
-- then handed a module by the loop — the store hit the escaped universe's `.k`, where the module is not, and
-- `require("ma").k` stayed whole {B.m})
test('flowtype: refl-scope — a store through a port both region and tainted writes the region (CART-1817)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local SRC = table.concat({ 'local A, B = {}, {}', 'function A.m(self) return "A" end', 'function B.m(self) return "B" end',
        'local a, b = setmetatable({}, { __index = A }), setmetatable({}, { __index = B })',
        -- (g escapes — h saturates at CAP 2 — so its parameter is tainted while the taint phase is seeded, before the
        -- region's taint reaches it through the loop's call)
        'local function g(x) x.k = a end', 'local function g2(x) end', 'local function g3(x) end',
        'local h = g; if math.random() > 0.3 then h = g2 elseif math.random() > 0.5 then h = g3 end; h(1)',
        'for _, mod in pairs(package.loaded) do g(mod) end',
        'require("ma").k = b', 'local s = require("ma").k', 'print(s:m())' }, '\n') .. '\n'
    for _, explain in ipairs({ false, true }) do
        local root = tree({ ['m.lua'] = SRC, ['lua/ma.lua'] = 'local M = {}\nreturn M\n',
            ['lua/mb.lua'] = 'return { x = 1 }\n', ['lua/mc.lua'] = 'return { y = 2 }\n' })
        store.ingest(ts.extract(root))
        local cap = flowtype.CAP
        flowtype.CAP = 2
        local ok_, R = pcall(flowtype.solve, store, { open = false, exp = 'pkg-modules,refl-scope', explain = explain })
        flowtype.CAP = cap
        vim.fn.delete(root, 'rf')
        assert(ok_, R)
        local callrec = require 'cartograph.callrec'
        local v
        for _, c in ipairs(store.data.calls) do if callrec.full(c) == 's:m' then v = R.verdict(c) end end
        ok(v and (v.partial or vim.tbl_contains(v.targets or {}, 'm.lua::A.m@1')), 'explain=' .. tostring(explain) .. ': the loop may have written a into ma.k: ' .. vim.inspect(v))
        ok(R.stats.rcap and R.stats.rcap.mutate >= 1, 'the store is a capability the region used: ' .. vim.inspect(R.stats.rcap))
    end
end)

-- (an OPERATOR over region values runs a handler only if an operand may be an object whose metatable holds that key: a
-- tree with one unrelated __concat releases the handler name, and `n .. k` over a module's keys was a region call that
-- escaped every module; flowpath on CART-1817)
test('flowtype: refl-scope — an operator over region values is no call where no region object has the handler (CART-1817)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local function run(extra)
        local SRC = table.concat({ 'local A, B = {}, {}', 'function A.m(self) return "A" end', 'function B.m(self) return "B" end',
            'local a, b = setmetatable({}, { __index = A }), setmetatable({}, { __index = B })',
            'require("ma").f(b)',
            'local C = setmetatable({}, { __concat = function (x, y) return "c" end })', 'print(C .. "x")',
            'for n, mod in pairs(package.loaded) do for k in pairs(mod) do print(n .. "." .. k) end end' }, '\n') .. '\n'
        local root = tree({ ['m.lua'] = SRC, ['lua/ma.lua'] = 'local M = {}\nfunction M.f(p) return p:m() end\nreturn M\n',
            ['lua/mb.lua'] = 'return { x = 1 }\n', ['lua/mc.lua'] = extra or 'return { y = 2 }\n' })
        store.ingest(ts.extract(root))
        local cap = flowtype.CAP
        flowtype.CAP = 2
        local ok_, R = pcall(flowtype.solve, store, { open = false, exp = 'pkg-modules,refl-scope' })
        flowtype.CAP = cap
        vim.fn.delete(root, 'rf')
        assert(ok_, R)
        local callrec = require 'cartograph.callrec'
        for _, c in ipairs(store.data.calls) do if callrec.full(c) == 'p:m' then return R.verdict(c), R.stats.rcap end end
    end
    local v, rcap = run()
    ok(v and not v.partial and #v.targets == 1, 'no reflected object has __concat: M.f stays unescaped, whole {B.m}: ' .. vim.inspect(v) .. vim.inspect(rcap))
    -- (and a module whose object DOES carry __concat: the concatenation may run it, the region escapes)
    local w = run('local H = setmetatable({}, { __concat = function (x, y) return x end })\nreturn { h = H }\n')
    ok(w and w.partial, 'a reflected object with __concat: the call may run it, M.f escapes: ' .. vim.inspect(w))
end)

-- (CART-1856: a region value handed to a LOST call — a builtin reached by value with no model, a host function's
-- declared `any` result — is a hand-out, as an argument of a call the solve lost is. The two rules escaped their
-- arguments by each(ap), empty for a region top: nothing escaped, no capability fired, and ma.k stayed a whole {B.m})
test('flowtype: refl-scope — a region value handed to a lost builtin or a host `any` call escapes what it held (CART-1856)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local function run(call, exp, profile)
        local SRC = table.concat({ 'local A, B = {}, {}', 'function A.m(self) return "A" end', 'function B.m(self) return "B" end',
            'require("ma").k = setmetatable({}, { __index = B })', 'local w = (function (x) return x end)(coroutine.wrap)', -- (by value through a call: an alias is the builtin since CART-1993)
            'for _, mod in pairs(package.loaded) do ' .. call .. ' end',
            'local s = require("ma").k', 'print(s:m())' }, '\n') .. '\n'
        local root = tree({ ['m.lua'] = SRC, ['lua/ma.lua'] = 'local M = {}\nreturn M\n',
            ['lua/mb.lua'] = 'return { x = 1 }\n', ['lua/mc.lua'] = 'return { y = 2 }\n' })
        store.ingest(ts.extract(root))
        store.data.profile = profile
        local cap = flowtype.CAP
        flowtype.CAP = 2
        local ok_, R = pcall(flowtype.solve, store, { open = false, exp = exp })
        flowtype.CAP = cap
        vim.fn.delete(root, 'rf')
        assert(ok_, R)
        local callrec = require 'cartograph.callrec'
        for _, c in ipairs(store.data.calls) do if callrec.full(c) == 's:m' then return R.verdict(c), R.stats.rcap end end
    end
    for _, k in ipairs({ { 'w(mod)' }, { 'vim.fn.get(mod, "k")', 'nvim' } }) do
        local v0 = run(k[1], 'pkg-modules', k[2])
        ok(v0 and v0.partial, k[1] .. ': without the scope the saturated region escapes: partial: ' .. vim.inspect(v0))
        local v, rcap = run(k[1], 'pkg-modules,refl-scope', k[2])
        ok(v and v.partial, k[1] .. ': the lost call may write ma.k: partial: ' .. vim.inspect(v))
        ok(rcap and rcap.handout >= 1, k[1] .. ': the hand-out is a capability the region used: ' .. vim.inspect(rcap))
    end
    -- (and a region that only inspects: no capability, ma.k whole)
    local u, rcap = run('print(type(mod))', 'pkg-modules,refl-scope')
    ok(u and not u.partial and #u.targets == 1, 'an inspecting region escapes nothing: whole {B.m}: ' .. vim.inspect(u) .. vim.inspect(rcap))
end)

-- (CART-1864: a MEMBER of unknown code is unknown code. `require("notintree").f` read EXT's field port, which holds only
-- what the tree stored there: `ext.f(t)` called nothing, t was never handed to unknown code, and t.k answered a wrong
-- whole exact {B.m} — only `ext(t)` itself was a call of unknown code. A store into it hands the value over too)
test('flowtype: a member of unknown code is unknown code: calling it or storing into it hands the value over (CART-1864)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local function v_of(src)
        local root = tree({ ['m.lua'] = table.concat({ 'local A, B = {}, {}', 'function A.m(self) return "A" end', 'function B.m(self) return "B" end',
            'local ext = require("notintree")', 'local t = { k = setmetatable({}, { __index = B }) }', src,
            'local s = t.k', 'local function use(p) return p:m() end', 'print(use(s))' }, '\n') .. '\n' })
        store.ingest(ts.extract(root))
        local R = flowtype.solve(store, { open = false })
        vim.fn.delete(root, 'rf')
        local callrec = require 'cartograph.callrec'
        for _, c in ipairs(store.data.calls) do if callrec.full(c) == 'p:m' then return R.verdict(c) end end
    end
    for _, src in ipairs({ 'ext(t)', 'ext.f(t)', 'ext:f(t)', 'local f = ext.f; f(t)', 'ext.g.h(t)', 'ext.k = t' }) do
        local v = v_of(src)
        ok(v and v.partial, src .. ': the module may write t.k: partial: ' .. vim.inspect(v))
    end
    local w = v_of('print(ext.f)')
    ok(w and not w.partial and #w.targets == 1, 'only READ from it, t is not handed: whole {B.m}: ' .. vim.inspect(w))
end)

-- (CART-1859, the entry points' first piece: every argument handed over — to unknown code, a lost builtin, a host `any`
-- call — names the call it was handed at. A call the solve finds to be unknown code's only later (a member of an
-- unmapped module, load's result) had no site at all: attribution fell back to the files of the objects handed)
test('flowtype: R.handouts names the site and kind of every value handed over (CART-1859)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = tree({ ['m.lua'] = table.concat({
        'local ext = require("notintree")',
        'local t, u, v, w, x = {}, {}, {}, {}, {}',
        'ext.f(t)',
        'local g = load(io.read())',
        'g(u)',
        'load(io.read(), "x", "t", v)',
        'local cw = (function (x) return x end)(coroutine.wrap)', -- (by value through a call: an alias is the builtin since CART-1993)
        'cw(w)',
        'print(vim.fn.get(x, 1))',
        'local function own(p) return p end',
        'own({})',
        'local z = {}',
        't.cb(z)',
        'local env = {}',
        'setfenv(g, env)',
        'local q = {}',
        't.h = ext.f',
        't.h(q)' }, '\n') .. '\n' })
    store.ingest(ts.extract(root))
    store.data.profile = 'nvim'
    local R = flowtype.solve(store, { open = false })
    vim.fn.delete(root, 'rf')
    local function has(kind, site, label)
        for _, h in ipairs(R.handouts) do
            if h.kind == kind and h.site == site and vim.tbl_contains(h.held, label) then return true end
        end
        return false
    end
    local dump = vim.inspect(R.handouts)
    ok(has('call', 'm.lua:2:0', 'tbl:m.lua:1:22'), 'a member of an unmapped module, called: t at its call: ' .. dump)
    ok(has('call', 'm.lua:4:0', 'tbl:m.lua:1:26'), 'load\'s result, called: u at its call: ' .. dump)
    ok(has('load', 'm.lua:3:10', 'type:any'), 'load\'s own argument: ' .. dump)
    ok(has('load', 'm.lua:5:0', 'tbl:m.lua:1:30'), 'load\'s env argument: ' .. dump)
    ok(has('builtin-lost', 'm.lua:7:0', 'tbl:m.lua:1:34'), 'a builtin reached by value with no model: ' .. dump)
    ok(has('host-any', 'm.lua:8:6', 'tbl:m.lua:1:38'), 'a host function\'s `any` result: ' .. dump)
    ok(has('lost-call:tainted', 'm.lua:12:0', 'tbl:m.lua:11:10'), 'a call through a field unknown code may write: ' .. dump)
    ok(has('setfenv', 'm.lua:14:0', 'tbl:m.lua:13:12'), 'the environment set on unknown code: ' .. dump)
    ok(has('lost-call:ext', 'm.lua:17:0', 'tbl:m.lua:15:10'), 'a lost callee that may hold unknown code: ' .. dump)
    for _, h in ipairs(R.handouts) do ok(h.site ~= 'm.lua:10:0', 'the tree\'s own function is handed nothing: ' .. vim.inspect(h)) end
end)

-- (CART-1868: a HANDLER the walk runs — an operator's, a store's __newindex, `#`'s __len, a generic for's iterator — had
-- no site, or inside a call's arguments that call's: `ext.g(t + x)` handed x to __add's handler AT ext.g's call, and a
-- contract on ext.g governed it. Each is keyed at its operator token; a closed function's instance names its calls too)
test('flowtype: a handler the walk runs names its own access as the hand-out site (CART-1868)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = tree({ ['m.lua'] = table.concat({
        'local ext = require("notintree")',
        'local mt = { __add = ext.add, __newindex = ext.set, __len = ext.len }',
        'local t, u, v, w, x = setmetatable({}, mt), {}, {}, {}, {}',
        'local s = t + u',
        't.k = v',
        't[1] = w',
        'local n = #t',
        'function t.fn() end',
        'for _ in ext.iter, t do end',
        'ext.g(t + x)',
        'local function it(st, c) require("notintree").h(st); return nil end',
        'for _ in it, {} do end',
        'setmetatable(_G, { __newindex = ext.gset })',
        'gy = {}' }, '\n') .. '\n' })
    store.ingest(ts.extract(root))
    local R = flowtype.solve(store, { open = false })
    local Rc = flowtype.solve(store, { open = false, contracts = { { id = 'g', site = 'm.lua:9:0', clauses = { 'no-write' }, src = 'test' } } })
    vim.fn.delete(root, 'rf')
    local function has(R_, kind, site, label)
        for _, h in ipairs(R_.handouts) do
            if h.kind == kind and h.site == site and vim.tbl_contains(h.held, label) then return true end
        end
        return false
    end
    local dump = vim.inspect(R.handouts)
    ok(has(R, 'call', 'm.lua:3:12', 'tbl:m.lua:2:44'), 'u, handed to __add: at the `+`: ' .. dump)
    ok(has(R, 'call', 'm.lua:4:2', 'tbl:m.lua:2:48'), 'v, handed to __newindex: at the field stored: ' .. dump)
    ok(has(R, 'call', 'm.lua:5:1', 'tbl:m.lua:2:52'), 'w, through a computed key: at the `[`: ' .. dump)
    ok(has(R, 'call', 'm.lua:6:10', 'tbl:m.lua:2:35'), 't, handed to __len: at the `#`: ' .. dump)
    ok(has(R, 'call', 'm.lua:7:11', 'm.lua::t.fn@7'), 'a function declared into t: at its name: ' .. dump)
    ok(has(R, 'call', 'm.lua:8:6', 'tbl:m.lua:2:35'), 'a generic for over unknown code\'s iterator: at the `in`: ' .. dump)
    ok(has(R, 'call', 'm.lua:9:8', 'tbl:m.lua:2:56') and not has(R, 'call', 'm.lua:9:0', 'tbl:m.lua:2:56'),
        'x, handed to __add inside ext.g\'s arguments: at the `+`, not at ext.g\'s call: ' .. dump)
    ok(has(R, 'call', 'm.lua:10:25', 'tbl:m.lua:11:13'), 'a closed iterator\'s instance names its call: ' .. dump)
    ok(has(R, 'call', 'm.lua:13:0', 'tbl:m.lua:13:5'), 'a global stored through _G\'s __newindex: at its name: ' .. dump)
    for _, h in ipairs(R.handouts) do
        if not h.site then ok(#h.held == 1 and h.held[1] == 'external', 'site-less: unknown code calling back alone: ' .. vim.inspect(h)) end
    end
    -- (a contract on ext.g's call governs what ext.g is handed — not what __add's handler is)
    ok(not has(Rc, 'contract:g', 'm.lua:9:0', 'tbl:m.lua:2:56') and has(Rc, 'call', 'm.lua:9:8', 'tbl:m.lua:2:56'),
        'x stays unknown code\'s at the `+`: ' .. vim.inspect(Rc.handouts))
end)

-- (CART-1872: a SITE CONTRACT HOLDS AT A LOST CALL. `t.cb(z)` calls through a field of t, which unknown code holds and
-- may write: the call is lost, and it had handed z to every escaped function whatever the contract at its site said —
-- on self, contracting every hand-out site won 0 answers. The contract now governs it: z goes to the contract's code
-- alone; a function among the arguments is called back unless no-callback)
test('flowtype: a site contract holds at a lost call (CART-1872)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = tree({ ['m.lua'] = table.concat({
        'local ext = require("notintree")',
        'local A, B = {}, {}',
        'function A.m(self) return 1 end',
        'function B.m(self) return 2 end',
        'local t = {}',
        'ext.f(t)',
        'local z = { k = setmetatable({}, { __index = A }) }',
        't.cb(z)',
        'local r = z.k:m()',
        'local w = { k = setmetatable({}, { __index = A }) }',
        'local function h(p) return p.k:m() end',
        'h(w)',
        't.cb2(h)' }, '\n') .. '\n' })
    store.ingest(ts.extract(root))
    local function con(cls) return { { id = 'cb', site = 'm.lua:7:0', clauses = cls, src = 'test' }, { id = 'cb2', site = 'm.lua:12:0', clauses = cls, src = 'test' } } end
    local R0 = flowtype.solve(store, { open = false })
    local R = flowtype.solve(store, { open = false, contracts = con({ 'no-write', 'no-callback' }) })
    local Rcb = flowtype.solve(store, { open = false, contracts = con({ 'no-write' }) })
    vim.fn.delete(root, 'rf')
    local callrec = require 'cartograph.callrec'
    local function call(full) for _, c in ipairs(store.data.calls) do if callrec.full(c) == full then return c end end end
    local v0, v = R0.verdict(call('z.k:m')), R.verdict(call('z.k:m'))
    ok(v0 and v0.partial, 'no contract: z is handed to whatever t.cb may hold: partial')
    ok(v and not v.partial and v.kind == 'exact' and table.concat(v.targets, ',') == 'm.lua::A.m@2', 'both lost calls under contract: whole {A.m}: ' .. vim.inspect(v))
    eq(R.assumes(call('z.k:m')), { 'cb', 'cb2' }, 'z.k:m stands on both contracts')
    local kinds = {}
    for _, h in ipairs(R.handouts) do if h.site == 'm.lua:7:0' then kinds[h.kind] = true end end
    ok(kinds['contract:cb'] and not kinds['lost-call:tainted'], 'the lost call\'s hand-out is the contract\'s: ' .. vim.inspect(kinds))
    local led = {}
    for _, e in ipairs(R.entry_contracts) do led[e.id] = e end
    eq(led['cb'].sites, { 'm.lua:7:0' }, 'the contract met its lost call')
    -- (no-write alone: the contract's code may call h back with anything — p.k:m is partial, and so, through h, is z.k:m)
    ok(Rcb.verdict(call('p.k:m')).partial, 'h called back with unknown arguments: p.k:m partial')
    -- (past CAP the contract lapses: a SATURATED callee is the analysis's own loss — any tree function — not unknown code)
    root = tree({ ['m.lua'] = table.concat({
        'local ext = require("notintree")',
        'local t = {}',
        'ext.f(t)',
        'local g = t.cb',
        'g = function() end',
        'g = function() end',
        'g = function() end',
        'local y = {}',
        'g(y)' }, '\n') .. '\n' })
    store.ingest(ts.extract(root))
    local cap = flowtype.CAP
    flowtype.CAP = 2
    local okk, Rs = pcall(flowtype.solve, store, { open = false, contracts = { { id = 'g', site = 'm.lua:8:0', clauses = { 'no-write', 'no-callback' }, src = 'test' } } })
    flowtype.CAP = cap
    vim.fn.delete(root, 'rf')
    ok(okk, tostring(Rs))
    kinds = {}
    for _, h in ipairs(Rs.handouts) do if h.site == 'm.lua:8:0' then kinds[h.kind] = true end end
    ok(kinds['lost-call:saturated'] and not kinds['contract:g'], 'a saturated callee hands y over past the contract: ' .. vim.inspect(kinds))
end)

-- (CART-1860: the entry-points report's attribution — a partial answer's taint walked back to its seed, and the seed's
-- object to the hand-out that let it go: the call that handed it to unknown code, the lost builtin that took it. The
-- seeds had ended at a reason string, which names no site)
test('flowtype: R.entry_of names the hand-out a partial answer first traces to (CART-1860)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = tree({ ['m.lua'] = table.concat({
        'local ext = require("notintree")',
        'local A, B = {}, {}',
        'function A.m(self) return 1 end',
        'function B.m(self) return 2 end',
        'local t = { k = setmetatable({}, { __index = A }) }',
        'ext.f(t)',
        'local r1 = t.k:m()',
        'local function cb(p) return p:m() end',
        'cb(setmetatable({}, { __index = A }))',
        'local cw = (function (x) return x end)(coroutine.wrap)', -- (by value through a call: an alias is the builtin since CART-1993)
        'cw(cb)',
        'local w = { k = setmetatable({}, { __index = A }) }',
        'cw(w)',
        'local r2 = w.k:m()',
        'local C, D = {}, {}',
        'function C.n(self) return 3 end',
        'function D.n(self) return 4 end',
        'local own = setmetatable({}, { __index = C })',
        'local r3 = own:n()',
        'local kk = io.read()',
        'local r4 = t[kk]:m()' }, '\n') .. '\n' })
    store.ingest(ts.extract(root))
    local callrec = require 'cartograph.callrec'
    local function at(R, full)
        for _, c in ipairs(store.data.calls) do if callrec.full(c) == full then return R.verdict(c) end end
    end
    local R0 = flowtype.solve(store, { open = false })
    local R = flowtype.solve(store, { open = false, explain = true })
    vim.fn.delete(root, 'rf')
    for _, full in ipairs({ 't.k:m', 'p:m', 'w.k:m', 'own:n' }) do
        local v0, v = at(R0, full), at(R, full)
        ok(v ~= nil, full .. ' has an answer')
        eq(v and v.partial or false, v0 and v0.partial or false, full .. ': partial with explain off as on')
    end
    local function entry(full) local e = R.entry_of(at(R, full)); return e, vim.inspect(e) end
    local e, d = entry('t.k:m')
    ok(e and e.cause == 'unknown-code' and e.dir == 'out' and vim.deep_equal(e.sites, { 'call m.lua:5:0' }), 'a field unknown code may write: the call that handed t over: ' .. d)
    e, d = entry('p:m')
    ok(e and e.cause == 'builtin-lost' and e.dir == 'in' and vim.deep_equal(e.sites, { 'builtin-lost m.lua:10:0' }), 'a parameter of a function a lost builtin took: its call, passing IN: ' .. d)
    e, d = entry('w.k:m')
    ok(e and e.cause == 'builtin-lost' and e.dir == 'out' and vim.deep_equal(e.sites, { 'builtin-lost m.lua:12:0' }), 'a field of what a lost builtin took: its call: ' .. d)
    e, d = entry('t[kk]:m')
    ok(e and e.cause == 'unknown-code' and vim.deep_equal(e.sites, { 'call m.lua:5:0' }), 'a dynamic read of what unknown code holds — the outside writes any field of what escaped: the call: ' .. d)
    eq(R.entry_of(at(R, 'own:n')), nil, 'a whole answer has no entry')
    local cl = R.xclosure()
    ok((cl['call m.lua:5:0'] or 0) >= 3, 't, its k and k\'s metatable: ' .. vim.inspect(cl))
    -- (a chain that ends at a SATURATED port: the analysis's own loss, named by the port — no entry site)
    root = tree({ ['m.lua'] = table.concat({
        'local A, B = {}, {}',
        'function A.m(self) return 1 end',
        'function B.m(self) return 2 end',
        'local function id(x) return x end',
        'id({}); id({}); id({})',
        'local s = id({}) or setmetatable({}, { __index = A })',
        'local r = s:m()' }, '\n') .. '\n' })
    store.ingest(ts.extract(root))
    local cap = flowtype.CAP
    flowtype.CAP = 2
    R = flowtype.solve(store, { open = false, explain = true })
    flowtype.CAP = cap
    vim.fn.delete(root, 'rf')
    e, d = entry('s:m')
    ok(e and e.cause == 'saturated' and e.sites == nil and tostring(e.at):match('^a:m%.lua::id@3:1') ~= nil, 'saturated past CAP: the port: ' .. d)
    -- (an object saturation reached FIRST and unknown code was handed after: its hand-out — the root no refinement of
    -- the solve removes)
    root = tree({ ['m.lua'] = table.concat({
        'local ext = require("notintree")',
        'local A, B = {}, {}',
        'function A.m(self) return 1 end',
        'function B.m(self) return 2 end',
        'local function id(x) return x end',
        'id({}); id({})',
        'local o = { k = setmetatable({}, { __index = A }) }',
        'id(o)',
        'ext.f(o)',
        'local kk = io.read()',
        'local r = o[kk]:m()' }, '\n') .. '\n' })
    store.ingest(ts.extract(root))
    flowtype.CAP = 2
    R = flowtype.solve(store, { open = false, explain = true })
    flowtype.CAP = cap
    vim.fn.delete(root, 'rf')
    e, d = entry('o[kk]:m')
    ok(e and e.cause == 'unknown-code' and vim.deep_equal(e.sites, { 'call m.lua:8:0' }), 'saturated first, then handed to unknown code: the call: ' .. d)
    -- (a lost builtin's RESULT read by the answer — vimruntime's `pcall(require, 'string.buffer')`: the call's site)
    root = tree({ ['m.lua'] = table.concat({
        'local A, B = {}, {}',
        'function A.m(self) return 1 end',
        'function B.m(self) return 2 end',
        'local okk, lib = pcall(require, "notintree2")',
        'local u = lib or setmetatable({}, { __index = A })',
        'local r = u:m()' }, '\n') .. '\n' })
    store.ingest(ts.extract(root))
    R = flowtype.solve(store, { open = false, explain = true })
    vim.fn.delete(root, 'rf')
    e, d = entry('u:m')
    ok(e and e.cause == 'builtin-lost' and vim.deep_equal(e.sites, { 'builtin-lost m.lua:3:17' }), 'a lost builtin\'s result: its call: ' .. d)
    -- (a host function's `any` result: what it was handed escapes, and the result is tainted — each names the call)
    root = tree({ ['m.lua'] = table.concat({
        'local A, B = {}, {}',
        'function A.m(self) return 1 end',
        'function B.m(self) return 2 end',
        'local hh = { k = setmetatable({}, { __index = A }) }',
        'local y = vim.fn.get(hh, 1)',
        'local r = hh.k:m()',
        'local bb = setmetatable({}, { __index = A })',
        'local y2 = vim.fn.get({ bb }, 1)',
        'local u = y2 or setmetatable({}, { __index = A })',
        'local r2 = u:m()' }, '\n') .. '\n' })
    store.ingest(ts.extract(root))
    store.data.profile = 'nvim'
    R = flowtype.solve(store, { open = false, explain = true })
    vim.fn.delete(root, 'rf')
    e, d = entry('hh.k:m')
    ok(e and e.cause == 'host-any' and e.dir == 'out' and vim.deep_equal(e.sites, { 'host-any m.lua:4:10' }), 'a field of what a host `any` call was handed: its call: ' .. d)
    e, d = entry('u:m')
    ok(e and e.cause == 'host-any' and vim.deep_equal(e.sites, { 'host-any m.lua:7:11' }), 'a host `any` result: its call: ' .. d)
end)

-- (CART-1877: AN UNKNOWN LOOKUP. A receiver of tree objects whose member lookup is unknown had no verdict and no
-- R.unknown_of: unknown code's value read as the member (t1.m = ext.f) — its arrival at the field, back to the require;
-- a field past CAP 2 (t2.m holds 3 functions); a function stored under a computed key (t3[k]); a function the graph has
-- no node for (loaded text); a string method the tree stored from unknown code. Invariant: every unknown answer gets a
-- cause)
test('flowtype: an answer whose member LOOKUP is unknown is attributed (CART-1877)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = tree({ ['m.lua'] = table.concat({
        'local ext = require("notintree")',
        'local A, B = {}, {}',
        'function A.m(self) return 1 end',
        'function B.m(self) return 2 end',
        'local t1 = setmetatable({}, { __index = A })',
        't1.m = ext.f',
        'local function u1() return t1:m() end',
        'local t2 = setmetatable({}, { __index = B })',
        't2.m = function () return 1 end',
        't2.m = function () return 2 end',
        't2.m = function () return 3 end',
        'local function u2() return t2:m() end',
        'local t3 = setmetatable({}, { __index = A })',
        'local function put(k) t3[k] = function () return 4 end end',
        'local function u3() return t3:m() end',
        'local L = load("return { m = function (self) return 3 end }")()',
        'local t4 = setmetatable({}, { __index = L })',
        'local function u4() return t4:m() end',
        'function A.zz(self) return 1 end',
        'function B.zz(self) return 2 end',
        'string.zz = ext.f',
        'local s = "x"',
        'local function u5() return s:zz() end' }, '\n') .. '\n' })
    store.ingest(ts.extract(root))
    local callrec = require 'cartograph.callrec'
    local function call(full) for _, c in ipairs(store.data.calls) do if callrec.full(c) == full then return c end end end
    local cap = flowtype.CAP
    flowtype.CAP = 2
    local okk, err = pcall(function ()
        local R = flowtype.solve(store, { open = false, ctx = false, explain = true })
        for _, m in ipairs({ 't1:m', 't2:m', 't3:m', 't4:m' }) do eq(R.verdict(call(m)), nil, m .. ' has no verdict') end
        local u = R.unknown_of(call('t1:m'))
        ok(u and u.cause == 'unknown-code' and u.lookup == 'member' and u.root == 'require' and u.sites and u.sites[1] == 'require m.lua:0:12',
            'unknown code\'s value read as the member: back to the require ' .. vim.inspect(u))
        u = R.unknown_of(call('t2:m'))
        ok(u and u.cause == 'lookup' and u.lookup == 'lookup-saturated' and u.at == 'field tbl:m.lua:7:24.m', 'the field past CAP ' .. vim.inspect(u))
        u = R.unknown_of(call('t3:m'))
        ok(u and u.cause == 'lookup' and u.lookup == 'computed-key' and u.at == 'field tbl:m.lua:12:24.[]', 'the computed-key field ' .. vim.inspect(u))
        u = R.unknown_of(call('t4:m'))
        ok(u and u.cause == 'lookup' and u.lookup == 'unmapped-function' and tostring(u.at):match('^ts:load:m%.lua:15:') ~= nil,
            'the function with no node ' .. vim.inspect(u))
        u = R.unknown_of(call('s:zz'))
        ok(u and u.lookup == 'member' and u.root == 'require', 'a string\'s method the tree stored from unknown code: back to the require ' .. vim.inspect(u))
        local n = 0
        for _, c in ipairs(store.data.calls) do if R.unknown_of(c) then n = n + 1 end end
        eq(n, R.stats.unknown, 'every unknown answer has a cause')
        eq(n, 5, 'the five lookups')
    end)
    flowtype.CAP = cap
    vim.fn.delete(root, 'rf')
    assert(okk, err)
end)

-- (CART-1866: EVERY ROOT. R.entry_of's `sites` follow the closure's spanning tree — one witness route per answer; `all`
-- lists every hand-out whose object reaches the answer's object, back over fields and prototypes: x is reached from r1
-- (a field), r2 (a field of a field) and p (x is its prototype); y only from its own hand-out)
test('flowtype: R.entry_of lists every hand-out that reaches an answer, not one witness (CART-1866)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = tree({ ['m.lua'] = table.concat({
        'local ext = require("notintree")',
        'local A, B = {}, {}',
        'function A.m(self) return 1 end',
        'function B.m(self) return 2 end',
        'local x = { k = setmetatable({}, { __index = A }) }',
        'local r1 = { x = x }',
        'local r2 = { y = { z = x } }',
        'ext.f(r1)',
        'ext.g(r2)',
        'local a1 = x.k:m()',
        'local y = { k = setmetatable({}, { __index = B }) }',
        'ext.h(y)',
        'local a2 = y.k:m()',
        'local p = setmetatable({}, { __index = x })',
        'ext.p(p)' }, '\n') .. '\n' })
    store.ingest(ts.extract(root))
    local callrec = require 'cartograph.callrec'
    local function at(R, full) for _, c in ipairs(store.data.calls) do if callrec.full(c) == full then return R.verdict(c) end end end
    local R = flowtype.solve(store, { open = false, explain = true })
    vim.fn.delete(root, 'rf')
    local e = R.entry_of(at(R, 'x.k:m'))
    eq(e and e.all, { 'call m.lua:14:0', 'call m.lua:7:0', 'call m.lua:8:0' }, 'x: through a field, a field of a field, a prototype')
    eq(e and #e.sites, 1, 'the witness is one of them')
    e = R.entry_of(at(R, 'y.k:m'))
    eq(e and e.all, { 'call m.lua:11:0' }, 'y: its own hand-out alone')
    -- (a PROTOTYPE alone: p's metatable field is past CAP 2, so no field route reaches x — its prototype link does)
    root = tree({ ['m.lua'] = table.concat({
        'local ext = require("notintree")',
        'local A, B = {}, {}',
        'function A.m(self) return 1 end',
        'function B.m(self) return 2 end',
        'local x = { k = setmetatable({}, { __index = A }) }',
        'local p = {}',
        'setmetatable(p, { __index = x })',
        'setmetatable(p, { __index = {} })',
        'setmetatable(p, { __index = {} })',
        'ext.p(p)',
        'local a1 = x.k:m()' }, '\n') .. '\n' })
    store.ingest(ts.extract(root))
    local cap = flowtype.CAP
    flowtype.CAP = 2
    local okk, R2 = pcall(flowtype.solve, store, { open = false, explain = true })
    e = okk and R2.entry_of(at(R2, 'x.k:m'))
    flowtype.CAP = cap
    vim.fn.delete(root, 'rf')
    assert(okk, R2)
    eq(e and e.all, { 'call m.lua:9:0' }, 'reached through the prototype link alone')
end)

-- (CART-1861: ENTRY CONTRACTS — a declared promise about the unknown code at one entry point, by the MODULE a require
-- the tree cannot map loads or by the SITE that hands values over. What it is handed does not escape there; the answers
-- it makes whole cite it, R.assumes, exactly: dropping that contract alone changes the answer)
test('flowtype: an entry contract makes whole what unknown code was handed, and every answer it makes whole cites it (CART-1861)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = tree({ ['m.lua'] = table.concat({
        'local lpeg = require("lpeg")',
        'local ju = require("jit.util")',
        'local ext = require("notintree")',
        'local A, B = {}, {}',
        'function A.m(self) return 1 end',
        'function B.m(self) return 2 end',
        'local C, D = {}, {}',
        'function C.n(self) return 3 end',
        'function D.n(self) return 4 end',
        'local E, F = {}, {}',
        'function E.o(self) return 5 end',
        'function F.o(self) return 6 end',
        'local G, H = {}, {}',
        'function G.p(self) return 7 end',
        'function H.p(self) return 8 end',
        'local t = { k = setmetatable({}, { __index = A }) }',
        'lpeg.match(t)',
        'local r1 = t.k:m()',
        'local u = { k = setmetatable({}, { __index = C }) }',
        'ext.f(u)',
        'local r2 = u.k:n()',
        'local w = { k = setmetatable({}, { __index = E }) }',
        'lpeg.match(w)',
        'ext.g(w)',
        'local r3 = w.k:o()',
        'local v = { k = setmetatable({}, { __index = G }) }',
        'ju.funcinfo(v)',
        'local r4 = v.k:p()',
        'local I, J = {}, {}',
        'function I.z(self) return 9 end',
        'function J.z(self) return 10 end',
        'local function cb(q) return q:z() end',
        'cb(setmetatable({}, { __index = I }))',
        'lpeg.Cmt(cb)',
        'local K, L = {}, {}',
        'function K.y(self) return 11 end',
        'function L.y(self) return 12 end',
        'local env = { k = setmetatable({}, { __index = K }) }',
        'setfenv(ext.h, env)',
        'local r6 = env.k:y()',
        'local pat = lpeg.P("a")',
        'local r7 = pat:m()',
        'local M1, M2 = {}, {}',
        'function M1.x(self) return 13 end',
        'function M2.x(self) return 14 end',
        'local function rd(q) return q:x() end',
        'rd(setmetatable({}, { __index = M1 }))',
        'load(rd)',
        'ju.funcinfo(lpeg)',
        'local mix = (os.time() > 0) and lpeg.P("b") or setmetatable({}, { __index = A })',
        'local r8 = mix:m()',
        'local holder = (os.time() > 0) and { m = lpeg.match } or setmetatable({}, { __index = A })',
        'local r9 = holder:m()' }, '\n') .. '\n' })
    store.ingest(ts.extract(root))
    local callrec = require 'cartograph.callrec'
    local function call(full) for _, c in ipairs(store.data.calls) do if callrec.full(c) == full then return c end end end
    local LPEG = { id = 'lpeg-reads', module = 'lpeg', clauses = { 'no-write', 'no-callback' }, src = 'the lpeg manual' }
    local ALL = {
        LPEG,
        { id = 'ext-f', site = 'm.lua:19:0', clauses = { 'no-write', 'no-callback' }, src = 'a test' },
        { id = 'ext-g', site = 'm.lua:23:0', clauses = { 'no-write' }, src = 'a test' },
        { id = 'fenv', site = 'm.lua:38:0', clauses = { 'no-write' }, src = 'a test' },
        { id = 'ld', site = 'm.lua:47:0', clauses = { 'no-write', 'no-callback' }, src = 'a test' },
        { id = 'nowhere', site = 'm.lua:99:0', clauses = { 'no-write' }, src = 'a test' },
    }
    local R0 = flowtype.solve(store, { open = false })
    local R = flowtype.solve(store, { open = false, contracts = ALL })
    local Rcb = flowtype.solve(store, { open = false, contracts = { { id = 'lpeg-calls', module = 'lpeg', clauses = { 'no-write' }, src = 'the lpeg manual' } } })
    for _, full in ipairs({ 't.k:m', 'u.k:n', 'w.k:o', 'v.k:p', 'env.k:y' }) do
        local v = R0.verdict(call(full))
        ok(v and v.partial, full .. ' is partial without a contract: ' .. vim.inspect(v))
    end
    local function whole(Rx, full) local v = Rx.verdict(call(full)); return v ~= nil and not v.partial, vim.inspect(v) end
    -- (lpeg's own value is handed to jit.util too: like EXT it is no object unknown code can write — it does not escape)
    local w, d = whole(R, 't.k:m'); ok(w, 'handed only to lpeg, under its module contract: whole ' .. d)
    eq(R.assumes(call('t.k:m')), { 'lpeg-reads' }, 't.k:m stands on lpeg\'s contract alone')
    w, d = whole(R, 'u.k:n'); ok(w, 'handed only at a site under contract: whole ' .. d)
    -- (on its site's alone: a callback handed out elsewhere that returns what unknown code called it with no longer makes
    -- EXT escape — every member of EXT a callee the solve lost, the call at the site handing u over all the same, CART-1870)
    eq(R.assumes(call('u.k:n')), { 'ext-f' }, 'u.k:n stands on its site\'s contract alone')
    w, d = whole(R, 'w.k:o'); ok(w, 'handed to lpeg and at a site, both under contract: whole ' .. d)
    eq(R.assumes(call('w.k:o')), { 'ext-g', 'lpeg-reads' }, 'w.k:o stands on both its contracts')
    w, d = whole(R, 'env.k:y'); ok(w, 'the environment setfenv handed at a site under contract: whole ' .. d)
    eq(R.assumes(call('env.k:y')), { 'fenv' }, 'env.k:y stands on the setfenv site\'s contract')
    eq(R.verdict(call('q:x')) and R.verdict(call('q:x')).kind, 'exact', 'a load under no-callback does not call its reader')
    eq(R0.verdict(call('q:x')), nil, 'without it the reader is called with unknown arguments')
    eq(R.assumes(call('q:x')), { 'ld' }, 'q:x stands on the load site\'s contract')
    eq(R.verdict(call('pat:m')), nil, 'what lpeg returns is lpeg\'s code: unknown, its contract says nothing of it')
    eq(R.verdict(call('mix:m')), nil, 'a receiver that may hold lpeg\'s value is unknown, beside a tree object')
    eq(R.verdict(call('holder:m')), nil, 'a member that may be lpeg\'s value is an unknown target')
    ok(R.verdict(call('v.k:p')).partial, 'jit.util has no contract: v.k:p stays partial')
    eq(R.assumes(call('v.k:p')), nil, 'a partial answer cites nothing')
    for _, cc in ipairs(store.data.calls) do eq(R.costs(cc), nil, 'under CAP no contract here costs an answer: ' .. tostring(callrec.full(cc))) end
    -- (no-callback both ways: lpeg may call cb with unknown arguments unless its contract says it does not)
    eq(R.verdict(call('q:z')) and R.verdict(call('q:z')).kind, 'exact', 'no-callback: cb is called only by the tree')
    eq(Rcb.verdict(call('q:z')), nil, 'no-write alone: lpeg calls cb, q may be unknown code\'s value')
    w = whole(Rcb, 't.k:m'); ok(w, 'no-write alone still keeps t from escaping')
    -- (the LEDGER: every contract in force, where it met the tree; one that met nothing is listed, unmet)
    local led = {}
    for _, e in ipairs(R.entry_contracts) do led[e.id] = e end
    -- (and m.lua:23:0, ext.g: unknown code holds lpeg's value — jit.util was handed it — so what unknown code returns may
    -- be it, and each callee there is governed by its own contract)
    eq(led['lpeg-reads'].sites, { 'm.lua:16:0', 'm.lua:22:0', 'm.lua:23:0', 'm.lua:33:0', 'm.lua:40:12', 'm.lua:41:11', 'm.lua:49:32', 'm.lua:50:11', 'm.lua:52:11' },
        'lpeg\'s contract met its calls, a method of its value\'s among them')
    eq(led['ext-f'].sites, { 'm.lua:19:0' }, 'the site contract met its site')
    ok(led['nowhere'].met == false and #led['nowhere'].sites == 0, 'a contract no site of the tree is listed, unmet')
    ok(led['lpeg-reads'].dir == 'suppress' and led['lpeg-reads'].basis == 'declared' and led['lpeg-reads'].src == 'the lpeg manual', 'CART-1071\'s record: ' .. vim.inspect(led['lpeg-reads']))
    -- (the hand-outs a contract governed are its rows, not unknown code's)
    local kinds = {}
    for _, h in ipairs(R.handouts) do if h.site == 'm.lua:19:0' then kinds[h.kind] = true end end
    ok(kinds['contract:ext-f'] and not kinds['call'], 'the site\'s hand-out is the contract\'s: ' .. vim.inspect(kinds))
    -- (M.of keys its cache on the contracts in force)
    local Ra, Rb = flowtype.of(store, { open = false }), flowtype.of(store, { open = false, contracts = { LPEG } })
    ok(Ra ~= Rb and Ra.verdict(call('t.k:m')).partial and not Rb.verdict(call('t.k:m')).partial, 'another contract set is another solve')
    -- (a contract is refused, never ignored, when it is not one)
    local function refused(c, pat)
        local okk, err = pcall(flowtype.solve, store, { open = false, contracts = { c } })
        ok(not okk and tostring(err):find(pat, 1, true) ~= nil, pat .. ': ' .. tostring(err))
    end
    refused({ id = 'x', module = 'lpeg', clauses = { 'no-write' } }, '`src` is required')
    refused({ id = 'x', module = 'lpeg', clauses = { 'no-callback' }, src = 's' }, 'no-callback needs no-write')
    refused({ id = 'x', module = 'lpeg', clauses = { 'no-read' }, src = 's' }, 'unknown clause "no-read"')
    refused({ id = 'x', site = '-', clauses = { 'no-write' }, src = 's' }, 'CART-1868')
    refused({ id = 'x', module = 'lpeg', site = 'm.lua:1:0', clauses = { 'no-write' }, src = 's' }, 'exactly one of')
    refused({ id = 'x', module = 'lpeg', clauses = { 'no-write' }, src = 's', dir = 'produce' }, 'unknown field "dir"')
    vim.fn.delete(root, 'rf')
end)

-- (CART-1875: WHAT A CONTRACT COSTS. Past CAP a contract moves saturation both ways (CART-1874): the unknown-code hub
-- holds what unknown code is handed — 5 functions here, past CAP 4. lpeg's no-callback contract keeps its 3 off it,
-- the hub falls under CAP, and unknown code now calls s's setter with EXT: `s.k:m()`, partial without the contract, has
-- no verdict under it. R.costs lists it under the contract — beside R.assumes, from the same drop-one solves)
test('flowtype: an answer less known under a contract than without it lists the contract it costs (CART-1875)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = tree({ ['m.lua'] = table.concat({
        'local lpeg = require("lpeg")',
        'local ext = require("notintree")',
        'local A, B = {}, {}',
        'function A.m(self) return 1 end',
        'function B.m(self) return 2 end',
        'local s = { k = setmetatable({}, { __index = A }) }',
        'ext.h(function (q) s.k = q end)',
        'lpeg.Cmt(function () return 1 end)',
        'lpeg.Cmt(function () return 2 end)',
        'lpeg.Cmt(function () return 3 end)',
        'ext.h(function () return 4 end)',
        'local function use() return s.k:m() end',
        'local t = { k = setmetatable({}, { __index = B }) }',
        'lpeg.match(t)',
        'local function use2() return t.k:m() end' }, '\n') .. '\n' })
    store.ingest(ts.extract(root))
    local callrec = require 'cartograph.callrec'
    local function call(full) for _, c in ipairs(store.data.calls) do if callrec.full(c) == full then return c end end end
    local LPEG = { id = 'lpeg-reads', module = 'lpeg', clauses = { 'no-write', 'no-callback' }, src = 'the lpeg manual' }
    local cap = flowtype.CAP
    flowtype.CAP = 4 -- (R.costs solves again on its first call: the cap holds until then)
    local okk, err = pcall(function ()
        local R0 = flowtype.solve(store, { open = false })
        local R = flowtype.solve(store, { open = false, contracts = { LPEG } })
        local v0 = R0.verdict(call('s.k:m'))
        ok(v0 and v0.partial and v0.kind == 'exact', 'without the contract the hub is past CAP: s.k:m partial ' .. vim.inspect(v0))
        eq(R.verdict(call('s.k:m')), nil, 'under it the hub is not, and unknown code calls the setter with EXT')
        eq(R.costs(call('s.k:m')), { 'lpeg-reads' }, 'the answer it lost is listed under the contract')
        eq(R.assumes(call('s.k:m')), nil, 'and stands on nothing')
        local v = R.verdict(call('t.k:m'))
        ok(v and not v.partial, 'what was handed only to lpeg is whole under its contract ' .. vim.inspect(v))
        eq(R.assumes(call('t.k:m')), { 'lpeg-reads' }, 'and stands on it')
        eq(R.costs(call('t.k:m')), nil, 'an answer the contract made whole is no cost')
        eq(R0.costs(call('s.k:m')), nil, 'no contract, no cost')
        eq(R.gains(call('s.k:m')), nil, 'a loss is no gain')
        eq(R.gains(call('t.k:m')), nil, 'a whole answer is in R.assumes, not R.gains')
    end)
    flowtype.CAP = cap
    vim.fn.delete(root, 'rf')
    assert(okk, err)
    -- (a WHOLE answer it costs: under the contract the hub calls `keep` with EXT, `keep`'s parameter — 4 tables and EXT
    -- — passes CAP 4 and escapes x: x.k:m, whole without the contract, is partial under it)
    root = tree({ ['m.lua'] = table.concat({
        'local lpeg = require("lpeg")',
        'local ext = require("notintree")',
        'local A, B = {}, {}',
        'function A.m(self) return 1 end',
        'function B.m(self) return 2 end',
        'lpeg.Cmt(function () return 1 end)',
        'lpeg.Cmt(function () return 2 end)',
        'lpeg.Cmt(function () return 3 end)',
        'ext.h(function () return 4 end)',
        'local function keep(q) local y = q end',
        'local x = { k = setmetatable({}, { __index = A }) }',
        'keep(x); keep({}); keep({}); keep({})',
        'ext.h(keep)',
        'local function use() return x.k:m() end' }, '\n') .. '\n' })
    store.ingest(ts.extract(root))
    flowtype.CAP = 4
    okk, err = pcall(function ()
        local R0 = flowtype.solve(store, { open = false })
        local R = flowtype.solve(store, { open = false, contracts = { LPEG } })
        local v0, v = R0.verdict(call('x.k:m')), R.verdict(call('x.k:m'))
        ok(v0 and not v0.partial, 'without the contract x.k:m is whole ' .. vim.inspect(v0))
        ok(v and v.partial, 'under it x escaped through keep\'s saturated parameter: partial ' .. vim.inspect(v))
        eq(R.costs(call('x.k:m')), { 'lpeg-reads' }, 'a whole answer made partial is a cost too')
        eq(R.gains(call('x.k:m')), nil, 'partial under it, but known without it: no gain')
    end)
    flowtype.CAP = cap
    vim.fn.delete(root, 'rf')
    assert(okk, err)
end)

-- (CART-1876: A PARTIAL GAIN. Unknown code calls the setter handed to lpeg with EXT: without lpeg's no-callback contract
-- t.k may hold it and `t.k:m()` has no verdict. Under it t.k holds A's object only, but t escaped through keep's
-- parameter (5 tables, past CAP 4): partial. Neither whole (R.assumes) nor less known (R.costs): R.gains)
test('flowtype: a partial answer a contract gave its verdict lists the contract (CART-1876)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = tree({ ['m.lua'] = table.concat({
        'local lpeg = require("lpeg")',
        'local A, B = {}, {}',
        'function A.m(self) return 1 end',
        'function B.m(self) return 2 end',
        'local function keep(q) local y = q end',
        'local t = { k = setmetatable({}, { __index = A }) }',
        'keep(t); keep({}); keep({}); keep({}); keep({})',
        'lpeg.Cmt(function (q) t.k = q end)',
        'local function use() return t.k:m() end' }, '\n') .. '\n' })
    store.ingest(ts.extract(root))
    local callrec = require 'cartograph.callrec'
    local function call(full) for _, c in ipairs(store.data.calls) do if callrec.full(c) == full then return c end end end
    local LPEG = { id = 'lpeg-reads', module = 'lpeg', clauses = { 'no-write', 'no-callback' }, src = 'the lpeg manual' }
    local cap = flowtype.CAP
    flowtype.CAP = 4 -- (R.gains solves again on its first call: the cap holds until then)
    local okk, err = pcall(function ()
        local R0 = flowtype.solve(store, { open = false })
        local R = flowtype.solve(store, { open = false, contracts = { LPEG } })
        eq(R0.verdict(call('t.k:m')), nil, 'without the contract lpeg may call the setter with EXT: no verdict')
        local v = R.verdict(call('t.k:m'))
        ok(v and v.partial and v.kind == 'exact', 'under it t.k holds A\'s object, t escaped through keep: partial ' .. vim.inspect(v))
        eq(R.gains(call('t.k:m')), { 'lpeg-reads' }, 'the verdict it gave is listed under the contract')
        eq(R.assumes(call('t.k:m')), nil, 'not whole: stands on nothing')
        eq(R.costs(call('t.k:m')), nil, 'more known: no cost')
        eq(R0.gains(call('t.k:m')), nil, 'no contract, no gain')
    end)
    flowtype.CAP = cap
    vim.fn.delete(root, 'rf')
    assert(okk, err)
    -- (without keep(t) the contract makes the answer WHOLE: R.assumes, not R.gains)
    root = tree({ ['m.lua'] = table.concat({
        'local lpeg = require("lpeg")',
        'local A, B = {}, {}',
        'function A.m(self) return 1 end',
        'function B.m(self) return 2 end',
        'local t = { k = setmetatable({}, { __index = A }) }',
        'lpeg.Cmt(function (q) t.k = q end)',
        'local function use() return t.k:m() end' }, '\n') .. '\n' })
    store.ingest(ts.extract(root))
    flowtype.CAP = 4
    okk, err = pcall(function ()
        local R = flowtype.solve(store, { open = false, contracts = { LPEG } })
        local v = R.verdict(call('t.k:m'))
        ok(v and not v.partial, 'whole under the contract ' .. vim.inspect(v))
        eq(R.assumes(call('t.k:m')), { 'lpeg-reads' }, 'stands on it')
        eq(R.gains(call('t.k:m')), nil, 'a whole answer is no partial gain')
    end)
    flowtype.CAP = cap
    vim.fn.delete(root, 'rf')
    assert(okk, err)
end)

-- (CART-1867: AN UNKNOWN ANSWER'S ENTRY. A receiver that may hold unknown code's own value has no verdict and no taint
-- path; R.unknown_of walks that value's first arrival back to the root the solve made it at — the call of unknown code
-- that returned it, the require of a module outside the tree, a dynamic _G[k] read, unknown code calling a tree
-- function back — and the hand-out site that names; a receiver past CAP is `saturated`. Explain on; the bitset path too)
test('flowtype: an unknown answer traces unknown code\'s value back to the call, require or call-back that made it (CART-1867)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = tree({ ['m.lua'] = table.concat({
        'local ext = require("notintree")',
        'local A, B = {}, {}',
        'function A.m(self) return 1 end',
        'function B.m(self) return 2 end',
        'local r = ext.f()',
        'local function u1() return r:m() end',
        'local function u2() return ext.g:m() end',
        'local h = { k = setmetatable({}, { __index = A }) }',
        'if os.time() > 0 then h.k = ext.mk(1) end',
        'if os.time() > 1 then h.k = setmetatable({}, { __index = B }) end',
        'local function u3() return h.k:m() end',
        'local d = _G[("x"):upper()]',
        'local function u4() return d:m() end',
        'local w = setmetatable({}, { __index = B })',
        'local function u5() return w:m() end',
        'local function u6(z) return z:m() end',
        'u6(setmetatable({}, { __index = A })); u6(setmetatable({}, { __index = B }))' }, '\n') .. '\n' })
    store.ingest(ts.extract(root))
    local callrec = require 'cartograph.callrec'
    local function call(full) for _, c in ipairs(store.data.calls) do if callrec.full(c) == full then return c end end end
    local function pick(u) return u and { cause = u.cause, root = u.root, sites = u.sites, dir = u.dir } end
    local cap, big = flowtype.CAP, flowtype.BIG
    local okk, err = pcall(function ()
        for _, b in ipairs({ big, 1 }) do -- (1: a set of 3 objects is a bitset — h.k's, EXT among them: the dense path)
            flowtype.BIG = b
            local R = flowtype.solve(store, { open = false, explain = true })
            local tag = 'BIG ' .. b .. ': '
            eq(R.stats.xnosrc, 0, tag .. 'every arrival of unknown code\'s value has a source or a root')
            eq(pick(R.unknown_of(call('r:m'))), { cause = 'unknown-code', root = 'call', sites = { 'call m.lua:4:10' }, dir = 'in' }, tag .. 'returned by the call')
            eq(pick(R.unknown_of(call('ext.g:m'))), { cause = 'unknown-code', root = 'require', sites = { 'require m.lua:0:12' }, dir = 'in' }, tag .. 'a member of the module: its require')
            eq(pick(R.unknown_of(call('h.k:m'))), { cause = 'unknown-code', root = 'call', sites = { 'call m.lua:8:28' }, dir = 'in' }, tag .. 'stored in a field: through it, to the call')
            eq(pick(R.unknown_of(call('d:m'))), { cause = 'host-global', root = 'host-global', sites = { 'host-global m.lua:11:10' }, dir = 'in' }, tag .. 'a dynamic _G[k] read, at its site')
            eq(R.unknown_of(call('w:m')), nil, tag .. 'an answer with a verdict has no unknown entry')
        end
        flowtype.BIG = big
        flowtype.CAP = 1 -- (z holds two objects: past CAP — one parameter, ctx off)
        local R = flowtype.solve(store, { open = false, explain = true, ctx = false })
        local u = R.unknown_of(call('z:m'))
        eq(u and u.cause, 'saturated', 'a receiver past CAP is the analysis\'s own loss')
        eq(flowtype.solve(store, { open = false }).unknown_of, nil, 'explain off: no recorder')
    end)
    flowtype.CAP, flowtype.BIG = cap, big
    vim.fn.delete(root, 'rf')
    assert(okk, err)
    -- (unknown code calling a tree function back: CART-1875's fixture under lpeg's contract, CAP 4 — the hub is under
    -- CAP and calls the setter with EXT; s.k:m traces to the setter and the hand-out that gave it to unknown code)
    root = tree({ ['m.lua'] = table.concat({
        'local lpeg = require("lpeg")',
        'local ext = require("notintree")',
        'local A, B = {}, {}',
        'function A.m(self) return 1 end',
        'function B.m(self) return 2 end',
        'local s = { k = setmetatable({}, { __index = A }) }',
        'local function f(q) return q end',
        'local function g(q) s.k = q end',
        'lpeg.Cmt(f)',
        'ext.h(g)',
        'local function use() return s.k:m() end' }, '\n') .. '\n' })
    store.ingest(ts.extract(root))
    flowtype.CAP = 4
    okk, err = pcall(function ()
        local R = flowtype.solve(store, { open = false, explain = true,
            contracts = { { id = 'lpeg-reads', module = 'lpeg', clauses = { 'no-write', 'no-callback' }, src = 'the lpeg manual' } } })
        local u = R.unknown_of(call('s.k:m'))
        eq(u and { cause = u.cause, root = u.root, sites = u.sites, at = u.at }, { cause = 'unknown-code', root = 'callback', sites = { 'call m.lua:9:0' }, at = 'm.lua::g@7' },
            'called back: the function and where it was handed out')
    end)
    flowtype.CAP = cap
    vim.fn.delete(root, 'rf')
    assert(okk, err)
end)

-- (CART-1861: the scoped key `entry_contracts` — a contract holds for the files of its scope only)
test('flowtype: entry_contracts in scoped config hold in their scope (CART-1861)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local body = function (P, Q, m) return table.concat({
        'local lpeg = require("lpeg")',
        ('local %s, %s = {}, {}'):format(P, Q),
        ('function %s.%s(self) return 1 end'):format(P, m),
        ('function %s.%s(self) return 2 end'):format(Q, m),
        ('local t = { k = setmetatable({}, { __index = %s }) }'):format(P),
        'lpeg.match(t)',
        ('local r = t.k:%s()'):format(m) }, '\n') .. '\n' end
    local root = tree({ ['sub/s.lua'] = body('A', 'B', 'm'), ['o.lua'] = body('C', 'D', 'n') })
    store.ingest(ts.extract(root))
    local cfg = require 'cartograph.config'
    local saved = cfg.scoped
    cfg.scoped = { [root .. '/sub'] = { entry_contracts = { { id = 'lpeg-reads', module = 'lpeg', clauses = { 'no-write', 'no-callback' }, src = 'the lpeg manual' } } } }
    local okk, R = pcall(flowtype.solve, store, { open = false })
    cfg.scoped = saved
    ok(okk, tostring(R))
    local callrec = require 'cartograph.callrec'
    local function v(full) for _, c in ipairs(store.data.calls) do if callrec.full(c) == full then return R.verdict(c), c end end end
    local vm, cm = v('t.k:m')
    local vn = v('t.k:n')
    ok(vm and not vm.partial, 'in the scope: whole ' .. vim.inspect(vm))
    ok(vn and vn.partial, 'outside it: partial ' .. vim.inspect(vn))
    eq(R.entry_contracts[1].where, 'scope dir:' .. vim.fn.fnamemodify(root, ':p'):gsub('/+$', '') .. '/sub', 'the ledger names the scope')
    cfg.scoped = { [root .. '/sub'] = { entry_contracts = { { id = 'lpeg-reads', module = 'lpeg', clauses = { 'no-write', 'no-callback' }, src = 'the lpeg manual' } } } }
    local okc, Rc = pcall(flowtype.solve, store, { open = false })
    eq(okc and Rc.assumes(cm), { 'lpeg-reads' }, 'and it is cited')
    cfg.scoped = saved
    vim.fn.delete(root, 'rf')
end)

-- (CART-1870: UNKNOWN CODE'S VALUE NEVER ESCAPES — EXT, or a module contract's. Escaped, the world rule tainted every
-- read of a member of it: every call on unknown code was also a lost call, which hands its arguments over, so a site
-- contract stood on every route that let EXT escape. One fixture per route; each answer cites its own contract alone)
test('flowtype: unknown code\'s value does not escape, whatever route reaches it (CART-1870)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local HEAD = { 'local ext = require("notintree")', 'local lpeg = require("lpeg")', 'local A, B = {}, {}',
        'function A.m(self) return 1 end', 'function B.m(self) return 2 end', 'local u = { k = setmetatable({}, { __index = A }) }' }
    local ROUTES = {
        { 'a callback handed out returns what it is called with', 'ext.f(u)', 'local r = u.k:m()', 'ext.on(function (x) return x end)',
            'local C, D = {}, {}', 'function C.n(self) return 3 end', 'function D.n(self) return 4 end',
            'local t = setmetatable({}, { __index = C })', 'ext.slot = t', 'local r2 = t:n()' },
        { 'a field of what unknown code is handed', 'ext.f(u)', 'local r = u.k:m()', 'ext.k({ e = ext })' },
        { 'a prototype of what unknown code is handed', 'ext.f(u)', 'local r = u.k:m()', 'ext.k(setmetatable({}, { __index = ext }))' },
        { 'a saturated port', 'ext.f(u)', 'local r = u.k:m()', 'local s = ext', 's = {}', 's = {}', 's = {}' },
        { 'a module contract\'s value, a field of what other unknown code is handed', 'lpeg.match(u)', 'local r = u.k:m()', 'ext.k({ l = lpeg })' },
        { 'a module contract\'s value in a saturated port', 'lpeg.match(u)', 'local r = u.k:m()', 'local s = lpeg', 's = {}', 's = {}', 's = {}' },
    }
    local callrec = require 'cartograph.callrec'
    for i, rt in ipairs(ROUTES) do
        local lines = vim.list_extend(vim.deepcopy(HEAD), vim.list_slice(rt, 2))
        local root = tree({ ['m.lua'] = table.concat(lines, '\n') .. '\n' })
        store.ingest(ts.extract(root))
        local function call(full) for _, c in ipairs(store.data.calls) do if callrec.full(c) == full then return c end end end
        local con = i >= 5 and { id = 'c', module = 'lpeg', clauses = { 'no-write', 'no-callback' }, src = 'a test' }
            or { id = 'c', site = 'm.lua:6:0', clauses = { 'no-write', 'no-callback' }, src = 'a test' }
        local cap = flowtype.CAP
        if i == 4 or i == 6 then flowtype.CAP = 2 end -- (s's port saturates, holding unknown code's value)
        local R0 = flowtype.solve(store, { open = false })
        local R = flowtype.solve(store, { open = false, contracts = { con } })
        flowtype.CAP = cap
        ok(R0.verdict(call('u.k:m')).partial, rt[1] .. ': u.k:m is partial without the contract')
        local v = R.verdict(call('u.k:m'))
        ok(v and v.kind == 'exact' and not v.partial, rt[1] .. ': whole under its contract ' .. vim.inspect(v))
        eq(R.assumes(call('u.k:m')), { 'c' }, rt[1] .. ': it cites its contract')
        for _, h in ipairs(R0.handouts) do ok(h.kind ~= 'lost-call:ext', rt[1] .. ': no call on unknown code is lost: ' .. vim.inspect(h)) end
        -- (what the tree STORES into unknown code is handed over by the store, not by EXT escaping)
        if call('t:n') then ok(R.verdict(call('t:n')).partial, rt[1] .. ': t, stored into unknown code, stays partial') end
        vim.fn.delete(root, 'rf')
    end
end)

-- (CART-1820, flowpath FLOW-0040: a name a LITERAL-keyed dynamic _G step reaches is no strict global — LibStub's
-- `_G[LIBSTUB_MAJOR] = LibStub`, Altoholic's `_G[v]` over a list of frame names. Its reads were the contract's named
-- global: LibStub listed nothing, `LibStub(...)` called no function, and the answer through it was a WHOLE {B.m})
test('flowtype: a global a literal-keyed dynamic _G step reaches is read as unknown (CART-1820)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local HDR = { 'local A, B = {}, {}', 'function A.m(self) return "A" end', 'function B.m(self) return "B" end',
        'local a, b = setmetatable({}, { __index = A }), setmetatable({}, { __index = B })',
        'local function use(p) return p:m() end', 'use(b)' }
    local function v_of(src)
        local root = tree({ ['m.lua'] = table.concat(HDR, '\n') .. '\n' .. src .. '\n' })
        store.ingest(ts.extract(root))
        local R = flowtype.solve(store, { open = false })
        vim.fn.delete(root, 'rf')
        local callrec = require 'cartograph.callrec'
        for _, c in ipairs(store.data.calls) do if callrec.full(c) == 'p:m' then return R.verdict(c) end end
    end
    local function sound(v) return v and (v.partial or vim.tbl_contains(v.targets or {}, 'm.lua::A.m@1')) end
    local v1 = v_of('local MAJOR = "LibStub"\n_G[MAJOR] = function (n) return a end\nprint(use(LibStub("x")))')
    ok(sound(v1), 'a constant local as the key: LibStub may be what was stored: ' .. vim.inspect(v1))
    local v2 = v_of('local frames = { "FrameA", "FrameB" }\nfor _, n in pairs(frames) do _G[n] = a end\nprint(use(FrameB))')
    ok(sound(v2), 'a literal through a table: FrameB may be a: ' .. vim.inspect(v2))
    local v3 = v_of('local k = ...\n_G[k] = a\nprint(use(Other))')
    ok(v3 and not v3.partial, 'a computed key reaches no named global under the contract (FLOW-0108): ' .. vim.inspect(v3))
end)

-- (CART-1818: escape_of answers how an object escaped — a saturated port, or LATE by a named rule (a lost call's argument)
-- — or that it did not: both of the last had read '<- reached ?', and a census of escaped modules took one for the other)
test('flowtype: escape_of names a late escape and a non-escape (CART-1818)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    -- (h saturates at CAP 2: `h(t)` is a lost call, and t escapes LATE, in the taint phase)
    local root = tree({ ['m.lua'] = 'local function g1(x) end\nlocal function g2(x) end\nlocal function g3(x) end\n'
        .. 'local h = g1; if math.random() > 0.3 then h = g2 elseif math.random() > 0.5 then h = g3 end\n'
        .. 'local t = {}\nh(t)\nlocal u = {}\nprint(u)\n' })
    store.ingest(ts.extract(root))
    local cap = flowtype.CAP
    flowtype.CAP = 2
    local ok_, R = pcall(flowtype.of, store, { open = false, explain = true })
    flowtype.CAP = cap
    vim.fn.delete(root, 'rf')
    assert(ok_, R)
    local lt = R.escape_of(R.object('tbl:m.lua:4:10'))
    ok(lt[#lt]:find('escaped late (escmore:lost-call-argument)', 1, true), 'handed to a lost call: ' .. table.concat(lt, ' | '))
    local nu = R.escape_of(R.object('tbl:m.lua:6:10'))
    eq('<- not escaped', nu[#nu], 'u never escaped')
end)

-- (CART-1822: a file chunk's `...` is what its HOST passes — one port per file, read as a lost caller's arguments. It was
-- a fresh empty port per use: WoW's `local _, ns = ...` read nothing, so a call through the addon's private table was
-- whole with no callee)
test('flowtype: a file chunk\'s `...` is its host\'s arguments, not nothing (CART-1822)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = tree({
        ['a.lua'] = 'local name, ns = ...\nns.f = function () return 1 end\n',
        ['b.lua'] = 'local name, ns = ...\nlocal x = ns.f()\nlocal t = { ... }\nlocal y = t[1].g()\n',
    })
    store.ingest(ts.extract(root))
    local R = flowtype.solve(store, { open = false, ctx = false, allcallees = true })
    vim.fn.delete(root, 'rf')
    local function how(line, name)
        for _, c in ipairs(store.data.calls) do
            if c.line == line and (c.full or c.callee) == name then local _, h = R.callee_of(c); return h end
        end
    end
    eq('partial', how(1, 'ns.f'), 'a call through the host-passed table is no whole answer')
    eq('partial', how(3, 't[1].g'), 'nor through `{ ... }`: every use is the one port')
end)

-- (CART-1822: a DECLARED loader — spec/ecosystem/lua-wow.lua's chunk_args — passes each file of an addon its name and
-- the addon's one private table: a call through `ns` resolves across the addon's files, each position its own value)
test('flowtype: WoW\'s loader passes every file of an addon its name and one private table (CART-1822)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = tree({
        ['Addon/Addon.toc'] = '## Title: Addon\na.lua\nb.lua\n',
        ['Addon/a.lua'] = 'local name, ns = ...\nns.f = function () return 1 end\n',
        ['Addon/b.lua'] = 'local name, ns, extra = ...\nlocal x = ns.f()\nlocal y = name.f()\nlocal z = extra.g()\n',
        ['Other/Other.toc'] = '## Title: Other\nc.lua\n',
        ['Other/c.lua'] = 'local _, ns = ...\nlocal w = ns.f()\n',
    })
    store.ingest(ts.extract(root))
    local R = flowtype.solve(store, { open = false, ctx = false, allcallees = true })
    vim.fn.delete(root, 'rf')
    local function callee(file, line, name)
        for _, c in ipairs(store.data.calls) do
            if c.file == file and c.line == line and (c.full or c.callee) == name then
                local fns, how = R.callee_of(c); return (fns and table.concat(fns, ',') or '') .. ' ' .. tostring(how)
            end
        end
    end
    eq('Addon/a.lua::ns.f@1 whole', callee('Addon/b.lua', 1, 'ns.f'), 'the addon\'s private table, shared by its files')
    eq(' whole', callee('Other/c.lua', 1, 'ns.f'), 'another addon\'s table is its own')
    eq(' whole', callee('Addon/b.lua', 3, 'extra.g'), 'past the declared values: nil')
    eq(' whole', callee('Addon/b.lua', 2, 'name.f'), 'position 1 is the name alone, not the table')
end)

-- (CART-1755, opts.litkeys: WoW's `local addon = _G[addonName]` — a local bound to the loader's name and never assigned
-- is the package's name, so the store and the read are the global Addon by name. Off by default: see keyname)
test('flowtype litkeys: `_G[addonName]` is the addon\'s global by name, read and written (CART-1755)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = tree({
        ['Addon/Addon.toc'] = '## Title: Addon\na.lua\nb.lua\n',
        ['Addon/a.lua'] = 'local addonName = ...\n_G[addonName] = { g = function () return 1 end }\n',
        ['Addon/b.lua'] = 'local addonName = ...\nlocal addon = _G[addonName]\nlocal x = addon.g()\nlocal y = Addon.g()\n',
    })
    store.ingest(ts.extract(root))
    local R = flowtype.solve(store, { open = false, ctx = false, allcallees = true, litkeys = true })
    vim.fn.delete(root, 'rf')
    local function callee(file, line, name)
        for _, c in ipairs(store.data.calls) do
            if c.file == file and c.line == line and (c.full or c.callee) == name then
                local fns, how = R.callee_of(c); return (fns and table.concat(fns, ',') or '') .. ' ' .. tostring(how)
            end
        end
    end
    eq('Addon/a.lua::g@1 whole', callee('Addon/b.lua', 2, 'addon.g'), '_G[addonName] read by name')
    eq('Addon/a.lua::g@1 whole', callee('Addon/b.lua', 3, 'Addon.g'), 'and the global itself: the store was by name')
end)

-- (CART-1823: a dynamic `_G[k]` read sees the named globals ITS key's literals name — the clause computed-global kept it
-- off every named global, and `Foo = {…}; local k = "Foo"; _G[k].g()` answered whole with no callee)
test('flowtype: a dynamic _G read sees the named global its literal key names (CART-1823)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = tree({ ['m.lua'] = table.concat({
        'Foo = { g = function () return 1 end }',
        'Bar = { g = function () return 2 end }',
        'local k = "Foo"',
        'local x = _G[k].g()',
        'local function get(n) return _G[n] end',
        'local y = get("Bar").g()',
        'local z = _G["Fo" .. "o"]',
    }, '\n') .. '\n' })
    store.ingest(ts.extract(root))
    local R = flowtype.solve(store, { open = false, ctx = false, allcallees = true })
    vim.fn.delete(root, 'rf')
    local function callee(line)
        for _, c in ipairs(store.data.calls) do
            if c.line == line and (c.full or c.callee or ''):find('%.g$') then
                local fns, how = R.callee_of(c); return (fns and table.concat(fns, ',') or '') .. ' ' .. tostring(how)
            end
        end
    end
    -- (a key whose literals are all known and name no host global holds no "global the host defines" EXT — CART-1865:
    -- Foo's g, whole, as `Foo.g()`. Through a parameter the key may hold anything a caller passes: +nonfn since CART-1864,
    -- the dynamic read's EXT whose member is unknown code — the one function still Bar's g alone)
    eq('m.lua::g@0 whole', callee(3), 'the literal through a local: Foo alone')
    eq('m.lua::g@1 whole+nonfn', callee(5), 'through a parameter: only the literal its caller passed')
end)

-- ★ A HOST RECORD'S FIELDS (CART-1827): `debug.getinfo(1, 'S').source` is a string — LuaLS's `---@class debuginfo` /
-- `---@field source string`, distilled into the luajit profile's class_fields. Its receiver had been EMPTY, so `:sub`
-- was the string method hedged (41 such on cartograph's own tree). Only a PRIMITIVE field is believed: `func` is the
-- function asked about — this tree's own g — and a fixed host function there would bind `f()` to nothing, unhedged
local function getinfo_case(src, line, dump)
    local root = tree({
        ['a.lua'] = 'local A = {}\nfunction A.sub(self) return 1 end\nreturn A\n',
        ['b.lua'] = 'local B = {}\nfunction B.sub(self) return 2 end\nreturn B\n',
        ['main.lua'] = src,
    })
    store.ingest(ts.extract(root))
    local R = flowtype.solve(store, { open = false, dump = dump })
    local callrec, atr = require 'cartograph.callrec', require 'cartograph.at'
    local v
    for _, c in ipairs(store.data.calls) do
        if callrec.file(c) == 'main.lua' and c.at and atr.sl(c.at) == line then v = R.verdict(c) end
    end
    vim.fn.delete(root, 'rf')
    return v, dump and vim.json.decode(R.dump)
end
test('flowtype: a host record\'s primitive field has its declared type; debuginfo.func stays untyped (CART-1827)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    -- (through a return: the extractor's own record rule, spec/lua.lua RECORD_FIELDS, follows a local, not a call)
    local v = getinfo_case('local function src(i) return debug.getinfo(i, "S").source end\nlocal s = src(1)\nreturn s:sub(2)\n', 2)
    eq('string', v and v.kind, 'source is a string: ' .. vim.inspect(v))
    eq(false, v and v.partial or false, 'a flow, not the empty-receiver hedge: ' .. vim.inspect(v))
    -- (the solve made no fixed host function for `.func`: `f()` may call g)
    local _, D = getinfo_case('local function g() return 1 end\nlocal f = debug.getinfo(g, "f").func\nreturn f()\n', 2, true)
    local labels = {}
    for _, x in ipairs(D.sites) do labels[#labels + 1] = x.label end
    ok(not vim.tbl_contains(labels, 'type:function'), 'no host function site: ' .. table.concat(labels, ' '))
end)

-- ★ A FUNCTION TYPE'S RETURNS, READ WHOLE (CART-1828): `fun():string, ...` (string.gmatch's iterator) had been cut
-- after the first return. Read whole, `...` is no host type — no fixed `type:...` site — while the first stays what it
-- was (gmatch's capture a string). Nor is an ELEMENT the type's own parameters bind (ipairs's V): a fixed `type:V` would
-- swallow a store into the loop's item (vimruntime's TSTreeView:iter())
test('flowtype: a fun type\'s vararg and bound-element returns make no host site (CART-1828)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local _, D = getinfo_case(table.concat({
        'local out = {}',
        'for a, b in ("x=y"):gmatch("(%w+)=(%w+)") do out[a] = b end',
        'local it = ipairs({ "p" })',
        'local i, v = it({ "q" }, 0)',
        'return out, i, v' }, '\n') .. '\n', 99, true)
    local labels = {}
    for _, x in ipairs(D.sites) do labels[x.label] = true end
    ok(labels['type:string'], 'the capture is a string')
    ok(not labels['type:...'], 'no host site for `...`')
    ok(not labels['type:V'], 'no host site for ipairs\'s V')
end)
-- (and a profile function taken as a VALUE is typed `fun(): <its returns>`: a return that is itself a function type is
-- parenthesized, or `vim.spairs`'s `fun(…):K, V` and its T read as three returns, V a fixed host site)
test('flowtype: a profile function value whose return is a function type keeps that type whole (CART-1828)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = tree({
        ['lua/fx/main.lua'] = 'local sp = vim.spairs\nlocal it = sp({ a = 1 })\nlocal k, v = it({ a = 1 })\nreturn k, v\n',
        ['plugin/fx.lua'] = 'require("fx.main")\n',
    })
    store.ingest(ts.extract(root))
    local R = flowtype.solve(store, { open = false, dump = true })
    vim.fn.delete(root, 'rf')
    local D = vim.json.decode(R.dump)
    local labels = {}
    for _, x in ipairs(D.sites) do labels[#labels + 1] = x.label end
    ok(vim.tbl_contains(labels, 'type:(fun(table: table<K, V>, index?: K):K, V)'), 'the iterator is one type: ' .. table.concat(labels, ' '))
end)

-- ★ A GENERIC RETURN THROUGH A FUNCTION VALUE (CART-1830): a profile function taken as a value is typed with its
-- parameters, and a call through it binds a generic return to the argument — `vim.spairs` as a value returns its
-- table (T) and an iterator whose K / V are that table's keys / elements. Read as types they had been fixed host sites
-- (`type:T` in 110 results on the self tree), so `v:m()` reached nothing
test('flowtype: a generic return through a profile function value is its argument (CART-1830)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = tree({
        ['lua/fx/main.lua'] = table.concat({
            'local A, B = {}, {}',
            'function A.m(self) return 1 end',
            'function B.m(self) return 2 end',
            'local sp = vim.spairs',
            'local t = { a = setmetatable({}, { __index = A }) }',
            'for k, v in sp(t) do v:m() end',
            'return B' }, '\n') .. '\n',
        ['plugin/fx.lua'] = 'require("fx.main")\n',
    })
    store.ingest(ts.extract(root))
    local R = flowtype.solve(store, { open = false, dump = true })
    local callrec, atr = require 'cartograph.callrec', require 'cartograph.at'
    local v
    for _, c in ipairs(store.data.calls) do
        if callrec.file(c) == 'lua/fx/main.lua' and c.at and atr.sl(c.at) == 5 then v = R.verdict(c) end
    end
    vim.fn.delete(root, 'rf')
    local D = vim.json.decode(R.dump)
    local labels = {}
    for _, x in ipairs(D.sites) do labels[x.label] = true end
    ok(not labels['type:T'] and not labels['type:K'] and not labels['type:V'], 'no generic host site')
    ok(whole(v, 'm') and tostring(v.targets[1]):match('A%.m'), 'v is t\'s element: ' .. vim.inspect(v))
end)
test('flowtype: a vararg generic is any of those arguments; an unbound generic is no host site (CART-1830)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = tree({
        ['lua/fx/main.lua'] = table.concat({
            'local A, B = {}, {}',
            'function A.m(self) return 1 end',
            'function B.m(self) return 2 end',
            'local a = setmetatable({}, { __index = A })',
            'local x = vim.F.if_nil(nil, a)',                       -- (`...: T` -> T: one of its arguments)
            'x:m()',
            'local y = table.foreach({ 1 }, function (k, v) return v end)', -- (T is the callback's: unbound)
            'return B, y' }, '\n') .. '\n',
        ['plugin/fx.lua'] = 'require("fx.main")\n',
    })
    store.ingest(ts.extract(root))
    local R = flowtype.solve(store, { open = false, dump = true })
    local callrec, atr = require 'cartograph.callrec', require 'cartograph.at'
    local v
    for _, c in ipairs(store.data.calls) do
        if callrec.file(c) == 'lua/fx/main.lua' and c.at and atr.sl(c.at) == 5 then v = R.verdict(c) end
    end
    vim.fn.delete(root, 'rf')
    local D = vim.json.decode(R.dump)
    local labels = {}
    for _, x in ipairs(D.sites) do labels[x.label] = true end
    ok(whole(v, 'm') and tostring(v.targets[1]):match('A%.m'), 'if_nil returns its argument: ' .. vim.inspect(v))
    ok(not labels['type:T'], 'no host site for an unbound T')
end)

-- ★ A GENERIC CONTAINER RETURN (CART-1831): `vim.tbl_values(t: table<any, T>): T[]` is a NEW list of t's elements,
-- `vim.fn.sort(list: T[]): T[]` the list itself — not a host `T[]` whose element was a fixed `type:T`. The dump states
-- the new list's allocation and stores (the walker's own primitives), so it stays closed
test('flowtype: a generic container return is a list of the argument\'s elements (CART-1831)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = tree({
        ['lua/fx/main.lua'] = table.concat({
            'local A, B = {}, {}',
            'function A.m(self) return 1 end',
            'function B.m(self) return 2 end',
            'local a = setmetatable({}, { __index = A })',
            'local vs = vim.tbl_values({ x = a })',
            'vs[1]:m()',
            'local l = vim.fn.sort({ a })',
            'l[1]:m()',
            'return B' }, '\n') .. '\n',
        ['plugin/fx.lua'] = 'require("fx.main")\n',
    })
    store.ingest(ts.extract(root))
    local R = flowtype.solve(store, { open = false, dump = true })
    local callrec, atr = require 'cartograph.callrec', require 'cartograph.at'
    local v = {}
    for _, c in ipairs(store.data.calls) do
        if callrec.file(c) == 'lua/fx/main.lua' and c.at then v[atr.sl(c.at)] = R.verdict(c) end
    end
    vim.fn.delete(root, 'rf')
    local D = vim.json.decode(R.dump)
    local labels = {}
    for _, x in ipairs(D.sites) do labels[x.label] = true end
    ok(whole(v[5], 'm') and tostring(v[5].targets[1]):match('A%.m'), 'tbl_values: t\'s elements: ' .. vim.inspect(v[5]))
    ok(whole(v[7], 'm') and tostring(v[7].targets[1]):match('A%.m'), 'fn.sort: the list itself: ' .. vim.inspect(v[7]))
    ok(not labels['type:T'] and not labels['type:T[]'], 'no generic host site: ' .. tostring(labels['type:T']) .. tostring(labels['type:T[]']))
    local C = require('cartograph.flowcheck').check(D)
    eq(0, C.failed, 'the new list has its writers in the dump: ' .. vim.inspect(C.failures or C):sub(1, 900))
end)
test('flowtype: `vim._ensure_list(x)` is x and a new list holding x - x is no element of itself (CART-1831)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = tree({
        ['lua/fx/main.lua'] = 'local x = { "s" }\nlocal e = vim._ensure_list(x)\nreturn x, e\n',
        ['plugin/fx.lua'] = 'require("fx.main")\n',
    })
    store.ingest(ts.extract(root))
    local R = flowtype.solve(store, { open = false, dump = true })
    vim.fn.delete(root, 'rf')
    local D = vim.json.decode(R.dump)
    local xs, hostl
    for _, s in ipairs(D.sites) do
        if s.label:match('^tbl:lua/fx/main%.lua:0:') then xs = s.id end
        if s.label:match('^tbl:host:vim#_ensure_list') then hostl = s.id end
    end
    local ls = {}
    for _, s in ipairs(D.sites) do if s.label:match('fx') or s.label:match('host') then ls[#ls + 1] = s.label end end
    ok(xs and hostl, 'x and the new list are sites: ' .. table.concat(ls, ' '))
    local self_el, holds = false, false
    local function cell(site, objs)
        for _, o in ipairs(objs) do
            if site == xs and o == xs then self_el = true end
            if site == hostl and o == xs then holds = true end
        end
    end
    for _, h in ipairs(D.solution.h) do cell(h[1], h[3]) end
    for _, h in ipairs(D.solution.hdyn or {}) do cell(h[1], h[2]) end -- (the `[]` cells)
    ok(holds, 'the new list holds x')
    ok(not self_el, 'x is no element of itself')
end)

-- (CART-1827: the wow profile types WoW's host calls — `debugstack()` and `strtrim(x)` hold a string, and a string
-- method on them is the string library's. Without a profile both are empty: an undefined global's call reached nothing)
test('flowtype: under the wow profile a WoW host call holds its declared type (CART-1827)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local function objs(profile)
        local root = tree({ ['m.lua'] = 's = debugstack(2)\nt = strtrim(" x ")\nu = t:upper()\nf = CreateFont("x")\n' })
        store.ingest(ts.extract(root))
        store.data.profile = profile
        local R = flowtype.solve(store, { open = false, ctx = false, explain = true })
        vim.fn.delete(root, 'rf')
        local o = {}
        for _, g in ipairs { 's', 't', 'u', 'f' } do o[g] = R.objs_of(R.port('g:' .. g)) end
        return o
    end
    local w, n = objs('wow'), objs(nil)
    eq({ 'type:string' }, w.s, 'debugstack() is a string')
    eq({ 'type:string' }, w.t, 'strtrim, an alias of string.trim, returns a string')
    eq({ 'type:string' }, w.u, 'and a string method on it is the string library\'s')
    eq({}, w.f, 'CreateFont returns a Font: no primitive, no claim')
    eq({}, n.s, 'no profile: nothing')
    eq({}, n.t, 'no profile: nothing')
end)

-- (CART-1829, flowpath FLOW-0042: the string-method hedge — a string method's result on an EMPTY receiver — is typed AND
-- tainted. Experiment sinf-untainted keeps the type and drops the taint: the hedge-free variant a certifying consumer
-- pairs with the default dump, promoting an answer whole where this one certifies)
test('flowtype: experiment sinf-untainted types the hedged result without tainting it (CART-1829)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = tree({ ['m.lua'] = table.concat({
        'local T, U = {}, {}', 'function T:upper() return 1 end', 'function U:upper() return 2 end', 'T:upper()', 'U:upper()',
        'local function f(n) local r = n:lower(); return r:upper() end', 'f(UNDEF)' }, '\n') .. '\n' })
    store.ingest(ts.extract(root))
    local callrec = require 'cartograph.callrec'
    local function v_of(exp)
        local R = flowtype.solve(store, { open = false, ctx = false, exp = exp })
        for _, c in ipairs(store.data.calls) do if callrec.full(c) == 'r:upper' then return R.verdict(c), R end end
    end
    local d = v_of(nil)
    local u, R = v_of('sinf-untainted')
    vim.fn.delete(root, 'rf')
    ok(d and d.kind == 'string' and d.partial, 'default: the hedge answers, partial: ' .. vim.inspect(d))
    ok(u and u.kind == 'string' and not u.partial, 'hedge-free: the same answer, whole: ' .. vim.inspect(u))
    ok(R.exp and R.exp['sinf-untainted'] ~= nil, 'the solve records the experiment: ' .. vim.inspect(R.exp))
end)

-- (CART-1841, flowpath FLOW-0093: a context-instanced call raises what its callee raises — the instance's error port
-- reaches the caller's, as the shared binding's does (CART-1705); without it a pcall's second value misses the table)
test('flowtype: an instanced call carries what its callee raises to the caller (CART-1841)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = tree({ ['m.lua'] = table.concat({
        'local M = {}', 'local function sink(v) return v end', 'local function thrower(x) error({ x = x }) end',
        'function M.go(y) local ok, e = pcall(function () thrower(y) end); return sink(e) end', 'return M' }, '\n') .. '\n' })
    store.ingest(ts.extract(root))
    local AT = require 'cartograph.at'
    local cc, sinkc = {}, nil
    for _, c in ipairs(store.data.calls) do
        local to = c.at and AT.sl(c.at) == 3 and c.to or ''
        if to:match('::thrower@') then cc[c] = to end
        if to:match('::sink@') then sinkc = c end
    end
    local id = next(cc) and cc[next(cc)]
    local function tbl(R) for _, o in ipairs((R.arg_objs(sinkc, 1))) do if tostring(o):match('^tbl:') then return true end end return false end
    local off = flowtype.solve(store, { open = false, ctx = false, argprobes = true })
    local inst = flowtype.solve(store, { open = false, ctxfns = { [id] = true }, ctxcallee = cc, argprobes = true })
    vim.fn.delete(root, 'rf')
    ok(id ~= nil and sinkc ~= nil, 'the calls thrower(y) and sink(e) are in the graph')
    ok(tbl(off), 'one walk: e holds the raised table: ' .. vim.inspect((off.arg_objs(sinkc, 1))))
    ok(tbl(inst), 'instanced: e still holds it: ' .. vim.inspect((inst.arg_objs(sinkc, 1))))
end)

-- (CART-1842, flowpath FLOW-0093: a function nested in a context instance is a new object under the original's id — a
-- receiver holding two instances' closures has ONE target, exact, not narrowed {f, f})
test('flowtype: two instances of one nested function answer one target, exact (CART-1842)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = tree({ ['m.lua'] = table.concat({
        'local N, P = {}, {}', 'function N:run() return 0 end', 'local function mk(t) return { run = function () return t end } end',
        'local a = mk(1)', 'local b = mk(2)', 'local o = a; if N:run() then o = b end', 'o:run()',
        'function P:run() return 1 end', 'return N, P' }, '\n') .. '\n' })
    store.ingest(ts.extract(root))
    local AT = require 'cartograph.at'
    local cc, pc, id = {}, nil, nil
    for _, c in ipairs(store.data.calls) do
        if (c.to or ''):match('::mk@') then cc[c] = c.to; id = c.to end
        if AT.sl(c.at) == 6 then pc = c end
    end
    local v = flowtype.solve(store, { open = false, ctxfns = { [id] = true }, ctxcallee = cc }).verdict(pc)
    vim.fn.delete(root, 'rf')
    ok(id ~= nil and pc ~= nil, 'the calls mk(…) and o:run() are in the graph')
    eq('exact', v and v.kind, 'both instances\' run: ' .. vim.inspect(v))
    eq({ 'm.lua::run@2' }, v and v.targets, 'the one target')
end)

-- (CART-1845, flowpath FLOW-0122: the string-method rule decides on an EMPTY receiver, so it runs after open mode
-- seeds EXT into exported functions' parameters — an outside caller may pass s a table with its own upper)
test('flowtype: open mode\'s outside arguments come before the string-method rule (CART-1845)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = tree({ ['m.lua'] = table.concat({
        'local M, T, U = {}, {}, {}', 'function T:lower() return 1 end', 'function U:lower() return 2 end',
        'function M.f(s) local r = s:upper(); return r:lower() end', 'return M' }, '\n') .. '\n' })
    store.ingest(ts.extract(root))
    local AT = require 'cartograph.at'
    local c
    for _, x in ipairs(store.data.calls) do if AT.sl(x.at) == 3 and AT.sc(x.at) > 40 then c = x end end
    local closed = flowtype.solve(store, { open = false, ctx = false }).verdict(c)
    local opened = flowtype.solve(store, { open = true, ctx = false }).verdict(c)
    vim.fn.delete(root, 'rf')
    ok(c ~= nil, 'the call r:lower() is in the graph')
    eq('string', closed and closed.kind, 'closed: no caller, s:upper() returned a string: ' .. vim.inspect(closed))
    ok(not (opened and opened.kind == 'string'), 'open: s may be any outside value, no string answer: ' .. vim.inspect(opened))
end)

-- CART-1926: a 5.4 `__call` CHAIN (c0's __call is the table t1, t1's is f: `c0(b)` runs f(t1, c0, b)) is followed unless
-- the profile STATES an older version — there it raises, and following it would invent a call. With no stated version
-- the walk covers every version's behaviour (the route fixtures callchain / callchain3 pin the 5.4 run).
test('flowtype: a __call chain is followed unless the profile states a pre-5.4 Lua (CART-1926)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local callrec = require 'cartograph.callrec'
    local function v_of(profile)
        local root = tree({ ['m.lua'] = table.concat({
            'local A, B = {}, {}', 'function A.m(self) return "A" end', 'function B.m(self) return "B" end',
            'local a, b = setmetatable({}, { __index = A }), setmetatable({}, { __index = B })',
            'local function use(p) return p:m() end', 'use(a)',
            'local t1 = setmetatable({}, { __call = function (t, c, x) return use(x) end })',
            'local c0 = setmetatable({}, { __call = t1 })', 'print(c0(b))' }, '\n') .. '\n' })
        store.ingest(ts.extract(root))
        store.data.profile = profile
        local R = flowtype.solve(store, { open = false })
        vim.fn.delete(root, 'rf')
        for _, c in ipairs(store.data.calls) do if callrec.full(c) == 'p:m' then return R.verdict(c) end end
    end
    local v = v_of(nil)
    ok(v and #v.targets == 2, 'unstated: the chain reaches use(b): ' .. vim.inspect(v))
    local v52 = v_of('lua-factorio') -- (lua_version 5.2)
    ok(v52 and v52.kind == 'exact' and #v52.targets == 1 and tostring(v52.targets[1]):match('A%.m'), '5.2 stated: no chain, A.m alone: ' .. vim.inspect(v52))
end)

-- CART-1869: a SCALAR handed to unknown code is a value, no table it may write — type:string / number / boolean stay
-- out of the unknown-code closure (it had put type:string in it: the root of 26 partial answers on WoW w3, handed at
-- 3,182 sites). What a string reaches — the string metatable, its __index — every code reaches by getmetatable(""),
-- under the never-escaping library sites. A TABLE handed over still escapes, with what it holds (the control).
test('flowtype: a scalar handed to unknown code puts no type object in the unknown-code closure; a table still escapes (CART-1869)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = tree({ ['m.lua'] = table.concat({
        'local f = loadstring(io.read())',
        'f("handed", 1, true)',
        'local inner = {}',
        'local T = { inner = inner, [1] = false }',
        'f(T)' }, '\n') .. '\n' })
    store.ingest(ts.extract(root))
    local R = flowtype.solve(store, { open = false, explain = true })
    vim.fn.delete(root, 'rf')
    local function esc(key)
        local o = R.object(key)
        local e = o and R.escape_of(o)
        return e and e[2] ~= '<- not escaped', vim.inspect(e)
    end
    for _, k in ipairs({ 'type:string', 'type:number', 'type:boolean' }) do
        local e, d = esc(k)
        ok(not e, k .. ' is not in the unknown-code closure: ' .. d)
    end
    local et, dt = esc('tbl:m.lua:3:10')
    ok(et, 'the handed table escapes: ' .. dt)
    local ei, di = esc('tbl:m.lua:2:14')
    ok(ei, 'and what it holds: ' .. di)
    for k in pairs(R.xclosure()) do ok(not k:find('type:', 1, true), 'no type object counted as a hand-out root: ' .. k) end
end)

-- CART-1873: M.contracts' at(file) reads only that file's site contracts, grouped once — it had matched every record
-- against every file (WoW w3, 2,036 files x 368,784 contracts: 631 s). The SAME maps as the per-record scan (a later
-- record of one site still wins, a dropped id is out, every module contract in every file), and the cache key still
-- tells two record sets apart.
test('flowtype: entry contracts grouped by file — at() equals the full scan, in time independent of other files (CART-1873)', function ()
    local recs = {}
    for f = 1, 400 do
        for i = 1, 100 do recs[#recs + 1] = { id = ('c%d_%d'):format(f, i), site = ('f%d.lua:%d:0'):format(f, i), clauses = { 'no-write' }, src = 't' } end
    end
    recs[#recs + 1] = { id = 'late', site = 'f7.lua:3:0', clauses = { 'no-write', 'no-callback' }, src = 't' } -- (a later record of one site)
    for _, m in ipairs({ 'lpeg', 'ffi', 'bit' }) do recs[#recs + 1] = { id = 'mod-' .. m, module = m, clauses = { 'no-write' }, src = 't' } end
    local drop = { c9_5 = true, ['mod-ffi'] = true }
    local C = flowtype.contracts(nil, { contracts = recs, drop_contracts = drop })
    -- the reference: the full scan, in the records' order
    local function ref(file)
        local m = { mod = {}, site = {} }
        for _, c in ipairs(recs) do
            if not drop[c.id] then
                if c.module then m.mod[c.module] = c.id
                elseif c.site:match('^(.+):%d+:%d+$') == file then m.site[c.site] = c.id end
            end
        end
        return m
    end
    local t0 = vim.uv.hrtime()
    local got = {}
    for f = 1, 400 do got[f] = C.at(('f%d.lua'):format(f)) end
    local secs = (vim.uv.hrtime() - t0) / 1e9
    for _, f in ipairs({ 1, 7, 9, 400 }) do
        local m = got[f]
        local ids = { mod = {}, site = {} }
        for k, o in pairs(m.mod) do ids.mod[k] = o.rec.id end
        for k, o in pairs(m.site) do ids.site[k] = o.rec.id end
        eq(ref(('f%d.lua'):format(f)), ids, 'f' .. f .. ': the same map as the full scan')
    end
    eq('late', got[7].site['f7.lua:3:0'].rec.id, 'a later record of one site wins')
    eq(nil, got[9].site['f9.lua:5:0'], 'a dropped id is out')
    eq(nil, C.at('nofile.lua').site['f1.lua:1:0'], 'a file with no site contract has none')
    ok(secs < 0.5, ('at() over 400 files: %.2f s (the full scan took ~3.8 s)'):format(secs))
    -- the key: a record differing in any field is another key; the same records, the same key
    local C2 = flowtype.contracts(nil, { contracts = recs, drop_contracts = drop })
    eq(C.key, C2.key, 'the same records, the same key')
    local recs3 = vim.deepcopy(recs)
    recs3[#recs3].src = 'another source'
    ok(flowtype.contracts(nil, { contracts = recs3, drop_contracts = drop }).key ~= C.key, 'a changed src is another key')
    recs3 = vim.deepcopy(recs); recs3[1].clauses = { 'no-write', 'no-callback' }
    ok(flowtype.contracts(nil, { contracts = recs3, drop_contracts = drop }).key ~= C.key, 'changed clauses are another key')
    -- a SCOPED site contract holds at its own file only, though the scope lists it for every file under it
    local cfg = require 'cartograph.config'
    local saved = cfg.scoped
    local sroot = vim.fn.tempname()
    vim.fn.mkdir(sroot .. '/sub', 'p')
    for _, f in ipairs({ 'a', 'b' }) do local w = assert(io.open(sroot .. '/sub/' .. f .. '.lua', 'w')); w:write('return 1\n'); w:close() end
    cfg.scoped = { [sroot .. '/sub'] = { entry_contracts = { { id = 's1', site = 'sub/a.lua:1:0', clauses = { 'no-write' }, src = 't' } } } }
    -- (at() reads the scoped config when it is called: both reads before the config is restored)
    local okc, sa, sb = pcall(function ()
        local Cs = flowtype.contracts({ data = { root = sroot } }, {})
        return Cs.at('sub/a.lua').site, Cs.at('sub/b.lua').site
    end)
    cfg.scoped = saved
    vim.fn.delete(sroot, 'rf')
    assert(okc, sa)
    eq('s1', (sa['sub/a.lua:1:0'] or { rec = {} }).rec.id, 'the scoped site contract at its file')
    eq(nil, sb['sub/a.lua:1:0'], 'and not at another file of the scope')
end)

-- CART-1865: a dynamic `_G[k]` read whose key's literals are ALL known and name no host global reads what the named read
-- of those names reads — no "global the host defines" EXT (whose members are unknown code, CART-1864): `local k = "Foo";
-- _G[k]:m()` answers Foo's method, as `Foo:m()` does. Every key that may hold anything else keeps EXT: a computed string,
-- a parameter, a field read, a reassignment from a call, a name the host defines.
test('flowtype: a dynamic _G read with known literal keys naming no host global holds no host EXT (CART-1865)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local callrec = require 'cartograph.callrec'
    local function v_of(tail)
        local root = tree({ ['m.lua'] = table.concat({
            'A = {}', 'function A.m(self) return "A" end', 'B = {}', 'function B.m(self) return "B" end',
            'Foo = setmetatable({}, { __index = A })' }, '\n') .. '\n' .. tail })
        store.ingest(ts.extract(root))
        local R = flowtype.solve(store, { open = false })
        vim.fn.delete(root, 'rf')
        for _, c in ipairs(store.data.calls) do if callrec.full(c) == 'o:m' then return R.verdict(c), R end end
    end
    local function whole_A(v) return v and v.kind == 'exact' and not v.partial and #v.targets == 1 and tostring(v.targets[1]):match('A%.m') end
    local named = v_of('local o = Foo\no:m()\n')
    ok(whole_A(named), 'the named read: Foo\'s method, whole: ' .. vim.inspect(named))
    local lit, R = v_of('local k = "Foo"\nlocal o = _G[k]\no:m()\n')
    ok(whole_A(lit), 'the known literal key reads the same: ' .. vim.inspect(lit))
    eq(1, R.stats.hgskip, 'one host-global EXT withheld')
    -- every other key keeps EXT: no whole answer of Foo's method alone
    for _, tail in ipairs({
        'local k = "Fo" .. "o"\nlocal o = _G[k]\no:m()\n',                                      -- a computed string
        'local function f(k) local o = _G[k]; o:m() end\nf("Foo")\n',                          -- a parameter
        'local cfg = { name = "Foo" }\nlocal k = cfg.name\nlocal o = _G[k]\no:m()\n',           -- a field read
        'local k = "Foo"\nif A then k = tostring(B) end\nlocal o = _G[k]\no:m()\n',             -- reassigned from a call
        'local k = "print"\nlocal o = _G[k]\no:m()\n' }) do                                       -- a host global
        local v, Rk = v_of(tail)
        ok(not whole_A(v), 'keeps the host EXT: ' .. tail:gsub('\n', ' | ') .. ' => ' .. vim.inspect(v))
        eq(0, Rk and Rk.stats.hgskip, 'and no host EXT withheld: ' .. tail:gsub('\n', ' | '))
    end
    -- a key fed by a SATURATED local (past CAP: what it held is lost) is not known
    local cap = flowtype.CAP
    flowtype.CAP = 2
    local okc, _, Rs = pcall(v_of, 'local s = "Foo"\nif A then s = {} end\nif B then s = {} end\nif Foo then s = {} end\n'
        .. 'local k = "Foo"\nif B then k = s end\nlocal o = _G[k]\no:m()\n')
    flowtype.CAP = cap
    ok(okc, tostring(Rs))
    eq(0, Rs.stats.hgskip, 'a saturated local behind the key: the host EXT stays')
end)

-- CART-1901 (flowpath FLOW-0126): a number or boolean literal holds its type object, as a string literal holds STR; an
-- arithmetic / bitwise / length / unary-minus result a number, a comparison or `not` a boolean. "A scalar the solve does
-- not track" no longer reads as "nothing flows here", and {string, number} are two types. nil stays empty (absence).
test('flowtype: number and boolean values hold their type objects; nil stays empty (CART-1901)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = tree({ ['m.lua'] = table.concat({
        'N = 5', 'B = true', 'F = false', 'Z = nil',
        'M = N * 2 + 1', 'C = N < 3', 'L = #"xyz"', 'U = -N', 'NB = not B', 'BW = N & 1',
        'SN = "s"', 'if B then SN = 1 end' }, '\n') .. '\n' })
    store.ingest(ts.extract(root))
    local R = flowtype.solve(store, { open = false, explain = true })
    vim.fn.delete(root, 'rf')
    local function objs(name) local p = R.port('g:' .. name); local l = p and R.objs_of(p) or {}; table.sort(l); return l end
    eq({ 'type:number' }, objs('N'), 'a number literal')
    eq({ 'type:boolean' }, objs('B'), 'true')
    eq({ 'type:boolean' }, objs('F'), 'false')
    eq({}, objs('Z'), 'nil: nothing')
    eq({ 'type:number' }, objs('M'), 'arithmetic')
    eq({ 'type:boolean' }, objs('C'), 'a comparison')
    eq({ 'type:number' }, objs('L'), 'a length')
    eq({ 'type:number' }, objs('U'), 'unary minus')
    eq({ 'type:boolean' }, objs('NB'), 'not')
    eq({ 'type:number' }, objs('BW'), 'a bitwise operator')
    eq({ 'type:number', 'type:string' }, objs('SN'), 'a string and a number: two types')
end)

-- (CART-2021: once a FUNCTION may hold a metatable — debug.setmetatable(f, mt) — a call's __call route read every
-- function callee's metatable and ran its __call: `f()` returned the handler's result too. Lua calls a function as a
-- function; __call is consulted only for a value that is no function. Sound, but every call of every function in such a
-- program gained the handler's results. The route fixtures cannot see it — the answer was a superset)
test('flowtype: a function CALLED never runs its metatable\'s __call — a callable table still does (CART-2021)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = tree({
        ['m.lua'] = table.concat({
            'local A, Z, T = {}, {}, {}',
            'local function sinkf(x) return x end',
            'local function sinkp(x) return x end',
            'local function sinkt(x) return x end',
            'local function f() return Z end',
            'debug.setmetatable(f, { __call = function () return A end })',
            'sinkf(f())',
            'sinkp(print())',
            'local c = setmetatable({}, { __call = function () return T end })',
            'sinkt(c())' }, '\n') .. '\n',
    })
    store.ingest(ts.extract(root))
    local R = flowtype.solve(store, { open = false, argprobes = true })
    vim.fn.delete(root, 'rf')
    local objs = {}
    for _, c in ipairs(store.data.calls) do
        local nm = (c.to or ''):match('::(sink%a)@')
        if nm then local l, why = R.arg_objs(c, 1); objs[nm] = l and table.concat(vim.fn.sort(l), ' ') or why end
    end
    local A, Z, T = 'tbl:m.lua:0:16', 'tbl:m.lua:0:20', 'tbl:m.lua:0:24'
    eq(Z, objs.sinkf, 'f() is f\'s result only: ' .. vim.inspect(objs))
    ok(not tostring(objs.sinkp):find(A, 1, true), 'a C function called runs no __call either: ' .. vim.inspect(objs))
    eq(T, objs.sinkt, 'a callable TABLE runs its __call: ' .. vim.inspect(objs))
end)

-- (CART-2024, flowpath FLOW-0179's hunt n3: a numeric for's index — and ipairs' — held NO number site:
-- `for i = 2, 2 do x = i end` left x's set empty, so a "may this be a number" test missed it)
test('flowtype: a numeric for\'s index and ipairs\' index hold a number (CART-2024)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = tree({
        ['m.lua'] = table.concat({
            'local function sinkn(x) return x end',
            'local function sinki(x) return x end',
            'for i = 2, 2 do sinkn(i) end',
            'for i, v in ipairs({ 1 }) do sinki(i) end' }, '\n') .. '\n',
    })
    store.ingest(ts.extract(root))
    local R = flowtype.solve(store, { open = false, argprobes = true })
    vim.fn.delete(root, 'rf')
    local objs = {}
    for _, c in ipairs(store.data.calls) do
        local nm = (c.to or ''):match('::(sink%a)@')
        if nm then local l, why = R.arg_objs(c, 1); objs[nm] = l and table.concat(vim.fn.sort(l), ' ') or why end
    end
    eq('type:number', objs.sinkn, 'the numeric for\'s index: ' .. vim.inspect(objs))
    eq('type:number', objs.sinki, 'ipairs\' index: ' .. vim.inspect(objs))
end)

-- (CART-2026: a string literal naming a key was read as its SOURCE TEXT — `t['\102']` named a field `\102`, not f. The
-- route fixtures esckey_* pin a load, a constructor key, a store and a method; this pins rawget's key, the constant
-- local behind `_G[K]` (litkeys), and the soundness side: an escape whose meaning is the VERSION's (`\x66` is "f" on
-- 5.2+, "x66" on 5.1) and one spelling the solve's own metatable slot are a computed key)
test('flowtype: a string key spelled with escapes is its value; a version\'s escape is a computed key (CART-2026)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = tree({
        ['m.lua'] = table.concat({
            'local A, B, M = {}, {}, {}',
            'local function sinkr(x) return x end',
            'local function sinkx(x) return x end',
            'local function sinkh(x) return x end',
            'local function sinkg(x) return x end',
            'local t = { f = A, x66 = B }',
            [[local e = t['\102'] ]],
            'local function sinkz(x) return x end',
            [[sinkz(t['\300'])]],
            'local function sinkn(x) return x end',
            [[local t2 = { ['a\nb'] = A, z = B }]],
            "sinkn(t2['a\\\nb'])",
            [[sinkr(rawget(t, '\102'))]],
            [[sinkx(t['\x66'])]],
            [[local h = setmetatable({ ['\1mt'] = A }, M); sinkh(h['\1mt'])]],
            [[local K = 'L\105b'; _G[K] = B; sinkg(Lib)]],
            'local function sinkq(x) return x end',
            [[sinkq(require('\102oo').x)]],
            -- (a value-keyed instance's literal key, litkeys — CART-1729's shape: "\88" is "X")
            'local function sinkv(x) return x end',
            'local LIB = { libs = {} }',
            'function LIB:New(major) self.libs[major] = self.libs[major] or {}; return self.libs[major] end',
            [[local X = LIB:New("\88"); X.v = A]],
            'local Y = LIB:New("Y"); Y.v = B',
            'sinkv(LIB:New("X").v)' }, '\n') .. '\n',
        ['lua/foo.lua'] = 'local C = {}\nreturn { x = C }\n',
    })
    store.ingest(ts.extract(root))
    local R = flowtype.solve(store, { open = false, argprobes = true, litkeys = true, accesses = true })
    vim.fn.delete(root, 'rf')
    local objs = {}
    for _, c in ipairs(store.data.calls) do
        local nm = (c.to or ''):match('::(sink%a)@')
        if nm then local l, why = R.arg_objs(c, 1); objs[nm] = l and table.concat(vim.fn.sort(l), ' ') or why end
    end
    local A, B, M = 'tbl:m.lua:0:16', 'tbl:m.lua:0:20', 'tbl:m.lua:0:24'
    eq(A .. ' ' .. B, objs.sinkz, '"\\300" is no byte — Lua refuses it: a computed key, no crash: ' .. vim.inspect(objs))
    eq(A, objs.sinkn, 'a backslash-newline is a newline: "a\\<newline>b" is "a\\nb": ' .. vim.inspect(objs))
    eq(A, objs.sinkv, 'LIB:New("\\88") is the instance LIB:New("X") reads: ' .. vim.inspect(objs))
    -- (the ACCESS ROSTER names the field by its value — renamefield rewrites `t['\102']` with t.f; it had missed it)
    local named = false
    for _, r in ipairs(R.accesses or {}) do if r.field == 'f' and r.range[1] == 6 then named = true end end
    ok(named, 'the access t[\'\\102\'] is a row for field f')
    eq(A, objs.sinkr, 'rawget(t, "\\102") is t.f: ' .. vim.inspect(objs))
    eq(A .. ' ' .. B, objs.sinkx, '"\\x66" is f or x66 by version: a computed key, both: ' .. vim.inspect(objs))
    ok(not tostring(objs.sinkh):find(M, 1, true), '"\\1mt" is a user key, never the metatable slot: ' .. vim.inspect(objs))
    eq(B, objs.sinkg, 'a constant local "L\\105b" keys _G as Lib (litkeys): ' .. vim.inspect(objs))
    eq('tbl:lua/foo.lua:0:10', objs.sinkq, 'require("\\102oo") is the module foo: ' .. vim.inspect(objs))
end)

-- (CART-2029, flowpath's hunt0180 b11 / b13 / b14: a NATIVE as a metatable's __index was linked as a prototype TABLE —
-- the load read the native's (absent) fields: `setmetatable({}, { __index = assert }).x` held nothing, untainted, where
-- Lua calls assert(t, "x") and answers t. A native handler is CALLED as a Lua one is: its model runs — assert returns
-- its arguments, next the table's keys — or, with none, the call is lost and the load's value tainted)
test('flowtype: a native __index handler is called — its model answers, or the load is lost (CART-2029)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = tree({
        ['m.lua'] = table.concat({
            'local A = setmetatable({}, { __index = assert })',
            'local function sinka(x) return x end',
            'sinka(A.x)',
            'local K = {}',
            'local t = setmetatable({ [K] = true }, { __index = next })',
            'local function sinkn(x) return x end',
            'sinkn(t[nil])',
            'local B = setmetatable({}, { __index = debug.traceback })',
            'local function sinkb(x) return x end',
            'sinkb(B.x)',
            'local function sinke(x) return x end',
            'local T = setmetatable({}, { __index = tostring, __tostring = function () error(K) end })',
            'local okt, et = pcall(function () local v = T.x end)',
            'sinke(et)',
            'local P = { x = K }',
            'local C = setmetatable({}, { __index = P })',
            'local function sinkp(x) return x end',
            'sinkp(C.x)' }, '\n') .. '\n',
    })
    store.ingest(ts.extract(root))
    local R = flowtype.solve(store, { open = false, argprobes = true })
    vim.fn.delete(root, 'rf')
    local objs = {}
    for _, c in ipairs(store.data.calls) do
        local nm = (c.to or ''):match('::(sink%a)@')
        if nm then local l, why = R.arg_objs(c, 1); objs[nm] = l and table.concat(vim.fn.sort(l), ' ') or why end
    end
    eq('tbl:m.lua:0:23', objs.sinka, 'assert(A, "x") is A: ' .. vim.inspect(objs))
    ok(tostring(objs.sinkn):find('tbl:m.lua:3:10', 1, true), 'next(t, nil) is a key of t, K: ' .. vim.inspect(objs))
    eq('partial', objs.sinkb, 'debug.traceback has no model: a lost call, the load partial: ' .. vim.inspect(objs))
    ok(tostring(objs.sinke):find('tbl:m.lua:3:10', 1, true), 'what a native handler raises — tostring runs __tostring, which raises K — reaches the load\'s pcall: ' .. vim.inspect(objs))
    eq('tbl:m.lua:3:10', objs.sinkp, 'a TABLE __index is still a prototype: ' .. vim.inspect(objs))
end)

-- (CART-2030, flowpath's hunt0180 b08 / b15: tables a builtin makes had NO SITE. os.date's signature returns
-- `string|osdate`, a union the signature path types as nothing — `local P = os.date('*t'); P.k = A; P.k` read nothing,
-- untainted, where Lua's '*t' is a fresh table. By the literal format: '*t' / '!*t' a table of its own per call, its
-- fields the profile's osdate class's scalar types; any other literal, or none, a string; a computed format both.
-- package.preload, a table require reads, had no site either: its store went nowhere)
test('flowtype: os.date("*t") is a fresh table per call; package.preload is a table (CART-2030)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = tree({
        ['m.lua'] = table.concat({
            'local A = {}',
            'local function sinkd(x) return x end',
            'local P = os.date("*t")',
            'P.k = A',
            'sinkd(P.k)',
            'local function sinky(x) return x end',
            'sinky(os.date("!*t").isdst)',
            'local function sinks(x) return x end',
            'sinks(os.date("%Y"))',
            'local function sinke(x) return x end',
            'sinke(os.date())',
            'local function sinkn(x) return x end',
            'local fm = ("*T"):lower()',
            'sinkn(os.date(fm))',
            'local function sinkq(x) return x end',
            'local Q = os.date("*t")',
            'sinkq(Q.k)',
            'local function sinkp(x) return x end',
            'local R = package.preload',
            'R.k = A',
            'sinkp(R.k)' }, '\n') .. '\n',
    })
    store.ingest(ts.extract(root))
    local R = flowtype.solve(store, { open = false, argprobes = true })
    vim.fn.delete(root, 'rf')
    local objs = {}
    for _, c in ipairs(store.data.calls) do
        local nm = (c.to or ''):match('::(sink%a)@')
        if nm then local l, why = R.arg_objs(c, 1); objs[nm] = l and table.concat(vim.fn.sort(l), ' ') or why end
    end
    local A = 'tbl:m.lua:0:10'
    eq(A, objs.sinkd, 'os.date("*t") is a table: P.k = A reads back A: ' .. vim.inspect(objs))
    eq('', objs.sinkq, 'a table of its OWN per call: another call\'s k is not A: ' .. vim.inspect(objs))
    eq('type:boolean', objs.sinky, '"!*t" too, its fields the osdate class\'s: ' .. vim.inspect(objs))
    eq('type:string', objs.sinks, 'any other literal format is a string: ' .. vim.inspect(objs))
    eq('type:string', objs.sinke, 'no format is "%c", a string: ' .. vim.inspect(objs))
    ok(tostring(objs.sinkn):find('type:string', 1, true) and tostring(objs.sinkn):find('osdate:', 1, true), 'a computed format: both: ' .. vim.inspect(objs))
    eq('partial', objs.sinkp, 'package.preload holds A — and require reads it, so it is the host\'s: partial: ' .. vim.inspect(objs))
end)

-- (CART-2031, flowpath FLOW-0184's l17 / l24 / q08: lua5.1, LuaJIT and lua5.2 print each argument through the value
-- the GLOBAL tostring holds — a closure assigned there ran with no call; 5.4 does not. And debug.setmetatable returns
-- true on 5.1 / LuaJIT, its target on 5.2+ — the model had copied the target. Unstated: every version's behaviour)
test('flowtype: print calls the global tostring before 5.4; debug.setmetatable returns true on 5.1 (CART-2031)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = tree({ ['m.lua'] = table.concat({
        'local A, B = {}, {}',
        'local function sinkt(x) return x end',
        'local old = tostring',
        'tostring = function (v) sinkt(v); return "" end',
        'print(B)',
        'tostring = old',
        'local function sinkr(x) return x end',
        'sinkr(debug.setmetatable(5, { __index = {} }))',
        'debug.setmetatable(0, nil)',
        'local function sinkn(x) return x end',
        'local tostring = function (v) sinkn(v); return "" end',
        'print(A)' }, '\n') .. '\n' })
    store.ingest(ts.extract(root))
    local P = require 'cartograph.spec.profile'
    local old, oldp = P.load, store.data.profile
    local function run(lv)
        -- (only the stub profile: the base runtime's — debug.setmetatable's native — loads as it does)
        P.load = function (nm, ...) if nm == 'stub' then return { lua_version = lv } end return old(nm, ...) end
        store.data.profile = lv and 'stub' or nil
        local okr, R = pcall(flowtype.solve, store, { open = false, argprobes = true })
        P.load, store.data.profile = old, oldp
        if not okr then error(R, 0) end
        local objs = {}
        for _, c in ipairs(store.data.calls) do
            local nm = (c.to or ''):match('::(sink%a)@')
            if nm then local l, why = R.arg_objs(c, 1); objs[nm] = l and table.concat(vim.fn.sort(l), ' ') or why end
        end
        return objs
    end
    local A, B = 'tbl:m.lua:0:13', 'tbl:m.lua:0:17'
    local o = run(nil)
    eq({ sinkt = A .. ' ' .. B, sinkr = 'type:boolean type:number', sinkn = '' }, o,
        'unstated: print calls the global tostring (flow-insensitively, print(A) too), the result both; a LOCAL tostring is not print\'s')
    eq({ sinkt = A .. ' ' .. B, sinkr = 'type:boolean', sinkn = '' }, run('5.1'), '5.1: the call, and true')
    eq({ sinkt = A .. ' ' .. B, sinkr = 'type:number', sinkn = '' }, run('5.2'), '5.2: the call, and the target')
    eq({ sinkt = '', sinkr = 'type:number', sinkn = '' }, run('5.4'), '5.4: print calls no global')
    vim.fn.delete(root, 'rf')
end)

-- (CART-2012: a table builtin reached BY VALUE runs its model, and the models were raw — a __len or __index FUNCTION
-- never ran: `L.c = table.concat; L.c(H)` called no handler. Checked: lua5.1 / LuaJIT run none, lua5.2 __len (sort
-- too), lua5.4 __len, __index on every read and __newindex on remove's / sort's writes. Unstated: every version's)
test('flowtype: table builtins by value run __len (5.2+) and __index / __newindex (5.3+) (CART-2012)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = tree({ ['m.lua'] = table.concat({
        'local L = { u = unpack, r = table.remove, s = table.sort, c = table.concat, i = table.insert }',
        'local A = {}',
        'local P = { A }',
        'local function sinku(x) return x end',
        'local function sinkr(x) return x end',
        'local function sinks(x) return x end',
        'local function sinkh(x) return x end',
        'local function sinkl(x) return x end',
        'local function sinkw(x) return x end',
        'local function sinkx(x) return x end',
        'local function sinky(x) return x end',
        'local T = setmetatable({}, { __index = P })',
        'sinku(L.u(T))',
        'sinkr(L.r(T))',
        'L.s(T, function (a, b) sinks(a); return false end)',
        'local H = setmetatable({}, { __index = function (t, k) sinkh(t); return "s" end })',
        'L.c(H)',
        'local N = setmetatable({}, { __len = function (t) sinkl(t); return 0 end })',
        'L.i(N, 1)',
        'local W = setmetatable({}, { __len = function () return 1 end, __newindex = function (t, k, v) sinkw(t) end })',
        'L.r(W)',
        'local S2 = setmetatable({}, { __len = function (t) sinkx(t); return 0 end })',
        'L.s(S2)',
        'local S3 = setmetatable({}, { __len = function (t) sinky(t); return 0 end })',
        'table.sort(S3)',
        'local function sinkv(x) return x end',
        'local U2 = setmetatable({}, { __len = function (t) sinkv(t); return 0 end })',
        'L.u(U2)',
        'local function sinkz(x) return x end',
        'local Z = setmetatable({}, { __len = function () return 2 end, __index = function (t, k) return k end, __newindex = function (t, k, v) sinkz(t); rawset(t, k, v) end })',
        'L.s(Z, function () return true end)',
        'local function sinkk(x) return x end',
        'local K = setmetatable({}, { __len = function () return 1 end, __index = function (t, k) sinkk(k) end })',
        'L.u(K)' }, '\n') .. '\n' })
    store.ingest(ts.extract(root))
    local P = require 'cartograph.spec.profile'
    local old, oldp = P.load, store.data.profile
    local function run(lv)
        P.load = function (nm, ...) if nm == 'stub' then return { lua_version = lv } end return old(nm, ...) end
        store.data.profile = lv and 'stub' or nil
        local okr, R = pcall(flowtype.solve, store, { open = false, argprobes = true })
        P.load, store.data.profile = old, oldp
        if not okr then error(R, 0) end
        local objs = {}
        for _, c in ipairs(store.data.calls) do
            local nm = (c.to or ''):match('::(sink%a)@')
            if nm then local l, why = R.arg_objs(c, 1); objs[nm] = l and table.concat(vim.fn.sort(l), ' ') or why end
        end
        return objs
    end
    local A, H, N, W, S2, S3 = 'tbl:m.lua:1:10', 'tbl:m.lua:15:23', 'tbl:m.lua:17:23', 'tbl:m.lua:19:23', 'tbl:m.lua:21:24', 'tbl:m.lua:23:24'
    local U2, Z = 'tbl:m.lua:26:24', 'tbl:m.lua:29:23'
    local all = { sinku = A, sinkr = A, sinks = A, sinkh = H, sinkl = N, sinkw = W, sinkx = S2, sinky = S3, sinkv = U2, sinkz = Z }
    -- (the handler's KEY: the template's number — the string beside it is CART-2036's lookup)
    local function key(o) local k = o.sinkk; o.sinkk = nil; return k end
    local o = run(nil)
    ok(tostring(key(o)):find('type:number', 1, true), 'unstated: __index(t, k) is called with the read\'s numeric key')
    eq(all, o, 'unstated: every version\'s — the handlers run, the prototype is read')
    o = run('5.4')
    ok(tostring(key(o)):find('type:number', 1, true), '5.4: the key')
    eq(all, o, '5.4: all')
    o = run('5.1')
    eq('', key(o), '5.1: no handler')
    eq({ sinku = '', sinkr = '', sinks = '', sinkh = '', sinkl = '', sinkw = '', sinkx = '', sinky = '', sinkv = '', sinkz = '' }, o, '5.1: raw, none')
    o = run('5.2')
    o.sinkh, o.sinkk = nil, nil -- (5.2 reads raw, but __len's lookup runs a FUNCTION __index: CART-2036)
    eq({ sinku = '', sinkr = '', sinks = '', sinkl = N, sinkw = '', sinkx = S2, sinky = S3, sinkv = U2, sinkz = '' }, o, '5.2: __len alone (sort\'s, by name too)')
    vim.fn.delete(root, 'rf')
end)

-- (CART-2044: the solve's side of a ---@meta declaration — a local or a field function declared there is EXT too, and a
-- call of it hands its arguments to unknown code)
test('flowtype: a ---@meta declaration is the host\'s function, EXT, for a global, a field and a local (CART-2044)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = tree({
        ['meta.lua'] = table.concat({ '---@meta', 'H, O = {}, {}', 'function hostmake() end', 'function H.make() end',
            'local function lmake() end', 'sinkl(lmake())', 'function O:meth() end' }, '\n') .. '\n',
        ['use.lua'] = table.concat({ 'function sinkg(x) return x end', 'function sinkf(x) return x end',
            'function sinkl(x) return x end', 'function sinkm(x) return x end', 'sinkg(hostmake())', 'sinkf(H.make())',
            'sinkm(O:meth())' }, '\n') .. '\n' })
    store.ingest(ts.extract(root))
    -- (selfseed: a method declared there must not seed some other closure's self — the walk's last one, CART-1715)
    local R = flowtype.solve(store, { open = false, argprobes = true, selfseed = true })
    local objs = {}
    for _, c in ipairs(store.data.calls) do
        local nm = (c.to or ''):match('::(sink%a)@')
        if nm then local l, why = R.arg_objs(c, 1); objs[nm] = l and table.concat(vim.fn.sort(l), ' ') or why end
    end
    eq({ sinkg = 'external', sinkf = 'external', sinkl = 'external', sinkm = 'partial' }, objs,
        'each declaration\'s call returns unknown code; a METHOD\'s also hands it O as self, so O.meth itself reads partial')
    vim.fn.delete(root, 'rf')
end)

-- (CART-2043, flowpath FLOW-0183 hunt0183: a library's VALUE members read nothing — jit.opt and package.loaders are
-- TABLES, io.stdout a userdata, package.path a string. The luajit profile now carries each member's kind as LuaJIT
-- measured it and the class each namespace is (iolib types io); a package table starts with the host's entries, EXT)
test('flowtype: library value members have objects - tables, the class\'s host type, scalars (CART-2043)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local P = require('cartograph.spec.profile').load('luajit')
    eq('iolib', P.ns_class and P.ns_class.io, 'the meta\'s class block ends at io = {}')
    eq('table', P.types.package.kinds.loaders, 'measured: package.loaders is a table')
    eq('userdata', P.types.io.kinds.stdout, 'and io.stdout a userdata')
    local root = tree({ ['m.lua'] = table.concat({
        'local A = {}',
        'local function sinko(x) return x end', 'local function sinkf(x) return x end', 'local function sinkp(x) return x end',
        'local function sinkl(x) return x end', 'local function sinkm(x) return x end',
        'jit.opt.k = A', 'sinko(jit.opt.k)', 'sinkf(io.stdout)', 'sinkp(package.path)', 'sinkl(package.loaders[1])',
        'sinkm(math.pi)' }, '\n') .. '\n' })
    store.ingest(ts.extract(root))
    local R = flowtype.solve(store, { open = false, argprobes = true })
    local objs = {}
    for _, c in ipairs(store.data.calls) do
        local nm = (c.to or ''):match('::(sink%a)@')
        if nm then local l, why = R.arg_objs(c, 1); objs[nm] = l and table.concat(vim.fn.sort(l), ' ') or why end
    end
    eq({ sinko = 'tbl:m.lua:0:10', sinkf = 'type:file', sinkp = 'type:string', sinkl = 'external', sinkm = 'type:number' }, objs,
        'jit.opt holds what was stored; io.stdout is a file; package.path a string; a host loader unknown code; math.pi a number')
    vim.fn.delete(root, 'rf')
    -- (explain: a host loader's unknown value traces to its root — the host filled the table)
    -- (receivers are probed where a method name is ambiguous: two tree m's)
    local r2 = tree({ ['m.lua'] = 'local A, B = {}, {}\nfunction A.m(self) return 1 end\nfunction B.m(self) return 2 end\n'
        .. 'local L = package.loaders[1]\nlocal function u() return L:m() end\n' })
    store.ingest(ts.extract(r2))
    local X = flowtype.solve(store, { open = false, explain = true })
    local callrec = require 'cartograph.callrec'
    local c
    for _, x in ipairs(store.data.calls) do if callrec.full(x) == 'L:m' then c = x end end
    local u = c and X.unknown_of(c)
    eq({ cause = 'host-table', root = 'host-table' }, u and { cause = u.cause, root = u.root }, 'unknown code the host put there')
    eq(0, X.stats.xnosrc, 'and every such arrival has its root')
    vim.fn.delete(r2, 'rf')
end)

-- (CART-2035: a builtin whose declared return is a UNION got no object at all — onetype calls a real union none — so its
-- result was empty and untainted under the nvim profile: vim.diff `string|integer[][]`, vim.fn.has `0|1`, stdpath
-- `string|string[]`, vim.secure.read `(boolean|string|nil)`. Each part is now an object; a literal part its scalar
-- type; a generic part its argument where it binds (tbl_deep_extend's `T2` the vararg), else `any` (tainted). os.date
-- keeps its format-decided result, CART-2030)
test('flowtype: a union return is each of its parts; literals scalar, a bound generic its argument (CART-2035)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = tree({ ['m.lua'] = table.concat({
        'local function sinkd(x) return x end', 'local function sinke(x) return x end', 'local function sinkh(x) return x end',
        'local function sinks(x) return x end', 'local function sinkr(x) return x end', 'local function sinkt(x) return x end',
        'local A, B = { a = 1 }, { b = 2 }',
        'sinkd(vim.diff("a", "b"))',
        'sinke(vim.tbl_deep_extend("force", A, B))',
        'sinkh(vim.fn.has("nvim"))',
        'sinks(vim.fn.stdpath("data"))',
        'sinkr(vim.secure.read("x"))',
        'sinkt(os.date("%c"))',
        'local function sinkw(x) return x end',
        'sinkw(vim.fn.win_gettype())',
        'local function sinkq(x) return x end',
        'sinkq(vim.treesitter.get_parser(0):source())' }, '\n') .. '\n' })
    store.ingest(ts.extract(root))
    local oldp = store.data.profile
    store.data.profile = 'nvim'
    local okr, R = pcall(flowtype.solve, store, { open = false, argprobes = true })
    store.data.profile = oldp
    if not okr then error(R, 0) end
    local objs, ecall = {}, nil
    for _, c in ipairs(store.data.calls) do
        local nm = (c.to or ''):match('::(sink%a)@')
        if nm then local l, why = R.arg_objs(c, 1); objs[nm] = l and table.concat(vim.fn.sort(l), ' ') or why end
        if nm == 'sinke' then ecall = c end
    end
    eq({ sinkd = 'type:integer[][] type:string', sinke = 'partial', sinkh = 'type:integer', sinks = 'type:string type:string[]',
        sinkr = 'type:boolean type:string', sinkt = 'type:string', sinkw = 'type:string',
        sinkq = 'type:integer type:string' }, objs,
        'each part an object, a typed receiver\'s method too (LanguageTree:source); 0|1 an integer; \'autocmd\'|\'command\'|… a string; nil dropped; os.date still by its format')
    -- (tbl_deep_extend `T1|T2`: T2 binds the vararg — A and B reach the result — T1 binds nothing: `any`, the taint.
    -- R.objs_of is an explain instrument: a second solve, explain on)
    store.data.profile = 'nvim'
    local okx, X = pcall(flowtype.solve, store, { open = false, argprobes = true, explain = true })
    store.data.profile = oldp
    if not okx then error(X, 0) end
    local held = {}
    for _, o in ipairs(X.objs_of(X.arg_port(ecall, 1)) or {}) do held[#held + 1] = o end
    table.sort(held)
    ok(vim.tbl_contains(held, 'tbl:m.lua:6:13') and vim.tbl_contains(held, 'tbl:m.lua:6:24'), 'the bound generic is its arguments: ' .. vim.inspect(held))
    vim.fn.delete(root, 'rf')
    -- (a `|` INSIDE a part is no split: no shipped signature has one today, so a stub profile states it)
    local r2 = tree({ ['m.lua'] = 'local function sinku(x) return x end\nsinku(xlib.f())\n' })
    store.ingest(ts.extract(r2))
    local P = require 'cartograph.spec.profile'
    local old = P.load
    P.load = function (nm, ...)
        if nm == 'stub' then return { sigs = { ['xlib#f'] = { returns = { { type = 'table<string, integer|string>|boolean' } } } } } end
        return old(nm, ...)
    end
    store.data.profile = 'stub'
    local oku, U = pcall(flowtype.solve, store, { open = false, argprobes = true })
    P.load, store.data.profile = old, oldp
    if not oku then error(U, 0) end
    local got
    for _, c in ipairs(store.data.calls) do
        if (c.to or ''):match('::sinku@') then local l, why = U.arg_objs(c, 1); got = l and table.concat(vim.fn.sort(l), ' ') or why end
    end
    eq('type:boolean type:table<string, integer|string>', got, 'two parts, the table one whole')
    vim.fn.delete(r2, 'rf')
end)

-- (CART-2048: a by-name call took the profile signature its SPELLING named — module-meta signatures are keyed by the
-- meta file's LOCAL table (jit.util's `util#funcinfo`, string.buffer's `buffer#new`), so a tree's own `local util = {}`
-- borrowed LuaJIT's declared returns and `local buffer = {}` a type:string.buffer; flowpath's r02 (`local debug =
-- { getinfo = wrap }`) a debuginfo. The root must be the global: unshadowed, or a local declared from it)
test('flowtype: a by-name signature applies only where the root IS the global, or a local alias of it (CART-2048)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = tree({ ['m.lua'] = table.concat({
        'local function sinku(x) return x end', 'local function sinkb(x) return x end', 'local function sinkd(x) return x end',
        'local function sinkt(x) return x end', 'local function sinko(x) return x end',
        'local util, buffer = {}, {}',
        'function util.funcinfo() return {} end',
        'function buffer.new() return {} end',
        'sinku(util.funcinfo())',
        'sinkb(buffer.new())',
        'local vim = vim',
        'sinkd(vim.diff("a", "b"))',
        'sinkt(os.time())',
        'do local os = { time = function () return {} end }; sinko(os.time()) end' }, '\n') .. '\n' })
    store.ingest(ts.extract(root))
    local oldp = store.data.profile
    store.data.profile = 'nvim'
    local okr, R = pcall(flowtype.solve, store, { open = false, argprobes = true })
    store.data.profile = oldp
    if not okr then error(R, 0) end
    local objs = {}
    for _, c in ipairs(store.data.calls) do
        local nm = (c.to or ''):match('::(sink%a)@')
        if nm then local l, why = R.arg_objs(c, 1); objs[nm] = l and table.concat(vim.fn.sort(l), ' ') or why end
    end
    eq({ sinku = 'tbl:m.lua:6:32', sinkb = 'tbl:m.lua:7:29', sinkd = 'type:integer[][] type:string', sinkt = 'type:integer',
        sinko = 'tbl:m.lua:13:42' }, objs,
        'a local util / buffer / os is the tree\'s own; `local vim = vim` and the global os keep their signatures')
    vim.fn.delete(root, 'rf')
end)

-- (CART-2034: package.searchers is a table on 5.2+ — LuaJIT, the profile's interpreter, has loaders instead, so it was
-- never a member and read nothing: flowpath refused `package.loaders or package.searchers` as
-- host-member:package.searchers. The meta declares it under `---@version >5.2`; luadistill keeps that as
-- declared_members, and flowtype gives it package's host-table site where the code may run on 5.2+)
test('flowtype: package.searchers is a host table where the code may be 5.2+, absent on a stated 5.1 (CART-2034)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local P = require 'cartograph.spec.profile'
    eq('>5.2', P.load('luajit').declared_members.package.searchers.version, 'distilled from the meta\'s version tag')
    local root = tree({ ['m.lua'] = 'local function sinks(x) return x end\nlocal A = {}\npackage.searchers.k = A\nsinks(package.searchers.k)\n' })
    store.ingest(ts.extract(root))
    local old, oldp = P.load, store.data.profile
    local function run(lv)
        P.load = function (nm, ...) if nm == 'stub' then return { lua_version = lv } end return old(nm, ...) end
        store.data.profile = lv and 'stub' or nil
        local okr, R = pcall(flowtype.solve, store, { open = false, argprobes = true })
        P.load, store.data.profile = old, oldp
        if not okr then error(R, 0) end
        for _, c in ipairs(store.data.calls) do
            if (c.to or ''):match('::sinks@') then local l, why = R.arg_objs(c, 1); return l and table.concat(vim.fn.sort(l), ' ') or why end
        end
    end
    eq('partial', run(nil), 'unstated: a host table (a store escapes it, as preload / loaders)')
    eq('partial', run('5.4'), '5.4: the same')
    eq('', run('5.1'), '5.1: no such member — it reads nothing')
    vim.fn.delete(root, 'rf')
end)
-- ★ A SCRIPT'S TOP LEVEL IS THE GLOBAL SCOPE (CART-2178): a function declared at the top of one script is the global
-- another script reads, and a global another script assigns is what the declaring script's own name holds. A module's
-- top level (import / export) and a CommonJS file's (a free `module` / `exports` / `require`) are their own
test('flowtype (js): a script\'s top-level declaration is the global other scripts read and write; a module\'s is not (CART-2178)', function ()
    if not parser_available('javascript') then skip 'no javascript parser' end
    local function probes(files)
        local root = tree(files)
        store.ingest(ts.extract(root))
        local by = {}
        for _, p in ipairs(flowtype.of(store, { open = false }).probes) do
            by[p.file .. ':' .. p.line .. ':' .. p.member] = p.kind .. ':' .. table.concat(p.targets or {}, ',')
        end
        vim.fn.delete(root, 'rf')
        return by
    end
    local by = probes {
        ['a.js'] = 'function Maker2() { return { go2: function () { return 2 } } }\nvar cfg = null\nfunction use() { return cfg.run() }\n',
        ['b.js'] = 'new Maker2().go2()\nMaker2().go2()\ncfg = { run: function () { return 1 } }\n',
    }
    eq('exact:a.js::go2@0', by['b.js:0:go2'], vim.inspect(by))
    eq('exact:a.js::go2@0', by['b.js:1:go2'], vim.inspect(by))
    eq('exact:b.js::run@2', by['a.js:2:run'], 'another script\'s write reaches the declaring script\'s own name: ' .. vim.inspect(by))
    for _, a in ipairs({
        'export function Maker2() { return { go2: function () { return 2 } } }\n',
        'function Maker2() { return { go2: function () { return 2 } } }\nmodule.exports = Maker2\n',
    }) do
        local m = probes { ['a.js'] = a, ['b.js'] = 'new Maker2().go2()\n' }
        ok(not (m['b.js:0:go2'] or ''):find('exact', 1, true), 'a module\'s top level is not global: ' .. vim.inspect(m))
    end
    -- two scripts that each declare `init` keep their own: each one's call stays exact, a third script's read sees both
    local d = probes {
        ['a.js'] = 'function init() { return { go: function () { return 1 } } }\ninit().go()\n',
        ['b.js'] = 'function init() { return { go: function () { return 2 } } }\ninit().go()\n',
        ['c.js'] = 'init().go()\n',
    }
    eq('exact:a.js::go@0', d['a.js:1:go'], vim.inspect(d))
    eq('exact:b.js::go@0', d['b.js:1:go'], vim.inspect(d))
    eq('set:a.js::go@0,b.js::go@0', d['c.js:0:go'], vim.inspect(d))
end)
-- ★ HOISTING (CART-2217): a function body may call a function, class or const declared BELOW it in the same file or
-- block; the name is the file's / block's own binding, never the global of that name
test('flowtype (ts): a call to a function or const declared later in the file reaches it (CART-2217)', function ()
    if not parser_available('typescript') then skip 'no typescript parser' end
    local root = tree({ ['m.ts'] = table.concat({
        'export function f() { return g().go() }',
        'function g() { return { go() { return 1 } } }',
        'export function h() { return k().run() }',
        'const k = () => ({ run() { return 2 } })',
        'export function w() { { const u = () => v().zz(); u() } function v() { return { zz() { return 3 } } } }',
        'export class A { m() { return new B().bm() } }',
        'class B { bm() { return 4 } }',
        'export function y() { if (1) { const u = () => q().qq(); const q = () => ({ qq() { return 5 } }); u() } }',
    }, '\n') })
    store.ingest(ts.extract(root))
    local by = {}
    for _, p in ipairs(flowtype.of(store, { open = false }).probes) do
        by[p.line .. ':' .. p.member] = p.kind .. ':' .. table.concat(p.targets or {}, ',')
    end
    vim.fn.delete(root, 'rf')
    eq('exact:m.ts::go@1', by['0:go'], vim.inspect(by))
    eq('exact:m.ts::run@3', by['2:run'], vim.inspect(by))
    eq('exact:m.ts::zz@4', by['4:zz'], 'a function body\'s own declarations hoist too: ' .. vim.inspect(by))
    eq('exact:m.ts::B.bm@6', by['5:bm'], vim.inspect(by))
    eq('exact:m.ts::qq@7', by['7:qq'], 'a block\'s own declarations hoist within the block: ' .. vim.inspect(by))
end)
-- ★ ONLY A SCRIPT'S DECLARATION MAKES A GLOBAL THE TREE'S OWN (CART-2216): a module's (import / export) or a CommonJS
-- file's top-level name is private to it, so another file's free read of that name is unknown code's global — it was
-- kept off EXT and answered a confident none
test('flowtype (js): a free read of a name only a MODULE declares is unknown, not a confident none (CART-2216)', function ()
    if not parser_available('javascript') then skip 'no javascript parser' end
    local function probes(files)
        local root = tree(files)
        store.ingest(ts.extract(root))
        local by = {}
        for _, p in ipairs(flowtype.of(store, { open = false }).probes) do
            by[p.file .. ':' .. p.line .. ':' .. p.member] = p.kind .. (p.partial and '~' or '')
        end
        vim.fn.delete(root, 'rf')
        return by
    end
    for _, m in ipairs({
        'export function Mk() { return { go: function () { return 3 } } }\n',
        'function Mk() { return { go: function () { return 3 } } }\nmodule.exports = Mk\n',
        "import { Mk } from './k.js'\n", -- (an imported name: bound by declare's own path, not hoisted)
    }) do
        local by = probes { ['m.js'] = m, ['u.js'] = 'Mk().go()\n' }
        eq('unknown', by['u.js:0:go'], vim.inspect(by))
    end
    -- a script's declaration still makes it the tree's own: no unknown code's value joins it
    local s = probes { ['m.js'] = 'function Mk() { return { go: function () { return 3 } } }\n', ['u.js'] = 'Mk().go()\n' }
    eq('exact', s['u.js:0:go'], vim.inspect(s))
end)
-- ★ .mjs AND .cjs ARE WALKED (CART-2215): the extractor took them and flowtype skipped them — no probe, no exports. An
-- .mjs file is an ES module and a .cjs file CommonJS by its extension: neither's top level is global
test('flowtype (js): .mjs and .cjs files are walked, and their top level is their own (CART-2215)', function ()
    if not parser_available('javascript') then skip 'no javascript parser' end
    local root = tree({
        ['lib.mjs'] = 'export function mk() { return { go: function () { return 1 } } }\nfunction Own() { return { own: function () { return 2 } } }\n',
        ['use.mjs'] = "import { mk } from './lib.mjs'\nmk().go()\n",
        ['c.cjs'] = 'function Cj() { return { cj: function () { return 3 } } }\nCj().cj()\n',
        ['s.js'] = 'Own().own()\nCj().cj()\n',
    })
    store.ingest(ts.extract(root))
    local by = {}
    for _, p in ipairs(flowtype.of(store, { open = false }).probes) do
        by[p.file .. ':' .. p.line .. ':' .. p.member] = p.kind .. ':' .. table.concat(p.targets or {}, ',')
    end
    vim.fn.delete(root, 'rf')
    eq('exact:lib.mjs::go@0', by['use.mjs:1:go'], 'an .mjs import reaches its export: ' .. vim.inspect(by))
    eq('exact:c.cjs::cj@0', by['c.cjs:1:cj'], 'a .cjs file\'s own calls get probes: ' .. vim.inspect(by))
    ok(not (by['s.js:0:own'] or ''):find('exact', 1, true), 'an .mjs top level is not global: ' .. vim.inspect(by))
    ok(not (by['s.js:1:cj'] or ''):find('exact', 1, true), 'a .cjs top level is not global: ' .. vim.inspect(by))
end)
-- ★ .mts AND .cts ARE TYPESCRIPT (CART-2218): extracted with the typescript grammar (type syntax parses), walked, their
-- top level their own; `./x.mjs` in an import names the source x.mts, as TypeScript resolves it
test('flowtype (ts): .mts and .cts files are extracted as typescript and walked; ./x.mjs imports x.mts (CART-2218)', function ()
    if not parser_available('typescript') then skip 'no typescript parser' end
    local root = tree({
        ['lib.mts'] = 'export function mk(): { go(): number } { return { go(): number { return 1 } } }\nfunction Own(): { own(): number } { return { own() { return 2 } } }\n',
        ['use.mts'] = "import { mk } from './lib.mjs'\nconst n: number = mk().go()\n",
        ['c.cts'] = 'function Cj(): { cj(): number } { return { cj() { return 3 } } }\nconst m: number = Cj().cj()\n',
        ['s.ts'] = 'Own().own()\nCj().cj()\n',
    })
    local data = ts.extract(root)
    store.ingest(data)
    local fns = {}
    for _, n in ipairs(data.nodes) do if n.kind == 'function' then fns[n.file .. ':' .. n.name] = true end end
    local by = {}
    for _, p in ipairs(flowtype.of(store, { open = false }).probes) do
        by[p.file .. ':' .. p.line .. ':' .. p.member] = p.kind .. ':' .. table.concat(p.targets or {}, ',')
    end
    vim.fn.delete(root, 'rf')
    ok(fns['lib.mts:mk'] and fns['c.cts:Cj'], 'an .mts / .cts file is extracted: ' .. vim.inspect(fns))
    eq('exact:lib.mts::go@0', by['use.mts:1:go'], 'an ./x.mjs import reaches x.mts: ' .. vim.inspect(by))
    eq('exact:c.cts::cj@0', by['c.cts:1:cj'], vim.inspect(by))
    ok(not (by['s.ts:0:own'] or ''):find('exact', 1, true), 'an .mts top level is not global: ' .. vim.inspect(by))
    ok(not (by['s.ts:1:cj'] or ''):find('exact', 1, true), 'a .cts top level is not global: ' .. vim.inspect(by))
end)

-- (CART-1900, flowpath FLOW-0126: a partial answer said only THAT it rested on an escaped object, and nearly every
-- reached object escapes on a large tree. In the ANSWERING solve — no explain, no dump — each escaped object keeps one
-- ORIGIN, and a partial verdict carries `reason = { class, origin, at, object }`: the class says which remedy, the origin
-- where one fix clears every answer behind it)
test('flowtype: a partial verdict names its escaped object\'s class and ORIGIN, in the plain solve (CART-1900)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local function verdict(lines, opts)
        local root = tree({ ['m.lua'] = table.concat(lines, '\n') .. '\n' })
        store.ingest(ts.extract(root))
        local R = flowtype.solve(store, vim.tbl_extend('force', { open = false }, opts or {}))
        vim.fn.delete(root, 'rf')
        local callrec = require 'cartograph.callrec'
        for _, c in ipairs(store.data.calls) do if callrec.full(c) == 'p:m' then return R.verdict(c) end end
    end
    local HEAD = { 'local A, B = {}, {}', 'function A.m(self) return 1 end', 'function B.m(self) return 2 end' }
    -- (a hub parameter past CAP: `a` escapes AT put's parameter)
    local hub = vim.list_extend(vim.deepcopy(HEAD), { 'local hub = {}', 'local function put(x) hub[#hub + 1] = x end' })
    for i = 1, 80 do hub[#hub + 1] = ('put({ k%d = %d })'):format(i, i) end
    vim.list_extend(hub, { 'local a = setmetatable({}, { __index = A })', 'put(a)',
        'local function use(p) return p:m() end', 'use(a); use(setmetatable({}, { __index = B }))' })
    local v = verdict(hub)
    ok(v and v.partial and v.reason, 'a partial verdict with a reason: ' .. vim.inspect(v))
    eq('saturated', v.reason.class)
    eq('a:m.lua::put@4:1', v.reason.at, 'its origin: put\'s parameter, which saturated')
    eq('tbl:m.lua:85:23', v.reason.object, 'the escaped object: a')
    eq(nil, v.reason.loc, 'no port locations in the answering solve')
    -- (a already IN the port when it saturates: the same origin, recorded at the saturation)
    local early = vim.list_extend(vim.deepcopy(HEAD), { 'local hub = {}', 'local function put(x) hub[#hub + 1] = x end',
        'local a = setmetatable({}, { __index = A })', 'put(a)' })
    for i = 1, 80 do early[#early + 1] = ('put({ k%d = %d })'):format(i, i) end
    vim.list_extend(early, { 'local function use(p) return p:m() end', 'use(a)' })
    -- (recorded at the saturation itself; the answering solve's — a dump's solve merges no ⊤ port, and its escapes differ)
    local e = verdict(early)
    eq({ 'saturated', 'a:m.lua::put@4:1', 'tbl:m.lua:5:23' },
        { e and e.reason and e.reason.class, e and e.reason and e.reason.at, e and e.reason and e.reason.object },
        'already held when it saturated: ' .. vim.inspect(e))
    -- (a escaping WITH a carrier — a field of an escaped table — takes the carrier's origin)
    local carried = vim.list_extend(vim.deepcopy(HEAD), { 'local hub = {}', 'local function put(x) hub[#hub + 1] = x end' })
    for i = 1, 80 do carried[#carried + 1] = ('put({ k%d = %d })'):format(i, i) end
    vim.list_extend(carried, { 'local a = setmetatable({}, { __index = A })', 'put({ inner = a })',
        'local function use(p) return p:m() end', 'use(a); use(setmetatable({}, { __index = B }))' })
    local cv = verdict(carried)
    eq({ 'saturated', 'a:m.lua::put@4:1' }, { cv and cv.reason and cv.reason.class, cv and cv.reason and cv.reason.at },
        'a field of the escaped table: its origin: ' .. vim.inspect(cv))
    -- (a lost call releases its argument: the escmore rule's class, and its tainted port — located when the dump keeps
    -- port locations)
    local lost = vim.list_extend(vim.deepcopy(HEAD), { 'local a = setmetatable({}, { __index = A })', 'local src = ...',
        'local f = loadstring(src)', 'f(a)', 'local function use(p) return p:m() end',
        'use(a); use(setmetatable({}, { __index = B }))' })
    local w = verdict(lost, { dump = true })
    ok(w and w.partial and w.reason and tostring(w.reason.class):match('^escmore:'), vim.inspect(w))
    ok(type(w.reason.origin) == 'number' and w.reason.loc == 'm.lua:8', 'the tainted port, at the lost call p:m(): ' .. vim.inspect(w.reason))
    -- (handed to UNKNOWN CODE itself: that class, and unknown code as the origin)
    local handed = vim.list_extend(vim.deepcopy(HEAD), { 'local a = setmetatable({}, { __index = A })', 'local src = ...',
        'local f = loadstring(src)', 'f(a)', 'local function use(p) return p:m() end', 'use(a)' })
    local u = verdict(handed)
    eq({ 'unknown-code', 'unknown code (what the tree hands to code outside it)' },
        { u and u.reason and u.reason.class, u and u.reason and u.reason.at }, vim.inspect(u))
    -- (stopped by FUEL: the queued port fuel left it in; and the GN contract: a named _G read a computed key may write)
    local fueled = vim.list_extend(vim.deepcopy(HEAD), { 'local a = setmetatable({}, { __index = A })', 'local t = { a }',
        'local u = t[1]', 'local function use(p) return p:m() end', 'use(u)' })
    local fv = verdict(fueled, { fuel = 20 })
    eq({ 'fuel', 'a:m.lua::A.m@1:1' }, { fv and fv.reason and fv.reason.class, fv and fv.reason and fv.reason.at }, vim.inspect(fv))
    local gn = vim.list_extend(vim.deepcopy(HEAD), { 'local k = "Foo"', '_G[k] = setmetatable({}, { __index = A })',
        'Foo = setmetatable({}, { __index = B })', 'local function use(p) return p:m() end', 'use(Foo)' })
    local gv = verdict(gn)
    ok(gv and gv.reason and gv.reason.class == 'contract-gn' and type(gv.reason.origin) == 'number', vim.inspect(gv))
    -- (a WHOLE answer rests on nothing that escaped: no reason)
    local whole = vim.list_extend(vim.deepcopy(HEAD), { 'local function use(p) return p:m() end',
        'use(setmetatable({}, { __index = A })); use(setmetatable({}, { __index = B }))' })
    local x = verdict(whole)
    ok(x and not x.partial and x.reason == nil, vim.inspect(x))
end)

-- (CART-1880: A PROTOTYPE THAT IS UNKNOWN CODE. `setmetatable({}, { __index = ext })` — px:m is whatever ext.m is: no
-- verdict (CART-2171 made it unknown, not none), and now a cause: unknown code's arrival at the __index port, back to
-- the require. A prototype SET holding a tree table with m and unknown code (a branch set __index to ext) is no exact
-- answer either; a tree prototype alone still is)
test('flowtype: a method call through a prototype that is unknown code is unknown, with a cause (CART-1880)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = tree({ ['m.lua'] = table.concat({
        'local ext = require("notintree")',
        'local A = {}',
        'function A.m(self) return 1 end',
        'local B = {}',
        'function B.m(self) return 2 end',
        'local px = setmetatable({}, { __index = ext })',
        'local function u5() return px:m() end',
        'local mt = { __index = A }',
        'local function swap() mt.__index = ext end',
        'local py = setmetatable({}, mt)',
        'local function u6() return py:m() end',
        'local pz = setmetatable({}, { __index = A })',
        'local function u7() return pz:m() end',
        -- (a module CONTRACT's object as the prototype: unknown code too)
        'local lp = require("lpeg")',
        'local pl = setmetatable({}, { __index = lp })',
        'local function u8() return pl:m() end',
        -- (the target table arrives through a parameter: the link is made from the other side)
        'local MT = { __index = ext }',
        'local function h1(o) return o end',
        'local function h2(o) return h1(o) end',
        'local function h3(o) return h2(o) end',
        'local function mk(o) return setmetatable(h3(o), MT) end',
        'local pw = mk({})',
        'local function u9() return pw:m() end',
        -- (a later probe's own cause is not the proto of an earlier one)
        'local t3 = setmetatable({}, { __index = A })',
        'local function put(k) t3[k] = function () return 4 end end',
        'local function u10() return t3:m() end' }, '\n') .. '\n' })
    store.ingest(ts.extract(root))
    local callrec = require 'cartograph.callrec'
    local function call(full) for _, c in ipairs(store.data.calls) do if callrec.full(c) == full then return c end end end
    local okk, err = pcall(function ()
        local R = flowtype.solve(store, { open = false, ctx = false, explain = true })
        eq(nil, R.verdict(call('px:m')), 'px:m: no verdict')
        eq(nil, R.verdict(call('py:m')), 'py:m: no exact answer beside unknown code')
        eq({ 'm.lua::A.m@2' }, (R.verdict(call('pz:m')) or {}).targets, 'a tree prototype alone answers')
        for _, m in ipairs({ 'px:m', 'py:m', 'pw:m' }) do
            local u = R.unknown_of(call(m))
            ok(u and u.cause == 'unknown-code' and u.lookup == 'proto' and u.root == 'require'
                and u.sites and u.sites[1] == 'require m.lua:0:12', m .. ': back to the require ' .. vim.inspect(u))
        end
        -- (under lpeg's MODULE contract its require is a contract's object, G7.XC — unknown code all the same)
        local RC = flowtype.solve(store, { open = false, ctx = false, explain = true,
            contracts = { { id = 'lpeg-reads', module = 'lpeg', clauses = { 'no-write', 'no-callback' }, src = 'a test' } } })
        eq(nil, RC.verdict(call('pl:m')), 'pl:m: a contract\'s object as the prototype gives no verdict')
        local u = RC.unknown_of(call('pl:m'))
        ok(u and u.lookup == 'proto' and u.root == 'require' and u.sites and u.sites[1] == 'require m.lua:13:11',
            'pl:m: back to the contract\'s require ' .. vim.inspect(u))
        u = R.unknown_of(call('t3:m'))
        ok(u and u.cause == 'lookup' and u.lookup == 'computed-key', 't3:m keeps its own cause ' .. vim.inspect(u))
        eq(0, R.stats.none, 'nothing read none')
    end)
    vim.fn.delete(root, 'rf')
    assert(okk, err)
end)

-- (CART-2036: a HIDDEN field is no key. getmetatable(H), and every metamethod lookup (`#H`, `H + 1`, tostring(H)), read
-- H's metatable slot `\1mt` — Lua reads it raw, it never calls __index. A load of `\1mt` on a table whose __index is a
-- FUNCTION called that handler with the hidden key, and its result (X) joined the metatable: `getmetatable(H):go()`
-- answered X.go, where Lua's metatable has no `go`)
test('flowtype: the metatable slot is read raw — an __index FUNCTION is not called for it (CART-2036)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = tree({ ['m.lua'] = table.concat({
        'local X = {}',
        'function X.go(self) return 1 end',
        'local Y = {}',
        'function Y.go(self) return 2 end',
        'local H = setmetatable({}, { __index = function (t, k) return X end })',
        'local function u1() return getmetatable(H):go() end',
        'local function u2() return H:go() end', -- (a NAMED load does run the handler: X.go)
        'return u1, u2' }, '\n') .. '\n' })
    store.ingest(ts.extract(root))
    local callrec = require 'cartograph.callrec'
    local function call(full) for _, c in ipairs(store.data.calls) do if callrec.full(c) == full then return c end end end
    local R = flowtype.solve(store, { open = false, ctx = false })
    vim.fn.delete(root, 'rf')
    local v1 = R.verdict(call('getmetatable(H):go'))
    ok(not (v1 and v1.kind == 'exact'), 'getmetatable(H) is the metatable, which has no go — no exact X.go: ' .. vim.inspect(v1))
end)

-- (CART-2356: one solve walks lua and javascript, and unknown code's value EXT is ONE object for both. JS's
-- setPrototypeOf / Object.assign with EXT as the target gave EXT JS prototypes; a Lua `setmetatable(c,
-- getmetatable(v))` with v unknown code read EXT's __index through that chain, and JS functions became the Lua table's
-- __index handlers — a load on c called them. A Lua metatable holds Lua values)
test('flowtype: a JS function never becomes a Lua table\'s __index handler through unknown code (CART-2356)', function ()
    if not parser_available('lua') or not parser_available('javascript') then skip 'no lua / javascript parser' end
    local root = tree({
        ['pack.js'] = table.concat({
            'const ext = require("notintree");',
            'class Box { constructor() {} go() { return 1; } }',
            'Object.setPrototypeOf(ext, [function () { return new Box(); }]);',
        }, '\n') .. '\n',
        ['m.lua'] = table.concat({
            'local A, B = {}, {}',
            'function A.go(self) return 1 end',
            'function B.go(self) return 2 end',
            'local ext = require("alsonotintree")',
            'local c = setmetatable({}, getmetatable(ext))',
            'local function u() return c.k:go() end',
            'return u',
        }, '\n') .. '\n',
    })
    store.ingest(ts.extract(root))
    local callrec = require 'cartograph.callrec'
    local function call(full) for _, c in ipairs(store.data.calls) do if callrec.full(c) == full then return c end end end
    local R = flowtype.solve(store, { open = false, ctx = false, exp = 'expose' })
    vim.fn.delete(root, 'rf')
    local I = R.internals
    -- (c: the Lua table setmetatable gave unknown code's metatable; its prototypes — handlers included — read)
    local c, langs = nil, {}
    for o, lab in pairs(I.obinfo) do if tostring(lab):match('^tbl:m%.lua:4:') then c = o end end
    ok(c, 'the Lua table c')
    for p in pairs(I.protos[c] or {}) do
        local fp = I.fnports[p]
        local lab = tostring((fp and fp.id) or I.obinfo[p])
        langs[#langs + 1] = lab
    end
    for _, lab in ipairs(langs) do ok(not lab:match('pack%.js'), 'no JavaScript object is a prototype of a Lua table: ' .. vim.inspect(langs)) end
    -- (and unknown code itself stays one: a load through c is unknown code's)
    ok(vim.tbl_contains(langs, 'external'), 'unknown code is still c\'s prototype: ' .. vim.inspect(langs))
end)
