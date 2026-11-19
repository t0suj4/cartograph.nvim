-- CART-2158: a member call through a BASIS table. algebra/derive.lua's `B.eq(x, y)`: B is a file-level local that
-- `D.apply_to(M, which)` binds to a fresh table and fills over a constant list of names — `for _, k in ipairs(ALLOWED) do
-- rawset(B, k, M[k]) end` — so B.eq is the eq of the module apply_to is handed. The extractor records the basis on the
-- filling function (n.basis) and what each identifier argument holds where it is a module (c.aval); the `basis` pass
-- links `B.x` to that module's unique x when every call site agrees on the module, hedged where a site is a name guess.

local ts = require 'cartograph.providers.treesitter'

local function tree(files)
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    for rel, text in pairs(files) do
        local dir = (root .. '/' .. rel):match('^(.*)/[^/]+$')
        vim.fn.mkdir(dir, 'p')
        local fd = assert(io.open(root .. '/' .. rel, 'w')); fd:write(text); fd:close()
    end
    return root
end

local CORE = 'alg/core.lua::M.eq@1'
-- (two modules define eq and show: a bare name join cannot pick)
local function base(drv, callers, own)
    local t = {
        -- (own: core hands its OWN module table too, as algebra/core.lua does under DERIVE)
        ['alg/core.lua'] = 'local M = {}\nfunction M.eq(a, b) return a == b end\nfunction M.show(a) return tostring(a) end\nfunction M.extra() return 1 end\n'
            .. (own and "if os.getenv('X') then require('drv').apply_to(M) end\n" or '') .. 'return M\n',
        -- (apply_to and load are not unique: a bare name join cannot link them, the require binding does)
        ['other.lua'] = 'local M = {}\nfunction M.eq(a, b) return rawequal(a, b) end\nfunction M.show(a) return "" end\n'
            .. 'function M.apply_to() end\nfunction M.load() end\nreturn M\n',
        ['alg.lua'] = "local M = {}\nfunction M.load() return require('alg.core') end\nreturn M\n",
        ['drv.lua'] = drv,
    }
    for k, v in pairs(callers) do t[k] = v end
    return t
end
local DRV = table.concat({
    'local D = {}',
    'local B',
    "local ALLOWED = { 'eq', 'show' }",
    'function D.same(x, y) return B.eq(x, y) end',      -- 3
    'function D.str(x) return B.show(x) end',           -- 4
    'function D.ext() return B.extra() end',            -- 5: not in the list
    'function D.apply_to(M)',
    '    B = setmetatable({}, { __index = function () error("no") end })',
    '    for _, k in ipairs(ALLOWED) do rawset(B, k, M[k]) end',
    'end',
    'return D' }, '\n') .. '\n'

local function bys(d, file)
    local out = {}
    for _, c in ipairs(d.calls) do
        if c.file == (file or 'drv.lua') and c.full and c.full:match('^B[.:]') then out[c.line] = { to = c.to, inf = c.inferred or false, prov = c.prov } end
    end
    return out
end

test('lua: a member call through a basis table filled from a module reaches that module\'s def (CART-2158)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = tree(base(DRV, {
        -- the module's own table, a loader local, and a parameter whose one caller passes a loader local
        ['alg/boot.lua'] = "local M = require('alg.core')\nreturn function () end\n",
        -- (inline requires: module_alias links them unhedged — a `local D = require('drv')` site is linked by the base
        -- resolver's guess that module_alias leaves hedged, CART-2160)
        ['u1.lua'] = "local A = require('alg').load()\nrequire('drv').apply_to(A)\n",
        ['u2.lua'] = "local function tap(A) require('drv').apply_to(A) end\nlocal A2 = require('alg').load()\ntap(A2)\n",
    }, true))
    local d = ts.extract(root)
    local got = bys(d)
    eq(CORE, got[3] and got[3].to, vim.inspect(got))
    eq(true, got[3].inf, 'hedged: the sites the graph sees may not be all of them')
    eq('basis', got[3].prov)
    eq('alg/core.lua::M.show@2', got[4].to)
    ok(got[5] and got[5].prov ~= 'basis', 'a name outside the list is not the basis\'s (the unique name\'s guess stays)')
    -- relink runs the same pass
    d.root = root
    for _, c in ipairs(d.calls) do c.to, c.prov, c.refused, c.inferred, c.ext = nil, nil, nil, nil, nil end
    local keep = {}
    for _, e in ipairs(d.edges) do if e.kind ~= 'ref' then keep[#keep + 1] = e end end
    d.edges = keep
    ts.relink(d)
    eq(CORE, bys(d)[3].to, 'relink')
    vim.fn.delete(root, 'rf')
end)

