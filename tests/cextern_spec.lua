-- CART-2224: an `extern` declaration in a header is minted as a var (CART-0537), so a C / C++ global has TWO var nodes
-- (the header's declaration, the source's definition), and the cross-file fallback, which takes a name only when ONE
-- var of it exists, dropped every use in every other file: 646 use edges on 7kaa from e9c84ec3 (CART-1577) on.
local ts = require 'cartograph.providers.treesitter'

local function tree(files)
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    for rel, text in pairs(files) do
        local fd = assert(io.open(root .. '/' .. rel, 'w')); fd:write(text); fd:close()
    end
    return root
end
local FILES = {
    -- c++: the header's declaration, one definition, a third file that uses it
    ['arr.hpp'] = 'class Arr { public: int size(); };\nextern Arr unit_arr;\nextern int twice_defined;\n',
    ['am.cpp'] = '#include "arr.hpp"\nArr unit_arr;\nint twice_defined;\n',
    ['other.cpp'] = 'int twice_defined;\n',
    ['use.cpp'] = '#include "arr.hpp"\nint f() { return unit_arr.size() + twice_defined; }\n',
    -- c: the same idiom
    ['cnt.h'] = 'extern int counter;\nextern int seeded = 3;\n',
    ['g.c'] = 'int counter;\nint counter2;\nstatic int file_only;\n',
    -- (a .c file's own extern declaration: the C spec's mark, not the header's)
    ['decl.c'] = 'extern int counter2;\n',
    ['w.c'] = 'int h(void) { return counter2; }\n',
    ['u.c'] = '#include "cnt.h"\nint g(void) { counter = counter + 1; return counter + seeded; }\n',
}
local function uses(d)
    local out = {}
    for _, e in ipairs(d.edges) do
        if e.kind == 'use' and (e.from:find('use.cpp', 1, true) or e.from:find('u.c', 1, true) or e.from:find('w.c', 1, true)) then
            out[#out + 1] = e.from .. ' -> ' .. e.to
        end
    end
    table.sort(out)
    return out
end
local WANT = {
    'u.c::g@1 -> cnt.h::var:seeded@1',       -- `extern int seeded = 3;` DEFINES: the one var of its name
    'u.c::g@1 -> g.c::var:counter@0',        -- the definition, not the header's declaration
    'use.cpp::f@1 -> am.cpp::var:unit_arr@1',
    'w.c::h@0 -> g.c::var:counter2@1',
    -- twice_defined: two DEFINITIONS (am.cpp, other.cpp) stay ambiguous — no edge
}

test('c / c++: a global with a header `extern` declaration and ONE definition is used across files (CART-2224)', function ()
    if not (parser_available('cpp') and parser_available('c')) then skip 'no c / cpp parser' end
    local root = tree(FILES)
    local d = ts.extract(root)
    eq(WANT, uses(d))
    local vext = {}
    for _, n in ipairs(d.nodes) do if n.kind == 'var' and n.vext then vext[#vext + 1] = n.id end end
    table.sort(vext)
    eq({ 'arr.hpp::var:twice_defined@2', 'arr.hpp::var:unit_arr@1', 'cnt.h::var:counter@0', 'decl.c::var:counter2@0' }, vext,
        'only an extern declaration with no initializer is marked (not a definition, not `static`)')
    local r = require('cartograph.validate').check(d)
    eq(nil, r.violations['node-field'], vim.inspect(r.violations['node-field']))
    -- the parallel path builds its own var index
    local got, notes = nil, {}
    require('cartograph.parallel').extract(root, { workers = 2, batch = 1,
        on_note = function (m) notes[#notes + 1] = m end, on_done = function (x) got = x end })
    vim.wait(120000, function () return got ~= nil end, 50)
    vim.fn.delete(root, 'rf')
    ok(got and got._ipc_bytes ~= nil, 'parallel ran WORKERS (' .. table.concat(notes, '; ') .. ')')
    eq(WANT, uses(got), 'parallel agrees')
end)
