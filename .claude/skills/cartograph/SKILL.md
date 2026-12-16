---
name: cartograph
description: Drive cartograph.nvim headlessly as an agent — a polyglot symbol-graph and transactional refactoring engine exposed over MCP (tools/mcpserve.lua, 50 verbs incl. a VERSION axis that diffs two runtime profiles) and one-shot JSON (tools/agentq.lua, the `alibi` verb only). Use it to ask who calls what, why a symbol is not dead, what a refactor would change, and to apply multi-file edits through a journal. Load this whenever cartograph, :Cartograph* commands, mcpserve/agentq, or its reports come up. ALWAYS load it before concluding "nothing found" from a cartograph answer — an empty result here is a typed claim with a reason attached, and the five reasons mean different things.
---

# cartograph, for an agent

A symbol graph over a polyglot codebase, plus transactions: multi-file edits that
preview as diffs, apply through a journal, and undo byte-exact.

You drive it **headlessly**. The interactive cockpit (`:Cartograph`, altitudes,
lenses) is for humans and you cannot use it.

## The one rule

**An empty answer is never a bare empty list.** Every verb that finds nothing says
*why*, and the reason is one of five values that do not mean the same thing:

| `absence` | means | your next move |
|---|---|---|
| `absent` | the question was asked and the answer is genuinely nothing | you may act on it |
| `refused` | something might qualify and a rule declined to pick | **do not** treat as nothing — read `absence_why.evidence` |
| `frontier` | the analysis cannot see this far | a different tool, or accept the limit |
| `unavailable` | the capability is missing on this graph or host | change the invocation |
| `unbuilt` | cartograph has no machinery for this question yet (a capability gap) | not an answer about the code — a ticket; use another tool meanwhile |

`absent` is the **only** one that licenses acting. A file a build step would
produce (codegen, a copy step) is `frontier` with `absence_why.premise =
"unproduced"`: a reading can be complete over the files that exist and still be
incomplete over the system, so it is never `absent` — run the build, then
re-open. `unbuilt` means the same on write verbs: a stop of class `unbuilt` is a
capability the verb does not have yet.

Every empty answer also carries a **`warrant`** — a second, independent question:
`absence` asks why the GRAPH is silent, `warrant` asks why nothing OBSERVED it
happen. Every verb here is static, so the warrant is `unprobed` and that is
already true rather than new. Do not read `unsampled` (nothing watched long
enough) as evidence of anything: only `proven-forbidden` licenses acting.

This is the whole reason to use cartograph instead of grep. Measured on cartograph's
own tree: of 266 dead-code findings, **7 were `absent` and 229 were `refused`** — only
the 7 licensed a deletion. A tool that returned `[]` for all 266 would have been
wrong 97% of the time, and silently.

⚠ That split belongs to its population (lint's dead-code findings, which consult
alibis, on our own Lua tree: no DI, ORM, reflection or XML wiring). **`absent` from
`edges_callers` is not a deletion licence on a framework-wired repo** — Spring beans,
JPA entities, reflection, XML-wired handlers are called with no caller edge. Before
deleting on such a repo, read the answer's `notes` (`alive-otherwise`) and treat a
public member as live unless something stronger than "no caller edge" says otherwise.
A definition another file can name is a `frontier` (`name-occurs-elsewhere`) while
another file mentions its name (CART-0673, CART-0681).

**Never collapse these into "no results".** If you report an absence to a user,
report which one.

## Running it

Two hosts, same envelope.

```bash
# a session — MCP, newline-delimited JSON-RPC 2.0, one JSON object per line
nvim --headless -u NONE -l tools/mcpserve.lua <root>... [--index-only] [--write] [--umount <verb>[,<verb>...]]

# one shot — the `alibi` verb ONLY (every other verb: mcpserve); one JSON document on stdout, nothing else
nvim --headless -u NONE -l tools/agentq.lua <root> alibi <file> <line>
```

**Several roots in one host.** Pass more than one and each opens as a *band*; every
verb then takes an optional `band` (its `enum` in `tools/list` is the roster, and
`graph_info` carries a `bands` note giving each band its root). Naming a band is
**sticky** — it switches the session, so a later call that omits `band` answers
about that one; `graph.band` and `graph.root` on every answer say which band
answered. ⚠ This **selects** a root and does **not join** two: only one band is
readable at a time, so no verb spans roots. A duplicate root is refused at
startup. `lspserve` takes several roots too and needs no extra argument — it
routes each request by its `textDocument.uri`.

