-- agent.lua — THE AGENT VERB TABLE (T3 phases 1-2, CART-0144 / CART-0145). The PURE core the
-- MCP host (tools/mcpserve.lua) serves, exactly as lua/cartograph/lsp.lua is the
-- pure core tools/lspserve.lua serves: a table of handlers taking (store, args)
-- and returning a document. Nothing here reads stdin, writes stdout or knows
-- what JSON-RPC is — so the same verbs can ride any other transport later
-- (a CLI, a JSON mode, an in-process call from a command) without a rewrite.
--
-- ── THE ENVELOPE, inherited from tools/agentq.lua (CART-0143) ────────────────
-- Every answer is the SAME document, and agentq's field names are kept verbatim
-- so a caller written against phase 0 reads phase 1 unchanged:
--
--   { ok, verb, graph, subject, result, tier, absence, absence_why, warrant,
--     notes, refusal }
--
-- THE RULE THAT CARRIES THE WEIGHT, unchanged and non-negotiable:
--   AN EMPTY RESULT ALWAYS CARRIES AN ABSENCE. A bare `[]` is unrepresentable.
--   `absence` ∈ absent | refused | frontier | unavailable | unbuilt, and
--   `absence_why` NAMES THE PREMISE that failed, with its evidence. They MUST
--   render differently: on this repo's own fold the 266 dead-code findings
--   split 7 absent / 229 refused / 12 frontier / 18 unavailable, and only the 7
--   license a deletion. (`unbuilt` — cartograph has no machinery for this yet,
--   the write axis's stop-class meaning — is 0 there; a file a build step would
--   produce is `frontier` with premise `unproduced`: see tier.lua, CART-1389.) M.answer ENFORCES this for every verb (see the
--   invariant check at the bottom) so a future verb cannot ship a bare list.
--   ⚠ AND THE SET IS NOW A TABLE, NOT THIS SENTENCE (CART-0831). It lived here
--   as prose and was checked by nothing — `absence = 'banana'` passed the
--   invariant. `tier.ABSENCE` holds it, beside the ladder, where a tier can
--   never mean two things in two places.
--
--   AND EVERY EMPTY ANSWER ALSO CARRIES A `warrant` — the OBSERVATION axis,
--   runtime-topology/02's absence taxonomy: proven-forbidden | absent-in-window
--   | unsampled | unprobed | dark. It is a SECOND question, never one more
--   reading kind:
--   `absence` asks why the GRAPH is silent, `warrant` asks why nothing SAW it
--   happen, and a static answer is `absent` + `unprobed` at once. Every verb
--   here is static, so `unprobed` is stamped by default — already true, and
--   until now unsaid.
--
-- ── THE ONE DEVIATION FROM PHASE 0, AND WHY ─────────────────────────────────
-- Phase 0 wrote: "a non-empty result carries `tier`". That held because alibi's
-- rows ARE resolutions — a caller edge has a rung on tier.LADDER. Four of the
-- verbs here have rows that are NOT resolutions: a node found by name, the node
-- containing a line, a lint finding, this graph's own counts. Nothing bound a
-- name to an entity, so no rung applies, and tier.lua is explicit that minting
-- one is a design decision, not an edit (the LADDER is full — fold.lua packs the
-- rank in 3 bits and an 8th rung decodes as no tier at all).
--
-- So each verb DECLARES its `tier_basis`, and graph_info reports it — which is
-- exactly what graph_info is for, "so the agent knows what it MAY conclude":
--   'resolution'  rows are name resolutions; a non-empty result carries a rung
--   'observation' rows are read directly off the parse; `tier` is ALWAYS null,
--                 and that null means "this question has no rung", not "unknown"
--   'mixed'       per answer (only `why`: a call answer resolves, a def answer
--                 does not — the SHIPPED handler already returns a def with no
--                 tier, which is why porting it as-is forces this distinction)
-- The protected side is untouched: `absence` is still mandatory on every empty
-- result of every verb. What changed is the other side of the axis.
--
-- ★ ONE THING 'resolution' DOES *NOT* PROMISE, and `cone` is what forced saying
-- so: that every ROW carries a rung. A cone member was reached through a CHAIN
-- of resolutions, so the ANSWER has an honest rung — the floor over every ref
-- edge inside the cone — but a per-ROW rung would have to be invented, because
-- cone.reachable is a set BFS that keeps no path. So cone's rows carry no
-- `tier`, and a mandatory note on every non-empty cone says that null means
-- UNKNOWN, not "no rung applies". A fourth basis value was the alternative; a
-- note that travels WITH THE ANSWER beats an enum a caller has to look up.
--
-- ── CAPABILITY, NOT SILENCE ─────────────────────────────────────────────────
-- A verb that needs the call graph declares `needs_calls`, and on a thin index
-- it REFUSES (rule `thin-index`) rather than serving an empty answer that reads
-- as an authoritative "none" ([[cartograph-thin-index]]). Unlike agentq's, this
-- refusal is REACHABLE through the documented interface — mcpserve --index-only
-- opens that state, and tests/mcpserve_spec.lua drives it over the wire
-- (CART-0580: a capability refusal a caller cannot reach is not a contract).
--
-- ── PHASE 2 ADDS TWO THINGS, AND THE ORDER BETWEEN THEM IS THE POINT ────────
-- 1 REFS IN THE ENVELOPE. Every node row now carries BOTH handles: `id`, the
--   session id that embeds line numbers and dies at the next edit, and `ref`,
--   the durable {file, kind, name, ordinal?, witness?} refs.lua already knows
--   how to resolve. Every verb that accepts an id accepts a ref too, and a ref
--   that no longer resolves REFUSES (rule `stale-ref`, carrying refs.lua's own
--   `why`) instead of landing on whatever now sits at that name. This lands
--   BEFORE the write verbs (CART-0146) deliberately: on the read side a stale
--   handle costs a wrong answer, on the write side it costs the wrong edit.
-- 2 THE ANALYSIS CATALOGUE — seven more verbs, each ONE DISPATCH ENTRY over a
--   function that already returns rows. What is NOT here, and why, is at the
--   tail of this file; that list is part of the deliverable.
--
-- ── PHASE 3 ADDS THE WRITE AXIS, AND ITS ORDER IS ALSO THE POINT (CART-0146) ─
-- plan → preview → journal → apply → undo, built and shippable in exactly that
-- sequence: the first two write nothing and are useful alone (propose a refactor,
-- show a human the diff, with no apply capability in existence), the journal is
-- read before it can be added to, and the byte-moving pair comes last. A second
-- CAPABILITY AXIS arrives with them — `mutates`, a fact about the HOST rather
-- than the graph, refused by rule `read-only` unless mcpserve was started with
-- --write. The write section below the catalogue holds the rest of the reasoning:
-- why a plan is a HANDLE and not a document, why a ref caveat that is a note on
-- the read side is a REFUSAL here, and what is deliberately not relaxed.

-- ── THE THIRD CAPABILITY AXIS: LANGUAGE SCOPE (CART-0304) ───────────────────
-- `needs_calls` asks about the GRAPH, `mutates` about the HOST. `langs` asks
-- about the SUBJECT: this verb rewrites code, and the syntax it emits belongs to
-- one language. optapply says `local x = …`; cloneextract synthesises a helper
-- from a per-language table with two entries. A verb reached on a file it does
-- not serve does not error — it declines every candidate for reasons that read
-- like facts about the USER'S CODE, which is the worst available answer.
--
-- ⚠ SCOPE WAS REAL BEFORE IT WAS DECLARED, AND THAT IS WHY THIS EXISTS. Measured
-- across the refactoring family (CART-0304): one module DECLARED its language,
-- one ENFORCED it through a filename match and declared nothing, two ASSUMED it
-- with no refusal anywhere, and three were simply unknown. A capability table
-- cannot have a language column while that is true, and an agent choosing a verb
-- was being told less than the tree knew.
--
-- A NIL `langs` MEANS GENERAL, AND IT IS A CLAIM. moveapply carries `@langs any`
-- because it was BUILT general — it moves text and discloses the wiring it will
-- not guess — so the planner over it declares nothing here. That is the same
-- default as `needs_calls`, and it fails the same way: too WIDE is silent and
-- too NARROW refuses out loud, so a doubtful verb gets the narrow line.
--
-- ── PHASE 4 IS ONE AXIS, NOT A PHASE: THE VERSION AXIS (CART-0595) ──────────
-- portability.lua's A-to-B diff is the strongest evidence this tool produces
-- about a port, and until now no agent could reach any of it — the tail of this
-- file listed portability among the verbs "skipped for scope". Three entries in
-- the catalogue close that: the target ROSTER (so a from/to pair is never
-- guessed at), the READ diff and the CALL diff. The READ one is the answer; the
-- CALL one is in the table because leaving it out would leave an agent no way to
-- ask the called-name question at all, and its summary says which it is. The
-- reasoning that shaped them sits above the verbs themselves.

local atr = require 'cartograph.at'
local tiers = require 'cartograph.tier'
local tsutil = require 'cartograph.spec.tsutil'

local M = {}
local NUL = vim.NIL

--- THE HOST'S WRITE PERMISSION (CART-0146), and why it is a property of the HOST
--- rather than of the graph. `needs_calls` asks a question about the CODE ("is
--- there a call graph to read"); this asks one about the PROCESS ("was this
--- server started with permission to edit the tree"). They are different axes and
--- they refuse with different rules, because an agent's correct response differs:
--- a thin index says re-open the root, a read-only host says the operator has not
--- granted writes and no argument will change that.
---
--- DEFAULT FALSE, deliberately. tools/mcpserve.lua shipped in phase 1 as a READ
--- surface, and every client already pointed at it would silently gain the power
--- to rewrite the tree the day these verbs landed. `--write` is the same shape as
--- `--index-only`: a documented mode that makes a capability refusal REACHABLE
--- (CART-0580), which is why tests/agentwrite_spec.lua can drive it over the wire.
M.WRITABLE = false
function M.set_writable(on) M.WRITABLE = on and true or false end

-- ── MULTI-BAND ROUTING (CART-0823) ──────────────────────────────────────────
-- ★★ THE COCKPIT HAS BEEN MULTI-BAND SINCE BANDS SHIPPED AND THE AGENT SURFACE
-- TOOK EXACTLY ONE ROOT — a rung apart on the axis the application needs.
-- ~/work/brotardcast registers TWO MCP SERVERS in its .mcp.json because one
-- process could not hold both roots: two extractions, two resident graphs, two
-- processes.
--
-- ⚠⚠ WHAT THIS BUYS AND WHAT IT DOES NOT. A stashed band is a `store.capture()`
-- SNAPSHOT, not a live graph, and only one band is readable at a time. So this
-- buys SWITCHABLE roots — a verb can be asked "in which band?" — and NOT a
-- cross-root QUERY. A question spanning two graphs at once is CART-0821 (which
-- sidesteps bands entirely) and later CART-0026's federated accessor. Anyone who
-- reads the first as the second will be wrong.
--
-- ★ NO SECOND HOME FOR THE ROSTER. `session` IS the registry; this reads it live
-- rather than taking a copy the way `set_writable` takes the permission. A
-- permission is a fact about the host and has nowhere else to live; a band
-- roster already has an owner, and two copies is the bug this repo keeps filing.
local session = require 'cartograph.session'

--- The band roster, ONLY when the question arises: nil for zero or one band, so
--- a single-root host takes the byte-identical path it always did — no `band`
--- argument in any schema, no routing branch, no behaviour to re-verify.
local function multiband()
    local rows = session.list()
    if #rows < 2 then return nil end
    return rows
end

-- ── small helpers ───────────────────────────────────────────────────────────

local function nn(v) if v == nil then return NUL end return v end

--- the store's file key for a caller-supplied path: exact, root-relative, or a
--- unique trailing /-segment (the same courtesy optapply.at extends). Returns
--- (key) or (nil, 'unknown'|'ambiguous', hits).
--- ★ A FILE OF THE GRAPH is one with a MODULE node (its id is the path) — what graph_info counts. store.files also lists
--- the `file` a profile-minted external carries, which is the PROFILE's name (`lua-factorio`): the unknown-file
--- refusal counted it ("14 files extracted" where graph_info said 13) and a file argument resolved to it (CART-1937)
local function is_graph_file(store, f)
    local m = store.by_id and store.by_id[f]
    return m ~= nil and m.kind == 'module'
end
local function graph_file_count(store)
    local n = 0
    for _, f in ipairs(store.files or {}) do if is_graph_file(store, f) then n = n + 1 end end
    return n
end

local function resolve_file(store, path)
    if not path or path == '' then return nil, 'unknown', {} end
    local root = store.data and store.data.root
    if root and path:sub(1, #root + 1) == root .. '/' then path = path:sub(#root + 2) end
    if store.by_file and store.by_file[path] and is_graph_file(store, path) then return path end
    local hits = {}
    for _, f in ipairs(store.files or {}) do
        if not is_graph_file(store, f) then goto nextf end
        if f == path then return f end
        if #f > #path and f:sub(-(#path + 1)) == '/' .. path then hits[#hits + 1] = f end
        ::nextf::
    end
    if #hits == 1 then return hits[1] end
    if #hits > 1 then return nil, 'ambiguous', hits end
    return nil, 'unknown', {}
end

local function line_of(n)
    return (n and n.range) and (atr.sl(n.range) + 1) or nil
end

--- one node, rendered. `extra` merges in verb-specific fields (tier, sites, …).
---
--- TWO HANDLES, AND THEY ARE NOT INTERCHANGEABLE (CART-0145). `id` is the
--- SESSION handle: it embeds line numbers, so the first edit above a function
--- invalidates it silently, and it is meaningless to any other process. `ref` is
--- the DURABLE one — {file, kind, name, ordinal?, witness?} — which survives
--- edits elsewhere, survives a body edit with a drift note, and follows a rename
--- by witness. Phase 1 shipped ONE field called `ref` that actually held the id;
--- carrying both under their true names is what lets a caller hold a handle
--- across a write, which is the whole reason phase 3 needs this first.
--- M.answer attaches `ref` (see attach_refs) so no verb can forget to.
local function noderow(store, id, extra)
    local n = store.node(id)
    if not n then return nil end
    local row = { id = id, ref = NUL, name = nn(n.name), kind = nn(n.kind),
        file = nn(n.file), line = nn(line_of(n)), exported = nn(n.exported) }
    -- ★ THE DECLARED TYPE, AS WRITTEN (CART-0696): a var's `type`, a function's `param_types` ({ name, type } in
    -- parameter order, type null where none is written). Present only where the language records it (c / cpp / go /
    -- rust), so every other row is unchanged
    if n.ty then row.type = n.ty end
    if n.ptypes and n.params then
        local pts = {}
        for i, p in ipairs(n.params) do
            local t = n.ptypes[i]
            pts[i] = { name = type(p) == 'string' and p or NUL, type = (t and t ~= '') and t or NUL }
        end
        row.param_types = pts
    end
    -- ★★ WHAT HAS BEEN SAID ABOUT THIS NODE — AND WHAT NOBODY ASKED (CART-0762).
    -- `findings` alone would be a trap: an empty list reads as "clean" whether a
    -- census cleared this node or no census has ever run. `not_run` beside it is
    -- what makes the two distinguishable, so BOTH are always present — the same
    -- rule that makes a call verb REFUSE on an index-only graph rather than
    -- answering "none".
    local okf, F = pcall(require, 'cartograph.findings')
    if okf then
        local f = F.for_node(store, id)
        row.findings = f.findings
        row.not_run = f.not_run
        if #f.stale > 0 then row.findings_stale = f.stale end
    end
    for k, v in pairs(extra or {}) do row[k] = v end
    return row
end

--- THE DURABLE REF FOR A ROW, filled in ONE place. store.ref_of does the work
--- (siblings by file+kind+name, witness over df shape + params + callees); this
--- only decides when a ref is WORTH HANDING OUT. A ref with no file or no name
--- cannot be resolved back — refs.resolve matches on both — so emitting one
--- would be a handle that always refuses. NUL says "this row has no durable
--- handle", which is the truth for an anonymous or fileless node.
---
--- Attaching here rather than inside each verb has a second effect that matters:
--- it runs AFTER a clip, so the witness hash is paid only for rows a caller
--- actually receives, not for every match node_find considered.
local function attach_refs(store, rows)
    if type(rows) ~= 'table' then return end
    for _, r in ipairs(rows) do
        if type(r) == 'table' and type(r.id) == 'string'
            and (r.ref == nil or r.ref == NUL) then
            local okr, ref = pcall(store.ref_of, r.id)
            if okr and ref and ref.file and ref.name then r.ref = ref end
        end
    end
end

--- the module node for a file key. THE MODULE NODE'S ID IS THE FILE KEY, and
--- store.by_file deliberately does NOT contain it (store.lua's idx: `if n.kind
--- ~= 'module'`) — so by_file is the DEFINITIONS axis and this is the only way
--- to reach the file's own node. Both facts are load-bearing below.
local function module_of(store, file)
    local n = store.node(file)
    if n and n.kind == 'module' then return n end
    return nil
end

--- WEAKEST-RUNG headline over a list of per-row tiers, and the quantifier reason
--- it differs from agentq's. An alibi is EXISTENTIAL ("is there anything keeping
--- this alive"), so ONE strong witness decides and the strongest rung is the
--- honest headline. A caller/callee list is UNIVERSAL over its rows ("these all
--- call it"), so the answer AS PRESENTED is only as trustworthy as its shakiest
--- member — the floor. Every row still carries its own rung, so the headline is
--- a summary, never the thing to act on. ([[cartograph-witness-and-promise]])
---
--- ★ AND THE CHOICE IS NOW PUBLISHED, not merely reasoned (CART-0581). Both
--- rules are correct and they are OPPOSITE, under one field name: `tier:
--- inferred` from agentq means "the best thing supporting this is a guess",
--- while the same string here means "at least one row is a guess, the rest may
--- be proven". A human notices the verbs differ; an agent has only the field.
--- So each verb declares `tier_headline` ∈ 'floor' | 'peak' beside its
--- `tier_basis`, graph_info publishes it in the same catalogue row, and agentq
--- emits `tier_headline = 'peak'` — a SUMMARY OVER ROWS IS A QUANTIFIER CHOICE,
--- and publishing the summary without its quantifier is the same defect class as
--- an empty list without its absence: the value is legible, its meaning is not.
-- ★ DELEGATES TO tier.floor (CART-0843): the same arithmetic serves a SUMMARY
-- OVER ROWS here and a FLOOR OVER HOPS in a composed relation, and two copies
-- of "which of these is weakest" would drift the way the tier if-chain drifted
-- across four files before tier.lua existed. ⚠ The `ungraded` count is dropped
-- HERE deliberately and only here: every name in this list came from a verb's
-- own row, so an undeclared one is a bug in that verb rather than a hop we
-- cannot grade — and the envelope invariant already catches it.
local function floor_tier(list)
    return (tiers.floor(list))
end

--- the CART-0545 disclosure, in agentq's own words: tier.lua and ladder.lua
--- order this one pair differently, so a headline picked across it is disputed.
local function disputed_note(list)
    local has = {}
    for _, t in ipairs(list) do has[t] = true end
    if has.inferred and has.matched then
        return { kind = 'tier-order-disputed',
            why = "this answer's tier was picked across 'inferred' vs 'matched', the one pair tier.lua and ladder.lua order differently (CART-0545) — read the per-row evidence, not the headline rung" }
    end
end

-- ── the graph descriptor: capability + frontier, on EVERY answer ─────────────
-- Memoized per store generation: it rides on every document, and the call sweep
-- is O(calls).

-- ★ THE AGENT WIRE'S POSITION CONTRACT, VERSIONED (CART-2086, the USER's decision 2026-11-15 13:22). Columns on this
-- surface are 1-based CHARACTER columns since PROTOCOL 2 — they were 1-based BYTE columns, which an agent counting a
-- line's characters misread on any non-ASCII line. The change is a deliberate client break, so it is made VISIBLE:
-- every answer's `graph` carries `protocol` and `positions`, mcpserve's serverInfo version moved, and CHANGELOG.md /
-- doc/cartograph.txt say so. A client that reads columns must check `graph.positions.unit == 'char'`.
M.PROTOCOL = 5 -- 5: the `portability_sites` verb (CART-1951); 4: the `sites` verb (CART-1933); 3: the `selection` verb, the list pane's current item (CART-2101); 2: CHARACTER columns (CART-2086)
M.POSITIONS = { line = 1, col = 1, unit = 'char' }

-- ★ A ROW ORDER IS TOTAL (CART-2337). Rows sorted by (file, line) alone tied wherever two definitions share a line —
-- a returned closure and a callback on one line — and table.sort left the tie in the order the rows were collected,
-- which is pairs() order over a string-keyed set: LuaJIT's per-process string hash, so two runs of the same code over
-- the same graph answered in different orders (25 of 438 cones on the self tree) and node_find could clip a different
-- row at its limit. The id breaks every tie; the line compares as a NUMBER ('148' had sorted before '15').
local function site_lt(a, b)
    if tostring(a.file) ~= tostring(b.file) then return tostring(a.file) < tostring(b.file) end
    local la, lb = tonumber(a.line) or math.huge, tonumber(b.line) or math.huge
    if la ~= lb then return la < lb end
    return tostring(a.id) < tostring(b.id)
end
M._site_lt = site_lt

local function build_graph(store)
    local d = store.data or {}
    local files, unparsed, unparsed_files = 0, 0, {}
    local nop = {} -- (CART-2131: language -> files left unparsed because the host has no parser for it)
    for _, n in ipairs(d.nodes or {}) do
        if n.kind == 'module' then
            files = files + 1
            if n.unparsed then
                unparsed = unparsed + 1
                unparsed_files[#unparsed_files + 1] = n.file
                if n.noparser then nop[n.noparser] = (nop[n.noparser] or 0) + 1 end
            end
        end
    end
    -- (the EXAMPLES are the first 8 by path, not by node order — the order the files arrived in varied per run, CART-2337)
    table.sort(unparsed_files)
    for i = #unparsed_files, 9, -1 do unparsed_files[i] = nil end
    local no_parser = {}
    for l, k in pairs(nop) do no_parser[#no_parser + 1] = { lang = l, files = k } end
    table.sort(no_parser, function (a, b) if a.files ~= b.files then return a.files > b.files end return a.lang < b.lang end)
    -- CALL OUTCOMES — the frontier, in the only terms that matter to a caller:
    -- how much of the call graph is a resolution, how much a refusal, how much
    -- left the graph. An agent reading "0 callers" needs this beside it.
    local calls = { total = 0, resolved = 0, hedged = 0, refused = 0, external = 0, unresolved = 0 }
    for _, c in ipairs(d.calls or {}) do
        calls.total = calls.total + 1
        if c.to then
            calls.resolved = calls.resolved + 1
            if c.hedge then calls.hedged = calls.hedged + 1 end
        elseif c.refused then calls.refused = calls.refused + 1
        elseif c.ext then calls.external = calls.external + 1
        else calls.unresolved = calls.unresolved + 1 end
    end
    local thin = store.is_index_only and store.is_index_only() or false
    -- ★ WHAT THE WALK SAW AND NOTHING CLAIMED (CART-1607): a tree of an unsupported language read as `files 0,
    -- unparsed 0` — silence, not an answer. The walk's own count by extension, largest first (8 kept, the total
    -- beside), read lazily and memoized per ROOT on the store (a root-keyed field: the band-safe shape, CART-0823); a
    -- root that is no directory (an MCP or loaded graph) counts nothing.
    local ufiles, ulist = 0, {}
    if type(d.root) == 'string' and d.root ~= '' then
        local m = store._unclaimed_memo
        if not (m and m.root == d.root) then
            local ok, _, _, _, u = pcall(require('cartograph.providers.treesitter').list_files, d.root)
            m = { root = d.root, u = ok and u or {} }
            store._unclaimed_memo = m
        end
        for ext, k in pairs(m.u or {}) do ufiles = ufiles + k; ulist[#ulist + 1] = { ext = ext, files = k } end
        table.sort(ulist, function (a, b) if a.files ~= b.files then return a.files > b.files end return a.ext < b.ext end)
        for i = #ulist, 9, -1 do ulist[i] = nil end
    end
    return {
        root = nn(d.root), provider = nn(d.provider),
        -- (CART-1884) the COMMIT this graph describes: the root's checkout as the graph arrived — `commit`,
        -- `committed_at`, `branch` (null when detached), `dirty` (tracked files already edited), `recorded_at`.
        -- null outside git, and for a loaded dump that carries none. How far the repo moved since: `drift`, per answer
        revision = d.revision or NUL,
        -- (CART-0815) the environment PROFILE in force — `name` null when none — how it was selected, and the profiles
        -- of build-system shapes BELOW the root that it does not apply (a monorepo parent selects none of its children's)
        profile = M.profile_doc(store),
        -- (the wire contract every answer carries, so a client can refuse a protocol it does not speak, CART-2086)
        protocol = M.PROTOCOL, positions = M.POSITIONS,
        index = thin and 'index-only' or 'full',
        generation = store.generation or 0,
        partial = nn(d.partial),
        counts = { nodes = #(d.nodes or {}), edges = #(d.edges or {}),
            calls = #(d.calls or {}), files = files },
        -- THE FRONTIER: what was NOT looked at, stated positively
        -- (no_parser: the languages whose files are unparsed because THIS HOST has no parser for them, CART-2131)
        frontier = { unparsed_files = unparsed, examples = unparsed_files, calls = calls,
            unclaimed_files = ufiles, unclaimed = ulist, no_parser = no_parser },
    }
end

--- the profile part of the graph doc (CART-0815), memoized per (root, profile) on the store — a root-keyed field, the
--- band-safe shape (CART-0823). `selected` = the shape and directory that select it (up the ancestor chain), or
--- `override` when the graph's profile is not the one shapes select; `below` = shapes under the root whose profile the
--- graph does NOT apply; `boundaries` (a polyglot root only, CART-2108) = the boundaries that attach a profile.
-- a profile's runtime, read off its artifact (CART-2065): NUL when no artifact loads
local function runtime_of(rt)
    local okp, p = pcall(require('cartograph.spec.profile').load, rt)
    if not (okp and p) then return NUL end
    return { name = rt, lang = nn(p.lang), version = nn(p.version), lang_version = nn(p.lua_version),
        lang_runtime = nn(p.lua_runtime) }
end

-- the Lua dialect the graph was parsed under, and its source (CART-2065)
local function dialect_of(d)
    return type(d.lua_dialect) == 'table'
        and { version = nn(d.lua_dialect.version), source = nn(d.lua_dialect.source) } or NUL
end

function M.profile_doc(store)
    local d = store.data or {}
    if type(d.root) ~= 'string' or d.root == '' or d.root:match('^%w+://') then
        return { name = nn(d.profile), selected = NUL, below = {},
            runtime = d.profile and runtime_of(d.profile) or NUL, dialect = dialect_of(d) }
    end
    local m = store._profile_memo
    if m and m.root == d.root and m.profile == d.profile then return m.doc end
    local shapes = require 'cartograph.shapes'
    local ok, sel = pcall(shapes.profile_for, d.root)
    sel = ok and sel or nil
    local selected = NUL
    -- ★ BOUNDARIES (CART-2108): a POLYGLOT graph applies a profile per boundary — its name is the summary
    -- ('node+otp'), its `selected` the root boundary's upward selection, and a shape below is APPLIED when its
    -- boundary resolves its language to its profile. A trivial graph answers exactly as before
    local Bd = d.profiles and require('cartograph.boundary') or nil
    local B = Bd and Bd.from_data(d.profiles) or nil
    -- (`evidence`: the markers the shape's rule matched — `info.json + control.lua` — the "which rule" an agent otherwise
    -- greps shapes.lua for, CART-2065)
    if B then
        if sel then selected = { shape = sel.name, dir = sel.dir, inherited = sel.inherited or false, evidence = nn(sel.evidence) } end
    elseif d.profile and sel and sel.profile == d.profile then
        selected = { shape = sel.name, dir = sel.dir, inherited = sel.inherited or false, evidence = nn(sel.evidence) }
    elseif d.profile then
        selected = 'override'
    end
    local below = {}
    local okb, rows = pcall(shapes.profiles_below, d.root)
    for _, r in ipairs(okb and rows or {}) do
        local applied
        if B then
            local p = require('cartograph.spec.profile').load(r.profile)
            applied = p and p.lang and Bd.resolve(B, r.dir .. '/', p.lang) == r.profile
        else
            applied = r.profile == d.profile
        end
        if not applied then below[#below + 1] = { dir = r.dir, shape = r.name, profile = r.profile } end
    end
    -- ★ WHAT THE PROFILE IMPLIES (CART-2065): its runtime — the language, the RUNTIME/API version the artifact describes, and
    -- the LANGUAGE version it pins where it does (`lua_version`: Factorio embeds Lua 5.2) — read off the artifact itself;
    -- and the Lua DIALECT this graph was actually parsed under, with where it came from (`profile:lua-factorio` -> 5.2:
    -- FLOW-0106's "why does this root dump at ver 52")
    local runtime = NUL
    if B then
        local rts = {}
        for _, rt in ipairs(Bd.runtimes(B)) do rts[#rts + 1] = runtime_of(rt) end
        runtime = rts
    elseif d.profile then
        runtime = runtime_of(d.profile)
    end
    local doc = { name = nn(d.profile), selected = selected, below = below, runtime = runtime, dialect = dialect_of(d) }
    if B then
        -- (polyglot only — a new field: each boundary that attaches a profile, its source and markers)
        local bl = {}
        for _, b in ipairs(B.list) do
            if next(b.langs) then
                bl[#bl + 1] = { dir = b.dir, source = b.source, markers = b.markers, langs = b.langs }
            end
        end
        doc.boundaries = bl
    end
    store._profile_memo = { root = d.root, profile = d.profile, doc = doc }
    return doc
end

-- ⚠⚠⚠ THE NINTH BAND-UNSAFE CACHE, AND IT WAS IN THIS FILE (CART-0823, the
-- class of CART-0822). It read `c.gen == gen and c.store == store`, which LOOKS
-- like an identity check and is VACUOUS: `store` is a singleton MODULE TABLE, so
-- `c.store == store` is true forever and the memo was keyed on the generation
-- ALONE. ★ A guard that never fires reads exactly like a passing test.
-- ⚠ AND THE CART-0822 FENCE STRUCTURALLY COULD NOT SEE IT: that fence forbids a
-- FILE-SCOPE LOCAL keyed on store.generation, and this is a MODULE-TABLE FIELD
-- (`M._graph_cache = …`, a dotted target). The fence is widened in
-- tests/session_spec.lua to cover dotted targets on anything but `store`.
-- ★★ IT MATTERS MOST HERE, WHICH IS WHY IT IS FIXED IN THIS TICKET RATHER THAN
-- FILED: M.graph runs on EVERY answer, and multi-band discoverability rests on
-- the envelope's `graph` naming the band that answered. This cache is the one
-- thing that could make it LIE. Reachable over the wire on a write host — a
-- txn_apply in band A bumps A's generation to B's (fresh opens land on 1 and 2,
-- one write equalizes), and every envelope from band B then carries A's doc.
function M.graph(store)
    local gen = store.generation or 0
    local c = store._graph_doc
    local doc
    if c and c.gen == gen then
        doc = c.doc
    else
        doc = build_graph(store)
        store._graph_doc = { gen = gen, doc = doc }
    end
    -- `writable` is stamped on EVERY call, never inside build_graph: it is a fact
    -- about the HOST, and the memo is keyed on the graph's generation, so freezing
    -- it there would publish whatever the flag happened to be at the first answer.
    doc.writable = M.WRITABLE
    -- ★ AND `band` FOR THE SAME REASON, ONE RUNG OUT: which band answered is a
    -- fact about the SESSION, not about this graph's content. Stamped per call so
    -- a memo can never publish a stale band name — the whole point of naming it.
    -- nil on a single-band host, where the question does not arise.
    doc.band = next(session.bands or {}) and session.active or nil
    -- ★ AND `drift` (CART-1884): how far the root's repository has moved since `revision` — a fact about NOW, so stamped
    -- per call like `writable`, never frozen in the generation memo
    doc.drift = M.drift(store) or NUL
    return doc
end

--- how far the root's repository has moved from the graph's recorded revision
--- -> { head, moved, ref, behind, changed (files git says differ since), stale (of those, the ones that differ from what
--- this graph read), examples } | nil.
--- Memoized for DRIFT_TTL_MS per (root, revision) — a burst of answers asks git once; the key is the root and the
--- revision record itself, never the generation (the band-safe shape, CART-0823).
M.DRIFT_TTL_MS = 5000
function M.drift(store)
    local d = store.data
    local rev = d and d.revision
    if type(rev) ~= 'table' then return nil end
    -- (hrtime, not uv.now: uv.now is the loop's CACHED time, and mcpserve's serve loop blocks on stdin without running
    -- the loop, so between requests it never moved and the memo served `behind 0` to a host 121 commits behind, CART-2257)
    local m, now = store._drift_memo, vim.uv.hrtime() / 1e6
    if m and m.root == d.root and m.rev == rev and now - m.t < M.DRIFT_TTL_MS then return m.v end
    local v = require('cartograph.provenance').drift(d.root, rev)
    if v then
        -- ★ WHICH OF THE FILES GIT SAYS CHANGED DIFFER FROM WHAT THIS GRAPH READ: a stamped file by its stamp (a refresh
        -- after a save, or a txn_apply, re-stamped it — committing it then moves HEAD over content the graph has); an
        -- unstamped one the extractor would parse is new since. Only these make an answer disagree with the disk
        local stamps, lang_of = d.stamps or {}, require('cartograph.providers.treesitter').lang_of
        local stale, ex = 0, {}
        for _, f in ipairs(v.changed) do
            local differs
            if stamps[f] then differs = store.stale(f) else differs = lang_of(f) ~= nil end
            if differs then stale = stale + 1; if #ex < 8 then ex[#ex + 1] = f end end
        end
        v.changed, v.stale, v.examples = #v.changed, stale, ex
    end
    store._drift_memo = { root = d.root, rev = rev, t = now, v = v }
    return v
end

--- Does this graph have a call graph at all? The CAPABILITY question, not the
--- provenance one (store.lua's own distinction): a fully materialized thin index
--- answers yes.
function M.has_calls(store)
    if store.is_index_only and store.is_index_only() then return false end
    return (store.data or {}).calls ~= nil
end

-- ★★ A NEED KNOWABLE BEFORE THE CALL IS DECLARED, NOT DISCOVERED (CART-1975, CUI-0009 a). These were raised ad hoc
-- inside each verb's run, so a reader of the catalogue (graph_info, tools/list) could not see that mentions needs a
-- mention index or helm_chart a helm binary until it called. Each is a fact about the HOST or the GRAPH — never about
-- the arguments — so it is checked once, centrally, in M.answer, and disclosed the way needs_calls is. The rule names
-- are the ones the verbs raised before; clients key on them. ⚠ A refusal that depends on the ARGUMENTS (which profile,
-- which tactic, which path) cannot be decided before the call and is NOT a need: it stays in the verb's run.
M.NEEDS = {
    ['mention-index'] = { rule = 'no-mention-index',
        check = function (store) return store.has_mention_index() end,
        reason = 'this graph carries no identifier mention index, so "no file mentions this name" would be a property of the extraction, not of the code (index_only skips the collect pass that builds it; some languages opt out with spec.name_index = false)',
        remedy = 'reopen the root with a full extract, or ask edges_callers, which answers the stronger resolved-reference question',
        unavailable = 'this graph has no mention index (index-only, or a language that opts out) — the verb refuses rather than answering "no file mentions it"' },
    helm = { rule = 'no-helm',
        check = function () return require('cartograph.helm').binary() ~= nil end,
        reason = 'no helm binary on PATH: a chart is read through its renderer',
        remedy = 'install helm (pkgit -i helm)',
        unavailable = 'no helm binary on this host\'s PATH — a chart is read through its renderer' },
    kustomize = { rule = 'no-kustomize',
        check = function () return require('cartograph.kustomize').binary() ~= nil end,
        reason = 'no kubectl or kustomize on PATH: an overlay is read through its builder',
        remedy = 'install kubectl (pkgit -i kubectl)',
        unavailable = 'no kubectl or kustomize on this host\'s PATH — an overlay is read through its builder' },
}

-- ── ★★ THE CATALOGUE IS A NAMESPACE VALUE (CART-1977, CUI-0009 c) ─────────────
-- Tactics have been mounted since CART-1160 (toolbelt.namespace); the verbs were a flat table, so "this session holds
-- the full set minus X" had no value to be. Each verb is mounted at `verbs/<name>` (target = its name) in a
-- cartograph.namespace value. ★ SUBTRACTION BY CONSTRUCTION: the only producers are M.catalogue() (the full set) and
-- M.umount_verb (one fewer) — there is no verb-mount operation, so a session can never hold MORE than the catalogue
-- (the loadout law, kb layouts-vs-loadouts). ★ AND THE DEFAULT IS THE FULL SET BY CONSTRUCTION, NOT BY CONVENTION:
-- the session's value is PASSED to M.answer (`opts.mounts`) by the agent host (tools/mcpserve.lua, argv `--umount`);
-- a caller that passes nothing — the cockpit, lsp.lua, lint.lua, a test — gets nil, and nil is the full catalogue.
-- No module state, so no in-editor caller can be affected by a session it is not.
-- ⚠ AN UNMOUNTED VERB IS ADVERTISED, NOT HIDDEN (the read-only precedent): tools/list keeps it with its rule, the call
-- refuses `unmounted`, and the refusal's candidates are the mounted siblings (CART-1979).
local ACTIVE_NS -- the catalogue of the session whose M.answer is running; nil = the full set

function M.catalogue()
    local namespace = require 'cartograph.namespace'
    local ns = namespace.empty()
    for _, k in ipairs(M.ORDER) do ns = namespace.mount(ns, 'verbs/' .. k, k) end
    return ns
end

--- `ns` (nil = the full catalogue) with verb `name` unmounted -> ns' | nil, why
function M.umount_verb(ns, name)
    if not M.VERBS[name] then
        return nil, ('%q is not a verb (have: %s)'):format(tostring(name), table.concat(M.ORDER, ', '))
    end
    return require('cartograph.namespace').umount(ns or M.catalogue(), 'verbs/' .. name)
end

--- is verb `name` mounted in `ns`? nil `ns` = the running session's (ACTIVE_NS), and no session = the full set
function M.mounted(ns, name)
    ns = ns or ACTIVE_NS
    if ns == nil then return M.VERBS[name] ~= nil end
    local hit = require('cartograph.namespace').resolve(ns, 'verbs/' .. name)
    return hit ~= nil and hit.rest == '' and M.VERBS[name] ~= nil
end

--- the first declared need of verb `v` this store/host does not meet: name, NEEDS entry | nil
function M.unmet(store, v)
    for _, n in ipairs(v.needs or {}) do
        local d = assert(M.NEEDS[n], 'undeclared need ' .. tostring(n))
        if not d.check(store) then return n, d end
    end
end

--- why verb `name` cannot be called on this store/host, in the CENTRAL GATE'S ORDER (permission, graph, needs):
--- rule, why | nil. graph_info and tools/list read this, so the catalogue and the refusal cannot disagree.
function M.unavailable(store, name, ns)
    local v = M.VERBS[name]
    -- THE SESSION FIRST (CART-1977): an unmounted verb is not what this session said it is doing, whatever the host
    if not M.mounted(ns, name) then
        return 'unmounted', 'this session unmounted the verb from its catalogue (mcpserve --umount) — it refuses rather than answering'
    end
    if v.mutates and not M.WRITABLE then
        return 'read-only', 'this host was started read-only — the verb writes to the tree and refuses rather than doing it without permission'
    end
    if v.needs_calls and not M.has_calls(store) then
        return 'thin-index', 'this graph has no call graph (index-only) — the verb refuses rather than answering "none"'
    end
    local _, d = M.unmet(store, v)
    if d then return d.rule, d.unavailable end
end

--- ★★ A REFUSAL NAMES WHAT TO SWITCH TO, AS DATA (CART-1979, CUI-0009 e). lang-scope's remedy named an alternative in
--- prose and no other refusal named one at all, so an agent had to parse English to find its next call. The candidate
--- VERBS are the ones declaring the SAME question (`answers`, CART-1976) that this host and graph can serve now
--- (M.unavailable) and that serve the subject's language when it is known (`lang`). Each row carries its subject kind
--- and `same_subject`, because a sibling may need a different handle (mentions takes a name, edges_callers a node):
--- that is stated, not filtered, so the caller decides whether re-addressing is worth it. ⚠ NAMES THAT EXIST TODAY
--- ONLY — verbs, host flags, bands; never a loadout name (CART-0855 Layer 2 is deferred). An empty list is a claim:
--- nothing on this host answers the same question.
function M.candidates(store, verb, lang, ns)
    local v, out = M.VERBS[verb], {}
    for _, k in ipairs(M.ORDER) do
        local c = M.VERBS[k]
        if k ~= verb and c.answers == v.answers and not M.unavailable(store, k, ns) then
            local serves = not (lang and c.langs)
            for _, l in ipairs(lang and c.langs or {}) do if l == lang then serves = true end end
            if serves then
                out[#out + 1] = { kind = 'verb', role = 'alternative', name = k, question = c.answers, subject = c.subject,
                    same_subject = c.subject == v.subject,
                    langs = c.langs and table.concat(c.langs, ' ') or NUL }
            end
        end
    end
    return out
end

local function host_flag(name, change, why)
    return { kind = 'host-flag', name = name, change = change, why = why }
end

-- ── ★★ RUN-TIME REFUSALS NAME WHAT TO DO NEXT, TOO (CART-1986) ─────────────────
-- CART-1979 gave the central gate's refusals candidates; the 44 rules a verb's OWN run raises (CART-1982 `refuses`)
-- still named their next move in prose. Each rule gets ONE class here, and the class — not the rule — decides the rows:
--   arg = <kind>      the ARGUMENT was wrong: the verbs that PRODUCE a valid one (role `producer`, `supplies` = <kind>);
--                     call one, then RETRY THE SAME VERB — a producer is not an alternative
--   decline = true    the analysis said no for this subject: the same-question siblings (role `alternative`, CART-1979)
--   prerequisite = v  a step was skipped: call v first, then retry (role `prerequisite`)
--   host = flag       the host forbids it: the host flag that grants it
--   omit = argname    drop that argument (the default is always valid)
--   none = why        nothing on this host fixes it — an empty list, and `why` is the claim
-- A refusing SITE may add rows it alone knows (an ambiguous file's hits, the band serving a plan's root, the planner
-- that minted a plan); they are merged FIRST. Order: argument/band values, prerequisite, producers, alternatives, host
-- flag. Every verb row passes agent.unavailable for the calling session (CART-1977), and no verb is offered to itself.
-- ⚠ A RULE NO CLASS COVERS gets NO candidates field (not an empty list, which would claim "nothing answers this"):
-- tests/refuses_spec.lua fences that every declared rule has a class and every class is used.
local ARG_PRODUCERS = {
    node = { 'node_find', 'node_at' }, file = { 'node_find' }, position = { 'node_at' },
    object = { 'k8s_findings' }, profile = { 'portability_targets' }, journal = { 'journal_list' },
    tactic = { 'toolbelt_list' }, recipe = { 'txn_save' },
    plan = 'planners', -- DERIVED: the verbs stash_plan's invocations come from (VERB_OF_FAMILY, CART-1912)
}
M.ARG_PRODUCERS = ARG_PRODUCERS
M.RUN_RULES = {
    ['ambiguous-file'] = { arg = 'file' }, ['unknown-file'] = { arg = 'file' },
    ['stale-ref'] = { arg = 'node' }, ['unknown-node'] = { arg = 'node' }, ['no-address'] = { arg = 'node' },
    ['ref-caveat'] = { arg = 'node' }, ['bad-seed'] = { arg = 'node' },
    ['stale-file'] = { none = 'the graph\'s span no longer describes the file; only a fresh read of the graph (a host restarted on the root) aligns them' },
    ['no-subject'] = { arg = 'position' },
    ['ambiguous-object'] = { arg = 'object' }, ['not-k8s-object'] = { arg = 'object' },
    ['same-profile'] = { arg = 'profile' }, ['profiles-not-comparable'] = { arg = 'profile' },
    ['unknown-plan'] = { arg = 'plan' }, ['stale-plan'] = { arg = 'plan' }, ['foreign-plan'] = { arg = 'plan' },
    ['preview-refused'] = { arg = 'plan' }, ['apply-refused'] = { arg = 'plan' }, ['recipe-schema'] = { arg = 'plan' },
    ['replan-refused'] = { arg = 'plan' }, ['no-plan-minted'] = { arg = 'plan' },
    ['unknown-entry'] = { arg = 'journal' }, ['not-latest'] = { arg = 'journal' }, ['not-applied'] = { arg = 'journal' },
    ['unknown-tactic'] = { arg = 'tactic' }, ['cannot-run'] = { arg = 'tactic' },
    ['no-path'] = { arg = 'recipe' }, ['unreadable-path'] = { arg = 'recipe' }, ['unreadable-recipe'] = { arg = 'recipe' },
    ['cannot-plan'] = { decline = true }, ['cannot-annotate'] = { decline = true }, ['cannot-derive'] = { decline = true },
    ['cannot-invert'] = { decline = true }, ['does-not-fit'] = { decline = true }, ['no-partition'] = { decline = true },
    ['executes-on-read-only'] = { host = '--write' }, ['read-only-host'] = { host = '--write' },
    ['unpreviewed'] = { prerequisite = 'txn_preview' }, ['undo-refused'] = { prerequisite = 'journal_get' },
    ['outside-plans-dir'] = { omit = 'path' }, ['unwritable-path'] = { omit = 'path' },
    ['foreign-recipe'] = { none = 'only the host serving the recipe\'s root can load it (a band row is added when this host serves it)' },
    ['unreplayable-step'] = { none = 'the file was not written by txn_save; nothing re-derives it' },
    ['no-payload'] = { none = 'the missing argument is text only the caller has' },
    ['unencodable-recipe'] = { none = 'an argument of the planner is not data; nothing re-encodes it' },
    ['unrecordable-plan'] = { none = 'a gap in the planner that minted it, not in the call' },
    ['unrenderable'] = { none = 'the chart needs its dependencies vendored or its required values passed' },
    ['no-such-file'] = { none = 'this verb edits an existing file; creating one is txn_plan_moveset\'s (a destination it writes)' },
    ['not-text'] = { none = 'a binary file has no lines: nothing addresses it by line range' },
    ['outside-root'] = { none = 'a host reads only the root it serves; start one on the directory that holds the path (CART-1918)' },
}

local function producers_of(kind)
    local p = ARG_PRODUCERS[kind]
    if p ~= 'planners' then return p or {} end
    local out = {}
    for _, v in ipairs(M.planners()) do out[#out + 1] = v end -- (VERB_OF_FAMILY and every `mints` verb, declared below; read at call time)
    table.sort(out)
    return out
end

--- the candidates of a refusal the verb's RUN raised: rows | nil (nil = the rule has no class and the site named none)
function M.run_candidates(store, verb, r)
    local cls, site = M.RUN_RULES[r.rule], type(r.candidates) == 'table' and r.candidates or nil
    if not cls and not site then return nil end
    local out, seen = {}, {}
    local function add(row)
        if not row then return end
        if row.kind == 'verb' then
            if row.name == verb or not M.VERBS[row.name] or M.unavailable(store, row.name) then return end
            local c = M.VERBS[row.name]
            row.question, row.subject = row.question or c.answers, row.subject or c.subject
        end
        local key = table.concat({ row.kind, tostring(row.name), tostring(row.value) }, '\31')
        if seen[key] then return end
        seen[key] = true
        out[#out + 1] = row
    end
    for _, row in ipairs(site or {}) do if row.kind ~= 'verb' then add(row) end end
    if cls and cls.omit then add({ kind = 'argument', role = 'omit', name = cls.omit, change = 'omit',
        why = 'omit it: the default is always valid' }) end
    if cls and cls.prerequisite then add({ kind = 'verb', role = 'prerequisite', name = cls.prerequisite,
        why = 'call it first, then retry this call' }) end
    for _, row in ipairs(site or {}) do if row.kind == 'verb' then add(row) end end
    if cls and cls.arg then
        for _, pv in ipairs(producers_of(cls.arg)) do
            add({ kind = 'verb', role = 'producer', name = pv, supplies = cls.arg,
                why = ('it produces a valid %s; then retry this call'):format(cls.arg) })
        end
    end
    if cls and cls.decline then for _, row in ipairs(M.candidates(store, verb)) do add(row) end end
    if cls and cls.host then add(host_flag(cls.host, 'add', 'restart the host with it')) end
    return out
end

-- ── verb results ────────────────────────────────────────────────────────────
-- A verb returns ONE of:
--   { result = rows, tier?, absence?, absence_why?, notes?, subject? }
--   { refusal = { rule, reason, remedy } }
-- and M.answer normalizes, fills the nulls and enforces the invariant.

local function refuse(rule, reason, remedy, extra)
    local r = { rule = rule, reason = reason, remedy = nn(remedy) }
    for k, v in pairs(extra or {}) do r[k] = v end
    return { refusal = r }
end

-- CART-1986: argument VALUES a refusal can name (an ambiguous file's hits, the objects at a position), as candidate rows
-- of the argument that was refused, CAPPED — `candidates_total` states the clip
local ARG_ROW_CAP = 10
local function arg_rows(argname, values)
    local rows = {}
    for i = 1, math.min(#values, ARG_ROW_CAP) do
        rows[i] = { kind = 'argument', role = 'value', name = argname, value = values[i] }
    end
    return rows
end

local function unknown_file(store, path, why, hits, argname)
    if why == 'ambiguous' then
        return refuse('ambiguous-file',
            ('%q matches %d files in this graph (%s…)'):format(path, #hits, table.concat(hits, ', ', 1, math.min(3, #hits))),
            'pass a longer path suffix, or the exact key graph_info/node_find reports',
            { candidates = arg_rows(argname or 'file', hits), candidates_total = #hits })
    end
    return refuse('unknown-file',
        ('%q is not a file in this graph (%d files extracted)'):format(path, graph_file_count(store)),
        'pass a path relative to the graph root, or any unique trailing /-segment of one; node_find reports the exact keys')
end

-- ── verb: graph_info ────────────────────────────────────────────────────────

-- Phase 1's five, then THE ANALYSIS CATALOGUE (CART-0145) in the ticket's own
-- frequency order: clones, cone, ladder, territory, then the honesty family.
-- Each is ONE DISPATCH ENTRY over a function that already exists and already
-- returns rows. THE RULE THAT DECIDED WHAT IS *NOT* HERE: where a capability
-- exists only as report() lines, it was LEFT OUT rather than scraped — a missing
-- verb is honest, a scraped one is a latent break. See the file's tail comment
-- for the list of what was skipped and why.
local ORDER = { 'graph_info', 'node_find', 'node_at', 'scope_at', 'node_text', 'edges_callers', 'edges_callees',
    'why', 'lint_run',
    'clones_find', 'cone', 'ladder', 'territory', 'census', 'sites', 'mentions', 'externals', 'template_counts',
    -- THE VERSION AXIS (CART-0595), listed after the external surface because it
    -- is that surface scored twice: the roster first (there is no from/to to
    -- guess at), then the READ diff, then the CALL diff it must not be mistaken
    -- for.
    'portability_targets', 'portability_move', 'portability_move_calls', 'portability_sites',
    -- FEDERATION (CART-1160 step 9): this graph's PORTS, for a client that mounts this host as a band — a READ
    'ports',
    -- THE LIST PANE'S CURRENT ITEM (CART-2101): a READ of what the source shares, absent on a headless host
    'selection',
    -- INFRASTRUCTURE (CART-1048, CART-1297): Kubernetes manifests' soft edges, a Helm chart rendered and linted, a plain
    -- chart's stages — READS (a render goes to a temp directory)
    'k8s_findings', 'k8s_traces', 'helm_chart', 'helm_stages', 'kustomize_overlays', 'helmfile_releases',
    -- THE WRITE AXIS (CART-0146), listed in the order it may be TRUSTED in and
    -- was built in: propose, diff, read the history, then write, then reverse.
    'txn_plan_moveset', 'txn_plan_optimize', 'txn_plan_declare',
    'txn_plan_annotate', 'txn_plan_extract_family', 'txn_plan_clonemerge', 'txn_plan_replace', 'txn_plan_text', 'txn_plan_propagate',
    'txn_plan_invert', 'txn_plan_transplant',
    -- THE TOOLBELT (named tactics, lua/cartograph/tactics/): discoveries re-measure, write tactics preview first
    'toolbelt_list', 'toolbelt_run',
    'txn_preview',
    -- the handoff: plan on a read-only host, apply on an armed one
    'txn_save', 'txn_load',
    'journal_list', 'journal_get',
    'txn_apply', 'txn_undo' }

--- ★ THE MENTION INDEX'S COVERAGE, PER LANGUAGE (CART-1008 item 3). A name is written where it is DEFINED, so every
--- nameable definition's name belongs to its own file's entry; one that is not was skipped by a RULE, and `mentions`
--- reads "0 files" for it. Since 412d0900 a definition's name is unioned into its entry, so what is left is the index's
--- documented rules: SHORT (under 3 characters), STDLIB (the language's vocabulary), SHAPE (no identifier tail — a
--- bracket-string member), OFF (a language whose mentions are off by decision: no entry for the file at all, CART-0845).
--- Anything else is UNEXPLAINED — a skip no rule accounts for (an indexed language's file with no entry, a defined name
--- missing from its entry), which is a bug in the index, so it is counted apart.
--- -> { [lang] = { defs, skipped, short, stdlib, shape, off, unexplained } } | nil (no index)
function M.mention_coverage(data)
    local names = data and data.names
    if not names then return nil end
    local tsm = require 'cartograph.providers.treesitter'
    local noindex = tsm._DEF_NOINDEX or {}
    local out = {}
    for _, n in ipairs(data.nodes or {}) do
        local nm, f = n.name, n.file
        if nm and f and not noindex[n.kind] and not n.anon and not nm:find('#cb$') and not nm:find('#ret$') then
            local lang = tsm.lang_of(f) or '?'
            local r = out[lang]
            if not r then r = { defs = 0, skipped = 0, short = 0, stdlib = 0, shape = 0, off = 0, unexplained = 0 }; out[lang] = r end
            r.defs = r.defs + 1
            local entry = names[f]
            local tail = nm:match('([^%.:#>]+)$')
            local why
            -- (the RULES first: a file of an indexed language may hold no entry because every name in it is short or
            -- stdlib — hugo's closer.go: Close, Add, Lock — and that is the rules' doing, not a gap)
            if not entry and not tsm._names_indexed(f) then why = 'off'
            elseif not (tail and tail:match('^[%a_$][%w_$]*[?!=]?$')) then why = 'shape'
            elseif #tail < 3 then why = 'short'
            elseif not (entry or ''):find('\31' .. tail .. '\31', 1, true) then
                local sp = tsm.spec[lang]
                why = (sp and sp.stdlib_names and sp.stdlib_names[tail]) and 'stdlib' or 'unexplained'
            end
            if why then r.skipped = r.skipped + 1; r[why] = r[why] + 1 end
        end
    end
    return out
end

local function v_graph_info(store)
    local rows = {}
    for _, name in ipairs(ORDER) do
        local v = M.VERBS[name]
        -- THE WRITE PERMISSION IS A SECOND CAPABILITY AXIS (CART-0146), and the declared needs a third (CART-1975).
        -- `needs_calls` is about the GRAPH, `mutates` about the HOST, `needs` about either — a verb can be unavailable
        -- for any of them and an agent's next move differs, so the RULE rides beside the boolean: it is the rule the
        -- central gate would refuse with, in the gate's own order (M.unavailable).
        local rule, why = M.unavailable(store, name)
        local available = rule == nil
        rows[#rows + 1] = { verb = name, summary = v.summary,
            tier_basis = v.tier_basis, mutates = v.mutates or false,
            -- CART-0304: the LANGUAGES this verb serves, or null for a verb that
            -- serves any. Null is a CLAIM of generality here, not a missing field
            -- — the same reading `needs_calls = false` gets.
            langs = v.langs and table.concat(v.langs, ' ') or NUL,
            -- CART-0972: what this verb is ADDRESSED AT. An agent holding a finding
            -- reads its own row's fields against this column to know which verbs the
            -- handle fits — which is the whole of the routing question that ticket
            -- was opened to design a table for.
            subject = v.subject or NUL,
            -- CART-1936: the argument ALIASES it accepts, `alias -> argument` (a sibling verb's spelling of the same subject)
            aliases = (function ()
                local l = {}
                for _, a in ipairs(v.args) do for _, al in ipairs(a.aliases or {}) do l[#l + 1] = al .. ' -> ' .. a.name end end
                return #l > 0 and l or NUL
            end)(),
            -- CART-1976: the QUESTION this verb answers, as a closed slug and its question-index heading
            answers = v.answers, question = M.QUESTION[v.answers],
            -- CART-0581: WHICH QUANTIFIER produced the headline `tier`. Without
            -- it, `tier: inferred` from a floor verb and from a peak verb are
            -- the same string carrying opposite claims.
            tier_headline = nn(v.tier_headline),
            needs_calls = v.needs_calls or false,
            needs = v.needs and table.concat(v.needs, ' ') or NUL,
            mounted = M.mounted(nil, name), -- CART-1977: in THIS session's catalogue
            -- CART-1982: the rules the verb's OWN run may refuse with, depending on its arguments (the central gate's
            -- rules — read-only, thin-index, needs, lang-scope, unmounted, unknown-band — are the other columns)
            refuses = v.refuses,
            available = available, unavailable_why = nn(why), unavailable_rule = nn(rule),
            absences = v.absences }
    end
    -- ★★ THE ROSTER RIDES ON THE NEGOTIATION SURFACE (CART-0823). graph_info's
    -- job is to say what may be asked at all, and on a multi-root host "of
    -- which root?" is part of that. Without it an agent can read `band` in a
    -- tool schema and still not know what the other bands ARE — the enum gives
    -- names, this gives each name its ROOT, which is what makes the choice
    -- meaningful. A NOTE rather than a row: the rows describe verbs, and mixing
    -- two kinds of row into one list is how a result stops being one thing.
    local notes
    local rows2 = multiband()
    if rows2 then
        local parts = {}
        for _, b in ipairs(rows2) do
            parts[#parts + 1] = ('%s%s -> %s'):format(b.name, b.active and '*' or '', b.root)
        end
        notes = { { kind = 'bands',
            why = ('%d roots are open in this session (* = active, answers default to it); pass `band` to any verb to switch. ⚠ This SELECTS a root, it does not JOIN two — no verb here spans bands: %s')
                :format(#rows2, table.concat(parts, ' · ')) } }
    end
    -- ★ A PROFILE THIS ROOT DOES NOT APPLY (CART-0815): selection walks UP and picks one; a monorepo parent's children
    -- carry their own build-system shapes, and their environment calls (OTP's stdlib: 14,735 on brotardcast) read as
    -- external while every count looks clean. Named here, so an empty profile is not mistaken for a language that has none
    local pd = M.profile_doc(store)
    -- ★ WHICH PROFILE THIS ROOT GETS, AND WHY, IN ONE SENTENCE (CART-2065): the shape rule that selected it and the markers
    -- it matched, the profile, the runtime and language version it implies, and the Lua dialect the files were parsed
    -- under. FLOW-0106 had to grep shapes.lua to learn why a root dumps at ver 52
    do
        local function rtxt(r)
            if r == NUL or type(r) ~= 'table' then return nil end
            local bits = {}
            if r.lang ~= NUL then bits[#bits + 1] = tostring(r.lang) .. (r.lang_version ~= NUL and (' ' .. tostring(r.lang_version)) or '') end
            if r.version ~= NUL then bits[#bits + 1] = 'runtime ' .. tostring(r.version) end
            if r.lang_runtime ~= NUL then bits[#bits + 1] = 'on ' .. tostring(r.lang_runtime) end
            return #bits > 0 and table.concat(bits, ', ') or nil
        end
        local sel, why = pd.selected
        if pd.name == NUL then
            why = 'this root applies NO environment profile: no shape rule matched it or a directory above it (shapes.registry)'
        elseif sel == 'override' then
            why = ('the profile %s was GIVEN (an override), not selected by a shape rule'):format(tostring(pd.name))
        elseif type(sel) == 'table' then
            why = ('the profile %s, selected by the shape rule `%s`%s at %s%s'):format(tostring(pd.name), tostring(sel.shape),
                sel.evidence ~= NUL and (' (' .. tostring(sel.evidence) .. ')') or '', tostring(sel.dir),
                sel.inherited and ' — INHERITED from a directory above the root' or '')
        else
            why = ('the profile %s (per boundary, see profile-boundaries)'):format(tostring(pd.name))
        end
        local implies = {}
        if type(pd.runtime) == 'table' and pd.runtime.name then
            implies[#implies + 1] = rtxt(pd.runtime)
        elseif type(pd.runtime) == 'table' then
            for _, r in ipairs(pd.runtime) do local t = rtxt(r); if t then implies[#implies + 1] = r.name .. ': ' .. t end end
        end
        if #implies > 0 then why = why .. '; it implies ' .. table.concat(implies, ' · ') end
        if pd.dialect ~= NUL and pd.dialect.version ~= NUL then
            why = why .. ('; Lua files parse as dialect %s (from %s)'):format(tostring(pd.dialect.version), tostring(pd.dialect.source))
        end
        notes = notes or {}
        notes[#notes + 1] = { kind = 'profile-selection', premise = 'profile-selection', why = why,
            evidence = { profile = pd.name, selected = pd.selected, runtime = pd.runtime, dialect = pd.dialect } }
    end
    if pd.boundaries then
        -- ★ THE BOUNDARIES IN FORCE (CART-2108): a polyglot root resolves each file's profile through its boundary
        local parts = {}
        for _, b in ipairs(pd.boundaries) do
            local ls = {}
            for l, rt in pairs(b.langs) do ls[#ls + 1] = l .. '=' .. rt end
            table.sort(ls)
            parts[#parts + 1] = ('%s %s (%s)'):format(b.dir == '' and '.' or b.dir, table.concat(ls, ','), b.source)
        end
        notes = notes or {}
        notes[#notes + 1] = { kind = 'profile-boundaries', premise = 'profile-selection',
            why = ('this root is POLYGLOT: each file takes the profile of its nearest boundary declaring its language — %s. Detected from build markers up from the root and down to depth %d'):format(
                table.concat(parts, ' · '), require('cartograph.boundary').DEPTH),
            evidence = { profile = pd.name, boundaries = pd.boundaries } }
    end
    -- (and when this open REINDEXED by boundary — boundary phase 2, CART-2132 — one info line says how much it redid)
    local br = store.data and store.data.boundary_reindex
    if type(br) == 'table' and (br.files or 0) > 0 then
        notes = notes or {}
        notes[#notes + 1] = { kind = 'boundary-reindex', premise = 'cache',
            why = ('the boundaries changed since this graph was cached: this open re-extracted the %d file(s) whose boundary now gives them another profile, and took the rest from the cache'):format(br.files),
            evidence = { files = br.files } }
    end
    if #pd.below > 0 then
        local parts, profs = {}, {}
        for i, r in ipairs(pd.below) do
            if i <= 6 then parts[#parts + 1] = ('%s -> %s'):format(r.dir, r.profile) end
            profs[r.profile] = true
        end
        local pl = {}
        for p in pairs(profs) do pl[#pl + 1] = p end
        table.sort(pl)
        notes = notes or {}
        notes[#notes + 1] = { kind = 'profiles-not-applied', premise = 'profile-selection',
            why = ('this root applies %s; %d director%s below it carry their own build-system shape selecting %s (%s) — their calls into those environments resolve as EXTERNAL here. Open each as its own root, or as a band, for answers that use them'):format(
                pd.name ~= NUL and ('the profile ' .. tostring(pd.name)) or 'NO profile', #pd.below, #pd.below == 1 and 'y' or 'ies',
                table.concat(pl, ', '), table.concat(parts, ', ')),
            evidence = { profile = pd.name, below = pd.below } }
    end
    -- ★ A LANGUAGE THIS HOST CANNOT PARSE (CART-2131): its files are in the graph as unparsed frontier modules, so every
    -- count, lint and absence answer is about the REST of the tree. An isolated host (XDG_DATA_HOME / NVIM_APPNAME
    -- redirected) loses every non-bundled parser; said here, with the files it costs
    do
        local by, total = {}, 0
        for _, n in ipairs(store.data and store.data.nodes or {}) do
            if n.kind == 'module' and n.unparsed and n.noparser then by[n.noparser] = (by[n.noparser] or 0) + 1; total = total + 1 end
        end
        if total > 0 then
            local parts = {}
            for l, k in pairs(by) do parts[#parts + 1] = { l = l, k = k } end
            table.sort(parts, function (a, b) if a.k ~= b.k then return a.k > b.k end return a.l < b.l end)
            local txt = {}
            for _, x in ipairs(parts) do txt[#txt + 1] = ('%s (%d file%s)'):format(x.l, x.k, x.k == 1 and '' or 's') end
            notes = notes or {}
            notes[#notes + 1] = { kind = 'no-parser', premise = 'parsers',
                why = ('no tree-sitter parser for %s on this host: %d file(s) are in the graph UNPARSED — no functions, calls or uses from them, so counts, lints and absence answers cover the rest of the tree only. Install the parser(s), or run with the runtimepath that has them'):format(
                    table.concat(txt, ', '), total),
                evidence = { files = total, languages = by } }
        end
    end
    -- ★ HOW CURRENT THE GRAPH IS, PER FILE (CART-1884): `graph.revision` / `graph.drift` speak about COMMITS; an edit
    -- not committed moves no commit. Every file the graph stamped is checked against the disk NOW — graph_info only,
    -- it is a stat per file
    local stamps = store.data and store.data.stamps
    if stamps and next(stamps) then
        local checked, stale, ex = 0, 0, {}
        for f in pairs(stamps) do
            checked = checked + 1
            if store.stale(f) then stale = stale + 1; ex[#ex + 1] = f end
        end
        table.sort(ex)
        for i = #ex, 9, -1 do ex[i] = nil end
        notes = notes or {}
        notes[#notes + 1] = { kind = 'stale-files', premise = 'stamps',
            why = stale > 0 and ('%d of the %d files this graph read changed on disk since (or are gone): answers about them describe the old text'):format(stale, checked)
                or ('all %d files this graph read are unchanged on disk'):format(checked),
            evidence = { checked = checked, stale = stale, examples = ex } }
    end
    -- ★ HOW MANY INCLUDES ARE A GUESS (CART-2126): an import edge carries `inferred` when the include is HEDGED — a
    -- loader recognised by its NAME (mantis's require_api: a verb named require_* / include_* / load_ with a .php
    -- argument), a computed path matched by its TAIL (CART-0944). Nothing read the mark, so every reader of the import
    -- graph (require cycles, cones, the boundary summaries) took a guessed include as a fact
    local ni, nh, vias, ex = 0, 0, {}, nil
    for _, e in ipairs((store.data and store.data.edges) or {}) do
        if e.kind == 'import' then
            ni = ni + 1
            if e.inferred then
                nh = nh + 1
                local v = e.via or 'inferred'
                vias[v] = (vias[v] or 0) + 1
                ex = ex or ('%s -> %s (%s)'):format(e.from, e.to, v)
            end
        end
    end
    if nh > 0 then
        local vl = {}
        for v, c in pairs(vias) do vl[#vl + 1] = ('%s %d'):format(v, c) end
        table.sort(vl)
        notes = notes or {}
        notes[#notes + 1] = { kind = 'import-trust', premise = 'hedged-import',
            why = ('%d of the %d import edges are HEDGED — %s (loader-name: a verb recognised by its name, path-tail: a computed path matched by its tail); a reading of the import graph rests on them as on a guess. First: %s')
                :format(nh, ni, table.concat(vl, ', '), ex),
            evidence = { imports = ni, hedged = nh, by_via = vias } }
    end
    -- ★ WHERE `mentions` CANNOT SEE (CART-1008): per language, the nameable definitions whose name the mention index
    -- skipped and by which rule — so "0 files mention X" is read against how much of this language the index covers
    local cov = M.mention_coverage(store.data)
    if cov then
        local langs, parts, any = {}, {}, false
        for l, r in pairs(cov) do if r.skipped > 0 then langs[#langs + 1] = l; any = true end end
        table.sort(langs)
        for _, l in ipairs(langs) do
            local r, rs = cov[l], {}
            for _, k in ipairs { 'short', 'stdlib', 'shape', 'off', 'unexplained' } do
                if r[k] > 0 then rs[#rs + 1] = ('%s %d'):format(k, r[k]) end
            end
            parts[#parts + 1] = ('%s %d of %d (%.1f%%: %s)'):format(l, r.skipped, r.defs, 100 * r.skipped / r.defs, table.concat(rs, ', '))
        end
        if any then
            notes = notes or {}
            notes[#notes + 1] = { kind = 'mention-index-coverage', premise = 'index-coverage',
                why = ('the mention index skips some definitions\' names by its documented rules (short = under 3 characters, stdlib = the language\'s vocabulary, shape = no identifier tail, off = mentions off for the language), so `mentions` cannot list their files: %s'):format(table.concat(parts, ' · ')),
                evidence = { by_lang = cov } }
        end
    end
    -- graph_info's own rows are a description of the instrument, never empty.
    return { result = rows, notes = notes }
end

-- ── verb: node_find ─────────────────────────────────────────────────────────

local function v_node_find(store, args)
    local q = args.query
    local want = args.kind
    local limit = tonumber(args.limit) or 100
    local lq = q:lower()
    local rows = {}
    for name, ids in pairs(store.by_name or {}) do
        local ln = name:lower()
        local how
        if ln == lq then how = 'exact'
        elseif M.tail_match(name, q) then how = 'tail'
        elseif ln:find(lq, 1, true) then how = 'substring' end
        if how then
            for _, id in ipairs(ids) do
                local n = store.node(id)
                if n and (not want or n.kind == want) then
                    rows[#rows + 1] = noderow(store, id, { match = how,
                        external = nn(n.external) })
                end
            end
        end
    end
    local rank = { exact = 1, tail = 2, substring = 3 }
    table.sort(rows, function (a, b)
        if a.match ~= b.match then return rank[a.match] < rank[b.match] end
        return site_lt(a, b)
    end)
    local notes = {}
    if #rows > limit then
        -- A CLIP IS A FACT, NOT A SILENCE: say how many were dropped.
        notes[#notes + 1] = { kind = 'clipped', why =
            ('%d matches, %d returned — raise `limit` to see the rest'):format(#rows, limit),
            evidence = { matches = #rows, limit = limit } }
        for i = #rows, limit + 1, -1 do rows[i] = nil end
    end
    if #rows > 0 then return { result = rows, notes = notes } end

    -- EMPTY: what could hide a definition of this name?
    local g = M.graph(store)
    local hits = (#q >= 2) and store.frontier_find(q) or {}
    if #hits > 0 then
        return { result = {}, absence = 'frontier', absence_why = {
            premise = 'name-in-unparsed-file',
            why = ('no node carries this name, but the text %q occurs in %d file(s) that never parsed — they were landed by text search, so nothing in them was analysed'):format(q, #hits),
            evidence = { sites = hits } } }
    end
    if #q < 2 and g.frontier.unparsed_files > 0 then
        return { result = {}, absence = 'frontier', absence_why = {
            premise = 'query-too-short-to-search-the-frontier',
            why = ('no node carries this name; %d file(s) never parsed and a query under 2 characters cannot be searched in their text, so those files were not checked at all'):format(g.frontier.unparsed_files),
            evidence = { unparsed_files = g.frontier.unparsed_files } } }
    end
    if g.partial == true then
        return { result = {}, absence = 'frontier', absence_why = {
            premise = 'partial-graph',
            why = 'no node carries this name, but this graph is a PARTIAL ingest — files are still arriving, so the name may simply not have landed yet',
            evidence = NUL } }
    end
    -- SAY WHAT WAS CHECKED (CART-1906): with unparsed files the verdict still holds — their text
    -- was searched above and holds no occurrence — but "every file parsed" would be false.
    local nu = g.frontier.unparsed_files
    return { result = {}, absence = 'absent', absence_why = {
        premise = 'no-such-name',
        why = nu > 0
            and ('no node in this graph carries a name matching %q, and its text occurs in none of the %d file(s) that never parsed — the name is not defined here'):format(q, nu)
            or ('no node in this graph carries a name matching %q, every file parsed, and the unparsed frontier is empty — the name is not defined here'):format(q),
        evidence = { names_indexed = vim.tbl_count(store.by_name or {}), unparsed_files = nu } } }
end

-- ── verb: node_at ───────────────────────────────────────────────────────────

-- ★ THE LOCALS IN SCOPE AT A LINE (CART-1897, flowpath FLOW-0126): node_at addresses DEFINITIONS, so a line inside a
-- 5,700-line function answered the function, and which of its locals a hook at that line can read was awk and grep. The
-- language's own scope model (spec.lexical_scopes, cartograph.scope — the binders the resolver uses) answers it: every
-- binder of every scope enclosing the line that is declared by then, nearest scope first. A binder outside the line's
-- innermost FUNCTION is an upvalue there; one a nearer scope rebinds is shadowed. `first_assignment`: the declaration's
-- line when it carries a value, else the first write the language's write classifier (spec.is_write) sees to that same
-- binder, else null — a parameter is assigned by its call.
-- -> rows, notes | nil, why
M.SCOPE_CAP = 500
function M.scope_at(store, file, line)
    local tsm, tsutil = require 'cartograph.providers.treesitter', require 'cartograph.spec.tsutil'
    local lang = tsm.lang_of(file)
    local spec = lang and tsm.spec[lang]
    local scopes = spec and spec.lexical_scopes
    if not scopes then return nil, 'no-scope-model' end
    local any = ((store.by_file or {})[file] or {})[1]
    local lines = any and store.content and store.content(any)
        or require('cartograph.source').line_reader(store.data)(file)
    if not lines then return nil, 'unreadable' end
    local l0 = line - 1
    if l0 < 0 or l0 >= #lines then return nil, 'out-of-range' end
    local src = table.concat(lines, '\n')
    local okp, root = pcall(require('cartograph.parsecache').root, require('cartograph.parseview').view(src, lang), lang)
    if not (okp and root) then return nil, 'unparsed' end
    local col = ((lines[line] or ''):find('%S') or 1) - 1
    local node = root:named_descendant_for_range(l0, col, l0, col)
    local sm = require('cartograph.scope').model(src, scopes)
    local wg, isw = spec.write_gate, spec.is_write
    local function first_write(name, b, sn)
        if not (wg and isw) then return NUL end
        local best
        local stack = { sn }
        while #stack > 0 do
            local n = table.remove(stack)
            local k = n:named_child_count()
            if k == 0 then
                local r, _, b0 = n:start()
                local _, _, b1 = n:end_()
                if r > b.row and b1 - b0 == #name and src:sub(b0 + 1, b1) == name and (not best or r < best) then
                    local p = tsutil.parent(n)
                    if p and wg[p:type()] and isw(n, p) and sm.binder(name, n) == b then best = r end
                end
            else for i = 0, k - 1 do stack[#stack + 1] = n:named_child(i) end end
        end
        return best and best + 1 or NUL
    end
    local rows, seen, later, outer = {}, {}, {}, false
    local n = node
    while n do
        local entry = scopes[n:type()]
        if entry then
            local tab = sm.symtab(n, entry)
            local names = {}
            for nm in pairs(tab) do names[#names + 1] = nm end
            table.sort(names, function (x, y)
                local rx, ry = tab[x].row or -1, tab[y].row or -1
                if rx ~= ry then return rx < ry end
                return x < y
            end)
            local srow = select(1, n:range())
            for _, nm in ipairs(names) do
                local b = tab[nm]
                if b.row == nil or b.row <= l0 then
                    if #rows < M.SCOPE_CAP then
                        rows[#rows + 1] = { name = nm, kind = entry.kind, line = (b.row or srow) + 1,
                            first_assignment = b.row == nil and NUL
                                or (not (b.byname and not b.alias) and b.row + 1) or first_write(nm, b, n),
                            upvalue = outer, shadowed = seen[nm] or false,
                            scope = { type = n:type(), line = srow + 1 } }
                    end
                    seen[nm] = true
                elseif not seen[nm] then later[nm] = (b.row or srow) + 1 end
            end
            -- (past the line's innermost FUNCTION — a scope binding parameters — every binder is an upvalue)
            if entry.kind == 'param' then outer = true end
        end
        n = tsutil.parent(n)
    end
    local notes = {}
    local lt = {}
    for nm, ln in pairs(later) do if not seen[nm] then lt[#lt + 1] = ('%s (line %d)'):format(nm, ln) end end
    table.sort(lt)
    if #lt > 0 then
        notes[#notes + 1] = { kind = 'redeclared-later', premise = 'scope-model',
            why = ('%d name(s) have their binder in an enclosing scope declared only AFTER this line, so they are not listed: %s. The scope model keeps ONE binder per name per scope (the last declaration): if a name was also declared there EARLIER, that earlier one is live here and missing — read the scope above this line for it'):format(#lt, table.concat(lt, ', ', 1, math.min(#lt, 12))),
            evidence = { names = lt } }
    end
    return rows, notes
end

local function v_scope_at(store, args)
    local file, why, hits = resolve_file(store, args.file)
    if not file then return unknown_file(store, args.file, why, hits, 'file') end
    local line = math.floor(tonumber(args.line) or 0)
    local subject = { kind = 'position', file = file, line = line }
    local rows, notes = M.scope_at(store, file, line)
    if not rows then
        return { subject = subject, result = {}, absence = 'frontier', absence_why = { premise = notes,
            why = notes == 'no-scope-model' and 'this file\'s language declares no scope model (spec.lexical_scopes): its locals cannot be listed'
                or notes == 'out-of-range' and ('line %d is outside the file'):format(line)
                or ('the file could not be read as its language (%s)'):format(tostring(notes)),
            evidence = { file = file } } }
    end
    notes[#notes + 1] = { kind = 'in-scope-not-liveness', premise = 'altitude',
        why = 'the binders VISIBLE at the line, by the language\'s scope model — the names debug.getlocal / an upvalue reach there; whether each still holds a value is a dataflow question this does not answer',
        evidence = { rows = #rows } }
    if #rows >= M.SCOPE_CAP then
        notes[#notes + 1] = { kind = 'clipped', premise = 'limit', why = ('the first %d binders, nearest scope first'):format(M.SCOPE_CAP), evidence = { limit = M.SCOPE_CAP } }
    end
    if #rows == 0 then
        return { subject = subject, result = {}, absence = 'absent', absence_why = { premise = 'no-binder',
            why = 'no local, parameter or file-level local is in scope at this line', evidence = { file = file, line = line } }, notes = notes }
    end
    return { subject = subject, result = rows, notes = notes }
end

local function v_node_at(store, args)
    local file, why, hits = resolve_file(store, args.file)
    if not file then return unknown_file(store, args.file, why, hits, 'file') end
    local line = math.floor(tonumber(args.line) or 0)
    local subject = { kind = 'position', file = file, line = line }
    local mod = module_of(store, file)
    if mod and mod.unparsed then
        return { subject = subject, result = {}, absence = 'frontier', absence_why = {
            premise = 'unparsed',
            why = 'this file never parsed — it was landed by text search, so no definition in it was analysed and nothing can be addressed by position',
            evidence = { file = file } } }
    end
    -- THE CONTAINMENT CHAIN, innermost first, over the DEFINITIONS axis — which
    -- excludes the module node (see module_of). That exclusion is what keeps this
    -- verb's empty answer reachable at all: a module spans the whole file, so
    -- including it would mean every in-range position matches and the `absent`
    -- branch below could never fire. An unreachable branch is a claim nobody can
    -- check (CART-0580), and tests/mcpserve_spec.lua fires this one on a comment.
    -- ⚠ THE CHAIN MOVED TO store.defs_at (CART-0976) AND THIS IS NOW ITS CALLER, NOT
    -- ITS OWNER. It lived here and nothing else could ask it, which is why `lint_run`
    -- rows carry a position and no node: the largest finding surface in the tool could
    -- address no planner. One owner, two callers — the same correction CART-0975 made
    -- for the node-to-parent direction.
    local defs = (store.by_file or {})[file] or {}
    local chain = store.defs_at(file, line)
    local out = {}
    for i, n in ipairs(chain) do
        out[i] = noderow(store, n.id, { start_line = atr.sl(n.range) + 1,
            end_line = atr.el(n.range) + 1, depth = i - 1 })
    end
    if #out > 0 then return { subject = subject, result = out } end
    return { subject = subject, result = {}, absence = 'absent', absence_why = {
        premise = 'no-definition-covers-the-line',
        why = ('%s parsed and %d definition(s) were extracted from it, none of which spans line %d — the line is outside every definition (a comment, an import, a blank or a top-level statement)')
            :format(file, #defs, line),
        evidence = { file = file, defs_in_file = #defs } } }
end

-- ── verbs: edges_callers / edges_callees ────────────────────────────────────

--- THE STALE-REF REFUSAL (CART-0145). refs.resolve already decides — and it
--- decides in three directions, which is why this is not a boolean:
---   nil + 'missing'      the definition is GONE from that file
---   nil + 'ambiguous: N' several same-named siblings and the witness could not
---                        tell them apart — a wrong pick here is silent damage
---   id  + a note         it resolved, WITH a caveat ('witness drifted (body
---                        changed)', "renamed? now 'x'", 'by ordinal') — an
---                        answer, not a refusal, so it rides as a note
--- Only the first two refuse, and the refusal carries refs.lua's `why` VERBATIM
--- in its own field rather than only inside prose, because a caller that must
--- branch on missing-vs-ambiguous should not have to parse a sentence.
--- ★ ONE TAIL RULE (CART-0718): `name` ends with `query` after a `.` or `:` (`M.foo`, `M:foo`, `T::foo` ~ `foo`),
--- case-insensitive — node_find's own match, shared so the two surfaces cannot disagree about whether a tail is a name.
--- (the rule lives in refs.lua since CART-1989: store.resolve_caller_ref and the tactic ref params use it too)
M.tail_match = require('cartograph.refs').tail_match

local function stale_ref(ref, why, remedy, candidates)
    local ambiguous = why:sub(1, 9) == 'ambiguous'
    return refuse('stale-ref',
        ('the ref %s::%s (%s) does not resolve against this graph: %s')
            :format(tostring(ref.file), tostring(ref.name), tostring(ref.kind), why),
        remedy or (ambiguous
            and 'several definitions in that file share the name and the witness could not separate them — pass `node` with an id from node_find, or add the `ordinal` field the ref carries when it is minted'
            or 'the definition is gone from that file, or moved to another one — call node_find with the name to see where it is now, and take a fresh `ref` from the row'),
        { why = why, candidates = candidates })
end

local function ref_rows(store, ids)
    local rows = {}
    for i = 1, math.min(#ids, 10) do
        local n = store.node(ids[i])
        rows[i] = { kind = 'argument', role = 'value', name = 'ref', value = store.ref_of(ids[i]),
            why = n and ('%s in %s'):format(tostring(n.name), tostring(n.file)) or nil }
    end
    return rows
end

--- ★★ A REF THAT MISSES ITS EXACT NAME IS NOT YET A MISSING DEFINITION (CART-0718). node_find tail-matches (`foo` finds
--- `M::foo`) and hands that bare name back as a valid handle; refs.resolve matched only the EXACT name and answered
--- `missing`, whose remedy asserted the definition "is gone or moved" — a claim about the world the graph could see was
--- false. On an exact miss, the same tail rule runs in the ref's file and kind:
---   one tail match  -> RESOLVED, with a caveat naming the qualified name (read verbs note it, `ref-tail-match`; write
---                      verbs refuse a caveated ref as they always have — `ref-caveat` — now handing the qualified ref)
---   several         -> refused as AMBIGUOUS, the candidates' refs named — never "missing"
---   none in the file -> the whole graph is asked (exact or tail, same kind): the remedy names where they are, or — only
---                      when nothing anywhere matches — says the definition is gone, a claim it has now CHECKED
--- Returns id, caveat, tail (true when the caveat is a tail match) | nil, refusal.
local function resolve_ref_honest(store, ref)
    -- (the decision is store.resolve_caller_ref, shared with the tactic ref params — CART-1989; this wraps it as a refusal)
    local id, why, more = store.resolve_caller_ref(ref)
    if id then return id, why, more end
    if why:sub(1, 14) == 'ambiguous-tail' then
        return nil, stale_ref(ref, why,
            'the name is UNDERQUALIFIED, not gone: several definitions in that file end with it — pass one of the candidate refs (each is the qualified name node_find reports)',
            ref_rows(store, more))
    end
    if why ~= 'missing' then return nil, stale_ref(ref, why) end
    if #more > 0 then
        return nil, stale_ref(ref, 'missing',
            ('no %s named %q (exactly or as a tail) is in %s any more, and %d with that name is in another file — if it moved, the candidate refs say where'):format(
                tostring(ref.kind), tostring(ref.name), tostring(ref.file), #more),
            ref_rows(store, more))
    end
    return nil, stale_ref(ref, 'missing',
        ('no %s named %q — exactly or as a tail — is anywhere in this graph: it was deleted or renamed. node_find with a fragment of the name finds a rename'):format(
            tostring(ref.kind), tostring(ref.name)))
end

--- the node an edges_* / why call is about: an explicit `node` id, a durable
--- `ref`, or the innermost function at file:line (agentq's addressing, kept
--- identical). Returns (node, refusal, note) — the note is the ref caveat.
local function subject_node(store, args)
    if args.ref ~= nil and args.ref ~= NUL then
        local id, why, tail = resolve_ref_honest(store, args.ref)
        if not id then return nil, why end
        local n = store.node(id)
        if not n then return nil, stale_ref(args.ref, 'missing') end
        local note
        if tail then
            -- (CART-0718: node_find's own tail rule; the qualified name and a fresh ref ride along)
            note = { kind = 'ref-tail-match', premise = 'ref-resolution',
                why = ('%s — answered about %s, the one definition in that file the name is a tail of; pass its `ref` to address it exactly'):format(why, tostring(n.name)),
                evidence = { resolved_to = n.id, name = n.name, ref = args.ref, qualified_ref = store.ref_of(n.id) } }
        elseif why then
            note = { kind = 'ref-caveat', premise = 'ref-resolution',
                why = ('the ref resolved with a caveat — %s — so this answer is about the node it LANDED ON, not necessarily the one that was pinned'):format(why),
                evidence = { resolved_to = n.id, ref = args.ref } }
        end
        return n, nil, note
    end
    if args.node and args.node ~= '' then
        local n = store.node(args.node)
        if not n then
            return nil, refuse('unknown-node',
                ('no node with id %q is in this graph'):format(args.node),
                'pass an `id` from a node_find / node_at row of THIS graph generation, the durable `ref` from the same row, or address by file+line instead')
        end
        return n
    end
    if not (args.file and args.line) then
        return nil, refuse('no-address',
            'neither `node`, `ref` nor `file`+`line` was given, so there is nothing to answer about',
            'pass `node` (an id from node_find/node_at), `ref` (the durable handle from the same row) or `file` and `line`')
    end
    local file, why, hits = resolve_file(store, args.file)
    if not file then return nil, unknown_file(store, args.file, why, hits, 'file') end
    local optapply = require 'cartograph.optapply'
    local id = optapply.at(store, file, math.floor(tonumber(args.line) or 0))
    if not id then
        return nil, refuse('no-subject',
            ('no function or method encloses %s:%s'):format(file, tostring(args.line)),
            'point at a line inside a function body; node_at reports what a position actually names')
    end
    return store.node(id)
end

-- ── verb: node_text (CART-1913) — a definition's SOURCE, whole lines of its span ─────────────────────────────────
-- FLOW-0038 found gfilter's definition and callers through verbs, then read WHAT it does with sed on the snapshot: no
-- verb returned a body. The span is the graph's (extraction time) and the bytes are the file's NOW, so a file changed
-- since the graph read it REFUSES (`stale-file`) rather than slicing new text by an old range. A caller holding a
-- 5,700-line function asks a window (`from` / `to`, inside the span — never clamped); an unwindowed answer is clipped
-- at TEXT_LINES lines or TEXT_BYTES bytes, the note naming where to continue.
-- ★ BY COLUMN TOO (CART-2313): in a minified file every definition shares one line, so whole lines answered the line's
-- first 64 KiB, which need not hold the definition. A window line longer than TEXT_BYTES is cut to the span's own
-- columns on it (its first line from the span's start, its last to the span's end); `from_col` (a CHARACTER column of
-- line `from`, the agent's unit) starts the text inside a line; a cut inside a line names `next_col` to continue from.
M.TEXT_LINES, M.TEXT_BYTES = 400, 65536
local function v_node_text(store, args)
    local n, bad, refnote = subject_node(store, args)
    if not n then return bad end
    local subject = noderow(store, n.id)
    local notes = { refnote }
    if not (n.file and n.range) then
        return { subject = subject, result = {}, absence = 'frontier', absence_why = { premise = 'no-span',
            why = 'this node has no file span in the graph (a synthesized or fileless node), so it has no source text to return',
            evidence = { node = n.id } }, notes = notes }
    end
    local sl, el = atr.sl(n.range) + 1, atr.el(n.range) + 1
    local function win(name, dflt)
        local v = args[name]
        if v == nil or v == NUL then return dflt end
        return math.floor(tonumber(v))
    end
    local from, to = win('from', sl), win('to', el)
    if from < sl or from > el or to < from or to > el then
        return nil, ('node_text: the window %d..%d is not inside %s\'s span %d..%d (from <= to, both inside the span; omit either for the span\'s edge)')
            :format(from, to, tostring(n.name), sl, el)
    end
    if store.stale(n.file) then
        return refuse('stale-file',
            ('%s changed on disk since this graph read it, so its span (%d..%d) would cut the NEW text at the OLD lines — the text returned would not be the definition the graph describes'):format(n.file, sl, el),
            'restart the host on the root (a fresh read of the graph), then ask again')
    end
    local lines = store.content({ file = n.file })
    if not lines then
        return { subject = subject, result = {}, absence = 'frontier', absence_why = { premise = 'unreadable',
            why = ('%s could not be read now, so its text cannot be returned'):format(n.file),
            evidence = { file = n.file } }, notes = notes }
    end
    if store.stale(n.file) == nil then
        notes[#notes + 1] = { kind = 'unstamped', premise = 'stamps',
            why = 'this graph keeps no stamp for the file, so whether it changed since it was read is not known: the text is the file as it is now',
            evidence = { file = n.file } }
    end
    local P = require 'cartograph.pos'
    local sc, ec = atr.sc(n.range), atr.ec(n.range) -- (bytes, 0-based, the end exclusive)
    local function acol(l1, b0) -- a byte boundary of line l1 as the agent's 1-based CHARACTER column
        local q = P.to(P.new(l1 - 1, b0, 'GRAPH'), 'AGENT', lines[l1] or '')
        return q and q.col or NUL
    end
    local a0 = 0 -- where the text starts on line `from` (a byte)
    if args.from_col ~= nil and args.from_col ~= NUL then
        local fc = math.floor(tonumber(args.from_col))
        local g, why = P.to(P.new(from, fc, 'AGENT'), 'GRAPH', lines[from] or '')
        if not g or g.col >= #(lines[from] or '') or (from == sl and g.col < sc) or (from == el and g.col >= ec) then
            return nil, ('node_text: from_col %d is not a column of line %d inside %s\'s span (%s; the span starts at column %s of line %d and ends at column %s of line %d)')
                :format(fc, from, tostring(n.name), tostring(why or 'outside the span'), tostring(acol(sl, sc)), sl, tostring(acol(el, ec) ~= NUL and acol(el, ec) - 1 or NUL), el)
        end
        a0 = g.col
    end
    local out, bytes, stop, cut, first_a, last_b, last_len = {}, 0, to, false, 0, nil, nil
    for i = from, to do
        local t = lines[i] or ''
        if i - from >= M.TEXT_LINES then stop = i - 1; break end
        local a, b = (i == from) and a0 or 0, #t
        if #t > M.TEXT_BYTES then -- (a long line: the span's own columns on it)
            if i == sl and a < sc then a = sc end
            if i == el then b = ec end
        end
        local piece = t:sub(a + 1, b)
        if bytes + #piece > M.TEXT_BYTES then
            if #out > 0 then stop = i - 1; break end
            -- (the window's FIRST piece alone is past the cap: cut it at a character boundary, back to the start of the
            -- character holding the byte after the cap, so the cut never splits one; the caller continues at that column)
            local k = M.TEXT_BYTES
            k = k + vim.str_utf_start(piece, k + 1)
            out[1], stop, cut, first_a, last_b, last_len = piece:sub(1, k), i, a + k, a, a + k, #t
            break
        end
        if i == from then first_a = a end
        out[#out + 1] = piece
        bytes = bytes + #piece + 1
        last_b, last_len = b, #t
    end
    if stop < to or cut then
        local next_col = cut and acol(stop, cut) or NUL
        notes[#notes + 1] = { kind = 'clipped', premise = 'limit',
            why = cut and ('line %d is longer than %d bytes: the text ends inside it; ask again with from = %d, from_col = %s'):format(stop, M.TEXT_BYTES, stop, tostring(next_col))
                or ('lines %d..%d of the window %d..%d (cap: %d lines or %d bytes); ask again with from = %d'):format(from, stop, from, to, M.TEXT_LINES, M.TEXT_BYTES, stop + 1),
            evidence = { limit_lines = M.TEXT_LINES, limit_bytes = M.TEXT_BYTES, window_end = to,
                next_from = cut and stop or stop + 1, next_col = next_col, line_cut = cut and true or false } }
    end
    -- (`from_col` / `to_col`: where the text starts on line `from` and its last character on line `to`, in characters —
    -- null where it starts or ends at the line's edge, as whole lines do)
    local row = noderow(store, n.id, { start_line = sl, end_line = el, from = from, to = stop,
        start_col = acol(sl, sc), end_col = (acol(el, ec) ~= NUL) and acol(el, ec) - 1 or NUL,
        from_col = first_a > 0 and acol(from, first_a) or NUL,
        to_col = (last_b and last_b < last_len) and ((acol(stop, last_b) ~= NUL) and acol(stop, last_b) - 1 or NUL) or NUL,
        text = table.concat(out, '\n') })
    return { subject = subject, result = { row }, notes = notes }
end

-- ── verb: template_counts (CART-2054) — how often a code SHAPE occurs, grouped by what one of its holes binds ───────
-- flowpath FLOW-0190 counted `type(x) == '<literal>'` guards by literal with grep (961 table, 1 thread): the template
-- query existed as the toolbelt's template-sites, but a read-only host refuses it (its compiled matcher runs generated
-- Lua, CART-1915) and it lists sites, never groups them. This is the same query (cartograph.templatequery) with the
-- algebra's own matcher — nothing executes — grouped by the `by` hole's VALUE: a string literal by its content (any
-- quote style is one row, each spelling counted), a number by its text, anything else by its printed text. Several
-- `examples` (`type(x) == t`, `type(x) ~= t`) answer as one table, each row split per example.
M.TEMPLATE_ROWS, M.TEMPLATE_SAMPLES = 50, 3
local function v_template_counts(store, args)
    local Q = require 'cartograph.templatequery'
    local examples, holes = args.examples, args.holes
    if #examples == 0 then return nil, 'template_counts: `examples` is empty — give at least one expression as code' end
    local isHole = {}
    for _, h in ipairs(holes) do isHole[h] = true end
    if not isHole[args.by] then
        return nil, ('template_counts: `by` = %q is not one of the holes (%s)'):format(tostring(args.by), table.concat(holes, ', '))
    end
    local Ts = {}
    for i, ex in ipairs(examples) do
        local T, why = Q.template(ex, holes)
        if not T then return nil, 'template_counts: ' .. why end
        Ts[i] = T
    end
    local files = (args.files ~= nil and args.files ~= NUL) and args.files or nil
    local rows, by_value, per_example, total, escaped = {}, {}, {}, 0, 0
    local read, ruled = 0, 0
    for i, T in ipairs(Ts) do
        per_example[i] = 0
        local r = Q.each_site(store, T, files, { trivia = args.trivia == true, on_site = function (rel, line, values)
            local value, kind, spelling = Q.value_of(values[args.by])
            local key = kind:gsub('%-escaped$', '') .. '\0' .. value
            local row = by_value[key]
            if not row then
                row = { value = value, kind = kind:gsub('%-escaped$', ''), n = 0, by_example = {}, spellings = {}, sites = {} }
                for j, e in ipairs(examples) do row.by_example[j] = { example = e, n = 0 } end
                by_value[key] = row; rows[#rows + 1] = row
                if kind == 'string-escaped' then row.escaped = true; escaped = escaped + 1 end
            end
            row.n = row.n + 1
            row.by_example[i].n = row.by_example[i].n + 1
            row.spellings[spelling] = (row.spellings[spelling] or 0) + 1
            if #row.sites < M.TEMPLATE_SAMPLES then row.sites[#row.sites + 1] = { file = rel, line = nn(line) } end
            per_example[i] = per_example[i] + 1
            total = total + 1
        end })
        -- (every example reads the same files; the counts of the LAST pass are the scope's)
        read, ruled = r.files, r.prefiltered
    end
    local subject = { kind = 'template', examples = examples, holes = holes, by = args.by }
    local notes = { { kind = 'lua-only', premise = 'altitude',
        why = 'the examples are read as Lua and matched over the graph\'s .lua files (exactly, up to the example\'s own spacing unless trivia = true); other languages are not searched',
        evidence = { files_read = read, ruled_out_by_text = ruled } } }
    local tot = {}
    for i, e in ipairs(examples) do tot[i] = { example = e, n = per_example[i] } end
    notes[#notes + 1] = { kind = 'totals', premise = 'observation', why = ('%d site(s) over %d value(s)'):format(total, #rows),
        evidence = { sites = total, values = #rows, by_example = tot } }
    if escaped > 0 then
        notes[#notes + 1] = { kind = 'escaped-literal', premise = 'altitude',
            why = ('%d value(s) are string literals holding a backslash: grouped as written, not decoded (decoding would run them), so the same string spelled with and without an escape is two rows'):format(escaped),
            evidence = { values = escaped } }
    end
    if total == 0 then
        if read == 0 and ruled == 0 then
            return { subject = subject, result = {}, absence = 'frontier', absence_why = { premise = 'no-lua-file',
                why = 'no Lua file of the graph (or of `files`) could be read, so nothing was searched', evidence = { files = files or NUL } }, notes = notes }
        end
        return { subject = subject, result = {}, absence = 'absent', absence_why = { premise = 'template-occurs-nowhere',
            why = ('no site of %s in %d Lua file(s) read (%d more ruled out by text: they lack a fixed token of the template)'):format(table.concat(examples, ' / '), read, ruled),
            evidence = { files_read = read, ruled_out_by_text = ruled } }, notes = notes }
    end
    table.sort(rows, function (a, b) if a.n ~= b.n then return a.n > b.n end if a.kind ~= b.kind then return a.kind < b.kind end return a.value < b.value end)
    local limit = math.floor(tonumber(args.limit ~= NUL and args.limit or nil) or M.TEMPLATE_ROWS)
    if #rows > limit then
        notes[#notes + 1] = { kind = 'clipped', premise = 'limit', why = ('the %d most frequent of %d values'):format(limit, #rows),
            evidence = { limit = limit, values = #rows } }
        for i = #rows, limit + 1, -1 do rows[i] = nil end
    end
    return { subject = subject, result = rows, notes = notes }
end

--- BLOCKERS RELEVANT TO "COULD A CALLER BE HIDDEN". lint.alibi computes the
--- premises of deadness; only some of them bear on THIS question, and mixing the
--- rest in would answer a question the caller did not ask. In:
---   unparsed / name-occurs-again / unreadable  nothing (or not everything) in
---     this file was analysed, so a call site may exist unseen
---   refusal-shadow  a call site SPELLED this name and a rule declined to bind it
---   escapes  the name reaches a value position, so a dispatch table can call it
--- Out: `visibility-undeclared` and `not-a-function` are about whether DELETION
--- is licensed, not about whether a caller was missed — they ride as notes.
local CALLER_BLOCKERS = { unparsed = true, ['refusal-shadow'] = true, escapes = true,
    ['name-occurs-again'] = true, unreadable = true,
    -- (a definition another file can name: the name in another file, or no index to look — CART-0673)
    ['name-occurs-elsewhere'] = true, ['mention-index-absent'] = true }

--- WHY A CALLER LIST IS EMPTY, as a named classifier rather than an inline
--- branch — because `cone` asks the SAME question. A cone over `usedby` is empty
--- exactly when the first hop is empty, so the premise that hides a caller of
--- the anchor is the premise that hides the whole cone: delegating is not code
--- reuse, it is the same fact. Returns (absence, absence_why, notes).
---
--- The classifier itself is the SHIPPED one. lint.alibi's blockers are the
--- measured premise set (CART-0143), and its reporting precedence — most
--- SPECIFIC first, not provably_dead's premise order — is why `refused` is
--- reportable at all.
-- ★ ONE GRAPH, ONE ALIBI CONTEXT (CART-1966). lint.alibi(store) builds whole-graph maps — every refused call's site
-- list (refusal_sites), the contract index over every node, the occurrence maps — and returns a per-node closure. Built
-- per QUERY it was 90% of edges_callers: 20 ms a query on the self tree, ~140 ms on ES server (71k functions), so a
-- sweep over every function took hours. Memoized ON THE STORE per generation and data table, as edge_provs is (CART-0823)
local function per_gen(store, key, build)
    local data, gen = store.data or {}, store.generation or 0
    local c = store[key]
    if not (c and c.gen == gen and c.data == data) then
        c = { gen = gen, data = data, v = build(store, data) }
        store[key] = c
    end
    return c.v
end

--- WHERE AN ESCAPED FUNCTION IS STORED (CART-2345): the evidence of the `escapes` premise — each table literal of its
--- file that holds it, the key, the sites that index that table and the sites its whole value leaves by. It had said
--- "it can reach a dispatch table" and not which. nil (no evidence, as before) where no literal holds it.
local ESCAPE_TABLES, ESCAPE_SITES = 8, 8
local function escape_evidence(store, n)
    local DG = require 'cartograph.dispatchgaps'
    local hs = DG.holders(store.data, n, per_gen(store, '_gap_ctx', function (_, data) return DG.context(data) end))
    if not hs or #hs == 0 then return nil end
    local function sites(l)
        local out = {}
        for i = 1, math.min(#l, ESCAPE_SITES) do out[i] = { file = l[i].file, line = l[i].line + 1 } end
        return out
    end
    local tables = {}
    for i = 1, math.min(#hs, ESCAPE_TABLES) do
        local h = hs[i]
        tables[i] = { owner = h.owner, table = nn(h.table), key = h.key, file = n.file, line = h.line + 1,
            reads = sites(h.reads), n_reads = #h.reads, leaves = sites(h.leaves), n_leaves = #h.leaves }
    end
    return { n = #hs, tables = tables }
end

local function callers_empty(store, n)
    local verdict = per_gen(store, '_alibi_ctx', function (st) return require('cartograph.lint').alibi(st) end)(n)
    local notes, decided = {}, nil
    for _, b in ipairs(verdict.blockers) do
        if b.kind == 'escapes' and b.evidence == nil then b.evidence = escape_evidence(store, n) end
    end
    for _, b in ipairs(verdict.blockers) do
        if CALLER_BLOCKERS[b.kind] and not decided then
            decided = b
        else
            notes[#notes + 1] = { kind = decided and 'also-blocked' or 'not-about-callers',
                premise = b.kind, absence = b.absence, why = b.why, evidence = nn(b.evidence) }
        end
    end
    -- NO CALLERS IS NOT DEAD. An agent that asked for callers and got an empty
    -- list must not read it as a deletion licence: say what else keeps it alive.
    for _, a in ipairs(verdict.alibis) do
        if a.kind ~= 'callers' then
            notes[#notes + 1] = { kind = 'alive-otherwise', alibi = a.kind, tier = a.tier,
                why = a.why }
        end
    end
    if decided then
        return decided.absence,
            { premise = decided.kind, why = decided.why, evidence = nn(decided.evidence) },
            notes
    end
    return 'absent', {
        premise = 'no-ref-edge',
        -- ⚠ THIS CLAUSE LIST IS A CLAIM ABOUT WHAT WAS CHECKED, so it is written
        -- to be falsifiable rather than reassuring. The last clause was the one
        -- that was false (CART-0670): a refused call COULD be it, because the
        -- refusal record kept 8 of its candidates and the premise read only the
        -- 8. It now covers the elided tail, and SAYS it does — a reader who
        -- doubts this verdict knows exactly which of five things to go and test.
        -- (the occurrence clause names its SCOPE: it read the defining file, and every other file only where another
        -- file can name the definition — CART-0673: "only at its own definition" had been read repo-wide)
        why = n.exported == false
            and 'no ref edge in this graph targets this node, and every premise that could hide one held: the file parsed, the name occurs in its file only at its own definition (no other file can name it: it is file-local), it never reaches a value position, no refused call lists it among its candidates, and no refused call spelling this name kept fewer candidates than it saw'
            or 'no ref edge in this graph targets this node, and every premise that could hide one held: the file parsed, the name occurs only at its own definition in its file and in no other file, it never reaches a value position, no refused call lists it among its candidates, and no refused call spelling this name kept fewer candidates than it saw',
        evidence = NUL }, notes
end

--- the call sites made FROM a function, by OUTCOME — the evidence for both
--- halves of a callee answer, and the input to callees_empty.
--- ★ AND ONE OUTCOME THE ADJACENCY CANNOT SHOW, found driving the cone. A REF
--- EDGE FROM A NODE TO ITSELF IS DELIBERATELY LEFT OUT of store.uses/usedby
--- (store.lua's idx_edge: "self edges (recursion) carry occurrences only: they
--- must not inflate usedby/uses"), which is right for the dead-function lint and
--- for heat — recursion does not keep a function alive. But it means
--- band:callees() returns nothing for a purely self-recursive function, and the
--- honest classifier below would then report `no-call-sites`, whose stated
--- premise is "the extractor recorded no call at all inside this function body".
--- THAT IS FALSE: the call record exists, with `to` pointing at the function
--- itself. So self calls are counted here and reported as their own premise.
local function callee_sites(band, id)
    local refused, external, unresolved, self_calls = {}, {}, 0, 0
    for _, c in ipairs(band:sites(id)) do
        if c.to == id then self_calls = self_calls + 1
        elseif c.refused then
            refused[#refused + 1] = { file = c.file, line = (c.line or 0) + 1,
                callee = c.callee, rule = c.refused.rule,
                -- `n` is what the refusal SAW, `cands` is what it KEPT (capped at
                -- 8). Both, always — CART-0682: the absence machinery read the
                -- kept count and this verb read the true one, so one refusal had
                -- two published widths and nothing said which was which.
                candidates = c.refused.n or (c.refused.cands and #c.refused.cands) or 0,
                candidates_kept = c.refused.cands and #c.refused.cands or nil,
                truncated = tsutil.truncated(c.refused) or nil }
        elseif c.ext then
            external[#external + 1] = { file = c.file, line = (c.line or 0) + 1,
                callee = c.callee, why = c.ext.why }
        elseif not c.to then unresolved = unresolved + 1 end
    end
    local notes = {}
    if self_calls > 0 then
        notes[#notes + 1] = { kind = 'self-calls', premise = 'recursion',
            why = ('%d call site(s) in this function call the function ITSELF. A self ref edge is deliberately excluded from the reachability adjacency (it must not make a function look alive), so recursion never appears as a row here — it is reported only as this note'):format(self_calls),
            evidence = { self_calls = self_calls } }
    end
    if #refused > 0 then
        notes[#notes + 1] = { kind = 'refused-sites', premise = 'refusal',
            why = ('%d call site(s) in this function were REFUSED — a rule declined to pick between candidates, so those callees are missing from this list'):format(#refused),
            evidence = { sites = refused } }
    end
    if #external > 0 then
        notes[#notes + 1] = { kind = 'external-sites', premise = 'boundary',
            why = ('%d call site(s) resolve OUTSIDE this graph — the callee exists, it just has no node here'):format(#external),
            evidence = { sites = external } }
    end
    return refused, external, unresolved, notes, self_calls
end

--- WHY A CALLEE LIST IS EMPTY. The site list decides, and it decides
--- SPECIFIC-FIRST. Returns (absence, absence_why); `cone` over `uses` delegates
--- here for the same reason it delegates to callers_empty.
local function callees_empty(n, refused, external, unresolved, self_calls)
    if n.unparsed then
        return 'frontier', { premise = 'unparsed',
            why = 'the source never parsed — it was landed by text search, so no call in this function was analysed',
            evidence = NUL }
    end
    if #refused > 0 then
        return 'refused', { premise = 'all-sites-refused',
            why = ('this function makes %d call(s), and every one was REFUSED — a rule declined to pick between candidates, so the callees are unknown, NOT absent'):format(#refused),
            evidence = { sites = refused } }
    end
    if #external > 0 or unresolved > 0 then
        return 'frontier', { premise = 'calls-leave-the-graph',
            why = ('this function makes %d call(s) that resolve outside this graph and %d the resolver never bound — something IS called here, it just has no node to point at')
                :format(#external, unresolved),
            evidence = { external = #external, unresolved = unresolved } }
    end
    if (self_calls or 0) > 0 then
        return 'absent', { premise = 'only-calls-itself',
            why = ('every one of this function\'s %d call site(s) calls the function ITSELF. The call was recorded and it resolved — there is simply no row to show, because a self edge is excluded from the reachability adjacency by design. This is NOT "it calls nothing".'):format(self_calls),
            evidence = { self_calls = self_calls } }
    end
    return 'absent', { premise = 'no-call-sites',
        why = 'the extractor recorded no call at all inside this function body, and the file parsed — it calls nothing',
        evidence = NUL }
end

--- ★ WHICH RESOLVER LANDED AN EDGE (CART-0683): the `prov` of the call records behind a ref edge — `base` (the
--- exact / name-match lookup, no type used), `recv` (an exact match on a key qualify_call keyed from the receiver's
--- inferred type, CART-0695), `super`, `typed_receiver`, `alias` … (treesitter.lua RESOLVE_PASSES' names). The tier
--- stays the headline; prov is the MECHANISM behind it, an observation about which resolver ran, not a strength claim.
--- `inferred` covered both "matched by name" and "matched by name BECAUSE THE SUPER CHAIN WAS UNAVAILABLE" — a working
--- analyzer and a bug — and the generic-supertype defect (31% of extends, 38% of implements) was invisible in every
--- edges_callers answer until prov=super against refused=ambiguous named it. A row's edge may merge several call
--- sites, so prov is the SORTED SET of their provenances; `population:<rule>` for a post-pass's hedged edge over a
--- dynamic call (erldispatch, dispatchtab); `not-a-call` when neither lies behind the edge (a mention). Memoized ON THE STORE OBJECT per generation and data table — never a module-level cache (CART-0823)
local function edge_provs(store, from, to)
    local data, gen = store.data or {}, store.generation or 0
    local c = store._edge_prov
    if not (c and c.gen == gen and c.data == data) then
        local idx = {}
        local cv = require('cartograph.callview').of(data)
        for i = 1, cv.n do
            local t, f = cv.get(i, 'to'), cv.get(i, 'fn')
            if t and f then
                local k = f .. '\31' .. t
                local set = idx[k]; if not set then set = {}; idx[k] = set end
                set[cv.get(i, 'prov') or 'unstamped'] = true
            end
        end
        -- a POPULATION edge a post-pass minted over a dynamic call (erldispatch's behaviour implementers, dispatchtab's
        -- table arms — CART-0470): no call record lands it, and it is not a mere mention either: `population:<rule>`
        for _, e in ipairs(data.edges or {}) do
            if e.kind == 'ref' and type(e.pop) == 'table' and e.pop.rule and e.from and e.to then
                local k = e.from .. '\31' .. e.to
                local set = idx[k]; if not set then set = {}; idx[k] = set end
                -- (`:open` when the population is a lower bound — dispatchtab's open table)
                set['population:' .. tostring(e.pop.rule) .. (e.pop.closed == false and ':open' or '')] = true
            end
        end
        c = { gen = gen, data = data, idx = idx }
        store._edge_prov = c
    end
    local set = c.idx[from .. '\31' .. to]
    if not set then return { 'not-a-call' } end
    local l = {}
    for p in pairs(set) do l[#l + 1] = p end
    table.sort(l)
    return l
end

-- ★ A FUNCTION PASSED BY VALUE TO A BUILTIN THAT CALLS IT (CART-2259). `pcall(agent.answer, store, …)` calls
-- agent.answer, but no call record names it there and no ref edge lands on it: the extractor makes a reference edge
-- for a BARE name (`pcall(answer, …)`, which is why the callees side already lists that hand-off as `not-a-call`) and
-- nothing for a module FIELD read as a value. The agent question set (CART-1881 row 1) caught edges_callers answering
-- whole while missing two such callers. The builtins that call an argument are the effect registry's `calls = { i }`
-- (effects.SIGS: pcall, xpcall, coroutine.wrap, table.sort's comparator …), consulted as effects.call_effects does:
-- only for a call that resolved to no def (a local `pcall` is not the builtin). A `field` argument names the subject
-- only where that is DECIDED from the facts the resolver itself uses, and the subject is the definition
-- resolve_module_alias would fit for that member in its file (fit_in_file: the UNIQUE qualified def whose last segment
-- is the member, `M.f ~ f`, and only when there is none the unique bare-named one):
--   * in the subject's own file: spelled exactly as the definition (`M.f`), from a file-level root;
--   * in another file: `alias.member` whose root binder is the local an import edge bound: the import's binder key
--     (`module@0:7`, `local@399:401`) names the argument's binder row (CART-2157 / CART-2163), and every import of
--     that local at that row names the subject's file.
-- Anything else that spells the subject's name is UNDECIDED: disclosed as a frontier note, never a row.
-- Memoized ON THE STORE per generation and data table (CART-0823).
local function passed_index(store)
    local data, gen = store.data or {}, store.generation or 0
    local c = store._passed_idx
    if c and c.gen == gen and c.data == data then return c end
    local callrec, argv, effects = require 'cartograph.callrec', require 'cartograph.argv', require 'cartograph.effects'
    local idx = {}
    for _, call in callrec.each(data) do
        local na = argv.n(call)
        if na > 0 and not callrec.to(call) then
            local file = callrec.file(call)
            local lang = file and (file:match('%.lua$') and 'lua' or file:match('%.php$') and 'php') or nil
            local bname = callrec.full(call) or callrec.callee(call)
            local sig = lang and bname and effects.sig_of(lang, bname, callrec.method(call)) or nil
            if sig and sig.calls then
                for _, pos in ipairs(sig.calls) do
                    local a = pos <= na and argv.at(call, pos) or nil
                    local key = a and a.k == 'field' and type(a.name) == 'string' and a.name:match('([%w_]+)$')
                    if key then
                        local l = idx[key]; if not l then l = {}; idx[key] = l end
                        l[#l + 1] = { file = file, fn = callrec.fn(call), name = a.name, bd = a.bd, via = bname,
                            line = callrec.line(call) }
                    end
                end
            end
        end
    end
    -- file -> bound local -> binder row -> module file (false: two imports bind it to different files)
    local binds = {}
    for _, e in ipairs(data.edges or {}) do
        local row = e.kind == 'import' and e.bind and e.from and e.to and type(e.bk) == 'string'
            and tonumber(e.bk:match(':(%d+)$'))
        if row then
            local f = binds[e.from]; if not f then f = {}; binds[e.from] = f end
            local b = f[e.bind]; if not b then b = {}; f[e.bind] = b end
            if b[row] == nil then b[row] = e.to elseif b[row] ~= e.to then b[row] = false end
        end
    end
    c = { gen = gen, data = data, idx = idx, binds = binds }
    store._passed_idx = c
    return c
end

--- the call sites that hand subject `n` BY VALUE to a builtin that calls it -> decided (ordered list of
--- { from, sites = {entries} }), undecided (entries)
local function passed_callers(store, n)
    local member = (n.kind == 'function' or n.kind == 'method') and type(n.name) == 'string'
        and n.name:match('([%w_]+)$')
    local P = member and passed_index(store)
    local list = P and P.idx[member]
    if not list then return {}, {} end
    -- (fit_in_file's rule, over the subject's file: tail-indexed — qualified — defs first, bare ones only if none;
    -- the same exclusions the resolver's index makes: torn, override, decl, anon)
    local qual, bare = {}, {}
    -- (the subject's file's definitions, from a per-generation index: this had scanned every node per query, CART-1966)
    local byfile = per_gen(store, '_fns_by_file', function (_, data)
        local t = {}
        for _, m in ipairs(data.nodes or {}) do
            if m.file and (m.kind == 'function' or m.kind == 'method') then
                local l = t[m.file]; if not l then l = {}; t[m.file] = l end
                l[#l + 1] = m
            end
        end
        return t
    end)
    for _, m in ipairs(byfile[n.file] or {}) do
        if m.file == n.file and (m.kind == 'function' or m.kind == 'method') and type(m.name) == 'string'
            and not (m.torn or m.override or m.decl or m.anon) then
            if m.name == member then bare[#bare + 1] = m
            elseif m.name:match('([%w_]+)$') == member then qual[#qual + 1] = m end
        end
    end
    local fits = #qual > 0 and qual or bare
    local unique = #fits == 1 and fits[1].id == n.id
    local decided, undecided, at = {}, {}, {}
    for _, e in ipairs(list) do
        local ok, other = false, false
        -- (the argument root's binder row: bd >= 0 a file-level local's row, bd <= -3 an inner local's, -bd - 3)
        local brow = type(e.bd) == 'number' and (e.bd >= 0 and e.bd or e.bd <= -3 and -e.bd - 3) or nil
        if unique and brow then
            if e.file == n.file then
                ok = e.bd >= 0 and e.name == n.name
            else
                local recv, mem = e.name:match('^([%w_]+)%.([%w_]+)$')
                local b = recv and mem == member and P.binds[e.file] and P.binds[e.file][recv]
                local mod = b and b[brow]
                ok = mod == n.file
                -- (bound to ANOTHER module: decided, and not this definition: neither a row nor a doubt)
                other = type(mod) == 'string' and mod ~= n.file
            end
        end
        local from = ok and (e.fn or e.file)
        if from and store.node(from) then
            local g = at[from]
            if not g then g = { from = from, sites = {} }; at[from] = g; decided[#decided + 1] = g end
            g.sites[#g.sites + 1] = e
        elseif not other then
            undecided[#undecided + 1] = e
        end
    end
    return decided, undecided
end

local function passed_rows(sites, cap)
    local out = {}
    for i = 1, math.min(#sites, cap or 8) do
        local e = sites[i]
        out[i] = { file = e.file, line = e.line and e.line + 1 or NUL, name = e.name, via = e.via }
    end
    return out
end

--- THE DISPATCH READS THAT MAY REACH `n` AND NO ROW SHOWS (CART-2345): dispatchtab's gaps naming it, one note per
--- kind, each site with what is missing there and the step that would decide it. Never a row, and no premise: an
--- answer's absence stands on its own classifier.
local GAP_WHY = {
    ['unnamed-arm'] = '%d dispatch table arm(s) are spelled like this function and have no node in the table\'s file (an import, or several same-named definitions): the reads of those tables may call it, and none is a row',
    ['dispatch-alias-unfollowed'] = '%d call(s) go through a local that holds a table\'s arm on some paths and another value on others: each may call this function, an arm of that table, and none is a row',
    ['dispatch-root-untyped'] = '%d call(s) index a parameter, a call\'s result or a required module at which a table holding this function is seen to arrive: each may call it, and none is a row',
    ['registry-unkeyed'] = '%d call(s) append this function to a list whose reader was not followed: whatever runs the list may call it, and none is a row',
    ['loader-unfolded'] = '%d call(s) go through a file loaded by a path that does not fold, whose written end is this function\'s file or directory: each may call it, and none is a row',
    ['loader-layer-outside'] = '%d loader(s) that reach this function also read a directory outside the tree: the rows are a lower bound, and what those files hold is not in the graph',
}
local GAP_ORDER = { 'unnamed-arm', 'dispatch-alias-unfollowed', 'dispatch-root-untyped', 'registry-unkeyed', 'loader-unfolded', 'loader-layer-outside' }
local function gap_notes(store, n, notes)
    local idx = per_gen(store, '_gaps_by_fn', function (_, data)
        local t = {}
        for _, pass in ipairs({ 'dispatchtab', 'loadpath', 'dispatchload' }) do
            for _, g in ipairs(data[pass] and data[pass].gaps or {}) do
                for _, id in ipairs(g.to) do
                    local f = t[id]; if not f then f = {}; t[id] = f end
                    local l = f[g.kind]; if not l then l = {}; f[g.kind] = l end
                    l[#l + 1] = g
                end
            end
        end
        return t
    end)
    local mine = idx[n.id]
    for _, kind in ipairs(mine and GAP_ORDER or {}) do
        local l = mine[kind]
        if l then
            local sites = {}
            for i = 1, math.min(#l, 8) do
                local g = l[i]
                local s = { file = g.file, line = (g.line or 0) + 1, call = g.call, table = g.tname, member = g.member, step = g.step }
                if kind == 'unnamed-arm' then
                    s.key, s.ref, s.decided, s.n_reads = g.key, g.ref, g.decided, #g.reads
                    s.table_at = { file = g.tfile, line = (g.tline or 0) + 1 }
                elseif kind == 'dispatch-alias-unfollowed' then
                    s.name, s.reason, s.read_line, s.also_lines = g.name, g.why, g.read + 1, {}
                    for j, x in ipairs(g.also) do s.also_lines[j] = x + 1 end
                elseif kind == 'loader-unfolded' then
                    s.path, s.reason, s.load_at = g.path, g.why, { file = g.load_file or g.file, line = g.load + 1 }
                elseif kind == 'loader-layer-outside' then
                    s.directories = {}
                    for j, o in ipairs(g.outside) do s.directories[j] = { path = o.text, line = o.line + 1 } end
                elseif kind == 'registry-unkeyed' then
                    s.n_registered, s.table_at = g.n, { file = g.from.file, line = (g.from.line or 0) + 1 }
                else
                    s.root, s.bind = g.root, g.bind
                    s.arrives = { file = g.from.file, line = (g.from.line or 0) + 1 }
                end
                sites[i] = s
            end
            notes[#notes + 1] = { kind = kind, premise = 'dispatch-gap', why = GAP_WHY[kind]:format(#l), evidence = { n = #l, sites = sites } }
        end
    end
end

local function v_edges_callers(store, args)
    local n, bad, refnote = subject_node(store, args)
    if not n then return bad end
    local subject = noderow(store, n.id)
    local band = store.topo()
    local rows, ts, byfrom = {}, {}, {}
    for _, from in ipairs(band:callers(n.id)) do
        -- a ref edge's tier IS its resolution tier: read it, never re-derive
        local t = band:tier(from, n.id) or 'matched'
        ts[#ts + 1] = t
        rows[#rows + 1] = noderow(store, from, { tier = t, prov = edge_provs(store, from, n.id),
            sites = #(store.occurrences(from, n.id) or {}) })
        byfrom[from] = rows[#rows]
    end
    -- the callers that hand it BY VALUE to a builtin that calls it (CART-2259): a row each, `passed` sites of them
    local decided, undecided = passed_callers(store, n)
    local pnotes, npassed, all = {}, 0, {}
    for _, g in ipairs(decided) do
        npassed = npassed + #g.sites
        for _, e in ipairs(g.sites) do all[#all + 1] = e end
        local row = byfrom[g.from]
        if row then
            row.sites = (row.sites or 0) + #g.sites
            row.passed = #g.sites
            local prov = vim.deepcopy(row.prov or {}); prov[#prov + 1] = 'passed-by-value'; table.sort(prov)
            row.prov = prov
        else
            ts[#ts + 1] = 'inferred'
            rows[#rows + 1] = noderow(store, g.from, { tier = 'inferred', prov = { 'passed-by-value' },
                sites = #g.sites, passed = #g.sites })
        end
    end
    if npassed > 0 then
        pnotes[#pnotes + 1] = { kind = 'passed-by-value', premise = 'higher-order-builtin',
            why = ('%d call site(s) hand this function BY VALUE to a builtin that calls it (the effect registry\'s `calls`): no call record names it there, so those rows (prov passed-by-value, tier inferred) were decided from the import binding of the receiver and the definition being the one the resolver fits for that name in its file (qualified defs first)'):format(npassed),
            evidence = { sites = passed_rows(all) } }
    end
    if #undecided > 0 then
        pnotes[#pnotes + 1] = { kind = 'passed-undecided', premise = 'frontier',
            why = ('%d site(s) hand a function spelled like this one BY VALUE to a builtin that calls it, through a receiver this answer cannot bind to this definition: each may be a caller, and none is a row'):format(#undecided),
            evidence = { n = #undecided, sites = passed_rows(undecided) } }
    end
    gap_notes(store, n, pnotes)
    if #rows > 0 then
        local notes = { refnote }
        local d = disputed_note(ts)
        if d then notes[#notes + 1] = d end
        for _, x in ipairs(pnotes) do notes[#notes + 1] = x end
        return { subject = subject, result = rows, tier = floor_tier(ts), notes = notes }
    end
    local absence, why, notes = callers_empty(store, n)
    if refnote then table.insert(notes, 1, refnote) end
    -- (no override of the absence: an undecided hand-off SPELLS the name outside its definition, so callers_empty's
    -- own occurrence premise has already refused `absent` — the note says which sites)
    for _, x in ipairs(pnotes) do notes[#notes + 1] = x end
    return { subject = subject, result = {}, absence = absence, absence_why = why,
        notes = notes }
end

local function v_edges_callees(store, args)
    local n, bad, refnote = subject_node(store, args)
    if not n then return bad end
    local subject = noderow(store, n.id)
    local band = store.topo()
    local rows, ts = {}, {}
    for _, to in ipairs(band:callees(n.id)) do
        local t = band:tier(n.id, to) or 'matched'
        ts[#ts + 1] = t
        rows[#rows + 1] = noderow(store, to, { tier = t, prov = edge_provs(store, n.id, to),
            sites = #(store.occurrences(n.id, to) or {}) })
    end
    local refused, external, unresolved, notes, self_calls = callee_sites(band, n.id)
    if refnote then table.insert(notes, 1, refnote) end
    if #rows > 0 then
        local d = disputed_note(ts)
        if d then notes[#notes + 1] = d end
        return { subject = subject, result = rows, tier = floor_tier(ts), notes = notes }
    end
    local absence, why = callees_empty(n, refused, external, unresolved, self_calls)
    return { subject = subject, result = {}, absence = absence, absence_why = why,
        notes = notes }
end

-- ── verb: why (PORTED AS-IS from the shipped LSP handler) ───────────────────
-- lsp.handlers['cartograph/why'] is called, never reimplemented: this verb is
-- transport. It is also the verb that FORCED `tier_basis = 'mixed'` — its call
-- branch carries a rung, its def branch deliberately carries none.

-- the text of 1-based line `line1` of `file`, or nil (what cartograph.pos needs to change a column's unit)
local function line_text(store, file, line1)
    local lines = store.content({ file = file })
    return lines and lines[line1] or nil
end

local function v_why(store, args)
    local file, why, hits = resolve_file(store, args.file)
    if not file then return unknown_file(store, args.file, why, hits, 'file') end
    local line = math.floor(tonumber(args.line) or 0)
    local lsp = require 'cartograph.lsp'
    -- ★ NO `col` = EVERY CALL ON THE LINE (CART-0684). A defaulted col 1 SUBSTITUTED the question: it landed on the
    -- enclosing definition and answered kind 'def', which read as "this verb cannot see calls" — two wrong findings in
    -- one session (prov "missing", class-literal return inference "absent"; both shipped). The columns are what the
    -- caller is trying to discover, so with none given each call record STARTING on the line answers, in column order,
    -- each row as a positioned call answers plus its `col`; the enclosing definition rides BESIDE them as a def row,
    -- never instead of them, and a line with no call record says so in a note.
    if args.col == nil or args.col == vim.NIL then
        local l0 = math.max(0, line - 1)
        local calls = {}
        for _, c in ipairs(store.topo():calls_of(file)) do
            if c.at and atr.sl(c.at) == l0 then calls[#calls + 1] = c end
        end
        table.sort(calls, function (a, b)
            if atr.sc(a.at) ~= atr.sc(b.at) then return atr.sc(a.at) < atr.sc(b.at) end
            return atr.ec(a.at) < atr.ec(b.at)
        end)
        local subject = { kind = 'position', file = file, line = line }
        local rows, notes, ts = {}, {}, {}
        for _, c in ipairs(calls) do
            local r = lsp.why_call(store, c)
            -- (the agent's column is a 1-based CHARACTER column, protocol 2: converted from the stored byte column
            -- through the line's text; a column that will not convert is left out, never guessed — CART-2086)
            r.line = line
            r.col = require('cartograph.pos').col(require('cartograph.pos').of_range(c.at), 'AGENT', line_text(store, file, line))
            rows[#rows + 1] = r
            if r.status == 'resolved' or r.status == 'hedged' then ts[#ts + 1] = r.tier
            elseif r.status == 'external' then -- (a conclusion: the call leaves the tree, `rule` says why — CART-2270)
            elseif r.status == 'refused' then
                notes[#notes + 1] = { kind = 'refusal-is-the-answer', premise = r.rule, col = r.col,
                    why = ('the call at col %s was REFUSED between %d candidate(s) — the answer is "a rule declined", NOT "it calls nothing"'):format(r.col, r.candidates or 0) }
            else
                notes[#notes + 1] = { kind = 'frontier-is-the-answer', col = r.col,
                    why = ('a call is recorded at col %s and the resolver produced no target and no refusal — nothing was concluded about it'):format(r.col) }
            end
        end
        -- the enclosing definition: the innermost node covering the first call (or the line's start)
        local n = lsp.node_at(store, file, l0, calls[1] and atr.sc(calls[1].at) or 0)
        if n then rows[#rows + 1] = { kind = 'def', name = n.name, node = n.id, exported = n.exported } end
        if #calls == 0 then
            if not n then
                local mod = module_of(store, file)
                return { subject = subject, result = {}, absence = 'frontier', absence_why = {
                    premise = mod and mod.unparsed and 'unparsed' or 'nothing-modelled-here',
                    why = mod and mod.unparsed and 'this file never parsed — nothing at any position in it was analysed'
                        or 'no call record starts on this line and no definition covers it — from here "nothing is there" and "the extractor does not model what is" are INDISTINGUISHABLE',
                    evidence = { file = file, line = line } } }
            end
            notes[#notes + 1] = { kind = 'no-call-on-line',
                why = 'no call record starts on this line: the one row is the ENCLOSING DEFINITION, context, not an answer about calls — and not a claim that nothing is called here unmodelled' }
        else
            notes[#notes + 1] = { kind = 'line-mode',
                why = ('no `col` given: every call record starting on line %d, in column order (%d), then the enclosing definition as context. Pass `col` for one position'):format(line, #calls) }
        end
        return { subject = subject, result = rows, tier = floor_tier(ts), notes = notes }
    end
    local col = math.floor(tonumber(args.col) or 1)
    local subject = { kind = 'position', file = file, line = line, col = col }
    -- `col` is a 1-based CHARACTER column (protocol 2, CART-2086); storage is 0-based BYTES. Converted through the
    -- line's own text by cartograph.pos, which REFUSES a column past the line rather than clamp it.
    local P = require 'cartograph.pos'
    local g, gwhy = P.to(P.new(math.max(1, line), math.max(1, col), 'AGENT'), 'GRAPH', line_text(store, file, line))
    if not g then
        return nil, ('col %d on line %d does not address a character there (%s): `col` is a 1-based CHARACTER column since agent protocol 2')
            :format(col, line, tostring(gwhy))
    end
    -- the handler speaks LSP: 0-based line/character, and a uri; it reads the byte column the graph stores.
    local ans = lsp.handlers['cartograph/why'](store, {
        textDocument = { uri = vim.uri_from_fname(store.abs(file)) },
        position = { line = g.line, character = g.col },
    })
    if ans == nil or ans == vim.NIL then
        local mod = module_of(store, file)
        if mod and mod.unparsed then
            return { subject = subject, result = {}, absence = 'frontier', absence_why = {
                premise = 'unparsed',
                why = 'this file never parsed — nothing at any position in it was analysed',
                evidence = NUL } }
        end
        return { subject = subject, result = {}, absence = 'frontier', absence_why = {
            premise = 'nothing-modelled-here',
            why = 'no call record and no definition covers this position. Either nothing is there (a comment, a blank, an operator) or the extractor does not model the construct that is — and from here those two are INDISTINGUISHABLE, so this is not a statement that the position is empty',
            evidence = { file = file, line = line, col = col } } }
    end
    local notes = {}
    if ans.status == 'refused' then
        notes[#notes + 1] = { kind = 'refusal-is-the-answer', premise = ans.rule,
            why = ('this call was REFUSED between %d candidate(s) — the answer is "a rule declined", NOT "it calls nothing"'):format(ans.candidates or 0) }
    elseif ans.status == 'frontier' then
        notes[#notes + 1] = { kind = 'frontier-is-the-answer',
            why = 'a call is recorded here and the resolver produced no target and no refusal — nothing was concluded about it' }
    end
    -- MIXED basis: a resolved call has a rung; a def has none, and that null is
    -- the shipped handler's own honesty, not a gap here.
    local tier = (ans.kind == 'call' and (ans.status == 'resolved' or ans.status == 'hedged'))
        and ans.tier or nil
    return { subject = subject, result = { ans }, tier = tier, notes = notes }
end

-- ── verb: lint_run ──────────────────────────────────────────────────────────

local function v_lint_run(store, args)
    local lint = require 'cartograph.lint'
    local meta = {}
    local rules, bad = lint.all_rules()
    for _, r in ipairs(rules) do meta[r.name] = r end
    -- (an invalid user rule is a name you may ask for: the answer is its refusal, CART-0127)
    for _, b in ipairs(bad) do meta[b.rule] = meta[b.rule] or { user = true } end
    local only
    if args.rules and #args.rules > 0 then
        only = {}
        for _, r in ipairs(args.rules) do
            if not meta[r] then
                return nil, ('unknown rule %q'):format(r) -- a usage fault: see M.answer
            end
            only[r] = true
        end
    end
    local file
    if args.file and args.file ~= '' then
        local f, why, hits = resolve_file(store, args.file)
        if not f then return unknown_file(store, args.file, why, hits, 'file') end
        file = f
    end
    local findings, declined, inapplicable = lint.run(store, only and { only = only } or nil)
    inapplicable = inapplicable or {}
    local rows = {}
    local bounded, bproj = 0, nil -- (findings over a partial index root, CART-0678)
    for _, f in ipairs(findings) do
        local rel = f.file
        if rel and store.data and store.data.root and rel:sub(1, #store.data.root + 1) == store.data.root .. '/' then
            rel = rel:sub(#store.data.root + 2)
        end
        if not file or rel == file then
            local r = meta[f.rule] or {}
            -- ★★★ A FINDING THAT NAMES NO NODE CAN ADDRESS NOTHING (CART-0972 /
            -- CART-0976). Every other finding surface carries `id` and therefore gets
            -- a durable `ref` from attach_refs for free; these rows carried a POSITION
            -- and stopped there, so the tool's largest finding source could not hand
            -- its subject to any planner. `store.defs_at` resolves the innermost
            -- DEFINITION containing the line, and attach_refs does the rest in the one
            -- place it is done (CART-0145).
            -- ⚠ NIL IS A REAL ANSWER AND IS LEFT AS ONE: a finding on a comment, an
            -- import or a top-level statement is in no definition, and `by_file`
            -- excludes the module precisely so that can be said.
            local owner = rel and store.defs_at(rel, f.line or 0)[1]
            rows[#rows + 1] = { rule = f.rule, severity = nn(f.severity), file = nn(rel),
                line = nn(f.line), message = nn(f.message),
                id = owner and owner.id or NUL,
                -- WHAT THE FINDING IS WORTH, from the rule's own declaration:
                -- an `authoritative` witness is a bug; a `suggestive` one is a
                -- lead. Acting on them alike is the misread this field prevents.
                disposition = nn(r.disposition), quantifier = nn(r.quantifier),
                -- (the root this absence was asserted over sits inside a larger project, CART-0678)
                boundary = f.boundary and f.boundary.project or nil,
                -- (a premise is a PINNED call — config.pins, a person's assertion, not a fact the code proved: CART-1925)
                supplied = f.supplied }
            if f.boundary then bounded = bounded + 1; bproj = f.boundary end
        end
    end
    local notes = {}
    if bounded > 0 then
        notes[#notes + 1] = { kind = 'index-root-is-partial', premise = 'index-root',
            why = ('%d finding(s) assert an ABSENCE over the whole graph (closed over the corpus), and the graph root %s sits inside the larger project %s — a caller outside the root is indistinguishable from no caller, so these are frontier-bounded: index %s to close them'):format(
                bounded, bproj.root, bproj.project, bproj.project),
            evidence = { root = bproj.root, project = bproj.project, how = bproj.how, findings = bounded } }
    end
    for _, d in ipairs(declined or {}) do
        notes[#notes + 1] = { kind = 'rule-refused', premise = d.rule, why = d.why,
            evidence = { quantifier = nn(d.quantifier), closed_over = nn(d.closed_over), user = d.user or nil } }
    end
    -- ★ A RULE THAT DID NOT APPLY IS NOT A RULE THAT FOUND NOTHING (CART-0228): one note names them with their reasons,
    -- and `ran` counts only the rules that looked
    local napp, nanames = {}, {}
    for name, c in pairs(inapplicable) do napp[name] = c.why; nanames[#nanames + 1] = name end
    table.sort(nanames)
    if #nanames > 0 then
        notes[#notes + 1] = { kind = 'rules-not-applicable', premise = 'rule-preconditions',
            why = ('%d rule(s) did not apply to this graph, so their silence says nothing about it: %s'):format(
                #nanames, table.concat(nanames, ', ')),
            evidence = { rules = napp } }
    end
    local ran = 0
    for _, r in ipairs(rules) do
        if (not only or only[r.name]) and not inapplicable[r.name] then ran = ran + 1 end
    end
    if #rows > 0 then return { result = rows, notes = notes } end

    local g = M.graph(store)
    if #(declined or {}) > 0 then
        return { result = {}, absence = 'refused', absence_why = {
            premise = 'rules-declined',
            why = ('no finding, and %d rule(s) DECLINED to run (over a scope they cannot support, or an invalid config.lints rule) — an empty report is not a clean bill of health'):format(#declined),
            evidence = { declined = #declined } }, notes = notes }
    end
    if ran == 0 and #nanames > 0 then
        return { result = {}, absence = 'unavailable', absence_why = {
            premise = 'rules-not-applicable',
            why = ('no selected rule applies to this graph: %s'):format(table.concat(vim.tbl_map(function (n)
                return n .. ' (' .. napp[n] .. ')' end, nanames), '; ')),
            evidence = { rules = napp } }, notes = notes }
    end
    if g.frontier.unparsed_files > 0 then
        return { result = {}, absence = 'frontier', absence_why = {
            premise = 'unparsed-files',
            why = ('%d rule(s) ran and found nothing, but %d file(s) never parsed — no rule looked inside them'):format(ran, g.frontier.unparsed_files),
            evidence = { unparsed_files = g.frontier.unparsed_files,
                examples = g.frontier.examples } }, notes = notes }
    end
    return { result = {}, absence = 'absent', absence_why = {
        premise = 'no-rule-fired',
        why = ('%d rule(s) ran over %d parsed file(s) and none fired%s%s'):format(
            ran, g.counts.files, file and (' in ' .. file) or '',
            #nanames > 0 and (' (%d more did not apply)'):format(#nanames) or ''),
        evidence = { rules = ran, files = g.counts.files, file = nn(file),
            not_applicable = #nanames > 0 and #nanames or nil } }, notes = notes }
end

-- ════ THE ANALYSIS CATALOGUE (CART-0145 half B) ═════════════════════════════
-- Each verb below is ONE DISPATCH ENTRY over a function that already exists and
-- already returns rows. No analysis is written here, and nothing parses a
-- report() line — see the SKIPPED list at the tail of this file.

-- ── verb: clones_find ───────────────────────────────────────────────────────

local function v_clones_find(store, args)
    local clones = require 'cartograph.clones'
    local limit = math.floor(tonumber(args.limit) or 50)
    local want = args.kind
    local rows = {}
    if want ~= 'near' then
        for _, g in ipairs(clones.exact(store)) do
            local members = {}
            for _, m in ipairs(g) do members[#members + 1] = noderow(store, m.id) end
            rows[#rows + 1] = { kind = 'exact', shape = 'exact', copies = #g,
                distance = 0, rows_compared = nn(g.nrows), members = members,
                holes = {}, drift = {},
                action = ':CartographMerge folds an exact group into one definition' }
        end
    end
    if want ~= 'exact' then
        for _, p in ipairs(clones.near(store)) do
            -- CART-0989: with the store, so `moves` is a purity verdict rather than
            -- `no_store`
            local a = clones.analyze_pair(p, store)
            -- ★★★ THE PROJECTION IS THE ANALYSIS MODULE'S, NOT THIS LOOP'S
            -- (CART-0964). This used to rebuild a hole FIELD BY FIELD under a warning
            -- that said exactly what would go wrong -- "every field the analysis gains
            -- is invisible here until it is named" -- and then three did: the fact
            -- price (`literal_dep`), the Mer-S function parameters, and the struct
            -- `why` taxonomy. A rebuild here goes stale silently; `clones.export_pair`
            -- goes stale next to the analysis that moved.
            local ex = clones.export_pair(a)
            local holes, blocked = {}, nil
            for i, h in ipairs(ex.holes) do
                holes[#holes + 1] = { kind = nn(h.kind), a = tostring(h.a), b = tostring(h.b),
                    side = h.side, dest = h.dest and nn(h.dest) or nil, target = h.target,
                    -- the FACT PRICE: this leaf is an import path, or a member of one.
                    -- Passed as a value the resolver stops seeing it; passed as a
                    -- function the call site keeps its literal and it costs nothing.
                    literal_dep = h.literal_dep and nn(h.literal_dep) or nil }
                if h.target then blocked = a.holes[i] end
            end
            -- the SHAPE divergences and the merged parameters that cover them. A
            -- struct hole never became a value parameter, so an agent that sees only
            -- `holes` reads a structural pair as though it had fewer differences than
            -- it has, and cannot see the helper the analysis already derived.
            local structs, fparams = {}, {}
            for _, h in ipairs(ex.structs) do
                structs[#structs + 1] = { why = nn(h.why), a = nn(h.a), b = nn(h.b),
                    a_kind = nn(h.a_kind), b_kind = nn(h.b_kind),
                    deps_a = h.deps_a, deps_b = h.deps_b }
            end
            for _, f in ipairs(ex.fparams) do
                fparams[#fparams + 1] = { why = nn(f.why), deps_a = f.deps_a,
                    deps_b = f.deps_b, sites = f.sites }
            end
            -- DRIFT is a QUESTION, not a finding: one copy hardcodes what the
            -- other reads. clones.analyze_pair already states what it checked
            -- (a literal facing a reference), and that wording rides along.
            local drift = {}
            for _, d in ipairs(a.drift or {}) do
                drift[#drift + 1] = { literal = tostring(d.lit), side = d.lit_side,
                    other = nn(d.other) }
            end
            rows[#rows + 1] = { kind = 'near', shape = a.kind, copies = 2,
                distance = p.dist, rows_compared = NUL,
                members = { noderow(store, p.a.id), noderow(store, p.b.id) },
                holes = holes, drift = drift, structs = structs, fparams = fparams,
                -- ★★★ DO NOT RECOMMEND A VERB THAT WILL REFUSE. `cloneextract.plan`
                -- declines a pair whose hole IS an assignment target (CART-0941 --
                -- substituting it deletes the write), and this line recommended it
                -- anyway because it only ever looked at `kind`. Advice that
                -- dead-ends is worse than no advice: the reader spends the round
                -- trip and learns nothing the analysis already knew.
                -- ★★★ READ OFF THE SHARED VERDICT, NOT RECONSTRUCTED (CART-0964).
                -- This line used to branch on `a.kind` alone and so told an agent
                -- "no parameter list recovers the difference" about a pair whose
                -- prose proposal said "NOT blocked: 2 function parameter(s) cover
                -- all 2 shape divergence(s)". The sentence was true when it was
                -- written -- before Mer-S derived those parameters -- and a stale
                -- CANNOT is the expensive kind: it stops the reader trying at all
                -- (claims.lua states the asymmetry). `clones.extract_verdict` is
                -- now the single predicate both surfaces read.
                action = (ex.verdict.state == 'insdel'
                        and ('extract by hand — %d row(s) exist on one side only,'
                            .. ' so no single helper covers both bodies')
                            :format(ex.verdict.insdel))
                    or (ex.verdict.state == 'covered'
                        and ('%d function parameter(s) cover all %d shape divergence(s)'
                            .. ' — :CartographExtractHelper derives the signature.'
                            .. ' A FUNCTION parameter is not a value parameterization')
                            :format(#ex.verdict.fn_params, ex.verdict.struct))
                    or (ex.verdict.state == 'uncrossed'
                        and 'extract by hand — a shape divergence no derived'
                            .. ' parameter crosses')
                    or blocked
                    and (('extract by hand — the divergence is the assignment TARGET (a %s'
                        .. ' on a %s destination), so parameterizing it would delete the write')
                        :format(nn(blocked.kind), nn(blocked.dest or '?')))
                    or ':CartographExtractHelper factors the holes into parameters' }
        end
    end
    table.sort(rows, function (x, y)
        if x.distance ~= y.distance then return x.distance < y.distance end
        if #x.members ~= #y.members then return #x.members > #y.members end
        local xf, yf = tostring(x.members[1] and x.members[1].file),
            tostring(y.members[1] and y.members[1].file)
        if xf ~= yf then return xf < yf end
        return tostring(x.members[1] and x.members[1].line)
            < tostring(y.members[1] and y.members[1].line)
    end)
    local notes = {}
    -- A LOWER BOUND IS NOT A COUNT: clones.near_report says so in prose to a
    -- human; an agent gets it as a note it cannot skip past.
    notes[#notes + 1] = { kind = 'lower-bound', premise = 'alignment',
        why = 'near-clone detection is a LOWER BOUND — a pair differing only by local reordering, or by a for-loop binder, aligns out of range and is not reported. More clones may exist than are listed.',
        evidence = NUL }
    if #rows > limit then
        notes[#notes + 1] = { kind = 'clipped', why =
            ('%d clone group(s), %d returned — raise `limit` to see the rest'):format(#rows, limit),
            evidence = { groups = #rows, limit = limit } }
        for i = #rows, limit + 1, -1 do rows[i] = nil end
    end
    -- ★★ A LANGUAGE THE INDEX CANNOT READ IS NAMED, WITH ROWS OR WITHOUT (CART-0733). The clone index is built from
    -- expression-IR rows; a function in a language with no IR (haskell, scheme) is never compared, and a mixed graph's
    -- clean answer for that language read exactly like a clean language.
    local cov = require('cartograph.clones').coverage(store)
    if cov.n_uncovered > 0 then
        local langs = {}
        for l, k in pairs(cov.uncovered) do langs[#langs + 1] = ('%s %d'):format(l, k) end
        table.sort(langs)
        notes[#notes + 1] = { kind = 'uncovered-languages', premise = 'no-expression-ir',
            why = ('%d of %d function(s) are in a language with no expression IR (%s): the clone index never compared them, so no clone among them would be listed'):format(
                cov.n_uncovered, cov.functions, table.concat(langs, ', ')),
            evidence = { uncovered = cov.uncovered, indexed = cov.indexed, functions = cov.functions } }
    end
    if #rows > 0 then return { result = rows, notes = notes } end

    -- EMPTY: "no clones" and "nothing was comparable" are OPPOSITE claims. The population is what the clone index
    -- INDEXED (a function with expression-IR rows) -- not "carries a df record": haskell's df hook gives every
    -- function one and its IR gives none, so the old count told an agent 1696 functions were compared when 3 were.
    local fns = 0
    for _, n in ipairs((store.data or {}).nodes or {}) do
        if n.kind == 'function' or n.kind == 'method' then fns = fns + 1 end
    end
    if fns == 0 then
        return { result = {}, absence = 'absent', absence_why = {
            premise = 'no-functions',
            why = 'this graph holds no function or method node at all, so there was nothing that could be a clone of anything',
            evidence = { functions = 0 } }, notes = notes }
    end
    if cov.indexed == 0 then
        return { result = {}, absence = 'unavailable', absence_why = {
            premise = cov.n_uncovered > 0 and 'no-expression-ir' or 'no-dataflow-records',
            why = ('%d function(s) are in this graph and NONE yielded an expression-IR row record (%d in a language with no expression IR) — the clone index is built from those rows, so nothing was compared. This is a property of the extraction, not of the code.'):format(fns, cov.n_uncovered),
            evidence = { functions = fns, indexed = 0, uncovered = cov.uncovered } }, notes = notes }
    end
    if cov.n_uncovered > 0 then
        return { result = {}, absence = 'frontier', absence_why = {
            premise = 'uncovered-languages',
            why = ('%d of %d function(s) were indexed and no pair matched, but %d are in a language with no expression IR and were never compared'):format(cov.indexed, fns, cov.n_uncovered),
            evidence = { indexed = cov.indexed, functions = fns, uncovered = cov.uncovered } }, notes = notes }
    end
    local g = M.graph(store)
    if g.frontier.unparsed_files > 0 then
        return { result = {}, absence = 'frontier', absence_why = {
            premise = 'unparsed-files',
            why = ('%d of %d function(s) were comparable and no pair matched, but %d file(s) never parsed — no function in them was indexed'):format(cov.indexed, fns, g.frontier.unparsed_files),
            evidence = { indexed = cov.indexed, functions = fns,
                unparsed_files = g.frontier.unparsed_files } }, notes = notes }
    end
    return { result = {}, absence = 'absent', absence_why = {
        premise = 'no-matching-pair',
        why = ('%d of %d function(s) yielded expression-IR rows and were indexed; no group shares a structure and no pair aligns within the edit-distance threshold'):format(cov.indexed, fns),
        evidence = { indexed = cov.indexed, functions = fns } }, notes = notes }
end

-- ── verb: cone ──────────────────────────────────────────────────────────────

local function v_cone(store, args)
    local n, bad, refnote = subject_node(store, args)
    if not n then return bad end
    local subject = noderow(store, n.id)
    local dir = args.direction or 'out'
    local adj = (dir == 'out') and store.uses or store.usedby
    local set = require('cartograph.cone').reachable(n.id, adj)
    local ids = {}
    for id in pairs(set) do ids[#ids + 1] = id end
    local direct = {}
    for _, id in ipairs(adj[n.id] or {}) do direct[id] = true end
    local rows = {}
    for _, id in ipairs(ids) do
        local r = noderow(store, id, { direct = direct[id] or false })
        if r then rows[#rows + 1] = r end
    end
    table.sort(rows, function (x, y)
        if x.direct ~= y.direct then return x.direct end
        return site_lt(x, y)
    end)
    local notes = { refnote }
    -- (an OMITTED direction picked the question — out vs in are opposite answers about one node, and nothing in the
    -- rows says which was asked: the CART-0684 audit's one other SUBSTITUTING default. Said, not changed)
    if args.direction == nil or args.direction == NUL then
        notes[#notes + 1] = { kind = 'defaulted-direction', premise = 'direction', evidence = { direction = dir },
            why = 'no `direction` given: this is the OUT cone — what this node REACHES. Pass direction = "in" for what reaches it' }
    end
    if #rows > 0 then
        -- THE HEADLINE, AND EXACTLY WHAT IT QUANTIFIES OVER. A path floor would
        -- need the path, and cone.reachable is a set BFS that does not keep one
        -- — so the honest summary is the floor over EVERY ref edge inside the
        -- cone. That is weaker-or-equal to any particular path's floor, which
        -- makes it a sound lower bound rather than a claim about a route.
        local band = store.topo()
        local ts = {}
        for _, id in ipairs(ids) do
            for _, u in ipairs((dir == 'out' and store.usedby or store.uses)[id] or {}) do
                if set[u] or u == n.id then
                    local a, b = u, id
                    if dir == 'in' then a, b = id, u end
                    -- `or 'matched'` is edges_callers' own convention for an
                    -- edge whose tier the band does not carry, not a default
                    -- invented here — and it is what keeps ts non-empty
                    -- whenever rows are, so the rank check below cannot
                    -- misreport a real answer as an envelope bug.
                    ts[#ts + 1] = band:tier(a, b) or 'matched'
                end
            end
        end
        local d = disputed_note(ts)
        if d then notes[#notes + 1] = d end
        notes[#notes + 1] = { kind = 'headline-scope', premise = 'transitive-reach',
            why = ('the rows carry NO per-row rung: a cone member is reached through a CHAIN of resolutions and this verb does not keep the chain, so a null `tier` on a row means UNKNOWN, not "no rung applies". The headline is the floor over all %d ref edge(s) inside the cone — nothing here was reached by anything weaker.'):format(#ts),
            evidence = { edges = #ts, direction = dir } }
        return { subject = subject, result = rows, tier = floor_tier(ts), notes = notes }
    end

    -- EMPTY. A cone is empty exactly when the FIRST HOP is empty, so the premise
    -- that hides a neighbour is the premise that hides the whole cone: the
    -- edges_* classifiers answer this question, unchanged.
    -- NOTE THE ONE SHAPE THAT IS *NOT* SPECIAL-CASED HERE, because measuring it
    -- said not to: a purely self-recursive function. store.lua excludes a self
    -- ref edge from uses/usedby ON PURPOSE, so its first hop is EMPTY, not
    -- self-pointing — and the delegation below therefore reaches
    -- callees_empty's `only-calls-itself`, which is the same answer written
    -- once. A `self-reference-only` branch here would be a claim no caller
    -- could ever reach, which is exactly the defect CART-0580 named.
    if #ids > 0 then
        -- reached SOMETHING, and none of it had a node to render: the adjacency
        -- names ids this graph does not hold. A frontier, not an absence.
        return { subject = subject, result = {}, absence = 'frontier', absence_why = {
            premise = 'reached-ids-are-not-nodes',
            why = ('this node reaches %d id(s) through the %s adjacency and NONE of them resolves to a node in this graph — something was reached, it simply cannot be rendered'):format(#ids, dir),
            evidence = { reached = #ids, direction = dir } }, notes = notes }
    end
    notes[#notes + 1] = { kind = 'cone-is-first-hop', premise = 'delegation',
        why = ('an empty %s cone means an empty FIRST hop, so the absence below is the one %s reports for this node — not a separate judgement'):format(dir, dir == 'out' and 'edges_callees' or 'edges_callers'),
        evidence = NUL }
    if dir == 'in' then
        local absence, why, more = callers_empty(store, n)
        for _, x in ipairs(more) do notes[#notes + 1] = x end
        return { subject = subject, result = {}, absence = absence, absence_why = why,
            notes = notes }
    end
    local band = store.topo()
    local refused, external, unresolved, more, self_calls = callee_sites(band, n.id)
    for _, x in ipairs(more) do notes[#notes + 1] = x end
    local absence, why = callees_empty(n, refused, external, unresolved, self_calls)
    return { subject = subject, result = {}, absence = absence, absence_why = why,
        notes = notes }
end

-- ── verb: ladder ────────────────────────────────────────────────────────────

local function v_ladder(store, args)
    local ladder = require 'cartograph.ladder'
    local subject, n, refnote
    if (args.node and args.node ~= '') or (args.ref ~= nil and args.ref ~= NUL)
        or (args.file and args.line) then
        local badr
        n, badr, refnote = subject_node(store, args)
        if not n then return badr end
        subject = noderow(store, n.id)
    end
    local t = ladder.tally(store, n and n.id or nil)
    local rows = {}
    for _, rung in ipairs(ladder.RUNGS) do
        local c = t[rung] or 0
        if c > 0 then
            rows[#rows + 1] = { rung = rung, calls = c,
                share = math.floor((c / math.max(1, t.total)) * 1000 + 0.5) / 10 }
        end
    end
    local notes = { refnote }
    -- THE ROWS ARE COUNTS, NOT RESOLUTIONS, and they are counted in LADDER's
    -- vocabulary, which is not tier.lua's. Saying so is cheaper than an agent
    -- discovering it by comparing two verbs' strings.
    notes[#notes + 1] = { kind = 'rung-vocabulary', premise = 'ladder',
        why = "these rungs are ladder.lua's call-resolution vocabulary (confirmed/proven/linked/typed/inferred/dynamic/refused/frontier); `linked` is tier.lua's `matched`, and the two modules order linked-vs-typed differently (CART-0545). A row is a COUNT of call sites, never a resolution, so no row carries a tier.",
        evidence = { summary = ladder.summary(t), total = t.total,
            scope = n and 'function' or 'graph' } }
    if #rows > 0 then return { subject = nn(subject), result = rows, notes = notes } end

    if n then
        local band = store.topo()
        local refused, external, unresolved, more, self_calls = callee_sites(band, n.id)
        for _, x in ipairs(more) do notes[#notes + 1] = x end
        local absence, why = callees_empty(n, refused, external, unresolved, self_calls)
        return { subject = subject, result = {}, absence = absence, absence_why = why,
            notes = notes }
    end
    local g = M.graph(store)
    if g.frontier.unparsed_files > 0 then
        return { result = {}, absence = 'frontier', absence_why = {
            premise = 'unparsed-files',
            why = ('the extractor recorded no call anywhere in this graph, and %d file(s) never parsed — the distribution is empty because nothing was looked at, not because nothing calls anything'):format(g.frontier.unparsed_files),
            evidence = { unparsed_files = g.frontier.unparsed_files } }, notes = notes }
    end
    return { result = {}, absence = 'absent', absence_why = {
        premise = 'no-call-records',
        why = ('%d file(s) parsed and the extractor recorded no call at all — there is no resolution distribution because there is nothing to resolve'):format(g.counts.files),
        evidence = { files = g.counts.files } }, notes = notes }
end

-- ── verb: territory ─────────────────────────────────────────────────────────

local function v_territory(store, args)
    args = args or {}
    local t = store.territory()
    if not t then
        -- A MISSING PARTITION IS A CAPABILITY STATEMENT, NOT AN ABSENCE IN THE
        -- CODE. Reporting it as `unavailable` would put it in the same field an
        -- agent reads for facts about the tree, and it is a fact about us.
        return refuse('no-partition',
            'store.territory() produced no partition for this graph, so nothing was computed and nothing is claimed about which entry point owns what',
            'open a root first; graph_info reports whether this graph carries nodes at all')
    end
    local s = require('cartograph.territory').summary(t)
    -- ★ CLIPPED, LARGEST FIRST (CART-1141 made a Lua graph root in every callerless function: 8,133 entries on the
    -- self graph, one row each). Sorted before rows are built, so only the kept ones pay for noderow.
    local limit = math.max(1, math.floor(tonumber(args.limit) or 100))
    local order = {}
    for _, e in ipairs(t.entries) do
        local n = store.by_id and store.by_id[e]
        order[#order + 1] = { id = e, nodes = s.territories[e] or 0, at = n and (tostring(n.file) .. ':' .. ('%08d'):format(n.line or 0)) or tostring(e) }
    end
    table.sort(order, function (x, y)
        if x.nodes ~= y.nodes then return x.nodes > y.nodes end
        return x.at < y.at
    end)
    local rows = {}
    for _, o in ipairs(order) do
        if #rows >= limit then break end
        local r = noderow(store, o.id, { class = 'entry', nodes = o.nodes,
            registered = store._registered and store._registered[o.id] or nil }) -- (the platform idiom that registers it, CART-1935)
        if r then rows[#rows + 1] = r end
    end
    local notes = {}
    if #order > limit then
        notes[#notes + 1] = { kind = 'clipped', why =
            ('%d entry points, the %d with the largest territories returned — raise `limit` to see the rest'):format(#order, #rows),
            evidence = { entries = #order, limit = limit } }
    end
    -- ★ THE ONE THING THAT DECIDES WHETHER THIS ANSWER IS WORTH ANYTHING. With
    -- no declared entry points the partition falls back to APPARENT sources —
    -- functions nothing calls — which on a graph full of refused calls is a
    -- partition of the resolver's failures, not of the architecture.
    -- ★ PER LANGUAGE (CART-1141): a language with a declared entry is rooted in it, the others in their apparent
    -- sources — so one fixture's `main` no longer decides for every Lua script.
    local langs, nd, na, nr = {}, 0, 0, 0
    for l, b in pairs(t.basis or {}) do
        langs[#langs + 1] = ('%s %s %d'):format(l, b.declared and 'declared' or 'apparent', b.n)
            .. (b.registered and (' (%d registered)'):format(b.registered) or '')
        if b.declared then nd = nd + b.n else na = na + b.n end
        nr = nr + (b.registered or 0)
    end
    table.sort(langs)
    local premise = (nd > 0 and na > 0) and 'mixed' or (nd > 0 and 'declared') or 'apparent'
    notes[#notes + 1] = { kind = 'entry-basis', premise = premise,
        why = premise == 'declared'
            and ('%d entry point(s) are DECLARED on the graph, so this partition is rooted in stated intent'):format(t.k)
            or premise == 'apparent'
            and ('no entry point is declared, so the roots are APPARENT — every function, method or top-level region with no caller in this graph (%d of them)%s. A refused or unresolved call leaves its target callerless, so an unresolved graph produces spurious roots and the partition is only as good as the resolution.'):format(t.k - nr,
                nr > 0 and (', beside %d handler(s) the platform REGISTERS (registered-entries)'):format(nr) or '')
            or ('roots chosen PER LANGUAGE: %d DECLARED entry point(s) where a language states them, %d APPARENT ones (no caller) where it does not — %s. The apparent part is only as good as the resolution.'):format(nd, na, table.concat(langs, ', ')),
        evidence = { entries = t.k, declared = t.declared, by_language = langs } }
    -- ★ REGISTERED ENTRIES (CART-1935): a handler a platform idiom registers — the active profile's templates,
    -- `script.on_event(id, handler)` — is a root because the platform calls it, beside whatever the language's own basis
    -- chose. Said apart: these are explained, the rest of an apparent basis is not
    if nr > 0 then
        local by = {}
        for _, idiom in pairs(store._registered or {}) do by[idiom] = (by[idiom] or 0) + 1 end
        notes[#notes + 1] = { kind = 'registered-entries', premise = 'platform-registration',
            why = ('%d of the %d entry point(s) are REGISTERED with the platform by the active profile\'s idioms (their rows carry `registered`): the platform calls them, so they are explained roots; the remaining %d are %s'):format(nr, t.k, t.k - nr,
                nd > 0 and 'declared or apparent' or 'APPARENT — no caller and no registration'),
            evidence = { registered = nr, by_idiom = by } }
    end
    notes[#notes + 1] = { kind = 'shared-ground', premise = 'partition',
        why = ('%d node(s) are commons (reached by several entries), %d are core (reached by every entry), and %d are BORDERS — where a feature\'s path first meets more-shared ground, i.e. the natural API of a shared subsystem'):format(s.commons, s.core, s.borders),
        evidence = { commons = s.commons, core = s.core, borders = s.borders,
            entries = t.k } }
    if #rows > 0 then return { result = rows, notes = notes } end
    local g = M.graph(store)
    if g.frontier.unparsed_files > 0 then
        return { result = {}, absence = 'frontier', absence_why = {
            premise = 'unparsed-files',
            why = ('no entry point could be found and %d file(s) never parsed — no definition in them was extracted, so a root may be sitting in one of them'):format(g.frontier.unparsed_files),
            evidence = { unparsed_files = g.frontier.unparsed_files } }, notes = notes }
    end
    return { result = {}, absence = 'absent', absence_why = {
        premise = 'no-entry-points',
        why = 'no function or method is declared an entry point, and none is callerless either — every file parsed, so there is no root to partition from',
        evidence = NUL }, notes = notes }
end

-- ── verb: census ────────────────────────────────────────────────────────────

local function v_census(store)
    local c = require('cartograph.census').take(store.data or {})
    -- ONE ROW: the census IS the answer, the same way graph_info's rows describe
    -- the instrument. It cannot be empty, and `absences` says so by being empty.
    return { result = { c }, notes = { { kind = 'census-is-a-description',
        premise = 'instrument',
        why = 'these are counts over what was EXTRACTED. A rung with 0 calls means the resolver never landed one there; it does not mean the code has none. Read it beside graph.frontier, which says what was never looked at.',
        evidence = NUL } } }
end

-- ── verb: mentions ──────────────────────────────────────────────────────────

-- the largest unparsed file `mentions` byte-scans to close its frontier (a bigger one stays frontier, named)
M.BYTE_SCAN_CAP = 32 * 1024 * 1024
-- ── verb: sites (CART-1933) ─────────────────────────────────────────────────
-- WHERE A NAME IS CALLED OR REFERENCED, ONE ROW PER OCCURRENCE. `mentions` answers per FILE by construction, and
-- node_find is absent for a name with no definition — so "where is set_quick_bar_slot called" (an ENGINE method, the
-- BNW 2.1 port's whole work list) had no verb. The graph already holds every call site with its range, resolved or
-- not, and every reference edge with its sites; this reads them. A call row says what it reached: the target, a
-- refusal (rule), external (no definition in this graph), or unresolved. A name only WRITTEN somewhere and never
-- called / referenced through the graph is not a site here — `mentions` is the name-level answer for that.
--- EVERY STRING LITERAL WHOSE CONTENT IS `name` (CART-1983; shared with mentions' literal note, CART-1992): files are
--- pre-filtered by their text, every candidate confirmed by PARSING it (a syntax fact, never a text match), each row
--- naming its enclosing function. `files`: the files to read (default every parsed file of the graph); `skip`: a set of
--- files left out. -> rows { kind = 'literal', file, line, col, fn, status }, byfn { fn id | '<file> (file scope)' -> n }
local LITTEXT = setmetatable({}, { __mode = 'k' }) -- (lines table -> its joined text)
function M.literal_sites(store, name, files, skip)
    local P = require 'cartograph.pos'
    local tsm = require 'cartograph.providers.treesitter'
    local rows, byfn = {}, {}
    if not files then
        files = {}
        for f in pairs(store.by_file or {}) do files[#files + 1] = f end
        table.sort(files)
    end
    local function inner(t)
        local body = t:match('^%[(=*)%[.*%]%1%]$') and t:match('^%[=*%[(.*)%]=*%]$')
        if body then return body end
        t = t:gsub('^[%a_]+(["\'`])', '%1') -- (a python / c++ prefix: r'…', u8"…")
        local q = t:sub(1, 1)
        if (q == '"' or q == "'" or q == '`') and #t >= 2 and t:sub(-1) == q then return t:sub(2, -2) end
        return nil
    end
    for _, f in ipairs(files) do
        local lines = not (skip and skip[f]) and store.content({ file = f }) or nil
        -- (each file's text joined once per content generation: store.content hands back the SAME lines table while the
        -- file is unchanged, so the join is memoized on it — a corpus-wide ask re-reads no text, CART-1992)
        local src = lines and LITTEXT[lines]
        if lines and not src then src = table.concat(lines, '\n'); LITTEXT[lines] = src end
        -- (the text gate, a COST filter only — the parse decides: a literal whose content IS the name shows it between its
        -- delimiters, `"name"` / `'name'` / `` `name` `` / `[[name]]` / `[=[name]=]`; a file that only holds the name
        -- inside other words — `loader` for `load` — is not parsed)
        if src and (src:find('"' .. name .. '"', 1, true) or src:find("'" .. name .. "'", 1, true)
            or src:find('`' .. name .. '`', 1, true) or src:find('%[=*%[' .. vim.pesc(name) .. '%]=*%]')) then
            local plang = tsm.parse_lang(f)
            local okp, parser = pcall(vim.treesitter.get_string_parser,
                require('cartograph.parseview').view(src, plang), plang)
            local okt, tree = false, nil
            if okp then okt, tree = pcall(function () return parser:parse()[1] end) end
            if okt and tree then
                local function walk(nd)
                    local ty = nd:type()
                    -- (the OUTER string node: its text carries the delimiters `inner` strips; the walk stops there)
                    if ty:find('string', 1, true) then
                        local sr, sc0 = nd:range()
                        if inner(vim.treesitter.get_node_text(nd, src)) == name then
                            local fnode = M.enclosing_fn(store, f, sr, sc0)
                            local q = P.to(P.new(sr, sc0, 'GRAPH'), 'AGENT', lines[sr + 1])
                            rows[#rows + 1] = { kind = 'literal', file = f, line = sr + 1, col = q and q.col or nil,
                                fn = fnode and fnode.id or NUL, status = 'literal' }
                            local k = fnode and fnode.id or (f .. ' (file scope)')
                            byfn[k] = (byfn[k] or 0) + 1
                            return
                        end
                    end
                    for _, c in tsutil.inamed, nd, -1 do walk(c) end
                end
                walk(tree:root())
            end
        end
    end
    return rows, byfn
end

local function v_sites(store, args)
    local name = args.name
    local only
    if args.file and args.file ~= '' then
        local f, why, hits = resolve_file(store, args.file)
        if not f then return unknown_file(store, args.file, why, hits, 'file') end
        only = f
    end
    local want = args.kind ~= '' and args.kind or nil
    local limit = math.floor(tonumber(args.limit) or 200)
    local P, atr, callrec = require 'cartograph.pos', require 'cartograph.at', require 'cartograph.callrec'
    local rows, seen = {}, {}
    local function tail(s) return s and (s:match('[%w_]+$') or s) end
    local function add(file, r, row)
        if only and file ~= only then return end
        local l0, c0 = atr.sl(r), atr.sc(r)
        local key = file .. ':' .. l0 .. ':' .. c0
        if seen[key] then return end
        seen[key] = true
        -- (protocol positions: 1-based line, 1-based CHARACTER column through the line's text, CART-2086)
        local q = P.to(P.new(l0, c0, 'GRAPH'), 'AGENT', line_text(store, file, l0 + 1))
        row.file, row.line, row.col = file, l0 + 1, q and q.col or nil
        rows[#rows + 1] = row
    end
    if not want or want == 'call' then
        for _, c in callrec.each(store.data) do
            local callee = callrec.callee(c)
            if callee == name or tail(callee) == name then
                local r = c.at
                if (r or c.occ) and c.file then
                    local status, detail
                    if callrec.to(c) then status = 'resolved'
                    elseif c.refused then status, detail = 'refused', c.refused.rule
                    elseif c.ext then status, detail = 'external', c.ext.why
                    else status, detail = 'unresolved', c.why end -- (a Forth search-order verdict, CART-2181)
                    local function row()
                        return { kind = 'call', callee = callee, qualified = nn(callrec.full(c)),
                            target = nn(callrec.to(c)), status = status, why = nn(detail), fn = nn(callrec.fn(c)),
                            vis = c.vis, assume = c.assume }
                    end
                    if c.occ then
                        -- (an AGGREGATED record — the token provider's one per (file, name) — carries EVERY occurrence:
                        -- a row each, CART-2185)
                        for k = 1, #c.occ - 1, 2 do
                            local l, col = c.occ[k], c.occ[k + 1]
                            add(c.file, { start = { line = l, char = col }, ['end'] = { line = l, char = col + #callee } }, row())
                        end
                    else
                        add(c.file, r, row())
                    end
                end
            end
        end
    end
    local passing = 0
    if not want or want == 'reference' or want == 'read' then
        for _, e in ipairs(store.data.edges or {}) do
            if (e.kind == 'ref' or e.kind == 'use' or e.kind == 'reg') and e.at then
                local t = store.node(e.to)
                local tn = t and t.name
                if tn and (tn == name or tail(tn) == name) then
                    local src = store.node(e.from)
                    local file = src and src.file or e.from
                    local kind = e.kind == 'use' and 'read' or 'reference'
                    if not want or want == kind then
                        for _, r in ipairs(e.at) do
                            -- (an edge's site list can hold the call a function is PASSED to — `game.print(helper)` records
                            -- `game.print` beside `helper` — which is not an occurrence of the name: a one-line site counts
                            -- only when its text names the target)
                            local l0 = atr.sl(r)
                            local text = l0 == atr.el(r) and line_text(store, file, l0 + 1)
                            local span = text and text:sub(atr.sc(r) + 1, atr.ec(r))
                            if span and span ~= tn and span:sub(-#name) ~= name then
                                passing = passing + 1
                            else
                                add(file, r, { kind = kind, target = e.to, status = 'resolved', fn = nn(e.from) })
                            end
                        end
                    end
                end
            end
        end
    end
    -- ★ STRING-LITERAL SITES (CART-1983, from flowpath FLOW-0052): "where does flowtype translate a call of the builtin
    -- loadstring?" lived in `fname == 'loadstring'` comparisons — the NAME as a string literal, which is no call, no
    -- reference and no mention, so no verb could place it below file altitude (mentions: 35 files, flowtype.lua
    -- unranked). `kind = 'literal'` finds every string literal whose content IS the name: files are pre-filtered by
    -- their text, every candidate is confirmed by PARSING it (a syntax fact, never a text match), and each row names its
    -- enclosing function; a note ranks the functions by their literal sites — "who handles builtin X" over a dispatch
    -- on its name. Only on request: a literal is not a use.
    local byfn = {}
    if want == 'literal' then
        local lrows
        lrows, byfn = M.literal_sites(store, name, only and { only } or nil)
        for _, r in ipairs(lrows) do rows[#rows + 1] = r end
    end
    table.sort(rows, function (a, b)
        if a.file ~= b.file then return a.file < b.file end
        if a.line ~= b.line then return a.line < b.line end
        return (a.col or 0) < (b.col or 0)
    end)
    local total, notes = #rows, {}
    if next(byfn) then
        local ranked = {}
        for k, n in pairs(byfn) do ranked[#ranked + 1] = { fn = k, sites = n } end
        table.sort(ranked, function (a, b) if a.sites ~= b.sites then return a.sites > b.sites end return a.fn < b.fn end)
        for i = #ranked, 11, -1 do ranked[i] = nil end
        notes[#notes + 1] = { kind = 'literal-by-function', premise = 'ranking',
            why = ('the functions holding the most string literals equal to %q (a dispatch on the name handles it there): %s'):format(
                tostring(name), table.concat(vim.tbl_map(function (r) return ('%s (%d)'):format(r.fn, r.sites) end, ranked), ', ')),
            evidence = { functions = ranked } }
    end
    if total > limit then
        for i = total, limit + 1, -1 do rows[i] = nil end
        notes[#notes + 1] = { kind = 'clipped', premise = 'limit',
            why = ('%d further site(s) not returned (limit %d)'):format(total - limit, limit), evidence = { total = total, limit = limit } }
    end
    if passing > 0 then
        notes[#notes + 1] = { kind = 'passing-call-sites', premise = 'altitude',
            why = ('%d reference site(s) were the CALL a function by this name is passed to (`f(name)` records `f` too), not an occurrence of the name, and are not rows'):format(passing),
            evidence = { passing = passing } }
    end
    notes[#notes + 1] = { kind = 'graph-sites-only', premise = 'altitude',
        why = 'one row per CALL of the name (any resolution: a target, a refusal, external, unresolved) and per graph REFERENCE / READ of a definition by that name. A call matches on its callee name or its last segment (`player.set_quick_bar_slot` is `set_quick_bar_slot`); nothing here claims two rows mean the same function — read `target` / `status`',
        evidence = { total = total } }
    if total == 0 then
        return { result = {}, absence = 'absent', absence_why = { premise = 'no-site',
            why = ('no call of %q and no graph reference to a definition by that name%s — `mentions` answers whether any file merely names it'):format(tostring(name), only and (' in ' .. only) or ''),
            evidence = { name = name, file = nn(only) } }, notes = notes }
    end
    return { subject = { name = name, file = nn(only), total = total }, result = rows, notes = notes }
end

--- the innermost FUNCTION / METHOD node of `file` containing the 0-based (line, col) -> node | nil (file scope)
function M.enclosing_fn(store, file, l0, c0)
    local best, bspan
    for _, n in ipairs((store.by_file or {})[file] or {}) do
        if (n.kind == 'function' or n.kind == 'method') and n.range then
            local sl, sc, el, ec = atr.sl(n.range), atr.sc(n.range), atr.el(n.range), atr.ec(n.range)
            if (sl < l0 or (sl == l0 and sc <= c0)) and (el > l0 or (el == l0 and ec >= c0)) then
                local span = (el - sl) * 100000 + (ec - sc)
                if not bspan or span < bspan then best, bspan = n, span end
            end
        end
    end
    return best
end

-- ★ WHERE IN THE FILE (CART-0686, flowpath FLOW-0048): the index answers per (file, name), so the verb returned files and
-- grep parity was adjudicated by hand. With `sites`, each file gets its occurrences: every named LEAF of the file's tree
-- whose text IS the name — an identifier, a field name, a string literal's content (`'__call'`) — whatever the grammar
-- calls it, and no comment (grep's commented-out calls are not occurrences). The KIND is the graph's, never the text's:
-- `call` where a call record by that name covers the occurrence (with `resolved`: it reached a definition), `def` where
-- a definition by that name starts there, else `other`. Lines and columns 1-based, the column in characters.
-- -> { sites = { { line, col, kind, resolved? } … }, clipped = n | nil } | nil, why
M.SITES_CAP = 200
function M.mention_sites(store, file, name)
    local tsm, callrec = require 'cartograph.providers.treesitter', require 'cartograph.callrec'
    local lang = tsm.lang_of(file)
    if not lang then return nil, 'no-grammar' end
    -- (the file's text: store.content gives the WHOLE file for any node of it; else the graph's own reader)
    local any = ((store.by_file or {})[file] or {})[1]
    local lines = any and store.content and store.content(any)
        or require('cartograph.source').line_reader(store.data)(file)
    if not lines then return nil, 'unreadable' end
    local src = table.concat(lines, '\n')
    local okp, root = pcall(require('cartograph.parsecache').root, require('cartograph.parseview').view(src, lang), lang)
    if not (okp and root) then return nil, 'unparsed' end
    local function named_as(nm)
        return nm == name or (#nm > #name and nm:sub(-#name) == name and nm:sub(-#name - 1, -#name - 1):match('[%.:#>]') ~= nil)
    end
    -- (the graph's facts at a position: definitions by their first line, calls by their range)
    local defl, calls = {}, {}
    for _, n in ipairs(store.by_file[file] or {}) do
        if n.name and n.range and n.kind ~= 'module' and n.kind ~= 'region' and named_as(n.name) then defl[atr.sl(n.range)] = true end
    end
    for _, c in callrec.each(store.data) do
        if c.file == file and (callrec.callee(c) == name or named_as(callrec.full(c) or '')) then calls[#calls + 1] = c end
    end
    local function call_at(r, col)
        for _, c in ipairs(calls) do
            local a = c.at
            if a and atr.sl(a) <= r and atr.el(a) >= r and (atr.sl(a) < r or atr.sc(a) <= col) and (atr.el(a) > r or atr.ec(a) > col) then return c end
            if not a and callrec.line(c) == r then return c end
        end
    end
    local out, total = {}, 0
    local stack = { root }
    while #stack > 0 do
        local n = table.remove(stack)
        local k = n:named_child_count()
        if k == 0 then
            if n:named() then
                local r, c0, b0 = n:start()
                local _, _, b1 = n:end_()
                if b1 - b0 == #name and src:sub(b0 + 1, b1) == name then
                    total = total + 1
                    if #out < M.SITES_CAP then
                        local c = call_at(r, c0)
                        local kind = c and 'call' or (defl[r] and 'def') or 'other'
                        local line = lines[r + 1] or ''
                        out[#out + 1] = { line = r + 1, col = vim.fn.strchars(line:sub(1, c0)) + 1, kind = kind,
                            resolved = c and (callrec.to(c) ~= nil) } -- (nil off a call; false is kept)
                    end
                end
            end
        else
            for i = k - 1, 0, -1 do stack[#stack + 1] = n:named_child(i) end
        end
    end
    table.sort(out, function (x, y) if x.line ~= y.line then return x.line < y.line end return x.col < y.col end)
    return { sites = out, clipped = total > #out and (total - #out) or nil }
end

local function v_mentions(store, args)
    -- THE REFUSAL COMES FIRST, and mentions.lua is explicit about why: an empty
    -- mentioning() means EITHER "no file mentions this" OR "this graph has no
    -- mention index", and those are opposite claims. The thin index has none.
    -- (the mention index is a declared need since CART-1975: M.answer refuses `no-mention-index` before this runs)
    local from
    if args.from and args.from ~= '' then
        local f, why, hits = resolve_file(store, args.from)
        if not f then return unknown_file(store, args.from, why, hits, 'from') end
        from = f
    end
    local only -- (CART-0686: one file's answer)
    if args.file and args.file ~= '' then
        local f, why, hits = resolve_file(store, args.file)
        if not f then return unknown_file(store, args.file, why, hits, 'file') end
        only = f
    end
    local ev = require('cartograph.mentions').evidence(store, args.name, from)
    local rows = {}
    for _, f in ipairs(ev.files) do
        if not only or f == only then rows[#rows + 1] = { file = f, resolved = ev.resolved[f] or false } end
    end
    table.sort(rows, function (x, y) return x.file < y.file end)
    if only and #rows == 0 and #ev.files > 0 then
        return { result = {}, absence = 'absent', absence_why = { premise = 'not-in-file',
            why = ('%s does not mention %q; %d other file(s) do'):format(only, tostring(args.name), #ev.files),
            evidence = { file = only, mentioning_files = #ev.files } } }
    end
    -- (and WHERE in each file, opt-in: the default answer keeps its size, CART-0686)
    if args.sites and #rows > 0 then
        for _, r in ipairs(rows) do
            local st, why = M.mention_sites(store, r.file, args.name)
            if st then r.sites = st.sites; if st.clipped then r.sites_clipped = st.clipped end else r.sites = NUL; r.sites_why = why end
        end
    end
    local defs = {}
    for _, d in ipairs(ev.defs) do
        defs[#defs + 1] = { id = d.id, kind = nn(d.kind), file = nn(d.file) }
    end
    local notes = {}
    -- THE CONTRACT, IN THE OUTPUT and not only in the module's header.
    notes[#notes + 1] = { kind = 'a-mention-is-not-a-reference', premise = 'altitude',
        why = args.sites
            and 'a mention is an IDENTIFIER OCCURRENCE in a file. Nothing here claims the name refers to the same thing in two files. The index is per (file, name); the SITES are each file\'s parse-tree leaves spelled as the name (identifiers, field names, string contents — no comment), and their kind is the graph\'s: a call record or a definition there, else other'
            or 'a mention is an IDENTIFIER OCCURRENCE in a file. Nothing here claims the name refers to the same thing in two files, and files are reported rather than sites because the index is per (file, name) by construction — ask with `sites` for each file\'s occurrences (line, kind).',
        evidence = { indexed_files = ev.indexed } }
    -- ★ THE NAME AS A STRING LITERAL, where no identifier names it (CART-1992, flowpath FLOW-0050): the code that MODELS a
    -- builtin recognises it by spelling — `fname == 'hooksecurefunc'` — which is no mention, so the files that handle it
    -- were missing from this answer with nothing saying so. Counted (parse-confirmed, M.literal_sites) in the files the
    -- answer does NOT list, and pointed at the verb that ranks them. Corpus-wide questions only
    if not from and not only and args.name and args.name ~= '' then
        local listed = {}
        for _, r in ipairs(rows) do listed[r.file] = true end
        local lrows, byfn = M.literal_sites(store, args.name, nil, listed)
        if #lrows > 0 then
            local lf, seenf = {}, {}
            for _, r in ipairs(lrows) do if not seenf[r.file] then seenf[r.file] = true; lf[#lf + 1] = r.file end end
            local top = {}
            for k, n in pairs(byfn) do top[#top + 1] = { fn = k, sites = n } end
            table.sort(top, function (a, b) if a.sites ~= b.sites then return a.sites > b.sites end return a.fn < b.fn end)
            for i = #top, 4, -1 do top[i] = nil end
            notes[#notes + 1] = { kind = 'string-literal-only', premise = 'altitude',
                why = ('%d more file(s) hold %q only as a STRING LITERAL (%d site(s), parse-confirmed) — code that handles it by name, `x == %q`; no identifier, so no mention above. sites { name, kind = "literal" } lists each with its enclosing function'):format(#lf, args.name, #lrows, args.name),
                evidence = { files = vim.list_slice(lf, 1, 10), files_total = #lf, sites = #lrows, top_functions = top } }
        end
    end
    if from then
        notes[#notes + 1] = { kind = 'scope-confined', premise = 'resolution-scope',
            why = ev.confined
                and ('confined to the resolution scope of %s, because that is what the resolver does — a candidate in another scope is dropped by the id pass'):format(from)
                or ('%s was given, but this graph carries no scope partition, so the answer is CORPUS-WIDE and not the candidate set a resolver would consider'):format(from),
            evidence = { from = from, confined = ev.confined, scope = nn(ev.scope) } }
    end
    if #defs > 0 then
        notes[#notes + 1] = { kind = 'definitions-bearing-this-name', premise = 'ambiguity',
            why = ('%d definition(s) in this graph carry this name — name-level evidence is strong when there is one and weak when there are several, because nothing here says which one a mention means'):format(#defs),
            evidence = { defs = defs } }
    end
    if ev.has_calls then
        local nres = 0
        for _ in pairs(ev.resolved) do nres = nres + 1 end
        notes[#notes + 1] = { kind = 'resolved-subset', premise = 'residual',
            why = ('%d of %d mentioning file(s) hold a call by this name that RESOLVED to a definition; the residual mentions the name and resolves to nothing by it — that residual is the honest shape of name-level evidence'):format(nres, #rows),
            evidence = { resolved_files = nres, mentioning_files = #rows } }
    end
    -- ★ A NAME THE INDEX WAS BUILT FOR AND SKIPPED (CART-1008). A name a file DEFINES is written in that file, so it must
    -- be in at least that file's index entry; when it is not, "0 files mention this" is a statement about the INDEX,
    -- not the code. Two causes, measured: the documented >=3-character rule (`w`, `go`, `cb` — 92% of our own gap), and
    -- a MEMBER / PROPERTY definition (`jQuery.getJSON = function`, `{ get = … }`, `M.handlers['x/y']`), whose key the
    -- identifier pass does not record — 26.5% of jquery's nameable defs. CART-1007's residual gate passed TRIVIALLY on
    -- such a name. A definition is matched by its TAIL (`jQuery.getJSON` for `getJSON`); a confined question is left
    -- alone, since the defining file may sit outside the scope.
    local skipped, nskipped = {}, 0
    if not ev.confined and args.name and args.name ~= '' then
        local inset, x = {}, args.name
        for _, r in ipairs(rows) do inset[r.file] = true end
        for _, n in ipairs(store.data and store.data.nodes or {}) do
            local nm = n.name
            if nm and n.file and not inset[n.file] and n.kind ~= 'module' and n.kind ~= 'region' and n.kind ~= 'external'
                and not nm:find('#cb$') and not nm:find('#ret$')
                and (nm == x or (#nm > #x and nm:sub(-#x) == x and nm:sub(-#x - 1, -#x - 1):match('[%.:#>]'))) then
                nskipped = nskipped + 1
                if #skipped < 8 then skipped[#skipped + 1] = { id = n.id, name = nm, file = n.file } end
            end
        end
    end
    -- (WHICH rule skipped it. Since CART-1008's index fix a definition's own name IS in its file's entry, so what is
    -- left is the index's documented rules: the length, the language's stdlib vocabulary — jquery's `get` / `set` —
    -- or a name with no identifier shape, a bracket-string member)
    local stdl = false
    local tsm = require 'cartograph.providers.treesitter'
    for _, d in ipairs(skipped) do
        local sp = tsm.spec[tsm.lang_of(d.file) or '']
        if sp and sp.stdlib_names and sp.stdlib_names[args.name] then stdl = true end
    end
    local skip_why = #(args.name or '') < 3
        and 'the mention index records identifiers of 3+ characters only (its documented rule)'
        or stdl and 'the mention index excludes the language\'s STDLIB vocabulary (its documented rule), and this name is in it'
        or 'the name has no identifier shape the index records (a bracket-string member, `M.handlers[\'x/y\']`)'
    if #rows > 0 then
        if nskipped > 0 then
            notes[#notes + 1] = { kind = 'defining-file-not-indexed', premise = 'index-coverage',
                why = ('%d definition(s) of this name sit in files the index does NOT list for it — %s — so the list above is not every file that writes the name'):format(nskipped, skip_why),
                evidence = { defs = skipped, n = nskipped } }
        end
        return { result = rows, notes = notes }
    end
    if nskipped > 0 then
        return { result = {}, absence = 'frontier', absence_why = {
            premise = 'name-not-indexed',
            why = ('no indexed file lists this name, yet %d definition(s) of it exist — a name is written where it is defined, so this says the INDEX skipped it: %s. Not "no file mentions it"'):format(nskipped, skip_why),
            evidence = { defs = skipped, n = nskipped, indexed_files = ev.indexed } }, notes = notes }
    end
    local g = M.graph(store)
    if g.frontier.unparsed_files > 0 then
        -- ★ CLOSE THE FRONTIER BY BYTES (F19, CART-1386). An unparsed file (a vendored *.min.js) is outside the index but
        -- not outside the bytes: a name that occurs in NONE of them cannot be mentioned there, so the question closes as
        -- `absent`; a name that occurs in one keeps the frontier OPEN and names that file. Not a language filter — Java
        -- names a JavaScript function by string in an Eclipse RAP client, so "a Java name cannot be in a .js" is unsound.
        -- A file that cannot be read (or is over the cap) keeps the frontier too, named; the scan never guesses.
        -- (the scan is cartograph.frontierscan's, shared with alibi's callers premise — CART-1394)
        local sc = require('cartograph.frontierscan').scan(store, args.name, M.BYTE_SCAN_CAP)
        local hit, unread, scanned = vim.list_extend({}, sc.hits), vim.list_extend({}, sc.unread), sc.scanned
        table.sort(hit); table.sort(unread)
        if #hit == 0 and #unread == 0 then
            return { result = {}, absence = 'absent', absence_why = {
                premise = 'name-not-in-any-index-or-byte',
                why = ('the identifier occurs in none of the %d indexed file(s), and in none of the %d unparsed file(s), byte-scanned — an unparsed file cannot mention a name its bytes do not hold'):format(ev.indexed, scanned),
                evidence = { indexed_files = ev.indexed, unparsed_files = g.frontier.unparsed_files, byte_scanned = scanned, from = nn(from) } }, notes = notes }
        end
        return { result = {}, absence = 'frontier', absence_why = {
            premise = 'unparsed-files',
            why = #hit > 0
                and ('no indexed file mentions this name, but its bytes occur in %d unparsed file(s) the collect pass never read: %s'):format(#hit, table.concat(hit, ', '))
                or ('no indexed file mentions this name and no readable unparsed file holds it, but %d unparsed file(s) could not be byte-scanned: %s'):format(#unread, table.concat(unread, ', ')),
            evidence = { unparsed_files = g.frontier.unparsed_files, indexed_files = ev.indexed, byte_scanned = scanned,
                occurs_in = hit, unreadable = unread } }, notes = notes }
    end
    return { result = {}, absence = 'absent', absence_why = {
        premise = 'name-not-in-any-index',
        why = ('the identifier does not occur in any of the %d indexed file(s)%s — this is the weakest question the graph answers, and it still says no'):format(
            ev.indexed, from and (' within ' .. from .. "'s resolution scope") or ''),
        evidence = { indexed_files = ev.indexed, from = nn(from) } }, notes = notes }
end

-- ── verb: externals ─────────────────────────────────────────────────────────

-- ★ A BASE'S MEMBERS ARE SORTED BEFORE THEY ARE CUT, AND A CUT SAYS SO (CART-2393, the user's decision 2026-12-13; an
-- instance of CART-0790's pairs-order sweep). The row kept the FIRST 8 members in pairs() order and sorted only those:
-- not the busiest 8, a different 8 per process (hash order), and no note — Von-Neumann's `player` listed 8 of 13 members
-- (18 of 32 calls) and a reader took it for the whole surface. Now every member is ordered (calls, then name — a total
-- order, so the cut is the same in every process), the first `members` are kept, and a clipped row carries
-- `members_clipped` plus a `members-clipped` note naming each clipped base with what was shown of how much.
M.EXTERNAL_MEMBERS = 8
local function v_externals(store, args)
    local s = require('cartograph.externals').surface(store)
    local limit = math.floor(tonumber(args.limit) or 100)
    local mlimit = math.max(1, math.floor(tonumber(args.members) or M.EXTERNAL_MEMBERS))
    local rows, mclipped = {}, {}
    for base, b in pairs(s.bases) do
        local all, total = {}, 0
        for m, k in pairs(b.members or {}) do all[#all + 1] = { name = m, calls = k }; total = total + k end
        table.sort(all, function (x, y)
            if x.calls ~= y.calls then return x.calls > y.calls end
            return x.name < y.name
        end)
        local members, shown = {}, 0
        for i = 1, math.min(#all, mlimit) do members[i] = all[i]; shown = shown + all[i].calls end
        local files = {}
        for f in pairs(b.files or {}) do files[#files + 1] = f end
        table.sort(files)
        rows[#rows + 1] = { base = base, calls = b.calls, members = members,
            distinct_members = #all, files = files, bare = b.bare or false,
            known = b.known or false, members_clipped = (#all > #members) or nil }
        if #all > #members then
            mclipped[#mclipped + 1] = { base = base, shown = #members, members = #all, shown_calls = shown, member_calls = total }
        end
    end
    table.sort(rows, function (x, y)
        if x.calls ~= y.calls then return x.calls > y.calls end
        return x.base < y.base
    end)
    local notes = {}
    notes[#notes + 1] = { kind = 'boundary-accounting', premise = 'disposition',
        why = ('of %d call(s): %d resolved inside, %d refused as ambiguous between internal candidates, %d blocked across a scope, %d landed on a stdlib tail, %d are the external surface, and %d point at a file this graph KNOWS and never read'):format(
            s.total, s.resolved, s.internal_multi, s.cross_scope, s.stdlib_tail,
            s.external, s.unread or 0),
        evidence = { total = s.total, resolved = s.resolved,
            internal_multi = s.internal_multi, cross_scope = s.cross_scope,
            stdlib_tail = s.stdlib_tail, external = s.external, unread = s.unread or 0 } }
    if (s.unread or 0) > 0 then
        notes[#notes + 1] = { kind = 'not-the-boundary', premise = 'unread-file',
            why = ('%d call(s) bind to a file this graph knows about and never parsed (a bundle, a missing grammar). They are SILENT, not external — counting them as the boundary would claim a dependency that is really our own unread code'):format(s.unread),
            evidence = { unread = s.unread } }
    end
    if #mclipped > 0 then
        table.sort(mclipped, function (x, y) return x.base < y.base end)
        local parts = {}
        for _, c in ipairs(mclipped) do
            parts[#parts + 1] = ('%s %d of %d members (%d of %d member calls)'):format(c.base, c.shown, c.members, c.shown_calls, c.member_calls)
        end
        notes[#notes + 1] = { kind = 'members-clipped', why =
            ('%d base(s) list only their %d busiest member(s) (by calls, then name): %s — raise `members` to see the rest')
                :format(#mclipped, mlimit, table.concat(parts, '; ')),
            evidence = { members_limit = mlimit, bases = mclipped } }
    end
    if #rows > limit then
        notes[#notes + 1] = { kind = 'clipped', why =
            ('%d base(s), %d returned — raise `limit` to see the rest'):format(#rows, limit),
            evidence = { bases = #rows, limit = limit } }
        for i = #rows, limit + 1, -1 do rows[i] = nil end
    end
    if #rows > 0 then return { result = rows, notes = notes } end
    local g = M.graph(store)
    if s.total == 0 then
        if g.frontier.unparsed_files > 0 then
            return { result = {}, absence = 'frontier', absence_why = {
                premise = 'unparsed-files',
                why = ('the extractor recorded no call at all, and %d file(s) never parsed — the external surface is empty because nothing was looked at'):format(g.frontier.unparsed_files),
                evidence = { unparsed_files = g.frontier.unparsed_files } }, notes = notes }
        end
        return { result = {}, absence = 'absent', absence_why = {
            premise = 'no-call-records',
            why = ('%d file(s) parsed and the extractor recorded no call — there is no boundary because nothing calls anything'):format(g.counts.files),
            evidence = { files = g.counts.files } }, notes = notes }
    end
    return { result = {}, absence = 'absent', absence_why = {
        premise = 'every-call-lands-inside',
        why = ('all %d call(s) resolved to a node in this graph or to a stdlib tail — nothing leaves it, so the external surface is genuinely empty'):format(s.total),
        evidence = { total = s.total, resolved = s.resolved } }, notes = notes }
end

-- ── verbs: THE VERSION AXIS (CART-0595) ─────────────────────────────────────
-- portability.lua produces the strongest evidence this tool has about a PORT —
-- not "this name is missing from the target", which can be a fact about a
-- partial artifact, but "the OLD environment held this name and the new one does
-- not", which is a fact about the two environments and survives both artifacts
-- being incomplete in the same way. Until now an agent could not reach any of
-- it: the tail of this file listed portability as skipped for scope.
--
-- ★ THE TWO SURFACES ARE NOT INTERCHANGEABLE, AND THAT IS WHY THERE ARE TWO
-- VERBS RATHER THAN ONE WITH A `surface` ARGUMENT. `portability_move` scores the
-- READ surface (externals.references — every dotted name a function reads and
-- this graph does not define). `portability_move_calls` scores the CALL-derived
-- requirement set. A name that is READ and never CALLED produces no call record
-- at all, so the call surface cannot see a rename of a data global — it answers
-- "0 lost" on exactly the move whose read surface answers with the worklist. An
-- agent that reaches for the wrong one concludes THERE IS NOTHING TO PORT, so
-- the summaries name the mechanism and the weak verb points at the strong one.
--
-- THEY ALSO DIFFER IN CAPABILITY, which is the structural reason a single verb
-- would be wrong. references() re-parses each function on demand (expr.of), so
-- the read diff answers on a THIN INDEX; requires() reads call records, so the
-- call diff must declare `needs_calls` and refuse there. One verb would either
-- refuse the read surface on a thin index for no reason, or hide the split from
-- graph_info's catalogue — and the catalogue is where an agent negotiates.
--
-- ★★ THE ABSENCE TAXONOMY IS THE WHOLE POINT HERE, and four outcomes that a
-- lesser envelope renders as one empty list:
--   absent       lost = 0. A REAL ANSWER: nothing this code reads was removed
--                between these two environments. The move costs nothing here.
--   frontier     no function's expressions were examined at all, so an empty
--                worklist is NO ANSWER rather than a clean bill of health.
--   unavailable  no profile of that name ships. An instrument gap, not a fact
--                about the code — and the shipped roster rides in the evidence.
--   REFUSED      the two profiles cannot be compared (different languages, an
--                INGREDIENT artifact, a profile that cannot adjudicate a dotted
--                name). portability already refuses clearly and its reason is
--                carried VERBATIM rather than being re-worded here, because the
--                sentence names the mechanism and a paraphrase would drift from
--                the one the human report prints.

--- The from/to pair, and the THREE ways it fails BEFORE any diff is attempted.
--- Returns true, or (nil, verb-result) carrying the right one of them.
---
--- WHY THE PROFILE LOOKUP HAPPENS HERE rather than being left to portability:
--- both diff functions report an unknown runtime as an error STRING, in the same
--- channel as "these two cannot be compared". Flattening them into one refusal
--- would render an instrument gap ("we ship no profile for 2.1") identically to
--- a wrong question ("these are different languages"), which is the one thing
--- this envelope exists to prevent.
local function version_pair(args)
    local port = require 'cartograph.portability'
    local pm = require 'cartograph.spec.profile'
    local missing = {}
    for _, rt in ipairs({ args.from, args.to }) do
        if not pm.load(rt) then missing[#missing + 1] = rt end
    end
    if #missing > 0 then
        local roster = port.runtimes()
        -- ★ ON DEMAND (CART-1938): a missing version of a DERIVABLE family is not a dead end — its api artifact can be
        -- distilled from the vendor's own description, into the on-demand directory, and the profile then exists. The
        -- answer OFFERS that, with the command; it never fetches (network is never implicit: tools/apifetch.lua)
        local offers = {}
        for _, m in ipairs(missing) do
            local r, apiname = pm.derive_rule(m)
            if r then
                local sfx = apiname:match('(%w+)$')
                offers[#offers + 1] = { profile = m, api = apiname, ondemand = pm.ONDEMAND,
                    fetch = ('nvim --headless -u NONE -l tools/apifetch.lua <version %s.x, e.g. %s>'):format(
                        sfx:sub(1, 1), sfx:sub(1, 1) .. '.' .. sfx:sub(2)),
                    from_file = ('nvim --headless -u NONE -l tools/factoriodistill.lua <runtime-api.json> %s \'\' %s'):format(sfx, pm.ONDEMAND) }
            end
        end
        return nil, { result = {}, absence = 'unavailable', absence_why = {
            premise = 'no-such-profile',
            why = ('no environment profile named %s ships in this tree, so the move cannot be scored — this is a gap in the INSTRUMENT, not a statement that the port is clean. %d profile(s) ship: %s%s'):format(
                table.concat(vim.tbl_map(function (m) return ('%q'):format(m) end, missing), ' or '),
                #roster, table.concat(roster, ', '),
                #offers > 0 and ('. It can be made ON DEMAND: distil its api artifact (%s) — `offers` has the commands; the fetch contacts the vendor, the local one reads a runtime-api.json you have'):format(
                    table.concat(vim.tbl_map(function (o) return o.api end, offers), ', ')) or ''),
            evidence = { missing = missing, shipped = roster, offers = #offers > 0 and offers or NUL } },
            notes = { { kind = 'ask-the-roster', premise = 'discovery',
                why = 'portability_targets lists every shipped profile with its language, its size and — for the ones that can be no target — WHY, so a from/to pair never has to be guessed at',
                evidence = NUL } } }
    end
    -- A DIFF OF A PROFILE WITH ITSELF is zero by construction, and zero by
    -- construction must not arrive wearing the same clothes as zero by
    -- measurement: `absent` here would read as "this move costs nothing".
    if args.from == args.to then
        return nil, refuse('same-profile',
            ('from and to are both %q, so every status change is zero BY CONSTRUCTION — that is arithmetic, not evidence about a port'):format(args.from),
            'pass two different profiles (portability_targets lists them); a version move is a pair like lua-factorio-11 -> lua-factorio')
    end
    return true
end

--- portability's own refusal, carried through UNFLATTENED. `reason` is its
--- sentence verbatim: it names the MECHANISM (signature-keyed, ingredient,
--- different languages) and the human report prints the same words, so a
--- paraphrase here would be a second copy free to drift from the first.
local function not_comparable(err, from, to)
    return refuse('profiles-not-comparable', err,
        'portability_targets reports which artifacts can answer a NAME question (`kinds.names`) and, for the rest, the mechanism that stops them — pick two that can, of the same language',
        { from = from, to = to })
end

--- The READ SURFACE, memoized on this graph's generation. references() re-parses
--- every function in the corpus (expr.of), so the move verb — which needs both
--- the diff and the coverage counts the diff does not return — would otherwise
--- pay for it twice per call and again on every repeat.
--- ⚠ THE TENTH, AND ITS COMMENT NAMED THE BUG: it said "keyed the way M.graph's
--- memo is, on (store, generation)" — inheriting the vacuous half along with the
--- pattern. `store` is a singleton module table; the tuple was always a single.
--- Now a store field, dropped on a band swap. See M.graph above.
local function refs_of(store)
    local gen = store.generation or 0
    local c = store._refs_doc
    if c and c.gen == gen then return c.refs end
    local refs = require('cartograph.externals').references(store)
    store._refs_doc = { gen = gen, refs = refs }
    return refs
end

--- The coverage note EVERY move answer carries, whatever the outcome. A diff is
--- a statement about the names that WERE examined, and the reader is entitled to
--- how many that was before believing an empty worklist.
local function move_notes(store, extra, to, from)
    local g = M.graph(store)
    local notes = extra or {}
    -- ★ THE TARGET IS OLDER THAN THE TREE (CART-1940): what changed after the target's version is not in this answer
    local tb = to and require('cartograph.portability').target_behind(store, to, from)
    if tb then
        local d = tb.declared
        notes[#notes + 1] = { kind = 'target-older-than-declared', premise = 'version',
            why = ('the target profile %s is %s, but %s declares %s %s: every change after %s is NOT adjudicated here, so this answer is a floor for the port, not its worklist. %s'):format(
                to, tb.target_version, tostring(d.source), tostring(d.scale), tostring(d.raw), tb.target_version,
                not tb.profile and 'No derivation rule names a profile for the declared version.'
                    or tb.available and ('%s describes %s and loads here: pass to = %q.'):format(tb.profile, tb.minor, tb.profile)
                    or ('%s would describe %s and is not here: `%s` distils it on demand (it contacts the vendor), then pass to = %q.'):format(
                        tb.profile, tb.minor, tb.fetch, tb.profile)),
            evidence = { target = to, target_version = tb.target_version, declared = tostring(d.raw),
                declared_in = tostring(d.source), profile = nn(tb.profile), available = tb.available or false,
                fetch = (tb.profile and not tb.available) and tb.fetch or NUL } }
    end
    if g.frontier.unparsed_files > 0 then
        notes[#notes + 1] = { kind = 'not-everything-was-read', premise = 'unparsed-files',
            why = ('%d file(s) in this graph were never parsed (a bundle, a missing grammar, an unreadable file), so nothing they contain is in this diff either way'):format(g.frontier.unparsed_files),
            evidence = { unparsed_files = g.frontier.unparsed_files,
                examples = g.frontier.examples } }
    end
    return notes
end

local function v_portability_targets()
    local port = require 'cartograph.portability'
    local rows = {}
    for _, r in ipairs(port.target_roster()) do
        local k = r.kinds or { names = false, data = false }
        rows[#rows + 1] = { runtime = r.runtime, lang = nn(r.lang),
            size = r.size or 0, measure = nn(r.measure),
            names = k.names or false, data = k.data or false,
            reason = nn(r.reason) }
    end
    table.sort(rows, function (x, y)
        if x.names ~= y.names then return x.names end
        if x.lang ~= y.lang then return tostring(x.lang) < tostring(y.lang) end
        return x.runtime < y.runtime
    end)
    -- THE ROSTER IS A DESCRIPTION OF THE INSTRUMENT, like graph_info's and
    -- census's, and it is never empty: profiles ship with the plugin. What
    -- `targets()` would drop is kept here WITH ITS REASON, because five silently
    -- omitted artifacts is the absence-rendered-as-silence class — a caller must
    -- be able to tell "no profile covers this" from "five were skipped".
    return { result = rows, notes = { { kind = 'a-target-is-not-an-artifact',
        premise = 'capability',
        why = 'every shipped artifact is listed, including the ones that can answer no name question at all — `names` says whether it may be a from/to for portability_move, `data` whether it can answer a prototype question, and `reason` names the mechanism when it can be neither. An artifact that is no target is not a worthless file, it is the wrong key space for this question.',
        evidence = NUL },
        -- (CART-1941: the BNW port bot worked the portability verbs and never found `ports`, the FEDERATE row)
        { kind = 'sites-without-a-target', premise = 'discovery',
            why = 'portability_sites gives each external call site a from -> to verdict. Without a second version, `ports` lists the same population — every call the band left unresolved that its profile disposed, with callee, enclosing function and 1-based file:line — on a host started with `--profile <runtime> --no-profile-mint` (a minting host answers `absent`: none is left as a port)',
            evidence = { verb = 'ports' } } } }
end

local function v_portability_move(store, args)
    local port = require 'cartograph.portability'
    local pre, bad = version_pair(args)
    if not pre then return bad end
    local res, err = port.reference_diff(store, args.from, args.to)
    if not res then return not_comparable(err, args.from, args.to) end

    local refs = refs_of(store)
    local subject = { from = res.from, to = res.to, surface = 'reads',
        lost = #res.lost, gained = #res.gained, kept = res.kept,
        neither = res.neither, functions_examined = refs.analysed or 0 }
    local notes = move_notes(store, { { kind = 'this-is-the-read-surface',
        premise = 'surface',
        why = 'these are names a function — or a file\'s MODULE-LEVEL code: a top-level local, a registration key (CART-2316) — READS and this graph does not define, scored under both profiles. The CALL surface is a different population and a weaker one for a version move: a name that is read and never invoked produces no call record, so portability_move_calls cannot see a data-global rename at all.',
        evidence = { analysed = refs.analysed or 0, modules = refs.modules or 0, unmodelled = refs.unmodelled or 0,
            withheld = refs.withheld or 0, names_scored = refs.total or 0 } } }, args.to, args.from)
    if #res.gained > 0 then
        -- GAINED IS NOT LOST, and it is not silence either. It rides as a note
        -- rather than as a row because the RESULT of this verb is the port
        -- WORKLIST: a name the new environment adds is context for the move, not
        -- work in it, and mixing the two would mean an empty worklist could
        -- never be reported as such.
        local names = {}
        for i = 1, math.min(15, #res.gained) do
            names[#names + 1] = { name = res.gained[i].name, reads = res.gained[i].reads,
                now = res.gained[i].now, file = res.gained[i].file }
        end
        notes[#notes + 1] = { kind = 'gained', premise = 'direction',
            why = ('%d name(s) the NEW environment holds and the old did not — already-migrated code, or a name that moved here. Reverse `from` and `to` to make these the worklist.'):format(#res.gained),
            evidence = { gained = #res.gained, names = names } }
    end
    if (refs.withheld or 0) > 0 then
        notes[#notes + 1] = { kind = 'withheld', premise = 'binder',
            why = ('%d name(s) were WITHHELD from the read surface: their root is touched in only one function, where a loop-bound local is indistinguishable from a global until per-language binder nodes are specified'):format(refs.withheld),
            evidence = { withheld = refs.withheld } }
    end

    local rows = {}
    local cap = math.max(1, math.floor(tonumber(args.limit) or 100))
    local lost_set = res.lost -- the UNCLIPPED measurement; `rows` is the presentation
    for _, e in ipairs(res.lost) do
        rows[#rows + 1] = { name = e.name, reads = e.reads, was = nn(e.was),
            file = nn(e.file), files = e.files or {} }
    end
    -- ★ THE MEMBER SURFACE (CART-1952): a member READ or WRITTEN on a receiver — `ent.fluidbox`, `ent.active = false` —
    -- by its name across every class of both versions; rows carry `surface` (member-read / member-write) and `verdict`
    local mrows, mwhy = port.member_findings(store, args.from, args.to)
    for _, r in ipairs(mrows) do
        rows[#rows + 1] = { name = r.name, member = r.member, surface = r.surface, verdict = r.verdict,
            reads = r.reads or NUL, writes = r.writes or NUL, classes = r.classes or {}, files = r.files or {} }
    end
    subject.members_lost = #mrows
    notes[#notes + 1] = { kind = 'member-surface', premise = 'class-space',
        why = ('%d member read(s) / write(s) on a receiver the move breaks — adjudicated by the MEMBER NAME across every class of both versions, no receiver typing: a read of a member no target class has, a write to an attribute no target class lets be written (write-removed: still readable) or only some do (write-moved)%s'):format(#mrows,
            mwhy and ('. ' .. mwhy) or ''),
        evidence = { members = #mrows } }
    if #rows > cap then
        notes[#notes + 1] = { kind = 'clipped',
            why = ('%d name(s) lost, %d returned — raise `limit` to see the rest'):format(#rows, cap),
            evidence = { lost = #rows, limit = cap } }
        for i = #rows, cap + 1, -1 do rows[i] = nil end
    end
    -- ★ THE ANSWER PATH IS CHOSEN BY THE MEASUREMENT, NOT THE PRESENTATION.
    -- `rows` has just been CLIPPED to `limit`. Branching on #rows made a real
    -- worklist render as `absence='absent'` — "the move loses nothing this code
    -- reads" — whenever the caller passed limit=0, while subject.lost still said
    -- 10. The envelope contradicted itself and the invariant did not catch it,
    -- because it checks that an empty result NAMES an absence, not that the
    -- absence is TRUE. Two guards, deliberately redundant: cap can never clip to
    -- nothing, and the branch reads the unclipped set so the two cannot diverge
    -- again if the clamp is ever removed.
    if #lost_set > 0 or #mrows > 0 then return { subject = subject, result = rows, notes = notes } end

    -- NOTHING WAS EXAMINED is not the same claim as NOTHING WAS LOST. The read
    -- surface is built by re-parsing each function; if none was analysed there is
    -- no population to have lost anything FROM, and calling that `absent` would
    -- turn "no answer" into a clean bill of health.
    if (refs.analysed or 0) == 0 and (refs.modules or 0) == 0 then -- (a file's module-level code is examined too: CART-2316)
        local langs = {}
        for l, k in pairs(refs.unmodelled_langs or {}) do langs[#langs + 1] = ('%s (%d)'):format(l, k) end
        table.sort(langs)
        return { subject = subject, result = {}, absence = 'frontier', absence_why = {
            premise = 'no-function-examined',
            why = ('not one function\'s expressions were examined%s, so this empty worklist is NO ANSWER rather than a clean move — the diff had no read surface to score'):format(
                #langs > 0 and (' (%d not modelled: %s)'):format(refs.unmodelled or 0, table.concat(langs, ', ')) or ''),
            evidence = { analysed = 0, unmodelled = refs.unmodelled or 0,
                unmodelled_langs = langs,
                unparsed_files = M.graph(store).frontier.unparsed_files } },
            notes = notes }
    end
    if (refs.total or 0) == 0 then
        return { subject = subject, result = {}, absence = 'absent', absence_why = {
            premise = 'no-external-reads',
            why = ('%d function(s) were examined and none holds a qualified read of a name this graph does not define — there is no external read surface to move, so the move costs nothing HERE'):format(refs.analysed),
            evidence = { analysed = refs.analysed } }, notes = notes }
    end
    return { subject = subject, result = {}, absence = 'absent', absence_why = {
        premise = 'no-name-lost',
        why = ('%d name(s) were scored under both profiles and not one is present in %s and absent from %s — %d held by both, %d by neither, %d NEW in the target. This is a real answer: the move loses nothing this code reads.'):format(
            refs.total, res.from, res.to, res.kept, res.neither, #res.gained),
        evidence = { scored = refs.total, kept = res.kept, neither = res.neither,
            gained = #res.gained } }, notes = notes }
end

local function v_portability_move_calls(store, args)
    local port = require 'cartograph.portability'
    local pre, bad = version_pair(args)
    if not pre then return bad end
    local res, err = port.diff(store, args.from, args.to)
    if not res then return not_comparable(err, args.from, args.to) end

    local req = port.requires(store)
    local subject = { from = res.from, to = res.to, surface = 'calls',
        lost = #res.lost, gained = #res.gained, kept = res.kept,
        neither = res.neither, size_from = res.size_from, size_to = res.size_to }
    -- THE MANDATORY CAVEAT. It is not a hedge about precision: it is the
    -- population. This verb can be RIGHT and USELESS on a version move, and an
    -- agent reading `lost: 0` off it must be told which question it answered.
    local notes = move_notes(store, { { kind = 'this-is-the-call-surface',
        premise = 'surface',
        why = 'these are names this code CALLS and does not define. A name that is READ and never invoked produces no call record, so a renamed data global (the largest mechanical item in most version ports) is invisible here whatever this answer says. portability_move scores the READ surface and is the stronger question for a version move.',
        evidence = { requirement_names = req.total } } }, args.to, args.from)
    notes[#notes + 1] = { kind = 'profile-weight', premise = 'artifact-size',
        why = ('the two profiles claim %d and %d symbols — a thin target inflates "lost", and a verdict against a small artifact is worth less than one against a large one'):format(
            res.size_from or 0, res.size_to or 0),
        evidence = { size_from = res.size_from or 0, size_to = res.size_to or 0 } }
    if #res.gained > 0 then
        local names = {}
        for i = 1, math.min(15, #res.gained) do
            names[#names + 1] = { name = res.gained[i].name, calls = res.gained[i].calls }
        end
        notes[#notes + 1] = { kind = 'gained', premise = 'direction',
            why = ('%d called name(s) the NEW environment holds and the old did not'):format(#res.gained),
            evidence = { gained = #res.gained, names = names } }
    end

    local rows = {}
    local cap = math.max(1, math.floor(tonumber(args.limit) or 100))
    local lost_set = res.lost -- the UNCLIPPED measurement; `rows` is the presentation
    for _, e in ipairs(res.lost) do
        rows[#rows + 1] = { name = e.name, calls = e.calls, was = nn(e.why),
            file = nn(e.file), files = e.files or {} }
    end
    -- DATA-STAGE LUALIB ROWS (CART-0651 (b)): neither profile holds these names, so
    -- the profile diff cannot see them; the target's distilled data-stage lualib
    -- calls them porting work. `lualib` carries the verdict and the evidence.
    local lualib_lost = res.lualib_lost or {}
    subject.lualib_lost = #lualib_lost
    for _, e in ipairs(lualib_lost) do
        rows[#rows + 1] = { name = e.name, calls = e.calls, was = NUL,
            file = nn(e.file), files = e.files or {},
            lualib = { verdict = e.verdict, evidence = e.evidence } }
    end
    if #rows > cap then
        notes[#notes + 1] = { kind = 'clipped',
            why = ('%d name(s) lost, %d returned — raise `limit` to see the rest'):format(#rows, cap),
            evidence = { lost = #rows, limit = cap } }
        for i = #rows, cap + 1, -1 do rows[i] = nil end
    end
    -- ★ THE ANSWER PATH IS CHOSEN BY THE MEASUREMENT, NOT THE PRESENTATION.
    -- `rows` has just been CLIPPED to `limit`. Branching on #rows made a real
    -- worklist render as `absence='absent'` — "the move loses nothing this code
    -- reads" — whenever the caller passed limit=0, while subject.lost still said
    -- 10. The envelope contradicted itself and the invariant did not catch it,
    -- because it checks that an empty result NAMES an absence, not that the
    -- absence is TRUE. Two guards, deliberately redundant: cap can never clip to
    -- nothing, and the branch reads the unclipped set so the two cannot diverge
    -- again if the clamp is ever removed.
    if #lost_set > 0 or #lualib_lost > 0 then
        return { subject = subject, result = rows, notes = notes }
    end
    if (req.total or 0) == 0 then
        return { subject = subject, result = {}, absence = 'absent', absence_why = {
            premise = 'no-external-call-surface',
            why = 'this graph records no call that leaves it, so there is no requirement set to move — every call resolved inside the corpus or to a stdlib tail',
            evidence = { requirement_names = 0 } }, notes = notes }
    end
    return { subject = subject, result = {}, absence = 'absent', absence_why = {
        premise = 'no-called-name-lost',
        why = ('%d called name(s) were scored under both profiles and not one is present in %s and absent from %s. READ THIS WITH ITS SURFACE: a 0 here is routine on a version move even when the port is large, because the names that change are read, never called — ask portability_move before concluding there is nothing to do.'):format(
            req.total, res.from, res.to),
        evidence = { requirement_names = req.total, kept = res.kept,
            neither = res.neither } }, notes = notes }
end

-- ── verb: portability_sites (CART-1951) ──────────────────────────────────────
-- The BNW 2.1 port bot: `ports` listed 502 external call sites with file and line, and the break sites were among them
-- with NO VERDICT, so "what to change" took a second pass by hand. This is the join: every external call SITE (the one
-- population externals.site defines — the call surface portability's requirement set is built from) with the move's
-- verdict for its NAME under both profiles (portability.audits, behind the same fences as the move verbs):
--   lost             the old environment holds the name, the new one does not (or the target's data-stage lualib
--                    removed it) — porting work at this site
--   moved            lost, AND correspond pairs it with exactly one new form (`to`: a root rename / a member move)
--   kept             both hold it
--   gained           only the new one does (already-migrated code)
--   not-adjudicable  neither profile can say — `reason` is the target audit's (receiver-class-present: a method on an
--                    object whose class both versions have, which the name diff cannot score yet)
-- ⚠ THE VERDICT IS THE NAME'S, and every site of a name shares it: the profiles answer per name. ⚠ KEPT MEANS THE NAME
-- IS KEPT, not that the call still works — a changed signature (the get/set_quick_bar_slot `page` argument) and a changed
-- behaviour are not measured; a note says so on every answer.
local SITE_VERDICTS = { 'lost', 'moved', 'kept', 'gained', 'not-adjudicable', 'signature-changed' }
-- (a NAME's verdicts; `signature-changed` is a SITE's: one name's sites can differ by their argument count)
local NAME_VERDICTS = { 'lost', 'moved', 'kept', 'gained', 'not-adjudicable' }
local function v_portability_sites(store, args)
    local port, ext = require 'cartograph.portability', require 'cartograph.externals'
    local pre, bad = version_pair(args)
    if not pre then return bad end
    local only
    if args.file and args.file ~= '' then
        local f, why, hits = resolve_file(store, args.file)
        if not f then return unknown_file(store, args.file, why, hits, 'file') end
        only = f
    end
    local want = (args.verdict and args.verdict ~= '') and args.verdict or nil
    if want and not vim.tbl_contains(SITE_VERDICTS, want) then
        return nil, ('portability_sites: verdict must be one of %s'):format(table.concat(SITE_VERDICTS, ' | '))
    end
    local a, b = port.audits(store, args.from, args.to)
    if not a then return not_comparable(b, args.from, args.to) end
    local ea, eb = {}, {}
    for _, e in ipairs(a.entries) do ea[e.name] = e end
    for _, e in ipairs(b.entries) do eb[e.name] = e end
    -- the verdict of each NAME, once
    local lost, verdict = {}, {}
    for name, x in pairs(ea) do
        local y = eb[name] or {}
        if x.provided and y.provided then verdict[name] = 'kept'
        elseif x.provided then verdict[name] = 'lost'; lost[#lost + 1] = { name = name, reads = x.calls }
        elseif y.provided then verdict[name] = 'gained'
        elseif y.reason == 'lualib-removed' or y.reason == 'lualib-absent' then verdict[name] = 'lost'
        else verdict[name] = 'not-adjudicable' end
    end
    table.sort(lost, function (p, q) return p.name < q.name end)
    local newform = {}
    if #lost > 0 then
        local cr = port.correspond(args.from, args.to, lost)
        for _, r in ipairs(cr and cr.rows or {}) do
            if r.to then newform[r.name] = r; verdict[r.name] = 'moved' end
        end
    end
    -- ★ A METHOD ON AN OBJECT, BY ITS NAME (CART-1939). The profiles adjudicate `<global>.<member>`; `player.teleport`
    -- is a member of whatever `player` is, so the name diff says not-adjudicable. Without typing the receiver, the
    -- METHOD NAME is checked against EVERY class of both versions (class_space_name): no class in the target declares
    -- it -> lost (sound: no receiver could reach it); every class that declared it still does -> kept (sound: any
    -- receiver that worked still works); it left SOME classes -> member-moved, still not adjudicable (which class the
    -- receiver is decides it). Weaker evidence than a profile verdict, and every such row says so: confidence
    -- `member-name`, not `profile`.
    -- (and a name the AUDIT already sent through the class space — it does for an untyped receiver when the tree
    -- declares its version — is decided again HERE, between this move's own two versions: the audit's origin is the
    -- tree's declared one, which need not be `from`, and its member-removed must not fall into `not-adjudicable`)
    local REFINABLE = { ['receiver-typed'] = true, ['receiver-ambiguous'] = true, ['receiver-class-present'] = true,
        ['receiver-class-chain'] = true, ['receiver-nearmiss'] = true, ['receiver-nomatch'] = true,
        ['member-removed'] = true, ['member-supplied'] = true, ['member-moved'] = true, ['not-a-runtime-member'] = true }
    local bymember, refined = {}, { removed = 0, supplied = 0, moved = 0, not_member = 0 }
    local fs, tsp, cmeta = port.class_spaces(args.from, args.to)
    if fs then
        for name, v in pairs(verdict) do
            local why = (eb[name] or ea[name] or {}).reason
            if v == 'not-adjudicable' and REFINABLE[why] then
                local cv, cd = port.class_space_name(fs, tsp, name)
                if cv then
                    bymember[name] = { verdict = cv, member = cd.member, classes = cd.lost_classes or cd.from_classes }
                    if cv == 'member-removed' then verdict[name] = 'lost'; refined.removed = refined.removed + 1
                    elseif cv == 'member-supplied' then verdict[name] = 'kept'; refined.supplied = refined.supplied + 1
                    elseif cv == 'member-moved' then refined.moved = refined.moved + 1
                    else refined.not_member = refined.not_member + 1 end
                end
            end
        end
    end
    local P, atr, callrec = require 'cartograph.pos', require 'cartograph.at', require 'cartograph.callrec'
    local rows, total, by_site, names = {}, 0, {}, {}
    for _, v in ipairs(SITE_VERDICTS) do by_site[v] = 0 end
    for _, v in ipairs(NAME_VERDICTS) do names[v] = 0 end
    for name, v in pairs(verdict) do names[v] = names[v] + 1 end
    -- ★ A KEPT NAME WITH A NEW SIGNATURE (CART-1934): the api artifacts carry every class method's parameters in call
    -- order, so a kept METHOD is compared between the two versions — on the global's class for `<global>.<method>`,
    -- on the receiver's class when the audit typed it, else on EVERY class that declares it, which must all agree (a
    -- disagreement decides nothing). A changed signature is checked against each SITE's argument count: `breaks`
    -- (fits the old parameters, not the new), `shifted` (a written position now names another parameter), `fits`
    -- (still a valid call: the site stays kept), `unknown` (a table argument, or an unknowable count)
    local pm = require 'cartograph.spec.profile'
    local artA, artB = cmeta and pm.load(cmeta.from), cmeta and pm.load(cmeta.to)
    local have_sigs = artA and artB and artA.params and artB.params and true or false
    local sigmemo, sigs = {}, { names = 0, compatible = 0, ambiguous = 0, by_arity = { breaks = 0, shifted = 0, fits = 0, unknown = 0 } }
    local function signature_of(name)
        if sigmemo[name] ~= nil then return sigmemo[name] or nil end
        sigmemo[name] = false
        if not have_sigs or verdict[name] ~= 'kept' then return nil end
        local root, m = name:match('^([%w_]+)[.:]([%w_]+)$')
        if not root then m = name:match('[.:]([%w_]+)$') end
        if not m then return nil end
        local classes = {}
        local g = root and (artA.global2class or {})[root]
        local rcv = (eb[name] or {}).receiver
        if g then classes = { g }
        elseif type(rcv) == 'table' and rcv.class and rcv.outcome == 'determined' then classes = { rcv.class }
        -- every declaring class ONLY for a name decided by its member name: a name a PROFILE kept whose root is no
        -- api global (`string.find`, the language's own library) is not a method of any of these classes
        elseif bymember[name] and fs and fs[m] then for cname in pairs(fs[m]) do classes[#classes + 1] = cname end end
        table.sort(classes)
        local pick, key
        for _, cname in ipairs(classes) do
            local pa, pb = port.method_params(artA, cname, m), port.method_params(artB, cname, m)
            if pa and pb then
                local k = port.render_params(pa) .. ' -> ' .. port.render_params(pb)
                if key and k ~= key then sigs.ambiguous = sigs.ambiguous + 1; return nil end
                key, pick = k, { pa = pa, pb = pb }
            end
        end
        if not pick then return nil end
        local sv, sd = port.signature_verdict(pick.pa, pick.pb)
        if sv ~= 'signature-changed' then return nil end
        -- a COMPATIBLE change (only optional parameters / keys added) breaks no call that fit before: counted, not a finding
        if sd.compatible then sigs.compatible = sigs.compatible + 1; return nil end
        sd.pa, sd.pb = pick.pa, pick.pb
        sigs.names = sigs.names + 1
        sigmemo[name] = sd
        return sd
    end
    for _, c in callrec.each(store.data) do
        local base, member = ext.site(c)
        if base then
            local name = member and (base .. '.' .. member) or base
            local v = verdict[name] or 'not-adjudicable'
            local sd, fit, fitwhy = signature_of(name), nil, nil
            if sd then
                fit, fitwhy = port.arity_fit(sd.pa, sd.pb, port.call_nargs(c))
                sigs.by_arity[fit] = sigs.by_arity[fit] + 1
                -- only a call PROVEN not to fit is a port site; `unknown` stays kept with its arity said (1.1's
                -- find_entities_filtered{…} -> 2.0's one EntitySearchFilters table is the same call, which the parameter
                -- lists alone cannot tell)
                if fit == 'breaks' or fit == 'shifted' then v = 'signature-changed' end
            end
            total = total + 1
            by_site[v] = by_site[v] + 1
            local file = callrec.file(c)
            if (not only or file == only) and (not want or want == v) then
                local line, col = callrec.line(c), nil
                if c.at and file then
                    local l0, c0 = atr.sl(c.at), atr.sc(c.at)
                    local q = P.to(P.new(l0, c0, 'GRAPH'), 'AGENT', line_text(store, file, l0 + 1))
                    line, col = l0 + 1, q and q.col or nil
                elseif type(line) == 'number' then line = line + 1 end
                local y = eb[name] or ea[name] or {}
                local mv = bymember[name]
                local reason = (v ~= 'kept' and v ~= 'gained') and nn(y.reason) or NUL
                if mv and mv.verdict ~= 'not-a-runtime-member' then reason = mv.verdict end
                rows[#rows + 1] = { file = nn(file), line = nn(line), col = nn(col), fn = nn(callrec.fn(c)),
                    callee = nn(callrec.callee(c)), full = nn(callrec.full(c)), name = name, verdict = v,
                    reason = (v == 'kept' and not mv) and NUL or reason,
                    confidence = (mv and mv.verdict ~= 'not-a-runtime-member') and 'member-name'
                        or (v ~= 'not-adjudicable' and 'profile' or NUL),
                    member = mv and mv.member or NUL, classes = mv and mv.classes or NUL,
                    to = newform[name] and newform[name].to or NUL,
                    basis = newform[name] and newform[name].basis or NUL,
                    signature = sd and { from = sd.from, to = sd.to, added = sd.added, removed = sd.removed } or NUL,
                    arity = fit or NUL, arity_why = nn(fitwhy) }
            end
        end
    end
    table.sort(rows, function (p, q)
        if p.file ~= q.file then return tostring(p.file) < tostring(q.file) end
        if p.line ~= q.line then return (tonumber(p.line) or 0) < (tonumber(q.line) or 0) end
        return (tonumber(p.col) or 0) < (tonumber(q.col) or 0)
    end)
    local subject = { from = a.runtime, to = b.runtime, sites = total, by_site = by_site, names = names,
        -- (CART-1939) names a profile could not adjudicate, decided by the METHOD NAME against both class spaces
        refined = refined, class_tables = cmeta or NUL,
        -- (CART-1934) kept METHOD names whose parameters changed, and their sites by argument fit
        signatures = have_sigs and sigs or NUL }
    local not_measured = have_sigs and { 'behaviour-changed' } or { 'signature-changed', 'behaviour-changed' }
    local notes = move_notes(store, { { kind = 'verdict-is-the-names', premise = 'granularity',
        why = have_sigs
            and 'the profiles answer per NAME: every site of a name carries that name\'s verdict — except `signature-changed`, a SITE\'s: a kept method whose parameters changed, at a site whose argument count breaks or shifts against them (a site that still fits, or whose fit is `unknown` — a table argument — stays `kept` with `arity` said). A changed BEHAVIOUR is not measured'
            or 'the profiles answer per NAME: every site of a name carries that name\'s verdict. `kept` means the NAME is kept, not that the call still works — the api artifacts carry no parameter lists here, so a changed SIGNATURE is not measured, nor a changed BEHAVIOUR',
        evidence = { not_measured = not_measured } } }, args.to, args.from)
    if not fs then
        notes[#notes + 1] = { kind = 'no-member-check', premise = 'class-space',
            why = ('a method on an object was NOT checked by name against the two versions\' classes: %s'):format(tostring(tsp)),
            evidence = NUL }
    elseif refined.removed + refined.supplied + refined.moved > 0 then
        notes[#notes + 1] = { kind = 'member-name', premise = 'class-space',
            why = ('%d method name(s) on objects decided by NAME against every class of %s and %s (confidence `member-name`): %d removed from every class (lost), %d still on every class that had it (kept), %d moved off some classes (not adjudicable: the receiver\'s class decides). Kept still says nothing of the signature'):format(
                refined.removed + refined.supplied + refined.moved, tostring(cmeta.from_version), tostring(cmeta.to_version),
                refined.removed, refined.supplied, refined.moved),
            evidence = refined }
    end
    if names['not-adjudicable'] > 0 then
        notes[#notes + 1] = { kind = 'not-adjudicable', premise = 'receiver',
            why = ('%d name(s) at %d site(s) nothing here could score — a method that left only SOME classes (`member-moved`: the receiver\'s class decides), a name no class of either version declares (a project field), or a bare name: `reason` says which. They are NOT cleared'):format(names['not-adjudicable'], by_site['not-adjudicable']),
            evidence = { names = names['not-adjudicable'], sites = by_site['not-adjudicable'] } }
    end
    -- the absence is decided on the UNFILTERED, UNCLIPPED population, the narrowing second
    if total == 0 then
        return { subject = subject, result = {}, absence = 'absent', absence_why = { premise = 'no-external-site',
            why = 'no call in this graph leaves it (every call resolved inside, or was refused) — there is no external site to port',
            evidence = NUL }, notes = notes }
    end
    if #rows == 0 then
        return { subject = subject, result = {}, absence = 'absent', absence_why = { premise = 'no-match',
            why = ('%d external site(s), none %s'):format(total,
                table.concat(vim.tbl_filter(function (x) return x end, {
                    only and ('in ' .. only) or false, want and ('with verdict ' .. want) or false }), ' and ')),
            evidence = { sites = total, by_site = by_site } }, notes = notes }
    end
    local limit = math.max(1, math.floor(tonumber(args.limit) or 200))
    if #rows > limit then
        notes[#notes + 1] = { kind = 'clipped', why = ('%d site(s), %d returned — raise `limit`, or narrow by `file` / `verdict`'):format(#rows, limit),
            evidence = { total = #rows, limit = limit } }
        for i = #rows, limit + 1, -1 do rows[i] = nil end
    end
    return { subject = subject, result = rows, notes = notes }
end

-- ── PHASE 3: THE WRITE AXIS (CART-0146) ─────────────────────────────────────
-- plan → preview → apply, plus the journal, over the two families the design
-- already called agent-shaped: moveapply (move / extract-module) and optapply
-- (cse / localize / hoist / pre).
--
-- ★ THE ORDER THE VERBS WERE BUILT IN IS THE ORDER THEY MAY BE TRUSTED IN, and
-- the ticket fixed it: plan and preview WRITE NOTHING, so they ship first and are
-- useful alone (propose a refactor, show a human the diff, no apply capability in
-- existence). journal.list/get come second — read the history before being able
-- to add to it. apply and undo come LAST.
--
-- ── WHY THERE IS A PLAN HANDLE AND NOT A PLAN DOCUMENT ──────────────────────
-- A plan carries `edit_of`, a CLOSURE (txn.lua's plan protocol, CART-0375). It
-- cannot cross a wire, and re-deriving it from a JSON copy would mean two
-- implementations of the same edit — the exact seam where a preview stops
-- describing the apply. So the plan STAYS IN THIS PROCESS and the caller holds an
-- opaque id. Three consequences, all deliberate:
--   * the handle is SESSION-scoped, like `id` and unlike `ref`. It dies with the
--     server and it dies with the generation it was planned against.
--   * `txn_preview` re-checks the generation ITSELF. txn.dryrun does not (only
--     txn.delta and txn.verify do), so a stale plan would otherwise diff today's
--     disk against yesterday's offsets and print a confident, wrong patch.
--   * the registry is CAPPED. A server that runs for a week must not accumulate
--     every plan anyone ever proposed; the oldest are dropped and an evicted id
--     refuses by name rather than resolving to something else.
--
-- ── A CAVEAT-RESOLVE IS AN ANSWER ON THE READ SIDE AND A REFUSAL ON THIS ONE ─
-- refs.resolve can land WITH a caveat: the witness drifted (the body changed),
-- the definition appears renamed, or it was matched by ordinal. Phase 2 rides
-- those as a `ref-caveat` NOTE, because a wrong answer is recoverable. Here they
-- REFUSE (rule `ref-caveat`), and the argument is not caution for its own sake —
-- txn.verify's ref rung ALREADY refuses on any resolve note (`if not rid or
-- rid ~= spec.id or note`). Planning on a caveat therefore builds a plan that can
-- only ever refuse at the last rung. Refusing at ADDRESS time surfaces the same
-- inherited decision at the point the caller can still do something about it.
--
-- ── WHAT IS *NOT* RELAXED ───────────────────────────────────────────────────
-- Nothing here re-implements the refusal ladder. `txn_apply` calls the FAMILY's
-- own apply — moveapply.apply / optapply.apply — so generation match, refs
-- resolving witness-clean, stamp CAS and no-dirty-buffers keep their single home
-- in txn.verify, and optapply's span-CAS and parse checks come along as the guards it
-- declares (CART-0982: they are `plan.guards`, not this verb's private code)
-- for free. The families report their refusals as PROSE; that prose is carried
-- VERBATIM under one rule (`apply-refused`) and is never parsed back into a
-- taxonomy — scraping a message is the latent break phase 2 refused to ship.

-- family -> the verb that mints it, so a saved recipe can re-invoke the right one
local VERB_OF_FAMILY = {
    move = 'txn_plan_moveset', optimize = 'txn_plan_optimize',
    declare = 'txn_plan_declare', annotate = 'txn_plan_annotate',
    ['extract-family'] = 'txn_plan_extract_family',
    ['clone-merge'] = 'txn_plan_clonemerge',
    ['inline-helper'] = 'txn_plan_invert',
    replace = 'txn_plan_replace',
    propagate = 'txn_plan_propagate',
    text = 'txn_plan_text', -- (a line range of ANY text file under the root, CART-1931)
}

--- ★ EXPORTED FOR THE APPLYABILITY SWEEP (CART-0982). The fence that catches a planner
--- shipped without an apply path can only be total if it enumerates the families from
--- the same table the router does — a hand-kept case list in the test is one more copy
--- of the relation, and keeping copies in step is the thing this arc is removing.
M._families = VERB_OF_FAMILY

--- ★ EVERY VERB THAT MINTS A PLAN (CART-1923): each family's own planner, and a verb whose entry declares `mints = <family>`
--- — a plan OF that family by another invocation (txn_plan_transplant derives a replacement: a `replace` plan, its own
--- arguments). The set a recipe may replay and the producers of a plan handle, DERIVED from the two declarations.
--- -> sorted list of verb names
function M.planners()
    local set = {}
    for _, v in pairs(VERB_OF_FAMILY) do set[v] = true end
    for name, v in pairs(M.VERBS or {}) do if v.mints then set[name] = true end end
    local out = {}
    for v in pairs(set) do out[#out + 1] = v end
    table.sort(out)
    return out
end

local PLAN_CAP = 16

-- CART-1986: what a refusal about a HELD plan can name precisely — the band that serves the plan's root (when this host
-- has one) and the planner that minted it (the invocation stash_plan recorded), before the class's generic producers
local function band_row(root)
    local bn = root and session.by_root and session.by_root(root)
    return bn and { kind = 'band', role = 'value', name = bn, change = 'pass', why = 'pass it as `band`: it serves that root' } or nil
end
local function plan_site_rows(e)
    local rows = {}
    local b = band_row(e.root)
    if b then rows[#rows + 1] = b end
    local mv = e.invocation and e.invocation.verb
    if mv then rows[#rows + 1] = { kind = 'verb', role = 'producer', name = mv, supplies = 'plan',
        why = 'the planner that minted this plan: call it again for a fresh handle' } end
    return rows
end
M._plans = {}
M._applied = {} -- journal ids THIS host applied (txn_apply); a bare txn_undo notes when it pops another's (CART-1917)
local plan_seq = 0

--- Hold a freshly built plan and hand back its opaque id.
local function stash_plan(store, plan, family, invocation)
    plan_seq = plan_seq + 1
    local id = ('plan-%d'):format(plan_seq)
    M._plans[id] = { id = id, seq = plan_seq, plan = plan, family = family,
        -- ★ THE INVOCATION THAT PRODUCED IT — what makes the plan RE-DERIVABLE.
        -- The plan itself cannot leave this process (it carries `edit_of`, a
        -- closure; `vim.json.encode` refuses it by name), so the artifact that
        -- crosses a boundary is the ASKING, not the answer. schema.lua said so
        -- before this was built: a RECIPE "is NOT a list of plans ... AN
        -- INVOCATION SURVIVES A GENERATION BUMP; A PLAN DOES NOT".
        invocation = invocation,
        gen = plan.generation or store.generation or 0,
        root = (store.data or {}).root, previewed = false }
    local live = {}
    for _, e in pairs(M._plans) do live[#live + 1] = e end
    if #live > PLAN_CAP then
        table.sort(live, function (a, b) return a.seq < b.seq end)
        for i = 1, #live - PLAN_CAP do M._plans[live[i].id] = nil end
    end
    return id
end

--- Look a handle up. Returns (entry) or (nil, refusal). THE THREE WAYS A HANDLE
--- FAILS ARE THREE DIFFERENT RULES because the caller's next move differs: an
--- unknown id means re-plan from scratch, a stale one means the graph moved under
--- it, and a foreign one means this is not even the right project.
local function held_plan(store, id)
    local e = M._plans[id]
    if not e then
        return nil, refuse('unknown-plan',
            ('no plan %q is held by this host — a plan handle is SESSION-scoped (it dies with the server) and only the %d most recent are kept'):format(tostring(id), PLAN_CAP),
            'call txn_plan_moveset / txn_plan_optimize again and use the `plan` id from its `subject`')
    end
    if e.root ~= (store.data or {}).root then
        return nil, refuse('foreign-plan',
            ('plan %s was built against %s, and this host serves %s'):format(id, tostring(e.root), tostring((store.data or {}).root)),
            'plan against the graph you mean to edit', { candidates = plan_site_rows(e) })
    end
    if e.gen ~= (store.generation or 0) then
        return nil, refuse('stale-plan',
            ('plan %s was computed against generation %d and this graph is at %d — every line offset in it may have moved'):format(id, e.gen, store.generation or 0),
            'call the same txn_plan_* verb again against the current graph, preview the new plan, then apply that one',
            { candidates = plan_site_rows(e) })
    end
    return e
end

--- refs on the WRITE side. See the section comment: a caveat REFUSES here.
local function resolve_write_ref(store, ref)
    local id, why, tail = resolve_ref_honest(store, ref)
    if not id then return nil, why end
    if why then
        return nil, refuse('ref-caveat',
            ('the ref %s::%s (%s) resolved only WITH A CAVEAT — %s — and a write is not planned on a handle that is merely probable: txn.verify refuses on the same caveat at apply time, so this plan could only ever fail at its last rung'):format(
                tostring(ref.file), tostring(ref.name), tostring(ref.kind), why),
            'take a fresh `ref` from a node_find / node_at row against the CURRENT graph and plan again; if you have checked the drift yourself, address by `node` id instead — passing an id asserts you looked',
            { why = why, candidates = tail and ref_rows(store, { id }) or nil })
    end
    return id
end

--- the node a write verb is about. Identical addressing to subject_node except
--- for the caveat rule, which is the whole point of having a second function.
local function write_subject(store, args)
    if args.ref ~= nil and args.ref ~= NUL then
        local id, bad = resolve_write_ref(store, args.ref)
        if not id then return nil, bad end
        local n = store.node(id)
        if not n then return nil, stale_ref(args.ref, 'missing') end
        return n
    end
    return subject_node(store, args)
end

--- THE LEDGER, ON EVERY PLAN ANSWER (the ticket: "keep `declined` in every
--- result"). It rides as a NOTE rather than a new envelope field, because the
--- envelope is phase 1's contract and a per-verb field would make it per-verb.
--- The field is present even when it is EMPTY: a caller must never have to guess
--- whether nothing was declined or the ledger was simply not filled in.
---
--- THE TWO FAMILIES SPELL IT DIFFERENTLY AND THIS SAYS SO. optapply keeps a
--- `declined` list of {line, what, reason, class}; moveapply keeps `hazards`,
--- strings naming what it will NOT rewrite. Both are "the part of the job this
--- plan is not doing", and flattening one into the other would misreport which
--- question was asked.
local function ledger_notes(plan)
    local out = {}
    local dec = plan.declined
    out[#out + 1] = { kind = 'declined', premise = 'per-site refusal ledger',
        why = dec == nil
            and ('%s keeps no per-site `declined` ledger — what it will not rewrite rides in `hazards` (the note below). The field is present and empty so its absence is never ambiguous.'):format(tostring(plan.verb))
            or (#dec == 0
                and 'nothing was declined: every candidate this verb considered is in the plan'
                or ('%d site(s) were considered and DECLINED, each carrying the premise that stopped it'):format(#dec)),
        evidence = { declined = dec or {} } }
    if plan.hazards then
        -- ★★★ THE FIXES RIDE WITH THE HAZARDS (CART-0920). A hazard used to be a
        -- sentence addressed to a human, so a caller could not ask WHICH
        -- INVOCATION DISCHARGES IT. Those that know their remedy now carry a
        -- {verb, args}, and this is where an agent finds them — a hazard list
        -- without them is a list of problems, with them it is a list of moves.
        -- ⚠ A PROPOSAL, NEVER AN ACTION: nothing runs a fix, because the operator
        -- may legitimately decide the hazard is the outcome they wanted.
        local hz = require 'cartograph.hazard'
        local fixes = hz.fixes(plan)
        -- ★★★ AND WHAT THE PLAN DID, WITH ITS WARRANTS (CART-0912). A hazard
        -- carries its reason; a success carried nothing, so a plan that found no
        -- captures rendered exactly like one whose rungs could not look. The
        -- receipt says which — and `unwarranted` is the review question in one
        -- number: a clean plan is not "no rows", it is every row `did` or `none`.
        if plan.receipt then
            local rcm = require 'cartograph.receipt'
            local unw = rcm.unwarranted(plan.receipt)
            out[#out + 1] = { kind = 'receipt', premise = 'what-this-plan-did',
                why = (#unw == 0
                    and ('%d decision(s), every one warranted — each row is either'
                        .. ' something done or something LOOKED FOR and not found,'
                        .. ' with what looked'):format(#plan.receipt)
                    or ('%d decision(s), %d of them UNWARRANTED — a lower bound or'
                        .. ' something that could not be looked at'):format(#plan.receipt, #unw)),
                evidence = { rows = plan.receipt, unwarranted = #unw > 0 and unw or nil } }
        end
        out[#out + 1] = { kind = 'hazards', premise = 'disclosed-not-rewritten',
            why = #plan.hazards == 0
                and 'no hazard: the plan rewrites everything it found'
                or ('%d hazard(s) — what this plan does NOT rewrite and a human must handle%s'):format(
                    #plan.hazards,
                    #fixes > 0 and ('; %d of them name a verb that would discharge them'):format(#fixes) or ''),
            evidence = { hazards = hz.plain(plan.hazards), fixes = #fixes > 0 and fixes or nil } }
    end
    return out
end

--- lines added / removed between two file texts (`false` = the file is created).
local function file_delta(before, after)
    local b = before == false and '' or (before or '')
    local a = after or b
    if b == a then return 0, 0 end
    local added, removed = 0, 0
    for _, h in ipairs(vim.diff(b, a, { result_type = 'indices' }) or {}) do
        removed = removed + h[2]
        added = added + h[4]
    end
    return added, removed
end

local function creates_list(plan)
    local out = {}
    for rel in pairs(plan.creates or {}) do out[#out + 1] = rel end
    table.sort(out)
    return out
end

local function sorted_keys(t)
    local out = {}
    for k in pairs(t or {}) do out[#out + 1] = k end
    table.sort(out)
    return out
end

-- ── verb: txn_plan_moveset ──────────────────────────────────────────────────

--- ★ THE SEED IS AN ARRAY, SO THE PHASE-2 GUARANTEE HAD TO BE EXTENDED
--- ELEMENT-WISE. "Every verb that accepts an id accepts a ref" is easy for a
--- single subject and easy to quietly drop for a list — and a list of symbols to
--- MOVE is the single place where landing on the wrong same-named sibling does
--- the most damage. Hence two typed arrays rather than one heterogeneous one:
--- `seed` of ids and `seed_refs` of refs, unioned. A JSON Schema for "string OR
--- object" is expressible but no longer publishable as one shape, and a
--- schema-driven client would have to guess which arm it holds.
local function v_txn_plan_moveset(store, args)
    local ids, seen = {}, {}
    for i, id in ipairs(args.seed or {}) do
        if type(id) ~= 'string' then
            return refuse('bad-seed',
                ('seed[%d] is a %s — the `seed` array holds node ids (strings)'):format(i, type(id)),
                'pass ids in `seed` and durable refs in `seed_refs`; the two are unioned')
        end
        if not store.node(id) then
            return refuse('unknown-node',
                ('seed[%d]: no node with id %q is in this graph'):format(i, id),
                'ids are SESSION handles and die at the next edit — take fresh ones from node_find, or pass durable refs in `seed_refs`')
        end
        if not seen[id] then seen[id] = true; ids[#ids + 1] = id end
    end
    for i, ref in ipairs(args.seed_refs or {}) do
        if type(ref) ~= 'table' or type(ref.file) ~= 'string'
            or type(ref.name) ~= 'string' or type(ref.kind) ~= 'string' then
            return refuse('bad-seed',
                ('seed_refs[%d] is not a ref: {file, kind, name} must all be strings'):format(i),
                'copy the `ref` field of a node_find / node_at row verbatim — do not build one')
        end
        local id, bad = resolve_write_ref(store, ref)
        if not id then return bad end
        if not seen[id] then seen[id] = true; ids[#ids + 1] = id end
    end
    if #ids == 0 then
        return refuse('no-address',
            'neither `seed` nor `seed_refs` named a symbol, so there is nothing to move',
            'pass at least one node id in `seed` or one durable ref in `seed_refs`')
    end
    local moveapply = require 'cartograph.moveapply'
    -- ★ ARM ONLY IF THIS HOST COULD EVER FIRE (CART-0583). Staging IS arming:
    -- apply's last rung compares the live move-set against plan.moves. A read-only
    -- host can never reach apply, so arming there buys nothing and COSTS a cockpit
    -- user their staged set — a verb the operator started read-only should not be
    -- reaching into session state at all. Unarmed plans still preview, because
    -- txn.dryrun reads the plan and never the staged set.
    local plan, why, class = moveapply.plan_moveset(store, ids, args.dest,
        { arm = M.WRITABLE, reexport = args.reexport and true or nil })
    if not plan then
        return refuse('cannot-plan',
            ('no move-set plan could be built for %s: %s'):format(tostring(args.dest), tostring(why)),
            'the reason above is the verb\'s own; fix the premise it names and plan again', { class = nn(class) })
    end
    local rows = {}
    for _, m in ipairs(plan.moves) do
        local row = noderow(store, m.id, { mode = m.mode,
            moves_lines = { first = m.lines.s + 1, last = m.lines.e + 1 } })
        rows[#rows + 1] = row or { id = m.id, name = m.name, file = m.file,
            mode = m.mode, ref = NUL }
    end
    local pid = stash_plan(store, plan, 'move', { verb = VERB_OF_FAMILY['move'], args = args })
    local notes = ledger_notes(plan)
    -- ★ THE STAGING SIDE EFFECT, DISCLOSED RATHER THAN HIDDEN. plan_moveset does
    -- not merely compute: it CLEARS the live move-set and re-stages its closure,
    -- because apply's last rung compares the plan against exactly that state
    -- (CART-0576). Two consequences a caller cannot see from the answer, so they
    -- ride with it: a cockpit user's staged set is gone, and planning a SECOND
    -- move-set makes the first held plan unapplyable (its stage-mismatch rung
    -- fires — a refusal, never a wrong write). And per CART-0576 note 3 a plan
    -- that refuses LATE clears the staging rather than restoring it; that defect
    -- is someone else's and is not touched here.
    if M.WRITABLE then
        notes[#notes + 1] = { kind = 'staged', premise = 'planning mutates the live move-set',
            why = ('planning re-staged %d symbol(s) as the live move-set and set the destination to %s — apply compares the plan against that state, so planning ANOTHER move-set on this host makes plan %s unapplyable (it refuses with a stage mismatch; it never writes the wrong thing)'):format(#plan.moves, tostring(plan.dest), pid),
            evidence = { staged = #plan.moves, dest = nn(plan.dest) } }
    else
        -- NOT the same claim as the one above, and they must not render alike: this
        -- host touched no session state at all, and the plan it produced can be
        -- previewed but never applied here.
        notes[#notes + 1] = { kind = 'unarmed', premise = 'read-only host: planning did not stage',
            why = ('this host is read-only, so planning left the live move-set untouched — plan %s can be previewed (txn_preview) but NOT applied here; start mcpserve with --write to arm and apply'):format(pid),
            evidence = { staged = 0, dest = nn(plan.dest) } }
    end
    return {
        subject = { plan = pid, verb = plan.verb, dest = nn(plan.dest),
            touched = plan.touched, creates = creates_list(plan),
            generation = plan.generation, previewed = false },
        result = rows, notes = notes,
    }
end

-- ── verb: txn_plan_optimize ─────────────────────────────────────────────────

local OPT_KIND = { cse = 'plan_cse', localize = 'plan_localize',
    hoist = 'plan_hoist', pre = 'plan_pre' }

--- ★ WHERE THE ABSENT/REFUSED SPLIT ON THE WRITE SIDE COMES FROM. A builder that
--- returns no plan means one of two opposite things — "this code offers no such
--- opportunity" (an ABSENCE, a fact about the source) and "the instrument could
--- not look here" (a REFUSAL, a fact about the tooling). They were previously
--- distinguishable only by reading the prose, so optapply's builders now return a
--- machine-readable `code` beside it and this branches on that, not on the words.
-- ── extract-family: one helper for N copies (CART-0888 / CART-0891) ─────────
--
-- ★★★ THE PAIR VERB IS A DIFFERENT ANSWER, NOT A CHEAPER ONE. Asking pairwise
-- over a component of N near-clones gives up to C(N,2) proposals which DISAGREE
-- — 84% of wow's components — and the clique proxy agrees with the MDL
-- partition on only 38%. An agent handed a family finding and left with only
-- `:CartographExtractHelper` would act on a different answer than it read.
--
-- ⚠ THE FOCUSED QUERY, NOT THE BATCH. `clones.families` partitions every
-- component (9 s on factorio, minutes on wow); `family_of` answers about ONE
-- function in 0.003 s with the same answer. A verb that paid the batch cost per
-- call would be unusable interactively.
local function v_txn_plan_extract_family(store, args)
    local n, bad = write_subject(store, args)
    if not n then return bad end
    local clones = require 'cartograph.clones'
    local alg = require 'cartograph.algebra'
    local okA, whyA = alg.available()
    if not okA then
        -- the seam's own rule: an absent algebra is a NAMED answer. Reporting
        -- "no family" here would read as a fact about the code.
        return { subject = { plan = NUL, node = noderow(store, n.id), verb = 'extract-family' },
            result = {}, absence = 'unavailable',
            absence_why = { premise = 'algebra-unavailable',
                why = ('the template algebra is not loadable (%s) — family structure cannot be computed, and the pairwise verb answers a DIFFERENT question'):format(tostring(whyA)),
                evidence = { checkhealth = 'cartograph' } } }
    end

    local fam, fwhy = clones.family_of(store, n.id, {})
    if not fam then
        return { subject = { plan = NUL, node = noderow(store, n.id), verb = 'extract-family' },
            result = {}, absence = 'absent',
            absence_why = { premise = 'no-family',
                why = ('%s joined no near-clone family: %s'):format(tostring(n.name), tostring(fwhy)),
                evidence = { node = n.id } } }
    end

    local v = clones.family_admissibility(fam, store)
    local cx = require 'cartograph.cloneextract'
    -- ★★★ CART-0973: THE REMEDY WAS UNREACHABLE THROUGH THE INTERFACE THAT PRINTED
    -- IT. `plan_family` has always taken `opts.dest`, and refused a cross-file family
    -- with "pass a destination module path" — but this verb had no `dest` argument and
    -- the refusal pointed at a `:Cartograph*` command an MCP client cannot run. So the
    -- capability was present, wired, and unaskable: measured, 2 of 25 near-pair
    -- findings on our own tree ended there. CART-0580 says a refusal a caller cannot
    -- REACH is not a contract; this is the mirror — a remedy a caller cannot FOLLOW.
    -- ⚠ OPTIONAL, AND IT MUST STAY SO: a same-file family needs no destination and
    -- must not start demanding one. Validation is `plan_family`'s (escaping path,
    -- existing file), passed through exactly as `txn_plan_moveset` passes its own.
    local plan, why, class = cx.plan_family(store, fam,
        { partial = args.partial and true or nil,
          -- CART-0878: opt in to turning a nested member's captured enclosing
          -- locals into helper parameters. Opt-IN because it changes the helper's
          -- signature, which the analysis says is the caller's decision.
          lift = args.lift and true or nil,
          dest = (args.dest ~= nil and args.dest ~= NUL and args.dest ~= '') and args.dest or nil })
    if not plan then
        -- ★ THE VERDICT RIDES WITH THE REFUSAL. "Cannot plan" plus a per-member
        -- list of who is extractable and why the rest are not is actionable;
        -- the sentence alone is not.
        local members = {}
        for _, rec in ipairs((v or {}).members or {}) do
            members[#members + 1] = { name = nn(rec.name), file = nn(rec.file),
                line = nn(rec.line), extractable = rec.ok,
                why = nn(rec.reason), captures = rec.captured and #rec.captured > 0
                    and table.concat(rec.captured, ', ') or NUL }
        end
        return refuse('cannot-plan',
            ('the family of %s (%d members) cannot be extracted: %s')
                :format(tostring(n.name), #fam.members, tostring(why)),
            'the per-member verdict says which copies are extractable and why the others are not; `partial = true` extracts the admissible subset when at least two are. A family spanning MORE THAN ONE FILE additionally needs `dest`, the project-relative path of the new module the shared helper will live in',
            { node = n.id, members = members,
              liftable = (v and v.n_liftable or 0),
              lifts = (v and v.lifts and table.concat(v.lifts, ', ')) or NUL, class = nn(class) })
    end

    local rows = {}
    for _, m in ipairs(plan.members) do
        rows[#rows + 1] = { name = nn(m.name), file = nn(m.file), ref = m.ref,
            role = 'rewritten to call the helper' }
    end
    local notes = {}
    if plan.partial then
        local left = {}
        for _, l in ipairs(plan.left or {}) do
            left[#left + 1] = { name = nn(l.name), file = nn(l.file), line = nn(l.line), why = nn(l.reason) }
        end
        notes[#notes + 1] = { kind = 'partial', premise = 'caller opted in',
            why = ('%d member(s) were LEFT BEHIND and keep their own bodies — the extraction is incomplete, which is sound (nothing dangles) but not total'):format(#left),
            evidence = { left = left } }
    end
    local pid = stash_plan(store, plan, 'extract-family', { verb = VERB_OF_FAMILY['extract-family'], args = args })
    return {
        subject = { plan = pid, verb = plan.verb, node = noderow(store, n.id),
            helper = plan.helper, parameters = plan.nparams,
            members = #plan.members, touched = plan.touched,
            generation = plan.generation, previewed = false },
        result = rows, notes = notes,
    }
end

--- ★★★ THE THIRD APPLY FAMILY, AND THE LAST FINDING SHAPE WITH NO DESTINATION
--- (CART-0978). CART-0972 drove every finding surface against every planner's declared
--- arguments: after the position accessor landed, every shape reached something except
--- one. `clones_find` EXACT groups carry members with refs and there was no verb that
--- took them. The module has had an apply path since the first transaction —
--- `:CartographMerge`, a journal entry, the same late-bound ladder — and no plan verb
--- on this surface. agent.lua's own skipped list said so and was caught STALE once
--- already (CART-0964), claiming both merge and extract were missing long after
--- extract landed.
---
--- ⚠ NO `partial`, AND THAT IS NOT AN OMISSION — IT IS THE OPPOSITE LAW. Extraction is
--- sound when incomplete: the helper exists, an admissible member delegates, a skipped
--- one keeps its own body, and nothing dangles. A merge DELETES the copies and points
--- their callers at the survivor, so leaving one twin behind rewrites the callers of a
--- function that still exists. cloneextract's own header states the asymmetry; copying
--- `partial` across would copy the wrong law with the right spelling.
---
--- ⚠ AND `absent` IS NOT `refused` HERE, WHICH IS THE VERB'S ONE INTERESTING ANSWER.
--- `clonemerge.plan` returns nil twice over: no twin at all, and twins the STATEMENT-
--- KIND gate threw out after the data-flow witness matched them. The second is the
--- CART-0892 case — an `if` and a `while` over the same body have the same witness —
--- and it is the only evidence that the witness is coarse. Reporting both as "no
--- clones" would hide exactly the finding worth having, so the branch reads the
--- module's own sentence and splits on it.
local function v_txn_plan_clonemerge(store, args)
    local n, bad = write_subject(store, args)
    if not n then return bad end
    local cm = require 'cartograph.clonemerge'
    local node_row = noderow(store, n.id)
    local plan, why, class = cm.plan(store, n.id)
    if not plan then
        local reason = tostring(why or 'no plan')
        -- the KIND gate fired: candidates existed and a soundness check declined them
        if reason:find('STATEMENT KINDS', 1, true) then
            return refuse('cannot-plan',
                ('%s has no mergeable clone: %s'):format(tostring(n.name), reason),
                'the data-flow witness is coarser than the statement kinds — the twin is real duplication but not the same control flow, so merging it would change behaviour. Nothing here can relax that; the witness is what would have to improve',
                { node = n.id, class = nn(class) })
        end
        -- no candidate at all: a property of the CODE, not of a gate
        return { subject = { plan = NUL, node = node_row, verb = 'clone-merge' },
            result = {}, absence = 'absent',
            absence_why = { premise = 'no-twin',
                why = ('%s has no witness twin: %s'):format(tostring(n.name), reason),
                evidence = { node = n.id } } }
    end
    local rows = {}
    for _, r in ipairs(plan.removed or {}) do
        rows[#rows + 1] = { name = nn(r.name), file = nn(r.file), ref = nn(r.ref),
            role = 'deleted — its callers are pointed at the survivor' }
    end
    for _, r in ipairs(plan.rewrites or {}) do
        rows[#rows + 1] = { name = nn(r.name), file = nn(r.file), line = nn(r.line),
            role = 'call site rewritten to the survivor' }
    end
    -- ⚠ HAZARDS ARE THE CALLER'S HALF AND RIDE AS A NOTE, not as prose in a summary.
    -- A merge points callers in another file at a name that must be VISIBLE there, and
    -- this tool does not guess a language's import wiring — the same rule moveapply
    -- states where it declines to write one.
    local notes = {}
    if #(plan.hazards or {}) > 0 then
        local hz = require('cartograph.hazard').plain(plan.hazards)
        notes[#notes + 1] = { kind = 'hazard', premise = 'not mechanical here',
            why = ('%d hazard(s) the merge will NOT resolve — read them before applying'):format(#hz),
            evidence = { hazards = hz } }
    end
    local pid = stash_plan(store, plan, 'clone-merge',
        { verb = VERB_OF_FAMILY['clone-merge'], args = args })
    return {
        subject = { plan = pid, verb = plan.verb, node = node_row,
            survivor = nn((plan.survivor or {}).name),
            removed = #(plan.removed or {}), rewrites = #(plan.rewrites or {}),
            touched = plan.touched, generation = plan.generation, previewed = false },
        result = rows, notes = notes,
    }
end

--- ★★★ THE FIRST VERB THAT TAKES AN ABSTRACTION APART (CART-1005).
---
--- ⚠ ITS SUBJECT IS A TRANSACTION, NOT A NODE, and that is not an accident of plumbing.
--- Every other planner is asked about a piece of CODE; this one is asked about a piece of
--- HISTORY, because what it needs — which argument stood for which parameter at which site
--- — was computed once, by the fold, and exists nowhere in the text. `journal_list` names
--- the entries; an `id` from one of its rows is the address.
---
--- ⚠ AND IT IS NOT `txn_undo`. Undo restores the bytes of every file that transaction
--- touched, discarding whatever happened since. This removes ONE abstraction from the tree
--- AS IT STANDS — so a helper improved in the meantime is what comes back to the sites,
--- which is the entire reason to have it as a refactoring rather than a rollback.
local function v_txn_plan_invert(store, args)
    local journal = require 'cartograph.journal'
    local root = (store.data or {}).root
    local all = journal.list(root) or {}
    local target
    if args.id and args.id ~= '' then
        for _, e in ipairs(all) do if e.id == args.id then target = e break end end
        if not target then
            return refuse('unknown-entry',
                ('no journal entry %q for %s (%d entr(ies) recorded)')
                    :format(tostring(args.id), tostring(root), #all),
                'call journal_list and use an `id` from one of its rows')
        end
    else
        for i = #all, 1, -1 do
            if all[i].undo and all[i].undo.kind == 'relation' then target = all[i] break end
        end
        if not target then
            return { subject = { plan = NUL, verb = 'inline-helper' }, result = {},
                absence = 'absent',
                absence_why = { premise = 'no-invertible-entry',
                    why = ('no entry in %s\'s journal declares a relation to invert — only a'
                        .. ' CONSTRUCTIVE verb records one, and today that is extract-helper')
                        :format(tostring(root)),
                    evidence = { entries = #all } } }
        end
    end

    local plan, why, class = require('cartograph.invert').of(store, target)
    if not plan then
        -- ⚠ EVERY ONE OF THESE IS A NAMED PRECONDITION, not a generic failure: the forward
        -- verb's refusals read backwards. Reporting them as `absent` would say the tree has
        -- nothing to inline, which is the opposite of what happened.
        return refuse('cannot-invert',
            ('%s cannot be inverted: %s'):format(tostring(target.id), tostring(why)),
            'read the reason — it names what changed since the fold, or which shape of'
                .. ' extraction this verb does not reverse',
            { entry = target.id, class = nn(class) })
    end
    local rows = {}
    for _, r in ipairs(plan.refspecs or {}) do
        rows[#rows + 1] = { name = nn(r.name), ref = nn(r.ref),
            role = 'the helper call becomes this body again, in the HELPER\'s local names' }
    end
    if plan.removed_helper then
        rows[#rows + 1] = { name = nn(plan.helper), role = 'removed — nothing else calls it' }
    end
    local notes = {}
    if not plan.removed_helper then
        notes[#notes + 1] = ('`%s` is KEPT: %s still call(s) it'):format(plan.helper,
            table.concat(plan.kept_because or {}, ', '))
    end
    if plan.preserves == 'unreviewed' then notes[#notes + 1] = plan.preserves_why end
    notes[#notes + 1] = 'inline, not restore: each body returns in the helper\'s local'
        .. ' names, which are the donor site\'s. Byte restoration is txn_undo'
    local pid = stash_plan(store, plan, 'inline-helper',
        { verb = VERB_OF_FAMILY['inline-helper'], args = args })
    return {
        subject = { plan = pid, verb = plan.verb, entry = target.id, helper = plan.helper,
            sites = plan.nsites, substitutions = plan.nsubs,
            removed_helper = plan.removed_helper, preserves = plan.preserves,
            touched = plan.touched, generation = plan.generation, previewed = false },
        result = rows, notes = notes,
    }
end

--- ★★★ THE ONE PRODUCER THAT FIT NO PLANNER (CART-0977). CART-0972 matched every
--- finding surface against every planner's arguments and one did not fit on any axis:
--- `transplant` derives new SOURCE TEXT — the edit a→b applied to c, computed by the
--- algebra and verified by the reader's own round-trip — and the planners take a node,
--- a node SET, or a container plus a member. None takes bytes.
---
--- ⚠⚠ AND ITS GUARANTEE IS STRICTLY WEAKER THAN EVERY OTHER WRITE VERB'S, which is why
--- the summary says so and every plan carries it as a hazard. The others can re-check
--- what they are about to write because they BUILT it; this one is handed bytes. It
--- verifies that the result parses and that the file has not moved since planning, and
--- nothing about whether the new text defines the same name, keeps its arity, or
--- relates to what it replaces. A plan swapping a function for an unrelated one parses
--- perfectly and passes every gate.
--- ⚠ NO `needs_calls`, and that is a claim rather than an oversight: this verb does not
--- touch call sites and does not pretend to. A merge needs the call graph because it
--- REWRITES callers; this one leaves them exactly as they were, which is also why it
--- cannot tell you whether they still make sense.
--- THE DERIVED COUNTERPART OF `txn_plan_replace` (CART-1018).
---
--- `replace` takes bytes a caller SUPPLIES and says so in a standing hazard. This verb
--- takes three DEFINITIONS -- the exemplar pair a -> b and the target c -- and lets
--- `transplant` derive the replacement from the tree, so the resulting plan is marked
--- `origin = derived`, attributed to the operator, and claims `unreviewed` rather than
--- `none`.
---
--- WHY IT EXISTS AT ALL: `replace` was built because "transplant derives a real source
--- edit and has nowhere to hand it", and transplant then declined to produce a plan. A
--- census found `cartograph.replace` with two users, the MCP verb and its test. This is
--- the wire, and it is the only caller on the axis whose bytes are derived.
local function v_txn_plan_transplant(store, args)
    local tp = require 'cartograph.transplant'
    local okA, whyA = tp.available('lua')
    if not okA then
        return { subject = { plan = NUL, verb = 'replace' }, result = {},
            absence = 'unavailable',
            absence_why = { premise = 'algebra-unavailable',
                why = ('the transplant operator is not loadable (%s)'):format(tostring(whyA)),
                evidence = { checkhealth = 'cartograph' } } }
    end
    local n, bad = write_subject(store, args)
    if not n then return bad end
    local plan, why, class = tp.plan(store, { a = args.a, b = args.b, c = n.id })
    if not plan then
        return refuse('cannot-derive',
            ('no derived edit for this triple: %s'):format(tostring(why)),
            'the operator refuses by name -- a, b and c must agree structurally, and the'
                .. ' exemplar must demonstrate a difference that reaches the target', { class = nn(class) })
    end
    local rows = { { name = nn(plan.target.name), file = nn(plan.target.file),
        ref = nn(plan.target.ref), role = 'rewritten from the exemplar difference' } }
    -- (the FAMILY is replace — the plan applies through the replace path — but the INVOCATION is this verb's, with its own
    -- arguments: recorded as txn_plan_replace with (node, a, b), a saved transplant recipe could not be replayed, CART-1923)
    local pid = stash_plan(store, plan, 'replace', { verb = 'txn_plan_transplant', args = args })
    return {
        subject = { plan = pid, verb = plan.verb, origin = plan.origin,
            derived_by = plan.derived_by, preserves = plan.preserves,
            touched = plan.touched, generation = plan.generation, previewed = false },
        result = rows,
        -- the hazards as their SENTENCES: a hazard row encodes as `[]` (hazard.plain)
        notes = { plan.preserves_why, (unpack or table.unpack)(vim.tbl_map(function (r) return r.text end,
            require('cartograph.hazard').plain(plan.hazards))) },
    }
end

-- ── the TOOLBELT: named tactics (lua/cartograph/tactics/) ────────────────────
--
-- ★ AN AGENT CAN NOW USE WHAT A SESSION RECORDED. A discovery re-measures the CURRENT graph and says whether its
-- finding still holds; a write tactic PREVIEWS by default (a dry run that plans each step in the overlay world the
-- last would produce, returned as a diff per file) and writes only with `apply = true` on a host started writable — refused by name otherwise.
-- ── PORTS: the federation wire (CART-1160 step 9b) ─────────────────────────────
-- ★ ONLY PORTS CROSS: the calls a band left unresolved that a profile disposed, with exactly the fields the port rule
-- reads (treesitter.profile_port: callee, full, the disposition) and what a linkage row needs (fn, line). The linkage
-- is derived on the CLIENT, over its own namespace (cartograph.federation) — this host answers a question, it does
-- not ship its graph.
function M._v_ports(store)
    local data = store.data or {}
    local cv = require('cartograph.callview').of(data)
    local rows = {}
    for i = 1, cv.n do
        if not cv.get(i, 'to') and type(cv.get(i, 'ext')) == 'table' then
            local e, line = cv.get(i, 'ext'), cv.get(i, 'line')
            -- the call record's line is 0-based; the agent surface is 1-based like every other verb (CART-1954) —
            -- federation.remote_band turns it back into a call record
            rows[#rows + 1] = { fn = nn(cv.get(i, 'fn')), callee = nn(cv.get(i, 'callee')), full = nn(cv.get(i, 'full')),
                ext = { why = nn(e.why), inferred = nn(e.inferred) }, line = type(line) == 'number' and line + 1 or nn(line),
                file = nn(cv.get(i, 'file')) }
        end
    end
    local keys = {}
    for f, s in pairs(data.stamps or {}) do keys[#keys + 1] = f .. '=' .. tostring(s) end
    table.sort(keys)
    local subject = { root = nn(data.root), profile = nn(data.profile), minted = data.profile_mint ~= false,
        stamp = 'sha256:' .. vim.fn.sha256(table.concat(keys, '\n')) }
    if #rows == 0 then
        return { subject = subject, result = {}, absence = 'absent', absence_why = { premise = 'no-ports',
            why = data.profile_mint ~= false and 'this host MINTED its profile calls in-graph, so none is left as a port — start it with --no-profile-mint (and --profile <runtime>)'
                or 'no call in this graph was left unresolved with a profile disposition', evidence = NUL } }
    end
    return { subject = subject, result = rows }
end

local function v_toolbelt_list(store, args)
    args = args or {}
    local tb = require 'cartograph.toolbelt'
    local root = (store.data or {}).root
    local entries, broken, promoted, overridden = tb.list(nil, root)
    -- ★ LOOKUP (CART-1446): `name` or `tag` narrows through the tactic scope (the binding, what it shadows, each tag with
    -- its source); `at` is the subject whose scoped tags and applicability count (default: the graph's root)
    local at = (args.at ~= nil and args.at ~= NUL and args.at ~= '') and args.at or root
    if at ~= root then -- (a subject outside the served root is not this host's to read, CART-1918)
        local abs, why = M._within_root(store, at)
        if not abs then return refuse('outside-root', tostring(why), 'pass a subject inside the graph root (relative to it, or absolute under it)') end
        at = abs
    end
    local found = {}
    local query = (args.name ~= nil and args.name ~= NUL and args.name ~= '') and args.name
        or ((args.tag ~= nil and args.tag ~= NUL and args.tag ~= '') and { tag = args.tag } or nil)
    -- (a LISTING: a project / user tactic is read, never run — its applies() included, CART-1916)
    local frows, fnotes = tb.find(query or { tag = nil }, { root = root, at = at, exec = false })
    for _, r in ipairs(frows) do found[r.name] = r end
    local rows = {}
    for _, e in ipairs(entries) do
        local f = found[e.name]
        if f then
            local ps, ex = {}, {}
            for k, ty in pairs(e.params or {}) do ps[#ps + 1] = k .. ':' .. tostring(ty) end
            table.sort(ps)
            for _, x in ipairs(e.examples) do ex[#ex + 1] = x.name end
            local tags, chain = {}, {}
            for _, t in ipairs(f.tags) do tags[#tags + 1] = t.tag .. (t.source ~= 'declared' and ('(' .. t.source .. (t.scope and (':' .. t.scope) or '') .. ')') or '') end
            for _, b in ipairs(f.chain) do chain[#chain + 1] = { scope = b.scope, path = b.path, chosen = b.chosen, why = b.why } end
            rows[#rows + 1] = { name = e.name, kind = e.kind, scope = e.scope, summary = e.summary, measures = nn(e.measures),
                params = table.concat(ps, ' '), examples = ex, overrides = nn(e.overrides), tags = tags, chain = chain,
                executes = e.executes or {},
                applicable = f.applicable, why_not = nn(f.why_not) }
        end
    end
    local notes = {}
    for _, n in ipairs(fnotes or {}) do notes[#notes + 1] = { kind = 'scoped-tags-ambiguous', premise = 'two scopes disagree on tactic_tags', why = n, evidence = NUL } end
    for name, ov in pairs(overridden or {}) do
        notes[#notes + 1] = { kind = 'overridden-built-in', premise = 'the user chose, by content hash, to run a project tactic over a built-in one',
            why = ('%s runs instead of the built-in `%s` (%s) — pinned %s in your scoped config'):format(ov.path, name, ov.over, ov.use), evidence = NUL }
    end
    for name, path in pairs(promoted) do
        notes[#notes + 1] = { kind = 'promoted-copy', premise = 'a project tactic identical to a built-in one',
            why = ('%s is a promoted copy of the built-in `%s` — the built-in is the one that runs'):format(path, name), evidence = NUL }
    end
    for name, why in pairs(broken) do
        notes[#notes + 1] = { kind = 'broken-entry', premise = 'a tactic file that does not load', why = ('%s: %s'):format(name, why), evidence = NUL }
    end
    if #rows == 0 and query then
        return { result = {}, absence = 'absent', absence_why = { premise = 'no-match',
            why = ('no tactic matches %s at %s'):format(type(query) == 'table' and ('tag `' .. tostring(query.tag) .. '`') or ('the name `' .. query .. '`'), tostring(at)),
            evidence = NUL }, notes = notes }
    end
    if #rows == 0 then
        return { result = {}, absence = 'absent', absence_why = { premise = 'no-entries',
            why = 'lua/cartograph/tactics/ holds no loadable entry', evidence = NUL }, notes = notes }
    end
    return { result = rows, notes = notes }
end

-- ★★ A READ-ONLY HOST RUNS ONLY CARTOGRAPH'S OWN CODE (CART-1915). The audit (CART-0607) ran a caller's Lua through
-- door-trap's `workload` on a read-only host: a named tactic with a code param is the same door the throwaway tactics
-- were kept off MCP for. Two layers, because a declaration nobody forgot is not a guard:
--   1. a discovery that DECLARES `executes` is refused before it runs, by name;
--   2. everything else — LOADING the entry included, so a tactic file from the project or user mount is refused before
--      its own code runs — runs with the lua and process doors TRAPPED (cartograph.doors). A run that catches the trap's
--      error itself has still tried: the refusal is decided on the doors' RECORD, not on whether an error escaped.
local function trapped(events)
    local ev = events[1]
    return refuse('executes-on-read-only',
        ('this host was started read-only and runs only cartograph\'s own code; the run tried to open a %s door at %s (%s)')
            :format(ev.kind, ev.at, ev.what),
        'run it on a writable host')
end

local function v_toolbelt_run(store, args)
    local tb = require 'cartograph.toolbelt'
    local doors = require 'cartograph.doors'
    local root = (store.data or {}).root
    local e, why
    if M.WRITABLE then e, why = tb.load(args.name, nil, root)
    else
        local okw, events
        okw, events, e, why = doors.watch(tb.EXECUTES, 'trap', tb.load, args.name, nil, root)
        if #events > 0 then return trapped(events) end
        if not okw then e, why = nil, e end -- (watch: ok, events, then the error)
    end
    if not e then return refuse('unknown-tactic', tostring(why), 'toolbelt_list names every entry, with its params and examples') end
    if args.apply and e.kind == 'write' and not M.WRITABLE then
        return refuse('read-only-host', ('%s would write, and this host was started read-only'):format(e.name),
            'run it without `apply` to preview, or on a writable host')
    end
    -- (a DISCOVERY that declares `executes` is refused up front. A WRITE tactic runs read-only only as a PREVIEW, and its
    -- declaration is the union over its examples, which APPLY — a preview that opens no door is not refused for what an
    -- apply would do; the trap below refuses one that does)
    if not M.WRITABLE and e.kind == 'discovery' and e.executes and #e.executes > 0 then
        return refuse('executes-on-read-only',
            ('%s executes (%s: it runs Lua that is not cartograph\'s own, or starts a process), and this host was started read-only')
                :format(e.name, table.concat(e.executes, ', ')),
            'run it on a writable host — toolbelt_list shows each entry\'s `executes`')
    end
    local res, rwhy, rclass
    if M.WRITABLE then
        res, rwhy, rclass = tb.run(store, e.name, args.params, { apply = args.apply and e.kind == 'write' })
    else
        local okw, events
        okw, events, res, rwhy, rclass = doors.watch(tb.EXECUTES, 'trap', tb.run, store, e.name, args.params, { apply = false, entry = e })
        if #events > 0 then return trapped(events) end
        if not okw then res, rwhy, rclass = nil, res, 'unbuilt' end -- (watch: ok, events, then the error)
    end
    if not res then
        return refuse('cannot-run', ('%s: %s'):format(e.name, tostring(rwhy)),
            'the reason names the param or the premise that failed', { class = nn(rclass) })
    end
    if e.kind == 'discovery' then
        return { subject = { tactic = e.name, kind = e.kind, measures = nn(e.measures) },
            result = { { holds = res.holds, why = nn(res.why), value = res.value } } }
    end
    local residue = {}
    for _, h in ipairs(res.residue or {}) do residue[#residue + 1] = { text = h.text, kind = h.kind, class = h.class } end
    local options = {}
    -- each question's identity `key`: the USER may remember the answer with tools/decisions.lua (no verb here writes it)
    for _, o in ipairs(res.options or {}) do options[#options + 1] = { text = o.text, kind = o.kind, key = nn(o.key) } end
    -- ★ a dry run's CHAINED preview (CART-1160 step 3): every file the whole tactic would write, as a diff against the
    -- world the caller has loaded — not only the first step's
    local preview = {}
    local root = (store.data or {}).root
    local rels = vim.tbl_keys(res.preview or {})
    table.sort(rels)
    for _, rel in ipairs(rels) do
        local before = require('cartograph.txn').read_file(root, rel) or ''
        preview[#preview + 1] = { file = rel, diff = vim.diff(before, res.preview[rel], { ctxlen = 2 }) }
    end
    return { subject = { tactic = e.name, kind = e.kind, applied = args.apply and true or false },
        result = { { status = res.status, class = nn(res.class), why = nn(res.why), where = nn(res.where),
            completed = res.applied, resumable = res.resumable, residue = residue, options = options,
            work_orders = res.work_orders, worlds = res.worlds or 0, preview = preview } } }
end

-- ── propagate: an edit on ONE clone, carried to its family (CART-1152) ─────────
--
-- ★ THE SCOPE IS THE OPERATOR'S, and the envelope says so twice: without `scope` the plan is the origin only, and a
-- `propagate-scope` DECISION hazard (in the ledger note, with a fix per wider scope) names who else could take it.
-- A member with no family is an ABSENCE — a fact about the code, as `txn_plan_extract_family` answers it.
local function v_txn_plan_propagate(store, args)
    local n, bad = write_subject(store, args)
    if not n then return bad end
    local node_row = noderow(store, n.id)
    if not require('cartograph.clones').family_of(store, n.id) then
        return { subject = { plan = NUL, node = node_row, verb = 'propagate' }, result = {}, absence = 'absent',
            absence_why = { premise = 'no-family',
                why = ('%s joins no near-clone family, so an edit to it has nowhere to propagate — an edit to one function is txn_plan_replace'):format(tostring(n.name)),
                evidence = { node = n.id } } }
    end
    local scope = args.scope
    if type(scope) == 'string' and scope == '' then scope = nil end
    local plan, why, class = require('cartograph.propagate').plan(store, { node = n.id, text = args.text, scope = scope })
    if not plan then
        return refuse('cannot-plan',
            ('an edit to %s cannot be propagated: %s'):format(tostring(n.name), tostring(why)),
            'the reason names the premise — a straddle or an unsupported shape is the ABSTRACTION needing to move first; a parse failure is the text',
            { node = n.id, class = nn(class) })
    end
    local pid = stash_plan(store, plan, 'propagate', { verb = VERB_OF_FAMILY['propagate'], args = args })
    local rows = {}
    for _, name in ipairs(plan.members) do rows[#rows + 1] = { name = name, role = 'rewritten' } end
    return {
        subject = { plan = pid, verb = plan.verb, node = node_row, kind = plan.kind,
            scope = type(plan.scope) == 'table' and 'list' or plan.scope,
            touched = plan.touched, generation = plan.generation, previewed = false },
        result = rows,
        notes = ledger_notes(plan),
    }
end

local function v_txn_plan_replace(store, args)
    local n, bad = write_subject(store, args)
    if not n then return bad end
    local rp = require 'cartograph.replace'
    -- (a SPAN inside the definition, CART-1932: `from`/`to`, or `target_line` — the statement that starts there)
    local from, to = args.from, args.to
    if from == NUL then from = nil end
    if to == NUL then to = nil end
    local tl = args.target_line ~= NUL and args.target_line or nil
    if tl ~= nil and (from ~= nil or to ~= nil) then
        return nil, 'txn_plan_replace: give `target_line` (a statement) OR `from`/`to` (a line range), not both'
    end
    if (from == nil) ~= (to == nil) then return nil, 'txn_plan_replace: a line range needs both `from` and `to`' end
    if tl ~= nil then
        local f, t = rp.statement_span(store, n, tl)
        if not f then return nil, 'txn_plan_replace: ' .. tostring(t) end
        from, to = f, t
    end
    local plan, why, class = rp.plan(store, { node = n.id, text = args.text, from = from, to = to })
    if not plan and class == 'ill-posed' and from ~= nil then return nil, 'txn_plan_replace: ' .. tostring(why) end
    if not plan then
        return refuse('cannot-plan',
            ('%s cannot be replaced: %s'):format(tostring(n.name), tostring(why)),
            'the reason above is the verb\'s own; fix the premise it names and plan again',
            { node = n.id, class = nn(class) })
    end
    local pid = stash_plan(store, plan, 'replace', { verb = VERB_OF_FAMILY['replace'], args = args })
    -- THE STANDING DECLARATION RIDES AS A NOTE TOO, not only inside plan.hazards: a
    -- caller reading the envelope must meet it without opening the plan.
    local notes = { { kind = 'unverified-payload', premise = 'text was supplied, not derived',
        why = ('the replacement text did not come from this graph, so the plan checks that %s still PARSES and that the file has not moved since planning — and NOTHING about whether the new text defines `%s`, keeps its arity, or relates to what it replaces')
            :format(n.file, tostring(n.name)),
        evidence = { replaced_lines = #(plan.old or {}), new_lines = #(plan.new or {}) } } }
    return {
        subject = { plan = pid, verb = plan.verb, node = noderow(store, n.id),
            replaced_lines = #(plan.old or {}), new_lines = #(plan.new or {}),
            from = plan.at.s + 1, to = plan.at.e + 1, whole = plan.whole,
            touched = plan.touched, generation = plan.generation, previewed = false },
        result = { { name = nn(n.name), file = nn(n.file),
            role = ('%d line(s) replaced by %d'):format(#(plan.old or {}), #(plan.new or {})) } },
        notes = notes,
    }
end

-- ── verb: txn_plan_text (CART-1931) — a LINE RANGE of any text file under the root ────────────────────────────────────
-- The write verbs address the graph; a port's info.json / changelog.txt edits were refused (`unknown-file`) and went
-- by hand — unpreviewed, unjournaled, not undoable. The file is the subject here, contained LEXICALLY (txn.contained,
-- CART-0577); the plan is replace's in all but its address (cartograph.textedit).
local function v_txn_plan_text(store, args)
    local plan, why, _, class = require('cartograph.textedit').plan(store, { file = args.file, from = args.from, to = args.to, text = args.text })
    if not plan then
        if class == 'outside-root' then
            return refuse('outside-root', ('%s — this verb edits files under the root this host serves'):format(tostring(why)),
                'pass a path relative to the root, with no `..` segment')
        elseif class == 'no-such-file' then
            return refuse('no-such-file', tostring(why), 'pass an existing file\'s path relative to the root — this verb edits, it does not create')
        elseif class == 'not-text' then
            return refuse('not-text', tostring(why), 'a binary file has no lines to edit')
        end
        return nil, 'txn_plan_text: ' .. tostring(why) -- (a range outside the file, a missing text: the call's fault)
    end
    local pid = stash_plan(store, plan, 'text', { verb = VERB_OF_FAMILY['text'], args = args })
    local notes = { { kind = 'unverified-payload', premise = 'text was supplied, not derived',
        why = ('the text did not come from this graph: the plan checks that %s is under the root, has not moved since planning and still PARSES where a grammar is registered for it — NOTHING about what the new lines mean'):format(args.file),
        evidence = { replaced_lines = #plan.old, new_lines = #plan.new } } }
    local in_graph = store.by_file and store.by_file[args.file] ~= nil
    if not in_graph then
        notes[#notes + 1] = { kind = 'outside-the-graph', premise = 'altitude',
            why = ('%s is no file of the graph: nothing resolves into it, so no reference can be broken by the edit — and none can be checked'):format(args.file),
            evidence = { file = args.file } }
    end
    return {
        subject = { plan = pid, verb = plan.verb, file = args.file, from = plan.at.from, to = plan.at.to,
            replaced_lines = #plan.old, new_lines = #plan.new, touched = plan.touched, generation = plan.generation, previewed = false },
        result = { { file = args.file, role = ('%d line(s) replaced by %d'):format(#plan.old, #plan.new) } },
        notes = notes,
    }
end

local function v_txn_plan_optimize(store, args)
    local n, bad = write_subject(store, args)
    if not n then return bad end
    local optapply = require 'cartograph.optapply'
    local opts = {}
    if args.target_line ~= nil then opts.line = math.floor(tonumber(args.target_line) or 0) end
    local node_row = noderow(store, n.id)
    local plan, why, code = optapply[OPT_KIND[args.kind]](store, n.id, opts)
    if not plan then
        if code == 'no-candidates' then
            return {
                subject = { plan = NUL, kind = args.kind, node = node_row,
                    verb = 'optimize-' .. args.kind },
                result = {}, absence = 'absent',
                absence_why = { premise = 'no-candidates',
                    why = ('%s: %s in %s — the analysis ran and the code offers no such opportunity'):format(args.kind, tostring(why), tostring(n.name)),
                    evidence = { node = n.id, code = code } },
                notes = { { kind = 'declined', premise = 'per-site refusal ledger',
                    why = 'no plan was built, so no site could be declined: the ledger is empty because there were no candidates, not because nothing was recorded',
                    evidence = { declined = {} } } },
            }
        end
        return refuse('cannot-plan',
            ('%s cannot be planned for %s: %s'):format(args.kind, tostring(n.name), tostring(why)),
            'this is a property of the INSTRUMENT, not of the code — the reason names which premise (an unknown node, a language with no spec, a source that would not parse)',
            { code = nn(code), class = nn(optapply.CODE_CLASS[code]), node = n.id })
    end
    local notes = ledger_notes(plan)
    if #(plan.moves or {}) == 0 then
        -- candidates existed and EVERY ONE was declined. That is `refused`, and
        -- the ledger is its evidence rather than a note only.
        return {
            subject = { plan = NUL, kind = args.kind, node = node_row, verb = plan.verb },
            result = {}, absence = 'refused',
            absence_why = { premise = 'every-candidate-declined',
                why = ('%d candidate(s) were found in %s and every one was declined — this is a refusal by the verb\'s own soundness gates, NOT an absence of opportunities in the code'):format(#(plan.declined or {}), tostring(n.name)),
                evidence = { declined = plan.declined or {} } },
            notes = notes,
        }
    end
    local rows = {}
    for _, m in ipairs(plan.moves) do
        local row = { file = plan.rel }
        for k, v in pairs(m) do row[k] = v end
        rows[#rows + 1] = row
    end
    local pid = stash_plan(store, plan, 'optimize', { verb = VERB_OF_FAMILY['optimize'], args = args })
    return {
        subject = { plan = pid, kind = args.kind, verb = plan.verb, node = node_row,
            touched = plan.touched, generation = plan.generation, previewed = false },
        result = rows, notes = notes,
    }
end

--- ★★ THE VERB THE MEASUREMENT ASKED FOR (CART-0763 -> CART-0766 step D). A day
--- of real work was 15 commits, ZERO file moves, diffs `+158/-0` and `+130/-1`:
--- the work is INSERTION, and the write surface offered moving symbols and
--- hoisting loop-invariants. Zero of that day could have gone through the ladder
--- however reliable the ladder became — the binding constraint is
--- EDIT-VOCABULARY COVERAGE, not reliability.
---
--- ★ TWO INPUTS, ONE VERIFICATION. `member` is the text you wrote; `subs` fills
--- the container's own template holes. Both converge on "candidate text, spliced,
--- reparsed, matched against the members already there", so a caller choosing the
--- textual form gets exactly the checking the structural form gets.
local function v_txn_plan_declare(store, args)
    local n, bad = write_subject(store, args)
    if not n then return bad end
    local declare = require 'cartograph.declare'
    local subs
    if args.subs ~= nil and args.subs ~= NUL then
        subs = {}
        for k, v in pairs(args.subs) do subs[tostring(k)] = tostring(v) end
    end
    local member = (args.member ~= NUL) and args.member or nil
    if not member and not subs then
        return refuse('no-payload',
            'neither `member` nor `subs` was supplied, so there is nothing to add',
            'pass `member` with the source text you want inserted, or `subs` mapping the template\'s hole keys to their text — `node_declared` shows a container\'s holes')
    end
    local node_row = noderow(store, n.id)
    local plan, why, class = declare.plan(store, { node = n.id, member = member, subs = subs })
    if not plan then
        -- ⚠ A REFUSAL HERE IS USUALLY THE MOST INFORMATIVE ANSWER THE VERB GIVES,
        -- and it is not an ABSENCE: the container exists and was read. It says
        -- what the members actually look like, which is what a caller who guessed
        -- wrong needs. 70.6% of containers with two or more members share no
        -- shape at all, so this is the DOMINANT reply, not the exceptional one.
        return refuse('does-not-fit',
            ('cannot add to %s: %s'):format(tostring(n.name), tostring(why)),
            'the reason describes the CONTAINER, not your syntax — read what its members have in common and supply one of that shape, or edit the file directly if it has no shape to match',
            { node = n.id, name = n.name, class = nn(class) })
    end
    local pid = stash_plan(store, plan, 'declare', { verb = VERB_OF_FAMILY['declare'], args = args })
    return {
        subject = { plan = pid, verb = plan.verb, node = node_row,
            touched = plan.touched, generation = plan.generation, previewed = false },
        result = { { file = plan.shape.file, target = plan.target.name,
            member = plan.member } },
        notes = { { kind = 'guards', premise = 'what this plan will be checked against',
            why = 'the plan declares `parses` (the file still compiles) and `shape-preserved` (the inserted member still fits the container\'s element template, re-derived from the written text). Both run at apply and REFUSE rather than warn; neither claims the change is CORRECT.',
            evidence = { guards = plan.guards } } },
    }
end

--- ★★ THE VERB THE ARC'S OWN METRIC ASKED FOR (CART-0780). CART-0763 measured a
--- day's work, concluded "the work is INSERTION", and picked adding a table entry
--- as the commonest case; `txn_plan_declare` shipped for it. Re-running the same
--- metric over 24 commits: comment prose is 1171 of 2334 added lua/ lines
--- (50.2%) against the table-member case's 106 (4.5%). ELEVEN TIMES.
---
--- ★ THE STYLE IS SLICED FROM A REAL COMMENT AND TRIED, never declared. Candidate
--- prefixes come from comments in the file (then the project, since style is a
--- language-and-project property), and each is validated by splicing the ACTUAL
--- block at the ACTUAL position and requiring the code skeleton to be unchanged.
--- A shebang is excluded as a donor by a file-format rule.
local function v_txn_plan_annotate(store, args)
    local n, bad = write_subject(store, args)
    if not n then return bad end
    -- ⚠ NO `no-prose` RULE HERE, and one was written and MEASURED DEAD. `text` is
    -- declared `required`, so omitting it is a USAGE error the surface decides
    -- before this runs — more precise than any refusal this verb could give. And
    -- text that is PRESENT AND BLANK reaches the library, which refuses it by
    -- name. A rule reachable from neither direction is worse than no rule: it
    -- documents a disposition callers will never see.
    local text = (args.text ~= NUL) and args.text or nil
    local node_row = noderow(store, n.id)
    local plan, why, class = require('cartograph.annotate').plan(store, { node = n.id, text = text })
    if not plan then
        return refuse('cannot-annotate',
            ('cannot attach prose to %s: %s'):format(tostring(n.name), tostring(why)),
            'the reason describes the FILE\'s comment style or the definition\'s position, not your prose — a tree with no line comment anywhere cannot have one sliced from it',
            { node = n.id, name = n.name, class = nn(class) })
    end
    local pid = stash_plan(store, plan, 'annotate', { verb = VERB_OF_FAMILY['annotate'], args = args })
    local notes = ledger_notes(plan)
    notes[#notes + 1] = { kind = 'guards', premise = 'what this plan will be checked against',
        why = 'the plan declares `parses` (the file still compiles) and `comment-inert` (the edit changed only comments, re-derived from the written bytes). `parses` alone cannot answer the second: prose carrying a comment terminator can close the comment early and turn the rest into CODE, and the result may parse perfectly.',
        evidence = { guards = plan.guards } }
    notes[#notes + 1] = { kind = 'style-donor', premise = 'where the comment style came from',
        why = plan.donor == plan.target.file
            and 'the prefix was sliced from a comment in this same file'
            or ('this file holds no line comment, so the style was taken from %s — comment style is a language-and-project property, and the borrowing is disclosed rather than assumed'):format(tostring(plan.donor)),
        evidence = { donor = plan.donor, prefix = plan.prefix } }
    return {
        subject = { plan = pid, verb = plan.verb, node = node_row,
            touched = plan.touched, generation = plan.generation, previewed = false },
        result = { { file = plan.target.file, target = plan.target.name,
            lines = #plan.prose, prefix = plan.prefix } },
        notes = notes,
    }
end

-- ── verb: txn_preview ───────────────────────────────────────────────────────

--- ★ WHAT A GREEN PREVIEW DOES AND DOES NOT ASSERT (CART-0153 is the ticket that
--- owns this properly; this is the honest disclosure the write verbs need before
--- it lands). A preview is itself a PROJECTION, and a machine cannot see that a
--- diff was quietly partial. Two facts therefore ride on every preview: the bytes
--- come from THE SAME `plan.edit_of` the apply runs, so this is not a second
--- simulation that could drift from the first — and the apply still has four
--- late-bound rungs AFTER this diff, any of which may refuse.
local function preview_coverage_note()
    return { kind = 'preview-coverage', premise = 'the diff is a projection and has coverage',
        why = 'these bytes come from the SAME edit callback the apply runs (plan.edit_of), read off the CURRENT disk — a preview cannot drift from the apply because there is only one implementation. WHAT IT DOES NOT ASSERT: the apply runs four late-bound rungs after this diff (the graph generation still matches, every ref still resolves witness-clean, each file\'s stamp is unchanged, no buffer holds unsaved edits) and any of them may still refuse; and nothing here claims the result compiles, passes tests, or preserves behaviour.',
        evidence = { source = 'plan.edit_of',
            late_bound_rungs = { 'generation', 'refs-witness-clean', 'stamp-cas', 'no-dirty-buffers' } } }
end

-- ── verbs: txn_save / txn_load ──────────────────────────────────────────────
-- A PLAN HANDLE IS SESSION-SCOPED AND THAT IS THE PROBLEM THESE CLOSE. Planning
-- needs no write capability; applying does. So the useful shape is: plan on a
-- READ-ONLY host, hand the artifact over, apply on an armed one — and in between
-- the plan is a file a human can read. USER (2026-09-20): "so a read-only session
-- can switch to write and apply it once planned out."
--
-- ⚠⚠ THE GENERATION DOES NOT SURVIVE A SESSION AND THE STAMPS DO. `plan.generation`
-- is an INGEST COUNTER — two unrelated sessions both sit at 1 after one open, so
-- comparing it across a handoff is both false-negative and false-positive. What
-- carries real evidence is `plan.stamps`, which "pins each touched file's disk
-- stamp so `execute` can refuse on drift" (txn.lua). So `txn_load` VERIFIES EVERY
-- STAMP AGAINST DISK and only then re-bases the generation — the re-base is
-- LICENSED BY A FRESH CONTENT CHECK, never assumed.
-- ⚠ AND `previewed` IS RESET. `txn_apply` refuses a plan that has not been through
-- `txn_preview`, and preview is what re-runs the dry run against THIS graph. A
-- loaded plan carrying a previous session's tick would skip the one step that
-- re-derives it here.
local PLAN_DIR = 'plans'

local function plans_dir()
    return vim.fn.stdpath('state') .. '/cartograph/' .. PLAN_DIR
end

--- ★ WHERE A RECIPE MAY LAND (CART-1911). txn_save carries no `mutates` — the handoff
--- must work on a READ-ONLY host — and its `path` went straight to io.open(path, 'w'),
--- so over MCP any caller could overwrite any file this process can write (the CART-0607
--- audit overwrote a file outside the project from a read-only host). In the cockpit a
--- human typed the path; over the wire nobody did.
---
--- The bases: the plans directory always; the project root too, but only on a WRITABLE
--- host — a host that may edit the project may also leave a recipe in it, and no host
--- writes anywhere else. A relative path is a name under the plans directory. The
--- lexical rule is txn.contained's (CART-0577: no absolute remainder, no `..` segment);
--- it does not resolve symlinks, so this adds the two checks it disclaims: the deepest
--- existing directory on the way must really lie under the base, and the target itself
--- must not be a symlink (io.open follows one).
--- @return string? path, table? refusal
local function save_path(store, want, e)
    local dir = plans_dir()
    if not want or want == '' then
        vim.fn.mkdir(dir, 'p')
        return ('%s/%s-%d.json'):format(dir, tostring(e.family or 'plan'), os.time())
    end
    local bases = { dir }
    local root = store.data and store.data.root
    if M.WRITABLE and root and root ~= '' then bases[#bases + 1] = root end
    local function no(why)
        return nil, refuse('outside-plans-dir', why,
            M.WRITABLE and ('omit `path`, or name a file under %s or inside the project root'):format(dir)
                or ('omit `path`, or name a file relative to %s — a read-only host writes nowhere else'):format(dir))
    end
    local base, rel
    if want:match('^/') or want:match('^%a:[/\\]') then
        for _, b in ipairs(bases) do
            if want:sub(1, #b + 1) == b .. '/' then base, rel = b, want:sub(#b + 2); break end
        end
        if not base then
            return no(('%s is outside %s'):format(want, M.WRITABLE and 'the plans directory and the project root'
                or 'the plans directory (this host is read-only)'))
        end
    else
        base, rel = dir, want
    end
    local okc, why = require('cartograph.txn').contained(rel)
    if not okc then return no(why) end
    if base == dir then vim.fn.mkdir(dir, 'p') end
    local real_base = vim.uv.fs_realpath(base)
    if not real_base then return no(('%s does not exist'):format(base)) end
    local full = base .. '/' .. rel
    -- the deepest directory on the way that already exists: mkdir must not create through a link that leads out
    local probe = vim.fs.dirname(full)
    while #probe > #base and not vim.uv.fs_stat(probe) do probe = vim.fs.dirname(probe) end
    local real = vim.uv.fs_realpath(probe)
    if not real or (real ~= real_base and real:sub(1, #real_base + 1) ~= real_base .. '/') then
        return no(('%s leads out of %s through a symbolic link'):format(want, base))
    end
    local st = vim.uv.fs_lstat(full)
    if st and st.type == 'link' then
        return no(('%s is a symbolic link; a recipe is written to a plain file'):format(want))
    end
    vim.fn.mkdir(vim.fs.dirname(full), 'p')
    return full
end

local function v_txn_save(store, args)
    local e, bad = held_plan(store, args.plan)
    if not e then return bad end
    -- ⚠⚠ THE RECIPE, NOT THE PLAN — AND THAT IS NOT A SIMPLIFICATION, IT IS THE
    -- ONLY THING THAT CAN CROSS. A plan carries `edit_of`, a closure; measured,
    -- `vim.json.encode` refuses it: "Cannot serialise function: type not
    -- supported". schema.lua declared the distinction before this verb existed —
    -- "AN INVOCATION SURVIVES A GENERATION BUMP; A PLAN DOES NOT" — and trying to
    -- save the plan is what proved it.
    if not e.invocation or not e.invocation.verb then
        return refuse('unrecordable-plan',
            ('plan %s was minted without recording its invocation, so it cannot be'
                .. ' re-derived elsewhere'):format(e.id),
            'this is a gap in that planner, not in the plan — it must pass its verb and args to stash_plan')
    end
    local schema = require 'cartograph.schema'
    local art = schema.stamp('recipe', {
        steps = { { verb = e.invocation.verb, args = e.invocation.args or {} } },
        root = e.root, family = e.family, saved_at = os.time(),
        -- the WITNESS: present only if this plan was previewed, because only then
        -- did a human see anything. Its absence is honest, not a default.
        reviewed = e.reviewed,
    })
    local path, outside = save_path(store, args.path, e)
    if not path then return outside end
    local okj, body = pcall(vim.json.encode, art)
    if not okj then
        return refuse('unencodable-recipe', ('the invocation could not be encoded: %s')
            :format(tostring(body)), 'an argument of that verb is not data')
    end
    local fh, ferr = io.open(path, 'w')
    if not fh then
        return refuse('unwritable-path', ('cannot write %s: %s'):format(path, tostring(ferr)),
            'pass a `path` this process may write, or omit it for the state directory')
    end
    fh:write(body); fh:close()
    return { subject = { plan = e.id, path = path },
             result = { { path = path, verb = e.invocation.verb, family = nn(e.family),
                 note = 'a RECIPE: the invocation, re-derived on load — not the plan itself' } } }
end

local function v_txn_load(store, args)
    local path = args.path
    if not path or path == '' then
        return refuse('no-path', 'txn_load needs the `path` a recipe was saved to',
            'call txn_save first; its row carries the path')
    end
    local fh = io.open(path, 'r')
    if not fh then
        return refuse('unreadable-path', ('cannot read %s'):format(tostring(path)),
            'check the path from the txn_save row')
    end
    local body = fh:read('*a'); fh:close()
    local okj, art = pcall(vim.json.decode, body)
    if not okj or type(art) ~= 'table' then
        return refuse('unreadable-recipe', ('%s is not a saved recipe'):format(path),
            'this file was not written by txn_save')
    end
    -- ⚠ THREE REFUSALS, NOT ONE. schema.replayable distinguishes no-version /
    -- older / newer, and rendering them alike would hide which the operator can fix.
    local schema = require 'cartograph.schema'
    local sok, swhy = schema.replayable('recipe', art.version)
    if not sok then
        return refuse('recipe-schema', tostring(swhy), 're-plan it against this graph')
    end
    local root = (store.data or {}).root
    if art.root ~= root then
        return refuse('foreign-recipe', ('that recipe was built against %s and this host serves %s')
            :format(tostring(art.root), tostring(root)), 'load it on the host that serves its root',
            { candidates = { band_row(art.root) } })
    end
    local step = (art.steps or {})[1]
    if type(step) ~= 'table' or not step.verb then
        return refuse('unreadable-recipe', 'the recipe carries no step',
            'this file was not written by txn_save')
    end
    -- ★★ ONLY A VERB THAT MINTS A PLAN IS REPLAYED (CART-1912). txn_save only ever writes a planner's
    -- invocation, but the FILE can come from anywhere, and this used to answer whatever verb it named:
    -- measured, a recipe stepping txn_undo rolled back an applied edit on load with no preview, and on a
    -- read-only host one stepping toolbelt_run ran its Lua. The set is DERIVED from the table stash_plan's
    -- invocations are drawn from, never listed here — a new planner joins it by being registered there.
    -- ⚠ ONE STEP, as txn_save writes: a second would be replayed by nobody and reported by nothing.
    local replayable = {}
    for _, verb in ipairs(M.planners()) do replayable[verb] = true end -- (and a `mints` verb: transplant, CART-1923)
    if not replayable[step.verb] or #art.steps ~= 1 then
        local names = vim.tbl_keys(replayable); table.sort(names)
        return refuse('unreplayable-step',
            #art.steps ~= 1 and ('the recipe carries %d steps; txn_save writes exactly one'):format(#art.steps)
                or ('the recipe steps `%s`, which mints no plan — a recipe replays only a planner (%s)')
                    :format(tostring(step.verb), table.concat(names, ', ')),
            'this file was not written by txn_save; call that verb directly if it is what you meant')
    end
    -- ★ RE-DERIVED, NOT RESTORED. The verb runs again against THIS graph, so a
    -- tree that moved either re-plans cleanly or refuses on the planner's own
    -- terms — there is no stale offset to smuggle across, because nothing about
    -- the old plan is carried.
    local d = M.answer(store, step.verb, step.args or {})
    if not d.ok then
        return refuse('replan-refused',
            ('re-deriving %s refused: %s'):format(step.verb,
                tostring(type(d.refusal) == 'table' and d.refusal.reason or d.absence)),
            'the recipe records what to ask for; the answer is the graph\'s')
    end
    local pid = d.subject and d.subject.plan
    -- ⚠ ok WITH NO PLAN IS NOT A LOAD (CART-1912). A planner that re-derives to nothing (the tree moved and
    -- the candidate is gone) answers ok with an absence; passing that through as a successful load handed
    -- the caller plan = nil under ok = true. Nothing is held, so the load refuses and carries the reason.
    if pid == nil or pid == NUL then
        return refuse('no-plan-minted',
            ('re-deriving %s minted no plan here: %s'):format(step.verb,
                tostring(d.absence_why and (type(d.absence_why) == 'table' and (d.absence_why.why or vim.inspect(d.absence_why))
                    or d.absence_why) or d.absence or 'no plan handle in the answer')),
            'the tree no longer offers what this recipe asked for; re-plan against it')
    end
    -- ★★★ THE WITNESS CHECK — what makes "derive the plan from the recipe" safe
    -- for a REVIEW handoff. Re-derivation answers "ask for this again"; a review
    -- promised "apply what I read". Those differ exactly when the tree moved
    -- between save and load, which is the normal case for a handoff that is not
    -- instant. So if the saved recipe carries digests of the after-images its
    -- author previewed, the freshly derived plan is dry-run here and compared.
    -- ⚠ A MISMATCH IS A REFUSAL, NOT A WARNING. The armed session would otherwise
    -- apply an edit whose only review was of a different edit.
    -- ★★★ A MISMATCH ASKS FOR REVIEW; IT DOES NOT REFUSE. The first cut returned
    -- `review-stale` and DROPPED the plan, which was wrong twice: the plan is
    -- perfectly valid — it re-derived cleanly against this tree — and it was
    -- already unapplyable, because `txn_apply` will not take a plan that has not
    -- been previewed HERE. The refusal was redundant with that gate and threw
    -- away a usable answer to enforce it.
    -- ⚠ THE DIFFERENCE IS NOT WRONG, IT IS UNREVIEWED, and those are different
    -- claims. hazard.lua's rule applies: a hazard is a row that SAYS HOW TO
    -- DISCHARGE IT — here, preview it and read the new edit.
    local reviewed_match, changed = nil, {}
    if art.reviewed and next(art.reviewed) ~= nil and pid then
        local held = M._plans[pid]
        local txn = require 'cartograph.txn'
        local _, after = txn.dryrun(store, held.plan)
        for rel, want in pairs(art.reviewed) do
            local got = after and after[rel] ~= nil and vim.fn.sha256(tostring(after[rel])) or nil
            if got ~= want then changed[#changed + 1] = rel end
        end
        table.sort(changed)
        reviewed_match = #changed == 0
    end
    local notes = {}
    if reviewed_match == false then
        notes[#notes + 1] = ('THE DERIVED EDIT IS NOT THE ONE THAT WAS REVIEWED: %d file(s)'
            .. ' differ (%s). The tree moved since this recipe was saved, so the plan below'
            .. ' is valid but UNREAD. Preview it and review the new edit before applying —'
            .. ' txn_apply will refuse it until you do.')
            :format(#changed, table.concat(changed, ', '))
    elseif reviewed_match == nil then
        notes[#notes + 1] = 'this recipe was saved without a preview, so it carries no record'
            .. ' of what its author saw and nothing here can compare against one'
    end
    return { subject = { plan = pid, path = path },
             result = { { plan = nn(pid), verb = step.verb, family = nn(art.family),
                 previewed = false,
                 reviewed_match = reviewed_match == nil and NUL or reviewed_match,
                 review_changed = #changed > 0 and changed or nil,
                 note = 're-derived against this graph; preview it before applying' } },
             notes = #notes > 0 and notes or nil }
end

local function v_txn_preview(store, args)
    local e, bad = held_plan(store, args.plan)
    if not e then return bad end
    local txn = require 'cartograph.txn'
    -- ONE staging for preview and apply (txn.stage): a preview refuses exactly what the apply would
    local staged, err, class = txn.stage(store, e.plan)
    if not staged then
        return refuse('preview-refused',
            ('plan %s could not be dry-run: %s'):format(e.id, tostring(err or 'the dry run produced nothing')),
            'the reason is the transaction layer\'s own; re-plan once its premise holds',
            { class = nn(class) })
    end
    local before, after = staged.before, staged.after
    e.previewed = true
    -- ★★★ WHAT WAS REVIEWED, AS A DIGEST. A recipe re-derives the plan on load,
    -- and re-derivation against a moved tree can hand the armed session an edit
    -- NOBODY READ. Recording sha256 of each after-image here — the very bytes
    -- this preview is about to show — lets `txn_load` prove the derivation it
    -- just made is the same edit, or refuse. Digests, not text: the point is
    -- equality, and a plan's after-images are the working tree.
    e.reviewed = {}
    for _, rel in ipairs(e.plan.touched) do
        if after[rel] ~= nil then
            e.reviewed[rel] = vim.fn.sha256(tostring(after[rel]))
        end
    end
    local rows = {}
    for _, rel in ipairs(e.plan.touched) do
        local b, a = before[rel], after[rel]
        if a ~= nil then
            local added, removed = file_delta(b, a)
            if added + removed > 0 then
                rows[#rows + 1] = { file = rel, created = (b == false),
                    added = added, removed = removed,
                    diff = txn.difftext({ [rel] = b }, { [rel] = a }, { rel }) }
            end
        end
    end
    local notes = ledger_notes(e.plan)
    notes[#notes + 1] = preview_coverage_note()
    -- ★ WHAT THE PLAN'S DECLARED GUARDS SAID ABOUT THESE BYTES (CART-1038). The dry run has
    -- computed them since CART-0769; without this note an agent met a guard FAIL only as the
    -- apply's refusal, after the review it should have shaped.
    local pg = require 'cartograph.planguards'
    local gv, npass = {}, 0
    for _, r in ipairs(e.plan.guard_verdicts or {}) do
        if r.verdict == pg.PASS then npass = npass + 1 end
        gv[#gv + 1] = { guard = r.guard, verdict = r.verdict, file = r.file, why = r.why }
    end
    notes[#notes + 1] = { kind = 'guard-verdicts',
        premise = 'the plan\'s declared guards, run on this preview\'s before/after text',
        why = table.concat(pg.lines(e.plan.guard_verdicts), ' · '),
        evidence = { passed = npass, verdicts = gv } }
    local subject = { plan = e.id, verb = e.plan.verb, touched = e.plan.touched,
        creates = creates_list(e.plan), generation = e.gen, previewed = true }
    if #rows == 0 then
        return { subject = subject, result = {}, absence = 'absent',
            absence_why = { premise = 'no-textual-change',
                why = ('plan %s ran over %d file(s) and every one came back byte-identical — the plan is well-formed and would write nothing'):format(e.id, #e.plan.touched),
                evidence = { touched = e.plan.touched } },
            notes = notes }
    end
    return { subject = subject, result = rows, notes = notes }
end

-- ── verb: journal_list ──────────────────────────────────────────────────────

--- METADATA ONLY, AND THAT IS A DESIGN DECISION, NOT A CLIP. A journal entry
--- holds every touched file's FULL before- and after-text — that is what makes
--- undo byte-exact — so listing them whole would put a copy of the working tree
--- on the wire for a question that asked "what happened here". journal_get serves
--- one entry's diff when a caller actually wants the bytes.
local function v_journal_list(store, args)
    local journal = require 'cartograph.journal'
    local root = (store.data or {}).root
    local entries = journal.list(root)
    local limit = math.floor(tonumber(args.limit) or 25)
    local want = args.status
    if want == '' then want = nil end
    local undo_target
    for _, e in ipairs(entries) do
        if e.status == 'applied' then undo_target = e.id break end
    end
    local rows, matched, clipped = {}, 0, 0
    for _, e in ipairs(entries) do
        if not want or e.status == want then
            matched = matched + 1
            if #rows < limit then
                rows[#rows + 1] = { id = e.id, ts = nn(e.ts),
                    when = os.date('%Y-%m-%dT%H:%M:%S', e.ts or 0),
                    verb = nn(e.verb), status = nn(e.status),
                    files = sorted_keys(e.files),
                    abort_reason = nn(e.abort_reason),
                    -- the ONE entry txn_undo would roll back, marked, so a caller
                    -- does not have to re-derive journal.last's rule
                    undoable = (e.id == undo_target) }
            else clipped = clipped + 1 end
        end
    end
    local notes = { { kind = 'metadata-only', premise = 'what these rows omit',
        why = 'these rows carry no file CONTENT: a journal entry holds the full before- and after-text of every file it touched (that is what makes undo byte-exact), and shipping it here would put a copy of the tree on the wire. Call journal_get with an `id` for one entry\'s diff.',
        evidence = { entries = #entries } } }
    if clipped > 0 then
        notes[#notes + 1] = { kind = 'clipped', premise = 'limit',
            why = ('%d further entr(ies) matched and were not returned (limit %d)'):format(clipped, limit),
            evidence = { matched = matched, limit = limit } }
    end
    if #rows == 0 then
        if want and #entries > 0 then
            return { result = {}, absence = 'absent',
                absence_why = { premise = 'no-entry-with-that-status',
                    why = ('%d journal entr(ies) exist for this root and none has status %q'):format(#entries, tostring(want)),
                    evidence = { entries = #entries, status = want } },
                notes = notes }
        end
        return { result = {}, absence = 'absent',
            absence_why = { premise = 'no-transactions',
                why = ('no transaction has ever been journalled for %s — the journal is empty, which is a fact about this root\'s history and not about the instrument'):format(tostring(root)),
                evidence = { root = nn(root) } },
            notes = notes }
    end
    return { result = rows, notes = notes }
end

-- ── verb: journal_get ───────────────────────────────────────────────────────

local function v_journal_get(store, args)
    local journal = require 'cartograph.journal'
    local root = (store.data or {}).root
    local all = journal.list(root)
    local target
    for _, e in ipairs(all) do
        if e.id == args.id then target = e break end
    end
    if not target then
        return refuse('unknown-entry',
            ('no journal entry %q for %s (%d entr(ies) recorded)'):format(tostring(args.id), tostring(root), #all),
            'call journal_list and use an `id` from one of its rows')
    end
    local txn = require 'cartograph.txn'
    local rows, nodiff = {}, {}
    for _, rel in ipairs(sorted_keys(target.files)) do
        local f = target.files[rel] or {}
        -- NOT `f.absent and false or f.before`: `x and false or y` is ALWAYS y in
        -- Lua, so a CREATED file's before-text came back nil and its diff was
        -- silently null — the one row a caller most wants to see. The journal's
        -- `false` means "this file did not exist", which is a value, not a flag.
        local b
        if f.absent then b = false else b = f.before end
        local row = { file = rel, created = f.absent or false,
            before_hash = nn(f.before_hash), after_hash = nn(f.after_hash),
            diff = NUL, added = NUL, removed = NUL }
        if f.after ~= nil and b ~= nil then
            row.diff = txn.difftext({ [rel] = b }, { [rel] = f.after }, { rel })
            row.added, row.removed = file_delta(b, f.after)
        else
            nodiff[#nodiff + 1] = rel
        end
        rows[#rows + 1] = row
    end
    local notes = {}
    if #nodiff > 0 then
        -- an entry with no after-content is not a broken record: `pending` and
        -- `aborted` entries exist precisely so a crash mid-apply leaves evidence.
        -- Saying WHICH of the two shapes this is beats a null with no explanation.
        notes[#notes + 1] = { kind = 'no-after-content', premise = 'the entry never committed',
            why = ('%d file(s) have no after-content, so no diff exists for them — the entry is %s (a pending or aborted entry keeps its BEFORE content, which is what a manual rollback needs), or it predates after-content records'):format(#nodiff, tostring(target.status)),
            evidence = { files = nodiff, status = nn(target.status) } }
    end
    local subject = { journal = target.id, verb = nn(target.verb),
        status = nn(target.status), ts = nn(target.ts),
        when = os.date('%Y-%m-%dT%H:%M:%S', target.ts or 0),
        -- the journal calls this field `plan`; it is surfaced as `desc` because
        -- on THIS surface `subject.plan` already means a live plan HANDLE, and
        -- two different things under one name is how a caller applies the wrong
        -- one. It is the apply's own description of what it did (refs, never
        -- ids — the journal's rule), kept verbatim.
        desc = nn(target.plan), abort_reason = nn(target.abort_reason) }
    if #rows == 0 then
        return { subject = subject, result = {}, absence = 'absent',
            absence_why = { premise = 'entry-touched-no-file',
                why = ('journal entry %s records no touched file'):format(target.id),
                evidence = { id = target.id } }, notes = notes }
    end
    return { subject = subject, result = rows, notes = notes }
end

-- ── verb: txn_apply ─────────────────────────────────────────────────────────

--- ★ APPLY WILL NOT WRITE A PLAN NOBODY HAS LOOKED AT. The design's flow is
--- declare → PREVIEW → hazard → confirm → apply, and on a machine transport the
--- preview step is the only thing standing between "an agent proposed an edit"
--- and "an agent made one". Requiring the same handle to have been through
--- txn_preview costs one call and turns the human-facing convention into an
--- enforced precondition. It is the ONLY precondition added here; the four
--- late-bound rungs are the family's and are untouched.
local function v_txn_apply(store, args)
    local e, bad = held_plan(store, args.plan)
    if not e then return bad end
    if not e.previewed then
        return refuse('unpreviewed',
            ('plan %s has never been diffed — txn_apply does not write bytes no caller has seen'):format(e.id),
            'call txn_preview with this same plan id, read the diff it returns, then call txn_apply again')
    end
    -- ★★★ NO DISPATCH. `txn.apply` runs any plan, because the plan carries what used
    -- to be verb code — refspecs, guards, edit_of, desc, and (where a verb touches
    -- host state) precheck and consume. USER, CART-0982: "It would be better if we
    -- didn't need to write verb's plan semantics by hand".
    --
    -- ⚠ WHAT WAS HERE, AND WHY IT IS WORTH THE COMMENT: a table from plan family to
    -- the module whose `apply` to call, plus a conditional for `optimize` because
    -- optapply alone returned `(ok, entry|why)`. Before the table it was an if/elseif
    -- ending in an `else` that called optapply for EVERY unnamed family, so three
    -- verbs could plan and preview and never apply, and said "nothing applicable"
    -- while doing it (CART-0878). Each fix left one more copy of one relation; this
    -- deletes the relation.
    local entry, why = require('cartograph.txn').apply(store, e.plan)
    if not entry then
        return refuse('apply-refused',
            ('plan %s was NOT applied: %s'):format(e.id, tostring(why)),
            'nothing was written. The reason is the verb\'s own, from the late-bound ladder every apply runs (the graph generation still matches, every ref still resolves witness-clean, each file\'s stamp is unchanged, no buffer holds unsaved edits) — satisfy the premise it names and plan again',
            { plan = e.id, verb = e.plan.verb })
    end
    -- CONSUMED. An applied plan describes a tree that no longer exists; leaving
    -- the handle live would let a caller apply the same edit twice, and the
    -- second one would be caught by a stamp CAS rather than by its own name.
    M._plans[e.id] = nil
    M._applied[entry.id] = true -- (CART-1917: what THIS host applied, so a bare txn_undo can say when it popped another's)
    local rows = {}
    for _, rel in ipairs(sorted_keys(entry.files)) do
        local f = entry.files[rel] or {}
        local b -- see journal_get: `f.absent and false or f.before` is a Lua trap
        if f.absent then b = false else b = f.before end
        local added, removed = file_delta(b, f.after)
        rows[#rows + 1] = { file = rel, created = f.absent or false,
            added = added, removed = removed }
    end
    local notes = ledger_notes(e.plan)
    notes[#notes + 1] = { kind = 'undo', premise = 'this write is reversible',
        why = ('journal entry %s holds every touched file\'s exact before-content; txn_undo { journal = %q } restores them byte-for-byte, and refuses if any of them has changed since, or if a newer entry was applied after it'):format(entry.id, entry.id),
        evidence = { journal = entry.id } }
    return {
        subject = { plan = e.id, journal = entry.id, verb = nn(entry.verb),
            status = nn(entry.status), touched = sorted_keys(entry.files) },
        result = rows, notes = notes,
    }
end

-- ── verb: selection (CART-2101) ─────────────────────────────────────────────
-- THE LIST PANE'S CURRENT ITEM, AS THE SOURCE SHARES IT. The pane publishes what is under its cursor (an item: node +
-- typed position, or a non-item row's kind); a PROTOCOL client sees it only when the source opted in to share, and never
-- the content of a local-only row (live runtime values) — it gets `shared = false`, "not shared". A headless host has no
-- pane: absent, not an error.
local function v_selection(store)
    local sym = package.loaded['cartograph.panes.symbols']
    if not (sym and sym.win and vim.api.nvim_win_is_valid(sym.win)) then
        return { result = {}, absence = 'absent', absence_why = { premise = 'no-pane',
            why = 'this host has no list pane open — a headless agent host serves no selection', evidence = {} } }
    end
    local ps, why = sym.protocol_selection()
    if not ps then
        return { result = {}, absence = 'absent', absence_why = { premise = tostring(why),
            why = 'the list pane has published no selection yet (the cursor has not settled since it opened)', evidence = {} } }
    end
    if not ps.shared then return { subject = { shared = false }, result = { { shared = false, why = ps.why } } } end
    local row = { shared = true, kind = ps.kind, node = nn(ps.node), level = nn(ps.level), file = nn(ps.file) }
    if ps.pos then
        local P = require 'cartograph.pos'
        row.line = P.line(ps.pos, 1)
        if ps.pos.col then -- (a column crosses into protocol 2's CHARACTER units through its line's text)
            local nd = ps.node and store.node(ps.node)
            local f = ps.file or (nd and nd.file)
            local q = f and P.to(ps.pos, 'AGENT', line_text(store, f, row.line))
            row.col = q and q.col or nil
        end
    end
    return { subject = { shared = true, kind = ps.kind }, result = { row } }
end

-- ── verb: txn_undo ──────────────────────────────────────────────────────────

local function v_txn_undo(store, args)
    local journal = require 'cartograph.journal'
    local root = (store.data or {}).root
    local id = args and args.journal
    if id == '' then id = nil end
    local entry, why, class = journal.rollback(root, id)
    if not entry and class == 'unknown-entry' then
        return refuse('unknown-entry', why, 'call journal_list and pass the `id` of an applied entry')
    elseif not entry and class == 'not-applied' then
        return refuse('not-applied', why, 'call journal_list and pass the `id` of an applied entry')
    elseif not entry and class == 'not-latest' then
        return refuse('not-latest', why,
            'roll the newer entries back first (each by its own id), or leave this one: it is not undone out of order, because restoring its before-content would erase what the newer ones wrote')
    elseif not entry then
        return refuse('undo-refused',
            ('nothing was restored: %s'):format(tostring(why)),
            'the journal refuses a rollback that would clobber edits made since the apply — inspect the entry with journal_get, reconcile the drifted files yourself, and the entry stays available')
    end
    local touched = sorted_keys(entry.files)
    local notes = {}
    if not id and not M._applied[entry.id] then
        -- (CART-1917: a BARE undo pops the newest entry whoever applied it — say so when it was not this host's)
        notes[#notes + 1] = { kind = 'not-this-host', premise = 'a bare txn_undo rolls back the newest applied entry',
            why = ('journal entry %s was not applied by this host — another client or session on the same root applied it; pass `journal` to undo only your own'):format(entry.id),
            evidence = { journal = entry.id } }
    end
    -- the graph must be re-read or every later answer describes bytes that are
    -- no longer on disk; a refusal here is reported, never swallowed
    local okr, rok, rwhy = pcall(require('cartograph.refresh').files, touched)
    if not okr or not rok then
        notes[#notes + 1] = { kind = 'stale-graph', premise = 'files restored, graph not re-read',
            why = ('the files are restored on disk but the graph refresh refused (%s) — every answer from this host now describes the PRE-undo bytes until the graph is re-read'):format(tostring(okr and rwhy or rok)),
            evidence = { files = touched } }
    end
    local rows = {}
    for _, rel in ipairs(touched) do
        local f = entry.files[rel] or {}
        rows[#rows + 1] = { file = rel,
            restored = f.absent and 'deleted' or 'before-content',
            -- an apply that CREATED the file undoes to its deletion, never to an
            -- empty husk (journal.lua's own rule, surfaced so a caller sees it)
            created_by_the_apply = f.absent or false }
    end
    if #rows == 0 then
        return { subject = { journal = entry.id, verb = nn(entry.verb) },
            result = {}, absence = 'absent',
            absence_why = { premise = 'entry-touched-no-file',
                why = ('journal entry %s was rolled back and recorded no touched file'):format(entry.id),
                evidence = { id = entry.id } }, notes = notes }
    end
    return {
        subject = { journal = entry.id, verb = nn(entry.verb),
            status = nn(entry.status), touched = touched },
        result = rows, notes = notes,
    }
end

-- ── THE FOURTH AXIS: WHAT A VERB IS ADDRESSED AT (CART-0972) ────────────────
-- `needs_calls` is about the GRAPH, `mutates` about the HOST, `langs` about the
-- SUBJECT'S LANGUAGE. This says what the subject IS, and it exists because an agent
-- holding a finding could not tell which verbs its handle even fits.
--
-- ★★★ THE ROUTING QUESTION'S ANSWER TURNED OUT TO BE THIS, NOT A TABLE. CART-0972 was
-- opened to design a finding -> planner map and warned against it in the same breath
-- (dec/134: a fence describes its instances, not the class). Measured instead: what a
-- finding row HOLDS and what a planner NEEDS are the SAME FOUR FIELDS — node, ref,
-- file, line. There was no relation to invent; there was one accessor missing
-- (CART-0976, a position could not name a definition) and one fact nobody stated,
-- which is this.
--
--   'node'         addressed by the full ADDRESS: node | ref | file+line
--   'node-handle'  node | ref only — no position (declare, annotate)
--   'statement'    the full node address, optionally narrowed to ONE statement inside it by `target_line` (1-based,
--                  the same base as `line`); without it the whole function is the subject (CART-1976, CUI-0009 b).
--                  (a line RANGE of a file is `region`, below — CART-1931)
--   'set'          a SET of nodes (moveset's seed / seed_refs)
--   'position'     a file+line that is not resolved to a definition (why, node_at)
--   'plan'         a plan handle from a txn_plan_* verb
--   'journal'      a journal entry id
--   'path'         a file path on disk (txn_load)
--   'region'       a file path and a line range in it — `file`, `from`, `to` (txn_plan_text, CART-1931)
--   'query'        a search or a from/to pair — NOT a subject you can hold
--   'graph'        the whole graph; no subject at all
--
-- ⚠ DECLARED, NOT INFERRED, AND FENCED WHERE INFERENCE CAN DECIDE. The addressable
-- shapes ARE derivable from the arg names, and tests/agentwrite_spec.lua checks every
-- one against them; the query-shaped verbs are not (a `from`/`to` pair and a `name`
-- filter look alike to a deriver and mean different things). Declaring all of them and
-- checking the half that can be checked is the `@langs` pattern — the alternative, a
-- deriver with special cases, would make the answer agree with whatever the args say
-- rather than with what the verb means.
--
-- ⚠ AND IT IS NOT IN THE MCP TOOL DESCRIPTION, unlike `langs`. The inputSchema already
-- names `node`/`ref`/`file`/`line` on every tool, so a client reading tools/list can
-- see the shape; `langs` had no other expression and had to be written out. A second
-- rendering of something already visible is a thing to keep in sync for nothing.

-- ── THE FIFTH AXIS: WHAT QUESTION A VERB ANSWERS (CART-1976, CUI-0009 b) ─────
-- `summary` says it in prose, and nothing machine-readable did, so an agent could not ask "which other verb answers
-- this?" — the question a refusal's candidates need (CART-1979). The vocabulary is NOT invented here: each value is a
-- `## ` heading of the skill's question index (.claude/skills/cartograph/references/questions.md), which is where a
-- reader already looks for "question -> instrument", and tests/agentwrite_spec.lua fences that every heading below
-- exists there verbatim, every verb declares exactly one, every value is used, and the verb is NAMED in its section.
-- ★ ONE QUESTION PER VERB, deliberately: two verbs that answer the same question are ALTERNATIVES for each other, and a
-- multi-valued field would make every planner an alternative for every other one through a shared "change it".
M.ANSWERS = {
    { 'where-is-it', 'Where is it?' },
    { 'who-uses-it', 'Who uses it?' },
    { 'what-it-uses', 'What does it use?' },
    { 'graph-right', 'Is the graph right? Did something drift?' },
    { 'already-here', 'Is it already here? (ask BEFORE implementing something or searching elsewhere)' },
    { 'reach-for', 'What does the tree reach for? (environment, dependencies)' },
    { 'dead-or-alive', 'Dead or alive?' },
    { 'templates', 'Templates, clones, the algebra' },
    { 'performance', 'Performance' },
    { 'deployment', 'What does the deployment do? (Kubernetes, Helm, kustomize)' },
    { 'change-it', 'Change it: what would the edit be?' },
    { 'review-apply', 'Review, apply or take back a change' },
    { 'what-changed', 'What changed?' },
}
M.QUESTION = {}
for _, a in ipairs(M.ANSWERS) do M.QUESTION[a[1]] = a[2] end

-- ── THE SIXTH AXIS: WHAT A VERB'S OWN RUN MAY REFUSE WITH (CART-1982) ────────
-- The central gate's refusals are declared by their axes (mutates, needs_calls, needs, langs, the catalogue). The ones
-- a run raises itself depend on the ARGUMENTS — an unknown file, a stale ref, two profiles that cannot be compared — and
-- were undeclared: 44 distinct rules a catalogue reader could not see. `refuses` is that closed set, per verb. It is
-- NOT hand-maintained in the sense that matters: tests/refuses_spec.lua DERIVES each verb's set from this file's own
-- graph (its run's cone, the literal rule at every `refuse` call inside it) and requires the declaration to EQUAL it,
-- and M.answer discloses a refusal whose rule is not declared as an envelope bug.

-- ── THE VERB TABLE ──────────────────────────────────────────────────────────
-- `absences` lists the absence values a verb can actually produce. It is
-- documentation an agent can read, and it is a standing question to the next
-- implementer: a value listed here that no branch emits is CART-0580 again.

--- THE ADDRESSING ARGUMENTS, declared ONCE and shared by every verb that is
--- about a node. THREE WAYS IN, and they are not equivalent:
---   node  the SESSION id — exact, free, and dead the moment the file is edited
---   ref   the DURABLE handle from the same row — survives edits, survives a
---         rename by witness, and REFUSES (rule `stale-ref`) rather than landing
---         on the wrong node when it cannot tell same-named siblings apart
---   file+line  a position, resolved to the innermost enclosing function
--- Sharing the table is not just brevity: it is what guarantees a verb added
--- later cannot accidentally accept an id without also accepting a ref.
--- ★ `id` IS AN ALIAS OF `node` (CART-2312): every row names this handle `id`, so a caller copying it passes `id`
--- (flowpath FLOW-0038's edges_callers {id}). The same reading as CART-1936's `name` for `query`; no verb taking a
--- node has an `id` of another meaning (the journal verbs' `id` is on verbs that take no node).
local ADDRESS = {
    { name = 'node', type = 'string', desc = 'an `id` from a node_find / node_at row (this graph generation only)', aliases = { 'id' } },
    { name = 'ref', type = 'object', shape = 'ref',
        desc = 'or the DURABLE `ref` from the same row — {file, kind, name, ordinal?, witness?}; a ref that no longer resolves REFUSES with rule `stale-ref` rather than guessing' },
    { name = 'file', type = 'string', desc = 'or address by position: path' },
    { name = 'line', type = 'integer', desc = 'or address by position: 1-based line inside a function' },
}

-- ── KUBERNETES AND HELM (CART-1048, CART-1297): the k8s post-pass's findings, a chart rendered by Helm itself with its
-- silent-success lints, and a plain chart's stages. Nothing is written: a render goes to a temp directory.
local function k8s_rows(s, rows)
    for _, d in ipairs(s.soft and s.soft.dangling or {}) do rows[#rows + 1] = { finding = 'dangling-reference', message = d } end
    for _, d in ipairs(s.soft and s.soft.empty or {}) do rows[#rows + 1] = { finding = 'selector-matches-nothing', message = d } end
    for _, d in ipairs(s.dangling or {}) do rows[#rows + 1] = { finding = 'one-sided-peer', message = d } end
    for _, x in ipairs(s.exposed or {}) do rows[#rows + 1] = { finding = x.finding, file = x.file, line = x.line, message = x.message } end
    -- (the FIELD SCHEMA: unknown fields and wrong types, at their lines — CART-1308)
    for _, f in ipairs(s.schema or {}) do
        rows[#rows + 1] = { finding = 'schema-' .. f.problem, message = require('cartograph.k8sschema').text(f), file = f.file, line = f.line, path = f.path }
    end
    -- (the DELETION FRONTIER: candidates and dark rows, never a delete list — CART-0139)
    for _, d in ipairs(s.orphans and s.orphans.candidates or {}) do rows[#rows + 1] = { finding = 'orphan-candidate', message = d } end
    for _, d in ipairs(s.orphans and s.orphans.dark or {}) do rows[#rows + 1] = { finding = 'orphan-dark', message = d } end
    return rows
end
local function k8s_notes(s)
    local notes = {}
    if s.soft then
        notes[#notes + 1] = { kind = 'soft-edges', premise = 'derived-api', why = ('%d resolved, %d selector edges, %d cluster-provided, %d optional, %d implicit'):format(
            s.soft.resolved, s.soft.selects, s.soft.cluster, s.soft.optional, s.soft.implicit), evidence = { table = nn(require('cartograph.k8s')._api and require('cartograph.k8s')._api.stamp) } }
    end
    for _, r in ipairs(s.refusals or {}) do notes[#notes + 1] = { kind = 'refused-document', premise = 'k8s-read', why = r } end
    if #(s.chart_roots or {}) > 0 then notes[#notes + 1] = { kind = 'chart-root', premise = 'templated', why = 'chart roots ' .. table.concat(s.chart_roots, ', ') .. ': read them rendered with helm_chart' } end
    return notes
end
local function v_k8s_findings(store)
    local s = store.data and store.data.k8s
    if not s or (s.files or 0) == 0 then
        return { result = {}, absence = 'absent', absence_why = { premise = 'no-manifests',
            why = s and ('no Kubernetes manifest read (%d document(s) refused)'):format(s.refused or 0) or 'the k8s post-pass found no manifest in this graph',
            evidence = { refused = nn(s and s.refused) } } }
    end
    local rows = k8s_rows(s, {})
    if #rows > 0 then return { result = rows, notes = k8s_notes(s) } end
    return { result = {}, absence = 'absent', absence_why = { premise = 'clean', why = ('%d manifest(s), %d document(s): every reference resolved, every selector matched'):format(s.files, s.docs),
        evidence = { files = s.files, docs = s.docs } }, notes = k8s_notes(s) }
end
-- REQUEST-PATH TRACES (CART-1316) as a verb (CART-1383): the Ingress -> Service -> process question an agent asks during
-- an audit drill-down (CART-1380 hop 2) — the same k8s.traces :CartographK8sTrace runs, addressed the same way (a file
-- and a line inside an object's document) or by the object (`Kind/name`, or its node id). One row per HOP.
local function v_k8s_traces(store, args)
    local data = store.data
    local s = data and data.k8s
    if not s or (s.files or 0) == 0 then
        return { result = {}, absence = 'unavailable', absence_why = { premise = 'no-k8s-pass',
            why = 'no Kubernetes manifest was read into this graph (render a chart with helm_chart, or open a tree holding manifests)', evidence = {} } }
    end
    local ids = {}
    if args.object then
        if s.object_docs[args.object] then ids[1] = args.object
        else
            for nid, od in pairs(s.object_docs) do
                if (od.d.kind .. '/' .. tostring(od.d.name)) == args.object then ids[#ids + 1] = nid end
            end
        end
    elseif args.file and args.line then
        local rel = (data.root and args.file:sub(1, #data.root + 1) == data.root .. '/') and args.file:sub(#data.root + 2) or args.file
        for nid, od in pairs(s.object_docs) do
            if od.rel == rel and args.line - 1 >= (od.d.line0 or 0) and args.line - 1 <= (od.d.line1 or 0) then ids[#ids + 1] = nid end
        end
    else
        return refuse('no-address', 'name the object: `object` (Kind/name or a node id), or `file` + `line` inside its document', 'pass object, or file and line')
    end
    table.sort(ids)
    if #ids == 0 then
        return refuse('not-k8s-object', ('no Kubernetes object at %s'):format(args.object or (tostring(args.file) .. ':' .. tostring(args.line))),
            'k8s_findings lists the objects this graph read; address one by Kind/name')
    end
    if #ids > 1 then
        return refuse('ambiguous-object', ('%d objects answer to %s'):format(#ids, args.object or (tostring(args.file) .. ':' .. tostring(args.line))),
            'pass one node id', { candidates = arg_rows('object', ids), candidates_total = #ids })
    end
    local ts, why = require('cartograph.k8s').traces(data, ids[1])
    if not ts then return refuse('not-k8s-object', tostring(why), 'k8s_findings lists the objects this graph read') end
    local rows = {}
    for _, t in ipairs(ts) do
        for i, h in ipairs(t.hops) do rows[#rows + 1] = { object = ids[1], peer = t.peer, hop = i, text = h.text, file = nn(h.file), line = nn(h.line) } end
    end
    if #rows > 0 then return { result = rows } end
    return { result = {}, absence = 'absent', absence_why = { premise = 'no-peer',
        why = ids[1] .. ' names no peer: no *_SERVICE_ADDR env, no URL host among its containers', evidence = { object = ids[1] } } }
end
-- ★ A HOST READS ONLY THE ROOT IT SERVES (CART-1918, from the CART-0607 audit). A path an agent passes — a chart, a values
-- file, a toolbelt subject — resolves under the graph root, relative or absolute, `..` and symlinks resolved; one that
-- lands outside is refused `outside-root` by name. An absolute `chart` had been used as-is and `values` went to `helm
-- template -f` unchecked: a read-only host rendered any chart directory and parsed any YAML the process could read.
-- -> the absolute path, or nil + why
function M._within_root(store, p)
    local root = store and store.data and store.data.root
    if type(p) ~= 'string' or p == '' then return nil, 'no path' end
    if not root then return nil, 'this graph records no root to confine the path to' end
    local abs = vim.fn.simplify(p:sub(1, 1) == '/' and p or (root .. '/' .. p))
    local real = vim.uv.fs_realpath(abs) or abs
    local rroot = vim.uv.fs_realpath(root) or vim.fn.simplify(root)
    if real == rroot or real:sub(1, #rroot + 1) == rroot .. '/' then return abs end
    return nil, ('%s resolves outside the root this host serves (%s)'):format(p, rroot)
end
local function chart_dir(store, rel)
    local dir, why = M._within_root(store, rel)
    if not dir then return nil, why end
    return (dir:gsub('/Chart%.ya?ml$', ''):gsub('/$', ''))
end
local function v_helm_chart(store, args)
    local dir, dwhy = chart_dir(store, args.chart)
    if not dir then return refuse('outside-root', tostring(dwhy), 'pass a chart inside the graph root, relative to it') end
    if args.values ~= nil and args.values ~= NUL then
        local vs = {}
        for _, v in ipairs(args.values) do
            local abs, vwhy = M._within_root(store, v)
            if not abs then return refuse('outside-root', 'values file ' .. tostring(vwhy), 'pass values files inside the graph root') end
            vs[#vs + 1] = abs
        end
        args = vim.tbl_extend('force', {}, args, { values = vs })
    end
    local H = require 'cartograph.helm'
    -- (the helm binary is a declared need since CART-1975: M.answer refuses `no-helm` before this runs)
    local s, why, cause = H.attach(dir, { release = args.release, values = args.values, set = args.set, schema = false })
    if not s then
        -- THE REMEDY FROM THE CAUSE (CART-1384). A dependency Helm could not find keeps its own; a template error is a
        -- VALUES problem — unless the chart READS A FILE THAT IS NOT THERE: a Files.Get call in a template AND a path the
        -- chart could ask for missing under it (both facts cited). Then the producer is named IF THE GRAPH ROOT HOLDS
        -- IT (a build execution writing that directory); rooted at the chart, none is guessed.
        if not (cause and cause.kind == 'template') then
            return refuse('unrenderable', tostring(why), 'vendor the chart dependencies, or pass the values the chart requires')
        end
        local fg = H.files_get(dir, { values = args.values, set = args.set })
        if #fg.calls == 0 or #fg.missing == 0 then
            return refuse('unrenderable', tostring(why), 'pass the values the chart requires', { frames = cause.frames })
        end
        local root = store.data and store.data.root or vim.fn.getcwd()
        local missing, producers = {}, {}
        for _, m in ipairs(fg.missing) do
            missing[#missing + 1] = ('%s (%s %s)'):format(m.path, m.from, m.where)
            for _, p in ipairs(require('cartograph.pom').producers(root, dir .. '/' .. m.path)) do
                producers[#producers + 1] = { file = m.path, pom = p.pom, execution = p.execution, plugin = p.plugin, phase = nn(p.phase),
                    goals = p.goals, writes = p.writes, names_file = p.names_file }
            end
        end
        local reason = ('%s; the chart reads files that are not under it: Files.Get at %s:%d, and %s'):format(tostring(why),
            fg.calls[1].file, fg.calls[1].line, table.concat(missing, ', '))
        local remedy = 'provide the files the chart reads with Files.Get (they are not in this tree)'
        if #producers > 0 then
            local p = producers[1]
            remedy = ('run the build step that writes them: %s execution `%s` (%s%s) writes %s, then re-open'):format(p.pom, p.execution,
                p.plugin, p.phase ~= vim.NIL and (', phase ' .. p.phase) or '', p.writes)
        end
        return refuse('unrenderable', reason, remedy, { frames = cause.frames, files_get = fg.calls, missing = fg.missing, producers = producers })
    end
    local rows = k8s_rows(s, {})
    -- the FIELD SCHEMA on the rendered objects, at the TEMPLATE line that wrote each (helmprov spans; CART-1308) — not at
    -- the render's temporary files, which is why the k8s read above skips it
    local P = require 'cartograph.helmprov'
    local prov = P.render(dir, { release = args.release, values = args.values, set = args.set })
    for _, f in ipairs(prov and require('cartograph.k8sschema').check_render(prov) or {}) do
        rows[#rows + 1] = { finding = 'schema-' .. f.problem, file = nn(f.file), line = nn(f.line), path = f.path, message = require('cartograph.k8sschema').text(f) }
    end
    local L = require 'cartograph.helmlint'
    local lint = L.lint(dir, { render = true, release = args.release, values = args.values, set = args.set })
    for _, f in ipairs(lint.findings) do rows[#rows + 1] = { finding = f.lint, file = nn(f.file), line = nn(f.line), message = f.msg } end
    local notes = k8s_notes(s)
    for _, f in ipairs(lint.frontier) do notes[#notes + 1] = { kind = 'frontier', premise = 'helmlint', why = f } end
    notes[#notes + 1] = { kind = 'rendered', premise = 'helm', why = ('%s rendered by helm %s into %d file(s), release %s'):format(dir, tostring(s.helm.version), s.helm.files, s.helm.release) }
    if #rows > 0 then return { result = rows, notes = notes } end
    return { result = {}, absence = 'absent', absence_why = { premise = 'clean', why = 'rendered and linted: no finding', evidence = { files = s.helm.files } }, notes = notes }
end
-- the HELMFILE release layer (CART-1042) as rows (CART-1048): the session post-pass reads it whole, and until this no
-- verb served it — on a helmfile repo (jenkins-infra/kubernetes-management: 55 releases) every other infra verb is absent
local function v_helmfile_releases(store)
    local hf = store.data and store.data.helmfile
    if not hf then
        return { result = {}, absence = 'absent', absence_why = { premise = 'no-helmfile',
            why = 'the helmfile post-pass read no helmfile (a YAML document with a `releases:` list) in this graph', evidence = {} }, notes = {} }
    end
    local rows, notes, secrets = {}, {}, 0
    for _, r in ipairs(hf.releases) do
        local layers = {}
        for _, l in ipairs(r.layers) do
            layers[#layers + 1] = (l.file or '(inline)') .. ' [' .. l.state .. ']'
            if l.state == 'templated' then
                notes[#notes + 1] = { kind = 'frontier', premise = 'templated-values', why = ('%s is a helmfile template: not read, so the effective values of %s are a LOWER BOUND'):format(l.file, r.id) }
            elseif l.state == 'missing' or l.state == 'unreadable' then
                rows[#rows + 1] = { finding = 'missing-values-layer', release = r.id, message = ('%s layers %s, which is %s'):format(r.id, tostring(l.file), l.state) }
            end
        end
        rows[#rows + 1] = { finding = 'release', release = r.id, chart = nn(r.chart), version = nn(r.version), namespace = nn(r.namespace),
            needs = r.needs, layers = layers, lower_bound = r.lower_bound, secrets = #r.secrets, hosts = #r.hosts }
        for _, nv in ipairs(r.novalue or {}) do
            if nv.reaches then
                rows[#rows + 1] = { finding = 'no-value-reaches-chart', release = r.id, message = ('%s: %s renders `<no value>` at %s and no later layer overrides it — the chart receives the literal string'):format(r.id, nv.file, nv.path) }
            else
                notes[#notes + 1] = { kind = 'overridden', premise = 'no-value', why = ('%s renders `<no value>` at %s (a template read of an absent value); a later layer of %s overrides it'):format(nv.file, nv.path, r.id) }
            end
        end
        for _, path in ipairs(r.noops) do
            rows[#rows + 1] = { finding = 'noop-override', release = r.id, message = ('%s: a later layer restates %s — the override changes nothing'):format(r.id, path) }
        end
        secrets = secrets + #r.secrets
    end
    local charts = vim.tbl_keys(hf.charts)
    table.sort(charts)
    for _, chart in ipairs(charts) do
        local c = hf.charts[chart]
        if c.skew then rows[#rows + 1] = { finding = 'version-skew', chart = chart, versions = c.versions, releases = c.releases } end
    end
    local hosts = vim.tbl_keys(hf.served)
    table.sort(hosts)
    for _, h in ipairs(hosts) do
        if #hf.served[h] > 1 then rows[#rows + 1] = { finding = 'shared-host', host = h, releases = hf.served[h] } end
    end
    for _, s in ipairs(hf.standins or {}) do
        notes[#notes + 1] = { kind = 'frontier', premise = 'private-file', why = s .. ' does not exist here (a private repo): rendered as an empty {} stand-in' }
    end
    for _, s in ipairs(hf.render_refusals or {}) do notes[#notes + 1] = { kind = 'refused', premise = 'helmfile-render', why = s } end
    if #(hf.render_off or {}) > 0 then
        notes[#notes + 1] = { kind = 'frontier', premise = 'render-not-asked', why = 'not rendered: '
            .. table.concat(hf.render_off, ', ') .. ' — ' .. require('cartograph.helmfile').NOT_ASKED,
            evidence = { helmfiles = hf.render_off } }
    end
    if secrets > 0 then
        notes[#notes + 1] = { kind = 'frontier', premise = 'secrets', why = ('%d secrets file reference(s): they live outside this repo (private), never read'):format(secrets) }
    end
    return { result = rows, notes = notes }
end
local function v_kustomize_overlays(store)
    local root = store.data and store.data.root or vim.fn.getcwd()
    local KZ = require 'cartograph.kustomize'
    -- (kubectl/kustomize is a declared need since CART-1975: M.answer refuses `no-kustomize` before this runs)
    local files = {}
    local r = vim.system({ 'git', '-C', root, 'ls-files', '-z' }, { text = true }):wait()
    if r.code == 0 then for f in (r.stdout or ''):gmatch('([^%z]+)') do files[#files + 1] = f end end
    local s = KZ.attach(root, files)
    if s.kustomize.overlays == 0 then
        return { result = {}, absence = 'absent', absence_why = { premise = 'no-overlays', why = 'no kustomization in this repo declares a Kustomization (components alone are not releases)', evidence = {} } }
    end
    local rows = k8s_rows(s, {})
    local notes = k8s_notes(s)
    for _, x in ipairs(s.kustomize.refused) do notes[#notes + 1] = { kind = 'refused-overlay', premise = 'kustomize', why = x } end
    notes[#notes + 1] = { kind = 'rendered', premise = 'kustomize', why = ('%d overlay(s) built by kustomize, %d refused'):format(s.kustomize.rendered, #s.kustomize.refused) }
    if #rows > 0 then return { result = rows, notes = notes } end
    return { result = {}, absence = 'absent', absence_why = { premise = 'clean', why = 'every overlay built and read: no finding', evidence = { overlays = s.kustomize.rendered } }, notes = notes }
end
local function v_helm_stages(store, args)
    local root = store.data and store.data.root or vim.fn.getcwd()
    local files = {}
    local r = vim.system({ 'git', '-C', root, 'ls-files', '-z' }, { text = true }):wait()
    if r.code == 0 then for f in (r.stdout or ''):gmatch('([^%z]+)') do if not f:match('%.lua$') and not f:match('%.go$') then files[#files + 1] = f end end end
    local HS = require 'cartograph.helmstage'
    local out = HS.run(root, files, { release = args.release })
    local rows = {}
    for _, st in ipairs(out.stages) do
        rows[#rows + 1] = { finding = 'stage', chart = st.chart, stage = st.stage, values = st.values, rendered = st.render ~= nil, refused = nn(st.refused),
            placeholders = st.eff.placeholders, noops = st.eff.noops, secrets = st.eff.secrets }
    end
    for _, d in ipairs(out.drift) do rows[#rows + 1] = { finding = 'stage-drift', message = d } end
    local notes = {}
    for _, x in ipairs(out.refusals) do notes[#notes + 1] = { kind = 'refused-command', premise = 'helmstage', why = x } end
    if #rows > 0 then return { result = rows, notes = notes } end
    return { result = {}, absence = 'absent', absence_why = { premise = 'no-stage-commands', why = 'no helm template|upgrade|install command line in this repo names a chart and its values', evidence = {} }, notes = notes }
end

M.VERBS = {
    k8s_findings = {
        answers = 'deployment',
        refuses = {},
        summary = 'Kubernetes manifests in this graph: soft-edge references that dangle, selectors that match no pod, peers absent from their own release — the edges GC never walks, derived from the API types',
        subject = 'graph',
        tier_basis = 'observation', absences = { 'absent' },
        args = {},
        run = v_k8s_findings,
    },
    k8s_traces = {
        answers = 'deployment',
        refuses = { 'ambiguous-object', 'no-address', 'not-k8s-object' },
        summary = 'REQUEST-PATH TRACES from a Kubernetes workload: every peer it names (an env *_SERVICE_ADDR, a URL host), hop by hop — the naming line -> the peer\'s Service and port -> the workload it selects -> that workload listening (containerPort) -> its health probe — each hop at its declaring line; a peer with no Service ends dangling',
        subject = 'query',
        tier_basis = 'observation', absences = { 'absent', 'unavailable' },
        args = {
            { name = 'object', type = 'string', desc = 'the workload: `Kind/name` (e.g. Deployment/web) or its node id' },
            { name = 'file', type = 'string', desc = 'or address by position: the manifest (graph-relative or absolute)' },
            { name = 'line', type = 'integer', desc = 'or address by position: a 1-based line inside the object\'s document' },
        },
        run = v_k8s_traces,
    },
    helm_chart = {
        answers = 'deployment',
        refuses = { 'outside-root', 'unrenderable' },
        summary = 'a Helm chart RENDERED by Helm itself and read: dangling references, empty selectors, and the silent-success lints on its templates (dangling / orphan values, chomped separators, checksum coverage)',
        subject = 'query',
        tier_basis = 'observation', absences = { 'absent', 'refused', 'frontier' },
        needs = { 'helm' }, -- CART-1975: checked by M.answer, disclosed by graph_info and tools/list
        args = {
            { name = 'chart', type = 'string', required = true, desc = 'the chart directory (or its Chart.yaml), relative to the graph root or absolute under it' },
            { name = 'release', type = 'string', desc = 'release name (default "release")' },
            { name = 'values', type = 'array', items = 'string', desc = 'values files, applied in order (relative to the graph root, or absolute under it)' },
            { name = 'set', type = 'array', items = 'string', desc = '--set k=v overrides' },
        },
        run = v_helm_chart,
    },
    kustomize_overlays = {
        answers = 'deployment',
        refuses = {},
        summary = 'every kustomize overlay BUILT by kustomize itself and read as a release — components resolved inside the overlays that compose them: dangling references, selectors matching nothing, the deletion frontier',
        subject = 'graph',
        tier_basis = 'observation', absences = { 'absent', 'refused' },
        needs = { 'kustomize' }, -- CART-1975: checked by M.answer, disclosed by graph_info and tools/list
        args = {},
        run = v_kustomize_overlays,
    },
    helmfile_releases = {
        answers = 'deployment',
        refuses = {},
        summary = 'a HELMFILE repo\'s releases: chart, pinned version, namespace, needs and each values layer (read / templated / missing) per cluster file; no-op overrides, chart version skew between releases, hosts served by several releases, secrets as a private frontier',
        subject = 'graph',
        tier_basis = 'observation', absences = { 'absent' },
        args = {},
        run = v_helmfile_releases,
    },
    helm_stages = {
        answers = 'deployment',
        refuses = {},
        summary = 'a plain chart deployed per stage by the repo\'s own helm command lines: each stage\'s values chain, must-override placeholders left, no-op overrides, plaintext secret count, and the drift between stages',
        subject = 'graph',
        tier_basis = 'observation', absences = { 'absent' },
        args = {
            { name = 'release', type = 'string', desc = 'release name for the renders (default: the chart directory name)' },
        },
        run = v_helm_stages,
    },
    graph_info = {
        answers = 'graph-right',
        refuses = {},
        summary = 'this graph: provider, counts, capability per verb, and the frontier (what was NOT looked at)',
        subject = 'graph',
        tier_basis = 'observation', absences = {},
        args = {},
        run = v_graph_info,
    },
    node_find = {
        answers = 'where-is-it',
        refuses = {},
        summary = 'find definitions by name (exact, tail — M.foo ~ foo — or substring); each row says HOW it matched',
        subject = 'query',
        tier_basis = 'observation', absences = { 'absent', 'frontier' },
        args = {
            -- (`name` is an ALIAS: mentions / why spell the same subject `name`, and an agent guesses from the sibling verb —
            -- CART-1936, the BNW 2.1 port bot's -32602)
            { name = 'query', type = 'string', required = true, desc = 'the name to look for', aliases = { 'name' } },
            { name = 'kind', type = 'string', desc = 'restrict to a node kind (function, method, class, variable, module)' },
            { name = 'limit', type = 'integer', desc = 'max rows (default 100); a clip is reported as a note' },
        },
        run = v_node_find,
    },
    node_at = {
        answers = 'where-is-it',
        refuses = { 'ambiguous-file', 'unknown-file' },
        summary = 'the definitions containing file:line, innermost first — addressing a position',
        subject = 'position',
        tier_basis = 'observation', absences = { 'absent', 'frontier' },
        args = {
            { name = 'file', type = 'string', required = true, desc = 'path relative to the graph root (a unique trailing /-segment also resolves)' },
            { name = 'line', type = 'integer', required = true, desc = '1-based line' },
        },
        run = v_node_at,
    },
    scope_at = {
        answers = 'where-is-it',
        refuses = { 'ambiguous-file', 'unknown-file' },
        summary = 'the locals, parameters and upvalues in scope at file:line — each with its declaration line and first assignment, nearest scope first (CART-1897)',
        subject = 'position',
        tier_basis = 'observation', absences = { 'absent', 'frontier' },
        args = {
            { name = 'file', type = 'string', required = true, desc = 'path relative to the graph root (a unique trailing /-segment also resolves)' },
            { name = 'line', type = 'integer', required = true, desc = '1-based line' },
        },
        run = v_scope_at,
    },
    node_text = {
        answers = 'where-is-it',
        refuses = { 'ambiguous-file', 'no-address', 'no-subject', 'stale-file', 'stale-ref', 'unknown-file', 'unknown-node' },
        summary = 'a definition\'s SOURCE TEXT: whole lines of its span (start_line..end_line, 1-based) as the file holds them, or a window `from`..`to` inside it; clipped at 400 lines / 64 KiB with a note naming where to continue. A file changed since the graph read it REFUSES `stale-file` (CART-1913)',
        subject = 'node',
        tier_basis = 'observation', absences = { 'frontier' },
        args = vim.list_extend(vim.deepcopy(ADDRESS), {
            { name = 'from', type = 'integer', desc = 'first line of the window, 1-based, inside the span (default: the span\'s start)' },
            { name = 'to', type = 'integer', desc = 'last line of the window, inside the span (default: the span\'s end)' },
            { name = 'from_col', type = 'integer', desc = '1-based CHARACTER column of line `from` the text starts at, inside the span — to continue inside a long line (a clipped note\'s next_col; CART-2313)' },
        }),
        run = v_node_text,
    },
    template_counts = {
        answers = 'templates',
        refuses = {},
        summary = 'how often a code SHAPE occurs across the tree\'s Lua files, grouped by what one of its holes binds — `type(x) == t` and `type(x) ~= t` counted per literal: one row per value (a string by its content, any quote style), its count split per example, its spellings and the first sites. Nothing executes: the algebra\'s own matcher (CART-2054)',
        subject = 'query',
        tier_basis = 'observation', absences = { 'absent', 'frontier' },
        args = {
            { name = 'examples', type = 'array', items = 'string', required = true, desc = 'expressions as Lua code, each a template (`type(x) == t`); several answer as one table, each row split per example' },
            { name = 'holes', type = 'array', items = 'string', required = true, desc = 'the identifiers of the examples that are holes (`x`, `t`); every other part is fixed' },
            { name = 'by', type = 'string', required = true, desc = 'the hole whose bound value groups the rows (`t`)' },
            { name = 'files', type = 'array', items = 'string', desc = 'restrict to these files (relative to the graph root; default every .lua file)' },
            { name = 'trivia', type = 'boolean', desc = 'match modulo whitespace and comments (`type(x)==t` is a site of `type(x) == t`)' },
            { name = 'limit', type = 'integer', desc = 'max rows, most frequent first (default 50); a clip is a note' },
        },
        run = v_template_counts,
    },
    edges_callers = {
        answers = 'who-uses-it',
        refuses = { 'ambiguous-file', 'no-address', 'no-subject', 'stale-ref', 'unknown-file', 'unknown-node' },
        summary = 'who calls this — each row with its own resolution tier and `prov`, the resolvers that landed its edge (base = a name match, recv = the receiver TYPE keyed it, super, typed_receiver, … ; population:<rule> for a candidate of a dynamic call (an arm of a dispatch table, an implementer of a behaviour; :open when that set is a lower bound); not-a-call for a reference; passed-by-value for a caller that hands it to a builtin that calls it, `pcall(mod.f, …)`, with a passed-undecided note for a hand-off the binding cannot decide; a dispatch read that may reach it and is no row is a note, unnamed-arm / dispatch-alias-unfollowed / dispatch-root-untyped, and an `escapes` absence names the tables that hold it)',
        subject = 'node',
        tier_basis = 'resolution', tier_headline = 'floor', needs_calls = true,
        absences = { 'absent', 'refused', 'frontier' },
        args = ADDRESS,
        run = v_edges_callers,
    },
    edges_callees = {
        answers = 'what-it-uses',
        refuses = { 'ambiguous-file', 'no-address', 'no-subject', 'stale-ref', 'unknown-file', 'unknown-node' },
        summary = 'what this calls — each row with its own resolution tier and `prov` (which resolvers landed the edge); refused and external sites ride as notes',
        subject = 'node',
        tier_basis = 'resolution', tier_headline = 'floor', needs_calls = true,
        absences = { 'absent', 'refused', 'frontier' },
        args = ADDRESS,
        run = v_edges_callees,
    },
    why = {
        answers = 'graph-right',
        refuses = { 'ambiguous-file', 'unknown-file' },
        summary = 'the honesty record for what is at file:line — how a call resolved (the SITE\'s rung, where the fact came from: observed / derived / supplied, and the rule that put the target there), or which rule refused it',
        subject = 'position',
        -- with `col`, `why` answers about ONE position: one row, floor and peak
        -- coincide. Without it, every call on the line (CART-0684), and the
        -- headline is the floor over their rungs.
        tier_basis = 'mixed', tier_headline = 'floor', needs_calls = true,
        absences = { 'frontier' },
        args = {
            { name = 'file', type = 'string', required = true, desc = 'path relative to the graph root' },
            { name = 'line', type = 'integer', required = true, desc = '1-based line' },
            { name = 'col', type = 'integer', desc = '1-based CHARACTER column (agent protocol 2 — it was a byte column; check graph.positions); omitted = EVERY call starting on the line, in column order (each row carries its col, in characters), plus the enclosing definition as a context row' },
        },
        run = v_why,
    },
    lint_run = {
        answers = 'dead-or-alive',
        refuses = { 'ambiguous-file', 'unknown-file' },
        summary = 'the graph-aware lint findings, each carrying its rule disposition (authoritative vs suggestive)',
        subject = 'graph',
        tier_basis = 'observation', needs_calls = true,
        absences = { 'absent', 'refused', 'frontier' },
        args = {
            { name = 'rules', type = 'array', items = 'string', desc = 'restrict to these rule names (default: all)' },
            { name = 'file', type = 'string', desc = 'restrict to findings in this file' },
        },
        run = v_lint_run,
    },

    -- ── the analysis catalogue ──────────────────────────────────────────────

    clones_find = {
        answers = 'templates',
        refuses = {},
        summary = 'duplicated code: exact structural clone GROUPS and near-clone PAIRS with the value holes that would become a shared helper\'s parameters',
        subject = 'graph',
        tier_basis = 'observation',
        absences = { 'absent', 'frontier', 'unavailable' },
        needs_calls = true,
        args = {
            { name = 'kind', type = 'string', enum = { 'exact', 'near' },
                desc = 'restrict to exact groups or near pairs (default: both)' },
            { name = 'limit', type = 'integer', desc = 'max groups (default 50); a clip is reported as a note' },
        },
        run = v_clones_find,
    },
    cone = {
        answers = 'what-it-uses',
        refuses = { 'ambiguous-file', 'no-address', 'no-subject', 'stale-ref', 'unknown-file', 'unknown-node' },
        summary = 'everything reachable from a node, transitively — direction `out` (what it reaches) or `in` (what reaches it)',
        subject = 'node',
        -- NOT 'observation' and NOT 'resolution'. A cone member was reached
        -- THROUGH resolutions, so a null row tier would be a lie if it meant
        -- "no rung applies"; but the path is not kept, so a per-row rung would
        -- be invented. The rows carry no tier, the HEADLINE is the floor over
        -- the cone's edge set, and a mandatory note says exactly that.
        tier_basis = 'resolution', tier_headline = 'floor', needs_calls = true,
        absences = { 'absent', 'refused', 'frontier' },
        args = (function ()
            local a = { { name = 'direction', type = 'string', enum = { 'out', 'in' },
                desc = "`out` = what this reaches (default); `in` = what reaches this" } }
            for _, x in ipairs(ADDRESS) do a[#a + 1] = x end
            return a
        end)(),
        run = v_cone,
    },
    ladder = {
        answers = 'graph-right',
        refuses = { 'ambiguous-file', 'no-address', 'no-subject', 'stale-ref', 'unknown-file', 'unknown-node' },
        summary = 'the call-resolution distribution — how many call sites landed on each rung, for one function or the whole graph',
        subject = 'node',
        tier_basis = 'observation', needs_calls = true,
        -- NOT 'refused', deliberately. A refused call site is itself a RUNG in
        -- this distribution, so a function whose every site was refused comes
        -- back with rows, never empty — and a value listed here that no branch
        -- can emit is the CART-0580 defect this field exists to prevent. The
        -- same argument retires the `calls-leave-the-graph` frontier: those
        -- sites land on the `dynamic` and `frontier` rungs. What is left is an
        -- unparsed source, and a graph with no call record at all.
        absences = { 'absent', 'frontier' },
        args = ADDRESS, -- all optional: no address = the whole graph
        run = v_ladder,
    },
    territory = {
        answers = 'dead-or-alive',
        refuses = { 'no-partition' },
        summary = 'the architecture by reachability: which entry point owns each node, plus commons, core and the borders between them',
        subject = 'graph',
        tier_basis = 'observation', needs_calls = true,
        -- NOT 'unavailable': the one branch that could produce it is a missing
        -- partition, which is a refusal (see v_territory).
        absences = { 'absent', 'frontier' },
        args = {
            { name = 'limit', type = 'integer', desc = 'max entry rows, largest territory first (default 100); a clip is reported as a note' },
        },
        run = v_territory,
    },
    census = {
        answers = 'graph-right',
        refuses = {},
        summary = "the graph's epistemic state as counts: edges by trust tier, calls by disposition, refusals by rule, the outside-the-corpus buckets",
        subject = 'graph',
        tier_basis = 'observation', needs_calls = true,
        -- a census of the instrument, like graph_info: it is never empty
        absences = {},
        args = {},
        run = v_census,
    },
    sites = {
        answers = 'who-uses-it',
        refuses = { 'ambiguous-file', 'unknown-file' },
        summary = 'every SITE where a name is called or referenced, one row per occurrence with file, 1-based line and character column — of an EXTERNAL name too (an engine API with no definition here): each call row says resolved (target) / refused (rule) / external / unresolved. The per-occurrence answer `mentions` (files only) does not give',
        subject = 'query',
        tier_basis = 'observation', needs_calls = true, -- (its rows are the call records: a thin graph has none)
        absences = { 'absent' },
        args = {
            { name = 'name', type = 'string', required = true, desc = 'the name: a call matches its callee or the callee\'s last segment', aliases = { 'query' } },
            { name = 'file', type = 'string', desc = 'only sites in this file' },
            { name = 'kind', type = 'string', enum = { 'call', 'reference', 'read', 'literal' }, desc = 'only this kind of site; `literal` (only on request) = a STRING LITERAL equal to the name (`fname == \'loadstring\'`), each with its enclosing function, ranked in a note' },
            { name = 'limit', type = 'integer', desc = 'max rows (default 200); a clip is reported as a note' },
        },
        run = v_sites,
    },
    mentions = {
        answers = 'who-uses-it',
        refuses = { 'ambiguous-file', 'unknown-file' },
        summary = 'which FILES mention an identifier — the weaker, name-level question that still answers when resolution refused',
        subject = 'query',
        tier_basis = 'observation',
        absences = { 'absent', 'frontier' },
        needs = { 'mention-index' }, -- CART-1975: checked by M.answer, disclosed by graph_info and tools/list
        args = {
            { name = 'name', type = 'string', required = true, desc = 'the identifier to look for', aliases = { 'query' } }, -- (node_find's spelling, CART-1936)
            { name = 'from', type = 'string', desc = 'the asking file — confines the answer to its resolution scope, which is what a resolver would consider' },
            { name = 'file', type = 'string', desc = 'answer for this one file only (CART-0686)' },
            { name = 'sites', type = 'boolean', desc = 'also give each file\'s occurrences: { line, col, kind = def | call | other, resolved } — the kind from the graph, every named leaf of the parse tree spelled as the name (identifiers, field names, string literal contents; no comment); off by default, so the answer keeps its size (CART-0686)' },
        },
        run = v_mentions,
    },
    externals = {
        answers = 'reach-for',
        refuses = {},
        summary = 'the external surface: every call base that leaves this graph, with its members, its files and how the boundary was decided',
        subject = 'graph',
        tier_basis = 'observation', needs_calls = true,
        absences = { 'absent', 'frontier' },
        args = {
            { name = 'limit', type = 'integer', desc = 'max bases (default 100); a clip is reported as a note' },
            { name = 'members', type = 'integer', desc = 'max members listed per base (default 8), the busiest first (by calls, then name); a clipped base is marked members_clipped and named in a note' },
        },
        run = v_externals,
    },

    -- ── the version axis (CART-0595) ────────────────────────────────────────

    portability_targets = {
        answers = 'reach-for',
        refuses = {},
        summary = 'the environment profiles that ship, and what each can ANSWER — the from/to vocabulary for portability_move; an artifact that can be no target carries the mechanism that stops it',
        subject = 'graph',
        tier_basis = 'observation',
        -- a description of the INSTRUMENT, like graph_info and census: profiles
        -- ship with the plugin, so this roster is never empty and an absence
        -- value listed here would be one no branch could emit (CART-0580).
        absences = {},
        args = {},
        run = v_portability_targets,
    },
    portability_move = {
        answers = 'reach-for',
        refuses = { 'profiles-not-comparable', 'same-profile' },
        summary = 'THE VERSION MOVE, over the READ surface: names this code reads that the OLD environment held and the NEW one does not — the port worklist. This is the strong one; a renamed data global (global.x -> storage.x) lives here and nowhere else',
        subject = 'query',
        tier_basis = 'observation',
        -- NO `needs_calls`, and that is measured rather than assumed: the read
        -- surface is built by re-parsing each function on demand (expr.of), so
        -- this answers on a THIN INDEX. Declaring the capability would refuse a
        -- perfectly answerable question — the mirror of the CART-0580 defect.
        --
        -- `absent`      lost = 0. A REAL ANSWER: nothing read here was removed.
        -- `frontier`    no function was examined, so the empty worklist is no
        --               answer rather than a clean move.
        -- `unavailable` no profile of that name ships — an instrument gap.
        -- NOT 'refused': two profiles that cannot be compared is a REFUSAL of
        -- the verb (rule `profiles-not-comparable`), carrying portability's own
        -- sentence verbatim, never an empty result.
        absences = { 'absent', 'frontier', 'unavailable' },
        args = {
            { name = 'from', type = 'string', required = true,
                desc = 'the OLD environment profile (portability_targets lists them; a name that does not ship answers `unavailable`, never a clean 0)' },
            { name = 'to', type = 'string', required = true,
                desc = 'the NEW environment profile — same language as `from`, and both must be able to adjudicate a DOTTED name or the diff refuses' },
            { name = 'limit', type = 'integer', desc = 'max lost names (default 100); a clip is reported as a note' },
        },
        run = v_portability_move,
    },
    portability_move_calls = {
        answers = 'reach-for',
        refuses = { 'profiles-not-comparable', 'same-profile' },
        summary = 'the same move over the CALL-derived requirement set — THE WEAKER QUESTION. A name that is READ and never invoked produces no call record, so a data-global rename is invisible here and this verb can answer "0 lost" on a large port. Ask portability_move first; use this only when you specifically mean CALLED names',
        subject = 'query',
        -- requires() reads the call records, so unlike portability_move this one
        -- genuinely cannot answer on a thin index.
        tier_basis = 'observation', needs_calls = true,
        -- NOT 'frontier': the read verb's frontier is "no function examined",
        -- which has no counterpart here — a graph with no call records at all is
        -- already refused by `thin-index`, and one with calls that all land
        -- inside is an ANSWER (premise `no-external-call-surface`).
        absences = { 'absent', 'unavailable' },
        args = {
            { name = 'from', type = 'string', required = true,
                desc = 'the OLD environment profile (portability_targets lists them)' },
            { name = 'to', type = 'string', required = true, desc = 'the NEW environment profile' },
            { name = 'limit', type = 'integer', desc = 'max lost names (default 100); a clip is reported as a note' },
        },
        run = v_portability_move_calls,
    },
    portability_sites = {
        answers = 'reach-for',
        refuses = { 'ambiguous-file', 'profiles-not-comparable', 'same-profile', 'unknown-file' },
        summary = 'the PORT WORKLIST BY SITE: every external call site (file, 1-based line and character column, fn, the qualified callee) with the move\'s verdict for its name — lost / moved (with the new form) / kept / gained / not-adjudicable (with the reason). The verdict is the NAME\'s; kept means the name is kept, not that its signature or behaviour is unchanged. A method on an object no profile adjudicates is decided by its method NAME against every class of both versions (confidence member-name)',
        subject = 'query',
        tier_basis = 'observation', needs_calls = true,
        absences = { 'absent', 'unavailable' },
        args = {
            { name = 'from', type = 'string', required = true,
                desc = 'the OLD environment profile (portability_targets lists them)' },
            { name = 'to', type = 'string', required = true, desc = 'the NEW environment profile' },
            { name = 'file', type = 'string', desc = 'only the sites in this file (a path suffix)' },
            { name = 'verdict', type = 'string', desc = 'only the sites with this verdict: lost | moved | kept | gained | not-adjudicable | signature-changed' },
            { name = 'limit', type = 'integer', desc = 'max rows (default 200); a clip is reported as a note' },
        },
        run = v_portability_sites,
    },

    -- ── the write axis (CART-0146) ──────────────────────────────────────────
    -- EVERY ONE OF THESE IS tier_basis='observation', AND THAT IS THE HONEST
    -- ANSWER RATHER THAN A DEFAULT. A plan's rows are PROPOSED EDITS read off the
    -- parse — a line, a span, a name — so no rung on tier.LADDER applies and
    -- `tier` is always null, meaning "this question has no rung". The write
    -- side's honesty is carried by two other things instead: the `declined` /
    -- `hazards` ledger on every plan answer, and the late-bound refusal ladder
    -- the apply runs. CART-0143's "a verb with no honest tier stays out of T3"
    -- fork does NOT fire here: these verbs have a tier_basis that fits, and it is
    -- the one that says a rung would be invented.

    txn_plan_moveset = {
        answers = 'change-it',
        refuses = { 'bad-seed', 'cannot-plan', 'no-address', 'ref-caveat', 'stale-ref', 'unknown-node' },
        summary = 'PROPOSE moving symbols to another file (or into a new one — an existing dest is a MOVE, a path that does not exist yet is an EXTRACT-MODULE). Writes nothing: returns a plan handle for txn_preview',
        subject = 'set',
        tier_basis = 'observation', needs_calls = true,
        -- never empty: the seed is caller-supplied and every way of having no
        -- symbol to move is a refusal (unknown id, stale ref, no address), so an
        -- absence value listed here would be one no branch can emit.
        absences = {},
        args = {
            { name = 'seed', type = 'array', items = 'string',
                desc = 'node ids to move (from a node_find / node_at row, this graph generation only)' },
            { name = 'seed_refs', type = 'array', items_shape = 'ref',
                desc = 'or the DURABLE refs from the same rows; unioned with `seed`. A ref that no longer resolves REFUSES (`stale-ref`), and one that resolves only WITH A CAVEAT also refuses (`ref-caveat`) — on the write side a probable handle is not good enough' },
            { name = 'dest', type = 'string', required = true,
                desc = 'destination path, relative to the graph root. An existing file = MOVE; a new path = EXTRACT-MODULE. A path escaping the root is refused' },
            { name = 'reexport', type = 'boolean',
                desc = 'when the source is a single-table module (`return M`) and a moved name has NO call site to rewrite, the plan REFUSES: the move would change what require() returns with nothing able to detect it. Pass true to wire the old names to the new home instead, preserving the surface' },
        },
        run = v_txn_plan_moveset,
    },
    txn_plan_extract_family = {
        answers = 'templates',
        refuses = { 'ambiguous-file', 'cannot-plan', 'no-address', 'no-subject', 'ref-caveat', 'stale-ref', 'unknown-file', 'unknown-node' },
        summary = 'PROPOSE ONE shared helper for a function\'s whole near-clone FAMILY (not just its nearest partner). Writes nothing: returns a plan handle for txn_preview, plus the per-member verdict when it cannot',
        subject = 'node',
        -- cloneextract's EXTRACT table is the whole language-specific part of the
        -- transaction and it has two entries. ⚠ AND THEY ARE NOT EQUAL: javascript
        -- has no `module` form, so a CROSS-FILE extraction refuses there while a
        -- same-file helper is synthesised. The verb's scope is the union; the
        -- narrower half refuses by name at the site.
        langs = { 'lua', 'javascript' },
        -- ⚠ `observation`, like the other planners: the answer carries a PLAN and
        -- a per-member verdict, never a RUNG. Declaring `derived` would oblige a
        -- `tier_headline` quantifying a summary this verb does not produce
        -- (CART-0581) — the catalogue fence says so by name.
        tier_basis = 'observation', needs_calls = true,
        -- `absent`      the function joined no family
        -- `refused`     a family exists and a gate declined the extraction
        -- `unavailable` the template algebra is not loadable — family structure
        --               cannot be computed, and the PAIRWISE verb answers a
        --               DIFFERENT question, so this must not silently degrade
        absences = { 'absent', 'refused', 'unavailable' },
        args = (function ()
            local a = {
                { name = 'partial', type = 'boolean',
                    desc = 'extract the ADMISSIBLE subset when some members cannot be (default false: refuse and name them). Sound — a skipped member keeps its own body and nothing dangles — but incomplete' },
                { name = 'lift', type = 'boolean',
                    desc = 'a member NESTED in another function is inadmissible because its body reads that function\'s locals — pass true to turn those into PARAMETERS of the helper, which each call site then passes (the names are in scope there, because the call replaces the member\'s BODY and the member stays where it is). ⚠ It CHANGES THE HELPER\'S SIGNATURE, which is why it is opt-in; and a capture the member WRITES is never lifted, because a Lua parameter is by value and the write would update a copy' },
                { name = 'dest', type = 'string',
                    desc = 'where the shared helper goes, project-relative, when the family spans MORE THAN ONE FILE — a same-file family needs none and ignores it. The path must not exist yet and must not escape the root; both are refused by name. Cross-file also requires the language to have module wiring in its spec: lua does, javascript does not, and that refusal says so' },
            }
            for _, x in ipairs(ADDRESS) do a[#a + 1] = x end
            return a
        end)(),
        run = v_txn_plan_extract_family,
    },
    txn_plan_clonemerge = {
        answers = 'templates',
        refuses = { 'ambiguous-file', 'cannot-plan', 'no-address', 'no-subject', 'ref-caveat', 'stale-ref', 'unknown-file', 'unknown-node' },
        summary = 'PROPOSE merging a function\'s EXACT clones into it — the copies are deleted and their call sites pointed at the survivor. Writes nothing: returns a plan handle for txn_preview',
        subject = 'node',
        -- `observation`, like every planner: the answer carries a PLAN, never a rung.
        tier_basis = 'observation',
        -- the merge REWRITES CALL SITES, so a thin index cannot answer it — and an
        -- empty answer there would read as "this function has no clones".
        needs_calls = true,
        -- `absent`  the witness found no twin — a fact about the CODE
        -- `refused` twins matched the data-flow witness and the STATEMENT-KIND gate
        --           declined them (CART-0892: an `if` and a `while` over the same body
        --           share a witness). Distinct from `absent` on purpose: it is the only
        --           evidence that the witness is coarse, and pooling the two would hide
        --           the finding worth having.
        absences = { 'absent' },
        args = ADDRESS,
        run = v_txn_plan_clonemerge,
    },
    txn_plan_invert = {
        answers = 'change-it',
        refuses = { 'cannot-invert', 'unknown-entry' },
        summary = 'PROPOSE the INVERSE of a recorded extract-helper — inline the synthesized helper back into the sites it was taken from. ⚠ NOT txn_undo: undo restores that transaction\'s bytes and discards later work; this removes ONE abstraction from the tree as it stands, so a helper improved since is what comes back. Reads the argument/parameter correspondence off the transaction\'s own undo record instead of re-parsing our output. Writes nothing: returns a plan handle for txn_preview',
        -- ⚠ THE ONLY PLANNER WHOSE SUBJECT IS HISTORY. What it needs was computed by the
        -- fold and never written as text, so the address is a journal id, not a node.
        subject = 'journal',
        tier_basis = 'observation', needs_calls = true,
        -- `absent` the journal holds no CONSTRUCTIVE transaction — a fact about the
        --          history, not about the code, and distinct from a named refusal
        --          (which means one exists and something about it changed).
        absences = { 'absent' },
        args = {
            { name = 'id', type = 'string', required = false,
                desc = 'an `id` from a journal_list row; omitted, the most recent entry that declares a relation' },
        },
        run = v_txn_plan_invert,
    },
    txn_plan_transplant = {
        answers = 'templates',
        refuses = { 'ambiguous-file', 'cannot-derive', 'no-address', 'no-subject', 'ref-caveat', 'stale-ref', 'unknown-file', 'unknown-node' },
        mints = 'replace', -- (a replace plan by its own invocation: replayable from a recipe, CART-1923)
        summary = 'PROPOSE the edit demonstrated by one pair applied to a third definition -- a DERIVED replacement, not a supplied one. Give the exemplar pair `a` -> `b` and the target `c`; the operator derives c-prime from the tree and the plan records `origin = derived` and claims `unreviewed` rather than `none`. Writes nothing: returns a plan handle for txn_preview',
        -- THE SUBJECT IS THE DEFINITION BEING REWRITTEN. `a`/`b` are the EXEMPLAR --
        -- a parameter of the edit, not a second subject -- which is why this is a
        -- node-handle and not some new triple shape.
        subject = 'node-handle',
        -- reads SOURCE TEXT and derives a term; the call graph is not consulted, so
        -- claiming `needs_calls` would promise a thin-index refusal it cannot give
        tier_basis = 'observation', needs_calls = false,
        absences = { 'unavailable' },
        args = {
            { name = 'node', type = 'string',
                desc = 'the definition to rewrite (from a node_find / node_at row, this graph generation only)', aliases = { 'id' } }, -- (CART-2312, as ADDRESS)
            { name = 'ref', type = 'object', shape = 'ref',
                desc = 'or the DURABLE ref from the same row; a stale or caveated ref REFUSES, as on every write verb' },
            { name = 'a', type = 'string', required = true,
                desc = 'the exemplar BEFORE: a definition id whose difference from `b` is the edit to apply' },
            { name = 'b', type = 'string', required = true,
                desc = 'the exemplar AFTER: the same definition once the edit was made' },
        },
        run = v_txn_plan_transplant,
    },
    ports = {
        answers = 'reach-for',
        refuses = {},
        summary = 'this graph\'s PORTS: every call its band honestly left unresolved that a profile DISPOSED (callee, full, the disposition, the enclosing fn, the 1-based line), plus the band identity (root, profile, a stamp of its file stamps). A client mounts this host as a band and derives the cross-band linkage itself; only ports cross the wire, never bodies',
        subject = 'graph',
        tier_basis = 'observation',
        absences = { 'absent' },
        args = {},
        run = function (store) return M._v_ports(store) end,
    },
    toolbelt_list = {
        answers = 'already-here',
        refuses = { 'outside-root' },
        summary = 'the NAMED TACTICS in the toolbelt: each entry\'s kind (write | discovery), params, the ticket a discovery measures, its EXAMPLES (the usage, which the toolbelt fence also runs as tests), its TAGS with their source (declared | derived | scope) and its binding CHAIN (the mount that runs it and what it shadows); `name` or `tag` looks tactics up, `at` is the subject whose scoped tags and applicability count',
        subject = 'graph',
        tier_basis = 'observation',
        absences = { 'absent' },
        args = {
            { name = 'name', type = 'string', desc = 'look up ONE tactic by name: its binding and the chain of what it shadows' },
            { name = 'tag', type = 'string', desc = 'only the tactics carrying this tag (declared, derived, or added by a scope)' },
            { name = 'at', type = 'string', desc = 'the subject (a file, dir or tree inside the graph root: relative to it, or absolute under it) whose scoped tags and applicability count; default the graph root' },
        },
        run = v_toolbelt_list,
    },
    toolbelt_run = {
        answers = 'already-here',
        refuses = { 'cannot-run', 'executes-on-read-only', 'read-only-host', 'unknown-tactic' },
        summary = 'run a named tactic: a DISCOVERY re-measures this graph and says whether its finding still holds; a WRITE tactic PREVIEWS (dry, up to the first write) unless `apply` is set on a writable host. Params are coerced by the entry: a ref may be `file::name`, a string `@path`',
        subject = 'graph',
        tier_basis = 'observation',
        absences = {},
        args = {
            { name = 'name', type = 'string', required = true, desc = 'the entry, as toolbelt_list names it' },
            { name = 'params', type = 'object', desc = 'the entry\'s params, by its declaration (toolbelt_list shows them)' },
            { name = 'apply', type = 'boolean', desc = 'a write tactic writes (a writable host only); default: preview' },
        },
        run = v_toolbelt_run,
    },
    txn_plan_propagate = {
        answers = 'templates',
        refuses = { 'ambiguous-file', 'cannot-plan', 'no-address', 'no-subject', 'ref-caveat', 'stale-ref', 'unknown-file', 'unknown-node' },
        summary = 'PROPOSE carrying an edit made to ONE member of a near-clone family to the others. Give the member and its NEW text; the edit is classified (value / template / mixed; a straddle or unsupported shape refuses) and each member it reaches is re-rendered from its OWN text and verified by reparse against its predicted values. The SCOPE is yours: without `scope` the plan is the member alone, with a `propagate-scope` decision naming the wider scopes',
        subject = 'node',
        tier_basis = 'observation',
        absences = { 'absent' },
        args = (function ()
            local a = {
                { name = 'text', type = 'string', required = true,
                    desc = 'the member\'s NEW source, exactly as it should read' },
                { name = 'scope', type = 'string',
                    desc = 'who takes the edit: member (default) | class (members holding the old value) | all | clean (every member a template change migrates to)' },
            }
            for _, x in ipairs(ADDRESS) do a[#a + 1] = x end
            return a
        end)(),
        run = v_txn_plan_propagate,
    },
    txn_plan_replace = {
        answers = 'change-it',
        refuses = { 'ambiguous-file', 'cannot-plan', 'no-address', 'no-subject', 'ref-caveat', 'stale-ref', 'unknown-file', 'unknown-node' },
        summary = 'PROPOSE swapping a definition\'s text for text YOU supply — the destination for a rendered edit (transplant). The whole definition, or ONE statement in it (`target_line`) or a line range (`from`/`to`), so a 4-line change resubmits 4 lines (CART-1932). ⚠ ITS GUARANTEE IS THE WEAKEST OF THE WRITE VERBS: the text is not derived from this graph, so the plan checks only that the result PARSES and that the file has not moved. It does NOT check that the replacement defines the same name, keeps its arity, or relates to what it replaces',
        subject = 'statement', -- (narrowable to ONE statement by target_line, or a line range by from/to: CART-1932)
        tier_basis = 'observation',
        -- ⚠ NO `needs_calls`: this verb does not touch call sites and does not pretend
        -- to. The merge verb needs the call graph because it REWRITES callers; this one
        -- leaves them exactly as they were — which is also why it cannot say whether
        -- they still make sense afterwards.
        -- never empty: the subject and the payload are both caller-supplied, and every
        -- way of having nothing to replace is a REFUSAL (unknown node, no range, empty
        -- text, a stale range past the end of the file)
        absences = {},
        args = (function ()
            local a = {
                { name = 'text', type = 'string', required = true,
                    desc = 'the replacement source, exactly as it should read. Newlines separate lines; nothing is re-indented, because indentation is part of the text you are supplying' },
            }
            for _, x in ipairs(ADDRESS) do a[#a + 1] = x end
            -- (CART-1932: a SPAN inside the definition instead of the whole of it — `text` then replaces those lines only)
            a[#a + 1] = { name = 'target_line', type = 'integer',
                desc = 'replace ONE statement: the one that starts on this line (1-based) inside the definition — its whole span, however many lines' }
            a[#a + 1] = { name = 'from', type = 'integer', desc = 'or a line range inside the definition: its first line (1-based) — with `to`' }
            a[#a + 1] = { name = 'to', type = 'integer', desc = 'the range\'s last line, inclusive' }
            return a
        end)(),
        run = v_txn_plan_replace,
    },
    txn_plan_text = {
        answers = 'change-it',
        refuses = { 'no-such-file', 'not-text', 'outside-root' },
        summary = 'PROPOSE replacing lines from..to of ANY text file under the root — one the graph never parsed too (info.json, changelog.txt) — with text YOU supply: the same preview / apply / undo and journal as every write verb (CART-1931). `to = from - 1` inserts before `from`; an empty `text` deletes. ⚠ replace\'s guarantee: the path is contained (no absolute path, no `..`), the file must not move before apply, and it must still PARSE where a grammar is registered for it — nothing about what the lines mean. Writes nothing: returns a plan handle for txn_preview',
        subject = 'region',
        tier_basis = 'observation',
        absences = {},
        args = {
            { name = 'file', type = 'string', required = true, desc = 'the file, relative to the graph root (it need not be a file of the graph)' },
            { name = 'from', type = 'integer', required = true, desc = 'first line to replace, 1-based (n + 1 appends)' },
            { name = 'to', type = 'integer', required = true, desc = 'last line to replace, inclusive; from - 1 replaces nothing — an insertion before `from`' },
            -- (not `required`: the validator reads an empty string as missing, and an empty text is a DELETION here — the
            -- planner refuses an absent one by name)
            { name = 'text', type = 'string', desc = 'the new lines, exactly as they should read (a final newline is not an extra line); an empty string deletes the range — it must be given' },
        },
        run = v_txn_plan_text,
    },
    txn_plan_optimize = {
        answers = 'performance',
        refuses = { 'ambiguous-file', 'cannot-plan', 'no-address', 'no-subject', 'ref-caveat', 'stale-ref', 'unknown-file', 'unknown-node' },
        summary = 'PROPOSE an optimizer rewrite inside one function (cse | localize | hoist | pre). Writes nothing: returns a plan handle for txn_preview, plus the per-site `declined` ledger',
        subject = 'statement',
        tier_basis = 'observation', needs_calls = true,
        -- optapply emits lua syntax (`local x = …`), and its ASSIGN table, call-node
        -- test and no-throw `builtins` set are lua's. ⚠ Its own `lang_of` ADMITS all
        -- fourteen body_field languages, so before this line the verb was REACHED on
        -- files it does not serve and answered with declines that named the user's
        -- code — CART-0315 tracks closing the admission itself.
        langs = { 'lua' },
        -- `absent`  the analysis ran and the code offers no candidate
        -- `refused` candidates existed and every one failed a soundness gate
        -- and NOT 'frontier'/'unavailable': an unparsable source or a language
        -- with no spec is a REFUSAL here (rule `cannot-plan`), because it is a
        -- property of the instrument that must not read as "nothing to do".
        absences = { 'absent', 'refused' },
        args = (function ()
            local a = {
                { name = 'kind', type = 'string', required = true,
                    enum = { 'cse', 'localize', 'hoist', 'pre' },
                    desc = 'cse = reuse a redundant computation; localize = bind an in-loop global to a local; hoist = lift a loop-invariant statement; pre = hoist a computation common to both arms of an exhaustive if/else' },
                { name = 'target_line', type = 'integer',
                    desc = 'target ONE finding or loop by its 1-based line (omit for every clean candidate in the function). NOT the same as `line`, which addresses the FUNCTION' },
            }
            for _, x in ipairs(ADDRESS) do a[#a + 1] = x end
            return a
        end)(),
        run = v_txn_plan_optimize,
    },
    txn_plan_declare = {
        answers = 'change-it',
        refuses = { 'ambiguous-file', 'does-not-fit', 'no-address', 'no-payload', 'no-subject', 'ref-caveat', 'stale-ref', 'unknown-file', 'unknown-node' },
        summary = 'PROPOSE adding a member to a declared container (a table/array/object literal). Writes nothing: returns a plan handle for txn_preview',
        subject = 'node-handle',
        tier_basis = 'observation', needs_calls = false,
        -- never empty: the container is caller-supplied and every way of having
        -- nothing to add to is a REFUSAL (unknown symbol, no literal in its
        -- range, members that share no shape), so an absence listed here would
        -- be one no branch can emit
        absences = {},
        args = {
            { name = 'node', type = 'string',
                desc = 'the declared symbol whose value is the container (from a node_find / node_at row, this graph generation only)', aliases = { 'id' } }, -- (CART-2312, as ADDRESS)
            { name = 'ref', type = 'object', shape = 'ref',
                desc = 'or the DURABLE ref from the same row; a ref that no longer resolves REFUSES (`stale-ref`), and one resolving only WITH A CAVEAT also refuses (`ref-caveat`) — on the write side a probable handle is not good enough' },
            { name = 'member', type = 'string',
                desc = 'TEXTUAL: the member source you want inserted, exactly as it should read (`subscript_list = true`). It is parsed and matched against the members already there, so a payload of the wrong shape REFUSES and names the divergence' },
            { name = 'subs', type = 'object',
                desc = 'STRUCTURAL: fill the container\'s template holes instead of writing the member yourself, mapping each hole key to its source TEXT. Cartograph renders from a real member, so indentation and quote style come from the file rather than from a guess' },
        },
        run = v_txn_plan_declare,
    },
    txn_plan_annotate = {
        answers = 'change-it',
        refuses = { 'ambiguous-file', 'cannot-annotate', 'no-address', 'no-subject', 'ref-caveat', 'stale-ref', 'unknown-file', 'unknown-node' },
        summary = 'PROPOSE attaching prose above a definition, in the file\'s own comment style. Writes nothing: returns a plan handle for txn_preview',
        subject = 'node-handle',
        tier_basis = 'observation', needs_calls = false,
        -- never empty: the subject is caller-supplied and every way of having
        -- nothing to annotate is a REFUSAL (unknown symbol, no prose, no comment
        -- style anywhere in the tree), so an absence here would be unreachable
        absences = {},
        args = {
            { name = 'node', type = 'string',
                desc = 'the definition to annotate (from a node_find / node_at row, this graph generation only)', aliases = { 'id' } }, -- (CART-2312, as ADDRESS)
            { name = 'ref', type = 'object', shape = 'ref',
                desc = 'or the DURABLE ref from the same row; a stale or caveated ref REFUSES, as on every write verb' },
            { name = 'text', type = 'string', required = true,
                desc = 'the prose. Newlines become separate comment lines; the prefix and indentation are taken from the file, not invented' },
        },
        run = v_txn_plan_annotate,
    },
    txn_save = {
        answers = 'review-apply',
        refuses = { 'foreign-plan', 'outside-plans-dir', 'stale-plan', 'unencodable-recipe', 'unknown-plan', 'unrecordable-plan', 'unwritable-path' },
        summary = 'SAVE a held plan to a file so another session can apply it. Planning needs no write capability and applying does, so this is the handoff: plan on a read-only host, review the file, apply on an armed one',
        subject = 'plan',
        -- `observation`: the answer carries a PATH, never a rung.
        tier_basis = 'observation', needs_calls = false,
        -- `absent` the handle is not held here (session-scoped, 16 most recent)
        absences = { 'absent' },
        args = {
            { name = 'plan', type = 'string', required = true,
                desc = 'a plan handle from a txn_plan_* verb' },
            { name = 'path', type = 'string',
                desc = 'where to write it (default: stdpath(state)/cartograph/plans/). A relative name lands under that directory; a read-only host writes nowhere else, a writable one also inside the project root — anything else, a `..` or a symlink leading out REFUSES' },
        },
        run = v_txn_save,
    },
    txn_load = {
        answers = 'review-apply',
        refuses = { 'ambiguous-file', 'foreign-recipe', 'no-address', 'no-path', 'no-plan-minted', 'no-subject', 'recipe-schema', 'replan-refused', 'stale-ref', 'unknown-file', 'unknown-node', 'unreadable-path', 'unreadable-recipe', 'unreplayable-step' },
        summary = 'LOAD a saved plan and hold it here, returning a fresh handle. Every stamp the plan pinned is re-checked against disk first, and the plan must still be previewed before it can be applied',
        subject = 'path',
        tier_basis = 'observation', needs_calls = false,
        -- `absent`  no such file / it holds no plan
        -- `refused` a drifted file, a foreign root, or a schema version that
        --           cannot be replayed — three different repairs, never merged
        absences = { 'absent', 'refused' },
        args = {
            { name = 'path', type = 'string', required = true,
                desc = 'the path a txn_save row reported' },
        },
        run = v_txn_load,
    },
    txn_preview = {
        answers = 'review-apply',
        refuses = { 'foreign-plan', 'preview-refused', 'stale-plan', 'unknown-plan' },
        summary = 'the exact diff a held plan would write, per file, and nothing written — the same edit callback the apply runs',
        subject = 'plan',
        tier_basis = 'observation',
        -- `absent` = a well-formed plan whose edits produce no textual change.
        absences = { 'absent' },
        args = {
            { name = 'plan', type = 'string', required = true,
                desc = 'a plan handle from a txn_plan_* answer\'s `subject.plan` (session-scoped: it dies with this host and with the graph generation it was planned against)' },
        },
        run = v_txn_preview,
    },
    journal_list = {
        answers = 'what-changed',
        refuses = {},
        summary = 'the transaction history for this root, newest first — metadata only (id, when, verb, status, files); journal_get serves the bytes',
        subject = 'graph',
        tier_basis = 'observation',
        absences = { 'absent' },
        args = {
            { name = 'limit', type = 'integer', desc = 'max entries (default 25); a clip is reported as a note' },
            { name = 'status', type = 'string',
                enum = { 'pending', 'applied', 'aborted', 'rolled_back' },
                desc = 'restrict to entries in this state' },
        },
        run = v_journal_list,
    },
    journal_get = {
        answers = 'what-changed',
        refuses = { 'unknown-entry' },
        summary = 'one journal entry in full: its per-file diff, hashes and status — what a transaction actually did',
        subject = 'journal',
        tier_basis = 'observation',
        absences = { 'absent' },
        args = {
            { name = 'id', type = 'string', required = true, desc = 'an `id` from a journal_list row' },
        },
        run = v_journal_get,
    },
    txn_apply = {
        answers = 'review-apply',
        refuses = { 'apply-refused', 'foreign-plan', 'stale-plan', 'unknown-plan', 'unpreviewed' },
        summary = 'WRITE a held plan to disk, journalled and reversible. Refuses unless the plan has been through txn_preview, and runs the full late-bound ladder before any byte moves',
        subject = 'plan',
        tier_basis = 'observation', needs_calls = true, mutates = true,
        -- never empty on success: an applied plan touched at least one file.
        absences = {},
        args = {
            { name = 'plan', type = 'string', required = true,
                desc = 'the same plan handle txn_preview was called with' },
        },
        run = v_txn_apply,
    },
    selection = {
        answers = 'where-is-it',
        refuses = {},
        summary = 'the list pane\'s CURRENT ITEM as the source shares it: an item (node + 1-based line / character column) or a non-item row\'s kind (file, statement, group, header, blank, …). `shared = false` ("not shared") when the source has not opted in or the row is local-only (live runtime values) — never the content. Absent on a headless host (no pane)',
        subject = 'graph',
        tier_basis = 'observation',
        absences = { 'absent' },
        args = {},
        run = v_selection,
    },
    txn_undo = {
        answers = 'review-apply',
        refuses = { 'not-applied', 'not-latest', 'undo-refused', 'unknown-entry' },
        summary = 'roll back an applied transaction, restoring every touched file byte-exact — and REFUSE the whole rollback if any of them has changed since. Pass `journal` (the id txn_apply returned) to undo YOUR entry: it is refused (not-latest, naming them) while newer entries stand. Bare, it rolls back the newest applied entry WHOEVER applied it — safe only when this host is the root\'s one client; a note says when that entry was not this host\'s',
        subject = 'journal',
        tier_basis = 'observation', mutates = true,
        absences = { 'absent' },
        args = {
            { name = 'journal', type = 'string', required = false,
                desc = 'the journal entry id txn_apply returned (subject.journal); omitted = the newest applied entry, whoever applied it' },
        },
        run = v_txn_undo,
    },
}

M.ORDER = ORDER

--- the JSON Schema fragment for a durable ref, in ONE place: it is published
--- both as a scalar argument (`ref`) and as an array's items (`seed_refs`).
function M.ref_schema()
    return {
        properties = {
            file = { type = 'string', description = 'the file the definition was in when the ref was minted' },
            kind = { type = 'string', description = 'node kind (function, method, var, …)' },
            name = { type = 'string', description = 'the definition name' },
            ordinal = { type = 'integer', description = 'which same-named sibling, when there were several' },
            witness = { type = 'string', description = 'behaviour hash — follows a rename, and drifts when the body changes' },
        },
        required = { 'file', 'kind', 'name' },
    }
end

--- MCP inputSchema for a verb (JSON Schema draft-07 object).
function M.schema(verb)
    local v = M.VERBS[verb]
    if not v then return nil end
    local props, req = {}, {}
    for _, a in ipairs(v.args) do
        local p = { type = a.type, description = a.desc }
        if a.type == 'array' then p.items = { type = a.items or 'string' } end
        if a.enum then p.enum = a.enum end
        -- A REF IS A SHAPE, NOT A BLOB. Publishing its five fields is what lets
        -- a schema-driven client hand back the `ref` it was given, unedited,
        -- instead of reducing it to a string and inventing a parser for it.
        -- `items_shape` is the same fact one level down: a write verb's SEED is
        -- an array of refs, and an array whose items are an untyped object would
        -- undo exactly that guarantee for the case that matters most.
        if a.shape == 'ref' then
            for k, v2 in pairs(M.ref_schema()) do p[k] = v2 end
        elseif a.items_shape == 'ref' then
            p.items = M.ref_schema()
            p.items.type = 'object'
        end
        props[a.name] = p
        if a.required then req[#req + 1] = a.name end
        -- (an ALIAS is published too — its own property, never required, saying whose alias it is: CART-1936)
        for _, al in ipairs(a.aliases or {}) do
            props[al] = { type = a.type, description = ('an alias of `%s`: %s'):format(a.name, tostring(a.desc)) }
        end
    end
    -- ★★ THE BAND ARGUMENT IS DECLARED, NOT DOCUMENTED (CART-0823). A router an
    -- agent cannot DISCOVER is a router it will not use: tools/list publishes
    -- this schema, so the argument has to be in it, with the roster as an `enum`
    -- so a client can offer the actual band names rather than guess them.
    -- Injected here, in the one place every surface's schema comes from, instead
    -- of appended to thirty `args` tables.
    local rows = multiband()
    if rows then
        local names = {}
        for _, r in ipairs(rows) do names[#names + 1] = r.name end
        table.sort(names)
        -- ⚠⚠ AND THE DESCRIPTION MUST NOT NAME THE CURRENT BAND. A client fetches
        -- tools/list ONCE at startup and caches it; sticky switching then moves
        -- the active band, and a baked-in name would be wrong for the rest of the
        -- session. This is exactly what M.graph's `doc.writable` comment warns
        -- about one screen up — "the memo is keyed on the graph's generation, so
        -- freezing it there would publish whatever the flag happened to be at the
        -- first answer" — and the rule was followed for the envelope stamp and
        -- broken here. The band that answered belongs in the ANSWER, which is
        -- what `graph.band` is for; a schema can only describe the RULE.
        props.band = { type = 'string', enum = names,
            description = 'which open root to answer about. Default: whichever band is active — every answer\'s `graph.band` and `graph.root` name the one that answered, and graph_info lists the roster with each band\'s root. ⚠ STICKY: naming a band switches this session to it, so a later call that omits `band` answers about THAT band. On a --write host a write verb writes to whichever band it is routed to. This SELECTS a root; it does NOT join two — a cross-root question is not available on this surface.' }
    end
    return { type = 'object', required = req,
        properties = next(props) and props or vim.empty_dict() }
end

--- Validate args against the declared shape. Returns nil, or a usage message.
local function validate(verb, args)
    local v = M.VERBS[verb]
    local decl = {}
    for _, a in ipairs(v.args) do
        decl[a.name] = a
        if a.required and (args[a.name] == nil or args[a.name] == '') then
            return ('%s requires `%s` (%s)'):format(verb, a.name, a.desc)
        end
        local got = args[a.name]
        if got ~= nil then
            if a.type == 'integer' and not tonumber(got) then
                return ('%s.%s must be a number, got %s'):format(verb, a.name, type(got))
            elseif a.type == 'array' and type(got) ~= 'table' then
                return ('%s.%s must be an array, got %s'):format(verb, a.name, type(got))
            elseif a.type == 'string' and type(got) ~= 'string' then
                return ('%s.%s must be a string, got %s'):format(verb, a.name, type(got))
            elseif a.type == 'object' and type(got) ~= 'table' then
                return ('%s.%s must be an object, got %s'):format(verb, a.name, type(got))
            end
            if a.enum and got ~= '' and not vim.tbl_contains(a.enum, got) then
                return ('%s.%s must be one of %s, got %q'):format(verb, a.name,
                    table.concat(a.enum, ' | '), tostring(got))
            end
            -- A MALFORMED REF IS A FAULT IN THE CALL, NOT A STALE HANDLE. Those
            -- must not render the same: `stale-ref` says "this graph moved on",
            -- and an agent's correct response is to re-address. A ref missing
            -- `name` never addressed anything, and re-addressing will not help.
            if a.shape == 'ref' and type(got) == 'table' then
                for _, k in ipairs({ 'file', 'kind', 'name' }) do
                    if type(got[k]) ~= 'string' then
                        return ('%s.%s is not a ref: `%s` must be a string. A ref is {file, kind, name, ordinal?, witness?} — copy the `ref` field of a node_find / node_at row verbatim, do not build one'):format(verb, a.name, k)
                    end
                end
            end
        end
    end
    -- ★ `band` IS DECLARED BY M.schema, NOT BY v.args, so the unknown-argument
    -- check has to know about it too (CART-0823). It is injected in one place
    -- rather than appended to thirty arg tables — and this loop is the second
    -- surface of that same decision, which is exactly the kind of pair that
    -- goes unnoticed: the schema would advertise `band` while the validator
    -- rejected it, and the wire spec is where that showed up.
    -- ⚠ ACCEPTED ONLY WHEN IT IS REAL. On a single-band host `band` is not
    -- advertised, so passing it stays a usage error rather than being quietly
    -- swallowed — an argument that is silently ignored is worse than one that
    -- is refused, because the caller believes it took effect.
    local band_ok = multiband() ~= nil
    for k in pairs(args) do
        if not decl[k] and not (k == 'band' and band_ok) then
            local names = vim.tbl_map(function (a) return a.name end, v.args)
            if band_ok then names[#names + 1] = 'band' end
            return ('%s has no argument `%s` (accepts: %s)'):format(verb, k,
                #names > 0 and table.concat(names, ', ') or 'none')
        end
    end
    return nil
end

-- ── M.answer: the ONE place the envelope is assembled and enforced ──────────
--- Returns (doc, status) where status ∈ 'ok' | 'refusal' | 'usage' | 'error'.
--- The transport decides what each status looks like on ITS wire; nothing about
--- JSON-RPC, exit codes or content blocks is decided here.
local function answer(store, verb, args)
    args = args or {}
    local v = M.VERBS[verb]
    if not v then
        return { ok = false, verb = nn(verb), error = { kind = 'usage',
            reason = ('unknown verb %q'):format(tostring(verb)), verbs = M.ORDER } }, 'usage'
    end
    -- ★ ARGUMENT ALIASES (CART-1936): an argument may declare `aliases` — the same subject as a sibling verb spells it
    -- (node_find's `query` is mentions' `name`). The alias is read AS the argument, on a copy of the caller's table;
    -- both spellings with different values is a usage error, never a silent pick
    for _, a in ipairs(v.args) do
        for _, al in ipairs(a.aliases or {}) do
            if args[al] ~= nil then
                if args[a.name] ~= nil and args[a.name] ~= args[al] then
                    return { ok = false, verb = verb, error = { kind = 'usage',
                        reason = ('%s: `%s` is an alias of `%s`, and the two were given different values'):format(verb, al, a.name) } }, 'usage'
                end
                local c = {}
                for k, x in pairs(args) do c[k] = x end
                c[a.name], c[al] = args[al], nil
                args = c
            end
        end
    end
    local bad = validate(verb, args)
    if bad then
        return { ok = false, verb = verb,
            error = { kind = 'usage', reason = bad } }, 'usage'
    end

    -- ── BAND ROUTING, RESOLVED BEFORE THE SWITCH (CART-0823) ────────────────
    -- ⚠⚠ AND THE SWITCH IS DEFERRED PAST THE PERMISSION CHECK ON PURPOSE. A
    -- refused call must not leave the session pointing at a different root: that
    -- is CART-0583's defect exactly — a read-only host that still mutated
    -- session state — and switching is a real state change (it drops every
    -- BAND_TRANSIENT cache). So the band is DECIDED here, APPLIED below only
    -- once the call is going to run, and an unknown name becomes a refusal that
    -- answers about the band the caller was already in.
    local rows = multiband()
    local btarget, berr
    if rows and args.band ~= nil and args.band ~= '' then
        if not session.bands[args.band] then
            local names = {}
            for _, r in ipairs(rows) do names[#names + 1] = r.name end
            table.sort(names)
            local bands = {}
            for _, b in ipairs(names) do bands[#bands + 1] = { kind = 'band', name = b, change = 'pass', why = 'pass it as `band`' } end
            berr = { rule = 'unknown-band', candidates = bands,
                reason = ('no open band named %q, so %s was not run — answering about an unnamed band would silently attribute the result to the wrong root'):format(tostring(args.band), verb),
                remedy = ('name one of the open bands: %s (or omit `band` for the active one, %q). graph_info lists the roster with each band\'s root'):format(table.concat(names, ' | '), tostring(session.active)) }
        elseif args.band ~= session.active then
            btarget = args.band
        end
    end
    -- PERMISSION IS A FACT ABOUT THE HOST, NOT THE BAND, so it is settled while
    -- still in the caller's current band.
    local perm_refused = v.mutates and not M.WRITABLE
    if btarget and not perm_refused and not berr then session.switch(btarget) end

    local graph = M.graph(store)
    local function envelope(fields)
        local d = { ok = true, verb = verb, graph = graph, subject = NUL, result = NUL,
            tier = NUL, absence = NUL, absence_why = NUL, warrant = NUL,
            notes = {}, refusal = NUL }
        for k, val in pairs(fields) do d[k] = val end
        return d
    end
    local function refusal(r)
        local d = envelope { subject = nn(r.subject) }
        d.ok, d.refusal = false, r
        return d, 'refusal'
    end

    -- PERMISSION BEFORE CAPABILITY, and the order is the point (CART-0146). A
    -- read-only host refuses a write verb whatever the graph looks like, so
    -- asking about the call graph first would answer a question the caller is not
    -- allowed to reach — and `thin-index`'s remedy ("reopen the root without
    -- --index-only") would send them down a road that ends in this refusal anyway.
    -- THE SESSION'S CATALOGUE, before permission (CART-1977): a verb this session unmounted is refused whatever the
    -- host would allow, and the refusal names the mounted siblings that answer the same question
    if not M.mounted(nil, verb) then
        local cands = M.candidates(store, verb)
        table.insert(cands, 1, host_flag('--umount', 'remove', ('restart the agent host without `--umount %s`'):format(verb)))
        return refusal { rule = 'unmounted', candidates = cands,
            reason = ('this session unmounted %s from its verb catalogue, so it was not run — the session said it is not doing this'):format(verb),
            remedy = 'use a candidate (a mounted verb answering the same question), or restart the agent host without --umount for this verb' }
    end
    if v.mutates and not M.WRITABLE then
        local cands = M.candidates(store, verb)
        table.insert(cands, 1, host_flag('--write', 'add', 'restart the host with it: the mutating verbs then apply'))
        return refusal { rule = 'read-only', candidates = cands,
            reason = ('%s writes to the tree, and this host was started without write permission — nothing was planned, diffed or written'):format(verb),
            remedy = 'start the host with --write (nvim --headless -u NONE -l tools/mcpserve.lua <root> --write). Planning and previewing need no permission: txn_plan_* and txn_preview answer on a read-only host, so a proposal and its diff can be produced and reviewed before anyone grants the power to apply it' }
    end

    -- ADDRESSING, after permission and before capability: a capability question
    -- is per-BAND (one root may be thin and another full), so it cannot be asked
    -- until the band is settled.
    if berr then return refusal(berr) end

    -- CAPABILITY, in ONE place. A verb that needs the call graph must never be
    -- allowed to answer "none" off a graph that has none.
    if v.needs_calls and not M.has_calls(store) then
        local cands = M.candidates(store, verb)
        table.insert(cands, 1, host_flag('--index-only', 'remove', 'restart the host without it: a full extract carries the call graph'))
        return refusal { rule = 'thin-index', candidates = cands,
            reason = ('this graph is index-only (%d nodes, no call graph), so %s would report an absence that is a property of the INDEX, not of the code'):format(graph.counts.nodes, verb),
            remedy = 'reopen the root without --index-only (a full extract), or ask a verb graph_info reports as available' }
    end
    -- THE DECLARED NEEDS (CART-1975), after the call graph: both are facts about the host or graph, never the subject
    do
        local _, d = M.unmet(store, v)
        if d then
            local cands = M.candidates(store, verb)
            -- a missing mention index on an INDEX-ONLY graph has a host flag that fixes it; one a language opted out
            -- of has none, and a missing binary is installed, not flagged (the remedy says how)
            if d.rule == 'no-mention-index' and store.is_index_only and store.is_index_only() then
                table.insert(cands, 1, host_flag('--index-only', 'remove', 'restart the host without it: a full extract builds the mention index'))
            end
            return refusal { rule = d.rule, reason = d.reason, remedy = d.remedy, candidates = cands }
        end
    end

    -- LANGUAGE SCOPE, last of the three capability axes and the only one that has
    -- to look at the SUBJECT (CART-0304). It runs after the other two because a
    -- read-only host and a thin index are answers a caller can act on without
    -- knowing which file they meant.
    --
    -- ★ THE ADDRESS IS RESOLVED HERE AND ITS REFUSAL IS DELIBERATELY DROPPED. A
    -- verb owns its own addressing errors — the stale-ref `why`, the ref caveat,
    -- the no-address remedy are all written there and carry more than this block
    -- could. So a subject we cannot resolve falls through UNCHECKED and the verb
    -- refuses in its own words; only a subject we CAN name is scope-checked.
    -- ★ AND THE FILE'S LANGUAGE IS ASKED OF THE PROVIDER, not matched off the
    -- extension. Nodes carry no `lang` field (measured), `lang_of` is the single
    -- owner of that question (CART-0410), and a private extension table here
    -- would be a second roster to drift.
    if v.langs then
        local snode = subject_node(store, args)
        local flang = snode and snode.file
            and require('cartograph.providers.treesitter').lang_of(snode.file)
        local serves = false
        for _, l in ipairs(v.langs) do if l == flang then serves = true break end end
        if snode and not serves then
            local names = table.concat(v.langs, ', ')
            return refusal { rule = 'lang-scope',
                candidates = M.candidates(store, verb, flang),
                subject = { node = snode.id, file = snode.file, name = snode.name },
                reason = ('%s serves %s, and %s is %s. The rewrite it emits is written in one language\'s syntax, so running it here would decline every candidate for reasons that read as facts about YOUR code rather than about this verb'):format(
                    verb, names, snode.file,
                    flang and ('written in ' .. flang) or 'in no language this graph names'),
                remedy = ('`candidates` lists the verbs answering the same question that serve this file (empty: none does). graph_info\'s `langs` column says which verbs serve which languages — the verbs with no language of their own serve any file, and on the write side so does txn_plan_moveset, which moves text and discloses the wiring it will not guess'):format() }
        end
    end

    local okc, res, usage = pcall(v.run, store, args)
    if not okc then
        return { ok = false, verb = verb, graph = graph,
            error = { kind = 'analysis', reason = tostring(res) } }, 'error'
    end
    if res == nil then -- a verb may return (nil, usage-message)
        return { ok = false, verb = verb, graph = graph,
            error = { kind = 'usage', reason = tostring(usage) } }, 'usage'
    end
    if res.refusal then
        -- ★ THE DECLARED `refuses` IS ENFORCED WHERE A RUN'S REFUSAL LEAVES (CART-1982), the way an undeclared absence
        -- kind is: the refusal still goes out (its rule is information the caller needs), and the undeclared rule is
        -- DISCLOSED as an envelope bug naming it, so a contract drift is never silent
        res.refusal.candidates = M.run_candidates(store, verb, res.refusal) -- CART-1986 (nil when unclassified)
        local d, k = refusal(res.refusal)
        local rule = res.refusal.rule
        if not vim.tbl_contains(v.refuses or {}, rule) then
            d.notes[#d.notes + 1] = { kind = 'envelope-bug', premise = 'undeclared-refusal-rule',
                why = ('%s refused with rule %q, which it does not declare in `refuses`'):format(verb, tostring(rule)),
                evidence = { rule = nn(rule), declared = v.refuses or {} } }
        end
        return d, k
    end

    local result = res.result or {}
    local tier, absence, absence_why = res.tier, res.absence, res.absence_why
    local warrant = res.warrant
    local notes = res.notes or {}

    -- EVERY ROW THAT NAMES A NODE GETS ITS DURABLE HANDLE, here and nowhere else
    -- (CART-0145). One place means a verb added later cannot forget; after the
    -- verb ran means the witness hash is paid only for rows that survived a
    -- clip. `members` is walked because a clone group's rows ARE nodes.
    attach_refs(store, result)
    for _, r in ipairs(result) do
        if type(r) == 'table' then attach_refs(store, r.members) end
    end
    if type(res.subject) == 'table' then
        attach_refs(store, { res.subject })
        -- a write verb's subject is the PLAN, and the node it is about hangs one
        -- level in — so the durable handle reaches it too, and a caller can
        -- re-address the same function after the apply changed the ids
        if type(res.subject.node) == 'table' then attach_refs(store, { res.subject.node }) end
    end

    -- ── THE INVARIANT, ENFORCED (not merely documented) ────────────────────
    -- Exactly one side of the tier/absence axis exists at a time, and an empty
    -- result ALWAYS carries an absence. A verb that breaks this is a bug in
    -- THIS file, and it says so rather than emitting a bare list.
    if #result > 0 then
        if absence ~= nil then
            notes[#notes + 1] = { kind = 'envelope-bug',
                why = ('verb %s returned %d rows AND an absence (%s) — the absence was dropped; report this'):format(verb, #result, tostring(absence)) }
            absence, absence_why = nil, nil
        end
        if v.tier_basis == 'observation' then tier = nil end
        if v.tier_basis == 'resolution' and tiers.rank(tier) == nil then
            notes[#notes + 1] = { kind = 'envelope-bug',
                why = ('verb %s declares tier_basis=resolution but returned %s, which is not a tier.LADDER rung — treat the rows as untiered'):format(verb, tostring(tier)) }
            tier = nil
        end
    else
        tier = nil
        if absence == nil then
            absence = 'unavailable'
            absence_why = { premise = 'unclassified',
                why = ('verb %s returned an empty result and named no absence — the classifier and the verb disagree; treat this as a bug in agent.lua, not as a fact about the code'):format(verb),
                evidence = NUL }
        end
        -- ⚠ THE SET WAS A SENTENCE IN A COMMENT AND NOTHING CHECKED IT
        -- (CART-0831). The header has said `absence ∈ absent | refused |
        -- frontier | unavailable` since CART-0581, and a verb returning
        -- `absence = 'banana'` passed this invariant untouched — the four MUST
        -- render differently, and a fifth spelling renders as nothing at all.
        -- tiers.ABSENCE is now the table, beside the ladder, so membership is
        -- checkable. Coerced with a note, never thrown: an envelope bug must
        -- still produce an envelope.
        if not tiers.is_absence(absence) then
            notes[#notes + 1] = { kind = 'envelope-bug',
                why = ('verb %s named absence %q, which is not a declared kind in tier.ABSENCE — treat the emptiness as unclassified'):format(verb, tostring(absence)) }
            absence_why = absence_why or { premise = 'unclassified',
                why = 'the verb named an absence kind this build does not declare',
                evidence = NUL }
            absence = 'unavailable'
        end
        -- ★ AND THE OBSERVATION AXIS GETS ITS DEFAULT SAID OUT LOUD. Every
        -- answer in this file is static; nothing observed anything; that is
        -- ALREADY TRUE and was merely unstated. Additive — a caller written
        -- before this reads it unchanged.
        warrant = warrant or tiers.WARRANT_DEFAULT
    end

    -- ★ AN ANSWER ABOUT CODE THE REPOSITORY HAS MOVED PAST SAYS SO (CART-1884): the self host answered from a tree
    -- five weeks behind main for weeks, and an agent comparing a row with the file it had just read saw only a
    -- disagreement. `graph.drift` carries the numbers; the note is the sentence a reader cannot miss
    -- Two cases. FILES: some under the root differ from what the graph read (commits since, uncommitted edits) — a
    -- moved HEAD alone is not one (its content may be what the graph read). A DETACHED checkout BEHIND its main
    -- worktree's branch (the self host): its own files never change, the code the agent is reading did
    local dr, rev = graph.drift, graph.revision
    local lagging = type(dr) == 'table' and rev.branch == nil and (dr.behind or 0) > 0
    if type(dr) == 'table' and ((dr.stale or 0) > 0 or lagging) then
        local parts = {}
        if dr.stale > 0 then
            parts[#parts + 1] = ('%d file(s) under this root differ from what it read (%s)'):format(dr.stale, table.concat(dr.examples, ', '))
        end
        if lagging then
            parts[#parts + 1] = ('it is a detached checkout %d commit(s) behind %s'):format(dr.behind, dr.ref)
        end
        notes[#notes + 1] = { kind = 'graph-behind', premise = 'revision',
            why = ('this graph describes commit %s (%s); %s — rows may name lines, functions and calls that are no longer there. Re-open the root (or re-pin the host) for answers about the current tree')
                :format(rev.commit:sub(1, 12), tostring(rev.committed_at), table.concat(parts, '; ')),
            evidence = { commit = rev.commit, committed_at = rev.committed_at, head = dr.head, ref = nn(dr.ref),
                behind = nn(dr.behind), stale = dr.stale, examples = dr.examples } }
    end

    return envelope { subject = nn(res.subject), result = result, tier = nn(tier),
        absence = nn(absence), absence_why = nn(absence_why),
        warrant = nn(warrant), notes = notes }, 'ok'
end

--- Answer one verb call. `opts.mounts` = the calling session's verb catalogue (a namespace value from M.catalogue /
--- M.umount_verb, CART-1977); omitted = the full set, EXCEPT inside another M.answer (a recipe stepping verbs), which
--- inherits the outer session's catalogue so a recipe cannot reach a verb its session unmounted.
function M.answer(store, verb, args, opts)
    local prev = ACTIVE_NS
    local ns = opts and opts.mounts
    if ns == nil then ns = prev end
    ACTIVE_NS = ns
    local function done(ok, ...)
        ACTIVE_NS = prev
        if not ok then error((...), 0) end
        return ...
    end
    return done(pcall(answer, store, verb, args))
end

-- ── WHAT IS DELIBERATELY NOT A VERB, AND WHY (CART-0145) ────────────────────
-- The ticket's rule: where a capability exists only as report() lines, LEAVE IT
-- OUT rather than parsing them. A missing verb is honest; a scraped one is a
-- latent break that ships green and fails the first time someone reflows a
-- string. The list is part of the deliverable, so it lives here rather than in a
-- commit message:
--
--   classify        THERE IS NO SUCH CAPABILITY. No :Cartograph* command, no
--                   module verb. The three `M.classify` functions in the tree
--                   (prologue, wraptriage, feedback) are private helpers of
--                   other analyses over unrelated domains, and clones has
--                   classify_blocks — a step inside the block-clone report, not
--                   a question anyone asks. Wrapping any of them would invent a
--                   verb rather than expose one.
--   trace           STRUCTURED and worth doing (trace.origins / .expand / .row
--                   return records, not lines) — skipped for scope, not for
--                   honesty. It needs an argument the other verbs do not have,
--                   a PARAMETER INDEX, and its rows are provenance chains whose
--                   absence taxonomy deserves its own sitting.
--   versionfloor    STRUCTURED (facts / group return records) and skipped for
--                   scope. It takes no profile pair, so it does not share the
--                   capability-negotiation surface the version axis needed; it
--                   is one dispatch entry plus its own absence taxonomy (a
--                   corpus whose language has no version SCALE must not report
--                   "no floor" as though the code used nothing new).
--   portability     THE VERSION AXIS IS NOW HERE (CART-0595) — portability_targets
--   audit/rank      / portability_move / portability_move_calls, above. This
--   manifest        paragraph used to say portability was skipped for scope, and
--                   leaving that standing after the verbs landed would be the
--                   exact defect CART-0595 is about: a stale caveat costs more
--                   than a missing feature, because it stops the next reader
--                   running a mechanism that is already here.
--                   STILL OUT, and for scope rather than honesty: the SINGLE-
--                   TARGET questions — audit ("will it run on X"), rank ("which
--                   shipped environment is tightest") and manifest ("who provides
--                   what"). They answer a different question from a MOVE and each
--                   needs its own absence taxonomy: an audit's empty finding list
--                   is genuinely ambiguous between "this profile provides
--                   everything" and "this artifact models almost nothing", which
--                   is a distinction the diff does not have to make and they do.
--
-- The distinction matters: `classify` is skipped because wrapping it would be a
-- fabrication, the rest because the sitting ran out. Only the first is a
-- statement about the code.
--
-- ── AND ON THE WRITE AXIS (CART-0146) ───────────────────────────────────────
--   txn_redo        journal.redo is shipped and :CartographRedo drives it. The
--                   ticket names apply + undo, and a redo verb is one dispatch
--                   entry away — left out for scope, not for honesty. Note that
--                   its refusal shape differs from undo's (it checks
--                   BEFORE-content, and refuses an entry that predates
--                   after-records), so it deserves its own spec rather than a
--                   copy of undo's.
--   clone-merge     clonemerge/cloneextract are a third apply family and ride the
--                   same txn substrate, so the plan handle and txn_preview /
--                   txn_apply already fit them unchanged.
--                   ⚠ THIS PARAGRAPH WENT STALE AND WAS CAUGHT BY A READER, NOT BY
--                   A TEST (CART-0964). It said "Only their PLAN verb is missing"
--                   long after `txn_plan_extract_family` landed over
--                   cloneextract.plan_family — the exact defect the portability
--                   paragraph above records: a stale caveat costs more than a
--                   missing feature, because it stops the next reader running a
--                   mechanism that is already here. WHAT IS ACTUALLY MISSING:
--                     · clonemerge's PLAN verb (the exact-group merge). One entry
--                       plus its absence taxonomy, as this used to say of both.
--                     · a PAIRWISE extract plan, the analogue of
--                       :CartographExtractHelper. `family_of` is a BFS over
--                       `near_of` and admits a two-member family, so the pairwise
--                       case is already reachable through the family verb — whether
--                       a separate one is warranted (does a 2-family answer differ
--                       from the pair? does the family verb's ALGEBRA dependency
--                       matter when the pairwise path has none?) is a design
--                       question and is filed, not guessed.
--   the `copy` set  moveapply's extract-module takes an opts.copy set (duplicate
--                   rather than move). Not exposed: it is an extract-only option
--                   that the MOVE branch refuses, so publishing it needs the
--                   verb-dependent-argument shape none of these schemas have yet,
--                   and a silently-ignored argument would be worse than none.
--   txn_clear       abandoning a staged transaction is a cockpit affordance
--                   (:CartographTxnClear) over store.set_txn, and these verbs do
--                   not use the store's staged-txn slot at all — the plan
--                   registry here is separate on purpose (see stash_plan). There
--                   is nothing for an agent to clear that dropping the handle
--                   does not already do.

return M
