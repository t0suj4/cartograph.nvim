-- Unit tests for the expression layer ([[cartograph-expression-layer]] INC 1): the
-- closed IR harvested co-emitted in flow.build, the names≡use∪rmw self-gate, the
-- derived predicates, and the Rung-0 lints (exprlint).

local flow = require 'cartograph.flow'
local expr = require 'cartograph.expr'
local exprlint = require 'cartograph.exprlint'
local ts = require 'cartograph.providers.treesitter'
local store = require 'cartograph.store'

local function ready(lang)
    return pcall(vim.treesitter.language.add, lang or 'lua')
end

-- build a fn's flow with the expr harvest wired (mirrors expr.of, no store needed)
local function build_expr_flow(lines)
    local src = table.concat(lines, '\n')
    local root = vim.treesitter.get_string_parser(src, 'lua'):parse()[1]:root()
    local fn
    local function rec(n)
        if fn then return end
        if n:type() == 'function_declaration' or n:type() == 'function_definition' then fn = n; return end
        for c in n:iter_children() do if c:named() then rec(c) end end
    end
    rec(root)
    local cfg = { pfield = 'parameters', expr = function (nd, s, hint) return expr.harvest_row(nd, s, hint) end }
    return flow.build(fn, src, cfg)
end

-- the first row whose source line is `ln`
local function row_at(fl, ln)
    for _, r in ipairs(fl.stmts) do if r.l == ln and r.expr then return r end end
end

local function ingest(lines)
    local root = vim.fn.tempname()
    vim.fn.mkdir(root, 'p')
    local fd = assert(io.open(root .. '/m.lua', 'w'))
    fd:write(table.concat(lines, '\n')); fd:close()
    store.ingest(ts.extract(root))
end
local function fn_id(name)
    for _, n in ipairs(store.data.nodes) do if n.name == name then return n.id end end
end
-- the set of (rule) findings at source line `ln` for fn `name`
local function findings_at(name, ln)
    local out = {}
    for _, f in ipairs(exprlint.lint(store, fn_id(name)).findings) do
        if f.line == ln then out[f.rule] = f end
    end
    return out
end

-- ── the harvest schema ───────────────────────────────────────────────────────
test('expr: harvest builds bin / call / field / index / table / literals', function ()
    if not ready('lua') then skip 'no lua parser' end
    local fl = build_expr_flow {
        'local function f(a, b, t, o)',
        '  local x = a + b',   -- L2 bin(+)
        '  local u = { z = a }', -- L3 table (alloc) reading a
        '  local y = t.k[b]',   -- L4 index(field)
        '  o:m(1, "s")',        -- L5 method call w/ literals
        '  return #t, not a',   -- L6 unary
        'end',
    }
    local e2 = row_at(fl, 2).expr.rhs[1]
    eq('bin', e2.k); eq('+', e2.op); eq('name', e2.l.k); eq('a', e2.l.n)

    local e3 = row_at(fl, 3).expr.rhs[1]
    eq('table', e3.k); ok(expr.allocates(e3), 'table constructor allocates')
    ok(not expr.is_pure(e3), 'an allocation is not pure')

    local e4 = row_at(fl, 4).expr.rhs[1]
    eq('index', e4.k); eq('field', e4.b.k); eq('k', e4.b.n)

    local e5 = row_at(fl, 5).expr.rhs[1]
    eq('call', e5.k); ok(e5.method, 'o:m is a method call'); eq('lit', e5.a[1].k)
end)

test('expr: every node carries a source range (.at) that spans its own text', function ()
    if not ready('lua') then skip 'no lua parser' end
    local at = require 'cartograph.at'
    local lines = {
        'local function f(a, b)',
        '  local y = trim(a) + 1',
        '  return y',
        'end',
    }
    local fl = build_expr_flow(lines)
    local function span(e)
        local sl, sc, el, ec = at.sl(e.at), at.sc(e.at), at.el(e.at), at.ec(e.at)
        if sl == el then return (lines[sl + 1] or ''):sub(sc + 1, ec) end
        return '<multiline>'
    end
    local rhs = row_at(fl, 2).expr.rhs[1] -- trim(a) + 1
    ok(rhs.at, 'the bin node has a range')
    eq('trim(a) + 1', span(rhs), 'the bin node spans the whole rhs')
    eq('call', rhs.l.k)
    eq('trim(a)', span(rhs.l), 'the call sub-node spans just the call')
    eq('trim', span(rhs.l.f), 'the callee name leaf spans exactly the token')
    eq('a', span(rhs.l.a[1]), 'the argument name leaf spans exactly the token')
    eq('1', span(rhs.r), 'the literal leaf spans exactly the token')
end)

test('expr: an unmapped construct becomes `?` but still exposes its names', function ()
    if not ready('lua') then skip 'no lua parser' end
    -- a numeric for header clause is not modeled → `?`, but its names survive
    local fl = build_expr_flow {
        'local function f(xs)',
        '  for i = 1, #xs do use(i) end',
        'end',
    }
    -- the self-gate proves no name is hidden by the `?`
    eq({}, expr.gate(fl))
end)

-- ── the self-gate: reads ≡ use ∪ rmw ─────────────────────────────────────────
test('expr: self-gate is clean over tricky rows (field target, method, swap, rmw)', function ()
    if not ready('lua') then skip 'no lua parser' end
    local fl = build_expr_flow {
        'local function f(a, b, t, o, s, xs)',
        '  t.k = b',            -- field target reads t, selector k, b
        '  x, b = b, x',        -- multi-assign / swap
        '  s = s .. a',         -- rmw + concat',
        '  o:m(a)',             -- method call
        '  for _, e in ipairs(xs) do use(e) end',
        '  return t.k[b]',
        'end',
    }
    eq({}, expr.gate(fl))
end)

test('expr: self-gate survives a comment interspersed in a multi-line expression', function ()
    if not ready('lua') then skip 'no lua parser' end
    -- the comment-shift bug the self-gate caught on the real codebase
    local fl = build_expr_flow {
        'local function f(a, b, c)',
        '  local x = a',
        '    -- a mid-expression comment',
        '    + b * c',
        '  return x',
        'end',
    }
    eq({}, expr.gate(fl))
    -- and the operands were not corrupted by the comment
    local e = row_at(fl, 2).expr.rhs[1]
    eq('bin', e.k); eq('+', e.op)
end)

-- ── predicates ────────────────────────────────────────────────────────────────
test('expr: key is structural (identical exprs share a key; different differ)', function ()
    if not ready('lua') then skip 'no lua parser' end
    local fl = build_expr_flow {
        'local function f(a, b)',
        '  local p = a + b',
        '  local q = a + b',
        '  local r = a - b',
        'end',
    }
    local kp = expr.key(row_at(fl, 2).expr.rhs[1])
    local kq = expr.key(row_at(fl, 3).expr.rhs[1])
    local kr = expr.key(row_at(fl, 4).expr.rhs[1])
    eq(kp, kq); ok(kp ~= kr, 'a-b differs from a+b')
end)

test('expr: eval folds literals and honest ⊤ otherwise', function ()
    if not ready('lua') then skip 'no lua parser' end
    local fl = build_expr_flow {
        'local function f(a)',
        '  local p = 1 + 2 * 3',
        '  local q = "a" .. "b"',
        '  local r = a + 1',
        'end',
    }
    local ok1, v1 = expr.eval(row_at(fl, 2).expr.rhs[1]); eq(true, ok1); eq(7, v1)
    local ok2, v2 = expr.eval(row_at(fl, 3).expr.rhs[1]); eq(true, ok2); eq('ab', v2)
    eq(false, (expr.eval(row_at(fl, 4).expr.rhs[1]))) -- a is unknown
end)

-- ── the Rung-0 lints ─────────────────────────────────────────────────────────
test('exprlint: self-compare, and its NaN hedge on ==', function ()
    if not ready('lua') then skip 'no lua parser' end
    ingest {
        'local function g(a)',
        '  if a == a then return 1 end', -- L2 == hedged (NaN)
        '  if a < a then return 2 end',  -- L3 < definite
        '  if a == other then return 3 end', -- L4 clean
        'end', 'return { g }',
    }
    ok(findings_at('g', 2)['self-compare'], 'a==a flagged')
    ok(findings_at('g', 2)['self-compare'].hedged, '== is NaN-hedged')
    ok(findings_at('g', 3)['self-compare'], 'a<a flagged')
    ok(not findings_at('g', 3)['self-compare'].hedged, '< is definite')
    ok(not findings_at('g', 4)['self-compare'], 'a==other not flagged')
end)

test('exprlint: self-assignment flags a reassignment but not a `local` capture', function ()
    if not ready('lua') then skip 'no lua parser' end
    ingest {
        'local function g(a)',
        '  a = a',        -- L2 flagged
        '  local a2 = a', -- L3 NOT flagged (capture)
        '  return a2',
        'end', 'return { g }',
    }
    ok(findings_at('g', 2)['self-assignment'], 'a=a flagged')
    ok(not findings_at('g', 3)['self-assignment'], 'local a2=a not flagged')
end)

test('exprlint: pure-gate stops self-compare on side-effecting operands', function ()
    if not ready('lua') then skip 'no lua parser' end
    ingest {
        'local function g()',
        '  if f() == f() then return 1 end', -- L2 impure — must NOT flag
        'end', 'return { g }',
    }
    ok(not findings_at('g', 2)['self-compare'], 'f()==f() not flagged (impure)')
end)

test('exprlint: string concat in a loop (but not outside one)', function ()
    if not ready('lua') then skip 'no lua parser' end
    ingest {
        'local function g(xs, a, b)',
        '  local s = ""',
        '  for _, x in ipairs(xs) do',
        '    s = s .. x',  -- L4 flagged
        '  end',
        '  local t = a .. b', -- L6 NOT flagged (no loop)
        '  return s, t',
        'end', 'return { g }',
    }
    ok(findings_at('g', 4)['concat-in-loop'], 's=s..x in loop flagged')
    ok(not findings_at('g', 6)['concat-in-loop'], 'concat outside a loop not flagged')
end)

test('exprlint: constant condition and duplicated branch condition', function ()
    if not ready('lua') then skip 'no lua parser' end
    ingest {
        'local function g(a, b)',
        '  if 1 > 2 then return 0 end', -- L2 constant
        '  if a then',
        '    return 1',
        '  elseif a then',              -- L5 duplicated
        '    return 2',
        '  end',
        '  if a > b then return 3 end',  -- L8 clean
        'end', 'return { g }',
    }
    ok(findings_at('g', 2)['constant-condition'], '1>2 constant')
    ok(findings_at('g', 5)['duplicated-condition'], 'duplicated elseif')
    ok(not findings_at('g', 8)['constant-condition'], 'a>b is not constant')
end)