**Which code an answer is about.** `graph.revision` names the commit the graph was
built from (`commit`, `committed_at`, `branch`, `dirty`); `graph.drift` says how far
the repository has moved since (`moved`, `behind` commits on `ref`, `stale` files that
differ from what the graph read). An answer from a graph whose files moved, or from a
detached checkout behind its branch, carries a **`graph-behind`** note: a row that
disagrees with the file you just read is then the graph's age, not a wrong answer —
re-open the root. `graph_info`'s `stale-files` note counts files edited on disk since.

`agentq` exit codes, so a shell can tell an answer from a refusal without parsing:

```
0  ok:true    an answer
3  ok:false   a REFUSAL — stable, do NOT retry; refusal.remedy says what to change
2  usage / protocol fault
1  internal error (still emitted as JSON, in `error`)
```

**A refusal is not an error.** Exit 3 is a considered answer. Retrying it unchanged
gets the same result; read `remedy`.

## Isolation: pin the tool, point it at the live tree

If you are working **on cartograph itself**, do not run the server out of the tree
you are editing. A syntax error mid-edit kills the host and a half-applied refactor
yields wrong answers — and from the client side those look identical.

The tool and the subject are already separate parameters:

```
the TOOL     which checkout runs mcpserve.lua   →  tools/worktree.sh (a committed ref)
the SUBJECT  the <root> ARGUMENT                →  your live working tree
```

So: run a **pinned** cartograph against the **live** tree. `-u NONE` means no config
is loaded, so there is no plugin state to isolate — only the code.

Consequence to expect rather than discover: a worktree checks out a *committed* ref,
so a pinned tool lags your working tree by up to one commit. That is correct for an
instrument and surprising if you forget it.

## The verbs

50, in the order they may be trusted in. `graph_info` first — it reports which verbs
are available on *this* graph and host, and why any are not.

```
READ      graph_info  node_find  node_at  scope_at  node_text  edges_callers  edges_callees  why  lint_run
CATALOGUE clones_find  cone  ladder  territory  census  sites  mentions  externals  template_counts
VERSION   portability_targets  portability_move  portability_move_calls  portability_sites
FEDERATE  ports
EDITOR    selection
INFRA     k8s_findings  k8s_traces  helm_chart  helm_stages  kustomize_overlays  helmfile_releases
WRITE     txn_plan_moveset  txn_plan_optimize  txn_plan_declare
          txn_plan_annotate  txn_plan_extract_family  txn_plan_clonemerge
          txn_plan_replace  txn_plan_text  txn_plan_propagate  txn_plan_invert  txn_plan_transplant
TOOLBELT  toolbelt_list  toolbelt_run
          txn_preview
          txn_save  txn_load
          journal_list  journal_get
          txn_apply  txn_undo
```

`txn_save` / `txn_load` are the READ-ONLY → WRITE HANDOFF. Planning needs no write
capability and applying does, so plan on a read-only host, save, and load on an
armed one — the file in between is reviewable. ⚠ WHAT IS SAVED IS THE INVOCATION,
NOT THE PLAN: a plan holds a closure (`edit_of`) and cannot be serialised at all,
so `txn_load` RE-DERIVES the plan against the graph as it then stands. A tree that
moved therefore re-plans cleanly or refuses on the planner's own terms, and the
loaded handle still has to go through `txn_preview` before `txn_apply` will take it.
Where the file can go is fenced (CART-1911):
- Omit `path`, or give a name relative to the plans directory.
- A read-only host writes nowhere else.
- A writable host may also write inside the project root.
- Any other path, a `..` segment, or a symlink that leads out is refused with
  `outside-plans-dir`.

`txn_load` replays a recipe's single step only if its verb mints a plan, i.e. one
of the `txn_plan_*` planners (CART-1912). Anything else refuses with
`unreplayable-step`, so a hand-edited recipe cannot undo, apply or run a tactic.
If re-deriving finds nothing, for example because the tree moved and the
candidate is gone, the load refuses with `no-plan-minted`. It is never `ok` with
no plan.

A read-only host runs only cartograph's own code (CART-1915). Each `toolbelt_list`
row says what its tactic `executes`:
- `lua`: it runs code that isn't cartograph's own, such as a caller's workload or
  the tree's functions;
- `process`: it starts a process, such as the tree's specs, a compiler or git.

