-- CART-2297: a roster's warm diff cost 31 of the warm open's 33 s on the user's mods dir. Measured, the cause was not
-- reading archives whole (all 149 small ones: 1.5 s) but STATS: the zip kind re-stats its archive on every entry
-- stamp, listing and read (2.4 ms each over /mnt/c), thousands of times per diff. The diff's stack now memoizes stamps
-- for its one pass (30.5 -> 3.4 s), and a small archive is read whole only at its second entry read, so a roster
-- holds no archive whole for its one manifest (282 -> 48 MB resident).

local transport = require 'cartograph.transport'

local function w(path, text)
    vim.fn.mkdir(vim.fs.dirname(path), 'p')
    local fd = assert(io.open(path, 'w')); fd:write(text); fd:close()
end

local function needs_zip()
    if vim.fn.executable('zip') ~= 1 then skip 'no zip CLI' end
    if not require('cartograph.zip').available() then skip 'no zlib' end
    if not pcall(vim.treesitter.language.add, 'lua') then skip 'no lua parser' end
end

-- a mods dir with ONE zipped package of several files
local function fixture()
    local d = vim.fn.tempname()
    w(d .. '/build/Many_1.0.0/info.json', '{"name":"Many","version":"1.0.0"}')
    for i = 1, 6 do w(d .. '/build/Many_1.0.0/f' .. i .. '.lua', 'return ' .. i .. '\n') end
    w(d .. '/build/Many_1.0.0/control.lua', 'return 0\n')
    vim.fn.mkdir(d .. '/mods', 'p')
    vim.fn.system({ 'sh', '-c', ('cd %q/build && zip -q -r -X %q/mods/Many_1.0.0.zip Many_1.0.0'):format(d, d) })
    return d, d .. '/mods/Many_1.0.0.zip'
end

-- count vim.uv.fs_stat calls on `path` while fn runs
local function stats_of(path, fn)
    local real, n = vim.uv.fs_stat, 0
    vim.uv.fs_stat = function (p, ...) if p == path then n = n + 1 end return real(p, ...) end
    local ok_, err = pcall(fn)
    vim.uv.fs_stat = real
    assert(ok_, err)
    return n
end

test('a memo stack stats an archive once for all its entries; a plain stack per entry (CART-2297)', function ()
    needs_zip()
    local d, path = fixture()
    local names = {}
    for i = 1, 6 do names[#names + 1] = path .. '::Many_1.0.0/f' .. i .. '.lua' end
    local spec = { { kind = 'zip' }, { kind = 'disk' } }
    local plain = stats_of(path, function ()
        local S = transport.build(spec)
        for _, k in ipairs(names) do assert(S.stamp(k)) end
    end)
    local memo = stats_of(path, function ()
        local S = transport.build(spec, { memo_stamps = true })
        for _, k in ipairs(names) do assert(S.stamp(k)) end
        for _, k in ipairs(names) do assert(S.stamp(k)) end
    end)
    vim.fn.delete(d, 'rf')
    ok(plain >= #names, 'the control: a plain stack stats per entry: ' .. plain)
    eq(2, memo, 'a memo stack: its stamp once, and its size once when the archive is opened')
end)

test('a roster\'s warm diff stats each archive a bounded number of times, not once per file (CART-2297)', function ()
    needs_zip()
    local d, path = fixture()
    local eco = require 'cartograph.spec.ecosystem'
    local r = assert(eco.roster('lua-factorio', { dir = d .. '/mods' }))
    local meta = { root = r.root, roster = r.spec, roots = r.roots, transport = r.transport, provider = 'treesitter',
        stamps = {} }
    local S = transport.build(r.transport)
    for _, f in ipairs(r.files) do meta.stamps[f] = S.stamp(r.abs(f)) end
    local changed, deleted
    local n = stats_of(path, function () changed, deleted = require('cartograph.source').provider(meta).diff(meta) end)
    vim.fn.delete(d, 'rf')
    eq({ {}, {} }, { changed, deleted }, 'nothing changed')
    ok(#r.files >= 7, 'files in the archive: ' .. #r.files)
    ok(n <= 2, ('the archive was stat\'ed %d times for %d files'):format(n, #r.files))
end)

test('a small archive is read WHOLE only at its second entry read — never for a listing and one manifest (CART-2297)', function ()
    needs_zip()
    local d, path = fixture()
    local S = transport.build({ { kind = 'zip' }, { kind = 'disk' } })
    local wholes, real = 0, S.read_range
    S.read_range = function (p, off, len)
        if p == path and (off or 0) == 0 and len == nil then wholes = wholes + 1 end
        return real(p, off, len)
    end
    local k = path .. '::Many_1.0.0'
    local listed = 0
    for _ in S.dir(k) do listed = listed + 1 end
    eq('{"name":"Many","version":"1.0.0"}', S.read(k .. '/info.json'))
    local after_one = wholes
    eq('return 1\n', S.read(k .. '/f1.lua'))
    local after_two = wholes
    eq('return 2\n', S.read(k .. '/f2.lua'))
    eq('return 3\n', S.read(k .. '/f3.lua'))
    vim.fn.delete(d, 'rf')
    ok(listed >= 8, 'listed: ' .. listed)
    eq(0, after_one, 'a listing and one read: ranges only')
    eq(1, after_two, 'the second entry read reads it whole')
    eq(1, wholes, 'once')
end)
