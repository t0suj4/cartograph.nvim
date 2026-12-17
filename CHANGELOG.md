# Changelog

Breaking or client-visible changes to cartograph's surfaces. Internal changes are in the git log.

## 2026-12-17 — a loader asked for one entry by name reaches that entry alone (CART-2410)

- `edges_callers` / `edges_callees`: `local e = tb.load('mutant'); e.claim(v)` was linked to the `claim` of every file in the
  loaded directory. Where the loader is seen to file each path under its base name and to look it up by its own parameter,
  a call with a known string now links that file's function only. Answers LOSE rows by this (86 on cartograph's own repo).
  A computed name, another key or a cached record keeps every entry.

## 2026-12-17 — toolbelt: `conserve-check`, flowpath's conservation checker (CART-2404)

- `toolbelt.lua run conserve-check - file=<cert.json>` checks a `conserve/1` certificate: does every path from a removal
  consume the item exactly once? It answers as `flowdump conserve` does: verdict, witness path, unsettled effects, and every
  reason a certificate is refused. It reads the certificate only; cartograph does not produce certificates.

## 2026-12-17 — flowtype dump: `load`, `loadstring`, `loadfile` and `dofile` record their call (CART-2411)

- Such a call of unknown code left only a copy of its arguments into the unknown-code channel. The dump now also holds the
  call as written: a `call` of the native, with its position, tagged `native:twin` like `pcall`'s. No computed value changes.
  A `load` of a literal still has none: its code is in the dump.

## 2026-12-17 — flowtype: `until` reads the locals its loop body declares (CART-2412)

- In `repeat local n = g() until h(n)` the value analysis and its dump read an outer `n`, or the global `n` when there was
  none. They read the body's `n` now. Dumps of trees without such a loop are unchanged.

## 2026-12-17 — a loop through a file's own alias of `ipairs` is followed (CART-2409)

- `local ipairs, pairs = ipairs, pairs` at the top of a file, the addon idiom: a loop over a table of functions written
  with that name is now followed like the builtin's. Any other binding of the name in the file refuses, as before; a
  `local ipairs` with no value, which was taken for the builtin, now refuses too.

## 2026-12-16 — a required module indexed by a key reaches the functions it returns (CART-2348)

- `local ops = require 'x'` and `ops[k](…)` (also `pcall(ops[k], …)` and through a once-assigned local): the call now
  reaches the functions the file returns, hedged rows with prov `population:module-record:open`. A string key selects one;
  `ops[KIND[k]]`, KIND a table of strings written nowhere else, selects the ones it names. `ops[k].run(…)` is not
  followed and stays a `dispatch-root-untyped` note. Lua only.

## 2026-12-16 — `edges_callers` says where a loaded file's callers may be missing (CART-2345)

- Two more notes of premise `dispatch-gap`, never rows. `loader-unfolded`: a call goes through a file loaded by a path
  that does not fold (`vim.fn.getcwd() .. '/tools/bench.lua'`), and the written end of that path is this function's file
  or directory; the note names the call, the path, why it did not fold and the load's line. `loader-layer-outside`: a
  loader that reaches this function also reads a directory outside the tree, so its rows are a lower bound; the note
  names each such directory.

## 2026-12-16 — a directory of modules a loader globs and runs is followed (CART-2344)

- `for _, path in ipairs(vim.fn.globpath(dir, '*.lua', false, true)) do local ok, d = pcall(dofile, path) …`, and later
  `d.derive(x)` or `pcall(d.derive, x)`: the call now reaches the `derive` of every file the directory holds, through the
  lists, maps, returns and arguments the record passes on the way, across files. Rows have prov `population:loader:open`.
  A directory outside the tree (the user's config, an argument) is named in `data.dispatchload.globs[i].outside`.
- A save that adds, edits or removes a file in such a directory re-derives these rows.
- A loader asked for one entry by its name still reaches every entry. Lua only.

## 2026-12-16 — a file loaded by a path built from its loader's own location is followed (CART-2344)

- `local here = debug.getinfo(1, 'S').source:sub(2):match('^(.*)/[^/]*$')` and `dofile(here .. '/bench.lua')`: the path
  now folds to the file. The load is a hedged import (`via = self-path`), and `bench.f()` through the local it is bound to
  (or on the load itself) reaches `f` in that file: rows with prov `self-path`, tier `inferred`. Paths built from the
  working directory, an argument or a glob are not folded; `data.loadpath.why` counts them by reason. Lua only.

## 2026-12-16 — a list of subscribers reaches the functions appended to it (CART-2343)

- A registrar may also APPEND: `table.insert(M._subs, fn)` or `X[#X + 1] = fn`. The loop that runs the list now reaches
  every function appended to it, in any file: rows with prov `population:registry:open`.
- `edges_callers` has a new note, `registry-unkeyed` (premise `dispatch-gap`): this function was appended to a list whose
  reader was not followed. It names the registering call and the list; nothing is claimed as a row.
- Fixed: a string-key read of a registry held in a plain local (`D['k'](x)`) was not seen as a read.

## 2026-12-16 — a table filled by a registrar reaches what was registered (CART-2342)

- Where `M.register(name, def)` writes `M.OPS[name] = def`, the code that reads the table (`M.OPS[k].run(x)`, `T[k](x)`,
  `pcall(T[k], …)`, through a local or in a loop) now reaches every function the registrar's calls hand it, in any file:
  hedged rows with prov `population:registry:open`. The registrar is recognised by its body, never by its name, and only
  calls the graph resolves to it count. A string-literal key selects its own registrations. Lua only.

## 2026-12-16 — a loop over a table of functions reaches the functions it calls (CART-2340)

- `for _, p in ipairs(M.PASSES) do p.run(x) end` (also `pairs`, `h(x)` over a list of functions, and `pcall(p.run, x)`) now
  links the looping function to every arm the iterator visits: hedged rows on `edges_callers` / `edges_callees` with prov
  `population:dispatch-table-all:open`. `ipairs` reaches the positional arms only. Those functions answered `refused` or
  `frontier` before. Lua only.
- `T[i].run(x)` over a positional table (`{ { run = f }, … }`) now reaches its arms too (`population:dispatch-table`); they
  were counted as arms with no node.

## 2026-12-15 — edges_callers names the dispatch reads it could not follow (CART-2345)

- A function reached through a dispatch table that cartograph cannot follow answered `escapes` with no site. Three new
  notes (premise `dispatch-gap`) name each such read, what is missing and the step that would decide it:
  `unnamed-arm` (a table's arm is an import, or one of several same-named definitions), `dispatch-alias-unfollowed` (the
  read goes through a local that is assigned again) and `dispatch-root-untyped` (the table is a parameter, a call's result
  or a required module, where a table holding the function is seen to arrive). They are notes: no row, tier or absence
  changes.
- An `escapes` premise (on `edges_callers` and on a `cone` over callers) now carries evidence: each table literal that holds
  the function, its key, and the sites that index the table (`reads`) or hand it on (`leaves`). Lua only; the evidence
  stays null where no table literal holds it.

## 2026-12-13 — flowtype sees a Factorio mod's engine globals and engine-called handlers (CART-2396)

- With the lua-factorio profile active and an `effects/1` artifact for the mod's declared `factorio_version` (2.0 and
  2.1 ship, generated by the new `tools/effectsdistill.lua` from runtime-api.json), the flowtype value analysis seeds
  the engine globals (`game`, `script`, `remote`, `defines`, `storage`, …) with an outside value, and seeds the
  parameters of every handler a registration idiom hands to the engine (`script.on_event` / `on_init` / `on_load` /
  `on_configuration_changed` / `on_nth_tick`, `remote.add_interface`, `commands.add_command`): an `on_event` handler
  of a known event gets that event's payload object (scalar fields typed), others an outside value. They read empty
  before. A mod whose declared version has no artifact (1.1) is not seeded. `R.engineseed` reports what was seeded.
- Each such registration call is an entry contract (no-write, no-callback, cited to effects/1; listed in
  `R.entry_contracts` as `engine-registration:<site>`): the engine keeps the handler and calls it itself with its
  payload, so the call no longer hands the handler to unknown code and its parameters hold only the payload (BNW:
  handlers escaped 24/24 -> 1/24, tainted ports 5,746 -> 5,450 against 2,485 unseeded).

## 2026-12-13 — externals lists a base's busiest members, and says when it cut (CART-2393)

- The `externals` verb kept the first 8 members of each base in hash-iteration order (not the busiest 8, and possibly a
  different 8 per process) and said nothing when a base had more. Members are now ordered by call count, then name,
  before the cut; a clipped row carries `members_clipped = true` beside `distinct_members`, and a `members-clipped` note
  names each clipped base with what was shown of how much (e.g. `player 8 of 13 members (21 of 26 member calls)`).
  The new `members` argument (default 8) raises the cut.

## 2026-12-11 — a bare block and a loop's own declaration have their scope (CART-0401 / CART-0362)

- A block standing alone as a statement (`{ int x = 2; … }` in C/C++, `{ let x = …; }` in JS/TS, a Java/Go/PHP/odin
  `{ … }`, a bash `{ …; }` group) is now a region of its own (a row of kind `block`) instead of one folded row, so a
  declaration inside it no longer reaches past it: `return x` after the block reads the outer `x`. A three-part loop
  that declares its variable (`for (let i = 0; …)`, `for (int i = 0; …)`) scopes that declaration to the loop (row
  regime `loop`), and its head is read at its condition; `var` and plain-assignment inits are unchanged. Lua and the
  other languages are unchanged. Reaching-definitions answers (`why`, data flow, the IR) change accordingly. Cache
  VERSION 448.

## 2026-12-06 — a Ruby callback symbol registers its method (CART-2383)

- `before_save :normalize_title`, `validate :sane` and the other declared callback verbs (ActiveRecord's model and
  commit callbacks, `before_`/`after_`/`around_action`, ActiveJob's perform/enqueue callbacks, `validate`) now link the
  declaration to the same file's `Owner#normalize_title`: a `reg` edge with `via = 'callback'`. An `if:` / `unless:`
  symbol gets the same edge with `cond = true`. Those methods no longer read as unreferenced (discourse app/models:
  235 registrations). `validates` (attributes), `prepend_`/`skip_*_action`, `on:` and callbacks given as a string, lambda
  or object are not read. Cache VERSION 447.

## 2026-12-06 — while the index streams, references and call hierarchy say the answer is partial (CART-0564)

- During a streaming open (a parallel extraction's chunks, a warm open's shards, the module stubs before them),
  `textDocument/references`, `callHierarchy/incomingCalls` and `callHierarchy/outgoingCalls` answered from an incomplete
  call graph, and an empty list read as "no references / no callers". They now fail with LSP `RequestFailed` (-32803),
  with a message naming the progress (`the index is still building (3/10)`) and `data.partial = true`; asked again once
  the stream settles, they answer. Preparing the call-hierarchy item still serves. A handler's refusal keeps its error
  code through both the in-process server and `tools/lspserve.lua`.

## 2026-12-06 — a PHP closure's writes are not guarded by the `if` around it (CART-2385)

- PHP's guard analysis stopped at a closure only under an old grammar's node name, so a write inside
  `function () { … }` was credited with the guards of the `if` around the closure's DEFINITION. That made it read as
  set-once (`gw` 3), or as guarded by a parameter (`gp`), though a closure runs whenever it is called. It now stops at the
  closure, as it already did at an arrow function (mantis: one edge loses a `gp`). Cache VERSION 446.

## 2026-12-06 — a rails scope is a class method (CART-0369)

- With the rails pack, `scope :published, -> { … }` now defines the class method `Post.published`, so
  `Post.published` and a chained `….published` resolve to it (discourse app/models: 162 scopes, 133 calls newly
  resolved). The body must look callable (a lambda, a `lambda {…}` / `proc {…}` call, or a name); `scope :x` alone
  defines nothing, as in Rails. A call on an untyped receiver whose name several models' scopes share is now refused
  as ambiguous, naming them, where it was unresolved. Cache VERSION 445.

## 2026-12-06 — a rails association defines what ActiveRecord defines (CART-1127)

- With the rails pack, `belongs_to :x` and `has_one :x` now also define `reload_x`, `reset_x` and — unless the
  association may be polymorphic (`polymorphic:` with any value but a literal `false`/`nil`, or a `**opts` splat) —
  `build_x`, `create_x`, `create_x!`; `belongs_to` adds `x_changed?` and `x_previously_changed?`. They were missing, so
  a call to one stayed unresolved (discourse app/models: 2,503 new methods, 9 calls newly resolved). `has_many` and
  `has_and_belongs_to_many` define `<singular>_ids` / `<singular>_ids=`, singularized by `cartograph.inflect` —
  ActiveSupport's own English rules, distilled from the running inflector by `tools/inflectdistill.lua` and checked row
  for row against it; a name the translation refuses (an uppercase letter) defines no `_ids`. Generator output
  templates accept `${name}` where a name character follows. Cache VERSION 444.

## 2026-12-06 — a ruby attr_* belongs to its receiver (CART-1126)

- `singleton_class.attr_accessor :x` now defines the singleton accessors `Owner.x` / `Owner.x=`, no longer the phantom
  instance methods `Owner#x`; `Thread.attr_accessor :x` (a constant receiver) defines `Thread#x`, no longer one on the
  enclosing class; a value receiver (`base.attr_accessor :x`) defines nothing. Node names change for these accessors,
  and reads such as `ActiveSupport.error_reporter` now resolve (activesupport/lib: 40 accessors renamed, 32 reads newly
  resolved). Cache VERSION 442.

## 2026-12-05 — an LSP oracle reports how many of its items were answered (CART-0749)

- The shared oracle pool (clangd, lua-ls, fieldharvest) dropped an item whose query threw and counted nothing, so an
  oracle could compare fewer items and read clean. Every oracle's stats now carry `pool = { items, started,
  completed, dropped, errors }` (a deadline that cuts the pool short shows as started/completed below items); the
  same table is `on_done`'s third value, and fieldharvest attaches it to its own stats.

## 2026-12-05 — a bounded fixpoint that runs out of rounds says so (CART-0748)

- The two interface fixpoints of resolution (service markers, implementers pushed up the extends chain) and the
  key-accessor forwarder fixpoint left on their round counter silently, their maps incomplete. Exhaustion is now
  recorded (`data.unconverged`, `<fixpoint>:<lang>`) and the census report says `⚠ UNCONVERGED: …`;
  `keyaccess.accessors` returns it as a third value. The limits are unchanged (8x headroom measured on the largest
  Java corpora); the interface fixpoints have their own round limit (`FIXPOINT_ROUNDS`), no longer the chain-depth guard.

## 2026-12-05 — "who calls it" reads the unparsed files' bytes too (CART-1394)

- alibi (the evidence behind `edges_callers`' absence and the dead-code lints) asked the mention index whether another
  file names a definition, and that index holds PARSED files only — a caller inside a vendored bundle (a `*.min.js`)
  was invisible, silently. The unparsed files' bytes now answer it, as they already did for `mentions` (CART-1386):
  a name in none of them adds nothing; a name in one adds a `name-in-unparsed-file` frontier naming the files; an
  unparsed file that cannot be scanned (over the cap, a NUL byte) adds an `unparsed-unreadable` frontier naming it.
  One scan, `cartograph.frontierscan`, shared with `mentions`, reading the unparsed files once per graph generation.

## 2026-12-05 — Java: a lone same-package method that cannot take the call is refused, not linked (CART-2382)

- A call resolved to the only method of its name in a class of the caller's own package is now refused when its
  argument count cannot fit that method — `isValid(file)` (1 argument) had linked to `isValid(File, String, String,
  String)`. The refusal's rule is `arity`, its candidate is the method, and it carries `argc` and the method's
  `arity` (`n+` for varargs). A varargs method takes extra arguments (only too few for its fixed prefix refuses). The
  user's ruling. Cache v441.

## 2026-12-05 — the compile guard uses every installed Lua, and says when a version has no compiler (CART-1198)

- The `parses` plan guard's compile check (Lua) under a code whose version is NOT stated: every installed compiler now
  answers (LuaJIT, and each `lua5.x` present). One accepting -> the edit passes; every one refusing -> FAIL, the reason
  naming each version checked and each with no compiler here (`not checked — no compiler installed for Lua 5.3, 5.5`).
  It was no-claim on a LuaJIT refusal, so an edit putting a raw newline inside a string — no Lua compiles that —
  applied.
- Under a STATED version whose interpreter is not installed, the verdict is a no-claim saying `Lua X compiler
  unavailable` — LuaJIT's verdict is no longer borrowed as that version's (it used to pass whatever LuaJIT accepted).
  Nothing is installed by cartograph; the user's ruling: a target version may be missing and must be handled
  gracefully.

## 2026-12-05 — k8s: a debug / JMX listener started from a ConfigMap is found (CART-1392)

- The JDWP / unauthenticated-JMX listener findings (`k8s_findings`: debug-listener, debug-listener-jdk-dependent,
  jmx-unauthenticated) read only a container's literal command / args items and env values. The JVM options it
  takes from a ConfigMap — `envFrom: [{configMapRef}]` (every key) and `env[].valueFrom.configMapKeyRef` (that key
  only) — are now scanned too, against the ConfigMaps of the workload's own variant, and reported at the ConfigMap's
  line with the hop named (`… container app via envFrom (ConfigMap jvm, key JAVA_TOOL_OPTIONS) starts …`).

## 2026-12-05 — arity decides a chained Java call on an inferred receiver; refusal evidence carries argc and arities (CART-1385)

- `Beans.getBean(AttachmentChecker.class).isValid(file)`: the receiver's type was inferred (class-literal), but
  AttachmentChecker overloads `isValid` on arity (File / File, Set, String, Set), so the chain stayed refused. The
  return-type rounds now let the call's argument count choose among overloads of ONE class, by the arity pass's own
  rule (a fixed arity before varargs; a same-count type overload, or varargs beside a fixed arity, stays refused; two
  same-named classes are never chosen between). The design corpus's java-locator-callee arms all resolve as wanted;
  its negative guards stay refused. Cache v440.
- The `refusal-shadow` evidence sites (alibi / edges_callers) carry `argc` (the call's written argument count — a Lua
  `:` call's receiver not counted) and `arities` (each candidate's parameter count, `n+` for varargs): what shows an
  arity refusal is decidable.

## 2026-12-05 — luajs refuses a chunk LuaJIT itself rejects, with the compiler's message (CART-1209)

- The Lua -> JS emitter translated programs Lua's own compiler rejects — a module-level `break` became a JS
  `break;` that node cannot parse. Before emitting, the chunk now goes through LuaJIT's own `load` (text only,
  compiled and never run); a rejected chunk is one `compile` refusal carrying Lua's message (`no loop to break`,
  `jumps into the scope of local 'x'`, `undefined label`, `unexpected symbol near '/'` for 5.3's `//`), and the
  module aborts by name. A `<const>` / `<close>` attribute (not LuaJIT syntax) is now refused this way too.

## 2026-12-05 — a run option is declared once; an unknown one is refused, never dropped (CART-1189)

- `tactic.run` and `toolbelt.run` rebuilt their options from hand-listed subsets, so an option a layer did not list
  was silently dropped: `toolbelt.run` never forwarded `toolbelt_dir`, `ns`, `remembered` or a caller's `oracle`, and
  `approvals` once reached neither (the run read as a plain "stopped"). `tactic.RUN_OPTS` now declares every run
  option once; `toolbelt.run` forwards that set (plus its own `dir` / `entry`), and an undeclared key is refused by
  name (`tactic.run`: a failed result of class ill-posed; `toolbelt.run`: nil, why, 'ill-posed').

## 2026-12-05 — alibi's refusal evidence lists each call site once (CART-0579)

