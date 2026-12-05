-- CART-1619 part 3: inside the Neovim runtime a call of a WHOLE module — `vim.iter(t)`, `vim.inspect(x)` — was marked
-- external. `vim.iter` is the module vim/iter.lua: the runtime's own `setmetatable(vim, { __index = … require('vim.' ..
-- key) … })` is a GLOBAL lazy namespace (module node `lazyg`), and calling the module runs the function its
-- `setmetatable(M, { __call = … })` installs (module node `mcall`). The lazy_global pass joins the two halves.
local ts = require 'cartograph.providers.treesitter'

local function extract(files)
    local root = vim.fn.tempname()
    for rel, text in pairs(files) do
        vim.fn.mkdir(vim.fn.fnamemodify(root .. '/' .. rel, ':h'), 'p')
        local fd = assert(io.open(root .. '/' .. rel, 'w')); fd:write(text); fd:close()
    end
    local d = ts.extract(root)
    vim.fn.delete(root, 'rf')
    local calls, mods = {}, {}
    for _, c in ipairs(d.calls) do calls[c.file .. ':' .. (c.full or c.callee)] = c end
    for _, n in ipairs(d.nodes) do if n.kind == 'module' then mods[n.id] = n end end
    return d, calls, mods
end

local INIT = table.concat({
    'vim._submodules = { iter = true, inspect = true }',
    'setmetatable(vim, {',
    '  __index = function(t, key)',
    "    if vim._submodules[key] then t[key] = require('vim.' .. key); return t[key] end",
    '  end,',
    '})', '' }, '\n')
local ITER = 'local M = {}\nfunction M.new(t) return t end\nreturn setmetatable(M, {\n  __call = function(_, ...) return M.new(...) end,\n})\n'
local INSPECT = 'local inspect = {}\nfunction inspect.inspect(x) return x end\n'
    .. 'setmetatable(inspect, {\n  __call = function(_, r) return inspect.inspect(r) end,\n})\nreturn inspect\n'
local USER = 'local function f(t)\n  return vim.iter(t), vim.inspect(t)\nend\nreturn f\n'

test('lazy_global: a whole module called through the runtime\'s global lazy namespace reaches its __call (CART-1619)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local d, calls, mods = extract({ ['vim/_init_packages.lua'] = INIT, ['vim/iter.lua'] = ITER,
        ['vim/inspect.lua'] = INSPECT, ['user.lua'] = USER })
    eq({ name = 'vim', prefix = 'vim.' }, mods['vim/_init_packages.lua'].lazyg, 'the global namespace is recorded')
    ok(mods['vim/iter.lua'].mcall, '`return setmetatable(M, { __call = … })` records the module\'s __call')
    ok(mods['vim/inspect.lua'].mcall, '`setmetatable(inspect, …)` then `return inspect` does too')
    local it, insp = calls['user.lua:vim.iter'], calls['user.lua:vim.inspect']
    ok(it.to and it.to:find('vim/iter.lua::__call@', 1, true), 'vim.iter(t) -> iter.lua\'s __call: ' .. tostring(it.to))
    ok(insp.to and insp.to:find('vim/inspect.lua::__call@', 1, true), 'vim.inspect(t) -> inspect.lua\'s __call: ' .. tostring(insp.to))
    eq(true, it.inferred, 'inferred: a metatable, read off the code')
    -- relink keeps the answer (module node fields persist; the pass runs there too)
    ts.relink(d)
    for _, c in ipairs(d.calls) do
        if c.file == 'user.lua' and c.full == 'vim.iter' then ok(c.to and c.to:find('__call', 1, true), 'after relink: ' .. tostring(c.to)) end
    end
end)

test('lazy_global: no global namespace, a LOCAL one, or a __call on a table the file does not return — nothing (CART-1619)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    -- (a plugin tree: nothing declares the namespace, so vim.iter stays what the profile says)
    local _, calls = extract({ ['vim/iter.lua'] = ITER, ['user.lua'] = USER })
    ok(not tostring(calls['user.lua:vim.iter'].to or ''):find('__call', 1, true), 'no namespace in the tree: unresolved here')
    -- a namespace bound by `local` is the file's own, not a global
    local _, _, mods = extract({ ['ns.lua'] = "local vim = {}\nsetmetatable(vim, { __index = function(t, key) return require('vim.' .. key) end })\nreturn vim\n" })
    eq(nil, mods['ns.lua'].lazyg, 'a local namespace is not global')
    -- a key the tree DEFINES directly never reaches __index: `vim.ver()` is not vim/ver.lua's __call (here it keeps what
    -- the earlier rungs made of it — outside the profile's own sources a `vim.` call is the stdlib's)
    local _, c3 = extract({ ['vim/_init_packages.lua'] = INIT,
        ['vim/ver.lua'] = 'local M = {}\nreturn setmetatable(M, { __call = function() return 1 end })\n',
        ['vim/editor.lua'] = 'function vim.ver() return 2 end\n',
        ['user.lua'] = 'local function g() return vim.ver() end\nreturn g\n' })
    ok(not tostring(c3['user.lua:vim.ver'].to or ''):find('__call', 1, true), 'not the lazy module: ' .. tostring(c3['user.lua:vim.ver'].to))
    -- a __call installed on some other table than the one returned is not the module's
    local _, _, m2 = extract({ ['o.lua'] = 'local M = {}\nlocal X = {}\nsetmetatable(X, { __call = function() end })\nreturn M\n' })
    eq(nil, m2['o.lua'].mcall, 'not the returned table: no mcall')
end)
