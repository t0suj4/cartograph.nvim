-- @langs any
-- THE ANALYSIS IS GENERAL; TWO LANGUAGES ARE MODELLED IN MORE DETAIL. rw/gw/gp come
-- off the write axis and the CFG and carry no grammar. What lua and php add is
-- LITERAL TRUTHINESS — the rule that decides whether `f(x, 0)` fires a guarded
-- write — and `lang_of` below names exactly those two. Everything else gets nil,
-- which reads as 'may-write': weaker, and true. See truthy_of's warning for what
-- this looked like when the php branch was the fall-through instead.
--
-- EFFECTS: what does calling this function DO to module state — the write
-- axis + guard summaries + param predicates, discharged per call site.
-- The first consumer of the analysis ladder's facts ([[cartograph-write-axis]]):
--   rw = does the fn read/write the var        (the write axis)
--   gw = are ALL its writes guarded/set-once   (guard summaries)
--   gp = writes fire only when param |gp| is truthy(+)/falsy(−)
-- and gp DISCHARGES against the call's argv literals (the argv fold's
-- scalar/lit kinds): f(x, true) vs f(x) resolve the predicate statically.
--
-- Honesty: gp is sound in the SKIP direction only — a falsy flag proves
-- the write cannot fire; a truthy flag proves nothing extra (other guards
-- may still gate). Verdicts never claim beyond that:
--   'skips'       the predicate discharges FALSE: provably no write here
--   'writes'      unguarded writes exist (gw 1 or no gw)
--   'writes-guarded' / 'writes-once'  all writes guarded / set-once
--   'may-write'   predicate undischargeable at this site (non-literal arg)
-- Missing args discharge to falsy ONLY for lua (nil); php parameters may
-- carry defaults the graph doesn't track — those stay 'may-write'.

local argv = require 'cartograph.argv'
local callrec = require 'cartograph.callrec'
local at = require 'cartograph.at'

local M = {}

