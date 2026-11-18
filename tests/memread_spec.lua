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
