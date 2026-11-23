-- CART-2273 (after CART-2271): a site anchored at its key — a string-key dispatch link, a SQL table use — sits where
-- the key IS: inside the argument it came from (argv.range: the extractor records each key-capable argument's own
-- range), at the literal a local carried to the call, else at the call's callee token. It had been a text search over
-- the call line and the four lines below it: a substring landed on an unrelated token (mantis: the table `bug`
-- anchored on `bug_delete(` four lines down), a key spelled in the callee matched the callee, and a key that is not its
-- spelling (erlang's ?NS_CAPTCHA, whose value a vocabulary supplies) matched nothing at all.

local ts = require 'cartograph.providers.treesitter'
local xlang = require 'cartograph.xlang'
local sql = require 'cartograph.sql'
local argv = require 'cartograph.argv'

local function project(files)
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    for rel, text in pairs(files) do
        local fd = assert(io.open(root .. '/' .. rel, 'w')); fd:write(text); fd:close()
    end
    return root
end
local function at(line, char, len)
    return { start = { line = line, char = char }, ['end'] = { line = line, char = char + len } }
end
local function table_sites(data, name)
    local id = 'sql::table:' .. name
    local node, sites = nil, {}
    for _, n in ipairs(data.nodes) do if n.id == id then node = n end end
    for _, e in ipairs(data.edges) do
        if e.to == id then for _, a in ipairs(e.at) do sites[#sites + 1] = a end end
    end
    return node, sites
end

test('key sites: a SQL table anchors inside the literal it was read from, not at the callee that spells it (CART-2273)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = project { ['a.lua'] = table.concat({
        'local M = {}',
        'function M.load(db)',
        '  return items_query("SELECT a FROM items")',     -- 2: the callee spells the table first
        'end',
        'function M.save(db)',
        '  return db.exec(',                               -- 5
        '    1,', '    2,', '    3,', '    4,', '    5,',  -- 6..10
        '    "UPDATE items SET a = 1")',                   -- 11: six lines below its call
        'end',
        'return M',
    }, '\n') .. '\n' }
    local data = ts.extract(root)
    eq(1, sql.attach(data).tables)
    local node, sites = table_sites(data, 'items')
    vim.fn.delete(root, 'rf')
    table.sort(sites, function (x, y) return x.start.line < y.start.line end)
    eq(at(2, 36, 5), node.range, 'the table node: in the literal, not `items_query`')
    eq({ at(2, 36, 5), at(11, 12, 5) }, sites, 'each use: in its own literal, however far below the call')
end)

test('key sites: a SQL string a local carries to the call anchors at the literal\'s definition, never a later token (CART-2273)', function ()
    if not parser_available('php') then skip 'no php parser' end
    local root = project { ['a.php'] = table.concat({
        '<?php',
        'function bug_delete_all( $p ) {',
        "    $t_query = 'SELECT id FROM bug WHERE project_id=' . db_param();",   -- 2
        '    $t_result = db_query( $t_query, array( $p ) );',                    -- 3
        '    while( $t_row = db_fetch_array( $t_result ) ) {',
        "        bug_delete( $t_row['id'] );",                                    -- 5: mantis's false anchor
        '    }',
        '}',
    }, '\n') .. '\n' }
    local data = ts.extract(root)
    eq(1, sql.attach(data).tables)
    local node, sites = table_sites(data, 'bug')
    vim.fn.delete(root, 'rf')
    eq(at(2, 31, 3), node.range, 'in the literal on line 2, not on bug_delete( at line 5')
    eq({ at(2, 31, 3) }, sites)
end)

