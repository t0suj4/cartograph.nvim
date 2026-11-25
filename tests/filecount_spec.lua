-- CART-1937 (the BNW port bot): the unknown-file refusal said "14 files extracted" where graph_info reported 13. The
-- refusal counted store.files, which also lists the `file` a profile-minted external carries — the PROFILE's name
-- (`lua-factorio`) — so it counted one file too many, and a file argument `lua-factorio` resolved to no file at all.
-- A file of the graph is one with a module node: what graph_info counts. The oracle is graph_info's own count.

local ts = require 'cartograph.providers.treesitter'
local store = require 'cartograph.store'
local agent = require 'cartograph.agent'

local CONTROL = 'local u = require("util")\nscript.on_init(function() game.print(u.f()) end)\n'
local UTIL = 'local M = {}\nfunction M.f() return defines.inventory.chest end\nreturn M\n'
local INFO = '{ "name": "fx", "version": "0.1.0", "factorio_version": "2.0" }\n'

local root
local function open()
    root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    for f, s in pairs({ ['control.lua'] = CONTROL, ['util.lua'] = UTIL, ['info.json'] = INFO }) do
        local fd = assert(io.open(root .. '/' .. f, 'w')); fd:write(s); fd:close()
    end
    local d = ts.extract(root); d.root = root
    store.ingest(d)
end

test('filecount: the unknown-file refusal counts the files graph_info counts — no profile pseudo-file (CART-1937)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    open()
    local pseudo
    for _, f in ipairs(store.files) do if f:match('^lua%-factorio') then pseudo = f end end
    ok(pseudo, 'the fixture carries a profile external (else this test proves nothing): ' .. vim.inspect(store.files))
    local g = agent.answer(store, 'graph_info', {}).graph
    local a, st = agent.answer(store, 'node_at', { file = 'nope.lua', line = 1 })
    eq('refusal', st, vim.inspect(a))
    eq('unknown-file', a.refusal.rule)
    local n = tonumber(a.refusal.reason:match('%((%d+) files extracted%)'))
    eq(g.counts.files, n, a.refusal.reason)
    -- and the profile's name is no file argument: it refuses like any other non-file
    local b, bst = agent.answer(store, 'node_at', { file = pseudo, line = 1 })
    eq('refusal', bst, vim.inspect(b))
    eq('unknown-file', b.refusal.rule)
    -- (a real file still resolves, by its trailing segment too)
    local c, cst = agent.answer(store, 'node_at', { file = 'util.lua', line = 2 })
    eq('ok', cst, vim.inspect(c.refusal or c.error))
    vim.fn.delete(root, 'rf')
end)
