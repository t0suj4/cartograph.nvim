-- CART-2326 (the user's decision (a), 2026-11-26): java and node gRPC servers have NO literal key in the tree — java's
-- generated <Svc>Grpc.java is built at compile time, node loads the .proto at runtime — so they link by the generator's
-- CONVENTION, on a lower rung and LOUDLY: the edge is `inferred` (never xlang) and carries `conv`, the convention it rests
-- on, which tools/grpcjoin.lua prints. java: `class X extends pkg.<Svc>Grpc.<Svc>ImplBase` (data.extends_ext) + each rpc
-- method by lowerCamel on X. node: `server.addService(<…>.<Svc>.service, { key: handler })`, keys by lowerCamel.

local ts = require 'cartograph.providers.treesitter'

local PROTO = table.concat({
    'syntax = "proto3";', 'package shop;',
    'service AdService { rpc GetAds(AdRequest) returns (AdResponse) {} }',
    'service CurrencyService { rpc Convert(ConvRequest) returns (Money) {} rpc GetSupportedCurrencies(Empty) returns (List) {} }',
    'service PaymentService { rpc Charge(ChargeRequest) returns (ChargeResponse) {} }',
    'message AdRequest {} message AdResponse {} message ConvRequest {} message Money {} message Empty {} message List {}',
    'message ChargeRequest {} message ChargeResponse {}',
    'service LogService { rpc Write(W) returns (W) {} }', 'message W {}',
}, '\n') .. '\n'
-- (the same service simple name under ANOTHER package: a node lookup by simple name would be ambiguous)
local PROTO2 = 'syntax = "proto3";\npackage other;\nservice LogService { rpc Write(W) returns (W) {} }\nmessage W {}\n'
local JAVA = table.concat({
    'package shop;',
    'public final class AdServer {',
    '  private static class AdServiceImpl extends shop.AdServiceGrpc.AdServiceImplBase {',
    '    public void getAds(AdRequest req, Object obs) { }',
    '    public void helper() { }',
    '  }',
    '  private static class Other extends shop.SomethingElse {',
    '    public void getAds(AdRequest req, Object obs) { }', -- (not the ImplBase: nothing)
    '  }',
    '  private static class Mixed extends shop.AdServiceGrpc.CartServiceImplBase {',
    '    public void getAds(AdRequest req, Object obs) { }', -- (<Svc>Grpc and <Svc>ImplBase disagree: nothing)
    '  }',
    '  private static class Foreign extends other.AdServiceGrpc.AdServiceImplBase {',
    '    public void getAds(AdRequest req, Object obs) { }', -- (package `other` declares no AdService: nothing)
    '  }',
    '}',
}, '\n') .. '\n'
local JAVA_CLIENT = 'package shop;\npublic class AdClient {\n  public void getAds() { }\n}\n'
local NODE = table.concat({
    'function convert(call, cb) { }',
    'function getSupportedCurrencies(call, cb) { }',
    'class Pay { static ChargeServiceHandler(call, cb) { } }',
    'function write(call, cb) { }',
    'function convertOld(call, cb) { }',
    'function main(server, shopProto, pkg) {',
    '  server.addService(shopProto.CurrencyService.service, { convert, getSupportedCurrencies })',
    '  server.addService(pkg.PaymentService.service, { charge: Pay.ChargeServiceHandler.bind(this) })',
    '  server.addService(shopProto.CurrencyService, { convert: convertOld })', -- (no `.service`: nothing)
    '  server.addService(pkg.LogService.service, { write })', -- (LogService under TWO packages: no key by simple name)
    '}',
}, '\n') .. '\n'

test('grpcconv: java and node servers link on the CONVENTION rung — inferred, conv named, never xlang (CART-2326)', function ()
    if not (parser_available('java') and parser_available('javascript')) then skip 'no java / javascript parser' end
    local root = vim.fn.tempname()
    for f, s in pairs({ ['demo.proto'] = PROTO, ['other.proto'] = PROTO2, ['AdServer.java'] = JAVA, ['AdClient.java'] = JAVA_CLIENT, ['server.js'] = NODE }) do
        vim.fn.mkdir(vim.fn.fnamemodify(root .. '/' .. f, ':h'), 'p')
        local fd = assert(io.open(root .. '/' .. f, 'w')); fd:write(s); fd:close()
    end
    local data = ts.extract(root); data.root = root
    require('cartograph.proto').attach(data)
    require('cartograph.xlang').link(data)
    local got, bad = {}, {}
    for _, e in ipairs(data.edges) do
        if e.from:match('^demo%.proto::') or e.from:match('^other%.proto::') then
            got[#got + 1] = e.to
            if e.xlang or not e.inferred or not e.conv then bad[#bad + 1] = e.to end
        end
    end
    table.sort(got)
    eq({ 'AdServer.java::AdServiceImpl::getAds@3', 'server.js::Pay.ChargeServiceHandler@2', 'server.js::convert@0',
        'server.js::getSupportedCurrencies@1' }, got, 'LogService is declared under two packages: no key by its simple name')
    eq({}, bad, 'every convention link is inferred and says its convention')
    vim.fn.delete(root, 'rf')
end)
