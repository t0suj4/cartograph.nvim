-- CART-2293: a warm open of a mods-dir ROSTER cache (zipped Factorio mods) served — and SAVED — an empty graph. The
-- diff walked the `mods://` root, which is no directory, listed nothing, and read every recorded file as deleted; the
-- splice emptied the graph, the save made that the cache, and every later open (a fresh process included) served it
-- as "0 files unchanged". Now the graph records the recipe that re-derives its roster and the diff re-lists through
-- it; and two guards stand behind that: a diff that loses every recorded file, or a splice that leaves none of a
-- non-empty graph's nodes, is refused — cold, never saved, never served warm.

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

local repo = vim.fn.fnamemodify(debug.getinfo(1, 'S').source:sub(2), ':p:h:h')

-- a FRESH nvim (same cache home) opening `root` warm: -> { note, nodes, defs = { 'file::name' = true } } or { note }
local function fresh_open(root, transport)
    local script = vim.fn.tempname() .. '.lua'
    local fd = assert(io.open(script, 'w'))
    fd:write([[
local root, tp = arg[1], vim.json.decode(arg[2])
local data, note = require('cartograph.cache').open(root, { transport = tp ~= vim.NIL and tp or nil })
local out = { note = note }
if not data and not note then
    -- (CART-2300: a SILENT cold — name the gate. The manifest as written, against what this process derives now)
    local cache = require 'cartograph.cache'
    local dir, nroot = cache.path(root)
    local fd = io.open(dir .. '/manifest.bin', 'rb')
    local d = { dir = dir, exists = fd ~= nil, base = cache.base(), env = vim.env.CARTOGRAPH_GRAPH_CACHE_DIR }
    if fd then
        local m = cache.decode(fd:read('a')); fd:close()
        d.version = m.version == cache.VERSION or (tostring(m.version) .. ' vs ' .. cache.VERSION)
        d.root = m.root == nroot or (tostring(m.root) .. ' vs ' .. nroot)
        local mine, theirs = {}, {}
        -- (a part's VALUE may hold ';' — parsers = 'nvim X; N parsers H' — so a fragment with no name joins the last part)
        local function parts(key, into)
            local last
            for frag in tostring(key):gmatch('[^;]+') do
                local k, v = frag:match('^([%w_]+)=(.*)$')
                if k then into[k] = v; last = k elseif last then into[last] = into[last] .. ';' .. frag end
            end
        end
        parts(cache._artifact_key(), mine); parts(m.ecosystem_stamp, theirs)
        d.rtp = vim.o.runtimepath
        d.key = {}
        for k, v in pairs(mine) do if theirs[k] ~= v then d.key[k] = tostring(theirs[k]) .. ' -> ' .. v end end
        for k, v in pairs(theirs) do if mine[k] == nil then d.key[k] = v .. ' -> (none)' end end
        local cp, cs, cb = require('cartograph.boundary').identity(nroot, m.transport, m.roster, m.roots)
        d.profile = (m.profile == cp and m.profile_stamp == cs and m.boundaries == cb)
            or vim.inspect({ m.profile, m.profile_stamp, m.boundaries, cp, cs, cb })
        local okd, ld = pcall(require, 'cartograph.luadialect')
        if okd then
            local rec = type(m.lua_dialect) == 'table' and m.lua_dialect.version or nil
            d.dialect = rec == ld.resolve(nroot) or (tostring(rec) .. ' vs ' .. tostring(ld.resolve(nroot)))
        end
        d.index_only = m.index_only
    end
    out.note = 'SILENT cold; diag: ' .. vim.inspect(d, { newline = ' ', indent = '' })
end
if data then
    out.nodes, out.defs = #data.nodes, {}
    for _, n in ipairs(data.nodes) do if n.kind == 'function' then out.defs[n.file .. '::' .. n.name] = true end end
end
io.stdout:write(vim.json.encode(out))
]])
    fd:close()
    local r = vim.system({ vim.v.progpath, '--headless', '-u', 'NONE', '--cmd', 'set rtp^=' .. repo, '-l', script,
        root, vim.json.encode(transport or vim.NIL) }, { text = true }):wait(120000)
    vim.fn.delete(script)
    assert(r.code == 0, 'the fresh process failed: ' .. tostring(r.stderr))
    local js = (r.stdout or ''):match('^{.*}$')
    assert(js, ('the fresh process printed no result — stdout %q, stderr %q'):format(tostring(r.stdout), tostring(r.stderr)))
    return vim.json.decode(js)
end

local function w(path, text)
    vim.fn.mkdir(vim.fs.dirname(path), 'p')
    local fd = assert(io.open(path, 'w')); fd:write(text); fd:close()
end

-- a mods dir: an UNPACKED package requiring a PACKED one (a real zip, its top folder unlike the package name)
local function zip_pkg(d, top, lib)
    vim.fn.delete(d .. '/build', 'rf')
    w(d .. '/build/' .. top .. '/info.json', '{"name":"Packed","version":"' .. top:match('_(.*)$') .. '"}')
    w(d .. '/build/' .. top .. '/lib.lua', lib)
    vim.fn.system({ 'sh', '-c', ('cd %q/build && zip -q -r -X %q/mods/%s.zip %s'):format(d, d, top, top) })
end
local function mods_fixture()
    local d = vim.fn.tempname()
    w(d .. '/mods/Unpacked/info.json', '{"name":"Unpacked","version":"1.0"}')
    w(d .. '/mods/Unpacked/control.lua',
        "local lib = require '__Packed__/lib'\nlocal function run() return lib.helper(1) end\nreturn { run = run }\n")
    zip_pkg(d, 'Packed_2.7.1', 'local function helper(x) return x + 1 end\nreturn { helper = helper }\n')
    return d
end

local function extract_roster(d)
    local r = assert(eco.roster('lua-factorio', { dir = d .. '/mods' }))
    local data = ts.extract(r.root, { files = r.files, abs = r.abs, roots = r.roots, roster = r.spec,
        transport = r.transport })
    data.root = r.root
    return r, data
end

local function needs_zip()
    if vim.fn.executable('zip') ~= 1 then skip 'no zip CLI' end
    if not require('cartograph.zip').available() then skip 'no zlib' end
    if not pcall(vim.treesitter.language.add, 'lua') then skip 'no lua parser' end
end

test('a mods-dir roster cache reopens WARM in a fresh process, and an upgraded zip is re-extracted where it now is (CART-2293)', wiping(function ()
    needs_zip()
    local d = mods_fixture()
    local r, data = extract_roster(d)
    local n0 = #data.nodes
    ok(n0 > 0, 'the cold graph has nodes')
    save(data)
    local got = fresh_open(r.root, r.transport)
    eq(n0, got.nodes, 'every node back: ' .. tostring(got.note))
    ok(tostring(got.note):find('2 files unchanged', 1, true), got.note)
    ok(got.defs['Packed/lib.lua::helper'], 'the zipped def')
    -- the package UPGRADED: a new archive, a new top folder, a new def; the old zip gone
    vim.fn.delete(d .. '/mods/Packed_2.7.1.zip')
    zip_pkg(d, 'Packed_2.8.0', 'local function helper(x) return x + 2 end\nlocal function extra() end\n'
        .. 'return { helper = helper, extra = extra }\n')
    local up = fresh_open(r.root, r.transport)
    ok(tostring(up.note):find('1 re-extracted, 0 deleted', 1, true), up.note)
    ok(up.defs['Packed/lib.lua::extra'], 'the new def, read through the package\'s NEW base: ' .. vim.inspect(up.defs))
    ok(up.defs['Unpacked/control.lua::run'], 'the unchanged package kept')
    vim.fn.delete(d, 'rf')
end))

test('a roster extracted in PARALLEL records its recipe too, and reopens warm in a fresh process (CART-2293)', wiping(function ()
    needs_zip()
    local d = mods_fixture()
    local r = assert(eco.roster('lua-factorio', { dir = d .. '/mods' }))
    local done
    require('cartograph.parallel').extract(r.root, { workers = 2, batch = 1, roots = r.roots, files = r.files,
        roster = r.spec, transport = r.transport, on_done = function (x) done = x end })
    vim.wait(120000, function () return done ~= nil end, 50)
    ok(done, 'parallel finished')
    eq(r.spec, done.roster, 'the recipe rides the graph')
    done.root = done.root or r.root
    save(done)
    local got = fresh_open(r.root, r.transport)
    eq(#done.nodes, got.nodes, tostring(got.note))
    ok(tostring(got.note):find('2 files unchanged', 1, true), got.note)
    vim.fn.delete(d, 'rf')
end))

test('GUARD: a warm open that would read EVERY recorded file as deleted is refused — cold, the cache left as it was, a fresh process too (CART-2293)', wiping(function ()
    if not pcall(vim.treesitter.language.add, 'lua') then skip 'no lua parser' end
    local root = vim.fn.tempname()
    w(root .. '/a.lua', 'local function f() return 1 end\nreturn { f = f }\n')
    w(root .. '/b.lua', 'local function g() return 2 end\nreturn { g = g }\n')
    local data = ts.extract(root)
    local n0 = #data.nodes
    save(data)
    -- the files out of sight (moved, not edited): the diff lists none of them
    local away = vim.fn.tempname()
    vim.fn.rename(root, away); vim.fn.mkdir(root, 'p')
    local warm, note = cache.open(root)
    eq(nil, warm, 'not served warm')
    ok(tostring(note):find('every one of the 2 recorded files reads as deleted', 1, true), tostring(note))
    local again = fresh_open(root)
    eq(nil, again.nodes, 'a fresh process is not served an empty graph either: ' .. tostring(again.note))
    -- back in sight: the untouched cache serves them, warm
    vim.fn.delete(root, 'rf'); vim.fn.rename(away, root)
    local back = fresh_open(root)
    eq(n0, back.nodes, tostring(back.note))
    ok(tostring(back.note):find('2 files unchanged', 1, true), back.note)
    vim.fn.delete(root, 'rf')
end))

test('a URI root whose graph records no roster is cold, with the reason, never an empty warm graph (CART-2293)', wiping(function ()
    needs_zip()
    local d = mods_fixture()
    local r, data = extract_roster(d)
    -- (the graph a pre-CART-2293 extraction saved: no roster recipe, and so no roster boundaries either, CART-2295)
    data.roster, data.profiles, data.profile = nil, nil, nil
    save(data)
    local warm, note = cache.open(r.root, { transport = r.transport })
    eq(nil, warm)
    ok(tostring(note):find('records no roster to re-list it', 1, true), tostring(note))
    vim.fn.delete(d, 'rf')
end))

test('GUARD: a splice that leaves none of a non-empty graph\'s nodes is refused and not saved — blocking and streamed (CART-2293)', wiping(function ()
    if not pcall(vim.treesitter.language.add, 'lua') then skip 'no lua parser' end
    local root = vim.fn.tempname()
    w(root .. '/a.lua', 'local function f() return 1 end\nreturn { f = f }\n')
    w(root .. '/b.lua', 'local function g() return 2 end\nreturn { g = g }\n')
    save(ts.extract(root))
    -- a.lua deleted, b.lua changed AND unreadable: not every file is gone, but nothing of the graph survives
    vim.fn.delete(root .. '/a.lua')
    w(root .. '/b.lua', 'local function g() return 3 end\nreturn { g = g }\n')
    vim.uv.fs_chmod(root .. '/b.lua', 0)
    local warm, note = cache.open(root)
    eq(nil, warm, 'not served warm: ' .. tostring(note))
    ok(tostring(note):find('left none of the graph', 1, true), tostring(note))
    local done, dnote, called
    local started = cache.open_async(root, { on_chunk = function () end,
        on_done = function (acc, n) called, done, dnote = true, acc, n end })
    ok(started, 'the streamed open committed (the refusal comes after the splice)')
    vim.wait(20000, function () return called end, 20)
    eq(nil, done, 'the streamed open hands no graph: ' .. tostring(dnote))
    ok(tostring(dnote):find('left none of the graph', 1, true), tostring(dnote))
    vim.uv.fs_chmod(root .. '/b.lua', 420)
    eq(2, vim.tbl_count(cache.load(root).stamps), 'the cache was left as it was')
    vim.fn.delete(root, 'rf')
end))
