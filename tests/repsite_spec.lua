-- CART-1155 (the user's ruling: "(a) carry statement span and parent on the adapter's row terms"): a family whose
-- template claims a REPETITION hole (`?h1...`) could not be rendered — hole_sites walked kids positionally, so every
-- member whose run length differed from the template's read as "the donor and the template disagree on arity", and the
-- hole itself had "no single site". Rows now carry their statement span (`at`), parent row and region (`pol`); one
-- repetition hole among a list's kids aligns head + run + tail, the run's site sound only for whole sibling statements
-- of one block. A run crossing a nesting boundary is refused; context holes stay out of scope. An EMPTY run is the
-- decider's (the ruling of 14:04: "emit the candidate insertion positions … as reviewable nodes with their evidence; the
-- decider picks, even when there is only one"): it answers candidates, and a chosen ANCHOR cuts every member's run.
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

test('repsite: a run without statement spans or of non-statement kids is refused (CART-1155)', function ()
    if not ready() then skip 'no lua parser or algebra' end
    local _, why = clones._hole_sites(T, seq({ row('w'), row('x'), row('z') }))
    eq('a repetition run whose rows carry no statement span has no single site', why)
    local _, why2 = clones._hole_sites(seq({ { k = 'name', n = 'f' }, hole('h1', true) }),
        seq({ { k = 'name', n = 'f' }, { k = 'num', v = 1, at = R(0, 0, 0, 1) } }))
    eq('a repetition run of non-statement kids has no single site', why2, 'an expression list is not this ruling\'s')
end)

test('repsite: an EMPTY run answers its candidate positions with evidence — no refusal, no pick; an anchor makes it a zero-width site (CART-1155)', function ()
    if not ready() then skip 'no lua parser or algebra' end
    -- a; w; z — the block's first statement `a`, the head `w`, the tail `z`: nothing between w and z
    local inst = seq({ row('a', R(0, 2, 0, 5), 0), row('w', R(1, 2, 1, 5), 0), row('z', R(2, 2, 2, 5), 0) })
    local TA = seq({ row('a'), row('w'), hole('h1', true), row('z') })
    local sites, why, c = clones._hole_sites(TA, inst)
    eq(nil, sites); ok(tostring(why):find('decider', 1, true), tostring(why))
    eq('h1', c.hole)
    local by = {}
    for _, x in ipairs(c.candidates) do by[x.anchor] = x end
    eq(R(1, 5, 1, 5), by['after-preceding'].at, 'after w')
    eq(R(2, 2, 2, 2), by['before-following'].at, 'before z')
    eq(R(0, 2, 0, 2), by['block-start'].at, 'before the block\'s first statement')
    eq(2, by['after-preceding'].evidence.preceding.row, 'the evidence names the rows')
    eq(3, by['before-following'].evidence.following.row)
    -- the decider's answer: one anchor, a zero-width site there
    local s2 = assert(clones._hole_sites(TA, inst, { h1 = 'before-following' }))
    eq(R(2, 2, 2, 2), s2.h1[1].at); eq(0, s2.h1[1].run)
    local _, w2 = clones._hole_sites(TA, inst, { h1 = 'sideways' })
    eq('unknown anchor sideways', w2)
end)

test('repsite: an anchor cuts a NON-empty run with its separator on the anchored side; block-start only where the run opens its block (CART-1155)', function ()
    if not ready() then skip 'no lua parser or algebra' end
    local inst = seq({ row('w', R(1, 2, 1, 5), 0), row('x', R(2, 2, 2, 5), 0), row('y', R(3, 2, 3, 5), 0), row('z', R(4, 2, 4, 5), 0) })
    eq(R(1, 5, 3, 5), assert(clones._hole_sites(T, inst, { h1 = 'after-preceding' })).h1[1].at, 'from w\'s end')
    eq(R(2, 2, 4, 2), assert(clones._hole_sites(T, inst, { h1 = 'before-following' })).h1[1].at, 'to z\'s start')
    local _, why = clones._hole_sites(T, inst, { h1 = 'block-start' })
    eq('the run does not open its block', why, 'w precedes it in the same block')
    -- the run OPENS the if's body: block-start cuts it like before-following
    local TI = seq({ row('if'), hole('h1', true), row('z') })
    local opens = seq({ row('if', R(1, 2, 5, 5), 0), row('x', R(2, 4, 2, 7), 1, 'body'), row('z', R(3, 4, 3, 7), 1, 'body') })
    eq(R(2, 4, 3, 4), assert(clones._hole_sites(TI, opens, { h1 = 'block-start' })).h1[1].at)
    local _, nop = clones._hole_sites(TI, opens, { h1 = 'after-preceding' })
    eq('the run has no preceding statement in its block to hang after', nop, 'the `if` is its parent, not a sibling to hang after')
    local rel = assert(clones._hole_sites(TI, opens)).h1[1].rel
    eq({ ['before-following'] = true, ['block-start'] = true }, rel, 'where this member places its run: the evidence for as-members')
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
        -- M.f1's run beyond the template's fixed first element is EMPTY: not rendered until the decider picks a position
        local f1 = a:match('function M%.f1.-\nend') or ''
        ok(f1:find('string.upper', 1, true) and f1:find('"X"', 1, true), kind .. ': M.f1 keeps its old text')
        local cands = {}
        for _, h in ipairs(plan.hazards or {}) do
            if h.kind == 'propagate-placement' then
                eq('decision', h.class, 'a decision, never a refusal')
                eq('M.f1', h.evidence.member)
                local anchor = h.fix.args.anchors.h1
                ok(anchor, 'its fix re-plans with an anchor')
                cands[(h.evidence.origin or 'position') .. ':' .. anchor] = h.evidence
            end
        end
        for _, k in ipairs({ 'position:after-preceding', 'position:before-following', 'position:block-start' }) do
            ok(cands[k], kind .. ': candidate ' .. k)
        end
        local am = cands['as-members:after-preceding']
        ok(am and #am.evidence.members == 3 and am.evidence.counts['after-preceding'] == 3,
            kind .. ': where the other members place their runs, with each member\'s fit: ' .. vim.inspect(am and am.evidence))
    end
end)

test('repsite: the decider\'s anchor renders the empty-run member too, layout intact; block-start refuses where no run opens its block (CART-1155)', function ()
    if not ready() then skip 'no lua parser or algebra' end
    project()
    local id
    for _, n in ipairs(store.data.nodes) do if n.name == 'M.f2' then id = n.id end end
    local want = body(1, 1, 'X', 'lower')
    for _, anchor in ipairs({ 'after-preceding', 'before-following' }) do
        local plan = assert(require('cartograph.propagate').plan(store, { node = id, text = body(2, 2, 'X', 'lower'), scope = 'all',
            anchors = { h1 = anchor } }))
        eq(0, #(plan.hazards or {}), anchor .. ': every member renders: ' .. vim.inspect(require('cartograph.hazard').plain(plan.hazards or {})))
        local _, after = require('cartograph.txn').dryrun(store, plan)
        eq(want, (after['a.lua']:match('function M%.f1.-\nend\n')), anchor .. ': M.f1 byte for byte — its one log kept, no blank line')
        local f4 = after['a.lua']:match('function M%.f4.-\nend\n')
        eq(body(4, 4, 'X', 'lower'), f4, anchor .. ': M.f4 byte for byte')
    end
    local plan = assert(require('cartograph.propagate').plan(store, { node = id, text = body(2, 2, 'X', 'lower'), scope = 'all',
        anchors = { h1 = 'block-start' } }))
    local refused = 0
    for _, h in ipairs(require('cartograph.hazard').plain(plan.hazards or {})) do
        if tostring(h.text):find('does not open its block', 1, true) then refused = refused + 1 end
    end
    eq(3, refused, 'no member\'s run opens its block: each refuses, by name')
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

test('repsite: render splices a MULTI-LINE span by offset; partially overlapping spans refuse (CART-1155)', function ()
    -- (the first cut refused any span over two lines: an anchored run always is one)
    local src = 'local a = 1\nlocal b = 2\nlocal c = 3'
    local tmpl = { alignable = true, unkeyed = 0, donor = { at = R(0, 0, 2, 11) },
        varying = { k1 = { at = R(0, 11, 1, 11), hole = 'h1', kind = 'seq' } } }
    eq('local a = 1\nlocal c = 3', (clones.render(tmpl, { k1 = '' }, src, { unverified = true })), 'a run with its separator, removed')
    eq('local a = 1\nlocal x = 9\nlocal y = 8\nlocal c = 3',
        (clones.render(tmpl, { k1 = '\nlocal x = 9\nlocal y = 8' }, src, { unverified = true })), 'and replaced by two statements')
    local bad = { alignable = true, unkeyed = 0, donor = { at = R(0, 0, 0, 10) },
        varying = { a = { at = R(0, 0, 0, 5), hole = 'h1' }, b = { at = R(0, 3, 0, 8), hole = 'h2' } } }
    local r, why = clones.render(bad, { a = 'X', b = 'Y' }, 'abcdefghij', { unverified = true })
    eq(nil, r); eq('two hole spans overlap', why)
end)
