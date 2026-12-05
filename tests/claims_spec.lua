-- CLAIMS: the fence over a CLAIM ABOUT THIS TREE'S OWN INVENTORY (CART-0595).
-- Two claims went stale in one session and neither could be caught: SKILL.md's
-- verb count against agent.ORDER, and portability.lua's header against the
-- profile artifacts. This spec's job is the one the ticket words as "demonstrate,
-- do not assume": it is not enough that both surfaces are correct TODAY — the
-- checker must FAIL when they stop being, so every oracle here is driven with a
-- deliberately broken input as well as the real one.
--
-- The synthetic tags below are why lua/cartograph/claims.lua's SCAN list excludes
-- tests/: a fixture claim that is meant to be false must not be evaluated as a
-- real claim about the tree.

local claims = require 'cartograph.claims'
local agent = require 'cartograph.agent'

local function skill_lines()
    local p = repo(claims.SKILL)
    ok(vim.fn.filereadable(p) == 1, claims.SKILL .. ' is tracked and must be readable')
    return vim.fn.readfile(p)
end

local function hits(list, needle)
    local n = 0
    for _, s in ipairs(list) do
        if s:find(needle, 1, true) then n = n + 1 end
    end
    return n
end

-- ── the agent surface ───────────────────────────────────────────────────────

