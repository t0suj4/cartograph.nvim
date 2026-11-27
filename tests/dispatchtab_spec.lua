-- CART-0470: a dict of callables IS a switch. A dynamic `T[k](...)` whose T BINDS a module-level table literal of
-- functions reaches the table's arms: hedged `ref` edges (`dyn`, `pop.rule = 'dispatch-table'`), closed when nothing
-- else can add an arm, open (a lower bound) when the table is written or handed away. The call itself stays dynamic.

local ts = require 'cartograph.providers.treesitter'
local DT = require 'cartograph.dispatchtab'

local function tree(files)
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    for rel, text in pairs(files) do
        local fd = assert(io.open(root .. '/' .. rel, 'w')); fd:write(text); fd:close()
    end
    local data = ts.extract(root); data.root = root
    return data, root
end
local function edges(data)
    local out = {}
    for _, e in ipairs(data.edges) do
        if e.pop and e.pop.rule == 'dispatch-table' then
            out[#out + 1] = ('%s>%s %s %s'):format(e.from, e.to, e.pop.closed and 'closed' or 'open', table.concat(e.pop.tables, ','))
            eq(true, e.inferred, 'hedged: a population is not a proof of which arm runs')
            eq(true, e.dyn)
            eq('ref', e.kind)
        end
    end
    table.sort(out)
    return out
end
local function rows(s)
    local out = {}
    for _, r in ipairs(s.rows) do
        out[#out + 1] = ('%d %s %s named=%d unnamed=%d %s'):format(r.line, r.call, r.table, r.named, r.unnamed,
            r.complete and 'complete' or r.closed and 'closed' or 'open')
    end
    table.sort(out)
    return out
end

local LUA = table.concat({
    'local M = {}',                                                        -- 0
    'local Lib = {}',                                                      -- 1
    'function Lib:Pack(x) return x end',                                   -- 2
    'local function on_a(x) return x end',                                 -- 3
    'local H = { a = on_a, b = Lib.Pack, c = function (x) return x end }', -- 4  three arms: a ref, a colon method, a literal
    'local ONE = { a = on_a }',                                            -- 5  one callable: a value, not a switch
    'function M.go(k, x) return H[k](x) end',                              -- 6
    'function M.shadow(H, k) return H[k](1) end',                          -- 7  a PARAMETER named H: no join
    'function M.one(k) return ONE[k](1) end',                              -- 8
    'function M.lit(x) return H.a(x) end',                                 -- 9  a member call: resolved as before
    'return M',
}, '\n') .. '\n'

test('dispatchtab: a T[k](...) reaches every arm of the closed table literal T binds; the call stays dynamic (CART-0470)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local data, root = tree({ ['m.lua'] = LUA })
    local s = DT.attach(data)
    eq({ '6 H[k] m.lua::var:H@4 named=3 unnamed=0 complete' }, rows(s), 'the shadowing parameter and the one-arm table join nothing')
    eq({ 'm.lua::M.go@6>m.lua::Lib:Pack@2 closed m.lua::var:H@4', 'm.lua::M.go@6>m.lua::c@4 closed m.lua::var:H@4',
        'm.lua::M.go@6>m.lua::on_a@3 closed m.lua::var:H@4' }, edges(data),
        'a ref arm, a dotted ref to a colon-defined method, a function literal')
    for _, c in ipairs(data.calls) do
        if c.callee == 'H[k]' then eq(true, c.dynamic, 'still dynamic'); eq(nil, c.to) end
    end
    ok(DT.summary(s):find('1 closed, 0 open', 1, true), DT.summary(s))
    vim.fn.delete(root, 'rf')
end)

test('dispatchtab: a table written after its literal, or handed away whole, is OPEN — its arms a lower bound (CART-0470)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local function one(extra)
        local data, root = tree({ ['m.lua'] = table.concat({
            'local M = {}',
            'local function f(x) return x end',
            'local function g(x) return x end',
            'local H = { a = f, b = g }',
            'function M.go(k, x) return H[k](x) end',
            extra,
            'return M' }, '\n') .. '\n' })
        local s = DT.attach(data)
        vim.fn.delete(root, 'rf')
        return s.rows[1] and s.rows[1].closed, edges(data)
    end
    eq(true, (one('function M.read(k) return H[k] end')), 'an indexed READ leaves it closed')
    eq(false, (one('function M.add(f) H.d = f end')), 'a field write')
    eq(false, (one('function M.add(k, f) H[k] = f end')), 'a keyed write')
    eq(false, (one('function M.give() return register(H) end')), 'the whole value handed away')
    local _, e = one('function M.give() return H end')
    eq({ 'm.lua::M.go@4>m.lua::f@1 open m.lua::var:H@3', 'm.lua::M.go@4>m.lua::g@2 open m.lua::var:H@3' }, e)
end)

test('dispatchtab: one edge per caller and arm — an arm two tables share names both, closed only if both are (CART-0470)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local data, root = tree({ ['m.lua'] = table.concat({
        'local function f(x) return x end',
        'local function g(x) return x end',
        'local A = { a = f, b = g }',
        'local B = { a = f, b = g }',
        'function B_open(h) B.z = h end',
        'local function go(k) return B[k](2), A[k](1) end',
        'return go' }, '\n') .. '\n' })
    DT.attach(data)
    -- (the OPEN table is reached first: a closed one met second must not make the shared edge closed)
    eq({ 'm.lua::go@5>m.lua::f@0 open m.lua::var:B@3,m.lua::var:A@2', 'm.lua::go@5>m.lua::g@1 open m.lua::var:B@3,m.lua::var:A@2' },
        edges(data))
    vim.fn.delete(root, 'rf')
