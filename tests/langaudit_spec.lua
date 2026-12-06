-- tools/langaudit.lua is the pre-commit's LANGUAGE FENCE, and its correctness lives in its own SELFTEST (a planted
-- positive per oracle, the silent shapes beside it): the audit refuses to report when the selftest fails. Nothing ran
-- that selftest outside the hook, so a mutant of an oracle could not be caught by the suite (CART-0451, which added
-- oracle 4 — node-type TABLE entries in none of the declared grammars — under a ratchet).
test('langaudit: the selftest passes and the tree is within the fence, oracle 4 ratchet included (CART-0451)', function ()
    local out = vim.fn.system({ vim.v.progpath, '--headless', '-u', 'NONE', '-l', 'tools/langaudit.lua' })
    local code = vim.v.shell_error
    ok(out:find('langaudit SELFTEST', 1, true), 'the audit ran: ' .. out:sub(1, 200))
    ok(not out:find('SELFTEST FAILED', 1, true), out:match('langaudit SELFTEST.-\n\n') or out:sub(1, 600))
    ok(out:find('(oracle 4)', 1, true), 'oracle 4 reported its section')
    eq(0, code, out:sub(-600))
end)

test('langaudit: one stale table entry over the ratchet FAILS the run, on the real tree (CART-0451)', function ()
    local out = vim.fn.system({ vim.v.progpath, '--headless', '-u', 'NONE', '-l', 'tools/langaudit.lua' })
    local n = tonumber(out:match('%(oracle 4%) — (%d+) %(ratchet'))
    ok(n and n > 0, 'the tree has stale entries to count: ' .. tostring(n))
    out = vim.fn.system({ vim.v.progpath, '--headless', '-u', 'NONE', '-l', 'tools/langaudit.lua',
        '--table-ratchet', tostring(n - 1) })
    eq(1, vim.v.shell_error, 'a count over the ratchet fails')
    ok(out:find(('%d stale table entr(ies) against a ratchet of %d'):format(n, n - 1), 1, true), out:sub(-300))
end)