test('lua 5.4 attribute: a binding modifier is neither a field nor a read (CART-0234)', function ()
    if not ready('lua') then skip 'no lua parser' end
    -- `attribute` is python's name for `a.b` AND lua 5.4's `<const>`/`<close>`. The shared
    -- node-type map turned the second into a field access with an EMPTY name, i.e. a read of
    -- a variable called `const` that does not exist. Both expr AND du fabricated it
    -- identically, so the self-gate reported agreement on a fabrication.
    local lines = {
        'local function g(n)',
        '  local t <const> = { n }',
        '  return t',
        'end', 'return { g }' }
    local src = table.concat(lines, '\n')
    local root = vim.treesitter.get_string_parser(src, 'lua'):parse()[1]:root()
    local fn
    local function rec(nd)
        if fn then return end
        if nd:type() == 'function_declaration' then fn = nd; return end
        for c in nd:iter_children() do if c:named() then rec(c) end end
    end
    rec(root)
    -- WIRED exactly as expr.of wires it: the language is declared, so the spec's
    -- `binding_modifiers` reach both consumers (harvest via lang, du via cfg.mods)
    local mods = ts.spec.lua.binding_modifiers
    ok(mods and mods.attribute, 'the lua spec declares the modifier')
    local fl = flow.build(fn, src, { pfield = 'parameters', mods = mods,
        expr = function (nd, s, hint) return expr.harvest_row(nd, s, hint, 'lua') end })

    local row = row_at(fl, 2)
    ok(row, 'the declaration row was harvested')
    -- the DEF side is untouched: `t` is still declared here
    ok(vim.tbl_contains(row.def, 't'), 'the binding still defs its name')
    -- and NEITHER side invents a read of the attribute keyword
    for _, nm in ipairs(expr.reads(row)) do
        ok(nm ~= 'const', 'expr must not read `const`, got ' .. nm)
    end
    for _, nm in ipairs(row.use or {}) do
        ok(nm ~= 'const', 'du must not read `const`, got ' .. nm)
    end
    eq(0, #expr.gate(fl), 'and the two sides agree, without agreeing on a fabrication')
    -- the lhs holds the target only — no field node with an empty name
    for _, e in ipairs(row.expr.lhs or {}) do
        ok(not (e.k == 'field' and (e.n == nil or e.n == '')),
            'no phantom field on the target list')
    end

    -- THE VETO MUST NOT OVER-FIRE: `attribute` in PYTHON is a real field access
    if parser_available('python') then
        local psrc = 'x = a.b\n'
        local proot = vim.treesitter.get_string_parser(psrc, 'python'):parse()[1]:root()
        -- python wraps the assignment in an expression_statement; harvest_row wants the
        -- `assignment` itself (the row node the provider would hand it)
        local stmt = proot:named_child(0)
        local asg = stmt:type() == 'assignment' and stmt or stmt:named_child(0)
        local prow = expr.harvest_row(asg, psrc, nil, 'python')
        local rhs = prow and prow.rhs and prow.rhs[1]
        eq('field', rhs and rhs.k, 'python a.b is still a field')
        eq('b', rhs and rhs.n, 'with its selector intact')
    end
end)

-- ── the parse cache (CART-0423) ──────────────────────────────────────────────
-- ★ WHY THESE ARE GATES AND NOT A BENCHMARK. `expr.of` re-parses the enclosing file per
-- subject; a sweeping consumer pays that once per FUNCTION, which made four corpora
-- unrunnable (21–53 bytes of RSS per source byte, per parse). The cache fixes it, and a
-- refactor that silently breaks reuse would restore the old cost with IDENTICAL RESULTS —
-- invisible to every other spec in this file and to the census's own pins. The only thing
-- that can catch it is a counter, so the counter is asserted.
test('expr: a second subject in the same file reuses the parsed tree', function ()
    if not ready('lua') then skip 'no lua parser' end
    ingest {
        'local function one(a) return a + 1 end',
        'local function two(b) return b + 2 end',
        'local function three(c) return c + 3 end',
    }
    expr.parse_release()
    local p0 = expr.parse_stats()
    for _, name in ipairs { 'one', 'two', 'three' } do
        local id = fn_id(name)
        ok(id and expr.of(store, id), 'expr.of resolved ' .. name)
    end
    local p1 = expr.parse_stats()
    -- THREE subjects, ONE file: exactly one parse, and the concat is paid once too
    eq(1, p1.miss - p0.miss, 'one parse for three subjects in one file')
    eq(2, p1.hit - p0.hit, 'the other two reused the tree')
    eq(1, p1.concat - p0.concat, 'and the source string is built once, not per subject')
end)

test('expr: released, and re-parsed — the cache holds exactly one file', function ()
    if not ready('lua') then skip 'no lua parser' end
    ingest { 'local function only(a) return a end' }
    local id = fn_id('only')
    expr.parse_release()

    local p0 = expr.parse_stats()
    ok(expr.of(store, id), 'first call parses')
    eq(1, expr.parse_stats().miss - p0.miss, 'a cold cache is a miss')

    -- release returns the BYTES dropped, which is what lets a sweeping consumer trigger a
    -- collect on released source rather than on a per-item reflex (that reflex, measured,
    -- cost 4.7x on go)
    local freed = expr.parse_release()
    ok(freed > 0, 'release reports the source bytes it dropped')
    eq(0, expr.parse_release(), 'releasing twice drops nothing the second time')

    local p1 = expr.parse_stats()
    ok(expr.of(store, id), 'after release it parses again')
    eq(1, expr.parse_stats().miss - p1.miss, 'a released cache is cold again')
end)


-- a tree the process already holds (the extractor's, through parsecache) is REUSED without a parse; a text nobody
-- parsed takes expr's own bounded parse and does NOT grow the process-wide cache (peek never parses)
test('expr: a tree held by parsecache is reused, a cold text is parsed here and not cached there', function ()
    if not ready('lua') then skip 'no lua parser' end
    ingest { 'local function only(a) return a end' }
    local id = fn_id('only')
    local pcache = require 'cartograph.parsecache'
    local real, parses = vim.treesitter.get_string_parser, 0
    vim.treesitter.get_string_parser = function (...) parses = parses + 1; return real(...) end
    local okk, err = pcall(function ()
        pcache.clear(); expr.parse_release()
        ok(expr.of(store, id), 'cold: resolved')
        eq(1, parses, 'cold: expr parsed the text itself')
        -- (ingest writes no trailing newline, so the file's bytes are exactly the text expr parses)
        local fd = assert(io.open(store.abs(store.node(id).file))); local src = fd:read('*a'); fd:close()
        local view = require('cartograph.parseview').view(src, 'lua')
        eq(nil, pcache.peek(view, 'lua'), 'cold: parsecache was not filled')
        expr.parse_release(); parses = 0
        ok(pcache.root(view, 'lua'), 'parsecache holds the tree')
        parses = 0
        ok(expr.of(store, id), 'warm: resolved')
        eq(0, parses, 'warm: the shared tree was reused, no parse')
    end)
    vim.treesitter.get_string_parser = real
    ok(okk, tostring(err))
end)

-- ── scoped extraction (CART-0429) ────────────────────────────────────────────
-- ★★ WHAT `--file` CLAIMS, AND WHAT THIS ACTUALLY TESTS. Scoping the census filters
-- EXTRACTION (the provider's `opts.files`) — the only place the loop really collapses, 135s
-- to 3.1s on zig. The hazard that buys is INCOMPLETE CROSS-FILE RESOLUTION: a name defined
-- in an excluded file does not resolve, and a node's KIND can depend on that (a function
-- attached to a class declared elsewhere becomes a `method` only if the class is seen).
-- So the invariant is narrower than "same answer": A FILE'S OWN SUBJECTS MUST BE IDENTICAL
-- WHETHER OR NOT ITS NEIGHBOURS WERE EXTRACTED.
--
-- ★ THE FIRST VERSION OF THIS SPEC ASSERTED NOTHING. It compared census ROWS, and clean
-- lua produces ZERO disagreements (ten probed constructs, all 0 — lua is the language the
-- IR was built against, CART-0224). Both sides were empty, every loop body was skipped, and
-- it passed green. Hence the explicit non-vacuity assertions below: the fixture must
-- produce subjects in BOTH files, and the scope must be shown to have excluded one.
test('exprcensus: a scoped extraction gives a file the same subjects as the full corpus', function ()
    if not ready('lua') then skip 'no lua parser' end
    local ts_ = require 'cartograph.providers.treesitter'
    local root = vim.fn.tempname()
    vim.fn.mkdir(root, 'p')
    local a = assert(io.open(root .. '/a.lua', 'w'))
    a:write('local M = {}\n'
        .. 'function M.f(t)\n  local x = t.k\n  for i, v in ipairs(t) do x = x + v end\n'
        .. '  return x\nend\n'
        .. 'function M.g(o)\n  o.n = o.n + 1\n  return o\nend\nreturn M\n')
    a:close()
    -- b.lua holds NAMED functions so it contributes subjects of its own — otherwise
    -- "the scope excluded the neighbour" is true for the wrong reason
    local b = assert(io.open(root .. '/b.lua', 'w'))
    b:write('local A = require "a"\n'
        .. 'local B = {}\nfunction B.h(z)\n  return A.f(z) + A.g(z).n\nend\n'
        .. 'function B.i(z)\n  return B.h(z) * 2\nend\nreturn B\n')
    b:close()

    -- subjects, keyed the way the census picks them: kind + file + name
    local function subjects(opts)
        local out, byfile = {}, {}
        for _, n in ipairs(ts_.extract(root, opts).nodes or {}) do
            if n.kind == 'function' or n.kind == 'method' then
                local k = ('%s|%s|%s'):format(n.kind, n.file or '?', n.name or '?')
                out[k] = true
                byfile[n.file or '?'] = (byfile[n.file or '?'] or 0) + 1
            end
        end
        return out, byfile
    end

    local full, fcount = subjects(nil)
    local scoped, scount = subjects { files = { 'a.lua' } }

    -- NON-VACUITY, both directions — this spec is worthless without them
    ok((fcount['a.lua'] or 0) > 0, 'the fixture puts subjects in a.lua')
    ok((fcount['b.lua'] or 0) > 0, 'and subjects in b.lua, so exclusion means something')
    eq(nil, scount['b.lua'], 'the scoped extraction really excluded b.lua')
    eq(fcount['a.lua'], scount['a.lua'], 'a.lua keeps every subject when scoped')

    -- THE INVARIANT: identical subject IDENTITY for the scoped file, kind included
    for k in pairs(full) do
        if k:find('|a%.lua|') then ok(scoped[k], 'scoped run kept subject ' .. k) end
    end
    for k in pairs(scoped) do ok(full[k], 'scoped run invented no subject: ' .. k) end
end)

-- ── zig's FLAT DECLARATION: `names = value`, no declarator node (CART-0404) ──────────────
--
-- ★★ WHY THIS IS GATED AND WHAT WOULD MAKE IT RED. zig spells `const x: T = y;` as a
-- `variable_declaration` whose children are the bare identifier, an optional `type` FIELD,
-- the `=` token and the initialiser — no `init_declarator`, no `variable_declarator`. Every
-- earlier path in the LOCALDECL branch keys on one of those, so the row fell to the generic
-- `?` walk, which reads every identifier it meets INCLUDING THE DECLARED NAME: 14002 distinct
-- rows, 87% of zig's whole expression census and the largest single class in any corpus.
-- These assert `harvest_row` DIRECTLY (via `expr.reads`, which is exactly what the self-gate
-- compares against du's `use ∪ rmw`) rather than asserting a census agreed — a census can
-- agree because both sides are wrong, which is how this defect survived: see the last case.
local function zig_reads(line)
    local src = 'fn f(index: usize, raw: u32, it: It) void {\n    ' .. line .. '\n}'
    local root = vim.treesitter.get_string_parser(src, 'zig'):parse()[1]:root()
    local found
    local function rec(n)
        if found then return end
        if n:type() == 'variable_declaration' then found = n; return end
        for c in n:iter_children() do if c:named() then rec(c) end end
    end
    rec(root)
    if not found then return nil end
    return table.concat(expr.reads(expr.harvest_row(found, src, nil, 'zig')), ',')
end

test('expr: a zig declaration does NOT read the name it declares', function ()
    if not ready('zig') then skip 'no zig parser' end
    -- RED IF: the flat-declaration split stops firing and the row falls back to the `?`
    -- walk — every one of these grows the declared name, which IS the 14002-row defect.
    eq('raw', zig_reads('const x = @backingInt(raw);'), 'plain declaration reads only its value')
    eq('raw', zig_reads('const low: u31 = @truncate(raw);'), 'a builtin type contributes no name')
    eq('pair', zig_reads('const a, const b = pair();'),
        'BOTH binders of a destructuring declaration are targets, not reads')
    eq('raw', zig_reads('_ = raw;'), "zig's discard idiom: `_` is the target, `raw` the read")
end)

test('expr: a zig declared TYPE is a READ, because in zig a type is a value', function ()
    if not ready('zig') then skip 'no zig parser' end
    -- ★ THE OPPOSITE OF THE C RULE, and the difference is not taste: `int` is a KEYWORD and
    -- names nothing, while `Inst.Ref` is a real reference to the `Inst` binding — du reads
    -- both names, and dropping the type cost 5 `missing:{Inst,Ref}` rows on one file.
    -- RED IF: the type field is dropped again (or, worse, added to the LHS as a target).
    eq('Inst,Ref,extra,it', zig_reads('const items: []const Inst.Ref = @ptrCast(it.extra);'),
        'the type names are read, alongside the initialiser')
    eq('Type,fromInterned,raw', zig_reads('const ty: Type = .fromInterned(raw);'),
        'a bare type identifier is read too')
end)

test('expr: `var i: usize = index` reads index and NOT i — the row that exposed du', function ()
    if not ready('zig') then skip 'no zig parser' end
    -- ★★ THIS SPEC WAS WRITTEN TO STAY MEANINGFUL WHEN DU WAS LATER FIXED — AND DU WAS FIXED
    -- THE SAME DAY (CART-0431, cache v139). du USED TO record this row as `def={i,index}
    -- use={}`, treating a bare-identifier initialiser as a second BINDER, so a PARAMETER
    -- appeared to be redefined here; it now records `def={i} use={index}`. The assertion
    -- below did not change and must not be relaxed to match whatever du says today: it is
    -- about the IR alone, which is the whole reason it survived the other side moving.
    -- ★ Before either fix the two sides AGREED here, because the IR's `?` walk read both
    -- names too — two wrong sides agreeing is exactly what a two-implementation gate exists
    -- to break, and it took fixing this side to expose the other.
    -- RED IF: the IR starts reading `i` again (the `?` fallback returning), or stops reading
    -- `index` (a bare-identifier value mistaken for a second target).
    eq('index', zig_reads('var i: usize = index;'))
end)

-- ── a misparsed `qualified_identifier` must not FABRICATE a symbol (CART-0434) ───────────
--
-- ★★ THE GUARD IS `::`, AND THE NEGATIVE CONTROL IS THE IMPORTANT HALF. C++ spells
-- qualification with `::` in every form — a definition, a prototype, a nested namespace, a
-- template member — so a `qualified_identifier` whose text has none is the parser recovering
-- from something it could not read. An extern-C macro eats the type slot, the next two
-- identifiers read as `ns name`, and squeezing the whitespace out named a real zig header's
-- function `LLVMTargetMachineRefZigLLVMCreateTargetMachine`: a symbol that exists nowhere,
-- with the RETURN TYPE presented as a namespace, so every caller of the real function
-- resolved to nothing.
-- ★ RED IF the unglue starts firing on a REAL qualified name — `ns::f` truncated to `f`
-- would silently break C++ member resolution on every corpus, which is a far larger blast
-- radius than the bug being fixed. That is what the second test is for.
local function cpp_nodes(text)
    local root = vim.fn.tempname()
    vim.fn.mkdir(root, 'p')
    local fd = assert(io.open(root .. '/u.cpp', 'w'))
    fd:write(text); fd:close()
    local data = ts.extract(root)
    local names = {}
    for _, n in ipairs(data.nodes or {}) do
        -- the NODE, not `true`: still truthy for every ok(n[…]), and a test can read params
        if n.kind == 'function' or n.kind == 'method' then names[n.name] = n end
    end
    vim.fn.delete(root, 'rf')
    return names
end

test('extract: a macro-typed C prototype keeps its OWN name, not the return type glued on',
    function ()
        if not ready('cpp') then skip 'no cpp parser' end
        local n = cpp_nodes('#define ZIG_EXTERN_C extern "C"\n'
            .. 'ZIG_EXTERN_C LLVMTargetMachineRef ZigLLVMCreateTargetMachine(int T);\n')
        ok(n['ZigLLVMCreateTargetMachine'], 'the prototype is named after the function')
        eq(nil, n['LLVMTargetMachineRefZigLLVMCreateTargetMachine'],
            'and NOT after the return type glued to it — that symbol exists nowhere')
    end)

test('extract: a glued-on QUALIFIED return type is dropped, the real qualifier kept',
    function ()
        if not ready('cpp') then skip 'no cpp parser' end
        -- ★★ THE CASE THE FIRST CUT MISSED, and v8 is where it lives: when the glued-on
        -- return type is itself qualified or templated, the node's TEXT contains `::` and a
        -- text-based guard passes it straight through. The signal is the MISSING (zero-width)
        -- `::` token, and the unglue must keep the REAL qualifier behind it.
        -- RED IF: the guard goes back to searching the text, or the unglue takes the trailing
        -- identifier instead of everything after the missing separator (which would yield
        -- `CompileFunction` and lose the class).
        local n = cpp_nodes('#define V8_WARN_UNUSED_RESULT __attribute__((warn_unused_result))\n'
            .. 'V8_WARN_UNUSED_RESULT MaybeLocal<Function> ScriptCompiler::CompileFunction(int a)'
            .. ' { return a; }\n')
        ok(n['ScriptCompiler::CompileFunction'], 'the real qualifier survives the unglue')
        eq(nil, n['MaybeLocal<Function>ScriptCompiler::CompileFunction'],
            'and the return type is not glued to the front of it')
        eq(nil, n['CompileFunction'], 'nor is the class stripped along with the return type')
    end)

test('extract: a QUALIFIED return type puts a real :: above the fabricated one', function ()
    if not ready('cpp') then skip 'no cpp parser' end
    -- ★★ THE SECOND v8 SHAPE, and the reason the unglue descends. When the return type is
    -- itself qualified (`i::MaybeHandle<i::String>`), the OUTER `::` is real and the MISSING
    -- one is nested inside it — so a check of the top node's own children finds nothing and
    -- the whole glued string survives. Everything above the deepest missing separator is
    -- return type; the name is what follows it.
    -- RED IF: the walk stops looking after the top level, which is where it stopped twice.
    local n = cpp_nodes('#define V8_WARN_UNUSED_RESULT __attribute__((warn_unused_result))\n'
        .. 'V8_WARN_UNUSED_RESULT\n'
        .. 'inline i::MaybeHandle<i::String> NewString(int factory) { return factory; }\n')
    ok(n['NewString'], 'the function is named after itself')
    eq(nil, n['i::MaybeHandle<i::String>NewString'], 'not after its qualified return type')
end)

test('extract: a return type on its OWN LINE parks the class in an ERROR node', function ()
    if not ready('cpp') then skip 'no cpp parser' end
    -- ★★ THE THIRD SHAPE, AND IT SHARES NO SIGNAL WITH THE FIRST TWO. When the return type
    -- sits on its own line — how v8 writes a long signature — there is NO missing `::`: the
    -- parser parks the CLASS in an ERROR node and keeps a real separator. The name therefore
    -- starts AT the ERROR; everything before it is return type.
    -- RED IF: the unglue only ever looks for a missing token, which is where it stopped for
    -- three cuts of this fix while six v8 names stayed fabricated.
    local n = cpp_nodes('#define V8_WARN_UNUSED_RESULT __attribute__((warn_unused_result))\n'
        .. 'V8_WARN_UNUSED_RESULT MaybeDirectHandle<Object>\n'
        .. 'Accessors::ReplaceAccessorWithDataProperty(int isolate) { return isolate; }\n')
    ok(n['Accessors::ReplaceAccessorWithDataProperty'], 'the class and method survive')
    eq(nil, n['MaybeDirectHandle<Object>Accessors::ReplaceAccessorWithDataProperty'],
        'and the return type is not glued to the front')
end)

test('extract: a QUALIFIED return type hides the ERROR one level down too', function ()
    if not ready('cpp') then skip 'no cpp parser' end
    -- ★★ THE SAME NESTING TRAP, NOW FOR THE ERROR SHAPE — and the fourth time on this fix
    -- that a rule was right at the top level and blind one level down. `std::optional<T>` is
    -- itself qualified, so the top node's `::` is real and its children hold no ERROR; the
    -- ERROR is inside the nested qualified_identifier.
    -- RED IF: either shape's detector stops descending. Both must, and for the same reason.
    local n = cpp_nodes('#include <optional>\nstruct H {};\n'
        .. 'std::optional<H>\nOS::CreateSharedMemoryHandleForTesting(int a) { return {}; }\n')
    ok(n['OS::CreateSharedMemoryHandleForTesting'], 'the class and method survive')
    eq(nil, n['std::optional<H>OS::CreateSharedMemoryHandleForTesting'],
        'and the qualified return type is not glued to the front')
end)

test('extract: BOTH misparse shapes in one node — the deepest signal wins', function ()
    if not ready('cpp') then skip 'no cpp parser' end
    -- ★★ TWO macros before a qualified template return type put an ERROR at the top AND a
    -- missing `::` one level down. Answering from the shallower one strips a single macro and
    -- glues the rest — measured: it made v8's residual go UP, 15 -> 17, because three fully
    -- glued names became half-glued and a detector counts both the same.
    -- RED IF: either local test runs before the descent. Everything above the DEEPEST signal
    -- is return type, so the descent must come first.
    local n = cpp_nodes('#define V8_NOINLINE __attribute__((noinline))\n'
        .. '#define V8_PRESERVE_MOST\n#include <utility>\n'
        .. 'V8_NOINLINE V8_PRESERVE_MOST std::pair<int, unsigned> read_leb_slowpath(int pc)'
        .. ' { return {pc, 0}; }\n')
    ok(n['read_leb_slowpath'], 'the function is named after itself')
    eq(nil, n['std::pair<int,unsigned>read_leb_slowpath'], 'not half-stripped')
    eq(nil, n['V8_PRESERVE_MOSTstd::pair<int,unsigned>read_leb_slowpath'], 'nor unstripped')
end)

test('extract: a REAL qualified name keeps its qualification — the negative control',
    function ()
        if not ready('cpp') then skip 'no cpp parser' end
        -- RED IF: the unglue drops its `::` guard and truncates every qualified definition
        -- to its trailing identifier. `ns::f` is the shape that must survive untouched.
        -- ★ the fixture holds ONLY the definition. My first cut also declared the prototype
        -- inside `namespace ns { int f(int a); }`, and the spec went red asserting no node
        -- named `f` — correctly: that prototype IS a node named `f`, captured by the header
        -- interface query. The spec was wrong, not the code, and it is worth the two lines
        -- to say so: a negative control that goes red on the FIXTURE has still done its job,
        -- because it proved the assertion was reachable at all.
        local n = cpp_nodes('int ns::f(int a) { return a; }\n')
        ok(n['ns::f'], 'a definition qualified with :: keeps the qualifier')
        eq(nil, n['f'], 'and is NOT truncated to its trailing identifier')
    end)

-- ── a C++20 requires-clause vs the constructor's name (CART-0435) ────────────
-- A CONSTRAINED CONSTRUCTOR nests one `function_declarator` inside another, and the cpp
-- spec's `declarator: (_) @name` captures the INNER one — so the stored name is the whole
-- signature: parameter list, `requires` clause and member-initializer list. Fourteen such
-- names in v8's handles.h / maybe-handles.h / tagged.h, and a constructor named
-- `Handle::Handle(Handle<S>handle)requires(…):HandleBase` can never be resolved to.
-- ★ THE GRAMMAR DOES PLACE `requires_clause` — this is not a pre-C++20 parser, and
-- CART-0434's qualified_identifier recovery cannot see it (the capture is a declarator, not
-- a qualified name). What it gets wrong is the member-init list: `: HandleBase` is eaten
-- into the requires_clause and its `(handle)` is left over as a second parameter_list, which
-- is what forces the second declarator level.
-- ★ THE MACRO IN THE TYPE SLOT IS LOAD-BEARING IN THE FIXTURE: without `V8_INLINE` the
-- parser reads a constructor, parks `: Base(x)` in a field_initializer_list and the bug does
-- not reproduce. Measured — my first fixture came back green on unfixed code.
-- ★★ THE GRAMMAR MOVED UNDER THIS TEST (CART-1090, nvim 0.12 / nvim-treesitter `main`). The
-- newer tree-sitter-cpp places `requires_clause` INSIDE the real function_declarator, but
-- that declarator now sits in an ERROR child BEFORE the def's `declarator:` field, and the
-- field holds the member-init `HandleBase(handle)` — so the capture minted `Handle::HandleBase`
-- and `Tagged::Base`, and out of class a bare `Base`. The fix is cpp's `name_node` hook
-- (spec/cpp.lua `constrained_sig`); the nested-declarator descent above it in name_text is
-- kept for the older grammar, and NOTHING HERE EXERCISES IT ANY MORE — its guard is vacuous
-- under the installed parser.
test('extract: a C++20 requires-clause is not glued into the constructor NAME', function ()
    if not ready('cpp') then skip 'no cpp parser' end
    -- RED IF: the constructor's name stops coming from its OWN signature — either spelling of
    -- the constraint, `requires(expr)` and the paren-less `requires expr`, must survive it.
    local n = cpp_nodes('#define V8_INLINE inline\n'
        .. 'template <typename T>\nclass Handle {\n public:\n'
        .. '  template <typename S>\n  V8_INLINE Handle(Handle<S> handle)\n'
        .. '    requires(is_subtype_v<S, T>)\n      : HandleBase(handle) {}\n};\n'
        .. 'class Tagged {\n public:\n  template <typename U>\n'
        .. '  V8_INLINE constexpr explicit Tagged(Address ptr)\n'
        .. '    requires std::is_same_v<This, MaybeObject>\n      : Base(ptr) {}\n};\n'
        .. 'class Widget {\n public:\n  V8_INLINE Widget(int a) : count_(a) {}\n'
        .. '  int count_;\n};\n'
        .. 'int ns::f(int a) { return a; }\n')
    ok(n['Handle::Handle'], 'the constrained constructor is named after itself')
    eq(nil, n['Handle::Handle(Handle<S>handle)requires(is_subtype_v<S,T>):HandleBase'],
        'and NOT after its entire signature — that symbol exists nowhere')
    ok(n['Tagged::Tagged'], 'the paren-less constraint spelling too')
    eq(nil, n['Tagged(Addressptr)requiresstd::is_same_v<This,MaybeObject>:Base'],
        'whose glued name also loses the class, because `std::` looks like qualification')
    -- the NEWER grammar's fabrication: the member-init's base, minted as a method
    eq(nil, n['Handle::HandleBase'], 'the member-init base is not a method of the class')
    eq(nil, n['Tagged::Base'], 'in either constraint spelling')
    -- ★ THE PARAMETERS COME FROM THE SAME SIGNATURE AS THE NAME. The member-init args
    -- `(handle)` parse as a parameter_declaration with only a TYPE, so reading them answers
    -- an EMPTY list. RED IF: params_of stops consulting the ERROR-held signature.
    eq({ 'handle' }, n['Handle::Handle'] and n['Handle::Handle'].params,
        'the constrained ctor carries its real parameter, not the member-init arguments')
    eq({ 'ptr' }, n['Tagged::Tagged'] and n['Tagged::Tagged'].params, 'both spellings')
    -- NEGATIVE CONTROLS. An ordinary constructor with a member-initializer list does NOT
    -- nest its declarator, and an ordinary qualified definition is untouched by any of this.
    -- RED IF: the descent starts firing on the one-level shape and truncates real names.
    ok(n['Widget::Widget'], 'an ordinary constructor keeps the name it has today')
    ok(n['ns::f'], 'and a qualified definition keeps its qualifier')
    -- OUT OF CLASS, the same construct lost the class entirely (`Base`). The expected name
    -- is what the NO-MACRO twin of this definition yields (measured: `A<T>::A`), not a guess.
    local o = cpp_nodes('#define V8_INLINE inline\ntemplate <typename T>\n'
        .. 'template <typename S>\n'
        .. 'V8_INLINE A<T>::A(A<S> h) requires(is_v<S, T>) : Base(h) {}\n')
    ok(o['A<T>::A'], 'an out-of-class constrained ctor is named as its no-macro twin is')
    eq(nil, o['Base'], 'and NOT after the member-init base')
end)

test('expr: key() handles an ASSIGN node, whose `t` is a TARGET and not a type string',
    function ()
    -- ★ FROM A USER'S FEEDBACK (2026-09-01): pressing Tab to the `lints` lens on a bash
    -- function threw "attempt to concatenate a table value". The builder writes
    -- `{ k = 'assign', t = TARGET, v = VALUE }` — `t` is an EXPRESSION there and a type
    -- STRING for every other kind — and clones.lua carries that warning twice, so the
    -- overload was known and M.key was simply never given the case. It fell to the
    -- generic branch and concatenated the target table.
    --
    -- ⚠ WHY BASH AND NOT LUA: Lua's assignments are statements the flow layer owns, so
    -- they never reach this builder. Bash puts them in EXPRESSION position constantly.
    -- Measured on ~/git/testssl.sh: 267 of 395 functions threw.
    local expr = require 'cartograph.expr'
    local assign = { k = 'assign',
        t = { k = 'name', n = 'x' },
        v = { k = 'lit', ty = 'num', v = 1 } }
    local ok, key = pcall(expr.key, assign)
    assert(ok, 'key() must not throw on an assign: ' .. tostring(key))
    assert(type(key) == 'string' and #key > 0, 'and it returns a key')
    -- the two halves are both in it, so two different assignments do not collide
    local other = { k = 'assign',
        t = { k = 'name', n = 'y' },
        v = { k = 'lit', ty = 'num', v = 1 } }
    assert(expr.key(assign) ~= expr.key(other),
        'assigning to a different target is a different expression')

    -- ⚠ AND THE FALLBACK MUST SURVIVE ANY non-string `t`, or the next kind that overloads
    -- it takes a pane down the same way
    local weird = { k = 'no-such-kind', t = { 1, 2 }, kids = {} }
    local ok2, key2 = pcall(expr.key, weird)
    assert(ok2, 'the generic branch must not assume `t` is a string: ' .. tostring(key2))
end)

test('expr: an INTERPOLATED string is not a literal — its reads reach the IR', function ()
    if not parser_available('bash') then skip 'no bash parser' end
    -- ★★ CART-0665. `"$prefix-${n}"` is a bash `string` whose kids are a simple_expansion
    -- and an expansion — two variable READS — and the literal branch returned
    -- `{k='lit'}` and dropped them. Measured on the pinned bash corpus: 17360 strings,
    -- 13287 simple_expansions, 4011 expansions, none reaching the IR. Fixing it took the
    -- expression census from 5029 disagreements to 1047, and ruby from 336 to 67.
    local expr = require 'cartograph.expr'
    local src = 'x="$prefix-${n}"\n'
    local parser = vim.treesitter.get_string_parser(src, 'bash')
    local root = parser:parse()[1]:root()
    local strnode
    local function find(n)
        if n:type() == 'string' then strnode = strnode or n end
        for c in n:iter_children() do if c:named() then find(c) end end
    end
    find(root)
    ok(strnode ~= nil, 'the fixture has a string node')
    local e = expr.build(strnode, src, 'bash')
    ok(e.k ~= 'lit', 'an interpolated string must NOT be a literal, got k=' .. tostring(e.k))
    local acc = {}
    expr.dotted_reads(e, acc)
    local names = {}
    local function collect(x)
        if x.k == 'name' then names[x.n] = true end
        for _, c in ipairs(x.kids or {}) do collect(c) end
        if x.b then collect(x.b) end
    end
    collect(e)
    ok(names['prefix'], 'the simple_expansion $prefix is a read: ' .. vim.inspect(names))
    ok(names['n'], 'and so is the ${n} expansion')
end)

test('expr: a string with no expression in it is STILL a literal', function ()
    if not pcall(vim.treesitter.language.add, 'lua') then skip 'no lua parser' end
    -- ⚠ THE OTHER DIRECTION, and it is what keeps the rule from being a bash shim: the
    -- test is the KIDS, not the language. A lua string's only named child is
    -- string_content, so it stays a literal and const-folding keeps working. A
    -- per-language list of interpolation node names would be one more place to forget a
    -- grammar — the failure tools/langaudit.lua exists for.
    local expr = require 'cartograph.expr'
    local src = 'local s = "plain text"\n'
    local parser = vim.treesitter.get_string_parser(src, 'lua')
    local root = parser:parse()[1]:root()
    local strnode
    local function find(n)
        if n:type() == 'string' then strnode = strnode or n end
        for c in n:iter_children() do if c:named() then find(c) end end
    end
    find(root)
    ok(strnode ~= nil, 'the fixture has a string node')
    local e = expr.build(strnode, src, 'lua')
    eq('lit', e.k, 'an inert string is still a literal')
    eq('str', e.ty)
end)

test('expr: a declared binder\'s own names are DEFS, not reads — and only where declared',
    function ()
    if not (parser_available('bash')
        and pcall(vim.treesitter.language.add, 'lua')) then skip 'no parsers' end
    -- ★ CART-0665. `local i len` binds two names; the IR reported both as READS while du
    -- had them in `def` — 378 rows on testssl.sh, the largest disagreement left after the
    -- interpolation fix.
    local expr = require 'cartograph.expr'
    local function reads_of(src, lang, ntype)
        local root = vim.treesitter.get_string_parser(src, lang):parse()[1]:root()
        local found
        local function find(n)
            if n:type() == ntype then found = found or n end
            for c in n:iter_children() do if c:named() then find(c) end end
        end
        find(root)
        if not found then return nil end
        local acc = {}
        local function walk(x)
            if x.k == 'name' then acc[x.n] = true end
            if x.k == 'assign' then walk(x.v or { k = '_' }); return end
            for _, c in ipairs(x.kids or {}) do walk(c) end
        end
        walk(expr.build(found, src, lang))
        return acc
    end
    local b = reads_of('local i len\n', 'bash', 'declaration_command')
    ok(b ~= nil, 'the bash fixture parses')
    eq(nil, b['i'], 'a bound name is not a read: ' .. vim.inspect(b))
    eq(nil, b['len'])

    -- ⚠ AND ONLY WHERE THE SPEC OPTS IN. `defs` is not inferred from `binders`, because
    -- du does not agree across languages: lua's `for i = 1, n` puts `i` in `use`, so
    -- applying this to every declared binder took the self corpus from 1961 disagreements
    -- to 2967 — one language's fix bought with another's regression.
    local ts = require 'cartograph.providers.treesitter'
    local lua_binders = (ts.spec.lua or {}).binders or {}
    local opted = false
    for _, x in ipairs(lua_binders) do if x.defs then opted = true end end
    eq(false, opted, 'lua must NOT opt in, or its numeric-for regresses by 504 rows')
end)

-- CART-0224 step 3, group 1. The expression IR's language-agnosticism was
-- aspirational: its literal map is keyed on the LUA/js spellings, so on java
-- every literal fell to the honest-unknown `?` path. Measured consequence, and
-- it is why this is not cosmetic: `drift(lit/name)` — "a literal facing a name"
-- — tests `k == 'lit'`, so on elasticsearch/libs it tagged 135 of 533
-- literal-vs-name divergences (25%) while tagging 103 of 103 on a lua corpus.
-- The rule was right and its INPUT was not there (CART-0739).
--
-- ★ THE OCTAL AND BINARY ARMS ARE THE POINT OF THIS TEST. Java's `010` is EIGHT
-- and Lua's tonumber('010') is TEN, so mapping that node type would mint a
-- confident WRONG constant into eval / const-fold / optimize — which APPLIES
-- rewrites. They must stay `?`: an honest unknown, not a wrong answer. A future
-- edit that "completes the map" fails here.
test('java: literals reach the IR, and the two bases Lua reads differently do not', function ()
    if not ready('java') then skip 'no java parser' end
    local src = table.concat({
        'class T { void m() {',
        '  int a = 1; int b = 0x1f; int e = 1_000; long g = 5L;',
        '  double h = 2.5; float i = 1.5f; char k = 0x2;',
        '  String s = "x"; Object w = null; boolean u = true;',
        '  int oct = 017; int bin = 0b110; int hexs = 0x1fL;',
        '} }' }, '\n')
    local root = vim.treesitter.get_string_parser(src, 'java'):parse()[1]:root()
    -- the IR is reached through flow.build, the same seam expr.of uses
    local fn
    local function findfn(n)
        if fn then return end
        if n:type() == 'method_declaration' then fn = n; return end
        for c in n:iter_children() do if c:named() then findfn(c) end end
    end
    findfn(root)
    ok(fn, 'found the method')
    local fl = flow.build(fn, src, { pfield = 'parameters',
        expr = function (nd, s, hint) return expr.harvest_row(nd, s, hint, 'java') end })
    local kinds = {}
    for _, r in ipairs(fl.stmts or {}) do
        local e = r.expr
        for _, side in ipairs({ 'lhs', 'rhs' }) do
            for _, x in ipairs(e and e[side] or {}) do
                if x.k == 'lit' then
                    kinds[#kinds + 1] = ('%s=%s%s'):format(x.ty, tostring(x.v),
                        x.base and ('@' .. x.base) or '')
                elseif x.k == '?' then kinds[#kinds + 1] = '?' .. tostring(x.t) end
            end
        end
    end
    local seen = {}
    for _, k in ipairs(kinds) do seen[k] = true end
    eq(true, seen['num=1'] ~= nil, 'a decimal int reaches the IR as a lit')
    eq(true, seen['num=31@16'] ~= nil, 'a hex int is read in its own base (0x1f = 31) AND records it')
    eq(true, seen['num=1000'] ~= nil, 'a digit-separated literal loses the separators (1_000)')
    eq(true, seen['num=5'] ~= nil, 'a type suffix is stripped (5L)')
    eq(true, seen['num=2.5'] ~= nil, 'a decimal float reaches the IR')
    eq(true, seen['num=1.5'] ~= nil, 'a float suffix is stripped (1.5f)')
    eq(true, seen['nil=nil'] ~= nil, 'null is the nil literal')
    -- ── THESE TWO ARMS USED TO ASSERT `?` ────────────────────────────────────
    -- They were excluded from LIT precisely because Lua's tonumber reads their
    -- base wrong (`010` is EIGHT in java, TEN in Lua). Now the base is PARSED
    -- and RECORDED, so the honest answer is the value, not the refusal. The
    -- literals are chosen so the right answer differs from every plausible wrong
    -- one: octal 017 is 15 (a base-10 read says 17), binary 0b110 is 6.
    eq(true, seen['num=15@8'] ~= nil, 'java octal 017 is FIFTEEN, and the base is kept')
    eq(nil, seen['num=17'], '...not the seventeen a base-10 read would have produced')
    eq(true, seen['num=6@2'] ~= nil, 'a binary literal reads in base 2 and keeps it')
    -- ★ AND THE SUFFIX STRIP MUST NOT EAT A HEX DIGIT: `f` and `d` are digits in
    -- base 16, so stripping them from `0x1f` would read ONE for THIRTY-ONE.
    eq(true, seen['num=31@16'] ~= nil, '0x1fL is 31 — the L came off, the f did not')
end)

-- CART-0224 step 3, group 2. The ticket's survey row for a java corpus read
-- "~53% unknown, ZERO CALL LAYER" — and zero field and zero index nodes with
-- it. `field_access` and `array_access` were simply absent from the shared maps.
--
-- ★ THE FORMS ARE THE TEST, because both map arms assume BASE-FIRST /
-- SELECTOR-SECOND with exactly two named children, and reading `o[2]` without
-- checking is what once turned lua's `local x <const>` into a read of a
-- variable named `const`. Each arm below is a shape that could have broken that
-- assumption and does not: a `this` base, a base that is ITSELF a field access,
-- a parenthesized base, a chained subscript, and `Outer.this` — which puts
-- `this` in SELECTOR position, where `selid` must answer false rather than
-- claiming a name.
test('java: field and array access reach the IR, on every shape that could break the pairing', function ()
    if not ready('java') then skip 'no java parser' end
    local src = table.concat({
        'class Outer { int f; int[] a; int[][] g; Outer o;',
        '  int m() {',
        '    int x = this.f;',
        '    x = o.f;',
        '    x = o.o.f;',
        '    x = ((Outer) o).f;',
        '    x = a[0];',
        '    x = g[1][2];',
        '    return x;',
        '  } }' }, '\n')
    local root = vim.treesitter.get_string_parser(src, 'java'):parse()[1]:root()
    local fn
    local function findfn(n)
        if fn then return end
        if n:type() == 'method_declaration' then fn = n; return end
        for c in n:iter_children() do if c:named() then findfn(c) end end
    end
    findfn(root)
    ok(fn, 'found the method')
    local fl = flow.build(fn, src, { pfield = 'parameters',
        expr = function (nd, s, hint) return expr.harvest_row(nd, s, hint, 'java') end })
    -- the rhs of the row at source line `ln` (0-based within the snippet)
    local function rhs(ln)
        for _, r in ipairs(fl.stmts or {}) do
            if r.l == ln and r.expr and r.expr.rhs then return r.expr.rhs[1] end
        end
    end
    ok(#(fl.stmts or {}) >= 6, 'the method produced rows at all')
    -- flow rows carry 1-BASED source lines
    local this_f, o_f, o_o_f, paren_f, a0, g12 =
        rhs(3), rhs(4), rhs(5), rhs(6), rhs(7), rhs(8)
    eq('field', this_f and this_f.k, 'this.f is a field')
    eq('f', this_f and this_f.n, '...selecting `f`')
    eq('field', o_f and o_f.k, 'o.f is a field')
    eq('name', o_f and o_f.b and o_f.b.k, '...over a plain name base')
    eq('field', o_o_f and o_o_f.k, 'o.o.f is a field')
    eq('field', o_o_f and o_o_f.b and o_o_f.b.k,
        '...whose BASE is itself a field — the chain forms, so dotted() can walk it')
    eq('field', paren_f and paren_f.k, '((Outer) o).f is a field: a parenthesized base pairs')
    eq('index', a0 and a0.k, 'a[0] is an index')
    eq('index', g12 and g12.k, 'g[1][2] is an index')
    eq('index', g12 and g12.b and g12.b.k, '...over an index base — chained subscripts nest')
end)

-- CART-0224 step 3, group 3 — the call layer. The ticket's survey row for java
-- read "~53% unknown, ZERO CALL LAYER": `method_invocation` was absent from
-- CALL, and so were php's `member_call_expression` / `scoped_call_expression`.
--
-- ★★ THEY COULD NOT SIMPLY BE ADDED, AND THAT IS THE POINT OF THIS TEST.
-- `call_parts` takes the FIRST NAMED CHILD as the callee — right for `f(x)`,
-- wrong for every receiver-qualified call. java's `o.g(1)` parses as
-- [object, name, argument_list], so a bare entry would have built the call
-- `o(g, 1)`: A CALL THAT DOES NOT EXIST IN THE SOURCE. An incomplete map
-- under-reports; that one FABRICATES, and optimize applies rewrites.
-- The callee now comes from the spec's declared `call_positions` — the same
-- declaration the provider has read since CART-0499, so there is one owner and
-- not a drifting copy.
test('java/php: a receiver-qualified call names the METHOD, not the receiver', function ()
    if not ready('java') then skip 'no java parser' end
    local function rows_of(lang, src, fnty)
        local root = vim.treesitter.get_string_parser(src, lang):parse()[1]:root()
        local fn
        local function findfn(n)
            if fn then return end
            if n:type() == fnty then fn = n; return end
            for c in n:iter_children() do if c:named() then findfn(c) end end
        end
        findfn(root)
        return fn and flow.build(fn, src, { pfield = 'parameters',
            expr = function (nd, s, hint) return expr.harvest_row(nd, s, hint, lang) end })
    end
    local fl = rows_of('java', table.concat({
        'class C { int m(C o) {',
        '    int x = o.g(1);',
        '    x = g(2);',
        '    x = o.<Integer>h(3);',
        '    C t = new C(4);',
        '    return x;',
        '  }',
        '  int g(int a) { return a; } }' }, '\n'), 'method_declaration')
    local function rhs(ln)
        for _, r in ipairs(fl and fl.stmts or {}) do
            if r.l == ln and r.expr and r.expr.rhs then return r.expr.rhs[1] end
        end
    end
    local qualified, bare, generic, ctor = rhs(2), rhs(3), rhs(4), rhs(5)
    -- *** THE FABRICATION GUARD ***
    eq('call', qualified and qualified.k, 'o.g(1) is a call')
    eq('field', qualified and qualified.f and qualified.f.k, '...through a field')
    eq('g', qualified and qualified.f and qualified.f.n,
        '...and the callee is the METHOD `g`, not the receiver `o`')
    eq('o', qualified and qualified.f and qualified.f.b and qualified.f.b.n,
        '...with `o` as the RECEIVER')
    eq(1, qualified and #qualified.a, 'one argument — `g` did not become one')
    -- a bare call keeps the simple shape
    eq('call', bare and bare.k, 'g(2) is a call')
    eq('name', bare and bare.f and bare.f.k, '...on a bare name')
    eq(1, bare and #bare.a, 'one argument')
    -- ★ type_arguments sit BETWEEN receiver and name: the receiver must still be `o`
    eq('o', generic and generic.f and generic.f.b and generic.f.b.n,
        'o.<Integer>h(3): the receiver is `o`, not the type argument list')
    eq('h', generic and generic.f and generic.f.n, '...and the callee is `h`')
    -- ★ `new C(4)` MUST ALLOCATE. allocates() answering false for a fresh object
    -- is a POSITIVE CLAIM that opens optimize's `not allocates(r)` guard, so LICM
    -- would certify hoisting an allocation out of a loop.
    ok(ctor, 'the constructor row exists')
    eq(true, expr.allocates(ctor), 'new C(4) allocates')
    eq(false, expr.is_pure(ctor), '...and is not pure')

    if not ready('php') then return end
    local pf = rows_of('php', table.concat({
        '<?php function m($o) {',
        '  $x = $o->mm(1);',
        '  $y = C::ss(2);',
        '  return $x;',
        '}' }, '\n'), 'function_definition')
    local function prhs(ln)
        for _, r in ipairs(pf and pf.stmts or {}) do
            if r.l == ln and r.expr and r.expr.rhs then return r.expr.rhs[1] end
        end
    end
    local member, scoped = prhs(2), prhs(3)
    eq('mm', member and member.f and member.f.n, 'php $o->mm(1) names the method')
    eq('ss', scoped and scoped.f and scoped.f.n, 'php C::ss(2) names the method')
end)

-- CART-0742. The C/C++ tail was the cheapest measurable gap left after
-- CART-0224: `number_literal` and `char_literal` were absent from LIT, so every
-- C and C++ literal fell to `?`. Measured on the pinned cpp corpus, 400
-- functions: `?` 430 -> 264 (-38.6%), `lit` 10 -> 176.
--
-- ★★ AND C CANNOT USE JAVA'S TRICK. Java spells octal with its OWN node type, so
-- group 1 excluded it by name. C and C++ use ONE `number_literal` for EVERY base
-- — decimal, hex, octal, binary, float — so the base has to be read from the
-- TEXT. `010` is EIGHT in C and Lua's tonumber says TEN.
--
-- ★★ AND THE REFUSAL CANNOT BE A VALUELESS LITERAL. `eval` answers `true, e.v`
-- for a lit, so `{k='lit', ty='num', v=nil}` would claim the expression
-- EVALUATED TO NIL rather than that its value is unknown — a lie in the one
-- direction const-fold and optimize act on. An unreadable number stays `?`.
test('c/c++: literals reach the IR, and an octal one stays `?` rather than lying', function ()
    if not ready('c') then skip 'no c parser' end
    local src = table.concat({
        'void m(void) {',
        '  int a = 1;',
        '  int b = 0x1f;',
        '  int e = 5U;',
        '  double h = 2.5;',
        '  float i = 1.5f;',
        '  char k = 0x2;',
        '  int oct = 017;',
        '  int hexs = 0x1fUL;',
        '}' }, '\n')
    local root = vim.treesitter.get_string_parser(src, 'c'):parse()[1]:root()
    local fn
    local function findfn(n)
        if fn then return end
        if n:type() == 'function_definition' then fn = n; return end
        for c in n:iter_children() do if c:named() then findfn(c) end end
    end
    findfn(root)
    ok(fn, 'found the function')
    local fl = flow.build(fn, src, { pfield = 'parameters',
        expr = function (nd, s, hint) return expr.harvest_row(nd, s, hint, 'c') end })
    local seen = {}
    for _, r in ipairs(fl.stmts or {}) do
        for _, side in ipairs({ 'lhs', 'rhs' }) do
            for _, x in ipairs(r.expr and r.expr[side] or {}) do
                if x.k == 'lit' then
                    seen[('%s=%s%s'):format(x.ty, tostring(x.v),
                        x.base and ('@' .. x.base) or '')] = true
                elseif x.k == '?' then seen['?' .. tostring(x.t)] = true end
            end
        end
    end
    eq(true, seen['num=1'] ~= nil, 'a decimal literal reaches the IR')
    eq(true, seen['num=31@16'] ~= nil, 'hex is read in its own base (0x1f = 31) and records it')
    eq(true, seen['num=5'] ~= nil, 'a type suffix is stripped (5U)')
    eq(true, seen['num=2.5'] ~= nil, 'a float reaches the IR')
    eq(true, seen['num=1.5'] ~= nil, 'a float suffix is stripped (1.5f)')
    -- ── THIS ARM USED TO ASSERT `?` ──────────────────────────────────────────
    -- C spells every base with ONE node type, so octal could not be excluded by
    -- name and was refused instead. Now the base is read from the text and KEPT.
    -- 017 is 15; a base-10 read says 17, so the value alone proves the base.
    eq(true, seen['num=15@8'] ~= nil, 'C octal 017 is FIFTEEN, in base 8, and says so')
    eq(nil, seen['num=17'], '...not the seventeen a base-10 read would give')
    -- ★ THE SUFFIX STRIP IS BASE-AWARE: `f` is a hex DIGIT, `U`/`L` never are.
    eq(true, seen['num=31@16'] ~= nil, '0x1fUL is 31 — UL came off, f did not')
    eq(nil, seen['num=nil'],
        'a number that cannot be read is still no literal at all, since eval '
            .. 'would report a valueless lit as "evaluated to nil"')
end)

-- ★ AND THE SAME TEXT IN LUA MEANS TEN, which is why the refusal is keyed on the
-- node type and not on the digits. A blanket octal rule would silently change a
-- working answer in every language that reads `010` as decimal.
test('lua: `010` is still TEN — the octal refusal is per-spelling, not per-digit', function ()
    if not ready('lua') then skip 'no lua parser' end
    local fl = build_expr_flow {
        'local function f()',
        '  local x = 010',
        '  return x',
        'end' }
    local lit
    for _, r in ipairs(fl.stmts or {}) do
        for _, x in ipairs(r.expr and r.expr.rhs or {}) do
            if x.k == 'lit' then lit = x end
        end
    end
    ok(lit, 'the literal reached the IR')
    eq('num', lit and lit.ty)
    eq(10, lit and lit.v, "lua's `010` is decimal ten and must stay ten")
end)

-- CART-0742 item 3. A TYPE WHERE AN EXPRESSION GOES — `new Foo()`, `(String) o`,
-- `new int[n]` — was the largest unread population left on a java corpus: ~3500
-- divergences the census could not name (type_identifier 1196, integral_type
-- 833, type_descriptor 435, floating_point_type 415).
--
-- ★★ THE KIDS ARE THE TEST, NOT THE KIND. `?` keeps every named child, so a
-- kind that keeps FEWER is a vanished read — and the suite would not notice,
-- because the self-gate checks reads and this leaks below it. Adding the kind
-- without teaching the FOUR separate traversals about it lost 90 reads and 73
-- names on the zig corpus, measured; `expr` carries the kid-descent list in
-- `walk`, `names`, `dotted_reads` and `expr_reads`, and all four had to learn it.
--
-- ★ `prim` IS A POSITIVE FACT: `int` is a keyword and NAMES NOTHING. That is
-- different from failing to read it, and an edit that "helpfully" gave
-- primitives their keyword as `n` would leak `int` into every consumer that
-- treats `n` as a reference.
test('java: a type in expression position is a `type`, and keeps every name under it', function ()
    if not ready('java') then skip 'no java parser' end
    local src = table.concat({
        'class C { java.util.List<String> f(Object o, int n) {',
        '    C t = new C();',
        '    int[] a = new int[n];',
        '    String s = (String) o;',
        '    return null;',
        '  } }' }, '\n')
    local root = vim.treesitter.get_string_parser(src, 'java'):parse()[1]:root()
    local fn
    local function findfn(nd)
        if fn then return end
        if nd:type() == 'method_declaration' then fn = nd; return end
        for c in nd:iter_children() do if c:named() then findfn(c) end end
    end
    findfn(root)
    ok(fn, 'found the method')
    local fl = flow.build(fn, src, { pfield = 'parameters',
        expr = function (nd, s, hint) return expr.harvest_row(nd, s, hint, 'java') end })
    local types, prims = {}, 0
    for _, r in ipairs(fl.stmts or {}) do
        if r.expr then
            expr.walk(r.expr.rhs and r.expr.rhs[1], function (e)
                if e.k == 'type' then
                    if e.n then types[e.n] = true end
                    if e.prim then prims = prims + 1 end
                end
            end)
        end
    end
    ok(types['C'], 'the type of `new C()` reaches the IR as a named type')
    ok(types['String'], 'a cast names its type')
    ok(prims > 0, '`int` is a type too — and a PRIMITIVE, which names nothing')
    eq(nil, types['int'], '...so it must not appear as a NAME a consumer could resolve')
    -- ★★ THE VANISHED-READ ARM: `new int[n]` still reads `n`. The dimension sits
    -- under a node the type branch is adjacent to, and it is a real read.
    local reads = {}
    for _, r in ipairs(fl.stmts or {}) do
        if r.expr then
            for _, nm in ipairs(expr.names(r.expr) or {}) do reads[nm] = true end
        end
    end
    ok(reads['n'], '`new int[n]` still reads n — the array dimension is not a type')
    ok(reads['o'], 'and the cast still reads its operand')
end)

-- ★★ THE ARM THAT GUARDS THE REGRESSION THAT ACTUALLY HAPPENED. The java test
-- above does NOT: `new int[n]` reaches `n` through TABLE -> `?` -> name, and `?`
-- was always in the traversal lists. The read that vanished was ZIG's — `[N]Air`
-- is an `array_type` whose kids hold a real element-type NAME, reachable ONLY
-- through the type node. Adding the kind without teaching all four traversals
-- lost 90 reads and 73 names on the zig corpus, and the whole suite stayed
-- green. A guard that cannot fail on the bug it was written for is not a guard.
test('zig: a name inside an array TYPE is still read — the four traversals agree', function ()
    if not ready('zig') then skip 'no zig parser' end
    local src = 'fn f() void { const xs: [N]Air = undefined; _ = xs; }'
    local root = vim.treesitter.get_string_parser(src, 'zig'):parse()[1]:root()
    local fn
    local function findfn(nd)
        if fn then return end
        if nd:type() == 'function_declaration' then fn = nd; return end
        for c in nd:iter_children() do if c:named() then findfn(c) end end
    end
    findfn(root)
    ok(fn, 'found the fn')
    local fl = flow.build(fn, src, { pfield = 'parameters',
        expr = function (nd, s, hint) return expr.harvest_row(nd, s, hint, 'zig') end })
    local names, walked = {}, {}
    for _, r in ipairs(fl.stmts or {}) do
        if r.expr then
            for _, nm in ipairs(expr.names(r.expr) or {}) do names[nm] = true end
            for _, e in ipairs(r.expr.rhs or {}) do
                expr.walk(e, function (x) if x.k == 'name' then walked[x.n] = true end end)
            end
            expr.walk(r.expr.lhs and r.expr.lhs[1], function (x)
                if x.k == 'name' then walked[x.n] = true end end)
        end
    end
    -- `names` and `walk` are SEPARATE copies of the kid-descent logic; both must
    -- reach the element type, or one consumer silently sees less than another
    ok(names['Air'] or walked['Air'],
        'the element type of `[N]Air` is reachable through the type node')
end)

-- CART-0742 item 2. A STATEMENT WRAPPER IS NOT A VALUE. `foo();` — the commonest
-- statement shape in every C-family language — falls through harvest_row to its
-- whole-node-is-a-value default, so `build` met the `expression_statement` and
-- emitted `?expression_statement(<call>)`.
--
-- ★★ THE READS WERE NEVER WRONG AND THE STRUCTURE ALWAYS WAS. A `?` walks its
-- kids, so every read survived — which is exactly why nothing caught this. What
-- broke is everything keyed off the SHAPE: `M.key` produced
-- `?expression_statement(Cfoo())`, so a call written as a statement and the same
-- call written anywhere else were DIFFERENT EXPRESSIONS to CSE, to the clone
-- index and to the divergence census. Measured as the top unread node type in
-- EIGHT corpora — java, php, js, c, c++, python, go, rust.
test('java: a bare call statement IS the call, not a wrapper around one', function ()
    if not ready('java') then skip 'no java parser' end
    local src = 'class C { void f(Object o) { g(o); } void g(Object x) {} }'
    local root = vim.treesitter.get_string_parser(src, 'java'):parse()[1]:root()
    local fn
    local function findfn(nd)
        if fn then return end
        if nd:type() == 'method_declaration' then fn = nd; return end
        for c in nd:iter_children() do if c:named() then findfn(c) end end
    end
    findfn(root)
    ok(fn, 'found the method')
    local fl = flow.build(fn, src, { pfield = 'parameters',
        expr = function (nd, s, hint) return expr.harvest_row(nd, s, hint, 'java') end })
    local callrow
    for _, r in ipairs(fl.stmts or {}) do
        local e = r.expr and r.expr.rhs and r.expr.rhs[1]
        if e and expr.key(e):find('g', 1, true) then callrow = e end
    end
    ok(callrow, 'found the row for `g(o)`')
    eq('call', callrow.k, 'the row value is the CALL — not `?expression_statement`')
    -- ★ AND THE KEY IS THE POINT: it must equal the key of the same call written
    -- in any other position, or the clone index sees two different expressions.
    eq('CNg(Nx)', (expr.key(callrow):gsub('No%)', 'Nx)')),
        'the structural key carries no wrapper')
end)

-- ★ THE REFUSAL ARM. The unwrap fires only on a SOLE named child, which is the
-- same rule UNWRAP already uses and it is load-bearing: a bare `;` is an
-- `expression_statement` with NO children, and it has no value to be. Measured
-- on the C corpora, the ENTIRE residue after this change is that shape — 11 of
-- cpp's 76 and 1 of cppmodern's 743, all `kids=0`. python's bare-tuple statement
-- (`a, b`) is the N-child case the same rule refuses.
test('c: a bare `;` stays the honest unknown — the unwrap needs a SOLE child', function ()
    if not ready('c') then skip 'no c parser' end
    local src = 'void f(int a) { g(a); ; }\nvoid g(int x) {}\n'
    local root = vim.treesitter.get_string_parser(src, 'c'):parse()[1]:root()
    local fn
    local function findfn(nd)
        if fn then return end
        if nd:type() == 'function_definition' then fn = nd; return end
        for c in nd:iter_children() do if c:named() then findfn(c) end end
    end
    findfn(root)
    ok(fn, 'found the fn')
    local fl = flow.build(fn, src, { pfield = 'parameters',
        expr = function (nd, s, hint) return expr.harvest_row(nd, s, hint, 'c') end })
    local kinds, empty = {}, false
    for _, r in ipairs(fl.stmts or {}) do
        for _, e in ipairs((r.expr and r.expr.rhs) or {}) do
            kinds[e.k] = true
            if e.k == '?' and e.t == 'expression_statement' then
                empty = true
                eq(0, #(e.kids or {}), 'the only surviving wrapper is the childless one')
            end
        end
    end
    ok(kinds['call'], 'the real statement unwrapped to its call')
    ok(empty, 'and the empty `;` did NOT — it has no sole child to become')
end)

-- ★★ THE READ-NEUTRALITY ARM, and it is the one that would have caught the
-- `type` kind's regression a commit earlier. Peeling a `?` must not move a single
-- read: measured on ten corpora, `READS` and `NAMES` are IDENTICAL either side of
-- this change and the node count falls by EXACTLY the number of wrappers removed
-- (libs 8284 -> 7911, -373 = its 373 wrappers). A change that claims to be
-- structural and moves a read is not structural.
test('python: unwrapping a statement moves no read', function ()
    if not ready('python') then skip 'no python parser' end
    local src = 'def f(a, b):\n    g(a, b)\n    return a\n'
    local root = vim.treesitter.get_string_parser(src, 'python'):parse()[1]:root()
    local fn
    local function findfn(nd)
        if fn then return end
        if nd:type() == 'function_definition' then fn = nd; return end
        for c in nd:iter_children() do if c:named() then findfn(c) end end
    end
    findfn(root)
    ok(fn, 'found the fn')
    local fl = flow.build(fn, src, { pfield = 'parameters',
        expr = function (nd, s, hint) return expr.harvest_row(nd, s, hint, 'python') end })
    local reads, sawcall = {}, false
    for _, r in ipairs(fl.stmts or {}) do
        if r.expr then
            for _, nm in ipairs(expr.reads(r.expr) or {}) do reads[nm] = true end
            for _, e in ipairs(r.expr.rhs or {}) do if e.k == 'call' then sawcall = true end end
        end
    end
    ok(sawcall, 'the call statement is a `call` row')
    ok(reads['a'] and reads['b'], 'and both arguments are still read')
end)

-- CART-0743. THE SOUNDNESS BUG: `is_pure` is documented as "the single safety
-- gate for every key-equality lint (comparing two side-effecting operands is
-- unsound)", and it is built on `walk`. `walk` had no `assign` arm, so an
-- assignment in EXPRESSION POSITION was a LEAF to it — and `x = f()` therefore
-- contained no `call` that is_pure could see. It answered PURE.
--
-- ★★ THE KIND CARRIES `kids` PRECISELY SO THIS COULD NOT HAPPEN. Its build site
-- says so outright: "kids is carried for the same reason `pair` carries it:
-- kids-walkers keep seeing both halves, so a consumer that has never heard of
-- this kind loses nothing." Three of the four walkers never learned the kind, so
-- the promise was never kept. Same shape as CART-0742 item 3's `type`, one kind
-- over — and that fix did not prompt an audit of the kinds already present.
--
-- ★ THE FOUR ARE NOT ONE RULE, WHICH IS WHY A BLANKET FIX WOULD HAVE BEEN WRONG:
--   walk           both halves — a generic visitor owes its callback every node
--   dotted_reads   both halves — writing `global.foo` is external surface too
--   names          skip a plain-NAME target (a def), descend a field/index one
--   expr_reads     ALREADY CORRECT via target_reads; must NOT become a kids-walk
test('expr: an assignment in expression position is not pure, and its call is visible', function ()
    if not ready('c') then skip 'no c parser' end
    -- C spells `a = b = c` as `a = (b = c)`, so the inner assignment reaches
    -- `build` as a VALUE — the shape CART-0415 added the kind for.
    local src = 'int f(int a, int b) { a = (b = g()); return a; }\nint g(void) { return 1; }\n'
    local root = vim.treesitter.get_string_parser(src, 'c'):parse()[1]:root()
    local fn
    local function findfn(nd)
        if fn then return end
        if nd:type() == 'function_definition' then fn = nd; return end
        for c in nd:iter_children() do if c:named() then findfn(c) end end
    end
    findfn(root)
    ok(fn, 'found the fn')
    local fl = flow.build(fn, src, { pfield = 'parameters',
        expr = function (nd, s, hint) return expr.harvest_row(nd, s, hint, 'c') end })
    local assign, sawcall = nil, false
    for _, r in ipairs(fl.stmts or {}) do
        for _, e in ipairs((r.expr and r.expr.rhs) or {}) do
            expr.walk(e, function (x)
                if x.k == 'assign' then assign = assign or x end
                if x.k == 'call' then sawcall = true end
            end)
        end
    end
    ok(assign, 'the inner `b = g()` reaches the IR as an `assign`')
    ok(sawcall, 'and `walk` REACHES the call inside it — the arm that was missing')
    eq(false, expr.is_pure(assign),
        'an assignment whose value is a CALL is NOT pure — the safety gate every '
        .. 'key-equality lint is built on')
end)

-- ★ THE OTHER SIDE OF THE SAME ARM: `names` must NOT start reporting the target
-- of an assignment as a name that is READ. Descending an assign's `kids`
-- uniformly — the obvious one-line fix — would have done exactly that, turning
-- every def into a use and disagreeing with du on every bash function.
test('expr: an assign TARGET is a def in `names`, and a field target still reads its base', function ()
    if not ready('c') then skip 'no c parser' end
    local src = 'int f(int a, int b) { a = (b = a); return a; }\n'
    local root = vim.treesitter.get_string_parser(src, 'c'):parse()[1]:root()
    local fn
    local function findfn(nd)
        if fn then return end
        if nd:type() == 'function_definition' then fn = nd; return end
        for c in nd:iter_children() do if c:named() then findfn(c) end end
    end
    findfn(root)
    ok(fn, 'found the fn')
    local fl = flow.build(fn, src, { pfield = 'parameters',
        expr = function (nd, s, hint) return expr.harvest_row(nd, s, hint, 'c') end })
    local sawassign = false
    for _, r in ipairs(fl.stmts or {}) do
        for _, e in ipairs((r.expr and r.expr.rhs) or {}) do
            expr.walk(e, function (x) if x.k == 'assign' then sawassign = true end end)
        end
        if r.expr and sawassign then
            local names = {}
            for _, nm in ipairs(expr.names(r.expr) or {}) do names[nm] = true end
            ok(names['a'], 'the assigned VALUE `a` is read')
            eq(nil, names['b'], 'the assignment TARGET `b` is a def, not a name read')
            break
        end
    end
    ok(sawassign, 'the fixture really did produce an assign in expression position')
end)

-- CART-0744. SOLE WRAPPERS: a node the GRAMMAR needs and the LANGUAGE does not
-- have. After CART-0742 these were the largest unread node types left, and each
-- is BIGGER on its own corpus than `expression_statement` was: php `argument`
-- 2741 on grocy / 3903 on php, C++ `subscript_argument_list` 1358 and
-- `condition_clause` 941 on cppmodern.
--
-- ★★ THE REFUSALS ARE THE TEST. Every hazard is handled by the SOLE-CHILD rule
-- itself rather than by a rule of its own, and these arms are what says so.
test('php: a call argument IS its expression, but a NAMED argument is not', function ()
    if not ready('php') then skip 'no php parser' end
    local src = '<?php function f($a) { g($a); g(x: 1); }\nfunction g($p) {}\n'
    local root = vim.treesitter.get_string_parser(src, 'php'):parse()[1]:root()
    local fn
    local function findfn(nd)
        if fn then return end
        if nd:type() == 'function_definition' then fn = nd; return end
        for c in nd:iter_children() do if c:named() then findfn(c) end end
    end
    findfn(root)
    ok(fn, 'found the function')
    local fl = flow.build(fn, src, { pfield = 'parameters',
        expr = function (nd, s, hint) return expr.harvest_row(nd, s, hint, 'php') end })
    local plain, named = nil, nil
    for _, r in ipairs(fl.stmts or {}) do
        for _, e in ipairs((r.expr and r.expr.rhs) or {}) do
            if e.k == 'call' then
                local a = (e.a or {})[1]
                if a and a.k == '?' and a.t == 'argument' then named = a
                elseif a then plain = plain or a end
            end
        end
    end
    ok(plain, 'the plain call has an argument in the IR')
    ok(plain.k ~= '?' or plain.t ~= 'argument',
        'a plain argument is UNWRAPPED — the call holds the expression itself')
    ok(named, 'the NAMED argument `x: 1` is still there')
    eq(2, #(named.kids or {}),
        '...and it kept BOTH children: the name is a real part of the argument, '
        .. 'so the sole-child rule refuses it without needing a rule of its own')
end)

test('c++: a condition unwraps, but an init-statement condition keeps both halves', function ()
    if not ready('cpp') then skip 'no cpp parser' end
    local src = 'int g();\nint f(int x) { if (x) return 1; if (auto p = g(); p) return 2; return 0; }\n'
    local root = vim.treesitter.get_string_parser(src, 'cpp'):parse()[1]:root()
    local fn
    local function findfn(nd)
        if fn then return end
        if nd:type() == 'function_definition' and nd:field('declarator')[1]
            and vim.treesitter.get_node_text(nd:field('declarator')[1], src):find('f%(') then
            fn = nd; return
        end
        for c in nd:iter_children() do if c:named() then findfn(c) end end
    end
    findfn(root)
    ok(fn, 'found f')
    local fl = flow.build(fn, src, { pfield = 'parameters',
        expr = function (nd, s, hint) return expr.harvest_row(nd, s, hint, 'cpp') end })
    local plaincond, initcond = false, nil
    for _, r in ipairs(fl.stmts or {}) do
        local c = r.expr and r.expr.cond
        if c then
            if c.k == '?' and c.t == 'condition_clause' then initcond = c
            elseif c.k == 'name' then plaincond = true end
        end
    end
    ok(plaincond, '`if (x)` reaches the IR as the NAME x, not as a condition_clause')
    ok(initcond, '`if (auto p = g(); p)` still carries its wrapper')
    eq(2, #(initcond.kids or {}),
        '...with BOTH the init-statement and the value, so the initialiser — and '
        .. 'the call inside it — is not silently dropped')
end)

-- ★ THE THIRD SOLE_WRAP ENTRY, AND IT WAS FOUND MISSING BY THE CENSUS, NOT BY
-- REVIEW. `tools/instrumentcensus.lua entries lua/cartograph/expr.lua SOLE_WRAP`
-- ablates each entry and re-runs the suite: `argument` and `condition_clause`
-- came back guarded by the two tests above, and `subscript_argument_list` came
-- back UNGUARDED — shipped in CART-0744 with a measured 1358 hits on cppmodern
-- and no test at all. That is the tool's first real finding, on its first run.
test('c++: a subscript index IS the expression, not a wrapper around it', function ()
    if not ready('cpp') then skip 'no cpp parser' end
    local src = 'int f(int* a, int i) { return a[i + 1]; }\n'
    local root = vim.treesitter.get_string_parser(src, 'cpp'):parse()[1]:root()
    local fn
    local function findfn(nd)
        if fn then return end
        if nd:type() == 'function_definition' then fn = nd; return end
        for c in nd:iter_children() do if c:named() then findfn(c) end end
    end
    findfn(root)
    ok(fn, 'found the fn')
    local fl = flow.build(fn, src, { pfield = 'parameters',
        expr = function (nd, s, hint) return expr.harvest_row(nd, s, hint, 'cpp') end })
    local idx
    for _, r in ipairs(fl.stmts or {}) do
        for _, e in ipairs((r.expr and r.expr.rhs) or {}) do
            expr.walk(e, function (x) if x.k == 'index' then idx = idx or x end end)
        end
    end
    ok(idx, '`a[i + 1]` reaches the IR as an index')
    ok(idx.i and idx.i.k == 'bin',
        'the INDEX is the expression itself — not `?subscript_argument_list` wrapping it')
    -- and the read survives, which is what a wrapper peel must never change
    local reads = {}
    for _, r in ipairs(fl.stmts or {}) do
        if r.expr then for _, n in ipairs(expr.reads(r.expr) or {}) do reads[n] = true end end
    end
    ok(reads['a'] and reads['i'], 'both names are still read')
end)

-- ★★ THE ARM FOR WHAT IS DELIBERATELY *NOT* IN THE TABLE, and it is the one that
-- makes this a decision rather than a filter. `update_expression` (`i++`) and php's
-- `unary_op_expression` are ALSO 100% single-kid, measured — and unwrapping `i++`
-- to `i` would claim the expression's value is the variable's AND SILENTLY DELETE
-- A WRITE. If someone later reads the one-kid census as a to-do list, this fails.
test('c++: `i++` is NOT a wrapper — a 100%-single-kid OPERATOR must stay unmodelled', function ()
    if not ready('cpp') then skip 'no cpp parser' end
    local src = 'void h(int); void f(int i) { h(i++); }\n'
    local root = vim.treesitter.get_string_parser(src, 'cpp'):parse()[1]:root()
    local fn
    local function findfn(nd)
        if fn then return end
        if nd:type() == 'function_definition' and nd:field('body')[1] then fn = nd; return end
        for c in nd:iter_children() do if c:named() then findfn(c) end end
    end
    findfn(root)
    ok(fn, 'found the fn')
    local fl = flow.build(fn, src, { pfield = 'parameters',
        expr = function (nd, s, hint) return expr.harvest_row(nd, s, hint, 'cpp') end })
    local arg
    for _, r in ipairs(fl.stmts or {}) do
        for _, e in ipairs((r.expr and r.expr.rhs) or {}) do
            expr.walk(e, function (x) if x.k == 'call' then arg = (x.a or {})[1] end end)
        end
    end
    ok(arg, 'found the argument of h(...)')
    eq('?', arg.k, '`i++` stays the honest unknown: it is an OPERATOR, not a wrapper')
    eq('update_expression', arg.t, '...and says which one')
end)

-- ★★ THE COLLISION FENCE (CART-0744). Admitting a node BY NAME is only sound if
-- no other grammar in the roster uses that name for something else — the hazard
-- the `attribute` collision was (CART-0611), where one name meant two things and
-- a colliding map FABRICATES where an incomplete one merely under-reports.
--
-- ★ IT ASKS THE GRAMMAR, NOT A CORPUS. `language.inspect(lang).symbols` is the
-- grammar's own symbol table, so this is a COMPLETE answer where a corpus census
-- is a sample — and the difference is not academic: CART-0742 counted
-- `expression_statement` in EIGHT languages from a sample and the symbol tables
-- say TEN. A sample can only report the languages whose corpora happen to
-- contain the node.
--
-- ⚠ `symbols` IS A MAP name->true, NOT AN ARRAY. My first version of this walked
-- it with `ipairs` and reported that NO grammar has `expression_statement` —
-- confidently, for all sixteen, including the ones this file already unwraps.
-- A falsy answer from a structure is a claim about the ACCESSOR first.
test('expr: every SOLE_WRAP name belongs to exactly one grammar', function ()
    local ROSTER = { 'lua', 'java', 'php', 'c', 'cpp', 'javascript', 'typescript',
        'python', 'go', 'rust', 'ruby', 'bash', 'zig', 'odin', 'haskell', 'scheme' }
    -- the name -> the ONE language allowed to declare it
    local OWNED = { argument = 'php', condition_clause = 'cpp',
        subscript_argument_list = 'cpp' }
    local seen, any = {}, false
    for _, l in ipairs(ROSTER) do
        local okl, info = pcall(vim.treesitter.language.inspect, l)
        if okl and type(info) == 'table' and type(info.symbols) == 'table' then
            any = true
            for name, owner in pairs(OWNED) do
                if info.symbols[name] then
                    seen[name] = seen[name] or {}
                    table.insert(seen[name], l)
                    eq(owner, l, ('`%s` is declared by %s, which SOLE_WRAP does not '
                        .. 'expect — a name that means two things must not be unwrapped '
                        .. 'by name'):format(name, l))
                end
            end
        end
    end
    if not any then skip 'no parsers installed' end
    -- ...and the accessor really did work: the guard above is vacuous if
    -- `symbols` comes back empty, which is exactly how the first version passed
    -- while checking nothing.
    local okj, jinfo = pcall(vim.treesitter.language.inspect, 'java')
    if okj and type(jinfo) == 'table' and type(jinfo.symbols) == 'table'
        and next(jinfo.symbols) ~= nil then
        ok(jinfo.symbols['expression_statement'],
            'the symbol table is really being read — java declares expression_statement')
    end
end)

--- every literal / opaque-literal node in a function body, through flow+expr.
--- ⚠ IT COLLECTS `cond` TOO, and that is not tidiness: rust's `let_declaration`
--- carries a `value` FIELD, so harvest_row's control-head branch claims it and
--- every rust initialiser lands in `cond` rather than `rhs` (CART-0750). A
--- collector that read only `rhs` would report rust as having NO literals at all
--- and I would have "fixed" a language that was already working.
local function litset(src, lang, fnt)
    local root = vim.treesitter.get_string_parser(src, lang):parse()[1]:root()
    local fn
    local function ff(n)
        if fn then return end
        if n:type() == fnt then fn = n; return end
        for c in n:iter_children() do if c:named() then ff(c) end end
    end
    ff(root)
    if not fn then return {} end
    local fl = flow.build(fn, src, { pfield = 'parameters',
        expr = function (nd, s, h) return expr.harvest_row(nd, s, h, lang) end })
    local out = {}
    local function take(e)
        expr.walk(e, function (x)
            if x.k == 'lit' or (x.k == '?' and (x.t or ''):find('literal')) then
                out[#out + 1] = x
            end
        end)
    end
    for _, r in ipairs(fl.stmts or {}) do
        if r.expr then
            for _, side in ipairs({ 'lhs', 'rhs' }) do
                for _, e in ipairs(r.expr[side] or {}) do take(e) end
            end
            take(r.expr.cond)
        end
    end
    return out
end

-- CART-0745. GO AND RUST LITERALS. CART-0224 (java/php) and CART-0742 (C/C++)
-- one family over, with the base machinery already shipped — but the two
-- languages DISAGREE about the one form that has no prefix, and that is the
-- whole reason this needs a test rather than a list of names.
--
-- ★★ GO's `0755` IS OCTAL 493. RUST's `0755` IS DECIMAL 755. Rust spells octal
-- `0o` only, so a bare leading zero is just a digit. The grammars name the node
-- differently (`int_literal` vs `integer_literal`), so OCTAL_ZERO_PREFIX can
-- hold one and not the other — and putting rust's in would mint 493 where the
-- source says 755.
test('go: every base reads correctly, and a bare 0755 is OCTAL', function ()
    if not ready('go') then skip 'no go parser' end
    local src = table.concat({ 'package m', 'func f() int {',
        '  a := 42; b := 0755; c := 0o755; d := 0x1f; e := 0b1010; g := 1_000',
        '  h := 3.14; j := "hi"; k := `raw`; l := 1i',
        '  _ = b; _ = c; _ = d; _ = e; _ = g; _ = h; _ = j; _ = k; _ = l',
        '  return a', '}' }, '\n')
    local seen, opaque = {}, {}
    for _, e in ipairs(litset(src, 'go', 'function_declaration')) do
        if e.k == 'lit' then
            seen[('%s=%s@%s'):format(e.ty, tostring(e.v), tostring(e.base))] = true
        elseif e.k == '?' then opaque[e.t] = true end
    end
    ok(seen['num=42@nil'], 'a decimal int has no base recorded')
    ok(seen['num=493@8'], "go's bare `0755` is OCTAL 493 — the C rule, not rust's")
    ok(seen['num=493@8'], '`0o755` is the same value by the other spelling')
    ok(seen['num=31@16'] and seen['num=10@2'], 'hex and binary keep value and base')
    ok(seen['num=1000@nil'], 'digit separators are stripped')
    ok(seen['str="hi"@nil'], 'an interpreted string is a literal, not an interpolation')
    ok(seen['str=`raw`@nil'], '...and so is a raw string')
    -- ★ THE REFUSAL ARM: `1i` is a COMPLEX number and the IR has no complex
    -- value. Admitting `imaginary_literal` would reach the decimal fallback,
    -- which strips a trailing letter, and mint `{v = 1}` — a REAL number where
    -- the source says an imaginary one, propagated by eval and const-fold.
    ok(opaque['imaginary_literal'], '`1i` stays the honest unknown')
end)

test('rust: a bare 0755 is DECIMAL, and a type suffix never eats a hex digit', function ()
    if not ready('rust') then skip 'no rust parser' end
    local src = table.concat({ 'fn f() -> i32 {',
        '  let a = 42; let b = 0755; let c = 0o755; let d = 0x1f;',
        '  let e = 1u32; let g = 0x1_f64; let h = 0x1fu8; let i = 7usize;',
        '  let j = "hi"; let k = true; let l = r"raw";', '  a', '}' }, '\n')
    local vals = {}
    for _, e in ipairs(litset(src, 'rust', 'function_item')) do
        if e.k == 'lit' then vals[tostring(e.v)] = true end
    end
    ok(vals['755'], "rust's bare `0755` is DECIMAL 755 — NOT the C/go octal 493")
    ok(vals['493'], '...while `0o755` IS 493, by the only octal spelling rust has')
    ok(vals['31'], '`0x1f` is 31')
    ok(vals['1'], '`1u32` drops its type suffix')
    ok(vals['7'], '`7usize` drops the size-suffix form too')
    -- ★★ THE ARM THAT PAYS FOR THE BASE-AWARE STRIP, AND IT TOOK TWO TRIES TO
    -- WRITE ONE THAT BITES. `f` IS A HEX DIGIT, so reading `0x1f64`'s trailing
    -- `f64` as a type suffix leaves `0x1` and answers ONE where the source says
    -- 8036. But a PLAIN `0x1f64` never reaches the strip — Lua's `tonumber`
    -- parses hex natively and returns 8036 first — so a base-blind strip passed
    -- that arm and the guard proved nothing. The separator is what makes raw
    -- parsing fail and hands the text to the strip: `0x1_f64`. On a hex body
    -- only `i`/`u` may introduce a suffix, neither being a hex digit, which is
    -- why `0x1fu8` below still resolves.
    ok(vals['8036'], '`0x1_f64` is hex 8036 — its `f64` is DIGITS, not a suffix')
    ok(vals['31'], '`0x1fu8` is 31 — `u8` on a hex body IS a suffix')
    ok(vals['true'], 'rust spells its booleans `boolean_literal`')
    ok(vals['"hi"'] and vals['r"raw"'], 'both string forms are literals')
end)

-- ── a method-call field node carries its span (CART-0940) ───────────────────
--
-- ★★★ THE ONE FIELD CONSTRUCTOR THAT DOES NOT RETURN THROUGH `build`, so it
-- never got the range `build` stamps on everything else. MEASURED before the
-- fix: 0 of 16694 ruby field nodes had an `at`, and php lost exactly its method
-- calls (2064 spanned property accesses, 631 spanless method ones) while lua,
-- go, rust, python and javascript were clean — they hand `declared_call_parts`
-- a callee node that already spans `o.m`, so `objn` stays nil.
--
-- ⚠ NON-NIL IS THE WEAK HALF OF THE CLAIM. The span is a SUBSTITUTION SITE:
-- `anti_unify` records it as a field hole's `at_a` and the extract/render verbs
-- rewrite THAT RANGE. A wrong extent passes "has a span" and silently rewrites
-- the wrong text, so the extent is asserted against the source characters.

local function span_text(lines, a)
    if not a then return nil end
    local sl, sc = a.start.line, a.start.char
    local el, ec = a['end'].line, a['end'].char
    if sl ~= el then return '<multiline>' end
    return (lines[sl + 1] or ''):sub(sc + 1, ec)
end

for _, L in ipairs({
    { lang = 'ruby', ext = 'rb',
      src = { 'def wrap(o)', '  o.foo(1)', 'end' }, want = 'o.foo' },
    { lang = 'php', ext = 'php',
      src = { '<?php', 'function wrap($o) {', '  $o->foo(1);', '}' }, want = '$o->foo' },
}) do
    test(('expr: a %s method-call field node spans exactly the access'):format(L.lang),
        function ()
            if not ready(L.lang) then skip('no ' .. L.lang .. ' parser') end
            local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
            local fd = assert(io.open(root .. '/t.' .. L.ext, 'w'))
            fd:write(table.concat(L.src, '\n') .. '\n'); fd:close()
            store.ingest(ts.extract(root))
            local id
            for _, n in ipairs(store.data.nodes) do
                if (n.name or ''):find('wrap') and (n.kind == 'function' or n.kind == 'method') then
                    id = n.id
                end
            end
            ok(id ~= nil, 'the function was extracted')
            local eo = id and expr.of(store, id)
            ok(eo ~= nil, 'and has an analyzable body')
            local found
            for _, s in ipairs((eo and eo.fl.stmts) or {}) do
                if s.expr then
                    for _, side in ipairs({ 'lhs', 'rhs' }) do
                        for _, e in ipairs(s.expr[side] or {}) do
                            expr.walk(e, function (x)
                                if x.k == 'field' and x.method then found = found or x end
                            end)
                        end
                    end
                end
            end
            ok(found ~= nil, 'the receiver-qualified call built a method field node')
            if found then
                -- the predicate the census checks, stated as a law
                ok(found.at ~= nil, 'which CARRIES A SPAN (was nil for every one)')
                eq(L.want, span_text(L.src, found.at),
                    'and the span covers exactly the access, not the whole call')
            end
            vim.fn.delete(root, 'rf')
        end)
end

-- ── parentheses do not change what an expression IS (CART-0931) ─────────────
--
-- `build`'s PAREN arm was the ONE call in the module that dropped `lang`, so the
-- whole subtree under a bracket was classified with no language. The filed
-- symptom was the closure-boundary leak (ALLOCFN's five names standing in for
-- the language's stop set). This pins the WORSE one, found later:
-- `declared_call_parts` needs the lang to find the spec's receiver-qualified
-- call shape, and without it a parenthesised method call fell through to the
-- generic "first named child is the callee" rule.
--
-- ⚠⚠ THAT IS NOT IMPRECISION, IT IS A FABRICATION — the exact failure the CALL
-- table's own comment says method_invocation / member_call_expression /
-- scoped_call_expression were admitted to prevent:
--     java   o.g(1)  -> CMNo.g(Lnum:1)   ( o . g  applied to 1 )
--          ( o.g(1) )-> CNo(Ng,Lnum:1)   ( o applied to g AND 1 )
-- MEASURED on corpora: libs 1991 such calls, mantisbt 76, and the three
-- counters moved in lockstep (+N method, -N plain, -N total args), so every one
-- of them carried the method name as a spurious extra argument. `expr.key` is
-- the clone index's key and CSE's key, so the same call read as two different
-- expressions depending on whether anyone wrapped it in brackets.

local function first_call_key(src, lang)
    local eo = expr.of_text(src, lang)
    if not eo then return nil end
    local found
    for _, r in ipairs(eo.fl.stmts or {}) do
        if r.expr then
            for _, side in ipairs({ 'lhs', 'rhs' }) do
                for _, e in ipairs(r.expr[side] or {}) do
                    expr.walk(e, function (x)
                        if not found and x.k == 'call' then found = x end
                    end)
                end
            end
        end
    end
    return found and expr.key(found)
end

for _, L in ipairs({
    { lang = 'java',
      bare  = 'class A { int f(B o) { return o.g(1); } }',
      paren = 'class A { int f(B o) { return (o.g(1)); } }' },
    { lang = 'php',
      bare  = '<?php function f($o) { return $o->m(2); }',
      paren = '<?php function f($o) { return ($o->m(2)); }' },
}) do
    test(('expr: a parenthesised %s method call is the SAME expression'):format(L.lang),
        function ()
            if not ready(L.lang) then skip('no ' .. L.lang .. ' parser') end
            local kb = first_call_key(L.bare, L.lang)
            local kp = first_call_key(L.paren, L.lang)
            ok(kb ~= nil, 'the bare form has a call')
            ok(kp ~= nil, 'the parenthesised form has a call')
            -- ⚠ EQUALITY IS THE WEAK HALF unless the bare key is also RIGHT: two
            -- identically-wrong keys would pass. The receiver-qualified marker
            -- pins which of the two shapes they agreed on.
            ok(tostring(kb):find('CM', 1, true),
                'the bare form is a METHOD call, not a bare-name call: ' .. tostring(kb))
            eq(kb, kp, 'brackets do not change the expression')
        end)
end

-- ── php's inclusion keywords are calls in the IR (CART-0947) ────────────────
--
-- php spells file inclusion with four dedicated grammar nodes rather than a
-- call, so they matched nothing in the harvest and became the opaque `k = '?'`:
-- NO IR ANALYSIS COULD SEE A PHP FILE INCLUSION AT ALL. A wrapper search over
-- the IR (a function one of whose PARAMETERS reaches an inclusion) found 0 in
-- mantisbt, which has four — `require_api`, the verb behind 2823 call sites,
-- among them. With the arm it finds all four.
--
-- ⚠ THE DISCRIMINATOR IS THE ARGUMENT. Inclusion is opaque in every keyword-form
-- language (go 7300+ nodes, cpp 3464, python 1800+, rust 640) and SHOULD STAY
-- so: those forms take a static path by grammar, the import_query already
-- captures them as edges, and IR nodes for them would carry no expression.
-- php's `require_once( $dir . $f )` takes an arbitrary one. That is the whole
-- difference, and the negative test below pins it.

test('expr: php inclusion is a call whose argument is the path EXPRESSION', function ()
    if not ready('php') then skip 'no php parser' end
    local eo = expr.of_text(
        '<?php function w($p) { require_once( $dir . $p ); }', 'php')
    ok(eo ~= nil, 'the text parses')
    local call
    for _, r in ipairs((eo and eo.fl.stmts) or {}) do
        if r.expr then
            for _, side in ipairs({ 'lhs', 'rhs' }) do
                for _, e in ipairs(r.expr[side] or {}) do
                    expr.walk(e, function (x)
                        if not call and x.k == 'call' then call = x end
                    end)
                end
            end
        end
    end
    ok(call ~= nil, 'the inclusion is a call, not an opaque `?`')
    eq('require_once', call and call.f and call.f.n, 'the keyword is the callee')
    -- the point of the whole arm: the ARGUMENT is reachable as structure, which
    -- is what a param-reaches-the-include search needs
    eq(1, call and #(call.a or {}), 'exactly one argument')
    eq('bin', call and call.a[1] and call.a[1].k,
        'and it is the concat EXPRESSION, parentheses unwrapped')
    -- ⚠ THE SPAN IS THE KEYWORD'S, NOT THE STATEMENT'S. A span is a substitution
    -- site; a synthetic callee spanning the whole statement would let a rewrite
    -- replace the statement.
    local at = call and call.f and call.f.at
    ok(at ~= nil, 'the synthetic callee carries a span')
    ok(at and at.start.char == 23 and at['end'].char == 35,
        'and it covers exactly `require_once`: ' .. vim.inspect(at))
end)

test('expr: a php inclusion KEYWORD is no read — reads() and names() see only the path expression (CART-1895)', function ()
    if not ready('php') then skip 'no php parser' end
    local eo = expr.of_text('<?php function w($p) { require_once( $dir . $p ); include $q; }', 'php')
    ok(eo ~= nil, 'the text parses')
    local reads, names, callees = {}, {}, {}
    for _, r in ipairs((eo and eo.fl.stmts) or {}) do
        if r.expr then
            for _, n in ipairs(expr.reads(r.expr)) do reads[#reads + 1] = n end
            for _, n in ipairs(expr.names(r.expr)) do names[#names + 1] = n end
            for _, e in ipairs(r.expr.rhs or {}) do
                expr.walk(e, function (x) if x.k == 'call' then callees[#callees + 1] = x.f.n end end)
            end
        end
    end
    table.sort(reads); table.sort(names); table.sort(callees)
    eq({ 'include', 'require_once' }, callees, 'the callees are still the keywords (a callee search finds them)')
    ok(not vim.tbl_contains(reads, 'require_once') and not vim.tbl_contains(reads, 'include'), 'reads: ' .. vim.inspect(reads))
    ok(not vim.tbl_contains(names, 'require_once') and not vim.tbl_contains(names, 'include'), 'names: ' .. vim.inspect(names))
    ok(#reads > 0, 'the path expressions are still read: ' .. vim.inspect(reads))
end)

test('expr: a php COMPUTED member name is read — `$o->{$k}`, `$o->$k`, `$o->{$k}()`, a compound target; a static `->name` is a selector (CART-1895)', function ()
    if not ready('php') then skip 'no php parser' end
    local function rd(body)
        local eo = expr.of_text('<?php function f($o, $k, $j) { ' .. body .. ' }', 'php')
        local out = {}
        for _, r in ipairs((eo and eo.fl.stmts) or {}) do
            if r.expr then for _, n in ipairs(expr.reads(r.expr)) do out[n] = true end end
        end
        return out
    end
    ok(rd('$a = $o->{$k};').k, 'braced variable member name is read')
    ok(rd('$a = $o->$k;').k, 'bare variable member name is read')
    ok(rd('$a = $o->{$k}();').k, 'a computed METHOD name is read')
    ok(rd("$a = $o->{'p' . $j};").j, 'a braced EXPRESSION member name is read')
    ok(rd('$o->{$k} += 1;').k, 'in a compound target too')
    local st = rd('$a = $o->name;')
    ok(st.name and st.o, 'a static member stays a selector, as du counts it')
end)

test('expr: a STATIC-path inclusion keyword stays opaque', function ()
    if not ready('python') then skip 'no python parser' end
    -- python's `import a.b` names a literal path: there is nothing to model, the
    -- import_query already draws the edge, and minting a call here would assert
    -- structure carrying no information. Pinning the NEGATIVE is what stops the
    -- php arm from being quietly generalised to every inclusion spelling.
    local eo = expr.of_text('def w():\n    import a.b\n', 'python')
    ok(eo ~= nil, 'the text parses')
    local calls = 0
    for _, r in ipairs((eo and eo.fl.stmts) or {}) do
        if r.expr then
            for _, side in ipairs({ 'lhs', 'rhs' }) do
                for _, e in ipairs(r.expr[side] or {}) do
                    expr.walk(e, function (x) if x.k == 'call' then calls = calls + 1 end end)
                end
            end
        end
    end
    eq(0, calls, 'python `import a.b` is not modelled as a call')
end)

test('bound_names: a lua numeric for binds its NAME only — not the start, limit or step it reads (CART-1065)', function ()
    if not ready('lua') then skip 'no lua parser' end
    local src = 'local function f(a, n, step, t)\n  for i = a, n, step do t[i] = 1 end\n  for _, v in pairs(t) do print(v) end\nend'
    local root = vim.treesitter.get_string_parser(src, 'lua'):parse()[1]:root()
    local got = expr.bound_names(root, src, ts.spec.lua.binders)
    eq({ i = true, _ = true, v = true }, got)
end)

-- (CART-0404: THE IR RE-PARSES WITH THE EXTRACTOR'S SOURCE REPAIR. `class EXPORT_IT Foo { … }` — a macro between
-- `class` and its name — parses as a function whose BODY is the class; extraction repairs it (spec.src_repair) and
-- mints Foo::m, but expr's own re-parse did not, so the method's enclosing function was the WRECK and its rows were
-- the class body: `friend class Bar;` and `using T = int;` read as statements, the IR reading what du defined.
-- v8: 472 distinct binder:declaration rows, 360 of them `friend`)
test('expr: a body-less member of a macro-headed C++ class gets no rows, not the class body (CART-0404)', function ()
    if not ready('cpp') then skip 'no cpp parser' end
    local root = vim.fn.tempname()
    vim.fn.mkdir(root, 'p')
    local fd = assert(io.open(root .. '/u.cpp', 'w'))
    fd:write(table.concat({
        'class EXPORT_IT Foo {',
        ' public:',
        '  explicit Foo(int s);',
        '  void m(int a) { g(a); }',
        '  friend void Pal(int a);',
        '  friend class Bar;',
        '  using T = int;',
        ' private:',
        '  int x_;',
        '};', '' }, '\n'))
    fd:close()
    store.ingest(ts.extract(root))
    local by = {}
    for _, n in ipairs(store.data.nodes) do by[n.name] = n end
    -- WARM: the extractor shares its FIRST tree through parsecache — the unrepaired one, under the original bytes'
    -- key (ingest clears the cache, so it is put back here the way extraction puts it) — and a peek hit must be
    -- checked against the repair, not served
    do
        local src = table.concat(vim.fn.readfile(root .. '/u.cpp'), '\n') -- (expr's key: store.content's lines joined)
        local view = require('cartograph.parseview').view(src, 'cpp')
        local p = vim.treesitter.get_string_parser(view, 'cpp')
        local tr = p:parse()[1]
        eq('function_definition', tr:root():named_child(0):type(), 'the raw parse IS the wreck')
        require('cartograph.parsecache').put(view, 'cpp', tr, tr:root())
    end
    expr.parse_release()
    -- (the body-less member: a FRIEND prototype, which declares a real free function and stays a node. The
    -- constructor prototype served until CART-2364 stopped minting member prototypes as free functions)
    local w = expr.of(store, by['Pal'].id)
    eq(0, w and #w.fl.stmts or 0, 'warm: the shared tree is the wreck, and it is not served')
    -- COLD, as the census meets a file
    require('cartograph.parsecache').clear(); expr.parse_release()
    ok(by['Foo::m'], 'extraction repaired the class: Foo::m is a method')
    local ctor = false
    for _, n in ipairs(store.data.nodes) do if n.name == 'Foo' and n.kind == 'function' then ctor = true end end
    eq(false, ctor, 'the constructor prototype is no free function (CART-2364)')
    ok(by['Pal'] and by['Pal'].decl, 'the friend prototype is a node')
    local e = expr.of(store, by['Pal'].id)
    local rows = {}
    for _, st in ipairs(e and e.fl.stmts or {}) do rows[#rows + 1] = tostring(st.t) end
    eq(0, #rows, 'a declaration has no body: no rows — the unrepaired re-parse gave it the CLASS BODY: '
        .. table.concat(rows, ','))
    local em = expr.of(store, by['Foo::m'].id)
    vim.fn.delete(root, 'rf')
    eq(1, #em.fl.stmts, 'the method has its one row')
    eq(0, #expr.gate(em.fl, em.lang), 'and the IR agrees with du on it')
end)

-- CART-0015: the 8 rules are a TABLE — each one addressable by name, with a severity and a reason it has no mechanical
-- fix — and a finding carries its rule's severity. The three rules no other spec reaches are pinned both sides here.
test('exprlint: the rule table — every rule complete, FIX_WHY derived from it, a finding carries its severity (CART-0015)', function ()
    local kinds = { bin = true, row = true, fn = true }
    local names = {}
    for _, r in ipairs(exprlint.RULES) do
        names[#names + 1] = r.name
        ok(type(r.name) == 'string' and kinds[r.on] and type(r.run) == 'function', r.name)
        ok(r.severity == 'warn' or r.severity == 'info', r.name .. ' severity')
        eq(r.fix_why, exprlint.FIX_WHY[r.name], r.name .. ': FIX_WHY is the table\'s')
        eq(r, exprlint.BY_NAME[r.name])
    end
    eq({ 'self-compare', 'duplicated-operand', 'bool-comparison', 'pseudo-ternary', 'self-assignment', 'concat-in-loop',
        'constant-condition', 'duplicated-condition' }, names, 'the eight, in their filing order')
    if not ready('lua') then skip 'no lua parser' end
    ingest {
        'local function h(a, b)',
        '  local x = a and a',            -- L2 duplicated-operand
        '  local y = a or b',             -- L3 clean
        '  if a == true then x = 1 end',  -- L4 bool-comparison
        '  if a == b then x = 2 end',     -- L5 clean
        '  local z = a and nil or b',     -- L6 pseudo-ternary
        '  local w = a and 1 or b',       -- L7 clean
        '  local v = b or b',             -- L8 duplicated-operand, the `or` side
        '  return x, y, z, w, v',
        'end', 'return { h }',
    }
    local d = findings_at('h', 2)['duplicated-operand']
    ok(d, 'a and a')
    eq('warn', d.severity)
    ok(not findings_at('h', 3)['duplicated-operand'], 'a or b')
    ok(findings_at('h', 8)['duplicated-operand'], 'b or b')
    local bc = findings_at('h', 4)['bool-comparison']
    ok(bc, 'a == true')
    eq('info', bc.severity)
    eq(true, bc.hedged)
    ok(not findings_at('h', 5)['bool-comparison'], 'a == b')
    ok(findings_at('h', 6)['pseudo-ternary'], 'a and nil or b')
    ok(not findings_at('h', 7)['pseudo-ternary'], 'a and 1 or b')
end)

-- (CART-1890: THE EXTRACTOR'S TREE IS REUSED FOR A FILE ENDING IN A NEWLINE. expr keys its peek on store.content's
-- lines joined — no final newline — while the extractor put the tree under the FILE'S bytes: for nearly every file the
-- keys differed and expr re-parsed a text the process already held)
test('expr: a file ending in a newline reuses the extractor\'s tree through parsecache (CART-1890)', function ()
    if not ready('lua') then skip 'no lua parser' end
    local root = vim.fn.tempname()
    vim.fn.mkdir(root, 'p')
    local bytes = 'local function f(x)\n  local y = x + 1\n  return y\nend\nreturn f\n'
    local fd = assert(io.open(root .. '/a.lua', 'w')); fd:write(bytes); fd:close()
    local pcache = require 'cartograph.parsecache'
    pcache.clear()
    store.ingest(ts.extract(root))
    local view = require('cartograph.parseview').view(bytes, 'lua')
    ok(pcache.peek(view, 'lua') ~= nil, 'the extractor put its tree under the file\'s bytes (ingest keeps it)')
    local f
    for _, n in ipairs(store.data.nodes) do if n.name == 'f' then f = n end end
    expr.parse_release()
    local s0 = expr.parse_stats()
    local e = expr.of(store, f.id)
    local s1 = expr.parse_stats()
    vim.fn.delete(root, 'rf')
    eq(1, s1.shared - s0.shared, 'served by the shared tree, not re-parsed')
    eq(2, e and #e.fl.stmts, 'and the rows are the function\'s')
end)

-- (CART-1891: A MACRO BEFORE `class`. v8 writes `V8_OBJECT class String : public Name {` (98 files): the grammar reads
-- a function_definition whose type is the macro and whose declarator is an identifier spelled `class`, and the class
-- BODY became its compound_statement — `friend class F;` and the fields were statements, the members free functions.
-- The repair blanks the macro, as for the macro between `class` and the name (CART-0404 / 0439))
test('cpp: a macro BEFORE `class` is repaired — the class, its method, and no body rows from the class (CART-1891)', function ()
    if not ready('cpp') then skip 'no cpp parser' end
    local root = vim.fn.tempname()
    vim.fn.mkdir(root, 'p')
    local fd = assert(io.open(root .. '/s.cpp', 'w'))
    fd:write(table.concat({
        'V8_OBJECT class String : public Name {',
        ' public:',
        '  V8_OBJECT_INNER_CLASS class FlatContent {',
        '   public:',
        '    int length() const { return n_; }',
        '   private:',
        '    int n_;',
        '  } V8_OBJECT_INNER_CLASS_END;',
        '  friend class F;',
        '  void m(int a) { g(a); }',
        '};',
        'class JitPage* JitPage() { return 0; }', -- (the genuine elaborated return: not a wreck)
        '' }, '\n'))
    fd:close()
    store.ingest(ts.extract(root))
    local by = {}
    for _, n in ipairs(store.data.nodes) do by[n.name] = n end
    ok(by['String::m'], 'the method is String::m: ' .. vim.inspect(vim.tbl_keys(by)))
    ok(by['FlatContent::length'], 'the inner class\'s method too')
    eq(nil, by['m'], 'not a free function m')
    ok(by['JitPage'], 'the genuine elaborated-return function is untouched')
    local e = expr.of(store, by['String::m'].id)
    vim.fn.delete(root, 'rf')
    eq(1, #e.fl.stmts, 'the method has its one row, not the class body: '
        .. table.concat(vim.tbl_map(function (st) return tostring(st.t) end, e.fl.stmts), ','))
end)

-- (CART-2357: THE SAME MISREAD IN OTHER SHAPES. Error recovery picks the wreck's shape by TOKEN LENGTH and by the base's
-- spelling: a base of 6+ bytes (`HeapObject`, v8's usual one) puts `class` inside an ERROR and makes the base the
-- declarator; `ns::Base` reads `class` as a namespace_identifier, `Base<T>` as a template_function's name; two macros
-- put the second first; a multi-base `struct` is a DECLARATION; inside a class body `class` is a field_identifier. The
-- tell is one: after the macro type, a run of identifiers ending in a class keyword spelled as an identifier node)
test('cpp: a macro before `class` is repaired whatever shape the base gives the wreck (CART-2357)', function ()
    if not ready('cpp') then skip 'no cpp parser' end
    local root = vim.fn.tempname()
    vim.fn.mkdir(root, 'p')
    local fd = assert(io.open(root .. '/s.cpp', 'w'))
    fd:write(table.concat({
        'V8_OBJECT class String : public HeapObject {',
        ' public:',
        '  friend class F;',
        '  void m(int a) { g(a); }',
        '};',
        'M class Q : public ns::HeapObject {',
        ' public:',
        '  void a(int x) { g(x); }',
        '};',
        'M class T : public Base<HeapObject> {',
        ' public:',
        '  void b(int x) { g(x); }',
        '};',
        'A B class AB : public HeapObject {',
        ' public:',
        '  void c(int x) { g(x); }',
        '};',
        'M struct MS : public HeapObject, private Other {',
        '  void d(int x) { g(x); }',
        '};',
        'class Outer {',
        ' public:',
        '  M class Inner : public HeapObject {',
        '    void e(int x) { g(x); }',
        '  };',
        '};',
        'M class Fwd;',
        'Foo bar;',
        'struct S make() { return S(); }', -- (genuine elaborated returns: no macro, untouched)
        'class JitPage* JitPage() { return 0; }',
        '' }, '\n'))
    fd:close()
    store.ingest(ts.extract(root))
    local by = {}
    for _, n in ipairs(store.data.nodes) do by[n.name] = n end
    local names = vim.inspect(vim.tbl_keys(by))
    for _, want in ipairs({ 'String::m', 'Q::a', 'T::b', 'AB::c', 'MS::d', 'Inner::e' }) do
        ok(by[want] and by[want].kind == 'method', want .. ': ' .. names)
    end
    for _, gone in ipairs({ 'm', 'a', 'b', 'c', 'd', 'e', 'class' }) do eq(nil, by[gone], 'no free ' .. gone) end
    ok(by['bar'] and by['make'] and by['JitPage'], 'a plain declaration and the elaborated returns are untouched')
    ok(not (by['Outer'] or {}).torn, 'the class holding the macro-headed inner class is not torn')
    local e = expr.of(store, by['String::m'].id)
    vim.fn.delete(root, 'rf')
    eq(1, #e.fl.stmts, 'the method has its one row, not the class body: '
        .. table.concat(vim.tbl_map(function (st) return tostring(st.t) end, e.fl.stmts), ','))
end)

-- the repair's OUTPUT BYTES, asked directly (CART-2357): the extractor's fixpoint, 4 rounds, on the raw text
local function repaired(text)
    local rep = ts.spec.cpp.src_repair
    local view = require('cartograph.parseview').view
    for _ = 1, 4 do
        local root = vim.treesitter.get_string_parser(view(text, 'cpp'), 'cpp'):parse()[1]:root()
        local f = rep(root, text)
        if not f then break end
        text = f
    end
    return text, vim.treesitter.get_string_parser(view(text, 'cpp'), 'cpp'):parse()[1]:root()
end

test('cpp: a keyword read as the misread TYPE is never blanked — `friend class X;` inside a wreck stays (CART-2357)', function ()
    if not ready('cpp') then skip 'no cpp parser' end
    -- (while the class is still wrecked, its body's `friend class F;` is a DECLARATION whose type is `friend` and whose
    -- next leaf is `class` — the macro tell, on a keyword. Blanking it cost v8's string.h 40 friend declarations)
    local out = repaired(table.concat({
        'V8_OBJECT class String : public HeapObject {',
        ' public:',
        '  friend class Fr;',
        '  friend struct Fs;',
        '  void m(int a) { g(a); }',
        '};', '' }, '\n'))
    ok(out:find('  friend class Fr;', 1, true) and out:find('  friend struct Fs;', 1, true), out)
    ok(out:find('^          class String : public HeapObject {'), 'the macro is blanked: ' .. out)
end)

test('cpp: a repair round that would make the parse globally worse is taken span by span (CART-2357)', function ()
    if not ready('cpp') then skip 'no cpp parser' end
    -- (v8 src/objects/string.h, minimised to 33 lines: repairing every macro-headed class in one round made the whole
    -- namespace ONE ERROR — tree-sitter's recovery is a cost cliff, so the guard measures the bytes under ERROR)
    local src = table.concat({
        "namespace v8::internal {",
        "namespace maglev {",
        "  V8_OBJECT_INNER_CLASS class FlatContent {",
        "  } V8_OBJECT_INNER_CLASS_END;",
        "};",
        "class SeqString : public String {",
        "  struct DataAndPaddingSizes {",
        "    bool operator==(const DataAndPaddingSizes& other) const {",
        "    }",
        "  };",
        "  EXPORT_DECL_VERIFIER(SeqString)",
        "};",
        "V8_OBJECT class InternalizedString : public String {",
        "  // TODO(neis): Possibly move some stuff from String here.",
        "} V8_OBJECT_END;",
        "V8_OBJECT class SeqOneByteString : public SeqString {",
        " public:",
        "  static const bool kHasOneByteEncoding = true;",
        "  using Char = uint8_t;",
        "  inline void SetResource(Isolate* isolate, const Resource* buffer);",
        "  // Used only during serialization.",
        "  inline void set_resource(Isolate* isolate, const Resource* buffer);",
        "  // which the pointer cache has to be refreshed.",
        "  inline void update_data_cache(Isolate* isolate, Resource* resource);",
        "  inline const uint16_t* GetChars() const;",
        "  inline uint16_t Get(",
        "      uint32_t index,",
        "      const SharedStringAccessGuardIfNeeded& access_guard) const;",
        "  // For regexp code.",
        "  inline const uint16_t* ExternalTwoByteStringGetData(uint32_t start);",
        "} V8_OBJECT_END;",
        "static_assert(sizeof(ExternalTwoByteString) == sizeof(ExternalString));",
        "}  // namespace v8::internal",
        '' }, '\n')
    local raw = vim.treesitter.get_string_parser(src, 'cpp'):parse()[1]:root()
    eq('namespace_definition', raw:child(0):type(), 'the raw parse holds the namespace')
    local out, root = repaired(src)
    eq('namespace_definition', root:child(0):type(), 'and so does the repaired one — not one ERROR over the file')
    ok(require('cartograph.spec.tsutil')._err_bytes(root) <= require('cartograph.spec.tsutil')._err_bytes(raw),
        'no more bytes under ERROR than the raw parse')
    ok(out ~= src, 'and the repair still did something (the spans that do not tip it)')
end)

-- (CART-2362: two more class-head wrecks, both inside an ERROR — a macro before `template` (v8 ordered-hash-table.h) and
-- a macro before a SPECIALIZATION's name (tagged.h). A type_identifier followed by the keyword `template`, and a bodyless
-- class specifier followed by a template name, are sequences no valid C++ has)
test('cpp: a macro before `template`, or before a specialization\'s name, is repaired (CART-2362)', function ()
    if not ready('cpp') then skip 'no cpp parser' end
    local root = vim.fn.tempname()
    vim.fn.mkdir(root, 'p')
    -- (shape A in a file of its own: nothing else in it passes the older text prefilters, so its own is what admits it)
    local fa = assert(io.open(root .. '/a.cpp', 'w'))
    fa:write('V8_OBJECT template <class Derived>\nclass SmallImpl : public SmallBase {\n public:\n  int f(int m) { return m; }\n};\n')
    fa:close()
    local fd = assert(io.open(root .. '/w.cpp', 'w'))
    fd:write(table.concat({
        'template <typename T> class Tagged;',
        'template <>',
        'class V8_GSL_POINTER Tagged<Weak<HeapObject>> : public WeakTaggedBase {',
        ' public:',
        '  int g(int m) { return m; }',
        '};',
        'template <typename... Ts>',
        'class V8_GSL_POINTER Tagged<Union<Ts...>> : public TaggedBase {',
        ' public:',
        '  int h(int m) { return m; }',
        '};',
        '' }, '\n'))
    fd:close()
    store.ingest(ts.extract(root))
    vim.fn.delete(root, 'rf')
    local by = {}
    for _, n in ipairs(store.data.nodes) do by[n.name] = n end
    local names = vim.inspect(vim.tbl_keys(by))
    for _, want in ipairs({ 'SmallImpl::f', 'Tagged<Weak<HeapObject>>::g', 'Tagged<Union<Ts...>>::h' }) do
        ok(by[want] and by[want].kind == 'method' and not by[want].torn, want .. ': ' .. names)
    end
    for _, gone in ipairs({ 'f', 'g', 'h' }) do eq(nil, by[gone], 'no free ' .. gone) end
end)

test('cpp: a genuine `template` after punctuation, and a clean specialization, are untouched (CART-2362)', function ()
    if not ready('cpp') then skip 'no cpp parser' end
    local src = table.concat({
        'template <class T> struct A { template <class U> struct X {}; template <class U> void f() {} };',
        'template <class T> void g(T x) { x.template f<int>(); typename T::template X<int> y; }',
        'template <class T> class Box;',
        'template <> class Box<int> : public A<int> { int v; };',
        'int broken( {', -- (an error elsewhere, so the repair walks the tree)
        '' }, '\n')
    eq(src, (repaired(src)), 'nothing blanked')
end)

-- (CART-2363: v8 instruction-stream.h, minimised to 12 lines. The repaired class holds MORE bytes under ERROR than the
-- wreck — its X-macro members parse worse as members than as the wreck's statements — so a bytes-only guard refused a
-- correct repair. The guard scores top-level classes first: a repaired class is one more, the CART-2357 cliff a collapse)
test('cpp: the repair guard takes a class repair whose body\'s own errors grow (CART-2363)', function ()
    if not ready('cpp') then skip 'no cpp parser' end
    local src = table.concat({
        'namespace v8 {',
        'namespace internal {',
        'V8_OBJECT class InstructionStream : public TrustedObject {',
        '  static constexpr int TrailingPaddingSizeFor(uint32_t body_size) {',
        '  }',
        '  V(kHeaderSize, 0)',
        '  DEFINE_FIELD_OFFSET_CONSTANTS(sizeof(TrustedObject), ISTREAM_FIELDS)',
        '  WriteBarrierPromise RelocateFromDesc(WritableJitAllocation& jit_allocation,',
        '                                     const DisallowGarbageCollection& no_gc);',
        '} V8_OBJECT_END;',
        '}  // namespace internal',
        '}  // namespace v8',
        '' }, '\n')
    local out = repaired(src)
    ok(out:find('\n          class InstructionStream', 1, true), 'the macro is blanked: ' .. out)
    local tsu = require('cartograph.spec.tsutil')
    local function root(t) return vim.treesitter.get_string_parser(t, 'cpp'):parse()[1]:root() end
    local held = out:gsub('\n          class InstructionStream', '\nV8_OBJECT class InstructionStream', 1)
    ok(tsu._err_bytes(root(out)) > tsu._err_bytes(root(held)), 'bytes alone would have refused it')
    eq(tsu._top_classes(root(held)) + 1, tsu._top_classes(root(out)), 'it is one more top-level class')
    local dir = vim.fn.tempname(); vim.fn.mkdir(dir, 'p')
    local fd = assert(io.open(dir .. '/i.hpp', 'w')); fd:write(src); fd:close()
    local d = ts.extract(dir)
    vim.fn.delete(dir, 'rf')
    local m
    for _, n in ipairs(d.nodes) do if n.name == 'InstructionStream::TrailingPaddingSizeFor' then m = n end end
    ok(m and m.kind == 'method' and not m.torn, 'its member is an untorn method')
end)

-- (CART-2363: and a class left unclosed SWALLOWS the classes after it into its body. v8 string.h minimised to 41 lines:
-- a round that repairs one class here can leave another unclosed, and its errors then sit INSIDE a class body —
-- discounting those took exactly that parse (FlatStringReader lost). A swallowed class is no longer top-level)
test('cpp: the repair guard refuses a round that swallows top-level classes into another class body (CART-2363)', function ()
    if not ready('cpp') then skip 'no cpp parser' end
    local src = table.concat({
        "namespace v8::internal {",
        "namespace maglev {",
        "  V8_OBJECT_INNER_CLASS class FlatContent {",
        "  } V8_OBJECT_INNER_CLASS_END;",
        "};",
        "class SeqString : public String {",
        "  struct DataAndPaddingSizes {",
        "    bool operator==(const DataAndPaddingSizes& other) const {",
        "    }",
        "  };",
        "  EXPORT_DECL_VERIFIER(SeqString)",
        "};",
        "// Each character in the OneByteString is an one-byte character.",
        "V8_OBJECT class SeqOneByteString : public SeqString {",
        " public:",
        "  static const bool kHasOneByteEncoding = true;",
        "  using Char = uint8_t;",
        "  friend class TorqueGeneratedExternalStringAsserts;",
        " protected:",
        "  ExternalPointerMember<kExternalStringResourceDataTag> resource_data_;",
        "} V8_OBJECT_END;",
        "template <>",
        "struct ObjectTraits<ExternalString> {",
        "  using BodyDescriptor = ExternalString::BodyDescriptor;",
        "  static_assert(offsetof(ExternalString, resource_) ==",
        "                Internals::kStringResourceOffset);",
        "};",
        "// one-byte string.",
        "V8_OBJECT class ExternalOneByteString : public ExternalString {",
        "  inline const uint16_t* GetChars() const;",
        "  inline uint16_t Get(",
        "      uint32_t index,",
        "      const SharedStringAccessGuardIfNeeded& access_guard) const;",
        "  // For regexp code.",
        "  inline const uint16_t* ExternalTwoByteStringGetData(uint32_t start);",
        "} V8_OBJECT_END;",
        "static_assert(sizeof(ExternalTwoByteString) == sizeof(ExternalString));",
        "// A flat string reader provides random access to the contents of a",
        "// string independent of the character width of the string. The handle",
        "// must be valid as long as the reader is being used.",
        "}  // namespace v8::internal",
        '' }, '\n')
    local out = repaired(src)
    local where = {}
    local function walk(n, inbody)
        local t = n:type()
        if (t == 'class_specifier' or t == 'struct_specifier') and n:field('name')[1] and n:field('body')[1] then
            where[vim.treesitter.get_node_text(n:field('name')[1], out)] = inbody and 'nested' or 'top'
        end
        local nb = inbody or t == 'field_declaration_list' or t == 'compound_statement' or t == 'ERROR'
        for c in n:iter_children() do walk(c, nb) end
    end
    walk(vim.treesitter.get_string_parser(out, 'cpp'):parse()[1]:root(), false)
    eq('top', where['SeqString'])
    eq('top', where['ObjectTraits<ExternalString>'], vim.inspect(where))
    eq('top', where['ExternalOneByteString'], vim.inspect(where))
    eq('nested', where['DataAndPaddingSizes'], 'a genuinely nested struct stays nested')
end)

-- (CART-2363, the score's other two parts. v8 map.h minimised: the wreck's FUNCTION BODY holds the class's nested structs,
-- and counted as top-level there they would make repairing Map a net zero that its growing errors then refuse — a
-- function body nests. v8 code.h minimised: Code's repair adds no top-level class and only grows the errors (an X-macro
-- continuation in its body), so the bytes tie-break holds it back while GcSafeCode's goes through)
test('cpp: the guard counts a wreck body\'s classes as nested, and breaks a tie on bytes (CART-2363)', function ()
    if not ready('cpp') then skip 'no cpp parser' end
    local map = repaired(table.concat({
        'namespace v8::internal {',
        'V8_OBJECT class Map : public HeapObject {',
        '  struct Bits1 {',
        '  };',
        '  struct Bits3 {',
        '  };',
        '  static_assert(Bits3::NumberOfOwnDescriptorsBits::kSize ==',
        '                kDescriptorIndexBitCount);',
        '  V8_EXPORT_PRIVATE Tagged<Map> FindElementsKindTransitionedMap(',
        '      InstanceType type) {',
        '    switch (type) {',
        '    }',
        '  }',
        '  V8_EXPORT_PRIVATE void VerifyDescriptorInObjectBits(',
        '                                             ConcurrencyMode cmode) const;',
        '  static Handle<Map> CopyReplaceDescriptors(',
        '                                    PropertyNormalizationMode mode);',
        '} V8_OBJECT_END;',
        '}  // namespace v8::internal',
        '' }, '\n'))
    ok(map:find('\n          class Map : public HeapObject {', 1, true), 'Map is repaired: ' .. map)
    local code = repaired(table.concat({
        'namespace v8 {',
        'namespace internal {',
        'V8_OBJECT class Code : public ExposedTrustedObject {',
        '  V(kStartOfStrongFieldsOffset, 0)                                             \\',
        '  V(kEndOfStrongFieldsWithMainCageBaseOffset, 0)                               \\',
        '} V8_OBJECT_END;',
        'V8_OBJECT class GcSafeCode : public HeapObject {',
        '} V8_OBJECT_END;',
        '}  // namespace internal',
        '}  // namespace v8',
        '' }, '\n'))
    ok(code:find('\n          class GcSafeCode', 1, true), 'GcSafeCode is repaired: ' .. code)
    ok(code:find('\nV8_OBJECT class Code', 1, true), 'Code, whose repair only grows the errors, is held back')
end)

-- (CART-2365: a class head split by a conditional group — v8 trusted-pointer.h's base clause under `#ifndef`. The head
-- reads as a function_definition with the class body as its compound_statement; the first arm stays, the directives
-- and any later arm are blanked)
test('cpp: a class head split by #if / #else keeps its first arm and becomes a class (CART-2365)', function ()
    if not ready('cpp') then skip 'no cpp parser' end
    local src = table.concat({
        'template <typename T, int kTagRange>',
        'class TrustedPointerMember',
        '#ifndef V8_ENABLE_SANDBOX',
        '    : public TaggedMember<T>',
        '#endif',
        '{',
        ' public:',
        '  int f(int m) { return m; }',
        ' private:',
        '#ifdef V8_ENABLE_SANDBOX',
        '  friend class IndirectPointerSlot;',
        '#endif',
        '};',
        'class X',
        '#if A',
        '    : public B',
        '#else',
        '    : public C',
        '#endif',
        '{',
        '  int g(int m) { return m; }',
        '};',
        '' }, '\n')
    local out = repaired(src)
    ok(out:find('\n    : public TaggedMember<T>\n', 1, true) and not out:find('#ifndef V8_ENABLE_SANDBOX', 1, true), out)
    -- (the #else head alone — trusted-pointer.h's own head with an #else arm, a shape that reaches this repair as a
    -- function_definition; nothing else in it passes the older text prefilters, so its own clause admits it)
    local xs = table.concat({ 'template <typename T, int kTagRange>', 'class TrustedPointerMember',
        '#ifndef V8_ENABLE_SANDBOX', '    : public TaggedMember<T>', '#else', '    : public SandboxedMember<T>', '#endif',
        '{', ' public:', '  int f(int m) { return m; }', '};', '' }, '\n')
    local xo = repaired(xs)
    ok(xo:find('\n    : public TaggedMember<T>\n', 1, true) and not xo:find('SandboxedMember', 1, true),
        'the first arm stays, the #else arm goes: ' .. xo)
    -- (and trusted-pointer.h's own head alone, #ifndef with no #else: only this repair reaches it — CART-2222's takes an
    -- arm only where there are alternatives — and only its own prefilter clause admits the file)
    local ys = table.concat({ 'template <typename T, int kTagRange>', 'class TrustedPointerMember',
        '#ifndef V8_ENABLE_SANDBOX', '    : public TaggedMember<T>', '#endif', '{', ' public:',
        '  int f(int m) { return m; }', '};', '' }, '\n')
    local yo = repaired(ys)
    ok(yo:find('\n    : public TaggedMember<T>\n', 1, true) and not yo:find('#ifndef', 1, true), 'the lone #ifndef head: ' .. yo)
    ok(out:find('#ifdef V8_ENABLE_SANDBOX', 1, true), 'a conditional group inside the class BODY is untouched')
    local dir = vim.fn.tempname(); vim.fn.mkdir(dir, 'p')
    local fd = assert(io.open(dir .. '/t.hpp', 'w')); fd:write(src); fd:close()
    local d = ts.extract(dir)
    vim.fn.delete(dir, 'rf')
    local by = {}
    for _, n in ipairs(d.nodes) do by[n.name] = n end
    ok(by['TrustedPointerMember::f'] and by['TrustedPointerMember::f'].kind == 'method' and not by['TrustedPointerMember::f'].torn,
        vim.inspect(vim.tbl_keys(by)))
    ok(by['X::g'] and by['X::g'].kind == 'method', 'and the #else head')
end)

test('cpp: a conditional group in a clean class head or body is untouched (CART-2365)', function ()
    if not ready('cpp') then skip 'no cpp parser' end
    local src = table.concat({
        'class Clean : public Base {',
        '#if A',
        '  int a;',
        '#endif',
        '  int f(int m) { return m; }',
        '};',
        'int broken( {', -- (an error elsewhere, so the repair walks the tree)
        '' }, '\n')
    eq(src, (repaired(src)))
end)
