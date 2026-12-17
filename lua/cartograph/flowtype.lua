-- cartograph.flowtype — WHAT VALUE REACHES A RECEIVER, BY FLOW (CART-1621: local type inference → record shapes).
--
-- An inclusion-based (Andersen) points-to analysis over a Lua tree: every value position is a PORT; objects — the
-- table constructors, the functions, and TYPE objects (`string`, a profile's `file` / `TSNode` …) — flow along
-- assignments, arguments to the parameters of the resolved callee (or, on the fly, of every function the callee
-- port holds), returns, `require` (the module's returned value), a `setmetatable(t, mt)` __index link (t's objects
-- read mt.__index's fields), `pcall` / `xpcall`, `for … in pairs / ipairs` (values: the `[]` field; keys: `{k}`).
-- Fields are per OBJECT; a dynamic-key load reads every field, and a function a dynamic-key store wrote may be any
-- member (CART-1726) — but `T[k] = S[k]` is a KEYED COPY, field to field. A profile's declared return types an external call's
-- result (tostring -> string, io.open -> file) and a method on a typed object (s:sub -> string, n:parent -> TSNode).
--
-- ★ WHY INCLUSION AND NOT UNIFICATION. Measured on lua/cartograph (the prototype): unification (Steensgaard) merged
-- every string with hazard.lua's string-API objects — 1572 wrong exact answers to 91 right; inclusion: 214 exact,
-- every one checked right (41 of them a function the name join never listed: at.lua's `C.sl` IS bytecol's returned
-- reader closure), 772 calls whose receiver is only ever a string.
--
-- ★ AN ANSWER IS A CLAIM ONLY WHEN NOTHING UNKNOWN REACHES THE RECEIVER. A port past CAP objects is `top` and that
-- spreads to whatever it flows into; code outside the tree — what load / loadstring / dofile and a require the tree
-- cannot map return — is EXT, and calling it returns EXT and hands it the arguments (CART-1707); with `open` (default),
-- a function a module exports takes EXT at its parameters (its callers are not all in the tree). A receiver holding
-- EXT or top gets no verdict. What the tree does not hold is a frontier, never a guess.
--
-- ★ THE CONTRACT — what a whole answer assumes of the code it cannot see (each clause pinned by a spec):
--   - a function outside the tree raises strings (pcall's second value, CART-1705);
--   - a profile-typed function (vim.*, string.*) writes nothing it is handed, and calls a function it is handed only
--     where a route models it (table.sort's comparator, __tostring; any such call's ERRORS reach the caller, CART-1708)
--     — `vim.tbl_map(f, t)` handing t's elements to f is not followed; UNKNOWN code (EXT) may write any field of what
--     it is handed and calls the functions among it with EXT — but not the globals table, which every code reaches —
--     unless an ENTRY CONTRACT the user declared for that module or site says less (M.contracts, CART-1861: every
--     answer it makes whole stands on it, R.assumes) — a site's contract holds at its call even where the call is lost,
--     its callee read from a field unknown code may write, but not past CAP (CART-1872);
--   - globals are named: a global read — an identifier, or a NAMED load off the globals table, `local G = _G; G.q`
--     (CART-1715) — sees `_G.q = v`, never a dynamic-key `_G[k] = v`, and a read by computed
--     name `_G[k]` sees dynamic-key writes and EXT, never the named globals (CART-1707: either widening made every
--     global read on the repo partial, or WoW w2's solve 15x slower); and _G never ESCAPES — a write through a value
--     the cap cut that may be _G is not followed (WoW passes _G as an argument: w3, 308 whole answers partial);
--   - getfenv(0) is the thread's environment: _G and what a setfenv at level 0 sets — outside code sets none (as
--     with any environment: the dump's thread-env / fixed-env, CART-1838; experiment no-getfenv0: every one set);
--   - _G takes a metatable only through a setmetatable target that holds nothing else (GE's clause: the slot is touched
--     by an access whose base is exactly {_G} — CART-1837, the user's decision 2026-10-26; experiment no-ge-meta: any);
--   - a call on a MEMBER of unknown code's value (a receiver load / an unmappable module returned) runs no tree code
--     and hands its arguments nowhere — a member of EXT is not EXT (CART-1715: 427 typed / string answers went
--     unknown when it was); a call the flow cannot resolve runs nothing (the name join is no input, CART-1689).
--
--   M.of(store, opts) -> R, cached per graph generation; R.verdict(c) -> nil | { kind = 'exact' | 'narrowed' |
--     'string' | 'typed', targets = { fn id … } (exact / narrowed), type = 'string' | <profile type> }
--   for a REFUSED-ambiguous call `x.m()` / `x:m()` (the calls the name join could not decide). R.stats: the counts.
local callrec = require 'cartograph.callrec'
local atr = require 'cartograph.at'
local tsutil = require 'cartograph.spec.tsutil'
local EMPTY_NODE = { child = function () return nil end, named_child = function () return nil end } -- (an absent child list: tsutil.inext over nothing)

local M = {}
M.CAP = 64
-- ★ EXPERIMENTS (USER 2026-10-17: "flowtype could have some experiments"): a variant of the solve is a NAMED switch, not a
-- patch made and reverted for one measurement — CART-1697's diagnostics were exactly that, three times in a day. Selected
-- by opts.exp (a set, or a comma list) or the environment, CARTOGRAPH_FLOWTYPE_EXP=name[=value],…, so an experiment
-- (cartograph.experiment) runs one as a CONDITION. An unknown name is an error, never ignored. The solve records what
-- ran in R.exp. An option a switch names (spread, order…) is set by it unless the caller set it.
M.EXPERIMENTS = {
    ['no-sinf'] = 'the string-method rule on an EMPTY receiver does not fire (CART-1697: an order source?)',
    ['no-ge-meta'] = 'the plain reading of _G\'s metatable slot: a setmetatable gives _G the metatable through ANY target that holds it. By default (the user\'s decision 2026-10-26, CART-1837) the solve applies GE\'s clause — the slot is touched only by an access whose base is exactly {_G}: a target that holds another value when _G reaches it does not set it (decided then, by what the target held). On WoW w3 a debug printer\'s `pcall(t[k], t)` had called AceDB\'s ResetDB with _G, and every undefined global read then called AceDB\'s __index: exact 175 -> 613, GE refusals 20,943 -> 1,679',
    ['no-getfenv0'] = 'the plain reading of getfenv(0): every environment any setfenv set (G7.FENVP), with a getfenv gap. By default (CART-1838) getfenv(0) is the THREAD\'s environment — the globals table and what a setfenv at a literal level 0 sets — with no gap; the dump states the clause thread-env when the solution shows no setfenv may set level 0, or keeps the gap at each site. On WoW w3 MySales\' `setmetatable(MS, {__index = getfenv(0)})` had linked __index to MS\'s 54 objects through FENVP: solve 161 / 169 -> 100 / 96 s, 19 verdicts gained and none lost, unknown 1,247 -> 1,037, dump gaps 61 -> 21',
    ['sinf-untainted'] = 'the string-method rule on an EMPTY receiver types its result but does not TAINT it: the hedge-free variant — a certifying consumer (flowpath) pairs it with the default dump and promotes an answer whole there when this one certifies (CART-1829, flowpath FLOW-0042)',
    spread = 'opts.spread: a saturated port saturates what it feeds, never drops out (CART-1741)',
    order = 'opts.order = asc | lifo | fifo: another worklist order, an instrument (CART-1697 order test)',
    selfseed = "opts.selfseed: a host-called method's self (CART-1715)",
    litkeys = 'opts.litkeys: constant-local keys and value-keyed instances (CART-1729)',
    ['loaded-globals'] = 'code a non-literal load returns reads and writes every global by name: the globals are tainted and their values escape — the sound reading; by default the dump states the contract `loaded-code` instead (CART-1796, the user\'s decision: vimruntime partial 384 -> 468, WoW w2 212 -> 513)',
    ['refl-scope'] = 'MEASUREMENT, stage 1 of scoped saturation (CART-1817, flowpath FLOW-0093): a port of the REFLECTION REGION — seeded at the computed-key / pairs / keys reads of package.loaded, flagged along copies, arguments, returns, cells and reads through a non-library base (the CART-1816 label\'s channels) — that passes CAP becomes a region top (G7.RTOP): it saturates as today, but its contents are not added to the escaped universe. Stage 2: the taint phase carries a per-top REGION mark (G7.REG) beside the ordinary taint, and a region port that is written through, called through or handed to a lost call escapes what its tops held (R.stats.rcap). Measured 2026-10-24, self tree with pkg-modules, CAP 64: 18 tops, 14 used, 459 of 465 module tables escaped as without it - keys read from a reflected module carry its mark (`m .. "." .. k` is a __concat call)',
    ['refl-nocap'] = 'MEASUREMENT: the reflection region\'s ports — every port the walk made in a file that uses package.loaded reflectively (a computed key, pairs, handed on as a value) — are exempt from CAP, so saturation inside the region does not escape every module (flowpath on CART-1816). Measured 2026-10-24 on cartograph\'s own tree with pkg-modules, CAP 64: 81 s / 2.5 GB -> 267 s / 10.9 GB and no dump — the file-wide region uncaps mixalg\'s algebra walkers too; scoped saturation is flowpath\'s FLOW-0093',
    ['pkg-modules'] = 'package.loaded also lists the tree\'s modules by name (sound: without it `package.loaded.m.x = a` is lost) — measured: a computed-key read of package.loaded (hot-spots, mixalg, packmap, self_oracle) merges every module into one port, it saturates, and saturation escapes every module (repo 938 rows partial, oracle exact RIGHT 32 -> 2), CART-1797',
    ['libs-escape'] = 'the library tables (each library, the string library, package, package.loaded) follow the escape closure as ordinary objects — the reading without the clause libraries-never-escape: runtime oracle with ctx, string RIGHT 92 -> 52, typed 124 -> 43 (CART-1797)',
    ['host-inst'] = 'a host model function is instanced per CALL SITE — walked again there (CART-1785: measured, vimruntime unknown 303 -> 390, +25 s; the reference for its summary)',
    expose = 'R.internals: the solver tables (top, pts, each, obinfo, tainted, probes, succ) for an instrument — not an API',
    loc = 'R.internals.loc: the statement (file:line) each port was made at, implies expose (CART-1697: where the blob forms)',
    trace = 'R.trace: the SOLVE as a bounded graph — ports folded onto their function, deliveries counted per (source, destination, kind), fan-in, saturation order, prototype replays (CART-1697)',
    ['strict-names'] = "a NAMED load reads only its field, never `[]` — the strict-global contract (a computed key never equals a named field) for every table, not only _G (CART-1697: the `[]` cells are the blob's back channel); unsound in principle, a contract",
    ['fhit-all'] = "the `.f` rule as it was before CART-1697's rule dialog: a call through a tainted load of `.f` taints the parameters of EVERY function stored as `.f`, not only _G's (for comparison)",
    ['strict-records'] = "a NAMED load on a RECORD skips `[]`; a MAP keeps it. A map site is a table constructor bound to a name its file indexes by computed key (`by_id = {}` with `b.by_id[id] = …`), decided before the solve (CART-1697)",
    callsite = 'a call binds a small closed function to an instance of its OWN per call site (as a generic for binds its iterator; CART-1697: the blob)',
    ['no-guard-filters'] = 'a type guard\'s then-block reads y itself, unfiltered — the reading before CART-1920. By default `if type(y) == "table" then … y …` emits ["filterType", x, y, tag, positive] and the block reads x (flowpath D21 / D51 / D52); default since vimruntime b48h E-certified with it (95ef44fd: 70 filters, 0 refused) and the 412 flowpath fixtures kept every verdict',
    ['guard-filters'] = 'the default since CART-1920 (accepted, no effect: scripts written while it was opt-in)',
}
local EXPOPT = { spread = true, order = true, selfseed = true, litkeys = true }
--- the active experiments of a solve -> { name = value } (true for a bare name); errors on an unknown name
-- ★ THE HOST AS PLAIN CODE (CART-1785, the user: "if a host function returns its parameter we should be able to encode
-- that or anything else we can know about plain code"). A runtime's HOST MODEL is a Lua file returning a table keyed by
-- profile signature key (`rawset`, `debug#getregistry`, `vim#split`): each value a function whose body says what the
-- host function does — returns an argument, builds a table, returns an existing object, calls a callback. The solve
-- walks it as code before the tree and a host call with a model calls it; a model is a SUPPLIED premise, stated in
-- the dump (`host-model`). The source of `runtime`'s model, or nil
local HOSTDIR = debug.getinfo(1, 'S').source:sub(2):match('^(.*)/flowtype%.lua$')
function M.hostmodel_src(runtime)
    local fd = runtime and HOSTDIR and io.open(HOSTDIR .. '/spec/hostmodel/' .. runtime .. '.lua', 'rb')
    if not fd then return nil end
    local src = fd:read('a'); fd:close()
    return src
end
-- (a runtime's host functions that ARE Lua: its own files, from spec/hostmodel/sources.lua, read under the profile's
-- `sig_source` — the runtime the profile was distilled from — skipping a file the tree holds itself (`have[rel]`):
-- { { label, src } … } in order, CART-1785 H2)
function M.hostmodel_sources(runtime, sig_source, have)
    local ok, cfg = pcall(dofile, (HOSTDIR or '') .. '/spec/hostmodel/sources.lua')
    local out = {}
    if not ok or type(cfg) ~= 'table' or type(sig_source) ~= 'string' then return out end
    -- (the profile names its runtime, `root:nvim-runtime`; this host says where it is — CART-2278)
    sig_source = require('cartograph.spec.profile').resolve_root(sig_source)
    if not sig_source then return out end
    for _, rel in ipairs(cfg[runtime] or {}) do
        if not (have and have[rel]) then
            local fd = io.open(sig_source .. '/' .. rel, 'rb')
            if fd then out[#out + 1] = { 'hostmodel:' .. runtime .. ':' .. rel, fd:read('a') }; fd:close() end
        end
    end
    return out
end
function M.experiments(opts)
    local out = {}
    local function add(name, v)
        if not M.EXPERIMENTS[name] then
            local known = vim.tbl_keys(M.EXPERIMENTS); table.sort(known)
            error(('flowtype: unknown experiment %q (known: %s)'):format(name, table.concat(known, ', ')), 3)
        end
        out[name] = v
    end
    local function list(sv)
        for item in tostring(sv):gmatch('[^,%s]+') do
            local k, v = item:match('^([^=]+)=(.*)$')
            add(k or item, v or true)
        end
    end
    local e = os.getenv('CARTOGRAPH_FLOWTYPE_EXP')
    if e and e ~= '' then list(e) end
    local x = opts and opts.exp
    if type(x) == 'string' then list(x) elseif type(x) == 'table' then for k, v in pairs(x) do if type(k) == 'number' then add(v, true) else add(k, v) end end end
    return out
end
-- ★ ENTRY-POINT CONTRACTS (CART-1861, arc CART-1858): a DECLARED promise about unknown code at one entry point, in
-- CART-1071's assumption shape (dir = suppress, basis = declared: `src` is required — a contract hides findings, so it
-- travels with a citation). It names the unknown code by the MODULE a require the tree cannot map loads (`module`:
-- the require's literal name; what that module returns, and what its members return, is its code) or by the SITE that
-- hands values over (`site`: `file:line:col`, column 0-based — a row of the entry-points report), and says what that
-- code does with what it is handed:
--   no-write     it writes no field of it, sets no metatable on it and keeps none of it: what it is handed does not
--                escape. It may still call a FUNCTION it is handed directly, with unknown arguments
--   no-callback  ... and calls none of it (only with no-write: what unknown code keeps escapes, and an escaped function
--                is called by the escaped-function rule whatever this one promises)
-- Where from: opts.contracts (the whole tree), and the scoped key `entry_contracts` (config.at by the file of the
-- require or the site: the most specific scope's list). What a contract does not say stays unknown — the call's
-- result is EXT still (what it returns, CART-1867). R.contracts is the LEDGER (every contract in force, and where it
-- met the tree); R.assumes(c) the contracts a whole answer STANDS ON (dropping one alone changes it), R.costs(c) the
-- contracts an answer is LESS KNOWN under (dropping one alone makes it more known: whole > partial > none).
-- ⚠ PAST CAP A CONTRACT IS NOT ONLY SUPPRESSION (CART-1874): what it keeps from escaping changes which ports pass CAP,
-- both ways. In the specs (CART-1875) it is the unknown-code hub: it holds what unknown code is handed, and a contract
-- that keeps one hand-out off it can keep it under CAP, so unknown code then calls the functions it holds with EXT. Not
-- on self: the hub is past CAP there with and without the contract, and how self's answers move is unmeasured
-- (CART-1874). On self, string.buffer's module contract saturates 348 ports and un-saturates 136: 10 partial answers lose their verdict (a receiver saturated:
-- unknown), 11 gain one, and with every site contracted as well one whole answer turns partial (an object escaped
-- through a newly saturated port). R.costs lists a loss under a contract only where dropping THAT ONE alone undoes it
-- (CART-1875): a loss two contracts cause together is under neither, as a gain is (FLOW-0123). R.gains(c) the
-- contracts a PARTIAL answer has its verdict from (dropping one alone leaves no verdict, CART-1876): neither whole, so not
-- in R.assumes, nor less known, so not in R.costs.
M.CLAUSES = {
    ['no-write'] = 'writes no field of what it is handed, sets no metatable on it, keeps none of it',
    ['no-callback'] = 'calls no function it is handed',
}
M.CFIELDS = { id = true, says = true, src = true, module = true, site = true, clauses = true }
function M.contract_check(c, where)
    local function bad(msg) error(('flowtype: entry contract %s (%s): %s'):format(type(c) == 'table' and tostring(c.id) or '?', where or 'opts.contracts', msg), 0) end
    if type(c) ~= 'table' then bad('not a table') end
    for k in pairs(c) do if not M.CFIELDS[k] then bad(('unknown field %q (known: clauses, id, module, says, site, src)'):format(tostring(k))) end end
    if type(c.id) ~= 'string' or c.id == '' then bad('`id` must name it') end
    if type(c.src) ~= 'string' or c.src:match('^%s*$') then bad('`src` is required: a contract hides findings, so it cites where the promise comes from') end
    if (c.module ~= nil) == (c.site ~= nil) then bad('exactly one of `module` (a require name) and `site` (file:line:col)') end
    if c.module ~= nil and (type(c.module) ~= 'string' or c.module == '') then bad('`module` is a require\'s literal name') end
    if c.site == '-' then bad('site `-` is a hand-out the solve made itself: it has no site to key on (CART-1868)') end
    if c.site ~= nil and (type(c.site) ~= 'string' or not c.site:match('^.+:%d+:%d+$')) then bad('`site` is file:line:col, column 0-based, as the entry-points report prints it') end
    if type(c.clauses) ~= 'table' or #c.clauses == 0 then bad('`clauses` lists what it promises: no-write [, no-callback]') end
    local has = {}
    for _, k in ipairs(c.clauses) do
        if not M.CLAUSES[k] then bad(('unknown clause %q (known: no-callback, no-write)'):format(tostring(k))) end
        has[k] = true
    end
    if not has['no-write'] then bad('no-callback needs no-write: what unknown code keeps escapes, and the escaped-function rule calls it') end
    return has
end
--- the contracts in force for `store` under `opts`: { at = fn(file) -> { mod = { [name] = c }, site = { [site] = c } },
--- all = { c … } (sorted by id), key = a string for M.of's cache }; each c = { rec, where, nocb }. Errors on a bad
--- record, two records under one id, or two scopes that disagree on a file's list.
function M.contracts(store, opts)
    opts = opts or {}
    local cfg = require 'cartograph.config'
    local drop = opts.drop_contracts or {}
    local byid, all = {}, {}
    local function admit(c, where)
        local has = M.contract_check(c, where)
        local o = byid[c.id]
        if o and not vim.deep_equal(o.rec, c) then error(('flowtype: two entry contracts named %q (%s, %s)'):format(c.id, o.where, where), 0) end
        if not o then
            o = { rec = c, where = where, nocb = has['no-callback'] or false }
            byid[c.id] = o
            all[#all + 1] = o
        end
        return o
    end
    local tree = {}
    for _, c in ipairs(opts.contracts or {}) do tree[#tree + 1] = admit(c, 'opts.contracts') end
    -- ★ AN ENGINE REGISTRATION IS A CONTRACT (CART-2396 Q1, the user's decision 2026-12-13: "Yes, fix it on cart-2396").
    -- `script.on_event(ev, h)`, `remote.add_interface(name, t)` and the other registration idioms are calls of a member
    -- of an outside value (`script` is EXT), so the call handed its handler to UNKNOWN code: the handler escaped, and its
    -- parameters held EXT beside the payload the engine seeding gives them (BNW: tainted ports 2,485 -> 5,746). The
    -- effects/1 artifact types these calls: the engine keeps what it is handed, writes none of it, and calls the handlers
    -- itself with their declared payload — which flowtype's engine seeding already models. So each registration SITE
    -- gets a contract, no-write + no-callback, cited to effects/1: nothing it is handed escapes, and no outside call
    -- reaches the handler. Only where the seeding applies (apieffects: the lua-factorio profile and an artifact for the
    -- tree's declared version), so a tree that is not seeded keeps today's sound reading.
    do
        local okE, EF = pcall(function () return require('cartograph.apieffects').for_store(store) end)
        if okE and EF and store and store.data then
            local prof = require('cartograph.spec.profile').load('lua-factorio')
            local verbs = {}
            for _, t in ipairs((prof or {}).templates or {}) do verbs[t.verb] = true end
            local A, callrec = require 'cartograph.at', require 'cartograph.callrec'
            for _, c in ipairs(store.data.calls or {}) do
                local full = callrec.full(c) or callrec.callee(c)
                if full and verbs[full] and c.file and c.at then
                    local site = ('%s:%d:%d'):format(c.file, A.sl(c.at), A.sc(c.at))
                    tree[#tree + 1] = admit({ id = 'engine-registration:' .. site, site = site,
                        clauses = { 'no-write', 'no-callback' },
                        src = ('effects/1 (factorio %s, tools/effectsdistill.lua): the engine keeps what %s is handed, writes none of it, and calls its handlers with their declared payload, which flowtype seeds (CART-2396)')
                            :format(EF.application_version, full) }, 'effects/1')
                end
            end
        end
    end
    local scoped = false
    if type(cfg.scoped) == 'table' then
        for _, e in ipairs(cfg.scoped_entries()) do
            local l = e.values.entry_contracts
            if l ~= nil then scoped = true; for _, c in ipairs(l) do admit(c, 'scope ' .. tostring(e.name)) end end
        end
    end
    if cfg.entry_contracts ~= nil then scoped = true; for _, c in ipairs(cfg.entry_contracts) do admit(c, 'setup') end end
    table.sort(all, function (a, b) return a.rec.id < b.rec.id end)
    local memo = {}
    local root = store and store.data and store.data.root
    -- ★ GROUPED ONCE (CART-1873): the tree's module contracts in one list, its site contracts by their FILE — at(file)
    -- had matched every record's site against every file: WoW w3, 2,036 files x 368,784 contracts, 631 s. In the
    -- records' own order, so a later record of one key still wins, as before; the scoped ones still come after
    local tmods, tsites = {}, {}
    for _, o in ipairs(tree) do
        if o.rec.module then tmods[#tmods + 1] = o
        else
            local f = o.rec.site:match('^(.+):%d+:%d+$')
            local l = tsites[f]; if not l then l = {}; tsites[f] = l end
            l[#l + 1] = o
        end
    end
    local function at(file)
        local m = memo[file or false]
        if m then return m end
        m = { mod = {}, site = {} }
        local function take(o)
            if drop[o.rec.id] then return end
            if o.rec.module then m.mod[o.rec.module] = o
            elseif o.rec.site:match('^(.+):%d+:%d+$') == file then m.site[o.rec.site] = o end
        end
        for _, o in ipairs(tmods) do take(o) end
        for _, o in ipairs(file and tsites[file] or {}) do take(o) end
        if scoped and file then
            local p = (root and file:sub(1, 1) ~= '/') and (root .. '/' .. file) or file
            local v, prov = cfg.at(p, 'entry_contracts')
            if prov and prov.source == 'ambiguous' then
                error(('flowtype: scopes disagree on entry_contracts for %s: %s'):format(file, (vim.inspect(prov.entries):gsub('%s+', ' '))), 0)
            end
            for _, c in ipairs(v or {}) do take(byid[c.id]) end
        end
        memo[file or false] = m
        return m
    end
    local key = ''
    if #all > 0 then
        local ids, dl = {}, {}
        -- (each record's FIELDS joined — a full, ordered encoding; vim.inspect per record was 10.9 s on w3, CART-1873)
        local function enc(r)
            local cl = {}
            for i, k in ipairs(r.clauses) do cl[i] = tostring(k) end
            local says = r.says
            if type(says) ~= 'string' and says ~= nil then says = (vim.inspect(says):gsub('%s+', ' ')) end
            return table.concat({ r.id, r.module or '', r.site or '', table.concat(cl, ','), r.src, says or '' }, '\1')
        end
        for _, o in ipairs(all) do ids[#ids + 1] = enc(o.rec) end
        for k in pairs(drop) do dl[#dl + 1] = k end
        table.sort(dl)
        key = '+ec:' .. table.concat(ids, ';') .. (scoped and ('@' .. (vim.inspect(cfg.scoped):gsub('%s+', ' '))) or '') .. '-' .. table.concat(dl, ',')
    end
    return { at = at, all = all, key = key }
end
-- (a binary operator's metamethod — run with both operands when either carries it, CART-1702; `a > b` is `b < a`)
local METAOP = { ['+'] = '__add', ['-'] = '__sub', ['*'] = '__mul', ['/'] = '__div', ['%'] = '__mod', ['^'] = '__pow',
    ['..'] = '__concat', ['//'] = '__idiv', ['&'] = '__band', ['|'] = '__bor', ['~'] = '__bxor', ['<<'] = '__shl',
    ['>>'] = '__shr', ['=='] = '__eq', ['~='] = '__eq', ['<'] = '__lt', ['<='] = '__le', ['>'] = '__lt', ['>='] = '__le' }
local CMPOP = { ['=='] = true, ['~='] = true, ['<'] = true, ['<='] = true, ['>'] = true, ['>='] = true }
-- ★ A SCALAR HAS NO FIELD TO WRITE: `s.body = f` on a string, number or boolean raises, so a program that gets past
-- the store did not hold one there (CART-1643's reading, for stores). The shared `type:string` object had collected
-- derive.lua's functions as `.body` that way, a call `t.body(…)` on a list walker reached them, and their returns
-- snowballed the walker's parameter past CAP — the store module escaped through it and every `store.node` answer
-- read partial (CART-1683)
local SCALAR = { string = true, number = true, integer = true, boolean = true, ['nil'] = true }
-- ★ ONE EMPTY TABLE FOR EVERY ABSENT LIST (CART-1656's allocation census): `ipairs(loads[p] or {})` in the solve loop
-- built a fresh empty table per port per visit — 16 M of the 27 M tables one solve of lua/cartograph allocated were
-- such fallbacks. Iterated only: NEVER written
local NOTHING = setmetatable({}, { __newindex = function () error('flowtype: NOTHING is read-only') end })
-- ★ DENSE SETS (CART-1643): a set past M.BIG objects becomes a BITSET (LuaJIT FFI uint32 words), and so does a delta,
-- so a big delta moves along an edge as a word loop (new = delta & ~target) instead of one hash probe per object —
-- the complete solve of arktype offered objects 14.7 BILLION times to add 52 M. M.BIG > M.CAP: under the default cap
-- no set ever becomes dense, and a solve that saturates nothing has one answer whatever its representation.
M.BIG = 128
local ffi = require 'ffi'
local bit = require 'bit'
local band, bor, bnot, lshift, rshift = bit.band, bit.bor, bit.bnot, bit.lshift, bit.rshift
local U32 = ffi.typeof('uint32_t[?]')
local POP8 = {}
for i = 0, 255 do local c, x = 0, i; while x > 0 do c = c + band(x, 1); x = rshift(x, 1) end; POP8[i] = c end
local function pop32(x)
    return POP8[band(x, 255)] + POP8[band(rshift(x, 8), 255)] + POP8[band(rshift(x, 16), 255)] + POP8[band(rshift(x, 24), 255)]
end
-- (lo / hi: the words that may be non-zero — a delta is usually a few words of a wide set)
local function bs_new(nw) return { bs = U32(nw), nw = nw, lo = nw, hi = -1 } end
local function bs_grow(b, need)
    if need <= b.nw then return end
    local nw = math.max(need, b.nw * 2)
    local nb = U32(nw)
    ffi.copy(nb, b.bs, b.nw * 4)
    b.bs, b.nw = nb, nw
end
local function bs_test(b, o)
    local w = rshift(o, 5)
    if w >= b.nw then return false end
    return band(b.bs[w], lshift(1, band(o, 31))) ~= 0
end
local function bs_set(b, o) -- -> true when o was not there
    local w = rshift(o, 5)
    if w >= b.nw then bs_grow(b, w + 1) end
    local m = lshift(1, band(o, 31))
    local v = b.bs[w]
    if band(v, m) ~= 0 then return false end
    b.bs[w] = bor(v, m)
    if w < b.lo then b.lo = w end
    if w > b.hi then b.hi = w end
    return true
end
local function bs_iter(b) -- the objects, ascending
    local w, word, base = b.lo - 1, 0, 0
    local hi = b.hi
    return function ()
        while word == 0 do
            w = w + 1
            if w > hi then return nil end
            word = b.bs[w]; base = w * 32
        end
        local low = band(word, -word)
        local i, t = 0, low
        while band(t, 1) == 0 do t = rshift(t, 1); i = i + 1 end
        word = band(word, bnot(low))
        return base + i
    end
end

-- (a STRING-keyed table walked in ONE order: LuaJIT seeds its string hash per process, so `pairs` over field names
-- walks differently in every run — and while a saturated port drops out, the walk order decides which objects reached
-- downstream before it saturated: arktype read 456 / 413 / 422 exact answers in three runs of one input)
local function sorted(t)
    local ks = {}
    for k in pairs(t) do ks[#ks + 1] = k end
    -- (string keys compare as themselves — the same order tostring gave, without a tostring per comparison: it was
    -- 9% of a near-complete solve)
    if #ks > 1 then
        table.sort(ks, function (a, b)
            if type(a) == 'string' and type(b) == 'string' then return a < b end
            return tostring(a) < tostring(b)
        end)
    end
    local i = 0
    return function ()
        i = i + 1
        local k = ks[i]
        if k ~= nil then return k, t[k] end
    end
end
M.sorted = sorted

local function build(store, opts)
    opts = opts or {}
    local open = opts.open ~= false
    local t0 = vim.uv.hrtime()
    -- ── the solver: ports are ints, objects are ints ────────────────────────────────────────────────
    local N, NO = 0, 0
    local pts, cnt, top, delta = {}, {}, {}, {}
    local succ, loads, stores, calls, mflows, protos_at = {}, {}, {}, {}, {}, {}
    -- (CART-1843, flowpath FLOW-0117: a port's LOADS and CALLS as append-order linked lists in one strided array each,
    -- not a table per record plus a list table per port. loads[x] / calls[x]: the LAST record (circular, see below).
    -- G7.LREC: f, dst, strict, next (4 slots); G7.CREC: args, res, site, cerr, next (5); false for nil. In G7, cached
    -- per function: the builder is at Lua's 200-local limit)
    local ofield, protos, fnports, obinfo = {}, {}, {}, {}
    local TYPEOBJ, TNAME = {}, {} -- (type objects: below, with typeobj)
    local typeobj
    -- ★ LUA'S HIDDEN VALUE ROUTES (CART-1699): a function reached as a Lua `__index` (LUAIDX: an index port a lua
    -- setmetatable made — JS prototypes are never called) is CALLED by a load that falls through to it (IDXFN: table ->
    -- its __index functions); OBJPORT / KEYPORT hold the (table, key) arguments it is called with. idxcall is set below
    local LUAIDX, IDXFN, OBJPORT, KEYPORT = {}, {}, {}, {}
    -- (METAH: a handler port -> its metamethod name; MTSTORES: every setmetatable's { target, metatable } ports — what
    -- decides whether a tainted handler port can be missing anything, see the taint loop)
    local METAH, MTSTORES = {}, {}
    -- (CART-1708: where an error raised by tree code that a LOAD runs — an __index function — goes: the load site's
    -- function's error port, LOADERR[load result]; WALKERR is the walker's current one. ARGERR: a call's argument
    -- port -> the error ports a function value arriving there carries into — a builtin may call it)
    local LOADERR, ARGERR, WALKERR = nil, {}, nil -- (LOADERR as runs, G7.lerget)
    -- (CART-1707: EXTCALL — what UNKNOWN code (a call of EXT: load / loadstring / dofile, a module outside the tree)
    -- is handed; it may call every function arriving there with unknown arguments, and write or re-metatable every
    -- object. GOBJ / GPORT — the globals table, whose fields the globals are. Set below, with port)
    local G7 = {} -- (EXTCALL, GOBJ, GPORT, gport, gread: one local — the builder is at Lua's 200-local limit)
    G7.LREC, G7.CREC = {}, {}
    -- (the lists are CIRCULAR - loads[x] / calls[x] / stores[x] / ARGERR[ap] hold the LAST record, whose next is the
    -- first: appending stays O(1) without tail tables. A walk stops at the list's current last record, read after its
    -- body where the linear walk read next after it, before where it read next before)
    -- (a port's STORES as LREC is: G7.SREC f, v, next; an argument port's ERROR ports as G7.AREC ce, next; the last
    -- record at stores[x] / ARGERR[ap])
    G7.SREC, G7.AREC = {}, {}
    -- (a call record's PLAIN argument list - positional ports, maybe `spread`, nothing else - pooled in G7.APOOL as
    -- n, spread (0: none), a1 .. an; the record's args slot holds the offset. G7.argsat(off): the list as a table again)
    G7.APOOL = {}
    -- (LOADERR as RUNS along port order - a load's result port is made by field(), in increasing order, and only
    -- such ports are looked up: G7.LERS the first port of a run, G7.LERV its error port, false for none)
    G7.LERS, G7.LERV = {}, {}
    function G7.lerset(p, e)
        local S, V = G7.LERS, G7.LERV
        local n = #S
        if e == nil then e = false end
        if (n == 0 and e ~= false) or (n > 0 and V[n] ~= e) then S[n + 1] = p; V[n + 1] = e end
    end
    function G7.lerget(p)
        local S = G7.LERS
        local lo, hi = 1, #S
        if hi == 0 or S[1] > p then return nil end
        while lo < hi do local mid = math.floor((lo + hi + 1) / 2); if S[mid] <= p then lo = mid else hi = mid - 1 end end
        local e = G7.LERV[lo]
        if e == false then return nil end
        return e
    end
    function G7.argsat(off)
        local AP, t = G7.APOOL, {}
        for i = 1, AP[off] do t[i] = AP[off + 1 + i] end
        if AP[off + 1] > 0 then t.spread = AP[off + 1] end
        return t
    end
    function G7.ldlist(t) -- (a port's loads as { f, dst, strict } records, for the cold paths; t: the last record)
        local LREC, l = G7.LREC, {}
        local i = t and LREC[t + 3]
        while i do l[#l + 1] = { LREC[i], LREC[i + 1], LREC[i + 2] }; if i == t then break end; i = LREC[i + 3] end
        return l
    end
    -- (the experiments: G7.EXP, and the options they name — on a copy, the caller's table is never written)
    do
        local ex = M.experiments(opts)
        G7.EXP = ex
        G7.LOCP, G7.CURLOC = (ex.loc or opts.dump) and {} or nil, nil -- (experiment `loc`, and the dump's port names: port -> the statement the walk was at, CART-1824)
        -- (experiment `trace`: PFN port -> function, OFN object -> function, E deliveries, IN fan-in, SAT first saturation)
        G7.TR = ex.trace and { PFN = {}, OFN = {}, E = {}, IN = {}, SAT = {}, NSAT = {}, REPLAY = {}, NODE = {}, seq = 0 } or nil
        G7.CURFN, G7.TSRC, G7.TKIND = nil, nil, nil
        local o2
        for k in pairs(EXPOPT) do
            if ex[k] ~= nil and opts[k] == nil then o2 = o2 or setmetatable({}, { __index = opts }); o2[k] = ex[k] end
        end
        if o2 then opts = o2 end
    end
    -- (opts.dump: the program in the core IR, with this solve's solution — flowdump.lua, CART-1710. G7.mu runs a builtin
    -- translated by hand with its inner primitives MUTED; G7.ins / G7.gap record into the current function)
    if opts.dump then G7.REC = require('cartograph.flowdump').recorder(); G7.M = 0; G7.INSAT = {}; G7.PFN = {} end -- (PFN: each port's creating function, for the dump's `declares`, CART-1987)
    -- ★ ENVIRONMENTS THROUGH THE CLOSURE SLOT (CART-1775 tier 2, flowpath D19): opts.envk — set by the dump's own re-solve
    -- when a setfenv may target a tree closure — gives each function an ENVIRONMENT PORT (G7.EP: the objects its `self`'s
    -- slot ENVK may hold: _G, and every environment a setfenv applied to it or to a function it was created in); its global
    -- reads and writes go through that port, so `setfenv(1, ns)` sends a later `function y() end` into ns. Only for a dump
    G7.ENVK = (opts.dump and opts.envk) and true or nil
    function G7.mu(f)
        if not G7.REC then return f() end
        G7.M = G7.M + 1
        local r = f()
        G7.M = G7.M - 1
        return r
    end
    function G7.cur() local st = G7.FNS; local fp = st and st[#st]; return fp and fp.id or G7.CK end
    function G7.ins(ins, tag) if G7.REC and G7.W then G7.REC.ins(G7.cur(), ins, tag) end end
    function G7.gap(kind, vars) if G7.REC and G7.W then G7.REC.gap(G7.cur(), kind, vars, G7.CK) end end
    local idxcall
    -- ★ A FIELD'S READERS ARE IMPLICIT (CART-1643, to make the solver SMALLER): a load of x.f READS field f of every
    -- object at x, and materializing that as an edge per (object, load) was 96% of all edges — 10.96 M of 11.38 M on
    -- lua/cartograph, 339 MB. Instead each object keeps the loads that read it, rd[o] = { [f] = { [dst] = strict } }
    -- (a non-strict named load also under NS: it reads `[]` too), and a field port's new objects go to its readers.
    local rd, fowner, fname = {}, {}, {}
    -- (an object's field names in ONE order, cached until it gains a field: a dynamic load walks them per object)
    local okeys_cache = {}
    local function okeys(o)
        local l = okeys_cache[o]
        if l then return l end
        l = {}
        for f in pairs(ofield[o] or NOTHING) do l[#l + 1] = f end
        table.sort(l)
        if #l >= 8 then okeys_cache[o] = l end -- (a short list is recomputed)
        return l
    end
    local NS = '\0ns'
    local wl, inwl, head, tail = {}, {}, 1, 0
    -- ★ A FUEL BUDGET (CART-1706): termination BY CONSTRUCTION — after `fuel` worklist steps (opts.fuel, or
    -- CARTOGRAPH_FLOWTYPE_FUEL; per pass) the solve stops and every port still queued is UNFINISHED: its pending
    -- objects escape and it seeds the taint, as a saturated port does, so a whole answer read through none of them is
    -- unaffected by the work left (the flowpath Lean plan's 9.1). stats.fuel_cut counts them
    local FUEL = tonumber(opts.fuel or os.getenv('CARTOGRAPH_FLOWTYPE_FUEL') or '')
    local OUT = false
    local walking, NW, NOW = true, 0, 0
    local function new() N = N + 1; if G7.LOCP then G7.LOCP[N] = G7.CURLOC end; if G7.TR then G7.TR.PFN[N] = G7.CURFN end; if G7.PFN then G7.PFN[N] = G7.CURFN end; if G7.PORTFILE then G7.PORTFILE[N] = G7.WALKFILE end; return N end
    -- (experiment refl-nocap: a port of a reflecting file is exempt from CAP)
    function G7.capped(p) return not (G7.PORTFILE and G7.REFLFILE[G7.PORTFILE[p] or false]) end
    local function newobj(info) NO = NO + 1; obinfo[NO] = info; if G7.TR then G7.TR.OFN[NO] = G7.CURFN end; if G7.OBJFN then G7.OBJFN[NO] = G7.WALKFN or false end; return NO end
    -- (an object named stably: one the walk made by its number, one the solve made — a type object — by its info)
    local function okey(o) return o <= NOW and o or tostring(obinfo[o]) end
    -- ★ THE SCHEDULE IS A STABLE ORDER, not a stack: a port saturating mid-solve has handed downstream whatever it
    -- held when it was processed, so the answer depends on the order ports are processed in. The worklist is a heap
    -- over an order an unrelated edit does not change: ports the walk made by number (files are walked sorted, so
    -- adding a file shifts numbers but keeps every other port's relative order), then the solve's field ports by their
    -- object (a walk object by number, a solve object by its info) and field name. Two ports no flow connects are
    -- processed in the same relative order whatever else the tree holds. (`opts.order` = 'asc' / 'lifo' / 'fifo':
    -- other orders, an INSTRUMENT — how much an answer depends on the schedule)
    local order = opts.order
    local LATE = { math.huge, '' } -- (a port made after the walk other than a field port: last, by number)
    local less
    less = function (a, b)
        local wa, wb = walking or a <= NW, walking or b <= NW
        if wa and wb then return a < b end
        if wa then return true end
        if wb then return false end
        -- ({ okey(owner), field } recomputed - every field port made after the walk had it stored, the same)
        local oa, ob = fowner[a], fowner[b]
        local x1, x2, y1, y2 = LATE[1], LATE[2], LATE[1], LATE[2]
        if oa then x1, x2 = okey(oa), fname[a] end
        if ob then y1, y2 = okey(ob), fname[b] end
        if x1 ~= y1 then
            if type(x1) == type(y1) then return x1 < y1 end
            return type(x1) == 'number'
        end
        if x2 ~= y2 then return x2 < y2 end
        return a < b
    end
    -- (DESCENDING: the latest port first — what a stack did, depth-first, so a value travels before a helper fills;
    -- ascending saturated more receivers: lroot string verdicts 673 vs 567, arktype class exact-right 330 vs 326)
    if order ~= 'asc' then
        local asc = less
        less = function (a, b) return asc(b, a) end
    end
    if order == 'asc' or order == 'desc' then order = nil end
    local function push(p)
        if inwl[p] then return end
        inwl[p] = true
        tail = tail + 1; wl[tail] = p
        if order then return end
        local i = tail
        while i > 1 do
            local j = math.floor(i / 2)
            if not less(wl[i], wl[j]) then break end
            wl[i], wl[j] = wl[j], wl[i]; i = j
        end
    end
    local function pop()
        local p
        if order == 'fifo' then p = wl[head]; wl[head] = nil; head = head + 1; return p end
        if order == 'lifo' then p = wl[tail]; wl[tail] = nil; tail = tail - 1; return p end
        p = wl[1]
        wl[1] = wl[tail]; wl[tail] = nil; tail = tail - 1
        local i = 1
        while true do
            local l, r, m = 2 * i, 2 * i + 1, i
            if l <= tail and less(wl[l], wl[m]) then m = l end
            if r <= tail and less(wl[r], wl[m]) then m = r end
            if m == i then break end
            wl[i], wl[m] = wl[m], wl[i]; i = m
        end
        return p
    end
    -- (SPREAD: a saturated port makes everything it flows into unknown — sound, and measured to blank 1252 of 3674
    -- receivers on lua/cartograph: a registration helper `cmd(name, fn)` takes every handler at one parameter, and
    -- context-insensitive flow carries that set everywhere the helper's value goes. Off by default: a saturated port
    -- DROPS OUT — its objects are not propagated — and a verdict is a claim over the flows kept, which every sampled
    -- verdict held. Consumers hedge it (~). Context sensitivity for such helpers is the real fix.)
    local spread = opts.spread == true
    -- (ESCAPED: an object that reached a saturated port — from there it may go anywhere the solve no longer follows:
    -- written through, called through. See PARTIAL below)
    local escaped = {}
    -- (opts.explain: the saturated port each object ESCAPED through first, or { carrier object } for a field or
    -- prototype that escaped with it: R.escape_of)
    local ESCAT = (opts.explain or opts.dump) and {} or nil -- (and the dump's answers: pesc / pescvia, CART-1824)
    G7.ESCREL = ESCAT and {} or nil -- (an object escmore released: the tainted port whose rule did — not a saturation, CART-1824)
    -- (opts.explain: where UNKNOWN CODE'S VALUE first arrived at each port, CART-1867 — G7.XARR[x][p] for x = EXT and each
    -- module contract's own: the port it came from (G7.ESRC, set around every delivery), a ROOT record { kind, … } where
    -- the solve made it (a call of unknown code, a require or load, a dynamic _G[k] read, …), false where neither was
    -- known — R.stats.xnosrc counts those, a delivery path the recorder does not cover)
    G7.XARR = opts.explain and {} or nil
    G7.LKU = G7.XARR and {} or nil -- (call -> why its member lookup is unknown, CART-1877)
    G7.PVIA = G7.XARR and {} or nil -- (object -> unknown-code prototype -> the port that linked it, CART-1880)
    -- (opts.explain: every store a HOST object refused by its kind — CART-1761's rule, the edge the solve does not make —
    -- per type and field, with the stores' sites: R.host_store_drops, so the rule can be ASKED for, CART-2045. SSITE: a
    -- recorded store's site, for one dropped when an object arrives later)
    G7.HDROP = opts.explain and {} or nil
    G7.SSITE = opts.explain and {} or nil
    local SATSNAP = {}
    local function settop(p)
        if top[p] then return end
        local s = pts[p]
        if ESCAT then
            if type(s) == 'number' then ESCAT[s] = ESCAT[s] or p
            elseif s and s.bs then for o in bs_iter(s) do ESCAT[o] = ESCAT[o] or p end
            elseif s then for o in pairs(s) do ESCAT[o] = ESCAT[o] or p end end
        end
        local EO = G7.EORIG
        if G7.RG and G7.RG[p] then G7.RTOP[p] = true; G7.rheld(s, p) -- (refl-scope: a region top escapes nothing, CART-1817)
        elseif type(s) == 'number' then escaped[s] = true; EO[s] = EO[s] or p
        elseif s and s.bs then for o in bs_iter(s) do escaped[o] = true; EO[o] = EO[o] or p end
        elseif s then for o in pairs(s) do escaped[o] = true; EO[o] = EO[o] or p end end
        if opts.keepsat then
            local snap = {}
            if type(s) == 'number' then snap[1] = s elseif s and s.bs then for o in bs_iter(s) do snap[#snap + 1] = o end elseif s then for o in pairs(s) do snap[#snap + 1] = o end end
            SATSNAP[p] = snap
        end
        if G7.TR then local tr = G7.TR; tr.seq = tr.seq + 1; local nd = G7.trnode(p); tr.SAT[nd] = tr.SAT[nd] or tr.seq; tr.NSAT[nd] = (tr.NSAT[nd] or 0) + 1 end
        if p == G7.EXTCALL then G7.xheld(s) end
        top[p] = true; pts[p] = nil; delta[p] = nil
        if spread then push(p) end
    end
    -- (a port's objects: ONE object is the number itself, more a set — most ports hold one, and a table per port was
    -- the memory: 1.3 GB on lua/cartograph)
    local EMPTY = {}
    local function one(st, ctl) if ctl == nil then return st end end
    -- (a delta's objects, a number or a list, without a table for the one-object case)
    G7.one_i = function (n, i) if i == 0 then return 1, n end end -- (on G7: the builder is at Lua's 200-local limit, CART-2042)
    local function dit(d) if type(d) == 'number' then return G7.one_i, d, 0 end return ipairs(d) end
    -- (a port's successors, a number or a set, as pairs would give them)
    G7.one_k = function (n, k) if k == nil then return n end end
    local function sit(s) if type(s) == 'number' then return G7.one_k, s, nil end return next, s or NOTHING, nil end
    local function each(p)
        local s = pts[p]
        if s == nil then return next, EMPTY, nil end
        if type(s) == 'number' then return one, s, nil end
        if s.bs then return bs_iter(s) end
        return next, s, nil
    end
    local function has(p, o)
        local s = pts[p]
        if type(s) == 'number' then return s == o end
        if s and s.bs then return bs_test(s, o) end
        return s ~= nil and s[o] == true
    end
    local function tobits(p) -- p's set as a bitset
        local s = pts[p]
        if type(s) == 'table' and s.bs then return s end
        local b = bs_new(rshift(NO, 5) + 2)
        if type(s) == 'number' then bs_set(b, s); cnt[p] = 1 elseif s then for o in pairs(s) do bs_set(b, o) end else cnt[p] = 0 end -- (a number's count, 1, was implied)
        pts[p] = b
        return b
    end
    local function dbits(p) -- p's pending delta as a bitset
        local d = delta[p]
        if type(d) == 'table' and d.bs then return d end
        local b = bs_new(rshift(NO, 5) + 2)
        if type(d) == 'number' then bs_set(b, d) elseif d then for _, o in ipairs(d) do bs_set(b, o) end end
        delta[p] = b
        return b
    end
    local function addobj(p, o)
        if top[p] then if p == G7.EXTCALL then G7.XHB[o] = true end; if not (G7.RTOP and G7.RTOP[p]) then if not escaped[o] then G7.EORIG[o] = G7.EORIG[o] or G7.eorigin(p) end; escaped[o] = true; if ESCAT then ESCAT[o] = ESCAT[o] or p end else G7.rheld(o, p) end; return end
        local s = pts[p]
        local n -- (cnt holds only a SET's count - a number in pts is one object)
        if s == nil then pts[p] = o; n = 1
        elseif type(s) == 'number' then
            if s == o then return end
            pts[p] = { [s] = true, [o] = true }; cnt[p] = 2; n = 2
        elseif s.bs then
            if not bs_set(s, o) then return end
            n = cnt[p] + 1; cnt[p] = n
        else
            if s[o] then return end
            s[o] = true
            n = cnt[p] + 1; cnt[p] = n
            if n > M.BIG then tobits(p) end
        end
        if G7.TR and G7.TSRC then G7.trbump(G7.TSRC, p, G7.TKIND) end
        if G7.XARR then local xr = G7.XARR[o]; if xr and xr[p] == nil then xr[p] = G7.ESRC or false end end
        if n > M.CAP and G7.capped(p) then return settop(p) end
        -- (a port's pending delta as its objects are: ONE object is the number itself, more a list, many a bitset — most
        -- deltas hold one object, and a list per port per round was the allocation census's top site, 1.3 M per run)
        local d = delta[p]
        if d == nil then delta[p] = o
        elseif type(d) == 'number' then delta[p] = { d, o }
        elseif d.bs then bs_set(d, o)
        else
            d[#d + 1] = o
            if #d > M.BIG then dbits(p) end
        end
        push(p)
    end
    function G7.eroot(p, o, root) -- (o delivered into p by the solve itself: a root of its arrival, CART-1867)
        if not G7.XARR then return addobj(p, o) end
        local es = G7.ESRC; G7.ESRC = root; addobj(p, o); G7.ESRC = es
    end
    -- the bitset d into q: word by word, what was new becomes q's delta
    local function addbits(q, d)
        if top[q] then if q == G7.EXTCALL then G7.xheld(d) end; if not (G7.RTOP and G7.RTOP[q]) then for o in bs_iter(d) do if not escaped[o] then G7.EORIG[o] = G7.EORIG[o] or G7.eorigin(q) end; escaped[o] = true; if ESCAT then ESCAT[o] = ESCAT[o] or q end end else G7.rheld(d, q) end return end
        local t = tobits(q)
        if t.nw < d.nw then bs_grow(t, d.nw) end
        local tb, db = t.bs, d.bs
        local dd, added = nil, 0
        for w = d.lo, d.hi do
            local x = db[w]
            if x ~= 0 then
                local tv = tb[w]
                local nw = band(x, bnot(tv))
                if nw ~= 0 then
                    tb[w] = bor(tv, nw)
                    if w < t.lo then t.lo = w end
                    if w > t.hi then t.hi = w end
                    if not dd then dd = dbits(q); if dd.nw < d.nw then bs_grow(dd, d.nw) end end
                    dd.bs[w] = bor(dd.bs[w], nw)
                    if w < dd.lo then dd.lo = w end
                    if w > dd.hi then dd.hi = w end
                    added = added + pop32(nw)
                end
            end
        end
        if added > 0 then
            if G7.XARR then for x, xr in pairs(G7.XARR) do if xr[q] == nil and bs_test(d, x) then xr[q] = G7.ESRC or false end end end
            cnt[q] = (cnt[q] or 0) + added
            if cnt[q] > M.CAP and G7.capped(q) then return settop(q) end
            push(q)
        end
    end
    -- CART-1742: ALL SATURATED PORTS ARE ONE ⊤ NODE. A saturated destination only marks what reaches it escaped,
    -- so a source feeding any number of them feeds the canonical ⊤ port once (G7.TOPL; G7.TOPS for a strict reader)
    -- (CART-1742, measured in flowpath probes/solver: 92-99.5% of deliveries hand a port an object it already holds, most
    -- into SATURATED ports where a delivery only marks escaped; the dump is byte-identical with it. opts.top1 = false /
    -- env CARTOGRAPH_TOP1=0: one top port per saturated port, as before; off under opts.explain, which names each)
    if opts.top1 ~= false and os.getenv('CARTOGRAPH_TOP1') ~= '0' and not ESCAT then
        G7.TOPL, G7.TOPS = -1, -2; top[-1] = true; top[-2] = true -- (no port number: the walk's numbering is unchanged)
    end
    -- (refl-scope, CART-1817: a REGION TOP stays its own port — collapsed into ⊤ it escaped what it held, and the scope
    -- held only under opts.explain, which turns the collapse off: stage 1's 459 -> 72 escaped modules were measured so,
    -- the oracle without it. What each region top holds is recorded, G7.RHB[top] — for the capability gate to escape,
    -- and for the dump's region roots — and whether it held a TABLE or a FUNCTION, G7.RHT[top]: a top that held only
    -- values of a type, the module NAMES a walk over package.loaded's keys collects, reflects nothing a store, a call or
    -- a hand-out could reach)
    -- (a top that stays its OWN port, not collapsed into ⊤: a region top, and the unknown-code sink G7.EXTCALL — what is
    -- handed to load or a module outside the tree is recorded past CAP, G7.XHB, for the unknown-code rule: collapsed or
    -- dropped by settop it reached that rule as nothing, on every corpus, CART-1850)
    function G7.owntop(q) return q == G7.EXTCALL or G7.RTOP ~= nil and G7.RTOP[q] == true end
    G7.XHB = {}
    -- (CART-1859: the ENTRY POINTS' sites. A walked call's first result port -> 'file:line:col' of the call, recorded where
    -- callc registers it, so a call the solve later finds to be unknown code's still names where it was made; and every
    -- argument port handed over — to unknown code (a call of EXT, setfenv of an EXT function, load's arguments), to a
    -- lost call, a lost builtin, a host `any` — with its kind and site)
    G7.RESCALL, G7.HANDOUTS, G7.HOSEEN = {}, {}, {}
    function G7.handout(kind, site, a)
        if not a then return end
        local m = G7.HOSEEN[kind]
        if not m then m = {}; G7.HOSEEN[kind] = m end
        local m2 = m[site or false]
        if not m2 then m2 = {}; m[site or false] = m2 end
        if m2[a] then return end
        m2[a] = true
        local H = G7.HANDOUTS
        H[#H + 1] = kind; H[#H + 1] = site or false; H[#H + 1] = a -- (strided: w3 records 1.37M)
    end
    function G7.callsite(res) local r = type(res) == 'table' and res[1] or res; return r and G7.RESCALL[r] or nil end
    function G7.xheld(s)
        if type(s) == 'number' then G7.XHB[s] = true
        elseif s and s.bs then for o in bs_iter(s) do G7.XHB[o] = true end
        elseif s then for o in pairs(s) do G7.XHB[o] = true end end
    end
    G7.RHB, G7.RHT = {}, {}
    function G7.rheld(s, p)
        local h = G7.RHB[p]
        local function one(o) if not h then h = {}; G7.RHB[p] = h end; h[o] = true; if not TNAME[o] then G7.RHT[p] = true end end
        if type(s) == 'number' then one(s)
        elseif s and s.bs then for o in bs_iter(s) do one(o) end
        elseif s then for o in pairs(s) do one(o) end end
    end
    function G7.resucc(p) -- p's saturated successors replaced by ⊤
        local s, T = succ[p], G7.TOPL
        if type(s) == 'number' then if top[s] and s ~= T and not G7.owntop(s) then G7.TOPFROM[p] = G7.TOPFROM[p] or s; succ[p] = T end; return end
        if s == nil then return end
        local dead
        for q in pairs(s) do if top[q] and q ~= T and not G7.owntop(q) then dead = dead or {}; dead[#dead + 1] = q end end
        if dead then G7.TOPFROM[p] = G7.TOPFROM[p] or dead[1]; for i = 1, #dead do s[dead[i]] = nil end; s[T] = true end
    end
    -- a reader list's saturated readers are PARKED (G7.PARK[l]: a load's result port carries its own metadata — the
    -- error port an __index function's raise reaches, LOADERR — so prototype replays and __index calls still see them)
    -- and the list feeds ⊤ once instead (the strict ⊤ for a strict reader)
    G7.PARK, G7.FEDTOP = {}, {}
    G7.FEDK, G7.FEDKN = opts.fedk ~= false and {} or nil, 0 -- (CART-1836: an object's key count at its last completed ⊤ walk)
    -- (a list's parked readers are a SHARED node - most lists park the same readers: w3 63,512 sets, 3,109 distinct.
    -- G7.PARK[l] = { ks = the readers ascending, m = reader -> its strict flag, n, h1, h2 }, never empty, never changed;
    -- G7.PINT interns them (weakly) by a Zobrist key of the content, a hit checked entry by entry)
    G7.PINT, G7.PZ = setmetatable({}, { __mode = 'v' }), {}
    G7.PSEED = 0x2545F491
    function G7.pz(k) -- (a reader's random word, per strict flag)
        local z = G7.PZ[k]
        if not z then
            local x = G7.PSEED
            x = bit.bxor(x, lshift(x, 13)); x = bit.bxor(x, rshift(x, 17)); x = bit.bxor(x, lshift(x, 5))
            local y = bit.bxor(x, lshift(x, 13)); y = bit.bxor(y, rshift(y, 17)); y = bit.bxor(y, lshift(y, 5))
            G7.PSEED = y
            z = { x, y }; G7.PZ[k] = z
        end
        return z
    end
    function G7.park(l, dead, vals)
        local old = G7.PARK[l]
        local h1, h2, n = 0, 0, 0
        if old then h1, h2, n = old.h1, old.h2, old.n end
        for i = 1, #dead do
            local z = G7.pz(vals[i] == true and -dead[i] or dead[i]) -- (strict: the negated key - readers are positive ports)
            h1 = bit.bxor(h1, z[1]); h2 = bit.bxor(h2, z[2])
        end
        n = n + #dead
        local key = h1 .. ':' .. h2 .. ':' .. n
        local c = G7.PINT[key]
        if c and c.n == n then
            local same = true
            for i = 1, #dead do if c.m[dead[i]] ~= vals[i] then same = false; break end end
            if same and old then for k, v in pairs(old.m) do if c.m[k] ~= v then same = false; break end end end
            if same then G7.PARK[l] = c; return end
        end
        local ks, m = {}, {}
        if old then for i = 1, old.n do local k = old.ks[i]; ks[i] = k; m[k] = old.m[k] end end
        for i = 1, #dead do ks[#ks + 1] = dead[i]; m[dead[i]] = vals[i] end
        table.sort(ks)
        c = { ks = ks, m = m, n = n, h1 = h1, h2 = h2 }
        G7.PINT[key] = c
        G7.PARK[l] = c
    end
    function G7.rereaders(l)
        local dead
        for dst, v in pairs(l) do if top[dst] and dst ~= G7.TOPL and dst ~= G7.TOPS and not G7.owntop(dst) then dead = dead or {}; dead[#dead + 1] = dst end end
        if dead then
            local vals = {}
            for i = 1, #dead do
                local v = l[dead[i]]; l[dead[i]] = nil; vals[i] = v
                if v == true then l[G7.TOPS] = true else l[G7.TOPL] = v end
            end
            G7.park(l, dead, vals)
        end
    end
    -- every reader of a list, live and parked, without the ⊤ markers: for registrations that need the readers themselves
    function G7.allreaders(l, fn)
        local T, S = G7.TOPL, G7.TOPS
        for dst, v in pairs(l) do if dst ~= T and dst ~= S then fn(dst, v) end end
        local pk = G7.PARK[l]
        if pk then local ks, m = pk.ks, pk.m; for i = 1, pk.n do fn(ks[i], m[ks[i]]) end end
    end
    local function edge(a, b) -- pts(b) ⊇ pts(a)
        if a == b then return end
        if G7.RG and G7.RG[a] and not G7.RG[b] then G7.rgflag(b) end
        if G7.TOPL and top[b] and not G7.owntop(b) then G7.TOPFROM[a] = G7.TOPFROM[a] or b; b = G7.TOPL; if a == b then return end end -- CART-1742
        -- (a port's successors as its objects are: ONE is the port number itself, more a set — a set per source port was
        -- the census's second site, 0.64 M per run. The set is grown key by key, as before: its pairs ORDER is the
        -- propagation order, and a constructor would lay the hash out differently)
        local s = succ[a]
        if s == nil then succ[a] = b
        elseif type(s) == 'number' then
            if s == b then return end
            local t = {}; t[s] = true; t[b] = true; succ[a] = t
        else
            if s[b] then return end
            s[b] = true
        end
        if top[a] then if spread then settop(b) end; return end
        local sa = pts[a]
        local ts, tk, es = G7.TSRC, G7.TKIND, G7.ESRC
        if G7.TR then G7.TSRC, G7.TKIND = a, 'edge' end
        if G7.XARR then G7.ESRC = a end
        -- (into a saturated port, what a already holds escapes HERE, from a: the origin's source, CART-1900)
        local ep = G7.EPSRC
        if top[b] then G7.EPSRC = a end
        if type(sa) == 'table' and sa.bs then addbits(b, sa) else for o in each(a) do addobj(b, o) end end
        G7.EPSRC = ep
        if G7.TR then G7.TSRC, G7.TKIND = ts, tk end
        if G7.XARR then G7.ESRC = es end
    end
    local function ofp(o, f)
        local m = ofield[o]
        if not m then m = {}; ofield[o] = m end
        local p = m[f]
        if not p then
            p = new(); m[f] = p
            okeys_cache[o] = nil
            fowner[p], fname[p] = o, f
            local cp = G7.CPAIR and G7.CPAIR[o] -- (a KEYED COPY's source gained a field: its targets gain it too)
            if cp and f:byte(1) ~= 1 then for t in pairs(cp) do G7.edge(p, ofp(t, f)) end end
        end
        return p
    end
    -- (experiment `trace`: a port's NODE — the function the walk made it in, a field cell as `cell <owner's function>.<field>`,
    -- else `solver`; a delivery of a NEW object counted per (source node, destination node, kind), and the destination's
    -- distinct sources: its fan-in)
    function G7.trnode(p)
        local tr = G7.TR
        local nd = tr.NODE[p]
        if nd then return nd end
        if fowner[p] then
            local o = fowner[p]
            nd = 'cell ' .. tostring(tr.OFN[o] or obinfo[o]) .. '.' .. tostring(fname[p])
        else nd = tr.PFN[p] or 'solver' end
        tr.NODE[p] = nd
        return nd
    end
    function G7.trbump(src, dst, kind)
        local tr = G7.TR
        local a, b = G7.trnode(src), G7.trnode(dst)
        if a == b then return end
        local k = a .. '\t' .. b .. '\t' .. tostring(kind)
        tr.E[k] = (tr.E[k] or 0) + 1
        local inl = tr.IN[b]
        if not inl then inl = {}; tr.IN[b] = inl end
        inl[a] = true
    end
    -- every load reading field g of o: the loads of g; a non-strict `[]` load reads every field but `{k}` and the
    -- HIDDEN ones (`\1mt`, `\1co`: no `t[k]` returns them — a `[]` load registered before setmetatable's store got
    -- the metatable, one registered after did not, CART-1707); `[]` is read by every non-strict named load as well (a
    -- Lua `t[k] = v` may write any name)
    local function readers(o, g, fn)
        local r = rd[o]
        if not r then return end
        local l = r[g]
        -- (CART-1742, CART-1742: a saturated reader seen here is PARKED and its list feeds the one ⊤ port instead)
        local T, dl, dd, dn = G7.TOPL, nil, nil, nil
        if l then for dst in pairs(l) do fn(dst); if T and top[dst] and dst ~= T and dst ~= G7.TOPS then dl = true end end end
        if g ~= '{k}' and g ~= '[]' and g:byte(1) ~= 1 and not G7.ISG[o] then
            local dyn = r['[]']
            if dyn then for dst, strict in pairs(dyn) do if not strict then fn(dst); if T and top[dst] and dst ~= T then dd = dyn end end end end
        end
        if g == '[]' then local ns = r[NS]; if ns then for dst in pairs(ns) do fn(dst); if T and top[dst] and dst ~= T and dst ~= G7.TOPS then dn = ns end end end end
        if dl then G7.rereaders(l) end
        if dd then G7.rereaders(dd) end
        if dn then G7.rereaders(dn) end
    end
    -- (STRICT: a language whose records have no dynamic keys — Go — reads exactly the field: a named load never reads
    -- `[]`, a `[]` load never reads every field. Lua's `t[k] = v` may write any field, so there both widen)
    -- ★ A CONTAINER TYPE'S ELEMENTS (CART-1643): the environment profile types what comes from OUTSIDE the tree —
    -- `vim.split` -> string[], `TSNode:field()` -> TSNode[], `LanguageTree:parse()` -> table<integer, TSTree> — and a
    -- value read out of one (`lines[i]`, `node:field('name')[1]`) is its element type. On lua/cartograph most
    -- ambiguous calls with nothing at the receiver held values from outside: tree-sitter nodes and strings.
    G7.elemtype = function (tn)
        if tn:match('^%(?fun%(') then return nil end -- (`fun(): T[]` returns a list; it is none)
        local e = tn:match('^(.-)%[%]$')
        if e then return e end
        local v = tn:match('^table<[^,]+,%s*(.-)>$')
        return v
    end
    -- ★ PLACEHOLDER PARAMETERS — A SUMMARY SOLVE (CART-1786): opts.phseed names ONE function; its parameters hold
    -- placeholders, objects standing for "whatever the caller passes". A load of a placeholder's field materializes a
    -- child placeholder for that PATH (`p2.[]`, `p1.f`; deeper than 3 it is unknown), and calling one records the call
    -- and returns a call-result placeholder. What the solved heap holds of them — the function's results, its stores
    -- into parameter paths, its calls through them — is its summary (R.phsummary), applied at a call as edges
    G7.PH = (opts.phseed or opts.phmodel) and {} or nil
    G7.OBJFN = G7.PH and {} or nil -- (an object's allocating function, in a summary solve: fresh per call or shared)
    G7.PHCALLS, G7.PHCK, G7.PHSITES = G7.PH and {} or nil, G7.PH and {} or nil, G7.PH and {} or nil
    function G7.mkph(info) local o = newobj('ph:' .. info.label); G7.PH[o] = info; return o end
    function G7.phchild(o, f)
        local info = G7.PH[o]
        if f:byte(1) == 1 then return end
        info.kids = info.kids or {}
        if info.kids[f] ~= nil then return end
        if info.d >= 3 then info.kids[f] = false; G7.eroot(ofp(o, f), G7.EXT, { 'placeholder' }); return end
        local path = info.path .. ((f == '[]' or f == '{k}' or f == '#') and f or ('.' .. f))
        local c = G7.mkph({ param = info.param, call = info.call, k = info.k, path = path, d = info.d + 1, label = info.label .. path })
        info.kids[f] = c
        addobj(ofp(o, f), c)
    end
    local LOADV = 0 -- (load_obj calls: stats.loadvisits, the complexity a spec pins — CART-1686)
    -- (CART-1839: load_obj's `pull`, hoisted — a function that makes a closure closes its upvalues (UCLO) before every
    -- return, which LuaJIT 2.1's recorder does not implement: every trace through load_obj aborted at its exit)
    function G7.pull(dst, q)
        if top[q] then if spread then settop(dst) end return end
        -- CART-1742: into ⊤, a field's objects are marked escaped ONCE: the first saturated reader stays
        -- registered on it (parked) and the list's ⊤ marker takes what it gains later
        if G7.TOPL and top[dst] and not G7.owntop(dst) then if G7.FEDTOP[q] then return end; G7.FEDTOP[q] = true end
        local sq = pts[q]
        local ts, tk, es = G7.TSRC, G7.TKIND, G7.ESRC
        if G7.TR then G7.TSRC, G7.TKIND = q, 'load' end
        if G7.XARR then G7.ESRC = q end
        if type(sq) == 'table' and sq.bs then addbits(dst, sq) else for x in each(q) do addobj(dst, x) end end
        if G7.TR then G7.TSRC, G7.TKIND = ts, tk end
        if G7.XARR then G7.ESRC = es end
    end
    local function load_obj(o, f, dst, seen, strict, via)
        LOADV = LOADV + 1
        if G7.PH and G7.PH[o] then G7.phchild(o, f) end
        -- (the cycle guard only matters along PROTOTYPES: allocated at the first one — 2.2 M sets per solve were built
        -- for loads that never followed a prototype, the allocation census's top site)
        if seen then
            if seen[o] then return end
            seen[o] = true
        end
        -- (★ A MEMBER OF UNKNOWN CODE IS UNKNOWN CODE, CART-1864: `require("notintree").f` is code the tree does not hold.
        -- EXT's field ports hold only what the tree stored there, so `ext.f(t)` called nothing and t was never handed to
        -- unknown code — a later t.k answered a wrong whole exact. A STORE into it needs nothing more: its __newindex
        -- lookup reads EXT's `\1mt`, now EXT, and that call hands the value to unknown code)
        if o == G7.EXT or G7.XC[o] then if via then G7.eroot(dst, o, { 'proto', via }) else addobj(dst, o) end end
        local tn = TNAME[o]
        -- (a function CALLED is called: its metatable's __call is never consulted — a closure, a C function, a host-typed
        -- one, CART-2021)
        if f == '\1mt' and G7.NOFNMT[dst] and (fnports[o] or G7.NATIVE[o] or (tn and G7.isfnty(tn))) then return end
        if tn then
            -- (a string's metatable __index is the string library: `s.f` and `s[k]` — a computed key too — read its fields,
            -- `string.pick = …` among them; `s[k]` had read nothing, an unexplained loadDyn in the dump, CART-1730)
            local sl = G7.MULTI and G7.LENV[dst] and G7.LENV[dst].STRLIB or G7.STRLIB
            if tn == 'string' and sl and f ~= '#' then load_obj(sl, f, dst, seen, strict, o) end
            -- (a number / boolean whose TYPE took a metatable — debug.setmetatable(0, mt): its __index, through the type's
            -- holder, CART-1957)
            -- (a host-typed function whose TYPE took one — debug.setmetatable(f, mt): the function type's holder, CART-2021)
            local tkey = tn == 'integer' and 'number' or (G7.TYPEPROTO['function'] and G7.isfnty(tn) and 'function') or tn
            local tph = G7.TYPEPROTO[tkey]
            if tph and f ~= '#' then load_obj(tph, f, dst, seen, strict, o)
            elseif (tkey == 'number' or tkey == 'boolean') and f ~= '#' then
                -- (a host type registers no reader: kept, once per load, for a holder made after it)
                local m = G7.SCALARLD[o]; if not m then m = {}; G7.SCALARLD[o] = m end
                local k = f .. '\0' .. dst
                if not m[k] then m[k] = { f, dst, strict } end
            end
            local e = (f == '#' or f == '[]' or not strict) and G7.elemtype(tn)
            if e and e ~= '' then addobj(dst, typeobj((e:gsub('%?$', '')))) end
            -- (a host RECORD's declared field, CART-1827: `debug.getinfo(1, 'S').source` is a string — the profile's
            -- class_fields. Only a PRIMITIVE type is believed: debuginfo's `func: function` is the function asked about,
            -- often the tree's own closure, and a fixed host site there would bind no call — the field side of
            -- CART-1790's rule that a declared result is a host site only when it cannot be what the code handed in)
            local ft = f ~= '#' and f ~= '[]' and G7.HFIELDS[tn] and G7.HFIELDS[tn][f]
            if ft then ft = ft:gsub('%?$', ''); if SCALAR[ft] and ft ~= 'nil' then addobj(dst, typeobj(ft)) end end
            -- (an OPEN host type is an ordinary object too: what code stored on it is read back, CART-1761)
            -- (and a STRING's metatable slot is read back: debug.setmetatable('', mt) writes type:string's `\1mt` — the only
            -- store a host value takes there — and getmetatable('') reads it; it had read the string metatable alone, and the
            -- dump's META cell then held a site the getmeta lacked, CART-2025. A number / boolean reads its type's through the
            -- holder, a function through FNMT)
            if G7.hostkind(tn) ~= 'open' and not (f == '\1mt' and tn == 'string') then return end
        end
        -- (a NAMED load off a globals table is a global read, whatever expression reached the table — `_G.q`, `local G
        -- = _G; G.q`: strict, as the identifier read is (the contract). Non-strict, it read every dynamic-key write —
        -- AceHook's `_G[method] = uid`: with LibStub's `_G[LIBSTUB_MAJOR]` read by name (a constant key, CART-1729's
        -- patch) the global LibStub held every value in the program)
        -- (a FUNCTION has no metatable of its own — the dump's contract `function-no-metatable`: calling one never
        -- consults __call, and `setmetatable(fn)` raises. Its `\1mt` port, made by every call's __call route, was
        -- tainted by a field hit of `\1mt` and made each generic for over a plain iterator partial, CART-1754)
        -- (UNLESS debug.setmetatable gave the function TYPE one — G7.FNMT: then every function's slot holds it, and its
        -- operators, __newindex and getmetatable read it; they had read nothing, CART-2021)
        if f == '\1mt' and fnports[o] and not G7.FNMT then return end
        -- (`#` — `_G[1]`, ipairs(_G) — is no NAME: a numeric key is what a dynamic store may write, so it reads them, CART-1799)
        if not strict and f ~= '[]' and f ~= '#' and (G7.ISG[o] or G7.EXP['strict-names'] or (G7.EXP['strict-records'] and not G7.MAPSITE[o] and not TNAME[o])) and f:byte(1) ~= 1 then strict = true end
        if G7.RG and G7.PKGL[o] and (f == '[]' or f == '{k}') and not G7.RG[dst] then G7.rgflag(dst) end -- (refl-scope: a reflective read)
        local r = rd[o]
        if not r then r = {}; rd[o] = r end
        local l = r[f]
        if not l then l = {}; r[f] = l end
        -- ★ A REGISTERED LOAD RETURNS AT ONCE (CART-1686): registering (o, f, dst) walked every prototype o had then (in
        -- the same call, below), and a prototype o gains LATER receives o's recorded loads through replay_loads — so a
        -- repeat could only re-walk the prototype DAG under a fresh `seen`. On WoW's mixin-dense trees that re-walk was
        -- 91% of the solve (w2, 607k lines: 184.7 s -> 15.6 s, every verdict row identical)
        -- (open mode, CART-1784: the children a list's readers came THROUGH — `via`, the object whose prototype o is — and
        -- whether any reader loaded o ITSELF; O2 asks it of a prototype's data field. Begun at the first read through a
        -- child (every reader already there a direct one), one record per list: per reader had cost vimruntime's open
        -- solve +70% peak)
        if G7.VIA then
            local v = G7.VIA[l]
            if not v and via then
                v = { d = next(l) ~= nil or G7.PARK[l] ~= nil, c = {} }
                G7.VIA[l] = v
            end
            if v then if via then v.c[via] = true else v.d = true end end
        end
        if l[dst] ~= nil then return end
        do local pk = G7.PARK and G7.PARK[l]; if pk and pk.m[dst] ~= nil then return end end -- CART-1742 (parked: registered)
        do
            l[dst] = strict and true or false
            if not strict and f ~= '[]' then local ns = r[NS]; if not ns then ns = {}; r[NS] = ns end; ns[dst] = true end
            -- (what the fields hold already; what they gain later reaches dst as their readers)
            local pull = G7.pull
            if strict then pull(dst, ofp(o, f))
            elseif f == '[]' and G7.ISG[o] then
                -- (`_G[k]`, k unknown: what a dynamic-key write stored, and a global the HOST defines — EXT. Not every
                -- named global: on WoW `_G["Frame" .. i]` pulled every global's value set into each such read, and
                -- the solve went 41 -> 632 s. The mirror of a STRICT global read, CART-1707)
                pull(dst, ofp(o, '[]'))
                if G7.EXT then
                    -- (deferred while the solve runs: a key whose literals are all known and name no host global gets
                    -- none, CART-1865 — decided once CART-1823's literal rounds are done)
                    if G7.HGDEFER then G7.HGPEND[#G7.HGPEND + 1] = { dst, G7.XLOC }
                    else G7.eroot(dst, G7.EXT, G7.XARR and { 'host-global', G7.XLOC }) end
                end
            elseif f == '[]' then
                local m = ofield[o]
                local named = G7.PKGL and G7.PKGL[o] and G7.PKGNAMED
                -- (CART-1836, flowpath FLOW-0116: into ⊤ a walk only marks each field FEDTOP, once per field, so a walk
                -- over o when o has the key count a completed ⊤ walk had does nothing: skipped. Exact — fields are only
                -- added, never replaced, so an equal count is the same key set; PKGNAMED only grows; the condition is
                -- taken BEFORE the walk, a dst that saturates during it records nothing. w3: keys walked 483M -> 80M,
                -- answer rows identical. opts.fedk = false walks every time)
                local ks = okeys(o)
                local fedtop = G7.FEDK and G7.TOPL and top[dst] and not G7.owntop(dst)
                if fedtop and G7.FEDK[o] == #ks then G7.FEDKN = G7.FEDKN + 1
                else
                    for _, fk in ipairs(ks) do if fk ~= '{k}' and fk:byte(1) ~= 1 and not (named and named[fk]) then pull(dst, m[fk]) end end
                    if fedtop then G7.FEDK[o] = #ks end
                end
            else pull(dst, ofp(o, f)); pull(dst, ofp(o, '[]')) end
            -- (a load falling through to an __index FUNCTION calls it with (o, key): its result is the load's value —
            -- never for a HIDDEN field: the metatable slot `\1mt` that getmetatable and every metamethod lookup read is
            -- read raw by Lua, as the prototype walk below already knew. The handler ran with the hidden key and its result
            -- joined the metatable: `getmetatable(H):go()` answered an exact the run refutes, CART-2036)
            local fm = IDXFN[o]
            if fm and not G7.RAWDST[dst] and f:byte(1) ~= 1 then for g in pairs(fm) do idxcall(g, o, f, dst) end end
        end
        local pr = protos[o]
        -- (a HIDDEN field — the metatable `\1mt`, a thread's `\1co` — is the object's own: no __index chain reaches it)
        if pr and f:byte(1) ~= 1 and not G7.RAWDST[dst] then
            seen = seen or { [o] = true }
            for c in pairs(pr) do load_obj(c, f, dst, seen, strict, o) end
        end
    end
    -- the loads recorded on o, replayed on c (a prototype o gained) — field names in ONE order
    local function replay_loads(o, c)
        if G7.TR then local k = G7.TR.OFN[o] or tostring(obinfo[o]); G7.TR.REPLAY[k] = (G7.TR.REPLAY[k] or 0) + 1 end
        local r = rd[o]
        if not r then return end
        for f, l in sorted(r) do
            if f ~= NS and f:byte(1) ~= 1 then G7.allreaders(l, function (dst, strict) if not G7.RAWDST[dst] then load_obj(c, f, dst, nil, strict, o) end end) end -- CART-1742
        end
    end
    -- (PARAMETER PATHS, opts.pathsum — CART-1673: a parameter's port is tagged { fn, j, path = '' }, a load through a
    -- tagged port tags its result with the extended path (depth <= 3), and a tagged port's USES are noted — a method
    -- receiver, a call argument, a called value, a return. R.param_paths() -> uses, tags. Declared HERE: field() reads
    -- PTAG, and a later local would leave it a global inside field)
    local PTAG = opts.pathsum and {} or nil
    local PUSES = PTAG and {} or nil
    local function puse(p, kind, extra)
        local tg = PTAG and PTAG[p]
        if tg then PUSES[#PUSES + 1] = { fn = tg.fn, j = tg.j, path = tg.path, kind = kind, extra = extra } end
    end
    local function field(x, f, strict) -- a LOAD x.f -> its result port
        local dst = new()
        if G7.CALLRT then G7.NOFNMT[dst] = true end -- (a __call route's metatable: no function's, CART-2021)
        -- (a RAW load — rawget, next / pairs' value — reads the object's own entries: no prototype, no __index handler,
        -- now or when one is linked later. It had run both: rawget(W, "k") called W's handler, CART-2010)
        if G7.RAWLOAD then G7.RAWDST[dst] = true end
        -- (a load of a field NAMED setfenv — `debug.setfenv`, `_G.setfenv`, `_G["setfenv"]` — may be the builtin: an
        -- over-count, never an under; a computed key is the computed-global contract's, CART-1775)
        if f == 'setfenv' and not G7.HOSTWALK then G7.ANYSETFENV = true end
        if G7.MULTI then G7.LENV[dst] = G7.ENV end
        if WALKERR then
            local e = WALKERR()
            G7.lerset(dst, e)
            if f:byte(1) ~= 1 and f ~= '{k}' then local L = G7.LDL; local n = #L; L[n + 1] = x; L[n + 2] = e or false end -- (CART-1769)
        else G7.lerset(dst, nil) end
        if PTAG then
            local tg = PTAG[x]
            if tg and tg.d < 3 then PTAG[dst] = { fn = tg.fn, j = tg.j, path = tg.path .. '.' .. tostring(f), d = tg.d + 1 } end
        end
        -- (the access's key port, for __index: CART-1750 — taken ONCE: left set, a later keyless `[]` access took it
        -- outside the dump, whose recorder alone cleared it, CART-1821)
        local nk = G7.NEXTK
        G7.NEXTK = nil
        if f == '[]' and nk then G7.LOADK[dst] = nk; G7.DYNL[#G7.DYNL + 1] = { x, nk, dst } end
        do
            local LREC = G7.LREC
            local i = #LREC + 1
            LREC[i], LREC[i + 1], LREC[i + 2], LREC[i + 3] = f, dst, strict and true or false, i
            local t = loads[x]
            if t then LREC[i + 3] = LREC[t + 3]; LREC[t + 3] = i end
            loads[x] = i
        end
        if top[x] and spread then settop(dst) end
        local es = G7.ESRC; if G7.XARR then G7.ESRC = x end
        for o in each(x) do load_obj(o, f, dst, nil, strict) end
        G7.ESRC = es
        return dst
    end
    local function storec(x, f, v)
        local nk = G7.NEXTK -- (a dynamic store's key port, CART-1820 — taken once, CART-1821)
        G7.NEXTK = nil
        if f == '[]' and nk then G7.DYNS[#G7.DYNS + 1] = { x, nk } end
        do
            local SREC = G7.SREC
            local i = #SREC + 1
            SREC[i], SREC[i + 1], SREC[i + 2] = f, v, i
            if G7.SSITE then G7.SSITE[i] = G7.STSITE; G7.STI = i end
            local t = stores[x]
            if t then SREC[i + 2] = SREC[t + 2]; SREC[t + 2] = i end
            stores[x] = i
        end
        -- (a FUNCTION has no metatable of its own — setmetatable raises on one — so `\1mt` never lands on it: a generic
        -- setmetatable(x, mt) whose x also held functions made a call of them run mt's __call, CART-1710. Except through
        -- a port debug.setmetatable marked (G7.DBGMT): the function TYPE's metatable, CART-1957 — a call of such a
        -- function then also runs __call, which Lua does not: an over-approximation, only on such a tree)
        -- (and a HOST object takes it only when its kind is open, as in the solve, CART-1761 — but a TYPE's metatable
        -- slot through a debug.setmetatable port does: debug.setmetatable(0, mt) sets the number type's, CART-2017)
        for o in each(x) do
            local tn = TNAME[o]
            if (not tn or G7.hostkind(tn) == 'open' or (f == '\1mt' and G7.DBGMT[x])) and not (fnports[o] and f == '\1mt' and not G7.DBGMT[x]) and not (f == '\1mt' and G7.MTT and G7.gemeta(x, o)) then edge(v, ofp(o, f))
            elseif G7.HDROP and tn and G7.hostkind(tn) ~= 'open' and not (f == '\1mt' and G7.DBGMT[x]) then G7.hdrop(tn, f, G7.STSITE, G7.STI) end
        end
    end
    -- (`setmetatable(t, { __index = idx })`: every object at t has every object at idx as a prototype — linked when
    -- EITHER side gains one; linking only on t's arrivals lost an idx object that came later, an ORDER-dependent miss)
    local protos_rev = {}
    -- ★ A LUA METATABLE HOLDS LUA VALUES (CART-2356). One solve walks lua, go and javascript files, and their objects
    -- meet in the ports they share — above all unknown code's value, EXT, ONE object for every language: the JS
    -- walker's `Object.assign(t, s)` / setPrototypeOf with t holding EXT gave EXT prototypes (luajs/pack.js's arrays
    -- and callbacks), and a Lua `setmetatable(c, getmetatable(v))` with v unknown code read EXT's `__index` THROUGH
    -- that chain — 33 JavaScript functions became a Lua table's __index handlers (cinterp/facts.lua's relocate), each
    -- replayed to 277 readers. A JS function or table can never be a Lua metatable's __index: a LUA link (setmetatable's,
    -- `lua`) skips a prototype whose source file is another language's. An object with no file — EXT itself, a native,
    -- a type, a host table — is every language's and is kept. -> 'lua' | 'js' | 'go' | nil
    local OLANG = {}
    local LANG_EXT = { lua = 'lua', js = 'js', jsx = 'js', ts = 'js', tsx = 'js', mjs = 'js', cjs = 'js', mts = 'js',
        cts = 'js', go = 'go' }
    function G7.objlang(o)
        local l = OLANG[o]
        if l == nil then
            local s = tostring((fnports[o] and fnports[o].id) or obinfo[o] or '')
            local file = s:match('^([^:]+)::') or s:match('^%a+:([^:]+):%d')
            l = file and LANG_EXT[file:match('%.(%w+)$') or ''] or false
            OLANG[o] = l
        end
        return l or nil
    end
    local function protolink(o, c, lua, via)
        if lua then local l = G7.objlang(c); if l and l ~= 'lua' then return end end
        -- (a lua __index FUNCTION: each load on o calls it, CART-1703 — and it stays a prototype: the field rosters see a
        -- function there and refuse, rename-field / reshape. A NATIVE one too — `__index = assert` answers the table:
        -- bindcall runs its model, or the call is lost and the load tainted. As a table it had read the native's absent
        -- fields: nothing, untainted, CART-2029)
        if lua and (fnports[c] or G7.NATIVE[c]) then
            local m = IDXFN[o]
            if not m then m = {}; IDXFN[o] = m end
            if not m[c] then
                m[c] = true
                local r = rd[o]
                if r then
                    for f, l in sorted(r) do if f ~= NS and f:byte(1) ~= 1 then G7.allreaders(l, function (dst) if not G7.RAWDST[dst] then idxcall(c, o, f, dst) end end) end end -- CART-1742 (hidden fields: CART-2036)
                end
            end
        end
        local pr = protos[o]
        if not pr then pr = {}; protos[o] = pr end
        if pr[c] then return end
        pr[c] = true
        -- (unknown code as o's prototype: the port its __index held it at, where its arrival walks back from — an
        -- unknown method lookup's cause, CART-1880)
        if via and G7.XARR and (c == G7.EXT or G7.XC[c]) then
            local m = G7.PVIA[o]
            if not m then m = {}; G7.PVIA[o] = m end
            m[c] = m[c] or via
        end
        replay_loads(o, c)
    end
    local function proto(t, idx, lua)
        if lua then LUAIDX[idx] = true end
        local l = protos_at[t]
        if not l then l = {}; protos_at[t] = l end
        l[#l + 1] = idx
        local r = protos_rev[idx]
        if not r then r = {}; protos_rev[idx] = r end
        r[#r + 1] = t
    end
    local function objproto(o, c) -- o's loads also read c's fields (an EMBEDDED type's methods: Go promotion)
        local pr = protos[o]
        if not pr then pr = {}; protos[o] = pr end
        if pr[c] then return end
        pr[c] = true
        replay_loads(o, c)
    end
    -- (a GUARDED flow: dst holds the objects of src whose prototype chain reaches an object of gp — `x instanceof
    -- C` narrows x to C's instances; prototypes are whole only after a solve, so it is re-run to a fixpoint below)
    local gfilters = {}
    local function gfilter(src, dst, gp) gfilters[#gfilters + 1] = { src, dst, gp, {} } end
    -- (a FILTERED flow: only the objects `pred` admits — a type assertion `x.(*T)` is a runtime type check)
    local filters = {}
    local function filter(a, b, pred)
        local l = filters[a]
        if not l then l = {}; filters[a] = l end
        l[#l + 1] = { b, pred }
        local es = G7.ESRC; if G7.XARR then G7.ESRC = a end
        for o in each(a) do if pred(o) then addobj(b, o) end end
        G7.ESRC = es
    end
    local funrets
    local clone_at -- (set below, with the walker: a per-site instance of a small closed function)
    G7.LOADK, G7.DYNL, G7.LDL, G7.STL, G7.DYNS, G7.LITV = {}, {}, {}, {}, {}, {}
    -- (CART-1865: a dynamic `_G[k]` read's host-global EXT waits until its key's literals are known — G7.HGPEND)
    G7.HGDEFER, G7.HGPEND, G7.HGSKIP = true, {}, 0
    -- (bindcall's `one`, hoisted — CART-1839, see G7.pull)
    function G7.bindone(i, r, o, args, rl, gen)
        local g = gen[i]
        if g and g[2] == '...' then for j = g[1], #args do edge(args[j], r) end; return end
        if g then if args[g[1]] then edge(g[2] and field(args[g[1]], g[2]) or args[g[1]], r) end; return end
        local gl = rl[i] and G7.genplan(G7.FUNPTS[TNAME[o]] or NOTHING, rl[i]) -- (a generic container, CART-1831)
        if gl then G7.applylist(gl, args, r, TNAME[o]); return end
        local ro = rl[i] and G7.retobj(rl[i], r, nil, args); if ro then addobj(r, ro) end
    end
    local function bindcall(o, args, res, site, cerr)
        if site and clone_at then
            local inst = clone_at(site, o)
            if inst then o = inst end
        end
        if args.fenv then
            -- (setfenv's function: its reads see the environment; unknown code is handed it)
            if o == G7.EXT or G7.XC[o] then
                local cs = G7.callsite(res)
                local c = G7.XC[o] or G7.sitecon(cs)
                if c then G7.handout('contract:' .. c.rec.id, cs, args.fenv); G7.cmet(c, cs or false) -- (a contract: it writes nothing it is handed, CART-1861)
                else G7.handout('setfenv', cs, args.fenv); edge(args.fenv, G7.EXTCALL) end
            elseif fnports[o] then G7.fenv(fnports[o].id, args.fenv) end
            return
        end
        if G7.NATIVE[o] then
            -- (a BUILTIN reached by value: a lost call until it has a model — not when the call's text named it, whose
            -- own path ran, CART-1791)
            local r1 = type(res) == 'table' and res[1] or res
            if G7.TEXTH[r1] then return end
            -- (in a DUMP solve, a model with an IR TEMPLATE runs and INLINES its instructions into the caller — flowpath's
            -- sigInline, CART-1794: a per-call instance by construction, checked by the certificate like any code. Once
            -- per call and builtin. A model without one stays a LOST call there)
            local key = G7.NATIVE[o]
            local mdl = G7.NATMODEL[key]
            local nosite -- (a model the DUMP drops: why it is lost, CART-2032)
            if G7.REC then
                local ir = G7.NATIR[key]
                if type(ir) == 'function' then ir = ir(args) end
                if mdl and ir and not G7.RESFN[r1] then nosite = true end
                if not (ir and G7.RESFN[r1]) then mdl = nil end
            end
            if mdl then
                if G7.REC then
                    local dk = tostring(r1) .. ':' .. key
                    if G7.NATDONE[dk] then return end
                    G7.NATDONE[dk] = true
                    G7.NATFN = G7.RESFN[r1]
                end
                mdl(args, type(res) == 'table' and res or { res }, cerr)
                G7.NATFN = nil
            else
                G7.NATLOST[#G7.NATLOST + 1] = { res, args, cerr, nosite }
                -- (setfenv by VALUE — an alias: its function argument, for the fixed-env decision, CART-1813)
                if (key == 'setfenv' or key == 'debug#setfenv') and args[1] then G7.SETFENVS[#G7.SETFENVS + 1] = { port = args[1] } end
            end
            return
        end
        if G7.PH and G7.PH[o] then
            -- (calling a PLACEHOLDER: the summarized function calls what its caller passed — recorded, its results
            -- placeholders of their own, CART-1786)
            local rl = type(res) == 'table' and res or { res }
            local key = tostring(o) .. ':' .. tostring(rl[1])
            if not G7.PHCK[key] then
                local n = #G7.PHCALLS + 1
                G7.PHCK[key] = n
                G7.PHCALLS[n] = { callee = o, args = args, res = rl }
                for k, r in ipairs(rl) do addobj(r, G7.mkph({ call = n, k = k, path = '', d = 0, label = 'call' .. n .. ':' .. k })) end
            end
            return
        end
        if (o == G7.EXT or G7.XC[o]) and G7.EXTCALL then
            -- (calling UNKNOWN code: its results are unknown, what it is handed it may call or write — CART-1707. A
            -- module contract's EXT returns its own: what the module returns is its code too)
            local cs = G7.callsite(res)
            local rt = G7.XARR and { 'call', cs } or nil
            if type(res) == 'table' then for _, r in ipairs(res) do G7.eroot(r, o, rt) end elseif res then G7.eroot(res, o, rt) end
            local c = G7.XC[o] or G7.sitecon(cs)
            if c then -- (an entry CONTRACT, CART-1861: nothing it is handed escapes; a function among it is called, unless no-callback)
                G7.cmet(c, cs or false)
                for _, a in ipairs(args) do G7.handout('contract:' .. c.rec.id, cs, a); if not c.nocb then filter(a, G7.cbsink(), G7.isfn) end end
                return
            end
            for _, a in ipairs(args) do G7.handout('call', cs, a); edge(a, G7.EXTCALL) end
            return
        end
        local fp = fnports[o]
        if not fp then
            -- (a TYPED function — the profile's `fun(): TSNode, string`, what TSNode:iter_children returns — returns its
            -- declared types)
            local rl = TNAME[o] and funrets(TNAME[o])
            if rl and not G7.IRES[type(res) == 'table' and res[1] or res] then
                -- (a generic return is its argument — its element, its key: CART-1830)
                local gen = G7.FUNGEN[TNAME[o]] or NOTHING
                local one = G7.bindone
                if type(res) == 'table' then for i, r in ipairs(res) do one(i, r, o, args, rl, gen) end
                elseif res then one(1, res, o, args, rl, gen) end
            end
            return
        end
        for i, a in ipairs(args) do if fp.params[i] then edge(a, fp.params[i]) end end
        if cerr and fp.err then edge(fp.err, cerr) end -- (what the callee raises, the caller raises: CART-1705)
        -- (arguments past the named parameters reach the vararg; a spread last argument every parameter from its
        -- position, CART-1707)
        if fp.vararg then for i = #fp.params + 1, #args do edge(args[i], fp.vararg) end end
        local sp = args.spread
        if sp then
            for i = sp + 1, #fp.params do edge(args[sp], fp.params[i]) end
            if fp.vararg then edge(args[sp], fp.vararg) end
        end
        -- (a MULTI-value result — Go's `v, err := f()` — is a list of ports: the i-th return to the i-th)
        if type(res) == 'table' then
            for i, r in ipairs(res) do local fr = fp.rets and fp.rets[i] or (i == 1 and fp.ret); if fr then edge(fr, r) end end
            G7.restbind(fp, res)
        else edge(fp.ret, res) end
    end
    -- (bindcall over a POOLED argument list - an ordinary Lua function reads the pool, in bindcall's edge order;
    -- anything else gets the list back as a table)
    function G7.bindcallp(o, off, res, site, cerr)
        if site and clone_at then
            local inst = clone_at(site, o)
            if inst then o = inst end
        end
        local fp = fnports[o]
        if not fp or G7.NATIVE[o] or (G7.PH and G7.PH[o]) or ((o == G7.EXT or G7.XC[o]) and G7.EXTCALL) then return bindcall(o, G7.argsat(off), res, nil, cerr) end
        local AP = G7.APOOL
        local n, sp = AP[off], AP[off + 1]
        local ps = fp.params
        for i = 1, n do if ps[i] then edge(AP[off + 1 + i], ps[i]) end end
        if cerr and fp.err then edge(fp.err, cerr) end
        if fp.vararg then for i = #ps + 1, n do edge(AP[off + 1 + i], fp.vararg) end end
        if sp > 0 then
            local a = AP[off + 1 + sp]
            for i = sp + 1, #ps do edge(a, ps[i]) end
            if fp.vararg then edge(a, fp.vararg) end
        end
        if type(res) == 'table' then
            for i, r in ipairs(res) do local fr = fp.rets and fp.rets[i] or (i == 1 and fp.ret); if fr then edge(fr, r) end end
            G7.restbind(fp, res)
        else edge(fp.ret, res) end
    end
    -- ★ RESULTS PAST THE FOURTH (CART-1948, flowpath FLOW-0047 / FLOW-0143): a call whose values are all forwarded — the
    -- last argument of a call, `return f()`, a yield's / resume's last operand — asks for MULTI results with `res.rest`:
    -- its last port also collects every return past it (`v(five())` had dropped the fifth). And a function whose last
    -- return SPREADS (`return ...`, `return f()`: fp.retspread) hands its last return port to every result past its own
    -- ports. (Final when bound: a function's OBJECT exists only once func() has walked its whole body, every return
    -- among them — a recursive call inside it binds in the solve, measured by the route fixture spread_recursive)
    function G7.restbind(fp, res)
        local rets = fp.rets
        if not rets then return end
        local k = res.rest
        if k then for j = k + 1, #rets do edge(rets[j], res[k]) end end
        if fp.retspread and #rets > 0 then for j = #rets + 1, #res do edge(rets[#rets], res[j]) end end
    end
    -- (one yield set and one resume-argument set for the whole program, CART-1700: any yield's values reach any resume,
    -- any resume's arguments any yield. GERR: what MODULE-LEVEL code raises — a function's own errors go to its port
    -- `e:<id>`, up the call graph to the pcall that protects it, CART-1705; one global set saturated on the repo and
    -- turned every pcall's second value into ⊤)
    local GERR, GYIELD, GRESARG
    local function gerr()
        if not GERR then GERR = new(); if G7.REC then G7.REC.errp[GERR] = true end; addobj(GERR, typeobj('string')) end
        return GERR
    end
    local function gyield() if not GYIELD then GYIELD = new() end return GYIELD end
    -- (THE CORE'S COROUTINE CHANNELS, CART-1772: a coroutine's function takes its parameters from `rin` — every
    -- resume's arguments —, returns into `rout`, raises into `cerr`; flowtype's own binding — each resume to its
    -- coroutine's function — stays, a subset. G7.cochan(co) binds co's function to the channels; G7.cerrch() the
    -- shared error channel, which every resume's error result also takes)
    function G7.cerrch()
        if not G7.CERRCH then G7.CERRCH = new(); if G7.REC then G7.REC.rerr[#G7.REC.rerr + 1] = G7.CERRCH end end
        return G7.CERRCH
    end
    local function gresarg() if not GRESARG then GRESARG = new() end return GRESARG end
    function G7.cochan(co, multi)
        local args, rets = {}, {}
        for k = 1, multi do args[k] = gresarg(); rets[k] = gyield() end
        args.spread = multi
        -- (and EVERY return, past the fourth too: `return A, B, C, D, E` — the out-channel's last port collects the rest,
        -- CART-1948's marker; it held four, so a resumer's fifth value had nothing, flowpath FLOW-0186 rest c2 / c6, CART-2050)
        rets.rest = multi
        G7.callc(field(co, '\1co', true), args, rets, nil, G7.cerrch()) -- (G7.callc: callc is defined below)
    end
    idxcall = function (g, o, f, dst)
        local op = OBJPORT[o]
        if not op then op = new(); OBJPORT[o] = op; addobj(op, o) end
        -- (a DYNAMIC load passes its own key: `t[b]` runs __index(t, b). The shared KEYPORT['[]'] holds nothing, so an
        -- object or tainted key never reached the handler, CART-1750)
        local kp = f == '[]' and G7.LOADK[dst] or KEYPORT[f]
        if not kp then
            kp = new(); KEYPORT[f] = kp
            if f ~= '[]' then addobj(kp, typeobj(f == '#' and 'number' or 'string')) end
            -- (a builtin's key the solve cannot name may be a number too — gsub's position capture, CART-2007)
            if f == G7.MISSK then addobj(kp, typeobj('number')) end
        end
        -- (a NATIVE handler's model makes fresh ports at each run — next's own `{k}` load on a table whose __index is next
        -- re-entered it without end. Its call is the same for one (handler, object, key): ONE result and error port,
        -- made first, each load a copy of them — a lost call taints them and so each load, CART-2029)
        if G7.NATIVE[g] then
            local mk = g .. ':' .. o .. ':' .. kp
            local m = G7.NIDX[mk]
            if not m then
                m = { new(), new() }; G7.NIDX[mk] = m
                bindcall(g, { op, kp }, m[1], nil, m[2])
            end
            edge(m[1], dst)
            local ce = G7.lerget(dst)
            if ce then edge(m[2], ce) end
            return
        end
        bindcall(g, { op, kp }, dst, nil, G7.lerget(dst))
    end
    local function callc(callee, args, res, site, cerr)
        if G7.WSITE and res then local r = type(res) == 'table' and res[1] or res; if r and not G7.RESCALL[r] then G7.RESCALL[r] = G7.WSITE end end
        do
            local CREC = G7.CREC
            local i = #CREC + 1
            local a_ = args
            do -- (pool a plain list)
                local n, plain = 0, true
                for k, v in pairs(args) do
                    if k == 'spread' then if type(v) ~= 'number' then plain = false end
                    elseif type(k) == 'number' and type(v) == 'number' then n = n + 1
                    else plain = false end
                    if not plain then break end
                end
                if plain then
                    for k = 1, n do if args[k] == nil then plain = false; break end end
                end
                if plain then
                    local AP = G7.APOOL
                    local off = #AP + 1
                    AP[off], AP[off + 1] = n, args.spread or 0
                    for k = 1, n do AP[off + 1 + k] = args[k] end
                    a_ = off
                end
            end
            local r_, s_, e_ = res, site, cerr
            if r_ == nil then r_ = false end; if s_ == nil then s_ = false end; if e_ == nil then e_ = false end
            CREC[i], CREC[i + 1], CREC[i + 2], CREC[i + 3], CREC[i + 4] = a_, r_, s_, e_, i
            local t = calls[callee]
            if t then CREC[i + 4] = CREC[t + 4]; CREC[t + 4] = i end
            calls[callee] = i
        end
        if top[callee] and spread and type(res) ~= 'table' then settop(res) end
        for o in each(callee) do bindcall(o, args, res, site, cerr) end
    end
    G7.callc = callc
    -- ★ A KEYED COPY (CART-1726): `M[op] = D[op]` — the same key on both sides, read in one statement — copies D's field
    -- k into M's field k, for whichever k: FIELD-WISE, not "any of D's values under any key". As a dynamic-key store it
    -- made every function of D a candidate for every member of M (algebra/core.lua's M, 394 answers); as a copy,
    -- M.generalize may be D.generalize and nothing else of D. G7.COPY: port -> its copy records; G7.CPAIR: source
    -- object -> its target objects
    -- object -> { [target object] = the copy's value port, what `S[k]` read }. A source the walk cannot copy field by
    -- field — unknown code's value, a typed one, one with a METATABLE (its __index answers keys it lacks) — is copied
    -- as the plain dynamic-key store of that value
    G7.edge, G7.COPY, G7.CPAIR = edge, {}, {}
    -- (a metatable is an object in the hidden field `\1mt` — the PORT alone is no evidence: a store creates it to look
    -- for __newindex. G7.mtcopy: a copy source's metatable port gained an object, or saturated)
    function G7.uncopyable(s0)
        local mp = ofield[s0] and ofield[s0]['\1mt']
        return s0 == G7.EXT or G7.XC[s0] or TNAME[s0] or (mp and (pts[mp] ~= nil or top[mp]))
    end
    function G7.mtcopy(p)
        local cp = fname[p] == '\1mt' and G7.CPAIR[fowner[p]]
        if cp then for t, v in pairs(cp) do edge(v, ofp(t, '[]')) end end
    end
    -- (the fields a copy from s0 may write: its own, and any key where it is uncopyable)
    function G7.copykeys(s0)
        local fs = ofield[s0] or NOTHING
        if not G7.uncopyable(s0) then return fs end
        local t = { ['[]'] = true }
        for f in pairs(fs) do t[f] = true end
        return t
    end
    function G7.copypair(s0, o, v)
        if s0 == o or TNAME[o] or o == G7.EXT or G7.XC[o] then return end
        local m = G7.CPAIR[s0]
        if not m then m = {}; G7.CPAIR[s0] = m end
        if m[o] then return end
        m[o] = v
        if G7.uncopyable(s0) then edge(v, ofp(o, '[]')) end
        if s0 == G7.EXT or G7.XC[s0] or TNAME[s0] then return end
        for _, f in ipairs(okeys(s0)) do if f:byte(1) ~= 1 then edge(ofield[s0][f], ofp(o, f)) end end -- (the target's fields made in ONE order: a port's number is its creation order, CART-1834)
    end
    function G7.copyf(dst, src, v)
        local r = { dst, src, v }
        for _, q in ipairs { dst, src } do local l = G7.COPY[q]; if not l then l = {}; G7.COPY[q] = l end; l[#l + 1] = r end
        -- (muted: the core IR has no field-wise copy — the dump names it as the gap `keyed-copy`)
        G7.mu(function () for s0 in each(src) do for o in each(dst) do G7.copypair(s0, o, v) end end end)
    end
    -- (a handler in x's metatable — `__call`, `__add`, `__newindex`… — called with args, its results into res: the
    -- metatable rides on the object as the hidden field `\1mt`, which `setmetatable` writes)
    -- ★ A CALLABLE TABLE AS THE HANDLER (CART-1926, flowpath FLOW-0048 / FLOW-0141): Lua calls a handler as it calls
    -- anything — a table runs ITS `__call` with itself first. For an operator's handler (`__add`, `__lt`, `__concat`,
    -- `__tostring`, `__gc` …) in every version: `box + b` with `__add = h`, h callable, runs h's __call(h, box, b). A
    -- `__call` that is itself a table only on 5.4 (5.1 / 5.2 / 5.3 / LuaJIT raise "attempt to call a table value"), and
    -- there it CHAINS: c0's __call = t1, t1's = f, `c0(x)` runs f(t1, c0, x), each level prepending the object called.
    -- callc binds only the FUNCTIONS of a port, so the table was never followed. Level 2 is positional; on 5.4 every
    -- deeper level is one merged port closed over its own `__call` (a fixpoint: cycles stop), called with that port
    -- first and every earlier callee and argument after it as one spread — an over-approximation of the positions.
    -- The 5.4 rules hold unless the profile STATES an older version: an unstated one covers every version's behaviour
    -- (a CALL's __call route reads the callee's metatable — but a FUNCTION called is called, never its __call: Lua
    -- consults __call only for a value that is no function. Since a function may hold a metatable — debug.setmetatable,
    -- CART-2021 — the route's `\1mt` ports are marked at creation, G7.CALLRT, and skip every function object)
    G7.NOFNMT = {}
    function G7.mtport(x, mm)
        if mm ~= '__call' then return field(x, '\1mt', true) end
        G7.CALLRT = true
        local mp = field(x, '\1mt', true)
        G7.CALLRT = nil
        return mp
    end
    local function metacall(x, mm, args, res, cerr, site)
        local h = field(G7.mtport(x, mm), mm) -- (non-strict: a handler written `mt[k] = f` counts)
        METAH[h] = mm
        callc(h, args, res, site, cerr)
        local pre54 = G7.LUAVSTATED and G7.LUAVER < 54 -- (a version the profile STATES; unstated: every version's behaviour)
        if mm == '__call' and pre54 then return end
        local h2 = field(G7.mtport(h, '__call'), '__call')
        METAH[h2] = '__call'
        local a2 = { h }
        for _, ap in ipairs(args) do a2[#a2 + 1] = ap end
        if args.spread then a2.spread = args.spread + 1 end
        callc(h2, a2, res, site, cerr)
        if pre54 then return end
        local hs, va = new(), new()
        edge(h2, hs)
        local hc = field(G7.mtport(hs, '__call'), '__call')
        METAH[hc] = '__call'
        edge(hc, hs)
        -- (the spread va is FED only once hc may hold a handler — the first object reaching it: fed at once, one port per
        -- call site held every argument and the callee, saturated past CAP and escaped them all, a chain no metatable
        -- could start — self_oracle.to_data's `seen` table, the self tree's last E-closure offender, CART-2059)
        local fed = false
        filter(hc, new(), function ()
            if not fed then fed = true; for _, ap in ipairs(a2) do edge(ap, va) end; edge(hs, va) end
            return false
        end)
        callc(hc, { hs, va, spread = 2 }, res, site, cerr)
    end
    -- (a value a BUILTIN calls — pcall's and xpcall's function, xpcall's handler, a generic for's iterator — is called as
    -- Lua calls anything: a callable TABLE runs its __call with itself first, as a direct call does (CART-1701).
    -- `pcall(obj, b)` gave the handler no arguments, a whole exact the run falsifies, CART-1754)
    function G7.callany(callee, args, res, site, cerr)
        callc(callee, args, res, site, cerr)
        local ma = { callee }
        for _, ap in ipairs(args) do ma[#ma + 1] = ap end
        if args.spread then ma.spread = args.spread + 1 end
        metacall(callee, '__call', ma, res, cerr)
    end
    -- (a store `x.f = v` / `x[k] = v` also reaches x's `__newindex`: a FUNCTION is called with (x, key, v), a TABLE
    -- receives the store — CART-1704)
    local function metastore(base, f, kp, v, cerr)
        if cerr and f:byte(1) ~= 1 then local L = G7.STL; local n = #L; L[n + 1] = base; L[n + 2] = cerr end -- (a store's error port, CART-1769)
        local nh = field(field(base, '\1mt', true), '__newindex')
        METAH[nh] = '__newindex'
        callc(nh, { base, kp, v }, new(), nil, cerr)
        storec(nh, f, v)
    end
    -- type objects and the profiles' declared returns
    typeobj = function (t)
        local o = TYPEOBJ[t]
        if not o then
            o = newobj('type:' .. t); TYPEOBJ[t] = o; TNAME[o] = t
            if SCALAR[t] and G7.NOESC then G7.NOESC[o] = true end -- (a scalar's type object never escapes: CART-1869)
        end
        return o
    end
    local STR = typeobj('string')
    -- ★ A BUILTIN'S MODEL OVER PORTS (CART-1791): reached by VALUE, a builtin runs what its call by NAME runs — the same
    -- semantics as the walk's text intrinsics (an alias is the direct call). Not in a DUMP solve: a model run in the
    -- solve records no instruction, so there the call stays LOST (tainted results, escaped arguments) — the
    -- certificate's route is flowpath's sigFn, the builtin as a function body. A builtin with no model: lost
    G7.NATMODEL, G7.NATDONE, G7.RESFN = {}, {}, {}
    -- (the inlined IR: an instruction into the calling function's body, the model's ports as the dump's variables; a
    -- primitive is a `new` of its type site, as a literal is; a key no instruction names, K())
    function G7.emit(ins, tag) if G7.REC and G7.NATFN then G7.REC.ins(G7.NATFN, ins, tag) end end
    -- (string-method calls waiting for a string receiver: receiver port -> { { key, args, res, cerr, fn } }; each runs
    -- its model once, CART-2007)
    G7.SMC = {}
    -- (a key no table holds: a builtin indexing its argument by a key the solve cannot name is modelled as this one's
    -- raw MISS — what runs is the __index chain, which is all the caller sees; CART-2007)
    G7.MISSK = '(a key it lacks)'
    function G7.runsmc(l)
        for _, sc in ipairs(l) do
            if not sc.done then
                sc.done = true
                local ir = G7.NATIR[sc.key]
                if not G7.REC or (ir and sc.fn) then
                    G7.NATFN = G7.REC and sc.fn or nil
                    G7.NATMODEL[sc.key](sc.args, sc.res, sc.cerr)
                    G7.NATFN = nil
                end
            end
        end
    end
    G7.NATIR = { assert = true, select = true, unpack = true, ['table#unpack'] = true, ['table#remove'] = true,
        rawget = true, rawset = true, ['table#insert'] = true, next = true, error = true, pcall = true, type = true,
        ['table#concat'] = true, tonumber = true, rawlen = true, rawequal = true, setmetatable = true, getmetatable = true,
        ['debug#setmetatable'] = true, ['debug#getmetatable'] = true, ['debug#setupvalue'] = true, ['debug#getupvalue'] = true,
        ['debug#upvaluejoin'] = true, ['debug#setlocal'] = true, ['debug#getlocal'] = true, ['debug#getregistry'] = true,
        ['table#move'] = true, ['table#foreach'] = true, ['table#foreachi'] = true, ['string#gsub'] = true,
        ['debug#sethook'] = true, ['string#format'] = true, ['jit#attach'] = true,
        -- (a sort with no comparator runs __lt, and tostring / the iterators have no template: lost there)
        ['table#sort'] = function (a) return a[2] ~= nil end }
    do
        local M0 = G7.NATMODEL
        local function primv(p, T) local o = T == 'string' and STR or typeobj(T); addobj(p, o); G7.emit({ 'new', p, o }) end
        local function K() local k = new(); primv(k, 'number'); return k end
        local function prim(T) return function (_, rl) primv(rl[1], T) end end
        -- (assert returns its arguments: result i is argument i; past a SPREAD last argument every result is its port,
        -- and a FORWARDED list's rest result collects every argument from there — `assert(f())` and `v(assert(a, …))`,
        -- CART-2006 / 1948)
        M0['assert'] = function (a, rl)
            for i, r in ipairs(rl) do
                local lo, hi = i, rl.rest == i and #a or i
                if a.spread and i > a.spread then lo, hi = a.spread, a.spread end
                for j = lo, hi do if a[j] then edge(a[j], r); G7.emit({ 'copy', r, a[j] }) end end
            end
        end
        M0['select'] = function (a, rl) for _, r in ipairs(rl) do for j = 2, #a do edge(a[j], r); G7.emit({ 'copy', r, a[j] }) end end end
        -- ★ BY VALUE TOO, THE TABLE BUILTINS RUN THE VERSION'S METAMETHODS (CART-2012; checked: lua5.1 / LuaJIT run none,
        -- lua5.2 __len only, lua5.4 all): unpack, table.concat / insert / remove / sort take the length through __len
        -- (5.2+) and read the elements through __index, remove and sort write them through __newindex (5.3+:
        -- lua_geti / lua_seti). By name the walk's own path runs them (CART-2014 / 2007); the MODELS — a builtin
        -- reached by value, `L.f = table.concat; L.f(t)` — read raw and ran no handler: a __len or __index function
        -- was never called. Unstated: every version's behaviour; a stated 5.1 / 5.2 reads raw (rawget's RAWLOAD)
        function G7.tblen(t, cerr)
            if not G7.since(52) then return end
            local hr = new()
            metacall(t, '__len', { t, t }, hr, cerr); G7.emit({ 'op', hr, { t, t }, '__len' })
        end
        function G7.tbread(t, r, k, irx) -- (irx: the IR load's destination, when it is not r)
            -- (the load's KEY is the template's: a handler h(t, k) is called with it, as the IR's loadDyn says)
            if G7.since(53) then G7.NEXTK = k; edge(field(t, '[]'), r); G7.emit({ 'load', irx or r, t, '[]', k }); return end
            G7.RAWLOAD = true; local d = field(t, '[]'); G7.RAWLOAD = nil
            edge(d, r); G7.emit({ 'loadRaw', irx or r, t, k })
        end
        function G7.tbwrite(t, v, cerr)
            if not G7.since(53) then return end
            local kp = K()
            metastore(t, '#', kp, v, cerr); G7.emit({ 'store', t, '#', v })
        end
        local function elems(a, rl, cerr)
            if not a[1] then return end
            G7.tblen(a[1], cerr)
            local k = K()
            for _, r in ipairs(rl) do G7.tbread(a[1], r, k) end
        end
        M0['unpack'], M0['table#unpack'] = elems, elems
        M0['table#remove'] = function (a, rl, cerr)
            if not a[1] then return end
            G7.tblen(a[1], cerr)
            G7.tbread(a[1], rl[1] or new(), K())
            G7.tbwrite(a[1], new(), cerr) -- (t[#t] = nil)
        end
        M0['rawget'] = function (a, rl)
            if not a[1] then return end
            G7.RAWLOAD = true; local d = field(a[1], '[]'); G7.RAWLOAD = nil -- (raw: no __index, no prototype, CART-2010)
            edge(d, rl[1]); G7.emit({ 'loadRaw', rl[1], a[1], a[2] or K() })
        end
        M0['rawset'] = function (a, rl)
            if a[1] and a[3] then
                storec(a[1], '[]', a[3]); if a[2] then storec(a[1], '{k}', a[2]) end
                G7.emit({ 'storeRaw', a[1], '[]', a[3], a[2] or K() })
            end
            if a[1] then edge(a[1], rl[1]); G7.emit({ 'copy', rl[1], a[1] }) end
        end
        -- (table.insert as by name: a store into the array part `#` that runs __newindex — 5.3's lua_seti, CART-1769 —
        -- and in the IR that same `store`. The template had said a raw dynamic store into `[]`, a flow its solution
        -- lacked: 64 certificate refusals on WoW, CART-1795)
        M0['table#insert'] = function (a, _, cerr)
            if not (a[1] and #a >= 2) then return end
            G7.tblen(a[1], cerr) -- (CART-2012)
            local v = a[#a]
            storec(a[1], '#', v)
            local kp = new(); addobj(kp, typeobj('number'))
            metastore(a[1], '#', kp, v, cerr)
            G7.emit({ 'store', a[1], '#', v })
        end
        -- (table.move(a1, f, e, t [, a2]) copies a1's elements into a2's — a1's own when a2 is absent — and returns that
        -- table: lua_geti / lua_seti, so __index / __newindex run, as table.insert's (CART-1769). It had no model: a
        -- certified dump said the target held nothing, flowpath's p60 / p69, CART-1814)
        M0['table#move'] = function (a, rl, cerr)
            if not a[1] then return end
            local dst = a[5] or a[1]
            local v = new()
            edge(field(a[1], '#'), v); G7.emit({ 'load', v, a[1], '#' })
            storec(dst, '#', v)
            local kp = new(); addobj(kp, typeobj('number'))
            metastore(dst, '#', kp, v, cerr)
            G7.emit({ 'store', dst, '#', v })
            edge(dst, rl[1]); G7.emit({ 'copy', rl[1], dst })
        end
        M0['next'] = function (a, rl)
            if not a[1] then return end
            edge(field(a[1], '{k}'), rl[1]); G7.emit({ 'keys', rl[1], a[1] })
            if rl[2] then edge(field(a[1], '[]'), rl[2]); G7.emit({ 'loadRaw', rl[2], a[1], K() }) end
        end
        -- (table.foreach(t, f) / foreachi (5.1, LuaJIT) call f(k, v) for each pair — foreachi's keys are numbers — and
        -- return f's first non-nil result: the call's result is f's. By name the signature's generic `T` bound nothing,
        -- an `any` that only tainted it, CART-2006)
        local function foreach(numk)
            return function (a, rl, cerr)
                if not (a[1] and a[2]) then return end
                local kp
                if numk then kp = K() else kp = new(); edge(field(a[1], '{k}'), kp); G7.emit({ 'keys', kp, a[1] }) end
                local el = field(a[1], '[]')
                G7.emit({ 'loadRaw', el, a[1], K() })
                local r = rl[1] or new()
                G7.callc(a[2], { kp, el }, r, nil, cerr); G7.emit({ 'call', { r }, a[2], { kp, el } })
            end
        end
        M0['table#foreach'], M0['table#foreachi'] = foreach(false), foreach(true)
        M0['error'] = function (a, _, cerr) if a[1] and cerr then edge(a[1], cerr); G7.emit({ 'error', a[1] }) end end
        M0['table#sort'] = function (a, _, cerr)
            if not a[1] then return end
            G7.tblen(a[1], cerr) -- (CART-2012: its length, its elements read and written back through the metamethods)
            local el = new()
            G7.tbread(a[1], el, K())
            G7.tbwrite(a[1], el, cerr)
            -- (no comparator: the elements' __lt, as by name — CART-1793)
            if a[2] then
                local r = new()
                G7.callc(a[2], { el, el }, r, nil, cerr); G7.emit({ 'call', { r }, a[2], { el, el } })
            else metacall(el, '__lt', { el, el }, new(), cerr) end
        end
        -- (tostring runs __tostring — 5.1: its result is __tostring's value; string.format's %s does too; gsub calls a
        -- function replacement with the captures, strings, CART-1793)
        M0['tostring'] = function (a, rl, cerr)
            addobj(rl[1], STR)
            if a[1] then metacall(a[1], '__tostring', { a[1] }, rl[1], cerr) end
        end
        -- (its IR TEMPLATE, CART-2015: the result a string, and an `op __tostring` per argument after the format, as the
        -- walk's own path writes them — a METHOD call `fmt:format(obj)`, which runs this model once its receiver holds a
        -- string (CART-2007), had run __tostring in the solve and nothing in a dump)
        M0['string#format'] = function (a, rl, cerr)
            primv(rl[1], 'string')
            for j = 2, #a do
                local hr = new()
                metacall(a[j], '__tostring', { a[j] }, hr, cerr); G7.emit({ 'op', hr, { a[j] }, '__tostring' })
            end
        end
        -- (and a TABLE replacement is indexed by the capture — repl[cap], through its __index: Lua calls a handler
        -- h(repl, cap) there, which had never run, CART-2007. In the IR the model's template: the call of a function
        -- replacement and the load of a table one, each a no-op on what it is not)
        M0['string#gsub'] = function (a, rl, cerr)
            primv(rl[1], 'string')
            if rl[2] then primv(rl[2], 'integer') end
            if a[3] then
                -- (the captures: strings, or a NUMBER for a position capture `()`, as many arguments as captures —
                -- lua5.1, LuaJIT and 5.4 alike: one port spread into every parameter)
                local cap = new(); primv(cap, 'string'); primv(cap, 'number')
                local r = new()
                local ca = { cap, spread = 1 }
                G7.callc(a[3], ca, r, nil, cerr); G7.emit({ 'call', { r }, a[3], ca })
                local d = field(a[3], G7.MISSK)
                G7.emit({ 'load', d, a[3], G7.MISSK })
            end
        end
        -- (setmetatable returns its table, which gains the metatable — its __index a prototype, its handlers; getmetatable
        -- reads the slot, or its __metatable. pairs / ipairs return the iterator — next's native, the table — CART-1793)
        M0['setmetatable'] = function (a, rl)
            if a[1] and a[2] then
                if G7.MTT then G7.MTT[a[1]] = true end
                proto(a[1], field(a[2], '__index'), true)
                storec(a[1], '\1mt', a[2])
                MTSTORES[#MTSTORES + 1] = { a[1], a[2] }
                G7.emit({ 'setmeta', a[1], a[2] })
            end
            if a[1] and rl[1] then edge(a[1], rl[1]); G7.emit({ 'copy', rl[1], a[1] }) end
        end
        M0['getmetatable'] = function (a, rl)
            if not a[1] then return end
            local mt = field(a[1], '\1mt', true)
            edge(mt, rl[1])
            edge(field(mt, '__metatable'), rl[1])
            G7.emit({ 'getmeta', rl[1], a[1], '__metatable' })
            G7.strmt_into(a[1], rl[1])
        end
        -- ★ THE STRING METATABLE (CART-1811, flowpath's l07 / l35): every string shares one, whose __index is the string
        -- library — getmetatable("").__index.zz = a writes it. Per environment, a never-escaping library site
        function G7.strmt(e)
            if e.STRMTO then return e.STRMTO end
            local o = newobj('stringmt')
            e.STRMTO = o
            if e.STRLIB then addobj(ofp(o, '__index'), e.STRLIB) end
            if e.LIBS and e.LIBS.string then addobj(ofp(o, '__index'), e.LIBS.string) end
            -- (a string's method is read from the string library; what `getmetatable("").__index = T` puts there is a
            -- prototype of it — replacing the __index reaches every string, CART-1811)
            -- (only what code WRITES there: the library tables themselves are no prototype — lib:string's natives on every
            -- string method had been CART-1793's 1,016 check failures, and the link cost WoW w2 a 41 s re-solve)
            if e.STRLIB then
                local sp, written = new(), new()
                addobj(sp, e.STRLIB)
                local lstr = e.LIBS and e.LIBS.string
                filter(ofp(o, '__index'), written, function (x) return x ~= e.STRLIB and x ~= lstr end)
                proto(sp, written, true)
            end
            G7.libsite(o)
            return o
        end
        -- (getmetatable(y): the string metatable where y holds STRINGS ONLY — decided after the solve (G7.STRPEND), when y's
        -- contents are final. A merged port that may also hold tables keeps the tables' metatables alone: answering the
        -- string metatable there let AceLibrary's crawl `setmetatable(t, getmetatable(t))` over every reachable value
        -- rewrite every string's methods — WoW w1, GE certified -> 143,157 refused)
        function G7.strmt_into(y, x) G7.STRPEND[#G7.STRPEND + 1] = { 'getmeta', y, x } end
        -- (a library NAME: a namespace of the profile, or _G — what `require` of it returns)
        function G7.libname(nm) return nm == '_G' or (G7.NSSET and G7.NSSET[nm]) or false end
        -- (debug.getregistry(): the registry, whose _LOADED is package.loaded — l06, CART-1811. Per environment)
        M0['debug#getregistry'] = function (_, rl)
            for _, e in ipairs(G7.ENVL or NOTHING) do
                if not e.REGO then
                    e.REGO = newobj('lib:registry')
                    if e.PKGLOADED then addobj(ofp(e.REGO, '_LOADED'), e.PKGLOADED) end
                    G7.libsite(e.REGO)
                end
                addobj(rl[1], e.REGO)
            end
        end
        -- ★ THE DEBUG LIBRARY REWRITES TREE STATE (CART-1803, flowpath's GE review: three certified wrong whole answers).
        -- debug.setmetatable is setmetatable on any value; debug.getmetatable the raw slot — no `__metatable` override
        -- (its getmeta names a field no code writes); debug.setupvalue / getupvalue / upvaluejoin write, read and share
        -- a closure's UPVALUES — every outer local the function captures (fp.ups, from the walk's scope lookup), whatever
        -- the index: sound, not per slot. Their flows are the solve's; the IR has no upvalue op, so a call by name is a
        -- dump gap `debug-upvalue`
        -- (on a STRING it replaces every string's metatable: the string library gains the new __index as a prototype —
        -- l34, CART-1811; the old one is kept, a sound over-approximation)
        -- (debug.sethook BY IDENTITY, CART-2013: the VM's call of the hook as at the walk's rule (CART-1949) — `call [hr] h
        -- [ev, line]`, ev a string and line a number, tagged host:sethook, raising into the caller (and every function, after
        -- the solve, CART-2019) — for a call the walk did not recognise by its
        -- text: `local d = debug; d.sethook(h, "c")` had called no hook. The mask's text is not seen here: both
        -- candidates — the first argument, and the second after a thread — are called, a non-function runs nothing)
        M0['debug#sethook'] = function (a, _, cerr)
            for j = 1, 2 do
                if a[j] then
                    local ev, ln = new(), new(); primv(ev, 'string'); primv(ln, 'number')
                    local hr = new()
                    G7.callc(a[j], { ev, ln }, hr, nil, cerr); G7.emit({ 'call', { hr }, a[j], { ev, ln } }, 'host:sethook')
                    G7.HOOKFNS[#G7.HOOKFNS + 1] = a[j]; G7.ANYHOOK = true
                end
            end
        end
        -- ★ jit.attach(f, event) (CART-1972, flowpath FLOW-0152): LuaJIT's VM calls f LATER at its events (trace, record,
        -- texit, bc) with values it makes — a traced closure, trace numbers. A HANDLER REGISTRATION, the shape of WoW's
        -- SetScript (CART-1955): flow-insensitively the VM's call is a call here, `call [hr] f [va…]` tagged
        -- contract:host-handlers, every argument one spread port the taint phase taints (G7.HANDLERVA), raising into
        -- the caller (the VM's call is protected; the over-approximation is the sound side). A model, not a text rule:
        -- LuaJIT's own jit/dump.lua calls it through `local jit = require("jit")`. With no event it DETACHES: no call
        M0['jit#attach'] = function (a, _, cerr)
            if not (a[1] and a[2]) then return end
            local va, hr = new(), new()
            G7.HANDLERVA[#G7.HANDLERVA + 1] = va
            G7.HANDLERCALLS = G7.HANDLERCALLS + 1
            G7.callc(a[1], { va, spread = 1 }, hr, nil, cerr)
            G7.emit({ 'call', { hr }, a[1], { va, spread = 1 } }, 'contract:host-handlers')
        end
        M0['debug#setmetatable'] = function (a, rl)
            if a[1] then G7.DBGMT[a[1]] = true end
            -- (the call, for the dump's debug-typemeta gap: from the MODEL, which runs by name and through an alias alike —
            -- `local dsm = debug.setmetatable; dsm(f, mt)` had recorded none: the gap was by spelling, CART-2017)
            if G7.REC and G7.NATFN then G7.TYPEMTCALLS[#G7.TYPEMTCALLS + 1] = { fn = G7.NATFN, args = a } end
            -- (ITS RESULT IS THE VERSION'S, CART-2031 — flowpath's q08 / q09: lua5.1 / LuaJIT return true, 5.2+ the
            -- target, checked. The model had copied the target under every version; unstated: both)
            M0['setmetatable'](a, G7.since(52) and rl or {})
            if rl[1] and not (G7.LUAVSTATED and G7.LUAVER >= 52) then primv(rl[1], 'boolean') end
            if a[1] and a[2] then G7.STRPEND[#G7.STRPEND + 1] = { 'setmeta', a[1], field(a[2], '__index') } end
            if a[1] and a[2] then G7.FNMTPEND[#G7.FNMTPEND + 1] = { a[1], a[2] } end -- (on a FUNCTION: every function's, CART-1957)
            if a[1] and a[2] then G7.TYPEMTPEND[#G7.TYPEMTPEND + 1] = { a[1], a[2] } end -- (a NUMBER / BOOLEAN: its type's, CART-1957)
        end
        M0['debug#getmetatable'] = function (a, rl)
            if not a[1] then return end
            edge(field(a[1], '\1mt', true), rl[1])
            G7.emit({ 'getmeta', rl[1], a[1], '\1raw' })
        end
        local function upvs(fnp, each_up) -- (each upvalue port of each function reaching fnp, now and later)
            filter(fnp, new(), function (o)
                local fp = fnports[o]
                for up in pairs(fp and fp.ups or NOTHING) do each_up(up) end
                return false
            end)
        end
        -- (the dump's translation of an upvalue / frame call into copies — G7.UPVCALLS / G7.LOCCALLS — is recorded by the
        -- MODEL, which runs by name and through an alias alike: `local sl = debug.setlocal; sl(2, 1, C)` had been neither
        -- copies nor a gap, its route unchecked, CART-2018 / flowpath FLOW-0049 u5 / l6)
        local function dbgcall(list, key, a, rl) if G7.REC and G7.NATFN then list[#list + 1] = { fn = G7.NATFN, op = key, args = a, res = rl } end end
        M0['debug#setupvalue'] = function (a, rl)
            dbgcall(G7.UPVCALLS, 'debug#setupvalue', a, rl); G7.LOCALW = true
            if a[1] and a[3] then upvs(a[1], function (up) edge(a[3], up) end) end
            addobj(rl[1], STR)
        end
        M0['debug#getupvalue'] = function (a, rl)
            dbgcall(G7.UPVCALLS, 'debug#getupvalue', a, rl)
            if a[1] and rl[2] then upvs(a[1], function (up) edge(up, rl[2]) end) end
            addobj(rl[1], STR)
        end
        -- (debug.setlocal([thread,] level, i, v) writes local i of the function active at that level; getlocal reads it.
        -- By name with a literal level 1 and no thread: the CALLING function's locals; otherwise — another level, a thread,
        -- by value — any function's: sound, coarse (no corpus calls them), CART-1804)
        local function frame_locals(rl, nplain) -- (nplain: the call's argument count without a thread)
            local ctx = G7.DBGCTX[rl[1]]
            local out = {}
            if ctx and ctx.lvl == 1 and ctx.nargs == nplain then
                for _, q in ipairs(G7.LOCALS[ctx.fn] or NOTHING) do out[#out + 1] = q end
            else
                for _, l in pairs(G7.LOCALS) do for _, q in ipairs(l) do out[#out + 1] = q end end
            end
            return out
        end
        G7.frame_locals = frame_locals -- (the dump's copies take the same frame: CART-1956)
        -- (ANY frame — not a literal level 1 — is every function's locals, ALSO one walked after this call: the model
        -- runs by name at the walk, and `set2() debug.setlocal(2, …) end` before `function g() local n …` missed n — a
        -- wrong whole answer the dump's copies exposed, CART-1956. G7.ANYFRAME: declare links each later local)
        local function anyframe(rl, nplain)
            local ctx = G7.DBGCTX[rl[1]]
            return not (ctx and ctx.lvl == 1 and ctx.nargs == nplain)
        end
        M0['debug#setlocal'] = function (a, rl)
            dbgcall(G7.LOCCALLS, 'debug#setlocal', a, rl); G7.LOCALW = true
            local vs = { a[3], a[4] } -- (the value: 3rd without a thread, 4th with one)
            for _, q in ipairs(frame_locals(rl, 3)) do for _, v in pairs(vs) do edge(v, q) end end
            if anyframe(rl, 3) then for _, v in pairs(vs) do G7.ANYFRAME[#G7.ANYFRAME + 1] = { v, true } end end
            addobj(rl[1], STR)
        end
        M0['debug#getlocal'] = function (a, rl)
            dbgcall(G7.LOCCALLS, 'debug#getlocal', a, rl)
            addobj(rl[1], STR)
            if rl[2] then for _, q in ipairs(frame_locals(rl, 2)) do edge(q, rl[2]) end end
            if rl[2] and anyframe(rl, 2) then G7.ANYFRAME[#G7.ANYFRAME + 1] = { rl[2], false } end
        end
        M0['debug#upvaluejoin'] = function (a, rl)
            dbgcall(G7.UPVCALLS, 'debug#upvaluejoin', a, rl); G7.LOCALW = true
            if not (a[1] and a[3]) then return end
            -- (f1's upvalue becomes f2's cell: values flow both ways between their upvalues from now on)
            local u1, u3 = {}, {}
            upvs(a[1], function (up) if not u1[up] then u1[up] = true; for q in pairs(u3) do edge(up, q); edge(q, up) end end end)
            upvs(a[3], function (up) if not u3[up] then u3[up] = true; for q in pairs(u1) do edge(up, q); edge(q, up) end end end)
        end
        local function iter(a, rl)
            if G7.NATOBJ['next'] then addobj(rl[1], G7.NATOBJ['next']) end
            if a[1] and rl[2] then edge(a[1], rl[2]) end
        end
        M0['pairs'], M0['ipairs'] = iter, iter
        local function pc(xp)
            return function (a, rl, cerr)
                if not a[1] then return end
                local rest, out = {}, {}
                for j = (xp and 3 or 2), #a do rest[#rest + 1] = a[j] end
                for k = 2, #rl do out[#out + 1] = rl[k] end
                local perr = new(); addobj(perr, STR)
                G7.PERRS[#G7.PERRS + 1] = perr -- (a hook may raise inside it, CART-2019)
                if not xp then G7.emit({ 'pcall', rl, a[1], rest }) end
                G7.callc(a[1], rest, #out > 0 and out or new(), nil, perr)
                if rl[2] then
                    if xp and a[2] then local hr = new(); G7.callc(a[2], { perr }, hr, nil, cerr); edge(hr, rl[2]) end
                    edge(perr, rl[2])
                end
                addobj(rl[1], typeobj('boolean'))
            end
        end
        M0['pcall'], M0['xpcall'] = pc(false), pc(true)
        for _, k in ipairs { 'type', 'table#concat' } do M0[k] = prim('string') end
        -- (table.concat reads its list: length and elements, through the metamethods by version — CART-2012)
        M0['table#concat'] = function (a, rl, cerr)
            primv(rl[1], 'string')
            if not a[1] then return end
            G7.tblen(a[1], cerr)
            -- (the elements are read for their handlers alone — what they hold becomes the string: the IR's load goes
            -- into a ⊤ variable the solve leaves EMPTY, so nothing escapes; the certificate takes a dynamic load only
            -- into ⊤. The solve's own load, into a port of its own, runs the handlers)
            local x = new(); settop(x)
            G7.tbread(a[1], new(), K(), x)
        end
        M0['tonumber'], M0['rawlen'], M0['rawequal'] = prim('number'), prim('integer'), prim('boolean')
    end
    local EXT = newobj('external')
    G7.EXT = EXT
    if G7.XARR then G7.XARR[EXT] = {} end
    -- (ENTRY CONTRACTS, CART-1861 — M.contracts above. G7.XC: the EXT a MODULE contract's require returns, one per
    -- contract -> it; each is unknown code everywhere EXT is, apart from what its contract promises. Empty without a
    -- module contract: the solve is unchanged. G7.CMET: contract id -> { [site] = hand-outs } — where it met the tree)
    G7.CON, G7.XC, G7.XCOF, G7.CMET = M.contracts(store, opts), {}, {}, {}
    function G7.extc(c)
        local o = G7.XCOF[c.rec.id]
        if not o then o = newobj('external:' .. c.rec.module); G7.XCOF[c.rec.id] = o; G7.XC[o] = c; if G7.XARR then G7.XARR[o] = {} end end
        G7.cmet(c, nil)
        return o
    end
    function G7.sitecon(cs) local f = cs and cs:match('^(.+):%d+:%d+$'); return f and G7.CON.at(f).site[cs] or nil end
    function G7.cmet(c, cs)
        local m = G7.CMET[c.rec.id]
        if not m then m = {}; G7.CMET[c.rec.id] = m end
        if cs ~= nil then m[cs or '-'] = (m[cs or '-'] or 0) + 1 end
    end
    function G7.hasxc(p) for o in pairs(G7.XC) do if has(p, o) then return true end end return false end
    local PSIGS = {}
    -- ★ THE HOST KINDS (CART-1761; the user: the host is described in a PROFILE, not by a blanket contract). What a host
    -- type IS: 'prim' — a store raises, it has no fields (string, number, a function type); 'open' — an ordinary object,
    -- its fields are written AND read (a WoW frame, a Lua table a host function returns); 'members' — its declared
    -- members only, a store raises or is ignored. Declared by the environment profile — `kinds[T]`, or `types[T].kind`
    -- — and opts.host_kinds; else the Lua primitives and function types are 'prim', every other host type 'members'.
    -- The dump carries it per host site for the Lean certificate's supplied premise.
    -- ★ A Lua TABLE type a host function returns (`string[]`, `table<K, V>`, `table`, a `{ … }` shape) takes the kind
    -- of the ALIAS `table` (the user, CART-1761): a profile's `kinds.table` or opts.host_kinds.table; a type named on
    -- its own wins. Default 'members' until the host is modelled as code (CART-1785): as 'open' (created per call) it
    -- measured on vimruntime, open mode, unknown probes 303 -> 487 and solve 32 -> 49 s — fresh tables escape and the
    -- E-reading writes EXT into them; with a bare `table` as ONE shared object, 134 s. A named class (`lsp.Range`) is
    -- a table too, but its name does not say so
    G7.HKINDS, G7.CREATES, G7.FRESH, G7.EROOTC, G7.HFIELDS = {}, {}, {}, {}, {}
    -- ★ AN ESCAPED OBJECT'S ORIGIN, IN EVERY SOLVE (CART-1900, flowpath FLOW-0126): EROOTC is its escape CLASS — nearly the
    -- base rate on a large tree (w3: 709 of 711 partial answers rest on an escaped object) — and the class alone does not
    -- say WHERE. G7.EORIG[o] is the port it first escaped at: a saturated port it reached (the real one: through the one
    -- merged ⊤ port it is the saturated port its source fed, G7.TOPFROM, else that source), the queued port fuel stopped,
    -- unknown code's port, or the tainted port whose rule (escmore) released it; what escaped WITH a carrier takes the
    -- carrier's. One number per object. ESCAT (opts.explain / dump) keeps the full chains; this is the answering solve's
    G7.EORIG, G7.TOPFROM = {}, {}
    function G7.eorigin(q) -- (the origin of an object delivered into the saturated port q from the port being solved)
        if q ~= G7.TOPL and q ~= G7.TOPS then return q end
        local src = G7.EPSRC
        return src and (G7.TOPFROM[src] or src) or q
    end
    G7.NSCLASS, G7.NSKINDS = {}, {} -- (a library namespace's class, iolib for io; its members' measured kinds — CART-2043)
    G7.NSDECL = {} -- (a namespace's table members ANOTHER version has, by the meta's `---@version`: package.searchers, CART-2034)
    G7.HOSTMODS, G7.HOSTUSED = {}, {} -- (the host models' module ports; the keys a call bound to a model, CART-1785)
    G7.FNSIZE, G7.WALKBYTES = {}, 0 -- (a walked function's id -> its byte length; the tree's walked bytes)
    do
        local HKINDS = G7.HKINDS
        local P = require 'cartograph.spec.profile'
        for _, nm in ipairs { P.base_for('lua'), require('cartograph.boundary').runtime_for_lang(store.data, 'lua') } do
            local pr = nm and P.load(nm)
            for k, v in pairs(pr and pr.sigs or NOTHING) do if PSIGS[k] == nil then PSIGS[k] = v end end
            for t, k in pairs(pr and pr.kinds or NOTHING) do if HKINDS[t] == nil then HKINDS[t] = k end end
            for t, v in pairs(pr and pr.types or NOTHING) do if type(v) == 'table' and v.kind and HKINDS[t] == nil then HKINDS[t] = v.kind end end
            for sk, c in pairs(pr and pr.creates or NOTHING) do if G7.CREATES[sk] == nil then G7.CREATES[sk] = c end end
            for t, m in pairs(pr and pr.class_fields or NOTHING) do if G7.HFIELDS[t] == nil then G7.HFIELDS[t] = m end end
            for ns, c in pairs(pr and pr.ns_class or NOTHING) do if G7.NSCLASS[ns] == nil then G7.NSCLASS[ns] = c end end
            for ns, m in pairs(pr and pr.declared_members or NOTHING) do if G7.NSDECL[ns] == nil then G7.NSDECL[ns] = m end end
            for ns, t in pairs(pr and pr.types or NOTHING) do
                if type(t) == 'table' and type(t.kinds) == 'table' and G7.NSKINDS[ns] == nil then G7.NSKINDS[ns] = t.kinds end
            end
        end
        for t, k in pairs(opts.host_kinds or NOTHING) do HKINDS[t] = k end
        for sk, c in pairs(opts.creates or NOTHING) do G7.CREATES[sk] = c end
    end
    -- (a host-typed FUNCTION: `function`, or a signature `fun(…): …` — a profile's declared function, CART-2021)
    function G7.isfnty(tn) return tn == 'function' or tn:match('^%(?fun%(') ~= nil end
    -- (what Lua can hand an __eq handler: a table or a userdata — an ordinary table, a host object of a non-scalar,
    -- non-function type, unknown code (EXT: it may be a table). Never a function, a native, a scalar or a thread, CART-2023)
    -- ★ newmeta (CART-1908, flowpath FLOW-0037 / FLOW-0134 / CORE.md D50): `setmetatable({…}, mt)` with the NATIVE
    -- setmetatable is ONE step — the fresh table born with its metatable. As `new t a; setmeta t m` a flow-insensitive
    -- body lets the setmeta re-run on anything t may hold, killing "getmetatable(o) is mt" for every site-a object;
    -- `newmeta x a m` writes only its own fresh row. The rewrite is the one flowpath's certificates were tested on
    -- (probes/newmeta/nm.py): the constructor's `new x a` becomes `newmeta x a m`, the `setmeta x m` a `copy x x` (the
    -- indices stay: tags, positions); the native twin call stays. Only where x has that ONE `new` of the constructor's
    -- site and ONE setmeta in its function, and the tree has NO debug hook and no getlocal / setlocal (a hook or a frame
    -- read could observe the bare temporary — the translation condition, FLOW-0049)
    function G7.newmetas()
        local L = G7.NMPEND
        G7.NMPEND = nil
        if not L or G7.ANYHOOK or (G7.LOCCALLS and #G7.LOCCALLS > 0) or (G7.ANYFRAME and G7.ANYFRAME[1]) then return 0 end
        local n = 0
        for _, c in ipairs(L) do
            local body = G7.REC.fns[c.fn] or NOTHING
            local inew, iset, nnew, nset = nil, nil, 0, 0
            for i, ins in ipairs(body) do
                if ins[2] == c.x then
                    if ins[1] == 'new' then nnew = nnew + 1; if tostring(obinfo[ins[3]]) == c.label then inew = i end
                    elseif ins[1] == 'setmeta' then nset = nset + 1; if ins[3] == c.m then iset = i end end
                end
            end
            if inew and iset and nnew == 1 and nset == 1 then
                body[inew] = { 'newmeta', c.x, body[inew][3], c.m }
                body[iset] = { 'copy', c.x, c.x }
                n = n + 1
            end
        end
        G7.NEWMETAS = n
        return n
    end
    -- ★ GUARD FILTERS (CART-1920, flowpath FLOW-0038 / FLOW-0135, CORE.md D21 / D51): `if type(y) == "table" then … y …`
    -- reads, in its then-block, only what passes the guard — a π-node: a FRESH variable `x = filter(y)` the block reads in
    -- y's place (`["filterType", x, y, tag, positive]`). Only where y is a LOCAL the file never assigns after declaring it
    -- (so x and y name one value for the whole block, closures in it included) and `type` is the global, unshadowed and
    -- never assigned. A heap path (`type(t.f)`) is never refined. Tags as the core's: nil, prim (string / number /
    -- boolean), function, userdata, object (table / thread / cdata).
    -- What passes is the core's Guard.asite exactly or MORE (an extra site is always accepted, a missing one refused): a
    -- positive guard passes a closure only for function, a proxy userdata only for userdata, a host value (a typed one,
    -- a native, unknown code) for any tag but nil, any other object for function / userdata / object; a negative one
    -- drops only what surely has the tag (a closure for ~= "function", a proxy for ~= "userdata"). Where the tree has a
    -- getlocal / setlocal, a setupvalue or an upvaluejoin, y could change under the guard: every filter passes all
    -- (G7.tfiltfix); a debug hook alone does not (CART-2056)
    -- ★ A TABLE SITE IS SURELY A TABLE (flowpath FLOW-0188, CORE.md D52): a constructor's object (`tbl:`), newproxy's
    -- metatable (`proxymt:`) or a library table (G7.LIBSITES, CART-2058) — the dump's sites of kind `table` — passes a positive guard only for object and a negative
    -- one never for object. So `~= "thread"` / `~= "cdata"`, which the core reads as `~= object` too, would drop a table
    -- Lua keeps: those guards get no filter (G7.typeguard)
    G7.GTAG = { ['nil'] = 'nil', string = 'prim', number = 'prim', boolean = 'prim', ['function'] = 'function',
        userdata = 'userdata', table = 'object', thread = 'object', cdata = 'object' } -- (a G7 field: build is at 200 locals)
    function G7.tagpass(o, tag, pos)
        local code = fnports[o] ~= nil
        local ud = not code and tostring(obinfo[o] or ''):match('^proxy:') ~= nil
        if not pos then
            if tag == 'function' then return not code end
            if tag == 'userdata' then return not ud end
            if tag == 'object' then return not G7.tblsite(o) end
            return true
        end
        if tag == 'nil' then return false end
        if code then return tag == 'function' end
        if ud then return tag == 'userdata' end
        if G7.tblsite(o) then return tag == 'object' end
        if TNAME[o] or G7.NATIVE[o] or o == G7.EXT or G7.XC[o] then return true end
        return tag ~= 'prim'
    end
    -- (a constructor's object, newproxy's metatable, and a LIBRARY table — G7.LIBSITES, the clause libraries-never-escape's
    -- sites, which the dump gives kind `table` so flowpath's tblS agrees: CART-2058. `_G` is no table site: kind `globals`)
    function G7.tblsite(o)
        if G7.LIBSITES and G7.LIBSITES[o] then return true end
        local i = tostring(obinfo[o] or ''); return i:find('^tbl:') ~= nil or i:find('^proxymt:') ~= nil
    end
    G7.TFILT = {}
    -- ★ METATABLE GUARDS (CART-1920 filterMeta, flowpath D21 mtEq / D51 passB): `if getmetatable(y) == c then … y …` —
    -- the block reads x = filter(y), ["filterMeta", x, y, c, "__metatable"]. Conditions (D21's translation): `getmetatable`
    -- the native global, unshadowed and never assigned; y as for a type guard; c a local never assigned, DECLARED with a
    -- table constructor (it surely holds a table: a nil c would make the guard "y has no metatable"); `==` only. What
    -- passes is decided AFTER the solve (G7.gfix: the metatable slots and c's sites grow during it) and is passB or more:
    -- an object whose metatable slot, or that table's __metatable field, holds one of c's sites — or is saturated or
    -- unknown code's — a host value, unknown code's object, and an object whose metatable has a metatable of its own
    -- (an __eq could make the tables compare equal: rawequal is the condition). c with a metatable, or saturated: all
    G7.MFILT, G7.TBLDECL = {}, {}
    function G7.metaguard(c, lookup, reasg, txt)
        if not c or c:type() ~= 'binary_expression' then return nil end
        local op, l, r
        for _, x in tsutil.inext, c, -1 do if not x:named() then op = txt(x) elseif not l then l = x elseif not r then r = x end end
        if op ~= '==' then return nil end
        local function gm(n)
            if not (n and n:type() == 'function_call') then return false end
            local f, args = n:field('name')[1], n:field('arguments')[1]
            return f and f:type() == 'identifier' and txt(f) == 'getmetatable' and args and args:named_child_count() == 1
                and args:named_child(0):type() == 'identifier'
        end
        if not gm(l) then l, r = r, l end
        if not (gm(l) and r and r:type() == 'identifier') then return nil end
        local _, gg = lookup('getmetatable')
        if not gg or reasg()['getmetatable'] then return nil end
        local nm, cn = txt(l:field('arguments')[1]:named_child(0)), txt(r)
        if nm == cn then return nil end
        local yp, yg = lookup(nm)
        if yg or not yp or reasg()[nm] then return nil end
        local cp, cg = lookup(cn)
        if cg or not cp or reasg()[cn] or not G7.TBLDECL[cp] then return nil end
        return { nm = nm, y = yp, c = cp }
    end
    function G7.some(p) if not p then return false end; if top[p] then return true end; for _ in each(p) do return true end; return false end
    function G7.mpass(o, cs)
        if o == G7.EXT or G7.XC[o] or TNAME[o] or G7.NATIVE[o] then return true end
        local mp = ofield[o] and ofield[o]['\1mt']
        if not mp then return false end
        if top[mp] then return true end
        for m in each(mp) do
            if cs[m] or m == G7.EXT or G7.XC[m] or TNAME[m] or G7.NATIVE[m] then return true end
            if G7.some(ofield[m] and ofield[m]['\1mt']) then return true end -- (an __eq may run)
            local mm = ofield[m] and ofield[m]['__metatable']
            if mm then
                if top[mm] then return true end
                for k in each(mm) do if cs[k] or k == G7.EXT or G7.XC[k] then return true end end
            end
        end
        return false
    end
    -- (CART-2056: also through an ALIAS — `local t = type(y)`, one name and one value, t and y never assigned in the file and
    -- y still the same variable at the guard: G7.TYPEALIAS[t's port] = { nm, y } — and an `or` of POSITIVE guards on one y
    -- with one tag, which is that guard: self_oracle.to_data's `t == 'string' or t == 'number' or t == 'boolean'`)
    G7.TYPEALIAS = {}
    function G7.typeguard(c, lookup, reasg, txt, strval)
        if c and c:type() == 'parenthesized_expression' and c:named_child_count() == 1 then return G7.typeguard(c:named_child(0), lookup, reasg, txt, strval) end
        if not c or c:type() ~= 'binary_expression' then return nil end
        local op, l, r
        for _, x in tsutil.inext, c, -1 do if not x:named() then op = txt(x) elseif not l then l = x elseif not r then r = x end end
        if op == 'or' then
            local a = G7.typeguard(l, lookup, reasg, txt, strval)
            local b = a and a.pos and G7.typeguard(r, lookup, reasg, txt, strval)
            if b and b.pos and a.y == b.y and a.tag == b.tag then return a end
            return nil
        end
        if op ~= '==' and op ~= '~=' then return nil end
        if l and l:type() == 'string' then l, r = r, l end
        if l and r and l:type() == 'identifier' and r:type() == 'string' then
            local tn = txt(l)
            local tp, tglob = lookup(tn)
            local al = not tglob and tp and G7.TYPEALIAS[tp]
            if not al or reasg()[tn] or reasg()[al.nm] or reasg()['type'] then return nil end
            local yp, yglob = lookup(al.nm)
            if yglob or yp ~= al.y then return nil end
            local lit = strval(r)
            local tag = lit and G7.GTAG[lit]
            if not tag or (op == '~=' and tag == 'object' and lit ~= 'table') then return nil end
            return { nm = al.nm, y = al.y, tag = tag, pos = op == '==' }
        end
        if not (l and r and l:type() == 'function_call' and r:type() == 'string') then return nil end
        local f, args = l:field('name')[1], l:field('arguments')[1]
        if not (f and f:type() == 'identifier' and txt(f) == 'type' and args and args:named_child_count() == 1) then return nil end
        local _, tg = lookup('type')
        if not tg or reasg()['type'] then return nil end
        local a = args:named_child(0)
        if a:type() ~= 'identifier' then return nil end
        local nm = txt(a)
        local p, glob = lookup(nm)
        if glob or not p or reasg()[nm] then return nil end
        local lit = strval(r)
        local tag = lit and G7.GTAG[lit]
        if not tag or (op == '~=' and tag == 'object' and lit ~= 'table') then return nil end
        return { nm = nm, y = p, tag = tag, pos = op == '==' }
    end
    -- ★ A CONJUNCTION OF GUARDS (CART-2055): `if type(t) == "table" and getmetatable(t) == c then` — every conjunct holds in
    -- the then-block, so each guard is a filter there, applied in order: x1 = filter(y), x2 = filter(x1), the block reads
    -- the last (and guards on two locals filter each). A conjunct may also be a bare local (`arg and getmetatable(arg) ==
    -- cls`): a truthiness test, no filter. Anything else in the chain → no filter at all (a precaution: a call there runs
    -- between the guards). -> the guards in evaluation order, or nil when there is none
    function G7.guards(c, lookup, reasg, txt, strval)
        while c and c:type() == 'parenthesized_expression' and c:named_child_count() == 1 do c = c:named_child(0) end
        if not c then return nil end
        local g = G7.typeguard(c, lookup, reasg, txt, strval) or G7.metaguard(c, lookup, reasg, txt)
        if g then return { g } end
        if c:type() ~= 'binary_expression' then return nil end
        local op, l, r
        for _, x in tsutil.inext, c, -1 do if not x:named() then op = txt(x) elseif not l then l = x elseif not r then r = x end end
        if op ~= 'and' or not (l and r) then return nil end
        local out = {}
        for _, side in ipairs({ l, r }) do
            local gs = G7.guards(side, lookup, reasg, txt, strval)
            if gs then
                for _, x in ipairs(gs) do out[#out + 1] = x end
            elseif side:type() == 'identifier' then
                local _, glob = lookup(txt(side))
                if glob then return nil end
            else
                return nil
            end
        end
        return #out > 0 and out or nil
    end
    -- (does the block hold a function — a closure that could CAPTURE the filtered variable? flowpath boxes captured
    -- variables, D32, and a filter writing a BOX is untested there: such a block is not refined — a precaution)
    function G7.hasfn(b)
        if not b then return false end
        local t = b:type()
        if t == 'function_definition' or t == 'function_declaration' then return true end
        for _, x in tsutil.inamed, b, -1 do if G7.hasfn(x) then return true end end
        return false
    end
    -- (a filter passes everything where a local or an upvalue may be rewritten UNSEEN — debug.setlocal / setupvalue /
    -- upvaluejoin anywhere, by name or by identity: G7.LOCALW, set by their models whether or not a dump records — or
    -- a frame call is listed. A debug HOOK alone does not: it changes y only through those (CART-2056 — the tree's two
    -- budget hooks, `debug.sethook(function () error(...) end, '', n)`, had turned every filter of the tree off; unknown
    -- code, as a hook or called, uses no debug function: flowtype's standing reading, flowpath D39 HO (3))
    -- (asked at the end of every solve(): a model reached BY VALUE runs during one — the first yes is kept, G7.TFILTW,
    -- and a filter walked later passes all at once. -> whether it widened now)
    function G7.tfiltfix()
        if G7.TFILTW then return false end
        if G7.LOCALW or (G7.LOCCALLS and #G7.LOCCALLS > 0) or (G7.ANYFRAME and G7.ANYFRAME[1]) then
            G7.TFILTW = true
            G7.mu(function () for _, f in ipairs(G7.TFILT) do edge(f[1], f[2]) end end) -- (no IR: x stays the filter's alone)
            return true
        end
        return false
    end
    function G7.eqable(o)
        if fnports[o] or G7.NATIVE[o] then return false end
        local tn = TNAME[o]
        if tn and (SCALAR[tn] or G7.isfnty(tn)) then return false end
        return not tostring(obinfo[o] or ''):match('^thread:')
    end
    -- (a store the host kind refused, under explain: counted per type and field, its sites kept — CART-2045)
    function G7.hdrop(tn, f, site, si)
        local key = tn .. '\0' .. f
        local r = G7.HDROP[key]
        if not r then r = { type = tn, field = f, kind = G7.hostkind(tn), st = {}, sites = {} }; G7.HDROP[key] = r end
        if si then r.st[si] = true end
        if site then r.sites[site] = true end
    end
    function G7.hostkind(tn)
        local HKINDS = G7.HKINDS
        local k = HKINDS[tn]
        if k then return k end
        if SCALAR[tn] or tn:match('^%(?fun%(') or tn == 'function' then k = 'prim'
        elseif tn:match('%[%]$') or tn:match('^table<') or tn == 'table' or tn:match('^{') then k = HKINDS.table or 'members'
        else k = 'members' end
        HKINDS[tn] = k
        return k
    end
    -- ★ CREATION (the user: "we're missing creation semantics"). A profile signature says what TYPE it returns, not how
    -- the value COMES TO BE: created by the call (`vim.split`, `io.open`, WoW's CreateFrame), one of its arguments (a
    -- generic `T -> T`: genarg, CART-1653), or an existing host object (`io.stdout`). Declared by the profile's
    -- `creates[sig] = 'new' | 'shared'` and opts.creates; else an OPEN kind is 'new' — its fields are written, so two
    -- calls' values must not share them — and every other kind 'shared' (no fields: identity cannot matter). A 'new'
    -- value is an object of its own per call SITE (its result port), typed as the type object is
    function G7.creates(key, rt)
        local c = key and G7.CREATES[key]
        if c then return c end
        return G7.hostkind(rt) == 'open' and 'new' or 'shared'
    end
    -- (a declared `any` / `unknown` result of a call PASSING ARGUMENTS is no fixed host value: the builtin may return
    -- what it was handed — table.remove did — so the port is TAINTED in the taint phase, nil here, CART-1790)
    G7.ANYT, G7.IRES = {}, {} -- (IRES: the result ports of a call whose result the solve models itself)
    function G7.retobj(rt, r, key, args)
        -- (and the ARGUMENTS ESCAPE: a tainted port holds the escaped objects, so what the builtin returns of its
        -- arguments must be among them — `local tr = table.remove; tr(s)` came back holding nothing, CART-1791)
        if (rt == 'any' or rt == 'unknown') and args and #args > 0 then G7.ANYT[#G7.ANYT + 1] = { r, args }; return nil end
        if G7.creates(key, rt) ~= 'new' then return typeobj(rt) end
        local m = G7.FRESH[r]
        if not m then m = {}; G7.FRESH[r] = m end
        local o = m[rt]
        if not o then o = newobj('new:' .. rt .. '@' .. tostring(r)); TNAME[o] = rt; m[rt] = o end
        return o
    end
    -- (os.date("*t")'s table at call site `site`, into port r: an ordinary Lua table — no host type, so code's stores
    -- are read back — whose fields hold the scalar parts of the profile's osdate class, CART-2030)
    -- (a host RECORD's scalar fields, as stores into the ordinary table at tp: each field of the profile's class `cls`
    -- holds its declared scalar parts — osdate's integers, debuginfo's source / currentline … CART-2030, CART-2022)
    function G7.recscalars(tp, cls)
        for f, ty in sorted(G7.HFIELDS[cls] or NOTHING) do
            local vp = new()
            for part in (tostring(ty):gsub('%s', '') .. '|'):gmatch('([^|]*)|') do
                part = part:gsub('%?$', '')
                if SCALAR[part] and part ~= 'nil' then addobj(vp, typeobj(part)) end
            end
            storec(tp, f, vp)
        end
    end
    function G7.osdate(r, site)
        local tp = new()
        addobj(tp, newobj('osdate:' .. site))
        G7.recscalars(tp, 'osdate')
        edge(tp, r)
    end
    -- (a declared type that is ONE type: `X?` / `X|nil` is X, a real union is none)
    local function onetype(ty)
        if type(ty) ~= 'string' then return nil end
        if ty:match('^%(?fun%(') then return (ty:gsub('^%s+', ''):gsub('%s+$', '')) end
        local one
        for part in (ty:gsub('%s', '') .. '|'):gmatch('([^|]*)|') do
            part = part:gsub('%?$', ''):gsub('%*$', '')
            if part ~= '' and part ~= 'nil' then
                if one and one ~= part then return nil end
                one = part
            end
        end
        return one
    end
    local RET = {}
    local function retk(key, k) -- the k-th declared return of a profile signature
        local ck = k == 1 and key or (key .. '\0' .. k)
        local r = RET[ck]
        if r ~= nil then return r or nil end
        local sg = PSIGS[key]
        local rk = type(sg) == 'table' and sg.returns and sg.returns[k]
        local one = onetype(rk and rk.type)
        RET[ck] = one or false
        return one
    end
    -- ★ A UNION RETURN IS EACH OF ITS PARTS (CART-2035): onetype calls a real union NONE, so a builtin declared
    -- `string|osdate`, `integer|table`, `string|integer[][]` got no object at all — its result empty and untainted, a
    -- certifiable wrong answer in a closed solve (luajit 2 signatures, wow 2, nvim 79). Where retk gives nothing, each
    -- non-nil part is an object of its own, as a one-type return is: a literal part its scalar type ('a' string, 0
    -- integer, true boolean). A generic part (`T1|T2`: vim.tbl_deep_extend) stays its NAME: the by-name call binds it to
    -- its argument as genarg binds a one-type generic (G7.genbind), else it is `any`. Split at depth 0 only, outer
    -- parentheses off: `fun(a: x|y)` and `table<K, V|W>` are ONE part, `(boolean|string|nil)` three.
    -- Memoized like retk: { part, ... } or false
    G7.RETP = {} -- (a G7 field: build is at Lua's 200 locals)
    function G7.retparts(key, k)
        local ck = k == 1 and key or (key .. '\0' .. k)
        local r = G7.RETP[ck]
        if r ~= nil then return r or nil end
        local sg = PSIGS[key]
        local rk = type(sg) == 'table' and sg.returns and sg.returns[k]
        local ty = rk and rk.type
        r = false
        if type(ty) == 'string' then ty = ty:gsub('^%s+', ''):gsub('%s+$', ''); ty = ty:match('^%((.*)%)$') or ty end
        if type(ty) == 'string' and not onetype(ty) then
            local parts, seen, depth, from = {}, {}, 0, 1
            local function put(p)
                p = p:gsub('^%s+', ''):gsub('%s+$', ''):gsub('%?$', ''):gsub('%*$', '')
                if p:match("^'.*'$") or p:match('^".*"$') then p = 'string'
                elseif p:match('^%-?%d+$') then p = 'integer'
                elseif p:match('^%-?%d*%.%d+$') then p = 'number'
                elseif p == 'true' or p == 'false' then p = 'boolean' end
                if p ~= '' and p ~= 'nil' and not seen[p] then seen[p] = true; parts[#parts + 1] = p end
            end
            for i = 1, #ty do
                local ch = ty:sub(i, i)
                if ch:match('[%(<{%[]') then depth = depth + 1
                elseif ch:match('[%)>}%]]') then depth = depth - 1
                elseif ch == '|' and depth == 0 then put(ty:sub(from, i - 1)); from = i + 1 end
            end
            put(ty:sub(from))
            if #parts > 0 then r = parts end -- (`0|1` is ONE part after its literals: integer)
        end
        G7.RETP[ck] = r
        return r or nil
    end
    -- ★ A GENERIC RETURN IS ITS ARGUMENT (CART-1653): `assert(v: T, …): T` returns v — not an object of a type named
    -- `T`. 48 of lua/cartograph's empty receivers were `A().node(…)` with A = `assert(require(…).load())`: the algebra
    -- table never arrived, a bare `T` did. A return whose type is a generic-shaped name (T, K, V, T1) that also types a
    -- parameter takes that parameter's argument -> its index, or nil
    -- ★ A GENERIC CONTAINER RETURN (CART-1831): `vim.tbl_keys(t: table<T, any>): T[]` is a list of t's keys, not a host
    -- `T[]` whose element is a fixed `type:T`. Per the parameters: one typed `T[]` is the argument itself (fn.sort,
    -- fn.reverse, list.unique return it; for list_slice's copy, aliasing over-approximates); else a NEW list per call
    -- whose elements are the arguments typed T, the elements of a `table<K, T>` / the keys of a `table<T, V>`, or both
    -- for `T|T[]` (vim._ensure_list). -> { alias = i?, srcs = { { i, '[]' | '{k}' | nil } } } or nil
    G7.GENL, G7.GENO = {}, {}
    G7.ANDB = {} -- (an `a and b` result port -> b's port, for the `or` it is the left operand of)
    G7.VIA = open and {} or nil -- (open mode: a load's reader list -> reader -> the children it came through, CART-1784)
    G7.ANDF = {} -- (a dump's `a and b`: { a, result, function } — what the filter passed is emitted after the solve, CART-1832)
    function G7.genlist(key, rt)
        if not rt:match('^[A-Z]%d?%[%]$') then return nil end
        local c = G7.GENL[key]
        if c ~= nil then return c or nil end
        local sg, pts = PSIGS[key], {}
        for i, pm in ipairs(type(sg) == 'table' and sg.params or NOTHING) do
            pts[i] = pm.name ~= '...' and type(pm.type) == 'string' and pm.type:gsub('%?$', ''):gsub('%s', '') or ''
        end
        c = G7.genplan(pts, rt) or false
        G7.GENL[key] = c
        return c or nil
    end
    -- (the plan over a function's parameter types — a signature's, or a function type's at a call through a value)
    function G7.genplan(pts, rt)
        local X = rt:match('^([A-Z]%d?)%[%]$')
        if not X then return nil end
        local plan = { srcs = {} }
        for i, pt in ipairs(pts) do
            if pt == X .. '[]' then plan = { alias = i, srcs = {} }; break end
            if pt == X then plan.srcs[#plan.srcs + 1] = { i }
            elseif pt:match('^table<[^,]+,(.+)>$') == X then plan.srcs[#plan.srcs + 1] = { i, '[]' }
            elseif pt:match('^table<([^,]+),') == X then plan.srcs[#plan.srcs + 1] = { i, '{k}' }
            elseif pt == X .. '|' .. X .. '[]' or pt == X .. '[]|' .. X then plan.alias = plan.alias or i; plan.srcs[#plan.srcs + 1] = { i } end
        end
        if not plan.alias and not plan.srcs[1] then return nil end
        return plan
    end
    function G7.applylist(plan, aps, r, key)
        if plan.alias and aps[plan.alias] then edge(aps[plan.alias], r) end
        if not plan.srcs[1] or G7.GENO[r] then return end -- (one list per result port: the direct call and its typed value both reach it)
        local o = newobj('tbl:host:' .. key .. '@' .. tostring(r))
        G7.GENO[r] = o
        -- (stored through a port of its OWN: r may also hold the aliased argument — `_ensure_list(x)` — and a store
        -- through r would make x an element of itself)
        local lp = new()
        addobj(lp, o)
        for _, sc in ipairs(plan.srcs) do
            local a = aps[sc[1]]
            if a then
                local v = sc[2] and field(a, sc[2]) or a
                local kp = new(); addobj(kp, typeobj('number')) -- (an array position: a raw store under a number key, as table.insert's)
                G7.RAWSTORE, G7.NEXTK = true, kp
                storec(lp, '[]', v)
                G7.RAWSTORE = nil
                storec(lp, '{k}', kp) -- (its key joins the key set, as rawset's)
            end
        end
        edge(lp, r)
    end
    local GEN = {}
    local function genarg(key, k)
        local ck = key .. '\0' .. k
        local g = GEN[ck]
        if g ~= nil then if g then return g[1], g[2] end; return nil end
        g = false
        local sg = PSIGS[key]
        local rk = type(sg) == 'table' and sg.returns and sg.returns[k]
        local rt = rk and type(rk.type) == 'string' and rk.type:gsub('%?$', '')
        local gf
        if rt and rt:match('^[A-Z]%d?$') then
            for i, pm in ipairs(sg.params or NOTHING) do
                -- (a VARARG of that type, `vim.F.if_nil(...: T): T`: any argument from there on, gf '...', CART-1830)
                if pm.name == '...' and type(pm.type) == 'string' and pm.type:gsub('%?$', ''):gsub('%s', '') == rt then g, gf = i, '...'; break end
                local pt = pm.name ~= '...' and type(pm.type) == 'string' and pm.type:gsub('%?$', ''):gsub('%s', '')
                if pt == rt then g = i; break end
                -- (an ELEMENT of an argument: `T` returned where a parameter is `T[]` or `table<K, T>` — its `[]`; `K`
                -- of a `table<K, …>` — its keys. A generic name left unbound had been a fixed host value, CART-1790)
                if pt == rt .. '[]' or (pt and pt:match('^table<[^,]+,(.+)>$') == rt) then g, gf = i, '[]'; break end
                if pt and pt:match('^table<([^,]+),') == rt then g, gf = i, '{k}'; break end
            end
        end
        GEN[ck] = g and { g, gf } or false
        if g then return g, gf end
        return nil
    end
    -- (does a by-name callee's ROOT name the global — unshadowed, or a local declared from that global? CART-2048)
    function G7.sigroot(fname, lookup)
        local root = fname:match('^([%a_][%w_]*)')
        if not root then return false end
        local p, glob = lookup(root)
        return glob or (p ~= nil and G7.GALIAS[p] == root) or false
    end
    -- (a generic PART of a union return, CART-2035: the parameter it binds, as genarg binds a one-type generic — the
    -- argument, its elements `[]`, its keys `{k}`, from a vararg on `...` — or nil: unbound, `any`)
    function G7.genbind(key, rt)
        local sg = PSIGS[key]
        for i, pm in ipairs(type(sg) == 'table' and sg.params or NOTHING) do
            local pt = type(pm.type) == 'string' and pm.type:gsub('%?$', ''):gsub('%s', '')
            if pm.name == '...' and pt == rt then return i, '...' end
            if pm.name ~= '...' then
                if pt == rt then return i end
                if pt == rt .. '[]' or (pt and pt:match('^table<[^,]+,(.+)>$') == rt) then return i, '[]' end
                if pt and pt:match('^table<([^,]+),') == rt then return i, '{k}' end
            end
        end
        return nil
    end
    -- (a function TYPE's returns: `fun(a: integer): TSNode, string` -> { 'TSNode', 'string' }; wrapped in parentheses
    -- too. Anything else is no function type: nil)
    local FUNRETS = {}
    G7.FUNGEN = {} -- (a function type -> per return, the { argument index, '[]' | '{k}' | nil } a generic return binds)
    G7.FUNPTS = {} -- (a function type -> its parameter types)
    funrets = function (tn)
        local r = FUNRETS[tn]
        if r ~= nil then return r or nil end
        local s = tn:match('^%((.*)%)$') or tn
        local params = s:match('^fun(%b())')
        if not params then FUNRETS[tn] = false; return nil end
        local list = s:sub(4 + #params):match('^%s*:%s*(.-)%s*$')
        r = {}
        if list and list ~= '' then
            local depth, from = 0, 1
            -- (read whole, CART-1828: `...` (`fun():string, ...`, gmatch's iterator) is no one type, no value here. A
            -- GENERIC return its own parameters type — T of `fun(orig: T): T`, V of `fun(table: V[], …):integer, V`,
            -- K of `table<K, V>` — is the call's argument, its element or its key, as genarg binds a signature's
            -- (CART-1653/1790): G7.FUNGEN, applied at the call. Read as a type it had been a fixed host site no code holds —
            -- `type:V` swallowed `item.text = …` on vimruntime's TSTreeView:iter() loop, `type:T` sat in 110 results on
            -- the self tree, CART-1830)
            local gen, pts = {}, {}
            do
                local inner, d, f0 = params:sub(2, -2), 0, 1
                local function param(x)
                    local va = x:match('^%s*%.%.%.%s*:%s*(.-)%s*$')
                    local ty = va or x:match('^%s*[%a_][%w_]*%??%s*:%s*(.-)%s*$') or x
                    ty = ty:gsub('%?$', ''):gsub('%s', '')
                    pts[#pts + 1] = va and ('...' .. ty) or x:match('^%s*%.%.%.') and '' or ty
                end
                for i = 1, #inner do
                    local ch = inner:sub(i, i)
                    if ch:match('[%(<{%[]') then d = d + 1
                    elseif ch:match('[%)>}%]]') then d = d - 1
                    elseif ch == ',' and d == 0 then param(inner:sub(f0, i - 1)); f0 = i + 1 end
                end
                if inner:match('%S') then param(inner:sub(f0)) end
            end
            local function bind(t)
                if not t:match('^[A-Z]%d?$') then return nil end
                for i, pt in ipairs(pts) do
                    if pt == '...' .. t then return { i, '...' } end
                    if pt == t then return { i } end
                    if pt == t .. '[]' or pt:match('^table<[^,]+,(.+)>$') == t then return { i, '[]' } end
                    if pt:match('^table<([^,]+),') == t then return { i, '{k}' } end
                end
                return nil
            end
            local function put(part)
                local t = onetype((part:gsub('^%s*[%a_][%w_]*%s*:%s+', '')))
                local g = t and bind(t)
                gen[#r + 1] = g or false
                -- (a generic its parameters do not bind is `any`, as at a direct call)
                if t and not g and t:match('^[A-Z]%d?$') then t = 'any' end
                r[#r + 1] = t and t ~= '...' and not g and t or false
            end
            for i = 1, #list do
                local ch = list:sub(i, i)
                if ch:match('[%(<{%[]') then depth = depth + 1
                elseif ch:match('[%)>}%]]') then depth = depth - 1
                elseif ch == ',' and depth == 0 then put(list:sub(from, i - 1)); from = i + 1 end
            end
            put(list:sub(from))
            G7.FUNGEN[tn] = gen
            G7.FUNPTS[tn] = pts
        end
        FUNRETS[tn] = r
        return r
    end
    local function mflow(recv, m, res, k) -- a method on a TYPED object returns its signature's type (its k-th)
        k = k or 1
        local l = mflows[recv]
        if not l then l = {}; mflows[recv] = l end
        l[#l + 1] = { m, res, k }
        for o in each(recv) do
            local tn = TNAME[o]
            local rt = tn and retk(tn .. '#' .. m, k)
            if rt then addobj(res, G7.retobj(rt, res, tn .. '#' .. m))
            elseif tn then for _, pt in ipairs(G7.retparts(tn .. '#' .. m, k) or NOTHING) do addobj(res, G7.retobj(pt, res, tn .. '#' .. m)) end end
        end
    end
    -- (the loop's reader callbacks, made once — CART-1839: a closure per pop was an FNEW in the loop body, NYI in LuaJIT
    -- 2.1's recorder. G7.RDD is the delta handed on, saved around readers())
    function G7.rdbits(q) addbits(q, G7.RDD) end
    function G7.rdadd(q) for _, o in dit(G7.RDD) do addobj(q, o) end end
    local function solve()
        if walking then walking = false; NW, NOW = N, NO; G7.CURLOC = nil; G7.CURFN = nil end
        if OUT then return end
        while head <= tail do
            if FUEL then
                if FUEL <= 0 then OUT = true; break end
                FUEL = FUEL - 1
            end
            local p = pop()
            if order == 'fifo' and head > tail then head, tail = 1, 0 end
            inwl[p] = nil
            G7.EPSRC = p -- (the port being solved: an object it delivers into ⊤ escaped here, CART-1900)
            if top[p] then
                G7.mtcopy(p)
                -- (SPREAD only: without it a saturated port DROPS OUT — the taint phase covers what it lost. A port queued
                -- before it saturated reached this branch by SCHEDULE and saturated its successors, load and call results:
                -- saturation counts went non-monotone in CAP — 15,358 / 13,246 / 20,955 at CAP 16 / 32 / 64, CART-1741)
                if spread then
                    for q in sit(succ[p]) do settop(q) end
                    if fowner[p] then readers(fowner[p], fname[p], settop) end
                    do local LREC, i = G7.LREC, loads[p]; i = i and LREC[i + 3]; while i do settop(LREC[i + 1]); if i == loads[p] then break end; i = LREC[i + 3] end end
                    do local CREC, i = G7.CREC, calls[p]; i = i and CREC[i + 4]; while i do local r = CREC[i + 1]; if r == false then r = nil end; if type(r) ~= 'table' then settop(r) end; if i == calls[p] then break end; i = CREC[i + 4] end end
                end
            else
                local d = delta[p]
                delta[p] = nil
                if G7.XARR then G7.ESRC = p end -- (what the loop delivers from p: its copies, readers, loads, filters)
                if G7.RG and G7.RG[p] then G7.rgspread(p) end
                if type(d) == 'table' and d.bs then
                    -- (a DENSE delta: the copy edges and the field's readers in bulk; the rest per object)
                    local db = d
                    local anytop = false
                    for q in sit(succ[p]) do addbits(q, db); if top[q] then anytop = true end end
                    if anytop and G7.TOPL then G7.resucc(p) end -- CART-1742
                    if fowner[p] then local sv = G7.RDD; G7.RDD = db; readers(fowner[p], fname[p], G7.rdbits); G7.RDD = sv end
                    d = {}
                    for o in bs_iter(db) do d[#d + 1] = o end
                elseif d then
                    local anytop = false
                    if G7.TR then G7.TSRC, G7.TKIND = p, 'copy' end
                    for q in sit(succ[p]) do for _, o in dit(d) do addobj(q, o) end; if top[q] then anytop = true end end
                    if anytop and G7.TOPL then G7.resucc(p) end -- CART-1742
                    if G7.TR then G7.TKIND = 'read' end
                    if fowner[p] then local sv = G7.RDD; G7.RDD = d; readers(fowner[p], fname[p], G7.rdadd); G7.RDD = sv end
                    if G7.TR then G7.TSRC, G7.TKIND = nil, nil end
                end
                if d then
                    local LREC, li = G7.LREC, loads[p]
                    li = li and LREC[li + 3]
                    while li do
                        local f1, d1, s1 = LREC[li], LREC[li + 1], LREC[li + 2]
                        if G7.RG and G7.RG[p] and not G7.RG[d1] then G7.rgthru(d, d1, dit) end
                        for _, o in dit(d) do load_obj(o, f1, d1, nil, s1) end
                        if li == loads[p] then break end
                        li = LREC[li + 3]
                    end
                    local SREC, si = G7.SREC, stores[p]
                    si = si and SREC[si + 2]
                    while si do
                        local st1, st2, si0 = SREC[si], SREC[si + 1], si
                        if si == stores[p] then si = nil else si = SREC[si + 2] end
                        for _, o in dit(d) do
                            -- (a host object takes a store only when its kind is OPEN: a 'prim' raises, a 'members' one has
                            -- its declared members only, CART-1761)
                            local tn = TNAME[o]
                            if (not tn or G7.hostkind(tn) == 'open') and not (fnports[o] and st1 == '\1mt') and not (st1 == '\1mt' and G7.MTT and G7.gemeta(p, o)) then edge(st2, ofp(o, st1))
                            elseif G7.HDROP and tn and G7.hostkind(tn) ~= 'open' then G7.hdrop(tn, st1, G7.SSITE[si0], si0) end
                        end
                    end
                    G7.mtcopy(p)
                    for _, r in ipairs(G7.COPY[p] or NOTHING) do
                        for _, x in dit(d) do
                            if p == r[1] then for s0 in each(r[2]) do G7.copypair(s0, x, r[3]) end end
                            if p == r[2] then for o in each(r[1]) do G7.copypair(x, o, r[3]) end end
                        end
                    end
                    local CREC, ci = G7.CREC, calls[p]
                    ci = ci and CREC[ci + 4]
                    while ci do
                        local a1, r1, s1, e1 = CREC[ci], CREC[ci + 1], CREC[ci + 2], CREC[ci + 3]
                        if r1 == false then r1 = nil end; if s1 == false then s1 = nil end; if e1 == false then e1 = nil end
                        if type(a1) == 'number' then local bp = G7.bindcallp; for _, o in dit(d) do bp(o, a1, r1, s1, e1) end
                        else for _, o in dit(d) do bindcall(o, a1, r1, s1, e1) end end
                        if ci == calls[p] then break end
                        ci = CREC[ci + 4]
                    end
                    local AREC, ai = G7.AREC, ARGERR[p]
                    ai = ai and AREC[ai + 1]
                    while ai do
                        local ce = AREC[ai]
                        if ai == ARGERR[p] then ai = nil else ai = AREC[ai + 1] end
                        for _, o in dit(d) do local fpp = fnports[o]; if fpp and fpp.err then edge(fpp.err, ce) end end
                    end
                    for _, fl in ipairs(filters[p] or NOTHING) do
                        for _, o in dit(d) do if fl[2](o) then addobj(fl[1], o) end end
                    end
                    for _, mf in ipairs(mflows[p] or NOTHING) do
                        for _, o in dit(d) do
                            local tn = TNAME[o]
                            local rt = tn and retk(tn .. '#' .. mf[1], mf[3] or 1)
                            if rt then addobj(mf[2], G7.retobj(rt, mf[2], tn .. '#' .. mf[1]))
                            elseif tn then for _, pt in ipairs(G7.retparts(tn .. '#' .. mf[1], mf[3] or 1) or NOTHING) do addobj(mf[2], G7.retobj(pt, mf[2], tn .. '#' .. mf[1])) end end
                        end
                    end
                    local smc = G7.SMC[p]
                    if smc then for _, o in dit(d) do if TNAME[o] == 'string' then G7.runsmc(smc); break end end end
                    -- (a FUNCTION takes no metatable — setmetatable raises on one, the dump's clause function-no-metatable:
                    -- a Lua link to a function target is not made, unless debug.setmetatable reached that target.
                    -- WoW w3: 9 of the top 26 __index objects were functions, CART-1838)
                    for _, idx in ipairs(protos_at[p] or NOTHING) do
                        local lua = LUAIDX[idx]
                        local nofn = lua and not G7.DBGMT[p]
                        for _, o in dit(d) do if not (G7.MTT and G7.gemeta(p, o)) and not (nofn and fnports[o]) then for c in each(idx) do protolink(o, c, lua, idx) end end end
                    end
                    local plua = LUAIDX[p]
                    for _, t in ipairs(protos_rev[p] or NOTHING) do
                        local nofn = plua and not G7.DBGMT[t]
                        for o in each(t) do if not (G7.MTT and G7.gemeta(t, o)) and not (nofn and fnports[o]) then for _, c in dit(d) do protolink(o, c, plua, p) end end end
                    end
                end
            end
        end
        G7.ESRC = nil
        -- (a frame write seen — at a walk, or by a model this drain reached by value: every guard filter passes all from
        -- now on, and the drain goes on, CART-2056. Asked at the end of EVERY solve, so no phase can miss it)
        if not G7.TFILTW and G7.tfiltfix() then return solve() end
    end
    local named = {}
    local function port(key)
        local p = named[key]
        if not p then p = new(); named[key] = p end
        return p
    end
    -- ★ A CHUNK RAISES INTO ITS REQUIRER (CART-1998, flowpath FLOW-0075): what a file's top-level code raises goes to that
    -- chunk's OWN port `e:chunk:<file>` — and from it to GERR, module-level code's, as before — so a `require` of the file
    -- can hand it to the requiring code's error port: `pcall(fc)`, fc requiring a module that raises, catches it, as Lua
    -- does at the first require. (Flow-insensitive: every require of the module, not only the first.) The dump keeps
    -- GERR as each chunk's error port; the require's route has no core instruction (require is a copy of the module's
    -- result), so it is listed in `require_raises` for the checker
    G7.CHERR, G7.REQRAISE = {}, {}
    function G7.cherr(file)
        local p = G7.CHERR[file]
        if not p then
            p = port('e:chunk:' .. file)
            G7.CHERR[file] = p
            if G7.REC then G7.REC.errp[p] = true end
            edge(p, gerr())
        end
        return p
    end
    if G7.REC then G7.ISELF = port('s:init') end -- (init's `self`, by the walk too: CART-1825)
    G7.CHUNKSELF = {} -- (a file chunk's dump `self`: 'chunk:<file>' -> its walk port)
    -- ★ THE GLOBALS ARE THE FIELDS OF ONE TABLE, _G (CART-1707): a global's port IS field `name` of GOBJ, so `_G.q = b`,
    -- `_G[k] = v` and `rawset(_G, …)` write it; a global READ is a load through GPORT, copied into a port of the
    -- reading FUNCTION (G7.GR: function id -> name -> port), so `setfenv(f, env)` adds env's field to f's reads — and
    -- to the functions nested in f, which inherit its environment — and nowhere else. getfenv returns G7.FENVP: _G and
    -- every environment setfenv set
    -- ★ ONE ENVIRONMENT PER PROGRAM (CART-1737, cartograph.programs): the globals table and the string library are a
    -- PROGRAM's — the files that run in one process. One environment unless config or derived evidence splits them;
    -- G7.ENV is the walked file's, G7.ISG / G7.ISGP every environment's _G object / port
    G7.ENVS, G7.ENVL, G7.ISG, G7.ISGP, G7.LENV = {}, {}, {}, {}, {}
    function G7.useenv(e)
        G7.ENV = e
        G7.GOBJ, G7.GPORT, G7.GREAD, G7.FENVP, G7.STRLIB = e.GOBJ, e.GPORT, e.GREAD, e.FENVP, e.STRLIB
    end
    function G7.gport(name)
        local key = G7.ENV.name == 'default' and ('g:' .. name) or ('g:' .. G7.ENV.name .. ':' .. name)
        local p = named[key]
        if not p then p = ofp(G7.GOBJ, name); named[key] = p end
        return p
    end
    -- ★ BUILTINS AS OBJECTS (CART-1791; flowpath FLOW-0058 / FLOW-0083): a builtin reached by VALUE — `local tinsert =
    -- table.insert`, `local rg = rawget`, `tinsert or table.insert` — had no object, its call's callee was empty and
    -- under `unknown-receiver` ran NOTHING: wrong whole answers on certified dumps (WoW: 138 renamed, 427 same-name).
    -- Each builtin that can carry an object — a parameter or result not all primitive, by the base runtime's
    -- signatures (and the profile's plain globals: WoW's tinsert) — is a NATIVE object its global or library field
    -- holds. A call through one whose text did not name it is a LOST call until the builtin has a model: results
    -- tainted, arguments escaped (bindcall). A native is a function VALUE with no fields: it never escapes, and the dump
    -- states it a FIXED host site (host prim), which the E-tables drop. (A string METHOD runs its builtin's model once
    -- the receiver holds a string — G7.SMC, CART-2007; nested namespaces such as vim.fn wait for the models)
    G7.NOESC, G7.NATIVE, G7.NATOBJ, G7.NATKEYS, G7.TEXTH, G7.NATLOST = {}, {}, {}, {}, {}, {}
    G7.NIDX = {} -- (a native __index handler's call per (handler, object, key port): idxcall, CART-2029)
    G7.PKGHOST = {} -- (package's tables the host reads, escaped after the solve: G7.pkgloaded, CART-2030)
    -- (★ A SCALAR'S TYPE OBJECT NEVER ESCAPES, CART-1869: type:string, number, boolean, nil stand for VALUES — no table
    -- outside code may write. A handed table's key set holds type:string, and the escape closure had followed it; the
    -- string metatable and its __index, what a string reaches, are never-escaping library sites. Those made before here)
    for t, o in pairs(TYPEOBJ) do if SCALAR[t] then G7.NOESC[o] = true end end
    G7.NAMEDRUN = { ['debug#setmetatable'] = true, ['debug#getmetatable'] = true, ['debug#setupvalue'] = true,
        ['debug#getupvalue'] = true, ['debug#upvaluejoin'] = true }
    G7.UPVGAP = { ['debug#setupvalue'] = 'debug-upvalue', ['debug#getupvalue'] = 'debug-upvalue', ['debug#upvaluejoin'] = 'debug-upvalue',
        ['debug#setlocal'] = 'debug-local', ['debug#getlocal'] = 'debug-local' }
    G7.NAMEDRUN['debug#setlocal'], G7.NAMEDRUN['debug#getlocal'] = true, true
    G7.NAMEDRUN['debug#getregistry'] = true
    G7.NAMEDRUN['table#move'] = true -- (by name it ran nothing: the model runs, CART-1814)
    -- (assert returns EVERY argument when the first is truthy: by name only the signature's generic `T` — its first —
    -- had flowed, results 2..n were empty or the declared `any`'s taint; the alias ran the model and was right. By name
    -- the model runs too, its copies in the IR, CART-2006)
    G7.NAMEDRUN['assert'] = true
    G7.NAMEDRUN['table#foreach'], G7.NAMEDRUN['table#foreachi'] = true, true -- (its result is f's: by name `any`'s taint)
    G7.NAMEDRUN['string#gsub'] = true -- (a table replacement's __index runs, CART-2007)
    G7.SETFENVS = {} -- (every setfenv / debug.setfenv call: { fn, port | level } — the dump's fixed-env decision, CART-1813)
    G7.UPVCALLS = {} -- (debug.setupvalue / getupvalue / upvaluejoin calls by name, for the dump: CART-1813)
    G7.LOCCALLS = {} -- (debug.setlocal / getlocal calls by name, for the dump: CART-1956)
    G7.LOCALW = nil -- (a setlocal / setupvalue / upvaluejoin model ran: G7.tfiltfix, CART-2056)
    if G7.EXP['refl-nocap'] then G7.PORTFILE, G7.REFLFILE = {}, {} else G7.PORTFILE, G7.REFLFILE = nil, nil end
    -- (refl-scope, CART-1817: the region flag — set before a port saturates, it makes the port a region top; set after,
    -- the port stays an ordinary saturation, counted in G7.RGLATE)
    if G7.EXP['refl-scope'] then
        G7.RG, G7.RTOP, G7.RGLATE = {}, {}, 0
        function G7.rgflag(q) G7.RG[q] = true; if top[q] and not G7.RTOP[q] then G7.RGLATE = G7.RGLATE + 1 end end
        function G7.rgspread(p)
            for q in sit(succ[p]) do if not G7.RG[q] then G7.rgflag(q) end end
            if fowner[p] then readers(fowner[p], fname[p], function (q) if not G7.RG[q] then G7.rgflag(q) end end) end
        end
        function G7.rgthru(d, dst, dit_) -- (a read through a region base: reflected content where the base is no library)
            for _, o in dit_(d) do if not (G7.ISG[o] or G7.LIBSITES[o] or G7.PKGL[o]) then G7.rgflag(dst); return end end
        end
    else G7.RG, G7.RTOP = nil, nil end
    G7.CHUNKVA = {} -- (file -> its chunk's `...` port, CART-1822)
    G7.ENVMARKS, G7.ENVFORCE = 0, {} -- (5.2+ _ENV bindings / load-with-env marked, and the walks forced to mark: CART-2061)
    G7.STRPEND = {} -- (string-metatable reads / writes, decided once the receiver's contents are final, CART-1811)
    G7.RAWDST = {} -- (the result ports of RAW loads: no prototype, no __index handler, CART-2010)
    G7.PERRS = {} -- (every pcall's error port: a hook raises inside a protected builtin too, CART-2019)
    G7.HOOKFNS = {} -- (each debug.sethook's hook ports: what they raise, any function may raise — CART-2019)
    G7.GETINFOS = {} -- (debug.getinfo calls whose `func` may be any function: { fn, arg?, func, any? }, CART-2016)
    G7.FNMTPEND = {} -- (debug.setmetatable targets and their metatables: the function TYPE's metatable, CART-1957)
    G7.TYPEMTCALLS = {} -- (debug.setmetatable calls by name, for the dump's debug-typemeta gap: CART-1957)
    -- (number / boolean: the TYPE's metatable index, a holder object made only when a debug.setmetatable target may hold
    -- that type — CART-1957; G7.TYPEMTS lists { type, holder } for the dump)
    G7.TYPEMTPEND, G7.TYPEPROTO, G7.TYPEMTS, G7.SCALARLD = {}, {}, {}, {}
    G7.LOCALS, G7.DBGCTX = {}, {} -- (function -> its local ports; a debug.setlocal / getlocal call by name -> its frame)
    G7.ANYFRAME = {} -- ({ port, true: a setlocal value into every local | false: a getlocal result out of it }, CART-1956)
    G7.LIBSITES, G7.PKGL = {}, {}
    do -- (the analysed code's Lua version, from its profile: 5.2+ changes comparison semantics, CART-1802)
        local okp, prf = pcall(function () return require('cartograph.boundary').runtime_for_lang(store.data, 'lua') and require('cartograph.spec.profile').load(require('cartograph.boundary').runtime_for_lang(store.data, 'lua')) end)
        local lv = okp and prf and tonumber(prf.lua_version)
        G7.LUA52 = lv ~= nil and lv >= 5.2
        G7.LUAVER = lv and math.floor(lv * 10 + 0.5) or 51 -- (the dump's `ver`: 51 unless the profile says, CART-1810)
        G7.LUAVSTATED = lv ~= nil -- (CART-1926: a 5.4-only route is followed unless the profile states an older version)
        -- (the RUNTIME the profile states — `jit.version` / `_VERSION`, the dump's `runtime`, CART-1971; nil: unknown)
        G7.LUARUNTIME = okp and prf and type(prf.lua_runtime) == 'string' and prf.lua_runtime or nil
        -- (a behaviour of Lua `v` and later — 52, 53 … — holds unless the profile STATES an older version: an unstated one
        -- covers every version's behaviour, CART-2014)
        function G7.since(v) return not (G7.LUAVSTATED and G7.LUAVER < v) end
    end -- (the library tables, the clause libraries-never-escape; each package.loaded, CART-1797)
    do
        local P = require 'cartograph.spec.profile'
        local function prim(t) if type(t) ~= 'string' then return true end; return SCALAR[(t:gsub('%?$', ''))] or false end
        local function objectish(sg)
            if type(sg) ~= 'table' then return false end
            for _, pm in ipairs(sg.params or NOTHING) do if not prim(pm.type) then return true end end
            for _, r in ipairs(sg.returns or NOTHING) do if not prim(r.type) then return true end end
            return false
        end
        local cand = {}
        local base = P.base_for('lua')
        local pb = base and P.load(base)
        G7.NSSET = pb and pb.nsset or {} -- (the profile's library NAMESPACES — `io`, not `file`, a handle's methods: CART-1797)
        for k, sg in pairs(pb and pb.sigs or NOTHING) do
            local lib = k:match('^([%a_][%w_]*)#[%a_][%w_]*$')
            -- (the STRING library only where a member has a model: a method call `s:m()` reaches its native too, and a
            -- lost one would taint every gmatch loop, CART-1793)
            if (lib and (lib ~= 'string' or G7.NATMODEL[k])) or k:match('^[%a_][%w_]*$') then if objectish(sg) then cand[k] = true end end
        end
        local ps = require('cartograph.boundary').runtime_for_lang(store.data, 'lua') and require('cartograph.boundary').runtime_for_lang(store.data, 'lua') ~= base and P.load(require('cartograph.boundary').runtime_for_lang(store.data, 'lua'))
        for k, sg in pairs(ps and ps.sigs or NOTHING) do if k:match('^[%a_][%w_]*$') and objectish(sg) then cand[k] = true end end
        -- (and a builtin the solve MODELS that the profile has no signature for, where the interpreter the profile was
        -- introspected from HAS the member — LuaJIT's jit.attach, which the LuaLS annotations omit, CART-1972: with no
        -- native it was a call of nothing. table.unpack is modelled and absent from LuaJIT's table: no native)
        for k in pairs(G7.NATMODEL) do
            local lib, m = (type(k) == 'string' and k or ''):match('^([%a_][%w_]*)#([%a_][%w_]*)$')
            local ty = lib and pb and pb.types and pb.types[lib]
            if lib and G7.NSSET[lib] and not (pb.sigs and pb.sigs[k]) and type(ty) == 'table' and type(ty.members) == 'table'
                and ty.members[m] ~= nil then cand[k] = true end
        end
        for k in pairs(cand) do G7.NATKEYS[#G7.NATKEYS + 1] = k end
        table.sort(G7.NATKEYS)
        for _, k in ipairs(G7.NATKEYS) do
            local o = newobj('native:' .. k:gsub('#', '.'))
            G7.NATIVE[o], G7.NATOBJ[k], G7.NOESC[o] = k, o, true
        end
    end
    -- ★ A LIBRARY'S VALUE MEMBERS HAVE OBJECTS (CART-2043, flowpath FLOW-0183 hunt0183): jit.opt is a TABLE, io.stdout a
    -- userdata, package.path a string — and each read NOTHING, so `jit.opt.k = A; OBS = jit.opt.k` certified OBS empty and
    -- `getmetatable(io.stdout)` lost the FILE* handle's. From the profile: each member's KIND as the interpreter measured it
    -- (luadistill), and the namespace's class (iolib types io) for what a userdata IS. A string / number / boolean member
    -- is that type; a userdata the class's declared host type (io.stdout: file — the host's own handle, never tree code);
    -- a table an ordinary table site of its own. package's tables are G7.pkgloaded's: the host reads them
    function G7.libfields(ns, lo)
        local cf = G7.HFIELDS[G7.NSCLASS[ns] or ''] or NOTHING
        for f, k in sorted(G7.NSKINDS[ns] or NOTHING) do
            if k == 'string' or k == 'number' or k == 'boolean' then addobj(ofp(lo, f), typeobj(k))
            elseif k == 'userdata' then
                local one = onetype(cf[f])
                if one and not SCALAR[one] then addobj(ofp(lo, f), typeobj(one)) end
            elseif k == 'table' and ns ~= 'package' then addobj(ofp(lo, f), newobj('lib:' .. ns .. '.' .. f)) end
        end
    end
    function G7.natives_into() -- (the current environment's globals hold the natives; a library its own object)
        G7.ENV.LIBS = G7.ENV.LIBS or {}
        for _, k in ipairs(G7.NATKEYS) do
            local lib, m = k:match('^([%a_][%w_]*)#([%a_][%w_]*)$')
            if lib then
                -- (the STRING library's natives sit in a library object of their own beside G7.STRLIB: STRLIB is every
                -- string value's method table too, and natives in it reached every `s[k]` — 1,016 prim-base / host-store
                -- check failures on vimruntime. A call by name, `string.format(…)`, reads the global — so does an alias)
                local lo = G7.ENV.LIBS[lib]
                -- (a LIBRARY is an ordinary object: `table.foo = f` writes it. Never-escaping WITHOUT a clause broke the
                -- E-reading's cells, flowpath on CART-1791; it never escapes under the stated clause libraries-never-escape,
                -- G7.libsite, CART-1797)
                -- (only a library NAMESPACE is a global: `file#close`, `buf#put` are a host type's methods — an io handle's,
                -- string.buffer's — and no Lua program has a global `file` or `buf`, CART-1800)
                if not lo then lo = newobj('lib:' .. lib); G7.ENV.LIBS[lib] = lo; if G7.NSSET[lib] then addobj(G7.gport(lib), lo) end end
                addobj(ofp(lo, m), G7.NATOBJ[k])
            else addobj(G7.gport(k), G7.NATOBJ[k]) end
        end
        -- (EVERY library namespace is an object — `bit`'s functions take numbers only, so no native made one, and
        -- `bit.zz = a` stored into nothing: a certified wrong whole answer, flowpath's l22, CART-1811)
        for ns in pairs(G7.NSSET or NOTHING) do
            if ns:match('^[%a_][%w_]*$') and not G7.ENV.LIBS[ns] then
                local lo = newobj('lib:' .. ns); G7.ENV.LIBS[ns] = lo; addobj(G7.gport(ns), lo)
            end
        end
        for ns, lo in sorted(G7.ENV.LIBS) do G7.libfields(ns, lo) end
    end
    -- ★ package.loaded (CART-1797): it listed nothing, so `package.loaded._G.x = a` stored into nothing — a certified wrong
    -- whole answer. Per environment, `package.loaded` is a table whose `_G` is that environment's globals and whose
    -- library names hold the library objects (string: the string library). ★ THE LIBRARIES NEVER ESCAPE — the clause
    -- `libraries-never-escape`, as _G's: lib:package already reached saturated walker parameters, and its field
    -- `loaded` carried the escape to the string library, every string value's method table — runtime oracle with ctx,
    -- string RIGHT 92 -> 52, typed 124 -> 43; under the clause 0 (experiment libs-escape: the reading without it).
    -- The tree's MODULES are the experiment pkg-modules (a computed-key read over package.loaded merges and escapes
    -- every one); without it a load of an entry not listed here is a dump GAP (`package-loaded`), CART-1797
    function G7.pkgloaded()
        local e = G7.ENV
        e.LIBS = e.LIBS or {}
        local lp = e.LIBS.package
        if not lp then lp = newobj('lib:package'); e.LIBS.package = lp; addobj(G7.gport('package'), lp) end
        local pl = newobj('lib:package.loaded')
        e.PKGLOADED = pl
        addobj(ofp(lp, 'loaded'), pl)
        G7.PKGL[pl] = true
        addobj(ofp(pl, '_G'), e.GOBJ)
        for lib, lo in sorted(e.LIBS) do if lib ~= 'package' and G7.NSSET[lib] then addobj(ofp(pl, lib), lo); G7.libsite(lo) end end
        addobj(ofp(pl, 'package'), lp)
        if e.STRLIB then addobj(ofp(pl, 'string'), e.STRLIB) end
        G7.libsite(lp); G7.libsite(pl)
        -- (package's OTHER tables — the profile's packagelib fields typed `table`: preload — had no site, so
        -- `package.preload.k = A; package.preload.k` read nothing, untainted (flowpath's b15, CART-2030). Each is an
        -- ordinary table, NOT a library site: require reads it and calls the loaders stored there, so it is the
        -- host's — escaped after the solve, G7.PKGHOST)
        -- (and every member the interpreter measured as a table — package.loaders, which require calls loader by loader,
        -- CART-2043. Each STARTS with the host's own entries, unknown code: LuaJIT's 4 loaders, its 6 preloads (nvim: 27,
        -- vim.filetype among them; 5.4: none) — EXT under `[]`, where an empty table had read nothing)
        local tbl = {}
        for f, ty in pairs(G7.HFIELDS[G7.NSCLASS.package or ''] or NOTHING) do if ty == 'table' then tbl[f] = true end end
        for f, k in pairs(G7.NSKINDS.package or NOTHING) do if k == 'table' then tbl[f] = true end end
        -- (and a table member ANOTHER version has — package.searchers, `---@version >5.2` — where the analysed code may
        -- run on that version: unstated (every version's behaviour) or stated in range, CART-2034. flowpath refused
        -- `package.loaders or package.searchers` as host-member:package.searchers, its cell empty)
        for f, d in pairs(G7.NSDECL.package or NOTHING) do
            local v = type(d) == 'table' and d.kind == 'table' and tostring(d.version or '')
            local ok
            if not v then ok = false
            elseif v:match('^>') then
                local a, b = v:match('^>(%d)%.(%d)$'); ok = a == nil or G7.since(tonumber(a) * 10 + tonumber(b))
            elseif v:match('^<') then
                local a, b = v:match('^<(%d)%.(%d)$'); ok = a == nil or not (G7.LUAVSTATED and G7.LUAVER > tonumber(a) * 10 + tonumber(b))
            else ok = true end
            if ok then tbl[f] = true end
        end
        for f in sorted(tbl) do
            if f ~= 'loaded' then
                local o = newobj('lib:package.' .. f)
                addobj(ofp(lp, f), o)
                G7.eroot(ofp(o, '[]'), EXT, G7.XARR and { 'host-table' }) -- (its root for explain: the host filled it)
                G7.PKGHOST[#G7.PKGHOST + 1] = o
            end
        end
    end
    -- (`package.loaded["<module>"]` with a LITERAL name the tree holds: that one module's export table — or nil, not yet
    -- loaded — is a named entry; a COMPUTED lookup stays the package-loaded gap (the user's decision on CART-1813).
    -- config / txn / cache / store's "is it loaded?" checks, flowpath on CART-1813)
    -- (recorded in the walk, LISTED after it — G7.pkgnamed_apply: an edge into a field port during the walk was recorded as
    -- an instruction the dump could not place, a store-field-port gap. And a COMPUTED read or pairs over package.loaded
    -- does not pull these entries: it is a gap anyway, and pulling them merged the named modules into every reflective
    -- lookup — the repo's oracle exact RIGHT 37 -> 31, narrowed 48 -> 22)
    function G7.pkgmodule(nm)
        local f = G7.MODFILE and G7.MODFILE[nm]
        if not f then return end
        G7.PKGNAMED = G7.PKGNAMED or {}
        G7.PKGNAMED[nm] = f
    end
    function G7.pkgnamed_apply()
        for nm, f in sorted(G7.PKGNAMED or NOTHING) do
            for _, e in ipairs(G7.ENVL or NOTHING) do if e.PKGLOADED then edge(port('mod:' .. f), ofp(e.PKGLOADED, nm)) end end
        end
    end
    -- (is n the expression `package.loaded`, package the global?)
    function G7.ispkgloaded(n, lookup, txt)
        if not (n and n:type() == 'dot_index_expression') then return false end
        local t, f = n:field('table')[1], n:field('field')[1]
        if not (t and f and t:type() == 'identifier') then return false end
        if txt(t) ~= 'package' or txt(f) ~= 'loaded' then return false end
        local _, g = lookup('package')
        return g and true or false
    end
    function G7.libsite(o) -- (a library table: it never escapes, the clause libraries-never-escape)
        if G7.EXP['libs-escape'] then return end
        G7.NOESC[o], G7.LIBSITES[o] = true, true
    end
    function G7.mkenv(name)
        local e = G7.ENVS[name]
        if e then return e end
        e = { name = name, GOBJ = newobj(name == 'default' and '_G' or ('_G@' .. name)), GPORT = new(), GREAD = {} }
        addobj(e.GPORT, e.GOBJ)
        G7.ISG[e.GOBJ], G7.ISGP[e.GPORT] = true, true
        G7.ENVS[name] = e
        G7.ENVL[#G7.ENVL + 1] = e
        if name ~= 'default' then e.FENVP = new(); addobj(e.FENVP, e.GOBJ); G7.MULTI = true end
        local saved = G7.ENV
        G7.useenv(e)
        addobj(G7.gport('_G'), e.GOBJ)
        G7.natives_into()
        G7.pkgloaded()
        if G7.MODFILE and G7.pkgmodules and G7.EXP['pkg-modules'] then G7.pkgmodules(e) end
        if saved then G7.useenv(saved) end
        return e
    end
    G7.useenv(G7.mkenv('default'))
    G7.GR, G7.KIDS, G7.FENV, G7.GCPEND = {}, {}, {}, {}
    G7.EP, G7.GETFENVS = {}, {} -- (envk: function id -> its environment port; getfenv(f) sites for the dump, CART-1775)
    G7.SSTAT = nil
    -- (opts.litkeys, CART-1729: a constant local's port -> its string, a key through it is that name; the names each
    -- file assigns; value-keyed instances)
    G7.LITKEYS, G7.CONSTK, G7.REASGF, G7.VINST, G7.VINSTN = opts.litkeys or nil, {}, {}, {}, 0
    G7.GALIAS = {} -- (a local's port -> the GLOBAL name it was declared from, `local h = hooksecurefunc`: CART-1991)
    G7.MAPNAMEF, G7.MAPSITE = {}, {} -- (experiment `strict-records`: file -> map names; object -> a map site)
    -- (GE's metatable slot, CART-1837 — off under experiment no-ge-meta: the setmetatable target ports, and whether one holds
    -- anything but the globals table)
    G7.MTT = not G7.EXP['no-ge-meta'] and {} or nil
    G7.DBGMT = {} -- (the debug.setmetatable target ports: a function there may take the metatable, CART-1838)
    function G7.gemeta(p, o)
        if not (G7.MTT and G7.MTT[p] and G7.ISG[o]) then return false end
        for x in each(p) do if not G7.ISG[x] then return true end end
        return false
    end
    G7.MSELF = opts.selfseed and {} or nil -- (each `function T:m`'s self port and T's port: the self seed, CART-1715)
    -- (the modules the environment profile declares: every dotted prefix of a signature's path)
    function G7.profmod(name)
        if not G7.PMODS then
            G7.PMODS = {}
            for k in pairs(PSIGS) do
                local path = k:match('^(.-)#') or k:match('^(.*)%.[^.]*$') or k
                local acc
                for part in path:gmatch('[^.]+') do acc = acc and (acc .. '.' .. part) or part; G7.PMODS[acc] = true end
            end
        end
        return G7.PMODS[name]
    end
    -- ★ THE STRING LIBRARY IS A TABLE (CART-1715; the Lean model's P.strLib): the global `string` holds it, a store
    -- `string.pick = f` lands on it, and a string value's member is read from it too — `("x"):pick()` calls f. The name
    -- join had resolved such a call by spelling; without it the library's own fields are the evidence. Made by the LUA
    -- walk, on its first file: an object minted for every solve renumbers a TypeScript tree's objects, and its schedule
    G7.FENVP = new()
    addobj(G7.FENVP, G7.GOBJ)
    G7.ENV.FENVP = G7.FENVP
    -- (CART-1838 — off under experiment no-getfenv0: getfenv(0) is the thread's environment, an environment's G0P — _G and what a
    -- setfenv at level 0 sets. Made at the first getfenv(0), so a tree without one numbers its ports as before)
    G7.G0SITES = {}
    function G7.g0p()
        local e = G7.ENV
        if not e.G0P then
            e.G0P = new(); addobj(e.G0P, e.GOBJ)
            for _, env in ipairs(e.G0SET or NOTHING) do edge(env, e.G0P) end
        end
        return e.G0P
    end
    function G7.g0set(env, e)
        e = e or G7.ENV
        e.G0SET = e.G0SET or {}
        e.G0SET[#e.G0SET + 1] = env
        if e.G0P then edge(env, e.G0P) end
    end
    -- (envk: function id -> the port of what its ENVK slot holds — _G from its creation; recording off: in the dump the
    -- port is `load e self ENVK`, never a `new`)
    function G7.envport(id)
        local p = G7.EP[id]
        if not p then
            p = port('env:' .. id)
            G7.EP[id] = p
            if G7.REC then G7.M = G7.M + 1 end
            addobj(p, G7.GOBJ)
            if G7.REC then G7.M = G7.M - 1 end
        end
        return p
    end
    function G7.fenv(id, env, seen)
        seen = seen or {}
        if seen[id] then return end
        seen[id] = true
        -- (envk: the environment joins the function's slot, and each function created in it — reads and writes follow)
        if G7.ENVK then edge(env, G7.envport(id))
        else for name, dst in pairs(G7.GR[id] or NOTHING) do edge(field(env, name), dst) end end
        for _, k in ipairs(G7.KIDS[id] or NOTHING) do G7.fenv(k, env, seen) end
    end
    function G7.gread(name)
        local p = G7.GREAD[name]
        if not p then p = field(G7.GPORT, name, true); G7.GREAD[name] = p end
        return p
    end
    G7.EXTCALL = new()
    do
        local xa = new()
        G7.XA = xa
        G7.eroot(xa, EXT, { 'callback' })
        G7.XRES = new()
        callc(G7.EXTCALL, { xa, xa, xa, xa, spread = 4 }, G7.XRES)
        -- (CART-1861: what a no-write contract's code is handed — the FUNCTIONS among it, which it may call with unknown
        -- arguments as EXTCALL's call does; nothing reaching it escapes. Made at the first such hand-out. Past CAP it
        -- escapes what it held, as any port: the contract lapses there, soundly)
        function G7.cbsink()
            if not G7.CBCALL then G7.CBCALL = new(); callc(G7.CBCALL, { xa, xa, xa, xa, spread = 4 }, G7.XRES) end
            return G7.CBCALL
        end
        function G7.isfn(o) return fnports[o] ~= nil end
        -- (what debug.traceback hands back unchanged: any value but a string or a number, CART-2005 — and never a THREAD:
        -- one is the `co` of the two-argument form, which Lua never returns)
        function G7.tbpass(o)
            local t = TNAME[o]
            if t == 'string' or t == 'number' or t == 'integer' or t == 'thread' then return false end
            return not tostring(obinfo[o] or ''):match('^thread:')
        end
    end
    -- ── the graph's facts ───────────────────────────────────────────────────────────────────────────
    local fn_at = {}
    for _, n in ipairs(store.data.nodes) do
        if (n.kind == 'function' or n.kind == 'method') and n.range then
            local m = fn_at[n.file]
            if not m then m = {}; fn_at[n.file] = m end
            m[atr.sl(n.range) .. ':' .. atr.sc(n.range)] = n.id
        end
    end
    -- (keyed by position AND callee name: a chained call starts where its inner call does — `load().run()` and
    -- `load()`, `parser:parse()[1]:root()` and `parser:parse()` — and by position alone the inner record overwrote
    -- the outer, so the outer, ambiguous call was never probed)
    -- (by NUMBERS - call_at[file][line * 2^32 + col] the call starting there, false where several do; then
    -- G7.CATM[file][pos][callee name] - the last of that name, as the string key's overwrite kept)
    local call_at = {}
    G7.CATM = {}
    for _, c in ipairs(store.data.calls or NOTHING) do
        local at = c.at
        if at then
            local file = callrec.file(c)
            local pos = atr.sl(at) * 4294967296 + atr.sc(at)
            local m = call_at[file]
            if not m then m = {}; call_at[file] = m end
            local e = m[pos]
            if e == nil then m[pos] = c
            elseif e ~= c then
                local mm = G7.CATM[file]
                if not mm then mm = {}; G7.CATM[file] = mm end
                local byname = mm[pos]
                if not byname then byname = {}; mm[pos] = byname; byname[tostring(callrec.callee(e))] = e end
                byname[tostring(callrec.callee(c))] = c
                m[pos] = false
            end
        end
    end
    local req_at = {}
    for _, e in ipairs(store.data.edges or NOTHING) do
        if e.kind == 'import' and e.at then
            -- (a range is a table only until ingest FOLDS it into an index — after any ingest every one is a number:
            -- a table-only guard here left this map empty, and no `require` ever reached its module)
            local a = type(e.at) == 'table' and (e.at[1] or e.at) or e.at
            if type(a) == 'number' or (type(a) == 'table' and a.start) then
                req_at[e.from .. ':' .. atr.sl(a) .. ':' .. atr.sc(a)] = e.to
            end
        end
    end
    local probes = {}
    local modports = {}
    -- (a module NAME -> its file by Lua's path convention, lua/a/b.lua or lua/a/b/init.lua: the fallback for a require
    -- the graph has no import edge for — `pcall(require, 'cartograph.algebra.core')` passes require as a VALUE, and
    -- that one call is where cartograph.algebra's whole API comes from. Filled before the walk)
    local modfile = {}
    -- ── one file: a scoped walk emitting the constraints ─────────────────────────────────────────────────
    -- ★ PER-SITE INSTANCES (CART-1643): a small CLOSED function — every name it reads its own or a global, no function
    -- inside it — is instantiable: walked again from its own text with ports of its own. A generic for binds its
    -- iterator to an instance per loop, so one loop's values no longer pour into every other's: tsutil.inext's node
    -- parameter took a node from every loop in the tree and saturated, and every inext loop variable was partial
    local CLONE = {}
    G7.CLONE_MAX = 600 -- fn object -> { file, id, src, l, c }: the function's own position
    -- (CART-1687: a loop site minted INSIDE an instance walk takes no instance of its own — the shared function answers
    -- there, which instances only refine. Postal's IterateModules loop instantiated itself 230k times on WoW w3)
    G7.NOCLONE = {}
    local INST, INSTN = 0, 0 -- (INSTN: instances walked — stats.instances)
    -- ★ SELECTIVE CONTEXT SENSITIVITY (CART-1653; client-driven refinement, Guyer & Lin SAS'03, Zipper OOPSLA'18): the
    -- functions a first solve found with a SATURATED parameter upstream of an unknown answer (opts.ctxfns) get an
    -- instance per resolved call site — re-walked from their own node inside a snapshot of the scopes they were defined
    -- in (so a closure keeps its upvalues), keyed to the file's real positions so each instance probes the calls in it.
    -- A call's answer is then the union over its instances: each instance's receiver stays under the cap where the
    -- merged one did not
    local mcalls = {} -- every `x:m(…)` the Lua walker saw: { receiver port, method, result ports }
    -- ★ THE ACCESS ROSTER (opts.accesses, CART-1175): every field access the Lua walker sees — a read, a write, a method
    -- call, a constructor key, a computed key — with its source range and its base port, resolved after the solve to
    -- the ALLOCATION SITES that reach it. A representation change (renamefield's family mode) rewrites exactly the
    -- accesses one family of tables reaches
    local ACC = opts.accesses and {} or nil
    G7.ARRAYFN = { ['table.concat'] = true, ['table.sort'] = true, ['table.remove'] = true, ['table.unpack'] = true,
        unpack = true, ['vim.list_extend'] = true, ['vim.tbl_islist'] = true, ['vim.islist'] = true }
    local CTXFNS = opts.ctxfns
    -- (ARGUMENT PROBES, opts.argprobes — CART-1670: the ports of every resolved-or-not call's arguments, by call record
    -- (a method's receiver is position 1, as in argv); R.arg_objs(c, i) answers which allocation sites reach one. The
    -- writers census asks it: an opaque local handed to a param-mutating callee may hold a module table)
    local ARGP = opts.argprobes and {} or nil
    local ROOTS = ARGP and {} or nil -- (each walked file's TOP scope: name -> port, filled as the walk declares)
    -- (parameter paths: PTAG / PUSES / puse, declared before field() — opts.pathsum, CART-1673)
    local CTX, ctx_direct = {}, {}
    -- (CART-1715: the selecting solve records each call's CALLEE PORT — G7.CALLP — and exports the calls whose callee
    -- was ONE function, untainted: R.ctxcallee, call record -> fn id. The second solve instances by that map, never by
    -- the name join's c.to: a wrong claim bound the wrong function and skipped the callee's flow)
    G7.CALLP = (opts.ctxsel or opts.allcallees) and {} or nil
    G7.CTXC = opts.ctxcallee
    -- ★ A HOST SUMMARY APPLIED AT A CALL AS EDGES (CART-1786): the summary's sources over THIS call's argument ports —
    -- a parameter path is field loads, an allocation a fresh object of this application, a call through a parameter a
    -- callc (a method call on the argument also its type's method: mflow), a store a storec. No re-walk: the body was
    -- solved once, alone, with placeholders
    G7.SUMTAINT = {}
    function G7.applysum(sm, aps, resl, cerr)
        local calls, objs, filled = {}, {}, {}
        local function steps(path)
            local out, i = {}, 1
            while i <= #path do
                if path:sub(i, i + 1) == '[]' then out[#out + 1] = '[]'; i = i + 2
                elseif path:sub(i, i + 2) == '{k}' then out[#out + 1] = '{k}'; i = i + 3
                elseif path:sub(i, i) == '#' then out[#out + 1] = '#'; i = i + 1
                elseif path:sub(i, i) == '.' then
                    local nm = path:match('^[^%.%[{#]+', i + 1) or ''
                    out[#out + 1] = nm; i = i + 1 + #nm
                else break end
            end
            return out
        end
        local function walkp(p, path) for _, f in ipairs(steps(path)) do p = field(p, f) end; return p end
        local function argp(j)
            if j == '...' then local v = new(); for i = (sm.nparams or 0) + 1, #aps do edge(aps[i], v) end; return v end
            return aps[j]
        end
        local src
        local function srcport(l)
            local p = new()
            for _, x in ipairs(l or NOTHING) do local q = src(x); if q then edge(q, p) end end
            return p
        end
        src = function (x)
            local k = x[1]
            if k == 'param' then local a = argp(x[2]); return a and walkp(a, x[3]) end
            if k == 'call' then local c = calls[x[2]]; local r = c and c[x[3]]; return r and walkp(r, x[4]) end
            if k == 'type' then local p = new(); addobj(p, typeobj(x[2])); return p end
            if k == 'shared' then -- (one object for every call of every summary: `local REG = {}` above the function)
                G7.SHAREDOBJ = G7.SHAREDOBJ or {}
                local o = G7.SHAREDOBJ[x[2]]
                if not o then o = newobj('sum:' .. x[2]); G7.SHAREDOBJ[x[2]] = o end
                local p = new(); addobj(p, o)
                return p
            end
            if k == 'new' or k == 'ref' then
                local o = objs[x[2]]
                if not o then o = newobj('sum:' .. x[2]); objs[x[2]] = o end
                local p = new(); addobj(p, o)
                if k == 'new' and not filled[x[2]] then
                    filled[x[2]] = true
                    for f, l in pairs(x.fields or NOTHING) do if f ~= 'mt' then storec(p, f, srcport(l)) end end
                end
                return p
            end
            -- (UNKNOWN — a closure it returns, a path past the summary's depth, a value from outside its file: TAINTED
            -- in the taint phase, not ext — ext reaches the unknown-code channel, which calls every function it is
            -- handed: 463 repo rows lost their answer, JavaScript ones among them)
            local p = new()
            G7.SUMTAINT[#G7.SUMTAINT + 1] = p
            return p
        end
        for n in ipairs(sm.calls or NOTHING) do calls[n] = { new(), new(), new() } end
        for n, c in ipairs(sm.calls or NOTHING) do
            local args = {}
            for i, l in ipairs(c.args or NOTHING) do args[i] = srcport(l) end
            local cs = c.callee
            if c.method and cs[1] == 'param' then
                local st = steps(cs[3])
                local m = table.remove(st)
                local rp = argp(cs[2])
                if rp and m then
                    for _, f in ipairs(st) do rp = field(rp, f) end
                    for k, r in ipairs(calls[n]) do mflow(rp, m, r, k) end
                end
            end
            local cp = src(cs)
            if cp then callc(cp, args, calls[n], nil, cerr) end
        end
        for _, st in ipairs(sm.stores or NOTHING) do
            local at = st.at
            local base = at[1] == 'param' and argp(at[2]) or (at[1] == 'call' and calls[at[2]] and calls[at[2]][at[3]])
            local ss = steps(at[1] == 'param' and at[3] or at[4] or '')
            local last = table.remove(ss)
            if base and last then
                for _, f in ipairs(ss) do base = field(base, f) end
                storec(base, last, srcport(st.sources))
            end
        end
        for k, l in pairs(sm.results or NOTHING) do if resl[k] then edge(srcport(l), resl[k]) end end
    end
    -- ★ A FILE CHUNK'S `...` (CART-1822): what its host passes — one port per file. A file in a package whose ecosystem
    -- DECLARES its loader (`chunk_args`, spec/ecosystem: WoW's addon name and private table) holds those values, each
    -- position its own port, created in the dump's init (G7.CHUNKINIT): one private table per package, shared by its
    -- files; the name a string whose text is the package's (G7.LITV, what CART-1820's key search reads). Any other
    -- file's `...` is unknown host values: tainted in the taint phase (G7.CHUNKVA), as a lost caller's arguments
    G7.CHUNKINIT, G7.PKGTBL, G7.CHUNKPOS, G7.LOADERP, G7.LOADNAME = {}, {}, {}, {}, {} -- (LOADNAME: local port -> the loader's name; G7.LOADK is a dynamic load's key port)
    G7.LOADERA, G7.ECOF = {}, {}
    -- ★ A LuaLS DECLARATION IS THE HOST'S FUNCTION, NOT A CLOSURE (CART-2044, flowpath FLOW-0183 h41): in a `---@meta`
    -- file an EMPTY-bodied function only declares what the host implements (spec/lua.lua's `declaration`, CART-1615) —
    -- `function hostmake() end` beside `---@return HostThing`. Walked as code it was an empty closure stored in _G, its
    -- call returned NOTHING, and `local T = hostmake(); T.k = A; OBS = T.k` certified OBS empty where the host's table
    -- holds A. Its value is UNKNOWN CODE instead — EXT, as a load's result is: a call returns EXT and hands its arguments
    -- out. (vim/_meta/*.lua opens with `error(...)`, so the walk never reached those: only a stub without it was hit.)
    function G7.declfn(n, src)
        local okL, L = pcall(require, 'cartograph.spec.lua')
        if not (okL and L.declaration and L.declaration(n, src)) then return nil end
        local p = new(); addobj(p, EXT)
        return p
    end
    function G7.ecoof(file) -- (the ecosystem spec of this file's package and the package, or false; memoized)
        local m = G7.ECOF[file]
        if m == nil then
            local seg, eco
            local okL, L = pcall(require, 'cartograph.spec.lua')
            if okL and L.package_of then seg, eco = L.package_of(file, store.data.root, require('cartograph.source').transport(store.data)) end
            local E = eco and require('cartograph.spec.ecosystem').load(eco)
            m = E and { E, seg } or false
            G7.ECOF[file] = m
        end
        if m then return m[1], m[2] end
    end
    function G7.loaderargs(file) -- (the declared loader's arguments for this file and its package, or nil; memoized)
        local m = G7.LOADERA[file]
        if m == nil then
            local E, seg = G7.ecoof(file)
            m = E and E.chunk_args and { E.chunk_args, seg } or false
            G7.LOADERA[file] = m
        end
        if m then return m[1], m[2] end
    end
    -- ★ A HANDLER THE HOST CALLS (CART-1955): a method its file's ecosystem declares in `handlers` (WoW's
    -- frame:SetScript / frame:HookScript) hands a function to the host, which calls it at events — the receiver first,
    -- then values the host makes. The declared form by method name, or nil
    G7.HANDLERF, G7.HANDLERVA, G7.HANDLERCALLS = {}, {}, 0
    -- (and a HOOKED function the host calls — CART-1990: the file's ecosystem `hooks` form for this arity, when it declares
    -- host_calls; WoW's hooksecurefunc targets are Blizzard functions and frame methods the client calls)
    G7.HOOKF, G7.HOOKCALLS = {}, 0
    function G7.hookform(file, call, arity)
        local m = G7.HOOKF[file]
        if m == nil then
            local E = G7.ecoof(file)
            m = false
            for _, h in ipairs(E and E.hooks or NOTHING) do m = m or {}; m[h.call .. '/' .. tostring(h.arity)] = h end
            G7.HOOKF[file] = m
        end
        return m and m[call .. '/' .. tostring(arity)] or nil
    end
    function G7.handlerform(file, method)
        local m = G7.HANDLERF[file]
        if m == nil then
            local E = G7.ecoof(file)
            m = false
            for _, h in ipairs(E and E.handlers or NOTHING) do m = m or {}; m[h.method] = h end
            G7.HANDLERF[file] = m
        end
        return m and m[method] or nil
    end
    -- (a method the file's ecosystem declares a handler READ — WoW's frame:GetScript — or nil, CART-1962)
    G7.HREADF = {}
    function G7.handlerread(file, method)
        local m = G7.HREADF[file]
        if m == nil then
            local E = G7.ecoof(file)
            m = false
            for _, h in ipairs(E and E.handler_reads or NOTHING) do m = m or {}; m[h.method] = h end
            G7.HREADF[file] = m
        end
        return m and m[method] or nil
    end
    -- ★ THE SCRIPT SLOTS (CART-1962): what a registrar puts in a frame's script slot, a handler read takes back out — one
    -- host-side table, a library site that never escapes, keyed by the SCRIPT NAME (a name that is not a literal is the
    -- dynamic key `[]`). Not keyed by the receiver: most frames reach the walk holding nothing (CreateFrame's result,
    -- CART-1695), so a read keyed by them would read nothing — this one reads every handler registered under the name on
    -- any frame, which covers every receiver the call may be. A fresh port per site, `new p lib:frame-scripts`
    function G7.scriptslots()
        if not G7.SCRIPTO then G7.SCRIPTO = newobj('lib:frame-scripts'); G7.libsite(G7.SCRIPTO) end
        local sp = new()
        addobj(sp, G7.SCRIPTO)
        G7.ins({ 'new', sp, G7.SCRIPTO })
        return sp
    end
    function G7.chunkva(file)
        local va = port('va:chunk:' .. file)
        if G7.CHUNKVA[file] == va then return va, nil end
        if G7.CHUNKPOS[file] then return va, G7.CHUNKPOS[file] end
        local args, seg = G7.loaderargs(file)
        if not args then G7.CHUNKVA[file] = va; return va, nil end
        local pos = {}
        G7.mu(function ()
            for k, a in ipairs(args) do
                local pk, o = port('va:chunk:' .. file .. '#' .. k), nil
                if a == 'package-name' then o = STR; G7.LITV[pk] = seg; G7.LOADERP[pk] = seg
                elseif a == 'package-table' then
                    o = G7.PKGTBL[seg]
                    if not o then o = newobj('tbl:package:' .. seg); G7.PKGTBL[seg] = o end
                end
                if o then
                    addobj(pk, o); edge(pk, va)
                    G7.CHUNKINIT[#G7.CHUNKINIT + 1] = { pk, o, va }
                end
                pos[k] = pk
            end
        end)
        G7.CHUNKPOS[file] = pos
        return va, pos
    end
    local function walk_file(file, src, clone)
        local isctx = clone and clone.ctx
        local wf0 = G7.WALKFILE
        G7.WALKFILE = file
        -- (one parse per text per process, shared with the extractor and the lint rules — a snippet instance's text is
        -- its own entry. Keyed by the PARSE VIEW, as every parse site is: the raw text of a file that mentions `global`
        -- is a different key, so it missed the extractor's tree, parsed again, and the grammar misread that copy.)
        local tree = require('cartograph.parsecache').root(require('cartograph.parseview').view(src, 'lua'), 'lua')
        if not tree then return end
        -- (the names this file ASSIGNS anywhere, `k = …` outside a declaration: a local of that name may change, so it
        -- is no constant key below. By name over the whole file — any binding — which only refuses more. Once per file:
        -- an instance walks its file again)
        -- (the names this file ASSIGNS, any scope: computed once per file, on first demand — under litkeys at once; else
        -- only when an alias of a builtin is called, CART-1991)
        local function reasg()
            if G7.REASGF[file] then return G7.REASGF[file] end
            local ra = {}
            G7.REASGF[file] = ra
            local function scan(n)
                for _, x in tsutil.inamed, n, -1 do
                    if x:type() == 'assignment_statement' and n:type() ~= 'variable_declaration' then
                        for _, v in tsutil.inamed, x:named_child(0), -1 do
                            if v:type() == 'identifier' then local _, _, b, _, _, e = v:range(true); ra[src:sub(b + 1, e)] = true end
                        end
                    end
                    if x:named_child_count() > 0 then scan(x) end
                end
            end
            scan(tree)
            return ra
        end
        if G7.LITKEYS then reasg() end
        G7.REASG = G7.REASGF[file] or NOTHING
        -- ★ _ENV AT A STATED 5.2+ (CART-2061 / CART-2060, flowpath FLOW-0106 D60 / D61): a file that BINDS `_ENV` (a local,
        -- a parameter, a loop variable, a local function) or ASSIGNS it may run its global accesses through another
        -- table than the globals one. The walk does not model that: every function of such a file — and of a literal
        -- `load` chunk handed an env — carries the gap `lua52-env-bound`, and the dump withholds fixed-env. A READ of
        -- `_ENV` with no binding in scope is the environment itself (expr below), not `_G._ENV`. By the parse tree: a
        -- comment or a string naming _ENV is no binding
        local envbound = false
        if G7.LUAVSTATED and G7.LUAVER >= 52 then
            if G7.ENVFORCE[file] then envbound = true
            elseif src:find('_ENV', 1, true) then -- (a cost gate only: the decision is the tree's)
                local function isenv(x) local _, _, b, _, _, e = x:range(true); return src:sub(b + 1, e) == '_ENV' end
                local function scan(nd)
                    for _, x in tsutil.inamed, nd, -1 do
                        if envbound then return end
                        if x:type() == 'identifier' and isenv(x) then
                            local p = x:parent()
                            local pt = p and p:type()
                            if pt == 'variable_list' or pt == 'parameters' or pt == 'attribute'
                                or ((pt == 'for_numeric_clause' or pt == 'function_declaration') and p:field('name')[1] == x) then
                                envbound = true; return
                            end
                        end
                        if x:named_child_count() > 0 then scan(x) end
                    end
                end
                scan(tree)
            end
            if envbound then G7.ENVMARKS = G7.ENVMARKS + 1 end
        end
        -- (experiment `strict-records`: the names this file indexes by a COMPUTED key in a store — `b.by_id[id] = …` gives
        -- by_id — the last name of the store's base; a constructor bound to one is a MAP site)
        if G7.EXP['strict-records'] and not G7.MAPNAMEF[file] then
            local mn = {}
            G7.MAPNAMEF[file] = mn
            local function lastname(b)
                local t = b:type()
                if t == 'identifier' then local _, _, s0, _, _, e0 = b:range(true); return src:sub(s0 + 1, e0) end
                if t == 'dot_index_expression' then local f = b:field('field')[1]; if f then local _, _, s0, _, _, e0 = f:range(true); return src:sub(s0 + 1, e0) end end
                return nil
            end
            local function scan(n)
                for _, x in tsutil.inamed, n, -1 do
                    if x:type() == 'assignment_statement' then
                        for _, v in tsutil.inamed, x:named_child(0), -1 do
                            if v:type() == 'bracket_index_expression' then
                                local k, b = v:field('field')[1], v:field('table')[1]
                                local kt = k and k:type()
                                if kt and kt ~= 'string' and kt ~= 'number' and b then local nm = lastname(b); if nm then mn[nm] = true end end
                            end
                        end
                    end
                    if x:named_child_count() > 0 then scan(x) end
                end
            end
            scan(tree)
        end
        G7.MAPNAME = G7.MAPNAMEF and G7.MAPNAMEF[file] or NOTHING
        if G7.TR or G7.PFN then G7.CURFN = 'chunk:' .. file end
        if G7.PROG == nil then G7.PROG = require('cartograph.programs').of(store) or false end
        if G7.PROG then G7.useenv(G7.mkenv(G7.PROG.env[file] or 'default')) end
        if not G7.STRLIB then
            G7.STRLIB = newobj('stringlib'); G7.ENV.STRLIB = G7.STRLIB; addobj(G7.gport('string'), G7.STRLIB)
            if G7.ENV.PKGLOADED then addobj(ofp(G7.ENV.PKGLOADED, 'string'), G7.STRLIB) end
            G7.libsite(G7.STRLIB)
        end
        local fnmap = fn_at[file] or {}
        local function txt(n) local _, _, s, _, _, e = n:range(true); return src:sub(s + 1, e) end
        -- ★ A STRING LITERAL'S VALUE (CART-2026): its `content` child is SOURCE TEXT — `t['\102']` is t.f, but was read as a
        -- field named `\102`: a load answering nothing, whole and wrong. Without a backslash the text is the value (every key
        -- so far, unchanged), as in a long string `[[…]]`, which has no escapes. A short string's escapes are DECODED, one
        -- pass, no code run: `\ddd`, `\n` `\t` … `\\` `\"` `\'`, a backslash-newline. One whose meaning is the VERSION's —
        -- `\x` `\z` `\u` (5.1 reads `\x66` as "x66") — or that 5.2+ refuses (`\q`, `\256`) is no value: nil, the caller's
        -- computed key. So is a value spelling one of the solve's own fields: the metatable slot `\1mt`, hidden `\1…`
        -- slots, `[]`, `#`, `{k}`
        -- (the decoder is the Lua spec's, shared with the extractor's argument reader since CART-2027)
        local function strval(x)
            G7.LUASTR = G7.LUASTR or require('cartograph.spec.lua').string_value
            local v = G7.LUASTR(x, src)
            if v and (v:byte(1) == 1 or v == '[]' or v == '#' or v == '{k}') then return nil end
            return v
        end
        -- (an instance's positions are the SNIPPET's: keyed under a file of its own, they match no call record — a
        -- CONTEXT instance walks the original node, at the file's own positions)
        local kfile = (clone and not isctx) and ('clone:' .. file) or file
        local function key_of(n) local l, c = n:start(); return kfile .. ':' .. l .. ':' .. c end
        -- (CART-1868: a HANDLER the walk runs — an operator's, a store's __newindex, a generic for's iterator — is a call
        -- with no call node of its own: it is keyed at its OPERATOR TOKEN (`+`, the field after `.`, `[`, `in`), a position
        -- no call's key — the call's START — can share. It had no site (self 3,881 hand-outs to unknown code, the report's
        -- `-`), or inside a call's arguments THAT call's — `f(a + b)` cited f, and a contract on f governed a's handler.
        -- Returns the site it replaces)
        local function at(nd) local s0 = G7.WSITE; if nd then G7.WSITE = key_of(nd) end; return s0 end
        -- (an access, at the FILE's positions: a snippet instance's positions are its own, so it records none)
        local function acc(kind, node, f, base, obj, range, key)
            if not ACC or (clone and (not isctx or clone.noacc)) or not node or G7.HOSTWALK then return end
            local sr, sc, er, ec = node:range()
            if range then sr, sc, er, ec = range[1], range[2], range[3], range[4] end
            -- (`loaded`: in code loaded from a string LITERAL — a real access, inside a string no rewrite can edit, CART-1796)
            ACC[#ACC + 1] = { file = file, sr = sr, sc = sc, er = er, ec = ec, f = f, kind = kind, base = base, obj = obj, key = key, loaded = G7.LOADWALK or nil }
        end
        local scopes = { {} }
        if ROOTS and not clone then ROOTS[#ROOTS + 1] = { file = file, scope = scopes[1] } end
        -- (a function is CLOSED when every name it reads is its own or a global: fnbase holds each open function's
        -- first scope, fnmeta whether it read past it or holds a function of its own)
        local fnbase, fnmeta = {}, {}
        local function lookup(name)
            for i = #scopes, 1, -1 do
                local p = scopes[i][name]
                if p then
                    -- (and WHICH outer locals it captures: its upvalues, what debug.setupvalue writes, CART-1803)
                    for k = #fnbase, 1, -1 do
                        if i < fnbase[k] then
                            local m = fnmeta[k]
                            m.upv = true
                            local u = m.ups; if not u then u = {}; m.ups = u end
                            u[p] = true
                        else break end
                    end
                    return p
                end
            end
            -- (a reference to the GLOBAL setfenv — a call, an alias `local sf = setfenv`: environments may not be fixed,
            -- CART-1775 — by the walk's own scope resolution, a model's code not counted)
            if name == 'setfenv' and not G7.HOSTWALK then G7.ANYSETFENV = true end
            return G7.gport(name), true
        end
        local fnstack = {} -- (the functions being walked, innermost last)
        local function declare(name, p)
            local q = p or new()
            scopes[#scopes][name] = q
            -- (the function's LOCALS, parameters among them: what debug.setlocal / getlocal reach, CART-1804)
            local fk = fnstack[#fnstack] and fnstack[#fnstack].id or ('chunk:' .. file)
            local l = G7.LOCALS[fk]; if not l then l = {}; G7.LOCALS[fk] = l end
            l[#l + 1] = q
            if G7.ANYFRAME[1] then -- (an any-frame setlocal / getlocal seen before this local existed, CART-1956)
                G7.mu(function () for _, e in ipairs(G7.ANYFRAME) do if e[2] then edge(e[1], q) else edge(q, e[1]) end end end)
            end
            return q
        end
        -- ★ AN UNCONDITIONAL RAISE ENDS ITS BLOCK (CART-1745): a statement calling the GLOBAL `error` never returns, so
        -- the rest of its block never runs — and is not walked. vimruntime's LuaLS stubs (lua/vim/_meta/*.lua) open with
        -- `error('Cannot require a meta file')`; walked as code, options.gen.lua's 1,404 option aliases through the
        -- accessor proxies were the solve's top merge (half of the CAP-256 solve). Reachability, not a stub marker
        -- (experiment `strict-records`: a table constructor bound to a map name is a MAP site)
        function G7.markmap(v, valnode, vp)
            if not (G7.EXP['strict-records'] and valnode and vp and valnode:type() == 'table_constructor') then return end
            local nm
            if v:type() == 'identifier' then nm = txt(v)
            elseif v:type() == 'dot_index_expression' then local f = v:field('field')[1]; nm = f and txt(f) end
            if nm and G7.MAPNAME[nm] then for x in each(vp) do G7.MAPSITE[x] = true end end
        end
        local function raises(x)
            if x:type() ~= 'function_call' then return false end
            local f = x:field('name')[1]
            if not (f and f:type() == 'identifier') then return false end
            local nm = txt(f)
            -- (the innermost local of that name: none and the name is `error` — the global; or a local declared from
            -- the global `error` and never assigned in the file — an alias, CART-1993)
            for i = #scopes, 1, -1 do
                local p = scopes[i][nm]
                if p then return G7.GALIAS[p] == 'error' and not reasg()[nm] end
            end
            return nm == 'error'
        end
        -- (where an error raised HERE goes: the enclosing function's error port; module-level code's, the chunk set)
        local function curerr()
            local f = fnstack[#fnstack]
            if f then return f.err end
            return G7.HOSTWALK and gerr() or G7.cherr(file) -- (a tree chunk's own port, CART-1998)
        end
        WALKERR = curerr -- (a load this walk makes knows where the errors of an __index function it runs go)
        local MULTI = 4 -- (the values a `return f()` forwards)
        local function funtype(path, n)
            local owner, mm = path:match('^([%a_][%w_%.]*)%.([%a_][%w_]*)$')
            if not owner then return nil end
            local key = owner .. '#' .. mm
            -- (a builtin with a NATIVE carries itself by identity, its model the result: not also its signature's typed
            -- function, whose `any` result was tainted — table.remove by value stayed partial, CART-1793)
            if G7.NATOBJ and G7.NATOBJ[key] then return nil end
            local sg = PSIGS[key]
            if type(sg) ~= 'table' or not sg.returns or #sg.returns == 0 then return nil end
            local root = owner:match('^[%a_][%w_]*')
            for i = #scopes, 1, -1 do if scopes[i][root] then return nil end end -- (a local of that name: not the profile's)
            local tys = {}
            for k, r in ipairs(sg.returns) do tys[k] = (type(r.type) == 'string' and r.type ~= '') and r.type or 'any' end
            -- (its PARAMETERS too: a generic return binds to its argument at a call through the value, CART-1830 —
            -- `fun(): T` had made `type:T`)
            local ps = {}
            for _, pm in ipairs(sg.params or NOTHING) do
                local pt = type(pm.type) == 'string' and pm.type ~= '' and pm.type or 'any'
                ps[#ps + 1] = (pm.name or '_') .. (pm.opt and '?' or '') .. ': ' .. pt
            end
            -- (a return that is itself a function type is parenthesized: its own return list would run on into the next
            -- return — `vim.spairs`'s `fun(…):K, V` and T had read as K, V, T, CART-1828)
            for k, t in ipairs(tys) do if t:match('^fun%(') then tys[k] = '(' .. t .. ')' end end
            return typeobj('fun(' .. table.concat(ps, ', ') .. '): ' .. table.concat(tys, ', '))
        end
        local expr, stmt
        -- ★ THE ARRAY PART `#` (CART-1643): a key that is a NUMBER — a literal, `-x` / `#x`, arithmetic, a numeric-for or
        -- ipairs index — is no field NAME, so what is stored there (a list built by `t[#t + 1] = x`, table.insert, a
        -- positional constructor field) goes to `#`, which a named load `t.name` does not read; `[]` keeps the keys
        -- we cannot type, which every load reads. On lua/cartograph `[]` was the commonest saturated hub (366): every
        -- list built into a table poured into every field read of it. (An arithmetic metamethod that returns a string
        -- would break the rule; none is assumed)
        local numeric = {} -- ports of the numeric-for / ipairs index variables
        local ARITH = { ['+'] = true, ['-'] = true, ['*'] = true, ['/'] = true, ['%'] = true, ['//'] = true, ['^'] = true }
        local function isnum(k)
            local kt = k:type()
            if kt == 'number' then return true end
            if kt == 'parenthesized_expression' then local x = k:named_child(0); return x ~= nil and isnum(x) end
            if kt == 'unary_expression' then local op = txt(k):match('^%s*([#%-])'); return op ~= nil end
            if kt == 'binary_expression' then
                for _, x in tsutil.inext, k, -1 do if not x:named() then return ARITH[txt(x)] == true end end
            end
            if kt == 'identifier' then
                for i = #scopes, 1, -1 do local p = scopes[i][txt(k)]; if p then return numeric[p] == true end end
            end
            return false
        end
        local function keyname(k)
            if not k then return '#' end -- (a positional constructor field)
            if k:type() == 'string' then return strval(k) or '[]' end
            -- (a CONSTANT — a local declared from a string literal and never assigned in its file, or a key parameter of
            -- a value-keyed instance — is that string: `_G[LIBSTUB_MAJOR]` is the global LibStub, CART-1729)
            -- (and, with litkeys, a local bound to a declared LOADER's name — `local addonName = ...`, never assigned — is
            -- the package's name: `_G[addonName]` is that global, read or written by name, under loader-args. Not by
            -- default, CART-1755: w2's Altoholic also keys `_G` by a constant local, `local addonName = "Altoholic"`, so
            -- the name stays in gn_exclude, its named reads saturate after the solve, and 121 partial answers the
            -- dynamic cell had given went to none)
            if G7.LITKEYS and k:type() == 'identifier' then
                local p = lookup(txt(k))
                local c = p and (G7.LOADNAME[p] or G7.CONSTK[p])
                if c then return c end
            end
            if isnum(k) then return '#' end
            return '[]'
        end
        -- (a bracket key's access: a string literal names its field — the range is its content — a computed key may
        -- name any field: a `dynamic` access)
        -- (a NUMBER literal key is a position: `t[2]` — an `index` access whose range runs from the end of the table
        -- expression to the closing bracket, the text a positional -> named reshape replaces with `.name`; another
        -- numeric key is the array as a whole)
        local function acc_key(kind, kn, base, whole)
            if not ACC or not kn then return end
            if kn:type() == 'string' then local c = kn:field('content')[1]; local sv = c and strval(kn); if sv then acc(kind, c, sv, base) end
            elseif kn:type() == 'number' and whole and tonumber(txt(kn)) then
                local tb = whole:field('table')[1]
                local _, _, er, ec = whole:range()
                local tr, tc = tb:end_()
                acc('index', kn, tostring(tonumber(txt(kn))), base, nil, { tr, tc, er, ec })
            elseif keyname(kn) == '#' then acc('array', kn, nil, base)
            elseif keyname(kn) == '[]' or kn:type() == 'identifier' then -- (a constant key is still a NAME in the text)
                -- (and what the key holds — read only where reading it adds nothing to the solve: a name, or a dotted read
                -- off one; any other key, a call among them, is taken as possibly a string)
                local kt, ok = kn:type(), false
                local x = kn
                while x and x:type() == 'dot_index_expression' do x = x:field('table')[1] end
                ok = x and x:type() == 'identifier'
                acc('dynamic', kn, nil, base, nil, nil, ok and expr(kn) or false)
            end
        end
        -- (a store to a bare GLOBAL name IS `_G.x = v`: it runs the environment's __newindex where the raw field may be
        -- absent — the walk had kept the value in _G.x while setmetatable(_G, { __newindex = P }) sent it to P, a wrong
        -- whole answer, CART-1806. The read side loads through _G already: G7.gread)
        local function gstore(name, v, nd)
            local p, glob = lookup(name)
            -- (envk: a global write stores into the running function's environment — ns after `setfenv(1, ns)`, CART-1775)
            local gid = glob and G7.ENVK and not G7.HOSTWALK and (fnstack[#fnstack] and fnstack[#fnstack].id or G7.CHUNK)
            if gid then
                local ep = G7.envport(gid)
                storec(ep, name, v)
                local kp = new(); addobj(kp, STR); local s0 = at(nd); metastore(ep, name, kp, v, curerr()); G7.WSITE = s0
                return
            end
            edge(v, p)
            if glob then local kp = new(); addobj(kp, STR); local s0 = at(nd); metastore(G7.GPORT, name, kp, v, curerr()); G7.WSITE = s0 end
        end
        local function assign(target, v, rhs)
            local t = target:type()
            if t == 'identifier' then gstore(txt(target), v, target)
            elseif t == 'dot_index_expression' then
                local base = expr(target:field('table')[1])
                acc('write', target:field('field')[1], txt(target:field('field')[1]), base)
                if G7.SSITE then G7.STSITE = key_of(target:field('field')[1]) end -- (the store's site, explain: CART-2045)
                storec(base, txt(target:field('field')[1]), v)
                G7.STSITE = nil
                local kp = new(); addobj(kp, STR)
                local s0 = at(target:field('field')[1])
                metastore(base, txt(target:field('field')[1]), kp, v, curerr())
                G7.WSITE = s0
            elseif t == 'bracket_index_expression' then
                local base, kn = expr(target:field('table')[1]), target:field('field')[1]
                acc_key('write', kn, base, target)
                -- (`T[k] = S[k]` — one local k read twice in one statement: a KEYED COPY, field k to field k, CART-1726)
                local rk = rhs and rhs:type() == 'bracket_index_expression' and rhs:field('field')[1]
                if kn and rk and kn:type() == 'identifier' and rk:type() == 'identifier' and txt(kn) == txt(rk)
                    and not select(2, lookup(txt(kn))) and G7.KBASE and G7.KBASE[rhs:id()] then
                    G7.copyf(base, G7.KBASE[rhs:id()], v)
                    -- (the core's copyKeyed, flowpath 57df099, CART-1774: one dynamic field from y's chain to the same
                    -- field of x's, the key into the key set, x's __newindex — the field-to-field correlation kept)
                    local kpc = expr(kn)
                    G7.KP0 = kpc
                    G7.ins({ 'copyKeyed', base, G7.KBASE[rhs:id()], kpc, v })
                else
                    -- (the key's port is walked FIRST: the dump's storeDyn carries it, CART-1739)
                    local kp0 = kn and keyname(kn) == '[]' and expr(kn) or nil
                    G7.KP0 = kp0
                    G7.NEXTK = kp0
                    if G7.SSITE then G7.STSITE = key_of(target) end
                    storec(base, keyname(kn), v)
                    G7.STSITE = nil
                end
                local kp = G7.KP0 or (kn and expr(kn)) or new()
                G7.KP0 = nil
                if kn then storec(base, '{k}', kp) end
                local lb; for _, x in tsutil.inext, target, -1 do if not x:named() and txt(x) == '[' then lb = x; break end end
                local s0 = at(lb)
                metastore(base, keyname(kn), kp, v, curerr())
                G7.WSITE = s0
            end
        end
        local function func(n)
            local l, c = n:start()
            -- (an INSTANCE keeps the original's id — it is that function — and gets ports of its own)
            local inst = clone and #fnstack == 0
            -- (a function INSIDE an instance is at the snippet's position, which the file's map does not describe)
            local id = inst and clone.id or ((not clone or isctx) and fnmap[l .. ':' .. c]) or ('ts:' .. kfile .. ':' .. l .. ':' .. c)
            local p = new()
            local o = newobj(id)
            if not inst and not clone then local _, _, b0, _, _, e0 = n:range(true); G7.FNSIZE[id] = e0 - b0 end -- (its bytes: the context selection's cost)
            local trfn0 = G7.CURFN -- (experiment `trace`: from here the ports are the function's own — params, ret, err)
            if G7.TR or G7.PFN then G7.CURFN = id end
            addobj(p, o)
            local fp = { params = {}, ret = inst and new() or port('r:' .. id), id = id, inst = inst or nil }
            fp.obj = o -- (the closure itself: debug.getinfo(1, 'f').func inside it, CART-2016)
            fp.rets = { fp.ret }
            fp.err = inst and new() or port('e:' .. id) -- (what it raises, CART-1705)
            -- (the dump's `self` variable, numbered by the WALK: allocated after the solve it shifted with every port a
            -- re-solve made, and a resumed dump no longer denoted the same program as its base, CART-1825)
            if G7.REC and not inst then fp.dself = port('s:' .. id) end
            if G7.REC then G7.REC.errp[fp.err] = true end
            fnports[o] = fp
            -- (a nested function inherits its parent's environment — a top-level one its file CHUNK's: G7.fenv)
            local pid = fnstack[#fnstack] and fnstack[#fnstack].id or G7.CHUNK
            if pid and not inst and not clone then local kl = G7.KIDS[pid]; if not kl then kl = {}; G7.KIDS[pid] = kl end; kl[#kl + 1] = id end
            if CTXFNS and not clone and CTXFNS[id] then
                -- (the scopes it sees: each copied, so a local declared after it is not visible to its instances)
                local snap = {}
                for i = 1, #scopes do local t = {}; for k, v in pairs(scopes[i]) do t[k] = v end; snap[i] = t end
                CTX[o] = { ctx = true, id = id, file = file, src = src, l = l, c = c, scopes = snap }
            end
            for k = 1, #fnmeta do fnmeta[k].nested = true end
            scopes[#scopes + 1] = {}
            fnbase[#fnbase + 1] = #scopes
            local meta = {}
            fnmeta[#fnmeta + 1] = meta
            local i = 0
            local nm = n:field('name')[1]
            local method = nm and txt(nm):find(':', 1, true)
            if method then i = 1; fp.params[1] = declare('self', inst and new() or port('a:' .. id .. ':1')) end
            if PTAG and method and not inst then PTAG[fp.params[1]] = { fn = id, j = 1, path = '', d = 0 } end
            local ps = n:field('parameters')[1]
            for _, x in tsutil.inext, ps or EMPTY_NODE, -1 do
                if x:named() and x:type() == 'vararg_expression' then
                    -- (`...`: every argument past the named ones, CART-1707)
                    fp.vararg = inst and new() or port('v:' .. id)
                end
                if x:named() and x:type() == 'identifier' then
                    i = i + 1
                    fp.params[i] = declare(txt(x), inst and new() or port('a:' .. id .. ':' .. i))
                    if PTAG and not inst then PTAG[fp.params[i]] = { fn = id, j = i, path = '', d = 0 } end
                end
            end
            -- (a VALUE-KEYED instance: its key parameters are the call's literals, constants inside it, CART-1729)
            if inst and clone.consts then for j, sv in pairs(clone.consts) do if fp.params[j] then G7.CONSTK[fp.params[j]] = sv end end end
            fnstack[#fnstack + 1] = fp
            if envbound then G7.gap('lua52-env-bound', {}) end -- (CART-2061)
            local walkfn0 = G7.WALKFN
            G7.WALKFN = id
            local body = n:field('body')[1]
            if body then for _, s in tsutil.inamed, body, -1 do stmt(s); if raises(s) then break end end end
            fnstack[#fnstack] = nil
            G7.WALKFN = walkfn0
            fp.ups = meta.ups
            fnbase[#fnbase] = nil
            fnmeta[#fnmeta] = nil
            scopes[#scopes] = nil
            if not clone and not meta.upv and not meta.nested and body and #txt(n) <= G7.CLONE_MAX then
                CLONE[o] = { file = file, id = id, src = src, l = l, c = c }
                -- (its KEY PARAMETERS — `t[p]` in its body, p never assigned in the file: a call passing a literal there
                -- binds to the instance for that value, opts.litkeys, CART-1729)
                if G7.LITKEYS then
                    local pos = {}
                    if method then pos.self = 1 end
                    local j = method and 1 or 0
                    for _, x in tsutil.inext, ps or EMPTY_NODE, -1 do
                        if x:named() and x:type() == 'identifier' then j = j + 1; pos[txt(x)] = j end
                    end
                    local kp
                    local function scan(x)
                        for _, y in tsutil.inamed, x, -1 do
                            if y:type() == 'bracket_index_expression' then
                                local k = y:field('field')[1]
                                local nm = k and k:type() == 'identifier' and txt(k)
                                if nm and pos[nm] and not G7.REASG[nm] then kp = kp or {}; kp[pos[nm]] = true end
                            end
                            if y:named_child_count() > 0 then scan(y) end
                        end
                    end
                    scan(body)
                    CLONE[o].kp = kp
                end
            end
            G7.LASTFP = fp
            if G7.TR or G7.PFN then G7.CURFN = trfn0 end
            return p
        end
        local function callv(n, want)
            -- (G7.WANTREST: the caller forwards ALL of this call's values — read before anything nested, CART-1948)
            local rest = G7.WANTREST
            G7.WANTREST = nil
            if want and want < 2 then want = nil end
            if rest and not want then want = 1 end -- (a list even of one: its port is the REST port)
            local f = n:field('name')[1]
            local args = n:field('arguments')[1]
            local argn = {}
            for _, a in tsutil.inamed, args or EMPTY_NODE, -1 do argn[#argn + 1] = a end
            local cname = f and ((f:type() == 'method_index_expression' and f:field('method')[1])
                or (f:type() == 'dot_index_expression' and f:field('field')[1]) or (f:type() == 'identifier' and f))
            local c
            if f then -- (call_at by numbers)
                local l0, c0 = f:start()
                local pos = l0 * 4294967296 + c0
                local e = call_at[kfile]
                if e then e = e[pos] end
                if e then c = e
                elseif e == false then c = G7.CATM[kfile][pos][cname and txt(cname) or ''] end
            end
            local fname = f and txt(f) or ''
            -- (a CART-1707 builtin is the GLOBAL of that name: `local function load()` is the tree's own function)
            local function gbl()
                if not f or f:type() ~= 'identifier' then return false end
                local _, g = lookup(fname)
                return g
            end
            -- ★ A BUILTIN THROUGH A LOCAL ALIAS (CART-1991): `local hooksecurefunc = hooksecurefunc` (AceHook-3.0:39,
            -- every Ace3 SecureHook) — a local DECLARED from the global and never assigned in the file IS the global:
            -- the builtin's own path. Assigned anywhere in the file, it may be something else: no translation, and the
            -- dump says so (gap `builtin-alias-reassigned`) instead of a silent ordinary call.
            -- -> true when the callee is the GLOBAL `name` (by spelling, or through such an alias)
            local gapped -- (the reassigned-alias gap once per call: several branches may ask about one name)
            local function isbuiltin(name)
                if fname == name and gbl() then return true end
                if not f or f:type() ~= 'identifier' then return false end
                local lp, g = lookup(fname)
                if g or G7.GALIAS[lp] ~= name then return false end
                local base = name:match('^([%a_][%w_]*)%.')
                if reasg()[fname] or (base and reasg()[base]) then
                    if not gapped then gapped = true; G7.gap('builtin-alias-reassigned', { lp }) end
                    return false
                end
                return true
            end
            -- (CART-1993: every builtin the walk recognises by spelling takes this route — load / loadstring / loadfile /
            -- dofile, require, getfenv / setfenv, newproxy, coroutine.*, debug.sethook, hooksecurefunc. A builtin with a
            -- by-value model — pcall, setmetatable, error's raise … — is modelled through an alias by bindcall already)
            -- ★ THE IDENTITY TWIN (CART-1716, flowpath FLOW-0083 / CORE.md D34): a branch below that SPELLS a builtin into
            -- its own instructions (`pcall`, `setmeta`, `cocreate`, `loadRaw` …) also records, in the dump only, the call
            -- AS WRITTEN — `call <its result variables> <the callee expression's value> <the arguments in Lua order>`,
            -- tagged native:twin — so every call expression has a `.call`, and a checker reading builtins by IDENTITY (the
            -- dump's `natives`: a native site -> its builtin) steps it as the builtin its callee holds. Nothing is bound:
            -- the solve is the spelled branch's; flowlabels skips a twin (its labels are the spelled instruction's)
            local function twin(rl, al)
                if not (G7.REC and G7.W) or not f then return end
                local fv = expr(f)
                local a, isarg = {}, {}
                for i, x in ipairs(al) do a[i] = x; isarg[x] = true end
                -- (a result that IS an argument — setmetatable / rawset return their table — gets a variable of its own
                -- holding the same values: naming the argument would be a second write of it, which Lua does not make,
                -- and under a guard filter that argument is the filter's destination, D53 — CART-2154)
                local r = {}
                for i, x in ipairs(type(rl) == 'table' and rl or { rl }) do
                    if isarg[x] then local x2 = new(); G7.mu(function () edge(x, x2) end); x = x2 end
                    r[i] = x
                end
                if type(rl) == 'table' then r.rest = rl.rest end
                a.spread = al.spread
                G7.REC.ins(G7.cur(), { 'call', r, fv, a }, 'native:twin')
            end
            local function modport(a)
                local s = a and a:type() == 'string' and strval(a)
                local mf = s and modfile[s]
                return mf and port('mod:' .. mf)
            end
            if (fname == 'require' or isbuiltin('require')) and argn[1] then
                local l, cc = argn[1]:start()
                local m = req_at[file .. ':' .. l .. ':' .. cc]
                -- (what the module's chunk raises reaches this require's code, CART-1998)
                local function rtwin(mp_) twin({ mp_ }, { expr(argn[1]) }) end
                local function chunkraise(mf)
                    if not mf then return end
                    edge(G7.cherr(mf), curerr())
                    if G7.REC and G7.W then
                        local nl, nc = n:start()
                        G7.REQRAISE[#G7.REQRAISE + 1] = { G7.cur(), mf, nl + 1, nc }
                    end
                end
                if m then chunkraise(m); rtwin(port('mod:' .. m)); return port('mod:' .. m) end
                local mp = modport(argn[1])
                if mp then chunkraise(G7.MODFILE[strval(argn[1])]); rtwin(mp); return mp end
                local s0 = argn[1] and argn[1]:type() == 'string' and strval(argn[1])
                -- (THROUGH AN ALIAS, CART-1993: only a module the tree or the library holds takes this path — req_at knows
                -- only calls spelled `require`, so a root-level module is the by-value call below, a lost call: partial,
                -- never the unknown-code EXT this branch gives a module it cannot find)
                if fname ~= 'require' then
                    if s0 and G7.libname(s0) then return G7.gport(s0) end
                    goto notrequire
                end
                -- (a module the tree does not hold: what it returns is unknown, CART-1707 — unless the environment PROFILE
                -- declares it (a signature under its path: vim.treesitter, lpeg): a HOST module, whose members are what
                -- the profile says; unknown code there wiped every declared type behind it, CART-1715)
                for _, a in ipairs(argn) do expr(a) end
                -- (`require "io"` IS the io library — package.loaded holds it, CART-1797: the result had been an empty
                -- port, and `require("io").zz = a` stored into nothing, flowpath's l02 / l36-l39 / l42, CART-1811)
                if s0 and G7.libname(s0) then rtwin(G7.gport(s0)); return G7.gport(s0) end
                local xp = new()
                if not (s0 and G7.profmod(s0)) then
                    local c = s0 and G7.CON.at(file).mod[s0] -- (a MODULE contract: its own EXT, CART-1861)
                    G7.eroot(xp, c and G7.extc(c) or EXT, G7.XARR and { 'require', key_of(n) })
                end
                rtwin(xp)
                return xp
            end
            ::notrequire::
            if fname == 'pcall' and argn[1] and argn[1]:type() == 'identifier' and txt(argn[1]) == 'require' then
                local mp = modport(argn[2])
                do -- (pcall(require, "io"): the library too, CART-1811 — l03)
                    local s2 = not mp and argn[2] and argn[2]:type() == 'string' and strval(argn[2])
                    if s2 and G7.libname(s2) then mp = G7.gport(s2) end
                end
                if mp then
                    if not want then return mp end
                    local out = { new(), mp }
                    for k = 3, want do out[k] = new() end
                    return out
                end
            end
            if fname == 'setmetatable' and argn[1] then return G7.mu(function ()
                local tp = expr(argn[1])
                if argn[2] then
                    local mtp = expr(argn[2])
                    G7.ins({ 'setmeta', tp, mtp })
                    -- (a CONSTRUCTOR straight into the native setmetatable: a newmeta candidate, rewritten after the walk —
                    -- FLOW-0037 / CART-1908, G7.newmetas)
                    if G7.REC and G7.W and argn[1]:type() == 'table_constructor' and isbuiltin('setmetatable') then
                        G7.NMPEND = G7.NMPEND or {}
                        G7.NMPEND[#G7.NMPEND + 1] = { fn = G7.cur(), x = tp, m = mtp, label = 'tbl:' .. key_of(argn[1]) }
                    end
                    if G7.MTT then G7.MTT[tp] = true end -- (GE's metatable slot, CART-1837)
                    proto(tp, field(mtp, '__index'), true)
                    storec(tp, '\1mt', mtp) -- (its handlers: __call, operators, __newindex — CART-1699)
                    MTSTORES[#MTSTORES + 1] = { tp, mtp } -- (it was never filled: a parked handler port was never released)
                    G7.GCPEND[#G7.GCPEND + 1] = { tp, gerr() } -- (a finalizer runs with the object, CART-1707: deferred)
                    twin({ tp }, { tp, mtp })
                end
                return tp
            end) end
            -- (UNKNOWN CODE, CART-1707: what load / loadstring / loadfile / dofile return is code the tree does not hold
            -- — EXT, and calling EXT returns EXT and hands its arguments to unknown code. A require the tree cannot map
            -- falls through to the general call, whose callee is EXT below)
            -- (in the IR as it stands, CART-1772: the arguments are COPIED into the unknown-code channel and the results
            -- are `new` of the ext site — what unknown code then does is init's one tagged call of EXTCALL, under the
            -- unknown-code contract. The site's own gap entry said nothing more)
            -- ★ CODE LOADED FROM A LITERAL IS TREE CODE (CART-1796): `loadstring("x = y")()` reads and writes the globals BY
            -- NAME, in the caller's environment — as unknown code it was unmodelled, a certified wrong whole answer. A
            -- literal source (no escape sequence to decode) is parsed and walked as the body of the function load
            -- returns, a chunk of its own; the dump holds it, so the certificate checks it
            -- (5.2+ `load(chunk, name, mode, env)`: the chunk's globals are env's — the call's function and a literal chunk's
            -- functions carry `lua52-load-env`, and fixed-env is withheld, CART-2061)
            local loadenv = isbuiltin('load') and argn[4] and G7.LUAVSTATED and G7.LUAVER >= 52
            if loadenv then G7.gap('lua52-load-env', {}); G7.ENVMARKS = G7.ENVMARKS + 1; G7.ENVFORCE['load:' .. key_of(n)] = true end
            -- (a load HANDED AN ENV, CART-1984: the chunk's globals are that env's — LuaJIT, nvim and 5.2+ all honour the 4th
            -- argument; PUC 5.1 raises on a string chunk. Walked inline, `load("z44 = {}", "c", "t", e)()` wrote _G.z44 and
            -- the dump certified an empty e.z44. Outside the stated-5.2 marking above (its chunk is walked and gapped,
            -- CART-2061), it is code the walk cannot place: the EXT path below, which hands env to unknown code)
            local envload = isbuiltin('load') and argn[4] ~= nil and not loadenv
            if (isbuiltin('load') or isbuiltin('loadstring')) and argn[1] and argn[1]:type() == 'string' and not envload then
                local cn = argn[1]:field('content')[1]
                local body = cn and txt(cn) or ''
                if not body:find('\\', 1, true) then
                    for j = 2, #argn do expr(argn[j]) end
                    local label = 'load:' .. key_of(n)
                    local env0, reasg, mapn = G7.ENV, G7.REASG, G7.MAPNAME
                    if G7.PROG then G7.PROG.env[label] = env0.name end
                    local lw0 = G7.LOADWALK
                    G7.LOADWALK = true
                    walk_file(label, 'return function (...)\n' .. body .. '\nend\n')
                    G7.LOADWALK = lw0
                    G7.useenv(env0); G7.REASG, G7.MAPNAME = reasg, mapn
                    local mp = port('mod:' .. label)
                    if want then
                        local out = { mp }
                        for k = 2, want do out[k] = new() end
                        return out
                    end
                    return mp
                end
            end
            local lname = (isbuiltin('load') and 'load') or (isbuiltin('loadstring') and 'loadstring')
                or (isbuiltin('loadfile') and 'loadfile') or (isbuiltin('dofile') and 'dofile')
            if lname then
                G7.ANYLOAD = true -- (code from a source the tree does not hold: it may touch every global, CART-1796)
                local c = G7.sitecon(key_of(n)) -- (a SITE contract on the load, CART-1861)
                if c then G7.cmet(c, key_of(n)) end
                local ta = {}
                for j, a in ipairs(argn) do
                    local ap = expr(a)
                    ta[j] = ap
                    if j == #argn and a:type() == 'vararg_expression' then ta.spread = j end
                    if c then G7.handout('contract:' .. c.rec.id, key_of(n), ap); if not c.nocb then filter(ap, G7.cbsink(), G7.isfn) end
                    else G7.handout(lname, key_of(n), ap); edge(ap, G7.EXTCALL) end
                end
                local out = {}
                for k = 1, want or 1 do out[k] = new(); G7.eroot(out[k], EXT, G7.XARR and { lname, key_of(n) }) end
                -- (the call as written, CART-2411: the copies above have no position, and a reader of the dump could not
                -- tell that code runs HERE — `load(f)` calls f. A literal source above has none: its chunk is in the dump)
                twin(out, ta)
                if want then return out end
                return out[1]
            end
            -- (ENVIRONMENTS: setfenv(f, env) — f's global reads, and its nested functions', also read env: applied
            -- after the walk, when every function's reads are known (G7.FENV). setfenv(1, env) is the calling
            -- function (at the top level, the file's chunk); a deeper level is any function: env becomes a prototype of
            -- _G. getfenv returns _G and every environment set. rawget / rawset are a load and a store)
            -- (CART-1838, off under experiment no-getfenv0: a literal level 0 is the thread's environment — no gap at the walk; the dump
            -- decides from the solution whether the clause thread-env holds, or gives each site its getfenv gap)
            if isbuiltin('getfenv') and not G7.EXP['no-getfenv0'] and argn[1] and not argn[2] and argn[1]:type() == 'number' and txt(argn[1]) == '0' then
                if G7.REC and G7.W then G7.G0SITES[#G7.G0SITES + 1] = G7.cur() end
                return G7.g0p()
            end
            -- (CART-1775 / D19: a call that is a return's ONLY expression is a TAIL call — on LuaJIT and nvim setfenv / getfenv
            -- then act on the CALLER (FLOW-0052), PUC 5.1 on the function itself. The envk dump gaps it in every dialect; the
            -- plain solve takes the reading covering both, CART-2314. `return (f(x))` is one value, not a tail call)
            -- (a return_statement's one child is its expression_list: the grandparent test names the parent too)
            local tailcall = n:parent() and n:parent():named_child_count() == 1
                and n:parent():parent() and n:parent():parent():type() == 'return_statement'
            if isbuiltin('getfenv') and G7.ENVK and not tailcall and not argn[2] then
                local gid = fnstack[#fnstack] and fnstack[#fnstack].id or G7.CHUNK
                local a1 = argn[1]
                if gid and (not a1 or (a1:type() == 'number' and txt(a1) == '1')) then
                    -- (getfenv() / getfenv(1): the running function's environment — its port, `load e self ENVK` in the dump)
                    local x = new(); edge(G7.envport(gid), x); return x
                elseif a1 and a1:type() ~= 'number' then
                    -- (getfenv(f): `load x f ENVK` — what any environment may be, _G and every one setfenv set; the dump keeps
                    -- the gap where f may hold anything but a tree closure)
                    local fp = expr(a1)
                    local x = new()
                    if G7.REC then G7.M = G7.M + 1 end
                    edge(G7.FENVP, x)
                    if G7.REC then G7.M = G7.M - 1 end
                    G7.ins({ 'load', x, fp, '\1env' })
                    G7.GETFENVS[#G7.GETFENVS + 1] = { fn = G7.cur(), port = fp }
                    return x
                end
            end
            if isbuiltin('getfenv') then for _, a in ipairs(argn) do expr(a) end; G7.gap('getfenv', {}); return G7.FENVP end
            if argn[2] and isbuiltin('setfenv') then
                -- (no gap here: the DUMP decides from the solution whether this call can set a TREE function's
                -- environment — a function argument holding only loaded code does not, CART-1813)
                local fa, env = argn[1], expr(argn[2])
                edge(env, G7.FENVP)
                if not G7.EXP['no-getfenv0'] and fa:type() == 'number' and txt(fa) == '0' then G7.g0set(env) end -- (CART-1838)
                local pf = fnstack[#fnstack]
                if fa:type() ~= 'number' then
                    local fp = expr(fa)
                    -- (lvl: the environment the readings of a LEVEL apply in, if fp ends empty — CART-1840)
                    G7.FENV[#G7.FENV + 1] = { port = fp, env = env, lvl = G7.ENV, site = key_of(n) }
                    -- (envk: `storeRaw f ENVK t` — the dump keeps a gap where f may hold anything but a tree closure)
                    if G7.ENVK and not tailcall then G7.ins({ 'storeRaw', fp, '\1env', env }) end
                    G7.SETFENVS[#G7.SETFENVS + 1] = { fn = G7.cur(), port = fp, envk = G7.ENVK and not tailcall or nil }
                    return fp
                elseif txt(fa) == '1' and tailcall then
                    -- (★ a TAIL-called level 1, CART-2314: LuaJIT / nvim set the CALLER — whichever function that is — and
                    -- PUC 5.1 the function itself. The dump's `ver 51` is both, so the deeper levels' reading: env a
                    -- prototype of _G, which covers every function, this one included. It had been applied to this
                    -- function alone, and the caller's global reads were certified without env. The dump keeps the gap)
                    proto(G7.GPORT, env)
                    G7.SETFENVS[#G7.SETFENVS + 1] = { fn = G7.cur(), level = 'tail' }
                    return new()
                elseif txt(fa) == '1' and (pf or G7.CHUNK) then
                    G7.FENV[#G7.FENV + 1] = { id = pf and pf.id or G7.CHUNK, env = env }
                    -- (envk: level 1 is the running function's own closure — `storeRaw self ENVK t`; a chunk's self is the
                    -- closure init makes and calls)
                    local sp = pf and pf.dself or not pf and G7.CHUNKSELF[G7.CHUNK]
                    if G7.ENVK and not tailcall and sp then
                        G7.ins({ 'storeRaw', sp, '\1env', env })
                        G7.SETFENVS[#G7.SETFENVS + 1] = { fn = G7.cur(), level = '1', envk = true }
                        return new()
                    end
                else proto(G7.GPORT, env) end
                G7.SETFENVS[#G7.SETFENVS + 1] = { fn = G7.cur(), level = txt(fa) }
                return new()
            end
            local function strkey(a)
                return a and a:type() == 'string' and strval(a) or '[]'
            end
            -- (rawget(t, 'f') reads every RAW entry — one written under a computed key too: a named load without __index,
            -- non-strict but on _G, as `t.f` is. Strict, it missed `t[k] = v` with k == 'f', CART-1746)
            -- (`next(t [, k])` is what `pairs` runs: its key is t's KEY SET, its value a RAW read of any field — the dump's
            -- keys / loadRaw. As a host call it returned the declared type, not t's contents: a whole exact the run
            -- falsifies, CART-1766)
            if fname == 'next' and argn[1] and gbl() then
                local tp = expr(argn[1]); local k2 = argn[2] and expr(argn[2]) or nil
                local kp = field(tp, '{k}')
                G7.RAWLOAD = true
                local vp = field(tp, '[]')
                G7.RAWLOAD = nil
                if want then
                    local out = { kp, vp }
                    for k = 3, want do out[k] = new() end
                    twin(out, { tp, k2 })
                    return out
                end
                twin({ kp }, { tp, k2 })
                return kp
            end
            if fname == 'rawget' and argn[1] and gbl() then
                -- (a variable key is the load's key, for the dump's loadDyn, as `t[k]`'s is: CART-1758)
                local tp, kp = expr(argn[1]), argn[2] and expr(argn[2]) or nil
                local key = strkey(argn[2])
                if key == '[]' and kp then G7.NEXTK = kp end
                -- (and it is RAW — no __index, no prototype: the dump's loadRaw with its key, FLOW-0090, CART-1758, and the
                -- solve's load as well, CART-2010. A LITERAL key in a DUMP solve stays the named `load`: the IR has no named
                -- raw load — a loadRaw's key variable holds "a string", which reads every raw entry — so there the solve
                -- reads what that load reads, __index included: a superset, consistent with the IR)
                G7.RAWLOAD = (key == '[]' or not G7.REC) or nil
                local dst = field(tp, key)
                G7.RAWLOAD = nil
                twin({ dst }, { tp, kp })
                return dst
            end
            if fname == 'rawset' and argn[3] and gbl() then
                -- (a computed key is the store's key, for the dump's storeDyn, and it enters the key set, as `t[k] = v`
                -- does: the dump had named no key, CART-1739's residue on vimruntime)
                local tp, kp = expr(argn[1]), expr(argn[2])
                local vp, key = expr(argn[3]), strkey(argn[2])
                if key == '[]' then G7.NEXTK = kp end
                -- (and it is RAW — no __newindex: the dump's storeRaw / storeRawDyn, CART-1771)
                G7.RAWSTORE = true
                storec(tp, key, vp)
                G7.RAWSTORE = nil
                storec(tp, '{k}', kp)
                twin({ tp }, { tp, kp, vp })
                return tp
            end
            -- ★ hooksecurefunc([t,] "name", hook) — WoW's API — REPLACES t[name] by a WRAPPER: a function that calls the
            -- original with its arguments, then the hook with the same ones, and returns the original's results
            -- (CART-1772: in the IR, a synthetic function `call [r…] orig args; call [] h args; ret r…`, stored raw).
            -- A call that reaches the wrapper runs the hook with ITS arguments (CART-1748); a reference to the original
            -- saved earlier does not, as in WoW. It replaced the hook binding on the original's calls (CART-1707)
            if argn[2] and isbuiltin('hooksecurefunc') then
                local tp = argn[3] and expr(argn[1]) or G7.GPORT
                local kn = argn[3] and argn[2] or argn[1]
                local h = expr(argn[3] or argn[2])
                local key = strkey(kn)
                local orig = field(tp, key)
                return G7.mu(function ()
                    local id = 'ts:hook:' .. key_of(n) -- (no graph node: a verdict naming it is no claim)
                    local w, wp = newobj(id), new()
                    G7.ins({ 'new', wp, w })
                    addobj(wp, w)
                    local ps, rs = {}, {}
                    for k = 1, MULTI do ps[k] = new(); rs[k] = new() end
                    local wfp = { params = ps, vararg = new(), ret = rs[1], rets = rs, id = id, err = new() }
                    if G7.REC then wfp.dself = port('s:' .. id) end -- (its dump `self` by the walk, CART-1825)
                    fnports[w] = wfp
                    local args = {}
                    for k = 1, MULTI do args[k] = ps[k] end
                    args[#args + 1] = wfp.vararg
                    args.spread = #args
                    callc(orig, args, rs, nil, wfp.err)
                    local hres = new()
                    callc(h, args, hres, nil, wfp.err)
                    G7.RAWSTORE = true
                    G7.ins({ 'storeRaw', tp, key, wp })
                    G7.RAWSTORE = nil
                    storec(tp, key, wp)
                    -- ★ THE HOST CALLS THE HOOKED FUNCTION (CART-1990, flowpath FLOW-0050): every w1 target is a Blizzard
                    -- function or frame method (SendChatMessage, DropDownList1:Show) that the CLIENT calls — those calls
                    -- are in no dump, so the hook ran only at in-tree calls, and a target with none (Dewdrop's
                    -- DropDownList1 "Show") had a dead hook. Where the file's ecosystem declares the form host_calls,
                    -- the host's call is a call HERE, as a handler's is (CART-1955, contract:host-handlers): the
                    -- wrapper, with unknown host values (one spread port, tainted). The member form is called both ways
                    -- — `t:name(…)` (t first) and `t.name(…)` (all unknown) — the client does either. Errors raise into
                    -- this function, as the core's call does
                    local hk = G7.hookform(file, 'hooksecurefunc', argn[3] and 3 or 2)
                    if hk and hk.host_calls then
                        G7.HOOKCALLS = G7.HOOKCALLS + 1
                        local va = new()
                        G7.HANDLERVA[#G7.HANDLERVA + 1] = va
                        local forms = argn[3] and { { tp, va, spread = 2 }, { va, spread = 1 } } or { { va, spread = 1 } }
                        for _, ha in ipairs(forms) do
                            local hr = new()
                            local ia = {}
                            for k, x in ipairs(ha) do ia[k] = x end
                            ia.spread = ha.spread
                            G7.ins({ 'call', { hr }, wp, ia }, 'contract:host-handlers')
                            callc(wp, ha, hr, nil, curerr())
                        end
                    end
                    if G7.REC and G7.W then
                        G7.REC.ins(id, { 'call', rs, orig, args })
                        G7.REC.ins(id, { 'call', { hres }, h, args })
                    end
                    return new()
                end)
            end
            -- (getmetatable(x) is the metatable setmetatable stored; newproxy(true) a userdata with a fresh one)
            -- (getmetatable(e): the metatable slot — or, where the slot's table has a `__metatable` field, that field:
            -- Lua 5.1's override, which the solve had ignored. The core's getmeta, flowpath 43cbd9d, CART-1773)
            if fname == 'getmetatable' and argn[1] and gbl() then
                local y = expr(argn[1])
                return G7.mu(function ()
                    local mt = field(y, '\1mt', true)
                    local x = new()
                    edge(mt, x)
                    edge(field(mt, '__metatable'), x)
                    G7.ins({ 'getmeta', x, y, '__metatable' })
                    G7.strmt_into(y, x)
                    twin({ x }, { y })
                    return x
                end)
            end
            if isbuiltin('newproxy') then
                local up = new()
                local u = newobj('proxy:' .. key_of(n))
                addobj(up, u)
                if argn[1] and txt(argn[1]) == 'true' then
                    local mp = new()
                    addobj(mp, newobj('proxymt:' .. key_of(n)))
                    -- (in the IR, setmetatable's: `setmeta up mp` — the slot store and the prototype are what setmeta
                    -- does in the core, no gap of their own, CART-1772)
                    G7.mu(function ()
                        G7.ins({ 'setmeta', up, mp })
                        storec(up, '\1mt', mp)
                        MTSTORES[#MTSTORES + 1] = { up, mp }
                        proto(up, field(mp, '__index'), true)
                        G7.GCPEND[#G7.GCPEND + 1] = { up, gerr() }
                    end)
                end
                return up
            end
            -- (COROUTINES, CART-1700: create(f) is a thread holding f; resume(co, …) calls f with its arguments — and
            -- every yield returns them —, its results after the status are f's returns and every yield's values.
            -- wrap(f) is a FUNCTION of its own: a call forwards its arguments to f — the first call's are f's, every
            -- later one's every yield's results — and returns f's returns and every yield's values, CART-1707)
            -- (in the IR over existing instructions, CART-1772: wrap creates a COROUTINE of f — `cocreate co th f` here —
            -- and w is a function whose body is `resume [ok, r…] co params; error r1` — a failed resume re-raises — returning
            -- r…. r1 also holds the caught error, where the core's resume puts it: w's error port is a superset)
            if (fname == 'coroutine.wrap' or isbuiltin('coroutine.wrap')) then return G7.mu(function ()
                local fp = argn[1] and expr(argn[1]) or new()
                local wtwin = fp -- (CART-1716: the twin's argument)
                local id = 'ts:wrap:' .. key_of(n) -- (no graph node: a verdict naming it is no claim)
                local w = newobj(id)
                local wp = new()
                G7.ins({ 'new', wp, w })
                addobj(wp, w)
                local tco, th = new(), newobj('thread:wrap:' .. key_of(n))
                G7.ins({ 'cocreate', tco, th, fp }, 'divergence:coroutine')
                addobj(tco, th)
                storec(tco, '\1co', fp)
                G7.cochan(tco, MULTI)
                local ps, rs = {}, {}
                for k = 1, MULTI do ps[k] = new(); edge(ps[k], gresarg()); rs[k] = new(); edge(gyield(), rs[k]) end
                local wfp = { params = ps, ret = rs[1], rets = rs, id = id, err = new(), vararg = new() }
                if G7.REC then wfp.dself = port('s:' .. id) end -- (its dump `self` by the walk, CART-1825)
                fnports[w] = wfp
                -- (the resume inside w: it CATCHES what the coroutine raises — into r1 — and w raises r1 again)
                local okv, rerr = new(), new()
                if G7.REC then G7.REC.rerr[#G7.REC.rerr + 1] = rerr end
                addobj(rerr, STR)
                edge(G7.cerrch(), rerr)
                edge(rerr, rs[1])
                callc(field(tco, '\1co', true), ps, rs, nil, rerr)
                edge(rs[1], wfp.err)
                if G7.REC and G7.W then
                    local out = { okv }
                    for k = 1, #rs do out[k + 1] = rs[k] end
                    G7.REC.ins(id, { 'resume', out, tco, ps }, 'divergence:coroutine')
                    G7.REC.ins(id, { 'error', rs[1] })
                end
                twin({ wp }, { wtwin })
                return wp
            end) end
            if (fname == 'coroutine.create' or isbuiltin('coroutine.create')) then return G7.mu(function ()
                local fp = argn[1] and expr(argn[1]) or new()
                local tp = new()
                local th = newobj('thread:' .. key_of(n))
                G7.ins({ 'cocreate', tp, th, fp }, 'divergence:coroutine')
                addobj(tp, th)
                storec(tp, '\1co', fp)
                G7.cochan(tp, MULTI)
                twin({ tp }, { fp })
                return tp
            end) end
            -- (a yield's / resume's operands from argn[j0]: a LAST `...` spreads, a last call hands every value — its rest
            -- port spreads; the dump marks both, CART-1948: they had passed the vararg port positionally, one value)
            local function operands(j0)
                local l = {}
                for j = j0, #argn do
                    local a = argn[j]
                    if j == #argn and a:type() == 'vararg_expression' then l[#l + 1] = expr(a); l.spread = #l
                    elseif j == #argn and a:type() == 'function_call' then
                        G7.WANTREST = true
                        local r = callv(a, MULTI)
                        if type(r) == 'table' then
                            for _, x in ipairs(r) do l[#l + 1] = x end
                            if r.rest then l.spread = #l end
                        else l[#l + 1] = r end
                    else l[#l + 1] = expr(a) end
                end
                return l
            end
            if argn[1] and (fname == 'coroutine.resume' or isbuiltin('coroutine.resume')) then return G7.mu(function ()
                local cp = expr(argn[1])
                local aps = operands(2)
                for _, ap in ipairs(aps) do edge(ap, gresarg()) end
                local fl, out = {}, { new() }
                for k = 1, math.max((want or 1) - 1, 1) do fl[k] = new(); out[k + 1] = fl[k]; edge(gyield(), fl[k]) end
                -- (FORWARDED, CART-1996: `v(coroutine.resume(co))` — the last result collects every value past it: every
                -- yield's are in each already; the coroutine body's returns, through `rest` on its results)
                if rest then fl.rest, out.rest = #fl, #out end
                -- (resume CATCHES what the coroutine raises: `false, err`)
                local rerr = new()
                if G7.REC then G7.REC.rerr[#G7.REC.rerr + 1] = rerr end
                G7.ins({ 'resume', out, cp, aps }, 'divergence:coroutine')
                addobj(rerr, STR)
                edge(G7.cerrch(), rerr)
                edge(rerr, fl[1])
                callc(field(cp, '\1co', true), aps, fl, nil, rerr)
                do -- (the twin: the coroutine first, then the arguments — a spread one position on)
                    local ta = { cp }
                    for _, ap in ipairs(aps) do ta[#ta + 1] = ap end
                    if aps.spread then ta.spread = aps.spread + 1 end
                    twin(out, ta)
                end
                if want then return out end
                return out[1]
            end) end
            if (fname == 'coroutine.yield' or isbuiltin('coroutine.yield')) then return G7.mu(function ()
                local ys = operands(1)
                for _, y in ipairs(ys) do edge(y, gyield()) end
                local out = {}
                for k = 1, want or 1 do out[k] = new(); edge(gresarg(), out[k]) end
                if rest then out.rest = #out end -- (forwarded: the dump marks it, CART-1996 — every resume argument is in each)
                G7.ins({ 'yield', out, ys })
                twin(out, ys)
                if want then return out end
                return out[1]
            end) end
            if (fname == 'pcall' or fname == 'xpcall') and argn[1] then return G7.mu(function ()
                local aps = {}
                for j = (fname == 'xpcall' and 3 or 2), #argn do
                    aps[#aps + 1] = expr(argn[j])
                    if j == #argn and argn[j]:type() == 'vararg_expression' then aps.spread = #aps end
                end
                -- (`local ok, v = pcall(f, …)`: v is f's FIRST value — the status comes before them)
                -- (a CAUGHT error, CART-1705: what the protected function — and everything it calls — raises, and a
                -- runtime error's message: a string. A function OUTSIDE the tree is taken to raise strings, the contract
                -- clause this rests on. xpcall hands it to its handler, whose result is the second value)
                local perr = new()
                addobj(perr, STR)
                G7.PERRS[#G7.PERRS + 1] = perr -- (a debug hook may raise inside it — at a BUILTIN's call event too, CART-2019)
                -- ★ THE PROTECTED FUNCTION IS A HOST BUILTIN (CART-1995, flowpath FLOW-0075). The core's pcall of a host
                -- value starts no activation, so it raises nothing there — while Lua's does:
                --   error / assert (the global, or a local alias of it, CART-1993): `pcall(error, x)` raises x ITSELF
                --     (CART-1765 had put x into e by a rule no core step makes). Now the callee is a SYNTHETIC function —
                --     `error p1` (assert: `error p2`, a string error, and its arguments returned) — protected like any
                --     other: its error port is the pcall's, by the call's own binding, and the dump holds its body
                --   any other builtin of the host (require runs a chunk, table.sort a comparator, string.gsub a function —
                --     each may raise an object): the pcall is tagged `gap:host-pcall` — outside-raises-strings is not
                --     claimed there; the solve routes what the builtin runs into e (CART-1708)
                local cn = argn[1]
                local function bname(x) -- (the global builtin a callee expression names, alias or spelling | nil)
                    if x:type() == 'identifier' then
                        local nm = txt(x)
                        local lp, g = lookup(nm)
                        if g then return nm end
                        local an = G7.GALIAS[lp]
                        local base = an and an:match('^([%a_][%w_]*)%.')
                        if an and not reasg()[nm] and not (base and reasg()[base]) then return an end
                    elseif x:type() == 'dot_index_expression' then
                        local tb, fd = x:field('table')[1], x:field('field')[1]
                        if tb and fd and tb:type() == 'identifier' then
                            local _, g = lookup(txt(tb))
                            if g then return txt(tb) .. '.' .. txt(fd) end
                        end
                    end
                end
                local bn = bname(cn)
                local herr = (bn == 'error' or bn == 'assert') and bn or nil
                local hostcallee = bn and not herr and G7.NATOBJ[(bn:gsub('%.', '#'))] and true or nil
                local function callee()
                    if not herr then return expr(cn) end
                    return G7.mu(function ()
                        local id = 'ts:' .. herr .. ':' .. key_of(n) -- (no graph node: a verdict naming it is no claim)
                        local w, wp = newobj(id), new()
                        G7.ins({ 'new', wp, w })
                        addobj(wp, w)
                        local ps, rs = {}, {}
                        for k = 1, MULTI do ps[k] = new(); rs[k] = new() end
                        local wfp = { params = ps, vararg = new(), ret = rs[1], rets = rs, id = id, err = new() }
                        if G7.REC then wfp.dself = port('s:' .. id) end
                        fnports[w] = wfp
                        local raised = herr == 'error' and ps[1] or ps[2]
                        edge(raised, wfp.err)
                        if G7.REC and G7.W then G7.REC.ins(id, { 'error', raised }) end
                        if herr == 'assert' then
                            -- (no message: "assertion failed!"; and assert returns what it was given)
                            local sp = new()
                            addobj(sp, STR)
                            edge(sp, wfp.err)
                            for k = 1, MULTI do edge(ps[k], rs[k]) end
                            if G7.REC and G7.W then
                                G7.REC.ins(id, { 'new', sp, STR })
                                G7.REC.ins(id, { 'error', sp })
                                for k = 1, MULTI do G7.REC.ins(id, { 'copy', rs[k], ps[k] }) end
                            end
                        end
                        return wp
                    end)
                end
                local ptag = hostcallee and 'gap:host-pcall' or nil
                -- (the twin: pcall(f, …) / xpcall(f, h, …) as written — f the callee EXPRESSION's value, also for
                -- pcall(error, x), whose spelled instruction protects CART-1995's synthetic function)
                local hvtwin -- (xpcall's handler value, set by handler() below, for the twin: CART-1716)
                local function ptwin(rl, fv)
                    local ta = { herr and expr(cn) or fv }
                    if fname == 'xpcall' then ta[2] = hvtwin or new() end
                    local base = #ta
                    for _, ap in ipairs(aps) do ta[#ta + 1] = ap end
                    if aps.spread then ta.spread = aps.spread + base end
                    twin(rl, ta)
                end
                -- (xpcall's HANDLER runs with the error result, and its returns join the results after the status — in the
                -- IR over existing instructions, CART-1772: the pcall, `call [hr] h [r1]`, `copy r1 hr`. r1 also holds the
                -- error itself, where the core's pcall puts it: a superset. As a statement, `xpcall(f, h, x)` had called
                -- no handler at all)
                local function handler(r1)
                    if fname ~= 'xpcall' or not argn[2] then return end
                    local hv, hr = expr(argn[2]), new()
                    hvtwin = hv
                    G7.ins({ 'call', { hr }, hv, { r1 } })
                    G7.callany(hv, { r1 }, hr, nil, curerr())
                    G7.ins({ 'copy', r1, hr })
                    edge(hr, r1)
                end
                if want then
                    local fl, out = {}, { new() }
                    -- (FORWARDED, CART-1996: `v(pcall(f))` — at least one value after the status, and the last collects
                    -- every value of f's past it: `rest` on f's results and on the pcall's own)
                    local w = (rest and want < 2) and 2 or want
                    for k = 1, w - 1 do fl[k] = new(); out[k + 1] = fl[k] end
                    if rest then fl.rest, out.rest = #fl, #out end
                    local fv = callee()
                    G7.ins({ 'pcall', out, fv, aps }, ptag)
                    -- (the function a protected call's results belong to: a protected PCALL inlines its model there, as at a
                    -- plain call — `pcall(pcall, f)` had been a lost call in the dump, its third result only a taint,
                    -- CART-2006 / 1794. ONLY pcall: its model catches everything, so its inlined IR raises nothing. Another
                    -- builtin's model may call code that raises — table.sort's comparator — and inlined into the caller,
                    -- with no protected region, that raise would be the CALLER's; it stays a lost call)
                    local inl = G7.REC and G7.W and bn == 'pcall'
                    if inl then for _, r in ipairs(fl) do G7.RESFN[r] = G7.cur() end end
                    G7.callany(fv, aps, fl, nil, perr)
                    if out[2] then edge(perr, out[2]); handler(out[2]) end
                    ptwin(out, fv)
                    return out
                end
                local res = new()
                local fv = callee()
                local r1 = fname == 'xpcall' and argn[2] and new() or nil
                G7.ins({ 'pcall', r1 and { res, r1 } or { res }, fv, aps }, ptag)
                if G7.REC and G7.W and bn == 'pcall' then G7.RESFN[res] = G7.cur() end -- (as above, CART-2006)
                G7.callany(fv, aps, res, nil, perr)
                if r1 then edge(res, r1); edge(perr, r1); handler(r1) end
                ptwin(r1 and { res, r1 } or { res }, fv)
                return res
            end) end
            if fname == 'table.insert' and argn[1] then
                local tp = expr(argn[1])
                acc('array', argn[1], nil, tp)
                local ia = { tp }
                -- (Lua 5.3+'s table.insert is lua_seti: it runs __newindex; 5.1's is raw — taken as the 5.3 one, CART-1769)
                for j = 2, #argn do
                    local v = expr(argn[j])
                    ia[#ia + 1] = v
                    if j == #argn then
                        storec(tp, '#', v)
                        local kp = new(); addobj(kp, typeobj('number'))
                        metastore(tp, '#', kp, v, curerr())
                    end
                end
                -- (5.2+ takes t's length through __len, (t, t) — as the generic path below does for every other
                -- by-name table builtin; this early return had skipped it, CART-2064)
                if G7.since(52) then metacall(tp, '__len', { tp, tp }, new(), curerr()) end
                -- (and, in the DUMP, the call itself — to the native, which has no code: a no-op beside the model. A
                -- positional insert SHIFTS t's own elements, a write the model's store does not show; flowpath's in-tree
                -- check counts a call to a writing builtin as the caller's write into its arguments, CART-1814 (d))
                local r = new()
                if G7.REC and G7.NATOBJ['table#insert'] then
                    local cp = new(); addobj(cp, G7.NATOBJ['table#insert'])
                    G7.ins({ 'call', { r }, cp, ia })
                end
                return r
            end
            local recvp, callee
            -- (the roster: a dotted callee `M.show(a)` READS the field show — a resolved call never evaluates it)
            if ACC and f and f:type() == 'dot_index_expression' then acc('read', f:field('field')[1], txt(f:field('field')[1]), expr(f:field('table')[1])) end
            if f and f:type() == 'method_index_expression' then
                recvp = expr(f:field('table')[1])
                callee = field(recvp, txt(f:field('method')[1]))
                acc('method', f:field('method')[1], txt(f:field('method')[1]), recvp)
            end
            local aps = {}
            if recvp then aps[1] = recvp end
            -- (a LAST argument that is `...` SPREADS into every parameter from there and the callee's vararg; a last
            -- call passes its first MULTI values positionally, CART-1707 — and the last of them collects every further
            -- value and SPREADS like `...`, CART-1948: `v(five())` had dropped the fifth)
            for j, a in ipairs(argn) do
                if j == #argn and a:type() == 'vararg_expression' then aps[#aps + 1] = expr(a); aps.spread = #aps
                elseif j == #argn and a:type() == 'function_call' then
                    G7.WANTREST = true
                    local l = callv(a, MULTI)
                    if type(l) == 'table' then for _, r in ipairs(l) do aps[#aps + 1] = r end else aps[#aps + 1] = l end
                    if type(l) == 'table' and l.rest then aps.spread = #aps end
                else aps[#aps + 1] = expr(a) end
            end
            -- (what error() / assert's message raises reaches every pcall's second result, CART-1705)
            if fname == 'error' and aps[1] then edge(aps[1], curerr()) end
            if fname == 'assert' and aps[2] then edge(aps[2], curerr()) end
            if ARGP and c and not clone then ARGP[c] = aps end
            if PTAG and not clone then
                if recvp then puse(recvp, 'recv', txt(f:field('method')[1])) end
                local to0 = c and callrec.to(c)
                for j = recvp and 2 or 1, #aps do puse(aps[j], 'arg', { to = to0, j = j }) end
            end
            -- (the array as a whole: a library function that reads or writes every position)
            if ACC and G7.ARRAYFN[fname] and argn[1] then acc('array', argn[1], nil, aps[recvp and 2 or 1]) end
            local r = c and c.refused
            if type(r) == 'table' and r.rule == 'ambiguous' and r.cands then
                local member = f:type() == 'method_index_expression' and f:field('method')[1] or f:field('field')[1]
                local base = recvp or (f:type() == 'dot_index_expression' and expr(f:field('table')[1]))
                if base and member then probes[#probes + 1] = { c = c, recv = base, member = txt(member) } end
            end
            local to = c and G7.CTXC and G7.CTXC[c]
            -- (MULTIPLE VALUES: `want` > 1 asks for that many results — `local a, b = f()`, `return f()`, a generic
            -- for's iterator triple — the k-th result port gets the callee's k-th return)
            local res = new()
            local resl = { res }
            local hsite -- (a host model's call-site instance, CART-1785)
            for k = 2, want or 1 do resl[k] = new() end
            if rest then resl.rest = want end
            if recvp then
                for k, r in ipairs(resl) do mflow(recvp, txt(f:field('method')[1]), r, k) end
                mcalls[#mcalls + 1] = { recvp, txt(f:field('method')[1]), resl }
                -- (a STRING METHOD runs its builtin's model once the receiver holds a string — `s:gsub(p, repl)` is
                -- string.gsub(s, p, repl) — inlined into this function's IR where the model has a template. The method
                -- path had only typed the results by the signature: a table replacement's __index never ran, CART-2007)
                local skey = 'string#' .. txt(f:field('method')[1])
                if G7.NATMODEL[skey] then
                    local l = G7.SMC[recvp]
                    if not l then l = {}; G7.SMC[recvp] = l end
                    l[#l + 1] = { key = skey, args = aps, res = resl, cerr = curerr(), fn = G7.REC and G7.W and G7.cur() or nil }
                end
                -- ★ A HANDLER THE HOST CALLS (CART-1955): `frame:SetScript("OnEvent", h)` — a method the file's ecosystem
                -- declares (G7.handlerform) — hands h to the host, which calls it at the frame's events with the receiver
                -- and values it makes. The method's own callee is a host method no profile declares: it runs nothing
                -- (unknown-receiver), and h, called by no tree code, had written nothing anywhere. Flow-insensitively the
                -- host's call is a call HERE: `call [hr] h [recv, va…]` (tag contract:host-handlers), every argument
                -- after the receiver one spread port, tainted in the taint phase (G7.HANDLERVA: the event name, its
                -- payload, OnUpdate's elapsed — unknown host values, never a whole answer of nothing). Its errors go
                -- to this caller's port: the client's dispatch catches them in truth, but the core's `call` raises
                -- into the calling function, and a fresh port would disagree with the dumped instruction — the
                -- over-approximation is the sound side. Whatever the receiver is: a tree method of that name is
                -- called as well (its callee flow), and the extra call only adds
                local hf = G7.handlerform(file, txt(f:field('method')[1]))
                local hp = hf and aps[1 + hf.handler_arg]
                if hp then
                    G7.HANDLERCALLS = G7.HANDLERCALLS + 1
                    G7.mu(function ()
                        local va, hr = new(), new()
                        G7.HANDLERVA[#G7.HANDLERVA + 1] = va
                        local hargs = { recvp, va }
                        hargs.spread = 2
                        G7.ins({ 'call', { hr }, hp, { recvp, va, spread = 2 } }, 'contract:host-handlers')
                        callc(hp, hargs, hr, nil, curerr())
                        -- (and the handler goes into its script's SLOT, where a handler read finds it, CART-1962)
                        if hf.name_arg then
                            local nm = argn[hf.name_arg]
                            local key = nm and nm:type() == 'string' and strval(nm) or '[]'
                            local sp = G7.scriptslots()
                            storec(sp, key, hp)
                            G7.ins({ 'store', sp, key, hp })
                        end
                    end)
                end
                -- (a handler READ — frame:GetScript("OnShow") — returns what the slot holds: every handler registered under
                -- the name, on any frame; `[]` too for a name that is not a literal, CART-1962)
                local hr = G7.handlerread(file, txt(f:field('method')[1]))
                if hr and resl[1] then
                    G7.mu(function ()
                        local nm = argn[hr.name_arg]
                        local key = nm and nm:type() == 'string' and strval(nm) or '[]'
                        local sp = G7.scriptslots()
                        edge(field(sp, key), resl[1])
                        G7.ins({ 'load', resl[1], sp, key })
                    end)
                end
            end
            -- ★ debug.sethook([thread,] hook, mask [, count]) (CART-1949, flowpath FLOW-0049): the VM calls the hook at the
            -- masked events of that thread with the event name ("call", "return", "line", "count") and, for a line event,
            -- the line — a number (type:number since CART-1901/2019). No tree code calls it, and it had been called by
            -- nothing. Flow-insensitively the VM's call is a call HERE: `call [hr] h [ev, line]`, tagged `host:sethook` (and
            -- `:<mask>` for a literal mask) for flowpath; it raises into this function, as the core's call does — and,
            -- after the solve, into every function and pcall, wherever the hook may fire (CART-2019). The hook
            -- is the argument before the first string-literal mask; with no literal mask both candidates are called (a
            -- thread or a non-function among them runs nothing)
            if argn[1] and (fname == 'debug.sethook' or isbuiltin('debug.sethook')) then
                local _, gd = lookup('debug')
                if gd or fname ~= 'debug.sethook' then
                    -- (the native's model, CART-2013, is for a call this text rule did not recognise: not again here)
                    for _, r in ipairs(resl) do G7.TEXTH[r] = true end
                    local function lit(x) return x and x:type() == 'string' end
                    local hs = lit(argn[2]) and { 1 } or lit(argn[3]) and { 2 } or { 1, 2 }
                    local mn = argn[hs[1] + 1]
                    local mc = #hs == 1 and mn and mn:field('content')[1]
                    local tag = 'host:sethook' .. (mc and (':' .. txt(mc)) or '')
                    for _, j in ipairs(hs) do
                        local hp = aps[j]
                        if hp then
                            -- (the event name, and for a line event the LINE: a number — lua5.1, LuaJIT, 5.4, CART-2019)
                            local ev, ln = new(), new()
                            addobj(ev, STR); addobj(ln, typeobj('number'))
                            G7.mu(function ()
                                local hr = new()
                                G7.ins({ 'call', { hr }, hp, { ev, ln } }, tag)
                                callc(hp, { ev, ln }, hr, nil, curerr())
                            end)
                            G7.HOOKFNS[#G7.HOOKFNS + 1] = hp; G7.ANYHOOK = true
                        end
                    end
                end
            end
            if to and CTXFNS and CTXFNS[to] and not clone then
                if not callee and f then expr(f) end -- (the callee expression is still walked: a call inside it)
                ctx_direct[#ctx_direct + 1] = { to, aps, resl, curerr() } -- (what it raises, the caller raises: CART-1841)
                return want and resl or res
            end
            -- ★ THE NAME JOIN IS NOT AN INPUT (CART-1689 / 1691 / 1692, the user's direction CART-1714 / 1715): a call the
            -- join resolved (c.to) took its callee from the join and skipped the callee expression's flow — an inferred
            -- unique-name edge was wrong in 218 of 2,553 observed pairs, a local defined in both branches of an if and
            -- a module field another module reassigns reached functions the claim did not name. The callee is the
            -- expression's flow, as for any call. (Not even as a HEDGE: where the flow reaches nothing, the join's pick
            -- was mostly spelling — `c:named()` on a tree-sitter node "resolved" to Band:named — and tainting what such
            -- calls are handed cost 55 of 83 whole RIGHT answers on the runtime oracle. Nor does a member of EXT become
            -- EXT — semantically right, but EXT reaches every function handed to unknown code, and through its members
            -- 427 typed / string answers went unknown: a call on unknown code's value runs nothing, THE CONTRACT)
            -- (a builtin whose RESULT the solve models itself — select's arguments, unpack's and table.remove's elements:
            -- the signature's declared type is no part of it. table.remove's `any` had been a FIXED host value: the
            -- removed element was lost, a wrong exact under a certified dump, CART-1790)
            do -- (the call's TEXT names a builtin and its root is the global: its own path runs — the native skips it)
                local own, mm0 = fname:match('^(.+)%.([%w_]+)$')
                local k0 = own and (own .. '#' .. mm0) or fname
                if G7.NATOBJ[k0] then
                    local _, g0 = lookup(fname:match('^[%a_][%w_]*') or fname)
                    -- (the DEBUG mutators have no path of their own: by name their model runs too, CART-1803)
                    if g0 and not G7.NAMEDRUN[k0] then for _, r in ipairs(resl) do G7.TEXTH[r] = true end end
                    -- (a builtin with NO MODEL, by name: what it does with its arguments is unknown to the solve, and Lua's
                    -- own index their table arguments through __index — os.time reads t.year …, and a handler h(t, k) runs.
                    -- So each argument is INDEXED BY A KEY IT DOES NOT HOLD (G7.MISSK): a load whose raw miss runs the
                    -- __index chain — a handler h(t, k), a prototype table's own chain — as at `t.k`, and a load in the IR.
                    -- What is read is the builtin's (os.time's numbers): only the handlers' effects are the caller's. It
                    -- had run nothing, CART-2007. Only __index: the other metamethods a builtin may run are not claimed)
                    if g0 and not G7.NATMODEL[k0] then for _, ap in ipairs(aps) do field(ap, G7.MISSK) end end
                    -- (an UPVALUE call by name is translated by the dump into copies over the functions the solution
                    -- lists — G7.UPVCALLS, CART-1813; a FRAME call (setlocal / getlocal) into copies over the frame's locals
                    -- the solve's frame_locals names — G7.LOCCALLS, CART-1956: it had stayed the gap debug-local)
                    -- (both recorded by the model since CART-2018, by name and through an alias alike)
                    if g0 and G7.UPVGAP[k0] and G7.UPVGAP[k0] ~= 'debug-upvalue' and G7.UPVGAP[k0] ~= 'debug-local' then G7.gap(G7.UPVGAP[k0], aps) end
                    -- (setlocal / getlocal by name: the frame its level names — a literal 1 is the calling function)
                    -- (debug.setfenv by NAME ran nothing: it sets f's environment as setfenv does, CART-1813)
                    -- (debug.setmetatable: its model records the call for the dump, by name and by value — CART-1957 / 2017)
                    if g0 and k0 == 'debug#setfenv' and aps[1] and aps[2] then
                        edge(aps[2], G7.FENVP)
                        G7.FENV[#G7.FENV + 1] = { port = aps[1], env = aps[2] }
                        G7.SETFENVS[#G7.SETFENVS + 1] = { fn = G7.cur(), port = aps[1] }
                    end
                    if g0 and G7.UPVGAP[k0] == 'debug-local' then
                        local a1 = argn[1]
                        G7.DBGCTX[resl[1]] = { fn = fnstack[#fnstack] and fnstack[#fnstack].id or ('chunk:' .. file),
                            lvl = a1 and a1:type() == 'number' and tonumber(txt(a1)) or nil, nargs = #argn }
                    end
                end
            end
            local ires = (fname == 'select' and #aps >= 2) or ((fname == 'unpack' or fname == 'table.unpack' or fname == 'table.remove') and aps[1] and true)
                or (aps[1] and isbuiltin('assert')) -- (its model runs by name: G7.NAMEDRUN, CART-2006)
                or ((fname == 'table.foreach' or fname == 'table.foreachi') and aps[2] and true)
                -- (debug.setmetatable: its result is the version's — the signature's generic `T`, the target, is 5.2+'s
                -- alone, CART-2031)
                or (aps[1] and ((fname == 'debug.setmetatable' and select(2, lookup('debug'))) or isbuiltin('debug.setmetatable')))
                -- (os.date: its literal format decides, CART-2030 — not its `string|osdate` union's parts, CART-2035)
                or ((fname == 'os.date' and select(2, lookup('os'))) or isbuiltin('os.date'))
                -- (debug.getinfo: CART-2016's fresh table, its scalar fields its own — not the signature's host
                -- type:debuginfo beside it, which a store `i.func = A` hit as a host-store failure, CART-2022)
                or ((fname == 'debug.getinfo' and select(2, lookup('debug'))) or isbuiltin('debug.getinfo'))
            if ires then for _, r in ipairs(resl) do G7.IRES[r] = true end end -- (and not the callee's declared type: bindcall)
            -- ★ ONLY THE LIBRARY'S OWN NAME IS ITS SIGNATURE (CART-2048): the key is the callee's SPELLING, and module-meta
            -- signatures are keyed by the meta file's LOCAL table (jit.util's `util#funcinfo`, string.buffer's `buffer#new`,
            -- jit.profile's `profile#start`) — so a tree's own `local util = {}; util.funcinfo()` took LuaJIT's declared
            -- return (since CART-2035 its union's parts), and `local buffer = {}; buffer.new()` a type:string.buffer. The
            -- root must be the GLOBAL — unshadowed, or a local declared from it (`local vim = vim`, G7.GALIAS)
            if f and f:type() ~= 'method_index_expression' and G7.sigroot(fname, lookup) then
                local owner, mm = fname:match('^(.+)%.([%w_]+)$')
                local key = owner and (owner .. '#' .. mm) or fname
                local hm = G7.hostmodel(key)
                local hsum = G7.HOSTSUM and G7.HOSTSUM[key]
                if hsum then
                    -- (a SUMMARIZED host function: its summary applied here as edges, CART-1786 — WITH the signature's
                    -- declared types, below: `vim.trim(x)` is `x:match(…)`, a string only where x is known to be one,
                    -- and the signature says string; without them 472 repo rows lost their answer)
                    G7.HOSTUSED[key] = true
                    G7.applysum(hsum, aps, resl, curerr())
                end
                if hm and not hsum then
                    -- (a MODELLED host function runs its model: what it returns, creates, writes, calls — CART-1785. A
                    -- library function's body is one allocation site for every caller, so `vim.split`'s result table
                    -- merges every call's; experiment `host-inst` instances a small closed model function per call
                    -- site (the callee expression's own call binds the same) — measured costly, see EXPERIMENTS)
                    G7.HOSTUSED[key] = true
                    hsite = INST == 0 and G7.EXP['host-inst'] and res or nil
                    callc(hm, aps, want and resl or res, hsite, curerr())
                end
                if not hm and not ires then
                    for k, r in ipairs(resl) do
                        local gi, gf = genarg(key, k)
                        if gi and gf == '...' then for j = gi, #aps do edge(aps[j], r) end
                        elseif gi then if aps[gi] then edge(gf and field(aps[gi], gf) or aps[gi], r) end
                        else
                            local rt = retk(key, k)
                            -- (a generic no parameter binds — `table.foreach`'s T, its callback's result — is no type: `any`,
                            -- tainted where arguments are passed, CART-1790's rule. As a fixed `type:T` it had sat in 402
                            -- variables of the self tree, CART-1830)
                            if rt and rt:match('^[A-Z]%d?$') then rt = 'any' end
                            local gl = rt and G7.genlist(key, rt)
                            if gl then G7.applylist(gl, aps, r, key)
                            elseif rt then
                                local ro = G7.retobj(rt, r, key, aps)
                                if ro then addobj(r, ro) end
                            else -- (a union: each part, CART-2035 — a generic part its argument where it binds)
                                for _, pt in ipairs(G7.retparts(key, k) or NOTHING) do
                                    local bi, bf = nil, nil
                                    if pt:match('^[A-Z]%d?$') then bi, bf = G7.genbind(key, pt); if not bi then pt = 'any' end end
                                    if bi and bf == '...' then for j = bi, #aps do edge(aps[j], r) end
                                    elseif bi then if aps[bi] then edge(bf and field(aps[bi], bf) or aps[bi], r) end
                                    else
                                        local ro = G7.retobj(pt, r, key, aps)
                                        if ro then addobj(r, ro) end
                                    end
                                end
                            end
                        end
                    end
                end
            end
            -- (CART-1708: tree code a BUILTIN runs. A function value handed to a call that is no resolved tree function
            -- may be called by it — its errors pass through to this caller. tostring runs __tostring and returns its
            -- result (5.1: any value); print and string.format run it on their arguments; table.sort compares the
            -- elements — its comparator or their __lt. (string.gsub's replacement runs in its MODEL — by name too, CART-2007:
            -- a function is called with every capture, a string or a number; a table is indexed by one)
            for _, ap in ipairs(aps) do
                local ce = curerr()
                do
                    local AREC = G7.AREC
                    local i = #AREC + 1
                    AREC[i], AREC[i + 1] = ce, i
                    local t = ARGERR[ap]
                    if t then AREC[i + 1] = AREC[t + 1]; AREC[t + 1] = i end
                    ARGERR[ap] = i
                end
                for o in each(ap) do local fpp = fnports[o]; if fpp and fpp.err then edge(fpp.err, ce) end end
            end
            if fname == 'tostring' and aps[1] then metacall(aps[1], '__tostring', { aps[1] }, res, curerr()) end
            -- (select(n, …) returns arguments past the first; unpack(t) a table's elements, CART-1707)
            if fname == 'select' and #aps >= 2 then for _, r in ipairs(resl) do for j = 2, #aps do edge(aps[j], r) end end end
            if (fname == 'unpack' or fname == 'table.unpack') and aps[1] then
                local el = field(aps[1], '[]')
                for _, r in ipairs(resl) do edge(el, r) end
            end
            -- ★ METAMETHODS 5.2+ BUILTINS RUN (CART-2014; lua5.1 / LuaJIT run none, lua5.2 / 5.4 checked): unpack,
            -- table.concat / insert / remove take the table's length through __len (5.2+); math.max / min compare through
            -- __lt (5.3+) and return the winning ARGUMENT itself — a table among them too. By name; they had run nothing
            if G7.since(52) and aps[1] and (fname == 'unpack' or fname == 'table.unpack' or fname == 'table.concat'
                    or fname == 'table.insert' or fname == 'table.remove' or fname == 'table.sort') then -- (sort: lua5.2 checked, CART-2012)
                metacall(aps[1], '__len', { aps[1], aps[1] }, new(), curerr())
            end
            if G7.since(53) and (fname == 'math.max' or fname == 'math.min') and #aps >= 2 then
                for i = 1, #aps do
                    -- (either operand's __lt, as a comparison's: the core's `op __lt` looks in both)
                    for j = 1, #aps do
                        if i ~= j then
                            local hr = new()
                            metacall(aps[i], '__lt', { aps[i], aps[j] }, hr, curerr())
                            metacall(aps[j], '__lt', { aps[i], aps[j] }, hr, curerr())
                        end
                    end
                    filter(aps[i], resl[1], function (o) local tn = TNAME[o]; return tn ~= 'number' and tn ~= 'integer' end)
                end
            end
            -- (table.remove(t [, pos]) returns an element of t — its array cells; its shifts move t's own values within
            -- t and the last store is nil: no set changes. 5.1 / LuaJIT are raw, CART-1790)
            if fname == 'table.remove' and aps[1] then edge(field(aps[1], '[]'), resl[1]) end
            -- (debug.traceback([co,] msg [, level]) returns a msg that is no string and no number UNCHANGED — lua5.1,
            -- LuaJIT and 5.4 alike (a number becomes the traceback's text): an error object passes through
            -- `xpcall(f, debug.traceback)`, and the signature's `string` is the string case only. The message is the
            -- 1st argument, or the 2nd after a thread; a level is a number, never passed. By its text with `debug` the
            -- global, or a local alias of it. CART-2005)
            -- ★ debug.getinfo(...) IS A FRESH TABLE (CART-2016, flowpath FLOW-0049): its `func` is the function the call
            -- names — a literal level 1: the CALLING function, its own closure (the dump's `self`); a function argument:
            -- itself; any other level, or an argument that may be one: any function (the dump's gap debug-getinfo, decided
            -- after the solve) — and `activelines` a table. Its SCALAR fields (source, currentline …) are the table's own,
            -- from the profile's debuginfo class (G7.recscalars) — the signature's host type:debuginfo is no longer added
            -- beside it (ires): a program's store into the result, `i.func = A`, hit that host object and failed the
            -- dump's host-store check (CART-2022). `func` had held nothing: g() == g's own getinfo read empty
            if (fname == 'debug.getinfo' and select(2, lookup('debug'))) or isbuiltin('debug.getinfo') then
                local tp = new()
                local to = newobj('getinfo:' .. key_of(n))
                addobj(tp, to)
                edge(tp, resl[1])
                local al = new(); addobj(al, newobj('getinfo-lines:' .. key_of(n))); edge(al, ofp(to, 'activelines'))
                -- (the forms: ([thread,] level | f [, what]). A literal `what` without "f" leaves `func` nil — lua5.1, LuaJIT
                -- and 5.4: getinfo(2, "S").func is nil — no flow and no gap; the THREAD form names a frame of that
                -- coroutine: any function)
                local function numlit(x) return x and x:type() == 'number' and tonumber(txt(x)) or nil end
                -- (a string literal's VALUE, escapes decoded — `'\102'` is "f": read as source text it had no f, and func
                -- was dropped with no gap, CART-2024. Evaluated as the literal it is, in an empty environment)
                local function strlit(x) return x and x:type() == 'string' and strval(x) or nil end
                local a1, top0 = argn[1], fnstack[#fnstack]
                local thr = a1 and not numlit(a1) and numlit(argn[2]) ~= nil
                local what = strlit(argn[thr and 3 or 2])
                -- (a STRING level is a level: Lua coerces '2' — a literal numeric string is that level, CART-2024; any
                -- other string raises — no func)
                local slv = not thr and strlit(a1)
                local lvl = not thr and (numlit(a1) or (slv and tonumber(slv))) or nil
                local fport = ofp(to, 'func')
                -- (its SCALAR fields — unless a literal `what` asks only for `f` / `L`, which fill func and activelines
                -- alone: `pairs(debug.getinfo(1, 'f'))` meets no source string, flowpath's g9 / x12, CART-2022)
                if not (what and not what:find('[^fL]')) then G7.recscalars(tp, 'debuginfo') end
                if what and not what:find('f', 1, true) then -- (no `func` field)
                elseif slv and not lvl then -- (a non-numeric string: getinfo raises)
                elseif thr then
                    G7.GETINFOS[#G7.GETINFOS + 1] = { fn = G7.REC and G7.W and G7.cur() or nil, func = fport, obj = to, any = true }
                elseif lvl == 1 and top0 and top0.obj then
                    local sp = top0.dself
                    if not sp then sp = new() end
                    -- (the closure in its own `self` — the dump exports self as its closure sites: no instruction for it)
                    if G7.M then G7.M = G7.M + 1; addobj(sp, top0.obj); G7.M = G7.M - 1 else addobj(sp, top0.obj) end
                    edge(sp, fport)
                elseif lvl == nil and aps[1] then
                    edge(aps[1], fport)
                    G7.GETINFOS[#G7.GETINFOS + 1] = { fn = G7.REC and G7.W and G7.cur() or nil, arg = aps[1], func = fport, obj = to }
                else
                    G7.GETINFOS[#G7.GETINFOS + 1] = { fn = G7.REC and G7.W and G7.cur() or nil, func = fport, obj = to, any = true }
                end
            end
            -- ★ os.date's "*t" / "!*t" IS A FRESH TABLE (CART-2030, flowpath FLOW-0183's b08): the signature returns
            -- `string|osdate`, a union the signature path types as NOTHING — `P = os.date('*t'); P.k = A; P.k` read
            -- nothing, untainted, and every date string held nothing too. By the literal format: "*t" / "!*t" an ordinary
            -- table of its own per call, its fields the profile's osdate class's scalar types; any other literal, or none
            -- ("%c"), a string; a format that is no literal (or an escape whose value is the version's) both
            if (fname == 'os.date' and select(2, lookup('os'))) or isbuiltin('os.date') then
                local a1 = argn[1]
                local fmt = a1 and a1:type() == 'string' and strval(a1) or nil
                local lit = not a1 or fmt ~= nil
                local tbl = not lit or fmt == '*t' or fmt == '!*t'
                if not (lit and tbl) then addobj(resl[1], typeobj('string')) end
                if tbl then G7.osdate(resl[1], key_of(n)) end
            end
            if (fname == 'debug.traceback' and select(2, lookup('debug'))) or isbuiltin('debug.traceback') then
                for j = 1, math.min(2, #aps) do filter(aps[j], resl[1], G7.tbpass) end
            end
            if fname == 'print' or fname == 'string.format' then
                for _, ap in ipairs(aps) do metacall(ap, '__tostring', { ap }, new(), curerr()) end
            end
            -- ★ 5.1 – 5.3 PRINT CALLS THE GLOBAL tostring (CART-2031, flowpath FLOW-0184's l17 / l19 / l24): each argument
            -- goes through the value `tostring` holds when print runs — lua5.1, LuaJIT and lua5.2 checked (5.3's
            -- source too); 5.4 calls luaL_tolstring. A closure assigned to tostring ran with no call and no edge. Under
            -- an unstated version (every version's behaviour) or a stated one before 5.4. The dump: the global's load
            -- and a `call` of it per argument; the solve calls what it holds but the STOCK tostring — the `op __tostring`
            -- above is its behaviour, and a call of the native in a dump is a lost one that taints every print
            if fname == 'print' and aps[1] and not (G7.LUAVSTATED and G7.LUAVER >= 54) then
                local tp, fp = G7.gload('tostring'), new()
                filter(tp, fp, function (o) return G7.NATIVE[o] ~= 'tostring' end)
                for _, ap in ipairs(aps) do
                    local r = new()
                    if G7.M == 0 then G7.ins({ 'call', { r }, tp, { ap } }) end
                    G7.mu(function () callc(fp, { ap }, r, nil, curerr()) end)
                end
            end
            if fname == 'table.sort' and aps[1] then
                local el = field(aps[1], '[]')
                if aps[2] then callc(aps[2], { el, el }, new(), nil, curerr())
                else metacall(el, '__lt', { el, el }, new(), curerr()) end
            end
            if not callee and f then callee = expr(f) end
            -- (a summary solve's call sites, by enclosing function: what the summarized function reaches, CART-1786)
            if G7.PH and callee and not clone then
                local top0 = fnstack[#fnstack]
                -- (a callee rooted in a GLOBAL — `vim.deprecate`, `error` — is a function the file may not hold; one
                -- rooted in a local holds what the closed solve gives it, and empty is nothing)
                local root0 = type(fname) == 'string' and fname:match('^[%a_][%w_]*')
                local isg = false
                if root0 then local _, g0 = lookup(root0); isg = g0 and true or false end
                G7.PHSITES[#G7.PHSITES + 1] = { fn = top0 and top0.id, callee = callee, name = isg and fname or nil, res = res, method = recvp ~= nil }
            end
            if G7.CALLP and c and not clone and callee then G7.CALLP[c] = callee end
            if PTAG and not clone and callee and not recvp then puse(callee, 'call') end
            if callee then
                -- (opts.dump: the call instruction this call record's ANSWER is about, CART-1725 — stamped by the recording callc)
                if G7.REC and c and not clone then G7.NEXTC = c end
                -- (the literal arguments, by position: a value-keyed instance's key, opts.litkeys)
                local vl
                if G7.LITKEYS then
                    local off = recvp and 1 or 0
                    for j, a in ipairs(argn) do
                        local sv
                        if a:type() == 'string' then sv = strval(a)
                        elseif a:type() == 'identifier' then local p = lookup(txt(a)); sv = p and G7.CONSTK[p] end
                        if sv then vl = vl or {}; vl[j + off] = sv end
                    end
                end
                -- (experiment `callsite`: the call's own instance of a small closed function, keyed by its result port;
                -- inside an instance no call instances again — a recursive call binds the original)
                local site = vl and { vlits = vl } or nil
                if not site and G7.EXP.callsite and INST == 0 then site = res end
                if not site and hsite then site = hsite end
                if G7.REC and G7.W then -- (the function a call's results belong to: a model's inlined IR goes there, CART-1794)
                    local rr = want and resl or res
                    for _, r in ipairs(type(rr) == 'table' and rr or { rr }) do G7.RESFN[r] = G7.cur() end
                end
                callc(callee, aps, want and resl or res, site, curerr())
                G7.NEXTC = nil
                -- (calling a TABLE runs its metatable's __call with the table first, CART-1701)
                local ma = { callee }
                for _, ap in ipairs(aps) do ma[#ma + 1] = ap end
                local vm
                if vl then vm = {}; for j, sv in pairs(vl) do vm[j + 1] = sv end end
                metacall(callee, '__call', ma, want and resl or res, curerr(), vm and { vlits = vm } or (type(site) == 'number' and site or nil))
            end
            return want and resl or res
        end
        -- an expression LIST's values: a call LAST in it supplies all the values still wanted (Lua truncates a call
        -- anywhere else to one)
        local function exprs(el, want, rest)
            local restlast -- (-> vals, true when the last value is a call's REST port: it holds every further value)
            local xs = {}
            for _, x in tsutil.inamed, el or EMPTY_NODE, -1 do xs[#xs + 1] = x end
            local vals = {}
            for i, x in ipairs(xs) do
                if i == #xs and (want > #xs or rest) and x:type() == 'function_call' then
                    G7.WANTREST = rest -- (`return f()`: every value forwarded, CART-1948)
                    local l = callv(x, math.max(want - #xs + 1, 1))
                    if rest and type(l) == 'table' and l.rest then restlast = true end
                    if type(l) == 'table' then for _, r in ipairs(l) do vals[#vals + 1] = r end else vals[#vals + 1] = l end
                elseif i == #xs and want > #xs and x:type() == 'vararg_expression' then
                    local v, pos = expr(x) -- (`local a, b = ...`: every value still wanted is a vararg)
                    -- (a chunk whose loader is declared: each its own position, past them nil, CART-1822)
                    if not fnstack[#fnstack] and not G7.HOSTWALK then v, pos = G7.chunkva(file) end
                    for k = i, want do vals[#vals + 1] = pos and (pos[k - i + 1] or new()) or v end
                elseif x:type() == 'vararg_expression' and not fnstack[#fnstack] and not G7.HOSTWALK
                    and select(2, G7.chunkva(file)) then -- (`local a = ...`: the first value alone)
                    local _, pos = G7.chunkva(file)
                    vals[#vals + 1] = pos[1] or new()
                else vals[#vals + 1] = expr(x) end
            end
            return vals, restlast
        end
        -- (a global READ loads through _G, into the reading function's own port — an identifier's, and what a builtin
        -- reads by name: 5.1's print reads the global tostring, CART-2031)
        function G7.gload(nm)
            local gid = fnstack[#fnstack] and fnstack[#fnstack].id or G7.CHUNK
            if not gid then return G7.gread(nm) end
            local m = G7.GR[gid]
            if not m then m = {}; G7.GR[gid] = m end
            local q = m[nm]
            -- (envk: a load through the function's environment port — non-strict, so a plain environment table is read
            -- whole; on _G the load is strict as the identifier read always was, flowtype's load rule)
            if not q and G7.ENVK and not G7.HOSTWALK then q = field(G7.envport(gid), nm); m[nm] = q end
            if not q then q = new(); edge(G7.gread(nm), q); m[nm] = q end
            -- (`arg` in a vararg function is PUC 5.1's arg table when the function never names `...` — read here as
            -- a global; the dump decides it once the whole body is walked, CART-1924)
            if nm == 'arg' and fnstack[#fnstack] and fnstack[#fnstack].vararg then
                local f = fnstack[#fnstack]
                f.argreads = f.argreads or {}
                f.argreads[#f.argreads + 1] = q
            end
            return q
        end
        expr = function (n)
            local t = n:type()
            if t == 'identifier' then
                local nm = txt(n)
                local p, glob = lookup(nm)
                -- (5.2+: a free `_ENV` is the chunk's environment, the globals table — it had read `_G._ENV`, so
                -- `serpent.dump(_ENV)` dumped nothing; a file that rebinds it is gapped above, CART-2061)
                if glob and nm == '_ENV' and G7.LUAVSTATED and G7.LUAVER >= 52 then local q = new(); edge(G7.GPORT, q); return q end
                if glob then return G7.gload(nm) end
                return p
            end
            -- (a file CHUNK's `...` is what its host passes, CART-1822: one port per file, tainted below as a lost
            -- caller's arguments are — it was a fresh empty port per use, so `local _, ns = ...; ns.f()` read whole)
            if t == 'vararg_expression' then
                local f = fnstack[#fnstack]
                if f then f.dots = true; return f.vararg end -- (dots: it NAMES `...` — no 5.1 `arg` table, CART-1924)
                if G7.HOSTWALK then return new() end
                return (G7.chunkva(file))
            end
            if t == 'dot_index_expression' then
                -- (refl-nocap: `package.loaded` used as a VALUE — not under a literal key or a field name — makes this file a
                -- reflecting one)
                if G7.PORTFILE and G7.ispkgloaded(n, lookup, txt) then
                    local par = n:parent()
                    local pt = par and par:type()
                    local lit = false
                    if pt == 'dot_index_expression' and par:field('table')[1] == n then lit = true
                    elseif pt == 'bracket_index_expression' and par:field('table')[1] == n then
                        local kf = par:field('field')[1]
                        lit = kf and kf:type() == 'string' or false
                    end
                    if not lit then G7.REFLFILE[file] = true end
                end
                local base = expr(n:field('table')[1])
                local fnode = n:field('field')[1] -- (each n:field() call allocates a table and a node: asked once)
                local fname_ = txt(fnode)
                local p = field(base, fname_)
                acc('read', fnode, fname_, base)
                -- ★ A PROFILE FUNCTION AS A VALUE (CART-1643): `pcall(vim.treesitter.get_string_parser, src, lang)` —
                -- 65 of lua/cartograph's tree-sitter entry points — passes the function, and a load off the global
                -- `vim` holds nothing: no parser, no tree, no node anywhere downstream. A dotted reference rooted at a
                -- GLOBAL that names a profile signature holds its function TYPE, `fun(): R1, R2`
                local ft = funtype(txt(n), n)
                if ft then addobj(p, ft) end
                return p
            end
            if t == 'bracket_index_expression' then
                local base = expr(n:field('table')[1])
                local knode = n:field('field')[1]
                if G7.KBASE then G7.KBASE[n:id()] = base end -- (a keyed copy's source, read again by assign: not walked twice)
                acc_key('read', knode, base, n)
                -- (a COMPUTED key is walked — a call in it, `t[make_key(x)]`, had gone unanalysed — and its port goes to the
                -- dump's loadDyn, CART-1739)
                local kname = keyname(knode)
                if kname == '[]' and knode then G7.NEXTK = expr(knode) end
                if kname ~= '[]' and kname ~= '#' and G7.MODFILE and G7.MODFILE[kname] and G7.ispkgloaded(n:field('table')[1], lookup, txt) then G7.pkgmodule(kname) end
                if not G7.XARR then return field(base, kname) end
                local xl = G7.XLOC; G7.XLOC = key_of(n) -- (a dynamic _G[k] read's site, for its arrival of a host global, CART-1867)
                local r = field(base, kname)
                G7.XLOC = xl
                return r
            end
            if t == 'parenthesized_expression' then return expr(n:named_child(0)) end
            if t == 'string' then local p = new(); addobj(p, STR); G7.LITV[p] = strval(n); return p end -- (its text: CART-1820)
            -- ★ A NUMBER OR A BOOLEAN IS A VALUE TOO (CART-1901, flowpath FLOW-0126): a number / true / false literal holds its
            -- type object, as a string literal holds STR — it had been an EMPTY port, so "a scalar the solve does not track"
            -- read as "nothing flows here" (on WoW w3, 59 of 68 top-level number writes and 22 of 24 boolean ones read
            -- empty) and {string, number} counted as one type. nil stays empty: absence
            if t == 'number' then local p = new(); addobj(p, typeobj('number')); return p end
            if t == 'true' or t == 'false' then local p = new(); addobj(p, typeobj('boolean')); return p end
            if t == 'function_call' then return callv(n) end
            if t == 'function_definition' then return func(n) end
            if t == 'table_constructor' then
                local p = new()
                local o = newobj('tbl:' .. key_of(n))
                addobj(p, o)
                local npos = 0
                -- (the LAST field, when it is a positional CALL, stores EVERY value the call returns at n, n+1, … — Lua's
                -- multires rule for a constructor's last field; one shared cell `#` takes them all: its MULTI result ports
                -- and the rest port that collects the values past them. `{ f() }` had stored f's first value only, so
                -- t[5] read A where Lua gives E, CART-2004. Not `{ (f()) }` — a parenthesized_expression — nor a call
                -- in any other position: one value each)
                local lastf
                for _, fl in tsutil.inext, n, -1 do if fl:type() == 'field' then lastf = fl end end
                for _, fl in tsutil.inext, n, -1 do
                    if fl:type() == 'field' then
                        local k, v = fl:field('name')[1], fl:field('value')[1]
                        if v and not k then npos = npos + 1; acc('pos', v, tostring(npos), nil, o) end
                        if v then
                            -- (`[a] = v` gives the same `name` node as `a = v`, an identifier: the bracket in the field's own
                            -- text tells the COMPUTED key, whose value is the key — `{ [a] = true }` was field "a", and
                            -- pairs never yielded a: a whole exact the run falsifies, CART-1767)
                            local named = k and k:type() == 'identifier' and not txt(fl):match('^%s*%[')
                            local key = named and txt(k) or keyname(k)
                            if named then acc('key', k, key, nil, o) elseif k then acc_key('key', k, nil); if ACC and ACC[#ACC] and ACC[#ACC].sr == select(1, k:range()) then ACC[#ACC].obj = o end end
                            -- (a COMPUTED key `[e] = v` is walked — Lua evaluates it before the value — and it is the field's
                            -- key: the dump's storeDyn names it, and its VALUES enter the key set. A string stood there for
                            -- every key, though `[severity.ERROR] = …` keys by a number, CART-1739's residue)
                            -- (ANY non-literal bracket key is evaluated: `[o + 1]` reads as the array cell `#`, yet its
                            -- operator runs — o's __add — and its VALUE is the key: the key set gets it. `{ [o + 1] = true }`
                            -- had run nothing, and pairs never yielded the key, CART-1770)
                            local bracket = k and not named
                            local kp = bracket and (key == '[]' or k:type() ~= 'string' and k:type() ~= 'number') and expr(k) or nil
                            local vl
                            if not k and fl == lastf and v:type() == 'function_call' then
                                G7.WANTREST = true
                                vl = callv(v, MULTI)
                                if type(vl) ~= 'table' then vl = { vl } end
                            end
                            local vp = vl and vl[1] or expr(v)
                            G7.NEXTK = key == '[]' and kp or nil
                            -- (a constructor's field is set RAW — no __newindex: the dump's storeRaw, FLOW-0090)
                            G7.RAWSTORE = true -- (a computed key too: the dump's storeRawDyn, CART-1771)
                            if vl then for _, x in ipairs(vl) do edge(x, ofp(o, key)) end else edge(vp, ofp(o, key)) end
                            G7.RAWSTORE = nil
                            G7.NEXTK = nil
                            if G7.EXP['strict-records'] and v:type() == 'table_constructor' and G7.MAPNAME[key] then for x in each(vp) do G7.MAPSITE[x] = true end end
                            if kp then edge(kp, ofp(o, '{k}'))
                            elseif k then local sp = new(); addobj(sp, k:type() == 'number' and typeobj('number') or STR); edge(sp, ofp(o, '{k}')) end
                        end
                    end
                end
                return p
            end
            if t == 'unary_expression' then
                local op = txt(n):match('^%s*([#%-]?)')
                local x = n:named_child(0)
                local xp = x and expr(x)
                if ACC and op == '#' and x then acc('array', x, nil, xp) end
                local res = new()
                -- (`#x` runs __len, `-x` __unm, with the operand twice — CART-1702)
                if xp and (op == '#' or op == '-') then local s0 = at(n); metacall(xp, op == '#' and '__len' or '__unm', { xp, xp }, res, curerr()); G7.WSITE = s0 end
                -- (and its own value, CART-1901: `#x` / `-x` / `~x` a number — beside a handler's result —, `not x` a boolean)
                if txt(n):match('^%s*not[%s%(]') then addobj(res, typeobj('boolean')) else addobj(res, typeobj('number')) end
                return res
            end
            if t == 'binary_expression' then
                local op, l, r, opn -- (one pass over the children: the operator token and both operands)
                for _, x in tsutil.inext, n, -1 do
                    if not x:named() then op = txt(x); opn = x elseif not l then l = x elseif not r then r = x end
                end
                local a, b = expr(l), expr(r)
                -- (`a and b` is a only where a is FALSY — nil or false: a table, a function, a string never is. Its left
                -- operand's objects never reach the result, but a boolean (false) may: `spec and spec.fn_types or D` had
                -- handed the spec MODULE itself to `types[p:type()]`, which read every field of every language's spec — a
                -- hub over CAP whose escape made 426 TSNode answers partial, CART-1792. `or` keeps both)
                -- (an OUTSIDE value — EXT — may be false or nil: it passes, CART-1792)
                -- (`(a and b) or c` is b where truthy, else c: the and's falsy part — a's — never reaches it, so the or
                -- takes b itself. Through the filter an ESCAPED a had tainted it: `s.label and extend(lbls, …) or lbls`
                -- made flow.lua's wire's lbls top, two refusals, CART-1813)
                if op == 'and' then
                    local r = new(); filter(a, r, function (o) return TNAME[o] == 'boolean' or o == G7.EXT or G7.XC[o] ~= nil end); edge(b, r); G7.ANDB[r] = b
                    if G7.REC and G7.W then G7.ANDF[#G7.ANDF + 1] = { a, r, G7.cur() } end -- (CART-1832: its left flow, emitted after the solve)
                    return r
                end
                if op == 'or' then local r = new(); edge(G7.ANDB[a] or a, r); edge(b, r); return r end
                local res = new()
                local mm = METAOP[op]
                -- (Lua 5.1 / LuaJIT — the dump's `ver 51`: a comparison runs a handler only when EVERY operand has one, and
                -- a literal nil / boolean / number has none — nor does a string for == / ~=, which consults __eq only for
                -- two tables or two userdata. `x == nil`, `n < 0` had run x's handler with the literal, CART-1802)
                -- (`==` / `~=` in every version; an ORDERING only under 5.1 / LuaJIT — 5.2+ runs either operand's __lt / __le,
                -- `t < 5` included: a profile declaring lua_version 5.2+ keeps those handlers, FLOW-01 on CART-1802)
                if CMPOP[op] and (op == '==' or op == '~=' or not G7.LUA52) then
                    local function lit(x) local ty = x and x:type(); return ty == 'nil' or ty == 'true' or ty == 'false' or ty == 'number'
                        or ((op == '==' or op == '~=') and ty == 'string') end
                    if lit(l) or lit(r) then mm = nil end
                end
                if mm == '__eq' and not G7.LUA52 then
                    -- ★ __eq SEES ONLY TWO TABLES OR TWO USERDATA (CART-2023; 5.1, LuaJIT and 5.4 alike): a function, a
                    -- string, a number, a boolean or a thread is compared raw and is never handed to a handler. Passing the
                    -- operands whole handed flowpath h1's `getinfo(2, 'f').func == g` — func any function, unknown code's
                    -- __eq — the plain local g to unknown code: it escaped ("reached port …"). The IR keeps its operands;
                    -- the solve binds the handler to what Lua can pass it (G7.eqable). Under the dump's ver 51 only: there
                    -- flowpath's core runs a comparison handler only when EVERY operand is an object with one (Sem.lean
                    -- CmpRun); its 5.2+ reading runs any operand's handler with the operands whole, so a profile stating
                    -- 5.2+ keeps the whole binding — certifiable, the same over-approximation as the core's
                    local hr = new()
                    if G7.REC and G7.W and G7.M == 0 then G7.ins({ 'op', hr, { a, b }, mm }); G7.ins({ 'op', hr, { a, b }, mm }) end
                    local fa, fb = new(), new()
                    filter(a, fa, G7.eqable); filter(b, fb, G7.eqable)
                    local s0 = at(opn)
                    local ce = curerr()
                    G7.mu(function () metacall(fa, mm, { fa, fb }, hr, ce); metacall(fb, mm, { fa, fb }, hr, ce) end)
                    G7.WSITE = s0
                elseif mm then
                    local args = (op == '>' or op == '>=') and { b, a } or { a, b }
                    local hr = new()
                    local s0 = at(opn)
                    metacall(a, mm, args, hr, curerr())
                    metacall(b, mm, args, hr, curerr())
                    G7.WSITE = s0
                    -- (`a <= b` with no __le runs `not __lt(b, a)` — 5.1, LuaJIT, nvim, 5.4 with LUA_COMPAT_LT_LE — so the
                    -- swapped __lt runs too: `a >= b`, `not __lt(a, b)`. In the IR the same `op __lt` — CART-1798)
                    if op == '<=' or op == '>=' then
                        local sw = op == '<=' and { b, a } or { a, b }
                        metacall(a, '__lt', sw, hr, curerr())
                        metacall(b, '__lt', sw, hr, curerr())
                    end
                    if not CMPOP[op] then edge(hr, res) end -- (a comparison is a boolean whatever the handler returns)
                end
                if op == '..' then addobj(res, STR)
                -- (CART-1901: a comparison is a boolean; arithmetic and bitwise operators a number — beside a handler's result)
                elseif CMPOP[op] then addobj(res, typeobj('boolean'))
                elseif METAOP[op] then addobj(res, typeobj('number')) end
                return res
            end
            for _, x in tsutil.inamed, n, -1 do expr(x) end
            return new()
        end
        stmt = function (n)
            if G7.LOCP then G7.CURLOC = (clone and 'inst:' or '') .. file .. ':' .. (n:start() + 1) end
            local t = n:type()
            if t == 'variable_declaration' then
                local a = n:named_child(0)
                -- ★ A TO-BE-CLOSED VARIABLE IS NOT MODELLED (CART-1985, flowpath FLOW-0053): `local x <close> = v` calls
                -- `__close(v, err)` at every exit of the block, the error object on an error exit (flowpath CORE.md D31:
                -- the block as a pcall'd scope). The walk binds x and nothing more, so the handler's parameters held
                -- nothing and the dump certified that. The attribute is 5.4 syntax: the tree runs on 5.4 whatever the
                -- stated version, so the gap is unconditional
                do
                    -- (a declaration WITHOUT a value binds nil, which closes nothing)
                    local vl = a and a:type() == 'assignment_statement' and a:named_child(0)
                    if vl and vl:type() == 'variable_list' then
                        for _, at in ipairs(vl:field('attribute')) do
                            local id = at:named_child(0)
                            if id and txt(id) == 'close' then G7.gap('lua54-close', {}); break end
                        end
                    end
                end
                if a and a:type() == 'assignment_statement' then
                    local vl, el = a:named_child(0), a:named_child(1)
                    local vals = exprs(el, vl:named_child_count())
                    -- (each value that is a GLOBAL by name, resolved before any of these locals exists: `local h = h`)
                    local gnames = {}
                    for k, en in tsutil.inamed, el or EMPTY_NODE, -1 do
                        if en:type() == 'identifier' then local _, g = lookup(txt(en)); if g then gnames[k + 1] = txt(en) end end -- (k from 0)
                        -- (and a member of a GLOBAL table by name: `local yield = coroutine.yield`, CART-1993)
                        if en:type() == 'dot_index_expression' then
                            local tb, fd = en:field('table')[1], en:field('field')[1]
                            if tb and fd and tb:type() == 'identifier' then
                                local _, g = lookup(txt(tb)); if g then gnames[k + 1] = txt(tb) .. '.' .. txt(fd) end
                            end
                        end
                    end
                    -- (`local t = type(y)`: a type guard's alias, G7.typeguard — y resolved BEFORE t exists)
                    local talias
                    if vl:named_child_count() == 1 and el and el:named_child_count() == 1 and el:named_child(0):type() == 'function_call' then
                        local fc = el:named_child(0)
                        local f, args = fc:field('name')[1], fc:field('arguments')[1]
                        if f and f:type() == 'identifier' and txt(f) == 'type' and args and args:named_child_count() == 1
                            and args:named_child(0):type() == 'identifier' then -- (`local v = type(v)`: y is no longer v at the guard)
                            local _, tg = lookup('type')
                            local yp, yg = lookup(txt(args:named_child(0)))
                            if tg and yp and not yg then talias = { nm = txt(args:named_child(0)), y = yp } end
                        end
                    end
                    local i = 0
                    for _, v in tsutil.inamed, vl, -1 do
                        i = i + 1; local p = declare(txt(v)); if vals[i] then edge(vals[i], p) end
                        -- (declared from a GLOBAL by name: an alias, for a builtin called through it — CART-1991)
                        if gnames[i] then G7.GALIAS[p] = gnames[i] end
                        if el and el:named_child(i - 1) and el:named_child(i - 1):type() == 'table_constructor' then G7.TBLDECL[p] = true end
                        if talias and v:type() == 'identifier' then G7.TYPEALIAS[p] = talias end
                        if vals[i] and G7.LOADERP[vals[i]] and not G7.REASG[txt(v)] then G7.LOADNAME[p] = G7.LOADERP[vals[i]] end
                        G7.markmap(v, el and el:named_child(i - 1), vals[i])
                        local ev = G7.LITKEYS and el and el:named_child(i - 1)
                        if ev and ev:type() == 'string' and v:type() == 'identifier' and not G7.REASG[txt(v)] then
                            G7.CONSTK[p] = strval(ev)
                        end
                        -- (a local DECLARED from a parameter path is that path — an upper bound: a later assignment
                        -- to it is not checked here, the census marks it)
                        if PTAG and vals[i] and PTAG[vals[i]] then local tg = PTAG[vals[i]]; PTAG[p] = { fn = tg.fn, j = tg.j, path = tg.path, d = tg.d, via = 'local' } end
                    end
                elseif a then
                    if a:type() == 'identifier' then declare(txt(a)) end
                    for _, v in tsutil.inext, a, -1 do if v:type() == 'identifier' then declare(txt(v)) end end
                end
            elseif t == 'assignment_statement' then
                local vl, el = n:named_child(0), n:named_child(1)
                G7.KBASE = {}
                local vals = exprs(el, vl:named_child_count())
                local i = 0
                for _, v in tsutil.inamed, vl, -1 do
                    i = i + 1
                    if vals[i] then assign(v, vals[i], el and el:named_child(i - 1)) end
                    G7.markmap(v, el and el:named_child(i - 1), vals[i])
                end
                G7.KBASE = nil
            elseif t == 'function_declaration' then
                local nm = n:field('name')[1]
                local dfp = G7.declfn(n, src) -- (a ---@meta declaration: the host's function, EXT — CART-2044)
                if nm and txt(n):match('^local%s') then
                    local target = declare(txt(nm))
                    edge(dfp or func(n), target)
                else
                    local fp = dfp or func(n)
                    if nm then
                        if nm:type() == 'identifier' then gstore(txt(nm), fp, nm)
                        else
                            local o, last = nm:named_child(0), nm:named_child(nm:named_child_count() - 1)
                            if o and last then
                                local base = expr(o)
                                acc('write', last, txt(last), base)
                                storec(base, txt(last), fp)
                                -- (`function t.f() end` IS `t.f = function … end`: it runs t's __newindex like any store,
                                -- CART-1769 — the walk had skipped the handler, and its error)
                                local kp = new(); addobj(kp, STR)
                                local s0 = at(last)
                                metastore(base, txt(last), kp, fp, curerr())
                                G7.WSITE = s0
                                if G7.MSELF and not clone and not dfp and nm:type() == 'method_index_expression' then
                                    G7.MSELF[#G7.MSELF + 1] = { G7.LASTFP.params[1], base, G7.LASTFP.id }
                                end
                            end
                        end
                    end
                end
            elseif t == 'return_statement' then
                local el = n:named_child(0)
                local fp = fnstack[#fnstack]
                -- (each value to its position: `return i, c` — tsutil.inext's — the second is the node. A call last
                -- forwards its values: up to MULTI of them)
                local vals, restlast = exprs(el, fp and MULTI or 1, fp and true or nil)
                -- (a LAST value `...` spreads into every result from its position: the dump says so, CART-1924 — and a
                -- last CALL forwards all its values, CART-1948: its last result port spreads from its own position)
                if fp and el then
                    local list_ = el:type() == 'expression_list'
                    local nlast = list_ and el:named_child_count() or 1
                    local last = list_ and nlast > 0 and el:named_child(nlast - 1) or (not list_ and el)
                    local at = last and last:type() == 'vararg_expression' and nlast
                        or (restlast and #vals) or nil
                    if at and (not fp.retspread or at < fp.retspread) then fp.retspread = at end
                end
                for i, v in ipairs(vals) do
                    if fp and PTAG and not fp.inst then puse(v, 'ret', i) end
                    if fp then
                        local r = fp.rets[i]
                        if not r then r = fp.inst and new() or port('r:' .. fp.id .. ':' .. i); fp.rets[i] = r end
                        edge(v, r)
                    elseif i == 1 and not clone and G7.LOADWALK then
                        -- (a loaded chunk's function is what load returns, no export: CART-1796)
                        edge(v, port('mod:' .. file))
                    elseif i == 1 and not clone and G7.HOSTWALK then
                        -- (a host model's table is no export: open mode does not reach it, CART-1785)
                        edge(v, port('mod:' .. file)); G7.HOSTMODS[#G7.HOSTMODS + 1] = port('mod:' .. file)
                    elseif i == 1 and not clone then
                        edge(v, port('mod:' .. file)); modports[#modports + 1] = v
                    elseif i == 1 then clone.port = v
                    end
                end
            elseif t == 'for_statement' then
                scopes[#scopes + 1] = {}
                local cl = n:named_child(0)
                if cl and cl:type() == 'for_generic_clause' then
                    local vl, el = cl:named_child(0), cl:named_child(1)
                    local it = el and el:named_child_count() == 1 and el:named_child(0)
                    local vp, kp, trip
                    local fname_ipairs = false
                    local fname = it and it:type() == 'function_call' and it:field('name')[1] and txt(it:field('name')[1])
                    local a1 = fname and it:field('arguments')[1] and it:field('arguments')[1]:named_child(0)
                    if (fname == 'ipairs' or fname == 'pairs') and a1 then
                        fname_ipairs = fname == 'ipairs'
                        G7.L52ITER = nil
                        local tp = expr(a1)
                        acc(fname == 'ipairs' and 'array' or 'iterate', a1, nil, tp)
                        -- (ipairs walks the array part: `#` — a load of it also reads `[]`, the untyped keys)
                        -- (pairs without __pairs is raw next: its value read is the dump's loadRaw, FLOW-0090)
                        G7.RAWLOAD = fname == 'pairs' or nil
                        vp = field(tp, fname == 'ipairs' and '#' or '[]')
                        G7.RAWLOAD = nil
                        if fname == 'pairs' then kp = field(tp, '{k}') end
                        -- (5.2+: pairs(t) with a __pairs runs it, and the loop iterates what it returns, beside the raw
                        -- entries above, CART-2014: its ITERATOR — the handler's first result, the IR's one-result `op` —
                        -- called with t as the state. A handler returning another state than t is not followed: the
                        -- IR's op carries one result)
                        -- ★ AT A STATED 5.2+ THE LOOP IS 5.2's (CART-2064, flowpath FLOW-0106 step 2; lua5.2 checked):
                        -- `pairs(t)` / `ipairs(t)` read t's metatable's `__pairs` / `__ipairs` RAW and, when it is
                        -- there, iterate the handler's THREE results — f, the STATE s and the control c — calling
                        -- f(s, c). Lowered as 5.2 runs it: `getmeta m t (raw)`, `load h m <handler>`, `call [f, s, c]
                        -- h [t]` (a callable handler runs its __call, as a call does), and the loop's own call below
                        -- gets s, not t. The raw arm above stays: with no handler 5.2 iterates (next, t, nil) /
                        -- (ipairs_aux, t, 0). `__ipairs` is 5.2 / 5.3 (5.4 dropped it). The twin call is tagged
                        -- `lowered:lua52-iter`, so a checker reading natives per call site knows the handler is
                        -- already in the body. Over-approximation: the core's `load` runs m's own __index where 5.2
                        -- reads raw. An UNSTATED version keeps the CART-2014 reading below (the iterator called with t)
                        local stated = G7.LUAVSTATED and G7.LUAVER or nil
                        local lower52 = stated and stated >= 52 and (fname == 'pairs' or stated < 54)
                        if lower52 then
                            local hname = fname == 'pairs' and '__pairs' or '__ipairs'
                            local m = new()
                            G7.mu(function () edge(G7.mtport(tp, hname), m) end)
                            G7.ins({ 'getmeta', m, tp, '\1raw' })
                            local h = field(m, hname)
                            METAH[h] = hname
                            trip = { new(), new(), new() }
                            G7.callany(h, { tp }, trip, nil, curerr())
                            G7.L52ITER = true
                        elseif fname == 'pairs' and G7.since(52) then
                            trip = { new(), new() }
                            metacall(tp, '__pairs', { tp }, trip[1], curerr())
                            edge(tp, trip[2])
                        end
                        -- (the identity twin of `pairs(t)` / `ipairs(t)`, at the call's own position — CART-1716)
                        if G7.REC and G7.W then
                            local R = G7.REC
                            local pl, pc = R.pl, R.pc
                            local l0, c0 = it:start()
                            R.pl, R.pc = l0 + 1, c0
                            local fv = expr(it:field('name')[1])
                            R.ins(G7.cur(), { 'call', { new(), new(), new() }, fv, { tp } }, 'native:twin')
                            if G7.L52ITER then R.tag(G7.cur(), 'lowered:lua52-iter') end
                            R.pl, R.pc = pl, pc
                        end
                    else
                        -- ★ ANY OTHER ITERATOR IS A CALL (CART-1643): `for a, b in f, s, c` calls f(s, c) — then f(s, a) —
                        -- and a, b are its values; `for x in n:iter_children()` / `s:gmatch(p)` first evaluate the
                        -- triple. tsutil.inext, a TSNode iterator, was 106 of lua/cartograph's empty receivers
                        trip = exprs(el, 3)
                        -- (at a STATED 5.4 the explist's FOURTH value is to-be-closed — `for l in io.lines(f)` — and its
                        -- __close runs at the loop's exit: not modelled, a gap (CART-1985). An unstated version's dump says
                        -- ver 51, where nothing is closed; pairs / ipairs above return three values)
                        if G7.LUAVSTATED and G7.LUAVER >= 54 then G7.gap('lua54-close', {}) end
                    end
                    local i, V = 0, {}
                    for _, v in tsutil.inamed, vl, -1 do
                        i = i + 1
                        local p = declare(txt(v))
                        V[i] = p
                        -- (ipairs' index is a NUMBER: it held nothing, CART-2024)
                        if i == 1 and fname_ipairs then numeric[p] = true; addobj(p, typeobj('number')) end
                        if i == 2 and vp then edge(vp, p) end
                        if i == 1 and kp then edge(kp, p) end
                    end
                    if trip and trip[1] then
                        local ctl = new()
                        if INST > 0 then G7.NOCLONE[ctl] = true end
                        if trip[3] then edge(trip[3], ctl) end
                        if V[1] then edge(V[1], ctl) end
                        -- (the site: each loop binds a small closed iterator to an instance of its own — CLONE)
                        local kin; for _, x in tsutil.inext, cl, -1 do if not x:named() and txt(x) == 'in' then kin = x; break end end
                        local s0 = at(kin)
                        G7.callany(trip[1], { trip[2] or new(), ctl }, V, ctl, curerr())
                        G7.WSITE = s0
                    end
                elseif cl then
                    for _, x in tsutil.inamed, cl, -1 do
                        if x:type() == 'identifier' then
                            local p = declare(txt(x))
                            -- (a numeric for's index is a NUMBER: `for i = 2, 2 do x = i end` left x's set empty, so a
                            -- "may this be a number" test — getinfo's level — missed it, CART-2024)
                            if cl:type() == 'for_numeric_clause' then numeric[p] = true; addobj(p, typeobj('number')) end
                        else expr(x) end
                    end
                end
                for _, x in tsutil.inext, n, -1 do if x:named() and x ~= cl then stmt(x); if raises(x) then break end end end
                scopes[#scopes] = nil
            elseif t == 'block' or t == 'do_statement' then
                scopes[#scopes + 1] = {}
                for _, x in tsutil.inamed, n, -1 do stmt(x); if raises(x) then break end end
                scopes[#scopes] = nil
            elseif t == 'repeat_statement' then
                -- (`until` sees the locals of the body: one scope over both. Read after the body's scope was closed, the
                -- name went to an outer local, or to the global of that name — CART-2412)
                scopes[#scopes + 1] = {}
                for _, x in tsutil.inamed, n, -1 do
                    if x:type() == 'block' then
                        for _, y in tsutil.inamed, x, -1 do stmt(y); if raises(y) then break end end
                    else expr(x) end
                end
                scopes[#scopes] = nil
            elseif t == 'if_statement' and not G7.EXP['no-guard-filters'] and G7.guards(n:field('condition')[1], lookup, reasg, txt, strval)
                and not G7.hasfn(n:field('consequence')[1]) then
                -- (a TYPE GUARD: its then-block reads a filtered y, CART-1920 — G7.tagpass; or a METATABLE guard, G7.metaguard;
                -- or a conjunction of them, G7.guards — chained, each filter reading the one before it on the same y)
                local gs = G7.guards(n:field('condition')[1], lookup, reasg, txt, strval)
                local cq = n:field('consequence')[1]
                for _, x in tsutil.inamed, n, -1 do
                    local xt = x:type()
                    if cq and x:id() == cq:id() then
                        local sc = {}
                        for _, g in ipairs(gs) do
                        local y = sc[g.nm] or g.y
                        local xp = new()
                        local tag, pos = g.tag, g.pos
                        if g.c then -- (a metatable guard: nothing passes until the solve is done — G7.gfix)
                            G7.MFILT[#G7.MFILT + 1] = { y, xp, g.c, {} }
                            G7.TFILT[#G7.TFILT + 1] = { y, xp }
                            G7.ins({ 'filterMeta', xp, y, g.c, '__metatable' })
                        else
                        -- (MUTED: what y holds now reaches x through the filter alone — a `new x a` per passing literal made x
                        -- non-fresh, D21's π-node condition, and a closure's second creation; flowpath FLOW-0189)
                        G7.mu(function () filter(y, xp, function (o) return G7.tagpass(o, tag, pos) end) end)
                        G7.TFILT[#G7.TFILT + 1] = { y, xp }
                        G7.ins({ 'filterType', xp, y, tag, pos })
                        end
                        -- (walked after a frame write was seen — a closed function's instance, during the solve: it passes
                        -- all at once; MUTED, x's only writer stays the filter, D53)
                        if G7.TFILTW then G7.mu(function () edge(y, xp) end) end
                        sc[g.nm] = xp
                        end
                        scopes[#scopes + 1] = sc
                        stmt(x)
                        scopes[#scopes] = nil
                    elseif xt == 'block' or xt:find('statement', 1, true) then stmt(x) else expr(x) end
                end
            elseif t == 'function_call' then callv(n)
            else
                for _, x in tsutil.inamed, n, -1 do
                    local xt = x:type()
                    if xt == 'block' or xt:find('statement', 1, true) then stmt(x) else expr(x) end
                end
            end
        end
        do -- (CART-1859: the call being walked, for callc to record — before an instance's walk returns below: a CONTEXT
            -- instance's calls had no site, CART-1868)
            local c1 = callv
            callv = function (x, w) local s0 = G7.WSITE; G7.WSITE = key_of(x); local a, b = c1(x, w); G7.WSITE = s0; return a, b end
        end
        if isctx then
            -- (the instance: the function node at its own position, walked inside its definition's scopes)
            local nd = tree:named_descendant_for_range(clone.l, clone.c, clone.l, clone.c)
            while nd and not ((nd:type() == 'function_declaration' or nd:type() == 'function_definition') and select(1, nd:start()) == clone.l and select(2, nd:start()) == clone.c) do nd = nd:parent() end
            if not nd then return end
            scopes = {}
            for i, t in ipairs(clone.scopes) do scopes[i] = t end
            local p = func(nd)
            for y in each(p) do clone.obj = y end
            return
        end
        -- (the file's CHUNK is a function of its own: `setfenv(1, env)` at the top level is its environment — WoW's
        -- `setfenv(1, Prat)` had made Prat a prototype of _G for every global read in the corpus, CART-1707. Only in
        -- a file that names setfenv: a port per top-level global read cost w2 4x the load visits, 33 -> 55 s)
        local saved = G7.CHUNK
        -- (the TEXT gate is a cost choice only: a file's chunk port where its text names setfenv. Whether environments
        -- are FIXED is the walk's scope resolution — a reference to the global setfenv or a load of a field named so,
        -- above (CART-1775): the text scan had counted a comment, a model's among them, CART-1785)
        G7.CHUNK = not G7.HOSTWALK and (G7.ENVK or src:find('setfenv', 1, true)) and ('chunk:' .. file) or nil
        if G7.REC and not G7.HOSTWALK then G7.CHUNKSELF['chunk:' .. file] = port('s:chunk:' .. file) end -- (CART-1825)
        -- (the RECORDER's state is the enclosing walk's when this one is NESTED — a literal load's chunk, CART-1796: it was
        -- left off, and every instruction after `loadstring("…")` in the caller went missing from the dump — the checker
        -- certified a smaller program than the one that runs, CART-1808)
        local rw0, rf0, rk0, re0, rc0, rs0 = G7.W, G7.FNS, G7.CK, expr, callv, stmt
        local R = G7.REC
        if R then
            G7.W, G7.FNS, G7.CK = true, fnstack, 'chunk:' .. file
            local e0, c0, s0 = expr, callv, stmt -- (an argument evaluated inside a hand-translated builtin is the program's)
            -- (and each sets the SOURCE POSITION its instructions record, restored on return — CART-1994: an expression's
            -- start; a statement's for what it emits itself, a store's target among them. Each restores what it found, so
            -- after the walk — what the solve emits, init — there is no position)
            expr = function (x)
                local m, pl, pc, pf = G7.M, R.pl, R.pc, R.pf
                local l, c = x:start()
                G7.M, R.pl, R.pc, R.pf = 0, l + 1, c, file
                local a, b = e0(x)
                G7.M, R.pl, R.pc, R.pf = m, pl, pc, pf
                return a, b
            end
            callv = function (x, w)
                local m, pl, pc, pf = G7.M, R.pl, R.pc, R.pf
                local l, c = x:start()
                G7.M, R.pl, R.pc, R.pf = 0, l + 1, c, file
                local a, b = c0(x, w)
                G7.M, R.pl, R.pc, R.pf = m, pl, pc, pf
                return a, b
            end
            stmt = function (x)
                local pl, pc, pf = R.pl, R.pc, R.pf
                local l, c = x:start()
                R.pl, R.pc, R.pf = l + 1, c, file
                s0(x)
                R.pl, R.pc, R.pf = pl, pc, pf
            end
        end
        if envbound then G7.gap('lua52-env-bound', {}) end -- (the chunk's own: CART-2061)
        for _, s in tsutil.inamed, tree, -1 do stmt(s); if raises(s) then break end end
        G7.W = false
        if G7.REC and rk0 then G7.W, G7.FNS, G7.CK, expr, callv, stmt = rw0, rf0, rk0, re0, rc0, rs0 end
        G7.WALKFILE = wf0
        G7.CHUNK = saved
    end
    -- (CART-1839, CART-1541's per-function policy: the walk's functions make closures, so each closes upvalues before
    -- its returns (UCLO, NYI in LuaJIT 2.1's recorder) — no trace through them completes, and the attempts were churn.
    -- Interpreted from the start, in an editor too: they never compile either way)
    if jit and jit.off then jit.off(walk_file, true) end
    local instances = {}
    -- (an INSTANCE walked in the middle of a file's walk: it walks under its own file's environment and leaves the
    -- caller's as it was — walk_file sets a file's environment and never restores it, so an instance of a function of
    -- ANOTHER file — a host model's, `hostmodel:luajit`'s `default` — left the rest of the caller's file reading another
    -- program's globals. A host model's instance is model code too, CART-1785)
    function G7.instwalk(file, src, info)
        local env0, hw = G7.ENV, G7.HOSTWALK
        G7.HOSTWALK = file:match('^hostmodel:') and file or nil
        walk_file(file, src, info); G7.CURLOC = nil
        G7.HOSTWALK = hw
        G7.useenv(env0)
    end
    clone_at = function (site, o)
        if G7.REC then return nil end -- (a dump is of the instance-free solve: an instance's ports are in no body)
        -- ★ VALUE-KEYED INSTANCES (CART-1729, opts.litkeys; flowpath FLOW-01's proposal): a call passing LITERALS at a
        -- small closed function's key parameters binds to ONE instance per distinct value, not per site — WoW w2's
        -- 1,047 `LibStub("…")` sites name 46 libraries. Inside it those parameters are constants, so `self.libs[major]`
        -- is a named access and `self.libs[major] = {}` allocates per library. A call with any key parameter not
        -- literal binds to the original, as before
        if type(site) == 'table' then
            local cl = CLONE[o]
            local kp = cl and cl.kp
            if not kp then return nil end
            local parts, consts = {}, {}
            for j in pairs(kp) do
                local sv = site.vlits[j]
                if not sv then return nil end
                consts[j] = sv
                parts[#parts + 1] = j .. '=' .. sv
            end
            table.sort(parts)
            local key = table.concat(parts, '\0')
            local per = G7.VINST[o]
            if not per then per = {}; G7.VINST[o] = per end
            local x = per[key]
            if x == nil then
                per[key] = false -- (being walked: a recursive call binds the original)
                local info = { ctx = true, id = cl.id, l = cl.l, c = cl.c, scopes = { {} }, noacc = true, consts = consts }
                INST, INSTN = INST + 1, INSTN + 1
                G7.VINSTN = G7.VINSTN + 1
                G7.instwalk(cl.file, cl.src, info)
                INST = INST - 1
                x = info.obj or false
                per[key] = x
            end
            return x or nil
        end
        local cl = CLONE[o]
        if not cl or G7.NOCLONE[site] then return nil end
        local per = instances[site]
        if not per then per = {}; instances[site] = per end
        local x = per[o]
        if x == nil then
            -- ★ AT THE FUNCTION'S OWN POSITIONS (CART-1688), as a context instance: its calls are the original call
            -- records, so a call's answer is the union over the original and every instance. A snippet walked under
            -- `clone:<file>` matched no record — the original's verdict read only the original's ports and answered an
            -- unsound exact (a loop's state reached only the instance). The function is CLOSED: no scope but its own
            local info = { ctx = true, id = cl.id, l = cl.l, c = cl.c, scopes = { {} }, noacc = true }
            INST, INSTN = INST + 1, INSTN + 1
            G7.instwalk(cl.file, cl.src, info)
            INST = INST - 1
            x = info.obj or false
            per[o] = x
        end
        return x or nil
    end
    local files = {}
    do
        local seen = {}
        for _, n in ipairs(store.data.nodes) do
            local f = n.file
            if type(f) == 'string' and (f:match('%.lua$') or f:match('%.go$') or f:match('%.[jt]sx?$') or f:match('%.[mc][jt]s$')) and not f:match('%.d%.ts$') and not seen[f]
                and not (opts.exclude and f:match(opts.exclude)) then seen[f] = true; files[#files + 1] = f end
        end
        table.sort(files)
        local dup = {}
        for _, f in ipairs(files) do
            local rel = f:match('^lua/(.+)%.lua$') or f:match('/lua/(.+)%.lua$')
            if rel then
                local name = rel:gsub('/init$', ''):gsub('/', '.')
                if modfile[name] and modfile[name] ~= f then dup[name] = true end
                modfile[name] = f
            end
        end
        for name in pairs(dup) do modfile[name] = nil end
        G7.MODFILE = modfile
    end
    local root = store.data.root
    -- (the solver's operations, for a language's own walker: flowtype_go)
    local S = { new = new, newobj = newobj, addobj = addobj, edge = edge, ofp = ofp, field = field, storec = storec,
        callc = callc, mflow = mflow, port = port, objproto = objproto, fnports = fnports, typeobj = typeobj, STR = STR,
        filter = filter, proto = proto, gfilter = gfilter, each = each, fields = function (o) return ofield[o] end,
        gfwide = function () G7.GFWIDE = true end, -- (instanceof may be redefined in this tree: every guard keeps all, CART-1914)
        gfhi = function (o) G7.GFHI = G7.GFHI or {}; G7.GFHI[o] = true end, -- (a prototype whose class has a static hasInstance)
        gfany = function (o) G7.GFANY = G7.GFANY or {}; G7.GFANY[o] = true end, -- (a Proxy: its chain is whatever its trap says)
        EXT = EXT, fn_at = fn_at, call_at = call_at, req_at = req_at, root = root, data = store.data, probes = {}, modports = modports,
        nodes = store.data.nodes }
    -- (opts.dump: the walker's primitives RECORD — a primitive the walker calls is an instruction, what it does inside,
    -- and all the solver derives, is not: G7.M counts the depth. Installed in a function of its own: the builder is at
    -- the local limit)
    if G7.REC then (function ()
        local REC, E = G7.REC, G7.REC.errp
        for _, e in ipairs(G7.ENVL) do REC.objvar[e.GOBJ] = e.GPORT end
        local r_addobj, r_edge, r_field, r_storec, r_callc, r_metacall, r_metastore, r_proto =
            addobj, edge, field, storec, callc, metacall, metastore, proto
        local function on() return G7.W and G7.M == 0 end
        local function enter() G7.M = G7.M + 1 end
        local function leave() G7.M = G7.M - 1 end
        local function list(t) local l = {}; for i, x in ipairs(t) do l[i] = x end; return l end
        addobj = function (p, o)
            if on() and not E[p] then
                G7.ins({ 'new', p, o })
                if not REC.objvar[o] then REC.objvar[o] = p end
            end
            enter(); r_addobj(p, o); leave()
        end
        edge = function (a, b)
            if on() then
                if E[b] then if not E[a] then G7.ins({ 'error', a }) end -- (a call's port-to-port flow is its own)
                elseif E[a] then G7.gap('error-value', { a, b })
                elseif fowner[b] and fname[b] == '{k}' then -- (a key into the key set: no core field)
                elseif fowner[a] and fname[a] == '{k}' then G7.gap('table-keys', { b, a })
                elseif fowner[b] then
                    local hv = REC.objvar[fowner[b]]
                    if hv then G7.ins({ G7.RAWSTORE and 'storeRaw' or 'store', hv, fname[b], a, fname[b] == '[]' and G7.NEXTK or nil }) else G7.gap('store-field-port', { a, b }) end
                elseif fowner[a] then
                    local hv = REC.objvar[fowner[a]]
                    if hv then G7.ins({ 'load', b, hv, fname[a] }) else G7.gap('load-field-port', { a, b }) end
                else G7.ins({ 'copy', b, a }) end
            end
            enter(); r_edge(a, b); leave()
        end
        field = function (x, f, strict)
            local nk = G7.NEXTK -- (r_field takes the key: read it first, CART-1821)
            enter(); local dst = r_field(x, f, strict); leave()
            if on() then
                if f:byte(1) == 1 then G7.gap('hidden-load', { dst, x })
                elseif f == '{k}' then G7.ins({ 'keys', dst, x }) -- (the key set `pairs` / next yield, CART-1739)
                elseif f == '[]' and G7.RAWLOAD then G7.ins({ 'loadRaw', dst, x, nk }) -- (rawget's key; pairs' value: none)
                else
                    G7.ins({ 'load', dst, x, f, f == '[]' and nk or nil }, strict and f ~= '[]'
                        and (G7.ISGP[x] and 'contract:strict-global' or 'contract:strict') or nil)
                end
            end
            G7.NEXTK = nil
            return dst
        end
        storec = function (x, f, v)
            if f == '[]' and G7.NEXTK then G7.DYNS[#G7.DYNS + 1] = { x, G7.NEXTK } end -- (as r_storec's: it clears the key below)
            if on() and f ~= '{k}' then if f:byte(1) == 1 then G7.gap('hidden-store', { x, v }) else G7.ins({ G7.RAWSTORE and 'storeRaw' or 'store', x, f, v, f == '[]' and G7.NEXTK or nil }) end end
            G7.NEXTK = nil
            enter(); r_storec(x, f, v); leave()
        end
        callc = function (callee, args, res, site, cerr)
            if on() then
                if args.fenv then G7.gap('setfenv', { callee })
                else
                    -- (the argument list keeps `spread`: a last argument that spreads, for the dump's spread marker, CART-1924)
                    local al = list(args); al.spread = args.spread
                    -- (and the result list keeps `rest`: its last port collects every further return, CART-1948)
                    local rl = type(res) == 'table' and list(res) or { res }
                    if type(res) == 'table' then rl.rest = res.rest end
                    G7.ins({ 'call', rl, callee, al })
                    local k = G7.NEXTC and G7.W and G7.cur()
                    local l = k and G7.REC.fns[k]
                    if l then G7.INSAT[G7.NEXTC] = { k, #l - 1 } end
                end
            end
            enter(); r_callc(callee, args, res, site, cerr); leave()
        end
        G7.callc = callc
        -- (an operator's handler is the core's `op`; `__call`, `__index`, `__newindex` and `__gc` handlers are what a
        -- call, a load, a store and the collector already run in the core — no instruction of their own)
        local IMPLIED = { __call = true, __index = true, __newindex = true, __gc = true }
        metacall = function (x, mm, args, res, cerr)
            if on() and not IMPLIED[mm] then G7.ins({ 'op', res, list(args), mm }) end
            enter(); r_metacall(x, mm, args, res, cerr); leave()
        end
        metastore = function (base, f, kp, v, cerr) enter(); r_metastore(base, f, kp, v, cerr); leave() end
        proto = function (t, idx, lua)
            if on() then G7.gap('proto', { t, idx }) end
            enter(); r_proto(t, idx, lua); leave()
        end
    end)() end
    -- (the HOST MODELS: the base runtime's, then the store's profile's, then opts.hostmodels' — a later model's key
    -- wins. Only for a tree with Lua in it, CART-1785)
    function G7.hostmodel(key)
        local m = G7.HOSTM and G7.HOSTM[key]
        return m or nil
    end
    -- (the tree's modules in every environment's package.loaded, by module name: what require returns, CART-1797)
    function G7.pkgmodules(e)
        -- (in ONE order: the names are strings, LuaJIT's pairs over them differs per run, and the self tree's solve with
        -- pkg-modules read partial 2493 / 2507 in two runs, its port count 1,164,180 / 1,161,868)
        for nm, f in sorted(G7.MODFILE or NOTHING) do if e.PKGLOADED then edge(port('mod:' .. f), ofp(e.PKGLOADED, nm)) end end
    end
    if G7.EXP['pkg-modules'] then for _, e in ipairs(G7.ENVL) do G7.pkgmodules(e) end end
    -- (opts.hostsummary: the store's profile's runtime Lua SUMMARIZED — cartograph.hostsummary — and applied at its calls
    -- as edges; not when the tree holds that source itself, CART-1786. A TABLE { [sig key] = summary }: those, a spec's)
    if type(opts.hostsummary) == 'table' then G7.HOSTSUM = opts.hostsummary
    elseif opts.hostsummary and require('cartograph.boundary').runtime_for_lang(store.data, 'lua') then
        local HS = require 'cartograph.hostsummary'
        local list = HS.sources(require('cartograph.boundary').runtime_for_lang(store.data, 'lua'))
        local holds = false
        local fset = {}
        for _, f in ipairs(files) do fset[f] = true end
        for _, x in ipairs(list or NOTHING) do if fset[x[1]] then holds = true end end
        local hs = list and not holds and HS.of(require('cartograph.boundary').runtime_for_lang(store.data, 'lua'))
        G7.HOSTSUM = hs and hs.fns or nil
    end
    do
        local anylua = false
        for _, f in ipairs(files) do if f:match('%.lua$') then anylua = true; break end end
        local P = require 'cartograph.spec.profile'
        local srcs = {}
        -- (a KEYED model — luajit.lua, a spec's — is SUMMARIZED, not walked: one body walked for every caller merged
        -- every caller's arguments — table.remove's list param held every list of the file, and vim/fs.lua's
        -- `{ path, 1 }` element reached its string code and unknown code (an E-certified file cut lost, CART-1783's
        -- measurement). Summarized once, memoized by its text, applied per call as edges. opts.hostwalk: walked)
        local keyed = {}
        if opts.phmodel then
            srcs[1] = { 'hostmodel:' .. opts.phmodel.name, opts.phmodel.src }
        elseif anylua and (opts.hostmodels or opts.hostsources) then
            -- (OPT-IN, opts.hostmodels = true or { name = src }: applied per call they cost open mode on vimruntime —
            -- unknown 303 -> 390, string 268 -> 206 — real elements reaching where `any` went; walked as one body they
            -- merged every caller and cost an E-certified file cut. The design is being prototyped in flowpath)
            local have = {}
            for _, f in ipairs(files) do have[f] = true end
            for _, nm in ipairs { P.base_for('lua') or false, require('cartograph.boundary').runtime_for_lang(store.data, 'lua') or false } do
                local src = opts.hostmodels and nm and M.hostmodel_src(nm)
                if src then keyed[#keyed + 1] = { nm, src } end
                -- (a runtime's own Lua as its model, opts.hostsources: measured on the repo, shared.lua walked as code
                -- costs answers — unknown 2390 -> 2660, the outside-write rules make its fresh tables sinks — CART-1785)
                local pr = opts.hostsources and nm and P.load(nm)
                for _, hs in ipairs(pr and M.hostmodel_sources(nm, pr.sig_source, have) or NOTHING) do srcs[#srcs + 1] = hs end
            end
            local names = {}
            for nm in pairs(type(opts.hostmodels) == 'table' and opts.hostmodels or NOTHING) do names[#names + 1] = nm end
            table.sort(names)
            for _, nm in ipairs(names) do keyed[#keyed + 1] = { nm, opts.hostmodels[nm] } end
        end
        if opts.hostwalk or opts.phseed then
            for _, k in ipairs(keyed) do srcs[#srcs + 1] = { 'hostmodel:' .. k[1], k[2] } end
        elseif #keyed > 0 then
            local HS = require 'cartograph.hostsummary'
            G7.HOSTSUM = G7.HOSTSUM or {}
            for _, k in ipairs(keyed) do for key, sm in pairs(HS.of_model(k[1], k[2])) do G7.HOSTSUM[key] = sm end end
        end
        for _, hs in ipairs(srcs) do
            G7.HOSTWALK = hs[1]
            walk_file(hs[1], hs[2])
            G7.HOSTWALK = nil
        end
        if #G7.HOSTMODS > 0 then
            G7.HOSTM = {}
            -- (a chunk returning a table a GLOBAL holds — shared.lua's `return vim` — is that NAMESPACE: its fields bind as
            -- `vim#split`, a nested table's as `vim.list#unique`; any other returned table is keyed by signature key)
            local gname = {}
            for n, gp in pairs(ofield[G7.GOBJ] or NOTHING) do
                if type(n) == 'string' and n:match('^[%a_][%w_]*$') then for o in each(gp) do if not gname[o] or n < gname[o] then gname[o] = n end end end
            end
            local function bind(o, ns, depth)
                for k, fp in pairs(ofield[o] or NOTHING) do
                    if k:byte(1) ~= 1 and k ~= '[]' and k ~= '{k}' then
                        G7.HOSTM[ns and (ns .. '#' .. k) or k] = fp
                        if ns and depth < 2 then
                            for t in each(fp) do if not fnports[t] and not TNAME[t] and t ~= EXT and not G7.XC[t] then bind(t, ns .. '.' .. k, depth + 1) end end
                        end
                    end
                end
            end
            for _, mp in ipairs(G7.HOSTMODS) do
                for o in each(mp) do bind(o, gname[o], 1) end
            end
        end
    end
    local gowalk, jswalk, jsfinish
    for _, f in ipairs(files) do
        -- (read as the extractor reads — CRLF normalized: the raw bytes of a CRLF file were another text, so it missed
        -- the extractor's tree and was parsed and kept a second time — 386 of WoW w1's 396 files, CART-1664)
        local src = type(root) == 'string' and require('cartograph.transport').read_source(root .. '/' .. f) or nil
        if src then
            if f:match('%.go$') then
                gowalk = gowalk or require('cartograph.flowtype_go').walker(S, files)
                gowalk(f, src)
            elseif f:match('%.[jt]sx?$') or f:match('%.[mc][jt]s$') then -- (.mjs / .cjs / .mts / .cts too: CART-2215, CART-2218)
                if not jswalk then jswalk, jsfinish = require('cartograph.flowtype_js').walker(S, files) end
                jswalk(f, src)
            else walk_file(f, src) end
            G7.WALKBYTES = G7.WALKBYTES + #src
        end
    end
    if jsfinish then jsfinish() end
    G7.pkgnamed_apply() -- (package.loaded["<module>"] read by a literal name: that module — after the walk, CART-1813)
    for _, fe in ipairs(G7.FENV) do
        if fe.id then G7.fenv(fe.id, fe.env) else local r = new(); G7.RESCALL[r] = fe.site; callc(fe.port, { fenv = fe.env }, r) end -- (its site: CART-1859)
    end
    -- (the context instances: one per resolved call site of a selected function; a site it cannot instance — the
    -- function was never walked — binds the shared ports as before)
    if CTXFNS then
        local byid = {}
        for o, fp in pairs(fnports) do if not fp.inst and fp.id and CTX[o] then byid[fp.id] = o end end
        for _, d in ipairs(ctx_direct) do
            local to, aps, resl, ce = d[1], d[2], d[3], d[4]
            local o = byid[to]
            local info = o and setmetatable({ obj = false }, { __index = CTX[o] })
            if info then walk_file(info.file, info.src, info) end
            if info and info.obj then bindcall(info.obj, aps, #resl > 1 and resl or resl[1], nil, ce)
            else
                for j, ap in ipairs(aps) do edge(ap, port('a:' .. to .. ':' .. j)) end
                for k, r in ipairs(resl) do edge(port('r:' .. to .. (k > 1 and (':' .. k) or '')), r) end
            end
        end
    end
    -- (the walks are done: the solve's own reads of the current environment — a string's library for a load recorded
    -- before a second program existed — are the DEFAULT program's, never the last walked file's, CART-1737)
    if G7.ENVL[1] then G7.useenv(G7.ENVL[1]) end
    if G7.PH and opts.phmodel and opts.phmodel.key and G7.HOSTM and G7.HOSTM[opts.phmodel.key] then
        for o in each(G7.HOSTM[opts.phmodel.key]) do if fnports[o] then opts = setmetatable({ phseed = fnports[o].id }, { __index = opts }); break end end
    end
    if G7.PH then -- (the summarized function's parameters: placeholders, CART-1786)
        for o, fp in pairs(fnports) do
            if fp.id == opts.phseed and not fp.inst then
                G7.PHFN = o
                for i, pp in ipairs(fp.params) do addobj(pp, G7.mkph({ param = i, path = '', d = 0, label = 'p' .. i })) end
                if fp.vararg then addobj(fp.vararg, G7.mkph({ param = '...', path = '', d = 0, label = 'p...' })) end
            end
        end
    end
    solve()
    -- (CART-1840: a setfenv whose first argument holds NOTHING was handed a LEVEL — a number is no object. Once the
    -- solve shows it empty, every reading of a level: any function's environment — env a prototype of _G, which covers
    -- the calling function's (1) — and the thread's (0, CART-1838); then solved again. `local n = 1; setfenv(n, env)`
    -- had set no environment. The dump keeps its setfenv gap)
    do
        local more = false
        for _, fe in ipairs(G7.FENV) do
            local lv = fe.lvl
            if lv and not top[fe.port] then
                -- (a LEVEL: nothing held, or a number — its type object since CART-1901)
                local empty, num = true, false
                for o in each(fe.port) do empty = false; if TNAME[o] == 'number' or TNAME[o] == 'integer' then num = true end end
                if empty or num then
                    more = true
                    local gp = lv.GPORT
                    proto(gp, fe.env)
                    for o in each(gp) do for c in each(fe.env) do protolink(o, c, nil, fe.env) end end -- (proto links only what arrives later)
                    if not G7.EXP['no-getfenv0'] then G7.g0set(fe.env, lv) end
                end
            end
        end
        if more then solve() end
    end
    -- (the instanceof GUARDS to a fixpoint: admit what the solved prototypes allow, solve again — sets only grow)
    -- ★ AND NEVER UNDER THE GUARD (CART-1914, flowpath's reading of the source): the loop stopped at 20 rounds with
    -- what was still passing left out, and a guard whose prototype set was EMPTY admitted nothing. Now a guard WIDENS —
    -- a permanent copy src -> dst, so what arrives later flows too — where its prototype is unknown (empty, top, unknown
    -- code's), where the JS tree may redefine instanceof (Symbol.hasInstance) or the chain it walks (a Proxy:
    -- G7.GFWIDE), and every guard still growing at the cap. Run again before the taint phase (G7.gfix): later phases add
    -- objects and prototype links the first run never saw
    function G7.gfunk(gport) -- (a guard that KNOWS NOTHING: its prototype unknown, empty, or the tree's instanceof redefinable)
        local u, any = G7.GFWIDE or top[gport], false
        local function hi(o, seen) -- (o or a prototype above it belongs to a class with a static hasInstance)
            if G7.GFHI[o] then return true end
            if seen[o] then return false end
            seen[o] = true
            for c in pairs(protos[o] or NOTHING) do if hi(c, seen) then return true end end
            return false
        end
        for g in each(gport) do any = true; if g == G7.EXT or G7.XC[g] or (G7.GFHI and hi(g, {})) then u = true end end
        return u or not any
    end
    function G7.gfpass(o) -- (an object any guard keeps: unknown code's — its chain is not ours — or a Proxy's)
        return o == G7.EXT or G7.XC[o] or (G7.GFANY and G7.GFANY[o]) or false
    end
    function G7.gfix()
        for _ = 1, opts.gf_rounds or 20 do -- (opts.gf_rounds: a test's lower cap)
            local grew = false
            for _, gf in ipairs(gfilters) do
                if not gf.wide then
                    local gp = {}
                    for g in each(gf[3]) do gp[g] = true end
                    if G7.gfunk(gf[3]) then
                        gf.wide = true; edge(gf[1], gf[2]); grew = true
                    else
                        local function chain(o, seen)
                            if gp[o] or G7.gfpass(o) then return true end
                            if seen[o] then return false end
                            seen[o] = true
                            for c in pairs(protos[o] or NOTHING) do if chain(c, seen) then return true end end
                            return false
                        end
                        for o in each(gf[1]) do
                            if not gf[4][o] and chain(o, {}) then gf[4][o] = true; addobj(gf[2], o); grew = true end
                        end
                    end
                end
            end
            for _, mf in ipairs(G7.MFILT) do -- (the metatable guards, G7.mpass)
                if not mf.wide then
                    local cs, cu = {}, top[mf[3]]
                    for k in each(mf[3]) do cs[k] = true; if k == G7.EXT or G7.XC[k] or G7.some(ofield[k] and ofield[k]['\1mt']) then cu = true end end
                    if cu or not next(cs) then mf.wide = true; edge(mf[1], mf[2]); grew = true
                    else
                        for o in each(mf[1]) do
                            if not mf[4][o] and G7.mpass(o, cs) then mf[4][o] = true; addobj(mf[2], o); grew = true end
                        end
                    end
                end
            end
            if not grew then return end
            solve()
        end
        G7.GFCAP = (G7.GFCAP or 0) + 1 -- (the cap: every guard still narrowing widens)
        for _, gf in ipairs(gfilters) do if not gf.wide then gf.wide = true; edge(gf[1], gf[2]) end end
        for _, mf in ipairs(G7.MFILT) do if not mf.wide then mf.wide = true; edge(mf[1], mf[2]) end end
        solve()
    end
    G7.gfix()
    -- (THE STRING METATABLE, DEFERRED (CART-1811): getmetatable(y) / debug.setmetatable(y, mt) touch every string's
    -- metatable where y holds strings only — G7.strmt_into)
    if #G7.STRPEND > 0 then
        local grew = false
        for _, q in ipairs(G7.STRPEND) do
            local y = q[2]
            if not top[y] then
                local str, other = false, false
                for o in each(y) do if TNAME[o] == 'string' then str = true else other = true end end
                if str and not other then
                    grew = true
                    for _, e in ipairs(G7.ENVL or NOTHING) do
                        if q[1] == 'getmeta' then addobj(q[3], G7.strmt(e))
                        elseif e.STRLIB then local sp = new(); addobj(sp, e.STRLIB); proto(sp, q[3], true) end
                    end
                end
            end
        end
        G7.STRPEND = {}
        if grew then solve() end
    end
    -- ★ A FUNCTION'S METATABLE IS ITS TYPE'S (CART-1957, flowpath FLOW-0049): debug.setmetatable(f, mt) on a function sets
    -- the metatable of EVERY function — one per type, as for strings. The setmeta above wrote f's own closure only, so
    -- `h.foo` on another function read nothing: a whole answer of nothing, certified under function-no-metatable. Where
    -- the target may hold a function (or is past CAP), every function object gets mt's __index as a prototype, once the
    -- receivers are final, and mt in its slot (an operator on a function, its __add …, is not followed); the dump
    -- withholds the clause
    -- (G7.FNMT). A number /
    -- boolean / nil target has no object here: the dump's gap debug-typemeta names it (CART-1957)
    if #G7.FNMTPEND > 0 then
        local fos
        for _, q in ipairs(G7.FNMTPEND) do
            local y, hit = q[1], top[q[1]] or false
            -- (a C FUNCTION — a builtin's native, `debug.setmetatable(print, mt)` — is a function too: its type's metatable is
            -- every function's, a closure's or a builtin's, CART-2017)
            -- (and a HOST-typed function — a profile's declared `function`, type:function: it had been neither linked nor a
            -- gap, CART-2021)
            if not hit then for o in each(y) do if fnports[o] or G7.NATIVE[o] or (TNAME[o] and G7.isfnty(TNAME[o])) then hit = true; break end end end
            if hit then
                local fresh = not G7.FNMT
                G7.FNMT = true
                if not fos then
                    fos = {}
                    for o in pairs(fnports) do fos[#fos + 1] = o end
                    for o in pairs(G7.NATIVE) do fos[#fos + 1] = o end
                    table.sort(fos)
                end
                local idx = field(q[2], '__index')
                -- (each port marked as debug.setmetatable's: a Lua link to a function is made only there, CART-1838; and
                -- mt in the function's slot — what the core's setmeta writes, the dump's closedness — though a `\1mt` LOAD
                -- on a function still reads nothing, CART-1754)
                for _, o in ipairs(fos) do
                    local sp = new(); G7.DBGMT[sp] = true; addobj(sp, o); proto(sp, idx, true); storec(sp, '\1mt', q[2])
                end
                -- ★ STATED TYPE-WIDE (CART-2021, flowpath FLOW-0177): the function TYPE's site type:function holds mt in its
                -- own slot — the dump's META cell, written by a `setmeta` on G7.FNTP — and a HOLDER typemt:function, as a
                -- number's (type_metatables): a host-typed function reads through it, an __index function is handed the value
                local FT = typeobj('function')
                local H = G7.TYPEPROTO['function']
                if not H then
                    H = newobj('typemt:function')
                    G7.NOESC[H] = true
                    G7.TYPEPROTO['function'] = H
                    G7.TYPEMTS[#G7.TYPEMTS + 1] = { 'function', H }
                    local op = new(); addobj(op, FT); OBJPORT[H] = op
                    G7.FNTP, G7.FNTO = new(), FT; addobj(G7.FNTP, FT)
                end
                local hp = new(); addobj(hp, H); proto(hp, idx, true); storec(hp, '\1mt', q[2])
                local tp = new(); G7.DBGMT[tp] = true; addobj(tp, FT); storec(tp, '\1mt', q[2])
                -- (the `\1mt` loads a function answered nothing to before — every call's __call route, an operator's,
                -- getmetatable's, a store's __newindex — and every load on a host-typed function: asked again)
                if fresh then
                    local LREC, again = G7.LREC, {}
                    for x, i0 in pairs(loads) do
                        local i = LREC[i0 + 3]
                        while true do
                            local f1 = LREC[i]
                            for o in each(x) do
                                if (f1 == '\1mt' and fnports[o]) or (TNAME[o] and G7.isfnty(TNAME[o])) then again[#again + 1] = { o, f1, LREC[i + 1], LREC[i + 2] } end
                            end
                            if i == i0 then break end
                            i = LREC[i + 3]
                        end
                    end
                    for _, e in ipairs(again) do load_obj(e[1], e[2], e[3], nil, e[4]) end
                end
            end
        end
        G7.FNMTPEND = {}
        if G7.FNMT then solve() end
    end
    -- ★ A HOOK RAISES WHEREVER IT FIRES (CART-2019): the VM calls a debug.sethook hook at the events of whatever function
    -- runs while it is set — flow-insensitively any function, a chunk too — so what the hook raises, that function raises,
    -- up to the pcall protecting it. The hook's call at the sethook raised only into the sethook's own function: a hook
    -- armed inside a pcall'd function had raised past the pcall — a whole answer the run falsifies, by name and by alias.
    -- Each hook function's error port reaches every function's and chunk's (sound, coarse; flowpath refuses sethook)
    -- (also every pcall's own error port — a hook firing at a BUILTIN's call event inside `pcall(type, 1)` raises into
    -- that pcall, no Lua function in between — and a hook function that reaches its port in a LATER round: a filter, as
    -- upvs's, links each one as it arrives)
    if #G7.HOOKFNS > 0 then
        local errs = {}
        for _, fp in pairs(fnports) do if fp.err then errs[#errs + 1] = fp.err end end
        for _, cp in pairs(G7.CHERR) do errs[#errs + 1] = cp end
        for _, pe in ipairs(G7.PERRS) do errs[#errs + 1] = pe end
        table.sort(errs)
        local done = {}
        for _, hp in ipairs(G7.HOOKFNS) do
            filter(hp, new(), function (o)
                local fp = fnports[o]
                if fp and fp.err and not done[o] then
                    done[o] = true
                    for _, e in ipairs(errs) do if e ~= fp.err then edge(fp.err, e) end end
                end
                return false
            end)
        end
        G7.HOOKFNS = {}
        solve()
    end
    -- ★ debug.getinfo's `func` AT ANY LEVEL (CART-2016): a level other than a literal 1 — or an argument that may be a
    -- level: a number, a thread (its frames), past CAP, or unknown code's value — names any function that may be on the stack.
    -- Not in the IR (no op says "the frame n up"): the dump's gap debug-getinfo names each such call
    if #G7.GETINFOS > 0 then
        local grew = false
        for _, gi in ipairs(G7.GETINFOS) do
            local any = gi.any
            if not any and gi.arg then
                if top[gi.arg] then any = true
                else
                    for o in each(gi.arg) do
                        local tn = TNAME[o]
                        -- (a STRING may be a numeric one — `tostring(2)`: a level, CART-2024)
                        if tn == 'number' or tn == 'integer' or tn == 'string' or tn == 'thread' or o == EXT or G7.XC[o] or tostring(obinfo[o] or ''):match('^thread:') then any = true; break end
                    end
                end
            end
            -- (and only where `func` is READ — by name, by a dynamic key or an iteration: the any-function port saturates
            -- past CAP, and what reaches a saturated port escapes; a getinfo for its scalars, the common shape, costs nothing)
            local r = rd[gi.obj]
            if any and not (r and (r.func or r['[]'])) then any = false end
            if any and not gi.done then
                -- (as UNKNOWN CODE, EXT: an answer read through it is unknown, and what it is called with is handed out. Every
                -- closure and native listed instead saturated the port past CAP, and everything there escaped — one
                -- `getinfo(2, "f").func` read turned an unrelated whole answer partial)
                gi.done, gi.gap = true, true
                addobj(gi.func, EXT)
                grew = true
            end
        end
        if grew then solve() end
    end
    -- ★ A NUMBER'S / BOOLEAN'S METATABLE IS ITS TYPE'S (CART-1957, flowpath FLOW-0049; the user's approval 2026-11-07).
    -- debug.setmetatable(v, mt) on a number or a boolean sets the metatable of every value of that type: `(5).foo` then
    -- reads mt.__index.foo. Since CART-1901 such a value holds its type object (type:number / type:boolean), so the type
    -- has an object to index through: a HOLDER `typemt:<type>` — made only here, where a target may hold the type, so no
    -- other solve's numbering moves — whose prototype is mt's __index, as the string library's is (STRPEND). A load on the
    -- type's object reads through the holder; the readers registered before it existed are registered on it now. nil
    -- stays the dump's gap debug-typemeta (absence holds no object); a target past CAP is not followed (the gap names it)
    if #G7.TYPEMTPEND > 0 then
        local grew = false
        for _, q in ipairs(G7.TYPEMTPEND) do
            local y = q[1]
            if not top[y] then
                local done = {}
                for o in each(y) do
                    local tn = TNAME[o]
                    tn = tn == 'integer' and 'number' or tn
                    if (tn == 'number' or tn == 'boolean') and not done[tn] then
                        done[tn] = true
                        local H = G7.TYPEPROTO[tn]
                        if not H then
                            H = newobj('typemt:' .. tn)
                            G7.NOESC[H] = true -- (a type's metatable index, as a library: unknown code does not patch it — C2)
                            G7.TYPEPROTO[tn] = H
                            G7.TYPEMTS[#G7.TYPEMTS + 1] = { tn, H }
                            for _, tk in ipairs(tn == 'number' and { 'number', 'integer' } or { tn }) do
                                local to = TYPEOBJ[tk]
                                for _, e in pairs(to and G7.SCALARLD[to] or NOTHING) do load_obj(H, e[1], e[2], nil, e[3], to) end
                            end
                        end
                        local sp = new(); addobj(sp, H); proto(sp, field(q[2], '__index'), true)
                        -- (and the metatable in the HOLDER's own slot: a value of the type reads `\1mt` through it, so its
                        -- operators — __call, __len, __unm, __add … — and getmetatable(5) see it; an __index FUNCTION is
                        -- handed the VALUE, the type object, not the holder — OBJPORT. They had run / read nothing, CART-2020)
                        storec(sp, '\1mt', q[2])
                        if not OBJPORT[H] then
                            local op = new()
                            for _, tk in ipairs(tn == 'number' and { 'number', 'integer' } or { tn }) do if TYPEOBJ[tk] then addobj(op, TYPEOBJ[tk]) end end
                            OBJPORT[H] = op
                        end
                        -- (the metatable is ALSO the type object's own slot — the dump's heap then holds the type site's META
                        -- cell, which a checker reads the chain through, CART-2017: the model's store writes the target's type
                        -- object, and this one EVERY object of the type — a number target is type:number or type:integer, and
                        -- type_metatables names one site for both)
                        for _, tk in ipairs(tn == 'number' and { 'number', 'integer' } or { tn }) do
                            local tob = TYPEOBJ[tk]
                            if tob then local tp = new(); G7.DBGMT[tp] = true; addobj(tp, tob); storec(tp, '\1mt', q[2]) end
                        end
                        grew = true
                    end
                end
            end
        end
        G7.TYPEMTPEND = {}
        if grew then solve() end
    end
    -- ★ FINALIZERS, DEFERRED (CART-1707): each setmetatable's `\1mt.__gc` load was 29 M of w2's 39 M load visits
    -- (solve 41 -> 76 s) for a handler no WoW addon defines. A finalizer exists only where a metatable — read after the
    -- solve, when every write has landed — holds `__gc` or a field a dynamic key wrote, or its port saturated; otherwise
    -- the route stays unbuilt
    do
        local function possible()
            for _, ms in ipairs(MTSTORES) do
                local vp = ms[2]
                if top[vp] then return true end
                for x in each(vp) do
                    local m = ofield[x]
                    local d = m and m['[]']
                    if m and (m.__gc or (d and (top[d] or pts[d] ~= nil))) then return true end
                end
            end
            return false
        end
        if #G7.GCPEND > 0 and possible() then
            for _, g in ipairs(G7.GCPEND) do metacall(g[1], '__gc', { g[1] }, new(), g[2]) end
            G7.GCPEND = {}
            solve()
        end
    end
    -- ★ SELF OF A METHOD NO CALLER IN THE TREE REACHES (CART-1715, opts.selfseed — flowlinks): `function T:m` DECLARES
    -- its first parameter, and the host that calls it (an event, a lifecycle, a UI callback) hands it T or an object
    -- whose prototype chain reaches T — a WoW addon's methods take the addon object itself. Where self ended EMPTY,
    -- it holds every object prototyped by one of T's (a subclass, an instance a constructor made — with the fields it
    -- wrote) and ONE ABSTRACT INSTANCE per T object: a table whose prototype is T, standing for T itself or any object
    -- the host hands in. Never T's own object: a write through self (`target[name] = fn`, CallbackHandler embedding
    -- itself into an AceDB db whose methods were COPIED from DBObjectLib, not inherited) landed on T and made T's
    -- whole method calls sets (WoW w2: 37 confirmed links became sets, 291 calls saturated out of their set); on the
    -- instance it stays the instance's, and T's methods are read through the prototype. All of T's methods share
    -- the instance: `self.db =` in one is read in the next. HEDGED (tainted below): it is the declaration's
    -- evidence, not a flow. And where T's port ended EMPTY too — T came from a call the
    -- solve does not follow: a library factory (`LibStub:NewLibrary`, `addon:NewModule`), a host API (`CreateFrame`) —
    -- the declaration is still evidence: storing `m` into T succeeded, so a program that got past it had a TABLE there.
    -- T's port gets ONE stand-in table (every `function T:x` on that port shares it: the stores land on it, self holds
    -- it), tainted like self (WoW w2: 2,111 of 3,610 empty selfs had an empty T). One batch, decided on the solved
    -- state, then one solve: a method whose self the seed reaches through `self:n()` is not seeded again
    G7.SSEED = {} -- (G7: the builder's 200-local limit)
    if G7.MSELF then
        local SS = { methods = #G7.MSELF, empty = 0, seeded = 0, nobase = 0, standin = 0 }
        local STAND, AI, AIP = {}, {}, {}
        G7.SSTAT = SS
        local heirs
        local function heirsof(c)
            if not heirs then
                heirs = {}
                for o, pr in pairs(protos) do for x in pairs(pr) do local l = heirs[x]; if not l then l = {}; heirs[x] = l end; l[#l + 1] = o end end
            end
            local ai = AI[c]
            if not ai then ai = newobj('self<' .. tostring(okey(c)) .. '>'); AI[c] = ai; AIP[#AIP + 1] = { ai, c } end
            local out, seen, q = { ai }, { [c] = true }, { c }
            local i = 1
            while i <= #q do
                local x = q[i]; i = i + 1
                if x ~= c then out[#out + 1] = x end
                for _, o in ipairs(heirs[x] or NOTHING) do if not seen[o] then seen[o] = true; q[#q + 1] = o end end
            end
            return out
        end
        local plan = {}
        for _, ms in ipairs(G7.MSELF) do
            local sp, bp = ms[1], ms[2]
            if sp and pts[sp] == nil and not top[sp] then
                SS.empty = SS.empty + 1
                local objs = {}
                if not top[bp] then for c in each(bp) do if not fnports[c] and c ~= EXT and not G7.XC[c] then for _, x in ipairs(heirsof(c)) do objs[#objs + 1] = x end end end end
                if #objs == 0 and not top[bp] and pts[bp] == nil then
                    local so = STAND[bp]
                    if not so then
                        so = newobj('decl<' .. tostring(ms[3]) .. '>')
                        STAND[bp] = so
                        SS.standin = SS.standin + 1
                        plan[#plan + 1] = { bp, { so } }
                    end
                    for _, x in ipairs(heirsof(so)) do objs[#objs + 1] = x end
                end
                if #objs == 0 then SS.nobase = SS.nobase + 1 else plan[#plan + 1] = { sp, objs } end
            end
        end
        for _, x in ipairs(AIP) do objproto(x[1], x[2]) end
        for _, pl in ipairs(plan) do
            G7.SSEED[pl[1]] = true
            SS.seeded = SS.seeded + 1
            for _, o in ipairs(pl[2]) do addobj(pl[1], o) end
        end
        if #plan > 0 then solve() end
    end
    -- ★ ENGINE ENTRY SEEDING (CART-2396, the user's decision: "handlers and globals seeded from effects/1"). A Factorio
    -- mod's handlers are called by the ENGINE and its globals are the engine's, and the value analysis saw neither: the
    -- 13 engine globals' cells were empty and untainted, 35 of 36 registration calls had an empty callee, handler
    -- parameters were empty (FLOW-0197, BNW). With the lua-factorio profile active and an effects/1 artifact for the
    -- tree's declared factorio_version (cartograph.apieffects; generated by tools/effectsdistill.lua):
    --   - every ENGINE GLOBAL the artifact lists (its global objects, `defines`, `storage` — the user's D2) holds an
    --     OUTSIDE value (EXT) in every program, closed and open mode alike;
    --   - a function a profile registration idiom hands to the engine (the profile's `templates`, the same declaration
    --     CART-1935's registrations read; handlers found by xlang.profile_handlers) has its parameters seeded:
    --     `script.on_event` with statically known events (`defines.events.X`, or none recognised -> EXT) gets one fresh
    --     PAYLOAD object per handler whose declared fields hold the scalar's type object (number / string / boolean;
    --     a `defines.*` value is a number) or EXT (a class instance: receiver typing is not built, and a class type
    --     object with no member types would read EMPTY again); every other idiom (on_nth_tick, remote interfaces,
    --     commands, on_configuration_changed) gets EXT at every parameter.
    -- A tree whose declared version has no artifact (a 1.1 mod) is not seeded: another version's payloads may not be
    -- its own. The seeds carry their reason ('engine-global' / 'engine-handler'), so taint_path walks back to them.
    G7.ENGINESEED = (function ()
        local EF = require('cartograph.apieffects').for_store(store)
        if not EF then return { seeded = false } end
        local st = { seeded = true, version = EF.application_version, globals = 0, handlers = 0, payloads = 0 }
        local was = G7.ENV
        for _, e in ipairs(G7.ENVL or {}) do
            G7.useenv(e)
            for _, g in ipairs(EF.globals) do G7.eroot(G7.gport(g), G7.EXT, { 'engine-global' }); st.globals = st.globals + 1 end
        end
        if was then G7.useenv(was) end
        local data = store.data or {}
        local prof = require('cartograph.spec.profile').load('lua-factorio')
        local verbs = {}
        for _, t in ipairs((prof or {}).templates or {}) do verbs[t.verb] = true end
        local callrec, argv, xl = require 'cartograph.callrec', require 'cartograph.argv', require 'cartograph.xlang'
        local exact, files = {}, {}
        for _, n in ipairs(data.nodes or {}) do
            if n.name then local l = exact[n.name]; if not l then l = {}; exact[n.name] = l end; l[#l + 1] = n end
            if n.file then local l = files[n.file]; if not l then l = {}; files[n.file] = l end; l[#l + 1] = n end
        end
        local function byfile(f) return files[f] or {} end
        local byid = {}
        for _, fp in pairs(fnports) do if not fp.inst and fp.id then byid[fp.id] = byid[fp.id] or fp end end
        local NUM = { uint = true, uint8 = true, uint16 = true, uint32 = true, uint64 = true, int = true, int8 = true,
            int16 = true, int32 = true, int64 = true, float = true, double = true, number = true }
        local function fieldobj(t)
            if type(t) ~= 'string' then return G7.EXT end
            if t == 'string' or t == 'boolean' then return typeobj(t) end
            if NUM[t] or t:match('^defines%.') then return typeobj('number') end
            return G7.EXT -- (a class instance, a concept, a union: an outside value until receiver typing exists)
        end
        local function event_of(c)
            local a = argv.n(c) >= 1 and argv.at(c, 1) or nil
            local name = a and a.k == 'field' and a.name and a.name:match('^defines%.events%.([%w_]+)$')
            return name and EF.events[name] and name or nil
        end
        local done = {}
        for _, c in ipairs(data.calls or {}) do
            local full = callrec.full(c) or callrec.callee(c)
            if full and verbs[full] then
                local ev = full == 'script.on_event' and event_of(c) or nil
                for _, id in ipairs(xl.profile_handlers(data, c, exact, byfile)) do
                    local fp = byid[id]
                    if fp and not done[id .. '\0' .. full .. '\0' .. tostring(ev)] then
                        done[id .. '\0' .. full .. '\0' .. tostring(ev)] = true
                        st.handlers = st.handlers + 1
                        for i, pp in ipairs(fp.params) do
                            if i == 1 and ev then
                                local po = newobj('payload:' .. ev)
                                for _, fd in ipairs(EF.events[ev].fields or {}) do
                                    local fo = fieldobj(fd.type)
                                    if fo == G7.EXT then G7.eroot(ofp(po, fd.name), fo, { 'engine-handler' }) else addobj(ofp(po, fd.name), fo) end
                                end
                                addobj(pp, po)
                                st.payloads = st.payloads + 1
                            else
                                G7.eroot(pp, G7.EXT, { 'engine-handler' })
                            end
                        end
                    end
                end
            end
        end
        if st.globals > 0 or st.handlers > 0 then solve() end
        return st
    end)()
    -- (OPEN: an exported function's callers are not all in the tree — its parameters may hold anything)
    if open then
        -- (the export ROOTS: each module's value, and the STRING LIBRARY of every program — one string metatable per Lua
        -- state, so `("x").f` reaches what the tree stored there from ANY code: an export surface no require names,
        -- CART-1777)
        local roots = {}
        for _, mp in ipairs(modports) do for o in each(mp) do roots[#roots + 1] = o end end
        for _, e in ipairs(G7.ENVL or {}) do if e.STRLIB then roots[#roots + 1] = e.STRLIB end end
        for _, o in ipairs(roots) do
            for _, fp in sorted(ofield[o] or {}) do
                for fo in each(fp) do
                    local fpp = fnports[fo]
                    if fpp then for _, pp in ipairs(fpp.params) do G7.eroot(pp, EXT, { 'export' }) end end
                end
            end
        end
        solve()
        -- ★ O2 / C1 (CART-1685, the user's decision 2026-10-15): outside code may WRITE THE DATA FIELDS of what it can
        -- reach from the exports — a config, a cache, a registry, an object stored on the module — so what is read
        -- through one is PARTIAL (seeded in the taint phase, propagated through loads like any taint: `M.config.item:m()`
        -- is exact~); it does NOT replace FUNCTION members (C1, a contract, default on): a field holding a function, or a
        -- name the prototype chain supplies a method for. Answers read through a reachable receiver carry C1 (the
        -- verdicts). A metatable's fields are not data (C3). The strict reading — every reachable member writable —
        -- left 179 of 3,182 whole open answers
        G7.REACH = {}
        do
            local q, R = {}, G7.REACH
            local function reach(o) if not R[o] and o ~= EXT and not G7.XC[o] and not G7.ISG[o] and not TNAME[o] then R[o] = true; q[#q + 1] = o end end
            -- (the string library is a root for CALLS only: outside code does not patch it, C2, so what is read through it
            -- is not data the outside may have written)
            for _, mp in ipairs(modports) do for o in each(mp) do reach(o) end end
            local i = 1
            while i <= #q do
                local o = q[i]; i = i + 1
                for _, fp in pairs(ofield[o] or NOTHING) do for x in each(fp) do reach(x) end end
                for c in pairs(protos[o] or NOTHING) do reach(c) end
                local fpp = fnports[o]
                if fpp then for _, r in pairs(fpp.rets or { fpp.ret }) do for x in each(r) do reach(x) end end end
            end
        end
    end
    -- ★ A STRING METHOD ON AN EMPTY RECEIVER (CART-1643): `name:lower()`, `raw:sub(i)` — the receiver reached no value
    -- the solve holds, but a program that got past the call had a string there (a table would need the member; none
    -- arrived), so the result is what the string library returns. Only where the receiver ended EMPTY — a user table
    -- with its own `find` keeps its own answer — and HEDGED (tainted below): it is the call's evidence, not a flow.
    -- Rounds, because a typed result can feed the next call's receiver. AFTER open's seeding: an exported function's
    -- parameter holds EXT there, and a receiver empty before it was not empty in the solve (CART-1845, flowpath FLOW-0122)
    local sinf = {}
    for _ = 1, 4 do
        local grew = false
        for _, mc in ipairs(mcalls) do
            local recvp, m, resl = mc[1], mc[2], mc[3]
            if not G7.EXP['no-sinf'] and pts[recvp] == nil and not top[recvp] and PSIGS['string#' .. m] then
                for k, r in ipairs(resl) do
                    local rt = retk('string#' .. m, k)
                    if rt and not sinf[r] then sinf[r] = true; addobj(r, typeobj(rt)); grew = true end
                end
            end
        end
        if not grew then break end
        solve()
    end
    -- ★ PARTIAL: a set the cap made INCOMPLETE (CART-1643). A port past CAP drops out: what it held before has gone
    -- downstream (an order-chosen part), what came after is lost — and a call through it never binds the functions it
    -- did not hand on, so their parameters miss those arguments. Sorting the schedule made that part REPRODUCIBLE, not
    -- whole. So every port whose set may be missing something is TAINTED, and an answer read through one is `partial`:
    -- the saturated ports, and whatever a tainted port flows into — edges, a load's result (its base is incomplete), a
    -- call's result (its callee is), filters, typed method returns, the loads of an object whose prototype port is
    -- tainted. And what an ESCAPED object (one that reached a saturated port) may still receive where the solve no
    -- longer follows it: its field f once a store with a tainted base writes f (or `[]`, which a Lua load also
    -- reads), and — for a function — its parameters once a call's callee is tainted (which function it would reach is
    -- what was lost).
    -- (out of fuel: the queued ports' pending objects ESCAPE — the solve no longer follows them — before the escape
    -- closure below; the ports seed the taint with the saturated ones)
    local UNFIN = {}
    if OUT then
        for p in pairs(inwl) do
            UNFIN[#UNFIN + 1] = p
            local d = delta[p]
            local function esc1(o) if not escaped[o] then escaped[o] = true; G7.EROOTC[o] = G7.EROOTC[o] or 'fuel'; G7.EORIG[o] = G7.EORIG[o] or p; if ESCAT then ESCAT[o] = ESCAT[o] or p end end end
            if type(d) == 'number' then esc1(d) elseif d and d.bs then for o in bs_iter(d) do esc1(o) end
            elseif d then for _, o in ipairs(d) do esc1(o) end end
        end
        table.sort(UNFIN)
    end
    -- ★ THE LITERALS A STRING PORT MAY HOLD (CART-1820, CART-1823): a backward search over the solved value flow among
    -- STRING-holding ports — copies, and a cell's readers back to the cell; a saturated port is unknown text, FLOW-0108's —
    -- from `keys`, then the literal texts (G7.LITV) forward along the same edges. Returns the union of the texts found and
    -- lits[port] = { set = { text = true }, n = count }, or true past 64 texts (any of the union)
    function G7.isgbase(x) for o in each(x) do if G7.ISG[o] then return true end end return false end
    function G7.strlits(keys)
        local rev, revr = {}, {}
        for a, sa in pairs(succ) do
            if has(a, STR) then for b in sit(sa) do if has(b, STR) then local l = rev[b]; if not l then l = {}; rev[b] = l end; l[#l + 1] = a end end end
        end
        for o, r in pairs(rd) do
            for g, l in pairs(r) do
                if g ~= NS then for dst in pairs(l) do if has(dst, STR) then local m = revr[dst]; if not m then m = {}; revr[dst] = m end; m[#m + 1] = { o, g } end end end
            end
        end
        local seen, q, i, fwd, names = {}, {}, 1, {}, {}
        for _, k in ipairs(keys) do if not seen[k] then seen[k] = true; q[#q + 1] = k end end
        local function visit(p, to)
            if p and not top[p] and has(p, STR) then
                local l = fwd[p]; if not l then l = {}; fwd[p] = l end; l[#l + 1] = to
                if not seen[p] then seen[p] = true; q[#q + 1] = p end
            end
        end
        while i <= #q do
            local p = q[i]; i = i + 1
            local s_ = G7.LITV[p]
            if s_ then names[s_] = true end
            for _, a in ipairs(rev[p] or NOTHING) do visit(a, p) end
            for _, og in ipairs(revr[p] or NOTHING) do
                local m = ofield[og[1]] or NOTHING
                -- (a dynamic read reads every value cell; a named or key read its cell, and the dynamic cell)
                if og[2] == '[]' then for f, fp in pairs(m) do if f ~= '{k}' then visit(fp, p) end end
                else visit(m[og[2]], p); visit(m['[]'], p) end
            end
        end
        local lits, wl, inw, h = {}, {}, {}, 1
        for _, p in ipairs(q) do local s_ = G7.LITV[p]; if s_ then lits[p] = { set = { [s_] = true }, n = 1 }; wl[#wl + 1] = p; inw[p] = true end end
        while h <= #wl do
            local p = wl[h]; h = h + 1; inw[p] = nil
            local L = lits[p]
            for _, to in ipairs(fwd[p] or NOTHING) do
                local M, grew = lits[to], false
                if M ~= true then
                    if L == true then lits[to] = true; grew = true
                    else
                        if not M then M = { set = {}, n = 0 }; lits[to] = M end
                        for s_ in pairs(L.set) do if not M.set[s_] then M.set[s_] = true; M.n = M.n + 1; grew = true end end
                        if M.n > 64 then lits[to] = true end
                    end
                end
                if grew and not inw[to] then inw[to] = true; wl[#wl + 1] = to end
            end
        end
        return names, lits
    end
    -- ★ A DYNAMIC _G READ SEES THE NAMED GLOBALS ITS KEY MAY NAME (CART-1823): the clause computed-global keeps a
    -- dynamic `_G[k]` off the named globals (CART-1707: all of them made WoW's solve 41 -> 632 s), and CART-1820 takes
    -- the names a LITERAL reaches out of GN's named set — so for those a dynamic read must see the named cell too, or
    -- `Foo = {…}; local k = "Foo"; _G[k].g()` answered whole with no callee. Per load, the literals ITS key may hold
    -- (G7.strlits); past 64, the union. Rounds, since a new value may carry a new literal to a key
    G7.DYNGN = { loads = 0, edges = 0, rounds = 0 } -- (R.stats.dyngn)
    do
        local done = {}
        while true do
            local keys, ld = {}, {}
            for _, a in ipairs(G7.DYNL) do if a[3] and not top[a[1]] and not top[a[2]] and G7.isgbase(a[1]) then keys[#keys + 1] = a[2]; ld[#ld + 1] = a end end
            if #keys == 0 or not next(G7.LITV) then break end
            local names, lits = G7.strlits(keys)
            local grew = false
            for _, a in ipairs(ld) do
                local L = lits[a[2]]
                local set = L == true and names or L and L.set
                if set then
                    for name in sorted(set) do
                        for o in each(a[1]) do
                            local cell = G7.ISG[o] and ofield[o] and ofield[o][name]
                            if cell then
                                local dk = done[cell]; if not dk then dk = {}; done[cell] = dk end
                                if not dk[a[3]] then dk[a[3]] = true; edge(cell, a[3]); grew = true; G7.DYNGN.edges = G7.DYNGN.edges + 1 end
                            end
                        end
                    end
                end
            end
            G7.DYNGN.loads = #ld
            if not grew then break end
            G7.DYNGN.rounds = G7.DYNGN.rounds + 1
            solve()
        end
    end
    -- ★ A KNOWN KEY NAMES NO HOST GLOBAL (CART-1865): a dynamic `_G[k]` read is also "a global the HOST defines" — EXT,
    -- whose members are unknown code since CART-1864. Where the key's literals are ALL known and none names a host global
    -- (`local k = "Foo"; _G[k].g()`), the host defines nothing it can read: it reads the named cells CART-1823 linked and
    -- what dynamic writes stored, as the named read `Foo.g()` does. ALL KNOWN, conservatively, over the solved flow back
    -- from the key: every port a literal, or a declared local that is no parameter (its values are the tree's own
    -- assignments) — never a saturated port, a field read, a call's or an operator's result (a computed string), a
    -- parameter (any caller, unknown code among them). (What such a closure holds is what literals and the tree's own local
    -- assignments put there; a non-string among it names no global the host defines.) A HOST global: a profile
    -- signature, a native, a library, a profile namespace, `_G`, `_VERSION`. Every other read gets its EXT now
    do
        G7.HGDEFER = false
        local pend = G7.HGPEND
        G7.HGPEND = {}
        if #pend > 0 then
            local keyof = {}
            for _, a in ipairs(G7.DYNL) do if a[3] then keyof[a[3]] = a[2] end end
            local keys = {}
            for _, e in ipairs(pend) do local k = keyof[e[1]]; if k then keys[#keys + 1] = k end end
            local lits = (#keys > 0 and next(G7.LITV)) and select(2, G7.strlits(keys)) or {}
            local VARS, PARAMS, revall = {}, {}, nil
            for _, l in pairs(G7.LOCALS) do for _, q in ipairs(l) do VARS[q] = true end end
            for _, fp in pairs(fnports) do
                for _, q in ipairs(fp.params or NOTHING) do PARAMS[q] = true end
                if fp.vararg then PARAMS[fp.vararg] = true end
            end
            local function host(name)
                return PSIGS[name] ~= nil or (G7.NATOBJ and G7.NATOBJ[name]) or G7.libname(name) or (G7.NSSET and G7.NSSET[name])
                    or name == '_G' or name == '_VERSION'
            end
            local function closed(k)
                if not revall then
                    revall = {}
                    for a, sa in pairs(succ) do for b in sit(sa) do local l = revall[b]; if not l then l = {}; revall[b] = l end; l[#l + 1] = a end end
                end
                local seen, q, i = { [k] = true }, { k }, 1
                while i <= #q do
                    local p = q[i]; i = i + 1
                    if top[p] then return false end
                    if not G7.LITV[p] then
                        if not VARS[p] or PARAMS[p] then return false end
                        for _, a in ipairs(revall[p] or NOTHING) do if not seen[a] then seen[a] = true; q[#q + 1] = a end end
                    end
                end
                return true
            end
            for _, e in ipairs(pend) do
                local k = keyof[e[1]]
                local L = k and lits[k]
                local known = L and L ~= true and next(L.set) ~= nil and closed(k)
                if known then for name in pairs(L.set) do if host(name) then known = false; break end end end
                if known then G7.HGSKIP = G7.HGSKIP + 1
                else G7.eroot(e[1], G7.EXT, G7.XARR and { 'host-global', e[2] }) end
            end
            solve()
        end
    end
    -- ★ WHAT UNKNOWN CODE IS HANDED ESCAPES (CART-1707): load's chunk, a module outside the tree may write any field of
    -- it, set its metatable, keep it — closed over its fields and prototypes. Its field reads are tainted below, and
    -- it is prototype-incomplete; a function among them is called with EXT (G7.EXTCALL's call)
    local XESC = {}
    -- (explain / dump: the object each one was reached THROUGH — a field's owner, a prototype's child — so an answer
    -- traced to this rule names the object handed over, and that the hand-out's site: R.entry_of, CART-1860)
    G7.XPAR = ESCAT and {} or nil
    do
        local q = {}
        -- (_G: every code reaches it, the contract. And a SCALAR's type object — type:string, number, boolean, nil — CART-1869:
        -- a string handed to unknown code is a value, no table it may write; what a string reaches (the string metatable,
        -- its __index — the library, or a table tree code put there) every code reaches by getmetatable(""), whether or
        -- not it was handed a string, and those are the never-escaping library sites (C2, libraries-never-escape). On WoW
        -- w3 type:string was the root of 26 partial answers, handed at 3,182 sites: every call of unknown code passing a
        -- string)
        local function skip(x) return x == EXT or G7.XC[x] or G7.ISG[x] or (TNAME[x] and SCALAR[TNAME[x]]) end
        for o in each(G7.EXTCALL) do if not skip(o) and not XESC[o] then XESC[o] = true; q[#q + 1] = o end end
        for o in sorted(G7.XHB) do if not skip(o) and not XESC[o] then XESC[o] = true; q[#q + 1] = o end end -- (past CAP, CART-1850)
        local i = 1
        while i <= #q do
            local o = q[i]; i = i + 1
            if not escaped[o] then escaped[o] = true; G7.EORIG[o] = G7.EORIG[o] or G7.EXTCALL; if ESCAT then ESCAT[o] = ESCAT[o] or G7.EXTCALL end end
            G7.EROOTC[o] = 'unknown-code' -- (outside code holds it: the root that no refinement removes)
            for _, fp in pairs(ofield[o] or NOTHING) do for x in each(fp) do if not skip(x) and not XESC[x] then XESC[x] = true; q[#q + 1] = x; if G7.XPAR then G7.XPAR[x] = o end end end end
            for c in pairs(protos[o] or NOTHING) do if not skip(c) and not XESC[c] then XESC[c] = true; q[#q + 1] = c; if G7.XPAR then G7.XPAR[c] = o end end end
        end
        G7.XESCN = #q
    end
    local tainted, twork = {}, {}
    -- (two bitsets behind the table interface - B1 true, B2 'r', negative ports in a side table; a plain table where
    -- a consumer walks it: the dump, explain, expose / loc)
    if not (opts.dump or opts.explain or G7.EXP.expose or G7.EXP.loc) then
        local B1, B2, SIDE = {}, {}, {}
        G7.TB1, G7.TB2 = B1, B2
        tainted = setmetatable({}, {
            __index = function (_, p)
                if type(p) ~= 'number' or p < 0 then return SIDE[p] end
                local w, m = rshift(p, 5), lshift(1, band(p, 31))
                local x = B1[w]
                if x and band(x, m) ~= 0 then return true end
                x = B2[w]
                if x and band(x, m) ~= 0 then return 'r' end
                return nil
            end,
            __newindex = function (_, p, v)
                if type(p) ~= 'number' or p < 0 then SIDE[p] = v; return end
                local w, m = rshift(p, 5), lshift(1, band(p, 31))
                if v == true then
                    B1[w] = bor(B1[w] or 0, m)
                    local x = B2[w]; if x then B2[w] = band(x, bnot(m)) end
                elseif v == 'r' then B2[w] = bor(B2[w] or 0, m)
                else error('flowtype: tainted takes true or \'r\'') end
            end,
        })
    end
    -- ★ THE DRAIN POPS THE LOWEST PORT (a binary heap), CART-1824: it was a stack, and pushes come out of string-keyed
    -- walks (field names, copy keys, handler names) whose order varies by process — so which port tainted a port FIRST,
    -- the dump's taint.from, differed in 0.8 % of links between two identical runs. The taint SET does not depend on the
    -- order; its first causes now do not either. A port tainted twice within one pop under different reasons keeps the
    -- smaller (G7.tkey)
    function G7.tpush(p)
        local i = #twork + 1
        twork[i] = p
        while i > 1 do
            local j = (i - i % 2) / 2
            if twork[j] <= p then break end
            twork[i] = twork[j]; i = j
        end
        twork[i] = p
    end
    function G7.tpop()
        local n = #twork
        local top_, last = twork[1], twork[n]
        twork[n] = nil; n = n - 1
        if n > 0 then
            local i = 1
            while true do
                local c = 2 * i
                if c > n then break end
                if c < n and twork[c + 1] < twork[c] then c = c + 1 end
                if twork[c] >= last then break end
                twork[i] = twork[c]; i = c
            end
            twork[i] = last
        end
        return top_
    end
    function G7.tkey(w)
        if type(w) == 'number' then return ('p%012d'):format(w) end
        if type(w) == 'table' then return ('p%012d|%s'):format(w[1] or 0, tostring(w[2])) end
        return 's' .. tostring(w)
    end
    G7.STEP = nil
    -- ★ GN's NAMED SET EXCLUDES WHAT THE TREE'S OWN LITERAL-KEYED DYNAMIC _G STEPS REACH (CART-1820, flowpath FLOW-0040).
    -- The contract strict-global + computed-global (GN) says a dynamic `_G[k]` step never reaches a named global; LibStub's
    -- own `_G[LIBSTUB_MAJOR] = LibStub` (22 copies in WoW w1) and Altoholic's `_G[v]` over a list of frame names say
    -- otherwise, so every run that loads them was outside GE's certificate, and `LibStub(...)` called no function. The
    -- string literals whose values may reach the KEY of a dynamic access on a globals table — a backward search over the
    -- solved value flow (copies, cells and their readers; a saturated port is unknown text, FLOW-0108's) — leave GN's set:
    -- every named read of them off a globals table is saturated (GE reads _G's dynamic cell as the escaped universe), and
    -- the dump states them as gn_exclude. After the solve: what those reads already listed stays, a superset
    do
        local keys = {}
        for _, l in ipairs({ G7.DYNL, G7.DYNS }) do for _, a in ipairs(l) do if not top[a[1]] and G7.isgbase(a[1]) and not top[a[2]] then keys[#keys + 1] = a[2] end end end
        local names = {}
        if #keys > 0 and next(G7.LITV) then names = G7.strlits(keys) end
        G7.GNEXCL = names
        -- (a top made HERE is the contract's, not CAP's: G7.TOPWHY seeds its taint with its own reason, and what it escapes
        -- is rooted 'contract-gn' — WoW w1's 8 AceGUI DropDown answers had blamed CAP for _G.LibStub, CART-1824)
        G7.TOPWHY = {}
        local function gntop(dst, name)
            if top[dst] then return end
            G7.TOPWHY[dst] = name
            for o in each(dst) do if not escaped[o] and not G7.EROOTC[o] then G7.EROOTC[o] = 'contract-gn' end end -- (its origin: dst, recorded by the settop below, CART-1900)
            settop(dst)
        end
        for name in sorted(names) do
            for o in pairs(G7.ISG) do
                for dst in pairs((rd[o] or NOTHING)[name] or NOTHING) do gntop(dst, name) end
                do local pk = G7.PARK[(rd[o] or NOTHING)[name] or false]; if pk then for i = 1, pk.n do gntop(pk.ks[i], name) end end end
            end
        end
    end
    local PINC = {} -- (object -> the tainted __index source port that leaves its prototypes incomplete, CART-1709)
    -- (opts.explain: what tainted each port — the port it flowed from, `{ port, why }` for a rule that jumps, or a
    -- seed's reason — so a partial answer can be walked back to its seed: R.taint_path)
    local TFROM = (opts.explain or opts.dump) and {} or nil
    G7.TSTEP = TFROM and {} or nil -- (port -> the drain pop that first tainted it: G7.tkey's tie rule)
    -- (and the OBJECT a seed fired for, where the port is no field of it — a reader of what unknown code was handed, of
    -- what escaped: G7.TOBJC while the rule runs, R.entry_of's way from the seed back to a hand-out, CART-1860)
    G7.TOBJ, G7.TOBJC = TFROM and {} or nil, nil
    -- (the hand-out { kind, site } that released an object escaping LATE — a lost builtin's or a host `any` call's
    -- argument: G7.HOCUR while the rule runs. A lost call's release links its taint to the callee port, so the walk
    -- goes on to why the callee was lost)
    G7.ESCHO, G7.HOCUR = TFROM and {} or nil, nil
    local TCUR
    -- (refl-scope, CART-1817 stage 2: a REGION taint, seeded at a region top — G7.REG[p], the set of region tops whose
    -- holdings the port may hold. It is its own mark beside the ordinary taint (tainted[p] 'r': region only, reads as
    -- partial; true: any escaped object too — the two universes are not nested, so an ordinary taint does not cover the
    -- region). It propagates as taint does and fires none of the rules into the escaped universe; the capability gate in
    -- the drain escapes what THOSE tops held once a region port would mutate, call or hand out what it holds. Per top:
    -- a top of graph tables a walker over package.loaded's names was also handed — the self tree's — escaped every
    -- module the other tops held, at the first write through the graph)
    G7.TMODE, G7.TREG = true, nil
    local function taint(p)
        if not p then return end
        local t, push = tainted[p], false
        if G7.TREG then
            local r = G7.REG[p]
            for top_ in pairs(G7.TREG) do if not (r and r[top_]) then if not r then r = {}; G7.REG[p] = r end; r[top_] = true; push = true; if os.getenv('RGDBG') then G7.RF = G7.RF or {}; G7.RF[p] = G7.RF[p] or {}; G7.RF[p][top_] = TCUR end end end
        end
        if G7.TMODE == true then if t ~= true then tainted[p] = true; push = true end
        elseif not t then tainted[p] = 'r'; push = true end
        if push then
            G7.tpush(p)
            if TFROM and (not t or t == 'r' and G7.TMODE == true) then TFROM[p] = TCUR; G7.TOBJ[p] = G7.TOBJC; if G7.STEP then G7.TSTEP[p] = G7.STEP end end
        elseif TFROM and G7.STEP and G7.TSTEP[p] == G7.STEP and TFROM[p] ~= TCUR and G7.tkey(TCUR) < G7.tkey(TFROM[p]) then
            TFROM[p] = TCUR; G7.TOBJ[p] = G7.TOBJC -- (the same pop reached it twice: the smaller reason, whatever the walk order)
        end
    end
    -- (the ports whose objects leave with an escaped function: its returns and its error port, CART-1753/1826)
    function G7.escouts(fpp)
        local l = {}
        for _, r in pairs(fpp.rets or { fpp.ret }) do l[#l + 1] = r end
        if fpp.err then l[#l + 1] = fpp.err end
        return l
    end
    if gfilters[1] or G7.MFILT[1] then G7.gfix() end -- (the later phases' arrivals and prototype links, CART-1914)
    local gf_of = {}
    for _, gf in ipairs(gfilters) do local l = gf_of[gf[1]] or {}; gf_of[gf[1]] = l; l[#l + 1] = gf[2] end
    for _, mf in ipairs(G7.MFILT) do local l = gf_of[mf[1]] or {}; gf_of[mf[1]] = l; l[#l + 1] = mf[2] end
    -- (an escaped object's fields and prototypes escaped WITH it: the solve no longer follows it, so a load through a
    -- tainted base misses what its fields hold — a method of its metatable — and a call through that load binds none of
    -- them. Closed transitively)
    local esc = {}
    -- (the GLOBALS TABLE never escapes — the contract: a global is written by name, and every code reaches _G anyway.
    -- WoW passes _G as a value: one saturated parameter made every addon's namespace, its fields, escape, and each
    -- store of `.f` anywhere tainted every namespace's f — w3: 317 whole exact answers partial, CART-1707)
    for o in pairs(G7.ISG) do escaped[o] = nil end
    for o in pairs(G7.NOESC) do escaped[o] = nil end -- (a builtin's native object, a library object: CART-1791)
    -- (nor does UNKNOWN CODE'S VALUE, EXT or a module contract's: a saturated port that held it, a callback handed out
    -- that returns what it is called with, had made it escape. A member of it is it already, and what it was handed is
    -- XESC; escaped, the world rule tainted every read of a member of unknown code, and every call on it was lost as
    -- well — it handed its arguments over past a site contract (CART-1870). The taint phase's escmore excludes it too)
    escaped[EXT] = nil
    for o in pairs(G7.XC) do escaped[o] = nil end
    -- (THE ROOT CLASS of each escaped object, CART-1782: what escaped in the solve went through a saturated port; fuel and
    -- unknown code were classed where they escaped. A field, prototype or return escaping WITH an object takes its
    -- carrier's class, and one the taint phase releases (G7.escmore) the rule's. The dump's taint.escaped_root)
    for o in pairs(escaped) do G7.EROOTC[o] = G7.EROOTC[o] or 'saturated'; esc[#esc + 1] = o end
    do
        local i = 1
        while i <= #esc do
            local o = esc[i]; i = i + 1
            local m = ofield[o] or NOTHING
            for _, fk in ipairs(okeys(o)) do -- (field NAMES in one order: pairs over strings is the process's hash order, CART-1834)
                for x in each(m[fk]) do if not escaped[x] and x ~= EXT and not G7.XC[x] and not G7.ISG[x] and not G7.NOESC[x] then escaped[x] = true; G7.EROOTC[x] = G7.EROOTC[o]; G7.EORIG[x] = G7.EORIG[x] or G7.EORIG[o]; esc[#esc + 1] = x; if ESCAT then ESCAT[x] = { o } end end end
            end
            for c in pairs(protos[o] or NOTHING) do if not escaped[c] and c ~= EXT and not G7.XC[c] and not G7.ISG[c] and not G7.NOESC[c] then escaped[c] = true; G7.EROOTC[c] = G7.EROOTC[o]; G7.EORIG[c] = G7.EORIG[c] or G7.EORIG[o]; esc[#esc + 1] = c; if ESCAT then ESCAT[c] = { o } end end end
            -- (ESCRET, the dual of the params rule: what an escaped function RETURNS escapes. A lost call may have
            -- called it, and its result port, tainted, holds only escaped objects. `local r = h()` through a lost h
            -- that was mk returned mk's table, whose method r.go then ran unseen; the old `.f` rule had covered it by
            -- coincidence, fhitg did not: CART-1753, flowpath's rule dialog). What it RAISES escapes too: the outside code
            -- that calls it may catch the value (CART-1826: gencheck's fuel table, raised by a callback handed to loaded code)
            local fpp = fnports[o]
            if fpp then
                for _, r in pairs(G7.escouts(fpp)) do
                    for x in each(r) do if not escaped[x] and x ~= EXT and not G7.XC[x] and not G7.ISG[x] and not G7.NOESC[x] then escaped[x] = true; G7.EROOTC[x] = G7.EROOTC[o]; G7.EORIG[x] = G7.EORIG[x] or G7.EORIG[o]; esc[#esc + 1] = x; if ESCAT then ESCAT[x] = { o } end end end
                end
            end
        end
    end
    local field_hit, params_hit = {}, false
    local loadf, fhit = nil, {} -- (a load's result port -> its field name; the field names whose functions are tainted)
    -- (field name -> the ports of that field over every escaped object, built on the first store that needs it: each
    -- new field had scanned the whole escaped list — fields x escaped objects, half of build1)
    local escf
    -- ★ A FIELD THE SOLVE MAY HAVE WRITTEN UNSEEN ON EVERY ESCAPED OBJECT (a store of .f through a tainted base, a keyed
    -- copy into a lost target): its PORTS there — a named load made its port when it registered, and a tainted port
    -- taints its readers — and, once any field is hit, every DYNAMIC load of an escaped object: one WITHOUT the field
    -- had no port to taint, so `pairs(H)` over it read nothing, whole (CART-1732). G7.escreaders: o's dynamic loads,
    -- for an object escaping after that
    function G7.escreaders(o)
        if not G7.DYNHIT then return end
        local l = rd[o] and rd[o]['[]']
        local c = G7.TOBJC; G7.TOBJC = o
        if l then for dst in pairs(l) do taint(dst) end end
        G7.TOBJC = c
    end
    -- (a function's parameters AND its vararg port: a lost call's arguments past the named parameters land in `...`,
    -- CART-1738 — 35 of vimruntime's 2,152 escaped functions kept `...` whole)
    function G7.tparams(fpp)
        for _, pp in ipairs(fpp.params) do taint(pp) end
        if fpp.vararg then taint(fpp.vararg) end
    end
    function G7.fieldhit(f)
        if field_hit[f] then return end
        field_hit[f] = true
        if not escf then
            escf = {}
            for _, o in ipairs(esc) do
                for fk, fp in pairs(ofield[o] or NOTHING) do
                    local l = escf[fk]
                    if not l then l = {}; escf[fk] = l end
                    l[#l + 1] = fp
                end
            end
        end
        for _, fp in ipairs(escf[f] or NOTHING) do taint(fp) end
        if f:byte(1) ~= 1 and not G7.DYNHIT then
            G7.DYNHIT = true
            for _, o in ipairs(esc) do G7.escreaders(o); G7.cpsrchit(o) end
        end
    end
    -- (an escaped KEYED-COPY SOURCE is copied field by field, its OWN fields only: a hit field it lacks has no port, and
    -- the copy never wrote it. Its `[]`, tainted, reaches every target's `[]`, which their named loads read — a whole
    -- exact through `T2[k] = o[k]` after a store into a lost o, CART-1747; flowpath's cpdyn2)
    function G7.cpsrchit(o)
        if G7.CPAIR[o] then taint(ofp(o, '[]')) end
    end
    -- ★ O2 / C1 — WHAT THE OUTSIDE WRITES INTO AN OBJECT IT HOLDS (open mode, CART-1685): its DATA fields, not its
    -- function members (C1: a field holding a function, or a name the prototype chain supplies a method for); a
    -- METATABLE's fields are structure, not data (C3, RESEARCH.md §17.2). And under a NEW key — `M.other = …`, read back
    -- as `M[k]` — or with any object as a key: what a DYNAMIC load or a key enumeration reads of it is open. Not its
    -- `[]` cell, which every named load reads too: `o:m()` on an object an exported function makes keeps its answer.
    -- For the export reach (O2) and, CART-1783, what escapes later in the taint
    G7.OUTWD = {}
    function G7.protofn(o, f, seen)
        for c in pairs(protos[o] or NOTHING) do
            if not seen[c] then
                seen[c] = true
                local fp = ofield[c] and ofield[c][f]
                if fp then for y in each(fp) do if fnports[y] then return true end end end
                if G7.protofn(c, f, seen) then return true end
            end
        end
        return false
    end
    -- (CART-1784: o's field f is read ONLY through children whose own f holds a function — `M.mk_b` on M whose prototype
    -- is P: the lookup stops at M's member, which C1 says the outside does not replace, so what it writes into P.mk_b
    -- reaches none of these readers. A reader of o itself, or through a child whose f is data, keeps the taint)
    function G7.shadowed(o, f)
        local l = G7.VIA and rd[o] and rd[o][f]
        local v = l and G7.VIA[l]
        if not v or v.d then return false end
        for x in pairs(v.c) do
            local xp = ofield[x] and ofield[x][f]
            local fnf = false
            if xp and not top[xp] then for y in each(xp) do if fnports[y] then fnf = true; break end end end
            if not fnf then return false end
        end
        return next(v.c) ~= nil
    end
    function G7.outw(o, o2)
        if G7.OUTWD[o] or fnports[o] then return end
        -- (a host value escaping late — a string handed to a lost call — has no data fields the outside writes: its
        -- methods are the string library / the host API's, C2. Only an `open` host kind is a table)
        if not o2 and TNAME[o] and G7.hostkind(TNAME[o]) ~= 'open' then return end
        if not G7.MTS then
            G7.MTS = {}
            for _, fs in pairs(ofield) do local mp = fs['\1mt']; if mp then for x in each(mp) do G7.MTS[x] = true end end end
        end
        if G7.MTS[o] then return end
        G7.OUTWD[o] = true
        TCUR = o2 and 'O2: a data field of what outside code reaches from the exports — it may write it (open mode, CART-1685)'
            or 'the outside may write any DATA field of what escaped (C1, open mode)'
        -- (every name read from it has a field port — a load made it — so a key the tree never wrote is covered too)
        for _, f in ipairs(okeys(o)) do -- (field names in one order: CART-1834)
            local fp = ofield[o][f]
            if f:byte(1) ~= 1 and f ~= '{k}' and f ~= '[]' then
                local fn = false
                for x in each(fp) do if fnports[x] then fn = true; break end end
                if not (fn or G7.protofn(o, f, {}) or G7.shadowed(o, f)) then taint(fp) end
            end
        end
        if TNAME[o] or o == EXT or G7.XC[o] then return end
        local c = G7.TOBJC; G7.TOBJC = o
        for dst in pairs(rd[o] and rd[o]['[]'] or NOTHING) do taint(dst) end
        G7.TOBJC = c
        taint(ofp(o, '{k}'))
    end
    -- (an object that escapes DURING the taint — a lost call's argument — with its fields and prototypes, the rules
    -- that already fired applied to it: a store of .f through a tainted base, a call reaching any escaped function)
    function G7.escmore(o0, why)
        if escaped[o0] or o0 == EXT or G7.XC[o0] or G7.ISG[o0] or G7.NOESC[o0] then return end
        local q, i = { o0 }, 1
        escaped[o0] = true
        G7.EROOTC[o0] = 'escmore:' .. (why or '?')
        -- (its origin: the tainted port whose rule released it — CART-1900, as ESCREL records it for the dump)
        G7.EORIG[o0] = G7.EORIG[o0] or (type(TCUR) == 'number' and TCUR) or (type(TCUR) == 'table' and TCUR[1]) or nil
        if G7.ESCHO then G7.ESCHO[o0] = G7.HOCUR end
        -- (the tainted port whose rule released it, for the dump's pescport, CART-1824)
        if G7.ESCREL then G7.ESCREL[o0] = type(TCUR) == 'number' and TCUR or (type(TCUR) == 'table' and TCUR[1]) or nil end
        -- (what escapes LATE is written by the outside too: the CART-1776 rule, fired here as well, CART-1783 — in OPEN
        -- mode under C1, per object below: its data fields, not the `[]` cell every named load reads)
        if not open and not field_hit['[]'] then
            local tc = TCUR
            TCUR = 'the outside may write any field of what escaped'
            G7.fieldhit('[]')
            TCUR = tc
        end
        while i <= #q do
            local o = q[i]; i = i + 1
            esc[#esc + 1] = o
            G7.escreaders(o)
            if G7.DYNHIT then G7.cpsrchit(o) end
            -- (the hit fields and the parameters are tainted under THEIR rules' reasons — they had taken whatever port or
            -- seed set off the escape, CART-1824 — with that port as the link's parent, so a chain still walks back to why
            -- the object escaped: { port, rule })
            local tc = TCUR
            local tp = type(tc) == 'number' and tc or type(tc) == 'table' and tc[1] or nil
            local function why_(r) return tp and { tp, r } or r end
            local m = ofield[o] or NOTHING
            for _, fk in ipairs(okeys(o)) do -- (in one order, as above: CART-1834)
                local fp = m[fk]
                if escf then local l = escf[fk]; if not l then l = {}; escf[fk] = l end; l[#l + 1] = fp end
                if field_hit[fk] then TCUR = why_('the outside may write any field of what escaped'); taint(fp) end
                for x in each(fp) do if not escaped[x] and x ~= EXT and not G7.XC[x] and not G7.ISG[x] and not G7.NOESC[x] then escaped[x] = true; G7.EROOTC[x] = G7.EROOTC[o]; G7.EORIG[x] = G7.EORIG[x] or G7.EORIG[o]; if ESCAT then ESCAT[x] = ESCAT[x] or { o } end; q[#q + 1] = x end end
            end
            for c in pairs(protos[o] or NOTHING) do if not escaped[c] and not G7.ISG[c] and not G7.NOESC[c] then escaped[c] = true; G7.EROOTC[c] = G7.EROOTC[o]; G7.EORIG[c] = G7.EORIG[c] or G7.EORIG[o]; if ESCAT then ESCAT[c] = ESCAT[c] or { o } end; q[#q + 1] = c end end
            local fpp = fnports[o]
            if fpp then -- (escret, as above: an escaped function's returns and what it raises escape with it, CART-1753/1826)
                for _, r in pairs(G7.escouts(fpp)) do
                    for x in each(r) do if not escaped[x] and x ~= EXT and not G7.XC[x] and not G7.ISG[x] and not G7.NOESC[x] then escaped[x] = true; G7.EROOTC[x] = G7.EROOTC[o]; G7.EORIG[x] = G7.EORIG[x] or G7.EORIG[o]; if ESCAT then ESCAT[x] = ESCAT[x] or { o } end; q[#q + 1] = x end end
                end
            end
            if fpp and params_hit then TCUR = why_('an escaped function may be called with anything: its parameters'); G7.tparams(fpp) end
            TCUR = tc
            if open then local tc = TCUR; G7.outw(o); TCUR = tc end
        end
    end
    -- (package's tables the HOST reads — package.preload: require calls the loaders stored there — escape, CART-2030.
    -- Only one code STORED into: an escape is not local — the first one hits `[]` for every object in a closed solve and
    -- starts the outside's writes in an open one — and an untouched preload holds nothing require could run. Since
    -- CART-2043 each starts with the host's own entries, EXT under `[]`: that seed is no store — escaping on it lost the
    -- certificate of 22 of 361 flowpath fixtures that never touch package)
    for _, o in ipairs(G7.PKGHOST) do
        local stored = false
        for _, fp in pairs(ofield[o] or NOTHING) do
            if top[fp] then stored = true else for x in each(fp) do if x ~= EXT then stored = true; break end end end
            if stored then break end
        end
        if stored then G7.escmore(o, 'package-host-table') end
    end
    if G7.ANYLOAD and G7.EXP['loaded-globals'] then
        TCUR = 'code loaded at run time reads and writes every global by name (CART-1796)'
        for _, e in ipairs(G7.ENVL) do
            for _, nm in ipairs(okeys(e.GOBJ)) do
                local gp = ofield[e.GOBJ][nm]
                if type(nm) == 'string' and nm:byte(1) ~= 1 and nm ~= '[]' and nm ~= '{k}' then
                    taint(gp)
                    for o in each(gp) do G7.escmore(o, 'loaded-code-global') end
                end
            end
        end
    end
    G7.WHYNAT = 'a builtin reached by value with no model: a lost call (CART-1791)'
    -- ★ A MODEL THE DUMP COULD NOT INLINE IS NOT "NO MODEL" (CART-2032). In a dump a native's model runs only where its
    -- template inlines into a call — `assert` reached by a load as an __index handler has a model AND a template, but the
    -- load is no call: lost all the same (sound; flowpath refuses a native handler at parse time, D40), and its reason
    -- now says why
    G7.WHYNOSITE = 'a builtin with a model reached where the dump has no call to inline its template at (a metatable '
        .. 'handler a load runs): a lost call (CART-2032)'
    for _, e in ipairs(G7.NATLOST) do
        TCUR = e[4] and G7.WHYNOSITE or G7.WHYNAT
        for _, r in ipairs(type(e[1]) == 'table' and e[1] or { e[1] }) do taint(r) end
        local cs = G7.callsite(e[1])
        if TFROM then G7.HOCUR = { 'builtin-lost', cs } end
        for _, ap in ipairs(e[2]) do G7.handout('builtin-lost', cs, ap); for o in each(ap) do G7.escmore(o, 'builtin-alias-argument') end end
        G7.HOCUR = nil
        if e[3] then taint(e[3]) end
    end
    G7.WHYANY = 'a host function\'s declared `any` result: it may return what it was handed (CART-1790)'
    TCUR = G7.WHYANY
    for _, e in ipairs(G7.ANYT) do
        taint(e[1])
        local cs = G7.callsite(e[1])
        if TFROM then G7.HOCUR = { 'host-any', cs } end
        for _, ap in ipairs(e[2]) do G7.handout('host-any', cs, ap); for o in each(ap) do G7.escmore(o, 'any-result-argument') end end
        G7.HOCUR = nil
    end
    TCUR = 'a host summary\'s unknown source: a closure it returns, a path past its depth, a value from outside its file'
    for _, p in ipairs(G7.SUMTAINT) do taint(p) end
    TCUR = 'fuel: the solve stopped with this port unfinished'
    for _, p in ipairs(UNFIN) do taint(p) end
    -- (a guarded flow's chain test ran over prototypes the cut may have left incomplete)
    if OUT then for _, gf in ipairs(gfilters) do taint(gf[2]) end end
    for p in pairs(top) do
        if not (G7.RTOP and G7.RTOP[p]) then
            local gn = G7.TOPWHY and G7.TOPWHY[p]
            TCUR = gn and ('contract GN: _G.' .. gn .. ' is out of the named set (gn_exclude: a literal-keyed dynamic _G step reaches it)') or 'saturated (past CAP)'
            taint(p)
        end
    end
    TCUR = 'saturated (past CAP)'
    if G7.RTOP then
        TCUR = 'saturated (past CAP) in the reflection region'
        G7.REG, G7.RCAP, G7.RCAPD, G7.LOSTARG, G7.RESCT, G7.HSKIP = {}, { inspect = 0, mutate = 0, call = 0, handout = 0 }, {}, {}, {}, {}
        -- (a builtin reached by value with no model and a host function's `any` result are LOST calls too: their
        -- arguments are hand-outs. Their rules above escaped them by each(ap), which a region top's port does not
        -- list — a module the region handed to `w(mod)` stayed unescaped, CART-1856)
        for _, l in ipairs({ G7.NATLOST, G7.ANYT }) do for _, e in ipairs(l) do for _, ap in ipairs(e[2]) do G7.LOSTARG[ap] = true end end end
        -- (may an operand from top_'s holdings dispatch handler mm? The closure of what it held over cells and keys,
        -- cached per top; true where an object's metatable slot is saturated or tainted, or a metatable it lists holds
        -- anything under mm or under a dynamic key)
        G7.RCLOS = {}
        function G7.hdispatch(top_, mm)
            local q = G7.RCLOS[top_]
            if not q then
                q = {}
                local seen = {}
                for o in pairs(G7.RHB[top_] or NOTHING) do if not seen[o] then seen[o] = true; q[#q + 1] = o end end
                local i = 1
                while i <= #q do
                    local o = q[i]; i = i + 1
                    for _, f in ipairs(okeys(o)) do for x in each(ofield[o][f]) do if not seen[x] then seen[x] = true; q[#q + 1] = x end end end
                end
                G7.RCLOS[top_] = q
            end
            for _, o in ipairs(q) do
                local mp = ofield[o] and ofield[o]['\1mt']
                if mp then
                    if top[mp] or tainted[mp] then return true end
                    for m in each(mp) do
                        local mf = ofield[m]
                        for _, k in ipairs({ mm, '[]' }) do
                            local hp = mf and mf[k]
                            if hp and (top[hp] or tainted[hp] or pts[hp] ~= nil) then return true end
                        end
                    end
                end
            end
            return false
        end
        -- (the region BIT only from a top that held a table or a function: past a top of names alone, a store, a call
        -- or a hand-out meets no reflected object, and the ordinary rules cover what the port is — its taint stays 'r')
        G7.TMODE = 'r'
        for p in sorted(G7.RTOP) do G7.TREG = G7.RHT[p] and { [p] = true } or nil; taint(p) end
        G7.TMODE, G7.TREG = true, nil
    end
    -- (an ESCAPED function may be called with anything by whatever reached it — the E-reading's closure: its parameters
    -- are tainted from the start, not only once a call through a lost callee is seen. Every real corpus has one, so
    -- params_hit fired anyway; a program without one left an escaped method's parameter whole, CART-1768)
    -- (and the OUTSIDE writes into what escaped — data fields, references to other escaped tables among them; C1 forbids
    -- replacing function members only: `[]` is hit once anything escapes. Tree code's dynamic store through a lost base
    -- had been the only trigger; the corpora have one, a small program did not, CART-1776)
    if #esc > 0 and not field_hit['[]'] then
        TCUR = 'the outside may write any field of what escaped'
        G7.fieldhit('[]')
    end
    if #esc > 0 then
        TCUR = 'an escaped function may be called with anything: its parameters'
        params_hit = true
        for _, o in ipairs(esc) do local fpp = fnports[o]; if fpp then G7.tparams(fpp) end end
    end
    TCUR = 'a file chunk\'s `...`: what its host passes (CART-1822)'
    for _, p in pairs(G7.CHUNKVA) do taint(p) end
    TCUR = 'a handler the host calls: the values the host passes it (after a receiver — CART-1955 — or all of them, jit.attach, CART-1972)'
    for _, p in ipairs(G7.HANDLERVA) do taint(p) end
    TCUR = 'sinf'
    if not G7.EXP['sinf-untainted'] then for r in pairs(sinf) do taint(r) end end
    TCUR = 'self seeded from its method declaration: the host may call it with another object'
    for r in pairs(G7.SSEED) do taint(r) end
    G7.WHYX = 'handed to unknown code (load, a module outside the tree): it may write any field'
    TCUR = G7.WHYX
    for o in pairs(XESC) do
        if G7.NOESC[o] then goto nextx end -- (a builtin, a library: unknown code does not patch them — C2, CART-1791)
        PINC[o] = PINC[o] or G7.EXTCALL
        for _, f in ipairs(okeys(o)) do taint(ofield[o][f]) end -- (in one order, CART-1834)
        G7.TOBJC = o
        for f, l in sorted(rd[o] or NOTHING) do if f ~= NS then for dst in pairs(l) do taint(dst) end end end
        G7.TOBJC = nil
        ::nextx::
    end
    TCUR = 'O2: a data field of what outside code reaches from the exports — it may write it (open mode, CART-1685)'
    if open and G7.REACH then
        for o in pairs(G7.REACH) do G7.outw(o, 'O2') end
    end
    TCUR = 'open: reachable from an export, an outside caller may fill it'
    -- ★ OPEN REACHES PAST THE EXPORTS (CART-1652): a caller outside the tree gets more than the module's functions —
    -- what they RETURN, and those objects' fields and methods — and calls those methods with objects it got the same
    -- way: `M.b():go()` runs A:go with a B instance the tree never builds, where the tree only calls `M.a():go()`.
    -- Every function reachable from the exports that way has parameters an outside caller may fill: tainted
    if open then
        local seen, q = {}, {}
        local function reach(o) if not seen[o] then seen[o] = true; q[#q + 1] = o end end
        for _, mp in ipairs(modports) do for o in each(mp) do reach(o) end end
        local i = 1
        while i <= #q do
            local o = q[i]; i = i + 1
            for _, fp in pairs(ofield[o] or NOTHING) do for x in each(fp) do reach(x) end end
            for c in pairs(protos[o] or NOTHING) do reach(c) end
            local fpp = fnports[o]
            if fpp then
                G7.tparams(fpp)
                for _, r in pairs(fpp.rets or { fpp.ret }) do for x in each(r) do reach(x) end end
            end
        end
    end
    -- ★ A HANDLER PORT IS MISSING NOTHING WHERE NO METATABLE CAN HOLD THE HANDLER (CART-1699): the metamethod routes
    -- load `x.\1mt.__add` off every operand — a tainted operand taints the load, and the call through it would taint
    -- its results: every `a .. b` on a hedged string went partial (typed RIGHT 122 -> 16 on the runtime oracle). A
    -- handler can only sit in a METATABLE (an object setmetatable stored); while no metatable's field under that name
    -- or a dynamic key holds anything, and no metatable port or field is saturated or tainted, the handler port cannot
    -- have lost a function: its calls and stores are PARKED. After the loop drains, a name that became possible
    -- releases its ports and the loop runs again — possibility only grows. (The metatables were never RECORDED until
    -- CART-1707: no name was ever possible, no parked port was released — a cap-cut metatable answered a whole exact.
    -- Recording them: 72 whole exact answers partial on the runtime-oracle tree, 0 wrong either way)
    local ALLOW, METAPEND = {}, {}
    local function meta_possible(mm)
        -- (a metatable slot stored through a lost base, `setmetatable(T, mt)` with T lost, gives ANY escaped table ANY
        -- escaped metatable; a hit of mm (or `[]`) puts any escaped value in that metatable's handler. Recorded
        -- metatables alone missed it, and a call through an escaped table kept an untainted result, CART-1751)
        if field_hit['\1mt'] and (field_hit[mm] or field_hit['[]']) then return true end
        for _, ms in ipairs(MTSTORES) do
            local vp = ms[2]
            if top[vp] or tainted[vp] then return true end
            for x in each(vp) do
                local m = ofield[x]
                for _, k in ipairs({ mm, '[]' }) do
                    local fp = m and m[k]
                    if fp and (top[fp] or tainted[fp] or pts[fp] ~= nil) then return true end
                end
            end
        end
        return false
    end
    ::drain::
    while #twork > 0 do
        local p = G7.tpop()
        if G7.TSTEP then G7.STEP = (G7.STEP or 0) + 1 end
        TCUR = p
        -- (a top whose holdings ESCAPED — G7.RESCT — is covered by the ordinary taint: it is no longer followed)
        G7.TMODE, G7.TREG, G7.HNOCALL = tainted[p], nil, nil
        if G7.REG and G7.REG[p] then for top_ in pairs(G7.REG[p]) do if not G7.RESCT[top_] then G7.TREG = G7.TREG or {}; G7.TREG[top_] = true end end end
        for q in sit(succ[p]) do taint(q) end
        if fowner[p] then readers(fowner[p], fname[p], taint) end
        do local LREC, i = G7.LREC, loads[p]; i = i and LREC[i + 3]; while i do taint(LREC[i + 1]); if i == loads[p] then break end; i = LREC[i + 3] end end
        local mm = METAH[p]
        if mm and not ALLOW[mm] then
            local l = METAPEND[mm]
            if not l then l = {}; METAPEND[mm] = l end
            l[#l + 1] = p
            goto parked
        end
        if G7.TREG then
            -- (the capability gate: a region port that a store or keyed copy writes through, a call is made through, or a
            -- lost call is handed falls back to an escaping saturation — its region bound does not cover what that does.
            -- After the park: a handler no metatable can hold yet — `__eq` of a comparison — is no call made, until its
            -- name is released. The self tree's one region call was `idx ~= val` in self_oracle's value walker)
            local cap = (stores[p] or G7.COPY[p]) and 'mutate' or calls[p] and 'call' or G7.LOSTARG[p] and 'handout'
            if not cap then
                if not G7.RCAPD[p] then G7.RCAPD[p] = true; G7.RCAP.inspect = G7.RCAP.inspect + 1 end
            else
                if G7.RCAPD[p] ~= cap then
                    if G7.RCAPD[p] == true then G7.RCAP.inspect = G7.RCAP.inspect - 1 end
                    G7.RCAPD[p] = cap; G7.RCAP[cap] = G7.RCAP[cap] + 1
                end
                -- (what the tops it carries held: this port may hold any of them. An OPERATOR's handler — a call through
                -- METAH[p] — runs only for an operand whose metatable holds that key: a top whose objects, and what
                -- their cells and keys hold, have none such is no call — `name .. '.' .. k` over a module's keys, where
                -- the tree's one __concat is hazard.lua's (flowpath on CART-1817; its checker's handlersB / nhOK).
                -- Decided again after every drain, G7.HSKIP: a metatable slot may be tainted later. A handler port the
                -- region alone reached, with no top that may dispatch, makes NO call: the lost-call rules skip it,
                -- G7.HNOCALL — its operands were handed to the handler, and escaped the region)
                local esc_, tr, tm = false, G7.TREG, G7.TMODE
                G7.TREG, G7.TMODE = nil, true -- (an escape taints as the ordinary taint does: no region mark, not 'r')
                for top_ in pairs(tr) do
                    if cap == 'call' and METAH[p] and not G7.hdispatch(top_, METAH[p]) then
                        G7.HSKIP[#G7.HSKIP + 1] = { p, top_, METAH[p] }
                    else
                        esc_ = true
                        if os.getenv('RGDBG') and G7.LOCP and tostring(G7.LOCP[p]):find('agent.lua') and tostring(G7.LOCP[top_]):find('mixalg.lua:63') then
                            local q, n = p, 0
                            local f = io.open(os.getenv('RGDBG'), 'w')
                            while q and n < 80 do n = n + 1
                                local w = G7.RF and G7.RF[q] and G7.RF[q][top_]
                                f:write(tostring(q), '\t', tostring(type(q) == 'number' and G7.LOCP[q]), '\t', type(w) == 'table' and ('{' .. tostring(w[1]) .. ' ' .. tostring(w[2]) .. '}') or tostring(w), '\n')
                                if type(w) == 'table' then q = w[1] elseif type(w) == 'number' then q = w else q = nil end
                            end
                            f:close()
                        end
                        G7.RESCT[top_] = true
                        for o in pairs(G7.RHB[top_]) do G7.escmore(o, 'region-' .. cap) end
                    end
                end
                G7.TREG, G7.TMODE = tr, tm
                if esc_ then
                    if G7.TMODE == 'r' then
                        tainted[p] = true; G7.TMODE = true
                        if TFROM then TFROM[p] = 'a region port ' .. (cap == 'mutate' and 'written through' or cap == 'call' and 'called through' or 'handed to a lost call') .. ': what the region held escapes' end
                    end
                elseif G7.TMODE == 'r' then G7.HNOCALL = true end
                TCUR = p
            end
        end
        local si = stores[p]
        si = si and G7.SREC[si + 2]
        while si do
            local f, sv = G7.SREC[si], G7.SREC[si + 1]
            if si == stores[p] then si = nil else si = G7.SREC[si + 2] end
            if not field_hit[f] then
                if TFROM then TCUR = { p, 'a store of .' .. tostring(f) .. ' through it reaches that field of EVERY escaped object' } end
                G7.fieldhit(f)
                TCUR = p
            end
            -- (and what it stores ESCAPES: written into an object the solve no longer follows, it may be read — and a
            -- function called — wherever that object goes. `t.f = g` through a saturated t left g's parameters whole, and a
            -- call through a tainted H.f that ran g answered a whole exact, CART-1732)
            for o in each(sv) do G7.escmore(o, 'stored-through-lost-base') end
        end
        -- (a KEYED COPY through a port the solve lost objects of: a lost TARGET may have received every field the source
        -- holds — the store rule, per field; a lost SOURCE may have held anything under any key, CART-1726)
        for _, r in ipairs(G7.COPY[p] or NOTHING) do
            if p == r[1] then
                for s0 in each(r[2]) do
                    -- (what the copy writes escapes with its target, as a store's value does — CART-1732)
                    for _, f in ipairs(okeys(s0)) do if f:byte(1) ~= 1 then for o in each(ofield[s0][f]) do G7.escmore(o, 'copied-into-lost-target') end end end
                    for f in sorted(G7.copykeys(s0)) do
                        if f:byte(1) ~= 1 and not field_hit[f] then
                            if TFROM then TCUR = { p, 'a keyed copy of .' .. tostring(f) .. ' into it reaches that field of EVERY escaped object' } end
                            G7.fieldhit(f)
                            TCUR = p
                        end
                    end
                end
            end
            if p == r[2] then for o in each(r[1]) do taint(ofp(o, '[]')) end end
        end
        -- ★ A CALL THROUGH A TAINTED LOAD OF `.f` MAY REACH ANY FUNCTION STORED AS `.f` (CART-1696): the load's base was
        -- cut short, so the method it would have read need not be ESCAPED — a class method sitting in its prototype's
        -- field never reaches a saturated port when the instances that would read it were dropped upstream. arktype:
        -- CompiledFunction.return's `this` held 3 objects untainted at CAP 64, the answer through it a WHOLE exact that
        -- CAP 256 widened to a set. Every function held under that field name BY A GLOBALS TABLE has its parameters
        -- tainted. Only _G's: a lost load's base holds escaped objects, whose functions the params rule already covers,
        -- or _G, which never escapes (the contract). Every function anywhere was the rule until flowpath's rule dialog
        -- (CART-1697): `fhitg`, 0 wrong in routegen's 8,000 candidates, -21% partial answers on vimruntime and -10% on
        -- the repo. What the full rule had covered beyond _G was coincidence, now covered by the direct rules: the
        -- handler key (CART-1750) and the parked __call (CART-1751)
        if calls[p] and not G7.HNOCALL then
            -- (a binary search over the load records, appended in result-port order - checked once, the table if not)
            if G7.LDMONO == nil then
                local LREC, last = G7.LREC, -math.huge
                G7.LDMONO = true
                for i = 1, #LREC, 4 do local d = LREC[i + 1]; if d <= last then G7.LDMONO = false; break end; last = d end
            end
            if not G7.LDMONO and not loadf then
                loadf = {}
                local LREC = G7.LREC
                for _, i0 in pairs(loads) do local i = LREC[i0 + 3]; while true do loadf[LREC[i + 1]] = LREC[i]; if i == i0 then break end; i = LREC[i + 3] end end
            end
            local f
            if G7.LDMONO then
                local LREC = G7.LREC
                local lo, hi = 0, #LREC / 4 - 1
                while lo <= hi do
                    local mid = math.floor((lo + hi) / 2)
                    local d = LREC[4 * mid + 2]
                    if d == p then f = LREC[4 * mid + 1]; break elseif d < p then lo = mid + 1 else hi = mid - 1 end
                end
            else f = loadf[p] end
            if f and not fhit[f] then
                fhit[f] = true
                if TFROM then TCUR = { p, 'a call through it may reach any function stored as .' .. tostring(f) .. ': their parameters' } end
                -- (field name -> the functions held under it, built once: the solve is done, the sets are final. The
                -- scan of every object's fields per name hit was the taint phase's top line, ~19 s on WoW w2)
                if not G7.FNF then
                    G7.FNF = {}
                    for o, m in pairs(ofield) do
                        if G7.ISG[o] or G7.EXP['fhit-all'] then
                            for fk, fp in pairs(m) do
                                if not top[fp] then
                                    for x in each(fp) do
                                        if fnports[x] then local l = G7.FNF[fk]; if not l then l = {}; G7.FNF[fk] = l end; l[#l + 1] = x end
                                    end
                                end
                            end
                        end
                    end
                end
                local function hit(l) for _, x in ipairs(l) do G7.tparams(fnports[x]) end end
                if f == '[]' then for _, l in sorted(G7.FNF) do hit(l) end
                elseif G7.FNF[f] then hit(G7.FNF[f]) end
                TCUR = p
            end
        end
        if calls[p] and not params_hit and not G7.HNOCALL then
            params_hit = true
            if TFROM then TCUR = { p, 'a call through it may reach ANY escaped function: their parameters' } end
            for _, o in ipairs(esc) do local fpp = fnports[o]; if fpp then G7.tparams(fpp) end end
            TCUR = p
        end
        local ci = not G7.HNOCALL and calls[p] or nil
        ci = ci and G7.CREC[ci + 4]
        while ci do
            local CREC = G7.CREC
            local cl = { CREC[ci], CREC[ci + 1], CREC[ci + 2], CREC[ci + 3] }
            if type(cl[1]) == 'number' then cl[1] = G7.argsat(cl[1]) end
            for k = 2, 4 do if cl[k] == false then cl[k] = nil end end
            if ci == calls[p] then ci = nil else ci = CREC[ci + 4] end
            -- (a call the solve lost HANDS ITS ARGUMENTS to whatever it may reach — any escaped function, whose stores
            -- reach escaped objects: the arguments escape too. A call bound during the solve, not at the walk, is cut
            -- before it binds: `put(y)` through a callee port left queued never wrote y's table, CART-1706 / 1715)
            if TFROM then TCUR = { p, 'a call through it hands its arguments to whatever it may reach: they escape' } end
            -- (CART-1859: an entry point, by why its callee was lost — it may hold unknown code's EXT, it saturated, or it
            -- was tainted)
            local lk = 'lost-call:tainted'
            if top[p] then lk = 'lost-call:saturated' else for o in each(p) do if o == G7.EXT or G7.XC[o] then lk = 'lost-call:ext'; break end end end
            local cs = G7.callsite(cl[2])
            -- (CART-1872: a SITE CONTRACT HOLDS AT A LOST CALL too — the default a contract means: the call at its site
            -- writes nothing it is handed, whatever its callee port holds. Its arguments go to the contract's code alone
            -- and escape nothing; a function among them is called with unknown arguments unless no-callback. The callee
            -- may still be anything — its results and its errors stay tainted. It had handed them to every escaped
            -- function past the contract: on self no per-site contract could win an answer, 1,935 sites contracted won 0).
            -- Not past CAP: a SATURATED callee is the analysis's own loss — any tree function it lost, not unknown code —
            -- and a contract lapses there, as its callback sink does (self: its 324 sites contracted won 1)
            local c = cs and lk ~= 'lost-call:saturated' and G7.sitecon(cs)
            if c then G7.cmet(c, cs) end
            for _, ap in ipairs(cl[1]) do
                if c then
                    G7.handout('contract:' .. c.rec.id, cs, ap)
                    if not c.nocb then for o in each(ap) do local fpp = fnports[o]; if fpp then G7.tparams(fpp) end end end
                else
                    G7.handout(lk, cs, ap)
                    for o in each(ap) do G7.escmore(o, 'lost-call-argument') end
                    if G7.LOSTARG and not G7.LOSTARG[ap] then G7.LOSTARG[ap] = true; if G7.REG[ap] then G7.tpush(ap) end end
                end
            end
            TCUR = p
            if type(cl[2]) == 'table' then for _, r in ipairs(cl[2]) do taint(r) end else taint(cl[2]) end
            if cl[4] then taint(cl[4]) end -- (a callee the solve lost may raise anything)
        end
        do local AREC, ai = G7.AREC, ARGERR[p]; ai = ai and AREC[ai + 1]; while ai do taint(AREC[ai]); if ai == ARGERR[p] then break end; ai = AREC[ai + 1] end end -- (a callback the solve lost may raise anything)
        for _, fl in ipairs(filters[p] or NOTHING) do taint(fl[1]) end
        for _, d in ipairs(gf_of[p] or NOTHING) do taint(d) end
        for _, mf in ipairs(mflows[p] or NOTHING) do taint(mf[2]) end
        for _, t in ipairs(protos_rev[p] or NOTHING) do
            -- (its __index SOURCE is incomplete, so o's prototype chain may be: o is PROTOTYPE-INCOMPLETE — the
            -- verdict walks protos[o] directly, CART-1709; a function target takes no Lua link, CART-1838)
            local nofn = LUAIDX[p] and not G7.DBGMT[t]
            for o in each(t) do if not (nofn and fnports[o]) then
                PINC[o] = PINC[o] or p
                for f, l in pairs(rd[o] or NOTHING) do if f ~= NS then for dst in pairs(l) do taint(dst) end end end
            end end
        end
        ::parked::
    end
    G7.TMODE, G7.TREG = true, nil
    do -- (release the handler names that became possible, and drain again)
        local released = false
        -- (a load or store whose base may hold an ESCAPED table — the base tainted, or listing an escaped non-host table —
        -- meets that table's metatable, any escaped one under the E-reading: once an __index (__newindex) handler is
        -- possible it may run and raise, so the access's error port is tainted. CART-1762 (a lost base's loads),
        -- CART-1769 (a listed escaped object, and stores). The accesses in walk order: G7.LDL / G7.STL)
        local function escbase(x)
            if tainted[x] then return true end
            for o in each(x) do if escaped[o] and not TNAME[o] and not fnports[o] and o ~= EXT and not G7.XC[o] and not G7.ISG[o] then return true end end
            return false
        end
        -- (each rule its OWN reason: they had tainted with a stale TCUR — the last drained port or seed — so the first
        -- cause pointed at an unrelated port, CART-1824)
        TCUR = 'an access through a base that may hold an escaped table may run its escaped handler and raise (CART-1762/1769)'
        for _, ev in ipairs { { '__index', G7.LDL }, { '__newindex', G7.STL } } do
            if ALLOW[ev[1]] or meta_possible(ev[1]) then
                local L = ev[2]
                for j = 1, #L, 2 do
                    local ep = L[j + 1]
                    if ep == false then ep = nil end
                    if not tainted[ep] and escbase(L[j]) then taint(ep); released = true end
                end
            end
        end
        -- (a dynamic load `t[k]` through a base that may hold an ESCAPED table runs that table's escaped __index handler
        -- with k: k's objects escape, as a lost call's arguments do, CART-1764)
        if ALLOW['__index'] or meta_possible('__index') then
            TCUR = 'a dynamic load through a base that may hold an escaped table hands its key to the escaped __index (CART-1764)'
            for _, dl in ipairs(G7.DYNL) do
                local x, kp = dl[1], dl[2]
                local eb = tainted[x]
                if not eb then for o in each(x) do if escaped[o] then eb = true; break end end end
                if eb then
                    -- (not a NATIVE: it never escapes, so escmore leaves it unmarked and `released` re-ran the drain forever —
                    -- a string-library native as a key hung vimruntime's solve, CART-1793)
                    for o in each(kp) do if not escaped[o] and o ~= EXT and not G7.XC[o] and not G7.ISG[o] and not G7.NOESC[o] then G7.escmore(o, 'dynamic-load-key'); released = true end end
                end
            end
        end
        -- (refl-scope: a handler call skipped for a top whose objects hold no such handler — again, every round)
        if G7.HSKIP and #G7.HSKIP > 0 then
            local keep = {}
            for _, sk in ipairs(G7.HSKIP) do
                local t_ = sk[2]
                if not G7.RESCT[t_] then
                    if G7.hdispatch(t_, sk[3]) then
                        G7.RESCT[t_] = true; TCUR = sk[1]
                        for o in pairs(G7.RHB[t_]) do G7.escmore(o, 'region-call') end
                        G7.tpush(sk[1]) -- (its call rules, skipped while no handler could run)
                        released = true
                    else keep[#keep + 1] = sk end
                end
            end
            G7.HSKIP = keep
        end
        -- (a metatable guard's DROPPED object whose metatable slot unknown code may reach — the object or a metatable of it
        -- escaped, or the slot / its __metatable field tainted — may pass: the E-reading's ⊤ cell, passB. x is tainted)
        for _, mf in ipairs(G7.MFILT) do
            if not tainted[mf[2]] and not mf.wide then
                for o in each(mf[1]) do
                    if not mf[4][o] then
                        local mp = ofield[o] and ofield[o]['\1mt']
                        local hit = escaped[o] or (mp and tainted[mp])
                        if not hit and mp then
                            for m in each(mp) do
                                local mm = ofield[m] and ofield[m]['__metatable']
                                if escaped[m] or (mm and tainted[mm]) then hit = true; break end
                            end
                        end
                        if hit then TCUR = 'a metatable guard over an object whose metatable unknown code may set (filterMeta)'; taint(mf[2]); released = true; break end
                    end
                end
            end
        end
        for nm, ports in pairs(METAPEND) do
            if not ALLOW[nm] and meta_possible(nm) then
                ALLOW[nm] = true; released = true
                for _, q in ipairs(ports) do G7.tpush(q) end
            end
        end
        if released then goto drain end
    end
    local partial_hit -- (set by targets: a field port it read was tainted)
    -- (a PORT as a reader names it — a global / module name, `field <object>.f`, `param i of <fn>`, else `port N`. Memoized:
    -- a partial answer's escape origin is labelled with it, CART-1900; opts.explain's taint paths too)
    -- (on G7, not locals: this builder is at Lua's local limit, CART-2042)
    G7.PLS = { labels = {} } -- (port_label's memo: labels, and the name / parameter maps it builds once)
    function G7.port_label(q)
        if q == nil then return nil end
        local P = G7.PLS
        local l = P.labels[q]
        if l then return l end
        if not P.named_of then P.named_of = {}; for k, x in pairs(named) do P.named_of[x] = k end end
        if q == G7.EXTCALL then l = 'unknown code (what the tree hands to code outside it)'
        elseif P.named_of[q] then l = tostring(P.named_of[q])
        elseif fowner[q] then l = 'field ' .. tostring(obinfo[fowner[q]] or fowner[q]) .. '.' .. tostring(fname[q])
        else
            if not P.parof then
                P.parof = {}
                for o, f in pairs(fnports) do for i, pp in ipairs(f.params or NOTHING) do P.parof[pp] = P.parof[pp] or { i, o } end end
            end
            local pp = P.parof[q]
            l = pp and ('param ' .. pp[1] .. ' of ' .. tostring(obinfo[pp[2]] or pp[2])) or ('port ' .. tostring(q))
        end
        P.labels[q] = l
        return l
    end
    -- ★ WHY A PARTIAL ANSWER IS PARTIAL (CART-1900): the escaped object it rests on — the receiver object that lacked the
    -- member, else any escaped object the receiver holds — its escape CLASS (G7.EROOTC: which remedy) and ORIGIN (G7.EORIG:
    -- where; one fix there clears every answer behind it). A partial that read only a TAINTED port names that port
    -- -> { class, origin = port, at = its label, object = the object's label, loc = 'file:line' where the walk made the
    -- port — only where the solve keeps port locations (the dump, experiment `loc`): one per port is too much for every
    -- solve, and a named port's label already says where } | nil
    function G7.partial_reason(recvs, pesc, tport)
        local o = pesc
        if not o then
            for _, r in ipairs(recvs) do
                for x in each(r) do if escaped[x] then o = x; break end end
                if o then break end
            end
        end
        if o then
            local org = G7.EORIG[o]
            return { class = G7.EROOTC[o] or 'saturated', origin = org, at = G7.port_label(org), object = tostring(obinfo[o] or o),
                loc = G7.LOCP and org and G7.LOCP[org] or nil }
        end
        if type(tport) == 'number' then return { class = 'tainted', origin = tport, at = G7.port_label(tport), loc = G7.LOCP and G7.LOCP[tport] or nil } end
        return nil
    end
    -- ── the verdicts ────────────────────────────────────────────────────────────────────────────────
    local verdicts = {}
    local stats = { probes = #probes, exact = 0, narrowed = 0, string = 0, typed = 0, unknown = 0, none = 0, same = 0, loadvisits = LOADV, instances = INSTN, fuel_cut = OUT and #UNFIN or nil, handlers = G7.HANDLERCALLS, hostcalls_hooks = G7.HOOKCALLS, hgskip = G7.HGSKIP,
        files = #files, ports = N, objects = NO, fedk_skips = G7.FEDKN }
    stats.vinstances = G7.VINSTN
    stats.unknown_code = G7.XESCN -- (objects handed to unknown code, with their fields and prototypes: CART-1707 / 1850)
    -- (refl-scope: what the region taint inspected, and the capabilities that fell back — DIAGNOSTIC counts: which port a
    -- capability is first seen at depends on the drain order, string-keyed walks among it; which tops escape does not)
    stats.rcap = G7.RCAP
    stats.dyngn = G7.DYNGN
    if G7.RCAP then -- (and the region tops: all, those that held a table or a function, those whose holdings escaped)
        local n, h, e = 0, 0, 0
        for p in pairs(G7.RTOP) do n = n + 1; if G7.RHT[p] then h = h + 1 end; if G7.RESCT[p] then e = e + 1 end end
        G7.RCAP.tops, G7.RCAP.tops_held, G7.RCAP.tops_escaped = n, h, e
    end
    local function targets(o, m, out, seen)
        if seen[o] then return false end
        seen[o] = true
        local p = ofield[o] and ofield[o][m]
        if p and tainted[p] then partial_hit = partial_hit or p end
        if PINC[o] then partial_hit = partial_hit or PINC[o] end -- (a prototype it may lack holds m too)
        if p and top[p] then G7.LKP = G7.LKP or p; return true end -- (the field past CAP: an unknown answer's cause, CART-1877)
        if p then for x in each(p) do out[x] = out[x] or p end end -- (each target -> the field port it was read at)
        local t = false
        for c in pairs(protos[o] or NOTHING) do
            -- (a prototype that is UNKNOWN CODE'S value — `new Proxy(…)`, `new Map()`: an instance of a host constructor —
            -- may hold any member: no claim, CART-2171. It had answered none, as an instance of an empty class)
            -- (and a CONTRACT's object the same — its members are unknown code's, CART-1880; the walk records which
            -- prototype it was, for R.unknown_of)
            if c == EXT or G7.XC[c] then t = true; G7.LKX = G7.LKX or { c, o } else t = targets(c, m, out, seen) or t end
        end
        return t
    end
    -- (does o — or its prototype chain — hold functions under a key the walk could not name, `t[k] = f`? A computed-key
    -- port the solve lost values of may hold one too: the answer is partial)
    -- (notaint: the presence half only — a walker probe asks whether a function IS there, CART-2167; whether a tainted
    -- computed-key port may hide one is a decision for JS's escape reading, CART-2169)
    local function dynfn(o, seen, notaint)
        if seen[o] then return false end
        seen[o] = true
        local p = ofield[o] and ofield[o]['[]']
        if p and tainted[p] and not notaint then partial_hit = partial_hit or p end
        if p then for x in each(p) do if fnports[x] or x == EXT or G7.XC[x] then G7.LKD = G7.LKD or p; return true end end end
        for c in pairs(protos[o] or NOTHING) do if dynfn(c, seen, notaint) then return true end end
        return false
    end
    -- (the string library's members the TREE stored, every environment's — what a string receiver's method may be,
    -- CART-1812: into out; G7.SSAT when the library may hold it under a computed key or past CAP)
    function G7.strmembers(member, out)
        G7.SSAT = false
        local any = false
        for _, e in ipairs(G7.ENVL or NOTHING) do
            if e.STRLIB then
                local mine = {}
                if targets(e.STRLIB, member, mine, {}) or dynfn(e.STRLIB, {}) then G7.SSAT = true end
                for x, q in pairs(mine) do out[x] = q; any = true end
            end
        end
        return any
    end
    stats.partial = 0
    function G7.lkwhy(out) -- (a G7 field: build is at Lua's 200 locals)
        local why
        for x, q in pairs(out) do if (x == EXT or G7.XC[x]) and (not why or x < why[2]) then why = { 'member', x, q } end end
        why = why or (G7.LKX and { 'proto', G7.LKX[1], G7.LKX[2] }) or (G7.LKP and { 'lookup-saturated', G7.LKP })
            or (G7.LKD and { 'computed-key', G7.LKD })
        if not why then
            for x, q in pairs(out) do
                if fnports[x] and tostring(obinfo[x]):find('^ts:') and (not why or x < why[2]) then why = { 'unmapped-function', x, q } end
            end
        end
        return why or { '?' }
    end
    -- (one answer per CALL: a call walked in several context instances has a receiver in each — its answer is over all)
    local groups, gorder = {}, {}
    for _, pr in ipairs(probes) do
        local g = groups[pr.c]
        if not g then g = { pr = pr, recvs = {} }; groups[pr.c] = g; gorder[#gorder + 1] = g end
        g.recvs[#g.recvs + 1] = pr.recv
    end
    stats.probes = #gorder
    for _, g in ipairs(gorder) do
        local pr = g.pr
        local kind, v
        partial_hit = false; G7.PESC = nil; G7.LKP, G7.LKD, G7.LKX = nil, nil, nil
        local anyunk, anyobj = false, false
        for _, r in ipairs(g.recvs) do
            if tainted[r] then partial_hit = partial_hit or r end
            if top[r] or has(r, EXT) or G7.hasxc(r) then anyunk = true end
            if pts[r] ~= nil then anyobj = true end
        end
        if anyunk then kind = 'unknown'
        elseif not anyobj then kind = 'none'
        else
            local out, sat, tyname, other = {}, false, nil, false
            local recvobjs = {}
            for _, r in ipairs(g.recvs) do for o in each(r) do recvobjs[#recvobjs + 1] = o end end
            for _, o in ipairs(recvobjs) do
                local tn = TNAME[o]
                if tn then
                    -- (a STRING is the receiver only for a string-library member: `("x"):finish()` indexes nil and raises — the
                    -- program that got past the call did not hold a string there, CART-1690. pcall's error values,
                    -- strings and error tables, reach every `local ok, v = pcall(…)`'s v: this keeps them off v:parse())
                    if PSIGS[tn .. '#' .. pr.member] then tyname = tn end
                    -- (a string's method is ALSO what the tree stored in the string library — `string.m = f; ("x"):m()`
                    -- runs f, and the solve's callee holds it: the answer had dropped it, a wrong whole {B.m}, CART-1812)
                    if tn == 'string' and G7.strmembers(pr.member, out) then other = true end
                    if tn == 'string' and G7.SSAT then sat = true end
                else
                    local mine = {}
                    if targets(o, pr.member, mine, {}) then sat = true end
                    -- (it may hold the member under a key the walk could not name — a function stored by a COMPUTED key, on it
                    -- or a prototype: no claim. Also where it has the member BY NAME: `M[op] = D[op]` overrides M.generalize
                    -- when op is 'generalize', and a named load reads those stores too — 394 exact answers on the repo read
                    -- only the named field, 101 wrong at runtime, CART-1726)
                    if dynfn(o, {}) then sat = true
                    elseif not next(mine) and escaped[o] then
                        -- (it may have gained the member where the solve no longer follows it)
                        partial_hit = partial_hit or true; G7.PESC = G7.PESC or o -- (kept: a tainted port found first is the answer's ptport, CART-1824)
                    end
                    if next(mine) then
                        other = true
                        for x in pairs(mine) do out[x] = mine[x] end
                    end
                    -- ★ AN OBJECT WITHOUT THE MEMBER IS NOT THIS CALL'S RECEIVER (CART-1643): `x:find()` on it would
                    -- raise, so a program that gets past the call did not hold it there. The exact answer always
                    -- read the call that way (only the objects that HAVE the member give targets); a string beside
                    -- such tables read `none`, and 275 of lua/cartograph's 566 non-empty `none` receivers were that
                end
            end
            local fns, unknown, ids = {}, sat, {}
            for x in pairs(out) do
                if x == EXT or G7.XC[x] then unknown = true
                elseif fnports[x] then
                    -- (one id, many objects: a context instance's nested function is a new object under the original's id —
                    -- the answer is one target, CART-1842)
                    local id = obinfo[x]
                    if tostring(id):find('^ts:') then unknown = true elseif not ids[id] then ids[id] = true; fns[#fns + 1] = id end
                end
            end
            table.sort(fns)
            -- (WHY THE LOOKUP is unknown, for R.unknown_of, CART-1877: unknown code's value read as the member — an entry;
            -- else the analysis's own loss — a field past CAP, a function under a computed key, a function with no node)
            if unknown and G7.XARR then G7.LKU[pr.c] = G7.lkwhy(out) end
            if unknown then kind = 'unknown'
            elseif tyname and not other then kind = tyname == 'string' and 'string' or 'typed'; v = { kind = kind, type = tyname }
            elseif tyname or #fns == 0 then kind = 'none'
            else
                -- (the answer is the FLOW's set, whatever the name join listed — a function the join never listed is still
                -- an answer, at.lua's C.sl. The set's kind was decided against the join's candidates: `narrowed` only
                -- inside them, else `same`, no answer — so {core M.lit, derive-accept's A[op]} said nothing, CART-1734)
                kind = #fns == 1 and 'exact' or 'narrowed'
                v = { kind = kind, targets = fns }
            end
        end
        stats[kind] = (stats[kind] or 0) + 1
        -- (the contracts an open answer rests on, CART-1685: C1 — read through a receiver outside code can reach, whose
        -- function members it does not replace; C2 — the string library and the host's methods are not patched)
        if v and open and G7.REACH then
            local cs = {}
            if v.kind == 'string' or v.kind == 'typed' then cs[#cs + 1] = 'C2' end
            for _, r in ipairs(g.recvs) do
                local hit = false
                for o in each(r) do if G7.REACH[o] then hit = true; break end end
                if hit then cs[#cs + 1] = 'C1'; break end
            end
            if #cs > 0 then v.contracts = cs end
        end
        if v and partial_hit then
            v.partial = true; stats.partial = stats.partial + 1
            v.reason = G7.partial_reason(g.recvs, G7.PESC, partial_hit)
            if TFROM and type(partial_hit) == 'number' then v.ptport = partial_hit end -- (the tainted port it read)
            -- (or the ESCAPED receiver object that lacked the member, how it escaped — the carriers, then the port its
            -- escape began at: ESCAT, CART-1824)
            if TFROM and G7.PESC then
                v.pesc = G7.PESC
                local o, seen, via = G7.PESC, {}, {}
                while ESCAT and o and not seen[o] do
                    seen[o] = true
                    local w = ESCAT[o]
                    if type(w) == 'table' then via[#via + 1] = w[1]; o = w[1] else v.pescport = w or G7.ESCREL[o]; break end
                end
                v.pescvia = via
            end
        end
        if v then verdicts[pr.c] = v end
    end
    -- (PROBES a language walker records itself — every Go method call: { file, line, col, member, recv } -> targets)
    local probe_out = {}
    for _, pr in ipairs(S.probes) do
        local kind, fns, unknown = nil, {}, top[pr.recv] or has(pr.recv, EXT)
        partial_hit = tainted[pr.recv] or false
        if not unknown then
            local out = {}
            -- (a GUARD — `x instanceof C` around the call — keeps only the objects whose prototype chain holds one of
            -- C's prototypes: a runtime type check, decided after the solve, when the sets are whole) — none where the
            -- guard knows nothing (G7.gfunk, CART-1914): an empty guard had kept nothing, a verdict of no target
            local keep
            if pr.guard and not G7.gfunk(pr.guard) then
                keep = {}
                local gp = {}
                for g in each(pr.guard) do gp[g] = true end
                local function chain(o, seen)
                    if gp[o] or G7.gfpass(o) then return true end
                    if seen[o] then return false end
                    seen[o] = true
                    for c in pairs(protos[o] or NOTHING) do if chain(c, seen) then return true end end
                    return false
                end
                for o in each(pr.recv) do if chain(o, {}) then keep[o] = true end end
            end
            for o in each(pr.recv) do
                if not keep or keep[o] then
                    if targets(o, pr.member, out, {}) then unknown = true end
                    -- (a function stored under a key the walk could not name — `t[k] = src[k]`, a spread's dynamic copy —
                    -- may be the member: no claim, as the Lua probes decide it. A walker probe had read only named fields
                    -- and answered a confident none, CART-2167)
                    -- (only where a member CAN come from a computed key — the JS walker says so per probe; a Go method
                    -- never is a map element)
                    if pr.dynkeys and dynfn(o, {}, true) then unknown = true end
                end
            end
            for x in pairs(out) do
                if x == EXT then unknown = true
                elseif fnports[x] then
                    -- (a function the graph has no node for is no answer it can give: unknown, as for Lua's verdicts)
                    if tostring(obinfo[x]):find('^ts:') then unknown = true else fns[#fns + 1] = obinfo[x] end
                end
            end
            table.sort(fns)
        end
        if unknown then kind = 'unknown' elseif #fns == 0 then kind = 'none' elseif #fns == 1 then kind = 'exact' else kind = 'set' end
        -- (how many objects the receiver held: a `none` over an EMPTY receiver and one over objects without the member
        -- are different gaps — CART-1678)
        local nobj = 0
        if not top[pr.recv] then for _ in each(pr.recv) do nobj = nobj + 1 end end
        probe_out[#probe_out + 1] = { file = pr.file, line = pr.line, col = pr.col, member = pr.member, kind = kind, targets = fns,
            guarded = pr.guard ~= nil, partial = partial_hit and true or nil, nobj = nobj, c = pr.c }
    end
    stats.ms = (vim.uv.hrtime() - t0) / 1e6
    delta, inwl, wl = {}, {}, {} -- (the worklist's arrays are empty at the fixpoint, kept at their peak size; no solve follows)
    local R = { verdict = function (c) return verdicts[c] end, stats = stats, probes = probe_out, selfseed = G7.SSTAT, engineseed = G7.ENGINESEED, exp = G7.EXP }
    -- (ENTRY CONTRACTS, CART-1861: the LEDGER — every contract in force, CART-1071's record with where it was declared
    -- and where it met the tree: `sites` the hand-outs it governed ('-' a call the solve made), `met` false where no
    -- require or site in the tree is its — a contract that suppresses nothing, stale or misspelled)
    do
        local l = {}
        for _, c in ipairs(G7.CON.all) do
            local m = G7.CMET[c.rec.id]
            local sites = {}
            for st in pairs(m or NOTHING) do sites[#sites + 1] = st end
            table.sort(sites)
            l[#l + 1] = { id = c.rec.id, says = c.rec.says, src = c.rec.src, module = c.rec.module, site = c.rec.site,
                clauses = c.rec.clauses, where = c.where, dir = 'suppress', basis = 'declared', met = m ~= nil, sites = sites,
                dropped = (opts.drop_contracts or NOTHING)[c.rec.id] or nil }
        end
        R.entry_contracts = l
    end
    -- (CART-1859: every argument handed over — kind 'call' / 'setfenv' / 'load' / 'loadstring' / 'loadfile' / 'dofile'
    -- (unknown code), 'lost-call:ext' / 'lost-call:saturated' / 'lost-call:tainted', 'builtin-lost', 'host-any' — the site
    -- 'file:line:col' of the call — a handler the walk runs at its operator token, CART-1868 (nil where the solve made the
    -- call itself: unknown code calling back, `__gc`), and
    -- what the port holds at the fixpoint, labelled; `top` where it saturated and no longer lists its objects)
    -- Built when first read: the recording is all a solve pays for.
    setmetatable(R, { __index = function (t, k)
        if k ~= 'handouts' then return nil end
        local H, l = G7.HANDOUTS, {}
        for i = 1, #H, 3 do
            local held = {}
            for o in each(H[i + 2]) do held[#held + 1] = tostring(obinfo[o] or o) end
            table.sort(held)
            l[#l + 1] = { kind = H[i], site = H[i + 1] or nil, held = held, top = top[H[i + 2]] or nil, port = H[i + 2] }
        end
        table.sort(l, function (x, y)
            if (x.site or '') ~= (y.site or '') then return (x.site or '') < (y.site or '') end
            if x.kind ~= y.kind then return x.kind < y.kind end
            return x.port < y.port
        end)
        for _, h in ipairs(l) do h.port = nil end
        rawset(t, k, l)
        return l
    end })
    if G7.TR then -- (experiment `trace`: the solve as a bounded graph)
        local tr = G7.TR
        local fanin, maxset = {}, {}
        for nd, l in pairs(tr.IN) do local n = 0; for _ in pairs(l) do n = n + 1 end; fanin[nd] = n end
        for p, s in pairs(pts) do local n = type(s) == 'number' and 1 or cnt[p] or 0; if not top[p] and n > 0 then local nd = G7.trnode(p); if (maxset[nd] or 0) < n then maxset[nd] = n end end end
        R.trace = { edges = tr.E, fanin = fanin, maxset = maxset, sat = tr.SAT, nsat = tr.NSAT, replay = tr.REPLAY, seq = tr.seq }
    end
    if G7.EXP.expose or G7.EXP.loc then -- (experiment `expose`: the solver's tables for an instrument — names may change, not an API)
        R.internals = { top = top, pts = pts, each = each, obinfo = obinfo, tainted = tainted, probes = probes, succ = succ,
            escaped = escaped, ofield = ofield, fnports = fnports, protos = protos, tfrom = TFROM,
            NW = NW, NOW = NOW, pinfo = setmetatable({}, { __index = function (_, p) local o = p > NW and fowner[p]; if o then return { okey(o), fname[p] } end end }), loc = G7.LOCP, rd = rd, NS = NS } -- (rd: object -> field -> the loads reading it) -- (NW / NOW: the ports / objects the WALK made — numbered the same across solves of one tree)
    end
    -- (THE SUMMARY a placeholder solve reads off its heap, CART-1786: { results = { [k] = sources }, stores = { { at =
    -- param path, sources } }, calls = { { callee = source, args = { sources… } } } }. A SOURCE: { 'param', j, path },
    -- { 'call', n, k, path } (call n's k-th result), { 'type', T }, { 'fn', id }, { 'new', key, fields = { f = sources } }
    -- (allocated by the call — its fields to depth 2, a repeat `{ 'ref', key }`), { 'unknown', why })
    if G7.PH then
        R.hostkeys = function () -- (a model's keys, for its summary solves)
            local ks = {}
            for k in pairs(G7.HOSTM or NOTHING) do ks[#ks + 1] = k end
            table.sort(ks)
            return ks
        end
        R.phsummary = function ()
            local fp = G7.PHFN and fnports[G7.PHFN]
            if not fp then return nil end
            local PH = G7.PH
            local function phsrc(o)
                local i = PH[o]
                if i.call then return { 'call', i.call, i.k, i.path } end
                return { 'param', i.param, i.path }
            end
            local describe
            local function srcs(p, depth, seen)
                if not p then return {} end
                if top[p] then return { { 'unknown', 'saturated' } } end
                local out = {}
                for o in each(p) do out[#out + 1] = describe(o, depth, seen) end
                table.sort(out, function (x, y) return vim.inspect(x) < vim.inspect(y) end)
                return out
            end
            describe = function (o, depth, seen)
                if PH[o] then return phsrc(o) end
                if o == G7.EXT or G7.XC[o] then return { 'unknown', 'ext' } end
                if TNAME[o] then return { 'type', TNAME[o] } end
                if fnports[o] then return { 'fn', fnports[o].id } end
                local key = tostring(obinfo[o] or o)
                local of = G7.OBJFN[o]
                if not (of and G7.PHREACH[of]) then return { 'shared', key } end
                if seen[o] or depth >= 2 then return { 'ref', key } end
                seen[o] = true
                local fields = {}
                for f, q in pairs(ofield[o] or NOTHING) do
                    if f == '\1mt' then fields.mt = srcs(q, depth + 1, seen)
                    elseif f:byte(1) ~= 1 then fields[f] = srcs(q, depth + 1, seen) end
                end
                seen[o] = nil
                return { 'new', key, fields = fields }
            end
            -- (what the function's own run reaches: an object allocated THERE is fresh per call, any other — a module
            -- table, `local REG = {}` above it — is one object shared by every call: `{ 'shared', key }`)
            local bysite0, reach0, q0 = {}, { [fp.id] = true }, { fp.id }
            for _, st in ipairs(G7.PHSITES) do
                if st.fn then local l = bysite0[st.fn]; if not l then l = {}; bysite0[st.fn] = l end; l[#l + 1] = st end
            end
            local h0 = 1
            while h0 <= #q0 do
                local id = q0[h0]; h0 = h0 + 1
                for _, st in ipairs(bysite0[id] or NOTHING) do
                    if not top[st.callee] then
                        for o in each(st.callee) do
                            local f2 = fnports[o]
                            if f2 and f2.id and not reach0[f2.id] then reach0[f2.id] = true; q0[#q0 + 1] = f2.id end
                        end
                    end
                end
            end
            G7.PHREACH = reach0
            local out = { results = {}, stores = {}, calls = {}, nparams = #fp.params }
            for k, r in pairs(fp.rets) do out.results[k] = srcs(r, 0, {}) end
            for o, info in pairs(PH) do
                for f, q in pairs(ofield[o] or NOTHING) do
                    if f:byte(1) ~= 1 then
                        local kid = info.kids and info.kids[f]
                        local l = {}
                        -- (not the child it reads, nor the depth cap's unknown fill: a STORE is a value put there)
                        for x in each(q) do if x ~= kid and not (kid == false and x == G7.EXT) then l[#l + 1] = describe(x, 0, {}) end end
                        if #l > 0 then
                            local at = phsrc(o)
                            at[#at] = at[#at] .. ((f == '[]' or f == '{k}' or f == '#') and f or ('.' .. f))
                            out.stores[#out.stores + 1] = { at = at, sources = l }
                        end
                    end
                end
            end
            -- (what it calls that the file does NOT hold — `vim.deprecate`, `error`: by name, from every function it
            -- reaches; a call site whose callee holds no function of the file, or unknown code)
            local bysite, reach, q = {}, { [fp.id] = true }, { fp.id }
            for _, st in ipairs(G7.PHSITES) do
                if st.fn then local l = bysite[st.fn]; if not l then l = {}; bysite[st.fn] = l end; l[#l + 1] = st end
            end
            local ext = {}
            local h = 1
            while h <= #q do
                local id = q[h]; h = h + 1
                for _, st in ipairs(bysite[id] or NOTHING) do
                    local any = false
                    if not top[st.callee] then
                        for o in each(st.callee) do
                            local f2 = fnports[o]
                            if f2 and f2.id then any = true; if not reach[f2.id] then reach[f2.id] = true; q[#q + 1] = f2.id end end
                            if PH[o] then any = true end
                        end
                    end
                    if not any and st.name and st.name ~= '' then ext[st.name] = true end
                end
            end
            out.ext = {}
            for nm in pairs(ext) do out.ext[#out.ext + 1] = nm end
            table.sort(out.ext)
            -- (each call through a placeholder: its site's function — `now` when the summarized function's own run
            -- reaches it, not in a closure it only returns (vim.defaulttable's __index) — and whether it is a METHOD call
            -- on the argument, `s:find()`)
            local siteof = {}
            for _, st in ipairs(G7.PHSITES) do if st.res then siteof[st.res] = st end end
            for n, c in ipairs(G7.PHCALLS) do
                local args = {}
                for i, ap in ipairs(c.args) do args[i] = srcs(ap, 0, {}) end
                local st = siteof[c.res[1]]
                out.calls[n] = { callee = phsrc(c.callee), args = args, now = st and st.fn and reach[st.fn] or false, method = st and st.method or false }
            end
            return out
        end
    end
    if TFROM then
        -- (a partial verdict's v.ptport walked back to its SEED: { label… }, the last a reason)
        local label = G7.port_label -- (CART-1900: one labeller, memoized)
        -- (how an object escaped: { object label, …, the saturated port's label }, following carriers)
        R.escape_of = function (o)
            local out, seen = {}, {}
            while o and not seen[o] do
                seen[o] = true
                out[#out + 1] = tostring(obinfo[o] or o)
                local w = ESCAT and ESCAT[o]
                if type(w) == 'table' then out[#out + 1] = '<- a field / prototype of'; o = w[1]
                elseif w then out[#out + 1] = '<- reached ' .. label(w) .. (top[w] and ' [saturated]' or ''); R._escport = w; break
                -- (no saturated port: escaped LATE — a lost call's argument, a store through a lost base: G7.EROOTC names
                -- the rule — or not escaped at all. Both had read '<- reached ?', and a census took one for the other,
                -- CART-1818)
                else out[#out + 1] = escaped[o] and ('<- escaped late (' .. tostring(G7.EROOTC[o] or '?') .. ')') or '<- not escaped'; R._escport = nil; break end
            end
            return out
        end
        -- (what a saturated port held when it saturated — with opts.keepsat — by object label)
        R.sat_objs = function (p)
            local out = {}
            for _, o in ipairs(SATSNAP[p] or NOTHING) do out[#out + 1] = tostring(obinfo[o] or o) end
            table.sort(out)
            return out
        end
        R.label = label
        R.port = function (key) return named[key] end
        -- (the field port `f` of the object labelled `key`)
        R.field_port = function (o, f) return ofield[o] and ofield[o][f] end
        R.is_top = function (p) return top[p] == true end
        R.objs_of = function (p)
            local out = {}
            if top[p] then for _, o in ipairs(SATSNAP[p] or NOTHING) do out[#out + 1] = tostring(obinfo[o] or o) end
            else for o in each(p) do out[#out + 1] = tostring(obinfo[o] or o) end end
            return out
        end
        -- (the object whose obinfo key is `key`)
        R.object = function (key) for o, k in pairs(obinfo) do if k == key then return o end end end
        R.taint_path = function (p)
            local out, seen = {}, {}
            while p and not seen[p] do
                seen[p] = true
                out[#out + 1] = label(p) .. (top[p] and ' [saturated]' or '')
                local w = TFROM[p]
                if type(w) == 'string' then out[#out + 1] = '<- ' .. w; break
                elseif type(w) == 'table' then out[#out + 1] = '<- ' .. w[2]; p = w[1]
                else p = w end
            end
            return out
        end
        -- ★ AN ANSWER'S FIRST CAUSE AS AN ENTRY POINT (CART-1860): a partial verdict's taint walked back to its seed, and
        -- from the seed's object to how that left the analysis — handed to unknown code (the hand-out rows that held the
        -- object it was reached through), released by a lost builtin or a host `any` call (that hand-out), saturated
        -- (the port), or else the escape class of the object (G7.EROOTC: `saturated`, `fuel`, …): { cause, sites =
        -- { 'kinds site' … } | nil, at = a label, why = the seed's reason }.
        -- The FIRST ARRIVAL, not the cause: the taint is overdetermined (flowpath FLOW-0123: past one escape the world
        -- rules hit every escaped object), so no row says what a contract on that entry would win
        local UCK = { call = true, setfenv = true, load = true, loadstring = true, loadfile = true, dofile = true, ['lost-call:ext'] = true }
        local xheld, parof
        local function xbuild() -- (object -> site -> the unknown-code hand-out kinds there whose port held it)
            if xheld then return end
            xheld = {}
            local H = G7.HANDOUTS
            for i = 1, #H, 3 do
                if UCK[H[i]] and not top[H[i + 2]] then
                    local st = H[i + 1] or '-'
                    for x in each(H[i + 2]) do
                        local m = xheld[x]; if not m then m = {}; xheld[x] = m end
                        local ks = m[st]; if not ks then ks = {}; m[st] = ks end
                        ks[H[i]] = true
                    end
                end
            end
        end
        local function xkey(st, ks) -- ('call+lost-call:ext site': one site, every kind recorded there)
            local l = {}
            for k in pairs(ks) do l[#l + 1] = k end
            table.sort(l)
            return table.concat(l, '+') .. ' ' .. st
        end
        -- (the unknown-code hand-outs that held o's ROOT in what unknown code was handed: the way back is the closure's
        -- spanning tree, in its walk order — ONE WITNESS ROUTE, not every one: on WoW w3's fat escaped objects it sends
        -- 332 of 551 partial answers to AceDB's CallbackDummy, one of the many roots reaching them)
        local function xsites(o)
            while G7.XPAR and G7.XPAR[o] do o = G7.XPAR[o] end
            xbuild()
            local l = {}
            for st, ks in pairs(xheld[o] or NOTHING) do l[#l + 1] = xkey(st, ks) end
            table.sort(l)
            return #l > 0 and l or nil, tostring(obinfo[o] or o)
        end
        -- (EVERY unknown-code hand-out whose object reaches o, CART-1866: the closure's field / prototype edges reversed,
        -- walked back from o to each object a hand-out port held — not the spanning tree's one witness. On WoW w3 the
        -- witness sent 332 of 551 partial answers to AceDB's CallbackDummy, one of the many roots reaching them.
        -- Reach over the escaped set as it stands after the solve; memoised per object)
        do local xrev, xall
        function G7.allsites(o) -- (a G7 field: build is at Lua's 200 locals)
            xbuild()
            if not xrev then
                xrev, xall = {}, {}
                local function add(x, o2) local t = xrev[x]; if not t then t = {}; xrev[x] = t end; t[#t + 1] = o2 end
                for o2 in pairs(XESC) do
                    for _, fp in pairs(ofield[o2] or NOTHING) do for x in each(fp) do if XESC[x] and x ~= o2 then add(x, o2) end end end
                    for c in pairs(protos[o2] or NOTHING) do if XESC[c] and c ~= o2 then add(c, o2) end end
                end
            end
            local m = xall[o]
            if m then return m end
            local seen, q, set, i = { [o] = true }, { o }, {}, 1
            while i <= #q do
                local x = q[i]; i = i + 1
                for st, ks in pairs(xheld[x] or NOTHING) do set[xkey(st, ks)] = true end
                for _, y in ipairs(xrev[x] or NOTHING) do if not seen[y] then seen[y] = true; q[#q + 1] = y end end
            end
            m = {}
            for k in pairs(set) do m[#m + 1] = k end
            table.sort(m)
            xall[o] = m
            return m
        end end
        local function ofport(q) -- (the object a seed's port stands for: the rule's object, a field's owner, a function
            -- — whose parameter it is: what calls it passes the value IN)
            if G7.TOBJ[q] then return G7.TOBJ[q] end
            if fowner[q] then return fowner[q] end
            if not parof then
                parof = {}
                for o, f in pairs(fnports) do
                    for _, pp in ipairs(f.params or NOTHING) do parof[pp] = o end
                    if f.vararg then parof[f.vararg] = o end
                end
            end
            return parof[q], parof[q] and 'in'
        end
        -- (per unknown-code hand-out 'kind site': how many objects unknown code was handed through it, closed over their
        -- fields and prototypes — each object counted under the root it was reached from)
        R.xclosure = function ()
            xbuild()
            local per, out = {}, {}
            for x in pairs(XESC) do
                local r = x
                while G7.XPAR[r] do r = G7.XPAR[r] end
                per[r] = (per[r] or 0) + 1
            end
            for r, n in pairs(per) do for st, ks in pairs(xheld[r] or NOTHING) do local k = xkey(st, ks); out[k] = (out[k] or 0) + n end end
            return out
        end
        R.entry_of = function (v)
            if not (v and v.partial) then return nil end
            local q, why, o, dir = v.ptport, nil, nil, 'out'
            if q then
                local seen = {}
                while not seen[q] do
                    seen[q] = true
                    local w = TFROM[q]
                    if type(w) == 'string' then why = w; break
                    elseif type(w) == 'table' then q = w[1]
                    elseif w then q = w else break end
                end
                if why == G7.WHYNAT or why == G7.WHYNOSITE or why == G7.WHYANY then
                    local k = why == G7.WHYANY and 'host-any' or 'builtin-lost'
                    return { cause = k, sites = { k .. ' ' .. (G7.callsite(q) or '-') }, at = label(q), why = why }
                end
                if top[q] then return { cause = 'saturated', at = label(q), why = why } end
                local d
                o, d = ofport(q)
                dir = d or dir
            else o, why = v.pesc, 'an escaped receiver lacks the member' end
            if not o then return { cause = why or '?', at = q and label(q), why = why } end
            if why == G7.WHYX then local l, at = xsites(o); return { cause = 'unknown-code', sites = l, all = G7.allsites(o), at = at, why = why, dir = dir } end
            local seen, w = {}, nil
            while o and not seen[o] do -- (its carriers, to the object that escaped first)
                seen[o] = true
                w = ESCAT and ESCAT[o]
                if type(w) == 'table' then o = w[1] else break end
            end
            -- (what unknown code holds: its hand-outs, also where saturation reached it first — the root no refinement
            -- of the solve removes, G7.EROOTC)
            if w == G7.EXTCALL or G7.EROOTC[o] == 'unknown-code' then local l, at = xsites(o); return { cause = 'unknown-code', sites = l, all = G7.allsites(o), at = at, why = why, dir = dir } end
            local ho = G7.ESCHO[o]
            if ho then return { cause = ho[1], sites = { ho[1] .. ' ' .. (ho[2] or '-') }, at = tostring(obinfo[o] or o), why = why, dir = dir } end
            return { cause = G7.EROOTC[o] or why or '?', at = tostring(obinfo[o] or o), why = why }
        end
        -- ★ AN UNKNOWN ANSWER'S ENTRY (CART-1867): a receiver that may hold unknown code's value — EXT, or a module
        -- contract's own — gets no verdict and has no taint path. Its first arrival (G7.XARR) walked back to the ROOT the
        -- solve made it at: `call` (unknown code returned it, at that call's site), `require` / `load` … (what a module
        -- outside the tree or a loaded chunk is), `callback` (unknown code called a tree function back — the hand-outs of
        -- that function), `host-global` (a dynamic _G[k] read), `export` (open: a caller outside the tree), `proto` (a
        -- prototype that is unknown code), `placeholder`; or `saturated` (a receiver past CAP: the analysis's own loss).
        -- -> { cause, root, sites = { 'kinds site' … } | nil, at = a label, dir = 'in' } | nil (an answer with a verdict).
        -- A receiver of tree objects whose member LOOKUP is unknown (CART-1877): `lookup = 'member'` on the arrival at the
        -- field, or `lookup = 'proto'` on unknown code's arrival at the __index port that made it a receiver's prototype
        -- (CART-1880), or { cause = 'lookup', lookup = 'lookup-saturated' | 'computed-key' | 'unmapped-function', at }.
        -- First arrival, not cause, as R.entry_of (FLOW-0123)
        local rcv, kat
        local function sitekeys(st, k0)
            if not kat then
                kat = {}
                for k, m in pairs(G7.HOSEEN) do for x in pairs(m) do if x then local t = kat[x]; if not t then t = {}; kat[x] = t end; t[k] = true end end end
            end
            return { xkey(st or '-', st and kat[st] or { [k0] = true }) }
        end
        R.unknown_of = function (c)
            if not G7.XARR or verdicts[c] then return nil end
            if not rcv then
                rcv = {}
                for _, pr in ipairs(probes) do local t = rcv[pr.c]; if not t then t = {}; rcv[pr.c] = t end; t[#t + 1] = pr.recv end
            end
            local rs = rcv[c]
            if not rs then return nil end
            for _, r in ipairs(rs) do if top[r] then return { cause = 'saturated', at = label(r) } end end
            -- (x's first arrival at port r walked back to its root)
            local function arrival(x, r)
                local m, q, prev, seen = G7.XARR[x], r, nil, {}
                while type(m[q]) == 'number' and not seen[q] do seen[q] = true; prev, q = q, m[q] end
                local w = m[q]
                if type(w) ~= 'table' then return { cause = '?', at = label(q) } end
                local k = w[1]
                if k == 'callback' then
                    local fo = prev and ofport(prev)
                    if not fo then return { cause = 'unknown-code', root = k, at = label(q), dir = 'in' } end
                    local l, at = xsites(fo)
                    return { cause = 'unknown-code', root = k, sites = l, all = G7.allsites(fo), at = at, dir = 'in' }
                elseif k == 'proto' then return { cause = 'unknown-code', root = k, at = tostring(obinfo[w[2]] or w[2]), dir = 'in' }
                elseif k == 'host-global' then return { cause = k, root = k, sites = w[2] and sitekeys(w[2], k), at = label(q), dir = 'in' }
                elseif k == 'export' or k == 'placeholder' or k == 'host-table' then return { cause = k, root = k, at = label(q), dir = 'in' }
                else return { cause = 'unknown-code', root = k, sites = sitekeys(w[2], k), at = label(q), dir = 'in' } end
            end
            local xs = {}
            for x in pairs(G7.XARR) do xs[#xs + 1] = x end
            table.sort(xs)
            for _, r in ipairs(rs) do
                for _, x in ipairs(xs) do if has(r, x) then return arrival(x, r) end end
            end
            -- (a receiver of tree objects whose member LOOKUP is unknown, CART-1877: unknown code's value read as the
            -- member — its arrival at that field, an entry; or the analysis's own loss, `lookup` = what it was)
            local why = G7.LKU[c]
            if not why then return nil end
            if why[1] == 'member' and G7.XARR[why[2]] then local u = arrival(why[2], why[3]); u.lookup = 'member'; return u end
            -- (a prototype that is unknown code: its arrival at the __index port that linked it, CART-1880)
            if why[1] == 'proto' then
                local via = G7.PVIA[why[3]] and G7.PVIA[why[3]][why[2]]
                if via and G7.XARR[why[2]] then local u = arrival(why[2], via); u.lookup = 'proto'; return u end
                return { cause = 'unknown-code', lookup = 'proto', at = tostring(obinfo[why[3]] or why[3]) }
            end
            return { cause = 'lookup', lookup = why[1], at = why[1] == 'unmapped-function' and tostring(obinfo[why[2]]) or why[2] and label(why[2]) or '-' }
        end
        do local n = 0; for _, m in pairs(G7.XARR or NOTHING) do for _, w in pairs(m) do if w == false then n = n + 1 end end end; stats.xnosrc = n end
        -- (the stores a host object's kind refused — CART-1761: `prim` raises, `members` has its declared members only,
        -- `open` keeps every store — as { type, kind, field, n = the stores refused, sites }, by type then field, CART-2045)
        R.host_store_drops = function ()
            local out = {}
            for _, r in pairs(G7.HDROP or NOTHING) do
                local ss, n = {}, 0
                for k in pairs(r.sites) do ss[#ss + 1] = k end
                for _ in pairs(r.st) do n = n + 1 end
                table.sort(ss)
                out[#out + 1] = { type = r.type, kind = r.kind, field = r.field, n = n, sites = ss }
            end
            table.sort(out, function (a, b) if a.type ~= b.type then return a.type < b.type end return a.field < b.field end)
            return out
        end
    end
    -- (the allocation sites reaching argument i of call c -> { obinfo key… } | nil, why: a saturated or partial port,
    -- an external value, no port — never a short list read as the whole)
    if ARGP then
        R.arg_port = function (c, i) return ARGP[c] and ARGP[c][i] end -- (the port itself, for R.objs_of: an instrument)
        R.arg_objs = function (c, i)
            local ap = ARGP[c] and ARGP[c][i]
            if not ap then return nil, 'no port' end
            if top[ap] then return nil, 'saturated' end
            if tainted[ap] then return nil, 'partial' end
            local out, ids = {}, {}
            for o in each(ap) do
                if o == EXT or G7.XC[o] then return nil, 'external' end
                out[#out + 1] = tostring(obinfo[o] or o); ids[#ids + 1] = o
            end
            return out, ids
        end
        -- (MODULE STATE: every object reachable through fields from a module ROOT — a file's top-scope locals, a
        -- global, a module's returned value. An object it reaches outlives the call that made it: a write into it is
        -- a write of state. -> { [object] = true }, computed once)
        -- (WHERE SATURATION LIVES: every saturated port by its role — a function's parameter (`a:`) or return (`r:`)
        -- port, the call boundary a per-call summary would not merge; a global / module port; a FIELD of an object in
        -- module state or of one outside it; any other (a local, a temporary). -> { [role] = count }, total)
        R.param_paths = function () return PUSES or {}, PTAG or {} end
        R.top_census = function (only) -- (only: a set of ports — R.top_origins — instead of every saturated one)
            local role, n = {}, 0
            local fieldof = {}
            for o, m in pairs(ofield) do for _, fp in pairs(m) do fieldof[fp] = o end end
            local named_of = {}
            for key, p in pairs(named) do named_of[p] = key end
            local st = R.state_objs()
            for p in pairs(only or top) do
                n = n + 1
                local key, o = named_of[p], fieldof[p]
                local r = key and (key:match('^a:') and 'param' or key:match('^r:') and 'return' or (key:match('^g:') or key:match('^mod:')) and 'global / module' or 'named other')
                    or (o and (st[o] and 'field of module state' or 'field of a non-state object')) or 'local / temporary'
                role[r] = (role[r] or 0) + 1
            end
            return role, n
        end
        local state
        R.state_objs = function ()
            if state then return state end
            state = {}
            local q = {}
            -- (state[o] = the ROOT that reaches it first, breadth-first: 'var:<file>:<name>' for a file's top-scope
            -- local — the var a write into o writes —, or the global / module port key; a field path is not kept)
            local level = {}
            R.state_level = level -- (0: the root's OWN object; deeper: reached through fields — the root is then only the first found)
            -- (a TYPE object — every string is one `type:string` — and a function are no mutable tables: never state)
            local function add_port(p, root, lv) for o in each(p) do if o ~= EXT and not G7.XC[o] and not TNAME[o] and not fnports[o] and not state[o] then state[o] = root; level[o] = lv or 0; q[#q + 1] = o end end end
            for _, r in ipairs(ROOTS) do for name, p in pairs(r.scope) do add_port(p, 'var:' .. r.file .. ':' .. name) end end
            for key, p in pairs(named) do if key:match('^g:') or key:match('^mod:') then add_port(p, key) end end
            local h = 1
            while h <= #q do
                local o = q[h]; h = h + 1
                for _, fp in pairs(ofield[o] or NOTHING) do add_port(fp, state[o], level[o] + 1) end
            end
            return state
        end
    end
    if ACC then
        -- (one row per source range and kind: the shared walk and each context instance unioned)
        local rows, idx = {}, {}
        for _, a in ipairs(ACC) do
            local k = a.file .. ':' .. a.sr .. ':' .. a.sc .. ':' .. a.kind
            local r = idx[k]
            if not r then
                r = { file = a.file, range = { a.sr, a.sc, a.er, a.ec }, field = a.f, kind = a.kind, sites = {}, types = {}, top = false, partial = false, loaded = a.loaded }
                idx[k] = r; rows[#rows + 1] = r
            end
            local function add(o)
                if TNAME[o] then r.types[TNAME[o]] = true
                elseif obinfo[o] == 'external' then r.partial = true
                else r.sites[tostring(obinfo[o])] = true end
                if escaped[o] then r.partial = true end
            end
            -- (a computed key: may it be a STRING — a field name? `seen[node]` keyed by tables or functions never is)
            if a.key == false then r.keystr = true
            elseif a.key then
                if top[a.key] or tainted[a.key] or pts[a.key] == nil then r.keystr = true end
                for o in each(a.key) do
                    local tn = TNAME[o]
                    if obinfo[o] == 'external' or (tn and tn ~= 'integer' and tn ~= 'number' and tn ~= 'boolean') then r.keystr = true end
                end
            end
            if a.obj then r.sites[tostring(obinfo[a.obj])] = true -- (a constructor's own key: definitional, never partial)
            else
                if top[a.base] then r.top = true end
                if tainted[a.base] then r.partial = true end
                for o in each(a.base) do add(o) end
            end
        end
        R.accesses = rows
        -- (what a family's PROTOTYPES hold: proto_fields(site, f) -> { proto sites holding f }, computed — a prototype
        -- that is a function (an `__index` function computes fields). Every object of the site, instances included)
        local of_site = {}
        for o, info in pairs(obinfo) do
            if not TNAME[o] then local k = tostring(info); local l = of_site[k]; if not l then l = {}; of_site[k] = l end; l[#l + 1] = o end
        end
        R.proto_fields = function (site, f)
            local out, computed, seen = {}, false, {}
            local function go(o, depth)
                for c in pairs(protos[o] or NOTHING) do
                    if not seen[c] and depth < 8 then
                        seen[c] = true
                        if fnports[c] then computed = true
                        else
                            local m = ofield[c]
                            if m and m[f] then out[tostring(obinfo[c])] = true end
                            go(c, depth + 1)
                        end
                    end
                end
            end
            for _, o in ipairs(of_site[site] or NOTHING) do go(o, 0) end
            local l = {} for k in pairs(out) do l[#l + 1] = k end; table.sort(l)
            return l, computed
        end
        -- (the allocation sites whose tables ESCAPED — reached a saturated port, where the solve no longer follows them)
        R.escaped_sites = {}
        for o in pairs(escaped) do if not TNAME[o] and obinfo[o] ~= 'external' then R.escaped_sites[tostring(obinfo[o])] = true end end
    end
    if opts.keepsat then
        -- (the SELECTION: saturated ports upstream of an unknown answer — copies, field -> load, through prototypes —
        -- and the functions whose PARAMETERS are among them)
        local function objs(p) if top[p] then return SATSNAP[p] or {} end local t = {}; for o in each(p) do t[#t + 1] = o end; return t end
        -- (predecessors are only ever READ for a saturated port — the search below seeds and expands top ports alone — so
        -- only a top target's are built: the whole map, every load's fields through its objects' prototypes, was a third
        -- of build1)
        local pred = {}
        local function addp(q, p) local l = pred[q]; if not l then l = {}; pred[q] = l end; l[#l + 1] = p end
        for p, sq in pairs(succ) do for q in sit(sq) do if top[q] then addp(q, p) end end end
        if TFROM then R.sat_preds = function (p) return pred[p] or {} end end -- (explain: a saturated port's predecessors)
        for x, l in pairs(loads) do
            l = G7.ldlist(l) -- (the records as tables; reusing the loop variable: the builder is at Lua's 200-local limit)
            local os
            for _, ld in ipairs(l) do
                local f, dst, strict = ld[1], ld[2], ld[3]
                if not top[dst] then goto next_load end
                os = os or objs(x)
                local seen = {}
                local function via(o, depth)
                    if seen[o] or depth > 4 or TNAME[o] then return end
                    seen[o] = true
                    local m = ofield[o]
                    if m then
                        if strict then if m[f] then addp(dst, m[f]) end
                        elseif f == '[]' then for fk, fp in pairs(m) do if fk ~= '{k}' then addp(dst, fp) end end
                        else if m[f] then addp(dst, m[f]) end; if m['[]'] then addp(dst, m['[]']) end end
                    end
                    for c in pairs(protos[o] or NOTHING) do via(c, depth + 1) end
                end
                for _, o in ipairs(os) do via(o, 0) end
                ::next_load::
            end
        end
        -- (ORIGINS, with argument probes on: a saturated port none of whose predecessors is saturated — the union
        -- overflowed HERE, everything downstream only inherited it)
        if ARGP then
            local origin = {}
            for p in pairs(top) do
                local inherited = false
                for _, r in ipairs(pred[p] or NOTHING) do if top[r] then inherited = true; break end end
                if not inherited then origin[p] = true end
            end
            R.top_origins = origin
            -- (an origin that is a temporary, classified by what MERGED into it: fields (a load through a base of many
            -- objects — a heap merge), return ports (a call whose callee value holds several functions — a call-boundary
            -- merge), parameter ports, or plain copies (locals assigned from several places))
            -- (the LOAD an origin came from: { base port, field, the base's object count, the objects' keys (first 8) },
            -- and how many saturated ports it feeds downstream)
            R.origin_load = function (p)
                if not R._loadof then
                    R._loadof = {}
                    local LREC = G7.LREC
                    for x, i0 in pairs(loads) do local i = LREC[i0 + 3]; while true do R._loadof[LREC[i + 1]] = R._loadof[LREC[i + 1]] or { x, LREC[i] }; if i == i0 then break end; i = LREC[i + 3] end end
                end
                local e = R._loadof[p]
                if not e then return nil end
                local os = objs(e[1])
                local keys = {}
                for i = 1, math.min(8, #os) do keys[i] = tostring(obinfo[os[i]] or os[i]) end
                local seen, q, n = { [p] = true }, { p }, 0
                local h = 1
                while h <= #q do
                    local x = q[h]; h = h + 1
                    for y in sit(succ[x]) do if top[y] and not seen[y] then seen[y] = true; n = n + 1; q[#q + 1] = y end end
                end
                return { base = e[1], field = e[2], nbase = #os, base_top = top[e[1]] or false, keys = keys, feeds = n }
            end
            R.origin_preds = function (p)
                local k = { field = 0, ret = 0, param = 0, copy = 0 }
                local fieldof = R._fieldof or {}
                if not R._fieldof then
                    for o, m in pairs(ofield) do for _, fp in pairs(m) do fieldof[fp] = o end end
                    R._fieldof = fieldof
                    R._named_of = {}
                    for key, q in pairs(named) do R._named_of[q] = key end
                end
                for _, r in ipairs(pred[p] or NOTHING) do
                    local key = R._named_of[r]
                    if fieldof[r] then k.field = k.field + 1
                    elseif key and key:match('^r:') then k.ret = k.ret + 1
                    elseif key and key:match('^a:') then k.param = k.param + 1
                    else k.copy = k.copy + 1 end
                end
                return k
            end
        end
        local S, q = {}, {}
        local function seed(p) if top[p] and not S[p] then S[p] = true; q[#q + 1] = p end end
        for _, pr in ipairs(probes) do
            local v = verdicts[pr.c]
            if not v then
                seed(pr.recv)
                local function mem(o, seen)
                    if seen[o] or TNAME[o] then return end
                    seen[o] = true
                    local m = ofield[o]
                    if m and m[pr.member] then seed(m[pr.member]) end
                    for c in pairs(protos[o] or NOTHING) do mem(c, seen) end
                end
                for _, o in ipairs(objs(pr.recv)) do mem(o, {}) end
            end
        end
        local h = 1
        while h <= #q do local p = q[h]; h = h + 1; for _, r in ipairs(pred[p] or NOTHING) do seed(r) end end
        if ARGP then R.unknown_ancestors = S end -- (the saturated ports upstream of an unknown answer: the ones that COST)
        local sel, n = {}, 0
        for o, fp in pairs(fnports) do
            if not fp.inst and fp.id and tostring(fp.id):find('%.lua::') then -- (instances are the Lua walker's)
                for _, pp in ipairs(fp.params) do if S[pp] and not sel[fp.id] then sel[fp.id] = true; n = n + 1 end end
            end
        end
        -- ★ A BUDGET (CART-1788): the second solve walks a selected function ONCE PER RESOLVED CALL SITE, so one costs its
        -- bytes x its sites — no function may re-walk more than the tree itself. Unbounded, a change that put the
        -- extractor's M.extract (183 KB, 839 sites: 154 M bytes) upstream of an unknown answer ran the repo's second
        -- solve out of memory at 11 GB; the default's largest, flow.lua's M.build, is 3 M. opts.ctxbudget scales it
        local nsite0 = {}
        if G7.CALLP then
            for _, p in pairs(G7.CALLP) do
                if not top[p] and not tainted[p] then
                    local one, k = nil, 0
                    for o in each(p) do one = o; k = k + 1; if k > 1 then break end end
                    local fp = k == 1 and fnports[one]
                    if fp and fp.id and sel[fp.id] then nsite0[fp.id] = (nsite0[fp.id] or 0) + 1 end
                end
            end
        end
        R.ctxcut = {}
        for id in pairs(sel) do
            if (G7.FNSIZE[id] or 0) * (nsite0[id] or 0) > G7.WALKBYTES * (opts.ctxbudget or 1) then sel[id] = nil; n = n - 1; R.ctxcut[#R.ctxcut + 1] = id end
        end
        R.ctxfns, R.nctx = sel, n
        if G7.CALLP then
            local cc = {}
            for c, p in pairs(G7.CALLP) do
                if not top[p] and not tainted[p] then
                    local one, k = nil, 0
                    for o in each(p) do one = o; k = k + 1; if k > 1 then break end end
                    local fp = k == 1 and fnports[one]
                    if fp and not fp.inst and fp.id and sel[fp.id] then cc[c] = fp.id end
                end
            end
            R.ctxcallee = cc
            -- (instrument: each selected function's cost — bytes x resolved call sites — for the selection budget)
            local nsite = {}
            for _, id in pairs(cc) do nsite[id] = (nsite[id] or 0) + 1 end
            R.ctxcost = {}
            for id in pairs(sel) do R.ctxcost[id] = { bytes = G7.FNSIZE[id] or 0, sites = nsite[id] or 0 } end
        end
    end
    -- (opts.allcallees: every call's CALLEE SET by flow — cartograph.flowlinks takes links from it, CART-1715. A set of
    -- fn ids and how sure: 'whole' / 'partial' (the port was tainted), '+nonfn' when it also held a non-function — a
    -- table with __call, a type — whose handler is no fn id here)
    if opts.allcallees and G7.CALLP then
        R.callee_of = function (c)
            local p = G7.CALLP[c]
            if not p then return nil, 'no port' end
            if top[p] then return nil, 'top' end
            local fns, other = {}, false
            for o in each(p) do local fp = fnports[o]; if fp and fp.id and not fp.inst then fns[#fns + 1] = fp.id else other = true end end
            table.sort(fns)
            return fns, (tainted[p] and 'partial' or 'whole') .. (other and '+nonfn' or '')
        end
    end
    if G7.REC then -- (opts.dump: the program in the core IR and this solution, CART-1710)
        -- (an `a and b`'s LEFT flow, CART-1832: the solve passes a's booleans and ext through a filter the core IR has no
        -- instruction for — each one a's final set holds is stated as a `new` of its site into the result, in the and's
        -- function)
        for _, af in ipairs(G7.ANDF) do
            if not top[af[1]] then
                for o in each(af[1]) do if TNAME[o] == 'boolean' or o == G7.EXT or G7.XC[o] then G7.REC.ins(af[3], { 'new', af[2], o }) end end
            end
        end
        G7.newmetas()
        local FD = require 'cartograph.flowdump'
        local here = debug.getinfo(1, 'S').source:match('^@(.*)/[^/]*$')
        local psha, pvia -- (the producer's commit and where it came from, CART-1997)
        if here then psha, pvia = FD.producer((here:gsub('/lua/cartograph$', ''))) end
        -- (a dump to a FILE streams there — R.dump stays nil; dump = true returns the text, CART-1664)
        local dfd = type(opts.dump) == 'string' and assert(io.open(opts.dump, 'w')) or nil
        local XX -- (the dump's decisions, read back: whether an envk re-solve is wanted, CART-1775)
        R.dump = FD.build(G7.REC, (function (t) XX = t; return t end)({
            N = N, NO = NO, each = each, top = top, tainted = tainted, tfrom = TFROM, obinfo = obinfo, fnports = fnports,
            ofield = ofield, okeys = okeys, TNAME = TNAME, hostkind = G7.hostkind, ANYSETFENV = G7.ANYSETFENV,
            MODE = open and 'open' or 'closed', NATIVE = G7.NATIVE, NATKEYS = G7.NATKEYS, NATOBJ = G7.NATOBJ, LOADCONTRACT = G7.ANYLOAD and not G7.EXP['loaded-globals'] or nil, EROOTC = G7.EROOTC, REACH = G7.REACH, OUTWD = G7.OUTWD, HOSTM = G7.HOSTM, HOSTUSED = G7.HOSTUSED, GOBJ = G7.ENVL[1].GOBJ, GPORT = G7.ENVL[1].GPORT, ENVL = G7.ENVL, EXT = EXT, GERR = GERR,
            GYIELD = GYIELD, GRESARG = GRESARG, FENVP = G7.ENVL[1].FENVP, EXTCALL = G7.EXTCALL, XA = G7.XA, XRES = G7.XRES, STRLIB = G7.ENVL[1].STRLIB, verdicts = verdicts,
            -- (refl-scope, CART-1817 stage 3: the region tops, what each held, which escaped — the dump's rtop / rcells / rroots)
            RTOP = G7.RCAP and G7.RTOP or nil, RHB = G7.RHB, RESCT = G7.RESCT, REG = G7.REG,
            LUAVER = G7.LUAVER, LUARUNTIME = G7.LUARUNTIME, ENVMARKS = G7.ENVMARKS, GNEXCL = G7.GNEXCL, CHUNKINIT = G7.CHUNKINIT, CHUNKVA = G7.CHUNKVA, REQRAISE = G7.REQRAISE, HANDLERCALLS = G7.HANDLERCALLS + G7.HOOKCALLS, LIBSITES = G7.LIBSITES, PKGL = G7.PKGL, UPVCALLS = G7.UPVCALLS, FNMT = G7.FNMT, FNTP = G7.FNTP, FNTO = G7.FNTO, TYPEMTCALLS = G7.TYPEMTCALLS, GETINFOS = G7.GETINFOS, TYPEMTS = G7.TYPEMTS, LOCCALLS = G7.LOCCALLS, FRAMELOCALS = G7.frame_locals, SETFENVS = G7.SETFENVS, G0SITES = G7.G0SITES, G0P = G7.ENVL[1].G0P, PKGMODS = (G7.EXP['pkg-modules'] and next(G7.MODFILE or NOTHING) ~= nil) or nil, -- (CART-1815: only where a module was linked)
            escaped = escaped, fields_hit = field_hit, -- (the store rule's reach, CART-1744)
            LOCP = G7.LOCP, named = named, LOCALS = G7.LOCALS, PFN = G7.PFN, -- (CART-1987: who declares each variable)
            GREADS = (function () local t = {}; for _, e in ipairs(G7.ENVL or NOTHING) do t[#t + 1] = e.GREAD end; return t end)(), -- (each env's CACHED global reads: program-wide, CART-1987)
             ISELF = G7.ISELF, CHUNKSELF = G7.CHUNKSELF, -- (an internal port's name in taint.from: its statement, its key, CART-1824)
            calls = store.data.calls or {}, callrec = callrec, at = require 'cartograph.at', insat = G7.INSAT,
            -- (the producer: cartograph's OWN commit — its root must be a repository's top level, or none: a snapshot
            -- without .git inside another repository reported THAT repository's HEAD, CART-1724)
            -- (CART-1997: from a .git-less snapshot too — CARTOGRAPH_COMMIT, .cartograph-commit, git archive's COMMIT)
            sha = psha, sha_via = pvia,
            corpus = store.data.root, corpus_sha = FD.head(store.data.root, true),
            ENVK = G7.ENVK, EP = G7.EP, GETFENVS = G7.GETFENVS, MULTI = G7.MULTI }),
            dfd and function (s) dfd:write(s) end)
        if dfd then dfd:close() end
        R.envkwant = XX.ENVKWANT
    end
    return R
end
-- (TWO SOLVES, the selective context sensitivity: the first picks the functions, the second gives them instances.
-- `opts.ctx = false`: one solve. Measured on lua/cartograph: 92 functions; runtime oracle RIGHT open 556 -> 566, closed
-- 691 -> 762, unknown 693 -> 638; the schedule moves 204/174/171 -> 112/200/140; 2.3x the time. A second round of
-- selection (103 functions) answered no more: unknown 645)
local build1 = build
local build2
build = function (store, opts)
    opts = opts or {}
    -- ★ EVERY SOLVE RUNS THE COLLECTOR AT A PAUSE OF 110 (opts.gcpause; false = the caller's own). LuaJIT never
    -- returns its arena, so the solve loop's GARBAGE peak is the process's floor: WoW w3's loop left 8.26 GB at the
    -- default 200 and 5.42 GB at 110 (CART-1664 / CART-1835), and that was applied to a DUMP only — the default solve, the
    -- one the agent's w3 gate runs, kept the slack and the gate was killed at the 5 GB stop (CART-2134). Scoped: the
    -- caller's pause comes back on return, error or not (inside the editor the pause is the whole process's). The
    -- solution is the same, by construction (the collector frees nothing reachable); measured w1 digest-identical
    if opts.gcpause == false then return build2(store, opts) end
    local prev = collectgarbage('setpause', opts.gcpause or 110)
    local ok, R = pcall(build2, store, opts)
    collectgarbage('setpause', prev)
    if not ok then error(R, 0) end
    return R
end
build2 = function (store, opts)
    -- (a DUMP whose setfenv may target a tree closure is solved AGAIN with environments through the closure slot: the
    -- dump's own decision, so a fixed-env tree — the self tree's setfenv(loadstring(…), env) sandboxes — solves once, as
    -- before; CART-1775 tier 2)
    if opts.dump and not opts.envk and opts.envk ~= false then
        local R = build1(store, opts)
        if not R.envkwant then return R end
        return build1(store, setmetatable({ envk = true }, { __index = opts }))
    end
    if opts.ctx == false or opts.ctxfns or opts.dump then return build1(store, opts) end
    local R1 = build1(store, setmetatable({ keepsat = true, ctxsel = true }, { __index = opts }))
    if (R1.nctx or 0) == 0 then return R1 end
    -- (the selection build's state released before the second build - only its selection is kept; its traces pin it,
    -- so they are flushed: the editor's two-build peak -6 to -10% on self, CART-1843)
    local ctxfns, ctxcallee, ms1, nctx = R1.ctxfns, R1.ctxcallee, R1.stats.ms, R1.nctx
    R1 = nil
    if jit and jit.flush then jit.flush() end; collectgarbage('collect')
    local R = build1(store, setmetatable({ ctxfns = ctxfns, ctxcallee = ctxcallee }, { __index = opts }))
    R.stats.ms, R.stats.ctxfns = R.stats.ms + ms1, nctx
    return R
end

--- the analysis over `store`'s graph, cached per graph generation (and per `open`)
-- R.assumes(c) -> { contract id … } | nil: the entry contracts (CART-1861) a WHOLE answer stands on — dropping that one
-- alone makes it partial, unknown, or another answer. EXACT, by leaving each met contract out and solving again with the
-- caller's opts (a contract changes the solve, not only the taint: a callback it forbids would have been called with
-- EXT); the first call costs one solve per met contract, and nothing of them is kept but the citations.
-- R.costs(c) -> { contract id … } | nil: from the same solves, the contracts a call's answer is LESS KNOWN under —
-- dropping that one alone makes it more known (whole > partial > no verdict). Past CAP a contract moves saturation both
-- ways, and this is what it took (CART-1875, CART-1874)
-- R.gains(c) -> { contract id … } | nil: from the same solves, the contracts a PARTIAL answer has its verdict from —
-- dropping that one alone leaves it no verdict (CART-1876; a whole answer's are R.assumes)
local function cites(R, store, opts)
    local CI, CO, CG
    local function rank(v) return not v and 0 or v.partial and 1 or 2 end
    local function run()
        if not CI then
            CI, CO, CG = {}, {}, {}
            local function same(a, b)
                if not b or b.partial or a.kind ~= b.kind or a.type ~= b.type then return false end
                return table.concat(a.targets or NOTHING, '\0') == table.concat(b.targets or NOTHING, '\0')
            end
            for _, e in ipairs(R.entry_contracts) do
                if e.met and not e.dropped then
                    local o2, d = {}, {}
                    for k, v in pairs(opts or NOTHING) do o2[k] = v end
                    for k in pairs(o2.drop_contracts or NOTHING) do d[k] = true end
                    d[e.id] = true
                    o2.drop_contracts = d
                    local R2 = build(store, o2)
                    for _, cc in ipairs(store.data.calls) do
                        local v, v2 = R.verdict(cc), R2.verdict(cc)
                        if v and not v.partial and v.kind ~= 'unknown' and not same(v, v2) then
                            local t = CI[cc]; if not t then t = {}; CI[cc] = t end
                            t[#t + 1] = e.id
                        end
                        -- (every call, an answer without a verdict too: what a contract costs is mostly that)
                        if rank(v) < rank(v2) then
                            local t = CO[cc]; if not t then t = {}; CO[cc] = t end
                            t[#t + 1] = e.id
                        end
                        if v and v.partial and not v2 then
                            local t = CG[cc]; if not t then t = {}; CG[cc] = t end
                            t[#t + 1] = e.id
                        end
                    end
                end
            end
        end
    end
    function R.assumes(c) run(); return CI[c] end
    -- (the same contracts as a premise record — premise.lua, CART-1902: complete, exact by drop-one)
    function R.premises(c) run(); return require('cartograph.premise').of_assumes(CI[c]) end
    function R.costs(c) run(); return CO[c] end
    function R.gains(c) run(); return CG[c] end
    return R
end

function M.of(store, opts)
    local key = ((opts and opts.open == false) and 'closed' or 'open') .. ((opts and opts.spread) and '+spread' or '')
        .. ((opts and opts.exclude) and ('-' .. opts.exclude) or '') .. ((opts and opts.ctx == false) and '-noctx' or '')
    do -- (the experiments, from opts and the environment: a different solve)
        local ex, ks = M.experiments(opts), {}
        for k, v in pairs(ex) do ks[#ks + 1] = k .. '=' .. tostring(v) end
        table.sort(ks)
        if #ks > 0 then key = key .. '+exp:' .. table.concat(ks, ',') end
    end
    key = key .. M.contracts(store, opts).key -- (the entry contracts in force: a config edit is a different solve)
    local c = store._flowtype
    -- (the generation AND the graph itself: a fresh ingest may restart the generation count)
    if c and c.gen == store.generation and c.data == store.data and c[key] then return c[key] end
    if not c or c.gen ~= store.generation or c.data ~= store.data then
        c = { gen = store.generation, data = store.data }; store._flowtype = c
    end
    c[key] = cites(build(store, opts), store, opts)
    return c[key]
end


-- (one solve, uncached — for an instrument that varies opts.order)
function M.solve(store, opts) return cites(build(store, opts), store, opts) end

return M