test('claims: SKILL.md agrees with agent.ORDER at HEAD — and the check really ran', function ()
    local drifts, info = claims.agent_surface(agent.ORDER, skill_lines())
    eq({}, drifts)
    -- A clean result is worthless without evidence the parse SAW something: a
    -- renamed heading or a moved fence would otherwise read as agreement.
    ok(info.names ~= nil, 'the verb table was located')
    eq(#agent.ORDER, #info.names, 'the verb table lists one name per served verb')
    ok(#info.counts >= 2, 'both count claims (frontmatter and table lead-in) were found')
end)

test('claims: a verb added to ORDER without touching SKILL.md is CAUGHT', function ()
    local order = vim.deepcopy(agent.ORDER)
    order[#order + 1] = 'txn_rollback'
    local drifts = claims.agent_surface(order, skill_lines())
    ok(#drifts > 0, 'adding a verb must not read as a clean audit')
    eq(1, hits(drifts, 'verb table omits txn_rollback'))
    -- and the count claims go stale in the same edit, both of them
    eq(2, hits(drifts, ('claims %d verbs — agent.ORDER serves %d')
        :format(#agent.ORDER, #order)))
end)

test('claims: a verb the skill names but ORDER does not serve is CAUGHT', function ()
    local order = {}
    for _, v in ipairs(agent.ORDER) do
        if v ~= 'portability_move_calls' then order[#order + 1] = v end
    end
    local drifts = claims.agent_surface(order, skill_lines())
    eq(1, hits(drifts, 'verb table names portability_move_calls — agent.ORDER has no such verb'))
end)

test('claims: a check that CANNOT RUN is a finding, never silence', function ()
    -- the heading renamed: the verb table is unfindable
    local drifts = claims.agent_surface({ 'a_verb' }, { '# skill', 'a_verb is served' })
    eq(1, hits(drifts, 'no fenced verb table'))
    eq(1, hits(drifts, 'no "<N> verbs" claim found'))
    -- the fence markers still there, so only the count is missing
    local d2, info = claims.agent_surface({ 'a_verb' },
        { '## The verbs', '```', 'READ  a_verb', '```' })
    eq(1, hits(d2, 'no "<N> verbs" claim found'))
    eq({ 'a_verb' }, info.names)
end)

-- ── tagged claims ───────────────────────────────────────────────────────────

test('claims: a tag is parsed with its sentence and its check', function ()
    local t = claims.tags({
        '-- header prose',
        '-- @claim widget-count: the tree ships at least one widget',
        '--   check: 1 + 1 == 2',
        'local M = {}',
    }, 'x.lua')
    eq(1, #t)
    eq('widget-count', t[1].id)
    eq('the tree ships at least one widget', t[1].sentence)
    eq('1 + 1 == 2', t[1].expr)
    eq(2, t[1].line)
    ok(claims.verify(t[1]))
end)

test('claims: a tagged claim whose check goes FALSE is CAUGHT', function ()
    local t = claims.tags({ '-- @claim gone: a shipped pair still qualifies',
        '--   check: false' }, 'x.lua')
    local passed, why = claims.verify(t[1])
    eq(false, passed)
    ok(why:find('CHECK IS FALSE', 1, true), why)
end)

test('claims: the ways a check can fail are distinguished, because the fix differs', function ()
    -- a tag with no check advertises a fence it does not have
    local t = claims.tags({ '-- @claim bare: nothing checks this', 'local x = 1' }, 'x.lua')
    eq(nil, t[1].expr)
    local _, why = claims.verify(t[1])
    ok(why:find('no `check:` line', 1, true), why)
    -- a check that does not compile
    -- (a CODE file's check: a document's is refused before it could compile, CART-0779)
    local _, w2 = claims.verify({ id = 'a', expr = 'if then', path = 'lua/x.lua', line = 1 })
    ok(w2:find('does not compile', 1, true), w2)
    -- a check that blows up is NOT a passing check
    local _, w3 = claims.verify({ id = 'a', expr = 'error("boom")', path = 'lua/x.lua', line = 1 })
    ok(w3:find('check errored', 1, true), w3)
end)

test('claims: a CODE file\'s check runs in the ordinary environment, so it can call the mechanism', function ()
    ok(claims.verify({ id = 'a', path = 'lua/x.lua', line = 1,
        expr = 'type(require("cartograph.portability").diffable_pair) == "function"' }))
end)

test('claims: a tag block ends at the first non-comment line', function ()
    local t = claims.tags({
        '-- @claim first: one',
        'local x = 1',
        '--   check: false',      -- belongs to no tag: the block already closed
    }, 'x.lua')
    eq(1, #t)
    eq(nil, t[1].expr)
end)

-- ── the mechanism's first real user ─────────────────────────────────────────

test('claims: portability.lua carries the qualifying-pair claim, and it holds', function ()
    local found
    for _, t in ipairs(claims.scan(repo())) do
        if t.id == 'qualifying-profile-pair' then found = t end
    end
    ok(found, 'the header claim CART-0595 was filed about is tagged')
    eq('lua/cartograph/portability.lua', found.path)
    local passed, why = claims.verify(found)
    ok(passed, tostring(why))
end)

test('claims: the tagged claim tracks the diff\'s OWN precondition, not a copy', function ()
    local port = require 'cartograph.portability'
    ok(port.diffable_pair('lua-factorio-11', 'lua-factorio'))
    -- and it refuses for the reasons reference_diff refuses for, which is what
    -- makes the tag a fence rather than a second opinion
    local okp, why = port.diffable_pair('ruby-core', 'lua-factorio')
    eq(false, okp)
    ok(why:find('different languages', 1, true), why)
    eq(false, (port.diffable_pair('lua-factorio', 'no-such-runtime')))
end)

-- ── the same tag, written in markdown ───────────────────────────────────────
-- CHARTER.md states the project's goals and invariants, which is the same class
-- of load-bearing prose as a module header and rots the same way. Mirroring its
-- claims into a Lua file to fence them would put the check somewhere other than
-- the sentence it stands behind, which is the drift this mechanism exists to
-- stop — so the tag shape has to be writable where the claim lives.

test('claims: a tag written as an HTML comment parses, closer stripped', function ()
    local t = claims.tags({
        '# A heading',
        '<!-- @claim md-tag: the schema is closed at six node kinds -->',
        '<!-- check: 1 + 1 == 2 -->',
        'ordinary prose',
    }, 'CHARTER.md')
    eq(1, #t)
    eq('md-tag', t[1].id)
    -- the `-->` is the SYNTAX, not part of what is being claimed, and not part
    -- of the expression either — left on, the check would not even compile.
    eq('the schema is closed at six node kinds', t[1].sentence)
    eq('1 + 1 == 2', t[1].expr)
    ok(claims.verify(t[1]))
end)

test('claims: a markdown COMMENT keeps the block open; prose closes it', function ()
    -- ⚠ THE OBVIOUS TEST HERE CANNOT FAIL, and it was written first.
    -- Asserting only that prose closes a markdown block passes against the
    -- UNFIXED parser too: `<!--` contains `--`, so the opening line always
    -- matched and a following prose line always closed the block. What the old
    -- parser got wrong is the other half — `^%s*%-%-` does not match `<!--`,
    -- so an intervening markdown comment ALSO closed the block and a `check:`
    -- below it attached to nothing. Same defect class as CART-0579's
    -- `#ev.sites >= 2`: an assertion that cannot fail for the reason it names.
    local t = claims.tags({
        '<!-- @claim md-open: one -->',
        '<!-- an intervening note, still inside the block -->',
        '<!-- check: 1 == 1 -->',
    }, 'CHARTER.md')
    eq(1, #t)
    eq('1 == 1', t[1].expr)

    local u = claims.tags({
        '<!-- @claim md-close: two -->',
        'ordinary prose',
        '<!-- check: false -->',   -- belongs to no tag: the block already closed
    }, 'CHARTER.md')
    eq(1, #u)
    eq(nil, u[1].expr)
end)

test('claims: CHARTER.md is scanned, and its closed-schema claim holds', function ()
    local found
    for _, t in ipairs(claims.scan(repo())) do
        if t.id == 'charter-schema' then found = t end
    end
    ok(found, 'the charter is in M.SCAN and its invariant is tagged')
    eq('CHARTER.md', found.path)
    local passed, why = claims.verify(found)
    ok(passed, tostring(why))
    -- ★ THE CLAIM THIS FENCES WAS ALREADY WRONG WHEN THE CHARTER WAS WRITTEN.
    -- Every process memo repeated "5 node / 3 edge kinds, closed" long after the
    -- stdlib-profile arc minted `external` as a sixth node kind. Nothing could
    -- have caught it: the invariant was stated only in prose, and prose about
    -- our own schema is exactly what nothing re-reads.
    local v = require 'cartograph.validate'
    local function n(t) local c = 0 for _ in pairs(t) do c = c + 1 end return c end
    -- (and again: CART-1575 minted `field` as a seventh, which validate never learned until CART-0717)
    eq(7, n(v.NODE_KINDS))
    -- (and CART-1115 named a fifth edge kind, `inst` — an instance to its factory — the charter's count moved with it)
    eq(5, n(v.EDGE_KINDS))
end)

-- ── CART-0779: a DOCUMENT's check is declarative, decided before anything runs ─────────────────────────────────────
-- The pre-commit hook runs every check (tools/docaudit.lua). A markdown diff is reviewed as PROSE, and an unsandboxed
-- load() made it run as code on the committer's machine.

test('claims: the tier is the PATH — code under lua/ and tools/, everything else a document, by default (CART-0779)', function ()
    eq('code', claims.tier('lua/cartograph/portability.lua'))
    eq('code', claims.tier('tools/docaudit.lua'))
    eq('doc', claims.tier('README.md'))
    eq('doc', claims.tier('CHARTER.md'))
    eq('doc', claims.tier('doc/guide.md'), 'a file kind the scan adds later is a document until shown otherwise')
    eq('doc', claims.tier('tools/sub/x.lua'), 'only tools/*.lua, as the scan reads')
    eq('doc', claims.tier('x.lua'))
end)

test('claims: a document\'s hostile check is REFUSED BEFORE ANY OF IT RUNS, naming why (CART-0779)', function ()
    local marker = vim.fn.tempname()
    local hostile = {
        ("io.open(%q, 'w')"):format(marker),
        ("(function () io.open(%q, 'w') end)()"):format(marker),
        ("os.execute('touch %s')"):format(marker),
        ("vim.fn.writefile({}, %q)"):format(marker),
        ("require('os').execute('touch %s')"):format(marker),
        ("loadfile(%q)"):format(marker),
        "require('ffi')", "require(('cartograph.agent'))", "require('cartograph\\46agent')",
        "require('cartograph.agent').run('x')", "require('cartograph.agent')['run']('x')",
        "('x'):rep(2)", "count(require)", "_G.os", "{ a = os }", "{ [os] = 1 }", "...",
        "count()", "require('cartograph.agent', 'cartograph.validate') ~= nil",
        "count(require('cartograph.agent')", -- (a MISSING token: no named node marks it, has_error does)
    }
    for _, e in ipairs(hostile) do
        local passed, why = claims.verify({ id = 'h', path = 'README.md', line = 1, expr = e })
        eq(false, passed, e)
        ok(why:find('documentation check REFUSED, not run', 1, true), e .. ' -> ' .. tostring(why))
    end
    eq(0, vim.fn.filereadable(marker), 'and nothing of any of them ran')
end)

test('claims: a document\'s honest checks pass — reads of cartograph values, require with a literal, count (CART-0779)', function ()
    for _, e in ipairs({
        "#require('cartograph.agent').ORDER > 0",
        "count(require('cartograph.validate').NODE_KINDS) == 7 and count(require('cartograph.validate').EDGE_KINDS) == 5",
        "require 'cartograph.agent' ~= nil and not (1 > 2)",
        "{ a = 1, ['b'] = 2 } ~= nil",
    }) do
        local passed, why = claims.verify({ id = 'd', path = 'CHARTER.md', line = 1, expr = e })
        ok(passed, e .. ' -> ' .. tostring(why))
    end
end)

test('claims: a document\'s check runs with ONLY require and count — the second layer behind the gate (CART-0779)', function ()
    local env = claims._doc_env()
    eq({ 'count', 'require' }, (function () local k = vim.tbl_keys(env); table.sort(k); return k end)())
    eq(false, pcall(env.require, 'os'), 'its require takes only cartograph.* modules')
    eq(3, env.count({ a = 1, b = 2, 3 }))
    -- a check the gate admits still sees no os, io or vim at run time
    local passed, why = claims.verify({ id = 'e', path = 'README.md', line = 1,
        expr = "count(require('cartograph.validate').NODE_KINDS) > 0" })
    ok(passed, why)
    local fn = assert(load('return os == nil and io == nil and vim == nil and pcall == nil', '=t', 't', env))
    eq(true, fn())
end)

test('claims: every real tag in the tree verifies — the two documents\' checks are declarative (CART-0779)', function ()
    local root = vim.fn.fnamemodify(debug.getinfo(1, 'S').source:sub(2), ':p:h:h')
    local docs = 0
    for _, t in ipairs(claims.scan(root)) do
        local passed, why = claims.verify(t)
        ok(passed, t.path .. ':' .. t.line .. ' ' .. tostring(why))
        if claims.tier(t.path) == 'doc' then docs = docs + 1 end
    end
    ok(docs >= 2, 'README.md and CHARTER.md carry checks: ' .. docs)
end)
