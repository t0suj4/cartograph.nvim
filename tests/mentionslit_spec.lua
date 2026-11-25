-- CART-1992 (flowpath FLOW-0050): `mentions hooksecurefunc` listed the files that CALL it and not the code that MODELS
-- it — flowtype recognises builtins by spelling, `fname == 'hooksecurefunc'`, a string literal, which is no identifier
-- and so no mention. sites { kind = 'literal' } (CART-1983) finds those literals; mentions now SAYS they exist: a note
-- with the files and sites outside its list and the functions holding them, parse-confirmed (M.literal_sites).

local ts = require 'cartograph.providers.treesitter'
local store = require 'cartograph.store'
local agent = require 'cartograph.agent'

local FILES = {
    -- (model.lua also holds a LONGER string with the name in it, in a file the text gate parses: no literal of the name)
    ['model.lua'] = 'local M = {}\nfunction M.walk(fname)\n  if fname == "hooksecurefunc" then return 1 end\n  local why = "x hooksecurefunc y"\n  return fname == [[newproxy]], why\nend\nreturn M\n',
    -- (addon.lua is LISTED — it calls it — and holds a literal too: the note counts files OUTSIDE the list only)
    ['addon.lua'] = 'hooksecurefunc("X", function () end)\nlocal k = "hooksecurefunc"\nreturn k\n',
    -- (decoys: the name inside other words, in a comment, inside a longer string — none is a literal equal to the name)
    ['decoy.lua'] = '-- hooksecurefunc in a comment\nlocal s = "call hooksecurefunc now"\nlocal hooksecurefuncs = 1\nreturn s, hooksecurefuncs\n',
}

local root
local function open()
    root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    for rel, src in pairs(FILES) do local fd = assert(io.open(root .. '/' .. rel, 'w')); fd:write(src); fd:close() end
    local d = ts.extract(root); d.root = root
    store.ingest(d)
end
local function note(a, kind) for _, n in ipairs(a.notes or {}) do if n.kind == kind then return n end end end
local function files(a) local l = {}; for _, r in ipairs(a.result or {}) do l[#l + 1] = r.file end; return l end

test('mentions: the name as a STRING LITERAL outside the list is a note — files, sites, the functions holding them (CART-1992)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    open()
    local a = agent.answer(store, 'mentions', { name = 'hooksecurefunc' })
    eq({ 'addon.lua' }, files(a), 'the identifier mention: the caller (the decoy only has `hooksecurefuncs`)')
    local n = note(a, 'string-literal-only')
    ok(n, 'the literal is reported: ' .. vim.inspect(a.notes))
    eq({ 'model.lua' }, n.evidence.files, 'only the parse-confirmed literal — no comment, no longer string')
    eq(1, n.evidence.sites)
    eq('model.lua::M.walk@1', n.evidence.top_functions[1].fn, 'and the function that handles it')
    ok(n.why:find('sites { name, kind = "literal" }', 1, true), 'pointing at the verb that lists them')
    -- (a name ONLY a literal holds: still `absent` as an identifier — the question mentions answers — with the note)
    local b = agent.answer(store, 'mentions', { name = 'newproxy' })
    eq('absent', b.absence)
    eq({ 'model.lua' }, note(b, 'string-literal-only').evidence.files, 'a long-bracket literal too')
    vim.fn.delete(root, 'rf')
end)

test('mentions: no literal, no note; a file-scoped ask gets none either (CART-1992)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    open()
    eq(nil, note(agent.answer(store, 'mentions', { name = 'walk' }), 'string-literal-only'), 'walk is no string anywhere')
    eq(nil, note(agent.answer(store, 'mentions', { name = 'hooksecurefunc', file = 'addon.lua' }), 'string-literal-only'))
    -- (a file the list already holds is not counted twice: addon.lua's `"X"` is no literal of the name, and its call is
    -- the mention)
    local a = agent.answer(store, 'mentions', { name = 'fname' })
    eq(nil, note(a, 'string-literal-only'))
    vim.fn.delete(root, 'rf')
end)

test('sites literal: the shared scan answers as before — the text gate drops no literal (CART-1983, CART-1992)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    open()
    local s = agent.answer(store, 'sites', { name = 'hooksecurefunc', kind = 'literal' })
    local l = {}
    for _, r in ipairs(s.result or {}) do l[#l + 1] = r.file .. ':' .. r.line end
    eq({ 'addon.lua:2', 'model.lua:3' }, l, 'the two literals: a call is no literal, nor a comment, nor a longer string')
    vim.fn.delete(root, 'rf')
end)
