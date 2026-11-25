-- CART-2054 (flowpath FLOW-0190): counting `type(x) == / ~= '<literal>'` guards by literal across a tree fell back to
-- grep — template-sites lists sites but never groups them, and a read-only host refuses it (its compiled matcher runs
-- generated Lua). template_counts is the same template query with the algebra's own matcher, grouped by one hole's
-- value. The oracle is the fixture's own text: every count below is read off the source by hand.

local ts = require 'cartograph.providers.treesitter'
local store = require 'cartograph.store'
local agent = require 'cartograph.agent'

local function w(path, text)
    vim.fn.mkdir(vim.fs.dirname(path), 'p')
    local fd = assert(io.open(path, 'w')); fd:write(text); fd:close()
end

local A_LUA = [==[
local M = {}
function M.f(x, y)
  if type(x) == "table" then return 1 end
  if type(y.z) ~= 'table' then return 2 end
  if type(x) == [[thread]] then return 3 end
  if type(x)=='table' then return 4 end
  if type(x) == 'number' or type(y) ~= "number" then return 5 end
  if "table" == type(x) then return 6 end
  return type(x) == 'a\tb'
end
return M
]==]
local B_LUA = 'local t = select(2, ...)\nlocal u = select(2, ...)\nlocal v = select(1, ...)\nreturn t, u, v\n'
local C_LUA = 'return 1\n' -- (no `type` token: ruled out by text, never parsed)

local root
local function open()
    root = vim.fn.tempname()
    w(root .. '/a.lua', A_LUA); w(root .. '/b.lua', B_LUA); w(root .. '/c.lua', C_LUA)
    local d = ts.extract(root); d.root = root
    store.ingest(d)
end

local function rows_by(a)
    local o = {}
    for _, r in ipairs(a.result or {}) do o[r.kind .. ':' .. r.value] = r end
    return o
end
local function note(a, kind)
    for _, n in ipairs(a.notes or {}) do if n.kind == kind then return n end end
end

local TYPE = { examples = { 'type(x) == t', 'type(x) ~= t' }, holes = { 'x', 't' }, by = 't' }

test('template_counts: type(x) == / ~= literal, grouped by the literal\'s VALUE, split per example (CART-2054)', function ()
    open()
    local a, st = agent.answer(store, 'template_counts', TYPE)
    eq('ok', st, vim.inspect(a.error))
    local by = rows_by(a)
    -- table: line 3 (==, "table"), line 4 (~=, 'table') — line 6 has no spaces and line 8 is reversed: not this template
    eq(2, by['string:table'].n)
    eq({ 1, 1 }, { by['string:table'].by_example[1].n, by['string:table'].by_example[2].n })
    eq({ ['"table"'] = 1, ["'table'"] = 1 }, by['string:table'].spellings, 'one VALUE, each quote style counted')
    eq({ { file = 'a.lua', line = 3 }, { file = 'a.lua', line = 4 } }, by['string:table'].sites)
    eq(1, by['string:thread'].n, 'a long string is the same kind of value')
    eq(2, by['string:number'].n, 'two guards on one line, one per operator')
    eq({ 1, 1 }, { by['string:number'].by_example[1].n, by['string:number'].by_example[2].n })
    eq({ 'number', 'table', 'a\\tb', 'thread' }, vim.tbl_map(function (r) return r.value end, a.result), 'most frequent first, a tie by value')
    local tot = note(a, 'totals')
    eq(6, tot.evidence.sites)
    eq({ 4, 2 }, { tot.evidence.by_example[1].n, tot.evidence.by_example[2].n })
    eq({ 1, 2 }, { note(a, 'lua-only').evidence.files_read, note(a, 'lua-only').evidence.ruled_out_by_text }, 'b.lua and c.lua hold no `type`: never parsed')
    -- an ESCAPED literal is grouped as written, flagged, never decoded
    ok(by['string:a\\tb'] and by['string:a\\tb'].escaped, vim.inspect(by))
    ok(note(a, 'escaped-literal'), 'and a note says so')
    -- trivia = true: `type(x)=='table'` is a site too
    local t2 = agent.answer(store, 'template_counts', vim.tbl_extend('force', TYPE, { trivia = true }))
    eq(3, rows_by(t2)['string:table'].n)
    vim.fn.delete(root, 'rf')
end)

test('template_counts: any shape, any hole — select(k, ...) by its NUMBER; the files scope; the limit clips with a note (CART-2054)', function ()
    open()
    local a = agent.answer(store, 'template_counts', { examples = { 'select(k, ...)' }, holes = { 'k' }, by = 'k' })
    local by = rows_by(a)
    eq({ 2, 1 }, { by['number:2'].n, by['number:1'].n })
    local s = agent.answer(store, 'template_counts', vim.tbl_extend('force', TYPE, { files = { 'b.lua' } }))
    eq('absent', s.absence, 'b.lua has no type guard')
    eq('template-occurs-nowhere', s.absence_why.premise)
    -- nothing READ is a frontier, not an absence: no file of the scope could be searched
    local f = agent.answer(store, 'template_counts', vim.tbl_extend('force', TYPE, { files = { 'gone.lua' } }))
    eq({ 'frontier', 'no-lua-file' }, { f.absence, f.absence_why.premise })
    local c = agent.answer(store, 'template_counts', vim.tbl_extend('force', TYPE, { limit = 1 }))
    eq(1, #c.result)
    eq(4, note(c, 'clipped').evidence.values)
    vim.fn.delete(root, 'rf')
end)

test('template_counts: a bad template or a `by` that is no hole is a usage error, named (CART-2054)', function ()
    open()
    for _, case in ipairs({
        { { examples = { 'type(x) == t' }, holes = { 'x', 't' }, by = 'y' }, '`by` = "y" is not one of the holes' },
        { { examples = { 'type(x) ==' }, holes = { 'x' }, by = 'x' }, 'does not read as a Lua expression' },
        { { examples = { 'type(x) == t' }, holes = { 'x', 'q' }, by = 'x' }, 'hole `q` names no identifier' },
        { { examples = {}, holes = { 'x' }, by = 'x' }, '`examples` is empty' },
    }) do
        local a, st = agent.answer(store, 'template_counts', case[1])
        eq('usage', st, vim.inspect(case[1]))
        ok(a.error.reason:find(case[2], 1, true), a.error.reason)
    end
    vim.fn.delete(root, 'rf')
end)

test('template_counts: it RUNS on a read-only host — nothing executes, where template-sites is refused (CART-2054)', function ()
    open()
    local was = agent.WRITABLE
    agent.WRITABLE = false
    local ok1, a, st = pcall(agent.answer, store, 'template_counts', TYPE)
    local ok2, b, bst = pcall(agent.answer, store, 'toolbelt_run', { name = 'template-sites', params = { example = 'type(x) == t', holes = { 'x', 't' } } })
    agent.WRITABLE = was
    assert(ok1, a); assert(ok2, b)
    eq('ok', st)
    ok(#a.result > 0)
    eq('refusal', bst, 'the tactic over the same question is refused here')
    eq('executes-on-read-only', b.refusal.rule)
    vim.fn.delete(root, 'rf')
end)
