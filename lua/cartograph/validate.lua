-- The schema validator: the closed schema as an executable registry.
-- Every field a provider may put on a node/edge/call is enumerated HERE;
-- growing the schema means growing these tables in the same commit — the
-- gate turns red on silent drift (the tokens provider grew four fields
-- and capabilities.calls='aggregated' with nothing structural saying
-- "approved"; this is the structural thing). The allowlists were built
-- EMPIRICALLY from a 17-corpus field inventory (2026-07-10), not from
-- recollection — they double as the CSR fold's column inventory.

local M = {}

local callrec = require 'cartograph.callrec'

M.NODE_KINDS = { module = true, ['function'] = true, method = true,
    var = true, region = true,
    external = true, -- a minted stdlib symbol (no local def; file = 'zig-std')
    field = true } -- instance state on the write axis: one per (file, class, field) a method reads or writes through
                   -- its receiver, the target of `use` edges (CART-1575); no `var`, so module-variable censuses skip it
M.EDGE_KINDS = { ref = true, import = true, use = true, reg = true,
    inst = true } -- an INSTANCE node -> the factory def whose call made it (lua `M.load = memo { … }`, CART-1115)

M.NODE_FIELDS = {
    ty = true, -- a var's DECLARED type, as written (spec.decl_type: c / cpp / go / rust; CART-0696)
    tcls = true, tptr = true, -- a c / cpp module var's CLASS and pointer depth (spec.decl_class): global receivers (CART-2119)
    ptypes = true, -- a function's parameters' declared types, aligned with params ('' = none written; CART-0696)
    -- identity + location (required set checked separately)
    id = true, name = true, kind = true, file = true, range = true,
    order = true,
    -- extraction facts
    params = true, locals = true, arrow = true, vfn = true, torn = true, decl = true, macro = true, cbarg = true,
    inst = true, -- an INSTANCE node's factory call: { callee, call = span, args = { span … } } (CART-1115)
    reexp = true, -- (lua module node) its RE-EXPORTS `MT.k = A.j`: { tbl = MT, m = { k = { recv = A, member = j, n, rk } } } (CART-1149)
    lazyg = true, mcall = true, -- (lua module node) a GLOBAL lazy namespace { name, prefix }; the module's __call position (CART-1619)
    globals = true, -- (php) the names a function declares `global` (spec.fn_globals, CART-1903)
    mfld = true, -- (lua module node) the members its module table holds, any value (spec.module_fields, CART-1888)
    variadic = true, -- a varargs def: params are the fixed prefix (CART-0676)
    unparsed = true, df = true, flow = true, data = true, ctype = true, ret = true,
    noparser = true, -- an unparsed module whose language has NO PARSER on the host: the language (CART-2131)
    retclass = true, -- generic Class<T> return: arg index binding the return var
    retmod = true, retcall = true, -- what it returns where that is a module: a file, or the returning call's callee range (CART-1406)
    basis = true, -- a BASIS table it fills from a parameter: { key, var, p, keys } (CART-2158)
    flocal = true,   -- C/C++: file-local by linkage (static, a source-file macro), CART-1081
    fnlocal = true,  -- js/ts: a FUNCTION-LOCAL binding whose value never escapes its file: confined, CART-2311
    vext = true,     -- a C / C++ var minted from an `extern` declaration with no initializer: the definition's own name (CART-2224)
    vlocal = true,   -- a module VAR visible in its file only (lua `local`): never a cross-file use target, CART-1473
    clink = true,    -- C/C++: declared inside extern "C" (the C/C++ join bridge, CART-1079)
    retflow = true,  -- type-variable return: the return expressions as type terms (java_ret_flow, CART-1077)
    cpath = true,    -- the dotted NESTED-CLASS path of a java method's class (spec.def_path, CART-1077)
    nsp = true,      -- a C++ def's enclosing NAMESPACE path, '' at global scope (spec.def_namespace, CART-2148; undeclared until CART-2219); a Forth def's WORDLIST (CART-2181)
    immediate = true, -- a Forth def marked IMMEDIATE: it runs while a body compiles (the search-order walk, CART-2181)
    abody = true,    -- the innermost anonymous / enum-constant class body around a def: { sl, sc, el, ec } (CART-2124)
    incl = true,     -- an INCLUDER by its body (php): { i = parameter, pre | ptail } (spec.def_includes, CART-2126)
    entry = true, exported = true, effects = true, apertures = true, mtab = true, mlit = true, nsal = true, drk = true, -- (mtab: a module node's exported table; mlit: its `return { k = f }` export map, CART-2141; drk: a dotted def's root binder, CART-1715)
    annos = true,   -- (CART-0722) registration-CANDIDATE marks: annotation names
                    -- on this def that no supplied list claims. Carried, not
                    -- decided — the reader that would speak for them is in
                    -- another file, so store.ingest joins them against
                    -- data.regobs.
    regfrom = true, -- (CART-0722) the OBSERVED half of `registered`, DERIVED at
                    -- ingest: the file that reads one of this def's annotations
                    -- by reflection AND invokes reflectively. A witness a reader
                    -- can open, which is what a bare boolean could never be.
    registered = true, -- (CART-0703) a framework INVOKES this member: the
                       -- liveness half of what `cbarg` used to conflate with
                       -- referenced-as-data. Registered HERE and not later,
                       -- because CART-0717 is what happens when a minted node
                       -- field never reaches this closed schema.
    escapes = true, -- (v109) CONFINEMENT, only with exported == false: is the name
                    -- mentioned in a value position in its own file? false = the
                    -- value provably never left, so a cross-file name match into it
                    -- is refused (CART-0230)
    pw = true, -- param-write fact: sorted indexes of OWN params this fn
               -- writes through (lua/js reference semantics; ~ to own params)
    sw = true, -- (lua) stores through a CAPTURED or ALIASED name: sorted 'var\31name\31field' /
               -- 'cap\31owner row:col|chunk\31name\31param index' (CART-1693)
    top = true, -- unconditional module-load def (lua): a load-order sibling for
                -- the reassignment-override resolver (resolve_reassign, v56)
    stmtrun = true, -- (region only, v107) a run of TOP-LEVEL STATEMENTS, as against
                    -- a CONTAINER region (a vue/svelte `template`). Only these own
                    -- module-level code, so only these can be the `from` of a call
                    -- made outside any function. The mark keeps extract's region
                    -- index identical to relink's, which rebuilds from node_index
                    -- and would otherwise pick up container regions — a
                    -- parallel-vs-sequential split the graph gate caught.
    synth = true, -- a synthetic def emitted from a DSL call (ruby attr_*),
                  -- no `def` keyword in the source
    ovl = true, -- a synthetic OVERLOAD: a real def of the same name does not shadow it (a java record's implicit canonical
                -- constructor beside a declared one, CART-2070)
    altkeys = true, -- extra EXACT resolver keys for one def (zig value-receiver
                    -- dual-key, v83): persisted so the parallel/rebuild resolver
                    -- (M.relink) re-derives the same keys the live-tree
                    -- alt_keys hook produced at extraction
    -- token provider (stack languages)
    effect = true, derived = true, echeck = true,
    -- ★ POST-PASS DOMAIN TAGS (registered 2026-10-02, CART-1312): the infrastructure and contract passes minted these
    -- for months and nothing validated a post-pass graph, so 551 node-field violations stood unseen on microservices-demo.
    -- Each is a TAG naming which pass minted the node and what it is there — never a new node KIND (the kinds stay six).
    k8 = true,  -- k8s.lua: 'manifest' (a module: one manifest file) | 'object' (a region: one object in it)
    tf = true,  -- terraform.lua: a terraform file's module node
    hf = true,  -- helmfile.lua: a helmfile / values file's module node
    hv = true,  -- helmgraph.lua: 'key' (a var: one values.yaml key path) | 'values' | 'template' (their module nodes)
    pb = true,  -- proto.lua: 'service' | 'rpc' | 'message' | 'enum' …
    pkg = true, qname = true, service = true, wire = true, req = true, resp = true, -- proto.lua: an rpc's package, qualified
                -- name, service, WIRE path (`/pkg.Svc/Method`, the join key) and request / response message
    -- ★★★ WHERE THIS FACT CAME FROM (CART-0887). The charter demands it in prose —
    -- "A reified fact must say how it came to be. Observed, derived, or supplied" —
    -- and until now the schema could not carry it, so the manual had to say of
    -- accessor reads that they are "shown, never minted as edges — the graph has
    -- nowhere to record where an edge came from yet, and an edge that cannot say
    -- would launder one kind of claim as the other".
    -- ⚠ NOT `prov` (CALL_FIELDS.prov is the resolution STAGE that landed c.to) and
    -- NOT `derived` (taken above by the token provider). `origin` is the word
    -- templates.lua already uses for the same concept.
    -- ★★ AND `via` IS NOT DECORATION — IT IS THE SECOND AXIS. characterize.lua
    -- learned this from a shipped bug and states it at its TIER_RANK: "THE CHANNEL
    -- RECORDS HOW, THE TIER RECORDS HOW STRONG, and they are separate fields for
    -- exactly this reason". A value observed by running against a declared fake
    -- shipped as `measured` when it was a `claim`. `origin` is the strength; `via`
    -- names the channel and the producer, and is REQUIRED whenever origin is not
    -- `observed` — a derived fact that cannot say what derived it is the laundering
    -- the manual warned about, wearing the new field.
    origin = true, via = true,
    external = true, -- a MINTED external symbol (stdlib): no local def, file is
                     -- the synthetic profile scheme (`zig-std`) — the target of a
                     -- stdlib-tier resolution ([[cartograph-stdlib-profile]])
    -- folded df slice (df.fold — post-ingest / extract-end / worker-fold): _df = the
    -- columnar store ref, _df0/_dfn = stmt slice, _dfi0/_dfin = inputs slice. Replaces
    -- the raw `df` record on a folded node (the `df`/`flow` raw fields above stay allowed
    -- for un-ingested / refresh nodes — dual-mode).
    _df = true, _df0 = true, _dfn = true, _dfi0 = true, _dfin = true,
    -- folded flow slice (flow.fold, same lifecycle): _flow = store ref, _flow0/_flown =
    -- row slice, _flowp0/_flowpn = params slice.
    _flow = true, _flow0 = true, _flown = true, _flowp0 = true, _flowpn = true,
    dtrunc = true, -- (CART-2339) a var's literal data was cut at LIT_ITEMS: not a complete roster (dispatchtab reads it open)
    rtpatch = true, -- (CART-1888) a runtime patch into a foreign metatable (spec.def_patch): a witness in the name indexes, never a foreign call's target (M._patch_gate)
    override = true, -- (CART-0616) the monkey-patch fence: a def that overrides a member its own imported module
                     -- declares, kept OUT of the name indexes and marked here — a finding, not a secret (CART-0717)
    anon = true,     -- (CART-1490) an anonymous fn (callback, returned closure `X#ret`): never a call target by name,
                     -- so relink's index leaves it out as link does (CART-0717)
}
--- The three strengths the charter names. A fact carrying none of these is
--- `observed` by default — the parse said so, and the file is re-readable.
--- ★ Anything else MUST carry `via`: see the note on NODE_FIELDS.origin.
M.ORIGINS = { observed = true, derived = true, supplied = true }

