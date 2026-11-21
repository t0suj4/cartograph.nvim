-- THE QUICK PINNED GATES AT EVERY COMMIT (CART-2240): tools/quickgate.lua picks the pinned corpora whose source is at
-- most 1 MB (derived, never listed), holds each to its pin, and holds a KNOWN-red one to the counts its `red` entry
-- records, so a red gate cannot drift further unnoticed either. The pre-commit hook runs it.

local qg = dofile(vim.fn.getcwd() .. '/tools/quickgate.lua')

test('quickgate: the quick set is every PINNED corpus present on this machine at most the size limit, sorted (CART-2240)', function ()
    local reg = {
        big = { root = '/b', expected = { refs = 1 } },
        small = { root = '/s', expected = { refs = 1 } },
        tiny = { root = '/t', expected = { nodes = 2 } },
        unpinned = { root = '/u' },
        absent = { root = '/a', expected = { refs = 1 } },
        rootless = { expected = { refs = 1 } },
    }
    local sizes = { ['/b'] = 2000, ['/s'] = 1000, ['/t'] = 10, ['/u'] = 1 } -- /a: not on this machine
    local seen = {}
    local got = qg.select(reg, 1000, function (name, c) seen[name] = true; return sizes[c.root] end)
    eq({ 'small', 'tiny' }, got)
    eq(nil, seen.unpinned, 'an unpinned corpus is never even measured')
end)

test('quickgate: a pinned corpus passes at its pin; a known-red one only at its recorded red counts (CART-2240)', function ()
    local pinned = { expected = { refs = 10, nodes = 5 } }
    eq(true, (qg.verdict(pinned, 10, 5)))
    eq(false, (qg.verdict(pinned, 9, 5)), 'a drift from the pin fails: the nio case')
    eq(false, (qg.verdict(pinned, 10, 6)), 'nodes too')
    local red = { expected = { refs = 10, nodes = 5 }, red = { refs = 8, nodes = 5, ticket = 'CART-X' } }
    local held, msg = qg.verdict(red, 8, 5)
    eq(true, held); ok(msg:find('CART-X', 1, true), 'the owning ticket is named: ' .. msg)
    eq(false, (qg.verdict(red, 7, 5)), 'a known-red gate that moves further fails')
    local back, why = qg.verdict(red, 10, 5)
    eq(false, back, 'back at the pin with a stale red entry fails')
    ok(why:find('delete its `red` entry', 1, true), why)
end)

test('quickgate: source bytes skip dot-dirs and stop once past the limit (CART-2240)', function ()
    local root = vim.fn.tempname()
    vim.fn.mkdir(root .. '/src', 'p'); vim.fn.mkdir(root .. '/.git', 'p')
    local function put(p, n) local fd = assert(io.open(root .. '/' .. p, 'w')); fd:write(string.rep('x', n)); fd:close() end
    put('src/a.lua', 300); put('b.lua', 200); put('.git/pack', 100000)
    eq(500, qg.source_bytes(root, 10000), '.git is not source')
    ok(qg.source_bytes(root, 100) > 100, 'past the limit: the walk may stop early, the answer is still over')
    eq(nil, qg.source_bytes(root .. '/nope', 10), 'no root, no size')
    vim.fn.delete(root, 'rf')
end)

test('quickgate: every known-red entry in corpora.lua names its ticket and differs from its pin; the hook runs the guard (CART-2240)', function ()
    local reg = dofile(vim.fn.getcwd() .. '/tools/corpora.lua')
    local n = 0
    for name, c in pairs(reg) do
        if c.red then
            n = n + 1
            ok(c.expected, name .. ': red on a pinned corpus only')
            ok(type(c.red.ticket) == 'string' and c.red.ticket:match('^CART%-%d+$'), name .. ': red names its ticket')
            ok(c.red.refs ~= c.expected.refs or c.red.nodes ~= c.expected.nodes, name .. ': red differs from the pin')
        end
    end
    _ = n -- (none is fine: a red gate's entry goes when it is attributed and re-pinned, CART-2241)
    local fd = assert(io.open(vim.fn.getcwd() .. '/.githooks/pre-commit'))
    local hook = fd:read('a'); fd:close()
    ok(hook:find('\nstep "[^"\n]+" "%$NVIM" %-%-headless %-u NONE %-l tools/quickgate%.lua\n'),
        'a pre-commit STEP runs tools/quickgate.lua (a mention in a comment is not wiring)')
end)
