-- CART-2223: a C++ specialization names itself as written, and the class node and the qualifier its inline methods carry
-- were two spellings of it — `ArgArray<N,true/*IsPacked*/>` (squeezed) and `ArgArray<N, true/*IsPacked*/>::make`
-- (spaced), both keeping the comment (scip amplmp format.h:2125). A name's canonical spelling is now its text with the
-- comment NODES inside it cut out and whitespace squeezed, on both paths.

local ts = require 'cartograph.providers.treesitter'

test('cpp: a specialization and its inline method carry ONE canonical class spelling, comments cut (CART-2223)', function ()
    if not parser_available('cpp') then skip 'no cpp parser' end
    local root = vim.fn.tempname()
    vim.fn.mkdir(root, 'p')
    local fd = assert(io.open(root .. '/f.h', 'w'))
    fd:write(table.concat({
        'template <unsigned N, bool> struct ArgArray;',
        'template <unsigned N>',
        'struct ArgArray<N, true/*IsPacked*/> {',
        '  static int make(int v) { return v; }',
        '};',
    }, '\n') .. '\n')
    fd:close()
    -- (a C++ source beside it: what `.h` means is decided from the whole tree, and a lone header reads as C)
    fd = assert(io.open(root .. '/main.cpp', 'w')); fd:write('#include "f.h"\nint main() { return 0; }\n'); fd:close()
    local d = ts.extract(root)
    vim.fn.delete(root, 'rf')
    local cls, meth
    for _, n in ipairs(d.nodes) do
        if tostring(n.name):match('^ArgArray<') and not n.name:find('::', 1, true) then cls = n.name end
        if tostring(n.name):match('::make$') then meth = n.name end
    end
    eq('ArgArray<N,true>', cls, 'the class node: comment cut, whitespace squeezed')
    eq('ArgArray<N,true>::make', meth, 'the inline method: the SAME class spelling')
end)
