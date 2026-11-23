-- cartograph.util: the small shared helpers extracted from byte-identical local
-- copies — defaults (brush/textplates opts merge). (file_reader, the django/symfony source reader, became
-- source.line_reader — it reads through the graph's transport: CART-2277, tests/linereader_spec.lua.)

local util = require 'cartograph.util'

test('util.defaults: opts override the base, base is not mutated', function ()
    local base = { a = 1, b = 2, c = 3 }
    local o = util.defaults(base, { b = 20, d = 40 })
    eq(1, o.a, 'untouched key kept')
    eq(20, o.b, 'opts win over base')
    eq(3, o.c, 'other base key kept')
    eq(40, o.d, 'opts-only key added')
    eq(2, base.b, 'the base table is not mutated')
    ok(o ~= base, 'a fresh table is returned')
end)

test('util.defaults: nil opts yields a shallow copy of the base', function ()
    local base = { a = 1, b = 2 }
    local o = util.defaults(base, nil)
    eq(1, o.a); eq(2, o.b)
    ok(o ~= base, 'still a fresh table')
end)
