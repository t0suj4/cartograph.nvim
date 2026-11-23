-- CART-2301: a roster's warm diff skips RE-DERIVING the roster (2.9 of a 5 s warm open on the user's 196-zip mods dir)
-- when the mods dir lists the same entries with the same stamps it did when the roster was derived. A miss here is
-- SILENT STALENESS — a package added, removed or upgraded and the graph not knowing — so every rule that sends the
-- diff back to a full re-roster has a test that fails without it.

local eco = require 'cartograph.spec.ecosystem'
local ts = require 'cartograph.providers.treesitter'
local src = require 'cartograph.source'

local function w(path, text)
    vim.fn.mkdir(vim.fs.dirname(path), 'p')
    local fd = assert(io.open(path, 'w')); fd:write(text); fd:close()
end

local function needs_zip()
    if vim.fn.executable('zip') ~= 1 then skip 'no zip CLI' end
    if not require('cartograph.zip').available() then skip 'no zlib' end
    if not pcall(vim.treesitter.language.add, 'lua') then skip 'no lua parser' end
end

-- (re)build <d>/mods/<top>.zip from files { rel = text }
local function zip(d, top, files)
    vim.fn.delete(d .. '/build', 'rf')
    for rel, text in pairs(files) do w(d .. '/build/' .. top .. '/' .. rel, text) end
    vim.fn.delete(d .. '/mods/' .. top .. '.zip')
    vim.fn.system({ 'sh', '-c', ('cd %q/build && zip -q -r -X %q/mods/%s.zip %s'):format(d, d, top, top) })
end

-- an UNPACKED package, a PACKED one, and a mod list (both enabled)
local function fixture()
    local d = vim.fn.tempname()
    w(d .. '/mods/Unpacked/info.json', '{"name":"Unpacked","version":"1.0.0"}')
    w(d .. '/mods/Unpacked/control.lua', 'return 1\n')
    zip(d, 'Packed_1.0.0', { ['info.json'] = '{"name":"Packed","version":"1.0.0"}', ['lib.lua'] = 'return 2\n' })
    w(d .. '/mods/mod-list.json', '{"mods":[{"name":"Unpacked","enabled":true},{"name":"Packed","enabled":true}]}')
    return d
end

-- the graph's manifest-shaped facts, as a warm diff receives them
local function graph(d, opts)
    local r = assert(eco.roster('lua-factorio', vim.tbl_extend('force', { dir = d .. '/mods' }, opts or {})))
    local data = ts.extract(r.root, { files = r.files, abs = r.abs, roots = r.roots, roster = r.spec,
        transport = r.transport })
    return { root = r.root, roster = data.roster, roots = data.roots, stamps = data.stamps, transport = data.transport,
        provider = 'treesitter', unparsed = data.unparsed }
end

-- the diff, counting full re-derivations of the roster
local function diff(meta)
    local real, n = eco.roster, 0
    eco.roster = function (...) n = n + 1; return real(...) end
    local ok_, changed, deleted, extra = pcall(src.provider(meta).diff, meta)
    eco.roster = real
    assert(ok_, changed)
    return changed, deleted, n, extra
end

local function has(list, x) return vim.tbl_contains(list or {}, x) end

test('an unchanged mods dir is diffed WITHOUT re-deriving the roster (CART-2301)', function ()
    needs_zip()
    local d = fixture()
    local meta = graph(d)
    local zpath = d .. '/mods/Packed_1.0.0.zip'
    local real, stats = vim.uv.fs_stat, 0
    vim.uv.fs_stat = function (p, ...) if p == zpath then stats = stats + 1 end return real(p, ...) end
    local okd, changed, deleted, n = pcall(diff, meta)
    vim.uv.fs_stat = real
    assert(okd, changed)
    vim.fn.delete(d, 'rf')
    eq({ {}, {} }, { changed, deleted })
    eq(0, n, 'no re-roster')
    eq(1, stats, 'the archive is stat\'ed once, for the snapshot, and never opened: its files keep their recorded stamps')
end)

test('a directory package is still WALKED: its new and edited files are found without a re-roster (CART-2301)', function ()
    needs_zip()
    local d = fixture()
    local meta = graph(d)
    w(d .. '/mods/Unpacked/new.lua', 'return 3\n')
    w(d .. '/mods/Unpacked/control.lua', 'return 1 -- edited, longer\n')
    local changed, deleted, n = diff(meta)
    vim.fn.delete(d, 'rf')
    ok(has(changed, 'Unpacked/new.lua'), 'a new file in an unpacked package: ' .. vim.inspect(changed))
    ok(has(changed, 'Unpacked/control.lua'), 'an edited one')
    eq({}, deleted)
    eq(0, n, 'still the fast path')
end)

test('a NEW archive takes the full re-roster (CART-2301)', function ()
    needs_zip()
    local d = fixture()
    local meta = graph(d)
    vim.fn.mkdir(d .. '/b2', 'p')
    for rel, text in pairs({ ['info.json'] = '{"name":"Third","version":"3.0.0"}', ['t.lua'] = 'return 4\n' }) do
        w(d .. '/b2/Third_3.0.0/' .. rel, text)
    end
    vim.fn.system({ 'sh', '-c', ('cd %q/b2 && zip -q -r -X %q/mods/Third_3.0.0.zip Third_3.0.0'):format(d, d) })
    local changed, _, n = diff(meta)
    vim.fn.delete(d, 'rf')
    eq(1, n, 're-rostered')
    ok(has(changed, 'Third/t.lua'), 'the new package\'s file: ' .. vim.inspect(changed))
end)

