-- FLOWDUMP (CART-1710): flowtype's program in the language-neutral core IR, with its solution — the input of the
-- flowpath Lean checker (~/work/flowpath/lean: FLOW C.1 reads it, C.2 checks the solution CLOSED against the program,
-- C.4 checks the answers against the solution). Decision 1 of the flowpath plan: check flowtype's OUTPUTS, not its
-- algorithm; decision 3: cartograph translates, unverified — translation completeness is the conformance suite's job
-- (T4), not the checker's.
--
-- HOW: `flowtype.solve(store, { dump = true })` (or `dump = '<path>'`) rebinds flowtype's primitives to recorders for
-- the WALK only: a primitive called by the walker is an instruction (addobj -> new, edge -> copy, field -> load,
-- storec -> store, callc -> call, metacall -> op); what a primitive does inside itself, and everything the solver
-- derives, is not. Builtins with a core opcode are translated explicitly (pcall, setmetatable, the coroutine
-- library, error / assert); builtins without one are GAPS. The solve runs without
-- per-site instances and without contexts (`ctx = false`): their ports are in no function's body, and the context
-- layer is FLOW C.3. The answers in the dump are that run's.
--
-- FORMAT 1 (CORE.md §5, with these decisions — revisable with the reader):
--   { format = 1, lang = 'lua', ver = 51 (the profile's lua_version: 52 for Factorio's 5.2), runtime = <the profile's
--     lua_runtime: "LuaJIT 2.1.<t>" for nvim, "Lua 5.2" for Factorio; absent when the profile states none, CART-1971>,
--     cartograph = <sha|nil>,
--     cartograph_via = 'git' | 'env' | 'file' | nil, corpus = { root, sha }, mode = 'closed', instances = false,
--   (cartograph: the PRODUCER's commit — the repo flowtype.lua is in, or, from a .git-less snapshot, CARTOGRAPH_COMMIT /
--   <root>/.cartograph-commit / lua/cartograph/COMMIT as git archive fills it (M.producer, CART-1997); cartograph_via says
--   which; corpus.sha: the analysed tree's own commit, null when its root is not a repository's top level)
--     names = { fields = [...], functions = [...] },
--     sites = [ { id, kind, label, fn } ... ],
--     functions = [ { id, params = [var...], self = var, body = [ins...], tags = [ [index, tag] ... ],
--       upvalues = [var...], declares = [var...], vararg = var?, spread = [ [index, position] ... ]?,
--       rest = [ [index, position] ... ]?, argtable = true? } ... ],
--     program_vars = [var...],
--       (DECLARES, CART-1987 / flowpath FLOW-0148: the variables the function DECLARES — one cell per ACTIVATION of it,
--       whoever captures them. Its params, self and vararg; every local it declares (G7.LOCALS: `local n` with no
--       initializer too, which names n nowhere in the body — `inc`'s n is declared by the CHUNK), loop variables; and its
--       TEMPORARIES: the ports the walk created while walking this function (G7.PFN) and the dump's own per-function
--       variables. Never a PROGRAM-WIDE one: a named port (a module's result `mod:<file>`, a global's cached read, the
--       holders, init's ports), a field cell, a port no function's walk created — those are `program_vars`, one cell for
--       the whole run. Always present, sorted. THE PARTITION: every variable the dump names is in exactly one function's
--       `declares` or in `program_vars`; a variable another function names is in that function's `upvalues`. OWNERSHIP
--       is now read off the dump directly: F's own = F.declares)
--       (UPVALUES, CART-1958: the variables the function CAPTURES from enclosing functions — an outer local it reads or
--       writes, also through a function nested inside it (each function between the local's and the reader captures
--       it), the walk's own scope lookup (fp.ups; what debug.setupvalue writes, CART-1803). Always present, `[]` when
--       none: a file chunk, `init`, a synthetic function (a hooksecurefunc wrapper) capture nothing. A captured local is
--       ONE variable for every function that names it — one cell per activation of the function that declares it, not
--       of the reader. OWNERSHIP: a variable is F's own (fresh per activation) iff it occurs in F — params, self,
--       vararg, body — in NO other function (init included), and is not in F.upvalues. ⚠ "occurs in F and is not an
--       upvalue" is NOT enough: the solve shares variables PROGRAM-WIDE that several functions name without capturing
--       them — a module's result (`mod:<file>`), the globals / library / type holders, the unknown-code channel, a
--       cached global read — one cell, never per activation. Measured on the self tree (lua/, closed): 9,611 functions,
--       20,025 upvalue entries, 23,666 such shared non-captured variables)
--       (VARARGS, CART-1924: `vararg` names the slot — still params' last; `spread` each call / pcall / ret whose last
--       operand spreads from that 1-based position into every parameter / result from there and the callee's vararg,
--       tagged `vararg:spread`; `argtable` under ver 51 a vararg function that never names `...` — PUC 5.1's `arg`
--       table, whose reads are the gap `vararg-arg`. CART-1948: a resume's arguments and a yield's values spread too
--       (a last `...` or call); `rest` each call / pcall / resume / yield whose values are all forwarded (`v(f())`,
--       `return f()`, `v(pcall(f))`, a yield's / resume's last call, a table constructor's last field `{ a, f() }` —
--       every result stored raw into the array cell `#`, CART-2004; CART-1996 for pcall / resume / yield) — its result
--       variable at that 1-based position collects EVERY value from there on, tagged
--       `vararg:rest`, and the consumer's operand spreads from it; a file chunk's own `...` with no declared loader is
--       the chunk's `vararg`, tainted in the solution — what require / the script passes)
--     solution = { v, top, h, hdyn, htop, htaint, err = { fn, cerr }, weak, rin, rout, rin_top?, rout_top?, cerr_top?,
--                  ctx = nil, live = nil,
--                  taint = { ports, seeds, from } },
--       (err.fn [fn, sites]: what each function raises; INIT's — it has no port of its own — is what the functions its
--       unknown-code call (contracts.ext_channel) holds raise, or init in err.top when one of theirs is saturated,
--       CART-2019)
--       from (CART-1824): every first-cause link, [node, parent | null, reason | null], sorted by node — a node is a var,
--       ["h", site, field] / ["d", site] / ["k", site] a cell, ["err", fn] / ["ret", fn, i] a function port, ["p", port,
--       { kind, loc }] an internal port (its walk statement); a { trigger, rule } link names the rule and the port that
--       set it off (escmore's fields / parameters); deterministic (the drain pops the lowest port),
--     gn_exclude = [field id ...]? — the names the tree's own literal-keyed dynamic _G steps reach (LibStub's
--       `_G[LIBSTUB_MAJOR] = LibStub`): out of contract GN's named set, their named reads saturated (CART-1820),
--     (INLINED MODELS, CART-1794 / 2006 / 2007: a builtin's model with an IR template writes its instructions into the
--       CALLING function's body — reached by value; BY NAME too for assert, table.foreach / foreachi, string.gsub,
--       table.move, the debug mutators (flowtype's G7.NAMEDRUN); a STRING METHOD `s:gsub(…)` once its receiver holds
--       a string; and a protected PCALL's model under `pcall(pcall, f)` (only pcall: another model's call is
--       unprotected there). A builtin with no model, called by name, LOADS each argument by the reserved field name
--       `(a key it lacks)` — a key no table holds, so the load's raw miss runs only the argument's __index chain, as
--       Lua's builtins index their table arguments; gsub loads a table replacement the same way, CART-2007)
--     natives = [[site, name] ...] — CART-1716 (flowpath FLOW-0083, CORE.md D34): each host builtin's site in the initial
--       globals and its name (the site label after `native:` — pcall, setmetatable, coroutine.create, table.insert …).
--       Every call expression has a `.call` (but a load / loadstring of a LITERAL: the chunk is in the dump, no call
--       says where it was compiled): a builtin the translation SPELLS (pcall, setmeta, getmeta, cocreate, resume, load,
--       yield, loadRaw, storeRaw, keys …) also records its call as written — tag `native:twin`, its result variables, the
--       callee expression's value, the arguments in Lua order — so a checker reading builtins by identity steps it as the
--       builtin its callee holds. A twin binds nothing in the solve; flowlabels skips it. At a STATED Lua 5.2+ the twin
--       of a generic for's `pairs(t)` / `ipairs(t)` (`ipairs` 5.2 / 5.3) also carries the tag `lowered:lua52-iter`: the
--       body already runs the handler as 5.2 does — `getmeta m t` (raw), `load h m __pairs|__ipairs`, `call [f, s, c] h
--       [t]`, the loop's call f(s, c) — beside the raw (next, t, nil) arm (CART-2064, flowpath FLOW-0106 / D61)
--     require_raises = [[fn, chunk fn, line, col] ...] — CART-1998: a require of a tree module in fn: what the module's
--       chunk raises reaches fn's error port (the solve's route — require is a copy of the module's result, no call)
--     positions = { files = [file ...], at = [[fn, index, file, line, col] ...] } — CART-1994 (flowpath FLOW-0074): the
--       SOURCE POSITION of every dumped instruction that may run code (load / loadDyn / store / storeDyn / copyKeyed /
--       call / pcall / op / resume): index 0-based in fn's body, file an index into `files` (a literal load's chunk is
--       its `load:<file>:<line>:<col>` label, its lines the loaded text's), line 1-based, col 0-based (cartograph.pos
--       FLOW_DUMP; a flow row is FLOW_ROW, 1-based on both: convert with pos.to, CART-2095) — an expression's
--       start; a store's, its statement's; an operator's handlers share the expression. init's synthetic instructions
--       and what the solve emits after the walk have none
--     gaps = [ { fn, kind, vars, at } ... ], answers = [ { call = [file, line, col], kind, targets, partial, contracts,
--       ins = [fn, index] | null — the CALL instruction the answer is about: index is 0-based in that function's dumped
--       body; null when the walk emitted none (CART-1725, flowpath C.4); a partial one's ptport (the tainted node it read)
--       and pesc / pescvia / pescport (an escaped receiver lacking the member, its carriers, its escape's port), CART-1824
--       } ... ] }
-- * FIELD IDS are the Lua instance's where it names them: 100 the metatable slot (flowtype's hidden `\1mt`), 101
--   `__index`, 102 `__newindex`, 103 `__call`, 105 `__gc`, 106 `__mode`; 104 and 107..109 are never emitted (evStoreLook
--   and the ghosts). Every other field name is interned at 0..99, then 110 on; names.fields[id + 1] is its name (JSON
--   null where unused). An operator's `k` is its metatable key's field id (`__add` ...).
-- * `[]` (a store under an unknown key) is not a field: `hdyn` [site, [sites]] means A.h site f b for EVERY f (the core's
--   storeDyn). A named load reads it (Lua: `t[k] = v` may write `t.name`).
-- * RAW accesses (FLOW-0090, the core's D16): `storeRaw` [x, f, y] is a table constructor's named field (no
--   __newindex); `loadRaw` [x, y, k | null] reads any field of the object ITSELF, with no __index and no prototype:
--   pairs' value (k null) and rawget(t, k) with a variable key (CART-1758). `storeRawDyn` [x, k | null, y] is a raw
--   store under a computed key: rawset(t, k, v) and a constructor's `[e] = v` (CART-1771).
-- * SITES are flowtype's objects: `table` (a constructor's `tbl:`, newproxy's `proxymt:`, and a LIBRARY table —
--   contracts.library_sites, CART-2058: each surely a table, D52), `function` (fn = its function id: P.fnOf), `type` (a value the environment
--   profile types — a host value; `type:string` is the strings), `ext` (code outside the tree: EXT), `globals` (_G),
--   A `type` or `ext` site is a HOST value. A `type` site carries `host` = its KIND, from the environment profile
--   (CART-1761): `prim` (a store raises: string, number, a function type), `members` (its declared members only:
--   userdata such as TSNode; by default every non-primitive host type), `open` (an ordinary object, as the profile
--   declares: a WoW frame). A prim / members site, and
--   `ext`, has no fields in `h` (contract:host): a store to it is not followed, a load from it is its declared type
--   (the answers' `typed` / `string`), not a heap read. An open site's fields are in `h` as a table's are.
--   `thread`, `proxy`, `other`. label: flowtype's own name for it.
-- * VARIABLES are flowtype's ports; `self` (the closure object itself) is synthesized per function, holding every site
--   of that function. `v` is grouped: [var, [sites...]]; a var in `top` SATURATED (past CAP): any site — the taint
--   carries what it lost. Only variables the IR names are listed. `htop` [site, field] a field past CAP; `htaint`
--   [site, field | null] a field the taint reached (null: `[]`) — closedness is required except at tainted ports.
--   `taint.escaped` [sites] the ESCAPED objects (a saturated port's, a lost store's value, unknown code's), closed over
--   fields, prototypes, and an escaped function's returns and what it raises (the E-certificate's function closure,
--   CART-1753/1826), and
--   `taint.escaped_root` [site, class] and `taint.outside` [port]: which escaped objects outside code can reach and
--   which the solve only lost past CAP, and which tainted ports trace back to an outside seed (CART-1782).
--   `taint.fields_hit` [field | null]: a store of that field through a tainted base reached it on every escaped object —
--   each cell (escaped site, hit field) is TAINTED, whether or not it has a port (CART-1744).
--   `taint.outside_written` [sites]: OPEN mode, under C1 — what outside code holds (reached from the exports, or
--   escaped later in the taint) and writes: its DATA fields (a name whose value is no function and that no prototype
--   supplies a method for) are tainted, what a DYNAMIC load reads of it is open and its key set is ⊤; its `[]` cell is
--   NOT hit — a named load of a function member reads it (C1: the outside does not replace those). Closed mode hits
--   `[]` instead (`fields_hit`), CART-1783.
-- * `contracts.host_models` [key, [function ids]]: the HOST MODELS a call ran (CART-1785) — a host function described
--   by a Lua body (spec/hostmodel/<runtime>.lua, opts.hostmodels), walked as code: its functions are in `functions`
--   like the tree's. A SUPPLIED premise: the clause `host-model` is stated when one ran.
--   `hkeys` [site, [sites]]: flowtype's KEY SET of a table (what `pairs` yields as keys) — no core field; a load of it
--   is a gap (`table-keys`).
-- * A builtin the walk recognises by name is also recognised through a LOCAL ALIAS declared from the global — or from a
--   member of a global table, `local yield = coroutine.yield` — and never assigned in its file (`local hooksecurefunc =
--   hooksecurefunc`, AceHook-3.0); an alias the file assigns (or whose table it assigns) is the gap
--   `builtin-alias-reassigned` (its var: the local) instead of the translation. Every spelling-recognised builtin:
--   hooksecurefunc (CART-1991), load / loadstring / loadfile / dofile, require (a module the walk can name), getfenv /
--   setfenv, newproxy, coroutine.*, debug.sethook, and error's unconditional raise ending its block (CART-1993).
-- * Errors are PER FUNCTION (Core/Errors.lean, FLOW C.E): err.fn [fn, [sites]] is `E.port fn` (err.top: a port past
--   CAP — any site; err.taint: a port the taint reached); a file chunk's port is
--   module-level code's (one, shared by every chunk); err.cerr the coroutine channel. `error(y)` is emitted where code
--   raises; a call's port-to-port flow is the call's own constraint (EEntry), never a copy.
-- * TAGS name an instruction's known divergence from the core, so a checker failure there is named, not noise:
--   `contract:strict-global` (a NAMED global read does not see a dynamic-key `_G[k] = v` — flowtype's header, CART-1707;
--   with computed-global one hypothesis GN, and a numeric key `#` is no name, CART-1799),
--   `divergence:coroutine` (flowtype binds a resume's arguments to that coroutine's function only; the core's `rin` is
--   one channel), `contract:host-handlers` (a call the HOST makes to a handler a declared registrar was handed —
--   spec/ecosystem `handlers`, WoW's frame:SetScript / HookScript: emitted at the registration, the receiver first and
--   one tainted spread port after it; a plain call to the core, the tag names the premise, CART-1955; and the host's
--   call of a hooksecurefunc WRAPPER where the ecosystem's hook form declares host_calls, at the hooksecurefunc, CART-1990),
--   `debug:setlocal@<v>` / `debug:getlocal@<v>` / `debug:setupvalue@<v>` / `debug:getupvalue@<v>` /
--   `debug:upvaluejoin@<v>` (a COPY translating that debug call — by name or through an alias, recorded by its model —
--   into the frame locals' / upvalues' variables, CART-1956 / 1813: cross-function, not a closure's upvalue write; v the
--   call's first result variable, which its `call` instruction names — one call's copies share it, CART-2018),
--   `host:sethook[:<mask>]` (the VM's call of a debug.sethook hook, at the sethook, the event name a string — CART-1949;
--   by IDENTITY since CART-2013: a call the text rule does not recognise — `local d = debug; d.sethook(h, m)` — runs
--   the native's model, which calls both hook candidates, tagged without the mask; the call's operands are the event
--   and the line, a number, CART-2019. What a hook raises, the solve lets every function and pcall raise — it fires
--   wherever code runs — so those error sets are a superset of the IR's: flowpath refuses sethook),
--   `gap:host-pcall` (a pcall / xpcall whose callee names a host builtin other than error / assert — require, table.sort,
--   string.gsub …: what it runs may raise any value, so outside-raises-strings is not claimed there; the solve routes it
--   into the pcall's error, CART-1995. `pcall(error, x)` / `pcall(assert, c, x)` protect a SYNTHETIC function instead —
--   `ts:error:<site>` (`error p1`) / `ts:assert:<site>` (`error p2`, a string error, its arguments returned) — so the
--   caught value flows by core steps). (Since CART-1689 / 1715 a call's callee is the callee expression's flow, never the name join's
--   claim: no call is synthesized.)
-- * GAPS: constructs with no core opcode, or modelled outside the IR — getfenv / setfenv, hooksecurefunc,
--   getmetatable, newproxy, a hidden field's load / store, a keyed copy, unknown code (load ... : the `ext` sites and
--   the EXTCALL call in `init`). rawget / rawset are raw accesses (FLOW-0090, CART-1771); coroutine.wrap is a
--   `cocreate` and a synthetic function `resume …; error r1`, and xpcall's handler a call after the pcall (CART-1772). `weak`: every site a store that MAY set __mode reaches — a named __mode store,
--   or any dynamic-key store (k may be "__mode"), or a saturated or TAINTED such field (CART-1723, CART-1756); weak
--   semantics (what the collector may drop) are not modelled beyond naming them. `rin_top` / `rout_top` / `cerr_top`
--   (present as 1, else absent): that coroutine channel is saturated or tainted, so it holds any escaped value
--   (CART-1757). `package-loaded`: a load of package.loaded beyond its listed entries (_G, the libraries) — a module,
--   a computed key, pairs over it — reads what the solve does not model there (CART-1797).
--   `debug-upvalue`: a debug.setupvalue / getupvalue / upvaluejoin call by name whose function argument is past CAP —
--   otherwise the dump translates it into copies between its value and every upvalue of the functions the solution
--   lists (CART-1803, CART-1813).
--   (CART-1957: a number / boolean target is no gap — `type_metatables` = [[type, type site, holder site]] names the type's
--   metatable index, and the type site's META cell holds the metatable, CART-2017. A FUNCTION target — a closure, a C
--   function, a host-typed one — is no gap either since CART-2021: Lua gives functions ONE metatable, the type's, so
--   the call's IR adds `new F T; setmeta F mt` (tag `debug:typemeta`), T the type site type:function, whose META
--   cell holds mt, and `type_metatables` has a row ["function", type site, holder]: every function site — closures and
--   natives (`natives`), created before or after the call — indexes through it. Each function site's own META cell
--   holds mt too (what the solve links, what a chain read per site finds); the clause function-no-metatable is withheld)
--   `debug-typemeta`: a debug.setmetatable call — by name or through an alias, recorded by its model, CART-2017 —
--   whose target holds nothing (nil: no object), is unknown code's value, or is past CAP (CART-1957).
--   `debug-getinfo`: a debug.getinfo call whose result's `func` may be ANY function — a level other than a literal 1,
--   or an argument that may be a level (a number, past CAP, unknown code's) — no IR op says "the function n frames up".
--   The result is a fresh table (`getinfo:<site>`); a literal level 1 stores the calling function's `self`, a function
--   argument itself, both in the IR (CART-2016).
--   debug.setlocal / getlocal by name are COPIES into (out of) the locals of the frame their level names — a literal 1:
--   the calling function's; else every function's — as the solve flows them (CART-1804; the gap `debug-local` until
--   CART-1956).
-- * `labels` (CART-1801): which contract clauses each value's derivation rests on — flowlabels.lua, a fixpoint over this
--   IR and solution (flowpath's probes/slice read forwards; seeds: its contracts_of table, plus globals-never-escape on a
--   named _G cell and libraries-never-escape on a library load). `clauses` names the bits; `v` [var, mask], `h` [site,
--   field, mask], `d` / `k` / `w` [site, mask] (a site's dynamic, key and every-field cells), `err` / `ret` [fn, mask],
--   `rin` / `rout`, `region`: what the ESCAPED region rests on — an escaped site's cells read as C1 / C3 only, not
--   expanded — and `global`: the stated clauses whose violations no instruction carries and no reach bounds
--   (hidden-fields, function-no-metatable, loaded-code, fixed-env). globals-never-escape's world side and an unresolved
--   callee's unknown-receiver are seeded on what they reach instead (CART-1807: the heap reachable from _G's metatable
--   handlers / from the call's arguments — every cell written, every function's parameters; the call's results). A
--   destination's mask ⊇ its sources' ∪ its instruction's seeds. `answers[].contracts`: flowtype's own (open mode's
--   C1-C3) ∪ the answer's call: its callee variable's labels and the call's seeds, ∪ `region` when that reaches C1 / C3,
--   ∪ `global` (CART-1805). `reflection` (CART-1816): the label `reflection:package.loaded` is seeded at every computed-
--   key / pairs / keys read whose base may hold package.loaded (contracts.package_loaded_sites); `seeds` [[fn, index]],
--   `functions` [fn] (the reflecting ones), `boundary` [[var, its fn, first fn, first index]]: each labelled variable of
--   another function and the instruction that first carried the label into it. CARTOGRAPH_FLOWLABELS=0 skips it.
-- * `contracts.library_sites` [site]: the library tables the clause `libraries-never-escape` keeps out of the escape
--   closure, as the globals sites are — each library, the string library, package, package.loaded (CART-1797).
local M = {}
M.labels = os.getenv('CARTOGRAPH_FLOWLABELS') ~= '0' -- (CART-1801: contract labels in the dump; CARTOGRAPH_FLOWLABELS=0 skips the pass)

-- (the assumptions a whole answer rests on that the core does not state — flowtype's header, THE CONTRACT; a checker
-- exempts a constraint only by one of these names)
M.CONTRACTS = {
    ['C1'] = 'open mode: outside code does not replace FUNCTION members of what it can reach from the exports (it may write their data fields — modelled, O2)',
    ['C3'] = 'open mode: outside code does not set metatables on what it can reach, nor write their handlers',
    ['C2'] = 'open mode: outside code does not patch the string library or the host API methods',
    ['outside-raises-strings'] = 'a function outside the tree raises strings (pcall second values)',
    ['host'] = 'a host site of kind prim or members (sites[i].host, from the environment profile) has no fields: a store to it is not followed, a load from it is its declared type (a named field of a declared class: the profile\'s class_fields, believed for primitive types only, CART-1827); an open host site is an ordinary object. A builtin\'s declared result is such a site only when it cannot be what the call was handed: a declared `any` / `unknown` result of a call passing arguments is TAINTED instead, a generic `T` of a `T[]` / `table<K, T>` argument is that argument\'s elements, and select / unpack / table.remove are modelled (CART-1790)',
    ['strict-global'] = 'GN, one run hypothesis with computed-global: a DYNAMIC step on _G — a key computed at run time: `_G[k]`, `rawget(_G, k)`, `rawset(_G, k, v)`, next / pairs over _G — never reaches a NAMED global: a string key the tree uses on _G as a constant (`x`, `_G.x`, `_G["x"]`, `rawget(_G, "x")`, lowered to static fields) or a global the environment defines by name. A numeric key is no name. So a named global read does not see a dynamic-key write (tag contract:strict-global; a `#` load is untagged, CART-1799)',
    ['globals-per-program'] = 'each program of the tree has its own globals table: other programs do not read this program\'s globals (stated only when the tree holds several programs; false for WoW addons and Neovim plugins, which share _G)',
    ['fixed-env'] = 'no setfenv / debug.setfenv in the tree targets a tree function (by the solution: each one\'s function argument holds only loaded code or nothing — CART-1813), and outside code does not set a tree function\'s environment: every tree function\'s environment is the globals table (stated only when that holds)',
    ['env-slot'] = 'Lua 5.1 / LuaJIT environments through the closure slot ENVK (flowpath D19, CART-1775; stated when a setfenv may target a tree closure): every file chunk runs as a closure init makes, whose slot holds the globals table; a closure takes its creator\'s environment when it is made; a global read or write goes through the running function\'s slot; setfenv(f, t) / setfenv(1, t) store the slot, getfenv(f) / getfenv(1) read it. Outside code does not set a tree function\'s environment. A setfenv / getfenv at another level, a tail-called one, or one whose function argument may hold anything but a tree closure carries its gap',
    ['thread-env'] = 'getfenv(0) is the globals table: no setfenv in the tree sets the thread\'s environment — none at a literal level 0, and none whose first argument may hold anything but a function (by the solution: a number, unknown code, a value past CAP) — and outside code does not set it (CART-1838, experiment no-getfenv0 withholds it; stated only when a getfenv(0) site exists and fixed-env is not stated)',
    ['computed-global'] = 'GN (stated under strict-global): a dynamic read on _G — `_G[k]` with k unknown, rawget(_G, k), next / pairs over _G — sees dynamic-key writes and EXT, not the named globals',
    ['globals-never-escape'] = 'GE, a run hypothesis (flowpath FLOW-0057): _G may escape, but its named globals and its metatable slot are touched only by an ENVIRONMENT access — a static access whose base points to exactly {_G} — never through another value, an __index chain or outside code (outside code may consult its metamethods implicitly; the metatable and its handlers then escape). So the globals site is kept out of the escape closure and a write through a cap-cut value that may be _G is not followed. Known violations: require("_G").x (an external site, the host contract), debug.setmetatable(_G, …); package.loaded._G.x is an environment access since CART-1797',
    ['libraries-never-escape'] = 'the library tables (contracts.library_sites: each library, the string library, package, package.loaded) never escape, as the globals site does not: a write through a cap-cut value that may be one is not followed (tag contract:libraries-never-escape, CART-1797)',
    ['unknown-receiver'] = 'a call on a member of an ext value runs no tree code and hands its arguments nowhere; a call whose callee the flow cannot resolve runs nothing',
    ['unknown-code'] = 'a call whose callee holds an ext site hands its arguments to the unknown-code channel (contracts.ext_channel), which calls the functions among them with ext',
    ['function-no-metatable'] = 'a function has no metatable of its own (setmetatable raises): a setmeta on a closure site writes nothing (the core\'s setmeta writes any reference)',
    ['host-model'] = 'a host function with a Lua model (contracts.host_models: [key, [function ids]]) behaves as its model\'s body — a SUPPLIED premise (CART-1785; stated only when a call used one)',
    ['loader-args'] = 'a file whose package\'s ecosystem declares its loader (spec/ecosystem chunk_args: WoW\'s addon name and private table) is run once, as a chunk called with exactly those values: init creates them, one private table per package shared by its files, and every other file\'s `...` is tainted (stated only when a file has a declared loader, CART-1822)',
    ['host-handlers'] = 'a function handed to a method its file\'s ecosystem declares a HANDLER registrar (spec/ecosystem `handlers`: WoW\'s frame:SetScript / frame:HookScript) is called by the host with the receiver, then unknown host values (one tainted spread port); the call is emitted at the registration, tagged contract:host-handlers, and raises into the registering function (stated only when such a call exists, CART-1955). Likewise a HOOKED function whose hook form the ecosystem declares host_calls (spec/ecosystem `hooks`: WoW\'s hooksecurefunc): the host calls the hook\'s wrapper with unknown host values — a member hook both with the table first and with all arguments unknown — emitted at the hooksecurefunc (CART-1990). Likewise LuaJIT\'s jit.attach(f, event): the VM calls f at its events with values it makes — one tainted spread port, no receiver — emitted at the jit.attach (CART-1972)',
    ['loaded-code'] = 'code loaded at run time from a source the tree does not hold — load / loadstring with a non-literal source, loadfile, dofile — does not read or write the tree\'s globals by name (stated only when the tree has such a call; a literal source is walked as tree code; the sound reading is experiment loaded-globals — CART-1796, the user\'s decision 2026-10-22)',
    ['env-marked'] = 'Lua 5.2+ (stated only at ver 52+): every function whose global accesses may go through another table than the globals one carries a gap — `lua52-env-bound` for each function of a file that binds `_ENV` (a local, parameter, loop variable or local function) or assigns it, and of a literal chunk `load` was handed an env; `lua52-load-env` for the function calling `load(chunk, name, mode, env)` — and fixed-env is withheld when any does. A free `_ENV` (no binding in scope) reads the globals table (CART-2061)',
    ['hidden-fields'] = 'a dynamic key never reads or writes the metatable slot (Lua; the core\'s loadDyn / storeDyn range over it)',
}

local RESERVED = { ['\1mt'] = 100, __index = 101, __newindex = 102, __call = 103, ['\1env'] = 104, __gc = 105, __mode = 106 } -- (104: a closure's environment slot ENVK, D19 / CART-1775)

function M.recorder()
    local R = { fns = {}, forder = {}, tags = {}, gaps = {}, objvar = {}, errp = {}, rerr = {} }
    -- (the current function's instruction list: a function's own id, a file chunk's `chunk:<file>`)
    function R.list(key)
        local l = R.fns[key]
        if not l then l = {}; R.fns[key] = l; R.forder[#R.forder + 1] = key end
        return l
    end
    -- (SOURCE POSITIONS, CART-1994: the walk keeps R.pl / R.pc / R.pf — the 1-based line, 0-based column and file of
    -- the expression (or statement) it is lowering — and an instruction that may RUN CODE records it: flat triples
    -- { recorder index, line * 2^20 + col, file } per function)
    R.pos = {}
    local CODEFUL = { load = true, store = true, call = true, pcall = true, op = true, copyKeyed = true, resume = true }
    -- (one more tag on the LAST instruction recorded for `key` — an instruction may carry several)
    function R.tag(key, tag)
        local l = R.list(key)
        local t = R.tags[key]; if not t then t = {}; R.tags[key] = t end; t[#t + 1] = { #l - 1, tag }
    end
    function R.ins(key, ins, tag)
        local l = R.list(key)
        l[#l + 1] = ins
        if tag then local t = R.tags[key]; if not t then t = {}; R.tags[key] = t end; t[#t + 1] = { #l - 1, tag } end
        if R.pl and CODEFUL[ins[1]] then
            local ps = R.pos[key]
            if not ps then ps = {}; R.pos[key] = ps end
            local n = #ps
            ps[n + 1], ps[n + 2], ps[n + 3] = #l - 1, R.pl * 1048576 + R.pc, R.pf
        end
    end
    function R.gap(key, kind, vars, at) R.gaps[#R.gaps + 1] = { fn = key, kind = kind, vars = vars or {}, at = at } end
    return R
end

--- the git HEAD of `dir`'s repository, or nil; `own`: only when dir IS that repository's top level (a snapshot without
--- .git inside another repo is not that repo's commit — CART-1721)
function M.head(dir, own)
    if type(dir) ~= 'string' or dir == '' then return nil end
    if own then
        local top = vim.fn.systemlist({ 'git', '-C', dir, 'rev-parse', '--show-toplevel' })[1]
        if vim.v.shell_error ~= 0 or vim.fn.resolve(vim.fn.fnamemodify(top, ':p')) ~= vim.fn.resolve(vim.fn.fnamemodify(dir, ':p')) then return nil end
    end
    local sha = vim.fn.systemlist({ 'git', '-C', dir, 'rev-parse', 'HEAD' })[1]
    return vim.v.shell_error == 0 and sha or nil
end

--- ★ THE PRODUCER'S COMMIT, ALSO FROM A SNAPSHOT (CART-1997). M.head(root, true) is the truth where cartograph's root is a
--- repository's top level; a snapshot without .git (flowpath runs `snap/cart-<sha>/` copies) had no commit at all — the
--- dump's `cartograph` was null, so a checker could not refuse a dump older than a marker commit. In order:
---   git    the root is its own repository's top level (CART-1724: never an ENCLOSING repository's HEAD)
---   env    CARTOGRAPH_COMMIT — the caller states it
---   file   <root>/.cartograph-commit — whoever makes the snapshot writes it (first line); or lua/cartograph/COMMIT,
---          which `git archive` fills by export-subst (.gitattributes) — a plain copy leaves `$Format:%H$`, refused
--- A value must be 7..40 hex digits. -> sha, via ('git' | 'env' | 'file') | nil
function M.producer(root)
    if type(root) ~= 'string' or root == '' then return nil end
    local sha = M.head(root, true)
    if sha then return sha, 'git' end
    local function hex(s)
        s = s and vim.trim(s)
        return s and #s >= 7 and #s <= 40 and s:match('^%x+$') and s:lower() or nil
    end
    local e = hex(os.getenv('CARTOGRAPH_COMMIT'))
    if e then return e, 'env' end
    for _, f in ipairs({ root .. '/.cartograph-commit', root .. '/lua/cartograph/COMMIT' }) do
        local fd = io.open(f)
        if fd then
            local l = fd:read('*l'); fd:close()
            local h = hex(l)
            if h then return h, 'file' end
        end
    end
    return nil
end

-- ── the writer: JSON by hand (the dump of a large tree is tens of MB; vim.json.encode of one table doubles it) ──
-- (a string is written as JSON text, which must be UTF-8: a byte string that is not — a Latin-1 "N\xfake" in a WoW
-- addon's table, CART-1735 — is read as LATIN-1, each byte >= 0x80 the code point U+00XX: lossless, and the Lean reader's
-- own fallback. ASCII and valid UTF-8 pass as they are)
local function utf8_ok(s)
    local i, n = 1, #s
    while i <= n do
        local c = s:byte(i)
        local len = c < 0x80 and 1 or (c >= 0xC2 and c <= 0xDF) and 2 or (c >= 0xE0 and c <= 0xEF) and 3 or (c >= 0xF0 and c <= 0xF4) and 4 or nil
        if not len then return false end
        for k = i + 1, i + len - 1 do
            local b = s:byte(k)
            if not b or b < 0x80 or b > 0xBF then return false end
        end
        i = i + len
    end
    return true
end
local function jstr(s)
    if type(s) == 'string' and s:find('[\128-\255]') and not utf8_ok(s) then
        s = s:gsub('[\128-\255]', function (ch)
            local b = ch:byte()
            return string.char(0xC0 + math.floor(b / 64), 0x80 + b % 64)
        end)
    end
    return vim.json.encode(s)
end
M._jstr = jstr
local function jarr(t)
    local o = {}
    for i, x in ipairs(t) do o[i] = type(x) == 'number' and tostring(x) or (type(x) == 'string' and jstr(x)) or (type(x) == 'table' and jarr(x)) or (type(x) == 'boolean' and tostring(x)) or 'null' end -- (a boolean: filterType's positive flag, CART-1920)
    return '[' .. table.concat(o, ',') .. ']'
end

--- X: the solve's internals (flowtype passes them): N, each, top, tainted, tfrom, obinfo, fnports, ofield, okeys, TNAME,
--- GOBJ, GPORT, EXT, GERR, GYIELD, GRESARG, FENVP, EXTCALL, XA, verdicts, calls, callrec, sha
function M.build(rec, X, sink)
    -- ★ FIXED ENVIRONMENTS, FROM THE SOLUTION (CART-1813): a setfenv whose function argument holds no TREE closure — only
    -- loaded code (a non-literal load's chunk: EXT) or nothing — sets no tree function's environment; it hands the
    -- environment to unknown code, which the solve models. Every such call keeps the claim fixed-env; a call that may
    -- target a tree closure, a saturated argument or a numeric level is a gap and withholds the claim. (It was the TEXT:
    -- cartograph's own nine setfenv(loadstring(...), env) sandboxes made the whole tree non-fixed)
    do
        local harmful = 0
        for _, sf in ipairs(X.SETFENVS or {}) do
            local bad = sf.level ~= nil
            if not bad and sf.port then
                if X.top and X.top[sf.port] then bad = true
                else
                    -- (handed a LEVEL: nothing held — CART-1840 — or a number, its type object since CART-1901)
                    local any = false
                    for o in X.each(sf.port) do
                        any = true
                        local tn = X.TNAME and X.TNAME[o]
                        if X.fnports[o] or tn == 'number' or tn == 'integer' then bad = true; break end
                    end
                    if not any then bad = true end
                end
            end
            -- (envk, CART-1775: a level-1 call the walk translated, or a function argument holding only TREE closures, is
            -- the IR's storeRaw of the slot — no gap)
            if bad and X.ENVK and sf.envk then
                if sf.level == '1' then bad = false
                elseif sf.port and not (X.top and X.top[sf.port]) then
                    local only, any = true, false
                    for o in X.each(sf.port) do any = true; if not X.fnports[o] then only = false; break end end
                    if any and only then bad = false end
                end
            end
            -- (and the plain solve WANTS the envk re-solve where such a call would be translated: 5.1 / LuaJIT, one program)
            if bad and not X.ENVK and not X.MULTI and (X.LUAVER or 51) < 52 then
                if sf.level == '1' then X.ENVKWANT = true
                elseif sf.port then for o in X.each(sf.port) do if X.fnports[o] then X.ENVKWANT = true; break end end end
            end
            if bad then
                harmful = harmful + 1
                -- (by VALUE the call has no walk position: init carries its gap. The getfenv gap had stood in for it,
                -- until getfenv(0) became the thread's environment, CART-1838)
                rec.gap(sf.fn or 'init', 'setfenv', sf.port and { sf.port } or {})
            end
        end
        -- (5.2+: a binding or assignment of _ENV, or a load handed an env, gives some function another environment than
        -- the globals table: those functions carry their gaps and the claim is withheld, CART-2061)
        X.FIXEDENV = harmful == 0 and (X.ENVMARKS or 0) == 0 and not X.ENVK
        -- (envk: getfenv(f) is `load x f ENVK` where f holds only tree closures; else its gap)
        for _, gf in ipairs(X.ENVK and X.GETFENVS or {}) do
            local only, any = not (X.top and X.top[gf.port]), false
            if only then for o in X.each(gf.port) do any = true; if not X.fnports[o] then only = false; break end end end
            if not (only and any) then rec.gap(gf.fn, 'getfenv', { gf.port }) end
        end
    end
    -- (THE THREAD'S ENVIRONMENT — CART-1838, off under experiment no-getfenv0: getfenv(0) was the globals table and what a setfenv at
    -- a literal level 0 set. That is exact while no setfenv may set level 0: none at a literal 0, and none whose first
    -- argument the solution says may hold a non-function — a value past CAP, an object other than a function or loaded
    -- code (fixed-env's reading of EXT), or NOTHING: a number is no object. Then the clause thread-env (under fixed-env
    -- it adds nothing); else every getfenv(0) site keeps its getfenv gap — fixed-env, which is about FUNCTIONS'
    -- environments, does not drop it)
    if #(X.G0SITES or {}) > 0 then
        local set = false
        for _, sf in ipairs(X.SETFENVS or {}) do
            if sf.level == '0' then set = true
            elseif sf.port then
                if X.top and X.top[sf.port] then set = true
                else
                    local fn = false
                    for o in X.each(sf.port) do if X.fnports[o] or o == X.EXT then fn = true else set = true; break end end
                    if not fn then set = true end -- (holding nothing: a number is no object)
                end
            end
            if set then break end
        end
        X.THREADENV = not set and not X.FIXEDENV
        if set then for _, fn in ipairs(X.G0SITES) do rec.gap(fn, 'getfenv', {}); rec.gaps[#rec.gaps].thread = true end end
    end
    -- ★ UPVALUE CALLS AS COPIES (CART-1813): the IR has no upvalue op, so a debug.setupvalue / getupvalue / upvaluejoin
    -- call by name was a gap — and a gap blocks the certificate. Once solved, the functions its first argument holds
    -- are known, and each one's upvalues are its captured outer locals (fp.ups): setupvalue is a copy of its value into
    -- every one of them, getupvalue a copy of every one into its second result, upvaluejoin copies both ways — the
    -- model's own edges, an over-approximation (any upvalue, not the indexed one). A first argument past CAP keeps the gap
    for _, u in ipairs(X.UPVCALLS or {}) do
        local function ups_of(p)
            if not p or (X.top and X.top[p]) then return nil end
            local l = {}
            for o in X.each(p) do local fp = X.fnports[o]; for up in pairs(fp and fp.ups or {}) do l[#l + 1] = up end end
            return l
        end
        local a, r = u.args, u.res
        local u1 = ups_of(a[1])
        -- (each copy TAGGED with its call, as the frame calls' are: `debug:<op>@<v>`, v the call's first result, CART-2018)
        local tag = 'debug:' .. u.op:gsub('^debug#', '') .. '@' .. tostring(r and r[1])
        if not u1 then rec.gap(u.fn, 'debug-upvalue', a)
        elseif u.op == 'debug#setupvalue' then
            if a[3] then for _, up in ipairs(u1) do rec.ins(u.fn, { 'copy', up, a[3] }, tag) end end
        elseif u.op == 'debug#getupvalue' then
            if r[2] then for _, up in ipairs(u1) do rec.ins(u.fn, { 'copy', r[2], up }, tag) end end
        elseif u.op == 'debug#upvaluejoin' then
            local u2 = ups_of(a[3])
            if not u2 then rec.gap(u.fn, 'debug-upvalue', a)
            else for _, x in ipairs(u1) do for _, y in ipairs(u2) do rec.ins(u.fn, { 'copy', x, y }, tag); rec.ins(u.fn, { 'copy', y, x }, tag) end end end
        end
    end
    -- ★ A TYPE'S METATABLE (CART-1957): debug.setmetatable(v, mt) on a value that is no table sets the metatable of its
    -- whole TYPE. On a string the solve applies it to the string library; a number / boolean is its type site's
    -- (`type_metatables`, CART-1957); a FUNCTION the function type's since CART-2021 — the call also writes the type
    -- site type:function (`setmeta` on X.FNTP, tag debug:typemeta) and `type_metatables` has its row. A GAP
    -- `debug-typemeta` at every such call whose target is past CAP, unknown code's value, or holds nothing (nil)
    for _, u in ipairs(X.TYPEMTCALLS or {}) do
        local t = u.args[1]
        local gap = not t or (X.top and X.top[t]) or false
        if t and X.top and X.top[t] then X.FNMAYBE = true end -- (past CAP: it may be a function)
        local fnt = false
        if not gap then
            local any = false
            for o in X.each(t) do
                any = true
                -- (unknown code's value — an exported parameter in open mode, seeded after the solve linked functions: the
                -- clause function-no-metatable is withheld for it too, CART-2017)
                if o == X.EXT or (X.XC and X.XC[o]) then gap = true; X.FNMAYBE = true; break end
                -- (a FUNCTION — a closure, a C function, a host-typed one: the function TYPE's metatable, stated since
                -- CART-2021; it was the gap)
                if X.fnports[o] or (X.NATIVE and X.NATIVE[o]) or (X.TNAME[o] and (X.TNAME[o] == 'function' or X.TNAME[o]:match('^%(?fun%('))) then fnt = true end
            end
            if not any then gap = true end
        end
        if gap then rec.gap(u.fn, 'debug-typemeta', u.args)
        elseif fnt and X.FNTP and u.args[2] then
            rec.ins(u.fn, { 'new', X.FNTP, X.FNTO }, 'debug:typemeta')
            rec.ins(u.fn, { 'setmeta', X.FNTP, u.args[2] }, 'debug:typemeta')
        end
    end
    -- (debug.getinfo whose `func` may be any function — a level other than a literal 1, or an argument that may be one:
    -- the IR cannot say "the function n frames up", CART-2016)
    for _, gi in ipairs(X.GETINFOS or {}) do if gi.gap and gi.fn then rec.gap(gi.fn, 'debug-getinfo', { gi.func }) end end
    -- ★ FRAME CALLS AS COPIES (CART-1956): debug.setlocal / getlocal by name write / read the locals of the frame their
    -- level names — the solve's frame_locals: a literal level 1 and no thread, the calling function's locals; else every
    -- function's. The value (3rd argument, 4th with a thread: both, as the solve) is copied into each, and each into
    -- getlocal's SECOND result (the first is the name). Sorted: frame_locals walks a table keyed by function id
    -- (TAGGED, CART-2018 / flowpath FLOW-0178: each copy carries `debug:setlocal@<v>` / `debug:getlocal@<v>`, v the
    -- call's first result variable — named in its `call` instruction — so a checker can tell these cross-function
    -- copies from a closure's real upvalue write, and drop or replace exactly one call's)
    for _, u in ipairs(X.LOCCALLS or {}) do
        local a, r = u.args, u.res
        if u.op == 'debug#setlocal' then
            local qs = X.FRAMELOCALS(r, 3)
            table.sort(qs)
            local tag = 'debug:setlocal@' .. tostring(r[1])
            for _, q in ipairs(qs) do
                if a[3] then rec.ins(u.fn, { 'copy', q, a[3] }, tag) end
                if a[4] then rec.ins(u.fn, { 'copy', q, a[4] }, tag) end
            end
        elseif u.op == 'debug#getlocal' and r[2] then
            local qs = X.FRAMELOCALS(r, 2)
            table.sort(qs)
            local tag = 'debug:getlocal@' .. tostring(r[1])
            for _, q in ipairs(qs) do rec.ins(u.fn, { 'copy', r[2], q }, tag) end
        end
    end
    local out = {}
    -- (sink: each piece goes straight out — a dump to a FILE is never one string. The whole JSON was assembled in
    -- memory, then concatenated per section and once more as a whole: +2.6 GB on WoW w3 before the labels ran,
    -- CART-1664. Without a sink the pieces are kept and returned joined, byte for byte the same text)
    local function put(s) if sink then sink(s) else out[#out + 1] = s end end
    local function putl(l) -- (a list's pieces, comma-separated, in chunks: never one string of the whole list)
        local n = #l
        for i = 1, n, 4096 do
            put(table.concat(l, ',', i, math.min(i + 4095, n)))
            if i + 4096 <= n then put(',') end
        end
    end
    -- (LD: what flowlabels reads, as the Lua values each section is serialized FROM — the same tables, shared. The labels
    -- had parsed the finished JSON back, a whole decoded copy of the dump beside the solve: +1.3 GB at WoW w2, the
    -- largest step of its 7.8 GB peak. A decoded dump and LD are the same value, so the labels are byte-identical)
    local LD = M.labels and { functions = {}, sites = {}, names = {},
        solution = { v = {}, top = {}, h = {}, hdyn = {}, htop = {}, taint = { ports = {} } }, contracts = {} } or nil
    -- field ids
    local fid, fnames, nextf = {}, {}, 0
    for nm, id in pairs(RESERVED) do
        fid[nm] = id
        -- (the environment slot is NAMED only where the dump uses it — a fixed-env dump's names stay as they were, CART-1775)
        if nm ~= '\1env' or X.ENVK then fnames[id] = nm == '\1mt' and '<meta>' or nm == '\1env' and '<env>' or nm end
    end
    local function F(nm)
        local id = fid[nm]
        if id then return id end
        if nextf == 100 then nextf = 110 end
        id = nextf; nextf = nextf + 1
        fid[nm] = id; fnames[id] = nm
        return id
    end
    -- function ids: every function with code first, then names an answer or a site mentions
    local fnid, fnlist = {}, {}
    local function FN(name)
        local id = fnid[name]
        if id then return id end
        id = #fnlist; fnlist[#fnlist + 1] = name; fnid[name] = id
        return id
    end
    -- functions: flowtype's (not an instance), each file chunk, and `init`
    local byname = {}
    for o, fp in pairs(X.fnports) do if not fp.inst and fp.id and not byname[fp.id] then byname[fp.id] = fp end end
    local sitesof = {} -- function name -> its sites
    for o, fp in pairs(X.fnports) do
        if fp.id then local l = sitesof[fp.id]; if not l then l = {}; sitesof[fp.id] = l end; l[#l + 1] = o end
    end
    -- variables
    local nextv = X.N
    local function newvar() nextv = nextv + 1; return nextv end
    local used = {}
    local CUR -- (the function being encoded: the variables it names, for its `declares`, CART-1987)
    local function V(p) if p then used[p] = true; if CUR then CUR[p] = true end end; return p end
    -- init: what the solve itself starts with
    local init = { { 'new', V(X.GPORT), X.GOBJ } }
    if X.FENVP then init[#init + 1] = { 'new', V(X.FENVP), X.GOBJ } end
    if X.G0P then init[#init + 1] = { 'new', V(X.G0P), X.GOBJ } end -- (getfenv(0): CART-1838)
    -- (every further PROGRAM's globals table, CART-1737: its port and its getfenv port hold it)
    local ISG = { [X.GOBJ] = true }
    for i, e in ipairs(X.ENVL or {}) do
        if i > 1 then
            ISG[e.GOBJ] = true
            init[#init + 1] = { 'new', V(e.GPORT), e.GOBJ }
            if e.FENVP then init[#init + 1] = { 'new', V(e.FENVP), e.GOBJ } end
            if e.G0P then init[#init + 1] = { 'new', V(e.G0P), e.GOBJ } end
        end
    end
    -- (what a declared LOADER passes each file's chunk, CART-1822: each position's value, then the chunk's `...` holds it
    -- — the clause loader-args)
    for _, c in ipairs(X.CHUNKINIT or {}) do
        init[#init + 1] = { 'new', V(c[1]), c[2] }
        init[#init + 1] = { 'copy', V(c[3]), c[1] }
    end
    if X.XA then
        init[#init + 1] = { 'new', V(X.XA), X.EXT }
        init[#init + 1] = { 'call', { V(X.XRES) }, V(X.EXTCALL), { X.XA, X.XA, X.XA, X.XA } }
    end
    local inittags = { { #init - 1, 'gap:unknown-code' } }
    -- ★ ENVK (CART-1775 tier 2, D19 / FLOW-0051): each file chunk runs AS A CLOSURE — made (a site of its own, past the
    -- solve's), its slot given the globals table, and called, so the chunk's `self` is bound and its `setfenv(1, ns)`
    -- stores the chunk's own slot. In a function of its own, `envk:boot`, not init: the checker knows init by its SHAPE
    -- (`new`s and the unknown-code call: outsideFree), and a call in it made every envk dump "outside code may run"
    local chsites, boot = {}, {}
    if X.ENVK then
        local names = {}
        -- (a FILE's chunk only: a literal load's chunk `chunk:load:<site>` runs when the loaded function is called, and its
        -- environment is the globals table — D30 — never by init)
        for name in pairs(rec.fns) do
            if name:find('^chunk:') and not name:find('^chunk:load:') and X.CHUNKSELF and X.CHUNKSELF[name] then names[#names + 1] = name end
        end
        table.sort(names)
        local nx = X.NO
        for _, name in ipairs(names) do
            nx = nx + 1
            chsites[#chsites + 1] = { nx, name }
            sitesof[name] = { nx }
            local cv = newvar()
            rec._self = rec._self or {}
            rec._self[cv] = { nx } -- (a dump variable: its value stated, as a `self`'s is)
            boot[#boot + 1] = { 'new', V(cv), nx }
            boot[#boot + 1] = { 'storeRaw', V(cv), F('\1env'), V(X.GPORT) }
            boot[#boot + 1] = { 'call', {}, V(cv), {} }
        end
    end
    -- instruction operands to JSON, naming every variable they use
    local function vars(l) for _, p in ipairs(l) do V(p) end; return l end
    -- (a list's POSITIONAL part: a recorded list may carry `spread` / `rest`, which the dump states apart — CART-1924, 1948)
    local function pvars(l) local o = {}; for i, p in ipairs(l) do o[i] = p end; return vars(o) end
    local function enc(ins)
        local op = ins[1]
        if op == 'new' then return { 'new', V(ins[2]), ins[3] }
        elseif op == 'copy' then return { 'copy', V(ins[2]), V(ins[3]) }
        elseif op == 'load' then
            if ins[4] == '[]' then return { 'loadDyn', V(ins[2]), V(ins[3]), ins[5] and V(ins[5]) or vim.NIL } end
            return { 'load', V(ins[2]), V(ins[3]), F(ins[4]) }
        elseif op == 'store' then
            if ins[3] == '[]' then return { 'storeDyn', V(ins[2]), ins[5] and V(ins[5]) or vim.NIL, V(ins[4]) } end
            return { 'store', V(ins[2]), F(ins[3]), V(ins[4]) }
        elseif op == 'call' or op == 'pcall' then
            -- (the POSITIONAL arguments only: the recorded list may carry `spread`, which the dump states apart — a mixed
            -- table here made LD an object where the JSON has an array, CART-1924)
            local as = {}
            for i, a in ipairs(ins[4]) do as[i] = a end
            return { op, pvars(ins[2]), V(ins[3]), vars(as) }
        elseif op == 'keys' then return { 'keys', V(ins[2]), V(ins[3]) }
        -- (RAW accesses, FLOW-0090: a constructor's field, pairs' / next's value)
        elseif op == 'storeRaw' then
            -- (a raw store under a computed key — rawset(t, k, v), a constructor's `[e] = v` — is the core's storeRawDyn,
            -- flowpath 734eafe, CART-1771)
            if ins[3] == '[]' then return { 'storeRawDyn', V(ins[2]), ins[5] and V(ins[5]) or vim.NIL, V(ins[4]) } end
            return { 'storeRaw', V(ins[2]), F(ins[3]), V(ins[4]) }
        elseif op == 'loadRaw' then return { 'loadRaw', V(ins[2]), V(ins[3]), ins[4] and V(ins[4]) or vim.NIL }
        elseif op == 'error' then return { 'error', V(ins[2]) }
        -- (getmetatable and the keyed copy, the core's getmeta / copyKeyed: CART-1773, CART-1774)
        elseif op == 'getmeta' then return { 'getmeta', V(ins[2]), V(ins[3]), F(ins[4]) }
        elseif op == 'copyKeyed' then return { 'copyKeyed', V(ins[2]), V(ins[3]), V(ins[4]), V(ins[5]) }
        elseif op == 'op' then return { 'op', V(ins[2]), vars(ins[3]), F(ins[4]) }
        elseif op == 'setmeta' then return { 'setmeta', V(ins[2]), V(ins[3]) }
        -- (a constructor born with its metatable, the core's newmeta — CORE.md D50, CART-1908)
        elseif op == 'newmeta' then return { 'newmeta', V(ins[2]), ins[3], V(ins[4]) }
        -- (a guard's π-node, the core's filter — CORE.md D21 / D51, CART-1920)
        elseif op == 'filterType' then return { 'filterType', V(ins[2]), V(ins[3]), ins[4], ins[5] and true or false }
        elseif op == 'filterMeta' then return { 'filterMeta', V(ins[2]), V(ins[3]), V(ins[4]), F(ins[5]) }
        elseif op == 'cocreate' then return { 'cocreate', V(ins[2]), ins[3], V(ins[4]) }
        elseif op == 'resume' then return { 'resume', pvars(ins[2]), V(ins[3]), pvars(ins[4]) }
        elseif op == 'yield' then return { 'yield', pvars(ins[2]), pvars(ins[3]) }
        end
        return nil
    end
    -- functions
    local fjson = {}
    -- (VARARGS, CART-1924 / flowpath FLOW-0047: `va` names the vararg slot — still the last of params, so a reader that
    -- ignores the key reads what it always did; `spread` [[index, position]] each call / pcall / ret whose last operand
    -- spreads from that 1-based position; `argtable` a vararg function under ver 51 that never names `...`: PUC 5.1's
    -- implicit `arg` table)
    -- (CART-1987: a port is PROGRAM-WIDE when it is named (the walk's `named` table — modules, globals, holders, init's).
    -- Every other port was created while walking ONE function, G7.PFN says which. A field CELL is never a dump variable
    -- — fields live in `h`: measured on the self tree, 0 of 191,171 unnamed field ports in solution.v — so it needs no rule)
    local SHARED = {}
    for _, p in pairs(X.named or {}) do SHARED[p] = true end
    -- (and the CACHED GLOBAL READ, G7.gread: one port per global name per environment, created lazily — its load lands in
    -- whichever function read the global FIRST, and every later reader copies from it. Measured before this line on the
    -- self tree: 32 such ports, named by 5,680 instructions in other functions, misread as the first reader's temporary)
    for _, g in ipairs(X.GREADS or {}) do for _, p in pairs(g) do SHARED[p] = true end end
    local LOCALSET = {}
    for fk, l in pairs(X.LOCALS or {}) do local t = {}; for _, q in ipairs(l) do t[q] = true end; LOCALSET[fk] = t end
    local DECLARED = {} -- var -> the function that declares it
    local function declares_of(name, params, self, va, seen)
        local d = {}
        local function add(p) if p and not d[p] then d[p] = true end end
        for _, p in ipairs(params) do add(p) end
        add(self); add(va.vararg)
        local own = LOCALSET[name] or {}
        for q in pairs(own) do if not SHARED[q] then add(q) end end
        for p in pairs(seen or {}) do
            if not SHARED[p] and ((X.PFN and X.PFN[p] == name) or own[p] or p > X.N) then add(p) end
        end
        -- (an upvalue is the CAPTURER's view of an outer local: never its declaration)
        for _, u in ipairs(va.upvalues or {}) do if u ~= self then d[u] = nil end end
        local l = {}
        for p in pairs(d) do l[#l + 1] = p; DECLARED[p] = DECLARED[p] or name end
        table.sort(l)
        return l
    end
    local function emitfn(name, params, self, body, tags, va)
        va = va or {}
        local ups = vars(va.upvalues or {})
        local decl = vars(declares_of(name, params, self, va, CUR))
        CUR = nil
        local extra = ',"upvalues":' .. jarr(ups) .. ',"declares":' .. jarr(decl) .. (va.vararg and (',"vararg":%d'):format(V(va.vararg)) or '')
            .. (va.spread and #va.spread > 0 and (',"spread":' .. jarr(va.spread)) or '')
            .. (va.rest and #va.rest > 0 and (',"rest":' .. jarr(va.rest)) or '')
            .. (va.argtable and ',"argtable":true' or '')
        fjson[#fjson + 1] = ('{"id":%d,"params":%s,"self":%d,"body":%s,"tags":%s%s}'):format(FN(name), jarr(vars(params)),
            V(self), jarr(body), jarr(tags), extra)
        if LD then LD.functions[#LD.functions + 1] = { id = FN(name), params = params, self = self, body = body, tags = tags,
            upvalues = ups, declares = decl, vararg = va.vararg, spread = va.spread and #va.spread > 0 and va.spread or nil,
            rest = va.rest and #va.rest > 0 and va.rest or nil, argtable = va.argtable } end
    end
    local keys = {}
    for _, k in ipairs(rec.forder) do keys[#keys + 1] = k end
    for name in pairs(byname) do if not rec.fns[name] then keys[#keys + 1] = name end end
    table.sort(keys)
    local maps = {} -- (a function's recorder index -> its DUMPED body index: what an answer's `ins` names, CART-1725)
    -- (CART-1994: [fn, index, file, line, col] per dumped instruction that may run code (the recorder chose them), in the
    -- order emitted — not in LD: the labels do not read positions)
    local posj, posfiles, posfi = {}, {}, {}
    local function fileidx(f)
        f = tostring(f)
        local i = posfi[f]
        if not i then posfiles[#posfiles + 1] = f; i = #posfiles - 1; posfi[f] = i end
        return i
    end
    for _, name in ipairs(keys) do
        local body, tags, map = {}, {}, {}
        CUR = {}
        maps[name] = map
        -- (envk, CART-1775: the function's environment first — `load e self ENVK`, the port its global accesses go through
        -- — and after each closure it makes, that closure's slot takes it: `storeRaw c ENVK e`; a function with no port
        -- runs in _G, the globals port)
        local ep = X.ENVK and X.EP and X.EP[name] or nil
        local sv = ep and (byname[name] and byname[name].dself or X.CHUNKSELF and X.CHUNKSELF[name]) or nil
        if ep and sv then body[#body + 1] = { 'load', V(ep), V(sv), F('\1env') } end
        for i, ins in ipairs(rec.fns[name] or {}) do
            local e = enc(ins)
            if e then
                body[#body + 1] = e; map[i - 1] = #body - 1
                if X.ENVK and ins[1] == 'new' and X.fnports[ins[3]] then
                    body[#body + 1] = { 'storeRaw', V(ins[2]), F('\1env'), V(ep and sv and ep or X.GPORT) }
                end
            end
        end
        for _, t in ipairs(rec.tags[name] or {}) do if map[t[1]] then tags[#tags + 1] = { map[t[1]], t[2] } end end
        do
            local ps = rec.pos and rec.pos[name]
            for k = 1, ps and #ps or 0, 3 do
                local di = map[ps[k]]
                if di then
                    local pk = ps[k + 1]
                    local col = pk % 1048576
                    posj[#posj + 1] = jarr({ FN(name), di, fileidx(ps[k + 2]), (pk - col) / 1048576, col })
                end
            end
        end
        -- (a store / setmeta through a SATURATED base: the solve follows it into no object, and the escape rule covers
        -- every object such a base may hold but _G, which never escapes — the contract, named so the checker can say
        -- so: AceLibrary's crawlReplace `setmetatable(t, getmetatable(t))` over every reachable table, CART-1736)
        if X.top then
            for i, ins in ipairs(rec.fns[name] or {}) do
                if (ins[1] == 'store' or ins[1] == 'setmeta') and X.top[ins[2]] and map[i - 1] then
                    tags[#tags + 1] = { map[i - 1], 'contract:globals-never-escape' }
                    if next(X.LIBSITES or {}) then tags[#tags + 1] = { map[i - 1], 'contract:libraries-never-escape' } end
                end
            end
        end
        -- (a NAMED load whose base may hold a globals table is a global read — strict there, as flowtype reads it:
        -- `local G = _G; G.q`, `_G[MAJOR]` with a constant key. The identifier read is tagged as it is recorded; this
        -- one only once the solution says what the base holds)
        do
            local tagged = {}
            for _, t in ipairs(tags) do tagged[t[1]] = true end
            for i, ins in ipairs(rec.fns[name] or {}) do
                local j = map[i - 1]
                if ins[1] == 'load' and ins[4] ~= '[]' and ins[4] ~= '{k}' and ins[4] ~= '#' and j and not tagged[j] and not X.top[ins[3]] then
                    for o in X.each(ins[3]) do if ISG[o] then tags[#tags + 1] = { j, 'contract:strict-global' }; tagged[j] = true; break end end
                end
            end
        end
        -- (a load of package.loaded beyond its listed entries — a module, `package.loaded[k]` — reads what the solve does
        -- not model there (the tree's modules: experiment pkg-modules): a GAP, never a vacuous load, CART-1797)
        if next(X.PKGL or {}) then
            for _, ins in ipairs(rec.fns[name] or {}) do
                local raw = ins[1] == 'loadRaw' -- (pairs / next over it)
                if (raw or ins[1] == 'load') and not X.top[ins[3]] then
                    for o in X.each(ins[3]) do
                        local fpn = not (raw or ins[4] == '[]') and X.ofield[o] and X.ofield[o][ins[4]]
                        if X.PKGL[o] and (((raw or ins[4] == '[]') and not X.PKGMODS) or (not (raw or ins[4] == '[]') and not (fpn and (function () for _ in X.each(fpn) do return true end end)()))) then
                            rec.gaps[#rec.gaps + 1] = { fn = name, kind = 'package-loaded', vars = { ins[2], ins[3] } }
                            break
                        end
                    end
                end
            end
        end
        local fp = byname[name]
        local params = {}
        -- (a call / pcall whose last argument spreads: its dumped index and the position, tagged, CART-1924; a resume's
        -- arguments and a yield's values too, CART-1948)
        -- (REST, CART-1948: a call whose values are all forwarded — `v(f())`, `return f()`, a yield's last call — asks
        -- for up to four results and its LAST result variable collects every value past it: [index, position], tagged
        -- vararg:rest; a pcall's, resume's and yield's results too, CART-1996)
        local spreads, rests = {}, {}
        for i, ins in ipairs(rec.fns[name] or {}) do
            local ops = (ins[1] == 'call' or ins[1] == 'pcall' or ins[1] == 'resume') and ins[4] or (ins[1] == 'yield' and ins[3]) or nil
            if type(ops) == 'table' and ops.spread and map[i - 1] then
                spreads[#spreads + 1] = { map[i - 1], ops.spread }
                tags[#tags + 1] = { map[i - 1], 'vararg:spread' }
            end
            local op1 = ins[1]
            if (op1 == 'call' or op1 == 'pcall' or op1 == 'resume' or op1 == 'yield') and type(ins[2]) == 'table' and ins[2].rest and map[i - 1] then
                rests[#rests + 1] = { map[i - 1], ins[2].rest }
                tags[#tags + 1] = { map[i - 1], 'vararg:rest' }
            end
        end
        local va = { spread = spreads, rest = rests, upvalues = {} }
        -- (a file CHUNK's own `...` — `local name = ...` — with no declared loader: the slot the walk reads, tainted by the
        -- solve (what require / the script passes), now the chunk's marked vararg — it had been a variable nothing
        -- defines, CART-1948. A declared loader's chunk (CART-1822) keeps its loader-args positions)
        local cf = not fp and name:match('^chunk:(.+)$')
        local cva = cf and X.CHUNKVA and X.CHUNKVA[cf]
        if cva then params[1] = cva; va.vararg = cva end
        if fp then
            for i, p in ipairs(fp.params) do params[i] = p end
            for up in pairs(fp.ups or {}) do va.upvalues[#va.upvalues + 1] = up end -- (CART-1958: what it CAPTURES)
            table.sort(va.upvalues)
            if fp.vararg then params[#params + 1] = fp.vararg; va.vararg = fp.vararg end
            body[#body + 1] = { 'ret', vars(fp.rets or { fp.ret }) }
            if fp.retspread then
                spreads[#spreads + 1] = { #body - 1, fp.retspread }
                tags[#tags + 1] = { #body - 1, 'vararg:spread' }
            end
            -- (PUC 5.1's `arg`: a vararg function that never names `...` has a local `arg` = { ... , n = … }; flowtype
            -- reads `arg` there as a global, so each such read is a GAP — LUA_COMPAT_VARARG, 5.1 only)
            if fp.vararg and not fp.dots and X.LUAVER == 51 then
                va.argtable = true
                if fp.argreads and #fp.argreads > 0 then rec.gaps[#rec.gaps + 1] = { fn = name, kind = 'vararg-arg', vars = vars(fp.argreads) } end
            end
        end
        local self = fp and fp.dself or X.CHUNKSELF and X.CHUNKSELF[name] or newvar() -- (by the walk where it has one, CART-1825)
        emitfn(name, params, self, body, tags, va)
        if fp then fp._dumpself = self end
        byname[name] = byname[name] or false
        sitesof[name] = sitesof[name] or {}
        rec._self = rec._self or {}
        rec._self[self] = sitesof[name]
    end
    if #boot > 0 then
        local bself = newvar()
        rec._self[bself] = {}
        CUR = {}
        emitfn('envk:boot', {}, bself, boot, {})
    end
    local iself = X.ISELF or newvar()
    rec._self[iself] = {}
    local ij = {}
    for i, ins in ipairs(init) do ij[i] = ins end
    CUR = {} -- (init names only program-wide variables and its self: it declares its self)
    emitfn('init', {}, iself, ij, inittags)
    -- sites
    local sj = {}
    for o = 1, X.NO do
        local info = tostring(X.obinfo[o])
        local kind, fn = 'other', 'null'
        if X.fnports[o] then kind = 'function'; fn = X.fnports[o].id and tostring(FN(X.fnports[o].id)) or 'null'
        elseif info:find('^tbl:') then kind = 'table'
        elseif X.LIBSITES and X.LIBSITES[o] then kind = 'table' -- (a library table is a table: D52's table site, CART-2058)
        elseif X.TNAME[o] then kind = 'type'
        elseif X.NATIVE and X.NATIVE[o] then kind = 'type' -- (a builtin's function value: a FIXED host site, CART-1791)
        elseif o == X.EXT then kind = 'ext'
        elseif ISG[o] then kind = 'globals'
        elseif info:find('^thread:') then kind = 'thread'
        elseif info:find('^proxymt:') then kind = 'table' -- (newproxy(true)'s metatable is a plain table, CART-1772)
        elseif info:find('^proxy:') then kind = 'proxy' end
        -- (a HOST site carries its kind, the profile's — prim / open / members: the certificate's supplied premise, CART-1761)
        local hk = kind == 'type' and (X.NATIVE and X.NATIVE[o] and 'prim' or X.hostkind and X.TNAME[o] and X.hostkind(X.TNAME[o])) or nil
        sj[#sj + 1] = ('{"id":%d,"kind":"%s","label":%s,"fn":%s%s}'):format(o, kind, jstr(info), fn, hk and (',"host":"' .. hk .. '"') or '')
        if LD then LD.sites[#LD.sites + 1] = { id = o, kind = kind, label = info, fn = tonumber(fn) or vim.NIL, host = hk } end
    end
    -- (envk: each chunk's closure, the site init makes it at — CART-1775)
    for _, cs in ipairs(chsites) do
        sj[#sj + 1] = ('{"id":%d,"kind":"function","label":%s,"fn":%d}'):format(cs[1], jstr(cs[2]), FN(cs[2]))
        if LD then LD.sites[#LD.sites + 1] = { id = cs[1], kind = 'function', label = cs[2], fn = FN(cs[2]) } end
    end
    -- the solution
    -- (refl-scope, CART-1817 stage 3: the REGION — a region top whose holdings did not escape, and a port the region's
    -- taint alone reached ('r') — is stated as rtop / rcells, not ⊤: flowpath's checker (Check/Region.lean, FLOW-0093)
    -- lists there the region universe, the closure of rroots and the escaped universe over the solution's cells. The
    -- roots: package.loaded's entries, and everything a live top held — its values of a type too, which the closure over
    -- cells would not reach)
    -- (and a port the ordinary taint reached that ALSO carries a live top's mark: it may hold that top's holdings too —
    -- the self tree's `local m = package.loaded[k]` copied from the region into such a port, refused. A live top's mark
    -- is followed to its whole closure, so which ports carry it is no matter of the drain order)
    local function rseed(p)
        if X.RTOP == nil or p == nil then return false end
        if (X.RTOP[p] and not X.RESCT[p]) or X.tainted[p] == 'r' then return true end
        for t in pairs(X.REG and X.REG[p] or {}) do if not X.RESCT[t] then return true end end
        return false
    end
    -- (the region's CELLS and KEY SETS: a field port, or a `{k}` key set, the region reached — a region value stored as
    -- a key, `mod2key[modname] = key`, is in rkeys: flowpath adds UR to that key set, CART-1817)
    local RV, RC, RK = {}, {}, {}
    if X.RTOP then
        for p in pairs(X.RTOP) do if rseed(p) then RV[p] = true end end
        for p in pairs(X.tainted) do if rseed(p) then RV[p] = true end end
        for o, m in pairs(X.ofield) do
            for f, fp in pairs(m) do
                if rseed(fp) then if f == '{k}' then RK[o] = true else RC[o] = RC[o] or {}; RC[o][f] = true end end
            end
        end
    end
    -- (KEY-SHAPED region variables, rtopk: every instruction that may write a region value into it is a `keys` read
    -- through a region base, or a copy / argument / return of a key-shaped variable. flowpath gives them the union of
    -- UR's key sets, not UR — a module's key names concatenated, `n .. "." .. k`, no longer dispatch into a reflected
    -- module's __concat (flowpath's opfix probe on CART-1817). The greatest fixpoint: candidates are dropped until stable)
    local RK2 = {}
    if X.RTOP and next(RV) then
        local writers = {} -- var -> { { kind, source } ... } for the region-delivering writes
        local function w(dst, kind, src) if dst and RV[dst] and (src == true or RV[src]) then local l = writers[dst]; if not l then l = {}; writers[dst] = l end; l[#l + 1] = { kind, src } end end
        for _, l in pairs(rec.fns) do
            for _, ins in ipairs(l) do
                local op = ins[1]
                if op == 'copy' then w(ins[2], 'copy', ins[3])
                elseif op == 'keys' then w(ins[2], 'keys', ins[3])
                elseif op == 'load' or op == 'loadRaw' or op == 'getmeta' then w(ins[2], 'field', ins[3])
                elseif op == 'call' or op == 'pcall' then
                    local sh = op == 'pcall' and 1 or 0
                    for o in X.each(ins[3]) do
                        local fp = X.fnports[o]
                        if fp then
                            for i, a in ipairs(ins[4]) do w(fp.params[i] or fp.vararg, 'pass', a) end
                            for i, r in ipairs(fp.rets or { fp.ret }) do w(ins[2][i + sh], 'pass', r) end
                        end
                    end
                elseif op == 'op' then for _, a in ipairs(ins[3]) do w(ins[2], 'other', a) end
                elseif op == 'resume' or op == 'yield' then for _, d in ipairs(ins[2]) do for _, a in ipairs(ins[#ins] or {}) do w(d, 'other', a) end end end
            end
        end
        for v in pairs(writers) do RK2[v] = true end -- (every region variable a write was recorded for; dropped below)
        local changed = true
        while changed do
            changed = false
            for v in pairs(RK2) do
                for _, e in ipairs(writers[v]) do
                    local ok_ = e[1] == 'keys' or ((e[1] == 'copy' or e[1] == 'pass') and RK2[e[2]])
                    if not ok_ then RK2[v] = nil; changed = true; break end
                end
            end
        end
    end
    local function rlive(p) return p ~= nil and RV[p] == true end
    local vj, topj, rtopj, rcj, rtopkj = {}, {}, {}, {}, {}
    local vlist = {}
    for p in pairs(used) do vlist[#vlist + 1] = p end
    table.sort(vlist)
    for _, p in ipairs(vlist) do
        if rlive(p) then if RK2[p] then rtopkj[#rtopkj + 1] = p else rtopj[#rtopj + 1] = p end end
        if X.top[p] then if not rlive(p) then topj[#topj + 1] = tostring(p); if LD then LD.solution.top[#LD.solution.top + 1] = p end end
        else
            local ss = rec._self[p]
            if not ss then ss = {}; for o in X.each(p) do ss[#ss + 1] = o end end
            if #ss > 0 then table.sort(ss); vj[#vj + 1] = '[' .. p .. ',' .. jarr(ss) .. ']'; if LD then LD.solution.v[#LD.solution.v + 1] = { p, ss } end end
        end
    end
    -- ★ WHAT A DYNAMIC STORE MAY WRITE BESIDES ITS CELL (CART-1763; the key set / __mode analog of CART-1744). `t[k] = v`
    -- with an unknown k may BE `t.__mode = v`: every table t may hold may become weak, whatever v is (__mode's own value
    -- is a string, a site-less primitive). Through a TAINTED t, which may be any escaped table, every escaped non-host
    -- table may become weak; and when k may be an OBJECT (a key with identity; strings and numbers have none, CART-1761)
    -- each one's key set may hold any escaped key: hkeystop. Derived from the storeDyn instructions themselves
    local weakx, keystopx = {}, {}
    do
        local function prim(o) local tn = X.TNAME[o]; return tn and X.hostkind and X.hostkind(tn) == 'prim' end
        local function maymode(k) -- (k may be the string "__mode": unknown, or a value no site describes — an operator's
            -- number holds none, and nothing proves such a key is not a string)
            if not k or X.top[k] or X.tainted[k] then return true end
            local any = false
            for o in X.each(k) do
                any = true
                if o == X.EXT or X.TNAME[o] == 'string' or not prim(o) and X.TNAME[o] then return true end
            end
            return not any
        end
        local function mayobj(k) -- (k may be an object: a key with identity)
            if not k or X.top[k] or X.tainted[k] then return true end
            for o in X.each(k) do if not prim(o) then return true end end
            return false
        end
        local esct
        local function escaped_tables()
            if esct then return esct end
            esct = {}
            for o in pairs(X.escaped or {}) do
                if type(o) == 'number' and not ISG[o] and o ~= X.EXT and not X.fnports[o] then
                    local info = tostring(X.obinfo[o])
                    if info:find('^tbl:') or (X.TNAME[o] and X.hostkind and X.hostkind(X.TNAME[o]) == 'open') then esct[#esct + 1] = o end
                end
            end
            return esct
        end
        for _, l in pairs(rec.fns) do
            for _, ins in ipairs(l) do
                local dyn = (ins[1] == 'store' or ins[1] == 'storeRaw') and ins[3] == '[]'
                if dyn or ins[1] == 'copyKeyed' then
                    -- (a keyed copy writes a dynamic field of its target too: its key may be "__mode", CART-1774)
                    local x, k = ins[2], dyn and ins[5] or ins[4]
                    local mm = maymode(k)
                    if mm then for o in X.each(x) do if not X.TNAME[o] or not prim(o) then weakx[o] = true end end end
                    if X.top[x] or X.tainted[x] then
                        local mo = mayobj(k)
                        for _, o in ipairs(escaped_tables()) do
                            if mm then weakx[o] = true end
                            if mo then keystopx[o] = true end
                        end
                    end
                end
            end
        end
    end
    -- (once `[]` is hit — the outside writes any field of what escaped — it may also key by any escaped object: every
    -- escaped table's key set is open, CART-1783; a table no `pairs` reads has no key-set port to taint. In OPEN mode
    -- the outside writes per object, under C1, and taints that port itself: X.OUTWD)
    if X.fields_hit and X.fields_hit['[]'] then
        for o in pairs(X.escaped or {}) do
            if type(o) == 'number' and not ISG[o] and o ~= X.EXT and not X.fnports[o] and not (X.TNAME[o] and not (X.hostkind and X.hostkind(X.TNAME[o]) == 'open')) then
                keystopx[o] = true
            end
        end
    end
    local hj, hdj, htj, hxj, hkj = {}, {}, {}, {}, {}
    local TMTYPES = {} -- (the types debug.setmetatable gave a metatable: number covers integer, CART-2017)
    for _, e in ipairs(X.TYPEMTS or {}) do TMTYPES[e[1]] = true; if e[1] == 'number' then TMTYPES.integer = true end end
    local weak = {} -- (the sites a store that may set __mode reaches, CART-1723)
    local hktop = {}
    for o = 1, X.NO do
        local m = X.ofield[o]
        if m and not (X.TNAME[o] and not (X.hostkind and X.hostkind(X.TNAME[o]) == 'open')) and o ~= X.EXT then
            for _, f in ipairs { '__mode', '[]' } do
                local fp = m[f]
                -- (saturated, or TAINTED — a dynamic store with a lost key may write "__mode": CART-1756)
                local held = fp and (X.top[fp] or X.tainted[fp])
                if fp and not held then for _ in X.each(fp) do held = true; break end end
                if held then weak[#weak + 1] = o; break end
            end
        end
        -- (a HOST value — a profile-typed one, EXT — has no fields in the analysed heap: a load from it is its declared
        -- type, what a walk stored on it is never read. Except a TYPE whose metatable debug.setmetatable set — a number /
        -- boolean: its type site's META cell, which a checker reads the chain through, CART-2017)
        local hostv = X.TNAME[o] and not (X.hostkind and X.hostkind(X.TNAME[o]) == 'open')
        local tmtonly = hostv and TMTYPES[X.TNAME[o]]
        -- (and a STRING's, where debug.setmetatable('', mt) wrote it: only that call stores there — storec drops every other
        -- store on a host value — and getmetatable('') reads it back (flowtype's load_obj). The string library stays the
        -- string's __index, so no type_metatables row: the cell is what the checker reads the store into, CART-2025)
        if hostv and not tmtonly and X.TNAME[o] == 'string' and m and m['\1mt'] then
            for _ in X.each(m['\1mt']) do tmtonly = true; break end
        end
        if m and (not hostv or tmtonly) and o ~= X.EXT then
            for _, f in ipairs(X.okeys(o)) do
                if tmtonly and f ~= '\1mt' then goto nextf end
                local fp = m[f]
                local ss = {}
                if f == '{k}' then -- (flowtype's KEY SET of a table — what `pairs` yields as keys: not a field)
                    local ks = {}
                    for b in X.each(fp) do ks[#ks + 1] = b end
                    table.sort(ks)
                    if #ks > 0 then hkj[#hkj + 1] = ('[%d,%s]'):format(o, jarr(ks)) end
                    -- (a SATURATED key set: any key, CART-1739 — and a TAINTED one, a dynamic store with a lost key: under the
                    -- taint reading it may hold any key too; dumped as closed, the checker failed 182 vimruntime stores, CART-1752)
                    if X.top[fp] or X.tainted[fp] then hktop[#hktop + 1] = o end
                    goto nextf
                end
                if X.tainted[fp] then hxj[#hxj + 1] = ('[%d,%s]'):format(o, f == '[]' and 'null' or tostring(F(f))) end
                local rcell = RC[o] ~= nil and RC[o][f] == true
                if rcell then rcj[#rcj + 1] = ('[%d,%s]'):format(o, f == '[]' and 'null' or tostring(F(f))) end
                if X.top[fp] then
                    if f ~= '[]' and not rcell then htj[#htj + 1] = ('[%d,%d]'):format(o, F(f)); if LD then LD.solution.htop[#LD.solution.htop + 1] = { o, F(f) } end end
                else
                    for b in X.each(fp) do ss[#ss + 1] = b end
                    if #ss > 0 then
                        table.sort(ss)
                        if f == '[]' then hdj[#hdj + 1] = ('[%d,%s]'):format(o, jarr(ss)); if LD then LD.solution.hdyn[#LD.solution.hdyn + 1] = { o, ss } end
                        else hj[#hj + 1] = ('[%d,%d,%s]'):format(o, F(f), jarr(ss)); if LD then LD.solution.h[#LD.solution.h + 1] = { o, F(f), ss } end end
                    end
                end
                ::nextf::
            end
        end
    end
    local function sites(p) local ss = {}; if p then for o in X.each(p) do ss[#ss + 1] = o end end; table.sort(ss); return ss end
    local ej, etop, etaint = {}, {}, {}
    -- (init's unknown-code call — the EXTCALL channel — runs every function it holds: what those raise, init raises. Its
    -- port is tainted already (below), but its sites were none: a function there that raised an object — a debug hook's
    -- error, which every function may raise since CART-2019 — failed the call's closure)
    local function extcall_errs() -- (-> sites, top: a callee whose error port is saturated makes init's top too)
        local seen, ss, top = {}, {}, false
        if not X.EXTCALL then return ss, top end
        for o in X.each(X.EXTCALL) do
            local fpo = X.fnports[o]
            if fpo and fpo.err then
                if X.top[fpo.err] then top = true end
                for e in X.each(fpo.err) do if not seen[e] then seen[e] = true; ss[#ss + 1] = e end end
            end
        end
        table.sort(ss)
        return ss, top
    end
    for _, name in ipairs(keys) do
        local fp = byname[name]
        local p = fp and fp.err or (name:find('^chunk:') and X.GERR) or nil
        if p and X.top[p] then etop[#etop + 1] = tostring(FN(name))
        else
            local ss = sites(p)
            if #ss > 0 then ej[#ej + 1] = ('[%d,%s]'):format(FN(name), jarr(ss)) end
        end
        if p and X.tainted[p] then etaint[#etaint + 1] = tostring(FN(name)) end
    end
    -- (envk: boot CALLS every chunk — what a chunk raises, boot raises: the chunks' shared port, CART-1775)
    if #boot > 0 and X.GERR then
        if X.top[X.GERR] then etop[#etop + 1] = tostring(FN('envk:boot'))
        else local ss = sites(X.GERR); if #ss > 0 then ej[#ej + 1] = ('[%d,%s]'):format(FN('envk:boot'), jarr(ss)) end end
        if X.tainted[X.GERR] then etaint[#etaint + 1] = tostring(FN('envk:boot')) end
    end
    -- (init CALLS UNKNOWN CODE — the EXTCALL call — which may raise anything: its error port is tainted. Nothing
    -- catches an error leaving init, but unstated, it was the last E-reading failure on vimruntime and WoW, CART-1760)
    if X.XA then etaint[#etaint + 1] = tostring(FN('init')) end
    do
        local ss, top = extcall_errs()
        if top then etop[#etop + 1] = tostring(FN('init'))
        elseif #ss > 0 then ej[#ej + 1] = ('[%d,%s]'):format(FN('init'), jarr(ss)) end
    end
    local cerr = {}
    -- (a coroutine CHANNEL that is saturated or TAINTED holds any escaped value: rin_top / rout_top / cerr_top. Dumped
    -- as site lists alone, every lost value passed to resume or yielded failed the channel checks, CART-1757)
    local function chtop(p) return p ~= nil and (X.top[p] or X.tainted[p]) and true or false end
    local cerrtop = false
    for _, p in ipairs(rec.rerr) do for o in X.each(p) do cerr[o] = true end; if chtop(p) then cerrtop = true end end
    local cl = {}
    for o in pairs(cerr) do cl[#cl + 1] = o end
    table.sort(cl)
    -- (CART-1763's derived sites join weak and hkeystop, in site order: the dump stays byte-deterministic)
    do
        local function merge(list, extra)
            local seen = {}
            for _, o in ipairs(list) do seen[o] = true end
            for o in pairs(extra) do if not seen[o] then list[#list + 1] = o; seen[o] = true end end
            table.sort(list)
        end
        merge(weak, weakx); merge(hktop, keystopx)
    end
    -- the taint and its seeds
    local tj, sdj = {}, {}
    for _, p in ipairs(vlist) do
        if X.tainted[p] then
            tj[#tj + 1] = tostring(p)
            if LD then LD.solution.taint.ports[#LD.solution.taint.ports + 1] = p end
            local w = X.tfrom and X.tfrom[p]
            if type(w) == 'string' then sdj[#sdj + 1] = ('[%d,%s]'):format(p, jstr(w)) end
        end
    end
    -- ★ THE FIRST-CAUSE LINKS (CART-1824, flowpath FLOW-0097): every TFROM entry in dump terms, [node, parent | null,
    -- reason | null]. A node is a variable id; ["h", site, field] / ["d", site] / ["k", site] a cell; ["err", fn] /
    -- ["ret", fn, i] a function port; else ["p", port, {kind, loc, …}] — an internal port the dump has no variable for,
    -- named by what made it: a function's parameter / vararg, a named port's key, and the statement the walk was at
    local WNODE
    local wfj = {}
    if X.tfrom then
        local fieldOf, errOf, retOf, parOf, keyOf = {}, {}, {}, {}, {}
        for o, m in pairs(X.ofield) do if type(o) == 'number' then for f, fp in pairs(m) do local c = fieldOf[fp]; if not c or o < c[1] or (o == c[1] and f < c[2]) then fieldOf[fp] = { o, f } end end end end
        for _, name in ipairs(keys) do
            local fp = byname[name]
            if fp then
                if fp.err then errOf[fp.err] = FN(name) end
                for i, r in ipairs(fp.rets or { fp.ret }) do retOf[r] = { FN(name), i - 1 } end
                for i, pp in ipairs(fp.params or {}) do parOf[pp] = parOf[pp] or { FN(name), i - 1 } end
                if fp.vararg then parOf[fp.vararg] = parOf[fp.vararg] or { FN(name), '...' } end
            end
        end
        for k, q in pairs(X.named or {}) do if type(q) == 'number' and (not keyOf[q] or k < keyOf[q]) then keyOf[q] = k end end
        WNODE = function (q)
            if used[q] then return tostring(q) end
            local fo = fieldOf[q]
            if fo then
                if fo[2] == '{k}' then return ('["k",%d]'):format(fo[1]) end
                if fo[2] == '[]' then return ('["d",%d]'):format(fo[1]) end
                return ('["h",%d,%d]'):format(fo[1], F(fo[2]))
            end
            if errOf[q] then return ('["err",%d]'):format(errOf[q]) end
            if q == X.GERR then return '["err","chunk"]' end
            if retOf[q] then return ('["ret",%d,%d]'):format(retOf[q][1], retOf[q][2]) end
            local loc = X.LOCP and X.LOCP[q]
            local d = { ('"loc":%s'):format(loc and jstr(loc) or 'null') }
            local pa = parOf[q]
            if pa then d[#d + 1] = ('"kind":"param","fn":%d,"i":%s'):format(pa[1], pa[2] == '...' and '"..."' or tostring(pa[2]))
            elseif keyOf[q] then d[#d + 1] = '"kind":"named","key":' .. jstr(keyOf[q])
            else d[#d + 1] = '"kind":"temp"' end
            return ('["p",%d,{%s}]'):format(q, table.concat(d, ','))
        end
        local ps = {}
        for q in pairs(X.tfrom) do if type(q) == 'number' then ps[#ps + 1] = q end end
        table.sort(ps)
        for _, q in ipairs(ps) do
            local w = X.tfrom[q]
            if type(w) == 'string' then wfj[#wfj + 1] = ('[%s,null,%s]'):format(WNODE(q), jstr(w))
            elseif type(w) == 'number' then wfj[#wfj + 1] = ('[%s,%s,null]'):format(WNODE(q), WNODE(w))
            elseif type(w) == 'table' then wfj[#wfj + 1] = ('[%s,%s,%s]'):format(WNODE(q), w[1] and WNODE(w[1]) or 'null', jstr(tostring(w[2])))
            else wfj[#wfj + 1] = ('[%s,null,null]'):format(WNODE(q)) end
        end
        table.sort(wfj) -- (by the encoded node: a field port's number follows its creation, string-key order among it)
    end
    -- answers
    local aj = {}
    for _, c in ipairs(X.calls) do
        local v = X.verdicts[c]
        if v then
            local tg = {}
            for _, t in ipairs(v.targets or {}) do tg[#tg + 1] = FN(tostring(t)) end
            local ia = X.insat and X.insat[c]
            local ci = ia and maps[ia[1]] and maps[ia[1]][ia[2]]
            -- (its contracts: flowtype's own (open mode's C1-C3) and, once the dump exists, the LABELS its callee's
            -- derivation carries — CART-1801, filled in below)
            aj[#aj + 1] = { ('{"call":[%s,%d,%d],"kind":%s,"targets":%s,"partial":%s,"contracts":'):format(jstr(tostring(X.callrec.file(c))),
                X.callrec.line(c) or 0, c.at and X.at.sc(c.at) or 0, jstr(v.kind), jarr(tg), v.partial and 'true' or 'false'),
                v.contracts or {}, ci and FN(ia[1]), ci,
                (',"ins":%s%s}'):format(ci and ('[%d,%d]'):format(FN(ia[1]), ci) or 'null',
                    -- (why it is partial, CART-1824: the tainted port it read, or the escaped receiver that lacked the member,
                    -- its carriers and the port its escape began at)
                    ((WNODE and v.ptport) and (',"ptport":' .. WNODE(v.ptport)) or '')
                    .. (v.pesc and (',"pesc":' .. tostring(v.pesc) .. ',"pescvia":' .. jarr(v.pescvia or {}) .. ((WNODE and v.pescport) and (',"pescport":' .. WNODE(v.pescport)) or '')) or '')) }
        end
    end
    -- gaps
    local gj = {}
    for _, g in ipairs(rec.gaps) do
        -- (FIXED environments: a tree that never calls setfenv has every environment _G, and getfenv(…) IS the globals
        -- port the IR already holds — the clause `fixed-env` states it; with a setfenv the gap stays, CART-1775)
        if g.kind == 'getfenv' and X.FIXEDENV and not g.thread then goto nextgap end
        gj[#gj + 1] = ('{"fn":%d,"kind":%s,"vars":%s,"at":%s}'):format(FN(g.fn), jstr(g.kind), jarr(g.vars), g.at and jstr(g.at) or 'null')
        ::nextgap::
    end
    -- (the STORE RULE's reach, CART-1744: a store — or keyed copy — of `.f` through a tainted base taints field f of
    -- EVERY escaped object, the cells no port holds too: a cell nothing reads has no port, and htaint lists ports.
    -- vimruntime: 2,770 cells of the tables in Version's `[]`, written through `__newindex`, looked untainted)
    local escl, fhj = {}, {}
    for o in pairs(X.escaped or {}) do if type(o) == 'number' and not ISG[o] then escl[#escl + 1] = o end end
    table.sort(escl)
    if LD then LD.solution.taint.escaped = escl end
    -- ★ WHAT OUTSIDE CODE CAN REACH vs WHAT THE SOLVE LOST (CART-1782): escaped mixes both — vimruntime 93% and WoW
    -- 99.6% of it rooted at a saturated port, which a refinement (contexts, CAP) could recover, where an outside root
    -- only a contract could. `escaped_root` [site, class]: `unknown-code` (handed to it), `export` (open mode: reached
    -- from the exports — listed even when not escaped), `saturated`, `fuel`, or `escmore:<rule>` (released in the taint
    -- phase: a lost call's argument, a value stored through a lost base, …). `outside`: the tainted ports whose
    -- provenance (TFROM) runs back to an OUTSIDE seed; every other tainted port runs back to saturation
    local erj, anyout = {}, false
    local OUTCLS = { ['unknown-code'] = true, export = true }
    for _, o in ipairs(escl) do
        local c = (X.REACH and X.REACH[o]) and 'export' or (X.EROOTC and X.EROOTC[o]) or 'saturated'
        if OUTCLS[c] then anyout = true end
        erj[#erj + 1] = ('[%d,%s]'):format(o, jstr(c))
    end
    if X.REACH then
        local ex = {}
        for o in pairs(X.REACH) do if type(o) == 'number' and not (X.escaped or {})[o] then ex[#ex + 1] = o end end
        table.sort(ex)
        for _, o in ipairs(ex) do erj[#erj + 1] = ('[%d,"export"]'):format(o); anyout = true end
    end
    local outj = {}
    do
        local OUTSEED = {
            ['handed to unknown code (load, a module outside the tree): it may write any field'] = true,
            ['O2: a data field of what outside code reaches from the exports — it may write it (open mode, CART-1685)'] = true,
            ['open: reachable from an export, an outside caller may fill it'] = true,
            ['self seeded from its method declaration: the host may call it with another object'] = true,
        }
        -- (the rules over EVERY escaped object are outside only where some escaped object has an outside root)
        local ESCRULE = {
            ['the outside may write any field of what escaped'] = true,
            ['the outside may write any DATA field of what escaped (C1, open mode)'] = true,
            ['an escaped function may be called with anything: its parameters'] = true,
        }
        local memo = {}
        local function cls(p)
            local stack, seen, cur, res = {}, {}, p, false
            while true do
                if memo[cur] ~= nil then res = memo[cur]; break end
                if seen[cur] then break end
                seen[cur] = true
                local w = X.tfrom and X.tfrom[cur]
                if type(w) == 'string' then res = OUTSEED[w] and true or (ESCRULE[w] and anyout) or false; memo[cur] = res; break
                elseif type(w) == 'table' and w[1] then stack[#stack + 1] = cur; cur = w[1]
                elseif type(w) == 'number' then stack[#stack + 1] = cur; cur = w
                else memo[cur] = false; break end
            end
            for _, q in ipairs(stack) do memo[q] = res end
            return res
        end
        for _, p in ipairs(vlist) do if X.tainted[p] and cls(p) then outj[#outj + 1] = tostring(p) end end
    end
    -- (interned in NAME order: F numbers a field by first use, and pairs over these string keys varies by process —
    -- the dump's field table came out in another order on every run)
    local fhn = {}
    for f in pairs(X.fields_hit or {}) do fhn[#fhn + 1] = f end
    table.sort(fhn)
    for _, f in ipairs(fhn) do fhj[#fhj + 1] = f == '[]' and 'null' or tostring(F(f)) end
    table.sort(fhj)
    -- (the host models a call ran: [key, [function ids]], by key — CART-1785)
    local hmj = {}
    do
        local ks = {}
        for k in pairs(X.HOSTUSED or {}) do ks[#ks + 1] = k end
        table.sort(ks)
        for _, k in ipairs(ks) do
            local ids = {}
            local p = X.HOSTM and X.HOSTM[k]
            if p then for o in X.each(p) do local fp = X.fnports[o]; if fp and fp.id then ids[#ids + 1] = FN(fp.id) end end end
            table.sort(ids)
            hmj[#hmj + 1] = '[' .. jstr(k) .. ',' .. jarr(ids) .. ']'
            if LD then local l = LD.contracts.host_models or {}; LD.contracts.host_models = l; l[#l + 1] = { k, ids } end
        end
    end
    local owl = {}
    for o in pairs(X.OUTWD or {}) do if type(o) == 'number' then owl[#owl + 1] = o end end
    table.sort(owl)
    -- names (last: everything above interned)
    local fields = {}
    -- (gn_exclude, CART-1820: the names the tree's own literal-keyed dynamic _G steps reach — out of GN's named set,
    -- their reads saturated in the solve; interned here, before the field names are written)
    local gnx = {}
    do -- (interned in ONE order — pairs over strings differs per run, and so had the field ids)
        local nms = {}
        for nm in pairs(X.GNEXCL or {}) do nms[#nms + 1] = nm end
        table.sort(nms)
        for _, nm in ipairs(nms) do gnx[#gnx + 1] = F(nm) end
    end
    table.sort(gnx)
    local maxf = 0
    for id in pairs(fnames) do if id > maxf then maxf = id end end
    for id = 0, maxf do fields[id + 1] = fnames[id] and jstr(fnames[id]) or 'null' end
    if LD then local l = {}; for id = 0, maxf do l[id + 1] = fnames[id] or vim.NIL end; LD.names.fields = l end
    local fns = {}
    for i, n in ipairs(fnlist) do fns[i] = jstr(n) end
    -- (the solve's real mode — open or closed: it had been written "closed" whatever the solve was, CART-1777)
    -- (`ver`: the analysed code's Lua version, its profile's lua_version — 51 when it declares none; flowpath's
    -- core keys comparison semantics on it, and certifies 51 only, CART-1810)
    -- (`runtime`: the interpreter the profile states — LuaJIT's `jit.version`, or `_VERSION` — present only when it
    -- states one; flowpath reads a finalizer's error as CAUGHT on LuaJIT 2.1 from commit 1c27912 on, CART-1971 /
    -- FLOW-0152)
    put(('{"format":1,"lang":"lua","ver":%d,%s"cartograph":%s,"cartograph_via":%s,"corpus":{"root":%s,"sha":%s},"mode":%s,"instances":false,'):format(
        X.LUAVER or 51, X.LUARUNTIME and ('"runtime":' .. jstr(X.LUARUNTIME) .. ',') or '',
        X.sha and jstr(X.sha) or 'null', X.sha_via and jstr(X.sha_via) or 'null', type(X.corpus) == 'string' and jstr(X.corpus) or 'null', X.corpus_sha and jstr(X.corpus_sha) or 'null',
        jstr(X.MODE or 'closed')))
    put('"names":{"fields":['); putl(fields); put('],"functions":['); putl(fns); put(']},')
    put('"sites":['); putl(sj); put('],')
    put('"functions":['); putl(fjson); put('],')
    -- (NATIVES, CART-1716 / flowpath FLOW-0083 / CORE.md D34: each host builtin's site in the initial globals and the builtin
    -- it is — the name its site label carries after `native:` (`pcall`, `coroutine.create`, `table.insert`) — in the
    -- natives' own order. A checker reading builtins by identity steps a `.call` whose callee holds such a site as that
    -- builtin; every call expression has one (a spelled builtin's twin is tagged native:twin))
    do
        local nj = {}
        for _, k in ipairs(X.NATKEYS or {}) do
            local o = X.NATOBJ and X.NATOBJ[k]
            if o then nj[#nj + 1] = jarr({ o, (k:gsub('#', '.')) }) end
        end
        put('"natives":['); putl(nj); put('],')
    end
    -- (TYPE METATABLES, CART-1957 / flowpath FLOW-0049: [type, type site, holder site] — debug.setmetatable on a number /
    -- boolean set its TYPE's metatable; a load on the type's site reads through the holder, whose prototype is the
    -- metatable's __index, as the string library is a string's)
    do
        local tj = {}
        for _, e in ipairs(X.TYPEMTS or {}) do
            local to
            for o, tn in pairs(X.TNAME or {}) do if tn == e[1] then to = o end end
            tj[#tj + 1] = jarr({ e[1], to or vim.NIL, e[2] })
        end
        put('"type_metatables":['); putl(tj); put('],')
    end
    put('"positions":{"files":'); put(jarr(posfiles))
    put(',"at":['); putl(posj); put(']},')
    -- (CART-1998: [fn, chunk fn, line, col] — a require of a tree module, in fn at (line, col): what that module's chunk
    -- raises reaches fn's error port in the solve, a route with no core instruction, require being a copy)
    do
        local rr, have = {}, {}
        for _, k in ipairs(keys) do have[k] = true end
        for _, e in ipairs(X.REQRAISE or {}) do
            local ck = 'chunk:' .. tostring(e[2])
            if e[1] and have[e[1]] and have[ck] then rr[#rr + 1] = jarr({ FN(e[1]), FN(ck), e[3], e[4] }) end
        end
        put('"require_raises":['); putl(rr); put('],')
    end
    -- (PROGRAM_VARS, CART-1987: every variable the dump names that no function declares — one cell for the whole run;
    -- computed here, once every variable the dump names has been named)
    do
        local pv = {}
        for p in pairs(used) do if not DECLARED[p] then pv[#pv + 1] = p end end
        table.sort(pv)
        put('"program_vars":' .. jarr(pv) .. ',')
        if LD then LD.program_vars = pv end
    end
    sj, fjson = nil, nil -- (written: the strings go, the labels below need only LD)
    -- (envk, CART-1775: every closure's ENVK cell — its function's environment port: _G and what setfenv applied to it or
    -- to a function it was made in; a chunk's, its own; a function with no port runs in _G)
    if X.ENVK then
        local EK = F('\1env')
        local function cell(o, id)
            local p = X.EP and X.EP[id]
            if p and X.top[p] then htj[#htj + 1] = ('[%d,%d]'):format(o, EK); if LD then LD.solution.htop[#LD.solution.htop + 1] = { o, EK } end; return end
            local l = {}
            if p then for e in X.each(p) do l[#l + 1] = e end else l[1] = X.GOBJ end
            table.sort(l)
            hj[#hj + 1] = ('[%d,%d,%s]'):format(o, EK, jarr(l)); if LD then LD.solution.h[#LD.solution.h + 1] = { o, EK, l } end
        end
        for o = 1, X.NO do local fp = X.fnports[o]; if fp and fp.id then cell(o, fp.id) end end
        for _, cs in ipairs(chsites) do cell(cs[1], cs[2]) end
    end
    put('"solution":{"v":['); putl(vj); put('],"top":['); putl(topj); put('],"h":['); putl(hj)
    put('],"hdyn":['); putl(hdj); put('],"htop":['); putl(htj); put('],"htaint":['); putl(hxj); put('],"hkeys":['); putl(hkj)
    put('],"hkeystop":' .. jarr(hktop) .. ',"err":{"fn":['); putl(ej)
    put('],"top":['); putl(etop); put('],"taint":['); putl(etaint); put('],"cerr":' .. jarr(cl))
    put('},"weak":' .. jarr(weak) .. ',"rin":' .. jarr(sites(X.GRESARG)) .. ',"rout":' .. jarr(sites(X.GYIELD))
        .. (chtop(X.GRESARG) and ',"rin_top":1' or '') .. (chtop(X.GYIELD) and ',"rout_top":1' or '') .. (cerrtop and ',"cerr_top":1' or ''))
    put(',"ctx":null,"live":null,"taint":{"ports":['); putl(tj); put('],"seeds":['); putl(sdj); put(']')
    if WNODE then put(',"from":['); putl(wfj); put(']') end
    put(',"escaped":' .. jarr(escl) .. ',"escaped_root":['); putl(erj); put('],"outside":['); putl(outj); put(']')
    put(',"fields_hit":[' .. table.concat(fhj, ',') .. '],"outside_written":' .. jarr(owl) .. '}')
    vj, hj, hdj, hxj, hkj, tj, sdj, wfj, erj, outj = nil, nil, nil, nil, nil, nil, nil, nil, nil, nil
    if #rtopj > 0 or #rcj > 0 or #rtopkj > 0 then
        put(',"rtop":' .. jarr(rtopj) .. ',"rtopk":' .. jarr(rtopkj) .. ',"rcells":['); putl(rcj); put(']')
        put(',"rkeys":' .. jarr((function () local l = {}; for o in pairs(RK) do l[#l + 1] = o end; table.sort(l); return l end)()))
        put(',"rroots":' .. jarr((function ()
            local set, l = {}, {}
            for p, h in pairs(X.RHB or {}) do if not X.RESCT[p] then for o in pairs(h) do set[o] = true end end end
            for pl in pairs(X.PKGL or {}) do for _, fp in pairs(X.ofield[pl] or {}) do for o in X.each(fp) do set[o] = true end end end
            for o in pairs(set) do l[#l + 1] = o end
            table.sort(l)
            return l
        end)()))
    end
    put('},')
    put('"gaps":['); putl(gj); put('],')
    if #gnx > 0 then put('"gn_exclude":' .. jarr(gnx) .. ',') end
    local gs = { tostring(X.GOBJ) }
    for i, e in ipairs(X.ENVL or {}) do if i > 1 then gs[#gs + 1] = tostring(e.GOBJ) end end
    put('"contracts":{"host_kinds":["type","ext"],"globals_site":' .. tostring(X.GOBJ) .. ',"globals_sites":[' .. table.concat(gs, ',') .. '],"dyn_keys":true,"strlib_site":' .. tostring(X.STRLIB or 'null') .. ',"ext_channel":' .. tostring(X.EXTCALL or 'null') .. ',"host_models":[' .. table.concat(hmj, ',') .. ']'
        .. ',"library_sites":' .. jarr((function () local l = {}; for o in pairs(X.LIBSITES or {}) do l[#l + 1] = o end; table.sort(l); if LD then LD.contracts.library_sites = l end; return l end)())
        .. ',"package_loaded_sites":' .. jarr((function () local l = {}; for o in pairs(X.PKGL or {}) do l[#l + 1] = o end; table.sort(l); if LD then LD.contracts.package_loaded_sites = l end; return l end)())
        .. ',"clauses":' .. (function () -- (by name: the dump is compared byte for byte, pairs order varies by process)
            local ks, kv = {}, {}
            for k in pairs(M.CONTRACTS) do
                if not (k == 'fixed-env' and not X.FIXEDENV) and not (k == 'env-slot' and not X.ENVK) and not (k == 'thread-env' and not X.THREADENV) and not (k == 'globals-per-program' and #(X.ENVL or {}) < 2)
                    and not (k == 'host-model' and #hmj == 0) and not (k == 'loaded-code' and not X.LOADCONTRACT)
                    and not (k == 'loader-args' and #(X.CHUNKINIT or {}) == 0)
                    and not (k == 'env-marked' and (X.LUAVER or 51) < 52)
                    and not (k == 'host-handlers' and (X.HANDLERCALLS or 0) == 0)
                    and not (k == 'function-no-metatable' and (X.FNMT or X.FNMAYBE))
                    and not (k == 'libraries-never-escape' and not next(X.LIBSITES or {})) then ks[#ks + 1] = k end
            end
            table.sort(ks)
            for i, k in ipairs(ks) do kv[i] = jstr(k) .. ':' .. jstr(M.CONTRACTS[k]) end
            if LD then local c = {}; for _, k in ipairs(ks) do c[k] = M.CONTRACTS[k] end; LD.contracts.clauses = c end
            return '{' .. table.concat(kv, ',') .. '}'
        end)() .. '},')
    -- ★ CONTRACT LABELS (CART-1801): the dump so far is the program the checker verifies — its labels are a fixpoint over
    -- exactly that IR and solution (flowlabels: flowpath's slice read forwards). `labels`: the clause names, then
    -- [var, mask] / [site, field, mask] / [site, mask] for the dynamic (`d`), key (`k`) and every-field (`w`) cells,
    -- [fn, mask] for errors and returns, rin / rout, and `region`: what the escaped region rests on (an answer labelled
    -- C1 / C3 reaches it; its cells are not expanded per answer, as flowpath's slice does not) — bit i is clauses[i + 1]
    if LD then LD.contracts.ext_channel = X.EXTCALL or vim.NIL; LD.contracts.host_models = LD.contracts.host_models or {} end
    -- (M._labels_by_decode: the old route — the JSON parsed back — kept for the spec that pins LD to it; it reads the
    -- kept pieces, so it needs a build without a sink)
    if LD and M._ld_probe then M._ld_probe(LD, vim.json.decode(table.concat(out) .. '"answers":[]}')) end
    local L = LD and require('cartograph.flowlabels').compute(M._labels_by_decode and vim.json.decode(table.concat(out) .. '"answers":[]}') or LD) or nil
    local function pairsj(t)
        local ks = {}
        for k in pairs(t) do ks[#ks + 1] = k end
        table.sort(ks)
        local o = {}
        for _, k in ipairs(ks) do if t[k] ~= 0 then o[#o + 1] = ('[%d,%d]'):format(k, t[k]) end end
        return '[' .. table.concat(o, ',') .. ']'
    end
    if L then
        local hl = {}
        local as = {}
        for a in pairs(L.h) do as[#as + 1] = a end
        table.sort(as)
        for _, a in ipairs(as) do
            local fs = {}
            for f in pairs(L.h[a]) do fs[#fs + 1] = f end
            table.sort(fs)
            for _, f in ipairs(fs) do if L.h[a][f] ~= 0 then hl[#hl + 1] = ('[%d,%d,%d]'):format(a, f, L.h[a][f]) end end
        end
        put('"labels":{"clauses":' .. jarr(require('cartograph.flowlabels').CLAUSES)
            .. ',"v":' .. pairsj(L.v) .. ',"h":[' .. table.concat(hl, ',') .. '],"d":' .. pairsj(L.d) .. ',"k":' .. pairsj(L.k)
            .. ',"w":' .. pairsj(L.w) .. ',"err":' .. pairsj(L.err) .. ',"ret":' .. pairsj(L.ret)
            .. ',"rin":' .. L.chan.rin .. ',"rout":' .. L.chan.rout .. ',"region":' .. L.region .. ',"global":' .. L.global
            .. ',"reflection":{"seeds":' .. jarr(L.reflection.seeds) .. ',"functions":' .. jarr((function () local l = {}; for g in pairs(L.reflection.functions) do l[#l + 1] = g end; table.sort(l); return l end)())
            .. ',"boundary":' .. jarr(L.reflection.boundary) .. '}},')
    end
    local aout = {}
    for i, a in ipairs(aj) do
        local cs, seen = {}, {}
        for _, c in ipairs(a[2]) do if not seen[c] then seen[c] = true; cs[#cs + 1] = c end end
        local m = L and a[3] and L.mask(a[3], a[4])
        if m then for _, c in ipairs(L.names(m)) do if not seen[c] then seen[c] = true; cs[#cs + 1] = c end end end
        local q = {}
        for j, c in ipairs(cs) do q[j] = jstr(c) end
        aout[i] = a[1] .. '[' .. table.concat(q, ',') .. ']' .. a[5]
    end
    put('"answers":['); putl(aout); put(']}')
    if sink then return nil end
    return table.concat(out)
end

return M
