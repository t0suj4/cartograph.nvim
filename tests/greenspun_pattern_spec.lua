-- THE REGISTRY IDIOM AS A DECLARED PATTERN (CART-0727). greenspun.registries() is match_pattern(PATTERNS.registry):
-- every gate discovery applies is a field of that table. These tests move ONE field at a time and watch the answer
-- move, so a field the evaluator stopped reading (a constant back in the code) fails here. Row-for-row equality with
-- the hand-written registries() it replaced was checked on the corpora (the CART-0727 note), not here.

local g = require 'cartograph.greenspun'

local function parser(lang) return pcall(vim.treesitter.get_string_parser, '', lang) end

local function extract(files)
    local ts = require 'cartograph.providers.treesitter'
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    for f, t in pairs(files) do local fd = assert(io.open(root .. '/' .. f, 'w')); fd:write(t); fd:close() end
    local data = ts.extract(root)
    data.root = root -- (the deep tier reads the call's own source; deleted by the caller)
    return data, root
end

-- one export (3 sites, 3 name-like keys, every handler a function literal) and one importer sharing 1 of its 2 keys
local LISTENER = table.concat({
    "local w = require 'wiretap'",
    'w:register_listener("on_tick", function () end)',
    'w:register_listener("on_build", function () end)',
    'w:register_listener("on_lazy", function () end)',
    'w:subscribe("event", "on_tikc")',
    'w:subscribe("event", "on_tick")',
}, '\n')

--- the registry pattern with one field moved: path = { 'export', 'distinct_keys' }
local function moved(path, value)
    local P = vim.deepcopy(g.PATTERNS.registry)
    local t = P
    for i = 1, #path - 1 do t = t[path[i]] end
    t[path[#path]] = value
    return P
end

--- any declared pattern with one field moved
local function moved_in(which, path, value)
    local P = vim.deepcopy(g.PATTERNS[which])
    local t = P
    for i = 1, #path - 1 do t = t[path[i]] end
    t[path[#path]] = value
    return P
end

local function verbs(bindings)
    local v = {}
    for _, b in ipairs(bindings) do v[b.export.verb] = b end
    return v
end

test('greenspun pattern: registries() IS match_pattern(PATTERNS.registry) (CART-0727)', function ()
    if not parser('lua') then return skip 'no lua parser' end
    local data, root = extract({ ['m.lua'] = LISTENER })
    local b1, r1 = g.registries(data)
    local b2, r2 = g.match_pattern(g.PATTERNS.registry, data)
    vim.fn.delete(root, 'rf')
    eq(vim.inspect(b1), vim.inspect(b2)); eq(vim.inspect(r1), vim.inspect(r2))
    eq(1, #b1, 'the fixture is one registry')
    eq('register_listener', b1[1].export.verb)
    eq({ 'subscribe' }, b1[1].import.verb)
    eq(1, #r1); eq('registry', r1[1].kind); eq(3, r1[1].keys)
end)

test('greenspun pattern: each group / role / export field gates the export side (CART-0727)', function ()
    if not parser('lua') then return skip 'no lua parser' end
    local data, root = extract({ ['m.lua'] = LISTENER })
    local function found(P) return verbs((g.match_pattern(P, data))).register_listener ~= nil end
    ok(found(g.PATTERNS.registry), 'the control: found as declared')
    ok(not found(moved({ 'group', 'min_sites' }, 4)), 'group.min_sites: 3 sites < 4')
    ok(not found(moved({ 'roles', 'key', 'coverage' }, 1.01)), 'roles.key.coverage: no position is a literal at 101%')
    ok(not found(moved({ 'roles', 'fn', 'args' }, { 'callable', 'known-fn' })), 'roles.fn.args: a function literal is not `func` any more')
    ok(found(moved({ 'roles', 'fn', 'args' }, { 'func' })), 'roles.fn.args: `func` alone suffices here')
    ok(not found(moved({ 'export', 'fn_ratio' }, 1.01)), 'export.fn_ratio: callables at 3 of 3 sites < 101%')
    ok(not found(moved({ 'export', 'distinct_keys' }, 4)), 'export.distinct_keys: 3 keys < 4')
    ok(not found(moved({ 'export', 'key_shape', 'ratio' }, 1.01)), 'export.key_shape.ratio: 100% name-like < 101%')
    eq(1, #select(2, g.match_pattern(g.PATTERNS.registry, data, { min_sites = 3 })), 'opts.min_sites = 3: the export (3 sites) is still found')
    eq(0, #select(2, g.match_pattern(g.PATTERNS.registry, data, { min_sites = 4 })), 'opts.min_sites = 4 drops it')
    vim.fn.delete(root, 'rf')
end)

test('greenspun pattern: the pair and report fields gate the import side and the findings (CART-0727)', function ()
    if not parser('lua') then return skip 'no lua parser' end
    local data, root = extract({ ['m.lua'] = LISTENER })
    local function run(P) local b, r = g.match_pattern(P, data); return verbs(b).register_listener, r end
    local b, r = run(moved({ 'pair', 'shared' }, 2))
    eq(nil, b, 'pair.shared: subscribe shares 1 key < 2, so no import and no binding')
    eq(1, #r, 'unlinked, but 3 sites and 3 keys: still reported'); eq({}, r[1].imports)
    eq(nil, (run(moved({ 'pair', 'ratio' }, 0.51))), 'pair.ratio: 1 of 2 keys shared < 51%')
    b, r = run(moved({ 'report', 'linked_keys' }, 4))
    ok(b, 'report.linked_keys: the binding still links'); eq(0, #r, 'but 3 keys < 4 is not reported')
    local P = moved({ 'pair', 'shared' }, 2)
    P.report.unlinked_sites = 4
    eq(0, #select(2, g.match_pattern(P, data)), 'report.unlinked_sites: 3 sites < 4')
    P = moved({ 'pair', 'shared' }, 2)
    P.report.unlinked_keys = 4
    eq(0, #select(2, g.match_pattern(P, data)), 'report.unlinked_keys: 3 keys < 4')
    eq('hookset', select(2, g.match_pattern(moved({ 'name' }, 'hookset'), data))[1].kind, 'name: the finding kind')
    P = moved({ 'pair', 'shared' }, 2)
    P.name = 'hookset'
    eq('hookset', select(2, g.match_pattern(P, data))[1].kind, 'name: the kind of an UNLINKED finding too')
    vim.fn.delete(root, 'rf')
    -- roles.key.coverage on the IMPORT side too: notify's key is a literal at 2 of 3 sites (67%), the export's at 3 of 3
    data, root = extract({ ['m.lua'] = table.concat({
        "local w = require 'wiretap'",
        'w.listen("on_tick", function () end)', 'w.listen("on_build", function () end)', 'w.listen("on_lazy", function () end)',
        'w.notify("on_tick")', 'w.notify("on_build")', 'w.notify(name)',
    }, '\n') })
    local at60 = verbs((g.match_pattern(g.PATTERNS.registry, data))).listen
    local at70 = verbs((g.match_pattern(moved({ 'roles', 'key', 'coverage' }, 0.7), data))).listen
    vim.fn.delete(root, 'rf')
    ok(at60 and at60.import.verb[1] == 'notify', 'the control: notify is the import at 60% coverage')
    eq(nil, at70, 'coverage 70%: the export still qualifies (100%), notify no longer has a key position')
    -- and on the EXPORT side: listen's key is a literal at 2 of 3 sites, notify's at 2 of 2
    data, root = extract({ ['m.lua'] = table.concat({
        "local w = require 'wiretap'",
        'w.listen("on_tick", function () end)', 'w.listen("on_build", function () end)', 'w.listen(name, function () end)',
        'w.notify("on_tick")', 'w.notify("on_build")',
    }, '\n') })
    local e60 = verbs((g.match_pattern(g.PATTERNS.registry, data))).listen
    local e70 = { g.match_pattern(moved({ 'roles', 'key', 'coverage' }, 0.7), data) }
    vim.fn.delete(root, 'rf')
    ok(e60 and e60.import.verb[1] == 'notify', 'the control: listen is an export at 60% coverage')
    eq(0, #e70[1] + #e70[2], 'coverage 70%: listen has no key position, so no export, binding or finding')
end)

test('greenspun pattern: pair.not_exports keeps an export from being another export\'s importer (CART-0727)', function ()
    if not parser('lua') then return skip 'no lua parser' end
    -- `on` and `off` both carry callables, so both are exports, and they share every key
    local data, root = extract({ ['m.lua'] = table.concat({
        "local e = require 'ev'",
        'e.on("open", function () end)', 'e.on("close", function () end)', 'e.on("send", function () end)',
        'e.off("open", function () end)', 'e.off("close", function () end)',
    }, '\n') })
    local declared = verbs((g.match_pattern(g.PATTERNS.registry, data)))
    local loose = verbs((g.match_pattern(moved({ 'pair', 'not_exports' }, false), data)))
    vim.fn.delete(root, 'rf')
    eq(nil, declared.on, 'declared: off is an export, never on\'s import, so on links nothing')
    ok(loose.on and vim.tbl_contains(loose.on.import.verb, 'off'), 'not_exports = false: off pairs as on\'s import')
end)

test('greenspun pattern: roles.fn.deep gates the source-shape tier (CART-0727)', function ()
    if not parser('ruby') then return skip 'no ruby parser' end
    -- ruby's block-pass `&on_alpha`: the argument classifier reads an expression, the deep tier's `&name` shape a callable
    local data, root = extract({ ['m.rb'] = table.concat({
        "reg('alpha', &on_alpha)", "reg('beta', &on_beta)", "reg('gamma', &on_gamma)",
        "get('alpha')", "get('beta')", '',
    }, '\n') })
    local plain = verbs((g.match_pattern(g.PATTERNS.registry, data)))
    local deep = verbs((g.match_pattern(g.PATTERNS.registry, data, { deep = true })))
    local nodeep = verbs((g.match_pattern(moved({ 'roles', 'fn', 'deep' }, false), data, { deep = true })))
    vim.fn.delete(root, 'rf')
    eq(nil, plain.reg, 'the control: without the deep tier no callable is seen')
    ok(deep.reg and deep.reg.deep == 3, 'opts.deep: the three array callables are seen by shape')
    eq(nil, nodeep.reg, 'roles.fn.deep = false: opts.deep does not reach the tier')
end)

test('greenspun pattern: a group or argument kind outside the vocabulary is an error, not a silent miss (CART-0727)', function ()
    local okg, eg = pcall(g.match_pattern, moved({ 'group', 'by' }, 'file'), { nodes = {}, calls = {} })
    ok(not okg and tostring(eg):find('group.by file', 1, true), tostring(eg))
    local oka, ea = pcall(g._arg_is, { 'lambda' }, { k = 'func' }, {}, {})
    ok(not oka and tostring(ea):find('unknown argument kind lambda', 1, true), tostring(ea))
    eq(true, g._arg_is({ 'func' }, { k = 'func' }, {}, {}))
end)

test('greenspun pattern: explain() reports the declared gates, not copies of them (CART-0727)', function ()
    if not parser('lua') then return skip 'no lua parser' end
    local data, root = extract({ ['m.lua'] = LISTENER })
    local P, saved = g.PATTERNS.registry, vim.deepcopy(g.PATTERNS.registry)
    local function text(verb) return table.concat(g.explain(data, verb), '\n') end
    local okr, err = pcall(function ()
        ok(text('register_listener'):find('sites: 3 (2 required) ✓', 1, true), 'the control')
        P.group.min_sites = 4
        ok(text('register_listener'):find('sites: 3 (4 required) ✗', 1, true), 'group.min_sites: ' .. text('register_listener'))
        P.group.min_sites = 2
        P.export.fn_ratio = 1.01
        ok(text('register_listener'):find('callables at 3/3 sites, 4 needed', 1, true), 'export.fn_ratio: ' .. text('register_listener'))
        P.export.fn_ratio = 0.5
        P.export.key_shape.ratio = 1.01
        ok(text('register_listener'):find('keys are prose', 1, true), 'export.key_shape.ratio: ' .. text('register_listener'))
        P.export.key_shape.ratio = 0.6
        P.roles.key.coverage = 1.01
        ok(text('subscribe'):find('literal at 101% of sites', 1, true), 'roles.key.coverage: ' .. text('subscribe'))
        local all = table.concat(g.explain(data, nil), '\n')
        ok(all:find('subscribe%s+rejected: no argument position is a literal at 101%% of sites'), 'roles.key.coverage, the per-verb verdict: ' .. all)
    end)
    g.PATTERNS.registry = saved
    vim.fn.delete(root, 'rf')
    ok(okr, tostring(err))
end)

test('greenspun pattern: explain()\'s pairing line and deep-tier hint read the pattern too (CART-0727)', function ()
    if not parser('lua') or not parser('ruby') then return skip 'no lua / ruby parser' end
    -- `ping` shares 1 of its 3 keys with the export: no import at the declared 50%, an import at 30%
    local data, root = extract({ ['m.lua'] = LISTENER .. '\nw.ping("on_tick")\nw.ping("zz")\nw.ping("yy")\n' })
    local rb, rroot = extract({ ['m.rb'] = table.concat({
        "reg('alpha', &on_alpha)", "reg('beta', &on_beta)", "reg('gamma', &on_gamma)", "get('alpha')", "get('beta')", '',
    }, '\n') })
    local P, saved = g.PATTERNS.registry, vim.deepcopy(g.PATTERNS.registry)
    local okr, err = pcall(function ()
        local t = table.concat(g.explain(data, 'ping'), '\n')
        ok(t:find('vs register_listener%s+arg 1 shares 1/3 keys %(33%%%) ✗ %(need ≥50%% and ≥1%)'), 'the control: ' .. t)
        P.pair.ratio = 0.3
        t = table.concat(g.explain(data, 'ping'), '\n')
        ok(t:find('shares 1/3 keys %(33%%%) ✓'), 'pair.ratio 30%: ' .. t)
        P.pair.ratio = 0.5
        t = table.concat(g.explain(rb, 'reg'), '\n')
        ok(t:find('would PASS with deep heuristics', 1, true), 'the control: the deep tier would see the callables: ' .. t)
        P.roles.fn.deep = false
        t = table.concat(g.explain(rb, 'reg'), '\n')
        ok(not t:find('would PASS with deep heuristics', 1, true), 'roles.fn.deep = false: no deep hint: ' .. t)
    end)
    g.PATTERNS.registry = saved
    vim.fn.delete(root, 'rf'); vim.fn.delete(rroot, 'rf')
    ok(okr, tostring(err))
end)

-- ── slice 2: factory (the same verb-group evaluator, emitting rows), eval (a call predicate), dispatch_table (a
-- literal walk). Synthetic call records and nodes: these families read argv / callee / to / n.data only.
local function call(callee, key, extra)
    local c = { callee = callee, args = { key }, argv = { { k = 'lit', v = key } }, file = 'a.php', line = 1, method = false }
    for k, v in pairs(extra or {}) do c[k] = v end
    return c
end
local function factory_data()
    local calls = {}
    for i = 1, 40 do calls[#calls + 1] = call('getModel', 'mod/key' .. i) end
    for i = 1, 35 do calls[#calls + 1] = call('helper', 'help/k' .. i) end
    for i = 1, 38 do calls[#calls + 1] = call('resolvedGet', 'res/k' .. i, { to = 'some::def' }) end -- resolved: not a factory
    for i = 1, 37 do calls[#calls + 1] = call('sqlish', 'a=b' .. i) end -- name-like, but an operator: no path
    return { nodes = {}, calls = calls, root = '/x' }
end
local function fverbs(rows) local v = {} for _, r in ipairs(rows) do v[#v + 1] = r.verb end return table.concat(v, ',') end

test('greenspun pattern: factories() IS match_pattern(PATTERNS.factory), rows sorted by sites (CART-0727)', function ()
    local d = factory_data()
    local rows = g.factories(d)
    eq(vim.inspect(rows), vim.inspect(g.match_pattern(g.PATTERNS.factory, d)))
    eq('getModel,helper', fverbs(rows), 'most sites first; resolved and operator-keyed verbs are out')
    eq({ verb = 'getModel', sites = 40, keys = 40, example = 'mod/key1' }, rows[1])
end)

test('greenspun pattern: each factory field gates it (CART-0727)', function ()
    local d = factory_data()
    local function run(path, value, opts) return fverbs(g.match_pattern(moved_in('factory', path, value), d, opts)) end
    eq('getModel', run({ 'group', 'min_sites' }, 36), 'group.min_sites: helper has 35 sites')
    eq('getModel,resolvedGet,helper', run({ 'group', 'unresolved' }, false), 'group.unresolved = false: resolved calls count')
    eq('', run({ 'roles', 'key', 'coverage' }, 1.01), 'roles.key.coverage')
    eq('getModel', run({ 'export', 'distinct_keys' }, 36), 'export.distinct_keys: helper has 35 keys')
    eq('getModel,sqlish,helper', run({ 'export', 'key_shape', 'pred' }, 'name'), 'key_shape.pred = name: operators allowed')
    eq('', run({ 'export', 'key_shape', 'ratio' }, 1.01), 'key_shape.ratio')
    -- the declared opts: a factory takes min_sites and min_keys, a registry min_sites only
    eq('getModel', fverbs(g.factories(d, { min_sites = 36 })), 'opts.min_sites')
    eq('getModel', fverbs(g.factories(d, { min_keys = 36 })), 'opts.min_keys')
    eq('getModel,helper', run({ 'opts' }, {}, { min_sites = 36, min_keys = 36 }), 'opts not declared: ignored')
end)

test('greenspun pattern: a registry does not take min_keys; emit and key shapes outside the vocabulary are errors (CART-0727)', function ()
    if not parser('lua') then return skip 'no lua parser' end
    local data, root = extract({ ['m.lua'] = LISTENER })
    eq(1, #g.registries(data, { min_keys = 50 }), 'min_keys is a factory option only')
    vim.fn.delete(root, 'rf')
    local oke, ee = pcall(g.match_pattern, moved_in('factory', { 'emit' }, 'table'), factory_data())
    ok(not oke and tostring(ee):find('emit table', 1, true), tostring(ee))
    local oks, es = pcall(g.match_pattern, moved_in('factory', { 'export', 'key_shape', 'pred' }, 'url'), factory_data())
    ok(not oks and tostring(es):find('unknown key shape url', 1, true), tostring(es))
end)

local function eval_data()
    return { nodes = {}, calls = {
        { callee = 'eval', args = { '' }, argv = {}, file = 'a.lua', line = 1 },                              -- the one
        { callee = 'eval', args = { '' }, argv = {}, file = 'a.lua', line = 2, to = 'a.lua::eval@9' },        -- resolved
        { callee = 'exec', full = '/^T/.exec', args = { '' }, argv = {}, file = 'a.lua', line = 3 },          -- qualified
        { callee = 'load', method = true, full = 'cfg:load', args = { '' }, argv = {}, file = 'a.lua', line = 4 }, -- method
        { callee = 'run', args = { '' }, argv = {}, file = 'a.lua', line = 5 },                               -- not a verb
        { callee = 'eval', method = true, args = { '' }, argv = {}, file = 'a.lua', line = 6 },               -- a method, unqualified
    } }
end
local function lines(cs) local l = {} for _, c in ipairs(cs) do l[#l + 1] = c.line end return table.concat(l, ',') end

test('greenspun pattern: evals() IS match_calls(PATTERNS.eval), each call field gates it (CART-0727)', function ()
    local d = eval_data()
    eq('1', lines(g.evals(d)), 'bare, unresolved, an interpreter verb')
    eq(lines(g.evals(d)), lines(g.match_calls(g.PATTERNS.eval, d)))
    eq('5', lines(g.match_calls(moved_in('eval', { 'call', 'callee_in' }, { run = true }), d)), 'call.callee_in')
    eq('1,3,4,6', lines(g.match_calls(moved_in('eval', { 'call', 'bare' }, false), d)), 'call.bare = false: qualified and methods too')
    eq('1,2', lines(g.match_calls(moved_in('eval', { 'call', 'unresolved' }, false), d)), 'call.unresolved = false: resolved too')
end)

local function lit_data()
    local function fn(id, name) return { id = id, name = name, kind = 'function', file = 'a.lua' } end
    return { calls = {}, nodes = {
        fn('f1', 'on_tick'), fn('f2', 'on_build'),
        { id = 'v1', name = 'handlers', kind = 'var', file = 'a.lua', data = { tick = { ref = 'on_tick' }, build = 'on_build', misc = 42 } },
        { id = 'v2', name = 'nested', kind = 'var', file = 'a.lua', data = { a = { b = { ref = 'on_tick' }, c = 'on_build' } } },
        { id = 'v3', name = 'closures', kind = 'var', file = 'a.lua', data = { x = { expr = 'function' }, y = { expr = 'function' } } },
        { id = 'v4', name = 'config', kind = 'var', file = 'a.lua', data = { a = 1, b = 'x', c = 'on_tick' } },
    } }
end
local function names(rows) local v = {} for _, r in ipairs(rows) do v[#v + 1] = r.var.name end return table.concat(v, ',') end

test('greenspun pattern: dispatch_tables() IS match_literals(PATTERNS.dispatch_table), each literal field gates it (CART-0727)', function ()
    local d = lit_data()
    local function run(path, value) return names(g.match_literals(moved_in('dispatch_table', path, value), d)) end
    eq('handlers,nested,closures', names(g.dispatch_tables(d)), 'config: one function in three entries, fewer than 2')
    eq(vim.inspect(g.dispatch_tables(d)), vim.inspect(g.match_literals(g.PATTERNS.dispatch_table, d)))
    eq(2, g.dispatch_tables(d)[1].fns); eq(3, g.dispatch_tables(d)[1].entries)
    eq('', run({ 'literal', 'node_kind' }, 'function'), 'literal.node_kind')
    eq('handlers,closures', run({ 'literal', 'depth' }, 0), 'literal.depth: nested is two levels down')
    eq('closures', run({ 'literal', 'values' }, { 'function-expr' }), 'literal.values: refs and names no longer count')
    eq('handlers,nested', run({ 'literal', 'values' }, { 'fn-ref', 'fn-name' }), 'literal.values: function expressions no longer count')
    eq('closures', run({ 'literal', 'values' }, { 'fn-name', 'function-expr' }), 'literal.values: without fn-ref, handlers and nested keep one function each')
    eq('closures', run({ 'literal', 'values' }, { 'fn-ref', 'function-expr' }), 'literal.values: without fn-name, handlers and nested keep one function each')
    eq('', run({ 'literal', 'min_fns' }, 3), 'literal.min_fns')
    eq('closures', run({ 'literal', 'per' }, 1), 'literal.per = 1: every entry must be a function')
    local okv, ev = pcall(g.match_literals, moved_in('dispatch_table', { 'literal', 'values' }, { 'lambda' }), d)
    ok(not okv and tostring(ev):find('unknown literal value kind lambda', 1, true), tostring(ev))
end)

test('greenspun pattern: the registry key shape `name` keeps prose keys out (test titles are not registrations) (CART-0727)', function ()
    if not parser('lua') then return skip 'no lua parser' end
    local data, root = extract({ ['m.lua'] = table.concat({
        'it("handles multibyte characters in a macro", function () end)',
        'it("keeps the cursor where it was before the edit", function () end)',
        'it("refuses a write when the buffer is read only", function () end)',
    }, '\n') })
    local b, r = g.registries(data)
    local lb, lr = g.match_pattern(moved({ 'export', 'key_shape', 'pred' }, 'path-name'), data)
    vim.fn.delete(root, 'rf')
    eq(0, #b + #r, 'three callables keyed by prose: no registry, no finding')
    eq(0, #lb + #lr, 'path-name is stricter still')
    eq(false, g.KEY_SHAPES.name('handles multibyte characters in a macro'))
    eq(true, g.KEY_SHAPES.name('on_tick'))
end)

-- ── slice 3: verb_pair (verb groups paired by NAME morphology, confirmed by shared keys) and mirror (string sets read
-- off var literals, paired by overlap, clustered into families). Synthetic calls and nodes again.
local function bare(callee) return { callee = callee, args = {}, argv = {}, file = 'a.php', line = 1, method = false } end
local function pair_data()
    local calls = {}
    local function add(verb, keys) for _, k in ipairs(keys) do calls[#calls + 1] = k and call(verb, k) or bare(verb) end end
    add('addFoo', { 'a', 'b', 'c' });  add('removeFoo', { 'a', 'b' })  -- camel form, 2 shared keys
    add('open', { 'x', 'y' });         add('close', { 'x' })           -- exact form
    add('start_job', { 'j1', 'j2' });  add('stop_job', { 'j1' })       -- snake form
    add('create_x', { 'c1', 'c2' });   add('destroy_x', { 'zz' })      -- both literal, nothing shared: refused
    add('push', { 'p1', 'p2' });       add('pop', { false, false })    -- release side has no literal: a pair, no key
    add('begin', { 'b1', 'b2' });      add('end', { 'b1', false, false }) -- release literal at 1 of 3 sites
    add('safe', { 's1', 's2' });       add('unsafe', { 's1' })         -- weak (un-), shares a key: a pair
    add('mount', { 'm1', 'm2' });      add('unmount', { false })       -- weak, nothing shared: refused
    return { nodes = {}, calls = calls, root = '/x' }
end
local function prows(rows)
    local s = {}
    for _, r in ipairs(rows) do
        s[#s + 1] = ('%s>%s:%s/%s/%s'):format(r.acquire.verb, r.release.verb, r.acquire.key,
            r.release.key or '-', r.shared or '-')
    end
    table.sort(s)
    return table.concat(s, ' ')
end
local PAIRS_ALL = 'addFoo>removeFoo:1/1/2 begin>end:1/-/- open>close:1/1/1 push>pop:1/-/- safe>unsafe:1/1/1 start_job>stop_job:1/1/1'

test('greenspun pattern: verb_pairs() IS match_pairs(PATTERNS.verb_pair) (CART-0727)', function ()
    local d = pair_data()
    eq(PAIRS_ALL, prows(g.verb_pairs(d)))
    eq(prows(g.verb_pairs(d)), prows(g.match_pairs(g.PATTERNS.verb_pair, d)))
    local sites = {}
    for _, r in ipairs(g.verb_pairs(d)) do sites[r.acquire.verb] = r.sites end
    eq(5, sites.addFoo, 'sites = both sides')
end)

test('greenspun pattern: each verb_pair group / role / partner field gates it (CART-0727)', function ()
    local d = pair_data()
    local function run(path, value, opts) return prows(g.match_pairs(moved_in('verb_pair', path, value), d, opts)) end
    eq('addFoo>removeFoo:1/1/2', run({ 'group', 'min_sites' }, 3), 'group.min_sites: only addFoo has 3 sites')
    eq('addFoo>removeFoo:1/1/2', prows(g.verb_pairs(d, { min_sites = 3 })), 'opts.min_sites')
    eq(PAIRS_ALL, run({ 'opts' }, {}, { min_sites = 3 }), 'opts not declared: ignored')
    eq('', run({ 'roles', 'key', 'coverage' }, 1.01), 'roles.key.coverage: no acquire key')
    eq('addFoo>removeFoo:1/1/2 begin>end:1/1/1 open>close:1/1/1 push>pop:1/-/- safe>unsafe:1/1/1 start_job>stop_job:1/1/1',
        run({ 'roles', 'key', 'coverage' }, 0.3),
        'roles.key.coverage on the release side too: end carries b1 at 1 of 3 sites')
    eq('addFoo>removeFoo:1/1/2 begin>end:1/-/- open>close:1/1/1 push>pop:1/-/- start_job>stop_job:1/1/1',
        run({ 'partner', 'weak' }, { 'de' }), 'partner.weak: un- is a prefix')
    eq('safe>unsafe:1/1/1', run({ 'partner', 'pairs' }, {}), 'partner.pairs: only the weak morphology is left')
    eq('begin>end:1/-/- open>close:1/1/1 push>pop:1/-/- safe>unsafe:1/1/1', run({ 'partner', 'forms' }, { 'exact' }), 'forms: exact')
    eq('safe>unsafe:1/1/1 start_job>stop_job:1/1/1', run({ 'partner', 'forms' }, { 'snake' }), 'forms: snake')
    eq('addFoo>removeFoo:1/1/2 safe>unsafe:1/1/1', run({ 'partner', 'forms' }, { 'camel' }), 'forms: camel')
    local okf, ef = pcall(g.match_pairs, moved_in('verb_pair', { 'partner', 'forms' }, { 'kebab' }), d)
    ok(not okf and tostring(ef):find('unknown partner form kebab', 1, true), tostring(ef))
end)

test('greenspun pattern: each verb_pair pair field gates it (CART-0727)', function ()
    local d = pair_data()
    local function run(path, value) return prows(g.match_pairs(moved_in('verb_pair', path, value), d)) end
    eq('addFoo>removeFoo:1/1/2 begin>end:1/-/- push>pop:1/-/-', run({ 'pair', 'shared' }, 2),
        'pair.shared = 2: one shared key is no release key, so open / start_job / safe are disjoint')
    eq('addFoo>removeFoo:1/1/2 begin>end:1/-/- create_x>destroy_x:1/-/- open>close:1/1/1 push>pop:1/-/- safe>unsafe:1/1/1 start_job>stop_job:1/1/1',
        run({ 'pair', 'refuse_disjoint' }, false), 'pair.refuse_disjoint = false: create_x / destroy_x share nothing and still pair')
    eq('addFoo>removeFoo:1/1/2 begin>end:1/-/- mount>unmount:1/-/- open>close:1/1/1 push>pop:1/-/- safe>unsafe:1/1/1 start_job>stop_job:1/1/1',
        run({ 'pair', 'weak_needs_shared' }, false), 'pair.weak_needs_shared = false: mount / unmount pair without a shared key')
end)

local function mirror_data()
    local function var(id, line, data)
        return { id = id, name = id, kind = 'var', file = 'a.lua', data = data,
            range = { start = { line = line, char = 0 }, ['end'] = { line = line, char = 9 } } }
    end
    local function rows(...) local t = {} for i, v in ipairs({ ... }) do t[i] = { name = v } end return t end
    -- two sets of each kind (one set alone never forms a family), each = alpha..delta + one extra of its own
    return { calls = {}, nodes = {
        var('A', 1, { 'alpha', 'beta', 'gamma', 'delta', 'eps' }),                          -- values
        var('A2', 2, { 'alpha', 'beta', 'gamma', 'delta', 'eps2' }),
        var('B', 3, { alpha = 1, beta = 1, gamma = 1, delta = 1, zeta = 1 }),                -- keys
        var('B2', 4, { alpha = 1, beta = 1, gamma = 1, delta = 1, zeta2 = 1 }),
        var('C', 5, { inner = { 'alpha', 'beta', 'gamma', 'delta', 'omega' } }),             -- values one level down
        var('D', 6, rows('alpha', 'beta', 'gamma', 'delta', 'kappa')),                       -- a column of 5 rows
        var('D2', 7, rows('alpha', 'beta', 'gamma', 'delta', 'kappa2')),
        var('F', 8, { 'p1', 'p2', 'p3', 'p4' }), var('G', 9, { 'p1', 'p2', 'p3', 'p4' }),   -- identical: nothing diverges
        var('H', 10, { k1 = { 'q1', 'q2', 'q3', 'q4', 'q5' }, k2 = { 'q1', 'q2', 'q3', 'q4', 'q6' } }), -- one var, two sets
    } }
end
local function fams(m)
    local s = {}
    for _, f in ipairs(m) do s[#s + 1] = table.concat(f.members, '|') .. ':' .. f.core end
    return table.concat(s, ' ')
end
local MIRROR = 'A (values)|A2 (values)|B (keys)|B2 (keys)|C.inner (values)|D[].name|D2[].name:4'
local function mirror_with(fields) -- several fields moved at once: { { path, value }, ... }
    local P = vim.deepcopy(g.PATTERNS.mirror)
    for _, f in ipairs(fields) do
        local t = P
        for i = 1, #f[1] - 1 do t = t[f[1][i]] end
        t[f[1][#f[1]]] = f[2]
    end
    return P
end

test('greenspun pattern: mirrors() IS match_mirrors(PATTERNS.mirror) (CART-0727)', function ()
    local d = mirror_data()
    local m = g.mirrors(d)
    eq(MIRROR, fams(m))
    eq(vim.inspect(m), vim.inspect(g.match_mirrors(g.PATTERNS.mirror, d)))
    eq({ 'eps' }, m[1].extras[1], 'each member\'s divergence from the core')
end)

test('greenspun pattern: each mirror literal / sets / index field gates it (CART-0727)', function ()
    local d = mirror_data()
    local function run(path, value, opts) return fams((g.match_mirrors(moved_in('mirror', path, value), d, opts))) end
    eq('', run({ 'literal', 'node_kind' }, 'const'), 'literal.node_kind')
    eq('A (values)|A2 (values)|B (keys)|B2 (keys)|D[].name|D2[].name:4', run({ 'literal', 'depth' }, 0),
        'literal.depth = 0: C.inner is one level down')
    eq('A (values)|A2 (values)|B (keys)|B2 (keys)|C.inner (values):4', run({ 'sets', 'kinds' }, { 'keys', 'values' }), 'sets.kinds: no columns')
    eq('B (keys)|B2 (keys)|D[].name|D2[].name:4', run({ 'sets', 'kinds' }, { 'keys', 'columns' }), 'sets.kinds: no values')
    eq('A (values)|A2 (values)|C.inner (values)|D[].name|D2[].name:4', run({ 'sets', 'kinds' }, { 'values', 'columns' }), 'sets.kinds: no keys')
    eq('A (values)|A2 (values)|B (keys)|B2 (keys)|C.inner (values):4', run({ 'sets', 'min_rows' }, 6), 'sets.min_rows: D lists 5 tables')
    -- sets.min_size, one kind at a time (every set has 5 members)
    for kind, live in pairs({ keys = 'B (keys)|B2 (keys):4', values = 'A (values)|A2 (values)|C.inner (values):4',
            columns = 'D[].name|D2[].name:4' }) do
        eq(live, fams((g.match_mirrors(mirror_with({ { { 'sets', 'kinds' }, { kind } } }), d))), kind .. ' alone')
        eq('', fams((g.match_mirrors(mirror_with({ { { 'sets', 'kinds' }, { kind } }, { { 'sets', 'min_size' }, 6 } }), d))),
            'sets.min_size = 6 gates ' .. kind)
    end
    local m, note = g.match_mirrors(moved_in('mirror', { 'index', 'stopword' }, 3), d)
    eq('', fams(m), 'index.stopword = 3: alpha..delta sit in 7 sets')
    eq('4 ubiquitous member string(s) skipped', note)
    local okk, ek = pcall(g.match_mirrors, moved_in('mirror', { 'sets', 'kinds' }, { 'rows' }), d)
    ok(not okk and tostring(ek):find('unknown set kind rows', 1, true), tostring(ek))
end)

test('greenspun pattern: each mirror pair / family field gates it (CART-0727)', function ()
    local d = mirror_data()
    local function run(path, value, opts) return fams((g.match_mirrors(moved_in('mirror', path, value), d, opts))) end
    eq('', run({ 'pair', 'shared' }, 5), 'pair.shared: the sets share 4')
    eq('', fams((g.mirrors(d, { min_shared = 5 }))), 'opts.min_shared')
    eq(MIRROR, run({ 'opts' }, {}, { min_shared = 5 }), 'opts not declared: ignored')
    eq('', run({ 'pair', 'ratio' }, 0.81), 'pair.ratio: 4 of 5 is 0.8')
    eq(MIRROR .. ' F (values)|G (values):4', run({ 'pair', 'diverge' }, false), 'pair.diverge = false: identical sets mirror')
    eq(MIRROR .. ' H.k1 (values)|H.k2 (values):4', run({ 'pair', 'distinct_nodes' }, false),
        'pair.distinct_nodes = false: two sets of one var mirror')
    eq('', run({ 'family', 'min_members' }, 8), 'family.min_members: the family has 7')
    eq(MIRROR, run({ 'family', 'min_members' }, 7))
end)

test('greenspun: factories with equal site counts come out by verb, not in hash order (CART-2254)', function ()
    local calls, verbs = {}, { 'hFac', 'cFac', 'aFac', 'gFac', 'eFac', 'bFac', 'fFac', 'dFac' }
    for _, v in ipairs(verbs) do
        for i = 1, 30 do calls[#calls + 1] = call(v, v .. '/key' .. i) end
    end
    -- (eight tied rows: pairs order and an unstable sort leave them alphabetical by chance once in 8! = 40320 runs)
    eq('aFac,bFac,cFac,dFac,eFac,fFac,gFac,hFac', fverbs(g.factories({ nodes = {}, calls = calls, root = '/x' })))
end)
