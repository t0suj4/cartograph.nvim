-- CART-1156: seven analyses loaded a language's spec as `pcall(require, 'cartograph.spec.' .. lang)` and read ANY error
-- as "this language has no spec" — a spec that RAISED on load, or failed for want of its own dependency, made the
-- analysis go on blind (hoistsetup's an EMPTY spec, the quietest version). One loader now, expr.spec_module: only the
-- module's own absence is nil, everything else raises. retained / redundancy (CART-1152) are pinned in their own specs;
-- here the loader itself and the other sites, each through its PUBLIC entry (a pcall upstream would recreate the flaw).
local ts = require 'cartograph.providers.treesitter'
local store = require 'cartograph.store'
local expr = require 'cartograph.expr'

local function has_lua() return parser_available('lua') end

--- run `f` with `cartograph.spec.lua` replaced by a module that RAISES on load; the real table (the extractor's registry
--- holds the same object, with its post-load fields) is put back exactly
local function with_broken_lua_spec(f, msg)
    local was = package.loaded['cartograph.spec.lua']
    package.loaded['cartograph.spec.lua'] = nil
    package.preload['cartograph.spec.lua'] = function () error(msg or 'a broken spec', 0) end
    local okf, err = pcall(f)
    package.preload['cartograph.spec.lua'] = nil
    package.loaded['cartograph.spec.lua'] = was
    return okf, err
end

test('spec_module: a present spec is the module, an absent one nil, a broken one RAISES (CART-1156)', function ()
    eq(require('cartograph.spec.lua'), expr.spec_module('lua'), 'the module require returns')
    eq(nil, expr.spec_module('no_such_language_1156'), 'a language with no spec module: nil')
    eq(nil, expr.spec_module(nil)); eq(nil, expr.spec_module(''))
    local okf, err = with_broken_lua_spec(function () return expr.spec_module('lua') end)
    eq(false, okf, 'a spec that raised on load is broken, not absent')
    ok(tostring(err):find('a broken spec', 1, true), tostring(err))
    -- a spec whose OWN dependency is missing: the not-found message names the dependency, not the spec
    okf, err = with_broken_lua_spec(function () return expr.spec_module('lua') end,
        "module 'cartograph.spec.lua_helpers' not found: no field package.preload['cartograph.spec.lua_helpers']")
    eq(false, okf, 'a missing DEPENDENCY of the spec is not the spec being absent')
    ok(tostring(err):find('lua_helpers', 1, true), tostring(err))
    eq(require('cartograph.spec.lua'), ts.spec.lua, 'and the real table is back, the registry\'s own object')
end)

test('hoistsetup: a spec that RAISES stops the plan by name — never an empty spec (CART-1156)', function ()
    if not has_lua() then skip 'no lua parser' end
    local redundancy = require 'cartograph.redundancy'
    local hoistsetup = require 'cartograph.hoistsetup'
    local d = vim.fn.tempname(); vim.fn.mkdir(d, 'p')
    local FIX = vim.fn.getcwd() .. '/tests/fixtures/redundancy/plain'
    for _, f in ipairs(vim.fn.readdir(FIX)) do vim.fn.writefile(vim.fn.readfile(FIX .. '/' .. f), d .. '/' .. f) end
    store.ingest(ts.extract(d))
    ok(hoistsetup.plan(store), 'the fixture plans with the real spec')
    -- (the analysis runs with the real spec — redundancy has its own pin — and the spec breaks before the WRITE step reads it)
    local real, spec = redundancy.analyze, require('cartograph.spec.lua')
    redundancy.analyze = function (...)
        package.loaded['cartograph.spec.lua'] = spec
        local r = real(...)
        package.loaded['cartograph.spec.lua'] = nil -- (the next require reaches the broken loader)
        return r
    end
    local okf, err = with_broken_lua_spec(function () return hoistsetup.plan(store) end)
    redundancy.analyze = real
    vim.fn.delete(d, 'rf')
    eq(false, okf, 'the plan did not run on an empty spec')
    ok(tostring(err):find('a broken spec', 1, true), tostring(err))
end)

test('loopcost: a spec that RAISES stops the analysis by name — never "no spec" (CART-1156)', function ()
    if not has_lua() then skip 'no lua parser' end
    local loopcost = require 'cartograph.loopcost'
    local data = ts.extract(vim.fn.getcwd() .. '/tests/fixtures/loopcost')
    store.ingest(data)
    local okf, err = with_broken_lua_spec(function () return loopcost.analyze(store, data) end)
    eq(false, okf, 'the analysis did not run blind')
    ok(tostring(err):find('a broken spec', 1, true), tostring(err))
end)

test('clones: a spec that RAISES stops a pair\'s analysis by name — never "no import verb" (CART-1156)', function ()
    if not has_lua() then skip 'no lua parser' end
    local clones = require 'cartograph.clones'
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    local body = '  local out = load(src)\n  for _, v in ipairs(out) do out[#out + 1] = %s(v) end\n  local n = count(out)\n  persist(out)\n  return n'
    for name, tag in pairs({ first = 'tag', second = 'mark' }) do
        local fd = assert(io.open(root .. '/' .. name .. '.lua', 'w'))
        fd:write(('local function %s(src)\n%s\nend\nreturn %s\n'):format(name, body:format(tag), name)); fd:close()
    end
    store.ingest(ts.extract(root))
    local p = clones.near(store, { max_dist = 4, min_rows = 3, min_shared = 1 })[1]
    ok(p, 'a near-clone pair')
    ok(clones.analyze_pair(p, store), 'analysed with the real spec')
    local okf, err = with_broken_lua_spec(function () return clones.extract_proposal(p, store) end)
    vim.fn.delete(root, 'rf')
    eq(false, okf, 'the pair was not analysed blind')
    ok(tostring(err):find('a broken spec', 1, true), tostring(err))
end)

test('planguards: cartograph\'s own spec that fails to load is SAID — a no-claim naming the error, never a silent pass (CART-1156)', function ()
    if not has_lua() then skip 'no lua parser' end
    local pg = require 'cartograph.planguards'
    local okf, rows = with_broken_lua_spec(function ()
        return pg.GUARDS.parses(nil, nil, { ['a.lua'] = 'local x = 1\n' }, { ['a.lua'] = 'local x = 2\n' })
    end)
    ok(okf, 'the guard survives the file it guards (CART-1559): ' .. tostring(rows))
    eq(1, #rows)
    eq(pg.NO_CLAIM, rows[1].verdict, vim.inspect(rows[1]))
    ok(tostring(rows[1].why):find('a broken spec', 1, true), 'the error is named: ' .. tostring(rows[1].why))
    -- and with the real spec the same edit passes (the no-claim is the broken spec's, not the edit's)
    eq(pg.PASS, pg.GUARDS.parses(nil, nil, { ['a.lua'] = 'local x = 1\n' }, { ['a.lua'] = 'local x = 2\n' })[1].verdict)
end)
