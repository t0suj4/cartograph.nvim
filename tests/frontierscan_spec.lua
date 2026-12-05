-- CART-1394: the unparsed-files frontier closes by BYTES for every NAME-shaped question, not only `mentions` (CART-1386).
-- cartograph.frontierscan is that scan, shared: v_mentions reads it, and alibi (edges_callers' absence) now asks it —
-- the mention index holds PARSED files only, so a caller inside a vendored bundle was invisible to the callers answer.
local ts = require 'cartograph.providers.treesitter'
local store = require 'cartograph.store'
local lint = require 'cartograph.lint'
local FS = require 'cartograph.frontierscan'

local function tree(files)
    local root = vim.fn.tempname()
    for rel, text in pairs(files) do
        vim.fn.mkdir(vim.fn.fnamemodify(root .. '/' .. rel, ':h'), 'p')
        local fd = assert(io.open(root .. '/' .. rel, 'wb')); fd:write(text); fd:close()
    end
    local d = ts.extract(root)
    d.root = root
    store.ingest(d)
    return root
end

local MOD = 'local M = {}\nfunction M.in_bundle() return 1 end\nfunction M.nowhere_else() return 2 end\nreturn M\n'
local APP = 'function start() { return 1 }\n'
local BUNDLE = '!function(){var a=window.in_bundle||0;a.x=1}();\n'

test('frontierscan: a name in an unparsed file\'s bytes is a hit; a name in none is not; an unreadable file is named (CART-1394)', function ()
    if not (parser_available('lua') and parser_available('javascript')) then skip 'no lua / javascript parser' end
    local root = tree({ ['lua/m.lua'] = MOD, ['web/app.js'] = APP, ['web/lib.min.js'] = BUNDLE, ['web/u16.min.js'] = 'a\0b\0c\0\n' })
    local unparsed = 0
    for _, n in ipairs(store.data.nodes) do if n.kind == 'module' and n.unparsed then unparsed = unparsed + 1 end end
    ok(unparsed >= 2, 'the fixture holds unparsed modules: ' .. unparsed)
    local s1 = FS.scan(store, 'in_bundle')
    eq({ 'web/lib.min.js' }, s1.hits)
    eq({ 'web/u16.min.js' }, s1.unread, 'a NUL byte: not the text, named rather than guessed clean')
    eq({}, FS.scan(store, 'nowhere_else').hits)
    eq({ 'web/lib.min.js' }, FS.scan(store, 'window.in_bundle').hits, 'a dotted name is scanned by its pattern')
    eq({ 'web/lib.min.js', 'web/u16.min.js' }, FS.scan(store, 'in_bundle', 1).unread, 'a cap below their size: both unread')
    vim.fn.delete(root, 'rf')
end)

test('alibi: a definition whose name occurs in an UNPARSED file is a frontier naming it; one in no byte is not (CART-1394)', function ()
    if not (parser_available('lua') and parser_available('javascript')) then skip 'no lua / javascript parser' end
    local root = tree({ ['lua/m.lua'] = MOD, ['web/app.js'] = APP, ['web/lib.min.js'] = BUNDLE })
    local ctx = lint.alibi(store)
    local function kinds(name)
        for _, n in ipairs(store.data.nodes) do
            if n.name == name then
                local out = {}
                for _, b in ipairs(ctx(n).blockers or {}) do out[b.kind] = b end
                return out
            end
        end
    end
    local hit = kinds('M.in_bundle')['name-in-unparsed-file']
    ok(hit, 'the bundle names it: a frontier, not silence')
    eq({ 'web/lib.min.js' }, hit.evidence.files)
    eq(nil, kinds('M.nowhere_else')['name-in-unparsed-file'], 'a name in no unparsed byte: closed')
    eq(nil, kinds('M.nowhere_else')['unparsed-unreadable'])
    vim.fn.delete(root, 'rf')
    -- an unparsed file the scan cannot read keeps the question open for EVERY name, and says which file
    local root2 = tree({ ['lua/m.lua'] = MOD, ['web/app.js'] = APP, ['web/u16.min.js'] = 'a\0b\0c\0\n' })
    ctx = lint.alibi(store)
    local un = kinds('M.nowhere_else')['unparsed-unreadable']
    ok(un, 'a NUL-byte bundle: unreadable, named')
    eq({ 'web/u16.min.js' }, un.evidence.files)
    vim.fn.delete(root2, 'rf')
end)
