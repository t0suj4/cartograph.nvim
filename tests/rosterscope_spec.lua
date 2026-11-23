-- CART-2295: a mods-dir ROSTER (zipped Factorio mods) had no per-package boundary. Its root is `mods://<dir>`, and the
-- package tests stamped `<root>/<label>/info.json` — a path no transport serves — so no zipped mod was a resolution
-- scope (names resolved ACROSS mods) and none got the lua-factorio profile its unpacked self gets. Measured on the
-- same three Space Exploration mods: 72 ref rows differed between the zips and the directories; after, 0.
--
-- The acceptance is a JOIN against an independent form: the same packages extracted as directories.

local cache = require 'cartograph.cache'
local eco = require 'cartograph.spec.ecosystem'
local ts = require 'cartograph.providers.treesitter'

-- every root a test saves is WIPED when the test ends, passed or failed: the suite shares the user's real cache home,
-- and a failing test (each killed mutant of a mutation check) used to leave its fixture's cache there
local saved_roots = {}
local function save(data) saved_roots[#saved_roots + 1] = data.root; return cache.save(data) end
local function wiping(fn)
    return function ()
        local ok_, err = pcall(fn)
        for _, root in ipairs(saved_roots) do cache.wipe(root) end
        saved_roots = {}
        if not ok_ then error(err, 0) end
    end
end

local function w(path, text)
    vim.fn.mkdir(vim.fs.dirname(path), 'p')
    local fd = assert(io.open(path, 'w')); fd:write(text); fd:close()
end

-- two packages that each define the SAME global helper and call it: inside a package boundary each call is its own
-- package's; without one the name is shared across the mods
local PKGS = {
    Alpha = {
        ['info.json'] = '{"name":"Alpha","version":"1.0.0"}',
        ['util.lua'] = 'function table_has(t, x) for _, v in pairs(t) do if v == x then return true end end end\n',
        ['control.lua'] = "require 'util'\nlocal function on_tick() if table_has({}, 1) then game.print('a') end end\n"
            .. 'script.on_event(defines.events.on_tick, on_tick)\n',
    },
    Beta = {
        ['info.json'] = '{"name":"Beta","version":"2.0.0"}',
        ['util.lua'] = 'function table_has(t, x) return t[x] ~= nil end\n',
        ['control.lua'] = "require 'util'\nlocal function check() return table_has({}, 2) end\nreturn { check = check }\n",
    },
}

-- the packages as ZIPS (top folder <name>_<version>, as real mods ship), and as DIRECTORIES
local function fixture()
    local d = vim.fn.tempname()
    vim.fn.mkdir(d .. '/mods', 'p')
    for name, files in pairs(PKGS) do
        local top = name .. '_' .. files['info.json']:match('"version":"([^"]+)"')
        for rel, text in pairs(files) do
            w(d .. '/build/' .. top .. '/' .. rel, text)
            w(d .. '/dirs/' .. name .. '/' .. rel, text)
        end
        vim.fn.system({ 'sh', '-c', ('cd %q/build && zip -q -r -X %q/mods/%s.zip %s'):format(d, d, top, top) })
    end
    return d
end

local function needs_zip()
    if vim.fn.executable('zip') ~= 1 then skip 'no zip CLI' end
    if not require('cartograph.zip').available() then skip 'no zlib' end
    if not pcall(vim.treesitter.language.add, 'lua') then skip 'no lua parser' end
end

local function rows(data)
    local out = {}
    for _, e in ipairs(data.edges) do out[#out + 1] = e.from .. '|' .. e.to .. '|' .. e.kind end
    for _, c in ipairs(data.calls) do
        out[#out + 1] = 'call|' .. c.file .. ':' .. tostring(c.line) .. '|' .. tostring(c.callee) .. '|'
            .. tostring(c.to) .. '|' .. tostring(c.ext)
    end
    table.sort(out)
    return out
end

local function roster_extract(d)
    local r = assert(eco.roster('lua-factorio', { dir = d .. '/mods' }))
    local data = ts.extract(r.root, { files = r.files, abs = r.abs, roots = r.roots, roster = r.spec,
        transport = r.transport })
    data.root = r.root
    return r, data
end

test('a zipped roster resolves exactly as the same packages as directories: each mod a scope, each lua-factorio (CART-2295)', wiping(function ()
    needs_zip()
    local d = fixture()
    local r, zipped = roster_extract(d)
    local dirs = ts.extract(d .. '/dirs')
    eq('lua-factorio', dirs.profile, 'the control: the directory form has per-mod lua-factorio boundaries')
    eq('lua-factorio', zipped.profile, 'the zipped form too')
    local to = {}
    for _, c in ipairs(zipped.calls) do if c.callee == 'table_has' then to[c.file] = c.to end end
    ok(to['Alpha/control.lua'] and to['Alpha/control.lua']:match('^Alpha/util%.lua::'), 'Alpha calls its own: ' .. vim.inspect(to))
    ok(to['Beta/control.lua'] and to['Beta/control.lua']:match('^Beta/util%.lua::'), 'Beta calls its own: ' .. vim.inspect(to))
    eq(rows(dirs), rows(zipped), 'every edge and call row the same')
    local L = require 'cartograph.spec.lua'
    eq({ 'Alpha', 'lua-factorio' }, { L.package_of('Alpha/control.lua', r.root) }, 'package_of under the roster root')
    vim.fn.delete(d, 'rf')
end))

test('a roster\'s warm open takes a NEW package\'s boundary, as a cold extract would (CART-2295)', wiping(function ()
    needs_zip()
    local d = fixture()
    local r, data = roster_extract(d)
    save(data)
    -- a third package arrives
    w(d .. '/build/Gamma_3.0.0/info.json', '{"name":"Gamma","version":"3.0.0"}')
    w(d .. '/build/Gamma_3.0.0/control.lua', 'local function g() game.print(1) end\nreturn { g = g }\n')
    vim.fn.system({ 'sh', '-c', ('cd %q/build && zip -q -r -X %q/mods/Gamma_3.0.0.zip Gamma_3.0.0'):format(d, d) })
    local warm, note = cache.open(r.root, { transport = r.transport })
    ok(warm, 'warm: ' .. tostring(note))
    ok(tostring(note):find('1 re-extracted', 1, true), tostring(note))
    local _, cold = roster_extract(d)
    local gamma
    for _, b in ipairs((warm.profiles or {}).list or {}) do if b.dir == 'Gamma' then gamma = b.langs end end
    eq({ lua = 'lua-factorio' }, gamma, 'the new package is a lua-factorio boundary in the warm graph')
    eq(cold.profiles, warm.profiles, 'the same boundaries as a cold extraction')
    eq(rows(cold), rows(warm), 'and the same rows')
    vim.fn.delete(d, 'rf')
end))

test('a roster extracted in PARALLEL gets the same boundaries and rows as in one process (CART-2295)', wiping(function ()
    needs_zip()
    local d = fixture()
    local r, inproc = roster_extract(d)
    local done
    require('cartograph.parallel').extract(r.root, { workers = 2, batch = 1, roots = r.roots, files = r.files,
        roster = r.spec, transport = r.transport, on_done = function (x) done = x end })
    vim.wait(120000, function () return done ~= nil end, 50)
    ok(done, 'parallel finished')
    eq('lua-factorio', done.profile)
    eq(inproc.profiles, done.profiles)
    eq(rows(inproc), rows(done))
    vim.fn.delete(d, 'rf')
end))
