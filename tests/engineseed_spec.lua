-- CART-2396 (the user's decision: "handlers and globals seeded from effects/1"; D1 "Both"; D2 "Seed as outside now").
-- The value analysis saw neither the Factorio engine's calls nor its globals: engine globals empty and untainted,
-- registration callees empty, handler parameters empty (FLOW-0197 on BNW). With the lua-factorio profile and an
-- effects/1 artifact for the tree's declared factorio_version, the engine globals (and `storage`) hold an outside value
-- and a registered handler's parameters are seeded: an `on_event` handler of a known event gets the event's PAYLOAD
-- object (scalar fields typed, class fields outside), every other idiom outside values. A tree whose declared version
-- has no artifact is not seeded.
local store = require 'cartograph.store'
local ts = require 'cartograph.providers.treesitter'
local flowtype = require 'cartograph.flowtype'
local apie = require 'cartograph.apieffects'

local CONTROL = table.concat({
    'local function on_tick(ev)',                                         -- 0
    '  local t = ev.tick',                                                -- 1
    '  local n = ev.name',                                                -- 2
    '  storage.cb = storage.cb or function () return 1 end',               -- 3
    '  return storage.cb(), tostring(t), n',                               -- 4
    'end',                                                                -- 5
    'script.on_event(defines.events.on_tick, on_tick)',                    -- 6
    'script.on_init(function() storage.q = 0 end)',                        -- 7
    'remote.add_interface("fx", { get = function(a) return a.x() end })',  -- 8
    'script.on_event(defines.events.on_built_entity, function(e) return e.entity.destroy(), e.nosuchfield() end)', -- 9
    '' }, '\n')

local function mod(version, files)
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    if version then
        local fd = assert(io.open(root .. '/info.json', 'w'))
        if version == 'unstated' then fd:write('{"name":"fx","version":"0.1.0"}\n')
        else fd:write(('{"name":"fx","version":"0.1.0","factorio_version":"%s"}\n'):format(version)) end
        fd:close()
    end
    for name, text in pairs(files) do
        local fd = assert(io.open(root .. '/' .. name, 'w')); fd:write(text); fd:close()
    end
    store.ingest(ts.extract(root))
    return root
end
local function at(line, name)
    for _, c in ipairs(store.data.calls) do if c.line == line and (c.full or c.callee) == name then return c end end
end
local function callee(R, line, name)
    local c = at(line, name)
    if not c then return 'NO CALL' end
    local fns, how = R.callee_of(c)
    return (fns and table.concat(fns, ',') or '') .. ' ' .. tostring(how)
end
local function solve(off)
    local saved = apie.for_store
    if off then apie.for_store = function () return nil, 'off' end end
    local okr, R = pcall(flowtype.solve, store, { open = false, ctx = false, allcallees = true })
    apie.for_store = saved
    assert(okr, R)
    return R
end

test('apieffects: both generated artifacts load (2.0.72 and 2.1.8); a version with none is refused by name (CART-2396)', function ()
    local e20, e21 = apie.load('2.0'), apie.load('2.1')
    ok(e20 and e21, 'both artifacts')
    eq('2.0.72', e20.application_version); eq('2.1.8', e21.application_version)
    ok(vim.tbl_contains(e20.globals, 'storage') and vim.tbl_contains(e20.globals, 'script') and vim.tbl_contains(e20.globals, 'defines'),
        'the engine globals, `storage` (D2) and `defines`: ' .. table.concat(e20.globals, ' '))
    local tick = {}
    for _, f in ipairs(e20.events.on_tick.fields) do tick[f.name] = f.type end
    eq('uint32', tick.tick, 'on_tick declares its payload')
    ok(e20.class.LuaEntity, 'class names')
    local none, why = apie.load('1.1')
    eq(nil, none); ok(why and why:find('no effects/1 artifact for factorio 1.1', 1, true), tostring(why))
end)

test('flowtype: engine globals and registered handlers are seeded from effects/1 (CART-2396)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = mod('2.0', { ['control.lua'] = CONTROL })
    local R0, R = solve(true), solve(false)
    eq(true, R.engineseed.seeded, vim.inspect(R.engineseed))
    eq('2.0.72', R.engineseed.version)
    eq(4, R.engineseed.handlers, 'on_tick, the on_init closure, the remote interface function, the on_built_entity closure (and nothing twice): ' .. vim.inspect(R.engineseed))
    eq(2, R.engineseed.payloads, 'two on_event handlers of known events')
    ok(R.engineseed.globals >= 11, 'every engine global in every program')
    -- storage holds an outside value: the store to storage.cb is no longer dead, and the call reaches what was stored
    eq(' whole', callee(R0, 4, 'storage.cb'), 'off: storage empty, the call reaches nothing')
    eq('ts:control.lua:3:29 whole+nonfn', callee(R, 4, 'storage.cb'), 'seeded: the stored function')
    -- a registration call's callee is no longer empty
    eq(' whole', callee(R0, 6, 'script.on_event'), 'off: an empty callee')
    eq(' whole+nonfn', callee(R, 6, 'script.on_event'), 'seeded: script is an outside value')
    -- a remote interface's parameter holds what other mods pass: an outside value (and only that — the registration
    -- call no longer hands the function to unknown code, so nothing taints it besides)
    eq(' whole', callee(R0, 8, 'a.x'), 'off: an empty parameter')
    eq(' whole+nonfn', callee(R, 8, 'a.x'), 'seeded: a member of an outside value')
    -- a payload's CLASS field (LuaEntity) is an outside value; a field the payload does not declare is nothing: the
    -- handler's parameter holds the payload ALONE (Q1: the registration call is a contract, it hands nothing to unknown
    -- code)
    eq(' whole+nonfn', callee(R, 9, 'e.entity.destroy'), 'a class instance: outside until receiver typing')
    eq(' whole', callee(R0, 9, 'e.nosuchfield'), 'off: an empty parameter')
    eq(' whole', callee(R, 9, 'e.nosuchfield'), 'seeded: the payload holds only its declared fields')
    vim.fn.delete(root, 'rf')
