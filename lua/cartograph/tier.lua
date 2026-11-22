-- The canonical TIER LADDER — the graph's epistemic precedence, in ONE place.
-- A resolved ref edge's trust is a set of boolean flags; its tier is the
-- HIGHEST flag set. Historically that if-chain was hand-copied into census,
-- ladder, graphdiff and (bit-packed) fold — four spellings that had already
-- drifted: graphdiff silently omitted `conf`/`tinf` (folding them into
-- 'matched'), ladder folds `xlang` into 'proven'. This module is the single
-- source of truth: census + graphdiff read M.of(); federation's tier-based
-- precedence (never band-rank, [[cartograph-band-federation]]) reads M.rank();
-- a banked tier inserts as ONE row in M.LADDER, not N edits across N if-chains
-- — stdlib has landed that way; `convention` is the one still banked, and per
-- the ★ capacity note below it is no longer a one-row edit on its own.
-- Invariant #3 (uniform honesty): a
-- tier can never mean two different orders in two different places — which
-- this file does NOT currently satisfy: ladder.lua orders the same two bottom
-- rungs the other way round, and neither order is agreed. See the ★ note on
-- M.LADDER and CART-0545 before trusting a comparison across the pair.

local M = {}

-- Highest trust → lowest. `flag` = the boolean field on a ref edge that puts
-- the edge on this rung; the tail rung is the FLAGLESS one — an edge that
-- resolved with NO hedge recorded on it. That is the extractor's same-file
-- exact binder match (providers/treesitter.lua `return same, false`, kept
-- flagless by ref_adder). A candidate the user PINNED is no longer here: it is
-- `declared` (CART-0610). It is NOT "a bare unique-name match": the bare
-- workspace-unique cross-file match sets `inferred` and is the rung ABOVE it.
--
-- ★ THE TAIL POSITION IS A MECHANISM, AND IT CURRENTLY READS AS A VERDICT
-- (CART-0545). One index does three jobs here. (1) M.of walks the table in
-- order, so the flagless rung MUST be last or it swallows every edge.
-- (2) M.RANK *is* that index, so last also means least-trusted. (3) fold.lua
-- packs M.RANK into bits 1-3 of a ref row (fold.lua:353) and decodes by index
-- (fold.lua:141/156), so the order is an encoding too — in-memory only, the
-- fold is rebuilt per store generation, so there is nothing on disk to
-- migrate, but a reorder changes what a rank byte means mid-run. The visible
-- consequence of (1)+(2) is that an UNHEDGED link ranks BELOW the `~`
-- cross-file guess it is stronger than. Nothing reads that comparison in
-- production yet: M.at_least has no caller outside tests/tier_spec.lua. Read
-- CART-0545 before wiring band federation to it and before changing a number
-- here — prising rank apart from position is a design decision, not an edit.
--
-- ★ CAPACITY. fold.lua's rank field on a ref row was 3 bits (1..7, 0 = "no
-- rank recorded") and held exactly 7 rungs; `declared` (CART-0610) widened it
-- to bits 1-4 (1..15) — in-memory only, the fold is rebuilt per generation, so
-- nothing on disk migrated. tests/tier_spec.lua round-trips EVERY rung through
-- the fold, so the capacity is a checked fact now, not this comment.
--
-- INSERTION POINTS for the banked tiers — a new rung is one line here, and
-- most consumers follow. ⚠ NOT ALL: `declared` (CART-0610) found three that keep
-- their own copy — graphdiff.eattrs (a census KEY, so its spelling is part of
-- the signature), ladder.lua's call rungs and glyphs, and census's report line.
-- A new rung edits those too:
--   · stdlib     ([[cartograph-stdlib-profile]]) profile-backed external
--     resolution — below the static tiers, above the name-match tiers.
--   · convention ([[cartograph-modular-specs]], `e.conv`) a pack-declared DSL
--     match — just above 'matched'.
M.LADDER = {
    { name = 'confirmed', flag = 'conf',     origin = 'observed' }, -- runtime-observed (sound top)
    { name = 'proven',    flag = 'proven',   origin = 'derived' },  -- static proof / oracle
    { name = 'xlang',     flag = 'xlang',    origin = 'derived' },  -- cross-language key
    { name = 'typed',     flag = 'tinf',     origin = 'derived' },  -- graph-VM return-type summary
    { name = 'stdlib',    flag = 'stdlib',   origin = 'derived' },  -- external stdlib resolution: an
                                               -- explicit `const X = std....` alias
                                               -- (or an active env profile) names
                                               -- the symbol — authoritative (above
                                               -- name-match) but no local def
                                               -- (below the static tiers)
    { name = 'declared',  flag = 'decl',     origin = 'supplied' }, -- a fact a PERSON SUPPLIED
                                               -- (CART-0610): a config pin names
                                               -- the target of a call the code
                                               -- cannot resolve. Below stdlib —
                                               -- a profile at least ships as a
                                               -- distilled artifact, a pin is one
                                               -- person's assertion — and above a
                                               -- name guess. It used to land on
                                               -- `xlang` (the key-match path made
                                               -- the edge), which the call report
                                               -- then read as PROVEN.
    { name = 'inferred',  flag = 'inferred', origin = 'supplied' }, -- ~ unique-name hypothesis: the
                                               -- workspace-unique CROSS-FILE
                                               -- guess (~10% wrong,
                                               -- [[cartograph-linker]])
    { name = 'matched',                      origin = 'derived' },  -- no flag at all: resolved
                                               -- WITHOUT a hedge (same-file
                                               -- exact binder).
                                               -- Last because M.of needs the
                                               -- flagless rung last — NOT
                                               -- because it is the weakest.
                                               -- See the ★ note above.
}

