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

-- CART-2222: an initializer split across #if branches (`static char t[N] =` / `#if … { … };` / `#else { … };` / `#endif`)
-- leaves a dangling `=` and tears every def after it: 7kaa's OGAMEMP.cpp (196 defs) and OGAMSING.cpp (56).
local SPLIT_INIT = table.concat({
    'static char race_table[4] =   // translation table',
    '#if(MAX_RACE == 10)',
    '{',
    '    1, 2, 3, 4',
    '};',
    '#else',
    '{',
    '    4, 3, 2, 1',
    '};',
    '#endif',
    'class Game { public: int pick(int i); int other(); };',
    'int Game::pick(int i) { return race_table[i] + other(); }',
    'int Game::other() { return 0; }',
}, '\n') .. '\n'

test('c++: an initializer split across #if branches keeps its first branch; the defs after it are not torn (CART-2222)', function ()
    if not parser_available('cpp') then skip 'no cpp parser' end
    local function parse(s) return vim.treesitter.get_string_parser(s, 'cpp'):parse()[1]:root() end
    local root = parse(SPLIT_INIT)
    ok(root:has_error(), 'the fixture reproduces the dangling `=`')
    local fixed = ts.spec.cpp.src_repair(root, SPLIT_INIT)
    ok(fixed, 'the cpp spec hook repairs it')
    eq(#SPLIT_INIT, #fixed, 'length-preserving')
    ok(fixed:find('1, 2, 3, 4', 1, true) and not fixed:find('4, 3, 2, 1', 1, true) and not fixed:find('#', 1, true), fixed)
    ok(not parse(fixed):has_error(), fixed)
    -- through extraction: the defs after the table are call targets, not torn
    local dir = tree({ ['g.cpp'] = SPLIT_INIT })
    local d = ts.extract(dir)
    vim.fn.delete(dir, 'rf')
    local torn = {}
    for _, n in ipairs(d.nodes) do if n.torn then torn[#torn + 1] = n.id end end
    eq({}, torn)
    local to
    for _, c in ipairs(d.calls) do if c.callee == 'other' then to = c.to end end
    eq('g.cpp::Game::other@12', to)
end)

test('c++: the split-initializer repair leaves every other conditional group alone (CART-2222)', function ()
    if not parser_available('cpp') then skip 'no cpp parser' end
    local function repair(s)
        return tsutil.preproc_init_repair(vim.treesitter.get_string_parser(s, 'cpp'):parse()[1]:root(), s)
    end
    local broken = 'int broken( {\n'
    -- alternatives that are statements, not an initializer
    eq(nil, repair('int f() {\n#if A\n  return 1;\n#else\n  return 2;\n#endif\n}\n' .. broken))
    -- a comparison continued into the group is no initializer
    eq(nil, repair('int v = a ==\n#if A\n  1;\n#else\n  2;\n#endif\n' .. broken))
    -- braces inside strings do not make a branch unbalanced
    eq(nil, repair('int f() {\n#if A\n  puts("{");\n#else\n  puts("}");\n#endif\n}\n' .. broken))
    -- a directive line ending in `=` is not a declaration
    eq(nil, repair('#define EQ =\n#if A\n{ 1 };\n#else\n{ 2 };\n#endif\n' .. broken))
    -- no alternative: nothing to choose between
    eq(nil, repair('int t[] =\n#if A\n{ 1 };\n#endif\n' .. broken))
    -- a parse without an error is never touched
    eq(nil, repair('int f() {\n#if A\n  return 1;\n#else\n  return 2;\n#endif\n}\n'))
end)

test('c++: a statement head written once per configuration keeps its first branch (CART-2222)', function ()
    if not parser_available('cpp') then skip 'no cpp parser' end
    local function parse(s) return vim.treesitter.get_string_parser(s, 'cpp'):parse()[1]:root() end
    local function repair(s) return tsutil.preproc_init_repair(parse(s), s) end
    -- OUNITA.cpp's shape: the `if` head differs per configuration, one body follows the group
    local head = 'int f(int a, int b) {\n#ifdef DEBUG\n  if (a && b)\n#else\n  if (b)\n#endif\n  {\n    return 1;\n  }\n  return 0;\n}\n'
    ok(parse(head):has_error(), 'the fixture reproduces')
    local fixed = repair(head)
    ok(fixed and fixed:find('if (a && b)', 1, true) and not fixed:find('if (b)', 1, true) and not parse(fixed):has_error(), tostring(fixed))
    -- enet/multiplayer.cpp's shape: each branch opens the block the code after the group closes
    -- (each branch ends in `;` — complete as a statement — yet leaves its `{` open: only the brace count sees it)
    local brace = 'int g() {\n  int n = 0;\n#ifdef ANY\n  if (!open(0)) { n = 1;\n#else\n  if (!open(7)) { n = 2;\n#endif\n    n++;\n  }\n  return n;\n}\n'
    ok(parse(brace):has_error(), 'the fixture reproduces')
    local fixed2 = repair(brace)
    ok(fixed2 and fixed2:find('open(0)', 1, true) and not fixed2:find('open(7)', 1, true) and not parse(fixed2):has_error(), tostring(fixed2))
    eq(#brace, #fixed2, 'length-preserving')
end)

test('c++: a branch of multi-line #defines is complete — the repair leaves it (CART-2222)', function ()
    if not parser_available('cpp') then skip 'no cpp parser' end
    local function parse(s) return vim.treesitter.get_string_parser(s, 'cpp'):parse()[1]:root() end
    -- gettext-gnu.h's shape: each configuration defines the same macros, their bodies continued with `\`
    local macros = '#ifdef ENABLE_NLS\n# define tr(m) \\\n    real_tr (m)\n#else\n# define tr(m) \\\n    ((const char *) (m))\n#endif\nint broken( {\n'
    ok(parse(macros):has_error(), 'the file has an error (elsewhere)')
    eq(nil, tsutil.preproc_init_repair(parse(macros), macros))
end)
