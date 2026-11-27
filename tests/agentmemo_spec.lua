-- CART-1966: edges_callers built lint.alibi's whole-graph context (every refused call's sites, the contract index,
-- the occurrence maps) on EVERY empty answer — 20 ms a query on the self tree, ~140 ms on ES server, so a sweep over
-- every function took hours. The context is memoized on the store per generation and data table: built once, the
-- same answers, and rebuilt when the graph is re-ingested.

local ts    = require 'cartograph.providers.treesitter'
local store = require 'cartograph.store'
local agent = require 'cartograph.agent'
local lint  = require 'cartograph.lint'

local function write(root, files)
    for rel, src in pairs(files) do local fd = assert(io.open(root .. '/' .. rel, 'w')); fd:write(src); fd:close() end
end
local function id_of(name, file)
    for _, n in ipairs(store.data.nodes) do if n.name == name and n.file == file then return n.id end end
end

test('agent: the alibi context of an empty caller answer is built once per graph generation (CART-1966)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    write(root, {
        ['a.lua'] = 'local M = {}\nfunction M.lonely(x) return x end\nfunction M.other(x) return x end\nreturn M\n',
        ['b.lua'] = "local a = require 'a'\nlocal function use() return 1 end\nreturn use\n",
    })
    store.ingest(ts.extract(root))
    local real, built = lint.alibi, 0
    lint.alibi = function (s) built = built + 1; return real(s) end
    local ok_, err = pcall(function ()
        local d1 = agent.answer(store, 'edges_callers', { node = id_of('M.lonely', 'a.lua') })
        local d2 = agent.answer(store, 'edges_callers', { node = id_of('M.other', 'a.lua') })
        local d3 = agent.answer(store, 'edges_callers', { node = id_of('M.lonely', 'a.lua') })
        ok(d1.absence ~= nil and d1.absence ~= vim.NIL, 'an empty answer: ' .. tostring(d1.absence))
        eq(1, built, 'three empty answers, one context')
        eq(vim.json.encode(d1), vim.json.encode(d3), 'the memoized context answers as the first did')
        ok(d2.absence ~= nil and d2.absence ~= vim.NIL, 'a second subject from the same context')
        -- an INCREMENTAL refresh — the same data table, a new generation — and another file now names M.lonely as a
        -- VALUE: the absence must read the new graph
        local data0 = store.data
        write(root, { ['b.lua'] = "local a = require 'a'\nlocal h = a.lonely\nreturn h\n" })
        assert(require('cartograph.refresh').files({ 'b.lua' }, { incremental = true }))
        ok(rawequal(data0, store.data), 'the refresh kept the data table: only the generation tells them apart')
        local d4 = agent.answer(store, 'edges_callers', { node = id_of('M.lonely', 'a.lua') })
        eq(2, built, 'a new generation builds a new context')
        local function core(d) return vim.json.encode({ d.absence, d.absence_why, d.result }) end
        eq('absent', d1.absence, 'before: no other file names it')
        eq('frontier', d4.absence, 'after: b.lua names it — the answer reads the new graph, not the cached context: ' .. core(d4))
    end)
    lint.alibi = real
    vim.fn.delete(root, 'rf')
    assert(ok_, err)
end)
