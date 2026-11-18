-- CART-2146: a call through a local declared in a nested BLOCK — go's `if … { d := debounce.New(…); d(…) }`, a range
-- clause's `for _, handler := range xs { handler(e) }` — was neither linked nor refused: fn.locals (position-blind) holds
-- only the binders visible across the body, so the last-chance local-callee pass never saw it, and resolution stamped it
-- external no-def (a wrong fact) or noise/short (`d`, `pp`). hugo: 48 such silent-local gaps. The scope model saw the
-- binder at the call's own site (cb), and that is enough to refuse it fn-value.

local ts = require 'cartograph.providers.treesitter'

local SRC = table.concat({
    'package a',
    '',
    'var extractors []func(int) int',
    '',
    'func New(n int) func(f func()) { return func(f func()) { f() } }',
    '',
    'func load(x bool) {',
    '\tif x {',
    '\t\tdeb := New(5)',
    '\t\tdeb(func() {})',
    '\t\td := New(5)',
    '\t\td(func() {})',
    '\t}',
    '\tfor _, handler := range extractors {',
    '\t\thandler(1)',
    '\t}',
    '\tswitch x {',
    '\tcase true:',
    '\t\tcl := New(5)',
    '\t\tdefer cl(func() {})',
    '\t}',
    '\ttop := New(5)',
    '\ttop(func() {})',
    '\twork()',
    '}',
    '',
    'func work() {}' }, '\n') .. '\n'

local function rows(d)
    local out = {}
    for _, c in ipairs(d.calls) do
        if c.callee ~= 'New' and c.callee ~= 'f' then
            -- (a refusal AND a stale external stamp would be two dispositions: both are printed)
            local disp = c.to or (c.refused and ('refused:' .. c.refused.rule)) or 'SILENT'
            if c.ext then disp = disp .. '+ext:' .. tostring(c.ext.why) end
            out[#out + 1] = ('%d %s %s'):format(c.line, c.callee, disp)
        end
    end
    table.sort(out)
    return out
end
local WANT = {
    '11 d refused:fn-value',
    '14 handler refused:fn-value',
    '19 cl refused:fn-value',
    '22 top refused:fn-value',
    '23 work a.go::work@26',
    '9 deb refused:fn-value',
}

test('go: a call through a block-scoped or range-bound local is refused fn-value, never external (CART-2146)', function ()
    if not parser_available('go') then skip 'no go parser' end
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    local fd = assert(io.open(root .. '/a.go', 'w')); fd:write(SRC); fd:close()
    local d = ts.extract(root)
    eq(WANT, rows(d))
    -- relink runs the same pass over the call columns
    d.root = root
    for _, c in ipairs(d.calls) do
        if c.callee ~= 'New' then c.to, c.prov, c.refused, c.inferred, c.ext = nil, nil, nil, nil, nil end
    end
    local keep = {}
    for _, e in ipairs(d.edges) do if e.kind ~= 'ref' then keep[#keep + 1] = e end end
    d.edges = keep
    ts.relink(d)
    eq(WANT, rows(d), 'relink agrees')
    vim.fn.delete(root, 'rf')
end)

test('lua: a block-local callable is refused fn-value; a FILE-LEVEL alias (`local assert = assert`) keeps its own reading (CART-2146)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    local fd = assert(io.open(root .. '/m.lua', 'w'))
    fd:write(table.concat({
        'local setmetatable, assert = setmetatable, assert',
        'local function f(o)',
        '  assert(o)',
        '  if o then',
        '    local g = o.cb',
        '    g(1)',
        '  end',
        '  return setmetatable({}, {})',
        'end',
        'return f' }, '\n') .. '\n')
    fd:close()
    local got = {}
    for _, c in ipairs(ts.extract(root).calls) do got[c.callee] = c.refused and c.refused.rule or 'not refused' end
    eq('fn-value', got.g, 'the block local')
    -- (se's sha2.lua, bnw's `local unpack = unpack or table.unpack`: the stdlib disposition answers these, not a refusal)
    eq('not refused', got.assert)
    eq('not refused', got.setmetatable)
    vim.fn.delete(root, 'rf')
end)