end)

test('dispatchtab: python — a lambda arm has no node, so it is COUNTED and the set is not complete; a param named like the dict joins nothing (CART-0470)', function ()
    if not parser_available('python') then skip 'no python parser' end
    local data, root = tree({ ['a.py'] = table.concat({
        'def add(x):',
        '    return x + 1',
        'def sub(x):',
        '    return x - 1',
        "OPS = {'add': add, 'sub': sub, 'neg': lambda x: -x}",
        'def run(op, x):',
        '    return OPS[op](x)',
        'def shadow(OPS, op):',
        '    return OPS[op](1)' }, '\n') .. '\n' })
    local s = DT.attach(data)
    eq({ '6 OPS[op] a.py::var:OPS@4 named=2 unnamed=1 closed' }, rows(s))
    eq({ 'a.py::run@5>a.py::add@0 closed a.py::var:OPS@4', 'a.py::run@5>a.py::sub@2 closed a.py::var:OPS@4' }, edges(data))
    eq(1, s.unnamed)
    vim.fn.delete(root, 'rf')
end)

test('dispatchtab: the agent labels the arms population:dispatch-table, not a mention (CART-0470)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local store = require 'cartograph.store'
    local data, root = tree({ ['m.lua'] = LUA })
    require('cartograph.postpass').run(data, { say = function () end })
    store.ingest(data)
    local a = require('cartograph.agent').answer(store, 'edges_callees', { node = 'm.lua::M.go@6' })
    local by = {}
    for _, r in ipairs(a.result or {}) do by[r.name] = r end
    ok(by.on_a, vim.inspect(a.result))
    eq({ 'population:dispatch-table' }, by.on_a.prov)
    eq({ 'population:dispatch-table' }, by.c.prov)
    eq('inferred', by.on_a.tier, 'hedged')
    vim.fn.delete(root, 'rf')
    -- an OPEN table's arms say so
    local d2, r2 = tree({ ['m.lua'] = 'local M = {}\nlocal function f(x) return x end\nlocal function g(x) return x end\n'
        .. 'local H = { a = f, b = g }\nfunction M.add(z) H.z = z end\nfunction M.go(k) return H[k](1) end\nreturn M\n' })
    require('cartograph.postpass').run(d2, { say = function () end })
    store.ingest(d2)
    local b = require('cartograph.agent').answer(store, 'edges_callees', { node = 'm.lua::M.go@5' })
    eq({ 'population:dispatch-table:open' }, b.result[1].prov, vim.inspect(b.result))
    vim.fn.delete(r2, 'rf')
end)

