-- CART-0008: a ruby block is not a function, so an rspec file — every call inside `RSpec.describe do … it "…" do … end
-- end` — had the FILE REGION as the owner of all of it (69,353 of 69,988 calls on discourse/spec/models). A block no
-- method encloses is now a node, `<callee>#cb`, owning the calls inside it. A block INSIDE a method stays the method's:
-- minting it would move the method's own edges onto a callerless anonymous node (js shows the cost: a function whose
-- only call sits in a forEach callback has an empty cone). The block carries no flow record — ruby's flow walk does not
-- stop at a block (it closes over the enclosing scope), so its rows stay where they were.

local ts = require 'cartograph.providers.treesitter'
local store = require 'cartograph.store'
local agent = require 'cartograph.agent'

local SPEC = table.concat({
    'RSpec.describe Thing do',          -- 0
    '  it "counts" do',                 -- 1
    '    expect(Thing.count).to eq(1)', -- 2
    '  end',                            -- 3
    '  context "nested" do',            -- 4
    '    it "works" do',                -- 5
    '      helper()',                   -- 6
    '    end',                          -- 7
    '  end',                            -- 8
    'end',                              -- 9
    '[1, 2].each { |x| puts x }',       -- 10
    'ok = [1].any? { |v| v > 0 }',      -- 11
    '[3].map { |y| f(y) }.join(g(1))',  -- 12
    'def helper; 1; end',               -- 13
}, '\n') .. '\n'
local LIB = table.concat({
    'class Thing',                      -- 0
    '  included do',                    -- 1
    '    validates_it :x',              -- 2
    '  end',                            -- 3
    '  def bar(xs)',                    -- 4
    '    sum = 0',                      -- 5
    '    xs.each do |x|',               -- 6
    '      sum += x',                   -- 7
    '      helper2(x)',                 -- 8
    '    end',                          -- 9
    '    sum',                          -- 10
    '  end',                            -- 11
    '  def helper2(x) x end',           -- 12
    'end',                              -- 13
    'def helper; 1; end',               -- 14
}, '\n') .. '\n'

local root
local function w(f, s) local fd = assert(io.open(root .. '/' .. f, 'w')); fd:write(s); fd:close() end
local function open()
    root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    w('thing_spec.rb', SPEC); w('thing.rb', LIB)
    local d = ts.extract(root); d.root = root
    require('cartograph.postpass').run(d, { say = function () end })
    store.ingest(d)
    return d
end
local function node(id) for _, n in ipairs(store.data.nodes) do if n.id == id then return n end end end
local function owners(file)
    local cv, o = require('cartograph.callview').of(store.data), {}
    for i = 1, cv.n do
        if cv.get(i, 'file') == file then o[cv.get(i, 'callee') .. '@' .. cv.get(i, 'line')] = cv.get(i, 'fn') or false end
    end
    return o
end

test('rubyblock: a top-level block — do…end or { } — is a node `<callee>#cb` owning its calls, nested ones too (CART-0008)', function ()
    if not parser_available('ruby') then skip 'no ruby parser' end
    open()
    for _, id in ipairs({ 'thing_spec.rb::describe#cb@0', 'thing_spec.rb::it#cb@1', 'thing_spec.rb::context#cb@4',
        'thing_spec.rb::it#cb@5', 'thing_spec.rb::each#cb@10', 'thing_spec.rb::any?#cb@11', 'thing_spec.rb::map#cb@12' }) do
        local n = node(id)
        ok(n and n.kind == 'function', id .. ': ' .. vim.inspect(n and n.kind))
    end
    local o = owners('thing_spec.rb')
    eq('thing_spec.rb::it#cb@1', o['expect@2'])
    eq('thing_spec.rb::it#cb@5', o['helper@6'], 'the innermost block')
    eq('thing_spec.rb::context#cb@4', o['it@5'])
    eq('thing_spec.rb::describe#cb@0', o['context@4'])
    eq('thing_spec.rb::map#cb@12', o['f@12'])
    -- ⚠ fn_at tests the START side only: a call AFTER a one-line block on its line is not the block's
    ok(o['g@12'] ~= 'thing_spec.rb::map#cb@12', 'g(1) follows the block: ' .. tostring(o['g@12']))
    -- and the call is resolved from its real owner
    local e = agent.answer(store, 'edges_callers', { node = 'thing_spec.rb::helper@13' })
    local froms = vim.tbl_map(function (r) return r.id end, e.result or {})
    ok(vim.tbl_contains(froms, 'thing_spec.rb::it#cb@5'), vim.inspect(froms))
    vim.fn.delete(root, 'rf')
end)

