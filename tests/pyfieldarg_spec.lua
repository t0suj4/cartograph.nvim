-- CART-2324: a python attribute ARGUMENT read `expr`, so grpc-python's generated adder — `grpc.unary_unary_rpc_method_handler
-- (servicer.ListRecommendations, …)` — did not say which method it registers (CART-2323). An attribute chain rooted in a
-- name is now a `field` argv entry, lua's dot_index shape: name = the dotted path, bd = the root's binder. A chain
-- through a call or a subscript is no path.

local ts = require 'cartograph.providers.treesitter'

test('pyfieldarg: an attribute argument rooted in a name is a field path; a call / subscript chain is not (CART-2324)', function ()
    if not parser_available('python') then skip 'no python parser' end
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    local fd = assert(io.open(root .. '/m.py', 'w'))
    fd:write(table.concat({
        'def add(servicer, server):',
        '    handler(servicer.ListRecommendations, pb.ListRequest.FromString, mk().x, xs[0].y, servicer)',
        '',
    }, '\n')); fd:close()
    local data = ts.extract(root); data.root = root
    local cv = require('cartograph.callview').of(data)
    local got
    for i = 1, cv.n do
        if cv.get(i, 'callee') == 'handler' then
            got = {}
            for j = 1, cv.argn(i) do got[j] = cv.aget(i, j, 'k') .. '=' .. tostring(cv.aget(i, j, 'name')) end
        end
    end
    eq({ 'field=servicer.ListRecommendations', 'field=pb.ListRequest.FromString', 'expr=nil', 'expr=nil', 'local=servicer' }, got)
    vim.fn.delete(root, 'rf')
end)
