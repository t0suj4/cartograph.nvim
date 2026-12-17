-- CART-2344, the loader part: a directory of modules globbed and dofile'd is a dispatch table. A call on a loaded record
-- (`d.derive(…)`) reaches the function every listed file returns under that name: hedged, open, rule `loader`.

local ts    = require 'cartograph.providers.treesitter'
local store = require 'cartograph.store'
local agent = require 'cartograph.agent'
local DL    = require 'cartograph.dispatchload'

local function write(root, files)
    for f, t in pairs(files) do
        vim.fn.mkdir(vim.fs.dirname(root .. '/' .. f), 'p')
        local fd = assert(io.open(root .. '/' .. f, 'w')); fd:write(table.concat(t, '\n') .. '\n'); fd:close()
    end
end
local function open(files, again)
    local root = vim.fn.tempname(); write(root, files)
    local data = ts.extract(root); data.root = root
    require('cartograph.loadpath').attach(data)
    DL.attach(data)
    if again then DL.attach(data) end
    return data, root
end
-- the loader edges: 'caller>file:line' (1-based), sorted
local function pops(data)
    local by, out = {}, {}
    for _, n in ipairs(data.nodes) do by[n.id] = n end
    for _, e in ipairs(data.edges) do
        if e.pop and e.pop.rule == 'loader' then
            eq({ true, true, false }, { e.inferred, e.dyn, e.pop.closed }, 'hedged and open')
            out[#out + 1] = ('%s>%s:%d'):format(by[e.from].name, by[e.to].file, require('cartograph.at').sl(by[e.to].range) + 1)
        end
    end
    table.sort(out); return out
end
-- the shapes a listed file returns its functions in; `doc` is data, `help` a function nobody calls on a record
local PLUGS = {
    ['plug/a.lua'] = { "return { name = 'a', run = function (x) return x end, help = function () end }" },
    ['plug/b.lua'] = { 'local function go(x) return x end', "return { name = 'b', run = go }" },
    ['plug/c.lua'] = { "local E = { name = 'c' }", 'function E.run(x) return x end', 'return E' },
    ['plug/d.lua'] = { "local E = { name = 'd' }", 'E.run = function (x) return x end', 'return E' },
    ['plug/x.lua'] = { "return setmetatable({ run = function (x) return x end }, {})" },      -- a return this pass does not read
    ['plug/deep/z.lua'] = { 'return { run = function (x) return x end }' },                   -- not `*.lua` of plug/
    ['other.lua'] = { 'return { run = function (x) return x end }' },
}
local ALL = { 'plug/a.lua:1', 'plug/b.lua:1', 'plug/c.lua:2', 'plug/d.lua:2' }
local function from(fn) return vim.tbl_map(function (x) return fn .. '>' .. x end, ALL) end

test('dispatchload: a record reaches its call through lists, maps, returns and loops, and only the listed files are arms (CART-2344)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local data = open(vim.tbl_extend('force', { ['facts.lua'] = {
        'local M = {}',
        'local function where()',
        "    local here = debug.getinfo(1, 'S').source:sub(2)",
        "    return vim.fn.fnamemodify(here, ':p:h') .. '/plug'",
        'end',
        'function M.list(dir)',
        '    local out, broken = {}, {}',
        "    for _, path in ipairs(vim.fn.globpath(dir or where(), '*.lua', false, true)) do",
        '        local okl, d = pcall(dofile, path)',
        "        if not okl then broken[#broken + 1] = tostring(d) else out[#out + 1] = d end",
        '    end',
        '    return out, broken',
        'end',
        'function M.broken() local _, broken = M.list(); for _, b in ipairs(broken) do b.run() end end', -- no record
        'function M.derive(tree)',
        '    local ds = M.list()',
        '    local byfact, fresh = {}, {}',
        '    for _, d in ipairs(ds) do byfact[d.name] = byfact[d.name] or {}; table.insert(byfact[d.name], d) end',
        '    for _, l in pairs(byfact) do for _, d in ipairs(l) do fresh[#fresh + 1] = d end end',
        '    for _, d in ipairs(fresh) do pcall(d.run, tree) end',
        'end',
        'return M',
    } }, PLUGS), true)
    eq(from('M.derive'), pops(data), 'the first result carries records, the second does not; a second attach adds nothing')
    local g = data.dispatchload.globs[1]
    eq({ { 'plug' }, '*.lua', 5, 1 }, { g.dirs, g.pat, #g.files, g.unread }, 'x.lua is listed and counted unread')
    eq({ { text = 'dir', line = 7 } }, g.outside, 'the directory the caller may pass is named')
    store.ingest(data)
    local a = agent.answer(store, 'edges_callers', { ref = { file = 'plug/b.lua', kind = 'function', name = 'go' } })
    eq({ 'M.derive', { 'population:loader:open' } }, { a.result[1].name, a.result[1].prov })
end)

test('dispatchload: a record crosses files by return and by argument; layers named by a field keep the built-in directory (CART-2344)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local data = open(vim.tbl_extend('force', { ['belt.lua'] = {
        'local M = {}',
        "local function dir() local here = debug.getinfo(1, 'S').source:gsub('^@', ''); return (here:gsub('belt%.lua$', 'plug')) end",
        "function M.user_dir() return vim.fn.stdpath('config') .. '/plug' end",
        'function M.layers() return { { target = { dir = dir() } }, { target = { dir = M.user_dir() } } } end',
        'function M.files()',
        '    local out = {}',
        '    for _, layer in ipairs(M.layers()) do',
        "        for _, path in ipairs(vim.fn.globpath(layer.target.dir, '*.lua', false, true)) do out[path:match('%w+')] = path end",
        '    end',
        '    return out',
        'end',
        'function M.load(name)',
        '    local path = M.files()[name]',
        '    local ok, e = pcall(dofile, path)',
        "    if not ok then return nil, 'raised' end",
        '    return e',
        'end',
        'return M',
    }, ['use.lua'] = {
        "local B = require 'belt'",
        "local R = require 'runner'",
        'local function first(n) local e, why = B.load(n); return e.run(1), why.run end',
        'local function second(n) return R.go(B.load(n)) end',
        'return { first, second }',
    }, ['runner.lua'] = { 'local R = {}', 'function R.go(e, x) return e.run(x) end', 'return R' } }, PLUGS))
    local want = vim.list_extend(from('R.go'), from('first'))
    eq(want, pops(data))
    local o = data.dispatchload.globs[1].outside
    eq({ "vim.fn.stdpath('config') .. '/plug'" }, vim.tbl_map(function (x) return x.text end, o), 'the user layer is outside the tree')
