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

-- ── lists (CART-2343): `table.insert(X, fn)` / `X[#X + 1] = fn`, run by a loop ─────────────────────────────────────

local LISTS = {
    'local M = {}',
    'M._subs = {}',
    'local hooks = {}',
    'M._cbs = {}',
    'function M.on_focus(fn) table.insert(M._subs, fn) end',
    'function M.hook(fn) hooks[#hooks + 1] = fn end',
    'function M.on_cb(fn)',
    '    M._cbs[#M._cbs + 1] = fn',
    '    return function () for i, f in ipairs(M._cbs) do if f == fn then table.remove(M._cbs, i); return end end end',
    'end',
    'function M.fire(id) for _, fn in ipairs(M._subs) do pcall(fn, id) end end',
    'function M.run(id) for i = 1, #hooks do hooks[i](id) end end',
    'function M.cbs() for _, cb in ipairs(M._cbs) do cb.go() end end',
    'return M',
}

test('dispatchreg: a loop over a list reaches every function a registrar appended to it, across files (CART-2343)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local data = open({ ['ev.lua'] = LISTS, ['use.lua'] = {
        "local E = require 'ev'",
        'local function named(x) return x end',                       -- 1
        'E.on_focus(function (x) return x end)',                      -- 2
        'E.on_focus(named)',
        'E.hook(named)',
        'E.on_cb({ go = function () end })',                          -- 5
    }, ['noise.lua'] = { 'local N = {}', 'function N.go(x) return x end', 'return N' } }, true)
    eq({ 'M.cbs>use.lua:5', 'M.fire>use.lua:1', 'M.fire>use.lua:2', 'M.run>use.lua:1' }, pops(data))
    eq({ 3, 4, 0 }, { data.dispatchtab.registry.registrars, data.dispatchtab.registry.registrations, data.dispatchtab.registry.unread })
    eq({}, data.dispatchtab.gaps, 'every list has a followed read')
end)

test('dispatchreg: an append is `#X + 1` of the table written, or the library table.insert; a string key selects no appended entry (CART-2343)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local data = open({ ['m.lua'] = {
        'local M = {}',
        'local A, B, C, D, E, F = {}, {}, {}, {}, {}, {}',
        'local function f(x) return x end',                                       -- 2
        'local function g(x) return x end',                                       -- 3
        'function M.other(fn) A[#B + 1] = fn; return #A end',                     -- B's length: no append to A
        'function M.mine(fn) local table = M.t; table.insert(B, fn) end',         -- a local `table`
        'function M.at(fn) table.insert(C, 1, fn) end',                           -- at a position
        'function M.both(k, fn) D[#D + 1] = fn; D[k] = fn end',                   -- appended AND by key: any key's
        'function M.htob(k, fn) F[k] = fn; F[#F + 1] = fn end',                   -- in the other order
        'function M.add(fn) E[#E + 1] = fn end',
        'function M.set(k, fn) E[k] = fn end',
        "M.other(f); M.mine(f); M.at(f); M.both('a', f); M.htob('a', f); M.add(f); M.set('k', g)",
        'function M.ra(i) return A[i](1), B[i](1) end',
        'function M.rc(i) return C[i](1) end',
        "function M.rd() return D['z'](1) end",
        "function M.rf() return F['z'](1) end",
        "function M.re() return E['k'](1) end",
        'return M',
    } })
    eq({ 'M.rc>m.lua:2', 'M.rd>m.lua:2', 'M.re>m.lua:3', 'M.rf>m.lua:2' }, pops(data))
end)

test('edges_callers: a function appended to a list whose reader is not followed is a registry-unkeyed note at its registration (CART-2343)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local data = open({ ['ev.lua'] = {
        'local M = {}',
        'M._subs = {}',
        'function M.on(fn) table.insert(M._subs, fn) end',
        'function M.each(run) return run(M._subs) end',               -- the list leaves: whoever runs it is not seen
        'return M',
    }, ['use.lua'] = { "local E = require 'ev'", 'local function named(x) return x end', 'E.on(named)', 'E.on(print)' } })
    eq({}, pops(data))
    store.ingest(data)
    local a = agent.answer(store, 'edges_callers', { ref = { file = 'use.lua', kind = 'function', name = 'named' } })
    local note
    for _, x in ipairs(a.notes) do if x.kind == 'registry-unkeyed' then note = x end end
    assert(note, 'the note is there'); eq('dispatch-gap', note.premise)
    eq(1, note.evidence.n)
    local s = note.evidence.sites[1]
    eq({ 'use.lua', 3, 'E.on', 'M._subs', 1 }, { s.file, s.line, s.call, s.table, s.n_registered })
    eq({ file = 'ev.lua', line = 1 }, s.table_at)
    eq(true, a.absence ~= 'absent', 'never a clean absence')
end)
