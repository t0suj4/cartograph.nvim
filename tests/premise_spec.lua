-- ★★ ONE PREMISE RECORD (CART-1902). A hedged claim may be promoted only when EVERY premise is discharged — and a list a
-- cap cut is not every premise. The record carries `complete`; promotable() refuses an incomplete one; effects' caller
-- keeps a hedge where a callee's guarded list was cut, even when every LISTED hedge is discharged at the call.

local premise = require 'cartograph.premise'
local effects = require 'cartograph.effects'

test('premise: a record is complete exactly when it carries every premise; only a complete one is promotable (CART-1902)', function ()
    local yes = function () return true end
    local r = premise.record('purity', { { kind = 'hedge', at = 'a' } })
    ok(r.complete and r.n == 1, vim.inspect(r))
    ok(premise.promotable(r, yes), 'complete, every premise discharged')
    ok(not premise.promotable(r, function () return false end), 'one premise not discharged')
    local cut = premise.record('purity', { { kind = 'hedge', at = 'a' } }, 3)
    ok(not cut.complete and cut.n == 3, vim.inspect(cut))
    ok(not premise.promotable(cut, yes), 'every LISTED premise discharged, yet two were never listed')
    ok(not premise.promotable(nil, yes), 'no record, no promotion')
    local a = premise.of_assumes({ 'c1', 'c2' })
    ok(a.complete and #a.premises == 2 and a.premises[1].kind == 'contract', vim.inspect(a))
    eq(nil, premise.of_assumes(nil))
end)

test('premise: an effects summary\'s record counts the hedges the cap dropped (CART-1902)', function ()
    local r = premise.of_summary({ h = { 'x' }, nh = 1, gh = { { 'y', 1 }, { 'z', -2 } }, ngh = 7, mh = true })
    eq(1 + 7 + 1, r.n)
    ok(not r.complete, 'five guarded hedges were never listed')
    eq(1, r.premises[2].discharge, 'a guarded hedge carries its predicate as its discharge')
    ok(premise.of_summary({ h = { 'x' }, nh = 1 }).complete)
end)

-- (a call with no argument, in a lua file: a guarded hedge on +param 1 is DISCHARGED there — the argument is nil)
test('premise: a caller keeps a hedge where the callee\'s guarded list was cut — every listed one discharged or not (CART-1902)', function ()
    local site = { argv = {} }
    local function caller() return { w = {}, nk = 0 } end
    local gh = { { 'a', 1 }, { 'b', 1 }, { 'c', 1 }, { 'd', 1 } }
    local cut = caller()
    effects._tiers(cut, { w = {}, gh = gh, ngh = 5 }, site, 'x.lua')
    ok(cut.h and cut.h[1]:find('past the cap', 1, true), 'the dropped guarded hedge may hold here: ' .. vim.inspect(cut.h))
    local whole = caller()
    effects._tiers(whole, { w = {}, gh = gh, ngh = 4 }, site, 'x.lua')
    eq(nil, whole.h, 'a complete list, every hedge discharged at the call: nothing left')
end)

test('premise: a guarded hedge is kept once, and counted past the cap (CART-1902)', function ()
    local sum = { w = {}, nk = 0 }
    for i = 1, 6 do effects._s_hedge(sum, 'why' .. i, 1) end
    effects._s_hedge(sum, 'why1', 1) -- (the same hedge again: one entry, one count)
    effects._s_hedge(sum, 'why1', -1) -- (another predicate: another premise)
    eq(4, #sum.gh, 'the list is capped')
    eq(7, sum.ngh, 'six distinct + one under the other predicate; the repeat counts once')
    ok(not premise.of_summary(sum).complete)
end)

-- (the join keeps the PREVIOUS round's summary when the signatures match — `sum = was`. A count grown past the cap
-- changes no listed hedge, so without the totals in the signature the grown summary was swapped back for the stale one)
test('premise: two summaries differing only in their hedge totals have different signatures (CART-1902)', function ()
    local function sum(nh, ngh) return { w = {}, nk = 0, h = { 'a' }, nh = nh, gh = { { 'g', 1 } }, ngh = ngh } end
    ok(effects._signature(sum(1, 1)) ~= effects._signature(sum(1, 9)), 'the guarded total')
    ok(effects._signature(sum(1, 1)) ~= effects._signature(sum(9, 1)), 'the unguarded total')
    eq(effects._signature(sum(2, 3)), effects._signature(sum(2, 3)))
end)

test('premise: a real summary\'s record, end to end (CART-1902)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    -- (end to end: the record of a real summary — a function calling what it is handed has a pending-arg premise)
    local ts = require 'cartograph.providers.treesitter'
    local store = require 'cartograph.store'
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    local fd = assert(io.open(root .. '/a.lua', 'w')); fd:write('local M = {}\nfunction M.apply(g, x)\n  return g(x)\nend\nreturn M\n'); fd:close()
    store.ingest(ts.extract(root))
    vim.fn.delete(root, 'rf')
    local id
    for _, n in ipairs(store.data.nodes) do if n.name == 'M.apply' then id = n.id end end
    local r = effects.premises(store, id)
    ok(r and r.claim == 'purity' and r.complete, vim.inspect(r))
    local kinds = {}
    for _, p in ipairs(r.premises) do kinds[p.kind] = true end
    ok(kinds['pending-arg'], 'M.apply calls what it is handed: ' .. vim.inspect(r))
end)
