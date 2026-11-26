-- CART-1775 tier 2 (flowpath D19, FLOW-0051 / FLOW-0052): when a setfenv may target a tree closure, the dump is solved
-- again with ENVIRONMENTS THROUGH THE CLOSURE SLOT ENVK (104): each file chunk runs as a closure init makes (slot = _G)
-- and calls; a closure takes its creator's environment when made; a global read / write goes through the running
-- function's slot; setfenv(f, t) / setfenv(1, t) store the slot, getfenv(f) / getfenv(1) read it. Levels >= 2, a
-- tail-called setfenv / getfenv, and a function argument that may hold anything but a tree closure keep their gaps.
-- A fixed-env tree's dump is unchanged.
--
-- The checks: the IR the translation must produce, the SOLUTION it must hold (ns gets `y`, `y`'s slot gets ns), the
-- transcribed checker (cartograph.flowcheck) closed — and a CUT: the solution with the flowed object removed is NOT
-- closed, so the IR really forces it (a vacuous translation would pass a closed check).

local ts = require 'cartograph.providers.treesitter'
local store = require 'cartograph.store'
local flowtype = require 'cartograph.flowtype'
local flowcheck = require 'cartograph.flowcheck'

local function dump(files)
    local root = vim.fn.tempname()
    for rel, src in pairs(files) do
        local fd = assert(io.open((vim.fn.mkdir(root, 'p') and root) .. '/' .. rel, 'w')); fd:write(src); fd:close()
    end
    store.ingest(ts.extract(root))
    local R = flowtype.solve(store, { open = false, dump = true })
    vim.fn.delete(root, 'rf')
    return vim.json.decode(R.dump)
end

local ENVK = 104
local function site(D, label) for _, s in ipairs(D.sites) do if s.label == label then return s end end end
local function cell(D, o, f)
    for _, r in ipairs(D.solution.h) do if r[1] == o and r[2] == f then return r[3] end end
    return {}
end
local function has(l, x) for _, y in ipairs(l) do if y == x then return true end end return false end
local function fnof(D, id) for _, F in ipairs(D.functions) do if F.id == id then return F end end end
local function fid(D, name) for i, n in ipairs(D.names.fields) do if n == name then return i - 1 end end end
local function gaps(D) local g = {}; for _, x in ipairs(D.gaps) do g[x.kind] = (g[x.kind] or 0) + 1 end; return g end
local function closed(D) return flowcheck.check(D).failed end

-- R43, the corpora's shape (Prat-3.0's "Isolate the environment"): a chunk's top-level setfenv(1, ns)
local R43 = {
    ['a.lua'] = 'function x() return 2 end\n',
    ['b.lua'] = 'local ns = setmetatable({}, { __index = _G })\nsetfenv(1, ns)\nfunction y() return x() end\ny()\nreturn ns\n',
}

