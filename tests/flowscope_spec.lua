-- CART-0401 / CART-0362 (the user's decision 2026-12-06: "approve the fix and recalibration"). Two scope boundaries
-- flow never opened, one hole with two presentations — no row owned the scope:
--   (A) a BARE block at statement position (`{ int x = 2; g(x); }`, `{ let x = …; }`) folded into ONE row, so its inner
--       declaration leaked: `return x` after it reached the inner x. It is now a 'block' head row with its statements
--       regioned under it, as lua's `do … end` always was.
--   (B) a three-part loop's header declaration (`for (let i = 0; …)` / `for (int i = 0; …)`) was read as a def of the
--       loop HEAD at function scope, so `return i` after the loop reached the loop's i. The head is walked at its
--       condition alone now (init and increment are rows of their own), and the init's binding is scoped to the loop
--       (regime 'loop').
local flow = require 'cartograph.flow'
local tsspec = require('cartograph.providers.treesitter').spec

local FN = { function_declaration = true, function_definition = true, method_declaration = true }
local function build(lang, src)
    if not pcall(vim.treesitter.language.add, lang) then return nil end
    local root = vim.treesitter.get_string_parser(src, lang):parse()[1]:root()
    local fn
    local function rec(n)
        if fn then return end
        if FN[n:type()] then fn = n; return end
        for c in n:iter_children() do if c:named() then rec(c) end end
    end
    rec(root)
    -- the extractor's own flow config (providers/treesitter.lua fl_cfg), so these are the rows extraction builds
    local sp = tsspec[lang] or {}
    return flow.build(fn, src, { pfield = sp.params_field or 'parameters', df_ids = sp.df_ids, mods = sp.binding_modifiers,
        body_of = sp.body_of, params_of = sp.params_of, fn_types = require('cartograph.providers.treesitter').flow_stop(lang),
        ctrl = sp.ctrl, preloop = sp.preloop, body = sp.body, clause = sp.clause, blocks = sp.blocks,
        binder_fields = sp.binder_fields, pattern = sp.pattern, name_skip = sp.name_skip,
        nonread_fields = sp.nonread_fields, arith_reads = sp.arith_reads, regime = sp.regime,
        expr = function (n, ns, hint) return require('cartograph.expr').harvest_row(n, ns, hint, lang) end })
end
-- { [var .. '@' .. line] = { def lines… } } over reaching_cfg ('param' = a parameter); lines 0-based here (rows are 1-based)
local function reach(fl)
    local out = {}
    for _, e in ipairs(flow.reaching_cfg(fl)) do
        local k = e.var .. '@' .. (fl.stmts[e.at].l - 1)
        local ls = {}
        for _, r in ipairs(e.from) do ls[#ls + 1] = r == 0 and 'param' or (fl.stmts[r].l - 1) end
        table.sort(ls, function (a, b) return tostring(a) < tostring(b) end)
        out[k] = ls
    end
    return out
end
local function row_of(fl, kind, ln)
    for i, s in ipairs(fl.stmts) do if s.kind == kind and (not ln or s.l - 1 == ln) then return i, s end end
end
local function has(succ, i, target)
    for _, s in ipairs(succ[i] or {}) do if s == target then return true end end
    return false
end

test('flow (A): a bare block is a region; its declaration dies at its exit (js, c, java, go) (CART-0401)', function ()
    local cases = {
        { 'javascript', 'function f() {\n  let x = "outer";\n  { let x = "inner"; g(x); }\n  return x;\n}\n' },
        { 'c', 'int f(void) {\n  int x = 1;\n  { int x = 2; g(x); }\n  return x;\n}\n' },
        { 'java', 'class K {\n int f() {\n  int x = 1;\n  { int x2 = 2; g(x2); }\n  return x;\n }\n}\n' },
        { 'go', 'package p\nfunc f() int {\n  x := 1\n  { x := 2; g(x) }\n  return x\n}\n' },
    }
    for _, c in ipairs(cases) do
        local fl = build(c[1], c[2])
        if fl then
            local bi, b = row_of(fl, 'block')
            ok(b, c[1] .. ': the bare block has its own row')
            eq({}, b.def, c[1] .. ': the block row evaluates nothing'); eq({}, b.use, c[1])
            local inner = 0
            for _, s in ipairs(fl.stmts) do if s.parent == bi then inner = inner + 1 end end
            ok(inner >= 2, c[1] .. ': its statements are rows under it (' .. inner .. ')')
        end
    end
    -- the scope, where the language shadows (java forbids shadowing a local, so its case checks rows only)
    local js = reach(build('javascript', cases[1][2]))
    eq({ 2 }, js['x@2'], 'js: g(x) inside reads the inner x')
    eq({ 1 }, js['x@3'], 'js: return x after the block reads the OUTER x')
    local cc = reach(build('c', cases[2][2]))
    eq({ 2 }, cc['x@2']); eq({ 1 }, cc['x@3'], 'c: the inner int x died at the block exit')
    local gofl = build('go', cases[4][2])
    if gofl then local g = reach(gofl); eq({ 3 }, g['x@3']); eq({ 2 }, g['x@4'], 'go: := in a block dies with it') end
end)

test('flow (A): a write in a bare block that declares nothing still reaches past it (js var, plain assignment) (CART-0401)', function ()
    local a = reach(build('javascript', 'function f() {\n  let x = "outer";\n  { x = "inner"; }\n  return x;\n}\n'))
    eq({ 2 }, a['x@3'], 'an assignment writes the OUTER binding')
    local v = reach(build('javascript', 'function f() {\n  { var y = "inner"; }\n  return y;\n}\n'))
    eq({ 1 }, v['y@2'], 'js var is function-scoped: it outlives the block')
end)

test('flow (A): control through a bare block — break / continue / return, a braced switch case, an empty block (CART-0401)', function ()
    local fl = build('javascript', table.concat({
        'function f(xs) {',                                   -- 0
        '  for (const q of xs) {',                            -- 1
        '    { if (q) break; if (!q) continue; g(q); }',      -- 2
        '    h(q);',                                          -- 3
        '  }',
        '  switch (xs.length) { case 1: { a(); break; } default: b(); }', -- 5
        '  {}',                                               -- 6
        '  return 0;',                                        -- 7
        '}' }, '\n'))
    local cfg = flow.successors(fl)
    local brk = row_of(fl, 'break_statement') or (function () for i, s in ipairs(fl.stmts) do if s.t == 'break_statement' and s.l - 1 == 2 then return i end end end)()
    local cont = (function () for i, s in ipairs(fl.stmts) do if s.t == 'continue_statement' then return i end end end)()
    local sw = (function () for i, s in ipairs(fl.stmts) do if s.t == 'switch_statement' then return i end end end)()
    local loop = (function () for i, s in ipairs(fl.stmts) do if s.l - 1 == 1 and s.kind ~= 'stmt' then return i end end end)()
    ok(brk and cont and sw and loop, 'the rows exist')
    ok(has(cfg.succ or cfg, brk, sw), 'break inside a bare block leaves the LOOP (to what follows it)')
    ok(has(cfg.succ or cfg, cont, loop), 'continue inside a bare block goes back to the loop head')
    local swbrk = (function () for i, s in ipairs(fl.stmts) do if s.t == 'break_statement' and s.l - 1 == 5 then return i end end end)()
    local empty = (function () for i, s in ipairs(fl.stmts) do if s.kind == 'block' and s.l - 1 == 6 then return i end end end)()
    ok(has(cfg.succ or cfg, swbrk, empty), 'break in a braced case leaves the switch')
    local ret = (function () for i, s in ipairs(fl.stmts) do if s.t == 'return_statement' then return i end end end)()
    ok(has(cfg.succ or cfg, empty, ret), 'an empty block falls through')
end)

test('flow (B): a three-part loop\'s declaration is the loop\'s — the head reads it, the code after the loop does not (js, cpp, c, java) (CART-0362)', function ()
    local cases = {
        { 'javascript', 'function f(n) {\n  let i = "outer";\n  for (let i = 0; i < n; i++) { g(i); }\n  return i;\n}\n' },
        { 'cpp', 'int f(int n) {\n  int i = 99;\n  for (int i = 0; i < n; i++) { g(i); }\n  return i;\n}\n' },
        { 'c', 'int f(int n) {\n  int i = 99;\n  for (int i = 0; i < n; i++) { g(i); }\n  return i;\n}\n' },
    }
    for _, c in ipairs(cases) do
        local fl = build(c[1], c[2])
        if fl then
            local hi, h = row_of(fl, 'for_statement')
            ok(h, c[1] .. ': the loop head')
            eq({}, h.def, c[1] .. ': the head defines nothing (init and increment are rows)')
            eq('loop', fl.stmts[hi - 1].regime, c[1] .. ': the init declaration is scoped to the loop')
            local r = reach(fl)
            eq({ 1 }, r['i@3'], c[1] .. ': return i after the loop reads the OUTER i')
            -- the HEAD's own read (several rows share line 2, so by row, not by line)
            local from
            for _, e in ipairs(flow.reaching_cfg(fl)) do if e.at == hi and e.var == 'i' then from = e.from end end
            ok(from and vim.tbl_contains(from, hi - 1), c[1] .. ': the condition reads the init\'s i: ' .. vim.inspect(from))
            local outer = row_of(fl, 'stmt', 1)
            ok(from and not vim.tbl_contains(from, outer), c[1] .. ': and not the outer i')
        end
    end
    local jfl = build('java', 'class K {\n int f(int n) {\n  int s = 0;\n  for (int i = 0; i < n; i++) { s += i; }\n  return s;\n }\n}\n')
    if jfl then
        local hi, h = row_of(jfl, 'for_statement')
        eq({}, h.def, 'java: the head defines nothing'); eq('loop', jfl.stmts[hi - 1].regime, 'java: the init is the loop\'s')
    end
end)

test('flow (B): an init that declares nothing block-scoped still outlives the loop (js var, a plain assignment) (CART-0362)', function ()
    local v = reach(build('javascript', 'function f(n) {\n  for (var i = 0; i < n; i++) { g(i); }\n  return i;\n}\n'))
    ok(v['i@2'] and #v['i@2'] >= 1 and v['i@2'][1] == 1, 'var i is hoisted: return i reads the loop\'s i: ' .. vim.inspect(v['i@2']))
    local a = reach(build('javascript', 'function f(n) {\n  let i = 5;\n  for (i = 0; i < n; i++) { g(i); }\n  return i;\n}\n'))
    ok(a['i@3'] and not vim.tbl_contains(a['i@3'], 1), 'an assignment init writes the outer i: the loop\'s writes reach return i: ' .. vim.inspect(a['i@3']))
end)

test('flow: the loop regime and the block rows survive the row fold, and reach the same (CART-0401 / CART-0362)', function ()
    local fl = build('javascript', 'function f(n) {\n  let i = "outer";\n  for (let i = 0; i < n; i++) { { let k = i; g(k); } }\n  return i;\n}\n')
    local before = reach(fl)
    local n = { flow = { stmts = fl.stmts, params = fl.params } }
    flow.fold({ nodes = { n } })
    ok(n._flow ~= nil, 'folded')
    local back = flow.record(n)
    eq(before, reach(back), 'reaching over the folded rows is the same')
    local regimes, kinds = {}, {}
    for _, s in ipairs(back.stmts) do regimes[s.regime or ''] = true; kinds[s.kind] = true end
    ok(regimes.loop and kinds.block, 'the loop regime and the block kind round-trip')
end)

test('flow: parallel workers ship the block rows and the loop regime exactly as the inline extract builds them (CART-0401 / CART-0362)', function ()
    if not pcall(vim.treesitter.language.add, 'c') then skip 'no c parser' end
    local ts = require 'cartograph.providers.treesitter'
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    local function w(name, text) local fd = assert(io.open(root .. '/' .. name, 'w')); fd:write(text); fd:close() end
    w('a.c', 'int f(int n) {\n  int i = 99;\n  for (int i = 0; i < n; i++) { { int k = i; g(k); } }\n  return i;\n}\n')
    w('b.c', 'int h(void) {\n  int x = 1;\n  { int x = 2; g(x); }\n  return x;\n}\n')
    local function shape(data)
        local out = {}
        for _, n in ipairs(data.nodes) do
            if n.kind == 'function' then
                local rows = {}
                for _, s in ipairs(flow.rows(n)) do
                    rows[#rows + 1] = table.concat({ s.kind, s.regime or '', table.concat(s.def, ','), table.concat(s.use, ','), s.parent }, '|')
                end
                out[n.id] = rows
            end
        end
        return out
    end
    local inline = shape(ts.extract(root))
    local got
    require('cartograph.parallel').extract(root, { workers = 2, batch = 1, on_done = function (d) got = d end })
    vim.wait(120000, function () return got ~= nil end, 50)
    ok(got and got._ipc_bytes ~= nil, 'parallel ran WORKERS, not the inline fallback')
    local par = shape(got)
    eq(inline, par, 'the same rows, block kind and loop regime included')
    local any = false
    for _, rows in pairs(inline) do for _, r in ipairs(rows) do if r:find('^block|') or r:find('|loop|') then any = true end end end
    ok(any, 'the fixture exercises both')
    vim.fn.delete(root, 'rf')
end)

test('flow (B): with no outer binding, the loop\'s declaration still does not reach past the loop (CART-0362)', function ()
    local fl = build('javascript', 'function f(n) {\n  for (let i = 0; i < n; i++) { g(i); }\n  return i;\n}\n')
    local hi = row_of(fl, 'for_statement')
    local from
    for _, e in ipairs(flow.reaching_cfg(fl)) do if e.var == 'i' and fl.stmts[e.at].l - 1 == 2 then from = e.from end end
    ok(from and not vim.tbl_contains(from, hi - 1), 'return i: the init declaration is closed after the loop: ' .. vim.inspect(from))
end)

test('flow: the IR agrees with du on the new rows — a block head evaluates nothing, a loop head is its condition (CART-0401 / CART-0362)', function ()
    local expr = require 'cartograph.expr'
    for _, c in ipairs({
        { 'javascript', 'function f(n) {\n  let s = 0;\n  for (let i = 0; i < n; i++) { { let k = i; s += k; } }\n  return s;\n}\n' },
        { 'cpp', 'int f(int n) {\n  int s = 0;\n  for (int i = 0; i < n; i++) { { int k = i; s += k; } }\n  return s;\n}\n' },
        { 'c', 'int f(int n) {\n  int s = 0;\n  for (int i = 0; i < n; i++) { { int k = i; s += k; } }\n  return s;\n}\n' },
        { 'java', 'class K {\n int f(int n) {\n  int s = 0;\n  for (int i = 0; i < n; i++) { { int k = i; s += k; } }\n  return s;\n }\n}\n' },
        { 'go', 'package p\nfunc f(n int) int {\n  s := 0\n  for i := 0; i < n; i++ { { k := i; s += k } }\n  return s\n}\n' },
    }) do
        local fl = build(c[1], c[2])
        if fl then
            local hi, h = row_of(fl, 'for_statement')
            ok(h and h.expr, c[1] .. ': the loop head carries an expr')
            eq({}, expr.gate(fl, c[1]), c[1] .. ': du and the IR agree on every row')
            if c[1] ~= 'go' then -- (go's three-part header is a for_clause: no separate init row, its head unchanged)
                -- the gate reports only what du has and the IR lacks, so the head's IR SHAPE is pinned directly: the
                -- condition's, defining nothing (the init and the increment are rows of their own)
                ok(h.expr.cond ~= nil, c[1] .. ': the head IR is the condition\'s')
                eq(0, #(h.expr.lhs or {}), c[1] .. ': and it assigns nothing')
                eq(0, #(h.expr.rhs or {}), c[1] .. ': nor carries the init / increment (a whole-head harvest holds them in rhs)')
            end
        end
    end
end)

test('flow (B) is ONLY for a block-scoped init: a `var` / assignment / bash init keeps the head walk it had (CART-0362)', function ()
    local fl = build('javascript', 'function f(n) {\n  for (var i = 0; i < n; i++) { g(i); }\n  return i;\n}\n')
    local hi, h = row_of(fl, 'for_statement')
    ok(vim.tbl_contains(h.def, 'i'), 'the var loop head still defines i (walked whole): ' .. vim.inspect(h.def))
    ok(fl.stmts[hi - 1].regime ~= 'loop', 'and its init is not scoped to the loop')
    local b = build('bash', 'f() {\n  for ((i=0; i<n; i++)); do echo $i; done\n}\n')
    if b then
        local _, bh = row_of(b, 'c_style_for_statement')
        ok(bh and vim.tbl_contains(bh.def, 'i'), 'bash: no block scope, the head keeps its walk: ' .. vim.inspect(bh and bh.def))
    end
end)
