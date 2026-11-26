-- ★★ A SUPPLIED FACT MAY ONLY SUBTRACT (CART-1925, CART-0610's rule). A pin (config.pins) names the target of a call the
-- analysis could not resolve: it REMOVES a hedge. A finding whose only premise is that assertion is the fabrication
-- direction — measured by pinning every unresolved call of three corpora, three rules minted findings: call-cycle,
-- access-point, swallowed-type. Each now carries its premise (`supplied = 'config.pins'`, and the message says so); a
-- finding that stands without the pin does not. Not dropped: the pin may be right.

local ts = require 'cartograph.providers.treesitter'
local store = require 'cartograph.store'
local lint = require 'cartograph.lint'
local config = require 'cartograph.config'

-- extract, apply the pins, ingest, lint one rule -> its findings
local function pinned(files, pins, rule)
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    for rel, src in pairs(files) do local fd = assert(io.open(root .. '/' .. rel, 'w')); fd:write(src); fd:close() end
    config.pins = pins
    local data = ts.extract(root)
    local ok_, st = pcall(require('cartograph.xlang').link, data)
    config.pins = nil
    vim.fn.delete(root, 'rf')
    assert(ok_, st)
    local v = require('cartograph.validate').check(data)
    store.ingest(data)
    return lint.run(store, { only = { [rule] = true } }), st, v
end

local CYCLE = 'local M = {}\nfunction M.ping(n)\n  local f = M[n]\n  return f(n)\nend\nfunction M.pong(n)\n  return M.ping(n)\nend\nreturn M\n'

test('pin premise: a call cycle that closes only through a pin says so; the pinned graph validates (CART-1925)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local f, st, v = pinned({ ['a.lua'] = CYCLE }, { { file = 'a.lua', fn = 'M.ping', callee = 'f', to = 'M.pong' } }, 'call-cycle')
    eq(1, st.pinned)
    eq(1, #f, vim.inspect(f))
    eq('config.pins', f[1].supplied)
    ok(f[1].message:find('pinned call', 1, true), f[1].message)
    ok(v.ok, 'a pinned graph validates — `decl` / `declonly` are registered edge fields: ' .. vim.inspect(v.violations))
end)

test('pin premise: a cycle the code already closes is not marked, even with a pin on one of its edges (CART-1925)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    -- (ping calls pong by name too: the pinned dynamic call lands on an edge the code already made — not pin-only)
    local src = CYCLE:gsub('  return f%(n%)', '  M.pong(n)\n  return f(n)')
    local f = pinned({ ['a.lua'] = src }, { { file = 'a.lua', fn = 'M.ping', callee = 'f', to = 'M.pong' } }, 'call-cycle')
    eq(1, #f, vim.inspect(f))
    eq(nil, f[1].supplied, 'a cycle without the pin: ' .. f[1].message)
    -- (and no pin at all: nothing is marked)
    local g = pinned({ ['a.lua'] = src }, nil, 'call-cycle')
    eq(nil, g[1] and g[1].supplied)
end)

-- (an access point: a short function with >= 15 callers. 14 real callers and one pinned make it one only by the pin)
local function access(nreal)
    local t = { 'local M = {}', 'function M.get()', '  return M.x', 'end' }
    for i = 1, nreal do t[#t + 1] = ('function M.c%d()\n  return M.get()\nend'):format(i) end
    t[#t + 1] = 'function M.dyn(k)\n  local f = M[k]\n  return f()\nend'
    t[#t + 1] = 'return M'
    return { ['a.lua'] = table.concat(t, '\n') .. '\n' }
end
test('pin premise: an access point that reaches 15 callers only with a pinned one says so; 15 real ones do not (CART-1925)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local pin = { { file = 'a.lua', fn = 'M.dyn', callee = 'f', to = 'M.get' } }
    local f = pinned(access(14), pin, 'access-point')
    eq(1, #f, vim.inspect(f))
    eq('config.pins', f[1].supplied)
    local g = pinned(access(15), pin, 'access-point')
    eq(1, #g, vim.inspect(g))
    eq(nil, g[1].supplied, '16 callers, 15 without the pin: ' .. g[1].message)
end)

-- (swallowed-type: the getter behind the receiver's binding line is a PINNED call — the repair rests on it)
test('pin premise: a swallowed-type repair resting on a pinned getter call says so (CART-1925)', function ()
    local GET, ZAP, CALLER = 'm.lua::Thing.get@5', 'm.lua::Thing:zap@10', 'm.lua::use@18'
    local function fn(id, name, l)
        return { id = id, name = name, kind = 'function', file = 'm.lua',
            range = { start = { line = l, char = 0 }, ['end'] = { line = l + 3, char = 0 } }, order = 1 }
    end
    local function run(pin)
        local caller = fn(CALLER, 'use', 18)
        caller.flow = { stmts = { { l = 21, c = 0, parent = 0, def = { 't' }, use = { 'get' } } }, params = {} }
        store.ingest({ schema = 1, root = '/x', nodes = { fn(GET, 'Thing.get', 5), fn(ZAP, 'Thing:zap', 10), caller }, edges = {},
            calls = { { callee = 'get', to = GET, file = 'm.lua', line = 20, args = {}, argv = {}, fn = CALLER, pin = pin },
                { callee = 'zap', full = 't:zap', to = ZAP, inferred = true, method = true, file = 'm.lua', line = 21,
                    args = { '' }, argv = { { k = 'expr' } }, fn = CALLER } } })
        return lint.run(store, { only = { ['swallowed-type'] = true } })
    end
    local f = run(true)
    eq(1, #f)
    eq('config.pins', f[1].supplied)
    local g = run(nil)
    eq(1, #g)
    eq(nil, g[1].supplied)
end)

test('pin premise: lint_run carries the premise to an agent (CART-1925)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    pinned({ ['a.lua'] = CYCLE }, { { file = 'a.lua', fn = 'M.ping', callee = 'f', to = 'M.pong' } }, 'call-cycle')
    local a, st = require('cartograph.agent').answer(store, 'lint_run', { rules = { 'call-cycle' } })
    eq('ok', st, vim.inspect(a.refusal or a.error))
    eq('config.pins', a.result[1] and a.result[1].supplied, vim.inspect(a.result))
end)

-- (a KEY MATCH that later joins a pinned edge is evidence of its own: the edge stays declared, and is no longer pin-only)
test('pin premise: a key-matched binding joining a pinned edge clears its pin-only mark (CART-1925)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    local fd = assert(io.open(root .. '/a.lua', 'w'))
    fd:write(table.concat({ 'local M = {}', 'local function reg(k, f) end', 'local function send(k) end',
        'local function h() return 1 end', "reg('k', h)", 'M.h = h',
        "function M.use(k)\n  local f = M[k]\n  send('k')\n  return f()\nend", 'function M.solo(k)\n  local g = M[k]\n  return g()\nend',
        'return M' }, '\n') .. '\n')
    fd:close()
    config.pins = { { file = 'a.lua', fn = 'M.use', callee = 'f', to = 'h' }, { file = 'a.lua', fn = 'M.solo', callee = 'g', to = 'h' } }
    local data = ts.extract(root)
    require('cartograph.xlang').link(data, { { export = { verb = 'reg', name = 1, fn = 2 }, import = { verb = 'send', name = 1 } } })
    config.pins = nil
    vim.fn.delete(root, 'rf')
    local by = {}
    for _, e in ipairs(data.edges) do if e.kind == 'ref' and e.to:match('::h@') then by[e.from:match('::(.-)@')] = e end end
    ok(by['M.use'] and by['M.use'].decl, 'declared: ' .. vim.inspect(by))
    eq(nil, by['M.use'].declonly, 'the key match is evidence too')
    ok(by['M.solo'] and by['M.solo'].declonly, 'a pin nothing else joined is pin-only: ' .. vim.inspect(by['M.solo']))
end)
