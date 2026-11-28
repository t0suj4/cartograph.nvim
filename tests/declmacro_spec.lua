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

-- ── CART-2360: asked on src_repair's OUTPUT BYTES. A keyword is never the macro (the grammar's own keyword set); a
-- qualified name or a keyword in the ERROR is the type, so the lead is the macro; a lead proven a decoration elsewhere
-- in the file is the macro; a class, `using` alias or template type parameter the file declares is a real type.
-- Fixtures cut from v8 src/objects.
-- (the extractor's fixpoint: 4 rounds of the spec's src_repair over its parse view)
local function repaired(text)
    local view = require('cartograph.parseview').view
    for _ = 1, 4 do
        local root = vim.treesitter.get_string_parser(view(text, 'cpp'), 'cpp'):parse()[1]:root()
        local f = ts.spec.cpp.src_repair(root, text)
        if not f then break end
        text = f
    end
    return text
end
local function has(out, s) return out:find(s, 1, true) ~= nil end

test('decl macro: the keyword set is the grammar\'s, per language (CART-2360)', function ()
    if not parser_available('cpp') then skip 'no cpp parser' end
    local k = tsutil.keywords('cpp')
    ok(k.friend and k.class and k.virtual and k.typedef and k['return'], 'cpp keywords')
    eq(nil, k.V8_INLINE, 'a macro is no keyword')
    if parser_available('c') then eq(nil, tsutil.keywords('c').friend, '`friend` is an ordinary name in C') end
end)

test('decl macro: `friend class X;` in a still-wrecked class body stays (CART-2360)', function ()
    if not parser_available('cpp') then skip 'no cpp parser' end
    -- (v8 ordered-hash-table.h: a macro before `template`, a shape no repair claims, leaves the body wrecked; the friend
    -- lines read as declarations whose TYPE is `friend` with `class` in an ERROR — two keywords, no macro)
    local out = repaired(table.concat({
        'V8_OBJECT template <class Derived>',
        'class SmallOrderedHashTableImpl : public SmallOrderedHashTable {',
        ' public:',
        '  static Handle<Derived> Allocate(Isolate* isolate, int capacity);',
        '',
        ' private:',
        '  friend class OrderedHashMapHandler;',
        '  friend class CodeStubAssembler;',
        '};', '' }, '\n'))
    ok(has(out, '  friend class OrderedHashMapHandler;') and has(out, '  friend class CodeStubAssembler;'), out)
end)

test('decl macro: a qualified type, or a keyword, in the ERROR makes the LEAD the macro (CART-2360)', function ()
    if not parser_available('cpp') then skip 'no cpp parser' end
    local out = repaired('V8_EXPORT_PRIVATE std::ostream& operator<<(std::ostream& os, int k);\n')
    ok(has(out, 'std::ostream& operator<<') and not has(out, 'V8_EXPORT_PRIVATE'), out)
    out = repaired('int f(int x) {\n  V8_INLINE_STATEMENT return g(x);\n}\n')
    ok(has(out, ' return g(x);') and not has(out, 'V8_INLINE_STATEMENT'), out)
end)

test('decl macro: a lead proven a decoration in the file, or a type the file declares, decides (CART-2360)', function ()
    if not parser_available('cpp') then skip 'no cpp parser' end
    -- (v8 smi.h: `Address` is declared in another header; `void` beside the same lead proves V8_EXPORT_PRIVATE a macro)
    local out = repaired(table.concat({
        'class Smi : public AllStatic {',
        ' public:',
        '  V8_EXPORT_PRIVATE static Address LexicographicCompare(Isolate* isolate, int x);',
        '  V8_EXPORT_PRIVATE static void SmiPrint(int smi);',
        '};', '' }, '\n'))
    ok(has(out, 'static Address LexicographicCompare') and not has(out, 'V8_EXPORT_PRIVATE'), out)
    -- (a template type parameter — v8 fixed-array.h — and a `using` alias — string-forwarding-table-inl.h — are types)
    out = repaired('template <class Derived>\nclass B {\n  V8_INLINE const Derived* d() const { return 0; }\n};\n')
    ok(has(out, 'const Derived* d()') and not has(out, 'V8_INLINE'), out)
    out = repaired(table.concat({
        'class BlockVector {',
        ' public:',
        '  using Block = int;',
        '  using Allocator = std::allocator<Block*>;',
        '  size_t size() const { return size_; }',
        '',
        ' private:',
        '  V8_NO_UNIQUE_ADDRESS Allocator allocator_;',
        '  size_t size_;',
        '};', '' }, '\n'))
    ok(has(out, 'Allocator allocator_;') and not has(out, 'V8_NO_UNIQUE_ADDRESS'), out)
end)