-- EFFECT-SIGNATURE REGISTRY: contracts for callees resolution can never
-- see inside (stdlib, runtime APIs) — without them every table.insert /
-- math.floor is an honest-but-useless hedge in the purity fixpoint.
-- Vocabulary per signature (absence of a signature = UNKNOWN, never pure):
--   pure = true      no module-state or world effect
--   w = {i,...}      writes its 1-based args (through references)
--   calls = {i,...}  HIGHER-ORDER: invokes its args — the passed fn's
--                    summary is inherited at the site (pcall costs what
--                    its argument costs)
--   io = true        writes the WORLD (editor/game/files) — modeled as a
--                    write to the '\1io' pseudo-var so commute/ordering
--                    machinery treats world-order for free
--   nondet = true    effect-free but not referentially transparent
--                    (os.time, math.random) — matters for idempotence
--   reads = {i,...} / returns_arg = i   parsed, INERT in v1 (read
--                    modeling and aliasing land with their consumers)
-- THREE TIERS, per the hedge census (2026-07-11):
--   exact/prefix     shipped packs, curated where the documentation lives
--   methods          receiver-untyped method names (~): s:gsub, no callee
--                    table reaches these — name-matched honesty
--   asserted         config.effects (user contracts): APPLIED but every
--                    use also HEDGES with the assertion named — user
--                    knowledge is unreliable; claims through assertions
--                    stay visibly conditional
local P = { pure = true }
local IO = { io = true }
local ND = { pure = true, nondet = true }
M.SIGS = {
    lua = {
        exact = {
            -- language core
            -- (pairs / ipairs hand their table BACK — the iteration state: `yields_arg`, read by emptyfallback.empty_fallbacks)
            -- (`reads = { i }`: looks only at the CONTENTS of argument i — never its identity, never returns it; read by
            -- emptyfallback.empty_fallbacks, the optimizer's empty-fallback hoisting)
            pairs = { pure = true, reads = { 1 }, yields_arg = { 1 } }, ipairs = { pure = true, reads = { 1 }, yields_arg = { 1 } },
            next = { pure = true, reads = { 1 } }, type = P, tostring = P,
            tonumber = P, select = P, rawget = P, rawequal = P, rawlen = { pure = true, reads = { 1 } },
            unpack = { pure = true, reads = { 1 } }, getmetatable = P,
            -- (no write, but a RAISE: a consumer that runs calls early — mix's evaluator — must not, CART-1553)
            error = { pure = true, raises = true }, assert = { pure = true, raises = true },
            rawset = { w = { 1 } }, setmetatable = { w = { 1 }, returns_arg = 1 },
            pcall = { calls = { 1 } }, xpcall = { calls = { 1 } },
            print = IO, require = IO, collectgarbage = IO,
            ['math.random'] = ND, ['math.randomseed'] = IO,
            ['os.time'] = ND, ['os.clock'] = ND, ['os.date'] = ND,
            ['os.getenv'] = ND,
            ['table.insert'] = { w = { 1 } }, ['table.remove'] = { w = { 1 } },
            ['table.sort'] = { w = { 1 }, calls = { 2 } },
            -- (table.move(a1, f, e, t [, a2]) writes a2, or a1 when a2 is absent: both, the sound over-approximation, CART-1551)
            ['table.move'] = { w = { 1, 5 } }, ['table.concat'] = { pure = true, reads = { 1 } },
            ['table.unpack'] = { pure = true, reads = { 1 } },
            -- (nvim's own, named by the hedge census of 2026-10-13: vim.trim hedged 1160 summaries on the repo)
            ['vim.trim'] = P, ['vim.list_extend'] = { w = { 1 } },
            ['debug.getinfo'] = ND, ['debug.traceback'] = ND,
            ['string.gsub'] = { calls = { 3 } }, -- repl may be a fn; strings/tables pure
            ['coroutine.wrap'] = { calls = { 1 } },
            ['coroutine.create'] = { calls = { 1 } },
            -- WoW's documented global ALIASES (the census's "opaque" bucket)
            tinsert = { w = { 1 } }, tremove = { w = { 1 } }, wipe = { w = { 1 } },
            strsub = P, strlen = P, strfind = P, strlower = P, strupper = P,
            strsplit = P, strjoin = P, format = P, gsub = P, strmatch = P,
            getglobal = P, tostringall = P,
        },
        prefix = {
            ['math.'] = P, ['string.'] = P, ['bit.'] = P,
            ['io.'] = IO, ['os.'] = IO, -- os.* not listed above: world
            ['vim.api.'] = IO, ['vim.fn.'] = IO, ['vim.uv.'] = IO,
            ['vim.cmd'] = IO, ['vim.notify'] = IO, ['vim.schedule'] = { calls = { 1 } },
            ['vim.inspect'] = P, ['vim.deepcopy'] = P, ['vim.split'] = P,
            ['vim.tbl_'] = P, ['vim.startswith'] = P, ['vim.endswith'] = P,
            ['vim.treesitter.'] = P, -- parse allocates, mutates nothing of ours
            -- TYPED receivers (CART-1621): a file handle's methods are the world's; a tree-sitter node's read its tree
            ['file.'] = IO, ['TSNode.'] = P,
            ['vim.json.'] = P, ['vim.mpack.'] = P,
            -- game runtimes (the user's real targets)
            ['game.'] = IO, ['script.'] = IO, ['rendering.'] = IO, -- factorio
            ['Map.'] = IO, ['Game.'] = IO,                          -- desynced
            ['C_'] = IO,                                            -- wow C_*
        },
        methods = { -- receiver-untyped (~): string methods + the WoW frame
            -- API surface (SetPoint/Fire/… — usually GAME objects: the
            -- call won't resolve in-corpus, but its EFFECT is known world)
            gsub = P, sub = P, find = P, match = P, gmatch = P, format = P,
            rep = P, upper = P, lower = P, byte = P, len = P,
            SetPoint = IO, SetScript = IO, Fire = IO, Show = IO, Hide = IO,
            SetText = IO, SetSize = IO, SetWidth = IO, SetHeight = IO,
            RegisterEvent = IO, UnregisterEvent = IO, SetShown = IO,
            ClearAllPoints = IO, EnableMouse = IO, SetAlpha = IO,
            SetParent = IO, SetFrameStrata = IO, CreateTexture = IO,
            CreateFontString = IO, SetTexture = IO, SetColorTexture = IO,
            GetName = P, GetParent = P, GetWidth = P, GetHeight = P,
            IsShown = P, IsVisible = P, GetText = P, GetPoint = P,
        },
    },
    php = {
        exact = {
            sort = { w = { 1 } }, rsort = { w = { 1 } }, usort = { w = { 1 }, calls = { 2 } },
            ksort = { w = { 1 } }, asort = { w = { 1 } }, arsort = { w = { 1 } },
            array_push = { w = { 1 } }, array_pop = { w = { 1 } },
            array_shift = { w = { 1 } }, array_unshift = { w = { 1 } },
            array_splice = { w = { 1 } }, settype = { w = { 1 } },
            preg_match = { w = { 3 } }, preg_match_all = { w = { 3 } },
            array_map = { calls = { 1 } }, array_filter = { calls = { 2 } },
            array_walk = { w = { 1 }, calls = { 2 } },
            call_user_func = { calls = { 1 } },
            strlen = P, substr = P, str_replace = P, implode = P, explode = P,
            sprintf = P, count = P, in_array = P, array_keys = P,
            array_values = P, array_merge = P, trim = P, strtolower = P,
            strtoupper = P, intval = P, is_array = P, is_string = P,
            is_numeric = P, isset = P, json_encode = P, json_decode = P,
            time = ND, rand = ND, mt_rand = ND,
            echo = IO, printf = IO, file_get_contents = IO,
            file_put_contents = IO, fopen = IO, fwrite = IO,
        },
        prefix = {},
        methods = {},
    },
}

-- ★ DERIVED SIGNATURES (CART-1786, the user: "build one shared summary of shared.lua for both"): a host function whose
-- runtime source is here — nvim's vim/_core/shared.lua — has a SUMMARY computed from that source by flowtype
-- (cartograph.hostsummary), and its effects signature is that summary's projection: the positions it writes through,
-- the positions it calls, and the functions it reaches outside the file (`ext`, resolved by name like any call).
-- Set per summaries() run for the store's profile; ahead of the hand table, which stays the fallback where no
-- runtime source is here. A tree that holds the source summarizes it as its own code
M.DERIVED = nil
function M.derived_for(store)
    local prof = store.data and require('cartograph.boundary').runtime_for_lang(store.data, 'lua') -- (CART-2108)
    local ok, HS = pcall(require, 'cartograph.hostsummary')
    local hs = ok and prof and HS.of(prof)
    if not hs then return nil end
    for _, x in ipairs((HS.sources(prof))) do
        if store.by_file and store.by_file[x[1]] then return nil end
    end
    local out = {}
    for key, sm in pairs(hs.fns) do
        local p = HS.effects_sig(sm)
        local sig = { derived = hs.stamp }
        local w, calls = vim.tbl_keys(p.pwx), vim.tbl_keys(p.calls)
        table.sort(w); table.sort(calls)
        if #w > 0 then sig.w = w end
        if #calls > 0 then sig.calls = calls end
        if #w == 0 and #calls == 0 then sig.pure = true end
        local r1 = sm.results and sm.results[1]
        if r1 and #r1 == 1 and r1[1][1] == 'param' and r1[1][3] == '' and type(r1[1][2]) == 'number' then sig.returns_arg = r1[1][2] end
        sig.ext = p.ext
        out[(key:gsub('#', '.'))] = sig
    end
    return out
end

-- signature lookup: derived (CART-1786) → exact → prefix (longest wins not needed; families are
-- disjoint) → method tier (~, only for method-style calls)
function M.sig_of(lang, name, is_method)
    local sl = M.SIGS[lang]
    if not sl or not name then return nil end
    if lang == 'lua' and M.DERIVED and M.DERIVED[name] and not (is_method and name:find(':', 1, true)) then return M.DERIVED[name] end
    if is_method then
        -- ★ A RECEIVER TYPED BEFORE RESOLUTION: a method call keyed `owner.m` — no colon — was re-keyed by the
        -- language's own typing (`('%s'):format(x)` / a local only ever a string: `string.format`, CART-1062 / 1150).
        -- Its owner's contract answers EXACTLY, never the name-matched `~` tier: 3258 such calls on lua/cartograph had
        -- read `mh`. The receiver is argument 1 of a method call's argv, so the contract's positions hold as written
        if not name:find(':', 1, true) and name:find('.', 1, true) then
            local sig = sl.exact[name]
            if sig then return sig end
            for p, ps in pairs(sl.prefix) do
                if name:sub(1, #p) == p then return ps end
            end
        end
        -- method calls consult the METHOD tier first: an exact entry is a
        -- contract for the GLOBAL of that name (WoW's gsub alias), not for
        -- an arbitrary receiver — the ~ grade must not be laundered away
        local last = name:match('([%w_]+)$')
        local ms = last and sl.methods[last]
        if ms then return ms, 'method~' end
        return nil
    end
    local sig = sl.exact[name]
    if sig then return sig end
    for p, ps in pairs(sl.prefix) do
        if name:sub(1, #p) == p then return ps end
    end
    return nil
end

-- literal truthiness by language family (nil = unknown)
--
-- ⚠ EVERY ARM ENDS IN nil, AND IT USED TO END IN PHP (CART-0304). The lua branch
-- was an `if` and php was the FALL-THROUGH, so a language `lang_of` cannot name —
-- ruby, javascript, python, every one but two — was given PHP's falsiness. In ruby
-- `0` and `''` are TRUTHY, so `f(x, 0)` guarding a write returned 'skips': a HARD
-- claim that the write does not happen, about one that does. The unknown answer is
-- the sound one — 'may-write' costs a weaker verdict, a wrong 'skips' costs a
-- missed edge.
-- ★ LATENT, NOT LIVE, AND SAYING WHICH IS THE POINT. Measured 2026-09-20: `gp` rides
-- a var_uses edge, and the write classifier populates those for LUA ALONE today —
-- self 21763 uses / 7 with gp, ruby 0, jquery 0. So the wrong arm was UNREACHABLE
-- through the pipeline and no shipped answer was wrong. It would have fired on the
-- first day the write axis reached a second language, which is a direction this
-- tool is actively going; a defect that is only unreachable by accident is worth
-- the same fix as one that is firing.
local function truthy_of(a, lang)
    if not a then return nil end
    if a.k == 'scalar' then
        local v = a.v
        if lang == 'lua' then
            return v ~= 'false' and v ~= 'nil'
        end
        if lang == 'php' then
            -- php: false/null/0/0.0 are falsy
            return not (v == 'false' or v == 'null' or v == 'NULL'
                or tonumber(v) == 0)
        end
        return nil -- a language whose literal truthiness is not modelled here
    end
    if a.k == 'lit' then -- a string literal
        if lang == 'lua' then return true end -- every string is truthy
        if lang == 'php' then return a.v ~= '' and a.v ~= '0' end -- php's falsy strings
        return nil
    end
    return nil -- local/expr/func/…: not a literal, unknown at this site
end

local function lang_of(file)
    return file:match('%.lua$') and 'lua'
        or file:match('%.php$') and 'php' or nil
end

--- The verdict for ONE use edge, at ONE call site of the edge's function.
--- `u` is a store.var_uses record ({to, rw, gw, gp}) or an edge; `c` is
--- the call; `file` the callee's file (for language semantics).
function M.verdict(u, c, file)
    if not u.rw or u.rw == 1 then return 'reads' end
    if u.gp and c then
        local i = u.gp > 0 and u.gp or -u.gp
        local lang = file and lang_of(file)
        local truthy
        if i > argv.n(c) then
            -- missing argument: nil in lua — php may have a default
            -- (explicit if: `and false or nil` collapses to nil)
            if lang == 'lua' then truthy = false end
        else
            truthy = truthy_of(argv.at(c, i), lang)
        end
        if truthy ~= nil then
            local fires = (u.gp > 0) == truthy
            if not fires then return 'skips' end
            -- the predicate passes: other guards may still gate — fall
            -- through to the gw-tier verdict, never a stronger claim
        else
            return 'may-write'
        end
    end
    if u.gw == 3 then return 'writes-once' end
    if u.gw == 2 then return 'writes-guarded' end
    return 'writes'
end

--- All write effects of a resolved call: { {var=id, verdict=...}, ... }.
--- Reads are omitted (they are the use edges' default story).
function M.call_writes(store, c)
    local out = {}
    if not (c and c.to) then return out end
    local fn = store.node(c.to)
    local file = fn and fn.file
    for _, u in ipairs(store.topo():var_uses_detail(c.to)) do
        if u.rw and u.rw > 1 then
            out[#out + 1] = { var = u.to, verdict = M.verdict(u, c, file) }
        end
    end
    return out
end


-- ── the EFFECTS FIXPOINT: transitive write summaries over the CSR ────────
-- One reverse-topological pass over the SCC condensation (effects are a
-- join-semilattice: unions only, no iteration — scc.lua's emission order
-- IS the pass order). A summary per fn:
--   w      { key -> tier }   key = var .. '\31' .. field ('' = whole/
--                            unknown), tier 1 unguarded / 2 guarded /
--                            3 set-once (MIN when merging)
--   gpk    { key -> ±param } the fn's OWN gp-carrying writes: dischargeable
--                            at ITS call sites (deeper predicates are not)
--   pwx    { own param idx -> true } transitive param mutation (pw + pw
--                            reached by passing a param onward)
--   h      { hedge strings, capped } refused/unresolved/opaque-arg — the
--                            summary is honest, not silently optimistic
--   over   true when the write-set blew the cap (coarsened to "many")
-- Purity: 'pure' (no w, no pwx, no h) / 'pure~' / 'writes' / 'writes~'.

-- the refusal rules whose candidate lists a call's effect is JOINED over (each a premise: the target is one of them).
-- `ambiguous`: several in-tree definitions fit; `blocked` — the candidates sit across a scope fence — is a different
-- premise and stays off unless asked for
M.JOIN = { ambiguous = true }
-- (a joined receiver that is a PARAMETER is read over its whole binding scope, CART-1683; CARTOGRAPH_SCOPE_MEMBERS=0 off)
M.SCOPE_MEMBERS = os.getenv('CARTOGRAPH_SCOPE_MEMBERS') ~= '0'
local JOIN_ROUNDS = 30 -- passes toward the join's fixpoint (cartograph needs 9, CART-1542)

-- what a pass hands the next — everything `take` reads off a summary — as one string, to compare two passes by
local function keys_of(t)
    local ks = {}
    for k, v in pairs(t or {}) do ks[#ks + 1] = tostring(k) .. '=' .. tostring(v == true or (type(v) == 'table' and '') or v) end
    table.sort(ks)
    return table.concat(ks, ',')
end
local function signature(s)
    return table.concat({ s.nk, tostring(s.over), tostring(s.mh), tostring(s.nd), tostring(s.jp),
        s.h and table.concat(s.h, '\1') or '', keys_of(s.w), keys_of(s.gpk), keys_of(s.pwx), keys_of(s.cpo),
        s.gh and (s.gh[1][1] .. '=' .. s.gh[1][2] .. '/' .. #s.gh) or '',
        -- (the TOTALS too: a hedge counted past the cap changes no listed entry, and the fixpoint must not stop before
        -- the count settles — `complete` is judged by it, CART-1902)
        tostring(s.nh), tostring(s.ngh) }, '\0')
end

-- a summary's pending pairs (cpo) in KEY order: substituting them in `pairs` order raised their hedges in an order
-- that changed run to run (LuaJIT seeds its string hash per process), and a hedge list is part of the signature
local function cpo_sorted(cpo)
    local ks = {}
    for k in pairs(cpo or {}) do ks[#ks + 1] = k end
    table.sort(ks)
    local i = 0
    return function () i = i + 1; local k = ks[i]; if k ~= nil then return k, cpo[k] end end
end

local CAP = 200   -- write-set keys per summary before honest coarsening
local HCAP = tonumber(os.getenv('CARTOGRAPH_HEDGE_CAP') or '') or 4 -- hedges kept per summary (a census lifts it: CART-1681)

-- the param predicate of the CALL SITE being taken (CART-1567): what a call under `if not validator` brings in fires
-- only when that holds, so its keys carry the site's gp — set around one site's processing, nil otherwise
local SITE_GP
-- the flow analysis for this summaries() run (config.effects_flow), nil when off
local FLOW
local INDIRECT -- (the current summaries' writers through a parameter, by var: M.indirect_writers)
-- `gp` (±param): the write fires only under that predicate. A key added UNGUARDED, or under another predicate, is
-- unguarded: it may fire either way (the order of the adds does not decide it)
local function s_add(sum, key, tier, gp)
    gp = gp or SITE_GP
    local w = sum.w
    local cur = w[key]
    if cur then
        if tier < cur then w[key] = tier end
        local g = sum.gpk and sum.gpk[key]
        if g and g ~= gp then sum.gpk[key] = nil end
    elseif sum.nk >= CAP then
        sum.over = true
    else
        sum.nk = sum.nk + 1
        w[key] = tier
        if gp then sum.gpk = sum.gpk or {}; sum.gpk[key] = gp end
    end
end

-- a hedge raised under the site's param predicate is GUARDED (gh: { why, ±param }): a caller whose argument decides the
-- predicate false never meets it (vim.validate's deprecated table form, CART-1567)
local function s_hedge(sum, why, gp)
    gp = gp or SITE_GP
    if gp then
        local g = sum.gh
        if not g then g = {}; sum.gh = g end
        -- (each distinct guarded hedge once, as `h` below, and COUNTED past the cap: a list the cap cut is incomplete,
        -- and a caller discharging every LISTED one must not read the rest as discharged too — CART-1902)
        for i = 1, #g do if g[i][1] == why and g[i][2] == gp then return end end
        if #g < HCAP then g[#g + 1] = { why, gp } end
        sum.ngh = (sum.ngh or 0) + 1
        return
    end
    local h = sum.h
    if not h then h = {}; sum.h = h end
    -- (each distinct hedge kept once: a callee's chain arrives through every call to it; the scan is bounded by HCAP)
    for i = 1, #h do if h[i] == why then return end end
    if #h < HCAP then h[#h + 1] = why end
    sum.nh = (sum.nh or 0) + 1
end

-- is `name` a FRESH local of `fn` — defined in it, and only by statements that read nothing (a literal right side,
-- `local out = {}`)? From the dataflow rows (df.stmts: def/use per statement). Memoized per function node.
local fresh_memo = setmetatable({}, { __mode = 'k' })
local function fresh_local(fn, name)
    local m = fresh_memo[fn]
    if not m then
        m = {}
        fresh_memo[fn] = m
        local ok, stmts = pcall(require('cartograph.df').stmts, fn)
        local seen, stale = {}, {}
        for _, st in ipairs(ok and stmts or {}) do
            for _, d in ipairs(st.def or {}) do
                seen[d] = true
                if #(st.use or {}) > 0 then stale[d] = true end
            end
        end
        for d in pairs(seen) do m[d] = not stale[d] end
    end
    return m[name] == true
end


-- resolve a call argument to what a callee-side param write would hit:
-- a same-file module var ('var'), the CALLER's own param ('param'), a local
-- this call made ('fresh': no effect outside it), or nothing nameable ('opaque')
-- ★ AN ABSENT ARGUMENT IS NOTHING TO MUTATE (CART-1670): `M.ho_term(a, b)` into a callee that mutates its 4th param
-- hands it nil in lua — no caller table is reached. Absent only when nothing can fill the position: the call passes no
-- argument at all, or its LAST one cannot expand (a trailing call or `...` returns any number of values — the
-- extractor records both as `expr`; a splat as `spread`). Lua only: python's mutable default is shared state, php's
-- default is per-call but unproven here. Measured: 627 of 1495 opaque param-mutation positions on lua/cartograph.
local NONEXPANDING = { lit = true, ['local'] = true, field = true, ctor = true, func = true, scalar = true,
    concat = true, class = true, callable = true }
local function absent(c, i)
    local n = argv.n(c)
    if i <= n then return false end
    if not (callrec.file(c) or ''):match('%.lua$') then return false end
    if n == 0 then return true end
    local last = argv.at(c, n)
    return last ~= nil and NONEXPANDING[last.k] == true
end

local function arg_target(store, c, i, caller)
    local a = argv.at(c, i)
    if not a then return absent(c, i) and 'absent' or 'opaque' end
    -- a LOCAL names the table itself; a FIELD path (`w.order`, `S[k].x`, CART-1560) names a table REACHABLE from its
    -- root, so the write lands in the root's first field (`S.list[i] = x` is recorded the same way by the extractor,
    -- with the same blind spot: no alias analysis; a bracket or unknown first field is the root's whole '' key)
    local name, field = a.name, ''
    if a.k == 'field' and name then name, field = name:match('^([^.]+)%.?([^.]*)') end -- ('root.first.…')
    if (a.k == 'local' or a.k == 'field') and name then
        -- ★ THE BINDING, NOT THE NAME (CART-1715): the argument's binder at its site (argv's `bd`, the scope model) —
        -- a parameter or local named like a module var is not that var (`function M.f(cache) fill(cache) end` wrote the
        -- module's `cache`). A binder with a declaration row: the var declared on THAT row, if the extractor minted one (a
        -- file-level `do` block's local is module state too); a parameter: never a var; no binder: a global, which the
        -- language names; no scope model (bd nil): the name, as before
        local bd = a.bd
        local row = bd and (bd >= 0 and bd or bd <= -3 and -bd - 3) or nil
        if bd ~= -2 then
            for _, n in ipairs(store.by_file[callrec.file(c)] or {}) do
                if n.kind == 'var' and n.name == name and (not row or (n.range and at.sl(n.range) == row)) then
                    return 'var', n.id .. '\31' .. field
                end
            end
        end
        local ps = caller and caller.params
        if ps then
            for pi = 1, #ps do
                if ps[pi] == name then return 'param', pi end
            end
        end
        -- a FRESH local (CART-1494): every definition of it in this function reads nothing — `local out = {}` — so it
        -- holds a table made by this call (or an immutable literal) and a write into it is the call's own business.
        -- It can still ESCAPE (stored into module state, handed to a storing callee), but that store is a write of
        -- its own and recorded as one. core's M.keys sorting its own `out` made eq, show and 7 more basis fns `~`.
        -- (never for a FIELD of one: `w.order = p` stores the caller's table into a fresh `w` without defining `w`)
        if a.k == 'local' and caller and fresh_local(caller, a.name) then return 'fresh' end
        -- a local DERIVED from a param (CART-1566): `local v = spec[2]` over `for _, spec in pairs(opt)` is part of opt —
        -- the extractor's per-language derived_locals, carried on the function node
        local dp = caller and caller.derived and caller.derived[name]
        if dp then return 'param', dp end
        return 'opaque' -- a plain local: mutation invisible outside — but
        -- it MAY alias module state; the caller hedges (no alias analysis)
    end
    if a.k == 'scalar' or a.k == 'lit' then return 'value' end -- immutable
    if a.k == 'ctor' then return 'fresh' end -- (`{ … }`: made by the argument list, CART-1547)
    return 'opaque'
end

local VERDICT_TIER = { ['writes-once'] = 3, ['writes-guarded'] = 2,
    ['may-write'] = 2, writes = 1 }

-- world effects ride a pseudo-var key: every conflict/tier machinery
-- (commute, min-merge) treats world-order like state-order for free
local IOKEY = '\1io\31'
-- the module var named `name` in `file` (a file-level local the extractor minted) -> its id | nil
local fv_memo = setmetatable({}, { __mode = 'k' })
local function file_var(store, file, name)
    local per = fv_memo[store]
    if not per or per.gen ~= store.generation then per = { gen = store.generation }; fv_memo[store] = per end
    local m = per[file]
    if not m then
        m = {}
        for _, n in ipairs(store.by_file[file] or {}) do if n.kind == 'var' and n.name and m[n.name] == nil then m[n.name] = n.id end end
        per[file] = m
    end
    return m[name]
end
-- ★ A CAPTURED WRITE SETTLES AT ITS OWNER (CART-1693): `\1cap:<file>:<row:col>:<name>:<i>` is a store into a value a
-- closure captured from the function at row:col. Every function it reaches by inheritance writes state it does not
-- own — except the OWNER: there a captured LOCAL is its own (a closure filling `acc` is the owner's business, not an
-- effect of calling it) and a captured PARAMETER is that parameter's mutation (pwx). A `chunk` owner is module state:
-- never settled
local function settle_captured(store, sum, members)
    local own
    for key in pairs(sum.w) do
        if key:sub(1, 5) == '\1cap:' then
            local file, r, c, i = key:match('^\1cap:(.-):(%d+):(%d+):[^:]*:(%d+)\31$')
            if file then
                if not own then
                    own = {}
                    local at = require 'cartograph.at'
                    for _, fid in ipairs(members) do
                        local n = store.node(fid)
                        if n and n.range then own[(n.file or '') .. ':' .. at.sl(n.range) .. ':' .. at.sc(n.range)] = true end
                    end
                end
                if own[file .. ':' .. r .. ':' .. c] then
                    sum.w[key] = nil; sum.nk = sum.nk - 1
                    if sum.gpk then sum.gpk[key] = nil end
                    if i ~= '0' then sum.pwx = sum.pwx or {}; sum.pwx[tonumber(i)] = true end
                end
            end
        end
    end
end
M.IOKEY = IOKEY

-- ── HIGHER-ORDER THROUGH A PARAMETER (CART-1495) ──────────────────────────
-- A call `k(x)` where k is a PARAMETER (the resolver's `higher-order` refusal, which names the parameter's OWNER fn
-- and its index) runs whatever a call to the owner passes there. It is a PENDING PAIR (owner, j) in the summary, not
-- a hedge; it travels up through nested closures, and at every CALL TO THE OWNER it is substituted with that call's
-- argument j: an inline function or a named one (its summary inherited), the caller's own parameter (a new pair), a
-- member of the same component (already in the shared summary), else a named hedge. A pair still pending makes the
-- function hedged: it is as pure as what it is handed. (The matcher's CPS `go(…, k)` hedged every basis function
-- that matches: "refused (higher-order): k @match.lua:231".)
local function cp_add(sum, owner, j)
    sum.cpo = sum.cpo or {}
    sum.cpo[owner .. '\0' .. j] = { owner = owner, j = j }
end
-- the TIERS a summary hands whatever folds it in, beside its writes: the overflow, its first hedge, the name-matched
-- method tier, nondet, the join premise. EVERY path folding one summary into another goes through here — a resolved
-- callee, a callback, a substituted pair — because each path that copied them by hand dropped some (CART-1543,
-- CART-1558: oracle.lua's `stop` read plain pure over a joined pcall callback)
-- `c` / `file`: the call site and the callee's file, when there is one — a guarded hedge is discharged there
local function tiers(sum, ts, c, file)
    if ts.over then sum.over = true end
    -- EVERY hedge of the callee, not its first (CART-1681): a caller that inherited only `h[1]` showed one link of a
    -- chain, so fixing that root revealed the next and a census could not tell which fixes clean a summary
    for _, why in ipairs(ts.h or {}) do s_hedge(sum, why) end
    for _, x in ipairs(ts.gh or {}) do
        if not c or M.verdict({ rw = 2, gw = 1, gp = x[2] }, c, file) ~= 'skips' then s_hedge(sum, x[1]) end
        if not c then break end
    end
    -- ★ AN INCOMPLETE LIST IS NEVER DISCHARGED BY ITS LISTED PART (CART-1902). The cap kept HCAP guarded hedges; one it
    -- dropped may hold at this call even when every listed one is discharged here, so the caller keeps a hedge that
    -- says so — premise.promotable's rule, at the one place a discharge decides
    local listed = #(ts.gh or {})
    if c and (ts.ngh or listed) > listed then
        s_hedge(sum, ('%d guarded hedge(s) past the cap, not listed: not discharged here'):format(ts.ngh - listed))
    end
    if ts.mh then sum.mh = true end
    if ts.nd then sum.nd = true end
    if ts.jp then sum.jp = true end
end
-- a callee or callback summary folded into `sum`
local function inherit(sum, ts)
    tiers(sum, ts)
    for key, tier in pairs(ts.w) do s_add(sum, key, tier) end
    if ts.pwx then s_hedge(sum, 'a function handed in as an argument mutates its params') end
    for k, p in pairs(ts.cpo or {}) do sum.cpo = sum.cpo or {}; sum.cpo[k] = p end
end
-- the PARAMETER `name` refers to inside `caller`: its own (caller, index), or — when the caller neither declares nor
-- defines it (a closure passing on a captured `k`) — the innermost ENCLOSING function's, by range in the same file
local function param_of(store, caller, name)
    for pi, p in ipairs(caller.params or {}) do if p == name then return caller.id, pi end end
    -- (a local DERIVED from a param — `spec[2]` over `for _, spec in pairs(opt)`, CART-1566 — calls what that param holds:
    -- each caller says what it passed there — a literal, no call; its own table, the hedge)
    local dp = caller.derived and caller.derived[name]
    if dp then return caller.id, dp end
    local ok, stmts = pcall(require('cartograph.df').stmts, caller)
    for _, st in ipairs(ok and stmts or {}) do
        for _, d in ipairs(st.def or {}) do if d == name then return nil end end -- (a local of its own)
    end
    if not caller.range then return nil end
    local at = require 'cartograph.at'
    local cs, ce = at.sl(caller.range), at.el(caller.range)
    local best, bi, bsz
    for _, f in ipairs(store.by_file[caller.file] or {}) do
        if f ~= caller and (f.kind == 'function' or f.kind == 'method') and f.range then
            local fs, fe = at.sl(f.range), at.el(f.range)
            if fs <= cs and ce <= fe and (not bsz or fe - fs < bsz) then
                for pi, p in ipairs(f.params or {}) do
                    if p == name then best, bi, bsz = f, pi, fe - fs end
                end
            end
        end
    end
    if best then return best.id, bi end
end
-- substitute argument j of call `c` (made by `caller`) for a pending pair owned by the callee
local function subst(store, sums, sum, c, caller, j, tname, member)
    if callrec.method(c) then
        s_hedge(sum, ('calls parameter %d of method %s @%s:%d'):format(j, tname, callrec.file(c) or '?', (callrec.line(c) or -1) + 1))
        return
    end
    local a = argv.at(c, j)
    if not a or a.k == 'lit' or a.k == 'scalar' then return end -- (nothing or a value: calling it raises, no write)
    local target = a.to
    if not target and (a.k == 'local' or a.k == 'callable') and a.name then
        local owner, pi = nil, nil
        if caller then owner, pi = param_of(store, caller, a.name) end
        if owner then cp_add(sum, owner, pi); return end -- (handing on a parameter: the pair moves to its owner)
        -- (the function its BINDER declares — argv's `bd`, CART-1715: an inner local / the file's outermost one is the
        -- function defined on its declaration row; a global is named by the language; no scope model: the name)
        local bd = a.bd
        local row = bd and (bd >= 0 and bd or bd <= -3 and -bd - 3) or nil
        if bd == nil or bd == -1 or row then
            for _, fn2 in ipairs(store.by_file[callrec.file(c)] or {}) do
                if (fn2.kind == 'function' or fn2.kind == 'method') and fn2.name == a.name
                    and (not row or (fn2.range and at.sl(fn2.range) == row)) then target = fn2.id; break end
            end
        end
    end
    if target and member(target) then return end -- (its effects are this component's own)
    local ts = target and sums[target]
    if ts then inherit(sum, ts); return end
    s_hedge(sum, ('calls parameter %d of %s with an unknown function @%s:%d')
        :format(j, tname, callrec.file(c) or '?', (callrec.line(c) or -1) + 1))
end

-- ── STRUCTURE NARROWS THE JOIN (CART-1572) ─────────────────────────────────────────────────────────────────────────
-- The members a function calls on one receiver name (`store.node(id)`, `store.topo()`) are evidence of what the
-- receiver holds: a joined candidate whose OWNER — the module or class its name is a member of — does not declare
-- every one of them cannot be the target. `store.node` joined store.lua's M.node, algebra/core's M.node and cinterp's
-- C.node; with `store.topo` beside it only store.lua's M fits. The same premise the join already rests on (`jp`), made
-- tighter; a receiver no candidate's owner fits keeps the hedge.
local struct_memo = setmetatable({}, { __mode = 'k' })
local function owner_of(id) -- 'file::Owner.m@l' / 'file::Owner:m@l' -> 'file::Owner', 'm'
    local file, name = tostring(id):match('^(.-)::(.-)@%d+$')
    local owner, m = nil, nil
    if name then owner, m = name:match('^(.+)[.:]([%w_]+)$') end
    if owner then return file .. '::' .. owner, m end
end
local function structure(store)
    local s = struct_memo[store]
    if s and s.gen == store.generation then return s end
    s = { gen = store.generation, owners = {}, recv = {} }
    for _, n in ipairs(store.data.nodes) do
        if n.kind == 'function' or n.kind == 'method' then
            local ok, m = owner_of(n.id)
            if ok then s.owners[ok] = s.owners[ok] or {}; s.owners[ok][m] = true end
        end
    end
    struct_memo[store] = s
    return s
end
-- the receiver name of call `c` (`r.m` / `r:m`, r a plain name) and the members `caller` calls on it
local function calls_on(store, s, fid)
    local per = s.recv[fid]
    if not per then
        per = {}
        for _, x in ipairs(store.topo():sites(fid)) do
            local rx, mx = tostring(callrec.full(x) or ''):match('^([%a_][%w_]*)[.:]([%w_]+)$')
            if rx then per[rx] = per[rx] or {}; per[rx][mx] = true end
        end
        s.recv[fid] = per
    end
    return per
end
-- ★ A PARAMETER NEVER REBOUND HOLDS ONE VALUE IN ITS WHOLE SCOPE (CART-1683): the members called on `store` anywhere in
-- the function that binds it — its closures too — are all the receiver's. A closure that calls only `store.node(id)`
-- joined cinterp's C.node beside store.lua's M.node, and that one false candidate carried cinterp's hedges into ~3,900
-- summaries; the binder's own `store.topo()` rules it out. Only for a real parameter its function never reassigns,
-- and never through a function inside it that binds the name again (a param or a local of its own) -> { member } | nil
local function scope_members(store, s, caller, r)
    local oid = param_of(store, caller, r)
    local owner = oid and store.node(oid)
    if not (owner and owner.range and owner.file) then return nil end
    local isparam = false
    for _, p in ipairs(owner.params or {}) do if p == r then isparam = true end end
    if not isparam then return nil end -- (a local derived from a param, CART-1566, is not the param's value)
    s.scope = s.scope or {}
    local key = owner.id .. '\0' .. r
    if s.scope[key] ~= nil then return s.scope[key] or nil end
    local df, at = require 'cartograph.df', require 'cartograph.at'
    local function defines(f, own)
        if not own then for _, p in ipairs(f.params or {}) do if p == r then return true end end end
        local ok, stmts = pcall(df.stmts, f)
        if not ok then return true end -- (no statements: no claim it is not rebound)
        for _, st in ipairs(stmts or {}) do for _, d in ipairs(st.def or {}) do if d == r then return true end end end
        return false
    end
    local out = false
    if not defines(owner, true) then
        local os_, oe = at.sl(owner.range), at.el(owner.range)
        local inner, rebind = {}, {}
        for _, f in ipairs(store.by_file[owner.file] or {}) do
            if f ~= owner and (f.kind == 'function' or f.kind == 'method') and f.range then
                local fs, fe = at.sl(f.range), at.el(f.range)
                if os_ <= fs and fe <= oe then
                    inner[#inner + 1] = { f = f, s = fs, e = fe }
                    if defines(f) then rebind[#rebind + 1] = { s = fs, e = fe } end
                end
            end
        end
        local function shadowed(x) for _, b in ipairs(rebind) do if b.s <= x.s and x.e <= b.e then return true end end end
        out = {}
        for m in pairs(calls_on(store, s, owner.id)[r] or {}) do out[m] = true end
        for _, x in ipairs(inner) do
            if not shadowed(x) then for m in pairs(calls_on(store, s, x.f.id)[r] or {}) do out[m] = true end end
        end
        -- (the caller itself must see the binder's value: inside a rebinding function it sees another)
        local cs, ce = caller.range and at.sl(caller.range), caller.range and at.el(caller.range)
        if caller ~= owner and not (cs and not shadowed({ s = cs, e = ce })) then out = false end
    end
    s.scope[key] = out
    return out or nil
end
local function receiver_members(store, c, caller)
    local r = tostring(callrec.full(c) or ''):match('^([%a_][%w_]*)[.:][%w_]+$')
    if not (r and caller) then return nil end
    local s = structure(store)
    local mine = calls_on(store, s, caller.id)[r]
    if mine and M.SCOPE_MEMBERS then
        local wide = scope_members(store, s, caller, r)
        if wide then return wide, s end -- (the caller's own calls are among them: it sits in the binder's scope)
    end
    return mine, s
end
-- the METHOD sets of the store's active profile and its language's base profile (luajit's string, file): `T -> {m}`
local function profile_methods(store, s)
    if s.pmeth ~= nil then return s.pmeth or nil end
    local P = require 'cartograph.spec.profile'
    local prt = require('cartograph.boundary').runtime_for_lang(store.data, 'lua') -- (the Lua profile, CART-2108)
    local prof = prt and P.load(prt)
    local out = false
    if prof and prof.sigs then
        out = {}
        local function add(sigs)
            for key, sig in pairs(sigs or {}) do
                local ty, m = tostring(key):match('^(.-)#(.+)$')
                if ty and type(sig) == 'table' and sig.method then out[ty] = out[ty] or {}; out[ty][m] = true end
            end
        end
        add(prof.sigs)
        local base = P.base_for(prof.lang)
        if base and base ~= prt then local bp = P.load(base); add(bp and bp.sigs) end
    end
    s.pmeth = out
    return out or nil
end
-- a Lua file's TOP-LEVEL table bindings: name -> the module path it requires (`local x = require 'a.b'`), or true
-- for a table the file makes itself (`local M = {}`). Read once per file from its `local` lines; a name bound to
-- anything else, or bound twice in DISAGREEING ways, is no binding (CART-1572)
local bind_memo = setmetatable({}, { __mode = 'k' })
function M._file_bindings(store, file)
    local per = bind_memo[store]
    if not per or per.gen ~= store.generation then per = { gen = store.generation }; bind_memo[store] = per end
    if per[file] then return per[file] end
    local out, seen = {}, {}
    local path = file and (store.data.root or '') .. '/' .. file
    local f = path and io.open(path)
    if f then
        for line in f:lines() do
            -- (at ANY depth: `local P = require 'cartograph.helmprov'` inside a function binds P too — so long as every
            -- binding of the name in the file AGREES; two that differ are no binding)
            local function bind(name, v)
                if seen[name] ~= nil and seen[name] ~= v then v = false end
                seen[name] = v
                out[name] = v or nil
            end
            -- (a `require` binding ANYWHERE on a line — a one-line function binds mid-line; any other `local x =` that
            -- starts a line is a binding to something else, which unbinds the name)
            local hit = false
            -- (never in a COMMENT: a comment quoting `local store = require …` bound `store` for the whole file)
            local code = line:gsub('%-%-.*$', '')
            -- (`require('x').T` binds the module's FIELD table: `x#T` — tactic.lua's T.step is M.T.step, never the
            -- executor M.step beside it; a chain that is then CALLED, `require('x').load()`, binds a value the module
            -- MADE: `x#()`, a function of x's package — algebra.load() returns algebra/core.lua's M)
            for name, mod, chain, after in code:gmatch('local%s+([%a_][%w_]*)%s*=%s*require%s*%(?%s*[\'"]([^\'"]+)[\'"]%s*%)?([%.%w_]*)%s*(.?)') do
                if chain == '' then bind(name, mod)
                elseif after == '(' or after == '"' or after == "'" or after == '{' then bind(name, mod .. '#()')
                elseif after == ':' or after == '[' then bind(name, false)
                else bind(name, mod .. '#' .. chain:sub(2)) end
                hit = true
            end
            -- (an ACCESSOR: `local function A() return [assert(]require('x')….load()[)] end` returns a value of x's
            -- package — `x#()fn`; a local assigned its call, `local a = A()`, holds that value: `x#()`)
            local fname, body = code:match('^%s*local%s+function%s+([%a_][%w_]*)%s*%(%s*%)%s*return%s+(.-)%s+end%s*$')
            if fname then
                body = body:match('^assert%s*%((.*)%)$') or body
                local amod = body:match('^require%s*%(?%s*[\'"]([^\'"]+)[\'"]%s*%)?[%.%w_]*%s*%(%s*%)$')
                bind(fname, amod and (amod .. '#()fn') or false)
                hit = true
            end
            if not hit then
                local name, rest = code:match('^%s*local%s+([%a_][%w_]*)%s*=%s*(.-)%s*$')
                local acc = name and rest:match('^([%a_][%w_]*)%s*%(%s*%)$')
                local av = acc and seen[acc]
                if name and type(av) == 'string' and av:sub(-5) == '#()fn' then bind(name, av:sub(1, -3))
                elseif name then bind(name, rest:match('^{%s*}$') and true or false) end
            end
        end
        f:close()
    end
    per[file] = out
    return out
end
--- the candidates of a joined call that STRUCTURE admits (all of them when the call has no plain receiver). A METHOD
--- call whose receiver an EXTERNAL profile type also fits (`x:type()` alone: TSNode as much as ir.lua's P) admits
--- none: the join's premise — the target is one of the project's candidates — is then a guess, and P:type's memo
--- write (ir.lua's ITYPE) had flooded hundreds of summaries through it
function M.structural_cands(store, c, caller, cands)
    local full = tostring(callrec.full(c) or '')
    -- a COLON call passes its receiver as self: only a method — `T:f`, or a first parameter `self` — can be its target
    -- (the resolver's own rule for one candidate, CART-1491; `store.topo():sites()` had joined three modules' M.sites)
    if callrec.method(c) then
        local ts = require('cartograph.providers.treesitter')
        local keep = {}
        for _, id in ipairs(cands) do local n = store.node(id); if n and ts._takes_self(n) then keep[#keep + 1] = id end end
        cands = keep
        if #cands == 0 then return cands end
    end
    -- a receiver that NAMES its module — `require('cartograph.parseview').view` — is that module: a candidate in
    -- another file is none (it had joined rescols / edgecols / nodecols's M.view). So is a receiver its file BINDS at
    -- the top level: `local callrec = require 'cartograph.callrec'` (callrec.file had joined refresh.lua's M.file),
    -- or `local M = {}` — the file's own table (M.match had joined every other file's M.match)
    local mod = full:match('^require%s*%(?%s*[\'"]([^\'"]+)[\'"]%s*%)?[.:]')
    local own
    if not mod then
        local r = full:match('^([%a_][%w_]*)[.:]')
        local acc = not r and full:match('^([%a_][%w_]*)%s*%(%s*%)[.:]') -- (`A().node`: the accessor's value)
        local b = (r or acc) and M._file_bindings(store, callrec.file(c))[r or acc]
        if type(b) == 'string' and b:sub(-5) == '#()fn' then b = acc and b:sub(1, -3) or nil -- (the accessor ITSELF is no module)
        elseif acc then b = nil end
        if b == true then own = callrec.file(c) elseif b then mod = b end
    end
    if own then
        local keep = {}
        for _, id in ipairs(cands) do if tostring(id):sub(1, #own + 2) == own .. '::' then keep[#keep + 1] = id end end
        return keep
    end
    if mod then
        local path
        mod, path = mod:match('^([^#]*)#?(.*)$')
        local member = full:match('[.:]([%w_]+)$') or ''
        local tail = mod:gsub('%.', '/')
        local keep = {}
        for _, id in ipairs(cands) do
            local f = tostring(id):match('^(.-)%.lua::') or ''
            local g = f:gsub('/init$', '')
            -- (bound to a FIELD of the module: only a function defined under that path — `M.T.step` for T = …).T)
            if path == '()' then
                -- (a value the module made: any function of its PACKAGE — x.lua, x/init.lua, x/**)
                if not (('/' .. g .. '/'):find('/' .. tail .. '/', 1, true) or ('/' .. f .. '/'):find('/' .. tail .. '/', 1, true)) then g = '' end
                if g ~= '' then keep[#keep + 1] = id end
                g = ''
            elseif path ~= '' then
                local name = tostring(id):match('::(.-)@%d+$') or ''
                local want = path .. '.' .. member
                if not (name == want or name:sub(-#want - 1) == '.' .. want) then g = '' end
            end
            -- (a suffix EITHER way: `x.real2` names root real2.lua, and `cartograph.store` names lua/cartograph/store.lua —
            -- the one-way match kept no candidate of a `lua/` tree: all 524 bound receivers of the repo hedged, CART-1683)
            if g ~= '' and (tail == g or tail:sub(-#g - 1) == '/' .. g or g:sub(-#tail - 1) == '/' .. tail) then keep[#keep + 1] = id end
        end
        return keep
    end
    local called, s = receiver_members(store, c, caller)
    if not called then return cands end
    if callrec.method(c) then
        for _, ms in pairs(profile_methods(store, s) or {}) do
            local all = true
            for m in pairs(called) do if not ms[m] then all = false; break end end
            if all then return {} end
        end
    end
    local out = {}
    for _, id in ipairs(cands) do
        local ok = owner_of(id)
        local ms = ok and s.owners[ok]
        local all = ms ~= nil
        if all then for m in pairs(called) do if not ms[m] then all = false; break end end end
        if all then out[#out + 1] = id end
    end
    return out
end

-- does the name `root` reach a GLOBAL at call `c` — no module var of the file, no parameter or local of the caller or
-- of any function enclosing it defines it? Only then may a builtin's signature describe it (a `local require = …`
-- is anyone's function)
local function global_root(store, c, caller, root)
    local fns = store.by_file[callrec.file(c)] or {}
    for _, n in ipairs(fns) do
        if n.kind == 'var' and n.name == root then return false end
    end
    if not caller then return true end
    local at = require 'cartograph.at'
    local cs, ce = caller.range and at.sl(caller.range), caller.range and at.el(caller.range)
    for _, f in ipairs(fns) do
        if (f.kind == 'function' or f.kind == 'method') and (f == caller
            or (cs and f.range and at.sl(f.range) <= cs and ce <= at.el(f.range))) then
            for _, p in ipairs(f.params or {}) do if p == root then return false end end
            local ok, stmts = pcall(require('cartograph.df').stmts, f)
            for _, st in ipairs(ok and stmts or {}) do
                for _, d in ipairs(st.def or {}) do if d == root then return false end end
            end
        end
    end
    return true
end
-- a BUILTIN handed to a higher-order call by NAME (`pcall(require, m)`, `pcall(vim.fn.x, …)`): when its root is a
-- global and its signature writes and calls no argument, its io / nondet are the call's — true when applied
local function builtin_callback(store, c, caller, a, lang, sum)
    if not (lang and a.name and (a.k == 'local' or a.k == 'field')) then return false end
    if not global_root(store, c, caller, a.name:match('^[^.]+')) then return false end
    local s2 = M.sig_of(lang, a.name)
    if not s2 or s2.w or s2.calls then return false end
    if s2.io then s_add(sum, IOKEY, 1) end
    if s2.nondet then sum.nd = true end
    return true
end

--- Compute (and cache per graph generation) every fn's write summary.
-- (what an argument position names, for a consumer composing a callee's param effects at a call: 'var', var id
-- .. '\31' .. first field | 'param', index | 'fresh' | 'absent' (no argument can be there) | 'opaque' — the writers
-- census, CART-1670)
M._arg_target = arg_target

--- WRITERS THROUGH A PARAMETER (CART-1670): the module vars a function hands to a callee that MUTATES that parameter —
--- `add(M.cache, x)` into `local function add(t, k) t[k] = true end` writes M.cache, and the write edge is `add`'s on
--- its own param, never M.cache's. Per CALLER, never per shared summary: a recursive group does not make every member a
--- writer. -> { [var id] = { [fn id] = callee id } } (the summaries are computed if they were not)
function M.indirect_writers(store)
    M.summaries(store)
    return store._fxpwv or {}
end

function M.summaries(store)
    if store._fx and store._fxgen == store.generation then return store._fx end
    -- (config.effects_flow: the flow analysis's verdicts for ambiguous calls, CART-1621 — M.FLOW forces it for a test)
    FLOW = (M.FLOW or require('cartograph.config').effects_flow) and require('cartograph.flowtype').of(store) or nil
    M.DERIVED = not M.NODERIVED and M.derived_for(store) or nil -- (M.NODERIVED: the hand table alone — an instrument)
    INDIRECT = {}; store._fxpwv = INDIRECT -- (var key -> { [caller fn id] = callee }: see M.indirect_writers)
    local scc = require 'cartograph.scc'
    local ids = {}
    for _, n in ipairs(store.data.nodes) do
        if n.kind == 'function' or n.kind == 'method' then
            ids[#ids + 1] = n.id
        end
    end
    table.sort(ids)
    -- an INLINE callback (`table.sort(out, function (a, b) … end)`, its argv `to` = the minted `sort#cb` node) is no
    -- call edge of its enclosing function, so the condensation could summarize the function BEFORE the callback and
    -- hedge "callback effects unknown" (CART-1494). Order them: the callback is a successor of the function.
    local extra = {}
    for _, c in ipairs(store.data.calls or {}) do
        local fn = callrec.fn(c)
        if fn then
            for ai = 1, argv.n(c) do
                local a = argv.at(c, ai)
                if a and a.k == 'func' and a.to then
                    local l = extra[fn]; if not l then l = {}; extra[fn] = l end
                    l[#l + 1] = a.to
                end
            end
        end
    end
    local adj = store.uses
    if next(extra) then
        local base, memo = store.uses, {}
        adj = setmetatable({}, { __index = function (_, v)
            if memo[v] ~= nil then return memo[v] or nil end
            local u, x = base[v], extra[v]
            local out = u
            if x then
                out = {}
                for _, w in ipairs(u or {}) do out[#out + 1] = w end
                for _, w in ipairs(x) do out[#out + 1] = w end
            end
            memo[v] = out or false
            return out
        end })
    end
    local con = scc.condense(adj, ids)
    -- ★ A GUARDED EDGE INSIDE A CYCLE ORDERS NOTHING (CART-1567). vim.validate calls vim.deprecate only under `not
    -- validator`, and vim.deprecate calls vim.validate back: one component, one SHARED summary, so deprecate's writes
    -- reached every caller of validate whatever it passed. An edge whose every site is param-guarded (c.gp) and that
    -- closes a cycle leaves the condensation: its callee may come later, and that site takes the previous pass's
    -- summary like a joined candidate (`stale` → the least fixpoint). Each member then has its OWN summary, and the
    -- guard is discharged at its callers
    do
        local guarded, open = {}, {}
        for _, c in ipairs(store.data.calls or {}) do
            local fn, to = callrec.fn(c), callrec.to(c)
            if fn and to and con.comp[fn] and con.comp[fn] == con.comp[to] and fn ~= to then
                local k = fn .. '\0' .. to
                if c.gp then guarded[k] = true else open[k] = true end
            end
        end
        local cut = {}
        for k in pairs(guarded) do
            if not open[k] then
                local fn, to = k:match('^(.-)%z(.*)$')
                local l = cut[fn]; if not l then l = {}; cut[fn] = l end
                l[to] = true
            end
        end
        if next(cut) then
            local base, memo = adj, {}
            adj = setmetatable({}, { __index = function (_, v)
                if memo[v] ~= nil then return memo[v] or nil end
                local u, x = base[v], cut[v]
                local out = u
                if u and x then
                    out = {}
                    for _, w in ipairs(u) do if not x[w] then out[#out + 1] = w end end
                end
                memo[v] = out or false
                return out
            end })
            con = scc.condense(adj, ids)
        end
    end
    -- ONE pass over the condensation, callees first. A JOINED call's candidates are no call edges (ordering by them
    -- would merge every cycle through an ambiguous name into one component — 1674 functions sharing a summary on
    -- this repo), so a candidate may not be summarized yet when its call is reached: the pass takes the PREVIOUS
    -- pass's summary (nothing in the first) and marks itself STALE, and passes repeat to the least fixpoint — the
    -- summaries a pass reads equal the ones it writes. Every effect only grows from pass to pass (union, from
    -- nothing). Past JOIN_ROUNDS a last pass hedges such a join instead: never an answer that is not a fixpoint.
    -- A later pass RECOMPUTES only a component that read a summary which is not the one it read last time (CART-1544):
    -- reads go through a view that records them, and a recomputed summary equal to its previous one keeps that
    -- object, so an unchanged component stays unchanged for everything that reads it. The fixpoint is the pass
    -- that recomputes nothing into something new
    local sums, stale, changed, computed
    local deps = {} -- component -> { [id] = the summary it read, the previous pass's for a join; false: none }
    local function pass(prev)
        local real, reads = {}, nil
        sums = setmetatable({}, { __newindex = real, __index = function (_, k)
            local v = real[k]
            if reads then reads[k] = v or (prev and prev[k]) or false end
            return v
        end })
        stale, changed, computed = false, 0, 0
        for ci = 1, con.n do
            local members = con.members[ci]
            local was = prev and prev[members[1]]
            local dep = was and deps[ci]
            if dep then
                for x, v in pairs(dep) do
                    if (real[x] or prev[x] or false) ~= v then dep = nil; break end
                end
                if dep then -- (every summary it read is the one it read last time: so is its own)
                    for _, fid in ipairs(members) do real[fid] = was end
                    goto reused
                end
            end
            reads = {}
            deps[ci] = reads
            computed = computed + 1
            local sum = { w = {}, nk = 0 }
            -- DIRECT effects of every member
            for _, fid in ipairs(members) do
                local fnode = store.node(fid)
                -- (a DECLARATION's own effects are its implementation's, which the tree does not hold, CART-1615)
                if fnode and fnode.decl then s_hedge(sum, ('declaration only: %s'):format(fnode.name or fid)) end
                for _, u in ipairs(store.topo():var_uses_detail(fid)) do
                    if u.rw and u.rw >= 2 then
                        if u.gp then
                            -- gp is var-level: one dischargeable key
                            s_add(sum, u.to .. '\31', u.gw or 1, u.gp)
                        elseif u.flds then
                            for f, packed in pairs(u.flds) do
                                if packed % 4 >= 2 then
                                    local g = (packed - packed % 4) / 4
                                    s_add(sum, u.to .. '\31' .. f, g == 0 and 1 or g)
                                end
                            end
                        else
                            s_add(sum, u.to .. '\31', u.gw or 1)
                        end
                    end
                end
                if fnode and fnode.pw then
                    sum.pwx = sum.pwx or {}
                    for _, pi in ipairs(fnode.pw) do sum.pwx[pi] = true end
                end
                -- (stores through a captured or aliased name, CART-1693: an alias of a module var writes that var; a
                -- captured value is a pseudo-var named by its OWNER, settled when the owner's own summary is made)
                for _, x in ipairs(fnode and fnode.sw or {}) do
                    local kind, a, b, d = x:match('^(%a+)\31([^\31]*)\31([^\31]*)\31?(.*)$')
                    local vid = kind == 'var' and file_var(store, fnode.file, a)
                    if vid then s_add(sum, vid .. '\31' .. b, 1)
                    elseif kind == 'var' then s_add(sum, ('\1cap:%s:chunk:%s:0\31'):format(fnode.file, a), 1)
                    elseif kind == 'cap' then s_add(sum, ('\1cap:%s:%s:%s:%s\31'):format(fnode.file, a, b, d), 1) end
                end
            end
            -- CALL inheritance (external callees are already summarized:
            -- Tarjan emission order is callees-first)
            local intra = {} -- (calls between members: their pending pairs are substituted once the summary is whole)
            local function member(id) return con.comp[id] == ci end
            -- callee `to`'s summary, taken at call `c` of `caller`: its writes (a gp write discharged per site), the params
            -- it mutates mapped to what WE passed, its pending pairs substituted, and its TIERS — over, the hedge, the
            -- name-matched method tier, nondet, the join premise — travel with it
            local function take(c, caller, to, cs)
                cs = cs or sums[to]
                do local tn0 = store.node(to); tiers(sum, cs, c, tn0 and tn0.file) end
                for key, tier in pairs(cs.w) do
                    local gp = cs.gpk and cs.gpk[key]
                    if gp then
                        local tn = store.node(to)
                        local v = M.verdict(
                            { rw = 2, gw = tier, gp = gp }, c,
                            tn and tn.file)
                        if v ~= 'skips' then
                            -- (an undecided predicate makes a write CONDITIONAL: never stronger than it was — a set-once
                            -- key under a guarded call stays set-once)
                            s_add(sum, key, math.max(VERDICT_TIER[v] or tier, tier))
                        end
                    else
                        s_add(sum, key, tier)
                    end
                end
                -- the callee mutates its params: what did WE pass?
                local tn = store.node(to)
                if cs.pwx then
                    for pi in pairs(cs.pwx) do
                        local kind, x = arg_target(store, c, pi, caller)
                        if kind == 'var' then
                            s_add(sum, x, 1)
                            -- (THIS caller hands module state to a mutated parameter: an indirect WRITER of it)
                            local vid = x:match('^(.-)\31')
                            if vid and caller then
                                local w = INDIRECT[vid]; if not w then w = {}; INDIRECT[vid] = w end
                                w[caller.id] = to
                            end
                        elseif kind == 'param' then
                            sum.pwx = sum.pwx or {}
                            sum.pwx[x] = true
                        elseif kind == 'opaque' then
                            s_hedge(sum, ('param-mutation via opaque arg -> %s @%s:%d')
                                :format(tn and tn.name or to, callrec.file(c) or '?', (callrec.line(c) or -1) + 1))
                        end
                    end
                end
                -- the callee calls ITS parameter j: what did WE pass there? (an outer owner's pair travels on)
                for _, p in cpo_sorted(cs.cpo) do
                    if p.owner == to then subst(store, sums, sum, c, caller, p.j, tn and tn.name or to, member)
                    else cp_add(sum, p.owner, p.j) end
                end
            end
            -- an AMBIGUOUS call's effect, when the resolver kept every candidate: the JOIN of theirs (a may-analysis — a
            -- write any candidate makes is one the call may make). It rests on a PREMISE, that the target is one of them
            -- (a receiver the tree does not define — a vim handle's :close() — breaks it): the summary carries `jp`, which
            -- purity renders `~` and calls_commute will not decide on. A candidate not summarized yet (no call edge
            -- orders it first) keeps the hedge; a candidate in this component adds nothing it does not already share
            local function join(c, caller, r)
                if not (M.JOIN[r.rule] and r.cands and r.n and #r.cands == r.n) then return false end
                -- (BY FLOW, when asked: the function(s) that reach the receiver — possibly one the name join never
                -- listed, at.lua's C.sl is bytecol's returned reader — instead of every same-named candidate)
                local fv = FLOW and FLOW.verdict(c)
                if fv and fv.partial then fv = nil end -- (a set the cap cut short is no claim: the name join decides)
                local cands = (fv and fv.targets) or M.structural_cands(store, c, caller, r.cands)
                if #cands == 0 then return false end -- (no candidate's owner declares what is called on the receiver)
                local whole = true
                for _, id in ipairs(cands) do
                    if member(id) then intra[#intra + 1] = { c = c, caller = caller, to = id } -- (its effects are this component's own; its pending pairs are substituted with the rest)
                    elseif sums[id] then take(c, caller, id)
                    elseif prev then -- (not summarized yet in this pass: the previous pass's, or nothing in the first)
                        stale = true
                        if prev[id] then take(c, caller, id, prev[id]) end
                    else whole = false end
                end
                if whole then sum.jp = true end
                M.join_stats[whole and 'whole' or 'cut'] = M.join_stats[whole and 'whole' or 'cut'] + 1
                return whole
            end
            for _, fid in ipairs(members) do
                local caller = store.node(fid)
                local file = caller and caller.file
                for _, c in ipairs(store.topo():sites(fid)) do
                    -- (the site's param predicate, in THIS member's params: one member only — a shared summary's
                    -- callers pass another member's arguments)
                    SITE_GP = #members == 1 and c.gp or nil
                    local to = callrec.to(c)
                    -- (a call to a DECLARATION — a `---@meta` stub — is a call to what it declares: its empty body is
                    -- not that function's effects, so the signature registry or the unresolved hedge answers — under
                    -- the DECLARED name, which resolution already canonicalized (`api.x` -> `vim.api.x`), CART-1615)
                    local declname
                    if to then local tn = store.node(to); if tn and tn.decl then declname, to = tn.name, nil end end
                    -- (an INFERRED edge — the name join's guess, not a binding — is a premise like a joined candidate: what
                    -- the callee does is taken, hedged `~`, never confirmed. CART-1715: repo, 261 of 17,836 purity verdicts)
                    if to and c.inferred then sum.jp = true end
                    -- (a bare LOCAL derived from a parameter — `pred = value … pred(v)`, vim.tbl_contains — may hold what
                    -- the caller passed there: the call is ALSO a call of that parameter, whatever else it resolved to —
                    -- the local's other writer, a closure, is its `to`. CART-1787: shared.lua's summary said calls {})
                    do
                        local cn = caller and caller.derived and (callrec.full(c) or callrec.callee(c))
                        local dj = cn and not cn:find('[.:]') and caller.derived[cn]
                        if dj then cp_add(sum, caller.id, dj) end
                    end
                    if to and con.comp[to] == ci then
                        -- intra-SCC: members share this summary already
                        intra[#intra + 1] = { c = c, caller = caller, to = to }
                    elseif to and sums[to] then
                        take(c, caller, to)
                    elseif to and c.gp and prev then
                        -- (a guarded edge cut from the cycle, its callee not summarized yet in this pass: the previous
                        -- pass's, or nothing in the first — the least fixpoint, as for a joined candidate)
                        stale = true
                        if prev[to] then take(c, caller, to, prev[to]) end
                    elseif to then
                        s_hedge(sum, ('callee outside the fn graph: %s'):format(to))
                    else
                        local lang = file and (file:match('%.lua$') and 'lua'
                            or file:match('%.php$') and 'php')
                        local bname = declname or callrec.full(c) or callrec.callee(c)
                        -- (a bare name the file binds ONCE to a module member — `local byte = string.byte`, the
                        -- extractor's field alias (CART-0237) — is that member: its signature answers, not the
                        -- unresolved hedge. 231 summaries on the repo hedged on bytecol's `byte`)
                        if lang == 'lua' and bname and not bname:find('[.:]') then
                            local fa = store.data.fieldalias and store.data.fieldalias[file]
                            local b = fa and fa[bname]
                            -- (and never assigned again: the alias var must be CONST in the atlas — a later
                            -- `byte = function (t) t.x = 1 end` is no `local`, the extractor's rebind counter misses it)
                            if b and b.n == 1 and b.recv and b.member then
                                local stable = false
                                for _, v in ipairs(store.by_file[file] or {}) do
                                    if v.kind == 'var' and v.name == bname then
                                        stable = require('cartograph.atlas').classify(store, v.id, { indirect = false }).label == 'const'
                                        break
                                    end
                                end
                                if stable then bname = b.recv .. '.' .. b.member end
                            end
                        end
                        -- (a receiver the resolver TYPED — by member evidence or by its one definition's declared
                        -- return, CART-1570 / CART-1621 — is its type's: `fd:close()` on a file is file.close)
                        local cext = c.ext
                        if not declname and type(cext) == 'table' and cext.type
                            and (cext.why == 'typed-receiver' or cext.why == 'typed-binding') and callrec.callee(c) then
                            bname = cext.type .. '.' .. callrec.callee(c)
                        end
                        -- (a receiver only a TYPE reaches by flow — a string — is that type's: the join is skipped,
                        -- under the flow premise ~)
                        local fvt = not declname and FLOW and c.refused and FLOW.verdict(c)
                        if fvt and fvt.partial then fvt = nil end
                        if fvt and fvt.type and callrec.callee(c) then
                            bname = fvt.type .. '.' .. callrec.callee(c)
                            sum.jp = true
                        end
                        local sig, grade
                        if lang and bname then
                            -- (explicit call: and/or would truncate the
                            -- second return — the grade)
                            sig, grade = M.sig_of(lang, bname, callrec.method(c))
                        end
                        local asserted
                        if not sig and bname then
                            local ue = require('cartograph.config').effects
                            sig = ue and ue[bname] or nil
                            asserted = sig ~= nil
                        end
                        if sig then
                            -- apply the contract, at its honesty grade
                            if asserted then
                                s_hedge(sum, ('asserted contract: %s'):format(bname))
                            elseif grade == 'method~' then
                                sum.mh = true -- name-matched method tier (~)
                            end
                            if sig.io then s_add(sum, IOKEY, 1) end
                            if sig.nondet then sum.nd = true end
                            -- (a DERIVED signature's reach outside its file: each by name, as any call — the world
                            -- or a hedge; its writes and calls through the arguments are already w / calls, CART-1786)
                            for _, nm in ipairs(sig.ext or {}) do
                                local s2 = not nm:match('^%(') and M.sig_of(lang, nm) or nil
                                if s2 and s2.io then s_add(sum, IOKEY, 1) end
                                if s2 and s2.nondet then sum.nd = true end
                                if not s2 and not nm:match('^%(') then s_hedge(sum, ('unresolved: %s (reached by %s)'):format(nm, bname)) end
                            end
                            for _, ai in ipairs(sig.w or {}) do
                                local kind, x = arg_target(store, c, ai, caller)
                                if kind == 'var' then
                                    s_add(sum, x, 1)
                                elseif kind == 'param' then
                                    sum.pwx = sum.pwx or {}
                                    sum.pwx[x] = true
                                elseif kind == 'opaque' then
                                    s_hedge(sum, ('%s on opaque arg @%s:%d')
                                        :format(bname, callrec.file(c) or '?', (callrec.line(c) or -1) + 1))
                                end
                            end
                            -- HIGHER-ORDER: the passed fn's summary is this
                            -- call's effect. a.to = the callback upgrade's
                            -- resolved target (resolution already did the work)
                            for _, ai in ipairs(sig.calls or {}) do
                                local a = argv.at(c, ai)
                                local target = a and a.to
                                if not target and a
                                    and (a.k == 'local' or a.k == 'callable' or a.k == 'field')
                                    and a.name then
                                    for _, fn2 in ipairs(store.by_file[callrec.file(c)] or {}) do
                                        if (fn2.kind == 'function' or fn2.kind == 'method')
                                            and fn2.name == a.name then
                                            target = fn2.id
                                            break
                                        end
                                    end
                                end
                                local ts2 = target and sums[target]
                                if ts2 then
                                    tiers(sum, ts2)
                                    for key, tier in pairs(ts2.w) do
                                        s_add(sum, key, tier)
                                    end
                                    if ts2.pwx then
                                        s_hedge(sum, ('callback %s mutates its params @%s:%d')
                                            :format(a.name or '?', callrec.file(c) or '?', (callrec.line(c) or -1) + 1))
                                    end
                                    -- (a callback calling a parameter of an enclosing function: still pending here)
                                    for _, p in pairs(ts2.cpo or {}) do cp_add(sum, p.owner, p.j) end
                                elseif a and (a.k == 'lit' or a.k == 'ctor') then
                                    -- (a literal or a table constructor at a callback position is no function: nothing
                                    -- is called — `s:gsub('%s', ' ')`, `s:gsub('%w', map)` with a constructor)
                                elseif a and builtin_callback(store, c, caller, a, lang, sum) then
                                    -- (a BUILTIN passed by name — `pcall(require, m)`, `pcall(vim.fn.x, …)`: its
                                    -- signature, CART-1563)
                                elseif a then
                                    s_hedge(sum, ('%s: callback effects unknown @%s:%d')
                                        :format(bname, callrec.file(c) or '?', (callrec.line(c) or -1) + 1))
                                end
                            end
                            -- sig.pure / sig.reads / sig.returns_arg: no hedge,
                            -- no effect (reads/aliasing land with their consumers)
                        elseif c.refused and c.refused.rule == 'higher-order' and c.refused.owner and c.refused.param then
                            cp_add(sum, c.refused.owner, c.refused.param) -- (a call through a parameter: pending, CART-1495)
                        elseif c.refused and join(c, caller, c.refused) then
                            -- (every candidate taken: the call's effect is their join, under the premise `jp`)
                        elseif c.refused then
                            s_hedge(sum, ('refused (%s): %s @%s:%d'):format(
                                c.refused.rule or '?', bname or '?',
                                callrec.file(c) or '?', (callrec.line(c) or -1) + 1))
                        elseif not c.dynamic and bname then
                            s_hedge(sum, ('unresolved: %s @%s:%d'):format(
                                bname, callrec.file(c) or '?', (callrec.line(c) or -1) + 1))
                        else
                            s_hedge(sum, ('dynamic call @%s:%d'):format(
                                callrec.file(c) or '?', (callrec.line(c) or -1) + 1))
                        end
                    end
                end
            end
            SITE_GP = nil
            -- a member calling a member: substitute its pending pairs, until no new pair appears
            local done = {}
            for _ = 1, 50 do
                local todo = {}
                for _, x in ipairs(intra) do
                    for key, p in cpo_sorted(sum.cpo) do
                        if p.owner == x.to and not done[x] then done[x] = {} end
                        if p.owner == x.to and not done[x][key] then done[x][key] = true; todo[#todo + 1] = { x = x, p = p } end
                    end
                end
                if #todo == 0 then break end
                for _, t in ipairs(todo) do
                    local tn = store.node(t.x.to)
                    subst(store, sums, sum, t.x.c, t.x.caller, t.p.j, tn and tn.name or t.x.to, member)
                end
            end
            reads = nil
            -- an OVERFLOWED summary is "many writes" and keeps NO keys: which CAP of them survived would depend on the
            -- order they arrived in (`pairs` over a callee's set), and a summary that differed run to run made the
            -- join's fixpoint nondeterministic — 109 of cartograph's, CART-1545. purity reads `over` as writes,
            -- calls_commute as unknown
            settle_captured(store, sum, members)
            if sum.over then sum.w, sum.nk, sum.gpk = {}, 0, nil end
            if was and signature(sum) == signature(was) then sum = was else changed = changed + 1 end
            for _, fid in ipairs(members) do real[fid] = sum end
            ::reused::
        end
        return real
    end
    local prev = {}
    M.join_stats = { rounds = 0, computed = 0 }
    for round = 1, JOIN_ROUNDS + 1 do
        local js = M.join_stats
        M.join_stats = { rounds = round, whole = 0, cut = 0, computed = js.computed, changed = js.changed or {} }
        prev = pass(round <= JOIN_ROUNDS and prev or nil)
        M.join_stats.computed = M.join_stats.computed + computed
        M.join_stats.changed[round] = changed -- (components recomputed into something new, per pass: a tail or a cycle)
        if not stale or (round > 1 and changed == 0) then break end
    end
    sums = prev
    store._fx, store._fxgen = sums, store.generation
    return sums
end

--- ONE call's effect slice, for statement-level attribution (the reorder
--- report): the callee's summary with the caller's per-site gp discharge,
--- or the signature registry for unresolved callees. Returns
--- { w = {key->tier}, hedges = {...}|nil } (w includes the IOKEY row).
function M.call_effects(store, c, caller_file)
    local out = { w = {} }
    local function hedge(why)
        out.hedges = out.hedges or {}
        out.hedges[#out.hedges + 1] = why
    end
    local to = c.to
    if to then
        local cs = M.summaries(store)[to]
        if not cs then
            hedge('callee outside the fn graph')
            return out
        end
        if cs.over then hedge('write-set overflow in callee') end
        for _, why in ipairs(cs.h or {}) do hedge(why) end
        -- (the summary's PREMISES are hedges of this slice too, CART-1558)
        if cs.mh then hedge('a method matched to a builtin by name') end
        if cs.jp then hedge('an ambiguous call joined over its candidates') end
        local tn = store.node(to)
        for key, tier in pairs(cs.w) do
            local gp = cs.gpk and cs.gpk[key]
            if gp then
                local v = M.verdict({ rw = 2, gw = tier, gp = gp }, c,
                    tn and tn.file)
                if v ~= 'skips' then
                    out.w[key] = math.max(VERDICT_TIER[v] or tier, tier)
                end
            else
                out.w[key] = tier
            end
        end
        if cs.pwx then hedge('callee mutates its params (aliasing unmodeled)') end
        return out
    end
    local lang = caller_file and (caller_file:match('%.lua$') and 'lua'
        or caller_file:match('%.php$') and 'php')
    local bname = c.full or callrec.callee(c)
    local sig
    if lang and bname then sig = M.sig_of(lang, bname, c.method) end
    if sig then
        if sig.io then out.w[IOKEY] = 1 end
        if sig.w then hedge(('%s writes its args (targets unattributed here)')
            :format(bname)) end
        if sig.calls then hedge(('%s invokes a callback'):format(bname)) end
        -- pure: no effect, no hedge
    elseif c.refused then
        hedge(('refused (%s): %s'):format(c.refused.rule or '?', bname or '?'))
    else
        hedge(('unresolved: %s'):format(bname or 'dynamic call'))
    end
    return out
end

--- Purity label: 'pure' | 'io' (world-only effects) | 'writes' (module
--- state), each with a '~' variant (hedges, overflow, or the ~ method
--- tier). io < writes: a fn that writes state AND world reads 'writes'.
function M.purity(store, fid)
    local sum = M.summaries(store)[fid]
    if not sum then return nil end
    local wmod = sum.over or sum.pwx ~= nil
    if not wmod and sum.nk > 0 then
        for key in pairs(sum.w) do
            if key ~= IOKEY then wmod = true break end
        end
    end
    local world = sum.w[IOKEY] ~= nil
    local hedged = sum.h ~= nil or sum.gh ~= nil or sum.over or sum.mh or sum.jp
        or (sum.cpo ~= nil and next(sum.cpo) ~= nil) -- (calls a function it is handed: as pure as that, CART-1495)
    local base = wmod and 'writes' or world and 'io' or 'pure'
    return hedged and (base .. '~') or base
end

--- the PREMISE RECORD of a function's purity claim (premise.of_summary, CART-1902): its hedges and tier flags, with
--- `complete` false where the cap cut a list — what would have to be discharged for a hedged answer to be whole
function M.premises(store, id)
    return require('cartograph.premise').of_summary(M.summaries(store)[id], 'purity')
end
M._tiers = tiers -- (for the spec: the one place a guarded hedge is discharged, CART-1902)
M._s_hedge = s_hedge -- (likewise: where a guarded hedge is kept once and counted past the cap)
M._signature = signature -- (likewise: the join keeps the OLD summary when signatures match, so the totals are in it)

--- The graph's purity census: counts per label.
function M.purity_census(store)
    local counts = { pure = 0, ['pure~'] = 0, io = 0, ['io~'] = 0,
        writes = 0, ['writes~'] = 0 }
    for _, n in ipairs(store.data.nodes) do
        if n.kind == 'function' or n.kind == 'method' then
            local l = M.purity(store, n.id)
            if l then counts[l] = counts[l] + 1 end
        end
    end
    return counts
end

--- Do two RESOLVED calls commute? Write-write conflicts only (reads are
--- not summarized — say so, never overclaim): 'commute' | 'conflict' |
--- 'unknown'. Set-once writes to the SAME key commute (both are the
--- absence-guarded init — order irrelevant).
function M.calls_commute(store, c1, c2)
    if not (c1 and c1.to and c2 and c2.to) then
        return 'unknown', 'unresolved call'
    end
    local sums = M.summaries(store)
    local s1, s2 = sums[c1.to], sums[c2.to]
    if not (s1 and s2) then return 'unknown', 'no summary' end
    if s1.over or s2.over or s1.h or s2.h then
        return 'unknown', (s1.h and s1.h[1]) or (s2.h and s2.h[1])
            or 'write-set overflow'
    end
    local conflicts = {}
    for key, t1 in pairs(s1.w) do
        local t2 = s2.w[key]
        if t2 and not (t1 == 3 and t2 == 3) then
            conflicts[#conflicts + 1] = key == IOKEY and '(world order)'
                or key:gsub('\31', '.'):gsub('%.$', '')
        end
    end
    if s1.pwx or s2.pwx then
        return 'unknown', 'param mutation: argument aliasing not modeled'
    end
    if #conflicts > 0 then
        table.sort(conflicts)
        return 'conflict', table.concat(conflicts, ', ')
    end
    -- (a conflict found under a premise is one; a clean answer resting on one is not decided — the join's, or the
    -- method~ tier's: a builtin matched by NAME, `s:gsub`, is a user table's own method when the receiver is one)
    if s1.jp or s2.jp then
        return 'unknown', 'an ambiguous call joined over its candidates: the target is assumed to be one of them'
    end
    if s1.mh or s2.mh then
        return 'unknown', 'a method matched to a builtin by name: the receiver is assumed to be the builtin\'s'
    end
    return 'commute', 'write-write clean (reads not modeled)'
end

return M
