-- CART-0066: a call through a local that holds another function's VALUE (`local f = helper; f(1)`) had no edge —
-- refused fn-value, because only a local whose NAME matched a same-file function resolved. flow records a plain copy
-- (row.cp -> the coarse df's st.cp), and the resolver follows it under the guards resolver's M._copy_target names.
local ts = require 'cartograph.providers.treesitter'

local function extract(files)
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    for rel, text in pairs(files) do
        local fd = assert(io.open(root .. '/' .. rel, 'w')); fd:write(text); fd:close()
    end
    local d = ts.extract(root)
    vim.fn.delete(root, 'rf')
    local at = {}
    for _, c in ipairs(d.calls) do at[c.file .. ':' .. (c.line + 1) .. ':' .. c.callee] = c end
    return at, d
end

test('fncopy: a call through a plain-copy local resolves to the copied function, in five languages (CART-0066)', function ()
    for _, l in ipairs({ 'lua', 'javascript', 'python', 'go', 'c' }) do
        if not parser_available(l) then skip('no ' .. l .. ' parser') end
    end
    local at = extract({
        ['a.lua'] = table.concat({
            'local function helper(x) return x end',
            'local function run()',
            '  local f = helper',
            '  local g = f',
            '  return f(1) + g(2)',
            'end',
            'return run', '' }, '\n'),
        ['b.js'] = 'function helper(x) { return x; }\nfunction run() {\n  const f = helper;\n  return f(1);\n}\n',
        ['c.py'] = 'def helper(x):\n    return x\n\ndef run():\n    f = helper\n    return f(1)\n',
        ['d.go'] = 'package p\n\nfunc helper(x int) int { return x }\n\nfunc run() int {\n\tf := helper\n\treturn f(1)\n}\n',
        -- (a C function pointer: flow defines its name since CART-2375)
        ['e.c'] = 'static int helper(int x) { return x; }\nint run(void) {\n  int (*f)(int) = helper;\n  return f(1);\n}\n',
    })
    for _, k in ipairs({ 'a.lua:5:f', 'b.js:4:f', 'c.py:6:f', 'd.go:7:f', 'e.c:4:f' }) do
        local c = at[k]
        ok(c, 'a call at ' .. k)
        ok(c.to and c.to:find('::helper@', 1, true), k .. ' -> ' .. tostring(c.to) .. ' refused ' .. vim.inspect(c.refused))
        eq(true, c.inferred, k .. ': inferred, as the local-name resolution is')
    end
    -- (a copy of a copy: g = f = helper)
    ok(at['a.lua:5:g'].to and at['a.lua:5:g'].to:find('::helper@', 1, true), vim.inspect(at['a.lua:5:g']))
end)

test('fncopy: what is not a single plain copy stays refused fn-value (CART-0066)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local at = extract({ ['a.lua'] = table.concat({
        'local function helper(x) return x end',
        'local function other(x) return x end',
        'local function mk() return helper end',
        'local function two(c)',            -- 4: two values reach h
        '  local h = helper',
        '  if c then h = other end',
        '  return h(3)',
        'end',
        'local function called(x)',         -- 9: a call, not a copy
        '  local f = mk(x)',
        '  return f(1)',
        'end',
        'local function closure()',         -- 13: a nested function rewrites f
        '  local f = helper',
        '  local function set() f = other end',
        '  set()',
        '  return f(1)',
        'end',
        'local function param(helper)',     -- 19: the copied name is a PARAMETER that shadows the function
        '  local f = helper',
        '  return f(1)',
        'end',
        'local function early()',           -- 23: the call sits ABOVE the copy
        '  local r = f(0)',
        '  local f = helper',
        '  return r',
        'end',
        'local function anon()',            -- 28: an anonymous function VALUE rewrites f (the owner's df never sees it)
        '  local f = helper',
        '  local set = function() f = other end',
        '  set()',
        '  return f(1)',
        'end',
        'return { two = two, called = called, closure = closure, param = param, early = early, anon = anon }', '' }, '\n') })
    for _, k in ipairs({ 'a.lua:7:h', 'a.lua:11:f', 'a.lua:17:f', 'a.lua:21:f', 'a.lua:24:f', 'a.lua:32:f' }) do
        local c = at[k]
        ok(c, 'a call at ' .. k)
        eq(nil, c.to, k .. ' resolved to ' .. tostring(c.to))
        eq('fn-value', c.refused and c.refused.rule, k)
    end
end)

