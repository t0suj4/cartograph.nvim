-- CART-1149: a function re-exported by assignment — xmppspec.lua's `M.term = erllit.term` — defined no `M.term`, so the
-- module's own `M.term(…)` was refused ambiguous among the tree's four `term`s, and a caller through the module reached
-- nothing. The module node records each `MT.k = A.j` (reexp); the reexport pass resolves a call of (module, k) through
-- A's binding to the unique def of j in A's module.
local ts = require 'cartograph.providers.treesitter'

local function extract(files)
    local root = vim.fn.tempname()
    for rel, text in pairs(files) do
        vim.fn.mkdir(vim.fn.fnamemodify(root .. '/' .. rel, ':h'), 'p')
        local fd = assert(io.open(root .. '/' .. rel, 'w')); fd:write(text); fd:close()
    end
    local d = ts.extract(root)
    vim.fn.delete(root, 'rf')
    local calls = {}
    for _, c in ipairs(d.calls) do calls[c.file .. ':' .. (c.line + 1) .. ':' .. (c.full or c.callee)] = c end
    return d, calls
end

local LIT = 'local M = {}\nfunction M.unquote(s) return s end\nfunction M.term(node, src) return { node, src } end\nreturn M\n'
-- (a second module defining `M.term`: the name join alone is ambiguous, as in the tree, which has four)
local OTHER = 'local M = {}\nfunction M.term(a) return a end\nreturn M\n'
local SPEC = "local M = {}\nlocal lit = require 'pk.lit'\nM.term = lit.term\nfunction M.parse(src) return M.term(src, src) end\nreturn M\n"
local USER = "local S = require 'pk.spec'\nlocal function f(n) return S.term(n, 'x') end\n"
    .. "local function g(n) return require('pk.spec').term(n, 'y') end\nreturn { f = f, g = g }\n"
local T = 'lua/pk/lit.lua::M.term@2'

test('reexport: `M.term = lit.term` — the module\'s own M.term(…), a caller through it and an inline require reach lit\'s def (CART-1149)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local d, calls = extract({ ['lua/pk/lit.lua'] = LIT, ['lua/pk/other.lua'] = OTHER, ['lua/pk/spec.lua'] = SPEC,
        ['lua/pk/user.lua'] = USER })
    local mod
    for _, n in ipairs(d.nodes) do if n.id == 'lua/pk/spec.lua' then mod = n end end
    eq('M', mod.reexp.tbl); eq('lit', mod.reexp.m.term.recv); eq('term', mod.reexp.m.term.member)
    ok(mod.reexp.m.term.rk ~= 'g', 'the root key is the local `lit`, not a global: ' .. tostring(mod.reexp.m.term.rk))
    local own = calls['lua/pk/spec.lua:4:M.term']
    eq(T, own.to, 'the module\'s own call'); eq(nil, own.refused); eq(nil, own.inferred, 'a binding, not a name join')
    eq(T, calls['lua/pk/user.lua:2:S.term'].to, 'through a require of the module')
    eq(T, calls["lua/pk/user.lua:3:require('pk.spec').term"].to, 'through an inline require')
    local edge
    for _, e in ipairs(d.edges) do if e.kind == 'ref' and e.from == 'lua/pk/spec.lua::M.parse@3' and e.to == T then edge = e end end
    ok(edge, 'the caller has its edge')
    ok(require('cartograph.validate').check(d).ok, 'the graph validates')
    ts.relink(d)
    for _, c in ipairs(d.calls) do
        if (c.full or ''):find('term', 1, true) then eq(T, c.to, 'after relink: ' .. tostring(c.full)) end
    end
end)

test('reexport: a re-export of a re-export is followed (CART-1149)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local _, calls = extract({ ['lua/pk/lit.lua'] = LIT, ['lua/pk/other.lua'] = OTHER, ['lua/pk/spec.lua'] = SPEC,
        ['lua/pk/top.lua'] = "local M = {}\nlocal sp = require 'pk.spec'\nM.term = sp.term\nfunction M.go(x) return M.term(x) end\nreturn M\n" })
    eq(T, calls['lua/pk/top.lua:4:M.term'].to)
end)

test('reexport: no stable alias, nothing — assigned twice, an own def, a non-require table, a tie in the bound module (CART-1149)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local function own_call(spec, extra)
        local files = { ['lua/pk/lit.lua'] = LIT, ['lua/pk/other.lua'] = OTHER, ['lua/pk/spec.lua'] = spec }
        for k, v in pairs(extra or {}) do files[k] = v end
        local _, calls = extract(files)
        for k, c in pairs(calls) do if k:find('^lua/pk/spec%.lua:%d+:M%.term$') then return c end end
    end
    local twice = own_call("local M = {}\nlocal lit = require 'pk.lit'\nM.term = lit.term\nM.term = lit.unquote\n"
        .. 'function M.parse(src) return M.term(src, src) end\nreturn M\n')
    ok(twice.to ~= T, 'assigned twice: not followed (' .. tostring(twice.to) .. ')')
    local def = own_call("local M = {}\nlocal lit = require 'pk.lit'\nM.term = lit.term\nfunction M.term(x) return x end\n"
        .. 'function M.parse(src) return M.term(src, src) end\nreturn M\n')
    eq('lua/pk/spec.lua::M.term@3', def.to, 'the module\'s OWN def of M.term wins')
    local tbl = own_call('local M = {}\nlocal lit = { term = function () end }\nM.term = lit.term\n'
        .. 'function M.parse(src) return M.term(src, src) end\nreturn M\n')
    ok(tbl.to ~= T, 'a local table is no require binding: ' .. tostring(tbl.to))
    local tie = own_call(SPEC, { ['lua/pk/lit.lua'] = LIT .. 'local L = {}\nfunction L.term() end\n' })
    ok(tie.to ~= T, 'two `term`s in the bound module: refused, not guessed: ' .. tostring(tie.to))
end)

test('reexport: the binding CORRECTS a name join that landed elsewhere, and a self alias records nothing (CART-1149)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    -- (lit's def is `M.mkterm`: the name join finds other.lua's `M.term` — the only def SPELLED like the call — and lands
    -- there, inferred; the re-export line says it is lit's mkterm)
    local d, calls = extract({ ['lua/pk/lit.lua'] = 'local M = {}\nfunction M.mkterm(n) return n end\nreturn M\n',
        ['lua/pk/other.lua'] = OTHER,
        ['lua/pk/spec.lua'] = "local M = {}\nlocal lit = require 'pk.lit'\nM.term = lit.mkterm\nM.alias = M.parse\n"
            .. 'function M.parse(src) return M.term(src, src) end\nreturn M\n' })
    local c = calls['lua/pk/spec.lua:5:M.term']
    eq('lua/pk/lit.lua::M.mkterm@1', c.to, 'corrected to the bound def')
    eq(nil, c.inferred, 'and no longer marked a name join')
    for _, n in ipairs(d.nodes) do
        if n.id == 'lua/pk/spec.lua' then eq(nil, n.reexp.m.alias, '`M.alias = M.parse` is the module\'s own table: no re-export') end
    end
end)
