-- WHEN MAY A DERIVED VALUE BE REUSED (validity.lua). The layer exists because the
-- same discipline was written nine times and five of those had NO validity key at
-- all. These tests cover the contract, then the two REAL bugs it closed — both
-- measured before the fix, not hypothesised.

local validity = require 'cartograph.validity'

test('validity: a memo with neither epoch nor stamp is REFUSED', function ()
    -- the whole point: a memo with no validity key is the bug, so it cannot be
    -- expressed rather than merely discouraged
    local ok1 = pcall(validity.memo, { name = 'x', compute = function () return 1 end })
    eq(false, ok1)
    -- ... and so is declaring both, which would leave the key ambiguous
    local ok2 = pcall(validity.memo, { name = 'x', epoch = 'e',
        stamp = function () return 's' end, compute = function () return 1 end })
    eq(false, ok2)
end)

test('validity: a STAMP-keyed memo recomputes exactly when the stamp moves',
    function ()
    local stamp, runs = 'a', 0
    local f = validity.memo { name = 't', stamp = function () return stamp end,
        compute = function (k) runs = runs + 1; return k .. ':' .. runs end }
    eq('x:1', f('x'))
    eq('x:1', f('x'))       -- reused
    eq(1, runs)
    stamp = 'b'
    eq('x:2', f('x'))       -- stamp moved -> recomputed
    eq(2, runs)
end)

-- a nil stamp means "cannot determine validity". Caching under that is exactly how
-- a stale value outlives its input, so it computes every time instead.
test('validity: a NIL stamp is never cached', function ()
    local runs = 0
    local f = validity.memo { name = 'n', stamp = function () return nil end,
        compute = function () runs = runs + 1; return runs end }
    eq(1, f('k')); eq(2, f('k')); eq(3, f('k'))
end)

test('validity: an EPOCH-keyed memo turns over on bump, and epochs are independent',
    function ()
    local runs = 0
    local f = validity.memo { name = 'e', epoch = 'testepoch',
        compute = function () runs = runs + 1; return runs end }
    eq(1, f('k')); eq(1, f('k'))
    validity.bump('otherepoch')
    eq(1, f('k'))                  -- an unrelated epoch does not disturb it
    validity.bump('testepoch')
    eq(2, f('k'))                  -- its own does
end)

test('validity: memo slots are per KEY', function ()
    local f = validity.memo { name = 'k', epoch = 'ke',
        compute = function (key) return 'v:' .. tostring(key) end }
    eq('v:a', f('a')); eq('v:b', f('b')); eq('v:a', f('a'))
    eq('v:nil', f(nil)) -- a nil key is a slot too, not a crash
end)

-- ── artifact contributors ────────────────────────────────────────────────────
-- The recurrence guard for the bug in 6bc1254: a declarative artifact began
-- shaping resolution while graph validity summed only file stamps, VERSION and the
-- profile. Contributors register themselves; cache.lua folds whatever registered.

