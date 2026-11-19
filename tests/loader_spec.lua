-- CART-1406: a member call through a module LOADER's return value. `local A = require('cartograph.algebra').load();
-- A.eq(x, y)` — load() returns `require('cartograph.algebra.core')`'s module through a `pcall(require, …)` local and an
-- upvalue cache, so `eq` (a name many modules define) was refused ambiguous: edges_callers(algebra/core.lua::M.eq) saw
-- the algebra's own callers and none of its users. The lua spec now proves what a receiver holds where it is a module
-- (c.rmod / c.rcall) and what a function returns so (n.retmod / n.retcall); the `loader` pass follows a producing call
-- through its own receiver's module or a binding-made link, never a name guess.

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

-- (two modules define `eq`: a bare name join cannot pick, so only the loader can)
local BASE = {
    ['alg/core.lua'] = 'local M = {}\nfunction M.eq(a, b) return a == b end\nfunction M.only_core() return 1 end\nreturn M\n',
    ['other.lua'] = 'local M = {}\nfunction M.eq(a, b) return rawequal(a, b) end\nreturn M\n',
    ['alg.lua'] = table.concat({
        'local M = {}',
        'local loaded',
        'function M.load()',
        '    if loaded then return loaded end',
        "    local ok, A = pcall(require, 'alg.core')",
        '    if not ok then return nil, A end',
        '    loaded = A',
        '    return A',
        'end',
        "function M.direct() return require('alg.core') end",
        "function M.two(k) if k then return require('alg.core') end return require('other') end",
        "function M.field() return require('alg.core').sub end",
        'return M' }, '\n') .. '\n',
}

local function with(extra)
    local f = vim.deepcopy(BASE)
    for k, v in pairs(extra) do f[k] = v end
    return f
end

-- line -> 'to' | 'refused:<rule>' for the `eq` calls of u.lua
local function eqs(d)
    local out = {}
    for _, c in ipairs(d.calls) do
        if c.file == 'u.lua' and c.callee == 'eq' then
            out[c.line] = c.to or (c.refused and ('refused:' .. c.refused.rule)) or 'none'
        end
    end
    return out
end

local CORE = 'alg/core.lua::M.eq@1'

test('lua: a member call through a loader\'s result reaches the module it returns (CART-1406)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = tree(with({ ['u.lua'] = table.concat({
        'local function f(x, y)',
        "    local A = require('alg').load()",               -- 1
        '    return A.eq(x, y)',                              -- 2: a local bound to the loader's result
        'end',
        "local function A2() return assert(require('alg').load()) end",
        'local function g(x) return A2().eq(x, x) end',       -- 5: a wrapper's result
        "local function h(x) return require('alg').direct().eq(x, x) end", -- 6: inline
        "local D = require('alg').direct()",
        'local function k(x) return D.eq(x, x) end',          -- 8: a file-level local
        "local function m(x) return require('alg').load():eq(x) end", -- 9: a method call on it
        'return { f = f, g = g, h = h, k = k, m = m }' }, '\n') .. '\n' }))
    local d = ts.extract(root)
    local got = eqs(d)
    for _, l in ipairs({ 2, 5, 6, 8, 9 }) do eq(CORE, got[l], 'line ' .. l .. ': ' .. vim.inspect(got)) end
    local prov
    for _, c in ipairs(d.calls) do if c.file == 'u.lua' and c.line == 2 and c.callee == 'eq' then prov = c.prov end end
    eq('loader', prov, 'its provenance')
    -- (a ref edge carries it: the ticket's instrument, edges_callers)
    local callers = {}
    for _, e in ipairs(d.edges) do if e.kind == 'ref' and e.to == CORE then callers[e.from] = true end end
    for _, fn in ipairs({ 'u.lua::f@0', 'u.lua::g@5', 'u.lua::h@6', 'u.lua::k@8', 'u.lua::m@9' }) do ok(callers[fn], fn .. ' calls core.eq') end
    -- relink runs the same pass over the call columns
    d.root = root
    for _, c in ipairs(d.calls) do c.to, c.prov, c.refused, c.inferred, c.ext = nil, nil, nil, nil, nil end
    local keep = {}
    for _, e in ipairs(d.edges) do if e.kind ~= 'ref' then keep[#keep + 1] = e end end
    d.edges = keep
    ts.relink(d)
    local re = eqs(d)
    for _, l in ipairs({ 2, 5, 6, 8, 9 }) do eq(CORE, re[l], 'relink, line ' .. l) end
    vim.fn.delete(root, 'rf')
end)

test('lua: a loader claim needs every binding and every return to agree, an unshadowed builtin, and a binding (CART-1406)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    -- (one file per case: a file that itself requires 'other' narrows a bare `eq` to it by import, another rule)
    local cases = {
        two = "local function f(x) local A = require('alg').two(x); return A.eq(x, x) end\nreturn f\n",
        field = "local function f(x) local S = require('alg').field(); return S.eq(x, x) end\nreturn f\n",
        reassigned = "local function f(x) local A = require('alg').load(); A = {}; return A.eq(x, x) end\nreturn f\n",
        param = 'local function f(A) return A.eq(1, 2) end\nreturn f\n',
        nameonly = 'local function f(x) local A = X.mk(); return A.eq(x, x) end\nreturn f\n',
        cycle = 'local function c1() return c2() end\nfunction c2() return c1() end\nlocal function f(x) return c1().eq(x, x) end\nreturn f\n',
        shadowed = "local assert = function () return {} end\nlocal function W() return assert(require('alg').load()) end\n"
            .. 'local function f(x) return W().eq(x, x) end\nreturn f\n',
        control = "local function f(x) local A = require('alg').load(); return A.eq(x, x) end\nreturn f\n",
        -- (a `function A()` statement in the declaring scope rebinds A to a function: no module — nested, as here, it is
        -- one of the scope's assignments; at the scope's own level it is the nearest binding)
        fnstmt = "local A = require('alg').load()\nlocal function g() function A() end end\nlocal function f(x) return A.eq(x, x) end\nreturn { f, g }\n",
        fnstmt2 = "local A = require('alg').load()\nfunction A() end\nlocal function f(x) return A.eq(x, x) end\nreturn f\n",
    }
    -- (a GLOBAL table's loader: the name join links X.mk() — inferred — and a guess is never followed)
    local files = { ['mk.lua'] = "X = {}\nfunction X.mk() return require('alg.core') end\n" }
    for k, v in pairs(cases) do files['c_' .. k .. '.lua'] = v end
    local root = tree(with(files))
    local d = ts.extract(root)
    local got = {}
    for _, c in ipairs(d.calls) do
        local k = c.file:match('^c_(%w+)%.lua$')
        if k and c.callee == 'eq' then got[k] = c.to or (c.refused and ('refused:' .. c.refused.rule)) or 'none' end
    end
    for k in pairs(cases) do
        eq(k == 'control' and CORE or 'refused:ambiguous', got[k], k .. ': ' .. vim.inspect(got))
    end
    -- (a function-local loader binding is its own: the file-level `A = require('other')` alias belongs to the file's A
    -- binder — module_alias's map was file-flat and linked this call to other.lua until CART-2157)
    local root2 = tree(with({ ['c_flat.lua'] = "local A = require('other')\n"
        .. "local function f(x) local A = require('alg').load(); return A.eq(x, x) end\nreturn { A, f }\n" }))
    local seen
    for _, c in ipairs(ts.extract(root2).calls) do
        if c.file == 'c_flat.lua' and c.callee == 'eq' then seen = true; eq(CORE, c.to, 'f\'s own A'); eq('loader', c.prov) end
    end
    ok(seen, 'the call is in the graph')
    vim.fn.delete(root2, 'rf')
    vim.fn.delete(root, 'rf')
end)
test('lua: a member the loader\'s module does not define, and a sibling binding of the same name, stay as they were (CART-1406)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = tree(with({ ['u.lua'] = table.concat({
        "local function f(x) local A = require('alg').load(); return A.eq(x, x) end",
        'local function g(A) return A.eq(1, 2) end',     -- 1: the same NAME, a parameter here
        "local function h(x) local A = require('alg').load(); return A.missing(x) end", -- 2: no such member
        "local function k(x) return require('alg').load().only_core() end",             -- 3: a unique name already
        'return { f, g, h, k }' }, '\n') .. '\n' }))
    local d = ts.extract(root)
    local got = eqs(d)
    eq(CORE, got[0])
    eq('refused:ambiguous', got[1], 'the parameter of the same name is not the loader\'s')
    for _, c in ipairs(d.calls) do
        if c.file == 'u.lua' and c.callee == 'missing' then eq(nil, c.to, 'no member, no link') end
        if c.file == 'u.lua' and c.callee == 'only_core' then
            eq('alg/core.lua::M.only_core@2', c.to)
            -- (the name join guessed it first; the loader's proof confirms it, CART-2163)
            eq(nil, c.inferred, 'a unique name the loader proves is confirmed')
        end
    end
    vim.fn.delete(root, 'rf')
end)

test('lua: the loader fields survive parallel extraction (CART-1406)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local par = require 'cartograph.parallel'
    local root = tree(with({ ['u.lua'] = table.concat({
        "local function f(x, y) local A = require('alg').load(); return A.eq(x, y) end",
        "local function A2() return assert(require('alg').load()) end",
        'local function g(x) return A2().eq(x, x) end',
        'return { f = f, g = g }' }, '\n') .. '\n' }))
    local seq = eqs(ts.extract(root))
    local got, notes = nil, {}
    par.extract(root, { workers = 2, batch = 1, on_note = function (m) notes[#notes + 1] = m end, on_done = function (d) got = d end })
    vim.wait(120000, function () return got ~= nil end, 50)

    ok(got and got._ipc_bytes ~= nil, 'parallel ran WORKERS, not the inline fallback (CART-2175)')
    ok(got, 'parallel finished (' .. table.concat(notes, '; ') .. ')')
    if got._callstore then got.calls = require('cartograph.rescols').materialize(got._callstore); got._callstore = nil end
    eq(CORE, seq[0]); eq(CORE, seq[2])
    eq(seq, eqs(got), 'parallel agrees')
    vim.fn.delete(root, 'rf')
end)
