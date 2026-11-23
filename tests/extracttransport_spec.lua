-- CART-2282: an extraction READ through opts.transport (an overlay world, an archive stack) but did not RECORD it on
-- the graph, so every reader after the extract — the resolution passes, the postpasses (xlang, sql, k8s, …), the
-- verbs, a refresh — asked source.transport(data), got the provider's disk default, and read the disk. Measured: a
-- root whose overlay adds `function M.f()` extracted that def, and returned data.transport = nil. Now the graph
-- carries the declarative stack it was built from (source.recordable), on the inline and the parallel path, and the
-- cache manifest keeps it — except an overlay's in-memory texts, which are never persisted (source.persistable).

local ts = require 'cartograph.providers.treesitter'
local source = require 'cartograph.source'

local function root_with(files)
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    for rel, text in pairs(files) do
        local fd = assert(io.open(root .. '/' .. rel, 'w')); fd:write(text); fd:close()
    end
    return root
end

test('recordable: a spec or a live stack\'s spec is recorded; nothing, a spec-less stack or the disk default is not (CART-2282)', function ()
    local spec = { { kind = 'overlay', files = {} }, { kind = 'disk' } }
    eq(spec, source.recordable(spec))
    eq(spec, source.recordable(require('cartograph.transport').build(spec)), 'a live stack: its declarative half')
    eq(nil, source.recordable(nil))
    eq(nil, source.recordable({ { kind = 'disk' } }), 'the provider default says nothing')
    eq({ { kind = 'disk', prefix = 'x' } }, source.recordable({ { kind = 'disk', prefix = 'x' } }), 'a configured disk layer is not the default')
    eq(nil, source.recordable({ read = function () end }), 'a live stack with no spec: nothing to record')
    eq(nil, source.persistable(spec), 'an overlay is never persisted')
    local zipspec = { { kind = 'zip' }, { kind = 'disk' } }
    eq(zipspec, source.persistable(zipspec), 'an archive stack is')
end)

test('extract records the overlay it read, and a postpass after it reads the overlay too (CART-2282)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = root_with { ['a.lua'] = 'local M = {}\nreturn M\n' }
    local text = 'local M = {}\nfunction M.f(db)\n  return items_query("SELECT a FROM items")\nend\nreturn M\n'
    local spec = { { kind = 'overlay', files = { [root .. '/a.lua'] = text } }, { kind = 'disk' } }
    local data = ts.extract(root, { transport = spec })
    local defs = 0
    for _, n in ipairs(data.nodes) do if n.name == 'M.f' then defs = defs + 1 end end
    eq(1, defs, 'the overlay\'s def was extracted')
    eq(spec, data.transport, 'and the graph says which world it was')
    eq(vim.split(text, '\n', { plain = true }), source.line_reader(data)('a.lua'), 'a later reader reads that world')
    -- (the sql pass anchors the table at the key INSIDE its literal — read from the overlay, the disk has no such line)
    eq(1, require('cartograph.sql').attach(data).tables)
    local node
    for _, n in ipairs(data.nodes) do if n.id == 'sql::table:items' then node = n end end
    vim.fn.delete(root, 'rf')
    eq({ start = { line = 2, char = 36 }, ['end'] = { line = 2, char = 41 } }, node and node.range,
        'the table site in the overlay\'s literal, not the call line\'s fallback')
end)

test('extract with no transport, or the disk default, records nothing — an ordinary graph is unchanged (CART-2282)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = root_with { ['a.lua'] = 'local M = {}\nreturn M\n' }
    eq(nil, ts.extract(root).transport)
    eq(nil, ts.extract(root, { transport = { { kind = 'disk' } } }).transport)
    vim.fn.delete(root, 'rf')
end)

test('the parallel path records the same stack as the inline one (CART-2282)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = root_with { ['a.lua'] = 'local M = {}\nreturn M\n', ['b.lua'] = 'return 1\n' }
    local spec = { { kind = 'overlay', files = { [root .. '/a.lua'] = 'local M = {}\nfunction M.g() end\nreturn M\n' } }, { kind = 'disk' } }
    local done
    require('cartograph.parallel').extract(root, { workers = 2, batch = 1, transport = spec, on_done = function (d) done = d end })
    vim.wait(120000, function () return done ~= nil end, 50)
    vim.fn.delete(root, 'rf')
    ok(done, 'parallel finished')
    eq(spec, done.transport)
    local g = 0
    for _, n in ipairs(done.nodes) do if n.name == 'M.g' then g = g + 1 end end
    eq(1, g, 'and the workers read the overlay')
end)

test('the cache keeps an archive stack across a warm open, and never an overlay (CART-2282)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local cache = require 'cartograph.cache'
    local root = root_with { ['a.lua'] = 'local M = {}\nreturn M\n' }
    local zipspec = { { kind = 'zip' }, { kind = 'disk' } }
    cache.save(ts.extract(root, { transport = zipspec }))
    local warm = cache.open(root)
    eq(zipspec, warm and warm.transport, 'a warm open reads through the stack the graph was built with')
    local over = { { kind = 'overlay', files = { [root .. '/a.lua'] = 'local M = {}\nfunction M.h() end\nreturn M\n' } }, { kind = 'disk' } }
    cache.save(ts.extract(root, { transport = over }))
    local warm2 = cache.open(root)
    vim.fn.delete(root, 'rf')
    eq(nil, warm2 and warm2.transport, 'the overlay\'s in-memory texts are not frozen into the root\'s cache')
end)
