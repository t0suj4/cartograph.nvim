-- resolve_module_alias binding-over-name-match (v55): `alias.m` where
-- alias=require("M") resolves to M's OWN export, correcting a resolution that a
-- FOREIGN file's `alias.m = …` (a test mock / monkey-patch) wrongly won. Guards:
-- the mock must lose to the module def; an EXTENSION (member the module lacks) must
-- still resolve (the override must not over-fire).

local ts = require 'cartograph.providers.treesitter'

local function ready()
    return pcall(vim.treesitter.get_string_parser, '', 'lua')
end

local function extract_dir(files)
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    for name, src in pairs(files) do
        local fd = assert(io.open(root .. '/' .. name, 'w')); fd:write(src); fd:close()
    end
    local data = ts.extract(root)
    vim.fn.delete(root, 'rf')
    return data
end

local function node_in(data, file, pat)
    for _, n in ipairs(data.nodes) do
        if n.file == file and n.name and n.name:match(pat) then return n.id end
    end
end
local function call_in(data, file, full)
    for _, c in ipairs(data.calls) do if c.file == file and c.full == full then return c end end
end

test('module-alias: alias.m resolves to the module export, NOT a foreign mock', function ()
    if not ready() then return skip 'no lua parser' end
    local data = extract_dir {
        ['foo.lua'] = 'local M = {}\nfunction M.doit() return 1 end\nreturn M\n',
        -- a test/other file mocks the imported module's field (monkey-patch)
        ['mock.lua'] = 'local foo = require("foo")\nfoo.doit = function() return 2 end\n',
        ['caller.lua'] = 'local foo = require("foo")\nlocal function run() return foo.doit() end\nreturn run\n',
    }
    local real = node_in(data, 'foo.lua', 'doit$')
    local mock = node_in(data, 'mock.lua', 'doit$')
    ok(real, 'foo.lua M.doit exists')
    local c = call_in(data, 'caller.lua', 'foo.doit')
    ok(c, 'caller foo.doit call found')
    eq(real, c.to)                 -- the module's own export, NOT mock.lua's assignment
    ok(c.to ~= mock, 'never the foreign mock')
end)

test('module-alias: an EXTENSION (member the module lacks) still resolves — no over-fire', function ()
    if not ready() then return skip 'no lua parser' end
    local data = extract_dir {
        ['baz.lua'] = 'local M = {}\nreturn M\n',                     -- module defines NO ext
        ['ext.lua'] = 'local baz = require("baz")\nfunction baz.ext() return 9 end\n', -- adds ext
        ['caller.lua'] = 'local baz = require("baz")\nlocal function run() return baz.ext() end\nreturn run\n',
    }
    local add = node_in(data, 'ext.lua', 'ext$')
    ok(add, 'ext.lua baz.ext (the extension) exists')
    local c = call_in(data, 'caller.lua', 'baz.ext')
    ok(c, 'caller baz.ext call found')
    -- baz.lua defines no `ext` → the override must NOT fire → the extension stands
    eq(add, c.to)
end)

-- THE BARE-EXPORT CASE, and the reason `tail[m] or exact[m]` was wrong. The two name
-- indexes are not alternatives: `tail` holds only RECEIVER-QUALIFIED defs (`X.m`), a
-- BARE `m` lives only in `exact`. Selecting one index by whether the tail list is empty
-- ANYWHERE IN THE CORPUS meant that the moment any unrelated file defined
-- `<anything>.m`, a module's own bare `m` became invisible to this pass — so the
-- correction above silently stopped happening. MEASURED on jquery: `jQuery.error(…)`
-- resolved to a foreign `find.error`. Here the module's export is bare and a foreign
-- file defines a QUALIFIED namesake, which is exactly that shape.
test('module-alias: a BARE module export is found even when a foreign file defines'
    .. ' <other>.m', function ()
    if not ready() then return skip 'no lua parser' end
    local data = extract_dir {
        -- the module exports a BARE function (only in the `exact` index)
        ['logger.lua'] = 'local function warn(msg) return msg end\nreturn { warn = warn }\n',
        -- an unrelated namespace defines a QUALIFIED namesake (only in `tail`)
        ['cli.lua'] = 'local Cmd = {}\nfunction Cmd.warn(msg) return msg end\nreturn Cmd\n',
        ['caller.lua'] = 'local logger = require("logger")\n'
            .. 'local function run() return logger.warn("x") end\nreturn run\n',
    }
    local bare = node_in(data, 'logger.lua', '^warn$')
    ok(bare, 'logger.lua defines a bare warn')
    local c = call_in(data, 'caller.lua', 'logger.warn')
    ok(c, 'the call is recorded')
    -- the BINDING is authoritative: logger.warn is logger.lua's warn, whatever cli.lua
    -- happens to name its own method
    eq(bare, c.to)
end)