test('validity: artifact_key folds contributors and is ORDER-STABLE', function ()
    -- ★ TAKEN BACK, PASS OR FAIL (CART-2300): this test left `aaa_test` returning 'A'. Every graph its worker saved
    -- afterwards carried `aaa_test=A` in its key, and a FRESH process (warmroster_spec's reopens) computed the key
    -- without it: a silent cold in ~6 of 15 full runs, whenever prun packed this spec before that one.
    local okt, err = pcall(function ()
        validity.contribute('zzz_test', function () return 'Z' end)
        validity.contribute('aaa_test', function () return 'A' end)
        local k1 = validity.artifact_key()
        ok(k1:find('aaa_test=A', 1, true) < k1:find('zzz_test=Z', 1, true),
            'sorted by name, so load order cannot change the key: ' .. k1)
        -- an unstable key would invalidate every cache on every start, which is
        -- indistinguishable from having no cache at all
        eq(k1, validity.artifact_key())
        validity.contribute('zzz_test', function () return nil end)
        ok(not validity.artifact_key():find('zzz_test', 1, true),
            'a contributor returning nil contributes nothing')
    end)
    validity.contribute('zzz_test', nil)
    validity.contribute('aaa_test', nil)
    assert(okt, err)
    ok(not tostring(validity.artifact_key()):find('_test=', 1, true), 'and removed: the key is as before')
    eq(nil, validity.contributor('aaa_test'))
end)

test('validity: the real artifact kinds are registered', function ()
    require 'cartograph.spec.profile'
    require 'cartograph.spec.ecosystem'
    local names = {}
    for _, n in ipairs(validity.contributors()) do names[n] = true end
    ok(names.profile, 'profile contributes to graph validity')
    ok(names.ecosystem, 'ecosystem contributes to graph validity')
end)

-- ── BUG 1: an edited artifact was stale for the rest of the session ──────────
-- Measured before the fix: profile.load cached forever and IGNORED the stamp it
-- publishes to others — so an edited profile returned the old table while cache.lua
-- recorded the NEW stamp in its manifest. A warm graph claimed a profile that
-- extraction never used. Two causes, and the second is the one that surprised me:
-- the loader cache AND Lua's own package.loaded, which returns the identical stale
-- table even after the memo correctly recomputes.
test('validity: an edited artifact is re-read, not served from either cache',
    function ()
    local prof = require 'cartograph.spec.profile'
    -- THE FILE WE STAMP MUST BE THE FILE THE LOADER READS (CART-0440). Resolve the
    -- artifact from the loader module's OWN source — the same `DIR` its stamp_of and
    -- load compute from — rather than naming a checkout. `stamp_of` and not `load`:
    -- load is a validity.memo CLOSURE, so its source is validity.lua, not this dir.
    -- Measured before the fix: with a fixed path, a run from a worktree loaded the
    -- running tree's artifact and stamped the OTHER tree's, so the stamp never moved
    -- and this test went red — while perturbing a checkout it was not testing.
    local dir = vim.fn.fnamemodify(debug.getinfo(prof.stamp_of, 'S').source:sub(2), ':p:h')
    local art = dir .. '/lua-factorio.lua'
    if vim.fn.filereadable(art) ~= 1 then skip 'profile artifact not present' end
    local st0 = assert(vim.uv.fs_stat(art))
    eq(('lua:%d:%d'):format(st0.mtime.sec, st0.size), prof.stamp_of('lua-factorio'),
        'the stamp is THIS file\'s, read where the loader reads')
    local p1 = prof.load('lua-factorio')
    ok(p1 ~= nil, 'loads')
    eq(p1, prof.load('lua-factorio')) -- stable while unchanged: the SAME table
    -- ★ NO TRACKED FILE IS TOUCHED, NOT EVEN FOR A MOMENT (CART-2300). This test used to move lua-factorio.lua's
    -- mtime forward and put it back. Every prun worker shares that file, and the cache's validity key carries
    -- `lua-factorio:lua:<mtime>:<size>`, so a graph saved on one side of that window and reopened on the other read as
    -- stale: a SILENT cold, which failed warmroster_spec's fresh-process reopens in ~6 of 15 full runs and blocked
    -- commits. "Restored afterwards" fenced this process, not the others running beside it.
    -- So the stamp moves IN-PROCESS (load's memo asks M.stamp_of at call time): the .lua path, with its eviction of
    -- Lua's own module cache, recomputes exactly as it would for an edit.
    local real = prof.stamp_of
    prof.stamp_of = function (rt) local v = real(rt); return rt == 'lua-factorio' and (v .. '|moved') or v end
    local okm, p2 = pcall(prof.load, 'lua-factorio')
    prof.stamp_of = real
    assert(okm, p2)
    ok(p2 ~= nil and p1 ~= p2, 'a moved stamp yields a FRESH table (the module cache evicted)')
    eq(1, p2.schema)                  -- ... and a valid one
    -- ... and a REAL file's mtime moves the stamp: an artifact in a PRIVATE on-demand directory (the shared one is
    -- listed by portability and classmatch in other workers), its mtime moved by fs_utime
    local priv = vim.fn.tempname()
    vim.fn.mkdir(priv, 'p')
    local src = assert(io.open(dir .. '/cruby.mpack', 'rb')); local blob = src:read('a'); src:close()
    local name = 'zz-validity-reread'
    local fd = assert(io.open(priv .. '/' .. name .. '.mpack', 'wb')); fd:write(blob); fd:close()
    local saved_od = prof.ONDEMAND
    prof.ONDEMAND = priv
    local okf, err = pcall(function ()
        local q1 = assert(prof.load(name), 'the on-demand copy loads')
        eq(q1, prof.load(name))
        local st = assert(vim.uv.fs_stat(priv .. '/' .. name .. '.mpack'))
        assert(vim.uv.fs_utime(priv .. '/' .. name .. '.mpack', st.atime.sec, st.mtime.sec + 5))
        local q2 = prof.load(name)
        ok(q2 ~= nil and q2 ~= q1, 'a moved file mtime yields a FRESH table')
    end)
    prof.ONDEMAND = saved_od
    vim.fn.delete(priv, 'rf')
    assert(okf, err)
    -- THE SIDE-EFFECT FENCE: the tracked artifact is exactly as found
    eq(st0.mtime.sec, assert(vim.uv.fs_stat(art)).mtime.sec, 'no tracked file was touched')
end)

-- ── BUG 2: a tree that changed between extractions was invisible ─────────────
-- The per-root memos (package identity, addon/plugin layout) were memoized for the
-- session with no key, so adding a package left the identity map stale. A stamp is
-- not cheaply available — knowing whether the map is stale means statting every
-- candidate manifest, which is what computing it does — so they key on an epoch
-- bumped per extraction run. This drives the whole path: a cross-package require
-- that CANNOT resolve until the package appears.
test('validity: a second extraction sees a package added since the first',
    function ()
    if not pcall(vim.treesitter.language.add, 'lua') then skip 'no lua parser' end
    local ts = require 'cartograph.providers.treesitter'
    local root = vim.fn.tempname()
    vim.fn.mkdir(root .. '/modA', 'p')
    local function w(rel, text)
        local fd = assert(io.open(root .. '/' .. rel, 'w')); fd:write(text); fd:close()
    end
    w('modA/info.json', '{"name":"A","version":"1.0"}')
    -- a cross-package require in the __name__/path form
    w('modA/control.lua', "local lib = require '__B__/lib'\n"
        .. 'local function run() return lib.helper(1) end\nreturn { run = run }\n')

    local function resolves()
        local d = ts.extract(root)
        for _, e in ipairs(d.edges or {}) do
            if e.kind == 'import' and tostring(e.to):match('^modB/') then return true end
        end
        return false
    end

    eq(false, resolves()) -- package B does not exist yet
    -- ... now it does
    vim.fn.mkdir(root .. '/modB', 'p')
    w('modB/info.json', '{"name":"B","version":"1.0"}')
    w('modB/lib.lua', 'local function helper(x) return x + 1 end\n'
        .. 'return { helper = helper }\n')
    eq(true, resolves()) -- WAS FALSE: the identity map was memoized forever
    vim.fn.delete(root, 'rf')
end)
