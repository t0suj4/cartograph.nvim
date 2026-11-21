-- ★ FORTH WORDLISTS AND THE SEARCH ORDER (CART-2181 P1; design: kb forth-search-order-design, approved 2026-11-21).
-- The token provider's load-order walk, made to thread Forth's (order, current) state: every def lands in the
-- compilation wordlist current at its definition, and a mention binds to the def its SEARCH ORDER finds at that point
-- (top first, the newest def of a wordlist wins, a `:` def is findable only after its `;`). When nothing is found the
-- verdict says why: `not-visible` (Forth is not searched and the order misses it: the wordlists that held it before
-- the use, or none — then the forth-resident default), `order-unknown` (an effect the model cannot follow came before
-- it). With Forth searched a missed corpus word is left to the old rules (it may be the host's own), so no verdict
-- says `undefined`. Mentions no root reaches, and roots that disagree, stay with the old rules too.
--
-- WHAT CHANGES THE ORDER (§2.3-§2.4 of the design):
--   · the standard SEARCH words and gforth's >order / >wordlist / seal are a SPEC table, by NAME (a language fact, like
--     the definer table: gforth implements `also` in its own source, over internals this model does not follow);
--   · a vocabulary's own execution replaces the top of the order;
--   · every other corpus colon def's effect is DERIVED: its body tokens are resolved under the model when it is
--     compiled, recorded as a small program, and run on an abstract machine when the word executes. The machine holds
--     wordlist ids, small integers, xts and variable addresses; variables, constants and values remember what was
--     stored in them (searchordertest.fs keeps a wordlist in a VARIABLE; cross.fs in a Constant and a Value);
--   · an external word (defined nowhere in the corpus) is ORDER-NEUTRAL (user decision D2), and the mention carries
--     the marker `assume = 'order-neutral'` (for CART-2234's assumption nodes; nothing is built on it here).
--   · UNKNOWN: execute of an unknown xt, evaluate, perform, a deferred word with no known `is`, a derived body whose
--     order effect sits under control flow. The order (and current) are then unknown until something sets them
--     completely (`only`, a known `set-order`, a derived word that does); mentions there never claim not-visible.
-- [IF] (§2.7): both arms are walked from the same entry state; after [THEN] a state the arms disagree on is unknown.
-- Definers stay SYNTACTIC (the definer table): the walk does not run a definer's own body.
local M = {}
local unpack = table.unpack or unpack

local FORTH = 'FORTH'
local QWL = '?' -- the wordlist of a def made while `current` was unknown
local UNK = setmetatable({}, { __tostring = function () return '?' end })
M.UNK = UNK

-- SPEC: the standard SEARCH wordset + gforth's three (design §2.3). Keys are lowercase (Forth is case-insensitive).
local ORDER_WORDS = {
    also = true, previous = true, definitions = true, only = true, forth = true, ['set-order'] = true,
    ['get-order'] = true, ['set-current'] = true, ['get-current'] = true, wordlist = true, ['forth-wordlist'] = true,
    ['search-wordlist'] = true, ['>order'] = true, ['>wordlist'] = true, seal = true,
}
M.ORDER_WORDS = ORDER_WORDS
-- the words whose execution may change the order or current (the rest of ORDER_WORDS only read or mint)
local ORDER_EFFECT = { also = true, previous = true, definitions = true, only = true, forth = true,
    ['set-order'] = true, ['set-current'] = true, ['>order'] = true, seal = true }
-- SPEC: core stack and memory words the abstract machine follows (Forth-2012 core, by name)
local STACK_WORDS = {
    dup = true, drop = true, swap = true, over = true, rot = true, ['-rot'] = true, nip = true, tuck = true,
    ['2dup'] = true, ['2drop'] = true, ['1+'] = true, ['1-'] = true, ['+'] = true, ['-'] = true,
    ['>r'] = true, ['r>'] = true, ['r@'] = true, ['!'] = true, ['@'] = true,
}
-- words that make the derived effect UNKNOWN when they run (the string or the xt is outside the model; design §2.4).
-- `included` of a computed name is NOT here: an external word is order-neutral (D2), and marked so.
local OPAQUE = { evaluate = true, perform = true }
-- words that open an ANONYMOUS body, compiled up to its `;` (`:noname … ;`): nothing in it runs now
local ANON = { [':noname'] = true }
-- SPEC: a LOCALS declaration inside a body (Forth-2012 `{: … :}`, gforth `{ … }`): its words are local NAMES, nothing
-- in it runs (gforth's `{` is an immediate word that switches current to `locals` until its `}`, which the walk
-- would never reach); a later use of a local name in the body makes no claim
local LOCALS = { ['{:'] = ':}', ['{'] = '}' }
-- run-time control flow inside a body: an order effect under it is UNKNOWN (§2.4: arms of different effect)
local CONTROL = {
    ['if'] = true, ['else'] = true, ['then'] = true, endif = true, begin = true, ['while'] = true, ['repeat'] = true,
    ['until'] = true, again = true, ['do'] = true, ['?do'] = true, loop = true, ['+loop'] = true, leave = true,
    ['case'] = true, of = true, endof = true, endcase = true, exit = true, ['does>'] = true, recurse = true,
    ['?exit'] = true, ahead = true,
}
local CONDS = { ['[if]'] = 'if', ['[ifdef]'] = 'def', ['[ifundef]'] = 'def', ['[else]'] = 'else',
    ['[then]'] = 'then', ['[endif]'] = 'then' }
-- definers whose word pushes its data address / its stored value when it runs
local ADDR_DEF = { variable = true, ['2variable'] = true, cvariable = true, fvariable = true, create = true,
    ['buffer:'] = true }
local VALUE_DEF = { constant = true, value = true }
local POP2_DEF = { ['2constant'] = true, ['2value'] = true }

M.FORTH = FORTH

--- the corpus mints a second wordlist (`vocabulary`, `wordlist`): THE ACTIVATION PREDICATE. Without one every def
--- lives in FORTH and the order is [FORTH] throughout, so the walk could only repeat the flat rules: the provider
--- keeps its old path and the graph is byte-identical (design §3's invariant).
function M.mints(key) return key == 'vocabulary' or key == 'wordlist' end

local function number_of(t)
    local h = t:match('^%$(%-?%x+)$')
    if h then return tonumber(h, 16) end
    local d = t:match('^#(%-?%d+)$')
    if d then return tonumber(d) end
    -- a bare digit string reads alike in every BASE only below 10
    if t:match('^%-?%d$') then return tonumber(t) end
    return nil
end

--- The walk. `c` carries the extraction's per-file state:
---   files (sorted), perfile[file] = { dialect, ops (flat code, arg), mentions, defs }, roster (key -> defs),
---   defkey[node] = the definer word that made it, roots (files to walk from).
--- -> { verdict = { file -> { [mention index] = node | 'ext' | 'host' | { why, st, holders, order } | false } },
---      nsp = { node -> wordlist display name }, immediate = { node -> true }, stats }
function M.walk(c)
    local perfile, roster, defkey = c.perfile, c.roster, c.defkey
    local verdict = {}   -- across roots: file -> { i -> verdict }; false = the roots disagree
    local nspv, immv = {}, {}
    local stats = { roots = 0, mentions = 0, unknown = 0, events = 0 }
    local vocname = {}
    for d, k in pairs(defkey) do if k == 'vocabulary' then vocname['V:' .. d.id] = d.name end end
    local keycache = {}
    local function keyof(d)
        local k = keycache[d]
        if not k then
            local pf = perfile[d.file]
            k = (pf and pf.dialect and pf.dialect.ci) and d.name:lower() or d.name
            keycache[d] = k
        end
        return k
    end

    local function wlname(id)
        if id == FORTH then return 'Forth' end
        if id == QWL then return nil end
        return vocname[id] or ('wordlist@' .. id:sub(3))
    end

    local function same_verdict(a, b)
        if a == b then return true end
        if type(a) == 'table' and type(b) == 'table' then return a.why == b.why and a.st == b.st end
        return false
    end

    for _, root_f in ipairs(c.roots) do
        stats.roots = stats.roots + 1
        -- ── per-root machine ──
        local S = {
            -- the order a root STARTS with is the system's startup order, gforth's `Forth Forth Root` with Root folded
            -- into Forth: so `disassembler also definitions` (replacing the top, no `only` first) still searches Forth.
            -- `only` gives the one-entry minimum.
            order = { FORTH, FORTH, FORTH }, ounk = false, cur = FORTH, cunk = false,
            st = {}, rs = {},
        }
        local wl = { [FORTH] = {} }  -- wordlist id -> { key -> newest def }
        local placed = {}            -- key -> { def, wl, seq, ... } (flat triples)
        local flat = {}              -- key -> the newest def placed in ANY wordlist: what runs in an unknown region
        local seqof = {}             -- def -> its placement sequence number
        local makes = {}             -- def -> the kind of def it MAKES when it runs (a derived defining word, CART-2232)
        local pending                -- a defining word just ran in interpret state: the next name is a def
        local mem, val, dfr, imm, prog = {}, {}, {}, {}, {}
        local seq = 0
        local lastdef
        local rv = {}                -- this root's verdicts: file -> { i -> v }
        local nf = {}                -- not-found verdicts to settle after the walk: flat (file, i, key, seq, order)
        local visited = {}

        local function push(v) S.st[#S.st + 1] = v end
        local function pop()
            local n = #S.st
            if n == 0 then return UNK end
            local v = S.st[n]; S.st[n] = nil; return v
        end
        local function poison() S.st = {} end
        -- ★ THE ORDER IS A KNOWN TOP OVER A POSSIBLY UNKNOWN BOTTOM: S.order holds the known entries (top last), S.ounk
        -- says entries below them are unknown. `>TARGET` (also Target definitions previous) from an unknown order
        -- still knows its top, so current is Target again; a lookup that misses the known top of an order with an
        -- unknown bottom is order-unknown.
        local probing = false -- (an identity probe runs bodies on a sentinel state: its UNKNOWNs are no events)
        local function unknown(why)
            S.order, S.ounk, S.cunk = {}, true, true
            poison()
            if probing then return end
            stats.unknown = stats.unknown + 1
            if c.on_unknown then c.on_unknown(c.site, why) end
        end
        local function set_order(o) S.order = o; S.ounk = false end
        local function top_replace(id)
            local n = #S.order
            if n == 0 then S.order = { id }; return end -- the replaced top was unknown (or the order empty)
            local o = { unpack(S.order) }; o[n] = id; S.order = o
        end

        local function place(def, key)
            local id = S.cunk and QWL or S.cur
            local w = wl[id]
            if not w then w = {}; wl[id] = w end
            w[key] = def
            flat[key] = def
            seq = seq + 1
            seqof[def] = seq
            local p = placed[key]
            if not p then p = {}; placed[key] = p end
            p[#p + 1] = def; p[#p + 1] = id; p[#p + 1] = seq
            local prev = nspv[def]
            if prev == nil then nspv[def] = id elseif prev ~= id then nspv[def] = false end
        end

        local function lookup(key)
            local o = S.order
            local q = wl[QWL] and wl[QWL][key]
            for i = #o, 1, -1 do
                local w = wl[o[i]]
                local d = w and w[key]
                if d then
                    -- a NEWER def made while current was unknown may sit in this very wordlist and shadow it
                    if q and seqof[q] > seqof[d] then return nil, 'order-unknown' end
                    return d
                end
            end
            if S.ounk then return nil, 'order-unknown' end
            return nil, 'nf'
        end

        local run -- forward
        local function run_prog(p, depth)
            if p.cls == 'neutral' or p.cls == 'ident' then
                poison()
                for d in pairs(p.writes) do mem[d] = nil; val[d] = nil; dfr[d] = nil end
                return
            end
            if p.cls == 'unknown' or depth > 24 or p.running then
                unknown(p.cls == 'unknown' and 'body: an order effect under control flow' or 'recursion'); return
            end
            p.running = true
            for _, op in ipairs(p.ops) do
                local o = op[1]
                if o == 'call' then run(op[2], op[3], depth + 1)
                elseif o == 'word' then run(nil, op[3], depth + 1)
                elseif o == 'push' then push(op[2])
                elseif o == 'xt' then push(op[2] and { k = 'xt', def = op[2] } or UNK)
                elseif o == 'cells' then poison()
                elseif o == 'store' then val[op[2]] = pop()
                elseif o == 'is' then local x = pop(); dfr[op[2]] = type(x) == 'table' and x.k == 'xt' and x.def or nil
                end
            end
            p.running = nil
        end

        -- execute one word: `d` the def it resolved to (nil: external or a spec word), `key` its name
        run = function (d, key, depth)
            depth = depth or 0
            if STACK_WORDS[key] then
                local st = S.st
                if key == 'dup' then local a = pop(); push(a); push(a)
                elseif key == 'drop' then pop()
                elseif key == 'swap' then local b, a = pop(), pop(); push(b); push(a)
                elseif key == 'over' then local b, a = pop(), pop(); push(a); push(b); push(a)
                elseif key == 'rot' then local x3, x2, x1 = pop(), pop(), pop(); push(x2); push(x3); push(x1)
                elseif key == '-rot' then local x3, x2, x1 = pop(), pop(), pop(); push(x3); push(x1); push(x2)
                elseif key == 'nip' then local b = pop(); pop(); push(b)
                elseif key == 'tuck' then local b, a = pop(), pop(); push(b); push(a); push(b)
                elseif key == '2dup' then local b, a = pop(), pop(); push(a); push(b); push(a); push(b)
                elseif key == '2drop' then pop(); pop()
                elseif key == '1+' or key == '1-' then
                    local a = pop()
                    push(type(a) == 'table' and a.k == 'int' and { k = 'int', v = a.v + (key == '1+' and 1 or -1) } or UNK)
                elseif key == '+' or key == '-' then
                    local b, a = pop(), pop()
                    local ok = type(a) == 'table' and a.k == 'int' and type(b) == 'table' and b.k == 'int'
                    push(ok and { k = 'int', v = key == '+' and a.v + b.v or a.v - b.v } or UNK)
                elseif key == '>r' then S.rs[#S.rs + 1] = pop()
                elseif key == 'r>' then local n = #S.rs; push(n > 0 and S.rs[n] or UNK); S.rs[n] = nil
                elseif key == 'r@' then local n = #S.rs; push(n > 0 and S.rs[n] or UNK)
                elseif key == '!' then
                    local a, v = pop(), pop()
                    if type(a) == 'table' and a.k == 'addr' then mem[a.def] = v end
                elseif key == '@' then
                    local a = pop()
                    push(type(a) == 'table' and a.k == 'addr' and mem[a.def] or UNK)
                end
                _ = st
                return
            end
            if ORDER_WORDS[key] then
                if key == 'also' then
                    local n = #S.order
                    if n == 0 then S.ounk = true else local o = { unpack(S.order) }; o[n + 1] = o[n]; S.order = o end
                elseif key == 'previous' then
                    local n = #S.order
                    if n == 0 then S.ounk = true else local o = { unpack(S.order) }; o[n] = nil; S.order = o end
                elseif key == 'definitions' then
                    if #S.order == 0 then S.cunk = true else S.cur = S.order[#S.order]; S.cunk = false end
                elseif key == 'only' then set_order({ FORTH })
                elseif key == 'forth' then top_replace(FORTH)
                elseif key == 'seal' then
                    if #S.order > 0 then set_order({ S.order[#S.order] }) else S.ounk = true end
                elseif key == 'set-order' then
                    local n = pop()
                    if type(n) == 'table' and n.k == 'int' and n.v == -1 then set_order({ FORTH })
                    elseif type(n) == 'table' and n.k == 'int' and n.v >= 0 and n.v < 64 then
                        local o, ok = {}, true
                        for i = 1, n.v do
                            local w = pop()
                            if type(w) == 'table' and w.k == 'wl' then o[n.v - i + 1] = w.id else ok = false end
                        end
                        -- wid1 (searched first) pops first and lands LAST: the top
                        if ok then set_order(o) else S.order, S.ounk = {}, true; poison() end
                    else
                        S.order, S.ounk = {}, true; poison()
                    end
                elseif key == 'get-order' then
                    if S.ounk then poison() else
                        for i = 1, #S.order do push({ k = 'wl', id = S.order[i] }) end
                        push({ k = 'int', v = #S.order })
                    end
                elseif key == 'set-current' then
                    local w = pop()
                    if type(w) == 'table' and w.k == 'wl' then S.cur = w.id; S.cunk = false else S.cunk = true end
                elseif key == 'get-current' then
                    push(S.cunk and UNK or { k = 'wl', id = S.cur })
                elseif key == 'wordlist' then
                    push({ k = 'wl', id = 'W:' .. (c.site or '?') })
                elseif key == 'forth-wordlist' then push({ k = 'wl', id = FORTH })
                elseif key == 'search-wordlist' then pop(); pop(); pop(); poison()
                elseif key == '>order' then
                    local w = pop()
                    if type(w) == 'table' and w.k == 'wl' then
                        local o = { unpack(S.order) }; o[#o + 1] = w.id; S.order = o
                    else S.order, S.ounk = {}, true end
                elseif key == '>wordlist' then
                    local x = pop()
                    if type(x) == 'table' and x.k == 'xt' and defkey[x.def] == 'vocabulary' then
                        push({ k = 'wl', id = 'V:' .. x.def.id })
                    else push(UNK) end
                end
                return
            end
            if key == 'execute' then
                local x = pop()
                if type(x) == 'table' and x.k == 'xt' then
                    return run(x.def, keyof(x.def), depth + 1)
                end
                return unknown('execute of an unknown xt')
            end
            if OPAQUE[key] then return unknown(key) end
            if not d then poison(); return end -- external: order-neutral (D2)
            local dk = defkey[d]
            if dk == 'vocabulary' then return top_replace('V:' .. d.id) end
            if ADDR_DEF[dk] then return push({ k = 'addr', def = d }) end
            if VALUE_DEF[dk] then return push(val[d] or UNK) end
            if dk == 'defer' then
                -- ★ A DEFERRED WORD MAY BE ITS OWN TARGET (CART-2181): openfirmware's `defer here  forth ' here
                -- assembler is here` binds `' here` to the new defer when the walk cannot place it apart from Forth's
                -- `here`. The hop is a TAIL call, so nothing overflows: without the depth cap the walk spins forever
                local t = dfr[d]
                if t and depth <= 24 then return run(t, keyof(t), depth + 1) end
                return unknown(t and 'recursion' or ('deferred ' .. key))
            end
            local p = prog[d]
            if p then return run_prog(p, depth) end
            poison()
        end

        -- a finished body: classify it for the machine (neutral bodies only poison the stack when they run)
        -- A body runs EXACTLY when it is straight-line and every op is modelled (it may return a wordlist: `: wl
        -- env-current @ ;`); a body with an order effect under control flow is UNKNOWN; anything else is neutral
        -- (it only poisons the stack when it runs, whatever control flow it has).
        -- ★ AN ORDER EFFECT UNDER CONTROL FLOW IS UNKNOWN ONLY IF IT IS NOT THE IDENTITY (design §2.4). cross.fs's
        -- Make-Ghost saves and restores current (`get-current >r current-ghosts set-current … r> set-current`) and Ghost
        -- calls it under an IF: read as UNKNOWN, cross.fs lost current from line 3324 on. The probe runs each
        -- STRAIGHT-LINE segment of the body (split at its control-flow points) from one sentinel order and current, with
        -- memory writes kept in proxies; when every segment ends where it began, no path through the body changes the
        -- order or current, whichever arms run. `IF also ELSE previous THEN` stays UNKNOWN: each arm alone is no
        -- identity. A balanced pair that SPANS a control-flow point is not seen, and stays UNKNOWN.
        local PROBE_ORDER, PROBE_CUR = { 'P:1', 'P:2' }, 'P:cur'
        local function probe_identity(ops)
            local saved = { S.order, S.ounk, S.cur, S.cunk, S.st, S.rs }
            local smem, sval, sdfr = mem, val, dfr
            mem = setmetatable({}, { __index = smem })
            val = setmetatable({}, { __index = sval })
            dfr = setmetatable({}, { __index = sdfr })
            local function start() S.order, S.ounk, S.cur, S.cunk, S.st, S.rs = PROBE_ORDER, false, PROBE_CUR, false, {}, {} end
            local function back()
                if S.ounk or S.cunk or S.cur ~= PROBE_CUR or #S.order ~= #PROBE_ORDER then return false end
                for i = 1, #PROBE_ORDER do if S.order[i] ~= PROBE_ORDER[i] then return false end end
                return true
            end
            local was = probing
            probing = true
            start()
            local ok = true
            for _, op in ipairs(ops) do
                local o = op[1]
                if o == 'ctl' then
                    if not back() then ok = false; break end
                    start()
                elseif o == 'call' then run(op[2], op[3], 1)
                elseif o == 'word' then run(nil, op[3], 1)
                elseif o == 'push' then push(op[2])
                elseif o == 'xt' then push(op[2] and { k = 'xt', def = op[2] } or UNK)
                elseif o == 'store' then val[op[2]] = pop()
                elseif o == 'is' then local x = pop(); dfr[op[2]] = type(x) == 'table' and x.k == 'xt' and x.def or nil
                end
            end
            ok = ok and back()
            probing = was
            mem, val, dfr = smem, sval, sdfr
            S.order, S.ounk, S.cur, S.cunk, S.st, S.rs = saved[1], saved[2], saved[3], saved[4], saved[5], saved[6]
            return ok
        end

        local function finish(body)
            -- ★ A BODY'S OWN PROGRAM ENDS AT `does>`: what follows is the runtime of the words it CREATES, and does not
            -- run when the body does. cross.fs's Make-Ghost restores current before its DOES>, after which sits the
            -- children's `execute-exec`; read as one program, Make-Ghost — and Ghost, and everything calling it — was
            -- an order effect under control flow
            local ops = {}
            for _, op in ipairs(body.ops) do
                if op[1] == 'does' then break end
                ops[#ops + 1] = op
            end
            local has_ctl = false
            for _, op in ipairs(ops) do if op[1] == 'ctl' then has_ctl = true; break end end
            local eff, modelled = false, true
            local writes = {}
            for _, op in ipairs(ops) do
                local o = op[1]
                if o == 'call' or o == 'word' then
                    local d, key = op[2], op[3]
                    local dk = d and defkey[d]
                    if ORDER_EFFECT[key] or key == 'execute' or OPAQUE[key] or dk == 'vocabulary' or dk == 'defer' then
                        eff = true
                    elseif d and prog[d] and (prog[d].cls == 'effect' or prog[d].cls == 'unknown') then
                        eff = true
                    elseif not (STACK_WORDS[key] or ORDER_WORDS[key] or ADDR_DEF[dk] or VALUE_DEF[dk]
                        or (d and prog[d] and prog[d].cls == 'exact')) then
                        modelled = false
                    end
                    if ADDR_DEF[dk] then writes[d] = true end
                elseif o == 'store' or o == 'is' then writes[op[2]] = true
                end
            end
            -- 'effect': changes the order or current (runs exactly); 'exact': no order effect but every op modelled, so
            -- it runs exactly too (it may return a wordlist); 'unknown': an order effect under control flow
            local cls
            if eff then cls = not has_ctl and 'effect' or (probe_identity(ops) and 'ident' or 'unknown')
            elseif modelled and not has_ctl then cls = 'exact'
            else cls = 'neutral' end
            -- ★ A DERIVED DEFINING WORD (CART-2232): a body that runs a definer (`: const create , does> @ ;`) or
            -- calls a defining word makes a def of the name that follows each interpret-state use. Decided for the
            -- def the ORDER binds at the use, so a homonym (`c,` redefined inside a metacompiler vocabulary)
            -- defines nothing where that redefinition is not visible
            -- Only a STRAIGHT-LINE body (no control flow but `does>`): then the definer runs exactly once per use and
            -- takes exactly the next name. A loop that parses (cross.fs's `]` -> tcom -> Ghost) or a branch is not one.
            -- (the first definer it runs, or the first defining word it calls, before any `does>`)
            -- (control flow ANYWHERE in the body blocks it, the DOES> part included, as CART-2232 shipped: letting the
            -- children's control flow through makes 130 more gforth / 63 more openfirmware defs and costs openfirmware
            -- 4873 `h#` refs, a widening of its own, not part of the order walk: CART-2246)
            local ctl_any = has_ctl
            if not ctl_any then for _, op in ipairs(body.ops) do if op[1] == 'ctl' then ctl_any = true; break end end end
            local defines
            if not ctl_any then
                for _, op in ipairs(ops) do
                    if op.kind then defines = op.kind; break end
                    if op[1] == 'call' and makes[op[2]] then defines = makes[op[2]]; break end
                end
            end
            return { ops = ops, cls = cls, writes = writes, defines = defines }
        end

        local body -- the colon def being compiled: { def, key, ops, ctl, susp }
        local opener -- a non-colon opener (code / Code: / Cond:) whose name lands at its ender
        local frames = {}

        local function snapshot()
            local st = {}
            for i = 1, #S.st do st[i] = S.st[i] end
            return { order = S.order, ounk = S.ounk, cur = S.cur, cunk = S.cunk, st = st }
        end
        local function restore(s)
            S.order, S.ounk, S.cur, S.cunk = s.order, s.ounk, s.cur, s.cunk
            local st = {}
            for i = 1, #s.st do st[i] = s.st[i] end
            S.st = st
        end
        local function same_order(a, b)
            if a == b then return true end
            if #a ~= #b then return false end
            for i = 1, #a do if a[i] ~= b[i] then return false end end
            return true
        end
        local function join(s)
            if not same_order(s.order, S.order) then S.order, S.ounk = {}, true
            elseif s.ounk then S.ounk = true end
            if s.cunk or S.cunk or s.cur ~= S.cur then S.cunk = true end
            local same = #s.st == #S.st
            if same then for i = 1, #s.st do if s.st[i] ~= S.st[i] then same = false; break end end end
            if not same then poison() end
        end

        local function close_body()
            if not body then return end
            if body.def then
                prog[body.def] = finish(body)
                makes[body.def] = prog[body.def].defines
                place(body.def, body.key)
            end
            body = nil
        end
        local function close_opener()
            if opener then place(opener.def, opener.key); opener = nil end
        end

        local load
        load = function (file)
            if visited[file] then return end
            local pf = perfile[file]
            if not (pf and pf.ops) then return end
            visited[file] = true
            local ci = pf.dialect.ci
            local ops, mentions, defs = pf.ops, pf.mentions, pf.defs
            local fv = rv[file]
            if not fv then fv = {}; rv[file] = fv end
            frames = {}
            for k = 1, #ops, 2 do
                local code, arg = ops[k], ops[k + 1]
                stats.events = stats.events + 1
                local compiling = body and not body.susp
                local made = pending
                pending = nil
                if code == 1 and made then
                    -- the name a defining word just took: a def here, placed now (a CREATE-style def is findable
                    -- from its name on)
                    local m = mentions[arg]
                    local node = c.mkdef(file, arg, made)
                    place(node, ci and m.name:lower() or m.name)
                    lastdef = node
                    fv[arg] = 'def'
                    goto next_op
                end
                if code == 1 then
                    local m = mentions[arg]
                    local key = ci and m.name:lower() or m.name
                    c.site = file .. ':' .. (m.l + 1) .. ':' .. m.c
                    local cond = not m.tk and CONDS[key] -- (`postpone [ELSE]` names it, compiled: not a conditional now)
                    -- the verdict: what the search order finds here
                    if body and not body.susp and (body.lclose or (body.lnames and body.lnames[key])) then
                        -- inside a locals declaration, or a local's use: no verdict, nothing runs
                        if body.lclose then
                            if key == body.lclose or key == '--' or key == '|' then
                                if key == body.lclose then body.lclose = nil else body.lskip = key ~= '|' end
                            elseif not body.lskip then
                                body.lnames = body.lnames or {}
                                body.lnames[key] = true
                            end
                        end
                        goto next_op
                    end
                    if compiling and LOCALS[key] then body.lclose = LOCALS[key]; body.lskip = false; goto next_op end
                    local d, why = lookup(key)
                    stats.mentions = stats.mentions + 1
                    if c.trace then c.trace(file, m, key, S, d, why) end
                    if d then
                        fv[arg] = d
                    elseif why == 'order-unknown' then
                        fv[arg] = { why = 'order-unknown', st = compiling and 'c' or 'i' }
                    else
                        local v = { why = 'nf', st = compiling and 'c' or 'i' }
                        fv[arg] = v
                        nf[#nf + 1] = v; v.file = file; v.i = arg; v.key = key; v.seq = seq; v.order = S.order
                    end
                    -- what RUNS (and what a body compiles) while the order is unknown: the flat rule, the newest def
                    -- this root placed (§2.6) — so a derived word that sets the order completely (cross.fs's LOCK ->
                    -- turnkey) still ends the unknown region. The verdict above stays order-unknown.
                    -- A def made while current was unknown is what runs when the known order misses it (cross.fs's
                    -- `Vocabulary Target` after a host prelude left current unknown); the verdict is unchanged.
                    local bound = d -- what the order itself found (no fallback): only it may make a def
                    if not d and why == 'order-unknown' then d = flat[key]
                    elseif not d and wl[QWL] then d = wl[QWL][key] end
                    if m.ref then
                        -- named, not run (an alias's target, [IFDEF]'s argument)
                    elseif cond then
                        if cond == 'if' or cond == 'def' then
                            if cond == 'if' then pop() end
                            frames[#frames + 1] = { snap = snapshot() }
                            if compiling then body.ops[#body.ops + 1] = { 'ctl' } end
                        elseif cond == 'else' then
                            local f = frames[#frames]
                            if f then f.alt = snapshot(); restore(f.snap) end
                            if compiling then body.ops[#body.ops + 1] = { 'ctl' } end -- (each arm its own segment)
                        else
                            local f = table.remove(frames)
                            if f then join(f.alt or f.snap) end
                            if compiling then body.ops[#body.ops + 1] = { 'ctl' } end -- ([THEN] closes the arms)
                        end
                    elseif compiling then
                        local b = body.ops
                        if key == '[' then body.susp = true
                        elseif key == 'literal' then b[#b + 1] = { 'push', pop() }
                        elseif m.tk then
                            if m.tk == "[']" then b[#b + 1] = { 'xt', d }
                            elseif m.tk == 'postpone' then b[#b + 1] = d and { 'call', d, key } or { 'word', nil, key }
                            else b[#b + 1] = { 'push', UNK } end
                        elseif m.wr then
                            if d then b[#b + 1] = { m.wr == 'is' and 'is' or 'store', d } end
                        elseif d and imm[d] then
                            run(d, key)
                        elseif CONTROL[key] then
                            -- (`does>` ends the body's own program; any other control word splits it)
                            b[#b + 1] = key == 'does>' and { 'does' } or { 'ctl' }
                        elseif d then b[#b + 1] = { 'call', d, key }
                        else b[#b + 1] = { 'word', nil, key } end
                    else
                        if ANON[key] and not body then
                            body = { def = nil, key = nil, ops = {}, ctl = false }
                        elseif key == ']' and body then body.susp = false
                        elseif key == 'immediate' then if lastdef then imm[lastdef] = true; immv[lastdef] = true end
                        elseif m.tk then
                            if m.tk ~= 'postpone' then push(d and { k = 'xt', def = d } or UNK) end
                        elseif m.wr then
                            local x = pop()
                            if d then
                                if m.wr == 'is' then dfr[d] = type(x) == 'table' and x.k == 'xt' and x.def or nil
                                else val[d] = x end
                            end
                        else
                            run(d, key)
                            if bound and makes[bound] and not m.tk and not m.wr then pending = makes[bound] end
                        end
                    end
                elseif code == 2 then
                    local node = defs[arg]
                    local dk = defkey[node]
                    local key = ci and node.name:lower() or node.name
                    if compiling and dk ~= ':' then
                        -- a definer INSIDE a colon body is compiled, it defines nothing now (`: vocabulary create … ;`)
                        body.ops[#body.ops + 1] = { 'word', nil, dk, kind = pf.dialect.definers[dk] }
                    elseif dk == ':' then
                        lastdef = node
                        close_body(); close_opener()
                        body = { def = node, key = key, ops = {}, ctl = false }
                    elseif pf.dialect.opens and pf.dialect.opens[dk] then
                        lastdef = node
                        close_opener()
                        opener = { def = node, key = key }
                    else
                        lastdef = node
                        -- cross.fs's `Builder X`: X is a defining word (its kind by the base definer of that name)
                        if dk == 'builder' then makes[node] = pf.dialect.definers[key] or 'var' end
                        if VALUE_DEF[dk] then val[node] = pop()
                        elseif POP2_DEF[dk] then pop(); pop()
                        elseif c.xtalias[node] then pop() end
                        place(node, key)
                    end
                elseif code == 3 then
                    if body then close_body() else close_opener() end
                elseif code == 4 then
                    local imp = pf.imports[arg]
                    if imp.to then
                        local saved = frames
                        load(imp.to)
                        frames = saved
                    end
                elseif code == 5 then
                    local n = arg and number_of(arg)
                    local v = n and { k = 'int', v = n } or UNK
                    if compiling then body.ops[#body.ops + 1] = { 'push', v } else push(v) end
                elseif code == 6 then
                    -- a string word: s" / s\" push two cells, c" one, ." none, abort" pops one
                    local n = (arg == 's"' or arg == 's\\"') and 2 or (arg == 'c"' and 1 or 0)
                    if compiling then
                        for _ = 1, n do body.ops[#body.ops + 1] = { 'push', UNK } end
                    else
                        if arg == 'abort"' then pop() end
                        for _ = 1, n do push(UNK) end
                    end
                end
                ::next_op::
            end
            -- a file that ends inside an open definition closes it (the old reader's range rule)
            close_body(); close_opener()
        end
        load(root_f)

        -- settle the not-founds. A word the order does not find is the HOST's when Forth is in the order: corpus-
        -- external words live in Forth (the forth-resident default, beside D2), and a corpus def this root has not
        -- placed in a searched wordlist may be the host's own (gforth's corpus also defines the host primitives as
        -- target words). So with Forth in the order the walk makes no claim: 'ext' for a word the corpus never
        -- defines, 'host' (the old rules decide) for one it does. A COMPILE-state use first binds a later def in a
        -- wordlist the order held (a forward use, ~). Without Forth in the order: `not-visible`, naming the
        -- wordlists that held it BEFORE the use (none: the forth-resident default), or `order-unknown` when a def
        -- of it went into an unknown wordlist.
        for _, v in ipairs(nf) do
            local p = placed[v.key]
            local inorder = {}
            for i = 1, #v.order do inorder[v.order[i]] = true end
            local hit, holders, anyq
            if p then
                for i = 1, #p, 3 do
                    local d, id, sq = p[i], p[i + 1], p[i + 2]
                    if id == QWL then anyq = true
                    elseif sq > v.seq then
                        if v.st == 'c' and inorder[id] and not hit then hit = d end
                    else
                        holders = holders or {}
                        holders[id] = true
                    end
                end
            end
            local fv, idx = rv[v.file], v.i
            local function order_names()
                local ol = {}
                for i = #v.order, 1, -1 do ol[#ol + 1] = wlname(v.order[i]) or v.order[i] end
                return ol
            end
            if hit then
                fv[idx] = hit
            elseif inorder[FORTH] then
                fv[idx] = roster[v.key] and 'host' or 'ext'
            elseif anyq then
                fv[idx] = { why = 'order-unknown', st = v.st }
            elseif holders then
                local hl = {}
                for id in pairs(holders) do hl[#hl + 1] = wlname(id) or id end
                table.sort(hl)
                fv[idx] = { why = 'not-visible', st = v.st, holders = hl, order = order_names() }
            else
                fv[idx] = { why = 'not-visible', st = v.st, holders = { 'Forth' }, order = order_names(), ext = true }
            end
        end

        -- merge this root's verdicts: roots that disagree make the verdict `false` (the old rules decide)
        for file, fv in pairs(rv) do
            local g = verdict[file]
            if not g then g = {}; verdict[file] = g end
            for i, v in pairs(fv) do
                local prev = g[i]
                if prev == nil then g[i] = v
                elseif prev ~= false and not same_verdict(prev, v) then g[i] = false end
            end
        end
    end

    local nsp = {}
    for d, id in pairs(nspv) do if id then nsp[d] = wlname(id) end end
    return { verdict = verdict, nsp = nsp, immediate = immv, stats = stats }
end

return M
