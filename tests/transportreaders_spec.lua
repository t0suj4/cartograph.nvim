-- CART-2279 (after CART-2277): the passes that read a graph's files read them through the graph's own transport at the
-- path store.abs_in names (source.text_reader / source.line_reader), never io.open(root .. '/' .. rel) — k8s, proto,
-- ansible, consumers' roster, versionfloor's declarations, grpcpeer, the .toc loader, flowtype's js/go module readers,
-- the template-sites tactic. Each test below puts one text on DISK and another in the graph's world (an overlay):
-- only a reader that goes through the transport answers from the graph's.

local source = require 'cartograph.source'
local ts = require 'cartograph.providers.treesitter'
local store = require 'cartograph.store'

-- disk: rel -> text written to the directory; graph: rel -> the text the graph's overlay holds at that path
local function world(disk, graph)
    local root = vim.fn.tempname()
    for rel, text in pairs(disk) do
        vim.fn.mkdir(vim.fs.dirname(root .. '/' .. rel), 'p')
        local fd = assert(io.open(root .. '/' .. rel, 'w')); fd:write(text); fd:close()
    end
    local files = {}
    for rel, text in pairs(graph or {}) do files[root .. '/' .. rel] = text end
    return root, { { kind = 'overlay', files = files }, { kind = 'disk' } }
end

test('text_reader: the graph\'s text through its transport; a bare root string is the disk (CART-2279)', function ()
    local root, tp = world({ ['f.txt'] = 'disk\r\n' }, { ['f.txt'] = 'graph\r\n' })
    eq('graph\n', source.text_reader({ root = root, transport = tp })('f.txt'), 'the overlay, as source text')
    eq('disk\n', source.text_reader(root)('f.txt'), 'a root string reads the disk')
    eq(nil, source.text_reader(root)('nope.txt'))
    vim.fn.delete(root, 'rf')
end)

test('k8s: manifests are read from the graph, not the disk (CART-2279)', function ()
    if not pcall(vim.treesitter.get_string_parser, '', 'yaml') then skip 'no yaml parser' end
    local svc = function (name) return 'apiVersion: v1\nkind: Service\nmetadata:\n  name: ' .. name .. '\nspec:\n  selector:\n    app: web\n' end
    local root, tp = world({ ['all.yaml'] = svc('disk-svc') }, { ['all.yaml'] = svc('web') })
    local data = { root = root, transport = tp, nodes = {}, edges = {}, schema = 1 }
    require('cartograph.k8s').attach(data)
    vim.fn.delete(root, 'rf')
    local have = {}
    for _, n in ipairs(data.nodes) do have[n.id] = true end
    ok(have['all.yaml::Service/web'] and not have['all.yaml::Service/disk-svc'], vim.inspect(vim.tbl_keys(have)))
end)

test('proto: a .proto is read from the graph, not the disk (CART-2279)', function ()
    local svc = function (s, r) return ('syntax = "proto3";\npackage shop;\nservice %s {\n  rpc %s(Req) returns (Req) {}\n}\nmessage Req { string id = 1; }\n'):format(s, r) end
    local root, tp = world({ ['a/demo.proto'] = svc('Disk', 'Gone') }, { ['a/demo.proto'] = svc('Cart', 'AddItem') })
    local s = require('cartograph.proto').attach({ root = root, transport = tp, nodes = {}, edges = {} })
    vim.fn.delete(root, 'rf')
    eq(1, s.by_qname['shop.Cart/AddItem'], vim.inspect(s.by_qname))
    eq(nil, s.by_qname['shop.Disk/Gone'])
end)

test('grpcpeer: given the graph, its .proto is read through the transport (CART-2279)', function ()
    local svc = function (s) return ('syntax = "proto3";\npackage shop;\nservice %s {\n  rpc Add(Req) returns (Req) {}\n}\nmessage Req { string id = 1; }\n'):format(s) end
    local root, tp = world({ ['a/shop.proto'] = svc('Disk') }, { ['a/shop.proto'] = svc('Cart') })
    local model = require('cartograph.grpcpeer').model(root, { data = { root = root, transport = tp } })
    vim.fn.delete(root, 'rf')
    local by = {}
    for _, op in ipairs(model.operations) do by[op.name] = true end
    ok(by.Cart_Add and not by.Disk_Add, vim.inspect(vim.tbl_keys(by)))
end)

test('ansible: playbooks are read from the graph, not the disk (CART-2279)', function ()
    if not pcall(vim.treesitter.get_string_parser, '', 'yaml') then skip 'no yaml parser' end
    local fix = vim.fn.getcwd() .. '/tests/fixtures/ansproj'
    local disk, graph = {}, {}
    for _, rel in ipairs({ 'handlers/main.yml', 'tasks/sub.yml', 'tasks/main.yml', 'defaults/main.yml' }) do
        local t = table.concat(vim.fn.readfile(fix .. '/' .. rel), '\n') .. '\n'
        graph[rel] = t
        disk[rel] = rel == 'handlers/main.yml' and t:gsub('restart sshd', 'renamed on disk') or t
    end
    local root, tp = world(disk, graph)
    local data = ts.extract(root)
    data.transport = tp
    local a = require('cartograph.ansible').attach(data)
    vim.fn.delete(root, 'rf')
    eq(5, a.handlers)
    local have = {}
    for _, n in ipairs(data.nodes) do have[n.id] = true end
    ok(have['handler::restart sshd'] and not have['handler::renamed on disk'], 'the graph\'s handler name')
end)

