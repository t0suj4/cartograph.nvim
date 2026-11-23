-- CART-2284 (after CART-2279/2282/2283): the environment a root is given — its shapes and their presets, the L2 profile,
-- the packs, the polyglot boundaries — was chosen from the DISK's files, while the extraction that followed read an
-- overlay or an archive; and two passes that read a project's configuration (erlfeatures: configure.ac / rebar.config,
-- go's go.mod for its module path) read the disk too. Each now reads through the transport the extraction gets. Every
-- marker below exists ONLY in the overlay world; the disk holds nothing of it.

local transport = require 'cartograph.transport'
local ts = require 'cartograph.providers.treesitter'
local shapes = require 'cartograph.shapes'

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
local function matched(probe)
    local out = {}
    for _, p in ipairs(probe) do if p.evidence then out[p.name] = p end end
    return out
end

test('shapes: detection and configure read the overlay — a marker file, an implied directory, a manifest head, a listing (CART-2284)', function ()
    local root, spec = world({ ['README.md'] = 'x' }, {
        ['package.json'] = '{ "name": "p", "main": "./lib/index.js" }',
        ['plugin/p.lua'] = 'x', ['lua/p.lua'] = 'y',          -- nvim-plugin: two DIRECTORIES only the overlay implies
        ['A.toc'] = '## Interface: 100000\n## Title: A\n',     -- wow-addon: the manifest's first bytes
        ['p.cabal'] = 'name: p\n',                             -- haskell: found by LISTING the root
    })
    local m = matched(shapes.probe(root, spec))
    local control = matched(shapes.probe(root))
    vim.fn.delete(root, 'rf')
    local node
    for name, p in pairs(m) do if p.config and p.config.profile == 'node' then node = p end end
    ok(node, 'the package.json shape: ' .. vim.inspect(vim.tbl_keys(m)))
    eq({ '^lib/index%.js$' }, node.config.entrypoints, 'configure read the overlay\'s package.json')
    local names = vim.tbl_keys(m)
    table.sort(names)
    for _, want in ipairs({ 'wow-addon' }) do ok(m[want], want .. ' detected: ' .. table.concat(names, ', ')) end
    local nvimish, cabal = false, false
    for name, p in pairs(m) do
        if tostring(p.evidence):find('plugin', 1, true) then nvimish = true end
        if tostring(p.evidence):find('p.cabal', 1, true) then cabal = true end
    end
    ok(nvimish, 'the plugin/ + lua/ directories the overlay implies: ' .. table.concat(names, ', '))
    ok(cabal, 'the .cabal found by listing: ' .. table.concat(names, ', '))
    eq({}, vim.tbl_keys(control), 'the control: the disk shows no shape at all')
end)

