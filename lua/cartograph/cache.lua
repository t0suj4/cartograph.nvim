-- The incremental cache: extraction is a pure function of file contents,
-- and node ids are deterministic (file::name@line) — so an unchanged
-- file's entire contribution to the graph, INCLUDING edges between two
-- unchanged files, is still valid. The cache is that contribution,
-- SHARDED PER FILE: a shard holds everything a file originates (its
-- nodes, its calls, the edges leaving its nodes, its stamp, its mention
-- index), so a save touches only the shards a change actually dirtied —
-- O(diff), not O(corpus). The MANIFEST (stamps + unparsed roster) is the
-- sidecar and the commit point: the warm/cold decision reads a few KB,
-- never a blob it might discard. Load is a deterministic concat of
-- shards — the state was globally consistent when saved, so no relink.
--
-- Only RAW graphs are cached (before xlang/sql/toc/clangd post-passes —
-- init re-runs those on every open; oracle verdicts are session-live by
-- design). Slice opens (opts.subdirs) bypass the cache entirely.
-- setup{ cache = false } opts out.

local M = {}

local segment = require 'cartograph.segment'
local callrec = require 'cartograph.callrec'
local dfmod = require 'cartograph.df'    -- raw materializer for the disk boundary (df.get)
local flowmod = require 'cartograph.flow' -- raw materializer for the disk boundary (flow.record)
-- fields the call SEGMENT carries; everything else on a call rides the residual
local CALL_SCALAR = {}
for _, g in ipairs({ segment.CALL_SCHEMA.strs, segment.CALL_SCHEMA.ints,
    segment.CALL_SCHEMA.flags }) do
    for _, f in ipairs(g) do CALL_SCALAR[f] = true end
end
-- range fields the segment carries WHEN table-valued (a non-table value — a
-- folded index — falls back to the residual, so both stay lossless)
local CALL_RANGE = {}
for _, f in ipairs(segment.CALL_SCHEMA.ranges or {}) do CALL_RANGE[f] = true end

-- pack a shard's calls → columnar segment (scalars) + residual (the non-scalar
-- fields: detail tables argv/at/refused + any field the schema doesn't name),
-- replacing shard.calls. LOSSLESS by construction — the residual carries
-- whatever the segment doesn't. ~50% smaller call bytes ([[cartograph-record-
-- fold-arc]] step 4); the raw detail tables still dominate the residual (step-4
-- A folds those). Round-trip is graphdiff-empty (extraction unchanged).
local function pack_calls(shard)
    local calls = shard.calls
    if not calls then return end
    shard.callseg = segment.encode(calls, segment.CALL_SCHEMA)
    local resid = {}
    for i = 1, #calls do
        local t = {}
        for k, v in pairs(calls[i]) do
            -- residual = non-scalar fields, EXCEPT a range the segment claims
            -- (table-valued); a non-table range value stays here as fallback
            if not CALL_SCALAR[k] and not (CALL_RANGE[k] and type(v) == 'table') then
                t[k] = v
            end
        end
        resid[i] = t
    end
    shard.calltab = resid
    shard.calls = nil
end

-- inverse (the load seam): reconstruct shard.calls from callseg + calltab
local function unpack_calls(shard)
    if not shard.callseg then return end
    local recs = segment.decode(shard.callseg, segment.CALL_SCHEMA)
    local tab = shard.calltab or {}
    for i = 1, #recs do
        local t = tab[i]
        if t then for k, v in pairs(t) do recs[i][k] = v end end
    end
    shard.calls = recs
    shard.callseg, shard.calltab = nil, nil
end

