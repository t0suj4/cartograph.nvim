-- CART-2132, boundary phase 2 (user-approved 2026-11-17): the BOUNDARY is the reindex unit. A polyglot root whose
-- boundaries changed was a whole-root cold miss; now exactly the files whose (runtime, stamp) changed re-extract on the
-- warm path, and the result must equal a cold extract under the new boundaries, item for item.

local ts    = require 'cartograph.providers.treesitter'
local cache = require 'cartograph.cache'
local pm    = require 'cartograph.spec.profile'

local MONO = {
    ['srv/rebar.config'] = '{deps, []}.\n',
    ['srv/src/srv.erl'] = '-module(srv).\n-export([go/0]).\ngo() -> lists:reverse([1]).\n',
    ['web/package.json'] = '{ "name": "web", "version": "1.0.0" }\n',
    ['web/src/app.js'] = 'function main() { return JSON.stringify({}); }\nfunction other() { return main(); }\n',
    ['tools/run.js'] = 'function go() { return JSON.parse("1"); }\n',
    ['README.md'] = 'x\n',
}
local function tree(files)
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    for rel, text in pairs(files) do
        vim.fn.mkdir(vim.fn.fnamemodify(root .. '/' .. rel, ':h'), 'p')
        local fd = assert(io.open(root .. '/' .. rel, 'w')); fd:write(text); fd:close()
    end
    return root
end
local function put(root, rel, text)
    vim.fn.mkdir(vim.fn.fnamemodify(root .. '/' .. rel, ':h'), 'p')
    local fd = assert(io.open(root .. '/' .. rel, 'w')); fd:write(text); fd:close()
end
-- the graph as items: calls with their resolution, nodes, edges (sorted)
local function items(data)
    local out = {}
    for _, c in ipairs(data.calls) do
        out[#out + 1] = table.concat({ 'C', c.file, c.line, tostring(c.full or c.callee), tostring(c.to),
            tostring(c.refused and c.refused.rule), tostring(c.prov), tostring(c.inferred) }, '|')
    end
    for _, n in ipairs(data.nodes) do out[#out + 1] = 'N|' .. n.id .. '|' .. tostring(n.kind) end
    for _, e in ipairs(data.edges) do out[#out + 1] = table.concat({ 'E', e.from, e.to, e.kind }, '|') end
    table.sort(out)
    return out
end
local function cold(root) local d = ts.extract(root); d.root = root; return d end
local function warm_equals_cold(root, how)
    local data, note = cache.open(root)
    ok(data, how .. ': a warm open, not a miss: ' .. tostring(note))
    ok(note and note:find('boundaries changed', 1, true), how .. ': ' .. tostring(note))
    eq(items(cold(root)), items(data), how .. ': the warm graph equals a cold extract under the new boundaries')
    local again, note2 = cache.open(root)
    ok(again and note2 and note2:find('unchanged', 1, true), how .. ': a second open re-extracts nothing: ' .. tostring(note2))
    return note
end

test('boundary cache: a boundary ADDED re-extracts only the files it now covers, warm, equal to cold (CART-2132)', function ()
    if not (parser_available('erlang') and parser_available('javascript')) then skip 'no erlang / javascript parser' end
    local root = tree(MONO)
    cache.save(cold(root))
    put(root, 'tools/package.json', '{ "name": "tools" }\n') -- tools/run.js: no profile -> node
    local data, note = cache.open(root)
    ok(note and note:find('1 file(s) under a new profile', 1, true), 'exactly tools/run.js: ' .. tostring(note))
    eq(items(cold(root)), items(data), 'the warm graph equals a cold extract under the new boundaries')
    -- graph_info's one info line (the design's only visibility)
    local store = require 'cartograph.store'
    store.ingest(data)
    local found
    for _, n in ipairs(require('cartograph.agent').answer(store, 'graph_info', {}).notes or {}) do
        if n.kind == 'boundary-reindex' then found = n end
    end
    eq(1, found and found.evidence.files, vim.inspect(found))
    local again, note2 = cache.open(root)
    ok(again and note2:find('unchanged', 1, true), 'a second open re-extracts nothing: ' .. tostring(note2))
    vim.fn.delete(root, 'rf')
end)

test('boundary cache: the STREAMED open takes the same per-boundary path (CART-2132)', function ()
    if not (parser_available('erlang') and parser_available('javascript')) then skip 'no erlang / javascript parser' end
    local root = tree(MONO)
    cache.save(cold(root))
    put(root, 'tools/package.json', '{ "name": "tools" }\n')
    local done, note
    local went = cache.open_async(root, { on_done = function (d, n) done, note = d, n end })
    ok(went, 'warm, streamed')
    vim.wait(60000, function () return done ~= nil end, 20)
    ok(done, 'finished')
    ok(note and note:find('boundaries changed: 1 file', 1, true), tostring(note))
    eq(items(cold(root)), items(done), 'streamed warm equals cold')
    vim.fn.delete(root, 'rf')
end)

test('boundary cache: a boundary REMOVED re-extracts its files, warm, equal to cold (CART-2132)', function ()
    if not (parser_available('erlang') and parser_available('javascript')) then skip 'no erlang / javascript parser' end
    local root = tree(MONO)
    cache.save(cold(root))
    vim.fn.delete(root .. '/web/package.json') -- web/src/app.js: node -> no profile
    local note = warm_equals_cold(root, 'removed')
    ok(note:find('1 file(s) under a new profile', 1, true), 'exactly web/src/app.js: ' .. note)
    vim.fn.delete(root, 'rf')
end)

test('boundary cache: a profile STAMP moved is still a whole miss — every profile artifact is in the global key (CART-2132)', function ()
    -- (spec/profile registers EVERY shipped profile's stamp as a validity contributor, so an artifact change invalidates
    -- every cached graph before boundaries are consulted. Phase 2 reindexes per boundary for STRUCTURE changes — a marker
    -- added or removed, a file under another boundary; narrowing the global profile key is not part of it)
    if not (parser_available('erlang') and parser_available('javascript')) then skip 'no erlang / javascript parser' end
    local root = tree(MONO)
    cache.save(cold(root))
    local real = pm.stamp_of
    pm.stamp_of = function (rt) if rt == 'otp' then return 'otp-moved' end return real(rt) end
    local okr, err = pcall(function ()
        local data = cache.open(root)
        eq(nil, data, 'a whole miss, by the global artifact gate')
    end)
    pm.stamp_of = real
    assert(okr, err)
    vim.fn.delete(root, 'rf')
end)

test('boundary cache: a TRIVIAL root is untouched — no boundaries in its manifest, a profile change is still a whole miss (CART-2132)', function ()
    if not parser_available('erlang') then skip 'no erlang parser' end
    local root = tree({ ['rebar.config'] = '{deps, []}.\n', ['src/m.erl'] = '-module(m).\n' })
    local d = cold(root)
    eq(nil, d.profiles, 'trivial: no boundary structure')
    cache.save(d)
    eq(nil, cache._rebound_plan({ profiles = nil, stamps = {} }, root), 'no plan for a trivial root')
    vim.fn.delete(root, 'rf')
end)
