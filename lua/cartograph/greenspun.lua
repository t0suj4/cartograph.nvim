-- Greenspun's tenth rule, as a detector (pure, over the neutral schema):
-- "any sufficiently complicated program contains an ad hoc, informally-
-- specified, bug-ridden, slow implementation of half of Common Lisp."
-- The halves it finds here:
--
--   REGISTRIES   a verb called many times with a string KEY and a CALLABLE —
--                an ad-hoc symbol table (add_action, register_listener,
--                RegisterMessageCallback). Verbs whose literal keys overlap a
--                registry's keys are its DISPATCH side (do_action). Found
--                pairs are proposed as xlang bindings: the hand-written
--                per-project binding config becomes discoverable structure.
--   DISPATCH TABLES  literal data tables whose values name functions —
--                an ad-hoc funcall table (FSM callback specs, handler maps).
--   EVAL         the last resort (eval/load/dlsym): the interpreter itself.
--
-- Heuristics guard against printf-shaped false positives: an export verb
-- must carry a callable argument; an import verb must share keys with an
-- export. Everything reported is countable and jumpable, not vibes.
--
-- ── SUGGESTIVE, NOT AUTHORITATIVE (user, 2026-08-01) ─────────────────────────
-- "The greenspun analyzer is supposed to be suggestive, not authoritative. User
-- would make it authoritative by supplying it with a template."
--
-- So a finding here is a PROPOSAL, and the path to a verdict is the user DECLARING
-- the idiom rather than this file guessing it better. That mechanism is designed and
-- unbuilt — see [[cartograph-parametric-templates]] (segments + holes, with
-- substitute/match/anti-unify) and [[cartograph-surface-abstraction]]
-- ("USER-DECLARED TEMPLATES supply a substrate's missing idiom"). It is missing by
-- DESIGN SEQUENCE, not by oversight.
--
-- WHAT THAT MEANS FOR A COUNT, because it cost something once: this rule finds MORE
-- when a language's expressions become visible for the first time. Adding java's
-- `field_access` doubled registry-audit 6 -> 12 (expr.lua's java note), and that was
-- read as evidence the grammar work was harmful. It is not — it is a suggestive
-- analyzer with more to look at. A rising count here is NOISE to be triaged or
-- resolved by a template; it is never a soundness signal, and it must not gate a
-- build. That is why lint.lua declares this rule `disposition = 'suggestive'`.

local M = {}

local argv = require 'cartograph.argv'
local df = require 'cartograph.df'
local atr = require 'cartograph.at'
local callrec = require 'cartograph.callrec'
local callcols = require 'cartograph.callcols'

--- Project definitions that REIMPLEMENT one of the environment's own registry
--- idioms (CART-0226). `templates` comes from the active profile — derived from the
--- declared API signatures, so the idiom is KNOWN rather than guessed.
---
--- THIS IS THE RULE'S NAMESAKE, finally statable. Everything else in this file infers
--- "that looks like an ad-hoc registry" from call sites; with the platform's own idioms
--- declared, a project definition carrying the SAME verb name is an ad-hoc
--- implementation of a facility the environment already provides, and we can say which
--- facility.
---
--- MEASURED on Von-Neumann: k-lib.lua builds `local script = {}` and gives it
--- `on_event`, `on_nth_tick` and `on_init` that stash handlers in its own tables, with
--- `register_object` handing the tables out — a hand-rolled event system beside the
--- platform's. It is also why the stage axis skips 33 `script.*` call sites there: they
--- resolve to these definitions, not to the environment.
---
--- DISPOSITION IS `annotation`, NOT A DEFECT, and the reason is in that same example: a
--- library providing its own event layer is a deliberate abstraction, not a bug. What a
--- reader needs is the FACT — `script` here is not the platform's `script`. Promoting
--- this to a defect would need the DELEGATE-vs-REPLACE distinction (does the shadow
--- call through to the real idiom, or supplant it?), which needs the shadow's body
--- analysed and is deliberately not attempted here.
function M.idiom_shadows(data, templates)
    local by_verb = {}
    for _, t in ipairs(templates or {}) do by_verb[t.verb] = t end
    if next(by_verb) == nil then return {} end
    local out = {}
    for _, n in ipairs(data.nodes or {}) do
        if (n.kind == 'function' or n.kind == 'method') and n.name then
            local t = by_verb[n.name]
            if t then
                -- through atr, never n.range raw: the range is FOLDED to an index in
                -- the store (a number), so reading .start.line direct crashes on any
                -- ingested graph — the same class the seam-guard exists for
                out[#out + 1] = { file = n.file,
                    line = (n.range and atr.sl(n.range) or 0) + 1,
                    message = ("'%s' reimplements this environment's own %s idiom"
                        .. " — the platform provides it, so a reader must not assume"
                        .. " this name means the platform's"):format(n.name, t.kind) }
            end
        end
    end
    return out
end

local EVAL_VERBS = {
    eval = true, exec = true, load = true, loadstring = true, dofile = true,
    create_function = true, Function = true, dlsym = true,
}

local function fn_names(data)
    local names = {}
    for _, n in ipairs(data.nodes) do
        if n.kind == 'function' or n.kind == 'method' then
            names[n.name] = true
            local tail = n.name:match('([%w_]+)$')
            if tail then names[tail] = true end
        end
    end
    return names
end

-- ★ WHICH FUNCTIONS A BARE LOCAL NAME CAN REACH FROM A FILE (CART-1476): those defined IN that file, and the
-- EXPORTED ones anywhere. A local variable named like some function NESTED in another file names nothing there —
-- stampcache.lua's `ffi.istype('uint64_t', v)` (v a value) read as a registration because helmprov.lua has a nested
-- helper `v`, and `ffi.typeof(...)` then linked to it as this "registry's" lookup. -> reaches(file, name)
local function local_reach(data)
    local exported, by_file = {}, {}
    for _, n in ipairs(data.nodes) do
        if (n.kind == 'function' or n.kind == 'method') and n.name then
            local tail = n.name:match('([%w_]+)$')
            local f = by_file[n.file or '']
            if not f then f = {}; by_file[n.file or ''] = f end
            f[n.name] = true
            if tail then f[tail] = true end
            if n.exported ~= false then
                exported[n.name] = true
                if tail then exported[tail] = true end
            end
        end
    end
    return function (file, name) return exported[name] or (by_file[file or ''] or {})[name] or false end
end

-- the bounded edit distance lives in cartograph.near (one copy for every did-you-mean)
local editdist = require('cartograph.near').dist

-- a set's SMALLEST key: the example a finding quotes (`next` answered in pairs order, so two runs over one tree
-- quoted different keys, CART-1561)
local function first_key(t)
    local best
    for k in pairs(t or {}) do if best == nil or tostring(k) < tostring(best) then best = k end end
    return best
end

local function nearest(key, set)
    local cap = #key >= 5 and 2 or 1
    local best, bestd
    for k in pairs(set) do
        if k ~= key then
            local d = editdist(key, k, cap)
            -- (equal distances: the SMALLEST key — pairs order made the suggestion differ run to run, CART-1561)
            if d <= cap and (not bestd or d < bestd or (d == bestd and k < best)) then best, bestd = k, d end
        end
    end
    return best
end

M._nearest, M._first_key = nearest, first_key -- (for the spec: both are canonical, CART-1561)

