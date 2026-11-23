-- CART-2299: the suite wrote its fixture graph caches into the USER'S cache home. Every spec that cache.save()s a
-- vim.fn.tempname() root wrote <stdpath('cache')>/cartograph/<%tmp%…>.d, wiped only when the spec passed: 80,241
-- such dirs by 2026-11-23, ~2,000 a day. tests/run.sh now points CARTOGRAPH_GRAPH_CACHE_DIR at its throwaway state
-- home and cache.path() joins under it; the processes a spec spawns inherit it.

local cache = require 'cartograph.cache'

local function under(path, dir) return path:sub(1, #dir + 1) == dir .. '/' end

test('the suite\'s graph caches land in its throwaway home, never the user\'s cache home (CART-2299)', function ()
    local real = vim.fn.stdpath('cache') .. '/cartograph'
    local base = cache.base()
    ok(vim.env.CARTOGRAPH_GRAPH_CACHE_DIR and vim.env.CARTOGRAPH_GRAPH_CACHE_DIR ~= '',
        'tests/run.sh sets CARTOGRAPH_GRAPH_CACHE_DIR (run the suite through it)')
    eq(vim.env.CARTOGRAPH_GRAPH_CACHE_DIR, base)
    ok(not under(base, real) and base ~= real, 'not the user\'s cache home: ' .. base)
    -- what a spec actually does: save a fixture root's graph, and look where it went
    local root = vim.fn.tempname()
    vim.fn.mkdir(root, 'p')
    local fd = assert(io.open(root .. '/a.lua', 'w')); fd:write('local function f() end\nreturn f\n'); fd:close()
    local dir, nroot = cache.path(root)
    cache.save(require('cartograph.providers.treesitter').extract(root))
    local landed = vim.fn.filereadable(dir .. '/manifest.bin') == 1
    local leaked = vim.fn.isdirectory(real .. '/' .. nroot:gsub('[/\\:]', '%%') .. '.d') == 1
    cache.wipe(root)
    vim.fn.delete(root, 'rf')
    ok(under(dir, base), 'the graph dir is under the throwaway base: ' .. dir)
    ok(landed, 'and the save wrote there')
    eq(false, leaked, 'nothing in the user\'s cache home')
end)

test('cache.base: CARTOGRAPH_GRAPH_CACHE_DIR when set, else stdpath(\'cache\')/cartograph (CART-2299)', function ()
    local saved = vim.env.CARTOGRAPH_GRAPH_CACHE_DIR
    local ok_, err = pcall(function ()
        vim.env.CARTOGRAPH_GRAPH_CACHE_DIR = '/elsewhere/graphs'
        eq('/elsewhere/graphs', cache.base())
        vim.env.CARTOGRAPH_GRAPH_CACHE_DIR = nil
        eq(vim.fn.stdpath('cache') .. '/cartograph', cache.base())
        vim.env.CARTOGRAPH_GRAPH_CACHE_DIR = ''
        eq(vim.fn.stdpath('cache') .. '/cartograph', cache.base(), 'an empty value is unset')
    end)
    vim.env.CARTOGRAPH_GRAPH_CACHE_DIR = saved
    assert(ok_, err)
end)
