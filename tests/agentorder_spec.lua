-- CART-2337: agent answers must not depend on the process. Rows sorted by (file, line) alone tied where two
-- definitions share a line, and the tie fell to pairs() order — LuaJIT's per-process string hash — so two runs of the
-- same code over the same graph ordered cone rows differently (25 of 438 on the self tree), node_find could clip a
-- different row at its limit, and the frontier's examples were the first 8 files in arrival order.

local ts    = require 'cartograph.providers.treesitter'
local store = require 'cartograph.store'
local agent = require 'cartograph.agent'

test('agent: the row order is total — file, the line as a NUMBER, then the id (CART-2337)', function ()
    local lt = agent._site_lt
    local rows = {
        { file = 'a.lua', line = 15, id = 'a.lua::x@14' },
        { file = 'a.lua', line = 148, id = 'a.lua::put#cb@147' },
        { file = 'a.lua', line = 148, id = 'a.lua::fn#ret@147' },
        { file = 'a.lua', line = 9, id = 'a.lua::y@8' },
        { file = 'b.lua', line = 1, id = 'b.lua::z@0' },
    }
    local want = { 'a.lua::y@8', 'a.lua::x@14', 'a.lua::fn#ret@147', 'a.lua::put#cb@147', 'b.lua::z@0' }
    -- every input order gives the one output order
    for _, perm in ipairs({ { 1, 2, 3, 4, 5 }, { 5, 4, 3, 2, 1 }, { 2, 3, 1, 5, 4 }, { 3, 2, 4, 1, 5 } }) do
        local t = {}
        for i, k in ipairs(perm) do t[i] = rows[k] end
        table.sort(t, lt)
        local got = {}
        for i, r in ipairs(t) do got[i] = r.id end
        eq(want, got, 'input order ' .. table.concat(perm, ','))
    end
end)

test('agent: cone rows on lines 9 and 10 come in line order, and two definitions on one line by id (CART-2337)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    local fd = assert(io.open(root .. '/a.lua', 'w'))
    fd:write(table.concat({
        'local M = {}',                                                         -- 1
        'local p, q = function () return 1 end, function () return 2 end',      -- 2: two definitions on one line
        '', '', '', '', '',                                                     -- 3-7
        'local function nine() return 9 end',                                    -- 8
        'local function ten() return 10 end',                                    -- 9
        'local function eleven() return 11 end',                                 -- 10
        'function M.go() return p() + q() + nine() + ten() + eleven() end',     -- 11
        'return M', '' }, '\n'))
    fd:close()
    store.ingest(ts.extract(root))
    local go
    for _, n in ipairs(store.data.nodes) do if n.name == 'M.go' then go = n.id end end
    local d = agent.answer(store, 'cone', { node = go, direction = 'out' })
    -- (node_find sorts by the same order: substring matches of 'e' on lines 8, 9, 10)
    local nf = agent.answer(store, 'node_find', { query = 'e', kind = 'function' })
    local names = {}
    for _, r in ipairs(nf.result or {}) do if r.match == 'substring' then names[#names + 1] = r.name end end
    eq({ 'nine', 'ten', 'eleven' }, names, 'node_find: line order, not string order')
    vim.fn.delete(root, 'rf')
    local got = {}
    for _, r in ipairs(d.result or {}) do got[#got + 1] = r.name .. '@' .. r.line end
    eq({ 'p@2', 'q@2', 'nine@8', 'ten@9', 'eleven@10' }, got, 'line order, and p before q on line 2')
end)

test('agent: the frontier\'s examples are the first 8 unparsed files by PATH, not by arrival (CART-2337)', function ()
    local nodes = {}
    for i = 10, 1, -1 do -- (arriving in reverse path order)
        local f = ('f%02d.js'):format(i)
        nodes[#nodes + 1] = { id = f, kind = 'module', name = f, file = f, unparsed = true }
    end
    store.ingest({ nodes = nodes, edges = {}, calls = {} })
    local d = agent.answer(store, 'graph_info', {})
    eq({ 'f01.js', 'f02.js', 'f03.js', 'f04.js', 'f05.js', 'f06.js', 'f07.js', 'f08.js' }, d.graph.frontier.examples)
    eq(10, d.graph.frontier.unparsed_files, 'the count is all of them')
end)
