-- CART-1606: a hedge hole claimed as a repetition whose UNIT claims a repetition of its own referred to a definition
-- that existed only in the throwaway env the unit was generalized in — `@u.1.elem`, unresolved — so the template
-- refused its own members. And the inner holes were not namespaced (the repetition memo ignored the name prefix):
-- sibling units both said `?u.1`. Now the inner definitions travel with the claim, under the claimed hole's name.
local A = assert(require('cartograph.algebra').load())
local L, node = A.lit, A.node
local function r(...) local ks = {} for i, s in ipairs({ ... }) do ks[i] = L('str:' .. s) end return node('r', unpack(ks)) end
local function q(n) local ks = {} for i = 1, n do ks[i] = node('fn') end return node('q', unpack(ks)) end

local function covers(P, need)
    local g = A.generalize(P, { need = need })
    local env = g.env; env.self = g.template
    for i, x in ipairs(P) do
        local m = A.match(g.template, x, env)
        ok(m.ok, ('need=%d member %d refused by %s: %s'):format(need, i, A.show(g.template.body), m.refusal and m.refusal.why or '?'))
        local b = A.instantiate(g.template, g.values[i], env)
        ok(b.ok and A.eq(b.term, x), ('need=%d member %d is not rebuilt from its values'):format(need, i))
    end
    return g
end

test('generalize: a claimed unit\'s own repetition is defined where the template is used (CART-1606)', function ()
    local P = { node('s', r('a')), node('s', r('a', 'b'), r('a', 'b', 'c')),
        node('s', r('a'), r('a', 'b'), r('a', 'b', 'c'), r('a', 'b', 'c', 'd')) }
    for _, need in ipairs({ 2, 3 }) do
        local g = covers(P, need)
        ok(g.env.defs['h1.1.elem'], 'the inner unit is defined, under the claimed hole\'s name')
        eq(nil, g.env.defs['u.1.elem'], 'no un-namespaced inner name')
    end
end)

test('generalize: sibling claimed units keep their inner definitions apart (CART-1606)', function ()
    local function g1(...) return node('g1', ...) end
    local P = {
        node('s', g1(r('a')), node('g2', q(1))),
        node('s', g1(r('a'), r('a', 'b')), node('g2', q(1), q(2))),
        node('s', g1(r('a'), r('a', 'b'), r('a', 'b', 'c')), node('g2', q(1), q(2), q(3))),
        node('s', g1(r('a'), r('a', 'b'), r('a', 'b', 'c'), r('a', 'b', 'c', 'd')), node('g2', q(1), q(2), q(3), q(4))) }
    local g = covers(P, 2)
    local d = g.env.defs
    ok(d['h1.1.elem'] and d['h2.1.elem'], 'each unit\'s inner repetition is its own name')
    ok(not A.eq(d['h1.1.elem'].body, d['h2.1.elem'].body), 'and they are different definitions')
end)

test('generalize: an inner name already defined DIFFERENTLY (one env, two generalizes) makes no claim (CART-1606)', function ()
    -- (both runs name their first hedge h1: the second's inner unit h1.1.elem would sit under the first's definition
    -- and the template would cover the first run's shape, not its own members)
    local E = { defs = {} }
    local P1 = { node('s', r('a')), node('s', r('a', 'b'), r('a', 'b', 'c')),
        node('s', r('a'), r('a', 'b'), r('a', 'b', 'c'), r('a', 'b', 'c', 'd')) }
    A.generalize(P1, { need = 2, env = E })
    local P2 = { node('s', q(1)), node('s', q(1), q(2)), node('s', q(1), q(2), q(3), q(4)) }
    local g = A.generalize(P2, { need = 2, env = E })
    local env = g.env; env.self = g.template
    for i, x in ipairs(P2) do
        local m = A.match(g.template, x, env)
        ok(m.ok, ('member %d refused by %s: %s'):format(i, A.show(g.template.body), m.refusal and m.refusal.why or '?'))
    end
end)