test('dispatchtab: an arm is named only when exactly one function answers — two same-named, it is counted unnamed; the caller itself stays an arm (CART-0470)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local data, root = tree({ ['m.lua'] = table.concat({
        'local function f(x) return x end',                                              -- 0
        'local function outer() local function f() return 0 end return f end',           -- 1  a second f
        'local function g(x) return x end',                                              -- 2
        'local H = { a = f, b = g, c = function () end, sub = { c = function () end } }', -- 3  f: two; c: two literals named c
        'local function eval(k) return H[k](k) end',                                     -- 4
        'local E = { eval = eval, g = g }',                                              -- 5
        'local function run(k) return E[k](k) end',                                      -- 6
        'return outer, run' }, '\n') .. '\n' })
    local s = DT.attach(data)
    eq({ '4 H[k] m.lua::var:H@3 named=1 unnamed=2 closed', '6 E[k] m.lua::var:E@5 named=2 unnamed=0 complete' }, rows(s))
    local e = edges(data)
    ok(vim.tbl_contains(e, 'm.lua::eval@4>m.lua::g@2 closed m.lua::var:H@3'), vim.inspect(e))
    ok(vim.tbl_contains(e, 'm.lua::run@6>m.lua::eval@4 closed m.lua::var:E@5'), vim.inspect(e))
    vim.fn.delete(root, 'rf')
end)

test('dispatchtab: an arm that is the caller is kept — recursion through the table (CART-0470)', function ()
    if not parser_available('python') then skip 'no python parser' end
    local data, root = tree({ ['a.py'] = table.concat({
        'def ev(op, x):',
        '    return OPS[op](op, x)',
        'def lit(op, x):',
        '    return x',
        "OPS = {'ev': ev, 'lit': lit}" }, '\n') .. '\n' })
    DT.attach(data)
    eq({ 'a.py::ev@0>a.py::ev@0 closed a.py::var:OPS@4', 'a.py::ev@0>a.py::lit@2 closed a.py::var:OPS@4' }, edges(data))
    vim.fn.delete(root, 'rf')
end)

test('lua: a literal identifier key IS the member — H[\'b\'](x) keys H.b, a def M0[\'f\'] = function is named M0.f; python keeps d[\'k\'] apart (CART-0470)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local data, root = tree({ ['m.lua'] = table.concat({
        'local M = {}',                                       -- 0
        'local function on_b(x) return x end',                -- 1
        'local H = { b = on_b }',                             -- 2
        "M['f'] = function (x) return x end",                 -- 3  a def spelled with a literal key
        "function M.go(x) return H['b'](x), M.f(x), M[\"f\"](x), H[1](x), T[1]['b'](x) end", -- 4
        'return M' }, '\n') .. '\n' })
    local by = {}
    for _, c in ipairs(data.calls) do by[c.callee] = c end
    eq('H.b', by.b.full)
    eq('m.lua::on_b@1', by.b.to, 'the literal key resolves where H.b does')
    local f = 0
    for _, c in ipairs(data.calls) do
        if c.callee == 'f' then f = f + 1; eq('M.f', c.full); eq('m.lua::M.f@3', c.to, 'either spelling meets the def') end
    end
    eq(2, f)
    ok(by['H[1]'], 'a NUMBER key is no member name: kept as written')
    for _, c in ipairs(data.calls) do eq(nil, (c.full or ''):find('T[1].b', 1, true), 'an object with a bracket of its own is kept as written') end
    for _, n in ipairs(data.nodes) do ok(not n.name:find("['", 1, true), n.name) end
    vim.fn.delete(root, 'rf')
    if not parser_available('python') then return end
    local pd, proot = tree({ ['a.py'] = "def add(x):\n    return x\nOPS = {'add': add}\ndef run(x):\n    return OPS['add'](x)\n" })
    for _, c in ipairs(pd.calls) do
        if c.fn == 'a.py::run@3' then eq(nil, c.full and c.full:find('OPS.add', 1, true), 'python: d[\'k\'] is no attribute') end
    end
    vim.fn.delete(proot, 'rf')
