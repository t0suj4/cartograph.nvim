-- CART-2144: the mention walk linked a function reference only through L.fn_unique — a CORPUS-unique name — so a name
-- several files define (7kaa's three `static void disp_virtual_button`, each file passing its own as a callback) reached
-- nothing, though C / C++ linkage and lua's locals make the same-file def the answer. A name with no corpus-unique def
-- now takes the mentioning file's one PLAIN def of it (L.fn_infile), and only where nothing else binds it at the site:
-- not a table key (CART-2164's non-read mark, now for functions too), not an inner local or parameter (inbset), not a
-- scope path, not a file-level binder of the name declared elsewhere (the binder row), and a function's own clause head
-- at column 0 (haskell) is no reference.

local ts = require 'cartograph.providers.treesitter'

local function extract(files)
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    for rel, text in pairs(files) do local fd = assert(io.open(root .. '/' .. rel, 'w')); fd:write(text); fd:close() end
    local d = ts.extract(root)
    vim.fn.delete(root, 'rf')
    return d
end
-- target id -> sorted 'from@line' of its ref / reg sites
local function sites(d, pat)
    local out = {}
    for _, e in ipairs(d.edges) do
        if (e.kind == 'ref' or e.kind == 'reg') and e.to:match(pat) then
            for _, a in ipairs(e.at) do out[#out + 1] = e.from .. '>' .. e.to .. '@' .. ((a.start and a.start.line) or require('cartograph.at').sl(a)) end
        end
    end
    table.sort(out)
    return out
end

test('mention: a function pointer initialised with the file\'s own static of a name other files define too (CART-2144)', function ()
    if not parser_available('cpp') then skip 'no cpp parser' end
    -- (no call names it: `void (*h)(int) = disp;` — only the mention walk links it, and only a corpus-unique name did)
    local function src(n) return table.concat({
        'static void disp(int x) { (void)x; }',
        'void ' .. n .. '_main(void) {',
        '    void (*h)(int) = disp;',
        '    h(1);',
        '}' }, '\n') .. '\n' end
    local d = extract({ ['a.cpp'] = src('a'), ['b.cpp'] = src('b') })
    -- (line 3 too since CART-2375: `h` is now DEFINED by its declarator, so the call `h(1)` follows the plain copy to
    -- the same static — CART-0066 — and the call's site joins the mention's; still each file's own)
    eq({ 'a.cpp::a_main@1>a.cpp::disp@0@2', 'a.cpp::a_main@1>a.cpp::disp@0@3',
         'b.cpp::b_main@1>b.cpp::disp@0@2', 'b.cpp::b_main@1>b.cpp::disp@0@3' }, sites(d, '::disp@'),
        'each file\'s main reaches its own static, never the other file\'s')
end)

test('mention: the same-file fallback stops at a key, a field function, an inner binding and a binder declared elsewhere (CART-2144)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local A = table.concat({
        'local tally = {}',                                   -- 0: a TABLE named tally, file level
        'local function use() return tally end',             -- 1: names the table — the function below is declared later
        'local function tally() return 0 end',               -- 2
        'local function value() return 1 end',               -- 3
        'local function cb() return 2 end',                  -- 4
        'local function run(f) return f() end',
        'local function p() return run(cb) end',             -- 6: the file's cb
        'local function q(cb) return run(cb) end',           -- 7: a parameter cb
        'local function r() return { value = 1 } end',       -- 8: a KEY, no binding of value here
        'local function s() return { k = value } end',       -- 9: a value use of the function
        'local function z() do local cb = 5; return run(cb) end end', -- 10: a BLOCK local cb
        'local IDENTITY = { text = function () return 3 end }', -- 11: a FIELD function named text
        'local function t() return text end',                -- 12: a global `text`, not the field function
        'local label = "x"',                                  -- 13: a file-level local named like a field function
        'local K = { label = function () return 4 end }',    -- 14
        'local function w() return label end',               -- 15: the local, not K's field function
        'run(function ()',                                    -- 16: an anonymous callback, as a test file's test(…, function ())
        '    local cb = {}',                                  -- 17: its own local cb
        '    for i = 1, 3 do cb[#cb + 1] = i end',
        '    table.sort(cb)',
        'end)',
        'return { use, p, q, r, s, t, z, w, tally, IDENTITY, K }' }, '\n') .. '\n'
    local B = 'local function cb() return 9 end\nlocal function value() return 8 end\n'
        .. 'local function tally() return 7 end\nlocal function text() return 6 end\nlocal function label() return 5 end\n'
        .. 'return { cb, value, tally, text, label }\n'
    local d = extract({ ['a.lua'] = A, ['b.lua'] = B })
    eq({ 'a.lua::p@6>a.lua::cb@4@6' }, sites(d, 'a.lua::cb@'), 'cb: the file\'s own, never through a parameter, a block local or an anonymous function\'s local of the name')
    eq({ 'a.lua::s@9>a.lua::value@3@9' }, sites(d, 'a.lua::value@'), 'value: the value use only, not the key')
    for _, x in ipairs(sites(d, 'a.lua::tally@')) do ok(not x:match('use@1'), 'the table mention before the function: ' .. x) end
    eq({}, sites(d, 'a.lua::text@'), 'a field function is no bare name')
    eq({}, sites(d, 'a.lua::label@'), 'nor where a file-level local of its name binds the mention')
end)

test('mention: a haskell function\'s further clause head is no reference to itself (CART-2144)', function ()
    if not parser_available('haskell') then skip 'no haskell parser' end
    -- (one file: a corpus-unique name, which the walk always linked — its clause head too)
    local d = extract({ ['U.hs'] = 'module U where\n\ndouble :: Int -> Int\ndouble 0 = 0\ndouble x = x * 2\n' })
    for _, x in ipairs(sites(d, 'U.hs::double@')) do
        ok(not x:match('^U%.hs::double'), 'no self link from a further clause: ' .. x)
    end
end)

test('mention: an anonymous callback\'s local that shadows the file\'s function of its name is that local (CART-2144)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    -- (the shape of a test file: `test(…, function () local paths = {} … end)` beside a file-level `local function paths`)
    local d = extract({
        ['a.lua'] = 'local function paths(r) return r end\ntest("x", function ()\n    local paths = {}\n    table.sort(paths)\nend)\nreturn paths\n',
        ['b.lua'] = 'local function paths() return 1 end\nreturn paths\n' })
    for _, x in ipairs(sites(d, 'a.lua::paths@')) do ok(not x:match('test#cb'), 'the callback\'s local is no reference to paths: ' .. x) end
end)

test('mention: a file-level local is not a same-named function declared inside a block further down (CART-2144)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    -- (tools/algebradrive.lua: `local tally, order = {}, {}` at file level, `local function tally` inside a block at 950)
    local d = extract({
        ['a.lua'] = 'local tally = {}\nlocal function bump(k) tally[k] = (tally[k] or 0) + 1 end\n'
            .. 'if true then\n    local function tally(xs) return #xs end\n    print(tally({}))\nend\nreturn bump\n',
        ['b.lua'] = 'local function tally() return 1 end\nreturn tally\n' })
    for _, x in ipairs(sites(d, 'a.lua::tally@')) do ok(not x:match('bump'), 'the table, not the block\'s function: ' .. x) end
end)

test('mention: a haskell type signature declares its function — no registration of it (CART-2170)', function ()
    if not parser_available('haskell') then skip 'no haskell parser' end
    local d = extract({ ['U.hs'] = 'module U where\n\ndouble :: Int -> Int\ndouble 0 = 0\ndouble x = x * 2\n'
        .. '\nquad :: Int\n     -> Int\nquad x = double (double x)\n' })
    eq({ 'U.hs::quad@8>U.hs::double@3@8', 'U.hs::quad@8>U.hs::double@3@8' }, sites(d, 'U.hs::double@'),
        'quad\'s two calls only — no registration from the module at the signature')
    eq({}, sites(d, 'U.hs::quad@'), 'nor from a signature that spans lines')
end)

test('haskell: a function\'s visibility is its module header\'s export list (CART-2170)', function ()
    if not parser_available('haskell') then skip 'no haskell parser' end
    local d = extract({
        ['A.hs'] = 'module A where\n\nf :: Int -> Int\nf x = x\n',                          -- no list: everything
        ['B.hs'] = 'module B (g) where\n\ng :: Int\ng = 1\n\nh :: Int\nh = 2\n',          -- listed / not listed
        ['C.hs'] = 'f2 :: Int\nf2 = 3\n\nmain :: IO ()\nmain = print f2\n',              -- no header: Main (main)
        ['D.hs'] = 'module D (K(..)) where\n\nclass K a where\n  kk :: a -> a\n  kk = id\n', -- a class method: dispatched
        ['E.hs'] = 'module E (module E) where\n\ne :: Int\ne = 4\n' })                     -- the module itself
    local got = {}
    for _, n in ipairs(d.nodes) do if n.kind == 'function' then got[n.name] = n.exported end end
    eq({ f = true, g = true, h = false, f2 = false, main = true, kk = true, e = true }, got)
end)

test('mention: a haskell module-qualified name is the module\'s, not this file\'s def of its name (CART-2265)', function ()
    if not parser_available('haskell') then skip 'no haskell parser' end
    -- (toList is defined in two files, so only the same-file fallback could reach N.hs's own; ghc base's NonEmpty.hs
    -- `lift f = fromList . f . Foldable.toList` had linked to its own toList, Javascript.hs's I.getCPUTime to itself)
    local d = extract({
        ['F.hs'] = 'module F where\n\ntoList :: [a] -> [a]\ntoList x = x\n',
        ['N.hs'] = 'module N where\n\nimport qualified F as Foldable\n\ntoList :: [a] -> [a]\ntoList x = x\n'
            .. '\nlift :: ([a] -> [a]) -> [a] -> [a]\nlift f = id . f . Foldable.toList\n'
            .. '\nown :: [a] -> [a]\nown = id . toList\n' })
    eq({ 'N.hs::own@11>N.hs::toList@5@11' }, sites(d, 'N.hs::toList@'),
        'the bare toList reaches this file\'s def; Foldable.toList in lift does not')
end)

test('mention: the haskell qualified-name bar is the same-file fallback\'s only — the corpus-unique index still answers (CART-2265)', function ()
    if not parser_available('haskell') then skip 'no haskell parser' end
    -- (ghc base's Data/List.hs `NubOrdSet.member` reaches NubOrdSet.hs's member, the one def of the name; a qualified name
    -- as a MEMBER, not a scope path, had barred that too: 36 refs on ghc base)
    local d = extract({
        ['S.hs'] = 'module S where\n\nmember :: Int -> [Int] -> Bool\nmember x xs = elem x xs\n',
        ['L.hs'] = 'module L where\n\nimport qualified S as Set\n\nhas :: Int -> [Int] -> Bool\nhas = Set.member\n' })
    eq({ 'L.hs::has@5>S.hs::member@3@5' }, sites(d, 'S.hs::member@'), 'Set.member reaches S.hs\'s member')
end)