test('consumers.guard / roster: given the graph, a file is read through its transport (CART-2279)', function ()
    local root, tp = world({ ['lua/cartograph/probe.lua'] = "local cr = require 'cartograph.callrec'\nfor _, c in ipairs(data.calls) do print(cr.file(c)) end" },
        { ['lua/cartograph/probe.lua'] = 'for _, c in ipairs(data.calls) do print(c.file) end' })
    local b = require('cartograph.consumers').guard({ root = root, transport = tp }, { 'lua/cartograph/probe.lua' })
    vim.fn.delete(root, 'rf')
    eq(1, #b, 'the graph\'s file reads c.file raw: one breach (the disk copy is clean)')
end)

test('versionfloor: a project\'s declarations are read from the graph, not the disk (CART-2279)', function ()
    local vf = require 'cartograph.versionfloor'
    local root, tp = world({ ['tsconfig.json'] = '{ "compilerOptions": { "target": "ES5" } }' },
        { ['tsconfig.json'] = '{ "compilerOptions": { "target": "ES2022" } }' })
    local d = vf.declared({ root = root, transport = tp }, 'ECMAScript')
    eq('2009', vf.declared(root, 'ECMAScript').v, 'the control: a root string reads the disk (ES5)')
    vim.fn.delete(root, 'rf')
    eq('2022', d and d.v, 'the graph\'s tsconfig target')
end)

test('toc: given the graph, the manifest and what it lists are read through its transport (CART-2279)', function ()
    local fix = vim.fn.getcwd() .. '/tests/fixtures/toc'
    local disk, graph = {}, {}
    for _, f in ipairs(vim.fn.globpath(fix, '**/*', false, true)) do
        if vim.fn.isdirectory(f) == 0 then
            local rel = f:sub(#fix + 2)
            local t = table.concat(vim.fn.readfile(f), '\n') .. '\n'
            graph[rel] = t
            disk[rel] = rel:lower() == 'mini.toc' and '## Title: emptied on disk\n' or t
        end
    end
    local root, tp = world(disk, graph)
    local model = require('cartograph.toc').load(root, { root = root, transport = tp })
    local control = require('cartograph.toc').load(root)
    vim.fn.delete(root, 'rf')
    eq('core.lua', model and model.entries[1] and model.entries[1].file, 'the graph\'s manifest lists core.lua first')
    eq(0, control and #control.entries or 0, 'the control: the disk\'s manifest lists nothing')
end)

test('flowtype (ts): tsconfig `paths` are read from the graph, not the disk (CART-2279)', function ()
    if not parser_available('typescript') then skip 'no typescript parser' end
    local files = {
        ['src/lib/fmt.ts'] = 'export namespace Fmt { export function format(s: string) { return s; } }',
        ['src/index.ts'] = "export * from './lib/fmt'",
        ['example/use.ts'] = "import * as P from '@pkg'\nconst a = P.Fmt.format(\"x\")",
    }
    local disk = vim.deepcopy(files)
    disk['tsconfig.json'] = '{ "compilerOptions": {} }'
    local root, tp = world(disk, { ['tsconfig.json'] = '{ "compilerOptions": { "paths": { "@pkg": ["src/index.ts"] } } }' })
    local data = ts.extract(root)
    data.transport = tp
    store.ingest(data)
    local R = require('cartograph.flowtype').of(store, { open = false })
    vim.fn.delete(root, 'rf')
    local p
    for _, x in ipairs(R.probes) do if x.file == 'example/use.ts' and x.member == 'format' then p = x end end
    eq('exact', p and p.kind, 'resolved through the graph\'s tsconfig paths: ' .. vim.inspect(p))
end)

test('flowtype (go): go.mod and the go files are read from the graph, not the disk (CART-2279)', function ()
    if not parser_available('go') then skip 'no go parser' end
    local files = {
        ['p/p.go'] = 'package p\ntype T struct{}\nfunc (t *T) Get() int { return 1 }\ntype U struct{}\nfunc (u *U) Get() int { return 2 }\nfunc New() *T { return &T{} }\n',
        ['main.go'] = 'package main\nimport "example.com/m/p"\nfunc main() {\n\tt := p.New()\n\tt.Get()\n}\n',
    }
    local disk = vim.deepcopy(files)
    disk['go.mod'] = 'module other.org/x\n\ngo 1.22\n'
    local root, tp = world(disk, { ['go.mod'] = 'module example.com/m\n\ngo 1.22\n' })
    local data = ts.extract(root)
    data.transport = tp
    store.ingest(data)
    local R = require('cartograph.flowtype').of(store, { open = false })
    vim.fn.delete(root, 'rf')
    local p
    for _, x in ipairs(R.probes) do if x.file == 'main.go' and x.member == 'Get' then p = x end end
    ok(p and p.kind == 'exact' and tostring(p.targets[1]):match('T'), 'the graph\'s module path resolves the import: ' .. vim.inspect(p))
end)

test('template-sites: the tactic reads the graph\'s files, not the disk\'s (CART-2279)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local graph = 'local M = {}\nfunction M.f(x) return vim.json.encode(x) end\nreturn M\n'
    local root, tp = world({ ['a.lua'] = graph }, { ['a.lua'] = graph })
    local data = ts.extract(root)
    data.transport = tp
    store.ingest(data)
    -- (the disk loses the call after extraction; the graph's world still has it)
    local fd = assert(io.open(root .. '/a.lua', 'w')); fd:write('local M = {}\nreturn M\n'); fd:close()
    local r = require('cartograph.toolbelt').run(store, 'template-sites', { example = 'vim.json.encode(x)', holes = { 'x' }, files = { 'a.lua' } })
    vim.fn.delete(root, 'rf')
    local v = r and (r.value or r)
    eq(1, v and v.sites and #v.sites or 0, 'the site in the graph\'s a.lua: ' .. vim.inspect(r):sub(1, 300))
end)

test('k8s: skaffold\'s image map and a kustomization\'s kind are read from the graph, not the disk (CART-2279)', function ()
    if not pcall(vim.treesitter.get_string_parser, '', 'yaml') then skip 'no yaml parser' end
    local dep = table.concat({
        'apiVersion: apps/v1', 'kind: Deployment', 'metadata:', '  name: cart', 'spec:', '  selector:', '    matchLabels:',
        '      app: cart', '  template:', '    metadata:', '      labels:', '        app: cart', '    spec:', '      containers:',
        '      - name: cart', '        image: gcr.io/x/cart:1', '        envFrom:', '        - configMapRef:',
        '            name: absent-cm', '' }, '\n')
    local root, tp = world({
        ['comp/dep.yaml'] = dep,
        ['comp/kustomization.yaml'] = 'apiVersion: kustomize.config.k8s.io/v1beta1\nkind: Kustomization\nresources:\n- dep.yaml\n',
        ['skaffold.yaml'] = 'build:\n  artifacts:\n  - image: other\n    context: src/other\n',
    }, {
        ['comp/kustomization.yaml'] = 'apiVersion: kustomize.config.k8s.io/v1alpha1\nkind: Component\nresources:\n- dep.yaml\n',
        ['skaffold.yaml'] = 'build:\n  artifacts:\n  - image: cart\n    context: src/cart\n',
    })
    local data = { root = root, transport = tp, nodes = {}, edges = {}, schema = 1 }
    local st = require('cartograph.k8s').attach(data)
    vim.fn.delete(root, 'rf')
    eq(nil, (st.unmapped or {}).cart, 'the graph\'s skaffold.yaml maps the cart image: ' .. vim.inspect(st.unmapped))
    eq(1, st.soft and st.soft.composed, 'the graph\'s kustomization is a Component: the absent ConfigMap is composed, not dangling: '
        .. vim.inspect(st.soft and st.soft.dangling))
end)

test('toc.attach and versionfloor.invariant hand the graph on, so its files are read through the transport (CART-2279)', function ()
    local vf = require 'cartograph.versionfloor'
    local root, tp = world({ ['tsconfig.json'] = '{ "compilerOptions": { "target": "ES5" } }' },
        { ['tsconfig.json'] = '{ "compilerOptions": { "target": "ES2022" } }' })
    local r = vf.invariant({ data = { root = root, transport = tp } }, '2015', {}, 'ECMAScript')
    vim.fn.delete(root, 'rf')
    eq('2022', r.declared and r.declared.v, 'invariant read the graph\'s tsconfig: ' .. vim.inspect(r))
    local fix = vim.fn.getcwd() .. '/tests/fixtures/toc'
    local disk, graph = {}, {}
    for _, f in ipairs(vim.fn.globpath(fix, '**/*', false, true)) do
        if vim.fn.isdirectory(f) == 0 then
            local rel = f:sub(#fix + 2)
            local t = table.concat(vim.fn.readfile(f), '\n') .. '\n'
            graph[rel] = t
            disk[rel] = rel:lower() == 'mini.toc' and '## Title: emptied on disk\n' or t
        end
    end
    local root2, tp2 = world(disk, graph)
    local fake = { data = { root = root2, transport = tp2 }, files = {} }
    local model = require('cartograph.toc').attach(fake)
    vim.fn.delete(root2, 'rf')
    eq('core.lua', model and model.entries[1] and model.entries[1].file, 'toc.attach read the graph\'s manifest')
end)
