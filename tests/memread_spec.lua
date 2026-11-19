-- CART-2145: the mention walk vetoed a MEMBER name only in WRITE position (`not (write and memset[ord])`), so a member
-- READ — `x:gsub(…)`, `basket.currency`, `data.components` — still reached any corpus-unique def of that spelling that
-- was not confined. Its own comment said why that is no evidence: the name has a receiver, the index holds bare names.
-- Measured over 17 corpora: ~4,800 edges gone, every sampled one wrong but two a unique name made right by luck.
-- A SCOPE PATH (spec.scope_paths: C++ `Math::Rand`, php `C::NAME`) is no receiver and keeps linking (CART-2148 is the
-- resolver's own route to it).

local ts = require 'cartograph.providers.treesitter'

local function tree(files)
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    for rel, text in pairs(files) do
        local fd = assert(io.open(root .. '/' .. rel, 'w')); fd:write(text); fd:close()
    end
    return root
end
local function links(d, to)
    local out = {}
    for _, e in ipairs(d.edges) do
        if (e.kind == 'ref' or e.kind == 'reg') and e.to == to then
            for _, a in ipairs(e.at or {}) do out[#out + 1] = e.kind .. ' ' .. e.from .. ' @' .. a.start.line .. ':' .. a.start.char end
        end
    end
    table.sort(out)
    return out
end

test('member read: a receiver member names no unique def; the bare name still does (CART-2145)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = tree({
        ['a.lua'] = 'function helper(x) return x end\n',
        ['b.lua'] = table.concat({
            'local M = {}',
            'function M.f(t, s)',
            '    local y = t.helper',   -- a field read: t's helper, whatever t is
            '    local w = s:helper()', -- a method call on s
            '    return y, w',
            'end',
            'function M.g() return pcall(helper) end', -- the bare global: a.lua's helper
            'return M' }, '\n') .. '\n',
    })
    local got = links(ts.extract(root), 'a.lua::helper@0')
    ok(vim.tbl_contains(got, 'ref b.lua::M.g@6 @6:28'), 'the bare mention links: ' .. vim.inspect(got))
    for _, x in ipairs(got) do ok(not x:find('M.f@', 1, true), 'a member read reached the def: ' .. x) end
    vim.fn.delete(root, 'rf')
end)

test('member read: a SCOPE PATH `N::f` still links, a field `o.f` does not (CART-2145)', function ()
    if not parser_available('cpp') then skip 'no cpp parser' end
    local root = tree({
        ['m.h'] = 'namespace Math {\ninline float Rand() { return 0; }\n}\n',
        ['u.cpp'] = table.concat({
            '#include "m.h"',
            'struct O { float (*Rand)(); };',
            'float f() { return Math::Rand() * 2; }',
            'float g(O o) { auto p = o.Rand; return p(); }' }, '\n') .. '\n',
    })
    local d = ts.extract(root)
    local to
    for _, n in ipairs(d.nodes) do if n.name == 'Rand' and n.file == 'm.h' then to = n.id end end
    ok(to, 'the namespace def is a node')
    local got = links(d, to)
    local f, g = false, false
    for _, x in ipairs(got) do
        if x:find('u.cpp::f@', 1, true) then f = true end
        if x:find('u.cpp::g@', 1, true) then g = true end
    end
    ok(f, 'Math::Rand() links: ' .. vim.inspect(got))
    ok(not g, 'o.Rand (a receiver member) does not: ' .. vim.inspect(got))
    vim.fn.delete(root, 'rf')
end)

