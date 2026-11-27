-- CART-2334: a DECLARED binding's key match outranks a name match — the edge is `xlang` (CART-0725). addref set the
-- flag only on an edge it CREATED, so a key match that joined an edge something else made first left it below the
-- rung the code proved: a pin (the pin loop runs first: the edge stayed `decl` only, and ladder filed it declared, not
-- proven), or the name join.

local ts = require 'cartograph.providers.treesitter'
local config = require 'cartograph.config'
local xl = require 'cartograph.xlang'

local B = { { export = { verb = 'reg', name = 1, fn = 2 }, import = { verb = 'send', name = 1 } } }

local function linked(src, pins, bindings)
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    local fd = assert(io.open(root .. '/a.lua', 'w')); fd:write(src); fd:close()
    local data = ts.extract(root)
    config.pins = pins
    local ok_, st = pcall(xl.link, data, bindings or B)
    config.pins = nil
    vim.fn.delete(root, 'rf')
    assert(ok_, st)
    local e
    for _, x in ipairs(data.edges) do
        if x.kind == 'ref' and x.from == 'a.lua::M.use@3' and tostring(x.to):match('::h@') then e = x end
    end
    return e, st, data
end

local SRC = "local function h(x) return x end\nreg('k', h)\nlocal M = {}\nfunction M.use()\n  return send('k')\nend\nreturn M\n"

test('xlang: a key match joining a PINNED edge makes it xlang; the pin still marks it declared (CART-2334)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local plain = linked(SRC)
    ok(plain and plain.xlang, 'control: the key match alone makes the edge xlang')
    local e, st = linked(SRC, { { file = 'a.lua', fn = 'M.use', callee = 'send', to = 'h' } })
    eq(1, st.pinned, 'the pin attached')
    ok(e, 'the edge exists')
    eq(true, e.decl, 'the pin is recorded')
    eq(true, e.xlang, 'and the key match the code proved is too: the rung is the highest flag set')
    eq(nil, e.declonly, 'the pin is not its only evidence')
    -- (and the ladder files the call where the code proved it: proven, not declared)
    local _, _, data = linked(SRC, { { file = 'a.lua', fn = 'M.use', callee = 'send', to = 'h' } })
    local store = require 'cartograph.store'
    store.ingest(data)
    local t = require('cartograph.ladder').tally(store, 'a.lua::M.use@3')
    eq(1, t.proven, 'the ladder: proven ' .. vim.inspect(t))
    eq(0, t.declared or 0, 'not declared')
end)

test('xlang: a DISCOVERED binding joining a pinned edge leaves it below xlang — its key match is a guess (CART-2334, CART-0725)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local D = { { export = B[1].export, import = B[1].import, discovered = true } }
    local e = linked(SRC, { { file = 'a.lua', fn = 'M.use', callee = 'send', to = 'h' } }, D)
    ok(e, 'the edge exists')
    eq(true, e.decl, 'the pin is recorded')
    eq(nil, e.xlang, 'a discovered key match never promotes an edge to xlang')
end)