-- THE REGRESSION GUARD FOR THE FIX ITSELF. `fit_in_file` consults `tail` then `exact`,
-- and the obvious way to write that — `for _, l in ipairs({ tail[k], exact[k] })` — is
-- WRONG: ipairs stops at the first nil, and a nil tail list is the COMMON case (a
-- bare-named def is never tail-indexed). That hole cost the pass 845 of its 1054 fills
-- on zig while every gate still passed, because it only ever withheld resolutions.
--
-- To BITE, the fixture has to need this pass and nothing else: TWO files define a bare
-- `solo`, so the main resolver is ambiguous and refuses, and no file defines a qualified
-- `<x>.solo`, so the tail index is empty for it. Only the require BINDING can settle it,
-- and only through the `exact` index. (Written after the first attempt at this guard
-- passed against the nil-hole — a unique bare name is resolved by the main path, so the
-- pass was never the thing under test.)
test('module-alias: an AMBIGUOUS bare export is settled by the binding, via `exact`',
    function ()
    if not ready() then return skip 'no lua parser' end
    local data = extract_dir {
        ['left.lua'] = 'local function solo() return 1 end\nreturn { solo = solo }\n',
        ['right.lua'] = 'local function solo() return 2 end\nreturn { solo = solo }\n',
        ['caller.lua'] = 'local left = require("left")\n'
            .. 'local function run() return left.solo() end\nreturn run\n',
    }
    local want = node_in(data, 'left.lua', '^solo$')
    local other = node_in(data, 'right.lua', '^solo$')
    ok(want and other, 'both files define a bare solo')
    local c = call_in(data, 'caller.lua', 'left.solo')
    ok(c, 'the call is recorded')
    eq(want, c.to, 'the binding picks left.lua, not right.lua and not a refusal')
end)

-- ── RE-EXPORT BY ASSIGNMENT (CART-0612) ─────────────────────────────────────
-- `M.dir = dir_of` is an EXPORT written as an assignment of an existing local,
-- and the `functions` query cannot see it: its assignment pattern requires
-- `value: (function_definition)`, and a bare identifier RHS has none. So the
-- export existed under NO key, the bare name resolved to an unrelated module
-- that happened to spell a function the same way, and three real call sites
-- pointed at the wrong file with no hedge.
--
-- The fix is a KEY, not a node: alt_keys gives the EXISTING def the extra exact
-- key, gated on the receiver being this file's own module table.

test('module-alias: a re-export by ASSIGNMENT resolves to the aliased local', function ()
    if not ready() then return skip 'no lua parser' end
    local data = extract_dir {
        ['q.lua'] = 'local M = {}\nlocal function inner(x) return x end\nM.outer = inner\nreturn M\n',
        -- a DECOY spelling `outer` elsewhere: without the alt key the bare-name
        -- index picks this, which is exactly the fabrication that was measured.
        ['other.lua'] = 'local S = {}\nfunction S.outer() return 0 end\nreturn S\n',
        ['caller.lua'] = 'local q = require("q")\nlocal function run() return q.outer(1) end\nreturn run\n',
    }
    local inner = node_in(data, 'q.lua', 'inner$')
    ok(inner, 'q.lua defines the local the export aliases')
    local c = call_in(data, 'caller.lua', 'q.outer')
    ok(c, 'the q.outer call is found')
    eq(inner, c.to) -- the ALIASED local in q.lua, never other.lua's S.outer
end)

