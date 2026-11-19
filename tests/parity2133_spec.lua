-- CART-2133: two places where a warm graph differed from a cold extract of the same tree (brotardcast).
--  1. a CACHE ROUND TRIP dropped an import into an UNPARSED module (a bundle by line length): the cache filed unparsed
--     modules with the session-live synthetic families and dropped every edge touching one — but only the node rides
--     the manifest; the importer's edge into it is extraction data nothing re-derives.
--  2. a REFRESH doubled a registration: the id pass at global scope runs after relink's dedupe_reg and minted its `reg`
--     copy (anchored at the call) beside the mention scan's (anchored at the argument).

local ts    = require 'cartograph.providers.treesitter'
local store = require 'cartograph.store'

local function tree(files)
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    for rel, text in pairs(files) do local fd = assert(io.open(root .. '/' .. rel, 'w')); fd:write(text); fd:close() end
    return root
end

test('cache: an import into an unparsed (bundle) module survives a save and a warm load (CART-2133)', function ()
    if not parser_available('javascript') then skip 'no javascript parser' end
    local root = tree({
        ['utils.js'] = "import { RE } from './regexes.js';\nimport { K } from './constants.js';\nexport function f(s) { return RE.test(s) && K; }\n",
        -- (a line no human wrote: the extractor reads the file as a BUNDLE, an unparsed module)
        ['regexes.js'] = 'export const RE = /' .. string.rep('a|', 3000) .. 'b/;\n',
        ['constants.js'] = 'export const K = 1;\n',
    })
    local function imps(d)
        local out = {}
        for _, e in ipairs(d.edges) do if e.kind == 'import' then out[#out + 1] = e.from .. '>' .. e.to end end
        table.sort(out)
        return out
    end
    local cache = require 'cartograph.cache'
    local saved = vim.env.XDG_CACHE_HOME
    vim.env.XDG_CACHE_HOME = vim.fn.tempname()
    local cold = ts.extract(root); cold.root = root
    local unparsed
    for _, n in ipairs(cold.nodes) do if n.file == 'regexes.js' and n.kind == 'module' then unparsed = n.unparsed end end
    eq(true, unparsed, 'the fixture is a bundle')
    eq({ 'utils.js>constants.js', 'utils.js>regexes.js' }, imps(cold))
    cache.save(cold)
    local warm = cache.load(root)
    ok(warm, 'the cache loads')
    eq(imps(cold), imps(warm), 'the import into the bundle survives the round trip')
    vim.fn.delete(vim.env.XDG_CACHE_HOME, 'rf')
    vim.env.XDG_CACHE_HOME = saved
    vim.fn.delete(root, 'rf')
end)

test('refresh: a refreshed file keeps ONE record per registration, as a cold extract does (CART-2133)', function ()
    if not parser_available('javascript') then skip 'no javascript parser' end
    local SRC = table.concat({
        'function grab(m) { return m; }',
        'function put(m) { return m; }',
        'const api = { listen: { on: function (e, f) { return f; } } };',
        "api.listen.on('MAMResult', grab);",
        "const room = { messages: { on: function (e, f) { return f; } } };",
        "room.messages.on('add', put);",
        '' }, '\n')
    local root = tree({ ['h.js'] = SRC })
    local function regs(d)
        local out = {}
        for _, e in ipairs(d.edges) do if e.kind == 'reg' then out[#out + 1] = e.from .. '>' .. e.to .. '#' .. #(e.at or {}) end end
        table.sort(out)
        return out
    end
    local data = ts.extract(root); data.root = root
    store.ingest(data)
    local fd = assert(io.open(root .. '/h.js', 'a')); fd:write('// touched\n'); fd:close()
    require('cartograph.refresh').files({ 'h.js' })
    local cold = ts.extract(root)
    ok(#regs(cold) > 0, 'the fixture registers: ' .. vim.inspect(regs(cold)))
    eq(regs(cold), regs(store.data), 'one record per registration after the refresh')
    vim.fn.delete(root, 'rf')
end)