-- ══ THE FLOOR OVER A PATH ══════════════════════════════════════════════════
-- ★★★ THE LADDER WAS ALWAYS A MAX OVER MECHANISMS, and that is why a composed
-- relation needs a different aggregation rather than a different vocabulary.
-- `M.of` grades an edge by the HIGHEST flag SET ON IT — correct for one edge
-- resolved by one mechanism, and silently FLATTERING for a path that passed
-- through several. Each hop of a composition is exactly the mechanism that
-- would have set one of those flags: a profile-supplied value is what sets
-- `stdlib`, a string-key match is what sets `xlang`. So this does not borrow the
-- edge vocabulary for a new subject — it decomposes ONE edge's trust into the
-- mechanisms that each would have flagged it, and takes the WEAKEST instead of
-- letting one flag win.
--
-- ★★ A COMPOSED RELATION IS ONLY AS GOOD AS ITS WEAKEST HOP — min over hops,
-- never max, never an average. A 3-hop path with two proven hops and one guess
-- IS a guess.
--
-- ⚠⚠ AND AN UNGRADED HOP IS RETURNED, NOT SWALLOWED. A hop whose mechanism has
-- no rung on this ladder (the banked `convention`, or anything a caller invents)
-- cannot be approximated by its nearest neighbour — that is exactly the mistake
-- CART-0831 caught on the absence axis (a build product read as `absent`, the
-- nearest kind, which licenses acting). The count comes back so a
-- caller must render it; an empty or wholly-ungraded list returns `nil` and the
-- caller must say UNGRADED rather than "no downgrade", which is the
-- guard-that-reads-like-a-pass shape.
---@param rungs table  a list of rung NAMES, one per hop that makes a claim
---@return string|nil weakest  the least-trusted declared rung, nil if none was
---@return integer ungraded    hops whose name is not a declared rung
function M.floor(rungs)
    local worst, ungraded = nil, 0
    for _, t in ipairs(rungs or {}) do
        local r = M.RANK[t]
        if not r then ungraded = ungraded + 1
        else
            local wr = worst and M.RANK[worst]
            if not wr or r > wr then worst = t end
        end
    end
    return worst, ungraded
end

