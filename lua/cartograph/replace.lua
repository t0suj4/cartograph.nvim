-- replace — swap a definition's text for text the CALLER supplies (CART-0977).
--
-- ★★★ WHY IT EXISTS, AND WHY IT IS LAST. CART-0972 drove every finding surface against
-- every planner's declared arguments. One producer fit no planner at all: `transplant`
-- derives new SOURCE TEXT — the edit a→b applied to c, computed by the algebra and
-- verified by the reader's own round-trip — and the five planners take a node, a node
-- SET, or a container plus a member. None takes bytes. The acceleration map's phrase for
-- it, "derives a real source edit and has nowhere to hand it", was exact.
--
-- ⚠⚠ AND THIS VERB'S GUARANTEE IS STRICTLY WEAKER THAN EVERY OTHER WRITE VERB'S. THAT IS
-- THE MOST IMPORTANT SENTENCE IN THIS FILE. `moveapply` moves text it read from the
-- graph; `optapply` emits a rewrite it derived; `annotate` writes prose it proved inert;
-- `cloneextract` synthesises from a template it computed. Each can re-check WHAT it is
-- about to write, because it built it. This one is handed bytes by a caller and can
-- check only two things:
--     · the result PARSES (rung 0, the delta form — see planguards)
--     · the FILE has not changed since planning (the stamp, which is stronger than a
--       span CAS: any byte moving anywhere in the file invalidates the plan)
-- It CANNOT check that the replacement defines the same name, keeps the same arity,
-- returns the same shape, or has anything whatever to do with what it replaces. A plan
-- that swaps a function for an unrelated one parses perfectly and passes every gate.
--
-- ⇒ SO EVERY PLAN CARRIES THAT AS A HAZARD, unconditionally. Not a note the builder
-- adds when it feels uncertain — a standing declaration of what was not verified,
-- because the thing a caller must not do is read this verb's success as agreement.
-- moveapply's rule one level further out: "a transaction that GUESSES is a transaction
-- that lies", and the only honest way to write text you did not derive is to say you
-- did not derive it.
--
-- ⚠ NOT A REFACTORING VERB, AND NOT A DIFF APPLIER EITHER. It has no opinion about
-- call sites, imports, or what else must change — anything mechanical would be a guess
-- here, and unlike `moveapply` there is no spec hook that could opt in, because the
-- payload's meaning is unknown by construction.

local M = {}
local atr = require 'cartograph.at'
local txn = require 'cartograph.txn'

