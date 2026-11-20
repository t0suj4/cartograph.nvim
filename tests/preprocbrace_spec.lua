-- CART-2220: a brace one preprocessor group opens and another closes is something tree-sitter cannot parse; the
-- function becomes one ERROR and every def after it in the file is torn, so no call reaches them. 7kaa's
-- OUNITAT.cpp (`#ifdef DEBUG` / `if (…) {` / `#endif` … `#ifdef DEBUG` / `}` / `#endif`) tore 31 defs that way.
local ts = require 'cartograph.providers.treesitter'
local tsutil = require 'cartograph.spec.tsutil'

local function tree(files)
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    for rel, text in pairs(files) do
        local fd = assert(io.open(root .. '/' .. rel, 'w')); fd:write(text); fd:close()
    end
    return root
end

local SPLIT = table.concat({
    'class Unit { public: float hit(float d); float dmg(); };',
    'float Unit::hit(float d)',
    '{',
    '#ifdef DEBUG',
    '    if (d > 0) {',
    '#endif',
    '        d = d * 2;',
    '#ifdef DEBUG',
    '    }',
    '#endif',
    '    return d;',
    '}',
    'float Unit::dmg() { return 1; }',
}, '\n') .. '\n'

-- (the cascade that tears a whole file needs tree-sitter's error recovery to run away, which a short fixture does not
-- reproduce: the 7kaa file is the measured witness. Here the extraction stays whole, and the C++ spec's src_repair
-- hook — what extraction iterates — is checked to apply the brace repair)
test('c++: the cpp spec\'s src_repair applies the brace repair, and extraction keeps every def (CART-2220)', function ()
    if not parser_available('cpp') then skip 'no cpp parser' end
    local root = tree({
        ['u.cpp'] = SPLIT,
        ['m.cpp'] = 'class Marine : public Unit { public: float dmg(); };\nfloat Marine::dmg() { return Unit::dmg() * 2; }\n',
    })
    local d = ts.extract(root)
    vim.fn.delete(root, 'rf')
    local sroot = vim.treesitter.get_string_parser(SPLIT, 'cpp'):parse()[1]:root()
    local fixed = ts.spec.cpp.src_repair(sroot, SPLIT)
    ok(fixed and not fixed:find('#ifdef', 1, true), 'the spec hook repairs the split brace: ' .. tostring(fixed))
    local torn = {}
    for _, n in ipairs(d.nodes) do if n.torn then torn[#torn + 1] = n.id end end
    eq({}, torn, 'no def is torn')
    local to
    for _, c in ipairs(d.calls) do if c.file == 'm.cpp' and c.callee == 'dmg' then to = c.to end end
    eq('u.cpp::Unit::dmg@12', to, 'the base call reaches Unit::dmg')
end)

test('c++: the repair blanks only the directives of an UNBALANCED simple group, length-preserving (CART-2220)', function ()
    if not parser_available('cpp') then skip 'no cpp parser' end
    local function repair(src)
        local root = vim.treesitter.get_string_parser(src, 'cpp'):parse()[1]:root()
        return tsutil.preproc_brace_repair(root, src)
    end
    local fixed = repair(SPLIT)
    ok(fixed, 'the split brace is repaired')
    eq(#SPLIT, #fixed, 'length-preserving')
    eq(select(2, SPLIT:gsub('\n', '')), select(2, fixed:gsub('\n', '')), 'line count kept')
    ok(not fixed:find('#ifdef', 1, true) and not fixed:find('#endif', 1, true), fixed)
    ok(fixed:find('if (d > 0) {', 1, true), 'the content stays')
    -- a balanced group, and a group with an #else, are left alone: nothing to repair here
    local balanced = 'int f() {\n#ifdef A\n  if (1) { g(); }\n#endif\n  return 0;\n}\nint broken( {\n'
    eq(nil, repair(balanced), 'a balanced group is not touched (the error elsewhere is not this repair\'s)')
    local alt = 'int f() {\n#ifdef A\n  if (1) {\n#else\n  if (2) {\n#endif\n  g();\n  }\n}\n'
    eq(nil, repair(alt), 'a group with an #else is alternatives: not touched')
    -- a brace inside a string or a comment is no brace
    eq(nil, repair('int f() {\n#ifdef A\n  printf("{"); /* { */ // {\n#endif\n  return 0;\n}\nint broken( {\n'))
    -- the C header idiom: `extern "C" {` and its `}` in two #ifdef __cplusplus groups — the grammar errors on it,
    -- and the repaired text is the C++ reading, a linkage block the parse now accepts
    local hdr = '#ifdef __cplusplus\nextern "C" {\n#endif\nint f(void);\n#ifdef __cplusplus\n}\n#endif\n'
    local fixed2 = repair(hdr)
    ok(fixed2, 'the extern "C" split is repaired')
    ok(not vim.treesitter.get_string_parser(fixed2, 'cpp'):parse()[1]:root():has_error(), fixed2)
    -- a group NESTED in another counts toward it: the outer group here balances (the inner one opens, the outer one
    -- closes), so only the inner group's directives go
    local nested = 'int f() {\n#ifdef A\n#ifdef B\n  if (1) {\n#endif\n  }\n#endif\n  return 0;\n}\n'
    local fixed3 = repair(nested)
    ok(fixed3 and not fixed3:find('#ifdef B', 1, true) and fixed3:find('#ifdef A', 1, true), tostring(fixed3))
    -- a parse without an error is never touched
    eq(nil, repair('int f() {\n#ifdef A\n  g();\n#endif\n  return 0;\n}\n'))
end)
