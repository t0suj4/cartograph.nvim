-- CART-2285: a cache is the graph of a root READ THROUGH ONE STACK. The key had been the root alone, so opening the
-- root under a different stack (the plain directory vs an archive stack) was served whatever was saved last, and a
-- graph extracted from an overlay evicted the tree's cache for a world nobody could reopen. Now the manifest's
-- transport (CART-2282) is part of the identity a warm open checks against the caller's requested stack — a mismatch
-- is a cold open with the reason said — and cache.save refuses an overlay / virtual graph by name.

local ts = require 'cartograph.providers.treesitter'
local cache = require 'cartograph.cache'

local ZIP = { { kind = 'zip' }, { kind = 'disk' } }

local function root_with(files)
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    for rel, text in pairs(files) do
        local fd = assert(io.open(root .. '/' .. rel, 'w')); fd:write(text); fd:close()
    end
    return root
end

test('cache identity: a root cached through one stack is cold under another, and the open says why (CART-2285)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = root_with { ['a.lua'] = 'local M = {}\nreturn M\n' }
    cache.save(ts.extract(root, { transport = ZIP }))
    local d1, note1 = cache.open(root)
    eq(nil, d1, 'the plain directory is not served the archive stack\'s graph')
    ok(tostring(note1):find('cache built through zip%+disk, disk requested'), 'the miss is stated: ' .. tostring(note1))
    local d2 = cache.open(root, { transport = ZIP })
    ok(d2, 'the same stack opens warm')
    -- and the other way round: a directory cache is cold for an archive request
    cache.save(ts.extract(root))
    local d3, note3 = cache.open(root, { transport = ZIP })
    eq(nil, d3)
    ok(tostring(note3):find('cache built through disk, zip%+disk requested'), tostring(note3))
    ok(cache.open(root), 'and warm for the directory it was built through')
    vim.fn.delete(root, 'rf')
end)

test('cache identity: an overlay request is never warm — no overlay world is cached (CART-2285)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = root_with { ['a.lua'] = 'local M = {}\nreturn M\n' }
    cache.save(ts.extract(root))
    local over = { { kind = 'overlay', files = { [root .. '/a.lua'] = 'local M = {}\nfunction M.h() end\nreturn M\n' } }, { kind = 'disk' } }
    local d, note = cache.open(root, { transport = over })
    vim.fn.delete(root, 'rf')
    eq(nil, d, 'the directory\'s graph is not the overlay world\'s')
    ok(tostring(note):find('overlay world is never cached'), tostring(note))
end)

test('cache.save refuses an overlay or virtual graph by name, and the tree\'s cache survives it (CART-2285)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = root_with { ['a.lua'] = 'local M = {}\nreturn M\n' }
    local base = ts.extract(root)
    cache.save(base)
    local over = { { kind = 'overlay', files = { [root .. '/a.lua'] = 'local M = {}\nfunction M.h() end\nreturn M\n' } }, { kind = 'disk' } }
    local r, why = cache.save(ts.extract(root, { transport = over }))
    eq(nil, r)
    ok(tostring(why):find('OVERLAY'), 'named: ' .. tostring(why))
    local rb, whyb = cache.save_bg(ts.extract(root, { transport = over }))
    eq(nil, rb); ok(tostring(whyb):find('OVERLAY'), tostring(whyb))
    local virt = vim.deepcopy(base); virt.virtual = true
    local rv, whyv = cache.save(virt)
    eq(nil, rv); ok(tostring(whyv):find('VIRTUAL'), tostring(whyv))
    local warm = cache.open(root)
    vim.fn.delete(root, 'rf')
    ok(warm, 'the directory\'s cache is still there')
    for _, n in ipairs(warm.nodes) do ok(n.name ~= 'M.h', 'and it is the directory\'s graph, not the overlay\'s') end
end)

test('cache.graph hands its transport to the warm open as well as the extraction (CART-2285)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = root_with { ['a.lua'] = 'local M = {}\nreturn M\n' }
    local _, how1 = cache.graph(root, { transport = ZIP })
    local d2, how2 = cache.graph(root, { transport = ZIP })
    local _, how3 = cache.graph(root)
    vim.fn.delete(root, 'rf')
    eq('cold', how1)
    eq('warm', how2, 'the second run through the same stack is warm')
    eq(ZIP, d2.transport)
    eq('cold', how3, 'the plain directory is a different graph')
end)

test('cache identity holds on the index-only, streamed and streamable opens too (CART-2285)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local cfg = require 'cartograph.config'
    local root = root_with { ['a.lua'] = 'local M = {}\nreturn M\n' }
    cache.save(ts.index_only(root, { transport = ZIP }))
    local i1, inote = cache.open_index_only(root)
    eq(nil, i1); ok(tostring(inote):find('zip%+disk'), tostring(inote))
    ok(cache.open_index_only(root, { transport = ZIP }), 'index-only: the same stack is warm')
    cache.save(ts.extract(root, { transport = ZIP }))
    local saved = cfg.parallel_threshold
    cfg.parallel_threshold = 0
    local s_def, s_zip = cache.warm_streamable(root), cache.warm_streamable(root, { transport = ZIP })
    cfg.parallel_threshold = saved
    eq(false, s_def, 'not streamable under another stack')
    eq(true, s_zip, 'streamable under its own')
    local started, why = cache.open_async(root, { on_chunk = function () end, on_done = function () end })
    eq(false, started); ok(tostring(why):find('zip%+disk'), tostring(why))
    local done
    eq(true, cache.open_async(root, { on_chunk = function () end, on_done = function (d) done = d end }, { transport = ZIP }))
    vim.wait(30000, function () return done ~= nil end, 20)
    vim.fn.delete(root, 'rf')
    eq(ZIP, done and done.transport, 'the streamed warm open carries its stack')
end)
