-- CART-2340: `for _, p in ipairs(M.PASSES) do p.run(x) end` calls every arm of the table, and no edge said so. The
-- caller now reaches each arm the iterator visits, hedged, under the rule `dispatch-table-all`.

local ts    = require 'cartograph.providers.treesitter'
local store = require 'cartograph.store'
local agent = require 'cartograph.agent'
local DT    = require 'cartograph.dispatchtab'

local function open(lines, again)
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    local fd = assert(io.open(root .. '/m.lua', 'w')); fd:write(table.concat(lines, '\n') .. '\n'); fd:close()
    local data = ts.extract(root); data.root = root
    DT.attach(data)
    if again then DT.attach(data) end
    return root, data
end
-- the population edges: 'caller>callee rule', sorted
local function pops(data)
    local by, out = {}, {}
    for _, n in ipairs(data.nodes) do by[n.id] = n end
    for _, e in ipairs(data.edges) do
        if e.pop then
            eq(true, e.inferred, 'hedged'); eq(true, e.dyn)
            out[#out + 1] = ('%s>%s:%d %s%s'):format(by[e.from].name, by[e.to].name, by[e.to].range.start.line, e.pop.rule, e.pop.closed and '' or ':open')
        end
    end
    table.sort(out); return out
end
local HEAD = {
    'local M = {}',                                                                                     -- 0
    'local function a1(x) return x end',                                                               -- 1
    'local function a2(x) return x end',                                                               -- 2
    'local R = { { run = a1 }, { run = a2 } }',                                                        -- 3
    'local H = { a1, a2 }',                                                                            -- 4
}
local function with(...) local t = vim.deepcopy(HEAD); vim.list_extend(t, { ... }); t[#t + 1] = 'return M'; return t end

test('dispatchtab: a loop over a table of functions reaches every arm, as p.run(x), h(x) and pcall(p.run, x) (CART-2340)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root, data = open(with(
        'M.PASSES = { { run = function (d) return d end }, { run = function (d) return d end } }',     -- 5
        'function M.member(d) for _, p in ipairs(R) do p.run(d) end end',
        'function M.direct(d) for _, h in ipairs(H) do h(d) end end',
        'function M.guarded(d) for _, p in pairs(R) do pcall(p.run, d) end end',
        'function M.path(d) for _, p in ipairs(M.PASSES) do p.run(d) end end'), true)
    local all = 'dispatch-table-all:open'
    eq({ 'M.direct>a1:1 ' .. all, 'M.direct>a2:2 ' .. all, 'M.guarded>a1:1 ' .. all, 'M.guarded>a2:2 ' .. all,
        'M.member>a1:1 ' .. all, 'M.member>a2:2 ' .. all, 'M.path>run:5 ' .. all, 'M.path>run:5 ' .. all }, pops(data),
        'and a second attach adds nothing')
    store.ingest(data)
    local a = agent.answer(store, 'edges_callers', { ref = { file = 'm.lua', kind = 'function', name = 'a1' } })
    local rows = {}
    for _, x in ipairs(a.result) do rows[#rows + 1] = x.name .. ' ' .. table.concat(x.prov, ',') end
    table.sort(rows)
    eq({ 'M.direct population:' .. all, 'M.guarded population:' .. all, 'M.member population:' .. all }, rows)
    vim.fn.delete(root, 'rf')
end)

test('dispatchtab: ipairs visits the positional arms, pairs every arm (CART-2340)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root, data = open(with(
        'local function k1(x) return x end',                                                           -- 5
        'local X = { a1, a2, named = k1 }',
        'function M.seq(d) for _, h in ipairs(X) do h(d) end end',
        'function M.all(d) for _, h in pairs(X) do h(d) end end',
        'local L = { { go = function (x) return x end }, { go = a1 }, { go = a2 }, z = { go = function (x) return x end } }',
        'function M.lit(d) for _, p in ipairs(L) do p.go(d) end end'))                                  -- whose `go` is the positional one? unnamed
    local all = 'dispatch-table-all:open'
    eq({ 'M.all>a1:1 ' .. all, 'M.all>a2:2 ' .. all, 'M.all>k1:5 ' .. all, 'M.lit>a1:1 ' .. all, 'M.lit>a2:2 ' .. all,
        'M.seq>a1:1 ' .. all, 'M.seq>a2:2 ' .. all }, pops(data))
    vim.fn.delete(root, 'rf')
