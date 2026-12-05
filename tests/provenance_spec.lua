-- WRITE-SIDE PROVENANCE (CART-1178: 1179 + 1180). Each journal entry says WHO DECIDED (a tactic's accept list, a
-- remembered decision, or `direct`); the per-commit LEDGER note names the entries that explain the commit and their
-- decisions; and the ledger only TIGHTENS — a note claiming an accepted decision grants nothing.
local store = require 'cartograph.store'
local ts = require 'cartograph.providers.treesitter'
local txn = require 'cartograph.txn'
local tactic = require 'cartograph.tactic'
local journal = require 'cartograph.journal'
local hazard = require 'cartograph.hazard'
local P = require 'cartograph.provenance'
local D = require 'cartograph.decisions'
local T = tactic.T

local function ready() return pcall(vim.treesitter.get_string_parser, '', 'lua') end

local root
local function sh(...) return vim.system({ 'git', '-C', root, ... }, { text = true }):wait() end
local function repo()
    root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    local fd = assert(io.open(root .. '/m.lua', 'w')); fd:write('local M = {}\nreturn M\n'); fd:close()
    sh('init', '-q'); sh('config', 'user.email', 't@t'); sh('config', 'user.name', 't'); sh('add', '.'); sh('commit', '-qm', 'base')
    store.ingest(ts.extract(root))
end
local VERBS = { ask = { effect = 'journaled', rerun = 'empty', plan = function (_, a)
    if (txn.read_file(root, 'm.lua') or ''):find(a.line, 1, true) then return nil, 'there', 'empty' end
    return txn.protocol({ verb = 'ask', guards = {}, refspecs = {}, touched = { 'm.lua' }, generation = store.generation,
        stamps = { ['m.lua'] = txn.disk_stamp(root, 'm.lua') }, desc = 'ask', preserves = 'none',
        hazards = { hazard.new('choose', 'a choice', nil, { file = 'm.lua' }, 'decision') } },
        function () return function (_, b) return b .. a.line .. '\n' end end)
end } }

-- ★ EACH ENTRY IS FOUND BY WHAT IT WROTE, NOT AS `journal.last` (CART-1722). An entry's id is the WALL CLOCK
-- (gettimeofday), so "the newest" is only as monotonic as the clock — and this test failed once in a full suite run
-- with the second step's entry reading as the first's (expected remembered, got accept-list), which is either a clock
-- that stepped back between the two applies or a second step that applied nothing. Both are now told apart: the step
-- must report one apply, and the entry is the one whose `after` holds the line it added.
local function entry_writing(line)
    for _, e in ipairs(journal.list(root)) do
        local f = e.status == 'applied' and e.files and e.files['m.lua']
        if f and (f.after or ''):find(line, 1, true) and not (f.before or ''):find(line, 1, true) then return e end
    end
end

test('provenance: a journal entry records WHO DECIDED — the accept list, a remembered decision, or `direct`', function ()
    if not ready() then skip 'no lua parser' end
    repo()
    eq(1, tactic.run(store, T.step('ask', { line = '-- one' }, { 'choose' }), { verbs = VERBS, apply = true }).applied)
    local e1 = assert(entry_writing('-- one'), 'the entry that wrote `-- one`')
    eq('tactic', e1.decided_by); eq('choose', e1.decisions[1].kind); eq('accept-list', e1.decisions[1].by)
    local saved = D.path
    D.path = vim.fn.tempname() .. '-d.json'
    local okr, err = pcall(function ()
        D.remember { kind = 'choose', dir = root, why = 'always' }
        local r2 = tactic.run(store, T.step('ask', { line = '-- two' }), { verbs = VERBS, apply = true })
        eq(1, r2.applied, 'the remembered decision let the second step apply')
        local e2 = assert(entry_writing('-- two'), 'the entry that wrote `-- two`')
        eq('remembered', e2.decisions[1].by); ok(e2.decisions[1].decision_id, 'the remembered entry is named')
    end)
    D.path = saved
    if not okr then error(err, 0) end
    -- a plan applied DIRECTLY says so rather than nothing
    local plan = txn.protocol({ verb = 'probe', guards = {}, refspecs = {}, touched = { 'm.lua' }, generation = store.generation,
        stamps = { ['m.lua'] = txn.disk_stamp(root, 'm.lua') }, desc = 'direct', preserves = 'none' },
        function () return function (_, b) return b .. '-- direct\n' end end)
    assert(txn.apply(store, plan))
    eq('direct', assert(entry_writing('-- direct'), 'the entry that wrote `-- direct`').decided_by)
end)

