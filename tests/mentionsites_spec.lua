-- CART-0686 (flowpath FLOW-0048): `mentions` answered per FILE — the index is per (file, name) — so grep parity was
-- adjudicated by hand, and it took no file argument. With `sites`, each file gets its occurrences (line, col, kind) —
-- the kind the graph's: a call record there (and whether it resolved), a definition there, else other — and `file`
-- narrows the answer to one file. Off by default: the answer keeps its size.

local ts = require 'cartograph.providers.treesitter'
local store = require 'cartograph.store'
local agent = require 'cartograph.agent'

local function w(path, text)
    vim.fn.mkdir(vim.fs.dirname(path), 'p')
    local fd = assert(io.open(path, 'w')); fd:write(text); fd:close()
end

local function graph(files)
    local root = vim.fn.tempname()
    for rel, text in pairs(files) do w(root .. '/' .. rel, text) end
    local d = ts.extract(root); d.root = root
    store.ingest(d)
    return root
end

local function sites(rows, file)
    for _, r in ipairs(rows) do
        if r.file == file then
            local out = {}
            for _, s in ipairs(r.sites ~= vim.NIL and r.sites or {}) do
                out[#out + 1] = ('%d:%d %s%s'):format(s.line, s.col, s.kind, s.resolved == nil and '' or (s.resolved and ' resolved' or ' unresolved'))
            end
            return out
        end
    end
end

local LUA = table.concat({
    'local M = {}',
    'function M.flush(x) return x end',    -- 2: the definition
    'local function go(t)',
    '  M.flush(t)',                        -- 4: a call
    '  -- M.flush(t) commented out',       -- 5: a comment — no site
    '  local k = "flush"',                 -- 6: a string literal — other
    '  return t[k], t.flush',              -- 7: a field read — other
    'end',
    'return M' }, '\n') .. '\n'

test('mentions: `sites` gives each occurrence its line, column and the graph\'s kind; a comment is none (CART-0686)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = graph({ ['a.lua'] = LUA, ['b.lua'] = 'local x = 1\nreturn x\n' })
    local a = agent.answer(store, 'mentions', { name = 'flush', sites = true })
    local d = agent.answer(store, 'mentions', { name = 'flush' })
    vim.fn.delete(root, 'rf')
    eq({ '2:12 def', '4:5 call resolved', '6:14 other', '7:18 other' }, sites(a.result, 'a.lua'))
    eq(nil, d.result[1].sites, 'the default answer carries no sites')
end)

test('mentions: `file` answers for one file; a file that does not mention the name is an absence, an unknown one a refusal (CART-0686)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = graph({ ['a.lua'] = LUA, ['b.lua'] = 'local x = 1\nreturn x\n', ['c.lua'] = 'local M = require("a")\nM.flush(1)\n' })
    local one = agent.answer(store, 'mentions', { name = 'flush', file = 'c.lua', sites = true })
    local none = agent.answer(store, 'mentions', { name = 'flush', file = 'b.lua' })
    local bad = agent.answer(store, 'mentions', { name = 'flush', file = 'nope.lua' })
    vim.fn.delete(root, 'rf')
    eq(1, #one.result); eq('c.lua', one.result[1].file)
    eq({ '2:3 call resolved' }, sites(one.result, 'c.lua'))
    eq({ 'absent', 'not-in-file' }, { none.absence, none.absence_why and none.absence_why.premise })
    eq('unknown-file', bad.refusal and bad.refusal.rule, 'an unknown file is refused: ' .. vim.inspect(bad):sub(1, 300))
end)

test('mentions: sites are the grammar\'s leaves whatever it calls them — javascript, and a string key `__call` (CART-0686)', function ()
    if not (parser_available('javascript') and parser_available('lua')) then skip 'no javascript / lua parser' end
    local root = graph({
        ['m.js'] = 'export function flush(x) { return x }\nfunction go(o) {\n  flush(o)\n  // flush(o)\n  return o.flush + "flush"\n}\nexport { go }\n',
        ['mt.lua'] = 'local mt = {}\nmt.__call = function (self) return self end\nlocal function call(t) return rawget(getmetatable(t), "__call") end\nreturn { mt = mt, call = call }\n' })
    local j = agent.answer(store, 'mentions', { name = 'flush', sites = true })
    local m = agent.answer(store, 'mentions', { name = '__call', sites = true })
    vim.fn.delete(root, 'rf')
    eq({ '1:17 def', '3:3 call resolved', '5:12 other', '5:21 other' }, sites(j.result, 'm.js'))
    -- (the field assignment is a definition by that name; the string key is grep's `__call` route, at its line)
    eq({ '2:4 def', '3:56 other' }, sites(m.result, 'mt.lua'))
end)

test('mentions: an unresolved call is a call that did not resolve; a column counts characters (CART-0686)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    -- (two definitions of the name: a field call on a parameter is ambiguous, refused — unresolved)
    local root = graph({ ['a.lua'] = LUA, ['d.lua'] = 'local N = {}\nfunction N.flush() end\nreturn N\n',
        ['e.lua'] = 'local function use(x)\n  local s = "é" .. x.flush(1)\n  return s\nend\nreturn use\n' })
    local a = agent.answer(store, 'mentions', { name = 'flush', file = 'e.lua', sites = true })
    vim.fn.delete(root, 'rf')
    -- (`"é"` is 4 bytes with its quotes, 3 characters: the column is the 22nd character, the 23rd byte)
    eq({ '2:22 call unresolved' }, sites(a.result, 'e.lua'))
end)

test('mentions: a file\'s sites past the cap are counted, not dropped silently (CART-0686)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = graph({ ['a.lua'] = LUA })
    local cap = agent.SITES_CAP
    agent.SITES_CAP = 2
    local okr, a = pcall(agent.answer, store, 'mentions', { name = 'flush', sites = true })
    agent.SITES_CAP = cap
    vim.fn.delete(root, 'rf')
    assert(okr, a)
    eq(2, #a.result[1].sites); eq(2, a.result[1].sites_clipped)
end)
