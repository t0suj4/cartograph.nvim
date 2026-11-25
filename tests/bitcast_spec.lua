-- CART-1588: cartograph.bitcast reinterprets a number's bits through a UNION. The hazard it replaces: a `double[1]`
-- buffer read back through `ffi.cast('uint64_t *', …)` is two TYPES to LuaJIT's alias analysis, which "implements (very)
-- strict aliasing rules. Different types do NOT alias" (lj_opt_mem.c aa_xref) — so a trace that cannot prove the two
-- pointers share a base reuses the earlier load across the store. The harness: a comparison of two values' bits that
-- becomes a ROOT trace recorded on an EQUAL pair (its caller interpreted), then asked about pairs that differ.

local ffi = require 'ffi'
local BC = require 'cartograph.bitcast'

-- (a FRESH chunk per call: LuaJIT counts hotness and keeps traces per PROTOTYPE, so a shared `same` would run the
-- trace recorded for the previous `bits` instead of recording its own)
local HARNESS = [[
local bits = ...
local function same(a, b) return bits(a.v) == bits(b.v) end
local function driver(pairs_)
    local n = 0
    for _, p in ipairs(pairs_) do if same({ v = p[1] }, { v = p[2] }) then n = n + 1 end end
    return n
end
jit.off(driver) -- (the caller interpreted: `same` goes hot on its own and is recorded as a root trace)
local eqs = {}
for i = 1, 300 do eqs[i] = { 1.5, 1.5 } end
driver(eqs)
return driver({ { 0.0, -0.0 }, { 1.5, -1.5 }, { 1.5, 2.5 }, { 1 / 0, -1 / 0 } })
]]
-- (each try from FLUSHED traces, and several tries: in a full-suite worker the traces and hot counters other specs left
-- can keep the harness from recording its own root trace — the control once did not reproduce there and the test
-- skipped, CART-2315. -> the count per round)
local ROUNDS = 5
local function hot_equal_then_differ(bits)
    local out = {}
    for i = 1, ROUNDS do
        if jit and jit.flush then jit.flush() end
        out[i] = assert(load(HARNESS, '=bitcast-harness'))(bits)
    end
    return out
end
local function max(l) local m = 0; for _, x in ipairs(l) do if x > m then m = x end end; return m end

test('bitcast: round trips — a double\'s bits and back, a float\'s, the signed zeros apart (CART-1588)', function ()
    eq(0ULL, BC.f64_bits(0.0))
    eq(0x8000000000000000ULL, BC.f64_bits(-0.0))
    eq(0x3ff8000000000000ULL, BC.f64_bits(1.5))
    eq(-1.5, BC.bits_f64(0xbff8000000000000ULL))
    eq(-math.huge, 1 / BC.bits_f64(BC.f64_bits(-0.0)), 'the sign of zero survives the round trip')
    eq(0x3fc00000, BC.f32_bits(1.5))
    eq(-2.5, BC.bits_f32(0xc0200000))
    eq(0.25, BC.bits_f64(BC.f64_bits(0.25)))
end)

test('bitcast: a comparison of bits that went hot on EQUAL values still tells different values apart (CART-1588)', function ()
    if not jit or not jit.status() then skip 'the JIT is off: no trace to record' end
    eq(0, max(hot_equal_then_differ(BC.f64_bits)), 'f64_bits, every round')
    eq(0, max(hot_equal_then_differ(function (x) return BC.f32_bits(x) end)), 'f32_bits, every round')
    -- the CONTROL: the pointer-cast pun the helper replaced, its buffers reached through a table (no constant base).
    -- It must reproduce here, or the check above proves nothing on this LuaJIT build.
    local B = { d = ffi.new('double[1]') }; B.u = ffi.cast('uint64_t *', B.d)
    local bad = max(hot_equal_then_differ(function (x) local d, u = B.d, B.u; d[0] = x; return u[0] end))
    if bad == 0 then skip 'this LuaJIT build does not reproduce the pointer-cast hazard: the check above is vacuous here' end
    eq(4, bad, 'the old idiom reports every differing pair equal in some round — the CART-1588 mechanism')
end)
