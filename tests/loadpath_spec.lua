-- CART-2344, the path part: `dofile(here .. '/bench.lua')` with `here` read off debug.getinfo names a file of the tree.
-- The load becomes a hedged import and the calls through its local reach the loaded file's functions.

local ts    = require 'cartograph.providers.treesitter'
local store = require 'cartograph.store'
local agent = require 'cartograph.agent'
local LP    = require 'cartograph.loadpath'

local function open(files, again)
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    for f, t in pairs(files) do
        vim.fn.mkdir(vim.fs.dirname(root .. '/' .. f), 'p')
        local fd = assert(io.open(root .. '/' .. f, 'w')); fd:write(table.concat(t, '\n') .. '\n'); fd:close()
    end
    local data = ts.extract(root); data.root = root
    LP.attach(data)
    if again then LP.attach(data) end
    vim.fn.delete(root, 'rf')
    return data
end
-- what the pass added: imports 'from>to=bind' and calls 'file:line call>callee' (1-based), sorted
local function got(data)
    local imports, calls = {}, {}
    for _, e in ipairs(data.edges) do
        if e.via == 'self-path' then
            eq({ 'import', true }, { e.kind, e.inferred })
            imports[#imports + 1] = ('%s>%s=%s'):format(e.from, e.to, e.bind or '-')
        end
    end
    for _, c in ipairs(data.calls) do
        if c.prov == 'self-path' then
            eq(true, c.inferred); calls[#calls + 1] = ('%s:%d %s>%s'):format(c.file, c.line + 1, c.callee, c.to)
        end
    end
    table.sort(imports); table.sort(calls); return imports, calls
end
local LIB = { 'local B = {}', 'function B.go(x) return x end', 'function B.two(x) return x end', 'return B' }
-- (a second definition of each name, so no call is linked by its name alone)
local NOISE = { 'local N = {}', 'function N.go(x) return x end', 'function N.two(x) return x end', 'return N' }

test('loadpath: every self-path idiom names the file, and the calls through its local reach that file (CART-2344)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    for _, here in ipairs({
        "debug.getinfo(1, 'S').source:sub(2):match('^(.*)/[^/]*$')",
        "(debug.getinfo(1, 'S').source:match('@(.*)/[^/]+$')) or '.'",
        "debug.getinfo(1, 'S').source:sub(2):match('^nothing$') or vim.fs.dirname(debug.getinfo(1, 'S').source:sub(2))",
        "vim.fn.fnamemodify(debug.getinfo(1, 'S').source:sub(2), ':p:h:h') .. '/tools'",
    }) do
        local data = open({ ['tools/lib.lua'] = LIB, ['noise.lua'] = NOISE, ['tools/use.lua'] = {
            'local here = ' .. here,
            "local lib = dofile(here .. '/lib.lua')",
            'lib.go(1)',
            'local function f(x) return lib.two(x) end',
            "local function g(x) local l = dofile(here .. '/../tools/lib.lua'); return l.go(x) end",
            "local function h(x) return dofile(here .. '/lib.lua').two(x) end",
            'return { f, g, h }',
        } }, true)
        local imports, calls = got(data)
        eq({ 'tools/use.lua>tools/lib.lua=lib' }, imports, here)
        eq({ 'tools/use.lua:3 go>tools/lib.lua::B.go@1', 'tools/use.lua:4 two>tools/lib.lua::B.two@2',
            'tools/use.lua:5 go>tools/lib.lua::B.go@1', 'tools/use.lua:6 two>tools/lib.lua::B.two@2' }, calls, here)
    end
end)

test('loadpath: edges_callers shows the caller through the load, hedged, with its provenance (CART-2344)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local data = open({ ['lib.lua'] = LIB, ['noise.lua'] = NOISE, ['use.lua'] = {
        "local here = debug.getinfo(1, 'S').source:sub(2):match('^(.*/)')",
        "local lib = dofile(here .. 'lib.lua')",
        'local function f(x) return lib.two(x) + lib.two(1) end',
        'return f',
    } })
    local n = 0
    for _, e in ipairs(data.edges) do if e.kind == 'ref' and e.to == 'lib.lua::B.two@2' then n = n + 1; eq(2, #e.at) end end
    eq(1, n, 'one edge for the pair, both sites on it')
    store.ingest(data)
    local a = agent.answer(store, 'edges_callers', { ref = { file = 'lib.lua', kind = 'function', name = 'B.two' } })
    eq({ 'f' }, vim.tbl_map(function (r) return r.name end, a.result))
    eq({ 'inferred', { 'self-path' } }, { a.result[1].tier, a.result[1].prov })
end)

test('loadpath: a path that is not this tree\'s, or not known, makes nothing and is counted by reason (CART-2344)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local data = open({ ['lib.lua'] = LIB, ['noise.lua'] = NOISE, ['use.lua'] = {
        "local here = debug.getinfo(1, 'S').source:sub(2):match('^(.*/)')",
        "local a = dofile('lib.lua')",                                             -- relative to the cwd
        "local b = dofile(vim.fn.getcwd() .. '/lib.lua')",                         -- the cwd
        "local c = dofile(here .. 'gone.lua')",                                    -- no such file
        "local d = dofile(here .. '../lib.lua')",                                  -- leaves the tree
        "local e = dofile(arg[1] .. '/lib.lua')",
        "local moved = arg[2]; moved = here",
        "local f = dofile(moved .. 'lib.lua')",                                    -- two values
        "local function g(here) return dofile(here .. 'lib.lua').go(1) end",       -- the parameter, not the chunk's
        "local function up() return dofile(debug.getinfo(2, 'S').source:sub(2)) end", -- the caller's file
        'a.go(1); b.go(1); c.go(1); d.go(1); e.go(1); f.go(1)',
        'return { g, up }',
    } })
    eq({ {}, {} }, { got(data) })
    eq({ 8, 0, { cwd = 2, outside = 2, unknown = 4 } }, { data.loadpath.loads, data.loadpath.folded, data.loadpath.why })
end)

test('loadpath: the call through a load is linked only to a function the file returns, through a local with one value (CART-2344)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local data = open({ ['lib.lua'] = { 'local B, P = {}, {}', 'function B.go(x) return x end', 'function P.two(x) return x end',
        'function B.dup(x) return x end', 'function B.dup(x) return x + 1 end', 'return B' },
        ['noise.lua'] = NOISE, ['noise2.lua'] = { 'local N = {}', 'function N.dup(x) return x end', 'return N' }, ['use.lua'] = {
        "local here = debug.getinfo(1, 'S').source:sub(2):match('^(.*/)')",
        "local lib = dofile(here .. 'lib.lua')",
        'lib.two(1)',                                     -- P's, which the file does not return
        'lib.dup(1)',                                     -- two definitions
        "local l2 = arg[1]; if not l2 then l2 = dofile(here .. 'lib.lua') end",
        'l2.go(1)',                                       -- two values
        'local function f(lib) return lib.go(1) end',     -- the parameter
        'return f',
    } })
    local imports, calls = got(data)
    eq({ { 'use.lua>lib.lua=lib' }, {} }, { imports, calls })
    eq(2, data.loadpath.unfit)
end)
