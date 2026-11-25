-- CART-1932 (the BNW port bot): txn_plan_replace swapped a whole definition, so a 4-line change resubmitted a ~35-line
-- body. It now takes a SPAN inside the definition — `target_line` (the statement that starts there, from the language's
-- scope model) or `from` / `to` — with the same preview diff and the guards `parses` + `spans-unchanged`. The oracle is
-- the file: exactly the addressed lines change.

local ts = require 'cartograph.providers.treesitter'
local store = require 'cartograph.store'
local agent = require 'cartograph.agent'

local root
local LUA = table.concat({
    'local M = {}',                       -- 1
    'function M.f(t, k)',                 -- 2
    '  local acc = 0',                    -- 3
    '  for i = 1, #t do',                 -- 4
    '    acc = acc + t[i]',               -- 5
    '  end',                              -- 6
    '  local r = string.format("%d",',    -- 7
    '    acc)',                           -- 8
    '  if k then',                        -- 9
    '    r = r .. k',                     -- 10
    '  end',                              -- 11
    '  return r',                         -- 12
    'end',                                -- 13
    'return M' }, '\n') .. '\n'
-- (line 7-8: an EXPRESSION-bodied arrow — its body on the next line is no statement: the arrow's scope is a `param` one)
local JS = 'function g(a) {\n  const x = a + 1;\n  if (x) {\n    foo(x,\n      2);\n  }\n  const h = (y) =>\n    y + 1;\n  return h(x);\n}\n'

local function r(f) local fd = assert(io.open(root .. '/' .. f, 'rb')); local s = fd:read('a'); fd:close(); return s end
local function open()
    root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    for f, s in pairs({ ['m.lua'] = LUA, ['j.js'] = JS }) do local fd = assert(io.open(root .. '/' .. f, 'wb')); fd:write(s); fd:close() end
    local d = ts.extract(root); d.root = root
    store.ingest(d)
end
local function idof(name) for _, x in ipairs(store.data.nodes) do if x.name == name then return x.id end end end
local function lines(s) return vim.split(s, '\n', { plain = true }) end
local function changed(a, b) -- (the 1-based line numbers of `a` that differ from `b`, both split the same way)
    local out, la, lb = {}, lines(a), lines(b)
    for i = 1, math.max(#la, #lb) do if la[i] ~= lb[i] then out[#out + 1] = i end end
    return out
end

test('replace: target_line replaces ONE statement — a multi-line one whole — and only its lines (CART-1932)', function ()
    open()
    agent.set_writable(true)
    local p, st = agent.answer(store, 'txn_plan_replace', { node = idof('M.f'), target_line = 7, text = '  local r = tostring(acc)' })
    eq('ok', st, vim.inspect(p.error))
    eq({ 7, 8, false }, { p.subject.from, p.subject.to, p.subject.whole }, 'the statement from line 7 spans 7..8')
    local pv = agent.answer(store, 'txn_preview', { plan = p.subject.plan })
    local d = {}
    for _, l in ipairs(pv.result[1].diff) do if l:match('^[-+][^-+]') then d[#d + 1] = l end end
    eq({ '-  local r = string.format("%d",', '-    acc)', '+  local r = tostring(acc)' }, d, 'the same unified diff, of those lines')
    ok(agent.answer(store, 'txn_apply', { plan = p.subject.plan }).ok)
    local want = LUA:gsub('  local r = string.format%("%%d",\n    acc%)', '  local r = tostring(acc)')
    eq(want, r('m.lua'))
    ok(agent.answer(store, 'txn_undo', {}).ok)
    eq(LUA, r('m.lua'))
    agent.set_writable(false)
    vim.fn.delete(root, 'rf')
end)

test('replace: a NESTED statement, a line range, and the whole definition as before (CART-1932)', function ()
    open()
    agent.set_writable(true)
    local function apply(args, want_lines)
        local p, st = agent.answer(store, 'txn_plan_replace', args)
        eq('ok', st, vim.inspect(p.error))
        agent.answer(store, 'txn_preview', { plan = p.subject.plan })
        ok(agent.answer(store, 'txn_apply', { plan = p.subject.plan }).ok)
        eq(want_lines, changed(r('m.lua'), LUA), vim.inspect(args))
        ok(agent.answer(store, 'txn_undo', {}).ok)
        open()
    end
    apply({ node = idof('M.f'), target_line = 10, text = '    r = k .. r' }, { 10 })
    apply({ node = idof('M.f'), from = 3, to = 3, text = '  local acc = 1' }, { 3 })
    local p = agent.answer(store, 'txn_plan_replace', { node = idof('M.f'), text = 'function M.f() return 0 end' })
    eq({ 2, 13, true }, { p.subject.from, p.subject.to, p.subject.whole }, 'no span: the whole definition, as before')
    agent.set_writable(false)
    vim.fn.delete(root, 'rf')
end)

test('replace: a statement in another language — JavaScript, from its own scope model (CART-1932)', function ()
    open()
    local p, st = agent.answer(store, 'txn_plan_replace', { node = idof('g'), target_line = 4, text = '    foo(x, 3);' })
    eq('ok', st, vim.inspect(p.error))
    eq({ 4, 5 }, { p.subject.from, p.subject.to }, 'the multi-line call statement')
    local b, bst = agent.answer(store, 'txn_plan_replace', { node = idof('g'), target_line = 8, text = '    y + 2;' })
    eq('usage', bst, 'an arrow\'s expression body is no statement')
    ok(b.error.reason:find('starts on line 7', 1, true), b.error.reason)
    vim.fn.delete(root, 'rf')
end)

test('replace: a span that is no statement, or outside the definition, or half-given, is a usage error saying why (CART-1932)', function ()
    open()
    local id = idof('M.f')
    for _, c in ipairs({
        { { target_line = 8 }, 'inside a statement that starts on line 7' },
        { { target_line = 6 }, 'inside a statement that starts on line 4' },
        { { target_line = 2 }, 'not a line INSIDE M.f' },
        { { target_line = 13 }, 'belongs to the definition itself' },
        { { from = 1, to = 3 }, 'not a span inside M.f (lines 2..13)' },
        { { from = 12, to = 14 }, 'not a span inside M.f (lines 2..13)' },
        { { from = 5, to = 4 }, 'not a span inside M.f' },
        { { from = 5 }, 'needs both `from` and `to`' },
        { { target_line = 5, from = 5, to = 5 }, 'not both' },
    }) do
        local args = vim.tbl_extend('force', { node = id, text = 'x = 1' }, c[1])
        local a, st = agent.answer(store, 'txn_plan_replace', args)
        eq('usage', st, vim.inspect(c[1]))
        ok(a.error.reason:find(c[2], 1, true), vim.inspect(c[1]) .. ': ' .. a.error.reason)
    end
    vim.fn.delete(root, 'rf')
end)

test('replace: `spans-unchanged` FAILS when a replaced line drifts, passes when it did not (CART-1932)', function ()
    open()
    local rp, PG = require 'cartograph.replace', require 'cartograph.planguards'
    local plan = assert(rp.plan(store, { node = idof('M.f'), from = 5, to = 5, text = '    acc = acc - t[i]' }))
    local function verdict(before)
        for _, v in ipairs(PG.run(store, plan, { ['m.lua'] = before }, { ['m.lua'] = before })) do
            if v.guard == 'spans-unchanged' then return v.verdict end
        end
    end
    eq(PG.PASS, verdict(LUA))
    eq(PG.FAIL, verdict((LUA:gsub('acc = acc %+ t%[i%]', 'acc = acc + 2 * t[i]'))))
    vim.fn.delete(root, 'rf')
end)
