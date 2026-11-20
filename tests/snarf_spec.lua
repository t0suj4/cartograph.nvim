-- CART-2227: guile writes each primitive's C header as a macro call (`SCM_DEFINE (fn, "name", req, opt, rest,
-- (SCM a), "doc")`, then `#define FUNC_NAME …`, then the body). tree-sitter reads a top-level call and a stray block,
-- so every primitive's body was torn. The guile PACK (activated by guile's libguile/snarf.h) rewrites the call into
-- the header snarf.h expands it to, `SCM fn (SCM a)`, length-preserving.
local ts = require 'cartograph.providers.treesitter'
local tsutil = require 'cartograph.spec.tsutil'

local function tree(files)
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    for rel, text in pairs(files) do
        vim.fn.mkdir(vim.fn.fnamemodify(root .. '/' .. rel, ':h'), 'p')
        local fd = assert(io.open(root .. '/' .. rel, 'w')); fd:write(text); fd:close()
    end
    return root
end
local function parse(s) return vim.treesitter.get_string_parser(s, 'c'):parse()[1]:root() end

local PRIM = table.concat({
    'typedef void *SCM;',
    'SCM_DEFINE (scm_string_null_p, "string-null?", 1, 0, 0,',
    '           (SCM str),',
    '\t    "Return @code{#t} if @var{str}\'s length is zero, and\\n"',
    '\t    "(string-null? \\"\\")  @result{} #t\\n"',
    '\t    "@end lisp")',
    '#define FUNC_NAME s_scm_string_null_p',
    '{',
    '  return helper (str);',
    '}',
    '#undef FUNC_NAME',
    'SCM_PRIMITIVE_GENERIC (scm_exact_p, "exact?", 1, 0, 0,',
    '\t\t       (SCM x),',
    '\t    "doc")',
    '#define FUNC_NAME s_scm_exact_p',
    '{',
    '  return scm_string_null_p (x);',
    '}',
    '#undef FUNC_NAME',
}, '\n') .. '\n'

test('guile: a snarf macro call is rewritten into the C header it expands to (CART-2227)', function ()
    if not parser_available('c') then skip 'no c parser' end
    local rep = ts.packs.guile.src_repair
    local fixed = rep(parse(PRIM), PRIM)
    ok(fixed, 'repaired')
    eq(#PRIM, #fixed, 'length-preserving')
    eq(select(2, PRIM:gsub('\n', '')), select(2, fixed:gsub('\n', '')), 'line count kept')
    ok(fixed:find('SCM%s+scm_string_null_p') and fixed:find('(SCM str)', 1, true), fixed)
    ok(not fixed:find('SCM_DEFINE', 1, true) and not fixed:find('#define FUNC_NAME', 1, true) and fixed:find('#undef FUNC_NAME', 1, true), fixed)
    ok(not parse(fixed):has_error(), fixed)
end)

test('guile: with the pack, primitives are function nodes and call targets; the shape activates it (CART-2227)', function ()
    if not parser_available('c') then skip 'no c parser' end
    -- (the base C spec's repairs still run once the pack's has: a trailing SCM_UNUSED, CART-2226)
    local root = tree({ ['libguile/snarf.h'] = '/* snarf */\n', ['libguile/prims.c'] = PRIM
            .. 'static int quiet (int a SCM_UNUSED, int b SCM_UNUSED) { return 0; }\n',
        ['libguile/use.c'] = 'typedef void *SCM;\nSCM caller (SCM v) { return scm_exact_p (v); }\n' })
    eq({ 'guile' }, require('cartograph.shapes').packs_for(root .. '/libguile'))
    local d = ts.extract(root .. '/libguile', { packs = { 'guile' } })
    local plain = ts.extract(root .. '/libguile', { packs = {} })
    vim.fn.delete(root, 'rf')
    local fns, torn = {}, 0
    for _, n in ipairs(d.nodes) do
        if n.kind == 'function' then fns[n.name] = n.torn and 'torn' or 'ok' end
        if n.torn then torn = torn + 1 end
    end
    eq('ok', fns.scm_string_null_p); eq('ok', fns.scm_exact_p); eq('ok', fns.quiet); eq(0, torn)
    local to = {}
    for _, c in ipairs(d.calls) do to[c.file .. ':' .. c.callee] = c.to end
    eq('prims.c::scm_exact_p@11', to['use.c:scm_exact_p'])
    eq('prims.c::scm_string_null_p@1', to['prims.c:scm_string_null_p'])
    -- without the pack the base C spec cannot read it: the snarf macro is a framework idiom, not C
    local pfns = {}
    for _, n in ipairs(plain.nodes) do if n.kind == 'function' and not n.torn then pfns[n.name] = true end end
    eq(nil, pfns.scm_exact_p)
end)

test('guile: the rewrite leaves other macro calls and a call not followed by a body alone (CART-2227)', function ()
    if not parser_available('c') then skip 'no c parser' end
    local rep = ts.packs.guile.src_repair
    local broken = 'int broken( {\n'
    -- a macro the pack does not declare
    eq(nil, rep(parse('\nOTHER_DEFINE (f, "f", 1, 0, 0, (SCM x), "d")\n{\n  return x;\n}\n' .. broken),
        '\nOTHER_DEFINE (f, "f", 1, 0, 0, (SCM x), "d")\n{\n  return x;\n}\n' .. broken))
    -- a declared macro whose call is followed by code, not a body
    local nobody = '\nSCM_DEFINE (f, "f", 1, 0, 0, (SCM x), "d")\nint y;\n' .. broken
    eq(nil, rep(parse(nobody), nobody))
    -- too few arguments: no parameter list to keep
    local short = '\nSCM_DEFINE (f, "f")\n{\n}\n' .. broken
    eq(nil, rep(parse(short), short))
end)
