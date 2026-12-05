-- CART-2037: flowcheck's loadDyn demanded EVERY field of each object a dynamic key may index — the metatable slot META
-- among them — and failed `field*META(model)` on any dynamic read of an object with a metatable. The core's loadDyn
-- (Lua/Andersen.lean) reads only `DynField`s, which exclude META (`meta_not_dynCell`), the environment slot, the ghost
-- slots and the hidden named fields; the Lean checker closes the same dumps. flowcheck now reads what the core reads.
local ts = require 'cartograph.providers.treesitter'
local store = require 'cartograph.store'
local flowtype = require 'cartograph.flowtype'
local flowcheck = require 'cartograph.flowcheck'

local function dump(src)
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    local fd = assert(io.open(root .. '/m.lua', 'w')); fd:write(src); fd:close()
    store.ingest(ts.extract(root))
    local R = flowtype.solve(store, { open = false, dump = true })
    vim.fn.delete(root, 'rf')
    return vim.json.decode(R.dump)
end

local SRC = table.concat({
    'local A = {}', 'function A.m(self) return "A" end',
    'local o = setmetatable({ q = A }, { __index = A })',
    'local k = ("q"):lower()',
    'local v = o[k]', 'print(v)' }, '\n') .. '\n'

test('flowcheck: a dynamic read of an object with a metatable does not demand its metatable slot (CART-2037)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local D = dump(SRC)
    local has_dyn = false
    for _, F in ipairs(D.functions) do for _, ins in ipairs(F.body) do if ins[1] == 'loadDyn' then has_dyn = true end end end
    ok(has_dyn, 'the fixture holds a loadDyn')
    local c = flowcheck.check(D, 5)
    for k in pairs(c.counts) do ok(not k:find('META', 1, true), 'no META class: ' .. k .. ' — ' .. table.concat(c.fails, ' | ')) end
    eq(0, c.failed, 'the dump is closed: ' .. vim.inspect(c.counts))
end)

test('flowcheck: a dynamic read still catches a value missing from its destination (CART-2037)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local D = dump(SRC)
    local V = {}
    for i, e in ipairs(D.solution.v) do V[e[1]] = i end
    local dst
    for _, F in ipairs(D.functions) do
        for _, ins in ipairs(F.body) do
            if not dst and ins[1] == 'loadDyn' and V[ins[2]] and #D.solution.v[V[ins[2]]][2] > 0 then dst = ins[2] end
        end
    end
    ok(dst, 'a loadDyn whose destination holds something')
    D.solution.v[V[dst]][2] = {}
    local c = flowcheck.check(D)
    local named = false
    for k in pairs(c.counts) do if k:find('loadDyn:field', 1, true) then named = true end end
    ok(named, 'the dropped field value is named a loadDyn field failure: ' .. vim.inspect(c.counts))
end)
