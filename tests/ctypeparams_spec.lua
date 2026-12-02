-- CART-2376: a parameter NAME inside a function TYPE — a local prototype `int g(int y);`, a function pointer
-- `int (*f)(int x) = h;`, C++ `std::function<void(int count)>` — read as a use of a variable of that name in the
-- enclosing function (kitty's test_xor64 read key, data, data_sz). c.lua / cpp.lua declare a parameter's NAME (its
-- `declarator` field) a NON-READ field (spec.nonread_fields, CART-0403), which both df builders and the mention walk's
-- var link ask — the walk for the whole subtree below it (`int *x`). A default argument stays a read.
local ts = require 'cartograph.providers.treesitter'
local flow = require 'cartograph.flow'

local function rows(lang, body)
    local src = 'void run(void) {\n' .. body .. '\n}\n'
    local fn = vim.treesitter.get_string_parser(src, lang):parse()[1]:root():named_child(0)
    local spec = ts.spec[lang]
    local fl = flow.build(fn, src, { pfield = spec.params_field, df_ids = spec.df_ids, regime = spec.regime,
        nonread_fields = spec.nonread_fields })
    return fl.stmts
end

test('flow: a function type\'s parameter names read nothing; the statement\'s own reads stay (CART-2376)', function ()
    if not (parser_available('c') and parser_available('cpp')) then skip 'no c / cpp parser' end
    local r = rows('c', '  int (*f)(int x) = helper;')[1]
    eq({ 'f' }, r.def); eq({ 'helper' }, r.use, 'the pointer type\'s `x` is no read')
    eq({}, vim.tbl_filter(function (u) return u == 'y' end, rows('c', '  int g(int y);')[1].use), 'a prototype\'s `y`')
    local s = rows('c', '  int n = 2;\n  int (*f)(int z) = h;\n  f(n);')
    eq({ 'h' }, s[2].use, 'the declaration reads h, not z')
    eq({ 'f', 'n' }, s[3].use, 'a CALL\'s arguments are reads, untouched')
    eq({ 'h' }, rows('cpp', '  std::function<void(int count)> cb = h;')[1].use, 'an abstract function type\'s `count`')
    eq({ 'helper' }, rows('cpp', '  int (&r)(int w) = helper;')[1].use)
    -- (a C++ DEFAULT ARGUMENT is a real read: the name goes, the default stays)
    local u = rows('cpp', '  int g(int y = kmax);')[1].use
    ok(vim.tbl_contains(u, 'kmax'), 'the default argument is read: ' .. table.concat(u, ','))
    ok(not vim.tbl_contains(u, 'y'), 'the parameter name is not: ' .. table.concat(u, ','))
end)

test('dfparity + var links: the oracle df agrees, a same-named file var gets no use edge, a later read keeps its own (CART-2376)', function ()
    if not parser_available('c') then skip 'no c parser' end
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    local text = table.concat({
        'int x;',
        'int y;',
        'static int h(int v) { return v; }',
        'int run(int a) {',
        '  int (*f)(const int *x) = h;', -- (the name under a pointer_declarator: below the non-read child)
        '  int g(int *p);',
        '  return f(a) + y;', -- (a read AFTER the non-read subtree keeps its var link)
        '}', '' }, '\n')
    local fd = assert(io.open(root .. '/m.c', 'w')); fd:write(text); fd:close()
    local data = ts.extract(root, { legacy_df = true, cold = true })
    local r = dofile('tools/dfparity.lua').check(data)
    eq({}, r.cats or {}, 'no divergence class between the oracle df and flow')
    ok(r.nfn >= 2, 'compared: ' .. tostring(r.nfn))
    local d = ts.extract(root, { cold = true })
    vim.fn.delete(root, 'rf')
    local usex, usey = 0, 0
    for _, e in ipairs(d.edges) do
        if e.kind == 'use' and e.to:find('var:x@', 1, true) and e.from:find('::run@', 1, true) then usex = usex + 1 end
        if e.kind == 'use' and e.to:find('var:y@', 1, true) and e.from:find('::run@', 1, true) then usey = usey + 1 end
    end
    eq(1, usey, 'the later `+ y` is still a read of the file\'s `int y`')
    eq(0, usex, 'the pointer type\'s parameter `x` is no read of the file\'s `int x`')
end)
