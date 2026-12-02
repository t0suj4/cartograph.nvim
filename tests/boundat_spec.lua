-- CART-1001: what is bound AT A LINE. USER: "Maybe the algebra's scope could help."
--
-- ★★★ THE POINT IS THAT A FLAT SET CANNOT ANSWER THIS. Lua's `local` is the algebra's
-- SEQUENTIAL LET — the right-hand side in the scope before the binding, a new scope
-- after it — so the chunk scope of a long file declares nothing and what is bound is a
-- property OF A POSITION. `va.params`, `file_locals` and a function's `locals` set are
-- all lists, and a list cannot say "bound here and not three lines up".

local B = require 'cartograph.boundat'
local ts = require 'cartograph.providers.treesitter'
local store = require 'cartograph.store'
local clones = require 'cartograph.clones'
local cx = require 'cartograph.cloneextract'

local function ready()
    return pcall(vim.treesitter.language.add, 'lua')
end

local SRC = table.concat({
    "local at = require 'cartograph.at'",     -- 0
    'local M = {}',                           -- 1
    '',                                       -- 2
    'local function contains(outer, inner)',  -- 3
    '  local lo = at.sl(outer)',              -- 4
    '  local hp1 = lo + 1',                   -- 5
    '  return hp1 <= inner',                  -- 6
    'end',                                    -- 7
    '',                                       -- 8
    'local function other(p)',                -- 9
    '  local zed = p + 1',                    -- 10
    '  return zed',                           -- 11
    'end',                                    -- 12
    'return M',                               -- 13
}, '\n') .. '\n'

test('★★★ the same name is bound at one line and free at another', function ()
    if not ready() then return end
    local h, why = B.of(SRC, 'p.lua')
    ok(h, 'the scope graph builds: ' .. tostring(why))
    if not h then return end
    ok(h.nrefs > 0, 'and it located references in the source')
    eq(true, (B.is_bound(h, 6, 'hp1')))    -- inside `contains`, after its declaration
    eq(false, (B.is_bound(h, 11, 'hp1')))  -- inside `other`, where it never existed
    -- and the mirror: `zed` is declared at 10, so it is free at 6
    eq(false, (B.is_bound(h, 6, 'zed')))
    eq(true, (B.is_bound(h, 11, 'zed')))
end)

test('the answer is a CLASS, not a boolean — shadowing a library name is legal', function ()
    if not ready() then return end
    local h = B.of(SRC, 'p.lua')
    if not h then return end
    local _, lex = B.is_bound(h, 6, 'lo');    eq('lexical', lex)
    local _, mod = B.is_bound(h, 6, 'at');    eq('module', mod)
    local _, lib = B.is_bound(h, 6, 'table'); eq('library', lib)
    -- ⚠ so `fresh` may hand back a library name: shadowing `table` inside a helper is
    -- legal Lua, and refusing it would make this stricter than the language.
    eq('table', B.fresh(h, 6, 'table'))
end)

test('fresh() steps past a bound name and past names the caller is about to mint', function ()
    if not ready() then return end
    local h = B.of(SRC, 'p.lua')
    if not h then return end
    eq('hp1', B.fresh(h, 11, 'hp1'))                       -- free in `other`
    eq('hp12', B.fresh(h, 6, 'hp1'))                       -- taken in `contains`
    -- ⚠ NAMES NOT YET ON DISK. A caller minting hp1..hpN must not hand out one twice,
    -- and the graph cannot know about a name that has not been written.
    eq('hp13', B.fresh(h, 6, 'hp1', { hp12 = true }))
end)

test('★★ the RANGE form: a body local shadows a parameter, so the range decides', function ()
    if not ready() then return end
    local h = B.of(SRC, 'p.lua')
    if not h then return end
    -- asked at the function's FIRST line alone, `hp1` looks free…
    eq(false, (B.is_bound(h, 3, 'hp1')))
    -- …but a parameter is in scope for the WHOLE body, and line 5 binds it
    eq(true, (B.is_bound(h, 3, 'hp1', 7)))
    eq('hp12', B.fresh(h, 3, 'hp1', nil, 7))
end)