end)

test('dispatchtab: a ref naming only a function NESTED in another is no arm — the module-level name is something else (CART-0470)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local data, root = tree({ ['m.lua'] = table.concat({
        "local f = require('x').f",                                           -- 0  the module-level f: no function node
        'local function outer() local function f() return 0 end return f end', -- 1  the only function NAMED f, nested
        'local function g(x) return x end',                                   -- 2
        'local H = { a = f, b = g }',                                         -- 3
        'local function go(k) return H[k](1) end',                            -- 4
        'return go, outer' }, '\n') .. '\n' })
    local s = DT.attach(data)
    eq({ '4 H[k] m.lua::var:H@3 named=1 unnamed=1 closed' }, rows(s))
    eq({ 'm.lua::go@4>m.lua::g@2 closed m.lua::var:H@3' }, edges(data), 'never go -> outer\'s nested f')
    vim.fn.delete(root, 'rf')
end)

test('dispatchtab: a write from ANOTHER file opens the table — a python import, a lua global (CART-0470)', function ()
    if not parser_available('lua') or not parser_available('python') then skip 'no lua / python parser' end
    local data, root = tree({
        ['a.py'] = 'def add(x):\n    return x\ndef sub(x):\n    return x\nOPS = {\'add\': add, \'sub\': sub}\ndef run(op, x):\n    return OPS[op](x)\n',
        ['b.py'] = 'import a\ndef plug(f):\n    a.OPS[\'y\'] = f\n',
        ['h.lua'] = 'local function f(x) return x end\nlocal function g(x) return x end\nH = { a = f, b = g }\nfunction go(k) return H[k](1) end\n',
        ['w.lua'] = 'function plug(z) H.z = z end\n',
    })
    local s = DT.attach(data)
    eq({ '3 H[k] h.lua::var:H@2 named=2 unnamed=0 open', '6 OPS[op] a.py::var:OPS@4 named=2 unnamed=0 open' }, rows(s))
    vim.fn.delete(root, 'rf')
end)

test('dispatchtab: attach twice changes nothing; a pair already called directly gets no hedged copy (CART-0470)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local data, root = tree({ ['m.lua'] = table.concat({
        'local function f(x) return x end',
        'local function g(x) return x end',
        'local H = { a = f, b = g }',
        'local function go(k) return H[k](1), f(2) end',
        'return go' }, '\n') .. '\n' })
    DT.attach(data)
    local once, n = edges(data), #data.edges
    DT.attach(data)
    eq(once, edges(data))
    eq(n, #data.edges)
    eq({ 'm.lua::go@3>m.lua::g@1 closed m.lua::var:H@2' }, once, 'go -> f is a call edge already')
    local base = 0
    for _, e in ipairs(data.edges) do if e.kind == 'ref' and e.from == 'm.lua::go@3' and e.to == 'm.lua::f@0' then base = base + 1 end end
    eq(1, base)
    vim.fn.delete(root, 'rf')
end)