-- ══ THE TWO ABSENCE AXES ═══════════════════════════════════════════════════
-- The ladder above grades a POSITIVE answer. Neither axis below is a rung on
-- it, and neither is comparable with it: a negative is a different question
-- (and `M.LADDER`'s rank is a packed field — fold.lua — not a free-form list). runtime-topology/02 says it in one line — "Not a new rung — a
-- second field."
--
-- ★★★ THERE ARE TWO QUESTIONS, NOT ONE, and merging them is the confusion this
-- exists to kill:
--   READING      why is the GRAPH silent here?      (did we look, and how well)
--   OBSERVATION  why did we not SEE IT HAPPEN?      (did anything watch, and for
--                                                    how long)
-- A plain static answer is `absent` on the first and `unprobed` on the second,
-- simultaneously. One enum could not say that.
--
-- ⚠ AND `absence` WAS ALREADY TAKEN. The shipped agent envelope (agent.lua:17)
-- calls the READING axis `absence`, and the design's prose for the OBSERVATION
-- axis also writes "absence: unprobed". Same word, two axes — the same
-- collision runtime-topology/README warns about for `torn` ("a different idea
-- wearing the same word"). So the observation field is `warrant` end to end.
--
-- ★★ A LICENSE IS AN UPPER BOUND, NEVER A FLOOR. `licenses` says the MOST a
-- consumer may do with this negative; a consumer whose world is open may only
-- weaken it. The k8s design already makes that call in its own orphan table — a
-- Service whose selector matches no Pods is tiered `~`, "flag, surface, never
-- auto-delete", because an overlay or an operator may still supply it — while
-- runtime-topology's thesis says why source differs: "over parsed source,
-- absence is near-complete". Same warrant, different claim scope.

--- THE READING AXIS: why the graph is silent. SHIPPED in agent.lua since
--- CART-0581 — as a sentence in a comment, enforced by nothing, so a verb
--- returning `absence = 'banana'` passed the invariant check. A table here is
--- what makes the set checkable, and puts it where tiers live.
--- ⚠ NOT bit-packed, unlike M.LADDER — fold.lua encodes M.RANK and nothing
--- else, so a new row here is one line plus its consumers. `unbuilt` arrived
--- that way (CART-0831; re-meant by CART-1389); do not read the ladder's "the
--- table is full" note as applying.
M.ABSENCE = {
    -- the reading was COMPLETE and found nothing. The only one that licenses
    -- acting, and only where the world is closed (see the upper-bound rule).
    { name = 'absent',      licenses = 'act' },
    -- a rule declined to draw the edge: the graph SPEAKS about this
    { name = 'refused',     licenses = 'nothing' },
    -- the region was never analysed (no parser, unparsed file, outside the root)
    -- — or it does not EXIST yet: a build step nobody ran produces it (premise
    -- `unproduced`; CART-0831's measured instance: no `*Grpc.java` in the tree
    -- because protoc writes it at build time; a chart's `Files.Get` of a file a
    -- Maven copy step writes). A reading complete over the TREE is then false of
    -- the SYSTEM, so it can never be `absent`; the remedy ("run the build,
    -- re-open") is `absence_why` data, never a license.
    { name = 'frontier',    licenses = 'nothing' },
    -- the DATA CLASS was never extracted (a thin index, calls not materialised)
    { name = 'unavailable', licenses = 'nothing' },
    -- cartograph has NO MACHINERY for this question yet — a CAPABILITY gap, not
    -- a fact about the code. The SAME meaning as the write axis's stop class
    -- (hazard.CLASSES.unbuilt: "the verb could do this and does not yet — FAIL
    -- and file the ticket"), so one word means one thing on both axes, and the
    -- remedy is a ticket. Named instance: the audit drill-down's hop 3 — does
    -- the process an image runs load this library? — before an image provider
    -- exists (CART-1380, CART-1381).
    -- ★★ HISTORY (CART-1389): this name first meant "produced by a build step
    -- nobody ran" (CART-0831) while every write-verb stop already used it for a
    -- missing capability: one word, two axes, two meanings, and the skill taught
    -- agents the one no verb emitted. Resolved the way `warrant` was (header
    -- above): the build-product case moved to `frontier` (premise `unproduced`),
    -- and this name took the author's meaning.
    { name = 'unbuilt',     licenses = 'nothing' },
}

--- THE OBSERVATION AXIS: why we did not see it happen. Not built anywhere yet —
--- this is runtime-topology/02's table, landed as Phase 0 ("settle the absence
--- warrant, with no collector at all"), because it is the only phase whose cost
--- RISES with delay: every consumer written before it invents its own words.
--- Three already had (tools/grpcjoin, tools/otelobserve, cartograph/k8s).
M.WARRANT = {
    -- ★ THE STRONGEST NEGATIVE IS NOT MADE BY WATCHING. A declaration the
    -- substrate ENFORCES (an RBAC denial, a NetworkPolicy, a Kafka ACL) says the
    -- edge cannot exist — a fact no amount of observation could establish.
    { name = 'proven-forbidden', licenses = 'act' },
    -- observed continuously for a window W and never seen: a `~` finding
    { name = 'absent-in-window', licenses = 'flag' },
    -- the window was shorter than the edge's period, or the collector cannot
    -- see this protocol
    { name = 'unsampled',        licenses = 'nothing' },
    -- ★ THE DEFAULT, and it is ALREADY TRUE OF EVERY STATIC ANSWER TODAY —
    -- merely unsaid. No observation was attempted.
    { name = 'unprobed',         licenses = 'nothing' },
    -- probing was attempted and REFUSED (no credential, no egress, policy): a
    -- located finding with a NAMED CAUSE, which is why it is not `unsampled`
    { name = 'dark',             licenses = 'nothing' },
}

M.WARRANT_DEFAULT = 'unprobed'

local function index(list)
    local by = {}
    for i, r in ipairs(list) do by[r.name] = { i = i, licenses = r.licenses } end
    return by
end
local ABS_BY, WAR_BY = index(M.ABSENCE), index(M.WARRANT)

--- Is `name` a declared reading-absence kind?
function M.is_absence(name) return ABS_BY[name] ~= nil end
--- Is `name` a declared observation warrant?
function M.is_warrant(name) return WAR_BY[name] ~= nil end

--- The MOST a consumer may do with this negative: 'act' | 'flag' | 'nothing',
--- or nil when the name is not a declared absence or warrant. ⚠ An upper bound:
--- a consumer may weaken it and must never raise it.
function M.licenses(name)
    local r = ABS_BY[name] or WAR_BY[name]
    return r and r.licenses or nil
end

-- name -> rank (1 = most trusted). Precedence comparisons read this, never a
-- re-typed order.
M.RANK = {}
for i, rung in ipairs(M.LADDER) do M.RANK[rung.name] = i end

-- ══ WHERE A RUNG'S FACT CAME FROM: observed / derived / supplied (CART-2270) ════════════════════════════════
-- CHARTER.md: "A reified fact must say how it came to be. Observed, derived, or supplied — read from source, computed by
-- a total function, or chosen by a rule or a human from a set the analyzer could not narrow." Each rung's mechanism
-- answers it once, on its LADDER row (validate.ORIGINS is the vocabulary):
--   confirmed  observed  a run saw the call reach the target
--   proven / xlang / typed / stdlib / matched   derived   computed from the code or a distilled artifact: an oracle's
--              proof, a string key both sides spell, a return-type summary, a profile that names the symbol, the
--              same-file binder the parse shows
--   declared   supplied  a person typed it (config.pins, CART-0610)
--   inferred   supplied  a RULE chose it: the workspace-unique name is a hypothesis (~10% wrong), not a computation
-- A HEDGED site is supplied whatever its rung: its hedge names the rule that picked the target from a set.
M.ORIGIN = {}
for _, rung in ipairs(M.LADDER) do M.ORIGIN[rung.name] = rung.origin end

--- THE RUNG OF ONE CALL SITE, not of its edge (CART-2270). An edge's tier is the HIGHEST flag over every site from its
--- caller to its target, so one pinned site put `decl` on its unpinned sibling, and a pinned site beside a key-matched one
--- read `xlang`. What the RECORD says decides first; otherwise the edge's rung stands and `basis` says so.
---   c.pin        -> declared                  (site: a person supplied this one)
---   c.conf       -> confirmed                 (site: a run saw this one)
---   edge = declared, site not pinned -> the decl flag is a SIBLING's: the edge's other flags can only be `inferred`
---                  or none, so the site is `inferred` if its record says so, else `matched` (site)
---   otherwise    -> the edge's rung           (edge: the strongest mechanism over its sites; this site's own is `prov`)
---@return string rung, string basis  'site' | 'edge'
function M.site(c, edge_tier)
    if c.pin then return 'declared', 'site' end
    if c.conf then return 'confirmed', 'site' end
    if edge_tier == 'declared' then return c.inferred and 'inferred' or 'matched', 'site' end
    return edge_tier or 'matched', 'edge'
end

--- The tier name of a resolved ref edge. Early-exits at the highest set flag.
function M.of(e)
    for _, rung in ipairs(M.LADDER) do
        if not rung.flag or e[rung.flag] then return rung.name end
    end
    return M.LADDER[#M.LADDER].name -- unreachable: the last rung is flagless
end

--- Numeric precedence of a tier name (lower = more trusted); nil if unknown.
function M.rank(name) return M.RANK[name] end

--- Is tier `a` at least as trusted as tier `b`? (the federation precedence
--- rule — trust decides, band rank never does). NO PRODUCTION CALLER yet, and
--- it answers the bottom pair the wrong way round today ('inferred' beats
--- 'matched'); CART-0545 owns that decision.
function M.at_least(a, b)
    local ra, rb = M.RANK[a], M.RANK[b]
    return ra ~= nil and rb ~= nil and ra <= rb
end

return M
