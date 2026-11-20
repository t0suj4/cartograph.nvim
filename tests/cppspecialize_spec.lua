-- CART-0442: a C++ template SPECIALIZATION (`template <> class Tagged<int>`, a partial `struct Box<T*>`) names itself
-- with a template_type, and the class queries took only a type_identifier: no class node and no base row, for any
-- specialization in any project, while its methods already qualified as `Tagged<int>::IsSmi`.
local ts = require 'cartograph.providers.treesitter'

local function tree(files)
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    for rel, text in pairs(files) do
        local fd = assert(io.open(root .. '/' .. rel, 'w')); fd:write(text); fd:close()
    end
    return root
end

test('c++: a template specialization is a class node of its own, with its base (CART-0442)', function ()
    if not parser_available('cpp') then skip 'no cpp parser' end
    local root = tree({ ['t.hpp'] = table.concat({
        'struct Base { void B(); };',
        'template <typename T> class Tagged { public: bool IsSmi() const { return true; } };',
        'template <> class Tagged<int> : public Base { public: bool IsSmi() const { return false; } };',
        'template <typename T> struct Box<T*> { void Ptr() {} };',
        'template <> union U<char> { int i; char c; };',
        'template <> struct Box<int> : Base { void Ptr() {} };',
    }, '\n') .. '\n' })
    local d = ts.extract(root)
    vim.fn.delete(root, 'rf')
    local types, methods = {}, {}
    for _, n in ipairs(d.nodes) do
        local ty = n.id:match('::type:(.-)@%d+$')
        if ty then types[#types + 1] = ty end
        if n.kind == 'method' then methods[#methods + 1] = n.name end
    end
    table.sort(types); table.sort(methods)
    eq({ 'Base', 'Box<T*>', 'Box<int>', 'Tagged', 'Tagged<int>', 'U<char>' }, types)
    eq({ 'Box<T*>::Ptr', 'Box<int>::Ptr', 'Tagged::IsSmi', 'Tagged<int>::IsSmi' }, methods, 'methods name the class node they belong to')
    local ext = {}
    for _, e in ipairs(d.extends or {}) do ext[#ext + 1] = tostring(e.child or e[1]) .. ' : ' .. tostring(e.parent or e[2]) end
    table.sort(ext)
    eq({ 'Box<int> : Base', 'Tagged<int> : Base' }, ext, vim.inspect(d.extends))
end)
