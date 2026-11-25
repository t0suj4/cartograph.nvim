-- CART-1940 (the BNW port bot): bravest-new-world's info.json declares factorio_version 2.1, the newest shipped profile
-- is 2.0.72, and a move scored against it came back plain — every change after 2.0 unadjudicated, nothing saying so,
-- and nothing pointing at tools/apifetch.lua. Each move verb now notes a target OLDER than the tree's declared
-- version, names the profile that would describe the declared one, and whether it is here or the command that makes it.

local pm    = require 'cartograph.spec.profile'
local agent = require 'cartograph.agent'
local store = require 'cartograph.store'
local ts    = require 'cartograph.providers.treesitter'

local CONTROL = 'script.on_init(function()\n  game.print(defines.inventory.chest)\n  local p = game.get_player(1)\n  p.teleport({ 0, 0 })\nend)\n'

local function open(fv)
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    local files = { ['control.lua'] = CONTROL }
    if fv then files['info.json'] = ('{ "name": "fx", "version": "0.1.0", "factorio_version": "%s" }\n'):format(fv) end
    for f, s in pairs(files) do local fd = assert(io.open(root .. '/' .. f, 'w')); fd:write(s); fd:close() end
    local d = ts.extract(root); d.root = root
    store.ingest(d)
    return root
end
local function note(a, kind) for _, n in ipairs(a.notes or {}) do if n.kind == kind then return n end end end
local function ondemand(fn, with21)
    local dir = vim.fn.tempname(); vim.fn.mkdir(dir, 'p')
    if with21 then
        local f = assert(io.open(pm.DIR .. '/lua-factorio-api-20.mpack', 'rb')); local api = vim.mpack.decode(f:read('a')); f:close()
        api.version, api.runtime = '2.1.4', 'lua-factorio-api-21'
        local o = assert(io.open(dir .. '/lua-factorio-api-21.mpack', 'wb')); o:write(vim.mpack.encode(api)); o:close()
    end
    local prev = pm.ONDEMAND
    pm.ONDEMAND = dir
    local ok, err = pcall(fn)
    pm.ONDEMAND = prev
    vim.fn.delete(dir, 'rf')
    assert(ok, err)
end

local MOVES = { 'portability_move', 'portability_move_calls', 'portability_sites' }

test('targetbehind: a tree declaring 2.1 scored against 2.0.72 — every move verb says so, with the command (CART-1940)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    ondemand(function ()
        local root = open('2.1')
        for _, verb in ipairs(MOVES) do
            local a, st = agent.answer(store, verb, { from = 'lua-factorio-11', to = 'lua-factorio' })
            eq('ok', st, verb .. ' ' .. vim.inspect(a.refusal or a.error))
            local n = note(a, 'target-older-than-declared')
            ok(n, verb .. ': ' .. vim.inspect(vim.tbl_map(function (x) return x.kind end, a.notes or {})))
            eq({ 'lua-factorio', '2.0.72', '2.1', 'lua-factorio-21', false },
                { n.evidence.target, n.evidence.target_version, n.evidence.declared, n.evidence.profile, n.evidence.available }, verb)
            eq('nvim --headless -u NONE -l tools/apifetch.lua 2.1', n.evidence.fetch, verb)
            ok(n.why:find('NOT adjudicated', 1, true) and n.why:find('apifetch.lua 2.1', 1, true), n.why)
        end
        vim.fn.delete(root, 'rf')
    end)
end)

test('targetbehind: when the declared version\'s profile IS here (on demand), the note names it instead of a fetch (CART-1940)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    ondemand(function ()
        local root = open('2.1')
        local a = agent.answer(store, 'portability_move', { from = 'lua-factorio-11', to = 'lua-factorio' })
        local n = assert(note(a, 'target-older-than-declared'))
        eq({ 'lua-factorio-21', true, vim.NIL }, { n.evidence.profile, n.evidence.available, n.evidence.fetch })
        ok(n.why:find('pass to = "lua-factorio-21"', 1, true), n.why)
        -- and scored against it, the target is no longer behind
        local b = agent.answer(store, 'portability_move', { from = 'lua-factorio', to = 'lua-factorio-21' })
        eq(nil, note(b, 'target-older-than-declared'), vim.inspect(b.refusal or b.absence_why))
        -- and a downport FROM the declared version to 2.0 adjudicates what lies between: no note
        local c, cst = agent.answer(store, 'portability_move', { from = 'lua-factorio-21', to = 'lua-factorio' })
        eq('ok', cst, vim.inspect(c.refusal or c.error))
        eq(nil, note(c, 'target-older-than-declared'))
        vim.fn.delete(root, 'rf')
    end, true)
end)

test('targetbehind: no note when the target is the declared minor or newer, or the tree declares nothing (CART-1940)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    ondemand(function ()
        for _, c in ipairs({ { '2.0', 'lua-factorio-11', 'lua-factorio' }, { '1.1', 'lua-factorio-11', 'lua-factorio' },
            { false, 'lua-factorio-11', 'lua-factorio' } }) do
            local root = open(c[1] or nil)
            local a, st = agent.answer(store, 'portability_move', { from = c[2], to = c[3] })
            eq('ok', st, vim.inspect(c))
            eq(nil, note(a, 'target-older-than-declared'), vim.inspect(c))
            vim.fn.delete(root, 'rf')
        end
        -- (a DOWNPORT — from 2.0 back to 1.1 on a 2.0 tree — adjudicates what lies between: the target is older, not behind)
        local root = open('2.0')
        local a = agent.answer(store, 'portability_move', { from = 'lua-factorio', to = 'lua-factorio-11' })
        eq(nil, note(a, 'target-older-than-declared'))
        vim.fn.delete(root, 'rf')
    end)
end)

-- CART-1941 (the same bot): `ports` — the external call sites of a port without a target — was never discovered from
-- the portability verbs. portability_targets now points to it, and the pointer names a verb that exists.
test('portability_targets points to `ports`, a verb that exists (CART-1941)', function ()
    local a = agent.answer(store, 'portability_targets', {})
    local n = note(a, 'sites-without-a-target')
    ok(n and n.why:find('--no-profile-mint', 1, true), vim.inspect(n))
    ok(agent.VERBS[n.evidence.verb], 'the verb it names: ' .. tostring(n.evidence.verb))
end)
