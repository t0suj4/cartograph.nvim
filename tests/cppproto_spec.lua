-- CART-2364: a member PROTOTYPE in a C++ class body is no free function. A plain one is a field_declaration and mints
-- nothing; a template-headed one and one behind a decoration macro parse as a `declaration` there, and the interface
-- query minted them as bare free functions (`function Add`). A friend function and a free prototype are kept.

local ts = require 'cartograph.providers.treesitter'

test('cpp: a template-headed or decorated member prototype mints no free function (CART-2364)', function ()
    if not parser_available('cpp') then skip 'no cpp parser' end
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    local fd = assert(io.open(root .. '/c.hpp', 'w'))
    fd:write(table.concat({
        'class C {',
        ' public:',
        '  template <class T> static int Add(T x);',
        '  V8_EXPORT_PRIVATE static MaybeHandle<C> Put(Isolate* i, int v);',
        '  static int Plain(int x);',
        '  int Def(int x) { return x; }',
        '  friend void Fr(C &c);',
        '  template <class T> int Tdef(T x) { return 0; }',
        '};',
        'int free_proto(int x);',
        'template <class T> int free_tproto(T x);',
        '' }, '\n'))
    fd:close()
    local data = ts.extract(root)
    vim.fn.delete(root, 'rf')
    local by = {}
    for _, n in ipairs(data.nodes) do by[n.name] = n end
    local names = vim.inspect(vim.tbl_keys(by))
    eq(nil, by['Add'], 'a template-headed member prototype: ' .. names)
    eq(nil, by['Put'], 'a decorated member prototype')
    eq(nil, by['Plain'], 'a plain one, as before')
    ok(by['C::Def'] and by['C::Tdef'], 'member DEFINITIONS stay methods')
    ok(by['Fr'] and by['Fr'].decl, 'a friend prototype declares a real free function')
    ok(by['free_proto'] and by['free_proto'].decl and by['free_tproto'] and by['free_tproto'].decl, 'free prototypes stay')
end)
