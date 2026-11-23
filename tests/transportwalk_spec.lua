-- CART-2283 (after CART-2279/2282): the passes that FIND files walked the disk — k8s, ansible, toc, versionfloor's
-- gemspecs, symfony's yaml and twig, grpcpeer — so an overlay or archive world found the disk's file set, or none,
-- before any reader ran. They walk the graph's transport now (source.transport(data).dir, as proto.find did), and the
-- transport's dir MERGES what an overlay adds under a directory: an overlay claims only its file paths, so a walk had
-- never seen a file that exists only in the overlay world. Every test below puts the file ONLY in the overlay.

local transport = require 'cartograph.transport'
local ts = require 'cartograph.providers.treesitter'

-- disk: rel -> text on disk; only: rel -> text that exists ONLY in the overlay world
local function world(disk, only)
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    for rel, text in pairs(disk) do
        vim.fn.mkdir(vim.fs.dirname(root .. '/' .. rel), 'p')
        local fd = assert(io.open(root .. '/' .. rel, 'w')); fd:write(text); fd:close()
    end
    local files = {}
    for rel, text in pairs(only) do files[root .. '/' .. rel] = text end
    return root, { { kind = 'overlay', files = files }, { kind = 'disk' } }
end
local function names(it)
    local out = {}
    for n, t in it do out[#out + 1] = n .. ':' .. t end
    table.sort(out)
    return out
end

test('transport.dir: an overlay\'s own files and directories are listed beside the disk\'s, each once (CART-2283)', function ()
    local root, spec = world({ ['a.lua'] = 'x', ['sub/b.lua'] = 'y' }, { ['new.lua'] = 'z', ['a.lua'] = 'w', ['deep/x/c.lua'] = 'q', ['sub/d.lua'] = 'r' })
    local T = transport.build(spec)
    eq({ 'a.lua:file', 'deep:directory', 'new.lua:file', 'sub:directory' }, names(T.dir(root)))
    eq({ 'b.lua:file', 'd.lua:file' }, names(T.dir(root .. '/sub')))
    eq({ 'x:directory' }, names(T.dir(root .. '/deep')), 'a directory that exists only in the overlay')
    eq({ 'a.lua:file', 'sub:directory' }, names(transport.build({ { kind = 'disk' } }).dir(root)), 'no overlay: the disk alone')
    vim.fn.delete(root, 'rf')
end)

test('extraction finds a file that exists only in the overlay world (CART-2283)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root, spec = world({ ['a.lua'] = 'local M = {}\nreturn M\n' }, { ['b.lua'] = 'local B = {}\nfunction B.only() end\nreturn B\n' })
    local data = ts.extract(root, { transport = spec })
    vim.fn.delete(root, 'rf')
    local n = 0
    for _, x in ipairs(data.nodes) do if x.name == 'B.only' then n = n + 1 end end
    eq(1, n, 'b.lua was walked')
end)

test('k8s and proto find a manifest that exists only in the overlay (CART-2283)', function ()
    if not pcall(vim.treesitter.get_string_parser, '', 'yaml') then skip 'no yaml parser' end
    local root, spec = world({ ['README.md'] = 'x' }, {
        ['k8s/svc.yaml'] = 'apiVersion: v1\nkind: Service\nmetadata:\n  name: web\nspec:\n  selector:\n    app: web\n',
        ['p/demo.proto'] = 'syntax = "proto3";\npackage shop;\nservice Cart {\n  rpc Add(R) returns (R) {}\n}\nmessage R { string id = 1; }\n',
    })
    local data = { root = root, transport = spec, nodes = {}, edges = {}, schema = 1 }
    require('cartograph.k8s').attach(data)
    local ps = require('cartograph.proto').attach(data)
    local gmodel = require('cartograph.grpcpeer').model(root, { data = data })
    vim.fn.delete(root, 'rf')
    local have = {}
    for _, n in ipairs(data.nodes) do have[n.id] = true end
    ok(have['k8s/svc.yaml::Service/web'], 'k8s: ' .. vim.inspect(vim.tbl_keys(have)))
    eq(1, ps.by_qname['shop.Cart/Add'], 'proto')
    eq(1, #gmodel.operations, 'grpcpeer')
end)

test('ansible finds a playbook that exists only in the overlay (CART-2283)', function ()
    if not pcall(vim.treesitter.get_string_parser, '', 'yaml') then skip 'no yaml parser' end
    local root, spec = world({ ['README.md'] = 'x' }, {
        ['handlers/main.yml'] = '---\n- name: restart web\n  ansible.builtin.service:\n    name: web\n    state: restarted\n',
        ['tasks/main.yml'] = '---\n- name: conf\n  ansible.builtin.template:\n    src: a\n    dest: b\n  notify: restart web\n',
    })
    local data = ts.extract(root, { transport = spec })
    local a = require('cartograph.ansible').attach(data)
    vim.fn.delete(root, 'rf')
    eq(1, a.handlers)
    eq(1, a.links)
end)

test('toc resolves a listed file that exists only in the overlay (CART-2283)', function ()
    local root, spec = world({ ['mini.toc'] = '## Title: mini\ncore.lua\nlate.lua\n', ['core.lua'] = 'x = 1\n' }, { ['late.lua'] = 'y = 2\n' })
    local model = require('cartograph.toc').load(root, { root = root, transport = spec })
    local control = require('cartograph.toc').load(root)
    vim.fn.delete(root, 'rf')
    eq({ 'core.lua', 'late.lua' }, vim.tbl_map(function (e) return e.file end, model.entries))
    eq(1, #control.entries, 'the control: on disk, late.lua is not there')
end)

test('versionfloor finds a gemspec that exists only in the overlay (CART-2283)', function ()
    local root, spec = world({ ['README.md'] = 'x' }, { ['g.gemspec'] = 'Gem::Specification.new { |s| s.required_ruby_version = ">= 3.1" }\n' })
    local d = require('cartograph.versionfloor').declared({ root = root, transport = spec }, 'ruby')
    vim.fn.delete(root, 'rf')
    eq('3.1', d and d.v)
end)

test('symfony finds routes and templates that exist only in the overlay (CART-2283)', function ()
    if not parser_available('php') then skip 'no php parser' end
    local fix = vim.fn.getcwd() .. '/tests/fixtures/sfproj'
    local disk, only = {}, {}
    for _, f in ipairs(vim.fn.globpath(fix, '**/*', false, true)) do
        if vim.fn.isdirectory(f) == 0 then
            local rel = f:sub(#fix + 2)
            local t = table.concat(vim.fn.readfile(f), '\n') .. '\n'
            if rel:match('%.yaml$') or rel:match('%.twig$') then only[rel] = t else disk[rel] = t end
        end
    end
    local root, spec = world(disk, only)
    local data = ts.extract(root, { transport = spec })
    local sf = require('cartograph.symfony').attach(data)
    vim.fn.delete(root, 'rf')
    eq(6, sf.routes, 'the routes in the overlay\'s yaml')
    eq(4, sf.templates, 'and its twig templates')
end)

-- ── CART-2286: the three remaining walks — the tokens provider's, helmgraph's chart templates, the Lua spec's package
-- boundary (pkg_dir: a manifest looked for, and a directory listed) ─────────────────────────────────────────────────

test('tokens provider: a file only the overlay holds is walked, read and stamped, and the graph records the stack (CART-2286)', function ()
    local root, spec = world({ ['a.fs'] = ': one 1 ;\n' }, { ['b.fs'] = ': only 2 ;\n' })
    local data = require('cartograph.providers.tokens').extract(root, { transport = spec })
    vim.fn.delete(root, 'rf')
    local defs = {}
    for _, n in ipairs(data.nodes) do if n.kind ~= 'module' then defs[n.name] = true end end
    ok(defs.only and defs.one, 'both files\' words: ' .. vim.inspect(vim.tbl_keys(defs)))
    ok(tostring(data.stamps['b.fs']):match('^overlay:'), 'stamped by the overlay: ' .. tostring(data.stamps['b.fs']))
    eq(spec, data.transport)
end)

test('helmgraph: a chart only the overlay holds is found and read (CART-2286)', function ()
    if not pcall(vim.treesitter.get_string_parser, '', 'helm') then skip 'no helm grammar' end
    local root, spec = world({ ['README.md'] = 'x' }, {
        ['shop/Chart.yaml'] = 'apiVersion: v2\nname: shop\nversion: 0.1.0\n',
        ['shop/values.yaml'] = 'image:\n  repo: shop\n',
        ['shop/templates/d.yaml'] = 'image: {{ .Values.image.repo }}\n',
        ['shop/templates/.hidden.yaml'] = 'image: {{ .Values.image.repo }}\n',
    })
    local data = { root = root, transport = spec, nodes = {}, edges = {}, schema = 1 }
    local st = require('cartograph.helmgraph').attach(data)
    vim.fn.delete(root, 'rf')
    eq(1, st.charts)
    eq(1, st.templates, 'd.yaml — and not the dotfile, which globpath never matched')
    eq(1, st.reads)
end)

test('lua spec: a package manifest only the overlay holds makes the boundary (CART-2286)', function ()
    local S = require 'cartograph.spec.lua'
    local root, spec = world({ ['modA/x.lua'] = 'return 1\n' }, { ['modA/info.json'] = '{ "name": "modA" }\n' })
    local T = transport.build(spec)
    eq('modA', S.scope('modA/x.lua', nil, root, T), 'the manifest is in the graph\'s world')
    -- (package_of on its OWN root: pkg_dir memoizes per root and directory)
    local rootp, specp = world({ ['modP/x.lua'] = 'return 1\n' }, { ['modP/info.json'] = '{ "name": "modP" }\n' })
    local seg, eco = S.package_of('modP/x.lua', rootp, transport.build(specp))
    vim.fn.delete(rootp, 'rf')
    eq('modP', seg); eq('lua-factorio', eco)
    local root2 = world({ ['modB/x.lua'] = 'return 1\n' }, { ['modB/modB.toc'] = '## Title: B\n' })
    local spec2 = { { kind = 'overlay', files = { [root2 .. '/modB/modB.toc'] = '## Title: B\n' } }, { kind = 'disk' } }
    eq('modB', S.scope('modB/x.lua', nil, root2, transport.build(spec2)), 'a manifest named after its directory')
    local root3 = world({ ['modC/x.lua'] = 'return 1\n' }, {})
    local spec3 = { { kind = 'overlay', files = { [root3 .. '/modC/Other.toc'] = '## Title: C\n' } }, { kind = 'disk' } }
    eq('modC', S.scope('modC/x.lua', nil, root3, transport.build(spec3)), 'one found by LISTING the directory (the extension scan)')
    -- (the control on its OWN root: pkg_dir memoizes per root and directory for the extraction epoch, where the stack is fixed)
    local root4 = world({ ['modD/x.lua'] = 'return 1\n' }, {})
    eq('', S.scope('modD/x.lua', nil, root4), 'the control: the disk has no manifest')
    vim.fn.delete(root, 'rf'); vim.fn.delete(root2, 'rf'); vim.fn.delete(root3, 'rf'); vim.fn.delete(root4, 'rf')
end)

test('lua spec end to end: package manifests only the overlay holds make extraction resolve within the package (CART-2286)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local files = { ['modA/a.lua'] = 'function helper() return 1 end\n', ['modA/c.lua'] = 'local x = helper()\n',
        ['modA/d.lua'] = 'script.on_init(helper)\n', ['modB/b.lua'] = 'function helper() return 2 end\n' }
    local function mention_of(data)
        for _, e in ipairs(data.edges) do if e.from == 'modA/d.lua' and e.to:match('helper') then return e.to end end
    end
    local function call_of(data)
        for _, c in ipairs(data.calls) do if c.callee == 'helper' then return c end end
    end
    local root, spec = world(files, { ['modA/info.json'] = '{"name":"modA"}', ['modB/info.json'] = '{"name":"modB"}' })
    local data = ts.extract(root, { transport = spec })
    local c, m = call_of(data), mention_of(data)
    -- (the whole-graph lookups the id pass / refresh / the store build read the same boundaries — in a FRESH epoch, as
    -- after a warm open with no extraction: pkg_dir's memo would otherwise answer from the extraction's)
    require('cartograph.validity').bump('extract')
    local L = ts.lookups(data.nodes, root, nil, data.edges, require('cartograph.source').transport(data))
    local root2 = world(files, {})
    local data2 = ts.extract(root2)
    local d, m2 = call_of(data2), mention_of(data2)
    vim.fn.delete(root, 'rf'); vim.fn.delete(root2, 'rf')
    eq('modA/a.lua::helper@0', c and c.to, 'the mod\'s own helper: its boundary came from the overlay\'s info.json')
    eq('modA/a.lua::helper@0', m, 'and the mention passed as a callback')
    eq('modA', L.scopes and L.scopes['modA/c.lua'], 'lookups: the package scope')
    eq(nil, d and d.to, 'the control: on disk there are no packages, and two helpers are ambiguous')
    eq(nil, m2, 'nor is the mention resolved')
end)