On a read-only host, a discovery tactic that declares either is refused with
`executes-on-read-only`. Everything else runs with those doors trapped, including
a write tactic's preview and loading a tactic file from the project's mount, and
a run that opens one is refused the same way. Use a writable host for those
tactics.

★ PREVIEW BEFORE YOU SAVE, and the artifact carries a WITNESS: `txn_preview`
records a sha256 of each after-image it showed you, `txn_save` carries those, and
`txn_load` dry-runs the freshly derived plan and compares. If the tree moved, the
load still SUCCEEDS — the plan is valid, it simply is not the edit anyone read —
and the row says `reviewed_match = false`, lists the files in `review_changed`,
and carries a note you cannot miss. ⚠ IT ASKS FOR REVIEW RATHER THAN REFUSING,
because refusing would throw away a usable plan to enforce a gate that already
exists: `txn_apply` will not take a plan that has not been previewed here, so
previewing IS the review. Save without previewing and there is no witness at all —
`reviewed_match` comes back null, and that absence is stated rather than defaulted.

Ask `graph_info` before assuming a verb works. Four capability axes are reported
separately because your next move differs on each; each row's `unavailable_rule`
is the rule the call would refuse with, in the gate's order (permission first):

- **`needs_calls`** — about the GRAPH. On an index-only graph a call verb *refuses*
  rather than answering "none", and its tools/list description says so before
  you call it (rule **`thin-index`**).
- **`mutates`** — about the HOST. `mcpserve` is **read-only by default**; `--write`
  grants the mutating verbs. Gated verbs are still advertised, with the gate stated
  in their description.
- **`needs`** — about the HOST or GRAPH, declared per verb: `helm_chart` needs a
  helm binary (rule **`no-helm`**), `kustomize_overlays` kubectl or kustomize
  (**`no-kustomize`**), `mentions` a mention index (**`no-mention-index`**). An
  unmet need is disclosed in tools/list and refused before the verb runs. A
  refusal that depends on your ARGUMENTS (which profile, tactic or path) is not a
  need: it is declared instead in the verb's **`refuses`** (graph_info column,
  and listed in tools/list) — the closed set of rules its own run can return, kept
  equal to the code by a test that derives it from agent.lua's graph.
- **`langs`** — about the SUBJECT. A planner that emits code emits it in *one*
  language's syntax: `txn_plan_optimize` is `lua`, `txn_plan_extract_family` is
  `lua javascript`. Aim one at a function in another language and it refuses with
  rule **`lang-scope`**. **A null `langs` is a claim, not a missing field** — that
  verb serves any file, which is true of every read verb and of `txn_plan_moveset`
  (it moves text and *discloses* the wiring it will not guess).

Each verb also declares the ONE question it answers (`answers`, a slug, and
`question`, its heading in `references/questions.md`; tools/list carries it too).
Verbs that declare the same question are alternatives for each other: when one is
unavailable, look at its siblings. A refusal lists them for you in
`refusal.candidates`: `kind = 'verb'` rows (same question, available here, serving
the file's language; `same_subject = false` means you must re-address, e.g. a name
→ a node), `kind = 'host-flag'` rows (`--write` to add, `--index-only` to remove)
and `kind = 'band'` rows. An empty list is a claim: nothing here answers it.
Refusals a verb's own run raises carry candidates too, and each verb row has a
`role`: `alternative` (call it INSTEAD), `producer` (call it to get a valid
argument — `supplies` says which kind — then RETRY the same call),
`prerequisite` (call it first, then retry). `kind = 'argument'` rows name a valid
VALUE for the refused argument (an ambiguous file's matches; `candidates_total`
states the clip) or `change = 'omit'`. Order: values, prerequisite, producers,
alternatives, host flag. Everything offered is mounted and available here.

A session can hold the full verb set MINUS some verbs: start the host with
`--umount mentions,node_at`. The verbs stay listed, `graph_info` shows
`mounted = false`, and a call refuses with rule **`unmounted`** and the mounted
siblings as candidates. It only subtracts; without it you have every verb. `txn_plan_optimize`'s subject is `statement`:
the full node address, optionally narrowed to one statement by `target_line`.

⚠ **A wrong-language planner does not error, so this column is the only warning you
get.** Before `langs` existed, aiming the lua optimizer at a Ruby function produced
a clean empty answer with per-site declines phrased as facts about *your* code.

### The version axis — and pick the right one