test('a MISSING archive takes the full re-roster: its files are deleted, not kept (CART-2301)', function ()
    needs_zip()
    local d = fixture()
    local meta = graph(d)
    vim.fn.delete(d .. '/mods/Packed_1.0.0.zip')
    local _, deleted, n = diff(meta)
    vim.fn.delete(d, 'rf')
    eq(1, n, 're-rostered')
    ok(has(deleted, 'Packed/lib.lua'), 'the gone package\'s file: ' .. vim.inspect(deleted))
end)

test('a RE-STAMPED archive (same name, new content) takes the full re-roster (CART-2301)', function ()
    needs_zip()
    local d = fixture()
    local meta = graph(d)
    zip(d, 'Packed_1.0.0', { ['info.json'] = '{"name":"Packed","version":"1.0.0"}', ['lib.lua'] = 'return 2\n',
        ['more.lua'] = 'return 5\n' })
    local changed, _, n = diff(meta)
    vim.fn.delete(d, 'rf')
    eq(1, n, 're-rostered')
    ok(has(changed, 'Packed/more.lua'), 'the upgraded archive\'s new entry: ' .. vim.inspect(changed))
end)

test('a directory whose MANIFEST changed — or a plain directory that gains one — takes the full re-roster (CART-2301)', function ()
    needs_zip()
    local d = fixture()
    local meta = graph(d)
    w(d .. '/mods/Unpacked/info.json', '{"name":"Renamed","version":"1.0.0"}')
    local changed, deleted, n = diff(meta)
    eq(1, n, 'a changed manifest: re-rostered')
    ok(has(changed, 'Renamed/control.lua') and has(deleted, 'Unpacked/control.lua'),
        'the package under its new name: ' .. vim.inspect({ changed, deleted }))
    vim.fn.delete(d, 'rf')
    d = fixture()
    w(d .. '/mods/Loose/x.lua', 'return 6\n') -- a plain directory, not a package
    meta = graph(d)
    w(d .. '/mods/Loose/info.json', '{"name":"Loose","version":"1.0.0"}')
    local changed2, _, n2 = diff(meta)
    vim.fn.delete(d, 'rf')
    eq(1, n2, 'a directory that became a package: re-rostered')
    ok(has(changed2, 'Loose/x.lua'), vim.inspect(changed2))
end)

test('an enabled_only roster whose MOD LIST changed takes the full re-roster (CART-2301)', function ()
    needs_zip()
    local d = fixture()
    local meta = graph(d, { enabled_only = true })
    w(d .. '/mods/mod-list.json', '{"mods":[{"name":"Unpacked","enabled":false},{"name":"Packed","enabled":true}]}')
    local _, deleted, n = diff(meta)
    vim.fn.delete(d, 'rf')
    eq(1, n, 're-rostered')
    ok(has(deleted, 'Unpacked/control.lua'), 'the disabled package leaves the corpus: ' .. vim.inspect(deleted))
    -- the mod list OUTSIDE the listed directory: lua-factorio reads `<parent>/mods/mod-list.json`, so a roster over a
    -- directory not named `mods` reads a file its own listing never sees — only the snapshot's mod-list stamp does
    d = vim.fn.tempname()
    w(d .. '/mymods/Unpacked/info.json', '{"name":"Unpacked","version":"1.0.0"}')
    w(d .. '/mymods/Unpacked/control.lua', 'return 1\n')
    w(d .. '/mods/mod-list.json', '{"mods":[{"name":"Unpacked","enabled":true}]}')
    local r = assert(eco.roster('lua-factorio', { dir = d .. '/mymods', enabled_only = true }))
    eq({ 'Unpacked/control.lua' }, r.files, 'enabled, by the list outside')
    local data = ts.extract(r.root, { files = r.files, abs = r.abs, roots = r.roots, roster = r.spec,
        transport = r.transport })
    local meta2 = { root = r.root, roster = data.roster, roots = data.roots, stamps = data.stamps,
        transport = data.transport, provider = 'treesitter' }
    w(d .. '/mods/mod-list.json', '{"mods":[{"name":"Unpacked","enabled":false}]}')
    local _, deleted2, n2 = diff(meta2)
    vim.fn.delete(d, 'rf')
    eq(1, n2, 'a mod list outside the directory: re-rostered')
    ok(has(deleted2, 'Unpacked/control.lua'), vim.inspect(deleted2))
end)

test('after a re-roster, the saved graph\'s NEXT diff is fast again: the new snapshot rides back (CART-2301)', function ()
    needs_zip()
    local cache = require 'cartograph.cache'
    local d = fixture()
    local r = assert(eco.roster('lua-factorio', { dir = d .. '/mods' }))
    local data = ts.extract(r.root, { files = r.files, abs = r.abs, roots = r.roots, roster = r.spec,
        transport = r.transport })
    data.root = r.root
    cache.save(data)
    zip(d, 'Packed_1.0.0', { ['info.json'] = '{"name":"Packed","version":"1.0.0"}', ['lib.lua'] = 'return 2 -- v2\n' })
    local warm, note = cache.open(r.root, { transport = r.transport })
    ok(warm, 'warm: ' .. tostring(note))
    local fd = assert(io.open(cache.path(r.root) .. '/manifest.bin', 'rb'))
    local m = cache.decode(fd:read('a')); fd:close()
    local _, _, n = diff(m)
    cache.wipe(r.root)
    vim.fn.delete(d, 'rf')
    eq(0, n, 'the saved snapshot is the re-derived one')
end)
