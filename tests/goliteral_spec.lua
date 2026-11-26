-- CART-0826: a go const's literal VALUE never entered the graph — `c.cc.Invoke(ctx, CartService_AddItem_FullMethodName,
-- …)` carried the identifier and nothing connected it to "/hipstershop.CartService/AddItem" — and neither did a direct
-- go string argument (every one read `expr`: hugo 0 literal arguments of 24,556), nor a composite literal's fields
-- (grpc-go's `<Svc>_ServiceDesc`: ServiceName / MethodName / Handler, the server side's exact wire key, CART-0833).
-- And once go keys were literals, a DISCOVERED registry (an in-process table) linked across languages: Go-RED's
-- `propertyType(…, "change")` reached theme.ts's onChange. A discovered binding now links within one language family.

local ts, xl = require 'cartograph.providers.treesitter', require 'cartograph.xlang'

local function tree(files)
    local root = vim.fn.tempname()
    for rel, t in pairs(files) do
        vim.fn.mkdir(vim.fn.fnamemodify(root .. '/' .. rel, ':h'), 'p')
        local fd = assert(io.open(root .. '/' .. rel, 'w')); fd:write(t); fd:close()
    end
    return root
end
local function args_of(data, callee)
    local cv = require('cartograph.callview').of(data)
    for i = 1, cv.n do
        if cv.get(i, 'callee') == callee then
            local out = {}
            for j = 1, cv.argn(i) do out[j] = cv.aget(i, j, 'k') .. '=' .. tostring(cv.aget(i, j, 'v') or cv.aget(i, j, 'name')) end
            return out
        end
    end
end

local GEN = table.concat({
    'package genproto',
    '',
    'const (',
    '\tCartService_AddItem_FullMethodName = "/hipstershop.CartService/AddItem"',
    '\tRaw = `r/aw`',
    ')',
    '',
    'func Invoke(a ...interface{}) {}',
    'func _CartService_AddItem_Handler() {}',
    '',
    'func call(ctx int) {',
    '\tInvoke(ctx, CartService_AddItem_FullMethodName, "direct", Raw, "t\\tab", "u\\u00e9", `d/irect`)',
    '}',
    '',
    'var CartService_ServiceDesc = grpc.ServiceDesc{',
    '\tServiceName: "hipstershop.CartService",',
    '\tMethods: []grpc.MethodDesc{',
    '\t\t{',
    '\t\t\tMethodName: "AddItem",',
    '\t\t\tHandler:    _CartService_AddItem_Handler,',
    '\t\t},',
    '\t},',
    '\tMetadata: "demo.proto",',
    '}',
}, '\n') .. '\n'

test('goliteral: a const folds to its literal at the call, a direct / raw string is a literal, an unknown escape is not (CART-0826)', function ()
    if not parser_available('go') then skip 'no go parser' end
    local root = tree({ ['gen.go'] = GEN })
    local data = ts.extract(root); data.root = root
    require('cartograph.postpass').run(data, { say = function () end })
    eq({ 'local=ctx', 'lit=/hipstershop.CartService/AddItem', 'lit=direct', 'lit=r/aw', 'lit=t\tab', 'expr=nil', 'lit=d/irect' }, args_of(data, 'Invoke'))
    vim.fn.delete(root, 'rf')
end)

test('goliteral: a composite literal is the var node\'s data, keyed by field — grpc-go\'s ServiceDesc (CART-0826)', function ()
    if not parser_available('go') then skip 'no go parser' end
    local root = tree({ ['gen.go'] = GEN })
    local data = ts.extract(root); data.root = root
    local desc
    for _, n in ipairs(data.nodes) do if n.name == 'CartService_ServiceDesc' then desc = n end end
    ok(desc and desc.data, vim.inspect(desc))
    eq('hipstershop.CartService', desc.data.ServiceName)
    eq('demo.proto', desc.data.Metadata)
    eq('AddItem', desc.data.Methods[1].MethodName)
    eq({ ref = '_CartService_AddItem_Handler' }, desc.data.Methods[1].Handler)
    vim.fn.delete(root, 'rf')
end)

test('goliteral: a DISCOVERED registry links within one language family; a declared one still crosses (CART-0826)', function ()
    if not (parser_available('go') and parser_available('lua')) then skip 'no go / lua parser' end
    local root = tree({
        ['reg.lua'] = 'local M = {}\nlocal t = {}\nfunction M.hook(fn, key) t[key] = fn end\nfunction M.fire(key) return t[key]() end\nreturn M\n',
        ['a.lua'] = "local R = require 'reg'\nlocal function on_beta() return 2 end\nR.hook(on_beta, 'beta')\nreturn {}\n",
        ['b.lua'] = "local R = require 'reg'\nlocal function go() return R.fire('beta') end\nreturn go\n",
        ['g.go'] = 'package main\n\nfunc fire(k string) {}\n\nfunc gofire() {\n\tfire("beta")\n}\n' })
    local function refs(discovered)
        local data = ts.extract(root); data.root = root
        xl.link(data, { { export = { verb = 'hook', fn = 1, name = 2 }, import = { verb = 'fire', name = 1 }, discovered = discovered or nil } })
        local out = {}
        for _, e in ipairs(data.edges) do if e.kind == 'ref' and e.to:match('::on_beta@') then out[#out + 1] = e.from end end
        table.sort(out)
        return out
    end
    eq({ 'b.lua::go@1' }, refs(true), 'discovered: lua\'s importer only — go\'s fire("beta") cannot reach a lua table')
    eq({ 'b.lua::go@1', 'g.go::gofire@4' }, refs(false), 'declared: a person vouched for the boundary, it crosses')
    vim.fn.delete(root, 'rf')
end)
