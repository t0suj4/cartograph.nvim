-- CART-2325: python had no binder typing, so `demo_pb2_grpc.add_RecommendationServiceServicer_to_server(service,
-- server)` could not say which class it registers (CART-2323). TYPING ONLY — module level still binds nothing
-- (CART-1597): an argument's `ty` comes from the enclosing function's binder, else from the module's own assignments.
-- `x = C()` types x where C is a class OF THIS MODULE; several assignments must agree; `None` is no evidence.

local ts = require 'cartograph.providers.treesitter'

local SRC = table.concat({
    'from lib import Imported, thing',
    'class Svc:',
    '    pass',
    'class Other:',
    '    pass',
    'def make():',
    '    return Svc()',
    'service = Svc()',                         -- module level
    'shadowed = Svc()',
    'imp = Imported()',                        -- not a class of this module
    'made = make()',                           -- a function call
    'thing = Svc()',                           -- imported AND assigned: two bindings, no flow order here — none
    'counter = Svc()',
    'counter += 1',                            -- augmented at module level: none
    'def run(cond):',
    '    s = None',
    '    if cond:',
    '        s = Svc()',                       -- None, then Svc: Svc
    '    t = Svc()',
    '    t = Other()',                         -- two classes: none
    '    u = Svc()',
    '    u += 1',                              -- augmented: none
    '    shadowed = 3',                        -- a function binder without a type hides the module one
    '    reg(service, s, t, u, shadowed, imp, made)',
    'reg(service, thing, counter)',
    '',
}, '\n')

test('pyargtype: an argument carries its binder\'s class — module level or in a function, None ignored, disagreement none (CART-2325)', function ()
    if not parser_available('python') then skip 'no python parser' end
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    local fd = assert(io.open(root .. '/m.py', 'w')); fd:write(SRC); fd:close()
    local data = ts.extract(root); data.root = root
    local cv, got = require('cartograph.callview').of(data), {}
    for i = 1, cv.n do
        if cv.get(i, 'callee') == 'reg' then
            local t = {}
            for j = 1, cv.argn(i) do t[j] = cv.aget(i, j, 'ty') or false end
            got[#got + 1] = t
        end
    end
    eq({ { 'Svc', 'Svc', false, false, false, false, false }, { 'Svc', false, false } }, got)
    vim.fn.delete(root, 'rf')
end)
