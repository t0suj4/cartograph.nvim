-- CART-2294: shapes.profiles_below descended only entries whose RAW type was 'directory', so a symlinked directory
-- (type 'link') was never probed. The symlink-assembled factorio corpus (~/work/factorio-mods: every mod a link) had
-- its files extracted — list_files follows a link that leaves the root — and none of its mods' markers seen: no
-- boundary, no lua-factorio profile (the single-mod `se` corpus always had one). The walk now asks the substrate
-- what an entry is, as list_files does: a link out of the root is followed, an internal alias skipped, two aliases of
-- one real directory probed once.

local shapes = require 'cartograph.shapes'

local function w(path, text)
    vim.fn.mkdir(vim.fs.dirname(path), 'p')
    local fd = assert(io.open(path, 'w')); fd:write(text); fd:close()
end

local function mod(dir, name)
    w(dir .. '/info.json', '{"name":"' .. name .. '","version":"1.0.0"}')
    w(dir .. '/control.lua', 'local function on_tick() game.print("' .. name .. '") end\n'
        .. 'script.on_event(defines.events.on_tick, on_tick)\n')
end

-- a corpus root of LINKS to mods that live elsewhere, plus an internal alias and a second alias of one mod
local function fixture()
    local d = vim.fn.tempname()
    mod(d .. '/store/alpha_1.0.0', 'alpha')
    mod(d .. '/store/beta_2.0.0', 'beta')
    vim.fn.mkdir(d .. '/corpus', 'p')
    assert(vim.uv.fs_symlink(d .. '/store/alpha_1.0.0', d .. '/corpus/alpha'))
    assert(vim.uv.fs_symlink(d .. '/store/beta_2.0.0', d .. '/corpus/beta'))
    assert(vim.uv.fs_symlink(d .. '/store/beta_2.0.0', d .. '/corpus/beta-again')) -- a second alias, outside
    mod(d .. '/corpus/gamma', 'gamma')                                                -- a real directory
    assert(vim.uv.fs_symlink(d .. '/corpus/gamma', d .. '/corpus/gamma-alias'))     -- an INTERNAL alias
    return d
end

test('profiles_below follows a symlinked directory out of the root, skips an internal alias, probes a real dir once (CART-2294)', function ()
    local d = fixture()
    local got = {}
    for _, r in ipairs(shapes.profiles_below(d .. '/corpus', 2)) do got[#got + 1] = r.dir .. '=' .. r.profile end
    vim.fn.delete(d, 'rf')
    eq({ 'alpha=lua-factorio', 'beta=lua-factorio', 'gamma=lua-factorio' }, got)
end)

test('a symlink-assembled multi-mod root extracts with per-mod lua-factorio boundaries (CART-2294)', function ()
    if not pcall(vim.treesitter.language.add, 'lua') then skip 'no lua parser' end
    local d = fixture()
    local data = require('cartograph.providers.treesitter').extract(d .. '/corpus')
    vim.fn.delete(d, 'rf')
    eq('lua-factorio', data.profile)
    local dirs = {}
    for _, b in ipairs((data.profiles or {}).list or {}) do
        if b.dir ~= '' then dirs[#dirs + 1] = b.dir .. '=' .. tostring(b.langs.lua) end
    end
    table.sort(dirs)
    eq({ 'alpha=lua-factorio', 'beta=lua-factorio', 'gamma=lua-factorio' }, dirs)
    local stdlib = 0
    for _, c in ipairs(data.calls) do
        if c.file == 'alpha/control.lua' and type(c.ext) == 'table' and c.ext.why == 'stdlib' then stdlib = stdlib + 1 end
    end
    local resolved = false
    for _, c in ipairs(data.calls) do
        if c.file == 'alpha/control.lua' and tostring(c.to):match('^lua%-factorio::') then resolved = true end
    end
    ok(resolved or stdlib > 0, 'a Factorio API call in a LINKED mod classifies against the profile')
end)
