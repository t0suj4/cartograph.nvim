-- CART-1116: a lua MEMBER name minted a `use` edge to any var of its spelling — `Log.debug_log(…)` and
-- `storage.named_collision_masks.space_collision_layer = …` in Space Exploration's control.lua reached data.lua's globals
-- `debug_log` / `space_collision_layer` (5,553 member-read use edges into another lua file on this tree, 632 on SE, by
-- the use-without-require classifier). Lua's variables are bare names: a member is a table field, never a variable —
-- except through the global table, `_G.x`. The lua spec says so (member_reads_no_var).
local ts = require 'cartograph.providers.treesitter'

local function uses(files)
    local root = vim.fn.tempname()
    vim.fn.mkdir(root, 'p')
    for rel, text in pairs(files) do
        local fd = assert(io.open(root .. '/' .. rel, 'w')); fd:write(text); fd:close()
    end
    local d = ts.extract(root)
    vim.fn.delete(root, 'rf')
    local out = {}
    for _, e in ipairs(d.edges) do
        if e.kind == 'use' then out[e.from .. ' -> ' .. e.to] = e end
    end
    return out
end

local DATA = 'debug_log = false\nspace_collision_layer = "layer-13"\nplain_global = 1\n'
local CONTROL = table.concat({
    'local Log = {}',
    'function Log.debug_log(m) print(m) end',
    'local function tp()',
    '    Log.debug_log("Teleported")',
    '    storage.named_collision_masks.space_collision_layer = 3',
    '    local x = storage.cfg.plain_global',
    '    return plain_global + x + _G.debug_log',
    'end',
    'return tp', '' }, '\n')

test('member names read no variable: a member read, write, call or def head links no global of that spelling (CART-1116)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local u = uses({ ['data.lua'] = DATA, ['control.lua'] = CONTROL })
    eq(nil, u['control.lua::Log.debug_log@1 -> data.lua::var:debug_log@0'], 'the def head `function Log.debug_log`')
    eq(nil, u['control.lua::tp@2 -> data.lua::var:space_collision_layer@1'], 'a member WRITE')
    local pg = u['control.lua::tp@2 -> data.lua::var:plain_global@2']
    ok(pg, 'the BARE read of a global still links')
    eq(1, #pg.at, 'and only it: `storage.cfg.plain_global` is a field')
    eq(6, pg.at[1].start.line); eq(11, pg.at[1].start.char, 'the site is the bare `plain_global` of line 7')
    -- the global table IS the globals: `_G.debug_log` reads data.lua's debug_log (and `Log.debug_log("…")` does not)
    local dl = u['control.lua::tp@2 -> data.lua::var:debug_log@0']
    ok(dl, '`_G.debug_log` reads the global')
    eq(1, #dl.at, 'one site: the _G read, not the Log.debug_log call')
    eq(6, dl.at[1].start.line)
    -- the receiver root keeps its own use and field facts
    local lg = u['control.lua::tp@2 -> control.lua::var:Log@0']
    ok(lg and lg.flds and lg.flds.debug_log, 'Log is used, through its debug_log field')
end)

test('member names read no variable — not a same-file LOCAL of that spelling either (CART-1116)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local u = uses({ ['m.lua'] = 'local count = 0\nlocal T = {}\nlocal function f() return T.count, count end\nreturn f\n' })
    local e = u['m.lua::f@2 -> m.lua::var:count@0']
    ok(e, 'the bare `count` reads the local')
    eq(1, #e.at, '`T.count` is a field of T, not the local count')
end)
