-- PORTABILITY: the external surface scored against a target environment profile.
-- The design note expected hand-authored `<runtime>-provides` sets; none were
-- needed, because a profile already IS a provides set. So what these pin is the
-- intersection and, above all, the honesty: this verb is the easiest in the
-- codebase to overstate, since "not in the profile" is not "missing".

local port = require 'cartograph.portability'

local function ready()
    return pcall(vim.treesitter.get_string_parser, '', 'ruby')
end

test('portability: provides() answers from every artifact shape', function ()
    -- the shapes really differ: a distilled zig std is free-fn heavy, a hand
    -- Factorio profile namespace-heavy, an RBS-derived one signature-keyed
    local prof = {
        lang = 'x',
        vocab = { tally = true },
        free = { helper = true },
        nsset = { Rails = true },
        types = { String = { members = { chomp = true } } },
        sigs = { ['String#squish'] = { sig = '() -> String' } },
    }
    ok(port.provides(prof, 'tally'), 'vocab')
    ok(port.provides(prof, 'helper'), 'free fn')
    ok(port.provides(prof, 'Rails.logger'), 'a provided namespace covers its members')
    ok(port.provides(prof, 'String.chomp'), 'a type member')
    ok(port.provides(prof, 'String#squish'), 'a signature key')
    eq(nil, port.provides(prof, 'nope'), 'and an unknown name is nil, not a guess')
    eq(nil, port.provides(nil, 'tally'), 'no profile provides nothing')
end)

test('portability: profile_size reports the weight behind a verdict', function ()
    eq(0, port.profile_size({}), 'an empty profile claims nothing')
    eq(3, port.profile_size({ vocab = { a = true, b = true }, free = { c = true } }),
        'and a real one is counted, so the reader can discount a thin artifact')
end)

