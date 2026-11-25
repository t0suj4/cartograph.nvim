-- CART-1931 (the BNW 2.1 port bot): txn_plan_replace refused info.json / changelog.txt (`unknown-file`), so a port's edits
-- split into journaled ones and hand edits. txn_plan_text plans a LINE RANGE of any text file under the root and goes
-- through the same preview / apply / undo and journal; containment is txn.contained (CART-0577). The oracle is the
-- file on disk: what apply wrote, and that undo puts back the exact bytes.

local ts = require 'cartograph.providers.treesitter'
local store = require 'cartograph.store'
local agent = require 'cartograph.agent'

local root
local function w(f, s) local fd = assert(io.open(root .. '/' .. f, 'wb')); fd:write(s); fd:close() end
local function r(f) local fd = assert(io.open(root .. '/' .. f, 'rb')); local s = fd:read('a'); fd:close(); return s end
local function open(files)
    root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    for f, s in pairs(files) do w(f, s) end
    local d = ts.extract(root); d.root = root
    store.ingest(d)
end
local function call(verb, args) return agent.answer(store, verb, args) end
local function plan(args) local p, st = call('txn_plan_text', args); return p, st, type(p.subject) == 'table' and p.subject.plan or nil end
local function note(a, kind) for _, n in ipairs(a.notes or {}) do if n.kind == kind then return n end end end

local JSON = '{\n  "version": "1.0",\n  "name": "x"\n}\n'

test('txn_plan_text: a file OUTSIDE the graph — plan, preview, apply (journaled), undo to the exact bytes (CART-1931)', function ()
    open({ ['m.lua'] = 'return 1\n', ['info.json'] = JSON })
    agent.set_writable(true)
    local p, st, pid = plan({ file = 'info.json', from = 2, to = 2, text = '  "version": "2.0",' })
    eq('ok', st, vim.inspect(p.refusal or p.error))
    eq('text', p.subject.verb)
    ok(note(p, 'outside-the-graph'), 'it says the file is no file of the graph')
    ok(note(p, 'unverified-payload'), 'and that the text was supplied')
    local pv = call('txn_preview', { plan = pid })
    ok(pv.ok, vim.inspect(pv.refusal))
    eq(JSON, r('info.json'), 'preview writes nothing')
    local ap = call('txn_apply', { plan = pid })
    ok(ap.ok, vim.inspect(ap.refusal))
    eq('{\n  "version": "2.0",\n  "name": "x"\n}\n', r('info.json'))
    local jl = call('journal_list', {})
    eq('text', jl.result[1].verb, 'journaled')
    eq({ 'info.json' }, jl.result[1].files)
    ok(call('txn_undo', {}).ok, 'undoable')
    eq(JSON, r('info.json'), 'undo puts back the exact bytes')
    agent.set_writable(false)
    vim.fn.delete(root, 'rf')
end)

test('txn_plan_text: insert (to = from - 1), append (from = n + 1), delete (empty text); CR LF kept (CART-1931)', function ()
    open({ ['m.lua'] = 'return 1\n', ['c.txt'] = 'a\nb\nc\n', ['w.txt'] = 'x\r\ny\r\n' })
    agent.set_writable(true)
    local function apply(args, want, f)
        local before = r(f or args.file)
        local _, st, pid = plan(args)
        eq('ok', st, vim.inspect(args) .. ' ' .. vim.inspect(type(_) == 'table' and _.error))
        call('txn_preview', { plan = pid })
        ok(call('txn_apply', { plan = pid }).ok)
        eq(want, r(args.file), vim.inspect(args))
        ok(call('txn_undo', {}).ok); eq(before, r(args.file))
        open({ ['m.lua'] = 'return 1\n', ['c.txt'] = 'a\nb\nc\n', ['w.txt'] = 'x\r\ny\r\n' }) -- (a fresh graph generation)
    end
    apply({ file = 'c.txt', from = 2, to = 1, text = 'NEW' }, 'a\nNEW\nb\nc\n')
    apply({ file = 'c.txt', from = 4, to = 3, text = 'd\ne\n' }, 'a\nb\nc\nd\ne\n')
    apply({ file = 'c.txt', from = 1, to = 2, text = '' }, 'c\n')
    apply({ file = 'w.txt', from = 2, to = 2, text = 'Y' }, 'x\r\nY\r\n')
    agent.set_writable(false)
    vim.fn.delete(root, 'rf')
end)

test('txn_plan_text: a JSON edit that breaks the file is REFUSED at apply by `parses`; a .txt is no claim (CART-1931)', function ()
    if not parser_available('json') then skip 'no json parser' end
    open({ ['m.lua'] = 'return 1\n', ['info.json'] = JSON })
    agent.set_writable(true)
    local _, _, pid = plan({ file = 'info.json', from = 2, to = 2, text = '  "version": 2.0 ,,' })
    call('txn_preview', { plan = pid })
    local ap = call('txn_apply', { plan = pid })
    eq(false, ap.ok)
    ok(ap.refusal.reason:find('no longer parses as json', 1, true), ap.refusal.reason)
    eq(JSON, r('info.json'), 'nothing written')
    agent.set_writable(false)
    vim.fn.delete(root, 'rf')
end)

test('txn_plan_text: outside the root, a missing file, a binary file REFUSE; a range outside the file is a usage error (CART-1931)', function ()
    open({ ['m.lua'] = 'return 1\n', ['c.txt'] = 'a\nb\n', ['bin.dat'] = 'a\0b\n' })
    for _, c in ipairs({
        { { file = '../escape.txt', from = 1, to = 1, text = 'x' }, 'outside-root' },
        { { file = '/etc/hostname', from = 1, to = 1, text = 'x' }, 'outside-root' },
        { { file = 'nope.txt', from = 1, to = 1, text = 'x' }, 'no-such-file' },
        { { file = 'bin.dat', from = 1, to = 1, text = 'x' }, 'not-text' },
    }) do
        local p, st = plan(c[1])
        eq('refusal', st, vim.inspect(c[1]))
        eq(c[2], p.refusal.rule)
    end
    for _, args in ipairs({ { file = 'c.txt', from = 0, to = 0, text = 'x' }, { file = 'c.txt', from = 2, to = 3, text = 'x' },
        { file = 'c.txt', from = 4, to = 3, text = 'x' },
        -- (each clause alone: to before from - 1, and from past n + 1 with to inside)
        { file = 'c.txt', from = 3, to = 1, text = 'x' }, { file = 'c.txt', from = 4, to = 2, text = 'x' } }) do
        local p, st = plan(args)
        eq('usage', st, vim.inspect(args))
        ok(p.error.reason:find('2 line(s)', 1, true), p.error.reason)
    end
    local p, st = plan({ file = 'c.txt', from = 1, to = 1 })
    eq('usage', st, 'no text at all is the call\'s fault — an empty one deletes')
    ok(p.error.reason:find('no text', 1, true), p.error.reason)
    vim.fn.delete(root, 'rf')
end)
