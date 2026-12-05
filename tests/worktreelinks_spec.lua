-- CART-1617: since nvim 0.12 + nvim-treesitter `main`, parsers live in the MAIN profile's <data>/nvim/site and reach a
-- headless tool through stdpath('data')/site on the default runtimepath. A worker exports NVIM_APPNAME, which moves
-- stdpath('data'), so its tools lost every parser nvim does not bundle. `worktree.sh` links the main profile's
-- parser/ and queries/ into the worker's data dir (new / env / links), and bench.lua's bootstrap prepends the main site.
-- Everything here runs under throwaway XDG homes: no real profile is touched.

local function tmp() local d = vim.fn.tempname(); vim.fn.mkdir(d, 'p'); return d end
local REAL_SITE = vim.fn.expand('~/.local/share/nvim/site')

local function sh(cmd, env)
    local e = vim.fn.environ()
    for k, v in pairs(env or {}) do e[k] = v end
    local r = vim.system(cmd, { env = e, clear_env = true, text = true }):wait(60000)
    return r.code, (r.stdout or '') .. (r.stderr or '')
end

test('worktree.sh links: the worker\'s data dir gets the main parser/ and queries/, idempotently, never over a real dir (CART-1617)', function ()
    local data = tmp()
    vim.fn.mkdir(data .. '/nvim/site/parser', 'p'); vim.fn.mkdir(data .. '/nvim/site/queries', 'p')
    local code, out = sh({ 'bash', 'tools/worktree.sh', 'links', 'zz1617' }, { XDG_DATA_HOME = data })
    eq(0, code, out)
    local site = data .. '/cartograph-zz1617/site'
    eq(data .. '/nvim/site/parser', vim.fn.resolve(site .. '/parser'))
    eq(data .. '/nvim/site/queries', vim.fn.resolve(site .. '/queries'))
    -- again: nothing changes, nothing nested (an `ln -s` onto an existing dir would link INSIDE it)
    eq(0, (sh({ 'bash', 'tools/worktree.sh', 'links', 'zz1617' }, { XDG_DATA_HOME = data })))
    eq(0, vim.fn.isdirectory(data .. '/nvim/site/parser/parser'), 'no link was made inside the target')
    -- a worker whose site already holds a REAL parser dir keeps it
    vim.fn.mkdir(data .. '/cartograph-zz2/site/parser', 'p')
    eq(0, (sh({ 'bash', 'tools/worktree.sh', 'links', 'zz2' }, { XDG_DATA_HOME = data })))
    eq(0, vim.fn.getftype(data .. '/cartograph-zz2/site/parser') == 'link' and 1 or 0, 'the real directory is left alone')
    vim.fn.delete(data, 'rf')
end)

test('a worker\'s NVIM_APPNAME loads a NON-bundled parser through the links (CART-1617)', function ()
    if vim.fn.filereadable(REAL_SITE .. '/parser/javascript.so') ~= 1 then skip 'no installed javascript parser' end
    local home = tmp()
    local data = home .. '/share'
    vim.fn.mkdir(data .. '/nvim/site', 'p')
    vim.uv.fs_symlink(REAL_SITE .. '/parser', data .. '/nvim/site/parser')
    vim.uv.fs_symlink(REAL_SITE .. '/queries', data .. '/nvim/site/queries')
    local env = { XDG_DATA_HOME = data, XDG_CONFIG_HOME = home .. '/config', XDG_STATE_HOME = home .. '/state',
        XDG_CACHE_HOME = home .. '/cache', NVIM_APPNAME = 'cartograph-zz3' }
    local probe = { 'nvim', '--headless', '-u', 'NONE', '-i', 'NONE',
        '-c', "lua local ok, loaded = pcall(vim.treesitter.language.add, 'javascript'); io.write(tostring(ok and loaded == true))",
        '-c', 'q' }
    local _, before = sh(probe, env)
    eq('false', vim.trim(before), 'without the links the worker cannot see it (the bug)')
    eq(0, (sh({ 'bash', 'tools/worktree.sh', 'links', 'zz3' }, { XDG_DATA_HOME = data })))
    local _, after = sh(probe, env)
    eq('true', vim.trim(after), 'with them it loads')
    vim.fn.delete(home, 'rf')
end)

test('bench.bootstrap puts the MAIN profile\'s site on the runtimepath (CART-1617)', function ()
    -- (under a worker's NVIM_APPNAME, where the DEFAULT rtp holds the worker's site, not the main one's)
    local home = tmp()
    local data = home .. '/share'
    local _, out = sh({ 'nvim', '--headless', '-u', 'NONE', '-i', 'NONE', '-c',
        "lua local b = dofile('tools/bench.lua'); b.bootstrap(); io.write(vim.o.runtimepath)", '-c', 'q' },
        { XDG_DATA_HOME = data, XDG_CONFIG_HOME = home .. '/config', XDG_STATE_HOME = home .. '/state',
            XDG_CACHE_HOME = home .. '/cache', NVIM_APPNAME = 'cartograph-zz4' })
    ok(out:find(data .. '/nvim/site', 1, true), 'the main site is on the rtp: ' .. out:sub(1, 300))
    vim.fn.delete(home, 'rf')
end)
