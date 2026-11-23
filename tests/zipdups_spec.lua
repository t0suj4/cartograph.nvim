-- CART-2296: two central-directory records naming ONE path. Zip allows it, readers disagree about which copy the path
-- means, and our reader kept the last in `byname` without a word. It is now REPORTED — zip.open's `dups`, the stack's
-- `anomalies`, the roster's packages and audit — and the behaviour is stated: a read serves the LAST copy, a listing
-- names the path once.

local transport = require 'cartograph.transport'
local zip = require 'cartograph.zip'

local function w(path, text)
    vim.fn.mkdir(vim.fs.dirname(path), 'p')
    local fd = assert(io.open(path, 'w')); fd:write(text); fd:close()
end

-- a mods dir holding Dup_1.0.0.zip whose lib.lua appears TWICE: zipped as lib.lua + lix.lua (same length), then
-- renamed in place in every header — the CRCs cover the data, not the name, so both copies stay valid
local function fixture()
    local d = vim.fn.tempname()
    w(d .. '/build/Dup_1.0.0/info.json', '{"name":"Dup","version":"1.0.0"}')
    w(d .. '/build/Dup_1.0.0/control.lua', 'return 0\n')
    w(d .. '/build/Dup_1.0.0/lib.lua', 'return "first"\n')
    w(d .. '/build/Dup_1.0.0/lix.lua', 'return "second"\n')
    vim.fn.mkdir(d .. '/mods', 'p')
    vim.fn.system({ 'sh', '-c', ('cd %q/build && zip -q -X %q/mods/Dup_1.0.0.zip Dup_1.0.0/info.json'
        .. ' Dup_1.0.0/control.lua Dup_1.0.0/lib.lua Dup_1.0.0/lix.lua'):format(d, d) })
    local path = d .. '/mods/Dup_1.0.0.zip'
    local fd = assert(io.open(path, 'rb')); local bytes = fd:read('a'); fd:close()
    local patched, n = bytes:gsub('Dup_1%.0%.0/lix%.lua', 'Dup_1.0.0/lib.lua')
    assert(n == 2, 'renamed in the local header and the central directory: ' .. n)
    fd = assert(io.open(path, 'wb')); fd:write(patched); fd:close()
    return d, path
end

local function needs_zip()
    if vim.fn.executable('zip') ~= 1 then skip 'no zip CLI' end
    if not zip.available() then skip 'no zlib' end
end

test('a duplicate entry name is reported with its copies; a read serves the LAST, a listing names it once (CART-2296)', function ()
    needs_zip()
    local d, path = fixture()
    local z = assert(zip.open(nil, path, assert(io.open(path, 'rb')):read('a')))
    eq(1, #z.dups, vim.inspect(z.dups))
    eq('Dup_1.0.0/lib.lua', z.dups[1].name)
    eq(2, #z.dups[1].copies)
    ok(z.dups[1].copies[1].offset < z.dups[1].copies[2].offset, 'the copies in directory order')
    eq('return "second"\n', zip.read(z, 'Dup_1.0.0/lib.lua'), 'a read serves the LAST copy')
    local S = transport.build({ { kind = 'zip' }, { kind = 'disk' } })
    local listed = {}
    for name in S.dir(path .. '::Dup_1.0.0') do listed[#listed + 1] = name end
    table.sort(listed)
    eq({ 'control.lua', 'info.json', 'lib.lua' }, listed, 'listed once')
    local an = assert(S.anomalies(path .. '::'))
    eq(1, #an); eq('duplicate-entry', an[1].kind); eq('Dup_1.0.0/lib.lua', an[1].entry); eq(2, #an[1].copies)
    eq(nil, (S.anomalies(d .. '/mods')), 'a directory keeps no anomalies: UNAVAILABLE, not an empty claim')
    vim.fn.delete(d, 'rf')
end)

test('the roster carries an archive\'s duplicates and its audit reports them (CART-2296)', function ()
    needs_zip()
    local d = fixture()
    local r = assert(require('cartograph.spec.ecosystem').roster('lua-factorio', { dir = d .. '/mods' }))
    eq(1, #r.packages)
    eq('Dup_1.0.0/lib.lua', r.packages[1].anomalies[1].entry)
    local A = assert(require('cartograph.roster').audit('lua-factorio', { dir = d .. '/mods' }))
    eq({ { package = 'Dup', archive = 'Dup_1.0.0.zip', kind = 'duplicate-entry', entry = 'Dup_1.0.0/lib.lua', copies = 2 } },
        A.anomalies)
    local text = table.concat(require('cartograph.roster').report('lua-factorio', { dir = d .. '/mods' }), '\n')
    ok(text:find('1 duplicate entry name(s) — a read serves the LAST copy', 1, true), text)
    ok(text:find('Dup_1.0.0/lib.lua  x2', 1, true), text)
    vim.fn.delete(d, 'rf')
end)