-- bump when the extractor's OUTPUT shape changes (new node fields,
-- resolution semantics) — a stale-format cache must miss, not mislead
-- v158 (CART-0627): ONE REGISTRATION, ONE RECORD. Two passes minted `reg` edges
-- for the same pair and neither could see the other — the id-pass runs while
-- `edges` still holds ZERO reg records (measured 0 of 74 on grocy) and the
-- data-mention scan adds its own afterwards — so a pair both saw got TWO records
-- and the graph reported ~2x the registrations it had. Invisible because every
-- consumer asks `n_registrants > 0`, a zero-test a doubled count does not cross.
-- The collapse CHOOSES rather than unions: the two passes anchor differently (the
-- mention scan on the ARGUMENT, the id-pass on the CALL, one line apart on
-- django-oscar), so a union would have turned one registration into two
-- occurrences under a different name.
-- BLAST RADIUS: `reg` edge COUNT falls and `nat` changes on the survivors, on
-- every corpus that had a duplicated pair. Occurrence counts feed the graphdiff
-- signature (CART-0531), so counts/struct move. It also closed 3 of 6 red `par`
-- cells (CART-0623); the residual (rails/rspec/odin) is a DIFFERENT defect — the
-- parallel path never derives some occurrences at all, e.g. `email` inside a ruby
-- scope lambda at user.rb:273.
-- v159 (CART-0624): THE IMPLICIT IMPORT BIND. `spec.import_bind_path` lets a
-- language derive the local name a bare import binds from the PATH — go's package
-- (`import "net/http"` binds `http`), rust's last segment or `as` alias. The @bind
-- capture still wins where the source states an alias. go went 646 import edges /
-- 0 bound -> 639 bound; rust 64 -> 26 (the brace and glob forms REFUSE: `use a::{b,c}`
-- binds two names and a single bind would name one and mean all).
-- BLAST RADIUS: `bind` appears on go and rust import edges, and bind feeds
-- REQUALIFICATION — so go/rust resolution moves, not just edge payload. No other
-- language declares the hook, so their reach is nil.
-- ⚠ gatepredict cannot see that: it reports "engine change — reach unbounded" for
-- all 30 corpora because providers/treesitter.lua was touched, even though the new
-- code only fires for a spec field two languages declare. Concrete instance for
-- CART-0622.
-- v160 (CART-0616): A MONKEY-PATCH IS NOT A GLOBAL RESOLUTION TARGET.
-- `store.is_index_only = function() … end` in a spec file that required `store`
-- minted a def keyed corpus-globally by that spelling, and a production caller whose
-- receiver is a PARAMETER (no binding for the alias path to read) landed on it. Six
-- sites on this tree, now zero. The fence asks ACROSS the import edge — does the
-- module this file bound `store` to declare `is_index_only`? YES = an OVERRIDE,
-- removed from the NAME INDEXES (the node itself survives; the monkey-patch census
-- reads it). NO = an EXTENSION, the member's only definition, untouched.
-- BLAST RADIUS: ZERO on the registry. 15 corpora swept counts+struct, all PASS —
-- the pattern needs an import bind AND a patched member the module declares, which
-- is a Lua-test idiom these corpora do not exhibit. No gate re-save owed; the bump
-- is for cache correctness on a tree that DOES have the pattern, like this one.
-- v161 (CART-0628): A WRITTEN-DOWN BINDING OUTRANKS A NAME MATCH. For a dotted call
-- whose receiver is BOUND, the base name-match pass now declines: the DIRECT case is
-- resolve_module_alias's (admitting it here stamped a binding-derived edge `inferred`,
-- a tier downgrade the luals-oracle spec caught), a RE-EXPORT or same-import-UNIT
-- target is still admitted (declining those would trade ghost's 114 wrong edges for
-- ~372 correct ones), and anything the binding cannot reach at all is REFUSED WITH
-- CANDIDATES. ghost: CONTRADICTED 114 → 3, agreement 93.11% → 99.67%, and 647 edges
-- left the `inferred` tier for a stronger one.
-- Adds spec.import_unit ('directory' for go, where an import names a PACKAGE and one
-- representative file stands for it; absent = file, which lua/js/rust/haskell mean).
-- BLAST RADIUS across 15 swept corpora: nio +3 refs · go +38 · rust -3, nothing else.
-- v162 (CART-0624, last item): HASKELL'S IMPORT ALIAS. `import qualified Data.Map as M`
-- binds `M`, captured via the `alias:` field; 36 of ghc/base's 861 import edges now
-- carry a bind. ⚠ NO import_bind_path for haskell: a bare `import Data.List` binds
-- NOTHING a single-identifier receiver can name (names arrive unqualified; the
-- qualified spelling is `Data.List.sort`, whose first segment is not a module), so
-- deriving `List` from the path would mint a binding the source never wrote.
-- BLAST RADIUS: none. counts+struct PASS unchanged — `bind` is not in the graphdiff
-- signature and nothing on this corpus resolves differently. The pin oracle still
-- DECLINES here (0 of 907 edges decided) and says so with its substrate line: the
-- binds exist, no dotted receiver on this corpus is one of them.
-- v169: TWO FACTS, ONE FLAG, SPLIT (CART-0703). `cbarg` meant BOTH "referenced
-- as data" (a resolution tie-break input: such a candidate does not take
-- same-file priority, treesitter.lua:7075/:7909) and "a framework invokes this"
-- (a liveness alibi). The second is not evidence either way about a name
-- contest, so `spec.cbarg_def`'s verdict now lands on a new node field
-- `registered`, which LIVENESS reads beside cbarg and RESOLUTION does not read
-- at all. Exactly the correction v103 made for a third producer, quoted there.
-- WHY THE BUMP: a v169 cache holds the old flags on disk, and a warm open would
-- feed annotation marks straight back into resolution and resurrect the
-- asymmetry — v103's own reason, verbatim.
-- v170: A QUERY THAT SILENTLY DROPPED MATCHES, AND PHP DISPATCH THROUGH A
-- VARIABLE (CART-0734). Two extraction changes, one ticket.
-- (a) php's calls query required `name: (name)`, so `$obj->$method()` and
--     `$obj::$method()` matched NOTHING — no call record, so no callee, no
--     refusal, and a method reached only that way had no caller and entered the
--     dead-code population. They now arrive flagged `dynamic` with no target.
-- (b) nvim's Query:iter_matches caps in-progress matches (default 256) and
--     DISCARDS the overflow silently. A statement that is one long fluent chain
--     reaches the cap and its calls never appear. MEASURED on sylius at the
--     SHIPPED build, before any php change: 173 calls missing purely to the cap.
--     All four iter_matches sites now pass MATCH_OPTS.
-- BLAST RADIUS, measured: sylius calls 106423 -> 106604 (+181 = 173 cap + 8 php),
-- nodes/edges/resolved UNCHANGED. libs, self, zig and ruby unchanged on every
-- metric — they never reached the cap.
-- v172: AN ARGUMENT LIST IS NOT EVIDENCE OF REGISTRATION (CART-0720). java's
-- cbarg_def admitted tree-sitter's `annotation` node by TYPE — the
-- has-arguments spelling — without ever reading its name, so
-- `@SuppressWarnings("unchecked")` (569 defs on server) minted the same alibi as
-- `@Scheduled(...)`, and `@Deprecated(since = "8.0")` INVERTED the guard the
-- java-marker-annotation fixture rests on: the same annotation, the same
-- semantics, the opposite verdict, decided by whether the author typed
-- parentheses. Both spellings now ask JAVA_REGISTERING_ANNOS the same question.
-- ⚠ THIS NUMBER MOVED ONCE ALREADY. It was 171 while main sat at v170;
-- CART-0722 — the OBSERVED registration route, and the thing that makes this
-- change landable at all — took 171 on 27b35a4, so this is 172. Not
-- bookkeeping: THE TWO ARE ONLY CORRECT TOGETHER. 0722 alone is
-- byte-identical on both java corpora (it can only add provenance while the
-- name-blind route below is still right by accident); THIS alone mints 456
-- false deletion licences on libs. A warm cache from either half must never
-- be served to a build holding the other, which is what the field is for.
-- v171: AN ANNOTATION THE CORPUS ITSELF READS (CART-0722). The registering-
-- annotation list is SUPPLIED, so a private framework's annotation can never be
-- on it — elasticsearch's own @EntitlementTest registers 456 members and no
-- amount of curating a shared list reaches it. So ask the corpus: a file that
-- READS an annotation reflectively by class literal AND invokes reflectively
-- (`method.getAnnotation(X.class)` … `method.invoke(…)`) is a registrar this
-- graph can point at. Two new node fields (`annos`, `regfrom`) and one new
-- sharded side table (`regobs`) — a cold extract and a warm load must agree
-- about all three, so the version moves.
-- ★ THE SECOND CONJUNCT IS THE SOUNDNESS ARGUMENT, not a refinement: server's
-- PluginIntrospector reads Deprecated.class twice to REPORT deprecation and
-- never invokes anything, so "read reflectively" alone would revive the false
-- @Deprecated alibi CART-0720 exists to remove.
-- ★★ v173 CHANGES WHAT `data.unparsed` CONTAINS, and a cached graph is a
-- snapshot of that list. The PARALLEL merge set it from the parent's own
-- name-based `minified` scan alone and dropped every file a WORKER found — a
-- content-detected bundle, a container whose grammar is missing. MEASURED on
-- ghost: serial 3, parallel 1, while the node FLAGS read 3 both ways, so the two
-- halves of one fact disagreed only in parallel and only in the list that feeds
-- the frontier census and the lazy text-search descend. Any snapshot taken in
-- parallel mode before this is SHORT, so it must not be reused.
-- ★★ v174 CHANGES THE XLANG EDGES A CACHED GRAPH HOLDS, and it changes them in
-- BOTH directions, which is why a snapshot from before it is not merely stale.
-- A discovered binding carried ONE key argument position for a whole SET of
-- importer verbs, taken from whichever importer `pairs` yielded first. Two
-- consequences, and only the first was obvious:
--   · applying one importer's position to the others READ THE WRONG ARGUMENT for
--     every importer that disagreed, so those importers never linked at all;
--   · which one was "first" came from LuaJIT's string hash SEED, WHICH IS
--     RANDOMISED PER PROCESS (measured directly: 40 identical keys inserted in
--     identical order, four processes, four `pairs` orders).
-- So the same tree produced a different graph on every run — desynced's xlang
-- links swung 40-292 and its xlang edges 26-123 — and every cached graph is one
-- arbitrary draw. Per-importer positions (`import.names`) plus sorted binding and
-- report lists make it deterministic AND recover the links that were unreachable:
-- desynced 816 links / 274 edges, self 88 edges, ghost 32, each stable across
-- separate processes (tools/determinism.lua, new with CART-0788).
-- ⚠ THE GATES DID NOT MOVE AND THAT IS NOT REASSURANCE: `bench.extract` stops at
-- the raw provider extract, so no pinned expectation has ever covered an xlang
-- edge (CART-0789). The version moves because the CACHE holds post-pass graphs;
-- the gates were blind to this the whole time.
-- ★ v175 CHANGES ERLANG'S EXTRACTION OUTPUT, in both directions. `-spec` type
-- applications are no longer recorded as calls (55474 -> 41930 calls, and 3735
-- REF EDGES that no call site justified are gone), and a remote call now carries
-- its module (`lists.foldl`), which binds module-to-file and turns 601 import
-- edges into 2257. Any erlang graph cached before this holds fabricated edges and
-- a call population that no longer exists.
-- ⚠ AND THE BUMP IS A CORRECTION: the commit that made those changes (CART-0793)
-- asserted in its message that "extraction behaviour moved again, so it bumps"
-- and did not touch this file. The claim came first and the bump second, which is
-- the wrong order and worth the line.
-- ★ v176 ACTIVATES THE OTP PROFILE, so an erlang graph now carries dispositions
-- it did not: 9996 of ejabberd's unresolved remote calls are labelled `stdlib`
-- instead of an unexplained no-def, and `data.profile` is recorded as `otp`. A
-- graph cached before this is not wrong, it is UNDERDETERMINED — every one of
-- those calls reads as an open frontier. The profile is version-keyed data, so a
-- warm load must not serve a graph extracted without it.
-- ★ v177 MINTS. The OTP profile stopped at a disposition; now it promotes that
-- into 560 EXTERNAL NODES, so an erlang graph gains nodes and 9990 calls gain a
-- `to`. A graph cached at v176 has neither — it is not wrong, but every one of
-- those calls reads as unresolved and no jump target exists.
-- ★ v178 SPLITS ERLANG DEFS BY ARITY. `store_room/4` and `store_room/5` were one
-- node and are now two: 8989 functions become 9720 on ejabberd, and every erlang
-- call key changes shape (a local call now keys `name/arity`). A graph cached
-- before this has 731 fewer functions and calls pointing at conflated nodes.
-- ★ v179 RESOLVES 7608 MORE ERLANG CALLS. The module-alias pass breaks a
-- same-name tie inside a bound module by ARITY, so remote refusals fall 7664 ->
-- 56 and 387 more OTP nodes are minted. A graph cached at v178 has those calls
-- unresolved and those nodes absent.
-- ★★ v180 GIVES ERLANG CALLS THEIR ARGUMENTS — and repairs the `callee` field
-- v179 broke. Two hardcoded assumptions fell: the argument container field
-- (`arguments`, but erlang says `args`) and the argument CLASSIFIER (an erlang
-- atom is a literal, a var is a local, neither type was tested for). Calls with
-- arguments 0 -> 38282, literal arguments 2999 -> 11226, greenspun registries
-- 0 -> 5. AND `callee` was 98.6% BARE ARITY DIGITS at v179, because it is derived
-- from `full`'s last identifier run and v179 put the arity in `full`; it now
-- comes from the unqualified name. A v179 graph has no erlang arguments and a
-- callee column of numbers.
-- ★ v181 ADDS THE PRELOADED OTP MODULES to the profile — `erlang`, `init`,
-- `erl_prim_loader` and 18 more, which have no path under /lib/erlang/lib and
-- were therefore absent. 528 more erlang calls resolve and 38 more nodes mint.
-- ★★ v182 ACTIVATES A NODE/JS ENVIRONMENT PROFILE on every package.json root, so
-- a JS graph gains stdlib dispositions and MINTED external nodes it did not have.
-- ghost +8685 refs and +86 nodes (resolution 29.7% -> 42.3%); grocy, sylius, rails
-- and ruby move by their JS files alone. A graph cached before this is not wrong,
-- it is UNDERDETERMINED — `assert.equal` reads as an open frontier.
-- ★ v183: a BARE import specifier now binds its local name to the PACKAGE, so
-- `const _ = require('lodash')` makes `_.map()` key `lodash.map`. Gated on the
-- profile confirming the member, so it adds resolutions and never trades one.
-- ★ v184: JS calls now carry `rt`, the determining-call pointer that
-- `resolve_returns` follows — 0 -> 5128 on ghost. A cached graph has none, so its
-- return chains are unlinkable even after the profile learns the types.
-- ★★ v185: THE JS PROFILE NOW ACTIVATES WHERE IT ALWAYS SHOULD HAVE. `shapes.probe`
-- composed a shape's static `config` and its `configure(root)` with an `or`, so
-- node-package's `profile = 'node'` was discarded on every package.json naming a
-- `main` — which is most of them. v182 therefore reached ONE corpus. jquery,
-- mootools and python (django-oscar) gain the stdlib dispositions and minted
-- globals v182 promised them: refs +17/+37/+3, nodes +7/+13/+2, purely additive,
-- 0 removed. The 13 distinct minted names (parseFloat, isNaN, Date.now,
-- String.fromCharCode, encodeURIComponent, set/clearTimeout, set/clearInterval,
-- parseInt, eval, isFinite, decodeURIComponent) were each verified callable
-- against `node` itself — and each is ECMAScript or a timer, so the claim holds
-- for browser code too. A graph cached before this is UNDERDETERMINED, not wrong.
-- ★★ v186: A NESTED NAMESPACE PATH AND A DESTRUCTURED IMPORT BOTH RESOLVE NOW
-- (CART-0804). `mint_path` asked for exactly two segments; it now asks the ORACLE
-- for the whole dotted path, so `sinon.assert.calledOnce` mints while a chain's
-- text (`fs.remove(p).catch`) still cannot be a key. And a destructured import
-- binds each name to a package member, so a bare `expect()` after
-- `const {expect} = require('chai')` carries `chai.expect`. Both are gated on the
-- surface confirming the member, so a corpus with no npm artifact is UNCHANGED —
-- every pinned corpus re-gated PASS without one. With ghost's surface installed,
-- resolution 42.8% -> 45.6%.
-- ★★★ v187: THE RETURN CHAIN REACHES THE PROFILE, AND THE ARITY PICKS THE TYPE
-- (CART-0808). Four separate links were missing and each one alone measured zero:
-- resolve_returns ended at the CORPUS index, so a return type naming a library
-- interface could never continue; `rt` was recorded at the CALLEE NAME's column
-- while the index is keyed by the call's `at` (six columns apart on
-- `sinon.createSandbox`, and 5128 ghost calls carried an rt that found nothing);
-- a top-level binding was not a scope; and a receiver that is ITSELF a call had no
-- rt at all. With a surface installed ghost goes 45.6% -> 48.1% and mints
-- SinonStub.resolves 1084, .returns 1051, .withArgs 410, .callsFake 291. A graph
-- cached before this has the chains unlinked.
-- ★★ v188: THE BROWSER SURFACE, AND THE GATE THAT WAS HIDING IT (CART-0805).
-- `tools/domdistill.lua` distils TypeScript's own lib.dom.d.ts into dom-api.mpack
-- (27 globals, 18873 keys, extends chains expanded) and the node profile unions it.
-- ⚠ AND IT WOULD HAVE MEASURED ZERO: the stdlib TAIL word list refused every DOM
-- call as `refused: vocab` before the surface holding the exact dotted key was
-- asked, so an ORACLE THAT CONFIRMS THE WHOLE PATH now outranks a hand-written
-- tail word. jquery 37.3 -> 38.8%, mootools 30.6 -> 33.5%, converse.js 23.9 ->
-- 25.1%, and ghost 42.3 -> 43.5% because it serves a browser frontend. Six pinned
-- corpora gained nodes, purely additive; a cached graph lacks them.
-- ★★★ v189: THE UNIQUE-OWNER RUNG (CART-0806). A member name belonging to exactly
-- ONE callable type in the distilled surface, which the project never names
-- itself, types its own receiver — `elem.getAttribute()` is Element's. Two gates:
-- the surface must name one callable owner (`get` has 14, `addEventListener` 230),
-- and the CORPUS must never name it (jquery blocks 25 calls that way, converse.js
-- 1371). jquery 38.8 -> 49.5%, mootools 33.5 -> 42.6%, converse.js 25.1 -> 36.6%,
-- ghost 43.5 -> 45.5%. The resolutions carry `inferred`, the TYPE-INFERRED tier:
-- the member is certain, the receiver is a hedge. Six pinned corpora gained nodes.
-- ★★ v190: A MACRO ARGUMENT IS A NAMED KEY (CART-0812). erlang's
-- `macro_call_expr` was one opaque `expr`, and it covers two different things:
-- `?MODULE`, whose value is the file itself, and `?NS_MAM_2`, whose value lives
-- in a library the tree does not contain but whose NAME is right there in the
-- syntax. On ejabberd, 2440 opaque argument slots became known — 1213 as the
-- literal module they expand to, 1227 as named macro keys (158 distinct) — with
-- the slot total unchanged: a pure reclassification. `argv.K` gains `macro = 9`,
-- APPENDED, because the numbers are stored in the columnar fold.
-- ★★★ v191: A LUA INLINE CLOSURE IS A NODE, AND A CALL IS NO LONGER OWNED BY THE
-- CALLBACK IT PASSES (CART-0813). Two changes, the second found by the first.
-- `(arguments (function_definition) @adef)` mints `verb#cb` nodes the way the JS
-- front end has since v51 — bravest-new-world had 3 `#`-named nodes in the whole
-- tree — and the argument classifier now carries the minted id in `argv.to`, so a
-- registration finally has a handler to point at.
-- ⚠ AND `fn_at` WAS LINE-GRANULAR, so a callback opening on its caller's line
-- CONTAINED that call: `wiretap:register_listener("x", function(e) ... end)` was
-- attributed to its own argument. Invisible while lua closures were not nodes;
-- seven self-loops the moment they were. The owner test is position-aware now,
-- which moves attribution to the real enclosing function in EVERY language with a
-- same-line callback — jquery gains `core.js::even -> core.js::grep` and loses the
-- copy that hung off the callback.
-- ★★★ v192: A BRACKETED KEY IS STILL A KEY (CART-0927). lua's `functions` query
-- asked for `name: (identifier)`, so `{ k = fn }` and `{ [K] = fn }` minted and
-- `{ ["OnAcquire"] = fn }` / `{ [1] = fn }` did not — 2911 of wow's 45445
-- functions, 6.5% of the corpus, concentrated in the Ace3 widget tables every
-- addon embeds. Found by walking the parse tree and SUBTRACTING the minted set
-- (tools/mintcensus.lua): every census we own iterates the minted nodes, so a
-- minting gap is by construction absent from all of them.
-- ⚠ THE COUNT ALONE WAS A CONFLATION. One parent chain — table_constructor <
-- field < function_definition — held FOUR causes, separated only by matching the
-- clause as a TEMPLATE and reading the refusal: 2904 `name:string`, 7
-- `name:number`, 26 POSITIONAL (no key at all) and 24 a COMPUTED CALL key. Only
-- the first two are minted here. A positional field needs a synthetic `#` name
-- (the @adef treatment) and a computed key HAS NO STATIC NAME — minting it means
-- inventing one, which is a decision and not a missing clause.
-- ★ THE RETURN POSITION AND THE IIFE STAY UNMINTED, DELIBERATELY. Both were
-- measured and both move `fn_at` attribution off the enclosing function, which
-- breaks a DECLARED ownership rule: a call inside a top-level anonymous function
-- is owned by the REGION (tests/toplevel_spec.lua:70, "the reported shape").
-- That is CART-0926's territory and needs a containment closure first.
-- ★★★ v193: A NESTED RETURNED CLOSURE IS A NODE, A TOP-LEVEL ONE IS NOT
-- (CART-0926). One parent chain — `return_statement < expression_list <
-- function_definition` — and two shapes that need opposite answers:
--   TOP-LEVEL  `return function (M, SHARED) … end` closing a chunk. The REGION
--              owns it and owns the calls inside it. USER DECISION 2026-09-15:
--              "return function () … end should stay a part of its region"; the
--              rule was already asserted by tests/toplevel_spec.lua:70 from a
--              user report. 25 in this tree, 0 in wow. STILL NOT MINTED.
--   NESTED     `local function reader(V) return function (spec) … end end`. No
--              region owns it, so its body had NO OWNER AT ALL — the flow walk
--              stops at `function_definition` and, finding nothing minted to
--              relocate the rows to, DELETES them. 57 here, 57 in wow (all of
--              wow's). MINTED as `<enclosing>#ret`, mirroring `#cb`.
-- ⚠ THE COST OF THE OMISSION WAS A MODULE THAT LOADED CLEAN AND DIED ON FIRST
-- USE. Splitting the algebra's `demand over a family` section reported ZERO
-- captures while the section read `at`, `is_hole`, `key` and `subst` inside a
-- returned closure. Measured on a fixture before and after:
--   before  impact captures for {reader} = DEEP0, helper
--   after   impact captures for {reader} = DEEP0, DEEP1, ONLY_DEPTH1, helper
-- ★ AND THE CONTAINMENT CLOSURE THAT MAKES IT TRAVEL ALREADY EXISTED —
-- impact.lua:139's `travels` is the move-set PLUS every contained node. It could
-- not see this one because there was no node to contain. Minting is the whole fix.
-- ⚠ ATTRIBUTION MOVES, as it did at v191: an edge from inside the closure body
-- belonged to the enclosing function and now belongs to `<encl>#ret`.
-- v194: A COMPUTED IMPORT PATH BUILT FROM SET-ONCE STRINGS IS STILL A PATH
-- (CART-0944). `local path = "prototypes/.../entity/"` at the top of a file plus
-- `require(path .. "power")` further down is 93 of se's 661 requires -- 14.1% of
-- the FACTORIO REFERENCE CORPUS -- and produced NO IMPORT EDGE AT ALL. The
-- argument reader's concat arm is guarded on the LEFT being a string (php's
-- `'prefix_' . x` prefix family), so an identifier-left concat fell through to
-- `{ k = 'expr' }` with an EMPTY `args` slot, and the import branch reads an empty
-- slot as "nothing to resolve".
-- ★ THE ANALYSIS EXISTED AND ONLY THE ORDER WAS WRONG: `constfold` indexes exactly
-- this population (same-file SET-ONCE STRING locals, poisoned by any rebind or
-- non-string binding) but `constfold.fold` is a POST-PASS over `argv`, and import
-- edges are minted DURING the call walk. `extract_defs` runs before `extract_calls`
-- for the same file, so the index is already complete at the import branch.
-- MEASURED (tools import-edge count, before -> after):
--   se     import 544 -> 636  (+92), all in prototypes/**/compatibility/krastorio2
--   bnw    9 -> 9,  php 894 -> 894 (unchanged: php inclusions ride import_query)
-- The 93rd folds and does NOT resolve, honestly: `require(path .. "categories.lua")`
-- already carries the extension, and resolve_import never tries the module string
-- as a bare path. Filed separately -- it is factorio-only semantics (stock lua's
-- `require "x.lua"` looks for x/lua.lua), so it belongs inside the factorio gate.
-- ⚠ NOT HEDGED, deliberately, and for the same reason a folded `k='lit'` argument
-- is not: the set-once gate IS the soundness claim. Marking these `inferred` would
-- put a ~ on a path the file states outright in two pieces.
-- v194: A COMPUTED IMPORT PATH IS STILL A PATH (CART-0944), above.
-- v195: A JAVA IMPORT RESOLVES PAST A MAVEN MODULE SEGMENT (CART-0675). resolve_import tried the
-- bare path and `src/{main,test}/java/` only, so at an AGGREGATOR root every cross-module import was
-- lost (hive 0 import edges resolved of 47,804 resolvable, hadoop 0 of 86,935). A candidate is now any
-- file ending in `/<package path>/<Class>.java`; a class declared in several modules resolves only
-- to the importer's OWN source root (its path minus its declared package, `import_context`) and is
-- otherwise REFUSED. Accepted by tools/javaimports.lua against every file's package declaration:
-- 0 wrong over eight corpora.
M.VERSION = 448 -- v448: flow opens two scope boundaries (CART-0401 / CART-0362, the user's decision): a BARE block at statement position (`{ int x = 2; … }`) is a 'block' head row with its statements regioned under it, so its declarations die at its exit; a three-part loop's head is walked at its condition (init and increment are rows of their own) and a block-regime init declaration is scoped to the loop (regime 'loop'). Rows change for bash, c, cpp, go, java, javascript, odin, php, tsx, typescript; lua and the rest unchanged. v447: a ruby callback / validate SYMBOL (`before_save :normalize_title`, `validate :sane`, the declared verb list in spec/ruby.lua) registers the same file's `Owner#sym`: a `reg` edge via = 'callback' from the declaration's owner (the enclosing fn, else the module), `cond` when every site is an if:/unless: condition (CART-2383, the user's decision). v446: php's guard climb stops at a closure (`anonymous_function`, the installed grammar's name; PHP_GUARDS.fn spelled an old grammar's anonymous_function_creation_expression), so a write inside a closure is no longer guarded by the if around the closure's definition (CART-2385). v445: a rails `scope :name, body` defines the CLASS method Owner.name (activerecord scoping/named.rb, `singleton_class.define_method`), when the body has a callable shape (a lambda, a `lambda {…}` call, a name) — calls `Post.published` resolve (CART-0369). v444: has_many / habtm also define <singular>_ids and <singular>_ids= (collection_association.rb), the name singularized by cartograph.inflect — ActiveSupport's own :en rules distilled from the running inflector (tools/inflectdistill.lua), 325 of 325 oracle rows agreeing; a name the translated subset refuses (an uppercase letter) mints no _ids (CART-1127). v443: a rails association defines what ActiveRecord's builders define (rails @ ed0f92c): belongs_to / has_one add reload_x, reset_x and — unless the association may be polymorphic (`polymorphic:` not literally false/nil, or a `**splat`) — build_x, create_x, create_x!; belongs_to adds x_changed?, x_previously_changed?; has_many / habtm keep x, x= (<singular>_ids needs the inflector) (CART-1127). v442: a ruby attr_* reads its RECEIVER: `singleton_class.attr_accessor :x` defines the singleton method Owner.x (was Owner#x), `Thread.attr_accessor :x` defines Thread#x (was the enclosing Owner#x), and a value receiver (`base.attr_accessor`) mints nothing; ruby_synth_defs now agrees row for row with the ruby.attr generator declaration (activesupport/lib: 199 of 199, was 40 differing each way) (CART-1126). v441: a java call linked to the ONLY method of its name in a class of the caller's own package is withdrawn when its argument count cannot fit (a fixed arity differing, a varargs prefix needing more) — refused `arity`, naming the candidate, argc and its arity (the arity_veto pass, CART-2382, the user's ruling). v440: v440: a chained call whose receiver's type the return-type rounds inferred (`Beans.getBean(X.class).isValid(file)`) and whose class OVERLOADS the method on arity is decided by the call's argument count (M._arity_pick, the arity pass's sound rule: fixed arity before varargs, never a same-count type overload), only among overloads of ONE class (one file, one nested path) (CART-1385). v439: v439: a lua MEMBER name (`Log.debug_log`, `storage.x.space_collision_layer`, a def head `function Log.debug_log`) links no var: lua's variables are bare names, so a member is a table field — except through the global table, `_G.x` (spec.member_reads_no_var). This repository: 0 of 49,706 lua var use sites in member position (CART-1116 measured 5,553 cross-file member-read use edges in 2026-09). v438: v438: a lua instance node's root key (drk, CART-1115) reads its own file's scope model — it read the PREVIOUS file's in a module with no function def before the instance, so drk was 'g' and the module's own `M.load(…)` was marked inferred (CART-2381). v437: v437: a lua module member assigned from another table's FIELD (`M.term = erllit.term`, one target, one value, into the module table) is a RE-EXPORT, recorded on the module node (`reexp`); the reexport pass resolves a call of that member — `M.term(…)` in its own file, `alias.term(…)` through a require of the module, `require(…).term(…)` — through the re-export's binding to the unique def in the bound module, following a re-export of a re-export (CART-1149). v436: v436: a lua module node records a GLOBAL lazy namespace (`lazyg`: `setmetatable(G, { __index = … require(prefix .. key) … })`, G no local) and the module's __call (`mcall`); a call `G.k(…)` the name rungs left, k not defined directly, resolves through require(prefix .. k) to that module's __call — the runtime's vim.iter / vim.inspect / vim.pos / vim.version (CART-1619). v435: a lua module member assigned from a CALL (`M.load = validity.memo { … }`) is an INSTANCE node — a body-less `function` with `inst` = { callee, call span, argument spans } — indexed under its own name, and an `inst` edge links it to the def its factory call resolved to; `pm.load(…)` / `require(…).load(…)` resolve to it (CART-1115, the user's ruling). v434: a C / C++ parameter NAME (a parameter_declaration's declarator) is a non-read field: a local prototype's / a function-pointer type's parameter names read no variable, and the mention walk links no var for anything under one (a default argument stays a read) (CART-2376). v433: a C / C++ function pointer's name is a DEF — `int (*f)(int) = helper;` defined nothing (def position stopped at the function_declarator); it now continues through a parenthesized declarator, never into the parameter list or a plain prototype's name, in flow and in the oracle df alike, so a call through such a local reaches the plain-copy resolution (CART-2375). v432: a statement whose whole effect is `D = U` (both bare names) records the copy (flow row cp, df st.cp, a folded column), and a call through D resolves, inferred, to the unique same-file function U names — when D has one defining statement in its owner, above the call, no nested function writes D, and U is no parameter; a copy of a copy is followed (CART-0066). v431: a C struct / union / enum whose head holds a macro (`struct __ec_align4 name {`, `struct DECLSPEC_ALIGN(8) name {`) is repaired — the macro and its argument list blanked — and minted like a plain one; it read as a function definition and was never minted (CART-0443). v430: a C++ class head split by a conditional group (`class X` / `#ifndef A` / `: public B` / `#endif` / `{`) keeps its first arm: the directives and any later arm are blanked, and the class parses with its body (CART-2365). v429: a C++ member prototype that parses as a `declaration` in a class body (template-headed, or split by a decoration macro) mints no free function; spec.skip_def now also vetoes interface prototypes (CART-2364). v428: the C / C++ source-repair guard scores a round by TOP-LEVEL CLASSES first, then bytes under ERROR — a correct class repair whose body's own errors grow is taken (v8 instruction-stream.h), a round that collapses or swallows classes is still refused (CART-2363). v427: cpp's class-macro repair also blanks a macro before `template` (`V8_OBJECT template <class D>` / `class X : public B {`) and one before a specialization's name (`class V8_GSL_POINTER Tagged<…>`), both inside an ERROR (CART-2362). v426: a C++ union is a class to every enclosure walk — its member functions are methods `U::f` (an unnamed union's keep the bare name), its fields type a receiver, and a file-scope union is no loose-statement region (CART-2359). v425: the C / C++ decoration-macro repair never blanks a keyword (derived from the grammar: `friend class X;` stays), takes a qualified name or a keyword as the type (`V8_EXPORT_PRIVATE std::ostream& f`, `V8_INLINE_STATEMENT return`), and decides per file — a lead proven a decoration elsewhere in it, or a class / `using` alias / template parameter it declares, is no type (CART-2360). v424: a cpp lambda bound to a name (`auto f = [&]{…};`) or passed as an argument mints a function node, so its body has rows; one bound in a member is named by the member's class, inline or out-of-line (`C::f`), as java's are (CART-2358). v423: cpp's src_repair blanks a macro before `class` / `struct` / `union` in every wreck shape, not only when the keyword is the declarator — after the macro type, a run of identifier-like leaves ending in the keyword (a 6+-byte base puts it in an ERROR, `ns::Base` makes it a namespace_identifier, `Base<T>` a template name, two macros, a multi-base DECLARATION, a field_declaration inside a class; CART-2357). v422 (v420 / v421 were drafts of the same spec): a Lean 4 spec (tree-sitter-lean): theorem / def / abbrev / instance / axiom / opaque defs named by their namespace, structure / inductive types, references by name, imports (CART-1882). v419: a var whose literal data was cut at LIT_ITEMS carries `dtrunc` (dispatchtab reads such a roster open, CART-2339). v418: cpp's src_repair blanks a macro BEFORE `class` / `struct` / `union` (`V8_OBJECT class String …`: a function_definition whose declarator is an identifier spelled as the keyword, CART-1891). v417: a declared binding's key match that JOINS an existing ref edge (a pin's, made first) sets `xlang` on it too, not only on an edge it creates (CART-2334). v416: a lua def assigned into a foreign metatable (`local idx = getmetatable(x).__index; idx.m = function`) is a runtime patch (rtpatch, spec.def_patch): kept in the name indexes as a witness, refused as a foreign call's sole pick (M._patch_gate); and a module node records the members its table holds of any value (mfld, spec.module_fields) so a patch replacing one is an override, out of the name indexes (CART-1888). v415: a file-level call (no enclosing function) refused samefile is picked by its binder's declaration row (M._binder_pick), and a resolved file-level call with no region — its statement a definition by shape — is owned by the file's module node (CART-1885). v414: php records an include the fold cannot resolve as an APERTURE on its module node (rule `computed-include`, spec.aperture_query; the namespaced-name refuser skips it), read by atlas's include scope (CART-1903). v413: a parameter / local named like a function is that binding in zig, scheme, bash and haskell (CART-1929): zig's parameter list is a CHILD (params_of — no zig function had parameters), scheme binds through fn_locals (signature, let family, named let, let-values, internal define, lambda) and a let binding `(dir 1)` is no call, a lone `$x` argument (bash, php) is bound — never the function x — and a bash `$x` mention names no function (var_refs), haskell's call through a parameter is that parameter (bound_names_shadow = 'params'). v412: python emits import edges (import / import as / from-import members), relative imports resolve from the importer's package, and a bare import also tries the importer's project root — its nearest pyproject.toml / setup.py / setup.cfg / requirements.txt (CART-2327). v411: a module-level CALL statement is a definition exactly when its only function argument is its last one, however it is formatted (CART-2304, decision (b)); any other call is module code with a region. v410: java and node gRPC servers link on the CONVENTION rung (inferred + `conv`): java's `extends pkg.<Svc>Grpc.<Svc>ImplBase` (data.extends_ext) and node's `addService(<…>.<Svc>.service, { key: handler })` (js field / ctor argv), methods by lowerCamel (CART-2326). v409: grpc-python's generated add_<Svc>Servicer_to_server is an adder (a literal service name + servicer.<M> fields); a resolved registration's typed servicer links each rpc to <Class>.<M>, xlang (CART-2323). v408: a ruby block INSIDE a method is minted too (`<callee>#cb`, owning its calls; the method reaches it through its `encl` edge), and territory roots a cycle nothing outside calls (one root per source component) (CART-2319). v407: an anonymous callable (a #cb argument, a #ret closure, a ruby block) gets a `ref` (`encl`) from its enclosing function, else its statement-run region (CART-2319). v406: a python argument carries its binder's class (argv `ty`): x = C() with C a class of the same module, the enclosing function's binder else the module's own assignments, agreeing, None ignored — typing only, nothing new is bound (CART-2325). v405: a python attribute argument rooted in a name is a `field` argv entry (name = the dotted path), as lua's are (spec.arg_field, CART-2324). v404: a go gRPC server's methods are linked from the rpc they answer, through the registration (ServiceDesc literal -> Register<Svc>Server -> its call's typed server value), xlang (CART-0833). v403: go literal values enter the graph: a string const folds into the calls that pass it, a direct / raw string argument is a `lit`, a composite literal is its var node's `data` (grpc-go's ServiceDesc); a DISCOVERED binding links within one language family (CART-0826). v402: a call argument that is a local carries its binder's type where the spec's scope model knows it (argv `ty`, spec.arg_type; go), and go's builtin `new(T)` types a binder like `&T{}` (CART-2322). v401: a go import resolves through the importing FILE's nearest go.mod first (then the root's, as before), so a root holding several modules resolves `pb.F` to the module's own vendored copy instead of refusing it ambiguous (CART-2321). v400: defs minted over one IDENTICAL range (a belongs_to / attr_accessor reader and writer) are siblings in the enclosing-function map, not parent and child, so an argument naming the reader links again (CART-2320). v399: a ruby block no method encloses is a node, `<callee>#cb` (an rspec `it` body, a `describe`, a class-body `included do`), owning the calls inside it; it carries a range only, no flow record (CART-0008). v398: a profile idiom (the active profile's templates: script.on_event / on_init / remote.add_interface …) registers EVERY function-valued argument — an inline closure, a named / dotted function, a table's functions — with no key required, and its edge carries `idiom` (xlang.profile_handlers); territory roots those handlers beside its own basis (CART-1935). v397: an argv `callable` from an array is exactly two POSITIONAL elements ([$obj, 'm']); a keyed or longer array is an expression (CART-2281). v396: an extraction records the transport it read through (`data.transport`, source.recordable), and the manifest persists it unless it holds an overlay — so later readers and a warm open read the same world (CART-2282). v395: every argv entry carries its range (`p`), not only a key kind's — a pass reading an argument's source shape reads that argument's bytes (argv.text), not the call's line (CART-2277). v394: an argv entry a key can come from carries its own RANGE (`p`, packed, argv.pack_range), and a sink-typed call's strarg says where its string is (`ai` = the argument, `def` = the literal a local carried) — key sites anchor there, not at a text search near the call (CART-2273). v393: bash gets a parse view (CART-2267): a LITERAL brace pair inside a word (`function ble/prompt/unit:{section}/update {`) parses as one word, so the function is its whole name, not `ble/prompt/unit:`. v392: a haskell qualified read `Q.f` resolves through the file's imports AS Q (every one: an alias may be shared), an unaliased module name or the file's own, one def there or none — never the corpus-unique spelling (CART-2268); and the id pass's L carries every lookup (refresh / a materialized file had dropped bind_of and fn_any). v391: a haskell MODULE-QUALIFIED name (`Foldable.toList`, `I.getCPUTime`) is a scope path, so the same-file fallback no longer takes it for this file's def of the name (CART-2265). v390: a bash command's ARGUMENT word names a function only when the command is a function of the corpus or a builtin that takes one (trap / complete / declare -f …): `make clean` inside clean() no longer links clean -> clean (CART-2264). v389: go's type switch and select are modelled as switches (CART-2261): type_case / communication_case are CASES (bodies regioned, labels by their `type` / `communication`), the type-switch alias is a head binder (a def, never a body row), a select arm's receive writes its target (`case v, ok := <-ch:`), a select without default cannot be skipped, and a send reads its channel — in flow's du, df's collect_mentions and the expression IR alike. v388: Forth search order, the P1 remainder (CART-2181): an order effect under control flow that is the IDENTITY on every straight-line segment (cross.fs's Make-Ghost save/restore of current) keeps the order known; a body's own program ends at `does>`, so a derived defining word whose DOES> part has an order effect (`: mem-reg: create , does> do-mem-reg ;`, do-mem-reg deferred) no longer makes each use UNKNOWN, and its uses make defs (assembler mnemonics: `bits:`, `bc:`, `define-format`, …); whether a body defines is still blocked by control flow anywhere in it; a deferred word that is its own target is UNKNOWN at the depth cap. v387: Forth wordlists and the search order (CART-2181 P1): in a corpus that mints a second wordlist (`vocabulary`, `wordlist`) the token provider's load-order walk threads (order, current), binds each mention to the def its search order finds, records each def's wordlist (`nsp`) and IMMEDIATE, and an unbound word says why (`why`, `vis`, `assume`). A corpus that mints none is unchanged. v386: Lua `self.F….X(...)` through a field of self (AceHook `self.hooks.X`, `self.frame:SetWidth`) reaches no method of the caller's own object and, as a dot call, no colon method; a call where such a candidate was vetoed is refused `blocked` with its candidates (CART-2137). v385: under the forth `cross` option `by X` / `buildby X` / `by: X` NAME a word, so a definer after them defines nothing (`by Variable` had swallowed `Builder AUser`; CART-2238). v384: gforth's char literal `'"` (the `'x` form, no closing quote) opens no string, and `'x` is a number, not a mention (CART-2237). v383: a raw Forth token never makes the next one raw (`: '    ( "name" -- xt )` read its comment as code; CART-2235 follow-up). v382: the Forth token reader takes the token after a ticker, an eater or `:` RAW as a word name — `' .(` ticks `.(` instead of opening a comment, `postpone \` no longer ends the line, `: c"dup"` opens no string (CART-2235). v381: the token provider's aggregated unresolved / ambiguous records keep EVERY occurrence (`occ`, flat line, col, …), and the sites verb lists each (CART-2185). v380: token dialect OPTIONS — forth `cross` adds gforth's cross-compiler definers (Cond: … ;Cond, Builder, Code: … end-code, Label, Doer:), switched on by opts.dialect_options / config.token_dialect_options / a corpus; and a definer right after a same-line, unticked [IFDEF] / [IFUNDEF] / [DEFINED] / [UNDEFINED] is NAMED, not run (CART-2183). v379: Forth `alias` reads by its form — a ticked word right before it (gforth's `xt ALIAS name`) is the target and only the name follows; otherwise the two-name `alias new old` (Open Firmware), as SYNONYM (CART-2180). v378: CART-1608 / CART-1610, cherry-picked from wt/apollo 417cac2 (its v263 there): AGC (Apollo Guidance Computer assembly, .agc) is a token dialect — aliases (`X EQUALS Y`) resolve through, code falls through to the next label (~ edges marked `via` / `fall`) — and EVERY host picks a root's provider by one rule — mcpserve and cache.graph folded a pure Forth / PostScript / AGC root to an EMPTY tree-sitter graph, and that empty graph CACHES: without the bump a warm open keeps serving 0 nodes (CART-1608, CART-1610; the v102 precedent). v377: a pack may declare a src_repair, run before the base spec's; the guile pack (shape: libguile/snarf.h) rewrites a snarf macro call `SCM_DEFINE (fn, …, (args), doc)` into the header it expands to, `SCM fn (args)` (tsutil.header_macro_repair, CART-2227). v376: the C spec gets the generic text repairs (#if-split braces, #if alternatives, decoration macros); a LEADING decoration macro the grammar took for the type (`SCM_API SCM f`) is blanked instead of the real type; a trailing decoration (`… SCM_UNUSED`) is blanked; a header's initializer-less non-static global is a declaration (vext) (CART-2226). v375: a C++ decoration macro in a declaration's head (an ERROR holding one ordinary identifier before the declarator, `void IMGcall f(…)`) is blanked before the re-parse (tsutil.decl_macro_repair, CART-2225). v374: the #if-alternatives repair also keeps the first branch where every branch ends mid-statement or leaves its braces unbalanced (a statement head written once per configuration), and a directive's continuation lines count as no statement (CART-2222 part 2). v373: a C++ file with an initializer split across #if branches (`T t[] =` then `#if … { … }; #else { … }; #endif`) is re-parsed with the first branch kept and the directives and other branches blanked (tsutil.preproc_init_repair, CART-2222). v372: a C / C++ var minted from an `extern` declaration with no initializer carries `vext`, and the cross-file use fallback drops such vars when exactly one definition of the name remains (CART-2224). v371: a C++ template SPECIALIZATION (`template <> class Tagged<int>`, `struct Box<T*>`) is a class node named as written, and its base clause is a data.extends row (CART-0442). v370: a C++ file that parses with an error is re-parsed with the directive lines blanked of every simple #if / #ifdef / #ifndef … #endif group whose content does not balance its braces (a brace one group opens and another closes; tsutil.preproc_brace_repair, CART-2220). v369: TypeScript's .mts / .cts files are extracted as typescript (spec exts), CART-2218. v368: C++ inherited calls resolve in the class-chain pass (prov super): every base breadth first, a namespaced / templated head, a templated base's methods by their template-stripped key; the base tier admits only the named class's own method (CART-2176). v367: a C++ class-qualified call `Q::m()` admits only Q's method or a base's (data.extends, template args dropped) where Q's declaration parsed; a member call through Q (`Q::x->m()`) and a class known only by its methods decide nothing (CART-2173). v366: a C++ scope path's qualifier expands a NAMESPACE ALIAS the tree declares once (module node nsal: `namespace i = v8::internal;`), and a qualifier that is an enclosing template's TYPE PARAMETER (`Base::New`) fits no def (CART-2174). v365: a C++ scope-path mention (`CpuFeatures::IsSupported(…)`) links by bare name only to a def whose scope path (namespace path + class) ends with the qualifier, where every qualifier segment is a namespace / class the tree knows; an alias or unknown segment decides nothing (CART-2150). v364: a C++ scope path that is a DEFINITION's declarator (`int C::f(…) {`, through nested paths and `*` / `&` declarators) is the def's own name, no read: the mention walk no longer links it by bare name to another def (spec.def_heads; a prototype still registers its def), CART-2150. v363: a haskell TYPE SIGNATURE's name is a non-read position (no registration of its function), and a haskell def's `exported` comes from its module header's export list (CART-2170). v362: the mention walk links a name several files define to the mentioning file's one PLAIN def of it (L.fn_infile) where nothing else binds it at the site; a table-constructor KEY names no function; a function's own clause head at column 0 is no reference; refresh's and the parallel parent's lookups carry `confined` (CART-2144). v361: a file ending in `return { k = f, … }` names its exports as exactly as `M.k` (module node `mlit`, spec.module_literal): module_alias / loader confirm a fit the literal names under its key (CART-2141). v360: an edge INTO an unparsed (bundle) module is saved with its importing file's shard — only the unparsed node rides the manifest; the edge had been dropped with the session-live synthetic families, so every warm open lacked it (CART-2133). v359: an argument used INSIDE its binder's own declaration (`index, err := prep(index)`) reads the next binder out instead of none: the callback upgrade no longer joins it by name to a same-named function (CART-2152). v358: a file whose language has NO PARSER on the host is an unparsed frontier module (n.noparser = its language), not skipped without a trace; graph_info's frontier.no_parser and note `no-parser` name the languages (CART-2131). v357: a mention in a spec's NON-READ position (spec.nonread_fields: lua's table-constructor key `{ a = f }`, java's annotation name) keeps its mention but links to no var — a key had been a whole-value read of a same-named local (CART-2164). v356: a lua declaration WITHOUT A VALUE (`local K`, `local a, b`) binds its names and records no mention: it had been a whole-value READ of the var on the use axis, so a forward-declared table (`local K; … K = { … }`) read as passed around whole (spec.decl_binder, CART-2136). v355: every lua import-bind map reads the alias of its BINDER (M._bound_at: the import edge's bk against a call's crk, a def's drk, a field alias's rk) — field_alias, the base resolver's bound-receiver gate and drop_overrides, beside module_alias; a field alias is no bare call bound in an inner scope; and the loader pass confirms a name-join guess that already landed on the def it proves (CART-2163). v354: module_alias CONFIRMS a name-join guess that already landed on the bound module's own def (`local D = require('x'); D.f()` with x's table D, an inline `require('x').f()`): the call and its ref edge lose `inferred`, and an adder no longer appends a site its edge already holds (CART-2160). v353: a lua member call through a BASIS table — algebra/derive.lua's `B.eq`, B filled by `apply_to(M)` over a constant list of names (`for _, k in ipairs(ALLOWED) do rawset(B, k, M[k]) end`) — resolves to the module every call site of the filling function hands it: defs carry `basis` (B's binder key, the parameter, the names), calls `aval` (what each identifier argument holds where it is a module: a file, a producing call's range, a parameter of its declaring function), and the `basis` pass links B.x hedged where a site is a name guess (CART-2158). v352: a lua import edge records the BINDER of the name it binds (bk, the scope model's key, as a call's crk), and module_alias links a call `A.f()` through that import only where the call's receiver root has that binder: a function-local or parameter `A` is not the file's `local A = require('x')` (CART-2157). v351: a lua member call whose RECEIVER is a module through a LOADER — `local A = require('x').load(); A.f()`, `A().f()` through `local function A() return assert(require('x').load()) end`, `require('x').direct().f()` — resolves to that module's unique def of the member: calls carry rmod / rcall (the receiver's module file, or the callee range of the call producing it) and defs retmod / retcall (what they return so, through `pcall(require, …)` locals and upvalue caches), and the `loader` pass follows a producing call only through a binding-made link (CART-1406). v350: dedupe_reg decides a site-count tie whose first sites share a LINE by the LATER column (the argument inside its call) instead of by list order, which is pass order and differs on the parallel path (CART-2147). v349: a call through a local the scope model binds AT ITS SITE but fn.locals does not hold (go's block-scoped `:=` and range-clause variables: fn.locals is position-blind and keeps only body-wide binders) is refused fn-value — it had been stamped external no-def, or noise/short for a 1-2 letter name (CART-2146). v348: a C++ NAMESPACE-QUALIFIED call names the free function of that namespace: a def records its namespace path (spec.def_namespace -> n.nsp, '' at global scope) and `Math::Rand()` / `::f()` admit a non-method whose path is the qualifier (or ends with it at a `::` boundary) where dot_calls_are_methods had admitted only methods (CART-2148). v347: the MENTION walk vetoes a MEMBER name in READ position too, not only in write position: `x:gsub(…)`, `basket.currency`, `data.components`, a def head `function Command.f(` reached any corpus-unique def of that spelling that was not confined; a SCOPE PATH (spec.scope_paths: C++ `N::f`, php `C::NAME`) is no receiver and keeps linking (CART-2145). v346: the MENTION walk applies the call resolver's confinement (`confined`: another file's never-escaping local, or a file-local by C linkage, is no target by NAME, CART-0230 / CART-1081): nvim-nio lost 8 ref pairs and 6 reg sites into scripts/gendocs.lua's `local function wrap`, every one a `tasks.wrap` / `nio.wrap` mention (CART-2142). v345: a VOCABULARY word (spec.stdlib_names: python's `add`, `get`) mentioned as a plain `identifier` VALUE, not a callee and not a member name, may reference a function of the SAME file (python `OPS = {'add': add}` registered nothing to the module's own `def add`). Corpora (python ruby rails rspec go rust cpp cppmodern scheme bash blesh odin libs): 0 ref / reg edges changed — a first, wider cut moved 26 and every one was wrong (ble.sh `builtin bind`, `x=exit`, `local exit=0` -> its own wrappers; oscar `value.split` -> `def split`), which is what the identifier-kind and member gates exclude (CART-2135). v344: the PARALLEL path keeps what inline keeps (CART-2140): M.lookups (the id-pass workers' global index) indexes each def's altkeys with its name, as inline's exact does — an escape alias `BnwForce.handle_pre_surface_deleted` (= handle_clear) mentioned in another worker's file registered inline only (factorio: 1 reg edge); and relink's callback upgrade sites its ref / reg at the CALL's range, not a line-only position, so two calls on one line passing one callback stay two occurrences (this repo: 8 edges). Inline output unchanged; inline vs parallel on this repo: 0 differing call or edge sites (was 8) (CART-2140). v343: lua's literal IDENTIFIER key is the member (spec.bracket_literal_member): a call `H['b'](x)` keys `H.b` and a def `M0['assert'] = function` is named `M0.assert`, so either spelling meets the other (both were keyed by their text: the call stamped external no-def, a dotted call missed the def). This repository: 3 calls changed — tests' lsp.handlers['initialize'] no-def -> M.handlers.initialize, flowtype's M0['setmetatable'] same target under its dotted id, health.lua h.error (vim.health) loses a fabricated tail match to flowlabels RULE.error; 15 wow addons: 12 changed, resolved 34959 -> 34965 (5 of them AceHook self.hooks["X"], hedged like the dotted spelling, CART-2137) (CART-0470). v342: zig declares a write classifier (spec.is_write + write_gate): an assignment is a variable_declaration with no const/var token, the target the OBJECT side of a field / index chain before the operator. lib/std: const 6,346 · single-writer 6 · multi-writer 8 · unobserved 4,562; 0 rebinds reported against a container const, which zig refuses to compile (CART-2130). v341: (the user's ruling on CART-2129, narrowing CART-0230) a BARE call into ANOTHER file's local that escapes (exported == false, escapes == true) is refused `blocked`; only a call through the escape table keeps the link (`O.H.f()` dotted, or `local f = H.f; f()`, a same-name field alias). This repository: 70 calls resolved -> blocked, every one a global read in LuaJIT's bytecode at the site (CART-2129). v340: zig declares a `vars` query (container-scope `var` / `const`, @vdecl for a declaration with no `=`): zig minted ZERO var nodes before. lib/std: 10,922 var nodes, 30k use edges, refs unchanged; the zig corpus nodes 9,780 -> 13,580 (CART-0538). v339: an IN-TREE named / destructuring import records the members it binds (edge.members, { local = member }, from spec.import_members) and a bare call through such a local resolves to that member's unique def in the target file (pass import_member; fills a silent call, corrects a name join outside the module; a parameter / local declaration shadows it). ghost core: 768 calls resolved (716 ambiguous, 52 silent), 0 redirected; a text re-read of every caller's import lines agrees 768 / 768 (CART-0419). v338: a name in a NON-READ field is no variable read (spec.nonread_fields, both df builders): lua's table-constructor bare KEY (`{ k = 2 }`; a bracketed `[a]` key is still read) and java's annotation name (`@SuppressWarnings`). exprcensus synlua 49 -> 0, libs 204 -> 188; dfgate synlua / synjava / libs unchanged (CART-0403). v337: a bare lua call whose name is FREE at its site (the scope model finds no binder: call.cfree) never reaches a def of its OWN file whose syntax made it a LOCAL (spec.free_names_skip_locals): a call after a block reached that block's `local function`, as did a call before its `local function` and `lv()` inside `local lv = function`. This repository: 2 calls -> blocked (a builtin `print` before the file's `local function print`), each a GLOBAL read by LuaJIT's GGET at the site (0 of 3,000 bound calls are); another file's local is CART-0230's question and unchanged (CART-2128). v336: a php INCLUDER is recognised by its BODY (spec.def_includes -> node.incl: the parameter that ends the path it includes, and the prefix when it folds); after resolution each call resolved to one includes its literal argument's path (exact under a rooted prefix, else a tail match, via path-tail), upgrading a name-matched edge at that line; a require_* verb whose body provably includes nothing loses its name-matched edge. mantisbt: 2,821 require_api edges loader-name -> path-tail (same targets), 15 require_css edges withdrawn, plugin_require_api +2 (CART-2126). v335: a HEDGED import edge says why (via = 'loader-name' for a verb recognised by its name, 'path-tail' for a computed path matched by its tail), and the store's import index keeps inferred / via; graph_info's import-trust note and the require-cycle lint read them (CART-2126's prerequisite). v334: a php COMPUTED include folds (spec.import_fold): __DIR__ / __FILE__ / DIRECTORY_SEPARATOR / dirname( X [, n] ) / a set-once local give an exact root-relative path; an unknown prefix (a global, a function's return) leaves a literal tail matched at a path-segment boundary while unique, the edge hedged. mantisbt: 108 import edges added (75 exact, 33 hedged), 0 removed; 64 of its 72 `$dir . 'x.php'` sites (was 0); core/ +6, grocy +5, sylius +3 (CART-0944). v333: a java receiver typed through a LOCAL / parameter / loop variable of a SIMPLE nested class name carries its lexical class path (a field's type is scoped at its class: undecided; an anonymous body on the way leaves the earlier reading); loop / catch / resource variables record their qualified type (tyq). hive: 574 `_Fields.getFieldName()` samefile -> resolved; elasticsearch server: 2 resolved, 7 retargeted to the declared qualified type (`for (IndexRoutingTable.Builder b : ..) b.build()` had reached RoutingTable.Builder.build) (CART-2123). v332: java receivers the source decides — `getClass().getName().m()` is keyed java.lang.String::m (getClass final, Class final; stdlib-vocabulary names stay bare), and a parenthesized / ternary / cast receiver carries its terms as rt.flow, evaluated by the return rounds as a type-variable head's return flow (one target resolves, several refuse over the dispatch set; an unsettled flow falls back to the name join). hive api (one extraction): 908 compareTo external, 908 getScheme refused over 2 not 1,816; elasticsearch server 43 resolved (casts), 2 wrong same-file picks withdrawn; libs 3 resolved (CART-2122). v331: an anonymous / enum-constant body's member (java, path '') carries its body's range (abody) and is never the resolved target of a call outside that body — the base sites veto it, the class-chain pick too, and the pass driver withdraws a pass's (refused `blocked`, no edge); a this / implicit-this call inside a body takes that body's own member first. It stays in the name indexes. elasticsearch server 901 withdrawn, 122 own-body picks, 6 retargeted to the inherited declaration; hive 25 / 10; libs 14 / 8 (CART-2124). v330: the mention index gives a file the identifier pass left WITHOUT an entry (no function body, no module variable: a java `record Details(String name, …) {}`) an entry for its definitions' names when its language indexes names; elasticsearch libs: 38 java and 7 cpp definitions were in no entry. graph_info reports the per-language skip by rule (CART-1008). v329: a call on a CREATED receiver, `new B.K().m()`, carries the path its creation names (the head lookup a written `new B.K()` gets): `new Z.Kay().f(1)` had reached this file's Kay.f (CART-2121). v328: java nested-class paths ARE MEMBERS' — a def inside an anonymous / enum-constant body carries path '' (on no named class's path: no same-file pick reads it as the named class's overload, and a call outside its body never reaches it); a call inside one carries '' (undecidable: every same-file pick refuses); a QUALIFIED spelling (`new B.K()`, a variable declared `B.K<..>`) resolves its head lexically, through supertype clauses — a head no enclosing scope names is another file's class (''); build_symtab's stubs carry variadic / synth / ovl. Against v327: hive 7 resolved / 10 withdrawn, elasticsearch server 295 / 140 (withdrawn: `new IndexRoutingTable.Builder()` and `settings.build()` on a Settings.Builder had landed on this file's own Builder), libs 22 / 9; against v326 (all of CART-2121): hive +3,910, server +10,151, libs +1,039 samefile -> resolved, no CART-1077 pick withdrawn (CART-2121). v327: the ARITY pass reads a SAMEFILE refusal too when its candidates are overloads of ONE class (every one on one nested-class path, the call's own when it names one), and a java record's implicit canonical constructor carries its components as params (varargs last: variadic) — it had none, so the pass read it as 0 and sent `new E(Set.of(..))` to a declared E(List). hive standalone-metastore 3,913 samefile -> resolved; elasticsearch server 9,996 (+59 record calls ambiguous -> resolved, 7 wrong record picks withdrawn, 9 chain calls typed through a newly resolved head), libs 1,026 (+30, 10 withdrawn) (CART-2121). v326: java NESTED-CLASS PATHS — a method node carries its class's dotted path (cpath, nested classes only) and a self / written-class call the path of the class its key names (lexical: the member type of the innermost enclosing class that declares it; declines past a class with a supertype clause). A same-file refusal takes the ONE candidate on that path. hive standalone-metastore: 1,722 samefile -> resolved (1,148 `_Fields.findByThriftId`, 574 `new X()` of Processor / AsyncProcessor's nested functions), every one checked against an independent brace scan, nothing else moved (CART-1077). v325: java supertypes from OUTSIDE the tree — a supertype row carries its head's single-type import (imp) and is marked ext when that import binds into no file of the tree (an unqualified JDK import included, its name still captured; log4j's AbstractStringLayout.Builder; a test framework outside the root). Every supertype reader skips ext rows, and the class-keyed external gate no longer counts a library parent / iface (or an import path) as a project class. elasticsearch server (batched, full fileset): 471 wrong joins withdrawn — 184 super.m() resolved to the caller's own override, 287 a library-keyed call joined to another class's method; libs 17; nothing resolved newly (CART-2079). v324: a java nested class extending / implementing a SAME-NAMED nested class (`Builder extends FieldMapper.Builder`, `Bucket implements MultiBucketsAggregation.Bucket`) is a supertype row (child == parent, `written` qualified). Simple-name readers skip it (build_super, the return rounds' maps, resolve_interface, lint's hierarchy, bandlink); the file-aware resolve_super and binding superfiles resolve `written` to the outer class's file; a same-named super.m() keys nothing (never the child itself). elasticsearch server (batched) +38 super resolutions, libs +7, nothing else moved (CART-2080). v323: resolve_super is FILE-AWARE where the spec resolves class names by package (java): the head class is the one its name means from the calling file (own file, import binding, same package's Head.java) and each hop reads THAT file's extends row — an imported p.a.Bound no longer reaches the parent of an unrelated nested Holder.Bound; a simple-name collision no longer blocks a nested subclass's parent. elasticsearch libs +21, server (batched) +6 super resolutions, none withdrawn (CART-1964). v322: JAVA NESTED / LAMBDA RECEIVER TYPING — `Outer.Inner<…>` types as Inner (it was untyped, and the lookup walked out to an outer same-named binder); the written qualifier rides the call (qcls) and, when the tree has Outer.java, a target in the caller's own file is vetoed and the outer file's Inner::m picked (spec.nested_file); an untyped lambda parameter binds its name with no type; a JDK-headed nested type (`Map.Entry`, `java.util.Map.Entry`, `System.Logger`) keys whole and stays external. elasticsearch/server (batched): +253 resolved, 32 retargeted from the caller's Builder to the outer class's, 67 wrong joins withdrawn; libs +16, 1 withdrawn (CART-1963). v321: the java ENTITY MODEL on data.typerefs — a field row carries its JPA relation (jpa = OneToMany / ManyToOne / OneToOne / ManyToMany) and mappedby, and Lombok exclusions (xeq / xts); a class row (field '') carries the structural methods Lombok GENERATES (lombok: @Data / @Value / @EqualsAndHashCode / @ToString). Read by the type-cycles tactic's bidirectional witness; calls identical on elasticsearch/libs (CART-2120). v320: a C++ member call on a GLOBAL variable is typed by the global's declaration — c / cpp module vars carry tcls / tptr (spec.decl_class), a receiver no param / local binds and no field names resolves through the ONE non-torn global so named (in a free function, or a member of a class whose whole chain the tree declares); qhow global. luanti +111 (g_settings->get …), 7kaa +295, dav1d unchanged, nothing retargeted (CART-2119). v319: a C / C++ parameter declared through a REFERENCE (`const Foo &r`, `Foo &&rv`), an ARRAY (`int a[]`) or a DOUBLE POINTER (`Foo **pp`) is in its function's params (and ptypes): fn_params unwrapped only a single pointer. luanti: 1,256 functions gain params; calls, edges and df inputs identical on luanti, 7kaa, dav1d (the scope model already bound them) (CART-2118). v318: java field TYPE REFERENCES are recorded — data.typerefs rows { typename, field, refs, static, file }: every class name a field's declared type names (base, generic arguments, wildcard bounds, array element; a qualified name keeps its qualifier). Not a resolver input; the type-cycles tactic reads it. Calls identical on elasticsearch/libs; cache +0.44% (CART-0697). v317: a binding's DECLARED TYPE is stored (spec.decl_type, c / cpp / go / rust): a module var's `ty`, a function's `ptypes` aligned with params ('' = none written), as written (`const Foo*`, `*Foo`, `&Bar`); `auto` / `:=` / untyped let record none. No call moves (luanti, hugo, ripgrep, dav1d identical); cache +0.2-0.5%; luanti 260 / 318 vars and 7208 params typed (CART-0696). v316: a MULTI-CLAUSE function's range takes its last clause's END COLUMN with its end line (spec.merge_equations: erlang, haskell) — it kept the first clause's, so calls past that column on the last line were owned by no function: ejabberd 156 calls gain their fn (+107 ref edges), ghc compiler/GHC/Core 135; no resolution moves (CART-2115). v315: a C++ name match its receiver's DECLARED class contradicts is withdrawn — the target method's class is neither the declared / enclosing / field class (through typedef / using aliases, data.typealiases) nor an ancestor nor a descendant of it; external typed-receiver instead. Not vetoed: an undeclared project class (bases unknown), a target whose ancestry leaves the tree, an ambiguous base list, a constructor, an enclosing class. luanti/src 70 withdrawn (irrlicht grab / setTexture / getFont / fill, libc free), +1 via an alias; 7kaa (headers outside its root) unchanged (CART-2114). v314: C++ INHERITANCE — cpp's super_query records one data.extends row per base of a class / struct (`ns::B` keys B, `B<T>` keys B, a std:: base none); the recv pass walks the bases level by level for an inherited METHOD and an inherited FIELD (nearest level, exactly one definition; two bases at one level refuse). luanti/src +466 resolved (465 recv, 1 super), 7kaa +1, nothing retargeted; cold == parallel == warm. Lint's override alibi now sees C++ overrides (CART-2116). v313: C++ FIELD RECEIVERS — cpp scan_fields records a class's fields with their declared class + pointer depth (data.fieldtypes rows carry ptr), recv_class records an unbound receiver inside a member function / `this->f` as owner + field + operator (c.rfld), and the recv pass types it through the field when the operator fits: luanti/src +542 resolved (qhow field), nothing retargeted; 7kaa unchanged (CART-2112). v312: the cbarg pre-scans (extract's and relink's) mark a function only from an argument in a language that reaches it (M._join_lang_ok): an erlang pattern variable `E` had marked brotardcast's one JavaScript `const E` in relink only, so its 15 calls were local_callable in parallel and base inline; inline == parallel on the parent now (CART-2109). v311: the return rounds run ONCE MORE after the profile mint when the mint resolved anything, then the mint again — a chained call whose head only the mint resolves (`x.querySelectorAll(s).forEach`) is typed cold as a warm relink types it: converse.js +3 stdlib (NodeListOf.forEach), cold == warm == parallel; ejabberd / jquery unchanged (CART-2110). v310: C++ RECEIVER TYPING — the C-family scope model's binders carry their declared class + pointer depth (tsutil.c_decl_type); cpp's recv_class records a call's receiver class as a side fact c.rcls (a declared binder whose operator fits its declarator, `this->`, a bare call inside a member function), and the additive `recv` pass resolves a still-unresolved call to the ONE definition of `<class>::<callee>` (or `ns::<class>::<callee>`). Every resolved target unchanged: luanti/src 15196 -> 16878 resolved, 7kaa 13970 -> 16228; dav1d (C) unchanged (CART-2111). v309: `prov = 'base'` SPLITS — an exact match on a key qualify_call keyed from the receiver's INFERRED type (a binder's declared type, the enclosing class of an implicit this / self / $this / super, a `new T()` receiver) is `recv`; a bare name match, a class the source wrote and a typed key that landed by its tail stay `base`. A call carries `qhow` (binder / self / super / ctor / written). Every `to` unchanged: elasticsearch/libs base 16669 -> 6656 + recv 10013, ripgrep 504 recv, luanti 0 (CART-0695). v308: a JAVA `Class::m` call refused ambiguous between same-named classes in DIFFERENT files is decided as java decides the simple name: the calling file's single-type import binding, else the same package's TOP-LEVEL class (same directory, `U.java`); several overloads of the chosen class narrow the refusal for the arity pass (spec.class_by_package). elasticsearch libs: 6 calls refused -> resolved, 0 others moved (CART-2074). v307: a mention whose innermost visible binding is a LOCAL / PARAMETER names that local even with no outer binding of the name in its scope chain — it had linked by same-file / unique name to any var: java `IndexInput input` -> a NESTED class's field, lua functions' own `c` -> a `local c` in a chunk-level loop body, go's blank `_`. PHP keeps its links (spec.function_vars_reach_file: an included file runs in its includer's function scope). use edges removed / added: libs 323 / 0, lua/cartograph 193 / 0, hugo 90 / 0; php / ruby / python / c++ / rust / js unchanged (CART-2076). v306: a DEFINITION's own name is in its file's MENTION INDEX entry (data.names) — an object-literal key (`getJSON: function`), a class method / field name: no identifier node, so the id pass never recorded it. Unioned per file under the index's rule (3+ chars, stdlib out, identifier-shaped), only into files the language indexes. jquery/src: defs in no file's entry 108 -> 44 of 392, every one now the documented rule (4 short, 40 stdlib) (CART-1008). v305: a JAVA identifier ARGUMENT names a function only when its value is one — a lambda bound to the name (node field vfn, from spec.fn_value_types) — never a same-named declared method or record accessor (spec.arg_fn_values = false), in extract's callback upgrade and relink's mirror. elasticsearch libs: 81 -> 53 upgrades (-28 refs), server 466 -> 119 (-302 refs), every retained one a vfn (CART-1969). v304: an INCREMENT `i++` / `--i` (update_expression: c / c++ / js / ts / java / php) defines its target and reads it (rmw), as `i += 1` does; a do-while CONDITION row keeps its rmw list (`} while (++i < n)`). 7kaa 5511 / 114964 flow rows moved, libs 1489, jquery 127; call resolution unchanged (CART-2099). v303: GO WRITES ARE DEFS — an assignment's targets (its left expression_list now passes def-position through), `:=`, `var` / `const`, `for … := range` and `i++` / `i--` define their names (`i++` reads it too, rmw); before, no go variable was ever defined and every target was a use. hugo: 23322 of 59034 flow rows moved; python and lua rows unchanged (CART-1896). v302: a graph DECLARES its position base (data.pos_base = at.BASE: 0-based line, 0-based byte column), carried by the manifest; validate.lua rejects a graph without it (CART-2086). v301: JAVA ARITY OVERLOADS — a call refused ambiguous whose candidates are all overloads of the ONE class its key names is decided by its argument count: one fixed-arity overload taking the count and no varargs one accepting it, or no fixed one and exactly one varargs one (count >= its fixed prefix); a fixed + varargs pair both accepting stays refused, a same-arity type overload stays refused, a truncated candidate list or a spread argument decides nothing. A `T...` def carries node.variadic (spec.variadic_def). Runs ahead of the return-type rounds, so getBean(X.class) now types its chained call (CART-0676). v300: a JAVA import of a MEMBER of an in-tree class — `import a.b.Outer.Inner;`, `import static a.b.Outer.m;` — resolves to the outer class's file: trailing class-shaped segments are dropped and the prefix resolves by the whole-path rule; a lower-case segment (a package) stops the walk (CART-1054). v299: the TOKENS provider's ambiguous refusal is the shared record (tsutil.refusal): `cands` = up to 8 sorted node ids, `n` = the true count — it carried the whole node list and no `n` (CART-0689). v298: a JAVA receiver whose declared type names a TYPE VARIABLE in scope (the enclosing method's / constructor's, then each enclosing class's up to a static boundary) is keyed by the variable's FIRST BOUND's class, and an UNBOUNDED one gets no key — `class H<Session extends Flushable> { Session item; item.flush() }` is Flushable::flush, never the class Session's (CART-0677). v297: ONE tsutil.unparen (CART-1114) — a second, narrower copy assigned later had won at runtime, so ruby's parenthesized_statements was never peeled: `if (@x.nil?) @x = …` was not a guarded write and `while (true)` not a constant loop. A wrapper is now peeled only around exactly ONE non-comment named child — `if (/* c */ !g)` reads its condition, not the comment; ruby `(x = 1; x)` and c++ `if (init; cond)` stay unpeeled; c++ condition_clause joins M.PARENS. v296: a TYPESCRIPT / TSX `implements` clause and an interface's `extends` are data.implements rows (spec.iface_query; `G<T>` keyed G, a namespace-qualified `ns.J` keyed J with written = ns.J, one whose last segment is the class's own name none). Rows only: the javascript family declares no redirect gate, so resolve_interface draws nothing from them; go-to-implementation reads them (CART-0692, the typescript half). v295: the java supertype-file reach continues past a NESTED supertype by its simple name — v294 queued `Outer.I` as the next hop, whose own clauses are keyed `I`, so the reach stopped one hop past it (CART-0690 follow-up, 8e697983). v294: a JAVA supertype written QUALIFIED is a supertype when it is NESTED — `extends Outer.Base`, `implements Outer.I` (class / interface / record / enum) key the last segment as every nested class is keyed, carry `written` = Outer.Inner, and the supertype-file reach resolves the head as Java does; super.m() reads the clause the same way. A package-qualified name, a JDK head (Map.Entry) and a last segment equal to the child's own name key nothing (spec.super_name, CART-0690). v293: a JAVA `new T(…)` of a JDK class — written package-qualified (`new java.util.logging.LogManager() {}`) or imported — is keyed by its FULL name, as field types are, so a project class of the same simple name is not its target (CART-2070 follow-up). v292: a JAVA PARAMETER or LOCAL that shadows a FIELD is that binding — the CART-1010 shadow rule now counts a `field` binder as an outer binding, so `U(int size) { check(size); }` makes no use of var:size; a MEMBER name (`this.size = size`) is exempt, it is reached through its receiver and still writes the field (CART-2075, and CART-1904's `IndexInput input = …` local read as a write of the field). v291: a SYNTHETIC def is never a bound argument's value — a java record component passed as an argument (`check(count)` in a method of `record R(int count)`) no longer reads as passing its implicit accessor R::count, a ref edge to a method no line names (M._bound_veto, CART-2071). v290: a JAVA `new T(…)` CALLS T's constructor — keyed T::T like any Class::m call (it carried the bare class name, so no constructor was ever a target), and a generic `new T<A>()` / a nested `new O.T()` is a call row at all (the query captured a bare type_identifier only). A class with no declared constructor has no T::T (CART-2070). v289: a JAVA RECORD's COMPACT CONSTRUCTOR (`public R { … }`) is a minted constructor R::R — its parameters are the record's components (spec.params_of, and the scope binder), it owns its calls and its body has flow rows; they had belonged to the file's region, which carries no java rows. A `static { … }` block stays region-owned (CART-0379). v288: a JAVA RECORD component's implicit accessor is a method node (`record D(String m)` mints D::m, synth, unless the body declares m() itself), and a record's components are typed fields of its scope and of data.fieldtypes — `item.m()` / `sig.m()` resolve into the record, not by a name match on another class (CART-2068). v287: a PHP class-keyed call the resolver left WITHOUT a target walks its class's chain by FQCN (class, parents, traits, parent interfaces), level by level, for a member matching CASE-INSENSITIVELY — the nearest level with exactly one match answers, two refuse; inherited constructors included. Fills an empty slot only (CART-2069). v286: a PHP EXPLICIT static call `T::m()` / `A\\T::m()` is keyed by the class it names (an alias by its real class) behind v284's class veto — it had been looked up by the bare member across every class (CART-1974). v285: a PHP call receiver is TYPED by a declaration PHP enforces — a parameter's single class type hint when nothing in the function rebinds the variable (assignment, destructuring, foreach, catch, global / static, by-reference use or alias, $$v / extract / include), or a typed / constructor-promoted property of the enclosing class (`$this->p->m()`); keyed Class::m behind v284's class veto, whose chain now also walks an interface's `extends`. A receiver passed as a call argument is hedged (a by-reference parameter could rebind it) (CART-1967). v284: PHP `new T()` CALLS T::__construct (it recorded no call at all), and a php call whose key names a class (new T, self:: / $this-> / parent::) resolves into a target only when the two are the SAME CLASS by PHP's rules: the call's class as written read through the calling file's namespace + `use` aliases (data.classnames, a new by-file resolver input), against the target class in its own file's namespace — a bare short-name match is vetoed into a refusal (CART-0735). v283: a JAVA import edge carries its BOUND NAME — the last segment of `import a.b.C;`, the member of `import static a.b.C.m;`, none for a wildcard; a Java import re-exports nothing (spec.import_reexports = false), so a bound class's call reaches its own file and its SUPERTYPES' files (extends / implements, per (file, class), names resolved same-file / import bind / package) and not what its file imports; a record's and an enum's `implements` are recorded (CART-0671). elasticsearch server: 219 calls resolved through supertypes, 48 refused (41 wrong name matches; 7 right only by a typing defect, CART-1963), none moved elsewhere. v282: bash's ARITHMETIC FOR is a control loop — du stops at its do_group body instead of harvesting it onto the head row, and the condition's bare words are variable reads on both sides (spec.arith_reads, flow.arith_name; CART-0668). v281: a name a function BINDS ITSELF is that binding — the mention pass no longer links a mention inside a function whose params / own locals name it (or an enclosing one's) to a top-level function of that name, unless the target is a plain def written inside that function (it rebinds the local); fnRanges[].b carries the binders to parallel workers (CART-0629). v280: a COMPOUND assignment `a += b` defs its target AND reads it (rmw): python/ruby/rust recorded no def at all, js/c/cpp/java/php/bash/zig lost the read (CART-0433). v279: ruby's LOOP MODIFIERS are loops — `x while c` / `begin … end while c` were one plain row, the begin body with no rows; their head reads only its condition (flow HEADFIELD + ruby ctrl/preloop, for_init stops taking a preceding body as init; CART-1889, CART-0394). v278: ruby `for x in xs` BINDS x — its head row read def={} use={x,xs} (flow LOOPVAR, CART-0377: the form is in no registered corpus). v277: a receiver the profile types withdraws an INFERRED name-join it already had — the call's target and its ref-edge site (`c:named()` on a node had reached band.lua's Band:named; 634 on our tree, CART-1887). v276: the lua lexical-scope binder sees EVERY same-file definition of a name, not a samefile refusal's capped sample of 8 — a name defined 9+ times in one file had its later definitions' calls refused (CART-1883). v275: a lua DOTTED def carries drk and a dotted call crk — its root's binder; a resolution whose roots are different bindings is INFERRED (CART-1715). v274: a lua module node carries mtab (the module table it exports); an import's `m.f` that is not that table's own member is INFERRED (CART-1715). v273: the cbarg pre-scans mark a function only when the argument's BINDER is it (no longer another file's same-named local, CART-1715), and relink applies the monkey-patch fence to the merged graph — the inline and the parallel graph agree again (CART-1733). v272: a lua call through a same-name FIELD alias (`local f = H.f; f()`) carries cba and its by-name edge is INFERRED (CART-1715). v271: a call ARGUMENT (an identifier, a field path's root) carries its BINDER at the site, argv `bd` (row / global / param / inner local, CART-1715): effects decides by it, not by the first same-file name. v270: a lua function node carries sw — its stores through a CAPTURED or ALIASED name (`local q = state; q.cur = nil`, a closure writing its factory's parameter), so effects no longer reads those writers as pure (CART-1693). v269: a lua TABLE-CONSTRUCTOR argument carries its simple `key = name` fields (argv prefix): an installer part's INLINE shared table resolves its members to the host's functions; a local bound to a factory's one returned closure (F#ret) calls it (CART-1681). v268: a receiver typed by member evidence types its UNRESOLVED calls too; lua string typing no longer fails on a bare `local x` of another name in scope (CART-1621). v267: a lua call carries gp (±param) when it runs only under a param predicate — a then-arm, an else or ELSEIF arm of `if <param>` (CART-1567). v266: a lua LAZY NAMESPACE (a table whose __index requires prefix .. key) binds each N.k it is used as to the module prefix..k — import edges with lazy = true (CART-1619). v265: inside a stdlib's own tree a prefixed call with no exact def resolves to the member the profile places in its module file (vim.fs.joinpath -> vim/fs.lua M.joinpath, CART-1619). v264: inside a stdlib's OWN tree (a def at a file the active profile names as its source, never a decl) a stdlib-prefixed call binds across files (CART-1614). v263: a lua function with an EMPTY body in a ---@meta file is a DECLARATION (node field decl): effects never read its body as the callee's (CART-1615). v262: a lua local DERIVED from a param (index chain, alias, pairs / ipairs value) is the param — direct writes are pw, a handed-on one maps to it (CART-1566). v261: a C / C++ macro BODY reads the vars it names; a function-like macro's parameters read nothing (CART-1578). v260: a def nested in another function is reachable by name only inside it — mention fn-refs and the callback upgrade (CART-1562). v259: GO package-qualified reads (pkg.Var) resolve through the import binding; this module's imports resolve to any file of their directory (go.mod-anchored); pkg.Var.Method() reaches the bound file (CART-1580). v258: the mention path's unique-FUNCTION fallback never crosses languages (CART-1604). v257: function ranges carry an END column — a mention after a same-line callback is the enclosing fn's (CART-1590). v256: a python def under a DOTTED decorator (@register.simple_tag, @pytest.fixture) is registered (CART-0704). v255: RUST receiver typing — a typed param / let annotation / struct literal / T::new() keys Type::method; rust opts out of the Class::m-is-external gate (CART-1599, rust). v254: GO receiver typing — a call on a typed receiver / param / var / literal-bound local keys Type.method; generic methods are minted Type.method, not under the receiver variable (CART-1599, go). v253: a bare CALL bound at its site (go / rust / c / c++ / python) resolves to no function but its binder's def; a binder's own initializer is out of its scope (CART-1602). v252: a multi-assignment's function is minted under its OWN name only (CART-1601). v251: PHP has a scope model — a function binds its params and EVERY variable its body names, minus global / superglobals (CART-1598). v250: RUBY has a scope model — method params / locals from their FIRST assignment, block / lambda params (CART-1598). v249: C / C++ have a scope model — params (function pointers too), block declarations, for / range-for / condition / catch binders; fn_locals for callees (CART-1598). v248: a bound call ARGUMENT is decided by its binder alone — the same-file def starting inside the binder's DECLARATION (java fields / locals record its rows), never the position-blind fn-chain gate (CART-1598). v247: RUST has a scope model; a call ARGUMENT bound at its site never upgrades to a function by name but the def its binder declares; go / rust fn_locals narrowed to the binders visible across the body (CART-1598). v246: GO has a scope model — receiver / params / named results, block := / var / const from their row, control initializers, range :=, type-switch alias; fn_locals for call arguments (CART-1598, go). v245: PYTHON has a scope model — params and every local a body assigns are bound function-wide, global / import free; fn_locals gates call arguments (CART-1597). v244: a string bracket key names its field by its CONTENT — python's quote was the field name; an escape / interpolation is dynamic (CART-1596). v243: an update expression used as a VALUE also reads its target (js / java / c / c++ / php) (CART-1595). v242: a javascript / typescript OBJECT-LITERAL function (pair value, object method) is cbarg — alive by its object, never a bare same-file call target; field_fn_cbarg is a node-type set (CART-1592). v241: javascript / typescript block and module LOCALS are bound — except one holding a require() (CART-1594). v240: a javascript / typescript SHORTHAND property is a mention — a read of its var, a registration of its function (CART-1593). v239: javascript / typescript PARAMETERS are BOUND (a params-only lexical scope model) — never linked across files to a homonym (CART-1589). v238: the cross-file unique VAR fallback is partitioned by LANGUAGE — no lua mention links a javascript var (CART-1587). v237: MEMO CALLS are set-once writes of their receiver at a dynamic key — java computeIfAbsent / putIfAbsent, python setdefault, go LoadOrStore, rust get_or_init / entry(k).or_insert (CART-1585). v236: use edges are COLUMN-aware — a same-line callback no longer claims the mentions before it (CART-1586). v235: ruby WRITE AXIS + GUARD GRAMMAR + instance variables as fields (CART-1584). v234: java GUARD GRAMMAR (CART-1583). v233: INSTANCE STATE — receiver-field `field` nodes + method -> field `use` edges (CART-1575). v232: rust GUARD GRAMMAR (CART-1582). v231: go GUARD GRAMMAR + value-less package vars minted (CART-1579). v230: c / c++ GUARD GRAMMAR (CART-1576) and pointer globals minted as vars (CART-1577). v229: a GUARD GRAMMAR for python (CART-1574). v228: a GUARD GRAMMAR for javascript / typescript / tsx — guarded and set-once writes (CART-1573). v227: STRUCTURAL receiver typing — the one profile type declaring every member called on it; the base profile and the project's classes compete (CART-1571). v226: the L2 profile TYPES a receiver from its uniquely owned members (CART-1570). v225: a call's candidates are filtered by LANGUAGE before the resolver branches (CART-1568). v224: a `field` argument names its whole dotted path (CART-1563). v223: a Lua FIELD-PATH argument (`w.order`) is `field` with its root and first field (CART-1560). v222: a Lua TABLE CONSTRUCTOR argument is `ctor`, not an opaque `expr` (CART-1547). v221: an ANONYMOUS fn node carries `anon` and relink's index leaves it out, as link does (CART-1490). v220: THREE MORE FALSE LINKS GONE (CART-1497/1498/1499): an installer part's SHARED aliases and the host's table-of-locals alt keys (PARTS.key); an identifier argument bound as the caller's param never upgrades to another file's function; a stdlib-prefixed override binds only its own file
-- v219: A HIGHER-ORDER REFUSAL NAMES ITS PARAMETER (CART-1495: owner fn + index, for the effects fixpoint's substitution) and refusals intern by their WHOLE content (CART-1496: the listed key merged records differing in owner/param/macro)
-- v218: THE INSTALLER FAMILY (CART-1493): a part `return function (M, …)` installed by `require('part')(M, …)` writes the host's table — the algebra parts' M.x calls resolve to the family's one M.x (lua/: algebra M.* ambiguous 158 -> 17)
-- v217: AN INLINE REQUIRE NAMES ITS MODULE (CART-1113): `require('m').f(…)` resolves to m's f through the import edge at its path argument (lua/: ambiguous 407 -> 21)
-- v216: A LUA METHOD CALL IS NEVER LINKED TO A PLAIN FUNCTION (CART-1491): `x:f()` passes x as self, so a name-only resolution to `M.f(...)` / a local `f` is vetoed to a `blocked` refusal (1,053 such links on lua/: tree:root -> M.root, timer:is_closing -> a local)
-- v215: THREE RESOLUTION FIXES, ONE BUMP (the cache holds linked graphs; 65bb8cc and bc7560c shipped without moving it): a rebound parameter is no param write (CART-1484, the `pw` fact); a same-file name defined several times is bound by LEXICAL scope (CART-1059, Lua samefile 670 -> 33); a bare Lua call binds bare names only and a multi-assignment pairs name i with value i (CART-1487/1488: 714 bare calls had been linked to a wrong qualified def)
-- v214: A SAVE NO LONGER RE-APPENDS SITES (CART-1439): xlang.link and relink's module ownership appended every site again on each save (our tree: 39,671 -> 45,602 at-sites over three saves); a cache written after saves held the inflated counts
-- v213: A LUA `local` MODULE VAR IS NEVER A CROSS-FILE USE TARGET (CART-1473): var nodes carry `vlocal`; TSM 1,061 -> 371 cross-file use edges, our tree 2,831 -> 1,040
-- v212: THE MEMO IDIOM'S EARLY-EXIT SPELLING IS SET-ONCE (CART-1433): `if c[k] then return c[k] end … c[k] = v`
--- (directly, through a `local v = c[k]` alias, or `~= nil`) classifies the write gw = 3 like `if not c[k] then … end`;
--- also the absence test spelled on an alias, the write inside it (`local v = c[k]; if not v then … c[k] = v end`);
--- lua/cartograph's set-once use edges 15 -> 50. Cached graphs carry gw on their use edges.
--- Prior: v211: A CALL IN AN ERLANG MACRO BODY IS ATTRIBUTED AT EACH USE OF THE MACRO (CART-1133, spec.fun_refs):
--- `?INFO_IDENTITY(...)` in a function references the same-file functions the -define body calls (to a fixpoint).
--- Prior: v210: AN ERLANG `fun f/N` IS A REFERENCE (CART-1132, spec.fun_refs): the named function of the same module
--- gets the callback convention's hedged ref from the enclosing function (47 of 76 dead-function findings on ejabberd).
--- Prior: v209: ERLANG FUNCTIONS CARRY THEIR EXPORT VERDICT (CART-1131, spec.exported_def from -export / export_all):
--- the dead-function rule reported exported functions as dead (1216 of 1770 on ejabberd, +472 in export_all modules).
--- Prior: v208: AN ERLANG CALL ON A VARIABLE MODULE IS DYNAMIC (CART-1129, spec.dynamic_call): `Mod:f()` no longer
--- goes to the name resolver, which matched 270 of 519 on ejabberd to ONE same-named function (the dispatcher's own, or
--- an arbitrary implementer: a definite single edge where the truth is a set). dead-function 1850 -> 1858: eight backend
--- functions were alive only through such an edge, and the population step (CART-1130) is what restores them.
--- Prior: v207: A MACRO NAME IS NOT A VARIABLE (CART-1121, spec.name_skip): erlang's `?MODULE` no longer records a
--- use (or, in a pattern, a binding) of MODULE; and an IMPORT EDGE CARRIES ITS SITE (CART-1122): `at` = the path.
--- Prior: v206: AN ERLANG `fun` IS A SCOPE OF ITS OWN (CART-1106): its clauses are rows (arms under a pre-condition
--- loop head) instead of being folded into the row carrying it, its head names shadow, nothing it binds is visible
--- after it, and a case in a case's SUBJECT keeps its arms. The ejabberd/src self-gate 138 -> 33, all match tests.
--- Prior: v205: A STITCHED MULTI-CLAUSE FLOW PROJECTS TO EVERY CLAUSE BODY'S STATEMENTS (flow.coarse): the
--- 'clauses' head and its clause arms are transparent, so a merged erlang function's df is no longer ONE row (v204
--- collapsed them: one-statement functions 5603 -> 6073 on ejabberd; now 3925, df statements 24402). Prior: v204:
--- ERLANG HAS A FLOW LAYER (CART-0957): a clause head and every pattern bind (spec.pattern),
--- case/receive/if arms are alternative rows, a bound name in a pattern is a match test (flow.single_assignment),
--- and a merged multi-clause function's flow covers every clause as arms (flow.append_clause), not the first
--- clause alone. Prior: v203: THE PARSE VIEW GROWS PAST LUA (parseview.lua, CART-1092): scheme masks a symbol-initial `@`
--- and guile's `#{...}#` (the 0.12 grammar rejects both; one turned tree-il.scm into a single ERROR) and tears node-locally;
--- cpp turns `= default` / `= delete` into a same-length `{}` (a namespace-scope defaulted ctor was an assignment, and a
--- deleted one swallowed the next declaration). Prior: v202: THE NVIM 0.12 GRAMMARS (CART-1087 phase 0), one bump for the set: go's statement_list is a body
-- (flow regions through it, forms descend it; CART-1088), a container region injected twice is extracted once (CART-1091),
-- a macro-typed constrained C++ constructor is named from its real declarator (CART-1090), and an erlang remote call keeps
-- its module under the nested (remote ... fun: (call ...)) shape (CART-1100). Prior: v201: THE LUA DIALECT DECIDES HOW `global` PARSES (luadialect.lua): tree-sitter-lua reads it as Lua 5.5's
-- keyword; a pre-5.5 root (.luarc.json / .luacheckrc / profile / the default) is parsed from a view with `global`
-- masked to an identifier, text still read from the original bytes. The manifest records the dialect (a changed
-- declaration is a miss) and now also h_lang, which it used to drop. Prior: v200: C/C++ DEFS ARE TORN BY DAMAGED CONTEXT, NOT BY POSITION (CART-1084): a def after a file's first
-- parse error is indexed unless its own subtree has an error, an ancestor is ERROR, or an ancestor is not a structural
-- container (the class-body-parsed-as-function-body shape); a function-like macro only by its own error or an ERROR
-- ancestor. Prior: v199: C AND C++ ARE ONE LINKAGE FAMILY IN THE NAME JOIN (CART-1079): a bare call reaches a free function
-- across the two (a .c definition always; a C++ one only with extern "C" evidence, node.clink, on its definition or a header
-- prototype); methods, namespaced and qualified calls never cross. And a C/C++ `static` or a source-file macro is FILE-LOCAL
-- (node.flocal, confined; CART-1081). Prior: v198: A TYPE-VARIABLE RETURN IS TYPED BY ITS RETURN FLOW (CART-1077): a java method returning its own
-- type variable carries `retflow` (its return expressions as type terms: final-field initializers, `new`, ternaries, declared
-- method returns); the return-type rounds evaluate it to the dispatch targets, and a chain on such a head (`scheme(p).read()`,
-- rt.tv) skips the first-pass name join. Prior: v197: A JAVA FIELD'S DECLARED TYPE TYPES `var.f.m()` (CART-1077): data.fieldtypes gains java rows
-- (class -> field -> declared type), the call is deferred to the return-type rounds, and its name join is skipped unless they
-- cannot settle it (the field_fallback pass). Prior: v196: A JAVA RECEIVER'S DECLARED TYPE IS USED (CART-1077): for/catch/try binders typed, `_X` and fully
-- qualified class receivers are static calls, and a receiver of a non-project class is external (EXT.typed) instead of a
-- repo-wide name match. Prior: v195: A JAVA IMPORT RESOLVES PAST A MAVEN MODULE SEGMENT (CART-0675), above.
               -- v193: A NESTED RETURNED CLOSURE IS A NODE (CART-0926)
               -- v192: A BRACKETED KEY IS STILL A KEY (CART-0927)
               -- v191: A LUA INLINE CLOSURE IS A NODE (CART-0813)
               -- v190: A MACRO ARGUMENT IS A NAMED KEY (CART-0812)
               -- v189: THE UNIQUE-OWNER RUNG (CART-0806)
               -- v188: THE BROWSER SURFACE (CART-0805)
               -- v187: THE RETURN CHAIN REACHES THE PROFILE (CART-0808)
               -- v186: THE ORACLE ANSWERS FOR A PATH, NOT A PAIR (CART-0804)
               -- v185: A SHAPE'S TWO CONFIG SOURCES COMPOSE (CART-0802)
               -- v184: A SET-ONCE LOCAL NAMES ITS DETERMINING CALL (CART-0800)
               -- v183: A BARE SPECIFIER BINDS A PACKAGE (CART-0800)
               -- v182: THE NODE/JS ENVIRONMENT PROFILE (CART-0800)
               -- v181: THE `erlang` MODULE WAS MISSING FROM ITS OWN PROFILE (CART-0793)
               -- v180: ERLANG CALLS HAVE ARGUMENTS, AND A VERB AGAIN (CART-0799)
               -- v179: ARITY BREAKS THE MODULE-ALIAS TIE (CART-0797)
               -- v178: ARITY IS IDENTITY IN ERLANG (CART-0796)
               -- v177: THE OTP PROFILE MINTS (CART-0793)
               -- v176: THE OTP PROFILE (CART-0793)
               -- v175: A -spec IS NOT CODE (CART-0793)
               -- v174: A KEY POSITION DRAWN FROM THE HASH SEED (CART-0788)
               -- v173: A FRONTIER THE PARALLEL MERGE DROPPED (CART-0747)
               -- v172: AN ARGUMENT LIST IS NOT EVIDENCE OF REGISTRATION
               -- (CART-0720), see below.
               -- v171: AN ANNOTATION THE CORPUS ITSELF READS (CART-0722).
               -- v170: A QUERY THAT SILENTLY DROPPED MATCHES (CART-0734), above.
               -- v169: TWO FACTS, ONE FLAG, SPLIT (CART-0703), see above.
               -- v168: A WHOLE RESOLUTION PASS GOES SILENT ON A WARM GRAPH
               -- (CART-0715). v167 persisted the two fields lint needed; this
               -- carries the rest. EIGHT of the thirteen fields RESOLVE_PASSES
               -- reads off `x.data` were never cached, so relink on a warm
               -- graph ran those passes against nothing.
               -- MEASURED cold-clear-relink vs warm-clear-relink (same driver
               -- both sides, so the only variable is the inputs):
               --   zig/src   65,261 -> 55,230 resolved, -10,031 (-15.4%), with
               --             prov `stdlib` 9,982 -> 0 and `field_chain` 49 -> 0
               --   discourse/app/models  11,599 -> 11,403, prov
               --             `ruby_ancestors` 198 -> 0 (and `stdlib` +2, a later
               --             pass picking up what the silent one dropped)
               -- After: BOTH diff to exactly ZERO, per-prov identical.
               -- See M.RESOLVER_INPUTS for the registry, the shapes, why beans
               -- rides the implements row, and why selft_seed is not a gap.
               -- SHAPE ONLY, NO GRAPH DELTA: nodes/edges/calls untouched; this
               -- adds per-file lists and maps to the shard.
               -- v167: THE INHERITANCE FACTS DID NOT SURVIVE THE CACHE
               -- (CART-0674). data.implements / data.extends were treated as
               -- scratch for resolve_interface, which runs BEFORE the save, so
               -- nothing carried them: measured on the java-liveness fixture,
               -- implements 2 cold and 0 warm with the node count identical.
               -- They are now sharded per FILE, keyed by the row's own `file`,
               -- so a changed file re-extracts its own rows and nothing goes
               -- stale across a partial refresh.
               -- ⚠ WHY NO ORACLE CAUGHT IT: the `cache` column diffs the GRAPH,
               -- and the graph was already resolved when it was written. A
               -- vanished INPUT is invisible to an output comparison until
               -- something re-derives from it — which is what lint's new
               -- contract alibi does, and what a relink on a warm graph was
               -- already doing with only the dirty files' rows to work from.
               -- ⚠ SCOPE: these TWO fields survive now. resolve_interface also
               -- takes data.beans, and the other passes take ctorbinds /
               -- smtclasses / stdaliases / ruby_anc / ruby_ctor / selft_seed —
               -- none of which is persisted either, so a warm relink is still
               -- degraded for bean gating and the rest. CART-0715 owns the
               -- general case and the missing oracle; this bump fixes only what
               -- lint's contract alibi reads.
               -- SHAPE ONLY, NO GRAPH DELTA: nodes, edges and calls are
               -- untouched; this adds two per-file lists to the shard. The bump
               -- is for format, so a v166 cache is not read as carrying them.
               -- v166: IN JAVA THE REGISTERING MARKER IS THE COMMON CASE
               -- (CART-0701). java's cbarg_def rested on one structural
               -- premise — an annotation WITH ARGUMENTS hands the method to a
               -- framework — and tree-sitter parses `@Scheduled(fixedRate =
               -- 1000)` as `annotation` but bare `@Test` as
               -- `marker_annotation`, which was never accepted. The premise is
               -- sound and DRAWS THE WRONG SET: @Test, @Bean, @BeforeEach,
               -- @PostConstruct, the JPA @Pre*/@Post* callbacks and the JAX-RS
               -- verbs are all argumentless and all register, so the rule kept
               -- the exception (@Override wraps without registering) and
               -- dropped the rule.
               -- cbarg gates provably_dead (lint.lua:1297) and mints the
               -- `callback-arg` alibi (:1519), so the miss was a FALSE DELETION
               -- LICENCE on code only reflection reaches — and no call-graph
               -- work can ever reach it, because the caller is outside the
               -- source. MEASURED on an 8k-file Spring/JPA monorepo by the
               -- session that found it: 416 of 6,276 `dead-function` findings
               -- (309 @Test, 35 @BeforeEach, 25 @PostConstruct, 15 @BeforeAll,
               -- 10 @Bean), and the fix measured -423 with ZERO findings added.
               -- ⚠ NO SYNTACTIC FACT SEPARATES @Test FROM @Deprecated, so the
               -- premise is a SUPPLIED name list and not a derivation:
               -- @Retention(SOURCE) proves an annotation cannot dispatch at
               -- runtime, which cleanly EXCLUDES @Override, but @Deprecated and
               -- @FunctionalInterface are RUNTIME and register nothing.
               -- Retention is a sound exclusion and never an inclusion.
               -- ⚠ cbarg is ALSO resolution input — treesitter.lua:7075 grants
               -- same-file priority to `not n.cbarg` candidates only — so this
               -- withdraws it from the newly-marked defs. Known conflation
               -- (moveapply.lua:214 already moved one consumer off the flag);
               -- CART-0703 splits it.
               -- v165: A PARAMETERIZED SUPERTYPE IS STILL A SUPERTYPE
               -- (CART-0672). `extends Base` parses `superclass ->
               -- type_identifier`, `extends Base<T>` parses `superclass ->
               -- generic_type -> type_identifier`, and java's super_query /
               -- iface_query named only the first shape. So a GENERIC class had
               -- NO PARENT and a GENERIC interface never entered
               -- data.implements — the input resolve_interface consumes, which
               -- means the shipped Spring bean redirect silently under-covered.
               -- MEASURED on an 8k-file Spring monorepo by the session that
               -- found it: 1,030 of 3,304 `extends` (31%) and 801 of 2,088
               -- `implements` (38%) invisible. Locally on elasticsearch's
               -- server/.../index (1033 files): extends rows 697 -> 867,
               -- implements rows 456 -> 510, and `prov=super` 1153 -> 1325
               -- (+172 resolved, -172 refused) with `base`, `returns` and the
               -- outside bucket UNCHANGED — the whole gain is the super chain
               -- and nothing else moved.
               -- ⚠ IT HID BECAUSE A LOST CHAIN DEGRADES TO NAME MATCHING, which
               -- succeeds while the name is unique; only generic AND ambiguous
               -- together lose an edge, which is a grid cell, not a bestiary
               -- entry.
               -- v164: ODIN ATTRIBUTES HID A FIFTH OF THE STANDARD LIBRARY
               -- (CART-0630). Odin attaches `@(require_results)` /
               -- `@(private="file")` to a declaration and the grammar makes
               -- `attributes` the FIRST NAMED CHILD, so the `.` anchor in the
               -- functions query failed and the proc matched NOTHING — not a def,
               -- not a node, no fn_range, no enclosing function for anything inside.
               -- MEASURED on ~/git/odin/core: 40842 procedure_declaration, 8887
               -- beginning with `attributes` = 21.8% INVISIBLE.
               -- GRAPH DELTA on the odin corpus:
               --   nodes 36223 -> 45217 (+24.8%) · edges 21234 -> 47987 (+126%)
               --   reg 43 -> 11 — the file-level registration artifacts become
               --   proper function refs once the enclosing proc exists
               -- ★ AND IT DISSOLVED CART-0629's WITNESSED FABRICATION:
               -- `os/temp_file.odin -> os/path.odin::dir@394` is GONE, because the
               -- parameter's enclosing proc is now a def and the resolver can see it
               -- is a local. A soundness bug fixed by making a query match.
               -- ⚠ ONE CORPUS MOVES — `odin` is the only one holding .odin files,
               -- enumerated over all 37 roots — and it needs a gate re-save.
               -- v163: THE FACTORIO SHAPE KNOWS ALL SEVEN ENGINE ENTRY POINTS
               -- (CART-0635). The detector asked for `control.lua or data.lua`; the
               -- engine loads seven files by name and a mod ships any subset, so a
               -- root with only `data-updates.lua` never shaped, never activated the
               -- L2 profile, and read as having no data stage. EXTRACTION-BEHAVIOUR
               -- CHANGE for those roots — measured on
               -- ~/work/factorio-mods/space-exploration-postprocess: nodes 212 -> 214,
               -- edges 296 -> 300, EXTERNAL nodes 0 -> 2 (the profile mints stdlib
               -- symbol nodes), so a graph cached before this is stale.
               -- ⚠ NO PINNED GATE CORPUS MOVES — CHECKED, not argued. The delta needs
               -- a root carrying info.json AND a data/settings entry AND neither
               -- control.lua nor data.lua. Enumerated over all 37 corpus roots and
               -- their children: exactly ONE qualifies, factorio's
               -- space-exploration-postprocess (data-final-fixes.lua + settings.lua).
               -- `bnw` and `se` also carry info.json and were the near misses — both
               -- ship control.lua, so both already shaped. `factorio` is advisory and
               -- already on v156 baselines. v100's manifest profile-identity check
               -- invalidates affected roots on read regardless.
               -- v157: A RE-EXPORT BY ASSIGNMENT IS AN EXPORT (CART-0612). Lua's
               -- `functions` query matches an assignment only when the VALUE is a
               -- function_definition, so `M.dir = dir_of` — an export written as an
               -- alias of an existing local — was captured under no key at all. The
               -- bare name `dir` was then workspace-unique somewhere ELSE, and three
               -- `fb.dir(…)` calls resolved confidently into transport.lua.
               -- ★ A KEY, NOT A NODE: spec.alt_keys gives the EXISTING def the extra
               -- exact keys (bare member + `M.member`), so no body-less node is
               -- minted, the node count is unchanged, and the name index gains no new
               -- fabrication candidate. GATED on the receiver being this file's own
               -- module table, read by module_table_name — the same strict predicate
               -- the write side (module_scaffold, CART-0542) uses, so an export is an
               -- export by ONE definition and the two cannot drift.
               -- BLAST RADIUS, measured on self before implementing: 25 alt keys
               -- across 13 files. Extraction output changes (new resolved edges), so
               -- this bump + a gate re-save.
               -- ⚠ THE GUARD COST TWO SUITE FAILURES AND IS PINNED BY A SPEC: never
               -- re-register the def's OWN name. `exports.handler = handler` is the
               -- common spelling and there the member name IS the def name, so the
               -- alt key files one node into `exact` twice — double-counting its
               -- occurrences and making a definition-side member key read as a second
               -- reference, the exact defect CART-0529 removed, reached from the
               -- other end.
               -- v156: JAVASCRIPT ANSWERS THE WRITE QUESTION (CART-0532) — the largest
               -- population of the whole arc, and the one I nearly declared inert. ghost
               -- carries 7804 .js + 942 .ts var nodes and 34577 + 1279 use edges, every
               -- one with no rw / gw / gp / flds. One spec covers js, ts and tsx.
               -- ★★ JUDGED BY THE WRONG CORPUS, ALMOST: jquery has 0 var nodes and
               -- mootools 7, so the small js corpora say "nothing to classify". That is
               -- CART-0538's mistake in reverse — reading a language's population off
               -- whichever corpus is named for it. ghost is the one that answers, and it
               -- is 8790 vars.
               -- FORMS, all parsed: `=` and `+=` are DIFFERENT node types (as in rust,
               -- unlike go/java/c); member_expression nests; subscript_expression writes
               -- the array while the index reads — and js does NOT wrap the index the way
               -- cpp does, so both mentions reach the same arm and the object test is what
               -- separates them; DESTRUCTURING targets (object_pattern / array_pattern /
               -- rest_pattern / pair_pattern) are climbed, and the same node types under a
               -- `variable_declarator` are a BINDING, which is what testing the top rather
               -- than the parent gets right.
               -- DISTRIBUTION: 262 write-only + 335 read+write of 35911 use edges.
               -- LADDER, ghost's 8790 vars: `unclassified 7955 · unobserved 835` becomes
               -- `const 7736 · single-writer 76 · multi-writer 96 · dead 9 ·
               -- unclassified 38 · unobserved 835`. 7917 vars gain a named rung — the
               -- largest movement of the arc.
               -- ★ AND IT BROKE THE FOURTH STALE ASSERTION: writes_spec's honest-absence
               -- test ("no classifier -> rw stays ABSENT, not read") had encoded
               -- JAVASCRIPT as the language without one. Moving it to ruby produced a SKIP
               -- — ruby's three corpora hold ONE var node — which is worse than a failure
               -- because a skip reads like a pass. It now tests the MECHANISM: strip a
               -- classifier from a language that has one and require absence. Coverage can
               -- reach every language without that going stale or vacuous.
               -- v155: THE C FAMILY ANSWERS THE WRITE QUESTION (CART-0532), and it was
               -- the largest population left — 2073 var nodes on the cpp corpus (.h 1181
               -- · .cpp 829 · .c 31) and 686 on cppmodern, all carrying no rw / gw / gp /
               -- flds. One `tsutil.cfamily_is_write` shared by c.lua and cpp.lua, since
               -- the two grammars spell every write form identically — the same reason
               -- chain_eq/optext_is live in tsutil rather than twice.
               -- ★★ AND IT WAS MISSING FROM THE CENSUS BECAUSE OF A WRONG POPULATION IN MY
               -- OWN TICKET: the `zig` corpus's 35 vars and 52 use edges are C++ (that
               -- corpus is the zig COMPILER), and CART-0532 listed them as zig's. zig
               -- itself declares no `vars` query at all, so it has no var nodes and the
               -- write axis there is structurally inert — a correct zig classifier was
               -- built, measured to fire ZERO times, and reverted rather than shipped
               -- (CART-0538).
               -- FORMS, all parsed: field_expression covers `o.f` AND `s->f` (one node
               -- type), qualified_identifier covers `N::q`, pointer_expression covers
               -- `*p`, subscript_expression writes the array while the index reads —
               -- and cpp wraps that index in a `subscript_argument_list`, so an index
               -- mention never even reaches the arm. `=` and `+=` are one node type.
               -- init_declarator (`int x = 7;`) and declaration (`int y;`) BIND, which
               -- keeps set-once reachable; the second is CART-0537's initializer-less
               -- case one language over, and it matters here because HEADERS HOLD MORE
               -- VARS THAN SOURCES on this corpus.
               -- DISTRIBUTION, the check v147 taught: 79 write-only + 89 read+write of
               -- 949 use edges. Ladder, cpp's 2073 vars: `unclassified 193 · unobserved
               -- 1880` becomes `const 86 · single-writer 32 · multi-writer 33 · dead 4 ·
               -- unclassified 38 · unobserved 1880`.
               -- ★ 1880 OF 2073 STAY UNOBSERVED — 90.7%, and that is a different finding
               -- worth its own look: most cpp vars have no use edge at all, which for a
               -- corpus whose headers outnumber its sources is what a per-file analysis
               -- without include resolution should be expected to say. Not touched here.
               -- v154: A JAVA FIELD WITHOUT AN INITIALIZER IS STILL A FIELD
               -- (CART-0537). The `vars` query required `value: (_)`, so a field declared
               -- and assigned elsewhere was invisible as a var. MEASURED FIRST, which is
               -- what the ticket asked: 1130 of 2656 field declarators on libs have no
               -- initializer — 42.5%. Minted now from a second pattern using the
               -- negated-field assertion `!value` (no overlap to dedup), carrying `decl`
               -- — the field a C prototype already uses for "declared, not defined",
               -- reused rather than inventing a synonym.
               -- ★★ THE POPULATION IS NOT RANDOM, which is why this matters more than the
               -- percentage: `private final byte[] idPage;` is assigned in a CONSTRUCTOR,
               -- so the invisible 42.5% was enriched in exactly the cases the write axis
               -- has most to say about. libs' ladder: single-writer 83 -> 987,
               -- multi-writer 45 -> 221, const barely moving (1221 -> 1243), vars
               -- 1547 -> 2640. Every java var-level number quoted before this — the
               -- ladder, the declared-immutable census — was over ~57% of the field
               -- population.
               -- ★ THE CAPTURE IS EXPLICIT, not inferred from a nil value node: three
               -- specs' vars queries capture no @value at all, so deriving
               -- declaration-ness from absence would silently mark their vars too. A
               -- language opts in by writing the pattern.
               -- ★ AND THE WRITE AXIS HAD TO STOP CLAIMING A WRITE THERE. Its
               -- `(definition)` row rested on "a var node's range spans its initializer,
               -- so every var with a node was written where it was born" — true until
               -- now. A `decl` var's row says "declared — assigned elsewhere" and is not
               -- a write site. Dropping the row instead would leave the axis silent about
               -- the declaration entirely.
               -- v153: THE NEAREST SAME-FILE DECLARATION WINS, NOT THE FIRST
               -- (CART-0505). One file can hold several vars of one name — java makes it
               -- idiomatic, a `static final … PARSER` per NESTED CLASS — and taking
               -- `cands[1]` handed every mention in the file to whichever was emitted
               -- first. MEASURED: ObjectParserTests.java's `var:PARSER@811` collected
               -- occurrences from line 817 to 1198 across several classes; it now has
               -- none of them, and the file's seven PARSER fields are seven targets.
               -- ABOVE WINS, THEN BELOW: the declaration preceding the use is what
               -- lexical scoping picks in every language here, and the nearest-BELOW
               -- fallback is for java, whose fields are visible to methods written above
               -- them. Distance, never list order — `cands` order is node-emission order
               -- and nothing promises it.
               -- POPULATIONS: 215 same-file var links in libs, 14113 in wow, 0 in
               -- django-oscar (no same-file homonyms, and no `spec.lexical_scopes` either).
               -- Roster: libs +55/-46 · wow +2916/-1446 · go +40/-40 (pure repointing) ·
               -- python and php identical. refs/nodes unchanged everywhere.
               -- ★ AND THE FIX I FIRST REACHED FOR WAS A NO-GO, measured (CART-0535): java
               -- declares spec.lexical_scopes, so gating the var branch on MF_BOUND looked like a
               -- one-liner — but 6252 of libs' 6626 same-file var links are BOUND (94%),
               -- and 408187 of wow's 419948 (97%), because THE BINDER IS USUALLY THE VAR'S
               -- OWN DECLARATION. "Bound" means a binder is in scope, not that the name is
               -- shadowed, and the interesting question is WHICH binder.
               -- v152: A BRACKET WRITE IS NOT A REBIND (CART-0533). v151 declared the
               -- DOT forms of field capture and left the BRACKET forms hardcoded — lua's
               -- `bracket_index_expression` and php's `subscript_expression`, nothing
               -- else. So `atanTab[i] = StrictMath.atan(x)` against
               -- `private static final double[] atanTab` recorded a WHOLE-VAR write: a
               -- claimed REBIND of a field the java compiler forbids rebinding.
               -- FOUND BY RUNNING THE IMMUTABILITY ORACLE BACKWARDS — a var whose
               -- declaration carries the language's immutability modifier and that the
               -- write axis reports as REBOUND is a bug with no ground truth needed.
               -- libs: 47 such vars. After this: 2.
               -- ★★ TEN LANGUAGES SPELL ONE CONCEPT SIX WAYS, which is what a hardcoded
               -- list cannot survive: the bracket OBJECT is `array` (java), `operand`
               -- (go), `object` (zig, js), `value` (python), `argument` (c, cpp) or a bare
               -- child 0 (lua, php, rust). Now `spec.index_positions`, registered in
               -- contract.lua, SEPARATE from member_positions because the questions
               -- differ: a member name is a NAME (and must never be matched against the
               -- bare-name function index), a bracket key is an EXPRESSION whose mention
               -- is a genuine value read.
               -- libs write edges: field-qualified 4 -> 51, whole-var 199 -> 152.
               -- wow (lua) 8230/5394 — IDENTICAL, the control this time really is one.
               -- ★ THE 2 SURVIVORS ARE A DIFFERENT DEFECT and are filed, not hidden: a
               -- file with SEVERAL same-named declarations collapses them onto one var
               -- node (`static final ObjectParser PARSER` once per nested class, a param
               -- named `vectors` beside a field of that name). Java makes that idiomatic,
               -- so it is systematic rather than incidental — and it is var IDENTITY, not
               -- field capture.
               -- v151: FIELD CAPTURE IS DECLARED, NOT HARDCODED (CART-0530). Which
               -- field a mention accesses was gated on a four-name set — lua's two and
               -- php's two — so EIGHT languages captured nothing. The DOT forms now fold
               -- in from `spec.member_positions`, so a language declaring a member form
               -- gets field capture without anyone remembering this table.
               -- MEASURED, use/ref/reg edges carrying flds:
               --   php     441 (6.5%)  ->   441   UNCHANGED — the control
               --   python    0         ->   909 (29.0%), 1014 distinct field names
               --   go        0         ->  1526 (13.4%), 1580 names
               --   java      0         ->  3442 (22.8%), 3459 names   (libs)
               --   rust      0         ->   206 (7.3%),   210 names
               --   ruby · zig · js · haskell   0 -> 0
               -- ★ THAT LAST ROW IS THE ORDERING WORKING, not a miss: the attachment site
               -- is inside `if wmode then`, so the gate is INERT without a write
               -- classifier. Those four have no `is_write` yet (CART-0532), which is why
               -- widening the gate alone was measured to produce zero before v147.
               -- python is the sharpest case: it already had 909 flds ENTRIES and ZERO
               -- named fields — every one the '' whole-var key — because the gate did not
               -- know `attribute`. Now 1014 names.
               -- ★★ AND THIS DOES NOT YET FIX THE MISLABEL IT WAS PROMOTED FOR. CART-0533
               -- measured 49 libs / 154 server vars declared `final` that the write axis
               -- reports as WRITTEN, because `negativeBuckets.cachedCountsSum = null`
               -- writes THROUGH a final binding. The field facts now say exactly that —
               -- `flds: cachedCountsSum=6(rw2) numBuckets=1(rw1)`, no whole-var write —
               -- but atlas.classify reads the EDGE-level `rw`, which is the union over
               -- occurrences, so the label is still multi-writer. The distinction is in
               -- the data and the consumer does not read it. Filed.
               -- ★★ AND LUA IS NOT THE PURE CONTROL I EXPECTED — 4368 wow edges changed,
               -- all `f<N> => f<N+1>`. Deriving from member_positions ADDED
               -- `method_index_expression`, which the old hardcoded set did not have, so
               -- `f:SetScript(...)` now registers as an access to member `SetScript`
               -- where before it registered nothing. Verified at source
               -- (!!!Zoom!!!/mod.lua's `f:RegisterEvent` / `f:SetScript`, ACP's
               -- `CLR:Colorize`). KEPT, because it is correct on the field's own
               -- definition — "which member of this var was touched" — and because lua's
               -- `escape_nonvalue` ALREADY classifies method_index_expression's child 1
               -- as the key position, so the two expressions of the rule now agree
               -- instead of disagreeing. Effects is unaffected: a method call is a READ
               -- (rw1) and the write summary only keys on rw>=2. But it was not an
               -- intended part of this change, and the write classification itself DID
               -- hold — wow's field-qualified/whole-var write split is 8230/5394 before
               -- and after.
               -- The BRACKET forms stay hardcoded here: their key is an EXPRESSION rather
               -- than a member name, which is why member_positions excludes them, and
               -- generalising them needs a declaration of its own.
               -- v150: RUST ANSWERS THE WRITE QUESTION (CART-0532). Declared as a
               -- PAIR, as the suite now requires. rust spells `=` and `+=` as DIFFERENT
               -- node types (assignment_expression / compound_assignment_expr), unlike
               -- go and java which use one; field_expression NESTS, so `s.inner.deep = v`
               -- rides two levels; an index READS while its array writes; and
               -- let_declaration BINDS even with its own `mutable_specifier` child.
               -- ★★ ZERO WRITES, AND FOR ONCE THAT IS PROVABLY HONEST. 206 use edges, all
               -- reads, ladder `const 51 · unobserved 4` from `unclassified 51`. An
               -- all-const ladder is the exact signature of v147's classifier-that-never-
               -- fired, so it was not taken on trust: ripgrep contains ZERO `static mut`
               -- against 94 static/const items, and in rust a `const` or non-`mut`
               -- `static` CANNOT be assigned — it is a compile error. So the absence of
               -- writes is the language's guarantee showing through, not a detector
               -- failing, and `const` here is the right label rather than a vacuous one.
               -- ★ WHICH MAKES RUST THE ONE LANGUAGE WHERE THIS RUNG IS CITED RATHER THAN
               -- INFERRED — a declared immutability the compiler already checked, i.e. the
               -- citation channel [[cartograph-witness-and-promise]] wants and
               -- [[cartograph-type-erasure-oracle]] calls a free answer key. Filed
               -- separately; not claimed by this version, which still derives `const` from
               -- "no write edges" like everywhere else.
               -- zig is NOT in this version on purpose: its grammar parses `x = 2;`,
               -- `s.f = 4;` and `const y = 4;` as the SAME node type
               -- (variable_declaration), so declaration-vs-assignment is decided only by
               -- the presence of a leading anonymous `var`/`const` token. That needs its
               -- own verification pass, and v139 already records this node type biting
               -- once before.
               -- v149: JAVA ANSWERS THE WRITE QUESTION (CART-0532), the largest
               -- population left — 3467 use edges on `libs` alone, 5x that on `server`.
               -- Declared as a PAIR (is_write + write_gate), which v148's fence now
               -- requires: field_access and array_access ride the write chain (`this.f`,
               -- `o.f`, `K.g` — both halves, as in lua and go), an array INDEX reads,
               -- update_expression covers `g++` and `--g`, and `variable_declarator`
               -- BINDS — for a local AND for a field declaration — which is what keeps
               -- `set-once` reachable.
               -- LADDER, libs' 1547 vars: `unclassified 1377 · unobserved 170` becomes
               -- `const 1221 · single-writer 83 · multi-writer 45 · dead 3 ·
               -- unclassified 25 · unobserved 170`. 1352 vars gain a named rung.
               -- ★ AND THE DISTRIBUTION IS THE CHECK v147 TAUGHT: 104 write-only + 99
               -- read+write edges of 3467. A classifier that never fires produces an
               -- all-const ladder, which is exactly how v147's half-declaration looked —
               -- so a realistic spread of writers is the evidence the pass RAN, and a
               -- suspiciously clean one is evidence it did not.
               -- v148: v147 SHIPPED `const` OVER A WRITE PASS THAT NEVER RAN, and go
               -- joins (CART-0532). `is_write` is the CLASSIFIER; `spec.write_gate` is the
               -- parent-type PREFILTER that decides whether it is ever called —
               -- collect_mentions computes `wgate and wgate[nt] and is_write(c, n)`. v147
               -- declared python's classifier and NOT its gate, so the classifier was never
               -- invoked.
               -- ★★ AND THAT IS WORSE THAN INERT, because `wmode` is `spec.is_write ~= nil`:
               -- the write axis switched ON, every mention classified as a READ, and
               -- atlas.classify minted `const` — "never assigned again" — over a write
               -- detection that had not executed. MEASURED on django-oscar: 22 of the 575
               -- vars v147 called const have real writers (18 single-writer, 4
               -- multi-writer). Exactly the fabrication CART-0478 exists to prevent, and I
               -- shipped it one version after quoting that lesson.
               -- CORRECTED LADDERS (657 python / 879 go vars):
               --   python  const 553 · single-writer 18 · multi-writer 4 · unclassified 2
               --           · unobserved 80        (v147 claimed const 575)
               --   go      const 693 · single-writer 15 · multi-writer 9 · unclassified 17
               --           · unobserved 145
               -- go's write edges: 32 write-only + 13 read+write, from zero.
               -- ★ THE FENCE THAT WOULD HAVE CAUGHT IT, now in tests/pywrite_spec and
               -- verified to discriminate (remove write_gate -> 2 failures): a spec must
               -- declare `is_write` and `write_gate` TOGETHER OR NOT AT ALL, and the gate
               -- must cover every immediate-parent type the classifier answers TRUE for.
               -- spec/contract.lua registers the two fields independently and cannot say
               -- they are a PAIR — the same "registered is not correct" gap CART-0530's
               -- fourth form names.
               -- v147: PYTHON ANSWERS THE WRITE QUESTION (CART-0532). The write axis
               -- is ONE gate in the reduce — `if wmode then`, i.e. `spec.is_write ~= nil`
               -- — and FOUR facts hang off it together: e.rw (read/write/both), e.gw
               -- (guard class), e.gp (the param predicate) and e.flds (per-field facts).
               -- Until this, TWO of fifteen languages declared it. Measured over use
               -- edges: php 441/441, lua (wow) 84456/84456, and python 913, go 1555, java
               -- 3467, rust 206, zig 52 all carrying NOTHING on any of the four.
               -- ★ IT HID BECAUSE ABSENCE DEGRADES GRACEFULLY HERE — the one axis where
               -- it does. atlas.classify reads a missing `rw` as `unclassified`, never as
               -- "never written" (CART-0478), so no var was ever wrongly called const. The
               -- cost was precision: effects.lua keys a write summary on `var\31field`
               -- when flds exist and `var\31` when they do not, so two functions touching
               -- DIFFERENT fields of one object read as conflicting — and that summary is
               -- what reorder / untangle / optimize consult.
               -- ★★ THE LADDER MOVED, which is the metric that matters rather than an edge
               -- count: django-oscar's 657 vars go from `unclassified 577 · unobserved 80`
               -- to `const 575 · unclassified 2 · unobserved 80`. 575 vars — 87.5% of every
               -- var the browser can open in python — move from "I cannot classify this" to
               -- a named rung. `unobserved` correctly does NOT move: 80 vars have no edges
               -- at all, which is a different fact and stays one.
               -- EVERY FORM PARSED BEFORE IT WAS WRITTEN DOWN, and two would have been
               -- wrong from memory: python spells destructuring targets with WRAPPER nodes
               -- (`pattern_list` for `a, b = f()`, `list_splat_pattern` for `*rest`) that a
               -- classifier reading only the immediate parent misses, and `subscript`
               -- appears on BOTH sides — `t[k] = 5` writes t while k reads, and `z = t[k]`
               -- reads all three. tests/pywrite_spec pins all 27 mentions of 13 forms.
               -- ★ FIELD NAMES ARE STILL ABSENT for python (909 flds entries, 0 named):
               -- naming them needs the field-capture gate to know python's `attribute` /
               -- `subscript`, which is CART-0530 — correctly BLOCKED behind this, because
               -- widening that gate was inert while wmode did not exist. Measured, not
               -- assumed: widening it alone produced zero.
               -- go (1555 edges) and java (3467) are the next increments, one language per
               -- VERSION so the roster delta stays attributable.
               -- v146: A DEFINITION-SIDE MEMBER KEY IS NOT A REFERENCE (CART-0529).
               -- The fn-ref branch matches a bare mention against L.fn_unique, a
               -- CORPUS-WIDE index of BARE names. It never asked whether the mention is
               -- reached through a RECEIVER — so `exports.foo = foo` recorded the KEY and
               -- the reference as two occurrences of one edge, and `mog.filt.scroll =
               -- CreateFrame(…)` recorded an occurrence of a reference to an unrelated
               -- vendored library's local `scroll`.
               -- Declared as `spec.member_positions` (parent type -> the child holding a
               -- MEMBER NAME), registered in spec/contract.lua, OPTIONAL because a
               -- language may have no member form (bash/haskell/scheme) or spell it as a
               -- call node it already declares (ruby's `call`). Shipped out of band like
               -- buf.fld, not as a mention flag: the flag byte is FULL, and MF_GW's
               -- free-when-not-WRITE bits are no help precisely because the case that
               -- matters IS a write.
               -- ★★ THE WRITE-POSITION HALF ONLY, AND THE MEASUREMENT IS WHY. Vetoing
               -- EVERY member name dropped 283 reg edges on wow_addons — and opening the
               -- source showed them to be mostly GENUINE: `Prat:SetModuleDefaults(module,
               -- …)` against `function SetModuleDefaults(self, …)`, and
               -- `core.add_junk_to_tooltip(…)` in a file whose target literally assigns
               -- `core.add_junk_to_tooltip = add_junk_to_tooltip`. A blanket veto trades a
               -- handful of fabrications for hundreds of real edges, which is the wrong
               -- direction. A member name being ASSIGNED TO is different IN KIND: it is a
               -- definition-side key and cannot be a reference to the function whose name
               -- it borrows. That subset removes ZERO edges.
               -- MEASURED: wow reg occurrences 2988 -> 2906 (-82, 0 edges lost, 2045 ->
               -- 2045 pairs), ref occurrences 115040 -> 114985. php 4 · self 368 member-key
               -- writes that would have minted. Six languages are structurally unaffected
               -- (rust/go/odin/ruby/zig/java set `id_fn_refs = false`, so the branch never
               -- runs for them at all).
               -- ★ AND IT IS UNFENCEABLE BY THE ROSTER: snapshot.slim carries no
               -- occurrence counts, so every gate reads "identical" through this change —
               -- the same blindness that hid v145's double-counting until a hand-written
               -- probe found it. Filed, with slim's own comment as the argument:
               -- "a field no gate can see is a field whose regression is invisible".
               -- v145: CALL POSITION IS A PER-LANGUAGE FACT, AND SIX LANGUAGES WERE
               -- MISSING FROM THE LIST (CART-0499). Whether an identifier sits in call
               -- position was decided by ONE inline or-chain of four grammar node-type
               -- names, plus `nt == 'list'` for a sexp head. A language whose call
               -- spelling was absent never marked a call-position identifier as callee,
               -- so a call to a corpus-unique function fell through to the fn-REFERENCE
               -- branch: it minted a `reg` edge ("this function is kept alive by
               -- top-level DATA"), which is a different fact, AND a second `ref` edge
               -- beside the one resolution already had.
               -- Now declared per spec (`call_positions`: parent type -> the child
               -- holding the callee, a field name or a named-child index), registered in
               -- spec/contract.lua so specaudit can see it. EVERY ENTRY PROBED against
               -- the real grammar rather than transcribed — which caught that bash's
               -- callee is `command_name`'s child 0, not `command`'s `name` field (that
               -- field holds the command_name NODE), so the obvious entry would have
               -- matched nothing.
               -- MISSING: php (3 forms), java, bash, rust macros. AND TWO THE TICKET DID
               -- NOT KNOW: ruby and haskell were IN the old list, but the test only tried
               -- the `function` and `name` fields — ruby names it `method` and haskell's
               -- is an unnamed child 0 — so their callees were never marked either.
               -- ★★ MEASURED ON FULL mantisbt (513 php files; the php GATE corpus is
               -- core/ only and holds 25 of the 2681 occurrences, so it could never have
               -- fenced this — CART-0506): reg edges 751 -> 27, occurrences 2681 -> 99,
               -- and 96.6% of the removed ones were in call position. INVARIANT CHECKED,
               -- not predicted: of 724 removed (file -> target) pairs, ZERO orphans —
               -- every one keeps a surviving edge from the same file, because
               -- own_module_calls (v107) already records a resolved module-level call
               -- from its enclosing REGION. That is the entanglement the ticket was
               -- filed with, and it was already built. The 22 surviving reg edges keep
               -- all 99 occurrences: genuine registrations, untouched.
               -- ★★ AND EVERY AFFECTED CALL SITE WAS COUNTED TWICE. ref occurrences on
               -- mantisbt 35793 -> 25216, and the shrinking pairs halve EXACTLY:
               -- filter_form_api -> lang_get 360 -> 180, bug_api -> db_param 212 -> 106,
               -- email_api -> log_event 146 -> 73 — against 180 / 106 / 73 call sites in
               -- the source. The fn-ref branch and resolution were both recording it.
               -- ★★ THE `list` RULE WAS LEAKING ACROSS LANGUAGES. `nt == 'list'` meant a
               -- SEXP HEAD, and haskell's LIST LITERAL is the same node-type name — so
               -- the first element of every haskell list was marked a callee and its
               -- reference silently dropped (`chars = [backspace,tab,…]` lost only
               -- `backspace`; `mkDataType "…" [conMkFixed]` lost `conMkFixed`). +7 ref
               -- edges on the haskell corpus are that fix. Same hazard CART-0466 names
               -- for the descent tables: one node-type name, two grammar shapes, and a
               -- global table cannot say which.
               -- v144: CART-0510 — AN IMPORT EDGE NOW SAYS WHAT KIND OF IMPORT IT IS.
               -- php's import_query captured require_once / require / include_once /
               -- include into ONE `@path`, so all four produced an IDENTICAL edge and the
               -- graph could not tell a library included once from one included k times.
               -- Consequence, and it is a soundness one: a `set-once` or `const` claim about
               -- a var inside a multiply-included file is UNSOUND — it is assigned once PER
               -- INCLUSION. That is the state atlas wrong for a THIRD distinct reason
               -- (CART-0478 empty evidence · CART-0479 missing attribution · this).
               -- New spec key `import_kinds`, keyed on the import expression's NODE TYPE,
               -- found by a BOUNDED ancestor walk (js's @path sits two levels under its
               -- call_expression, which is why one level is not enough). Three tri-state
               -- fields: `once` (does a second execution re-run it), `soft` (is failure
               -- non-fatal, i.e. is the include CONDITIONAL — what caps a stitch closure),
               -- `site` ('fn' when the include is inside a function body, where php binds
               -- the target's file-scope vars as that function's LOCALS).
               -- ★ DECLARED FOR php AND bash ONLY, and the omission is the design: `once =
               -- true` on a go/rust/js edge would be a claim about the RUNTIME rather than
               -- about the site — a promise fact minted from a blanket assertion, which is
               -- the guarantee slot the stdlib profile was refused. nil means NOT ASKED.
               -- Fields on existing edges, zero new edges: every `expected` count holds.
               -- (previous) v143: CART-0479 — A FILE-SCOPE MENTION NOW HAS AN OWNER.
               -- reduce_mentions hung every var use edge on the enclosing function, and
               -- `fn_at` is nil at file scope, so the mention was DROPPED — while the
               -- fn-ref branch twenty lines above had always fallen back to the FILE node
               -- for the same reason. Three gates had to open, not one: two in extract that
               -- read "this file has functions" as a proxy for "a mention could have an
               -- owner" (so a php config file was never even scanned), and the early return
               -- in reduce_mentions itself. mantis: use edges 1474 -> 3382, and vars whose
               -- state-atlas label rested on NO EDGE AT ALL 2131 -> 605 of 2537.
               -- ★ ADDITIVE-ONLY, CHECKED: ref/reg/import counts and every occurrence
               -- total are byte-identical; the whole delta is 1908 use edges whose `from`
               -- is a module. That is only true because the FN-REF half kept the old gate
               -- (CART-0501) — opening it too took reg 751 -> 4047, and 97% of mantis reg
               -- occurrences are in CALL position, not registration position (CART-0499:
               -- `iscall` is a hardcoded four-name list that php and java are not in).
               -- ★ AND THE SKIP HAD TO WIDEN, or the fix would fabricate: a mention on ANY
               -- same-file homonym's def line is now skipped, because `local x = 1` /
               -- `local x = 2` mints two nodes, both mentions resolve to the FIRST, and the
               -- second def line would have claimed a lua SHADOW was a re-assignment.
               -- Under-reports php rival re-assignments until CART-0500 gives the specs a
               -- declaration-vs-assignment axis.
               -- (previous) v142: TWO PARALLEL FIXES AGAIN, ONE BUMP — same protocol, same reason.
               -- (a) CART-0438: C AND C++ FUNCTIONS HAD NO PARAMETERS AT ALL, always.
               -- `params_field = 'parameters'` names a field a `function_definition` does not
               -- have — the list hangs on the `function_declarator` one level down. Declared
               -- `params_of` for both (descending to the INNERMOST declarator, since a
               -- constrained ctor nests a misparsed outer one), and made `fn_params` honour
               -- the hook it had been ignoring. ★ A HOOK HONOURED BY ONE OF ITS TWO READERS
               -- IS WORSE THAN NO HOOK: flow's `param_names` consulted `params_of`, this one
               -- did not, so odin declared it, got parameters in its FLOW and none on its
               -- NODES, silently, for as long as the hook has existed.
               -- (b) CART-0439: A MACRO BETWEEN `class` AND ITS NAME DISSOLVED THE CLASS.
               -- `class V8_EXPORT_PRIVATE Foo : public Base {…}` parsed as a
               -- `function_definition` — macro as the class name, real name in an ERROR, base
               -- class as the declarator, class body as a FUNCTION BODY. New `src_repair`
               -- spec slot blanks the macro WITH SPACES and re-parses to a fixpoint, so the
               -- repair is LENGTH-PRESERVING and every byte range still addresses the raw
               -- file; the repaired tree IS the control tree, so no query changed.
               -- v8: 866 wreck sites -> 65, nodes -12151, refs -7623.
               -- ★★ AND BOTH CALIBRATED cpp CORPORA ARE ZERO-DIFF — neither uses an export
               -- macro — so this was invisible to every gate that watches C++.
               -- v141: TWO PARALLEL FIXES, ONE BUMP — the version is a SHARED COUNTER, so
               -- it is the one thing two workers must not each decide. Both change what the
               -- extractor emits, so both need the same invalidation and neither owns it.
               -- (a) CART-0404, the C/C++ half of "the declaration row READS what it
               -- declares". TWO defects, both C++-only shapes a set written against C could
               -- not have: a REFERENCE declarator (`Config &c = x;`) and a declaration
               -- MODIFIER with no initialiser (`static String str;`, now via the declared
               -- `spec.binding_modifiers` key rather than a base table).
               --   cpp binder:declaration 110 -> 1 · cppmodern 106 -> 0 · v8 3859 -> 462
               --   DISTINCT rows (30547 -> 11289 instances); `both:declaration` 156 -> 0.
               -- ★ v8's `missing:declaration` rose by EXACTLY 156 — the same rows, moved
               -- from `both` to `missing`: two-sided became one-sided, flat in count and
               -- better in kind. Reading the rise without the fall would call it a loss.
               -- ★ AND ADDING `reference_declarator` TO THE SET DID NOTHING: the unwrap
               -- walks by FIELD and that node has no `declarator` field, unlike pointer and
               -- array. SET MEMBERSHIP IS NOT ACCESS, and the null result — a total holding
               -- still after a change that should move it — is the only thing that said so.
               -- (b) CART-0435, C++20 constrained-template constructors. A macro in the type
               -- slot makes the grammar mis-split `requires(…) : Base` and nest a SECOND
               -- `function_declarator`, so `declarator: (_) @name` captured the whole
               -- signature: `Handle::Handle(Handle<S>handle)requires(…):HandleBase`. The
               -- name descends nested function_declarators before anything else looks at it.
               -- 14 -> 0 in the three v8 headers; 7kaa and colobot node dumps diff 0 lines.
               -- v140: A MISPARSED `qualified_identifier` FABRICATED A SYMBOL (CART-0434).
               -- C++ spells qualification with `::`, always — so a `qualified_identifier`
               -- whose text has none is the parser recovering, and its two identifiers are
               -- NOT a namespace and a name. An extern-C macro eats the type slot
               -- (`ZIG_EXTERN_C LLVMTargetMachineRef ZigLLVMCreateTargetMachine(…)`), the
               -- next two identifiers read as `ns name`, and squeezing the whitespace out
               -- named the node `LLVMTargetMachineRefZigLLVMCreateTargetMachine` — a symbol
               -- that exists nowhere, presenting the RETURN TYPE as a namespace. Every
               -- caller of the real function resolved to nothing.
               -- ★ Only `struct` could see it: the node/edge/ref TOTALS are identical, so a
               -- RENAMED node is invisible to every count column. It is the one oracle in
               -- the matrix that compares IDENTITY rather than COUNT, and this had been
               -- sitting red in a HEAVY row outside `--quick`.
               -- ★ Cannot fire on real C++ by construction (the guard is `::`). MEASURED
               -- over ~1000 C/C++ files: zig 1, cpp 2 (`WIND_PERIOD jb`, a macro-as-type in
               -- 7kaa), cppmodern 0. Small, and every one a symbol that does not exist.
               -- v139: A ZIG DECLARATION'S INITIALISER WAS RECORDED AS A SECOND BINDER
               -- (CART-0431). flow's `k = 4` says EVERY direct `identifier` child of a
               -- `variable_declaration` is def-position — exactly right for lua, which
               -- reaches that branch only for a declaration with NO operator (`local x = 1`
               -- hangs an `assignment_statement` that re-dispatches as ASSIGN), and wrong
               -- for zig, which is FLAT: name, type and value all sit at depth 1. So
               -- `var i: usize = index;` stored `def={i,index} use={}` and A PARAMETER WAS
               -- KILLED AT THAT LINE — its incoming definition dead, the read of it never
               -- counted. Reaching-definitions, liveness and everything layered on them were
               -- wrong for zig, silently, in the stored rows.
               -- ★ THE SELF-GATE WAS SILENT BY CONSTRUCTION HERE TOO, one release after
               -- v138 said it: the expression IR's `?` fallback read both names, so the two
               -- implementations AGREED on these rows. Fixing the IR (CART-0404, 4989e55) is
               -- what exposed du. Both sides now split a flat declaration on the same
               -- ASSIGN_OP token — the same question of the same node, not two tables kept
               -- in step. zig Air.zig 51 -> 1 disagreements.
               -- ★ CONTAINMENT, PROBED ACROSS 15 GRAMMARS: only zig reaches `k = 4` WITH an
               -- operator. lua reaches it with none (both its forms), and the other thirteen
               -- never reach it at all — so no other language's stored rows can move.
               -- No graph movement: nodes/edges/calls identical, only flow def/use sets.
               -- v138: A SHORTHAND PROPERTY IN AN OBJECT LITERAL IS A READ (CART-0418).
               -- `{a}` desugars to `{a: a}` and reads `a`; neither du nor the expression IR
               -- recorded it, because the binder in a PATTERN
               -- (`shorthand_property_identifier_pattern`) and the reference in a LITERAL
               -- (`shorthand_property_identifier`) are ONE LETTER APART in the grammar and
               -- only the first was ever declared. 5047 js + 509 ts occurrences on ghost;
               -- jquery and mootools hold ZERO, which is the containment proof.
               -- ★ THE SELF-GATE WAS SILENT BY CONSTRUCTION — both implementations missed
               -- it, so `expr.gate` reported 0 on a fixture built to expose it. A
               -- two-implementation oracle only finds the bugs the two do not SHARE, and
               -- agreement is not correctness. Fixing both sides took the ghost census
               -- 2214 -> 1772 (binder:expression_statement -436, both: -47, missing: +45).
               -- No graph movement: nodes/edges/calls identical, only flow `use` sets.
               -- v137: A DESTRUCTURING PATTERN BINDS NAMES, AND EVERY ONE WAS LOST
               -- (CART-0358). `const {k: ren} = src` stored `def=[] use=[ren,src]` — the
               -- bound name was not merely missing, it was counted as a READ OF THE
               -- STATEMENT THAT DEFINES IT, so a module's own imports read as live-in and
               -- every destructured binding was external-surface material. TWO wrong
               -- behaviours by spelling, which is why no single symptom could census the
               -- population: the SHORTHAND form vanished silently (its binder is a
               -- `shorthand_property_identifier_pattern`, in nobody's ids set) while
               -- renames, arrays, rest and imports LEAKED AS USES.
               -- Fixed with a declared per-language `binder_fields` — FIELD-precise,
               -- because two children of a pattern genuinely read (a default's `right`,
               -- a computed key) and a blanket rule fabricates a def for each while losing
               -- a real read. It keys on the PATTERN nodes rather than the declarator, so
               -- all three sites that hand def-position to a pattern are covered by
               -- construction: a declarator, an ASSIGNMENT (`[a, b] = [b, a]`), and a js
               -- `catch ({message})` — which reaches it with def-position FALSE, and binds
               -- anyway. Destructured PARAMS came along for the same reason.
               -- MEASURED on ghost before the fix: 2732 patterns binding 4413 names, of
               -- which 1466 sites / 2094 names are destructured `require()` imports — the
               -- population the const-index census read as ZERO. jquery and mootools hold
               -- ZERO patterns, which is the containment proof: a pre-ES6 tree must not move.
               -- v136: CONDITIONAL COMPILATION IS CONTROL FLOW (CART-0380). `#if` /
               -- `#ifdef` / `#elif` / `#else` contain STATEMENTS and flow classified none of
               -- them, so the bodies were attributed to the enclosing function AS IF
               -- UNCONDITIONAL — an `#if A / #else` pair read as both bodies running in
               -- sequence — and the directive's own row harvested every name in the branch.
               -- 156 folded containers in 200 of 7kaa's files (ctrlcensus --folded); 383
               -- distinct rows of the expression census, spread across FOUR classes so none
               -- of them ranked. Now opened like any other conditional: a head row carrying
               -- ONLY the condition (a new HEADFIELD rule — the mirror of BODYFIELD, for
               -- forms whose statements hang directly under the directive), the body
               -- regioned, `#elif`/`#else` as chain links. THE `#if` EVALUATOR IS STILL
               -- BANKED: deciding which branch is LIVE would narrow this, not replace it.
               -- v135: AN UNBRACED CONTROL BODY LEAKED INTO ITS HEAD ROW (CART-0414).
               -- Every body test was a TYPE test, so `if (c) x = 1;` — whose body is a bare
               -- `expression_statement` in the `consequence` position — was not recognised
               -- as a body at all, and the head row walked into it. BOTH sides then folded
               -- the body's name onto the head, in DIFFERENT categories: du as a DEF (a
               -- control head that assigns something) and the IR as a READ. That category
               -- disagreement is the only reason the gate caught it — dfparity compares df
               -- against flow and both are built from this same walk, so the leak itself
               -- was ungated. 985 instances / 947 distinct rows on 7kaa, the largest class
               -- in the census once CART-0402 stopped masking it. Fixed by asking the
               -- GRAMMAR for the body FIELD (flow.body_children, called by BOTH sides) —
               -- the CART-0397 elsif fix one construct over. A body is a ROLE;
               -- `compound_statement` is one spelling of it.
               -- v134: A C++ HEADER NAMED `.h` WAS PARSED AS C (CART-0410). spec/c.lua
               -- claims `.h` and cpp claims only .hpp/.hh/.hxx, so every C++ project using
               -- the ordinary convention had ALL its headers parsed with the C grammar —
               -- where `class Foo { … }` is not an error but reads as type + declarator
               -- plus a compound_statement, i.e. the whole class becomes ONE
               -- function_definition that every method prototype resolves to. ~3700
               -- fabricated `function` nodes on 7kaa alone. Now a REPO-SHAPE decision
               -- (`data.h_lang`): a tree holding any C++ source names its headers C++.
               -- Unconditional .h→cpp was MEASURED and rejected — it costs real
               -- declarations on real C headers (openfirmware 2196→2050 def nodes).
               -- v133: a blanked control head kept its `rmw` (CART-0405). flow zeroes a
               -- TRY head's and a POST loop's def/use because a container is not a
               -- computation — and a row's read census is `use ∪ rmw`, so the READ half of a
               -- read-modify-write survived the blanking. Found by the ruby grid.
               -- v132: A JAVA LAMBDA IS A FUNCTION AND NOW HAS A NODE (CART-0406). flow
               -- stops at `lambda_expression` on the promise that a node is MINTED to hold
               -- the rows; an anonymous class kept it, a lambda did not, so every lambda
               -- body had NO ROWS IN NO NODE. 1670 lambdas on elasticsearch/libs. Named
               -- js's way: the declarator's name, or `<callee>#cb` in argument position.
               -- v131: RUBY'S ATTACHED BLOCKS — `do…end` / `{…}` — open at all now, the
               -- form 18-20% of ruby statements sit inside (CART-0363 part B). A whole block
               -- was ONE row and its parameter was a free USE. Carries a second extraction
               -- change: the expression IR held a SIXTH copy of the body/clause sets, so a
               -- ruby control head's expr harvested its whole BODY while the row's own
               -- def/use correctly stopped at the boundary.
               -- v130: du's stop_body read the BASE body/clause tables, so a ruby control
               -- HEAD harvested its entire subtree's def/use (CART-0363).
               -- v129: JS/TS SWITCH BODIES WERE 100% OPAQUE — `switch_body` was one plain
               -- row and every arm folded into it (CART-0390).
               -- v128: a ruby `case` subject and a `when` PATTERN are not statements that
               -- EXECUTE (CART-0387). v127: RUBY begin/rescue/ensure was 100% OPAQUE too — one row, body and
               -- handler with no rows at all — and `rescue E => e` now BINDS e (CART-0386).
               -- v126: cpp range-for, JAVA'S WHOLE SWITCH (100% OPAQUE), + A COLLECTION
               -- LOOP'S VARIABLE IS A DEF (it was a free USE in java, cpp AND shipped js)
               -- (CART-0363). flow's CTRL/PRELOOP sets are `*_statement`-shaped — one
               -- language's SPELLING — and a control node absent from them is emitted as a
               -- PLAIN ROW, so du harvests its whole subtree and THE BODY GETS NO ROWS AT
               -- ALL. Not a precision loss: no CFG, no per-statement def/use, nothing for
               -- df / reaching / liveness / LICM / CSE / untangle / extract / the clone
               -- tiers to read. MEASURED before: ghost 594 for-of/for-in sites folded,
               -- jquery 91; ruby opened ZERO control structures (2219 opaque on
               -- rails/activerecord alone).
               -- ★ THREADED FROM THE SPEC, NOT GROWN AS A UNION — the v120 precedent below,
               -- in this same list: a hardcoded cross-language union is how the set came to
               -- hold one language's spelling in the first place. New spec keys `ctrl` and
               -- `preloop`, registered in the CLOSED contract (which caught them missing).
               -- THIS BUMP COVERS js/ts/tsx `for_in_statement` AND RUBY. Ruby needed all
               -- FOUR node classes, which is the finding: its control is `if`/`while`/`case`
               -- (no `_statement` anywhere), its REGIONS are `then`/`do` rather than `block`,
               -- and its sub-regions are `elsif`/`else`/`when`. Adding only `ctrl` opens the
               -- loop and then folds its whole body into one row, because the container is
               -- not recognised as a region — measurably no better than before.
               -- `clause` is a MAP not a set (`{elsif='elseif', when='case'}`) because
               -- clause() dispatches on WHICH kind of sub-region a node is; a bare set would
               -- have needed two more spec keys to say the same thing.
               --   rails/activerecord/lib   opened 0 -> 2624, opaque 2219 -> 2   (100% -> 0%)
               --   rails/actionpack/lib     opened 3 ->  910, opaque  729 -> 3
               -- The modifier forms were the dominant remainder, not a corner: 738 `x if c`
               -- and 311 `x unless c` on activerecord against 1575 the block forms opened.
               -- STILL OUT: `while_modifier`/`until_modifier` (2 and 1 sites; `begin…end
               -- while` is POST-condition and that decision is not made here), cpp
               -- `for_range_loop`, java `enhanced_for_statement`, and ruby `each do` blocks
               -- (call-attached, execution count unknown — a different mechanism, part B).
               -- ★ AND A HEADER PART IS NOT A BODY STATEMENT: a for-of's `left`/`right` are
               -- fielded children that the body fallback would emit as rows appearing to run
               -- each iteration. Scoped to the spec-added types, so no lua/php/python row
               -- moves — verified byte-identical on this tree (exact 76/252, unchanged),
               -- while jquery moves 231/236 -> 233/238 and its blocks 156 -> 162, which is
               -- the point: a JS function's rows are now its statements.
               -- NO GATE RE-SAVE: tools/snapshot.lua projects nodes/edges/calls, and this
               -- repartitions rows WITHIN a function — no node or edge moves.
               -- v124: A THREE-PART `for`'s INIT CLAUSE IS NOT A BODY STATEMENT
               -- (CART-0359). `for (let i = 0; i < n; i++)` emitted its header
               -- initializer as a child of the loop, so it became the FIRST ROW OF THE
               -- BODY — and every consumer asking "what runs each iteration" then got the
               -- wrong answer on js/ts/cpp/java/php. LICM asked whether its value is the
               -- same every iteration (it is — it runs once) and offered hoisting a JS
               -- `let` out of the header, which breaks per-iteration binding: a closure
               -- made in the body then sees the final value ([0,1,2] -> [3,3,3], measured
               -- in node). Offered CERTIFIED and UNHEDGED, the worst presentation.
               -- The init is now an ordinary SIBLING row emitted before the head, which is
               -- what it is — `within()` is structural, so it stops being a loop member
               -- with no special case downstream. Persisted flow rows change ORDER and
               -- PARENT on those five languages, hence the bump.
               -- ★ NO GATE RE-SAVE. The snapshot projection is nodes/edges/calls
               -- (tools/snapshot.lua); `df` is not in it, and no node or edge moves —
               -- this repartitions rows WITHIN a function. Verified byte-identical on both
               -- clone corpora: self 77/253 + 169 blocks, jquery 231/236 + 156 blocks.
               -- ★ IT ALSO BROKE THE LABELED PATH, WHICH IS THE COUPLING WORTH KEEPING IN
               -- MIND: labeled_statement tagged `stmts[before + 1]`, assuming the first row
               -- emitted IS the head. With an init emitted first, `continue outer` began
               -- targeting `let i = 0`. emit() now RETURNS its head row and the label uses
               -- it — caught by the suite, not by reasoning.
               -- ★ SCOPED, and the residual is deliberate: lua's `for_numeric_clause` and
               -- go's `for_clause` are body rows too, and equally wrongly, but they have no
               -- sibling `condition` field so the discriminator does not reach them — and
               -- they escape LICM by row KIND rather than by luck of position. Moving them
               -- would reorder every lua function's rows for no soundness gain. The
               -- INCREMENT stays a body row: it genuinely runs each iteration.
               -- v123: A TEMPLATE THAT REUSES ITS HOST'S EXTENSION IS NOT THAT
               -- LANGUAGE (CART-0347). `x.blade.php` ends in `.php`, so lang_for claimed
               -- 96 Laravel templates per grocy. The php grammar does not ERROR on them —
               -- no `<?php` tag means the whole file is inline text, has_error=false — so
               -- they parsed "successfully" into 192 fabricated nodes named after
               -- template directives, while the 1608 calls they contain stayed invisible.
               -- A spec may now DISCLAIM a compound suffix (ext_disclaim). grocy -192
               -- nodes, Δrefs 0 — nothing referenced them, because they were never real.
               -- v122: THE SAME RUNG, DECLARED FOR THE OTHER LANGUAGES (CART-0344).
               -- Only 2 of 15 specs declared dynamic_callee_types, so measuring dynamic
               -- dispatch on a js/python corpus would have read 0 for lua's old reason.
               -- js `subscript_expression`, python `subscript`, php + the subscript form
               -- alongside its existing `variable_name`; node names verified by parsing
               -- a snippet per grammar rather than guessed. Measured after: python
               -- django-oscar 3 real sites, javascript ZERO across 134k calls — the
               -- indexed-callee form is RARE, and the php/ruby/js intuition is about
               -- NAME-based dispatchers (send, call_user_func) that this field cannot
               -- express.
               -- v121: THE `dynamic` RUNG NEVER FIRED FOR AN INDEXED CALLEE
               -- (CART-0345). `fsm[event]()` selects its callee at run time, so no
               -- static answer exists — that is the `dynamic` rung, "a call the graph
               -- KNOWS IT CANNOT SEE", and it is a different fact from `frontier`,
               -- which says only that WE failed. lua declared no dynamic_callee_types,
               -- so every such call landed in frontier. Measured before: 2 in
               -- bravest-new-world (both the FSM idiom that mod is built on) and 11
               -- here — ZERO of thirteen flagged. A literal key is excluded, because
               -- `handlers['init']()` names its member in the source: 11 literal-keyed
               -- callees against 11 computed ones here, so a bare node-type set would
               -- have been wrong half the time.
               -- ZERO EDGES MOVE — isolated on bnw against a baseline saved at HEAD,
               -- "graphs are identical (per-item)". The call RECORDS change (a flag,
               -- and a dynamic callee keeps its full text as php's already did), which
               -- is why a warm cache must miss rather than serve the old rung.
               -- v120: A FLOW STOP IS ONLY SOUND WHERE A NODE IS MINTED TO RECEIVE
               -- THE ROWS (CART-0308). flow's nested-function stop was a hardcoded
               -- cross-language union, so it lacked ruby `method`, rust `function_item`
               -- and odin `procedure_declaration` — a nested function on those
               -- languages folded its whole body into the ENCLOSING function's rows.
               -- Now threaded per-language from the spec.
               -- ★ AND THE SET IS NOT `fn_types`. "Which function encloses this node?"
               -- and "where does the walk stop?" are DIFFERENT QUESTIONS, and I
               -- conflated them first: stopping at a type the extractor never mints
               -- does not relocate the rows to a better owner, it DELETES them, because
               -- the owner does not exist. Measured by threading fn_types straight
               -- through and reading dfgate: go 30 -> 1772 divergences (`func_literal`),
               -- ghost 6986 -> 28406 (js `function_expression`), python 3 -> 66
               -- (`lambda`). Each spec now declares `fn_unminted` and the stop is
               -- LEGACY ∪ (fn_types \ fn_unminted).
               -- ★ THAT PARENTHESISATION WAS ITSELF THE BUG, repaired later by
               -- CART-0929: the stop is now (LEGACY ∪ fn_types) \ fn_unminted, so a
               -- spec can withdraw a LEGACY name instead of being silently refused.
               -- NO VERSION OF ITS OWN, deliberately — the two formulas were proven
               -- to return identical sets on all 18 shipped specs (the difference is
               -- exactly LEGACY ∩ fn_unminted, which was empty), so extraction
               -- behaviour did not move and a bump would force a needless re-extract.
               -- The line above is left as v120 wrote it: it is the record of what
               -- v120 did, not a description of the code today.
               -- ★★ "MINTED" MEANS *ALWAYS* MINTED. js mints `function_expression` only
               -- as a declarator/pair value, an argument, or an assignment right — never
               -- as an IIFE head, the shape jquery and ghost are built from; and
               -- `method_definition` only when the key is a plain property_identifier,
               -- missing `#private` and `[computed]`. Both are therefore unsound stops,
               -- so JAVASCRIPT GAINS NONE: its def query is POSITIONAL, minting by where
               -- a function SITS rather than what it IS (CART-0313). jquery and mootools
               -- returning to their EXACT pinned censuses is what proved that reading.
               -- MEASURED, the whole point of the change — rows IDENTICAL, only the
               -- absorbed names go: ruby 3771 rows both sides, defs 908 -> 907, uses
               -- 10439 -> 10424; odin 89775 rows both sides, defs 21991 -> 21966, uses
               -- 398053 -> 397708. An unchanged row count with a smaller def/use census
               -- is precisely "relocated, not deleted" — the counterpart of v119's
               -- Δrefs = 0. dfparity: 13 of 14 corpora unmoved, ruby 0 -> 2 (one site,
               -- `Module.new do … def const_missing … end`, verified by reading it).
               -- v119: FIVE LANGUAGES HAD NO ENCLOSING FUNCTION, EVER (CART-0306).
               -- `in_function` — which decides a call's `encl` and its `top` marker
               -- during EXTRACTION — read `spec.fn_types or DEFAULT`, and that default
               -- is { function_definition, function_declaration }. Ruby, java, rust,
               -- odin and scheme have NEITHER node type, so for those five it returned
               -- nil for every node in every file: every call marked top-level, no call
               -- attributed to the function containing it. Go lost its methods, cpp and
               -- python their lambdas, js its generators — and php's declared entry read
               -- `anonymous_function_creation_expression`, a name the grammar had
               -- RENAMED, so php's anonymous functions were dark too. Every spec now
               -- declares fn_types, one accessor answers the question
               -- (ts.fn_types(lang)), and five modules that kept private partial copies
               -- read it instead. MEASURED with expr.of over a sampled def population,
               -- before -> after: jquery js 19% -> 100%, ghost js 31% -> 100% and ts
               -- 27% -> 100%, grocy js 9% -> 100%, server java 82% -> 100%. Controls
               -- behaved as controls: rust 99.5% -> 100% (its `function_item` happened
               -- to be in the union), ruby 90% -> 90% and grocy php 100% -> 100%, both
               -- unchanged BY CONSTRUCTION.
               -- ★ HASKELL STAYED AT 0% AND THAT IS THE INSTRUCTIVE ONE. It had already
               -- declared fn_types, so the prediction was 0 -> 100 — but expr's EXT map
               -- admits a language only if it has `body_field or body_of`, and haskell
               -- sets `body_field = nil` deliberately ("df comes from the custom hook
               -- below"). A SECOND gate, downstream of the one being fixed. Size a
               -- mechanism by the population meeting its precondition, and then check
               -- the CONSUMER's precondition too — the same lesson the previous arc
               -- wrote down and this change did not apply until the census refused it.
               -- ★ WHAT ACTUALLY MOVED IN THE GRAPH: java, rust and cpp — libs -24 nodes
               -- / -65 edges, ripgrep -26 / -25, server -340 / -1496 / +137, v8 -22 /
               -- -256. The predicate is sharp: a language moves iff its `vars` query is
               -- UNROOTED **and** its in_function could not see the enclosing scope.
               -- Unrooted are c, cpp, java, lua, rust, scheme; of those c and lua were
               -- already served by the shared default and scheme is still blind (now
               -- DECLAREDLY). Everyone else roots at `source_file`/`program` and never
               -- needed the predicate at all.
               -- WHAT THE REMOVED NODES WERE, verified by reading them: rust
               -- function-local `static RE` / `const ARGS_GZIP` declarations, java fields
               -- of ANONYMOUS CLASSES inside methods (ReleasableIterator.java's `private
               -- T value` lives in a `new ReleasableIterator<>() { … }` inside a static
               -- method), and cpp declarations inside LAMBDA bodies, which the set had
               -- never named. Each had been published as a MODULE-level variable of its
               -- file; this is fabrication going away, not coverage lost, and Δrefs = 0
               -- on all four corpora is the signature that says so.
               -- ⚠ THE 137 ADDED EDGES ON SERVER ARE NOT A WIN, and should not be read as
               -- one. They are `use` edges from a method to a `var:` in another file
               -- (AbstractGeometryFieldMapper::ignoreMalformed -> CustomTermFreqField's
               -- `var:value`). Removing the fabricated LOCAL variable did not make those
               -- references correct — it removed the local decoy that was absorbing them,
               -- so they fell through to a corpus-wide name match on a name as common as
               -- `value`. Same imprecision, relocated: a wrong local answer became a
               -- wrong global one ([[cartograph-linker]]'s measured ~10% name-match
               -- error). Net is -1359 edges and the removals are the real result; the
               -- additions are residue worth naming rather than counting as progress.
               -- Recalibrated: libs 13886 -> 13862, rust 3264 -> 3238, server 87241 ->
               -- 86901, v8 165859 -> 165837.
               -- ☠ AND I WROTE "java and rust, exactly and only" WHILE THE SWEEP WAS
               -- STILL RUNNING, then v8 came in and refuted it — the SECOND time in two
               -- arcs (7689a3e was the first). A control set chosen by prediction tests
               -- the prediction, not the change. Sweep every corpus, and do not write
               -- "exactly and only" until the last one has reported.
               -- The `top` marker moved on far more languages than that, and NO gate can
               -- see it — snapshot.slim does not project it and graphdiff's coutcome is
               -- resolution-only. Measured on a 3-call ruby file: top=3/not-top=0 before,
               -- top=1/not-top=2 after, with the ruby gate reporting the graphs identical
               -- (CART-0311: the projection a gate keeps is a claim about what matters,
               -- and every field left out of it is a silent exemption).
               -- ★ THE SHAPE OF THE BUG IS THE POINT. A union table is correct for
               -- whichever language you last checked and silently partial for every
               -- other, and the LANGUAGE FENCE cannot see it: a per-language TABLE is
               -- the pattern the fence tells you to move to, and it cannot tell a
               -- complete table from an incomplete one. specaudit now can, from both
               -- directions — every entry must EXIST in the grammar, and every node type
               -- the `functions` query is observed to capture as a def must be NAMED.
               -- v118: ODIN GETS FINE FLOW (CART-0305). Odin labels NEITHER its
               -- procedure body NOR its parameters — a `procedure_declaration` holds a
               -- `procedure` WRAPPER which holds the `parameters` and the `block`, and
               -- odin's whole field list has no `body` — so both field-based readers
               -- came back empty and odin had ZERO flow records: 31955 functions dark,
               -- silently, since a function with no flow record simply yields no
               -- findings. Added `body_of`/`params_of` to the spec capability contract
               -- as the POSITIONAL twins of body_field/params_field (a hook, not a
               -- `body_type` string: the body can nest arbitrarily deep). MEASURED:
               -- odin 0 -> 87736 flow rows / 21384 defs / 394115 uses, and expression
               -- records 0 -> 600 of 600 sampled. Third consumer needed the same hook
               -- (extractor, expr.of) and a FOURTH gate was expr's own hardcoded
               -- FN_TYPES, which lacked `procedure_declaration` — a partial per-language
               -- table the language fence cannot see, since it only flags direct
               -- comparisons (CART-0306).
               -- v117: A COMMENT IS NOT A STATEMENT IN JAVA OR RUST (CART-0304). flow's
               -- six comment skips all matched the single node name `comment`, which is
               -- what lua/ruby/php/python/go/js/c call it — java and rust call theirs
               -- `line_comment`/`block_comment` (+ rust `doc_comment`). So on those two
               -- SHIPPED languages every comment became a flow ROW: a statement with no
               -- def and no use, inflating the row count and the region tree. Folded at
               -- ingest (store.lua flow.fold), hence the bump. MEASURED: elasticsearch/
               -- libs 42766 -> 40354 rows (-5.6%), ripgrep 11906 -> 10955 (-8.0%), and
               -- defs/uses IDENTICAL in both — exactly the signature of phantom EMPTY
               -- rows going away rather than real statements being lost. Found by
               -- tools/langaudit.lua the first time flow.lua declared its @langs; it had
               -- been live in two languages and no test could see it, because the suite
               -- is lua-only. Same commit: ruby's `while (true)` now peels its parens
               -- (`parenthesized_statements`, which the peel did not know).
               -- v116: THE CONFINEMENT WALK RIDES THE MENTION WALK (CART-0236). The
               -- escape fact had its own per-file traversal, MEASURED at 15% of the whole
               -- extract on wow; it now rides the mention DFS, which was already holding
               -- that tree and already computing the one shape (callee) the rule turns on.
               -- Output is IDENTICAL by design and by measurement — per-node facts joined
               -- on identity agree on self/desynced/factorio/wow (4100 confined on wow, to
               -- the node), matrix counts+struct PASS on 29 corpora. The bump is for the
               -- ONE asymmetry the fold exposed: the surviving hook (now only the
               -- index-only front-ends, which never walk mentions) did not skip binding
               -- modifiers, so `local x <const>` counted as a mention of a symbol named
               -- `const` — the v112 fabrication, in the one collector that had kept it.
               -- Unobservable on every corpus here (it needs a file-local named `const`
               -- in a lua 5.4 file), which is precisely why a cache could carry the old
               -- answer without anything looking wrong.
               -- v115: A BINDING IS NOT A NAME MATCH (CART-0244). resolve_module_alias
               -- marked all its resolutions `inferred` (~), but that flag means "resolved
               -- by unique NAME" — the require BINDING pins the file and the call names the
               -- member. MEASURED: 1775 such edges on our own tree, 26.6% of the calls
               -- feeding swallowed-type. Both binding-derived stages (module_alias and
               -- field_alias) are now unhedged on the CALL and the EDGE alike; `inferred`
               -- is persisted, so the tier of those edges changes on disk.
               -- v114: MINTED EXTERNALS SURVIVE THE ROUND-TRIP (CART-0245). A stdlib
               -- symbol minted during resolution lives in a stampless pseudo-file
               -- (`zig-std`), so build_shards made no shard and dropped all 360 of zig's
               -- while KEEPING the 4122 edges into them — a warm graph with 4122 dangling
               -- targets. They ride the manifest now (the synth_unparsed precedent) and are
               -- re-synthesized at load. The bump forces a cold re-extract: a v113 cache
               -- has no `minted` list, so warm-opening it would stay broken.
               -- v113: `local f = mod.field` RESOLVES (CART-0237). New per-file fact
               -- `data.fieldalias` (the member-binding sibling of an import bind) plus a
               -- resolution pass that answers a BARE `f()` through it. +232 calls on
               -- factorio, +122 on our own tree, 0 corrections — the SE witness was 226
               -- calls whose answer sat on line 3 of every caller. New data table AND
               -- resolution semantics.
               -- v112: A BINDING MODIFIER READS NOTHING (CART-0234). lua 5.4's `local x
               -- <const>` parses as `attribute`, which is ALSO python's name for `a.b`, so
               -- the shared node-type maps harvested it as a field access with an empty
               -- name — a read of a variable called `const`. BOTH expr and du fabricated
               -- it, identically, which is why the expr self-gate reported agreement. The
               -- spec now declares `binding_modifiers` and both consumers skip it, so
               -- persisted df/flow `use` sets change on any lua 5.4 file.
               -- v111: SELF-TYPING SURVIVES A VENDORED LIBRARY (CART-0241). chain_lookup
               -- refused any corpus-wide duplicate, so an addon corpus that vendors its
               -- libs (wow: 24 copies of one Ace3 class) had every self:m() into them
               -- refused. It now falls back to same-file then same-scope, the ladder the
               -- main resolver already walks: +234 resolutions on wow. Resolution
               -- semantics, hence the bump.
               -- v110: ONE CANONICAL SOURCE TEXT (CART-0238). Extraction reads through
               -- transport.read_source now, which normalizes \r\n to \n, so a CRLF file
               -- is ONE string for every analysis reader instead of two (the display path
               -- has always stripped the CR — vim.fn.readfile). RANGES are unchanged:
               -- measured 0 of 4186 desynced ranges end past the CR-stripped line,
               -- because no token sits at the trailing CR. But node TEXT, string-literal
               -- VALUES and the frontier hash all change on a CRLF corpus, so a v109
               -- cache would hand back the other string — and on wow the GRAPH itself
               -- grows: a `\` + CRLF string continuation used to raise a parse ERROR and
               -- tear every def after it, so SuperDuperMacro.lua gained 90 nodes, 159
               -- edges and 623 calls.
               -- v109: A CONFINED FILE-LOCAL IS NOT A CALL TARGET (CART-0230). Two
               -- changes, one bump: fn nodes gained `escapes` (a file-local whose name
               -- is never mentioned in a value position in its own file), and both
               -- resolve drivers now REFUSE a cross-file name match into such a def.
               -- Node-field AND resolution-semantics change — 435 edges on our own
               -- tree stop being minted, so a v108 cache would hand back the phantoms.
               -- v108: LUA DECLARES ITS VISIBILITY (CART-0231). spec/lua.lua gained an
               -- `exported_def`, so lua fn nodes now carry exported = true/false where
               -- they carried nil. Every other spec with a visibility concept already
               -- did; lua's absence meant consumers reading the field as a boolean read
               -- ABSENCE AS FALSENESS (lsp hover called `function M.abs` `_local_`).
               -- Node-field change, hence the bump.
               -- v107: MODULE-LEVEL CALLS GET AN OWNER. A call outside any function
               -- resolved fine — target found, call.to set — and the edge was then
               -- dropped because its `from` was nil, so top-level code contributed
               -- nothing to the call graph. Von-Neumann measured 69 region nodes over
               -- 2045 source lines and 0 of its 110 call edges; `createScript`, called
               -- from a top-level `return function() … end`, read as 0 callers AND 0
               -- registrants. The bare-NAME path already kept its top-level evidence as
               -- a registration from the module, so the WEAKER evidence was retained
               -- while an actual CALL was discarded. The edge now hangs off the
               -- enclosing REGION node, which already existed with a name and a range.
               -- Additive by construction (only sites that produced no edge at all), in
               -- both the extract and relink twins. `call.fn` still means "a function" —
               -- consumers read it as one — so only the EDGE changed.
               -- ADDITIVE AS MEASURED over all 29 corpora: +12376 ref edges on the 23
               -- that moved, Δrefs == edges added EXACTLY on every one of them, nodes
               -- unchanged on every one, and 0 edges removed anywhere. It creates no
               -- resolutions — it stops discarding the edges of resolutions that already
               -- existed, so any `~`-tier noise it surfaces was already in the calls.
               -- Shares of the lift track how much of a language lives at file scope:
               -- rspec +2122 (15x — a ruby BLOCK is not a node, `@adef` being
               -- javascript-only, so every call inside describe/it was ownerless), scheme
               -- +2143 (60%, everything is a top-level form), python +244 (django's
               -- module-level get_model), java's region@0 = STATIC FIELD INITIALIZERS
               -- (server +1502, libs +166), zig/odin container scope (+476/+1244), v8's
               -- file-scope X-macro expansions (+549), sylius +1 (php class bodies have
               -- no statement run). jquery is unchanged because its body is one IIFE.
               -- COUPLED with the spec/scheme.lua DECL_FORM rule: a `define-module`
               -- `#:export`/`#:re-export` list was being read as calls, 707 of them in
               -- guile, several RESOLVED to the very function the list exports. Those were
               -- harmless while unowned edges were dropped; without that rule v107 would
               -- have promoted all 707 into fabricated self-call edges.
               -- Worker chunks are exempt (skip_idpass/defs_only/dataflow_only): a
               -- worker's slice-local resolution is PROVISIONAL, relink recomputes it
               -- against the whole graph, and edges are never retracted — attributing in
               -- a worker split the parallel graph from the inline one (haskell 12 vs 10,
               -- caught by the matrix `par` column, invisible to the spec suite).
               -- v106: RECEIVER-PATH AGREEMENT in the name resolver. A call `a.b.m()`
               -- and a candidate named `b.m` agree on the RECEIVER, which the bare tail
               -- `m` says nothing about; where exactly one admitted candidate agrees,
               -- that beats whichever name index answered first. PURELY ADDITIVE as
               -- measured — every changed call was an AMBIGUOUS REFUSAL before, and no
               -- corpus lost or redirected anything: go +69 (`h.PathSpec.RelURL()`, the
               -- embedded-field idiom), v8 +187 (`base::OS::Abort()`), ghost +14
               -- (`this.#MemberLinkClickEvent.create()`), rust +9
               -- (`grep::matcher::LineTerminator::crlf()`); the other 25 corpora are
               -- unchanged. A BARE candidate is deliberately NEUTRAL, never agreeing —
               -- see recv_agrees and tests/recvagree_spec.lua for why the obvious
               -- extension is unsound. New resolutions on disk, so a v105 cache is stale.
               -- v105: THE TWO NAME INDEXES ARE NOT ALTERNATIVES. resolve_module_alias
               -- and resolve_field_chain both wrote `tail[m] or exact[m]`, selecting an
               -- index by whether the tail list is empty ANYWHERE IN THE CORPUS rather
               -- than by whether it answers for THIS module — so the moment any file
               -- defined `<anything>.m`, a module's own BARE `m` went invisible to the
               -- binding-authoritative correction those passes exist to make. MEASURED:
               -- zig +47 resolutions, ghost +290 and 174 REDIRECTS (all sampled are
               -- corrections — `indexnow.listen()`, `registry.registerHelper()` and
               -- friends had been landing on a foreign namesake, one of them a test
               -- file's export), 0 lost on either, every other corpus unchanged.
               -- Resolution output changes, so a v104 cache would serve the old links.
               -- v104: JS/TS MEMBER-TARGET FUNCTION LITERALS ARE DEFS. `X.y = function(){}`
               -- minted nothing while `const f = function(){}` and `X.prototype.m = …` both
               -- did, so every pre-class export (`jQuery.extend`, `module.exports.reload`)
               -- was invisible as a definition. MEASURED first (tools/assigndef.lua: 6.4% of
               -- jquery's unresolved calls, 1.9% of ghost's), then gated: ghost +1844
               -- recovered / +663 out of a refusal / 311 redirected (sampled: corrections)
               -- / 0 lost. New NODES appear in every corpus holding .js — including the
               -- mixed ones (grocy, python, go), so their baselines move too. A v103 cache
               -- would serve graphs missing those defs and every call to them unresolved.
               -- Paired with spec.skip_def, which withholds the def when the receiver is a
               -- function-local object or `this` (see spec/javascript.lua for the four
               -- measured wrong resolutions that forced it).
               -- v103: THE REGISTRY MARK IS THE `reg` EDGE, not a node flag
               -- ([[cartograph-merging-strategies]]). The id pass used to flag a fn `cbarg`
               -- when a module-level mention put it in a dispatch table — the same branch that
               -- mints the `reg` edge, so the flag was a redundant copy. It was also harmful:
               -- cbarg gates the same-file CONFIRMED tier, and being a NODE field it was
               -- indistinguishable from the two classes that legitimately feed that gate (a
               -- table-field def; a callback argument). Because the id pass runs AFTER
               -- resolution, extract resolved before the flag existed and confirmed, while
               -- relink read it off the ingested node and hedged — the entire extract-vs-relink
               -- divergence tools/resolveparity measures (lua-spec 5 → 0). Extract was the side
               -- that was RIGHT, so the class is simply no longer fed to resolution.
               -- Extraction output: nodes that carried ONLY this class lose `cbarg` (lua-spec
               -- 107 → 87; rust/ruby unchanged). Tiers, edges and calls are byte-identical
               -- (three gate corpora per-item identical) — but a v102 cache holds the flags on
               -- disk, and a warm open would feed them straight back into resolution and
               -- resurrect the asymmetry. Hence the bump.
               -- v102: STACK-LANGUAGE ROOTS now open through the token provider
               -- ([[cartograph-stack-languages]]). A forth/postscript root previously extracted to
               -- an EMPTY tree-sitter graph, and that empty graph CACHES — so without a bump the
               -- warm path would keep serving "0 nodes" and the new provider would never run. Only
               -- affects roots that were empty anyway; every tree-sitter root's output is unchanged.
               -- v101: S2 SHAPE-ACTIVATED PACKS ([[cartograph-repo-shapes]]). With no explicit
               -- packs, ts.extract/parallel default them from the project shape (shapes.packs_for
               -- UP-walk) — a Rails app (or a sub-dir of one) auto-activates the `rails` pack, so a
               -- root cached packless pre-S2 is stale. Extraction-behavior change for DEFAULTED
               -- rails-shaped roots only (gate corpora pass explicit packs → counts unchanged) → bump.
               -- v100: PROFILE IDENTITY in the manifest ([[cartograph-repo-shapes]] stamping
               -- gap). manifest_of persists packs + profile + profile_stamp (artifact mtime/size);
               -- read_manifest re-derives the root's CURRENT profile identity and invalidates the
               -- cache on mismatch (shape/registry change activates a different profile, or the
               -- profile .mpack/.lua was edited); empty_data restores packs+profile so a refresh on
               -- a warm graph relinks with the same context. EXTRACTION-NEUTRAL (graph identical,
               -- gates unchanged) — manifest FORMAT change → bump so old manifests re-save clean.
               -- v99: UP-DIRECTION shape/profile activation ([[cartograph-repo-shapes]]).
               -- active_profile_for now walks ancestors (bounded, .git-stopped) so a sub-root
               -- INSIDE a shaped repo inherits its L2 profile — discourse/app/models activates
               -- the ruby-rails profile whose config/application.rb marker is two levels up.
               -- Extraction-behavior change on subdir-scoped rails corpora (rails/rspec now MINT
               -- the framework surface); framework-SOURCE repos (activesupport/lib) correctly stay
               -- inactive (no app marker). → bump + gate re-save (rails/rspec); base ruby unchanged.
               -- v98: RAILS ORM-FINDER receiver typing ([[cartograph-ruby-arc]] R5b-more).
               -- The rails pack's ctor_finders extends the R5 ctor-bind scan to Active-
               -- Record class finders that return a model instance (`x = User.find_by;
               -- x.foo` → User#foo), riding the existing recv-path resolution. Extraction-
               -- behavior change on rails-pack corpora only (+40 refs on rails, base ruby
               -- unaffected — finders are a pack input) → bump + gate re-save (rails/rspec).
               -- v97: RAW df/flow ON DISK (fat-record migration fix). P3 moved the
               -- df/flow fold to extract-end (before cache.save), so shards serialized
               -- the FOLDED form: every node's _df/_flow pointed at the ONE shared store,
               -- and string.buffer.encode duplicated that store per node → the cache blew
               -- to multi-GB (libs 14 GB, server 12 GB) and OOM'd on save. build_shards
               -- now reconstructs the raw per-file df/flow record (to_raw → df.get/
               -- flow.record) and drops the folded fields, restoring the pre-fold shard
               -- shape (raw, compact, per-file). GRAPH-IDENTICAL (dual-mode accessors read
               -- raw back; fold re-runs idempotently at ingest) — extraction unchanged, so
               -- gate-neutral. Format change over v96 (old shards carry the bloated folded
               -- form; a warm load would re-inflate it in memory) → bump invalidates them
               -- so they cold-re-extract compact. [[cartograph-thin-index]] fix (A).
               -- v96: CALL SEGMENT + RANGE columns — `at` (the biggest residual
               -- field, 5.2MB on zig calls) folds into 4 coordinate columns in
               -- the segment (segment.lua ranges) instead of a raw table in the
               -- residual. Cache shrink 58%/69% (self/zig calls). Format change
               -- over v95 (range columns added) → bump. Lossless (graphdiff-
               -- empty), gate-neutral. [[cartograph-record-fold-arc]] step 4 (A).
               -- v95: CALL SEGMENT — a shard's calls persist as a COLUMNAR
               -- segment (segment.lua: pooled strings + freq-varint) + a
               -- residual of the non-scalar fields, instead of full record
               -- tables. Cache-format change (old shards lack callseg) → bump;
               -- LOSSLESS round-trip (graphdiff-empty), extraction UNCHANGED so
               -- gate-neutral. ~50% smaller call bytes (self 1.8×, zig 2.2×;
               -- the raw detail tables argv/at/refused stay in the residual —
               -- step-4 A folds those too). [[cartograph-record-fold-arc]] step 4.
               -- v94: resolution PROVENANCE (the by_prov axis, [[cartograph-
               -- slice-api]] / [[cartograph-provenance-surfacing]]).
               -- run_resolve_passes stamps c.prov = 'base' / <pass name> /
               -- 'stdlib' (first-resolver-wins). New persisted call field →
               -- gate-NEUTRAL (graphdiff coutcome/esig + counts ignore prov),
               -- so no recalibration, but old caches lack the field → bump.
               -- v93: STD-ALIAS node-minting RESOLUTION face ([[cartograph-
               -- stdlib-profile]]). mint_std_nodes turns the std-alias
               -- disposition (c.stdpath) into a real resolution: one synthetic
               -- EXTERNAL node per canonical std symbol (`zig-std::std.mem.eql`),
               -- the call resolved to it, its ref edge stamped the `stdlib` tier
               -- (tier.lua). refs+nodes RISE (external stdlib resolutions);
               -- global+idempotent (inline extract + relink). LSP def/hover now
               -- target a real node.
               -- v92: STD-ALIAS deep-chain rung ([[cartograph-stdlib-profile]]).
               -- recv_root (zig) reads the leftmost id of a MULTI-level receiver
               -- chain (`std.mem.eql()` → "std"), stored as c.recvroot; the
               -- std-alias disposition keys c.recv or c.recvroot, so std written
               -- WITHOUT an alias is caught too. Disposition-only (c.to held);
               -- zig graphdiff moves, refs/nodes unchanged.
               -- v91: STD-ALIAS DISPOSITION ([[cartograph-stdlib-profile]] bucket A).
               -- zig `const assert = std.debug.assert; assert()` — a per-file
               -- name-set bound to the stdlib (spec.std_aliases → data.stdaliases)
               -- lets resolve_std_alias relabel unresolved calls whose ROOT is
               -- std-bound to the `std-alias` external face (self-evidencing: no
               -- profile, no curated free-set). c.to unchanged (refs/nodes hold);
               -- graphdiff structure moves on zig only (no-def/refused→unresolved-
               -- with-std-alias-why). Additive schema field: data.stdaliases.
               -- v90: LOCAL TYPE INFERENCE Z1b ([[cartograph-local-type-inference]],
               -- roadmap top lever). Zig `const x = C.init()/f(); x.m()` — a
               -- set-once local const typed by the callee's declared RETURN
               -- (def_ret → n.ret) → keyed Ret.m via the generalized
               -- resolve_returns (per-lang methodsep). +225 zig calls resolved
               -- (refused→to), 0 regressions, 0 name-mismatches (the free
               -- oracle: inferred method ∈ cands by construction). zig refs
               -- 20242→20404. java (resolve_returns shared) byte-identical.
               -- v89: TOTAL CALL DISPOSITION ([[cartograph-graph-improvements]]
               -- #1, roadmap P0.2). The resolver's SILENT nil returns are now
               -- tagged `c.ext = {disp, why}`: a callee outside the graph is
               -- EXTERNAL (vocab/prefix/exact-key/no-def) or NOISE (short),
               -- and census.disp() derives the one total disposition per call
               -- (resolved|refused|dynamic|external|noise). Additive — COUNTS
               -- UNCHANGED (zig refs 20242, nodes 9408 held); the 40,242 zig
               -- "unresolved" calls now decompose (vocab 13011 · no-def 14087
               -- · short 12081 · exact-key 1063) as a census query, not the
               -- D-bucketer's source regex. (n.src node provenance DEFERRED to
               -- Z1's bump — distributed ~20-site sweep, no present consumer.)
               -- v88: ODIN NODE-LOCAL TEARING (torn_by_node). A proc's key is
               -- `package.proc` and the package comes from the file-top `package`
               -- decl (before any parse error), so a proc after an error hasn't
               -- lost context — tear only defs whose OWN subtree errors, not
               -- everything after the first error line. The Odin grammar errors
               -- in big stdlib files (fmt.odin/io.odin ~L681); the default hid
               -- the most-used procs (fmt.aprintf, io.write_rune, sys/linux).
               -- MEASURED 19.13→20.56% (+2196 gained, 37 CORRECTIONS — platform
               -- variants that had resolved to the WRONG OS now resolve to their
               -- own file). −84 = big procs whose BODY spans the error (torn by
               -- subtree, kept by whole-file); no wrong edges, conservative
               -- refusals. Like bash/lua.
               -- v87: ODIN-R1 PACKAGE-QUALIFIED RESOLUTION. A proc in `package P`
               -- gains a `P.proc` EXACT key (alt_keys, keeps the bare key so
               -- same-package calls' dir-scoped reach is unchanged — dual-key,
               -- NOT qualify, which would strand repeated procs on the tail
               -- path). A `pkg.proc()` call (member_expression operand) keys
               -- `<pkg>.proc` via the import alias/name (→ import path last
               -- segment) or the file's own package; exact_only (a package is
               -- explicit → miss = honest frontier, no bare-tail guess). Odin's
               -- core IS the corpus, so these resolve. MEASURED 15.74→19.13%
               -- (+5099, −159 all wrong-edge removals, 136 corrections). Torn
               -- defs (post-parse-error, e.g. fmt.odin/io.odin ~L681) stay
               -- unkeyed — a pre-existing grammar limit, out of scope.
               -- v86: ZIG LOCAL FIELD-ACCESS TYPING. A local `const x =
               -- param.field; x.method()` is treated as the field chain
               -- `param.field.method()` — chain_root sees through the local
               -- binding (emits c.chainroot=type(param), c.chainfield=field), so
               -- the SHIPPED resolve_field_chain resolves it, no new post-pass.
               -- The dominant local idiom (`const sema=…; sema.typeOf()`). PERF:
               -- the per-fn local map is built ONCE PER FILE and cached on the src
               -- string (a per-call body walk blew extraction 90s→400s+).
               -- MEASURED +21 (41.78→41.80%), 0 lost, 0 wrong; the field-access
               -- path is the real one (freecall/return path measured 0 — freecall
               -- is only 525 vs 10.8k field-access locals). Most of the ~198
               -- ceiling is same-file (already tail-resolved); +21 cross-file.
               -- v85: ZIG INSTANCE-CHAIN FIELD TYPING. An instance chain
               -- `root.field.method()` resolves via struct field types: the
               -- root's type (a param type, c.chainroot) → the field's type
               -- (data.fieldtypes, scan_fields) → the method. FILE-BOUND, not
               -- bare-name: the field type binds to a FILE (an @import alias in
               -- the field's file, else a same-file local `const T = struct`) and
               -- the method resolves IN that file (resolve_field_chain, additive
               -- unresolved-only). Bare-name exact[T.method] was UNSOUND — same-
               -- named types collide across subsystems (measured 25% wrong:
               -- MachO's StringTable is link/, not the mingw one). MEASURED +23
               -- (41.76→41.78%), 0 lost, 0 wrong; most of the 215 file-bound
               -- resolutions duplicate the same-file tail. c.chainroot/chainfield
               -- in validate.CALL_FIELDS; data.fieldtypes merged in parallel.lua.
               -- The bulk of instance chains stay unresolved (local roots need
               -- local type inference; generic fields need generics modelling).
               -- v84: ZIG MULTI-LEVEL CHAIN TYPE. A chained call
               -- `root.Type.method()` (e.g. `link.File.open`, `Mir.Memory.encode`)
               -- names its method in the PascalCase segment right before it (the
               -- type namespace), persisted as c.chainty. resolve_chain_type (an
               -- ADDITIVE, unresolved-only post-pass) keys exact[Type.method] and
               -- fills only the cross-file chains the bare-tail path left
               -- unresolved (same-file chains already resolve; instance chains
               -- `l.field.method` carry no chainty → untouched, need field-typing).
               -- MEASURED +66 resolved (41.71→41.76%), 0 lost, 0 changed — purely
               -- additive. c.chainty declared in validate.CALL_FIELDS.
               -- v83: ZIG VALUE-RECEIVER DUAL-KEY. A top-level value-receiver
               -- method (`fn eql(self: Foo)` / `fn setExtra(symbol: Symbol)`)
               -- keeps its bare same-file reach AND gains a `Foo.eql` exact key
               -- (spec.alt_keys) so a POINTER-typed receiver call (`p.eql()`,
               -- p:*Foo) — which exact-only-refuses rather than fall back to
               -- bare — finds its own value-recv method. Gated to a genuine
               -- receiver (param named `self` or the lowercased type), which
               -- dodges the constructor trap (`init(gpa: Allocator)`). Unique
               -- cross-file → resolves; same-named across modules → honest
               -- ambiguous-refuse; same-file → same-file priority. MEASURED
               -- +227 resolved, 0 lost, 6 CORRECTED — the R5 residual
               -- cross-module mis-picks (Tokenizer tapi/LdScript, Symbol.setExtra
               -- MachO/Elf vs Coff, Atom.freeRelocs Elf/MachO) all flip to their
               -- own file (41.71%).
               -- v82: ZIG @import MODULE BINDING. `const Foo = @import("f.zig")`
               -- binds Foo→that file (scan_imports emits an import edge with the
               -- alias; resolve_import maps the .zig path relative to the
               -- importer; std/builtin imports rejected). resolve_module_alias
               -- then resolves `Foo.member()` to f.zig's export — binding beats
               -- name-match. recv_local preserves the single-identifier receiver
               -- so a LOWERCASE alias (`bar.run()`, which R5 leaves bare) is also
               -- recognized. MEASURED +480 resolved, 0 lost, +17 CORRECTED —
               -- incl. fixing R5's residual cross-module mis-picks (a `name` call
               -- that hit Coff.Symbol now binds to the imported Elf/Symbol).
-- v81: ZIG-R5 RECEIVER TYPING. A `recv.method()` call is keyed
               -- `Type.method` from the receiver's declared type: a PascalCase
               -- receiver IS the type (`Foo.init`), a lowercase receiver is an
               -- instance typed from the enclosing fn's POINTER param
               -- (`sema: *Sema` → `sema.x()` = `Sema.x`). The def side mirrors
               -- it: a top-level fn with a pointer receiver first-param
               -- (`fn fail(func: *Func)`) keys `Func.fail` (via first-param
               -- type, NOT filename — so `const Func = @This()` aliasing keys
               -- consistently). exact_only_key blocks promiscuous tail fallback
               -- for `Type.method`. Measured 39.25%→40.68% on the compiler, but
               -- the win is CORRECTNESS: 21.5k methods re-keyed bare→owning-type
               -- + ~28 cross-file receiver fixes. Residual: cross-module
               -- same-named types w/ value-receiver locals (Symbol/Tokenizer)
               -- can mis-pick — next rung (value dual-key / module scoping).
-- v80: ODIN LANGUAGE SUPPORT (v1) — the 14th language. C/
               -- procedural family: `proc` declarations (no methods — procs
               -- are free), `T :: struct`, package(dir) scope. NO new hooks.
               -- Grammar via TSInstall odin; corpus = the core stdlib (1279
               -- files): 32316 procs, 15.7% resolved — LOW because Odin is
               -- heavily package-qualified (`fmt.println`) and v1 doesn't do
               -- package keying; the package-qualified-resolution arc (Odin-R1:
               -- package-aware qualify + `pkg.proc` keying + import-alias
               -- binding) is where it climbs (banked). UFCS also banked.
-- v79: ZIG LANGUAGE SUPPORT (v1) — the 13th language. A spec
               -- table in the procedural+struct+method family (like Go): `fn`
               -- declarations (free + struct members), struct methods keyed
               -- `T.method` from the enclosing `const T = struct` (qualify),
               -- bare + field (`Foo.init`/`x.m`) calls, file-namespace scope,
               -- `pub` = exported. NO new hooks — reuses the closed spec
               -- contract ([[cartograph-modular-specs]]). Grammar via TSInstall
               -- zig. Corpus = the self-hosted compiler (src/, 171 files):
               -- 6138 fn + 2452 methods, 39.3% resolved. The receiver-typing
               -- ARC (Type.method keying = Zig-R1, x.m instance typing = R5, and
               -- @import module binding) is banked — mirrors the ruby arc,
               -- deferred so it gets the same measured diff-validation.
-- v78: RUBY R5b — `@ivar` constructor typing. Extends R5's
               -- additive ctor-typing to instance variables: `@x = C.new;
               -- @x.foo` → `C#foo` (own/inherited). Tiny reuse — ruby_ctor_binds
               -- also matches an instance_variable LHS, recv_local also returns
               -- ivar receivers; the existing recv path + single-assignment gate
               -- + parallel merge all carry over (per-file `@x` key; a same-named
               -- ivar across two classes in one file drops via the gate —
               -- conservative). ADDITIVE, 0 losses: activesupport +3, discourse
               -- app +35. +1 ruby_r5 ivar spec. R5b-pack (rails finder-typing:
               -- @x=User.find→User#m, +60 discourse/app) + param/RBS typing banked.
-- v77: RUBY R5 (RESCOPED, ADDITIVE) constructor/receiver typing.
               -- `x = Const.new; x.foo` → `Const#foo` (own or inherited via the
               -- R4 ancestor chase). THE RESCOPE that fixed the reverted R5:
               -- ADDITIVE, not exact-only — `full` stays BARE so the file-local
               -- heuristic is untouched; only UNRESOLVED `x.foo` (c.recv set,
               -- not c.to) get ctor-typed, disambiguating where the heuristic
               -- was ambiguous. Same ctor scan as the reverted R5 (ruby_ctor
               -- binds, single-assignment gated) — the difference is purely in
               -- CONSUMPTION. 0 losses (measured): activesupport +2, discourse
               -- app +164 / lib +68 — vs the reverted exact-only R5's −163/−284.
               -- Rides resolve_ruby_ancestors (recv path) + parallel merge
               -- (acc.ruby_ctor). new c.recv call field; +4 ruby_r5 specs.
-- v76: RUBY R4 `super` KEYWORD follow-on. Bare `super` /
               -- `super(args)` (its own grammar node, NOT captured by the calls
               -- query) now emits a call resolved to the ANCESTOR's same-named
               -- method — the enclosing def's name chased up C's ancestors
               -- (resolve_ruby_ancestors superx path; chase already skips C's
               -- own def). Instance super → superclass/include chain (p#m);
               -- singleton super (def self.x) → superclass singleton chain
               -- (p.m). HEDGED ~, additive (super wasn't a call before).
               -- activesupport +22 resolved (141 super calls captured; the rest
               -- = super-to-external-ancestor honest frontiers). +3 ruby_r4
               -- super specs. c.superx call field.
-- v75: RUBY R4 — INHERITANCE + MIXIN ancestor resolution. When a
               -- bare/self call keyed `C#m`/`C.m` (R2/R3) MISSES (the method is
               -- inherited), walk C's ancestors — superclass chain + include/
               -- prepend modules (instance) + extend modules (singleton) — for
               -- the nearest UNIQUE def (resolve_ruby_ancestors over ancestor
               -- edges from ruby_ancestors; multi-parent, since mixins). HEDGED
               -- ~ (nearest static ancestor; full MRO/dynamic dispatch
               -- unmodeled), unique-or-skip. PURELY ADDITIVE (0 losses):
               -- recovers exactly the frontiers R2/R3 declined. activesupport
               -- +115 (19.6→20.9%), discourse/app +1051 (13.1→14.9%). The
               -- CONTRAST to R5 (reverted, net-negative): R4 adds sound
               -- resolutions without removing a heuristic. Ancestor edges ride
               -- the parallel merge (acc.ruby_anc, file-deduped). +6 ruby_r4
               -- specs; R2 mixin-frontier test updated (now R4-resolved).
-- v74: RSPEC TEST-DSL PACK — the 2nd overlay pack, proving
               -- MULTI-PACK composition (rails + rspec compose end-to-end on a
               -- real corpus). v1 = VOCAB: RSpec + factory_bot DSL verbs
               -- (describe/context/it/let/subject/expect/to/eq/allow/receive/
               -- shared_examples/build_stubbed/…) declared framework vocab.
               -- MEASURE-FIRST: impact is modest+honest — spec DSL calls were
               -- ALREADY unresolved-external (not mis-bucketed), so the pack's
               -- value = composition proof + correct model (a project method
               -- named `subject`/`describe` no longer mis-matches), NOT a
               -- resolution gain (specs are framework-dominated, 0.9% resolve).
               -- New `rspec` corpus (discourse spec/models, packs rails+rspec).
               -- The let/subject example-group def-emitters need a scoping model
               -- (spec code = blocks not methods) = banked v2 (compose_spec
               -- extension for pack-contributed scope/hooks). +3 ruby_rspec specs.
-- v73: RAILS OVERLAY PACK — the modularity milestone. First
               -- framework/DSL pack composing onto a base language spec
               -- (M.packs + M.compose_spec: union stdlib_names, chain
               -- synth_defs via metatable; activated per-corpus opts.packs,
               -- threaded through extract + relink). ActiveRecord/ActionController
               -- verbs (save/where/find/create/params/render/…) MOVED OUT of
               -- base ruby stdlib_names into the pack (a pure-Ruby project's
               -- `save` resolves to its own def, not refused as AR vocab).
               -- Pack def-emitters (ruby_rails_synth): belongs_to/has_one/
               -- has_many/has_and_belongs_to_many → Model#assoc + #assoc=;
               -- delegate → a reader per method. Base ruby unchanged
               -- (activesupport 19.5→19.6%, +1). rails corpus (discourse
               -- app/models) +1667 assoc/delegate nodes; resolution R5-gated
               -- (association reads are obj.assoc). +5 ruby_rails specs; new
               -- `rails` corpus. attr_* stays base-ruby. NEXT: R4/R5 unlock the
               -- association-read resolution the pack set up.
-- v72: RUBY R3 = OPEN-CEILING (bare-call capture) + attr_*
               -- DEF-EMITTERS. (1) scan_bare_calls surfaces bare no-paren
               -- calls (`save`, attribute reads) that parse as `identifier`
               -- not `call`, applying ruby's var-vs-call rule (a bare name is
               -- a local read iff bound in the enclosing method: param, block/
               -- rescue/for/pattern, or assignment LHS) — sound: never emits a
               -- call for a var read. Survivors key via R2 (Owner#m). (2)
               -- synth_defs emits attr_accessor/reader/writer as real method
               -- nodes (Owner#foo reader / Owner#foo= writer; singleton in
               -- class<<self), the def-emitter mechanism the rails pack reuses.
               -- (3) resolve(): an explicit def shadows a synth accessor of the
               -- same name (def beats attr_accessor). activesupport +274
               -- (15.4→19.5%); discourse lib +2090 (→19.6%), app +2045
               -- (→13.1%). Ceiling alone = 0 losses; attr_* = 6 tangled
               -- singleton/instance precision losses (now honest frontiers, no
               -- wrong edges). +9 ruby_bare/attr specs. Ruby-only.
-- v71: RUBY R2 IMPLICIT-SELF KEYING. A bare call (or `self.m`)
               -- inside a method dispatches on self → the enclosing owner:
               -- instance-method body → `Owner#m`, singleton context
               -- (def self.x / class << self) → `Owner.m`, class-body DSL
               -- left bare (R3). Corpus-wide (`#` joins the dotted-global
               -- scope-crossers via spec.hash_qualified, ruby-only so JS
               -- private `#field` is untouched); HEDGED `~` (subclass may
               -- override); exact-or-nothing (inherited via mixin/superclass
               -- = honest frontier → R4, never a tail-guess). activesupport
               -- +158 (13.4→15.4%); discourse lib +859 (→14.9%), app +988
               -- (→10.7%). 8 activesupport losses ALL inherited-method
               -- (mixin/superclass) refusals, no wrong targets. +6 ruby_r2_spec.
-- v70: RUBY R1 CONSTANT-RECEIVER KEYING. `Foo.bar`/`A::B.baz`
               -- key to the SINGLETON `Receiver.method` (qualify_call) and
               -- exact-match the class-method def; receiver evidence is
               -- exact-or-nothing (exact_only_key) — no promiscuous tail
               -- collision onto an unrelated `X#bar` (arc trap #1). Def-side
               -- fix: a `def m` inside `class << self` is keyed singleton
               -- `Owner.m`, not instance `Owner#m`. rails/activesupport
               -- +75 (12.5→13.4%); discourse app+lib +2851 resolved edges
               -- (app 5.6→8.9%, lib 9.2→12.4%). Ruby-only (gated on the spec).
-- v69: CLASS FIELD-ARROWS + function()/()=>{} `this` SEMANTICS.
               -- (1) `class C { m = () => {} }` / `private m = async () =>` field-
               -- arrows are keyed C.m like methods (per-grammar `fields` query;
               -- qualify unwraps the field def) → this.m() resolves. (2) node.arrow
               -- marks arrow fns; B3 this-typing WALKS UP through arrows (which
               -- inherit `this` lexically) to the establishing class member, but
               -- STOPS at a regular function (which REBINDS this → dynamic, not
               -- typed). matrix-react-sdk: +588 this/field resolutions, agreement
               -- 93.06→93.90%, 0 new error class. Inert on pre-ES6/non-class JS.
-- v68: LOCAL-SHADOW — DESTRUCTURED PARAMS. fn_locals also
               -- captures destructured object/array PARAMS (`({onFocus}) =>`,
               -- `([a,b]) =>`): unlike a POSITIONAL param (an AMD dep, ungated) a
               -- destructured param is never AMD → unambiguously local, gated like
               -- a localdecl. +20 shadow fixes on matrix-react-sdk (→93.06%); AMD
               -- positional params + non-JS still byte-identical.
-- v67: LOCAL-SHADOW FIX (from the TS harvest) — a JS/TS bare
               -- callee bound by an in-function const/let/var (incl. destructured
               -- `const [x,setX]=useState()` hook setters) with NO same-file def
               -- no longer name-matches a cross-file GLOBAL of that name — the
               -- local shadows it → refused fn-value. fn_locals captures the
               -- bindings (new node.locals field); the gate is localdecl-only with
               -- a same-file-def escape (a `const f=()=>{}` still resolves plain),
               -- so params (AMD `define(function(dep))`) + lua df-locals + non-JS
               -- are untouched. matrix-react-sdk: 95 shadow bugs fixed, 0
               -- regressions (agreement 91.97→92.87%).
-- v66: REACT .tsx/.jsx (pivot A3) — .tsx parses under the tsx
               -- grammar (new `tsx` spec = typescript spec under the tsx parser),
               -- .jsx under the JS grammar (JSX-capable). Both fold to the
               -- javascript RESOLUTION family (elang_for) so .js/.jsx/.ts/.tsx are
               -- one language; parse_lang_for keeps the real grammar per file. The
               -- full JS/TS OOP arc (class-key/extends/this/proto/ctor) applies to
               -- React components verbatim. matrix-react-sdk/src: 652→1312 modules
               -- (the .tsx were skipped before). Inert on non-jsx/tsx corpora.
-- v65: TS TYPE ALIASES & NAMESPACES (A1-tail remainder) —
               -- `type Id = …` (ctype='type') and `namespace NS {}` (ctype=
               -- 'namespace') extract as browse-only TYPE nodes, like interface/
               -- enum. PURELY ADDITIVE (new .ts nodes, zero resolution change).
               -- Namespace MEMBER qualification (NS.helper) banked; import type
               -- already makes an import edge (the "region" is normal top-level
               -- behavior, not a bug); decorators negligible (9/0) → banked.
-- v64: JS/TS CTOR-TYPING V2 — `const o = new C(...)` binds o to
               -- class C (ctor_query on new_expression), so o.member resolves to
               -- C.member walking C's extends chain (resolve_local_ctor CUT 3:
               -- callee IS the class, elang-gated). `new C()` is precisely a C
               -- instance → sound. three.js +695 (784 ctor-typed local.member
               -- resolutions, 99.75% on the class chain). Closes the last JS
               -- receiver-typing gap (the synjs obj.calc answer-key flips to →C.calc).
-- v63: JS/TS PROTOTYPE METHODS (pivot B4) — pre-ES6
               -- `X.prototype.m = function` is captured (structural #eq?
               -- "prototype" gate) and keyed `X.m` (qualify collapse), the same
               -- shape B1 gives ES6 methods, so B3 this-typing / resolve_super
               -- treat a prototype "class" identically. SOUND + GENERAL but
               -- MEASURED ~0 reach on the current corpora (jquery/mootools/three/
               -- prototype.js moved to ES6 classes / framework factories) → inert,
               -- gate corpora byte-identical; correct for node-style / older JS.
               -- Framework factories (Class.create / new Class / jQuery .fn
               -- object-literal) BANKED as narrow per-adapter cuts (WoW lesson).
-- v62: JS/TS THIS-TYPING (pivot B3) — `this.member()` inside a
               -- class method resolves to the enclosing class's member, walking
               -- the extends chain (B2) for inherited ones. `this` typed
               -- LEXICALLY from the method's `C.member` key (B1); ~-tier (JS this
               -- can be rebound / virtual dispatch → honest hedge). Gated to a
               -- genuine object (owner owns >=2 methods) + unique chain hit; a
               -- nested non-method fn's `this` has no class owner → skipped.
               -- JS/TS only, independent of the lua self machinery. three.js:
               -- +982 this.member resolutions (664 own / 318 inherited),
               -- 99.85% on the enclosing class's own/ancestor chain.
-- v61: JS/TS CLASS EXTENDS (pivot B2) — `class C extends B` now
               -- emits a data.extends child→parent edge (js super_query on
               -- class_heritage; ts on the extends_clause; dotted `ns.Base`
               -- captures the tail). resolve_super consumes it: inherited static
               -- calls `C.s()` AND `super.m()` (head rewritten to the enclosing
               -- class via the call's fn owner) walk the chain to the nearest
               -- ancestor defining the method. three.js: 397 extends edges,
               -- +250 super.method resolutions, all ancestor-correct (0 off-chain).
               -- Populates the inheritance graph B3 (this-typing) rides.
-- v60: TS INTERFACES & ENUMS (pivot A1-tail) — interface/enum
               -- declarations now extract as browse-only TYPE nodes (kind='var'
               -- + ctype=interface/enum, like a C struct/enum: excluded from
               -- value resolution by the var_named gate), plus their members:
               -- interface method signatures = DECL methods `Iface.method`
               -- (decl=true → excluded from the global index, never a call target,
               -- like a C prototype); interface property signatures + enum members
               -- = browse-only `Owner.member` vars (ctype field/enumMember).
               -- PURELY ADDITIVE (new nodes on .ts only, zero resolution/edge
               -- change) via a typescript-only `interface` query → handle_iface.
-- v59: JS/TS CLASS-KEYING (pivot B1) — ES6 `class C { m(){} }`
               -- methods now carry their class as `C.m` (js `qualify` hook; JS
               -- analog of lua `C:m` / php `C::m`). A method_definition is a class
               -- member iff its parent is class_body (object-literal methods stay
               -- bare); anon class exprs borrow the binding var name. `.` separator:
               -- a `ClassName.m()` reference exact-matches; the tail index still
               -- catches `x.m()`. SEPARATES the module-fn vs class-method namespaces
               -- that bare-keying conflated — three.js +640 resolutions, 0 fabricated
               -- (soundprobe OTHER=0). Non-JS byte-identical (js-only hook); jquery/
               -- mootools identical (pre-ES6); synjs pure rename, answer-key PASS.
-- v58: LUA PARSE-ERROR RESILIENCE — lua defs are self-contained
               -- (`function X.prototype:m` carries its own qualifier), so torn_by_node:
               -- tear only defs whose OWN subtree holds the error, not everything after
               -- the first error ROW. One invalid-escape string (`"[^\.]+"` at Waterfall-
               -- 1.0.lua:370) otherwise torned ~2000 downstream defs → all its widget
               -- prototypes invisible as call targets. Measured 481 clean defs recovered
               -- corpus-wide (19 error-files) vs 2 genuinely-in-error kept torn. Fixes the
               -- Baggins SetText/Clear harvest conflicts at their real (extraction) root.
-- v57: PROTOTYPE-OOP self-typing (GAP-2) — resolve_self now types self
               -- to the FULL DOTTED owner (`Widget.prototype:Refresh` → `Widget.prototype`,
               -- was truncated to `Widget`) and OVERRIDES a FOREIGN promiscuous self:member
               -- match (all `Waterfall*.prototype:SetText` had landed on the unrelated
               -- `FuBarPlugin:SetText`). Receiver-type beats name-match, gated on the
               -- genuine-object contract (owner owns >=2 colon-methods). MEASURED zero
               -- override on non-dotted owners (1104 already correct) → no regression of
               -- correct self:member; corrects 20 + fills 37 dotted-owner sites.
-- v56: REASSIGNMENT-OVERRIDE (value-flow resolution) — a table slot
               -- `Owner.field` written by >=2 UNCONDITIONAL top-level defs resolves
               -- to the LAST-in-load-order (runtime-effective) def, not the first
               -- separator/name match: the monkey-patch idiom `function T:m … end;
               -- T.m = function … end` calls the reassignment. resolve_reassign,
               -- gated on a new node.top marker (def reaches chunk with no `block`
               -- ancestor). Branch-selected slots (`if X then function k:m … else …`)
               -- have no load-order winner → left as name-matched (no false redirect).
               -- New node field `top`; same-file resolution semantics change.
-- v55: MODULE-ALIAS BINDING-OVER-NAME-MATCH — a call `alias.m` where
               -- alias=require("M") now resolves to M's OWN export m even when a
               -- FOREIGN file's `alias.m = …` (a test mock / monkey-patch of the
               -- imported module) had wrongly won the corpus name-match. resolve_
               -- module_alias corrects a foreign resolution when M's file uniquely
               -- defines m; re-exports (M lacks m) + extensions are untouched.
-- v54: REGISTRY CLASS-OWNER FIX — a register line `local Lib,
               -- oldminor = :NewLibrary("X")` gives both vars start.char 0, so
               -- resolve_registry's leftmost-var tiebreak was a pairs()-order
               -- coin-flip (LibStub("AceConsole-3.0") could resolve to `oldminor`).
               -- Now prefers the CLASS-owner var (owns methods) → correct + stable
               -- retrieve target + ref edge. WoW-only idiom → inert elsewhere.
-- v53: flow rows carry a sparse `rmw` column (read-modify-write LHS
               -- reads `a = a + …` the df contract drops from `use`); reaching_cfg
               -- consumes it so a self-read reaches (flow-precision-gaps #1).
-- v52: STRING-KEYED REGISTRY LINKER (stage 3) — a retrieval keyed
               -- by a string literal (LibStub("X") fn-call form + :GetLibrary/
               -- :GetModule/:GetAddon("X")) resolves to the :NewLibrary/:NewModule/
               -- :NewAddon-registered table (the bound local), SCOPED to the addon
               -- (.toc) so it never crosses the sharing boundary. Keys are folded
               -- literals (const-fold v50). Emits a ref edge + c.registry (~).
               -- INERT on non-WoW corpora (no such idioms) → gate corpora unmoved.
-- v51: ANONYMOUS CALLBACK FNS (df-strangler B) — a JS arrow/
               -- function_expression passed as a call ARGUMENT is now extracted
               -- as its own fn node (synthetic name `<callee>#cb`, NOT in the
               -- name-resolution index). Its body gets its own df/flow and its
               -- inner calls/defs attribute to IT (fn_at) — closing the v49
               -- regression where defs inside nested callbacks were invisible to
               -- df (resolve_local_callable starved → captured fn-value callees
               -- dropped silent instead of refused 'fn-value'). Purely ADDITIVE
               -- (enclosing fns' flow already stopped at the arrow boundary). New
               -- fn nodes on JS corpora; df-parity census recalibrated. PAIRED
               -- with resolve_local_callable now walking the ENCLOSING-fn chain
               -- (a param/local CAPTURED from an outer scope and called inside a
               -- callback is no longer orphaned by the callback's new fn boundary
               -- — stays refused higher-order/fn-value, not silent).
-- v50: CONST-FOLD ladder step 1 — a call argument that is a bare
               -- identifier (argv k='local') is upgraded to a literal (k='lit')
               -- when the name folds to a same-file SET-ONCE scalar-STRING const
               -- (constfold.lua; index built in handle_var, baked into calls
               -- pre-return). String-only + symmetric poisoning = sound; the
               -- register-side registry-key idiom (local MAJOR="X";
               -- LibStub:NewLibrary(MAJOR)) now carries the folded key. argv
               -- content changes (some k='local' → k='lit', v set, cf=true).
-- v49: DF-STRANGLER STEP 6 — df is now a COARSE PROJECTION of
               -- flow, DERIVED at extract (n.df = flow.coarse(fl), no separate
               -- dfreg walk) — the step-4 double build retired. `defr` binder
               -- tags dropped everywhere (fully unconsumed since trace +
               -- extract.plan moved to flow.reaching_cfg): gone from
               -- collect_mentions, the df.fold r0/rdi/rtag columns, and the
               -- store.ingest transplant. The legacy dfreg df survives ONLY
               -- under opts.legacy_df (bench.extract), the parity oracle path.
               -- Extraction output changes (df loses defr, is flow-sourced).
-- v48: SHORT-NAME HONESTY — resolve()'s #name<3 gate now
               -- applies to CROSS-FILE matching only: a 1-2-char callee
               -- with a SAME-FILE def resolves through the same-file tier
               -- (was a SILENT drop — the synjs min.js q3 key witness,
               -- want='silent' flipped to want='to' in the same commit);
               -- free short names stay noise-gated. New same-file edges
               -- on corpora with short-named fns.
-- v47: PARALLEL PARITY — calls mark a rounds-SYNTHESIZED
               -- qualification (c.rtfull) so the parallel audit can null it
               -- with the resolution it rode (a kept one changed relink's
               -- question and minted edges inline never had, nondeterministic
               -- with slice boundaries); the audit also nulls the stale tinf
               -- verdict, the merge carries implements/beans/ctorbinds/
               -- smtclasses (everything after extends had been DROPPED — F1
               -- redirects were silently missing from parallel extracts), and
               -- chunks merge back into CANONICAL fileset order before
               -- audit/relink (worker completion order leaked into resolution).
-- v46: HONESTY PASS (resolve_local_callable) — a bare call whose
               -- callee is a PARAM (higher-order) or a LOCAL df-def of the
               -- enclosing fn no longer drops SILENTLY: a param refuses
               -- ('higher-order'), a local resolves to a unique same-file fn def
               -- (INFERRED — the forward-decl/short-name `nm`/`go` the <3 name
               -- gate blocked; bound-ness not length) else refuses ('fn-value').
-- v45: GENERIC Class<T> RETURN (graph-VM) — a method summary now
               -- carries `retclass` (the arg index of a Class<T> param binding
               -- the return var); the return-type rounds bind `<T> T get(Class<T>)`
               -- from the call's `X.class` literal, so `Services.get(IFoo.class).m()`
               -- types as IFoo::m (→ service-marker gate). argv gains k='class'.
-- v44: SERVICE-MARKER GATE — resolve_interface resolves a call on
               -- a service-locator marker interface (extends ISingletonService/
               -- IMultitonService/IService, the metasfresh Services.get idiom) to
               -- its unique implementer WITHOUT bean-gating (F1 sibling gate).
-- v43: @Qualifier NARROWING — a call's receiver field @Qualifier
               -- bean name rides on c.qualifier + beans carry their explicit
               -- @Service("name"); resolve_interface narrows an AMBIGUOUS
               -- interface (>1 impl) to the named bean impl.
-- v42: INTERFACE→IMPL (F1) — Java `implements`/interface-`extends`
               -- captured to data.implements + @stereotype beans to data.beans;
               -- resolve_interface REDIRECTS an interface-stub call `I::m` to its
               -- unique bean impl `C::m` (SET semantics: >1 or 0 → leave honest).
-- v41: INHERITANCE PATTERN B — `local Sub = setmetatable({},
               -- {__index = Base})` (anonymous first arg, the common subclass
               -- idiom) now emits extends Sub->Base, completing the inheritance
               -- graph (StoreBand/FoldBand->Band etc.). Improves V0/V1/V3 chain
               -- resolution. [[cartograph-linker]] V0 Pattern B.
               -- v40: FRAMEWORK-INVOKED self (V3) — a colon-method M:foo on a
               -- genuine object M (>=2 colon-methods) with NO in-corpus call
               -- site (framework-invoked: Ace3 modules, widget mixins, event
               -- handlers) types self=M by the OO/framework contract, self:member
               -- chain-walked. Fires only where V1's call-site fixpoint hedged;
               -- unique-hit, inferred ~. [[cartograph-linker]] V3.
               -- v39: CONSTRUCTOR RETURN-CLASS (V2 cut 2) — a constructor's
               -- return-class = the class its in-body setmetatable points at
               -- (a setmetatable-extends edge inside the fn's range). Types
               -- `local obj = anyCtor()` from the RETURN, bypassing the `.new`
               -- naming convention. [[cartograph-linker]] V2 cut 2.
               -- v38: CONSTRUCTOR-TYPED LOCALS (V2) — `local obj = C.new(...)`
               -- / `C:new(...)` (C a class) → obj:member resolves through C's
               -- extends chain (data.ctorbinds, single-assignment gated,
               -- inferred ~). Widens V1's receiver typing. [[cartograph-linker]] V2.
               -- v37: SOUND self:member (V1) — `self` (param-0 of a colon-
               -- method) typed by the JOIN of receiver types over the method's
               -- resolved call sites (backward), then self:member resolved
               -- through the extends chain. Hedges when undetermined (any
               -- untypeable call site poisons to hedge) — never the lexical
               -- owner. Bounded fixpoint; inferred (~). [[cartograph-linker]] V1.
               -- v36: LUA INHERITANCE (V0) — `setmetatable(X, {__index = P})`
               -- emits an extends edge X->P (data.extends), so resolve_super
               -- resolves ambiguous inherited `X:m()`/`X.m()` calls to the
               -- ancestor that defines m. resolve_super separator generalized
               -- (:: php/java, :/. lua). The receiver-typing foundation
               -- ([[cartograph-linker]] V0). New inherited-method ref edges.
               -- v35: nvim-plugin REPO SHAPE — a corpus with a `lua/` package
               -- layout resolves `require 'foo.bar'` → lua/foo/bar.lua (marker-
               -- gated). Unblocks module-alias (v34) on self: self's own
               -- `require 'cartograph.X'` now resolve → import edges + binds →
               -- alias.member calls resolve. A v34 cache lacks the lua/ root.
               -- v34: MODULE-ALIAS resolution (receiver-typing rung 1) — a
               -- still-refused `alias.member(...)` where `alias = require('mod')`
               -- (the import edge's bind) now resolves to mod's `member` export,
               -- inferred (~). Lua-only (only lua captures import_bind); shifts
               -- refused↓/ref-edges↑ on lua corpora. A v33 cache lacks it.
               -- v33: FLOW rows carry a control-transfer LABEL (`s.label`) —
               -- break/continue TARGET, goto target, labeled-loop / C-label
               -- DEFINITION. successors resolves labeled break/continue to the
               -- named loop + goto to its label row. Sparse (rare) — folds as a
               -- side map. def/use unchanged (coarse parity intact). v32 lacks it.
               -- v32: FLOW ROWS gain a start COLUMN (`c`, 1-based) — same-line
               -- entities (minified/generated blobs, chained one-liners) become
               -- ordered + jump-locatable by (l,c). Folds as one more column
               -- (u16, auto-u32 for extreme minified lines). A v31 cache lacks it.
               -- v31: FLOW ROWS — eager per-fn fine flow (df-strangler step 4).
               -- Every body_field-lang function node now carries `flow`
               -- ({stmts,params}), folded to a shape-interned columnar store at
               -- ingest. A v30 cache lacks it → re-extract. (df untouched: flow
               -- rides ALONGSIDE, its coarse projection == df, the parity oracle.)
               -- v30: C/C++ BARE-DECLARATION DEFS — a declaration with no
               -- initializer (no init_declarator) now defs its name via the
               -- `declaration` node's own declarator field(s): `int x;`,
               -- `Foo *p;`, multi `int a, b;`, `unique_ptr<T> arr[N];`. A v29
               -- cache miscounts these as uses;
               -- v29: C/C++ POINTER-DECLARATOR DEFS — df def/use now defs the
               -- inner name through pointer_declarator / reference_declarator /
               -- array_declarator (incl nested `**`), instead of miscounting it
               -- as a use (`Type *p = f()` DEFs p). ~20% of cpp declarations;
               -- fixes reaching/write-axis/reorder on cpp. Mirrors flow.du;
               -- a v28 cache miscounts cpp pointer decls;
               -- v28: PURITY INPUTS — fns carry pw (indexes of own params
               -- written through: the lua/js reference-semantics fact) and
               -- use edges carry flds (per-field packed rw+gw, ''=whole-var);
               -- a v27 cache lacks both;
               -- v27: PARAM PREDICATES + scalar argv — use edges carry gp
               -- (±param index: all writes fire only when that param is
               -- truthy/falsy; skip-direction sound), argv classifies
               -- boolean/nil/number literals as k='scalar' (dischargeable
               -- flags); a v26 cache lacks both;
               -- v26: GUARD SUMMARIES — write occurrences classify their
               -- guard (unguarded/guarded/SET-ONCE, AST-hardened conjunct-
               -- sound absence tests + else-arm + or/??= idioms); use edges
               -- carry gw = min over writes; a v25 cache lacks it;
               -- v25: the WRITE AXIS — lua/php use edges carry rw
               -- (1 read / 2 write / 3 both; ABSENT = no classifier ran,
               -- mode unknown); a v24 cache lacks the mode;
               -- v24: type-inferred TIER — graph-VM return-type-resolved
               -- calls/edges carry tinf (the honesty ladder's middle rung,
               -- fold flag bit 4); a v23 cache lacks the distinction;
               -- v23: kwargs classified — argv entries carry kw=<name>
              -- (value classified like a positional; dispatch through
              -- keyword args now visible) and spreads mark k='spread'
              -- (positions after one are unknowable);
              -- v22: js imports see CommonJS require('...') and dynamic
              -- import('...') — node corpora gain their module graph
              -- (a v21 cache lacks the edges);
              -- v21: typed strings v1 — argv distinguishes interpolated
              -- strings (k='lit' means KNOWN; heads become k='concat',
              -- "$var" becomes k='local'), sink-typed calls carry c.strarg
              -- and eval heads ride c.traced;
              -- v20: module nodes carry APERTURE witnesses (eval sites)
              -- and bash resolution refuses namespaced defless calls with
              -- rule='aperture' + witness — a v19 cache lacks both, and
              -- torn-by-node/literal-names (same arc) moved bash graphs;
              -- v19: df def entries carry sparse BINDER TAGS (s.defr —
              -- decl-row of the resolved binder) for shadow-ambiguous
              -- names (scope-model phase 2); a v18 cache lacks them and
              -- trace would silently fall back to name matching;
              -- v18: order-independent resolution — cbarg marks move to a
              -- pre-scan (same-file tiers no longer depend on call order;
              -- ~10 server edges gain confidence) and settled chains keep
              -- their rt provenance (calls carry rt after resolution);
              -- v17: the scope-model arc changed resolution semantics AND
              -- shapes — lexical-first id pass (bound names never cross the
              -- file boundary: cached graphs hold since-removed false use
              -- edges), return-type rounds (+15% java ref edges; calls carry
              -- rt, defs carry ret), shadow hedges (c.hedge; edges capped ~).
              -- A v16 cache would warm-open a silently pre-scope-model graph;
              -- v16: the top-level-statement node kind is `region` (was
              -- `block`; id `file::region@line`) — `block` now names the
              -- browser view you descend a compound statement into;
              -- v15: top-level statement blocks are bounded runs again —
              -- fnDefLines flushing (node identity did not survive iter_matches
              -- vs iter_children, so every file was one giant block);
              -- v14: C/C++ #include <angled> paths resolve too (was quoted-
              -- only) — a project's own headers reached via -Iinclude now
              -- link, so the include tree populates (external system headers
              -- resolve to nothing, as before);
              -- v13: C/C++ header interface extracted — prototypes (decl),
              -- macros (fn-like callable + object consts), struct/union/enum/
              -- typedef (var, ctype); a header browses as its interface;
              -- v12: scheme define/lambda signature is not a call (no
              -- more bogus fn-is-its-own-caller self-edges);
              -- v11: lua top-level GLOBAL assignments are var nodes too
              -- (X = ...), not just `local` — flat globals modules now
              -- populate; multi-assign deduped;
              -- v10: refused calls carry their refusal (rule+candidates);
              -- v9: lua module nodes carry load-time effects;
              -- v8: import edges carry their local binding (bind);
              -- v7: php oo/loaders/torn defs (receiver-aware calls,
              -- PSR-4 suffixes, error-gated indexing);
              -- v6: containers (vue/svelte) + js/ts one resolution family;
              -- v5: any stamped source (manifest carries provider);
              -- v4: per-file shards; v3: binary codec; v2: data.names

-- The codec is the cache's speed floor. string.buffer (LuaJIT) is
-- near-memcpy; vim.mpack is the fallback. Either way binary-safe (the
-- \31-packed name index rides untouched) and faithful to Lua tables —
-- no vim.NIL artifacts. A file written by one codec and read by a
-- build with the other simply misses (decode fails -> cold extract).
local has_sb, sb = pcall(require, 'string.buffer')

function M.encode(t)
    return has_sb and sb.encode(t) or vim.mpack.encode(t)
end

function M.decode(s)
    if has_sb then
        local ok, v = pcall(sb.decode, s)
        if ok then return v end
    end
    local ok, v = pcall(vim.mpack.decode, s)
    if ok then return v end
    return nil
end

--- WHERE GRAPH CACHES LIVE: stdpath('cache')/cartograph, or CARTOGRAPH_GRAPH_CACHE_DIR when set (CART-2299).
--- tests/run.sh sets it to a directory under the suite's throwaway state home: every spec cache.save()s fixture roots
--- under vim.fn.tempname(), and with the real base 80,241 such dirs had accumulated in the user's cache home since
--- 2026-07-24 (~2,000 a day; wiped only when a spec passed). An environment variable, not a module setting, because
--- specs spawn fresh nvim processes (a worker, a reopen in a fresh process) that must find the same caches.
function M.base()
    local d = vim.env.CARTOGRAPH_GRAPH_CACHE_DIR
    if d and d ~= '' then return d end
    return vim.fn.stdpath('cache') .. '/cartograph'
end

--- Cache directory for a project root (root normalized like extract
--- does). Layout: <dir>/manifest.bin + <dir>/<file-key>.bin shards.
function M.path(root)
    local base = M.base()
    vim.fn.mkdir(base, 'p')
    if root:match('^%w+://') then
        -- URI roots (mcp://pg) are stable identities, not paths
        root = root:gsub('/+$', '')
    else
        root = vim.fn.fnamemodify(vim.fn.expand(root), ':p'):gsub('/+$', '')
    end
    return base .. '/' .. root:gsub('[/\\:]', '%%') .. '.d', root
end

--- Remove a root's cache entirely (shards, manifest, legacy flat files).
function M.wipe(root)
    local dir = M.path(root)
    vim.fn.delete(dir, 'rf')
    for _, ext in ipairs({ '.bin', '.meta', '.json' }) do
        vim.fn.delete((dir:gsub('%.d$', ext)))
    end
end

local function fkey(rel)
    return rel:gsub('[/\\:]', '%%') .. '.bin'
end

local function file_of(id)
    return id:match('^(.-)::') or id
end

local function read_decoded(file)
    local fd = io.open(file, 'rb')
    if not fd then return nil end
    local txt = fd:read('a')
    fd:close()
    return M.decode(txt)
end

local function write_encoded(file, t)
    local fd = io.open(file, 'wb')
    if not fd then return false end
    local bytes = M.encode(t)
    fd:write(bytes)
    fd:close()
    return #bytes
end

-- the manifest is the COMMIT POINT: written to a temp file and renamed
-- into place, so a crash mid-write can only ever leave the old one
local function write_manifest(dir, m)
    local tmp = dir .. '/manifest.tmp'
    if not write_encoded(tmp, m) then return false end
    return pcall(vim.uv.fs_rename, tmp, dir .. '/manifest.bin')
end

-- The active L2 profile IDENTITY for a root: (name, artifact-stamp). Derived the
-- SAME way extraction derives it — shapes.profile_for's bounded ancestor walk
-- (UP-direction, [[cartograph-repo-shapes]]) — so read_manifest can detect when a
-- cached graph's resolution no longer matches: the shape/registry now activates a
-- DIFFERENT profile (or none), or the profile ARTIFACT was edited (stamp changes).
-- Lazy pcall-require (shapes needs only config; no cache cycle). nil,nil = no
-- profile (the common case — most roots), which matches a profileless manifest.
-- ★ BOUNDARIES (CART-2108): the identity is the root's boundary model's. A TRIVIAL root (no build marker below adds
-- a profile — 73 of 75 measured roots) answers exactly the old (name, stamp) and no key, so its manifest and its
-- cache validity are byte-identical; a POLYGLOT root answers (summary, joined stamps, canonical key) and the key is
-- gated too — a marker added or removed below, or a runtime's artifact edited, is a clean miss
-- (`tp`: the stack the graph is read through — the profile is detected in THAT world, as the extraction detected it:
-- CART-2284. The manifest's recorded transport, which CART-2285's gate has already matched to the request.)
-- (`g`: the graph or manifest — its transport, and for a declared ROSTER its roots, whose packages are its boundaries:
-- the identity is re-derived exactly as the extraction derived it, CART-2295)
local function profile_id(nroot, g)
    local ok_b, bnd = pcall(require, 'cartograph.boundary')
    if not ok_b then return nil, nil, nil end
    return bnd.identity(nroot, g.transport, g.roster, g.roots)
end

--- Was this graph built with a PROFILE OVERRIDE (CART-0217)? True when what the
--- graph records differs from what the root's shape would activate now.
---
--- Such a graph MUST NOT be persisted. read_manifest's gate compares a manifest's
--- profile against the shape-derived one, so an overridden graph could never be
--- served warm anyway — but it would still be WRITTEN, overwriting the shape-derived
--- cache and forcing the next ordinary open to re-extract cold. Refusing the write
--- is what stops an override from poisoning the default path.
---
--- It consults the SAME profile_id the read gate does, deliberately: two functions
--- deciding profile identity by different means is how the stamping gap arose in the
--- first place. Nothing has to be threaded here — the graph already records what it
--- was built with. Shared by BOTH save paths, because a guard on one of two is a
--- guard that will be forgotten.
local function profile_overridden(data)
    local _, nroot = M.path(data.root)
    return data.profile ~= (select(1, profile_id(nroot, data)))
end

--- Every DECLARATIVE ARTIFACT the graph's resolution consulted, as one key. No
--- longer composed by hand here: each artifact kind registers itself with
--- validity.contribute at load time and this folds whatever registered, so a new
--- kind enters the key with NO edit in this file. That is the recurrence guard —
--- the ecosystem spec once began shaping resolution while this summed only file
--- stamps, VERSION and the profile, and every warm cache went confidently stale.
--- The requires are what pull those registrations in; without them a contributor
--- declared in a module nobody loaded would silently not contribute.
-- ★ THE ENGINE IS AN ARTIFACT TOO (CART-1449): a graph is what THIS code extracted, so the content stamp of the loaded
-- engine (lua/cartograph, pinned per process: 427 files, ~96 ms once) is part of every key. Before, only the hand-bumped
-- VERSION stood for the code — an extractor edit without a bump served graphs the OLD code extracted (unchanged files
-- from the cache, changed ones from the new code, spliced), which is why ab-equivalence needed isolated homes. VERSION
-- stays as the format number; this makes a forgotten bump harmless.
local ENGINE = vim.fn.fnamemodify(debug.getinfo(1, 'S').source:sub(2), ':p:h')
require('cartograph.validity').contribute('engine', function ()
    return (require('cartograph.stampcache').loaded_tree(ENGINE))
end)

local function artifact_key()
    pcall(require, 'cartograph.spec.profile')
    pcall(require, 'cartograph.spec.ecosystem')
    pcall(require, 'cartograph.parserid') -- the nvim + parser builds (a grammar change moves the graph)
    return require('cartograph.validity').artifact_key()
end

-- exposed for the spec (the `_field` convention), and CONSUMED through M so the
-- seam is live: a test that swaps this must actually change what validity computes,
-- or it proves nothing. A stamp nobody composes is not invalidation.
M._artifact_key = artifact_key

local function read_manifest(root)
    local dir, nroot = M.path(root)
    local m = read_decoded(dir .. '/manifest.bin')
    if type(m) == 'table' and m.version == M.VERSION and m.root == nroot
        and type(m.stamps) == 'table' then
        -- PROFILE IDENTITY gate: the profile the root activates NOW (name + artifact
        -- stamp) must equal what this cache was built with, else its minted/disposed
        -- resolution is stale ([[cartograph-repo-shapes]] stamping gap). A mismatch
        -- = a clean cache miss → cold re-extract. Profileless roots: nil == nil.
        local cur_prof, cur_stamp, cur_bounds = profile_id(nroot, m)
        -- (a POLYGLOT root on both sides whose boundaries changed is not a whole miss: boundary phase 2, CART-2132 — the
        -- files whose profile changed re-extract warm. The stale manifest rides as a THIRD value, only after every other
        -- gate below passed; a non-nil FIRST value still means "fully valid" to every caller)
        local rebound = false
        if m.profile ~= cur_prof or m.profile_stamp ~= cur_stamp or m.boundaries ~= cur_bounds then
            if not (m.boundaries and cur_bounds and type(m.profiles) == 'table') then return nil, dir end
            rebound = true
        end
        -- ECOSYSTEM IDENTITY, same gate for the same reason: package-layout rules
        -- (identity, manifest name, precedence) shape resolution too. An OLD
        -- manifest carries no field here, so nil ~= the current stamp and it
        -- invalidates once — correct, and no VERSION bump: extraction output is
        -- unchanged, only what counts as still-valid.
        if m.ecosystem_stamp ~= M._artifact_key() then
            return nil, dir
        end
        -- LUA DIALECT IDENTITY: `.luarc.json` / `.luacheckrc` / the profile decide how `global` parses, so a changed
        -- declaration is a clean miss. An old manifest records none: it was built with the pre-5.5 reading, which
        -- is also what an undeclared root resolves to now, so it stays valid.
        local ok_ld, ld = pcall(require, 'cartograph.luadialect')
        if ok_ld then
            local recorded = type(m.lua_dialect) == 'table' and m.lua_dialect.version or nil
            if recorded ~= (ld.resolve(nroot)) then return nil, dir end
        end
        if rebound then return nil, dir, m end
        return m, dir
    end
    return nil, dir
end

-- df/flow are folded to ONE shared columnar store, referenced by every node
-- (node._df / node._flow = the same store table). Serializing that per node would
-- DUPLICATE the whole store into every shard — string.buffer.encode does not dedup
-- shared table refs — which blew the cache to multi-GB (14 GB on libs) and OOM'd on
-- save. So at the DISK boundary we reconstruct the raw, per-file-LOCAL df/flow record
-- (df.get / flow.record, byte-identical to what extraction produced) and drop the
-- folded fields: shards stay raw + compact + per-file, exactly the pre-fold cache shape,
-- and dual-mode df/flow accessors read them straight back (fold re-runs at ingest,
-- idempotent). This mirrors `at` (folded at ingest, raw on disk) — df/flow were the one
-- fold that reached the save path. The in-memory graph keeps its folded store: to_raw
-- COPIES a folded node, never mutates the live one.
local FOLDED_FIELDS = { '_df', '_df0', '_dfn', '_dfi0', '_dfin',
    '_flow', '_flow0', '_flown', '_flowp0', '_flowpn' }
local function to_raw(n)
    if not (n._df or n._flow) then return n end -- already raw (un-ingested / refresh nodes)
    local out = {}
    for k, v in pairs(n) do out[k] = v end
    if n._df then out.df = dfmod.get(n) end
    if n._flow then out.flow = flowmod.record(n) end
    for _, k in ipairs(FOLDED_FIELDS) do out[k] = nil end
    return out
end

-- bucket a graph into per-file shard tables (nil want = all files)
--- THE RESOLVER INPUTS, and which shape each one is (CART-0674, CART-0715).
---
--- Every field the RESOLVE_PASSES table (providers/treesitter.lua) reads off
--- `x.data`. They were treated as scratch — each is produced during extraction and
--- consumed by a pass that runs before the save — so the cache carried NONE of
--- them, and `relink` on a warm graph ran those passes against nothing.
---
--- MEASURED, cold-clear-relink vs warm-clear-relink (same driver both sides, so the
--- only variable is which inputs survived):
---   zig/src   65,261 -> 55,230 resolved, -10,031 (-15.4%). prov `stdlib` 9,982 -> 0
---             and `field_chain` 49 -> 0 — A WHOLE PASS GOES SILENT, not degraded.
---   discourse/app/models  11,599 -> 11,403. prov `ruby_ancestors` 198 -> 0, with
---             `stdlib` +2 because a later pass picks up what the silent one dropped.
---
--- ⚠ WHY NO ORACLE CAUGHT IT. The matrix `cache` column asserts cold == warm over
--- the GRAPH, and the graph was already resolved when it was written; a vanished
--- INPUT is invisible to an output comparison until something re-derives from it.
--- tools/resolveparity.lua does relink and diff, but always on a COLD graph, so the
--- round trip is precisely its blind spot.
---
--- THIS IS THE THIRD SURFACE OF ONE DEFECT: the PARALLEL MERGE lost the same family
--- once (see v42's note below — "everything after extends had been DROPPED"), because
--- parallel.lua relinks its accumulator. Every place a graph is RECONSTITUTED has to
--- carry these; the merge learned it, the cache had not.
---
--- SHAPES. `by_file` = a map already keyed by file (the `names` pattern:
--- ctorbinds[file], fieldalias[file], …). `rows` = a flat list whose rows carry
--- `.file`. Both shard per FILE, so a changed file re-extracts its own and nothing
--- goes stale across a partial refresh — which is also why the manifest is the wrong
--- home: a dirty save writes the manifest from a `data` whose field holds only the
--- dirty files' rows, and would drop the rest.
---
--- NOT HERE, DELIBERATELY:
---   edges/root    already persisted
---   beans         keyed by CLASS NAME with no file, and minted only inside the
---                 iface_query arm — so its children are a subset of implements'
---                 children by construction. It rides the implements row.
---   selft_seed    NOT a gap. store.lua sets it per call and clears it immediately
---                 ("never persist a resolution input onto the graph"); it is a
---                 transient over the self-type map, which has its own channel
---                 (save_selft / load_selft). Persisting it would be a second copy.
M.RESOLVER_INPUTS = {
    -- ★ regobs IS AN INGEST/LIVENESS INPUT, NOT A RESOLVER INPUT — it never
    -- reaches a resolve pass. It lives here because this registry is what
    -- SHARDS a per-file side table into the cache, and that lifecycle is
    -- exactly the one it needs; a second registry for one field would be a
    -- second place to forget something (CART-0717 is what forgetting costs).
    regobs     = 'rows',    -- (CART-0722) {file, anno}: annotations this corpus
                            -- is OBSERVED to read reflectively in a file that
                            -- also invokes reflectively
    implements = 'rows',    -- + data.beans, carried on the row
    extends    = 'rows',
    extends_ext = 'rows', -- (CART-2326) a supertype clause the class rules do not key (java package-qualified): { child, written, file }
    fieldtypes = 'rows',
    typealiases = 'rows', -- (CART-2114) cpp typedef / using: { alias, target, ptr, file }
    -- (CART-0697) java: the class names a field's type refers to (generics, arrays): { typename, field, refs, file }.
    -- Not read by a resolve pass — it rides this registry for its lifecycle (per-file shard, refresh splice)
    typerefs = 'rows',
    ruby_anc   = 'rows',
    ctorbinds  = 'by_file',
    fieldalias = 'by_file',
    ruby_ctor  = 'by_file',
    smtclasses = 'by_file',
    stdaliases = 'by_file',
    classnames = 'by_file', -- (CART-0735) php: a file's namespace + `use` aliases, read by the class veto
}

local function build_shards(data, want)
    -- ── SESSION-LIVE STATE IS NEVER PERSISTED, AND BOTH HALVES ARE ENFORCED
    -- HERE (CART-0832). Two different things are ephemeral and only one of them
    -- is a node:
    --
    -- (a) SYNTHETIC NODES minted by a post-pass adapter, which re-derive on the
    --     next open. SEVEN families now: sql · db · dj · sf · an · pb · k8.
    --     ⚠ THIS LIST NAMED FOUR OF THEM AND THE OTHER THREE SURVIVED BY AN
    --     ACCIDENT — kb `synthetic-var-node-families` recorded it: yaml, twig
    --     and .proto files carry no STAMP, so `shards[n.file]` is nil and the
    --     node is dropped for an unrelated reason. That accident holds only
    --     while those extensions stay unclaimed by a spec; the day a proto or
    --     yaml SPEC ships (dec/41 records exactly when that becomes right), the
    --     stamp appears and the promise breaks silently. Named, now.
    local synth, synthe = {}, {}
    for _, n in ipairs(data.nodes) do
        if n.id:sub(1, 5) == 'sql::' or n.unparsed
            or n.db or n.dj or n.sf or n.an or n.pb or n.k8 then
            synth[n.id] = true
            -- (an UNPARSED module's node rides the manifest and is re-synthesized at load, but an edge INTO it is
            -- extraction data of the importing file that nothing re-derives: `utils.js -> regexes.js` (a bundle by line
            -- length) was dropped by a cold save and missing from every warm open, CART-2133. Only the re-deriving
            -- families' edges are session-live)
            if not n.unparsed then synthe[n.id] = true end
        end
    end
    -- (b) ⚠⚠ A RUNTIME OBSERVATION, which is a FLAG ON AN ORDINARY EDGE and so
    -- is caught by none of the above. `confirm.lua` states the contract — "a
    -- session-live OVERLAY on the edges, NEVER FOLDED OR CACHED" — and it was
    -- not enforced: an observed `ref` edge between two real source nodes is not
    -- synthetic by any test here, so `conf` rode it into the shard and came back
    -- in the next session. MEASURED on jquery: an edge went matched ->
    -- confirmed under confirm.apply, was saved, and reloaded as `confirmed`
    -- with nothing having observed anything.
    -- ★ AND IT IS THE WORST RUNG TO LEAK: `confirmed` is the TOP of the ladder,
    -- above `proven`, so a stale flag does not degrade an answer — it PROMOTES
    -- one. It also propagates past this file, because `tier.of` reads the flag,
    -- so a fold built from cached data packs rank `confirmed` — and fold.lua:48
    -- reserves a bit to keep runtime-confirmed OUT, which the cache was handing
    -- in through the front door.
    -- ⚠ COPY-ON-WRITE, NEVER IN PLACE. `s.edges[…] = e` stores the LIVE table by
    -- reference, so clearing the field here would destroy the session's own
    -- overlay — the graph the user is looking at. A record carrying no
    -- ephemeral field is passed through untouched, so the common path allocates
    -- nothing.
    local EPHEMERAL = { conf = true }
    local function no_live(rec)
        for k in pairs(EPHEMERAL) do
            if rec[k] ~= nil then
                local copy = {}
                for kk, vv in pairs(rec) do copy[kk] = vv end
                for kk in pairs(EPHEMERAL) do copy[kk] = nil end
                return copy
            end
        end
        return rec
    end
    local shards = {}
    for f in pairs(want) do
        shards[f] = { nodes = {}, edges = {}, calls = {},
            stamp = data.stamps[f],
            names = data.names and data.names[f] or nil }
    end
    -- node/edge proxies (nodecols/edgecols flag-on, post-ingest) materialize to
    -- plain records first, same as calls below — pairs() over a proxy yields its
    -- __cc backing (column closures), unserializable. No-op for real records.
    for _, n0 in ipairs(data.nodes) do
        -- __cc proxy → plain record; folded df/flow → raw per-file record (to_raw)
        local n = to_raw(rawget(n0, '__cc') and callrec.record(n0) or n0)
        local s = not synth[n.id] and shards[n.file]
        if s then s.nodes[#s.nodes + 1] = n end
    end
    for _, e0 in ipairs(data.edges) do
        local e = rawget(e0, '__cc') and callrec.record(e0) or e0
        if not (synthe[e.from] or synthe[e.to]) then
            local s = shards[file_of(e.from)]
            if s then s.edges[#s.edges + 1] = no_live(e) end
        end
    end
    for _, c0 in ipairs(data.calls or {}) do
        -- a callcols proxy row (flag-on, post-ingest) cannot be packed directly:
        -- pairs() over it yields its __cc backing (column closures) → unserializable.
        -- Materialize it to a plain record first (no-op for a real record).
        local c = rawget(c0, '__cc') and callrec.record(c0) or c0
        local s = shards[c.file]
        -- confirm.apply stamps `conf` on the CALL as well as the edge
        -- (confirm.lua:52-56), so the call side needs the same strip
        if s then s.calls[#s.calls + 1] = no_live(c) end
    end
    -- RESOLVER INPUTS: see RESOLVER_INPUTS above.
    for f, s in pairs(shards) do
        for field, shape in pairs(M.RESOLVER_INPUTS) do
            if shape == 'by_file' then s[field] = data[field] and data[field][f] or nil end
        end
    end
    for field, shape in pairs(M.RESOLVER_INPUTS) do
        if shape == 'rows' then
            for _, r in ipairs(data[field] or {}) do
                local s = r.file and shards[r.file]
                if s then
                    local l = s[field]; if not l then l = {}; s[field] = l end
                    l[#l + 1] = r
                end
            end
        end
    end
    -- BEANS RIDE THE implements ROW. data.beans is keyed by CLASS NAME with no
    -- file, so it cannot be sharded directly — but it is minted ONLY inside the
    -- iface_query arm, so its children are a subset of data.implements' children
    -- by construction and the join is already there. Carried, not duplicated.
    if data.beans then
        for _, r in ipairs(data.implements or {}) do
            local s = r.file and shards[r.file]
            if s and data.beans[r.child] ~= nil then r.bean = data.beans[r.child] end
        end
    end
    for _, s in pairs(shards) do pack_calls(s) end -- calls → segment + residual
    return shards
end

local function manifest_of(data, sizes)
    -- profile identity: name + artifact stamp (computed here from the name, so a
    -- producer only has to set data.profile). read_manifest re-derives the CURRENT
    -- identity for the root and invalidates on mismatch. packs are persisted so a
    -- warm-loaded graph carries them into a later refresh's relink (they were lost).
    local profile_stamp, boundaries
    if data.profiles then
        -- a POLYGLOT graph (CART-2108): the identity of the boundaries it was built with — the SAME function the read
        -- gate derives the current one with, over the recorded structure
        local bnd = require 'cartograph.boundary'
        local _
        _, profile_stamp, boundaries = bnd.identity_of(bnd.from_data(data.profiles))
    elseif data.profile then
        local ok, profmod = pcall(require, 'cartograph.spec.profile')
        profile_stamp = ok and profmod.stamp_of and profmod.stamp_of(data.profile) or nil
    end
    -- MINTED EXTERNALS (CART-0245): stdlib symbols minted during resolution live in a
    -- pseudo-file named for the profile (`zig-std`), which has no STAMP — so `want` never
    -- contains it, build_shards makes no shard for it, and all 360 of zig's std nodes were
    -- dropped on save while the 4122 edges INTO them were kept. A warm graph was not merely
    -- thinner: it carried 4122 DANGLING edge targets, and validate does not check
    -- referential integrity, so nothing said so.
    --
    -- THE MANIFEST IS THE RIGHT HOME, not a shard: shards are enumerated from
    -- `m.stamps`, and faking a stamp for a pseudo-file would put a non-file into the
    -- validity-key set every consumer reads for staleness. The precedent is already here —
    -- bundle/unparsed modules ride the manifest and are synthesized at load
    -- (synth_unparsed). And the VALIDITY KEY needs no invention: this manifest already
    -- carries profile + profile_stamp, and read_manifest invalidates the whole cache when
    -- the profile identity changes, which is exactly when a minted set would go stale.
    local minted
    for _, n in ipairs(data.nodes or {}) do
        if n.external and not (data.stamps or {})[n.file] then
            minted = minted or {}
            minted[#minted + 1] = { id = n.id, name = n.name, kind = n.kind,
                file = n.file, ret = n.ret, sig = n.sig }
        end
    end
    return { version = M.VERSION, root = data.root, schema = data.schema,
        minted = minted, -- see above; nil when the graph has none
        provider = data.provider, -- which source: dispatch key for diff/refresh
        ecosystem_stamp = M._artifact_key(), -- layout rules feed resolution
        stamps = data.stamps, unparsed = data.unparsed,
        capabilities = data.capabilities, no_parser = data.no_parser,
        packs = data.packs, profile = data.profile, profile_stamp = profile_stamp,
        -- (polyglot only, CART-2108: the canonical key the gate compares, and the structure a warm relink reads; both
        -- nil on a trivial root, so its manifest is unchanged)
        boundaries = boundaries, profiles = data.profiles,
        -- per-TREE parse decisions a warm graph must keep: what `.h` meant (CART-0410; before this the manifest
        -- dropped it and a warm graph re-parsed headers as C) and the Lua dialect (luadialect.lua)
        h_lang = data.h_lang, lua_dialect = data.lua_dialect,
        pos_base = data.pos_base, -- the declared position base travels with the graph (CART-2086)
        -- the stack the graph reads through (an archive, a mods dir): a warm open diffs and reads through it too — never an
        -- OVERLAY's in-memory texts (source.persistable, CART-2282)
        transport = require('cartograph.source').persistable(data.transport),
        -- a ROSTER corpus (a mods dir of zips): its label -> base map and the recipe that re-derives it. Its root is a
        -- `<scheme>://` URI that no walk can list, so without these a warm diff saw every file as deleted (CART-2293)
        roots = data.roots, roster = data.roster,
        -- INDEX-ONLY marker ([[cartograph-thin-index]] warm serving): a thin cache
        -- (defs only, no call graph) MUST stay marked across the round-trip so a warm
        -- reopen still reports is_index_only() — else the honesty guards (LSP caps
        -- withheld, whole-graph verbs refused) silently lapse. Full caches lack it (nil).
        index_only = data.index_only,
        sizes = sizes } -- per-shard byte lengths: truncation detector
end

-- ── THE SELF-TYPE MAP, as a persisted side file ─────────────────────────────
-- ([[cartograph-merging-strategies]], the calls half.) resolve_self's map is derived
-- from RESOLVED CALLS, so a cold thin index cannot compute one — persisting a
-- whole-graph map is the ONLY way a demand open can have it, which makes this
-- load-bearing rather than an optimisation.
--
-- A SIDE FILE, not a manifest field: the manifest is read on EVERY open and is the
-- commit point, while this map reaches 360 KB (wow). Paying that read when nothing
-- will ask for the map taxes the common path; lazily loaded, it costs nothing until a
-- materialization asks.
--
-- VALIDITY IS A STAMP DIGEST, not the cache version alone. The map names method ids
-- and classes from one corpus STATE; if a file changed, a stale map types against
-- classes that may have moved or gone — worse than no map, since it yields confident
-- wrong receivers instead of an honest refusal. The digest covers the exact stamp set
-- the map was derived from, and any drift discards it.
local SELFT_FILE = 'selft.bin'

local function stamp_digest(stamps)
    local fs = {}
    for f in pairs(stamps or {}) do fs[#fs + 1] = f end
    table.sort(fs)
    local parts = {}
    for i = 1, #fs do
        local s = stamps[fs[i]]
        parts[#parts + 1] = fs[i] .. '\31' .. (type(s) == 'table'
            and ((s.mtime or '?') .. ':' .. (s.size or '?')) or tostring(s))
    end
    return vim.fn.sha256(table.concat(parts, '\30'))
end

--- Persist a whole-graph self-type map for `root`. No-op without a map or stamps.
--- The flat form encodes a poisoned entry as `false` and a typed one as a SORTED class
--- array, so the blob is deterministic — a set's pairs() order is not.
function M.save_selft(root, map, stamps)
    if require('cartograph.config').cache == false then return false end
    if not (root and map and next(map) and stamps and next(stamps)) then return false end
    local flat = {}
    for id, v in pairs(map) do
        if v == false then flat[id] = false
        else
            local a = {}
            for c in pairs(v) do a[#a + 1] = c end
            table.sort(a)
            flat[id] = a
        end
    end
    local dir = M.path(root)
    vim.fn.mkdir(dir, 'p')
    local blob = vim.mpack.encode({ version = M.VERSION,
        digest = stamp_digest(stamps), map = flat })
    -- the manifest's temp-then-rename discipline, for the same reason: a half-written
    -- map must never be readable, because a truncated one decodes into a PARTIAL map,
    -- which is exactly the unsound input this artifact exists to prevent
    local tmp = dir .. '/selft.tmp'
    local fd = io.open(tmp, 'wb')
    if not fd then return false end
    fd:write(blob)
    fd:close()
    return (pcall(vim.uv.fs_rename, tmp, dir .. '/' .. SELFT_FILE)) and true or false
end

--- Load it back, or nil when absent / from another cache version / derived from a
--- different corpus state. Rehydrates class arrays into sets, the shape resolve_self
--- seeds from.
function M.load_selft(root, stamps)
    local rec = read_decoded(M.path(root) .. '/' .. SELFT_FILE)
    if type(rec) ~= 'table' or rec.version ~= M.VERSION or type(rec.map) ~= 'table' then
        return nil
    end
    if rec.digest ~= stamp_digest(stamps) then return nil end -- the corpus moved
    local out = {}
    for id, v in pairs(rec.map) do
        if v == false then out[id] = false
        else
            local s = {}
            for _, c in ipairs(v) do s[c] = true end
            out[id] = s
        end
    end
    return out
end

--- Sweep shard files the manifest no longer references. Deletion is a
--- TOMBSTONE BY OMISSION: load() reads only manifest-referenced shards,
--- so garbage is inert — reclaiming it is never on the hot path.
--- Deferred by default; { sync = true } runs now and returns the count.
M._gc_pending = {}
function M.gc(root, opts)
    local function sweep()
        M._gc_pending[root] = nil
        local m, dir = read_manifest(root)
        if not m then return 0 end
        -- the self-type map is manifest-INDEPENDENT: it must outlive a thin re-save,
        -- which is the entire point, since a partial graph never produces one. So the
        -- sweep must not read "unreferenced" as "garbage" for this file.
        local keep = { ['manifest.bin'] = true, ['manifest.tmp'] = true,
            [SELFT_FILE] = true, ['selft.tmp'] = true }
        for f in pairs(m.stamps) do keep[fkey(f)] = true end
        local removed = 0
        local it = vim.uv.fs_scandir(dir)
        while it do
            local name = vim.uv.fs_scandir_next(it)
            if not name then break end
            if not keep[name] then
                vim.fn.delete(dir .. '/' .. name)
                removed = removed + 1
            end
        end
        return removed
    end
    if opts and opts.sync then return sweep() end
    if M._gc_pending[root] then return end
    M._gc_pending[root] = true
    vim.defer_fn(sweep, 2000)
end

--- Persist a raw graph, synchronously. `dirty` (list of rels) limits the
--- write to those files' shards — the caller owes an HONEST account of
--- every file whose contribution changed (splice reports one); nil
--- writes everything. Deletions need no unlink: the manifest omits them
--- (tombstone), gc reclaims the files later. Post-pass artifacts are
--- stripped because they re-derive — but WHICH ones is `build_shards`'s
--- own list, not a category: it drops the `sql::` id prefix, `unparsed`
--- (frontier landings), `db` (dblink tables) and `dj` (django routes).
--- Symfony (`sf`) and ansible (`an`) nodes promise the same thing at
--- symfony.lua:16 / ansible.lua:19 and are NOT in that list; what keeps
--- the promise for them today is the file-header invariant instead —
--- only RAW graphs are cached, so every save runs before the adapters
--- attach. Latent trap, not a live bug: see kb `synthetic-var-node-
--- families`. Unparsed bundle modules live in the manifest and are
--- synthesized at load.
-- ★ ONLY A RAW GRAPH IS PERSISTED (CART-1449). Ingest FOLDS argv (one global column store, each call an offset into it)
-- and ranges (`at`: each range an index into a module-level store) — a contract every save path keeps by encoding
-- BEFORE ingest (at.lua, df.lua). Saved after, every call wrote the WHOLE argv store into its shard (`_av`: 977 copies
-- of ~1.9 MB in erlterms.lua's shard alone — 18 GB written for lua/, a 9-minute save on a 97%-full disk) and every
-- range an index into a store the cache never writes. Refused by name instead: save the graph before store.ingest.
local function folded(data)
    if data._argvcol or data._atcol then
        return 'the graph is FOLDED (store.ingest ran: argv and ranges are indices into in-memory stores) — save it before ingest'
    end
    return nil
end
M._folded = folded

-- ★ AN OVERLAY WORLD IS NOT THE ROOT'S (CART-2285): a graph whose transport holds an overlay layer (a world.edit
-- overlay, a what-if extraction) was derived from in-memory texts. Saved under the root it would evict the tree's
-- cache for a world nobody can reopen — the next open re-extracts those files from disk anyway. Refused, by name,
-- as txn.apply refuses a virtual graph.
local function virtual(data)
    if data.virtual then return 'the graph is a VIRTUAL world (world.edit overlay), not the tree' end
    for _, layer in ipairs(data.transport or {}) do
        if layer.kind == 'overlay' then return 'the graph was read through an OVERLAY (in-memory texts), not the tree' end
    end
end
M._virtual = virtual

function M.save(data, dirty)
    if require('cartograph.config').cache == false then return end
    -- persistable <=> stamps: the source supplied wire-free validity
    -- keys, whatever it is. Samples (no stamps) never persist.
    if not (data and data.provider and data.stamps) then return end
    local fwhy = folded(data) or virtual(data)
    if fwhy then vim.notify('cartograph: cache.save refused — ' .. fwhy, vim.log.levels.WARN); return nil, fwhy end
    if profile_overridden(data) then return end -- CART-0217: see profile_overridden
    local dir = M.path(data.root)
    vim.fn.mkdir(dir, 'p')
    M._bg_cancel(data.root) -- a sync save supersedes an in-flight one

    local want = {}
    if dirty then
        for _, f in ipairs(dirty) do
            if data.stamps[f] then want[f] = true end
        end
    else
        for f in pairs(data.stamps) do want[f] = true end
    end
    -- sizes for untouched shards carry over from the previous manifest
    local old = dirty and (read_manifest(data.root) or read_decoded(M.path(data.root) .. '/manifest.bin')) or nil
    if type(old) ~= 'table' then old = nil end
    local sizes = {}
    for f in pairs(data.stamps) do
        sizes[f] = old and old.sizes and old.sizes[f] or nil
    end
    for f, s in pairs(build_shards(data, want)) do
        local n = write_encoded(dir .. '/' .. fkey(f), s)
        if not n then
            return vim.notify('cartograph: cannot write cache shard for ' .. f,
                vim.log.levels.WARN)
        end
        sizes[f] = n
    end
    -- the SELF-TYPE MAP, before the manifest and only from a WHOLE graph: a partial
    -- graph's map is the unsound one this artifact exists to displace, so a thin save
    -- must leave any existing map untouched rather than overwrite it with its own.
    if not data.index_only then
        local st = package.loaded['cartograph.store']
        local map = st and st.selft_map and st.selft_map()
        if map then M.save_selft(data.root, map, data.stamps) end
    end
    -- manifest LAST: the commit point (any skew re-splices at next diff)
    write_manifest(dir, manifest_of(data, sizes))
    M.gc(data.root)
end

-- Background full save: ENCODE NOW (immutable strings — post-passes may
-- mutate the live graph the moment we return, encoded bytes can't lie),
-- write on a timer, manifest last. Cancelling (a newer save for the same
-- root) simply never writes the manifest: the old one stands, and any
-- shard file already overwritten re-splices at the next diff — the
-- commit-point discipline makes partial background work harmless.
M._bg = {}
function M._bg_cancel(root)
    local t = M._bg[root]
    if t then
        M._bg[root] = nil
        pcall(function () t:stop(); t:close() end)
    end
end

function M.saving(root)
    local _, nroot = M.path(root)
    return M._bg[nroot] ~= nil
end

function M.save_bg(data)
    if require('cartograph.config').cache == false then return end
    if not (data and data.provider and data.stamps) then return end
    local fwhy = folded(data) or virtual(data)
    if fwhy then vim.notify('cartograph: cache.save_bg refused — ' .. fwhy, vim.log.levels.WARN); return nil, fwhy end
    if profile_overridden(data) then return end -- CART-0217: see profile_overridden
    local dir = M.path(data.root)
    vim.fn.mkdir(dir, 'p')
    M._bg_cancel(data.root)

    local want = {}
    for f in pairs(data.stamps) do want[f] = true end
    local jobs, sizes = {}, {}
    for f, s in pairs(build_shards(data, want)) do
        local bytes = M.encode(s)
        jobs[#jobs + 1] = { file = dir .. '/' .. fkey(f), bytes = bytes }
        sizes[f] = #bytes
    end
    local manifest = manifest_of(data, sizes)

    local i, root = 1, data.root
    local timer = vim.uv.new_timer()
    M._bg[root] = timer
    timer:start(0, 15, vim.schedule_wrap(function ()
        if M._bg[root] ~= timer then return end -- superseded
        local stop = math.min(i + 255, #jobs)
        while i <= stop do
            local fd = io.open(jobs[i].file, 'wb')
            if fd then
                fd:write(jobs[i].bytes)
                fd:close()
            end
            i = i + 1
        end
        if i > #jobs then
            write_manifest(dir, manifest)
            M._bg_cancel(root)
            M.gc(root)
        end
    end))
end

-- the empty shell a load fills: manifest metadata, no graph body yet
local function empty_data(m)
    return { schema = m.schema or 1, root = m.root,
        provider = m.provider or 'treesitter', capabilities = m.capabilities,
        no_parser = m.no_parser, stamps = m.stamps,
        -- restore the activation context so a refresh on a warm graph relinks with
        -- the SAME packs/profile it was built with (empty_data dropped both before)
        packs = m.packs, profile = m.profile, profiles = m.profiles,
        h_lang = m.h_lang, lua_dialect = m.lua_dialect,
        pos_base = m.pos_base, -- (CART-2086)
        transport = m.transport, -- (CART-2282)
        roots = m.roots, roster = m.roster, -- (CART-2293)
        -- carry the thin-index marker back so is_index_only() holds on a warm reopen
        index_only = m.index_only,
        nodes = {}, edges = {}, calls = {}, names = {} }
end

-- read one shard iff intact (present, untruncated per the manifest length,
-- decodable, shaped) — else nil, which the caller treats as a changed file
local function read_shard(dir, f, m)
    local path = dir .. '/' .. fkey(f)
    local want = m.sizes and m.sizes[f]
    local st = vim.uv.fs_stat(path)
    if not (st and (not want or st.size == want)) then return nil end
    local s = read_decoded(path)
    if type(s) == 'table' and type(s.nodes) == 'table' then
        unpack_calls(s) -- segment + residual → shard.calls
        return s
    end
    return nil
end

-- concat one shard's contribution into the growing graph
local function absorb(data, f, s)
    for _, n in ipairs(s.nodes) do data.nodes[#data.nodes + 1] = n end
    for _, e in ipairs(s.edges or {}) do data.edges[#data.edges + 1] = e end
    for _, c in ipairs(s.calls or {}) do data.calls[#data.calls + 1] = c end
    if s.names then data.names[f] = s.names end
    -- the resolver inputs, back in the shape their producers build and their
    -- passes read. Order is the sorted-file concat M.load already uses, so warm
    -- is deterministic; no consumer depends on the order.
    for field, shape in pairs(M.RESOLVER_INPUTS) do
        if shape == 'by_file' then
            if s[field] ~= nil then
                local t = data[field]; if not t then t = {}; data[field] = t end
                t[f] = s[field]
            end
        else
            for _, r in ipairs(s[field] or {}) do
                local l = data[field]; if not l then l = {}; data[field] = l end
                l[#l + 1] = r
                -- unwrap the bean that rode the implements row (see build_shards)
                if field == 'implements' and r.bean ~= nil then
                    local b = data.beans; if not b then b = {}; data.beans = b end
                    b[r.child] = r.bean
                end
            end
        end
    end
end

-- frontier bundles: modules synthesized from the manifest roster
-- MINTED EXTERNALS come back from the manifest (CART-0245). Same shape the minting site
-- builds (kind='external', order=-1, a zero range) so a warm node is indistinguishable from
-- a cold one — the cache column's per-item diff is what proves that.
local function synth_minted(data, m)
    if not (m.minted and #m.minted > 0) then return end
    for _, x in ipairs(m.minted) do
        data.nodes[#data.nodes + 1] = { id = x.id, name = x.name,
            kind = x.kind or 'external', file = x.file, external = true, order = -1,
            ret = x.ret, sig = x.sig,
            range = { start = { line = 0, char = 0 },
                ['end'] = { line = 0, char = 0 } } }
    end
end

local function synth_unparsed(data, m)
    if not (m.unparsed and #m.unparsed > 0) then return end
    data.unparsed = m.unparsed
    for _, f in ipairs(m.unparsed) do
        data.nodes[#data.nodes + 1] = { id = f, name = f, kind = 'module',
            file = f, unparsed = true, order = -1,
            range = { start = { line = 0, char = 0 },
                ['end'] = { line = 0, char = 0 } } }
    end
end

--- Load a cached graph for `root`: manifest + every shard, concatenated
--- in sorted order (deterministic). A CORRUPTED SHARD (truncated —
--- caught by the manifest's byte length — undecodable, or misshapen)
--- costs exactly that file: it is skipped and reported in the `bad`
--- list, and the caller re-extracts it like any changed file.
--- Extraction is a pure function of file content, so the repair is
--- exact. Only a bad MANIFEST misses the whole cache.
--- Returns (data, bad) or nil.
function M.load(root, m_in)
    if require('cartograph.config').cache == false then return nil end
    local m, dir
    if m_in then m, dir = m_in, (M.path(root)) else m, dir = read_manifest(root) end
    if not m then return nil end
    local data = empty_data(m)
    local files, bad = {}, {}
    for f in pairs(m.stamps) do files[#files + 1] = f end
    table.sort(files)
    for _, f in ipairs(files) do
        local s = read_shard(dir, f, m)
        if s then
            absorb(data, f, s)
        else
            bad[#bad + 1] = f
            data.stamps[f] = nil -- its content is NOT represented
            data.names[f] = nil
        end
    end
    synth_unparsed(data, m)
    synth_minted(data, m)
    return data, bad
end

--- Load asynchronously: the manifest read is sync (a few KB), but the shards
--- DECODE IN BACKGROUND CHUNKS on a timer, so a big corpus never blocks the
--- editor the way a whole-cache read would. Returns the file roster
--- synchronously (so the caller can stub the browser at once) or nil if there
--- is no manifest. on_chunk(data, done, total) fires as shards land (data
--- grows in place); on_done(data, bad) fires once at the end. Deterministic:
--- same sorted concat as M.load, just spread across ticks.
function M.load_async(root, on_chunk, on_done, m_in)
    if require('cartograph.config').cache == false then return nil end
    local m, dir
    if m_in then m, dir = m_in, (M.path(root)) else m, dir = read_manifest(root) end
    if not m then return nil end
    local data = empty_data(m)
    local files, bad = {}, {}
    for f in pairs(m.stamps) do files[#files + 1] = f end
    table.sort(files)
    local i, finished, per = 0, false, 64
    -- yield the decode out of active-typing windows (a keystroke is human
    -- input — vim.on_key never fires for our own edits), bounded by MAX_HOLD so
    -- we never stall; the per-tick shard count adapts to keep each block small.
    local QUIET_MS, MAX_HOLD, TARGET = 80, 1200, 8
    local last_input, hold_start = 0, nil
    local okk, kid = pcall(vim.on_key, function () last_input = vim.uv.hrtime() end)
    local timer = vim.uv.new_timer()
    -- a shard tick can outlast the 12ms interval on a big cache, so libuv fires
    -- again and schedule_wrap QUEUES extra callbacks. Once we reach the end and
    -- close, those queued callbacks must NOT re-enter (double close + double
    -- on_done) — the `finished` latch drops them.
    timer:start(0, 12, vim.schedule_wrap(function ()
        if finished then return end
        -- a key landed within QUIET_MS and we haven't held too long: skip this
        -- decode tick, keep the editor instant; the repeating timer retries
        local since = (vim.uv.hrtime() - last_input) / 1e6
        local held = hold_start and ((vim.uv.hrtime() - hold_start) / 1e6) or 0
        if i < #files and since < QUIET_MS and held < MAX_HOLD then
            hold_start = hold_start or vim.uv.hrtime()
            return
        end
        hold_start = nil
        local t0 = vim.uv.hrtime()
        local stop = math.min(i + per, #files)
        while i < stop do
            i = i + 1
            local f = files[i]
            local s = read_shard(dir, f, m)
            if s then
                absorb(data, f, s)
            else
                bad[#bad + 1] = f
                data.stamps[f] = nil
                data.names[f] = nil
            end
        end
        -- keep each decode block near TARGET ms so it can't hitch a keystroke
        local ms = (vim.uv.hrtime() - t0) / 1e6
        if ms > TARGET * 1.5 then per = math.max(16, math.floor(per / 2))
        elseif ms < TARGET / 2 then per = math.min(512, per * 2) end
        if i >= #files then
            finished = true
            if not timer:is_closing() then timer:stop(); timer:close() end
            if okk then pcall(vim.on_key, nil, kid) end
            synth_unparsed(data, m)
            synth_minted(data, m)
            on_done(data, bad)
        elseif on_chunk then
            on_chunk(data, i, #files)
        end
    end))
    return files
end

-- The warm/cold decision, from the MANIFEST alone (a few KB — no shard
-- reads). Returns (m, changed, deleted) when a warm open is worth it, or
-- (nil, note). A warm open must never lose to a cold one: the splice
-- re-extracts changed files SEQUENTIALLY, while cold is parallel and streams,
-- so past the break-even (≈ total/workers) we step aside WITHOUT reading a
-- shard. note is nil for "no cache" (silent cold) and a string for a
-- deliberate step-aside (diff unavailable / too many changed).
-- ★ BOUNDARY PHASE 2 (CART-2132, user-approved 2026-11-17): THE BOUNDARY IS THE REINDEX UNIT. A polyglot root whose
-- boundaries changed — a profile's stamp moved, a marker added or removed below, a file now under another boundary — was a
-- WHOLE-ROOT cold miss, though a file's extraction depends only on the profile its own boundary gives it (measured: a
-- second boundary switching lua-factorio <-> nvim moved 0 of the first boundary's 22 rows). The rule is per FILE, which
-- covers every case at once: a file re-extracts iff the (runtime, stamp) its boundary gives it differs between the
-- manifest's boundaries and today's. Those files join the warm diff BEFORE the warm limit (a big boundary falls to cold
-- honestly); everything else stays cached, and relink runs over the whole graph as on any splice. A trivial <-> polyglot
-- flip, or any other gate (VERSION, engine, ecosystem, dialect), is still a whole miss. -> plan | nil
local function rebound_plan(m, root)
    local bnd = require 'cartograph.boundary'
    local ts = require 'cartograph.providers.treesitter'
    local pmod = require 'cartograph.spec.profile'
    local _, nroot = M.path(root)
    local newB = bnd.detect(nroot, { transport = m.transport })
    if newB.trivial then return nil end
    local oldB = bnd.from_data(m.profiles)
    if not oldB then return nil end
    local oldst = {}
    for part in tostring(m.profile_stamp or ''):gmatch('[^|]+') do
        local rt, st = part:match('^(.-):(.*)$')
        if rt then oldst[rt] = st end
    end
    local files, stampof = {}, {}
    local function cur_stamp(rt)
        if stampof[rt] == nil then stampof[rt] = tostring(pmod.stamp_of(rt)) end
        return stampof[rt]
    end
    for f in pairs(m.stamps) do
        local lang = ts.lang_of(f)
        if lang then
            local o, n = bnd.resolve(oldB, f, lang), bnd.resolve(newB, f, lang)
            if o ~= n or (n and oldst[o] ~= cur_stamp(n)) then files[#files + 1] = f end
        end
    end
    table.sort(files)
    return { B = newB, files = files, was = m.boundaries }
end
M._rebound_plan = rebound_plan
-- the manifest a WARM open may build on: a valid one, or a stale polyglot one with its rebound plan -> m, plan | nil
-- ★ TRANSPORT IDENTITY (CART-2285): a cache is the graph of a root READ THROUGH ONE STACK — the manifest records it
-- (source.persistable; nil = the provider's disk default). The caller states the stack it wants (opts.transport, nil =
-- the default); a different one is a clean miss, SAID, never a graph of the other world served as this one. An overlay
-- request is never warm: an overlay world is never cached (M.save refuses it), so whatever is here is not its graph.
local function transport_miss(m, want)
    local src = require 'cartograph.source'
    local w = src.recordable(want)
    if w and not src.persistable(w) then return 'an overlay world is never cached — cold' end
    if not vim.deep_equal(m.transport, w) then
        local function say(t) return t and table.concat(vim.tbl_map(function (l) return tostring(l.kind) end, t), '+') or 'disk' end
        return ('cache built through %s, %s requested — cold'):format(say(m.transport), say(w))
    end
end

local function warm_manifest(root, opts)
    local m, _, stale = read_manifest(root)
    local base = m or stale
    if base then
        local why = transport_miss(base, opts and opts.transport)
        if why then return nil, nil, why end
    end
    if m then return m, nil end
    if not stale then return nil end
    local plan = rebound_plan(stale, root)
    if not plan then return nil end
    return stale, plan
end
-- put the boundaries in force on a warm-loaded graph BEFORE the splice re-extracts: the re-extracted files and the
-- relink read data.profiles, and the save derives the new manifest identity from it (CART-2132)
local function apply_rebound(data, plan)
    if not plan then return end
    local bnd = require 'cartograph.boundary'
    data.profiles = bnd.to_data(plan.B)
    data.profile = bnd.summary(plan.B)
    data.boundary_reindex = { files = #plan.files }
end

local function warm_decision(root, opts)
    local m, plan, why = warm_manifest(root, opts)
    if not m then return nil, why end
    local src = require 'cartograph.source'
    local p = src.provider(m)
    -- warm-openable <=> the source can diff and re-extract slices
    if not (p and p.diff and p.refresh_slice) then return nil end
    local changed, deleted, extra = p.diff(m)
    if not changed then
        return nil, 'diff unavailable (' .. tostring(deleted) .. ') — cold'
    end
    -- ★ A DIFF THAT LOST EVERY RECORDED FILE IS NOT A WARM OPEN (CART-2293). A roster corpus's diff walked its URI root,
    -- listed nothing, and the splice served — then SAVED — an empty graph that every later open took as current. Gone
    -- for real or not seen at all, nothing of the cache would survive: the cold extraction is the answer, and the cache
    -- stays as it was.
    local recorded = vim.tbl_count(m.stamps or {})
    if recorded > 0 and #deleted >= recorded then
        return nil, ('every one of the %d recorded files reads as deleted — cold, the cache left as it was')
            :format(recorded)
    end
    -- (the roster re-derived by the diff: a package's base may have moved — an upgraded zip — so the loaded graph and
    -- its refresh read through the CURRENT label -> base map)
    -- (a re-derived roster's recipe carries its new snapshot, so the saved graph's next diff can skip it, CART-2301)
    if extra and extra.roster then m.roster = extra.roster end
    if extra and extra.roots then
        m.roots = extra.roots
        -- (each label of a roster is a boundary, CART-2295: a package added or removed changes the set, and the loaded
        -- graph takes the current one — a new package's files are already `changed`, a removed one's `deleted`)
        if m.roster and m.profiles then
            local bnd = require 'cartograph.boundary'
            local _, nroot = M.path(root)
            local B = bnd.detect(nroot, { transport = m.transport, roster = m.roster, roots = m.roots })
            if bnd.key(B) ~= m.boundaries then
                plan = { B = B, files = plan and plan.files or {}, was = m.boundaries }
            end
        end
    end
    if plan and #plan.files > 0 then
        local seen = {}
        for _, f in ipairs(changed) do seen[f] = true end
        for _, f in ipairs(plan.files) do if not seen[f] then changed[#changed + 1] = f end end
        table.sort(changed)
    end
    local cfg = require 'cartograph.config'
    local total = vim.tbl_count(m.stamps)
    if m.provider == 'treesitter' or not m.provider then
        local would_parallel = cfg.parallel ~= false
            and total >= (cfg.parallel_threshold or 300)
        local limit = cfg.cache_max_diff or math.max(32,
            math.floor(total
                / require('cartograph.parallel').default_workers()))
        if (would_parallel or cfg.cache_max_diff) and #changed > limit then
            return nil, ('%d files changed (warm limit %d) — cold extract'
                .. ' is faster, going parallel'):format(#changed, limit)
        end
    end
    return m, changed, deleted, plan
end

-- Bring a freshly-loaded warm graph up to date: fold corrupted shards into
-- the changed set, splice the diff, persist exactly the dirtied shards
-- (deleted files tombstoned by manifest omission; gc reclaims). Returns the
-- honest note. Shared by the sync and streamed opens.
local function finalize_warm(data, bad, changed, deleted, total, tag)
    if bad and #bad > 0 then
        local seen = {}
        for _, f in ipairs(changed) do seen[f] = true end
        for _, f in ipairs(bad) do
            if not seen[f] then changed[#changed + 1] = f end
        end
        table.sort(changed)
    end
    if #changed == 0 and #deleted == 0 then
        return ('%s — %d files unchanged'):format(tag, total)
    end
    -- ★ A SPLICE THAT EMPTIES THE GRAPH IS NEVER SAVED OR SERVED WARM (CART-2293): -> nil, why, and the caller goes cold
    -- with the cache as it was. (Not every file deleted — warm_decision refuses that — but every surviving file re-read
    -- as nothing: unreadable through the transport the graph records, a zip with no libz.) Counted over PARSED nodes:
    -- an unreadable file still leaves an `unparsed` stub, and the manifest's minted externals are no part of the tree.
    local function own(d)
        local n = 0
        for _, x in ipairs(d.nodes or {}) do if not (x.external or x.unparsed) then n = n + 1 end end
        return n
    end
    local before = own(data)
    local stats, serr = require('cartograph.refresh').splice(data, changed, deleted)
    if not stats then return nil, ('%s refused — %s; cold, the cache left as it was'):format(tag, tostring(serr)) end
    if before > 0 and own(data) == 0 then
        return nil, ('%s refused — the splice (%d re-extracted, %d deleted) left none of the graph\'s %d parsed nodes;'
            .. ' cold, the cache left as it was'):format(tag, #changed, #deleted, before)
    end
    -- (a rebound graph: the manifest's MINTED externals came back for the old boundaries — `node::JSON.stringify` minted
    -- for a boundary that is gone. A cold extract mints only what a call resolves to, so after the splice a minted
    -- external nothing references is the old boundaries' leftover, CART-2132)
    if data.boundary_reindex then
        local refd = {}
        for _, c in ipairs(data.calls) do if c.to then refd[c.to] = true end end
        for _, e in ipairs(data.edges) do refd[e.to] = true; refd[e.from] = true end
        local kept = {}
        for _, n in ipairs(data.nodes) do
            if not (n.external and n.order == -1 and not refd[n.id]) then kept[#kept + 1] = n end
        end
        data.nodes = kept
    end
    M.save(data, stats.dirty)
    return ('%s — %d re-extracted, %d deleted, %d shards rewritten, rest'
        .. ' untouched%s'):format(tag, #changed, #deleted, #(stats.dirty or {}),
        (bad and #bad > 0)
            and ('; %d corrupted shard(s) repaired'):format(#bad) or '')
end

--- The incremental open: cached graph brought up to date, or nil (cold).
--- Returns (data, note) — note says what happened, honestly. This is the
--- BLOCKING path: it reads and decodes every shard before returning. For a
--- large corpus prefer M.open_async (init picks per warm_streamable).
--- `opts.transport`: the stack the caller reads the root through (nil = the provider's disk default) — part of the
--- cache's identity (CART-2285).
function M.open(root, opts)
    if require('cartograph.config').cache == false then return nil end
    local m, changed, deleted, plan = warm_decision(root, opts)
    if not m then return nil, changed end -- changed carries the note (or nil)
    -- a FULL open must never consume a thin (index-only) cache: it has no call
    -- graph, so finish() would serve a complete-looking graph with 0 calls. Treat
    -- it as a miss → cold full extract (which overwrites the thin cache).
    if m.index_only then return nil end
    -- committed to warm: NOW read the shards. Corrupted ones cost exactly
    -- their own file — they join the changed set and re-extract.
    local data, bad = M.load(root, m)
    if not data then return nil end
    apply_rebound(data, plan)
    local note, why = finalize_warm(data, bad, changed, deleted,
        vim.tbl_count(m.stamps), plan and ('warm open (boundaries changed: %d file(s) under a new profile)')
            :format(#plan.files) or 'warm open')
    if not note then return nil, why end -- (refused: cold, CART-2293)
    return data, note
end

--- Warm-open the INDEX-ONLY cache for `root` ([[cartograph-thin-index]] warm symbol
--- serving): reuse the persisted def shards instead of re-parsing the tree (~15x on an
--- unchanged repo). Deliberately CONSERVATIVE — serves warm ONLY from an index_only
--- cache with a CLEAN diff (zero changed/deleted files). A full cache is rejected (it is
--- heavier than the thin-index contract, and the caller wants the cheap symbol index),
--- and ANY change falls back to a cold defs-only re-index. This is because finalize_warm
--- splices changes through refresh.splice, which re-extracts AND relinks FULL — that would
--- pollute the thin graph with a call graph and defeat the point; a per-file defs-only,
--- relink-free incremental splice is the banked refinement. Returns (data, note) or nil.
--- THE GRAPH OF A ROOT, warm when it can be (CART-1449): the cache's warm open (changed files re-extracted and spliced),
--- else a cold extraction SAVED RAW — before anything ingests it — for the next run. -> data (not ingested), 'warm' |
--- 'cold', the cache's note. For headless callers that extract a tree per run (the dogfood fence, a toolbelt run): a
--- run that follows another without an engine edit opens in ~2 s instead of re-extracting (21.6 s on lua/).
function M.graph(root, opts)
    local data, note = M.open(root, opts)
    if data then return data, 'warm', note end
    local prov, tokfiles = require('cartograph.providers.tokens').choose(root, opts and opts.subdirs)
    data = prov == 'tokens' and require('cartograph.providers.tokens').extract(root, { files = tokfiles })
        or require('cartograph.providers.treesitter').extract(root, opts)
    data.root = data.root or root
    if not (opts and opts.subdirs) then M.save(data) end -- (a slice would poison the full-tree entry)
    return data, 'cold', note
end

function M.open_index_only(root, opts)
    if require('cartograph.config').cache == false then return nil end
    local m, changed, deleted = warm_decision(root, opts)
    if not m then return nil, changed end -- (changed carries the note: a transport miss is SAID, CART-2285)
    if not m.index_only then return nil end -- it's a full one → cold
    if (#changed > 0) or (deleted and #deleted > 0) then
        return nil, ('%d changed / %d deleted since the last index — cold re-index')
            :format(#changed, deleted and #deleted or 0)
    end
    local data, bad = M.load(root)
    if not data then return nil end
    if bad and #bad > 0 then return nil end -- a corrupted shard would splice FULL → go cold
    local note = finalize_warm(data, bad, changed, deleted,
        vim.tbl_count(m.stamps), 'warm index-only open')
    return data, note
end

--- Would a warm open of `root` be big enough to stream? True iff there is a
--- manifest, its source is treesitter (the only source with a parallel cold
--- path to mirror), and the roster clears the parallel threshold. A cheap
--- manifest read — the caller uses it to choose M.open (sync) vs open_async.
function M.warm_streamable(root, opts)
    if require('cartograph.config').cache == false then return false end
    local cfg = require 'cartograph.config'
    if cfg.parallel == false then return false end
    local m = warm_manifest(root, opts)
    if not m then return false end
    if m.index_only then return false end -- a thin cache never drives a full streamed open
    if not (m.provider == 'treesitter' or not m.provider) then return false end
    return vim.tbl_count(m.stamps) >= (cfg.parallel_threshold or 300)
end

--- The incremental open, STREAMED: identical result to M.open, but the shards
--- decode in background chunks so the editor never blocks. The warm/cold
--- decision is made synchronously from the manifest; on a warm commit the
--- caller's cb.on_stub(files) fires at once (browser opens on module stubs),
--- cb.on_chunk(data, done, total) as shards land, and cb.on_done(data, note)
--- when the splice has brought it up to date. Returns true when it went warm
--- (async in flight), or (false, note) when the caller should go cold.
function M.open_async(root, cb, opts)
    if require('cartograph.config').cache == false then return false end
    local m, changed, deleted, plan = warm_decision(root, opts)
    if not m then return false, changed end
    local total = vim.tbl_count(m.stamps)
    local files = M.load_async(root, cb.on_chunk, function (data, bad)
        apply_rebound(data, plan)
        local note, why = finalize_warm(data, bad, changed, deleted, total,
            plan and ('warm open (streamed; boundaries changed: %d file(s) under a new profile)'):format(#plan.files)
                or 'warm open (streamed)')
        -- a refused splice (CART-2293) hands the caller NO graph and the reason: it re-opens cold
        if not note then return cb.on_done(nil, why) end
        cb.on_done(data, note)
    end, m)
    if not files then return false end
    if cb.on_stub then cb.on_stub(files) end
    return true
end

-- exposed for the worker→parent IPC (parallel.lua): a worker packs its chunk's
-- calls to a segment before shipping (smaller chunk file), the parent unpacks on
-- receive — the same columnar codec as the disk cache, on the wire.
M.pack_calls = pack_calls
M.unpack_calls = unpack_calls

return M
