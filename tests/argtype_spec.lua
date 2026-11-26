-- CART-2322: a local passed as a call ARGUMENT carries its binder's type where the scope model knows it. The go binder
-- model typed `svc := &checkoutService{}` (CART-1599) for a RECEIVER only, so `pb.RegisterCheckoutServiceServer(srv,
-- svc)` could not say which type it registers (CART-0833). argv's `ty` rides the raw entry and the folded column alike;
-- the builtin `new(T)` is a typed value too (microservices-demo's `svc := new(checkoutService)`).

local ts = require 'cartograph.providers.treesitter'
local store = require 'cartograph.store'

local SRC = table.concat({
    'package main',
    '',
    'type T struct{}',
    '',
    'func mk() *T { return nil }',
    'func reg(a ...interface{}) {}',
    '',
    'func run(p *T) {',
    '\tsvc := &T{}',
    '\ts2 := new(T)',
    '\ts3 := T{}',
    '\tvar v T',
    '\tx := mk()',
    '\treg(svc, s2, s3, v, x, p)',
    '}',
}, '\n') .. '\n'

test('argtype: a go argument carries its binder\'s type — composite literal, new(T), var T, a param; a call\'s result none (CART-2322)', function ()
    if not parser_available('go') then skip 'no go parser' end
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    local fd = assert(io.open(root .. '/main.go', 'w')); fd:write(SRC); fd:close()
    local d = ts.extract(root); d.root = root
    local function types(cv)
        for i = 1, cv.n do
            if cv.get(i, 'callee') == 'reg' then
                local out = {}
                for j = 1, cv.argn(i) do out[j] = cv.aget(i, j, 'ty') or false end
                return out
            end
        end
    end
    local want = { 'T', 'T', 'T', 'T', false, 'T' }
    eq(want, types(require('cartograph.callview').of(d)), 'the raw argv entries')
    store.ingest(d) -- (folds argv into columns: argv.fold)
    local argv = require 'cartograph.argv'
    local got
    for _, c in ipairs(store.data.calls) do
        if c.callee == 'reg' then
            ok(c._av ~= nil, 'the call FOLDED: `ty` is a column, not a field that keeps the call raw (the 197 MB fold)')
            got = {}; for j = 1, argv.n(c) do got[j] = argv.at(c, j).ty or false end
        end
    end
    eq(want, got, 'and the folded columns')
    vim.fn.delete(root, 'rf')
end)
