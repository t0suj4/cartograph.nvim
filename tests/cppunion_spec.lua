-- CART-2359: a C++ union is a class — a member function defined inside one (or out of line as `U::f`) is a METHOD of U,
-- named `U::f`. The enclosure walks named class_specifier / struct_specifier only, so a union's inline members were free
-- functions under their bare names, free to collide with any `get` in the tree.

local ts = require 'cartograph.providers.treesitter'

test('cpp: a member function of a union is a method U::f, inline and out of line (CART-2359)', function ()
    if not parser_available('cpp') then skip 'no cpp parser' end
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    local fd = assert(io.open(root .. '/u.cc', 'w'))
    fd:write(table.concat({
        'union U {',
        '    int i;',
        '    float f;',
        '    int get() const { return i; }',
        '    void set(int v);',
        '    void reset() { set(0); }',
        '};',
        'void U::set(int v) { i = v; }',
        'int use(U &u) { return u.get(); }',
        'void set(int v);',
        '' }, '\n'))
    fd:close()
    local data = ts.extract(root)
    vim.fn.delete(root, 'rf')
    local by = {}
    for _, n in ipairs(data.nodes) do by[n.name] = n end
    ok(by['U::get'] and by['U::get'].kind == 'method', 'the inline member: ' .. vim.inspect(vim.tbl_keys(by)))
    ok(by['U::set'] and by['U::set'].kind == 'method', 'the out-of-line member')
    eq(nil, by['get'], 'no free function get')
    local to
    for _, c in ipairs(data.calls) do if (c.full or c.callee) == 'u.get' then to = c.to end end
    eq('u.cc::U::get@3', to, 'the member call reaches the union\'s method')
    local inner
    for _, c in ipairs(data.calls) do if c.callee == 'set' and tostring(c.fn):find('U::reset', 1, true) then inner = c.to end end
    eq('u.cc::U::set@7', inner, 'a bare call inside a member names the union\'s own member, not the free `set`')
end)

test('cpp: a union member\'s field receiver is typed by the union, and a specialization\'s field is no global (CART-2359)', function ()
    if not parser_available('cpp') then skip 'no cpp parser' end
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    local fd = assert(io.open(root .. '/v.cc', 'w'))
    fd:write(table.concat({
        'struct Foo { void step(); };',
        'struct Bar { void step(); };',
        'void Foo::step() {}',
        'void Bar::step() {}',
        'Bar *q;',
        'union V { Foo *p; void go() { p->step(); } };',                     -- (the union's own field: Foo)
        'template <class T> union W;',
        'template <> union W<int> { Foo *q; void go() { q->step(); } };',     -- (a member whose class cannot be named)
        '' }, '\n'))
    fd:close()
    local data = ts.extract(root)
    vim.fn.delete(root, 'rf')
    local to = {}
    for _, c in ipairs(data.calls) do
        if (c.full or c.callee) == 'p->step' then to.p = c.to end
        if (c.full or c.callee) == 'q->step' then to.q = c.to end
    end
    eq('v.cc::Foo::step@2', to.p, 'V::go: p is V\'s field, a Foo')
    ok(to.q ~= 'v.cc::Bar::step@3', 'W<int>::go: q is the member\'s field, never the global `Bar *q`: ' .. tostring(to.q))
end)

test('cpp: a union at file scope wraps real content, as a struct does — no loose-statement region (CART-2359)', function ()
    if not parser_available('cpp') then skip 'no cpp parser' end
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    local fd = assert(io.open(root .. '/u.cc', 'w'))
    fd:write('union U {\n    int i;\n    int get() const { return i; }\n};\nint k = 1;\nunion N { int a; float b; };\n')
    fd:close()
    local data = ts.extract(root)
    vim.fn.delete(root, 'rf')
    local starts = {}
    for _, n in ipairs(data.nodes) do if n.kind == 'region' then starts[#starts + 1] = n.range.start.line end end
    eq({ 4 }, starts, 'the one region is `int k = 1;`, not the union')
end)

test('cpp: a member of an UNNAMED union type is a method too, under its bare name (CART-2359)', function ()
    if not parser_available('cpp') then skip 'no cpp parser' end
    -- (`union { … } u;` names no type, so the member keeps its bare name — and is still a member, as in a struct)
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    local fd = assert(io.open(root .. '/w.cc', 'w'))
    fd:write('union { int a; int peek() { return a; } } u;\n')
    fd:close()
    local data = ts.extract(root)
    vim.fn.delete(root, 'rf')
    local kind
    for _, n in ipairs(data.nodes) do if n.name == 'peek' then kind = n.kind end end
    eq('method', kind)
end)
