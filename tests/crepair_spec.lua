-- CART-2226: guile's libguile was 42% torn (5,460 of 12,964 nodes) and the C spec had no src_repair. The generic text
-- repairs written for C++ (CART-2220 / 2222 / 2225) now also serve C, with two additions: a decoration written AFTER
-- what it decorates (`SCM_UNUSED`), and a LEADING macro the grammar takes for the type (`SCM_API SCM f (…)`).
local ts = require 'cartograph.providers.treesitter'
local tsutil = require 'cartograph.spec.tsutil'

local function tree(files)
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    for rel, text in pairs(files) do
        local fd = assert(io.open(root .. '/' .. rel, 'w')); fd:write(text); fd:close()
    end
    return root
end
local function parse(s) return vim.treesitter.get_string_parser(s, 'c'):parse()[1]:root() end

test('c: a decoration AFTER a declarator or a parameter is blanked; a lone one in a parameter is left (CART-2226)', function ()
    if not parser_available('c') then skip 'no c parser' end
    local function repair(s) return tsutil.trailing_decor_repair(parse(s), s) end
    -- after a function declarator's parameter list: never C, always a decoration
    local fn = 'static inline int h (double z) UNUSED_ATTR;\nint broken( {\n'
    local f = repair(fn)
    ok(f and f:find('(double z)', 1, true) and not f:find('UNUSED_ATTR', 1, true), tostring(f))
    -- a parameter's trailing token is the macro where it repeats; the real names (pstate, a) stay
    local params = 'static int f (int port, void *pstate UNUSED_P) { return 0; }\nstatic int g (int a UNUSED_P, int b) { return b; }\n'
    local p = repair(params)
    ok(p and p:find('*pstate', 1, true) and p:find('int a', 1, true) and not p:find('UNUSED_P', 1, true), tostring(p))
    eq(#params, #p, 'length-preserving')
    ok(not parse(p):has_error(), p)
    -- ONCE in the file, `int a MACRO` and `int MACRO a` read the same: left alone
    eq(nil, repair('static int g (int a ONCE_P, int b) { return b; }\n'))
end)

test('c: the C spec repairs a libguile-shaped tree — no def torn, and a header extern-macro global links (CART-2226)', function ()
    if not parser_available('c') then skip 'no c parser' end
    local root = tree({
        -- SCM_API is guile's extern macro; the header's initializer-less globals are DECLARATIONS
        ['api.h'] = 'typedef void *SCM;\nstatic int hidden;\nSCM_API SCM scm_nullstr;\nSCM_API SCM scm_exact_p (SCM x);\nSCM_API int scm_is_exact (SCM x);\n',
        ['def.c'] = '#include "api.h"\nSCM scm_nullstr;\nint hidden;\nSCM scm_exact_p (SCM x) { return x; }\nint scm_is_exact (SCM x) { return 1; }\n',
        ['use.c'] = '#include "api.h"\nstatic int f (SCM port, SCM pstate UNUSED_P) { return scm_is_exact (scm_nullstr) + hidden; }\n'
            .. 'static int g (SCM a UNUSED_P, SCM b) { scm_exact_p (b); return 0; }\n',
    })
    local d = ts.extract(root)
    vim.fn.delete(root, 'rf')
    local torn = {}
    for _, n in ipairs(d.nodes) do if n.torn then torn[#torn + 1] = n.id end end
    eq({}, torn)
    local to, uses = {}, {}
    for _, c in ipairs(d.calls) do if c.file == 'use.c' then to[c.callee] = c.to end end
    for _, e in ipairs(d.edges) do if e.kind == 'use' and e.from:find('use.c', 1, true) then uses[#uses + 1] = e.to end end
    eq('def.c::scm_is_exact@4', to.scm_is_exact)
    eq('def.c::scm_exact_p@3', to.scm_exact_p)
    -- (a header `static` is each including file's OWN copy: it never steps aside for def.c's `hidden`)
    eq({ 'def.c::var:scm_nullstr@1' }, uses, 'the header declaration steps aside for the one definition')
end)
