-- CART-2345, the loader notes: a load whose path does not fold names the functions its written end points at
-- (`loader-unfolded`), and a loader that also reads a directory outside the tree says so on every arm
-- (`loader-layer-outside`). Notes of edges_callers, premise dispatch-gap: never a row.

local ts    = require 'cartograph.providers.treesitter'
local store = require 'cartograph.store'
local agent = require 'cartograph.agent'

local function open(files)
    local root = vim.fn.tempname()
    for f, t in pairs(files) do
        vim.fn.mkdir(vim.fs.dirname(root .. '/' .. f), 'p')
        local fd = assert(io.open(root .. '/' .. f, 'w')); fd:write(table.concat(t, '\n') .. '\n'); fd:close()
    end
    local data = ts.extract(root); data.root = root
    require('cartograph.postpass').run(data, { skip = { dblink = true } })
    vim.fn.delete(root, 'rf')
    store.ingest(data)
    return data
end
-- edges_callers of `name` in `file` -> answer, its dispatch-gap notes by kind
local function ask(file, name)
    local a = agent.answer(store, 'edges_callers', { ref = { file = file, kind = 'function', name = name } })
    local by = {}
    for _, x in ipairs(a.notes or {}) do if x.premise == 'dispatch-gap' then by[x.kind] = x end end
    return a, by
end
local LIB = { 'local B = {}', 'function B.go(x) return x end', 'function B.two(x) return x end', 'return B' }

test('edges_callers: a call through a load that does not fold is a loader-unfolded note where the written end is the file (CART-2345)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    open({ ['tools/lib.lua'] = LIB, ['xtools/lib.lua'] = LIB, ['lib.lua'] = LIB, ['use.lua'] = {
        "local cwd = vim.fn.getcwd()",
        "local lib = dofile(cwd .. '/tools/lib.lua')",
        'local function f(x) return lib.go(x) end',
        "local any = dofile(arg[1])",                              -- no written end
        'any.two(1)',
        'return f',
    } })
    local a, notes = ask('tools/lib.lua', 'B.go')
    eq({}, a.result); eq(true, a.absence ~= 'absent', 'never a clean absence')
    local note = assert(notes['loader-unfolded'], 'the note is there')
    eq(1, note.evidence.n)
    local s = note.evidence.sites[1]
    eq({ 'use.lua', 3, 'lib.go', 'go', "cwd .. '/tools/lib.lua'", 'cwd', { file = 'use.lua', line = 2 } },
        { s.file, s.line, s.call, s.member, s.path, s.reason, s.load_at })
    eq(true, s.step ~= nil)
    for _, f in ipairs({ 'xtools/lib.lua', 'lib.lua' }) do
        local _, n = ask(f, 'B.go'); eq({}, n, f .. ' does not lie at tools/lib.lua')
    end
    local _, n2 = ask('tools/lib.lua', 'B.two'); eq({}, n2, 'a path with no written end points at nothing')
end)

test('edges_callers: a loader\'s arm names the directories outside the tree it also reads, and a file at an unfolded one\'s end its call (CART-2345)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    open({ ['m.lua'] = {
        'local M = {}',
        "local here = debug.getinfo(1, 'S').source:sub(2):match('^(.*/)')",
        'function M.all(root, x)',
        "    for _, d in ipairs({ { dir = here .. 'plug' }, { dir = root .. '/own/plug' } }) do",
        "        for _, p in ipairs(vim.fn.globpath(d.dir, '*.lua', false, true)) do dofile(p).run(x) end",
        '    end',
        'end',
        'function M.closed(x)',
        "    for _, p in ipairs(vim.fn.globpath(here .. 'kept', '*.lua', false, true)) do dofile(p).stop(x) end",
        'end',
        'return M',
    }, ['plug/a.lua'] = { 'return { run = function (x) return x end }' }, ['sub/own/plug/b.lua'] = { 'return { run = function (x) return x end }' },
        ['sub/xown/plug/c.lua'] = { 'return { run = function (x) return x end }' }, ['kept/k.lua'] = { 'return { stop = function (x) return x end }' },
        ['noise.lua'] = { 'local N = {}', 'function N.stop(x) return x end', 'return N' } })           -- (so `stop` is not linked by its name)
    local a, notes = ask('plug/a.lua', 'run')
    eq({ 1, { 'population:loader:open' } }, { #a.result, a.result[1].prov })
    local s = assert(notes['loader-layer-outside'], 'the arm says what else is read').evidence.sites[1]
    eq({ 'm.lua', 5, 'plug/*.lua', { { path = "root .. '/own/plug'", line = 4 } } }, { s.file, s.line, s.table, s.directories })
    eq(nil, notes['loader-unfolded'])
    local ka, k = ask('kept/k.lua', 'stop')
    eq({ 'population:loader:open' }, ka.result[1].prov)
    eq({}, k, 'a loader with no directory outside the tree has nothing to say')
    local _, c = ask('sub/xown/plug/c.lua', 'run'); eq({}, c, 'not at the written end')
    local _, b = ask('sub/own/plug/b.lua', 'run')
    eq({ 'm.lua', 5 }, { b['loader-unfolded'].evidence.sites[1].file, b['loader-unfolded'].evidence.sites[1].line })
end)

test('edges_callers: a function in a directory whose first part is not known is a loader-unfolded note at the call (CART-2345)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    open({ ['m.lua'] = {
        'local function all(root, x)',
        "    for _, p in ipairs(vim.fn.globpath(root .. '/plug', '*.lua', false, true)) do dofile(p).run(x) end",
        'end',
        'return all',
    }, ['plug/a.lua'] = { 'return { run = function (x) return x end }' }, ['other/a.lua'] = { 'return { run = function (x) return x end }' } })
    local a, notes = ask('plug/a.lua', 'run')
    eq({}, a.result)
    local s = assert(notes['loader-unfolded']).evidence.sites[1]
    eq({ 'm.lua', 2, 'run', { file = 'm.lua', line = 2 } }, { s.file, s.line, s.member, s.load_at })
    local _, o = ask('other/a.lua', 'run'); eq({}, o)
end)
