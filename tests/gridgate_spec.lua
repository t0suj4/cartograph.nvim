-- gridgate: the combinatorial grids (tools/genmatrix.lua) minted per run and checked against their pinned census
-- (tools/gridgate.lua M.EXPECTED). Until CART-1892 nothing ran them: a pin that no gate reads goes stale silently.
-- cpp's HEAD axis (a macro in a class head, TSGAP-0007) is what makes the class-head repairs — CART-0439 in the
-- extractor, CART-0404 in expr's re-parse, CART-1891 for a macro before `class` — fail at cell mint if removed.

local root = vim.fn.fnamemodify(debug.getinfo(1, 'S').source:sub(2), ':p:h:h')

local function gate(lang)
    if not parser_available(lang) then skip('no ' .. lang .. ' parser') end
    local r = vim.system({ vim.v.progpath, '--headless', '-u', 'NONE', '-l', root .. '/tools/gridgate.lua', lang },
        { text = true, cwd = root }):wait()
    local out = (r.stdout or '') .. (r.stderr or '')
    if out:find('NO PARSER', 1, true) then skip('gridgate sees no ' .. lang .. ' parser') end
    -- (NOT CALIBRATED exits 0 too: the PASS line is the claim, not the exit code)
    ok(r.code == 0 and out:find('GRIDGATE: PASS', 1, true), out)
end

test('gridgate: the java grid matches its pinned census (CART-0405)', function () gate('java') end)
test('gridgate: the ruby grid matches its pinned census (CART-0405, CART-1889)', function () gate('ruby') end)
test('gridgate: the cpp grid, class heads included, matches its pinned census (CART-1892)', function () gate('cpp') end)

test('genmatrix: every cpp cell names its exact node and box; every head is minted (CART-1892)', function ()
    local gm = dofile(root .. '/tools/genmatrix.lua')
    local g = gm.grid('cpp')
    ok(g.strict, 'a cpp grid is looked up by exact node name: a wreck re-emerges under BARE names')
    local heads = {}
    for _, c in ipairs(g.cells) do
        heads[c.head] = (heads[c.head] or 0) + 1
        ok(c.node and c.box, c.m)
    end
    for _, h in ipairs({ 'free', 'cls', 'ool', 'exp', 'expb', 'pre', 'preb', 'tmpl', 'spec', 'inner', 'ns' }) do
        eq(441, heads[h], 'head ' .. h)
    end
    local src = g.files[g.file]
    ok(src:find('class GRID_EXPORT GridE {', 1, true) and src:find('GRID_OBJECT class GridQ : public GridBase {', 1, true),
        'the macro heads, as written')
end)
