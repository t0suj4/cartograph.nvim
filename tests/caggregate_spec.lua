-- CART-0443: C's half of CART-0439. A macro between `struct` / `union` / `enum` and the name (`struct __ec_align4
-- ec_param { … };`, linux's cros_ec_commands.h; `struct DECLSPEC_ALIGN(8) block { … };`, wine) reads as a FUNCTION
-- DEFINITION whose body is the aggregate's fields, so the aggregate was never minted. c.lua's src_repair blanks the
-- macro (and a function-like macro's argument list), length-preserving.
local ts = require 'cartograph.providers.treesitter'

local function parse(s) return vim.treesitter.get_string_parser(s, 'c'):parse()[1]:root() end
local function extract(files)
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    for rel, text in pairs(files) do
        local fd = assert(io.open(root .. '/' .. rel, 'w')); fd:write(text); fd:close()
    end
    local d = ts.extract(root)
    vim.fn.delete(root, 'rf')
    local by = {}
    for _, n in ipairs(d.nodes) do if n.kind ~= 'module' and n.kind ~= 'region' then by[n.name] = n end end
    return by, d
end

local HDR = table.concat({
    'struct FOO_API S { int a; int b; };',
    'union BAR_API U { int a; float b; };',
    'struct DECLSPEC_ALIGN(8) B { int c; };',
    'struct P { int a; };',
    'static struct S *f(void) { return 0; }',
    'enum E',
    'g(int a) { return a; }',
    'int after(struct S *s) { return s->a; }',
}, '\n') .. '\n'

test('c: an aggregate whose head holds a macro is minted like a plain one (CART-0443)', function ()
    if not parser_available('c') then skip 'no c parser' end
    -- (a .c file beside the header: extraction reads `.h` as C only when the tree holds no C++ source)
    local by = extract({ ['x.h'] = HDR, ['y.c'] = 'int main(void) { return after(0); }\n' })
    eq('var', by.P and by.P.kind, 'the plain struct: the kind a repaired one must match')
    eq('var', by.S and by.S.kind, 'struct FOO_API S: the macro made it a function definition and nothing was minted')
    eq('var', by.U and by.U.kind, 'union BAR_API U')
    eq('var', by.B and by.B.kind, 'struct DECLSPEC_ALIGN(8) B: the function-like form')
    -- (the legitimate struct-returning definitions stay functions)
    eq('function', by.f and by.f.kind); eq('function', by.g and by.g.kind); eq('function', by.after and by.after.kind)
end)

test('c: the repair blanks exactly the macro, keeps length and lines, and leaves valid C alone (CART-0443)', function ()
    if not parser_available('c') then skip 'no c parser' end
    local rep = ts.spec.c.src_repair
    local a = 'struct FOO_API S { int a; };\n'
    eq('struct         S { int a; };\n', rep(parse(a), a))
    -- (a function-like macro: its argument list goes too, across a line break, which stays)
    local b = 'struct M(8,\n  16) T { int a; };\n'
    local fb = rep(parse(b), b)
    eq('struct     \n      T { int a; };\n', fb)
    eq(false, parse(fb):has_error(), fb)
    -- (an identifier argument: wine's `DECLSPEC_ALIGN(BLOCK_ALIGN)`, whose declarator held no error node in heap.c)
    local i = 'struct M(N) T { int a; };\n'
    eq('struct      T { int a; };\n', rep(parse(i), i))
    -- (inside a function body, where the parse already failed)
    local c = 'void h(void) {\n  struct DECLSPEC_ALIGN(8) w { int a; } x;\n  x.a = 1;\n}\n'
    local fc = rep(parse(c), c)
    ok(fc and not fc:find('DECLSPEC_ALIGN', 1, true), tostring(fc))
    eq(#c, #fc)
    -- (valid C with the same leading tokens: nothing to repair)
    local v = 'static struct S *f(void) { return 0; }\nenum E\ng(int a) { return a; }\nstruct P { int a; } p;\n'
        .. 'struct S (k)(void) { struct S s; return s; }\n'
    eq(nil, rep(parse(v), v))
    -- (a DECORATED return type reaches the function-like branch too — blanking `M(8)` would leave `struct *f`)
    for _, w in ipairs({ 'struct M(8) *f(void) { return 0; }\n', 'struct M(8) f(void) { struct S s; return s; }\n' }) do
        eq(nil, rep(parse(w), w), w)
    end
end)
