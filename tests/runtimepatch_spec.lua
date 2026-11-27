-- ★ A RUNTIME PATCH IS NOT A DEFINITION (CART-1888). Two shapes made a test's instrumentation THE definition product
-- calls joined into by name: (a) `local idx = getmetatable(node).__index; idx.named_child = function … end` patches a
-- foreign metatable (78 product `x:named_child(i)` calls joined tests/treewalk_spec.lua); (b) `pm.load = function … end`
-- replaces a member the required module holds as a VALUE (`M.load = memo { … }` mints no def, so the override check
-- did not know the module declared it — 25 calls), an override: kept as a node, out of the name indexes. (a) is a
-- WITNESS instead (rtpatch): it stays in the indexes so the name stays ambiguous — dropped, `it.id(k)` fell to the one
-- `id` left, approvals.lua's M.id — and a foreign call it alone would be picked for is refused (M._patch_gate).

local ts = require 'cartograph.providers.treesitter'

local function graph(files)
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    for rel, src in pairs(files) do
        vim.fn.mkdir(vim.fn.fnamemodify(root .. '/' .. rel, ':h'), 'p')
        local fd = assert(io.open(root .. '/' .. rel, 'w')); fd:write(src); fd:close()
    end
    local data = ts.extract(root)
    vim.fn.delete(root, 'rf')
    return data
end
local function to_of(data, file, callee)
    for _, c in ipairs(data.calls) do if c.file == file and c.callee == callee then return c.to end end
end
local function node(data, name) for _, n in ipairs(data.nodes) do if n.name == name then return n end end end

test('runtime patch: a def assigned into a foreign metatable is no target for a name join (CART-1888)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local data = graph({
        ['patch_spec.lua'] = 'local function f(root)\n  local idx = getmetatable(root).__index\n  local real = idx.walk_kids\n  idx.walk_kids = function (self, i) return real(self, i) end\nend\nlocal function g(root) return root:walk_kids(1) end\nreturn { f, g }\n',
        ['use.lua'] = 'local M = {}\nfunction M.go(pair)\n  return pair:walk_kids(0)\nend\nreturn M\n',
        -- (control: a table bound to an ordinary local is a real holder of the def)
        ['own.lua'] = 'local box = {}\nbox.hop_kids = function (self) return self end\nlocal function g(x) return x:hop_kids() end\nreturn g\n',
    })
    ok(node(data, 'idx.walk_kids').rtpatch, 'the patch is marked')
    eq(nil, to_of(data, 'use.lua', 'walk_kids'), 'no product call lands on the patch')
    -- (in its own file the patch has run: that call is the patch's)
    eq('patch_spec.lua::idx.walk_kids@3', to_of(data, 'patch_spec.lua', 'walk_kids'), 'the patch answers its own file')
    ok(not node(data, 'box.hop_kids').rtpatch, 'an ordinary table def is no patch')
    eq('own.lua::box.hop_kids@1', to_of(data, 'own.lua', 'hop_kids'))
end)

test('runtime patch: replacing a member the module holds as a VALUE is an override; adding a new one is not (CART-1888)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local data = graph({
        -- (`other.extra` is ANOTHER table's field: not a member of the module table, so pm.extra stays an extension)
        ['prof.lua'] = 'local M = {}\nlocal function memo(t) return t end\nM.load = memo({})\nlocal other = {}\nother.extra = 1\nreturn M\n',
        ['t_spec.lua'] = "local function with(fn)\n  local pm = require 'prof'\n  pm.load = function (n) return n end\n  pm.extra = function (n) return n end\n  fn()\nend\nreturn with\n",
        ['use.lua'] = "local pm = require 'prof'\nlocal function go()\n  return pm.load('x'), pm.extra('y')\nend\nreturn go\n",
    })
    ok(node(data, 'pm.load').override, 'pm.load replaces a member prof holds (a value): an override')
    ok(to_of(data, 'use.lua', 'load') ~= 't_spec.lua::pm.load@2', 'the product call does not land on the test patch')
    ok(not node(data, 'pm.extra').override, 'pm.extra adds a member prof never declared: an extension, not an override')
    local mod
    for _, n in ipairs(data.nodes) do if n.kind == 'module' and n.file == 'prof.lua' then mod = n end end
    eq({ 'load' }, mod and mod.mfld, 'the module node records the members its table holds')
end)

test('runtime patch: the patch stays a WITNESS — a name it shares with one real def stays ambiguous (CART-1888)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local data = graph({
        ['patch_spec.lua'] = 'local function f(root)\n  local idx = getmetatable(root).__index\n  idx.tag_of = function (self) return 1 end\nend\nreturn f\n',
        ['tok.lua'] = 'local M = {}\nfunction M.tag_of(t) return t end\nreturn M\n',
        -- (`it` is an interner: neither the patch nor tok.lua's M.tag_of is what it.tag_of names)
        ['use.lua'] = 'local function mk() return {} end\nlocal function go()\n  local it = mk()\n  return it.tag_of(1)\nend\nreturn go\n',
    })
    ok(node(data, 'idx.tag_of').rtpatch, 'the patch is marked')
    eq(nil, to_of(data, 'use.lua', 'tag_of'), 'the call is refused, not joined into tok.lua')
end)

test('runtime patch: a refresh (relink, the second copy of the resolver) refuses the patch as link did (CART-1888)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local store = require 'cartograph.store'
    local files = {
        ['patch_spec.lua'] = 'local function f(root)\n  local idx = getmetatable(root).__index\n  idx.walk_kids = function (self, i) return i end\nend\nreturn f\n',
        ['use.lua'] = 'local M = {}\nfunction M.go(pair)\n  return pair:walk_kids(0)\nend\nreturn M\n',
    }
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    for rel, src in pairs(files) do local fd = assert(io.open(root .. '/' .. rel, 'w')); fd:write(src); fd:close() end
    store.ingest(ts.extract(root))
    local function walk()
        local cv = require('cartograph.callview').of(store.data)
        for i = 1, cv.n do
            if cv.get(i, 'file') == 'use.lua' and cv.get(i, 'callee') == 'walk_kids' then
                local r = cv.get(i, 'refused')
                return { to = cv.get(i, 'to'), rule = type(r) == 'table' and r.rule or r }
            end
        end
    end
    local link = walk()
    eq({ rule = 'ambiguous' }, link, 'link: refused with the patch as witness')
    local fd = assert(io.open(root .. '/use.lua', 'w')); fd:write((files['use.lua']:gsub('return M', '-- edited\nreturn M'))); fd:close()
    assert(require('cartograph.refresh').files({ 'use.lua' }, { incremental = true }))
    local relink = walk()
    -- (and the FEDERATED relink, which resolves off build_symtab's light stubs: the stub carries the witness mark)
    local config = require 'cartograph.config'
    local was = config.federated_resolve
    config.federated_resolve = true
    local okr, err = pcall(require('cartograph.refresh').files, { 'use.lua' }, { incremental = true })
    config.federated_resolve = was
    assert(okr, err)
    local fed = walk()
    vim.fn.delete(root, 'rf')
    eq(link, relink, 'relink decides as link did')
    eq(link, fed, 'the federated relink decides as link did')
end)
