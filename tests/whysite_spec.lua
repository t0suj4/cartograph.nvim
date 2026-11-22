-- CART-2270 (row 12 of the agent question set; the user's decision in CART-2260): `why` at a call site says where the
-- fact came from — observed / derived / supplied (CHARTER.md) — the SITE's rung and the rule that put the target there.
-- An edge's tier is the strongest flag over every site of its caller -> target, so before this a pinned site's `decl`
-- made its unpinned sibling read `declared`, and a pinned site beside a proven one read `proven`: the one thing CART-0610
-- exists to forbid (a fact a person typed on the rung the code proved).

local ts = require 'cartograph.providers.treesitter'
local A = require 'cartograph.agent'

-- one function, two sites to one target: line 5 resolves from the source, line 6 is dynamic and PINNED
local SRC = 'local M = {}\nfunction M.target() return 1 end\nlocal handlers = { go = M.target }\nfunction M.user(k)\n'
    .. '  M.target()\n  return handlers[k]()\nend\nreturn M\n'

local function graph(mark_edge)
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    local fd = assert(io.open(root .. '/a.lua', 'w')); fd:write(SRC); fd:close()
    require('cartograph.config').pins = { { file = 'a.lua', line = 6, to = 'M.target' } }
    local data = ts.extract(root)
    local st = require('cartograph.xlang').link(data)
    require('cartograph.config').pins = nil
    assert(st.pinned == 1, 'the pin attached')
    if mark_edge then
        for _, e in ipairs(data.edges) do if e.kind == 'ref' and e.to:match('M%.target') then mark_edge(e) end end
    end
    local store = require 'cartograph.store'
    store.ingest(data)
    vim.fn.delete(root, 'rf')
    return store
end
local function site(store, line)
    local r = A.answer(store, 'why', { file = 'a.lua', line = line })
    for _, row in ipairs(r.result or {}) do if row.kind == 'call' then return row end end
end
local function brief(row)
    return { tier = row.tier, origin = row.origin, rule = row.rule, basis = row.basis }
end

test('why: a pinned site is SUPPLIED and its unpinned sibling is not, though they share one edge (CART-2270)', function ()
    local store = graph()
    eq({ tier = 'matched', origin = 'derived', rule = 'base', basis = 'site' }, brief(site(store, 5)),
        'the source-resolved site: the decl flag on the shared edge is its sibling\'s')
    eq('declared', site(store, 5).edge_tier, 'and the edge\'s own rung is named beside it')
    local p = site(store, 6)
    eq({ tier = 'declared', origin = 'supplied', rule = 'config.pins', basis = 'site' }, brief(p))
    eq({ { kind = 'supplied', rule = 'config.pins', by = 'person' },
        { kind = 'resolved', rule = 'config.pins', rung = 'declared', basis = 'site' } }, p.reasons)
end)

test('why: a config.pins-supplied site never lands on the PROVEN rung, even when its edge is proven (CART-0610 / CART-2270)', function ()
    local store = graph(function (e) e.proven = true end) -- (an oracle proved the static site's call: the edge is proven)
    local p = site(store, 6)
    eq({ tier = 'declared', origin = 'supplied', rule = 'config.pins', basis = 'site' }, brief(p))
    eq('proven', p.edge_tier, 'the edge is proven — not this site')
    eq({ tier = 'proven', origin = 'derived', rule = 'base', basis = 'edge' }, brief(site(store, 5)),
        'the unpinned site takes the edge\'s rung, and says the basis is the edge')
end)

test('why: a hedged site is supplied by its rule; refused and frontier sites name an unknown origin (CART-2270)', function ()
    local store = graph()
    local lsp = require 'cartograph.lsp'
    local fn, to = 'a.lua::M.user@3', 'a.lua::M.target@1'
    local h = lsp.why_call(store, { fn = fn, to = to, callee = 'x', prov = 'loader', hedge = { rule = 'loader-name' } })
    eq({ 'hedged', 'supplied', 'loader-name' }, { h.status, h.origin, h.rule })
    eq({ kind = 'hedge', rule = 'loader-name' }, h.reasons[1])
    local r = lsp.why_call(store, { fn = fn, callee = 'x', refused = { rule = 'ambiguous', n = 3 } })
    eq({ 'refused', 'unknown', 'ambiguous' }, { r.status, r.origin, r.rule })
    eq({ { kind = 'refused', rule = 'ambiguous', candidates = 3 } }, r.reasons)
    local f = lsp.why_call(store, { fn = fn, callee = 'x' })
    eq({ 'frontier', 'unknown' }, { f.status, f.origin })
    eq({ { kind = 'frontier' } }, f.reasons)
end)

test('tier: every rung says where its fact came from, in the charter\'s vocabulary (CART-2270)', function ()
    local tier, V = require 'cartograph.tier', require 'cartograph.validate'
    for _, rung in ipairs(tier.LADDER) do
        ok(V.ORIGINS[rung.origin], rung.name .. ' has an origin: ' .. tostring(rung.origin))
        eq(rung.origin, tier.ORIGIN[rung.name])
    end
    eq('supplied', tier.ORIGIN.declared)
    eq('supplied', tier.ORIGIN.inferred, 'a unique-name guess is a RULE\'s choice from a set, not a computation')
    eq('observed', tier.ORIGIN.confirmed)
end)

test('tier.site: what the RECORD says decides before the edge\'s strongest flag (CART-2270)', function ()
    local tier = require 'cartograph.tier'
    eq({ 'declared', 'site' }, { tier.site({ pin = true }, 'proven') })
    eq({ 'confirmed', 'site' }, { tier.site({ conf = true }, 'proven') }, 'a run saw THIS site')
    -- (an unpinned site under a `declared` edge: the decl is a sibling's, so the edge's other flags are inferred or none)
    eq({ 'inferred', 'site' }, { tier.site({ inferred = true }, 'declared') })
    eq({ 'matched', 'site' }, { tier.site({}, 'declared') })
    eq({ 'xlang', 'edge' }, { tier.site({}, 'xlang') }, 'otherwise the edge stands, and says so')
end)

test('why: a call that leaves the tree is EXTERNAL with its reason, not a frontier (CART-2270)', function ()
    local store = graph()
    local lsp = require 'cartograph.lsp'
    local e = lsp.why_call(store, { callee = 'print', ext = { disp = 'external', why = 'no-def' } })
    eq({ 'external', 'derived', 'no-def' }, { e.status, e.origin, e.rule })
    eq({ { kind = 'external', rule = 'no-def' } }, e.reasons)
    local g = lsp.why_call(store, { callee = 'getAttribute', ext = { disp = 'external', why = 'stdlib', inferred = true } })
    eq({ 'external', 'supplied', 'stdlib' }, { g.status, g.origin, g.rule }, 'a unique-owner guess is a rule\'s choice')
    local u = lsp.why_call(store, { callee = 'f', ext = { disp = 'frontier', why = 'unread-file' } })
    eq({ 'frontier', 'unknown', 'unread-file' }, { u.status, u.origin, u.rule })
    -- and through the agent, on a real extraction: `print` and `require` were "nothing was concluded"
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    local fd = assert(io.open(root .. '/b.lua', 'w')); fd:write('local function f()\n  print(require("x"))\nend\nreturn f\n'); fd:close()
    local st2 = require 'cartograph.store'
    st2.ingest(ts.extract(root))
    vim.fn.delete(root, 'rf')
    local r = A.answer(st2, 'why', { file = 'b.lua', line = 2 })
    local got, notes = {}, {}
    for _, row in ipairs(r.result) do if row.kind == 'call' then got[#got + 1] = row.callee .. ':' .. row.status .. ':' .. row.origin end end
    for _, n in ipairs(r.notes or {}) do notes[#notes + 1] = n.kind end
    eq({ 'print:external:derived', 'require:external:derived' }, got)
    eq({ 'line-mode' }, notes, 'no frontier-is-the-answer note for an external call')
end)