end)

test('dispatchtab: a loop name that is not the table\'s value there makes no edge (CART-2340)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root, data = open(with(
        'function M.reassigned(d) for _, p in ipairs(R) do p = d; p.run(d) end end',
        'function M.param(R, d) for _, p in ipairs(R) do p.run(d) end end',                           -- the parameter R, not the table
        'function M.key(d) for p, _ in pairs(R) do p.run(d) end end',
        'function M.inner(d) for _, p in ipairs(R) do for p = 1, 2 do p.run(d) end end end',
        'function M.other(d) for _, p in ipairs(R) do for _, p in ipairs(d) do p.run(d) end end end',
        'function M.redeclared(d) for _, p in ipairs(R) do local p = d; p.run(d) end end',
        'function M.after(d, p) for _, p in ipairs(R) do print(p) end; p.run(d) end',                 -- outside the loop
        'function M.ownpairs(d, ipairs) for _, p in ipairs(R) do p.run(d) end end'))
    eq({}, pops(data))
    vim.fn.delete(root, 'rf')
    root, data = open(with('local function ipairs(t) return next, {}, t end', 'function M.modpairs(d) for _, p in ipairs(R) do p.run(d) end end'))
    eq({}, pops(data), 'the module\'s own ipairs')
    root, data = open(with('local ipairs = M.each', 'function M.varpairs(d) for _, p in ipairs(R) do p.run(d) end end'))
    eq({}, pops(data), 'a module-level local of that name')
    vim.fn.delete(root, 'rf')
end)

test('dispatchtab: the nearest loop decides; a numeric read of a positional table reaches its arms (CART-2340)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root, data = open(with(
        'local function b1(x) return x end',                                                           -- 5
        'local function b2(x) return x end',                                                           -- 6
        'local Q = { { run = b1 }, { run = b2 } }',
        'function M.near(d) for _, p in ipairs(R) do for _, p in ipairs(Q) do p.run(d) end end end',
        'function M.count(d) for i = 1, #Q do Q[i].run(d) end end'))
    eq({ 'M.count>b1:5 dispatch-table:open', 'M.count>b2:6 dispatch-table:open',
        'M.near>b1:5 dispatch-table-all:open', 'M.near>b2:6 dispatch-table-all:open' }, pops(data))
    vim.fn.delete(root, 'rf')
end)

test('dispatchtab: a file-level local that IS the builtin iterator is the builtin, and any other is not (CART-2409)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local function edges(head, tail)
        local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
        local fd = assert(io.open(root .. '/m.lua', 'w'))
        fd:write(table.concat({ head,
            'local T = { { run = function (x) return x end }, { run = function (x) return x end } }',
            'local function all(x) for _, t in ipairs(T) do t.run(x) end end',
            tail or '', 'return all' }, '\n') .. '\n'); fd:close()
        local data = require('cartograph.providers.treesitter').extract(root); data.root = root
        require('cartograph.dispatchtab').attach(data)
        vim.fn.delete(root, 'rf')
        local n = 0
        for _, e in ipairs(data.edges) do if e.pop and e.pop.rule == 'dispatch-table-all' then n = n + 1 end end
        return n
    end
    for _, head in ipairs({ 'local ipairs = ipairs', 'local pairs, ipairs = pairs, ipairs', 'local ipairs = _G.ipairs',
        'local function f() local ipairs = nil; return ipairs end local ipairs = ipairs' }) do
        eq(2, edges(head), head)
    end
    for _, head in ipairs({ 'local ipairs = pairs', 'local ipairs, pairs = pairs, ipairs', 'local ipairs = my.ipairs', 'local ipairs',
        'local ipairs = ipairs; local ipairs = my',
        'local ipairs = my; local ipairs = ipairs' }) do
        eq(0, edges(head), head)
    end
    eq(0, edges('local ipairs = ipairs', 'function set(f) ipairs = f end'), 'assigned again later')
end)