end)

test('dispatchload: a value that is no record, or a path this pass cannot place, reaches nothing (CART-2344)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local data = open(vim.tbl_extend('force', { ['m.lua'] = {
        "local here = debug.getinfo(1, 'S').source:sub(2):match('^(.*/)')",
        'local function paths(e) e.run(1) end',
        "for _, p in ipairs(vim.fn.globpath(here .. 'plug', '*.lua', false, true)) do",
        '    local d = dofile(p)',
        '    p.run(1)',                                             -- the path
        '    d.name.run(1)',                                        -- a field of the record
        '    d.nothing(1)',                                         -- a name no file defines
        '    paths(p)',
        '    local ctx = { entry = d }; ctx.run(1)',                -- a table that HOLDS it under a name
        'end',
        'local function unknown(dir) for _, p in ipairs(vim.fn.globpath(dir, "*.lua", false, true)) do dofile(p).run(1) end end',
        "local function listing(dir) for _, p in ipairs(vim.fn.glob(here .. 'plug/*.txt', false, true)) do dofile(p).run(1) end end",
        'return { unknown, listing }',
    } }, PLUGS))
    eq({}, pops(data))
    eq(3, #data.dispatchload.globs)
end)

-- A loader asked for ONE entry. `v` replaces parts of it: each variant breaks one of the things that must be seen.
local function by_name(v)
    v = v or {}
    return open(vim.tbl_extend('force', { ['belt.lua'] = {
        'local M = {}',
        "local here = debug.getinfo(1, 'S').source:sub(2)",
        "local dir = vim.fn.fnamemodify(here, ':p:h') .. '/plug'",
        'function M.files()',
        '    local out, owner = {}, {}',
        "    for _, path in ipairs(vim.fn.globpath(dir, '*.lua', false, true)) do",
        v.key or "        local name = vim.fn.fnamemodify(path, ':t:r')",
        v.write or '        if not out[name] then out[name], owner[name] = path, 1 end',
        '    end',
        v.after or '',
        '    return out, owner',
        'end',
        v.head or 'function M.load(name, opts)',
        v.files or '    local files = M.files()',
        v.path or '    local path = files[name]',
        '    if not path then return nil end',
        '    local okl, e = pcall(dofile, path)',
        v.keep or '',
        '    return e',
        'end',
        v.more or '',
        'return M' }, ['use.lua'] = {
        "local tb = require('belt')",
        'local function user(q)',
        v.use or "    local e = assert(tb.load('b'))",
        '    return e.run(1)',
        'end',
        'return user' } }, PLUGS))