test('fenvk: a chunk\'s setfenv(1, ns) — the chunk runs as a closure, `function y()` lands in ns with ns in its slot, its global read goes through the slot (CART-1775)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local D = dump(R43)
    ok(D.contracts.clauses['env-slot'], 'the env-slot clause is stated')
    eq(nil, D.contracts.clauses['fixed-env'], 'and fixed-env is not')
    eq(nil, gaps(D).setfenv, 'no setfenv gap')
    eq('<env>', D.names.fields[ENVK + 1], 'the slot is named')
    -- (the chunk's closure: a site of its own, made, given _G and called by init)
    local cb = site(D, 'chunk:b.lua')
    ok(cb and cb.kind == 'function', 'chunk:b.lua is a function site')
    -- (in a function of its own: the checker knows init by its shape — outsideFree)
    local boot
    for _, F in ipairs(D.functions) do if D.names.functions[F.id + 1] == 'envk:boot' then boot = F end end
    ok(boot, 'an envk:boot function')
    local made, slot, called
    for _, i in ipairs(boot.body) do
        if i[1] == 'new' and i[3] == cb.id then made = i[2] end
        if i[1] == 'storeRaw' and i[2] == made and i[3] == ENVK then slot = true end
        if i[1] == 'call' and i[3] == made then called = true end
    end
    ok(made and slot and called, 'boot: new / storeRaw ENVK _G / call of the chunk')
    -- (y: `load e self ENVK`, then its global x read through e)
    local y = site(D, 'b.lua::y@2')
    local yf = fnof(D, y.fn)
    eq({ 'load', yf.body[1][2], yf.self, ENVK }, yf.body[1], 'y begins with its environment')
    eq({ 'load', yf.body[2][2], yf.body[1][2], fid(D, 'x') }, yf.body[2], 'and reads x through it')
    -- (the solution: ns holds y, y's slot holds ns and _G)
    local ns = site(D, 'tbl:b.lua:0:24')
    ok(has(cell(D, ns.id, fid(D, 'y')), y.id), 'ns.y is y')
    ok(has(cell(D, y.id, ENVK), ns.id), 'y\'s slot holds ns')
    ok(has(cell(D, cb.id, ENVK), ns.id), 'the chunk\'s slot holds ns')
    eq(0, closed(D), 'closed')
    -- (the CUT: y's slot without ns is not closed — the inheriting storeRaw forces it)
    for _, r in ipairs(D.solution.h) do
        if r[1] == y.id and r[2] == ENVK then
            local l = {}; for _, o in ipairs(r[3]) do if o ~= ns.id then l[#l + 1] = o end end; r[3] = l
        end
    end
    ok(closed(D) > 0, 'cut: y\'s slot without ns is refused')
end)

test('fenvk: setfenv(f, t) is `storeRaw f ENVK t`; f\'s global read sees t.x; a cut of t from f\'s slot is refused (CART-1775, R42)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local D = dump({ ['a.lua'] = 'local t = { x = function () return 1 end }\nfunction x() return 2 end\nlocal function f() return x() end\nsetfenv(f, t)\nreturn f()\n' })
    eq(nil, gaps(D).setfenv)
    local f, t, tx = site(D, 'a.lua::f@2'), site(D, 'tbl:a.lua:0:10'), site(D, 'a.lua::x@0')
    local stored
    for _, F in ipairs(D.functions) do
        for _, i in ipairs(F.body) do
            if i[1] == 'storeRaw' and i[3] == ENVK then
                for _, r in ipairs(D.solution.v) do if r[1] == i[4] and has(r[2], t.id) then stored = true end end
            end
        end
    end
    ok(stored, 'a storeRaw ENVK of t')
    ok(has(cell(D, f.id, ENVK), t.id), 'f\'s slot holds t')
    -- (f's call of x may start t.x — the environment's own)
    local ff = fnof(D, f.fn)
    local callee
    for _, i in ipairs(ff.body) do if i[1] == 'call' then callee = i[3] end end
    local cv = {}
    for _, r in ipairs(D.solution.v) do if r[1] == callee then cv = r[2] end end
    ok(has(cv, tx.id), 'f\'s x() may start t.x')
    eq(0, closed(D))
    for _, r in ipairs(D.solution.h) do
        if r[1] == f.id and r[2] == ENVK then local l = {}; for _, o in ipairs(r[3]) do if o ~= t.id then l[#l + 1] = o end end; r[3] = l end
    end
    ok(closed(D) > 0, 'cut: f\'s slot without t is refused')
end)

test('fenvk: an environment chains as a table — __index to another table, __newindex runs for a global write (CART-1775)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local D = dump({ ['a.lua'] = table.concat({
        'local other = { x = function () return 1 end }',
        'local sink',
        'local env = setmetatable({}, { __index = other, __newindex = function (t, k, v) sink = v end })',
        'local function f() y = function () end; return x() end',
        'setfenv(f, env)',
        'return f(), sink' }, '\n') .. '\n' })
    eq(nil, gaps(D).setfenv)
    eq(0, closed(D), 'closed')
    local f, ox = site(D, 'a.lua::f@3'), site(D, 'a.lua::x@0')
    local ff = fnof(D, f.fn)
    local callee
    for _, i in ipairs(ff.body) do if i[1] == 'call' then callee = i[3] end end
    local cv = {}
    for _, r in ipairs(D.solution.v) do if r[1] == callee then cv = r[2] end end
    ok(has(cv, ox.id), 'x() reaches other.x through env\'s __index')
    -- (the write: a store through the slot — the core runs env's __newindex for it)
    local stores = 0
    for _, i in ipairs(ff.body) do if i[1] == 'store' and i[2] == ff.body[1][2] and i[3] == fid(D, 'y') then stores = stores + 1 end end
    eq(1, stores, 'y = … is a store through f\'s environment')
end)

test('fenvk: getfenv(f) / getfenv(1) read the slot; a tail-called setfenv, level 2, and loaded code keep their gaps (CART-1775, FLOW-0052)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local D = dump({ ['a.lua'] = table.concat({
        'local function f() return z end',
        'setfenv(f, { z = 1 })',
        'local e1 = getfenv(f)',
        'local function g() local e = getfenv(1); return e end',
        'return e1, g()' }, '\n') .. '\n' })
    eq(nil, gaps(D).getfenv, 'getfenv(f) of a tree closure, getfenv(1): no gap')
    local loads = 0
    for _, F in ipairs(D.functions) do for _, i in ipairs(F.body) do if i[1] == 'load' and i[4] == ENVK and i[3] ~= F.self then loads = loads + 1 end end end
    eq(1, loads, 'getfenv(f) is `load x f ENVK`')
    eq(0, closed(D))
    -- (gaps that stay)
    local cases = {
        { 'local function h() return setfenv(1, {}) end\nh()\nreturn h\n', 'setfenv', 'a TAIL-called setfenv: on LuaJIT / nvim it sets the CALLER' },
        { 'local function h() setfenv(2, {}) end\nh()\nreturn h\n', 'setfenv', 'level 2' },
        { 'local function f() return z end\nsetfenv(f, {})\nlocal g = loadstring(tostring(1))\nlocal e = getfenv(g)\nreturn e\n', 'getfenv', 'getfenv of loaded code (not a tail call)' },
        { 'local function f() return z end\nsetfenv(f, {})\nlocal function h() return getfenv(1) end\nreturn h()\n', 'getfenv', 'a TAIL-called getfenv' },
    }
    for _, c in ipairs(cases) do
        local D2 = dump({ ['a.lua'] = c[1] })
        ok(gaps(D2)[c[2]], c[3] .. ': ' .. vim.inspect(gaps(D2)))
    end
