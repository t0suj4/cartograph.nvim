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