--- ★★ THE FIELD IS ONLY WORTH HAVING IF IT CAN BE WRONG. Two checks, and the
--- second is the one that carries the charter's meaning:
---   · an `origin` outside the three is a typo that would silently read as "some
---     other kind of fact" to every consumer;
---   · a NON-OBSERVED fact with NO `via` is exactly the laundering this field was
---     added to prevent — "derived" with nothing saying by what is indistinguishable
---     from "the parse said so" the moment anyone reads it.
--- ⚠ `observed` MAY omit `via`: the channel is the parse and the file is the
--- witness, which is the one case where the source needs no naming.
local function origin_ok(rec, what, flag)
    local o = rec.origin
    if o == nil then return end
    if not M.ORIGINS[o] then
        flag(what .. '-origin', ('%s on %s'):format(tostring(o), tostring(rec.id or '?')))
    elseif o ~= 'observed' and (rec.via == nil or rec.via == '') then
        flag(what .. '-origin-via', ('%s is %s with no via'):format(
            tostring(rec.id or '?'), tostring(o)))
    end
end

M.EDGE_FIELDS = {
    from = true, to = true, kind = true, at = true, atn = true,
    args = true, -- an `inst` edge's argument spans, in order (CART-1115)
    inferred = true, self = true,
    -- see NODE_FIELDS.origin: the strength, and `via` the channel that produced it.
    -- ⚠ THESE ARE A DIFFERENT AXIS FROM THE TRUST TIERS BELOW, and the tiers already
    -- mix two things: `tinf` is a METHOD, `proven`/`xlang` an ORACLE, and `conf`
    -- ("runtime-confirmed, session-live overlay") is a CHANNEL filed among strengths.
    -- `origin`/`via` are registered here saying which axis they are on, so they do
    -- not become the fifth thing under one comment.
    origin = true, via = true,
    -- trust tiers: type-inferred (graph-VM), oracle proven/xlang,
    -- runtime-confirmed (session-live overlay, self://loaded / MCP)
    tinf = true, proven = true, xlang = true, conf = true,
    conv = true, -- (CART-2326) the generator / loader CONVENTION a lower-rung (inferred) edge rests on, named
    -- (CART-0610 / CART-1925) a person PINNED this pair (config.pins) — `decl`, read by ladder's `declared` rung, had never
    -- been registered, so every pinned graph failed validation; `declonly`: the pin is the edge's ONLY evidence (xlang
    -- made it for the pin and nothing else joined it), what a finding's supplied premise is judged by
    decl = true, declonly = true,
    encl = true, -- (CART-2319) a ref from an enclosing function / region to an anonymous callable it lexically holds
    cond = true, -- (CART-2383) a `reg` edge via = 'callback' whose every site is an if: / unless: CONDITION symbol
    xdisc = true, -- (CART-0725) minted by a DISCOVERED registry binding: a key match that is itself a hypothesis,
                  -- so the edge stays `inferred` and never claims `xlang`
    stdlib = true, -- stdlib tier: resolved to a minted external std node via an
                   -- alias binding / env profile ([[cartograph-stdlib-profile]])
    bind = true, -- import edges: the local name the import binds (v8);
                 -- absent from the 17-corpus inventory until SE exercised it
    members = true, -- import edges: { local = member } a named / destructuring import binds (CART-0419)
    sideeffect = true, -- import edges: required for effect, no binding
    bk = true, -- import edges: the binder key (M._root_key's) of the name it binds — module_alias matches a call's crk (CART-2157)
    -- import edges, from spec.import_kinds (CART-0510). TRI-STATE, and the
    -- absence is load-bearing: nil = this language's syntax does not
    -- discriminate, NOT "once". `once=false` is a positive fact (the verb
    -- re-executes), which is what makes a set-once claim about a var inside a
    -- multiply-included file unsound.
    once = true, -- does a second execution re-run the target?
    soft = true, -- is failure non-fatal (so the include is CONDITIONAL)?
    site = true, -- 'file' | 'fn': php `include` inside a function body binds the
                 -- target's file-scope vars as that function's LOCALS, so the
                 -- same library text has different variable semantics per site
    rw = true, -- the write axis (use edges): 1 read / 2 write / 3 both
    gw = true, -- guard chain of the writes: 1 some-unguarded / 2 all-guarded
               -- / 3 all-set-once (absence-guarded: commutative)
    gp = true, -- param predicate: ALL writes fire only when param |gp| is
               -- truthy (gp>0) / falsy (gp<0) — dischargeable per call site
               -- against argv literals (skip direction only)
    flds = true, -- per-field facts: field -> packed rw + gw*4 ('' = whole-var)
    -- ★ POST-PASS DOMAIN TAGS on `use` edges (see NODE_FIELDS: same pass, same registration)
    k8 = true,      -- k8s.lua: 'selects' | 'references' | 'probes' | 'deploys' | 'declares'
    kpath = true,   -- k8s.lua: the referencing field's API path (`spec.template.spec.serviceAccountName`)
    hf = true, release = true, -- helmfile.lua: 'values' (a release layers a values file), and which release
    hv = true,      -- helmgraph.lua: 'reads' (a template reads a values key, sited at each read)
    tf = true, module = true,  -- terraform.lua: 'module' (a module call reads its source), and the module's name
}
M.CALL_FIELDS = {
    callee = true, full = true, file = true, line = true, at = true,
    fn = true, to = true, refused = true, inferred = true, args = true,
    argv = true, method = true, top = true, dynamic = true,
    ext = true, -- call DISPOSITION {disp,why}: the resolver's tagged EXTERNAL/
    -- NOISE outcome for a callee outside the graph, formerly a silent nil
    -- ([[cartograph-graph-improvements]] #1)
    indirect = true, traced = true, strarg = true, hedge = true,
    rt = true, n = true, tinf = true, -- type-inferred tier (graph-VM)
    occ = true, -- an AGGREGATED record's every occurrence, flat line, col, … (token provider, CART-2185)
    why = true, -- (token provider, CART-2181) why the Forth search order bound nothing: not-visible / order-unknown;
    -- and on a record the OLD rules made: unwalked / roots-disagree / order-unknown / forth-resident (Forth searched,
    -- the order missed a corpus word that may be the host's)
    vis = true, -- ...and where: { st = 'i' | 'c' (interpret / compile state), holders = wordlists holding it, order }
    assume = true, -- the DEFAULT decision a verdict rests on: 'order-neutral' (D2) / 'forth-resident' (CART-2234 marker)
    rtfull = true, -- c.full was SYNTHESIZED by the return-type rounds (not
    -- lexical): the parallel audit nulls it with the resolution it rode

    registry = true, -- string-keyed registry (stage 3): the node id this
    -- retrieval (LibStub("X")/:GetModule("Y")) resolves to (the registered table)
    qualifier = true, -- @Qualifier bean name (interface→impl narrowing)
    qcls = true, -- the class as written a qualified key names (php's class veto, CART-0735)
    cpath = true, -- the nested-class path of the class the key names (java spec.call_path): the same-file path pick (CART-1077)
    rfld = true, -- a FIELD receiver (cpp): owner class \31 field \31 operator — typed via data.fieldtypes (CART-2112)
    rcls = true, -- the receiver's declared / enclosing CLASS (cpp spec.recv_class): the `recv` pass's key (CART-2111)
    qhow = true, -- qualify_call's MECHANISM: binder / self / super / ctor / written — prov `recv` vs `base` (CART-0695)
    escalated = true, -- escalation-on-hedge: oracle-tried, still ~ (anti-thrash)
    bare = true, -- a bare no-paren call surfaced by scan_bare_calls (ruby)
    superx = true, -- ruby `super`: {cls,member,sing} → ancestor's method (R4)
    recv = true, -- identifier-receiver local name (`x.foo`): additive ctor-typing (R5)
    recvroot = true, -- leftmost id of a DEEP receiver chain (`std.mem.eql` → "std"):
                     -- the std-alias disposition keys it (stdlib-profile deep-chain rung)
    recvpath = true, -- full receiver chain text (`std.mem.eql` → "std.mem"): the
                     -- mint pass reconstructs the canonical std path from it
    stdpath = true,  -- the reconstructed canonical std symbol (`std.mem.eql`): the
                     -- mint pass keys the external node by it (stdlib resolution)
    chainty = true, -- multi-level chain `root.Type.method()`: the PascalCase
                    -- penultimate segment (the method's TYPE), for the additive
                    -- chain post-pass (resolve_chain_type, zig v84)
    chainroot = true, -- instance chain `root.field.method()`: the root's TYPE
    chainfield = true, -- ...and the field name — resolve_field_chain looks the
                       -- field's type up in data.fieldtypes (zig v85)
    conf = true, -- runtime-confirmed tier (session-live overlay)
    pin = true, -- a config pin named this call's target (xlang's pin loop): the SITE is supplied, whatever its edge's rung (CART-2270)
    prov = true, -- resolution PROVENANCE: which stage landed c.to ('base' /
                 -- <pass name> / 'stdlib') — the by_prov axis ([[cartograph-
                 -- provenance-surfacing]]); stamped by run_resolve_passes
    _av = true, _av0 = true, _avn = true, -- folded argv slice (post-ingest)
    cb = true, cbe = true, -- a bare callee's BOUND value: its binder's declaration rows (CART-1602)
    cba = true, -- a bare callee bound to a same-name FIELD alias: its by-name edge is inferred (CART-1715)
    cfree = true, -- a bare callee with NO binder in any enclosing scope: never a lexical local (CART-2128)
    cin = true, -- a bare callee bound in an INNER scope (block / function), not the file's outermost (CART-2146)
    rmod = true, rcall = true, -- the receiver's module: a file, or the callee range of the call producing it (CART-1406)
    aval = true, -- argument index -> 'f:<module file>' | 'c:<callee range>' | 'p:<param index>': what it holds (CART-2158)
    crk = true, -- a dotted callee's ROOT binder key: matched against the def's drk (CART-1715)
    gp = true, -- the call runs only under a param predicate (±param index): effects discharge it per call site
               -- (CART-1567, registered by CART-0717)
}

local SAMPLES = 5 -- violations kept per rule

--- STAMP A GRAPH THAT PREDATES THE BASE DECLARATION, ONCE (CART-2086). Explicit and REPORTED: returns the sentence the
--- caller must show (nil when the graph already declares one). `origin` says where the graph came from, so the report
--- names it. The stamp is an ASSUMPTION — that the producer stored at.BASE, as every cartograph producer does — and
--- `data.pos_base_stamped` keeps it on the graph so nothing later mistakes it for a declaration.
function M.stamp_base(data, origin)
    if type(data) ~= 'table' or type(data.pos_base) == 'table' then return nil end
    local B = require('cartograph.at').BASE
    data.pos_base = { line = B.line, col = B.col, unit = B.unit }
    data.pos_base_stamped = { origin = origin or '?', assumed = true }
    return ('position base STAMPED on a graph from %s that declared none: assumed {line=%d, col=%d, unit=%s} (cartograph storage); if its producer used another base, its positions are wrong'):format(
        tostring(origin or '?'), B.line, B.col, B.unit)
end

--- Validate a neutral-schema data table. Returns a report:
---   { ok = bool, checked = {nodes=,edges=,calls=},
---     violations = { rule -> { n = count, sites = {msg,...} } } }
function M.check(data)
    local v = {}
    local function flag(rule, msg)
        local r = v[rule]
        if not r then r = { n = 0, sites = {} }; v[rule] = r end
        r.n = r.n + 1
        if #r.sites < SAMPLES then r.sites[#r.sites + 1] = msg end
    end
    local function ranged(r)
        return type(r) == 'table'
            and type(r.start) == 'table' and type(r['end']) == 'table'
            and type(r.start.line) == 'number'
            and type(r.start.char) == 'number'
            and type(r['end'].line) == 'number'
            and type(r['end'].char) == 'number'
            and r.start.line <= r['end'].line
    end

    -- ★ THE GRAPH DECLARES ITS POSITION BASE (CART-2086, user decision 2026-11-15): a graph without `pos_base`, or
    -- with one that is not at.BASE, is REJECTED — its ranges' numbers mean nothing without it. A graph that predates
    -- the declaration is stamped ONCE, explicitly and reported (M.stamp_base), never guessed silently.
    do
        local B, pb = require('cartograph.at').BASE, data.pos_base
        if type(pb) ~= 'table' then
            flag('pos_base', 'the graph declares no position base (data.pos_base); stamp it explicitly with validate.stamp_base')
        elseif pb.line ~= B.line or pb.col ~= B.col or pb.unit ~= B.unit then
            flag('pos_base', ('the graph declares base {line=%s, col=%s, unit=%s}, storage is {line=%d, col=%d, unit=%s}'):format(
                tostring(pb.line), tostring(pb.col), tostring(pb.unit), B.line, B.col, B.unit))
        end
    end

    local ids = {}
    for _, n in ipairs(data.nodes or {}) do
        if type(n.id) ~= 'string' or type(n.name) ~= 'string'
            or type(n.file) ~= 'string' or type(n.order) ~= 'number' then
            flag('node-required', tostring(n.id))
        elseif ids[n.id] then
            flag('node-dup-id', n.id)
        else
            ids[n.id] = true
        end
        if not M.NODE_KINDS[n.kind] then
            flag('node-kind', ('%s: %s'):format(tostring(n.id), tostring(n.kind)))
        end
        if not ranged(n.range) then
            flag('node-range', tostring(n.id))
        end
        for k in pairs(n) do
            if not M.NODE_FIELDS[k] then
                flag('node-field', ('%s on %s'):format(k, tostring(n.id)))
            end
        end
        origin_ok(n, 'node', flag)
    end

    local function endpoint(id)
        -- a valid endpoint is a known node id; module ids ARE file paths,
        -- so file-shaped endpoints resolve through their module node
        return ids[id] ~= nil
    end
    for _, e in ipairs(data.edges or {}) do
        if not M.EDGE_KINDS[e.kind] then
            flag('edge-kind', tostring(e.kind))
        end
        if type(e.from) ~= 'string' or not endpoint(e.from) then
            flag('edge-dangling-from', ('%s -> %s'):format(
                tostring(e.from), tostring(e.to)))
        end
        if type(e.to) ~= 'string' or not endpoint(e.to) then
            flag('edge-dangling-to', ('%s -> %s'):format(
                tostring(e.from), tostring(e.to)))
        end
        if e.at ~= nil then
            for _, a in ipairs(e.at) do
                if not ranged(a) then
                    flag('edge-at', ('%s -> %s'):format(
                        tostring(e.from), tostring(e.to)))
                    break
                end
            end
            if e.atn and e.atn < #e.at then
                flag('edge-atn', ('%s -> %s: atn %d < #at %d'):format(
                    tostring(e.from), tostring(e.to), e.atn, #e.at))
            end
        end
        for k in pairs(e) do
            if not M.EDGE_FIELDS[k] then
                flag('edge-field', ('%s on %s -> %s'):format(
                    k, tostring(e.from), tostring(e.to)))
            end
        end
    end

    for _, c in ipairs(data.calls or {}) do
        if type(c.callee) ~= 'string' and type(c.full) ~= 'string' then
            flag('call-callee', ('%s:%s'):format(
                tostring(c.file), tostring(c.line)))
        end
        if type(c.file) ~= 'string' or type(c.line) ~= 'number' then
            flag('call-site', tostring(c.callee))
        end
        if c.refused ~= nil and type(c.refused.rule) ~= 'string' then
            flag('call-refusal-rule', ('%s @ %s:%s'):format(
                tostring(c.callee), tostring(c.file), tostring(c.line)))
        end
        if c.to ~= nil and not ids[c.to] then
            flag('call-dangling-to', ('%s -> %s'):format(
                tostring(c.callee), tostring(c.to)))
        end
        -- the field-whitelist check iterates the materialized record: pairs()
        -- over a callcols proxy row sees no fields (they live in columns), so
        -- ask the seam for the full field set (a shallow copy when records).
        for k in pairs(callrec.record(c)) do
            if not M.CALL_FIELDS[k] then
                flag('call-field', ('%s on %s'):format(k, tostring(c.callee)))
            end
        end
    end

    local ok = next(v) == nil
    return { ok = ok, violations = v,
        checked = { nodes = #(data.nodes or {}),
            edges = #(data.edges or {}), calls = #(data.calls or {}) } }
end

--- Render a report for the gate: one line when clean, samples when not.
function M.report(r)
    if r.ok then
        return ('schema: OK (%d nodes, %d edges, %d calls validated)')
            :format(r.checked.nodes, r.checked.edges, r.checked.calls)
    end
    local out = { 'schema: VIOLATIONS' }
    local rules = {}
    for rule in pairs(r.violations) do rules[#rules + 1] = rule end
    table.sort(rules)
    for _, rule in ipairs(rules) do
        local rec = r.violations[rule]
        out[#out + 1] = ('  %s ×%d'):format(rule, rec.n)
        for _, s in ipairs(rec.sites) do
            out[#out + 1] = '    ' .. s
        end
    end
    return table.concat(out, '\n')
end

return M
