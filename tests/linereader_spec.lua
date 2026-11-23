-- CART-2277: the passes that read a call's own source text — xlang's find_handler (call_text), greenspun's deep
-- tier, django's route names, symfony's routes and templates — opened `root .. '/' .. file` from disk. An overlay
-- world, an archive or a multi-root (`self://loaded`) graph then read the disk's text or none (CART-1160, CART-2271).
-- They read through source.line_reader(data) now: the graph's transport, at the path store.abs_in names. Each test
-- below extracts from disk, then REWRITES the disk file and gives the graph an overlay holding the original: only a
-- reader that goes through the transport still sees the original text.

local ts = require 'cartograph.providers.treesitter'
local source = require 'cartograph.source'

local function project(files)
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    for rel, text in pairs(files) do
        vim.fn.mkdir(vim.fs.dirname(root .. '/' .. rel), 'p')
        local fd = assert(io.open(root .. '/' .. rel, 'w')); fd:write(text); fd:close()
    end
    return root
end
-- the disk now says `disk`; the graph's world (an overlay) still says what was extracted
local function diverge(data, rel, disk)
    local path = data.root .. '/' .. rel
    local fd = assert(io.open(path, 'r')); local orig = fd:read('a'); fd:close()
    fd = assert(io.open(path, 'w')); fd:write(disk); fd:close()
    data.transport = { { kind = 'overlay', files = { [path] = orig } }, { kind = 'disk' } }
end
local function copy_fixture(name)
    local root = vim.fn.tempname()
    vim.fn.mkdir(root, 'p')
    vim.fn.system({ 'cp', '-r', vim.fn.getcwd() .. '/tests/fixtures/' .. name .. '/.', root })
    return root
end

test('line_reader: the transport\'s text, at a multi-root graph\'s label; memoized, a miss is false and stays false (CART-2277)', function ()
    local dir = vim.fn.tempname(); vim.fn.mkdir(dir, 'p')
    local fd = assert(io.open(dir .. '/f.txt', 'w')); fd:write('disk\n'); fd:close()
    local read = source.line_reader({ root = 'self://loaded', roots = { plugA = dir },
        transport = { { kind = 'overlay', files = { [dir .. '/f.txt'] = 'one\r\ntwo\nthree' } }, { kind = 'disk' } } })
    local lines = read('plugA/f.txt')
    eq({ 'one', 'two', 'three' }, lines, 'the overlay\'s text, as source text (CRLF normalized), split into lines')
    ok(read('plugA/f.txt') == lines, 'a second read returns the SAME cached table')
    eq(false, read('plugA/nope.txt'), 'unreadable -> false')
    eq(false, read('plugA/nope.txt'), 'still false (cached, not retried as nil)')
    vim.fn.delete(dir, 'rf')
end)

test('call_text / find_handler: the handler named in the call\'s text is the graph\'s, not the disk\'s (CART-2277)', function ()
    if not parser_available('c') then skip 'no c parser' end
    local root = project { ['a.c'] = table.concat({
        'void on_a(void) {}', 'void on_b(void) {}',
        'void setup(void) {', '  reg("k", &on_a);', '}', 'void use(void) { send("k"); }', '' }, '\n') }
    local data = ts.extract(root)
    diverge(data, 'a.c', table.concat({
        'void on_a(void) {}', 'void on_b(void) {}',
        'void setup(void) {', '  reg("k", &on_b);', '}', 'void use(void) { send("k"); }', '' }, '\n'))
    local call
    for _, c in ipairs(data.calls) do if c.callee == 'reg' then call = c end end
    ok(require('cartograph.xlang').call_text(data, call):find('&on_a', 1, true), 'call_text reads the overlay')
    local st = require('cartograph.xlang').link(data, { { export = { verb = 'reg', name = 1, fn = 2 },
        import = { verb = 'send', name = 1 } } })
    vim.fn.delete(root, 'rf')
    local h = st.keys and st.keys.k
    eq(1, h and #h or 0, 'the key has one handler: ' .. vim.inspect(st.keys))
    ok(h[1]:match('on_a'), 'and it is the handler the graph\'s text names: ' .. tostring(h[1]))
end)

test('greenspun deep tier: the call\'s source shape is read from the graph, not the disk (CART-2277)', function ()
    if not parser_available('ruby') then skip 'no ruby parser' end
    local g = require 'cartograph.greenspun'
    local root = project { ['m.rb'] = table.concat({
        "reg('alpha', &on_alpha)", "reg('beta', &on_beta)", "reg('gamma', &on_gamma)",
        "get('alpha')", "get('beta')", '' }, '\n') }
    local data = ts.extract(root)
    data.root = root
    -- the disk lost the block-pass `&`: only the graph's text still shows a callable
    diverge(data, 'm.rb', table.concat({
        "reg('alpha', on_alpha)", "reg('beta', on_beta)", "reg('gamma', on_gamma)",
        "get('alpha')", "get('beta')", '' }, '\n'))
    local rows = g.match_pattern(g.PATTERNS.registry, data, { deep = true })
    vim.fn.delete(root, 'rf')
    local reg
    for _, b in ipairs(rows or {}) do if b.export and b.export.verb == 'reg' then reg = b end end
    ok(reg and reg.deep == 3, 'the three block-pass callables, seen in the graph\'s text: ' .. vim.inspect(reg))
end)

test('django: route names are read from the graph\'s text, not the disk (CART-2277)', function ()
    if not parser_available('python') then skip 'no python parser' end
    local root = copy_fixture('djproj')
    local data = ts.extract(root)
    local fd = assert(io.open(root .. '/apps.py')); local text = fd:read('a'); fd:close()
    diverge(data, 'apps.py', (text:gsub('name="index"', 'name="elsewhere"')))
    local dj = require('cartograph.django').attach(data)
    vim.fn.delete(root, 'rf')
    eq(3, dj.routes)
    local names = {}
    for _, n in ipairs(data.nodes) do if n.id:match('^route::') then names[#names + 1] = n.id end end
    table.sort(names)
    ok(vim.tbl_contains(names, 'route::shop:index') and not vim.tbl_contains(names, 'route::shop:elsewhere'),
        'the overlay\'s `name="index"`: ' .. table.concat(names, ', '))
end)

test('symfony: routes are read from the graph\'s text, not the disk (CART-2277)', function ()
    if not parser_available('php') then skip 'no php parser' end
    local root = copy_fixture('sfproj')
    local data = ts.extract(root)
    local fd = assert(io.open(root .. '/config/routes.yaml')); local text = fd:read('a'); fd:close()
    diverge(data, 'config/routes.yaml', (text:gsub('blog_index:', 'renamed_index:')))
    require('cartograph.symfony').attach(data)
    vim.fn.delete(root, 'rf')
    local have = {}
    for _, n in ipairs(data.nodes) do have[n.id] = true end
    ok(have['sfroute::blog_index'] and not have['sfroute::renamed_index'], 'the overlay\'s route name')
end)
