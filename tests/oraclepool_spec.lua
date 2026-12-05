-- CART-0749: oracle.lua's bounded request pool let a THROWING query drop its item — defensible, one bad item must not
-- stall the pool — but counted nothing, and a dropped item never touches the session, so no spec's finalize could know.
-- In an oracle that is the false-clean direction (an item that cannot disagree). The pool counts it, once, and every
-- oracle reports `pool = { items, started, completed, dropped, errors }`.
local O = require 'cartograph.oracle'

test('oracle pool: a throwing query is DROPPED and COUNTED, the pool still finishes once (CART-0749)', function ()
    local finished, answered = 0, {}
    local tally = O._pool({ 'a', 'b', 'c', 'd' }, function (it, step)
        if it == 'b' then error('boom on b') end
        answered[#answered + 1] = it
        step()
    end, 2, function () finished = finished + 1 end)
    eq(1, finished, 'finished exactly once')
    eq({ 'a', 'c', 'd' }, answered)
    eq({ 4, 4, 3, 1 }, { tally.items, tally.started, tally.completed, tally.dropped })
    ok(tally.errors[1]:find('boom on b', 1, true), 'the first errors are kept: ' .. tostring(tally.errors[1]))
end)

test('oracle pool: a query that throws AFTER stepping completed its item; concurrency stays bounded; an empty pool finishes (CART-0749)', function ()
    local tally = O._pool({ 1, 2 }, function (it, step) step(); if it == 2 then error('after') end end, 4, function () end)
    eq({ 2, 0 }, { tally.completed, tally.dropped }, 'stepped, then threw: answered, not dropped')
    -- asynchronous steps: never more than `max` in flight
    local inflight, peak, pending, finished = 0, 0, {}, false
    O._pool({ 1, 2, 3, 4, 5 }, function (_, step)
        inflight = inflight + 1; peak = math.max(peak, inflight)
        pending[#pending + 1] = function () inflight = inflight - 1; step() end
    end, 2, function () finished = true end)
    while #pending > 0 do table.remove(pending, 1)() end
    eq(2, peak, 'at most two in flight'); ok(finished)
    local fin = false
    local t0 = O._pool({}, function () end, 2, function () fin = true end)
    ok(fin, 'nothing to ask: finished'); eq(0, t0.items)
end)
