-- CART-2319: an anonymous callable (a `#cb` argument, a `#ret` closure, a ruby block) owns the calls inside it, and
-- nothing linked the function that DEFINES it to it: js `function run(xs) { xs.forEach((x) => helper(x)) }` had an
-- empty cone and no callees, `forEach#cb` was a root, and a helper reached only that way looked unreachable from run.
-- Each now gets a `ref` (`encl`) from its innermost enclosing function, else its statement-run region. A top-level
-- callback whose statement is a definition has neither and stays a root.

local ts = require 'cartograph.providers.treesitter'
local store = require 'cartograph.store'
local agent = require 'cartograph.agent'

local root
local function open(files)
    root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    for f, s in pairs(files) do local fd = assert(io.open(root .. '/' .. f, 'w')); fd:write(s); fd:close() end
    local d = ts.extract(root); d.root = root
    require('cartograph.postpass').run(d, { say = function () end })
    store.ingest(d)
end
local function encl()
    local out = {}
    for _, e in ipairs(store.data.edges) do if e.encl then out[#out + 1] = e.from .. ' -> ' .. e.to end end
    table.sort(out)
    return out
end
local function ids(a) return vim.tbl_map(function (r) return r.id end, a.result or {}) end

local JS = 'function helper(x) { return x }\ndescribe(\'about\', () => {\n  it(\'counts\', function () {\n    expect(helper(1)).toBe(1)\n  })\n})\n'
    .. 'function run(xs) {\n  xs.forEach((x) => helper(x))\n}\nmodule.exports = { run }\n'
    -- (a module-level call whose callback is NOT its last argument is module code, CART-2304 (b): its region holds it)
    .. 'setTimeout(\n  () => helper(2), 5\n)\n'

local WANT = { 'a.test.js::describe#cb@1 -> a.test.js::it#cb@2', 'a.test.js::region@9 -> a.test.js::setTimeout#cb@11',
    'a.test.js::run@6 -> a.test.js::forEach#cb@7' }
test('anonencl: js — a function reaches the callback it defines (cone, callees); a nested callback is its parent\'s; a top-level one stays a root (CART-2319)', function ()
    if not parser_available('javascript') then skip 'no javascript parser' end
    open({ ['a.test.js'] = JS })
    eq(WANT, encl())
    eq({ 'a.test.js::forEach#cb@7' }, ids(agent.answer(store, 'edges_callees', { node = 'a.test.js::run@6' })))
    local cone = ids(agent.answer(store, 'cone', { node = 'a.test.js::run@6' }))
    ok(vim.tbl_contains(cone, 'a.test.js::helper@0'), 'run\'s cone reaches what its callback calls: ' .. vim.inspect(cone))
    local roots = ids(agent.answer(store, 'territory', { limit = 50 }))
    ok(vim.tbl_contains(roots, 'a.test.js::describe#cb@1'), 'a top-level callback stays a root')
    ok(not vim.tbl_contains(roots, 'a.test.js::forEach#cb@7') and not vim.tbl_contains(roots, 'a.test.js::it#cb@2'),
        'a callback with a parent is no root: ' .. vim.inspect(roots))
    -- (and a refresh — relink's half — derives the same edges)
    assert(require('cartograph.refresh').files({ 'a.test.js' }))
    eq(WANT, encl())
    vim.fn.delete(root, 'rf')
end)

test('anonencl: lua — a callback argument and a nested returned closure belong to their function (CART-2319)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    open({ ['m.lua'] = 'local M = {}\nfunction M.setup(t)\n  table.sort(t, function (a, b) return a < b end)\n  return function () return t end\nend\nreturn M\n' })
    eq({ 'm.lua::M.setup@1 -> m.lua::M.setup#ret@3', 'm.lua::M.setup@1 -> m.lua::sort#cb@2' }, encl())
    vim.fn.delete(root, 'rf')
end)

test('anonencl: ruby — a nested top-level block is its outer block\'s (CART-2319)', function ()
    if not parser_available('ruby') then skip 'no ruby parser' end
    open({ ['t_spec.rb'] = 'RSpec.describe Thing do\n  it "counts" do\n    expect(1).to eq(1)\n  end\nend\n' })
    eq({ 't_spec.rb::describe#cb@0 -> t_spec.rb::it#cb@1' }, encl())
    vim.fn.delete(root, 'rf')
end)

test('anonencl: territory — a cycle nothing outside calls is rooted once (a function recursing through its callback, a mutual recursion) (CART-2319)', function ()
    if not parser_available('javascript') then skip 'no javascript parser' end
    open({ ['r.js'] = table.concat({
        'function walk(xs) {',
        '  xs.forEach((x) => walk(x))',      -- walk -> forEach#cb -> walk: no outside caller
        '}',
        'function ping() { pong() }',
        'function pong() { ping() }',        -- ping <-> pong: no outside caller
        'function main() { helper() }',
        'function helper() { main2() }',
        'function main2() { helper() }',    -- helper <-> main2, called from main: NOT a source cycle
        'module.exports = {}',
    }, '\n') .. '\n' })
    local roots = vim.tbl_map(function (r) return r.id end, agent.answer(store, 'territory', { limit = 100 }).result or {})
    table.sort(roots)
    local named = vim.tbl_filter(function (id) return id:match('^r%.js::') and not id:match('region') end, roots)
    eq({ 'r.js::main@5', 'r.js::ping@3', 'r.js::walk@0' }, named,
        'walk (not its callback) and ping (the first member) root their cycles; helper / main2 are reached from main')
    vim.fn.delete(root, 'rf')
end)
