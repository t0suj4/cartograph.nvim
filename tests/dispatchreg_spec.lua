-- CART-2342: `M.register(name, def)` writes `M.OPS[name] = def` and `M.OPS[k].run(x)` calls it: the arms of M.OPS are
-- what the registrar's calls hand it. The registrar is derived from its body, a registration is a call the graph
-- resolves to it, and the reader reaches each one: hedged, open, rule `registry`.

local ts    = require 'cartograph.providers.treesitter'
local store = require 'cartograph.store'
local agent = require 'cartograph.agent'
local DT    = require 'cartograph.dispatchtab'

local function open(files, again)
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    for f, t in pairs(files) do
        local fd = assert(io.open(root .. '/' .. f, 'w')); fd:write(table.concat(t, '\n') .. '\n'); fd:close()
    end
    local data = ts.extract(root); data.root = root
    DT.attach(data)
    if again then DT.attach(data) end
    vim.fn.delete(root, 'rf')
    return data
end
-- the registry edges: 'caller>callee-file:line', sorted
local function pops(data)
    local by, out = {}, {}
    for _, n in ipairs(data.nodes) do by[n.id] = n end
    for _, e in ipairs(data.edges) do
        if e.pop and e.pop.rule == 'registry' then
            eq({ true, true, false }, { e.inferred, e.dyn, e.pop.closed }, 'hedged and open')
            out[#out + 1] = ('%s>%s:%d'):format(by[e.from].name, by[e.to].file, by[e.to].range.start.line)
        end
    end
    table.sort(out); return out
end
local REG = {
    'local M = {}',
    'M.OPS = {}',
    'local contributors = {}',
    'M._subs = {}',
    'function M.register(name, def)',
    '    if M.OPS[name] then error(name) end',
    '    M.OPS[name] = def',
    '    return def',
    'end',
    'function M.contribute(name, fn) contributors[name] = fn end',
    'function M.on(key, fn) M._subs[key] = fn end',
    'function M.exec(t) local op = M.OPS[t.k]; return op.go(t) end',
    'function M.state(n) return contributors[n](1) end',
    'function M.guarded(n) return pcall(contributors[n]) end',
    'function M.fire(p) for _, fn in pairs(M._subs) do pcall(fn, p) end end',
    "function M.one(t) return M.OPS['close'].go(t) end",
    'return M',
}

test('dispatchreg: the reader of a table a registrar fills reaches what its calls hand it, across files (CART-2342)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local data = open({ ['reg.lua'] = REG, ['use.lua'] = {
        "local R = require 'reg'",
        'local function named(x) return x end',                                                        -- 1
        "R.register('close', { doc = 'x', go = function (t) return t end })",                        -- 2
        "R.register('open', { go = named, other = print })",
        "R.contribute('c', function (x) return x end)",                                              -- 4
        'local function late(x) return x end',                                                         -- 5
        "local function setup(k) R.on(k, late); R.register(k, { go = late }) end",
        'return setup',
    }, ['noise.lua'] = { 'local N = {}', 'function N.go(x) return x end', 'return N' } }, true)               -- a second `go`: no link by name
    eq({ 'M.exec>use.lua:1', 'M.exec>use.lua:2', 'M.exec>use.lua:5', 'M.fire>use.lua:5', 'M.guarded>use.lua:4',
        'M.one>use.lua:2', 'M.one>use.lua:5', 'M.state>use.lua:4' }, pops(data),
        "the literal key takes its own registration and the one under a computed key; a second attach adds nothing")
    local s = data.dispatchtab.registry
    eq({ 3, 5, 0, 0 }, { s.registrars, s.registrations, s.unread, s.multi })
    store.ingest(data)
    local a = agent.answer(store, 'edges_callers', { ref = { file = 'use.lua', kind = 'function', name = 'named' } })
    eq(1, #a.result); eq({ 'population:registry:open' }, a.result[1].prov); eq('inferred', a.result[1].tier)
end)

test('dispatchreg: what is not a registration makes no edge, and is counted (CART-2342)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local data = open({ ['reg.lua'] = REG, ['use.lua'] = {
        "local R = require 'reg'",
        'local function named(x) return x end',
        'local function wrap(k, fn) R.contribute(k, fn) end',                                         -- a wrapper's parameter
        "wrap('w', named)",
        "local function shadow(named) R.contribute('s', named) end",                                  -- not this file's named
        "R.contribute('lib', R.exec)",                                                                -- another module's function
        'return shadow',
    }, ['other.lua'] = {
        'local O = {}',
        'function O.contribute(name, fn) return name, fn end',                                        -- the same verb, no registry
        'local function mine(x) return x end',
        "O.contribute('m', mine)",
        'return O',
    } })
    eq({}, pops(data))
    local s = data.dispatchtab.registry
    eq({ 1, 0, 3 }, { s.registrars, s.registrations, s.unread }, 'contribute alone is called; its three calls name no function here')
end)

test('dispatchreg: a function is a registrar only where its own body writes one table[p] = q with its parameters (CART-2342)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local data = open({ ['m.lua'] = {
        'local M = {}',
        'local A, B = {}, {}',
        'local C, D, E, F = {}, {}, {}, {}',
        'local function f(x) return x end',
        'function M.two(k, v) A[k] = v; B[k] = v end',                                               -- two tables
        'function M.swap(k, v) v = M.wrap(v); C[k] = v end',                                          -- v is another value by then
        'function M.later(k, v) return function () D[k] = v end end',                                -- written when the closure runs
        'function M.mine(k, v) local E = {}; E[k] = v; return E end',                                -- a local E
        'function M.set(v, k) F[k] = v end',                                                          -- the value comes FIRST
        "M.two('a', f); M.swap('a', f); M.later('a', f); M.mine('a', f)",
        "M.set(f, 'a')",
        'function M.run(k) return A[k](1), B[k](1), C[k](1), D[k](1), E[k](1) end',
        'function M.good(k) return F[k](1) end',
        'return M',
    } })
    eq({ 'M.good>m.lua:3' }, pops(data))
    eq({ 1, 1 }, { data.dispatchtab.registry.registrars, data.dispatchtab.registry.multi })
end)