test('provenance: the LEDGER note of a commit names the entries that explain it and their decisions; a hand commit names none', function ()
    if not ready() then skip 'no lua parser' end
    repo()
    tactic.run(store, T.step('ask', { line = '-- journaled' }, { 'choose' }), { verbs = VERBS, apply = true })
    sh('commit', '-qam', 'journaled')
    local row = assert(P.write_note(root))
    ok(row.explained > 0 and row.hand == 0, vim.inspect(row))
    eq(1, #row.entries); eq('accept-list', row.entries[1].decisions[1].by)
    local back = assert(P.read_note(root, row.commit)); eq(row.entries[1].id, back.entries[1].id, 'the note round-trips')
    local fd = assert(io.open(root .. '/m.lua', 'a')); fd:write('-- by hand\n'); fd:close()
    sh('commit', '-qam', 'hand')
    local hand = assert(P.write_note(root))
    eq(0, #hand.entries); ok(hand.hand > 0 and hand.explained == 0)
end)

test('provenance: the ledger only TIGHTENS — a note claiming a decision accepted does not answer it', function ()
    if not ready() then skip 'no lua parser' end
    repo()
    -- a forged note on HEAD claiming the `choose` decision was accepted
    local head = vim.trim(sh('rev-parse', 'HEAD').stdout)
    vim.system({ 'git', '-C', root, 'notes', '--ref', P.NOTES_REF, 'add', '-f', '-m',
        vim.json.encode({ version = 1, commit = head, entries = { { id = 'x', decisions = { { kind = 'choose', by = 'accept-list' } } } } }), head }):wait()
    ok(P.read_note(root, head), 'the forged note is there')
    local r = tactic.run(store, T.step('ask', { line = '-- q' }), { verbs = VERBS, apply = true })
    eq('stopped', r.status, 'the decision is still ASKED: a note is data, never an answer')
end)

-- ★ AN ENTRY EXPLAINS ONLY THE COMMIT ITS CHANGE LANDED IN (CART-1195): measured, 22 of 135 entries over 8 notes were
-- credited to SEVERAL commits
local function commit_at(msg, t)
    return vim.system({ 'git', '-C', root, 'commit', '-qam', msg }, { text = true,
        env = { GIT_COMMITTER_DATE = '@' .. t .. ' +0000', GIT_AUTHOR_DATE = '@' .. t .. ' +0000' } }):wait()
end

test('provenance: a line a LATER commit adds BY HAND is hand, even when an older entry once added the same line', function ()
    if not ready() then skip 'no lua parser' end
    repo()
    tactic.run(store, T.step('ask', { line = '-- shared line' }, { 'choose' }), { verbs = VERBS, apply = true })
    sh('commit', '-qam', 'journaled')
    eq(1, #assert(P.ledger_row(root, vim.trim(sh('rev-parse', 'HEAD').stdout))).entries, 'the premise: the entry explains ITS commit')
    local fd = assert(io.open(root .. '/m.lua', 'a')); fd:write('-- shared line\n'); fd:close()
    sh('commit', '-qam', 'hand repeat')
    local row = assert(P.ledger_row(root, vim.trim(sh('rev-parse', 'HEAD').stdout)))
    eq(0, #row.entries, 'the old entry already landed: it explains nothing here'); eq(0, row.explained); ok(row.hand > 0)
end)

test('provenance: an entry made BEFORE a commit that left it out is credited to the commit that includes it', function ()
    if not ready() then skip 'no lua parser' end
    repo()
    tactic.run(store, T.step('ask', { line = '-- deferred' }, { 'choose' }), { verbs = VERBS, apply = true })
    -- a commit of ANOTHER file, later than the entry: m.lua's edit stays uncommitted across it
    local fd = assert(io.open(root .. '/n.lua', 'w')); fd:write('return 2\n'); fd:close()
    sh('add', 'n.lua')
    vim.system({ 'git', '-C', root, 'commit', '-qm', 'other', '--', 'n.lua' }, { env = { GIT_COMMITTER_DATE = '@' .. (os.time() + 100) .. ' +0000' } }):wait()
    commit_at('deferred', os.time() + 200)
    local row = assert(P.ledger_row(root, vim.trim(sh('rev-parse', 'HEAD').stdout)))
    eq(1, #row.entries, 'older than the parent, and none of it in the parent: it belongs here'); ok(row.explained > 0 and row.hand == 0, vim.inspect(row))
end)

test('provenance: ADDING a missing final newline is a change — the entry that made it explains its commit', function ()
    if not ready() then skip 'no lua parser' end
    repo()
    local fd = assert(io.open(root .. '/z.lua', 'w')); fd:write('return 1'); fd:close()
    sh('add', 'z.lua'); sh('commit', '-qm', 'no newline')
    store.ingest(ts.extract(root))
    eq('done', tactic.run(store, T.step('edit', { file = 'z.lua', before = 'return 1', after = 'return 1\n' }), { apply = true }).status)
    sh('commit', '-qam', 'newline')
    local row = assert(P.ledger_row(root, vim.trim(sh('rev-parse', 'HEAD').stdout)))
    eq(1, #row.entries, 'the same text with a newline is not the text without one'); eq(0, row.hand)
end)

test('provenance: an OLDER entry part of whose change landed is not re-credited when a line it added is edited away and re-added by hand', function ()
    if not ready() then skip 'no lua parser' end
    repo()
    local t0 = os.time()
    tactic.run(store, T.step('ask', { line = '-- line A\n-- line B' }, { 'choose' }), { verbs = VERBS, apply = true })
    commit_at('journaled A+B', t0 + 100)
    -- A is edited away by hand (the parent of the next commit no longer holds all of the entry's lines) ...
    local txt = io.open(root .. '/m.lua'):read('a'):gsub('%-%- line A\n', '')
    local fd = assert(io.open(root .. '/m.lua', 'w')); fd:write(txt); fd:close()
    commit_at('drop A', t0 + 200)
    -- ... and re-added by hand: the old entry's B is still in the parent, so its change landed long ago
    fd = assert(io.open(root .. '/m.lua', 'a')); fd:write('-- line A\n'); fd:close()
    commit_at('hand A', t0 + 300)
    local row = assert(P.ledger_row(root, vim.trim(sh('rev-parse', 'HEAD').stdout)))
    eq(0, #row.entries, vim.inspect(row.entries)); ok(row.hand > 0)
end)

test('provenance: an entry made AFTER a commit never explains it', function ()
    if not ready() then skip 'no lua parser' end
    repo()
    local fd = assert(io.open(root .. '/m.lua', 'a')); fd:write('-- later\n'); fd:close()
    commit_at('hand', os.time() - 100)
    local sha = vim.trim(sh('rev-parse', 'HEAD').stdout)
    -- the SAME line, added again through the journal after the commit (uncommitted)
    tactic.run(store, T.step('edit', { file = 'm.lua', before = 'return M\n', after = '-- later\nreturn M\n' }), { apply = true })
    local row = assert(P.ledger_row(root, sha))
    eq(0, #row.entries, 'the commit is older than the edit'); ok(row.hand > 0)
end)

-- ★ A WALL CLOCK THAT STEPS BACK (CART-2287): measured on this WSL2 host, 573 backward steps a day of 0.40-1.24 s. A step
-- between the edits and their commit dated the commit BEFORE the edits and its note held nothing — replay_spec's
-- CONFLICT test failed once that way in a full parallel run. The time bounds tolerate provenance.CLOCK_SLACK seconds.
test('provenance: a clock stepped BACK between the edits and their commit still credits the edits (CART-2287)', function ()
    if not ready() then skip 'no lua parser' end
    repo()
    store.ingest(ts.extract(root))
    eq('done', tactic.run(store, T.step('edit', { file = 'm.lua', before = 'return M\n', after = '-- one\nreturn M\n' }), { apply = true }).status)
    eq('done', tactic.run(store, T.step('edit', { file = 'm.lua', before = '-- one\n', after = '-- uno\n' }), { apply = true }).status)
    commit_at('stepped back', os.time() - 2) -- (the commit's second is EARLIER than the edits')
    local row = assert(P.ledger_row(root, vim.trim(sh('rev-parse', 'HEAD').stdout)))
    eq(1, #row.entries, 'the edit whose line landed explains its commit: ' .. vim.inspect(row.entries)); eq(0, row.hand)
    eq(2, #row.replay, 'and the superseded one it was planned against is still replayed: ' .. vim.inspect(row.replay))
end)

test('provenance: a clock stepped back before an edit that RE-ADDS a parent line still credits the edit (CART-2287)', function ()
    if not ready() then skip 'no lua parser' end
    repo()
    local fd = assert(io.open(root .. '/m.lua', 'a')); fd:write('-- dup\n'); fd:close()
    commit_at('parent', os.time() + 2) -- (the parent's second is LATER than the edit that follows it)
    local txt = io.open(root .. '/m.lua'):read('a'):gsub('%-%- dup\n', '')
    fd = assert(io.open(root .. '/m.lua', 'w')); fd:write(txt); fd:close() -- (dropped by hand, uncommitted)
    store.ingest(ts.extract(root))
    eq('done', tactic.run(store, T.step('edit', { file = 'm.lua', before = 'return M\n', after = '-- dup\n-- new\nreturn M\n' }), { apply = true }).status)
    commit_at('child', os.time() + 3)
    local row = assert(P.ledger_row(root, vim.trim(sh('rev-parse', 'HEAD').stdout)))
    eq(1, #row.entries, 'part of its change is in the parent, but it was made AFTER the parent: it explains `-- new`: ' .. vim.inspect(row))
end)

test('provenance: a clock stepped back between a PARENT commit and the edits still keeps them in the replay window (CART-2287)', function ()
    if not ready() then skip 'no lua parser' end
    repo()
    local fd = assert(io.open(root .. '/n.lua', 'w')); fd:write('return 2\n'); fd:close()
    sh('add', 'n.lua')
    commit_at('parent', os.time() + 2) -- (the parent's second is LATER than the edits that follow it)
    store.ingest(ts.extract(root))
    eq('done', tactic.run(store, T.step('edit', { file = 'm.lua', before = 'return M\n', after = '-- one\nreturn M\n' }), { apply = true }).status)
    eq('done', tactic.run(store, T.step('edit', { file = 'm.lua', before = '-- one\n', after = '-- uno\n' }), { apply = true }).status)
    commit_at('child', os.time() + 3)
    local row = assert(P.ledger_row(root, vim.trim(sh('rev-parse', 'HEAD').stdout)))
    eq(2, #row.replay, 'the superseded first edit is still replayed — the follow-up was planned against it: ' .. vim.inspect(row.replay))
end)

-- CART-1181: a decision was about the text its entry wrote; once that text changes, the decision is STALE
local function rewrite(from, to)
    local s = assert(txn.read_file(root, 'm.lua'))
    local fd = assert(io.open(root .. '/m.lua', 'w')); fd:write((s:gsub(vim.pesc(from), to))); fd:close()
end

test('provenance: a DECIDED entry whose text the tip no longer holds is a STALE decision; while it holds, none (CART-1181)', function ()
    if not ready() then skip 'no lua parser' end
    repo()
    tactic.run(store, T.step('ask', { line = '-- decided' }, { 'choose' }), { verbs = VERBS, apply = true })
    sh('commit', '-qam', 'decided')
    local v = assert(P.attribute(root, 'HEAD~1..HEAD'))
    eq({}, P.stale_decisions(root, v), 'the decided text is still there')
    -- a later HAND commit rewrites the decided line: the decision was about text that no longer exists
    rewrite('-- decided', '-- changed by hand')
    sh('commit', '-qam', 'hand')
    local w = assert(P.attribute(root, 'HEAD~2..HEAD'))
    local st = P.stale_decisions(root, w)
    eq(1, #st, vim.inspect(st))
    eq({ 'm.lua', 1, 1, 'accept-list' }, { st[1].file, st[1].added, st[1].missing, st[1].decisions[1].by })
    eq(vim.trim(sh('rev-parse', 'HEAD~1').stdout), st[1].commit, 'the commit the decided entry explains')
    -- measured only up to the decided commit, the tip still holds it
    eq({}, P.stale_decisions(root, assert(P.attribute(root, 'HEAD~2..HEAD~1'))))
    -- the toolbelt discovery's claim: no decision stale
    local tb = dofile('lua/cartograph/tactics/provenance-audit.lua')
    local m = tb.measure(nil, { repo = root, range = 'HEAD~2..HEAD' })
    local holds, why = tb.claim(m)
    eq(false, holds, why)
    ok(why:find('1 of 1 decided entry STALE', 1, true), why)
end)

test('provenance: a DIRECT entry has no decision to go stale; a deleted file makes a decided entry stale (CART-1181)', function ()
    if not ready() then skip 'no lua parser' end
    repo()
    local plan = txn.protocol({ verb = 'probe', guards = {}, refspecs = {}, touched = { 'm.lua' }, generation = store.generation,
        stamps = { ['m.lua'] = txn.disk_stamp(root, 'm.lua') }, desc = 'direct', preserves = 'none' },
        function () return function (_, b) return b .. '-- direct\n' end end)
    assert(txn.apply(store, plan))
    sh('commit', '-qam', 'direct')
    rewrite('-- direct', '-- gone')
    sh('commit', '-qam', 'hand')
    eq({}, P.stale_decisions(root, assert(P.attribute(root, 'HEAD~2..HEAD'))), 'no decision recorded, none stale')
    -- a decided entry whose file is then DELETED
    repo()
    tactic.run(store, T.step('ask', { line = '-- decided' }, { 'choose' }), { verbs = VERBS, apply = true })
    sh('commit', '-qam', 'decided')
    sh('rm', '-q', 'm.lua'); sh('commit', '-qm', 'delete')
    local st = P.stale_decisions(root, assert(P.attribute(root, 'HEAD~2..HEAD')))
    eq(1, #st, vim.inspect(st)); eq(st[1].added, st[1].missing, 'every line it wrote is gone')
    -- a MULTISET: a decided entry that wrote one line TWICE is stale when the tip keeps only one copy
    repo()
    tactic.run(store, T.step('ask', { line = '-- twice\n-- twice' }, { 'choose' }), { verbs = VERBS, apply = true })
    sh('commit', '-qam', 'decided')
    rewrite('-- twice\n-- twice', '-- twice')
    sh('commit', '-qam', 'hand')
    local tw = P.stale_decisions(root, assert(P.attribute(root, 'HEAD~2..HEAD')))
    eq(1, #tw, vim.inspect(tw)); eq({ 2, 1 }, { tw[1].added, tw[1].missing }, 'one of its two copies is gone')
end)
