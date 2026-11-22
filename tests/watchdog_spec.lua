-- CART-2248: a gate whose extract spins is not stopped by `timeout` (SIGTERM) — nvim handles SIGTERM in its event loop,
-- which a busy Lua call never returns to — and the openfirmware gate ran 9 h. bench.watchdog puts the wall-clock limit
-- OUTSIDE the process. Each case runs a child nvim, so the suite's own process is never the one watched.

local REPO = vim.fn.getcwd()
local NVIM = vim.v.progpath

local function child(lua, env)
    local f = vim.fn.tempname() .. '.lua'
    local fd = assert(io.open(f, 'w')); fd:write(lua); fd:close()
    local t0 = vim.uv.hrtime()
    local proc = vim.system({ NVIM, '--headless', '-u', 'NONE', '-l', f }, { text = true, env = env })
    return proc, t0, f
end
local function busy(arm) -- a child that spins in Lua forever, the watchdog armed first when `arm` is given
    return child(([[
local bench = dofile(%q)
%s
io.stdout:write('spinning\n'); io.stdout:flush()
local x = 0
while true do x = x + 1 end
]]):format(REPO .. '/tools/bench.lua', arm or ''))
end
local function alive(pid) return vim.uv.kill(pid, 0) == 0 end

test('watchdog: the premise — a spinning nvim does NOT stop on SIGTERM, only on SIGKILL (CART-2248)', function ()
    local proc = busy()
    vim.wait(3000, function () return false end, 100) -- (let it start spinning)
    vim.uv.kill(proc.pid, 'sigterm')
    vim.wait(1500, function () return false end, 100)
    ok(alive(proc.pid), 'still running 1.5 s after SIGTERM: this is why the limit has to KILL')
    vim.uv.kill(proc.pid, 'sigkill')
    local r = proc:wait(5000)
    eq(9, r.signal)
end)

test('watchdog: past its budget the watched process is KILLED from outside, and says why (CART-2248)', function ()
    local proc, t0 = busy("bench.watchdog(2, 'gate spin')")
    local r = proc:wait(20000)
    local secs = (vim.uv.hrtime() - t0) / 1e9
    eq(9, r.signal, 'SIGKILL: ' .. vim.inspect(r))
    ok(secs < 15, ('killed near its 2 s budget, not left to spin: %.1f s'):format(secs))
    ok((r.stderr or ''):find('gate spin: wall%-clock budget of 2s exceeded'), 'the reason is on stderr: ' .. tostring(r.stderr))
end)

test('watchdog: a process that finishes in time is left alone, and the watchdog goes with it (CART-2248)', function ()
    local proc = child(([[
local bench = dofile(%q)
bench.watchdog(30, 'quick')
io.stdout:write(tostring(vim.uv.os_getpid()) .. '\n')
]]):format(REPO .. '/tools/bench.lua'))
    local r = proc:wait(20000)
    eq(0, r.code); eq(0, r.signal)
    ok(not (r.stderr or ''):find('wall%-clock budget'), 'nothing was killed or claimed: ' .. tostring(r.stderr))
    local pid = tonumber(vim.trim(r.stdout or ''))
    ok(pid, 'the child printed its pid')
    -- (the watchdog's tail watches that pid: it must end once the pid is gone, not sit out its 30 s)
    local lingering = true
    vim.wait(5000, function ()
        local out = vim.fn.system({ 'pgrep', '-f', 'tail --pid=' .. pid .. ' ' })
        lingering = vim.trim(out) ~= ''
        return not lingering
    end, 200)
    ok(not lingering, 'no watchdog left behind for a finished process')
end)

test('watchdog: a process that ends just inside a 1 s budget is never claimed or killed afterwards (CART-2248)', function ()
    -- (tail polls --pid, so the limit can expire a moment AFTER the exit: the kill must re-check the process first)
    for _ = 1, 3 do
        local proc = child(([[
local bench = dofile(%q)
bench.watchdog(1, 'edge')
local t = vim.uv.hrtime(); while (vim.uv.hrtime() - t) < 0.85e9 do end
]]):format(REPO .. '/tools/bench.lua'))
        local r = proc:wait(20000)
        eq(0, r.signal, 'it finished on its own')
        vim.wait(2500, function () return false end, 100) -- (the watchdog's moment comes and goes)
        ok(not (r.stderr or ''):find('wall%-clock budget'), 'no claim about a process that finished: ' .. tostring(r.stderr))
    end
end)

test('watchdog: a watcher that cannot watch (its tail fails at once) never kills a healthy process (CART-2248)', function ()
    local bin = vim.fn.tempname(); vim.fn.mkdir(bin, 'p')
    local fd = assert(io.open(bin .. '/tail', 'w')); fd:write('#!/bin/sh\nexit 1\n'); fd:close()
    vim.uv.fs_chmod(bin .. '/tail', tonumber('755', 8))
    local proc = child(([[
local bench = dofile(%q)
bench.watchdog(5, 'blind')
vim.uv.sleep(1500)
]]):format(REPO .. '/tools/bench.lua'), { PATH = bin .. ':' .. vim.env.PATH })
    local r = proc:wait(20000)
    eq(0, r.signal, 'only the 124 of an EXPIRED limit kills: ' .. tostring(r.stderr))
    eq(0, r.code)
    vim.fn.delete(bin, 'rf')
end)

test('watchdog: no budget is no watchdog; the gate and the quick gate arm one on their command-line path (CART-2248)', function ()
    local bench = dofile(REPO .. '/tools/bench.lua')
    eq('function', type(bench.watchdog(0))); eq('function', type(bench.watchdog(nil)))
    local function src(p) local fd = assert(io.open(REPO .. '/' .. p)); local s = fd:read('a'); fd:close(); return s end
    local gate = src('tools/gate.lua')
    ok(gate:find("\nbench%.watchdog%(timeout or corpus%.gate_timeout_s or GATE_TIMEOUT_S, 'gate ' %.%. name%)\n"),
        'gate.lua arms the watchdog with --timeout / the corpus budget / the default')
    ok(gate:find("if arg%[i%] == '%-%-timeout' then timeout = tonumber%(arg%[i %+ 1%]%) end"), 'gate.lua reads --timeout')
    local qg = src('tools/quickgate.lua')
    local main = qg:match('if not pcall%(debug%.getlocal, 4, 1%) then(.-)\nend\nreturn M')
    ok(main and main:find("watchdog%(M%.TIMEOUT_S, 'quickgate'%)"), 'the quick gate arms it on its MAIN path only (a dofile from a spec must not)')
end)