test('lua literal key: parallel extraction names and keys it the same — the bracket-named def, the call (CART-0470)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    local files = {
        ['a.lua'] = "local M = {}\nM['f'] = function (x) return x end\nlocal function on_b(x) return x end\nlocal H = { b = on_b, c = on_b }\nfunction M.go(x) return H['b'](x), M.f(x), M['f'](x) end\nreturn M\n",
        ['b.lua'] = "local A = require('a')\nreturn function (x) return A['go'](x), A.f(x) end\n",
    }
    for rel, text in pairs(files) do local fd = assert(io.open(root .. '/' .. rel, 'w')); fd:write(text); fd:close() end
    local function sig(d)
        local t = {}
        for _, c in ipairs(d.calls) do t[#t + 1] = ('%s:%d %s %s %s'):format(c.file, c.line, c.callee, tostring(c.full), tostring(c.to)) end
        for _, n in ipairs(d.nodes) do if n.kind == 'function' then t[#t + 1] = 'node ' .. n.id end end
        table.sort(t)
        return t
    end
    local inline = sig(ts.extract(root))
    local done
    require('cartograph.parallel').extract(root, { workers = 2, batch = 1, on_done = function (d) done = d end })
    vim.wait(120000, function () return done ~= nil end, 50)

    ok(done and done._ipc_bytes ~= nil, 'parallel ran WORKERS, not the inline fallback (CART-2175)')
    ok(done, 'parallel finished')
    eq(inline, sig(done))
    ok(vim.tbl_contains(inline, 'node a.lua::M.f@1'), vim.inspect(inline))
    vim.fn.delete(root, 'rf')
end)

test('dispatchtab: a LITERAL key selects its one arm — python OPS[\'add\'](x) resolves, a lambda arm or a missing key is a frontier, not external (CART-2139)', function ()
    if not parser_available('python') then skip 'no python parser' end
    local data, root = tree({ ['a.py'] = table.concat({
        'def add(x):',
        '    return x + 1',
        "OPS = {'add': add, 'neg': lambda x: -x}",
        'def run(x):',
        "    return OPS['add'](x), OPS['neg'](x), OPS['mul'](x)",
        'def shadow(OPS, x):',
        "    return OPS['add'](x)" }, '\n') .. '\n' })
    local function by(d)
        local t = {}
        for _, c in ipairs(d.calls) do
            t[#t + 1] = ('%d %s %s %s %s %s'):format(c.line, c.callee, tostring(c.to), tostring(c.prov), tostring(c.inferred),
                c.ext and (c.ext.disp .. '/' .. c.ext.why) or '-')
        end
        table.sort(t)
        return t
    end
    DT.attach(data)
    local once = by(data)
    eq({ "4 OPS['add'] a.py::add@0 dispatch-key nil -", "4 OPS['mul'] nil nil nil frontier/no-arm",
        "4 OPS['neg'] nil nil nil frontier/unnamed-arm", "6 OPS['add'] nil nil nil external/no-def" }, once,
        'closed: a confirmed resolution; the PARAMETER named OPS joins nothing and keeps what extraction said')
    local n = #data.edges
    DT.attach(data)
    eq(once, by(data), 'attach twice changes nothing')
    eq(n, #data.edges)
    local dk = 0
    for _, e in ipairs(data.edges) do if e.dkey then dk = dk + 1; eq('a.py::run@3', e.from); eq('a.py::add@0', e.to); eq(nil, e.inferred) end end
    eq(1, dk)
    vim.fn.delete(root, 'rf')
end)

test('dispatchtab: a literal key into an OPEN dict resolves hedged (CART-2139)', function ()
    if not parser_available('python') then skip 'no python parser' end
    local data, root = tree({ ['a.py'] = table.concat({
        'def add(x):',
        '    return x + 1',
        "OPS = {'add': add}",
        'def plug(f):',
        "    OPS['z'] = f",
        'def run(x):',
        "    return OPS['add'](x)" }, '\n') .. '\n' })
    DT.attach(data)
    local hit
    for _, c in ipairs(data.calls) do if c.callee == "OPS['add']" then hit = c end end
    eq('a.py::add@0', hit.to)
    eq(true, hit.inferred, 'the dict is written elsewhere: hedged')
    -- the data changes under a second attach: the arm is gone, so is its edge, and the call says why
    for _, n in ipairs(data.nodes) do if n.id == 'a.py::var:OPS@2' then n.data.add = nil; n.data.sub = { ref = 'nope' } end end
    DT.attach(data)
    for _, e in ipairs(data.edges) do ok(not e.dkey, 'a stale literal-key edge survived') end
    eq(nil, hit.to)
    eq('frontier/no-arm', hit.ext.disp .. '/' .. hit.ext.why)
    -- a call something ELSE resolved is never taken over
    hit.to, hit.prov, hit.ext = 'elsewhere::f@1', 'base', nil
    DT.attach(data)
    eq('elsewhere::f@1', hit.to)
    eq('base', hit.prov)
    vim.fn.delete(root, 'rf')
end)

-- (a FORWARD-DECLARED table, `local H` … `H = { … }`: the bare declaration binds the name and reads nothing — it had been
-- recorded as a whole-value READ on the use axis, so such a table read open, CART-2136)
test('dispatchtab: a forward-declared table literal is closed; the bare declaration is no read of it (CART-2136)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local data, root = tree({ ['m.lua'] = table.concat({
        'local M = {}',
        'local function f(x) return x end',
        'local function g(x) return x end',
        'local H',
        'H = { a = f, b = g }',
        'function M.go(k, x) return H[k](x) end',
        'local p, q',
        'p = 1',
        'function M.pq() return p, q end',
        'return M' }, '\n') .. '\n' })
    local s = DT.attach(data)
    eq(true, s.rows[1] and s.rows[1].closed, 'closed')
    for _, e in ipairs(data.edges) do
        if e.kind == 'use' and e.to:match('var:H') then
            eq('m.lua::M.go@5', e.from, 'the one use of H is the indexed read in go')
            eq(nil, e.flds and e.flds[''], 'no whole-value read')
        end
    end
    -- (a multi-name declaration likewise; the later reads still are reads)
    local reads = {}
    for _, e in ipairs(data.edges) do if e.kind == 'use' and e.to:match('var:p@') then reads[#reads + 1] = e.from end end
    eq({ 'm.lua::M.pq@8' }, reads, 'only M.pq reads p')
    vim.fn.delete(root, 'rf')
end)

