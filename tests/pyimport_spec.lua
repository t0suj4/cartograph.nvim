-- CART-2327: python had a resolve_import and NO import query, so no python file had an `import` edge, and a
-- module-qualified call resolved only by a corpus-unique name: microservices-demo's
-- `demo_pb2_grpc.add_RecommendationServiceServicer_to_server(service, server)` refused among two vendored copies. Now
-- `import a.b [as z]` and `from m import x [as y]` emit import edges (bind / members), relative imports resolve from the
-- importer's package, and a bare import also tries the importer's PROJECT root (its nearest pyproject.toml / setup.py /
-- setup.cfg / requirements.txt) — never "any directory without __init__.py", which took `import consul` (a library) for
-- a sibling consul.py in a namespace package.

local ts = require 'cartograph.providers.treesitter'

local function build(files)
    local root = vim.fn.tempname()
    for f, s in pairs(files) do
        vim.fn.mkdir(vim.fn.fnamemodify(root .. '/' .. f, ':h'), 'p')
        local fd = assert(io.open(root .. '/' .. f, 'w')); fd:write(s); fd:close()
    end
    local d = ts.extract(root); d.root = root
    local imports, to = {}, {}
    for _, e in ipairs(d.edges) do if e.kind == 'import' then imports[#imports + 1] = e.from .. ' -> ' .. e.to .. (e.bind and (' as ' .. e.bind) or '') end end
    table.sort(imports)
    local cv = require('cartograph.callview').of(d)
    for i = 1, cv.n do to[cv.get(i, 'file') .. ':' .. cv.get(i, 'callee')] = cv.get(i, 'to') or false end
    vim.fn.delete(root, 'rf')
    return imports, to
end

local GEN = 'def add_svc(servicer, server):\n    return 1\n'

test('pyimport: two services, each with its project root and a vendored module — each call reaches its OWN copy (CART-2327)', function ()
    if not parser_available('python') then skip 'no python parser' end
    local imports, to = build({
        ['a/requirements.txt'] = 'grpcio\n', ['a/gen.py'] = GEN,
        ['a/server.py'] = 'import gen\n\ndef serve():\n    gen.add_svc(1, 2)\n',
        ['b/requirements.txt'] = 'grpcio\n', ['b/gen.py'] = GEN,
        ['b/server.py'] = 'import gen as g\n\ndef serve():\n    g.add_svc(1, 2)\n',
    })
    eq({ 'a/server.py -> a/gen.py as gen', 'b/server.py -> b/gen.py as g' }, imports)
    eq('a/gen.py::add_svc@0', to['a/server.py:add_svc'])
    eq('b/gen.py::add_svc@0', to['b/server.py:add_svc'])
end)

test('pyimport: a package import, a relative from-import; a library name never a sibling without a project root (CART-2327)', function ()
    if not parser_available('python') then skip 'no python parser' end
    local imports, to = build({
        ['pkg/__init__.py'] = '', ['pkg/util.py'] = 'def helper():\n    return 1\n',
        ['other/x.py'] = 'def helper():\n    return 2\n', -- (a second helper: only the from-import decides)
        ['pkg/use.py'] = 'from .util import helper\nfrom pkg import util\n\ndef f():\n    return helper()\n',
        -- (no manifest anywhere: `import consul` is the library, not plugins/consul.py)
        ['plugins/consul.py'] = 'import consul\n\ndef main():\n    return consul.Consul()\n',
        ['plugins/consul_kv.py'] = 'import consul\n\ndef main():\n    return consul.Consul()\n',
    })
    eq({ 'pkg/use.py -> pkg/__init__.py', 'pkg/use.py -> pkg/util.py' }, imports)
    eq('pkg/util.py::helper@0', to['pkg/use.py:helper'], 'the relative from-import names the member')
    eq(false, to['plugins/consul_kv.py:Consul'], 'a library call stays unresolved')
end)
