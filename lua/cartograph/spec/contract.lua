-- THE SPEC CONTRACT ([[cartograph-spec-layering]] P1, step 1): the implicit
-- language-spec interface made EXPLICIT and CLOSED. A spec (M.spec.<lang>) is a
-- pile of fields the resolver reads; until now the contract was discovered by
-- reading the 8.9k-line provider, and the singleton tail grew one field per
-- language with no home (the 30-singleton drift). This registry names every
-- field, groups it by the CAPABILITY it unlocks (the capability ladder), and —
-- via M.audit + the contract_spec test — enforces that a spec may NOT introduce
-- an UNREGISTERED field: a new language either fills an existing slot with
-- cross-language semantics, or the field is added here (into a group, or QUIRKS
-- with a generalization note). This is the closed-schema principle applied to
-- the spec contract, and the basis for the CAPABILITY MATRIX (which groups a
-- language fills = which engine capabilities it has — the charter's checkable
-- "N cheap front-ends" metric). PURE DATA — zero behavior; the engine still
-- reads M.spec directly. Physical spec-module extraction (spec/<lang>.lua) is a
-- later step this registry defines the target of.

-- @langs any
-- The spec CAPABILITY CONTRACT: it names what a spec must provide, never a
-- particular grammar's nodes. (Declared `contract` at first, and the audit's own
-- malformed-declaration check rejected it — `contract` is not an installed grammar.)

local M = {}

-- The capability ladder: groups in dependency order, each with what filling it
-- unlocks. CORE is required; everything above CORE is optional capability.
M.GROUPS = {
    { name = 'CORE',      unlocks = 'defs / calls / bare-name resolution (the neutral schema)' },
    { name = 'SCOPE&KEY', unlocks = 'scoped + keyed resolution, receiver keying, the stdlib gate' },
    { name = 'IMPORTS',   unlocks = 'cross-file binding' },
    { name = 'TYPES',     unlocks = 'receiver / return / chain / field typing' },
    { name = 'EMITTERS',  unlocks = 'convention defs (accessors, ctors, ancestors, callbacks)' },
    { name = 'ANALYSIS',  unlocks = 'flow / df / effects / write-axis / taint' },
    { name = 'NAVIGATION', unlocks = 'browser descent: which node types open to their members' },
    { name = 'QUIRKS',    unlocks = 'nothing new — quarantined single-language shims (generalize or die)' },
}

