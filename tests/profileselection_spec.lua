-- CART-2065: which runtime profile a root gets, and WHY — the shape rule and the markers it matched, the profile, the
-- runtime and language version the profile implies, and the Lua dialect the files were parsed under. FLOW-0106 had to
-- grep shapes.lua to learn why a factorio mod dumps at ver 52; the answer now rides in every envelope's
-- `graph.profile` and in graph_info's `profile-selection` note.

local ts = require 'cartograph.providers.treesitter'
local agent = require 'cartograph.agent'

local function w(path, text)
    vim.fn.mkdir(vim.fs.dirname(path), 'p')
    local fd = assert(io.open(path, 'w')); fd:write(text); fd:close()
end

local function info(files, tweak)
    local root = vim.fn.tempname()
    for rel, text in pairs(files) do w(root .. '/' .. rel, text) end
    local store = require 'cartograph.store'
    local d = ts.extract(root); d.root = root
    if tweak then tweak(d) end
    store.ingest(d)
    local a = agent.answer(store, 'graph_info', {})
    vim.fn.delete(root, 'rf')
    local note
    for _, n in ipairs(a.notes or {}) do if n.kind == 'profile-selection' then note = n end end
    return a.graph.profile, note, root
end

test('a factorio mod names its shape rule, markers, profile, runtime and dialect (CART-2065)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local pd, note, root = info({ ['info.json'] = '{"name":"probe","version":"1.0.0","factorio_version":"2.0"}',
        ['control.lua'] = 'script.on_init(function() end)\n' })
    eq('lua-factorio', pd.name)
    eq('factorio-mod', pd.selected.shape)
    eq('info.json + control.lua', pd.selected.evidence, 'the markers the rule matched')
    eq(root, pd.selected.dir)
    eq(false, pd.selected.inherited)
    eq({ name = 'lua-factorio', lang = 'lua', lang_version = '5.2' },
        { name = pd.runtime.name, lang = pd.runtime.lang, lang_version = pd.runtime.lang_version })
    ok(type(pd.runtime.version) == 'string' and pd.runtime.version:match('^2%.'), 'the runtime version: ' .. tostring(pd.runtime.version))
    eq({ version = '5.2', source = 'profile:lua-factorio' }, pd.dialect)
    ok(note, 'graph_info carries a profile-selection note')
    for _, want in ipairs({ 'lua-factorio', '`factorio-mod`', 'info.json + control.lua', 'lua 5.2',
        'runtime ' .. pd.runtime.version, 'dialect 5.2 (from profile:lua-factorio)' }) do
        ok(note.why:find(want, 1, true), ('the why names %q: %s'):format(want, note.why))
    end
    eq(pd.runtime, note.evidence.runtime)
end)

test('a root no shape rule matches says so — no profile, no runtime (CART-2065)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local pd, note = info({ ['m.lua'] = 'return 1\n' })
    eq(vim.NIL, pd.name)
    eq(vim.NIL, pd.runtime)
    ok(note and note.why:find('NO environment profile', 1, true), note and note.why)
end)

test('a GIVEN profile says it was an override, and still names its runtime (CART-2065)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local pd, note = info({ ['m.lua'] = 'return 1\n' }, function (d) d.profile = 'lua-factorio-11' end)
    eq('override', pd.selected)
    eq('1.1.110', pd.runtime.version)
    eq('Lua 5.2', pd.runtime.lang_runtime, 'the interpreter the profile names (CART-1971\'s lua_runtime)')
    ok(note.why:find('on Lua 5.2', 1, true), note.why)
    ok(note.why:find('was GIVEN (an override)', 1, true), note.why)
    ok(note.why:find('runtime 1.1.110', 1, true), note.why)
end)

test('a URI root (an archive, a remote) still names its profile\'s runtime and dialect (CART-2065)', function ()
    local store = require 'cartograph.store'
    store.ingest({ root = 'zip:///mods/probe_1.0.0.zip', profile = 'lua-factorio', nodes = {}, edges = {}, calls = {},
        lua_dialect = { version = '5.2', source = 'profile:lua-factorio' } })
    local pd = agent.profile_doc(store)
    eq('5.2', pd.runtime.lang_version)
    eq({ version = '5.2', source = 'profile:lua-factorio' }, pd.dialect)
end)
