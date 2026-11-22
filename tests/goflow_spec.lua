-- CART-1896: NO GO VARIABLE WAS EVER DEFINED. du's ASSIGN branch made an assignment's `left` def-position, but go's
-- left is an `expression_list` (go assigns lists: `a, b = b, a`) and def-position did not pass through it, so every
-- target fell to a USE: `a = a + b` was def={} use={a,b}. `:=`, `var`, `const`, `for … := range` and `i++` were not
-- writes at all. Reaching definitions saw no kill at any go assignment and a loop counter had no definition.
-- Measured on hugo: 23322 of 59034 du rows moved; python / lua (django-oscar, bnw, cartograph's own 140593 rows)
-- byte-identical. The expression IR then read what du now binds, so its side moved too (go spec `binders`).

local expr = require 'cartograph.expr'

local SRC = table.concat({
    'package m',
    'func f(a, b int, s *S, p []int, m map[int]int) int {',
    '\ta = a + b',              -- 3
    '\ta += b',                 -- 4
    '\tx, y := a, b',           -- 5
    '\tx, y = y, x',            -- 6
    '\ts.f = a',                -- 7   a FIELD target: the receiver is read, as lua's `s.f = a`
    '\tp[x] = b',               -- 8
    '\tvar t = 5',              -- 9
    '\tconst c = 2',            -- 10
    '\tfor i := 0; i < t; i++ {', -- 11
    '\t\tt = t + i',            -- 12
    '\t}',
    '\tfor k, w := range m {',  -- 14
    '\t\tt += k + w + c',       -- 15
    '\t}',
    '\ty++',                    -- 17
    '\treturn t + y',           -- 18
    '}', '' }, '\n')

local function rows()
    local e = assert(expr.of_text(SRC, 'go'))
    local out = {}
    for _, s in ipairs(e.fl.stmts) do
        local function j(t) local c = vim.deepcopy(t or {}); table.sort(c); return table.concat(c, ',') end
        out[#out + 1] = ('%d %s def={%s} use={%s} rmw={%s}'):format(s.l, s.t, j(s.def), j(s.use), j(s.rmw))
    end
    return out, e
end

test('go flow: assignment, :=, var / const, range and ++ DEFINE their targets (CART-1896)', function ()
    if not parser_available('go') then skip 'no go parser' end
    local got = rows()
    local want = {
        '3 assignment_statement def={a} use={b} rmw={a}',
        '4 assignment_statement def={a} use={b} rmw={a}',
        '5 short_var_declaration def={x,y} use={a,b} rmw={}',
        '6 assignment_statement def={x,y} use={} rmw={x,y}',
        '7 assignment_statement def={} use={a,s} rmw={}',
        '8 assignment_statement def={} use={b,p,x} rmw={}',
        '9 var_declaration def={t} use={} rmw={}',
        '10 const_declaration def={c} use={} rmw={}',
        '11 for_statement def={i} use={t} rmw={i}',
        '11 for_clause def={i} use={t} rmw={i}',
        '12 assignment_statement def={t} use={i} rmw={t}',
        '14 for_statement def={k,w} use={m} rmw={}',
        '14 range_clause def={k,w} use={m} rmw={}',
        '15 assignment_statement def={t} use={c,k,w} rmw={t}',
        '17 inc_statement def={y} use={} rmw={y}',
        '18 return_statement def={} use={t,y} rmw={}',
    }
    eq(want, got)
end)

test('go flow: the expression IR reads exactly what du reads on every one of those rows — the gate is silent (CART-1896)', function ()
    if not parser_available('go') then skip 'no go parser' end
    local _, e = rows()
    local bad = {}
    for _, d in ipairs(expr.gate(e.fl, 'go')) do
        bad[#bad + 1] = ('L%d missing={%s} extra={%s}'):format(d.line, table.concat(d.missing, ','), table.concat(d.extra, ','))
    end
    eq({}, bad)
end)

test('go flow: a MULTI-target `:=` in an if initializer writes both names — the IR does not read them (CART-1896)', function ()
    if not parser_available('go') then skip 'no go parser' end
    local src = 'package m\nfunc g(v interface{}) string {\n\tif str, ok := v.(string); ok {\n\t\treturn str\n\t}\n\treturn ""\n}\n'
    local e = assert(expr.of_text(src, 'go'))
    local head = e.fl.stmts[1]
    eq('if_statement', head.t)
    local d = vim.deepcopy(head.def); table.sort(d)
    eq({ 'ok', 'str' }, d, 'the initializer defines both')
    local bad = {}
    for _, g in ipairs(expr.gate(e.fl, 'go')) do
        bad[#bad + 1] = ('L%d missing={%s} extra={%s}'):format(g.line, table.concat(g.missing, ','), table.concat(g.extra, ','))
    end
    eq({}, bad, 'the IR reads v and ok, never str')
end)


-- ── CART-2261: go's TYPE SWITCH and SELECT are switches ───────────────────────────────────────────────────────────
-- tree-sitter-go's statement_list (CART-1088) made case bodies rows of their own, while flow's CLAUSE / CASE sets
-- still lacked type_case / communication_case: the header harvested the bodies (the expr census's 113 + 5, CART-1895),
-- the type-switch alias was a READ of a name nothing defined (and a body row of its own), a select arm's receive
-- defined nothing, and a select with no default could be skipped.
local SW = table.concat({
    'package m',
    'func f(v any, ch chan int, out chan int, n int, call *C) {',
    '\tswitch x := v.(type) {',     -- 3
    '\tcase int, string:',          -- 4
    '\t\tg(x)',                     -- 5
    '\tdefault:',                   -- 6
    '\t\tk(x)',                     -- 7
    '\t}',
    '\tselect {',                   -- 9
    '\tcase m := <-ch:',            -- 10
    '\t\tuse(m)',                   -- 11
    '\tcase v2, ok := <-ch:',       -- 12
    '\t\tboth(v2, ok)',             -- 13
    '\tcase <-ch:',                 -- 14
    '\t\tbare()',                   -- 15
    '\tcase out <- n:',             -- 16
    '\t\tsent()',                   -- 17
    '\tcase call = <-call.donec:',  -- 18
    '\t}',
    '\tafter()',                    -- 20
    '\tout <- n',                   -- 21
    '}', '' }, '\n')

local function swrows()
    local e = assert(expr.of_text(SW, 'go'))
    local out = {}
    for _, s in ipairs(e.fl.stmts) do
        local function j(t) local c = vim.deepcopy(t or {}); table.sort(c); return table.concat(c, ',') end
        out[#out + 1] = ('%d %s %s def={%s} use={%s} rmw={%s}'):format(s.l, s.t, s.pol or '-', j(s.def), j(s.use), j(s.rmw))
    end
    return out, e
end

test('go flow: a type switch BINDS its alias and its cases are cases; a select arm receive WRITES its target (CART-2261)', function ()
    if not parser_available('go') then skip 'no go parser' end
    eq({
        '3 type_switch_statement - def={x} use={v} rmw={}',  -- the alias is bound, never read, and no row of its own
        '4 type_case case def={} use={} rmw={}',              -- types are labels, not reads — and not the DEFAULT arm
        '5 expression_statement body def={} use={g,x} rmw={}',
        '6 default_case default def={} use={} rmw={}',
        '7 expression_statement body def={} use={k,x} rmw={}',
        '9 select_statement - def={} use={} rmw={}',          -- a select evaluates nothing itself
        '10 communication_case case def={m} use={ch} rmw={}',
        '11 expression_statement body def={} use={m,use} rmw={}',
        '12 communication_case case def={ok,v2} use={ch} rmw={}',
        '13 expression_statement body def={} use={both,ok,v2} rmw={}',
        '14 communication_case case def={} use={ch} rmw={}',  -- a bare receive writes nothing
        '15 expression_statement body def={} use={bare} rmw={}',
        '16 communication_case case def={} use={n,out} rmw={}',
        '17 expression_statement body def={} use={sent} rmw={}',
        '18 communication_case case def={call} use={} rmw={call}', -- writes call AND reads it (call.donec)
        '20 expression_statement - def={} use={after} rmw={}',
        '21 send_statement - def={} use={n,out} rmw={}',
    }, (swrows()))
end)

test('go flow: on the type switch and select the expression IR reads exactly what du reads (CART-2261)', function ()
    if not parser_available('go') then skip 'no go parser' end
    local _, e = swrows()
    local bad = {}
    for _, d in ipairs(expr.gate(e.fl, 'go')) do
        bad[#bad + 1] = ('L%d missing={%s} extra={%s}'):format(d.line, table.concat(d.missing, ','), table.concat(d.extra, ','))
    end
    eq({}, bad)
end)

test('go flow: a select with no default cannot be skipped; a switch with no default still can (CART-2261)', function ()
    if not parser_available('go') then skip 'no go parser' end
    local flow = require 'cartograph.flow'
    local e = assert(expr.of_text(table.concat({
        'package m',
        'func f(ch chan int, n int) {',
        '\tselect {',          -- 3
        '\tcase <-ch:',
        '\t\ta()',
        '\t}',
        '\tswitch n {',        -- 7
        '\tcase 1:',
        '\t\tb()',
        '\t}',
        '\tc()',               -- 11
        '}', '' }, '\n'), 'go'))
    local fl = e.fl
    local cfg = flow.succ and flow.succ(fl) or flow.successors(fl)
    local function at(l, t) for i, s in ipairs(fl.stmts) do if s.l == l and s.t == t then return i end end end
    local sel, sw, after = at(3, 'select_statement'), at(7, 'expression_switch_statement'), at(11, 'expression_statement')
    local function succ(i, j) for _, x in ipairs(cfg.succ[i] or {}) do if x == j then return true end end return false end
    ok(sel and sw and after, 'rows found')
    ok(not succ(sel, sw), 'the select blocks until an arm runs: no edge past it')
    ok(succ(sw, after), 'a switch with no default may match nothing: the head reaches what follows')
end)

test('go df: the independent collector agrees with flow on the type switch and select — dfparity finds nothing (CART-2261)', function ()
    if not parser_available('go') then skip 'no go parser' end
    -- (tools/dfparity.lua: coarse(flow) against df's own collect_mentions, the oracle the df gate runs. Without the
    -- collector's two go rows — the type-switch alias, a receive's target — it reads these as df / flow over-collects)
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    local fd = assert(io.open(root .. '/m.go', 'w')); fd:write(SW); fd:close()
    -- (legacy_df: the extraction the df gate runs, where df IS collect_mentions — the default one derives df otherwise)
    local data = require('cartograph.providers.treesitter').extract(root, { legacy_df = true })
    data.root = root
    local r = dofile(vim.fn.getcwd() .. '/tools/dfparity.lua').check(data)
    vim.fn.delete(root, 'rf')
    ok(r.nstmt > 0, 'statements were compared: ' .. tostring(r.nstmt))
    eq({}, r.cats, 'no divergence class')
end)
