-- CART-2125: three files used LuaJIT's 64-bit literal suffix (`0x...ULL` / `U`), which PUC Lua 5.4 does not parse, so
-- the whole file was rejected (cinterp.lua, irinterp.lua, luajs/libdiff.lua). The constants are built from 32-bit
-- halves; the values are the same uint64 cdata. The fence: every lua/ file parses under 5.4 (CART-2042's host).

local function literal(text) return assert(loadstring('return ' .. text))() end -- (LuaJIT reads the suffix; 5.4 never sees it)

test('puc 5.4: every lua/ file parses under luac5.4 (CART-2125)', function ()
    if vim.fn.executable('luac5.4') ~= 1 then skip 'no luac5.4' end
    -- (the tree's files, not git's index: the suite also runs in copies with no repository — mutation-check's ground)
    local files = vim.fn.glob('lua/**/*.lua', false, true)
    ok(#files > 400, 'the lua/ files: ' .. #files)
    local bad = {}
    for _, f in ipairs(files) do
        local r = vim.system({ 'luac5.4', '-p', f }, { text = true }):wait()
        if r.code ~= 0 then bad[#bad + 1] = vim.trim(r.stderr or f) end
    end
    eq({}, bad, 'files PUC Lua 5.4 rejects')
end)

test('puc 5.4: the 64-bit constants built from halves equal the literals they replace (CART-2125)', function ()
    local ii = require 'cartograph.irinterp'
    eq(literal('0xFFFFFFFFFFFFFFFFULL'), ii.int(-1, 64).v, 'irinterp ONES: the 64-bit mask')
    local ci = require 'cartograph.cinterp'
    local max, past = ci._literal('0x7fffffffffffffff'), ci._literal('0x8000000000000000')
    eq(false, max.u, 'cinterp: LONG_MAX itself stays signed (the U64_I64MAX boundary)')
    eq(true, past.u, 'cinterp: one past LONG_MAX is unsigned (C 6.4.4.1)')
    local ld = require 'cartograph.luajs.libdiff'
    -- (the generator's sequence under its default seed, against the same xorshift64* written with the literals)
    local r = ld.rng()
    local x = literal('0x9E3779B97F4A7C15ULL')
    for _ = 1, 3 do
        x = bit.bxor(x, bit.rshift(x, 12)); x = bit.bxor(x, bit.lshift(x, 25)); x = bit.bxor(x, bit.rshift(x, 27))
        eq(tonumber(bit.rshift(x * literal('0x2545F4914F6CDD1DULL'), 11)) / 2 ^ 53, r.next(), 'the default-seed sequence')
    end
    -- (from_bits: a NaN pattern stays NaN, a normal pattern its double — the masks 0x7ff0…, 0x000f…, 0x8000…)
    local fb = ld._from_bits
    ok(fb, 'libdiff exposes from_bits')
    local nan = fb(literal('0x7ff8000000000000ULL'))
    ok(nan ~= nan, 'a NaN bit pattern reads NaN')
    eq(1.0, fb(literal('0x3ff0000000000000ULL')), 'the bits of 1.0')
    eq(1.7976931348623157e308, fb(literal('0x7fefffffffffffffULL')), 'DBL_MAX: the largest exponent below the NaN one')
    eq(math.huge, fb(literal('0x7ff0000000000000ULL')), 'infinity: the NaN exponent with no mantissa')
end)
