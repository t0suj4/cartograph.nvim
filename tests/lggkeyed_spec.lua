-- CART-1605: A.generalize of keyed tables where a member INSERTS a field anywhere but the end (or reorders) returned a
-- template that refused that member — table_lgg aligned by key, but a `table` is matched by POSITION. An lgg must
-- match, and rebuild from its recorded values, every member it generalizes (CART-0888's round trip).
local A = assert(require('cartograph.algebra').load())
local L, node = A.lit, A.node
local function t(...)
    local ks = {}
    for i, s in ipairs({ ... }) do ks[i] = node('pair', L('str:' .. s), node('fn')) end
    return node('table', unpack(ks))
end
local function chars(s) local o = {} for c in s:gmatch('.') do o[#o + 1] = c end return o end

local function roundtrip(members)
    local g = A.generalize(members)
    local env = g.env or {}; env.self = g.template
    for i, m in ipairs(members) do
        local r = A.match(g.template, m, env)
        ok(r.ok, ('member %d does not match %s: %s'):format(i, A.show(g.template.body), r.refusal and r.refusal.why or '?'))
        local back = A.instantiate(g.template, g.values[i], env)
        ok(back.ok and A.eq(back.term, m), ('member %d is not rebuilt from its values by %s'):format(i, A.show(g.template.body)))
    end
    return g
end

test('generalize: a keyed-table lgg matches and rebuilds every member, wherever a field is inserted (CART-1605)', function ()
    for _, case in ipairs({ { 'abc', 'axbc' }, { 'ac', 'abc' }, { 'ab', 'xab' }, { 'ab', 'abx' }, { 'axbc', 'abc' },
        { 'ab', 'ba' }, { 'abc', 'axbc', 'abyc' } }) do
        local ms = {}
        for i, s in ipairs(case) do ms[i] = t(unpack(chars(s))) end
        roundtrip(ms)
    end
end)

test('generalize: where every member begins with the common keys in one order, the key-aligned template stays (CART-1605)', function ()
    -- (the shape table_lgg was always sound on: its columns, not a hedge over the whole table)
    local g = roundtrip({ t('a', 'b'), t('a', 'b', 'x') })
    eq('(table (pair "str:a" (fn)) (pair "str:b" (fn)) ?h1...)', A.show(g.template.body))
    -- (and where a common field's VALUE differs, the key-aligned column is the sharper answer: `a` stays a pair)
    local function pr(k, v) return node('pair', L(k), L(v)) end
    local g2 = roundtrip({ node('table', pr('a', 1), pr('b', 2), pr('c', 3)), node('table', pr('a', 9), pr('b', 2)) })
    eq('(table (pair "a" ?h1) (pair "b" 2) ?h2...)', A.show(g2.template.body))
    -- (the keyed path's own mark: the trailing hedge is the FIELDS the members do not share — the sequence path would
    -- call it an arity run)
    eq('fields', g2.notes and g2.notes.h2 and g2.notes.h2.why)
end)

-- CART-2377: join's table_join had the same shape — common keys in T1's order + one trailing hedge — and refused its
-- own second input on an insertion anywhere but the end, or a reorder. Gated by the same rule (A.keyed_positional).
test('join: the join of two keyed tables matches both sides, wherever a field is inserted (CART-2377)', function ()
    for _, case in ipairs({ { 'abc', 'axbc' }, { 'ab', 'xab' }, { 'ab', 'abx' }, { 'ab', 'ba' }, { 'axbc', 'abc' } }) do
        local a, b = t(unpack(chars(case[1]))), t(unpack(chars(case[2])))
        local r = A.join(A.template(a, {}), A.template(b, {}))
        local env = { defs = {} }
        ok(A.match(r.template, a, env).ok, case[1] .. ' / ' .. case[2] .. ': the left side, ' .. A.show(r.template.body))
        ok(A.match(r.template, b, env).ok, case[1] .. ' / ' .. case[2] .. ': the right side, ' .. A.show(r.template.body))
    end
    -- (where it is sound the key-aligned join stays: a common field's differing value is a column, not a hedge)
    local function pr(k, v) return node('pair', L(k), L(v)) end
    local r = A.join(A.template(node('table', pr('a', 1), pr('b', 2)), {}), A.template(node('table', pr('a', 9), pr('b', 2), pr('c', 3)), {}))
    eq('(table (pair "a" ?j1) (pair "b" 2) ?j2...)', A.show(r.template.body))
end)