test('key sites: a dispatch key anchors in its own argument, and a key that is not its spelling at the whole argument (CART-2273)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = project { ['a.lua'] = table.concat({
        'local M = {}',
        'local function on_build() return 1 end',
        'function M.setup()',
        '  Build_register(',                  -- 3: the callee spells the key
        '    "Build",',                       -- 4
        '    on_build)',
        '  send("Build")',                    -- 6
        '  R:Build_register("Other", on_build)', -- 7: a `:` call — argv[1] is the receiver, the key is argv[2]
        'end',
        'return M',
    }, '\n') .. '\n' }
    local data = ts.extract(root)
    local st = xlang.link(data, { { export = { verb = 'Build_register', name = 1, fn = 2 },
        import = { verb = 'send', name = 1 } } })
    vim.fn.delete(root, 'rf')
    ok(st.links >= 1, 'the binding linked: ' .. vim.inspect(st))
    -- (the extractor already made setup -> on_build a ref, from the callback argument: the link appends its sites there)
    local got = {}
    for _, e in ipairs(data.edges) do
        if e.to:match('on_build') then
            for _, a in ipairs(e.at) do got[('%d:%d-%d'):format(a.start.line, a.start.char, a['end'].char)] = true end
        end
    end
    ok(got['4:5-10'], 'the register\'s key: in its argument on line 4 — ' .. vim.inspect(got))
    ok(not got['3:2-7'], 'not `Build` inside the callee Build_register on line 3')
    ok(got['6:8-13'], 'the send\'s key, in its own argument')
    ok(got['7:20-25'], 'a method call\'s key: its logical first argument, past the receiver — ' .. vim.inspect(got))
    -- (a key the argument does not spell — a macro whose value a vocabulary supplied — anchors at the whole argument,
    -- even where the same line spells the value before and after it, in OTHER arguments)
    local root2 = vim.fn.tempname()
    local line = '    add("urn:x", ?NS_X, "urn:x"),' -- ?NS_X at bytes 17..22
    local c = { file = 'x.erl', line = 10, argv = { {}, { k = 'macro', name = '?NS_X', v = 'urn:x',
        p = argv.pack_range(10, 11, 17, 11, 22) } } }
    local find = xlang.key_ranger({ root = root2, transport = { { kind = 'overlay',
        files = { [root2 .. '/x.erl'] = ('\n'):rep(11) .. line .. '\n' } }, { kind = 'disk' } } })
    eq({ start = { line = 11, char = 17 }, ['end'] = { line = 11, char = 22 } }, find(c, 'urn:x', 2))
    -- (a carried literal whose definition line does not spell the key: the literal's start, zero-width)
    eq({ start = { line = 11, char = 9 }, ['end'] = { line = 11, char = 9 } }, find(c, 'absent', nil, { 11, 9 }))
    eq(at(11, 9, 5), find(c, 'urn:x', nil, { 11, 8 }), 'and one that does: the key on that line from the literal on')
end)

test('key sites: no argument to anchor at falls back to the callee token; the folded argv reads the same range (CART-2273)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = project { ['a.lua'] = 'local M = {}\nfunction M.f(db)\n  return db.exec("SELECT a FROM items")\nend\nreturn M\n' }
    local data = ts.extract(root)
    local call
    for _, c in ipairs(data.calls) do if c.callee == 'exec' then call = c end end
    local raw = argv.range(call, 1)
    eq({ start = { line = 2, char = 17 }, ['end'] = { line = 2, char = 38 } }, raw, 'the literal argument\'s own range')
    local find = xlang.key_ranger(data)
    eq(at(2, 9, 7), find(call, 'items'), 'no argument index: the callee token')
    local before = find(call, 'items', 1)
    argv.fold(data)
    ok(call._av, 'the call folded')
    eq(raw, argv.range(call, 1), 'the fold keeps the range')
    eq(before, xlang.key_ranger(data)(call, 'items', 1), 'and the site is the same after the fold (a refresh re-links folded calls)')
    vim.fn.delete(root, 'rf')
end)

test('key sites: an argument too far, long or wide to pack keeps no range, and the site falls back (CART-2273)', function ()
    eq(nil, argv.pack_range(0, 64, 0, 64, 1), 'more than 63 lines below its call')
    eq(nil, argv.pack_range(0, 1, 0, 129, 1), 'spanning more than 127 lines')
    eq(nil, argv.pack_range(0, 1, 2 ^ 20, 1, 2 ^ 20 + 3), 'a column past 2^20')
    eq(nil, argv.pack_range(0, 1, 2 ^ 20, 2, 3), 'a START column past 2^20, though it ends on a narrow line')
    local p = argv.pack_range(5, 68, 2 ^ 20 - 1, 68 + 127, 2 ^ 20 - 1)
    eq({ start = { line = 68, char = 2 ^ 20 - 1 }, ['end'] = { line = 195, char = 2 ^ 20 - 1 } },
        argv.range({ line = 5, argv = { { k = 'lit', p = p } } }, 1), 'the largest that fits round-trips')
end)

test('key sites: the text comes from the graph\'s transport, at the path a multi-root graph names (CART-2271)', function ()
    local dir = vim.fn.tempname(); vim.fn.mkdir(dir, 'p')
    local fd = assert(io.open(dir .. '/m.lua', 'w')); fd:write('reg(\n  "zzz")\n'); fd:close()
    local c = { file = 'plugA/m.lua', line = 0, argv = { { k = 'lit', v = 'key', p = argv.pack_range(0, 1, 2, 1, 7) } } }
    -- the disk file says "zzz"; the overlay world says "key"
    local find = xlang.key_ranger({ root = 'self://loaded', roots = { plugA = dir },
        transport = { { kind = 'overlay', files = { [dir .. '/m.lua'] = 'reg(\n  "key")\n' } }, { kind = 'disk' } } })
    eq(at(1, 3, 3), find(c, 'key', 1))
    vim.fn.delete(dir, 'rf')
end)