test('module-alias: a re-export whose member name EQUALS the def name adds no key', function ()
    if not ready() then return skip 'no lua parser' end
    -- ⚠ THE GUARD THIS PINS COST TWO SUITE FAILURES. `exports.handler = handler`
    -- is the common re-export spelling, and there the member name IS the def's
    -- own name — filing it as an alt key registers one node into the exact index
    -- TWICE, which double-counts its occurrences and makes a definition-side
    -- member key read as a second reference. That is precisely the defect
    -- CART-0529 removed, arrived at from the other end.
    local data = extract_dir {
        ['r.lua'] = 'local M = {}\nlocal function handler(x) return x end\nM.handler = handler\nreturn M\n',
    }
    local n = node_in(data, 'r.lua', 'handler$')
    ok(n, 'the def exists')
    for _, nd in ipairs(data.nodes) do
        if nd.id == n then
            for _, k in ipairs(nd.altkeys or {}) do
                ok(k ~= 'handler', 'the def name is never re-registered as its own alt key')
            end
        end
    end
end)

test('module-alias: an assignment onto a NON-module table mints no alt key', function ()
    if not ready() then return skip 'no lua parser' end
    -- the gate that keeps this off every `cfg.x = y` in every corpus: the
    -- receiver must be THIS FILE'S module table, read by the same strict
    -- predicate the write side uses. `cfg` is a plain local, so nothing fires.
    local data = extract_dir {
        ['s.lua'] = 'local M = {}\nlocal cfg = {}\nlocal function pick() return 1 end\ncfg.pick = pick\nreturn M\n',
    }
    local n = node_in(data, 's.lua', 'pick$')
    ok(n, 'the def exists')
    for _, nd in ipairs(data.nodes) do
        if nd.id == n then eq(nil, nd.altkeys) end
    end
end)

-- ── THE PARAMETER RECEIVER (CART-0616) ──────────────────────────────────────
-- The two specs above pass WITHOUT the override fence, because the caller BINDS
-- the module and resolve_module_alias answers from the binding. The real tree
-- broke where the receiver is a PARAMETER: no binding, so resolution falls
-- through to a corpus-global full-name match and lands on the monkey-patch. Five
-- production sites on this repo did exactly that.

test('module-alias: a PARAMETER receiver still loses the monkey-patch', function ()
    if not ready() then return skip 'no lua parser' end
    local data = extract_dir {
        ['foo.lua'] = 'local M = {}\nfunction M.doit() return 1 end\nreturn M\n',
        ['mock.lua'] = 'local foo = require("foo")\nfoo.doit = function() return 2 end\n',
        -- NO require here: `foo` arrives as an argument, so there is no binding
        -- for the alias path to read and the global name match decides
        ['use.lua'] = 'local function run(foo) return foo.doit() end\nreturn run\n',
    }
    local real = node_in(data, 'foo.lua', 'doit$')
    local mock = node_in(data, 'mock.lua', 'doit$')
    ok(real and mock, 'both definitions exist — the mock is not denied a node')
    local c = call_in(data, 'use.lua', 'foo.doit')
    ok(c, 'the parameter-receiver call was recorded')
    ok(c.to ~= mock, 'a monkey-patch is never a global resolution target')
end)

test('module-alias: an EXTENSION through a parameter receiver still resolves', function ()
    if not ready() then return skip 'no lua parser' end
    -- the other half, and the half a previous attempt broke: `bar.ext` is the
    -- ONLY definition of `ext` anywhere, so it must keep its global key. The
    -- override fence asks whether the IMPORTED module declares the member; bar
    -- does not, so this is an extension and is left alone.
    local data = extract_dir {
        ['bar.lua'] = 'local M = {}\nfunction M.plain() return 1 end\nreturn M\n',
        ['ext.lua'] = 'local bar = require("bar")\nbar.ext = function() return 2 end\n',
        ['useext.lua'] = 'local function run(bar) return bar.ext() end\nreturn run\n',
    }
    local extdef = node_in(data, 'ext.lua', 'ext$')
    ok(extdef, 'the extension def exists')
    local c = call_in(data, 'useext.lua', 'bar.ext')
    ok(c, 'the call was recorded')
    eq(extdef, c.to)   -- the only definition there is: it must still be reachable
end)

-- ── THE BINDING OUTRANKS A NAME MATCH (CART-0628) ───────────────────────────
-- `urlUtils.relativeToAbsolute()` where the file binds urlUtils to a module that
-- does NOT declare that member: the honest answer is EXTERNAL, and the resolver
-- was tail-matching the member into an unrelated file. 114 such edges on ghost.