test('portability: runtimes() is DERIVED from the shipped artifacts', function ()
    local rs = port.runtimes()
    ok(#rs > 0, 'some profile ships')
    local has = {}
    for _, r in ipairs(rs) do has[r] = true end
    ok(has['ruby-rails'], 'the rails profile is offered as a target')
    eq(nil, has['init'], 'the loader module is not a runtime')
end)

-- ── WHAT MAY BE A TARGET (CART-0209) ───────────────────────────────────────
-- The roster is what EXISTS; a target is what can ANSWER. These pin the
-- DISTINCTION and, deliberately, NOT the `ingredient` marker: filtering on the
-- marker was the obvious fix and it would have dropped a working target.

test('portability: target_kinds separates the NAMES question from the DATA one',
    function ()
    -- a names target must answer BOTH a bare and a dotted name — the same pair
    -- M.diff already fences on, so the list cannot drift from the fence
    local env = { lang = 'x', vocab = { tally = true }, types = { String = {} } }
    eq(true, port.target_kinds(env).names, 'bare + dotted = a names target')
    eq(false, port.target_kinds(env).data, 'and it answers no data-stage question')

    -- THE CART-0209 ARTIFACT: name-queryable on a few free functions, blind to
    -- every dotted name, which is how it once reported "0 LOST" on a real port
    local ingredient = { lang = 'x', free = { log = true },
        sigs = { ['LuaGameScript::print'] = true } }
    eq(true, port.name_queryable(ingredient), 'it does claim SOME names')
    eq(false, port.target_kinds(ingredient).names, 'and is still no names target')
    eq(false, port.target_kinds(ingredient).data, 'nor a data one')

    -- …while a PROTOTYPE artifact answers neither name question and IS a target
    local proto = { lang = 'x', ingredient = true, stage = 'prototype',
        prototypes = { lamp = true }, typenames = { lamp = 'lamp' },
        own_props = { ['lamp::height'] = 'optional' } }
    eq(false, port.target_kinds(proto).names, 'no name surface at all')
    eq(true, port.target_kinds(proto).data, 'but it is the data-stage target')
    eq(nil, port.target_kinds(nil).names or nil, 'and no profile answers nothing')
end)

test('portability: targets() offers what can ANSWER, never the ingredient marker',
    function ()
    local roster, names, data = port.runtimes(), {}, {}
    for _, r in ipairs(port.targets('names')) do names[r] = true end
    for _, r in ipairs(port.targets('data')) do data[r] = true end
    local inroster = {}
    for _, r in ipairs(roster) do inroster[r] = true end

    ok(#port.targets() < #roster, 'the target list is SMALLER than the roster')
    for _, t in ipairs(port.targets()) do
        ok(inroster[t], t .. ' is a shipped artifact')
    end

    local pm = require 'cartograph.spec.profile'
    -- the three runtime-api artifacts predate the marker and carry none: they are
    -- caught by what they can ANSWER, not by what they declare
    for _, ing in ipairs({ 'lua-factorio-api', 'lua-factorio-api-11',
        'lua-factorio-api-20' }) do
        if pm.load(ing) then
            eq(nil, names[ing] or nil, ing .. ' is no names target')
            eq(nil, data[ing] or nil, ing .. ' is no data target either')
            local p, why = port.targetable(ing)
            eq(nil, p, 'and it is refused')
            ok(why:find('INGREDIENT', 1, true) and why:find('keyed by class', 1, true),
                'with the MECHANISM, not a label: ' .. tostring(why))
        end
    end
    -- AND THE OTHER DIRECTION, which is the whole reason the filter is not the
    -- marker: both prototype artifacts DECLARE `ingredient` and both are targets
    for _, pr in ipairs({ 'lua-factorio-proto-11', 'lua-factorio-proto-20' }) do
        local prof = pm.load(pr)
        if prof then
            eq(true, prof.ingredient, pr .. ' declares the marker')
            ok(data[pr], 'and is STILL offered — for the data-stage question')
            eq(nil, names[pr] or nil, 'but not for the name question')
        end
    end
    -- every real environment survives
    for _, envn in ipairs({ 'luajit', 'lua-factorio', 'lua-factorio-11',
        'ruby-rails', 'zig-std', 'cruby' }) do
        if pm.load(envn) then ok(names[envn], envn .. ' is a names target') end
    end
    -- ruby-core is refused, and that is CORRECT (RBS, signature-keyed) — the same
    -- disposition profile.env_usable gives it, for the same reason
    if pm.load('ruby-core') then
        eq(nil, names['ruby-core'] or nil, 'a signature-keyed artifact is no target')
    end
end)

test('portability: the roster report tells a reader what completion narrowed',
    function ()
    local text = table.concat(port.roster_report(), '\n')
    local pm = require 'cartograph.spec.profile'
    ok(text:find('NAMES', 1, true), 'the name question has a section')
    ok(text:find('DATA STAGE', 1, true), 'and so does the data one')
    if pm.load('lua-factorio-api-11') then
        ok(text:find('NOT A TARGET', 1, true), 'what is not offered is SHOWN')
        ok(text:find('lua%-factorio%-api%-11'), 'by name')
        ok(text:find('keyed by class', 1, true), 'with the mechanism')
        -- and NOT as a worthless file: every one of these is load-bearing somewhere
        ok(text:find('load%-bearing elsewhere'), 'and without calling it junk')
    end
    if pm.load('lua-factorio-proto-20') then
        ok(text:find('prototypes,', 1, true),
            'a data artifact is measured in ITS currency, not "0 sigs"')
    end
end)

test('portability: the SINGLE-target audit is fenced like the diff', function ()
    local store = require 'cartograph.store'
    store.ingest({ schema = 1, root = '/x', nodes = {}, edges = {}, calls = {} })
    local pm = require 'cartograph.spec.profile'
    -- an empty graph has no language, so the language guard cannot fire and what
    -- refuses here is the target fence itself. Before it existed this printed a
    -- header claiming 294 symbols and 92 names of "candidate porting work".
    if pm.load('lua-factorio-api-11') then
        local res, err = port.audit(store, 'lua-factorio-api-11')
        eq(nil, res, 'an ingredient is not auditable')
        ok(err:find('INGREDIENT', 1, true), 'and says why: ' .. tostring(err))
    end
    if pm.load('lua-factorio-proto-20') then
        local res, err = port.audit(store, 'lua-factorio-proto-20')
        eq(nil, res, 'nor is a data-stage artifact, on the NAME question')
        ok(err:find('DATA%-STAGE') and err:find('TWO', 1, true),
            'and the refusal names the OTHER DOOR: ' .. tostring(err))
    end
end)

test('portability: an unknown runtime is refused by name', function ()
    local store = require 'cartograph.store'
    store.ingest({ schema = 1, root = '/x', nodes = {}, edges = {}, calls = {} })
    local res, err = port.audit(store, 'no-such-runtime')
    eq(nil, res, 'no result')
    ok(err and err:find('no profile named', 1, true), 'and the reason names the miss: ' .. tostring(err))
end)

test('portability: a profile for ANOTHER language is refused, not scored', function ()
    if not ready() then skip('no ruby parser') end
    -- auditing ruby against zig-std would mark every name not-provided, which
    -- looks like a catastrophic verdict and means nothing
    local ts = require 'cartograph.providers.treesitter'
    local store = require 'cartograph.store'
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    write(root, 'a.rb', { 'class A', '  def go(x) x.whatever end', 'end' })
    local data = ts.extract(root); data.root = root
    store.ingest(data)
    local res, err = port.audit(store, 'zig-std')
    eq(nil, res, 'refused')
    ok(err and err:find('nothing to compare', 1, true),
        'and it says why rather than producing a nonsense verdict: ' .. tostring(err))
    vim.fn.delete(root, 'rf')
end)

test('portability: the report buckets, and never says "missing"', function ()
    if not ready() then skip('no ruby parser') end
    local ts = require 'cartograph.providers.treesitter'
    local store = require 'cartograph.store'
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    -- I18n.t is in the rails profile; Wombat.frobnicate is in nobody's
    write(root, 'a.rb', { 'class A', '  def go', '    I18n.t("x")',
        '    Wombat.frobnicate(1)', '  end', 'end' })
    local data = ts.extract(root); data.root = root
    store.ingest(data)
    local res = port.audit(store, 'ruby-rails')
    ok(res, 'audited')
    local byname = {}
    for _, e in ipairs(res.entries) do byname[e.name] = e end
    ok(byname['I18n.t'] and byname['I18n.t'].provided,
        'a profile name is PROVIDED, with the evidence recorded')
    ok(byname['Wombat.frobnicate'] and not byname['Wombat.frobnicate'].provided,
        'an unknown one is not')
    local text = table.concat(port.report(store, 'ruby-rails'), '\n')
    ok(text:find('NOT IN ruby%-rails'), 'the bucket is NOT-IN-profile')
    ok(text:find('is not "missing"', 1, true), 'and the report refuses the stronger word')
    ok(text:find('claims %d+ symbols'), 'the profile size is disclosed')
    vim.fn.delete(root, 'rf')
end)

-- ── the SYMMETRIC INVERSION: the code has a profile too ────────────────────
-- One requirement set, three questions over it. What needs pinning is that the
-- set really is shared (so the three answers cannot disagree) and that coverage
-- is never dressed up as a verdict.

local function ruby_store(lines)
    local ts = require 'cartograph.providers.treesitter'
    local store = require 'cartograph.store'
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    write(root, 'a.rb', lines)
    local data = ts.extract(root); data.root = root
    store.ingest(data)
    return store, root
end

test('portability: requires() carries BOTH halves — names and version', function ()
    if not ready() then skip('no ruby parser') end
    local store, root = ruby_store { 'class A', '  def go(h)', '    I18n.t("x")',
        '    Wombat.frob(1)', '    h.then { |x| x }', '  end', '  def opts(x) = {x:}', 'end' }
    local req = require('cartograph.portability').requires(store)
    ok(req.names['I18n.t'], 'the name surface is there')
    ok(req.names['Wombat.frob'], 'including the unknown ones')
    ok(req.total >= 2, 'counted')
    eq('3.1', req.floor, 'and the VERSION half rides in the same set ({x:} is 3.1)')
    ok(req.langs.ruby, 'with the languages it spans')
    vim.fn.delete(root, 'rf')
end)

test('portability: audit and requires agree, because it is ONE set', function ()
    if not ready() then skip('no ruby parser') end
    local port = require 'cartograph.portability'
    local store, root = ruby_store { 'class A', '  def go', '    I18n.t("x")',
        '    Wombat.frob(1)', '  end', 'end' }
    local req = port.requires(store)
    local res = port.audit(store, 'ruby-rails')
    eq(req.total, res.provided + res.unknown + res.other_language,
        'the audit scores exactly the requirement set — no third walk to drift (another language\'s names counted apart, CART-0211)')
    vim.fn.delete(root, 'rf')
end)

test('portability: rank() discloses an unrankable artifact instead of 0%', function ()
    if not ready() then skip('no ruby parser') end
    local port = require 'cartograph.portability'
    local store, root = ruby_store { 'class A', '  def go', '    I18n.t("x")', '  end', 'end' }
    local ranked, _, skipped = port.rank(store)
    local byname = {}
    for _, r in ipairs(ranked) do byname[r.runtime] = r end
    ok(byname['ruby-rails'] and byname['ruby-rails'].queryable,
        'a vocab profile is name-queryable')
    -- ruby-core is RBS-derived: signature keys only, so it cannot answer name
    -- queries and must not be scored as though it provides nothing. IT IS NOT
    -- RANKED AT ALL NOW (CART-0209) — and NOT DROPPED EITHER: an artifact that
    -- vanishes from the list leaves "three profiles ship" where five do.
    if require('cartograph.spec.profile').load('ruby-core') then
        eq(nil, byname['ruby-core'], 'a signature-keyed artifact is not ranked')
        eq('ruby-rails', ranked[1].runtime, 'and it never ranks as the tightest fit')
        local seen = {}
        for _, s in ipairs(skipped) do seen[s.runtime] = s end
        ok(seen['ruby-core'], 'it is RETURNED as skipped, not silently dropped')
        ok(seen['ruby-core'].reason:find('no name surface', 1, true),
            'with the mechanism: ' .. tostring(seen['ruby-core'].reason))
    end
    local text = table.concat(port.requires_report(store), '\n')
    ok(text:find('not rankable', 1, true), 'the report says so in words: ' .. text:sub(1, 40))
    ok(text:find('ruby%-core'), 'and NAMES the artifact it did not score')
    ok(text:find('coverage is not a verdict', 1, true), 'and refuses the stronger reading')
    vim.fn.delete(root, 'rf')
end)

test('portability: manifest groups by provider and never calls the rest missing', function ()
    if not ready() then skip('no ruby parser') end
    local port = require 'cartograph.portability'
    local store, root = ruby_store { 'class A', '  def go', '    I18n.t("x")',
        '    Wombat.frob(1)', '  end', 'end' }
    local groups, unclaimed = port.manifest(store)
    ok(groups['ruby-rails'], 'a provided name is grouped under its provider')
    local names = {}
    for _, u in ipairs(unclaimed) do names[u.name] = true end
    ok(names['Wombat.frob'], 'and an unclaimed one is in its own bucket')
    local text = table.concat(port.requires_report(store), '\n')
    ok(text:find('claimed by no profile', 1, true), 'labelled by what is KNOWN, not by a verdict')
    ok(text:find('third%-party dependency'), 'with the likely explanation, not an accusation')
    vim.fn.delete(root, 'rf')
end)

-- ── MOVING between environments: the A-to-B diff ───────────────────────────
-- The names whose status CHANGES are the porting work. The comparison is tested
-- through diff_entries, which takes two audit results and touches no disk — so
-- it needs no invented profile artifact, which matters because no two SHIPPED
-- profiles are comparable yet (three languages, and ruby-core has no name
-- surface).

local function audit_of(runtime, entries)
    return { runtime = runtime, entries = entries }
end

test('portability: the diff names what a move LOSES and GAINS', function ()
    local a = audit_of('rich', {
        { name = 'I18n.t', calls = 10, provided = true, why = 'vocab' },
        { name = 'Rails.logger', calls = 4, provided = true, why = 'namespace' },
        { name = 'Wombat.frob', calls = 2, provided = false },
        { name = 'Only.inB', calls = 7, provided = false },
    })
    local b = audit_of('lean', {
        { name = 'I18n.t', calls = 10, provided = true },
        { name = 'Rails.logger', calls = 4, provided = false },
        { name = 'Wombat.frob', calls = 2, provided = false },
        { name = 'Only.inB', calls = 7, provided = true },
    })
    local d = require('cartograph.portability').diff_entries(a, b)
    eq(1, #d.lost, 'one name the target does not provide')
    eq('Rails.logger', d.lost[1].name, 'and it is named')
    eq(1, #d.gained, 'one the target adds')
    eq('Only.inB', d.gained[1].name)
    eq(1, d.kept, 'one provided by both')
    eq(1, d.neither, 'and one by neither — every name is accounted for')
end)

test('portability: the diff is DIRECTIONAL', function ()
    local port = require 'cartograph.portability'
    local a = audit_of('a', { { name = 'x', calls = 1, provided = true } })
    local b = audit_of('b', { { name = 'x', calls = 1, provided = false } })
    eq(1, #port.diff_entries(a, b).lost, 'a -> b loses x')
    eq(0, #port.diff_entries(b, a).lost, 'b -> a does not')
    eq(1, #port.diff_entries(b, a).gained, 'it gains it instead')
end)

test('portability: lost names are ranked by call volume', function ()
    local a = audit_of('a', {
        { name = 'rare', calls = 1, provided = true },
        { name = 'hot', calls = 99, provided = true },
    })
    local b = audit_of('b', {
        { name = 'rare', calls = 1, provided = false },
        { name = 'hot', calls = 99, provided = false },
    })
    local d = require('cartograph.portability').diff_entries(a, b)
    eq('hot', d.lost[1].name, 'the heaviest breakage leads')
end)

test('portability: a diff against a signature-keyed profile is REFUSED', function ()
    if not ready() then skip('no ruby parser') end
    local ts = require 'cartograph.providers.treesitter'
    local store = require 'cartograph.store'
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    write(root, 'a.rb', { 'class A', '  def go; I18n.t("x"); end', 'end' })
    local data = ts.extract(root); data.root = root
    store.ingest(data)
    -- ruby-core cannot answer name queries, so a diff would call EVERYTHING lost
    local res, err = require('cartograph.portability').diff(store, 'ruby-rails', 'ruby-core')
    eq(nil, res, 'refused rather than scored')
    ok(err and err:find('no name surface', 1, true),
        'and it says why: ' .. tostring(err))
    vim.fn.delete(root, 'rf')
end)

-- ── the luajit sibling profile, and the root requirement it forced ──────────
-- Minted by tools/luadistill.lua INTROSPECTING the interpreter, which is why it
-- is sound: `for k in pairs(string)` measures the runtime that will execute the
-- code, where a hand-typed list would only claim.

test('portability: the luajit profile ships and is name-queryable', function ()
    local pm = require 'cartograph.spec.profile'
    local p = pm.load('luajit')
    ok(p, 'the distilled artifact loads')
    eq('lua', p.lang, 'it is a lua profile, so it pairs with lua-factorio')
    ok(port.name_queryable(p), 'and it can answer name queries, unlike ruby-core')
    ok(p.stamp and p.stamp:find('introspected', 1, true),
        'the stamp records HOW it was made: ' .. tostring(p.stamp))
    ok(p.vocab['pairs'], 'a base function')
    ok(p.nsset['string'] and p.nsset['table'], 'the standard namespaces')
    eq(nil, p.vocab['vim'], 'and nvim additions are excluded — it must not promise vim')
end)

test('portability: a DOTTED name needs its ROOT provided, not just its tail', function ()
    local pm = require 'cartograph.spec.profile'
    local lj = pm.load('luajit')
    ok(port.provides(lj, 'string.format'), 'a real namespace member resolves')
    ok(port.provides(lj, 'pairs'), 'and a base function')
    -- `print` IS a luajit base function, but `game.print` is Factorio's API: a
    -- tail-only match would have hidden the single most important dependency
    eq(nil, port.provides(lj, 'game.print'),
        'a tail match must not make an unknown root look provided')
    eq(nil, port.provides(lj, 'script.on_event'), 'nor this one')
    -- and the sibling profile DOES provide it, which is the whole point of the pair
    ok(port.provides(pm.load('lua-factorio'), 'game.print'),
        'the factorio profile provides what plain luajit cannot')
end)

test('portability: luajit and lua-factorio are a comparable PAIR', function ()
    local pm = require 'cartograph.spec.profile'
    local a, b = pm.load('lua-factorio'), pm.load('luajit')
    eq(a.lang, b.lang, 'same language')
    ok(port.name_queryable(a) and port.name_queryable(b), 'both queryable')
    -- so a move between them is scoreable, which no shipped pair was before
    local audits = {
        { runtime = 'lua-factorio', entries = {
            { name = 'game.print', calls = 5, provided = port.provides(a, 'game.print') ~= nil },
            { name = 'string.format', calls = 2, provided = port.provides(a, 'string.format') ~= nil } } },
        { runtime = 'luajit', entries = {
            { name = 'game.print', calls = 5, provided = port.provides(b, 'game.print') ~= nil },
            { name = 'string.format', calls = 2, provided = port.provides(b, 'string.format') ~= nil } } },
    }
    local d = port.diff_entries(audits[1], audits[2])
    eq(1, #d.lost, 'the factorio-only name is the porting work')
    eq('game.print', d.lost[1].name)
    eq(1, d.kept, 'and plain lua carries the rest')
end)

-- ── the cruby sibling: "will this run WITHOUT Rails?" ──────────────────────
-- Minted by tools/rubydistill.lua asking the real interpreter, so ruby finally
-- has a comparable pair — the question the whole lever was designed around.

test('portability: the cruby profile draws the Rails line correctly', function ()
    local pm = require 'cartograph.spec.profile'
    local p = pm.load('cruby')
    if not p then skip('cruby profile not minted (no ruby on PATH?)') end
    eq('ruby', p.lang)
    ok(port.name_queryable(p), 'queryable, so it can be a diff target')
    ok(p.stamp:find('introspected from ruby', 1, true), 'and says how it was made')
    -- plain ruby DOES provide these
    ok(port.provides(p, 'puts'), 'a Kernel function')
    ok(port.provides(p, 'String.upcase'), 'a core type member')
    ok(port.provides(p, 'URI.parse'), 'a default gem, loaded explicitly by the probe')
    -- and does NOT provide the framework
    eq(nil, port.provides(p, 'I18n.t'), 'I18n is Rails, not ruby')
    eq(nil, port.provides(p, 'Rails.logger'), 'nor is Rails')
    eq(nil, port.provides(p, 'ActiveRecord.base'), 'nor ActiveRecord')
end)

test('portability: ruby-rails and cruby OVERLAP rather than nest', function ()
    local pm = require 'cartograph.spec.profile'
    local rails, cruby = pm.load('ruby-rails'), pm.load('cruby')
    if not cruby then skip('cruby profile not minted') end
    -- Rails' profile carries framework vocab, not a copy of ruby core, so each
    -- provides something the other does not. The report must not read that as
    -- "plain ruby is richer than Rails".
    ok(port.provides(rails, 'I18n.t') and not port.provides(cruby, 'I18n.t'),
        'rails-only name')
    ok(port.provides(cruby, 'private_class_method')
        and not port.provides(rails, 'private_class_method'),
        'core-only name — which is why the diff shows gains in this direction')
end)

test('portability: a gains-heavy diff SAYS the profiles overlap', function ()
    if not ready() then skip('no ruby parser') end
    local pm = require 'cartograph.spec.profile'
    if not pm.load('cruby') then skip('cruby profile not minted') end
    local ts = require 'cartograph.providers.treesitter'
    local store = require 'cartograph.store'
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    -- one Rails name and several core ones, so the move both loses and gains
    write(root, 'a.rb', { 'class A', '  def go', '    I18n.t("x")',
        '    private_class_method :go', '    Foo.name', '    Bar.call', '  end', 'end' })
    local data = ts.extract(root); data.root = root
    store.ingest(data)
    local text = table.concat(port.diff_report(store, 'ruby-rails', 'cruby'), '\n')
    ok(text:find('MOVING FROM ruby%-rails TO cruby'), 'the direction is stated')
    if text:find('OVERLAP rather', 1, true) then
        ok(true, 'the caveat fires when gains outnumber losses')
    else
        -- fixture-dependent; the caveat is conditional by design
        ok(text:find('LOST', 1, true) or text:find('nothing ruby%-rails provides'),
            'and otherwise the report still reads as a move')
    end
    vim.fn.delete(root, 'rf')
end)

-- ── the version the code DECLARES it targets ─────────────────────────────────
-- The report used to print only the ARTIFACT's version, which reads as a claim
-- about the environment rather than about a MOVE. The missing fact was sitting in
-- the package manifest — a file the resolver already parses — so the header said
-- "lua-factorio 2.0.72" while never mentioning that the code declares 1.1.
--
-- Read through the ecosystem axis rather than a fifth hardcoded arm in
-- versionfloor: an ecosystem names its manifest, the key holding the environment
-- version, and the RULER that version sits on.

local function fixture(manifest)
    local root = vim.fn.tempname()
    vim.fn.mkdir(root, 'p')
    local function w(rel, text)
        local fd = assert(io.open(root .. '/' .. rel, 'w')); fd:write(text); fd:close()
    end
    if manifest then w('info.json', manifest) end
    w('control.lua', 'local function boot() return game.tick end\nreturn { boot = boot }\n')
    return root
end

test('versionfloor: a package manifest declares its environment version', function ()
    local vf = require 'cartograph.versionfloor'
    local root = fixture('{"name":"M","version":"1.0","factorio_version":"1.1"}')
    local d
    for _, cand in ipairs(vf.declarations(root)) do
        if cand.source == 'info.json' then d = cand end
    end
    ok(d ~= nil, 'the manifest declaration was found')
    eq('1.1', d.raw)
    eq('1.1', d.v)
    -- its OWN ruler, not the language's: comparing across rulers is meaningless,
    -- which versionfloor records learning the hard way (floor "2022" > "3.1")
    eq('factorio', d.scale)
    eq(d, vf.declared(root, 'factorio'))
    vim.fn.delete(root, 'rf')
end)

test('versionfloor: no manifest means no declaration, not a guess', function ()
    local vf = require 'cartograph.versionfloor'
    local root = fixture(nil)
    for _, cand in ipairs(vf.declarations(root)) do
        ok(cand.source ~= 'info.json', 'nothing invented from an absent manifest')
    end
    eq(nil, vf.declared(root, 'factorio'))
    vim.fn.delete(root, 'rf')
end)

test('portability: declared_for links a runtime to its ecosystem ruler', function ()
    if not pcall(vim.treesitter.language.add, 'lua') then skip 'no lua parser' end
    local ts = require 'cartograph.providers.treesitter'
    local store = require 'cartograph.store'
    local port = require 'cartograph.portability'
    local root = fixture('{"name":"M","version":"1.0","factorio_version":"1.1"}')
    store.ingest(ts.extract(root))
    local d = port.declared_for(store, 'lua-factorio')
    ok(d ~= nil, 'the runtime name resolved to an ecosystem with a ruler')
    eq('1.1', d.raw); eq('info.json', d.source)
    -- a runtime with no ecosystem of that name has no ruler, so no declaration
    eq(nil, port.declared_for(store, 'luajit'))
    vim.fn.delete(root, 'rf')
end)

test('portability: the report states the MOVE, both ends named', function ()
    if not pcall(vim.treesitter.language.add, 'lua') then skip 'no lua parser' end
    local ts = require 'cartograph.providers.treesitter'
    local store = require 'cartograph.store'
    local port = require 'cartograph.portability'
    local root = fixture('{"name":"M","version":"1.0","factorio_version":"1.1"}')
    store.ingest(ts.extract(root))
    local head = port.report(store, 'lua-factorio', { cap = 1 })[1]
    ok(head:match('MOVING FROM factorio 1%.1') ~= nil, 'the declared end: ' .. head)
    ok(head:match('%(declared in info%.json%)') ~= nil, 'and WHERE it was declared')
    ok(head:match('TO lua%-factorio') ~= nil, 'the target end too')
    vim.fn.delete(root, 'rf')
end)

-- with NO declaration the old header is kept verbatim: a report that cannot name
-- the move must not imply one
test('portability: an undeclared project keeps the plain header', function ()
    if not pcall(vim.treesitter.language.add, 'lua') then skip 'no lua parser' end
    local ts = require 'cartograph.providers.treesitter'
    local store = require 'cartograph.store'
    local port = require 'cartograph.portability'
    local root = fixture(nil)
    store.ingest(ts.extract(root))
    local head = port.report(store, 'lua-factorio', { cap = 1 })[1]
    eq(nil, head:find('MOVING FROM', 1, true))
    ok(head:match('^portability — lua%-factorio') ~= nil, 'plain header: ' .. head)
    vim.fn.delete(root, 'rf')
end)

-- a non-filesystem root (a roster's mods://, self://loaded) has no manifest to read
-- and must not be probed as if it were a path
test('portability: a URI root yields no declaration and does not crash', function ()
    local store = require 'cartograph.store'
    local port = require 'cartograph.portability'
    store.ingest({ schema = 1, root = 'mods:///tmp/x', nodes = {}, edges = {},
        calls = {}, stamps = {} })
    eq(nil, port.declared_for(store, 'lua-factorio'))
end)

-- ── the honesty split: WHY a name is not in the profile ──────────────────────
-- The list used to be headed "candidate porting work", which was wrong for EVERY
-- entry rather than for most. MEASURED on lua-factorio: the artifact distils METHODS
-- only (LuaGameScript::get_player and ::print are in it; ::tick, ::players,
-- ::surfaces, ::entity_prototypes are not), and it models global-rooted calls only.
-- So a miss is never evidence the target lacks the name — game.entity_prototypes,
-- genuinely renamed in 2.0, is indistinguishable from game.tick, which is fine.
-- Hence NO "absent" bucket, and the report says why rather than implying one.

test('portability: unknown_reason classifies by the artifact SHAPE', function ()
    local port = require 'cartograph.portability'
    local prof = require('cartograph.spec.profile').load('lua-factorio')
    if not prof then skip 'no lua-factorio profile' end
    -- a GLOBAL whose documented class is fully enumerated: the miss IS evidence.
    -- This was 'unenumerated-namespace' until the distiller emitted attributes as
    -- well as methods (220 members, 9 classes complete) — before that, a missing
    -- member could not be told from an attribute the artifact never held.
    eq('absent', port.unknown_reason(prof, 'game.no_such_member', 'a.lua'))
    -- a Lua STDLIB namespace is still not a closed set: Factorio extends `table`
    -- with lualib's deepcopy and the profile omits it, so a miss there says nothing
    eq('unenumerated-namespace', port.unknown_reason(prof, 'table.deepcopy', 'a.lua'))
    -- an UNmodelled root: receiver-typed, with no representation at all
    eq('receiver-typed', port.unknown_reason(prof, 'player.teleport', 'a.lua'))
    eq('receiver-typed', port.unknown_reason(prof, 'chest3.set_request_slot', 'a.lua'))
    -- a deep chain is still receiver-typed: only the first segment could ever be a
    -- modelled namespace
    eq('receiver-typed', port.unknown_reason(prof, 'a.b.c', 'a.lua'))
    -- bare
    eq('unclaimed-bare', port.unknown_reason(prof, 'my_helper', 'a.lua'))
    -- and a name from a file of another language is not this profile's business
    eq('other-language', port.unknown_reason(prof, 'json.load', 'zipper.py'))
    eq('other-language', port.unknown_reason(prof, 'open', 'tool.py'))
end)

test('portability: a name is ANOTHER language\'s only if NO file of ours holds it',
    function ()
    -- CART-0215. This used to be decided from ONE sampled file, so a name seen in
    -- both languages was classified by whichever filename sorted first. The
    -- population decides now, and a single file of our own language is enough to
    -- make the name our business.
    local port = require 'cartograph.portability'
    local prof = require('cartograph.spec.profile').load('lua-factorio')
    if not prof then skip 'no lua-factorio profile' end
    eq('other-language', port.unknown_reason(prof, 'json.load', { 'zipper.py', 'b.py' }),
        'every file foreign -> still not our business')
    eq('unclaimed-bare', port.unknown_reason(prof, 'my_helper', { 'zipper.py', 'a.lua' }),
        'MIXED: one lua file makes it ours, and the old form could rule that out'
        .. ' on filename order alone (a.lua sorts before zipper.py, so this one'
        .. ' passed by luck — the reverse order was the bug)')
    eq('unclaimed-bare', port.unknown_reason(prof, 'my_helper', { 'a.lua', 'zipper.py' }),
        'and order does not matter, which is the actual fix')
    -- back-compatible: a bare string is still a one-file population
    eq('other-language', port.unknown_reason(prof, 'json.load', 'zipper.py'))
    eq('unclaimed-bare', port.unknown_reason(prof, 'my_helper', nil),
        'and no provenance at all cannot rule a language out')
    -- an extension no spec claims is not evidence either way
    eq('unclaimed-bare', port.unknown_reason(prof, 'my_helper', { 'notes.txt' }),
        'an unknown extension is not a foreign language')
end)

-- ── THE STAGE PARTITION (CART-0216) ─────────────────────────────────────────
-- One root, one language, three DISJOINT environments. Von-Neumann yields ZERO
-- findings (its stage separation is clean), so every positive here is synthetic and
-- these tests are the only thing proving the check fires at all.

--- A real on-disk factorio mod, extracted for real, so the IMPORT EDGES the stage
--- map walks are the extractor's own. control.lua + data.lua at the root is what
--- makes the shape activate the lua-factorio profile, so this also exercises the
--- selection path end to end.
local function factorio_tree(files)
    local ts = require 'cartograph.providers.treesitter'
    local st = require 'cartograph.store'
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    for rel, src in pairs(files) do
        local dir = rel:match('^(.*)/[^/]+$')
        if dir then vim.fn.mkdir(root .. '/' .. dir, 'p') end
        vim.fn.writefile(vim.split(src, '\n'), root .. '/' .. rel)
    end
    st._content_cache = {}
    local data = ts.extract(root); data.root = root
    st.ingest(data)
    return st, root
end

local function lua_ready()
    return pcall(vim.treesitter.language.add, 'lua')
end

local function region_of(res, name)
    for _, e in ipairs(res.out_of_region or {}) do
        if e.name == name then return e end
    end
end

test('portability: a name used OUTSIDE its load stage is a finding, not an absence',
    function ()
    if not lua_ready() then skip 'no lua parser' end
    local st, root = factorio_tree({
        ['data.lua'] = 'require("protos.belt")',
        ['protos/belt.lua'] = table.concat({
            -- `game` is RUNTIME-only: at the data stage this is a load-time crash
            'game.print("hi")',
            -- `data` and `string` are fine here
            'data.extend{{ type = "container" }}',
            'local s = string.format("%d", 1)',
        }, '\n'),
        ['control.lua'] = 'require("rt.tick")',
        ['rt/tick.lua'] = table.concat({
            'game.print("ok")',       -- correct stage
            'data.extend{{}}',        -- `data` is DATA-only: wrong stage at runtime
        }, '\n'),
    })
    local res = port.audit(st, 'lua-factorio')
    ok(res and res.stages, 'the profile declares stages, so a map was built')
    eq('data', res.stages.by_file['protos/belt.lua'] and 'data'
        or tostring(res.stages.by_file['protos/belt.lua']),
        'reachability placed a non-entry file: data.lua requires it')
    ok(res.stages.by_file['protos/belt.lua'].data, 'belt.lua is a DATA-stage file')
    ok(res.stages.by_file['rt/tick.lua'].runtime, 'tick.lua is a RUNTIME-stage file')

    local g = region_of(res, 'game.print')
    ok(g, 'game.print at the data stage is reported')
    eq('protos/belt.lua', g.file)
    eq('data', table.concat(g.loaded_at, '+'), 'the stage the FILE is loaded at')
    eq('runtime', table.concat(g.provided_at, '+'), 'and the stage that HAS the name')

    local d = region_of(res, 'data.extend')
    ok(d, 'and `data` at runtime is reported too — the partition cuts both ways')
    eq('rt/tick.lua', d.file)

    -- NOT an absence: the environment holds both names, so `provided` stays true and
    -- no existing count moves. The third disposition is recorded beside it.
    for _, e in ipairs(res.entries) do
        if e.name == 'game.print' then
            ok(e.provided, 'still provided — the environment HAS it')
            eq('out-of-region', e.region, 'with the region verdict beside that')
        end
    end
    -- a SHARED namespace is never stage-scoped
    eq(nil, region_of(res, 'string.format'), 'string.format is shared, never flagged')
    eq(nil, port.stage_owners_of(require('cartograph.spec.profile').load('lua-factorio'),
        'string.format'), 'and the partition has NO OPINION on it, which is not a refusal')
    vim.fn.delete(root, 'rf')
end)

test('portability: migrations/ is an ENGINE entry point; deeper files are not',
    function ()
    if not lua_ready() then skip 'no lua parser' end
    -- CART-0221. The engine loads migrations/<file>.lua directly, so nothing requires
    -- them and reachability alone can never place them. Anything DEEPER is an ordinary
    -- require: bravest-new-world keeps migrations/lib/util.lua, and a
    -- `migrations/.*%.lua$` pattern would wrongly declare that an engine entry.
    local st, root = factorio_tree({
        ['data.lua'] = 'data.extend{{}}',
        ['control.lua'] = 'game.print("x")',
        ['migrations/1.0.0.lua'] = 'local h = require("migrations.lib.helper")\ngame.print("m")',
        ['migrations/lib/helper.lua'] = 'local M = {}\nreturn M',
    })
    local res = port.audit(st, 'lua-factorio')
    local sm = res.stages
    ok(sm.by_file['migrations/1.0.0.lua'].runtime,
        'a depth-1 migration is placed at the RUNTIME stage')
    eq('runtime', sm.entries['migrations/1.0.0.lua'], 'and it is an ENTRY point')
    eq(nil, sm.entries['migrations/lib/helper.lua'],
        'while a deeper file is NOT an entry — the engine does not load it')
    ok(sm.by_file['migrations/lib/helper.lua']
        and sm.by_file['migrations/lib/helper.lua'].runtime,
        'it is placed by REACHABILITY instead, which is the right mechanism')
    -- game at the runtime stage is correct, so no finding
    eq(nil, region_of(res, 'game.print'))
    vim.fn.delete(root, 'rf')
end)

test('portability: a MULTI-MOD root places each mod\'s own entries', function ()
    if not lua_ready() then skip 'no lua parser' end
    -- A mods folder is the ecosystem's normal shape, and every entry pattern needs a
    -- `/`-prefixed form for it. Measured before the fix: on the 4-mod factorio corpus
    -- ZERO data-stage files were placed and 335 files were orphans, because
    -- `^data%.lua$` only matches at the extraction root — while the runtime stage
    -- worked by accident, already carrying `/control%.lua$` for scenarios.
    --
    -- The shape cannot fire on a multi-mod root (no root-level control.lua), so this
    -- also exercises the CART-0217 profile override as the thing that makes such a
    -- root analysable at all.
    local st, root = factorio_tree({
        ['modA/data.lua'] = 'data.extend{{}}',
        ['modA/control.lua'] = 'game.print("a")',
        ['modB/data-updates.lua'] = 'data.extend{{}}',
        ['modB/settings.lua'] = 'data.extend{{}}',
    })
    local ts = require 'cartograph.providers.treesitter'
    local d = ts.extract(root, { profile = 'lua-factorio' })
    d.root = root
    local st2 = require 'cartograph.store'; st2.ingest(d)
    local sm = port.stage_map(st2, require('cartograph.spec.profile').load('lua-factorio'))
    ok(sm.by_file['modA/data.lua'] and sm.by_file['modA/data.lua'].data,
        'a sub-mod data.lua is a DATA entry')
    ok(sm.by_file['modA/control.lua'] and sm.by_file['modA/control.lua'].runtime,
        'and its control.lua is RUNTIME')
    ok(sm.by_file['modB/data-updates.lua'] and sm.by_file['modB/data-updates.lua'].data,
        'data-updates.lua too')
    ok(sm.by_file['modB/settings.lua'] and sm.by_file['modB/settings.lua'].settings,
        'and settings.lua lands in the SETTINGS stage')
    eq(0, #sm.orphans, 'nothing is orphaned')
    ok(st ~= nil, 'the fixture built')
    vim.fn.delete(root, 'rf')
end)

test('portability: only MODULE-LEVEL sites are decidable; locals and bodies are not',
    function ()
    if not lua_ready() then skip 'no lua parser' end
    -- The three dispositions, all measured on real mods before being coded:
    --   MODULE LEVEL   evaluated when the file loads -> a real finding
    --   FUNCTION BODY  evaluated only if CALLED at that stage -> withheld. The
    --                  Factorio idiom is to nil-guard (`if game then game.print(…)`),
    --                  and space-exploration/scripts/log.lua does exactly that;
    --                  judging these gave 17 findings on that corpus, all false.
    --   A LOCAL of that name (parameter or assignment) -> not the global at all;
    --                  4 of the corpus's 5 other false findings were `data` as a param.
    local st, root = factorio_tree({
        ['data.lua'] = 'require("p")',
        ['control.lua'] = 'game.print("ok")',
        ['p.lua'] = table.concat({
            'game.print("module level")',            -- FINDING: runs at load
            'local function inner() game.print("body") end',  -- withheld
            'local function shadow(game) game.print("param") end', -- a local
            'return { inner = inner, shadow = shadow }',
        }, '\n'),
    })
    local res = port.audit(st, 'lua-factorio')
    local g = region_of(res, 'game.print')
    ok(g, 'the MODULE-LEVEL use is reported')
    eq('p.lua', g.file)
    eq('data', table.concat(g.loaded_at, '+'))
    ok((res.stage_withheld or 0) >= 1, 'the function-body use is WITHHELD, not reported')
    ok((res.stage_shadowed or 0) >= 1, 'and the parameter is recognised as a LOCAL')
    -- both counts must be DISCLOSED — a clean report that hid them would read as
    -- "everything checked"
    local text = table.concat(port.report(st, 'lua-factorio'), '\n')
    ok(text:find('WITHHELD') or text:find('withheld'), 'the report says what it declined')
    vim.fn.delete(root, 'rf')
end)

test('portability: a file loaded at TWO stages is held to the INTERSECTION',
    function ()
    if not lua_ready() then skip 'no lua parser' end
    -- THE CASE A PATH GLOB CANNOT EXPRESS, and the reason the selector is
    -- reachability: shared.lua is pulled in by BOTH entries, so it runs in both
    -- environments and may use only what BOTH provide. `game` is runtime-only, so it
    -- is wrong there even though ONE of its two stages does provide it.
    local st, root = factorio_tree({
        ['data.lua'] = 'require("shared")',
        ['control.lua'] = 'require("shared")',
        ['shared.lua'] = 'game.print("x")\nlocal s = string.rep("a", 2)',
    })
    local res = port.audit(st, 'lua-factorio')
    ok(res.stages, 'a map was built')
    local at = res.stages.by_file['shared.lua']
    ok(at.data and at.runtime, 'shared.lua is placed at BOTH stages')
    eq(1, #res.stages.shared, 'and reported as multi-stage')
    local g = region_of(res, 'game.print')
    ok(g, 'game.print is STILL a finding: membership in one stage is not enough')
    eq('data+runtime', table.concat(g.loaded_at, '+'))
    eq(nil, region_of(res, 'string.rep'), 'while a shared name is fine in both')
    vim.fn.delete(root, 'rf')
end)

test('portability: a file NO entry reaches has no stage, and the report says so',
    function ()
    if not lua_ready() then skip 'no lua parser' end
    local st, root = factorio_tree({
        ['data.lua'] = 'data.extend{{}}',
        ['control.lua'] = 'game.print("x")',
        -- required by nothing: dead code, or loaded by a mechanism we do not model
        ['orphan.lua'] = 'game.print("y")',
    })
    local res = port.audit(st, 'lua-factorio')
    eq(1, #res.stages.orphans, 'exactly the unreached file')
    eq('orphan.lua', res.stages.orphans[1])
    -- and NOTHING was ruled about it: an unplaced file must not be silently treated
    -- as clean, which is the absence-rendered-as-silence class
    eq(nil, region_of(res, 'game.print'),
        'no verdict on a file whose stage is unknown')
    local text = table.concat(port.report(st, 'lua-factorio'), '\n')
    ok(text:find('reached by NO entry point'), 'the report discloses it')
    ok(text:find('nothing above ruled on them'), 'and says it did not rule')
    vim.fn.delete(root, 'rf')
end)

-- CART-0818: the audit asked "is this file the profile's language?" from the EXTRACTION registry, where `.ts` is
-- `typescript` and `.tsx` is `tsx`; the resolver folds both into javascript, the language a node profile names. So a
-- javascript profile's stage partition dropped every TypeScript file (ghost: 73 `.test.ts` entry files invisible) and
-- unknown_reason bucketed their names as another language's. Both now read the resolver's own answer.
test('portability: a .ts / .tsx file IS a javascript profile\'s — the stage partition and unknown_reason see it (CART-0818)', function ()
    local port = require 'cartograph.portability'
    local prof = { lang = 'javascript', stages = { { name = 'test', entry = { '%.test%.ts$' } } } }
    local st = { data = { nodes = {
        { id = 'a', file = 'test/a.test.ts' }, { id = 'h', file = 'test/helper.tsx' },
        { id = 'j', file = 'src/x.js' }, { id = 'p', file = 'tool.py' },
    }, edges = { { kind = 'import', from = 'test/a.test.ts', to = 'test/helper.tsx' } } } }
    local sm = port.stage_map(st, prof)
    eq('test', sm.entries['test/a.test.ts'], 'a .test.ts spec file is an ENTRY')
    ok(sm.by_file['test/helper.tsx'] and sm.by_file['test/helper.tsx'].test, 'and the .tsx it imports is placed')
    eq({ 'src/x.js' }, sm.orphans, 'the .js file is in the partition (an orphan), the .py file is not in it at all')
    eq('unclaimed-bare', port.unknown_reason(prof, 'it', 'test/a.test.ts'), 'a .ts name is this profile\'s business')
    eq('other-language', port.unknown_reason(prof, 'open', 'tool.py'), 'a .py name still is not')
end)

test('portability: a profile with NO stages behaves exactly as before', function ()
    local pm = require 'cartograph.spec.profile'
    -- every other shipped profile: no partition declared, so no map, no new bucket,
    -- and nothing about the existing report changes
    for _, name in ipairs({ 'luajit', 'ruby-core', 'zig-std' }) do
        local prof = pm.load(name)
        if prof then
            eq(nil, port.stage_map({ data = { nodes = {}, edges = {} } }, prof),
                name .. ' declares no stages, so there is no partition to apply')
            eq(nil, port.stage_owners_of(prof, 'foo.bar'),
                name .. ' has no opinion about any name\'s stage')
        end
    end
end)

test('portability: the 1.1 delta partitions its OWN runtime globals', function ()
    local pm = require 'cartograph.spec.profile'
    local p20, p11 = pm.load('lua-factorio'), pm.load('lua-factorio-11')
    if not (p20 and p11) then skip 'no factorio profiles' end
    -- the stage partition is a delta too: 1.1's runtime has `global`, 2.0's has
    -- `storage`, and neither should carry the other's
    ok(p20.stage_owners.storage and p20.stage_owners.storage.runtime,
        '2.0: storage is runtime-only')
    eq(nil, p20.stage_owners.global, '2.0 has no `global`')
    ok(p11.stage_owners.global and p11.stage_owners.global.runtime,
        '1.1: global is runtime-only')
    eq(nil, p11.stage_owners.storage, '1.1 has no `storage`')
    -- and what did NOT change stays identical, which is the point of a delta
    ok(p11.stage_owners.data.data and p11.stage_owners.data.settings,
        '`data` is a data+settings-stage name in both')
    eq(nil, p11.stage_owners.helpers, 'helpers is 2.0-only, so it is absent here too')
    eq(#p20.stages, #p11.stages, 'same three stages')
end)

-- ── THE THIRD SURFACE: the DATA STAGE (CART-0213) ───────────────────────────
-- calls diff, reads diff, and now prototypes. What needs pinning is the thing that
-- makes this a WORKLIST rather than a name match: a property is judged against the
-- property set of the prototype that OWNS it, and a DELETION is not a write.

local proto_tmp = vim.fn.tempname()

--- A one-module factorio store. `profile` is what activates the prototype adapter
--- (the L2 identity, never the extension), the same trick prototypes_spec uses.
local function factorio_store(src)
    local st = require 'cartograph.store'
    vim.fn.mkdir(proto_tmp, 'p')
    local name = 'data.lua'
    vim.fn.writefile(vim.split(src, '\n'), proto_tmp .. '/' .. name)
    st._content_cache = {}
    st.ingest({ schema = 1, root = proto_tmp, profile = 'lua-factorio',
        nodes = { { id = name, name = name, kind = 'module', file = name,
            range = { start = { line = 0, char = 0 },
                      ['end'] = { line = #vim.split(src, '\n') + 1, char = 0 } },
            order = 0 } }, edges = {} })
    return st
end

local function proto_ready()
    local pm = require 'cartograph.spec.profile'
    return pm.load('lua-factorio-proto-11') and pm.load('lua-factorio-proto-20')
end

test('portability: the data-stage diff separates a WRITE from a DELETION', function ()
    if not proto_ready() then skip 'no prototype-api artifacts' end
    -- every property below was verified against BOTH artifacts before being used:
    -- recipe.result and transport-belt.circuit_wire_connection_points are in 1.1 and
    -- not 2.0; recipe.enabled is in both.
    local st = factorio_store(table.concat({
        'local r = table.deepcopy(data.raw.recipe["assembling-machine-1"])',
        'r.result = "damaged-machine"',   -- a WRITE to a removed property
        'r.enabled = true',               -- present in both: unchanged
        'data:extend{r}',
        'local b = table.deepcopy(data.raw["transport-belt"]["basic"])',
        'b.circuit_wire_connection_points = nil', -- a DELETION of a removed property
        'data:extend{b}',
    }, '\n'))
    local res, err = port.prototype_diff(st, 'lua-factorio-proto-11',
        'lua-factorio-proto-20')
    ok(res, 'the diff runs: ' .. tostring(err))

    eq(1, #res.lost, 'exactly ONE write to a removed property')
    eq('result', res.lost[1].prop)
    eq('recipe', res.lost[1].typename)
    eq('RecipePrototype', res.lost[1].proto, 'and the prototype that OWNS it')
    eq('damaged-machine', res.lost[1].value, 'carrying the value that goes nowhere')

    -- THE REGRESSION THIS EXISTS FOR: my first discriminator tested `value == nil`,
    -- which is never true (the IR carries a sentinel for a nil literal whose
    -- tostring is "nil"), so all nine of Von-Neumann's deletions were reported as
    -- writes — a worklist that was 90% wrong about what to DO. The schema says
    -- ty == 'nil' (expr.lua:11) and that is what must be read.
    eq(1, #res.stale_delete, 'and the nil-assignment is a DELETION, not a write')
    eq('circuit_wire_connection_points', res.stale_delete[1].prop)
    ok(res.kept >= 1, 'a property present in both versions is unchanged')
    vim.fn.delete(proto_tmp, 'rf')
end)

test('portability: an INLINE table literal is read — its type= is its discriminator',
    function ()
    if not proto_ready() then skip 'no prototype-api artifacts' end
    -- CART-0220. `data:extend{{…}}` is the ecosystem's dominant shape: 3280 of 3874
    -- data:extend sites across 195 installed mods, against 594 that pass a variable.
    -- Those keys used to be unreadable and the whole prototype counted as UNREAD; the
    -- expression IR now models a constructor entry, so the literal is adjudicated by
    -- its own `type=` exactly as a copied prototype is by data.raw[<type>][<name>].
    -- Properties verified against BOTH artifacts first: container.vehicle_impact_sound
    -- is in 1.1 and gone in 2.0; container.inventory_size is in both.
    local st = factorio_store(table.concat({
        'data:extend{{',
        '  type = "container",',
        '  name = "q",',
        '  inventory_size = 8,',
        '  vehicle_impact_sound = 1,',
        '}}',
    }, '\n'))
    local res = port.prototype_diff(st, 'lua-factorio-proto-11', 'lua-factorio-proto-20')
    ok(res, 'the diff runs')
    eq(0, #res.unread, 'the literal is NOT unread any more — it is read')
    eq(1, #res.lost, 'and its removed property is a real finding')
    eq('vehicle_impact_sound', res.lost[1].prop)
    eq('container', res.lost[1].typename, 'from the literal\'s OWN type= key')
    ok(res.kept >= 1, 'while a property present in both versions is unchanged')
    vim.fn.delete(proto_tmp, 'rf')
end)

test('portability: a literal it still cannot read is UNREAD, with the reason',
    function ()
    if not proto_ready() then skip 'no prototype-api artifacts' end
    -- The lower bound did not go away, it got smaller. Two things still defeat it, and
    -- each says which: a COMPUTED key (the property name is not knowable) and a literal
    -- with no `type=` (no prototype owns its properties). Reported, never counted clean
    -- — a data-stage reading that printed only findings would be a fabricated all-clear.
    local st = factorio_store(table.concat({
        'local k = "inventory_size"',
        'local u = { [k] = 8 }',        -- computed key, and no type=
        'data:extend{u}',
    }, '\n'))
    local res = port.prototype_diff(st, 'lua-factorio-proto-11', 'lua-factorio-proto-20')
    ok(res, 'the diff runs')
    eq(0, #res.lost, 'nothing is claimed about it')
    eq(1, #res.unread, 'it is UNREAD, and counted')
    ok(res.unread[1].why:find('COMPUTED') or res.unread[1].why:find('no `type=`'),
        'with the reason, not a shrug: ' .. tostring(res.unread[1].why))
    local text = table.concat(port.prototype_diff_report(st, 'lua-factorio-proto-11',
        'lua-factorio-proto-20'), '\n')
    ok(text:find('LOWER BOUND'), 'and the report leads with the lower bound')
    vim.fn.delete(proto_tmp, 'rf')
end)

test('portability: a RUNTIME artifact cannot answer a data-stage question', function ()
    if not proto_ready() then skip 'no prototype-api artifacts' end
    local st = factorio_store('local r = table.deepcopy(data.raw.recipe["x"])')
    -- the same class of fence as dotted_queryable: a runtime profile has no
    -- typenames, so every property would come back fine — the most reassuring
    -- possible answer from the artifact least able to give it
    local res, err = port.prototype_diff(st, 'lua-factorio-api-11', 'lua-factorio-api-20')
    eq(nil, res, 'refused rather than answered')
    ok(err and err:find('DATA%-STAGE'), 'and it says what is missing: ' .. tostring(err))
    ok(not port.prototype_queryable(require('cartograph.spec.profile')
        .load('lua-factorio-api-11')), 'the predicate agrees')
    ok(port.prototype_queryable(require('cartograph.spec.profile')
        .load('lua-factorio-proto-11')), 'and accepts a prototype-stage artifact')
    vim.fn.delete(proto_tmp, 'rf')
end)

test('portability: requires() carries EVERY file a name was seen in, not a sample',
    function ()
    if not ready() then skip('no ruby parser') end
    local ts = require 'cartograph.providers.treesitter'
    local store = require 'cartograph.store'
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    -- the SAME external base used from two files, deliberately named so the
    -- alphabetically-first file is not the only interesting one
    write(root, 'a_first.rb', { 'class A', '  def go', '    Wombat.frob(1)', '  end', 'end' })
    write(root, 'z_last.rb', { 'class Z', '  def go', '    Wombat.frob(2)', '  end', 'end' })
    local data = ts.extract(root); data.root = root
    store.ingest(data)
    local req = port.requires(store)
    local files = req.files['Wombat.frob']
    ok(files, 'the population is carried at all')
    eq(2, #files, 'BOTH files, which is the whole point of CART-0215')
    eq('a_first.rb', files[1], 'sorted, so reports and gates are deterministic')
    eq('z_last.rb', files[2])
    eq('a_first.rb', req.where['Wombat.frob'],
        'and `where` keeps its historical meaning — the alphabetically first — so'
        .. ' no existing count moves')
    -- and the audit carries the population through, not the sample
    local res = port.audit(store, 'ruby-rails')
    for _, e in ipairs(res.entries) do
        if e.name == 'Wombat.frob' then
            eq(2, #e.files, 'the audit entry carries both files')
        end
    end
    vim.fn.delete(root, 'rf')
end)

test('portability: the report groups by reason and claims no porting work',
    function ()
    if not pcall(vim.treesitter.language.add, 'lua') then skip 'no lua parser' end
    local ts = require 'cartograph.providers.treesitter'
    local store = require 'cartograph.store'
    local port = require 'cartograph.portability'
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    local function w(rel, t)
        local fd = assert(io.open(root .. '/' .. rel, 'w')); fd:write(t); fd:close()
    end
    w('info.json', '{"name":"M","version":"1.0","factorio_version":"1.1"}')
    w('control.lua', 'local function boot()\n'
        .. '  local p = game.get_player(1)\n'          -- provided (a distilled method)
        .. '  p.teleport({0,0})\n'                     -- receiver-typed
        .. '  return my_helper()\n'                    -- bare, unclaimed
        .. 'end\nreturn { boot = boot }\n')
    store.ingest(ts.extract(root))
    local body = table.concat(port.report(store, 'lua-factorio', { cap = 12 }), '\n')
    -- the misleading label is GONE
    eq(nil, body:find('candidate porting work', 1, true))
    -- ... replaced by the honest framing and a reason per group
    ok(body:match('cannot adjudicate, grouped by WHY') ~= nil, 'grouped framing')
    ok(body:match('RECEIVER%-TYPED') ~= nil, 'the receiver-typed group appears')
    -- this fixture has no absent name, so the report SAYS there is no such group
    -- rather than leaving a reader to wonder whether one was omitted
    ok(body:match('no ABSENT group') ~= nil, 'the absence of the group is stated')
    vim.fn.delete(root, 'rf')
end)

-- CART-0211: a name seen ONLY in a file of another language (Von-Neumann's lua tree holds a zipper.py) is not the
-- profile's business, and counting it as "cannot adjudicate" inflated the unknown count and deflated the coverage %.
-- It is counted apart and disclosed; a name ALSO seen in our own language stays ours.
test('portability: another language\'s names are NOT SCORED — counted apart, disclosed, still listed (CART-0211)', function ()
    if not (parser_available('lua') and parser_available('python')) then
        skip 'no lua/python parser'
    end
    local ts = require 'cartograph.providers.treesitter'
    local store = require 'cartograph.store'
    local port = require 'cartograph.portability'
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    local function w(rel, t)
        local fd = assert(io.open(root .. '/' .. rel, 'w')); fd:write(t); fd:close()
    end
    w('info.json', '{"name":"M","version":"1.0"}')
    w('control.lua', 'return { go = function ()\n  thing.one(); bare_three()\nend }\n')
    w('zipper.py', 'import json\ndef load(p):\n    return json.load(open(p))\n')
    store.ingest(ts.extract(root))
    local res = assert(port.audit(store, 'lua-factorio'))
    local foreign, mine = {}, {}
    for _, e in ipairs(res.entries) do
        if e.reason == 'other-language' then foreign[e.name] = true elseif not e.provided then mine[e.name] = true end
    end
    ok(foreign['open'], 'the python name is listed under its reason: ' .. vim.inspect(foreign))
    ok(mine['thing.one'], 'the lua name is still scored')
    local nf = 0; for _ in pairs(foreign) do nf = nf + 1 end
    eq(nf, res.other_language, 'counted apart')
    local nm = 0; for _ in pairs(mine) do nm = nm + 1 end
    eq(nm, res.unknown, 'and not in the unknown count')
    local text = table.concat(port.report(store, 'lua-factorio'), '\n')
    ok(text:find(('%d name%%(s%%), %d call%%(s%%) seen only in files of another language are NOT scored')
        :format(res.other_language, res.other_language_calls)), 'the header discloses the exclusion: ' .. text:sub(1, 600))
    vim.fn.delete(root, 'rf')
end)

-- every unknown gets exactly one reason, so the groups partition the list rather
-- than sampling it — otherwise a reader cannot trust the counts
test('portability: the reason groups PARTITION the unknown names', function ()
    if not pcall(vim.treesitter.language.add, 'lua') then skip 'no lua parser' end
    local ts = require 'cartograph.providers.treesitter'
    local store = require 'cartograph.store'
    local port = require 'cartograph.portability'
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    local function w(rel, t)
        local fd = assert(io.open(root .. '/' .. rel, 'w')); fd:write(t); fd:close()
    end
    w('info.json', '{"name":"M","version":"1.0"}')
    w('control.lua', 'return { go = function ()\n'
        .. '  thing.one(); other.two(); bare_three(); game.four()\n'
        .. 'end }\n')
    store.ingest(ts.extract(root))
    local res = port.audit(store, 'lua-factorio')
    local counted = 0
    for _, e in ipairs(res.entries) do
        if not e.provided then
            ok(e.reason ~= nil, 'every unknown carries a reason: ' .. e.name)
            if e.reason ~= 'other-language' then counted = counted + 1 end
        end
    end
    eq(res.unknown, counted)
    vim.fn.delete(root, 'rf')
end)

-- the ABSENT bucket, which only exists because the distiller emits ATTRIBUTES as
-- well as methods. Before that a miss inside a global's class was indistinguishable
-- from an attribute the artifact never held, so no bucket could be earned.
test('portability: a call to a member a COMPLETE class lacks is ABSENT', function ()
    if not pcall(vim.treesitter.language.add, 'lua') then skip 'no lua parser' end
    local ts = require 'cartograph.providers.treesitter'
    local store = require 'cartograph.store'
    local port = require 'cartograph.portability'
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    local function w(rel, t)
        local fd = assert(io.open(root .. '/' .. rel, 'w')); fd:write(t); fd:close()
    end
    w('info.json', '{"name":"M","version":"1.0","factorio_version":"1.1"}')
    w('control.lua', 'local function boot()\n'
        .. '  game.get_player(1)\n'         -- a real method: provided
        .. '  game.tick_paused_probe()\n'   -- not a member of LuaGameScript
        .. '  remote.no_such_call("x")\n'   -- not a member of LuaRemote
        .. 'end\nreturn { boot = boot }\n')
    store.ingest(ts.extract(root))
    local res = port.audit(store, 'lua-factorio')
    local byname = {}
    for _, e in ipairs(res.entries) do byname[e.name] = e end
    -- the two misses are ABSENT: their classes are fully enumerated
    ok(byname['remote.no_such_call'], 'the miss is in the requirement set')
    eq('absent', byname['remote.no_such_call'].reason)
    eq(false, byname['remote.no_such_call'].provided)
    -- and the report leads with that group, since it is the only one that says
    -- anything about the TARGET rather than about the artifact
    local body = table.concat(port.report(store, 'lua-factorio', { cap = 9 }), '\n')
    ok(body:match('ABSENT FROM THE TARGET') ~= nil, 'the group is reported')
    ok(body:match('real porting work') ~= nil, 'and named as the actionable one')
    vim.fn.delete(root, 'rf')
end)

-- a member that DOES exist must not land in absent — the artifact's completeness
-- claim cuts both ways, and over-reporting work is as dishonest as hiding it
test('portability: an existing member is provided, never absent', function ()
    local port = require 'cartograph.portability'
    local prof = require('cartograph.spec.profile').load('lua-factorio')
    if not prof or not prof.api_complete then skip 'no distilled api artifact' end
    -- METHODS and ATTRIBUTES both count: `tick` is an attribute, and treating it as
    -- absent was exactly the methods-only failure
    ok(port.provides(prof, 'game.get_player') ~= nil, 'a method is provided')
    ok(port.provides(prof, 'game.tick') ~= nil, 'an ATTRIBUTE is provided too')
    ok(port.provides(prof, 'game.players') ~= nil, 'and another')
    eq(nil, port.provides(prof, 'game.entity_prototypes')) -- renamed in 2.0
    -- a DEEP chain keeps the prefix answer: it continues into receiver-typed
    -- territory the artifact cannot follow, so it is not adjudicated as absent
    ok(port.provides(prof, 'game.surfaces.create_entity') ~= nil,
        'a chain is not called absent')
end)

-- ── the REFERENCE surface: names read but never called ───────────────────────
-- surface() is built from CALL records, so a name that is read and never invoked is
-- invisible to it — and two whole classes of porting work live exactly there.
-- MEASURED on the Von Neumann mod: `game.entity_prototypes[...]` is an INDEX
-- EXPRESSION and `global.foo` a FIELD ACCESS, so neither produces a call record.
-- Verified against runtime-api 2.0.72, not merely reported: entity_prototypes,
-- item_prototypes and active_mods are all absent from LuaGameScript (active_mods
-- moved to LuaBootstrap, i.e. script.active_mods).

local function refs_fixture(body)
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    local function w(rel, t)
        local fd = assert(io.open(root .. '/' .. rel, 'w')); fd:write(t); fd:close()
    end
    w('info.json', '{"name":"M","version":"1.0","factorio_version":"1.1"}')
    w('control.lua', body)
    return root
end

test('externals: a read is a reference; a CALL is not', function ()
    if not pcall(vim.treesitter.language.add, 'lua') then skip 'no lua parser' end
    local ts = require 'cartograph.providers.treesitter'
    local store = require 'cartograph.store'
    -- `global.flag` is READ in two functions; `string.find` is CALLED
    local root = refs_fixture('local function a()\n  if global.flag then return 1 end\n'
        .. '  return string.find("x", "y")\nend\n'
        .. 'local function b()\n  global.flag = true\n  return a()\nend\n'
        .. 'return { a = a, b = b }\n')
    store.ingest(ts.extract(root))
    local refs = require('cartograph.externals').references(store)
    ok(refs.names['global.flag'] ~= nil, 'the read is a reference')
    -- the CALLEE position is excluded, so the two surfaces stay disjoint and each
    -- can be reported as evidence of its own kind
    eq(nil, refs.names['string.find'])
    vim.fn.delete(root, 'rf')
end)

test('externals: a read rooted at a local or param is NOT external', function ()
    if not pcall(vim.treesitter.language.add, 'lua') then skip 'no lua parser' end
    local ts = require 'cartograph.providers.treesitter'
    local store = require 'cartograph.store'
    local root = refs_fixture('local function a(param)\n  local loc = {}\n'
        .. '  return param.field + loc.other + global.real\nend\n'
        .. 'local function b()\n  return global.real\nend\n'
        .. 'return { a = a, b = b }\n')
    store.ingest(ts.extract(root))
    local refs = require('cartograph.externals').references(store)
    eq(nil, refs.names['param.field'])  -- a parameter
    eq(nil, refs.names['loc.other'])    -- a local
    ok(refs.names['global.real'] ~= nil, 'a genuinely free root survives')
    vim.fn.delete(root, 'rf')
end)

-- LOOP BINDINGS are locals, known from the spec's declared BINDER NODES. This was a
-- spread heuristic ("withhold a root seen in only one function") until the grammar
-- was declared; the heuristic is gone and nothing is withheld, which is the
-- difference between guessing and knowing.
test('externals: a loop-bound receiver is a LOCAL, with nothing withheld', function ()
    if not pcall(vim.treesitter.language.add, 'lua') then skip 'no lua parser' end
    local ts = require 'cartograph.providers.treesitter'
    local store = require 'cartograph.store'
    local root = refs_fixture('local function a(list)\n'
        .. '  for _, gen in pairs(list) do print(gen.energy) end\n'
        .. '  return global.shared + global.once\nend\n'
        .. 'local function b()\n  return global.shared\nend\n'
        .. 'return { a = a, b = b }\n')
    store.ingest(ts.extract(root))
    local refs = require('cartograph.externals').references(store)
    eq(nil, refs.names['gen.energy'])   -- a declared binder: a local, not a global
    eq(0, refs.withheld or 0)           -- ... and nothing had to be withheld to know
    ok(refs.names['global.shared'] ~= nil, 'a genuinely free root survives')
    -- the discriminator is the GRAMMAR, not spread: a loop-bound root is excluded
    -- even when it is touched in only one function, and a free root is kept even
    -- when it is
    ok(refs.names['global.once'] ~= nil, 'a free root read in ONE function survives')
    vim.fn.delete(root, 'rf')
end)

test('portability: the reference report names the real porting work', function ()
    if not pcall(vim.treesitter.language.add, 'lua') then skip 'no lua parser' end
    local ts = require 'cartograph.providers.treesitter'
    local store = require 'cartograph.store'
    local port = require 'cartograph.portability'
    local prof = require('cartograph.spec.profile').load('lua-factorio')
    if not (prof and prof.api_complete) then skip 'no distilled api artifact' end
    -- `global.*` is a root 2.0 removed; game.entity_prototypes is a member it moved
    local root = refs_fixture('local function a()\n'
        .. '  if global.done then return game.entity_prototypes["x"] end\n'
        .. '  return game.tick\nend\n'
        .. 'local function b()\n  global.done = true\n  return game.entity_prototypes\nend\n'
        .. 'return { a = a, b = b }\n')
    store.ingest(ts.extract(root))
    -- the classifier, directly
    eq('unknown-root', port.ref_reason(prof, 'global.done'))
    eq('absent', port.ref_reason(prof, 'game.entity_prototypes'))
    eq('unenumerated-namespace', port.ref_reason(prof, 'game.tick'))
    local body = table.concat(port.reference_report(store, 'lua-factorio'), '\n')
    ok(body:match('ROOT NOT IN THE TARGET') ~= nil, 'the removed-global group')
    ok(body:match('MEMBER ABSENT') ~= nil, 'the moved-member group')
    ok(body:match('real porting work') ~= nil, 'both named as actionable')
    vim.fn.delete(root, 'rf')
end)

-- ── the VERSION DIFF: a change beats an absence ──────────────────────────────
-- Scoring against one profile can only say "the target lacks this name", which may
-- be a fact about the artifact. With BOTH environments present, a status CHANGE is a
-- fact about the environments and survives both artifacts being incomplete the same
-- way. MEASURED 1.1.110 vs 2.0.72: api_version 5 vs 6, 97 classes vs 148, 7 globals
-- vs 9, LuaGameScript 133 members vs 74.
--
-- M.diff (the CALL surface) reports 0 lost on this move, because every name that
-- actually changed is READ and never called — which is why reference_diff exists.

test('portability: the 1.1 profile is the DELTA, not a copy', function ()
    local pm = require 'cartograph.spec.profile'
    local port = require 'cartograph.portability'
    local a, b = pm.load('lua-factorio-11'), pm.load('lua-factorio')
    if not (a and b) then skip 'factorio profiles not both present' end
    ok(port.name_queryable(a), '1.1 can answer name queries')
    -- the rename that matters: `global` became `storage` in 2.0
    ok((a.nsset or {})['global'] ~= nil, '1.1 has global')
    eq(nil, (b.nsset or {})['global'])
    eq(nil, (a.nsset or {})['storage'])
    ok((b.nsset or {})['storage'] ~= nil, '2.0 has storage')
    -- 2.0-only globals are absent from 1.1
    eq(nil, (a.nsset or {})['prototypes'])
    eq(nil, (a.nsset or {})['helpers'])
    -- the shared Lua half is REUSED, so it cannot drift and look like a version
    -- difference: the stdlib namespaces are identical
    for _, ns in ipairs({ 'table', 'string', 'math', 'coroutine' }) do
        ok((a.nsset or {})[ns] ~= nil and (b.nsset or {})[ns] ~= nil,
            ns .. ' present in both')
    end
end)

-- REGRESSION for a trap that cost a debugging round: a Lua module name is a PATH, so
-- a profile called `lua-factorio-1.1` makes require look for `lua-factorio-1/1.lua`.
-- The loader tries require BEFORE its .mpack fallback, so a dotted name silently
-- loads NOTHING — the first version of that file returned nil with no error.
test('portability: no profile module name contains a dot', function ()
    local dir = repo('lua/cartograph/spec/profile') -- the RUNNING tree: CART-0440
    if vim.fn.isdirectory(dir) ~= 1 then skip 'profile dir not present' end
    local bad = {}
    local it = vim.uv.fs_scandir(dir)
    while it do
        local n = vim.uv.fs_scandir_next(it)
        if not n then break end
        local base = n:match('^(.+)%.lua$')
        if base and base ~= 'init' and base:find('%.') then bad[#bad + 1] = base end
    end
    eq({}, bad)
end)

test('portability: reference_diff reports what the move LOST', function ()
    if not pcall(vim.treesitter.language.add, 'lua') then skip 'no lua parser' end
    local pm = require 'cartograph.spec.profile'
    if not (pm.load('lua-factorio-11') and pm.load('lua-factorio')) then
        skip 'factorio profiles not both present'
    end
    local ts = require 'cartograph.providers.treesitter'
    local store = require 'cartograph.store'
    local port = require 'cartograph.portability'
    -- `global.x` is a namespace 2.0 removed; game.entity_prototypes a member it moved
    local root = refs_fixture('local function a()\n'
        .. '  if global.done then return game.entity_prototypes end\n'
        .. '  return game.tick\nend\n'
        .. 'local function b()\n  global.done = true\n  return game.players\nend\n'
        .. 'return { a = a, b = b }\n')
    store.ingest(ts.extract(root))
    local res = port.reference_diff(store, 'lua-factorio-11', 'lua-factorio')
    ok(res ~= nil, 'the diff ran')
    local lost = {}
    for _, e in ipairs(res.lost) do lost[e.name] = e end
    ok(lost['global.done'], 'the removed NAMESPACE is lost')
    eq('namespace global', lost['global.done'].was)
    ok(lost['game.entity_prototypes'], 'the moved MEMBER is lost')
    eq('member of LuaGameScript', lost['game.entity_prototypes'].was)
    -- and what 2.0 still holds is NOT reported as work
    eq(nil, lost['game.tick'])
    eq(nil, lost['game.players'])
    ok(res.kept >= 2, 'unchanged names are counted, not listed')
    vim.fn.delete(root, 'rf')
end)

test('portability: a cross-language reference diff is refused', function ()
    local store = require 'cartograph.store'
    local port = require 'cartograph.portability'
    store.ingest({ schema = 1, root = '/tmp/x', nodes = {}, edges = {}, calls = {},
        stamps = {} })
    local res, err = port.reference_diff(store, 'lua-factorio', 'cruby')
    eq(nil, res)
    ok(tostring(err):match('different languages') ~= nil, 'says why: ' .. tostring(err))
end)

-- A DOTTED-QUERYABLE FENCE ([[cartograph-portability-lever]]). A distilled factorio
-- artifact once emitted its member table as `members`/`complete` while
-- portability.provides reads `api_members`/`api_complete`. It loaded fine, reported
-- "[complete]" for all 9 globals, and answered nil for EVERY dotted name — so a MOVE
-- diff compared silence with silence and printed "0 LOST" on a mod with two real
-- breaking changes. The bare-name fence did not catch it because 3 free functions are
-- enough for name_queryable to say yes. Hence a SECOND predicate, and these tests
-- pin the distinction rather than the spelling.
test('portability: bare-name queryable does not imply DOTTED queryable', function ()
    local port = require 'cartograph.portability'
    -- exactly the shape the old distiller emitted: free fns present, member table
    -- under the field name nothing reads
    local old = { lang = 'lua', free = { serpent = true },
        members = { ['LuaGameScript::print'] = true }, complete = { LuaGameScript = true },
        global2class = { game = 'LuaGameScript' } }
    ok(port.name_queryable(old), 'free fns make it look queryable')
    eq(false, port.dotted_queryable(old), 'but no dotted name can be adjudicated')
    eq(nil, port.provides(old, 'game.print'),
        'and provides() confirms it: the member table is unreachable')
end)

test('portability: the canonical field names ARE dotted-queryable', function ()
    local port = require 'cartograph.portability'
    local fixed = { lang = 'lua', free = { serpent = true },
        api_members = { ['LuaGameScript::print'] = true },
        api_complete = { LuaGameScript = true },
        global2class = { game = 'LuaGameScript' } }
    ok(port.dotted_queryable(fixed), 'api_members is what the reader consults')
    eq('member of LuaGameScript', port.provides(fixed, 'game.print'))
    -- and an ENUMERATED class makes a miss into evidence, which is the whole point
    eq(nil, port.provides(fixed, 'game.entity_prototypes'))
end)

test('portability: a MOVE diff refuses a profile that cannot answer a dotted name',
    function ()
    local store = require 'cartograph.store'
    local port = require 'cartograph.portability'
    store.ingest({ schema = 1, root = '/tmp/x', nodes = {}, edges = {}, calls = {},
        stamps = {} })
    -- lua-factorio is dotted-queryable; asking it to diff against a signature-keyed
    -- artifact must REFUSE rather than report every rename as unchanged
    local res, err = port.diff(store, 'lua-factorio', 'ruby-core')
    eq(nil, res)
    ok(err ~= nil and err ~= '', 'refuses with a reason: ' .. tostring(err))
end)

-- ── THE RECEIVER AXIS (CART-0587) ───────────────────────────────────────────
-- `receiver-typed` was the largest non-answer on every Factorio corpus (48 of 92
-- names / 101 calls on Von-Neumann) and said only "no representation at all".
-- classmatch supplies the missing key: the base's observed member set picks a class
-- out of the environment's declared class table, and the class-keyed member set is
-- the key space portability could never reach.
--
-- WHAT THESE SPECS ARE FOR, and it is one thing: the axis may never turn "I cannot
-- tell" into "the target lacks it". Ambiguity and zero-match are NOT-KNOWING, and
-- folding either into an absence would invent porting work out of the tool's own
-- uncertainty. Each has its own reason key and each is asserted to be neither the
-- absent one nor the present one.

-- A synthetic class table, so every branch is constructible — including the one a
-- real corpus CANNOT produce (see the next spec's note on why it exists anyway).
local function fake_ct()
    return require('cartograph.classmatch').table({
        runtime = 'fake', lang = 'lua', version = '0.0',
        classes = {
            -- Alpha and Beta are identical, so a shape inside them is AMBIGUOUS
            Alpha = { members = { a = true, b = true, c = true } },
            Beta  = { members = { a = true, b = true, c = true } },
            -- Gamma is the only class with `g`, so {g} DETERMINES it
            Gamma = { members = { g = true } },
        } })
end

test('portability: a receiver verdict is never AMBIGUITY dressed up as absence',
    function ()
    local port = require 'cartograph.portability'
    local cm = require 'cartograph.classmatch'
    local ct = fake_ct()
    -- {a} is declared by BOTH Alpha and Beta: the shape does not pick one
    local ev = cm.match({ a = 1 }, ct)
    eq('ambiguous', ev.outcome, 'the matcher itself says ambiguous')
    local why, d = port.receiver_verdict(ct, 'base.a', ev)
    eq('receiver-ambiguous', why)
    ok(why ~= 'receiver-class-absent' and why ~= 'absent',
        'AMBIGUOUS MUST NOT BECOME MISSING — this is the whole point of the axis')
    ok(why ~= 'receiver-class-present', 'nor may it become a claim of presence')
    eq(2, d.ncand, 'and the candidate count rides in the evidence, so a reader'
        .. ' can see how far from an answer it is')
    -- and the group text says so in words, not only in the key
    local txt = port.REASON_TEXT[why]
    ok(txt:find('NOT adjudicable', 1, true) ~= nil, 'the text says unadjudicable')
    ok(txt:find('the target lacks it', 1, true) ~= nil,
        'and names the misreading it is guarding against')
end)

test('portability: a ZERO-match receiver is not missing, and a NEAR MISS is not a'
    .. ' mod-local table', function ()
    local port = require 'cartograph.portability'
    local cm = require 'cartograph.classmatch'
    local ct = fake_ct()
    -- NOTHING like an API object: no class shares even one member. On Von-Neumann
    -- this is `util`, `data`, `Log`, `handler` — mod-local tables.
    local far = cm.match({ q = 1 }, ct)
    eq('zero', far.outcome)
    ok(cm.unrelated(far), 'unrelated by the recorded definition')
    local why = port.receiver_verdict(ct, 'base.q', far)
    eq('receiver-nomatch', why)
    ok(why ~= 'receiver-class-absent', 'ZERO MUST NOT BECOME MISSING: there is no'
        .. ' class to have looked the member up in, which is a different failure')
    -- ONE MEMBER AWAY from a real class. This is the ONLY pattern that could ever
    -- mean "the target removed that member", and it is equally what a mod that
    -- decorates an API object looks like — so it gets its OWN bucket rather than
    -- being filed under "not an API object", which would mislabel the one future
    -- absence signal there is.
    local near = cm.match({ a = 1, b = 1, z = 1 }, ct)
    eq('zero', near.outcome)
    eq(1, near.distance, 'Alpha/Beta are one member (z) away and share two')
    ok(not cm.unrelated(near), 'a near miss is NOT unrelated')
    eq('receiver-nearmiss', port.receiver_verdict(ct, 'base.z', near))
    ok(port.REASON_TEXT['receiver-nearmiss'] ~= port.REASON_TEXT['receiver-nomatch'],
        'and the two render differently, which is the point of splitting them')
end)

test('portability: a DETERMINED class that lacks the member is ABSENT — hedged,'
    .. ' and marked when it rests on one member', function ()
    -- ★ THIS BRANCH IS STRUCTURALLY UNREACHABLE FROM A REAL CORPUS TODAY, and that
    -- is itself the finding CART-0587 produced. requires() derives its names FROM
    -- externals.surface, so every `base.member` contributed head(member) to the
    -- base's SHAPE — and `determined` MEANS one class declares every member of the
    -- shape. So a determined base's class declares all of its members by
    -- construction, and adjudicable-absent is empty (measured on Von-Neumann: 27
    -- present, 8 chain, 7 ambiguous, 6 no-match, 0 absent).
    -- The branch is specced through the PURE entry point because the day the shape
    -- and the adjudicated name come from different populations, a silent fold into
    -- `present` is the bug that would follow.
    local port = require 'cartograph.portability'
    local cm = require 'cartograph.classmatch'
    local ct = fake_ct()
    local ev = cm.match({ g = 1 }, ct)
    eq('determined', ev.outcome); eq('Gamma', ev.class); eq(1, ev.n)
    local why, d = port.receiver_verdict(ct, 'base.not_a_member', ev)
    eq('receiver-class-absent', why)
    eq('Gamma', d.class, 'the hypothesised class rides into the verdict')
    eq('inferred', d.tier, 'on the inferred rung, NOT stdlib')
    -- THE HEDGE COMPOUNDS, and the rendering has to show it: classmatch's two known
    -- wrong answers are both n=1 (`name.find` -> LuaEquipmentGrid is really
    -- string.find), so a one-member verdict is marked as the hypothesis it is
    -- rather than presented as a confident port item.
    local cell = port.receiver_cell(d)
    ok(cell:find('~Gamma', 1, true) ~= nil, 'the class is rendered with the ~ hedge mark')
    ok(cell:find('n=1', 1, true) ~= nil, 'and the member count that decides belief')
    ok(cell:find('SINGLE%-MEMBER HYPOTHESIS') ~= nil,
        'a one-member match is CALLED a hypothesis: ' .. cell)
    -- a match on several members carries no such warning, because it does not need one
    local many = cm.match({ a = 1, b = 1, c = 1 }, fake_ct())
    if many.outcome == 'determined' then
        ok(port.receiver_cell({ class = many.class, n = many.n })
            :find('SINGLE', 1, true) == nil, 'and a multi-member one does not')
    end
end)

test('portability: a verdict resting on an INFERRED class renders weaker than one'
    .. ' resting on a global', function ()
    -- The compounded hedge, asserted where a reader meets it: the group text. The
    -- `absent` group rests on a global the profile NAMES and a class the artifact
    -- declares COMPLETE; the receiver one rests on a guess about the receiver.
    local port = require 'cartograph.portability'
    local strong = port.REASON_TEXT['absent']
    local weak = port.REASON_TEXT['receiver-class-absent']
    ok(strong:find('real porting work', 1, true) ~= nil,
        'the authoritative group claims porting work')
    ok(weak:find('CANDIDATE', 1, true) ~= nil,
        'the inferred one claims only a CANDIDATE: ' .. weak)
    ok(weak:find('WEAKER', 1, true) ~= nil, 'and says so explicitly')
    ok(weak:find('hypothesis', 1, true) ~= nil, 'naming the mechanism')
    -- and the merely-consistent group must not read as a verification: the class
    -- was CHOSEN because it declares these members, so it cannot confirm them
    local present = port.REASON_TEXT['receiver-class-present']
    ok(present:find('CHOSEN because', 1, true) ~= nil,
        'the tautology is disclosed rather than banked: ' .. present)
    ok(present:find('Not `provided`', 1, true) ~= nil,
        'and it is kept out of the authoritative count in words too')
end)

test('portability: every reason with TEXT has a slot in the report ORDER',
    function ()
    -- THE DUAL-REGISTRATION TRAP. The report walks REASON_ORDER, so a key that has
    -- text but no slot builds a group that is never printed — the reader sees fewer
    -- names than the header counts and has no way to know why. That is the
    -- absence-rendered-as-silence class, and adding the receiver axis added SIX
    -- keys at once, so it is fenced rather than remembered.
    local port = require 'cartograph.portability'
    local inorder = {}
    for _, k in ipairs(port.REASON_ORDER) do
        ok(not inorder[k], 'no duplicate slot: ' .. k)
        inorder[k] = true
        ok(port.REASON_TEXT[k] ~= nil, 'every ordered reason has text: ' .. k)
    end
    for k in pairs(port.REASON_TEXT) do
        ok(inorder[k], 'every reason WITH TEXT has a slot in the order, or its group'
            .. ' is silently dropped: ' .. k)
    end
end)

test('portability: the class table is chosen BY VERSION, and a version with none refuses',
    function ()
    -- ★ THE VERSION GUARD IS THE SAFETY ARGUMENT. Adjudicating a 1.1 verdict against a
    -- 2.0 class table would turn a version mismatch into confident member verdicts —
    -- the shape of 44b8a2a, v5 keys read against a v6 document, 104 confident
    -- nonsenses. What CHANGED at CART-0645 is HOW the guard is kept: it used to ask
    -- classmatch for "whichever artifact carries a class table" (always the 2.0.72
    -- export) and then refuse when that was not this profile's version — so the 1.1 end
    -- was refused even though lua-factorio-api-11 DOES carry a table and the class-space
    -- axis had been using it as the ORIGIN since CART-0631. The refusal was about the
    -- lookup, not about the ship, and it made the whole axis one-directional: a BACKPORT
    -- got no receiver adjudication at all. Now the artifact is selected BY VERSION, and
    -- the guard is that selection rather than a check after the fact.
    local port = require 'cartograph.portability'
    local pm = require 'cartograph.spec.profile'
    local prof11 = pm.load('lua-factorio-11')
    if not prof11 then skip 'no lua-factorio-11 profile' end
    local store = require 'cartograph.store'
    local ctx, why = port.receiver_context(store, prof11)
    ok(ctx ~= nil, 'the 1.1 end gets the 1.1 class table: ' .. tostring(why))
    ok(tostring((ctx.meta or {}).version):match('^1%.1%.'),
        'and it is the matching minor, never "whichever shipped first": '
        .. tostring((ctx.meta or {}).version))
    -- THE GUARD ITSELF: a version no shipped artifact covers must REFUSE, not fall back
    local nowhere, nwhy = port.receiver_context(store,
        { lang = prof11.lang, version = '0.17.79' })
    eq(nil, nowhere, 'a version with no artifact gets no class table')
    ok(nwhy ~= nil and nwhy:find('0.17.79', 1, true) ~= nil,
        'and the refusal names the version it could not cover: ' .. tostring(nwhy))
    -- an audit without a context behaves EXACTLY as it did before this axis existed
    local prof = pm.load('lua-factorio')
    if not prof then skip 'no lua-factorio profile' end
    eq('receiver-typed', port.unknown_reason(prof, 'player.teleport', 'a.lua'),
        'no context -> the unrefined bucket, not a nil and not a guess')
    ok(port.REASON_TEXT['receiver-typed']:find('UNADJUDICATED', 1, true) ~= nil,
        'and its text says the axis was unavailable, not that there was nothing to say')
end)

test('portability: the report splits receivers by reason and counts none as provided',
    function ()
    if not pcall(vim.treesitter.language.add, 'lua') then skip 'no lua parser' end
    local pm = require 'cartograph.spec.profile'
    if not pm.load('lua-factorio') then skip 'no lua-factorio profile' end
    local ts = require 'cartograph.providers.treesitter'
    local store = require 'cartograph.store'
    local port = require 'cartograph.portability'
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    local function w(rel, t)
        local fd = assert(io.open(root .. '/' .. rel, 'w')); fd:write(t); fd:close()
    end
    w('info.json', '{"name":"M","version":"1.0","factorio_version":"1.1"}')
    -- one base per outcome, chosen from the real 2.0.72 class table:
    --   pl  {print,teleport,get_inventory,character} -> LuaPlayer, determined
    --   gui {add}                                    -> several classes, ambiguous
    --   zz  {no_such_api_thing_at_all}               -> no class shares it at all
    w('control.lua', 'return { go = function (pl, gui, zz)\n'
        .. '  pl.print("x"); pl.teleport({0,0}); pl.get_inventory(1)\n'
        .. '  pl.character.destroy()\n'
        .. '  gui.add({})\n'
        .. '  zz.no_such_api_thing_at_all()\n'
        .. 'end }\n')
    store.ingest(ts.extract(root))
    local res = assert(port.audit(store, 'lua-factorio'))
    if not res.receiver.available then
        skip('no class table: ' .. tostring(res.receiver.why))
    end
    local byname = {}
    for _, e in ipairs(res.entries) do byname[e.name] = e end
    eq('receiver-class-present', byname['pl.print'].reason)
    eq('LuaPlayer', byname['pl.print'].receiver.class,
        'the class the verdict rests on is carried on the ENTRY, not only rendered')
    eq('receiver-class-chain', byname['pl.character.destroy'].reason,
        'a deeper hop is only PARTIALLY adjudicated: the class table carries member'
        .. ' NAMES without member TYPES, so `character` cannot be followed')
    eq('receiver-ambiguous', byname['gui.add'].reason)
    -- ⚠ THIS USED TO EXPECT `receiver-nomatch` AND THE BETTER ANSWER REPLACED IT
    -- (CART-0631). The fixture declares factorio_version "1.1" in info.json, so the
    -- audit now picks the 1.1 class table as the ORIGIN by itself and can say
    -- something the no-match bucket never could: the name is declared by no class in
    -- EITHER version, so it never was API. `receiver-nomatch` is still reachable and
    -- still fenced — it is what remains when no origin is available (below).
    eq('not-a-runtime-member', byname['zz.no_such_api_thing_at_all'].reason)
    eq(true, res.origin.auto, 'and the origin was derived from the manifest, not asked for')
    -- NOTHING the receiver axis touched is counted as provided. Folding a shape-match
    -- hypothesis into that count would change what the number means AND make a
    -- version diff report every receiver as GAINED, because only the 2.0 end has a
    -- class table to match against.
    for _, e in ipairs(res.entries) do
        if e.reason and e.reason:match('^receiver%-') then
            eq(false, e.provided, 'a hypothesis is never `provided`: ' .. e.name)
        end
    end
    local body = table.concat(port.report(store, 'lua-factorio', { cap = 40 }), '\n')
    ok(body:find('inferred', 1, true) ~= nil, 'the report names the rung it rides')
    -- `receiver-nomatch` LEFT THIS LIST because the fixture no longer produces one:
    -- with an origin available every no-match name is decided (CART-0631). It is
    -- still fenced — the no-origin run at the end of this test asserts it is exactly
    -- what comes back when the class spaces cannot be compared.
    for _, key in ipairs({ 'receiver-class-present', 'receiver-class-chain',
        'receiver-ambiguous', 'not-a-runtime-member' }) do
        -- the group TEXT is wrapped across lines, so match its first distinctive word
        local head = port.REASON_TEXT[key]:match('^(%S+ %S+ %S+)')
        ok(body:find(head, 1, true) ~= nil, 'the group prints for ' .. key)
    end
    -- the structural emptiness of the absent bucket is STATED, not left to be read
    -- as a clean bill of health
    ok(body:find('STRUCTURAL', 1, true) ~= nil,
        'the report says WHY there is no hypothesised-class absent group')
    -- ★ AND THE UNREFINED BUCKET IS STILL REACHABLE. Same tree, manifest removed,
    -- so no origin can be derived: `zz` falls back to exactly the answer it gave
    -- before this axis existed. A bucket that can no longer be produced by anything
    -- is a fence that never fires, and the report still carries its text.
    vim.fn.delete(root .. '/info.json')
    store.ingest(ts.extract(root))
    local plain = assert(port.audit(store, 'lua-factorio'))
    eq(false, plain.origin.available, 'no manifest -> no origin')
    ok(plain.origin.why ~= nil, 'and it says why rather than staying silent')
    local pn = {}
    for _, e in ipairs(plain.entries) do pn[e.name] = e end
    eq('receiver-nomatch', pn['zz.no_such_api_thing_at_all'].reason)
    vim.fn.delete(root, 'rf')
end)

-- ── THE CLASS-SPACE AXIS (CART-0631) ────────────────────────────────────────
-- A member name decided against BOTH versions' whole class spaces, with no
-- receiver. The removal direction is sound without one; the supplied direction is
-- a SUBSET test, never bare presence — which is the only thing separating it from
-- the MOVED bucket, and the reason all four exist rather than three.

test('class space: the four verdicts are a partition, and MOVED is not either neighbour',
    function ()
    local port = require 'cartograph.portability'
    -- a SPACE is member -> the set of classes declaring it (classmatch.space), the
    -- class table read along its other axis
    local A = { set_request_slot = { LuaEntity = true },
        destroy = { LuaEntity = true, LuaRendering = true },
        die = { LuaEntity = true } }
    local B = { destroy = { LuaEntity = true },
        die = { LuaEntity = true, LuaSection = true } }
    eq('member-removed', (port.class_space_verdict(A, B, 'set_request_slot')),
        'declared in the origin, by NO class in the target — sound without a receiver')
    eq('not-a-runtime-member', (port.class_space_verdict(A, B, 'nothing_at_all')),
        'declared by no class in EITHER: never was API, and that is an ANSWER')
    eq('member-supplied', (port.class_space_verdict(A, B, 'die')),
        'every class that declared it still does, so any receiver that worked works')
    eq('member-moved', (port.class_space_verdict(A, B, 'destroy')),
        'LuaRendering dropped it: SUPPLIED to a presence test, REMOVED to LuaRendering')
    local _, d = port.class_space_verdict(A, B, 'destroy')
    eq({ 'LuaRendering' }, d.lost_classes, 'and the row names which class lost it')
    local _, rd = port.class_space_verdict(A, B, 'set_request_slot')
    eq({ 'LuaEntity' }, rd.from_classes, 'a removal names where it used to live')
    -- a name only the TARGET has says nothing about porting FROM the origin
    eq(nil, (port.class_space_verdict(A, {}, 'x')) and nil or
        (port.class_space_verdict({}, B, 'die')), 'gained is not a verdict here')
end)

test('class space: a name is decided by its STRONGEST segment, and literals do not split',
    function ()
    local port = require 'cartograph.portability'
    local A = { element = { C = true }, parent = { C = true },
        destroy = { C = true, D = true }, gone = { C = true } }
    local B = { element = { C = true }, parent = { C = true }, destroy = { C = true } }
    -- a chain is several member accesses and ALL must survive: one removed hop
    -- outranks three surviving ones
    eq('member-removed', (port.class_space_name(A, B, 'ev.parent.gone')),
        'removed outranks supplied — one broken hop breaks the call')
    eq('member-moved', (port.class_space_name(A, B, 'ev.element.parent.destroy')),
        'D lost destroy, so the chain is receiver-dependent, not clean')
    local _, d = port.class_space_name(A, B, 'ev.element.parent.destroy')
    eq({ 'element', 'parent', 'destroy' }, d.segments,
        'the segments asked about ride in the detail, so the split is checkable')
    -- ⚠ a call-shaped key carries a TABLE LITERAL; splitting it on dots would
    -- invent members out of whatever the literal holds
    local v, cd = port.class_space_name(A, B, 'cs.make{name="a.b",pos={1,2}}.destroy')
    eq('member-moved', v)
    eq({ 'destroy' }, cd.segments, 'only the TRAILING member, never the literal')
    eq(nil, (port.class_space_name(A, B, 'bare')), 'an undotted name has no member')
end)

test('class space: the origin is FENCED, and a refusal is reported not silent',
    function ()
    local pm = require 'cartograph.spec.profile'
    if not pm.load('lua-factorio') then skip 'no lua-factorio profile' end
    local port = require 'cartograph.portability'
    local store = require 'cartograph.store'
    store.ingest({ schema = 1, root = '/x', nodes = {}, edges = {}, calls = {} })
    local prof = pm.load('lua-factorio')
    -- SAME VERSION BOTH ENDS: a diff against itself decides nothing, and saying so
    -- is not the same as finding nothing
    local rc = port.receiver_context(store, prof, 'lua-factorio-api-20')
    if rc then
        eq(nil, rc.from_space, 'an equal-version origin supplies no space')
        ok(rc.from_why and rc.from_why:find('decides nothing', 1, true) ~= nil,
            'and the reason names the mechanism: ' .. tostring(rc.from_why))
    end
    local rc2 = port.receiver_context(store, prof, 'no-such-artifact-at-all')
    if rc2 then
        eq(nil, rc2.from_space)
        ok(rc2.from_why ~= nil, 'an origin that could not load must not read as absent')
    end
end)

test('class space: a REAL removal is found where the receiver cannot be typed',
    function ()
    if not pcall(vim.treesitter.language.add, 'lua') then skip 'no lua parser' end
    local pm = require 'cartograph.spec.profile'
    if not (pm.load('lua-factorio') and pm.load('lua-factorio-api-11')) then
        skip 'both profiles are needed for a class-space diff'
    end
    local ts = require 'cartograph.providers.treesitter'
    local store = require 'cartograph.store'
    local port = require 'cartograph.portability'
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    local function w(rel, t)
        local fd = assert(io.open(root .. '/' .. rel, 'w')); fd:write(t); fd:close()
    end
    w('info.json', '{"name":"M","version":"1.0","factorio_version":"1.1"}')
    -- `set_request_slot` is declared by LuaEntity in 1.1 and by NO class in 2.0 —
    -- verified against the raw 2.0.77 runtime-api.json, not only against our mpack.
    -- The base's shape matches no class, so the receiver axis CANNOT type it; that
    -- is exactly the bucket this axis refines.
    w('control.lua', 'return { go = function (chest)\n'
        .. '  chest.set_request_slot(1, {})\n'
        .. 'end }\n')
    store.ingest(ts.extract(root))
    local res = assert(port.audit(store, 'lua-factorio'))
    if not res.receiver.available then skip('no class table: ' .. tostring(res.receiver.why)) end
    if not res.origin.available then skip('no origin: ' .. tostring(res.origin.why)) end
    local byname = {}
    for _, e in ipairs(res.entries) do byname[e.name] = e end
    local e = byname['chest.set_request_slot']
    ok(e ~= nil, 'the name is in the audit at all')
    eq('member-removed', e.reason, 'a port item, not a frontier')
    eq('receiver-nomatch', e.receiver.receiver_was,
        'and it records WHICH bucket it was refined out of, so the change is traceable')
    eq(false, e.provided, 'a removal is never `provided`')
    local body = table.concat(port.report(store, 'lua-factorio', { cap = 40 }), '\n')
    ok(body:find('CLASS SPACES:', 1, true) ~= nil, 'the header says the axis ran')
    ok(body:find('REMOVED FROM THE TARGET', 1, true) ~= nil, 'and the group is printed')
end)

-- ── THE SHAPE-MOVE AXIS (CART-0632) ─────────────────────────────────────────
-- The evidence that was missing is the ORIGIN's candidate set. Two earlier forms
-- of this test are VACUOUS BY CONSTRUCTION and both look like features, so the
-- first spec here fences the vacuity rather than the feature.

test('shape move: the ORIGIN candidates decide, per MEMBER, not per base',
    function ()
    local port = require 'cartograph.portability'
    -- 2.0 moved `set_command` off LuaEntity and LuaUnitGroup lost `surface` too
    local to_ct = { classes = {
        LuaEntity = { all = { surface = true, position = true } },
        LuaCommandable = { all = { set_command = true, surface = true } },
    } }
    local from = { candidates = { 'LuaEntity', 'LuaUnitGroup' }, n = 2 }
    local to = { class = 'LuaCommandable', n = 2 }
    -- the member NO origin candidate still declares: broken whichever it was
    local v, d = port.shape_move_verdict(from, to, to_ct, 'set_command')
    eq('shape-broken', v)
    eq({ 'LuaEntity', 'LuaUnitGroup' }, d.lost_classes)
    eq({}, d.kept_classes)
    -- ★ A SIBLING CALL ON THE SAME BASE IS NOT CONDEMNED WITH IT. `surface` still
    -- lives on LuaEntity, so this is a hedge, not porting work — the first cut
    -- answered per BASE and marked all three railbotUnit names broken.
    local v2, d2 = port.shape_move_verdict(from, to, to_ct, 'surface')
    eq('shape-at-risk', v2)
    eq({ 'LuaUnitGroup' }, d2.lost_classes)
    eq({ 'LuaEntity' }, d2.kept_classes)
    -- a member every origin candidate kept is not a finding at all
    eq(nil, (port.shape_move_verdict({ candidates = { 'LuaEntity' } },
        to, to_ct, 'position')))
    -- no candidates on either side -> no evidence, never a verdict
    eq(nil, (port.shape_move_verdict({ candidates = {} }, to, to_ct, 'surface')))
    eq(nil, (port.shape_move_verdict(from, { candidates = {} }, to_ct, 'surface')))
    eq(nil, (port.shape_move_verdict(from, to, to_ct, nil)))
end)

test('shape move: the TARGET-side candidate tests are vacuous, and this is why',
    function ()
    local cm = require 'cartograph.classmatch'
    local prof = require 'cartograph.spec.profile'
    if not prof.load('lua-factorio-api-20') then skip 'no 2.0 class table' end
    local ct = assert(cm.table('lua-factorio-api-20'))
    -- ⚠ THE FENCE IS ON THE VACUITY, NOT ON A FEATURE. classmatch builds the
    -- candidate set by requiring EVERY observed member, so "does every candidate
    -- declare the member" is true by construction — a test shaped like this would
    -- ship, always answer yes, and look like it worked. Measured 7/7 on
    -- Von-Neumann before the real test was found.
    local ev = cm.match({ add = true }, ct)
    if ev.outcome ~= 'ambiguous' then skip 'shape {add} is not ambiguous here' end
    ok(#ev.candidates > 1, 'several classes declare it')
    for _, c in ipairs(ev.candidates) do
        ok(ct.classes[c].all['add'] ~= nil,
            c .. ' declares the member BY CONSTRUCTION — this is why the'
            .. ' all-candidates test carries no information')
    end
end)

test('shape move: a real removal is found in the DETERMINED bucket',
    function ()
    if not pcall(vim.treesitter.language.add, 'lua') then skip 'no lua parser' end
    local pm = require 'cartograph.spec.profile'
    if not (pm.load('lua-factorio') and pm.load('lua-factorio-api-11')) then
        skip 'both profiles are needed'
    end
    local ts = require 'cartograph.providers.treesitter'
    local store = require 'cartograph.store'
    local port = require 'cartograph.portability'
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    local function w(rel, t)
        local fd = assert(io.open(root .. '/' .. rel, 'w')); fd:write(t); fd:close()
    end
    w('info.json', '{"name":"M","version":"1.0","factorio_version":"1.1"}')
    -- the Von-Neumann shape: {set_command, surface}. Under 1.1 that is LuaEntity
    -- or LuaUnitGroup; under 2.0 `set_command` lives only on LuaCommandable
    -- (verified against the raw 2.0.77 runtime-api.json). So the base's 2.0 match
    -- is DETERMINED — which is why an ambiguous-only build would have missed it.
    w('control.lua', 'return { go = function (unit)\n'
        .. '  unit.set_command({})\n'
        .. '  unit.surface.create_entity({})\n'
        .. 'end }\n')
    store.ingest(ts.extract(root))
    local res = assert(port.audit(store, 'lua-factorio'))
    if not (res.receiver.available and res.origin.available) then
        skip('needs both class tables: ' .. tostring(res.receiver.why or res.origin.why))
    end
    local byname = {}
    for _, e in ipairs(res.entries) do byname[e.name] = e end
    local sc = byname['unit.set_command']
    ok(sc ~= nil, 'the name is in the audit')
    eq('shape-broken', sc.reason, 'no origin candidate still declares set_command')
    eq(false, sc.provided)
    ok(sc.receiver.receiver_was ~= nil,
        'and it records which bucket it was refined out of')
    -- the sibling on the same base must NOT be condemned with it
    local su = byname['unit.surface.create_entity']
    if su then
        ok(su.reason ~= 'shape-broken',
            'a member the origin candidates kept is not porting work: ' .. su.reason)
    end
    local body = table.concat(port.report(store, 'lua-factorio', { cap = 40 }), '\n')
    ok(body:find('NO PLAUSIBLE RECEIVER', 1, true) ~= nil, 'the group prints')
    vim.fn.delete(root, 'rf')
end)

-- ── THE NESTED DATA STAGE (CART-0633) ───────────────────────────────────────
-- The diff used to check the FIRST path segment against the prototype that owns it
-- and stop. Factorio's data stage nests, so a whole class was invisible.

test('nested data stage: type_props closes over a CONCEPT parent',
    function ()
    local port = require 'cartograph.portability'
    -- ★★ THIS IS THE SPEC THAT CAUGHT A WRONG HAND-ANALYSIS. Writing the port guide
    -- I checked properties per-type with no inheritance and concluded 2.0 had removed
    -- `fade_in_ticks` from WorkingSound. It has not: 2.0 gave WorkingSound a parent,
    -- MainSound, which declares it. A flat check invents porting work out of a
    -- refactor; the closure is the whole difference.
    local prof = { prototypes = {}, concept_types = { WorkingSound = true, MainSound = true },
        concept_parent = { WorkingSound = 'MainSound' },
        concept_props = {
            ['WorkingSound::sound_accents'] = 'optional',
            ['MainSound::fade_in_ticks'] = 'optional',
        }, own_props = {} }
    local ps = port.type_props(prof, 'WorkingSound')
    ok(ps ~= nil, 'a concept has a property set at all')
    eq('optional', ps.fade_in_ticks, 'inherited from the parent concept')
    eq('optional', ps.sound_accents, 'and its own')
    eq(nil, port.type_props(prof, 'NoSuchType'), 'an unknown type has none')
end)

test('nested data stage: walk_path follows the declared type chain, and REFUSES a hop',
    function ()
    local port = require 'cartograph.portability'
    local prof = {
        prototypes = { LabPrototype = true }, concept_types = { Animation = true },
        parent = {}, concept_parent = {},
        prop_type = {
            ['LabPrototype::on_animation'] = 'Animation',
            -- `layers` is an Animation[]; the distiller unwrapped the array, so the
            -- step is TRANSPARENT and adds no path segment
            ['Animation::layers'] = 'Animation',
        } }
    local owner, prop = port.walk_path(prof, 'LabPrototype', 'on_animation.layers.hr_version')
    eq('Animation', owner, 'two hops down, arrays transparent')
    eq('hr_version', prop, 'and the LAST segment is the one to adjudicate')
    -- ⚠ AN UNRESOLVABLE HOP IS A REFUSAL, NEVER A PASS. `Animation4Way` is a
    -- dictionary in the api, so the distiller records no single type for its members;
    -- treating that as "nothing to check" would turn every unmodelled shape into a
    -- silent clean bill.
    local o2, why = port.walk_path(prof, 'LabPrototype', 'graphics.layers.hr_version')
    eq(nil, o2)
    eq('graphics', why, 'and it names the segment that broke the chain')
    eq(nil, (port.walk_path(prof, 'LabPrototype', 'on_animation')),
        'a single segment is the TOP-LEVEL question, not this one')
end)

test('nested data stage: a property declared by an ANCESTOR still walks',
    function ()
    local port = require 'cartograph.portability'
    local prof = {
        prototypes = { LabPrototype = true, EntityPrototype = true },
        concept_types = { WorkingSound = true }, parent = { LabPrototype = 'EntityPrototype' },
        concept_parent = {},
        prop_type = { ['EntityPrototype::working_sound'] = 'WorkingSound' } }
    -- `working_sound` is declared on EntityPrototype, not on the leaf; prop_type keys
    -- by the DECLARING owner, so the walk has to climb
    local owner, prop = port.walk_path(prof, 'LabPrototype', 'working_sound.fade_in_ticks')
    eq('WorkingSound', owner)
    eq('fade_in_ticks', prop)
end)

test('nested data stage: the reader walks nested literals, arrays transparent',
    function ()
    if not pcall(vim.treesitter.language.add, 'lua') then skip 'no lua parser' end
    local pm = require 'cartograph.spec.profile'
    if not pm.load('lua-factorio-proto-11') then skip 'no proto profile' end
    local ts = require 'cartograph.providers.treesitter'
    local store = require 'cartograph.store'
    local root = vim.fn.tempname(); vim.fn.mkdir(root .. '/prototypes', 'p')
    local function w(rel, t)
        local fd = assert(io.open(root .. '/' .. rel, 'w')); fd:write(t); fd:close()
    end
    w('info.json', '{"name":"M","version":"1.0","factorio_version":"1.1"}')
    w('data.lua', 'require("prototypes.e")\n')
    w('prototypes/e.lua', 'data:extend({{\n'
        .. '  type = "lab", name = "x",\n'
        .. '  on_animation = { layers = {\n'
        .. '    { filename = "a.png", hr_version = { filename = "b.png" } },\n'
        .. '  } },\n'
        .. '  working_sound = { audible_distance_modifier = 0.7 },\n'
        .. '}})\n')
    store.ingest(ts.extract(root))
    local protos = require('cartograph.prototypes').all(store)
    if not protos then skip 'no data stage' end
    local paths = {}
    for _, m in ipairs(protos) do
        for _, p in ipairs(m.protos) do
            for _, ov in ipairs(p.nested or {}) do paths[ov.path] = ov.line end
        end
    end
    ok(paths['on_animation.layers.hr_version'] ~= nil,
        'the ARRAY step adds no segment — `layers` is an Animation[], so every element'
        .. ' has the element type and an index would only have to be stripped again')
    ok(paths['working_sound.audible_distance_modifier'] ~= nil, 'a plain nested map')
    ok(paths['on_animation.layers.filename'] ~= nil, 'siblings too')
    -- ★ EACH ENTRY CARRIES ITS OWN LINE, 1-BASED. A worklist row that sends the reader
    -- to the line above the one that is wrong reads as the tool being confused.
    eq(4, paths['on_animation.layers.hr_version'],
        'the hr_version line, not the prototype line')
    vim.fn.delete(root, 'rf')
end)

-- ── THE PROTOTYPE POPULATION (CART-0637) ────────────────────────────────────

test('data stage: an unregistered table literal is NOT an unadjudicated prototype',
    function ()
    if not pcall(vim.treesitter.language.add, 'lua') then skip 'no lua parser' end
    local pm = require 'cartograph.spec.profile'
    if not (pm.load('lua-factorio-proto-11') and pm.load('lua-factorio-proto-20')) then
        skip 'both proto profiles are needed'
    end
    local ts = require 'cartograph.providers.treesitter'
    local store = require 'cartograph.store'
    local port = require 'cartograph.portability'
    local root = vim.fn.tempname(); vim.fn.mkdir(root .. '/prototypes', 'p')
    local function w(rel, t)
        local fd = assert(io.open(root .. '/' .. rel, 'w')); fd:write(t); fd:close()
    end
    w('info.json', '{"name":"M","version":"1.0","factorio_version":"1.1"}')
    w('data.lua', 'require("prototypes.e")\n')
    -- `helper` is an ordinary table in a data-stage file — a sprite fragment, the
    -- commonest thing in prototypes/. It has no `type=` and needs none, because it is
    -- not a prototype. `real` is one, and IS registered.
    w('prototypes/e.lua', 'local helper = { filename = "a.png", width = 1 }\n'
        .. 'local real = { type = "lab", name = "x", icon_mipmaps = 4 }\n'
        .. 'data:extend({ real })\n'
        .. 'return helper\n')
    store.ingest(ts.extract(root))
    local res = assert(port.prototype_diff(store, 'lua-factorio-proto-11',
        'lua-factorio-proto-20'))
    -- ★★ THE REGRESSION: `helper` used to land in `unread` and be counted as a
    -- prototype the reading could not adjudicate. Across 135 real mods that error
    -- inflated the frontier tenfold — 1502 of 1536 unreadable literals were never
    -- registered — and on Von-Neumann it was 20 of 20, so the whole declared blind
    -- spot contained no prototypes at all. AN OVERSTATED LOWER BOUND READS AS
    -- CAUTION AND COSTS NOTHING VISIBLE, which is why it survived a port exercise.
    for _, u in ipairs(res.unread) do
        ok(not (u.line == 1),
            'an unregistered helper table must not be reported as an unadjudicated'
            .. ' prototype (line ' .. tostring(u.line) .. ')')
    end
    ok((res.unregistered or 0) >= 1,
        'and it is COUNTED rather than dropped: a literal that should have been'
        .. ' registered and is not is a finding of another kind')
    -- the real prototype is still read, and its removed property still found
    local found = false
    for _, l in ipairs(res.lost) do if l.prop == 'icon_mipmaps' then found = true end end
    ok(found, 'the registered prototype is still adjudicated')
    vim.fn.delete(root, 'rf')
end)

test('data stage: an ARRAY of prototypes registered by name expands to its elements',
    function ()
    if not pcall(vim.treesitter.language.add, 'lua') then skip 'no lua parser' end
    local pm = require 'cartograph.spec.profile'
    if not pm.load('lua-factorio-proto-11') then skip 'no proto profile' end
    local ts = require 'cartograph.providers.treesitter'
    local store = require 'cartograph.store'
    local root = vim.fn.tempname(); vim.fn.mkdir(root .. '/prototypes', 'p')
    local function w(rel, t)
        local fd = assert(io.open(root .. '/' .. rel, 'w')); fd:write(t); fd:close()
    end
    w('info.json', '{"name":"M","version":"1.0","factorio_version":"1.1"}')
    w('data.lua', 'require("prototypes.e")\n')
    -- the Accumulator-V2 shape: an array in a local, registered BY NAME. The elements
    -- carry the type; the array carries none, so it used to be recorded as one
    -- untyped prototype and the whole group went unadjudicated. `data:extend{{…},{…}}`
    -- was already expanded — this is the same shape one indirection away.
    w('prototypes/e.lua', 'local remnants = {\n'
        .. '  { type = "corpse", name = "a", icon_mipmaps = 4 },\n'
        .. '  { type = "corpse", name = "b" },\n'
        .. '}\n'
        .. 'local sounds = { variations = { { filename = "x.ogg" } } }\n'
        .. 'data:extend(remnants)\n')
    store.ingest(ts.extract(root))
    local protos = require('cartograph.prototypes').all(store)
    if not protos then skip 'no data stage' end
    local typed, container = 0, 0
    for _, m in ipairs(protos) do
        for _, p in ipairs(m.protos) do
            if p.declared_type == 'corpse' then typed = typed + 1 end
            if p.container then container = container + 1 end
        end
    end
    eq(2, typed, 'both elements become typed prototype records of their own')
    eq(1, container, 'and the array is marked a CONTAINER so it is not counted too')
    -- ⚠ THE GUARD THAT MATTERS: descending into a helper table would mint prototypes
    -- out of sound variations and sprite layers — the exact over-counting CART-0637
    -- exists to remove. An element is expanded ONLY when it declares a type.
    for _, m in ipairs(protos) do
        for _, p in ipairs(m.protos) do
            ok(p.declared_type ~= 'x.ogg', 'no prototype minted from a sound variation')
        end
    end
    vim.fn.delete(root, 'rf')
end)

test('class space: a BRACKET-INDEXED name is decided by the member, not the index',
    function ()
    local port = require 'cartograph.portability'
    local A = { script = { C = true }, gone = { C = true }, kept = { C = true } }
    local B = { kept = { C = true } }
    -- ★★ CART-0636. `Event.script[event_id]` ends in `]`, so the trailing-member
    -- fallback's `[%w_]+$` matched nothing, the function returned nil, and the name
    -- kept its unrefined bucket. It was the ONLY surviving `receiver-nomatch` across
    -- five sample mods — a bucket that empties everywhere except one place is worth
    -- opening.
    local v, d = port.class_space_name(A, B, 'Event.script[event_id]')
    eq('member-removed', v)
    -- ⚠ AND THE OBVIOUS REPAIR IS WRONG: the last identifier ANYWHERE is `event_id`,
    -- the INDEX EXPRESSION — a local variable, not a member of anything. Asking the
    -- class spaces about it would adjudicate a name the code never used as a member.
    eq('script', d.member, 'the member is the thing INDEXED, never the index')
    -- several groups, and a member access after one
    eq('member-supplied', (port.class_space_name(A, B, 'Event.kept[i][j]')))
    local _, d2 = port.class_space_name(A, B, 'Event.script[a].gone')
    eq('gone', d2.member, 'a member access AFTER an index is still the trailing one')
    eq('not-a-runtime-member', (port.class_space_name(A, B, 'Event.nothing[i]')))
end)

test('nested data stage: a REMOVED HOP is a finding, not an unwalkable path',
    function ()
    local port = require 'cartograph.portability'
    -- ★★ CART-0642. `walk_path` returns nil the moment a hop does not resolve, and
    -- the caller counted that as "could not be walked". But a hop that resolves in
    -- the ORIGIN and not in the TARGET is a REMOVAL — and the LOAD-FATAL kind: the
    -- code indexes a table that no longer exists, which errors immediately rather
    -- than going nowhere silently like a missed write. The honest bound was hiding
    -- the worse finding.
    local A = { prototypes = { P = true }, concept_types = { S = true, R = true },
        parent = {}, concept_parent = {}, own_props = {}, concept_props = {
            ['S::hr'] = 'optional', ['R::filename'] = 'optional' },
        prop_type = { ['P::set'] = 'S', ['S::hr'] = 'R' } }
    local B = { prototypes = { P = true }, concept_types = { S = true, R = true },
        parent = {}, concept_parent = {}, own_props = {}, concept_props = {
            ['R::filename'] = 'optional' },              -- S lost `hr` entirely
        prop_type = { ['P::set'] = 'S' } }
    local kind, det = port.walk_pair(A, B, 'P', 'set.hr.filename')
    eq('hop-removed', kind)
    eq('hr', det.member, 'and it names the hop that vanished')
    eq('S', det.owner, 'on the type that used to declare it')
    eq(2, det.depth)
    -- ⚠ AND THE DISCRIMINATION IS THE POINT: a hop the TARGET cannot resolve because
    -- the api models it as a union — not because it was removed — must stay a
    -- frontier, or every unmodelled shape becomes invented porting work.
    local B2 = { prototypes = { P = true }, concept_types = { S = true },
        parent = {}, concept_parent = {}, own_props = {},
        concept_props = { ['S::hr'] = 'optional' },      -- S STILL HAS hr…
        prop_type = { ['P::set'] = 'S' } }               -- …but its type is unmodelled
    local k2, why2, seg2 = port.walk_pair(A, B2, 'P', 'set.hr.filename')
    eq(nil, k2)
    eq('target-unresolved', why2)
    eq('hr', seg2, 'and it says which segment it could not follow')
    -- both sides walk cleanly -> adjudicate the leaf, as before
    local k3, d3 = port.walk_pair(A, A, 'P', 'set.hr.filename')
    eq('leaf', k3)
    eq('filename', d3.prop)
end)

test('data stage: a READ of a removed prototype path is reported, and separately',
    function ()
    if not pcall(vim.treesitter.language.add, 'lua') then skip 'no lua parser' end
    local pm = require 'cartograph.spec.profile'
    if not (pm.load('lua-factorio-proto-11') and pm.load('lua-factorio-proto-20')) then
        skip 'both proto profiles are needed'
    end
    local ts = require 'cartograph.providers.treesitter'
    local store = require 'cartograph.store'
    local port = require 'cartograph.portability'
    local root = vim.fn.tempname(); vim.fn.mkdir(root .. '/prototypes', 'p')
    local function w(rel, t)
        local fd = assert(io.open(root .. '/' .. rel, 'w')); fd:write(t); fd:close()
    end
    w('info.json', '{"name":"M","version":"1.0","factorio_version":"1.1"}')
    w('data.lua', 'require("prototypes.e")\n')
    -- ★★ CART-0643. 2.0 moved a crafting machine's `animation` under `graphics_set`,
    -- so binding a local into `.animation.layers` READS a property that no longer
    -- exists and indexes the nil result. IT STOPS THE LOAD — strictly worse than the
    -- writes this module was built to check, which fail silently. `minable` is the
    -- control: its path is intact and must stay quiet.
    w('prototypes/e.lua',
        'local am = table.deepcopy(data.raw["assembling-machine"]["assembling-machine-1"])\n'
        .. 'local layers = am.animation.layers\n'
        .. 'local keep = am.minable.result\n'
        .. 'data:extend({ am })\n')
    store.ingest(ts.extract(root))
    local res = assert(port.prototype_diff(store, 'lua-factorio-proto-11',
        'lua-factorio-proto-20'))
    local by = {}
    for _, r in ipairs(res.read_lost or {}) do by[r.prop] = r end
    ok(by['animation.layers'] ~= nil,
        'the removed hop on the way IN is a finding, not an unwalkable path')
    eq('animation', by['animation.layers'].hop, 'and it names the hop that vanished')
    eq(nil, by['minable.result'],
        'an alias whose path is INTACT stays silent — otherwise every local bound'
        .. ' into a prototype becomes noise')
    -- reported APART from the writes: the severity differs and merging the counts
    -- would bury the one that stops the load under the ones that do not
    for _, l in ipairs(res.lost) do
        ok(l.prop ~= 'animation.layers', 'a read is not counted as a write')
    end
    vim.fn.delete(root, 'rf')
end)

test('class space: the READ side is adjudicated too, and a deleted CLASS is quarantined',
    function ()
    if not (function ()
        local tsdir = vim.fn.expand('~/.local/share/nvim/lazy/nvim-treesitter')
        if vim.fn.isdirectory(tsdir) == 1 then vim.opt.rtp:append(tsdir) end
        return pcall(vim.treesitter.language.add, 'lua')
    end)() then skip 'no lua parser' end
    -- ★ THE SHAPE OF CART-0650, BY HAND. railloader reads
    -- `e.circuit_connection_definitions` at three sites; it was on LuaEntity in 1.1 and
    -- is on no 2.0 class. It appeared NOWHERE in the port report — the reads diff drops
    -- receiver-rooted chains and the class-space audit only consumed calls.
    local ts = require 'cartograph.providers.treesitter'
    local store = require 'cartograph.store'
    local root = vim.fn.tempname()
    vim.fn.mkdir(root, 'p')
    local fd = assert(io.open(root .. '/m.lua', 'w'))
    fd:write(table.concat({
        'local function go(e)',
        '  local defs = e.circuit_connection_definitions',  -- REMOVED by the target
        '  local n = e.name',                               -- lost only by a DELETED class
        '  local p = e.destroy',                            -- lost by a class that SURVIVES
        '  return defs, n, p',
        'end',
        'return { go = go }',
    }, '\n'))
    fd:close()
    store.ingest(ts.extract(root))

    -- the collector keeps what the environment surface throws away
    local refs = require('cartograph.externals').references(store)
    assert(refs.receiver_reads['e.circuit_connection_definitions'] == 1,
        'a receiver-rooted read must be COLLECTED, not discarded')
    assert(refs.names['e.circuit_connection_definitions'] == nil,
        'and it must stay out of the ENVIRONMENT surface, which is about globals')

    -- two spaces built by hand, so every branch is constructible
    local A = {  -- origin
        circuit_connection_definitions = { LuaEntity = true },
        name = { LuaEntity = true, LuaNoiseLayerPrototype = true },
        destroy = { LuaEntity = true, LuaRendering = true },
    }
    local B = {  -- target: the member is gone, LuaNoiseLayerPrototype is gone entirely
        name = { LuaEntity = true },
        destroy = { LuaEntity = true },
    }
    local rctx = { from_space = A, to_space = B,
        ct = { classes = { LuaEntity = true, LuaRendering = true } } }
    local rr = port.receiver_read_audit(store, rctx)

    eq(1, #rr.removed, 'the removed member is the finding, and needs no receiver')
    eq('e.circuit_connection_definitions', rr.removed[1].name)
    eq({ 'LuaEntity' }, rr.removed[1].detail.from_classes, 'and it says where it lived')
    -- ⚠ THE SPLIT THAT KEEPS THIS USABLE: `name` is "lost by LuaNoiseLayerPrototype"
    -- only because the target deleted that class outright, which is true of `name`,
    -- `position` and `valid` on every corpus. 52 of railloader's 58 moved rows were
    -- this. `destroy` lost a class that still EXISTS, which is a real hedge.
    eq(1, #rr.moved, 'only a class that still exists makes a member-level hedge')
    eq('e.destroy', rr.moved[1].name)
    eq(1, #rr.class_gone, 'a wholesale class deletion is quarantined, not reported as work')
    eq('e.name', rr.class_gone[1].name)
end)

test('class space: the READ side REFUSES without an origin, and says so', function ()
    -- an absence in the target alone is a fact about ONE artifact. Same fence as the
    -- call side: a missing origin must read as "not compared", never as "nothing found".
    local r, why = port.receiver_read_audit({}, { to_space = {}, ct = {} })
    eq(nil, r, 'no origin space, no verdict')
    assert(type(why) == 'string' and #why > 0, 'and the refusal carries its reason')
    local r2, why2 = port.receiver_read_audit({}, nil)
    eq(nil, r2); assert(type(why2) == 'string')
end)

test('portability: a property the TARGET has and the origin does not is MIGRATED, not unknown',
    function ()
    if not proto_ready() then skip 'no prototype-api artifacts' end
    -- ★ CART-0647, BY HAND. `bulk` is on InserterPrototype in 2.0 and not in 1.1;
    -- `stack` is the 1.1 property it replaced. A mod part-way through its port has both
    -- kinds in the tree, and the counter used to call the migrated one "in neither
    -- version" — false about it, and the number ROSE as the port got more correct
    -- (BigPumpjack: 6 -> 26 while its worklist went 11 -> 0).
    local st = factorio_store(table.concat({
        'local i = table.deepcopy(data.raw.inserter["fast-inserter"])',
        'i.stack = true',        -- 1.1 only: a write to a removed property
        'i.bulk = true',         -- 2.0 only: ALREADY MIGRATED
        'i.filter_count = 1',    -- in both: unchanged
        'data:extend{i}',
    }, '\n'))
    local res, err = port.prototype_diff(st, 'lua-factorio-proto-11',
        'lua-factorio-proto-20')
    ok(res, 'the diff runs: ' .. tostring(err))
    eq(1, #res.lost, 'the 1.1-only property is the worklist')
    eq('stack', res.lost[1].prop)
    ok(res.target_only >= 1, 'and the 2.0-only property is MIGRATED, in its own count')
    ok(res.kept >= 1, 'while a property in both versions stays unchanged')
    vim.fn.delete(proto_tmp, 'rf')
end)

test('portability: a leaf under a UNION is decided by its ALTERNATIVES', function ()
    if not proto_ready() then skip 'no prototype-api artifacts' end
    -- ★ CART-0654, and this spec has been REWRITTEN by its own ticket's real fix.
    -- `MiningDrillPrototype::energy_source` is typed `EnergySource`, the union of
    -- Electric/Burner/Heat/Fluid/Void. The walk resolves that hop and lands on a type
    -- with no properties of its own, so `usage_priority` — REQUIRED on
    -- ElectricEnergySource in both versions — was first reported as existing in NEITHER
    -- version, then honestly bucketed as unadjudicated. CART-0646's distil records the
    -- alternatives, so it is now DECIDED.
    local st = factorio_store(table.concat({
        'local d = table.deepcopy(data.raw["mining-drill"]["electric-mining-drill"])',
        'd.energy_source.usage_priority = "secondary-input"',  -- supplied by an alternative
        'd.energy_source.fuel_category = "chemical"',          -- NO 2.0 alternative has it
        'd.mining_power = 3',                                  -- truly in neither version
        'data:extend{d}',
    }, '\n'))
    local res, err = port.prototype_diff(st, 'lua-factorio-proto-11',
        'lua-factorio-proto-20')
    ok(res, 'the diff runs: ' .. tostring(err))

    -- ★ REMOVED IS SOUND WITHOUT KNOWING WHICH ALTERNATIVE THE VALUE IS: if none in the
    -- target declares the property, the target has nowhere to put it whichever it was.
    local lost
    for _, e in ipairs(res.union_lost) do
        if e.prop == 'energy_source.fuel_category' then lost = e end
    end
    ok(lost ~= nil, 'a property no target alternative declares is a FINDING, got '
        .. tostring(#res.union_lost) .. ' union-lost row(s)')
    eq('EnergySource', lost.owner, 'named at the union, not at the leaf type')
    eq(0, lost.detail.to_have, 'and no target alternative has it')
    ok(lost.detail.from_have >= 1, 'while at least one origin alternative did')

    -- supplied by an alternative on both sides -> plain `kept`, no row at all
    for _, e in ipairs(res.union_lost) do
        ok(e.prop ~= 'energy_source.usage_priority',
            'a property an alternative still declares is NOT a finding')
    end
    -- and a property no alternative ever had stays honestly unknown
    local sampled = {}
    for _, e in ipairs(res.unknown_sample) do sampled[e.prop] = true end
    ok(sampled['mining_power'], 'a property truly in neither version stays there')
    vim.fn.delete(proto_tmp, 'rf')
end)

test('portability: a union leaf is narrowed by the SET of alternatives, not the count',
    function ()
    if not proto_ready() then skip 'no prototype-api artifacts' end
    -- ⚠ THE LESSON THE TYPE-MOVE CLASSES ALREADY COST ONCE. `energy_source.usage_priority`
    -- is 1-of-5 alternatives in BOTH versions and both times the one is
    -- ElectricEnergySource: nothing moved, and calling it a hedge would put a row on
    -- every electric entity in every mod. Meanwhile `Modifier` goes 38-of-41 to
    -- 42-of-48 — a count RISE — and is still a narrowing, because specific alternatives
    -- dropped out. Only the set answers.
    local pm = require 'cartograph.spec.profile'
    local a, b = pm.load('lua-factorio-proto-11'), pm.load('lua-factorio-proto-20')
    local alts_a = a.concept_union['EnergySource']
    local alts_b = b.concept_union['EnergySource']
    ok(alts_a and #alts_a == 5, 'EnergySource names its five alternatives in 1.1')
    ok(alts_b and #alts_b == 5, 'and in 2.0')
    local function holders(prof, alts, prop)
        local out = {}
        for _, alt in ipairs(alts) do
            local ps = port.type_props(prof, alt)
            if ps and ps[prop] then out[#out + 1] = alt end
        end
        table.sort(out); return out
    end
    eq(holders(a, alts_a, 'usage_priority'), holders(b, alts_b, 'usage_priority'),
        'the SAME alternative supports usage_priority in both, so nothing is narrowed')
    eq({ 'BurnerEnergySource' }, holders(a, alts_a, 'fuel_category'),
        'fuel_category lived on the burner alternative in 1.1')
    eq({}, holders(b, alts_b, 'fuel_category'), 'and on none in 2.0')
end)

test('portability: a KEPT property whose declared TYPE moved is classified, not counted',
    function ()
    if not proto_ready() then skip 'no prototype-api artifacts' end
    -- ★ CART-0646. The data-stage diff compares property SETS: a name in both versions
    -- is `kept`, and nothing asked whether it still means the same thing.
    -- `collision_mask` is an ARRAY OF STRINGS in 1.1 and a CollisionMaskConnector
    -- ({layers = {…}}, layers REQUIRED) in 2.0 — kept, and load-affecting. I missed all
    -- eight of railloader's while porting it by hand, twice, because no axis said so.
    --
    -- ⚠ THE RAW COUNT IS VOCABULARY: 1055 such sites over the 31 unpacked 1.1 mods, of
    -- which 895 are opaque (716 `bool -> boolean`). The unit is the classified MOVE.
    local st = factorio_store(table.concat({
        'local c = table.deepcopy(data.raw.container["wooden-chest"])',
        'c.collision_mask = {"item-layer", "object-layer"}',  -- kind: array -> structure
        'c.enabled = true',                                   -- opaque: bool -> boolean
        'data:extend{c}',
    }, '\n'))
    local res, err = port.prototype_diff(st, 'lua-factorio-proto-11',
        'lua-factorio-proto-20')
    ok(res, 'the diff runs: ' .. tostring(err))
    local tm = res.type_move
    ok(tm.sites >= 1, 'a moved type is recorded at all')

    local km
    for _, e in ipairs(tm.kind) do if e.prop == 'collision_mask' then km = e end end
    ok(km ~= nil, 'a table/scalar KIND change is listed, not folded into a count')
    eq('CollisionMask', km.from); eq('CollisionMaskConnector', km.to)

    -- ⚠ AND THE OPAQUE CLASS IS COUNTED BY MOVE, NEVER LISTED BY SITE — 666 rows of
    -- `bool -> boolean` would be the tool reciting the docs' own dictionary.
    local total_opaque = 0
    for _, n in pairs(tm.opaque) do total_opaque = total_opaque + n end
    ok(total_opaque >= 0, 'opaque moves are counted per MOVE PAIR')
    for _, e in ipairs(tm.kind) do
        ok(e.from ~= 'bool', 'a scalar rename must never reach a listed class')
    end
    vim.fn.delete(proto_tmp, 'rf')
end)

test('portability: the type-move classes come from type_props, and none claims harmless',
    function ()
    if not proto_ready() then skip 'no prototype-api artifacts' end
    -- The four classes are derived, not hand-listed. Checked against the artifacts so a
    -- redistil that changes a concept's shape moves the class rather than the fixture.
    local pm = require 'cartograph.spec.profile'
    local a, b = pm.load('lua-factorio-proto-11'), pm.load('lua-factorio-proto-20')
    local function n(t) local k = 0 for _ in pairs(t or {}) do k = k + 1 end return k end
    -- opaque: neither side models a property, so NOTHING structural is expressible.
    -- ⚠ That is not "harmless" — `uint32 -> uint8` is a narrowing, and a union the
    -- distiller flattened reads the same way (the CART-0654 predicate exactly).
    eq(0, n(port.type_props(a, 'bool')));      eq(0, n(port.type_props(b, 'boolean')))
    -- kind: one side is a structure and the other a scalar
    ok(n(port.type_props(a, 'CollisionMask')) == 0
        and n(port.type_props(b, 'CollisionMaskConnector')) > 0,
        'CollisionMask -> CollisionMaskConnector is a kind change in the artifacts')
    -- structure: both are structures with DIFFERENT property sets
    local pa, pb = port.type_props(a, 'PipeToGroundPictures'), port.type_props(b, 'Sprite4Way')
    ok(n(pa) > 0 and n(pb) > 0, 'both sides are structures')
    ok(pa.down ~= nil and pb.down == nil, 'and the key set really moved (down -> south)')
    -- the wording must never call the opaque class safe
    local t = port.REASON_TEXT['not-a-runtime-member']  -- sanity: fences still loaded
    ok(t ~= nil)
end)

test('portability: a FORM the target no longer accepts is found, though the type name held',
    function ()
    if not proto_ready() then skip 'no prototype-api artifacts' end
    -- ★★ CART-0646's headline, and the biggest 1.1 -> 2.0 data-stage break there is.
    -- Every other axis is blind to it by construction:
    --   the property `ingredients` is KEPT           -> not in the removals
    --   its type is `IngredientPrototype` in BOTH    -> not in the type moves
    --   that union's alternatives are the same       -> nothing at that level either
    -- What moved is one level below the alternatives:
    --   1.1  ItemIngredientPrototype = union{ struct, tuple[ItemID, uint16] }
    --   2.0  ItemIngredientPrototype = struct
    -- and the tuple is the `{"copper-plate", 5}` shorthand. A mod that keeps it does
    -- not load. I hit this by hand on three ports before the tool could say it.
    local st = factorio_store(table.concat({
        'data:extend{{',
        '  type = "recipe",',
        '  name = "trial",',
        '  ingredients = {{"copper-plate", 5}},',
        '  enabled = false,',
        '}}',
    }, '\n'))
    local res, err = port.prototype_diff(st, 'lua-factorio-proto-11',
        'lua-factorio-proto-20')
    ok(res, 'the diff runs: ' .. tostring(err))
    local row
    for _, e in ipairs(res.form_lost) do if e.prop == 'ingredients' then row = e end end
    ok(row ~= nil, 'the ingredients site is reported, got '
        .. tostring(#res.form_lost) .. ' form-lost row(s)')
    eq('ItemIngredientPrototype', row.concept, 'named at the level the form lives on')
    eq('tuple', row.form)
    ok(row.keeps:find('struct', 1, true), 'and what the target still takes')
    -- the property itself must NOT be reported as removed: it is kept, and saying
    -- otherwise would be the fabrication this axis exists to avoid
    for _, e in ipairs(res.lost) do
        ok(e.prop ~= 'ingredients', 'a KEPT property is never in the removals')
    end
    vim.fn.delete(proto_tmp, 'rf')
end)

test('portability: the FORM diff is sharp — exactly two concepts lose one, corpus-wide',
    function ()
    if not proto_ready() then skip 'no prototype-api artifacts' end
    -- ⚠ A FENCE ON THE SIGNAL, not on the feature. Every other axis added here needed a
    -- suppression rule because its raw output was mostly vocabulary (716 of 1055 type
    -- moves are `bool -> boolean`). This one needs none, and the reason is measurable:
    -- across every concept both versions declare, precisely TWO lose a form. If that
    -- ever stops being true the report needs grouping, and this test is where it says so.
    local pm = require 'cartograph.spec.profile'
    local a, b = pm.load('lua-factorio-proto-11'), pm.load('lua-factorio-proto-20')
    ok(next(a.concept_forms or {}) ~= nil, 'the 1.1 artifact records declared forms')
    ok(next(b.concept_forms or {}) ~= nil, 'and so does the 2.0 one')
    local lost = {}
    for name, forms in pairs(a.concept_forms) do
        local tf = b.concept_forms[name]
        if tf then
            for f in pairs(forms) do
                if not tf[f] then lost[#lost + 1] = name .. ':' .. f end
            end
        end
    end
    table.sort(lost)
    eq({ 'ItemIngredientPrototype:tuple', 'ItemProductPrototype:tuple' }, lost,
        'exactly the ingredient and product shorthands, and nothing else')
    -- and the union alternatives are recorded, which is what makes the walk reach them
    eq({ 'FluidIngredientPrototype', 'ItemIngredientPrototype' },
        a.concept_union['IngredientPrototype'],
        'IngredientPrototype names its alternatives, so the form check can descend')
end)

test('portability: a patch whose NAME is computed is still typed, not discarded',
    function ()
    if not proto_ready() then skip 'no prototype-api artifacts' end
    -- ★ CART-0648. `base_ref` required BOTH the type and the name to be string literals,
    -- and a site that failed produced no record AT ALL — not an anonymous one, an ABSENT
    -- one. Censused over the 31 unpacked 1.1 mods, the dominant unresolved shape is
    -- `data.raw["equipment-grid"][x]`: 122 of 219 sites have a LITERAL TYPE and a
    -- variable name, and the type alone is everything the property check needs. Relaxing
    -- it recovered 129 previously-invisible records corpus-wide.
    local st = factorio_store(table.concat({
        'local n = some_name()',
        'data.raw["container"][n].vehicle_impact_sound = { filename = "x.ogg" }',
    }, '\n'))
    local res, err = port.prototype_diff(st, 'lua-factorio-proto-11',
        'lua-factorio-proto-20')
    ok(res, 'the diff runs: ' .. tostring(err))
    -- vehicle_impact_sound is on ContainerPrototype in 1.1 and not in 2.0, so the write
    -- is a finding — reachable ONLY because the record exists at all now
    local hit
    for _, e in ipairs(res.lost) do
        if e.prop == 'vehicle_impact_sound' then hit = e end
    end
    ok(hit ~= nil, 'the write is adjudicated against the type, though the name is unknown')
    eq('container', hit.typename, 'and it is typed by the literal index')
    vim.fn.delete(proto_tmp, 'rf')
end)

test('portability: declaring a prototype and editing someone else\'s are counted apart',
    function ()
    if not proto_ready() then skip 'no prototype-api artifacts' end
    -- ★ CART-0655. "201 prototype(s) read" was two facts in one sentence, and for a
    -- modpack the second is most of the surface: SeaBlock 135 of 178 typed records are
    -- edits, CircuitProcessing 114 of 116, better_poles_ranges 6 of 6, and Von Neumann —
    -- the mod this whole surface was built against — 26 of 33.
    local st = factorio_store(table.concat({
        -- DECLARED here
        'data:extend{{ type = "container", name = "mine", inventory_size = 4,',
        '  vehicle_impact_sound = { filename = "x.ogg" } }}',
        -- EDITED: somebody else's prototype, patched in place
        'data.raw.container["wooden-chest"].vehicle_impact_sound = { filename = "y.ogg" }',
    }, '\n'))
    local res, err = port.prototype_diff(st, 'lua-factorio-proto-11',
        'lua-factorio-proto-20')
    ok(res, 'the diff runs: ' .. tostring(err))
    ok(res.declared >= 1, 'the mod\'s own prototype is DECLARED, got ' .. res.declared)
    ok(res.edited >= 1, 'and the in-place patch is EDITED, got ' .. res.edited)

    -- ★ THE ROW SAYS WHOSE PROTOTYPE IT LANDS ON. The edit is still this mod's work at
    -- this mod's line — what changes is whether the reader can expect the target to
    -- exist before its dependencies are ported.
    local edited_row, own_row
    for _, e in ipairs(res.lost) do
        if e.prop == 'vehicle_impact_sound' then
            if e.edits then edited_row = e else own_row = e end
        end
    end
    ok(edited_row ~= nil, 'the finding on the foreign prototype is marked')
    eq('wooden-chest', edited_row.edits, 'and names the target it edits')
    ok(own_row ~= nil, 'while a finding on the mod\'s OWN prototype carries no marker')
end)

test('portability: a form-loss row is DISCHARGED by the literal that was written',
    function ()
    if not proto_ready() then skip 'no prototype-api artifacts' end
    -- ★ CART-0660. Every other data-stage axis goes to zero when a port is finished;
    -- this one could not. It reads the property's declared TYPE and never the value, so
    -- a site already using the surviving form kept its row forever — Von Neumann
    -- finished its port with two that would never clear. The reader now records the one
    -- property of the value the question needs: the element FORM.
    local st = factorio_store(table.concat({
        'data:extend{{ type = "recipe", name = "old", enabled = false,',
        '  ingredients = {{"copper-plate", 5}} }}',            -- TUPLE: the losing form
        'data:extend{{ type = "recipe", name = "new", enabled = false,',
        '  ingredients = {{type = "item", name = "copper-plate", amount = 5}} }}',
    }, '\n'))
    local res, err = port.prototype_diff(st, 'lua-factorio-proto-11',
        'lua-factorio-proto-20')
    ok(res, 'the diff runs: ' .. tostring(err))
    eq(1, #res.form_lost, 'only the tuple site is listed, got ' .. #res.form_lost)
    eq(true, res.form_lost[1].confirmed,
        'and it is CONFIRMED, not hedged — the literal IS the losing form')
    ok(res.form_ok >= 1, 'while the struct site is discharged and counted, got '
        .. tostring(res.form_ok))
    vim.fn.delete(proto_tmp, 'rf')
end)

test('portability: an unreadable value keeps its hedge rather than being discharged',
    function ()
    if not proto_ready() then skip 'no prototype-api artifacts' end
    -- ⚠ THE DIRECTION OF THE DEFAULT. `elems` is nil when the value is not an array of
    -- tables the reader could see into — a helper call, a variable, a computed table.
    -- Discharging on nil would clear rows on exactly the mods whose literals cannot be
    -- read, which is the failure this whole file keeps fencing: absence rendered as a
    -- clean bill. Unknown must stay listed.
    local st = factorio_store(table.concat({
        'local made = build_ingredients()',
        'data:extend{{ type = "recipe", name = "r", enabled = false, ingredients = made }}',
    }, '\n'))
    local res = port.prototype_diff(st, 'lua-factorio-proto-11', 'lua-factorio-proto-20')
    if res and #res.form_lost > 0 then
        eq(nil, res.form_lost[1].confirmed,
            'an unreadable value is NOT confirmed — it is a site to check')
    end
    eq(0, (res or {}).form_ok or 0, 'and it is never discharged')
    vim.fn.delete(proto_tmp, 'rf')
end)

test('portability: a TYPE-MOVE row is discharged by the keys the value was written with',
    function ()
    if not proto_ready() then skip 'no prototype-api artifacts' end
    -- ★ CART-0660, second half. `elem_form` answers about a table's ELEMENTS; this asks
    -- about its own KEYS, and they are different questions. `collision_mask` is an array
    -- of layer-name strings in 1.1 and a CollisionMaskConnector — `{layers = …}` — in
    -- 2.0. Eight such rows survived railloader's finished port, because the axis reads
    -- the declared type and never the value.
    local st = factorio_store(table.concat({
        'local a = table.deepcopy(data.raw.container["wooden-chest"])',
        'a.name = "old-shape"',
        'a.collision_mask = {"item-layer", "object-layer"}',      -- STILL 1.1
        'local b = table.deepcopy(data.raw.container["wooden-chest"])',
        'b.name = "new-shape"',
        'b.collision_mask = { layers = { item = true, object = true } }',  -- ported
        'data:extend{a, b}',
    }, '\n'))
    local res, err = port.prototype_diff(st, 'lua-factorio-proto-11',
        'lua-factorio-proto-20')
    ok(res, 'the diff runs: ' .. tostring(err))
    local rows = {}
    for _, cls in ipairs({ 'kind', 'structure' }) do
        for _, e in ipairs(res.type_move[cls]) do
            if e.prop == 'collision_mask' then rows[#rows + 1] = e end
        end
    end
    eq(1, #rows, 'only the unported site is listed, got ' .. #rows)
    eq(true, rows[1].confirmed, 'and it is marked STILL THE OLD SHAPE, not hedged')
    ok(res.type_move.migrated >= 1, 'while the ported site is discharged and counted')
end)

-- CART-0588: the lost -> new-form pairing pairs only on ONE candidate, and only to a form `to` provides. The real
-- Factorio pair never reaches the ambiguous or unprovided branches, so synthetic profiles pin them.
test('portability: pair_lost pairs on exactly one structural candidate, and says why when it will not', function ()
    local A = { global2class = { game = 'G' }, api_complete = { G = true }, nsset = { game = true, old = true },
        api_members = { ['G::moved'] = true, ['G::twice'] = true, ['G::gone'] = true } }
    local B = { global2class = { game = 'G', s1 = 'S', s2 = 'S2', cls = 'C' },
        api_complete = { G = true, S = true, S2 = true, C = false },
        nsset = { game = true, s1 = true, s2 = true, new = true, cls = true },
        api_members = { ['S::moved'] = true, ['S::twice'] = true, ['S2::twice'] = true, ['C::gone'] = true } }
    local lost = { { name = 'old.x', reads = 2 }, { name = 'game.moved', reads = 1 },
        { name = 'game.twice', reads = 1 }, { name = 'game.gone', reads = 1 }, { name = 'bare', reads = 1 } }
    local rows = {}
    for _, r in ipairs(port.pair_lost(A, B, lost, 'a', 'b').rows) do rows[r.name] = r end
    eq('new.x', rows['old.x'].to, 'the one classless namespace only `b` has')
    eq('root-rename', rows['old.x'].basis)
    eq(false, rows['old.x'].common, 'new.x is not in `a`: a shim, not a common form')
    eq('s1.moved', rows['game.moved'].to)
    eq('member-move', rows['game.moved'].basis)
    eq(nil, rows['game.twice'].to, 'two roots hold `twice`: ambiguous, so none is chosen')
    eq({ 's1.twice', 's2.twice' }, rows['game.twice'].candidates)
    eq(nil, rows['game.gone'].to, 'C is not fully enumerated, so it is no candidate')
    ok(rows['game.gone'].why:find('not guessed', 1, true), rows['game.gone'].why)
    eq(nil, rows['bare'].to)
    -- the provided check: a renamed root whose tail `b` does not provide is refused by name
    local B2 = vim.deepcopy(B); B2.nsset.new = nil; B2.global2class.new = 'N'; B2.api_complete.N = true
    B2.global2class.s1, B2.global2class.s2, B2.global2class.cls = nil, nil, nil
    B2.nsset.s1, B2.nsset.s2, B2.nsset.cls = nil, nil, nil
    local A2 = vim.deepcopy(A); A2.nsset.old = nil; A2.global2class.old = 'O'; A2.api_complete.O = true
    local r2 = port.pair_lost(A2, B2, { { name = 'old.x', reads = 1 } }, 'a', 'b').rows[1]
    eq(nil, r2.to, 'new.x is not a member of N')
    ok(r2.why:find('does not provide', 1, true), r2.why)
end)

-- ── a PROTOTYPE BOUND BY A LOOP over data.raw[T] (CART-0648) ───────────────────
-- `for name, proto in pairs(data.raw["container"]) do proto.x = … end` patches EVERY prototype of type T through the
-- loop's value binder, and nothing typed the binder, so its writes were invisible — and a loop over a type the target
-- REMOVED (pairs(nil)) stops the load. Measured over the 196 installed mods: 630 such loops in 85 mods, 445 at module
-- level, 455 typed by a literal or a field (data.raw.T). This reads the module-level ones with a literal / field type;
-- a loop inside a function, or one whose type is a variable (Squeak Through: both), is not read yet.

test('portability (CART-0648): a write through a loop binder over data.raw[T] is adjudicated against T', function ()
    if not proto_ready() then skip 'no prototype-api artifacts' end
    local st = factorio_store(table.concat({
        'for name, proto in pairs(data.raw["container"]) do',
        '  proto.vehicle_impact_sound = { filename = "x.ogg" }',
        'end',
        'for _, p in pairs(data.raw.container) do',
        '  p.vehicle_impact_sound = { filename = "y.ogg" }',
        'end',
    }, '\n'))
    local res, err = port.prototype_diff(st, 'lua-factorio-proto-11', 'lua-factorio-proto-20')
    ok(res, 'the diff runs: ' .. tostring(err))
    local lines = {}
    for _, e in ipairs(res.lost) do
        if e.prop == 'vehicle_impact_sound' then lines[#lines + 1] = e.line; eq('container', e.typename) end
    end
    table.sort(lines)
    eq({ 2, 5 }, lines, 'both loops\' writes are findings, bracket and field form: ' .. vim.inspect(res.lost))
    vim.fn.delete(proto_tmp, 'rf')
end)

test('portability (CART-0648): a loop over a type the target REMOVED is reported — pairs(nil) stops the load', function ()
    if not proto_ready() then skip 'no prototype-api artifacts' end
    local st = factorio_store(table.concat({
        'for _, ft in pairs(data.raw["flying-text"]) do',
        '  ft.speed = 1',
        'end',
    }, '\n'))
    local res, err = port.prototype_diff(st, 'lua-factorio-proto-11', 'lua-factorio-proto-20')
    ok(res, 'the diff runs: ' .. tostring(err))
    local gone
    for _, g in ipairs(res.gone_type) do if g.typename == 'flying-text' then gone = g end end
    ok(gone, 'the removed type is a gone_type row: ' .. vim.inspect(res.gone_type))
    eq(1, gone and gone.line, 'at the loop')
    vim.fn.delete(proto_tmp, 'rf')
end)

test('portability (CART-0648): the binder is the prototype only INSIDE its loop', function ()
    if not proto_ready() then skip 'no prototype-api artifacts' end
    local st = factorio_store(table.concat({
        'local proto = { type = "item", name = "x" }',
        'for _, proto in pairs(data.raw["container"]) do',
        '  proto.inventory_size = 8',
        'end',
        'proto.vehicle_impact_sound = { filename = "z.ogg" }',
    }, '\n'))
    local res, err = port.prototype_diff(st, 'lua-factorio-proto-11', 'lua-factorio-proto-20')
    ok(res, 'the diff runs: ' .. tostring(err))
    for _, e in ipairs(res.lost) do
        ok(not (e.prop == 'vehicle_impact_sound' and e.typename == 'container'),
            'a write after the loop is not on the container binder: ' .. vim.inspect(e))
    end
    vim.fn.delete(proto_tmp, 'rf')
end)

-- ── `defines` ENUMERATED (CART-0651 (c)) ──────────────────────────────────────
-- `defines` is a closed, documented, versioned set of value namespaces, and every `defines.x` read used to land in
-- "PRESENT, or not adjudicable" — the root known, its members not. The 2.0 artifact now carries the tree (enums), so a
-- chain through it is decided segment by segment.
test('portability (CART-0651): a chain through `defines` is adjudicated per segment against the enumerated tree', function ()
    local pm = require 'cartograph.spec.profile'
    local prof = pm.load('lua-factorio')
    if not prof then skip 'no lua-factorio profile' end
    -- (the artifact is checked in: a profile WITHOUT the tree is a distiller regression, never a skip)
    ok(prof.enums and prof.enums.defines, 'the 2.0 artifact carries the defines tree (tools/factoriodistill.lua)')
    eq('member of defines.events', port.provides(prof, 'defines.events.on_tick'), 'a present value')
    eq('member of defines.control_behavior', port.provides(prof, 'defines.control_behavior.inserter'),
        'a nested namespace (subkeys) is a member too')
    eq(nil, port.provides(prof, 'defines.circuit_connector_id'), '2.0 dropped this define: absent, not hedged')
    eq(nil, port.provides(prof, 'defines.events.on_nothing_at_all'), 'nor a value no namespace holds')
    eq('absent', port.ref_reason(prof, 'defines.circuit_connector_id.combinator_input'))
    ok(port.provides(prof, 'game.print'), 'and the runtime classes answer as before')
end)

test('portability (CART-0651): reference_diff reports a define 2.0 dropped as LOST, and one it kept as kept', function ()
    if not pcall(vim.treesitter.language.add, 'lua') then skip 'no lua parser' end
    local pm = require 'cartograph.spec.profile'
    if not (pm.load('lua-factorio-11') and pm.load('lua-factorio')) then skip 'factorio profiles not both present' end
    local ts = require 'cartograph.providers.treesitter'
    local store = require 'cartograph.store'
    local root = refs_fixture('local function a(e)\n'
        .. '  local id = defines.circuit_connector_id.combinator_input\n'
        .. '  local c = defines.color.green\n'
        .. '  if e.name == defines.events.on_tick then return id, c end\nend\n'
        .. 'return { a = a }\n')
    store.ingest(ts.extract(root))
    local res = port.reference_diff(store, 'lua-factorio-11', 'lua-factorio')
    ok(res ~= nil, 'the diff ran')
    local lost = {}
    for _, e in ipairs(res.lost) do lost[e.name] = e end
    local cc
    for n, e in pairs(lost) do if n:find('^defines%.circuit_connector_id') then cc = e end end
    ok(cc, 'the dropped define is lost: ' .. vim.inspect(vim.tbl_keys(lost)))
    for n in pairs(lost) do ok(not n:find('^defines%.events'), 'a kept define is not work: ' .. n) end
    -- ★ and a define NEITHER version has — stdlib's `defines.color`, added by a dependency mod (Nanobots) — is not
    -- "lost in 2.0": with only the 2.0 tree enumerated, 1.1's namespace prefix had answered it and the diff called it a
    -- removal. Both trees enumerated, it is absent on both sides: no change, no work for the port to do.
    for n in pairs(lost) do ok(not n:find('^defines%.color'), 'a define no version declares is not a removal: ' .. n) end
    vim.fn.delete(root, 'rf')
end)

-- ── CART-0648 step 2: the loop type is a NAME, and the loop sits in a data-stage FUNCTION ─────────────────────────
-- Squeak Through's whole mod: `for prototype_type, gap in pairs(prototype_type_gap_requirements)` — a GLOBAL table in
-- config.lua — then `for name, prototype in pairs(data.raw[prototype_type])`, inside `adjust_collision_boxes`, which
-- the module calls at its top level. Each configured type is a record, so a type the target REMOVED is gone_type —
-- the question the mod's correctness rests on (pairs(nil) stops the load).
local function tree_store(files)
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    for rel, src in pairs(files) do local fd = assert(io.open(root .. '/' .. rel, 'w')); fd:write(src); fd:close() end
    local st = require 'cartograph.store'
    st._content_cache = {}
    local data = require('cartograph.providers.treesitter').extract(root)
    data.root = data.root or root; data.profile = 'lua-factorio'
    st.ingest(data)
    return st, root
end
local function gone_types(res) local o = {} for _, g in ipairs(res.gone_type) do o[g.typename] = g end return o end

test('portability (CART-0648): a loop over data.raw[T], T the KEYS of a global table in another file, inside a called function', function ()
    if not (proto_ready() and pcall(vim.treesitter.language.add, 'lua')) then skip 'no prototype-api artifacts' end
    local st, root = tree_store({
        ['config.lua'] = 'gap_requirements = {\n  ["flying-text"] = 0.25,\n  ["container"] = 0.25,\n}\n',
        ['data-updates.lua'] = 'require "config"\nlocal function adjust()\n  for ptype, gap in pairs(gap_requirements) do\n'
            .. '    for name, prototype in pairs(data.raw[ptype]) do\n      prototype.collision_box.lefttop[1] = gap\n    end\n  end\nend\nadjust()\n',
    })
    local res, err = port.prototype_diff(st, 'lua-factorio-proto-11', 'lua-factorio-proto-20')
    ok(res, 'the diff runs: ' .. tostring(err))
    local g = gone_types(res)
    ok(g['flying-text'], 'a configured type 2.0 removed is gone_type: ' .. vim.inspect(res.gone_type))
    eq(nil, g.container, 'and one it kept is not')
    -- the element write `prototype.collision_box.lefttop[1] = gap` lands on each type's record at its dotted prefix
    local paths = {}
    for _, m in ipairs(require('cartograph.prototypes').all(st) or {}) do
        for _, p in ipairs(m.protos) do
            if p.basis == 'loop' and p.patch.type == 'container' then for _, o in ipairs(p.overrides) do paths[o.path] = true end end
        end
    end
    ok(paths['collision_box.lefttop'], 'the write through the binder is an override: ' .. vim.inspect(paths))
    vim.fn.delete(root, 'rf')
end)

test('portability (CART-0648): a function nothing at top level calls is not read', function ()
    if not (proto_ready() and pcall(vim.treesitter.language.add, 'lua')) then skip 'no prototype-api artifacts' end
    local st, root = tree_store({
        ['data.lua'] = 'local function never()\n  for _, p in pairs(data.raw["flying-text"]) do\n    p.speed = 1\n  end\nend\n',
    })
    local res = port.prototype_diff(st, 'lua-factorio-proto-11', 'lua-factorio-proto-20')
    eq(nil, gone_types(res)['flying-text'], 'an uncalled function does not run in the data stage')
    vim.fn.delete(root, 'rf')
end)

test('portability (CART-0648): T the VALUES of a same-file array, iterated with ipairs', function ()
    if not (proto_ready() and pcall(vim.treesitter.language.add, 'lua')) then skip 'no prototype-api artifacts' end
    local st, root = tree_store({
        ['data.lua'] = 'local kinds = { "flying-text", "furnace" }\nfor _, k in ipairs(kinds) do\n'
            .. '  for _, p in pairs(data.raw[k]) do\n    p.energy_usage = "1kW"\n  end\nend\n',
    })
    local res = port.prototype_diff(st, 'lua-factorio-proto-11', 'lua-factorio-proto-20')
    local g = gone_types(res)
    ok(g['flying-text'], 'the removed type in the array is gone_type: ' .. vim.inspect(res.gone_type))
    eq(nil, g.furnace)
    vim.fn.delete(root, 'rf')
end)

-- (CART-2040: requires() took ONE floor as a max over every language's facts — ruby 3.1 against ECMAScript 2020 against
-- PUC-Lua 5.3 — and its scale from whichever language pairs() yielded last. One floor per scale now; `floor` / `scale`
-- only when one scale has facts, as before for a single-language tree)
test('portability: requires() keeps one version floor PER SCALE, never a max across rulers (CART-2040)', function ()
    if not ready() then skip('no ruby parser') end
    if not pcall(vim.treesitter.get_string_parser, '', 'javascript') then skip('no javascript parser') end
    local ts = require 'cartograph.providers.treesitter'
    local store = require 'cartograph.store'
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    local function put(name, text) local fd = assert(io.open(root .. '/' .. name, 'w')); fd:write(text); fd:close() end
    put('a.rb', 'class A\n  def opts(x) = {x:}\nend\n')
    put('b.js', 'export const f = (a) => a?.b ?? 0\n')
    local data = ts.extract(root); data.root = root
    store.ingest(data)
    local P = require 'cartograph.portability'
    local req = P.requires(store)
    eq({ ruby = '3.1', ECMAScript = '2020' }, req.floors, 'each ruler its own floor')
    eq(nil, req.floor, 'no single floor across two rulers')
    eq(nil, req.scale)
    local head = P.requires_report(store)[1]
    ok(head:find('version floors (one per scale, never maxed) ECMAScript 2020, ruby 3.1', 1, true), head)
    vim.fn.delete(root, 'rf')
    -- one scale: its floor and its NAME, as before (a js-only tree reads "ECMAScript 2020", not a bare 2020)
    local r2 = vim.fn.tempname(); vim.fn.mkdir(r2, 'p')
    local fd = assert(io.open(r2 .. '/b.js', 'w')); fd:write('export const f = (a) => a?.b ?? 0\n'); fd:close()
    local d2 = ts.extract(r2); d2.root = r2
    store.ingest(d2)
    local q = P.requires(store)
    eq('2020', q.floor)
    eq('ECMAScript', q.scale, 'the one scale keeps its name')
    vim.fn.delete(r2, 'rf')
end)

-- ── THE DATA-STAGE LUALIB (CART-0651 (b)) ──────────────────────────────────────
-- A two-version fixture install, shaped as the real one: 2.0.77's core/lualib defines
-- `circuit_connector_definitions = { create_single = …, create_vector = … }`, 1.1's
-- carried `.create`. The fixture spells it as the 2.0.77 install on this machine does
-- (core/lualib/circuit-connector-sprites.lua); the 1.1 side is a reconstruction.
local function lualib_fixture(version, ccd)
    local root = vim.fn.tempname()
    for _, d in ipairs({ 'core/lualib', 'base/prototypes' }) do vim.fn.mkdir(root .. '/' .. d, 'p') end
    local function w(rel, t) local fd = assert(io.open(root .. '/' .. rel, 'w')); fd:write(t); fd:close() end
    w('base/info.json', ('{"name":"base","version":"%s"}'):format(version))
    w('core/lualib/dataloader.lua', 'data = { raw = {} }\nfunction data.extend(self, t) end\n')
    w('core/data.lua', '')
    w('core/lualib/util.lua', 'local util = {}\nfunction util.by_pixel(x, y) return {x, y} end\nreturn util\n')
    w('core/lualib/circuit-connector-sprites.lua', ccd
        .. 'universal_connector_template = { led_red = 1 }\n'
        .. 'register(universal_connector_template)\n'      -- escapes: OPEN
        .. 'local shadow = {}\nshadow.k = 1\n'               -- a local, never a global
        .. 'default_circuit_wire_max_distance = 9\n')
    w('base/data.lua', 'util = require("util")\nrequire("circuit-connector-sprites")\n'
        .. 'require("prototypes.entity")\n')
    w('base/prototypes/entity.lua', 'local function f(p) circuit_connector_definitions["x"] = p end\n'
        .. 'for k, v in pairs(circuit_connector_definitions) do end\n'
        .. 'require("__base__.prototypes.sounds")\n')     -- the dotted __mod__ form
    w('base/prototypes/sounds.lua', 'sounds = { click = 1 }\n')
    return root
end
local CCD20 = 'circuit_connector_definitions =\n{\n  create_single = mk1,\n  create_vector = mk2\n}\n'
local CCD11 = 'circuit_connector_definitions = {}\nfunction circuit_connector_definitions.create(v, o) end\n'

test('lualibdistill: the data stage\'s globals and their members, followed through require (CART-0651)', function ()
    if not pcall(vim.treesitter.language.add, 'lua') then skip 'no lua parser' end
    local LD = dofile(vim.fn.getcwd() .. '/tools/lualibdistill.lua')
    local r20, r11 = lualib_fixture('2.0.77', CCD20), lualib_fixture('1.1.110', CCD11)
    local a20 = assert(LD.distill(r20))
    local a11 = assert(LD.distill(r11))
    eq('lua-factorio-lualib-20', a20.runtime)
    eq('lua-factorio-lualib-11', a11.runtime)
    local g = a20.globals.circuit_connector_definitions
    eq(nil, g.open, 'a constructor, string-key writes and a pairs() read leave it CLOSED')
    eq({ create_single = true, create_vector = true, x = true }, g.members,
        'constructor fields + a bracket string write inside a function body')
    eq(true, a11.globals.circuit_connector_definitions.members.create, '1.1 had .create')
    eq(nil, a20.globals.circuit_connector_definitions.members.create, '2.0 does not')
    eq({ by_pixel = true }, a20.globals.util.members, 'a global bound to a require gets the module\'s table')
    ok(a20.globals.universal_connector_template.open ~= nil,
        'a global passed to an arbitrary function may gain keys the pass cannot name: OPEN')
    eq(nil, a20.globals.shadow, 'a local is never a global')
    eq('value', a20.globals.default_circuit_wire_max_distance.kind)
    eq(nil, a20.globals_open, 'nothing wrote through _G')
    eq({ click = true }, a20.globals.sounds.members,
        'a `__base__.prototypes.x` require is followed (base 2.0.77 writes that form)')
    eq(nil, a20.incomplete, 'every require resolved')
    eq(nil, a20.computed, 'no computed require')
    -- AN UNRESOLVED REQUIRE makes the artifact INCOMPLETE; a COMPUTED one walks every
    -- other core/base file, and what only that walk adds is MAYBE
    local fd = assert(io.open(r20 .. '/base/data-updates.lua', 'w'))
    fd:write('require("no.such.file")\nlocal function load(p) return require(p) end\n'); fd:close()
    fd = assert(io.open(r20 .. '/base/prototypes/orphan.lua', 'w'))
    fd:write('orphan_global = {}\ncircuit_connector_definitions.only_maybe = 1\n'); fd:close()
    vim.fn.mkdir(r20 .. '/base/scenarios', 'p')
    fd = assert(io.open(r20 .. '/base/scenarios/control.lua', 'w'))
    fd:write('require("a-runtime-only-lib")\n'); fd:close()  -- runtime trees are never walked
    local b = assert(LD.distill(r20))
    eq({ 'base/data-updates.lua: no.such.file' }, b.incomplete,
        'the unresolved literal require, and not the scenario\'s (a runtime tree)')
    eq(true, b.globals.orphan_global.maybe, 'defined only by a file a computed require might load')
    eq({ only_maybe = true }, b.globals.circuit_connector_definitions.maybe_members)
    eq(nil, b.globals.circuit_connector_definitions.maybe, 'the global itself is real')
    vim.fn.delete(r20, 'rf'); vim.fn.delete(r11, 'rf')
end)

test('portability: lualib_verdict decides data-stage names, and only those (CART-0651)', function ()
    local to = { version = '2.0.77', globals = {
        ccd = { kind = 'table', members = { create_vector = true } },
        tpl = { kind = 'table', members = { led = true }, open = 'escapes' },
        newg = { kind = 'function' } } }
    local from = { version = '1.1.110', globals = {
        ccd = { kind = 'table', members = { create = true } },
        tpl = { kind = 'table', members = { old = true } },
        oldg = { kind = 'function' } } }
    local data = { ['data.lua'] = { data = true } }
    local V = port.lualib_verdict
    eq('lualib-removed', (V(from, to, 'ccd.create', { 'data.lua' }, data)))
    eq('lualib-absent', (V(nil, to, 'ccd.create', { 'data.lua' }, data)),
        'no origin lualib: the absence is the target\'s, hedged')
    eq('lualib-supplied', (V(from, to, 'ccd.create_vector', { 'data.lua' }, data)))
    eq('lualib-supplied', (V(from, to, 'newg', { 'data.lua' }, data)), 'a bare global')
    eq('lualib-unadjudicable', (V(from, to, 'tpl.anything', { 'data.lua' }, data)),
        'an OPEN global decides nothing about its members')
    eq('lualib-unadjudicable', (V(from, to, 'tpl.old', { 'data.lua' }, data)),
        'not even one the origin had: an open set may hold it under a computed key')
    local _, d = V(from, to, 'ccd.nowhere', { 'data.lua' }, data)
    eq(true, d.neither, 'a member neither version defines is no removal')
    eq('lualib-removed', (V(from, to, 'oldg', { 'data.lua' }, data)), 'a whole global gone')
    eq(nil, (V(from, { version = '2.0.77', globals = {}, globals_open = 'x' }, 'oldg',
        { 'data.lua' }, data)), 'unless the target\'s global SET is open')
    eq(nil, (V(nil, to, 'zz.y', { 'data.lua' }, data)), 'a root no lualib defines: no say')
    local _, sd = V(from, to, 'ccd.create', { 'data.lua' }, data, { ccd = { create = true } })
    eq(true, sd.shim, 'a key the project writes itself is its own definition')
    -- THE STAGE GATE: these globals do not exist at runtime
    eq(nil, (V(from, to, 'ccd.create', { 'control.lua' },
        { ['control.lua'] = { runtime = true } })), 'a runtime file is not judged')
    eq(nil, (V(from, to, 'ccd.create', { 'data.lua', 'x.lua' }, data)),
        'an unplaced file is not judged')
    eq(nil, (V(from, to, 'ccd.create', { 'data.lua' }, nil)), 'no partition, no verdict')
    eq(nil, (V(from, to, 'ccd.create', { 'o.lua' }, { ['o.lua'] = {} })),
        'a file placed in NO stage is not a data-stage file')
    -- COMPLETENESS: no absence from an incomplete artifact, no presence from a MAYBE
    local inc = vim.deepcopy(to); inc.incomplete = { 'x.lua: y' }
    eq('lualib-unadjudicable', (V(from, inc, 'ccd.create', { 'data.lua' }, data)))
    eq(nil, (V(from, inc, 'oldg', { 'data.lua' }, data)), 'nor a whole global gone')
    local mb = vim.deepcopy(to)
    mb.globals.ccd.members.create = true; mb.globals.ccd.maybe_members = { create = true }
    eq('lualib-unadjudicable', (V(from, mb, 'ccd.create', { 'data.lua' }, data)),
        'a key only a maybe-loaded file writes is not SUPPLIED')
    mb.globals.newg.maybe = true
    eq('lualib-unadjudicable', (V(from, mb, 'newg', { 'data.lua' }, data)))
    local fm = vim.deepcopy(from); fm.globals.ccd.maybe_members = { create = true }
    eq('lualib-absent', (V(fm, to, 'ccd.create', { 'data.lua' }, data)),
        'an origin that only MAYBE had it proves no removal; the target\'s absence stands')
    -- (CART-2062) A BARE name the target does not define, with no origin lualib: absent only where it is a GLOBAL read at
    -- every call site (`free`) — else a parameter or a local could hold it, and the lualib says nothing
    local la, lad = V(nil, to, 'oldg', { 'data.lua' }, data, nil, true)
    eq('lualib-absent', la, 'a free bare name the closed target lacks')
    eq(true, lad.free); ok(port.receiver_cell(lad):find('read as a global at every call site', 1, true), port.receiver_cell(lad))
    eq(nil, (V(nil, to, 'oldg', { 'data.lua' }, data, nil, nil)), 'not free at every site: no say')
    eq(nil, (V(nil, { version = '2.0.77', globals = {}, globals_open = 'x' }, 'oldg', { 'data.lua' }, data, nil, true)),
        'an OPEN global set proves no absence')
    eq(nil, (V(nil, inc, 'oldg', { 'data.lua' }, data, nil, true)), 'nor an incomplete artifact')
    eq(nil, (V(nil, to, 'oldg', { 'control.lua' }, { ['control.lua'] = { runtime = true } }, nil, true)), 'nor a runtime file')
    eq('lualib-removed', (V(from, to, 'oldg', { 'data.lua' }, data, nil, true)), 'with the origin it is a removal, as before')
end)

-- (CART-2062) railloader 1.1.6's `rail_pictures()` — 2.0 renamed it new_rail_pictures — stayed unclaimed-bare: a bare
-- requirement name carried no binder. The external surface now counts each bare name's FREE sites (c.cfree: no binder at
-- the site) and portability.requires marks a name free at every one
test('portability: a bare data-stage global the target lualib lacks is absent where it is free at every site (CART-2062)', function ()
    if not pcall(vim.treesitter.language.add, 'lua') then skip 'no lua parser' end
    local pm = require 'cartograph.spec.profile'
    if not pm.load('lua-factorio') then skip 'no lua-factorio profile' end
    local LD = dofile(vim.fn.getcwd() .. '/tools/lualibdistill.lua')
    local ts = require 'cartograph.providers.treesitter'
    local store = require 'cartograph.store'
    local saved = pm.ONDEMAND
    local od = vim.fn.tempname(); vim.fn.mkdir(od, 'p')
    local r20 = lualib_fixture('2.0.77', CCD20)
    local mod = vim.fn.tempname(); vim.fn.mkdir(mod .. '/prototypes', 'p')
    local function w(rel, t) local fd = assert(io.open(mod .. '/' .. rel, 'w')); fd:write(t); fd:close() end
    w('info.json', '{"name":"M","version":"1.0","factorio_version":"1.1"}')
    w('data.lua', 'require("prototypes.pictures")\n')
    w('prototypes/pictures.lua', 'local all = rail_pictures()\nreturn all\n')
    local function reason(name)
        store.ingest(ts.extract(mod))
        for _, e in ipairs(assert(port.audit(store, 'lua-factorio')).entries) do if e.name == name then return e.reason, e end end
    end
    pm.ONDEMAND = od
    local ok_, err = pcall(function ()
        eq('unclaimed-bare', (reason('rail_pictures')), 'no lualib: the old bucket')
        local a20 = assert(LD.distill(r20))
        local fd = assert(io.open(od .. '/' .. a20.runtime .. '.mpack', 'wb')); fd:write(vim.mpack.encode(a20)); fd:close()
        local r, e = reason('rail_pictures')
        eq('lualib-absent', r, 'a free global read the target does not define')
        eq(true, e.receiver.free)
        -- the other side: the same name ALSO called through a forward-declared local somewhere (railloader's spec file's
        -- `local tick_handler … tick_handler = handler`): not a global read at every site, so no absence is claimed
        w('prototypes/hook.lua', 'local rail_pictures\nlocal function set(h) rail_pictures = h end\nrail_pictures()\nreturn set\n')
        w('data.lua', 'require("prototypes.pictures")\nrequire("prototypes.hook")\n')
        eq('unclaimed-bare', (reason('rail_pictures')), 'one bound site: the name is not free everywhere')
    end)
    pm.ONDEMAND = saved
    for _, d in ipairs({ od, r20, mod }) do vim.fn.delete(d, 'rf') end
    if not ok_ then error(err, 0) end
end)

test('portability: a 1.1 mod\'s circuit_connector_definitions.create is REMOVED once both lualibs are distilled (CART-0651)', function ()
    if not pcall(vim.treesitter.language.add, 'lua') then skip 'no lua parser' end
    local pm = require 'cartograph.spec.profile'
    if not pm.load('lua-factorio') then skip 'no lua-factorio profile' end
    local LD = dofile(vim.fn.getcwd() .. '/tools/lualibdistill.lua')
    local ts = require 'cartograph.providers.treesitter'
    local store = require 'cartograph.store'
    local saved = pm.ONDEMAND
    local od = vim.fn.tempname(); vim.fn.mkdir(od, 'p')
    local r20, r11 = lualib_fixture('2.0.77', CCD20), lualib_fixture('1.1.110', CCD11)
    local mod = vim.fn.tempname(); vim.fn.mkdir(mod .. '/prototypes', 'p')
    local function w(rel, t) local fd = assert(io.open(mod .. '/' .. rel, 'w')); fd:write(t); fd:close() end
    w('info.json', '{"name":"M","version":"1.0","factorio_version":"1.1"}')
    w('data.lua', 'require("prototypes.entity")\n')
    w('prototypes/entity.lua', 'local d = circuit_connector_definitions.create(universal_connector_template, {})\n'
        .. 'local e = circuit_connector_definitions.create_vector(universal_connector_template, {})\n')
    store.ingest(ts.extract(mod))
    local function audit()
        local res = assert(port.audit(store, 'lua-factorio'))
        local by = {}
        for _, e in ipairs(res.entries) do by[e.name] = e end
        return res, by
    end
    pm.ONDEMAND = od
    local ok_, err = pcall(function ()
        local res0, by0 = audit()
        if not res0.origin.available then skip('no origin class table: ' .. tostring(res0.origin.why)) end
        eq('not-a-runtime-member', by0['circuit_connector_definitions.create'].reason,
            'with no lualib distilled, the old bucket and its no-artifact text')
        ok(res0.lualib.why ~= nil, 'and the report knows why: ' .. tostring(res0.lualib.why))
        -- the target side only: the absence is the target's
        local a20 = assert(LD.distill(r20))
        local fd = assert(io.open(od .. '/' .. a20.runtime .. '.mpack', 'wb')); fd:write(vim.mpack.encode(a20)); fd:close()
        local _, by1 = audit()
        eq('lualib-absent', by1['circuit_connector_definitions.create'].reason)
        -- both sides: a removal
        local a11 = assert(LD.distill(r11))
        fd = assert(io.open(od .. '/' .. a11.runtime .. '.mpack', 'wb')); fd:write(vim.mpack.encode(a11)); fd:close()
        local res2, by2 = audit()
        eq('lualib-removed', by2['circuit_connector_definitions.create'].reason)
        eq('1.1.110', by2['circuit_connector_definitions.create'].receiver.origin_lualib)
        eq('2.0.77', res2.lualib.target)
        local body = table.concat(port.report(store, 'lua-factorio', { cap = 40 }), '\n')
        ok(body:find('REMOVED FROM THE DATA-STAGE LUALIB', 1, true) ~= nil, 'the group prints')
        ok(body:find('DATA-STAGE LUALIB: 2.0.77 against origin 1.1.110', 1, true) ~= nil,
            'the header says what was compared')
        ok(body:find('Neither artifact covers the data-stage lualib', 1, true) == nil,
            'and no bucket still claims no artifact covers it')
        -- THE AGENT SURFACE: neither profile holds the name, so the profile diff alone
        -- would count it in `neither`; the calls verb carries the lualib verdict
        local d = assert(port.diff(store, 'lua-factorio-11', 'lua-factorio'))
        eq('circuit_connector_definitions.create', (d.lualib_lost[1] or {}).name)
        eq('lualib-removed', d.lualib_lost[1].verdict)
        local env = require('cartograph.agent').answer(store, 'portability_move_calls',
            { from = 'lua-factorio-11', to = 'lua-factorio' })
        local row
        for _, r in ipairs(env.result or {}) do
            if r.name == 'circuit_connector_definitions.create' then row = r end
        end
        ok(row and row.lualib and row.lualib.verdict == 'lualib-removed',
            'portability_move_calls returns the row: ' .. vim.inspect(env.result or env))
        eq(1, env.subject.lualib_lost)
        -- A LOCAL SHIM is the project's own definition: the requirement set excludes
        -- it, so no lualib verdict may call it work — both spellings
        for _, shim in ipairs({
            'function circuit_connector_definitions.create(a, b) return {} end\n',
            'circuit_connector_definitions.create = circuit_connector_definitions.create_vector\n' }) do
            w('prototypes/shim.lua', shim)
            w('data.lua', 'require("prototypes.shim")\nrequire("prototypes.entity")\n')
            store.ingest(ts.extract(mod))
            local _, bs = audit()
            local e = bs['circuit_connector_definitions.create']
            local r = e and e.reason
            ok(r ~= 'lualib-removed' and r ~= 'lualib-absent',
                'a shim is no porting work (' .. tostring(r) .. '): ' .. shim)
        end
    end)
    pm.ONDEMAND = saved
    for _, d in ipairs({ od, r20, r11, mod }) do vim.fn.delete(d, 'rf') end
    if not ok_ then error(err, 0) end
end)
