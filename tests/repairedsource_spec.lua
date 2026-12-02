-- CART-0441: every ANALYSIS re-parse reads the tree EXTRACTION read. Extraction runs the effective spec's src_repair
-- (the base spec composed over the graph's packs) to a fixpoint before it builds a node; the analysis seams parsed the
-- raw bytes, so a function the graph names was not in their tree (guile/libguile: 1,209 of 2,892 untorn C functions
-- had no function_definition at their row). ts.repaired_source / ts.repaired_parser are the one helper; the write
-- paths (optapply, txn) never take it.
local ts = require 'cartograph.providers.treesitter'
local store = require 'cartograph.store'

local function tree(files)
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    for rel, text in pairs(files) do
        vim.fn.mkdir(vim.fn.fnamemodify(root .. '/' .. rel, ':h'), 'p')
        local fd = assert(io.open(root .. '/' .. rel, 'w')); fd:write(text); fd:close()
    end
    return root
end

-- (a guile primitive: SCM_DEFINE is the guile PACK's repair, not the base C spec's — so only a seam that composes
-- the graph's packs reads it as a function)
local PRIM = table.concat({
    'typedef void *SCM;',
    'SCM_DEFINE (scm_string_null_p, "string-null?", 1, 0, 0,',
    '           (SCM str),',
    '\t    "doc")',
    '#define FUNC_NAME s_scm_string_null_p',
    '{',
    '  SCM n = helper (str);',
    '  return n;',
    '}',
    '#undef FUNC_NAME',
}, '\n') .. '\n'

local function fn_def_at(root, row)
    local found = false
    local function rec(n)
        if n:type() == 'function_definition' and n:start() == row then found = true end
        for c in n:iter_children() do if c:named() then rec(c) end end
    end
    rec(root)
    return found
end

test('repaired_source: the guile pack repairs a snarf header; without the pack, the bytes are untouched (CART-0441)', function ()
    if not parser_available('c') then skip 'no c parser' end
    local raw = vim.treesitter.get_string_parser(PRIM, 'c'):parse()[1]:root()
    eq(false, fn_def_at(raw, 1), 'the raw parse has no function at the SCM_DEFINE row')
    eq(PRIM, ts.repaired_source(PRIM, 'c', nil), 'no pack: the base C spec does not know snarf')
    local p, text = ts.repaired_parser(PRIM, 'c', { 'guile' })
    ok(p, 'a parser')
    eq(#PRIM, #text, 'length-preserving')
    ok(text ~= PRIM, 'repaired')
    eq(true, fn_def_at(p:parse()[1]:root(), 1), 'the repaired tree has the function extraction minted')
    -- (memoized: the second ask is the same text, and hands back no parser — the caller parses the text itself)
    local t2, p2 = ts.repaired_source(PRIM, 'c', { 'guile' })
    eq(text, t2); eq(nil, p2)
    local p3 = ts.repaired_parser(PRIM, 'c', { 'guile' })
    eq(true, fn_def_at(p3:parse()[1]:root(), 1), 'a memo hit parses the repaired text')
    -- (a language with no src_repair: the source itself, no parse spent)
    eq('x = 1', ts.repaired_source('x = 1', 'lua', { 'guile' }))
end)

test('expr: a guile primitive has rows — the re-parse composes the graph packs, as extraction did (CART-0441)', function ()
    if not parser_available('c') then skip 'no c parser' end
    local root = tree({ ['libguile/snarf.h'] = '/* snarf */\n', ['libguile/prims.c'] = PRIM })
    store.ingest(ts.extract(root .. '/libguile', { packs = { 'guile' } }))
    eq({ 'guile' }, store.data.packs)
    local fn
    for _, n in ipairs(store.data.nodes) do if n.name == 'scm_string_null_p' and n.kind == 'function' then fn = n end end
    ok(fn and not fn.torn, 'extraction minted the primitive')
    local expr = require 'cartograph.expr'
    require('cartograph.parsecache').clear(); expr.parse_release()
    local e = expr.of(store, fn.id)
    vim.fn.delete(root, 'rf')
    ok(e and #e.fl.stmts >= 2, 'the body is read: the base spec alone found no function at the row and gave nil')
end)

test('lens: a guile primitive is located in its tree (CART-0441)', function ()
    if not parser_available('c') then skip 'no c parser' end
    local root = tree({ ['libguile/snarf.h'] = '/* snarf */\n', ['libguile/prims.c'] = PRIM })
    store.ingest(ts.extract(root .. '/libguile', { packs = { 'guile' } }))
    local fn
    for _, n in ipairs(store.data.nodes) do if n.name == 'scm_string_null_p' and n.kind == 'function' then fn = n end end
    local r = require('cartograph.lens').report(store, fn.id)
    vim.fn.delete(root, 'rf')
    -- (a refusal is a one-line report too: 'branch-values: could not locate the function AST' on the raw tree)
    ok(r[1]:find('what flows through each branch', 1, true), r[1])
end)

test('nilflow: a deref inside a macro-headed class names its method, not the wreck (CART-0441)', function ()
    if not parser_available('cpp') then skip 'no cpp parser' end
    local src = table.concat({
        'class EXPORT_IT Foo {',
        ' public:',
        '  void m(Map *map, int p) {',
        '    Block *b = map->getBlockNoCreateNoEx(p);',
        '    b->x = 1;',
        '  }',
        '};', '' }, '\n')
    local d = require('cartograph.nilflow').null_derefs(src)
    eq(1, #d)
    eq('m', d[1].fn, 'the raw parse reads the class as a function and names the finding "?"')
    eq('b', d[1].var)
end)
