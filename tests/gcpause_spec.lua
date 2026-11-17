-- CART-2134: an extraction and a solve run the collector at a pause of 110 (LuaJIT never returns its arena, so a
-- batch phase's garbage peak becomes the process's floor) — SCOPED: the caller's pause comes back on return and on
-- error, because inside the editor the pause is the whole process's. opts.gcpause = false keeps the caller's.

local ts = require 'cartograph.providers.treesitter'

local function pause_now() local p = collectgarbage('setpause', 200); collectgarbage('setpause', p); return p end

test('gc pause: extract and solve run at 110 and give the caller its pause back (CART-2134)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    local fd = assert(io.open(root .. '/m.lua', 'w')); fd:write('local M = {}\nfunction M.f(x) return x end\nreturn M\n'); fd:close()
    collectgarbage('setpause', 173)
    local seen
    local raw = ts._extract_raw
    ts._extract_raw = function (...) seen = pause_now(); return raw(...) end
    local okx, data = pcall(ts.extract, root)
    ts._extract_raw = raw
    assert(okx, data)
    eq(110, seen, 'extraction runs at 110')
    eq(173, pause_now(), 'and the caller\'s pause comes back')
    -- an error inside still restores it
    ts._extract_raw = function () error('boom') end
    local oke = pcall(ts.extract, root)
    ts._extract_raw = raw
    eq(false, oke); eq(173, pause_now(), 'restored on error')
    -- gcpause = false: the caller's own pause stays in force during the run
    ts._extract_raw = function (...) seen = pause_now(); return raw(...) end
    pcall(ts.extract, root, { gcpause = false })
    ts._extract_raw = raw
    eq(173, seen)
    -- the solve
    local store = require 'cartograph.store'
    data.root = root; store.ingest(data)
    require('cartograph.flowtype').solve(store, { ctx = false })
    eq(173, pause_now(), 'the solve gives it back too')
    collectgarbage('setpause', 200)
    vim.fn.delete(root, 'rf')
end)
