-- CART-0585: the suite wrote fixture journals into the user's REAL state dir — a user record nothing prunes. run.sh
-- isolates (CART-0644), but a DIRECT run of tests/run.lua only warned and went ahead: 57 fixture journals landed there
-- on 2026-11-24/25. A direct run now isolates itself. Here: a direct run of a spec that journals (textedit_spec), with
-- XDG_STATE_HOME pointed at a FAKE user state dir and none of run.sh's redirections set; the fake dir must gain nothing.
test('run.lua: a DIRECT run writes nothing into the caller\'s state dir (CART-0585)', function ()
    local cwd = vim.fn.getcwd()
    if vim.fn.filereadable(cwd .. '/tests/textedit_spec.lua') ~= 1 then skip 'textedit_spec not present' end
    local user = vim.fn.tempname() .. '-fake-user-state' -- (no isolation marker in the name)
    vim.fn.mkdir(user, 'p')
    local env = vim.fn.environ()
    for _, k in ipairs({ 'CARTOGRAPH_STAMPCACHE_DIR', 'CARTOGRAPH_PROFILE_ONDEMAND', 'CARTOGRAPH_GRAPH_CACHE_DIR', 'JOBS' }) do
        env[k] = nil
    end
    env.XDG_STATE_HOME, env.SPEC = user, 'textedit_spec'
    local r = vim.system({ 'nvim', '--headless', '-u', 'NONE', '--noplugin', '-c', 'set rtp+=' .. cwd,
        '-c', 'luafile tests/run.lua' }, { cwd = cwd, env = env, clear_env = true, text = true }):wait(300000)
    local out = (r.stdout or '') .. (r.stderr or '')
    -- (cartograph's records only: nvim's own shada is placed from the starting XDG_STATE_HOME before run.lua runs)
    local left = vim.fn.globpath(user .. '/nvim/cartograph', '**', true, true)
    if vim.fn.isdirectory(user .. '/nvim/cartograph') == 1 then table.insert(left, 1, user .. '/nvim/cartograph') end
    vim.fn.delete(user, 'rf')
    eq(0, r.code, 'the direct run passed: ' .. out:sub(-400))
    ok(out:find('passed', 1, true), 'it ran the spec: ' .. out:sub(-200))
    eq({}, left, 'no cartograph record in the caller\'s state dir')
    ok(out:find('state isolated to', 1, true), 'and it says where the state went')
end)
