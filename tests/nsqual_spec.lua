-- CART-2148: a C++ namespace-qualified call `Math::Rand()` was never linked by the call resolver. spec.cpp sets
-- dot_calls_are_methods, so a dotted (`::`) call admitted only METHOD candidates, and the free function declared in
-- `namespace Math` — its one candidate — was refused `blocked`. colobot's 1,005 Rand sites linked only through the
-- mention walk's bare-name index (CART-2145). A def now records its namespace path (spec.def_namespace -> n.nsp) and a
-- qualified call admits the free function of the namespace it names.

local ts = require 'cartograph.providers.treesitter'

local FILES = {
    ['m.h'] = table.concat({
        'namespace Math {',
        'inline float Rand() { return 0; }',
        'namespace In { int Deep() { return 1; } }',
        '}',
        'int Glob() { return 2; }',
        'namespace Other { float Rand2() { return 3; } }' }, '\n') .. '\n',
    ['u.cpp'] = table.concat({
        '#include "m.h"',
        'float f() { return Math::Rand() * 2; }',
        'int h() { return ::Glob() + Math::In::Deep(); }',
        'float k() { return Math::Rand2(); }' }, '\n') .. '\n',
}
local function tree()
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    for rel, text in pairs(FILES) do
        local fd = assert(io.open(root .. '/' .. rel, 'w')); fd:write(text); fd:close()
    end
    return root
end
local function by_line(d)
    local out = {}
    for _, c in ipairs(d.calls) do
        if c.file == 'u.cpp' then
            out[#out + 1] = c.line .. ' ' .. c.callee .. ' ' .. (c.to or ('refused:' .. tostring(c.refused and c.refused.rule)))
        end
    end
    table.sort(out)
    return out
end
local WANT = {
    '1 Rand m.h::Rand@1',
    '2 Deep m.h::Deep@2',
    '2 Glob m.h::Glob@4',
    '3 Rand2 refused:blocked', -- Rand2 is Other's, not Math's
}

test('c++: a namespace-qualified call names the free function of that namespace (CART-2148)', function ()
    if not parser_available('cpp') then skip 'no cpp parser' end
    local root = tree()
    local d = ts.extract(root)
    eq(WANT, by_line(d))
    local nsp = {}
    for _, n in ipairs(d.nodes) do if n.file == 'm.h' and n.kind == 'function' then nsp[n.name] = n.nsp end end
    eq({ Rand = 'Math', Deep = 'Math::In', Glob = '', Rand2 = 'Other' }, nsp)
    vim.fn.delete(root, 'rf')
end)

test('c++: relink admits it too, over either index — build_symtab\'s node copy carries the namespace (CART-2148)', function ()
    if not parser_available('cpp') then skip 'no cpp parser' end
    local config = require 'cartograph.config'
    local saved = config.federated_resolve
    for _, fed in ipairs({ false, true }) do
        config.federated_resolve = fed
        local root = tree()
        local data = ts.extract(root); data.root = root
        -- what the parallel path hands relink: the calls unresolved again, and no ref edge yet
        for _, c in ipairs(data.calls) do c.to, c.prov, c.refused, c.inferred = nil, nil, nil, nil end
        local keep = {}
        for _, e in ipairs(data.edges) do if e.kind ~= 'ref' then keep[#keep + 1] = e end end
        data.edges = keep
        local okr, err = pcall(ts.relink, data)
        config.federated_resolve = saved
        ok(okr, tostring(err))
        eq(WANT, by_line(data), 'federated_resolve = ' .. tostring(fed))
        vim.fn.delete(root, 'rf')
    end
end)

test('c++: a namespace match beats a same-named METHOD, and `::f` reaches the free f past the methods (CART-2148)', function ()
    if not parser_available('cpp') then skip 'no cpp parser' end
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    local fd = assert(io.open(root .. '/u.cpp', 'w'))
    fd:write(table.concat({
        'namespace Math {',
        'inline float Rand() { return 0; }',
        '}',
        'struct X { float Rand(); };',
        'float X::Rand() { return 1; }',
        'bool seek(int f) { return f > 0; }',
        'struct S { bool seek(int o); };',
        'bool S::seek(int o) { return ::seek(o); }',
        'float f() { return Math::Rand(); }' }, '\n') .. '\n')
    fd:close()
    local got = {}
    for _, c in ipairs(ts.extract(root).calls) do got[c.line .. ' ' .. c.callee] = c.to or (c.refused and c.refused.rule) end
    -- (was X::Rand: the only METHOD named Rand, admitted by name whatever the qualifier said)
    eq('u.cpp::Rand@1', got['8 Rand'], 'Math::Rand() is Math\'s Rand, not X\'s method')
    -- (was refused: the tail list — S::seek — answered first and the free seek was never a candidate)
    eq('u.cpp::seek@5', got['7 seek'], '::seek() is the global seek, not S::seek')
    vim.fn.delete(root, 'rf')
end)

test('c++: where the namespace cannot decide, a lone same-named METHOD is still no answer (CART-2148)', function ()
    if not parser_available('cpp') then skip 'no cpp parser' end
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    local fd = assert(io.open(root .. '/u.cpp', 'w'))
    fd:write(table.concat({
        'bool seek(int f);', -- (declared only: no global definition to agree with)
        'struct S { bool seek(int o); };',
        'bool S::seek(int o) { return ::seek(o); }',
        'namespace A { namespace B { int g() { return 1; } } }',
        'namespace C { namespace B { int g() { return 2; } } }',
        'struct X { int g(); };',
        'int X::g() { return 3; }',
        'int h() { return B::g(); }' }, '\n') .. '\n')
    fd:close()
    local got = {}
    for _, c in ipairs(ts.extract(root).calls) do got[c.line .. ' ' .. c.callee] = c.to or (c.refused and c.refused.rule) end
    ok(got['2 seek'] ~= 'u.cpp::S::seek@2', '::seek() never names a method: ' .. tostring(got['2 seek']))
    -- (two namespaces end in B: the namespace step declines, and the fallback must see both free g beside X::g)
    eq('ambiguous', got['7 g'], 'B::g() is ambiguous, not X::g')
    vim.fn.delete(root, 'rf')
end)

test('ns_fits: the qualifier is the def\'s namespace or a `::`-boundary suffix of it; methods and unrecorded defs are not its business', function ()
    local spec = { def_namespace = function () end }
    local function fn(nsp, kind) return { nsp = nsp, kind = kind or 'function' } end
    ok(ts._ns_fits(spec, 'Math::Rand', fn('Math')))
    ok(ts._ns_fits(spec, 'In::Deep', fn('Math::In')))
    ok(ts._ns_fits(spec, '::Glob', fn('')))
    ok(not ts._ns_fits(spec, '::Glob', fn('Math')), 'a global qualifier names a global def only')
    ok(not ts._ns_fits(spec, 'Math::Rand', fn('')), 'a global def is not in Math')
    ok(not ts._ns_fits(spec, 'th::f', fn('Math')), 'a suffix only at a :: boundary')
    ok(not ts._ns_fits(spec, 'Math::Rand', fn(nil)), 'a def the spec did not place')
    ok(not ts._ns_fits(spec, 'Math::Rand', fn('Math', 'method')), 'methods are admitted elsewhere')
    ok(not ts._ns_fits({}, 'Math::Rand', fn('Math')), 'a spec without namespaces')
    ok(not ts._ns_fits(spec, 'Rand', fn('Math')), 'an unqualified name')
    ok(ts._global_q('::seek') and not ts._global_q('::A::m') and not ts._global_q('A::m') and not ts._global_q('seek'),
        'only an EMPTY qualifier is global')
end)
