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
