-- cartograph.bitcast — a number's BITS and back, safe under LuaJIT's JIT (CART-1588).
--
-- ★ NEVER PUN THROUGH A POINTER CAST. The idiom `local d = ffi.new('double[1]'); local u = ffi.cast('uint64_t *', d)`
-- — store `d[0] = x`, load `u[0]` — is what LuaJIT's alias analysis forbids: "This implements (very) strict aliasing
-- rules. Different types do NOT alias ... Type punning through unions is allowed (but forces a reload)" (lj_opt_mem.c,
-- aa_xref). When a trace cannot prove the two pointers share a base (the buffer reached through a table, an upvalue the
-- trace did not constify), the uint64 load after a double store is NOT reloaded: the trace reuses the previous load.
-- `bits(a) == bits(b)` recorded on an EQUAL pair then answers "equal" for every pair after it — cinterp joined +0 and
-- -0 into +0 in a full suite once another spec had made that comparison hot (the CART-1588 flake, 6 dumps).
--
-- Through a UNION both accesses are fields of ONE cdata — the same base, the same offset — so aa_xref answers MAY and
-- the trace reloads. Every reinterpretation in the tree goes through here.

local ffi = require 'ffi'
local M = {}

local P64 = ffi.new('union { double d; uint64_t u; int64_t i; }')
local P32 = ffi.new('union { float f; uint32_t u; }')

--- a double's 64 bits, as a uint64_t cdata
function M.f64_bits(x) P64.d = x; return P64.u end
--- the double whose bits are `u` (a uint64_t / int64_t cdata or a Lua number); a NaN comes back as LuaJIT loads it
function M.bits_f64(u) P64.u = u; return P64.d end
--- a float's 32 bits, as a Lua number
function M.f32_bits(x) P32.f = x; return P32.u end
--- the float (widened to a Lua number) whose bits are `u`
function M.bits_f32(u) P32.u = u; return P32.f end

return M
