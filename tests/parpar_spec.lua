-- CART-2140: two places the PARALLEL path kept less than inline did (matrix `par`, self and factorio).
-- 1. M.lookups — the parent-built index the id-pass workers read — counted node NAMES only, while inline's fn_unique is
--    built from `exact`, which also holds each def's altkeys (the escape aliases `T.alias = f` gives f). factorio:
--    `script.on_event(ev, BnwForce.handle_pre_surface_deleted)` registered handle_clear inline only.
-- 2. relink's callback upgrade minted its ref / reg with a LINE-ONLY site, so two calls on one line passing one callback
--    (`table.sort(a, rank); table.sort(b, rank)`) were one occurrence after relink and two inline (8 edges here).

local ts = require 'cartograph.providers.treesitter'
local atr = require 'cartograph.at'

test('lookups: a def\'s altkeys are unique names too, counted with the names (CART-2140)', function ()
    local R = { start = { line = 0, char = 0 }, ['end'] = { line = 0, char = 0 } }
    local nodes = {
        { id = 'a.lua::h@1', name = 'h', kind = 'function', file = 'a.lua', range = R, altkeys = { 'alias', 'T.alias', 'shared' } },
        { id = 'b.lua::k@1', name = 'k', kind = 'function', file = 'b.lua', range = R, altkeys = { 'shared' } },
        { id = 'c.lua::alias2@1', name = 'alias2', kind = 'function', file = 'c.lua', range = R },
    }
    local L = ts.lookups(nodes, '/x')
    eq('a.lua::h@1', L.fn_unique.h and L.fn_unique.h.id)
    eq('a.lua::h@1', L.fn_unique.alias and L.fn_unique.alias.id, 'an escape alias names its def')
    eq('a.lua::h@1', L.fn_unique['T.alias'] and L.fn_unique['T.alias'].id)
    eq(nil, L.fn_unique.shared, 'two defs answer to it: not unique')
    eq('c.lua::alias2@1', L.fn_unique.alias2.id)
    -- a narrowed index keeps an altkey it was asked for
    local N = ts.lookups(nodes, '/x', { names = { alias = true } })
    eq('a.lua::h@1', N.fn_unique.alias and N.fn_unique.alias.id)
    eq(nil, N.fn_unique.h, 'outside the narrowed set')
end)

test('relink: a callback argument\'s site is its CALL\'s range, so two calls on one line stay two occurrences (CART-2140)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    local fd = assert(io.open(root .. '/m.lua', 'w'))
    fd:write(table.concat({
        'local M = {}',
        'function M.f(a, b)',
        '    local function rank(x, y) return x < y end',
        '    table.sort(a, rank); table.sort(b, rank)',
        '    return a',
        'end',
        'return M' }, '\n') .. '\n')
    fd:close()
    local data = ts.extract(root); data.root = root
    local function sites(d)
        for _, e in ipairs(d.edges) do
            if e.kind == 'ref' and e.to == 'm.lua::rank@2' then
                local t = {}
                for _, a in ipairs(e.at) do t[#t + 1] = atr.sl(a) .. ':' .. atr.sc(a) end
                table.sort(t)
                return t
            end
        end
    end
    local inline = sites(data)
    ok(inline and #inline >= 2, vim.inspect(inline))
    -- what the parallel path hands relink: the argument unresolved again, and no edge yet
    for _, c in ipairs(data.calls) do
        for _, a in ipairs(c.argv or {}) do
            if a.k == 'func' and a.name == 'rank' then a.k, a.to, a.up = 'local', nil, nil end
        end
    end
    local keep = {}
    for _, e in ipairs(data.edges) do if not (e.kind == 'ref' and e.to == 'm.lua::rank@2') then keep[#keep + 1] = e end end
    data.edges = keep
    ts.relink(data)
    -- (relink re-derives the CALL sites; the two mention sites inside them are the id pass's, which the workers keep)
    local got = sites(data)
    eq({ '3:25', '3:4' }, got, 'two calls, two occurrences, each at its call — was one line-only `3:0`')
    for _, s in ipairs(got) do ok(vim.tbl_contains(inline, s), s .. ' is an inline site too') end
    vim.fn.delete(root, 'rf')
end)
