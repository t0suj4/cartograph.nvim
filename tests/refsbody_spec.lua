-- CART-1154: refs.witness is a SHAPE (param count, each statement's def/use/dependency counts, callee names), so
-- `function M.dbl(x) return x * 2 end` and `function M.keep(x) return x + 1 end` share it. Rename succession asked for a
-- UNIQUE witness among what REMAINS in the file: once M.dbl left r.lua, M.keep was "unique" and a ref to M.dbl
-- resolved to it ("renamed? now 'M.keep'"). A ref now carries a BODY witness (its text, own name masked) and a successor
-- must match it; the shape keeps its other jobs.
local ts = require 'cartograph.providers.treesitter'
local store = require 'cartograph.store'
local refs = require 'cartograph.refs'

local root
local function write(files)
    root = root or vim.fn.tempname()
    vim.fn.mkdir(root, 'p')
    for _, f in ipairs(vim.fn.readdir(root)) do vim.fn.delete(root .. '/' .. f) end
    for name, src in pairs(files) do
        local fd = assert(io.open(root .. '/' .. name, 'w')); fd:write(src); fd:close()
    end
    store.ingest(ts.extract(root))
end
local function id_of(name)
    for _, n in ipairs(store.data.nodes) do if n.name == name then return n.id end end
end
local R = 'local M = {}\n%s\nfunction M.keep(x) return x + 1 end\nreturn M\n'
local DBL = 'function M.dbl(x) return x * 2 end'

test('refs.body: a rename keeps it, any other edit moves it (CART-1154)', function ()
    local b = refs.body('function M.dbl(x) return x * 2 end', 'M.dbl')
    eq(b, refs.body('function M.double(x)  return x * 2\nend', 'M.double'), 'renamed and re-spaced: the same body')
    eq(refs.body('local function f(n) return f(n - 1) end', 'f'), refs.body('local function g(n) return g(n - 1) end', 'g'),
        'a recursive call by its own name is the name, masked')
    eq(refs.body('function C:go(n) return self:go(n - 1) end', 'C:go'), refs.body('function C:run(n) return self:run(n - 1) end', 'C:run'),
        'and a method recursing through self by its LAST segment')
    ok(b ~= refs.body('function M.keep(x) return x + 1 end', 'M.keep'), 'the same shape, another body')
    ok(b ~= refs.body('function M.dbl(x) return x * 3 end', 'M.dbl'), 'a literal edit moves it')
    eq(nil, refs.body(nil, 'M.dbl')); eq(nil, refs.body('', 'M.dbl'))
end)

test('refs: a ref whose target LEFT the file is missing — never a same-shaped sibling (CART-1154)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    write({ ['r.lua'] = R:format(DBL) })
    local ref = store.ref_of(id_of('M.dbl'))
    ok(ref.body, 'a minted ref carries its body witness')
    eq(ref.witness, store.ref_of(id_of('M.keep')).witness, 'the fixture: M.dbl and M.keep share the SHAPE witness')
    write({ ['r.lua'] = R:format(''), ['s.lua'] = 'local M = {}\n' .. DBL .. '\nreturn M\n' })
    local id, why = store.resolve_ref(ref)
    eq(nil, id, 'resolved to ' .. tostring(id) .. ' (' .. tostring(why) .. ')')
    eq('missing', why)
end)

test('refs: a RENAME (same body) is still followed, with the note (CART-1154)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    write({ ['r.lua'] = R:format(DBL) })
    local ref = store.ref_of(id_of('M.dbl'))
    write({ ['r.lua'] = R:format('function M.double(x) return x * 2 end') })
    local id, note = store.resolve_ref(ref)
    eq(id_of('M.double'), id)
    eq("renamed? now 'M.double'", note)
end)

test('refs: a ref minted before the body witness keeps the shape-only rule (CART-1154)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    write({ ['r.lua'] = 'local M = {}\nfunction M.double(x) return x * 2 end\nreturn M\n' })
    local id = store.resolve_ref({ file = 'r.lua', kind = 'function', name = 'M.dbl',
        witness = store.ref_of(id_of('M.double')).witness })
    ok(id ~= nil, 'a persisted ref without `body` still finds a rename by its unique shape')
    vim.fn.delete(root, 'rf')
end)