-- logical arg positions where most sites carry a nonempty literal;
-- first return = the most-covered one, second = all candidates
local function key_positions(calls, coverage)
    coverage = coverage or 0.6
    local counts, total = {}, 0
    for _, c in ipairs(calls) do
        total = total + 1
        for i = 1, argv.n(c) do
            local a = argv.str(c, i)
            local li = i - (c.method and 1 or 0)
            if li >= 1 and a ~= '' then counts[li] = (counts[li] or 0) + 1 end
        end
    end
    local best, bestn, all = nil, nil, {}
    for i, n in pairs(counts) do
        if n >= total * coverage then
            all[#all + 1] = i
            if not bestn or n > bestn then best, bestn = i, n end
        end
    end
    table.sort(all)
    return best, all
end

-- deep tier: read the call's own source for callable SHAPES the argv
-- classifier can't see (array callables, inline closures). Expensive --
-- one file read per undecided site -- hence button, not default.
local CALLABLE_PATS = {
    [=[%[[^%]]-,%s*['"][%w_]+['"]%s*%]]=],
    [=[array%s*%([^%)]-,%s*['"][%w_]+['"]]=],
    '&[%w_:]+',
    'function%s*%(',
    '=>',
}
-- (the graph's own text, through its transport at the path it names — never `io.open(root/file)`: CART-2277)
local function read_lines(data, file, cache)
    cache._lines = cache._lines or require('cartograph.source').line_reader(data)
    return cache._lines(file)
end
-- (CART-2277) each written argument is read from its OWN bytes (argv.text — a literal key never has a callable shape): the
-- call's whole line had been scanned, so a callable in a NEIGHBOURING call on the line counted for this one. A graph
-- whose arguments carry no ranges (another provider's) keeps the call-text fallback.
-- the same shapes as a WHOLE argument (CART-2277): with one argument's own bytes in hand, a shape must BE the argument
-- — a PHP array literal's `'key' => $v` is no arrow function, and a closure nested inside a larger expression is that
-- expression's business
local ARG_CALLABLE = {
    [=[^%[[^%]]-,%s*['"][%w_]+['"]%s*%]$]=], [=[^array%s*%([^%)]-,%s*['"][%w_]+['"]%s*%)$]=], -- [$obj, 'm'] / array($obj, 'm')
    '^&[%w_:]+$',                                    -- ruby block-pass / C address-of
    '^[%w_%s]*function%s*[%w_]*%s*%(',               -- function (...) { }, async function f(...), static function (...)
    '^fn%s*%(',                                      -- php arrow fn (...) =>
    '^async%s', '^%b()%s*=>', '^[%w_$]+%s*=>',       -- js arrows: (a, b) => …, x => …
}
local function deep_callable(data, c, cache)
    local lines = read_lines(data, callrec.file(c), cache)
    if not lines then return false end
    local ranged = false
    for i = 1, argv.n(c) do
        local text = argv.text(c, i, lines) -- (a `:` call's receiver slot has no range: argv.lua's header)
        if text then
            ranged = true
            for _, pat in ipairs(ARG_CALLABLE) do
                if text:find(pat) then return true end
            end
            -- (a table the argument list builds that carries a closure — `{ callback = function () … end }`, the
            -- options-table registration idiom — is a callable argument too)
            if argv.at(c, i).k == 'ctor' and text:find('function%s*%(') then return true end
        elseif argv.range(c, i) then ranged = true end
    end
    if ranged then return false end
    local text = require('cartograph.xlang').call_text(data, c, lines)
    for _, pat in ipairs(CALLABLE_PATS) do
        if text:find(pat) then return true end
    end
    return false
end

-- deep tier: a non-literal key built by concatenation yields a PREFIX
-- family ('save_' . $type covers every key starting save_)
-- (CART-2277) the key argument `i`'s OWN bytes when it has a range — python's `'save_' + t` is an expression to the
-- classifier and a prefix here; the call's whole text only for a graph whose arguments carry no ranges
local function deep_prefix(data, c, cache, i)
    local lines = read_lines(data, callrec.file(c), cache)
    if not lines then return nil end
    if argv.range(c, i) then
        return (argv.text(c, i, lines) or ''):match([=[^['"]([%w_%-]+)['"]%s*[%.%+]]=])
    end
    local text = require('cartograph.xlang').call_text(data, c, lines)
    return text:match([=[['"]([%w_%-]+)['"]%s*[%.%+]]=])
end

-- registry keys look like NAMES: short, no format directives or control
-- chars, at most two spaces. Test titles ('handles multibyte characters
-- in a macro') and format strings are string+callable SHAPED but intern
-- prose, not symbols.
local function name_like(k)
    if #k < 2 or #k > 48 or k:find('[%c%%]') then return false end
    local _, spaces = k:gsub(' ', '')
    return spaces <= 2
end

local function keys_at(calls, pos)
    local keys = {}
    for _, c in ipairs(calls) do
        local a = argv.str(c, pos + (c.method and 1 or 0))
        if a and a ~= '' then keys[a] = true end
    end
    return keys
end

-- the acquire/release prefix pairs a verb pair's morphology knows (PATTERNS.verb_pair.partner.pairs)
local PAIR_PREFIXES = {
    { 'add', 'remove' }, { 'add', 'delete' }, { 'register', 'unregister' },
    { 'register', 'deregister' }, { 'open', 'close' }, { 'start', 'stop' },
    { 'begin', 'end' }, { 'create', 'destroy' }, { 'push', 'pop' },
    { 'acquire', 'release' }, { 'lock', 'unlock' }, { 'attach', 'detach' },
    { 'bind', 'unbind' }, { 'connect', 'disconnect' }, { 'enable', 'disable' },
    { 'show', 'hide' }, { 'alloc', 'free' }, { 'ref', 'unref' },
    { 'retain', 'release' }, { 'subscribe', 'unsubscribe' },
}

-- ★ THE REGISTRY IDIOM AS DATA (CART-0727). Every gate discovery applies was a constant inside registries(); here
-- they are one declared pattern, and match_pattern() is the only code that reads it. A new idiom of the same family
-- (group the calls by a verb, a role per argument position, ratios, a pairing) is a new table, not a new function.
-- The vocabulary, field by field (each one is read below, and the spec moves each one and sees the answer move):
--   group    which calls form a candidate: by = 'callee' (non-dynamic calls grouped by their callee name);
--            min_sites = the fewest calls a candidate verb needs (opts.min_sites overrides it)
--   roles.key   the KEY argument: a logical position holding a nonempty literal at >= `coverage` of the sites (the
--               most covered such position is the key)
--   roles.fn    the CALLABLE argument: any other position whose argument is one of `args` (ARG_KINDS below);
--               `deep` adds the source-shape tier (opts.deep) for sites the argument classifier cannot decide
--   export   a verb is the export side when callables sit at >= `fn_ratio` of its sites (and at least min_sites; no
--            `roles.fn`: no callable is asked for), its keys number >= `distinct_keys`, and >= `key_shape.ratio` of
--            them have the shape `key_shape.pred` names (KEY_SHAPES below: 'name' = a name, not prose)
--   pair     another verb is the import side when one of its literal positions shares >= `shared` keys with the
--            export and those are >= `ratio` of its own keys; `not_exports`: an export is never another's import
--   report   which findings the lint reports: linked ones with >= `linked_keys` keys, unlinked ones with >=
--            `unlinked_sites` sites and >= `unlinked_keys` keys (micro-registries still LINK)
--   emit     'bindings' (pair + report: xlang bindings and registry findings) or 'rows' (one summary row per export
--            verb: verb, sites, keys, example — sorted by sites, most first, ties by verb)
--   opts     the caller options the pattern accepts: min_sites -> group.min_sites, min_keys -> export.distinct_keys
--   group.unresolved   only calls that resolved to no def (a factory's target is data, not a function)
-- Two smaller families sit beside it: a single CALL predicate (PATTERNS.eval, match_calls) and a LITERAL walk over a
-- var's distilled value (PATTERNS.dispatch_table, match_literals). Two more pair things up (CART-0727, slice 3):
--   verb_pair (match_pairs): the same verb groups; each verb with >= group.min_sites sites meets the partners its
--            NAME implies — partner.weak prefixes ('un'..v, a WEAK partner: it must share a key), partner.pairs
--            ({acquire, release} prefixes) applied in partner.forms (PARTNER_FORMS below); both sides' keys by
--            roles.key; the release key = the release position sharing the most keys, at least pair.shared;
--            pair.refuse_disjoint: both sides literal and nothing shared is no pair; pair.weak_needs_shared: a weak
--            partner without a shared key is no pair
--   mirror   (match_mirrors): string SETS read off var literals (literal.node_kind, to literal.depth) — sets.kinds
--            of keys / values / columns (a field across a list of >= sets.min_rows tables), each >= sets.min_size
--            members; a member in more than index.stopword sets is skipped; two sets mirror when they share >=
--            pair.shared members, >= pair.ratio of the smaller set; pair.diverge: one holds a member the other
--            lacks; pair.distinct_nodes: from two vars; mirrors cluster into families of >= family.min_members
M.PATTERNS = {
    registry = {
        name = 'registry',
        group = { by = 'callee', min_sites = 2 },
        roles = {
            key = { coverage = 0.6 },
            fn = { args = { 'func', 'callable', 'known-fn', 'reachable-local' }, deep = true },
        },
        export = { fn_ratio = 0.5, distinct_keys = 2, key_shape = { pred = 'name', ratio = 0.6 } },
        pair = { shared = 1, ratio = 0.5, not_exports = true },
        report = { linked_keys = 3, unlinked_sites = 3, unlinked_keys = 3 },
        emit = 'bindings',
        opts = { min_sites = true },
    },
    -- string-keyed FACTORIES: the lookup half of the symbol table — verbs resolving many distinct literal keys to
    -- objects (Mage::getModel, helper, getTable) with no callable in sight. Not linkable (the target is data), but the
    -- vocabulary is real structure. Keys are PATHS / IDENTIFIERS, stricter than the registry gate: SQL fragments carry
    -- operators
    factory = {
        name = 'factory',
        group = { by = 'callee', min_sites = 30, unresolved = true },
        roles = { key = { coverage = 0.6 } },
        export = { distinct_keys = 10, key_shape = { pred = 'path-name', ratio = 0.8 } },
        emit = 'rows',
        opts = { min_sites = true, min_keys = true },
    },
    -- eval and friends: the interpreter itself. A BARE call only: the interpreter's verbs are globals. A module's
    -- `load` — algebra.load, profile.load, pm.load — and a regex's `.exec` were 70 of 79 findings on lua/ (CART-1468)
    eval = {
        name = 'eval',
        call = { callee_in = EVAL_VERBS, bare = true, unresolved = true },
    },
    -- literal data tables whose values name functions: funcall tables. Pair-shaped vtables ({ "name", fn }) run one
    -- fn per 2-3 entries, so the share asked for is one in three, not half
    dispatch_table = {
        name = 'dispatch_table',
        literal = { node_kind = 'var', depth = 4, values = { 'fn-ref', 'function-expr', 'fn-name' },
            min_fns = 2, per = 3 },
    },
    -- acquire/release pairs: ad-hoc RAII found by NAME MORPHOLOGY (unX, removeX, close/open) and confirmed by shared
    -- keys where both sides carry literals. 'unsafe' is not the release of 'safe': un-/de- must share a key
    verb_pair = {
        name = 'verb_pair',
        group = { by = 'callee', min_sites = 2 },
        partner = { weak = { 'un', 'de' }, pairs = PAIR_PREFIXES, forms = { 'exact', 'snake', 'camel' } },
        roles = { key = { coverage = 0.6 } },
        pair = { shared = 1, refuse_disjoint = true, weak_needs_shared = true },
        opts = { min_sites = true },
    },
    -- schema mirrors: tables sharing a key/value vocabulary are MIRRORS of one schema; the divergence between them is
    -- the change-one-forget-the-other bug class
    mirror = {
        name = 'mirror',
        literal = { node_kind = 'var', depth = 4 },
        sets = { kinds = { 'keys', 'values', 'columns' }, min_size = 3, min_rows = 3 },
        index = { stopword = 25 },
        pair = { shared = 4, ratio = 0.6, diverge = true, distinct_nodes = true },
        family = { min_members = 2 },
        opts = { min_shared = true },
    },
}

-- the key shapes an export's keys are held to (a ratio of them must have it)
local KEY_SHAPES = {
    name = function (k) return name_like(k) end,
    ['path-name'] = function (k) return name_like(k) and not k:find('[=<>%(%)!?,]') end,
}
M.KEY_SHAPES = KEY_SHAPES

local function shape_ratio(shape, keys)
    local f = KEY_SHAPES[shape.pred]
    if not f then error('greenspun pattern: unknown key shape ' .. tostring(shape.pred)) end
    local ok, total = 0, 0
    for k in pairs(keys) do
        total = total + 1
        if f(k) then ok = ok + 1 end
    end
    return total > 0 and ok / total or 0
end

-- the argument kinds a role may name: one predicate each over (argument, call, context)
local ARG_KINDS = {
    func = function (a) return a.k == 'func' end,
    callable = function (a) return a.k == 'callable' end,
    ['known-fn'] = function (a, _, cx) return a.k == 'lit' and cx.known[a.v] or false end, -- a literal naming a function
    ['reachable-local'] = function (a, c, cx) return a.k == 'local' and cx.reaches(callrec.file(c), a.name) end,
}
M.ARG_KINDS = ARG_KINDS

local function arg_is(kinds, a, c, cx)
    for _, k in ipairs(kinds) do
        local f = ARG_KINDS[k]
        if not f then error('greenspun pattern: unknown argument kind ' .. tostring(k)) end
        if f(a, c, cx) then return true end
    end
    return false
end
M._arg_is = arg_is

--- A pattern's `group`: its candidate calls by verb (callee -> calls, in call order).
local function group_calls(P, data)
    if P.group.by ~= 'callee' then error('greenspun pattern: group.by ' .. tostring(P.group.by) .. ' is not in the vocabulary') end
    local coop = require 'cartograph.coop' -- tick() chunks this off the main
    local by_verb = {}                     -- loop when run under coop.run; else no-op
    -- INDEX FORM (brick 3 step c): the discovery scan reads callee/dynamic off
    -- the columns directly (was reading callee 3× per call through the proxy —
    -- the dominant greenspun proxy tax). by_verb keeps the call object for the
    -- downstream export/key analysis; only the scan read is columnarised.
    if P.group.unresolved then
        for _, c in callrec.each(data) do
            local callee = callrec.callee(c)
            if not c.dynamic and not callrec.to(c) and callee then
                local bv = by_verb[callee]
                if not bv then bv = {}; by_verb[callee] = bv end
                bv[#bv + 1] = c
            end
        end
    else
    local view = data._callcols
    local cc = view and view.cc
    local allcalls = data.calls or {}
    local ncalls = cc and cc.n or #allcalls
    for i = 1, ncalls do
        local c = allcalls[i]
        local dynamic, callee
        if cc then dynamic, callee = callcols.get(cc, 'dynamic', i), callcols.get(cc, 'callee', i)
        else dynamic, callee = c.dynamic, callrec.callee(c) end
        if not dynamic and callee then
            local bv = by_verb[callee]
            if not bv then bv = {}; by_verb[callee] = bv end
            bv[#bv + 1] = c
        end
        if i % 8192 == 0 then coop.tick() end
    end
    end
    return by_verb
end

--- Evaluate a declared registry-family pattern (M.PATTERNS.*). Returns (bindings, report): bindings in xlang shape,
--- report entries for the lint.
function M.match_pattern(P, data, opts)
    local by_verb = group_calls(P, data)
    local po = P.opts or {}
    local min_sites = po.min_sites and opts and opts.min_sites or P.group.min_sites
    local distinct_keys = po.min_keys and opts and opts.min_keys or P.export.distinct_keys
    local cx = { known = fn_names(data), reaches = local_reach(data) }
    local coop = require 'cartograph.coop'

    -- exports: literal key + a callable argument somewhere
    local exports, found = {}, {} -- (found: the export verbs in discovery order, which the rows keep)
    for verb, calls in pairs(by_verb) do
        coop.tick()
        if #calls >= min_sites then
            local kpos = key_positions(calls, P.roles.key.coverage)
            if kpos then
                local callable, fnpos, deep_hits = 0, nil, 0
                local cache = opts and opts.deep and (opts._cache or {}) or nil
                for _, c in ipairs(P.roles.fn and calls or {}) do
                    local hit = false
                    for i = 1, argv.n(c) do
                        local a = argv.at(c, i)
                        local li = i - (c.method and 1 or 0)
                        if li >= 1 and li ~= kpos and arg_is(P.roles.fn.args, a, c, cx) then
                            hit = true
                            fnpos = fnpos or li
                            break
                        end
                    end
                    if not hit and cache and P.roles.fn.deep and deep_callable(data, c, cache) then
                        hit = true
                        deep_hits = deep_hits + 1
                    end
                    if hit then callable = callable + 1 end
                end
                if not P.roles.fn or callable >= math.max(min_sites, #calls * P.export.fn_ratio) then
                    local keys = keys_at(calls, kpos)
                    local nkeys = 0
                    for _ in pairs(keys) do nkeys = nkeys + 1 end
                    -- a registry with one key is not a registry
                    if nkeys >= distinct_keys and shape_ratio(P.export.key_shape, keys) >= P.export.key_shape.ratio then
                        exports[verb] = { verb = verb, name = kpos, fn = fnpos,
                            sites = #calls, keys = keys, nkeys = nkeys,
                            deep = deep_hits > 0 and deep_hits or nil }
                        found[#found + 1] = verb
                    end
                end
            end
        end
    end

    if P.emit == 'rows' then
        local out = {}
        for _, verb in ipairs(found) do
            local ex = exports[verb]
            out[#out + 1] = { verb = verb, sites = ex.sites, keys = ex.nkeys, example = first_key(ex.keys) }
        end
        -- (ties by verb: rows arrive in pairs order, which LuaJIT's per-process hash seed reorders, CART-2254)
        table.sort(out, function (a, b)
            if a.sites ~= b.sites then return a.sites > b.sites end
            return a.verb < b.verb
        end)
        return out
    elseif P.emit ~= 'bindings' then
        error('greenspun pattern: emit ' .. tostring(P.emit) .. ' is not in the vocabulary')
    end

    -- ★★ MEMO, AND IT IS NOT A MICRO-OPTIMISATION. `key_positions` and `keys_at`
    -- are pure functions of ONE verb's call list, and the import search below
    -- re-derived both ONCE PER EXPORT — E passes over every verb in the graph
    -- for an answer that does not depend on the export at all. So discovery cost
    -- grew as E x V, and E is exactly what a registry-rich codebase has a lot of.
    -- MEASURED, and the shape is unmistakable once you look ACROSS corpora:
    --     corpus     calls    E     registries OLD -> NEW
    --     zig        131619   0        63.1 ms ->    64.0 ms   (1.0x)   [i]
    --     factorio    21082   2        50.6 ms ->    29.1 ms   (1.7x)
    --     desynced    21041   7       114.2 ms ->    34.0 ms   (3.4x)
    --     self        65674  20      2112.7 ms ->   134.7 ms  (15.7x)   [i]
    --     ghost      130645  19      2242.1 ms ->   258.4 ms   (8.7x)
    --     wow        339459  62     40043.7 ms ->  2277.1 ms  (17.6x)
    -- [i] = arms INTERLEAVED, median of 9; the rest are best-of-6 sequential,
    -- which is only good enough because those ratios are far outside the noise —
    -- and zig, the one that is not, is measured the careful way for that reason.
    -- ★ THE SPEEDUP TRACKS E, NOT THE CALL COUNT, and that is the point: it is
    -- the mechanism showing itself rather than a number to be trusted on its own.
    -- zig has 2x self's calls, no exports, and nothing to save.
    -- ⚠ AND THE COST WAS BEING PAID PER EDIT: `refresh.files` calls
    -- `xl.effective_bindings` after every one-file change. End to end on our own
    -- tree, arms interleaved, median of 5: 3.90 s -> 2.43 s, so 1.47 s comes off
    -- EVERY EDIT an agent makes. (CART-0785 measured 4.3-4.8 s for the same call
    -- immediately after a cold extract; 3.90 s is the steady state of a process
    -- that has already refreshed once, which is the state a loop is actually in.)
    -- ★ WHY IT WENT UNSEEN FOR SO LONG: nearly every corpus discovery was WRITTEN
    -- for is cheap, because a codebase with two boundary idioms has E=2. The
    -- pathological cases are Lua trees full of `name -> function` registration —
    -- ours and wow_addons — so the cost only surfaced pointing the tool at itself.
    --
    -- ★ IT LIVES HERE RATHER THAN ACROSS BOTH LOOPS, and the margin is small:
    -- interleaved medians say hoisting costs ~4 ms at E=0 (zig 63.1 -> 67.5) and
    -- saves ~15 ms at E=20 (self 134.7 -> 119.0). Both are rounding error against
    -- the ~1980 ms. This placement wins on the one rule that is not noise: the
    -- loop it sits in does not run at E=0, so it is never slower than HEAD.
    -- ⚠⚠ AND THE FIRST VERSION OF THIS COMMENT CLAIMED A 20% REGRESSION THAT DID
    -- NOT EXIST. Sequential runs put zig's HEAD arm at 74.6 ms and then 141.2 ms
    -- and DISAGREED ON THE DIRECTION; a single arm's own spread is 70-113 ms. A
    -- best-of-N that runs the arms in ORDER measures the order. Interleave.
    local memo = {}
    local function shape(verb, calls)
        local m = memo[verb]
        if not m then
            local best, all = key_positions(calls, P.roles.key.coverage)
            m = { best = best, all = all, keys = {} }
            memo[verb] = m
        end
        return m
    end
    --- Keys at one position, cached per (verb, pos). The table is READ-ONLY to
    --- every caller — a key set is only ever probed and `next()`-ed — so handing
    --- the same instance to each export's overlap test is safe.
    local function keys_of(verb, calls, pos)
        local m = shape(verb, calls)
        local k = m.keys[pos]
        if not k then k = keys_at(calls, pos); m.keys[pos] = k end
        return k
    end

    -- imports: literal key overlapping an export's keys (and not itself
    -- carrying the callables — that would be the registry again)
    local bindings, report = {}, {}
    for verb, ex in pairs(exports) do
        coop.tick()
        local imports = {}
        for iverb, calls in pairs(by_verb) do
            coop.tick()
            if iverb ~= verb and not (P.pair.not_exports and exports[iverb]) and #calls >= min_sites then
                local positions = shape(iverb, calls).all
                local bestpos, bestshared, besttotal
                for _, pos in ipairs(positions) do
                    local shared, totalk = 0, 0
                    for k in pairs(keys_of(iverb, calls, pos)) do
                        totalk = totalk + 1
                        if ex.keys[k] then shared = shared + 1 end
                    end
                    if shared >= P.pair.shared and totalk > 0 and shared / totalk >= P.pair.ratio
                        and (not bestshared or shared > bestshared) then
                        bestpos, bestshared, besttotal = pos, shared, totalk
                    end
                end
                if bestpos then
                    imports[#imports + 1] = { verb = iverb, name = bestpos,
                        sites = #calls, shared = bestshared }
                end
            end
        end
        local nkeys = 0
        for _ in pairs(ex.keys) do nkeys = nkeys + 1 end
        if #imports > 0 then
            local iverbs = {}
            for _, im in ipairs(imports) do iverbs[#iverbs + 1] = im.verb end
            table.sort(iverbs)
            -- ★★★ ONE KEY POSITION PER IMPORTER, because they genuinely differ and
            -- the old shape had to pick one. `imports` is accumulated in
            -- `pairs(by_verb)` order, so `imports[1].name` was WHICHEVER IMPORTER
            -- THE HASH YIELDED FIRST — and LuaJIT 2.1 randomises its string hash
            -- SEED PER PROCESS (measured: 40 identical keys inserted in identical
            -- order give a different `pairs` order in every process). So the same
            -- tree produced a different key position run to run: desynced's
            -- exports were observed at @1, @2, @3 and @7 across six runs, and its
            -- xlang link count swung 40-292 (CART-0788).
            -- ⚠ AND IT WAS NEVER ONLY A DETERMINISM BUG. Applying one importer's
            -- position to all the others reads the WRONG ARGUMENT for every
            -- importer that disagrees, so their keys never match and they never
            -- link. Which subset linked depended on the draw; that IS the 40-292.
            -- `names` gives each importer its own position. `name` stays, set to
            -- the position the most importers chose (ties to the lowest), so a
            -- reader that only knows the old field gets the majority answer
            -- rather than a random one.
            local names, tally = {}, {}
            for _, im in ipairs(imports) do
                names[im.verb] = im.name
                tally[im.name] = (tally[im.name] or 0) + 1
            end
            local pick, pickn
            for pos, n in pairs(tally) do
                if not pickn or n > pickn or (n == pickn and pos < pick) then
                    pick, pickn = pos, n
                end
            end
            bindings[#bindings + 1] = {
                export = { verb = verb, name = ex.name, fn = ex.fn },
                import = { verb = iverbs, name = pick, names = names },
                discovered = true, deep = ex.deep,
            }
            -- micro-registries still LINK, but the report tier needs
            -- vocabulary: parametrized helper pairs are not findings
            if nkeys >= P.report.linked_keys then
                report[#report + 1] = { kind = P.name, verb = verb,
                    imports = iverbs, sites = ex.sites, keys = nkeys,
                    example = first_key(ex.keys) }
            end
        elseif ex.sites >= P.report.unlinked_sites and nkeys >= P.report.unlinked_keys then
            report[#report + 1] = { kind = P.name, verb = verb,
                imports = {}, sites = ex.sites, keys = nkeys,
                example = first_key(ex.keys) }
        end
    end
    -- ★ AND THE LISTS THEMSELVES ARE HASH-ORDERED: both loops above append while
    -- iterating `pairs(exports)`. Order is not cosmetic here — xl.link walks
    -- bindings in order and appends `at` sites to edges in that order, so an
    -- unsorted list writes a graph that is equal in content and different on
    -- disk, every run. Sorted by the export verb, which is unique per entry
    -- because `exports` is keyed by it.
    table.sort(bindings, function (a, b) return a.export.verb < b.export.verb end)
    table.sort(report, function (a, b) return a.verb < b.verb end)
    return bindings, report
end

--- Discover registry/dispatch verb pairs: the declared registry pattern. Returns (bindings, report).
function M.registries(data, opts) return M.match_pattern(M.PATTERNS.registry, data, opts) end

--- Why did discovery (not) find a registry? Re-runs the analysis with
--- every gate's verdict spelled out, numbers included. verb = nil gives
--- the one-line verdict for every candidate. Returns display lines.
function M.explain(data, verb, opts)
    local P = M.PATTERNS.registry -- (the same declared gates discovery applies, CART-0727)
    local min_sites = opts and opts.min_sites or P.group.min_sites
    local cx = { known = fn_names(data), reaches = local_reach(data) }
    local cov = ('%d%%'):format(math.floor(P.roles.key.coverage * 100 + 0.5))
    local by_verb = {}
    for _, c in callrec.each(data) do
        if not c.dynamic then
            by_verb[callrec.callee(c)] = by_verb[callrec.callee(c)] or {}
            table.insert(by_verb[callrec.callee(c)], c)
        end
    end
    local exports, import_of = {}, {}
    local bindings = M.registries(data, opts)
    do
        local _, report = M.registries(data, opts)
        for _, b in ipairs(bindings) do
            exports[b.export.verb] = b
            for _, iv in ipairs(b.import.verb or {}) do
                import_of[iv] = b.export.verb
            end
        end
        for _, r in ipairs(report) do exports[r.verb] = exports[r.verb] or true end
    end

    local function verdict(v)
        local calls = by_verb[v]
        if not calls then return nil end
        if import_of[v] then
            return ("IMPORT of '%s' (%d sites)"):format(import_of[v], #calls)
        end
        if #calls < min_sites then
            return ('rejected: %d site(s), %d required'):format(#calls, min_sites)
        end
        local kpos, positions = key_positions(calls, P.roles.key.coverage)
        if not kpos then
            return 'rejected: no argument position is a literal at ' .. cov .. ' of sites'
        end
        local callable, by_k = 0, {}
        for _, c in ipairs(calls) do
            local hit
            for i = 1, argv.n(c) do
                local a = argv.at(c, i)
                local li = i - (c.method and 1 or 0)
                if li >= 1 and li ~= kpos then
                    if arg_is(P.roles.fn.args, a, c, cx) then
                        hit = true
                    elseif not hit then
                        by_k[a.k] = (by_k[a.k] or 0) + 1
                    end
                end
            end
            if hit then callable = callable + 1 end
        end
        local need = math.max(min_sites, math.ceil(#calls * P.export.fn_ratio))
        if callable < need then
            local ks = {}
            for k, n in pairs(by_k) do ks[#ks + 1] = ('%s ×%d'):format(k, n) end
            table.sort(ks)
            local msg = ('rejected as export: callables at %d/%d sites, %d needed — other args classify as %s')
                :format(callable, #calls, need, table.concat(ks, ', '))
            if not (opts and opts.deep) and P.roles.fn.deep then
                local cache, deep_ok = {}, 0
                for _, c in ipairs(calls) do
                    if deep_callable(data, c, cache) then deep_ok = deep_ok + 1 end
                end
                if callable + deep_ok >= need then
                    msg = msg .. ' — would PASS with deep heuristics (:CartographDiscover!)'
                end
            end
            return msg
        end
        if exports[v] then
            return ('EXPORT (key = arg %d, %d sites)'):format(kpos, #calls)
        end
        local ratio = shape_ratio(P.export.key_shape, keys_at(calls, kpos))
        if ratio < P.export.key_shape.ratio then
            return ('rejected: keys are prose, not names (%d%% name-like — test titles / format strings?)')
                :format(math.floor(ratio * 100))
        end
        return ('export-shaped but unreported (key = arg %d, callables %d/%d)')
            :format(kpos, callable, #calls)
    end

    local lines = {}
    if not verb then
        local names = {}
        for v, calls in pairs(by_verb) do
            if #calls >= min_sites then names[#names + 1] = v end
        end
        table.sort(names, function (a, b) return #by_verb[a] > #by_verb[b] end)
        lines[#lines + 1] = ('discovery verdicts (%d candidate verbs, %d+ sites each)')
            :format(#names, min_sites)
        for _, v in ipairs(names) do
            lines[#lines + 1] = ('  %-28s %s'):format(v, verdict(v) or '?')
        end
        return lines
    end

    local calls = by_verb[verb]
    lines[#lines + 1] = ("discovery: '%s'"):format(verb)
    if not calls then
        lines[#lines + 1] = '  no calls with this callee name'
        local similar, names = {}, {}
        for v in pairs(by_verb) do names[v] = true end
        local near = nearest(verb, names)
        if near then similar[#similar + 1] = ('%s (%d calls)'):format(near, #by_verb[near]) end
        for v, cs in pairs(by_verb) do
            if v ~= near and (v:lower():find(verb:lower(), 1, true)
                or verb:lower():find(v:lower(), 1, true)) then
                similar[#similar + 1] = ('%s (%d calls)'):format(v, #cs)
            end
        end
        if #similar > 0 then
            lines[#lines + 1] = '  similar callees seen: ' .. table.concat(similar, ', ')
        end
        lines[#lines + 1] = '  note: the inventory names the TAIL (chrome.send -> send)'
        return lines
    end
    lines[#lines + 1] = ('  sites: %d (%d required) %s')
        :format(#calls, min_sites, #calls >= min_sites and '✓' or '✗')
    local kpos, positions = key_positions(calls, P.roles.key.coverage)
    if kpos then
        for _, pos in ipairs(positions) do
            local n = 0
            for _ in pairs(keys_at(calls, pos)) do n = n + 1 end
            lines[#lines + 1] = ('  key position: arg %d — %d distinct literal key(s)%s')
                :format(pos, n, pos == kpos and ' ✓ (chosen)' or '')
        end
    else
        lines[#lines + 1] = '  key position: none — no argument is a literal at ' .. cov .. ' of sites ✗'
        return lines
    end
    lines[#lines + 1] = '  ' .. (verdict(verb) or '?')
    if exports[verb] and type(exports[verb]) == 'table' then
        local b = exports[verb]
        lines[#lines + 1] = ('  PAIRED imports: %s')
            :format(table.concat(b.import.verb, ', '))
    end
    -- import pairing attempts against every export (not itself)
    lines[#lines + 1] = '  as an import candidate:'
    local any = false
    for _, b in ipairs(bindings) do
      if b.export.verb ~= verb then
        local ex_keys = keys_at(by_verb[b.export.verb] or {}, b.export.name)
        local best, bestshared, besttotal
        for _, pos in ipairs(positions) do
            local shared, total = 0, 0
            for k in pairs(keys_at(calls, pos)) do
                total = total + 1
                if ex_keys[k] then shared = shared + 1 end
            end
            if total > 0 and (not bestshared or shared > bestshared) then
                best, bestshared, besttotal = pos, shared, total
            end
        end
        if best then
            any = true
            local okp = bestshared >= P.pair.shared and bestshared / besttotal >= P.pair.ratio
            lines[#lines + 1] = ('    vs %-24s arg %d shares %d/%d keys (%d%%) %s')
                :format(b.export.verb, best, bestshared, besttotal,
                    besttotal > 0 and math.floor(bestshared / besttotal * 100) or 0,
                    okp and '✓' or ('✗ (need ≥%d%% and ≥%d)'):format(math.floor(P.pair.ratio * 100 + 0.5), P.pair.shared))
        end
      end
    end
    if not any then
        lines[#lines + 1] = '    (no discovered exports to pair against)'
    end
    return lines
end

-- the value kinds a literal pattern counts as a function
local LITERAL_VALUES = { ['fn-ref'] = true, ['function-expr'] = true, ['fn-name'] = true }

--- Evaluate a declared LITERAL pattern (PATTERNS.dispatch_table): var nodes whose distilled value (`n.data`) holds
--- functions — a `{ref=}` to a known function ('fn-ref'), a function expression ('function-expr'), a string naming
--- one ('fn-name'); any other nested table is descended, to `depth`. A node qualifies with >= `min_fns` of them, at
--- least one per `per` entries.
function M.match_literals(P, data)
    local L = P.literal
    local kinds = {}
    for _, k in ipairs(L.values) do
        if not LITERAL_VALUES[k] then error('greenspun pattern: unknown literal value kind ' .. tostring(k)) end
        kinds[k] = true
    end
    local known = fn_names(data)
    local out = {}
    for _, n in ipairs(data.nodes) do
        if n.kind == L.node_kind and type(n.data) == 'table' then
            local fns, total = 0, 0
            local function walk(t, depth)
                if depth > L.depth then return end
                for _, v in pairs(t) do
                    total = total + 1
                    if type(v) == 'table' then
                        if v.ref and known[v.ref] then
                            if kinds['fn-ref'] then fns = fns + 1 end
                        elseif v.expr == 'function' then
                            if kinds['function-expr'] then fns = fns + 1 end
                        elseif not v.ref and not v.expr then
                            walk(v, depth + 1)
                        end
                    elseif type(v) == 'string' and known[v] then
                        if kinds['fn-name'] then fns = fns + 1 end
                    end
                end
            end
            walk(n.data, 0)
            if fns >= L.min_fns and fns * L.per >= total then
                out[#out + 1] = { var = n, fns = fns, entries = total }
            end
        end
    end
    return out
end

--- Literal data tables whose values name functions: funcall tables (the declared dispatch_table pattern).
function M.dispatch_tables(data) return M.match_literals(M.PATTERNS.dispatch_table, data) end


-- callee/full → sorted call indices, memoized per data table (weak: dies with
-- the graph). The audits below used to re-sweep ALL calls once per binding /
-- per pair — O(B×C); pre-filtering through this index visits only the calls
-- whose callee (or full name) can possibly match, in original call order.
local CALLEE_IDX = setmetatable({}, { __mode = 'k' })
local function callee_index(data)
    local idx = CALLEE_IDX[data]
    if not idx then
        idx = {}
        -- INDEX FORM (brick 3 step c): read callee/full off the columns once each
        -- (was 2-3× per call through the proxy). The shared index behind
        -- matching_calls → registry-audit / pair-audit.
        local view = data._callcols
        local cc = view and view.cc
        local allcalls = data.calls or {}
        local ncalls = cc and cc.n or #allcalls
        for i = 1, ncalls do
            local callee, full
            if cc then callee, full = callcols.get(cc, 'callee', i), callcols.get(cc, 'full', i)
            else local c = allcalls[i]; callee, full = callrec.callee(c), callrec.full(c) end
            if callee then
                local b = idx[callee]; if not b then b = {}; idx[callee] = b end
                b[#b + 1] = i
            end
            if full and full ~= callee then
                local b = idx[full]; if not b then b = {}; idx[full] = b end
                b[#b + 1] = i
            end
        end
        CALLEE_IDX[data] = idx
    end
    return idx
end

-- iterate the calls whose callee/full is in `names` (a set), in call order —
-- callers re-check their own match conditions, this is purely a pre-filter
local function matching_calls(data, names)
    local idx, seen, order = callee_index(data), {}, {}
    for name in pairs(names) do
        for _, i in ipairs(idx[name] or {}) do
            if not seen[i] then seen[i] = true; order[#order + 1] = i end
        end
    end
    table.sort(order)
    local calls, j = data.calls or {}, 0
    return function () j = j + 1; return order[j] and calls[order[j]] end
end

--- The registry consistency audit, auto-configured from the bindings in
--- force (hand-written and discovered alike). Two directions, both
--- suppressed when the respective side has dynamic (non-literal) keys:
--- a dispatched key never registered, a registered key never dispatched —
--- and when an unmatched key sits within edit distance of a real one,
--- the finding names the probable typo. Returns lint-shaped findings.
function M.audit(data, bindings, opts)
    local out = {}
    local cache = opts and opts.deep and {} or nil
    local function verbs_of(v)
        return type(v) == 'table' and v or { v }
    end
    for _, b in ipairs(bindings or {}) do
        if b.import and (b.import.verb or b.import.any_call) then
            local evs, ivs = {}, {}
            for _, v in ipairs(verbs_of(b.export.verb)) do evs[v] = true end
            for _, v in ipairs(verbs_of(b.import.verb or {})) do ivs[v] = true end
            local reg, reg_site, disp, disp_site = {}, {}, {}, {}
            local reg_dyn, disp_dyn, prefixes = false, false, {}
            local names = {}
            for v in pairs(evs) do names[v] = true end
            for v in pairs(ivs) do names[v] = true end
            for c in matching_calls(data, names) do
                local shift = c.method and 1 or 0
                if evs[callrec.callee(c)] or (c.full and evs[c.full]) then
                    local k = argv.str(c, (b.export.name or 1) + shift)
                    if k and k ~= '' then
                        reg[k] = true
                        reg_site[k] = reg_site[k] or c
                    else
                        reg_dyn = true
                    end
                elseif ivs[callrec.callee(c)] or (c.full and ivs[c.full]) then
                    -- per-importer key position (CART-0788): the audit reads the
                    -- dispatched key, so a shared position read the wrong
                    -- argument for every importer that disagreed and reported it
                    -- as a DEAD KEY. Same field, same fix as xl.link.
                    local ipos = (b.import.names
                        and b.import.names[callrec.callee(c)]
                        or (c.full and b.import.names and b.import.names[c.full]))
                        or b.import.name or 1
                    local k = argv.str(c, ipos + shift)
                    if k and k ~= '' then
                        disp[k] = true
                        disp_site[k] = disp_site[k] or c
                    else
                        -- a concatenated key is a PREFIX FAMILY, which keeps
                        -- the dead-key check alive for uncovered keys. The
                        -- provider classifies it at parse time; the deep
                        -- file scan is only a fallback for graphs without
                        -- argv kinds (lua-ls dumps)
                        local pfx
                        local a = argv.at(c, ipos + shift)
                        if a and a.k == 'concat' and a.prefix then
                            pfx = a.prefix
                        elseif cache then
                            pfx = deep_prefix(data, c, cache, ipos + shift)
                        end
                        if pfx then
                            prefixes[#prefixes + 1] = pfx
                        else
                            disp_dyn = true
                        end
                    end
                end
            end
            local function prefix_covered(k)
                for _, pf in ipairs(prefixes) do
                    if k:sub(1, #pf) == pf then return true end
                end
                return false
            end
            if next(reg) then
                local miss_d, miss_r = 0, 0
                for k in pairs(disp) do
                    if not reg[k] then
                        miss_d = miss_d + 1
                        local near = nearest(k, reg)
                        if near then
                            local c = disp_site[k]
                            out[#out + 1] = { severity = 'warn',
                                file = data.root .. '/' .. callrec.file(c), line = c.line + 1,
                                message = ("'%s' is dispatched but never registered — did you mean '%s'?")
                                    :format(k, near) }
                        end
                    end
                end
                if not disp_dyn then
                    for k in pairs(reg) do
                        if not disp[k] and not prefix_covered(k) then
                            miss_r = miss_r + 1
                            local near = nearest(k, disp)
                            if near then
                                local c = reg_site[k]
                                out[#out + 1] = { severity = 'warn',
                                    file = data.root .. '/' .. callrec.file(c), line = c.line + 1,
                                    message = ("'%s' is registered but never dispatched — did you mean '%s'?")
                                        :format(k, near) }
                            end
                        end
                    end
                end
                if miss_d + miss_r > 0 then
                    local vname = verbs_of(b.export.verb)[1]
                    out[#out + 1] = { severity = 'info',
                        file = data.root, line = 1,
                        message = ("registry '%s': %d key(s) dispatched but never registered, %d registered but never dispatched%s%s")
                            :format(vname, miss_d, miss_r,
                                reg_dyn and ' (dynamic registrations exist)' or '',
                                disp_dyn and ' (dynamic dispatch exists — dead-key check suppressed)'
                                    or (#prefixes > 0 and (' (%d prefix famil%s honored)')
                                        :format(#prefixes, #prefixes == 1 and 'y' or 'ies') or '')) }
                end
            end
        end
    end
    return out
end

-- ── paired verbs: ad-hoc RAII ────────────────────────────────────────────────
-- acquire/release pairs found by NAME MORPHOLOGY (unX, removeX, close/open)
-- and confirmed by shared keys where both sides carry literals. The audit
-- that needed listener_config now configures itself.


-- the forms a partner prefix pair applies in (PATTERNS.verb_pair.partner.forms): (verb, acquire prefix, release
-- prefix) -> the release verb, or nil
local PARTNER_FORMS = {
    exact = function (v, a, b) if v == a then return b end end,                                   -- open -> close
    snake = function (v, a, b) if v:sub(1, #a + 1) == a .. '_' then return b .. v:sub(#a + 1) end end, -- add_x -> remove_x
    camel = function (v, a, b)                                                                     -- addFoo -> removeFoo
        if #v > #a and v:sub(1, #a) == a and v:sub(#a + 1, #a + 1):match('%u') then return b .. v:sub(#a + 1) end
    end,
}
M.PARTNER_FORMS = PARTNER_FORMS

-- the release verbs a verb's name implies, in order; out[name] = true marks a WEAK one
local function release_names(v, partner)
    local out, seen = {}, {}
    local function add(x, weak)
        if not seen[x] then
            seen[x] = true
            out[#out + 1] = x
            if weak then out[x] = true end
        end
    end
    for _, w in ipairs(partner.weak) do add(w .. v, true) end
    local forms = {}
    for i, f in ipairs(partner.forms) do
        forms[i] = PARTNER_FORMS[f] or error('greenspun pattern: unknown partner form ' .. tostring(f))
    end
    for _, pp in ipairs(partner.pairs) do
        for _, form in ipairs(forms) do
            local r = form(v, pp[1], pp[2])
            if r then add(r); break end
        end
    end
    return out
end

--- Evaluate a declared PAIR pattern (PATTERNS.verb_pair). Each entry:
--- { acquire = { verb, key }, release = { verb, key? }, shared?, sites }
--- release.key nil = the release side has no literal keys (dynamic).
function M.match_pairs(P, data, opts)
    local po = P.opts or {}
    local min_sites = po.min_sites and opts and opts.min_sites or P.group.min_sites
    local coverage = P.roles.key.coverage
    local by_verb = group_calls(P, data)
    local out = {}
    for v, calls in pairs(by_verb) do
        if #calls >= min_sites then
            local names = release_names(v, P.partner)
            for _, r in ipairs(names) do
                local rc = by_verb[r]
                if rc then
                    local akey = key_positions(calls, coverage)
                    if akey then
                        local _, rposs = key_positions(rc, coverage)
                        -- release key = the position sharing most keys
                        local rkey, shared
                        local akeys = keys_at(calls, akey)
                        for _, pos in ipairs(rposs) do
                            local sh = 0
                            for k in pairs(keys_at(rc, pos)) do
                                if akeys[k] then sh = sh + 1 end
                            end
                            if sh >= P.pair.shared and (not shared or sh > shared) then
                                rkey, shared = pos, sh
                            end
                        end
                        -- both sides literal but nothing shared: unrelated verbs that happen to rhyme
                        local disjoint = #rposs > 0 and not rkey
                        local weak_unshared = names[r] == true and not rkey
                        if not (P.pair.refuse_disjoint and disjoint)
                            and not (P.pair.weak_needs_shared and weak_unshared) then
                            out[#out + 1] = { acquire = { verb = v, key = akey },
                                release = { verb = r, key = rkey },
                                shared = shared,
                                sites = #calls + #rc }
                        end
                    end
                end
            end
        end
    end
    return out
end

--- Acquire/release verb pairs (the declared verb_pair pattern).
function M.verb_pairs(data, opts) return M.match_pairs(M.PATTERNS.verb_pair, data, opts) end

--- The imbalance audit over discovered pairs: released-but-never-acquired
--- (typos get a suggestion), acquired-but-never-released (leak-prone;
--- suppressed when the release side is dynamic).
function M.pair_audit(data, vpairs)
    local out = {}
    for _, pr in ipairs(vpairs or {}) do
        local acq, rel, acq_site, rel_sites = {}, {}, {}, {}
        local acq_dyn, rel_dyn = false, false
        local found = #out
        local names = { [pr.acquire.verb] = true }
        if pr.release.verb then names[pr.release.verb] = true end
        for c in matching_calls(data, names) do
            local shift = c.method and 1 or 0
            if callrec.callee(c) == pr.acquire.verb then
                local k = argv.str(c, pr.acquire.key + shift)
                if k and k ~= '' then
                    acq[k] = true
                    acq_site[k] = acq_site[k] or c
                else
                    acq_dyn = true
                end
            elseif callrec.callee(c) == pr.release.verb then
                if pr.release.key then
                    local k = argv.str(c, pr.release.key + shift)
                    if k and k ~= '' then
                        rel[k] = true
                        rel_sites[k] = rel_sites[k] or c
                    else
                        rel_dyn = true
                    end
                else
                    rel_dyn = true
                end
            end
        end
        -- released but never acquired: with a near-miss it is a typo
        -- (strong evidence, dynamic acquires or not); without one it is
        -- only a finding when the acquire side is fully literal
        for k in pairs(rel) do
            if not acq[k] then
                local near = nearest(k, acq)
                if near or not acq_dyn then
                    local c = rel_sites[k]
                    out[#out + 1] = { severity = 'warn',
                        file = data.root .. '/' .. callrec.file(c), line = c.line + 1,
                        message = ("%s('%s') releases a key never acquired%s")
                            :format(pr.release.verb, k,
                                near and (" — did you mean '" .. near .. "'?") or '') }
                end
            end
        end
        if not rel_dyn then
            for k in pairs(acq) do
                if not rel[k] then
                    local c = acq_site[k]
                    out[#out + 1] = { severity = 'warn',
                        file = data.root .. '/' .. callrec.file(c), line = c.line + 1,
                        message = ("%s('%s') is never %sd — leak-prone")
                            :format(pr.acquire.verb, k, pr.release.verb) }
                end
            end
        end
        -- the inventory line only when there is something to say: findings,
        -- or literal acquires whose leak check had to stand down
        if #out > found or (rel_dyn and next(acq)) then
            out[#out + 1] = { severity = 'info', file = data.root, line = 1,
                message = ("ad-hoc RAII: %s/%s%s"):format(pr.acquire.verb,
                    pr.release.verb,
                    rel_dyn and ' (release keys dynamic — leak check suppressed)' or '') }
        end
    end
    return out
end

-- ── schema mirrors: parallel vocabularies in literal data ────────────────────
-- Tables that share a key/value vocabulary are MIRRORS of one schema; the
-- divergence between them is the change-one-forget-the-other bug class.

-- the set kinds a mirror pattern reads off a literal (PATTERNS.mirror.sets.kinds)
local SET_KINDS = { keys = true, values = true, columns = true }

-- S = { kinds = set, min_size, min_rows, depth }
local function string_sets(S, node, val, path, out, depth)
    if depth > S.depth or type(val) ~= 'table' then return end
    local keys, strs, nk, ns = {}, {}, 0, 0
    for k, v in pairs(val) do
        if type(k) == 'string' then
            keys[k] = true
            nk = nk + 1
        end
        if type(v) == 'string' then
            strs[v] = true
            ns = ns + 1
        end
    end
    local label = node.name .. path
    if S.kinds.keys and nk >= S.min_size then
        out[#out + 1] = { label = label .. ' (keys)', set = keys, node = node }
    end
    if S.kinds.values and ns >= S.min_size then
        out[#out + 1] = { label = label .. ' (values)', set = strs, node = node }
    end
    -- columns: a LIST of tables sharing a field yields that field's value set
    local nlist, cols = 0, {}
    for _, v in ipairs(val) do
        if type(v) == 'table' and not v.ref and not v.expr then
            nlist = nlist + 1
            for f, fv in pairs(v) do
                if type(f) == 'string' then
                    cols[f] = cols[f] or {}
                    if type(fv) == 'string' then
                        cols[f][fv] = true
                    elseif type(fv) == 'table' then
                        for _, x in ipairs(fv) do
                            if type(x) == 'string' then cols[f][x] = true end
                        end
                    end
                end
            end
        end
    end
    if S.kinds.columns and nlist >= S.min_rows then
        for f, set in pairs(cols) do
            local n = 0
            for _ in pairs(set) do n = n + 1 end
            if n >= S.min_size then
                out[#out + 1] = { label = ('%s%s[].%s'):format(node.name, path, f),
                    set = set, node = node }
            end
        end
    end
    for k, v in pairs(val) do
        if type(v) == 'table' and type(k) == 'string' then
            string_sets(S, node, v, path .. '.' .. k, out, depth + 1)
        end
    end
end

--- Evaluate a declared MIRROR pattern (PATTERNS.mirror): divergent mirrors between literal data tables, clustered into
--- vocabulary FAMILIES (N tables sharing one vocabulary is one finding,
--- not N² pairs). Candidate pairs come from an inverted index — only
--- sets that actually share a member are compared, so scale costs what
--- the sharing costs, not |sets|². Returns
--- { {members = {label...}, core = n, extras = {label -> {strings}},
---    node}, ... }, note?
function M.match_mirrors(P, data, opts)
    local po = P.opts or {}
    local min_shared = po.min_shared and opts and opts.min_shared or P.pair.shared
    local S = { kinds = {}, min_size = P.sets.min_size, min_rows = P.sets.min_rows, depth = P.literal.depth }
    for _, k in ipairs(P.sets.kinds) do
        if not SET_KINDS[k] then error('greenspun pattern: unknown set kind ' .. tostring(k)) end
        S.kinds[k] = true
    end
    local sets = {}
    for _, n in ipairs(data.nodes) do
        if n.kind == P.literal.node_kind and type(n.data) == 'table' then
            string_sets(S, n, n.data, '', sets, 0)
        end
    end
    -- inverted index: member -> set indices. Ubiquitous members (a string
    -- in more than index.stopword vocabularies) are stopwords — stated, not silent.
    local index, stop = {}, 0
    for i, sd in ipairs(sets) do
        for k in pairs(sd.set) do
            index[k] = index[k] or {}
            table.insert(index[k], i)
        end
    end
    local shared_count = {}
    for k, list in pairs(index) do
        if #list > P.index.stopword then
            stop = stop + 1
        elseif #list > 1 then
            for x = 1, #list do
                for y = x + 1, #list do
                    local key = list[x] .. '\31' .. list[y]
                    shared_count[key] = (shared_count[key] or 0) + 1
                end
            end
        end
    end
    -- qualifying pairs -> union-find into families
    local parent = {}
    local function find(i)
        parent[i] = parent[i] or i
        if parent[i] ~= i then parent[i] = find(parent[i]) end
        return parent[i]
    end
    local qualified = false
    for key, inter in pairs(shared_count) do
        if inter >= min_shared then
            local i, j = key:match('^(%d+)\31(%d+)$')
            i, j = tonumber(i), tonumber(j)
            local a, b = sets[i], sets[j]
            if not P.pair.distinct_nodes or a.node.id ~= b.node.id then
                local na, nb = 0, 0
                for _ in pairs(a.set) do na = na + 1 end
                for _ in pairs(b.set) do nb = nb + 1 end
                if inter / math.min(na, nb) >= P.pair.ratio
                    and (not P.pair.diverge or na > inter or nb > inter) then
                    parent[find(i)] = find(j)
                    qualified = true
                end
            end
        end
    end
    if not qualified then
        return {}, stop > 0
            and ('%d ubiquitous member string(s) skipped'):format(stop) or nil
    end
    local families = {}
    for i in pairs(parent) do
        local r = find(i)
        families[r] = families[r] or {}
        table.insert(families[r], i)
    end
    local out = {}
    for _, members in pairs(families) do
        if #members >= P.family.min_members then
            -- (by what each member IS — file, line, label — never by its index: the index follows `pairs` over a
            -- var's data, and two runs over one tree listed REFUSAL_RANK.cpp / .java in either order, CART-1561)
            table.sort(members, function (a, b)
                local x, y = sets[a], sets[b]
                if x.node.file ~= y.node.file then return x.node.file < y.node.file end
                local lx, ly = atr.sl(x.node.range), atr.sl(y.node.range)
                if lx ~= ly then return lx < ly end
                if x.label ~= y.label then return x.label < y.label end
                return a < b
            end)
            -- the family CORE is the intersection of all member sets;
            -- each member's extras are its divergence from the core
            local core = {}
            for k in pairs(sets[members[1]].set) do core[k] = true end
            for m = 2, #members do
                for k in pairs(core) do
                    if not sets[members[m]].set[k] then core[k] = nil end
                end
            end
            local ncore = 0
            for _ in pairs(core) do ncore = ncore + 1 end
            -- labels + per-member extras, BY INDEX (same-named vars in
            -- different files would collide as table keys)
            local labels, extras, seen_l = {}, {}, {}
            for x, m in ipairs(members) do
                local sd = sets[m]
                local label = sd.label
                if seen_l[label] then
                    label = ('%s@%s:%d'):format(label,
                        sd.node.file:match('[^/]+$'), atr.sl(sd.node.range) + 1)
                end
                seen_l[sd.label] = true
                labels[x] = label
                local ex = {}
                for k in pairs(sd.set) do
                    if not core[k] then ex[#ex + 1] = k end
                end
                table.sort(ex)
                extras[x] = #ex > 0 and ex or nil
            end
            out[#out + 1] = { members = labels, core = ncore,
                extras = extras, node = sets[members[1]].node }
        end
    end
    -- (TOTAL: equal cores kept the input's order — 19 ties under sort-ties, CART-1442)
    table.sort(out, function (a, b)
        if a.core ~= b.core then return a.core > b.core end
        return tostring(a.members[1]) < tostring(b.members[1])
    end)
    return out, stop > 0
        and ('%d ubiquitous member string(s) skipped'):format(stop) or nil
end

--- Divergent vocabulary mirrors (the declared mirror pattern).
function M.mirrors(data, opts) return M.match_mirrors(M.PATTERNS.mirror, data, opts) end

--- Clone candidates: functions whose data-flow SHAPE and callee set are
--- identical (names normalized away). Exact-shape only — near-misses are
--- a later tier. Returns groups of >= 2 nodes.
function M.clones(data, opts)
    local min_stmts = opts and opts.min_stmts or 3
    local callees = {}
    for _, c in callrec.each(data) do
        if callrec.fn(c) then
            callees[callrec.fn(c)] = callees[callrec.fn(c)] or {}
            table.insert(callees[callrec.fn(c)], callrec.callee(c))
        end
    end
    local groups = {}
    for _, n in ipairs(data.nodes) do
        if (n.kind == 'function' or n.kind == 'method')
            and df.count(n) >= min_stmts
            and not n.name:match('^[%u_%d]+$') then -- TEST/BENCHMARK macros
            local sig = { tostring(#(n.params or {})) }
            for _, st in ipairs(df.stmts(n)) do
                local deps = {}
                for _, d in ipairs(st.dep or {}) do deps[#deps + 1] = d.from end
                table.sort(deps)
                sig[#sig + 1] = ('%d/%d/%s'):format(
                    #(st.def or {}), #(st.use or {}), table.concat(deps, ','))
            end
            local cs = {}
            for _, x in ipairs(callees[n.id] or {}) do cs[#cs + 1] = x end
            table.sort(cs)
            sig[#sig + 1] = table.concat(cs, ',')
            local key = table.concat(sig, ';')
            groups[key] = groups[key] or { callees = #cs > 0 }
            table.insert(groups[key], n)
        end
    end
    local out = {}
    for _, g in pairs(groups) do
        -- shared CALLEES are the real clone signal; a callee-less shape
        -- match is coincidence unless the shape is substantial
        if #g >= 2 and (g.callees or df.count(g[1]) >= 5) then
            table.sort(g, function (a, b)
                if a.file ~= b.file then return a.file < b.file end
                if a.order ~= b.order then return a.order < b.order end
                return tostring(a.id) < tostring(b.id)
            end)
            out[#out + 1] = g
        end
    end
    -- (TOTAL: `out` comes from pairs(groups) — equal counts kept that order; sort-ties: 97 ties, CART-1442)
    table.sort(out, function (a, b)
        local ca, cb = df.count(a[1]), df.count(b[1])
        if ca ~= cb then return ca > cb end
        if a[1].file ~= b[1].file then return a[1].file < b[1].file end
        if a[1].order ~= b[1].order then return a[1].order < b[1].order end
        return tostring(a[1].id) < tostring(b[1].id)
    end)
    return out
end

--- Layering: when imports between two top-level directories flow
--- overwhelmingly one way, the stragglers running against the current
--- are layering violations. Returns { {dom_from, dom_to, dom, against,
--- edges = {against-edges}}, ... }.
function M.layering(data, opts)
    local max_ratio = opts and opts.max_ratio or 0.25
    local function dir_of(f) return f:match('^([^/]+)/') or '.' end
    local mat, samples = {}, {}
    for _, e in ipairs(data.edges or {}) do
        if e.kind == 'import' then
            local a, b = dir_of(e.from), dir_of(e.to)
            if a ~= b then
                local k = a .. '\31' .. b
                mat[k] = (mat[k] or 0) + 1
                samples[k] = samples[k] or {}
                if #samples[k] < 6 then table.insert(samples[k], e) end
            end
        end
    end
    local out = {}
    for k, n in pairs(mat) do
        local a, b = k:match('^(.-)\31(.*)$')
        local rk = b .. '\31' .. a
        local m = mat[rk] or 0
        -- visit each unordered pair once, from the dominant side
        if m < n or (m == n and a < b) then
            if m > 0 and m <= n * max_ratio then
                out[#out + 1] = { dom_from = a, dom_to = b, dom = n,
                    against = m, edges = samples[rk] }
            end
        end
    end
    table.sort(out, function (x, y) return x.dom > y.dom end)
    return out
end

--- String-keyed FACTORIES (the declared factory pattern): verbs resolving many distinct literal keys to objects.
--- opts.min_sites / opts.min_keys override the pattern's 30 / 10.
function M.factories(data, opts) return M.match_pattern(M.PATTERNS.factory, data, opts) end

--- Evaluate a declared CALL pattern (PATTERNS.eval): every call whose callee is in `callee_in`; `bare`: not a method
--- and not qualified (its full name is its callee); `unresolved`: it resolved to no def.
function M.match_calls(P, data)
    local q = P.call
    local out = {}
    for _, c in callrec.each(data) do
        local callee = callrec.callee(c)
        local hit = q.callee_in[callee] and true or false
        if hit and q.bare then
            local full = callrec.full(c)
            hit = not callrec.method(c) and (full == nil or full == callee)
        end
        if hit and q.unresolved then hit = not callrec.to(c) end
        if hit then out[#out + 1] = c end
    end
    return out
end

--- eval and friends: the interpreter itself (the declared eval pattern).
function M.evals(data) return M.match_calls(M.PATTERNS.eval, data) end

return M
