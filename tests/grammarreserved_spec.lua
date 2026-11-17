-- CART-1016, built to the user's ruling (2026-11-17): "build only the fallback form for unknown versions". A language
-- with no per-version reserved-word facts (all but Lua, CART-1012) has an unknown version; the parses guard then reads the
-- GRAMMAR's keyword tokens and marks the result APPROXIMATE. It is a no-claim, never a FAIL: the version ruling stands.

local G = require 'cartograph.planguards'

local function rows(before, after)
    return G.GUARDS.parses(nil, {}, before, after)
end

test('grammar reserved: the keyword set is the grammar\'s own word-shaped tokens; scheme has none (CART-1016)', function ()
    if not parser_available('python') then skip 'no python parser' end
    local py = G.grammar_keywords('python')
    ok(py and py['match'] and py['while'] and py['def'], 'python: match / while / def')
    eq(nil, py['_'], 'the wildcard is dropped')
    if parser_available('scheme') then eq(nil, G.grammar_keywords('scheme'), 'scheme: no keywords at all') end
end)

test('grammar reserved: an INTRODUCED keyword-spelled name is an approximate no-claim, never a FAIL (CART-1016)', function ()
    if not parser_available('python') then skip 'no python parser' end
    local r = rows({ ['a.py'] = 'def f(x):\n    s = "match"\n    return x\n' },
                   { ['a.py'] = 'def f(match):\n    s = "match"\n    return match\n' })
    eq(1, #r)
    eq(G.NO_CLAIM, r[1].verdict, vim.inspect(r))
    eq(true, r[1].approximate)
    ok(r[1].why:find('`match`', 1, true) and r[1].why:find('APPROXIMATE', 1, true), r[1].why)
    -- an edit that introduces none: a pass (the string's word was there before and is no name)
    local p = rows({ ['a.py'] = 'def f(x):\n    return x\n' }, { ['a.py'] = 'def f(y):\n    s = "match"\n    return y\n' })
    eq(G.PASS, p[1].verdict, vim.inspect(p))
    -- one that was there before is not the edit's: a pass
    local q = rows({ ['a.py'] = 'def f(match):\n    return match\n' }, { ['a.py'] = 'def f(match):\n    return match + 1\n' })
    eq(G.PASS, q[1].verdict, vim.inspect(q))
end)

test('grammar reserved: Lua keeps its distilled per-version path, never the grammar fallback (CART-1012 stands)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local r = rows({ ['a.lua'] = 'local x = 1\nreturn x\n' }, { ['a.lua'] = 'local goto = 1\nreturn goto\n' })
    eq(G.NO_CLAIM, r[1].verdict, vim.inspect(r))
    eq(nil, r[1].approximate, 'the version-dependent distilled words, not the grammar list')
end)
