-- tools/matrix.lua's ENFORCED per-row memory cap (CART-2151).
--
-- --mem-mb was an ADMISSION budget only: a row bigger than it ran alone with no RSS limit (v8 reached 4.8 GB under
-- `--mem-mb 3000`). --cap-mb M (implied by --mem-mb M) runs each row in a systemd cgroup scope with MemoryMax=M, and
-- a row the kernel kills there renders CAPPED (witnessed by the unit's Result=oom-kill), never retried. These pin
-- the three outcomes: a row over the cap is CAPPED, the same row under a real cap runs, and a machine that cannot
-- create a scope REFUSES rather than running uncapped.

local function scope_ok()
    local r = vim.system({ 'systemd-run', '--user', '--scope', '-q', '-p', 'MemoryMax=1G', 'true' }):wait(30000)
    return r.code == 0
end

local function run(args, env)
    local cmd = { vim.v.progpath, '--headless', '-u', 'NONE', '-l', repo('tools/matrix.lua') }
    vim.list_extend(cmd, args)
    local r = vim.system(cmd, { text = true, cwd = repo(), env = env }):wait(120000)
    return r.code, (r.stdout or '') .. (r.stderr or '')
end

local function corpus()
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    local fd = assert(io.open(root .. '/a.lua', 'w'))
    fd:write('local function f(x) return x end\nreturn f(1)\n'); fd:close()
    return root
end

test('matrix --cap-mb: a row over the cap is CAPPED (cgroup oom-kill), not retried, exit 3', function ()
    local okp, have = pcall(scope_ok)
    if not okp or not have then skip 'no systemd user scope on this machine' end
    local root = corpus()
    -- (1 MiB, not 5: the row's own charged peak is near 5 MiB, since nvim's file pages sit in page cache charged to
    -- another cgroup, so a 5 MiB cap killed it in 1 of 3 runs and otherwise let it finish: CART-2276. 1 MiB: 10/10)
    local code, out = run({ root, '--cols', 'counts', '--jobs', '1', '--cap-mb', '1' })
    eq(3, code, out)
    ok(out:find('CAPPED', 1, true), 'the row renders CAPPED: ' .. out)
    ok(out:find('Result=oom-kill', 1, true), 'the cause is the cap, witnessed: ' .. out)
    ok(not out:find('[retry]', 1, true), 'a cap kill is deterministic, never retried: ' .. out)
    -- (the other side: the same row under a real cap runs, and the header says it is capped)
    code, out = run({ root, '--cols', 'counts', '--jobs', '1', '--mem-mb', '2861' })
    ok(code == 0 or code == 2, 'the row runs under a real cap: ' .. out)
    ok(out:find('cap 2861 MiB/row (cgroup)', 1, true), '--mem-mb implies the cap: ' .. out)
    ok(not out:find('CAPPED', 1, true), out)
    -- no unit is left behind, failed or not
    local left = vim.system({ 'systemctl', '--user', 'list-units', '--all', '--no-legend', 'cartograph-matrix-*' },
        { text = true }):wait(30000)
    eq('', vim.trim(left.stdout or ''), 'scope units left behind')
    vim.fn.delete(root, 'rf')
end)

test('matrix --cap-mb: no scope can be created → the sweep REFUSES (exit 2) instead of running uncapped', function ()
    local bin = vim.fn.tempname(); vim.fn.mkdir(bin, 'p')
    local fd = assert(io.open(bin .. '/systemd-run', 'w'))
    fd:write('#!/bin/sh\necho "Failed to connect to bus" >&2\nexit 1\n'); fd:close()
    vim.uv.fs_chmod(bin .. '/systemd-run', 493)
    local root = corpus()
    local env = { PATH = bin .. ':' .. vim.env.PATH }
    local code, out = run({ root, '--cols', 'counts', '--cap-mb', '2861' }, env)
    eq(2, code, out)
    ok(out:find('refusing to run UNCAPPED', 1, true), out)
    ok(not out:find('@@MATRIX', 1, true) and not out:find('[1/1]', 1, true), 'no row ran: ' .. out)
    -- (the other side: --cap-mb 0 runs, uncapped and saying so)
    code, out = run({ root, '--cols', 'counts', '--cap-mb', '0' }, env)
    ok(code == 0 or code == 2, out)
    ok(out:find('NO memory cap', 1, true), out)
    vim.fn.delete(root, 'rf'); vim.fn.delete(bin, 'rf')
end)

test('matrix row / par child: started under a parent that is already gone, it exits at once (CART-2151)', function ()
    -- (the race PR_SET_PDEATHSIG cannot close: the parent died before the prctl. A child handed a --parent that is no
    -- longer its parent leaves without extracting; the same child with its real parent runs — both sides pinned)
    local root = corpus()
    local tmp = vim.fn.tempname()
    local cmd = { vim.v.progpath, '--headless', '-u', 'NONE', '-l', repo('tools/matrix.lua'), root, '--par-dump', tmp }
    local gone = vim.list_extend(vim.deepcopy(cmd), { '--parent', '1' })
    local r = vim.system(gone, { text = true, cwd = repo() }):wait(60000)
    eq(1, r.code, (r.stdout or '') .. (r.stderr or ''))
    eq(0, vim.fn.filereadable(tmp), 'an orphan-at-birth child wrote no dump')
    local mine = vim.list_extend(vim.deepcopy(cmd), { '--parent', tostring(vim.uv.os_getpid()) })
    r = vim.system(mine, { text = true, cwd = repo() }):wait(60000)
    ok((r.stdout or ''):find('@@PAR OK', 1, true), 'with its real parent it runs: ' .. (r.stdout or '') .. (r.stderr or ''))
    vim.fn.delete(tmp); vim.fn.delete(root, 'rf')
end)
