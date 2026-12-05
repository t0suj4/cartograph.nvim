-- CART-1155 (the user's ruling: "(a) carry statement span and parent on the adapter's row terms"): a family whose
-- template claims a REPETITION hole (`?h1...`) could not be rendered — hole_sites walked kids positionally, so every
-- member whose run length differed from the template's read as "the donor and the template disagree on arity", and the
-- hole itself had "no single site". Rows now carry their statement span (`at`), parent row and region (`pol`); one
-- repetition hole among a list's kids aligns head + run + tail, the run's site sound only for whole sibling statements
-- of one block. A run crossing a nesting boundary is refused; an EMPTY run keeps today's refusal (its policy is
-- undecided); context holes stay out of scope.
local clones = require 'cartograph.clones'
local store = require 'cartograph.store'
local ts = require 'cartograph.providers.treesitter'

local function ready()
    return pcall(vim.treesitter.get_string_parser, '', 'lua') and require('cartograph.algebra').available()
end
local function R(l1, c1, l2, c2) return { start = { line = l1, char = c1 }, ['end'] = { line = l2, char = c2 } } end
--- a row term as fn_term makes it: k = 'row', with its span / parent row / region
local function row(name, at, parent, pol) return { k = 'row', kids = { { k = 'name', n = name } }, at = at, parent = parent, pol = pol } end
local function seq(kids) return { k = 'seq', kids = kids } end
local function hole(h, rep) return { k = 'hole', h = h, rep = rep } end
-- template: head `w`, a repetition hole, tail `z`
local T = seq({ row('w'), hole('h1', true), row('z') })

test('repsite: one repetition hole aligns head + run + tail; the run is one span-only site over whole sibling statements (CART-1155)', function ()
    if not ready() then skip 'no lua parser or algebra' end
    -- w; for … do x end; y; z — the run is the `for` (row 2), its body row (3, parent 2) and `y` (4)
    local inst = seq({ row('w', R(1, 2, 1, 5), 0), row('for', R(2, 2, 4, 5), 0), row('x', R(3, 4, 3, 7), 2, 'body'),
        row('y', R(5, 2, 5, 5), 0), row('z', R(6, 2, 6, 5), 0) })
    local sites, why = clones._hole_sites(T, inst)
    ok(sites, tostring(why))
    local s = sites.h1[1]
    eq(3, s.run, 'three rows in the run')
    eq(R(2, 2, 5, 5), s.at, 'from the run\'s first statement to its furthest end')
    eq(nil, s.kids, 'span-only: no extent is ever re-derived from the run\'s leaves')
end)

