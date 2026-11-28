-- CART-2358: a C++ lambda bound to a name, or passed as an argument, mints a function node, so its body has rows (flow
-- stopped at lambda_expression and nothing held them — java's CART-0406 hole, in C++). A lambda is no member: bare name,
-- kind function, in an inline method and an out-of-line one alike; and a lambda bound inside a function is no other
-- file's name (js's CART-2311 rule) unless its value escapes.

local ts = require 'cartograph.providers.treesitter'
local store = require 'cartograph.store'
local flow = require 'cartograph.flow'

local function extract(files)
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    for rel, src in pairs(files) do
        local fd = assert(io.open(root .. '/' .. rel, 'w')); fd:write(src); fd:close()
    end
    local data = ts.extract(root)
    vim.fn.delete(root, 'rf')
    return data
end
local function by_name(data)
    local out = {}
    for _, n in ipairs(data.nodes) do if n.kind == 'function' or n.kind == 'method' then out[n.name] = n end end
    return out
end
-- the target of the call spelled `full` (or the bare callee) made from function `fn`
local function to_of(data, fn, full)
    for _, c in ipairs(data.calls) do
        if tostring(c.fn):find('::' .. fn .. '@', 1, true) and (c.full or c.callee) == full then return c.to or false end
    end
end

local SRC = table.concat({
    'static int step(int v) { return v + 1; }',
    'int c_free(int m) {',
    '    int acc = 0;',
    '    auto lam_free = [&]() { if (m > 0) { acc = step(acc); } };',
    '    lam_free();',
    '    return acc;',
    '}',
    'class W {',
    ' public:',
    '    int Sib(int v) { return v; }',
    '    int In(int m) { auto lam_in = [&]() { if (m > 0) { return Sib(m); } return 0; }; return lam_in(); }',
    '    int Ool(int m);',
    '    int Cb(int m) { int acc = 0; for_each(xs.begin(), xs.end(), [&](int x) { if (x) { acc += x; } }); return acc; }',
    '};',
    'int W::Ool(int m) { auto lam_ool = [&]() { if (m) { return Sib(m); } return 0; }; return lam_ool(); }',
    'class Other { public: void go(W &w) { w.lam_in(); } };',
    '' }, '\n')

test('cpp: a bound or argument lambda is a function node with rows, named bare in any member (CART-2358)', function ()
    if not parser_available('cpp') then skip 'no cpp parser' end
    local data = extract({ ['l.cc'] = SRC })
    local N = by_name(data)
    for _, nm in ipairs({ 'lam_free', 'lam_in', 'lam_ool', 'for_each#cb' }) do
        ok(N[nm] and N[nm].kind == 'function', nm .. ': ' .. vim.inspect(vim.tbl_keys(N)))
    end
    eq(nil, N['W::lam_in'], 'a lambda in an inline method is no member')
    eq(nil, N['W::lam_ool'], 'nor in an out-of-line one')
    store.ingest(data)
    for _, n in ipairs(store.data.nodes) do
        if n.name == 'lam_free' or n.name == 'lam_in' or n.name == 'lam_ool' or n.name == 'for_each#cb' then
            local ifs = 0
            for _, s in ipairs((flow.record(n) or {}).stmts or {}) do if s.t == 'if_statement' then ifs = ifs + 1 end end
            eq(1, ifs, n.name .. ': its `if` is a row of its own node')
        end
    end
end)

test('cpp: a lambda\'s own call resolves to it; a member call from another class does not; its body reaches the class (CART-2358)', function ()
    if not parser_available('cpp') then skip 'no cpp parser' end
    local data = extract({ ['l.cc'] = SRC })
    eq('l.cc::lam_in@10', to_of(data, 'W::In', 'lam_in'), 'the binding\'s call, in an inline method')
    eq('l.cc::lam_ool@14', to_of(data, 'W::Ool', 'lam_ool'), 'and in an out-of-line one')
    eq('l.cc::lam_free@3', to_of(data, 'c_free', 'lam_free'))
    eq('l.cc::W::Sib@9', to_of(data, 'lam_in', 'Sib'), 'a member called from the lambda\'s body')
    eq('l.cc::W::Sib@9', to_of(data, 'lam_ool', 'Sib'))
    eq(false, to_of(data, 'Other::go', 'w.lam_in'), 'a lambda poses as no member of W')
end)

test('cpp: a lambda bound in a function is no other file\'s name — unless its value escapes (CART-2358)', function ()
    if not parser_available('cpp') then skip 'no cpp parser' end
    local A = 'void fa() {\n    auto helper = [&](int v) { return v; };\n    helper(1);\n}\n'
    local B = 'int helper(int v);\nvoid fb() { helper(2); }\n'
    local data = extract({ ['a.cc'] = A, ['b.cc'] = B, ['c.cc'] = 'int helper(int v) { return v * 2; }\n' })
    eq('a.cc::helper@1', to_of(data, 'fa', 'helper'), 'its own call')
    eq('c.cc::helper@0', to_of(data, 'fb', 'helper'), 'another file\'s call names the real helper, not an ambiguity')
    data = extract({ ['a.cc'] = A, ['b.cc'] = B })
    eq(false, to_of(data, 'fb', 'helper'), 'and with no other helper, refused — never the local lambda')
    -- (passed on, the value can reach another file: no confinement, the CART-0230 rule)
    data = extract({ ['a.cc'] = 'void reg(int (*)(int));\nvoid fa() {\n    auto helper = [](int v) { return v; };\n    reg(helper);\n}\n', ['b.cc'] = B })
    local n
    for _, x in ipairs(data.nodes) do if x.name == 'helper' and x.file == 'a.cc' then n = x end end
    ok(n and not n.fnlocal, 'an escaped lambda is not confined')
end)
