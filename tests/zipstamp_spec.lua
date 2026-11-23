-- CART-2298: the zip transport stamped ANY name inside an archive — `<archive stamp>|<entry>` without looking the entry
-- up — so a missing entry read as present (read() said absent), and shapes' has() found every marker inside a zip: a
-- probe of flib's archive matched 16 shapes (rails, django, rust, go…). The central directory now decides.

local transport = require 'cartograph.transport'

local function w(path, text)
    vim.fn.mkdir(vim.fs.dirname(path), 'p')
    local fd = assert(io.open(path, 'w')); fd:write(text); fd:close()
end

local function needs_zip()
    if vim.fn.executable('zip') ~= 1 then skip 'no zip CLI' end
    if not require('cartograph.zip').available() then skip 'no zlib' end
end

-- a zipped Factorio mod, built WITHOUT directory entries (-D): its directories exist only as entry-name prefixes
local function fixture()
    local d = vim.fn.tempname()
    w(d .. '/build/Mod_1.0.0/info.json', '{"name":"Mod","version":"1.0.0"}')
    w(d .. '/build/Mod_1.0.0/control.lua', 'return 0\n')
    w(d .. '/build/Mod_1.0.0/script/deep/util.lua', 'return 1\n')
    vim.fn.mkdir(d .. '/mods', 'p')
    vim.fn.system({ 'sh', '-c', ('cd %q/build && zip -q -r -D -X %q/mods/Mod_1.0.0.zip Mod_1.0.0'):format(d, d) })
    return d, d .. '/mods/Mod_1.0.0.zip'
end

test('a zip stamps only what it holds: an entry or an implied directory present, anything else ABSENT (CART-2298)', function ()
    needs_zip()
    local d, path = fixture()
    local S = transport.build({ { kind = 'zip' }, { kind = 'disk' } })
    local k = path .. '::Mod_1.0.0'
    ok(S.stamp(k .. '/info.json'), 'an entry')
    ok(S.stamp(k .. '/script/deep/util.lua'), 'a nested entry')
    ok(S.stamp(k), 'the top directory: implied by entry names only (no directory entries, -D)')
    ok(S.stamp(k .. '/script'), 'an intermediate implied directory')
    ok(S.stamp(k .. '/script/deep/'), 'with a trailing slash')
    ok(S.stamp(path .. '::'), 'the archive itself')
    eq({ nil, transport.ABSENT }, { S.stamp(k .. '/rebar.config') }, 'a missing entry')
    eq({ nil, transport.ABSENT }, { S.stamp(k .. '/scrip') }, 'a prefix of a name is no directory')
    eq({ nil, transport.ABSENT }, { S.stamp(k .. '/control.lua/x') }, 'nothing under a file')
    eq(nil, (S.read(k .. '/rebar.config')), 'and read agrees')
    -- an EMPTY directory exists only as its own directory entry (`Dir/empty/`, kept without -D)
    vim.fn.mkdir(d .. '/build2/Dir_1.0.0/empty', 'p')
    w(d .. '/build2/Dir_1.0.0/info.json', '{"name":"Dir","version":"1.0.0"}')
    vim.fn.system({ 'sh', '-c', ('cd %q/build2 && zip -q -r -X %q/mods/Dir_1.0.0.zip Dir_1.0.0'):format(d, d) })
    ok(S.stamp(d .. '/mods/Dir_1.0.0.zip::Dir_1.0.0/empty'), 'an empty directory, by its own entry')
    -- an archive that cannot be opened cannot say either way
    local bad = d .. '/mods/Broken_1.0.0.zip'
    w(bad, 'not a zip at all')
    eq({ nil, transport.UNAVAILABLE }, { S.stamp(bad .. '::Broken_1.0.0/info.json') })
    vim.fn.delete(d, 'rf')
end)

test('a probe of a zipped Factorio mod matches the factorio-mod shape and no other (CART-2298)', function ()
    needs_zip()
    local d, path = fixture()
    local S = transport.build({ { kind = 'zip' }, { kind = 'disk' } })
    local names = {}
    for _, p in ipairs(require('cartograph.shapes').probe(path .. '::Mod_1.0.0', S)) do
        if p.evidence then names[#names + 1] = p.name end
    end
    vim.fn.delete(d, 'rf')
    eq({ 'factorio-mod' }, names)
end)
