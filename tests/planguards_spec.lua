-- planguards: the obligations a write plan DECLARES and the driver RUNS
-- (CART-0769). A guard is not a verb — a verb is something a caller chooses to
-- call, so a guard that is a verb is a guard a caller can skip, and the safety
-- property moves back into the caller's discipline. The precedent is `edit_of`
-- (CART-0375): a caller holding a plan could not run it without knowing which
-- module built it, and the same sentence was true of guards until now.

local pg = require 'cartograph.planguards'
local ts = require 'cartograph.providers.treesitter'
local store = require 'cartograph.store'
local txn = require 'cartograph.txn'
local moveapply = require 'cartograph.moveapply'

local function ready()
    return pcall(vim.treesitter.language.add, 'lua')
end

local function verdicts_by_file(rows)
    local m = {}
    for _, r in ipairs(rows) do m[r.file or '?'] = r end
    return m
end

test('planguards: a clean edit PASSES', function ()
    if not ready() then skip('no lua parser') end
    local rows = pg.GUARDS.parses(nil, nil,
        { ['a.lua'] = 'local x = 1\n' }, { ['a.lua'] = 'local x = 2\n' })
    eq(1, #rows)
    eq(pg.PASS, rows[1].verdict)
end)

-- ★ THE PARSE IS NOT THE COMPILER, AND THE GUARD MUST OUTLIVE THE FILE IT GUARDS (CART-1559): an edit gave
-- providers/treesitter.lua its 61st upvalue — it parsed, so the guard passed it; LuaJIT refused to load it, and since the
-- guard itself required that provider, every later edit (the repair included) was refused until a git checkout
test('planguards: an edit that PARSES but no longer COMPILES fails — and the guard runs when the provider cannot load', function ()
    if not ready() then skip('no lua parser') end
    local function upv(n)
        local names, uses = {}, {}
        for i = 1, n do names[i] = 'a' .. i; uses[i] = 'a' .. i end
        return ('local %s = %s\nreturn function () return %s end\n')
            :format(table.concat(names, ', '), table.concat(names, ', '), table.concat(uses, ' + '))
    end
    -- (under a LuaJIT reading — the nvim profile, as this repo is: since CART-2000 LuaJIT answers only for LuaJIT code)
    local NV = { data = { profile = 'nvim' } }
    local rows = pg.GUARDS.parses(NV, nil, { ['m.lua'] = upv(59) }, { ['m.lua'] = upv(61) })
    eq(pg.FAIL, rows[1].verdict, tostring(rows[1].why))
    ok(tostring(rows[1].why):find('COMPILES', 1, true), 'it says the compiler refused: ' .. tostring(rows[1].why))
    rows = pg.GUARDS.parses(NV, nil, { ['m.lua'] = upv(61) }, { ['m.lua'] = upv(62) })
    eq(pg.PASS, rows[1].verdict, 'a file that did not compile before is no regression of the edit')
    -- the provider unloadable: the guard still answers (a repairing edit must get through)
    local saved = package.loaded['cartograph.providers.treesitter']
    package.loaded['cartograph.providers.treesitter'] = nil
    package.preload['cartograph.providers.treesitter'] = function () error('function at line 1 has more than 60 upvalues') end
    local ok2, rows2 = pcall(pg.GUARDS.parses, nil, nil, { ['a.lua'] = 'local x = 1\n' }, { ['a.lua'] = 'local x = 2\n' })
    package.preload['cartograph.providers.treesitter'] = nil
    package.loaded['cartograph.providers.treesitter'] = saved
    ok(ok2, 'the guard did not raise: ' .. tostring(rows2))
    eq(pg.PASS, ok2 and rows2[1].verdict, 'and judged the edit by the path\'s own language')
end)

test('planguards: an edit that breaks the file FAILS, naming the file', function ()
    if not ready() then skip('no lua parser') end
    local rows = pg.GUARDS.parses(nil, nil,
        { ['a.lua'] = 'local x = 1\n' }, { ['a.lua'] = 'local x = \n' })
    eq(pg.FAIL, rows[1].verdict)
    eq('a.lua', rows[1].file)
    rows[1].guard = 'parses'
    ok(pg.refusal(rows[1]):find('a.lua'),
        'the refusal names the guard AND the file — "it failed" is not actionable')
end)

-- ★★ THE THIRD VALUE IS THE ONE THAT MAKES THIS HONEST, and nothing else tests
-- it: "I did not check" must not render the same as "I checked and it was fine".
-- A `.vue`/`.svelte` file's parse_lang is `javascript` because the graph parses
-- its <script> BLOCKS, but the whole file has never been javascript. MEASURED on
-- this repo's own fixtures: the three shipped `parses_clean` copies all answer
-- REFUSE on App.vue / Board.svelte / Leaf.vue BEFORE ANY EDIT, so a verb editing
-- an SFC is permanently blocked by its own gate.
test('planguards: a file that did not parse BEFORE yields NO-CLAIM, not pass and not fail', function ()
    if not ready() then skip('no lua parser') end
    local sfc_before = '<template>\n  <em>{{ x }}</em>\n</template>\n<script>\nvar a = 1\n</script>\n'
    local sfc_after = '<template>\n  <em>{{ x }}</em>\n</template>\n<script>\nvar a = 2\n</script>\n'
    local rows = pg.GUARDS.parses(nil, nil,
        { ['C.vue'] = sfc_before }, { ['C.vue'] = sfc_after })
    local r = rows[1]
    eq(pg.NO_CLAIM, r.verdict,
        'not PASS (which would be a lie) and not FAIL (which would block every '
        .. 'SFC edit forever): ' .. tostring(r.verdict))
    ok(r.why and #r.why > 0, 'and it SAYS why it did not look: ' .. tostring(r.why))
    -- ⚠ TWO DIFFERENT ROUTES REACH NO-CLAIM HERE and the test accepts both,
    -- because which one fires is a property of the ENVIRONMENT, not of the
    -- guard: with a javascript parser present the file fails to parse BEFORE
    -- the edit (the container-format route); without one the guard cannot look
    -- at all. Both are honest and neither may render as PASS — that is the
    -- whole point of the third value. Pinning only one would make this test
    -- pass or fail on which parsers happen to be installed.
    ok(r.why:find('BEFORE the edit') or r.why:find('unavailable'),
        'by a named route, not a shrug: ' .. r.why)
end)

-- the delta form also means the guard never blocks an edit to an already-broken
-- file — additive, the same argument as moveapply's enclosing_syntax
test('planguards: an already-broken file is NO-CLAIM, so a repair is not blocked', function ()
    if not ready() then skip('no lua parser') end
    local rows = pg.GUARDS.parses(nil, nil,
        { ['a.lua'] = 'local x = \n' }, { ['a.lua'] = 'local x = \n' })
    eq(pg.NO_CLAIM, rows[1].verdict)
end)

test('planguards: a CREATED file must stand on its own', function ()
    if not ready() then skip('no lua parser') end
    local bad = pg.GUARDS.parses(nil, nil, { ['n.lua'] = false }, { ['n.lua'] = 'local x = \n' })
    eq(pg.FAIL, bad[1].verdict, 'no before-text means there is nothing to excuse it')
    local good = pg.GUARDS.parses(nil, nil, { ['n.lua'] = false }, { ['n.lua'] = 'local x = 1\n' })
    eq(pg.PASS, good[1].verdict)
end)

-- ★★★ A RESERVED WORD IS A FACT ABOUT THE LANGUAGE *VERSION* (CART-1012; USER CONDITION 2026-11-07: "version sensitive
-- reserved word list", NOT an unconditional per-language blacklist). `local goto = 1` parses, and nvim's LuaJIT compiles
-- it — 5.1 and LuaJIT allow it, 5.2+ refuse it. The sets are distilled from each interpreter (tools/luareserved.lua);
-- the version is the profile's lua_version, and an unstated / undistilled one is SAID, never guessed into a refusal
local function with_profile(lv, fn)
    local P = require 'cartograph.spec.profile'
    local old = P.load
    P.load = function () return { lua_version = lv } end
    local okr, err = pcall(fn, { data = { profile = 'stub' } })
    P.load = old
    if not okr then error(err, 0) end
end

test('planguards: an identifier the profile Lua VERSION reserves fails; another version passes it (CART-1012)', function ()
    if not ready() then skip('no lua parser') end
    local B, A = { ['a.lua'] = 'local x = 1\n' }, { ['a.lua'] = 'local goto = 1\nlocal y = t.goto\n' }
    with_profile('5.4', function (st)
        local r = pg.GUARDS.parses(st, nil, B, A)[1]
        eq(pg.FAIL, r.verdict, 'Lua 5.4 reserves goto')
        ok(r.why:find('`goto`', 1, true) and r.why:find('5.4', 1, true), r.why)
    end)
    with_profile(5.1, function (st) eq(pg.PASS, pg.GUARDS.parses(st, nil, B, A)[1].verdict, '5.1: goto is a name') end)
    -- the REAL lua-factorio profile (states 5.2; 5.2 distilled from stock 5.2.1, the base of Factorio's fork)
    local rf = pg.GUARDS.parses({ data = { profile = 'lua-factorio' } }, nil, B, A)[1]
    eq(pg.FAIL, rf.verdict, 'Factorio (5.2) reserves goto')
    ok(rf.why:find('5.2', 1, true), rf.why)
    -- the FIELD position too: 5.4 refuses `t.goto` as well as `local goto`
    with_profile('5.4', function (st)
        eq(pg.FAIL, pg.GUARDS.parses(st, nil, B, { ['a.lua'] = 'local y = t.goto\n' })[1].verdict, 'a field name is an identifier')
    end)
end)

test('planguards: an UNSTATED or UNDISTILLED Lua version is no-claim, never a silent refusal (CART-1012)', function ()
    if not ready() then skip('no lua parser') end
    local B, A = { ['a.lua'] = 'local x = 1\n' }, { ['a.lua'] = 'local goto = 1\n' }
    local r = pg.GUARDS.parses(nil, nil, B, A)[1]
    eq(pg.NO_CLAIM, r.verdict, 'no store, no profile: the version is unknown')
    ok(r.why:find('states no Lua version', 1, true), r.why)
    -- a version stated but never distilled (no interpreter answered for it): said, not inferred from a neighbour
    with_profile('9.9', function (st)
        local r2 = pg.GUARDS.parses(st, nil, B, A)[1]
        eq(pg.NO_CLAIM, r2.verdict)
        -- (since CART-1198 the COMPILE check says it first: no Lua 9.9 compiler is installed, so nothing answers for 9.9)
        ok(r2.why:find('Lua 9.9 compiler unavailable', 1, true), r2.why)
    end)
    -- and a word NO version disputes is not dragged in: an ordinary edit stays PASS with no version known
    eq(pg.PASS, pg.GUARDS.parses(nil, nil, B, { ['a.lua'] = 'local global = 1\n' })[1].verdict)
end)

test('planguards: only a reserved identifier the edit INTRODUCED counts (CART-1012)', function ()
    if not ready() then skip('no lua parser') end
    local B = { ['a.lua'] = 'local goto = 1\nreturn goto\n' }
    with_profile('5.4', function (st)
        eq(pg.PASS, pg.GUARDS.parses(st, nil, B, { ['a.lua'] = 'local goto = 2\nreturn goto\n' })[1].verdict,
            'an edit beside an existing goto variable is not its fault')
        eq(pg.FAIL, pg.GUARDS.parses(st, nil, B, { ['a.lua'] = 'local goto = 2\nreturn goto + goto\n' })[1].verdict)
        -- a real goto STATEMENT is the keyword, not an identifier
        eq(pg.PASS, pg.GUARDS.parses(st, nil, { ['a.lua'] = 'local x = 1\n' },
            { ['a.lua'] = 'for i = 1, 2 do goto continue\n::continue::\nend\n' })[1].verdict)
    end)
end)

test('planguards: a plan naming an unregistered guard FAILS rather than skipping it', function ()
    local rows, failed = pg.run(nil, { verb = 'x', guards = { 'no-such-guard' } }, {}, {})
    ok(failed, 'a declared obligation nobody can meet is a refusal, not a pass')
    eq(pg.FAIL, rows[1].verdict)
end)

-- ── enforcement, through the real driver ────────────────────────────────────

local function ingest_files(files)
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    for rel, text in pairs(files) do
        local dir = (root .. '/' .. rel):match('^(.*)/[^/]*$')
        if dir then vim.fn.mkdir(dir, 'p') end
        local fd = assert(io.open(root .. '/' .. rel, 'w')); fd:write(text); fd:close()
    end
    store.ingest(ts.extract(root))
    return store
end

local SRC = 'local function helper(x)\n    return x + 1\nend\nreturn { helper = helper }\n'

local function planned()
    local st = ingest_files({ ['m.lua'] = SRC })
    local h
    for _, n in ipairs(st.data.nodes) do
        if n.name == 'helper' and n.kind == 'function' then h = n end
    end
    if not h then return nil end
    return st, moveapply.plan_extract_ids(st, { h.id }, 'sub/h.lua')
end

-- ⚠ A MISSING GUARD LOOKED IDENTICAL TO A GUARD THAT PASSED, which is exactly
-- how moveapply and clonemerge came to write unparseable files while five
-- sibling verbs checked (CART-0770/0773). Silence is not "no obligations".
test('planguards: txn.execute REFUSES a plan that declares no guards', function ()
    if not ready() then skip('no lua parser') end
    local st, plan = planned()
    if not plan then skip('could not plan') end
    plan.guards = nil
    local entry, why = txn.execute(st, plan, 'test')
    eq(nil, entry)
    ok(why and why:find('declares no guards'), tostring(why))
end)

test('planguards: txn.execute REFUSES when a guard fails, and writes nothing', function ()
    if not ready() then skip('no lua parser') end
    local st, plan = planned()
    if not plan then skip('could not plan') end
    -- an edit callback that produces text the grammar rejects
    local entry, why = txn.execute(st, plan, 'test', function () return 'local x = \n' end)
    eq(nil, entry)
    ok(why and why:find('guard `parses` failed'), tostring(why))
    ok(why:find('%.lua'), 'and names the file: ' .. tostring(why))
end)

-- the preview COMPUTES the guards and does NOT refuse on them: seeing the broken
-- text is how you find out why, and `execute` is where the write happens
test('planguards: dryrun ATTACHES verdicts without refusing', function ()
    if not ready() then skip('no lua parser') end
    local st, plan = planned()
    if not plan then skip('could not plan') end
    local before, after = txn.dryrun(st, plan)
    ok(before and after, 'the preview still previews')
    ok(plan.guard_verdicts and #plan.guard_verdicts > 0, 'and carries what was checked')
    local m = verdicts_by_file(plan.guard_verdicts)
    ok(m['sub/h.lua'] or m['m.lua'], 'per FILE, not one verdict for the plan')
end)

-- ── the intermediary effect: previewing a state that is not on disk ─────────
--
-- ★★★ A COMPOSITION APPLIES STEP 1 TO NOTHING, STEP 2 TO THE RESULT OF STEP 1.
-- None of those middle states exists as a file, and `dryrun` read the filesystem
-- unconditionally, so a preview could only ever show what a plan does to the
-- CURRENT tree (CART-0920). The rendering side was already virtual — every
-- verb's `edits_for` takes its content as an ARGUMENT — so the read loop was the
-- whole of the binding.

local function one_plan(st, name, dest)
    local n
    for _, x in ipairs(st.data.nodes) do
        if x.name == name and (x.kind == 'function' or x.kind == 'method') then n = x end
    end
    return n and moveapply.plan_extract_ids(st, { n.id }, dest)
end

test('dryrun: opts.before previews against SUPPLIED content, not the disk', function ()
    if not ready() then skip('no lua parser') end
    local st = ingest_files { ['m.lua'] =
        'local M = {}\nfunction M.f(x) return x + 1 end\nreturn M\n' }
    local plan = one_plan(st, 'M.f', 'sub/u.lua')
    ok(plan ~= nil, 'a plan was built')

    -- the disk preview: the source file loses the function
    local b1, a1 = txn.dryrun(st, plan)
    ok(b1['m.lua']:find('M.f', 1, true), 'the disk before holds the function')
    ok(not a1['m.lua']:find('return x + 1', 1, true), 'and the after drops it')

    -- ⚠ NOW THE SAME PLAN AGAINST A STATE THAT IS NOT ON DISK. A composition's
    -- earlier step would have produced this text; nothing wrote it anywhere.
    local mid = 'local M = {}\nfunction M.f(x) return x + 99 end\n-- step 1 was here\nreturn M\n'
    local b2, a2, why2, virtual = txn.dryrun(st, plan, nil, { before = { ['m.lua'] = mid } })
    ok(b2 ~= nil, 'the virtual preview ran: ' .. tostring(why2))
    eq(mid, b2['m.lua'], 'the before is the SUPPLIED content')
    ok(a2['m.lua']:find('step 1 was here', 1, true),
        'and the after is built on it — the earlier step survives')

    -- ★ AND IT SAYS WHICH RELS WERE VIRTUAL, because a caller that gates on
    -- "has been diffed" must not accept a diff taken against content nobody can
    -- see on disk.
    eq({ 'm.lua' }, virtual)
    eq(nil, select(4, txn.dryrun(st, plan)), 'a disk preview reports no virtual rels')
end)

--- ⚠ AND THE `false` THAT MATTERS IS FOR A FILE THAT EXISTS. Where the plan
--- CREATES the file, the disk fallback also yields `false`, so both a nil-test
--- and a truthiness-test agree and the distinction is invisible — mutating
--- `~= nil` to a truthiness test passed the suite until this case existed. A
--- composition whose earlier step DELETED a file is where they diverge: nil-ness
--- honours the supplied absence and the edit refuses to build; truthiness falls
--- through and previews against the DISK CONTENT, which is a confident preview of
--- something the composition never asked for.
test('dryrun: a supplied `false` for an EXISTING file is honoured, not re-read', function ()
    if not ready() then skip('no lua parser') end
    local st = ingest_files { ['m.lua'] =
        'local M = {}\nfunction M.f(x) return x + 1 end\nreturn M\n' }
    local plan = one_plan(st, 'M.f', 'sub/u.lua')
    -- `m.lua` is on disk and is NOT in plan.creates
    local b, a, why = txn.dryrun(st, plan, nil, { before = { ['m.lua'] = false } })
    eq(nil, b, 'the plan cannot be built against an absent source')
    eq(nil, a)
    ok(tostring(why):find('m.lua', 1, true),
        'and the refusal names the file rather than previewing the disk: ' .. tostring(why))
end)

test('dryrun: a supplied `false` is a CREATE, not a missing file', function ()
    if not ready() then skip('no lua parser') end
    local st = ingest_files { ['m.lua'] =
        'local M = {}\nfunction M.f(x) return x + 1 end\nreturn M\n' }
    local plan = one_plan(st, 'M.f', 'sub/u.lua')
    -- `sub/u.lua` does not exist on disk either, but supplying `false` must go
    -- through the SAME path rather than falling back to the read and its refusal.
    -- ⚠ Testing truthiness instead of nil-ness here sends a legitimate create
    -- back to the disk read, which refuses it.
    local b, a, why = txn.dryrun(st, plan, nil, { before = { ['sub/u.lua'] = false } })
    ok(b ~= nil, 'the create previews: ' .. tostring(why))
    eq(false, b['sub/u.lua'], 'and its before is FALSE, not nil')
    ok(a['sub/u.lua'] and a['sub/u.lua']:find('M.f', 1, true), 'the new file holds the move')
end)

test('dryrun: unmentioned files still come from the disk', function ()
    if not ready() then skip('no lua parser') end
    local st = ingest_files { ['m.lua'] =
        'local M = {}\nfunction M.f(x) return x + 1 end\nreturn M\n' }
    local plan = one_plan(st, 'M.f', 'sub/u.lua')
    -- a composition supplies only what its earlier steps touched; everything
    -- else must read normally, or a partial map would blank the rest
    local b = txn.dryrun(st, plan, nil, { before = { ['sub/u.lua'] = false } })
    ok(b['m.lua'] and b['m.lua']:find('M.f', 1, true),
        'the unmentioned source is still read from disk')
end)

-- ★ COMPILING IS A FACT ABOUT THE VERSION TOO (CART-2000): spec.compiles was nvim's LuaJIT loadstring whatever the code's
-- Lua version, so a 5.4 project's `//`, `&`, `<const>` read "no longer COMPILES". Now: LuaJIT answers for LuaJIT code
-- (above), a stated PUC version's own interpreter for that version, and nothing else refuses — a LuaJIT NO for code of
-- another or an unknown version is no-claim, said with why
test('planguards: compiling is judged under the code\'s Lua version - its interpreter, or no claim (CART-2000)', function ()
    if not ready() then skip('no lua parser') end
    local B = { ['a.lua'] = 'local x = 1\n' }
    local NEW = { ['a.lua'] = 'local x = 7 // 2\nlocal y = x & 1\nlocal z <const> = 3\nreturn x, y, z\n' }
    if vim.fn.executable('lua5.4') == 1 then
        with_profile('5.4', function (st)
            eq(pg.PASS, pg.GUARDS.parses(st, nil, B, NEW)[1].verdict, 'lua5.4 compiles // & <const>')
            -- and lua5.4's own NO is a refusal: 201 locals in one function parse, 5.4 refuses them
            local names = {}
            for i = 1, 201 do names[i] = 'v' .. i end
            local r = pg.GUARDS.parses(st, nil, B, { ['a.lua'] = 'local ' .. table.concat(names, ', ') .. '\n' })[1]
            eq(pg.FAIL, r.verdict, tostring(r.why))
            ok(r.why:find('lua5.4', 1, true) and r.why:find('COMPILES', 1, true), r.why)
        end)
    end
    if vim.fn.executable('lua5.3') ~= 1 then
        with_profile('5.3', function (st)
            local r = pg.GUARDS.parses(st, nil, B, NEW)[1]
            eq(pg.NO_CLAIM, r.verdict, 'no lua5.3 here: LuaJIT\'s refusal is no answer for 5.3')
            ok(r.why:find('Lua 5.3 compiler unavailable', 1, true), r.why)
        end)
    end
    -- (unstated version: every INSTALLED compiler answers since CART-1198 — lua5.4 takes `//` `&` `<const>`)
    if vim.fn.executable('lua5.4') == 1 then
        eq(pg.PASS, pg.GUARDS.parses(nil, nil, B, NEW)[1].verdict, 'unstated version: an installed 5.4 accepts it')
    end
    -- what LuaJIT accepts still passes with no version known (the parse passed too)
    eq(pg.PASS, pg.GUARDS.parses(nil, nil, B, { ['a.lua'] = 'local x = 2\n' })[1].verdict)
end)

-- CART-1198 (the user: "the target version might not be always available and we should be able to gracefully handle
-- that"): with no version stated every INSTALLED compiler answers — all refusing is a refusal naming the versions
-- checked and those it could not check; a STATED version whose compiler is absent is said, never borrowed from LuaJIT.
test('planguards: no version stated — every installed compiler refusing is a FAIL naming what was and was not checked (CART-1198)', function ()
    if not ready() then skip('no lua parser') end
    -- a raw newline inside a short string: tree-sitter parses it, no Lua compiles it
    local r = pg.GUARDS.parses(nil, nil, { ['a.lua'] = 'local s = "ab"\nreturn s\n' }, { ['a.lua'] = 'local s = "a\nb"\nreturn s\n' })[1]
    eq(pg.FAIL, r.verdict, tostring(r.why))
    ok(r.why:find('every installed Lua compiler refuses it', 1, true) and r.why:find('LuaJIT:', 1, true), r.why)
    local missing = {}
    for _, v in ipairs(require('cartograph.luadialect').VERSIONS) do
        if v ~= 'jit' then
            if vim.fn.executable('lua' .. v) == 1 then ok(r.why:find('(lua' .. v .. ': Lua ' .. v .. ')', 1, true), 'checked ' .. v .. ': ' .. r.why)
            else missing[#missing + 1] = v end
        end
    end
    if #missing > 0 then
        ok(r.why:find('not checked — no compiler installed for Lua ' .. table.concat(missing, ', '), 1, true), r.why)
    end
end)

test('planguards: a STATED version whose compiler is absent is "unavailable" — LuaJIT\'s yes is no answer for it either (CART-1198)', function ()
    if not ready() then skip('no lua parser') end
    local v
    for _, x in ipairs({ '5.5', '5.3' }) do if vim.fn.executable('lua' .. x) ~= 1 then v = x; break end end
    if not v then skip('every PUC Lua is installed here') end
    with_profile(v, function (st)
        local r = pg.GUARDS.parses(st, nil, { ['a.lua'] = 'local x = 1\n' }, { ['a.lua'] = 'local x = 2\nreturn x\n' })[1]
        eq(pg.NO_CLAIM, r.verdict, 'LuaJIT accepts it, but LuaJIT is not Lua ' .. v)
        ok(r.why:find('Lua ' .. v .. ' compiler unavailable', 1, true), r.why)
    end)
end)

test('planguards: no version stated — ONE installed compiler accepting is enough, LuaJIT included (`1LL` is LuaJIT-only) (CART-1198)', function ()
    if not ready() then skip('no lua parser') end
    local r = pg.GUARDS.parses(nil, nil, { ['a.lua'] = 'local x = 1\n' }, { ['a.lua'] = 'local x = 1LL\nreturn x\n' })[1]
    eq(pg.PASS, r.verdict, 'LuaJIT compiles an int64 literal no PUC Lua takes: it compiles under some Lua — ' .. tostring(r.why))
end)
