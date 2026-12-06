-- CART-1127: cartograph.inflect executes ActiveSupport's distilled :en singular rules (spec/inflect_en.lua). The
-- acceptance test is a ROW DIFF against the real inflector: tests/fixtures/inflect_oracle.lua holds what
-- ActiveSupport::Inflector.singularize answered for every word of its own test table and every has_many / habtm name
-- of discourse app/models (tools/inflectdistill.lua froze them, so this needs no ruby).
local I = require 'cartograph.inflect'

test('inflect: singularize agrees with the real ActiveSupport inflector on every oracle row (CART-1127)', function ()
    local O = dofile(vim.fn.fnamemodify('tests/fixtures/inflect_oracle.lua', ':p'))
    ok(#O.rows > 300, 'the oracle has its rows: ' .. #O.rows)
    eq(require('cartograph.spec.inflect_en').source.rev, O.rev, 'the rows and the rules come from one rails revision')
    local bad = {}
    for _, r in ipairs(O.rows) do
        local got, why = I.singularize(r[1])
        if got ~= r[2] then bad[#bad + 1] = ('%s: ruby %s, ours %s%s'):format(r[1], r[2], tostring(got), why and (' (' .. why .. ')') or '') end
    end
    eq(0, #bad, table.concat(bad, '\n'))
end)

test('inflect: the regex subset expands to Lua patterns with Ruby group numbers; anything else refuses (CART-1127)', function ()
    local e = I.expand('(x|ch)es$')
    eq({ '(x)es$', '(ch)es$' }, vim.tbl_map(function (x) return x.pat end, e))
    e = I.expand('(bus)(es)?$')
    eq({ '(bus)(es)$', '(bus)$' }, vim.tbl_map(function (x) return x.pat end, e), 'an optional group: with, then without (greedy)')
    eq({ 1, 2 }, e[1].caps); eq({ 1 }, e[2].caps)
    e = I.expand('((a)naly|(b)a)(sis)$')
    eq({ 1, 2, 4 }, e[1].caps, 'nested groups keep their Ruby numbers'); eq({ 1, 3, 4 }, e[2].caps)
    eq(nil, (I.expand('(?:a)s$')), 'a (?…) construct refuses')
    eq(nil, (I.expand('a+s$')), 'a quantified literal refuses')
    eq(nil, (I.expand('\\bs$')), 'an escape refuses')
    eq(nil, (I.singularize('Posts')), 'an uppercase word refuses rather than half-matching /i rules')
end)

test('inflect: leftmost match, earliest alternative; an uncountable needs a word boundary before it (CART-1127)', function ()
    eq('status', I.singularize('statuses'))
    eq('address', I.singularize('addresses'))
    eq('sheep', I.singularize('sheep'))
    eq('black_sheep', I.singularize('black_sheep'), '`_` is a word character, so no boundary: the rules run and leave it')
    eq('blue_jean', I.singularize('blue_jeans'), 'no boundary before `jeans`: countable')
    eq('person', I.singularize('people'))
    eq('', I.singularize(''))
end)

test('inflect: one rule is Ruby `sub!` — leftmost start, earliest alternative at a tie, a group that took no part is empty (CART-1127)', function ()
    -- (expected values are what ruby printed for the same String#sub; the default rules never reach these branches)
    eq('<ab>', I._sub('(b|ab)c$', '<\\1>', 'abc'), 'the LEFTMOST match, not the first alternative that matches somewhere')
    eq('a-bc', I._sub('(a|ab)(c|bc)$', '\\1-\\2', 'abc'), 'two matches at one start: the earlier alternative')
    eq('bus[]', I._sub('(bus)(es)?$', '\\1[\\2]', 'bus'), 'an optional group that did not match is empty')
    eq(nil, I._sub('(x)es$', '\\1', 'bus'), 'no match: nil, as sub! returns nil')
end)