`portability_move` diffs the **read** surface between two profiles of the same runtime;
`portability_move_calls` diffs the **call** surface. **Use `portability_move` for a
version port.** The call surface is call-derived, so a 1.1 → 2.0 Factorio move reports
`lost=0` — everything that actually changed (`global.*`, `game.entity_prototypes`) is
*read*, never called. Picking the call verb gets you a clean bill of health for a broken
port. One exception lives on the call side: a base-game DATA-STAGE global
(`circuit_connector_definitions.create`) is in neither profile, so when a distilled
data-stage lualib exists (tools/lualibdistill.lua, from the user's own install) the call
verb returns those rows with `lualib = { verdict, evidence }` and counts them in
`subject.lualib_lost`.

`portability_targets` gives the from/to vocabulary, and lists non-targets with the reason
they are blocked. Guessing profile names is what it exists to prevent.

`portability_sites` gives each external call site the verdict of a from → to move. Without a
second version, **`ports`** (the FEDERATE row) lists the same population: every call the band
left unresolved that its profile disposed, with the callee, the enclosing function and the
1-based file:line. It needs a host started with `--profile <runtime> --no-profile-mint`; by
default the host mints those calls into the graph, and `ports` answers `absent`.

A `lost=0` answer is `absent` — a real result meaning the move loses nothing this code
reads. It is not the same as a refusal (the two profiles cannot be compared) or
`unavailable` (no profile ships for that version). The three render differently on
purpose.

## Reading an answer

```
ok  verb  graph  subject  result  tier  absence  absence_why  notes  refusal
```

- `absence` / `absence_why` — the table above. `absence_why` carries `premise`,
  `why` and `evidence`.
- `tier` — how well-founded the answer is, a rung on the ladder. **Read it with the
  verb's `tier_basis`** from `graph_info`:
  - `resolution` — rows are name resolutions, so a non-empty result carries a rung
  - `observation` — rows are read off the parse; `tier` is **always null**, and that
    null means *"this question has no rung"*, not *"unknown"*
  - `mixed` — per answer
- `tier_headline` — whether the headline rung is the `floor` (weakest row) or the
  `peak` (strongest). **The same field name means opposite things across surfaces**,
  which is why it is published. `peak` answers "is there any support"; `floor`
  answers "how good is the worst of these".
- `prov` (on each `edges_callers` / `edges_callees` row) — WHICH RESOLVER landed the
  edge, a sorted list over its call sites: `base` (the name lookup), `super`,
  `typed_receiver`, `alias` … or `not-a-call` (a reference, no call record), or on a
  caller row `passed-by-value` (it hands the subject to a builtin that CALLS it, `pcall(mod.f, …)`,
  decided by the import binding; its `passed` counts those sites, CART-2259). Not a
  strength claim — the tier is that. Two rows of one tier with different `prov` are
  different mechanisms: `inferred` + `super` is the chain working, `inferred` +
  `base` beside a refused sibling is a name match the chain could not decide
  (CART-0683).
- `notes` — disclosures that are not refusals. `ref-caveat` (a ref resolved with
  drift), `headline-scope`, `tier-order-disputed`, `staged`, and on `edges_callers`
  `passed-by-value` (the hand-off sites behind those rows) and `passed-undecided` (hand-offs
  spelling the name through a receiver the binding cannot decide: maybe callers, never rows), and
  `unnamed-arm` / `dispatch-alias-unfollowed` / `dispatch-root-untyped` / `registry-unkeyed` /
  `loader-unfolded` (reads of a table, a list or a loaded file that may reach it, each with the `step`
  that would decide it: maybe callers, never rows), and `loader-layer-outside` (its loader rows are a
  lower bound: the directories outside the tree that loader also reads).
- Addressing: every verb taking an `id` also takes a durable `ref`
  (`{file, kind, name, ordinal?, witness?}`). A stale ref **refuses** with rule
  `stale-ref`. Prefer refs across edits; ids embed line numbers and move.
  A ref whose `name` is a bare tail node_find matched (`foo` for `M::foo`)
  resolves when exactly one definition in that file ends with it, with a
  `ref-tail-match` note carrying the qualified ref (a write verb refuses it as
  `ref-caveat` and hands you that ref). Several matches refuse as
  `ambiguous-tail` with candidate refs; "gone" is said only after the whole graph
  was searched. The same rule holds for a TACTIC's ref param over `toolbelt_run`
  (CART-1989), in both forms — `file::name` and a ref table: a discovery resolves a
  unique tail, a write tactic refuses it naming the qualified ref to pass.
- Argument ALIASES: a verb may accept a sibling verb's spelling of the same subject —
  `node_find` takes `name` for `query`, `mentions` takes `query` for `name`
  (CART-1936), and every verb taking `node` takes `id` — the field a row names
  the handle (CART-2312). The schema publishes each alias (never required), graph_info's
  `aliases` column lists them, and both spellings with different values refuse.

## Writing

The order is the order of trust, and it is enforced:

1. `txn_plan_moveset` / `txn_plan_optimize` / `txn_plan_declare` /
   `txn_plan_annotate` — propose. Writes nothing.
2. `txn_preview` — diff it. Writes nothing.
3. `journal_list` / `journal_get` — read the history.
4. `txn_apply`, then `txn_undo { journal = <its subject.journal> }` if needed.

⚠ **THIS IS NOT ALL THE WRITE VERBS CARTOGRAPH HAS.** Measured at `730a2c9` — the five
planners above reach exactly three modules: `moveapply`, `optapply`, `cloneextract`.
These have **no MCP verb at all**:

| module | what it does |
|---|---|
| `clonemerge` | merge an exact clone group — delete the copy, rewrite its call sites |
| `hoistclosure` | lift a nested closure to a sibling (lua only) |
| `reorder` | move a statement, certified against a commute verdict |
| `extract` / `extractapply` | extract a selection into a helper |
| `untangle` | find the concern boundaries the extract verbs then cut |
| `certificate` / `neutrality` | prove a rewrite changed nothing |

They are not missing features — they were skipped for scope, and every one is
driveable headless through the Lua API (`plan → preview → apply`, no cockpit).

If the edit you want is not here, read **`references/refactoring.md`** before concluding
it cannot be done. That file is the operating procedure for those six: the API call
shapes, the refusal ladder, and the preconditions no source header states — chief among
them that `moveapply.apply` compares your plan against the **live** move-set, so a
programmatic set must `store.stage(id)` or apply refuses every time. ⚠ Those commands do
NOT go through this dispatcher, so the `langs` column and `lang-scope` do not protect
them — that file carries its own per-verb language table.

### Adding to a declared table — `txn_plan_declare`

The commonest edit there is, and the one the other write verbs did not model: a
day of real work measured 15 commits, ZERO file moves, diffs `+158/-0` and
`+130/-1`. Two ways in, and they get identical checking:

- `member` — **you write the text** (`subscript_list = true`). It is parsed and
  matched against the members already there.
- `subs` — **cartograph writes it**, filling the container's template holes from a
  real member, so indentation and quote style come from the file.

**Read the refusal; it is usually the useful answer.** It describes the
CONTAINER, not your syntax — *"the new member does not fit the ones already there
(leaf-vs-tree, size-skew)"* means the members have a structure yours does not.
**70.6% of containers with two or more members share no shape at all**, so
`do not share a shape` is the ordinary reply, not a bug: there is genuinely no
template to check against, and editing the file directly is the right move.

The plan declares two guards and both REFUSE rather than warn — `parses` (the
file still compiles) and `shape-preserved` (the member still fits the container,
re-derived from the written bytes). Neither claims the change is *correct*.

### Attaching prose — `txn_plan_annotate`

The commonest edit of all, measured: **comment prose is 50.2% of added lines**
against the table-entry case's 4.5%. Pass `node` (or `ref`) and `text`; newlines
become separate comment lines.

**The comment style is taken from the file, never invented.** Candidate prefixes
are sliced from real comments — in that file, or elsewhere in the project, since
style is a language-and-project property — and each is validated by splicing your
actual block at the actual position and requiring the code to be unchanged. A
shebang is excluded as a donor. If the style is borrowed from another file the
answer says so.

Two guards, both refusing rather than warning: `parses`, and **`comment-inert`**,
which `parses` cannot replace — prose carrying a comment terminator can close the
comment early and turn the rest into code, and the result may parse perfectly.

**`txn_apply` refuses a plan that was never previewed** (rule `unpreviewed`). On a
machine transport the preview is the only step between proposing an edit and making
one.

Apply verifies **late**, at apply time, not at plan time: generation match, refs
resolving witness-clean, stamp CAS, no dirty buffers. Those four are the precondition
that lets a machine apply at all. A refusal there is the guarantee working — read it,
do not route around it.

`declined` rides in every plan/preview/apply answer, with its evidence field present
even when empty, so "nothing was declined" and "the ledger was not filled in" stay
distinguishable.

### The loop, not the four steps

One plan is one turn of a loop, and the loop matters because **an apply invalidates
the world you planned against**:

1. **Locate, and take the `ref`.** `node_find` / `node_at`, then carry the durable
   `ref` from the row — not the `id`. Ids embed line numbers and move under every
   edit; a ref survives a rename and drift.
2. **Plan.** `txn_plan_moveset` takes a SET (`seed` ids and `seed_refs` refs,
   unioned), `txn_plan_optimize` its own subject, `txn_plan_declare` a container
   plus a payload, `txn_plan_annotate` a definition plus prose. Writes nothing.
   ⚠ A ref that resolves WITH a caveat — drifted witness, apparent rename, ordinal
   match — is a `ref-caveat` **note** on the read side and a **refusal** here. The
   write side is stricter than the read side ON PURPOSE: a wrong answer is
   recoverable, a wrong edit is not.
3. **Preview.** Not optional — apply refuses `unpreviewed`. Preview re-checks the
   generation itself; `dryrun` does not, so a stale plan would otherwise diff
   today's disk against yesterday's offsets and print a confident, wrong patch.
4. **Apply**, then `txn_undo { journal = <its subject.journal> }` if needed.
5. **Now re-derive.** The apply bumped the graph's generation, and a plan handle
   **dies with the generation it was planned against** — so every other plan you
   were holding is now dead, and every `id` you were holding has moved. Go back to
   step 1 and re-locate by ref. Do not batch plans across an apply.

Two more properties of the handle, both deliberate: it is **session-scoped** (it
dies with the server, like an `id` and unlike a `ref`), and the registry is
**capped** — a long-running server drops the oldest, and an evicted id refuses by
name rather than resolving to something else.

**A refusal is a question, not an obstacle.** Read its `rule` and `remedy`: some
refuse for want of a PREMISE you can supply, and supplying it is the sanctioned
path. Routing around a refusal — re-planning to dodge it, editing the file
directly — discards the only guarantee that separates this from a text editor.

## Live defects — know these before driving writes

- **CART-0582 (P1)**: journal entry ids are `os.time()`-granular and the entry file is
  overwritten. **Two applies of the same verb to the same root inside one second
  destroy the first's undo.** Space out applies, or check `journal_list` after each.
- **CART-0583**: `txn_plan_moveset` is not marked `mutates`, so it answers on a
  read-only host — and planning still clears the live move-set. Planning is not
  side-effect-free on an interactive session's state.
- **CART-0579**: refusal evidence double-counts sites (a site matching two ways is
  listed twice), so `"candidates existed at N site(s)"` overstates N. Count the
  distinct lines in `evidence.sites`, not N.

## What not to claim

Language support is **per-language and uneven**, and a verb working on Lua says
nothing about Ruby. `graph_info` reports the graph's own frontier; `census` and
`externals` report what was not resolved. Check before generalising.

**Before you do anything by hand, read `references/questions.md`**: every instrument in `tools/`, indexed by the
QUESTION it answers (which client request reaches which handler, what a handler sends, which records are unused,
did the grammar change the tree, …), the in-process calls that answer a question, and what was done by hand and
still has no tool. It is FENCED (`tests/questions_index_spec.lua` fails when a tool is missing from it), so unlike
the files below it cannot go stale by omission. Standing rule (user, 2026-09-26): find what cartograph can do for
you first, and write every discovery about its capabilities there in the same commit.

The other `references/` files document the **interactive** surface, not this one. Do not quote their
tables as current without checking — but the four files are not equally stale:

- `commands.md`, `reading-output.md` — pinned at `6ad0701` (2026-07-30), **not**
  re-verified since. Treat every table as a claim to re-check.
- `languages.md` — same pin; §7 (the write side) re-checked at `730a2c9`.
- `refactoring.md` — run-verified at `6ad0701`, **re-checked at `730a2c9`**: all 24 API
  entry points still exist and the four behavioural warnings still hold. Every claim in
  it is marked `[re-checked]`, `[as observed]` or `[FIXED since]`, so you can tell which
  treatment it got. This is the one to trust, and the only document for the six write
  verbs that have no verb here.

## Drift check

This file describes the agent surface at:

```
commit  730a2c9   langs: the third capability axis — and a fence that reads a grammar's NAME
```

Verify before trusting the verb list:

```bash
git -C <repo> log -1 --format='%h %cd %s'
nvim --headless -u NONE -l tools/mcpserve.lua <root> <<< '{"jsonrpc":"2.0","id":1,"method":"tools/list"}'
```

If `tools/list` names verbs this file does not, the file is behind.
