-- CART-1897 (flowpath FLOW-0126): no verb listed the locals live at a file:line — node_at on a line inside flowtype's
-- 5,700-line build() answered build() itself, so a hook's getlocal list was awk and grep. scope_at answers from the
-- language's scope model: the binders visible at the line, nearest scope first, each with its declaration line, its
-- first assignment, and whether it is an upvalue there.

local ts = require 'cartograph.providers.treesitter'
local store = require 'cartograph.store'
local agent = require 'cartograph.agent'

local function w(path, text)
    vim.fn.mkdir(vim.fs.dirname(path), 'p')
    local fd = assert(io.open(path, 'w')); fd:write(text); fd:close()
end

local function ask(files, file, line)
    local root = vim.fn.tempname()
    for rel, text in pairs(files) do w(root .. '/' .. rel, text) end
    local d = ts.extract(root); d.root = root
    store.ingest(d)
    local a = agent.answer(store, 'scope_at', { file = file, line = line })
    vim.fn.delete(root, 'rf')
    return a
end

local function rows(a)
    local out = {}
    for _, r in ipairs(a.result or {}) do
        out[#out + 1] = ('%s %s %d %s%s%s'):format(r.name, r.kind, r.line, r.first_assignment == vim.NIL and '-' or tostring(r.first_assignment),
            r.upvalue and ' up' or '', r.shadowed and ' shadowed' or '')
    end
    return out
end

local LUA = table.concat({
    'local M = {}',                          -- 1
    'local cache',                           -- 2: no value
    'local function build(store, opts)',     -- 3
    '  local top',                           -- 4: no value
    '  top = {}',                            -- 5: its first write
    '  local M = store',                     -- 6: shadows the file's M
    '  local function inner(x)',             -- 7
    '    local y = x',                       -- 8
    '    return top, y, M',                  -- 9  <- the line asked
    '  end',
    '  local late = 2',                      -- 11: declared after the line
    '  return inner',
    'end',
    'cache = {}',                            -- 14
    'return M' }, '\n') .. '\n'

test('scope_at: the binders in scope at a line, nearest first — declaration, first assignment, upvalue, shadowed (CART-1897)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local a = ask({ ['m.lua'] = LUA }, 'm.lua', 9)
    eq({
        'y local 8 8',
        'x param 7 -',
        'top local 4 5 up',
        'M local 6 6 up',
        'inner local 7 7 up',
        'opts param 3 - up',
        'store param 3 - up',
        'M module 1 1 up shadowed',
        'cache module 2 14 up',
        'build module 3 3 up',
    }, rows(a))
    local kinds = {}
    for _, n in ipairs(a.notes or {}) do kinds[n.kind] = n end
    ok(kinds['redeclared-later'] and kinds['redeclared-later'].why:find('late (line 11)', 1, true), 'a binder declared after the line is named: ' .. vim.inspect(a.notes))
    ok(kinds['in-scope-not-liveness'], 'the altitude is stated')
end)

test('scope_at: javascript, from its own scope model (CART-1897)', function ()
    if not parser_available('javascript') then skip 'no javascript parser' end
    local a = ask({ ['m.js'] = 'const K = 1\nfunction f(a) {\n  const b = a\n  return () => {\n    return b + K\n  }\n}\nexport { f }\n' }, 'm.js', 5)
    local names = {}
    for _, r in ipairs(a.result or {}) do names[#names + 1] = r.name .. (r.upvalue and '^' or '') end
    -- (the arrow's enclosing function's local and parameter, and the module's const — all upvalues inside the arrow)
    eq({ 'b^', 'a^', 'K^' }, vim.list_slice(names, 1, 3))
end)

test('scope_at: no scope model, a line outside the file, an unknown file (CART-1897)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    if parser_available('bash') then
        local b = ask({ ['s.sh'] = 'x=1\necho "$x"\n' }, 's.sh', 2)
        eq({ 'frontier', 'no-scope-model' }, { b.absence, b.absence_why and b.absence_why.premise })
    end
    local o = ask({ ['m.lua'] = LUA }, 'm.lua', 99)
    eq({ 'frontier', 'out-of-range' }, { o.absence, o.absence_why and o.absence_why.premise })
    local u = ask({ ['m.lua'] = LUA }, 'nope.lua', 1)
    eq('unknown-file', u.refusal and u.refusal.rule)
end)

test('scope_at: a first assignment is a write to THAT binder — not to a same-named local of a nested scope (CART-1897)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local a = ask({ ['m.lua'] = table.concat({
        'local function f()',               -- 1
        '  local top',                      -- 2: no value
        '  local function g()',             -- 3
        '    local top',                    -- 4: another binder
        '    top = 1',                      -- 5: its write, not f's
        '  end',
        '  top = 2',                        -- 7: f's top, first written here
        '  return g, top',                  -- 8  <- the line asked
        'end', 'return f' }, '\n') .. '\n' }, 'm.lua', 8)
    local got
    for _, r in ipairs(a.result or {}) do if r.name == 'top' then got = r.first_assignment end end
    eq(7, got)
end)
