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
