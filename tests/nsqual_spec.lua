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

-- ★ A CLASS-QUALIFIED CALL NAMES THAT CLASS'S METHOD (CART-2173): `CpuFeatures::IsSupported(1)`, a class that only
-- declares it, resolved to s.cpp's SeekPath::IsSupported — every method of the name was admitted for a `::` call.
-- A base class's method still answers through the inheritance row (`Derived::Make` -> Base::Make), and a qualifier the
-- tree does not know as a class decides nothing. Inline and relink (the parallel parent / refresh) alike
test('c++: a class-qualified call admits only that class\'s or a base\'s method (CART-2173)', function ()
    if not parser_available('cpp') then skip 'no cpp parser' end
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    local files = {
        ['a.cpp'] = 'class CpuFeatures { public: static bool IsSupported(int f); };\n',
        ['s.cpp'] = 'struct SeekPath { int IsSupported(int); };\nint SeekPath::IsSupported(int x) { return x; }\n',
        ['b.cpp'] = 'struct Base { static int Make(int); };\nint Base::Make(int x) { return x; }\nstruct Derived : public Base { };\n',
        ['o.cpp'] = 'struct Other { static int Make2(int); };\nint Other::Make2(int x) { return x; }\n',
        ['t.cpp'] = 'int Torn::run(int x) { return x; }\n', -- (a class known only by its methods: its declaration elsewhere)
        ['h.cpp'] = table.concat({
            'template <class D, int N> struct OrderedHashTable { static int DeletedOffset(); };',
            'template <class D, int N> int OrderedHashTable<D, N>::DeletedOffset() { return N; }',
            'struct OrderedHashMap : public OrderedHashTable<OrderedHashMap, 2> { };',
            'struct VgaBuf { void put_bitmap(int); };',
            'void VgaBuf::put_bitmap(int x) { }',
            'struct Vga { static VgaBuf* active_buf; };' }, '\n') .. '\n',
        ['m.cpp'] = table.concat({
            'template <class T> struct CSingleton { static T* GetInstancePointer(); };',
            'template <class T> T* CSingleton<T>::GetInstancePointer() { return nullptr; }',
            'namespace Gfx { struct CEngine : public CSingleton<CEngine> { }; }',
            'struct DecoderVisitor { int Visit(); };',
            'int DecoderVisitor::Visit() { return 0; }',
            'struct SimulatorBase { static int redirection(); int Visit(); };',
            'int SimulatorBase::redirection() { return 0; }',
            'int SimulatorBase::Visit() { return 1; }',
            'struct Simulator : public DecoderVisitor, public SimulatorBase { };' }, '\n') .. '\n',
        ['u.cpp'] = table.concat({
            'bool g1() { return CpuFeatures::IsSupported(1); }', -- 0: CpuFeatures only declares it
            'int g2() { return Derived::Make(2); }',             -- 1: Base's, through the inheritance row
            'int g3() { return Outside::Make(3); }',             -- 2: no class the tree knows: unchanged
            'int g4() { return SeekPath::IsSupported(4); }',     -- 3: its own class
            'int g5() { return Derived::Make2(5); }',            -- 4: Derived's — no Make2 in its chain
            'int g6() { return Torn::IsSupported(6); }',          -- 5: Torn, known only by its method defs
            'int g7() { return OrderedHashMap::DeletedOffset(); }', -- 6: through a TEMPLATED base
            'void g8() { Vga::active_buf->put_bitmap(8); }',      -- 7: a member of Vga's, not Vga's method
            'void g9() { Gfx::CEngine::GetInstancePointer(); }',  -- 8: namespaced head, templated base
            'int g10() { return Simulator::redirection(); }',    -- 9: the SECOND of two bases
            'int g11() { return Simulator::Visit(); }' }, '\n') .. '\n', -- 10: in BOTH bases at one depth: ambiguous
    }
    for rel, text in pairs(files) do local fd = assert(io.open(root .. '/' .. rel, 'w')); fd:write(text); fd:close() end
    local function rows(d)
        local out = {}
        for _, c in ipairs(d.calls) do if c.file == 'u.cpp' then out[c.line] = c.to or false; out[-1 - c.line] = c.prov end end
        return out
    end
    local data = ts.extract(root); data.root = root
    for _, how in ipairs({ 'extract', 'relink' }) do
        if how == 'relink' then
            for _, c in ipairs(data.calls) do c.to, c.prov, c.refused, c.inferred = nil, nil, nil, nil end
            ts.relink(data)
        end
        local r = rows(data)
        eq(false, r[0], how .. ': CpuFeatures::IsSupported reaches no other class\'s method')
        eq('b.cpp::Base::Make@1', r[1], how .. ': Derived::Make is Base\'s')
        eq('b.cpp::Base::Make@1', r[2], how .. ': an unknown qualifier decides nothing')
        eq('s.cpp::SeekPath::IsSupported@1', r[3], how .. ': SeekPath::IsSupported is its own')
        eq(false, r[4], how .. ': Derived::Make2 reaches no unrelated Other::Make2')
        -- (Torn's declaration is not in the tree, so its bases are unknown: no claim — v8's OrderedHashMap, whose
        -- export-macro head did not parse, reaches its base OrderedHashTable's methods this way)
        eq('s.cpp::SeekPath::IsSupported@1', r[5], how .. ': a class known only by its method defs decides nothing')
        eq('h.cpp::OrderedHashTable<D,N>::DeletedOffset@1', r[6], how .. ': a templated base\'s method')
        -- (both inherited answers come from the class-chain pass, a templated base included: CART-2176)
        eq('super', r[-2], how .. ': Derived::Make is the class chain\'s')
        eq('super', r[-7], how .. ': OrderedHashMap::DeletedOffset is the class chain\'s')
        eq('m.cpp::CSingleton<T>::GetInstancePointer@1', r[8], how .. ': Gfx::CEngine reaches its templated base')
        eq('super', r[-9], how .. ': through the class chain')
        eq('m.cpp::SimulatorBase::redirection@6', r[9], how .. ': the second base of two')
        eq(false, r[10], how .. ': a method two bases define at one depth is ambiguous')
        eq('h.cpp::VgaBuf::put_bitmap@4', r[7], how .. ': a call through Vga::active_buf is VgaBuf\'s')
    end
    vim.fn.delete(root, 'rf')
end)

-- (the namespace path is a DECLARED node field: CART-2148 minted n.nsp and never declared it, so every C++ graph since
-- carried node-field schema violations — 5,009 on the 7kaa gate — that no spec looked at)
test('c++: a def\'s namespace path is a declared node field — the graph validates clean', function ()
    if not parser_available('cpp') then skip 'no cpp parser' end
    local root = tree()
    local d = ts.extract(root)
    vim.fn.delete(root, 'rf')
    local r = require('cartograph.validate').check(d)
    eq(nil, r.violations['node-field'], vim.inspect(r.violations['node-field']))
end)