test('repsite: a run that crosses a nesting boundary is refused — straddling `else`, or leaving a statement half in (CART-1155)', function ()
    if not ready() then skip 'no lua parser or algebra' end
    -- template: head `w`, head `if`, the repetition, tail `z` — the run is whatever follows the `if` row (2)
    local TI = seq({ row('w'), row('if'), hole('h1', true), row('z') })
    -- w; if … then x else y end; z — rows x (body) and y (else) share the parent `if`, told apart by pol
    local straddle = seq({ row('w', R(1, 2, 1, 5), 0), row('if', R(2, 2, 6, 5), 0), row('x', R(3, 4, 3, 7), 2, 'body'),
        row('y', R(5, 4, 5, 7), 2, 'else'), row('z', R(7, 2, 7, 5), 0) })
    local _, why = clones._hole_sites(TI, straddle)
    eq('a repetition run crosses a nesting boundary', why, 'then- and else-rows are not one block')
    -- the run LEAVES the block: x is in the if's body, y back at the function's top level
    local leave = seq({ row('w', R(1, 2, 1, 5), 0), row('if', R(2, 2, 4, 5), 0), row('x', R(3, 4, 3, 7), 2, 'body'),
        row('y', R(5, 2, 5, 5), 0), row('z', R(6, 2, 6, 5), 0) })
    _, why = clones._hole_sites(TI, leave)
    eq('a repetition run crosses a nesting boundary', why, 'a run of rows from two blocks')
    -- (and the same shape inside ONE region is a run: x and x2 both in the if's body)
    local inside = seq({ row('w', R(1, 2, 1, 5), 0), row('if', R(2, 2, 5, 5), 0), row('x', R(3, 4, 3, 7), 2, 'body'),
        row('x2', R(4, 4, 4, 8), 2, 'body'), row('z', R(6, 2, 6, 5), 0) })
    local ins = clones._hole_sites(TI, inside)
    ok(ins and ins.h1, 'two rows of one region are siblings')
    eq(R(3, 4, 4, 8), ins and ins.h1[1].at)
    -- the run ends INSIDE a statement: its last row is a `for`, and the row after (the tail) is that for's body
    local half = seq({ row('w', R(1, 2, 1, 5), 0), row('for', R(2, 2, 4, 5), 0), row('z', R(3, 4, 3, 7), 2, 'body') })
    _, why = clones._hole_sites(T, half)
    eq('a repetition run crosses a nesting boundary', why, 'the tail sits inside the run\'s statement')
end)

test('repsite: a run without statement spans or of non-statement kids is refused; an EMPTY run keeps today\'s refusal (CART-1155)', function ()
    if not ready() then skip 'no lua parser or algebra' end
    local _, why = clones._hole_sites(T, seq({ row('w'), row('x'), row('z') }))
    eq('a repetition run whose rows carry no statement span has no single site', why)
    local _, why2 = clones._hole_sites(seq({ { k = 'name', n = 'f' }, hole('h1', true) }),
        seq({ { k = 'name', n = 'f' }, { k = 'num', v = 1, at = R(0, 0, 0, 1) } }))
    eq('a repetition run of non-statement kids has no single site', why2, 'an expression list is not this ruling\'s')
    local _, why3 = clones._hole_sites(T, seq({ row('w', R(1, 2, 1, 5), 0), row('z', R(2, 2, 2, 5), 0) }))
    ok(tostring(why3):find('empty repetition run', 1, true) and tostring(why3):find('undecided', 1, true),
        'the empty run is NOT rendered: its policy (refuse vs insert after the preceding sibling) is undecided: ' .. tostring(why3))
end)

-- the CART-1618 fixture: four members, runs of 1..4 `log` statements; the template fixes the first and repeats the rest
local function body(n, k, tail, fname)
    local rep = {}
    for j = 1, k do rep[#rep + 1] = ('    log("step", %d)'):format(j) end
    return ([[
function M.f%s(t)
    local acc = 0
    local seen = {}
    for i = 1, #t do acc = acc + t[i] end
    local s = tostring(acc)
    local u = string.%s(s)
    seen[u] = true
%s
    return u .. "%s"
end
]]):format(n, fname or 'upper', table.concat(rep, '\n'), tail)
end
local function project()
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    local fd = assert(io.open(root .. '/a.lua', 'w'))
    fd:write('local M = {}\nlocal function log(...) end\n' .. body(1, 1, 'X') .. body(2, 2, 'X') .. body(3, 3, 'X')
        .. body(4, 4, 'X') .. 'return M\n')
    fd:close()
    store.ingest(ts.extract(root))
    return root
end

test('repsite: a propagated edit reaches members whose runs differ in length, each keeping its own run (CART-1155)', function ()
    if not ready() then skip 'no lua parser or algebra' end
    project()
    local id
    for _, n in ipairs(store.data.nodes) do if n.name == 'M.f2' then id = n.id end end
    for kind, edit in pairs({ value = body(2, 2, 'Y'), template = body(2, 2, 'X', 'lower') }) do
        local plan, why = require('cartograph.propagate').plan(store, { node = id, text = edit, scope = 'all' })
        ok(plan, kind .. ': ' .. tostring(why))
        local _, after = require('cartograph.txn').dryrun(store, plan)
        local a = assert(after['a.lua'], kind)
        for _, m in ipairs({ { 'f3', 3 }, { 'f4', 4 } }) do
            local fn = a:match('function M%.' .. m[1] .. '.-\nend') or ''
            local _, n = fn:gsub('log%("step"', '')
            eq(m[2], n, kind .. ': M.' .. m[1] .. ' keeps its own run of ' .. m[2])
            if kind == 'value' then ok(fn:find('"Y"', 1, true), 'the value edit reached M.' .. m[1]) end
            if kind == 'template' then ok(fn:find('string.lower', 1, true), 'the template edit reached M.' .. m[1]) end
        end
        -- M.f1's run beyond the template's fixed first element is EMPTY: not rendered (the policy is undecided)
        local f1 = a:match('function M%.f1.-\nend') or ''
        ok(f1:find('string.upper', 1, true) and f1:find('"X"', 1, true), kind .. ': M.f1 keeps its old text')
        local named = false
        for _, h in ipairs(require('cartograph.hazard').plain(plan.hazards or {})) do
            if tostring(h.text):find('M.f1', 1, true) and tostring(h.text):find('empty repetition run', 1, true) then named = true end
        end
        ok(named, kind .. ': and says why')
    end
end)

test('repsite: the row spans are the on-demand rows\' only — an extraction\'s cached rows carry none (CART-1155)', function ()
    if not ready() then skip 'no lua parser or algebra' end
    project()
    local n
    for _, x in ipairs(store.data.nodes) do if x.name == 'M.f2' then n = x end end
    local raw = ts.extract(vim.fn.fnamemodify(store.abs(n.file), ':h'))
    for _, x in ipairs(raw.nodes) do
        for _, st in ipairs((x.flow or {}).stmts or {}) do eq(nil, st.at, 'no span on ' .. x.id) end
    end
    local eo = require('cartograph.expr').of(store, n.id)
    ok(eo.fl.stmts[1].at, 'while expr.of\'s rows carry it')
end)
