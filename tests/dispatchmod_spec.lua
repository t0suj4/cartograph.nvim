-- CART-2348: `local M = require 'x'; M[k](…)` reaches the functions x returns; a key the source states narrows them.

local ts    = require 'cartograph.providers.treesitter'
local store = require 'cartograph.store'
local agent = require 'cartograph.agent'
local DT    = require 'cartograph.dispatchtab'

local function open(files, again)
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    for f, t in pairs(files) do
        local fd = assert(io.open(root .. '/' .. f, 'w')); fd:write(table.concat(t, '\n') .. '\n'); fd:close()
    end
    local data = ts.extract(root); data.root = root
    DT.attach(data)
    if again then DT.attach(data) end
    vim.fn.delete(root, 'rf')
    return data
end
local function pops(data)
    local by, out = {}, {}
    for _, n in ipairs(data.nodes) do by[n.id] = n end
    for _, e in ipairs(data.edges) do
        if e.pop and e.pop.rule == 'module-record' then
            eq({ true, true, false }, { e.inferred, e.dyn, e.pop.closed }, 'hedged and open')
            out[#out + 1] = ('%s>%s'):format(by[e.from].name, by[e.to].name)
        end
    end
    table.sort(out); return out
end
local OPS = { 'local M = {}', 'function M.plan_a(x) return x end', 'M.plan_b = function (x) return x end', 
    'local function hidden(x) return x end', 'function M.other(x) return hidden(x) end', 'return M' }

test('dispatchmod: a required module indexed by a key reaches what its file returns, narrowed by a table of strings (CART-2348)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local data = open({ ['ops.lua'] = OPS, ['use.lua'] = {
        "local KIND = { a = 'plan_a', b = 'plan_b', z = 'gone' }",
        "local top = require 'ops'",
        "local function narrowed(k, x) local ops = require 'ops'; return ops[KIND[k]](x) end",
        'local function all(k, x) return top[k](x) end',
        'local function through(k, x) local v = top[k]; return pcall(v, x) end',
        'return { narrowed, all, through }',
    } }, true)
    eq({ 'all>M.other', 'all>M.plan_a', 'all>M.plan_b', 'narrowed>M.plan_a', 'narrowed>M.plan_b',
        'through>M.other', 'through>M.plan_a', 'through>M.plan_b' }, pops(data))
    eq({}, data.dispatchtab.gaps)
    store.ingest(data)
    local a = agent.answer(store, 'edges_callers', { ref = { file = 'ops.lua', kind = 'function', name = 'M.plan_a' } })
    eq(3, #a.result); eq({ 'population:module-record:open' }, a.result[1].prov)
end)

test('dispatchmod: a table of strings narrows only while its literal is all of it (CART-2348)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    for _, more in ipairs({ "KIND.c = 'other'", "KIND[arg[1]] = 'other'", 'fill(KIND)', "if arg[1] then KIND = { c = 'other' } end" }) do
        local data = open({ ['ops.lua'] = OPS, ['use.lua'] = {
            "local KIND = { a = 'plan_a' }", more,
            "local function f(k, x) local ops = require 'ops'; return ops[KIND[k]](x) end", 'return f',
        } })
        eq({ 'f>M.other', 'f>M.plan_a', 'f>M.plan_b' }, pops(data), more)
    end
end)

test('dispatchmod: a base that is not one required file reaches nothing (CART-2348)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local data = open({ ['ops.lua'] = OPS, ['use.lua'] = {
        "local ops = require 'ops'",
        'local function param(ops, k) return ops[k](1) end',
        "local function two(k) local o = require 'ops'; if k then o = {} end; return o[k](1) end",
        'local function made(k) local ops = ops.other({}); return ops[k](1) end',
        "local function ext(k) local ops = require 'nowhere'; return ops[k](1) end",
        "local function deep(k) return ops[k].run(1) end",
        'return { param, two, made, ext, deep }',
    } })
    eq({}, pops(data))
end)
