-- CART-2131: a language whose parser this host CANNOT LOAD is a frontier, not an absence. An isolated host
-- (XDG_DATA_HOME / NVIM_APPNAME redirected) loses every non-bundled parser; the extractor had skipped such files
-- without a trace — 1,590 -> 1,414 files on this repo and every envelope reading complete. They are unparsed module
-- nodes now, naming their language (n.noparser), and graph_info says which languages and how many files.

local REPO = vim.fn.fnamemodify(debug.getinfo(1, 'S').source:sub(2), ':p:h:h')

test('no parser on the host: the files stay in the graph as unparsed frontier, and graph_info names the language (CART-2131)', function ()
    if not parser_available('go') then skip 'no go parser on this host to take away' end
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    local function put(rel, text) local fd = assert(io.open(root .. '/' .. rel, 'w')); fd:write(text); fd:close() end
    put('a.lua', 'local M = {}\nfunction M.f() return 1 end\nreturn M\n')
    put('b.go', 'package b\n\nfunc G() int { return 1 }\n')
    put('c.go', 'package b\n\nfunc H() int { return G() }\n')
    local aux = vim.fn.tempname(); vim.fn.mkdir(aux, 'p')
    local out = aux .. '/out.json'
    local probe = aux .. '/probe.lua'
    local pfd = assert(io.open(probe, 'w'))
    pfd:write(([[
local store = require 'cartograph.store'
store.ingest(require('cartograph.providers.treesitter').extract(%q))
local A = require 'cartograph.agent'
local g = A.answer(store, 'graph_info', {})
local mods = {}
for _, n in ipairs(store.data.nodes) do if n.kind == 'module' then mods[#mods + 1] = n.file .. '=' .. tostring(n.noparser or (n.unparsed and 'unparsed') or 'parsed') end end
table.sort(mods)
local note
for _, x in ipairs(g.notes or {}) do if x.kind == 'no-parser' then note = x end end
local fd = assert(io.open(%q, 'w'))
fd:write(vim.json.encode({ mods = mods, nop = g.graph and g.graph.frontier and g.graph.frontier.no_parser, note = note and note.why or vim.NIL }))
fd:close()
]]):format(root, out))
    pfd:close()
    -- (a child nvim whose data dir is EMPTY: only the parsers bundled with nvim remain — lua yes, go no)
    local env = vim.fn.environ()
    env.XDG_DATA_HOME = aux .. '/xdg'
    local r = vim.system({ vim.v.progpath, '--headless', '-u', 'NONE', '--cmd', 'set rtp^=' .. REPO, '-l', probe },
        { env = env, clear_env = true }):wait(120000)
    ok(r.code == 0, 'child ran: ' .. tostring(r.stderr))
    local got = vim.json.decode(assert(io.open(out)):read('a'))
    eq({ 'a.lua=parsed', 'b.go=go', 'c.go=go' }, got.mods, 'the go files are unparsed frontier, naming the language')
    eq({ { lang = 'go', files = 2 } }, got.nop, 'frontier.no_parser')
    ok(type(got.note) == 'string' and got.note:find('no tree%-sitter parser for go %(2 files%)'), 'the note: ' .. tostring(got.note))
    vim.fn.delete(root, 'rf'); vim.fn.delete(aux, 'rf')
end)