test('shapes: profile_for, packs_for and profiles_below select through the transport (CART-2284)', function ()
    local root, spec = world({ ['README.md'] = 'x' }, {
        ['package.json'] = '{ "name": "p" }',
        ['config/application.rb'] = 'module App; class Application < Rails::Application; end; end\n',
        ['sub/rebar.config'] = '{erl_opts, []}.\n',
    })
    local T = transport.build(spec)
    local pf = shapes.profile_for(root, T)
    local packs = shapes.packs_for(root, T)
    local below = shapes.profiles_below(root, 2, nil, T)
    local none = shapes.profile_for(root)
    vim.fn.delete(root, 'rf')
    -- (a root that exists ONLY in the transport's world — no directory on disk at all)
    local ghost = vim.fn.tempname()
    local below2 = shapes.profiles_below(ghost, 2, nil,
        transport.build({ { kind = 'overlay', files = { [ghost .. '/sub/rebar.config'] = '{erl_opts, []}.\n' } }, { kind = 'disk' } }))
    eq('sub', below2[1] and below2[1].dir, 'a root only the overlay holds is walked: ' .. vim.inspect(below2))
    ok(pf and pf.profile, 'a profile, from the overlay\'s markers: ' .. vim.inspect(pf))
    ok(vim.tbl_contains(packs, 'rails'), 'the rails pack: ' .. vim.inspect(packs))
    local subs = {}
    for _, r in ipairs(below) do subs[r.dir] = r.profile end
    ok(subs.sub, 'the sub-directory\'s marker, below the root: ' .. vim.inspect(below))
    eq(nil, none, 'the control: the disk implies no profile')
end)

test('extraction applies the environment the overlay implies, and its boundaries (CART-2284)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root, spec = world({ ['a.lua'] = 'return 1\n' }, {
        ['config/application.rb'] = 'module App; class Application < Rails::Application; end; end\n',
        ['package.json'] = '{ "name": "p" }',
        ['erl/rebar.config'] = '{erl_opts, []}.\n', -- (a build marker of ANOTHER language below: a polyglot root)
        ['erl/src/a.erl'] = '-module(a).\n',
    })
    local data = ts.extract(root, { transport = spec })
    local bd = require('cartograph.boundary').detect(root, { transport = spec })
    local ctl = ts.extract(root)
    vim.fn.delete(root, 'rf')
    ok(vim.tbl_contains(data.packs or {}, 'rails'), 'the rails pack the overlay\'s application.rb activates: ' .. vim.inspect(data.packs))
    ok(data.profile ~= nil, 'and a profile: ' .. tostring(data.profile))
    ok(bd.root_profile ~= nil, 'boundary detection sees the overlay\'s marker: ' .. vim.inspect(bd.root_profile))
    eq(false, bd.trivial, 'and the marker below it: a polyglot root')
    ok(data.profiles ~= nil, 'the extraction recorded those boundaries: ' .. vim.inspect(data.profiles))
    eq(nil, ctl.profiles, 'the control: no boundaries on disk')
    eq(nil, ctl.packs, 'the control: the disk activates no pack')
    eq(nil, ctl.profile, 'and no profile')
end)

test('erlfeatures: configure.ac, vars, rebar.config and the gated sources are read and listed through the transport (CART-2284)', function ()
    if not pcall(vim.treesitter.get_string_parser, '', 'erlang') then skip 'no erlang parser' end
    local F = require 'cartograph.erlfeatures'
    local root, spec = world({ ['README.md'] = 'x' }, {
        ['configure.ac'] = 'AC_ARG_ENABLE(sip, [AS_HELP_STRING([--enable-sip],[enable SIP support (default: no)])])\n',
        ['vars.config.in'] = '{sip, @sip@}.\n',
        ['rebar.config'] = "{erl_opts, [{if_var_true, sip, {d, 'SIP'}}]}.\n",
        ['src/mod_sip.erl'] = "-module(mod_sip).\n-ifndef('SIP').\nstub() -> ok.\n-else.\nreal() -> ok.\n-endif.\n",
    })
    local feats = F.features(root, transport.build(spec))
    local control = F.features(root)
    vim.fn.delete(root, 'rf')
    eq(1, #feats, vim.inspect(feats))
    eq('SIP', feats[1].macro)
    eq(false, feats[1].defined_by_default, 'configure.ac\'s default: no')
    eq(1, #feats[1].regions, 'the compiled-out branch of the overlay\'s mod_sip.erl')
    eq(0, #control, 'the control: the disk has none of it')
end)

test('go: a go.mod only the overlay holds names the module, so its own imports resolve (CART-2284)', function ()
    if not parser_available('go') then skip 'no go parser' end
    local files = {
        ['p/util.go'] = 'package p\nfunc New() int { return 1 }\n', -- (not eponymous: only the module path finds it)
        ['main.go'] = 'package main\nimport "example.com/m/p"\nfunc main() { p.New() }\n',
    }
    local root, spec = world(files, { ['go.mod'] = 'module example.com/m\n\ngo 1.22\n' })
    local data = ts.extract(root, { transport = spec })
    local root2 = world(files, {})
    local ctl = ts.extract(root2)
    vim.fn.delete(root, 'rf'); vim.fn.delete(root2, 'rf')
    local function imports(d)
        local out = {}
        for _, e in ipairs(d.edges) do if e.kind == 'import' and e.from == 'main.go' then out[#out + 1] = e.to end end
        return out
    end
    eq({ 'p/util.go' }, imports(data), 'the import of this module resolves to its directory\'s file')
    eq({}, imports(ctl), 'the control: with no go.mod, no module path, no directory')
end)