-- CART-2150: a scope path that is a definition's DECLARATOR — `int SeekPath::seek(…) {` — names the def being declared,
-- not a reference. Under the scope-path exemption it had linked by bare name to another file's unique `seek` (v8: 1,679
-- def heads, 7 of 7 sampled wrong: `Map::GetObjectCreateMap(` -> js-create-lowering.cc's free function)
test('member read: a def head `C::f(` (or `a::b::f(`) links to no same-named def; a call `N::f()` still does (CART-2150)', function ()
    if not parser_available('cpp') then skip 'no cpp parser' end
    local root = tree({
        ['util.cpp'] = 'int seek(int x) { return x; }\nint deep(int x) { return x; }\n',
        ['path.cpp'] = table.concat({
            'struct SeekPath { int seek(int); };',
            'int SeekPath::seek(int x) { return x + 1; }',   -- 1: a def head
            'namespace a { namespace b { int deep(int); } }',
            'int a::b::deep(int x) { return x; }',           -- 3: a nested def head
            'int call() { return ::seek(2); }',
            'int* SeekPath2::seek(int x) { return 0; }',          -- 5: a def head under a pointer declarator
            'V8_EXPORT_PRIVATE MachineRepresentation\nseek(const Operator* const) V8_WARN_UNUSED_RESULT;',
            'int& SeekPath3::seek(int x) { static int y; return y; }' }, '\n') .. '\n', -- 8: under a reference declarator
                                                                    -- 6-7: recovery reads `MachineRepresentation\nseek` as a scope
                                                                    -- path with no `::` — a PROTOTYPE: it registers its def
    })
    local d = ts.extract(root)
    local function target(name)
        for _, n in ipairs(d.nodes) do if n.name == name and n.file == 'util.cpp' then return n.id end end
    end
    local s, dp = target('seek'), target('deep')
    ok(s and dp, 'util.cpp defines seek and deep')
    local got = links(d, s)
    local called = false
    for _, x in ipairs(got) do if x:find('path.cpp::call@', 1, true) then called = true end end
    ok(called, 'the call ::seek(2) still links: ' .. vim.inspect(got))
    ok(vim.tbl_contains(got, 'reg path.cpp @7:0'), 'the prototype still registers its def: ' .. vim.inspect(got))
    for _, x in ipairs(links(d, s)) do ok(not x:find('@1:', 1, true), 'the def head SeekPath::seek linked: ' .. x) end
    for _, x in ipairs(links(d, s)) do ok(not x:find('@5:', 1, true), 'the def head *SeekPath2::seek linked: ' .. x) end
    for _, x in ipairs(links(d, s)) do ok(not x:find('@8:', 1, true), 'the def head &SeekPath3::seek linked: ' .. x) end
    for _, x in ipairs(links(d, dp)) do ok(not x:find('@3:', 1, true), 'the def head a::b::deep linked: ' .. x) end
    vim.fn.delete(root, 'rf')
end)

