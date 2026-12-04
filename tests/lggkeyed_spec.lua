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