-- (a table constructor's KEY is a string, no read of a local of that spelling: `{ a = f }` had joined `local a` as a
-- whole-value read — lua's nonread_fields kept it out of df, the mention walk did not, CART-2164)
test('use axis: a table literal\'s key is no read of a same-named local, sequential and parallel (CART-2164)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local files = { ['m.lua'] = table.concat({
        'local M = {}',
        'local a = 1',
        'local function f(x) return x end',
        'local H = { a = f, b = f }',
        'function M.ab() return a end',
        'return M' }, '\n') .. '\n',
        ['z.lua'] = 'return {}\n' } -- (a second file: one file is one worker, and one worker extracts inline, CART-2175)
    local function uses(data)
        local out = {}
        for _, e in ipairs(data.edges) do
            if e.kind == 'use' and e.to:match('var:a@') then
                for _, at in ipairs(e.at) do out[#out + 1] = e.from .. '@' .. (at.start and at.start.line or require('cartograph.at').sl(at)) end
            end
        end
        table.sort(out)
        return out
    end
    local data, root = tree(files)
    eq({ 'm.lua::M.ab@4@4' }, uses(data), 'only M.ab reads a')
    local got
    require('cartograph.parallel').extract(root, { workers = 2, batch = 1, on_done = function (d) got = d end })
    vim.wait(120000, function () return got ~= nil end, 50)

    ok(got and got._ipc_bytes ~= nil, 'parallel ran WORKERS, not the inline fallback (CART-2175)')
    eq(uses(data), uses(got), 'parallel agrees')
    vim.fn.delete(root, 'rf')
end)