end)

test('flowtype: no seeding for a declared version with no artifact, a tree without info.json, or a non-Factorio tree (CART-2396)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    for _, case in ipairs({ { '1.1', 'no effects/1 artifact' }, { 'unstated', 'no factorio_version' }, { nil, nil } }) do
        local root = mod(case[1], { ['control.lua'] = CONTROL })
        local R = solve(false)
        eq(false, R.engineseed.seeded, (case[1] or 'no info.json') .. ': ' .. vim.inspect(R.engineseed))
        eq(' whole', callee(R, 4, 'storage.cb'), 'and nothing seeded: storage stays empty')
        vim.fn.delete(root, 'rf')
    end
    local root = mod(nil, { ['init.lua'] = 'local M = {}\nfunction M.f(x) return x end\nreturn M\n' })
    eq(false, solve(false).engineseed.seeded, 'a plain lua tree')
    vim.fn.delete(root, 'rf')
    -- an info.json naming 2.0 but no control.lua: not the lua-factorio profile's shape, so not seeded
    root = mod('2.0', { ['init.lua'] = 'storage.cb = function () return 1 end\nreturn storage.cb()\n' })
    eq(false, solve(false).engineseed.seeded, 'info.json alone does not make a Factorio mod: ' .. vim.inspect(solve(false).engineseed))
    vim.fn.delete(root, 'rf')
end)

test('flowtype: each engine registration site is a contract cited to effects/1 — met, no-write + no-callback; none on an unseeded tree (CART-2396 Q1)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = mod('2.0', { ['control.lua'] = CONTROL })
    local R = solve(false)
    local sites = {}
    for _, c in ipairs(R.entry_contracts) do
        if c.id:find('^engine%-registration:') then
            sites[#sites + 1] = c.site .. (c.met and '' or ' UNMET')
            eq({ 'no-write', 'no-callback' }, c.clauses, c.id)
            ok(c.src:find('effects/1 (factorio 2.0.72', 1, true), c.src)
        end
    end
    table.sort(sites)
    eq({ 'control.lua:6:0', 'control.lua:7:0', 'control.lua:8:0', 'control.lua:9:0' }, sites, 'every registration call, each met at its own site')
    vim.fn.delete(root, 'rf')
    root = mod('1.1', { ['control.lua'] = CONTROL })
    for _, c in ipairs(solve(false).entry_contracts) do ok(not c.id:find('^engine%-registration:'), 'a 1.1 mod is not seeded: no engine contract') end
    vim.fn.delete(root, 'rf')
end)
