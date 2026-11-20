-- cartograph.tracerows and its tactics (CART-2203 / 2204 / 2186): ordered observation files — the loop research's
-- MISC instruction traces — read as terms, deduplicated, compared in lockstep, classified by a case map.
local T = require 'cartograph.tracerows'
local tb = require 'cartograph.toolbelt'

local function file(text)
    local p = vim.fn.tempname()
    local fd = assert(io.open(p, 'w')); fd:write(text); fd:close()
    return p
end
local function run_examples(name)
    local e, why = tb.load(name)
    ok(e, 'the tactic loads: ' .. tostring(why))
    for _, ex in ipairs(e.examples) do
        local okx, w = tb.example(e, ex)
        ok(okx, name .. ' — ' .. ex.name .. ': ' .. tostring(w))
    end
end

test('tracerows: a MISC row is a term — x/z digits a value as printed, CRASH an attribute, the anchor found mid-line (CART-2203)', function ()
    local spec = T.format('misc')
    local r = T.parse_line(spec, 'uart>CRASH PC: 0012 : 0100 -( 00Xz )-> 0008 ACCU: 0110 ')
    eq({ pc = 0x12, src = 0x100, val = '00Xz', dst = 8, accu = 0x110, attrs = { crash = true } }, r)
    -- emulator uppercase and HDL lowercase read alike
    eq(T.parse_line(spec, 'PC: 00AB : 0100 -( 0110 )-> 0008 ACCU: 0110').pc, T.parse_line(spec, 'PC: 00ab : 0100 -( 0110 )-> 0008 ACCU: 0110').pc)
    -- a half row (cut by $finish) is unparsed, a line without the anchor is other
    local row, half = T.parse_line(spec, 'PC: 0016 : 01')
    eq(nil, row); eq(true, half)
    local row2, half2 = T.parse_line(spec, '$finish called at 100')
    eq(nil, row2); eq(false, half2)
    -- a crash row's stale val never keys and never reaches the record
    eq('0012 0100 CRASH 0008 0110', T.key(spec, r))
    eq({ pc = 0x12, src = 0x100, dst = 8, accu = 0x110, crash = true }, T.record(spec, r))
    eq(nil, T.format('nope'))
    eq(nil, T.format({ pattern = 'x' }), 'a declared format needs fields')
end)

test('tracerows: distinct tuples per group, counted against every row read (CART-2203)', function ()
    local p = file(table.concat({
        'PC: 0010 : 0100 -( 0110 )-> 0008 ACCU: 0110',
        'PC: 0010 : 0100 -( 0110 )-> 0008 ACCU: 0110',
        'PC: 0012 : 0100 -( 0111 )-> 0008 ACCU: 0111',
        'PC: 0014 : 0008 -( 0001 )-> 0100 ACCU: 0001',
    }, '\n') .. '\n')
    local d = T.distinct(p, T.format('misc'), nil, { 'src', 'dst' })
    os.remove(p)
    eq(4, d.rows); eq(3, d.distinct); eq({ '0100 0008', '0008 0100' }, d.order)
    eq(2, d.groups['0100 0008'].tuples[1].n, 'the duplicate collapses, counted')
    eq(1, d.groups['0100 0008'].tuples[1].first)
    -- projecting on fewer fields collapses more
    local p2 = file('PC: 0010 : 0100 -( 0110 )-> 0008 ACCU: 0110\nPC: 0012 : 0100 -( 0111 )-> 0008 ACCU: 0111\n')
    eq(1, T.distinct(p2, T.format('misc'), { 'src', 'dst' }).distinct)
    os.remove(p2)
end)

test('tracerows: the trace-rows tactic examples hold (CART-2203)', function ()
    run_examples('trace-rows')
end)

test('tracerows: pair_class — a stale field never compares, a one-sided attribute is its own field, an ended stream is only-a/b (CART-2204)', function ()
    local spec = T.format('misc')
    local a = T.parse_line(spec, 'CRASH PC: 0012 : 0100 -( 0111 )-> 0008 ACCU: 0110')
    local b = T.parse_line(spec, 'CRASH PC: 0012 : 0100 -( 0999 )-> 0008 ACCU: 0110')
    eq('equal', T.pair_class(spec, a, b), 'both crashed: val is stale on both sides')
    local c = T.parse_line(spec, 'PC: 0012 : 0100 -( 0999 )-> 0008 ACCU: 0111')
    eq('differs:+crash,accu', T.pair_class(spec, a, c), 'stale on one side still skips val')
    eq('differs:accu', T.pair_class(spec, T.parse_line(spec, 'PC: 0012 : 0100 -( 0999 )-> 0008 ACCU: 0110'), c))
    eq('equal', T.pair_class(spec, b, a, { 'pc', 'src' }), 'a projection compares only its fields')
    eq('differs:+crash', T.pair_class(spec, a, c, { 'pc', 'src' }), 'an attribute is observed under any projection')
    eq('only-a', T.pair_class(spec, a, nil)); eq('only-b', T.pair_class(spec, nil, a))
    eq('CRASH pc=0012 src=0100 val=0111 dst=0008 accu=0110', T.text(spec, a))
end)

test('tracerows: lockstep keeps the context ring and counts classes after the first divergence (CART-2204)', function ()
    local rows = {}
    for i = 1, 10 do rows[i] = ('PC: %04x : 0100 -( 0110 )-> 0008 ACCU: 0110'):format(i) end
    local pa = file(table.concat(rows, '\n') .. '\n')
    rows[8] = 'PC: 0008 : 0100 -( 0110 )-> 0008 ACCU: 0fff'
    rows[9] = 'PC: 0009 : 0100 -( 0110 )-> 0008 ACCU: 0fff'
    local pb = file(table.concat(rows, '\n') .. '\n')
    local seen = 0
    local r = T.lockstep(pa, pb, T.format('misc'), { context = 3, on_row = function () seen = seen + 1 end })
    os.remove(pa); os.remove(pb)
    eq(8, r.first.i); eq('differs:accu', r.first.class)
    eq(3, #r.first.before); eq('pc=0007 src=0100 val=0110 dst=0008 accu=0110', r.first.before[3])
    eq({ equal = 8, ['differs:accu'] = 2 }, r.classes)
    eq({ equal = 1, ['differs:accu'] = 1 }, r.after, 'rows after the first divergence, the first itself excluded')
    eq(10, seen)
end)

test('tracerows: the trace-lockstep tactic examples hold (CART-2204)', function ()
    run_examples('trace-lockstep')
end)

test('tracerows: the trace-lockstep claim refuses a value whose pairs do not cover the longer stream (CART-2204)', function ()
    local e = tb.load('trace-lockstep')
    local held = e.claim({ compared = 3, counted = 3, classes = {}, a = { rows = 3 }, b = { rows = 4 } })
    eq(false, held, 'a dropped tail row is not a lockstep')
    eq(false, (e.claim({ compared = 4, counted = 3, classes = {}, a = { rows = 4 }, b = { rows = 4 } })), 'classes miss a pair')
    eq(true, (e.claim({ compared = 4, counted = 4, classes = {}, a = { rows = 4 }, b = { rows = 2 } })))
end)
