-- CART-2316 (found in CART-1952): the read surface (externals.references) walked functions and methods only, so a read
-- in a file's MODULE-LEVEL code — a top-level `local mode = defines.x.dropped`, a registration key
-- `script.on_event(defines.events.X, …)` — never reached portability_move. Each file's module-level code is now read
-- through expr.of_module (nested function bodies opaque there: a read inside a handler counts once, as before).

local pm    = require 'cartograph.spec.profile'
local agent = require 'cartograph.agent'
local store = require 'cartograph.store'
local ts    = require 'cartograph.providers.treesitter'

local function dec(path) local f = assert(io.open(path, 'rb')); local t = vim.mpack.decode(f:read('a')); f:close(); return t end
local function put(path, t) local f = assert(io.open(path, 'wb')); f:write(vim.mpack.encode(t)); f:close() end

local function open(control)
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    for f, s in pairs({ ['control.lua'] = control, ['info.json'] = '{ "name": "fx", "version": "0.1.0", "factorio_version": "2.0" }\n' }) do
        local fd = assert(io.open(root .. '/' .. f, 'w')); fd:write(s); fd:close()
    end
    local d = ts.extract(root); d.root = root
    store.ingest(d)
    return root
end

local CONTROL = table.concat({
    'local gui = { handle = function(e) end }',
    'local mode = defines.control_behavior.logistic_container.exclusive_mode.none',
    'script.on_event(defines.events.on_tick, function(e)',
    '  local chest = defines.inventory.chest',
    '  local ent = game.get_entity_by_unit_number(1)',
    '  local fb = ent.fluidbox',
    '  return mode, chest, fb',
    'end)',
    'script.on_event(defines.events.on_gui_click, gui.handle)' }, '\n') .. '\n'

test('modreads: module-level reads are on the read surface — a top-level local, registration keys; a handler\'s reads once (CART-2316)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = open(CONTROL)
    local refs = require('cartograph.externals').references(store)
    eq(1, refs.modules, 'the file\'s module-level code was read')
    eq(2, refs.analysed, 'functions examined: the handler and the one in `gui`\'s table')
    eq(1, refs.names['defines.control_behavior.logistic_container.exclusive_mode.none'], 'a top-level local\'s value')
    eq(1, refs.names['defines.events.on_tick'], 'a registration key')
    eq(1, refs.names['defines.events.on_gui_click'])
    eq(1, refs.names['defines.inventory.chest'], 'a read inside the handler: once, not again through the module')
    eq(1, refs.receiver_reads['ent.fluidbox'], 'and its receiver read once')
    eq(nil, refs.names['gui.handle'], 'a top-level local bound in this file is no external name')
    eq(nil, refs.receiver_reads['gui.handle'], 'nor a receiver read: module locals are not receivers')
    vim.fn.delete(root, 'rf')
end)

test('modreads: portability_move reports a dropped defines value read at MODULE level (CART-2316)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local dir = vim.fn.tempname(); vim.fn.mkdir(dir, 'p')
    local api = dec(pm.DIR .. '/lua-factorio-api-20.mpack')
    api.version, api.runtime = '2.7.0', 'lua-factorio-api-27'
    api.enums['defines.control_behavior.logistic_container.exclusive_mode'] = nil
    api.enums['defines.control_behavior.logistic_container'].exclusive_mode = nil
    api.enums['defines.events'].on_gui_click = nil
    put(dir .. '/lua-factorio-api-27.mpack', api)
    local prev = pm.ONDEMAND
    pm.ONDEMAND = dir
    local ok_, err = pcall(function ()
        local root = open(CONTROL)
        local a, st = agent.answer(store, 'portability_move', { from = 'lua-factorio-20', to = 'lua-factorio-27' })
        eq('ok', st, vim.inspect(a.refusal or a.error))
        local names = {}
        for _, r in ipairs(a.result) do names[r.name] = true end
        ok(names['defines.control_behavior.logistic_container.exclusive_mode.none'], 'the top-level read: ' .. vim.inspect(names))
        ok(names['defines.events.on_gui_click'], 'the registration key')
        eq(nil, names['defines.events.on_tick'], 'a kept key is no finding')
        vim.fn.delete(root, 'rf')
        -- (a tree with ONLY module-level code is examined, not a frontier)
        local root2 = open('local mode = defines.control_behavior.logistic_container.exclusive_mode.none\n')
        local b = agent.answer(store, 'portability_move', { from = 'lua-factorio-20', to = 'lua-factorio-27' })
        ok(b.absence ~= 'frontier', vim.inspect(b.absence_why))
        eq(1, #b.result)
        vim.fn.delete(root2, 'rf')
        -- (…and with nothing lost its answer is `absent` — examined, nothing breaks — never "no function examined")
        local root3 = open('local chest = defines.inventory.chest\n')
        local c = agent.answer(store, 'portability_move', { from = 'lua-factorio-20', to = 'lua-factorio-27' })
        eq('absent', c.absence, vim.inspect(c.absence_why))
        vim.fn.delete(root3, 'rf')
    end)
    pm.ONDEMAND = prev
    vim.fn.delete(dir, 'rf')
    assert(ok_, err)
end)
