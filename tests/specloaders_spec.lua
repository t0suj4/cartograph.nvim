-- CART-2379 (the user's ruling: "use the not-found-vs-broken discriminator in the ecosystem and profile loaders;
-- not-found keeps today's behavior and fallbacks, broken surfaces as an error or finding naming the module"). Both
-- loaders read `pcall(require, modname)` failing for ANY reason as "no module": an ecosystem module that raised became
-- "no layout rules", a hand profile that raised fell through to a distilled .mpack or a derived profile in its place.
-- cartograph.modload is the one discriminator (expr.spec_module's, CART-1156): only the module's own not-found is nil.
local modload = require 'cartograph.modload'
local eco = require 'cartograph.spec.ecosystem'
local prof = require 'cartograph.spec.profile'

--- run `f` with module `name` replaced by one that RAISES `msg` on load, restoring the loader state after
local function with_broken(name, msg, f)
    local was = package.loaded[name]
    package.loaded[name] = nil
    package.preload[name] = function () error(msg, 0) end
    local okf, err = pcall(f)
    package.preload[name] = nil
    package.loaded[name] = was
    return okf, err
end

test('modload: a present module, an absent one (nil), a raising one and one missing its own dependency (both raise, naming it) (CART-2379)', function ()
    eq(require('cartograph.at'), modload.require('cartograph.at'))
    eq(nil, modload.require('cartograph.no_such_module_2379'))
    local okf, err = with_broken('cartograph.zz2379a', 'boom', function () return modload.require('cartograph.zz2379a') end)
    eq(false, okf)
    ok(tostring(err):find('cartograph.zz2379a', 1, true) and tostring(err):find('boom', 1, true), tostring(err))
    okf, err = with_broken('cartograph.zz2379b', "module 'cartograph.zz2379b_helpers' not found: no field package.preload",
        function () return modload.require('cartograph.zz2379b') end)
    eq(false, okf, 'a missing DEPENDENCY is not the module being absent')
    ok(tostring(err):find('module cartograph.zz2379b is broken', 1, true), tostring(err))
end)

test('ecosystem.load: absent stays nil, no schema stays nil, a module that RAISES is an error naming it (CART-2379)', function ()
    eq(nil, eco.load('zz-absent-2379'), 'not found: today\'s nil')
    local name = 'cartograph.spec.ecosystem.zz-noschema-2379'
    package.preload[name] = function () return { identity = {} } end
    eq(nil, eco.load('zz-noschema-2379'), 'the schema check is kept: a module without schema 1 is no ecosystem')
    package.preload[name] = nil; package.loaded[name] = nil
    local okf, err = with_broken('cartograph.spec.ecosystem.zz-broken-2379', 'a broken layout spec',
        function () return eco.load('zz-broken-2379') end)
    eq(false, okf, 'never read as "no ecosystem"')
    ok(tostring(err):find('cartograph.spec.ecosystem.zz-broken-2379', 1, true), 'the error names the module: ' .. tostring(err))
end)

test('profile.load: an absent hand module takes the .mpack fallback; a RAISING one is an error naming it, never the blob in its place (CART-2379)', function ()
    local dir = vim.fn.tempname(); vim.fn.mkdir(dir, 'p')
    local was = prof.ONDEMAND
    prof.ONDEMAND = dir
    local rt = ('zz2379-%d'):format(vim.uv.hrtime() % 1e9)
    local fd = assert(io.open(dir .. '/' .. rt .. '.mpack', 'wb'))
    fd:write(vim.mpack.encode({ schema = 1, runtime = rt, globals = {} })); fd:close()
    local okf, err = with_broken('cartograph.spec.profile.' .. rt, 'a broken hand profile', function () return prof.load(rt) end)
    eq(false, okf, 'the broken hand module is not silently replaced by the distilled blob')
    ok(tostring(err):find('cartograph.spec.profile.' .. rt, 1, true), 'the error names the module: ' .. tostring(err))
    local p = prof.load(rt)
    eq(rt, p and p.runtime, 'with no hand module at all, the .mpack fallback still answers')
    prof.ONDEMAND = was
    vim.fn.delete(dir, 'rf')
end)