-- (CART-2339: F1-F3 — the same population through pcall's first argument, a depth-2 field, field-defined arms, and a
-- single-assignment local; a reassigned local is refused and counted)
local FORMS = table.concat({
    'local M = {}',                                                                          -- 0
    'local OPS = { add = function (a, b) return a + b end, sub = function (a, b) return a - b end }', -- 1
    'function M.run1(k, a, b) return pcall(OPS[k], a, b) end',                               -- 2  F1
    'local function v_one(x) return x end',                                                  -- 3
    'local function v_two(x) return x end',                                                  -- 4
    "local VERBS = { one = { run = v_one, doc = 'x' }, two = { run = v_two } }",             -- 5
    'function M.run2(k, x) return VERBS[k].run(x) end',                                      -- 6  F2 depth 2
    'function M.run3(k, x) local v = VERBS[k]; return pcall(v.run, x) end',                  -- 7  F3 + F1
    'function M.run4(k, x) local f = OPS[k]; return f(x, x) end',                            -- 8  F3 depth 1
    'M.FAMILIES = {}',                                                                       -- 9
    'function M.FAMILIES.tonumber(r) return r end',                                          -- 10
    'function M.FAMILIES.tostring(r) return r end',                                          -- 11
    'function M.run5(k, r) local fam = M.FAMILIES[k]; return fam(r) end',                    -- 12 a PATH table: open
    'function M.run6(k, x) local v = VERBS[k]; v = VERBS.one; return v.run(x) end',          -- 13 reassigned: refused
    'local T = {}',                                                                          -- 14
    'function T.a(x) return x end',                                                          -- 15
    'function T.b(x) return x end',                                                          -- 16
    'function M.run7(k) return T[k](1) end',                                                 -- 17 F0 over field-defined arms
    'local P = { F = {} }',                                                                  -- 18 P itself closed
    'function P.F.a(x) return x end',                                                        -- 19
    'function P.F.b(x) return x end',                                                        -- 20
    'function M.run8(k) return pcall(P.F[k]) end',                                           -- 21 a PATH table: still open
    'return M',
}, '\n') .. '\n'