test('lua: a basis claim needs every call site to agree on a module, and the shape exactly (CART-2158)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local function run(drv, callers)
        local root = tree(base(drv, callers))
        local d = ts.extract(root)
        vim.fn.delete(root, 'rf')
        return bys(d)[3] or {}
    end
    -- (an inline require: module_alias links the site unhedged, so a hedge below is the rule's own)
    local U = "local A = require('alg').load()\nrequire('drv').apply_to(A)\n"
    -- the control
    local c0 = run(DRV, { ['u.lua'] = U })
    eq(CORE, c0.to, 'control')
    -- two sites, two modules (both classified): neither
    eq('refused', run(DRV, { ['u.lua'] = U, ['v.lua'] = "local O = require('other')\nrequire('drv').apply_to(O)\n" }).prov or 'refused', 'two modules')
    -- a parameter whose function's callers hand it two modules: neither
    eq('refused', run(DRV, { ['u.lua'] = "local function tap(A) require('drv').apply_to(A) end\nlocal A1 = require('alg').load()\ntap(A1)\nlocal O = require('other')\ntap(O)\n" }).prov or 'refused', 'a parameter, two modules')
    -- a site whose argument is no module: no claim
    ok(run(DRV, { ['u.lua'] = U, ['v.lua'] = "local D = require('drv')\nD.apply_to({})\nlocal T = {}\nD.apply_to(T)\n" }).to ~= CORE, 'an unclassified site')
    -- no call site at all: no claim
    ok(run(DRV, {}).to ~= CORE, 'no site')
    -- B written elsewhere
    ok(run(DRV:gsub('function D.str%(x%) return B.show%(x%) end', 'function D.str(x) B.eq = print end'), { ['u.lua'] = U }).to ~= CORE, 'a write into B')
    -- B escapes as a value
    ok(run(DRV:gsub('function D.str%(x%) return B.show%(x%) end', 'function D.str(x) return B end'), { ['u.lua'] = U }).to ~= CORE, 'B escapes')
    -- the list mutated
    ok(run(DRV:gsub('function D.str%(x%) return B.show%(x%) end', "function D.str(x) table.insert(ALLOWED, 'x') end"), { ['u.lua'] = U }).to ~= CORE, 'the list escapes')
    -- a non-literal list
    ok(run(DRV:gsub("local ALLOWED = { 'eq', 'show' }", "local ALLOWED = { 'eq', show }"), { ['u.lua'] = U }).to ~= CORE, 'a non-literal name')
    -- the parameter rebound in the filling function
    ok(run(DRV:gsub('    B = setmetatable', "    M = require('other')\n    B = setmetatable"), { ['u.lua'] = U }).to ~= CORE, 'P rebound')
    -- read key is not the write key
    ok(run(DRV:gsub('rawset%(B, k, M%[k%]%)', 'rawset(B, k, M.eq)'), { ['u.lua'] = U }).to ~= CORE, 'another value')
    -- the filler handed as a VALUE runs at a site the pass never sees: why every basis link is hedged
    local v = run(DRV, { ['u.lua'] = U, ['x.lua'] = "local A = require('alg').load()\npcall(require('drv').apply_to, A)\n" })
    eq(CORE, v.to); eq(true, v.inf, 'hedged')
end)

test('lua: a basis call in another function whose B is a different binder is not the basis\'s (CART-2158)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local drv = DRV:gsub('function D.str%(x%) return B.show%(x%) end', 'function D.str(B, x) return B.show(x) end')
    local root = tree(base(drv, { ['u.lua'] = "local D = require('drv')\nlocal A = require('alg').load()\nD.apply_to(A)\n" }))
    local got = bys(ts.extract(root))
    vim.fn.delete(root, 'rf')
    eq(CORE, got[3].to)
    ok(got[4].to ~= 'alg/core.lua::M.show@2', 'a parameter B: ' .. tostring(got[4].to))
end)

test('lua: the basis fields survive parallel extraction (CART-2158)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local par = require 'cartograph.parallel'
    local root = tree(base(DRV, {
        ['u1.lua'] = "local A = require('alg').load()\nrequire('drv').apply_to(A)\n",
        ['u2.lua'] = "local function tap(A) require('drv').apply_to(A) end\nlocal A2 = require('alg').load()\ntap(A2)\n",
    }, true))
    local seq = bys(ts.extract(root))
    local got, notes = nil, {}
    par.extract(root, { workers = 2, batch = 1, on_note = function (m) notes[#notes + 1] = m end, on_done = function (d) got = d end })
    vim.wait(120000, function () return got ~= nil end, 50)

    ok(got and got._ipc_bytes ~= nil, 'parallel ran WORKERS, not the inline fallback (CART-2175)')
    ok(got, 'parallel finished (' .. table.concat(notes, '; ') .. ')')
    if got._callstore then got.calls = require('cartograph.rescols').materialize(got._callstore); got._callstore = nil end
    eq(CORE, seq[3].to)
    eq(seq, bys(got), 'parallel agrees')
    vim.fn.delete(root, 'rf')
end)

-- (an EARLY-CUTOFF relink re-resolves only the refreshed files' calls, CART-1439: the basis reads every call site of the
-- filler, which live in OTHER files — the pass is `whole`, so a refresh of drv.lua alone keeps B.eq's link; so is the
-- loader, whose producing call may sit in another file)
test('lua: a refresh of the basis file alone keeps its links (early-cutoff relink, CART-2158)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = tree(base(DRV, {
        ['u1.lua'] = "local A = require('alg').load()\nrequire('drv').apply_to(A)\n",
    }))
    local d = ts.extract(root)
    eq(CORE, bys(d)[3].to, 'extract')
    d.root = root
    for _, c in ipairs(d.calls) do
        if c.file == 'drv.lua' then c.to, c.prov, c.refused, c.inferred, c.ext = nil, nil, nil, nil, nil end
    end
    ts.relink(d, { ['drv.lua'] = true }, { only = { ['drv.lua'] = true }, names = {} })
    eq(CORE, bys(d)[3].to, 'a relink of drv.lua only')
    vim.fn.delete(root, 'rf')
end)