end)

-- (CART-2314: the plain solve reads a tail-called setfenv(1, t) as any function's environment and records it as such —
-- not level 1 — so a tree whose ONLY setfenv is a tail call is not re-solved through the slot: envk would gap it anyway.
-- The plain dump keeps the gap and withholds fixed-env)
test('fenvk: a tail-called setfenv alone asks no envk re-solve; the plain dump keeps its gap (CART-2314)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local D = dump({ ['a.lua'] = 'local function h() return setfenv(1, { z = 1 }) end\nh()\nreturn h\n' })
    eq(nil, D.contracts.clauses['env-slot'], 'a plain dump, not the envk one')
    ok(gaps(D).setfenv, 'the setfenv gap: ' .. vim.inspect(gaps(D)))
    eq(nil, D.contracts.clauses['fixed-env'], 'fixed-env withheld')
end)

test('fenvk: a fixed-env tree is dumped as before — no slot name, no chunk sites, fixed-env stated (CART-1775)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local D = dump({ ['a.lua'] = 'local g = loadstring(tostring(1))\nsetfenv(g, {})\nfunction x() return 1 end\nreturn x()\n' })
    ok(D.contracts.clauses['fixed-env'], 'fixed-env')
    eq(nil, D.contracts.clauses['env-slot'])
    ok(D.names.fields[ENVK + 1] == nil or D.names.fields[ENVK + 1] == vim.NIL, 'no slot name')
    eq(nil, site(D, 'chunk:a.lua'), 'no chunk site')
end)

test('fenvk: boot runs FILE chunks only — a literal load\'s chunk runs when its function is called, never by boot (CART-1775, D30)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local D = dump({ ['a.lua'] = 'local g = loadstring("return 1")\nlocal function f() return x end\nsetfenv(f, {})\nreturn f(), g()\n' })
    ok(D.contracts.clauses['env-slot'], 'an envk dump')
    local labels = {}
    for _, s in ipairs(D.sites) do if s.label:find('^chunk:') then labels[#labels + 1] = s.label end end
    eq({ 'chunk:a.lua' }, labels, 'one chunk site: the file\'s')
    eq(0, closed(D))
end)
