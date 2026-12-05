-- CART-1115 (the user's ruling, 2026-12-05): a Lua module member assigned from a CALL — `M.load = validity.memo { … }` —
-- is an INSTANCE node of its own, with an `inst` link to the factory recording the arguments; behaviour comes from
-- specializing the factory's returned closure on demand, never at extraction. It had no def, so `pm.load(…)` and
-- `require('…profile').load(…)` reached nothing (39 call sites on lua/).
local ts = require 'cartograph.providers.treesitter'

local function extract(files)
    local root = vim.fn.tempname()
    for rel, text in pairs(files) do
        vim.fn.mkdir(vim.fn.fnamemodify(root .. '/' .. rel, ':h'), 'p')
        local fd = assert(io.open(root .. '/' .. rel, 'w')); fd:write(text); fd:close()
    end
    local d = ts.extract(root)
    vim.fn.delete(root, 'rf')
    local by, calls = {}, {}
    for _, n in ipairs(d.nodes) do by[n.id] = n end
    for _, c in ipairs(d.calls) do calls[c.file .. ':' .. (c.line + 1) .. ':' .. (c.full or c.callee)] = c end
    return d, by, calls
end

local FILES = {
    ['lua/pk/validity.lua'] = 'local M = {}\nfunction M.memo(spec) return function(x) return spec.compute(x) end end\nreturn M\n',
    ['lua/pk/profile/init.lua'] = "local validity = require 'pk.validity'\nlocal M = {}\n"
        .. "M.load = validity.memo { compute = function(x) return x end }\nfunction M.other() return M.load(1) end\nreturn M\n",
    ['lua/pk/ecosystem/init.lua'] = "local validity = require 'pk.validity'\nlocal M = {}\n"
        .. "M.load = validity.memo { compute = function(x) return x + 1 end }\nreturn M\n",
    ['lua/pk/user.lua'] = "local pm = require 'pk.profile'\nlocal eco = require 'pk.ecosystem'\n"
        .. "local function f() return pm.load('a'), eco.load('b') end\n"
        .. "local function g() return require('pk.profile').load('c') end\nreturn { f = f, g = g }\n",
}

test('lua: a module member assigned from a call is an instance node, and calls through the module reach it (CART-1115)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local d, by, calls = extract(FILES)
    local P, E = 'lua/pk/profile/init.lua::M.load@2', 'lua/pk/ecosystem/init.lua::M.load@2'
    eq(P, calls['lua/pk/user.lua:3:pm.load'].to, 'pm.load -> profile\'s instance')
    eq(E, calls['lua/pk/user.lua:3:eco.load'].to, 'eco.load -> ecosystem\'s: two instances of one factory stay distinct')
    eq(P, calls["lua/pk/user.lua:4:require('pk.profile').load"].to, 'an inline require reaches it too')
    eq(P, calls['lua/pk/profile/init.lua:4:M.load'].to, 'and its own module\'s `M.load(…)` (the exact index)')
    local n = by[P]
    eq('function', n.kind); eq(nil, n.decl, 'the definition itself, not a declaration of one elsewhere')
    eq(nil, n.df, 'no body, no dataflow: behaviour is not decided at extraction')
    eq('validity.memo', n.inst.callee)
    eq(1, #n.inst.args, 'the one argument, the table constructor, by span')
    -- the `inst` link: instance -> the factory's def, carrying the call and the argument spans
    local link
    for _, e in ipairs(d.edges) do if e.kind == 'inst' and e.from == P then link = e end end
    ok(link, 'an inst edge from the instance')
    eq('lua/pk/validity.lua::M.memo@1', link.to)
    eq(n.inst.args, link.args)
    -- the factory call stays the module's (the member IS its result; it does not call the factory each run)
    ok(not tostring(calls['lua/pk/profile/init.lua:3:validity.memo'].fn or ''):find('M.load', 1, true),
        'the validity.memo call is not owned by the instance: ' .. tostring(calls['lua/pk/profile/init.lua:3:validity.memo'].fn))
    local v = require('cartograph.validate').check(d)
    ok(v.ok, 'the graph validates: ' .. vim.inspect(v.problems or v):sub(1, 300))
end)

test('lua: relink keeps the instance answers and exactly one inst edge per instance (CART-1115)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local d = extract(FILES)
    ts.relink(d)
    ts.relink(d)
    local links, to = 0, nil
    for _, e in ipairs(d.edges) do if e.kind == 'inst' and e.from == 'lua/pk/profile/init.lua::M.load@2' then links = links + 1 end end
    for _, c in ipairs(d.calls) do if c.file == 'lua/pk/user.lua' and c.full == 'pm.load' then to = c.to end end
    eq(1, links, 'one edge after two relinks')
    eq('lua/pk/profile/init.lua::M.load@2', to)
end)

test('lua: only a single module-member assignment whose value is a call is an instance (CART-1115)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local _, by = extract({ ['lua/q.lua'] = table.concat({
        'local h = require "h"',
        'local M = {}',
        'M.alias = h.thing',             -- a field read, not a call
        'local mine = h.make { 1 }',     -- not a member of the module table
        'M.a, M.b = h.f(), h.g()',       -- two targets
        'local T = {}',
        'T.x = h.make { 2 }',            -- another table, not the module table
        'return M', '' }, '\n') })
    for id, n in pairs(by) do ok(not n.inst, 'no instance: ' .. id) end
end)

-- CART-2381: the instance node's root key (drk) was read off the PREVIOUS file's scope model — `_mint_instances` ran
-- before this tree's model was built — so `M.load` read as a GLOBAL root ('g'), and the module's own `M.load(…)`, whose
-- receiver key is the local `M`, was marked inferred ("another binding of the root"). It shows in a module with no
-- function def before the instance (a def builds the model first): here, one that only instantiates and warms it.
test('lua: an instance node\'s root key is its module table\'s local, and the module\'s own call is not inferred (CART-2381)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local _, by, calls = extract({ ['lua/pk/validity.lua'] = FILES['lua/pk/validity.lua'],
        ['lua/pk/zprofile.lua'] = "local validity = require 'pk.validity'\nlocal M = {}\n"
            .. 'M.load = validity.memo { compute = 1 }\nlocal warm = M.load(1)\nreturn M\n' })
    local n = by['lua/pk/zprofile.lua::M.load@2']
    ok(n.drk and n.drk ~= 'g', 'the root key is a local binder, not a global: ' .. tostring(n.drk))
    local own = calls['lua/pk/zprofile.lua:4:M.load']
    eq(n.drk, own.crk, 'the call\'s receiver root is the same binding')
    eq(nil, own.inferred, 'so the module\'s own call is not marked inferred')
end)