test('it refuses by name where it cannot answer', function ()
    if not ready() then return end
    local h, why = B.of(42, 'p.lua')
    eq(nil, h)
    ok(why:match('not source text'), tostring(why))
    local h2, why2 = B.of('local x = = =\n', 'p.lua')
    -- an unreadable source is an ANSWER, not a default: a caller that got `nil` here
    -- must not mint a name as though nothing were bound.
    if not h2 then ok(why2 and #why2 > 0, 'and it says why: ' .. tostring(why2)) end
end)

test('★★★ the consumer: a donor already using `hp1` FRESHENS instead of refusing', function ()
    if not ready() then return end
    -- ⚠ THE WITNESS IS OURS. `top_sequence_extracted` — a function the extractor itself
    -- generated — is the only one in the tree with a parameter named `hp1`, so the verb
    -- refused its own output. This fixture is that shape.
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    local fd = assert(io.open(root .. '/m.lua', 'w'))
    fd:write('local M = {}\n\n'
        .. 'local function fmt_a(x, hp1)\n  local y = prep(x)\n  local z = norm(y)\n'
        .. "  local w = encode(z, 'json')\n  local o = wrap(w, hp1)\n  return o\nend\n\n"
        .. 'local function fmt_b(a, hp1)\n  local b = prep(a)\n  local c = norm(b)\n'
        .. "  local d = encode(c, 'yaml')\n  local e = wrap(d, hp1)\n  return e\nend\n\nreturn M\n")
    fd:close()
    store.ingest(ts.extract(root))
    local id
    for _, n in ipairs(store.data.nodes) do
        if n.name and n.name:match('fmt_a') and n.kind == 'function' then id = n.id end
    end
    local p = id and clones.near_of(store, id, { max_dist = 2, min_rows = 4, min_shared = 3 })[1]
    ok(p, 'the fixture is a near pair')
    if not p then return end
    local plan, why = cx.plan(store, p)
    ok(plan, 'it plans rather than refusing over a name: ' .. tostring(why))
    if not plan then return end
    -- the minted parameter stepped past the donor's own `hp1`
    local txt = {}
    for _, fe in pairs(plan.files or {}) do
        for _, op in ipairs(fe.ops or {}) do
            for _, l in ipairs(op.new or {}) do txt[#txt + 1] = l end
        end
    end
    local blob = table.concat(txt, '\n')
    ok(blob:match('hp12'), 'the helper binds a freshened name:\n' .. blob)
end)

test('★★★ binds_in: TERM-PATH CONTAINMENT sees the body locals the scope route cannot', function ()
    if not ready() then return end
    local h = B.of(SRC, 'p.lua')
    if not h then return end
    -- `contains` spans lines 3..7 and binds `lo` and `hp1` in its body
    eq(true,  (B.binds_in(h, 3, 'lo')))
    eq(true,  (B.binds_in(h, 3, 'hp1')))
    eq(true,  (B.binds_in(h, 3, 'outer')))   -- a parameter
    eq(false, (B.binds_in(h, 3, 'zed')))     -- belongs to `other`
    -- and the mirror, from the other function
    eq(true,  (B.binds_in(h, 9, 'zed')))
    eq(false, (B.binds_in(h, 9, 'hp1')))
    -- ⚠ AN UPVALUE IS NOT A BODY BINDING. `at` is a file-local the body READS; it is not
    -- declared inside, so containment says false — which is the right answer for
    -- "may I name a parameter `at`" only together with the caller's own free-name check.
    eq(false, (B.binds_in(h, 3, 'at')))
end)

test('fn_path refuses rather than answering "nothing is bound"', function ()
    if not ready() then return end
    local h = B.of(SRC, 'p.lua')
    if not h then return end
    -- ⚠ THE DIRECTION MATTERS: a wrong "nothing is bound" MINTS A COLLIDING NAME, so the
    -- construction checks that the path it derives contains the function's own
    -- parameters and refuses by name when it does not.
    local path, why = B.fn_path(h, 0)
    eq(nil, path)
    ok(why and why:match('no function declaration'), tostring(why))
end)

test('fresh_by_path steps past a body local, not just a parameter', function ()
    if not ready() then return end
    local h = B.of(SRC, 'p.lua')
    if not h then return end
    -- `hp1` is a BODY LOCAL of `contains` — invisible to a parameter list and to the
    -- function's entry scope, and exactly what this construction exists to catch.
    eq('hp12', B.fresh_by_path(h, 3, 'hp1'))
    eq('hp1',  B.fresh_by_path(h, 9, 'hp1'))
end)

-- ── CART-1002: THE FLOW TIER — one seam, two evidence sources, every answer says which ─────────────────────────
local function extract_dir(files)
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    for name, src in pairs(files) do
        local fd = assert(io.open(root .. '/' .. name, 'w')); fd:write(src); fd:close()
    end
    store.ingest(ts.extract(root))
    return root -- (kept until the test ends: expr re-reads the source from disk)
end
local function fid(name)
    for _, n in ipairs(store.data.nodes) do
        if n.name == name and (n.kind == 'function' or n.kind == 'method') then return n.id end
    end
end
local JS = table.concat({
    'function f(p) {',
    '  const q = p + 1;',
    '  for (const it of items) { use(it); }',
    '  const arrow = (ap) => { const al = ap; return al; };',
    '  return q;',
    '}',
    '' }, '\n')

test('boundat: the flow tier sees a function\'s bindings in any language, nested functions included (CART-1002)', function ()
    if not parser_available('javascript') then skip 'no javascript parser' end
    local root = extract_dir({ ['f.js'] = JS })
    local h, why = B.flow_of(store, fid('f'))
    ok(h, tostring(why))
    eq('flow', h.tier)
    for _, n in ipairs({ 'p', 'q', 'it', 'arrow', 'ap', 'al' }) do
        ok(h.names[n], n .. ' is seen bound: ' .. vim.inspect(vim.tbl_keys(h.names)))
    end
    local b, how = B.binds_in(h, 0, 'al')
    ok(b and how == 'flow', 'a nested arrow\'s local is bound inside f')
    b, how = B.binds_in(h, 0, 'zzz')
    ok(not b and how == 'not seen', 'absence is NOT SEEN, never `unbound`')
    eq('q2', B.fresh_by_path(h, 0, 'q'), 'a mint moves past a seen binding')
    vim.fn.delete(root, 'rf')
    -- (a loop variable the flow rows record as a USE, never a def — lua's `for` — comes from the spec's binders)
    if ready() then
        root = extract_dir({ ['g.lua'] = 'local function g(t)\n  for k, v in pairs(t) do print(k, v) end\n  for i = 1, 3 do end\nend\n' })
        local lh = B.flow_of(store, fid('g'))
        ok(lh and lh.names.k and lh.names.v and lh.names.i, 'lua loop variables: ' .. vim.inspect(lh and vim.tbl_keys(lh.names)))
        vim.fn.delete(root, 'rf')
    end
end)

test('boundat: a caller demands a tier, and a scope-only query refuses a flow handle by name (CART-1002)', function ()
    if not parser_available('javascript') then skip 'no javascript parser' end
    local root = extract_dir({ ['f.js'] = JS })
    local h, why = B.for_fn(store, fid('f'))
    eq(nil, h, 'the default demand is the scope tier, and without the source javascript gets no scope graph')
    ok(why and why:find('demands scope', 1, true), tostring(why))
    h = B.for_fn(store, fid('f'), { accept = 'flow' })
    eq('flow', h and h.tier, 'a caller that accepts flow gets it')
    for _, q in ipairs({
        { 'fn_path', function () return B.fn_path(h, 0) end },
        { 'fn_scope', function () return B.fn_scope(h, 'f') end },
        { 'fresh_in', function () return B.fresh_in(h, 'f', 'x') end },
        { 'fresh', function () return B.fresh(h, 0, 'x') end },
        { 'is_bound', function () return B.is_bound(h, 0, 'q') end },
    }) do
        local r, w = q[2]()
        ok(not r and tostring(w):find('`' .. q[1] .. '` needs the scope tier', 1, true), q[1] .. ': ' .. tostring(w))
    end
    local _, uw = B.uses(h, nil, 'q')
    ok(uw and uw:find('`uses` needs the scope tier', 1, true), 'uses refuses too')
    eq(nil, B.scope_at(h, 0), 'scope_at answers nothing on a flow handle')
    vim.fn.delete(root, 'rf')
end)

test('boundat: for_fn hands a lua function the scope tier when it has the source (CART-1002)', function ()
    if not ready() then skip 'no lua parser' end
    local root = extract_dir({ ['m.lua'] = SRC })
    local h = B.for_fn(store, fid('contains'), { src = SRC })
    eq('scope', h and h.tier, 'lua with its source: the scope graph')
    ok(B.binds_in(h, 3, 'hp1'), 'and it answers by path containment')
    vim.fn.delete(root, 'rf')
end)

-- ── CART-2371: JAVASCRIPT'S SCOPE TIER — the template table, with HOISTING ──────────────────────────────────────
-- (the CART-1002 experiment's fixture: 9 declarations, 11 references. On Lua's four regions 9 resolved; the two
-- misses were hoisting — `helper` called before its function declaration, `var w` used after the block it is in)
local JS11 = table.concat({
    'function outer(a, b, c, p) {',
    '  const q = a + b + c + p;',
    '  helper();',
    '  function helper() {}',
    '  if (q) {',
    '    var v = q;',
    '    var w = v;',
    '    v;',
    '  }',
    '  return w;',
    '}',
    'outer();',
    '' }, '\n')
local function js_census(src)
    local A = require('cartograph.algebra').load()
    local t = assert(require('cartograph.algebraread').read(src, 'javascript'))
    local G = A.scope_graph_from_templates(t, A.SCOPE_TEMPLATES.javascript, nil, { file = 'f' })
    local nd, by = 0, {}
    for _ in pairs(G.decls) do nd = nd + 1 end
    local n, resolved = 0, 0
    for id, r in pairs(G.refs) do
        if r.kind ~= 'probe' then
            n = n + 1
            local cls = A.resolution_class(G, A.resolve_through(G, id))
            if cls ~= 'unresolved' then resolved = resolved + 1 end
            by[r.name] = by[r.name] or {}
            table.insert(by[r.name], cls)
        end
    end
    return nd, n, resolved, by
end

test('boundat: javascript\'s scope mapping resolves all 11 references, hoisting included (CART-2371)', function ()
    if not parser_available('javascript') then skip 'no javascript parser' end
    local nd, n, resolved, by = js_census(JS11)
    eq(9, nd, 'declarations')
    eq(11, n, 'references')
    eq(11, resolved, 'every reference resolves: ' .. vim.inspect(by))
    eq({ 'lexical' }, by.helper, 'a function declaration is visible before its statement')
    eq({ 'lexical' }, by.w, 'a var escapes the block it is written in')
end)

test('boundat: hoisting stops where javascript stops it (CART-2371)', function ()
    if not parser_available('javascript') then skip 'no javascript parser' end
    local _, _, _, by = js_census('x;\nlet x = 1;\n')
    eq({ 'unresolved' }, by.x, 'a let is NOT hoisted: read before its declaration it is not that binding')
    _, _, _, by = js_census('function f() {\n  var z = 1;\n}\nz;\n')
    eq({ 'unresolved' }, by.z, 'a var hoists to its FUNCTION, not past it')
    _, _, _, by = js_census('{\n  function g() {}\n}\ng();\n')
    eq({ 'unresolved' }, by.g, 'a function declaration hoists to its BLOCK')
end)

test('boundat: a javascript file gets the scope tier from its source (CART-2371)', function ()
    if not parser_available('javascript') then skip 'no javascript parser' end
    local h, why = B.of(JS11, 'f.js', 'javascript')
    ok(h, tostring(why))
    eq('scope', h.tier)
    ok(B.binds_in(h, 1, 'w'), 'w is bound inside outer — hoisted from its block')
    ok(B.binds_in(h, 1, 'helper'), 'and helper, hoisted from below')
    local b, how = B.binds_in(h, 1, 'zzz')
    ok(not b and how == 'unbound', 'and the scope tier may say UNBOUND, which the flow tier never does')
    local root = extract_dir({ ['f.js'] = JS11 })
    local sh = B.for_fn(store, fid('outer'), { src = JS11 })
    eq('scope', sh and sh.tier, 'for_fn hands javascript the scope tier when it has the source')
    vim.fn.delete(root, 'rf')
end)
