-- CART-2278 (after CART-2275): shipped profiles baked the distilling host's paths into their data — luajit's
-- lua-language-server meta dir, nvim's runtime, OTP's lib, the wow-api checkout, zig's std, ruby-core's rbs gem and
-- gem_rbs_collection, erl-macros' include dir — and lsp hover, flowtype's host model, hostsummary, csig and ruby-rails
-- READ them as locations: on another machine each degraded silently. A source root is now a NAME, `root:<name>[@v]`,
-- resolved where it is used (config.source_roots, else a discovered install, else a refusal with its reason), and
-- provenance is a name plus a content hash.

local P = require 'cartograph.spec.profile'
local cfg = require 'cartograph.config'

local function with_roots(roots, fn)
    local saved = cfg.source_roots
    cfg.source_roots = roots
    for k in pairs(P._root_memo) do P._root_memo[k] = nil end
    local ok, err = pcall(fn)
    cfg.source_roots = saved
    for k in pairs(P._root_memo) do P._root_memo[k] = nil end
    assert(ok, err)
end

test('resolve_root: config wins, an install is discovered, anything else refuses with its reason (CART-2278)', function ()
    local dir = vim.fn.tempname(); vim.fn.mkdir(dir, 'p')
    with_roots({ ['wow-api'] = dir, ['zig-std'] = dir .. '/nope' }, function ()
        eq(dir, P.resolve_root('root:wow-api'), 'config.source_roots names it')
        local none, why = P.resolve_root('root:zig-std')
        eq(nil, none); ok(why:find('is not a directory', 1, true), why)
    end)
    with_roots({}, function ()
        local none, why = P.resolve_root('root:wow-api')
        eq(nil, none, 'no finder and no config: refused')
        ok(why:find("config.source_roots[\"wow-api\"]", 1, true), why)
        local saved = vim.env.VIMRUNTIME
        vim.env.VIMRUNTIME = dir
        local got = P.resolve_root('root:nvim-runtime')
        vim.env.VIMRUNTIME = saved
        eq(dir, got, 'discovered: the running nvim\'s $VIMRUNTIME')
        local b, whyb = P.resolve_root('/usr/lib/erlang/lib')
        eq(nil, b); ok(whyb:find('baked into the profile', 1, true), 'a baked host path is refused, never read: ' .. whyb)
        local i, whyi = P.resolve_root('node:20')
        eq(nil, i); ok(whyi:find('names no filesystem root', 1, true), whyi)
    end)
    vim.fn.delete(dir, 'rf')
end)

test('no shipped profile carries a host path, and erl-macros\' provenance is a name and a content hash (CART-2278)', function ()
    local hits = {}
    for _, f in ipairs(vim.fn.globpath(P.DIR, '*.mpack', false, true)) do
        local d = vim.mpack.decode(assert(io.open(f, 'rb')):read('a'))
        local function walk(t, path, depth)
            if depth > 14 then return end
            for k, v in pairs(t) do
                -- (an absolute path, at the start or embedded after a space: `… at /path/to/meta`)
                if type(v) == 'string' and (v:match('^/') or v:match('^~/') or v:match('%s/[%w_.-]+/')) then
                    hits[#hits + 1] = vim.fs.basename(f) .. path .. '.' .. tostring(k) .. '=' .. v:sub(1, 60)
                elseif type(v) == 'table' then walk(v, path .. '.' .. tostring(k), depth + 1) end
            end
        end
        walk(d, '', 0)
    end
    eq({}, hits)
    local em = P.load('erl-macros')
    eq('xmpp/include', em.source)
    ok(type(em.input) == 'table' and #em.input.sha256 == 64 and em.input.files > 0, vim.inspect(em.input))
    eq('root:rbs@' .. P.load('ruby-core').stamp.version, P.load('ruby-core').stamp.root, 'the rbs root names its exact version')
end)

test('flowtype\'s host model reads the runtime the NAME resolves to, and nothing from a baked path (CART-2278)', function ()
    local ft = require 'cartograph.flowtype'
    local dir = vim.fn.tempname(); vim.fn.mkdir(dir .. '/lua/vim/_core', 'p')
    local fd = assert(io.open(dir .. '/lua/vim/_core/shared.lua', 'w')); fd:write('-- the runtime\n'); fd:close()
    with_roots({ ['nvim-runtime'] = dir }, function ()
        local got = ft.hostmodel_sources('nvim', 'root:nvim-runtime')
        eq(1, #got); eq('-- the runtime\n', got[1][2])
        eq({}, ft.hostmodel_sources('nvim', dir), 'a baked absolute path: refused, not read')
    end)
    vim.fn.delete(dir, 'rf')
end)

test('hrldistill records the headers\' content hash and a short name, not where they sat (CART-2278)', function ()
    if not pcall(vim.treesitter.get_string_parser, '', 'erlang') then skip 'no erlang parser' end
    local dir = vim.fn.tempname() .. '/proj/include'; vim.fn.mkdir(dir, 'p')
    local text = '-define(NS_A, <<"urn:a">>).\n'
    local fd = assert(io.open(dir .. '/a.hrl', 'w')); fd:write(text); fd:close()
    local out = vim.fn.tempname() .. '.mpack'
    local repo = vim.fn.fnamemodify(debug.getinfo(1, 'S').source:sub(2), ':p:h:h')
    local r = vim.system({ vim.v.progpath, '--headless', '-u', 'NONE', '-l', repo .. '/tools/hrldistill.lua', '--from', dir, '--out', out },
        { text = true }):wait(60000)
    ok(r.code == 0, tostring(r.stdout) .. tostring(r.stderr))
    local d = vim.mpack.decode(assert(io.open(out, 'rb')):read('a'))
    vim.fn.delete(vim.fs.dirname(vim.fs.dirname(dir)), 'rf'); vim.fn.delete(out)
    eq('proj/include', d.source)
    eq({ sha256 = vim.fn.sha256('a.hrl\0' .. text .. '\0'), files = 1 }, d.input)
end)

test('csig reads its @meta directory where the profile\'s NAME resolves on this host (CART-2278)', function ()
    local csig = require 'cartograph.luajs.csig'
    local dir = vim.fn.tempname(); vim.fn.mkdir(dir, 'p')
    with_roots({ ['luals-meta'] = dir }, function ()
        eq(dir, csig.meta_dir({ sig_source = 'lua-language-server @meta: 20 file(s) at root:luals-meta' }))
        eq(nil, csig.meta_dir({ sig_source = 'lua-language-server @meta: 20 file(s) at ' .. dir }), 'a baked path is refused')
        eq(nil, csig.meta_dir({}))
    end)
    vim.fn.delete(dir, 'rf')
end)