test('dispatchtab: pcall(T[k]), T[k].run, field-defined arms and a one-assignment local reach the arms (CART-2339)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local data = tree({ ['m.lua'] = FORMS })
    local s = DT.attach(data)
    local got = {}
    for _, e in ipairs(data.edges) do
        if e.pop and e.pop.rule == 'dispatch-table' then
            got[#got + 1] = ('%s>%s %s %s'):format(e.from:match('::(.-)@'), e.to:match('::(.-)@'), e.pop.closed and 'closed' or 'open', tostring(e.pop.via))
        end
    end
    table.sort(got)
    eq({ 'M.run1>add closed pcall', 'M.run1>sub closed pcall',
        'M.run2>v_one closed depth2', 'M.run2>v_two closed depth2',
        'M.run3>v_one closed pcall+alias', 'M.run3>v_two closed pcall+alias',
        'M.run4>add closed alias', 'M.run4>sub closed alias',
        'M.run5>M.FAMILIES.tonumber open alias', 'M.run5>M.FAMILIES.tostring open alias',
        'M.run7>T.a closed nil', 'M.run7>T.b closed nil',
        'M.run8>P.F.a open pcall', 'M.run8>P.F.b open pcall' }, got,
        'every form reaches its arms; the PATH table is open; run6 (a reassigned local) reaches nothing')
    eq(6, s.forms, 'six call sites in the new forms')
    eq(1, s.alias_refused, 'the reassigned local is counted, not followed')
end)

test('dispatchtab: a literal cut at LIT_ITEMS is open; depth-2 function-literal arms are the population (CART-2339)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local big = {}
    for i = 1, 70 do big[#big + 1] = ('k%d = function () return %d end'):format(i, i) end
    local data = tree({ ['m.lua'] = table.concat({
        'local M = {}',
        'local BIG = { ' .. table.concat(big, ', ') .. ' }',
        'local D = { one = { run = function () return 1 end }, two = { run = function () return 2 end } }',
        'function M.big(k) return pcall(BIG[k]) end',
        'function M.deep(k) return D[k].run() end',
        'return M' }, '\n') .. '\n' })
    local var
    for _, n in ipairs(data.nodes) do if n.name == 'BIG' and n.kind == 'var' then var = n end end
    eq(true, var.dtrunc, 'the 70-entry literal is marked cut')
    DT.attach(data)
    local closed, deep = {}, 0
    for _, e in ipairs(data.edges) do
        if e.pop and e.pop.rule == 'dispatch-table' then
            closed[e.from:match('::(.-)@')] = e.pop.closed
            if e.from:match('M%.deep') then deep = deep + 1 end
        end
    end
    eq(false, closed['M.big'], 'a truncated roster is a lower bound: open')
    eq(true, closed['M.deep'], 'the depth-2 literal is closed')
    eq(2, deep, 'both `run` function literals')
end)

test('dispatchtab: a literal assigned to a module FIELD (`M.VERBS = { … }`) is the roster of `M.VERBS[k]` (CART-2339)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    -- (agent.lua's verb table: no var node holds the literal; the arms are read off its one top-level assignment)
    local data = tree({ ['m.lua'] = table.concat({
        'local M = {}',
        'local function v_a(s) return 1 end',
        'local function v_b(s) return 2 end',
        'M.VERBS = {',
        "  a = { run = v_a, doc = 'x' },",
        '  b = { run = v_b },',
        '}',
        'local function answer(verb)',
        '  local v = M.VERBS[verb]',
        '  return pcall(v.run, 1)',
        'end',
        'local function param(f) return f(1) end', -- (a parameter call: no dispatch, not counted as refused)
        'return M, answer, param' }, '\n') .. '\n' })
    local s = DT.attach(data)
    local got = {}
    for _, e in ipairs(data.edges) do
        if e.pop and e.pop.rule == 'dispatch-table' then
            got[#got + 1] = ('%s>%s %s'):format(e.from:match('::(.-)@'), e.to:match('::(.-)@'), e.pop.closed and 'closed' or 'open')
        end
    end
    table.sort(got)
    eq({ 'answer>v_a open', 'answer>v_b open' }, got, 'the verb table\'s `run` arms, open (a module field)')
    eq(0, s.alias_refused, 'a parameter callee is no refused alias')
end)

test('dispatchtab: a roster assigned TWICE at top level, and a local declared twice, reach nothing (CART-2339)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local data = tree({ ['m.lua'] = table.concat({
        'local M = {}',
        'local function v_a(s) return 1 end',
        'local function v_b(s) return 2 end',
        'M.VERBS = { a = { run = v_a }, b = { run = v_b } }',
        'M.VERBS = { a = { run = v_b }, b = { run = v_a } }', -- (which literal holds? not one: no roster)
        'local function answer(verb) local v = M.VERBS[verb]; return v.run(1) end',
        'local OPS = { add = function () return 1 end, sub = function () return 2 end }',
        'local function twice(k, j) local f = OPS[k]; local f = OPS[j]; return f() end', -- (which f? refused)
        'return M, answer, twice' }, '\n') .. '\n' })
    local s = DT.attach(data)
    local got = {}
    for _, e in ipairs(data.edges) do
        if e.pop and e.pop.rule == 'dispatch-table' then got[#got + 1] = e.from:match('::(.-)@') .. '>' .. e.to:match('::(.-)@') end
    end
    eq({}, got, 'no edges from a twice-assigned roster or a twice-declared local')
    eq(1, s.alias_refused, 'the redeclared local is counted')
end)