test('binding: a bound receiver never tail-matches OUTSIDE what it binds', function ()
    if not ready() then return skip 'no lua parser' end
    local data = extract_dir {
        ['foo.lua'] = 'local M = {}\nfunction M.plain() return 1 end\nreturn M\n',
        -- an unrelated module that DOES declare `gone` — the tail match's prize
        ['other.lua'] = 'local M = {}\nfunction M.gone() return 2 end\nreturn M\n',
        ['caller.lua'] = 'local foo = require("foo")\n'
            .. 'local function run() return foo.gone() end\nreturn run\n',
    }
    local wrong = node_in(data, 'other.lua', 'gone$')
    ok(wrong, 'the decoy definition exists and is reachable by name')
    local c = call_in(data, 'caller.lua', 'foo.gone')
    ok(c, 'the call was recorded')
    ok(c.to ~= wrong, 'foo does not declare `gone`, so other.lua is not the answer')
end)

test('binding: a BARREL re-export still resolves through the binding', function ()
    if not ready() then return skip 'no lua parser' end
    -- the reconciliation that keeps the rule from over-firing: bar re-exports
    -- impl, so impl's def IS what `bar.thing` means. Refusing here would trade
    -- 114 wrong edges for several hundred missing ones.
    local data = extract_dir {
        ['impl.lua'] = 'local M = {}\nfunction M.thing() return 1 end\nreturn M\n',
        ['bar.lua'] = 'return require("impl")\n',
        ['use.lua'] = 'local bar = require("bar")\n'
            .. 'local function run() return bar.thing() end\nreturn run\n',
    }
    local real = node_in(data, 'impl.lua', 'thing$')
    local c = call_in(data, 'use.lua', 'bar.thing')
    ok(c, 'the call was recorded')
    eq(real, c.to)   -- through the barrel, not refused
end)

