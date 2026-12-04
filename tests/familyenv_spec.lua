-- CART-1618: a near-clone family whose template claims a REPETITION (`?h1...` with domain `@h1.elem{0,}`) names its unit
-- in the generalizer's env. clones dropped that env, so the family could not instantiate, match or classify its own
-- members, and a propagation was refused for the wrong reason ("unresolved @h1.elem"). The family carries its own env
-- (one per family, never merged — CART-1606) and every consumer passes it.
local store = require 'cartograph.store'
local ts = require 'cartograph.providers.treesitter'
local clones = require 'cartograph.clones'
local propagate = require 'cartograph.propagate'

local function ready()
    return pcall(vim.treesitter.get_string_parser, '', 'lua') and require('cartograph.algebra').available()
end

--- a member with `k` copies of one statement: four members, four run lengths — the family's template claims a repetition
local function body(n, k, tail)
    local rep = {}
    for j = 1, k do rep[#rep + 1] = ('    log("step", %d)'):format(j) end
    return ([[
function M.f%s(t)
    local acc = 0
    local seen = {}
    for i = 1, #t do acc = acc + t[i] end
    local s = tostring(acc)
    local u = string.upper(s)
    seen[u] = true
%s
    return u .. "%s"
end
]]):format(n, table.concat(rep, '\n'), tail)
end
local function project(tail)
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    local fd = assert(io.open(root .. '/a.lua', 'w'))
    fd:write('local M = {}\nlocal function log(...) end\n' .. body(1, 1, tail) .. body(2, 2, tail) .. body(3, 3, tail)
        .. body(4, 4, tail) .. 'return M\n')
    fd:close()
    store.ingest(ts.extract(root))
    return root
end

test('families: a family whose template claims a repetition carries its env, and rebuilds every member with it (CART-1618)', function ()
    if not ready() then skip 'no lua parser or algebra' end
    project('X')
    local A = require('cartograph.algebra').load()
    local r = assert(clones.families(store, {}))
    eq(1, #r.families)
    local f = r.families[1]
    eq(4, #f.members)
    local rep = false
    for _, e in pairs(f.template.holes) do if A.show_domain(e.domain):find('@', 1, true) then rep = true end end
    ok(rep, 'the fixture\'s template claims a repetition (a unit named in the env): ' .. A.show(f.template.body):sub(1, 120))
    ok(f.env and f.env.defs, 'the family carries the generalizer\'s env')
    local without = 0
    for i = 1, #f.members do
        local b = A.instantiate(f.template, f.values[i], f.env)
        ok(b.ok, 'member ' .. i .. ' instantiates with the env')
        if not A.instantiate(f.template, f.values[i]).ok then without = without + 1 end
    end
    ok(without > 0, 'and the env is what makes it work: without it ' .. without .. ' members refuse')
    -- the focused query carries it too
    local ff = assert(clones.family_of(store, f.members[2].id))
    ok(ff.env and ff.env.defs, 'family_of carries the env')
end)

test('propagate: a repetition family is no longer refused as "unresolved @h1.elem" (CART-1618)', function ()
    if not ready() then skip 'no lua parser or algebra' end
    project('X')
    local id
    -- (the edit is made on M.f2: its run is NOT the template's fixed first element, so classifying it needs @h1.elem)
    for _, n in ipairs(store.data.nodes) do if n.name == 'M.f2' then id = n.id end end
    local plan, why = propagate.plan(store, { node = id, text = body(2, 2, 'Y'), scope = 'all' })
    ok(plan, tostring(why))
    for _, h in ipairs(require('cartograph.hazard').plain(plan.hazards or {})) do
        ok(not tostring(h.text):find('unresolved @', 1, true), 'a member is refused for the dropped env: ' .. tostring(h.text))
    end
end)

test('family_edit / family_steps: a template edit migrates every member of a repetition family (CART-1618)', function ()
    if not ready() then skip 'no lua parser or algebra' end
    project('X')
    local f = assert(clones.families(store, {})).families[1]
    -- dig the tail literal "X" into a hole: the repetition stays, so migrating a member through it needs @h1.elem
    local path
    local function walk(t, p)
        if path then return end
        if t.k == 'lit' and t.v == 'str:"X"' then path = p; return end
        for i, c in ipairs(t.kids or {}) do
            local q = {}; for j, x in ipairs(p) do q[j] = x end; q[#q + 1] = i
            walk(c, q)
        end
    end
    walk(f.template.body, {})
    ok(path, 'the tail literal is in the template')
    local r, why = clones.family_edit(f, { edit = 'dig', path = path, h = 'hX' })
    ok(r, tostring(why))
    eq(4, #r.kept, 'every member migrates')
    eq(0, #r.dropped, 'none is dropped for want of the unit\'s definition')
    local edits = r.template.edits or {}
    local last = edits[#edits]
    ok(last and last.op, 'the dig is recorded on the template')
    local steps, swhy = clones.family_steps(f, { last })
    ok(steps, tostring(swhy))
    eq(4, #(steps[1].kept or {}), 'replayed as a recorded edit, it keeps every member too')
end)
