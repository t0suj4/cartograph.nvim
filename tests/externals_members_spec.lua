-- CART-2393 (the user's decision 2026-12-13: "externals member lists deterministic, sorted before any cut, any cut
-- flagged", an instance of CART-0790's pairs-order sweep). Von-Neumann's `player` base listed 8 of its 13 members (18 of
-- 32 calls) with no note: the row kept the FIRST 8 members in pairs() order and sorted only those — not the busiest 8,
-- possibly a different 8 per process. Now the members are ordered (calls, then name) BEFORE the cut, a clipped row says
-- `members_clipped`, and a `members-clipped` note names the base with what was shown of how much.
local agent = require 'cartograph.agent'
local store = require 'cartograph.store'
local ts = require 'cartograph.providers.treesitter'

-- 13 members of an external `player`: two tied at the top (name breaks the tie), then 4, 3, and NINE at one call each,
-- so the cut at 8 falls INSIDE the one-call group, where only the name orders them
local CALLS = { zeta = 5, alpha = 5, mid = 4, low = 3,
    q = 1, b = 1, x = 1, k = 1, c = 1, w = 1, a1 = 1, n = 1, e = 1 }
local function fixture()
    local lines = { 'local M = {}', 'function M.go()' }
    local names = vim.tbl_keys(CALLS)
    table.sort(names, function (x, y) return x > y end) -- (source order is NOT the expected order)
    for _, m in ipairs(names) do
        for _ = 1, CALLS[m] do lines[#lines + 1] = ('  player.%s()'):format(m) end
    end
    lines[#lines + 1] = 'end'
    lines[#lines + 1] = 'return M'
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    local fd = assert(io.open(root .. '/a.lua', 'w')); fd:write(table.concat(lines, '\n') .. '\n'); fd:close()
    store.ingest(ts.extract(root))
    return root
end
local function player_row(e)
    for _, r in ipairs(e.result or {}) do if r.base == 'player' then return r end end
end
local function note(e, kind)
    for _, n in ipairs(e.notes or {}) do if n.kind == kind then return n end end
end

test('externals: a base\'s members are its busiest, by calls then name, cut AFTER sorting, and the cut is flagged (CART-2393)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = fixture()
    local e = agent.answer(store, 'externals', {})
    local r = player_row(e)
    ok(r, 'player is an external base: ' .. vim.inspect(vim.tbl_map(function (x) return x.base end, e.result or {})))
    eq(13, r.distinct_members, 'all 13 members counted')
    local got = vim.tbl_map(function (m) return m.name .. '=' .. m.calls end, r.members)
    eq({ 'alpha=5', 'zeta=5', 'mid=4', 'low=3', 'a1=1', 'b=1', 'c=1', 'e=1' }, got,
        'the 8 busiest, ties by name — the same 8 in every process')
    eq(true, r.members_clipped, 'the row says it was cut')
    local n = note(e, 'members-clipped')
    ok(n, 'a members-clipped note')
    ok(n.why:find('player 8 of 13 members (21 of 26 member calls)', 1, true), n.why)
    eq(8, n.evidence.members_limit)
    eq({ { base = 'player', shown = 8, members = 13, shown_calls = 21, member_calls = 26 } }, n.evidence.bases)
    vim.fn.delete(root, 'rf')
end)

test('externals: `members` raises the cut; a base that fits is not flagged (CART-2393)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = fixture()
    local e = agent.answer(store, 'externals', { members = 13 })
    local r = player_row(e)
    eq(13, #r.members, 'every member listed')
    eq(nil, r.members_clipped, 'and the row is not marked')
    eq(nil, note(e, 'members-clipped'), 'and no note')
    local e3 = agent.answer(store, 'externals', { members = 3 })
    eq({ 'alpha', 'zeta', 'mid' }, vim.tbl_map(function (m) return m.name end, player_row(e3).members), 'a smaller cut keeps the same order')
    ok(note(e3, 'members-clipped').why:find('player 3 of 13 members (14 of 26 member calls)', 1, true), note(e3, 'members-clipped').why)
    vim.fn.delete(root, 'rf')
end)
