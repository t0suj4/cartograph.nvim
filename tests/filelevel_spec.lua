-- ★ FILE-LEVEL CALLS (CART-1885). Two lua shapes left functions reading dead though a file-level call reaches them:
-- (1) the same-file pick decided by function nesting and had nothing for a call outside every function — the binder
-- the scope model saw (`cb`, the declaration row) now picks the block-local def it names; (2) a statement that is a
-- definition by its shape (CART-2304) mints no region, so its call had no owner — the module now is.

local ts = require 'cartograph.providers.treesitter'
local store = require 'cartograph.store'

local function graph(src)
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    local fd = assert(io.open(root .. '/s.lua', 'w')); fd:write(src); fd:close()
    local data = ts.extract(root)
    vim.fn.delete(root, 'rf')
    store.ingest(data)
    return data
end
local function call_at(data, line) -- 1-based
    for _, c in ipairs(data.calls) do if c.callee == 'walk' and c.line + 1 == line then return c end end
end

test('file level: a call inside a block reaches the block-local def its binder names (CART-1885)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local data = graph(table.concat({
        'for _ = 1, 1 do',                    -- 1
        '  local function walk(n) return n end', -- 2
        '  walk(1)',                          -- 3
        'end',                                -- 4
        'if true then',                       -- 5
        '  local function walk(n) return n end', -- 6
        '  walk(2)',                          -- 7
        'end',                                -- 8
        'walk(3)',                            -- 9: both blocks closed — neither local is in scope
    }, '\n') .. '\n')
    eq('s.lua::walk@1', call_at(data, 3).to)
    eq('s.lua::walk@5', call_at(data, 7).to)
    local c9 = call_at(data, 9)
    ok(c9.to ~= 's.lua::walk@1' and c9.to ~= 's.lua::walk@5', 'no binder sees a block-local walk here: ' .. vim.inspect(c9.to))
end)

test('file level: a definition-shaped statement\'s call is owned by the module — its callee is not dead (CART-1885)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    graph(table.concat({
        'local function drop(label, fn) fn(); print(label) end',
        "drop('a', function () return 1 end)", -- only function argument, last: a definition by its shape
        'return 1' }, '\n') .. '\n')
    local id
    for _, n in ipairs(store.data.nodes) do if n.name == 'drop' then id = n.id end end
    ok(store.topo():n_callers(id) > 0, 'the module calls drop')
    local hit = false
    for _, e in ipairs(store.data.edges) do if e.kind == 'ref' and e.to == id and e.from == 's.lua' then hit = true end end
    ok(hit, 'a ref from the module node')
    local dead
    for _, f in ipairs(require('cartograph.lint').run(store, { only = { ['dead-function'] = true } })) do
        if f.message:find("'drop'", 1, true) then dead = f end
    end
    eq(nil, dead, 'dead-function no longer flags it')
end)

-- (both drivers: extract, and relink after a parallel merge, CART-1885)
test('file level: parallel extraction links what inline does (CART-1885)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    local files = {
        ['b.lua'] = 'for _ = 1, 1 do\n  local function walk(n) return n end\n  walk(1)\nend\nif true then\n  local function walk(n) return n end\n  walk(2)\nend\n',
        ['d.lua'] = "local function drop(label, fn) fn(); print(label) end\ndrop('a', function () return 1 end)\nreturn 1\n",
    }
    for rel, src in pairs(files) do local fd = assert(io.open(root .. '/' .. rel, 'w')); fd:write(src); fd:close() end
    local function sig(d)
        local t = {}
        for _, e in ipairs(d.edges) do if e.kind == 'ref' then t[#t + 1] = e.from .. ' -> ' .. e.to end end
        for _, c in ipairs(d.calls) do t[#t + 1] = ('%s:%d %s %s'):format(c.file, c.line, c.callee, tostring(c.to)) end
        table.sort(t)
        return t
    end
    local inline = sig(ts.extract(root))
    local done
    require('cartograph.parallel').extract(root, { workers = 2, batch = 1, on_done = function (d) done = d end })
    vim.wait(120000, function () return done ~= nil end, 50)
    vim.fn.delete(root, 'rf')
    ok(done and done._ipc_bytes ~= nil, 'parallel ran WORKERS')
    eq(inline, done and sig(done))
    ok(vim.tbl_contains(inline, 'd.lua -> d.lua::drop@0'), vim.inspect(inline))
end)

-- (only the corpus's OWN code: a definition-shaped file-level call into a library — a minted node with no file — keeps no
-- module edge, as a class body's `belongs_to` does not: 1,018 of them on rails, CART-1885)
test('file level: a region-less call into a library gets no module edge; one into the corpus\'s code does (CART-1885)', function ()
    -- (two resolved file-level calls with no region: one to the file's own function, one to a minted library node — a
    -- class body's `belongs_to` on rails reaches ruby-rails::ActiveRecord::Base.belongs_to so)
    local calls = {
        { file = 'a.lua', line = 3, to = 'a.lua::own@0' },
        { file = 'a.lua', line = 4, to = 'ruby-rails::ActiveRecord::Base.belongs_to' },
    }
    local nodes = { { id = 'a.lua::own@0', file = 'a.lua', kind = 'function' }, { id = 'ruby-rails::ActiveRecord::Base.belongs_to', kind = 'external', external = true, file = 'ruby-rails' } }
    local got = {}
    ts._own_module_calls(#calls, function (i, f) return calls[i][f] end, function () return nil end,
        function (from, to) got[#got + 1] = from .. ' -> ' .. to end, ts._code_ids(nodes))
    eq({ 'a.lua -> a.lua::own@0' }, got)
end)