-- CART-2150 part 2: a scope path names ITS scope's def. `CpuFeatures::IsSupported(AVX)` had linked to maglev's free
-- IsSupported, the corpus's one function of that bare name. Where every qualifier segment is a namespace / class the
-- tree knows, the def's path (namespace path + class) must end with the qualifier; an alias the tree cannot check
-- (v8's `i::` = v8::internal) decides nothing
test('member read: a scope path links only to a def of the scope it names; an unknown alias decides nothing (CART-2150)', function ()
    if not parser_available('cpp') then skip 'no cpp parser' end
    local root = tree({
        ['a.cpp'] = table.concat({
            'namespace v8 { namespace internal {',
            'class CpuFeatures { public: static bool IsSupported(int f); };',
            'namespace maglev { bool IsSupported(int f) { return f; } }',
            '} }' }, '\n') .. '\n',
        ['u.cpp'] = table.concat({
            'namespace v8 { namespace internal {',
            'bool g1() { return CpuFeatures::IsSupported(1); }',      -- 1: CpuFeatures's, not maglev's
            'bool g2() { return maglev::IsSupported(2); }',           -- 2: the namespace it names
            'bool g3() { return internal::maglev::IsSupported(3); }', -- 3: a longer suffix
            'bool g4() { return i::IsSupported(4); }',                -- 4: an alias: no claim
            '} }' }, '\n') .. '\n',
    })
    local d = ts.extract(root)
    local to
    for _, n in ipairs(d.nodes) do if n.name == 'IsSupported' and n.file == 'a.cpp' then to = n.id end end
    ok(to, 'maglev::IsSupported is a node')
    local got = links(d, to)
    local at = {}
    for _, x in ipairs(got) do local r = x:match('u%.cpp::g(%d)@') if r then at[tonumber(r)] = true end end
    ok(not at[1], 'CpuFeatures::IsSupported linked to maglev\'s: ' .. vim.inspect(got))
    ok(at[2] and at[3], 'maglev:: and internal::maglev:: link: ' .. vim.inspect(got))
    ok(at[4], 'an unchecked alias i:: keeps its link: ' .. vim.inspect(got))
    vim.fn.delete(root, 'rf')
end)

-- (the parallel workers build their lookups in the parent — M.lookups: the scope path and the scope names ride there too)
test('member read: the scope-path check agrees under parallel extraction (CART-2150)', function ()
    if not parser_available('cpp') then skip 'no cpp parser' end
    local par = require 'cartograph.parallel'
    local root = tree({
        ['a.cpp'] = 'namespace v8 { namespace internal {\nclass CpuFeatures { public: static bool IsSupported(int f); };\n'
            .. 'namespace maglev { bool IsSupported(int f) { return f; } }\n} }\n',
        ['u.cpp'] = 'namespace v8 { namespace internal {\nbool g1() { return CpuFeatures::IsSupported(1); }\n'
            .. 'bool g2() { return maglev::IsSupported(2); }\nbool g4() { return i::IsSupported(4); }\n} }\n',
    })
    local function refs(d)
        local out = {}
        for _, e in ipairs(d.edges) do
            if (e.kind == 'ref' or e.kind == 'reg') and e.to:find('IsSupported', 1, true) then out[#out + 1] = e.kind .. ' ' .. e.from .. ' > ' .. e.to end
        end
        table.sort(out)
        return out
    end
    local seq = refs(ts.extract(root))
    local got, notes = nil, {}
    local batch = par.BATCH
    par.BATCH = 1 -- (two files, two workers: below a batch's worth of files it extracts inline)
    par.extract(root, { workers = 2, on_note = function (m) notes[#notes + 1] = m end, on_done = function (d) got = d end })
    vim.wait(120000, function () return got ~= nil end, 50)
    par.BATCH = batch
    ok(got, 'parallel finished (' .. table.concat(notes, '; ') .. ')')
    eq(seq, refs(got), 'parallel agrees')
    for _, x in ipairs(seq) do
        ok(not x:find('g1@', 1, true), 'a wrong link: ' .. x)
    end
    vim.fn.delete(root, 'rf')
end)

-- CART-2174: a qualifier that is an enclosing template's TYPE PARAMETER (`Base::New` in v8's reducer templates) names
-- the class an instantiation supplies — it had linked by bare name to intl-objects.cc's free New
test('member read: a template parameter qualifier `Base::New` links to no free function (CART-2174)', function ()
    if not parser_available('cpp') then skip 'no cpp parser' end
    local root = tree({
        ['n.cpp'] = 'namespace v8 { int New(int x) { return x; } }\n',
        ['r.cpp'] = table.concat({
            'namespace v8 {',
            'template <typename Base, template <typename> class TT> class R : public Base {',
            '  int f() { return Base::New(1); }',                   -- 2: a type parameter
            '  int g() { return TT::New(2); }',                     -- 3: a template-template parameter
            '};',
            'int h() { return v8::New(3); }',                       -- 5: the namespace: links
            '}' }, '\n') .. '\n',
    })
    local d = ts.extract(root)
    local to
    for _, n in ipairs(d.nodes) do if n.name == 'New' and n.file == 'n.cpp' then to = n.id end end
    local got = links(d, to)
    local at = {}
    for _, x in ipairs(got) do local r = x:match(' @(%d+):') if r then at[tonumber(r)] = true end end
    ok(not at[2] and not at[3], 'a template parameter qualifier linked: ' .. vim.inspect(got))
    ok(at[5], 'v8::New still links: ' .. vim.inspect(got))
    vim.fn.delete(root, 'rf')
end)

-- CART-2174: a namespace ALIAS the tree declares (v8's `namespace i = v8::internal;`, once, in common/globals.h) expands
-- before the scope check — `i::IsNull` had linked to turboshaft's IsNull through the bare name. Two files that alias one
-- name differently decide nothing
test('member read: a scope path expands a namespace alias the tree declares (CART-2174)', function ()
    if not parser_available('cpp') then skip 'no cpp parser' end
    local root = tree({
        ['globals.h'] = 'namespace v8 { namespace internal { class Isolate; } }\nnamespace i = v8::internal;\n',
        ['a.cpp'] = 'namespace v8 { namespace internal { namespace maglev { bool IsSupported(int f) { return f; } } } }\n',
        ['u.cpp'] = table.concat({
            '#include "globals.h"',
            'bool g1() { return i::IsSupported(1); }',             -- 1: v8::internal's, not maglev's
            'bool g2() { return i::maglev::IsSupported(2); }',     -- 2: expands to the namespace it lives in
            'bool g3() { return k::IsSupported(3); }' }, '\n') .. '\n', -- 3: k aliased two ways: no claim
        ['k1.cpp'] = 'namespace k = v8::internal;\n',
        ['k2.cpp'] = 'namespace k = v8::internal::maglev;\n',
    })
    local d = ts.extract(root)
    local to
    for _, n in ipairs(d.nodes) do if n.name == 'IsSupported' and n.file == 'a.cpp' then to = n.id end end
    local got = links(d, to)
    local at = {}
    for _, x in ipairs(got) do local r = x:match('u%.cpp::g(%d)@') if r then at[tonumber(r)] = true end end
    ok(not at[1], 'i::IsSupported reached maglev\'s: ' .. vim.inspect(got))
    ok(at[2], 'i::maglev::IsSupported links: ' .. vim.inspect(got))
    ok(at[3], 'an alias two files disagree on decides nothing: ' .. vim.inspect(got))
    vim.fn.delete(root, 'rf')
end)
