-- CART-0833: nothing linked an rpc to the method that SERVES it (contract -> source = 0 on microservices-demo). A name
-- match is no key — the generated client stub and Unimplemented*Server carry the rpc's name and request type, and a
-- helper case-folds onto it. The REGISTRATION is: grpc-go's `<Svc>_ServiceDesc` literal names the wire path (CART-0826),
-- the generated `Register<Svc>Server` uses it, a call resolves to the module's own copy (CART-2321) and its server
-- argument is typed by its binder (CART-2322). The rpc gets an xlang ref to `<type>.<Method>` in the caller's package.

local ts = require 'cartograph.providers.treesitter'

local PROTO = 'syntax = "proto3";\npackage shop;\nservice CartService {\n  rpc AddItem(AddItemRequest) returns (Empty) {}\n  rpc GetCart(GetCartRequest) returns (Empty) {}\n  rpc Remove(GetCartRequest) returns (Empty) {}\n}\nmessage AddItemRequest { string id = 1; }\nmessage GetCartRequest { string id = 1; }\nmessage Empty {}\n'
local GEN = table.concat({
    'package genproto',
    '',
    'type cartServiceClient struct{}',
    'func (c *cartServiceClient) AddItem(ctx int, in *AddItemRequest, opts ...int) (*Empty, error) { return nil, nil }',
    'type UnimplementedCartServiceServer struct{}',
    'func (UnimplementedCartServiceServer) AddItem(int, *AddItemRequest) (*Empty, error) { return nil, nil }',
    'func RegisterCartServiceServer(s int, srv CartServiceServer) {',
    '\ts.RegisterService(&CartService_ServiceDesc, srv)',
    '}',
    'func _CartService_AddItem_Handler() {}',
    'func _CartService_GetCart_Handler() {}',
    'var CartService_ServiceDesc = grpc.ServiceDesc{',
    '\tServiceName: "shop.CartService",',
    '\tMethods: []grpc.MethodDesc{',
    '\t\t{ MethodName: "AddItem", Handler: _CartService_AddItem_Handler },',
    '\t\t{ MethodName: "GetCart", Handler: _CartService_GetCart_Handler },',
    '\t},',
    '}',
    -- (a LOOK-ALIKE: ServiceName and a MethodName, but no Handler — not grpc's descriptor)
    'var Decoy = Meta{ ServiceName: "shop.CartService", Methods: []M{ { MethodName: "Remove" } } }',
    'func RegisterDecoy(s int, srv int) { use(Decoy) }',
    -- (a function that WRITES the descriptor registers nothing)
    'func Reset(s int, srv int) { CartService_ServiceDesc = grpc.ServiceDesc{} }',
}, '\n') .. '\n'
local MAIN = table.concat({
    'package main',
    '',
    'import pb "example.com/shop/cart/genproto"',
    '',
    'type cartService struct{}',
    'func (c *cartService) AddItem(ctx int, in *pb.AddItemRequest) (*pb.Empty, error) { return nil, nil }',
    'func (c *cartService) addItem() {}',
    'func (c *cartService) Check() {}',
    'func (c *cartService) Remove() {}',
    '',
    'func main() {',
    '\tsvc := new(cartService)',
    '\tpb.RegisterCartServiceServer(0, svc)',
    '\tpb.RegisterDecoy(0, svc)',
    '\tpb.Reset(0, svc)',
    '}',
}, '\n') .. '\n'
local OTHER = table.concat({
    'package main',
    '',
    'import pb "example.com/shop/other/genproto"',
    '',
    'type impl struct{}',
    'type cartService struct{}', -- (the SAME type name in another package: only the caller's package counts)
    'func (c *cartService) AddItem() {}',
    'func (s *impl) AddItem() {}',
    'func mk() *impl { return nil }',
    '',
    'func main() {',
    '\tpb.RegisterCartServiceServer(0, mk())',
    '}',
}, '\n') .. '\n'

test('grpcserve: the rpc links to the REGISTERED type\'s method — never a stub, an Unimplemented server, a helper, an unregistered method or an untyped server (CART-0833)', function ()
    if not parser_available('go') then skip 'no go parser' end -- (proto.lua parses .proto itself)
    local root = vim.fn.tempname()
    for f, s in pairs({ ['demo.proto'] = PROTO,
        ['cart/go.mod'] = 'module example.com/shop/cart\n\ngo 1.21\n', ['cart/genproto/demo_grpc.pb.go'] = GEN, ['cart/main.go'] = MAIN,
        ['other/go.mod'] = 'module example.com/shop/other\n\ngo 1.21\n', ['other/genproto/demo_grpc.pb.go'] = GEN, ['other/main.go'] = OTHER }) do
        vim.fn.mkdir(vim.fn.fnamemodify(root .. '/' .. f, ':h'), 'p')
        local fd = assert(io.open(root .. '/' .. f, 'w')); fd:write(s); fd:close()
    end
    local data = ts.extract(root); data.root = root
    require('cartograph.proto').attach(data)
    local st = require('cartograph.xlang').link(data)
    local served = {}
    for _, e in ipairs(data.edges) do
        if e.from:match('^demo%.proto::') then served[#served + 1] = e.to .. (e.xlang and ' xlang' or '') .. (e.inferred and ' ~' or '') end
    end
    table.sort(served)
    eq({ 'cart/main.go::cartService.AddItem@5 xlang' }, served,
        'only the registered type\'s AddItem; GetCart has no method on it, the other service registers an untyped value')
    eq(1, st.served)
    vim.fn.delete(root, 'rf')
end)

-- CART-2323: the PYTHON server side. grpc-python's generated `add_<Svc>Servicer_to_server(servicer, server)` holds the wire
-- key — the service name a literal, each method a field of the servicer parameter (CART-2324) — and the registration
-- call's servicer is typed by its binder (CART-2325). Here the adder and the registration share one module, so the
-- call resolves without imports (python import edges are CART-2327).
local PY = table.concat({
    'import grpc',
    '',
    'def add_CartServiceServicer_to_server(server, servicer):',  -- (the servicer SECOND: the position is the parameter's)
    '    rpc_method_handlers = {',
    "        'AddItem': grpc.unary_unary_rpc_method_handler(servicer.AddItem),",
    "        'GetCart': grpc.unary_unary_rpc_method_handler(servicer.GetCart),",
    '    }',
    "    generic_handler = grpc.method_handlers_generic_handler('shop.CartService', rpc_method_handlers)",
    '    server.add_generic_rpc_handlers((generic_handler,))',
    "    log('registered')",                -- (another literal: only a DECLARED service name keys the wire)
    '',
    'class CartServiceStub(object):',
    '    def AddItem(self, request):',       -- a client stub method of the same name: never the implementation
    '        return None',
    '',
    'class Decoy:',                         -- (a typed value in the OTHER position, with the method too)
    '    def AddItem(self, request):',
    '        return None',
    '',
    'class CartService:',
    '    def AddItem(self, request, context):',
    '        return None',
    '    def helper(self):',
    '        return None',
    '',
    'def serve(server):',
    '    service = CartService()',
    '    srv = Decoy()',
    '    add_CartServiceServicer_to_server(srv, service)',
    '    add_CartServiceServicer_to_server(srv, make())', -- an untyped servicer: nothing
    '',
}, '\n')

test('grpcserve: python — the rpc links to the registered servicer class\'s method, never a stub, never an untyped servicer (CART-2323)', function ()
    if not parser_available('python') then skip 'no python parser' end
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    for f, s in pairs({ ['demo.proto'] = PROTO, ['server.py'] = PY }) do
        local fd = assert(io.open(root .. '/' .. f, 'w')); fd:write(s); fd:close()
    end
    local data = ts.extract(root); data.root = root
    require('cartograph.proto').attach(data)
    local st = require('cartograph.xlang').link(data)
    local served = {}
    for _, e in ipairs(data.edges) do
        if e.from:match('^demo%.proto::') then served[#served + 1] = e.to .. (e.xlang and ' xlang' or '') end
    end
    table.sort(served)
    eq({ 'server.py::CartService.AddItem@20 xlang' }, served, 'GetCart has no method on CartService; the stub and make() link nothing')
    eq(1, st.served)
    vim.fn.delete(root, 'rf')
end)
