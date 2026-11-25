-- CART-1952 (the BNW 2.1 port): removed constants and members on objects were not scored — defines.* values 2.1
-- dropped, and LuaEntity attributes 2.1 took away (fluidbox gone; active / minable made READ-ONLY). The `defines` tree
-- already rides on a derived on-demand profile (enums, CART-1938); what was missing is the member surface: a member
-- read or WRITTEN on a receiver, adjudicated by its name across every class of both versions. The artifacts now record
-- which attributes may be written (`classes[c].writes`), so a write a version took away is a finding.
-- Acceptance: on a 2.0 -> 2.1-shaped pair, a read of a dropped defines value and a write to an attribute the target
-- removed are each reported by portability_move.

local pm    = require 'cartograph.spec.profile'
local cm    = require 'cartograph.classmatch'
local port  = require 'cartograph.portability'
local agent = require 'cartograph.agent'
local store = require 'cartograph.store'
local ts    = require 'cartograph.providers.treesitter'

local function dec(path) local f = assert(io.open(path, 'rb')); local t = vim.mpack.decode(f:read('a')); f:close(); return t end
local function put(path, t) local f = assert(io.open(path, 'wb')); f:write(vim.mpack.encode(t)); f:close() end

-- a synthetic "2.7": the shipped 2.0 api with what 2.1 did to these members — one defines leaf dropped, LuaEntity's
-- fluidbox removed, its active / minable made read-only (active stays writable on LuaLogisticSection, as in 2.1)
local DROPPED = { 'defines', 'control_behavior', 'logistic_container', 'exclusive_mode' }
local function with_27(fn)
    local dir = vim.fn.tempname(); vim.fn.mkdir(dir, 'p')
    local api = dec(pm.DIR .. '/lua-factorio-api-20.mpack')
    api.version, api.runtime = '2.7.0', 'lua-factorio-api-27'
    local t = api.enums
    local path = table.concat(DROPPED, '.')
    t[path] = nil
    t[table.concat(DROPPED, '.', 1, 3)][DROPPED[4]] = nil
    local ent = api.classes.LuaEntity
    ent.members.fluidbox = nil
    ent.writes.fluidbox, ent.writes.active, ent.writes.minable = nil, nil, nil
    put(dir .. '/lua-factorio-api-27.mpack', api)
    local prev = pm.ONDEMAND
    pm.ONDEMAND = dir
    local ok, err = pcall(fn, dir)
    pm.ONDEMAND = prev
    vim.fn.delete(dir, 'rf')
    assert(ok, err)
end

local CONTROL = table.concat({
    'script.on_event(defines.events.on_tick, function(e)',
    '  local mode = defines.control_behavior.logistic_container.exclusive_mode.none',
    '  local chest = defines.inventory.chest',
    '  local ent = game.get_entity_by_unit_number(1)',
    '  ent.active = false',          -- a write 2.7 took from LuaEntity (another class still writes it)
    '  ent.minable = false',         -- a write 2.7 took away entirely: read-only now
    '  ent.destructible = false',    -- a write 2.7 kept
    '  local fb = ent.fluidbox',     -- a read of a member 2.7 removed
    '  local m = ent.minable',
    '  return mode, chest, fb, m',
    'end)' }, '\n') .. '\n'

local function move(control)
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    for f, s in pairs({ ['control.lua'] = control or CONTROL, ['info.json'] = '{ "name": "fx", "version": "0.1.0", "factorio_version": "2.0" }\n' }) do
        local fd = assert(io.open(root .. '/' .. f, 'w')); fd:write(s); fd:close()
    end
    local d = ts.extract(root); d.root = root
    store.ingest(d)
    local a, st = agent.answer(store, 'portability_move', { from = 'lua-factorio-20', to = 'lua-factorio-27' })
    vim.fn.delete(root, 'rf')
    return a, st
end
local function by(a) local o = {}; for _, r in ipairs(a.result or {}) do o[r.name] = r end; return o end

test('portmembers: the shipped 2.0 artifacts record which attributes may be WRITTEN (CART-1952)', function ()
    local ct = assert(cm.table('lua-factorio-api-20'))
    ok(ct.has_writes, 'the 2.0 class table says')
    local w = cm.write_space(ct)
    ok(w.active and w.active.LuaEntity, 'LuaEntity.active is writable in 2.0')
    eq(nil, (w.valid or {}).LuaEntity, 'and LuaEntity.valid is read-only')
    eq(nil, cm.write_space(assert(cm.table('lua-factorio-api-11'))), '1.1 was distilled before: no write space, not an empty one')
end)

test('portmembers: 2.0 -> 2.7 reports a dropped defines read AND a removed attribute write — and a removed member read (CART-1952)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    with_27(function ()
        local a, st = move()
        eq('ok', st, vim.inspect(a.refusal or a.error))
        local r = by(a)
        ok(r['defines.control_behavior.logistic_container.exclusive_mode.none'], 'the dropped defines read: ' .. vim.inspect(vim.tbl_keys(r)))
        eq(nil, r['defines.inventory.chest'], 'a kept defines value is no finding')
        eq({ 'member-write', 'write-removed' }, { r['ent.minable'].surface, r['ent.minable'].verdict }, 'read-only now')
        eq({ 'member-write', 'write-moved' }, { r['ent.active'].surface, r['ent.active'].verdict })
        eq({ 'LuaEntity' }, r['ent.active'].classes, 'naming the class that lost the writer')
        eq({ 'member-read', 'member-removed' }, { r['ent.fluidbox'].surface, r['ent.fluidbox'].verdict })
        eq(nil, r['ent.destructible'], 'a write the target kept is no finding')
        eq(3, a.subject.members_lost)
        -- (and a move whose ONLY finding is a member write is a worklist, not `absent`)
        local b, bst = move('script.on_init(function()\n  local ent = game.get_entity_by_unit_number(1)\n  ent.minable = false\nend)\n')
        eq('ok', bst)
        eq(vim.NIL, b.absence, 'a member finding alone answers')
        eq('write-removed', by(b)['ent.minable'].verdict)
    end)
end)

test('portmembers: against an origin with no write space, writes are NOT adjudicated, and the note says so (CART-1952)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    for f, s in pairs({ ['control.lua'] = CONTROL, ['info.json'] = '{ "name": "fx", "version": "0.1.0", "factorio_version": "1.1" }\n' }) do
        local fd = assert(io.open(root .. '/' .. f, 'w')); fd:write(s); fd:close()
    end
    local d = ts.extract(root); d.root = root
    store.ingest(d)
    local a = agent.answer(store, 'portability_move', { from = 'lua-factorio-11', to = 'lua-factorio-20' })
    vim.fn.delete(root, 'rf')
    for _, r in ipairs(a.result or {}) do ok(r.surface ~= 'member-write', 'no write verdict without a 1.1 write space: ' .. tostring(r.name)) end
    local note
    for _, n in ipairs(a.notes or {}) do if n.kind == 'member-surface' then note = n end end
    ok(note and note.why:find('writes were not adjudicated', 1, true), vim.inspect(note))
end)