test('fncopy: flow marks a copy only where the whole statement is `D = U` (CART-0066)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local flow = require 'cartograph.flow'
    local function cp(s, d, u) return flow.copy_of(vim.treesitter.get_string_parser(s, 'lua'):parse()[1]:root():named_child(0), s, d, u) end
    eq('helper', cp('local f = helper', 'f', 'helper'))
    eq('helper', cp('f = helper', 'f', 'helper'))
    eq(nil, cp('local f = helper(1)', 'f', 'helper'))
    eq(nil, cp('local f = helper.x', 'f', 'helper'))
    eq(nil, cp('x.y = helper', 'x', 'helper'))
    eq(nil, cp('local f, g = helper, other', 'f', 'helper'))
    eq(nil, cp('local f = not helper', 'f', 'helper'))
end)

test('fncopy: the copy survives the df fold (CART-0066)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local _, d = extract({ ['a.lua'] = 'local function helper() end\nlocal function run()\n  local f = helper\n  return f()\nend\nreturn run\n' })
    local dfmod = require 'cartograph.df'
    local run
    for _, n in ipairs(d.nodes) do if n.name == 'run' then run = n end end
    eq('helper', dfmod.stmts(run)[1].cp, 'raw')
    dfmod.fold(d)
    ok(run._df, 'folded')
    eq('helper', dfmod.stmts(run)[1].cp, 'folded')
    eq(nil, dfmod.stmts(run)[2].cp)
end)

-- CART-2375: a C / C++ FUNCTION POINTER's name is a def. `int (*f)(int) = helper;` defined nothing — def position stopped
-- at the function_declarator — so `f` read as a free input of its function and a call through it never reached the
-- plain-copy resolution above.
test('flow: a function-pointer declarator defines its name; its parameters and a plain prototype define nothing (CART-2375)', function ()
    local flow = require 'cartograph.flow'
    local ts = require 'cartograph.providers.treesitter'
    local function rows(lang, body)
        if not parser_available(lang) then skip('no ' .. lang .. ' parser') end
        local src = 'void run(void) {\n' .. body .. '\n}\n'
        local fn = vim.treesitter.get_string_parser(src, lang):parse()[1]:root():named_child(0)
        local spec = ts.spec[lang]
        local fl = flow.build(fn, src, { pfield = spec.params_field, df_ids = spec.df_ids, regime = spec.regime })
        local out = {}
        for _, r in ipairs(fl.stmts) do out[#out + 1] = { def = r.def, use = r.use } end
        return out
    end
    local r = rows('c', '  int (*f)(int) = helper;')
    eq({ 'f' }, r[1].def, 'the pointer is defined')
    eq({ 'helper' }, r[1].use, 'the value is read, the pointer is not')
    -- (a NAMED parameter of the pointer's type, `int (*f)(int x)`, still reads `x` — as it did before, and as a local
    -- prototype's does: CART-2376; the def is right either way)
    eq({ 'f' }, rows('c', '  int (*f)(int x) = helper;')[1].def)
    eq({ 'fs' }, rows('c', '  int (*fs[4])(int);')[1].def, 'an array of function pointers')
    eq({}, rows('c', '  int g(int y);')[1].def, 'a local PROTOTYPE names a function, not a variable')
    eq({ 'r' }, rows('cpp', '  int (&r)(int) = helper;')[1].def, 'a C++ function reference')
end)

-- (the extractor's independent oracle df says the same, or dfparity reads the fix as a mismatch — CART-2375 mirrors
-- the declarator rule in collect_mentions' builder)
test('dfparity: the oracle df and flow agree on function-pointer declarators (CART-2375)', function ()
    if not (parser_available('c') and parser_available('cpp')) then skip 'no c / cpp parser' end
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    local files = {
        ['m.c'] = 'static int helper(int x) { return x; }\nint run(int a) {\n  int (*f)(int) = helper;\n  int (*fs[2])(int);\n  fs[0] = f;\n  return fs[0](a);\n}\n',
        ['n.cpp'] = 'static int helper(int x) { return x; }\nint run(int a) {\n  int (&r)(int) = helper;\n  int (*p)(int) = &helper;\n  return r(a) + p(a);\n}\n',
    }
    for rel, text in pairs(files) do local fd = assert(io.open(root .. '/' .. rel, 'w')); fd:write(text); fd:close() end
    local data = require('cartograph.providers.treesitter').extract(root, { legacy_df = true, cold = true })
    local r = dofile('tools/dfparity.lua').check(data)
    vim.fn.delete(root, 'rf')
    ok(r.nfn >= 2, 'the fixture functions were compared: ' .. tostring(r.nfn))
    eq({}, r.cats or {}, 'no divergence class')
end)