-- field -> group. Grouped in source by capability; the comment IS the doc.
-- Adding a language field that isn't here MUST fail contract_spec — register
-- it (with a real cross-language slot) or quarantine it in QUIRKS with a note.
M.SLOTS = {
    -- CORE (required by every spec): the neutral-schema minimum
    exts = 'CORE', functions = 'CORE', calls = 'CORE', is_method = 'CORE',
    vars = 'CORE',                 -- variable-def capture
    mention_types = 'CORE',        -- node types that count as call mentions
    indirect_calls = 'CORE',       -- dispatch-through-value call forms
    -- L0 REPAIR: a length-preserving rewrite of the SOURCE BYTES, applied between the
    -- first parse and the real one, for a shape the grammar cannot parse at all. CORE
    -- because it is part of the grammar binding — it decides what tree every other
    -- slot in this contract is reading. Handed the TREE (not the text) so a repair is
    -- gated on the parse being demonstrably broken, and returns nil when there is
    -- nothing to fix. Length-preserving is the contract: every range in the graph is
    -- an offset into the repaired bytes and must still address the raw file.
    src_repair = 'CORE',

    -- NAVIGATION (CART-0466): node types that are a descent BLOCK in THIS language only. The browser's block set is
    -- global and keyed by node-type name, and one name can be two shapes: zig's `enum_declaration` holds its members
    -- as children, java's holds modifiers + a name + an enum_body. A global entry opens zig and FABRICATES rows in
    -- java; leaving it out cost zig 2014 traps. A spec declares the collision-prone ones for itself.
    descent_blocks = 'NAVIGATION',

    -- SCOPE&KEY: how names scope, qualify, key; the stdlib tail gate (until L2)
    -- ★ `lexical_scopes` WAS `scopes` (CART-1160 step 7): one letter from `scope` and an unrelated meaning — `scope`
    -- is a file's resolution boundary, `lexical_scopes` the node types that open a LEXICAL scope and how to harvest
    -- what they bind. An old spec still saying `scopes` is an unknown field of this closed contract, flagged by name.
    -- ⚠ NOT `binders`, which the design note proposed: that name was ALREADY a slot (ANALYSIS, below — the binder
    -- node list expr.bound_names reads), and the rename collided with it silently: lua's table constructor kept the
    -- later key and 19 tests failed. A rename meant to END a collision has to check its target is free.
    scope = 'SCOPE&KEY', lexical_scopes = 'SCOPE&KEY',
    -- package_of(file, root): a file's package (scope's segment) and the ecosystem that declared it — what that ecosystem
    -- says its loader passes the file's chunk (CART-1822)
    package_of = 'SCOPE&KEY',
    -- fn_locals(def, src, out): the names a function body binds where they are not DECLARATIONS (python), for the
    -- call-argument shadow gate's fn.locals — beside local_decls, which reads declaration node types (CART-1597)
    fn_locals = 'SCOPE&KEY',
    -- qualified_member: parent node type -> { operand = field, member = field, operand_type = the bare-name node type }
    -- — a member whose operand is an IMPORT
    -- binding names that package's var (the import unit's files), CART-1580
    qualified_member = 'SCOPE&KEY',
    -- macro_text: { node type = true } — opaque macro-body text whose identifier tokens READ the vars they name (CART-1578)
    macro_text = 'SCOPE&KEY',
    -- declaration(def, src) -> bool: the def only DECLARES a function implemented elsewhere (a LuaLS `---@meta` stub,
    -- CART-1615) — its body is not the callee's effects
    declaration = 'SCOPE&KEY',
    -- compiles(text, profile, root) -> true | false, why | nil, why: the language's own compiler accepts the text, judged
    -- under the code's language VERSION (the profile, the project's declaration); nil = no compiler for that version
    -- here, said as no-claim (planguards' parses guard, CART-1559, CART-2000)
    compiles = 'SCOPE&KEY',
    -- reserved_uses(text, profile) -> { version, n, words, unknown? }: identifiers spelled with a word the profile's
    -- language VERSION reserves (planguards' parses guard, CART-1012)
    reserved_uses = 'SCOPE&KEY',
    -- string_value(node, src) -> value | nil: a string literal node's VALUE, escapes decoded; nil where the language
    -- version decides what an escape means (the extractor's argument reader, flowtype's keys — CART-2026, CART-2027)
    string_value = 'SCOPE&KEY',
    qualify = 'SCOPE&KEY', qualify_call = 'SCOPE&KEY', qualified_external = 'SCOPE&KEY',
    -- (CART-0735) a file's namespace + `use` aliases + trait uses, and the language's class-name rule over them: the
    -- resolver's class veto compares a class-keyed call's class with its target's by these
    class_names = 'SCOPE&KEY', class_fqcn = 'SCOPE&KEY',
    nested_file = 'SCOPE&KEY', -- (CART-1963) java: the file a qualified nested class `Outer.Inner` lives in
    def_includes = 'IMPORTS', include_path = 'IMPORTS', -- (CART-2126) php: an includer by its body, and the path its call names
    import_fold = 'IMPORTS', -- (CART-0944) php: fold a computed include path (__DIR__, dirname, a set-once local)
    def_namespace = 'SCOPE&KEY', -- (CART-2148) c++: a def's enclosing namespace path, '' at global scope — what `N::f()` names
    def_path = 'SCOPE&KEY', call_path = 'SCOPE&KEY', def_abody = 'SCOPE&KEY', -- (CART-2124: an anonymous body's range)
    -- (CART-1077) java: the nested-class path of a def's class / of the class a call's key names
    alt_keys = 'SCOPE&KEY',        -- extra exact keys for one def (dual-key)
    exact_only_key = 'SCOPE&KEY',  -- receiver-evidence keys: exact-or-nothing
    exported_def = 'SCOPE&KEY',    -- visibility (pub/export) detection
    flocal = 'SCOPE&KEY',          -- C/C++: file-local by linkage (static, a source-file macro), CART-1081
    key_spell = 'SCOPE&KEY',       -- a constructor KEY's value re-spelled in another key FORM (bare / quoted / bracketed):
                                   -- (v, from_form, to_form) -> text | nil, for a render into a donor (CART-0768)
    local_def = 'SCOPE&KEY',       -- js/ts: a def whose binding is provably FUNCTION-LOCAL: node.fnlocal (confined)
                                   -- when the mention walk sees its value never escape (CART-2311)
    var_local = 'SCOPE&KEY',       -- a module VAR invisible outside its file (lua `local`): never the cross-file
                                   -- fallback target of a free name in another file (CART-1473)
    var_extern = 'SCOPE&KEY',      -- C/C++: a var node minted from an `extern` declaration (no initializer); the
                                   -- cross-file fallback prefers the one definition over it (CART-2224)
    clink = 'SCOPE&KEY',           -- C/C++: declared inside extern "C" (the C/C++ join bridge, CART-1079)
    escape_names = 'SCOPE&KEY',    -- names mentioned in a VALUE position in a file:
                                   -- the other half of exported_def, since a
                                   -- file-local's VALUE can still leave (CART-0230).
                                   -- Only the index-only front-ends call it now
    index_positions = 'SCOPE&KEY', -- parent type -> the OBJECT child of a
                                   -- BRACKET-style access. Its sibling is the
                                   -- KEY, which is an expression, so this is a
                                   -- different question from member_positions
                                   -- and gets its own slot. CART-0533
    scope_paths = 'SCOPE&KEY',     -- { member_positions parent type = true } whose qualifier is a SCOPE — a namespace or
                                   -- class (`N::f`), not a receiver value: a READ there may still name the scope's
                                   -- unique def by name, a receiver member may not (CART-2145)
    ns_aliases = 'SCOPE&KEY',      -- (root, src) -> { alias = target path }: the namespace aliases a file declares, on its
                                   -- module node (nsal) — a scope path's qualifier expands through them (CART-2174)
    template_params = 'SCOPE&KEY', -- { decl, field, kinds }: an enclosing template's type parameters — a scope path
                                   -- they qualify names an instantiation's class, no scope of the tree's (CART-2174)
    def_heads = 'SCOPE&KEY',       -- { root = { definition type = field }, through = { declarator wrapper = field } }: a
                                   -- scope_paths node that is a definition's declarator (through nested scope paths and
                                   -- wrappers) is the NAME OF THE DEF being defined, no read (CART-2150)
    member_positions = 'SCOPE&KEY', -- parent type -> the child holding a MEMBER
                                   -- NAME (a name reached through a receiver).
                                   -- OPTIONAL, unlike call_positions: a language
                                   -- may genuinely have no member form (bash,
                                   -- haskell, scheme) or spell it as a call node
                                   -- it already declares (ruby's `call`).
                                   -- CART-0529
    call_positions = 'SCOPE&KEY',  -- parent type -> the child holding a CALLEE
                                   -- NAME (field name or named-child index). Was
                                   -- an or-chain inline in the provider, which
                                   -- is worse than CART-0451's unauditable spec
                                   -- TABLE: there was nothing to audit at all,
                                   -- and six languages were silently missing
                                   -- (CART-0499)
    escape_nonvalue = 'SCOPE&KEY', -- the same rule as a parent-type veto table, so
                                   -- the mention walk answers it as a rider and no
                                   -- file is traversed twice (CART-0236)
    local_decls = 'SCOPE&KEY',     -- in-fn local bindings (local-shadow gate)
    id_fn_refs = 'SCOPE&KEY',      -- identifier arg = fn reference (callback)
    -- false: a bare identifier ARGUMENT names a function only when the target is a function VALUE bound to a name (a node
    -- minted from one of `fn_value_types`, field `vfn`) — never a declared method / accessor (java: `Foo::m` is the method
    -- value). Gates the callback upgrade on the target. NOT id_fn_refs, which only silences the id
    -- pass's mention refs (go / rust pass functions by bare name). php / erlang code measured 0 upgrades: not declared.
    arg_fn_values = 'SCOPE&KEY', -- (CART-1969)
    fn_value_types = 'SCOPE&KEY', -- the def node types that are a function VALUE bound to a name (CART-1969)
    dot_calls_are_methods = 'SCOPE&KEY',
    bare_calls_bind_bare = 'SCOPE&KEY', -- no implicit receiver: a bare call never tail-matches `T.f` (CART-1487)
    colon_calls_pass_self = 'SCOPE&KEY', -- `x:f()` reaches a method only, never a plain `M.f` (CART-1491)
    bound_names_shadow = 'SCOPE&KEY', -- a bare call through a PARAMETER is that binding, never a def by name (CART-1651); 'params': position-blind, no scope model needed (CART-1929)
    var_refs = 'SCOPE&KEY', -- mention node types that are VARIABLE references: never a function (bash `$x`, CART-1929)
    free_names_skip_locals = 'SCOPE&KEY', -- a bare call FREE at its site never reaches an `exported == false` def: that is a lexical local (CART-2128)
    df_binds = 'SCOPE&KEY',
    class_by_package = 'SCOPE&KEY', -- java: Class::m between same-named classes decided by import, then package (CART-2074)
    text_words_not_refs = 'SCOPE&KEY', -- bash: container type -> the EXPANSION types that glue a word in it into text, which names no function (CART-2269)
    function_vars_reach_file = 'SCOPE&KEY', -- php: a bound function variable keeps its same-file link (CART-2076) -- false: a df DEF is a write, not a declaration — the binding gate reads fn_locals alone (go, CART-1896)
    installer_scope = 'SCOPE&KEY', -- a `return function (…)` wrapper's body is the part's module scope (CART-1497)
    def_patch = 'SCOPE&KEY', -- lua: a def assigned into a foreign metatable is a runtime patch (node.override, CART-1888)
    module_fields = 'SCOPE&KEY', -- lua: the members a module table holds, any value (module node mfld, CART-1888)
    module_reexports = 'SCOPE&KEY', -- lua: `MT.k = A.j` into the module table, a RE-EXPORT (module node reexp), CART-1149
    module_meta = 'SCOPE&KEY', -- lua: a GLOBAL lazy namespace (module node lazyg) and the module's __call (mcall), CART-1619
    module_instances = 'SCOPE&KEY', -- lua: a module member assigned from a call -> an instance node + `inst` edge (CART-1115)
    fn_globals = 'SCOPE&KEY', -- php: the names a function declares `global` (node.globals, CART-1903)
    include_shares_scope = 'SCOPE&KEY', -- php: an included file's top level runs in its includer's scope — atlas's write claims stand on the request's files (CART-1903)
    hash_qualified = 'SCOPE&KEY',
    qualified_scope_local = 'SCOPE&KEY',
    literal_names = 'SCOPE&KEY',   -- literal-name langs (bash): no tail-match
    stdlib_names = 'SCOPE&KEY',    -- the stdlib vocab gate (L2 profile succeeds it)
    stdlib_prefixes = 'SCOPE&KEY', -- stdlib namespace-prefix gate

    -- IMPORTS: cross-file binding (the 3-overlapping-mechanism family — a
    -- consolidation candidate into one `imports` contract, spec-layering)
    resolve_import = 'IMPORTS', import_query = 'IMPORTS',
    import_call = 'IMPORTS', import_bind = 'IMPORTS', import_line = 'IMPORTS',
    -- the IMPLICIT bind: a language whose bare import still binds a name
    -- derivable from the PATH (go's package, rust's last segment). The @bind
    -- capture wins where the source states an alias; this fills the rest.
    import_bind_path = 'IMPORTS',
    -- (CART-1406) a member call's RECEIVER that is a module through a loader, and what a function RETURNS so: lua's
    -- `local A = require('x').load(); A.f()` — the extractor's rmod / rcall and retmod / retcall
    receiver_value = 'IMPORTS', fn_returns = 'IMPORTS', arg_value = 'IMPORTS', basis_of = 'IMPORTS',
    -- the IMPORTER's own facts, read once per file from its tree and passed to resolve_import as
    -- its 5th argument: java's is the file's source root (its path minus its declared package),
    -- which decides a class declared in several modules (CART-0675).
    import_context = 'IMPORTS',
    -- the DESTRUCTURED bind: a language whose import can bind several names at
    -- once, none of which the @bind capture (a single identifier) can see.
    -- `const {expect} = require('chai')` -> { expect = 'expect' }; a renaming
    -- form (`{expect: e}`, `{stub as s}`) maps the LOCAL to the MEMBER, because
    -- the member is what a profile can confirm and the local is what the call
    -- site says.
    import_members = 'IMPORTS',
    -- 'directory' when an import names a PACKAGE DIR (go) rather than a file.
    -- Absent = file, which is what lua/javascript/rust/haskell mean.
    import_unit = 'IMPORTS',
    import_reexports = 'IMPORTS', -- (false: an import is a dependency, never a re-export — java, CART-0671)
    import_pats = 'IMPORTS', import_call_like = 'IMPORTS', scan_imports = 'IMPORTS',
    -- WHAT KIND OF IMPORT THE SITE IS (CART-0510), keyed on the import
    -- expression's NODE TYPE: { once = <re-executes?>, soft = <failure is
    -- non-fatal?> }. Declared ONLY where the site's own syntax discriminates --
    -- php's four require/include forms, bash's `source`. NOT declared for a
    -- module system that is always-once (go, rust, js): `once = true` there
    -- would be a claim about the RUNTIME, not about the site, i.e. a promise
    -- fact minted from a blanket assertion -- the guarantee slot
    -- [[cartograph-stdlib-profile]] was refused. Absence means NOT ASKED.
    import_kinds = 'IMPORTS',
    field_alias = 'IMPORTS',        -- `local f = mod.field`: binds a MEMBER of an
                                    -- imported module to a local (CART-0237)
    -- THE MODULE IDIOM (CART-0542), the pair extract-module needs to create a
    -- file that LOADS: module_table reads which file-local name a file binds as
    -- its module table (`local M = {}` ... `return M`), module_scaffold writes
    -- the prologue/epilogue a NEW file needs to bind the same one. Here rather
    -- than in CORE because it is cross-file BINDING: the name only matters
    -- because callers reach the moved defs through the module the file returns.
    -- DECLARED BY LUA ONLY, and that is a choice, not a gap -- the same terms
    -- import_line ships on. A language whose new-file idiom is not one
    -- unambiguous pair of lines must keep DISCLOSING: go needs a package NAME
    -- cartograph cannot derive (it stays a hazard, right where it was), and a
    -- language with no epilogue to write (python, rust) has nothing to fill
    -- module_scaffold with. Absence means NOT DECLARED, never "no idiom".
    module_table = 'IMPORTS', module_scaffold = 'IMPORTS',
    -- module_literal(tsroot, src) -> { export key = local def name } of a file ending in `return { k = f, … }` (CART-2141)
    module_literal = 'IMPORTS',
    -- THE EXTRACT-HELPER SPELLING (CART-2096): how a selection extracted into a helper is WRITTEN in this language —
    -- `fn(base, name, params, body_lines, returns)` the helper's lines, `call(indent, name, params, returns,
    -- reassigned)` the line replacing the selection. extract.plan synthesized LUA for every language, so the clones
    -- extractability verdict and untangle's candidates counted python / js fragments no helper text could be written
    -- for. Declared by LUA only; absence refuses by name ("spelling is the target's").
    extract_helper = 'IMPORTS',
    -- a moved LOCAL still called in its old file: exported from the new home, rebound in the old (CART-1146); and a
    -- single-binding import line a rewrite leaves dead, recognised so it can go (CART-1147). Lua only, as above.
    local_bind = 'IMPORTS', member_export = 'IMPORTS', import_alias = 'IMPORTS',
    -- a method call whose receiver is a string BY SYNTAX is the stdlib string method (CART-1062)
    string_receiver = 'IMPORTS',
    -- the method names a builtin receiver type owns: an untyped receiver's call to one is AMBIGUOUS (CART-1150)
    method_vocab = 'IMPORTS',
    std_aliases = 'IMPORTS',        -- per-file names bound to the stdlib (std-alias disposition)

    -- TYPES: receiver / return / chain / field typing (the D-measurement's
    -- local-inference rung lands here)
    chain_root = 'TYPES', chain_type = 'TYPES', scan_fields = 'TYPES', scan_aliases = 'TYPES', scan_typerefs = 'TYPES', decl_type = 'TYPES', decl_class = 'TYPES',
    fields = 'TYPES', def_ret = 'TYPES', fn_types = 'TYPES',
    -- the subset of fn_types the extractor never MINTS as a node. It QUALIFIES
    -- fn_types, so it lives beside it rather than in ANALYSIS with its consumer:
    -- one fact, one tier. "Which function encloses this node" (fn_types) and
    -- "where does the flow walk stop" (fn_types minus this, plus the legacy set)
    -- are different questions, and a stop at an unminted type DELETES the rows
    -- rather than relocating them to a node that would hold them — measured, go
    -- 30 -> 1772 dfgate divergences when the two were conflated (CART-0308).
    fn_unminted = 'TYPES',
    -- (CART-0008) an anonymous callable that hangs off a call ITSELF, not in its argument list (ruby's attached
    -- block): the call's type -> the field naming its callee. Minted as `<callee>#cb` where no function encloses it,
    -- with a range only — no flow record, the walk does not stop there. Beside fn_unminted: the same "what is minted"
    -- question
    anon_block = 'TYPES',
    -- (CART-2322) a call argument's TYPE where the scope model types its binder: the argv entry's `ty`
    arg_type = 'TYPES',
    -- (CART-2324) an attribute ARGUMENT rooted in a name -> root, first segment, dotted path: a `field` argv entry
    arg_field = 'TYPES',
    arg_table = 'TYPES', -- (CART-2326) an object-literal argument's `key=name` pairs: a `ctor` argv entry's prefix
    -- (CART-0826) literal VALUES beside litdata_types: string literal node types (`raw` = backtick-delimited), wrappers
    -- whose one named child is the value, a literal type's element field, and keyed-element types
    lit_strings = 'TYPES', lit_unwrap = 'TYPES', lit_body = 'TYPES', lit_pairs = 'TYPES',
    annot_tag = 'TYPES',           -- how an annotation tag line is spelled here
                                   -- (LuaLS `---@x`, jsdoc `@x {T}`); the tag
                                   -- vocabulary itself is shared (CART-0240)
    recv_local = 'TYPES', recv_root = 'TYPES', recv_path = 'TYPES',
    recv_class = 'TYPES', -- (CART-2111) the receiver's declared / enclosing class, read by the `recv` pass
    litdata_types = 'TYPES',
    -- compound suffixes that reuse this language's extension but are a DIFFERENT
    -- language (`.blade.php`); claiming them fabricates structure (CART-0347)
    ext_disclaim = 'CORE',
    dynamic_callee_types = 'TYPES', smt_query = 'TYPES',
    -- a predicate over the CALL node for a dynamic call whose name node's type does not show it (erlang's
    -- `Mod:f()`: the module is computed, the name is an atom) — CART-1129
    dynamic_call = 'TYPES',
    -- A FUNCTION NAMED AS A VALUE, not called (erlang `fun f/N`): (tsroot, src) -> { {key = 'f/N', node} }; the target
    -- is the same file's function with that alt key, minted as the callback convention's hedged ref (CART-1132)
    fun_refs = 'EMITTERS',
    -- A METHOD REGISTERED BY NAME WITH A FRAMEWORK'S CALLBACK CHAIN (ruby `before_save :m`): (tsroot, src) ->
    -- { {name = 'Owner#m', node, cond} }; the target is the same file's def of that name, minted as a `reg` edge
    -- via = 'callback' (cond: an if:/unless: condition) from the enclosing fn or the module (CART-2383)
    callback_refs = 'EMITTERS',
    -- the KEY child that takes a dynamic callee BACK to static: `t['name']()`
    -- names its member in the source. Cross-language by construction — every
    -- bracket/subscript grammar has literal keys (CART-0345)
    dynamic_callee_static_key = 'TYPES',
    -- a literal IDENTIFIER-shaped string key IS the member: `t['name']()` is `t.name()` (lua; not python, whose
    -- `d['k']` is no attribute) — the call keys `t.name`, so it resolves where the dotted spelling does (CART-0470)
    bracket_literal_member = 'TYPES',
    -- local-type inference ([[cartograph-local-type-inference]]): local_ret
    -- captures a set-once local's determining call (→ c.rt), methodsep is the
    -- return-typed method-key separator (Ret<sep>m) the generic pass reads.
    local_ret = 'TYPES', methodsep = 'TYPES',

    -- EMITTERS: convention defs synthesized from the tree (the `scans` family —
    -- one named-fact-stream slot when touched, spec-layering)
    synth_defs = 'EMITTERS', cbarg_def = 'EMITTERS', cbarg_within = 'EMITTERS',
    -- GENERATOR DECLARATIONS (CART-1125): a site selector, the forms a site may take as algebra templates, what each
    -- form generates. Read by cartograph.generators with match/instantiate; the first step joins them against the
    -- hand-rolled emitter they re-express, and nothing reads them at extraction yet.
    generators = 'EMITTERS',
    field_fn_cbarg = 'EMITTERS', scan_ctors = 'EMITTERS',
    scan_ancestors = 'EMITTERS', scan_super = 'EMITTERS',
    scan_bare_calls = 'EMITTERS', ctor_query = 'EMITTERS',
    super_query = 'EMITTERS', iface_query = 'EMITTERS', interface = 'EMITTERS',
    -- the class key of a supertype clause's captured TYPE node, nil = a class this graph does not key (CART-0690)
    super_name = 'EMITTERS',
    super_ext = 'EMITTERS', -- (CART-2326) a supertype clause super_name does not key, as written
    -- the interface linker's candidate gates (CART-0692): a language declaring neither never redirects
    iface_bean = 'EMITTERS', iface_markers = 'EMITTERS',
    aperture_query = 'EMITTERS',
    -- OBSERVED REGISTRARS (CART-0722): the reflective annotation READ and the
    -- reflective INVOKE. Two slots and not one because the read is rare and
    -- cheap to look for while the invoke pattern matches every call in the
    -- file — the provider runs the second only where the first hit. A language
    -- declaring one without the other is inert by construction (the provider
    -- requires both), which is the honest reading: one conjunct is not evidence.
    reg_read_query = 'EMITTERS', reg_invoke_query = 'EMITTERS',

    -- ANALYSIS: flow / df / effects semantics
    -- ACCESS BY STRING KEY (CART-0504): the table through which a variable is
    -- reachable BY NAME, and the operator that builds that name. Two facts, and
    -- deliberately only two: they are what keyaccess needs to DERIVE an
    -- accessor's transform from its own body (`$GLOBALS['g_' . $p_option]`)
    -- rather than be told the convention. A declared convention would be an
    -- authored guess, and a wrong one fabricates reads corpus-wide.
    -- WHAT A BUILTIN CALL COSTS (CART-1057): `{ [spelled name] = { cost, arg, arity?, calls?, src } }`,
    -- read by loopcost. A 'const' entry suppresses a finding and must cite why.
    call_costs = 'ANALYSIS',
    -- the calls that add or remove a table slot (retained.lua): `{ grow = { [name] = argpos }, shrink = ... }`
    container_ops = 'ANALYSIS',
    -- effects whose second run changes nothing (redundancy.lua): `{ [spelled call] = { arg, src } }`, each cited
    idempotent_steps = 'ANALYSIS',
    -- calls returning the same value for the same arguments within one run: `{ [spelled call] = src }`
    deterministic_calls = 'ANALYSIS',
    -- calls that read state and change nothing (hoistsetup.lua's guard deletion): `{ [spelled call] = src }`
    effect_free_calls = 'ANALYSIS',
    -- calls that need an idempotent fact first, and the parsers the runtime ships (redundancy.lua's missing half)
    needs_facts = 'ANALYSIS', bundled_parsers = 'ANALYSIS',
    -- a search PATTERN's backtracking degree in the subject's length (an upper bound): (pat, no_anchor) -> int
    pattern_degree = 'ANALYSIS',
    -- a string literal's source text -> its value (argv keeps the text between the quotes)
    unescape = 'ANALYSIS',
    global_table = 'ANALYSIS', concat_op = 'ANALYSIS',
    -- ...and whether a FILE-SCOPE var is unconditionally reachable through that
    -- table. php: yes, `$x = 1;` at file scope IS `$GLOBALS['x']`. lua: NO, and
    -- the difference is one keyword (`local x` is invisible to _G, bare `x = 1`
    -- is not) that no var node records -- `exported` is set by handle_fn only,
    -- so a var carries nil, which means "never asked" and must never be read as
    -- yes. Absent = a derived name is NOT resolved in this language.
    global_scope_vars = 'ANALYSIS',
    -- is_write(c, n, src) -> write[, field[, reads]]: the optional FIELD names what a write reaches when the mention's
    -- own position cannot — a memo CALL (`cache.computeIfAbsent(k, f)`) writes a dynamic key, '[]', where the capture
    -- would say '' (a rebind) or the method's name —; READS says the one occurrence also reads (the memo call tests
    -- its key and returns the slot: rw 3, never dead state) (CART-1585)
    is_write = 'ANALYSIS', write_gate = 'ANALYSIS', guards = 'ANALYSIS',
    -- decl_binder(c, n) -> a name a declaration WITHOUT A VALUE binds (lua `local K`): no mention, no read (CART-2136)
    decl_binder = 'ANALYSIS',
    module_effects = 'ANALYSIS', dataflow = 'ANALYSIS', regime = 'ANALYSIS',
    -- EXTRA CONTROL NODES, per language (CART-0363). flow's CTRL/PRELOOP are one
    -- language's SPELLING; a control node absent from them is emitted as a plain row and
    -- its BODY GETS NO ROWS AT ALL. `ctrl` adds the statement, `preloop` says its test
    -- runs BEFORE the body (zero-trip feasible, back-edge to the head).
    ctrl = 'ANALYSIS', preloop = 'ANALYSIS',
    -- and the two REGION classes, needed the moment a language's containers are not
    -- `block`: ruby regions with `then`/`do` and sub-regions with `elsif`/`else`/`when`.
    body = 'ANALYSIS', clause = 'ANALYSIS',
    -- ATTACHED BLOCKS (part B): <block node type> -> <binder-list field>. Ruby's `do…end`
    -- and `{…}` hang off a call ANYWHERE in a statement, so du stops at them and hands
    -- them back to be emitted as rows of their own. `block` is in eight grammars, which
    -- is exactly why this is a spec key and not a base set. `false` = a block whose binders
    -- are per CLAUSE (erlang's `fun`: each fun_clause is an arm with its own pattern,
    -- CART-1106) — still a block; readers test the key with `~= nil`.
    blocks = 'ANALYSIS',
    -- LOCAL DECLARATIONS, per language: which node type IS a declaration statement, for the
    -- expression harvest's name=value split. C spells it `declaration`, which is a node type
    -- in NINE grammars (several as a SUPERTYPE) — so it cannot be a base name (CART-0404).
    localdecl = 'ANALYSIS',
    df_ids = 'ANALYSIS', merge_equations = 'ANALYSIS',
    -- ARITY-KEYING IS LANGUAGE SPECIFIC (user, 2026-09-06). `merge_equations`
    -- folds consecutive same-NAME clauses into one node, which is right for
    -- haskell and wrong for erlang, where `store_room/4` and `store_room/5` are
    -- different functions. This returns a discriminator; only clauses that agree
    -- on it merge. Erlang is the only one of the 17 specs that needs it.
    merge_key = 'ANALYSIS',
    -- declares that #params vs the call's argument count is a SOUND discriminator
    -- in this language — no varargs, no default arguments. Read by
    -- resolve_module_alias to break a same-name tie inside a bound module.
    arity_is_identity = 'ANALYSIS',
    binding_modifiers = 'ANALYSIS', -- declaration decorations that read nothing: lua
                                    -- `<const>`/`<close>`, whose node name collides with
                                    -- python's field access (CART-0234)
    params_field = 'ANALYSIS', body_field = 'ANALYSIS',
    -- …and their POSITIONAL twins, for a grammar that does not LABEL either. Odin is
    -- the case: a `procedure_declaration` holds a `procedure` wrapper which holds the
    -- `parameters` and the `block`, none of them a named field, so both field-based
    -- readers came back empty and odin got NO flow records at all — 31955 functions
    -- dark, silently, because a function with no flow record simply yields no findings
    -- (CART-0305). A hook rather than a `body_type` string: the body can be nested
    -- arbitrarily deep, and a spec that must descend two levels should say how.
    body_of = 'ANALYSIS', params_of = 'ANALYSIS',
    arity_overloads = 'ANALYSIS', variadic_def = 'ANALYSIS', -- (CART-0676)
    -- node types that BIND names (loop variables). df records them as `use` and
    -- never as `def`, so without this a loop-bound receiver reads as a free name —
    -- which put a local into externals' "real porting work" group until declared.
    -- Entry: { node, field?, child?, defs? }. `child` is a container type, or a LIST of pattern-container types
    -- descended and only those (python's for target, CART-1973). A `field` entry is ALSO read from the tree by the
    -- clone key (clones.field_bound), the IR having no field names; so is a `tree = true` entry, whose container the
    -- IR collapses to its element when it holds one name (lua's `for k in t`, CART-2328).
    binders = 'ANALYSIS',
    -- ARITHMETIC NAMES (CART-0668): { leaf = <bare-word node type>, within = { [container type] = { [field] = true } } }
    -- — a bare leaf under the container, arrived through one of those fields and spelled like an identifier, is a
    -- variable READ. The leaf type is the SPEC's (the flow walk compares no grammar-specific type itself). bash's
    -- `for (( i=0; i <= len-16; … ))` spells `len` as a `word`, not a variable_name, so neither du nor the IR read it.
    -- One predicate (flow.arith_name) for both sides.
    arith_reads = 'ANALYSIS',
    -- A COMMAND'S ARGUMENT WORDS, judged by the command (CART-2264, bash): an external command cannot call a shell function,
    -- so its argument words name none. { command, name, word, arg, forward = {builtin}, reserved = {…}, takes_fn = {…} };
    -- read by the id pass's reduce, recorded by the mention walk.
    command_args = 'ANALYSIS',
    -- DESTRUCTURING + IMPORT BINDERS (CART-0358): which children of a pattern-ish node
    -- are in DEF position. Distinct from `binders` above, which names whole node types
    -- whose contents bind; this is FIELD-PRECISE, because a pattern has children that
    -- genuinely READ — an object_assignment_pattern's `right` (`{dv = fallback}` reads
    -- fallback) and a computed_property_name key (`{[dyn]: computed}` reads dyn). A
    -- blanket "everything under a pattern binds" fabricates a def for each AND loses a
    -- real read, which is the wrong direction twice over.
    -- Value: `true` = every named child binds; an ORDERED FIELD LIST = the first field
    -- present binds (js `import_specifier` is {'alias','name'} — `N2 as N3` binds N3,
    -- while N2 names an export of the OTHER module and is no local name at all).
    -- An entry makes the node decide def-position for its children UNCONDITIONALLY, so
    -- ONE table serves both roles: an `import_statement` ORIGINATES def-position and an
    -- `object_pattern` PROPAGATES it. That is safe only because every node named here is
    -- binding-only BY GRAMMAR (the `_pattern` suffix and the import cluster) — a node
    -- that can also appear in a value position must never be listed.
    binder_fields = 'ANALYSIS',
    -- A NAME THAT IS NOT A VARIABLE (CART-1121): <node type> -> <field> whose leaves are neither def nor use.
    -- erlang's `?MODULE` is (macro_call_expr name: (var)), the same node type as a variable; flow's du, its
    -- pattern_parts and the expression IR all read this one declaration, so they cannot draw it differently.
    name_skip = 'ANALYSIS',
    member_reads_no_var = 'ANALYSIS', -- a member name reads no variable, except through the global table (lua, CART-1116)
    nonread_fields = 'ANALYSIS', -- a field holding a literal key / a type's name: no variable read (CART-0403)
    -- TYPE-TEST GUARDS (CART-1125): <guard BIF> -> the literal node kinds it admits. A derived generator reads an
    -- interpreter clause's guard three-valued against a site (yes / no / unknown).
    guard_kinds = 'ANALYSIS',
    -- CALLS THAT NEVER RETURN (CART-1112): <auto-imported BIF name> -> true for the ones that RAISE. A term summary
    -- drops such an arm from a join instead of generalizing every join to a bare hole.
    raises = 'ANALYSIS',
    -- A BIF'S SOURCE STUB (CART-1130): { ['<mod>:<fn>'] = true } for the call a BIF's source body makes in place of an
    -- implementation (erlang:nif_error). A function every clause of which only makes that call is a BIF, not its body.
    bif_stub = 'ANALYSIS',
    -- PATTERN BINDING (CART-0957): { fields = <node type -> the field that IS a pattern>, params = <the
    -- fn head is a pattern>, single_assignment = <a bound name in a pattern is a match, a use> }. A
    -- pattern binds every name under it at any depth, which binder_fields (per node TYPE) cannot say when
    -- the same tuple/list/record types also sit in value position. erlang declares it.
    pattern = 'ANALYSIS',
    -- the node type that may WRAP a binding target in this language (js
    -- `parenthesized_expression`): `({body: b} = await x)` is the only way to destructure
    -- into EXISTING bindings, because a statement may not begin with `{`. A bare type test
    -- for it is a language assumption — the name exists in 14 grammars and not in haskell,
    -- ruby or scheme — so the language fence refuses one, correctly.
    binder_paren = 'ANALYSIS',
    string_sinks = 'ANALYSIS',

    -- QUIRKS (quarantine): single-language shims. Rule — each carries a comment
    -- naming its generalization candidate, or it shouldn't be here.
    torn_by_node = 'QUIRKS',     -- node-local tearing after a parse error
    torn_context = 'QUIRKS',     -- C/C++: torn when the def's CONTEXT is damaged (CART-1084)
    toplevel_only = 'QUIRKS', toplevel_parent = 'QUIRKS', is_top = 'QUIRKS',
    block_container = 'QUIRKS',  -- grammar shape → coarse-region container
    -- the FIELD holding a call's argument container, when the grammar does not
    -- call it `arguments`. erlang's `call` node has `args`; without this the
    -- extractor finds no arguments at all and every argv consumer silently
    -- answers about an empty list (CART-0799).
    call_args_field = 'QUIRKS',
    -- grammar node type -> argument KIND ('lit' / 'local'), for languages whose
    -- literals are not spelled the way the generic chain tests for. erlang's
    -- `atom` is a constant and its `var` is a local (CART-0799).
    arg_kinds = 'QUIRKS',
    block_skip = 'QUIRKS', call_skip = 'QUIRKS', call_skip_within = 'QUIRKS',
    skip_call = 'QUIRKS',        -- parse-level call filters (grammar noise)
    -- per-def veto: a captured def that must NOT become a name in the graph, when
    -- soundness depends on something a query cannot test (js: `X.y = function(){}`
    -- where X is a function-local object). Generalization candidate: the same
    -- question exists for lua `t.f = function() end` on a local table, so this
    -- belongs with a shared LOCALITY predicate once a second language needs it.
    skip_def = 'QUIRKS',
    -- the def's NAME NODE when the `functions` query's @name capture landed on the wrong
    -- node: cpp's macro-typed constrained constructor parks its real signature in an ERROR
    -- and exposes the member-init `Base(x)` as the declarator (CART-1090). Generalization
    -- candidate: CART-0435's function_declarator descent in name_text answers the same
    -- question for the older nested shape, and both belong in one "which declarator is
    -- the signature" predicate once a second grammar needs it.
    name_node = 'QUIRKS',
    entry_names = 'QUIRKS',      -- entry points → belongs in L4 project overlay
}

-- INAPPLICABLE: (field, language) pairs where the absence is a DECISION, not a todo.
--
-- The registry above already drew this distinction and drew it in PROSE -- "DECLARED BY
-- LUA ONLY, and that is a choice, not a gap ... Absence means NOT DECLARED, never 'no
-- idiom'". A comment cannot be read by a work-list generator, so every deliberately empty
-- slot reads as an open task forever. This is that paragraph as DATA.
--
-- The reason is REQUIRED and is the whole value: "go is not done" is a todo, "go needs a
-- package NAME cartograph cannot derive" is a decision with a cause a later reader can
-- re-open. A pair with no reason is just an unfilled slot claiming to be a decision.
--
-- IT ENCODES ONLY WHAT THE TREE ALREADY STATES. Nothing here was inferred from a language's
-- properties -- inventing a reason would be authoring, and an unfilled slot is the honest
-- default. A language absent from a field's table is UNFILLED, never "probably fine".
M.INAPPLICABLE = {
    module_scaffold = {
        go = 'a new go file needs a package NAME cartograph cannot derive; it stays a'
            .. ' hazard, right where it was',
        python = 'no epilogue to write: nothing to fill module_scaffold with',
        rust = 'no epilogue to write: nothing to fill module_scaffold with',
    },
}

-- PREREQS: what a language needs that this contract DOES NOT OWN.
--
-- The ladder governs `M.spec.<lang>`. Two capabilities a new language needs live in the
-- ALGEBRA instead, so a spec can fill every rung and the language still cannot be read or
-- scoped by the operators built on it. They are named here because a WORK LIST that omits
-- them is wrong by more than it looks -- and because the contract had zero mentions of
-- either (CART-1021/1022 measured four lua-only fences; the contract governs two).
--
-- NOT SLOTS. They are not fields of a spec and must not be auditable as ones; `M.audit`
-- ignores them by construction. They are a DEPENDENCY LIST for the same work item.
M.PREREQS = {
    { name = 'reader grammar',  where = 'cartograph.algebraread (the donor algebra)',
      test = 'algebraread.read(src, lang) returns a term',
      unlocks = 'transplant, hoau/templates, every operator over terms',
      -- (javascript: `read(src, 'javascript')` returns a term and `cst_print` reproduces the source byte for byte —
      -- checked by CART-1002's experiment and used by boundat's javascript scope tier, CART-2371)
      filled = { lua = true, javascript = true } },
    { name = 'scope mapping',   where = 'the algebra, A.lua_scope_graph or a template table A.SCOPE_TEMPLATES.<lang>',
      test = 'A.lua_scope_graph has a counterpart for this language (javascript: the templates + the `hoisted` region, CART-2371)',
      -- (without it boundat still answers a fresh-name question through its FLOW tier — bound-in-this-function from the
      -- flow layer, coarse, no shadowing — and a write gate that demands the scope tier refuses, CART-1002)
      unlocks = "boundat's scope tier, rename, the alias relation, shadow analysis",
      filled = { lua = true, javascript = true } },
}

--- THE FIELD-LEVEL WORK LIST. `matrix_report` is GROUP-granular -- javascript shows a
--- filled IMPORTS while declaring no `import_line`, because a group has ~15 fields and any
--- one of them fills it. That answers "which capabilities has this language started", never
--- "what is left", so the matrix is a HEADING and this is the CHECKLIST.
---
--- ★★★ AND "REGISTERED BUT NOT DECLARED" IS NOT A GAP, WHICH THE FIRST CUT GOT WRONG.
--- It listed every registered field a spec omits -- and LUA, the reference implementation,
--- came out with 73 of them. Most slots are OPTIONAL by design, so the raw count measures
--- the size of the registry, not the work. ⇒ THE SIGNAL IS PEER PRESSURE: how many OTHER
--- languages declare this field. A field 15 of 18 declare and this one does not is a real
--- gap; a field only lua declares is a lua shape, and its absence is the normal case.
--- `n` rides on every unfilled field and the report ranks by it.
--- @return table per group: { unfilled = { {field, n} ... }, inapplicable = {field -> reason} }
function M.gaps(spec, lang)
    local s = spec[lang]
    if not s then return nil, ('no spec for `%s`'):format(tostring(lang)) end
    -- how many specs declare each field, so an absence can be priced against its peers
    local peers, nlangs = {}, 0
    for l, other in pairs(spec) do
        nlangs = nlangs + 1
        for field in pairs(other) do
            if l ~= lang then peers[field] = (peers[field] or 0) + 1 end
        end
    end
    local out = { nlangs = nlangs }
    for _, g in ipairs(M.GROUPS) do out[g.name] = { unfilled = {}, inapplicable = {} } end
    for field, group in pairs(M.SLOTS) do
        if s[field] == nil then
            local why = (M.INAPPLICABLE[field] or {})[lang]
            local rec = out[group]
            if why then rec.inapplicable[field] = why
            else rec.unfilled[#rec.unfilled + 1] = { field = field, n = peers[field] or 0 } end
        end
    end
    for _, g in ipairs(M.GROUPS) do
        table.sort(out[g.name].unfilled, function (x, y)
            if x.n ~= y.n then return x.n > y.n end
            return x.field < y.field
        end)
    end
    return out
end

--- The work list for ONE language, as report lines: what is missing per rung, what is
--- deliberately absent and why, and the prerequisites this contract does not own.
--- `opts.corpora` is a map `lang -> n` of how many corpora DECLARE that language, supplied
--- by the caller. ⚠ PASSED IN RATHER THAN READ: `tools/corpora.lua` is harness, this file is
--- `lua/`, and a contract that reached into tools/ would invert the dependency. The caller
--- knows the registry; this only knows what to say about it.
function M.gap_report(spec, lang, opts)
    local gaps, why = M.gaps(spec, lang)
    if not gaps then return { 'gap_report: ' .. tostring(why) } end
    local lines = { ('work list for `%s` -- OWED = an unfilled field that at least half of'
        .. ' the other %d specs declare; the count in ()s is how many'):format(lang,
        (gaps.nlangs or 1) - 1), '' }
    for _, g in ipairs(M.GROUPS) do
        local rec = gaps[g.name]
        local nin = 0
        for _ in pairs(rec.inapplicable) do nin = nin + 1 end
        -- ⚠ THE HEADLINE IS THE PEER-BACKED COUNT, not the raw one. A field nobody else
        -- declares is not work this language owes.
        local owed, shown = 0, {}
        for _, u in ipairs(rec.unfilled) do
            if u.n * 2 >= (gaps.nlangs - 1) then
                owed = owed + 1
                if #shown < 8 then shown[#shown + 1] = ('%s(%d)'):format(u.field, u.n) end
            end
        end
        -- the MATRIX's signal, carried here so the work list stands alone: a group the
        -- language fills NOTHING of is a different statement from "owes 2 of 15", and a
        -- reader should not need both reports to see it
        local empty = not (M.audit(spec)[lang] or { filled = {} }).filled[g.name]
        lines[#lines + 1] = ('%-10s %3d owed of %3d unfilled, %d inapplicable%s   (%s)')
            :format(g.name, owed, #rec.unfilled, nin, empty and '  [GROUP EMPTY]' or '', g.unlocks)
        if #shown > 0 then
            lines[#lines + 1] = '             ' .. table.concat(shown, ' ')
                .. (owed > #shown and (' ... +' .. (owed - #shown)) or '')
        end
        for f, r in pairs(rec.inapplicable) do
            lines[#lines + 1] = ('             [not a todo] %s -- %s'):format(f, r)
        end
    end
    -- ★★★ CAN THIS WORK EVER BE CHECKED? A language with no corpus declaring it cannot
    -- run specaudit's capture-firing pass (the "query capture never fired" report), so every
    -- field below would be filled with nothing measuring whether it fires. MEASURED
    -- 2026-09-23: 4 of 18 spec languages -- c, erlang, tsx, typescript -- have no corpus
    -- declaring them, and the ladder shows them fully filled.
    -- ⚠ A WORK LIST THAT CANNOT SAY THIS IS WORSE THAN NONE: it reads as 91 concrete tasks
    -- when the first task is to find something to measure on.
    local ncorp = opts and opts.corpora and opts.corpora[lang]
    lines[#lines + 1] = ''
    if ncorp == nil then
        lines[#lines + 1] = 'CORPUS: not stated by the caller -- pass opts.corpora to have this checked'
    elseif ncorp == 0 then
        lines[#lines + 1] = 'CORPUS: NONE declares this language. Nothing above can be'
            .. ' MEASURED -- specaudit\'s capture-firing pass needs one, so a filled field'
            .. ' here would be unverified. FIND A CORPUS FIRST.'
    else
        lines[#lines + 1] = ('CORPUS: %d declare(s) this language%s'):format(ncorp,
            ncorp == 1 and ' -- one project, so a rate from it is that PROJECT\'s idiom as'
                .. ' much as the language\'s' or '')
    end
    lines[#lines + 1] = ''
    lines[#lines + 1] = 'PREREQUISITES THIS CONTRACT DOES NOT OWN (a filled ladder is not enough):'
    for _, p in ipairs(M.PREREQS) do
        lines[#lines + 1] = ('  %-16s %s   [%s]   unlocks: %s')
            :format(p.name, p.filled[lang] and 'PRESENT' or 'ABSENT', p.where, p.unlocks)
    end
    return lines
end

-- The audit: classify a spec table's fields against the registry. Returns
-- per-language { filled = {group -> true}, slots = {field -> true},
-- unknown = {fields not in the registry} } — unknown ~= {} is a CLOSED-CONTRACT
-- violation (a field the engine reads that this contract doesn't name).
function M.audit(spec)
    local out = {}
    for lang, s in pairs(spec) do
        local rec = { filled = {}, slots = {}, unknown = {} }
        for field in pairs(s) do
            -- skip `_`-prefixed keys: runtime memoization caches (e.g.
            -- spec._defs_query, lazily compiled at extract) — implementation
            -- detail, NOT authored contract claims. The closed contract governs
            -- authored fields only.
            if field:sub(1, 1) ~= '_' then
                local g = M.SLOTS[field]
                if g then
                    rec.slots[field] = true
                    rec.filled[g] = true
                else
                    rec.unknown[#rec.unknown + 1] = field
                end
            end
        end
        table.sort(rec.unknown)
        out[lang] = rec
    end
    return out
end

-- The CAPABILITY MATRIX as report lines: language × capability group, ● filled
-- / · empty. The measurable "N cheap front-ends" surface + a closed-contract
-- tripwire (any unknown field is flagged loudly).
function M.matrix_report(spec)
    local audit = M.audit(spec)
    local langs = {}
    for l in pairs(audit) do langs[#langs + 1] = l end
    table.sort(langs)
    local hdr = { ('%-12s'):format('language') }
    for _, g in ipairs(M.GROUPS) do hdr[#hdr + 1] = ('%-10s'):format(g.name) end
    local lines = { 'spec capability matrix — group filled (● / ·):', '',
        table.concat(hdr, ' ') }
    local anyunknown = {}
    for _, l in ipairs(langs) do
        local rec = audit[l]
        local row = { ('%-12s'):format(l) }
        for _, g in ipairs(M.GROUPS) do
            row[#row + 1] = ('%-10s'):format(rec.filled[g.name] and '●' or '·')
        end
        lines[#lines + 1] = table.concat(row, ' ')
        if #rec.unknown > 0 then
            anyunknown[#anyunknown + 1] = ('  %s: %s'):format(l,
                table.concat(rec.unknown, ', '))
        end
    end
    if #anyunknown > 0 then
        lines[#lines + 1] = ''
        lines[#lines + 1] = 'UNREGISTERED FIELDS (closed-contract violation — register or quarantine):'
        for _, l in ipairs(anyunknown) do lines[#lines + 1] = l end
    end
    return lines
end

return M
