-- CART-2271: the two passes that anchor a site at its key literal — xlang's dispatch links (and pins) and sql's table
-- uses — each carried their own copy of the scan, and the copies disagreed: sql looked 4 lines below the call, xlang 3,
-- so a key on the fifth line gave a SQL table a precise site range and a string-key link the line-start fallback. Both
-- also read the file with io.open, so an overlay world or an archive-backed graph anchored its sites in the DISK's text
-- (CART-1160: a reader goes through the graph's own transport). One finder now serves both: xlang.key_ranger.

local ts = require 'cartograph.providers.treesitter'
local xlang = require 'cartograph.xlang'
local sql = require 'cartograph.sql'

local W = 4 -- the window: the key may sit this many lines below the call (measured on the corpora, CART-2271)

-- sql: one query call at line 0 of a.php whose table name sits `below` lines down; the file exists ONLY in the overlay
local function sql_range(below, files_on_disk)
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    local t = { '$db->query(' }
    for i = 1, below + 2 do t[#t + 1] = i == below and '    "SELECT a FROM items"' or '    $x,' end
    local text = table.concat(t, '\n') .. '\n'
    if files_on_disk then
        local fd = assert(io.open(root .. '/a.php', 'w')); fd:write(files_on_disk); fd:close()
    end
    local data = { root = root, nodes = {}, edges = {},
        calls = { { callee = 'query', args = { 'SELECT a FROM items' }, argv = { {} }, file = 'a.php', line = 0,
            fn = 'a.php::f@0' } },
        transport = { { kind = 'overlay', files = { [root .. '/a.php'] = text } }, { kind = 'disk' } } }
    eq(1, sql.attach(data).tables)
    vim.fn.delete(root, 'rf')
    for _, n in ipairs(data.nodes) do if n.id == 'sql::table:items' then return n.range end end
end

-- xlang: a pinned dynamic call whose pin target's name sits `below` lines under the call, in a comment
local function pin_range(below, overlay_below)
    local function src(b)
        local t = { 'local M = {}', 'function M.target() return 1 end', 'local handlers = { go = 1 }',
            'function M.user(k)', '  return handlers[k]()' }
        for _ = 1, 8 do t[#t + 1] = '  -- filler' end
        t[5 + b] = '  -- M.target'
        t[#t + 1] = 'end'; t[#t + 1] = 'return M'
        return table.concat(t, '\n') .. '\n'
    end
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    local fd = assert(io.open(root .. '/a.lua', 'w')); fd:write(src(below)); fd:close()
    require('cartograph.config').pins = { { file = 'a.lua', line = 5, to = 'M.target' } }
    local data = ts.extract(root)
    if overlay_below then
        data.transport = { { kind = 'overlay', files = { [root .. '/a.lua'] = src(overlay_below) } }, { kind = 'disk' } }
    end
    local st = xlang.link(data)
    require('cartograph.config').pins = nil
    vim.fn.delete(root, 'rf')
    assert(st.pinned == 1, 'the pin attached')
    for _, e in ipairs(data.edges) do
        if e.decl and e.to:match('M%.target') then return e.at[#e.at] end
    end
end

local function at(line, char, len)
    return { start = { line = line, char = char }, ['end'] = { line = line, char = char + len } }
end
local function fallback(line) return { start = { line = line, char = 0 }, ['end'] = { line = line, char = 0 } } end

test('key ranges: xlang and sql anchor a key the same number of lines below the call, and no further (CART-2271)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    -- (the pinned call is on 0-based line 4; its key `M.target` sits in a comment `below` lines down, after `  -- `)
    eq(at(4 + W, 5, 8), pin_range(W), 'xlang: the key ' .. W .. ' lines below the call is the site')
    eq(fallback(4), pin_range(W + 1), 'xlang: one line further is past the window')
    -- (sql: the call on line 0, the table name inside `    "SELECT a FROM ` = 19 bytes in)
    eq(at(W, 19, 5), sql_range(W), 'sql: the key ' .. W .. ' lines below the call is the site')
    eq(fallback(0), sql_range(W + 1), 'sql: one line further is past the window')
end)

test('key ranges: xlang reads the graph\'s own transport, not the disk (CART-2271 / CART-1160)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    -- the overlay moved the comment: the disk has it 1 line below the call, the graph's world 2 lines below
    eq(at(4 + 2, 5, 8), pin_range(1, 2), 'xlang reads the overlay\'s text')
end)

test('key ranges: sql reads the graph\'s own transport, not the disk (CART-2271 / CART-1160)', function ()
    -- the disk holds a different file at the same path, with the table name on the call line itself
    eq(at(2, 19, 5), sql_range(2, '$db->query("SELECT a FROM items");\n'), 'sql reads the overlay\'s text')
end)

test('key ranges: a multi-root graph\'s file is read where its root label points (CART-2271)', function ()
    -- (a `self://loaded` graph: files are `<label>/<rest>`, and data.root is no directory at all)
    local dir = vim.fn.tempname(); vim.fn.mkdir(dir, 'p')
    local fd = assert(io.open(dir .. '/m.lua', 'w')); fd:write('reg(\n  "key")\n'); fd:close()
    local find = xlang.key_ranger({ root = 'self://loaded', roots = { plugA = dir } })
    eq(at(1, 3, 3), find({ file = 'plugA/m.lua', line = 0 }, 'key'))
    vim.fn.delete(dir, 'rf')
end)

test('key ranges: a call on the last line, and a file the transport cannot read, fall back to the call line (CART-2271)', function ()
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    local data = { root = root,
        transport = { { kind = 'overlay', files = { [root .. '/a.lua'] = 'x()\ny()' } }, { kind = 'disk' } } }
    local find = xlang.key_ranger(data)
    eq(fallback(1), find({ file = 'a.lua', line = 1 }, 'absent'), 'the last line, key absent: no read past the end')
    eq(at(1, 0, 1), find({ file = 'a.lua', line = 1 }, 'y'), 'the last line, key on it')
    eq(fallback(3), find({ file = 'gone.lua', line = 3 }, 'y'), 'unreadable: the call line')
    vim.fn.delete(root, 'rf')
end)