test('rubyblock: a block INSIDE a method is minted too, and the method reaches it — its cone keeps what the block calls (CART-0008, CART-2319)', function ()
    if not parser_available('ruby') then skip 'no ruby parser' end
    open()
    ok(node('thing.rb::each#cb@6'), 'the method\'s block is a node')
    eq('thing.rb::each#cb@6', owners('thing.rb')['helper2@8'], 'and owns the call inside it')
    local c = agent.answer(store, 'edges_callees', { node = 'thing.rb::Thing#bar@4' })
    eq({ 'thing.rb::each#cb@6' }, vim.tbl_map(function (r) return r.id end, c.result or {}), 'the method\'s callee is its block')
    local cone = vim.tbl_map(function (r) return r.id end, agent.answer(store, 'cone', { node = 'thing.rb::Thing#bar@4' }).result or {})
    ok(vim.tbl_contains(cone, 'thing.rb::Thing#helper2@12'), 'and its cone still reaches what the block calls: ' .. vim.inspect(cone))
    -- a CLASS-BODY block has no method around it: minted, a function named for its call (never a `Thing#` method)
    local inc = node('thing.rb::included#cb@1')
    ok(inc and inc.kind == 'function', vim.inspect(inc))
    eq('thing.rb::included#cb@1', owners('thing.rb')['validates_it@2'])
    vim.fn.delete(root, 'rf')
end)

test('rubyblock: a minted block carries NO flow record — its rows stay in the record they were in (CART-0008)', function ()
    if not parser_available('ruby') then skip 'no ruby parser' end
    open()
    -- (the RAW rows: production folds flow at extraction, CART-2105)
    local raw = ts.extract(root, { cold = true, raw_flow = true })
    local by = {}
    for _, n in ipairs(raw.nodes) do by[n.id] = n end
    local it = assert(by['thing_spec.rb::it#cb@1'])
    eq({ nil, nil }, { it.flow, it.df }, 'a range only')
    -- the method whose block is NOT minted still has the block body's rows: `sum += x` is in Thing#bar's flow
    local bar = assert(by['thing.rb::Thing#bar@4'])
    ok(bar.flow and #bar.flow.stmts > 0, 'Thing#bar has flow rows')
    ok(vim.inspect(bar.flow.stmts):find('helper2', 1, true), 'the block body is in the method\'s rows')
    -- nor is it a df BODY: under legacy_df (dfparity's independent oracle) a registered body accumulates its own df and
    -- takes those statements from the enclosing one — a drift flow (which does not stop at a block) would never mirror
    local leg = ts.extract(root, { cold = true, raw_flow = true, legacy_df = true })
    for _, n in ipairs(leg.nodes) do
        if n.id:find('#cb@', 1, true) then eq(nil, n.df, n.id .. ' has no legacy df') end
    end
    vim.fn.delete(root, 'rf')
end)

test('rubyblock: removing a block and refreshing RETRACTS its node (CART-0008)', function ()
    if not parser_available('ruby') then skip 'no ruby parser' end
    open()
    ok(node('thing_spec.rb::each#cb@10'))
    w('thing_spec.rb', (SPEC:gsub('%[1, 2%]%.each { |x| puts x }\n', 'puts 1\n')))
    assert(require('cartograph.refresh').files({ 'thing_spec.rb' }))
    eq(nil, node('thing_spec.rb::each#cb@10'), 'the block is gone, so is its node')
    ok(node('thing_spec.rb::it#cb@1'), 'the others stay')
    vim.fn.delete(root, 'rf')
end)