-- ── THE ALIAS BELONGS TO ITS BINDER (CART-2157) ─────────────────────────────
-- The alias map was FILE-FLAT: `local A = require('a')` at file level made every `A.go()` in the file a's, a parameter `A`
-- and a function-local `local A = require('b')` included (CART-1406's c_flat pin: linked to the wrong module, unhedged),
-- and a binder two requires fill took the last one's. An import edge now records the binder of the name it binds (bk),
-- and a call reaches the alias only through that binder (its receiver root's crk).
test('module-alias: a call reaches an import alias only through the binder the import bound', function ()
    if not ready() then return skip 'no lua parser' end
    local data = extract_dir {
        ['a.lua'] = 'local M = {}\nfunction M.go() return 1 end\nreturn M\n',
        ['b.lua'] = 'local M = {}\nfunction M.go() return 2 end\nreturn M\n',
        ['u.lua'] = table.concat({
            "local A = require('a')",
            'local function f1() return A.go() end',                           -- 1: the file's A
            'local function f2(A) return A.go() end',                          -- 2: a parameter A
            "local function f3() local A = require('b'); return A.go() end",   -- 3: its own A
            'local function f4() local A = {}; return A.go() end',             -- 4: a local A no import bound
            'local B',
            "local function init() B = require('b') end",
            'local function f7() return B.go() end',                           -- 7: an assignment into the file's B
            "local C = require('a')",
            "C = require('b')",
            'local function f10() return C.go() end',                          -- 10: one binder, two modules
            'return { f1, f2, f3, f4, init, f7, f10 }' }, '\n') .. '\n',
        ['g.lua'] = "G = require('a')\nlocal function h() return G.go() end\nlocal function h2(G) return G.go() end\nreturn { h, h2 }\n", -- 1: a global, 2: a parameter
    }
    local ga, gb = node_in(data, 'a.lua', 'go$'), node_in(data, 'b.lua', 'go$')
    ok(ga and gb and ga ~= gb, 'two modules define go')
    local by = {}
    for _, c in ipairs(data.calls) do
        if c.callee == 'go' then by[c.file .. ':' .. c.line] = { to = c.to, prov = c.prov } end
    end
    eq(ga, by['u.lua:1'].to, 'the binder the import bound')
    eq('module_alias', by['u.lua:1'].prov)
    ok(by['u.lua:2'].to == nil, 'a parameter of the same name is not the alias: ' .. tostring(by['u.lua:2'].to))
    eq(gb, by['u.lua:3'].to, 'a function-local import is its own alias')
    ok(by['u.lua:4'].to == nil, 'a local no import bound is not the alias: ' .. tostring(by['u.lua:4'].to))
    eq(gb, by['u.lua:7'].to, 'a require assigned into a declared binder is that binder\'s alias')
    ok(by['u.lua:10'].to == nil, 'one binder two modules fill is no alias: ' .. tostring(by['u.lua:10'].to))
    eq(ga, by['g.lua:1'].to, 'a global binds too')
    ok(by['g.lua:2'].to == nil, 'and a parameter of its name is not it: ' .. tostring(by['g.lua:2'].to))
end)

-- ── A GUESS THE BINDING CONFIRMS (CART-2160) ────────────────────────────────
-- `local D = require('drv'); D.apply_to(x)` where drv.lua's own table is also D: the base resolver's name join links it
-- first (a qualified-name match across files: inferred), and module_alias fired only to CHANGE a target — a guess that
-- already landed on the bound module's def stayed ~ though the binding proves it. It is confirmed now, call and edge,
-- without a second occurrence on the edge; a member the module's own table does not name stays a guess.
test('module-alias: a name-join guess that lands on the bound module\'s own def is confirmed (CART-2160)', function ()
    if not ready() then return skip 'no lua parser' end
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    local files = {
        ['drv.lua'] = 'local D = {}\nfunction D.apply_to(x) return x end\nlocal function helper() end\nD.h = helper\nreturn D\n',
        ['u.lua'] = "local D = require('drv')\nlocal function f(x) return D.apply_to(x) end\nlocal function g(x) D.apply_to(x); return D.apply_to(x) end\n"
            .. 'local function k() return D.h() end\nreturn { f, g, k }\n',
    }
    for name, src in pairs(files) do local fd = assert(io.open(root .. '/' .. name, 'w')); fd:write(src); fd:close() end
    local function check(data, tag)
        local n = 0
        for _, c in ipairs(data.calls) do
            if c.file == 'u.lua' and c.callee == 'apply_to' then
                n = n + 1
                eq('drv.lua::D.apply_to@1', c.to, tag); eq(nil, c.inferred, tag .. ': confirmed')
            end
        end
        eq(3, n, tag)
        for _, c in ipairs(data.calls) do
            if c.file == 'u.lua' and c.callee == 'h' then eq(true, c.inferred, tag .. ': D.h is a local helper, not D\'s own def') end
        end
        local sites = {}
        for _, e in ipairs(data.edges) do
            if e.kind == 'ref' and e.to == 'drv.lua::D.apply_to@1' then sites[e.from] = #e.at; eq(nil, e.inferred, tag .. ': edge confirmed') end
        end
        eq({ ['u.lua::f@1'] = 1, ['u.lua::g@2'] = 2 }, sites, tag .. ': one occurrence per call')
    end
    local data = ts.extract(root)
    check(data, 'extract')
    data.root = root
    for _, c in ipairs(data.calls) do c.to, c.prov, c.refused, c.inferred, c.ext = nil, nil, nil, nil, nil end
    local keep = {}
    for _, e in ipairs(data.edges) do if e.kind ~= 'ref' then keep[#keep + 1] = e end end
    data.edges = keep
    ts.relink(data)
    check(data, 'relink')
    vim.fn.delete(root, 'rf')
end)

-- ── EVERY BIND MAP BELONGS TO ITS BINDER (CART-2163) ────────────────────────
-- module_alias was keyed by CART-2157; field_alias, the base resolver's bound-receiver gate and drop_overrides read the
-- same file-flat map (last write wins): a function-local `local mod = require('b')` re-pointed the file's `mod`, a
-- parameter named like an alias was refused as if bound, an inner table named like it was taken for a monkey-patch.
test('module-alias: field_alias, the bound-receiver gate and override detection read the alias of THEIR binder (CART-2163)', function ()
    if not ready() then return skip 'no lua parser' end
    local files = {
        ['a.lua'] = 'local M = {}\nfunction M.go() return 1 end\nfunction M.f() return 1 end\nreturn M\n',
        ['b.lua'] = 'local M = {}\nfunction M.go() return 2 end\nreturn M\n',
        ['z.lua'] = 'local M = {}\nfunction M.zz() return 3 end\nreturn M\n',
        ['u.lua'] = table.concat({
            "local mod = require('a')",
            'local go = mod.go',                                         -- 1: a field alias of the FILE's mod
            'local function h() return go() end',                        -- 2: a.go
            "local function g() local mod = require('b'); return mod end", -- 3: a function-local mod, required LAST
            'local function k(go) return go() end',                      -- 4: a parameter go: not the alias
            'local function p(mod) return mod.zz() end',                 -- 5: a parameter mod: not bound to a
            'local function q() return mod.zz() end',                    -- 6: the file's mod: a lacks zz
            'local function r() local mod = {}; function mod.f() end; return mod end', -- 7: an inner table mod
            'function mod.f() end',                                      -- 8: the file's mod: an override of a.f
            'return { h, g, k, p, q, r }' }, '\n') .. '\n',
    }
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    for name, src in pairs(files) do local fd = assert(io.open(root .. '/' .. name, 'w')); fd:write(src); fd:close() end
    local data = ts.extract(root)
    local function calls(tag)
        local by = {}
        for _, c in ipairs(data.calls) do if c.file == 'u.lua' then by[c.line .. ':' .. c.callee] = c end end
        eq('a.lua::M.go@1', by['2:go'].to, tag .. ': the field alias reads the file\'s mod')
        ok(by['4:go'].to ~= 'a.lua::M.go@1', tag .. ': a parameter go is not the alias: ' .. tostring(by['4:go'].to))
        eq('z.lua::M.zz@1', by['5:zz'].to, tag .. ': a parameter mod is no binding: the name join answers')
        ok(by['6:zz'].to == nil, tag .. ': the file\'s mod is bound to a, which lacks zz: refused')
    end
    calls('extract')
    data.root = root
    for _, c in ipairs(data.calls) do c.to, c.prov, c.refused, c.inferred, c.ext = nil, nil, nil, nil, nil end
    local keep = {}
    for _, e in ipairs(data.edges) do if e.kind ~= 'ref' then keep[#keep + 1] = e end end
    data.edges = keep
    ts.relink(data)
    calls('relink')
    vim.fn.delete(root, 'rf')
    local ov = {}
    for _, n in ipairs(data.nodes) do if n.file == 'u.lua' and n.name == 'mod.f' then ov[#ov + 1] = n.override or false end end
    table.sort(ov, function (x, y) return tostring(x) < tostring(y) end)
    eq({ false, true }, ov, 'only the file\'s mod.f is an override of a.f')
end)

-- ── A RETURNED LITERAL NAMES ITS EXPORTS (CART-2141) ────────────────────────
-- CART-1715 confirms a module_alias fit only when the def is a member of the file's NAMED module table (`local M = {}`
-- … `return M`). A file ending in `return { fa2 = fa2, lit = function () … end }` names each export as exactly: the key
-- is the member, the value the local def (an identifier) or the field def minted under the key (a function literal).
test('module-alias: a member of a file\'s returned table literal is confirmed; a local it does not export by that key stays ~ (CART-2141)', function ()
    if not ready() then return skip 'no lua parser' end
    local data = extract_dir {
        ['a.lua'] = 'local function fa2() return 1 end\nlocal function helper() return 2 end\nreturn { fa2 = fa2, go = helper, lit = function () return 3 end }\n',
        ['b.lua'] = 'local M = {}\nfunction M.fa2() return 9 end\nfunction M.helper() return 8 end\nreturn M\n',
        ['u.lua'] = "local A = require('a')\nlocal function u() return A.fa2(), A.lit(), A.helper() end\nreturn u\n",
        -- (a key that RENAMES: `go` is a local function here, but the module exports `helper` under go)
        ['c.lua'] = 'local function go() return 1 end\nlocal function helper() return 2 end\nreturn { go = helper, keep = go }\n',
        ['v.lua'] = "local C = require('c')\nlocal function v() return C.go() end\nreturn v\n",
    }
    local by = {}
    for _, c in ipairs(data.calls) do if c.file == 'u.lua' and c.full then by[c.full] = c end end
    eq('a.lua::fa2@0', by['A.fa2'].to); eq(nil, by['A.fa2'].inferred, 'an identifier the literal names under its key: confirmed')
    eq('a.lua::lit@2', by['A.lit'].to); eq(nil, by['A.lit'].inferred, 'a function literal under its key: confirmed')
    eq('a.lua::helper@1', by['A.helper'].to)
    eq(true, by['A.helper'].inferred, 'helper is exported only as `go`: A.helper stays the name\'s guess')
    for _, c in ipairs(data.calls) do
        if c.file == 'v.lua' and c.full == 'C.go' then
            ok(c.to == nil or c.inferred, 'C.go is helper at run time: the local named go is no confirmed fit — ' .. tostring(c.to))
        end
    end
end)
