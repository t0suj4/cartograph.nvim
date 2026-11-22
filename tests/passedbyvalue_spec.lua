-- CART-2259: `pcall(agent.answer, store, …)` CALLS agent.answer, but no call record names it there and no ref edge
-- lands on it (a module field read as a value makes none), so edges_callers answered whole while missing such callers
-- (the agent question set, CART-1881 row 1). The builtins that call an argument are the effect registry's
-- `calls = { i }`; a hand-off becomes a caller row only where the import binding and the definition's uniqueness in
-- its file DECIDE it, and anything else that spells the name is a frontier note, never a row.

local ts    = require 'cartograph.providers.treesitter'
local store = require 'cartograph.store'
local agent = require 'cartograph.agent'

local FILES = {
    ['a.lua'] = table.concat({
        'local M = {}',
        'function M.f(x) return x end',
        'local function f(x) return x end',                                              -- a bare f too: M.f still fits
        'function M.self_pass() return pcall(M.f, 2) end',                              -- same file, spelled as defined
        'function M.inner() local M = { f = print }; return pcall(M.f, 3) end',          -- a shadowing inner M: undecided
        'function M.lonely(x) return x end',                                            -- only ever handed off undecided
        'local T = { f = print }',
        'function M.tpass() return pcall(T.f) end',                                     -- same file, ANOTHER table's f
        'return M',
    }, '\n'),
    ['b.lua'] = table.concat({
        "local a = require 'a'",
        "local z = require 'zz'",
        'local function direct() return a.f(1) end',
        'local function passed() return pcall(a.f, 1) end',
        'local function sorted(t) table.sort(t, a.f) end',                                -- calls = { 2 }: the comparator
        'local function both() a.f(0); return xpcall(a.f, print) end',                   -- a caller already, plus a hand-off
        'local function other(o) return pcall(o.f, 1) end',                               -- an unbound receiver: undecided
        'local function shadow() local a = { f = print }; return pcall(a.f, 1) end',      -- inner `a`: undecided
        'local function foreign() return pcall(z.f, 1) end',                              -- bound to ANOTHER module
        'local function lone(o) return pcall(o.lonely) end',
        "local function inner_alias() local a2 = require 'a'; return pcall(a2.f, 5) end", -- an INNER import binding
        'return { direct, passed, sorted, both, other, shadow, foreign, lone, inner_alias }',
    }, '\n'),
    ['c.lua'] = table.concat({
        "local a = require 'a'",
        'local function pcall(f) return f end',                                           -- not the builtin
        'local function mine() return pcall(a.f) end',
        'return mine',
    }, '\n'),
    ['zz.lua'] = 'local Z = {}\nfunction Z.f(x) return x end\nreturn Z\n',
    ['d.lua'] = 'local D, X = {}, {}\nfunction D.h() end\nfunction X.h() end\nreturn D\n',  -- two qualified h: no fit
    ['e.lua'] = "local d = require 'd'\nlocal function useh() return pcall(d.h) end\nreturn useh\n",
}

local root
local function open()
    root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    for f, t in pairs(FILES) do local fd = assert(io.open(root .. '/' .. f, 'w')); fd:write(t); fd:close() end
    local data = ts.extract(root); data.root = root
    store.ingest(data)
end
local function callers(file, name)
    local a = agent.answer(store, 'edges_callers', { ref = { file = file, kind = 'function', name = name } })
    local rows, notes = {}, {}
    for _, r in ipairs(a.result or {}) do rows[r.file .. ':' .. r.name] = r end
    for _, x in ipairs(a.notes or {}) do if type(x) == 'table' and x.kind then notes[x.kind] = x end end
    return rows, notes, a
end
local function names(rows) local t = {} for k in pairs(rows) do t[#t + 1] = k end table.sort(t) return table.concat(t, ' ') end

test('passed by value: a builtin that calls its argument makes the hander a caller row, decided by the import binding (CART-2259)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    open()
    local rows, notes = callers('a.lua', 'M.f')
    eq('a.lua:M.self_pass b.lua:both b.lua:direct b.lua:inner_alias b.lua:passed b.lua:sorted', names(rows),
        'pcall / table.sort (its comparator) / xpcall hand-offs, an inner-scope require alias; not the user `pcall`, not z.f, not the undecided ones')
    eq({ 'passed-by-value' }, rows['b.lua:passed'].prov); eq('inferred', rows['b.lua:passed'].tier); eq(1, rows['b.lua:passed'].passed)
    eq({ 'module_alias' }, rows['b.lua:direct'].prov, 'a plain caller row is untouched'); eq(nil, rows['b.lua:direct'].passed)
    eq({ 'module_alias', 'passed-by-value' }, rows['b.lua:both'].prov, 'a caller that also hands it off keeps one row')
    eq(2, rows['b.lua:both'].sites, 'its direct call and its hand-off'); eq(1, rows['b.lua:both'].passed)
    ok(notes['passed-by-value'], 'the hand-off rows are named in a note')
    eq(5, #notes['passed-by-value'].evidence.sites)
    vim.fn.delete(root, 'rf')
end)

test('passed by value: what the binding cannot decide is a frontier note, never a row (CART-2259)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    open()
    local _, notes = callers('a.lua', 'M.f')
    local und = notes['passed-undecided']
    ok(und, 'undecided hand-offs are disclosed')
    local got = {}
    for _, s in ipairs(und.evidence.sites) do got[#got + 1] = s.file .. ':' .. s.line .. ':' .. s.name end
    table.sort(got)
    eq({ 'a.lua:5:M.f', 'a.lua:8:T.f', 'b.lua:7:o.f', 'b.lua:8:a.f' }, got,
        'an inner shadow of M, another table of the same file, an unbound receiver, an inner shadow of a (z.f is bound elsewhere: not here)')
    -- a definition that is NOT its file's only one of that name: nothing is decided
    local rows, n2 = callers('d.lua', 'D.h')
    eq(nil, rows['e.lua:useh'], 'd.h fits neither D.h nor X.h uniquely: no row')
    ok(n2['passed-undecided'], 'it is disclosed instead')
    vim.fn.delete(root, 'rf')
end)

test('passed by value: no caller but an undecided hand-off — never `absent`, and the note names the site (CART-2259)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    open()
    local rows, notes, a = callers('a.lua', 'M.lonely')
    eq('', names(rows))
    ok(a.absence ~= 'absent', 'o.lonely may be it: ' .. tostring(a.absence))
    ok(notes['passed-undecided'], 'the empty answer carries the hand-off')
    eq('o.lonely', notes['passed-undecided'].evidence.sites[1].name)
    vim.fn.delete(root, 'rf')
end)