--- Build a plan that replaces `opts.node`'s definition text with `opts.text`.
--- Returns (plan, nil) or (nil, reason).
function M.plan(store, opts)
    opts = opts or {}
    local n = opts.node and store.node(opts.node)
    if not n then return nil, 'no definition to replace', 'ill-posed' end
    if not n.file then return nil, tostring(n.name) .. ' has no file', 'ill-posed' end
    if not n.range then return nil, tostring(n.name) .. ' carries no range to replace', 'frontier' end
    local text = opts.text
    if type(text) ~= 'string' or text:gsub('%s', '') == '' then
        return nil, 'no replacement text', 'ill-posed'
    end
    local root = store.data.root
    local before = txn.read_file(root, n.file)
    if not before then return nil, 'cannot read ' .. n.file, 'stale' end

    local s, e = atr.sl(n.range), atr.el(n.range)
    local lines = vim.split(before, '\n', { plain = true })
    if not lines[e + 1] then
        return nil, ('%s spans lines %d..%d but %s has %d — the graph is stale, re-open it')
            :format(tostring(n.name), s + 1, e + 1, n.file, #lines), 'stale'
    end
    -- ★ A SPAN INSIDE THE DEFINITION (CART-1932, the BNW port bot): a 4-line change had to resubmit a ~35-line body.
    -- `opts.from` / `opts.to` (1-based, inclusive) replace those lines only — inside the definition's own span, or the
    -- call is ill-posed. The guards are the same, and `spans-unchanged` checks exactly the lines being replaced
    local whole = true
    if opts.from ~= nil or opts.to ~= nil then
        local f, t = tonumber(opts.from), tonumber(opts.to)
        if not (f and t) or f > t or f - 1 < s or t - 1 > e then
            return nil, ('lines %s..%s are not a span inside %s (lines %d..%d)')
                :format(tostring(opts.from), tostring(opts.to), tostring(n.name), s + 1, e + 1), 'ill-posed'
        end
        s, e, whole = math.floor(f) - 1, math.floor(t) - 1, false
    end
    -- ★ THE OLD TEXT RIDES ON THE PLAN so a reader can see what is being swapped, and
    -- so a preview's diff is about the definition rather than about the file.
    local old = {}
    for i = s, e do old[#old + 1] = lines[i + 1] end

    local plan = {
        verb = 'replace',
        -- ⚠ `parses` IS THE ONLY GUARD THERE IS, and that is a statement about this
        -- verb rather than an omission. `comment-inert` belongs to prose,
        -- `shape-preserved` to a container whose shape was derived; neither has a
        -- counterpart here, because nothing about the payload was derived.
        guards = { 'parses', 'spans-unchanged' },
        rel = n.file, -- (spans-unchanged: the lines being replaced, exactly as captured)
        generation = store.generation,
        touched = { n.file },
        stamps = { [n.file] = txn.disk_stamp(root, n.file) },
        hazards = {},
        target = { id = n.id, name = n.name, file = n.file, ref = store.ref_of(n.id) },
        at = { s = s, e = e },
        whole = whole,
        old = old,
        new = vim.split(text, '\n', { plain = true }),
    }
    plan.dels = { { s = s, e = e, old = old } }
    -- ★★★ WHERE THE BYTES CAME FROM, DECLARED (CART-1018). The header's "strictly
    -- weaker guarantee" is true of SUPPLIED text and NOT of text this tree DERIVED -- and
    -- until now the verb could not tell the two apart, so `transplant` (which derives real
    -- source, verified by the lossless reader's own round trip) had nowhere to hand it, and
    -- the standing hazard would have MISDESCRIBED it as un-derived.
    -- ⚠ IT CHANGES NO GUARD. `guards = { 'parses' }` either way: naming a deriver does not
    -- make the result checkable, it makes it ATTRIBUTABLE. What moves is the CLAIM.
    --   supplied  preserves = 'none'        no claim is possible, nobody can be asked
    --   derived   preserves = 'unreviewed'  a deriver exists and is named; its effect is
    --                                       not established -- the REVIEW bucket
    -- ⚠ `origin` IS CLOSED AND `derived` OWES AN AUTHOR. A derived claim with nobody to
    -- attribute it to is `supplied` wearing a better word, which is the one way this field
    -- could weaken the verb.
    local origin = opts.origin or 'supplied'
    if origin ~= 'supplied' and origin ~= 'derived' then
        return nil, ('origin `%s` is not one of supplied|derived'):format(tostring(origin)), 'ill-posed'
    end
    if origin == 'derived' and (type(opts.derived_by) ~= 'string' or opts.derived_by == '') then
        return nil, 'a derived replacement must name what derived it (`derived_by`)', 'ill-posed'
    end
    plan.origin = origin
    plan.derived_by = opts.derived_by
    if origin == 'supplied' then
        -- THE STANDING DECLARATION (see the header). Unconditional for supplied text.
        plan.hazards[#plan.hazards + 1] = require('cartograph.hazard').new('supplied-text', ('the replacement text was supplied, not derived:'
            .. ' this plan verifies that %s still PARSES and that the file has not moved'
            .. ' since planning, and NOTHING about whether the new text defines `%s`, keeps'
            .. ' its arity, or relates to what it replaces'):format(n.file, tostring(n.name)), nil, nil, 'decision')
    else
        plan.hazards[#plan.hazards + 1] = require('cartograph.hazard').new('derived-text', ('the replacement text was DERIVED by `%s`%s --'
            .. ' this plan still verifies only that %s PARSES and that the file has not'
            .. ' moved since planning. What `%s` established is ITS claim to make, and this'
            .. ' verb neither re-checks nor inherits it'):format(tostring(opts.derived_by),
            opts.derived_why and (' (' .. tostring(opts.derived_why) .. ')') or '',
            n.file, tostring(opts.derived_by)), nil, nil, 'decision')
    end
    plan.refspecs = { { id = plan.target.id, name = plan.target.name,
        ref = plan.target.ref, what = 'definition' } }
    -- ★★★ THE VERB THAT CLAIMS NOTHING, AND NOW SAYS SO AS DATA. Its standing hazard
    -- has always said it in prose — "the replacement text was supplied, not derived …
    -- and NOTHING about whether the new text defines `x`, keeps its arity, or relates
    -- to what it replaces". `preserves = 'none'` is that paragraph where a checker can
    -- read it, and it is what makes this verb the one that always needs review.
    if origin == 'derived' then
        plan.preserves = 'unreviewed'
        plan.preserves_why = ('the replacement text was derived by `%s` from this'
            .. ' tree; this verb established nothing about its effect, so it is'
            .. ' reviewable rather than unclaimable'):format(tostring(opts.derived_by))
    else
        plan.preserves = 'none'
        plan.preserves_why = 'the replacement text was supplied by the caller, not'
            .. ' derived from the tree: nothing here can claim anything about what it does'
    end
    plan.desc = { name = plan.target.name, file = plan.target.file,
        origin = origin, derived_by = opts.derived_by, lines = not whole and { s + 1, e + 1 } or nil }
    return txn.protocol(plan, M.edits_for)
end

--- The splice: drop the definition's line range, put the new lines at the same index.
--- ⚠ NOT `txn.edit_file`'s `dels`, and the reason is a semantic one rather than a
--- preference. A deletion there SWALLOWS ONE TRAILING BLANK LINE so removals do not
--- leave double blanks behind — correct for a removal and wrong for a replacement,
--- which puts content back where the old content was. `cloneextract.edits_for` splices
--- a body the same way and for the same reason.
function M.edits_for(plan)
    return function (rel, before)
        if rel ~= plan.target.file then return before end
        local lines = vim.split(before, '\n', { plain = true })
        for _ = plan.at.s, plan.at.e do table.remove(lines, plan.at.s + 1) end
        for i = #plan.new, 1, -1 do table.insert(lines, plan.at.s + 1, plan.new[i]) end
        return table.concat(lines, '\n')
    end
end

--- THE STATEMENT THAT STARTS ON `line` (1-based) inside definition `n` -> from, to (1-based lines) | nil, why.
--- A statement is a named child of a BLOCK, and which nodes are blocks the language's own scope model says
--- (spec.lexical_scopes: a scope of kind local / module — not a function's `param` scope): from the deepest node at the
--- line's first non-blank column, up to the node whose parent is such a block. A line inside a statement that began
--- earlier — the second line of a multi-line call — is refused, naming where that statement starts.
function M.statement_span(store, n, line)
    local root = store.data.root
    local src = n and n.file and txn.read_file(root, n.file)
    if not src then return nil, 'cannot read the definition\'s file', 'stale' end
    local s, e = atr.sl(n.range), atr.el(n.range)
    local l0 = math.floor(tonumber(line) or 0) - 1
    if l0 <= s or l0 > e then
        return nil, ('line %d is not a line INSIDE %s (lines %d..%d; its first line is the definition itself)'):format(l0 + 1, tostring(n.name), s + 1, e + 1), 'ill-posed'
    end
    local text = vim.split(src, '\n', { plain = true })[l0 + 1] or ''
    local c0 = (text:find('%S') or 0) - 1
    if c0 < 0 then return nil, ('line %d is blank'):format(l0 + 1), 'ill-posed' end
    local tsm = require 'cartograph.providers.treesitter'
    local lang = tsm.parse_lang(n.file)
    local spec = lang and tsm.spec[tsm.lang_of(n.file) or lang]
    local scopes = spec and spec.lexical_scopes
    if not scopes then
        return nil, ('%s declares no scope model (spec.lexical_scopes), so no statement can be told from a block: give `from` / `to`'):format(tostring(lang)), 'frontier'
    end
    local okp, parser = pcall(vim.treesitter.get_string_parser, require('cartograph.parseview').view(src, lang), lang)
    local okt, tree = false, nil
    if okp then okt, tree = pcall(function () return parser:parse()[1] end) end
    if not (okt and tree) then return nil, ('%s does not parse as %s here'):format(n.file, tostring(lang)), 'frontier' end
    local nd = tree:root():named_descendant_for_range(l0, c0, l0, c0)
    while nd do
        local p = nd:parent()
        if not p then nd = nil; break end
        local sc = scopes[p:type()]
        if sc and sc.kind ~= 'param' then break end
        nd = p
    end
    if not nd then return nil, ('no statement starts on line %d'):format(l0 + 1), 'ill-posed' end
    local sr, _, er = nd:range()
    if sr <= s then return nil, ('line %d belongs to the definition itself (its header or its end), not to a statement in it'):format(l0 + 1), 'ill-posed' end
    if sr ~= l0 then return nil, ('line %d is inside a statement that starts on line %d: give that line, or `from` / `to`'):format(l0 + 1, sr + 1), 'ill-posed' end
    return sr + 1, er + 1
end

function M.preview(store, plan) return txn.dryrun(store, plan) end

--- Kept as the module's face on the generic driver (CART-0982).
function M.apply(store, plan) return txn.apply(store, plan) end

return M
