-- CART-2225: a decoration macro between a declaration's type and its name (`void IMGcall IMGbar(…);`, IMGcall #defined
-- in another header as a calling convention, an attribute or nothing) puts an ERROR in the declaration's HEAD, and the
-- def is torn: 45 in 7kaa's IMGFUN.h, its generic implementations too.
local ts = require 'cartograph.providers.treesitter'
local tsutil = require 'cartograph.spec.tsutil'

local function tree(files)
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    for rel, text in pairs(files) do
        local fd = assert(io.open(root .. '/' .. rel, 'w')); fd:write(text); fd:close()
    end
    return root
end
local function parse(s) return vim.treesitter.get_string_parser(s, 'cpp'):parse()[1]:root() end

test('c++: a decoration macro in a declaration\'s head no longer tears it — its definition is a call target (CART-2225)', function ()
    if not parser_available('cpp') then skip 'no cpp parser' end
    local hdr = 'extern "C" {\n\tvoid IMGcall IMGbar(char*, int pitch, int);\n\tint IMGcall IMGread(char*);\n}\n'
    local impl = '#include "img.hpp"\nvoid IMGcall IMGbar(char *buf, int pitch, int x)\n{\n\tbuf[0] = 0;\n}\n'
    local use = '#include "img.hpp"\nint draw(char *b) { IMGbar(b, 1, 2); return IMGread(b); }\n'
    local fixed = tsutil.decl_macro_repair(parse(hdr), hdr)
    ok(fixed and not fixed:find('IMGcall', 1, true) and not parse(fixed):has_error(), tostring(fixed))
    eq(#hdr, #fixed, 'length-preserving')
    ok(ts.spec.cpp.src_repair(parse(hdr), hdr), 'the cpp spec hook applies it')
    local root = tree({ ['img.hpp'] = hdr, ['i_bar.cpp'] = impl, ['use.cpp'] = use })
    local d = ts.extract(root)
    vim.fn.delete(root, 'rf')
    local torn = {}
    for _, n in ipairs(d.nodes) do if n.torn then torn[#torn + 1] = n.id end end
    eq({}, torn)
    local to = {}
    for _, c in ipairs(d.calls) do if c.file == 'use.cpp' then to[c.callee] = c.to end end
    eq('i_bar.cpp::IMGbar@1', to.IMGbar)
end)

test('c++: the decoration repair touches only a lone ordinary identifier before a declarator (CART-2225)', function ()
    if not parser_available('cpp') then skip 'no cpp parser' end
    local function repair(s) return tsutil.decl_macro_repair(parse(s), s) end
    -- a decorated VARIABLE is the same shape, and the same repair
    local var = 'static int DECOR value = 3;\n'
    local fv = repair(var)
    ok(fv and not fv:find('DECOR', 1, true) and not parse(fv):has_error(), tostring(fv))
    -- `int DECOR value;`: tree-sitter takes DECOR as the declarator and the NAME lands in an ERROR after it — no
    -- decoration before a declarator, nothing to blank
    eq(nil, repair('int DECOR value;\nint broken( {\n'))
    -- a KEYWORD in the ERROR is never blanked: in `DECOR void f(int);` the misread type is DECOR — a LEADING macro,
    -- and that is what goes (CART-2226)
    local lead = repair('DECOR void f(int);\nint broken( {\n')
    ok(lead and lead:find('void f(int);', 1, true) and not lead:find('DECOR', 1, true), tostring(lead))
    -- guile's `SCM_API SCM f (SCM x);`: SCM is a type the file uses (a parameter's), SCM_API is not — the leading
    -- macro goes, never the real return type (CART-2226)
    local scm = repair('SCM_API SCM scm_exact_p (SCM x);\nint broken( {\n')
    ok(scm and scm:find('SCM scm_exact_p (SCM x);', 1, true) and not scm:find('SCM_API', 1, true), tostring(scm))
    -- both names types of the file: no evidence the leading one is a macro — the ERROR's token goes, as before
    local both = repair('typedef int A;\ntypedef int B;\nA B f(A x, B y);\nint broken( {\n')
    ok(both and both:find('A   f(A x', 1, true), tostring(both))
    local scmi = repair('SCM_API int scm_is_exact (SCM x);\nint broken( {\n')
    ok(scmi and scmi:find('int scm_is_exact', 1, true) and not scmi:find('SCM_API', 1, true), tostring(scmi))
    -- two tokens in the ERROR: not a lone decoration
    eq(nil, repair('void A B C f(int);\nint broken( {\n'))
    -- a lone NON-identifier in the ERROR is no macro
    eq(nil, repair('void 3 f(int);\nint broken( {\n'))
    -- a clean parse is never touched
    eq(nil, repair('void f(int);\n'))
end)