- The `refusal-shadow` blocker (alibi / edges_callers' absence evidence) emitted a refused call site once per route
  that found it, so a site matched both by candidate list and by name in file appeared twice and the `why` said
  "4 site(s)" for two. Each site is now one row: `matched` is the strongest route (candidate-list, then
  name-in-file, then truncated-tail) and the new `ways` lists every route that found it.

## 2026-12-05 — a broken ecosystem or profile module is an error naming it, not an absence (CART-2379)

- The ecosystem loader (`spec/ecosystem`) and the profile loader (`spec/profile`) read a module that RAISED while
  loading — or lacked its own dependency — as "no such module": no layout rules for that ecosystem, and a hand
  profile silently replaced by its distilled `.mpack` or a derived profile. Now only the module's own not-found takes
  today's path (nil / the `.mpack` / the derivation, unchanged); a broken one raises `module <name> is broken: <error>`.
  The schema-1 check, the module-cache eviction and the fallback order are unchanged. One discriminator,
  `cartograph.modload`, shared with `expr.spec_module` (CART-1156).

## 2026-12-05 — journal entries are ordered by a per-root sequence, not the clock (CART-2378)

- A journal entry id is now `s` + a monotonic per-root sequence (`s000000000007`), reserved atomically; each entry
  records `seq` and `parent` (the newest entry its writer saw), and `ts` stays for display only. Undo (`txn_undo`,
  journal.last / rollback / redo) follows the sequence: a wall clock that stepped back between two applies used to
  make the OLDER entry the undo target (and refused a rollback of the real newest as not-latest). Two writers that
  begin from the same entry show as a branch (`journal.forks`: two children of one parent), never a silent reorder.
  Existing journals are not migrated: their `<sec>.<usec>-<verb>` / `<epoch>-<verb>` ids sort below every new id,
  in their old order, and the first new entry names their newest as its parent. The entry format is version 2.

## 2026-12-05 — a Lua member name is no variable read (CART-1116)

- `use` edges (state atlas, dead-var, the write axis, reachability) no longer link a Lua MEMBER name to a variable of
  its spelling: `Log.debug_log(…)`, `storage.masks.space_collision_layer = …` and a def head `function Log.debug_log`
  had reached another file's global `debug_log` / `space_collision_layer` (or a same-file local). Lua's variables are
  bare names; a member is a table field — except through the global table: `_G.x` still reads the global `x`. The
  receiver itself keeps its use and field facts. Other languages are unchanged (a Java `Foo.PARSER` still names its
  field). Cache v439.

## 2026-12-05 — a Lua instance node's root key is its own file's (CART-2381)

- An instance node (`M.load = validity.memo { … }`, CART-1115) recorded its root key from the PREVIOUS file's scope
  model when its module had no function def before it, so the key read as a global and the module's own `M.load(…)`
  was marked inferred. Both now read the file's own model: that call is a plain resolution. Cache v438.

## 2026-12-05 — a Lua member re-exported by assignment keeps its callers (CART-1149)

- `M.term = erllit.term` (one target, one value, into the module table) is a RE-EXPORT: the module node records it
  (`reexp`), and a call of that member — `M.term(…)` in its own file, `alias.term(…)` through a require of the module,
  `require('…').term(…)` — resolves through the re-export's binding to the unique def in the bound module (a re-export
  of a re-export is followed). A binding beats a name join: a call the name join landed elsewhere is corrected, and the
  answer is not marked inferred. The module's own def of the member, a member assigned twice, a value that is no
  require binding, or a tie in the bound module leave the call as it was. This repository: 4 modules, 7 re-exported
  members, 1 call newly resolved (xmppspec.lua's `M.term(…)`, refused ambiguous among four `term`s before). Cache v437.

## 2026-12-05 — a durable ref follows a rename only to the SAME body (CART-1154)

- A ref (pins, the working set, journals, staged plans) now carries `body`: a hash of the node's text with its own name
  masked. Rename succession ("renamed? now 'X'") demands it of the successor. It used to demand only a unique SHAPE
  witness among what remained in the file, so once a function left its file a same-shaped sibling (`return x * 2` ~
  `return x + 1`) was followed instead; now that ref resolves `missing`. A ref minted without `body` keeps the
  shape-only rule. `store.witness_of(id)` gives the shape witness alone (did-you-mean's whole-graph scans use it).

## 2026-12-05 — a language spec that fails to load is broken, not absent (CART-1156)

- One loader, `expr.spec_module(lang)`, replaces seven copies of `pcall(require, 'cartograph.spec.' .. lang)`: only the
  module's own absence is nil, and a spec that raises on load (or for want of its own dependency) raises. retained,
  redundancy, hoistsetup (which read a broken spec as an EMPTY one), loopcost and the clone pair analysis now stop
  with the error instead of running blind.
- The `parses` plan guard still never raises over cartograph's own files (CART-1559): a spec that fails to load is a
  NO-CLAIM row naming the error ("whether it compiles cannot be checked here: cartograph's own lua spec failed to
  load: …"), where it used to read as "no compiler" and pass.

## 2026-12-05 — flowcheck's dynamic read reads what the core reads (CART-2037)

- `flowcheck` (the Lean checker's constraints transcribed) demanded, for a `loadDyn`, every field of each object the
  key may index — the metatable slot among them — so any dynamic read of an object with a metatable failed
  `untagged loadDyn:field*META(model)`. The core's `loadDyn` (Lua/Andersen.lean) reads only `DynField`s: not the
  metatable slot (`meta_not_dynCell`), the environment slot, the ghost slots or the hidden named fields at 2^31 and up;
  the Lean checker closes the same dumps. flowcheck now skips those fields under `loadDyn`; every other field is still
  demanded (a value dropped from a dynamic read's destination is still named a `loadDyn:field` failure).

## 2026-12-05 — a whole module called through the Neovim runtime's lazy namespace resolves (CART-1619)

- Inside `$VIMRUNTIME`, `vim.iter(t)` (29 calls), `vim.inspect(x)` (29), `vim.pos(…)` (10) and `vim.version()` (1)
  were marked external. `vim.iter` is the module vim/iter.lua — the runtime's own
  `setmetatable(vim, { __index = … require('vim.' .. key) … })` — and calling it runs the function its
  `setmetatable(M, { __call = … })` installs.
- A Lua module node now records a GLOBAL lazy namespace (`lazyg = { name, prefix }`, the `setmetatable` target being no
  local of the file) and the module's `__call` (`mcall`, for the table the file returns). A late resolver pass resolves
  a call `G.k(…)` the name rungs left unresolved — and that no definition in the tree assigns directly — through
  `require(prefix .. k)` to that module's `__call` node, inferred. A tree that declares no such namespace (a plugin) is
  unchanged.
- Measured on `$VIMRUNTIME/lua` (13,111 calls), HEAD vs this: exactly those 69 calls change, each to its module's
  `__call`; nothing else moves. The namespace reading ignores the `__index` body's key guard
  (`vim._submodules[key]`), as the per-file lazy namespace does: a `vim.k` whose module exists is that module. Cache v436.

## 2026-12-05 — worktree workers keep their tree-sitter parsers (CART-1617)

- Since nvim 0.12 + nvim-treesitter `main`, parsers live in the main profile's `<data>/nvim/site/{parser,queries}` and
  reach headless tools through `stdpath('data')/site` on the default runtimepath. A worker exports
  `NVIM_APPNAME=cartograph-<name>`, which moves `stdpath('data')`, so every tool in a worker lost the parsers nvim
  does not bundle (javascript, …) — and the worker smoke test, on Lua (bundled), stayed green.
- `tools/worktree.sh` now links the main profile's `parser/` and `queries/` into the worker's own data dir
  (`new`, `env` — which repairs a worker made before this — and a new `links <name>`; never over an existing dir;
  `rm` removes only those two links). `PARSERS` and `tools/bench.lua`'s bootstrap point at `<data>/nvim/site` instead
  of the dead `lazy/nvim-treesitter`. The smoke test also loads the javascript parser under the worker's NVIM_APPNAME.

## 2026-12-05 — a Lua module member assigned from a call is an instance node (CART-1115)

- The user's ruling: "mint M.load as its own instance node, with an instantiates link to the factory (validity.memo)
  recording the arguments; behavior comes from specializing the factory's returned closure on demand" — "a load is
  like a template instantiation". `M.load = validity.memo { … }` had no def, so `pm.load(…)` and
  `require('…profile').load(…)` reached nothing.
- Each top-level `MT.x = F(args)` into a Lua module table (one target, one value, the value a call; spec hook
  `module_instances`) mints a node named `MT.x`: kind `function` (every resolver and index admits it), not `decl` (it is
  the definition), no body and no df (behaviour is not decided at extraction), with `inst = { callee, call, args }`
  (spans). It is indexed under its own name and tail, so calls through the module binding, an inline require and the
  module's own `M.x(…)` reach it; profile.load and ecosystem.load are distinct targets. It joins no function range: the
  factory call stays owned by the module region.
- A new EDGE kind, `inst`: instance -> the def its factory call resolved to, `at` = the call span, `args` = the argument
  spans (a last resolver pass, an upsert, so relink keeps exactly one). validate.lua registers it; CHARTER.md's closed
  schema is now seven node kinds and five edge kinds.
- Measured on our own `lua/`, HEAD vs this, the same tree: 88 calls resolve that were refused (46 ambiguous, 41 blocked)
  or silent (1) — 73 to spec/profile's `M.load`, 14 to spec/ecosystem's, 1 to algebra/core's `M.path_less =
  M.lex_order(…)`; none moved off a target it had. Cache v435.

## 2026-12-04 — a near-clone family carries its generalizer's env (CART-1618)

- A family whose template claims a REPETITION (`?h1...`, domain `@h1.elem{0,}`) names its unit in the env generalize
  returned. `A.partition` kept it, but clones dropped it from the family records (`clones.families`,
  `clones.family_of`), so the family could not instantiate, match or classify its own members: a propagation through it
  was refused as "domain refuses h1: element 1: unresolved @h1.elem", and a template edit (`family_edit`,
  `family_steps`) dropped members for the same reason. The family now carries `env` (one per family, never merged —
  CART-1606) and classify / propagate / instantiate / migrate pass it (migrate's `opts.env` still wins).
- A propagation through such a family now reaches the renderer, which refuses for its own, real reasons — a repetition
  hole has no single site, the donor and the template disagree on arity (CART-1155).

## 2026-12-04 — the join of two keyed tables matches both sides (CART-2377)

- `A.join` of keyed tables had CART-1605's shape: the common fields in the left side's order, then one trailing hedge,
  matched by position — so a side that inserted a field anywhere but the end, or reordered, was refused by its own join
  (and its mapped values rebuilt the fields out of order). The key-aligned join is now taken only where both sides
  begin with the common keys in one order (`A.keyed_positional`, shared with generalize); elsewhere the positional
  join, which matches and rebuilds both. The vendored donor test that pinned the old template now expects the sound one.

## 2026-12-04 — a claimed repetition's own inner repetition is defined (CART-1606)

- When `A.generalize` claimed a hedge as a repetition whose UNIT itself claimed a repetition, the inner definition
  existed only in the throwaway env the unit was generalized in: the template referred to it (`@u.1.elem`) and refused
  its own members ("unresolved @…"), at need 2 and 3 alike. The unit's inner definitions now travel with the claim into
  the caller's env.
- They are NAMESPACED under the claimed hole (`h1.1.elem`, `h2.1.elem` for siblings): the repetition memo now keys on
  the name prefix too, so an answer computed under `u.` is no longer served to a claim that names its holes `h1.`.
  An inner name already defined differently in the env (one env reused across two generalize runs) makes no claim —
  the hole stays an open hedge instead of covering the other run's shape.

## 2026-12-04 — a keyed-table lgg matches every member it generalizes (CART-1605)

- `A.generalize` of keyed tables (distinct string-literal keys) aligned fields by KEY and emitted the common ones in the
  first member's order followed by one trailing hedge — but a `table` is matched by position, so a member that
  inserted a field anywhere but the end (`t(a,b,c)` / `t(a,x,b,c)`), deleted one, or reordered got a template that
  refused it, and instantiating that template with the member's own values did not rebuild it (measured in October:
  5.6% of consecutive function-version pairs in our history). The key-aligned template is now used only where it is
  sound — every member begins with exactly the common keys, in one order; elsewhere the kids take the sequence
  alignment (LCS anchors, a hedge where the members differ), which matches and rebuilds every member.
- The vendored donor test that pinned the old template for a REORDERED pair now expects the sound one and asserts both
  members match; a new case pins key alignment where it holds.

## 2026-12-04 — a direct tests/run.lua run isolates its own state (CART-0585)

- tests/run.sh gives the suite a throwaway state home (CART-0644), but running tests/run.lua DIRECTLY only warned
  "NOT STATE-ISOLATED" and let every journaling spec write fixture journals into the user's real state dir — a user
  record nothing prunes (57 such directories from 2026-11-24/25). A direct run now isolates itself: XDG_STATE_HOME and
  run.sh's three cache redirections, under nvim's own per-process temp dir (gone when nvim exits), with one stderr line
  saying where the state went. prun's worker homes carry the isolation marker, so they no longer print the warning.

## 2026-12-03 — tests/run.sh refuses a positional argument (CART-0980)

- `tests/run.sh foo` silently dropped the word and ran the whole suite. It now exits 2 naming the filter that works
  (`SPEC=foo_spec tests/run.sh`; a path or `.lua` is reduced to the basename), and its header lists the SPEC / JOBS
  usage. No caller in the tree passed an argument.

## 2026-12-02 — a C / C++ parameter name reads no variable (CART-2376)

- A parameter NAME inside a function type read as a variable: `int (*f)(int x) = h;` and a local prototype
  `int g(int y);` used `x` / `y`, and a header prototype's parameter linked a `use` edge to any file variable of the
  same name. c.lua / cpp.lua now declare a parameter's `declarator` field a non-read field (`spec.nonread_fields`,
  CART-0403) for `parameter_declaration`, `optional_parameter_declaration` and `variadic_parameter_declaration`; both df
  builders skip it, and the mention walk drops the var link for everything under it (`int *x`, `key[64]`), not only the
  field's own node. A C++ default argument (`int y = kmax`) stays a read.
- Measured on kitty, HEAD vs this: 10 `use` edges removed and 74 use sites gone, every one a false link — e.g.
  gl-wrapper.h's prototypes linked `type` to linux_desktop_settings.c's `var:type` 36 times; data-types.c's `module`
  parameters its file `var:module` 14 times. 9 df rows lose names: type-parameter names (simd-string.c's `key`, `data`,
  `data_sz`, `sz`) and struct field names inside macro misparses (`REMOVER(global_state.os_windows, …)` read as a
  declaration). A misparse that puts a real read in a parameter-name position (`FOO(x) bar(a * b);`) would lose it.
  Cache v434.

## 2026-12-02 — a C / C++ function pointer's name is defined (CART-2375)

- `int (*f)(int) = helper;` defined nothing in the dataflow (def `{}`, use `{f, helper}`): def position stopped at the
  function_declarator. It now continues through a parenthesized declarator to the name — `(*f)`, `(*fs[2])`, C++
  `(&r)` — and never into the parameter list or a plain prototype's name (`int g(int y);` still defines nothing). The
  extractor's oracle df says the same (dfparity agrees on the fixture).
- With the def in place, a call through such a local reaches CART-0066's plain-copy resolution: `f(1)` -> `helper`.
- Measured HEAD vs this on the same trees: kitty 8 of 71,205 df statements gain their def (`func` in simd-string.c's
  tests, `table` in window_logo.c); kitty (99,823 calls) and gforth (5,507) change no call. A NAMED parameter of the
  pointer type still reads as a use (`int (*f)(int x)` reads `x`): CART-2376. Cache v433.

## 2026-12-02 — a call through a plain-copy local resolves (CART-0066)

- `local f = helper; f(1)` (and `const f = helper`, `f = helper`, `f := helper`) was refused `fn-value`: only a local
  whose NAME matched a same-file function resolved. flow now records a statement whose whole effect is `D = U`, both
  bare names (row `cp`, carried by the coarse df as `st.cp` and by the df fold's `cp` column), decided from the tree:
  a call, a field, an index, an operator or a field target is no copy.
- The resolver follows the copy to the unique same-file function / method `U` names (inferred, as the local-name
  resolution is), and through a copy of a copy. It refuses as before when `D` has a second defining statement, the
  copy sits on or below the call's line, a function nested in the owner writes `D`, or `U` is a parameter.
- `callee_binding` returns the owner for a JavaScript `localdecl` too (its callers read only the regime).
- Measured, HEAD vs this change, the same trees: our `lua/` (75,175 calls), django-oscar (11,823), jquery/src (1,960):
  0 calls changed — none of their `fn-value` refusals is a plain copy of a same-file function (jquery's 32 read by
  hand: table lookups, ternaries, calls, function expressions). C's `int (*f)(int) = helper;` is not reached: flow
  defines nothing there (CART-2375). Cache v432.

## 2026-12-02 — a C aggregate with a macro in its head is minted (CART-0443)

- `struct __ec_align4 name { … };` and `struct DECLSPEC_ALIGN(8) name { … };` — a macro between `struct` / `union` /
  `enum` and the name — parse in the C grammar as a function definition whose body is the fields, so the aggregate was
  never minted. c.lua's `src_repair` now blanks the macro (and a function-like macro's argument list),
  length-preserving, and the aggregate is minted like a plain one (a `var` node). The gate is structural: a function
  definition whose declarator is a bare identifier, or a parenthesized declarator followed by a name and `{`; no valid
  C has either, and a decorated return type (`struct M(8) *f(void) {`) is left alone.
- Measured first, with extraction's `.h` rule: linux/include 43 sites in 6 files, wine 6; openfirmware, guile/libguile,
  gforth, dav1d, kitty, neovim/src, swipl-devel/src and otp erts 0. After: 0 in all. The typedef form
  (`typedef struct M S { … } T;`) had no C site and is not repaired. Cache v431.

## 2026-12-02 — analysis re-parses read the tree extraction repaired (CART-0441)

- Extraction runs the effective spec's `src_repair` (the base spec composed over the graph's packs) before it builds a
  node; the analysis seams re-parsed the raw bytes. On guile/libguile (packs `guile`), 1,209 of 2,892 untorn C
  functions had no `function_definition` at their row in a raw re-parse; through the new helper, 0.
- `ts.repaired_source(src, lang, packs)` / `ts.repaired_parser(src, lang, packs)` / `ts.effective_spec(lang, packs)`:
  the bytes, parser and spec extraction used. Repairs are length-preserving, so node offsets still index the caller's
  own source.
- Routed: expr (its private repair loop now uses the pack-composed spec, and its one-entry cache keys on packs), lens,
  nilflow (`null_derefs` takes `opts.packs`), lint's member-leak and null-deref rules, atlas's write-site scan,
  cloneextract's statement-line walk, versionfloor (`scan` takes `packs`). Seams that parsed raw bytes (nilflow, lint's
  member-leak) now also read parseview's view, as extraction does. Write paths (optapply, txn) are unchanged.
- Visible change: a function inside a macro-headed C++ class, or a guile primitive, is now found by these analyses
  (nilflow names the method instead of `?`; lens and expr answer instead of refusing).

## 2026-12-02 — JavaScript name minting asks the exact tier first (CART-2372)

- cloneextract's fresh-name mint (the helper's hole parameters) takes boundat's SCOPE tier for a JavaScript donor
  (CART-2371's mapping), asked by the donor's NAME, and falls back to the FLOW tier where the scope graph cannot place
  the donor (an arrow bound to a const) — then the donor's parameter list, as before. The exact tier sees a function
  DECLARED in the body (`function hp1() {}`), which no flow row records: that name is no longer handed to a parameter.
- boundat's `fn_path` / `binds_in` / `fresh_by_path` take an optional function name: without one, the nearest
  declaration above the line wins — for an undeclared donor, some other function. Lua's calls pass none and are
  unchanged; JavaScript's outrun check (`reads_below`) is unchanged.

## 2026-12-02 — JavaScript gets boundat's scope tier, hoisting included (CART-2371)

- The algebra's scope graph had one language mapping, Lua. JavaScript now has a template table
  (`A.SCOPE_TEMPLATES.javascript`): `const` / `let` as the sequential let, parameters, 18 scope node kinds, and a fifth
  REGION in the builder, `hoisted`, with a target — a `var` declares into its nearest function scope, a function
  declaration into its nearest block. Lua's four regions could only declare into the current scope or a fresh child;
  hoisting declares into an ancestor.
- The CART-1002 experiment's fixture (9 declarations, 11 references): 9 resolved on the four regions — `helper`, called
  before its function declaration, and `var w`, used after its block, missed — and 11 of 11 now. A `let` read before
  its declaration, a `var` outside its function and a block's function declaration outside its block stay unresolved.
- `boundat.of(src, file, 'javascript')` builds the scope tier for a JavaScript file and `boundat.for_fn` hands it over
  when given the source; contract.lua's reader-grammar and scope-mapping prerequisites now read PRESENT for
  javascript. Mapped: one declarator per statement, identifier parameters, plain `function name() {}`; not catch
  parameters, `for … of` variables, class names, imports. No caller switched tier: cloneextract's mint stays on the
  flow tier for JavaScript.

## 2026-12-02 — a cross-file refusal names every file-local, sorted (CART-2370)

- extract-helper's cross-file refusal ("reads file-local `X` — cannot move it to another module", and the family's
  "— it cannot move to a shared module") named the first file-local a pairs() walk met, so the same refusal read
  `optext_is` on one run and `unparen` on another (lua/, go_nil_operand) and a diffed fold report moved with nothing
  moving. It now names every one, sorted: one name keeps the wording, several read "reads file-locals `a`, `b`".

## 2026-12-02 — two more callers on boundat's tiers (CART-2369)

- `clones.bound_by_enclosing` (is a divergence an `upvalue` or `no-local`?) asks boundat's flow tier for each enclosing
  level's own bindings. It read `eo.stmts`, but `expr.of` keeps the rows at `eo.fl.stmts`, so only an enclosing
  function's PARAMETERS were ever seen: a closure reading the encloser's `local op = …` was `no-local`. lua/: upvalue
  2 -> 5 (cinterp's `vmap#cb`, reading `op`); cppmodern unchanged (0 / 177).
- cloneextract's outrun check (`reads_below`: must the helper go above a binding it reads?) asks Lua's scope tier: only
  a local DECLARED at or below the insertion line in the helper's own scope outruns it. A global assigned below is
  resolved when the helper runs, a forward-declared local above is in scope, and a copy's own nested `local function`
  moves with the body. lua/: sinkflow's `collect` / `collect_scoped` now plans (refused on its nested `rec`);
  cppmodern unchanged. A redeclaration below still refuses.
- `plan_family`'s outrun check NEVER FIRED: it read `plan.members`, which is filled after the check. A family helper
  above `pick1` reading a `local MARK` declared below it planned. It now checks the members being folded.
- hoistclosure stays where it is: a write gate would demand the scope tier, and outside Lua that only refuses.

## 2026-12-02 — boundat answers every language, and says which tier did (CART-1002)

- `boundat` — "what is bound here" — was Lua-only (the algebra's scope graph). It now has a second evidence source,
  the FLOW tier: a function's parameters, its rows' defs and its spec's loop binders, unioned over every function node
  nested inside it, for any language with a flow spec. Every handle carries `tier = 'scope' | 'flow'`; a flow answer
  is `bound` or `not seen`, never `unbound` (measured blind spots: JS destructured parameters, `catch (e)`,
  declaration names, Python's `with … as`). `boundat.for_fn(store, fn_id, opts)` picks the tier and REFUSES when the
  caller demands `scope` (the default) and only `flow` answers; every scope-only query refuses a flow handle by name.
- cloneextract's name mint takes the flow tier outside Lua, ADDED to the donor's parameter list: a JavaScript donor's
  body local `hp1` no longer becomes the helper's hole parameter too. On jquery and mootools no JavaScript clone pair
  plans at all (18 refused by other gates, before and after), so the measured payoff there is zero; ghost's
  measurement exceeded the 3 GB cap and was not run.

## 2026-11-28 — a class head split by a conditional group (CART-2365)

- v8 trusted-pointer.h writes `class TrustedPointerMember` / `#ifndef V8_ENABLE_SANDBOX` / `: public TaggedMember<T>` /
  `#endif` / `{`: tree-sitter reads a function_definition whose type is the bodyless class and whose body is the class
  body, so every member is a statement (its `friend class IndirectPointerSlot;` was the last 12 binder:declaration rows
  on v8 src/objects). cpp's class-macro repair now takes such a head the way the brace repair takes a split brace: the
  first arm stays, the directives and any `#elif` / `#else` arm are blanked, length-preserving.
- v8 src/objects: exprcensus 359 -> 347, binder:declaration 12 -> 0; 12 torn functions become the class and its method.
  cpp / cppmodern / gridgate unchanged. Cache v430.

## 2026-11-28 — a C++ member prototype is no free function (CART-2364)

- A member declared but not defined in a class body is a field_declaration and mints nothing — except where tree-sitter
  parses it as a `declaration`: constructors and destructors (`Mem(); ~Mem();`), template-headed members (`template
  <class T> static int Add(T x);`) and members split by a decoration macro (`V8_EXPORT_PRIVATE static
  MaybeHandle<C> Put(…);`, no ERROR). The interface query minted those as bare free functions (`function Mem`, decl).
  `spec.skip_def` now also vetoes a prototype, and cpp vetoes a declaration directly in a class body (or under a
  template header there). A `friend` function prototype and free prototypes are kept.
- 7kaa nodes 9576 -> 9310, colobot 6261 -> 5907, v8 src/objects -1072 — every removed node a `decl` prototype, none
  added, refs unchanged (prototypes never index). Counts and struct re-pinned. Cache v429.

## 2026-11-28 — the repair guard counts classes before bytes (CART-2363)

- The C / C++ source-repair guard (CART-2357) took a round only if the bytes under ERROR did not grow. That refused a
  correct repair: v8 instruction-stream.h's `V8_OBJECT class InstructionStream` stayed a function body because, as a
  class, its X-macro members parse worse (356 bytes against the wreck's 138) — and since CART-2360 its `friend class
  Factory;` read as 138 binder:declaration rows. A round is now scored by its TOP-LEVEL CLASSES first (with a body,
  not inside a class body, a function body or an ERROR), then by bytes: a repaired class is one more; the string.h
  cliff is a collapse of them, and a class left unclosed swallowing the next ones is a drop too.
- Measured against the alternatives in the ticket: an untorn-definition count re-tore ordered-hash-table.h's classes
  and could not see a swallow; discounting errors inside class bodies took a swallow (string.h lost FlatStringReader);
  accepting any span that adds a class reopened the string.h cliff.
- v8 src/objects: torn functions 970 -> 738, untorn methods +3, untorn types +5; exprcensus 1044 -> 359
  (binder:declaration 138 -> 12, missing:preproc_function_def 669 -> 248, missing:declaration 42 -> 17,
  extra:preproc_function_def 113 -> 0; no class rose). Lost: two `#define`s inside code.h's class body (an `#if`
  there no longer parses as macro definitions) and a `V8_OBJECT_END` phantom var now torn. The 12 rows left are
  trusted-pointer.h, a base clause inside `#ifndef` in a class head (CART-2365). cpp / cppmodern / gridgate unchanged.
  Cache v428.

## 2026-11-28 — two more class-head macro shapes repaired (CART-2362)

- cpp's class-macro repair also blanks a macro before `template` (`V8_OBJECT template <class Derived>` then `class
  SmallOrderedHashTableImpl : public SmallOrderedHashTable {`) and a macro before a specialization's name (`class
  V8_GSL_POINTER Tagged<Weak<HeapObject>> : …`). Both sit inside an ERROR, each a sibling sequence no valid C++ has:
  a type name followed by the keyword `template`, and a bodyless class specifier followed by a template name.
- gridgate cpp gains both as HEADs (11 now, 4851 cells): raw, each wrecks all 441 of its cells; repaired, every
  analyzer class stays zero.
- v8 src/objects: torn functions 1027 -> 970, methods 7154 -> 7190, untorn types +10 (ordered-hash-table.h's classes,
  pod-array.h); exprcensus unchanged. Two pre-existing gaps the un-torn classes exposed are filed: a templated or
  decorated member prototype mints a bare free function (CART-2364), and the repair guard refuses a correct class
  repair whose body's X-macro errors cover more bytes (instruction-stream.h; CART-2363). Cache v427.

## 2026-11-28 — a C++ union is a class (CART-2359)

- cpp's enclosure walks named class_specifier and struct_specifier only, so a member function defined inside a union
  was a free function under its bare name. A union is now a class to all of them: its members are methods `U::f`
  (inline and out of line; an unnamed union's keep the bare name), a bare call inside one names the union's own
  member, its fields type a receiver (`p->step()` with `Foo *p` a union field), a specialization's member never reads
  its field as a same-named global, and a file-scope union is no loose-statement region. v8's backing-store.h
  `union TypeSpecificData`: its constructor and destructor are methods now. cpp / cppmodern unchanged. Cache v426.

## 2026-11-28 — the decoration-macro repair blanks macros only (CART-2360)

- The C / C++ repair for a decoration macro in a declaration's head (CART-2225) picks which of `A X name(` is the macro.
  It now never blanks a keyword — the set is the grammar's own (`tsutil.keywords(lang)`: tree-sitter's keyword tokens,
  116 for cpp; `friend` is an ordinary name in C) — so `friend class X;` in a still-wrecked class body stays instead
  of becoming a forward declaration. cpp's class-macro repair uses the same derived set in place of its hand list.
- A qualified name or a keyword in the ERROR is the type, so the lead is the macro (`V8_EXPORT_PRIVATE std::ostream&
  operator<<`, `V8_INLINE_STATEMENT return`); a lead proven a decoration elsewhere in the file is the macro
  (`V8_EXPORT_PRIVATE static Address f` beside `V8_EXPORT_PRIVATE static void g`); and a class, a `using` alias or a
  template type parameter the file declares is a real type.
- v8 src/objects blank census: `friend` 16 -> 0, `std::ostream` 13 -> 0, `Address` 1 -> 0; real types no longer
  blanked: CppType 8, Tagged 6, T 3, HeapObject 3, Derived 2, RawData 1, Allocator 1; the macros blanked instead
  (V8_INLINE +23, V8_EXPORT_PRIVATE +14, V8_NO_UNIQUE_ADDRESS +1). cpp / cppmodern matrix rows unchanged. Cache v425.

## 2026-11-28 — a C++ lambda is a function node (CART-2358)

- A lambda bound to a name (`auto f = [&]{ … };`) or passed as an argument (`for_each(…, [&](int x){ … })`, named
  `for_each#cb`) mints a function node, so its body has rows, its calls an owner, and a call of the binding resolves to
  it. Before, flow stopped at `lambda_expression` and nothing held the body (java's CART-0406 hole).
- A lambda is no member: it keeps its bare name, kind function, in an inline method and an out-of-line one alike.
  Class-qualified, `w.f()` from an unrelated class resolved to it and its own call was refused.
- A lambda bound inside a function is no other file's name (js's CART-2311 rule, `fnlocal`) unless its value escapes:
  a bare `helper(2)` in another file no longer binds to it, or turns ambiguous beside the real `helper`.
- gridgate cpp: norow 747 -> 0, every analyzer class on the grid is zero. colobot: nodes +44, refs 9807 -> 9885,
  rows +173 (14 calls of a local lambda that were refused now resolve). Cache v424.
- Not done: a bare call in one function still binds to another function's local lambda IN THE SAME FILE — the gap js
  has too (CART-2361).

## 2026-11-27 — a macro before `class` is repaired in every wreck shape (CART-2357)

- cpp's source repair for `MACRO class Foo …` (CART-1891) required the misread function's DECLARATOR to be the
  keyword. Error recovery picks the wreck's shape by token length and by the base's spelling: a base name of 6+ bytes
  (`: public HeapObject`, v8's usual one) puts `class` inside an ERROR; `ns::Base`, `Base<T>`, two macros, a
  multi-base `struct` (read as a declaration) and a macro-headed class INSIDE a class each give another shape. The
  gate is now one tell for all of them: after the macro type, a run of identifier-like tokens ending in `class` /
  `struct` / `union` spelled as an identifier node (no C++ token can be). A type spelled as a keyword (`friend` in a
  still-wrecked body) is never the macro. `M class Fwd;` no longer mints a torn `var class`.
- Every cpp source repair is now GUARDED (`tsutil.guard_repair`): a round that grows the bytes under ERROR is taken
  span by span, keeping the blanks that do not. Error recovery is a cost cliff — in v8's string.h, repairing all 13
  macro-headed classes at once made the whole include guard one ERROR; the guard holds back the one class that tips it.
- v8 src/objects (459 files, v8 0646faaa): torn functions 3958 -> 989 (member prototypes of wrecked classes, now
  inside their class); untorn methods 7029 -> 7154; untorn types 971 -> 1394; exprcensus disagreements 2142 -> 906
  (binder:declaration 109 -> 0, missing:declaration 946 -> 42, missing:preproc_function_def 874 -> 669,
  extra:struct_specifier 18 -> 0; no class rose). Lost: 2 types torn in string.h (`ObjectTraits<SlicedString>`,
  `ObjectTraits<ThinString>`) where the guard holds a class back. gridgate cpp: the `preb` head's 441 cells are clean.
  Cache v423.

## 2026-11-27 — a C++ grid with class heads; the grids run in the suite (CART-1892)

- `tools/gridgate.lua cpp`: a C++ grid (tools/genmatrix.lua) of 3,969 cells — 8 control forms x 7 shells x 5 bodies
  x chain, minted in 9 HEADS (free, plain class, out-of-line, `class MACRO Foo` and `MACRO class Foo` each with and
  without a base, inner class, namespace). A cpp cell is looked up by its exact node name and checked for its BOX
  (the class chain around it), so a class dissolved by a macro head (TSGAP-0007) fails at mint instead of passing
  under a bare name. Coverage reads the tree after the spec's `src_repair`, as the extractor does; the raw grammar's
  wreck is pinned apart as `grammar:wreck:<head>`.
- First mint, pinned: CART-1891's repair misses `MACRO class Foo : public Base` when the base name is 6+ bytes
  (tree-sitter's error recovery picks a different wreck shape by token length) — 441 cells, CART-2357; and a cpp
  lambda body has no rows in any node — 664 `norow` in the `inlambda` shell, CART-2358.
- Every in-class cell opens its own `public:` section: in a wrecked class body the member after an access specifier
  is a label's declaration, where a re-parse without expr's repair (CART-0404) falls back to the wreck's function.
  Without it, removing that repair left the grid green.
- tests/gridgate_spec.lua runs the java, ruby and cpp grids against their pins. Nothing ran them before.

## 2026-11-27 — a Lua metatable holds Lua values (CART-2356)

- flowtype walks lua, go and javascript in one solve, and unknown code's value (EXT) is one object for all of them.
  JavaScript's `Object.assign` / `setPrototypeOf` with EXT as the target gave EXT JS prototypes (luajs/pack.js's
  arrays and callbacks), and a Lua `setmetatable(c, getmetatable(v))` with v unknown code read EXT's `__index` through
  them: 33 JS functions were a Lua table's `__index` handlers (cinterp/facts.lua). A Lua link (setmetatable's) now skips
  a prototype or handler whose source file is another language's (`G7.objlang`); an object with no file — EXT, a
  native, a type — is kept, and EXT keeps its prototypes for the escape closure.
- lua/ snapshot: exact 470 unchanged; 126 partial answers lost their verdict and 42 answers gained a partial one
  (every mover partial on both sides — the leaked handlers' taint had reshaped which partials existed).

## 2026-11-27 — Lean 4: definitions and references (CART-1882)

- A Lean 4 spec on tree-sitter-lean (github.com/Julian/tree-sitter-lean, MIT; vetted at f35fa9b1ad and installed
  through pkgit as ~/.local/share/nvim/site/parser/lean.so — the vetting is on CART-1882). Definitions: theorem / def /
  abbrev / instance / axiom / opaque, named by their namespace; structure / inductive as type nodes. References: every
  identifier in a term, less the defining ones; a DOTTED reference resolves only as an exact suffix of a definition's
  full name (`alt_keys` + `exact_only_key`), never by its tail; binders are parameters and shadow; `import` edges.
  A definition is torn only when its NAME or its namespace is damaged (an unparsed scope command), not by an error in
  its proof body.
- NOT modelled (the spec says so): open / export, dot notation by type, fields / constructors, notation / macro /
  syntax, `where` helpers; tree-sitter-lean leaves ERROR regions where Lean outruns it.
- flowpath/lean (flowpath f12870c, 119 files): before, 2 files / 12 nodes indexed; now 2,904 definitions + 113 types,
  0 torn, 257 imports, 14,444 of 200,200 references resolved, 0 dotted references joined to a target whose name does
  not end with the spelling. Cache v422.

## 2026-11-27 — the metatable slot is read raw (CART-2036)

- flowtype: a load of a HIDDEN field (the metatable slot `\1mt`, read by getmetatable and every metamethod lookup)
  on a table whose `__index` is a FUNCTION called that handler with the hidden key, and its result joined the
  metatable: `getmetatable(H):go()` answered an exact `X.go` the run refutes. Lua reads the slot raw; the prototype walk
  already skipped hidden fields, now the handler call does too (at the load, and when a handler is linked later).
- lua/ snapshot: no exact answer moved; 28 partial answers lost their verdict (the removed hidden-key calls fed a
  copied metatable's 33 handlers, 277 readers each, whose taint had masked unknown code's value: partial -> no claim).
  vimruntime unchanged. The 33 handlers are JavaScript callbacks from luajs/pack.js reaching a Lua table: CART-2356.

## 2026-11-27 — a dump says why a native __index handler is lost (CART-2032)

- In a dump, a native with a model AND an IR template (`assert`, `next`, `rawget`) reached as a metatable `__index`
  handler is still a lost call (a load is no call to inline the template at; flowpath refuses a native handler at
  parse time, CORE.md D40). Its taint reason was "a builtin reached by value with no model"; it now reads "a builtin
  with a model reached where the dump has no call to inline its template at …" (`G7.WHYNOSITE`). A native with no
  model keeps the old reason; both count as `builtin-lost`.

## 2026-11-27 — dispatchtab: pcall, depth-2, field-defined and aliased dispatch (CART-2339)

- The `dispatchtab` post-pass reaches a table's arms through more spellings of the same dispatch (the
  dispatch-through-data report's F1-F3): `pcall(T[k], …)` / `xpcall`; `T[k].run(…)` (depth-2 arms, the literal's
  `run` field); arms DEFINED as `function T.x`; and `local v = T[k]` followed by `v(…)` / `v.run(…)` /
  `pcall(v.run, …)` when v has one assignment in the function (a reassigned alias is refused and counted,
  `alias_refused`). A module-field roster (`M.VERBS = { … }`, `M.FAMILIES[k]`) is read from its one top-level
  assignment and is OPEN. A literal cut at LIT_ITEMS (64) reads open: var nodes carry `dtrunc`. Edges are the same
  population edges (`pop.rule = 'dispatch-table'`, now with `pop.via`); a post-pass, so no pin moves. Cache v419.
- lua/: dispatch edges 6 -> 149 (24 new-form sites; agent `answer` -> the verb table's `run` arms, libdiff `M.run` ->
  `FAMILIES.tonumber` / `.tostring`, terraform `eval` -> `FUNCS.*`); desynced 0 -> 46.

## 2026-11-27 — cpp: a macro before `class` is repaired (CART-1891)

- `V8_OBJECT class String : public Name { … }` (v8: 98 files) parsed as a function_definition whose declarator is an
  identifier spelled `class`, and the class body became a function body: member prototypes were minted as free
  functions, `friend` and fields read as statements. cpp's src_repair blanks the macro (length-preserving), gated on
  that keyword-as-identifier shape, which no valid C++ has. Cache v418.
- v8 src/objects (459 files): 97 free-function prototypes that were class members are gone, 6 inline methods are
  methods; the expression census drops 2446 -> 2142 disagreements (binder:declaration 221/7 -> 109/5). The rest is
  a different shape (`EXPORT_TEMPLATE_DECLARE(V8_EXPORT_PRIVATE) static …` inside a class body).

## 2026-11-27 — every lua/ file parses under PUC Lua 5.4 (CART-2125)

- cinterp.lua, irinterp.lua and luajs/libdiff.lua used LuaJIT's 64-bit literal suffix (`0x...ULL`), which PUC Lua 5.4
  does not parse, so it rejected the whole file. The constants are built from their 32-bit halves (the same uint64
  cdata); libdiff exposes `_from_bits` for the check. A fence spec parses every lua/ file with `luac5.4 -p`
  (skipped where luac5.4 is absent). Nothing changes under LuaJIT.

## 2026-11-27 — a key match on a pinned edge is proven (CART-2334)

- xlang: a declared binding's key match sets `xlang` on the ref edge it joins, not only on one it creates. The pin
  loop runs first, so a call a person pinned AND the code key-matched kept `decl` only and the ladder filed it under
  `declared`, below the rung the code proved. Now `proven`, with `decl` still recorded. A discovered binding's match
  still never sets `xlang` (CART-0725). Cache v417. No shipped corpus runs xlang.link with pins: factorio / erlang /
  grocy / desynced / bnw edge flags unchanged.

## 2026-11-27 — agent answers are deterministic across processes (CART-2337)

- `cone` and `node_find` rows sort by file, then the line as a NUMBER, then the id. They had sorted by (file, line as
  a string): two definitions on one line tied and came back in pairs() order, which varies per process (25 of 438
  cones on the self tree), and node_find's `limit` could clip a different row. Visible change: line 9 now sorts before
  line 10 (it had sorted after).
- `graph.frontier.examples` are the first 8 unparsed files by path, not by arrival order.
- Two runs over the same snapshot (1314 callers / callees / cone answers) now parse identical; only JSON object key
  order differs.

## 2026-11-27 — edges_callers: one alibi context per graph (CART-1966)

- An empty `edges_callers` answer (and `cone`, which delegates to it) built lint.alibi's whole-graph context — every
  refused call's site list, the contract index, the occurrence maps — per query. It is memoized on the store per
  generation and data table, as the edge-provenance index is; the subject file's definitions come from a per-generation
  index too. Self tree, every 50th function: 20.4 -> 0.49 ms per query (callees 0.15 -> 0.12 ms); 1314 answers
  identical as sets.

## 2026-11-27 — expr reuses the extractor's tree (CART-1890)

- `expr`'s parse peeks parsecache under the file's own bytes too: store.content's lines lose the final newline, so
  for nearly every file its key differed from the extractor's and the tree the process held was parsed again.
- `expr.parse_stats()` gains `shared` (misses served by the extractor's tree, no parse); exprcensus and the matrix's
  parse-cache lines print it. bnw 14 of 14 misses shared, desynced 97 of 97 (peak 468 -> 326 MB). A CRLF file still
  misses (readfile drops the CRs).

## 2026-11-27 — a method through an unknown-code prototype names its cause (CART-1880)

- flowtype: a method call whose receiver's prototype is unknown code — `setmetatable({}, { __index = ext }):m()`, or a
  module contract's object as the prototype — is unknown (it already had no verdict, CART-2171; a contract's object now
  counts too), and `R.unknown_of` names the cause: unknown code's arrival at the `__index` port that linked it, back to
  its root (`lookup = 'proto'`, `root = 'require'` …). It had answered `{ cause = 'lookup', lookup = '?' }`.
- Precedence: an entry outranks the analysis's own loss, so a receiver with both an unknown prototype and a function
  under a computed key reads `proto`. On lua/: 9 causes moved (4 `?`, 5 `computed-key` → `proto`), 0 `?` left, no
  verdict changed.

## 2026-11-27 — a runtime patch is no call target (CART-1888)

- A lua def assigned into a foreign metatable (`local idx = getmetatable(node).__index; idx.named_child = function …`)
  is marked `rtpatch` (spec.def_patch). It stays in the name indexes as a WITNESS that the member belongs to a foreign
  type, so a name it shares stays ambiguous; a call in another file that would pick it alone is refused `ambiguous`
  with it as the candidate. In its own file, where the patch has run, it still answers.
- A module node records the members its table holds of any value (`mfld`, spec.module_fields): `M.load = memo { … }`
  mints no def, so `pm.load = function …` in a test was taken for a definition. It is now an `override`, out of the
  name indexes like any other patch of a declared member.
- On our own tree: 116 product calls no longer land in test instrumentation (60 `pm.load`, 55 a TSNode mock's
  `named_child`, 1 `cache._artifact_key`); bnw, desynced and factorio unchanged. Calls through a real node type
  (`Band:named`, 146) still join by name and wait on receiver typing (CART-1621).

## 2026-11-27 — file-level calls get a target and an owner (CART-1885)

- A bare call outside every function, refused `samefile` between block-local definitions of one name (lua's
  `for … do local function walk … end walk(root)`), is picked by its binder: the scope model's declaration row (`cb`)
  names the one def it binds. The nesting pick had nothing for a call with no enclosing function, and a depth-0 "latest
  declared" rule would pick a block-local def whose block had closed.
- A resolved file-level call whose statement mints no region (a definition by its shape, CART-2304:
  `drop('label', function () … end)`) is owned by the file's module node, when its target is the corpus's own code. It
  had no owner and no edge, so its callee read dead. A call into a minted library node (a class body's `belongs_to`)
  stays ownerless.
- Our tree: navcensus / ctrlcensus / rootjoin's walks and peak.lua's run / peakattr.lua's drop no longer read dead.
- Re-pinned, every added edge read and 0 removed:
  - cppmodern +9, grocy +17, nio +3, rails +33, ruby +26, rust +18, blesh +4 (module edges);
  - odin +11 (binder picks);
  - mootools' known-red record 624 -> 626.
  Struct baselines re-saved for cppmodern / nio / rails / ruby (drift exactly the added edges). Cache VERSION 415.

## 2026-11-27 — a php variable's write claim stands on the files run in the same request (CART-1903)

- An included php file runs in its includer's scope, so its file-level `$cfg` is shared with every file run in the same
  request: its includers (transitively) and everything they include.
- atlas: a twin's writer in one of those files is now a writer of the variable. That means a function declaring the
  name `global` (new node field `globals`) or a top-level writer; a plain function local of the same name is not.
- `classify(...).include` carries the claim's premise record (CART-1902): those files, never discharged from a one-file
  look, and incomplete where an APERTURE exists.
- php records an include the fold cannot resolve, outside an includer's body, as a module-node aperture (rule
  `computed-include`). The namespaced-name refuser reads only bash's `eval` apertures.
- mantisbt (513 files): 2,520 vars carry the record, all incomplete (14 computed includes); 1 label moved (a page's
  top-level `$g_notify_flags = array()` writes config_defaults' var, unobserved -> dead); 0 purity labels changed.
  php corpus counts / valid / par OK. Cache VERSION 414.

## 2026-11-26 — one premise record for hedged claims, carrying whether the list is whole (CART-1902)

- `cartograph.premise`: `{ claim, premises = { { kind, at, discharge } }, complete, n }`. `promotable(rec, discharged)`
  never promotes an INCOMPLETE record.
- Built from effects summaries (`effects.premises(store, id)`) and flowtype's contracts (`R.premises(c)`).
- effects keeps each guarded hedge once and counts guarded hedges past the cap (`ngh`), as unguarded ones were.
- Where a callee's guarded list was cut, its caller keeps a hedge (`N guarded hedge(s) past the cap`) even when every
  listed one is discharged at the call. Before, a caller could come out unhedged on premises it never saw.
- The hedge totals are in the summary signature, so the join no longer swaps a grown summary back for the stale one.
- lua/: all 10,455 purity labels unchanged (the promotion path is latent there). No agent verb reports purity yet
  (filed).

## 2026-11-26 — a lint finding that rests on a pin says so (CART-1925)

- A pin (`config.pins`) names the target of a call the analysis could not resolve. It may remove a hedge; a finding
  whose only premise is the pin is the fabrication direction (CART-0610's rule).
- Measured by pinning every unresolved call of bnw, desynced and factorio-mods (one pin per site, findings keyed by
  rule and position): `call-cycle`, `access-point` and `swallowed-type` minted findings; every other change was a
  removal.
- Those three now carry `supplied = 'config.pins'`, and their message says the finding rests on a pinned call, wherever
  it does not stand without the pin-only edges. `lint_run` rows carry `supplied`. The finding is not dropped.
- Acceptance, the same differential on the three corpora:
  - findings minted under the pins without the mark: 0;
  - findings present both ways yet marked: 0;
  - findings marked without any pin: 0.
- A pinned graph now validates: the edge field `decl` (ladder's `declared` rung) had never been registered. `declonly`
  marks an edge made for the pin and joined by nothing else; a key match that joins it clears the mark.

## 2026-11-26 — a parameter or local named like a function is that binding in zig, scheme, bash and haskell (CART-1929)

- CART-0629 dropped a mention of a name the enclosing function binds. These four languages had no binder list, or a
  second path around it, so a parameter named like a top-level function still linked to it.
- **zig:** its parameter list is a CHILD of the function, not the field the spec named, so no zig function had any
  parameters. `params_of` answers it.
- **scheme:** `fn_locals` binds the signature's parameters, the let family (named let, let-values, do), lambda
  parameters and internal defines. A let binding `(dir 1)` is no longer a CALL of `dir`.
- **bash:** a `$x` mention names the variable x, never a function (`var_refs`). A lone `"$x"` argument is bound, so
  the callback upgrade never links it to a function by name; this holds for php's `"$x"` too.
- **haskell:** a call through a parameter (`liftC comp x y = comp x y`) is that parameter
  (`bound_names_shadow = 'params'`).
- Re-pinned with attribution, nodes unchanged:
  - scheme refs 5915 -> 5247, plus its struct baseline;
  - blesh 6511 -> 5779 (709 of them `$ret`);
  - bash 934 -> 930;
  - haskell 1594 -> 1583.
- zig drops 44 refs, attributed; its pin was already red and stays. php is unchanged.
- The bash / blesh / haskell / php struct baselines were already stale at HEAD and are not re-saved.
- Cache VERSION 413.

## 2026-11-26 — flowtype (js): a plain function is a constructor (CART-2177)

- A `function` declaration or expression now has a default `prototype` object (its `constructor` is the function),
  and `new F(…)` runs F with `this` = the instance.
- Before, `F.prototype.m = …` stored into nothing and `this.v = …` in F reached no instance, so a function-style class
  answered `none`.
- Not constructors, and unchanged: arrows, methods, generators and async functions.
- A replaced prototype (`F.prototype = {…}`) already worked and is read beside the default one.
- Measured, probe verdicts (the cap is 64):
  - jquery: 15 of 1355 probes moved; `Tween.prototype.init`'s `this.cur()` is now exact.
  - mootools: 41 of 1297 moved, mostly partial `none` -> partial `unknown`.
  - synjs: unchanged.
- Every probe that moved toward `none` is partial, over a receiver emptied upstream. The added flow (constructor
  bodies now run) saturates an earlier port at the cap, and a call through a saturated receiver binds nothing.
  At a cap of 256 / 4096 those probes answer `unknown` with more objects than HEAD (214 vs 149, 1444 vs 895).

## 2026-11-26 — flowtype: a tail-called setfenv(1, t) may set the caller's environment (CART-2314)

- `return setfenv(1, t)` acts on the CALLER on LuaJIT and nvim, because the tail call replaced the function's frame
  (flowpath FLOW-0052). PUC 5.1 still sets the function itself.
- The solve had applied it to the function itself, so the caller's global reads were answered without `t`. A fixture
  certified `A.m` alone where LuaJIT runs `B.m`.
- The dump states `ver 51` for both runtimes, so the solve now takes the reading that covers both: `t` becomes a
  prototype of `_G`, as for a deeper level. The dump keeps the setfenv gap and withholds fixed-env. A tree whose only
  setfenv is a tail call is no longer re-solved through the envk slot, which would gap it anyway.
- Not a tail call, and still level 1: a statement, `return (setfenv(1, t))`, `return setfenv(1, t), x`, and
  `local x = setfenv(1, t)`.
- No corpus holds a tail-called setfenv. The one tail-called getfenv (hostmodel/luajit.lua) takes an argument, a path
  that is unchanged.

## 2026-11-26 — the clone index builds under a tighter GC pace (CART-2330)

- On our own lua/, `tools/clones.lua --near` and MCP `clones_find` were OOM-killed under a 3 GB cgroup, and exact
  peaked at 2.99 GB. The live data is about a third of that peak; the rest was garbage that LuaJIT's default pace (the
  heap may double before a cycle) let pile up while one expr.of per function was indexed.
- The heavy clone entry points (`exact`, `near`, `near_of`, `blocks`, `subterms`, `row_drift`, `coverage`,
  `index_blindspot`) now run at GC pause 100 / stepmul 400. The caller's settings are restored on return and on error.
- lua/: exact 2.99 -> 1.56 GB (86 -> 122 s, output identical), near killed -> 2.10 GB (175 s, 179 pairs), MCP
  `clones_find` killed -> 2.24 GB.
- The index was NOT trimmed, because near reads what it keeps: the row terms (~360 MB) for every candidate pair, and
  the source spans (~350 MB) for holes. What it does not read is ~7 MB.

## 2026-11-26 — lua's one-variable generic for is a clone-key binder (CART-2328), and the near index escalates to runs of rows (CART-2329)

- The IR collapses a one-element `variable_list`, so `for k in pairs(t)` reached the clone key as a bare name, and its
  variable stayed a literal name. `for k` and `for q` loops split; the two-variable form did not.
- spec/lua.lua's `for_generic_clause` binder carries `tree = true`, and the clone key reads it from the tree, where the
  list is always there. Only the list's names are taken, never the iterated expression.
- That fix alone cost the near tier four pairs. The loop-row keys merged across spellings, going from 36-58 functions to
  349-1126, past the rescue floor (RESCUE_CAP 64). `algebra/core.lua::setkey`'s four distance-1 partners were then
  never candidates.
- So a function with no admitted key now ESCALATES to runs of 2..8 consecutive row keys, every length. A run held by
  2..RESCUE_CAP functions is admitted and pairs up its whole posting list, as a rescued key does, so `near` and
  `near_of` agree. Stopping at the first length that admits a run hid `core.has_keyed ~ derive.has_hole`.
- Measured together on a snapshot of main's lua/:
  - near 131 -> 179, a SUPERSET (0 lost, 48 gained; setkey's four back). Gains, all read, include: the `offset`
    helper copied across five files, `confirm.keys` beside the sorted-keys helpers, the list-copy helpers, the erlang
    term converters, `collect` ~ `collect_scoped`.
  - Functions with no admitted near key 414 -> 194 of 5912.
  - Cost: near takes ~123 -> ~162 s on lua/ (two back-to-back runs each), with the same ~2.2 GB peak.
  - exact 128 -> 129: `termgraph.tg_sorted_names` joins the five-member `sorted` group, and `agent.sorted_keys` +
    `synth.sorted` form a new one. 625 of 10410 function keys changed.

## 2026-11-26 — python loop variables are binders (CART-1973)

- Python declared no `binders`, so a `for` target or a comprehension's `for … in` target was neither a local in the
  clone key nor a bound name for externals / holes. Two python loops differing only in the loop variable split.
- `spec.python.binders` declares `for_statement` and `for_in_clause`, binding their `left` field only, through the
  pattern containers (`pattern_list`, `tuple_pattern`, `list_pattern`, `list_splat_pattern`). The iterated value and
  an attribute or subscript target stay reads.
- The clone key reads field-declared binders from the tree (python's IR has no loop node). It does not descend into a
  nested function, whose rows are not the outer's.
- A binder's `child` may now be a list of container types.
- django-oscar: near pairs 16 -> 25, all among the five `generate_csv` report formatters (`for record in products` vs
  `for order in orders`); exact groups unchanged. lua/: per-function clone signatures unchanged.

## 2026-11-26 — python import edges (CART-2327)

- Python had a `resolve_import` but no import query, so no python file had an `import` edge, and a module-qualified call
  resolved only by a corpus-unique name.
- These now emit import edges:
  - `import a.b` binds `a.b` and `import a.b as z` binds `z`;
  - `from m import x, y as z` records members (it binds no `m`);
  - a relative import (`.m`, `..pkg`) resolves from the importer's package.
- A bare import that does not resolve from the root is also tried from the importer's PROJECT root: its nearest
  `pyproject.toml`, `setup.py`, `setup.cfg` or `requirements.txt`. It is never tried from "a directory without
  `__init__.py`", because python 3 namespace packages need none, and that rule took community.general's
  `import consul` / `import xml` (libraries) for sibling ansible modules.
- microservices-demo: each python service's `demo_pb2_grpc` import reaches its own copy, so the CART-2323 join now
  links `RecommendationService.ListRecommendations` and `DummyEmailService.SendOrderConfirmation`.
- django-oscar: +465 import edges, no call changed, pins unchanged (import edges are not refs). community.general: 43
  calls now resolve through relative imports, all checked. Cache VERSION 412.

## 2026-11-26 — a module-level call is a definition by its shape, not its line breaks (CART-2304)

- The user's decision (b). A top-level statement whose outermost expression is a call is a definition exactly when its
  only function argument is its last argument; a ruby block counts as the last. This holds however the call is
  formatted.
- Any other call is module code with a region: a callback that is not last (`setTimeout(function…, 500)`), two
  callbacks, or no direct callback (`on("keyup", Delay(function…))`, `new MutationObserver(function…).observe(…)`).
- Before, the statement was a definition if a callback merely started on its first line, so `define(function…)` and
  the same call with its callback on the next line disagreed. A statement that is not a call keeps the structural rule.
- Pins:
  - jquery: nodes 880 → 792 and refs 1,101 → 1,013. These are 88 AMD `define([deps…], function…)` statements whose
    region and region → callback edge go.
  - grocy: nodes 2,436 → 2,433 and refs 3,261 → 3,340. Region runs re-split; no target lost its last edge.
  - Every other pinned corpus is unchanged. Cache VERSION 411.

## 2026-11-26 — java and node gRPC servers link on a convention rung (CART-2326)

- The user's decision (a): where no literal key is in the tree, a gRPC server links by its generator's convention,
  loudly. The edge is `inferred` (below xlang) and carries `conv`, naming the convention. `tools/grpcjoin.lua` marks
  these `~` and prints each convention.
- Java links `class X extends pkg.<Svc>Grpc.<Svc>ImplBase` to X's methods by the lowerCamel rule. The supertype comes
  from a new per-file side table, `data.extends_ext`, which keeps the package-qualified clauses the class rules
  deliberately do not key.
- Node links `server.addService(<…>.<Svc>.service, { key: handler })` to each key's handler in the calling file. This
  needs two new JavaScript argument shapes: a member path is a `field` argv entry, and an object literal is a `ctor`
  entry with `key=name` pairs (`X.Y.bind(this)` names X.Y). A service simple name declared under two packages is
  skipped.
- microservices-demo: `AdServiceImpl::getAds`, `convert`, `getSupportedCurrencies`, `ChargeServiceHandler` and both
  health `check` handlers now link. Counts are unchanged on jquery, mootools, synjs, grocy, libs and synjava. Cache
  VERSION 410.

## 2026-11-26 — the python gRPC server side (CART-2323)

- grpc-python's generated `add_<Svc>Servicer_to_server(servicer, server)` is read as an adder:
  - the service name is a literal argument;
  - each method is a `servicer.<M>` field argument (CART-2324);
  - the servicer is the parameter in that position.
- A resolved registration call whose servicer is typed by its binder (CART-2325) links each rpc to `<Class>.<M>` in the
  calling file, on the `xlang` rung. A client stub method of the same name and an untyped servicer link nothing.
- On microservices-demo the registration calls still refuse among vendored copies, because python has no import edges
  (CART-2327). The join links them once those exist. Cache VERSION 409.

## 2026-11-26 — a function reaches the callbacks it defines (CART-2319)

- A ruby block inside a method is now minted too. CART-0008 held it back only because the method would have lost its
  cone. The method's callee is now its block, and every target it lost a direct edge to stays reachable through its
  blocks (checked edge by edge on rails, ruby and rspec).
  - rails: nodes +949, refs +1,128.
  - ruby: nodes +600, refs +640.
  - rspec: nodes +25, refs +25.
- territory now roots a cycle that nothing outside calls, once, at its first member in node order. Before, a
  per-node "has a caller" test left such a cycle with no root: a function recursing through its own block (Rotator's
  `read_message`) or an uncalled mutual recursion. No root is lost on rails or ruby. Cache VERSION 408.

- An anonymous callable (a `#cb` argument, a `#ret` closure, a ruby block) owned the calls inside it, and nothing
  linked the function that defines it to it. In js, `function run(xs) { xs.forEach((x) => helper(x)) }` had an empty
  cone and no callees, and `forEach#cb` was a territory root.
- Each anonymous callable now gets a `ref` marked `encl` from its innermost enclosing function, else from the
  statement-run region holding it. Extraction and relink both derive it, and parallel extraction matches inline.
- A top-level callback whose statement is a definition has neither, so it stays a root.
- Every pinned ref count moved by exactly its number of `encl` edges, nodes unchanged: rspec +10,361, libs +1,538,
  grocy +624, jquery +230, nio +140, mootools' known-red value +94, go +82, odin +54, python +48, ruby +21, rails +18,
  erlang +15, blesh +1.
- Dead-function findings are unchanged on jquery, nio, grocy, rspec and libs. Call-cycle findings grow where a
  function recurses through a callback (jquery 8 → 18: `addClass -> each#cb -> addClass`, `buildParams` inside
  `jQuery.each`). Cache VERSION 407.

## 2026-11-26 — a python argument carries its binder's class (CART-2325)

- A Python local passed as an argument now carries `ty` (spec.arg_type) when its binder is `x = C()` and `C` is a class
  defined in the same module. A function returning something is not a type.
- The type comes from the enclosing function's binder; for a name no function binds, from the module's own
  assignments. Several assignments must agree. `None` is no evidence either way, and an import, `def` or `class` of
  the name leaves it untyped.
- This is typing only: module level still binds nothing (CART-1597).
- microservices-demo: `service` is typed `RecommendationService` at module level and `DummyEmailService` in email's
  `start()`. The python corpus graph is identical per item, and 3 of its 5,657 local arguments are typed. Cache VERSION
  406.

## 2026-11-26 — a python attribute argument is a field path (CART-2324)

- A Python argument such as `servicer.ListRecommendations` read `expr`. An attribute chain rooted in a name is now a
  `field` argv entry (`name` = the dotted path, `bd` = the root's binder), the shape Lua's `a.b` arguments already had.
  The hook is `spec.arg_field`.
- A chain through a call or a subscript (`f().x`, `a[0].x`) stays `expr`.
- This is the first of the two pieces the Python gRPC server join needs (CART-2323). The python corpus graph is
  identical per item. Cache VERSION 405.

## 2026-11-26 — a gRPC rpc links to the Go method that serves it (CART-0833)

- Nothing linked an rpc to its implementation: on microservices-demo, contract → source was 0 edges.
- An rpc node now gets an `xlang` ref to the Go method that serves it, found through the registration rather than by
  name:
  - grpc-go's `<Svc>_ServiceDesc` literal gives the exact wire path;
  - the generated `Register<Svc>Server` reads it;
  - each call of that function names its server value, typed by its binder;
  - the link goes to `<type>.<Method>` in the caller's package.
- On microservices-demo: 24 edges, the 6 Go business methods (`checkoutService.PlaceOrder`,
  `productCatalog.ListProducts` / `GetProduct` / `SearchProducts`, `server.GetQuote` / `ShipOrder`), each from the
  rpc's 4 vendored copies. No generated stub, no `Unimplemented*Server`, no helper and no unregistered `Check`.
- `tools/grpcjoin.lua` gains a `served by` column. Java, Python and Node registrations are not read yet. Cache VERSION
  404.

## 2026-11-26 — go literal values enter the graph (CART-0826)

- A Go string const now folds into the calls that pass it: `Invoke(ctx, CartService_AddItem_FullMethodName, …)` carries
  `{ k = 'lit', v = "/hipstershop.CartService/AddItem" }`.
- A direct Go string argument is now a `lit`, interpreted or raw, with escapes decoded; an escape with no fixed value
  stays `expr`. On hugo, Go arguments go from 0 literals of 24,556 to 16,459.
- A composite literal is its var node's `data`, keyed by field. grpc-go's `<Svc>_ServiceDesc` now exposes `ServiceName`,
  `Methods[].MethodName` and `Handler`, the server side's exact wire key (CART-0833).
- A DISCOVERED binding (a registry inferred from call shapes) now links only within the call's language family. Once
  Go keys became literals, Go-RED's `propertyType(…, "change")` linked to theme.ts's `onChange`. Declared bindings
  still cross languages.
- hugo and microservices-demo are identical per item. scip-protocol gains 5 SQL tables its Go strings create. desynced's
  xlang count is unchanged. nilflow (C++ only) and flowtype's Go walk do not read these facts. Cache VERSION 403.

## 2026-11-26 — a call argument carries its binder's type (CART-2322)

- A local passed as an argument now carries `ty` on its argv entry, the type the language's scope model gives its binder
  (`spec.arg_type`; Go first). Before, only a receiver was typed this way, so `pb.RegisterCheckoutServiceServer(srv,
  svc)` could not say which type it registers.
- Go's builtin `new(T)` now types a binder, as `&T{}` and `T{}` already did (microservices-demo's
  `svc := new(checkoutService)`).
- On microservices-demo, all three `Register<Svc>Server` calls now name their implementing type (`checkoutService`,
  `productCatalog`, `server`). The graph is otherwise unchanged there and on hugo. Cache VERSION 402.

## 2026-11-26 — a go import resolves through the importing file's own module (CART-2321)

- A go file belongs to its nearest `go.mod`. The import lookup only knew a `go.mod` at or above the graph root, so a root
  that holds several modules had none. On microservices-demo (one module per service, each vendoring `genproto/`), 22
  package-qualified calls such as `pb.RegisterCheckoutServiceServer` were refused as ambiguous among four vendored
  copies.
- The importing file's own module now answers first; an import outside it falls back to the root's module as before (a
  sub-module importing its parent through `replace ../`). All 22 calls now resolve, each to its own service's copy.
- No change on hugo, Go-RED or scip-protocol. Cache VERSION 401.

## 2026-11-26 — a def minted over the same range as another is its sibling, not nested in it (CART-2320)

- One DSL call can mint several defs over its own span: `belongs_to :created_by` and `attr_accessor :url` mint the reader
  and the writer with an identical range. The enclosing-function map took one as the other's parent, so the reader
  counted as nested inside the writer and was invisible outside it (the CART-1562 rule). An argument naming the reader
  stopped linking: discourse's `after_create { log_history(:created, created_by) }` had no edge to
  `Reviewable#created_by`.
- An identical range is now a sibling. rails: refs 7,616 → 7,618, and 20 edges gain multiplicity. ruby: 1 edge gains
  multiplicity. rspec, libs, the quick gates and self are unchanged apart from the edit itself. Cache VERSION 400.

## 2026-11-25 — a ruby block that no method encloses is a node (CART-0008)

- A top-level or class-body ruby block (`do … end` or `{ … }`) is now a function node named `<callee>#cb@<line>`
  (`describe#cb`, `it#cb`, `included#cb`). It owns the calls inside it. Before, an rspec file's calls were all owned by
  the file region: 69,134 calls on discourse/spec/models moved to their blocks, and 9,961 calls that resolved there but
  had no owner now make edges.
- A block inside a method is not minted; the method keeps its calls and its edges.
- A block node carries no flow or df record, because ruby's flow walk does not stop at a block. dfpar is unchanged on
  rspec, rails and ruby.
- A top-level statement whose block starts on its first line now counts as a definition under today's region rule
  (CART-2304, undecided), so it gets no region: 193 regions fewer on rspec.
- Pinned counts move: rspec nodes 689 → 11,056 and refs 2,272 → 11,249; rails 5,466 → 5,679 and 7,385 → 7,616; ruby
  3,152 → 3,247 and 1,533 → 1,557. The re-gate is CART-0011. Cache VERSION 399.

## 2026-11-25 — provenance-audit reports stale decisions (CART-1181)

- A decision is about the text its journal entry wrote. `provenance.stale_decisions` lists every decided entry
  explaining a commit of the range whose added lines the range's newest commit no longer holds. Lines are compared as a
  multiset, and a deleted file holds none.
- The `provenance-audit` discovery returns them in `stale`, with `decided` beside it. Its claim changed from "any byte
  explained" to "no decision stale"; the explained ratio is still reported and not gated.
- Outstanding placeholders at the immutable boundary are not checked: no placeholder record exists yet (CART-1009).

## 2026-11-25 — `portability_targets` points to `ports` (CART-1941)

- `portability_targets` answers with a `sites-without-a-target` note. It names `ports`: the external call sites of a
  port with no target version yet, the population `portability_sites` scores. The note says `ports` needs a host
  started with `--profile <runtime> --no-profile-mint`. The skill's version section says the same.

## 2026-11-25 — a move verb notes a target older than the tree's declared version (CART-1940)

- `portability_move`, `portability_move_calls` and `portability_sites` returned a plain answer when the target profile
  was older than the version the tree declares. Bravest-new-world declares `factorio_version` 2.1, the newest shipped
  profile is 2.0.72, and nothing said that changes after 2.0.72 were not adjudicated.
- Such a move now carries a `target-older-than-declared` note. Its evidence holds the target and its version, the
  declared version and where it is declared, the profile that would describe the declared version (`lua-factorio-21`),
  whether that profile loads here (`available`), and otherwise the `fetch` command (`tools/apifetch.lua 2.1`).
- A downport, whose `from` is already at or past the declared version, gets no note: the move itself covers the
  versions in between.

## 2026-11-25 — `unknown-file` counts the files `graph_info` counts (CART-1937)

- The `unknown-file` refusal counted `store.files`, which also lists the `file` field of profile-minted externals. That
  field holds the profile's name (`lua-factorio`), so on bravest-new-world the refusal said "14 files extracted" where
  `graph_info` reported 13.
- A file of the graph is now one with a module node, the population `graph_info.counts.files` counts. The refusal
  counts those, and a `file` argument resolves only to them: `file = "lua-factorio"` is now `unknown-file`, not a
  file with no definitions.

## 2026-11-25 — the portability read surface includes module-level code (CART-2316)

- `externals.references` walked functions and methods only. A read in a file's top-level code never reached
  `portability_move`: a top-level `local mode = defines.<dropped>`, or a registration key such as
  `script.on_event(defines.events.X, …)`.
- Each parsed file's module-level code is now read through `expr.of_module`. Nested function bodies stay opaque there,
  so a read inside a handler still counts once.
- A module's own top-level locals are not receivers, as an upvalue is not inside a function, so
  `local gui = require…; gui.handle` stays a binding of this file. Its loop binders still are receivers.
- The `portability_move` note says module-level code is included, its evidence counts `modules`, and a tree with only
  module-level code is examined rather than answered as a frontier.
- Drift on six local Factorio mods, HEAD vs this change:
  - names read: +2 to +187 per mod, 0 gone; some counts up where a name is read both inside functions and at top
    level;
  - every new name is a module-level read: registration keys (`defines.events.*`, 23 in BNW and 72 in Space
    Exploration), data-stage code (`data.*`, 67 in Space Exploration), handlers passed as values, top-level
    constants;
  - lost names for 1.1 -> 2.0: unchanged on all six.
- No gate pins the read surface, so no baseline was re-saved.

## 2026-11-25 — `portability_move` reports removed members and lost attribute writes on objects (CART-1952)

- The BNW 2.1 port found removed constants and members not scored. A `defines` value 2.1 dropped is already a lost name
  through the derived on-demand profile's `enums` (CART-1938). What was missing is the member surface on objects.
- `portability_move` now reports, beside the lost names, every member read or written on a receiver (a chain rooted at
  a local) that the move breaks. Rows carry `surface = member-read / member-write` and a `verdict`:
  - `member-removed`: no target class has the member;
  - `write-removed`: the attribute is still readable but no target class lets it be written;
  - `write-moved`: some origin classes that wrote it no longer do, and `classes` names them.
- The member is judged by its name over every class of both versions, with no receiver typing. A `member-surface` note
  counts the rows.
- `tools/factoriodistill.lua` records each class's writable attributes (`classes[c].writes`; API v6 `write_type`, v5
  `write`), and `classmatch.write_space` reads them. The shipped 2.0 artifacts were regenerated from the identical
  2.0.72 input; only `writes` changed (644 writable attributes). 1.1's input is not local, so a pair with 1.1 does not
  adjudicate writes, and the note says so.
- Measured on Factorio 2.1.8 (BNW's runtime-api.json): LuaEntity lost `fluidbox`, `mining_progress`, `neighbours` and
  `pump_rail_target`. `minable` became read-only (`write-removed`), and `active` became read-only on LuaEntity while
  LuaLogisticSection still writes it (`write-moved`). 25 `defines` leaves were dropped. BNW's own tree, already ported
  in s6, reports nothing 2.0 -> 2.1.

## 2026-11-25 — Factorio registrations are recorded and territory roots their handlers (CART-1935)

- Territory listed about 130 apparent roots on bravest-new-world. Measured, the registration relation did not record
  most of BNW's Factorio registrations either.
  - The active profile's idioms (its templates) registered a handler only when the call's key was a literal, and every
    hook was keyed (`t.key or 1`).
  - So `script.on_event(defines.events.X, h)` and the keyless `on_init(h)` / `on_load(h)` were dropped: 1 of about 30
    `on_event` calls registered.
- A profile idiom now registers every function-valued argument, with no key required (`xlang.profile_handlers`): an
  inline closure, a named or dotted function by its unique full name, and a table's functions (a local or an inline
  constructor, `remote.add_interface`'s).
- Each such edge carries `idiom` (the template's verb), with the call as its site when there is no key. A refresh that
  deletes the registration retracts it.
- `territory` roots a registered handler beside its language's own basis. A registration says the platform calls a
  function, not that nothing else is an entry: load-time code, build scripts and migrations are never registered.
  Rows carry `registered = <idiom>`, and a `registered-entries` note counts them.
- bravest-new-world: 135 roots, 57 registered and 78 apparent (before: 131, all apparent). Joined against all 35
  registration calls: every handler-bearing call registers, and the 7 that don't are 3 `nil` unregistrations, 2
  `self.*` handlers and 2 handlers with no function node.
- Only the Factorio profiles declare templates. The self tree's roots are unchanged (14,547). Cache v398.

## 2026-11-25 — `txn_plan_replace` replaces a statement or a line range inside a definition (agent surface, CART-1932)

- `txn_plan_replace` swapped a whole definition, so a 4-line change resubmitted a ~35-line body (the BNW port bot).
- It now also takes a span inside the definition, and `text` replaces only those lines.
  - `target_line`: the statement that starts on that line, its whole span however many lines. A statement is a named
    child of a block as the language's scope model declares it (`spec.lexical_scopes`), so no statement-type list
    exists. A continuation line of a multi-line statement, or the definition's own header or `end`, is a usage error
    naming where its statement starts. So is the body line of an expression-bodied lambda.
  - `from` / `to`: a line range inside the definition. Outside it, or half-given, is a usage error naming the span.
- Guards are now `parses` + `spans-unchanged`: the lines being replaced, as the plan captured them, are compared at
  apply. The preview diff is the same unified diff. The subject kind is `statement`.

## 2026-11-25 — `txn_plan_text`: write verbs for files outside the graph (agent surface, CART-1931)

- New verb `txn_plan_text { file, from, to, text }`. The write verbs addressed the graph only, so a port's `info.json`
  and `changelog.txt` edits were refused (`unknown-file`) and done by hand: not previewed, not journaled, not undoable.
- It plans a line range of any text file under the root, whether the graph parsed it or not, and goes through the
  same preview, apply, undo and journal as every write verb.
  - Lines from..to (1-based, inclusive) are replaced by `text`'s lines. `to = from - 1` inserts, an empty `text`
    deletes, and a CR LF file keeps its line ends.
  - It refuses `outside-root` (lexical containment, `txn.contained`, CART-0577), `no-such-file` (it edits; it does not
    create) and `not-text` (a NUL byte). A range outside the file is a usage error.
- Its guarantee is `txn_plan_replace`'s: the stamp and `parses`, `preserves = 'none'` and the supplied-text hazard.
- `parses` now judges a file no language spec claims by the grammar its filetype names, where one is installed.
  Before, every JSON file got a no-claim, so a broken JSON edit applied; now it is refused at apply.
- New subject kind `region` (a path and a line range), fenced to `file` / `from` / `to`.
- 50 verbs.

## 2026-11-25 — a saved transplant recipe replays (agent surface, CART-1923)

- `txn_plan_transplant` recorded its invocation as `txn_plan_replace` with transplant's own arguments
  (`node`, `a`, `b`). Loading the saved recipe therefore re-derived a replace with no `text`, and `txn_load` refused it
  with `replan-refused`.
- The plan's family stays `replace`, since it applies through the replace path. The recorded invocation is now
  `txn_plan_transplant` with its own arguments.
- A verb entry may declare `mints = <family>`: a verb that makes a plan of another family by its own invocation.
  `agent.planners()` derives every plan-minting verb from that declaration plus each family's planner. `txn_load`'s
  replayable set and the producers a plan-handle refusal names both read it, so transplant joins both.

## 2026-11-25 — `mentions` notes the name as a string literal outside its list (agent surface)

- flowpath FLOW-0050 asked where flowtype models `hooksecurefunc`. `mentions` listed only the files that call it.
  flowtype recognises builtins by spelling (`fname == 'hooksecurefunc'`), and a string literal is not an identifier,
  so it is not a mention. The same held for every builtin recognised that way.
- A corpus-wide `mentions` now adds a note, `string-literal-only`, when files it does not list hold the name as a
  string literal. The note gives those files, the site count and the functions holding most of them, and points at
  `sites { name, kind = "literal" }` (CART-1983), which lists each site.
- The scan is shared with that verb (`agent.literal_sites`) and confirms each literal by parsing. Its text filter now
  reads only files where the name appears between string delimiters, so a file holding `loader` is not parsed for
  `load`. `sites` answers exactly as before.
- On this repository, `hooksecurefunc` has 2 more files and 4 sites beyond its 7 mentioning files (flowtype's model
  among them), and `load` 10 files and 14 sites. A warm ask costs 0.2-0.4 s; the first ask in a session about 1 s.

## 2026-11-25 — flowdump: environments through the closure slot when a setfenv targets a tree function (CART-1775 tier 2)

- A tree whose setfenv may set a tree function's environment used to carry a `setfenv` gap, so its dump could not
  certify. Its dump is now solved a second time with flowpath D19's translation: each closure's environment is the
  hidden slot ENVK (field 104).
  - Each file chunk runs as a closure: a function `envk:boot` makes it at a site of its own, stores the globals table
    in its slot and calls it. It is not `init`, because the checker recognises `init` by its shape.
  - A closure takes its creator's environment when it is made: `load e self ENVK`, then `storeRaw c ENVK e`.
  - Global reads and writes go through the running function's environment, so `setfenv(1, ns)` followed by
    `function y() end` puts `y` in `ns`, and an environment's `__index` / `__newindex` run as on any table.
  - `setfenv(f, t)` and `setfenv(1, t)` store the slot; `getfenv(f)` and `getfenv()` / `getfenv(1)` read it.
- These keep their gap: levels 2 and up, `setfenv(0, …)`, a call directly under `return` (on LuaJIT and nvim a
  tail-called setfenv acts on the caller, FLOW-0052), a function argument that may hold anything but a tree closure,
  `debug.setfenv`, and a setfenv taken out of a table.
- The dump states the new clause `env-slot` instead of `fixed-env`. A fixed-env tree solves once, and its dump is
  byte-identical to before; checked on LuaJIT's `jit/` runtime and on a `setfenv(loadstring(…))` sandbox.
- Measured:
  - flowpath's checker certifies R42, R43 and the route fixtures `setfenv`, `setfenv_chunk` and `setfenv_nested`.
  - Each cut of a value the translation forces is refused at the instruction that forces it.
  - combo k=2 (3,042 programs): 216 of the 592 programs with a fenv step certify (0 before), with 0 WRONG and 0
    VMISS. Every one still refused is refused with `field` in place of the fenv step too. No other program's verdict
    changed.

## 2026-11-25 — `template_counts`: how often a code shape occurs, grouped by one of its parts (agent surface)

- New verb `template_counts { examples, holes, by, files?, trivia?, limit? }`. FLOW-0190 counted `type(x) == '<literal>'`
  guards by literal with grep (961 table, 1 thread): the toolbelt's `template-sites` lists sites but never groups
  them, and a read-only host refuses it because its compiled matcher runs generated Lua.
- It is the same template query, now in `cartograph.templatequery` and shared with the tactic. It uses the algebra's own
  matcher, so nothing executes and a read-only host runs it.
- One row per value of the `by` hole, most frequent first, with its count per example, its spellings and the first
  sites. A string literal is grouped by its content, so every quote style is one row. One holding a backslash is
  grouped as written and flagged, never decoded. Several examples (`type(x) == t`, `type(x) ~= t`) answer as one
  table.
- On this repository: 2,128 sites over 15 values, including table 1,275 (913 `==` / 362 `~=`) and thread 1, in about
  25 s per ask.
- Row-joined with a bare-`type(` grep of the same files, every site is confirmed. Grep's 139 extra rows are
  code-shaped text in comments and string literals, plus the excluded `tests/vendor/` directory.

## 2026-11-25 — C interpreter: +0 and -0 no longer join into +0 after the JIT warms up (cinterp, CART-1588)

- In a full suite, the C interpreter sometimes answered an unknown condition over `0.0 : -0.0` as +0: the
  `cinterp_spec` flake, seen 6 times.
- Cause: doubles were compared by their bits read through a pointer cast (`double[1]` stored, `uint64_t *` loaded).
  LuaJIT's alias analysis treats different types as never aliasing (`lj_opt_mem.c`, `aa_xref`). A trace recorded on
  an equal pair therefore reused its first load, and every later double comparison said "equal", including in a fresh
  analyzer in the same process.
- Every bit reinterpretation now goes through `cartograph.bitcast`, a union, which LuaJIT reloads. This covers
  cinterp's comparison, keys and memory reads, the IR interpreter's bitcasts, `ir.lua`'s hex doubles,
  `numbers-tvis` and `libdiff`.
- Reproduced deterministically: joining equal doubles 300 times, then asking the unknown case, went wrong in 8 of 8
  processes before the fix (2 to 5 of 5 rounds each) and 0 after.

## 2026-11-25 — `node_text` windows by column on a long line (agent surface)

- In a minified file every definition shares one line, so `node_text` answered the line's first 64 KiB: a definition
  starting past it was not in the text, and the clip note had no `next_from`.
- A window line longer than the byte cap is now cut to the span's own columns on it: the first line from the span's
  start, the last to its end. A shorter line stays whole, as before.
- A piece still past the cap is cut at a character boundary. The note gives `next_from` and `next_col`, and the caller
  continues with the new argument `from_col`, a 1-based character column, in the agent's unit since protocol 2. A
  `from_col` outside the span, or past the line, is a usage error naming the span.
- Rows gain `start_col` / `end_col` (the span) and `from_col` / `to_col` (the text; null where it starts or ends at a
  line's edge). All are character columns.
- Reach measured on our corpora: no parsed file has a definition on a line over 64 KiB. Every such file is either CSS
  (no definitions) or JS/TS that extraction already leaves unparsed as a bundle (a line over 5,000 bytes in its first
  32 KiB): wordpress, nocodb, arktype's `dts`, hugo's `renderkatex.bundle.js`. The behaviour is pinned on Lua fixtures,
  a language with no bundle rule.

## 2026-11-25 — `id` is accepted for `node` on every verb that takes a node (agent surface)

- Every row names its session handle `id`, while every verb about a node takes it as `node`. A caller copying the
  handle (flowpath FLOW-0038's `edges_callers {id}`) got a usage error.
- `id` is now an alias of `node`, the mechanism CART-1936 added for `query`/`name`. It covers ADDRESS (`edges_callers`,
  `edges_callees`, `node_text`, `cone`, `ladder` and the planners that share it) and the three write planners that
  declare their own `node` (`txn_plan_declare`, `txn_plan_annotate`, `txn_plan_transplant`).
- The schema publishes `id` as its own property, never required, described as an alias of `node`. graph_info's
  `aliases` column lists `id -> node`. Both spellings with different values are a usage error.
- No verb taking a node has an `id` of another meaning: `journal_get` and `txn_plan_invert` take a journal entry `id` and
  no node, and are unchanged. A spec derives this from the verb table, so a later verb that breaks it fails by name.

## 2026-11-25 — `node_text`: a definition's source text (agent surface)

- New verb `node_text { node | ref | file+line, from?, to? }`. Before it, verbs could find a definition and its callers
  but not its body, so flowpath read `flowtype.lua`'s gfilter and the solve loop with sed (FLOW-0038, FLOW-0047).
- One row: the node row plus `start_line` / `end_line` (its span), `from` / `to` (the lines returned) and `text`, whole
  lines as the file holds them.
- `from` / `to` select a window. It must lie inside the span: outside it is a usage error naming the span, never
  clamped.
- The answer is clipped at 400 lines or 64 KiB, with a `clipped` note carrying `next_from`. When the window's first
  line alone is past the byte cap (a minified file), it is cut at a character boundary (`line_cut`).
- A file changed on disk since the graph read it refuses with the new rule `stale-file`: the old span would cut the new
  text. A graph with no stamp for the file answers with an `unstamped` note.
- On this repository: gfilter is 1 line (91 bytes, 15 ms). A line inside `build()` (366..8446) returns 400 lines with
  `next_from` 766 (40 ms).
- The other half of CART-1913, an unknown argument answering a bare `null`, does not reproduce. `edges_callers {id}`
  answers JSON-RPC -32602 naming the argument and listing the accepted ones on three channels: today's server, the
  reporting snapshot cart-14e5a8c on its own root (through flowpath's `cartq.py`), and Claude Code's MCP client
  through mcpswap. It was already pinned over the wire.

## 2026-11-25 — `jit.attach(f, event)` is a host-handler registration (flowtype)

- LuaJIT's `jit.attach(f, event)` hands `f` to the VM, which calls it at its events (trace, record, texit, bc) with
  values it makes. The solve had no model for it, so `f`'s parameters held nothing and the dump stated no call.
- `jit.attach` is now a native with a model of the same shape as a frame's `SetScript` (CART-1955): one synthetic
  call tagged `contract:host-handlers`, its arguments one tainted spread port, no receiver. With no event
  (`jit.attach(f)`) it detaches and models nothing.
- A builtin with a model but no signature is minted as a native only where the introspected profile has the member:
  `jit.attach` qualifies and `table.unpack` does not (LuaJIT's `table` has no `unpack`).
- `jit.profile.start(mode, cb)` needs no change. `jit.profile` is outside every profile, so `cb` was already handed to
  unknown code and escaped.
- Measured on nvim's runtime `lua/jit/` (19 files): host-handler calls 0 → 5 (`dump.lua`'s three handlers,
  `v.lua::dump_trace`, `bc.lua::h_list`). flowpath's checker gives the same 24 failures before and after; only port
  numbers moved.

## 2026-11-25 — a rendered member re-spells a key in its donor's form instead of being refused (clones)

- The expression IR recorded a constructor key's value but not how it was written. `{ start = …, ['end'] = … }`
  shared one shape, and rendering `['end']` into `start`'s span produced `'end' = …`, which the verify then refused.
- Key literals now carry `form`: `bare`, `quoted` or `bracketed`. Like a number's `base`, it is a fact about spelling
  and no part of the shape.
- `clones.subs_of(tmpl, m, payload_src, donor_src, { lang })` re-spells a key whose form differs from the donor's,
  using the language's `key_spell`:
  - Lua: a bare span takes the bracketed literal as written (`['end']`, `['\\']`, `[ [[a b]] ]`); a plain name is
    unwrapped (`['b']` becomes `b`); a bracketed span takes a bare name quoted.
  - JavaScript: a quoted key that is a plain name is unwrapped, a bare name is quoted.
  - Nothing is decoded. Where the hook declines, or no language is given, the payload's text stands and the verify
    decides, as before.
- Measured on this repository's Lua (17,703 member renders): refusals 480 → 16 (2.7% → 0.1%). The 16 left are
  multi-line and operator holes, refused by design.
- jquery's objects and grocy's arrays had 0 refusals before and after on this population. The ticket's 23.5% / 19.2%
  were measured another way (CART-0766) and are not reproduced here.

## 2026-11-25 — `scope_at`: the locals in scope at a file:line (agent surface)

- New verb `scope_at { file, line }`. `node_at` addresses definitions, so a line inside a 5,700-line function answered
  the function, and finding the locals a hook there can read took awk and grep (flowpath FLOW-0126).
- It lists every binder of every scope around the line that is declared by then, nearest scope first, each with:
  - `kind` and `line` (its declaration);
  - `first_assignment`: the declaration when it has a value, else the first write to that binder;
  - `upvalue`: declared outside the line's innermost function;
  - `shadowed`: a nearer scope declares the same name.
- The answer comes from the language's own scope model, the one the resolver uses. A language with none is a
  frontier, `no-scope-model`.
- The model keeps one binder per name per scope. A `redeclared-later` note names binders declared after the line,
  since an earlier same-named declaration that is live there would be missing.
- Measured: `flowtype.lua` inside `build()` gives 190 binders in 0.6 s.

## 2026-11-25 — `mentions` can answer per site and for one file (agent surface)

- `mentions` answered per file, because its index is per (file, name). Grep parity had to be judged by hand, and the
  verb took no file argument (flowpath FLOW-0048).
- New opt-in argument `sites`: each file gets its occurrences, `{ line, col, kind = def | call | other, resolved }`.
  - An occurrence is a named leaf of the parse tree spelled as the name: an identifier, a field name, or a string
    literal's content. A comment is never an occurrence, so a commented-out call is not a site.
  - The kind comes from the graph: a call record covering the occurrence (with whether it resolved), or a definition
    starting there; otherwise `other`.
  - At most 200 per file; `sites_clipped` counts the rest.
- New argument `file` narrows the answer to one file. A file that does not mention the name is an `absent`
  (`not-in-file`); a file not in the graph is refused `unknown-file`.
- The default answer, without `sites`, is unchanged.

## 2026-11-25 — a partial flow answer names where its escaped object escaped (flowtype)

- A partial verdict used to say only that it rested on an escaped object. On a large tree nearly every reached object
  escapes (WoW w3: 709 of 711 partial answers), so that told a reader nothing.
- Every solve, not only `explain` / dump, now records one ORIGIN per escaped object:
  - the first saturated port it reached;
  - unknown code's port, for an object handed to unknown code;
  - the port where fuel stopped it;
  - or the tainted port whose `escmore` rule released it.
  An object escaping with a carrier takes the carrier's origin.
- Each partial verdict carries `reason = { class, origin, at, object, loc? }`:
  - `class` is the escape class, which says which remedy applies;
  - `origin` is the port, and `at` its label (a parameter, global or field name);
  - `loc` gives file:line where the dump keeps port locations.
  One fix at an origin clears every answer behind it.
- Measured, HEAD vs this change (solve only):
  - verdicts are identical;
  - solve time is within noise (lazy.nvim 24.8-28.7 s vs 24.4-28.1 s);
  - every partial gets a reason: telescope 39 on 4 origins, plenary 64 on 10, lazy.nvim 38 on 11, nvim-nio 9 on 1.

## 2026-11-25 — WoW's frame:GetScript hands back what SetScript / HookScript registered (flowtype)

- `frame:GetScript(name)` was an unknown-receiver host method that returned nothing, so two routes were missing
  (flowpath FLOW-0144):
  - a hook chain's wrapper, `local old = f:GetScript("OnEvent")` then `old(self, ...)`, called nothing;
  - a moved handler, `B:SetScript("OnShow", A:GetScript("OnShow"))`, was never called with `self = B`.
- The WoW ecosystem now declares the handler read (`handler_reads`: GetScript), and each registrar's `name_arg`.
- flowtype keeps the script slots as one host-side table: library site `lib:frame-scripts`, keyed by script name.
  - A registration stores the handler there; GetScript loads it. Both are real IR `store` / `load`, so the dump's
    checker sees them.
  - A name that is not a literal is the dynamic key: it stores, and reads, every slot.
  - The slots are not per receiver. Most frames reach the walk holding nothing (CreateFrame, CART-1695), so a
    per-receiver slot would read nothing. A read gets every handler registered under the name, on any frame.
- On the ticket's shapes: the wrapper now calls the original, plus itself, the documented over-approximation. The
  moved handler's `self` holds B. The dump checks closed with flowpath's checker.

## 2026-11-25 — a WoW frame method that fires a registered script is a call of its handlers (narrow)

- The WoW client runs some script handlers from inside frame methods: `frame:Show()` fires OnShow. A flow-sensitive
  fact (narrow, `facts_at`, devirt) kept across such a call is false when the handler changes the guarded state
  (flowpath FLOW-0144).
- The WoW ecosystem now declares a `fires` list: Show → OnShow, Hide → OnHide, SetAttribute → OnAttributeChanged,
  SetValue → OnValueChanged, and Click → PreClick / OnClick / PostClick.
  - Each entry carries the API documentation sentence it rests on (warcraft.wiki.gg). The pages name the trigger but
    not its timing, so the handler may run inside the call.
  - SetShown, SetSize / SetPoint → OnSizeChanged and SetText → OnTextChanged are not listed: no page names them.
- narrow's interim rule now never treats such a method call as harmless (category `host-fires`) when the corpus
  registers a handler (SetScript / HookScript) for one of its scripts. A script name that is not a literal counts as
  any script.
- Today the wow profile types no frame, so these calls were already `method~` suspects and no fact changes. The rule
  keeps the call a suspect if a profile ever types it pure.

## 2026-11-25 — a to-be-closed variable is a dump gap, `lua54-close` (flowtype)

- Lua 5.4's `local x <close> = v` calls `__close(v, err)` at every exit of its block, with the error object on an
  error exit, and a generic for's 4th value is closed the same way. None of this is modelled. The handler's parameters
  held nothing, and a dump stamped ver 51 (a LuaJIT host) certified that (flowpath FLOW-0053).
- The dump now records the gap `lua54-close`, which blocks the certificate:
  - on the function declaring a `<close>` variable with a value, whatever the stated version (the syntax is 5.4's);
  - on a generic for, other than `pairs` / `ipairs`, at a stated 5.4. An unstated version's dump says ver 51, where
    nothing is closed.
- flowpath's own model is CORE.md D31 (the block as a pcall'd scope). Lowering it here is not done yet.

## 2026-11-24 — a string's metatable set by debug.setmetatable is in the dump's heap (flowdump)

- `debug.setmetatable('', mt)` writes the metatable into the string type's own slot, but the dump left that META cell
  out, so flowpath's checker failed `setmeta:meta (host-store)` once per call (debuglib p10: 2 failures; contracts l34:
  1).
- The cell is now exported, as number's and boolean's are (CART-2017), and `getmetatable('')` reads it. There is no
  `type_metatables` row: a string's `__index` is still the string library.
- flowpath's probes, HEAD vs this change (dumps from this tree, flowpath's own checker): 190 debuglib fixtures and
  115 others (progs-lib, lean-routes, rest, unpackfwd, filter, lua52, newmeta, dumpkeys). p10 and l34 now close, every
  other fixture is identical, and no certificate changed.

## 2026-11-24 — a literal `load` handed an environment is unknown code (flowtype)

- flowtype walked `load("z44 = {}", "c", "t", e)()` as tree code in the default environment. It wrote `_G.z44`, while
  LuaJIT, nvim and Lua 5.2+ write `e.z44`, so the dump certified an empty `e.z44` (flowpath FLOW-0052).
- Unless the stated-5.2 marking applies (CART-2061: the chunk is walked and gapped), a `load` with a 4th argument now
  takes the unknown-code path. Its chunk is not walked, `e` is handed to unknown code, and the dump states
  `loaded-code`. Answers that depend on it are partial, not certified.
- `loadstring` and a `load` without an env are unchanged.
- Corpora: no literal load with an env outside this repository; in it, one (tests/claims_spec.lua:281).

## 2026-11-24 — a JS function-local binding is no other file's name (graph)

- A function declaration, or a `const` / `let` / `var` bound to a function, nested inside another function, can be
  reached from another file only by value. Before, the name join linked to it across files: converse.js's 332
  `feed.messages.at(0)` calls joined a test-local `const at = jid => …` in another file.
- Now such a binding is confined (new node field `fnlocal`) unless its value escapes inside its own scope: returned,
  passed, put in an object (`{ at }`), exported or assigned. A local that escapes keeps every edge it had, and
  `exported` stays as it was, so lua's escaped-local rule (CART-2129) does not apply. That rule would refuse jquery's
  AMD calls, where the module parameter IS the escaped value.
- Moved, attributed row by row over 34 corpora (30 identical):
  - converse.js/src: 332 calls and 139 edges into the test-local `at` removed;
  - the brotardcast parent: 13 such calls removed; 3 calls now take the name's one remaining definition by name;
  - jquery: 2 `hooks.empty.fire()` calls reach the Callbacks object's `fire:`;
  - mootools: 1 `property.camelCase()` call reaches String's `camelCase:`.
- Lint on converse.js/src: one `access-point` finding fewer, for the test-local `at` whose 144 callers were the false
  links.
- Gates: jquery refs 869 → 871 (re-pinned). mootools' known-red marker moves 529 → 530 (CART-2242 unchanged).

## 2026-11-24 — a name's foreign-language definitions no longer decide a call's resolution (graph)

- The tail join answered from the qualified definitions of a name (`T.f`) and used the bare ones only when there were
  none. A qualified list holding only another language's definitions still shadowed the caller's own bare definitions,
  and the language filter (CART-1568) then emptied it. Example: one Python `Stream.login` turned brotardcast's 8 JS
  `_converse.api.user.login(…)` calls into external `no-def`.
- Now a qualified list with nothing in the caller's language is skipped, in extraction and in relink alike. A call
  gets the same disposition with or without another language's definitions in the tree.
- Moved, attributed row by row over 33 corpora (29 identical):
  - brotardcast: 8 calls now resolve to `user.js::login`.
  - this repo: 1,922 Lua calls (`t:sub` 1,025, `gsub` 823, `start` 71 …) go from `no-def` to the refusal a Lua-only
    tree gives them. luajs/pack.js's JS `STRING.sub` had decided them; now the same-named Lua helpers they name do
    (rule `vocab`). 4 Python and 2 JS calls move too: 4 now resolve (3 to `tools/refcheck.py`) and 2 are refused.
  - hugo and sylius: 14 JS calls; 6 now resolve to their bare JS definition and 8 are refused like the Lua calls.

## 2026-11-24 — a generated client reads a dropped reply as unrecognized (peergen)

- When the transport's `exchange` returned nil (no reply), the generated client used to raise inside its matcher
  (`attempt to index local 't'`). A catch-all case (fnpeer's only one) instead bound the nil and read `reply`.
- It now returns `nil, 'unrecognized reply', nil`, the contract's no-case-fits answer, before any case is tried.
- Every generated client (XMPP, gRPC, fnpeer) carries this runtime, so each one's bytes change by these lines.

## 2026-11-24 — a generated peer tries its catch-all reply case last, and the imitation counts it apart (peergen)

- xmpppeer sorted reply cases by their text, so a catch-all case (a bare hole, which matches every reply) came first.
  It absorbed every case behind it, and the imitation counted those reads as recognised. On ejabberd that hit 43 of 111
  operations, with 112 cases never reachable, while the tool reported 111 of 111 read.
- A catch-all is now sorted last, and the other cases keep their order.
- `tools/peergen.lua`'s IMITATION line now counts reads made only through a catch-all separately. On ejabberd: 99 read
  by a specific case, 12 only by a catch-all, 0 unread. Of the 43 operations, 26 now read `error` and 5 read `reply`.
- The build line adds the number of operations that have a catch-all case (43).
- New: `peergen.catchall(term)`.

## 2026-11-24 — a profile's Lua dialect is what its artifact declares, for the profile the graph was given (graph)

- `data.lua_dialect` (how `global` parses, the parses guard's compiler, versionfloor's declared side) took a profile's
  dialect from its NAME: `factorio` meant 5.2, `luajit` or `nvim` meant LuaJIT. Now it reads the profile's declared
  `lua_version`, else its interpreter `lua_runtime` (`LuaJIT …` means jit). A profile with any name gets the version
  it states.
- An OVERRIDE profile now decides the dialect. Before, the root's shape still did: a factorio mod given `luajit`
  parsed as 5.2, and a plain root given `lua-factorio` parsed under the default. A given profile of another language
  still leaves the choice to the shape.
- The `luajit` artifact now states `lua_runtime` (re-distilled; the only change is that field), so every warm cache
  misses once.
- Every profile a shape or an override can activate keeps its dialect: lua-factorio(-11) 5.2, luajit and nvim jit,
  the rest the default.

## 2026-11-24 — the envelope says which profile a root gets, why, and what it implies (agent surface)

- `graph.profile` gains three things:
  - `selected.evidence`: the markers the shape rule matched (`info.json + control.lua`);
  - `runtime`: `{ name, lang, version, lang_version, lang_runtime }`, read off the profile's artifact (lua-factorio:
    lua, 2.0.72, 5.2, on `Lua 5.2`; nvim: on `LuaJIT 2.1…`). A polyglot root gets a list, one per runtime in force; a root without a profile gets null;
  - `dialect`: `{ version, source }`, the Lua dialect the files were parsed under, and where it came from.
- `graph_info` adds a `profile-selection` note that says all of it in one sentence, including the no-profile and
  override cases. FLOW-0106 had to grep shapes.lua to learn why a factorio mod dumps at version 5.2.
- Additive: no field was renamed or removed.

## 2026-11-24 — a one-line program gets the same top-level region as its multi-line self (graph)

- A top-level statement counted as a function definition, and so minted no region, whenever any function started on
  its first line, including one nested deep inside it. One-line programs (minified bundles, IIFEs) therefore lost the
  region that owns their module-level calls.
- Now the definition must lie inside the statement and not be nested in another function within it. The test is
  structural, using the spec's `fn_types`.
- Moved, attributed row by row (34 corpora):
  - synjs `min.js` and hugo's two bundles each gain their region and its refs: synjs +1 node / +1 ref, go +2 nodes /
    +10 refs, both re-pinned;
  - one ref in this repo;
  - nothing else.
- Whether a module-level call with a callback argument is a definition is unchanged and open: CART-2304.

## 2026-11-24 — a call's owner is judged by its column on a one-line program, too (graph)

- Extraction decided "is this call at module level?" and "which function holds this php `$var`?" by the call's line
  alone. On a one-line program it took whichever function starts on that line. Now it uses the call's column, as the
  recorded owner and the parallel relink always have, so inline and parallel extraction agree. Across 33 corpora one
  edge moved: hugo's minified `greet.bundle.js -> g` registration, which only the inline graph had.

## 2026-11-24 — a `@claim` check in a document can no longer run code (security)

- The pre-commit hook evaluates every tagged claim's `check:`. In a document — the root `*.md`, and anything else the
  scan reads outside `lua/` and `tools/*.lua` — a check is now declarative. It may use only
  `require('cartograph.<name>')` with a plain literal, field reads, `#`, arithmetic, comparisons, `and` / `or` /
  `not`, literals, and `count(t)`.
- The check is decided statically before it runs, and evaluated with only `require` and `count` in scope. Anything
  else (`os`, `io`, `vim`, a module's functions, method calls, function literals) is refused by name and fails the
  audit; nothing of it runs.
- Checks in Lua files still take any expression: those files run as code anyway.
- CHARTER.md's schema check is rewritten to the `count` form.

## 2026-11-23 — an unchanged mods dir reopens warm without re-deriving its roster

- `ecosystem.roster()`'s recipe (`spec.seen`) records what the roster was derived from: each mods-dir entry with its
  stamp (a directory with its manifest's stamp), and the mod list's stamp. `ecosystem.unchanged(rs, meta, stack)`
  tells a warm diff whether it would derive the same roster.
  - When everything matches, archive packages keep their files and unpacked packages are walked again.
  - When anything differs, the diff takes the full re-roster and hands back the new recipe. That covers a new,
    missing or re-stamped archive, a changed or new manifest, and a changed mod list.
- On the user's mods dir: the diff took 3.4 -> 0.8 s and a fresh-process warm open 5.1-5.4 -> 2.7 s; graphs identical.

## 2026-11-23 — a zipped mods dir reopens warm in 5 s, not 33 s

- A warm diff asks each stamp of the substrate once (`transport.build(spec, { memo_stamps = true })`, for a stack
  serving one pass). The zip kind had stat'ed its archive on every entry stamp, listing and read, at 2.4 ms each over
  /mnt/c. The diff went from 30.5 s to 3.4 s.
- A small zip (<= `whole_max`) is read whole at its second entry read, not on open, so a roster holding one manifest
  per archive no longer keeps them all in memory: 282 -> 48 MB.
- On the user's mods dir (198 packages, 5663 files): fresh-process warm open 33.0 -> 5.1-5.4 s, peak 1,087 -> 802 MB;
  cold 59.5 s, unchanged; graphs identical.

## 2026-11-23 — graph caches can live elsewhere (`CARTOGRAPH_GRAPH_CACHE_DIR`); the test suite no longer writes yours

- `cache.base()` is where graph caches live: `$CARTOGRAPH_GRAPH_CACHE_DIR` when set, else `stdpath('cache')/cartograph`.
  `tests/run.sh` points it at the suite's throwaway state home, so fixture graphs never land in your cache home.
  80,241 had accumulated since 2026-07-24, about 2,000 a day. They are not pruned; that is your call.
- ab-equivalence sides now get their own graph base too, as they already got their own cache home.

## 2026-11-23 — a zip stamps only what it holds

- The zip transport's `stamp(<archive>::<name>)` now answers from the central directory. An entry, or a directory its
  entry names imply, is present with the same value as before. Any other name is `absent`, as `read` already said. The
  archive itself (`<archive>::`) is present. An archive that cannot be opened is `unavailable`.
- Before, any name stamped present, so a shape probe of a zipped package matched every shape. Over the user's 196 mod
  zips, 166 now match only `factorio-mod` and 30 match none (no entry file: modpacks, asset and library packages).
  Their graphs and warm reopens are unchanged.

## 2026-11-23 — a symlinked package directory is a boundary (graph)

- Boundary detection (`shapes.profiles_below`) now follows a symlinked directory exactly as file listing does: a link
  that leaves the root is followed, an internal alias is skipped, and two aliases of one directory count once.
- A root assembled from links (the factorio corpus: each mod a symlink) gets per-package profiles. For the factorio
  corpus, 4 lua-factorio boundaries. Same corpus, before -> after:
  - 4,643 calls change disposition: 3,895 no-def -> stdlib, 738 no-def -> resolved to `lua-factorio::…`, 10 typed by
    inference;
  - nodes +40 (minted lua-factorio externals), ref edges +552 (into them); nothing removed.
- No other corpus moves: the other three corpora with a symlinked dir near the root (bwipp, gforth, rust) link inside
  the root, which is skipped as before.

## 2026-11-23 — a zip's duplicate entry names are reported, not resolved silently

- An archive with two entries of one name keeps its behaviour, now stated: a read serves the LAST copy (as `unzip -o`
  and Python's zipfile do), and a listing names the path once. It is now reported:
  - `zip.open` returns `dups` (each name with its copies: offset, sizes, crc);
  - transport stacks gain `anomalies(path)` (`<archive>::` names the archive);
  - each archive package of an ecosystem roster carries `anomalies`;
  - the roster audit (`A.anomalies`) and report (an ARCHIVES section) list them.
- The user's 196 mod zips have none (audit: 198 packages, 0 anomalies).

## 2026-11-23 — each zipped mod of a roster is its own scope and runs under lua-factorio (graph)

- In a mods-dir roster (`mods://<dir>`, extracted with `roster`), every package is a resolution boundary with the
  lua-factorio profile, as the same mod unpacked always was. Names no longer resolve across mods, and Factorio's API
  calls classify against the profile. The profile comes from the ecosystem's new `boundary.profile` declaration.
- Measured on the user's mods dir (198 packages): refs 33,909 -> 30,111, use 35,749 -> 30,770, reg 1,139 -> 1,030,
  nodes +57, imports unchanged. On three Space Exploration mods, the zips and the same mods as directories now agree on
  every edge and call row (72 ref rows differed before).

## 2026-11-23 — a mods-dir roster (zipped mods) reopens warm; a warm open never serves or saves an emptied graph

- `ecosystem.roster()` returns `spec` (ecosystem, dir, enabled_only). Pass it to extraction as `roster` (with `roots`)
  and the cache records it: a warm open re-derives the roster — a new or upgraded zip included — and re-extracts only
  what changed. On the user's Factorio mods dir (196 zips, 5663 files, 51,407 nodes): warm 33 s, every node back,
  where it used to serve 0 nodes and save that. `treesitter.extract` also takes `roots` (label -> dir or
  `{container, prefix}`) in place of an `abs` function.
- A warm open that would read every recorded file as deleted, or whose splice leaves none of the graph's parsed nodes,
  is refused with the reason: cold, the cache untouched. A `<scheme>://` root whose cache records no roster is cold.
  `cache.open_async`'s `on_done` then receives `(nil, why)`; the cockpit re-opens cold.

## 2026-11-23 — profile source roots are names resolved on your machine (config: `source_roots`)

- Shipped profiles no longer carry the distilling machine's paths. A source root is `root:<name>[@version]`, resolved
  where it is used: `config.source_roots[name]` first, else a discovered install — `nvim-runtime` ($VIMRUNTIME),
  `luals-meta` (the lua-language-server install's meta/template), `otp-lib` (the `erl` install's lib/), `zig-std`
  (`zig env`), `rbs` (the gem at exactly the distilled version) — else it REFUSES with the reason (hover's location
  is then an honest frontier). `wow-api` and `gem-rbs-collection` come from config only.
- lsp go-to-definition into a profile, flowtype's host model, hostsummary, csig and ruby-rails read through it.
- erl-macros' provenance is `xmpp/include` plus the sha256 of its headers, not a path. luajit, nvim, otp-api, wow,
  zig-std and ruby-core changed only these fields (all other content identical); the distillers now write names.

## 2026-11-23 — a keyed PHP array is not an array callable (graph; cache v397)

- An array argument is a `callable` only as `[$obj_or_class, 'method']`: exactly two positional elements, the second a
  string. A keyed array (`['user' => $u, 'mode' => 'x']` had read as a callable named `mode`), or one of any other
  length, is an expression. Callable arguments: grocy 148 -> 0, sylius 1,635 -> 229, php 27 -> 5, jquery 64 -> 14.
- Registries discovered from those false callables are gone: grocy `renderPage` (and its 95 unresolved dispatches),
  sylius `addTag` and `addSubResourceData` (unresolved 147 -> 35). Ref and node counts are unchanged on grocy, php and
  sylius; link results unchanged.

## 2026-11-23 — the environment is chosen in the world the extraction reads

- Project shapes (marker files, an implied directory, a WoW manifest's head, a `.cabal` found by listing, node's
  `package.json` entry points), and so the L2 profile, the packs and the polyglot boundaries, are probed through the
  extraction's transport — inline, parallel, relink, and the cache's profile-identity gate (through the manifest's
  recorded stack). `shapes.probe / select_env / profile_for / packs_for / profiles_below` and `boundary.detect /
  identity` take it; nil is the disk, as before.
- erlfeatures (configure.ac, vars.config.in, rebar.config, the gated sources, listed and read) and go's module path
  (go.mod, `resolve_import`'s 6th argument) read through it too.
- Unchanged on disk-backed trees: identical profile / packs / boundaries / counts on rails, factorio-mods, desynced,
  erlang (5 features), go, sylius, python and microservices-demo.

## 2026-11-23 — the last three graph walks go through the transport (helm charts, the Forth provider, Lua packages)

- helmgraph finds charts and their templates, and reads values/templates, through the graph's transport (template order
  and dotfile exclusion as before).
- The tokens (Forth/PostScript) provider walks, reads and stamps through `opts.transport` and records it on the graph,
  as the tree-sitter provider does (CART-2282).
- A Lua package boundary (factorio `info.json`, a WoW `.toc`) is looked for, and a package directory listed, through
  the transport the extraction / relink / store lookups use. Unchanged on disk-backed trees: identical on
  factorio-mods, postscript, bwipp, gforth and the microservices-demo chart.

## 2026-11-23 — files are FOUND through the graph's transport too

- A transport stack's directory listing now includes what an overlay layer adds under a directory (its own files and
  the directories they imply), so a walk — extraction's own, and every pass below — finds a file that exists only in
  an overlay world. A stack without an overlay lists exactly as before.
- k8s (find), ansible's scan, the .toc loader's walk, versionfloor's gemspec listing, symfony's routing/twig scans and
  grpcpeer (given the graph) walk the graph's transport instead of the disk. Unchanged on disk-backed trees: identical
  outputs on microservices-demo, sylius (116 routes), rails and go.

## 2026-11-23 — a cache is the graph of a root through ONE stack (cache identity)

- `cache.open` / `open_index_only` / `open_async` / `warm_streamable` / `cache.graph` take `opts.transport`, the stack
  the caller reads the root through (nil = the disk default). A cache built through a different stack is a cold open
  with the reason in the note (`cache built through zip+disk, disk requested — cold`); an overlay request is never
  warm. Before, a root was served whatever stack's graph was saved last.
- `cache.save` / `save_bg` refuse a graph read through an overlay, or a virtual (world.edit) graph, by name, so a
  what-if world can no longer evict the tree's cache.

## 2026-11-23 — a graph says which world it was extracted from (graph; cache v396)

- An extraction given a transport (an overlay world, an archive or mods-dir stack) records it as `data.transport`, on
  the inline and the parallel path, so the resolution passes, postpasses, verbs and refreshes that follow read the same
  world; they had read the disk. No transport, or the disk default, records nothing: ordinary graphs are unchanged.
- The cache manifest keeps a recorded archive stack, so a warm open diffs and reads through it; an overlay's in-memory
  texts are never persisted.

## 2026-11-23 — more passes read a graph's files through its transport (k8s, proto, ansible, grpc, versionfloor, toc, flowtype)

- k8s (manifests, skaffold.yaml, kustomization kind), proto, ansible, grpcpeer, versionfloor's project declarations,
  the WoW .toc loader, flowtype's tsconfig / package.json / go.mod / go-file reads, consumers' roster and the
  template-sites tactic read through the graph's transport at the path it names (an overlay world, an archive, a
  `self://loaded` graph), via source.text_reader / line_reader. Unchanged on disk-backed trees: identical outputs on
  microservices-demo (68 k8s files, 8 protos, 16 grpc operations), go, mootools, jquery, grocy.
- Still the disk, filed: file DISCOVERY walks (CART-2283), environment selection before extraction (CART-2284), and an
  extraction from an overlay does not record its transport on the graph (CART-2282).

## 2026-11-23 — registries, handlers and django routes read the argument, not the call's line (graph; cache v395)

- xlang's handler fallback, greenspun's deep tier (`:CartographDiscover!`), its key-prefix fallback and django's route
  names read a call's source through the graph's transport (an overlay, an archive, a `self://loaded` graph) and only
  from the ARGUMENT in question (every argv entry now carries its range). A neighbouring call on the same line no
  longer lends this call its closure, prefix or `name=`.
- django takes only the `name=` keyword: `app_name=` and a string that merely contains `name="…"` no longer make a
  route (rails/discourse lost one phantom route; python/oscar keeps its 161).
- Deep-only registries that were phantoms of a neighbouring closure are gone (sylius 10, e.g. `setDefault`; grocy
  `orderBy`; desynced `StabilityAdd`; factorio `get_custom_event_id`). A closure inside an options table
  (`{ callback = function () … end }`) still counts. Link results and default bindings are unchanged on 14 corpora.

## 2026-11-23 — a key site is the key's own argument, not a text match near the call (graph; cache v394)

- A string-key dispatch link and a SQL table use anchor at the key INSIDE the argument it came from. Each key-capable
  argument now records its own range (argv `p`, read through `argv.range(c, i)`). The anchor falls back to the
  argument's whole range when the argument does not spell the key, and to the call's callee token when there is no
  argument to anchor at (a config pin, an `any_call` import). A SQL string a local carries to the call anchors at the
  literal's definition. The old search over the call line and the 4 lines below is gone.
- Measured on 15 corpora: 332 of 1,447 site rows moved, all by class. mantisbt 257: flow-traced SQL now at its literal
  (127 had matched an unrelated token, e.g. `bug_delete(` for the table `bug`; 130 had fallen back to column 0).
  ejabberd 53: an iq handler registered with a `?NS_*` macro now covers the macro instead of column 0. sylius 8 and
  rails 6: literals more than 4 lines below their call. mootools 4: `'morph'` instead of the variable `var morph`.
  desynced 4: the import call's own `"Chat"`, not the BindAction's. Ref and node counts are unchanged.

## 2026-11-23 — string-key and SQL site ranges read the graph's own text (graph: xlang / sql passes)

- A site anchored at its key literal (a string-key dispatch link, a config pin, a SQL table use) reads the file through
  the graph's transport at the path the graph names, not from disk at `root/file`: an overlay world's or archive's text,
  and a multi-root (`self://loaded`) graph's files, which had always fallen back to the call line's column 0.
- Both passes scan the call line and the 4 lines below it (xlang had scanned 3). Measured on 15 corpora: no site range
  moved (1,447 rows identical); no xlang key sat more than 1 line below its call. (Superseded the same day: the next
  entry anchors at the argument itself, and there is no window.)

## 2026-11-22 — `why` says where a call site's fact came from, per site (agent surface, LSP `cartograph/why`)

- A call row's `tier` is the SITE's rung now, not its edge's: a config-pinned site is `declared` even where another site
  of the same caller -> target put a stronger flag on the shared edge (it had read `proven` / `xlang`), and an unpinned
  sibling of a pinned site is no longer `declared`. `edge_tier` names the edge's rung where the two differ; `basis` is
  `site` (the record decided) or `edge` (the edge's strongest flag stands).
- New on every call row: `origin` (observed / derived / supplied — `unknown` for a refused or frontier site), `rule` (what
  put the target there: config.pins, the hedge's rule, or the resolution stage) and `reasons`, the list of
  { kind, rule, … } records the rest is read from. Existing fields (`status`, `hedge`, `prov`, refusal fields) keep
  their meaning.
- A call that leaves the tree (`require`, `ipairs`, `math.floor`: the record's external disposition) is `status =
  external` with its disposition's reason as `rule` (e.g. no-def, prefix, stdlib, typed-receiver, std-alias), origin derived (supplied for the
  unique-owner guess), and no `frontier-is-the-answer` note; it had read as a frontier, "nothing was concluded".

## 2026-11-17 — PHP: a require wrapper is recognised by its body, not its name (graph; cache v336)

- A function whose body includes a path ending in one of its parameters (mantis's `require_api`) includes, at each
  call resolved to it, that path with the call's literal argument. The edge no longer rests on the verb's name
  (`require_*` / `include_*` / `load_*`): `plugin_require_api` gets its edges, and a `require_*` verb whose body
  provably includes nothing (`require_css`, which records a stylesheet) loses the edge its name gave it.
- mantisbt: 2,821 `require_api` edges keep their targets and are hedged by their PATH now (`via = path-tail`:
  `$g_core_path` is a global), 15 `require_css` edges withdrawn, 2 `plugin_require_api` edges added. No import edge
  there rests on a name any more. Where the wrapper's body is outside the tree (mantis's core/ alone), the name stays
  the fallback.

## 2026-11-17 — graph_info and the require-cycle lint say which includes are a guess (agent surface; cache v335)

- A hedged import edge (`inferred`) now carries `via`: `loader-name` (a verb recognised by its name, mantis's
  `require_api`) or `path-tail` (a computed path matched by its tail), and the store's import index keeps both.
- `graph_info` carries an `import-trust` note: how many import edges are hedged, and why. mantisbt: 2,869 of 3,294.
- A require cycle through hedged imports says so: mantisbt's 60-module cycle rests on 487 hedged imports of 490 (486 loader-name).

## 2026-11-17 — PHP: a computed include path is an import edge (graph; cache v334)

- `require_once( __DIR__ . '/x.php' )`, `dirname( __DIR__, 2 ) . '/core.php'` and a local bound once
  (`$t_dir = __DIR__ . DIRECTORY_SEPARATOR; require_once( $t_dir . 'x.php' )`) now give an exact import edge; they gave
  none. A prefix that cannot be known from the file (`$g_absolute_path . 'api/soap/' . 'mc_api.php'`, a config call)
  leaves the literal tail, matched at a path-segment boundary while unique, and the edge is hedged (`inferred`).
- Page dispatch from request data, a parameter in the middle of the path and a path above the root stay without an edge.
- mantisbt: 108 import edges added (75 exact, 33 hedged), none removed; 64 of its 72 `$dir . 'x.php'` includes resolve.

## 2026-11-17 — versionfloor: Lua's string escapes are a ceiling and a behaviour split (report)

- An escape 5.1 reads as the bare letter and 5.2+ refuse (`"\."`, `"\%"`, a backslash before a UTF-8 byte, a
  malformed `\x` / `\u`) is a REMOVAL: the report shows a CEILING 5.2, and a LuaJIT declaration is a broken promise
  (LuaJIT refuses them too). wow_addons: the 26 files 5.4 refuses for an escape, each at the reported line.
- `\xXX`, `\u{XXX}` and `\z` without a line break load on 5.1 with another meaning: a BEHAVIOUR SPLIT at 5.2, shown
  when the supported range straddles it. `\z` is a 5.2 floor only with a line break after it.
- What each escape means is asked of lua5.1 / 5.2 / 5.4 / LuaJIT by tools/luafloor.lua (the `escapes` section of
  spec/luafloor.lua); the escapes are found by Lua's string lexing, since an escape 5.2 refuses tears the tree.

## 2026-11-17 — Java: a variable of a nested class type names its lexical class (graph; cache v333)

- A call through a local, parameter or loop variable declared with a simple nested class name resolves on that
  class's path: thrift's `for (_Fields field : ..) field.getFieldName()` in every struct (574 calls on hive). A field
  of that type is still left to the earlier reading.
- A loop / catch / resource variable declared with a qualified type keeps it: `for (IndexRoutingTable.Builder b : ..)
  b.build()` in RoutingTable.java had reached RoutingTable's own Builder.build (7 such on elasticsearch server).

## 2026-11-17 — Java: receivers the expression itself types — JDK final-method chains, ternaries, casts (graph; cache v332)

- `getClass().getName().compareTo(..)` is the JDK's String.compareTo (getClass is final, Class is final): external,
  no longer a name join over every project compareTo (908 calls on hive's thrift api).
- A parenthesized, ternary or cast receiver is typed by its terms — `(std ? STANDARD_FACTORY : TUPLE_FACTORY)
  .getScheme()`, `((IndexRequest) r).indexSource()`, `(new Client(p)).recv_x()`: one target resolves, several are
  refused over exactly the dispatch set (hive: 908 getScheme calls refused over 2 candidates, not 1,816).
  elasticsearch server: 43 calls resolved; 2 wrong same-file picks withdrawn (`((BytesStream) s).bytes()` had linked to
  an unrelated static bytes(XContentBuilder)).

## 2026-11-17 — Java: a method inside an anonymous class body is reached only from inside it (graph; cache v331)

- A call outside an anonymous or enum-constant body no longer resolves to a method declared in it (such a method is
  keyed to the named class around it, `Outer::execute`): it is refused `blocked`. elasticsearch server: 901 calls,
  e.g. `masterClient().execute(..)` had linked to an anonymous `ClusterStateUpdateTask.execute`.
- A `this` / implicit-this call inside such a body reaches that body's own member first (it shadows the outer
  class's); several of the name there are overloads and refuse. server 122, hive 10, libs 8.

## 2026-11-17 — graph_info: how much of each language the mention index covers (agent surface, graph; cache v330)

- `graph_info` carries a `mention-index-coverage` note: per language, the definitions whose name the mention index
  skips, by rule — `short`, `stdlib`, `shape`, `off` (a language that opted out), `unexplained` (no rule; expected 0).
  elasticsearch libs java 685 of 13,014 (157 short, 528 stdlib); hugo go 505 of 8,680; jquery/src 44 of 392.
- A file with definitions but no function body (a java record with no methods) now has a mention-index entry for
  their names; `mentions` lists it.

## 2026-11-17 — Java: overloads in the caller's own file are decided by argument count (graph; cache v329)

- The arity pass now also reads a same-file refusal whose candidates are overloads of one class: `new x_result()`
  beside `x_result(int)` and a copy constructor reaches the no-argument one. Overloads that share a count (they
  differ by parameter type) stay refused, as do overloads spread over two same-named nested classes.
- A record's implicit canonical constructor carries its components as parameters. It had none, so the pass read it
  as taking no argument: `new E(Set.of(..))` linked to a declared `E(List)` constructor, and now it is refused (both
  take one argument).
- A method inside an anonymous or enum-constant body is no candidate of a call outside that body, and a call inside
  one is not decided by either same-file pick (the anonymous class may inherit the name).
- A class spelled qualified, `new B.K()`, `new B.K().m()` or a variable declared `B.K<..>`, is decided by its head: an enclosing
  class or its member gives the path; a head no enclosing scope names is another file's class, and the call is not
  matched to this file's `K` (`settings.build()` on a `Settings.Builder` had linked to the file's own `Builder`).
- hive standalone-metastore: 3,910 calls resolved; elasticsearch server 10,151 (plus 59 record constructor calls, 7
  wrong record picks withdrawn), libs 1,039 (plus 30, 10 withdrawn).

## 2026-11-17 — Java: a call into one of many same-named nested classes resolves by lexical class (graph; cache v326)

- A Java method node carries `cpath`, the dotted path of its class (`ThriftHiveMetastore.a_args._Fields`), and a call
  that names a class through `this`, implicit this, a written class name or `new X()` carries the path of the class
  it means: the member type of the innermost enclosing class that declares it. A same-file refusal takes the one
  candidate on that path.
- It still refuses overloads on one path, a lookup that passes a class with a supertype clause or an anonymous class
  body, a qualified spelling (`new B.K()`, `B.K.f()`), and a candidate with no path. hive standalone-metastore: 1,722 calls resolved (1,148 `_Fields.findByThriftId`, 574 `new X()` in the thrift
  Processor / AsyncProcessor); elasticsearch server 28, libs 0. Every one was checked against an independent scan of
  the source's class nesting; nothing else moved.

## 2026-11-16 — Java: library supertypes no longer stand in for project classes (graph; cache v325)

- A supertype imported from the JDK (`import java.util.Map.Entry; class E implements Entry`) keeps its row but is
  marked external, so the project's own `Entry` classes stop gaining `E` as an implementer.
- A supertype whose import binds to no file in the tree (log4j's `AbstractStringLayout.Builder`, a test framework
  outside the root) is marked `ext` on its row and skipped by every hierarchy reader. A call keyed by such a class
  (`super.visitField()` on an ASM `ClassVisitor`) is external instead of joining a project method by name.
  elasticsearch/server: 471 wrong joins withdrawn, 184 of them a `super.m()` that had resolved to its own override;
  libs: 17 (CART-2079).

## 2026-11-16 — Java: a nested class extending a same-named nested class inherits through it (graph; cache v324)

- `class Builder extends FieldMapper.Builder` (and `implements Outer.Same`) now records its supertype. Its inherited
  methods resolve to the outer class's nested class (`FieldMapper.Builder` → `Mapper.Builder::build`).
  elasticsearch/server: +38 resolved; libs: +7. Nothing else moves (CART-2080).

## 2026-11-16 — Java: an inherited method is found through the right class's parent (graph; cache v323)

- When a call on a class must walk up to a parent class, the class is now the one its name means from the calling
  file: the caller's own file, its import, or the same package. An imported `p.a.Bound` no longer reaches the parent of
  an unrelated nested `Holder.Bound`. A nested subclass whose simple name collides elsewhere now finds its parent:
  elasticsearch/libs +21, server +6 (CART-1964).

## 2026-11-16 — Java: nested types and lambda parameters are typed correctly (graph; cache v322)

- A receiver declared as a nested generic type (`ImmutableOpenMap.Builder<K, V>`) is typed as that nested class. It
  is the outer class's nested class, not the caller's own class of the same name, when the tree has the outer
  class's file.
- An untyped lambda parameter (`(handlers, x) -> handlers.addMethod(…)`) no longer borrows the type of a field it
  shadows. A nested JDK type (`Map.Entry`, `System.Logger`) stays external instead of joining a project class of the
  same simple name.
- elasticsearch/server: +253 resolved, 32 retargeted to the right `Builder`, 67 wrong joins withdrawn (CART-1963).

## 2026-11-16 — `type-cycles` finds JPA relationships traversed from both ends (graph field; cache v321)

- `data.typerefs` rows now record each field's JPA relation (`jpa`, `mappedby`) and its Lombok exclusions (`xeq`,
  `xts`). A row with an empty `field` records the structural methods Lombok generates for the class (`lombok`).
- `type-cycles` reports `bidirectional`, the mapped relationships (`@OneToMany(mappedBy = "g")` ↔ `g`), and
  `bidirectional_traversed`, where the same `equals` / `hashCode` / `toString` reads both ends. A read is either
  hand-written code or Lombok-generated (`@Data` on an entity, the classic case). Such a method recurses forever on
  any populated instance. Tested on fixtures only: no JPA corpus is available on this machine (CART-2120).

## 2026-11-16 — C++ calls on a global variable are typed (graph; cache v320)

- `g_settings->get(...)`: a receiver that is a global variable now resolves through the global's declared class
  (`qhow = 'global'`). luanti: +111 resolved. 7kaa: +295. Inside a member function this applies only when the
  class and all its bases are declared in the tree, since a member of the same name would shadow the global.
- C / C++ module variables carry `tcls` / `tptr`: the declared class and its pointer depth (CART-2119).

## 2026-11-16 — C / C++ reference, array and double-pointer parameters are listed (graph; cache v319)

- A function's `params` (and `param_types` on its row) now include parameters declared as `const Foo &r`,
  `Foo &&rv`, `int a[]` or `Foo **pp`. They were missing, so a C++ function could look as if it had fewer
  parameters than it does. luanti: 1,256 functions affected. Calls and edges are unchanged (CART-2118).

## 2026-11-16 — the Java type graph, and a `type-cycles` tactic (graph field; cache v318)

- Java fields record the class names their type refers to, including generic arguments and array elements:
  `data.typerefs` rows `{ typename, field, refs, static }`.
- Toolbelt tactic `type-cycles` reports recursive type components, which `equals` / `hashCode` / `toString` read a
  field that closes a cycle, and which cycles one of those methods traverses all the way round. Counts are a lower
  bound: a type name two files define is dropped. On elasticsearch/server, 9 types meet that precondition for
  `equals` / `hashCode` and 1 for `toString`, all tree- or chain-shaped, so none is a back-pointer bug (CART-0697).

## 2026-11-16 — declared types are stored, and node rows show them (agent surface + graph; cache v317)

- C, C++, Go and Rust record each binding's declared type exactly as written. A module variable's node carries `ty`
  (`const Foo*`, `*Foo`, `&Bar`). A function's node carries `ptypes`, aligned with `params`, with `''` where none is
  written. An inferred type (`auto`, `:=`, an untyped `let`) is not recorded (CART-0696).
- `node_find` / `node_at` rows gain `type` on such a variable and `param_types` (`{ name, type }`) on such a function.
  Rows for other nodes are unchanged.
- Resolution is unchanged. Cache +0.2-0.5%.

## 2026-11-16 — Erlang / Haskell: calls on a multi-clause function's last line have their caller (graph; cache v316)

- In a function with several clauses (Erlang) or equations (Haskell), a call on the last line past the first
  clause's end column belonged to no function, so it had no caller edge. ejabberd: 156 calls; ghc compiler/GHC/Core:
  135. Nothing resolves differently (CART-2115).

## 2026-11-16 — C++ name matches that contradict the receiver's declared class are withdrawn (graph; cache v315)

- A C++ call resolved by name into a method of a class unrelated to its receiver's declared (or enclosing, or field)
  class is now external, `ext.why = 'typed-receiver'` with the declared type. Unrelated means not that class, not an
  ancestor, not a descendant. luanti/src: 70 withdrawn, e.g. irrlicht `IImage::fill` had linked to a project
  `MeshMakeData::fill`. When the ancestry is not fully in the tree nothing is withdrawn (CART-2114).
- typedef / `using` aliases of a class are recorded (`data.typealiases`), so a receiver declared through an alias is
  its class's.

## 2026-11-16 — C++ inheritance is recorded (graph; cache v314)

- A C++ class's base classes are `data.extends` rows, one per base. A typed member call (binder, field, implicit this)
  whose class does not define the method resolves to the nearest base that does. Two bases at one level that both
  define it are refused. luanti/src: +466 resolved (CART-2116).
- Lint's dead-function alibi (`overridden-by`) now covers C++ overrides of a base method.

## 2026-11-16 — C++ member-field receivers are typed too (graph; cache v313)

- `m_env->step()` inside a member function, where `m_env` is a field the class declares (usually in its header), now
  resolves through the field's declared class, as a declared local does. `this->m_env->step()` too. luanti/src: +542
  resolved, `qhow = 'field'` (CART-2112).
- `data.fieldtypes` gains C++ rows `{ typename, field, ftype, ptr }`, where `ptr` is the pointer depth. A call record
  carries `rfld` (owner class, field, operator).

## 2026-11-16 — a chain whose head only a profile resolves is typed on the first open (graph; cache v311)

- `x.querySelectorAll(s).forEach(…)`, where the node profile resolves `querySelectorAll` and declares its return type
  `NodeListOf`, now resolves `forEach` to `NodeListOf.forEach` when the graph is first built. Before, only a later
  refresh resolved it. converse.js: +3. A cold graph and a refreshed one now agree (CART-2110).

## 2026-11-16 — C++ member calls are typed by their receiver's declared class (graph; cache v310)

- A C++ call `x->m()` / `x.m()` whose receiver is a parameter or local declared as a class, a `this->m()`, or a bare
  `m()` inside a member function now resolves to that class's `m` when exactly one definition of it exists, `prov =
  'recv'`. Only calls unresolved before are affected; nothing resolved is retargeted. luanti/src: 15,196 -> 16,878
  resolved. 7kaa: 13,970 -> 16,228 (CART-2111).
- Typed only when the operator fits the declaration (`->` on a pointer, `.` on a value or reference): `->` on a class
  value is its `operator->`. A template parameter, `auto`, `std::` types, templates and overloads key nothing.
- A call record carries `rcls`, the receiver's class.

## 2026-11-16 — `prov = 'recv'`: a resolution the receiver's TYPE keyed is no longer `base` (graph field; cache v309)

- A call resolved by an exact match on a key the language spec qualified from the receiver's inferred type is
  `prov = 'recv'`. The cases are a declared binder type (java / go / rust / zig / php), the enclosing class of an
  implicit this / self / `$this` / super (java / php / ruby), or a `new T()` receiver. `base` now means a name
  matched: a bare name, a class the source wrote (`T::m`, `Class.m()`), or a typed key that missed and landed by its
  tail. Targets are unchanged. elasticsearch/libs: base 16,669 -> base 6,656 + recv 10,013. ripgrep: 504 recv.
  luanti/src: 0 (CART-0695).
- A call record carries `qhow`, the mechanism: `binder` / `self` / `super` / `ctor` / `written`. `edges_callers` rows
  and `census.by_prov` show the new value. No protocol bump: `prov` was always an open set of resolver names.
- Cache VERSION 309: every cached graph re-extracts once.

## 2026-11-16 — a polyglot root applies a profile PER BOUNDARY (agent surface + graph fields, additive)

- A root whose build markers below (up to two directories down: `rebar.config`, `package.json`, …) add a language
  the upward probe lacks is POLYGLOT: each file takes the profile of its nearest boundary declaring its language. The
  brotardcast parent opened as one root resolves 64,757 calls, up from 39,576 (+25,181, all `stdlib`: OTP on the
  ejabberd side, node on converse.js) (CART-2108).
- The graph carries `profiles` (the boundaries: dir, source user / computed / default, markers, language -> profile);
  `profile` on such a graph is a display summary of the runtimes (`node+otp`).
- `graph.profile` gains `boundaries` on a polyglot root; `below` keeps the shapes NO boundary applies (upward wins for
  a language). `graph_info` adds a `profile-boundaries` note.
- Cache: a polyglot root's manifest carries the boundaries' canonical key and is gated on it: a marker added or removed
  below is a clean miss. A root whose markers below add nothing (51 of 51 cached roots but hugo) keeps its key, its
  graph and its envelope byte for byte. No VERSION bump, no protocol bump.

## 2026-11-16 — `sites { kind = 'literal' }`: where a name is handled as a STRING (agent surface, additive)

- `sites` takes `kind = 'literal'`: every string literal whose content is the name (`fname == 'loadstring'`), found
  by parsing, with its enclosing function. A `literal-by-function` note ranks the functions. Only on request: the
  default kinds are unchanged (CART-1983).

## 2026-11-16 — every answer names the environment profile in force (agent surface, additive)

- `graph.profile` on every envelope: `{ name, selected, below }`. `name` is the profile in force (null when none);
  `selected` is the shape and directory that chose it, or `override`; `below` lists build-system shapes up to two
  directories DOWN whose profile the root does not apply.
- `graph_info` adds a `profiles-not-applied` note naming them: a monorepo parent applies none of its children's
  profiles, and their environment calls read as external while every count looks clean (CART-0815). Selection itself
  is unchanged.

## 2026-11-16 — `mentions`: a definition's own file lists its name (agent surface; cache v306)

- The mention index now holds each file's own DEFINITION names: an object-literal key (`getJSON: function …`), a
  class method, a go method — names with no identifier node, which the index never recorded, so `mentions` answered a
  `name-not-indexed` frontier (or omitted the defining file) for a name printed on its defining line. jquery/src:
  definitions in no file's entry 108 -> 44 of 392; hugo 876 -> 337. What remains is the index's documented rule
  (1-2 characters, the language's stdlib vocabulary), and the frontier now names WHICH rule (CART-1008).
- Cache VERSION 306: every cached graph re-extracts once.

## 2026-11-16 — profiles on demand: a version cartograph does not ship (Factorio 2.1)

- `lua-factorio-<v>` is DERIVED wherever `lua-factorio-api-<v>` loads, shipped or in the on-demand directory
  (`stdpath('data')/cartograph/profile`, `CARTOGRAPH_PROFILE_ONDEMAND`). It is fenced to versions whose global
  objects and functions match the hand environment, and is never an extraction environment. `lua-factorio-20` now
  exists too (CART-1938).
- The api class tables are found the same way (`classmatch.artifacts()`); it was a fixed three-name list.
  `portability_targets` lists on-demand and derived profiles.
- A move to a version not distilled answers `unavailable` with `absence_why.evidence.offers`: the apifetch and
  local factoriodistill commands. Nothing is fetched by a verb.
- `tools/apifetch.lua` writes into the on-demand directory, not the checkout's `spec/profile/` (CART-1950), and lists
  both. `factoriodistill.lua` / `prototypedistill.lua` take an output directory as arg[4].
- Hover signatures of the Factorio api are in CALL order: the documents list parameters alphabetically, so
  `script.on_event` read `(event, filters?, handler)` (CART-2104; 32 sigs per 2.0 artifact, 45 in 1.1).

## 2026-11-16 — `portability_sites`: signature changes are port sites (agent surface, additive)

- New site verdict `signature-changed`: a kept method whose parameters changed between the two versions' api
  artifacts, at a site whose argument count `breaks` (fits the old parameters, not the new) or is `shifted` (an inserted parameter moved
  a written one). A fit that is `unknown` (a table argument, an unknowable count) stays `kept`. Rows carry `signature`
  `{ from, to, added, removed }`, `arity` and `arity_why`; `subject.signatures` counts them. A site that still fits
  stays `kept`, and a compatible change (only optional parameters / keys added) is no finding (CART-1934).
- The Factorio api artifacts (`lua-factorio-api`, `-20`, `-11`) carry a new `params` field: every class method's
  parameters in call order. Re-distilled from their recorded sources; every existing field is unchanged.

## 2026-11-16 — `portability_sites` decides methods on objects by name (agent surface, additive)

- A site whose name no profile adjudicates (`player.teleport`: a method on an object) is decided by its METHOD NAME
  against every class of both versions' class tables. `lost` / `member-removed` when no target class declares it,
  `kept` / `member-supplied` when every class that had it still does, `not-adjudicable` / `member-moved` when it left
  some. New row fields: `confidence` (`profile` | `member-name`), `member`, `classes`. New subject fields: `refined`,
  `class_tables` (CART-1939). No protocol bump: fields only.

## 2026-11-16 — agent protocol 5: the `portability_sites` verb (agent surface, additive)

- New verb `portability_sites { from, to, file?, verdict?, limit? }`: the port worklist BY SITE. Every external call
  site (file, 1-based `line`, 1-based character `col`, `fn`, `callee`, `full`) with the move's verdict for its name:
  `lost`, `moved` (with `to` and `basis`: a root rename or member move), `kept`, `gained`, `not-adjudicable` (with
  `reason`, e.g. `receiver-class-present`). `subject.names` / `subject.by_site` count the verdicts per name and per
  site. The verdict is the NAME's; a changed signature or behaviour is not measured, and a note says so (CART-1951).
- Same gates as the move verbs: `same-profile`, `profiles-not-comparable`, `unavailable` for a profile that does
  not ship; `needs_calls`.
- Detect it: `graph.protocol = 5`, `serverInfo.version` `0.5`.

## 2026-11-16 — every answer names the commit its graph describes (agent surface, additive)

- `graph.revision` on every envelope: `{ vcs, commit, committed_at, branch, dirty, recorded_at }`, the root's git
  checkout when the graph arrived (`branch` null when detached, `dirty` = tracked files already edited). Null outside
  git, and for a loaded dump that carries none (CART-1884).
- `graph.drift` on every envelope: `{ head, moved, ref, behind, changed, stale, examples }`, read at answer time
  (memoized 5 s). `changed` = files under the root git says differ from the recorded commit (commits since and
  uncommitted edits), `stale` = those that differ from what the graph READ. A detached linked worktree is measured
  against the branch its main worktree has checked out.
- New note `graph-behind` when `stale > 0`, or when a detached checkout is behind that branch. A moved HEAD alone makes
  none: an edit the graph already re-read, then committed, is content the graph has. `graph_info` gains a
  `stale-files` note `{ checked, stale, examples }` over every file the graph read.
- No protocol bump: fields and notes are additive, as with `txn_undo`'s `journal` (CART-1917).

## 2026-11-15 — agent protocol 4: the `sites` verb (agent surface, additive)

- New verb `sites { name, file?, kind?, limit? }`: every SITE where a name is called or referenced, one row per occurrence
  with `file`, 1-based `line` and 1-based character `col` — of an EXTERNAL name too (an engine API with no definition in
  the graph, which `node_find` cannot find and `mentions` answers only per file). A call row carries `status`
  (resolved / refused / external / unresolved), `target`, `why`, the enclosing `fn` and the `qualified` callee
  (`player.set_quick_bar_slot`). Absent when nothing calls or references the name (CART-1933).
- Detect it: `graph.protocol = 4`, `serverInfo.version` `0.4`. Columns are unchanged.

## 2026-11-15 — agent protocol 3: the `selection` verb (agent surface, additive)

- New verb `selection`: the list pane's CURRENT ITEM as the source shares it — an item (`node`, 1-based `line`,
  1-based character `col`) or a non-item row's `kind` (file, statement, group, header, blank, …). It answers
  `shared = false` ("not shared") unless the editor opted in (`symbols.share_selection`) and the row is not
  local-only; the live altitude's runtime values are always local-only. A headless host has no pane: `absent`.
- Detect it: `graph.protocol = 3`, `serverInfo.version` `0.3`. Columns are unchanged from protocol 2 (CART-2101).
- In-process (not the wire): `symbols.selection`, `symbols.subscribe { follow = 'item' | 'selection' | 'cursor', meta, fn }`.
  The list pane's buffer emitted a synthetic CursorMoved for a move made from another window (CART-2097); that
  compat emission is REMOVED (CART-2103, once the 2D-plane research had moved onto `symbols.subscribe`). An in-process
  listener that wants every move — forwarded ones included — follows `symbols.subscribe`; a buffer CursorMoved listener
  now sees only the moves nvim itself delivers.

## 2026-11-15 — `txn_undo` takes the journal id it should undo (agent surface, additive)

- `txn_undo { journal = <id> }` undoes THAT entry: the `subject.journal` txn_apply returned. While a newer entry
  stands it refuses `not-latest` and names the newer entries, so a client never rolls back another client's work
  on the same root. A bad id refuses `unknown-entry`, an entry already rolled back refuses `not-applied` (CART-1917).
- A bare `txn_undo` still works as before (the newest applied entry, whoever applied it) and now adds a
  `not-this-host` note when that entry was not applied by this host.

## 2026-11-15 — LSP position encoding is negotiated (lspserve / the LSP server)

- The LSP server now picks `positionEncoding` from what the client offers: `utf-8` when listed, else the LSP default
  `utf-16`. It used to declare `utf-8` whatever the client offered, so a stdio client without utf-8 read byte columns
  as UTF-16 ones. nvim's own client offers utf-8 and sees no change (CART-2092).
- A position that addresses no character in its line answers `null`; a range that will not convert is left out.

## 2026-11-15 — agent protocol 2: columns are CHARACTERS (breaking for agent clients)

- The MCP agent surface (`tools/mcpserve.lua`) now speaks 1-based **character** columns. Before, a column
  was a 1-based **byte** column, so an agent counting characters misread every column on a non-ASCII line.
  Affected: the `why` verb's `col` argument, and the `col` on its rows (CART-2086, the user's decision).
- Detect it: every answer's `graph` carries `protocol = 2` and
  `positions = { line = 1, col = 1, unit = 'char' }`, and `serverInfo.version` is `0.2`. A client that
  reads or sends columns must check `graph.positions.unit` and refuse a protocol it does not speak.
- A column past the end of its line is a usage error, never clamped.
- Graphs now declare their position base (`pos_base`, 0-based line, 0-based byte column). A graph that
  declares none, from a dump or an MCP server, is stamped once with a warning naming its origin.
