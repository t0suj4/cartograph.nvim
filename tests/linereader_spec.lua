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

-- ── part 2: a shape is read from the ARGUMENT's own bytes (argv.text), not the call's line ──────────────────────────
-- call_text took the call's whole line and the lines below it, so every call on a line shared one text: a NEIGHBOUR's
-- argument read as this call's handler, callable or key prefix, and the call's own callee (`User::checkPermission(`)
-- matched the handler shapes.

test('find_handler: a handler shape in a NEIGHBOURING call on the line is not this call\'s handler (CART-2277)', function ()
    if not parser_available('c') then skip 'no c parser' end
    local root = project { ['a.c'] = table.concat({
        'void on_a(void) {}', 'void on_b(void) {}', 'int get(void) { return 0; }',
        'void setup(void) { reg("k", get()); use(&on_b); reg("j", &on_a); reg("m", get(), &on_b); }',
        'void x(void) { send("k"); send("j"); send("m"); }', '' }, '\n') }
    local data = ts.extract(root)
    local st = require('cartograph.xlang').link(data, { { export = { verb = 'reg', name = 1, fn = 2 },
        import = { verb = 'send', name = 1 } } })
    vim.fn.delete(root, 'rf')
    eq(nil, st.keys.k, '`get()` names no handler; use(&on_b) beside it is another call\'s argument: ' .. vim.inspect(st.keys))
    ok(st.keys.j and st.keys.j[1]:match('on_a'), 'and `&on_a` in its own argument still is: ' .. vim.inspect(st.keys))
    eq(nil, st.keys.m, 'the binding names argument 2: a shape in argument 3 is not the handler')
end)

test('greenspun deep tier: a NEIGHBOUR\'s callable on the line does not make this call\'s argument one (CART-2277)', function ()
    if not parser_available('ruby') then skip 'no ruby parser' end
    local g = require 'cartograph.greenspun'
    local root = project { ['m.rb'] = table.concat({
        "reg('alpha', x); go(&on_alpha)", "reg('beta', y); go(&on_beta)", "reg('gamma', z); go(&on_gamma)",
        "get('alpha')", "get('beta')", '' }, '\n') }
    local data = ts.extract(root)
    data.root = root
    local rows = g.match_pattern(g.PATTERNS.registry, data, { deep = true })
    vim.fn.delete(root, 'rf')
    for _, b in ipairs(rows or {}) do
        ok(b.export.verb ~= 'reg', 'reg\'s arguments are plain names; the block-passes are go()\'s: ' .. vim.inspect(b))
    end
end)

test('greenspun deep audit: a NEIGHBOUR\'s concatenation is not this dispatch\'s key prefix (CART-2277)', function ()
    if not parser_available('php') then skip 'no php parser' end
    local g = require 'cartograph.greenspun'
    local root = project { ['r.php'] = table.concat({
        '<?php',
        "register_thing('alpha', array('Worker', 'work'));",
        "register_thing('beta', array('Worker', 'work'));",
        "register_thing('save_post', array('Worker', 'work'));",
        "register_thing('save_page', array('Worker', 'work'));",
        "register_thing('zeta', array('Worker', 'work'));",
        "fire_thing('alpha');",
        "fire_thing('beta');",
        "fire_thing($k); other('save_' . $x);",     -- fire_thing's key is a name; the prefix is other()'s
        'class Worker { function work() {} }', '' }, '\n') }
    local data = ts.extract(root)
    data.root = root
    local b
    for _, x in ipairs(g.registries(data)) do if x.export.verb == 'register_thing' then b = x end end
    ok(b, 'the registry is found')
    local blob = ''
    for _, f in ipairs(g.audit(data, { b }, { deep = true })) do blob = blob .. f.message .. '\n' end
    vim.fn.delete(root, 'rf')
    ok(not blob:find('prefix famil', 1, true), 'no prefix family from the neighbour: ' .. blob)
end)

test('django: only the `name=` keyword names a route — not `app_name=`, not a neighbour\'s (CART-2277)', function ()
    if not parser_available('python') then skip 'no python parser' end
    local root = project { ['apps.py'] = table.concat({
        'namespace = "shop"', '', '',
        'def urls():',
        '    return [',
        '        path("", index_view, app_name="ghost"),',
        '        path("b/", basket_view), dict(name="neighbour"),',
        '        path("c/", c_view, name="real"),',
        '        path("d/", d_view, name="has space"),',  -- not a URL name
        '    ]', '' }, '\n') }
    local data = ts.extract(root)
    local dj = require('cartograph.django').attach(data)
    vim.fn.delete(root, 'rf')
    local names = {}
    for _, n in ipairs(data.nodes) do if n.id:match('^route::') then names[#names + 1] = n.id end end
    table.sort(names)
    eq({ 'route::shop:real' }, names)
    eq(1, dj.routes)
end)

test('greenspun deep tier: a callable SHAPE is the whole argument — closures and arrows are, a `=>` inside one is not (CART-2277)', function ()
    local g = require 'cartograph.greenspun'
    local function deep_verbs(files)
        local root = project(files)
        local data = ts.extract(root)
        data.root = root
        local v = {}
        for _, b in ipairs(g.match_pattern(g.PATTERNS.registry, data, { deep = true }) or {}) do v[b.export.verb] = b end
        vim.fn.delete(root, 'rf')
        return v
    end
    if parser_available('javascript') then
        local v = deep_verbs { ['m.js'] = table.concat({
            "on('alpha', (e) => e);", "on('beta', function (e) { return e; });", "on('gamma', async e => e);",
            "emit('alpha');", "emit('beta');", '' }, '\n') }
        ok(v.on and v.on.deep, 'js closures as whole arguments are callables: ' .. vim.inspect(v.on))
    end
    if parser_available('lua') then
        local v = deep_verbs { ['m.lua'] = table.concat({
            "hook('alpha', { callback = function () end })", "hook('beta', { callback = function () end })",
            "hook('gamma', { callback = function () end })", "fire('alpha')", "fire('beta')", '' }, '\n') }
        ok(v.hook and v.hook.deep, 'a table carrying a closure (the options-table idiom) is a callable argument: ' .. vim.inspect(v.hook))
    end
    if parser_available('php') then
        local v = deep_verbs { ['r.php'] = table.concat({
            '<?php',
            "page('alpha', wrap(['user' => $u]));",
            "page('beta', wrap(['user' => $v]));",
            "page('gamma', wrap(['user' => $w]));",
            "page('delta', fn ($x) => $x);",
            "show('alpha');", "show('beta');", '' }, '\n') }
        eq(nil, v.page, 'a `=>` inside an argument (an array literal\'s key) is no arrow function: one closure in four sites is not a registry')
    end
end)
