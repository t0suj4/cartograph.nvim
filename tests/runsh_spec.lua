-- CART-0980: `tests/run.sh foo` ran the WHOLE suite — the word was dropped, and the output looked like a filtered run.
-- run.sh now refuses a positional argument by name and points at SPEC. Each nested run below also sets SPEC to a name
-- that matches no spec file, so if the refusal ever regresses the inner run stops at once on that instead of running
-- the suite inside the suite.
local NONE = '__no_such_spec_cart0980'

local function run(args)
    local cmd = { 'bash', 'tests/run.sh' }
    for _, a in ipairs(args) do cmd[#cmd + 1] = a end
    local env = vim.fn.environ()
    env.SPEC = NONE
    local r = vim.system(cmd, { env = env, text = true, clear_env = true }):wait(120000)
    return r.code, (r.stdout or '') .. (r.stderr or '')
end

test('run.sh: a positional argument is refused by name and the message names SPEC (CART-0980)', function ()
    local code, out = run({ 'agentwrite' })
    eq(2, code, out)
    ok(out:find('takes no arguments', 1, true), out)
    ok(out:find('SPEC=agentwrite_spec tests/run.sh', 1, true), 'the suggestion is the filter that works: ' .. out)
    local _, out2 = run({ 'tests/foo_spec.lua' })
    ok(out2:find('SPEC=foo_spec tests/run.sh', 1, true), 'a path is reduced to its basename: ' .. out2)
end)

test('run.sh: with no argument, SPEC still selects (the refusal does not touch the filter) (CART-0980)', function ()
    local code, out = run({})
    ok(code ~= 0 and out:find('SPEC names no spec file', 1, true), 'reached the SPEC filter: ' .. out)
    ok(not out:find('takes no arguments', 1, true), out)
end)
