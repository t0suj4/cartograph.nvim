-- CART-1935 (the BNW port bot): territory listed ~130 apparent roots on bravest-new-world because the Factorio
-- registrations were not entries — and, measured, the registration relation did not record them either: the active
-- profile's idioms registered a handler only when the call's KEY was a literal, so `script.on_event(defines.events.X,
-- h)` and the keyless hooks `on_init(h)` / `on_load(h)` were dropped (1 of ~30 on_event). Now every function-valued
-- argument of a profile idiom is registered, its edge says which idiom (`idiom`), and territory roots those handlers
-- BESIDE its own basis — registration says the platform calls a function, never that nothing else is an entry.

local ts = require 'cartograph.providers.treesitter'
local store = require 'cartograph.store'
local agent = require 'cartograph.agent'

local CONTROL = table.concat({
    'local gui = require("gui")',
    'local function helper() return 1 end',
    'script.on_event(defines.events.on_tick, function(e) helper() end)',
    'script.on_init(function() end)',
    'script.on_load(function() end)',
    'script.on_event(defines.events.on_gui_click, gui.handle)',
    'remote.add_interface("iface", { a = function() return 1 end })',
    'local api = { get = function() return 2 end }',
    'remote.add_interface("api", api)',
    'script.on_event(defines.events.on_player_died, nil)', -- (an UNregistration: no handler)
    'local function setup()',
    '  script.on_nth_tick(60, function() end)', -- (inside a function: a `ref`, still an idiom)
    'end',
    'setup()',
}, '\n') .. '\n'
local GUI = 'local gui = {}\nfunction gui.handle(e) return e end\nfunction gui.unused() end\nreturn gui\n'
local INFO = '{ "name": "fx", "version": "0.1.0", "factorio_version": "2.0" }\n'

local root
local function w(f, s) local fd = assert(io.open(root .. '/' .. f, 'w')); fd:write(s); fd:close() end
local function open(files)
    root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    for f, s in pairs(files) do w(f, s) end
    local d = ts.extract(root); d.root = root
    require('cartograph.postpass').run(d, { say = function () end })
    store.ingest(d)
end
local function idioms()
    local out = {}
    for _, e in ipairs(store.data.edges) do
        if e.idiom then out[(e.to:match('::(.*)$') or e.to)] = e.idiom end
    end
    return out
end

test('factorio: every profile idiom registers its handlers — inline, dotted, a table\'s functions, keyless hooks; an unregistration none (CART-1935)', function ()
    open({ ['info.json'] = INFO, ['control.lua'] = CONTROL, ['gui.lua'] = GUI })
    local got = idioms()
    eq('script.on_event', got['on_event#cb@2'], 'an inline handler under a non-literal key')
    eq('script.on_init', got['on_init#cb@3'], 'a keyless hook')
    eq('script.on_load', got['on_load#cb@4'])
    eq('script.on_event', got['gui.handle@1'], 'a dotted handler, by its unique full name')
    eq('remote.add_interface', got['add_interface#cb@6'] or got['a@6'], 'a constructor\'s function: ' .. vim.inspect(got))
    eq('remote.add_interface', got['get@7'], 'a local table\'s function')
    eq('script.on_nth_tick', got['on_nth_tick#cb@11'], 'inside a function: still the idiom')
    eq(nil, got['gui.unused@2'], 'a function nobody registers')
    eq(nil, got['helper@1'], 'a function a handler CALLS is no registration')
    -- (each idiom edge says where it was registered)
    for _, e in ipairs(store.data.edges) do
        if e.idiom then ok(e.at and #e.at > 0, 'a site on ' .. e.to) end
    end
    vim.fn.delete(root, 'rf')
end)

test('factorio: territory roots the registered handlers BESIDE its basis, each row naming its idiom (CART-1935)', function ()
    open({ ['info.json'] = INFO, ['control.lua'] = CONTROL, ['gui.lua'] = GUI })
    local a = agent.answer(store, 'territory', { limit = 100 })
    local reg, rows = {}, {}
    for _, r in ipairs(a.result) do rows[r.id] = r; if r.registered then reg[#reg + 1] = r.id end end
    eq(7, #reg, vim.inspect(reg))
    eq('script.on_event', rows['gui.lua::gui.handle@1'] and rows['gui.lua::gui.handle@1'].registered,
        'a handler WITH a caller (none here) or without is a root once registered')
    local note
    for _, n in ipairs(a.notes) do if n.kind == 'registered-entries' then note = n end end
    ok(note, 'the note says how many are registered')
    eq(7, note.evidence.registered)
    ok(rows['gui.lua::gui.unused@2'], 'an unregistered callerless function stays an APPARENT root, as before')
    vim.fn.delete(root, 'rf')
end)

test('factorio: no profile, no idiom — the same code without info.json registers nothing (CART-1935)', function ()
    open({ ['control.lua'] = CONTROL, ['gui.lua'] = GUI })
    eq({}, idioms())
    local a = agent.answer(store, 'territory', { limit = 100 })
    for _, n in ipairs(a.notes) do ok(n.kind ~= 'registered-entries', 'no registered note') end
    vim.fn.delete(root, 'rf')
end)

test('factorio: a registration deleted and refreshed RETRACTS its entry (CART-1935)', function ()
    open({ ['info.json'] = INFO, ['control.lua'] = CONTROL, ['gui.lua'] = GUI })
    ok(idioms()['gui.handle@1'])
    w('control.lua', (CONTROL:gsub('script%.on_event%(defines%.events%.on_gui_click, gui%.handle%)\n', '')))
    assert(require('cartograph.refresh').files({ 'control.lua' }))
    eq(nil, idioms()['gui.handle@1'], 'the registration is gone, so is its idiom edge')
    ok(idioms()['on_init#cb@3'], 'the others stay')
    vim.fn.delete(root, 'rf')
end)
