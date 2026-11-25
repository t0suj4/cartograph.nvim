-- CART-2312 (from CART-1913 / flowpath FLOW-0038): every row names its session handle `id`, and every verb about a node
-- takes it as `node`, so a caller copying the handle passed `edges_callers {id}` and got a usage error. `id` is now an
-- ALIAS of `node` — CART-1936's mechanism (declared, published, both spellings with different values refused) — on
-- ADDRESS and on the three write planners that declare their own `node`.

local ts = require 'cartograph.providers.treesitter'
local store = require 'cartograph.store'
local agent = require 'cartograph.agent'

local function open()
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    local fd = assert(io.open(root .. '/m.lua', 'w'))
    fd:write('local M = {}\nlocal function g(x) return x end\nfunction M.f() return g(1) end\nreturn M\n'); fd:close()
    local d = ts.extract(root); d.root = root
    store.ingest(d)
    return root
end

local function idof(name)
    for _, n in ipairs(store.data.nodes) do if n.name == name and n.kind == 'function' then return n.id end end
end

test('id alias: EVERY verb taking a node takes `id` for it, and none has an `id` of another meaning (CART-2312)', function ()
    -- (derived from the table, not listed: a verb added later with a `node` and no alias, or an `id` beside a `node`,
    -- fails here by name)
    local with_node = 0
    for _, v in ipairs(agent.ORDER) do
        local node, id
        for _, a in ipairs(agent.VERBS[v].args) do
            if a.name == 'node' then node = a end
            if a.name == 'id' then id = a end
        end
        if node then
            with_node = with_node + 1
            ok(vim.tbl_contains(node.aliases or {}, 'id'), v .. '.node declares `id` as an alias')
            eq(nil, id, v .. ' has its own `id` beside `node`: the alias would shadow it')
        end
        if id then
            -- (the journal verbs: `id` is a journal entry, on verbs that take no node)
            eq('journal', agent.VERBS[v].subject, v .. '.id is a journal id')
        end
    end
    ok(with_node >= 13, 'the sweep saw the node verbs: ' .. with_node)
end)

test('id alias: `id` answers as `node` does — read and write planner; two different values are a usage error (CART-2312)', function ()
    local root = open()
    local g = idof('g')
    local a = agent.answer(store, 'edges_callers', { node = g })
    local b, st = agent.answer(store, 'edges_callers', { id = g })
    eq('ok', st, vim.inspect(b.error))
    eq(vim.inspect(a.result), vim.inspect(b.result), 'the alias answers as the argument does')
    eq(1, #b.result)
    eq(table.concat(vim.split(io.open(root .. '/m.lua'):read('a'), '\n'), '\n', 2, 2),
        agent.answer(store, 'node_text', { id = g }).result[1].text, 'node_text (a deep copy of ADDRESS) too')
    -- a write planner with its OWN `node` declaration
    -- (this fixture has no comment style, so the planner DECLINES — the same decline, about `g`, either way: the alias
    -- reached the planner rather than stopping at usage or `no-address`)
    local p1, s1 = agent.answer(store, 'txn_plan_annotate', { node = g, text = 'doc' })
    local p2, s2 = agent.answer(store, 'txn_plan_annotate', { id = g, text = 'doc' })
    eq(s1, s2, vim.inspect(p2.error or p2.refusal))
    eq(vim.inspect(p1.refusal), vim.inspect(p2.refusal))
    eq('cannot-annotate', p2.refusal and p2.refusal.rule)
    ok(p2.refusal.reason:find('to g:', 1, true), p2.refusal.reason)
    -- both spellings: one value is fine, two are refused
    eq('ok', select(2, agent.answer(store, 'edges_callers', { node = g, id = g })))
    local c, cs = agent.answer(store, 'edges_callers', { node = g, id = idof('M.f') })
    eq('usage', cs)
    ok(c.error.reason:find('`id` is an alias of `node`', 1, true), c.error.reason)
    -- the journal verbs' own `id` is untouched: an unknown entry still REFUSES as one, never a node lookup
    local j, js = agent.answer(store, 'journal_get', { id = 'no-such-entry' })
    eq('refusal', js, vim.inspect(j.error))
    eq('unknown-entry', j.refusal.rule)
    vim.fn.delete(root, 'rf')
end)

test('id alias: published — the schema has `id` as its own property naming `node`, never required; graph_info lists it (CART-2312)', function ()
    local root = open()
    local sch = agent.schema('edges_callers')
    ok(sch.properties.id and sch.properties.id.description:find('alias of `node`', 1, true), vim.inspect(sch.properties.id))
    eq('string', sch.properties.id.type)
    ok(not vim.tbl_contains(sch.required or {}, 'id'), 'the alias is never required')
    local gi = agent.answer(store, 'graph_info', {})
    local row
    for _, r in ipairs(gi.result) do if r.verb == 'edges_callers' then row = r end end
    eq({ 'id -> node' }, row and row.aliases)
    vim.fn.delete(root, 'rf')
end)
