-- The tree-sitter GraphProvider: same neutral schema, no lua-ls. The acid
-- test is cross-provider: the wiretap listener audit must reproduce from a
-- tree-sitter extraction of the same fixture the lua-ls golden uses. Then a
-- small C project proves the language-agnostic half: functions, name-matched
-- cross-file calls, include edges, df-lite, dispatch-table cbarg, main entry.

local ts    = require 'cartograph.providers.treesitter'
local atr = require 'cartograph.at'
local store = require 'cartograph.store'
local lint  = require 'cartograph.lint'

-- The parsers live in nvim-treesitter's directory, which a bare `nvim -u NONE` does
-- not have on its runtimepath. THE HELPER ADDS IT, so a test is correct when its spec
-- runs ALONE (CART-1069): 68 tests appended it by hand, and three `forms` tests that
-- did not passed only because an earlier test in the full run had.
local TSDIR = vim.fn.expand('~/.local/share/nvim/lazy/nvim-treesitter')
local function has_parser(lang)
    if vim.fn.isdirectory(TSDIR) == 1 and not vim.o.runtimepath:find(TSDIR, 1, true) then
        vim.opt.rtp:append(TSDIR)
    end
    return pcall(vim.treesitter.get_string_parser, '', lang)
end

test('treesitter: wiretap listener audit reproduces without lua-ls', function ()
    if not has_parser('lua') then skip 'no lua parser' end
    store.ingest(ts.extract(vim.fn.getcwd() .. '/tests/fixtures/listener'))
    local blob = ''
    for _, f in ipairs(lint.run(store, { only = { ['listener-audit'] = true } })) do
        blob = blob .. f.message .. '\n'
    end
    ok(blob:match("subscribe to 'on_tikc'"), 'typo subscribe: ' .. blob)
    ok(blob:match("'on_build' is registered but never subscribed"), 'dead registration')
    ok(blob:match("'on_tick' is subscribed but never unsubscribed"), 'leak')
    ok(blob:match("'on_lazy' is registered inside a function"), 'register after init')
end)

test('treesitter: C project — nodes, calls, includes, df-lite', function ()
    if not has_parser('c') then skip 'no c parser' end
    local data = ts.extract(vim.fn.getcwd() .. '/tests/fixtures/cproj')
    eq('treesitter', data.provider)
    store.ingest(data)

    local byname = {}
    -- a header prototype and the .c definition share a name; the definition
    -- (not the decl) is the one this test means
    for _, n in ipairs(data.nodes) do
        if not byname[n.name] or byname[n.name].decl then byname[n.name] = n end
    end
    ok(byname.helper and byname.helper.kind == 'function', 'helper found')
    ok(byname.main and byname.main.entry, 'main is an entry point')
    -- a dispatch-table reference is a `reg` EDGE from the referencing module.
    -- It used to ALSO flag the node cbarg; that flag conflated this class with
    -- two unrelated ones and fed the same-file tier gate asymmetrically, so the
    -- edge is now the single carrier (see reduce_mentions).
    local dispreg
    for _, e in ipairs(data.edges) do
        if e.kind == 'reg' and byname.dispatched
            and e.to == byname.dispatched.id then dispreg = e end
    end
    ok(dispreg, 'dispatch-table reference registers the fn from its module')
    ok(byname.counter and byname.counter.kind == 'var', 'top-level var')

    -- cross-file call: main -> helper, name-matched (honest ~)
    local ref
    for _, e in ipairs(data.edges) do
        if e.kind == 'ref' and e.to == byname.helper.id then ref = e end
    end
    ok(ref and ref.from == byname.main.id, 'main -> helper ref edge')
    ok(ref.inferred, 'cross-file match is inferred')

    -- include edges through the basename fallback
    ok(#(store.imports_out['main.c'] or {}) == 1
        and store.imports_out['main.c'][1] == 'util.h', 'include edge')

    -- df-lite: helper's statements carry lines and def/use names
    local df = require('cartograph.df').get(byname.helper)
    ok(df and #df.stmts == 2, 'two body statements')
    eq({ 't' }, df.stmts[1].def)
    ok(vim.tbl_contains(df.stmts[1].use, 'counter'), 'use names captured')

    -- use edge: helper reads the module var
    ok(#(store.var_usedby[byname.counter.id] or {}) == 1, 'var use edge')

    -- the only dead function is the genuinely dead one
    local dead = lint.run(store, { only = { ['dead-function'] = true } })
    eq(1, #dead)
    ok(dead[1].message:match('unused_static'), 'only unused_static is dead')
end)

test('c headers: prototypes, macros and types make the interface browsable', function ()
    if not has_parser('c') then skip 'no c parser' end
    local data = ts.extract(vim.fn.getcwd() .. '/tests/fixtures/hdrproj')
    store.ingest(data)
    local hdr = {}
    for _, n in ipairs(data.nodes) do
        if n.file == 'api.h' then hdr[n.name] = n end
    end
    -- the prototype: a function node, marked decl, kept OUT of resolution
    ok(hdr.api_compute and hdr.api_compute.kind == 'function'
        and hdr.api_compute.decl, 'prototype is a decl function node')
    -- a function-like macro IS a callable node; object-like + types are vars
    ok(hdr.API_SQUARE and hdr.API_SQUARE.kind == 'function'
        and hdr.API_SQUARE.macro, 'function-like macro is callable')
    ok(hdr.API_VERSION and hdr.API_VERSION.kind == 'var'
        and hdr.API_VERSION.ctype == 'macro', 'object macro is a const var')
    ok(hdr.point and hdr.point.ctype == 'struct', 'struct type')
    ok(hdr.color and hdr.color.ctype == 'enum', 'enum type')
    ok(hdr.Point and hdr.Point.ctype == 'typedef', 'typedef type')
    -- the prototype does NOT compete: main -> api_compute resolves to the .c
    -- DEFINITION (decl=nil), not the header declaration
    local def, call
    for _, n in ipairs(data.nodes) do
        if n.name == 'api_compute' and n.file == 'api.c' then def = n end
    end
    ok(def and not def.decl, 'the definition is in api.c')
    for _, e in ipairs(data.edges) do
        if e.kind == 'ref' and e.to == def.id then call = e end
    end
    ok(call, 'a call resolves to the definition, not the prototype')
    ok(hdr.api_compute.id ~= def.id, 'decl and def are distinct nodes')
    -- the fn-like macro is a real call target: API_SQUARE(n) links to it
    local mref
    for _, e in ipairs(data.edges) do
        if e.kind == 'ref' and e.to == hdr.API_SQUARE.id then mref = e end
    end
    ok(mref, 'API_SQUARE(n) resolves to the macro')
    -- includes make the file's dependencies navigable. Both forms resolve:
    -- "api.h" (quoted) and <util.h> (a project header reached via -I). The
    -- external <stdlib.h> has no project file, so it stays an unlinked leaf.
    local out = {}
    for _, e in ipairs(data.edges) do
        if e.kind == 'import' and e.from == 'api.c' then out[e.to] = true end
    end
    ok(out['api.h'], 'quoted #include "api.h" is an import edge')
    ok(out['util.h'], 'angle-bracket #include <util.h> resolves to the project header')
    ok(not out['stdlib.h'], 'external <stdlib.h> resolves to nothing (no edge)')
end)

test('treesitter: lua blocks, litdata and require edges', function ()
    if not has_parser('lua') then skip 'no lua parser' end
    local data = ts.extract(vim.fn.getcwd() .. '/tests/fixtures/blocks')
    store.ingest(data)
    local blocks, vars, lit = 0, 0, nil
    for _, n in ipairs(data.nodes) do
        if n.kind == 'region' then blocks = blocks + 1 end
        if n.kind == 'var' then
            vars = vars + 1
            if type(n.data) == 'table' then lit = n end
        end
    end
    ok(blocks >= 1, 'blocks emitted')
    ok(vars >= 3, 'vars emitted (' .. vars .. ')')
    -- regions are BOUNDED runs: a run flushes at every function def, so no
    -- block may span across one. (A node-identity bug once merged every file
    -- into one giant region, which read as isolated statements when browsed.)
    local blks, fns = {}, {}
    for _, n in ipairs(data.nodes) do
        if n.kind == 'region' then blks[#blks + 1] = n
        elseif n.kind == 'function' then fns[#fns + 1] = n end
    end
    ok(#blks >= 3, 'the interleaved fixture yields several blocks (' .. #blks .. ')')
    for _, b in ipairs(blks) do
        for _, f in ipairs(fns) do
            ok(not (atr.sl(b.range) <= atr.sl(f.range)
                and atr.el(b.range) >= atr.el(f.range)),
                ('block L%d-%d must not swallow fn %s L%d'):format(
                    atr.sl(b.range) + 1, atr.el(b.range) + 1, f.name,
                    atr.sl(f.range) + 1))
        end
    end
end)

test('cache: a warm graph is per-item identical to the extract it cached', function ()
    if not has_parser('lua') then skip 'no lua parser' end
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    local function put(f, t)
        local fd = assert(io.open(root .. '/' .. f, 'w')); fd:write(t); fd:close()
    end
    put('a.lua', 'local config = { x = 1 }\nlocal function apply()\n'
        .. '    return config.x\nend\nreturn { apply = apply, config = config }\n')
    put('b.lua', 'local m = require "a"\nlocal function go()\n'
        .. '    return m.apply()\nend\nreturn { go = go }\n')
    local cache = require 'cartograph.cache'
    local gd = require 'cartograph.graphdiff'
    cache.wipe(root)
    local data = ts.extract(root)
    cache.save(data)
    local back = cache.load(root)
    ok(back, 'cache loads')
    -- the instrument invariant: count parity can hide compensating errors;
    -- per-item diff cannot. This is what a version-bump miss would break —
    -- a cached graph must be indistinguishable from a fresh extract.
    ok(gd.empty(gd.diff(data, back)), 'per-item identical after round-trip')
    cache.wipe(root)
    vim.fn.delete(root, 'rf')
end)

test('id pass: lexical-first — bound mentions do not name-match globals', function ()
    if not has_parser('lua') then skip 'no lua parser' end
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    local function put(f, t)
        local fd = assert(io.open(root .. '/' .. f, 'w')); fd:write(t); fd:close()
    end
    put('a.lua', table.concat({
        'local config = { x = 1 }',
        'local function apply()',
        '    return config.x', -- module-bound: the SAME-FILE use edge stays
        'end',
        'local function helper()',
        '    return 1',
        'end',
        'return { apply = apply, helper = helper, config = config }',
    }, '\n'))
    put('b.lua', table.concat({
        'local function work()',
        '    local config = { y = 2 }',
        '    return config.y', -- inner-bound: NOT a.lua\'s config
        'end',
        'local function take(helper)',
        '    return helper', -- param-bound: NOT a.lua\'s helper
        'end',
        'local function free()',
        '    return helper', -- FREE: still name-matches a.lua\'s unique fn
        'end',
        'return { work = work, take = take, free = free }',
    }, '\n'))
    local data = ts.extract(root)
    local byname = {}
    for _, n in ipairs(data.nodes) do byname[n.name] = n end
    local function edge(kind, fromname, toname)
        for _, e in ipairs(data.edges) do
            if e.kind == kind and byname[fromname] and byname[toname]
                and e.from == byname[fromname].id and e.to == byname[toname].id then
                return e
            end
        end
    end
    ok(edge('use', 'apply', 'config'), 'module-bound mention keeps its use edge')
    ok(not edge('use', 'work', 'config'), 'inner local must not use-match a module var')
    ok(not edge('ref', 'take', 'helper'), 'a param must not ref-match a unique fn')
    ok(edge('ref', 'free', 'helper'), 'a free mention still name-matches')
    vim.fn.delete(root, 'rf')
end)

test('forms: one level of nested statements / forms, on demand', function ()
    if not has_parser('lua') then skip 'no lua parser' end
    local ts = require 'cartograph.providers.treesitter'
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    local function put(f, t)
        local fd = assert(io.open(root .. '/' .. f, 'w')); fd:write(t); fd:close()
    end
    -- lua: the if_statement's then/else bodies are its sub-forms (position mode)
    put('m.lua', 'function f(x)\n  if x then\n    g(x)\n    h(x)\n  else\n    k()\n  end\nend\n')
    local subs = ts.forms(root .. '/m.lua', 1) -- row 1 (0-based) = the `if`
    local texts = {}
    for _, s in ipairs(subs) do texts[#texts + 1] = s.text end
    eq({ 'g(x)', 'h(x)', 'k()' }, texts)
    ok(not subs[1].branch, 'a bare call is a leaf, not a branch')

    -- a nested if is itself a branch (descendable again)
    put('n.lua', 'function f(x)\n  if x then\n    if y then\n      g()\n    end\n  end\nend\n')
    local s2 = ts.forms(root .. '/n.lua', 1)
    eq(1, #s2)
    ok(s2[1].branch, 'the nested if is a branch')
    eq({ 'g()' }, (function () local t = {}
        for _, s in ipairs(ts.forms(root .. '/n.lua', s2[1].sr, s2[1].sc, s2[1].er, s2[1].ec)) do
            t[#t + 1] = s.text end return t end)())

    if has_parser('scheme') then
        -- scheme: a define's body is its forms (minus the signature list);
        -- a call form's arguments that are themselves lists are sub-forms
        -- NB this branch only runs when an earlier spec put the parser dir on
        -- the rtp (scope_spec does); it was dormant until then, hiding an
        -- out-of-bounds range here (3,20 — past the define's true end 3,13),
        -- which made exact-node mode resolve to the program root
        put('a.scm', '(define (f x)\n  (when (> x 0)\n    (bar x)\n    (baz x)))\n')
        local def = ts.forms(root .. '/a.scm', 0, 0, 3, 13) -- exact: the define
        eq(1, #def)                       -- just the (when ...) body form
        ok(def[1].branch, 'the when-form is descendable')
        local body = ts.forms(root .. '/a.scm', def[1].sr, def[1].sc, def[1].er, def[1].ec)
        local names = {}
        for _, s in ipairs(body) do names[#names + 1] = s.text end
        eq({ '(> x 0)', '(bar x)', '(baz x)' }, names)
    end
    vim.fn.delete(root, 'rf')
end)

-- REPORTED FROM THE BROWSER (mantis, core/authentication_api.php): the rows of a
-- scheme's QUOTE SIGILS are punctuation, not levels (CART-0461). 575 of its 584
-- trapped forms sat behind quasisyntax, quasiquote or syntax -- guile's macro
-- TEMPLATES, i.e. code being built -- and the last 9 behind a plain `'`, which is
-- DATA. Both open: a collection literal is structure, and the browser draws
-- structure. USER DIRECTION, and it settles the question the ticket asked: support
-- descendable data, including collection literals, in every language.
--   ★ AND THE UNQUOTES COME IN TWO FAMILIES. `,`/`,@` in a quasiquote are
--   unquote/unquote_splicing; `#,`/`#,@` in a QUASISYNTAX are unsyntax/
--   unsyntax_splicing, separate node types. The first pair alone left 178 of the 546,
--   and navcensus named the other two in one run -- the fix's own gap, found by the
--   tool the fix came from.
test('forms: scheme sees through a quote sigil, and a literal is descendable', function ()
    if not has_parser('scheme') then skip 'no scheme parser' end
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    local src = table.concat({
        '(define-syntax my-cond',
        '  (syntax-rules ()',
        "    ((_ a b) #`(begin #,@(fold f '() a) b))))",
        "(define roman '((1000 #\\M) (500 #\\D)))",
        '(define v #(1 2 (3 4)))',
        '(define (g x) `(lambda ,x (h ,x)))',
    }, '\n') .. '\n'
    local fd = assert(io.open(root .. '/a.scm', 'w')); fd:write(src); fd:close()
    local function forms(row)
        local out = {}
        for _, f in ipairs(ts.forms(root .. '/a.scm', row)) do out[#out + 1] = f.text end
        return out
    end
    -- a define-syntax keeps its transformer: the first list is only a SIGNATURE when
    -- it sits immediately after the head, and here the head is followed by a NAME
    eq({ "(syntax-rules () ((_ a b) #`(begin #,@(fold f '() a) b)))" }, forms(0))
    eq({ '((1000 #\\M) (500 #\\D))' }, forms(3))   -- quoted DATA, descendable
    eq({ '#(1 2 (3 4))' }, forms(4))                -- a vector keeps its own row
    eq({ '(lambda ,x (h ,x))' }, forms(5))          -- quasiquoted code
    -- ...while a real signature is still dropped: `(g x)` is not a body form
    local g = forms(5)
    ok(not vim.tbl_contains(g, '(g x)'), 'the signature list is not a form')
    -- one level down, the unsyntax splice inside the template is reachable
    local tmpl = ts.forms(root .. '/a.scm', 0)[1]
    local clauses = ts.forms(root .. '/a.scm', tmpl.sr, tmpl.sc, tmpl.er, tmpl.ec)
    ok(#clauses >= 2, 'the syntax-rules clauses are forms: ' .. #clauses)
end)

-- python dropped every EXCEPT HANDLER (CART-0460), and only that. Its `else_clause`
-- and `finally_clause` were already in the clause set under names it happens to
-- SHARE with other grammars, so a try statement showed its body, its else and its
-- finally, and silently lost the handlers between them — the one and only python
-- cause in the census. `except*` (PEP 654) is a different node again, probed rather
-- than assumed: `except_group_clause`.
test('forms: a python try shows its handlers, not just its else and finally', function ()
    if not has_parser('python') then skip 'no python parser' end
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    local function put(f, t)
        local fd = assert(io.open(root .. '/' .. f, 'w')); fd:write(t); fd:close()
    end
    put('a.py', table.concat({
        'def f(x):',
        '    try:',
        '        a()',
        '    except ValueError as e:',
        '        c()',
        '        d()',
        '    except Exception:',
        '        e2()',
        '    else:',
        '        g()',
        '    finally:',
        '        h()',
    }, '\n') .. '\n')
    local got = {}
    for _, f in ipairs(ts.forms(root .. '/a.py', 1)) do got[#got + 1] = f.text end
    eq({ 'a()', 'c()', 'd()', 'e2()', 'g()', 'h()' }, got)

    put('g.py', 'def f(x):\n    try:\n        a()\n    except* ValueError:\n        b()\n        c()\n')
    local grp = {}
    for _, f in ipairs(ts.forms(root .. '/g.py', 1)) do grp[#grp + 1] = f.text end
    eq({ 'a()', 'b()', 'c()' }, grp)
end)

-- java had FOUR bodies nobody had ever named (CART-0459). `class_body` was in the
-- block set from the start, so a METHOD worked and everything shaped like one did
-- not: a CONSTRUCTOR's statements were 79 traps in 40 files of elasticsearch, the
-- largest single java cause in the whole census, and an enum's or interface's or
-- annotation type's members had no route in either. The static initializer beside
-- them worked all along, because its body happens to be a plain `block` — which is
-- exactly why nobody noticed.
test('forms: java constructor, enum, interface and annotation bodies open', function ()
    if not has_parser('java') then skip 'no java parser' end
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    local src = table.concat({
        'class A {',
        '  static int s;',
        '  static { s = 1; g(); }',
        '  A(int x) { this.x = x; p(); }',
        '  enum E { X, Y; void m(){ a(); b(); } }',
        '  interface I { int f(); default int g(){ return 1; } }',
        '  @interface Ann { String v(); }',
        '}',
    }, '\n') .. '\n'
    local fd = assert(io.open(root .. '/A.java', 'w')); fd:write(src); fd:close()
    local function forms(row)
        local out = {}
        for _, f in ipairs(ts.forms(root .. '/A.java', row)) do
            out[#out + 1] = f.text:gsub('%s+$', '')
        end
        return out
    end
    eq({ 's = 1;', 'g();' }, forms(2))                 -- the one that always worked
    eq({ 'this.x = x;', 'p();' }, forms(3))            -- constructor_body
    -- an enum: its constants AND its methods, in one list. enum_body_declarations is
    -- SPLICED rather than given a row of its own — it is pure grammar, and a row for
    -- it would read as a second copy of the method under it.
    eq({ 'X', 'Y', 'void m(){ a(); b(); }' }, forms(4))
    eq({ 'int f();', 'default int g(){ return 1; }' }, forms(5))
    eq({ 'String v();' }, forms(6))                    -- annotation_type_body
end)

-- rust's ENUM had no route in (CART-0464): its variants sit in an `enum_variant_list`, a body spelling no table knew —
-- the same shape java's enum_body was (CART-0459). navcensus, ripgrep/crates: `enum_item ! enum_variant_list` 14
-- traps, and a struct-like variant's fields (`field_declaration_list > field_declaration`) were trapped behind it.
test('forms: a rust enum opens to its variants', function ()
    if not has_parser('rust') then skip 'no rust parser' end
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    local src = 'enum E {\n    A,\n    B(u8),\n    C { x: u8 },\n}\n'
    local fd = assert(io.open(root .. '/e.rs', 'w')); fd:write(src); fd:close()
    local out = {}
    for _, f in ipairs(ts.forms(root .. '/e.rs', 0)) do out[#out + 1] = f.text:gsub('%s+$', '') end
    vim.fn.delete(root, 'rf')
    eq({ 'A', 'B(u8)', 'C { x: u8 }' }, out)
end)

-- ONE NODE-TYPE NAME, TWO SHAPES (CART-0466): zig's `enum_declaration` holds its members as direct children, java's
-- holds modifiers + a name + an enum_body. The browser's block set is global, so opening it for zig fabricated rows in
-- java, and leaving it out cost zig 2014 traps. The zig spec declares it as ITS descent block; java is untouched (the
-- java enum case above still opens through enum_body, constants and methods, with no `E` row).
test('forms: a zig enum opens to its members, through the spec\'s own descent block', function ()
    if not has_parser('zig') then skip 'no zig parser' end
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    local fd = assert(io.open(root .. '/e.zig', 'w'))
    fd:write('const Color = enum {\n    red,\n    green,\n    blue,\n};\n'); fd:close()
    local out = {}
    for _, f in ipairs(ts.forms(root .. '/e.zig', 0)) do out[#out + 1] = f.text:gsub('%s+$', '') end
    vim.fn.delete(root, 'rf')
    eq({ 'red', 'green', 'blue' }, out)
end)

-- zig was the worst language in the navigation census — 9491 trapped statements in
-- 40 files of ~/git/zig/src, 33 causes (CART-0463) — and the reason is grammatical:
-- it wraps a body TWICE (`if_statement > block_expression > block`), hangs a label
-- beside the thing it labels (`outer: for`, and an `else { }` parses as a
-- labeled_statement with no label at all), and names a container declaration as the
-- VALUE of a variable declaration (`const S = struct { ... }`). None of those shapes
-- were in any table, so all six subjects below descended into NOTHING.
test('forms: zig bodies, labels and container declarations open', function ()
    if not has_parser('zig') then skip 'no zig parser' end
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    local src = table.concat({
        'fn f(x: u8) void {',
        '    if (x == 1) { a(); b(); }',
        '    else { c(); }',
        '    outer: for (0..x) |i| { d(i); e(i); }',
        '    blk: while (x > 0) { g(); h(); }',
        '}',
        'const S = struct {',
        '    a: u8,',
        '    fn m(self: S) void { p(); q(); }',
        '};',
        'const U = union { x: u8, y: u16 };',
        'const T = blk: { const t = 1; break :blk t; };',
    }, '\n') .. '\n'
    local fd = assert(io.open(root .. '/a.zig', 'w')); fd:write(src); fd:close()
    local function forms(row)
        local out = {}
        for _, f in ipairs(ts.forms(root .. '/a.zig', row)) do
            out[#out + 1] = f.text:gsub('%s+$', '')
        end
        return out
    end
    -- both branches, flat, as every other language reads an if/else
    eq({ 'a();', 'b();', 'c();' }, forms(1))
    -- a LABELLED loop: the label is not a statement and does not add a level
    eq({ 'd(i);', 'e(i);' }, forms(3))
    eq({ 'g();', 'h();' }, forms(4))
    -- a container declaration's MEMBERS, and a method is descendable further
    local members = ts.forms(root .. '/a.zig', 6)
    eq(2, #members)
    eq('a: u8', members[1].text)
    ok(members[2].branch, 'a method in a struct is a branch')
    eq({ 'x: u8', 'y: u16' }, forms(10))
    -- a labeled BLOCK as a value: `const T = blk: { ... }`
    eq({ 'const t = 1;', 'break :blk t;' }, forms(11))

    -- NOT FIXED, and deliberately not pinned: an expression-form control node is
    -- still never openable, so `const y = switch (x) { ... }` and even a STATEMENT
    -- whose body is one (`while (it.next()) |v| switch (v) { ... }`, `else |err|
    -- switch (err) { ... }`) descend into nothing. That is CART-0462, and it is what
    -- zig's remaining 6414 traps are: the census went 16778 -> 6414 here while its
    -- three top causes vanished.
end)

-- THE NODE ITSELF (CART-0457). Every rule in child_forms reads a node's CHILDREN,
-- so a block or a transparent wrapper HANDED IN as the subject was a dead end —
-- one family, found as one by the navigation census, three symptoms:
--   ruby   a `do |x| ... end` body rendered as ONE leaf row (plus a `|x|` row)
--   c/cpp  a bare `{ }` scope block, and every braceless `if (x) a();` body
--   rust   the whole if/for/while family (an if_expression under an
--          expression_statement, seen through to nothing)
-- Census delta on the fix: ruby 180 -> 76, rust 528 -> 38, cpp 49 -> 14, java
-- 101 -> 95, and lua stayed 0.
test('forms: a block or a wrapper handed in as the subject opens', function ()
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    local function put(f, t)
        local fd = assert(io.open(root .. '/' .. f, 'w')); fd:write(t); fd:close()
    end
    -- (lang, file, source, row of the subject, expected forms)
    local langs = {
        -- a ruby block: the body opens, and the PARAMETERS are not a statement
        { 'ruby', 'a.rb', 'def f(xs)\n  xs.each do |x|\n    a(x)\n    b(x)\n  end\nend\n',
          1, { 'a(x)', 'b(x)' } },
        -- a bare scope block is a subject in its own right
        { 'cpp', 'a.cpp', 'void f(int x){\n  {\n    int y = 1;\n    g(y);\n  }\n}\n',
          1, { 'int y = 1;', 'g(y);' } },
        -- rust: `for` is an expression under an expression_statement
        { 'rust', 'a.rs', 'fn f(x: i32){\n  for i in 0..x {\n    a(i);\n    b(i);\n  }\n}\n',
          1, { 'a(i);', 'b(i);' } },
        -- a braceless body is the statement, not something to look past
        { 'c', 'b.c', 'void f(int x){\n  if(x) a();\n}\n', 1, { 'a();' } },
    }
    local ran = 0
    for _, l in ipairs(langs) do
        local lang, file, src, row, want = l[1], l[2], l[3], l[4], l[5]
        if has_parser(lang) then
            ran = ran + 1
            put(file, src)
            local got = {}
            for _, f in ipairs(ts.forms(root .. '/' .. file, row)) do
                got[#got + 1] = f.text:gsub('%s+$', '')
            end
            eq(want, got)
        end
    end
    ok(ran >= 3, 'at least three grammars exercised, not a lua-only fence')

    -- NEGATIVE CONTROL. Seeing through a wrapper must not dissolve an ordinary
    -- call statement: `foo()` alone has no sub-forms, and the answer is an honest
    -- EMPTY, not the call listed as its own child (which would make every leaf
    -- look descendable and every descent one row deep forever).
    if has_parser('lua') then
        put('c.lua', 'local function f()\n  g(1)\nend\n')
        eq(0, #ts.forms(root .. '/c.lua', 1))
    end
end)

-- `else if` WRITTEN AS TWO WORDS lost its whole body, in every language that
-- admits the spelling (CART-0458, found by tools/navcensus.lua). The nested
-- if matched no entry in child_forms's tables, so the scan dropped it. Before the
-- fix, the forms of the chain below — measured, and this is the RED condition:
--   php / js / c / cpp / java / go / ruby   `a` only, the else-if AND else lost
--   php `elseif` / odin `else if`           `a | d`, the middle branch lost
--   lua `elseif` / python `elif`            already right — the pins that must not move
-- The grammars disagree about WHERE the nested if hangs (php/js/c/cpp under an
-- else_clause, java/go as the outer if's own child) and agree that it is spelled
-- the same as its host, so the rule is "see through a child of the host's own
-- type" and needs no name list. Two names WERE missing though: php and odin spell
-- the `elseif` keyword `else_if_clause` (the table held `elseif_clause`, one
-- underscore away) and ruby spells it `elsif`.
test('forms: an `else if` written as two words keeps its body', function ()
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    local function put(f, t)
        local fd = assert(io.open(root .. '/' .. f, 'w')); fd:write(t); fd:close()
    end
    -- (lang, file, source, the if's 0-based row, expected forms)
    local FLAT = { 'a', 'b', 'bb', 'd' }
    local langs = {
        { 'php', 'a.php', '<?php\nfunction f($x){\n  if($x==1){ a(); }\n  else if($x==2){ b(); bb(); }\n  else { d(); }\n}\n', 2, FLAT },
        { 'php', 'k.php', '<?php\nfunction f($x){\n  if($x==1){ a(); }\n  elseif($x==2){ b(); bb(); }\n  else { d(); }\n}\n', 2, FLAT },
        { 'javascript', 'a.js', 'function f(x){\n  if(x==1){ a(); }\n  else if(x==2){ b(); bb(); }\n  else { d(); }\n}\n', 1, FLAT },
        { 'c', 'a.c', 'void f(int x){\n  if(x==1){ a(); }\n  else if(x==2){ b(); bb(); }\n  else { d(); }\n}\n', 1, FLAT },
        { 'cpp', 'a.cpp', 'void f(int x){\n  if(x==1){ a(); }\n  else if(x==2){ b(); bb(); }\n  else { d(); }\n}\n', 1, FLAT },
        { 'java', 'A.java', 'class A { void f(int x){\n  if(x==1){ a(); }\n  else if(x==2){ b(); bb(); }\n  else { d(); }\n} }\n', 1, FLAT },
        { 'go', 'a.go', 'package p\nfunc f(x int){\n  if x==1 { a() } else if x==2 { b(); bb() } else { d() }\n}\n', 2, FLAT },
        { 'odin', 'a.odin', 'f :: proc(x: int) {\n  if x==1 { a() } else if x==2 { b(); bb() } else { d() }\n}\n', 1, FLAT },
        { 'lua', 'a.lua', 'local function f(x)\n  if x==1 then a()\n  elseif x==2 then b() bb()\n  else d() end\nend\n', 1, FLAT },
        { 'python', 'a.py', 'def f(x):\n    if x==1:\n        a()\n    elif x==2:\n        b()\n        bb()\n    else:\n        d()\n', 1, FLAT },
        -- ruby's bare `else` is an ARM (it is the same keyword as a case/when
        -- else, and SUBSTMT_CASES is checked first), so it stays ONE row you
        -- descend into rather than being flattened. The elsif is still opened.
        { 'ruby', 'a.rb', 'def f(x)\n  if x==1\n    a\n  elsif x==2\n    b\n    bb\n  else\n    d\n  end\nend\n', 1,
          { 'a', 'b', 'bb', 'else d' } },
        -- rust is DELIBERATELY absent: its `if` is an if_expression under an
        -- expression_statement, and child_forms sees THROUGH a transparent node
        -- it is handed rather than opening it, so a rust if has no forms at all
        -- and this rule cannot be observed there. That is CART-0457, a different
        -- bug, and navcensus keeps reporting it.
    }
    local ran = 0
    for _, l in ipairs(langs) do
        local lang, file, src, row, want = l[1], l[2], l[3], l[4], l[5]
        if has_parser(lang) then
            ran = ran + 1
            put(file, src)
            local got = {}
            for _, f in ipairs(ts.forms(root .. '/' .. file, row)) do
                got[#got + 1] = f.text:gsub('[;()]', ''):gsub('%s+$', '')
            end
            eq(want, got)
        end
    end
    ok(ran >= 3, 'at least three grammars exercised, not a lua-only fence')

    -- NEGATIVE CONTROL: the rule must not leak into ordinary nesting. A nested if
    -- inside a BLOCK is a child of the block, not of the if, so it stays ONE
    -- descendable row — flattening it would erase the branch the reader is looking
    -- for and make every deep function one long list.
    if has_parser('c') then
        put('n.c', 'void f(int x){\n  if(x==1){ if(x==2){ a(); } }\n}\n')
        local nested = ts.forms(root .. '/n.c', 1)
        eq(1, #nested)
        ok(nested[1].branch, 'a nested if is a branch, not its statements')
        put('m.c', 'void f(int x){\n  if(x==1){ a(); }\n  else { if(x==2){ b(); } }\n}\n')
        local braced = ts.forms(root .. '/m.c', 1)
        eq(2, #braced)   -- `a();` and the whole inner if — the else is seen through,
        ok(braced[2].branch, 'but its braced if is still one row')
    end
end)

-- switch could not be entered — the fn lens rolls a switch up into one statement
-- row, and descending it asked forms() for the arms and got NOTHING. The
-- complaint was PHP; the hole was POLYGLOT. Before the fix these are the counts,
-- and they are the RED condition of this spec:
--   php / java / go / odin / rust / ruby   the switch had NO forms at all
--   c / cpp / js / zig                     arms listed, every one a DEAD LEAF
--   python                                 worked (its arms hide behind a block)
-- so python is the pin that the fix must not move, and lua's if/else below is
-- the control that the clause rules do not leak into ordinary branches.
-- ts.child_forms is the descent STEP, exported for tools/navcensus.lua (CART-0456) —
-- the census that finds what the browser cannot descend into. It walks THIS function
-- rather than a copy, because ctrlcensus exists to record what a second copy of the
-- answer costs. Two properties the census leans on, pinned here so the export cannot
-- drift into something that only looks like the browser's descent:
--   * a ROOT (no parent) answers the file's top-level statements. The browser never
--     asks — it enters at a fn or region row — so nothing else would catch a
--     regression here, and the census reads an empty answer as a clean corpus.
--   * a FUNCTION node answers its BODY's statements. That is the census's seed, and
--     the reason it is a seed: jquery reported 0 traps in 115 files when the walk
--     started at the root alone, because every file is one IIFE.
test('child_forms: the root answers a file, a function answers its body', function ()
    if not has_parser('lua') then skip 'no lua parser' end
    local src = 'local a = 1\nlocal function f(x)\n  local b = 2\n  return b\nend\nf(a)\n'
    local root = vim.treesitter.get_string_parser(src, 'lua'):parse()[1]:root()
    local top = ts.child_forms(root, 'lua')
    eq(3, #top)                              -- local a, the function, the call
    local fn
    for _, n in ipairs(top) do
        -- ANCHORED, not `match('function')`: `f(a)` is a `function_call`, so the loose
        -- pattern took the call as the function and the spec failed on an empty body —
        -- a spec failing for an unrelated reason, which is at least the safe direction.
        if n:type() == 'function_declaration' then fn = n end
    end
    ok(fn, 'a function is one of the top-level forms')
    local body = {}
    for _, n in ipairs(ts.child_forms(fn, 'lua')) do body[#body + 1] = n:type() end
    eq({ 'variable_declaration', 'return_statement' }, body)

    -- lisp needs no root special case: its child-list rule already answers for the root
    if has_parser('scheme') then
        local lroot = vim.treesitter.get_string_parser(
            '(define (f x) (+ x 1))\n(display (f 2))\n', 'scheme'):parse()[1]:root()
        eq(2, #ts.child_forms(lroot, 'scheme'))
    end
end)

test('forms: a switch arm is a form, and its statements are one level in', function ()
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    local function put(f, t)
        local fd = assert(io.open(root .. '/' .. f, 'w')); fd:write(t); fd:close()
    end
    -- (file, source, the switch's 0-based row)
    local langs = {
        { 'php', 'a.php', '<?php\nfunction f($x){\n  switch($x){\n    case 1:\n      g();\n      gg();\n    default:\n      h();\n  }\n}\n', 2 },
        { 'c', 'a.c', 'void f(int x){\n  switch(x){\n    case 1:\n      g();\n      gg();\n    default:\n      h();\n  }\n}\n', 1 },
        { 'java', 'A.java', 'class A {\n  void f(int x){\n    switch(x){\n      case 1:\n        g();\n        gg();\n      default:\n        h();\n    }\n  }\n}\n', 2 },
        { 'javascript', 'a.js', 'function f(x){\n  switch(x){\n    case 1:\n      g();\n      gg();\n    default:\n      h();\n  }\n}\n', 1 },
        { 'go', 'a.go', 'package p\nfunc f(x int){\n  switch x {\n  case 1:\n    g()\n    gg()\n  default:\n    h()\n  }\n}\n', 2 },
        { 'rust', 'a.rs', 'fn f(x: i32){\n  match x {\n    1 => { g(); gg(); }\n    _ => { h(); }\n  }\n}\n', 1 },
        { 'ruby', 'a.rb', 'def f(x)\n  case x\n  when 1\n    g\n    gg\n  else\n    h\n  end\nend\n', 1 },
        { 'python', 'a.py', 'def f(x):\n    match x:\n        case 1:\n            g()\n            gg()\n        case _:\n            h()\n', 1 },
        { 'zig', 'a.zig', 'fn f(x: u8) void {\n  switch (x) {\n    1 => { g(); gg(); },\n    else => { h(); },\n  }\n}\n', 1 },
        { 'odin', 'a.odin', 'f :: proc(x: int) {\n  switch x {\n  case 1:\n    g()\n    gg()\n  case:\n    h()\n  }\n}\n', 1 },
    }
    local ran = 0
    for _, l in ipairs(langs) do
        local lang, file, src, row = l[1], l[2], l[3], l[4]
        if has_parser(lang) then
            ran = ran + 1
            put(file, src)
            local arms = ts.forms(root .. '/' .. file, row)
            eq(2, #arms)                                  -- the two arms, not their statements
            ok(arms[1].branch, lang .. ': an arm is descendable')
            local body = {}
            for _, g in ipairs(ts.forms(root .. '/' .. file,
                arms[1].sr, arms[1].sc, arms[1].er, arms[1].ec)) do
                body[#body + 1] = g.text:gsub('[;()]', ''):gsub('%s+$', '')
            end
            -- the LABEL is not one of them: `case 1:` yields g and gg, never `1`
            eq({ 'g', 'gg' }, body)
        end
    end
    ok(ran >= 3, 'at least three grammars exercised, not a lua-only fence')

    -- a fall-through arm with no statements of its own is a LEAF, honestly
    -- empty — the shape that must not be fabricated into a branch
    if has_parser('php') then
        put('b.php', '<?php\nfunction f($x){\n  switch($x){\n    case 1:\n    case 2:\n      g();\n  }\n}\n')
        local arms = ts.forms(root .. '/b.php', 2)
        eq(2, #arms)
        ok(not arms[1].branch, 'an empty fall-through case is a leaf')
        ok(arms[2].branch, 'the arm that carries the body is the branch')
    end

    -- CONTROL: an ordinary if/else is untouched by the clause rules — its
    -- bodies stay flattened, and the condition is NOT a form
    if has_parser('lua') then
        put('c.lua', 'local function f(x)\n  if x then\n    g()\n    gg()\n  else\n    h()\n  end\nend\n')
        local t = {}
        for _, s2 in ipairs(ts.forms(root .. '/c.lua', 1)) do t[#t + 1] = s2.text end
        eq({ 'g()', 'gg()', 'h()' }, t)
    end
    vim.fn.delete(root, 'rf')
end)

test('treesitter: haskell — equations merge, where stays interior, imports', function ()
    -- the parser lives in nvim-treesitter's dir; tests run with bare rtp
    if not pcall(vim.treesitter.get_string_parser, '', 'haskell') then
        skip 'no haskell parser'
    end
    local data = ts.extract(vim.fn.getcwd() .. '/tests/fixtures/hsproj')
    store.ingest(data)
    local byname, count = {}, {}
    for _, n in ipairs(data.nodes) do
        if n.kind == 'function' then
            byname[n.name] = n
            count[n.name] = (count[n.name] or 0) + 1
        end
    end
    -- two equations, ONE node spanning both
    eq(1, count.double)
    ok(atr.el(byname.double.range) > atr.sl(byname.double.range),
        'range extends over the second equation')
    -- the where-bind `go` is interior, not a node
    ok(not byname.go, 'where binds are not top-level nodes')
    -- but it IS a df row of run
    ok(require('cartograph.df').count(byname.run) == 2, 'match + where bind rows')
    ok(byname.main.entry, 'main is an entry point')
    -- cross-file call through the where clause: run -> double (~)
    local hit
    for _, e in ipairs(data.edges) do
        if e.kind == 'ref' and e.from == byname.run.id and e.to == byname.double.id then
            hit = e
        end
    end
    ok(hit and hit.inferred, 'run -> double, name-matched')
    eq({ 'Util.hs' }, store.imports_out['Main.hs'])
end)

test('treesitter: cpp — methods, qualified calls, includes', function ()
    if not pcall(vim.treesitter.get_string_parser, '', 'cpp') then
        skip 'no cpp parser'
    end
    local data = ts.extract(vim.fn.getcwd() .. '/tests/fixtures/cppproj')
    store.ingest(data)
    local byname = {}
    for _, n in ipairs(data.nodes) do byname[n.name] = n end
    ok(byname['Engine::go'] and byname['Engine::go'].kind == 'method', 'qualified method')
    ok(byname['Engine::frames'] and byname['Engine::frames'].kind == 'method',
        'inline class method, class-qualified')
    ok(byname.run and byname.run.kind == 'function', 'plain namespace fn')
    ok(byname.main and byname.main.entry, 'main entry')
    -- Engine::go calls run (same file, exact) and frames
    local hits = {}
    for _, e in ipairs(data.edges) do
        if e.kind == 'ref' and e.from == byname['Engine::go'].id then
            hits[store.node(e.to).name] = true
        end
    end
    ok(hits.run, 'go -> run')
    eq({ 'engine.hpp' }, store.imports_out['engine.cpp'])
    local dead = lint.run(store, { only = { ['dead-function'] = true } })
    eq(1, #dead)
    ok(dead[1].message:match('helper_unused'), 'only the unused static is dead')
end)

test('treesitter: scheme — defines, named-let interior, use-modules', function ()
    if not pcall(vim.treesitter.get_string_parser, '', 'scheme') then
        skip 'no scheme parser'
    end
    local data = ts.extract(vim.fn.getcwd() .. '/tests/fixtures/scmproj')
    store.ingest(data)
    local byname = {}
    for _, n in ipairs(data.nodes) do byname[n.name] = n end
    ok(byname.run and byname.run.kind == 'function', 'define fn')
    ok(byname.step and byname.step.kind == 'function', 'define fn (util)')
    ok(byname.limit and byname.limit.kind == 'var' and byname.limit.data == nil
        or byname.limit, 'scalar define present')
    ok(not byname.loop, 'named-let loop is not a node')
    -- run -> step across modules (name-matched)
    local hit
    for _, e in ipairs(data.edges) do
        if e.kind == 'ref' and e.from == byname.run.id and e.to == byname.step.id then
            hit = e
        end
    end
    ok(hit and hit.inferred, 'run -> step')
    -- the define/lambda SIGNATURE `(run n)` / `(step x)` is not a call: a fn
    -- must not become its own (bogus) caller, and no self-edge is emitted
    for _, c in ipairs(data.calls) do
        ok(not (c.callee == 'run' and c.fn == byname.run.id),
            'run does not call itself via its signature')
        ok(not (c.callee == 'step' and c.fn == byname.step.id),
            'step does not call itself via its signature')
    end
    for _, e in ipairs(data.edges) do
        ok(not (e.kind == 'ref' and e.self and e.from == byname.run.id),
            'no bogus self-edge from the signature')
    end
    -- `run`'s one caller is the top-level `(display (run 5))`, owned by the REGION
    -- rather than by a function. This asserted 0 until v107: that load-time call was
    -- resolved and then dropped for want of an enclosing fn, so the check three lines
    -- below flagged it AS a load-time call while this line claimed nothing called
    -- `run` at all. The intent — no FUNCTION caller — is what is checked now.
    local runcallers = store.usedby[byname.run.id] or {}
    eq(1, #runcallers)
    eq('region', (store.node(runcallers[1]) or {}).kind) -- usedby holds bare ids
    eq(1, #(store.usedby[byname.step.id] or {}))   -- exactly run
    eq({ 'demo/util.scm' }, store.imports_out['demo/main.scm'])
    -- the top-level (display (run 5)) is a load-time call
    local top
    for _, c in ipairs(data.calls) do
        if c.callee == 'run' and c.top then top = c end
    end
    ok(top, 'load-time call flagged')
end)

test('clangd: resolution oracle proves the C fixture edges', function ()
    if not has_parser('c') then skip 'no c parser' end
    local cd = require 'cartograph.providers.clangd'
    local data = require('cartograph.providers.treesitter')
        .extract(vim.fn.getcwd() .. '/tests/fixtures/cproj')
    local stats, why = cd.enrich(data, { timeout = 8000 })
    if not stats then skip('no clangd: ' .. tostring(why)) end
    ok(stats.resolved_fns >= 3, 'answered for the fixture fns')
    local inf, main_helper = 0, nil
    local byname = {}
    for _, n in ipairs(data.nodes) do
        if not byname[n.name] or byname[n.name].decl then byname[n.name] = n end
    end
    for _, e in ipairs(data.edges) do
        if e.kind == 'ref' then
            if e.inferred then inf = inf + 1 end
            if e.from == byname.main.id and e.to == byname.helper.id then
                main_helper = e
            end
        end
    end
    eq(0, inf)
    ok(main_helper and not main_helper.inferred, 'main -> helper is proven now')
end)

test('clangd async: same proof, without blocking the caller', function ()
    if not has_parser('c') then skip 'no c parser' end
    local cd = require 'cartograph.providers.clangd'
    local data = require('cartograph.providers.treesitter')
        .extract(vim.fn.getcwd() .. '/tests/fixtures/cproj')
    local done, stats, why = false, nil, nil
    cd.enrich_async(data, {}, function (s, w) stats, why, done = s, w, true end)
    -- the call returns immediately — the callback is always scheduled, never
    -- run inline (that IS the non-blocking contract)
    ok(not done, 'enrich_async does not resolve synchronously')
    ok(vim.wait(20000, function () return done end, 50), 'on_done eventually fires')
    if not stats then skip('no clangd: ' .. tostring(why)) end
    ok(stats.resolved_fns >= 3, 'answered async for the fixture fns')
    local byname = {}
    for _, n in ipairs(data.nodes) do
        if not byname[n.name] or byname[n.name].decl then byname[n.name] = n end
    end
    local main_helper
    for _, e in ipairs(data.edges) do
        if e.kind == 'ref' and e.from == byname.main.id
            and e.to == byname.helper.id then main_helper = e end
    end
    ok(main_helper and main_helper.proven and not main_helper.inferred,
        'main -> helper proven via the async path')
end)

test('clangd demand session: focus resolves a function\'s callers, proven', function ()
    if not has_parser('c') then skip 'no c parser' end
    local clangd = require 'cartograph.providers.clangd'
    local bin_ok = vim.fn.executable('clangd') == 1
        or vim.fn.executable(vim.fn.expand('~/.local/bin/clangd')) == 1
    if not bin_ok then skip 'no clangd' end
    local root = vim.fn.tempname()
    vim.fn.mkdir(root, 'p')
    local function put(f, t)
        local fd = assert(io.open(root .. '/' .. f, 'w')); fd:write(t); fd:close()
    end
    put('util.h', 'int helper(int a);\n')
    put('util.c', '#include "util.h"\nint helper(int a) { return a + 1; }\n')
    put('main.c', '#include "util.h"\nint main(void) { return helper(2); }\n')
    -- compile_commands gives clangd real include/define eyes
    put('compile_commands.json', ('[{"directory":%q,"file":%q,"command":"cc -c'
        .. ' main.c"},{"directory":%q,"file":%q,"command":"cc -c util.c"}]')
        :format(root, root .. '/main.c', root, root .. '/util.c'))
    local data = ts.extract(root)
    store.ingest(data)
    ok(clangd.compile_dir(root), 'compile_commands.json discovered')
    local helper
    for _, n in ipairs(data.nodes) do
        if n.name == 'helper' and n.file == 'util.c' then helper = n end
    end
    ok(clangd.start_session(data), 'demand session started')
    local got
    -- resolve ON DEMAND (as focusing would), instead of the whole graph
    clangd.resolve_focused(helper, function (edges) got = edges end)
    -- (the bound is a HANG detector, not a speed claim: vim.wait returns the moment clangd answers, and 20 s timed out
    -- under a loaded machine 4 times — CART-1247; the other clangd waits here already allow 120 s)
    ok(vim.wait(120000, function () return got ~= nil end, 100), 'demand resolution returned')
    if got then
        store.set_callers(helper.id, got) -- the splice the on_focus hook does
        local names = {}
        for _, f in ipairs(store.usedby[helper.id] or {}) do
            names[#names + 1] = (store.node(f) or {}).name
        end
        ok(vim.tbl_contains(names, 'main'), 'main resolved as caller: ' .. vim.inspect(names))
        local proven = false
        for _, e in ipairs(data.edges) do
            if e.kind == 'ref' and e.to == helper.id and e.proven then proven = true end
        end
        ok(proven, 'the spliced caller edge is proven, not ~')
    end
    clangd.stop_session()
    vim.fn.delete(root, 'rf')
end)

test('compile_plan: detects the build system and its configure command', function ()
    local clangd = require 'cartograph.providers.clangd'
    local function fresh(files)
        local root = vim.fn.tempname()
        vim.fn.mkdir(root, 'p')
        for f, t in pairs(files) do
            local fd = assert(io.open(root .. '/' .. f, 'w')); fd:write(t); fd:close()
        end
        return root
    end

    -- cmake: configure-only, exports the db into <root>/build
    local c = fresh({ ['CMakeLists.txt'] = 'project(x)\n' })
    local p = clangd.compile_plan(c)
    ok(p and p.tool == 'cmake', 'CMakeLists.txt → cmake')
    ok(p.dir == c .. '/build', 'db lands in build/')
    ok(vim.tbl_contains(p.argv, '-DCMAKE_EXPORT_COMPILE_COMMANDS=ON'), 'export flag present')
    ok(not p.builds, 'cmake configure does not build')
    vim.fn.delete(c, 'rf')

    -- meson: configure-only too
    local m = fresh({ ['meson.build'] = "project('x','c')\n" })
    p = clangd.compile_plan(m)
    ok(p and p.tool == 'meson', 'meson.build → meson')
    ok(not p.builds, 'meson setup does not build')
    vim.fn.delete(m, 'rf')

    -- plain make: no configure step → bear wraps a full build (opt-in)
    local k = fresh({ ['Makefile'] = "all:\n\tcc -c x.c\n" })
    p = clangd.compile_plan(k)
    ok(p and p.tool == 'bear' and p.builds, 'Makefile → bear (a full build, opt-in)')
    ok(not p.cmdline:find('configure'), 'an existing Makefile needs no bootstrap')
    vim.fn.delete(k, 'rf')

    -- fresh automake clone (Makefile.am/configure.ac, no configure/Makefile yet):
    -- bootstrap autogen → configure BEFORE bear -- make
    local a = fresh({ ['configure.ac'] = 'AC_INIT([x],[1])\n',
        ['Makefile.am'] = 'bin_PROGRAMS = x\n', ['autogen.sh'] = 'autoreconf -i\n' })
    p = clangd.compile_plan(a)
    ok(p and p.tool == 'bear', 'automake → bear')
    ok(p.cmdline:find('autogen') and p.cmdline:find('configure') and p.cmdline:find('bear'),
        'bootstrap chained: ' .. p.cmdline)
    vim.fn.delete(a, 'rf')

    -- configure.ac but no autogen.sh → autoreconf -i does the bootstrap
    local a2 = fresh({ ['configure.ac'] = 'AC_INIT([x],[1])\n', ['Makefile.am'] = 'bin_PROGRAMS = x\n' })
    p = clangd.compile_plan(a2)
    ok(p.cmdline:find('autoreconf'), 'no autogen.sh → autoreconf -i: ' .. p.cmdline)
    vim.fn.delete(a2, 'rf')

    -- an override build dir is honored (resolved relative to root)
    local c2 = fresh({ ['CMakeLists.txt'] = 'project(x)\n' })
    p = clangd.compile_plan(c2, 'out/cc')
    ok(p.dir == c2 .. '/out/cc', 'relative builddir resolved under root')
    vim.fn.delete(c2, 'rf')

    -- nothing recognizable → nil (caller degrades gracefully)
    local n = fresh({ ['readme.md'] = '# x\n' })
    ok(clangd.compile_plan(n) == nil, 'no build system → nil')
    vim.fn.delete(n, 'rf')
end)

test('xlang: string-key dispatch links JS to the C++ handler', function ()
    if not (pcall(vim.treesitter.get_string_parser, '', 'cpp')
        and pcall(vim.treesitter.get_string_parser, '', 'javascript')) then
        skip 'missing parsers'
    end
    local xl = require 'cartograph.xlang'
    local data = ts.extract(vim.fn.getcwd() .. '/tests/fixtures/xlang')
    local stats = xl.link(data)
    eq(1, stats.exports)          -- getThing resolved through BindRepeating
    eq(1, stats.unresolved)       -- ghostMessage's handler doesn't exist
    -- chrome.send + sendWithPromise + window.chrome.send. ★ THE THIRD ONE IS THE
    -- POINT: its full name is `window.chrome.send`, so the binding verb
    -- `chrome.send` reaches it only through verb_matches' third clause (full ENDS
    -- WITH '.' .. verb). Nothing else in the suite exercised that clause, which
    -- made it the branch a candidate INDEX could silently drop — a lookup keyed
    -- on callee and full alone answers 2 here and looks entirely healthy.
    eq(3, stats.links)
    local byname = {}
    for _, n in ipairs(data.nodes) do byname[n.name] = n end
    local hits = 0
    for _, e in ipairs(data.edges) do
        if e.xlang and e.to == byname['ThingHandler::HandleGetThing'].id
            and (e.from == byname.requestThing.id
                or e.from == byname.requestPromised.id
                or e.from == byname.requestQualified.id) then
            hits = hits + 1
            ok(#e.at > 0 and e.at[1].start.char > 0, 'site range on the key literal')
        end
    end
    eq(3, hits)
    -- the send call's statement row now descends into the handler
    local sent
    for _, c in ipairs(data.calls) do
        if c.callee == 'send' and c.args[1] == 'getThing' then sent = c end
    end
    ok(sent and sent.to == byname['ThingHandler::HandleGetThing'].id,
        'call inventory upgraded')
end)

test('php: functions, qualified methods, requires, hook fan-out', function ()
    if not pcall(vim.treesitter.get_string_parser, '', 'php') then
        skip 'no php parser'
    end
    local xl = require 'cartograph.xlang'
    local data = ts.extract(vim.fn.getcwd() .. '/tests/fixtures/phpproj')
    local stats = xl.link(data)
    store.ingest(data)
    local byname = {}
    for _, n in ipairs(data.nodes) do byname[n.name] = n end
    ok(byname.compute and byname.compute.kind == 'function', 'plain fn')
    ok(byname['Worker::work'] and byname['Worker::work'].kind == 'method',
        'method carries its class')
    -- cross-file call through the require
    eq({ 'functions.php' }, store.imports_out['worker.php'])
    local hit
    for _, e in ipairs(data.edges) do
        if e.kind == 'ref' and e.from == byname['Worker::work'].id
            and e.to == byname.compute.id then
            hit = e
        end
    end
    ok(hit, 'Worker::work -> compute')
    -- hooks: two named handlers resolved, the closure honestly unresolved,
    -- and the do_action site fans out to BOTH
    eq(2, stats.exports)
    eq(1, stats.unresolved)
    local fan = 0
    for _, e in ipairs(data.edges) do
        if e.xlang and e.from == byname.on_boot.id then fan = fan + 1 end
    end
    eq(2, fan)
    -- php's crazier dispatch: call_user_func('scale') RESOLVES (the string
    -- is the mechanism), $op(3) stays a visible dynamic frontier
    local cuf, dyn
    for _, c in ipairs(data.calls) do
        if c.callee == 'call_user_func' then cuf = c end
        if c.dynamic and c.callee == '$op' then dyn = c end
    end
    ok(cuf and cuf.to == byname.scale.id, 'call_user_func literal resolved')
    ok(dyn and dyn.callee == '$op' and not dyn.to, 'variable call visible, unresolved')
    -- single-assignment literal flow resolves; a branchy one refuses
    local stat, branchy
    for _, c in ipairs(data.calls) do
        if c.callee == '$handler' then stat = c end
        if c.callee == '$h' then branchy = c end
    end
    ok(stat and stat.to == byname.scale.id and stat.traced,
        'single-assignment $handler traced to scale')
    ok(branchy and not branchy.to and branchy.dynamic,
        'two defs -> refuses to pick sides')
    -- a human pin outranks the analysis
    require('cartograph.config').pins = {
        { file = 'functions.php', line = branchy.line + 1, to = 'compute' },
    }
    local data2 = ts.extract(vim.fn.getcwd() .. '/tests/fixtures/phpproj')
    local st2 = xl.link(data2)
    require('cartograph.config').pins = nil
    eq(1, st2.pinned)
    local byname2, pinned = {}, nil
    for _, n in ipairs(data2.nodes) do byname2[n.name] = n end
    for _, c in ipairs(data2.calls) do
        if c.callee == '$h' then pinned = c end
    end
    ok(pinned and pinned.to == byname2.compute.id, 'pin names the target')
    -- ★ A TARGET A PERSON TYPED IS NOT A FACT THE CODE PROVED (CART-0610). The pin's ref edge used to be made by the
    -- key-match path, `xlang = true` — the 3rd rung, above typed and stdlib — and the call report read it as PROVEN.
    -- It is `declared` now: below every rung the code or an artifact proved, above a name guess.
    local tier, ladder = require 'cartograph.tier', require 'cartograph.ladder'
    local pe
    for _, e in ipairs(data2.edges) do
        if e.kind == 'ref' and e.to == byname2.compute.id and e.from == pinned.fn then pe = e end
    end
    eq('declared', pe and tier.of(pe), 'the pinned edge is DECLARED, not ' .. tostring(pe and tier.of(pe)))
    local hooked = 0
    for _, e in ipairs(data2.edges) do
        if e.kind == 'ref' and e.from == byname2.on_boot.id and tier.of(e) == 'xlang' then hooked = hooked + 1 end
    end
    eq(2, hooked, 'and a real key-matched hook edge stays xlang')
    store.ingest(data2)
    local t = ladder.tally(store)
    eq(1, t.declared, 'the call report counts the pinned call as declared, not proven')
end)

test('frontier: minified bundles are opaque but reachable by text search', function ()
    if not pcall(vim.treesitter.get_string_parser, '', 'javascript') then
        skip 'no javascript parser'
    end
    local data = ts.extract(vim.fn.getcwd() .. '/tests/fixtures/frontier')
    eq({ 'lib.min.js' }, data.unparsed)
    store.ingest(data)
    ok(store.by_id['lib.min.js'] and store.by_id['lib.min.js'].unparsed,
        'frontier module node present')
    eq('used', store.classify('lib.min.js'))
    -- no parsed content leaked out of the bundle
    for _, n in ipairs(data.nodes) do
        ok(not (n.file == 'lib.min.js' and n.kind == 'function'),
            'no function nodes from the bundle')
    end
    -- lazy landing: the name resolves to its position in the bundle
    local hits = store.frontier_find('myfun')
    eq(1, #hits)
    eq('lib.min.js', hits[1].file)
    eq(0, hits[1].line)
    ok(hits[1].char > 40, 'char lands inside the one-liner')
    -- the option: unparsed = false makes bundles invisible
    require('cartograph.config').unparsed = false
    local data2 = ts.extract(vim.fn.getcwd() .. '/tests/fixtures/frontier')
    require('cartograph.config').unparsed = true
    eq(nil, data2.unparsed)
end)

test('frontier: landings are content-keyed cache — regeneration evicts them', function ()
    if not pcall(vim.treesitter.get_string_parser, '', 'javascript') then
        skip 'no javascript parser'
    end
    -- bundles get regenerated in place, so work on a copy of the fixture
    local root = vim.fn.tempname()
    vim.fn.mkdir(root, 'p')
    for _, f in ipairs({ 'app.js', 'lib.min.js' }) do
        vim.fn.writefile(
            vim.fn.readfile(vim.fn.getcwd() .. '/tests/fixtures/frontier/' .. f),
            root .. '/' .. f)
    end
    store.ingest(ts.extract(root))
    local hits = store.frontier_find('myfun')
    eq(1, #hits)
    eq(0, hits[1].line)
    -- the landing, as the browser's descend would create it
    local id = ('%s::myfun@%d'):format(hits[1].file, hits[1].line)
    store.add_node({ id = id, name = 'myfun', kind = 'function',
        unparsed = true, file = hits[1].file, order = hits[1].line,
        range = { start = { line = hits[1].line, char = hits[1].char },
            ['end'] = { line = hits[1].line, char = hits[1].char + 5 } } })
    ok(store.by_id[id], 'landing registered')

    -- the bundle is regenerated OUTSIDE nvim (no autocmd): content shifts
    local old = table.concat(vim.fn.readfile(root .. '/lib.min.js'), '\n')
    local fd = assert(io.open(root .. '/lib.min.js', 'w'))
    fd:write('// regenerated banner\n' .. old .. '\n')
    fd:close()
    local hits2 = store.frontier_find('myfun')
    eq(1, #hits2)
    eq(1, hits2[1].line) -- shifted down by the banner
    ok(not store.by_id[id], 'stale landing evicted with its file content')

    -- touched but byte-identical (build ran, output unchanged): kept
    local id2 = ('%s::myfun@%d'):format(hits2[1].file, hits2[1].line)
    store.add_node({ id = id2, name = 'myfun', kind = 'function',
        unparsed = true, file = hits2[1].file, order = hits2[1].line,
        range = { start = { line = hits2[1].line, char = hits2[1].char },
            ['end'] = { line = hits2[1].line, char = hits2[1].char + 5 } } })
    local same = table.concat(vim.fn.readfile(root .. '/lib.min.js'), '\n')
    fd = assert(io.open(root .. '/lib.min.js', 'w'))
    fd:write(same .. '\n')
    fd:close()
    store.frontier_find('myfun')
    ok(store.by_id[id2], 'unchanged rewrite keeps the landing')
    vim.fn.delete(root, 'rf')
end)

test('greenspun: a local VALUE named like a function nested in ANOTHER file is no handler — no registry is invented (CART-1476)', function ()
    if not has_parser('lua') then skip 'no lua parser' end
    -- stampcache.lua's `ffi.istype('uint64_t', v)` (v a value) read as a registration because helmprov.lua nests a
    -- helper `v`; `ffi.typeof(...)` then linked to it as the lookup. A bare local reaches its own file's functions
    -- and the exported ones, nothing else. The control: the same calls naming a function OF THEIR OWN FILE register.
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    local function put(rel, text) local f = assert(io.open(root .. '/' .. rel, 'w')); f:write(text); f:close() end
    put('helm.lua', 'local M = {}\nfunction M.diff(r)\n  local function v(x) return x end\n  return v(r)\nend\nreturn M\n')
    put('stamp.lua', table.concat({
        "local ffi = require 'ffi'", 'local M = {}',
        "function M.canon(v) if ffi.istype('uint64_t', v) then return 1 elseif ffi.istype('int64_t', v) then return 2 end end",
        "M.U = ffi.typeof('uint64_t')", "M.I = ffi.typeof('int64_t')", 'return M', '' }, '\n'))
    local g = require 'cartograph.greenspun'
    local verbs = {}
    for _, b in ipairs(g.registries(ts.extract(root))) do verbs[b.export.verb] = true end
    ok(not verbs.istype, 'a registry was invented from a value named like a nested function elsewhere')
    -- the control: the handler is a function of the registering file itself
    put('stamp.lua', table.concat({
        "local ffi = require 'ffi'", 'local M = {}', 'local function v(x) return x end',
        "function M.canon() if ffi.istype('uint64_t', v) then return 1 elseif ffi.istype('int64_t', v) then return 2 end end",
        "M.U = ffi.typeof('uint64_t')", "M.I = ffi.typeof('int64_t')", 'return M', '' }, '\n'))
    verbs = {}
    for _, b in ipairs(g.registries(ts.extract(root))) do verbs[b.export.verb] = true end
    ok(verbs.istype, 'the same registrations naming a function of their own file do register')
    vim.fn.delete(root, 'rf')
end)

test('greenspun: the wiretap registry is discovered, not configured', function ()
    if not has_parser('lua') then skip 'no lua parser' end
    local g = require 'cartograph.greenspun'
    local xl = require 'cartograph.xlang'
    local data = ts.extract(vim.fn.getcwd() .. '/tests/fixtures/listener')
    local bindings, report = g.registries(data)
    eq(1, #bindings)
    eq('register_listener', bindings[1].export.verb)
    eq(1, bindings[1].export.name)
    eq({ 'subscribe' }, bindings[1].import.verb)
    eq(2, bindings[1].import.name) -- the listener name is subscribe's 2nd arg
    ok(report[1] and report[1].keys == 3, 'three interned keys reported')
    -- ★ THE REVIEWED UPGRADE (CART-0813). This asserted `exports == 0` with the
    -- reason stated as a design fact — "the fixture's handlers are inline
    -- closures, so they are honest frontiers, counted not invented". The frontier
    -- was a MISSING NODE, not a limit of the idea: a lua inline closure is a node
    -- now, so the registration resolves to it and the handler is named rather than
    -- counted. The honest-frontier discipline is unchanged; what changed is that
    -- this case is no longer on the frontier.
    local stats = xl.link(data, bindings)
    eq(3, stats.exports, 'the inline closures ARE the handlers, and now resolve')
    eq(3, stats.registered)
    eq(0, stats.unresolved)
end)

-- ★ TWO REGISTRIES, WHICH EVERY OTHER TEST HERE MISSES. The `listener` fixture
-- has ONE export, and E=1 is the case where the discovery memo (CART-0785)
-- cannot cross anything: the per-verb key cache is shared across the import
-- search, so an entry attributed to the wrong verb makes each registry claim the
-- OTHER one's importer — and with one registry there is no other one.
-- ⚠ E=1 IS ALSO WHY THE COST HID FOR SO LONG. Discovery re-derived every verb's
-- key shape ONCE PER EXPORT, so the work was E x V; at E=1 that is just V.
-- ★★ AND THE FIXTURE WAS WRONG FIRST, CAUGHT BY MAKING THE MEMO FAIL ON PURPOSE.
-- Two breaks were tried: (A) one key table shared by every verb, (B) the import
-- search reading the memo under the EXPORT's verb rather than the importer's.
-- The first-cut fixture had both registries keyed at argument position 1 — so it
-- caught (A) and PASSED (B), while the one-registry `listener` fixture caught
-- BOTH, because there `subscribe`'s key is arg 2 and `register_listener`'s is
-- arg 1. A cache keyed by shape is not tested by two registries of the SAME
-- shape. So `fire_hook` takes its key second and `run_cmd` takes it first, and
-- both breaks now fail both tests.
test('greenspun: two registries in one tree stay separate', function ()
    if not has_parser('lua') then skip 'no lua parser' end
    local g = require 'cartograph.greenspun'
    local data = ts.extract(vim.fn.getcwd() .. '/tests/fixtures/tworegistries')
    local bindings, report = g.registries(data)
    eq(2, #bindings)
    local by = {}
    for _, b in ipairs(bindings) do by[b.export.verb] = b end
    ok(by.add_hook and by.define_cmd, 'both registries discovered')
    -- the load-bearing assertions: each export finds ITS OWN importer, at that
    -- importer's OWN key position. The key sets are disjoint and the positions
    -- differ, so a shared key table or a shared position list shows up here as a
    -- crossed import verb or a wrong `name`.
    eq({ 'fire_hook' }, by.add_hook.import.verb)
    eq(2, by.add_hook.import.name)     -- fire_hook(ctx, key)
    eq({ 'run_cmd' }, by.define_cmd.import.verb)
    eq(1, by.define_cmd.import.name)   -- run_cmd(key)
    eq(1, by.add_hook.export.name)
    eq(2, by.add_hook.export.fn)
    eq(2, #report)  -- one report entry per registry, three keys each
end)

test('greenspun: funcall tables and evals are surfaced', function ()
    local g = require 'cartograph.greenspun'
    local data = { schema = 1, root = '/x', edges = {}, calls = {
        { callee = 'loadstring', args = { '' }, argv = {}, file = 'a.lua', line = 3 },
        -- (a module's `load` and a regex's `.exec` are not the interpreter — CART-1468)
        { callee = 'load', full = 'pm.load', args = { '' }, argv = {}, file = 'a.lua', line = 6 },
        { callee = 'exec', full = '/^T(\\d+)/.exec', args = { '' }, argv = {}, file = 'a.lua', line = 7 },
        { callee = 'load', method = true, full = 'cfg:load', args = { '' }, argv = {}, file = 'a.lua', line = 8 },
    }, nodes = {
        { id = 'f1', name = 'on_tick', kind = 'function', file = 'a.lua', order = 1,
          range = { start = { line = 0, char = 0 }, ['end'] = { line = 1, char = 0 } } },
        { id = 'f2', name = 'on_build', kind = 'function', file = 'a.lua', order = 4,
          range = { start = { line = 4, char = 0 }, ['end'] = { line = 5, char = 0 } } },
        { id = 'v1', name = 'handlers', kind = 'var', file = 'a.lua', order = 8,
          range = { start = { line = 8, char = 0 }, ['end'] = { line = 9, char = 0 } },
          data = { tick = { ref = 'on_tick' }, build = 'on_build', misc = 42 } },
    } }
    local tables = g.dispatch_tables(data)
    eq(1, #tables)
    eq('handlers', tables[1].var.name)
    eq(2, tables[1].fns)
    eq(1, #g.evals(data))
end)

test('greenspun: a suggestion and an example are CANONICAL — the smallest of equals, never the first in pairs order (CART-1561)', function ()
    local g = require 'cartograph.greenspun'
    -- (several sets: which key pairs visits first depends on how a table was built — `xq` and `mz` start at `xqs`
    -- and `mzx` — so at least one of them has its smallest key late)
    for _, pre in ipairs({ 'aa', 'xq', 'mz', 'on_' }) do
        local set = {}
        for c = string.byte('a'), string.byte('z') do set[pre .. string.char(c)] = true end -- 26 keys, all 1 edit from pre..'1'
        eq(pre .. 'a', g._nearest(pre .. '1', set), pre .. ': the smallest of 26 equally near keys')
        eq(pre .. 'a', g._first_key(set), pre .. ': the smallest key, whatever pairs visits first')
    end
end)

test('registry-audit: auto-configured, names the typo', function ()
    if not has_parser('lua') then skip 'no lua parser' end
    store.ingest(ts.extract(vim.fn.getcwd() .. '/tests/fixtures/listener'))
    local fs = lint.run(store, { only = { ['registry-audit'] = true } })
    local blob, sev = '', {}
    for _, f in ipairs(fs) do
        blob = blob .. f.severity .. ':' .. f.message .. '\n'
        sev[f.severity] = (sev[f.severity] or 0) + 1
    end
    ok(blob:match("'on_tikc' is dispatched but never registered — did you mean 'on_tick'%?"),
        'typo named with suggestion: ' .. blob)
    ok(blob:match("1 key%(s%) dispatched but never registered, 2 registered"),
        'summary counts both directions')
    eq(1, sev.warn)  -- the typo
    eq(1, sev.info)  -- the summary
end)

test('discovery explain: every gate has a verdict with numbers', function ()
    if not has_parser('lua') then skip 'no lua parser' end
    local g = require 'cartograph.greenspun'
    local data = ts.extract(vim.fn.getcwd() .. '/tests/fixtures/listener')
    -- summary: export and import verdicts, one line each
    local blob = table.concat(g.explain(data), '\n')
    ok(blob:match("register_listener%s+EXPORT %(key = arg 1, 3 sites%)"), 'export verdict')
    ok(blob:match("subscribe%s+IMPORT of 'register_listener'"), 'import verdict')
    -- detail: gates with numbers, pairing shown
    blob = table.concat(g.explain(data, 'register_listener'), '\n')
    ok(blob:match('sites: 3 %(2 required%) ✓'), 'site gate')
    ok(blob:match('key position: arg 1'), 'key gate')
    ok(blob:match('PAIRED imports: subscribe'), 'pairing shown')
    -- a misspelled verb gets pointed at the real one
    blob = table.concat(g.explain(data, 'register_listner'), '\n')
    ok(blob:match('no calls with this callee name'), 'absence stated')
    ok(blob:match('register_listener %(3 calls%)'), 'near verb suggested: ' .. blob)
end)

test('parse-time callables: the cheap tier handles arrays and prefixes', function ()
    if not pcall(vim.treesitter.get_string_parser, '', 'php') then
        skip 'no php parser'
    end
    local g = require 'cartograph.greenspun'
    local xl = require 'cartograph.xlang'
    local data = ts.extract(vim.fn.getcwd() .. '/tests/fixtures/phpproj')
    -- array callables are classified at PARSE TIME: no button needed
    local cheap = {}
    for _, b in ipairs(g.registries(data)) do cheap[b.export.verb] = b end
    ok(cheap.register_thing, 'cheap tier accepts the array-callable registry')
    eq({ 'fire_thing' }, cheap.register_thing.import.verb)
    local stats = xl.link(data, { cheap.register_thing })
    eq(5, stats.exports) -- every handler resolves through [$obj, 'method']
    -- prefix families come from argv kinds too: cheap audit flags only zeta
    local fs = g.audit(data, { cheap.register_thing })
    local blob = ''
    for _, f in ipairs(fs) do blob = blob .. f.message .. '\n' end
    ok(blob:match('1 registered but never dispatched'), 'only zeta uncovered: ' .. blob)
    ok(blob:match('prefix famil'), 'family honored without deep')
end)

test('deep tier: the fallback for graphs without argv kinds', function ()
    if not pcall(vim.treesitter.get_string_parser, '', 'php') then
        skip 'no php parser'
    end
    local g = require 'cartograph.greenspun'
    local data = ts.extract(vim.fn.getcwd() .. '/tests/fixtures/phpproj')
    -- simulate an older provider: strip the parse-time kinds
    for _, c in ipairs(data.calls) do
        for _, a in ipairs(c.argv or {}) do
            if a.k == 'callable' or a.k == 'concat' then
                a.k, a.name, a.prefix = 'expr', nil, nil
            end
        end
    end
    local cheap = {}
    for _, b in ipairs(g.registries(data)) do cheap[b.export.verb] = true end
    ok(not cheap.register_thing, 'kind-less graph: cheap rejects')
    local blob = table.concat(g.explain(data, 'register_thing'), '\n')
    ok(blob:match('would PASS with deep heuristics'), 'button advertised: ' .. blob)
    local deep = {}
    for _, b in ipairs(g.registries(data, { deep = true })) do
        deep[b.export.verb] = b
    end
    ok(deep.register_thing and deep.register_thing.deep,
        'deep source scan recovers the registry')
    -- and the deep audit recovers the prefix family from source
    local fs = g.audit(data, { deep.register_thing }, { deep = true })
    local blob2 = ''
    for _, f in ipairs(fs) do blob2 = blob2 .. f.message .. '\n' end
    ok(blob2:match('1 registered but never dispatched'), 'zeta still flagged: ' .. blob2)
end)

test('pair-audit: ad-hoc RAII discovered, imbalances named', function ()
    if not has_parser('lua') then skip 'no lua parser' end
    store.ingest(ts.extract(vim.fn.getcwd() .. '/tests/fixtures/raii'))
    local fs = lint.run(store, { only = { ['pair-audit'] = true } })
    local blob = ''
    for _, f in ipairs(fs) do blob = blob .. f.severity .. ':' .. f.message .. '\n' end
    ok(blob:match("releases a key never acquired — did you mean 'cache'%?"),
        'transposition suggested: ' .. blob)
    ok(blob:match("acquire_lock%('tmp'%) is never release_lockd"), 'leak named')
    ok(not blob:match("open_file%('log'%) is never"), 'dynamic release suppresses leaks')
    ok(blob:match('release keys dynamic'), 'suppression stated')
    -- morphology dedup: exactly one pair per verb couple
    local n = 0
    for _ in blob:gmatch('ad%-hoc RAII: acquire_lock/release_lock') do n = n + 1 end
    eq(1, n)
end)

test('schema-mirror: shared vocabularies report their divergence', function ()
    if not has_parser('lua') then skip 'no lua parser' end
    store.ingest(ts.extract(vim.fn.getcwd() .. '/tests/fixtures/raii'))
    local fs = lint.run(store, { only = { ['schema-mirror'] = true } })
    eq(1, #fs)
    ok(fs[1].message:match('states %(keys%) ~ labels %(keys%)'), fs[1].message)
    ok(fs[1].message:match('retry'), 'left divergence named')
    ok(fs[1].message:match('abort'), 'right divergence named')
end)

test('schema-mirror: a family lists its members in a CANONICAL order — file, line, label — not the pairs order of a var\'s data (CART-1561)', function ()
    local g = require 'cartograph.greenspun'
    local core = { 'alpha', 'beta', 'gamma', 'delta' }
    local function with(x) local t = { unpack(core) }; t[#t + 1] = x; return t end
    local R = { id = 'a.lua::var:R@3', kind = 'var', name = 'R', file = 'a.lua', range = { start = { line = 3, char = 0 }, ['end'] = { line = 9, char = 0 } }, data = {} }
    for _, k in ipairs({ 'zz', 'mm', 'aa', 'qq', 'cc', 'xx' }) do R.data[k] = with(k) end -- six members in ONE var
    -- (members of one var never pair with each other: they join the family through another var)
    local D = { id = 'b.lua::var:D@1', kind = 'var', name = 'D', file = 'b.lua', range = { start = { line = 1, char = 0 }, ['end'] = { line = 2, char = 0 } }, data = with('dd') }
    local m = g.mirrors({ nodes = { R, D } })
    ok(#m >= 1, 'a family: ' .. vim.inspect(m))
    local labels = m[1].members
    eq('D (values)', labels[#labels], 'b.lua after a.lua')
    local rest = { unpack(labels, 1, #labels - 1) }
    local sorted = vim.deepcopy(rest)
    table.sort(sorted)
    eq(sorted, rest, 'same file and line: by label')
end)

test('vtables: C initializer arrays are browsable funcall tables', function ()
    if not has_parser('c') then skip 'no c parser' end
    local g = require 'cartograph.greenspun'
    local data = ts.extract(vim.fn.getcwd() .. '/tests/fixtures/cproj')
    local byname = {}
    for _, n in ipairs(data.nodes) do byname[n.name] = n end
    ok(byname.cmds and type(byname.cmds.data) == 'table', 'vtable var carries litdata')
    local tables = g.dispatch_tables(data)
    local hit
    for _, t in ipairs(tables) do
        if t.var.name == 'cmds' then hit = t end
    end
    ok(hit and hit.fns == 2, 'funcall table detected with both handlers')
end)

test('fsm autodetect: a {name,from,to} list needs no configuration', function ()
    if not has_parser('lua') then skip 'no lua parser' end
    local fsm = require 'cartograph.fsm'
    store.ingest(ts.extract(vim.fn.getcwd() .. '/tests/fixtures/raii'))
    local cfg = fsm.detect(store)
    ok(cfg and cfg.detected, 'spec detected')
    eq('flow', cfg.events.var)
    eq({ 'transitions' }, cfg.events.path)
    local model = assert(fsm.load(store, cfg))
    eq('idle,run,dead', table.concat(model.order, ','))
end)

test('access points: trivial high-fanin functions are plumbing', function ()
    local nodes = {
        { id = 'g', name = 'get_thing', kind = 'function', file = 'a.lua', order = 1,
          range = { start = { line = 0, char = 0 }, ['end'] = { line = 2, char = 0 } },
          df = { inputs = {}, stmts = { { l = 2, def = {}, use = {}, dep = {} } } } },
        { id = 'big', name = 'get_other', kind = 'function', file = 'a.lua', order = 9,
          range = { start = { line = 9, char = 0 }, ['end'] = { line = 30, char = 0 } },
          df = { inputs = {}, stmts = { { l = 10, def = {}, use = {}, dep = {} },
              { l = 11, def = {}, use = {}, dep = {} }, { l = 12, def = {}, use = {}, dep = {} },
              { l = 13, def = {}, use = {}, dep = {} }, { l = 14, def = {}, use = {}, dep = {} } } } },
    }
    local edges = {}
    for i = 1, 16 do
        nodes[#nodes + 1] = { id = 'c' .. i, name = 'caller' .. i, kind = 'function',
            file = 'b.lua', order = i * 10,
            range = { start = { line = i * 10, char = 0 }, ['end'] = { line = i * 10 + 1, char = 0 } } }
        edges[#edges + 1] = { from = 'c' .. i, to = 'g', kind = 'ref', at = {} }
        edges[#edges + 1] = { from = 'c' .. i, to = 'big', kind = 'ref', at = {} }
    end
    store.ingest({ schema = 1, root = '/x', nodes = nodes, edges = edges })
    local fs = lint.run(store, { only = { ['access-point'] = true } })
    eq(1, #fs)
    ok(fs[1].message:match("'get_thing'"), fs[1].message)
    ok(store.node('g').access, 'node marked')
    ok(not store.node('big').access, 'a 5-statement getter is not plumbing')
end)

test('clones: same shape, same callees, different names', function ()
    if not has_parser('lua') then skip 'no lua parser' end
    store.ingest(ts.extract(vim.fn.getcwd() .. '/tests/fixtures/raii'))
    local fs = lint.run(store, { only = { ['clone'] = true } })
    eq(1, #fs)
    ok(fs[1].message:match('alpha') and fs[1].message:match('beta'),
        'the twins found: ' .. fs[1].message)
    ok(not fs[1].message:match('gamma'), 'the different one excluded')
end)

test('layering: imports against the dominant direction are named', function ()
    local nodes, edges = {}, {}
    local function mod(f)
        nodes[#nodes + 1] = { id = f, name = f, kind = 'module', file = f, order = -1,
            range = { start = { line = 0, char = 0 }, ['end'] = { line = 0, char = 0 } } }
    end
    for _, f in ipairs({ 'ui/a.lua', 'ui/b.lua', 'ui/c.lua', 'ui/d.lua', 'ui/e.lua',
        'core/x.lua', 'core/y.lua' }) do mod(f) end
    for _, p in ipairs({ { 'ui/a.lua', 'core/x.lua' }, { 'ui/b.lua', 'core/x.lua' },
        { 'ui/c.lua', 'core/y.lua' }, { 'ui/d.lua', 'core/y.lua' },
        { 'ui/e.lua', 'core/x.lua' } }) do
        edges[#edges + 1] = { from = p[1], to = p[2], kind = 'import' }
    end
    edges[#edges + 1] = { from = 'core/y.lua', to = 'ui/a.lua', kind = 'import' }
    store.ingest({ schema = 1, root = '/x', nodes = nodes, edges = edges })
    local fs = lint.run(store, { only = { ['layering'] = true } })
    local blob = ''
    for _, f in ipairs(fs) do blob = blob .. f.severity .. ':' .. f.message .. '\n' end
    ok(blob:match("ui %-> core dominates %(5 imports%)"), blob)
    ok(blob:match("'core/y%.lua' %-> 'ui/a%.lua' runs against it"), 'the stray named')
    ok(blob:match('5 with the current, 1 against'), 'summary')
end)

test('factories: many keys, no callables — the lookup half', function ()
    local g = require 'cartograph.greenspun'
    local calls = {}
    for i = 1, 40 do
        calls[#calls + 1] = { callee = 'getModel',
            args = { 'mod/key' .. i }, argv = { { k = 'lit', v = 'mod/key' .. i } },
            file = 'a.php', line = i, method = false }
    end
    for i = 1, 40 do -- prose keys must NOT qualify
        calls[#calls + 1] = { callee = 'translate',
            args = { 'this is a long prose sentence number ' .. i },
            argv = {}, file = 'a.php', line = 100 + i, method = false }
    end
    local out = g.factories({ nodes = {}, calls = calls, root = '/x' })
    eq(1, #out)
    eq('getModel', out[1].verb)
    eq(40, out[1].keys)
end)

test('sql: embedded queries make tables first-class entities', function ()
    if not pcall(vim.treesitter.get_string_parser, '', 'php') then
        skip 'no php parser'
    end
    local sql = require 'cartograph.sql'
    -- the parser itself
    local q = sql.parse("SELECT a FROM orders o JOIN users u ON u.id = o.uid")
    eq('read', q.kind)
    eq({ 'orders', 'users' }, q.tables)
    ok(not sql.parse('not sql at all'), 'prose refuses')
    ok(not sql.parse('product_id = :product_id'), 'fragments refuse')
    -- end to end on the fixture
    local data = ts.extract(vim.fn.getcwd() .. '/tests/fixtures/phpproj')
    local stats = sql.attach(data)
    eq(2, stats.tables) -- items, settings
    store.ingest(data)
    local items = store.node('sql::table:items')
    ok(items and items.sql, 'table node exists')
    local users = {}
    for _, u in ipairs(store.var_usedby[items.id] or {}) do
        users[store.node(u.from).name] = true
    end
    ok(users.load_items and users.save_item and users.report,
        'all three touchers have use edges')
    -- the lint footprint
    local fs = lint.run(store, { only = { sql = true } })
    local blob = ''
    for _, f in ipairs(fs) do blob = blob .. f.message .. '\n' end
    ok(blob:match("table 'items': 2 read%(s%), 1 write%(s%)"), blob)
end)

test('live refresh: splice, remap, and both directions of relink', function ()
    if not has_parser('lua') then skip 'no lua parser' end
    local refresh = require 'cartograph.refresh'
    -- a disposable two-file project
    local root = vim.fn.tempname()
    vim.fn.mkdir(root .. '/sub', 'p')
    local function write(rel, text)
        local fd = assert(io.open(root .. '/' .. rel, 'w'))
        fd:write(text)
        fd:close()
    end
    write('a.lua', [[
local function alpha(x)
  return beta(x) + 1
end

local function calls_new()
  return brand_new(2)
end
]])
    -- beta is a GLOBAL, and has to be: this test's subject is the cross-file edge
    -- surviving a splice, and since CART-0230 a `local function` whose value never
    -- leaves its file is refused as a cross-file target — correctly, because a.lua
    -- could not have been calling it. The fixture has to declare the edge it asserts.
    write('sub/b.lua', [[
function beta(y)
  return y * 2
end

local function doomed(q)
  return q
end
]])
    local data = ts.extract(root)
    require('cartograph.xlang').link(data, require('cartograph.xlang').effective_bindings(data))
    store.ingest(data)
    local function byname(n)
        for id, node in pairs(store.by_id) do
            if node.name == n then return id end
        end
    end
    ok(byname('alpha') and byname('beta'), 'both files extracted')
    ok(vim.tbl_contains(store.uses[byname('alpha')] or {}, byname('beta')),
        'cross-file edge before')
    ok(not byname('brand_new'), 'target does not exist yet')
    store.set_focus(byname('beta'))
    -- seed nav history: [beta, doomed, alpha] as jump origins, focus beta
    local beta1 = byname('beta')
    -- and mark beta in the working set: it must FOLLOW the id shift
    vim.fn.delete(store.ws_file())
    store.ws_load()
    store.ws_toggle(beta1)
    store.pivot(byname('doomed'))   -- pushes beta
    store.pivot(byname('alpha'))    -- pushes doomed
    store.pivot(beta1)              -- pushes alpha
    -- a live sample, to prove ingest invalidates it
    store.live = { states = { inactive = 1 }, tick = 1 }

    -- edit b.lua: lines shift (id changes) AND brand_new appears
    write('sub/b.lua', [[
-- a comment pushing everything down
local hidden = 1

function beta(y)
  return y * 3
end

function brand_new(z)
  return z + hidden
end
]])
    -- external edit visible as staleness BEFORE refresh, gone after
    ok(store.stale('sub/b.lua') == true, 'external edit detected as stale')
    local stats, why = refresh.file('sub/b.lua')
    ok(stats, tostring(why))
    eq(false, store.stale('sub/b.lua'))
    -- inbound edge remapped across the id shift
    local beta2 = byname('beta')
    ok(beta2 and beta2:match('@3'), 'beta has its new line-shifted id: ' .. tostring(beta2))
    ok(vim.tbl_contains(store.uses[byname('alpha')] or {}, beta2),
        'alpha -> beta survived the shift')
    -- the OTHER direction: a pre-existing call resolves to the NEW function
    local bn = byname('brand_new')
    ok(bn, 'new function present')
    ok(vim.tbl_contains(store.usedby[bn] or {}, byname('calls_new')),
        'old call into the new function relinked')
    -- focus survived the remap
    eq(beta2, store.focused)
    -- history remapped like everything else: beta's entry follows the id
    -- shift, doomed's (deleted) entry is pruned, alpha's untouched
    eq(2, #store._nav_back)
    eq(beta2, store._nav_back[1].id)
    eq(byname('alpha'), store._nav_back[2].id)
    -- and back() walks the carried stack cleanly
    store.back()
    eq(byname('alpha'), store.focused)
    store.back()
    eq(beta2, store.focused)
    -- the live sample did not survive the re-ingest (evidence about the
    -- OLD graph state)
    ok(store.live == nil, 'live sample invalidated by ingest')
    -- the working set followed beta through the refs remap
    ok(store.ws_has(beta2), 'working-set membership survived the refresh')
    vim.fn.delete(store.ws_file())
    store.workset = { ids = {}, refs = {}, pending = {} }
    -- freeze-while-staged
    store.moveset[byname('alpha')] = true
    local s2, w2 = refresh.file('sub/b.lua')
    ok(not s2 and w2:match('frozen'), 'staged changes freeze refresh')
    store.moveset = {}
    vim.fn.delete(root, 'rf')
end)

test('parallel priority order: attention first, then recency', function ()
    local par = require 'cartograph.parallel'
    local mt = { ['old.lua'] = 100, ['new.lua'] = 900, ['mid.lua'] = 500,
        ['cur.lua'] = 1, ['buf.lua'] = 2 }
    local got = par.order(
        { 'mid.lua', 'old.lua', 'cur.lua', 'new.lua', 'buf.lua' },
        { current = 'cur.lua', bufs = { 'cur.lua', 'buf.lua' },
            mtime = function (f) return mt[f] end })
    -- current buffer beats everything, open buffers beat recency,
    -- the rest newest-first
    eq({ 'cur.lua', 'buf.lua', 'new.lua', 'mid.lua', 'old.lua' }, got)
end)

test('parallel extraction: identical graph to sequential', function ()
    if not has_parser('lua') then skip 'no lua parser' end
    local par = require 'cartograph.parallel'
    local root = vim.fn.getcwd() .. '/tests/fixtures'
    local seq = ts.extract(root)
    local got, notes = nil, {}
    local batch = par.BATCH
    par.BATCH = 8 -- force real queue cycling over the fixture corpus
    par.extract(root, {
        workers = 3,
        on_note = function (m) notes[#notes + 1] = m end,
        on_done = function (d) got = d end,
    })
    -- demand while the queue is hot: extracts in-process NOW; the queued
    -- copy must dedup on arrival (the equality below proves it)
    local demand_f = ts.list_files(root)[1]
    ok(par.demand(demand_f), 'demand extracted ' .. tostring(demand_f))
    vim.wait(120000, function () return got ~= nil end, 50)
    par.BATCH = batch
    ok(got, 'parallel finished (' .. table.concat(notes, '; ') .. ')')
    eq(0, #notes) -- no failed batches
    -- step 2-live (CARTOGRAPH_MERGECOLS): the parent hands back a columnar store
    -- instead of call records (never materialized at the merge peak); the record-
    -- based comparison below materializes it (== records by construction)
    if got._callstore then
        got.calls = require('cartograph.rescols').materialize(got._callstore)
        got._callstore = nil
    end

    -- node identity: same ids, exactly
    eq(#seq.nodes, #got.nodes)
    local ids = {}
    for _, n in ipairs(seq.nodes) do ids[n.id] = true end
    for _, n in ipairs(got.nodes) do
        ok(ids[n.id], 'unexpected node ' .. n.id)
    end
    -- cbarg marks identical (phase-2 global index at work)
    local function cbset(nodes)
        local t = {}
        for _, n in ipairs(nodes) do if n.cbarg then t[#t + 1] = n.id end end
        table.sort(t)
        return t
    end
    eq(cbset(seq.nodes), cbset(got.nodes))
    -- edges: same (kind, from, to, bind) multiset — the import binding
    -- feeds requalification, so workers must carry it too
    local function ekeys(list)
        local t = {}
        for _, e in ipairs(list) do
            t[#t + 1] = e.kind .. '|' .. e.from .. '|' .. e.to
                .. '|' .. tostring(e.bind)
        end
        table.sort(t)
        return t
    end
    eq(ekeys(seq.edges), ekeys(got.edges))
    -- calls: same resolutions at same sites; inferred is part of the
    -- contract too (the parallel path must not lose the ~ mark — relink
    -- once dropped it)
    local function ckeys(list)
        local t = {}
        for _, c in ipairs(list) do
            -- the refusal is part of the contract too: a slice-local
            -- refusal must be re-derived to the global one by relink
            local ref = c.refused
                and (c.refused.rule .. ':' .. tostring(c.refused.n)) or '-'
            t[#t + 1] = ('%s|%d|%s|%s|%s|%s|%s'):format(c.file, c.line, c.callee,
                tostring(c.to), tostring(c.dynamic), tostring(c.inferred), ref)
        end
        table.sort(t)
        return t
    end
    eq(ckeys(seq.calls), ckeys(got.calls))
    -- the mention index is part of the contract too (sorted packing
    -- makes worker-borne and inline-collected sets byte-identical)
    eq(seq.names, got.names)
    -- ★ THE FRONTIER LIST IS PART OF THE CONTRACT (CART-0747), and it was not on
    -- this list — which is how a real divergence survived: `data.unparsed` came
    -- back 3 on serial and 1 on parallel for ghost. An equivalence test that
    -- HAND-ENUMERATES what it compares can only catch the fields someone
    -- remembered (CART-0736, the same shape one module over).
    local function unset(d)
        local t = {}
        for _, f in ipairs(d.unparsed or {}) do t[#t + 1] = f end
        table.sort(t)
        return t
    end
    eq(unset(seq), unset(got))
end)

-- ★★ THE ARM THE FIXTURE ROOT CANNOT PROVIDE. Above, every unparsed file in
-- tests/fixtures is `*.min.js` — detected BY NAME by the parent's `list_files`,
-- so it never reaches a worker and the parent's own list carries it either way.
-- The divergence lived in the files a WORKER discovers: a bundle detected by
-- CONTENT (a line over 5000 chars) or a container whose grammar is missing.
-- MEASURED on ghost before the fix: serial 3, parallel 1 — and the node FLAGS
-- were 3 both ways, so the two halves of one fact disagreed only in parallel.
test('parallel: a worker-discovered frontier file reaches data.unparsed', function ()
    if not has_parser('javascript') then skip 'no javascript parser' end
    local par = require 'cartograph.parallel'
    local root = vim.fn.tempname()
    vim.fn.mkdir(root, 'p')
    -- NOT `*.min.js`: the name says nothing, the CONTENT says bundle. This is
    -- the class the parent's name scan cannot see and only a worker finds.
    vim.fn.writefile({ 'var a=1;' .. string.rep('/*x*/', 1200) .. 'var b=2;' },
        root .. '/vendor.js')
    vim.fn.writefile({ 'export function real(x) { return x + 1; }' },
        root .. '/real.js')
    local seq = ts.extract(root)
    local function unset(d)
        local t = {}
        for _, f in ipairs(d.unparsed or {}) do t[#t + 1] = f end
        table.sort(t)
        return t
    end
    local su = unset(seq)
    eq(1, #su, 'serial finds the content-detected bundle')
    -- ⚠ BATCH MUST COME DOWN OR THERE ARE NO WORKERS AT ALL. `nw` is
    -- min(workers, ceil(#files / BATCH)), and `nw < 2` falls straight back to
    -- serial `ts.extract` — so a two-file root with the default BATCH of 48
    -- exercises the parent path and the merge never runs. The first version of
    -- this test did exactly that: it passed with the merge arm DELETED, which is
    -- a fence that cannot fire on the bug it was written for.
    local got, batch = nil, par.BATCH
    par.BATCH = 1
    par.extract(root, { workers = 2, on_done = function (d) got = d end })
    vim.wait(120000, function () return got ~= nil end, 50)
    par.BATCH = batch
    ok(got, 'parallel finished')
    eq(su, unset(got), 'and the PARALLEL merge carries the worker s finding too')
    -- ...and the two halves of the fact agree, which is the invariant that was
    -- false in parallel: the list and the node flags must name the same files.
    local flagged = {}
    for _, n in ipairs(got.nodes or {}) do
        if n.unparsed and n.file then flagged[#flagged + 1] = n.file end
    end
    table.sort(flagged)
    eq(unset(got), flagged, 'the frontier LIST and the node FLAGS agree')
    vim.fn.delete(root, 'rf')
end)

test('parallel audit: a slice-locally settled return chain re-derives', function ()
    if not has_parser('java') then skip 'no java parser' end
    local par = require 'cartograph.parallel'
    local gd = require 'cartograph.graphdiff'
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    local function put(f, t)
        local fd = assert(io.open(root .. '/' .. f, 'w')); fd:write(t); fd:close()
    end
    -- the failing slice shape, pinned EXPLICITLY (the spawn path's slices
    -- depend on mtime ordering — in-process slices make it deterministic).
    -- The chain call must settle VIA THE ROUNDS inside its slice, which
    -- requires `tally` to be name-AMBIGUOUS in-slice (B and C both define
    -- it — else the main loop tail-resolves first and never touches rt):
    -- rounds settle by exact type, the audit nulls the inferred
    -- resolution, and relink can only re-derive from the KEPT rt
    -- provenance (the name is ambiguous globally too — no tail rescue).
    -- When settle cleared rt, this edge was lost (probe-verified).
    put('A.java', 'public class A {\n    public B make() { return new B(); }\n'
        .. '    public int go() { return make().tally(); }\n}\n')
    put('B.java', 'public class B {\n    public int tally() { return 1; }\n}\n')
    put('C.java', 'public class C {\n    public int tally() { return 3; }\n}\n')
    put('D.java', 'public class D {\n    public int other() { return 4; }\n}\n')
    local seq = ts.extract(root)
    local fileset = ts.list_files(root)
    local acc = { schema = 1, root = root, provider = 'treesitter',
        nodes = {}, edges = {}, calls = {}, stamps = {}, extends = {} }
    for _, slice in ipairs({ { 'A.java', 'B.java', 'C.java' }, { 'D.java' } }) do
        local chunk = ts.extract(root, { files = slice, fileset = fileset,
            skip_idpass = true })
        for _, n in ipairs(chunk.nodes) do acc.nodes[#acc.nodes + 1] = n end
        for _, e in ipairs(chunk.edges) do acc.edges[#acc.edges + 1] = e end
        for _, c in ipairs(chunk.calls or {}) do acc.calls[#acc.calls + 1] = c end
        for _, x in ipairs(chunk.extends or {}) do
            acc.extends[#acc.extends + 1] = x
        end
    end
    par.audit(acc)
    ts.relink(acc)
    -- the id pass ran in seq but was skipped per-slice; diff CALLS + the
    -- ref/reg edge multiset the audit+relink own (use edges are phase 2)
    local function no_use(data)
        local out = { nodes = data.nodes, calls = data.calls, edges = {} }
        for _, e in ipairs(data.edges) do
            if e.kind ~= 'use' and e.kind ~= 'reg' then
                out.edges[#out.edges + 1] = e
            end
        end
        return out
    end
    local d = gd.diff(no_use(seq), no_use(acc))
    ok(gd.empty(d), 'audited+relinked == sequential per-item: '
        .. table.concat(gd.report(d, { limit = 5 }), ' | '))
    vim.fn.delete(root, 'rf')
end)

test('mention index: globals reconcile in UNCHANGED files, both ways', function ()
    if not has_parser('lua') then skip 'no lua parser' end
    local cache = require 'cartograph.cache'
    local root = vim.fn.tempname()
    vim.fn.mkdir(root .. '/sub', 'p')
    local function write(rel, text)
        local fd = assert(io.open(root .. '/' .. rel, 'w'))
        fd:write(text)
        fd:close()
    end
    -- alpha MENTIONS shiny; nothing defines it yet
    write('a.lua', 'local function alpha(x)\n  return x + #shiny\nend\n')
    write('sub/b.lua', 'local function beta(y)\n  return y\nend\n')
    cache.save(ts.extract(root))
    local function edge_alpha_shiny(data)
        local alpha, shiny = nil, {}
        for _, n in ipairs(data.nodes) do
            if n.name == 'alpha' then alpha = n end
            if n.name == 'shiny' then shiny[n.id] = true end
        end
        for _, e in ipairs(data.edges) do
            if e.kind == 'use' and alpha and e.from == alpha.id
                and shiny[e.to] then return true end
        end
        return false
    end

    -- 0 -> 1: an EDIT ELSEWHERE creates the global; alpha's file is
    -- untouched, yet its inbound use edge must appear
    -- (a GLOBAL: a lua `local` is its chunk's only, and never the target of another file's mention — CART-1473)
    write('sub/b.lua', 'shiny = {}\n\nlocal function beta(y)\n'
        .. '  return y\nend\n')
    local warm = cache.open(root)
    ok(edge_alpha_shiny(warm), 'inbound use edge appeared in unchanged file')
    -- the reconciliation's dirty accounting persisted a.lua's new edge:
    -- a fresh load must see it too
    ok(edge_alpha_shiny(cache.load(root)),
        'reconciled edge survived the O(diff) save')

    -- 1 -> 2: a second definition makes the name ambiguous; the edge
    -- that only uniqueness justified must disappear
    write('c.lua', 'shiny = 1\n')
    local warm2 = cache.open(root)
    ok(not edge_alpha_shiny(warm2),
        'ambiguity retracted the inferred use edge')

    cache.wipe(root)
    vim.fn.delete(root, 'rf')
end)

test('incremental cache: warm open re-extracts only the diff', function ()
    if not has_parser('lua') then skip 'no lua parser' end
    local cache = require 'cartograph.cache'
    local root = vim.fn.tempname()
    vim.fn.mkdir(root .. '/sub', 'p')
    local function write(rel, text)
        local fd = assert(io.open(root .. '/' .. rel, 'w'))
        fd:write(text)
        fd:close()
    end
    -- (registry a GLOBAL: a lua `local` never reaches another file — CART-1473)
    write('a.lua', 'registry = {}\n\nlocal function alpha(x)\n'
        .. '  return beta(x)\nend\n')
    -- beta is a GLOBAL: a.lua calls it by bare name from another file, and since
    -- CART-0230 that only resolves when the def is actually reachable from there
    write('sub/b.lua', 'function beta(y)\n  return y * 2 + #registry\nend\n')
    write('extra.lua', 'local function gamma()\n  return 1\nend\n')
    cache.save(ts.extract(root))

    -- untouched tree: pure warm open, no extraction
    local warm, note = cache.open(root)
    ok(warm, 'cache hit')
    ok(note:match('unchanged'), tostring(note))

    -- edit one file, delete another; only the diff re-extracts
    write('sub/b.lua', 'function beta(y)\n  return y * 3 + #registry\nend\n'
        .. '\nlocal function brand_new(z)\n  return z\nend\n')
    vim.fn.delete(root .. '/extra.lua')
    local warm2, note2 = cache.open(root)
    ok(note2:match('1 re%-extracted, 1 deleted'), tostring(note2))
    local byname = {}
    for _, n in ipairs(warm2.nodes) do byname[n.name] = n end
    ok(byname.brand_new, 'edited file re-extracted')
    -- GLOBAL reconciliation: the refreshed file reads a var defined in
    -- ANOTHER file — its use edge must survive the splice (the id pass
    -- re-runs at global scope, not against the mini's one-file index)
    local use
    for _, e in ipairs(warm2.edges) do
        if e.kind == 'use' and e.from == byname.beta.id
            and e.to == byname.registry.id then use = true end
    end
    ok(use, 'cross-file global use edge survived the warm open')
    ok(byname.gamma == nil, 'deleted file gone from the graph')
    ok(warm2.stamps['extra.lua'] == nil, 'and from the stamps')
    -- the cross-file edge survived the splice
    local edge
    for _, e in ipairs(warm2.edges) do
        if e.kind == 'ref' and e.from == byname.alpha.id
            and e.to == byname.beta.id then edge = true end
    end
    ok(edge, 'alpha -> beta intact after warm open')
    -- O(diff) save honesty: the shards on disk must reproduce the
    -- in-memory graph exactly (dirty accounting missed nothing)
    local function graph_keys(d)
        local ids, eks, cks = {}, {}, {}
        for _, n in ipairs(d.nodes) do ids[#ids + 1] = n.id end
        for _, e in ipairs(d.edges) do
            eks[#eks + 1] = e.kind .. '|' .. e.from .. '|' .. e.to
        end
        for _, c in ipairs(d.calls) do
            cks[#cks + 1] = ('%s|%d|%s|%s'):format(c.file, c.line,
                c.callee, tostring(c.to))
        end
        table.sort(ids); table.sort(eks); table.sort(cks)
        return { ids = ids, edges = eks, calls = cks, names = d.names }
    end
    eq(graph_keys(warm2), graph_keys(cache.load(root)))
    -- deletion was a TOMBSTONE: the manifest omits extra.lua (load above
    -- already proved gamma is gone) but its shard file still exists —
    -- reclaiming is gc's job, off the hot path
    local dir = cache.path(root)
    local gshard = dir .. '/' .. ('extra.lua'):gsub('[/\\:]', '%%') .. '.bin'
    ok(vim.uv.fs_stat(gshard) ~= nil, 'tombstoned shard still on disk')
    ok(cache.gc(root, { sync = true }) >= 1, 'gc reclaimed it')
    ok(vim.uv.fs_stat(gshard) == nil, 'shard gone after gc')
    eq(graph_keys(warm2), graph_keys(cache.load(root)))

    -- background save: same bytes, written off the hot path
    cache.wipe(root)
    cache.save_bg(warm2)
    vim.wait(10000, function () return not cache.saving(root) end, 10)
    ok(not cache.saving(root), 'background save completed')
    eq(graph_keys(warm2), graph_keys(cache.load(root)))

    -- a corrupted SHARD costs exactly its own file: it re-extracts
    -- (extraction is pure, so the repair is exact), the rest stays warm
    local bshard = dir .. '/' .. ('sub/b.lua'):gsub('[/\\:]', '%%') .. '.bin'
    local bfd = assert(io.open(bshard, 'wb'))
    bfd:write('not a shard at all')
    bfd:close()
    local fixed, fnote = cache.open(root)
    ok(fixed and fnote:match('1 corrupted shard'), tostring(fnote))
    eq(graph_keys(warm2), graph_keys(fixed))

    -- a corrupted MANIFEST misses the whole cache — cold, never wrong
    local mfd = assert(io.open(dir .. '/manifest.bin', 'wb'))
    mfd:write('garbage')
    mfd:close()
    ok(cache.open(root) == nil, 'bad manifest reads as a miss')
    cache.save(fixed) -- restore for the assertions below

    -- the update was saved back: a third open is fully warm again
    local warm3, note3 = cache.open(root)
    ok(note3:match('unchanged'), tostring(note3))
    local has_new = false
    for _, n in ipairs(warm3.nodes) do
        if n.name == 'brand_new' then has_new = true end
    end
    ok(has_new, 'updated graph persisted')

    -- past the diff limit the cache steps aside: a warm open must never
    -- lose to the (parallel, streaming) cold path
    write('a.lua', 'local registry = {}\n\nlocal function alpha(x)\n'
        .. '  return beta(x) + 1\nend\n')
    require('cartograph.config').cache_max_diff = 0
    local w4, n4 = cache.open(root)
    require('cartograph.config').cache_max_diff = nil
    ok(w4 == nil and n4:match('cold extract'), tostring(n4))

    cache.wipe(root)
    vim.fn.delete(root, 'rf')
end)

test('async cache: load_async / open_async match the blocking path exactly', function ()
    if not has_parser('lua') then skip 'no lua parser' end
    local cache = require 'cartograph.cache'
    local root = vim.fn.tempname()
    vim.fn.mkdir(root .. '/sub', 'p')
    local function write(rel, text)
        local fd = assert(io.open(root .. '/' .. rel, 'w')); fd:write(text); fd:close()
    end
    -- cross-file edges + a global use, so the shards carry real structure
    write('a.lua', 'local registry = {}\n\nlocal function alpha(x)\n  return beta(x) + #registry\nend\n')
    write('sub/b.lua', 'local function beta(y)\n  return y * 2\nend\n')
    write('c.lua', 'local function gamma()\n  return 1\nend\n')
    cache.save(ts.extract(root))

    local function graph_keys(d)
        local ids, eks, cks = {}, {}, {}
        for _, n in ipairs(d.nodes) do ids[#ids + 1] = n.id end
        for _, e in ipairs(d.edges) do eks[#eks + 1] = e.kind .. '|' .. e.from .. '|' .. e.to end
        for _, c in ipairs(d.calls) do
            cks[#cks + 1] = ('%s|%d|%s|%s'):format(c.file, c.line, c.callee, tostring(c.to))
        end
        table.sort(ids); table.sort(eks); table.sort(cks)
        return { ids = ids, edges = eks, calls = cks, names = d.names }
    end

    -- load_async == load (deterministic sorted concat, just spread over ticks)
    local sync = cache.load(root)
    local async, chunks
    local roster = cache.load_async(root, function () chunks = (chunks or 0) + 1 end,
        function (d) async = d end)
    ok(type(roster) == 'table' and #roster == 3, 'roster returned synchronously')
    ok(vim.wait(5000, function () return async ~= nil end, 20), 'load_async completed')
    eq(graph_keys(sync), graph_keys(async))

    -- open_async == open: same graph, same note shape. Small corpus, but the
    -- streamed path is size-independent — force it directly.
    local stubbed, done, onote
    local started = cache.open_async(root, {
        on_stub = function (files) stubbed = #files end,
        on_chunk = function () end,
        on_done = function (d, n) done = d; onote = n end,
    })
    ok(started == true, 'open_async committed to warm')
    ok(stubbed == 3, 'on_stub fired synchronously with the roster')
    ok(vim.wait(5000, function () return done ~= nil end, 20), 'open_async completed')
    ok(onote:match('unchanged'), tostring(onote))
    eq(graph_keys(cache.load(root)), graph_keys(done))

    -- a changed file streams through open_async too: the splice runs on
    -- completion, same as the sync open
    write('sub/b.lua', 'local function beta(y)\n  return y * 3\nend\n\nlocal function nu(z)\n  return z\nend\n')
    local done2, onote2
    cache.open_async(root, {
        on_stub = function () end, on_chunk = function () end,
        on_done = function (d, n) done2 = d; onote2 = n end,
    })
    ok(vim.wait(5000, function () return done2 ~= nil end, 20), 'streamed warm w/ diff completed')
    ok(onote2:match('1 re%-extracted'), tostring(onote2))
    local hasnu = false
    for _, n in ipairs(done2.nodes) do if n.name == 'nu' then hasnu = true end end
    ok(hasnu, 'streamed splice re-extracted the changed file')
    eq(graph_keys(done2), graph_keys(cache.load(root)))

    cache.wipe(root)
    vim.fn.delete(root, 'rf')
end)

test('async cache: a multi-tick load closes once (no double-close race)', function ()
    if not has_parser('lua') then skip 'no lua parser' end
    local cache = require 'cartograph.cache'
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    -- >256 files, so load_async spans multiple 256-shard ticks — the case where
    -- schedule_wrap queued extra callbacks and the done branch double-closed the
    -- timer (handle already closing) + fired on_done twice
    for i = 1, 260 do
        local fd = assert(io.open(('%s/m%03d.lua'):format(root, i), 'w'))
        fd:write(('local M = {}\nfunction M.f%d() return %d end\nreturn M\n'):format(i, i))
        fd:close()
    end
    cache.save(ts.extract(root))

    local dones, chunks = 0, 0
    local roster = cache.load_async(root, function () chunks = chunks + 1 end,
        function () dones = dones + 1 end)
    ok(type(roster) == 'table' and #roster == 260, 'roster of 260 returned')
    ok(vim.wait(6000, function () return dones > 0 end, 20), 'load_async completed')
    vim.wait(300) -- let any stray queued callbacks fire; the latch must drop them
    eq(1, dones)  -- exactly once, despite spanning multiple ticks
    ok(chunks >= 1, 'streamed across ticks (on_chunk fired)')
    cache.wipe(root)
    vim.fn.delete(root, 'rf')
end)

test('python: class-qualified methods, stdlib gate, decorator cbarg', function ()
    if not has_parser('python') then skip 'no python parser' end
    local data = ts.extract(vim.fn.getcwd() .. '/tests/fixtures/pyproj')
    store.ingest(data)
    local byname = {}
    for _, n in ipairs(data.nodes) do byname[n.name] = n end
    -- methods carry their class
    ok(byname['Basket.all'] and byname['Basket.all'].kind == 'method',
        'qualified method name')
    ok(byname['Basket.add_line'], 'qualified method name (2)')
    -- the stdlib gate: report's basket.all() must NOT absorb into
    -- Basket.all (the django-oscar lesson: .all() is ORM vocabulary)
    for _, c in ipairs(data.calls) do
        if c.fn == byname.report.id and c.callee:find('all') then
            ok(c.to == nil, '.all() left unresolved, not absorbed: '
                .. tostring(c.to))
        end
    end
    -- a called decorator registers its function: not dead. CART-0703 split the
    -- flag — a DECLARATION MARKER lands on `registered` (liveness) and must NOT
    -- land on `cbarg`, which gates same-file resolution priority.
    ok(byname.track_view and byname.track_view.registered,
        '@receiver(...) marks the fn framework-invoked')
    ok(not (byname.track_view and byname.track_view.cbarg),
        'and does NOT take the resolution flag: a decorator is not evidence in a name contest')
    local dead = require('cartograph.lint').run(store,
        { only = { ['dead-function'] = true } })
    for _, f in ipairs(dead) do
        ok(not f.message:find('track_view'), 'receiver not dead-listed')
    end
end)

test('monorepo: the workspace package scopes js bare names', function ()
    if not has_parser('javascript') then skip 'no javascript parser' end
    local data = ts.extract(vim.fn.getcwd() .. '/tests/fixtures/monoproj')
    store.ingest(data)
    local byid = {}
    for _, n in ipairs(data.nodes) do byid[n.id] = n end
    local a_norm = 'packages/alpha/src/index.js::normalize@0'
    local b_norm = 'packages/beta/src/index.js::normalize@0'
    ok(byid[a_norm] and byid[b_norm], 'both normalize defs present')
    -- runAlpha's normalize binds to ALPHA's (same file beats everything);
    -- the cross-package twin gains nothing from alpha
    local runA = 'packages/alpha/src/index.js::runAlpha@4'
    local hits = {}
    for _, e in ipairs(data.edges) do
        if e.kind == 'ref' and e.from == runA then hits[e.to] = true end
    end
    ok(hits[a_norm], 'runAlpha -> alpha normalize')
    ok(not hits[b_norm], 'beta normalize untouched from alpha')
    -- publishPkg is unique WORKSPACE-wide but lives in beta: alpha's bare
    -- call must NOT cross the package boundary (import linking is not
    -- name matching)
    ok(not hits['packages/beta/src/index.js::publishPkg@4'],
        'bare name does not cross packages')
    local pub_callers = store.usedby['packages/beta/src/index.js::publishPkg@4']
    ok(pub_callers == nil or #pub_callers == 1,
        'publishPkg callers stay in beta')
end)

test('ruby: qualified defs, file-scoped bare calls, honest frontiers', function ()
    if not has_parser('ruby') then skip 'no ruby parser' end
    local data = ts.extract(vim.fn.getcwd() .. '/tests/fixtures/rubyproj')
    store.ingest(data)
    local byname = {}
    for _, n in ipairs(data.nodes) do byname[n.name] = n end
    -- instance vs singleton qualification
    ok(byname['Owner#full_name'], 'instance method: Owner#full_name')
    ok(byname['Owner.find_by_city'], 'singleton method: Owner.find_by_city')
    ok(byname.helper and byname.helper.kind == 'function', 'top-level def')
    -- same-file bare call links (self dispatch within the file)
    local hits = {}
    for _, e in ipairs(data.edges) do
        if e.kind == 'ref' and e.from == byname['Owner#full_name'].id then
            hits[(store.node(e.to) or {}).name] = true
        end
    end
    ok(hits['Owner#build_name'], 'full_name -> build_name (same file)')
    ok(hits['Owner#first_part'], 'full_name -> first_part')
    -- build_name exists in BOTH files: cross-file bare stays a frontier
    -- (Visits#build_name gains no callers from owner.rb)
    eq(nil, store.usedby[byname['Visits#build_name'].id])
    -- require_relative resolves
    ok(vim.tbl_contains(store.imports_out['owner.rb'] or {}, 'visits.rb'),
        'require_relative resolved')
end)

-- CART-0701. java's cbarg_def accepted tree-sitter's `annotation` (an
-- annotation WITH ARGUMENTS) and not `marker_annotation` (a bare one), so
-- @Scheduled(fixedRate = 1000) registered and @Test did not — a false deletion
-- licence on code only a reflective framework reaches. The arms live in ONE
-- FILE deliberately: the whole claim is that methods differing only in the
-- annotation above them get different verdicts, and split across roots the
-- discrimination could not be asserted at all.
--
-- @Deprecated IS THE LOAD-BEARING GUARD. The obvious fix — accept
-- marker_annotation the way annotation is accepted — turns the @Test row green
-- AND this row wrong, and a test that only checked the failing row would
-- certify it. Same trap as the 41-candidate arm in CART-0670.
-- CART-0674. A method that implements a declared interface member, or overrides
-- one its superclass declares, is reached THROUGH THE SUPERTYPE: a caller holding
-- a `Validator` writes `v.check()`, the name graph binds that to
-- `Validator::check`, and the implementation reads callerless while being the only
-- thing that can run. 91 of 164 surviving false `absent` verdicts on an 8k-file
-- Spring monorepo sat here, 68 of them literally @Override.
--
-- THE FOUR GUARDS ARE THE FIXTURE, and the arity row is the sharp one: the alibi
-- must key on THIS CLASS'S OWN clause resolved to a DECLARED MEMBER, never on
-- "some supertype in the corpus declares this name". Mirrors
-- cartograph-design/examples/negative/java-liveness.
test('java: an inheritance-contract member gets an alibi, four look-alikes do not', function ()
    if not has_parser('java') then skip 'no java parser' end
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    local function put(name, lines)
        local fd = assert(io.open(root .. '/' .. name, 'w'))
        fd:write(table.concat(lines, '\n')); fd:close()
    end
    put('Validator.java', {
        'package com.example.inv;',
        'interface Validator { void check(String s); }' })
    put('Marker.java', {
        'package com.example.inv;',
        -- a MARKER interface declares no members, so it can alibi nothing
        'interface Marker { }' })
    put('PartialImpl.java', {
        'package com.example.inv;',
        'class PartialImpl implements Validator {',
        '    @Override public void check(String s) { }',       -- THE CONTRACT MEMBER
        '    void check() { }',                                -- SAME NAME, WRONG ARITY
        '    private void helper() { }',                       -- in no contract
        '}' })
    put('LookAlike.java', {
        'package com.example.inv;',
        -- matches Validator::check exactly, but implements NOTHING
        'class LookAlike { public void check(String s) { } }' })
    put('MarkerOnly.java', {
        'package com.example.inv;',
        'class MarkerOnly implements Marker { void strayValue() { } }' })
    local data = ts.extract(root)
    vim.fn.delete(root, 'rf')
    store.ingest(data)
    local ali = lint.alibi(store)
    -- (name, arity) -> the contract alibi's evidence, or nil
    local function contract(nm, arity)
        for _, n in ipairs(data.nodes) do
            if n.name == nm and #(n.params or {}) == arity then
                for _, a in ipairs(ali(n).alibis) do
                    if a.kind == 'inheritance-contract' then return a end
                end
                return nil
            end
        end
        return 'NO SUCH NODE'
    end
    local hit = contract('PartialImpl::check', 1)
    ok(type(hit) == 'table', 'the contract member is alibied: ' .. vim.inspect(hit))
    eq('implements', hit.evidence.via)
    eq('Validator', hit.evidence.supertype)
    eq('Validator::check', hit.evidence.member)
    eq('matched', hit.tier, 'name+arity is a MATCH — the types are unchecked')
    -- THE GUARDS. Each is a different way the premise could over-reach.
    eq(nil, contract('PartialImpl::check', 0), 'wrong ARITY is not contract membership')
    eq(nil, contract('PartialImpl::helper', 0), 'a member in no contract stays dead')
    eq(nil, contract('LookAlike::check', 1), 'a look-alike implementing NOTHING stays dead')
    eq(nil, contract('MarkerOnly::strayValue', 0), 'a MARKER interface declares no members')
end)

-- CART-0714. THE REVERSE: a supertype member is kept alive by its IMPLEMENTORS — deleting the declaration breaks
-- the @Override beneath it. Measured on elasticsearch libs: 307 of 1,558 dead-function findings were such members
-- (their only alibi). The guards are the fixture, mirroring the forward test above: no implementor stays dead,
-- a different arity is not an implementor.
test('java: a supertype member is alibied by its implementor; an orphan and a wrong-arity look-alike are not', function ()
    if not has_parser('java') then skip 'no java parser' end
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    local function put(name, lines)
        local fd = assert(io.open(root .. '/' .. name, 'w'))
        fd:write(table.concat(lines, '\n')); fd:close()
    end
    put('Validator.java', { 'package com.example.inv;', 'interface Validator { void check(String s); }' })
    put('Orphan.java', { 'package com.example.inv;', 'interface Orphan { void neverInvoked(); }' })
    put('Runner.java', { 'package com.example.inv;', 'interface Runner { void run(int x); }' })
    put('Impl.java', {
        'package com.example.inv;',
        'class Impl implements Validator, Runner {',
        '    @Override public void check(String s) { }',   -- implements Validator::check
        '    public void run() { }',                        -- NOT Runner::run: arity 0 vs 1
        '}' })
    local data = ts.extract(root)
    vim.fn.delete(root, 'rf')
    store.ingest(data)
    local ali = lint.alibi(store)
    local function contract(nm, arity)
        for _, n in ipairs(data.nodes) do
            if n.name == nm and #(n.params or {}) == arity then
                for _, a in ipairs(ali(n).alibis) do
                    if a.kind == 'inheritance-contract' then return a end
                end
                return nil
            end
        end
        return 'NO SUCH NODE'
    end
    local hit = contract('Validator::check', 1)
    ok(type(hit) == 'table', 'the declaration is kept alive by its implementor: ' .. vim.inspect(hit))
    eq('implemented-by', hit.evidence.via)
    eq('Impl', hit.evidence.subtype)
    eq('Impl::check', hit.evidence.member)
    eq('matched', hit.tier)
    eq(nil, contract('Orphan::neverInvoked', 0), 'NO implementor: the member stays dead')
    eq(nil, contract('Runner::run', 1), 'an implementor of a DIFFERENT ARITY is not an implementor')
end)

test('java: a registering marker annotation is cbarg, an inert one is not', function ()
    if not has_parser('java') then skip 'no java parser' end
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    -- package-private throughout: provably_dead returns early on
    -- `n.exported ~= false`, so `public` would never reach the annotation
    -- question at all.
    local fd = assert(io.open(root .. '/Registry.java', 'w'))
    fd:write(table.concat({
        'package com.example.svc;',
        'public class Registry {',
        '    void calledFromMain() { System.out.println("x"); }',
        '    @Test void markerRegistered() { System.out.println("x"); }',
        '    @org.junit.jupiter.api.Test void qualifiedMarker() { System.out.println("x"); }',
        '    @Scheduled(fixedRate = 1000) void argsRegistered() { System.out.println("x"); }',
        '    @Deprecated void markerInert() { System.out.println("x"); }',
        '    @Override void overrideInert() { System.out.println("x"); }',
        '    void plainDead() { System.out.println("x"); }',
        -- CART-0720: the ARGUMENT-CARRYING form asked the same name question.
        '    @Test(expected = RuntimeException.class) void argsTest() { System.out.println("x"); }',
        '    @Deprecated(since = "8.0") void argsInert() { System.out.println("x"); }',
        '    @SuppressWarnings("unchecked") void argsSuppress() { System.out.println("x"); }',
        '}',
    }, '\n'))
    fd:close()
    local fm = assert(io.open(root .. '/Main.java', 'w'))
    fm:write(table.concat({
        'package com.example.svc;',
        'public class Main {',
        '    public static void main(String[] a) { new Registry().calledFromMain(); }',
        '}',
    }, '\n'))
    fm:close()
    local data = ts.extract(root)
    vim.fn.delete(root, 'rf')
    local byname = {}
    for _, n in ipairs(data.nodes) do byname[n.name] = n end
    -- CART-0703: the annotation verdict is `registered`, not `cbarg`
    local function cbarg(m)
        local n = byname['Registry::' .. m]
        ok(n, 'method extracted: ' .. m)
        ok(not (n and n.cbarg), 'no annotation may set the RESOLUTION flag: ' .. m)
        return n and n.registered or false
    end
    -- the flip: a bare @Test hands the method to the JUnit engine
    ok(cbarg('markerRegistered'), '@Test marker = registered')
    -- the name may be QUALIFIED at the use site; match the last segment
    ok(cbarg('qualifiedMarker'), '@org.junit.jupiter.api.Test = registered')
    -- unmoved: the structural premise still holds for the args form
    ok(cbarg('argsRegistered'), '@Scheduled(...) = registered')
    -- THE GUARDS. @Deprecated and @Override are RUNTIME and SOURCE retained
    -- respectively and neither registers anything, so no retention rule could
    -- separate them from @Test — only the name can.
    ok(not cbarg('markerInert'), '@Deprecated marker = NOT registered')
    ok(not cbarg('overrideInert'), '@Override marker = NOT registered')
    ok(not cbarg('plainDead'), 'no annotation = NOT registered')
    -- CART-0720. The two node types must answer the SAME question, because the
    -- split between them is a grammar fact about parentheses and nothing else.
    ok(cbarg('argsTest'), '@Test(expected = ...) = registered, like the marker')
    -- *** THE GUARD THIS TICKET EXISTS FOR ***
    ok(not cbarg('argsInert'), '@Deprecated(since = "8.0") = STILL not registered')
    ok(not cbarg('argsSuppress'), '@SuppressWarnings("unchecked") = NOT registered')
end)

test('java: class-qualified, annotation cbarg, public exported', function ()
    if not has_parser('java') then skip 'no java parser' end
    local data = ts.extract(vim.fn.getcwd() .. '/tests/fixtures/javaproj')
    store.ingest(data)
    local byname = {}
    for _, n in ipairs(data.nodes) do byname[n.name] = n end
    -- methods qualify with `::` (php-style, also Java's own method-ref syntax)
    ok(byname['PetController::listPets'], 'class-qualified method')
    -- @GetMapping("/pets") registers the handler: cbarg, not dead
    ok(byname['PetController::listPets'].registered, 'annotation with args = registered')
    ok(not byname['PetController::render'].registered, 'plain method not registered')
    -- CART-0703: neither takes the resolution flag
    ok(not byname['PetController::listPets'].cbarg,
        '@GetMapping does not withdraw the handler from same-file priority')
    ok(byname['VisitService::count'].exported, 'public = exported')
    ok(not byname['PetController::render'].exported, 'private not exported')
    local function refs_of(nm)
        local hits = {}
        for _, e in ipairs(data.edges) do
            if e.kind == 'ref' and e.from == byname[nm].id then
                hits[(store.node(e.to) or {}).name] = true
            end
        end
        return hits
    end
    -- render() bare -> implicit this -> PetController::render (same class);
    -- visits.count() -> field typed VisitService -> VisitService::count
    local lp = refs_of('PetController::listPets')
    ok(lp['PetController::render'], 'listPets -> render (implicit this)')
    ok(lp['VisitService::count'], 'listPets -> count (typed field receiver)')
    -- BLOCK-SCOPE receiver: a local typed by its declaration resolves through
    -- the block symbol table (the memoized jvt block branch)
    local tl = refs_of('PetController::tally')
    ok(tl['VisitService::count'], 'tally -> count (typed block local)')
    -- SHADOW WALK-OUT, resolve-but-mark (scope-model step 2): a local whose
    -- type java_base_type cannot name (an array, Integer[] -> nil; it was
    -- Map.Entry<...>, which CART-1963 names as the JDK's)
    -- must NOT terminate the walk — the shadowed typed FIELD still resolves
    -- (recall kept), but the qualification was a GUESS, so the call carries a
    -- hedge and the edge is capped at ~ even where the name-match is
    -- same-file confident.
    local sh = refs_of('PetController::shadowedTally')
    ok(sh['VisitService::count'], 'shadowedTally -> count (nil-type shadow walks out)')
    local function call_of(fnname, callee)
        for _, c in ipairs(data.calls) do
            if c.fn == byname[fnname].id and c.callee == callee then return c end
        end
    end
    ok(call_of('PetController::shadowedTally', 'count').hedge, 'walk-out call is hedged')
    eq('shadow-walkout', call_of('PetController::shadowedTally', 'count').hedge.rule)
    ok(not call_of('PetController::tally', 'count').hedge, 'plain typed local: no hedge')
    -- the tier flip the hedge exists for: Counter lives in the SAME file, so
    -- the name-match alone would be confident — the edge must still be ~
    local function edge_of(fromname, toname)
        for _, e in ipairs(data.edges) do
            if e.kind == 'ref' and e.from == byname[fromname].id
                and e.to == byname[toname].id then return e end
        end
    end
    local sfe = edge_of('PetController::shadowedSameFile', 'Counter::count')
    ok(sfe, 'shadowedSameFile -> Counter::count (same-file walk-out)')
    ok(sfe.inferred, 'hedged qualification caps a same-file match at ~')
    -- RETURN-TYPE ROUNDS (graph-VM MVP): chained receivers and
    -- initializer-typed locals resolve through the callee's declared-return
    -- summary (n.ret), settled after plain resolution
    local ch = refs_of('PetController::chained')
    ok(ch['PetController::service'], 'chained -> service (the determining call)')
    ok(ch['VisitService::count'], 'f().g(): g resolves via f\'s return type')
    ok(refs_of('PetController::viaVar')['VisitService::count'],
        'var x = f(); x.m(): init provenance + return round')
    ok(refs_of('PetController::viaNew')['VisitService::count'],
        'var x = new T(); x.m(): typed at the declarator')
    -- constructor call: new VisitService() -> VisitService::VisitService
    ok(byname['VisitService::VisitService'] == nil
        or byname['VisitService::VisitService'].kind == 'method', 'ctor shape ok')
    -- import resolves through the maven-layout suffix
    ok(vim.tbl_contains(
        store.imports_out['src/main/java/app/PetController.java'] or {},
        'src/main/java/app/VisitService.java'), 'import resolved')

    -- INHERITANCE: super_query populates the extends chain, and refused
    -- Class::m calls walk it to the defining ancestor.
    local lbl = refs_of('Owner::label')
    -- this.fullName() -> inherited from Person (this->Owner->Person)
    ok(lbl['Person::fullName'], 'this.fullName -> Person::fullName (inherited)')
    -- super.describe() -> resolved two hops up (Person->BaseEntity)
    ok(lbl['BaseEntity::describe'], 'super.describe -> BaseEntity::describe (2 hops)')

    -- TYPED RECEIVER crossing a package: owner (param typed Owner) resolves
    -- to Owner's methods in app.model from app.owner — the `::` scope fix.
    local show = refs_of('OwnerController::show')
    ok(show['Owner::addPet'], 'owner.addPet -> Owner::addPet (cross-package)')
    ok(show['Owner::label'], 'owner.label -> Owner::label (cross-package)')

    -- dead: only the genuinely dead private method
    local dead = require('cartograph.lint').run(store,
        { only = { ['dead-function'] = true } })
    eq(1, #dead)
    ok(dead[1].message:match('neverCalled'), dead[1].message)
end)

test('go: receiver-qualified methods, package scope, init entry, caps', function ()
    if not has_parser('go') then skip 'no go parser' end
    local data = ts.extract(vim.fn.getcwd() .. '/tests/fixtures/goproj')
    store.ingest(data)
    local byname = {}
    for _, n in ipairs(data.nodes) do byname[n.name] = n end
    ok(byname['Store.Total'] and byname['Store.Total'].kind == 'method',
        'receiver-qualified method')
    ok(byname.main.entry, 'main is entry')
    ok(byname.init.entry, 'init is runtime-invoked')
    -- capitalization is exportedness
    ok(byname.NewStore.exported, 'capitalized fn exported')
    ok(not byname.report.exported, 'lowercase fn not exported')
    -- main -> NewStore (module-path import + selector call), -> Total,
    -- -> report (bare, same package)
    local hits = {}
    for _, e in ipairs(data.edges) do
        if e.kind == 'ref' and e.from == byname.main.id then
            hits[(store.node(e.to) or {}).name] = true
        end
    end
    ok(hits.NewStore, 'main -> store.NewStore')
    ok(hits['Store.Total'], 'main -> Total')
    ok(hits.report, 'main -> report (package-scoped bare call)')
    -- import resolves through the module-path suffix
    ok(vim.tbl_contains(store.imports_out['main.go'] or {}, 'store/store.go'),
        'module-path import resolved')
    -- dead: only lonely (init's callee register has a caller)
    local dead = require('cartograph.lint').run(store,
        { only = { ['dead-function'] = true } })
    eq(1, #dead)
    ok(dead[1].message:match('lonely'), dead[1].message)
end)

test('rust: impl-qualified methods, crate scope, trait/test cbarg, pub', function ()
    if not has_parser('rust') then skip 'no rust parser' end
    local data = ts.extract(vim.fn.getcwd() .. '/tests/fixtures/rustproj')
    store.ingest(data)
    local byname = {}
    for _, n in ipairs(data.nodes) do byname[n.name] = n end
    -- impl methods carry their type; Engine::new resolves from boot
    ok(byname['Engine::new'] and byname['Engine::new'].kind == 'method',
        'impl-qualified method')
    ok(byname.boot and byname.boot.exported, 'pub fn marked exported')
    ok(not byname.helper.exported, 'private fn not exported')
    local hits = {}
    for _, e in ipairs(data.edges) do
        if e.kind == 'ref' and e.from == byname.boot.id then
            hits[(store.node(e.to) or {}).name] = true
        end
    end
    ok(hits['Engine::new'], 'boot -> Engine::new (scoped_identifier call)')
    ok(hits['Engine::speed'], 'boot -> Engine::speed (dotted method call)')
    ok(hits.helper, 'boot -> helper (bare call, same crate)')
    -- Display impl is trait-registered; #[test] is harness-invoked
    ok(byname['Engine::fmt'].registered, 'trait impl method marked dispatched')
    ok(byname.spins.registered, '#[test] fn marked harness-invoked')
    ok(not byname.spins.cbarg, 'CART-0703: #[test] is liveness, not a resolution tie-break')
    -- use crate::helper resolves to the file
    ok(vim.tbl_contains(store.imports_out['src/engine.rs'] or {}, 'src/lib.rs'),
        'crate:: import resolved')
    -- dead-function: only the genuinely lonely one
    local dead = require('cartograph.lint').run(store,
        { only = { ['dead-function'] = true } })
    eq(1, #dead)
    ok(dead[1].message:match('lonely'), dead[1].message)
end)

test('django loop: routes are entities, templates link, audit fires', function ()
    if not has_parser('python') then skip 'no python parser' end
    local data = ts.extract(vim.fn.getcwd() .. '/tests/fixtures/djproj')
    local dj = require('cartograph.django').attach(data)
    store.ingest(data)
    -- namespaced entities; same-file same-name = ONE route (overloads)
    eq(3, dj.routes)
    ok(store.node('route::shop:index') and store.node('route::shop:basket'),
        'route entities present')
    eq(0, #dj.duplicate)
    -- template joined the graph and linked; reverse() linked from code
    eq(1, dj.templates)
    local namers = store.var_usedby['route::shop:index'] or {}
    eq(2, #namers) -- the template AND redirect_home's reverse()
    -- the audit: ghost named but never registered; dead route unused
    eq(1, #dj.unregistered)
    eq('shop:ghost', dj.unregistered[1].name)
    eq({ 'shop:never-named' }, dj.unused)
    local findings = require('cartograph.lint').run(store,
        { only = { ['route-audit'] = true } })
    local blob = ''
    for _, f in ipairs(findings) do blob = blob .. f.message .. '\n' end
    ok(blob:match("'shop:ghost' is named here but never registered"), blob)
    ok(blob:match("'shop:never%-named' is registered but nothing names"), blob)
end)

test('symfony loop: yaml routes are entities, twig + code link, audit fires', function ()
    if not has_parser('php') then skip 'no php parser' end
    local data = ts.extract(vim.fn.getcwd() .. '/tests/fixtures/sfproj')
    local sf = require('cartograph.symfony').attach(data)
    store.ingest(data)
    -- leaf routes (a top-level key with a path) across config/routes.yaml
    -- AND config/routes/*.yaml become entities
    eq(6, sf.routes)
    ok(store.node('sfroute::blog_index') and store.node('sfroute::blog_show')
        and store.node('sfroute::blog_archive'), 'route entities present')
    eq(0, #sf.duplicate)
    -- controller links: our controllers wire (BlogController::index/__invoke,
    -- HomeController::home); the framework TemplateController is external
    eq(5, sf.controllers)
    eq(1, sf.external)
    -- the controller's ALIBI: BlogController::index is named by its route
    local idx
    for id, n in pairs(store.by_id) do
        if n.name == 'BlogController::index' then idx = id end
    end
    ok(idx and #(store.var_usedby[idx] or {}) == 1,
        'controller method is kept alive by its route')
    -- invokable controller resolves to __invoke
    local inv
    for id, n in pairs(store.by_id) do
        if n.name == 'BlogController::__invoke' then inv = id end
    end
    ok(inv and #(store.var_usedby[inv] or {}) == 1, 'invokable route -> __invoke')
    -- naming: twig path('blog_index') AND code generateUrl('blog_index')
    eq(2, #(store.var_usedby['sfroute::blog_index'] or {}))
    -- twig joined the graph; {% extends/include %} resolved to real files
    eq(4, sf.templates)
    local tmpl_edge = false
    for _, e in ipairs(data.edges) do
        if e.sf and e.from == 'templates/blog/index.html.twig'
            and e.to == 'templates/base.html.twig' then tmpl_edge = true end
    end
    ok(tmpl_edge, "{% extends 'base.html.twig' %} resolves to the file")
    -- the audit: ghost named in twig but never registered; dead routes unused
    eq(1, #sf.unregistered)
    eq('ghost_route', sf.unregistered[1].name)
    ok(vim.tbl_contains(sf.unused, 'orphan_route'), 'unreferenced route is dead surface')
    local findings = require('cartograph.lint').run(store,
        { only = { ['route-audit'] = true } })
    local blob = ''
    for _, f in ipairs(findings) do blob = blob .. f.message .. '\n' end
    ok(blob:match("'ghost_route' is named here but never registered"), blob)
    ok(blob:match('RouteNotFoundException'), 'symfony runtime symptom named')
    ok(blob:match("'orphan_route' is registered but nothing names"), blob)
end)

test('symfony: resource imports make discovery partial — no false unregistered', function ()
    local root = vim.fn.tempname()
    vim.fn.mkdir(root .. '/config/routes', 'p')
    vim.fn.mkdir(root .. '/templates', 'p')
    local function put(rel, body)
        local fd = assert(io.open(root .. '/' .. rel, 'w'))
        fd:write(body); fd:close()
    end
    -- one leaf route AND a resource import (the sylius pattern): the import
    -- pulls in routes we cannot enumerate, so discovery is PARTIAL
    put('config/routes.yaml', table.concat({
        'home:',
        '    path: /',
        'admin:',
        '    resource: "@SomeBundle/Resources/config/routing.yml"',
        '    prefix: /admin', '' }, '\n'))
    -- a twig naming a route only the unseen import could define
    put('templates/page.html.twig',
        '<a href="{{ path(\'admin_generated_index\') }}">x</a>\n')
    local data = ts.extract(root)
    local sf = require('cartograph.symfony').attach(data)
    ok(sf.partial, 'a resource import marks discovery partial')
    ok(sf.imports >= 1, 'the import is counted')
    eq(1, sf.routes) -- only the leaf `home` becomes an entity
    -- the would-be-unregistered ref is DISCLOSED as a count, never a warning
    eq(0, #sf.unregistered)
    ok(sf.unmatched >= 1, 'unmatched refs are disclosed as a count, not flagged')
    store.ingest(data)
    local findings = require('cartograph.lint').run(store,
        { only = { ['route-audit'] = true } })
    for _, f in ipairs(findings) do
        ok(not f.message:match('admin_generated_index'),
            'partial discovery does not cry wolf over generated routes')
    end
    vim.fn.delete(root, 'rf')
end)

test('ansible loop: handlers are entities, notify links, no-op audit fires', function ()
    if not has_parser('yaml') then skip 'no yaml parser' end
    local data = ts.extract(vim.fn.getcwd() .. '/tests/fixtures/ansproj')
    local a = require('cartograph.ansible').attach(data)
    store.ingest(data)
    eq(5, a.handlers)
    eq(6, a.links)
    eq(2, a.dynamic) -- "{{ handler_var }}" and "Remount {{ mount_point }}"
    -- a handler reachable ONLY by a templated notify's static prefix
    -- ("Remount {{ mp }}" -> listen "Remount /tmp") is NOT dead: honest
    -- analysis can't rule out the runtime trigger
    ok(not vim.tbl_contains(a.dead, 'remount tmp'),
        'a dynamic-prefix listener is not called dead')
    -- handlers are entities; notify is their ALIBI (who triggers them)
    ok(store.node('handler::restart sshd'), 'handler entity present')
    -- reload firewall: notify-two + anchored + aliased (anchor/alias resolved)
    eq(3, #(store.var_usedby['handler::reload firewall'] or {}))
    -- rotate logs is reached by its `listen:` topic, not its name
    eq(1, #(store.var_usedby['handler::rotate logs'] or {}))
    -- the killer audit: a typo'd notify names no handler = a silent no-op
    eq(1, #a.noop)
    eq('restart ssh', a.noop[1].name)
    eq({ 'never notified' }, a.dead)
    ok(vim.tbl_contains(vim.tbl_map(function (b) return b.target end, a.broken),
        'does_not_exist.yml'), 'missing include is flagged broken')
    -- include_tasks resolves to the real file (an import edge)
    local inc = false
    for _, e in ipairs(data.edges) do
        if e.an and e.kind == 'import' and e.from == 'tasks/main.yml'
            and e.to == 'tasks/sub.yml' then inc = true end
    end
    ok(inc, 'include_tasks resolves to the file')
    -- the lint surfaces the no-op and the broken include
    local findings = require('cartograph.lint').run(store,
        { only = { ['ansible-audit'] = true } })
    local blob = ''
    for _, f in ipairs(findings) do blob = blob .. f.message .. '\n' end
    ok(blob:match("notify 'restart ssh' names no handler"), blob)
    ok(blob:match("SILENT no%-op"), 'the no-op symptom is named')
    ok(blob:match("include target 'does_not_exist.yml' does not exist"), blob)
    -- variable graph: declared defaults become entities, references link,
    -- a default named nowhere is dead config (no undefined-var audit — vars
    -- come from inventory/facts/extra-vars, so absence proves nothing)
    eq(3, a.vars)
    ok(store.node('ansvar::ansproj_enabled'), 'declared default is an entity')
    ok(#(store.var_usedby['ansvar::ansproj_message'] or {}) >= 1,
        '{{ ansproj_message }} links to its declaration')
    eq({ 'ansproj_unused_flag' }, a.unused_vars)
    local vfindings = require('cartograph.lint').run(store,
        { only = { ['ansible-vars'] = true } })
    local vblob = ''
    for _, f in ipairs(vfindings) do vblob = vblob .. f.message .. '\n' end
    ok(vblob:match("'ansproj_unused_flag' is declared but referenced nowhere"),
        vblob)
end)

test('clone-merge: plan, refusals, apply, journal, byte-exact undo', function ()
    if not has_parser('lua') then skip 'no lua parser' end
    local refresh = require 'cartograph.refresh'
    local journal = require 'cartograph.journal'
    local cm = require 'cartograph.clonemerge'
    local root = vim.fn.tempname()
    vim.fn.mkdir(root .. '/sub', 'p')
    local function write(rel, text)
        local fd = assert(io.open(root .. '/' .. rel, 'w'))
        fd:write(text)
        fd:close()
    end
    local function readf(rel)
        local fd = assert(io.open(root .. '/' .. rel, 'r'))
        local t = fd:read('a')
        fd:close()
        return t
    end
    -- the twins are GLOBALS. The point of the fixture is the FOREIGN-REWRITE hazard
    -- (`callers in sub/b.lua will reference greet by name — verify it is visible
    -- there`), which needs b.lua's call to actually resolve into a.lua. Written as
    -- `local function salute`, CART-0230 now refuses that match — and is right to:
    -- a bare `salute(5)` in another file would have been a nil call at runtime, so
    -- the old fixture was asserting a hazard about an edge that never existed.
    local A = table.concat({
        'function greet(x)',
        '  local y = x + 1',
        '  return y * 2',
        'end',
        '',
        '-- twin docs: adhesion removes this line with the clone',
        'function salute(x)',
        '  local y = x + 1',
        '  return y * 2',
        'end',
        '',
        'local function caller_a()',
        '  return salute(3)',
        'end',
        '' }, '\n')
    local B = table.concat({
        'local function caller_b()',
        '  return salute(5)',
        'end',
        '' }, '\n')
    write('a.lua', A)
    write('sub/b.lua', B)
    store.ingest(ts.extract(root))
    root = store.data.root
    journal.wipe(root)
    -- a FUNCTION of that name first: after a move rebinds a moved local (CART-1146) its old file holds a VAR of the
    -- same name, and pairs() order would pick either
    local function byname(nm)
        local var
        for id, n in pairs(store.by_id) do
            if n.name == nm then
                if n.kind == 'function' or n.kind == 'method' then return id end
                var = var or id
            end
        end
        return var
    end

    -- the plan: salute is greet's witness twin; both callers rewrite;
    -- the cross-file one is a visibility hazard
    local plan, why = cm.plan(store, byname('greet'))
    ok(plan, tostring(why))
    eq(1, #plan.removed)
    eq('salute', plan.removed[1].name)
    eq(2, #plan.rewrites)
    eq(1, #plan.hazards)
    ok(plan.hazards[1]:match('sub/b.lua'), plan.hazards[1])

    -- staged transaction freezes refresh
    store.set_txn(plan)
    local s, w = refresh.file('a.lua')
    ok(not s and w:match('frozen'), tostring(w))

    -- CAS: the file moved since planning -> apply REFUSES
    local fd = assert(io.open(root .. '/a.lua', 'a'))
    fd:write('-- touched\n')
    fd:close()
    local e1, w1 = cm.apply(store, plan)
    ok(not e1 and w1:match('changed on disk'), tostring(w1))

    -- restore, re-plan (fresh stamps), apply for real
    write('a.lua', A)
    store.set_txn(nil)
    plan = assert(cm.plan(store, byname('greet')))
    store.set_txn(plan)
    local entry, aerr = cm.apply(store, plan)
    ok(entry, tostring(aerr))
    eq('applied', entry.status)
    ok(store.txn == nil, 'apply cleared the staged txn')

    -- the files, byte-exact
    local expectedA = table.concat({
        'function greet(x)',
        '  local y = x + 1',
        '  return y * 2',
        'end',
        '',
        'local function caller_a()',
        '  return greet(3)',
        'end',
        '' }, '\n')
    eq(expectedA, readf('a.lua'))
    eq((B:gsub('salute', 'greet')), readf('sub/b.lua'))

    -- the graph followed through refresh
    ok(not byname('salute'), 'the clone is gone from the graph')
    ok(vim.tbl_contains(store.usedby[byname('greet')] or {}, byname('caller_a')),
        'caller_a rewired')
    ok(vim.tbl_contains(store.usedby[byname('greet')] or {}, byname('caller_b')),
        'caller_b rewired (cross-file)')

    -- undo refuses when a touched file drifted after the apply
    fd = assert(io.open(root .. '/sub/b.lua', 'a'))
    fd:write('-- drift\n')
    fd:close()
    local r1, rw1 = journal.rollback(root)
    ok(not r1 and rw1:match('changed since the apply'), tostring(rw1))

    -- restore the post-apply state, then roll back byte-exact
    write('sub/b.lua', (B:gsub('salute', 'greet')))
    local r2, rw2 = journal.rollback(root)
    ok(r2, tostring(rw2))
    eq(A, readf('a.lua'))
    eq(B, readf('sub/b.lua'))
    refresh.files({ 'a.lua', 'sub/b.lua' })
    ok(byname('salute'), 'the clone is back after undo')

    -- and the journal knows there is nothing left
    local r3, rw3 = journal.rollback(root)
    ok(not r3 and rw3:match('nothing applied'), tostring(rw3))

    journal.wipe(root)
    vim.fn.delete(root, 'rf')
end)

test('refs: witness, ordinal, drift, rename, ambiguity', function ()
    local refs = require 'cartograph.refs'
    local function fn(id, name, order, stmts, params)
        return { id = id, name = name, kind = 'function', file = 'a.lua',
            order = order, params = params or { 'x' },
            range = { start = { line = order, char = 0 }, ['end'] = { line = order + 2, char = 0 } },
            df = { inputs = {}, stmts = stmts } }
    end
    local s1 = { { l = 1, def = { 't' }, use = { 'x' }, dep = {} } }
    local s2 = { { l = 1, def = { 't' }, use = { 'x' }, dep = {} },
        { l = 2, def = {}, use = { 't' }, dep = { { from = 1, var = 't' } } } }
    local a = fn('a.lua::twin@10', 'twin', 10, s1)
    local b = fn('a.lua::twin@20', 'twin', 20, s2)
    local ctx = { callees = function () return nil end }
    -- distinct witnesses disambiguate same-named twins even after reorder
    local ra = refs.of(a, { a, b })
    local a2 = fn('a.lua::twin@30', 'twin', 30, s1) -- moved below b
    local id, note = refs.resolve(ra, { b, a2 }, ctx)
    eq('a.lua::twin@30', id)
    eq(nil, note)
    -- identical witnesses (true clones): ordinal speaks, with its caveat
    local c1 = fn('a.lua::dup@5', 'dup', 5, s1)
    local c2 = fn('a.lua::dup@15', 'dup', 15, s1)
    local rc = refs.of(c2, { c1, c2 })
    eq(2, rc.ordinal)
    id, note = refs.resolve(rc, { c1, c2 }, ctx)
    eq('a.lua::dup@15', id)
    ok(note:match('ordinal'), note)
    -- body edit: resolves with a drift note
    local a3 = fn('a.lua::twin@10', 'twin', 10, s2)
    id, note = refs.resolve(refs.of(a, { a }), { a3 }, ctx)
    eq('a.lua::twin@10', id)
    ok(note:match('drifted'), note)
    -- rename: recovered by witness, offered not assumed
    local renamed = fn('a.lua::fresh@10', 'fresh', 10, s1)
    id, note = refs.resolve(refs.of(a, { a }), { renamed },
        { callees = ctx.callees, all = { renamed } })
    eq('a.lua::fresh@10', id)
    ok(note:match("renamed%? now 'fresh'"), note)
    -- deletion is the truth
    id, note = refs.resolve(refs.of(a, { a }), {}, ctx)
    eq(nil, id)
    eq('missing', note)
end)

test('refs: refresh follows reordered twins by witness, not position', function ()
    if not has_parser('lua') then skip 'no lua parser' end
    local refresh = require 'cartograph.refresh'
    local root = vim.fn.tempname()
    vim.fn.mkdir(root, 'p')
    local function write(rel, text)
        local fd = assert(io.open(root .. '/' .. rel, 'w'))
        fd:write(text)
        fd:close()
    end
    -- two same-named siblings with DIFFERENT bodies (lua: legal, shadowing)
    write('twins.lua', [[
local function pick(a)
  return small(a)
end

local function pick(a)
  local t = a + 1
  local u = big(t)
  return u
end
]])
    write('caller.lua', [[
local function drive(v)
  return pick(v)
end
]])
    local data = ts.extract(root)
    store.ingest(data)
    -- find the SECOND pick (3 statements) and point at it
    local second
    for id, n in pairs(store.by_id) do
        if n.name == 'pick' and require('cartograph.df').count(n) == 3 then second = id end
    end
    ok(second, 'the bigger twin found')
    local ref = store.ref_of(second)
    eq(2, ref.ordinal)
    -- swap the twins: the bigger one now comes FIRST
    write('twins.lua', [[
local function pick(a)
  local t = a + 1
  local u = big(t)
  return u
end

local function pick(a)
  return small(a)
end
]])
    assert(refresh.file('twins.lua'))
    local id, note = store.resolve_ref(ref)
    ok(id, tostring(note))
    local n = store.node(id)
    eq(3, #n.df.stmts) -- still the bigger twin, now at the top
    ok(id:match('@0') or id:match('@1'), 'it moved to the front: ' .. id)
    vim.fn.delete(root, 'rf')
end)

test('mcp provider: a server tool that returns the schema is a provider', function ()
    if vim.fn.executable('luajit') == 0 then skip 'no luajit' end
    local cfg = require 'cartograph.config'
    cfg.mcp = { world = { cmd = { 'luajit',
        vim.fn.getcwd() .. '/tests/fixtures/mcp/server.lua' } } }
    local data, err = require('cartograph.providers.mcp').extract('world')
    cfg.mcp = nil
    ok(data, tostring(err))
    eq('mcp-fixture', data.provider)
    ok(type(data.fetched_at) == 'number', 'sample stamped with fetch time')
    store.ingest(data)
    local tick
    for id, n in pairs(store.by_id) do
        if n.name == 'tick' then tick = id end
    end
    ok(tick, 'nodes arrived over the wire')
    ok(vim.tbl_contains(store.uses[tick] or {}, 'world::spawn@0'),
        'edges too — the graph is browsable')
    -- and a bad tool name is an honest error, not a hang
    cfg.mcp = { world = { cmd = { 'luajit',
        vim.fn.getcwd() .. '/tests/fixtures/mcp/server.lua' }, tool = 'nope' } }
    local d2, e2 = require('cartograph.providers.mcp').extract('world')
    cfg.mcp = nil
    ok(not d2 and e2:match('no such tool'), tostring(e2))
end)

test('mcp hygiene: a failed spawn errors cleanly and leaks no client', function ()
    local mcp = require 'cartograph.mcp'
    -- a nonexistent binary: spawn fails, the pipes we made are closed, and
    -- connect returns an honest error instead of a half-open client
    local c, err = mcp.connect({ cmd = { '/nonexistent/cartograph-mcp-xyz' } })
    ok(not c, 'no client from a failed spawn')
    ok(err and err:match('spawn failed'), tostring(err))
    ok(next(mcp._live) == nil, 'a failed connect registers no live client')
end)

test('transport substrate: DB tables cache, warm opens re-scan only the diff', function ()
    if vim.fn.executable('luajit') == 0 then skip 'no luajit' end
    local cache = require 'cartograph.cache'
    local cfgm = require 'cartograph.config'
    local db = vim.fn.tempname()
    local log = db .. '.log'
    local function write_db(lines)
        local fd = assert(io.open(db, 'w'))
        fd:write(table.concat(lines, '\n') .. '\n')
        fd:close()
    end
    local function log_calls()
        if vim.fn.filereadable(log) == 0 then return '' end
        return table.concat(vim.fn.readfile(log), ' ')
    end
    write_db({ 'users v1 id,name,email', 'orders v1 id,total' })
    cfgm.mcp = { pg = { cmd = { 'luajit',
        vim.fn.getcwd() .. '/tests/fixtures/mcp/pgserver.lua', db } } }
    cache.wipe('mcp://pg')

    -- cold: full introspection; the server stamps its tables, so the
    -- scan is SUBSTRATE and persists
    local mcp = require 'cartograph.providers.mcp'
    local data = mcp.extract('pg')
    ok(data and data.stamps and data.stamps['tables/users'] == 'v1',
        'server stamped its tables')
    cache.save(data)

    -- warm, unchanged: ONE stamps call, zero rescans
    vim.fn.delete(log)
    local warm, note = cache.open('mcp://pg')
    ok(warm and note and note:match('unchanged'), tostring(note))
    eq('stamps', log_calls())

    -- alter one table's definition: only IT re-introspects
    write_db({ 'users v2 id,name,email,age', 'orders v1 id,total' })
    vim.fn.delete(log)
    local warm2, note2 = cache.open('mcp://pg')
    ok(warm2 and note2:match('1 re%-extracted'), tostring(note2))
    ok(log_calls():match('graph:only=1'), 'sliced re-scan: ' .. log_calls())
    local users
    for _, n in ipairs(warm2.nodes) do
        if n.name == 'users' and n.kind == 'var' then users = n end
    end
    ok(users and vim.inspect(users.data):find('age'), 'new column arrived')
    eq('v2', warm2.stamps['tables/users'])
    eq('v1', warm2.stamps['tables/orders'])

    -- drop a table: tombstoned like any deletion
    write_db({ 'users v2 id,name,email,age' })
    local warm3, note3 = cache.open('mcp://pg')
    ok(warm3 and note3:match('1 deleted'), tostring(note3))
    eq(nil, warm3.stamps['tables/orders'])

    cfgm.mcp = nil
    cache.wipe('mcp://pg')
    vim.fn.delete(db)
    vim.fn.delete(log)
end)

test('dblink: code SQL entities meet database tables, prefix-aware', function ()
    local dbl = require 'cartograph.dblink'
    eq('wp_', dbl.prefix_of({ 'wp_posts', 'wp_users', 'wp_options' }))
    eq(nil, dbl.prefix_of({ 'wp_posts', 'app_users', 'plain' }))

    local R0 = { start = { line = 0, char = 0 }, ['end'] = { line = 0, char = 0 } }
    local function tbl(name)
        local file = 'tables/public.' .. name
        return { id = file, name = file, kind = 'module', file = file,
                range = R0, order = -1 },
            { id = file .. '::table:' .. name .. '@0', name = name,
                kind = 'var', file = file, range = R0, order = 0 }
    end
    local um, uv = tbl('wp_posts')
    local om, ov = tbl('wp_dead')
    local db = { nodes = { um, uv, om, ov }, edges = {
        { from = ov.id, to = uv.id, kind = 'use', at = { R0 } } } }
    local data = { root = '/x', nodes = {
        { id = 'sql::table:posts', name = 'table posts', kind = 'var',
            sql = true, file = 'a.php', range = R0, order = 1 },
        { id = 'sql::table:wp_posts', name = 'table wp_posts', kind = 'var',
            sql = true, file = 'b.php', range = R0, order = 1 },
        { id = 'sql::table:ghosts', name = 'table ghosts', kind = 'var',
            sql = true, file = 'c.php', range = R0, order = 1 },
    }, edges = {}, calls = {} }

    local out = dbl.link(data, db)
    eq('wp_', out.prefix)
    -- posts matched via prefix, wp_posts exactly; ghosts is missing;
    -- wp_dead is unused (its FK inbound does not count as a query)
    eq(2, out.matched)
    eq(1, #out.missing)
    eq('ghosts', out.missing[1].name)
    eq({ 'wp_dead' }, out.unused)
    local links = 0
    for _, e in ipairs(data.edges) do
        if e.db and e.kind == 'use' and e.from:find('^sql::') then
            links = links + 1
            ok(e.to == uv.id, 'links land on the real table')
        end
    end
    eq(2, links)

    -- idempotent: re-linking replaces the previous attachment
    dbl.link(data, db)
    local dbnodes = 0
    for _, n in ipairs(data.nodes) do
        if n.db then dbnodes = dbnodes + 1 end
    end
    eq(4, dbnodes)
end)

test('postgres recipe: catalog rows become the neutral schema', function ()
    local rec = require 'cartograph.recipes.postgres'
    -- a canned postgres-mcp: python-repr envelope around json, dispatched
    -- by query shape (the same envelope the real server produces)
    local queries = {}
    local function sql(q)
        queries[#queries + 1] = q
        if q:find('json_object_agg') then
            return [==[[{'j': '{ "tables/public.users" : "aaa", "tables/public.orders" : "bbb" }'}]]==]
        elseif q:find('FOREIGN KEY') then
            return [==[[{'j': '[{"s":"public","n":"orders","fs":"public","fn":"users"}]'}]]==]
        else
            return [==[[{'j': '[{"s":"public","n":"orders","cols":[{"c":"id","t":"integer"}]},{"s":"public","n":"users","cols":[{"c":"id","t":"integer"},{"c":"name","t":"text"}]}]'}]]==]
        end
    end
    local data, err = rec.extract(sql)
    ok(data, tostring(err))
    eq('aaa', data.stamps['tables/public.users'])
    local byname = {}
    for _, n in ipairs(data.nodes) do
        if n.kind == 'var' then byname[n.name] = n end
    end
    ok(byname.users and byname.orders, 'table entities')
    eq(2, #byname.users.data) -- columns as litdata
    eq('name text', byname.users.data[2].v)
    -- the FK is the database's own dependency edge
    eq(1, #data.edges)
    ok(data.edges[1].from:find('orders') and data.edges[1].to:find('users'),
        'orders -> users use edge')
    -- incremental slice: the filter reaches every catalog query
    queries = {}
    rec.extract(sql, { only = { 'tables/public.users' } })
    for _, q in ipairs(queries) do
        ok(q:find("IN ('tables/public.users')", 1, true), 'filtered: ' .. q:sub(1, 60))
    end
    -- stamps alone, for the warm-open diff
    local st = rec.stamps(sql)
    eq('bbb', st['tables/public.orders'])
end)

test('live oracle: the diff classifies missing, leaked and unknown', function ()
    local live = require 'cartograph.live'
    store.ingest({ schema = 1, root = '/x', nodes = {}, edges = {}, calls = {
        -- a permanent, load-time subscription
        { callee = 'subscribe', method = true, top = true, file = 'c.lua', line = 1,
          args = { '', 'ev', 'always_on' },
          argv = { { k = 'expr' }, { k = 'lit', v = 'ev' },
              { k = 'lit', v = 'always_on' } } }, -- argv parallel to args
    } })
    local model = {
        subs = { flying = { { listener = 'handle_flight' },
            { listener = 'handle_wind' } } },
        bindings = { handle_flight = {}, handle_wind = {}, handle_ground = {} },
    }
    local d = live.diff(store, model, {
        states = { player = 'flying' },
        subscriptions = { 'handle_flight', 'handle_ground', 'mystery', 'always_on' },
    })
    eq({ 'handle_wind' }, d.missing)   -- flying demands it; game lacks it
    eq({ 'handle_ground' }, d.extra)   -- known listener, no occupied state
    eq({ 'mystery' }, d.unknown)       -- graph blind spot
    -- always_on is neither leaked nor missing: the permanent baseline
end)

test('sfc containers: script regions, template calls, handler cbarg', function ()
    if not (has_parser('vue') and has_parser('svelte')) then
        skip 'no vue/svelte parser'
    end
    local data = ts.extract(vim.fn.getcwd() .. '/tests/fixtures/sfcproj')
    store.ingest(data)
    local byname, byid = {}, {}
    for _, n in ipairs(data.nodes) do byname[n.name] = n byid[n.id] = n end
    -- containers are modules; script fns land at ABSOLUTE rows
    ok(byid['App.vue'], 'vue module node')
    ok(byid['Board.svelte'], 'svelte module node')
    ok(byname.save and byname.save.file == 'App.vue', 'script fn extracted')
    eq(13, atr.sl(byname.save.range))
    -- @click="save(total)" is a real call: linked, file-level
    local linked
    for _, c in ipairs(data.calls) do
        if c.callee == 'save' and c.file == 'App.vue'
            and c.to == byname.save.id then linked = c end
    end
    ok(linked, 'template call resolves to the script fn')
    ok(linked and not linked.fn, 'template call has no enclosing fn')
    -- bare handlers (@click="onCopy", onclick={bump}): registered, not dead —
    -- carried by the `reg` edge from the containing component (the cbarg flag
    -- that used to duplicate it is gone; see reduce_mentions)
    local regfrom = {}
    for _, e in ipairs(data.edges) do
        if e.kind == 'reg' then regfrom[e.to] = e.from end
    end
    eq('App.vue', byname.onCopy and regfrom[byname.onCopy.id])
    eq('Board.svelte', byname.bump and regfrom[byname.bump.id])
    -- imports: component -> component, and SFC script -> plain ts
    ok(vim.tbl_contains(store.imports_out['App.vue'] or {}, 'Widget.vue'),
        'vue -> vue import')
    ok(vim.tbl_contains(store.imports_out['App.vue'] or {}, 'util.ts'),
        'vue -> ts import')
    -- bundler alias: '@/lib/leaf' walks ancestors to src/lib/leaf.ts
    ok(vim.tbl_contains(store.imports_out['src/deep/Leaf.vue'] or {},
        'src/lib/leaf.ts'), 'alias import resolved')
    -- helperFn called from BOTH containers' scripts: js/ts/vue/svelte
    -- resolve as ONE family
    local callers = {}
    for _, e in ipairs(data.edges) do
        if e.kind == 'ref' and e.to == byname.helperFn.id then
            callers[(byid[e.from] or {}).name] = true
        end
    end
    ok(callers.save, 'vue(ts) script -> .ts fn')
    ok(callers.bump, 'svelte(js) script -> .ts fn')
    -- the template is a visible block row
    local tpl
    for _, n in ipairs(data.nodes) do
        if n.file == 'App.vue' and n.kind == 'region'
            and n.name == 'template' then tpl = n end
    end
    ok(tpl, 'template block node')
end)

test('php: attributes register, $this->/self:: resolve in-class', function ()
    if not has_parser('php') then skip 'no php parser' end
    local data = ts.extract(vim.fn.getcwd() .. '/tests/fixtures/phpproj')
    store.ingest(data)
    local byname = {}
    for _, n in ipairs(data.nodes) do byname[n.name] = n end
    -- #[Route('/products', ...)] has arguments: registered, not dead;
    -- the bare #[\Override] marker registers nothing
    ok(byname['ProductController::goAction'].registered, 'attribute with args = registered')
    ok(not byname['ProductController::buildBody'].registered, 'marker attribute is not')
    ok(not byname['ProductController::goAction'].cbarg,
        'CART-0703: an attribute does not gate same-file resolution')
    -- $this->buildBody() and self::statCount() carry the enclosing class:
    -- exact same-class matches, not tail guesses
    local hits = {}
    for _, e in ipairs(data.edges) do
        if e.kind == 'ref' and e.from == byname['ProductController::goAction'].id then
            hits[(store.node(e.to) or {}).name] = e
        end
    end
    ok(hits['ProductController::buildBody'], '$this-> resolves in-class')
    ok(not hits['ProductController::buildBody'].inferred, 'exact, not ~')
    ok(hits['ProductController::statCount'], 'self:: resolves in-class')
    -- parent::m() resolves to the SUPERCLASS named by `extends`, not a
    -- tail-match across every class's method. Base_Handler is the parent;
    -- parent::boot() (from goAction) and parent::__construct() (from the
    -- ctor) both land on Base_Handler's methods — cross-file, via base_clause
    ok(hits['Base_Handler::boot'], 'parent::boot resolves to the superclass')
    -- transitive: Base_Handler only INHERITS rootMethod (defined on its own
    -- parent Base_Root). parent::rootMethod() from ProductController walks
    -- the extends chain Base_Handler -> Base_Root to the nearest definer
    ok(hits['Base_Root::rootMethod'],
        'parent::m walks the extends chain to the ancestor that defines m')
    ok(hits['Base_Root::rootMethod'].inferred, 'transitive resolution is ~')
    local ctorhits = {}
    for _, e in ipairs(data.edges) do
        if e.kind == 'ref'
            and e.from == byname['ProductController::__construct'].id then
            ctorhits[(store.node(e.to) or {}).name] = true
        end
    end
    ok(ctorhits['Base_Handler::__construct'],
        'parent::__construct resolves to the superclass ctor, not refused')
    -- and it does NOT tail-refuse across unrelated __construct defs
    for _, c in ipairs(data.calls) do
        if c.callee == '__construct' and c.file == 'controller.php' then
            ok(not (c.refused and c.refused.cands), 'parent::__construct not refused')
        end
    end
    -- PSR-4 prefix remap: use App\Service\Renderer lives at lib/Renderer.php
    -- (progressively shorter namespace suffixes, unique-only)
    ok(vim.tbl_contains(store.imports_out['controller.php'] or {},
        'lib/Renderer.php'), 'PSR-4 remapped use resolves')
    -- extends names a file too: PSR-0 underscores (magento's dialect)
    ok(vim.tbl_contains(store.imports_out['controller.php'] or {},
        'Base/Handler.php'), 'extends Base_Handler imports PSR-0')
    -- custom loader: require_api('functions.php') includes by basename
    ok(vim.tbl_contains(store.imports_out['loader_page.php'] or {},
        'functions.php'), 'loader-shaped verb includes')
    -- legacy syntax ($s{0}) tears the parse: defs beyond the ERROR stay
    -- visible but never absorb name matches (magento's Layout.php lesson)
    local torn
    for _, n in ipairs(data.nodes) do
        if n.name:find('orphanMethod') then torn = n end
    end
    ok(torn and torn.torn, 'def beyond parse error is torn')
    for _, c in ipairs(data.calls) do
        ok(c.to ~= (torn or {}).id, 'torn def absorbs nothing')
    end
end)

test('php: malformed files survive — cyclic/self/orphan parent:: never hang or mislink', function ()
    if not has_parser('php') then skip 'no php parser' end
    -- extraction must COMPLETE over a dir of pathological files: cyclic and
    -- self-referential inheritance, parent:: with no superclass, a truncated
    -- class, syntactic garbage, an empty file, a bare <?php. A hang (a
    -- runaway superclass walk) fails via the runner timeout; a throw fails here.
    local data = ts.extract(vim.fn.getcwd() .. '/tests/fixtures/badphp')
    ok(type(data.nodes) == 'table' and type(data.calls) == 'table'
        and type(data.edges) == 'table', 'graph is well-formed over bad files')
    local by = {}
    for _, c in ipairs(data.calls) do by[c.callee] = c end
    -- cyclic (Cyc_A <-> Cyc_B) and self-extension (Self_Loop): the walk's
    -- visited-set breaks the loop, so these parent:: calls resolve to
    -- NOTHING — never, ever, to a wrong def picked mid-cycle
    for _, name in ipairs({ 'ghost', 'phantom', 'nope' }) do
        ok(by[name], 'call present: ' .. name)
        ok(not by[name].to, name .. ' did not mislink through an inheritance cycle')
    end
    -- parent:: with no base_clause (a plain class; a trait whose parent is
    -- the using class): declined, left unresolved, no crash
    for _, name in ipairs({ 'missing', 'whoKnows' }) do
        ok(by[name] and not by[name].to, name .. ' (no superclass) stays unresolved')
    end
    -- the truncated class tears the parse: its def is torn, absorbs nothing
    local torn
    for _, n in ipairs(data.nodes) do if n.torn then torn = n end end
    ok(torn, 'truncated file yields a torn def')
    for _, c in ipairs(data.calls) do
        ok(c.to ~= (torn or {}).id, 'torn def absorbs no calls')
    end
end)

test('php: transitive parent:: walk is bounded — a deep chain does not run away', function ()
    if not has_parser('php') then skip 'no php parser' end
    local root = vim.fn.tempname()
    vim.fn.mkdir(root, 'p')
    -- deepMethod/shallowMethod each have a DECOY definer, so the plain tail
    -- match is ambiguous and refuses — forcing the transitive walk to run
    -- (a unique tail would resolve in the main pass, never exercising it).
    local lines = { '<?php',
        'class Decoy1 { public function deepMethod(): int { return -1; } }',
        'class Decoy2 { public function shallowMethod(): int { return -1; } }',
        -- a chain FAR deeper than the step limit: C0 defines deepMethod,
        -- the bottom class calls parent::deepMethod. The definer sits >32
        -- hops up, so the bounded walk must NOT reach it.
        'class C0 { public function deepMethod(): int { return 0; } }' }
    local N = 45
    for k = 1, N - 1 do
        lines[#lines + 1] = ('class C%d extends C%d {}'):format(k, k - 1)
    end
    lines[#lines + 1] = ('class C%d extends C%d { public function trigger(): int { return parent::deepMethod(); } }')
        :format(N, N - 1)
    -- a SHALLOW chain (two hops, within the limit) proves the walk still
    -- resolves when the definer is actually reachable
    lines[#lines + 1] = 'class S0 { public function shallowMethod(): int { return 0; } }'
    lines[#lines + 1] = 'class S1 extends S0 {}'
    lines[#lines + 1] = 'class S2 extends S1 { public function go(): int { return parent::shallowMethod(); } }'
    local fd = io.open(root .. '/deep.php', 'w')
    fd:write(table.concat(lines, '\n'))
    fd:close()

    local data = ts.extract(root)
    local by = {}
    for _, c in ipairs(data.calls) do by[c.callee] = c end
    -- deep: definer beyond the step limit -> unresolved (the bound holds)
    ok(by['deepMethod'], 'deep call present')
    ok(not by['deepMethod'].to, 'deep chain past the step limit is not resolved')
    ok(by['deepMethod'].refused, 'deep chain stays an honest refusal')
    -- shallow: definer two hops up, through an inheriting middle -> resolved
    ok(by['shallowMethod'] and by['shallowMethod'].to,
        'shallow chain within the limit resolves transitively')
    vim.fn.delete(root, 'rf')
end)

test('every language survives malformed files — no crash, no hang, torn containment', function ()
    -- Per language: a CLEAN file with a `survivor` def, plus sibling files
    -- that are broken (truncated mid-def), pure garbage, and empty. Contract:
    -- extraction never throws or hangs, the graph stays well-formed, the good
    -- def still extracts beside its bad neighbors (one broken file must not
    -- nuke the project), and no call ever resolves INTO a torn def.
    local L = {
        { lang = 'lua', ext = 'lua',
          good = 'local function survivor() return 1 end', bad = 'local function wreck(' },
        { lang = 'c', ext = 'c',
          good = 'int survivor(void) { return 1; }', bad = 'int wreck(' },
        { lang = 'cpp', ext = 'cpp',
          good = 'int survivor() { return 1; }', bad = 'class Wreck { void wreck(' },
        { lang = 'javascript', ext = 'js',
          good = 'function survivor() { return 1; }', bad = 'function wreck(' },
        { lang = 'typescript', ext = 'ts',
          good = 'function survivor(): number { return 1; }', bad = 'class Wreck { wreck(x:' },
        { lang = 'python', ext = 'py',
          good = 'def survivor():\n    return 1', bad = 'def wreck(' },
        { lang = 'ruby', ext = 'rb',
          good = 'def survivor\n  1\nend', bad = 'def wreck(' },
        { lang = 'java', ext = 'java',
          good = 'class Ok { int survivor() { return 1; } }', bad = 'class Wreck { void wreck(' },
        { lang = 'go', ext = 'go',
          good = 'package p\nfunc survivor() int { return 1 }', bad = 'package q\nfunc wreck(' },
        { lang = 'rust', ext = 'rs',
          good = 'fn survivor() -> i32 { 1 }', bad = 'fn wreck(' },
        { lang = 'haskell', ext = 'hs',
          good = 'survivor :: Int\nsurvivor = 1', bad = 'wreck x =' },
        { lang = 'scheme', ext = 'scm',
          good = '(define (survivor) 1)', bad = '(define (wreck' },
    }
    local garbage = '~!@#$%^&*()_+ }{ ][ <> ?? garbage 123 \\ zzz'
    local tested = 0
    for _, c in ipairs(L) do
        if has_parser(c.lang) then
            tested = tested + 1
            local dir = vim.fn.tempname()
            vim.fn.mkdir(dir, 'p')
            local function put(name, body)
                local fd = io.open(dir .. '/' .. name, 'w')
                fd:write(body); fd:close()
            end
            put('good.' .. c.ext, c.good)
            put('bad.' .. c.ext, c.bad)
            put('garbage.' .. c.ext, garbage)
            put('empty.' .. c.ext, '')
            local okx, data = pcall(ts.extract, dir)
            ok(okx, c.lang .. ': extract did not throw — ' .. tostring(data))
            if okx then
                ok(type(data.nodes) == 'table' and type(data.calls) == 'table'
                    and type(data.edges) == 'table', c.lang .. ': well-formed graph')
                local found, torn = false, {}
                for _, n in ipairs(data.nodes) do
                    if n.name and n.name:find('survivor') then found = true end
                    if n.torn then torn[n.id] = true end
                end
                ok(found, c.lang .. ': the clean def extracts beside bad files')
                local mislink = false
                for _, call in ipairs(data.calls) do
                    if call.to and torn[call.to] then mislink = true end
                end
                ok(not mislink, c.lang .. ': no call resolves into a torn def')
            end
            vim.fn.delete(dir, 'rf')
        end
    end
    ok(tested > 0, 'at least one language parser was available to test')
end)

test('containers survive malformed SFCs — the script region still yields defs', function ()
    if not has_parser('javascript') then skip 'no javascript parser' end
    -- a truncated template/markup expression must degrade to an empty region,
    -- not crash — the valid <script> def still extracts
    local C = {
        { lang = 'vue', ext = 'vue', good =
            '<script>\nfunction survivor() { return 1 }\n</script>\n'
            .. '<template>\n  <div @click="broken(\n</template>\n' },
        { lang = 'svelte', ext = 'svelte', good =
            '<script>\nfunction survivor() { return 1 }\n</script>\n'
            .. '<div on:click={broken(\n' },
    }
    local tested = 0
    for _, c in ipairs(C) do
        if has_parser(c.lang) then
            tested = tested + 1
            local dir = vim.fn.tempname()
            vim.fn.mkdir(dir, 'p')
            local fd = io.open(dir .. '/comp.' .. c.ext, 'w')
            fd:write(c.good); fd:close()
            local ef = io.open(dir .. '/empty.' .. c.ext, 'w')
            ef:write(''); ef:close()
            local okx, data = pcall(ts.extract, dir)
            ok(okx, c.lang .. ': malformed SFC did not throw — ' .. tostring(data))
            if okx then
                local found = false
                for _, n in ipairs(data.nodes) do
                    if n.name and n.name:find('survivor') then found = true end
                end
                ok(found, c.lang .. ': script region def extracts despite broken markup')
            end
            vim.fn.delete(dir, 'rf')
        end
    end
    if tested == 0 then skip 'no vue/svelte parser' end
end)

test('move-apply: plan, refusals, apply, moveset consumed, undo', function ()
    if not has_parser('lua') then skip 'no lua parser' end
    local refresh = require 'cartograph.refresh'
    local journal = require 'cartograph.journal'
    local mv = require 'cartograph.moveapply'
    local root = vim.fn.tempname()
    vim.fn.mkdir(root, 'p')
    local function write(rel, text)
        local fd = assert(io.open(root .. '/' .. rel, 'w'))
        fd:write(text)
        fd:close()
    end
    local function readf(rel)
        local fd = assert(io.open(root .. '/' .. rel, 'r'))
        local t = fd:read('a')
        fd:close()
        return t
    end
    local A = table.concat({
        'local function traveler(x)',
        '  return x + 7',
        'end',
        '',
        'local function stays()',
        '  return traveler(2)',
        'end',
        '' }, '\n')
    local B = table.concat({
        'local M = {}',
        '',
        'function M.existing()',
        '  return 1',
        'end',
        '',
        'return M',
        '' }, '\n')
    write('a.lua', A)
    write('b.lua', B)
    store.ingest(ts.extract(root))
    root = store.data.root
    journal.wipe(root)
    -- a FUNCTION of that name first: after a move rebinds a moved local (CART-1146) its old file holds a VAR of the
    -- same name, and pairs() order would pick either
    local function byname(nm)
        local var
        for id, n in pairs(store.by_id) do
            if n.name == nm then
                if n.kind == 'function' or n.kind == 'method' then return id end
                var = var or id
            end
        end
        return var
    end

    -- refusals: nothing staged; then no destination
    local p0, w0 = mv.plan(store)
    ok(not p0 and w0:match('nothing staged'), tostring(w0))
    store.stage(byname('traveler'))
    p0, w0 = mv.plan(store)
    ok(not p0 and w0:match('no destination'), tostring(w0))
    -- dest == home refuses
    store.set_dest('a.lua')
    p0, w0 = mv.plan(store)
    ok(not p0 and w0:match('already lives'), tostring(w0))

    store.set_dest('b.lua')
    local plan, why = mv.plan(store)
    ok(plan, tostring(why))
    eq(1, #plan.moves)
    eq('traveler', plan.moves[1].name)
    eq(6, plan.dest_at) -- 0-based index of `return M`
    -- ★ the stays() call site is KEPT WORKING, not disclosed (CART-1146): `traveler` is file-local and a.lua still
    -- calls it by name, so b.lua exports it and a.lua binds the name again where the definition was. Until then this
    -- test pinned the disclosure — and the plan it described left `traveler(2)` calling nil.
    eq(1, #plan.rebinds)
    eq('traveler', plan.rebinds[1].name)
    for _, h in ipairs(plan.hazards) do
        ok(not (tostring(h):match('call site') and tostring(h):match('a.lua')), 'no call site left behind: ' .. tostring(h))
    end

    -- verb rung: the move-set changed after planning -> refuse
    store.set_txn(plan)
    store.stage(byname('stays'))
    local e0, we0 = mv.apply(store, plan)
    ok(not e0 and we0:match('changed since planning'), tostring(we0))
    store.unstage(byname('stays'))

    -- apply for real
    local entry, aerr = mv.apply(store, plan)
    ok(entry, tostring(aerr))
    eq('applied', entry.status)
    ok(store.txn == nil, 'apply cleared the staged txn')
    eq(0, #store.staged_ids()) -- the move-set was consumed

    local expectedA = table.concat({
        "local b = require 'b'",
        'local traveler = b.traveler',
        'local function stays()',
        '  return traveler(2)',
        'end',
        '' }, '\n')
    local expectedB = table.concat({
        'local M = {}',
        '',
        'function M.existing()',
        '  return 1',
        'end',
        '',
        'local function traveler(x)',
        '  return x + 7',
        'end',
        'M.traveler = traveler',
        '',
        'return M',
        '' }, '\n')
    eq(expectedA, readf('a.lua'))
    eq(expectedB, readf('b.lua'))

    -- the graph followed: traveler now lives in b.lua
    local t2 = store.node(byname('traveler'))
    eq('b.lua', t2 and t2.file)
    -- …and the caller IS relinked, because the move now WIRES it (CART-1146): a.lua binds `traveler` to
    -- b.traveler, which b.lua exports. (Before, the move left a bare `traveler(2)` calling nil, and this line pinned
    -- the graph refusing the edge, CART-0230 — the graph was right then and is right now: the edge follows the wiring.)
    ok(vim.tbl_contains(store.usedby[byname('traveler')] or {}, byname('stays')),
        'the rebound call site resolves to the moved function')

    -- byte-exact undo
    local r, rw = journal.rollback(root)
    ok(r, tostring(rw))
    eq(A, readf('a.lua'))
    eq(B, readf('b.lua'))
    refresh.files({ 'a.lua', 'b.lua' })
    eq('a.lua', (store.node(byname('traveler')) or {}).file)

    journal.wipe(root)
    vim.fn.delete(root, 'rf')
end)

test('extract-module: new file, header, adhesion, undo deletes', function ()
    if not has_parser('lua') then skip 'no lua parser' end
    local refresh = require 'cartograph.refresh'
    local journal = require 'cartograph.journal'
    local mv = require 'cartograph.moveapply'
    local root = vim.fn.tempname()
    vim.fn.mkdir(root, 'p')
    local function write(rel, text)
        local fd = assert(io.open(root .. '/' .. rel, 'w'))
        fd:write(text)
        fd:close()
    end
    local function readf(rel)
        local fd = io.open(root .. '/' .. rel, 'r')
        if not fd then return nil end
        local t = fd:read('a')
        fd:close()
        return t
    end
    local A = table.concat({
        'local function anchor()',
        '  return 1',
        'end',
        '',
        '-- doc line: travels with the def',
        '-- second doc line',
        'local function nomad(x)',
        '  return x * 3',
        'end',
        '',
        'local function keeper()',
        '  return nomad(4)',
        'end',
        '' }, '\n')
    write('a.lua', A)
    store.ingest(ts.extract(root))
    root = store.data.root
    journal.wipe(root)
    -- a FUNCTION of that name first: after a move rebinds a moved local (CART-1146) its old file holds a VAR of the
    -- same name, and pairs() order would pick either
    local function byname(nm)
        local var
        for id, n in pairs(store.by_id) do
            if n.name == nm then
                if n.kind == 'function' or n.kind == 'method' then return id end
                var = var or id
            end
        end
        return var
    end

    store.stage(byname('nomad'))
    -- refusals: existing file is a MOVE; escape attempts refused
    local p0, w0 = mv.plan_extract(store, 'a.lua')
    ok(not p0 and w0:match('already exists'), tostring(w0))
    p0, w0 = mv.plan_extract(store, '../evil.lua')
    -- CART-0577 unified this: extract and MOVE now share ONE containment rule
    -- (txn.contained) and therefore one message. Two spellings of the same rule is
    -- what let the MOVE path ship without any check at all.
    ok(not p0 and w0:match('escapes the project root'), tostring(w0))
    p0, w0 = mv.plan_extract(store, 'util.nope')
    ok(not p0 and w0:match('no language spec'), tostring(w0))

    local plan, why = mv.plan_extract(store, 'sub/util.lua')
    ok(plan, tostring(why))
    -- adhesion: the two doc lines ride along (range grew upward)
    eq(4, plan.moves[1].lines.s)
    store.set_txn(plan)
    -- the pre-apply diff IS the apply: preview must equal what lands
    local pb, pa = mv.preview(store, plan)
    ok(pb and pb['sub/util.lua'] == false, 'preview sees the create')
    local entry, aerr = mv.apply(store, plan)
    ok(entry, tostring(aerr))
    eq('applied', entry.status)
    eq(0, #store.staged_ids())

    -- ★ keeper() still calls nomad by name, so the new module EXPORTS it and a.lua binds the name again where the
    -- definition was (CART-1146). This test used to pin a.lua calling a nomad that no longer existed there.
    local expectedA = table.concat({
        'local function anchor()',
        '  return 1',
        'end',
        '',
        "local util = require 'sub.util'",
        'local nomad = util.nomad',
        'local function keeper()',
        '  return nomad(4)',
        'end',
        '' }, '\n')
    local expectedU = table.concat({
        'local M = {}',
        '',
        '-- doc line: travels with the def',
        '-- second doc line',
        'local function nomad(x)',
        '  return x * 3',
        'end',
        '',
        'M.nomad = nomad',
        '',
        'return M',
        '' }, '\n')
    eq(expectedA, readf('a.lua'))
    eq(expectedU, readf('sub/util.lua'))
    -- the preview promised exactly these bytes
    eq(expectedA, pa['a.lua'])
    eq(expectedU, pa['sub/util.lua'])

    -- the graph followed: nomad lives in the NEW file
    eq('sub/util.lua', (store.node(byname('nomad')) or {}).file)

    -- undo DELETES the created file, restores the source byte-exact
    local r, rw = journal.rollback(root)
    ok(r, tostring(rw))
    eq(A, readf('a.lua'))
    eq(nil, readf('sub/util.lua'))

    -- changed your mind about changing your mind: redo re-applies
    local rd, rdw = journal.redo(root)
    ok(rd, tostring(rdw))
    eq(expectedA, readf('a.lua'))
    eq(expectedU, readf('sub/util.lua'))
    -- and redo refuses once the before-state drifted
    local r2 = assert(journal.rollback(root))
    eq('rolled_back', r2.status)
    write('a.lua', A .. '-- drifted\n')
    local rd2, rdw2 = journal.redo(root)
    ok(not rd2 and rdw2:match('changed since the undo'), tostring(rdw2))
    write('a.lua', A)
    ok(journal.redo(root), 'redo after restoring')
    assert(journal.rollback(root))

    journal.wipe(root)
    vim.fn.delete(root, 'rf')
end)

test('adhesion declines file headers: the license stays', function ()
    if not has_parser('lua') then skip 'no lua parser' end
    local mv = require 'cartograph.moveapply'
    local root = vim.fn.tempname()
    vim.fn.mkdir(root, 'p')
    local function write(rel, text)
        local fd = assert(io.open(root .. '/' .. rel, 'w'))
        fd:write(text)
        fd:close()
    end
    -- the def sits DIRECTLY under the license block: no blank line
    write('lic.lua', table.concat({
        '-- Copyright (c) 2026 Somebody',
        '-- SPDX-License-Identifier: MIT',
        'local function first(x)',
        '  return x',
        'end',
        '' }, '\n'))
    write('dest.lua', 'local d = 1\n')
    store.ingest(ts.extract(root))
    store.stage((function ()
        for id, n in pairs(store.by_id) do
            if n.name == 'first' then return id end
        end
    end)())
    store.set_dest('dest.lua')
    local plan = assert(mv.plan(store))
    -- the block touches line 1: it is the FILE's, not the def's
    eq(2, plan.moves[1].lines.s)
    local hz
    for _, h in ipairs(plan.hazards) do
        if h:match('file header') then hz = true end
    end
    ok(hz, require('cartograph.hazard').text(plan.hazards))
    store.clear_stage()
    vim.fn.delete(root, 'rf')
end)

-- CART-0783: a doc comment on line 1 above a def on line 2 reaches the top of the file, so adhesion declines it — the
-- rule for licence notices. The hazard said "(file header)", a CATEGORY, when what the verb saw is a POSITION: in this
-- witness the block is f's own documentation. It now says what was seen and that it cannot tell which.
test('adhesion: a top-of-file block left behind is disclosed as a POSITION, not asserted to be a file header (CART-0783)', function ()
    if not has_parser('lua') then skip 'no lua parser' end
    local mv = require 'cartograph.moveapply'
    local root = vim.fn.tempname()
    vim.fn.mkdir(root, 'p')
    local function write(rel, text)
        local fd = assert(io.open(root .. '/' .. rel, 'w')); fd:write(text); fd:close()
    end
    write('m.lua', '-- what f does\nlocal function f() return 1 end\n\n-- what g does\nlocal function g() return 2 end\n')
    write('dest.lua', 'local d = 1\n')
    store.ingest(ts.extract(root))
    for id, n in pairs(store.by_id) do if n.name == 'f' or n.name == 'g' then store.stage(id) end end
    store.set_dest('dest.lua')
    local plan = assert(mv.plan(store))
    local starts = {}
    for _, m in ipairs(plan.moves) do starts[m.name] = m.lines.s end
    eq(1, starts.f, 'f: its line-1 comment is declined (the rule is unchanged)')
    eq(3, starts.g, 'g: its comment travels with it')
    local txt = require('cartograph.hazard').text(plan.hazards)
    ok(txt:find("f's own documentation", 1, true), 'the hazard names the other reading: ' .. txt)
    ok(not txt:find('(file header)', 1, true), 'and asserts no category: ' .. txt)
    ok(txt:find('reaches the top of m.lua', 1, true), 'it says what was seen: ' .. txt)
    store.clear_stage()
    vim.fn.delete(root, 'rf')
end)

test('move wiring: import line written, call sites requalified', function ()
    if not has_parser('lua') then skip 'no lua parser' end
    local journal = require 'cartograph.journal'
    local mv = require 'cartograph.moveapply'
    local root = vim.fn.tempname()
    vim.fn.mkdir(root, 'p')
    local function write(rel, text)
        local fd = assert(io.open(root .. '/' .. rel, 'w'))
        fd:write(text)
        fd:close()
    end
    local function readf(rel)
        local fd = assert(io.open(root .. '/' .. rel, 'r'))
        local t = fd:read('a')
        fd:close()
        return t
    end
    local A = table.concat({
        'local M = {}',
        '',
        'function M.foo(x)',
        '  return x + 10',
        'end',
        '',
        'function M.bar()',
        '  return 1',
        'end',
        '',
        'return M',
        '' }, '\n')
    local B = table.concat({
        'local M = {}',
        '',
        'return M',
        '' }, '\n')
    local C = table.concat({
        "local a = require 'mod_a'",
        '',
        'local function go()',
        '  return a.foo(2) + a.bar()',
        'end',
        '' }, '\n')
    write('mod_a.lua', A)
    write('mod_b.lua', B)
    write('c.lua', C)
    store.ingest(ts.extract(root))
    root = store.data.root
    journal.wipe(root)
    -- a FUNCTION of that name first: after a move rebinds a moved local (CART-1146) its old file holds a VAR of the
    -- same name, and pairs() order would pick either
    local function byname(nm)
        local var
        for id, n in pairs(store.by_id) do
            if n.name == nm then
                if n.kind == 'function' or n.kind == 'method' then return id end
                var = var or id
            end
        end
        return var
    end

    store.stage(byname('M.foo'))
    store.set_dest('mod_b.lua')
    local plan, why = mv.plan(store)
    ok(plan, tostring(why))
    -- the WRITE pair: one requalification + one new import line
    eq(1, #plan.rewrites)
    eq('mod_b.foo', plan.rewrites[1].to)
    eq(1, #plan.imports_add)
    eq('c.lua', plan.imports_add[1].file)
    eq("local mod_b = require 'mod_b'", plan.imports_add[1].text)
    eq(0, plan.imports_add[1].after) -- after the existing require
    -- no 'should import' hazard for c.lua: it is being WRITTEN
    for _, h in ipairs(plan.hazards) do
        ok(not h:match('c.lua should import'), h)
        ok(not h:match('call site.*c.lua'), h)
    end

    store.set_txn(plan)
    local entry, aerr = mv.apply(store, plan)
    ok(entry, tostring(aerr))

    eq(table.concat({
        'local M = {}',
        '',
        'function M.bar()',
        '  return 1',
        'end',
        '',
        'return M',
        '' }, '\n'), readf('mod_a.lua'))
    eq(table.concat({
        'local M = {}',
        '',
        'function M.foo(x)',
        '  return x + 10',
        'end',
        '',
        'return M',
        '' }, '\n'), readf('mod_b.lua'))
    eq(table.concat({
        "local a = require 'mod_a'",
        "local mod_b = require 'mod_b'",
        '',
        'local function go()',
        '  return mod_b.foo(2) + a.bar()',
        'end',
        '' }, '\n'), readf('c.lua'))

    -- byte-exact undo across all three files
    local r, rw = journal.rollback(root)
    ok(r, tostring(rw))
    eq(A, readf('mod_a.lua'))
    eq(B, readf('mod_b.lua'))
    eq(C, readf('c.lua'))

    journal.wipe(root)
    vim.fn.delete(root, 'rf')
end)

test('plugin startup: commands exist, nothing heavy loads', function ()
    -- a CHILD nvim proves the plugin/ contract: source only the plugin
    -- file, and every command must exist while no cockpit module has
    -- been required yet
    local repo = vim.fn.getcwd()
    local script = vim.fn.tempname() .. '.lua'
    local fd = assert(io.open(script, 'w'))
    fd:write(([[
vim.opt.rtp:prepend('%s')
vim.cmd('runtime! plugin/cartograph.lua')
local cmds = { 'Cartograph', 'CartographMove', 'CartographApply',
    'CartographUndo', 'CartographRedo', 'CartographJournal',
    'CartographDiff', 'CartographMerge', 'CartographExtractModule',
    'CartographLint', 'CartographRefresh' }
for _, c in ipairs(cmds) do
    assert(vim.fn.exists(':' .. c) == 2, c .. ' missing')
end
for _, m in ipairs({ 'cartograph', 'cartograph.store',
    'cartograph.providers.treesitter' }) do
    assert(package.loaded[m] == nil, m .. ' loaded at startup')
end
-- a graph-needing command answers with a message, not an error
local ok = pcall(vim.cmd, 'CartographUndo')
assert(ok, 'command errored without a graph')
print('plugin-smoke-ok')
]]):format(repo))
    fd:close()
    local out = vim.system({ 'nvim', '--headless', '-u', 'NONE', '-l', script })
        :wait()
    vim.fn.delete(script)
    ok(out.code == 0 and (out.stdout .. out.stderr):match('plugin%-smoke%-ok'),
        'child nvim: ' .. tostring(out.stdout) .. tostring(out.stderr))
end)

test('source: a def renders with its leading doc comment, file header declined', function ()
    if not has_parser('lua') then skip 'no lua parser' end
    local root = vim.fn.tempname()
    vim.fn.mkdir(root, 'p')
    local fd = assert(io.open(root .. '/a.lua', 'w'))
    fd:write(table.concat({
        '-- LICENSE header — belongs to the file, not the def',
        '',
        '-- greet doubles its input.',
        '-- (a second doc line)',
        'local function greet(x)',
        '  return x * 2',
        'end', '' }, '\n'))
    fd:close()
    local data = ts.extract(root)
    store.ingest(data)
    local greet
    for _, n in ipairs(data.nodes) do if n.name == 'greet' then greet = n end end
    ok(greet, 'greet extracted')
    local body = table.concat(require('cartograph.panes.source')._body_lines(greet), '\n')
    ok(body:match('greet doubles its input'), 'the def shows with its doc comment')
    ok(body:match('a second doc line'), 'the whole contiguous doc block shows')
    ok(not body:match('LICENSE header'), 'the file-header block is declined')
    ok(body:match('local function greet'), 'the def itself is still shown')
    vim.fn.delete(root, 'rf')
end)

test('source: the pane keeps ONE shown range — the body it holds — not one per node ever shown (CART-1068)', function ()
    if not has_parser('lua') then skip 'no lua parser' end
    local root = vim.fn.tempname()
    vim.fn.mkdir(root, 'p')
    local fd = assert(io.open(root .. '/b.lua', 'w'))
    fd:write(table.concat({
        '-- one doubles.',           -- 1 (0-based 0)
        'local function one(x)',     -- 2
        '  return x * 2',
        'end',
        '',
        '-- two triples.',           -- 6 (0-based 5)
        'local function two(x)',     -- 7
        '  return x * 3',
        'end', '' }, '\n'))
    fd:close()
    local data = ts.extract(root)
    store.ingest(data)
    local one, two
    for _, n in ipairs(data.nodes) do
        if n.name == 'one' then one = n elseif n.name == 'two' then two = n end
    end
    local src = require('cartograph.panes.source')
    src._body_lines(one)
    src._body_lines(two)
    eq(two.id, src._shown.id, 'the record is the last body rendered')
    local at = require 'cartograph.at'
    eq(math.max(0, at.sl(two.range) - 3), src._shown.start, 'two is shown with its three lines of context')
    eq(nil, src._shown_start, 'no per-node table')
    -- the rendered body maps from its doc comment; another node falls back to its own range
    local first = src._buf_row(two, src._shown.start)
    ok(first, 'the first shown line has a row')
    eq(first + (at.sl(two.range) - src._shown.start), src._buf_row(two, at.sl(two.range)), 'rows follow file lines')
    -- a node that is not the rendered body falls back to its OWN range, not a stale record
    eq(first, src._buf_row(one, at.sl(one.range)), 'one maps from its own first line')
    eq(nil, src._buf_row(one, at.sl(one.range) - 1), 'above its own range: no row')
    vim.fn.delete(root, 'rf')
end)

test('source: a top-level statement widens to its enclosing block', function ()
    if not has_parser('lua') then skip 'no lua parser' end
    local root = vim.fn.tempname()
    vim.fn.mkdir(root, 'p')
    local fd = assert(io.open(root .. '/c.lua', 'w'))
    fd:write(table.concat({
        'local WIDTH = 80',   -- 1: a run of three top-level statements
        'local HEIGHT = 24',  -- 2
        'local names = {}',   -- 3
        '',                   -- 4
        'local function area()', -- 5
        '  return WIDTH * HEIGHT',
        'end', '' }, '\n'))
    fd:close()
    local data = ts.extract(root)
    store.ingest(data)
    local height
    for _, n in ipairs(data.nodes) do
        if n.name == 'HEIGHT' and n.kind == 'var' then height = n end
    end
    ok(height, 'HEIGHT is a top-level var')
    -- focusing HEIGHT alone would show one isolated line; instead it renders
    -- the whole block run (WIDTH, HEIGHT, names), not the following function
    local body = table.concat(require('cartograph.panes.source')._body_lines(height), '\n')
    ok(body:match('WIDTH = 80'), 'the sibling above shows for context')
    ok(body:match('HEIGHT = 24'), 'the focused statement shows')
    ok(body:match('names = {}'), 'the sibling below shows')
    ok(not body:match('function area'), 'the block stops before the next function')
    vim.fn.delete(root, 'rf')
end)

test('lua: top-level GLOBAL assignments are vars (a flat globals module)', function ()
    if not has_parser('lua') then skip 'no lua parser' end
    -- a module that is a flat list of GLOBAL assignments (X = ...), not
    -- `local` — bnw's globals.lua. These must extract as var nodes so the
    -- block-descend view lists them (before: 0 vars -> "no declarations").
    local root = vim.fn.tempname()
    vim.fn.mkdir(root, 'p')
    local fd = assert(io.open(root .. '/globals.lua', 'w'))
    fd:write(table.concat({
        'MOD_NAME = "x"',
        'local loc = 1',        -- a local: captured once, not doubled
        'VERSION = "1.0"',
        'pos, bb = a.p, a.b',   -- multi-assign: two vars, cross-product deduped
        '' }, '\n'))
    fd:close()
    local data = ts.extract(root)
    local count = {}
    for _, n in ipairs(data.nodes) do
        if n.kind == 'var' then count[n.name] = (count[n.name] or 0) + 1 end
    end
    ok(count['MOD_NAME'], 'a bare global is a var')
    ok(count['VERSION'], 'globals interleaved with other statements too')
    ok(count['loc'], 'a local is still a var')
    eq(1, count['MOD_NAME'])            -- global captured once (no double)
    eq(1, count['pos']); eq(1, count['bb']) -- multi-assign deduped
    vim.fn.delete(root, 'rf')
end)

test('lua: visibility is declared, and a deferred local stays private', function ()
    if not has_parser('lua') then skip 'no lua parser' end
    -- CART-0231: before spec/lua.lua declared `exported_def`, EVERY lua node carried
    -- exported = nil, and consumers reading the field as a boolean read absence as
    -- falseness (lsp hover called `function M.abs` `_local_`). Lua's visibility is
    -- purely syntactic, so all of these are decidable.
    local root = vim.fn.tempname()
    vim.fn.mkdir(root, 'p')
    local fd = assert(io.open(root .. '/vis.lua', 'w'))
    fd:write(table.concat({
        'local M = {}',
        'function M.dotted() end',          -- reachable through its table
        'function M:meth() end',
        'function Global() end',            -- reachable through _G
        'local function priv() end',
        'local anon = function () end',
        'M.assigned = function () end',
        'local deferred',                   -- THE CASE THAT NEEDS THE DECLARATION
        'if x then deferred = function () end end',
        'return M', '' }, '\n'))
    fd:close()
    local data = ts.extract(root)
    local byname = {}
    for _, n in ipairs(data.nodes) do if n.name then byname[n.name] = n end end
    -- a name binding the file cannot expose is false, NOT nil: the point is that the
    -- language now has a verdict rather than a silence.
    eq(false, byname['priv'].exported, 'local function is private')
    eq(false, byname['anon'].exported, 'local = function is private')
    -- `local deferred` … `deferred = function()` — reading only the assignment says
    -- exported (it looks like a global assign), so the enclosing scopes have to be
    -- searched for the declaration. worker.lua's `abs`, gen.lua's `body` and the
    -- factorio profiles' `mint_path` are all written this way.
    eq(false, byname['deferred'].exported, 'a DEFERRED local assignment stays private')
    ok(byname['M.dotted'].exported, 'dotted is reachable through its table')
    ok(byname['M:meth'].exported, 'method is reachable')
    ok(byname['Global'].exported, 'a bare `function g()` is a GLOBAL, hence reachable')
    ok(byname['M.assigned'].exported, 'field = function is reachable')
    vim.fn.delete(root, 'rf')
end)

test('self:m() picks the VENDORED copy in its own file, not nothing', function ()
    if not has_parser('lua') then skip 'no lua parser' end
    -- CART-0241. chain_lookup refused ANY corpus-wide duplicate, and an addon corpus
    -- VENDORS its libraries — `AceConfigDialog:GetStatusTable` exists 24 times on wow, once
    -- per addon — so every one of them was refused when the answer is obviously the copy in
    -- the calling file. MEASURED: 298 unresolved `self:m()` calls on wow, of which the
    -- scope ladder recovers 234.
    local root = vim.fn.tempname()
    vim.fn.mkdir(root .. '/AddonA/libs', 'p')
    vim.fn.mkdir(root .. '/AddonB/libs', 'p')
    local function put(p, s)
        local fd = assert(io.open(root .. '/' .. p, 'w')); fd:write(s); fd:close()
    end
    -- the SAME library, vendored twice, byte-identical: two defs per method name
    local lib = table.concat({
        'local Dialog = {}',
        'function Dialog:GetStatus() return self.status end',
        'function Dialog:Open()',
        '  local s = self:GetStatus()',      -- ← self:m() with a duplicated owner
        '  return s',
        'end',
        'function Dialog:Close() return self:GetStatus() end',
        'return Dialog', '' }, '\n')
    put('AddonA/libs/Dialog.lua', lib)
    put('AddonB/libs/Dialog.lua', lib)
    local data = ts.extract(root)

    local getstatus = {}      -- file -> id of that file's Dialog:GetStatus
    for _, n in ipairs(data.nodes) do
        if n.name == 'Dialog:GetStatus' then getstatus[n.file] = n.id end
    end
    eq(2, vim.tbl_count(getstatus), 'the fixture really does duplicate the def')

    local seen = 0
    for _, c in ipairs(data.calls) do
        if tostring(c.full) == 'self:GetStatus' then
            seen = seen + 1
            -- the ONLY sound answer is the copy in this very file; before CART-0241 the
            -- duplicate made chain_lookup return nil and the call stayed unresolved
            eq(getstatus[c.file], c.to,
                ('self:GetStatus in %s must resolve to ITS OWN copy'):format(c.file))
        end
    end
    eq(4, seen, 'two self-calls in each of the two copies')
    vim.fn.delete(root, 'rf')
end)

test('CRLF: one canonical source text for analysis, raw bytes for the write path', function ()
    if not has_parser('lua') then skip 'no lua parser' end
    -- CART-0238. Extraction used to read with transport.read (io.open, CR kept) while
    -- store.content reads with vim.fn.readfile (CR stripped), so on a CRLF file the same
    -- source was TWO DIFFERENT STRINGS and the extract-time IR disagreed with the
    -- on-demand rebuild about the value of every multi-line string literal. Found by
    -- translit --text; invisible to every other oracle, because both sides of each one
    -- use the same reader.
    local transport = require 'cartograph.transport'
    local txn = require 'cartograph.txn'
    local root = vim.fn.tempname()
    vim.fn.mkdir(root, 'p')
    -- CRLF, and a LONG STRING spanning lines — the only construct whose own text can
    -- carry a CR (a short string cannot hold a raw newline)
    local fd = assert(io.open(root .. '/crlf.lua', 'wb'))
    fd:write(table.concat({
        'local M = {}', '',
        'function M.layout()',
        '  local tpl = [[',
        '<Box>',
        '</Box>]]',
        '  return tpl',
        'end', '',
        'return M', '' }, '\r\n'))
    fd:close()
    local path = root .. '/crlf.lua'

    -- the canonical read has no CR; the RAW read still does (that is the whole point:
    -- the write path must splice the file's own line endings back)
    local canon = assert(transport.read_source(path))
    eq(nil, canon:find('\r'), 'the analysis text is CR-free')
    ok((transport.read(path) or ''):find('\r'), 'the raw bytes are untouched')
    ok((txn.read_file(root, 'crlf.lua') or ''):find('\r'), 'and the WRITE path reads raw')

    -- THE INVARIANT: the two analysis readers now agree, line for line
    local data = ts.extract(root)
    store.ingest(data)
    local fnode
    for _, n in ipairs(data.nodes) do if n.name == 'M.layout' then fnode = n end end
    ok(fnode, 'the function was extracted')
    local content = store.content(fnode)
    local split = vim.split(canon, '\n', { plain = true })
    for i, l in ipairs(content) do
        eq(l, split[i], 'reader agreement at line ' .. i)
    end

    -- and the recorded range addresses the SAME text under either reader — the property
    -- that made this benign for columns (no token sits at the trailing CR) and that a
    -- future normalization change must not break
    local sl, el = atr.sl(fnode.range), atr.el(fnode.range)
    eq(content[sl + 1], split[sl + 1], 'first line of the def')
    eq(content[el + 1], split[el + 1], 'last line of the def')
    eq('function M.layout()', content[sl + 1])

    -- THE COVERAGE HALF, and it is the bigger one. A backslash line continuation inside
    -- a short string is legal lua (the lexer takes ANY end-of-line sequence after the
    -- backslash), but the tree-sitter grammar accepts `\` + LF and NOT `\` + CRLF, so on
    -- a CRLF file it raises an ERROR — and the torn policy then refuses every def past
    -- that row. MEASURED on wow: SuperDuperMacro.lua errored at row 15 of 1528 and lost
    -- 90 defs, 159 edges and 623 calls; with the source normalized it parses clean.
    local fd2 = assert(io.open(root .. '/cont.lua', 'wb'))
    fd2:write(table.concat({
        'local M = {}', '',
        'function M.before()',
        '  local s = "first\\',   -- ← `\` then CRLF: what the grammar rejects
        'second"',
        '  return s',
        'end', '',
        'function M.after() return 2 end', '',
        'return M', '' }, '\r\n'))
    fd2:close()
    local d2 = ts.extract(root)
    local names, torn = {}, {}
    for _, n in ipairs(d2.nodes) do
        if n.file == 'cont.lua' then names[n.name] = true; torn[n.name] = n.torn end
    end
    ok(names['M.before'], 'the def carrying the continuation is extracted')
    ok(names['M.after'], 'AND the def after it — the torn policy would have refused it')
    eq(nil, torn['M.after'], 'not torn: the normalized source has no parse error')
    vim.fn.delete(root, 'rf')
end)

test('lua: a confined file-local is not a cross-file call target', function ()
    if not has_parser('lua') then skip 'no lua parser' end
    -- CART-0230. The unique-name matcher used to answer a bare `helper()` in ANY file
    -- with the only `helper` in the workspace, even when that def is a `local function`
    -- whose value never leaves its file — a manufactured edge. Refusing needs BOTH
    -- premises: `exported == false` alone also kills the calls into `handoff`, which is
    -- file-local but escapes through a table (the commands.lua `H` idiom, 5 correct
    -- edges in CART-0227's 50-edge sample).
    local root = vim.fn.tempname()
    vim.fn.mkdir(root .. '/lua', 'p')
    local function put(p, s)
        local fd = assert(io.open(root .. '/' .. p, 'w')); fd:write(s); fd:close()
    end
    put('lua/owner.lua', table.concat({
        'local M = {}',
        'local function confined() return 1 end',   -- never mentioned as a value
        'local function handoff() return 2 end',    -- escapes below
        'function M.pub() return confined() end',
        'M.H = { handoff = handoff }',              -- ← the escape
        'return M', '' }, '\n'))
    put('lua/caller.lua', table.concat({
        'local M = {}',
        'local O = require "owner"',
        'function M.a() return confined() end',    -- must NOT resolve
        -- (CART-2129, the user's ruling: an escaping local is reached THROUGH its escape, never by its bare name)
        'function M.b() return handoff() end',     -- bare: must NOT resolve
        'function M.c() return O.H.handoff() end', -- through the escape table: resolves
        'function M.d(H) local handoff = H.handoff; return handoff() end', -- a same-name alias of the table field: resolves
        'return M', '' }, '\n'))
    local data = ts.extract(root)
    local byname = {}
    for _, n in ipairs(data.nodes) do if n.name then byname[n.name] = n end end
    eq(false, byname['confined'].escapes, 'never mentioned as a value')
    eq(true, byname['handoff'].escapes, 'put in a table, so it may have left')
    -- the fact is only asked where it can change a resolution
    eq(nil, byname['M.pub'].escapes, 'an exported def is never asked')

    local got = {}
    for _, c in ipairs(data.calls) do
        if c.file == 'lua/caller.lua' then got[c.line .. ' ' .. tostring(c.callee)] = c end
    end
    eq(nil, got['2 confined'].to, 'a confined file-local is refused, not resolved')
    eq(nil, got['3 handoff'].to, 'a BARE call to an escaping local reads the global: refused (CART-2129)')
    eq('blocked', got['3 handoff'].refused and got['3 handoff'].refused.rule)
    eq(byname['handoff'].id, got['4 handoff'].to, 'through the escape table: O.H.handoff()')
    eq(byname['handoff'].id, got['5 handoff'].to, 'through a same-name alias of the table field')
    vim.fn.delete(root, 'rf')
end)

test('lua: the escape rule reads the same off the mention walk as off its own query', function ()
    if not has_parser('lua') then skip 'no lua parser' end
    -- CART-0236. The confinement fact now rides the mention walk (spec.escape_nonvalue)
    -- instead of a second per-file traversal (spec.escape_names) — measured 15% of the
    -- whole extract on wow. The hook stays for the index-only front-ends, which never
    -- walk mentions, so ONE rule has TWO implementations and they can drift apart
    -- silently: a drift makes files read as confined that are not, which deletes real
    -- cross-file edges.
    --
    -- Agreement alone would not be evidence — two sides that share a blind spot agree
    -- loudly (the expr self-gate reported AGREEMENT on a fabrication both sides made).
    -- So each shape is ALSO pinned to the answer it must give.
    local root = vim.fn.tempname()
    vim.fn.mkdir(root .. '/lua', 'p')
    local function put(p, s)
        local fd = assert(io.open(root .. '/' .. p, 'w')); fd:write(s); fd:close()
    end
    put('lua/shapes.lua', table.concat({
        'local M = {}',
        'local cfg <const> = 1',
        -- the identifier inside `<const>` is not a mention of anything, so a def
        -- that happens to share the modifier's name stays confined
        'local function const() return cfg end',
        'local function callee_only() return 1 end',
        'local function keyed() return 2 end',
        'local function based() return 3 end',
        'local function returned() return 4 end',
        'local function methodkey() return 5 end',
        'function M.use(o)',
        '  callee_only()',            -- callee: a use of the binding, not of the value
        '  local t = {}',
        '  t.keyed = 1',              -- the KEY of `t.keyed` names no local
        '  o:methodkey()',            -- likewise the method name of `o:m()`
        '  local x = based.field',    -- contrived on purpose: the OBJECT side of an
        '  return x, returned',       -- index IS a value read, the key side is not
        'end',
        'return M', '' }, '\n'))
    local function facts()
        local data = ts.extract(root)
        local f = {}
        for _, n in ipairs(data.nodes) do
            if n.kind == 'function' then f[n.name] = n.escapes end
        end
        return f
    end
    local fused = facts()
    eq(false, fused['const'], '`<const>` is a modifier, not a mention')
    eq(false, fused['callee_only'], 'called, never passed')
    eq(false, fused['keyed'], 'a field KEY of that name is not a mention')
    eq(false, fused['methodkey'], 'a method NAME of that name is not a mention')
    eq(true, fused['based'], 'the object side of an index IS a value read')
    eq(true, fused['returned'], 'returned, so the value left')

    -- now the index-only implementation, on the same shapes
    local spec = ts.spec.lua
    local saved = spec.escape_nonvalue
    spec.escape_nonvalue = nil
    local okrun, hook = pcall(facts)
    spec.escape_nonvalue = saved
    ok(okrun, 'the hook path still extracts: ' .. tostring(hook))
    for name, v in pairs(fused) do
        eq(v, hook[name], 'escape_names agrees on ' .. name)
    end
    vim.fn.delete(root, 'rf')
end)

test('lua effects: load-time side effects on module nodes', function ()
    if not has_parser('lua') then skip 'no lua parser' end
    local data = ts.extract(vim.fn.getcwd() .. '/tests/fixtures/effects')
    local eff = {}
    for _, n in ipairs(data.nodes) do
        if n.kind == 'module' then eff[n.file] = n.effects or false end
    end
    eq(true, eff['barecall.lua'])      -- bare print() at load time
    eq(true, eff['global_assign.lua']) -- assigns a global
    eq(true, eff['global_field.lua'])  -- function table.x() mutates a global root
    eq(false, eff['pure.lua'])         -- locals only
    eq(false, eff['value_require.lua']) -- value-bound require stays pure
end)

test('luals oracle: references settle what names refuse', function ()
    if not has_parser('lua') then skip 'no lua parser' end
    local luals = require 'cartograph.providers.luals'
    local bin_ok = vim.fn.executable('lua-language-server') == 1
        or vim.fn.executable(vim.fn.expand(
            '~/.local/lib/lua-language-server/bin/lua-language-server')) == 1
    if not bin_ok then skip 'no lua-language-server' end
    local data = ts.extract(vim.fn.getcwd() .. '/tests/fixtures/luaoracle')
    -- a.pick: MODULE-ALIAS resolves it STATICALLY (a = require 'alpha' → alpha's pick).
    -- Since CART-0244 that resolution is NOT hedged — a require binding is not a unique-name
    -- match — so there is no ~ for the oracle to upgrade here. What the oracle must still do
    -- is SEE it and AGREE: luals.enrich selects binding-derived edges deliberately, because
    -- a confident claim is exactly what an independent check is worth most on. A redirect or
    -- a downgrade here would be a real bug on one of the two sides.
    local site
    for _, c in ipairs(data.calls) do
        if c.callee == 'pick' and c.file == 'user.lua' then site = c end
    end
    ok(site, 'call site found')
    ok(site.to and site.to:match('^alpha%.lua') and not site.inferred,
        'module-alias resolves a.pick to alpha, unhedged (a binding is not a name match)')
    local stats, why = luals.enrich(data)
    ok(stats, tostring(why))
    -- lua-ls confirms the require binding: same target, still solid
    ok(site.to and site.to:match('^alpha%.lua'), tostring(site.to))
    ok(not site.inferred, 'the oracle agrees — no redirect, no downgrade')
end)

test('luals async: settles the same, without blocking the caller', function ()
    if not has_parser('lua') then skip 'no lua parser' end
    local bin_ok = vim.fn.executable('lua-language-server') == 1
        or vim.fn.executable(vim.fn.expand(
            '~/.local/lib/lua-language-server/bin/lua-language-server')) == 1
    if not bin_ok then skip 'no lua-language-server' end
    local data = ts.extract(vim.fn.getcwd() .. '/tests/fixtures/luaoracle')
    local site
    for _, c in ipairs(data.calls) do
        if c.callee == 'pick' and c.file == 'user.lua' then site = c end
    end
    local done, stats = false, nil
    require('cartograph.providers.luals').enrich_async(data, {},
        function (s) stats = s; done = true end)
    ok(not done, 'enrich_async does not resolve synchronously')
    ok(vim.wait(90000, function () return done end, 50), 'on_done eventually fires')
    ok(stats, 'answered')
    ok(site.to and site.to:match('^alpha%.lua') and not site.inferred,
        'async oracle settles a.pick to alpha, solid')
end)

test('refusals are places: an ambiguous call keeps its candidates', function ()
    if not has_parser('lua') then skip 'no lua parser' end
    -- alpha.lua and beta.lua both define a GLOBAL roll; user.lua calls it BARE
    -- (roll(x)): whichever file loads last owns it — genuinely ambiguous. (a.pick,
    -- by contrast, IS module-alias-resolved — see the oracle test.) The
    -- refusal-as-a-PLACE contract rides the bare call.
    local data = ts.extract(vim.fn.getcwd() .. '/tests/fixtures/luaoracle')
    local site
    for _, c in ipairs(data.calls) do
        if c.callee == 'roll' and c.file == 'user.lua' then site = c end
    end
    ok(site, 'call site found')
    eq(nil, site.to) -- name-matching refuses
    ok(site.refused, 'the refusal is recorded')
    eq('ambiguous', site.refused.rule)
    eq(2, site.refused.n)
    eq(2, #site.refused.cands)
    -- the candidates are real, jumpable defs (both global roll)
    for _, cid in ipairs(site.refused.cands) do
        local n = store.ingest(data) or store.node(cid)
        ok(store.node(cid) and store.node(cid).name == 'roll', tostring(cid))
    end
end)

test('registration edges: a dispatch table is a descendable alibi', function ()
    if not has_parser('lua') then skip 'no lua parser' end
    local data = ts.extract(vim.fn.getcwd() .. '/tests/fixtures/registry')
    store.ingest(data)
    local function byname(nm)
        for id, n in pairs(store.by_id) do if n.name == nm then return id end end
    end
    local hs = byname('handle_start')
    ok(hs, 'handler found')
    -- kept alive by the reg edge from the module — the ONE carrier of the claim
    -- (a duplicate cbarg flag used to ride along; see reduce_mentions)
    ok(store.reg_by[hs] and #store.reg_by[hs] > 0, 'registered-by recorded')
    eq('mod.lua', store.reg_by[hs][1].from)
    -- the reverse alibi: the module registers both handlers
    local roster = store.registers['mod.lua'] or {}
    eq(2, #roster)
    -- and no phantom CALL edge (a registration is not a call)
    eq(nil, store.usedby[hs])
    -- the dead-function lint spares it (registered = alibi)
    local dead = {}
    for _, f in ipairs(require('cartograph.lint').run(store,
        { only = { ['dead-function'] = true } })) do
        dead[f.message] = true
    end
    for m in pairs(dead) do ok(not m:match('handle_start'), m) end
end)

-- The tier this pins was wrong for as long as it went unwatched, and it was
-- wrong ASYMMETRICALLY: extract resolved before the id pass flagged the
-- registry mention, relink read the flag off the ingested node, and only an
-- accident (comparing demand-materialized calls against a full extract's)
-- exposed it. tools/resolveparity is the corpus-scale ratchet; this is the
-- shape, in the suite, where a regression would be attributable.
test('registry mentions do not dispatch-mark: same tier from either driver', function ()
    if not has_parser('lua') then skip 'no lua parser' end
    local root = vim.fn.tempname()
    vim.fn.mkdir(root, 'p')
    local function put(f, t)
        local fd = assert(io.open(root .. '/' .. f, 'w')); fd:write(t); fd:close()
    end
    -- the Lua module idiom: both fns exported through `return {...}`, so BOTH are
    -- mentioned at module level outside call position — and one is named again from
    -- another file's registry literal
    put('util.lua', 'local function alpha(x) return x + 1 end\n'
        .. 'local function beta(x) return alpha(x) * 2 end\n'
        .. 'return { alpha = alpha, beta = beta }\n')
    put('reg.lua', 'local registry = { beta }\nreturn { registry = registry }\n')

    local data = ts.extract(root)
    local function site()
        for _, c in ipairs(data.calls) do
            if c.callee == 'alpha' and c.file == 'util.lua' then return c end
        end
    end
    local c = site()
    ok(c, 'the intra-file call is there')
    -- THE CLAIM: a direct call to a same-file local fn is CONFIRMED. Being listed in
    -- the module's own export table is not dynamic dispatch, so it must not hedge.
    ok(c.to and not c.inferred, 'same-file call confirmed, not hedged by the export table')
    -- the registry reference still lands, as an EDGE (the only carrier now)
    local regged = {}
    for _, e in ipairs(data.edges) do
        if e.kind == 'reg' then regged[e.to] = true end
    end
    local beta
    for _, n in ipairs(data.nodes) do if n.name == 'beta' then beta = n end end
    ok(beta and regged[beta.id], 'the registry literal registers beta')
    -- ... and NOT as a node flag that resolution would read back
    for _, n in ipairs(data.nodes) do
        ok(not n.cbarg, 'no dispatch flag from a registry mention: ' .. n.id)
    end

    -- THE PARITY HALF: clear every disposition and let the OTHER driver decide.
    -- (Clearing matters — relink's base loop only reconsiders calls whose `to` is
    -- nil, so relinking without it measures nothing.)
    local was = { to = c.to, inferred = c.inferred }
    for _, cc in ipairs(data.calls) do
        cc.to, cc.inferred, cc.refused, cc.ext, cc.prov = nil, nil, nil, nil, nil
    end
    ts.relink(data, {})
    local now = site()
    eq(was.to, now.to)
    eq(was.inferred, now.inferred)
    vim.fn.delete(root, 'rf')
end)

test('ladder: the epistemic distribution and refusal ranking', function ()
    if not has_parser('lua') then skip 'no lua parser' end
    local ladder = require 'cartograph.ladder'
    -- luaoracle: user.lua's guess() calls roll BARE — a refused (ambiguous) call
    -- (a.pick is module-alias-resolved, on the inferred rung, not refused)
    local data = ts.extract(vim.fn.getcwd() .. '/tests/fixtures/luaoracle')
    store.ingest(data)
    local t = ladder.tally(store)
    ok(t.total > 0, 'calls counted')
    ok(t.refused >= 1, 'the ambiguous bare roll is on the refused rung')
    -- every call sits on exactly one rung (the total is the partition)
    local sum = 0
    for _, r in ipairs(ladder.RUNGS) do sum = sum + t[r] end
    eq(t.total, sum)
    -- the report ranks the refusal as a resolvable fork
    local blob = table.concat(ladder.report(store), '\n')
    ok(blob:match('refused'), blob)
    ok(blob:match('heaviest refusals'), 'forks surfaced')
    ok(blob:match('roll'), 'the ambiguous callee named')
end)

test('bash: functions, command calls, source imports, vars + df', function ()
    if not has_parser('bash') then skip 'no bash parser' end
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    local function put(f, t)
        local fd = assert(io.open(root .. '/' .. f, 'w')); fd:write(t); fd:close()
    end
    put('main.sh', table.concat({
        '#!/usr/bin/env bash',
        'CONF="/etc/app"',
        'main() {',
        '    local out',
        '    out=$(fetch_data "$CONF")',
        '    render "$out"',
        '}',
        'source ./lib.sh',
        'main "$@"',
    }, '\n'))
    put('lib.sh', table.concat({
        'fetch_data() {',
        '    curl -s "$1"',
        '}',
        'render() {',
        "    printf '%s\\n' \"$1\"",
        '}',
    }, '\n'))
    local data = ts.extract(root)
    store.ingest(data)
    local byname = {}
    for _, n in ipairs(data.nodes) do byname[n.name] = byname[n.name] or n end
    ok(byname.main and byname.fetch_data and byname.render, 'fn nodes')
    ok(byname.CONF and byname.CONF.kind == 'var', 'top-level var node')
    local function edge(kind, from, to)
        for _, e in ipairs(data.edges) do
            if e.kind == kind and e.from == from and e.to == to then return e end
        end
    end
    ok(edge('import', 'main.sh', 'lib.sh'), 'source resolves to an import edge')
    ok(edge('ref', byname.main.id, byname.fetch_data.id), 'main -> fetch_data')
    ok(edge('ref', byname.main.id, byname.render.id), 'main -> render')
    -- builtins/externals never resolve into the corpus
    for _, c in ipairs(data.calls) do
        if c.callee == 'curl' or c.callee == 'printf' then
            ok(not c.to, c.callee .. ' stays outside the corpus')
        end
    end
    -- module effects: main.sh runs at load (source + main call); lib.sh
    -- only defines
    ok(byname['main.sh'].effects, 'main.sh has load-time effects')
    ok(not byname['lib.sh'].effects, 'lib.sh is pure defs')
    -- df: main defs `out` (local + assignment) and uses CONF via $CONF
    local df = require('cartograph.df').get(byname.main)
    ok(df and #df.stmts >= 2, 'df present')
    local defs, uses = {}, {}
    for _, s in ipairs(df.stmts) do
        for _, d in ipairs(s.def) do defs[d] = true end
        for _, u in ipairs(s.use) do uses[u] = true end
    end
    ok(defs.out, 'local/assignment defs out')
    ok(uses.CONF, '$CONF expansion is a use')
    vim.fn.delete(root, 'rf')
end)

test('bash: node-local torn — a parse error does not tear the file', function ()
    -- the everything-after-first-error rule was calibrated on truncated
    -- class contexts; bash defs have no enclosing context, and one exotic
    -- construct tears 98% of testssl.sh (26k lines, error at 580) under
    -- it. spec.torn_by_node: only defs whose OWN subtree errors are torn.
    if not has_parser('bash') then skip 'no bash parser' end
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    local src = table.concat({
        '#!/usr/bin/env bash',
        'early() {',
        '    echo ok',
        '}',
        'wreck() {', -- truncated def: the parse error
        'late() {',
        '    echo fine',
        '}',
        'caller() {',
        '    late',
        '}',
    }, '\n')
    local fd = assert(io.open(root .. '/big.sh', 'w')); fd:write(src); fd:close()
    -- the test only means something while the grammar actually errors
    -- here AND recovers late() as a real def
    local p = vim.treesitter.get_string_parser(src, 'bash')
    if not p:parse()[1]:root():has_error() then
        vim.fn.delete(root, 'rf')
        skip 'grammar parses the truncated def now'
    end
    local data = ts.extract(root)
    local byname = {}
    for _, n in ipairs(data.nodes) do byname[n.name] = byname[n.name] or n end
    -- structurally intact defs before AND after the error stay matchable;
    -- the wreck either fails to extract or is torn — both honest
    ok(byname.early and not byname.early.torn, 'def before the error is NOT torn')
    ok(byname.late and not byname.late.torn, 'def after the error is NOT torn')
    ok(not byname.wreck or byname.wreck.torn, 'the wreck never becomes matchable')
    local linked
    for _, c in ipairs(data.calls) do
        if c.callee == 'late' then linked = c.to == byname.late.id end
    end
    ok(linked, 'call past the error resolves (the cascade is gone)')
    vim.fn.delete(root, 'rf')
end)

test('bash: eval aperture — namespaced defless call refuses with witness', function ()
    -- emission only, zero analyzers (the scope-model memo's contract):
    -- eval conjures what no static pass can enumerate. A call wearing a
    -- KNOWN fn namespace with no visible def is corpus-internal, not an
    -- external command — with conjuring sites present, the honest answer
    -- is refusal-with-witness. Bare unknown commands stay silent.
    if not has_parser('bash') then skip 'no bash parser' end
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    local function put(f, t)
        local fd = assert(io.open(root .. '/' .. f, 'w')); fd:write(t); fd:close()
    end
    put('core.sh', table.concat({
        'ns/defined() {',
        '    echo real',
        '}',
        'ns/boot() {',
        '    builtin eval -- "function ns/conjured { :; }"',
        '}',
    }, '\n'))
    put('user.sh', table.concat({
        'run() {',
        '    ns/defined',
        '    ns/conjured',
        '    grep -q x /dev/null',
        '}',
    }, '\n'))
    local data = ts.extract(root)
    local mod
    for _, n in ipairs(data.nodes) do
        if n.id == 'core.sh' then mod = n end
    end
    ok(mod and mod.apertures and mod.apertures[1].rule == 'eval',
        'eval witness rides the module node')
    local by = {}
    for _, c in ipairs(data.calls) do by[c.full or c.callee] = c end
    ok(by['ns/defined'] and by['ns/defined'].to, 'namespaced call with a def links')
    local conj = by['ns/conjured']
    ok(conj and not conj.to and conj.refused
        and conj.refused.rule == 'aperture', 'defless namespaced call refuses as aperture')
    ok(conj and conj.refused.witness and conj.refused.witness:match('^core%.sh:%d+$'),
        'the refusal names its witness: ' .. tostring(conj and conj.refused.witness))
    ok(by.grep and not by.grep.to and not by.grep.refused,
        'bare unknown command stays a silent external')
    vim.fn.delete(root, 'rf')
end)

test('typed strings: sql sink flow + confidence tiers', function ()
    -- sink position = CONFIDENT (the API contract types the arg);
    -- content sniffing = ~ by design (typed-strings v1)
    if not has_parser('php') then skip 'no php parser' end
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    local fd = assert(io.open(root .. '/a.php', 'w'))
    fd:write(table.concat({
        '<?php',
        'function loader() {',
        "    $t_query = 'SELECT id FROM {widgets} WHERE deleted=0';",
        '    db_query( $t_query );',
        '}',
        'function renderer() {',
        "    helper('SELECT name FROM prose_t WHERE x=1');",
        '}',
    }, '\n'))
    fd:close()
    local data = ts.extract(root)
    -- the sink call carries the FLOWED, sink-typed string
    local sq
    for _, c in ipairs(data.calls) do
        if c.callee == 'db_query' then sq = c.strarg end
    end
    ok(sq and sq.ty == 'sql' and sq.v:find('FROM {widgets}', 1, true),
        'single-assignment string flows into the sink, typed sql')
    require('cartograph.sql').attach(data)
    local edges = {}
    for _, e in ipairs(data.edges) do
        if e.kind == 'use' and e.to:match('^sql::table:') then
            edges[e.to] = e
        end
    end
    local w, pr = edges['sql::table:widgets'], edges['sql::table:prose_t']
    ok(w and not w.inferred, 'sink-typed table edge is CONFIDENT (brace pattern mined)')
    ok(pr and pr.inferred, 'content-only table edge is ~')
    vim.fn.delete(root, 'rf')
end)

test('typed strings: literal-flow analyzer — multi-def hedge, appends, heredoc', function ()
    -- the mantis cut: sequential $t_query reuse flows via the NEAREST
    -- plain assignment (hedged ~ — a branch may have chosen), `.=`
    -- appends preserve the base as a PREFIX, heredocs read verbatim
    if not has_parser('php') then skip 'no php parser' end
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    local fd = assert(io.open(root .. '/m.php', 'w'))
    fd:write(table.concat({
        '<?php',
        'function seq() {',
        "    $t_query = 'SELECT a FROM {alpha_t} WHERE x=1';",
        '    db_query( $t_query );',
        "    $t_query = 'SELECT b FROM {beta_t} WHERE y=2';",
        '    db_query( $t_query );',
        '}',
        'function appended($flag) {',
        "    $t_query = 'SELECT c FROM {gamma_t} WHERE 1=1';",
        '    if( $flag ) {',
        "        $t_query .= ' AND z=3';",
        '    }',
        '    db_query( $t_query );',
        '}',
        'function heredoc() {',
        '    $t_query = <<< SQL',
        '        SELECT d FROM {delta_t}',
        '        ORDER BY d',
        '        SQL;',
        '    db_query( $t_query );',
        '}',
    }, '\n'))
    fd:close()
    local data = ts.extract(root)
    local got = {}
    for _, c in ipairs(data.calls) do
        if c.callee == 'db_query' and c.strarg then
            got[#got + 1] = c.strarg
        end
    end
    eq(4, #got) -- every sink site recovered
    require('cartograph.sql').attach(data)
    local edges = {}
    for _, e in ipairs(data.edges) do
        if e.kind == 'use' and e.to:match('^sql::table:') then edges[e.to] = e end
    end
    -- sequential reuse: BOTH tables mined, per-site nearest def; hedged ~
    ok(edges['sql::table:alpha_t'] and edges['sql::table:alpha_t'].inferred,
        'first sequential def mines its table, hedged')
    ok(edges['sql::table:beta_t'] and edges['sql::table:beta_t'].inferred,
        'second sequential def mines its table, hedged')
    -- append: the base is a prefix; hedged (the append is a second def)
    ok(edges['sql::table:gamma_t'] and edges['sql::table:gamma_t'].inferred,
        'append-shaped flow mines the base prefix, hedged')
    -- heredoc: single def, read verbatim to its terminator: CONFIDENT
    ok(edges['sql::table:delta_t'] and not edges['sql::table:delta_t'].inferred,
        'heredoc flow is confident')
    vim.fn.delete(root, 'rf')
end)

test('typed strings: eval head is the real callee (bash code sink)', function ()
    if not has_parser('bash') then skip 'no bash parser' end
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    local fd = assert(io.open(root .. '/m.sh', 'w'))
    fd:write(table.concat({
        'ns/target() {',
        '    echo hi',
        '}',
        'run() {',
        '    eval "ns/target $arg"',
        '}',
    }, '\n'))
    fd:close()
    local data = ts.extract(root)
    local target
    for _, n in ipairs(data.nodes) do
        if n.name == 'ns/target' then target = n end
    end
    local ev
    for _, c in ipairs(data.calls) do
        if (c.full or c.callee) == 'eval' then ev = c end
    end
    ok(ev and ev.strarg and ev.strarg.ty == 'code' and ev.strarg.pre,
        'interpolated eval arg is a code-typed PREFIX')
    ok(ev and ev.traced == 'ns/target', 'the proven head token rides traced')
    ok(ev and target and ev.to == target.id, 'the eval call links to the eval´d fn')
    local linked
    for _, e in ipairs(data.edges) do
        if e.kind == 'ref' and e.to == (target or {}).id then linked = e end
    end
    ok(linked, 'run -> ns/target edge exists through the eval')
    vim.fn.delete(root, 'rf')
end)

test('treesitter: js — require() and dynamic import() are import edges', function ()
    if not has_parser('javascript') then skip 'no javascript parser' end
    local root = vim.fn.tempname(); vim.fn.mkdir(root .. '/lib', 'p')
    local function put(f, t)
        local fd = assert(io.open(root .. '/' .. f, 'w')); fd:write(t); fd:close()
    end
    put('a.js', 'function apply() { return 1 }\nmodule.exports = { apply };\n')
    put('lib/index.js', 'module.exports = { helper: () => 2 };\n')
    put('b.js', table.concat({
        "const a = require('./a');",         -- CommonJS, extensionless
        "const lib = require('./lib');",     -- resolves lib/index.js
        "const which = './a';",
        "const dyn = require(which);",       -- computed: NO edge, no guess
        "const two = require('./a', 'x');",  -- two args: not the require shape
        'module.exports = () => a.apply();',
    }, '\n'))
    put('c.js', "export async function load() { return import('./a'); }\n")
    local data = ts.extract(root)
    local imp = {}
    for _, e in ipairs(data.edges) do
        if e.kind == 'import' then imp[e.from .. '>' .. e.to] = true end
    end
    ok(imp['b.js>a.js'], "require('./a') is an import edge")
    ok(imp['b.js>lib/index.js'], "require('./lib') resolves index.js")
    ok(imp['c.js>a.js'], "dynamic import('./a') is an import edge")
    local n = 0
    for _ in pairs(imp) do n = n + 1 end
    eq(3, n) -- computed/two-arg requires produced nothing
    vim.fn.delete(root, 'rf')
end)

test('argv: kwargs classify their VALUE and carry kw; spread is marked', function ()
    if not has_parser('python') then skip 'no python parser' end
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    local fd = assert(io.open(root .. '/k.py', 'w'))
    fd:write(table.concat({
        'def my_handler(x):',
        '    return x',
        '',
        'def go():',
        '    register(callback=my_handler, retries=3)',
        '    run(sql="SELECT 1", *extra)',
        '    tail(*extra, my_handler)',
    }, '\n'))
    fd:close()
    local data = ts.extract(root)
    local by = {}
    for _, c in ipairs(data.calls) do by[c.full or c.callee] = c end
    local reg = by['register'].argv
    eq('callback', reg[1].kw, 'kwarg name rides the entry')
    ok(reg[1].k == 'func' or (reg[1].k == 'local' and reg[1].name == 'my_handler'),
        'kwarg-passed callable is VISIBLE to dispatch')
    eq('retries', reg[2].kw)
    local run = by['run'].argv
    eq('sql', run[1].kw)
    eq('lit', run[1].k, 'kwarg string literal classifies as lit')
    eq('SELECT 1', run[1].v)
    eq('spread', run[2].k, '*extra is a spread')
    eq('spread', by['tail'].argv[1].k,
        'leading spread marked: later positions unknowable')
    -- a kwarg-passed unique fn is dispatch testimony: the target must be
    -- kept alive exactly like a positional callback
    local target
    for _, n in ipairs(data.nodes) do
        if n.name == 'my_handler' then target = n end
    end
    ok(target, 'handler extracted')
    vim.fn.delete(root, 'rf')
end)

test('argv: PHP 8 named arguments unwrap to the value node', function ()
    if not has_parser('php') then skip 'no php parser' end
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    local fd = assert(io.open(root .. '/k.php', 'w'))
    fd:write('<?php\nfunction go($fn) {\n'
        .. '    register(callback: $fn, retries: 3);\n'
        .. "    sink(query: 'SELECT 1');\n"
        .. '    spread_it(...$rest);\n}\n')
    fd:close()
    local data = ts.extract(root)
    local by = {}
    for _, c in ipairs(data.calls) do by[c.full or c.callee] = c end
    eq('callback', by['register'].argv[1].kw)
    eq('local', by['register'].argv[1].k)
    eq('fn', by['register'].argv[1].name, 'named-arg $var classifies as local')
    eq('lit', by['sink'].argv[1].k)
    eq('query', by['sink'].argv[1].kw)
    eq('spread', by['spread_it'].argv[1].k, '...$rest is a spread')
    vim.fn.delete(root, 'rf')
end)

test('field alias: `local f = mod.field` makes a bare f() resolve into that module', function ()
    if not has_parser('lua') then skip 'no lua parser' end
    -- CART-0237. SE writes `local make_recipe = data_util.make_recipe` and then calls it
    -- bare 226 times. Those used to name-match a PRIVATE `local function make_recipe` in an
    -- unrelated file (a phantom, refused since CART-0230), leaving the calls unresolved
    -- while the answer sat on line 3 of every caller.
    local root = vim.fn.tempname()
    vim.fn.mkdir(root .. '/lua', 'p')
    local function put(p, s)
        local fd = assert(io.open(root .. '/' .. p, 'w')); fd:write(s); fd:close()
    end
    put('lua/util.lua', table.concat({
        'local M = {}',
        'function M.make_recipe(p) return p end',
        'return M', '' }, '\n'))
    -- a DECOY: another file's private helper with the same name. Before the binding was
    -- read, this (or its twin) is what a bare call name-matched to.
    put('lua/other.lua', table.concat({
        'local function make_recipe(x) return x end',
        'local M = {}',
        'function M.use() return make_recipe(1) end',
        'M.h = { make_recipe = make_recipe }',   -- escapes, so CART-0230 keeps it visible
        'return M', '' }, '\n'))
    put('lua/caller.lua', table.concat({
        "local util = require 'util'",
        'local make_recipe = util.make_recipe',   -- ← the alias
        'local M = {}',
        'function M.build() return make_recipe({ n = 1 }) end',
        'return M', '' }, '\n'))
    local data = ts.extract(root)

    local want
    for _, n in ipairs(data.nodes) do
        if n.name == 'M.make_recipe' and n.file == 'lua/util.lua' then want = n.id end
    end
    ok(want, 'the module member was extracted')
    -- the alias fact itself, keyed per file with the rebind counter
    local fa = (data.fieldalias or {})['lua/caller.lua']
    eq('util', fa and fa.make_recipe and fa.make_recipe.recv)
    eq('make_recipe', fa and fa.make_recipe and fa.make_recipe.member)
    eq(1, fa and fa.make_recipe and fa.make_recipe.n)

    local got
    for _, c in ipairs(data.calls) do
        if c.file == 'lua/caller.lua' and tostring(c.callee) == 'make_recipe' then got = c end
    end
    ok(got, 'the bare call was recorded')
    eq(want, got and got.to, 'it resolves to the BOUND module member, not the decoy')
    vim.fn.delete(root, 'rf')
end)

test('treesitter: an indexed callee is DYNAMIC, a literal-keyed one is not', function ()
    if not has_parser('lua') then skip 'no lua parser' end
    -- CART-0345. `fsm[event]()` selects its callee at run time, so no static answer
    -- exists — that is the `dynamic` rung, "a call the graph KNOWS IT CANNOT SEE".
    -- It is a different fact from `frontier`, which says only that WE failed to
    -- resolve, and lua declared no dynamic_callee_types so every such call landed in
    -- frontier. Measured before the fix: 2 in bravest-new-world (the FSM idiom that
    -- mod is built on) and 11 in this repo — ZERO of thirteen flagged.
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    local fd = assert(io.open(root .. '/m.lua', 'w'))
    fd:write(table.concat({
        'local M = {}',
        'function M.go(fsm, event, t, i)',
        '  fsm[event](fsm)',            -- DYNAMIC: the member is runtime state
        '  M.handlers["init"]()',       -- static: the member is written down
        '  t[1]()',                     -- static: a numeric literal key
        '  M.plain()',                  -- static: an ordinary call
        'end',
        'return M',
    }, '\n') .. '\n')
    fd:close()
    store.ingest(ts.extract(root))

    local seen = {}
    for _, c in ipairs(store.data.calls or {}) do
        seen[(c.full or c.callee or '?')] = c.dynamic and true or false
    end
    eq(true, seen['fsm[event]'], 'a computed member is dynamic: ' .. vim.inspect(seen))
    -- ★ A LITERAL KEY IS NOT DYNAMIC. Claiming we cannot see a member that is
    -- written down would be a false negative fact, and it is not a rare shape:
    -- measured 11 literal-keyed callees against 11 computed ones in this repo.
    -- (and since CART-0470 lua keys it as the member it names: `M.handlers.init`)
    eq(false, seen['M.handlers.init'], 'a quoted key names its member: ' .. vim.inspect(seen))
    eq(false, seen['t[1]'], 'a numeric key too')
    eq(false, seen['M.plain'], 'and an ordinary call is untouched')
    vim.fn.delete(root, 'rf')
end)

test('treesitter: a template that reuses its host extension is NOT that language', function ()
    if not has_parser('php') then skip 'no php parser' end
    -- CART-0347. `x.blade.php` ends in `.php`, so lang_for claimed 96 Laravel templates
    -- per grocy — and the php grammar does NOT error on them: a blade file has no
    -- `<?php` tag, so the whole file parses as inline text (has_error=false, one named
    -- child). Valid php, semantically empty. What came out was 192 FABRICATED nodes, a
    -- module + a region per file named after a template directive, while the 1608 calls
    -- those templates contain stayed invisible. A silent parse success is worse than a
    -- parse failure, because nothing anywhere says the file yielded nothing.
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    local function w(name, body)
        local fd = assert(io.open(root .. '/' .. name, 'w')); fd:write(body); fd:close()
    end
    w('real.php', "<?php\nfunction realFn() { return 1; }\n")
    w('page.blade.php', "@extends('layout.default')\n@php helper_call(); @endphp\n")
    store.ingest(ts.extract(root))

    local byfile = {}
    for _, n in ipairs(store.data.nodes or {}) do
        byfile[n.file] = (byfile[n.file] or 0) + 1
    end
    ok((byfile['real.php'] or 0) > 0, 'plain php still extracts: ' .. vim.inspect(byfile))
    eq(nil, byfile['page.blade.php'], 'the template mints NOTHING: ' .. vim.inspect(byfile))
    vim.fn.delete(root, 'rf')
end)

-- ── what `.h` means is a property of the TREE (CART-0410) ──────────────────────────

test('treesitter: a C++ header named .h is parsed as C++, not C', function ()
    if not (has_parser('c') and has_parser('cpp')) then skip 'no c/cpp parser' end
    -- spec/c.lua claims `.h`; spec/cpp.lua claims only .hpp/.hh/.hxx. So every C++
    -- project using the ordinary convention had ALL its headers parsed with the C
    -- grammar — and `class Foo { … }` is NOT an error in C: `class Foo` reads as
    -- type + declarator and the body as its compound_statement, so the whole class
    -- becomes ONE function_definition that every method prototype inside resolves
    -- to, inheriting the class's field list as its own rows.
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    local function w(name, body)
        local fd = assert(io.open(root .. '/' .. name, 'w')); fd:write(body); fd:close()
    end
    w('thing.h', table.concat({
        'class Thing',
        '{',
        'public:',
        '    int   width;',
        '    int   height;',
        '    void  init(int w, int h);',
        '    int   area();',
        '};',
    }, '\n') .. '\n')
    w('thing.cpp', 'void Thing::init(int w, int h) { width = w; height = h; }\n')
    store.ingest(ts.extract(root))

    eq('cpp', store.data.h_lang, 'the graph CARRIES the decision, for later re-parses')
    local kinds = {}
    for _, n in ipairs(store.data.nodes or {}) do
        if n.file == 'thing.h' then kinds[n.kind] = (kinds[n.kind] or 0) + 1 end
    end
    -- under the C misparse the header minted free-floating `function` nodes for the
    -- prototypes; under C++ a prototype is a DECLARATION and mints no definition
    eq(nil, kinds['function'], 'no fabricated free functions in the header: '
        .. vim.inspect(kinds))
    vim.fn.delete(root, 'rf')
end)

-- ── CART-0439: a MACRO between `class` and its NAME dissolves the whole class ──
--
-- THE SHAPE GUARDED: `class V8_EXPORT_PRIVATE Foo : public Base { … };` — an export /
-- attribute macro sitting between the `class` keyword and the class name. The cpp
-- grammar terminates the class_specifier AT THE MACRO (which becomes the specifier's
-- `name`), the real class name falls into an ERROR or a bare declarator, and the class
-- BODY becomes a function_definition's compound_statement whose access specifiers are
-- labeled_statements. 903 declarations in v8 alone, and the dominant class-declaration
-- idiom of any C++ library with an export macro.
--
-- THE RED CONDITION: without spec/cpp.lua's `src_repair`, this fixture yields ZERO class
-- nodes and ZERO method nodes — every member is harvested as a FREE FUNCTION, and the
-- class, its methods, its base clause and its access specifiers do not exist at all.
-- (Measured on v8's src/objects/tagged.h: 59 functions, 0 classes, 0 methods.)
test('treesitter: a macro before the class name does not dissolve the class', function ()
    if not (has_parser('c') and has_parser('cpp')) then skip 'no c/cpp parser' end
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    local function w(name, body)
        local fd = assert(io.open(root .. '/' .. name, 'w')); fd:write(body); fd:close()
    end
    -- a .cc is required for the repo-shape rule to answer `cpp` for the .h
    w('use.cc', 'int use() { return 0; }\n')
    w('macro.h', table.concat({
        'class LIB_EXPORT Widget : public Base {',
        ' public:',
        '  int area() { return w * h; }',
        '  void init(int a, int b) { w = a; h = b; }',
        ' private:',
        '  int w;',
        '  int h;',
        '};',
    }, '\n') .. '\n')
    -- NEGATIVE CONTROL 1: an ordinary class must keep exactly the nodes it has today.
    w('plain.h', table.concat({
        'class Widget2 : public Base {',
        ' public:',
        '  int area() { return w * h; }',
        '  void init(int a, int b) { w = a; h = b; }',
        ' private:',
        '  int w;',
        '};',
    }, '\n') .. '\n')
    -- NEGATIVE CONTROL 2: a function whose RETURN TYPE is an elaborated type specifier
    -- is the one other thing that parses as `function_definition` with a bodyless
    -- class/struct specifier in its `type:` field. It must stay a function and must
    -- NOT have its return type blanked.
    w('elab.h', table.concat({
        'struct Point make_point() { return Point(); }',
        'class JitPage* jit_page() { return page_; }',
    }, '\n') .. '\n')
    store.ingest(ts.extract(root))
    eq('cpp', store.data.h_lang, 'the .cc makes this a C++ tree')

    local byfile = {}
    for _, n in ipairs(store.data.nodes or {}) do
        local f = byfile[n.file] or { kinds = {}, names = {} }
        byfile[n.file] = f
        f.kinds[n.kind .. (n.ctype and ('/' .. n.ctype) or '')] =
            (f.kinds[n.kind .. (n.ctype and ('/' .. n.ctype) or '')] or 0) + 1
        f.names[n.name] = n
    end
    local m, pl, el = byfile['macro.h'], byfile['plain.h'], byfile['elab.h']

    -- THE FIX: the class is a class, and its members are ITS methods.
    ok(m.names['Widget'] and m.names['Widget'].ctype == 'struct',
        'the class node exists: ' .. vim.inspect(m.kinds))
    ok(m.names['Widget::area'], 'Widget::area is a qualified method: '
        .. vim.inspect(vim.tbl_keys(m.names)))
    ok(m.names['Widget::init'], 'Widget::init is a qualified method')
    eq('method', m.names['Widget::area'].kind, 'and it is a METHOD, not a free function')
    eq(nil, m.names['area'], 'no bare free-function twin survives')
    eq(nil, m.names['LIB_EXPORT'], 'the macro is never mistaken for the class')

    -- NEGATIVE CONTROL 1: the plain class is untouched — same shape as the macro one.
    ok(pl.names['Widget2'] and pl.names['Widget2'].ctype == 'struct', 'plain class kept')
    ok(pl.names['Widget2::area'] and pl.names['Widget2::init'], 'plain methods kept')
    eq(m.kinds['method'], pl.kinds['method'],
        'the repaired class mints exactly the method count the ordinary one does')

    -- NEGATIVE CONTROL 2: elaborated-type returns stay free functions, none dissolved.
    ok(el.names['make_point'] and el.names['make_point'].kind == 'function',
        'struct-returning function stays a function: ' .. vim.inspect(el.kinds))
    ok(el.names['jit_page'] and el.names['jit_page'].kind == 'function',
        'class-pointer-returning function stays a function')
    eq(nil, el.kinds['var/struct'], 'and neither mints a phantom class')
    vim.fn.delete(root, 'rf')
end)

-- ★ THE OTHER HALF OF THE SAME GUARD, at the spec level: the repair is LENGTH-
-- PRESERVING (every byte offset, line and column in the graph must still address the
-- raw file) and it must FIRE ONLY on a parse that is already wrong — it is gated on the
-- tree, not on a macro list, so a well-formed construct must never reach it.
test('treesitter: cpp src_repair is length-preserving and fires only on a wreck', function ()
    if not has_parser('cpp') then skip 'no cpp parser' end
    local cpp = require 'cartograph.spec.cpp'
    local function repair(src)
        local moved = false
        for _ = 1, 4 do
            local r = vim.treesitter.get_string_parser(src, 'cpp'):parse()[1]:root()
            local fixed = cpp.src_repair(r, src)
            if not fixed then break end
            src, moved = fixed, true
        end
        return src, moved
    end
    local fires = {
        'class LIB_EXPORT Foo { void m(); };\n',
        'class LIB_EXPORT Foo : public Base { public: void m(); };\n',
        'template <typename T>\nclass LIB_PTR Tagged<T> : public B { public: void m(); };\n',
        -- two macros need two rounds; the fixpoint loop is why the caller iterates
        'class LIB_EXPORT LIB_NODISCARD Foo { public: void m(); };\n',
    }
    for _, src in ipairs(fires) do
        local out, moved = repair(src)
        ok(moved, 'repaired: ' .. src)
        eq(#src, #out, 'LENGTH PRESERVED (every range still addresses the raw file)')
        local r = vim.treesitter.get_string_parser(out, 'cpp'):parse()[1]:root()
        ok(r:sexpr():find('class_specifier name: (type_identifier)', 1, true)
            or r:sexpr():find('class_specifier name: (template_type', 1, true),
            'and it parses as a class now: ' .. r:sexpr():sub(1, 120))
    end
    local quiet = {
        'class Foo : public Base { public: void m(); };\n',   -- ordinary class
        'struct Foo make() { return Foo(); }\n',               -- elaborated return
        'class JitPage* JitPage() { return jit_page_; }\n',    -- ptr elaborated return
        'class LIB_EXPORT Foo;\n',                             -- forward declaration
        -- the class name is REAL here; the wreck comes from a macro in the BASE
        -- CLAUSE, and blanking the name would DESTROY it (measured: it cost v8's
        -- operations.h its EffectHandler struct and both its methods)
        'struct TSCallDescriptor : public NON_EXPORTED_BASE(ZoneObject) { int f; };\n',
        -- `final` is a class-virt-specifier, not the class name
        'class PackNode final : public NON_EXPORTED_BASE(ZoneObject) { int f; };\n',
    }
    for _, src in ipairs(quiet) do
        local r = vim.treesitter.get_string_parser(src, 'cpp'):parse()[1]:root()
        eq(nil, cpp.src_repair(r, src), 'must NOT fire on: ' .. src)
    end
end)


test('treesitter: a pure-C tree keeps .h as C — the fix costs it nothing', function ()
    if not (has_parser('c') and has_parser('cpp')) then skip 'no c/cpp parser' end
    -- The reason this is a REPO-SHAPE rule and not `.h → cpp` outright: measured on
    -- real C headers, the C++ grammar LOSES real declarations (openfirmware 2196 →
    -- 2050 def nodes, a run of file-scope `int x;` swallowed after one construct puts
    -- the parser in an error state). A tree with no C++ source must never pay that.
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    local function w(name, body)
        local fd = assert(io.open(root .. '/' .. name, 'w')); fd:write(body); fd:close()
    end
    w('api.h', 'int currow;\nint curcol;\nvoid api_init(void);\n')
    w('api.c', 'void api_init(void) { currow = 0; }\n')
    store.ingest(ts.extract(root))

    eq('c', store.data.h_lang, 'no C++ source in the tree → .h stays C')
    local names = {}
    for _, n in ipairs(store.data.nodes or {}) do
        if n.file == 'api.h' then names[n.name or '?'] = true end
    end
    ok(names.currow and names.curcol,
        'the file-scope declarations survive: ' .. vim.inspect(names))
    vim.fn.delete(root, 'rf')
end)

test('treesitter: the .h decision invalidates BOTH by-extension memos', function ()
    -- elang_for and parse_lang_for each memoize on the bare extension, and their
    -- comment used to argue that could never go stale ("the registry is static").
    -- True about the registry, and the wrong question: the key must be as fine as
    -- the answer. set_h_lang is the single writer and the single invalidator.
    local before = ts.h_lang()
    ts.set_h_lang('c')
    eq('c', ts.lang_of('x.h'));    eq('c', ts.parse_lang('x.h'))
    ts.set_h_lang('cpp')
    eq('cpp', ts.lang_of('x.h'));  eq('cpp', ts.parse_lang('x.h'))
    ts.set_h_lang('c')
    eq('c', ts.lang_of('x.h'));    eq('c', ts.parse_lang('x.h'))
    eq('c', ts.lang_of('x.c'), '.c is never touched by the override')
    ts.set_h_lang(before)
end)

test('treesitter: the shape rule reads the WHOLE list, never a batch', function ()
    -- A worker sees a BATCH. A batch of include/*.h contains no C++ source, so a
    -- worker deriving this itself would answer C for a C++ repo and ship a chunk
    -- parsed against a different grammar than its siblings. The parent decides.
    eq('c',   ts.h_lang_for { 'a.c', 'b.h' })
    eq('cpp', ts.h_lang_for { 'a.cpp', 'b.h' })
    eq('cpp', ts.h_lang_for { 'src/a.cc', 'include/b.h' })
    eq('c',   ts.h_lang_for { 'include/only.h' }, 'a headers-only batch is NOT evidence')
    eq('c',   ts.h_lang_for {})
end)

test('treesitter: a disclaimed suffix is decided PER FILE, in either order', function ()
    -- CART-0412. elang_for/parse_lang_for memoize on the BARE EXTENSION, while the
    -- ext_disclaim test reads the FULL FILENAME — so `x.php` and `v.blade.php` shared
    -- one cache key and could not have different answers. Whichever resolved first
    -- decided for both: order A restored exactly the fabrication CART-0347 removed,
    -- order B blanked every real php file in the process. Both directions wrong, and
    -- which one you got depended on walk order.
    --
    -- The fix is structural, not a special case: cache the by-EXTENSION half (plus the
    -- disclaim list) and run the per-FILE test on every call. A cache key must be as
    -- fine as the answer it stores.
    for _, order in ipairs({ { 'a.php', 'a.blade.php' }, { 'b.blade.php', 'b.php' } }) do
        -- a fresh process is not available inside one spec run, and the memo is what is
        -- under test — so assert BOTH orders against the same warm memo, which is
        -- strictly harder than the two-process reproduction that found it.
        for _, f in ipairs(order) do
            -- NOT `cond and nil or 'php'` — in Lua that yields 'php' on BOTH branches,
            -- because `and nil` falls straight through to the `or`. Written that way
            -- first, and it asserted the opposite of the intent for the template.
            local want
            if not f:match('%.blade%.php$') then want = 'php' end
            eq(want, ts.lang_of(f), 'lang_of ' .. f .. ' after ' .. table.concat(order, ','))
            eq(want, ts.parse_lang(f), 'parse_lang ' .. f)
        end
    end
end)

test('treesitter: caching the disclaim decision would poison the extension', function ()
    -- the specific regression: resolving a template FIRST must not teach the memo that
    -- `php` means nothing. This is the direction that silently blanks a language, and
    -- a blanked language extracts nothing — absence rendered as silence.
    eq(nil, ts.parse_lang('tpl/first.blade.php'))
    eq('php', ts.parse_lang('src/Real.php'), 'the template must not have poisoned .php')
    eq(nil, ts.lang_of('tpl/second.blade.php'), 'and the real file must not un-disclaim it')
end)

-- ── CART-0479: a FILE-SCOPE mention has an owner ───────────────────────────
-- Every var use edge used to hang off the enclosing function, and `fn_at` is
-- nil at file scope, so module-level reads and writes were DROPPED. Measured
-- consequence on mantis: 2131 of 2537 vars had no use edge of any kind and the
-- state atlas read `const` over the empty set. The fn-ref branch in the same
-- loop had always fallen back to the FILE node; these tests pin that the var
-- branch now does too, and pin the two things that must NOT move with it.

--- every use edge into `to`, as { [from] = rw }
local function uses_into(data, to)
    local out = {}
    for _, e in ipairs(data.edges) do
        if e.kind == 'use' and e.to == to then out[e.from] = e.rw or true end
    end
    return out
end

local function var_id(data, name)
    for _, n in ipairs(data.nodes) do
        if n.kind == 'var' and n.name == name then return n.id end
    end
end

test('file scope: a php module-level read/write is a use edge FROM THE MODULE', function ()
    if not has_parser('php') then skip 'no php parser' end
    local root = mkroot('cfg.php', '<?php\n'
        .. "$g_root = '/srv';\n"                      -- def line: not a use
        .. "$g_tmp = $g_root . '/tmp';\n"             -- file-scope READ of g_root
        .. "$g_root = '/opt';\n"                      -- see the rival note below
        .. 'function get_tmp() {\n'
        .. '    global $g_tmp;\n'
        .. '    return $g_tmp;\n'
        .. '}\n')
    local data = ts.extract(root)
    local root_id, tmp_id = var_id(data, 'g_root'), var_id(data, 'g_tmp')
    ok(root_id and tmp_id, 'both globals are var nodes')
    -- THE MODULE IS THE READER. Its node id IS the file path, so `from` stays a
    -- resolvable node id and every consumer that does store.node(u.from) gets a
    -- node with a `.file` — which is what makes lsp references land in the right
    -- document and the browser able to preview the row.
    eq(1, uses_into(data, root_id)['cfg.php'], 'g_root is READ at file scope (rw=1)')
    -- and the function half is untouched: it still owns its own edge
    local into_tmp = uses_into(data, tmp_id)
    ok(into_tmp['cfg.php::get_tmp@4'], 'the function still owns its read of g_tmp')
    vim.fn.delete(root, 'rf')
end)

test('file scope: a file with NO functions is scanned at all', function ()
    if not has_parser('php') then skip 'no php parser' end
    -- THE GATE, not the fallback. Two places in extract read "this file has
    -- functions" as a proxy for "a mention could have an owner", so a pure
    -- config file — the shape that holds the most module state in a php app —
    -- never had its mentions collected, and the fallback would have been dead
    -- code for exactly the files that needed it.
    local root = mkroot('defaults.php', '<?php\n'
        .. "$g_base = '/var/www';\n"
        .. "$g_cache = $g_base . '/cache';\n")
    local data = ts.extract(root)
    local base = var_id(data, 'g_base')
    eq(1, uses_into(data, base)['defaults.php'],
        'a var-only file still produces the read edge')
    vim.fn.delete(root, 'rf')
end)

test('file scope: a lua SHADOW is not a re-assignment', function ()
    if not has_parser('lua') then skip 'no lua parser' end
    -- THE FABRICATION THIS FIX HAD TO AVOID. `local x = 1` / `local x = 2` mints
    -- two var nodes; the mention loop resolves BOTH mentions to the first, so
    -- the second def line would have arrived as a write claiming x@0 was
    -- reassigned. Lua says it is a new binding. Whether a redefinition is a
    -- shadow or a re-assignment is CART-0500's spec axis; until it exists the
    -- skip is widened to any same-file homonym's def line, which under-reports
    -- rather than fabricating.
    local root = mkroot('sh.lua', 'local x = 1\nprint(x)\nlocal x = 2\nprint(x)\n')
    local data = ts.extract(root)
    local first
    for _, n in ipairs(data.nodes) do
        if n.kind == 'var' and n.name == 'x' and not first then first = n.id end
    end
    ok(first, 'the first binding is a node')
    local rw = uses_into(data, first)['sh.lua']
    ok(rw, 'file-scope reads of x do attach')
    eq(1, rw, 'READ only — no write edge claims the shadow reassigned it')
    vim.fn.delete(root, 'rf')
end)

test('file scope: opening the gate did NOT open the fn-ref half', function ()
    if not has_parser('php') then skip 'no php parser' end
    -- CART-0501, and it is a scoping decision worth pinning rather than a
    -- feature: letting the fn-ref branch run for newly-gated files took mantis
    -- from 751 reg edges to 4047, and 97% of its reg occurrences are in CALL
    -- position, not registration position — because `iscall` is a hardcoded
    -- four-name list that php's `function_call_expression` is not in
    -- (CART-0499). Scaling a known-wrong classification 5.4x is not coverage.
    -- DELETE THIS TEST when CART-0499 lands and CART-0501 removes the guard.
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    write(root, 'api.php', { '<?php', 'function unique_worker() { return 1; }' })
    write(root, 'data.php', { '<?php', "$g_map = array( 'go' => 'unique_worker' );",
        '$g_ref = unique_worker;' })
    local data = ts.extract(root)
    for _, e in ipairs(data.edges) do
        ok(not (e.kind == 'reg' and e.from == 'data.php'),
            'a var-only file mints no reg edge while the guard stands')
    end
    ok(var_id(data, 'g_map'), 'but its vars are still nodes')
    vim.fn.delete(root, 'rf')
end)

-- CART-0734. php dispatches through a variable four common ways, and the calls
-- query required `name: (name)`, so `$obj->$method()` and `$obj::$method()`
-- matched NOTHING — no call record, hence no callee, no refusal, and nothing for
-- census.disp to classify. A method reached only that way had no incoming call
-- and entered the dead-code population.
--
-- THE GUARD IS THAT THEY ARRIVE *DYNAMIC*, not resolved. The honest answer to
-- `$obj->$method()` is "a call whose target this graph cannot name" — inventing a
-- target by tail-matching the variable's name would be the fabrication the
-- absence vocabulary exists to prevent.
test('php: a call dispatched through a variable is RECORDED and dynamic', function ()
    if not has_parser('php') then skip 'no php parser' end
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    local fd = assert(io.open(root .. '/d.php', 'w'))
    fd:write(table.concat({
        '<?php',
        'class T { public function handle() { return 1; } }',
        'class D {',
        '  public function run($obj, $method) {',
        '    $obj->$method();',      -- variable method
        '    $obj->{$method}();',    -- braced: NORMALISES to the same shape
        '    $obj::$method();',      -- variable static method
        '    $obj->handle();',       -- the control: a NAMED call still resolves
        '  }',
        '}',
    }, '\n'))
    fd:close()
    local data = ts.extract(root)
    vim.fn.delete(root, 'rf')
    local dyn, named = 0, 0
    for _, c in ipairs(data.calls or {}) do
        local callee = require('cartograph.callrec').callee(c)
        if c.dynamic then
            dyn = dyn + 1
            eq('$method', callee, 'a dynamic callee keeps its sigil, so the answer says WHAT it is')
            eq(nil, c.to, 'and names no target: the graph cannot see through a variable')
        elseif callee == 'handle' then named = named + 1 end
    end
    eq(3, dyn, 'all three variable-dispatch forms are recorded (braced included)')
    eq(1, named, 'the named control is unaffected')
end)

-- CART-0734, the second half and the one that was NOT php-specific. nvim's
-- Query:iter_matches caps in-progress matches (default 256) and DISCARDS the
-- overflow silently. A statement that is one long fluent chain reaches the cap,
-- and the calls simply never appear — absent, which nothing can hedge.
-- MEASURED on sylius at the then-shipped build, before any php change: 173 calls
-- missing purely to the cap, in the files that chain the most, with no counter
-- moving. This asserts the cap is not back.
test('treesitter: a long fluent chain does not silently lose calls to the match cap', function ()
    if not has_parser('php') then skip 'no php parser' end
    local N = 400 -- comfortably past the 256 default
    local chain = {}
    for _ = 1, N do chain[#chain + 1] = '->step()' end
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    local fd = assert(io.open(root .. '/chain.php', 'w'))
    fd:write('<?php\nclass B { public function step() { return $this; } }\n'
        .. 'function build($b) {\n  return $b' .. table.concat(chain) .. ';\n}\n')
    fd:close()
    local data = ts.extract(root)
    vim.fn.delete(root, 'rf')
    local n = 0
    for _, c in ipairs(data.calls or {}) do
        if require('cartograph.callrec').callee(c) == 'step' then n = n + 1 end
    end
    eq(N, n, 'every link of the chain is a call record — a dropped match is an '
        .. 'ABSENT call, and absence is the one disposition nothing can hedge')
end)

-- CART-0722. The registering-annotation list is SUPPLIED, so a private
-- framework's annotation can never be on it, and no amount of curating a shared
-- list reaches elasticsearch's own @EntitlementTest (456 registered members).
-- The OBSERVED route asks the corpus instead: a file that reads an annotation
-- reflectively by class literal AND invokes reflectively is a registrar this
-- graph can point at, and `regfrom` names it.
--
-- ★ THE NEGATIVE ARM IS THE LOAD-BEARING ONE. "Read reflectively" ALONE is
-- measured-WRONG on the very corpus this was built for: elasticsearch's
-- PluginIntrospector reads isAnnotationPresent(Deprecated.class) twice purely
-- to REPORT deprecation and contains no reflective invoke at all. A read-only
-- rule would mint an alibi for every @Deprecated member on server — reviving
-- the exact false alibi CART-0720 removes. Reporter.java is that shape.
--
-- ★ AND THE POSITIVE ARM PINS THE GRANULARITY. The read and the invoke sit in
-- DIFFERENT METHODS of the same file, which is the measured
-- RestEntitlementsCheckAction shape (read at :100 in getTestEntries, invoke at
-- :184 in createFunctionForMethod, one hop apart through a closure). A future
-- "tighten this to function level" now fails here instead of silently losing
-- the whole population it was built to catch.
test('java: an annotation the corpus reads AND invokes registers; one it only reads does not', function ()
    if not has_parser('java') then skip 'no java parser' end
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    local function put(name, lines)
        local fd = assert(io.open(root .. '/' .. name, 'w'))
        fd:write(table.concat(lines, '\n')); fd:close()
    end
    -- THE REGISTRAR: reads in one method, invokes in another
    put('HookRunner.java', {
        'package com.example.obs;',
        'import java.lang.reflect.Method;',
        'class HookRunner {',
        '    void collect(Class<?> c) {',
        '        for (Method m : c.getDeclaredMethods()) {',
        '            if (m.getAnnotation(ObsHook.class) != null) { keep(m); }',
        '        }',
        '    }',
        '    Object make(Method m) throws Exception { return m.invoke(null); }',
        '    void keep(Method m) { }',
        '}' })
    -- READS AND NEVER INVOKES: the PluginIntrospector shape
    put('Reporter.java', {
        'package com.example.obs;',
        'import java.lang.reflect.Method;',
        'class Reporter {',
        '    boolean flagged(Method m) { return m.isAnnotationPresent(ObsInert.class); }',
        '}' })
    put('Actions.java', {
        'package com.example.obs;',
        'class Actions {',
        '    @ObsHook static void hooked() { }',
        '    @ObsInert static void inert() { }',
        '    static void plain() { }',
        '}' })
    local data = ts.extract(root)
    vim.fn.delete(root, 'rf')
    store.ingest(data)
    local byname = {}
    for _, n in ipairs(data.nodes) do byname[n.name] = n end
    local hooked, inert, plain = byname['Actions::hooked'],
        byname['Actions::inert'], byname['Actions::plain']
    ok(hooked and inert and plain, 'the three arms extracted')
    -- the CANDIDATE marks are carried on both annotated defs: neither name is
    -- on the supplied list, so the def side alone cannot tell them apart
    eq({ 'ObsHook' }, hooked.annos)
    eq({ 'ObsInert' }, inert.annos)
    eq(nil, plain.annos, 'an unannotated def carries no candidate marks')
    -- ...and the CORPUS tells them apart
    ok(hooked.regfrom and hooked.regfrom:match('HookRunner%.java$'),
        'read + invoke in one file registers, and names that file: '
            .. tostring(hooked.regfrom))
    eq(nil, inert.regfrom,
        'a file that READS an annotation and never invokes registers nothing')
    -- and liveness reads it, with the witness in the alibi
    local ali = lint.alibi(store)
    local function cb(n)
        for _, a in ipairs(ali(n).alibis) do
            if a.kind == 'callback-arg' then return a end
        end
        return nil
    end
    local a = cb(hooked)
    ok(a, 'the observed registration is an alibi')
    ok(a and a.why and a.why:find('read by reflection', 1, true),
        'the alibi states the OBSERVED premise, not the supplied one')
    eq(nil, cb(inert), 'the read-only annotation buys no alibi')
end)

--- ★★★ A BRACKETED KEY IS STILL A KEY (CART-0927). lua's `functions` query asked
--- for `name: (identifier)`, so `{ k = fn }` minted and `{ ["k"] = fn }` did not —
--- 2911 of wow's 45445 functions, 6.5% of the corpus, concentrated in the Ace3
--- widget tables every addon embeds. With no node there is nothing for a
--- registration edge to point at and the body's flow rows have no owner.
--- ⚠ BOTH DIRECTIONS ARE PINNED. A clause that over-matches would mint the
--- POSITIONAL field too — which is a different bug needing a synthetic name, not
--- this fix — so the negative half asserts exactly what stays unminted.
test('treesitter: a bracketed STRING or NUMBER key mints its function', function ()
    if not has_parser('lua') then skip 'no lua parser' end
    local root = vim.fn.tempname()
    vim.fn.mkdir(root, 'p')
    local fd = assert(io.open(root .. '/m.lua', 'w'))
    fd:write(table.concat({
        'local methods = {',
        '\t["OnAcquire"] = function (self) return self end,',
        '\t[1] = function (self) return self end,',
        '\tplain = function (self) return self end,',
        '\t[ [==[long]==] ] = function (self) return self end,',
        '}',
        'return methods',
    }, '\n'))
    fd:close()
    local byname = {}
    for _, n in ipairs(ts.extract(root).nodes) do
        if n.kind == 'function' then byname[n.name] = true end
    end
    -- ★ THE NAME IS THE STRING'S CONTENT, NEVER ITS DELIMITERS. Measured before
    -- the strip: `"\"OnAcquire\""`. A quoted name matches no call site and reads
    -- as a distinct symbol to every consumer keying on `.name`.
    ok(byname['OnAcquire'], 'a bracketed string key mints, unquoted')
    ok(not byname['"OnAcquire"'], 'and the delimiters are NOT part of the name')
    ok(byname['1'], 'a bracketed number key mints')
    ok(byname['plain'], 'and the bare-key case is unchanged')
    ok(byname['long'], 'a long-bracket string key mints, unbracketed')
end)

--- ★ THE NEGATIVE HALF: the shapes this clause must NOT reach. Each is a separate
--- decision with its own cost, measured in the CART-0927 A/B — the return position
--- and the IIFE move `fn_at` attribution off the enclosing function and break the
--- declared rule that a call in a top-level anonymous function is owned by the
--- REGION (see `toplevel:` above); a POSITIONAL field has no key to name it with.
test('treesitter: the other unminted positions stay unminted, deliberately', function ()
    if not has_parser('lua') then skip 'no lua parser' end
    local root = vim.fn.tempname()
    vim.fn.mkdir(root, 'p')
    local fd = assert(io.open(root .. '/m.lua', 'w'))
    fd:write(table.concat({
        'local t = { function (a) return a end }', -- POSITIONAL: no key at all
        'local u = (function () return 1 end)()',  -- the IIFE
        'local v = t or function (b) return b end', -- under a binary expression
        'return function (c) return c end',        -- the return position
    }, '\n'))
    fd:close()
    local n_fn = 0
    for _, n in ipairs(ts.extract(root).nodes) do
        if n.kind == 'function' then n_fn = n_fn + 1 end
    end
    eq(0, n_fn, 'none of the four shapes mints — each is its own decision')
end)

--- ★★★ A NESTED RETURNED CLOSURE IS A NODE, A TOP-LEVEL ONE IS NOT (CART-0926).
--- The two shapes share one parent chain and need opposite answers, so the test
--- that matters is the PAIR — either alone passes for a rule that does the wrong
--- thing to the other. The top-level half is also asserted from the other side by
--- `toplevel: a call inside a top-level anonymous function is owned too`.
test('treesitter: a NESTED returned closure mints, a TOP-LEVEL one does not', function ()
    if not has_parser('lua') then skip 'no lua parser' end
    local root = vim.fn.tempname()
    vim.fn.mkdir(root, 'p')
    local fd = assert(io.open(root .. '/m.lua', 'w'))
    fd:write(table.concat({
        'local function reader(v)',
        '\treturn function (spec) return spec + v end',  -- NESTED: minted
        'end',
        'return function (M) return reader(M) end',      -- TOP-LEVEL: region's
    }, '\n'))
    fd:close()
    local byname = {}
    for _, n in ipairs(ts.extract(root).nodes) do
        if n.kind == 'function' then byname[n.name] = true end
    end
    ok(byname['reader'], 'the enclosing function is unchanged')
    ok(byname['reader#ret'], 'the NESTED returned closure is a node, named for its owner')
    -- ★ the top-level one would be `fn#ret` or `m#ret`; assert the ABSENCE by
    -- counting, because any name it took would be wrong
    local n_fn = 0
    for _ in pairs(byname) do n_fn = n_fn + 1 end
    eq(2, n_fn, 'exactly two: the top-level factory stays part of its region')
end)

test('treesitter: relink reads a function\'s df-defined names ONCE, however many calls ask (CART-1440)', function ()
    -- one function, a local it defines, and many calls inside it: each call's binding check (is the callee a local
    -- this function defines?) used to decode the whole df again — 60,613 decodes in one relink of our graph
    local body = { 'local function many()', '  local helper = load()' }
    for i = 1, 40 do body[#body + 1] = ('  helper(%d); other%d()'):format(i, i) end
    body[#body + 1] = 'end'
    body[#body + 1] = 'return many'
    local root = mkroot('m.lua', table.concat(body, '\n') .. '\n')
    local dfmod = require 'cartograph.df'
    local real, calls = dfmod.stmts, {}
    dfmod.stmts = function (f, ...) calls[f] = (calls[f] or 0) + 1; return real(f, ...) end
    local okx, data = pcall(ts.extract, root)
    dfmod.stmts = real
    if not okx then error(data) end
    local worst = 0
    for _, n in pairs(calls) do if n > worst then worst = n end end
    ok(next(calls) ~= nil, 'the binding check read df at all')
    ok(worst <= 2, 'one node\'s df decoded ' .. worst .. ' times (40 calls ask)')
    vim.fn.delete(root, 'rf')
end)

test('treesitter: dedupe_reg REPORTS the file of every copy it drops — the cache save rewrites only reported files (CART-1439)', function ()
    local at = function (l) return { start = { line = l, char = 0 }, ['end'] = { line = l, char = 1 } } end
    local edges = {
        { kind = 'reg', from = 'a.py', to = 'u.py::f@5', at = { at(3) } },
        { kind = 'reg', from = 'a.py', to = 'u.py::f@5', at = { at(3) } },
        { kind = 'reg', from = 'b.py::g@1', to = 'u.py::f@5', at = { at(9) } },
        { kind = 'ref', from = 'c.py::h@2', to = 'u.py::f@5', at = { at(4) } },
    }
    local touched = {}
    eq(1, ts.dedupe_reg(edges, touched))
    eq(3, #edges)
    eq(true, touched['a.py'], 'the file whose copy was dropped is reported')
    eq(nil, touched['b.py'], 'a file with nothing dropped is not')
end)

test('treesitter: dedupe_reg decides a tie on one line by the LATER column, in either list order (CART-2147)', function ()
    local at = function (l, c) return { start = { line = l, char = c }, ['end'] = { line = l, char = c + 1 } } end
    for _, order in ipairs({ { 0, 52 }, { 52, 0 } }) do
        local edges = {
            { kind = 'reg', from = 'control.lua', to = 'control.lua::on_x@9', at = { at(1400, order[1]) } },
            { kind = 'reg', from = 'control.lua', to = 'control.lua::on_x@9', at = { at(1400, order[2]) } },
        }
        eq(1, ts.dedupe_reg(edges))
        eq(1, #edges)
        eq(52, edges[1].at[1].start.char, 'the argument, not the call: order ' .. order[1] .. ',' .. order[2])
    end
    -- (the earlier LINE still wins a count tie, as before)
    local edges = {
        { kind = 'reg', from = 'a.py', to = 'u.py::f@5', at = { at(1259, 20) } },
        { kind = 'reg', from = 'a.py', to = 'u.py::f@5', at = { at(1258, 4) } },
    }
    ts.dedupe_reg(edges)
    eq(1258, edges[1].at[1].start.line)
end)

test('treesitter: a lua `local` module var is never the cross-file target of a free name in another file (CART-1473)', function ()
    -- m.lua's `local verified` and o.lua's GLOBAL `verified`: lua scopes a local to its chunk, so o.lua's write is not
    -- a use of m.lua's var. The unique-name fallback linked them (TSM: 1,061 -> 371 cross-file use edges; our tree
    -- 2,831 -> 1,040 — every removed one into a local). A GLOBAL var stays linkable across files
    local root = mkroot('m.lua', 'local verified = {}\nlocal function f(k) verified[k] = 1 return verified[k] end\nG = 1\nreturn f\n')
    local fd = assert(io.open(root .. '/o.lua', 'w'))
    fd:write('local M = {}\nfunction M.render() verified = {} return verified end\nfunction M.g() return G end\nreturn M\n'); fd:close()
    local data = ts.extract(root)
    local function users(name)
        local id = var_id(data, name)
        local out = {}
        for from in pairs(uses_into(data, id)) do out[#out + 1] = from end
        table.sort(out)
        return out, id
    end
    local v = users('verified')
    for _, from in ipairs(v) do ok(not from:find('^o%.lua'), 'o.lua reaches m.lua\'s local: ' .. vim.inspect(v)) end
    ok(#v > 0, 'm.lua\'s own uses stay: ' .. vim.inspect(v))
    local g = users('G')
    local cross = false
    for _, from in ipairs(g) do if from:find('^o%.lua') then cross = true end end
    ok(cross, 'a GLOBAL is still linked across files: ' .. vim.inspect(g))
    vim.fn.delete(root, 'rf')
end)

-- ⚠ USE EDGES ARE COLUMN-AWARE (CART-1586): a callback opened on the mention's line contains only what follows its
-- start, the rule CART-0813 gave the call sites. Line-granular, `run(t, function() … end)` read `t` in the callback.
test('use edges: a same-line callback does not claim the mentions before it (CART-1586)', function ()
    local root = mkroot('m.lua', table.concat({
        'local t = {}',
        'local u = {}',
        'local function f() return run(t, function() return 1 end) end',
        'local function g() return run(function() return u end) end',
        'local w = {}',
        'local function h() return run(function() return 1 end, w) end', -- (AFTER the callback: CART-1590)
        'return { f, g, h }',
    }, '\n'))
    local data = ts.extract(root)
    local byid, uses = {}, {}
    for _, n in ipairs(data.nodes) do byid[n.id] = n end
    for _, e in ipairs(data.edges) do
        if e.kind == 'use' and byid[e.from] and byid[e.to] then uses[byid[e.from].name .. '>' .. byid[e.to].name] = true end
    end
    ok(uses['f>t'], 'the mention BEFORE the callback is the enclosing fn\'s: ' .. vim.inspect(uses))
    for k in pairs(uses) do ok(not k:match('>t$') or k == 'f>t', 'no other owner of t: ' .. k) end
    local inner = false
    for k in pairs(uses) do if k:match('>u$') and k ~= 'g>u' then inner = true end end
    ok(inner, 'a mention INSIDE the callback is still the callback\'s: ' .. vim.inspect(uses))
    ok(uses['h>w'], 'a mention AFTER a same-line callback is the enclosing fn\'s (the end column, CART-1590): ' .. vim.inspect(uses))
    for k in pairs(uses) do ok(not k:match('>w$') or k == 'h>w', 'no other owner of w: ' .. k) end
    vim.fn.delete(root, 'rf')
end)

-- ⚠ THE CROSS-FILE UNIQUE VAR NEVER CROSSES LANGUAGES (CART-1587): a free lua name matched a javascript module var by
-- NAME — 1007 of 8159 use edges on lua/cartograph pointed into luajs/pack.js.
test('use edges: a free name links the unique var of its OWN language only (CART-1587)', function ()
    if not has_parser('javascript') then skip 'no javascript parser' end
    local root = mkroot('m.lua', table.concat({
        'local function f() return path, cfg end',
        'return f',
    }, '\n'))
    local function put(rel, text) local fd = assert(io.open(root .. '/' .. rel, 'w')); fd:write(text); fd:close() end
    put('p.js', 'var path = require("path");\nmodule.exports = path;\n')
    put('g.lua', 'cfg = {}\nreturn cfg\n')
    local data = ts.extract(root)
    local byid, uses = {}, {}
    for _, n in ipairs(data.nodes) do byid[n.id] = n end
    for _, e in ipairs(data.edges) do
        if e.kind == 'use' and byid[e.from] and byid[e.to] then uses[byid[e.from].name .. '>' .. byid[e.to].file .. ':' .. byid[e.to].name] = true end
    end
    ok(not uses['f>p.js:path'], 'no lua mention reaches a javascript var: ' .. vim.inspect(uses))
    -- (nor a javascript FUNCTION: the mention path's unique-function fallback, CART-1604)
    local fd2 = assert(io.open(root .. '/q.js', 'w')); fd2:write('function descr(x) { return x; }\nmodule.exports = { descr };\n'); fd2:close()
    local fd3 = assert(io.open(root .. '/n.lua', 'w')); fd3:write('local function g() return { descr = descr } end\nreturn g\n'); fd3:close()
    local d2 = ts.extract(root)
    local by2, refs2 = {}, {}
    for _, n in ipairs(d2.nodes) do by2[n.id] = n end
    for _, e in ipairs(d2.edges) do
        if (e.kind == 'ref' or e.kind == 'reg') and by2[e.to] and by2[e.to].file == 'q.js' and (by2[e.from] or { file = e.from }).file == 'n.lua' then refs2[#refs2 + 1] = e.to end
    end
    eq({}, refs2, 'no lua mention refs a javascript function')
    ok(uses['f>g.lua:cfg'], 'a lua global in another lua file still links: ' .. vim.inspect(uses))
    vim.fn.delete(root, 'rf')
end)

-- ⚠ A JS PARAMETER IS BOUND (CART-1589): js declared no scope model, so the cross-file unique join claimed every
-- param — ghost's `addColumn(t, c, transaction = db.knex)` read `transaction.schema` as a ref to models/base's method.
test('refs: a javascript PARAMETER never links across files to a homonym (CART-1589)', function ()
    if not has_parser('javascript') then skip 'no javascript parser' end
    local root = mkroot('a.js', table.concat({
        'function token() { return 1; }', 'function tNode() { return 2; }', 'function pred() { return 3; }',
        'function err() { return 4; }', 'function key() { return 5; }', 'function loose() { return 6; }',
        'function free() { return 7; }', 'function free2() { return 8; }',
        'function shp() { return 9; }', 'function caught() { return 10; }',
        'module.exports = { token, tNode, pred, err, key, loose, free, free2, shp, caught };',
    }, '\n'))
    local fd = assert(io.open(root .. '/b.js', 'w'))
    fd:write(table.concat({
        'function plain(token) { return token.id; }',
        'function dflt(x, tNode = null) { return tNode.parent; }',
        'function destr({ shp, b: pred }, [, ...err]) { return [shp.x, pred.ok, err.length]; }',
        'const arrow = key => key.name;',
        'function loops(xs) { for (const loose of xs) { use(loose.v); } try { run(); } catch (caught) { use(caught.message); } return free.x; }',
        'function outer(xs) { for (free2 of xs) { use(free2.v); } }',
        'module.exports = { plain, dflt, destr, arrow, loops };',
    }, '\n'))
    fd:close()
    -- (ts wraps a param: required_parameter / optional_parameter carry it in `pattern`)
    fd = assert(io.open(root .. '/d.ts', 'w'))
    fd:write('export function svc() { return 1; }\nexport function opt() { return 2; }\n')
    fd:close()
    fd = assert(io.open(root .. '/c.ts', 'w'))
    fd:write('export function tsf(svc: S, opt?: T) { return [svc.x, opt.y]; }\n')
    fd:close()
    local data = ts.extract(root)
    local byid, refs = {}, {}
    for _, n in ipairs(data.nodes) do byid[n.id] = n end
    for _, e in ipairs(data.edges) do
        if e.kind == 'ref' and byid[e.from] and byid[e.to] and (byid[e.from].file == 'b.js' or byid[e.from].file == 'c.ts') then refs[byid[e.to].name] = true end
    end
    for _, nm in ipairs({ 'token', 'tNode', 'pred', 'err', 'key', 'loose', 'shp', 'caught', 'svc', 'opt' }) do
        ok(not refs[nm], 'a bound ' .. nm .. ' is not a.js\'s function: ' .. vim.inspect(refs))
    end
    ok(refs.free, 'a FREE name still links across files (the control): ' .. vim.inspect(refs))
    ok(refs.free2, '`for (k of xs)` with no const / let binds nothing: k stays free: ' .. vim.inspect(refs))
    vim.fn.delete(root, 'rf')
end)

-- ⚠ A SHORTHAND PROPERTY IS A READ (CART-1593): `{storagePath, writeDisabled}` means `{writeDisabled: writeDisabled}`.
-- df_ids carried it since CART-0418; the use axis did not, so ghost's url/index.js read as dead state and
-- `module.exports = { init }` referenced nothing.
test('use edges: a javascript SHORTHAND property reads its var and registers its function (CART-1593)', function ()
    if not has_parser('javascript') then skip 'no javascript parser' end
    local root = mkroot('u.js', table.concat({
        'let writeDisabled = false;',
        'function disable() { writeDisabled = true; }',
        'function make() { return new Cache({ storagePath: 1, writeDisabled }); }',
        'function init() { return 1; }',
        'module.exports = { init, disable, make };',
    }, '\n'))
    local data = ts.extract(root)
    local byid, uses, regs = {}, {}, {}
    for _, n in ipairs(data.nodes) do byid[n.id] = n end
    for _, e in ipairs(data.edges) do
        local f, t = byid[e.from] or { name = e.from }, byid[e.to]
        if t and e.kind == 'use' then uses[f.name .. '>' .. t.name] = e.rw end
        if t and e.kind == 'reg' then regs[t.name] = true end
    end
    eq(1, uses['make>writeDisabled'], 'the shorthand is a READ of the var: ' .. vim.inspect(uses))
    ok(regs.init, 'module.exports = { init } registers init: ' .. vim.inspect(regs))
    vim.fn.delete(root, 'rf')
end)

-- ⚠ A JS LOCAL IS BOUND, EXCEPT ONE THAT HOLDS A require() (CART-1594): `const labs = …`, `const {icon} = site`
-- joined same-named functions in other files (395 fabricated refs / regs on ghost server); a `const {f} =
-- require('./p')` mention reaches p's f only through that join, so a require initializer leaves its names free.
test('refs: a javascript LOCAL never links across files — unless it holds a require() (CART-1594)', function ()
    if not has_parser('javascript') then skip 'no javascript parser' end
    local root = mkroot('a.js', table.concat({
        'function labs() { return 1; }', 'function icon() { return 2; }', 'function blk() { return 3; }',
        'function req() { return 4; }', 'function reqm() { return 5; }', 'function late() { return 6; }',
        'function vvv() { return 7; }',
        'module.exports = { labs, icon, blk, req, reqm, late, vvv };',
    }, '\n'))
    local fd = assert(io.open(root .. '/b.js', 'w'))
    fd:write(table.concat({
        'const labs = makeLabs();',
        'var vvv = 1;', 'function h() { return vvv; }',
        'const { req } = require("./a");',
        'const reqm = require("./a").reqm;',
        'function f(site) { const { icon } = site; if (site.x) { let blk = 1; use(blk); } return [labs, icon, req, reqm, late]; }',
        'function g() { return late; }',
        'const late = 0;',
        'module.exports = { f, g };',
    }, '\n'))
    fd:close()
    local data = ts.extract(root)
    local byid, refs = {}, {}
    for _, n in ipairs(data.nodes) do byid[n.id] = n end
    for _, e in ipairs(data.edges) do
        if (e.kind == 'ref' or e.kind == 'reg') and byid[e.to] and byid[e.to].file == 'a.js' and (byid[e.from] or { file = e.from }).file == 'b.js' then
            refs[byid[e.to].name] = true
        end
    end
    for _, nm in ipairs({ 'labs', 'icon', 'blk', 'vvv' }) do
        ok(not refs[nm], 'a bound local ' .. nm .. ' is not a.js\'s function: ' .. vim.inspect(refs))
    end
    ok(refs.req and refs.reqm, 'a require-held local still reaches its module\'s function: ' .. vim.inspect(refs))
    ok(refs.late, 'a mention ABOVE its declaration is not bound by it (visible from its row): ' .. vim.inspect(refs))
    vim.fn.delete(root, 'rf')
end)

-- ⚠ AN OBJECT-LITERAL FUNCTION IS A REGISTRY ENTRY (CART-1592), as lua's table field always was: invoked through its
-- object, never a bare same-file call target. Unmarked, ghost's injected `getTimezone: () => …` read as dead and
-- `getPostUrl: post => getPostUrl(post)` resolved its own body's call to ITSELF.
test('defs: a javascript object-literal function is cbarg — alive by its object, not a bare call target (CART-1592)', function ()
    if not has_parser('javascript') then skip 'no javascript parser' end
    local root = mkroot('o.js', table.concat({
        'function getPostUrl(post) { return post.url; }',
        'function make() {',
        '    return build({',
        '        getPostUrl: post => getPostUrl(post),',
        '        isEnabled: function () { return true; },',
        '        lookup() { return 1; },',
        '    });',
        '}',
        'class K { method() { return 2; } }',
        'module.exports = { make, K };',
    }, '\n'))
    local data = ts.extract(root)
    local byname = {}
    for _, n in ipairs(data.nodes) do if n.kind == 'function' or n.kind == 'method' then byname[n.name .. '@' .. n.order] = n end end
    ok(byname['getPostUrl@3'] and byname['getPostUrl@3'].cbarg, 'a pair arrow is cbarg: ' .. vim.inspect(vim.tbl_keys(byname)))
    ok(byname['isEnabled@4'] and byname['isEnabled@4'].cbarg, 'a pair function expression is cbarg')
    ok(byname['lookup@5'] and byname['lookup@5'].cbarg, 'an object-literal METHOD is cbarg')
    local km
    for k, n in pairs(byname) do if k:match('method@8$') then km = n end end
    ok(km and not km.cbarg, 'a CLASS method is not: ' .. vim.inspect(vim.tbl_keys(byname)))
    local callee
    for _, e in ipairs(data.edges) do
        if e.kind == 'ref' and e.from == byname['getPostUrl@3'].id then callee = e.to end
    end
    eq(byname['getPostUrl@0'].id, callee, 'the pair\'s body calls the MODULE function, not itself')
    vim.fn.delete(root, 'rf')
end)

-- ⚠ A PYTHON LOCAL / PARAM IS BOUND, FUNCTION-WIDE (CART-1597): python declared no scope model, so a method's own
-- `_data` joined another file's module var. Python's rule: params + every name the body assigns, minus global.
test('refs: a python param or local never links across files; a global or an import stays free (CART-1597)', function ()
    if not has_parser('python') then skip 'no python parser' end
    local names = { 'paa', 'pdd', 'ptt', 'ptd', 'pargs', 'pkw', 'targs', 'tkw', 'laa', 'lt1', 'lt2', 'laug', 'lfor', 'lwith', 'lexc',
        'lwal', 'lnest', 'lcomp', 'llam', 'gfree', 'imp', 'ctrl', 'nloc' }
    local defs = {}
    for _, nm in ipairs(names) do defs[#defs + 1] = 'def ' .. nm .. '(): return 1' end
    local root = mkroot('a.py', table.concat(defs, '\n'))
    local fd = assert(io.open(root .. '/b.py', 'w'))
    fd:write(table.concat({
        'def f(paa, pdd=1, ptt: int = 0, *pargs, ptd: str = "", **pkw):',
        '    _ = [paa.v, pdd.v, ptt.v, ptd.v, pargs.v, pkw.v]', -- (bare mentions: the scope model, not the arg gate)
        '    _ = [laa.v, lt1.v, lt2.v, laug.v, lfor.v, lwith.v, lexc.v, lwal.v, lnest.v, gfree.v, imp.v, ctrl.v]',
        '    use(paa, pdd, ptt, ptd, pargs, pkw, laa, lt1, laug, lfor, lwith, lexc, lwal, gfree, imp, ctrl)',
        '    laa = 1',
        '    lt1, (lt2, _) = g()',
        '    laug += 1',
        '    for lfor in xs: pass',
        '    with open(p) as lwith: pass',
        '    try: pass',
        '    except E as lexc: pass',
        '    if (lwal := 3): pass',
        '    def lnest(): pass',
        '    global gfree',
        '    gfree = 2', -- (assigned, and still the module's: global wins)
        '    import imp',
        '    return [lcomp for lcomp in xs], (lambda llam: llam)',
        'def tw(*targs: int, **tkw: str):', '    return [targs.v, tkw.v]',
        'def outer():', '    def inner():', '        nloc = 1', '    return nloc.v', -- (a NESTED def's local is not the outer's)
        'def h(t):',
        '    return [lcomp.x for lcomp in t], (lambda llam: llam.y)',
    }, '\n'))
    fd:close()
    local data = ts.extract(root)
    local byid, refs = {}, {}
    for _, n in ipairs(data.nodes) do byid[n.id] = n end
    for _, e in ipairs(data.edges) do
        if (e.kind == 'ref' or e.kind == 'reg') and byid[e.to] and byid[e.to].file == 'a.py' and (byid[e.from] or { file = e.from }).file == 'b.py' then
            refs[byid[e.to].name] = true
        end
    end
    for _, nm in ipairs(names) do
        local free = nm == 'gfree' or nm == 'imp' or nm == 'ctrl' or nm == 'nloc'
        eq(free, refs[nm] == true, nm .. (free and ' is FREE: it links' or ' is BOUND: no cross-file link') .. ' ' .. vim.inspect(refs))
    end
    vim.fn.delete(root, 'rf')
end)

-- ⚠ A GO PARAM OR LOCAL IS BOUND (CART-1598): go declared no scope model either.
test('refs: a go param, receiver or local never links across files; range = and a name above its := stay free (CART-1598)', function ()
    if not has_parser('go') then skip 'no go parser' end
    local bound = { 'recv', 'parm', 'parm2', 'vari', 'resn', 'shrt', 'vdec', 'cdec', 'rngv', 'ifin', 'tsal', 'forc', 'litp',
        'inlt', 'vgrp', 'gcal', 'gcpr', 'glit', 'gnest' } -- (glit: declared in a func literal's body, called there; gcal / gcpr: CALLED through a local / a literal's param; gnest: a NESTED block's)
    local free = { 'rngw', 'ctrl', 'gself', 'gwrp' } -- (gself: `gself := gself()` calls the OUTER gself; gwrp: an argument inside its own declaration)
    local defs = { 'package m', 'var late = 0', 'var litv = 0' } -- (go mints no fn-ref for a bare value mention: the row rule shows on a VAR)
    for _, l in ipairs({ bound, free }) do for _, nm in ipairs(l) do defs[#defs + 1] = 'func ' .. nm .. '() int { return 1 }' end end
    local root = mkroot('a.go', table.concat(defs, '\n'))
    local fd = assert(io.open(root .. '/b.go', 'w'))
    fd:write(table.concat({
        'package m',
        'func (recv *S) M(parm, parm2 int, vari ...int) (resn int) {',
        '\t_ = late', -- (a bare mention: the row rule is the scope stack's; fn_locals, the arg gate's, is function-wide)
        '\tshrt := 1',
        '\tvar vdec = 2',
        '\tvar (', '\t\tvgrp = 5', '\t)',
        '\tconst cdec = 3',
        '\tlate := 4',
        '\tfor _, rngv := range xs { use(rngv) }',
        '\tfor rngw = range xs { use(rngw) }',
        '\tif ifin, ok := m[k]; ok { use(ifin) }',
        '\tswitch tsal := v.(type) { case int: use(tsal) }',
        '\tfor forc := 0; forc < 3; forc++ { use(forc) }',
        '\tf := func(litp int, litv int) int { inlt := 1; use(litp, inlt); return litv }',
        '\tuse(recv, parm, parm2, vari, resn, shrt, vdec, cdec, f, ctrl)',
        '\tuse(vgrp)',
        '\tgcal := mk()', '\tgcal()',
        '\tgself := gself()', '\t_ = gself',
        '\th := func(gcpr func() int) int { return gcpr() }', '\t_ = h',
        '\trun(func() { glit := mk(); glit() })',
        '\tif ok { gnest := mk(); gnest() }', -- (a NESTED block's binding, called in it: CART-1602's position-aware callee gate)
        '\tgwrp := wrap(gwrp)', '\t_ = gwrp', -- (an argument INSIDE its binder's declaration reads the OUTER gwrp)
        '\treturn 0',
        '}',
    }, '\n'))
    fd:close()
    local data = ts.extract(root)
    local byid, refs = {}, {}
    for _, n in ipairs(data.nodes) do byid[n.id] = n end
    for _, e in ipairs(data.edges) do
        if (e.kind == 'ref' or e.kind == 'reg') and byid[e.to] and byid[e.to].file == 'a.go' and (byid[e.from] or { file = e.from }).file == 'b.go' then
            refs[byid[e.to].name] = true
        end
        if e.kind == 'use' and byid[e.to] and byid[e.to].file == 'a.go' then refs['var:' .. byid[e.to].name] = true end
    end
    for _, nm in ipairs(bound) do ok(not refs[nm], nm .. ' is BOUND: no cross-file link ' .. vim.inspect(refs)) end
    for _, nm in ipairs(free) do ok(refs[nm], nm .. ' is FREE: it links ' .. vim.inspect(refs)) end
    ok(refs['var:late'], 'a mention ABOVE its := reads the package var (visible from its row): ' .. vim.inspect(refs))
    -- (RELINK re-resolves every call left without a target: it must read the same callee veto off the record)
    ts.relink(data, {})
    local after = {}
    for _, e in ipairs(data.edges) do
        if e.kind == 'ref' and byid[e.to] and byid[e.to].file == 'a.go' and (byid[e.from] or { file = e.from }).file == 'b.go' then
            after[byid[e.to].name] = true
        end
    end
    ok(not after.gnest and not after.gcal, 'after relink: a bound callee still calls its binding ' .. vim.inspect(after))
    ok(not refs['var:litv'], 'a func literal\'s PARAM is bound in it: ' .. vim.inspect(refs))
    vim.fn.delete(root, 'rf')
end)

-- ⚠ A RUST PARAM OR LOCAL IS BOUND (CART-1598): rust declared no scope model either. Two cargo shapes pin the
-- call gate's narrowing: `let x = x()` calls the OUTER x, and a match arm's `Ok((registry, _))` does not refuse the
-- call `registry(…)` it matches on.
test('refs: a rust param, let, pattern or closure param never links across files; self-init and arm names do not shadow calls (CART-1598)', function ()
    if not has_parser('rust') then skip 'no rust parser' end
    local bound = { 'parm', 'tupa', 'tupb', 'letv', 'leta', 'letb', 'shfd', 'rnfd', 'forv', 'iflt', 'whlt', 'armv', 'capt', 'clsp', 'clsm', 'chna', 'chnb' }
    local free = { 'ctrl', 'selfi', 'armc', 'MAXV', 'slet', 'sfor' }
    local callee_bound = { 'lcal', 'cpar', 'clet', 'armf' } -- (CALLED through a binding: the call gate's fn_locals / site)
    local defs = {}
    for _, l in ipairs({ bound, free, callee_bound }) do for _, nm in ipairs(l) do defs[#defs + 1] = 'pub fn ' .. nm .. '() -> u32 { 1 }' end end
    local root = mkroot('a.rs', table.concat(defs, '\n'))
    local fd = assert(io.open(root .. '/b.rs', 'w'))
    fd:write(table.concat({
        'fn m(parm: u32, (tupa, tupb): (u32, u32)) -> u32 {',
        '    let letv = 1;',
        '    let (leta, Some(letb)) = g();',
        '    let P { shfd, r: rnfd, .. } = p;',
        '    for forv in xs { eat(forv); }',
        '    if let Some(iflt) = o { eat(iflt); }',
        '    while let Some(whlt) = it.next() { eat(whlt); }',
        '    if let Some(chna) = o && let Some(chnb) = q { eat(chna); eat(chnb); }',
        '    match armc(1) { Some(armv) => eat(armv), capt @ None => eat(capt) }',
        '    let selfi = selfi();',
        '    match v { MAXV => eat(MAXV), _ => 0 };', -- (a capitalised pattern is MATCHED, it binds nothing)
        '    let lcal = mk(); lcal();',
        '    let g = |cpar: fn() -> u32| cpar();',
        '    let k = || { let clet = mk(); clet() };',
        '    match o { Some(armf) => armf(), None => 0 };', -- (a match arm's binding, called in the arm: CART-1602)
        '    if let Some(slet) = slet(1) { eat(slet); }', -- (the let's OWN condition calls the outer slet)
        '    for sfor in sfor() { eat(sfor); }', -- (and a for's iterator)
        '    let f = |clsp: u32, mut clsm| clsp + clsm;',
        '    eat(parm, tupa, tupb, letv, leta, letb, shfd, rnfd, ctrl, f, clsp, clsm);',
        '    0',
        '}',
    }, '\n'))
    fd:close()
    local data = ts.extract(root)
    local byid, refs = {}, {}
    for _, n in ipairs(data.nodes) do byid[n.id] = n end
    for _, e in ipairs(data.edges) do
        if e.kind == 'ref' and byid[e.to] and byid[e.to].file == 'a.rs' and (byid[e.from] or { file = e.from }).file == 'b.rs' then
            refs[byid[e.to].name] = true
        end
    end
    for _, nm in ipairs(bound) do ok(not refs[nm], nm .. ' is BOUND: no cross-file link ' .. vim.inspect(refs)) end
    for _, nm in ipairs(free) do ok(refs[nm], nm .. ' links (free, or a CALL the binding does not shadow) ' .. vim.inspect(refs)) end
    for _, nm in ipairs(callee_bound) do ok(not refs[nm], nm .. '() calls the BINDING, not a.rs\'s function ' .. vim.inspect(refs)) end
    vim.fn.delete(root, 'rf')
end)

-- ⚠ A C / C++ PARAM OR LOCAL IS BOUND (CART-1598): neither declared a scope model; guile's locals `type` / `buf`
-- read vm-i-loader.c's globals, 7kaa's `x` / `y` OUNITAM.cpp's.
test('refs: a c / c++ param or local never links across files; a file-scope global and a free name do (CART-1598)', function ()
    local function run(lang, ext, body, bound, free)
        if not has_parser(lang) then return end
        local defs = {}
        for _, l in ipairs({ bound, free }) do for _, nm in ipairs(l) do defs[#defs + 1] = 'int ' .. nm .. 'v = 0;' end end
        local root = mkroot('a.' .. ext, table.concat(defs, '\n'))
        local fd = assert(io.open(root .. '/b.' .. ext, 'w')); fd:write(body); fd:close()
        local data = ts.extract(root)
        local byid, uses = {}, {}
        for _, n in ipairs(data.nodes) do byid[n.id] = n end
        for _, e in ipairs(data.edges) do
            local f, t = byid[e.from] or { file = e.from }, byid[e.to]
            if e.kind == 'use' and t and t.file == 'a.' .. ext and f.file == 'b.' .. ext then uses[t.name] = true end
        end
        for _, nm in ipairs(bound) do ok(not uses[nm .. 'v'], lang .. ': ' .. nm .. 'v is BOUND ' .. vim.inspect(uses)) end
        for _, nm in ipairs(free) do ok(uses[nm .. 'v'], lang .. ': ' .. nm .. 'v is FREE ' .. vim.inspect(uses)) end
        vim.fn.delete(root, 'rf')
    end
    run('c', 'c', table.concat({
        'int use(int);',
        'int f(int parv, char *ptrv, int arrv[], int (*cbpv)(int)) {',
        '    int locv = 1, *lpv, larv[3];',
        '    for (int forv = 0; forv < 3; forv++) { int innv = forv; use(innv); }',
        '    return use(parv) + *ptrv + arrv[0] + cbpv(1) + locv + *lpv + larv[0] + glov;',
        '}',
        'int *pf(int pptv) { use(pptv); return 0; }', -- (the function_declarator under a pointer: a pointer-returning fn)
        'void ft(int ftpv(int)) { use(ftpv); }', -- (a function-TYPED param, no pointer: still a binder)
    }, '\n'), { 'par', 'ptr', 'arr', 'cbp', 'loc', 'lp', 'lar', 'inn', 'for', 'ppt', 'ftp' }, { 'glo' })
    run('cpp', 'cpp', table.concat({
        'int use(int);',
        'void g(std::vector<int> xs) {',
        '    auto lam = [](int lmpv) { return lmpv; };',
        '    for (auto &rngv : xs) { use(rngv); }',
        '    if (int ifiv = use(1); ifiv) { use(ifiv); }',
        '    while (int whlv = use(1)) { use(whlv); }',
        '    auto dl = [](int odpv = 1) { return odpv; };',
        '    try { use(1); } catch (Err &excv) { use(excv.code); }',
        '    use(lam(1) + frev);',
        '}',
    }, '\n'), { 'lmp', 'rng', 'ifi', 'exc', 'whl', 'odp' }, { 'fre' })
    -- the CALLEE gate: a function-pointer local is called, not a.c's function of its name; `int x = x(…)` calls x
    if has_parser('cpp') then
        local root = mkroot('a.cpp', 'int lfpc(int x) { return x; }\nint slfc(int x) { return x; }\nint lmlc(int x) { return x; }\nint lprt(int x) { return x; }\n')
        local fd = assert(io.open(root .. '/b.cpp', 'w'))
        fd:write(table.concat({
            'int use(int);',
            'void k() {',
            '    int (*lfpc)(int) = use; lfpc(1);',
            '    int slfc = slfc(2);',
            '    int lprt(int); lprt(3);', -- (a local PROTOTYPE declares the function: it binds nothing)
            '    auto q = [](int z) { int (*lmlc)(int) = use; return lmlc(z); };',
            '}',
        }, '\n'))
        fd:close()
        local data = ts.extract(root)
        local byid, refs = {}, {}
        for _, n in ipairs(data.nodes) do byid[n.id] = n end
        for _, e in ipairs(data.edges) do
            if e.kind == 'ref' and byid[e.to] and byid[e.to].file == 'a.cpp' then refs[byid[e.to].name] = true end
        end
        ok(not refs.lfpc, 'a function-pointer LOCAL is what lfpc() calls: ' .. vim.inspect(refs))
        ok(not refs.lmlc, '...a lambda body\'s too: ' .. vim.inspect(refs))
        ok(refs.slfc, '`int slfc = slfc(2)` calls the OUTER slfc: ' .. vim.inspect(refs))
        ok(refs.lprt, 'a local prototype is no binder: lprt() is a.cpp\'s: ' .. vim.inspect(refs))
        vim.fn.delete(root, 'rf')
    end
end)

-- ⚠ A RUBY PARAM OR LOCAL IS BOUND (CART-1598): discourse's `categories = …` passed on read as Site#categories (a
-- fabricated call cycle). Before its first assignment a bare name is a METHOD CALL: it stays free.
test('refs: a ruby param, local or block param is no method of its name; a name before its assignment is (CART-1598)', function ()
    if not has_parser('ruby') then skip 'no ruby parser' end
    local bound = { 'parm', 'optp', 'splp', 'kwp', 'kwo', 'hsp', 'blkp', 'dsta', 'loca', 'mula', 'mulb', 'opa', 'forv',
        'resv', 'bkp', 'lmp', 'twice', 'bda', 'bop' }
    local free = { 'ctrl', 'early', 'nested' }
    local defs = { 'class K' }
    for _, l in ipairs({ bound, free }) do for _, nm in ipairs(l) do defs[#defs + 1] = '  def ' .. nm .. '; 1; end' end end
    for _, l in ipairs({
        '  def m(parm, optp = 1, *splp, kwp:, kwo: 2, **hsp, &blkp)',
        '    eat(early)', '    early = 0',
        '    loca = 1', '    mula, mulb = 2, 3', '    opa += 1',
        '    for forv in xs do eat(forv) end',
        '    begin; rescue StandardError => resv; eat(resv); end',
        '    xs.each { |bkp| eat(bkp) }', '    l = ->(lmp) { eat(lmp) }',
        '    twice = 1', '    eat(twice)', '    twice = 2', -- (bound from its FIRST assignment)
        '    xs.each { |(bda, bdb), bop = 1| eat(bda, bop) }', -- (a block's destructured / optional params: no fn.params)
        '    eat(parm, optp, splp, kwp, kwo, hsp, blkp, loca, mula, mulb, opa, ctrl)',
        '    def inner; nested = 1; end', '    eat(nested)',
        '  end',
        '  def d((dsta, dstb)); eat(dsta); end',
        'end',
    }) do defs[#defs + 1] = l end
    local data = ts.extract(mkroot('k.rb', table.concat(defs, '\n')))
    local byid, refs = {}, {}
    for _, n in ipairs(data.nodes) do byid[n.id] = n end
    for _, e in ipairs(data.edges) do
        local f, t = byid[e.from], byid[e.to]
        if e.kind == 'ref' and f and t and (f.name == 'K#m' or f.name == 'K#d') then refs[t.name:match('[#.](.*)$') or t.name] = true end
    end
    for _, nm in ipairs(bound) do ok(not refs[nm], nm .. ' is BOUND: not the method ' .. vim.inspect(refs)) end
    for _, nm in ipairs(free) do ok(refs[nm], nm .. ' is a METHOD call here: it links ' .. vim.inspect(refs)) end
end)

-- ⚠ A PHP FUNCTION'S VARIABLES ARE ITS OWN (CART-1598): a param or local joined another file's file-scope var — a
-- GLOBAL, which a php function sees only through `global`.
test('use edges: a php param or local never reads another file\'s global; a `global` declaration does (CART-1598)', function ()
    if not has_parser('php') then skip 'no php parser' end
    local bound = { 'parm', 'dflt', 'varp', 'prom', 'loca', 'lsta', 'lstb', 'augm', 'fek', 'fev', 'errv', 'stav', 'clp',
        'clu', 'arp', 'rdonly', 'gxo' } -- (rdonly: READ, never assigned — still the function's own undefined local)
    local free = { 'glob', '_SERVER' } -- (a superglobal is global everywhere)
    local g = { '<?php' }
    for _, l in ipairs({ bound, free }) do for _, nm in ipairs(l) do g[#g + 1] = '$' .. nm .. ' = 0;' end end
    local root = mkroot('a.php', table.concat(g, '\n'))
    local fd = assert(io.open(root .. '/b.php', 'w'))
    fd:write(table.concat({
        '<?php',
        'function f($parm, int $dflt = 1, ...$varp) {',
        '  eat($parm, $dflt, $varp, $loca, $lsta, $lstb, $augm, $fek, $fev, $errv, $stav);',
        '  $loca = 1; [$lsta, $lstb] = g(); $augm .= "x";',
        '  foreach ($xs as $fek => $fev) {}',
        '  try {} catch (E $errv) {}',
        '  static $stav = 0;',
        '  global $glob; eat($glob);',
        '  eat($rdonly, $_SERVER, $gxo);',
        '  $cg = function () { global $gxo; };', -- (a closure's global is ITS OWN: the outer $gxo stays local)
        '  $c = function ($clp) use ($clu) { return eat($clp, $clu); };',
        '  $d = fn($arp) => eat($arp);',
        '}',
        'class K { function __construct(private int $prom) { eat($prom); } }',
    }, '\n'))
    fd:close()
    local data = ts.extract(root)
    local byid, uses = {}, {}
    for _, n in ipairs(data.nodes) do byid[n.id] = n end
    for _, e in ipairs(data.edges) do
        local f, t = byid[e.from] or { file = e.from }, byid[e.to]
        if e.kind == 'use' and t and t.file == 'a.php' and f.file == 'b.php' then uses[t.name] = true end
    end
    for _, nm in ipairs(bound) do ok(not uses[nm], nm .. ' is the function\'s own: no read of a.php\'s global ' .. vim.inspect(uses)) end
    for _, nm in ipairs(free) do ok(uses[nm], nm .. ' is declared global: it reads a.php\'s ' .. vim.inspect(uses)) end
    vim.fn.delete(root, 'rf')
end)

-- ⚠ GO RECEIVER TYPING (CART-1599): `s.key()` with s a `*scriptGroup` receiver was ambiguous between every type's
-- `key`; a typed binder now keys `scriptGroup.key`. And a GENERIC type's methods were minted under the receiver
-- VARIABLE (`(r *Tree[T]) Insert` -> `r.Insert`).
test('refs: go qualifies a call on a typed receiver / param / local as Type.method; generic methods are Type.method (CART-1599)', function ()
    if not has_parser('go') then skip 'no go parser' end
    local root = mkroot('a.go', table.concat({
        'package m',
        'type A struct{}', 'type B struct{}', 'type G[T any] struct{}',
        'func (a *A) key() int { return 1 }', 'func (b B) key() int { return 2 }',
        'func (g *G[T]) put(x T) {}', 'func (g *G[T]) putLocked(x T) { g.put(x) }',
        'func (a *A) self() int { return a.key() }',
        'func viaParam(b B) int { return b.key() }',
        'func viaVar() int { var v A; return v.key() }',
        'func viaLit() int { l := &A{}; m := B{}; return l.key() + m.key() }',
        'func viaUnknown(x Keyer) int { return x.key() }',
    }, '\n'))
    local data = ts.extract(root)
    local byid, refs = {}, {}
    for _, n in ipairs(data.nodes) do byid[n.id] = n end
    for _, e in ipairs(data.edges) do
        local f, t = byid[e.from], byid[e.to]
        if e.kind == 'ref' and f and t then refs[f.name .. '>' .. t.name] = true end
    end
    ok(refs['G.putLocked>G.put'], 'a generic method is G.put, and g.put() reaches it: ' .. vim.inspect(refs))
    ok(refs['A.self>A.key'], 'the receiver a *A: a.key() is A.key')
    ok(refs['viaParam>B.key'], 'a typed param b B: B.key')
    ok(refs['viaVar>A.key'], '`var v A`: A.key')
    ok(refs['viaLit>A.key'] and refs['viaLit>B.key'], '`l := &A{}` / `m := B{}`: their literal types')
    ok(not refs['viaUnknown>A.key'] and not refs['viaUnknown>B.key'], 'an interface-typed param names no struct: ' .. vim.inspect(refs))
end)

-- ⚠ RUST RECEIVER TYPING (CART-1599): `b.key()` was ambiguous between every type's `key`; a typed binder — a param
-- `b: &B`, a `let` annotation, a struct literal, `T::new()` — now keys `B::key`. And rust's `::` is also a MODULE
-- path: the java-born "a `Class::m` naming no project class is external" gate must not swallow `Self::m`.
test('refs: rust qualifies a call on a typed param / let as Type::method; Self:: paths still resolve (CART-1599)', function ()
    if not has_parser('rust') then skip 'no rust parser' end
    local data = ts.extract(mkroot('a.rs', table.concat({
        'struct A;', 'struct B;',
        'impl A { fn key(&self) -> u32 { 1 } fn new() -> A { A } fn helper() -> u32 { 3 } fn usesself(&self) -> u32 { Self::helper() } }',
        'impl B { fn key(&self) -> u32 { 2 } }',
        'fn via_param(b: &B) -> u32 { b.key() }',
        'fn via_lit() -> u32 { let a = A {}; a.key() }',
        'fn via_new() -> u32 { let a = A::new(); a.key() }',
        'fn via_ann() -> u32 { let b: B = make(); b.key() }',
        'fn via_unknown(x: impl K) -> u32 { x.key() }',
    }, '\n')))
    local byid, refs = {}, {}
    for _, n in ipairs(data.nodes) do byid[n.id] = n end
    for _, e in ipairs(data.edges) do
        local f, t = byid[e.from], byid[e.to]
        if e.kind == 'ref' and f and t then refs[f.name .. '>' .. t.name] = true end
    end
    ok(refs['via_param>B::key'], 'a typed param b: &B: B::key ' .. vim.inspect(refs))
    ok(refs['via_lit>A::key'], 'a struct literal: A::key')
    ok(refs['via_new>A::key'], 'T::new(): A::key')
    ok(refs['via_ann>B::key'], 'a let annotation: B::key')
    ok(not refs['via_unknown>A::key'] and not refs['via_unknown>B::key'], 'an impl-trait param names no struct')
    ok(refs['A::usesself>A::helper'], 'Self::helper is a project call, not external: ' .. vim.inspect(refs))
end)

-- ⚠ A DOTTED DECORATOR REGISTERS (CART-0704): only a CALL `@app.route('/')` marked a def registered, so django's
-- `@register.simple_tag def shipping_charge` read dead; a bare `@property` / `@staticmethod` only wraps.
test('defs: a python def under a dotted or called decorator is registered; a bare one is not (CART-0704)', function ()
    if not has_parser('python') then skip 'no python parser' end
    local data = ts.extract(mkroot('t.py', table.concat({
        'from django import template', 'register = template.Library()',
        '@register.simple_tag', 'def tag_fn(x):', '    return x',
        '@app.route("/")', 'def view():', '    return 1',
        '@property', 'def prop(self):', '    return 2',
        'def plain():', '    return 3',
    }, '\n')))
    local reg = {}
    for _, n in ipairs(data.nodes) do if n.kind == 'function' then reg[n.name] = n.registered or false end end
    ok(reg.tag_fn and reg.view, 'dotted and called decorators register: ' .. vim.inspect(reg))
    ok(reg.prop == false and reg.plain == false, 'a bare decorator / none: not registered ' .. vim.inspect(reg))
end)

-- ⚠ A PACKAGE-QUALIFIED READ IS A READ (CART-1580): `htesting.IsTest` named nothing — the member is no mention type —
-- so hugo's IsTest read as dead state. It resolves through the import binding now; an import resolves to ANY file of
-- its directory when no eponymous one exists, but only an import of THIS module (go.mod) — a suffix match took an
-- external `k8s.io/cri-client/pkg/logs` for the repo's own logs/ and minted a cycle.
test('use edges: go reads pkg.Var through the import binding; only this module\'s imports are directories (CART-1580)', function ()
    if not has_parser('go') then skip 'no go parser' end
    local root = vim.fn.tempname()
    for _, d in ipairs({ 'htesting', 'app', 'logs', 'dec', 'other' }) do vim.fn.mkdir(root .. '/' .. d, 'p') end
    local function put(rel, text) local fd = assert(io.open(root .. '/' .. rel, 'w')); fd:write(text); fd:close() end
    put('go.mod', 'module example.com/m\n')
    put('htesting/test_helpers.go', 'package htesting\n\nvar IsTest bool\nvar Other = 1\n')
    put('logs/manager.go', 'package logs\n\nvar Level = 0\n')
    put('other/o.go', 'package other\n\nvar IsTest = true\n') -- (a homonym in ANOTHER package: the binding's directory decides)
    put('dec/decoder.go', 'package dec\n\ntype D struct{}\n\nvar Default = D{}\n\nfunc (d D) Unmarshal(s string) int { return 1 }\n')
    put('app/a.go', table.concat({
        'package app', '',
        'import (', '\t"example.com/m/dec"', '\t"example.com/m/htesting"', '\t"other.org/cri/pkg/logs"', ')', '',
        'func F() bool { cfg := struct{ IsTest bool }{}; _ = cfg.IsTest; return htesting.IsTest }',
        'func G() { htesting.Other = 2 }',
        'func H() int { return logs.Level }',
        'func K() int { return dec.Default.Unmarshal("x") }',
    }, '\n'))
    local data = ts.extract(root)
    local byid, uses, imports, refs = {}, {}, {}, {}
    for _, n in ipairs(data.nodes) do byid[n.id] = n end
    for _, e in ipairs(data.edges) do
        local f, t = byid[e.from] or { name = e.from }, byid[e.to]
        if e.kind == 'use' and t then uses[f.name .. '>' .. t.file .. ':' .. t.name] = e.rw end
        if e.kind == 'import' then imports[#imports + 1] = tostring(e.to) end
        if e.kind == 'ref' and t then refs[f.name .. '>' .. t.name] = true end
    end
    eq(1, uses['F>htesting/test_helpers.go:IsTest'], 'a qualified READ of the package var: ' .. vim.inspect(uses))
    eq(2, uses['G>htesting/test_helpers.go:Other'], 'a qualified WRITE')
    ok(not uses['H>logs/manager.go:Level'], 'another MODULE\'s logs package is not the repo\'s logs/: ' .. vim.inspect(uses))
    for _, to in ipairs(imports) do ok(to ~= 'logs/manager.go', 'no import of the external path resolves in-repo') end
    ok(refs['K>D.Unmarshal'], 'pkg.Var.Method() reaches the method through the bound file: ' .. vim.inspect(refs))
    vim.fn.delete(root, 'rf')
end)

-- ⚠ A NESTED DEF IS ITS ENCLOSING FUNCTION'S (CART-1562): `pcall(require, m)` in one function reached ANOTHER
-- function's `local require = function () end` — the same-file unique name, with no lexical containment.
test('refs: a def nested in another function is reachable by name only inside it (CART-1562)', function ()
    local data = ts.extract(mkroot('m.lua', table.concat({
        'local function early() return pcall(helper) end', -- (BEFORE the enclosing function: outside it too)
        'local function stub()', '  local require = function () return 1 end', '  return require()', 'end',
        'local function load(m)', '  return pcall(require, m)', 'end',
        'local function outer()', '  local function helper() return 2 end', '  return function () return helper end', 'end',
        'local function top() return 3 end',
        'local function usetop() return pcall(top) end',
        'return { stub, load, outer, usetop }',
    }, '\n')))
    local byid, refs = {}, {}
    for _, n in ipairs(data.nodes) do byid[n.id] = n end
    for _, e in ipairs(data.edges) do
        local f, t = byid[e.from], byid[e.to]
        if e.kind == 'ref' and f and t then refs[f.name .. '>' .. t.name] = true end
    end
    ok(refs['stub>require'], 'inside its function the nested def is reachable: ' .. vim.inspect(refs))
    ok(not refs['load>require'], 'outside it, the bare `require` is not that local: ' .. vim.inspect(refs))
    local inner = false
    for k in pairs(refs) do if k:match('>helper$') then inner = true end end
    ok(inner, 'a closure INSIDE the enclosing function still reaches it')
    ok(refs['usetop>top'], 'a top-level def is visible everywhere in its file')
    ok(not refs['early>helper'], 'a mention ABOVE the enclosing function is outside it: ' .. vim.inspect(refs))
    -- (RELINK re-tries every `local` argument: it must read the same containment)
    ts.relink(data, {})
    local again = {}
    for _, e in ipairs(data.edges) do
        local f, t = byid[e.from], byid[e.to]
        if e.kind == 'ref' and f and t then again[f.name .. '>' .. t.name] = true end
    end
    ok(not again['load>require'], 'after relink: still not the other function\'s local: ' .. vim.inspect(again))
end)

-- ⚠ A MACRO BODY READS (CART-1578): `#define SCM_I_CURRENT_THREAD (scm_i_current_thread)` — the body is opaque text,
-- so guile's thread-local read as "written but never read". And a function-like macro's PARAMETERS are its own names.
test('use edges: a c macro body reads the vars it names; a macro parameter reads nothing (CART-1578)', function ()
    if not has_parser('c') then skip 'no c parser' end
    local root = mkroot('t.c', table.concat({
        'int scm_cur;', 'int a;', 'int g;', 'int multi;',
        '#define CUR (scm_cur)', '#define X(a) ((a) + g)', '#define M2 (1 + \\', '  multi)', -- (the body starts on the #define row; multi sits on the NEXT)
        'void set(void) { scm_cur = 1; a = 2; g = 3; multi = 4; }',
    }, '\n'))
    local fd = assert(io.open(root .. '/u.c', 'w')); fd:write('int ext_g;\nvoid w(void) { ext_g = 1; }\n'); fd:close()
    local fd2 = assert(io.open(root .. '/v.c', 'w')); fd2:write('#define E (ext_g)\nint q(void) { return E; }\n'); fd2:close()
    local data = ts.extract(root)
    local byid, rw, at = {}, {}, {}
    for _, n in ipairs(data.nodes) do byid[n.id] = n end
    for _, e in ipairs(data.edges) do
        local t = byid[e.to]
        if e.kind == 'use' and t and (e.from == 't.c' or e.from == 'v.c') then rw[t.name] = e.rw; at[t.name] = e.at end
    end
    eq(1, rw.ext_g, 'a macro reads ANOTHER file\'s unique global: ' .. vim.inspect(rw))
    eq(7, at.multi and at.multi[1] and at.multi[1].start.line, 'the continued body\'s token sits on ITS row')
    eq(1, rw.scm_cur, 'the macro body READS scm_cur: ' .. vim.inspect(rw))
    eq(1, rw.g, 'a function-like macro body reads g')
    eq(1, rw.multi, 'a continued macro body too')
    eq(nil, rw.a, 'its parameter `a` is no read of the var a')
end)

-- ⚠ A BOUND ARGUMENT IS ITS BINDING (CART-1598): the callback upgrade joins it to no function by name — same file
-- included (hugo's `for key, v := range …` passed `key` and reached the method TemplateStore.key) — but the def its
-- binder DECLARES, which starts on the binder's own row: java's `Function<A, B> KEY = v -> …`, lua's local function.
test('refs: a bound argument names only the def its binder declares (java lambda field, lua local function; go range var) (CART-1598)', function ()
    local function refs_of(data, file)
        local byid, out = {}, {}
        for _, n in ipairs(data.nodes) do byid[n.id] = n end
        for _, e in ipairs(data.edges) do
            if e.kind == 'ref' and byid[e.to] and (byid[e.from] or { file = e.from }).file == file then out[byid[e.to].name] = true end
        end
        return out
    end
    if has_parser('java') then
        local jdata = ts.extract(mkroot('P.java', table.concat({
            'import java.util.function.Function;',
            'class P {',
            '    private static final Function<String, Integer> KEYF = v -> v.length();',
            '    @SuppressWarnings("x")', '    private static final Function<String, Integer> ANNF = v -> v.length();',
            '    private static final Function<String, Integer> WRAPF =', '        v -> v.length();',
            '    int run(java.util.List<String> xs) {',
            '        Function<String, Integer> wrl =', '            v -> v.length();',
            '        use(wrl);',
            '        return xs.stream().map(KEYF).map(ANNF).map(WRAPF).count();',
            '    }',
            '}',
        }, '\n')))
        local r = refs_of(jdata, 'P.java')
        ok(r['P::KEYF'], 'a lambda-valued FIELD passed as an argument is that def: ' .. vim.inspect(r))
        -- (the def starts INSIDE the declaration, not on its first row: an annotation, a wrap after `=`)
        ok(r['P::ANNF'] and r['P::WRAPF'] and r['P::wrl'], 'annotated / wrapped lambda fields and a wrapped local: ' .. vim.inspect(r))
        -- (and RELINK's mirror reads the same range: undo every upgrade, drop the refs, let relink decide)
        for _, c in ipairs(jdata.calls) do
            for _, a in ipairs(c.argv or {}) do if a.k == 'func' then a.k, a.to, a.up = 'local', nil, nil end end
        end
        local keep = {}
        for _, e in ipairs(jdata.edges) do if e.kind ~= 'ref' then keep[#keep + 1] = e end end
        jdata.edges = keep
        ts.relink(jdata, {})
        local r2 = refs_of(jdata, 'P.java')
        ok(r2['P::ANNF'] and r2['P::WRAPF'], 'after relink: the annotated / wrapped lambda fields still link: ' .. vim.inspect(r2))
    end
    local lr = refs_of(ts.extract(mkroot('l.lua', table.concat({
        'local function cmpf(a, b) return a < b end',
        'local sortf = function (t) table.sort(t, cmpf) end',
        'local wrapf =', '    function (t) return t end',
        'local function g(t) return pcall(sortf, t), pcall(wrapf, t) end',
        'local function lwrp(x) return x end',
        'local function h() local lwrp = wrap(lwrp) return lwrp end', -- (inside its own declaration: the OUTER lwrp)
        'return g, h',
    }, '\n'))), 'l.lua')
    ok(lr.cmpf and lr.sortf, 'lua: a local function / a local bound to a function is that def: ' .. vim.inspect(lr))
    ok(lr.wrapf, 'lua: a function value wrapped onto the next row is still the def its local names: ' .. vim.inspect(lr))
    ok(lr.lwrp, 'lua: `local lwrp = wrap(lwrp)` passes the OUTER lwrp: ' .. vim.inspect(lr))
    if has_parser('typescript') then
        -- (a bound argument is decided by its binder ALONE: the fn-chain gate's localdecl had refused a local arrow
        -- its own def — angular's timer_scheduler `const callback = () => …; setTimeout(callback, …)`)
        local tr = refs_of(ts.extract(mkroot('t.ts', table.concat({
            'export class S {', '  sched() {', '    const cbk = () => { this.x = 1; };', '    setTimeout(cbk, 10);', '  }', '}',
        }, '\n'))), 't.ts')
        ok(tr.cbk, 'ts: a local arrow passed as an argument is its own def: ' .. vim.inspect(tr))
    end
    if has_parser('go') then
        local gdata = ts.extract(mkroot('k.go', table.concat({
            'package m', 'type S struct{}', 'func (s *S) key(d string) string { return d }',
            'func (s *S) all(xs map[string]int) { for key, v := range xs { use(key, v) } }',
        }, '\n')))
        ok(not refs_of(gdata, 'k.go')['S.key'], 'go: a range var passed as an argument is not the method of its name')
        -- (the RELINK mirror re-tries every `local` argument: it must read the same veto off the argv)
        ts.relink(gdata, {})
        ok(not refs_of(gdata, 'k.go')['S.key'], 'go, after relink: still not the method of its name')
    end
end)

-- ⚠ A MULTI-ASSIGNMENT'S FUNCTION IS ITS OWN NAME'S (CART-1601): the functions query matches every name with every
-- value, and `rr, release = nil, function () end` minted the function as `rr` too (transport.lua's phantom).
test('defs: a function in a multi-assignment is minted under its OWN name only (CART-1601)', function ()
    local data = ts.extract(mkroot('m.lua', table.concat({
        'local function f(whole)', '  local rr, release', '  if whole then rr, release = nil, function () end end',
        '  return rr, release', 'end',
        'local a, b = 1, function () return 2 end',
        'local single = function () return 3 end',
        'return f',
    }, '\n')))
    local names = {}
    for _, n in ipairs(data.nodes) do if n.kind == 'function' then names[n.name] = true end end
    ok(names.release and names.b and names.single, 'the function is its own name\'s: ' .. vim.inspect(names))
    ok(not names.rr and not names.a, 'never another name\'s: ' .. vim.inspect(names))
end)

test('defs: a lua table-FIELD function is cbarg; a local function is not (the field_fn_cbarg set, CART-1592)', function ()
    local root = mkroot('t.lua', table.concat({
        'local function plain() return 1 end',
        'local tbl = { handler = function() return 2 end }',
        'return { plain = plain, tbl = tbl }',
    }, '\n'))
    local data = ts.extract(root)
    local by = {}
    for _, n in ipairs(data.nodes) do by[n.name] = n end
    ok(by.handler and by.handler.cbarg, 'a table-field function is cbarg')
    ok(by.plain and not by.plain.cbarg, 'a local function is not')
    vim.fn.delete(root, 'rf')
end)

-- (CART-1715: a call through a same-name FIELD alias `local f = H.f` reaches the def of that NAME — its binder's value
-- is H's field, which the name only guesses: the edge is INFERRED, so effects reads it hedged)
test('lua: a call through a same-name field alias is an inferred edge; a forward-declared local is not', function ()
    if not has_parser('lua') then skip 'no lua parser' end
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    local fd = assert(io.open(root .. '/m.lua', 'w'))
    fd:write(table.concat({
        'local H = {}',
        'local function within(x) return x end',
        'H.within = within',
        'local fwd',
        'local function use()',
        '  local within = H.within',
        '  return within(1), fwd()',
        'end',
        'function fwd() return 2 end',
        'return use', '' }, '\n'))
    fd:close()
    local d = ts.extract(root)
    -- (and RELINK's copy of the resolver: the audit nulls an inferred resolution, relink re-derives it)
    local par = require 'cartograph.parallel'
    local acc = ts.extract(root, { files = { 'm.lua' }, fileset = ts.list_files(root), skip_idpass = true })
    par.audit(acc)
    ts.relink(acc)
    vim.fn.delete(root, 'rf')
    for what, g in pairs { extract = d, relink = acc } do
        local got = {}
        for _, c in ipairs(g.calls) do if c.callee == 'within' or c.callee == 'fwd' then got[c.callee] = c end end
        ok(got.within and got.within.to and got.within.inferred, what .. ': within(1) through the alias: inferred — ' .. vim.inspect(got.within and { to = got.within.to, inferred = got.within.inferred, cba = got.within.cba }))
        ok(got.fwd and got.fwd.to and not got.fwd.inferred, what .. ': fwd(): the forward declaration IS the later def — ' .. vim.inspect(got.fwd and { to = got.fwd.to, inferred = got.fwd.inferred }))
    end
end)

-- (CART-0700: a SLICE registers what only the slice can see. A module-level call passes `cmp`, which names exactly one
-- function inside the slice and two in the corpus: the slice's resolution upgraded the argument and minted a
-- registration `main.lua -> x.lua::cmp`. The audit reopens the upgrade but killed only a FUNCTION's ref edge, so the
-- module's registration survived a relink that refuses the name. Which files shared a slice varied by run, so
-- `matrix server --cols par` named a different subset of five false `reg` edges each time)
test('parallel parity: a registration only a slice could resolve does not survive the relink (CART-0700)', function ()
    if not has_parser('lua') then skip 'no lua parser' end
    local par = require 'cartograph.parallel'
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    local function put(f, t) local fd = assert(io.open(root .. '/' .. f, 'w')); fd:write(t); fd:close() end
    put('main.lua', 'local t = { 3, 1, 2 }\ntable.sort(t, cmp)\nreturn t\n')
    put('x.lua', 'function cmp(a, b) return a < b end\n')
    put('y.lua', 'function cmp(a, b) return a > b end\n')
    local seq = ts.extract(root)
    local fileset = ts.list_files(root)
    local acc = { schema = 1, root = root, provider = 'treesitter', nodes = {}, edges = {}, calls = {}, stamps = {}, extends = {} }
    local sliced
    for _, slice in ipairs({ { 'main.lua', 'x.lua' }, { 'y.lua' } }) do
        local chunk = ts.extract(root, { files = slice, fileset = fileset, skip_idpass = true })
        for _, n in ipairs(chunk.nodes) do acc.nodes[#acc.nodes + 1] = n end
        for _, e in ipairs(chunk.edges) do
            acc.edges[#acc.edges + 1] = e
            if e.kind == 'reg' and e.from == 'main.lua' then sliced = e.to end
        end
        for _, c in ipairs(chunk.calls or {}) do acc.calls[#acc.calls + 1] = c end
    end
    vim.fn.delete(root, 'rf')
    eq('x.lua::cmp@0', sliced) -- the slice DID register it: the fixture reaches the seam
    par.audit(acc)
    ts.relink(acc)
    local function regs(g)
        local l = {}
        for _, e in ipairs(g.edges) do if e.kind == 'reg' then l[#l + 1] = e.from .. ' -> ' .. e.to end end
        table.sort(l)
        return l
    end
    eq(regs(seq), regs(acc)) -- the parallel registrations are the sequential ones
    eq({}, regs(acc))        -- and `cmp` is ambiguous in the corpus: nothing registers
    -- BY SITE, NOT BY PAIR: the same registration with an occurrence on ANOTHER line (as a data mention elsewhere in
    -- the file would give it) keeps that occurrence; only the refused argument's line goes
    local root2 = vim.fn.tempname(); vim.fn.mkdir(root2, 'p')
    local function put2(f, t) local fd = assert(io.open(root2 .. '/' .. f, 'w')); fd:write(t); fd:close() end
    put2('main.lua', 'local t = { 3, 1, 2 }\ntable.sort(t, cmp)\nreturn t\n')
    put2('x.lua', 'function cmp(a, b) return a < b end\n')
    put2('y.lua', 'function cmp(a, b) return a > b end\n')
    local fs2 = ts.list_files(root2)
    local acc2 = { schema = 1, root = root2, provider = 'treesitter', nodes = {}, edges = {}, calls = {}, stamps = {}, extends = {} }
    for _, slice in ipairs({ { 'main.lua', 'x.lua' }, { 'y.lua' } }) do
        local chunk = ts.extract(root2, { files = slice, fileset = fs2, skip_idpass = true })
        for _, n in ipairs(chunk.nodes) do acc2.nodes[#acc2.nodes + 1] = n end
        for _, e in ipairs(chunk.edges) do
            acc2.edges[#acc2.edges + 1] = e
            if e.kind == 'reg' and e.from == 'main.lua' then
                e.at[#e.at + 1] = { start = { line = 2, char = 7 }, ['end'] = { line = 2, char = 10 } }
            end
        end
        for _, c in ipairs(chunk.calls or {}) do acc2.calls[#acc2.calls + 1] = c end
    end
    vim.fn.delete(root2, 'rf')
    par.audit(acc2)
    ts.relink(acc2)
    local kept
    for _, e in ipairs(acc2.edges) do if e.kind == 'reg' and e.from == 'main.lua' then kept = e end end
    ok(kept, 'the registration with another occurrence survives')
    eq({ 2 }, vim.tbl_map(function (a) return a.start.line end, kept.at)) -- and only that occurrence
    -- ★ AND A METHOD, which the name index holds under its QUALIFIED name only (the bare name is in `tail`): a
    -- call passes an UNBOUND name `total`, and a method total() exists in one other class of the slice and a third
    -- class outside it (a name under three characters never upgrades). (It was a RECORD's compact constructor passing
    -- its component — the elasticsearch shape — until CART-2068 made a record's components bound fields with their own
    -- accessors: that name is no longer a candidate for another class's method at all. The relink mechanism is kept
    -- with a name the record does NOT declare. And it is a static FIELD INITIALISER, the region's: a compact constructor
    -- is a minted function since CART-0379, so a call in it is that function's `ref`, not the file's registration)
    if not has_parser('java') then return end
    local jroot = vim.fn.tempname(); vim.fn.mkdir(jroot, 'p')
    local function jput(f, t) local fd = assert(io.open(jroot .. '/' .. f, 'w')); fd:write(t); fd:close() end
    jput('R.java', 'import java.util.Objects;\npublic record R(int count) {\n    static final Object O = Objects.requireNonNull(total);\n}\n')
    -- (a FUNCTION VALUE, not a method: since CART-1969 a java identifier argument names only a lambda bound to the name —
    -- a declared method total() is no argument's value, and the slice would register nothing)
    jput('A.java', 'public class A {\n    static final Runnable total = () -> {};\n}\n')
    jput('B.java', 'public class B {\n    static final Runnable total = () -> {};\n}\n')
    local jseq = ts.extract(jroot)
    local jset = ts.list_files(jroot)
    local jacc = { schema = 1, root = jroot, provider = 'treesitter', nodes = {}, edges = {}, calls = {}, stamps = {}, extends = {} }
    local jsliced
    for _, slice in ipairs({ { 'R.java', 'A.java' }, { 'B.java' } }) do
        local chunk = ts.extract(jroot, { files = slice, fileset = jset, skip_idpass = true })
        for _, n in ipairs(chunk.nodes) do jacc.nodes[#jacc.nodes + 1] = n end
        for _, e in ipairs(chunk.edges) do
            jacc.edges[#jacc.edges + 1] = e
            if e.kind == 'reg' and e.from == 'R.java' then jsliced = e.to end
        end
        for _, c in ipairs(chunk.calls or {}) do jacc.calls[#jacc.calls + 1] = c end
        for _, x in ipairs(chunk.extends or {}) do jacc.extends[#jacc.extends + 1] = x end
    end
    vim.fn.delete(jroot, 'rf')
    eq('A.java::A::total@1', jsliced) -- the slice registered the lambda value
    par.audit(jacc)
    ts.relink(jacc)
    eq(regs(jseq), regs(jacc))
    eq({}, regs(jacc))
end)

-- (CART-1733: the inline and the parallel graph agree — the two causes the repo showed. The MONKEY-PATCH FENCE needs every
-- file, so relink applies it to the merged graph; and the cbarg pre-scans mark a function only when the argument's
-- BINDER is it — another file's `local helper` passed at module level is not e.lua's `helper`)
test('parallel parity: an override is no call target after relink; a same-named local argument elsewhere does not demote a function', function ()
    if not has_parser('lua') then skip 'no lua parser' end
    local par = require 'cartograph.parallel'
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    local function put(f, t) local fd = assert(io.open(root .. '/' .. f, 'w')); fd:write(t); fd:close() end
    put('a.lua', 'local M = {}\nfunction M.get() return 1 end\nreturn M\n')
    put('patch.lua', 'local a = require "a"\na.get = function () return 2 end\n')
    put('c.lua', 'local function use(a) return a.get() end\nreturn use\n')
    put('d.lua', 'local helper = 1\nprint(helper)\n')
    put('e.lua', 'local function helper() return 3 end\nreturn helper()\n')
    local seq = ts.extract(root)
    local fileset = ts.list_files(root)
    local acc = { schema = 1, root = root, provider = 'treesitter', nodes = {}, edges = {}, calls = {}, stamps = {}, extends = {} }
    for _, f in ipairs(fileset) do
        local chunk = ts.extract(root, { files = { f }, fileset = fileset, skip_idpass = true })
        for _, k in ipairs { 'nodes', 'edges', 'calls', 'extends' } do for _, x in ipairs(chunk[k] or {}) do acc[k][#acc[k] + 1] = x end end
    end
    par.audit(acc)
    ts.relink(acc)
    vim.fn.delete(root, 'rf')
    local function pick(d)
        local out = {}
        for _, c in ipairs(d.calls) do
            if c.file == 'c.lua' and c.callee == 'get' then out.get = tostring(c.to) .. (c.inferred and '~' or '') end
            if c.file == 'e.lua' and c.callee == 'helper' then out.helper = tostring(c.to) .. (c.inferred and '~' or '') end
        end
        return out
    end
    local s, p = pick(seq), pick(acc)
    ok(not tostring(s.get):find('patch.lua', 1, true), 'inline: the override is no target — ' .. tostring(s.get))
    eq(s.get, p.get, 'a.get(): inline and relink agree')
    eq('e.lua::helper@0', s.helper, 'inline: helper() is e.lua\'s own, confirmed')
    eq(s.helper, p.helper, 'helper(): inline and relink agree')
end)

-- (CART-1715: an import's `m.f` is bound to the module's FILE by the require — and to the def by the file's MODULE
-- TABLE: `M.f` confirmed; a def that merely ENDS in the member (a local `g` exported by `M.g = g`) is the name's guess)
test('lua: an import\'s member is confirmed when it is the module table\'s own; a tail fit in the file is inferred', function ()
    if not has_parser('lua') then skip 'no lua parser' end
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    local function put(f, t) local fd = assert(io.open(root .. '/' .. f, 'w')); fd:write(t); fd:close() end
    put('m.lua', 'local M = {}\nfunction M.f() return 1 end\nlocal function g() return 2 end\nM.g = g\nreturn M\n')
    put('o.lua', 'local O = {}\nfunction O.f() return 3 end\nfunction O.g() return 4 end\nreturn O\n')
    put('c.lua', 'local m = require "m"\nreturn m.f(), m.g()\n')
    local d = ts.extract(root)
    vim.fn.delete(root, 'rf')
    local got = {}
    for _, c in ipairs(d.calls) do if c.file == 'c.lua' then got[c.callee] = c end end
    eq('m.lua::M.f@1', got.f and got.f.to, 'm.f() is M.f')
    eq(nil, got.f and got.f.inferred, 'the module table\'s own member: confirmed')
    eq('m.lua::g@2', got.g and got.g.to, 'm.g() lands on the local g')
    eq(true, got.g and got.g.inferred, 'a tail fit in the file: inferred')
    local mod
    for _, n in ipairs(d.nodes) do if n.kind == 'module' and n.file == 'm.lua' then mod = n end end
    eq('M', mod and mod.mtab, 'the module node names its table')
end)

-- (CART-1715: `L.go()` names the def `function L.go()` only where both L are ONE binding — the solve.lua case: a
-- lattice parameter's `L.scratch()` had reached another function's local L's scratch, confirmed)
test('lua: a dotted call through ANOTHER binding of its root is an inferred edge; through the same one, confirmed', function ()
    if not has_parser('lua') then skip 'no lua parser' end
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    local fd = assert(io.open(root .. '/m.lua', 'w'))
    fd:write(table.concat({
        'local M = {}',
        'local function make()',
        '  local L = {}',
        '  function L.go() return 1 end',
        '  return L',
        'end',
        'function M.f() return 2 end',
        'function M.g() return M.f() end',
        'function M.use(o)',
        '  local L = o',
        '  return L.go()',
        'end',
        'return M, make', '' }, '\n'))
    fd:close()
    local par = require 'cartograph.parallel'
    local d = ts.extract(root)
    local acc = ts.extract(root, { files = { 'm.lua' }, fileset = ts.list_files(root), skip_idpass = true })
    par.audit(acc); ts.relink(acc)
    vim.fn.delete(root, 'rf')
    for what, g in pairs { extract = d, relink = acc } do
        local got = {}
        for _, c in ipairs(g.calls) do got[c.full or c.callee] = c end
        eq('m.lua::M.f@6', got['M.f'] and got['M.f'].to, what .. ': M.f()')
        eq(nil, got['M.f'] and got['M.f'].inferred, what .. ': M is one binding: confirmed')
        ok(got['L.go'] and got['L.go'].to and got['L.go'].inferred, what .. ': use\'s L is another binding: inferred — ' .. vim.inspect(got['L.go'] and { to = got['L.go'].to, inferred = got['L.go'].inferred, crk = got['L.go'].crk }))
    end
end)

-- (CART-2027: a string argument's ESCAPES are source text — `require('\102oo')` named a module `\102oo`, so a root-layout
-- foo.lua was never linked and flowtype read the require as unknown code. The argument reader now takes the VALUE
-- through the spec's decoder (lua's string_value, shared with flowtype since CART-2026); an escape whose meaning is the
-- Lua version's (`\x66`: "x66" on 5.1, "f" on 5.2+) is no known value — an expression, never the raw spelling)
test('treesitter: a Lua string argument is its decoded VALUE; a version-dependent escape is unknown (CART-2027)', function ()
    if not has_parser('lua') then skip('no lua parser') end
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    local function put(name, text) local fd = assert(io.open(root .. '/' .. name, 'w')); fd:write(text); fd:close() end
    put('foo.lua', 'return { x = 1 }\n')
    put('m.lua', 'local a = require("\\102oo")\nlocal b = require"\\102oo"\nlocal c = require("\\x66oo")\nprint("a\\tb")\n')
    local data = ts.extract(root)
    local imports = 0
    for _, e in ipairs(data.edges or {}) do if e.kind == 'import' and e.to == 'foo.lua' then imports = imports + 1 end end
    eq(2, imports, 'both decodable spellings link foo.lua')
    local seen = {}
    for _, c in ipairs(data.calls or {}) do
        local a1 = (c.argv or {})[1]
        if a1 then seen[#seen + 1] = a1.k .. ':' .. tostring(a1.v) end
    end
    table.sort(seen)
    ok(vim.tbl_contains(seen, 'lit:foo'), 'the value: ' .. vim.inspect(seen))
    ok(vim.tbl_contains(seen, 'expr:nil'), '\\x66oo is no known value: ' .. vim.inspect(seen))
    ok(vim.tbl_contains(seen, 'lit:a\tb'), '\\t decoded to a tab: ' .. vim.inspect(seen))
    for _, x in ipairs(seen) do ok(not x:find('\\', 1, true), 'no raw escape survives: ' .. x) end
    vim.fn.delete(root, 'rf')
end)

-- (CART-2051: a string argument's VALUE in every grammar — the delimiters the grammar marks off (python's prefix and
-- triple quote), its marked one-character escapes decoded, any other marked escape (\x, \u, \e) no value: an
-- expression. A raw string marks no escape and keeps its backslash; a lua long string is its content)
test('treesitter: a string argument is its value - marked delimiters off, common escapes decoded (CART-2051)', function ()
    local function vals(lang, name, text)
        if not has_parser(lang) then return nil end
        local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
        local fd = assert(io.open(root .. '/' .. name, 'w')); fd:write(text); fd:close()
        local data = ts.extract(root)
        vim.fn.delete(root, 'rf')
        local out = {}
        for _, c in ipairs(data.calls or {}) do
            if #(c.argv or {}) > 1 then for _, a in ipairs(c.argv) do out[#out + 1] = a.k == 'lit' and a.v or ('<' .. a.k .. '>') end end
        end
        return out
    end
    local py = vals('python', 'm.py', 'f(r"\\w+", "a\\nb", """x""", b\'q\', \'it\\\'s\', "\\x41", u"z")\n')
    if py then eq({ '\\w+', 'a\nb', 'x', 'q', "it's", '<expr>', 'z' }, py, 'python: prefixes and triple quotes off, \\n decoded, \\x unknown') end
    local rb = vals('ruby', 'm.rb', 'f("a\\nb", \'a\\nb\', "\\e[0m", "plain")\n')
    if rb then eq({ 'a\nb', 'a\\nb', '<expr>', 'plain' }, rb, 'ruby: a single-quoted \\n is two characters; \\e unknown') end
    local js = vals('javascript', 'm.js', 'f("a\\nb", \'it\\\'s\', "\\u0041", "plain");\n')
    if js then eq({ 'a\nb', "it's", '<expr>', 'plain' }, js, 'javascript: \\u unknown') end
    local lu = vals('lua', 'm.lua', 'f([[long]], "a\\tb", \'q\')\n')
    if lu then eq({ 'long', 'a\tb', 'q' }, lu, 'lua: a long string is its content') end
    if not (py or rb or js or lu) then skip('no parser') end
end)

-- CART-0735. `new T()` calls T::__construct (php recorded no call at all), and a php call whose key names a class resolves
-- only into the SAME class by PHP's rules: the class as written, read through the calling file's namespace + `use`
-- aliases, against the target class in its own file's namespace. A definition key is a bare class name, so a short-name
-- match bound a vendor `Request` to the project's. An inherited method, and a trait's, are admitted through the
-- supertype chain. The extract and the relink path agree.
test('php: `new T()` calls T::__construct, and a class-keyed call resolves only into the class PHP would load (CART-0735)', function ()
    if not has_parser('php') then skip 'no php parser' end
    local root = vim.fn.tempname()
    local function w(rel, lines)
        local dir = (root .. '/' .. rel):match('^(.*)/[^/]*$'); vim.fn.mkdir(dir, 'p')
        local fd = assert(io.open(root .. '/' .. rel, 'w')); fd:write(table.concat(lines, '\n') .. '\n'); fd:close()
    end
    w('src/Behat/Request.php', { '<?php', 'namespace App\\Behat;', 'class Request { public function __construct() {} }' })
    w('src/Other/Thing.php', { '<?php', 'namespace App\\Other;', 'class Thing { public function __construct() {} }' })
    w('src/Base/Model.php', { '<?php', 'namespace App\\Base;', 'class Model { public function __construct() {} public function save() {} }' })
    w('src/Shop/Local.php', { '<?php', 'namespace App\\Shop;', 'class Local { public function __construct() {} }' })
    w('src/Shop/Use1.php', { '<?php', 'namespace App\\Shop;',
        'use Symfony\\Component\\HttpFoundation\\Request;', -- a VENDOR class sharing the project's short name
        'use App\\Other\\Thing as T; use function App\\Behat\\Local;', -- a FUNCTION import binds no class name
        'class Use1 { public function a() {',
        '  $r = new Request();',          -- vendor: refused, never App\Behat\Request
        '  $t = new T();',                -- alias: App\Other\Thing
        '  $l = new Local();',            -- same namespace, no use
        '  $x = new \\App\\Behat\\Request();', -- fully qualified
        '  $o = new Thing();',            -- App\Shop\Thing: no such class, refused
        '} }' })
    w('src/Shop/Product.php', { '<?php', 'namespace App\\Shop;',
        'use App\\Base\\Model as BaseModel;', 'use App\\Other\\{Thing, Missing as M2};',
        'trait Helps { public function assist() {} }',
        'class Product extends BaseModel { use Helps;',
        '  public function __construct() { parent::__construct(); $this->save(); $this->assist(); new Thing(); }',
        '}' })
    local data = ts.extract(root)
    local function row(d, file, line)
        local out = {}
        for _, c in ipairs(d.calls or {}) do
            if c.file == file and c.line == line then out[#out + 1] = c end
        end
        return out
    end
    local function targets(d)
        local t = {}
        for _, c in ipairs(d.calls or {}) do
            t[#t + 1] = ('%s:%d %s -> %s'):format(c.file, c.line, tostring(c.full), c.to and c.to:match('^([^:]+)') or (c.refused and 'refused' or 'nil'))
        end
        table.sort(t)
        return t
    end
    local want = {
        'src/Shop/Product.php:6 Model::__construct -> src/Base/Model.php',   -- parent:: through an alias
        'src/Shop/Product.php:6 Product::assist -> src/Shop/Product.php',     -- a TRAIT's method: the class's
        'src/Shop/Product.php:6 Product::save -> src/Base/Model.php',         -- inherited, through the chain
        'src/Shop/Product.php:6 Thing::__construct -> src/Other/Thing.php',   -- a GROUP use
        'src/Shop/Use1.php:5 Request::__construct -> refused',
        'src/Shop/Use1.php:6 Thing::__construct -> src/Other/Thing.php',
        'src/Shop/Use1.php:7 Local::__construct -> src/Shop/Local.php',
        'src/Shop/Use1.php:8 Request::__construct -> src/Behat/Request.php',
        'src/Shop/Use1.php:9 Thing::__construct -> refused',
    }
    eq(want, targets(data))
    eq('Request', row(data, 'src/Shop/Use1.php', 5)[1].qcls, 'the class as written rides the record')
    -- the RELINK path (a warm graph re-resolved, every call cleared first) applies the same veto
    local rd = vim.deepcopy(data)
    for _, c in ipairs(rd.calls) do c.to, c.refused, c.inferred = nil, nil, nil end
    ts.relink(rd)
    eq(want, targets(rd), 'relink agrees with extract')
    vim.fn.delete(root, 'rf')
end)

-- CART-1967. A php call receiver is TYPED by a declaration PHP enforces: a parameter's single class type hint (unless
-- something in the function rebinds the variable), or a typed / constructor-promoted property of the enclosing class
-- (`$this->p->m()`). Keyed `Class::m`, so CART-0735's class veto decides the target — an interface's method stub
-- included, which is what the interface linker (CART-0692) acts on. Passing the variable as an argument may rebind it
-- by reference: hedged. A vendor type (no project class) stays external.
test('php: a typed parameter / property receiver keys its declared class (CART-1967)', function ()
    if not has_parser('php') then skip 'no php parser' end
    local root = vim.fn.tempname()
    local function w(rel, lines)
        local dir = (root .. '/' .. rel):match('^(.*)/[^/]*$'); vim.fn.mkdir(dir, 'p')
        local fd = assert(io.open(root .. '/' .. rel, 'w')); fd:write(table.concat(lines, '\n') .. '\n'); fd:close()
    end
    w('src/Repo/BaseRepoInterface.php', { '<?php', 'namespace App\\Repo;', 'interface BaseRepoInterface { public function total(); }' })
    w('src/Repo/RepoInterface.php', { '<?php', 'namespace App\\Repo;', 'interface RepoInterface extends BaseRepoInterface { public function find($id); }' })
    w('src/Repo/OtherRepo.php', { '<?php', 'namespace App\\Repo;', 'class OtherRepo { public function find($id) {} public function save() {} }' })
    w('src/Svc/Service.php', { '<?php', 'namespace App\\Svc;', 'use App\\Repo\\RepoInterface;', 'use App\\Repo\\OtherRepo;',
        'use Vendor\\Clock\\ClockInterface;', 'class Service {',
        '  public function a(RepoInterface $r) { return $r->find(1); }',                           -- 6
        '  public function b(?OtherRepo $o) { return $o->save(); }',                               -- 7
        '  public function c(OtherRepo $o) { $o = make(); return $o->save(); }',                   -- 8: rebound
        '  public function d(OtherRepo $o) { foreach ($xs as $o) {} return $o->save(); }',         -- 9: foreach binder
        '  public function e(OtherRepo $o) { $f = function () use (&$o) { return 1; }; return $o->save(); }', -- 10: by-ref use
        '  public function f(OtherRepo $o) { $g = fn() => $o->save(); return $g; }',              -- 11: arrow
        '  public function g(OtherRepo $o) { $h = function () use ($o) { return $o->save(); }; }', -- 12: closure use
        '  public function h(OtherRepo $o) { helper($o); return $o->save(); }',                    -- 13: argument: hedged
        '  public function i($u) { return $u->save(); }',                                          -- 14: untyped
        '  public function j(self $s) { return $s->a(null); }',                                    -- 15: self
        '  public function k(RepoInterface $r) { return $r->total(); }',                           -- 16: inherited by the interface
        '  public function l(ClockInterface $c) { return $c->now(); }',                            -- 17: a vendor type
        '  public function m(OtherRepo $o) { foreach ($xs as $k => $o) {} return $o->save(); }',   -- 18: a foreach VALUE
        '}' })
    w('src/Svc/Holder.php', { '<?php', 'namespace App\\Svc;', 'use App\\Repo\\RepoInterface;', 'use App\\Repo\\OtherRepo;',
        'class Holder { private RepoInterface $repo; protected $untyped; private static OtherRepo $st;',
        '  public function __construct(private OtherRepo $other) {}',
        '  public function run() { $this->repo->find(1); $this->other->save(); $this->untyped->save(); }', -- 6
        '}' })
    local data = ts.extract(root)
    vim.fn.delete(root, 'rf')
    local got = {}
    for _, c in ipairs(data.calls or {}) do
        if c.file:match('^src/Svc/') then
            got[#got + 1] = ('%s:%d %s %s%s'):format(c.file:match('([^/]+)%.php$'), c.line, tostring(c.qcls and c.full or '-'),
                c.to and c.to:match('([^/]+)%.php::') or (c.refused and 'refused' or 'nil'), c.hedge and ' ~' .. c.hedge or '')
        end
    end
    table.sort(got)
    local function has(s) for _, g in ipairs(got) do if g == s then return true end end return false end
    ok(has('Service:6 RepoInterface::find RepoInterface'), 'an interface-typed parameter lands on the interface: ' .. table.concat(got, ' | '))
    ok(has('Service:7 OtherRepo::save OtherRepo'), '?Type')
    ok(not has('Service:8 OtherRepo::save OtherRepo'), 'a rebound parameter is not typed')
    ok(not has('Service:9 OtherRepo::save OtherRepo'), 'a foreach binder rebinds it')
    ok(not has('Service:10 OtherRepo::save OtherRepo'), 'a by-reference closure use may rebind it')
    ok(not has('Service:18 OtherRepo::save OtherRepo'), 'a foreach key => VALUE binder rebinds it')
    ok(has('Service:11 OtherRepo::save OtherRepo'), 'an arrow function sees the parameter')
    ok(has('Service:12 OtherRepo::save OtherRepo'), 'a closure sees it through use ($o)')
    ok(has('Service:13 OtherRepo::save OtherRepo ~byref-arg'), 'passed as an argument: hedged')
    ok(has('Service:14 - OtherRepo'), 'an untyped receiver keeps the name match')
    ok(has('Service:15 Service::a Service'), 'self names the enclosing class')
    ok(has('Service:16 RepoInterface::total BaseRepoInterface'), 'a method the interface inherits: through its extends')
    ok(has('Service:17 ClockInterface::now nil'), 'a vendor type: no project class, external')
    ok(has('Holder:6 RepoInterface::find RepoInterface'), 'a typed property')
    ok(has('Holder:6 OtherRepo::save OtherRepo'), 'a constructor-promoted property')
    ok(has('Holder:6 - OtherRepo'), 'an untyped property keeps the name match')
end)

-- CART-1974. An EXPLICIT static call `T::m()` names its class: keyed by it (an alias names its real class) behind the class
-- veto. It had been looked up by the bare member across every class — T::make beside U::make refused ambiguous, and a
-- short member T::s() fell to the noise floor.
test('php: an explicit static call T::m() resolves into the class it names (CART-1974)', function ()
    if not has_parser('php') then skip 'no php parser' end
    local root = vim.fn.tempname()
    local function w(rel, lines)
        local dir = (root .. '/' .. rel):match('^(.*)/[^/]*$'); vim.fn.mkdir(dir, 'p')
        local fd = assert(io.open(root .. '/' .. rel, 'w')); fd:write(table.concat(lines, '\n') .. '\n'); fd:close()
    end
    w('src/A/T.php', { '<?php', 'namespace App\\A;', 'class T { public static function make() {} public static function s() {} }',
        'class U { public static function make() {} }' })
    w('src/A/Foo.php', { '<?php', 'namespace App\\A;', 'class Foo { public static function bar() {} }', 'class Kid extends T {}' })
    w('src/B/g.php', { '<?php', 'namespace App\\B;', 'use App\\A\\T;', 'use App\\A\\T as Alias;', 'use App\\A\\Kid;', 'use Vendor\\Foo;',
        'function g() { T::make(); T::s(); Alias::make(); Foo::bar(); Kid::make(); \\App\\A\\U::make(); }' })
    local data = ts.extract(root)
    vim.fn.delete(root, 'rf')
    local got = {}
    for _, c in ipairs(data.calls or {}) do
        if c.file == 'src/B/g.php' then got[#got + 1] = ('%s %s -> %s'):format(tostring(c.full), tostring(c.qcls),
            c.to and c.to:match('::([%w_]+::[%w_]+)@') or (c.refused and c.refused.rule or 'nil')) end
    end
    table.sort(got)
    eq({ 'Foo::bar Foo -> blocked',          -- a VENDOR Foo, not the project's App\A\Foo
         'Kid::make Kid -> T::make',          -- inherited, through extends
         'T::make Alias -> T::make',          -- an alias names its class
         'T::make T -> T::make',              -- not U::make: the class is named
         'T::s T -> T::s',                    -- a short member resolves once it is qualified
         'U::make \\App\\A\\U -> U::make' }, got)
end)

-- CART-2069. php method names are CASE-INSENSITIVE, and a class-keyed call the resolver leaves without a target walks
-- its class's chain BY FQCN (class, parents, traits, parent interfaces) for a member matching case-insensitively — the
-- nearest level with exactly one match answers, two at one level refuse. It only fills an empty slot. An inherited
-- constructor is reached the same way. Extract and relink agree.
test('php: a class-keyed call with no target walks its class chain, case-insensitively (CART-2069)', function ()
    if not has_parser('php') then skip 'no php parser' end
    local root = vim.fn.tempname()
    local function w(rel, lines)
        local dir = (root .. '/' .. rel):match('^(.*)/[^/]*$'); vim.fn.mkdir(dir, 'p')
        local fd = assert(io.open(root .. '/' .. rel, 'w')); fd:write(table.concat(lines, '\n') .. '\n'); fd:close()
    end
    w('src/Base.php', { '<?php', 'namespace App;',
        'class BaseService { protected function getStockservice() {} public function __construct() {} }',
        'class Other { protected function getStockService() {} }',     -- the wrong, exact-case match elsewhere
        'trait T1 { public function dup() {} }', 'trait T2 { public function dup() {} }' })
    w('src/Calendar.php', { '<?php', 'namespace App;', 'class Calendar extends BaseService {', '  use T1, T2;',
        '  public function run() { $this->getStockService(); $this->RUN2(); $this->dup(); }',
        '  public function run2() {}', '}', 'function mk() { return new Calendar(); }' })
    local data = ts.extract(root)
    vim.fn.delete(root, 'rf')
    local function targets(d)
        local t = {}
        for _, c in ipairs(d.calls or {}) do
            if c.file == 'src/Calendar.php' then
                t[#t + 1] = ('%s -> %s'):format(tostring(c.full), c.to and c.to:match('::([%w_]+::[%w_]+)@') or 'nil')
            end
        end
        table.sort(t)
        return t
    end
    local want = {
        'Calendar::RUN2 -> Calendar::run2',                       -- same class, another case
        'Calendar::__construct -> BaseService::__construct',      -- an inherited constructor
        'Calendar::dup -> nil',                                   -- two traits at one level: refused
        'Calendar::getStockService -> BaseService::getStockservice', -- the chain's, not Other's exact-case one
    }
    eq(want, targets(data))
    local rd = vim.deepcopy(data)
    for _, c in ipairs(rd.calls) do c.to, c.refused, c.inferred = nil, nil, nil end
    ts.relink(rd)
    eq(want, targets(rd), 'relink agrees')
end)

-- CART-2075. A java parameter or local that shadows a field is that binding, not the field: `U(int size) { check(size);
-- this.size = size; }` READS the parameter and WRITES the field through `this` — the use edge keeps the write and drops the
-- read; a method's local of the field's name (`int size = 3; check(size)`) charges the field nothing; a method with no
-- shadow still reads the field.
test('java: a parameter or local shadowing a field is not a use of it; this.f still writes it (CART-2075)', function ()
    if not has_parser('java') then skip 'no java parser' end
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    local fd = assert(io.open(root .. '/U.java', 'w'))
    fd:write(table.concat({ 'package p;', 'public class U {', '  int size;', '  static void check(Object c) {}',
        '  U(int size) { check(size); this.size = size; }', '  void g() { check(size); }',
        '  void h() { int size = 3; check(size); }', '}' }, '\n') .. '\n')
    fd:close()
    local data = ts.extract(root)
    vim.fn.delete(root, 'rf')
    local rw = {}
    for _, e in ipairs(data.edges) do
        if e.kind == 'use' and e.to:match('::var:size@') then rw[e.from:match('::([%w_]+::[%w_]+)@')] = e.rw end
    end
    eq({ ['U::U'] = 2, ['U::g'] = 1 }, rw, 'U writes the field (rw 2, no read), g reads it, h does not touch it')
end)

-- CART-2071. A bare read of a record component is the component, never its implicit accessor: `check(count)` in a method
-- of `record R(int count)` passed the synthetic R::count as a callback (a ref edge to a method no line names), because the
-- component's binder spans its declaration and the accessor is minted at that name. An explicit `r.count()` still calls it.
test('java: a record component passed as an argument is no ref to its synthetic accessor (CART-2071)', function ()
    if not has_parser('java') then skip 'no java parser' end
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    local fd = assert(io.open(root .. '/T.java', 'w'))
    fd:write(table.concat({ 'package p;', 'public class T {', '  record R(int count) {', '    static void check(int c) {}',
        '    void m() { check(count); }', '  }', '  static int n(R r) { return r.count(); }', '}' }, '\n') .. '\n')
    fd:close()
    local data = ts.extract(root)
    vim.fn.delete(root, 'rf')
    local into = {}
    for _, e in ipairs(data.edges) do
        if e.to:match('::R::count@') then into[#into + 1] = e.kind .. ' ' .. e.from:match('::([%w_]+::[%w_]+)@') end
    end
    eq({ 'ref T::n' }, into, 'only the explicit accessor call reaches R::count')
end)

-- CART-2070. `new T(…)` calls T's constructor: keyed T::T like any Class::m call, for a plain, a generic and a nested
-- (scoped) type, and a record's compact constructor; a class with no declared constructor and a JDK class have no target.
test('java: new T() calls T::T — plain, generic, nested and compact; none without a declared constructor (CART-2070)', function ()
    if not has_parser('java') then skip 'no java parser' end
    local root = vim.fn.tempname(); vim.fn.mkdir(root .. '/p', 'p')
    local function put(f, lines)
        local fd = assert(io.open(root .. '/p/' .. f, 'w')); fd:write(table.concat(lines, '\n') .. '\n'); fd:close()
    end
    put('U.java', { 'package p;', 'public class U {', '  U() { }', '  static U make() { return new U(); }', '}' })
    put('G.java', { 'package p;', 'public class G<T> {', '  public G() { }', '  public static class In { public In() { } }',
        '  record R(int n) { public R { } }', '}' })
    put('V.java', { 'package p;', 'import java.util.ArrayList;', 'public class V {',
        '  Object f() { new G<String>(); new G.In(); new G.R(1); new ArrayList<>(); return new NoCtor(); }',
        '  void g(byte[] b) { new UB(b, 0, 1); new Plain(1); new Canon("a", null); }', '}',
        'class NoCtor { }' })
    -- a record's IMPLICIT canonical constructor: minted unless declared (compact, or the components' types in order),
    -- and a declared non-canonical one does not shadow it
    put('Rec.java', { 'package p;', 'record UB(byte[] bytes, int offset, int length) {',
        '  public UB(byte[] bytes) { this(bytes, 0, bytes.length); }', '}', 'record Plain(int a) { }',
        'record Canon(String s, java.util.List<String> xs) {',
        '  public Canon(String s, java.util.List<String> xs) { this.s = s; this.xs = xs; }', '}' })
    -- a JDK class, written package-qualified or imported, is not the project's class of the same simple name
    put('LogManager.java', { 'package p;', 'public class LogManager { public LogManager() { } }' })
    put('J.java', { 'package p;', 'public class J { void a() { new java.util.logging.LogManager() {}; new LogManager(); } }' })
    put('K.java', { 'package p;', 'import java.util.logging.LogManager;', 'public class K { void b() { new LogManager(); } }' })
    local data = ts.extract(root)
    vim.fn.delete(root, 'rf')
    local to, logm = {}, {}
    for _, c in ipairs(data.calls) do
        if c.full and c.full:match('::') and c.callee == c.full:match('([%w_]+)::[%w_]+$') then
            to[c.full] = c.to and c.to:match('::([%w_]+::[%w_]+)@') or false
        end
        if c.callee == 'LogManager' then logm[#logm + 1] = c.file .. ' ' .. c.full .. ' ' .. tostring(c.to ~= nil) end
    end
    table.sort(logm)
    eq({ 'p/J.java LogManager::LogManager true', 'p/J.java java.util.logging.LogManager::LogManager false',
        'p/K.java java.util.logging.LogManager::LogManager false' }, logm, 'a JDK LogManager never lands on the project one')
    eq('U::U', to['U::U'], 'a plain new T()')
    eq('G::G', to['G::G'], 'a generic new T<A>()')
    eq('In::In', to['In::In'], 'a nested new T.In()')
    eq('R::R', to['R::R'], 'a record compact constructor')
    eq(false, to['NoCtor::NoCtor'], 'no declared constructor: no target')
    eq(false, to['java.util.ArrayList::ArrayList'], 'an imported JDK class: its full name, no target')
    eq('Plain::Plain', to['Plain::Plain'], 'a record with no constructor: its implicit canonical one')
    eq('Canon::Canon', to['Canon::Canon'], 'a declared canonical constructor')
    -- (two overloads by name; the implicit canonical one carries its three components as parameters, so the ARITY pass
    -- decides `new UB(b, 0, 1)` — it was refused while the minted constructor had no parameter list, CART-2121)
    eq('UB::UB', to['UB::UB'], 'a declared one-arg constructor beside the implicit canonical one: the count decides')
    local ubto
    for _, c in ipairs(data.calls) do if c.full == 'UB::UB' then ubto = c.to end end
    local ubn
    for _, n in ipairs(data.nodes) do if n.id == ubto then ubn = n end end
    ok(ubn and ubn.synth and #ubn.params == 3, 'the three-argument call reaches the canonical (minted) constructor')
    local synth = {}
    for _, n in ipairs(data.nodes) do if n.synth and n.name and n.name:match('^(%w+)::%1$') then synth[n.name] = true end end
    eq({ ['Plain::Plain'] = true, ['UB::UB'] = true }, synth, 'only the records that do not declare it get one')
end)

-- CART-0379. A record's compact constructor is a constructor: `public R { … }` mints R::R, binds the record's components
-- as its params (so `count` is the parameter, not a reference to the accessor), owns its calls, and its body has flow rows
-- (an `if` included). A `static { … }` block stays with the file's region: load-time code, no name, no minted owner.
test('java: a record compact constructor is a minted constructor, a static block stays region-owned (CART-0379)', function ()
    if not has_parser('java') then skip 'no java parser' end
    local flow = require 'cartograph.flow'
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    local fd = assert(io.open(root .. '/S.java', 'w'))
    fd:write(table.concat({ 'package p;', 'public class S {', '  static int helper() { return 1; }',
        '  static { if (helper() > 0) { helper(); } }',
        '  record R(int count) {', '    public R {', '      if (count < 0) { throw new IllegalArgumentException(); }',
        '      check(count);', '    }', '    static void check(int c) {}', '  }', '}' }, '\n') .. '\n')
    fd:close()
    local data = ts.extract(root)
    vim.fn.delete(root, 'rf')
    local ctor
    for _, n in ipairs(data.nodes) do if n.name == 'R::R' then ctor = n end end
    ok(ctor, 'the compact constructor is minted')
    eq({ 'count' }, ctor.params, 'its parameters are the record components')
    local edges = {}
    for _, e in ipairs(data.edges) do edges[e.kind .. ' ' .. e.from .. ' ' .. e.to] = true end
    ok(edges['ref ' .. ctor.id .. ' S.java::R::check@9'], 'the constructor owns its call')
    local ncall = 0
    for _, c in ipairs(data.calls) do
        if c.callee == 'check' then ncall = ncall + 1; eq(nil, c.top, 'a call in the constructor is not top-level (fn_types)') end
    end
    eq(1, ncall)
    ok(edges['ref S.java::region@0 S.java::S::helper@2'], 'the static block stays with the region')
    for k in pairs(edges) do ok(not k:match('R::count'), 'a component read is the parameter, not the accessor: ' .. k) end
    local kinds = {}
    for _, r in ipairs(flow.rows(ctor)) do kinds[r.kind] = true end
    ok(kinds.if_statement, 'the constructor body has flow rows, its if included')
end)

-- CART-2068. A Java record component's implicit accessor is a method: `record Descriptor(String className, String
-- methodName)` mints Descriptor::methodName (not className, whose accessor the body declares itself), so a typed call
-- `item.methodName()` resolves into the record instead of a name match on an unrelated class. And a record's components
-- are its typed fields: `this.sig.methodName()` reads Sig's accessor.
test('java: a record component mints its implicit accessor and types its field (CART-2068)', function ()
    if not has_parser('java') then skip 'no java parser' end
    local root = vim.fn.tempname()
    local function w(rel, lines)
        local dir = (root .. '/' .. rel):match('^(.*)/[^/]*$'); vim.fn.mkdir(dir, 'p')
        local fd = assert(io.open(root .. '/' .. rel, 'w')); fd:write(table.concat(lines, '\n') .. '\n'); fd:close()
    end
    w('src/c/Utils.java', { 'package c;', 'public class Utils {', '  static int load() { return 1; }',
        '  record Descriptor(String className, String methodName) { public String className() { return "x"; } }', '}' })
    w('src/c/Sig.java', { 'package c;', 'public record Sig(String methodName) {}' })
    w('src/c/Key.java', { 'package c;', 'public record Key(String className, Sig sig) {',
        '  public String methodName() { return this.sig.methodName(); }', '}' })
    w('src/k/Other.java', { 'package k;', 'public class Other { public String methodName() { return "k"; } }' })
    w('src/c/T.java', { 'package c;', 'import c.Utils.Descriptor;', 'public class T {',
        '  boolean f(Descriptor item) { return item.methodName() != null && item.className() != null; }', '}' })
    local data = ts.extract(root)
    vim.fn.delete(root, 'rf')
    local synth, named = {}, {}
    for _, n in ipairs(data.nodes) do
        if n.name and n.name:match('^Descriptor::') then named[n.name] = (named[n.name] or 0) + 1; if n.synth then synth[n.name] = true end end
    end
    eq(true, synth['Descriptor::methodName'], 'the implicit accessor is minted')
    eq(1, named['Descriptor::className'], 'a DECLARED accessor is not minted twice')
    ok(not synth['Descriptor::className'], 'and the declared one is the real node')
    local to = {}
    for _, c in ipairs(data.calls) do if c.full then to[c.file .. ' ' .. c.full] = c.to and c.to:match('::([%w_]+::[%w_]+)@') end end
    eq('Descriptor::methodName', to['src/c/T.java Descriptor::methodName'], 'the typed call lands in the record, not Other')
    eq('Descriptor::className', to['src/c/T.java Descriptor::className'])
    eq('Sig::methodName', to['src/c/Key.java Sig::methodName'], 'a record component is a typed field')
end)