end
test('dispatchload: a loader asked for one entry by name reaches that entry alone (CART-2410)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local B, all = { 'user>plug/b.lua:1' }, from('user')
    eq(B, pops(by_name()), 'the file named b')
    eq({}, pops(by_name { use = "    local e = tb.load('zz')" }), 'no file of that name')
    eq(B, pops(by_name { use = "    local n = 'b'\n    local e = tb.load(n)" }), 'a local holding the name')
    eq(B, pops(by_name { key = '', write = "        out[vim.fn.fnamemodify(path, ':t:r')] = path" }), 'the base name written in the index')
    eq(B, pops(by_name { use = "    local e = dofile(tb.files().b) or tb.load('b')" }), 'a path stays in its file')
    eq({ 'user>plug/a.lua:1', 'user>plug/b.lua:1' }, pops(by_name { use = "    local e = q and tb.load('a') or tb.load('b')" }), 'two names')
    eq(B, pops(by_name { head = 'function M:load(name, opts)', files = '    local files = self and M.files()\n    files = M.files()',
        use = "    local e = tb:load('b')" }), 'a method: the receiver is no argument')
    eq(B, pops(by_name { head = 'function M.load(self, name)', use = "    local e = tb:load('b')" }), 'called with a colon, declared with a dot')
    -- (every entry, as before: what was not seen is not assumed)
    local every = {
        ['a computed name'] = { use = '    local e = tb.load(q)' },
        ['the name is another argument'] = { use = "    local e = tb.load(q, 'b')" },
        ['one call by name, one by a computed name'] = { use = "    local e = q and tb.load('b') or tb.load(q)" },
        ['another key: the path itself'] = { key = '        local name = path' },
        ['another part of the path'] = { key = "        local name = vim.fn.fnamemodify(path, ':h:t')" },
        ['the base name of another value'] = { key = "        local name = vim.fn.fnamemodify(dir, ':t:r')" },
        ['the key changed before the write'] = { write = '        name = name:lower(); out[name] = path' },
        ['a second write under another key'] = { after = "    for _, p in pairs(out) do out['last'] = p end" },
        ['that write through a second name of the map'] = { after = "    local o = out; for _, p in pairs(out) do o['last'] = p end" },
        ['the parameter changed before the lookup'] = { path = "    name = name or 'a'; local path = files[name]" },
        ['a local of the parameter\'s name'] = { path = "    local name = opts or 'a'; local path = files[name]" },
        ['looked up by another name'] = { path = '    local path = files[opts.name]' },
        ['an element of the map, whichever'] = { path = '    local path; for _, p in pairs(files) do path = p end' },
        ['a record kept between calls'] = { keep = '    M.last = M.last or e; e = M.last' },
        ['a record of an earlier call, handed on'] = { head = 'function M.load(name, prev)',
            keep = "    if prev then return prev end\n    if opts then return M.load('b', e) end", use = "    local e = tb.load('b')" },
    }
    for what, v in pairs(every) do eq(all, pops(by_name(v)), what) end
end)

test('refresh: a file added to a globbed directory joins the population, one removed leaves it (CART-2344)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local data, root = open(vim.tbl_extend('force', { ['m.lua'] = {
        "local here = debug.getinfo(1, 'S').source:sub(2):match('^(.*/)')",
        'local function all(x)',
        "    for _, p in ipairs(vim.fn.globpath(here .. 'plug', '*.lua', false, true)) do dofile(p).run(x) end",
        'end',
        'return all',
    } }, PLUGS))
    eq(from('all'), pops(data))
    store.ingest(data)
    local RF = require 'cartograph.refresh'
    write(root, { ['plug/e.lua'] = { '', 'return { run = function (x) return x end }' } })
    assert(RF.files({ 'plug/e.lua' }))
    eq(vim.list_extend(from('all'), { 'all>plug/e.lua:2' }), pops(store.data))
    -- (b.lua keeps its function and stops returning it)
    write(root, { ['plug/b.lua'] = { 'local function go(x) return x end', "return { name = 'b', go(1) }" } })
    assert(RF.files({ 'plug/b.lua' }))
    eq({ 'all>plug/a.lua:1', 'all>plug/c.lua:2', 'all>plug/d.lua:2', 'all>plug/e.lua:2' }, pops(store.data))
    write(root, PLUGS)
    assert(RF.files({ 'plug/b.lua' }))
    os.remove(root .. '/plug/e.lua')
    assert(RF.files({ 'plug/e.lua' }))
    eq(from('all'), pops(store.data))
    local n = data.dispatchload
    write(root, { ['other.lua'] = { 'return { run = function (x) return x + 1 end }' } })
    assert(RF.files({ 'other.lua' }))
    eq(true, n == store.data.dispatchload, 'a save elsewhere does not re-run the pass')
    vim.fn.delete(root, 'rf')
end)
