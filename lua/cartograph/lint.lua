-- Graph-aware linter (pure). Whole-program checks luacheck can't make because it
-- doesn't have the cross-file symbol graph: dead functions (no caller anywhere),
-- redundant requires (a pure module required only for effect), and call cycles
-- (mutual recursion / load-order risk). Each rule is pure over the store and
-- emits findings; the driver turns them into a quickfix list.
--
-- Honest scoping mirrors the rest of the tool: a no-caller function is only
-- flagged when it's a LOCAL (an exported one is public surface, not dead), and
-- the checks are structural — they surface smells, they don't prove bugs.

local M = {}

-- ★ A RULE CAN SAY IT DID NOT APPLY (CART-0228). run() returns its findings, and MAY return a second value made by
-- M.not_applicable(why): a precondition is unmet (no Lua file, no manifest, no seam declared, not an ansible tree),
-- so its empty list is not "nothing found here". Without it the silence of a rule that never looked and the silence
-- of a rule that looked and found nothing were the same `{}` — the absence-rendered-as-silence class, on the last
-- surface that still had it. lint.run hands these back as its THIRD return, keyed by rule name.
function M.not_applicable(why) return { status = 'not-applicable', why = why } end
local na = M.not_applicable
local argv = require 'cartograph.argv'
local atr = require 'cartograph.at'
local callrec = require 'cartograph.callrec'
local callview = require 'cartograph.callview'
local tiers = require 'cartograph.tier' -- the canonical rung names & ranks
local tsutil = require 'cartograph.spec.tsutil' -- refusal.truncated / .complete

-- THE FALLBACK IS NOW FOR LANGUAGES THAT DECLARE NO VISIBILITY, which is what it
-- always claimed to be — but until CART-0231 gave spec/lua.lua an `exported_def` it
-- was also the only visibility Lua had, so this private heuristic was carrying the
-- language we dogfood on. It differs from the spec's answer in one way worth knowing:
-- a bare `function g()` is a GLOBAL, hence reachable, and the name test below calls it
-- private (no dot). That is why 7 WoW/toc fixture entry points stopped being reported
-- dead when the spec verdict arrived — `exported + no caller` is public surface, the
-- trap tests/heat_spec.lua names.
local function exported(n)
    if n.exported ~= nil then return n.exported end -- provider's verdict wins
    return n.kind == 'method' or (n.name and n.name:find('%.') ~= nil)
end

-- metamethods (__index, __call, __newindex, …) are invoked via the metatable,
-- never called by name, so "no caller" says nothing about them.
local function metamethod(n) return n.name and n.name:find('__') ~= nil end

-- Tarjan SCC over an adjacency map (id -> {neighbour ids}). Iterative — a
-- deep call chain (2M-line corpora) must not blow the Lua stack; the explicit
-- work stack replays each frame at its saved neighbour cursor.
local function sccs(ids, adj)
    local index, low, onstack, stack, counter, comps = {}, {}, {}, {}, 0, {}
    local function strongconnect(root)
        local work = { { v = root, i = 1 } }
        index[root], low[root] = counter, counter
        counter = counter + 1
        stack[#stack + 1] = root; onstack[root] = true
        while #work > 0 do
            local fr = work[#work]
            local v, nbrs = fr.v, adj[fr.v] or {}
            local descended = false
            while fr.i <= #nbrs do
                local w = nbrs[fr.i]
                fr.i = fr.i + 1
                if index[w] == nil then
                    index[w], low[w] = counter, counter
                    counter = counter + 1
                    stack[#stack + 1] = w; onstack[w] = true
                    work[#work + 1] = { v = w, i = 1 }
                    descended = true
                    break
                elseif onstack[w] then
                    low[v] = math.min(low[v], index[w])
                end
            end
            if not descended then
                if low[v] == index[v] then
                    local comp = {}
                    repeat
                        local w = stack[#stack]; stack[#stack] = nil; onstack[w] = false
                        comp[#comp + 1] = w
                    until w == v
                    comps[#comps + 1] = comp
                end
                work[#work] = nil
                local up = work[#work]
                if up then low[up.v] = math.min(low[up.v], low[v]) end
            end
        end
    end
    for _, v in ipairs(ids) do if index[v] == nil then strongconnect(v) end end
    return comps
end

-- Paired-key listener audit (wiretap-style register/subscribe/unsubscribe). The
-- listener NAME is a call argument; `at` is its logical index (self is skipped
-- automatically for method calls via the call's `method` flag). Generalises to
-- any register/acquire/release keyed by an argument.
M.listener_config = {
    register    = { verb = 'register_listener', at = 1 },
    subscribe   = { verb = 'subscribe',   at = 2 },
    unsubscribe = { verb = 'unsubscribe', at = 2 },
}

local function listener_findings(store)
    local cfg, calls = M.listener_config, store.data.calls
    if not calls or #calls == 0 then return {}, na('the graph has no calls') end
    local function abs(c) return store.abs(callrec.file(c)) end
    local function keyname(c, spec)
        local a = argv.str(c, spec.at + (callrec.method(c) and 1 or 0))
        return (a and a ~= '') and a or nil
    end

    local reg, reg_site, subL, sub_site, subDyn, unsubL, unsubDyn = {}, {}, {}, {}, false, {}, false
    local out = {}
    for _, c in ipairs(calls) do
        if callrec.callee(c) == cfg.register.verb then
            local n = keyname(c, cfg.register)
            if n then reg[n] = true; reg_site[n] = reg_site[n] or c end
            if not c.top then
                out[#out + 1] = { file = abs(c), line = callrec.line(c) + 1,
                    message = ("listener '%s' is registered inside a function, not at load — may register after init"):format(n or '?') }
            end
        elseif callrec.callee(c) == cfg.subscribe.verb then
            local n = keyname(c, cfg.subscribe)
            if n then subL[n] = true; sub_site[n] = sub_site[n] or c else subDyn = true end
        elseif callrec.callee(c) == cfg.unsubscribe.verb then
            local n = keyname(c, cfg.unsubscribe)
            if n then unsubL[n] = true else unsubDyn = true end
        end
    end
    if not next(reg) then -- no register_listener anywhere: not a listener project
        return out, na(('no %s call anywhere: not a listener project'):format(cfg.register.verb))
    end

    -- subscribe/unsubscribe to a name that's never registered -> runtime error
    for _, c in ipairs(calls) do
        local spec = (callrec.callee(c) == cfg.subscribe.verb and cfg.subscribe)
            or (callrec.callee(c) == cfg.unsubscribe.verb and cfg.unsubscribe) or nil
        local n = spec and keyname(c, spec)
        if n and not reg[n] then
            out[#out + 1] = { file = abs(c), line = callrec.line(c) + 1,
                message = ("%s to '%s', which is never registered (would error: 'Could not find listener')"):format(callrec.callee(c), n) }
        end
    end
    -- registered but never subscribed — suppressed if any dynamic subscribe could cover it
    if not subDyn then
        local names = {}; for n in pairs(reg) do names[#names + 1] = n end; table.sort(names)
        for _, n in ipairs(names) do
            if not subL[n] then
                out[#out + 1] = { file = abs(reg_site[n]), line = reg_site[n].line + 1,
                    message = ("listener '%s' is registered but never subscribed"):format(n) }
            end
        end
    end
    -- subscribed but never unsubscribed — suppressed if any dynamic unsubscribe could cover it
    if not unsubDyn then
        local names = {}; for n in pairs(subL) do names[#names + 1] = n end; table.sort(names)
        for _, n in ipairs(names) do
            if not unsubL[n] then
                out[#out + 1] = { file = abs(sub_site[n]), line = sub_site[n].line + 1,
                    message = ("'%s' is subscribed but never unsubscribed (leak-prone)"):format(n) }
            end
        end
    end
    return out
end

-- Which class does a function belong to? 'BnwForce:clean_landing' -> 'BnwForce'
local function class_of(name)
    return name and name:match('^(.-)[:%.][%w_]+$')
end

-- Swallowed types: every `inferred` call IS a type swallowed somewhere — the
-- receiver's class got laundered to `unknown` (usually through an untyped
-- container) and the call only resolved by unique method name. Point the
-- finding at the ROOT CAUSE when possible: if the receiver's def line calls a
-- resolved function of the same class (a getter), one `---@return CLASS` there
-- fixes every caller at once; otherwise offer `---@type CLASS` on the local.
-- THE RECEIVER OF `x:m()`, AND THE LINE THAT BINDS IT (CART-0241).
--
-- This used to ask `argv.at(c, 1)` and require `k == 'local'`, which NEVER holds: slot 1 of
-- a method call is a positional PLACEHOLDER — the extractor sets `{ k = 'expr' }` so the
-- explicit arguments keep their index — and every other argv consumer skips it with
-- `c.method and 1 or 0` (greenspun does so in five places, fsm in one). So argv is not
-- wrong here and neither are those consumers; this lint was asking argv a question argv
-- never answers, and the whole repair branch below was unreachable. MEASURED: 1987 findings
-- on lua/, 0 carrying a fix, 0 whose message said "quick fix".
--
-- Both facts are available without argv: the receiver NAME from the call's own text, and its
-- binding line from the enclosing fn's FINE flow rows, which carry a def-name set per
-- STATEMENT. Rows are 1-BASED (verified: `local band = M.get()` on source line 3 is row
-- l=3) while this lint keys everything 0-based off callrec.line, hence the -1.
--
-- FINE ROWS, NOT THE COARSE df PROJECTION: the coarse rows FOLD a region into its head, so
-- a binding nested in an `if` is reported at the `if`'s line — the first version of this
-- pointed `---@type Band` at `if t == 'binary_expression' then`, because the coarse row
-- there carries def=[ch] for the whole region. The fine row for that line correctly has
-- def=[], and the real `local ch = …` gets its own row.
local function recv_binding(store, c)
    -- THE TWO PROVIDERS DISAGREE ABOUT SLOT 1, which is why this looked like dead code and
    -- had a GREEN TEST at the same time. The lua-ls CLI graph fills argv slot 1 with the
    -- receiver's own shape (`{k='local', name='t', l=21}`) — inferred_golden_spec loads such
    -- a graph and its `---@return` assertion passed on it. The tree-sitter provider instead
    -- reserves slot 1 as a POSITIONAL PLACEHOLDER (`{k='expr'}`) so explicit args keep their
    -- index, which every other argv consumer accounts for with `c.method and 1 or 0`. So on
    -- every tree-sitter graph — i.e. every corpus and the whole lint surface — the repair
    -- was unreachable: 1987 findings on lua/, 0 with a fix.
    -- Take whichever the provider can answer: slot 1 when it really describes a local,
    -- else the call's own text plus the enclosing fn's flow rows.
    local a1 = callrec.method(c) and argv.at(c, 1)
    if a1 and a1.k == 'local' and a1.l then return a1.name, a1.l end
    local full = callrec.full(c)
    local name = full and tostring(full):match('^([%w_]+)[:%.][%w_]+$')
    if not name then return nil end -- a chain (`a.b:m`) is not a simple local receiver
    local fnid = callrec.fn(c)
    local fn = fnid and store.node(fnid)
    if not fn then return nil end
    local cl = callrec.line(c) -- 0-based
    local flowmod = require 'cartograph.flow'
    local at -- the LAST binding at or above the call: the one in effect there
    for _, st in ipairs(flowmod.rows(fn)) do
        local l0 = (st.l or 0) - 1
        if l0 <= cl then
            for _, d in ipairs(st.def or {}) do
                if d == name then at = l0 end
            end
        end
    end
    return name, at
end

--- ★★ A SUPPLIED FACT MAY ONLY SUBTRACT (CART-1925, CART-0610's rule). A pin (config.pins) removes a hedge by
--- supplying a call's missing target; a finding whose only premise is that assertion is the fabrication direction.
--- MEASURED by pinning every unresolved call site of three corpora (one pin per site, findings keyed by rule and
--- position): bnw, desynced and factorio-mods minted call-cycle, access-point and swallowed-type findings and nothing
--- else — every other change was a removal. Those three now SAY so: `f.supplied = 'config.pins'` and the message names
--- the pin. A finding is not dropped — the pin may be right — it carries its premise, as a hedge does.
--- The pin-ONLY edges (xlang's `declonly`: made for the pin, joined by nothing else) -> set of `from .. '\31' .. to`,
--- or nil when the graph has none (the common case pays one scan)
function M._pin_only(store)
    local set
    for _, e in ipairs(store.data.edges or {}) do
        if e.declonly and e.kind == 'ref' then set = set or {}; set[e.from .. '\31' .. e.to] = true end
    end
    return set
end
M.SUPPLIED_NOTE = ' — rests on a pinned call (config.pins), a person\'s assertion'
function M._supplied(f)
    f.supplied = 'config.pins'
    f.message = (f.message or '') .. M.SUPPLIED_NOTE
    return f
end

local function swallowed_findings(store)
    local calls = store.data.calls
    if not calls or #calls == 0 then return {}, na('the graph has no calls') end
    -- the FIX this rule offers is a lua-ls annotation (---@return /
    -- ---@type): on other languages every name-matched call would fire
    -- it with no repair to offer — noise, not findings
    local any_lua = false
    for _, f in ipairs(store.files) do
        if f:match('%.lua$') then any_lua = true break end
    end
    if not any_lua then return {}, na('no Lua file: the repair this rule offers is a lua-ls annotation') end

    -- vm-resolved calls by file:line, to find the getter behind a def site
    local resolved_at = {}
    -- …and its complement: lines whose call went OUTSIDE the corpus. A receiver bound by
    -- one of those is an EXTERNAL object, so the class this lint name-matched is a phantom
    -- and the repair would be ACTIVELY WRONG ADVICE — `local fd = io.open(…)` then
    -- `fd:write(…)` name-matches our own `M.write` and the fallback offered `---@type M`
    -- for a lua file handle. Measured while making the repair reachable (CART-0241): of the
    -- first five suggestions, that shape was two. A wrong message is calibration debt; a
    -- wrong FIX is something a user applies.
    local external_at = {}
    local pinned_at = {} -- (lines a pinned call resolved: an `external_at` the pin removed, CART-1925)
    for _, c in ipairs(calls) do
        local k = callrec.file(c) .. ':' .. callrec.line(c)
        if c.pin then pinned_at[k] = true end
        if callrec.to(c) and not c.inferred then
            resolved_at[k] = resolved_at[k] or {}
            table.insert(resolved_at[k], c)
        elseif not callrec.to(c) and not c.dynamic then
            external_at[k] = true
        end
    end

    local sites = {}
    for _, c in ipairs(calls) do
        local tn = c.inferred and callrec.to(c) and store.node(callrec.to(c))
        local class = tn and class_of(tn.name)
        if class then
            local rname, rline
            if callrec.method(c) then rname, rline = recv_binding(store, c) end
            local file, line, fix, label, pin
            -- no repair when the receiver's binding line calls OUT of the corpus (above)
            if rname and rline and not external_at[callrec.file(c) .. ':' .. rline] then
                file, line = callrec.file(c), rline
                -- (a pin at the binding line is a premise: it made the line resolved, and may be the getter itself)
                pin = pinned_at[callrec.file(c) .. ':' .. rline] or nil
                for _, g in ipairs(resolved_at[callrec.file(c) .. ':' .. rline] or {}) do
                    local gn = store.node(g.to)
                    if gn and class_of(gn.name) == class then
                        file, line = gn.file, atr.sl(gn.range)
                        fix   = { file = store.abs(file), line = line,
                                  text = '---@return ' .. class }
                        label = ('---@return %s on %s'):format(class, gn.name)
                        break
                    end
                end
                if not fix then
                    fix   = { file = store.abs(file), line = line,
                              text = '---@type ' .. class }
                    label = '---@type ' .. class
                end
            else
                file, line = callrec.file(c), callrec.line(c) -- receiver isn't a simple local: no fix offered
            end
            local key = ('%s:%d:%s'):format(file, line, class)
            local s = sites[key]
            if not s then
                s = { class = class, file = file, line = line, fix = fix, label = label,
                      methods = {}, n = 0 }
                sites[key] = s
            end
            if pin then s.pin = true end
            s.methods[tn.name:match('[:%.]([%w_]+)$') or tn.name] = true
            s.n = s.n + 1
        end
    end

    local out = {}
    for _, s in pairs(sites) do
        local ms = {}
        for m in pairs(s.methods) do ms[#ms + 1] = m end
        table.sort(ms)
        local shown = table.concat(ms, ', ', 1, math.min(#ms, 4))
        if #ms > 4 then shown = shown .. (' +%d more'):format(#ms - 4) end
        out[#out + 1] = {
            file = store.abs(s.file), line = s.line + 1,
            message = ('%s type is swallowed — %d call(s) to %s resolve by name only%s'):format(
                s.class, s.n, shown, s.label and (' — quick fix: ' .. s.label) or ''),
            fix = s.fix,
        }
        if s.pin then M._supplied(out[#out]) end
    end
    return out
end

-- Manifest load order (WoW .toc, via store.toc): the file list IS the load
-- order, so a load-time call into a file that loads LATER hits nil — the
-- classic addon bug. Also surfaces files no manifest path reaches (never
-- load) and listed files that don't exist.
local function load_order_findings(store)
    local t = store.toc
    if not t then return {}, na('no load-order manifest (a WoW .toc) in this tree') end
    local out = {}
    for _, c in callrec.each(store.data) do
        if c.top and callrec.to(c) then
            local callee = store.node(callrec.to(c))
            local ci = callee and t.index[callee.file]
            local fi = t.index[callrec.file(c)]
            if ci and fi and ci > fi then
                out[#out + 1] = { file = store.abs(callrec.file(c)), line = callrec.line(c) + 1,
                    message = ("load-time call to '%s', but %s loads later (#%d, this file is #%d)%s"):format(
                        callee.name, callee.file, ci, fi,
                        c.inferred and ' — name-matched' or '') }
            end
        end
    end
    for _, f in ipairs(t.unlisted or {}) do
        out[#out + 1] = { file = store.abs(f), line = 1,
            message = ("'%s' is not reachable from %s — it never loads"):format(f, t.toc) }
    end
    for _, m in ipairs(t.missing or {}) do
        out[#out + 1] = { file = store.abs(t.toc), line = 1,
            message = ("%s lists '%s' (via %s), which does not exist"):format(t.toc, m.file, m.via) }
    end

    -- cross-addon: the surrounding addons folder is itself ordered by
    -- ## Dependencies. Hard failures first, then the order hazard: a
    -- load-time call into an UNDECLARED sibling — the client guarantees
    -- nothing about who loads first, so it works or nils by alphabet.
    local fol, me = t.folder, t.folder and t.folder.addons[(t.self or ''):lower()]
    if me then
        local tocline = { file = store.abs(t.toc), line = 1 }
        for _, dep in ipairs(me.req) do
            if not fol.addons[dep:lower()] then
                out[#out + 1] = { file = tocline.file, line = 1,
                    message = ("requires addon '%s', which is not installed — this addon will NOT load"):format(dep) }
            end
        end
        for _, cy in ipairs(fol.cycles or {}) do
            if cy.addon == me.name or cy.dep == me.name then
                out[#out + 1] = { file = tocline.file, line = 1,
                    message = ("dependency cycle: '%s' <-> '%s' — the client disables both"):format(cy.addon, cy.dep) }
            end
        end
        local sib = require('cartograph.toc').sibling_defs(t)
        if next(sib) then
            local declared = {}
            for _, d in ipairs(me.req) do declared[d:lower()] = true end
            for _, d in ipairs(me.opt) do declared[d:lower()] = true end
            local own = {}
            for _, n in ipairs(store.data.nodes) do own[n.name or ''] = true end
            for _, c in callrec.each(store.data) do
                local who = c.top and not callrec.to(c) and not own[callrec.callee(c)] and sib[callrec.callee(c)]
                if who and not declared[who:lower()] then
                    out[#out + 1] = { file = store.abs(callrec.file(c)), line = callrec.line(c) + 1,
                        message = ("load-time call to '%s', defined by addon '%s' — undeclared dependency: load order is not guaranteed"):format(callrec.callee(c), who) }
                end
            end
        end
    end
    return out
end

-- The dynamic-dispatch frontier, surfaced: one finding per file with the
-- count of call sites whose callee is runtime state ($fn(), unresolved
-- call_user_func). The graph knows what it can't see; so should you.
local function dynamic_findings(store)
    local per, order = {}, {}
    for _, c in callrec.each(store.data) do
        if (c.dynamic or ((callrec.callee(c) == 'call_user_func'
            or callrec.callee(c) == 'call_user_func_array') and not callrec.to(c))) then
            if not per[callrec.file(c)] then
                per[callrec.file(c)] = { n = 0, line = callrec.line(c) }
                order[#order + 1] = callrec.file(c)
            end
            per[callrec.file(c)].n = per[callrec.file(c)].n + 1
            per[callrec.file(c)].line = math.min(per[callrec.file(c)].line, callrec.line(c))
        end
    end
    local out = {}
    for _, f in ipairs(order) do
        out[#out + 1] = { file = store.abs(f), line = per[f].line + 1,
            message = ("%d dynamic dispatch site(s) — callees are runtime state; pin known targets via setup{ pins = ... }"):format(per[f].n) }
    end
    return out
end

-- Greenspun's tenth rule, surfaced: the ad-hoc lisp halves a codebase grew.
local function greenspun_findings(store)
    local g = require 'cartograph.greenspun'
    local out = {}
    local _, registries = g.registries(store.data)
    for _, r in ipairs(registries) do
        local via = #r.imports > 0
            and (' — dispatched via ' .. table.concat(r.imports, ', '))
            or ' — no dispatch verb found (dead registry, or dispatched dynamically)'
        out[#out + 1] = { file = store.data.root, line = 1,
            message = ("ad-hoc registry: '%s' interns %d keys over %d sites (e.g. %q)%s")
                :format(r.verb, r.keys, r.sites, r.example or '?', via) }
    end
    for _, t in ipairs(g.dispatch_tables(store.data)) do
        out[#out + 1] = { file = store.abs(t.var.file),
            line = atr.sl(t.var.range) + 1,
            message = ("ad-hoc funcall table: '%s' maps %d of %d entries to functions")
                :format(t.var.name, t.fns, t.entries) }
    end
    for _, f in ipairs(g.factories(store.data)) do
        out[#out + 1] = { file = store.data.root, line = 1,
            message = ("string-keyed factory: '%s' resolves %d distinct keys over %d sites (e.g. %q)")
                :format(f.verb, f.keys, f.sites, f.example or '?') }
    end
    for _, c in ipairs(g.evals(store.data)) do
        out[#out + 1] = { file = store.abs(callrec.file(c)), line = c.line + 1,
            message = ("the interpreter itself: %s()"):format(callrec.callee(c)) }
    end
    return out
end

-- The registry consistency audit, auto-configured: every binding in force
-- (hand-written or discovered) gets the wiretap treatment — typo'd keys
-- named with their probable intent.
local function registry_audit_findings(store)
    local xl = require 'cartograph.xlang'
    return require('cartograph.greenspun').audit(store.data,
        xl.effective_bindings(store.data))
end

-- discovered acquire/release pairs get the imbalance audit; discovered
-- vocabulary mirrors get the drift report
local function pair_audit_findings(store)
    local g = require 'cartograph.greenspun'
    return g.pair_audit(store.data, g.verb_pairs(store.data))
end

local function mirror_findings(store)
    local g = require 'cartograph.greenspun'
    local mirrors, note = g.mirrors(store.data)
    local out = {}
    if note then
        out[#out + 1] = { file = store.data.root, line = 1, message = note }
    end
    local function short(list)
        local t = {}
        for i = 1, math.min(#list, 4) do t[#t + 1] = list[i] end
        local txt = table.concat(t, ', ')
        if #list > 4 then txt = txt .. (' +%d more'):format(#list - 4) end
        return txt
    end
    for _, m in ipairs(mirrors) do
        local parts = {}
        for x, label in ipairs(m.members) do
            if m.extras[x] then
                parts[#parts + 1] = ('%s adds: %s'):format(label, short(m.extras[x]))
            end
        end
        local msg
        if m.core >= 2 then
            msg = ('vocabulary family (%d core): %s — %s')
                :format(m.core, table.concat(m.members, ' ~ '),
                    #parts > 0 and table.concat(parts, '; ') or 'perfect mirror')
        else
            -- pairwise-linked but no common core: a CHAIN, not a mirror
            msg = ('vocabulary chain (pairwise overlaps, no common core): %s')
                :format(table.concat(m.members, ' ~ '))
        end
        out[#out + 1] = { file = store.abs(m.node.file),
            line = atr.sl(m.node.range) + 1, message = msg }
    end
    return out
end

-- Access points: a trivial function everyone calls (getWorld, get,
-- instance) is a NAMESPACE, not a hotspot — mark it so views and readers
-- treat its fan-in as plumbing. Marks node.access as a side effect.
local function access_point_findings(store)
    local out = {}
    local band = store.topo() -- fan-in through the resident Band, not raw usedby
    -- (callers a PIN alone supplies, per target: one pin-only edge is one caller, CART-1925)
    local pinned_in
    for k in pairs(M._pin_only(store) or {}) do
        local to = k:match('\31(.*)$')
        pinned_in = pinned_in or {}
        pinned_in[to] = (pinned_in[to] or 0) + 1
    end
    for _, n in ipairs(store.data.nodes) do
        if (n.kind == 'function' or n.kind == 'method') then
            local callers = band:n_callers(n.id)
            local stmts = require('cartograph.df').count(n)
            local gettish = n.name:match('[Gg]et[%u_]?') or n.name:match('instance')
                or n.name:match('current')
            if callers >= 15 and stmts > 0
                and (stmts <= 2 or (gettish and stmts <= 4)) then
                n.access = true
                out[#out + 1] = { file = store.abspath(n),
                    line = atr.sl(n.range) + 1,
                    message = ("access point: '%s' — %d callers, %d statement(s); its fan-in is plumbing, not coupling")
                        :format(n.name, callers, stmts) }
                -- (under the threshold without the pinned callers: the finding stands on them)
                if pinned_in and callers - (pinned_in[n.id] or 0) < 15 then M._supplied(out[#out]) end
            end
        end
    end
    return out
end

-- Clone candidates: same data-flow shape, same callees — the dedup list.
local function clone_findings(store)
    local out = {}
    for _, g in ipairs(require('cartograph.greenspun').clones(store.data)) do
        local names = {}
        for _, n in ipairs(g) do
            names[#names + 1] = ('%s (%s:%d)'):format(
                n.name, n.file, atr.sl(n.range) + 1)
        end
        out[#out + 1] = { file = store.abspath(g[1]),
            line = atr.sl(g[1].range) + 1,
            message = ('possible clones (%d statements, same shape and callees): %s')
                :format(require('cartograph.df').count(g[1]), table.concat(names, ' ~ ')) }
    end
    return out
end

-- Layering: imports running against a pair's dominant direction.
local function layering_findings(store)
    local out = {}
    for _, v in ipairs(require('cartograph.greenspun').layering(store.data)) do
        for _, e in ipairs(v.edges or {}) do
            out[#out + 1] = { severity = 'warn',
                file = store.abs(e.from), line = 1,
                message = ("layering: %s -> %s dominates (%d imports); '%s' -> '%s' runs against it")
                    :format(v.dom_from, v.dom_to, v.dom, e.from, e.to) }
        end
        out[#out + 1] = { file = store.data.root, line = 1,
            message = ("layer pair %s/%s: %d with the current, %d against")
                :format(v.dom_from, v.dom_to, v.dom, v.against) }
    end
    return out
end

-- Embedded SQL: per-table read/write footprint (tables touched from
-- more than one site — a single query is not a pattern).
local function sql_findings(store)
    local scanned = require('cartograph.sql').scan(store.data)
    local out, names = {}, {}
    for t in pairs(scanned.tables) do names[#names + 1] = t end
    table.sort(names)
    for _, t in ipairs(names) do
        local e = scanned.tables[t]
        if #e.sites >= 2 then
            local first = e.sites[1].call
            out[#out + 1] = { file = store.abs(first.file),
                line = first.line + 1,
                message = ("table '%s': %d read(s), %d write(s)%s across %d raw SQL sites")
                    :format(t, e.reads, e.writes,
                        e.ddl > 0 and (', %d ddl'):format(e.ddl) or '',
                        #e.sites) }
        end
    end
    return out
end

-- ── DEVELOPMENT GUARDS: lints for building graph tools honestly ─────────
-- (dogfooding rules born from cartograph's own development; generic
-- mechanisms, project-specific declarations via config)

-- seam-guard: a project can declare REPRESENTATION SEAMS (config.seams):
--   { name = 'at', patterns = { '%.start%.line', ... },
--     owners = { '^lua/x/providers/', 'store%.lua$' } }
-- Any source line matching a pattern outside the owner allowlist is a
-- violation: the representation behind an accessor seam may change at
-- any time, and a raw read is a latent break. Line-tier scan (~).
local function seam_findings(store)
    local seams = require('cartograph.config').seams
    if not seams or #seams == 0 then return {}, na('no representation seam is declared (config.seams)') end
    local out = {}
    for _, file in ipairs(store.files) do
        if file:match('%.lua$') then
            local owned = {}
            for si, seam in ipairs(seams) do
                for _, o in ipairs(seam.owners or {}) do
                    if file:match(o) then owned[si] = true break end
                end
            end
            local fd = io.open(store.abs(file), 'r')
            if fd then
                local ln = 0
                for line in fd:lines() do
                    ln = ln + 1
                    local code = line:gsub('%-%-.*$', '')
                    for si, seam in ipairs(seams) do
                        if not owned[si] then
                            for _, pat in ipairs(seam.patterns) do
                                if code:find(pat) then
                                    out[#out + 1] = { file = store.abs(file), line = ln,
                                        message = ("raw '%s'-seam read (%s) — go through the accessor; the representation may be folded")
                                            :format(seam.name, pat) }
                                    break
                                end
                            end
                        end
                    end
                end
                fd:close()
            end
        end
    end
    return out
end

-- TAG-DISPATCH COVERAGE: a module CONSTRUCTS a set of discriminant values
-- (`{ k = 'assign', … }`) and each walker TESTS a subset (`k == 'lit'`). A function that
-- handles most of them and misses one is a hole, and the hole is silent — the value falls
-- to whatever the fallback assumes.
--
-- ★ THE BUG THIS WAS BUILT FROM — 5903841 (CART-0662). expr.key had a case for 11
-- expression kinds and none for `assign`, whose `t` field holds a TARGET where every
-- other kind holds a type STRING; pressing Tab to the lints lens threw on 267 of 395 bash
-- functions in ~/git/testssl.sh.
--
-- ★★ THE HASH IS THE ACCEPTANCE TEST, NOT A CITATION. `5903841^` is the tree the defect
-- lived in, so the rule's worth is re-checkable years from now without trusting this
-- comment:
--     git show 5903841^:lua/cartograph/expr.lua > /tmp/t/expr.lua
--     …run this rule over /tmp/t → "M.key … has no case for ?, assign"
-- A justification that cannot be re-run is a story about a rule. A reviewer deciding
-- whether to keep, widen or delete this one needs to SEE what it caught, and a hash is
-- the only thing in a comment that survives every rename around it.
--
-- ⚠ THE FAMILY IS PER MODULE, and that is the whole difficulty. Across lua/ the field `k`
-- discriminates several unrelated families (expression kinds, trace rows, prototype
-- bases): unscoped it offers 27 tags and every walker "misses" ones it has no business
-- knowing. Scoped to the file that constructs them it is 13 and the signal is clean.
--
-- ⚠ SUGGESTIVE, NEVER AUTHORITATIVE. A walker may legitimately handle a subset, and a
-- generic fallback may cover the rest correctly — which is what `?` is for and why it is
-- always among the "missing". The finding is a QUESTION: does the fallback handle this
-- one, or does it assume something this tag does not satisfy?
--
-- ⚠⚠ AND ITS POPULATION IS NARROW — MEASURED, BECAUSE THE ALTERNATIVE IS A FENCE THAT
-- NEVER FIRES AND NOBODY NOTICES. It needs a codebase that builds a TAGGED UNION and
-- walks it with `==` chains, and that is not a common shape:
--     cartograph lua/        2 findings
--     cartograph tools/      0
--     Von-Neumann            0
--     ~/work/wow_addons      0   (353 addons, 2.27M lines)
-- So this is a rule with a real defect behind it and a small audience, like the PHP-only
-- sink rules — not a general-purpose check. It is KEPT because the defect it caught
-- shipped and crashed a pane on 267 of 395 functions, and because the discriminant is
-- DERIVED rather than named: `kind`, `type`, `tag`, `op` all qualify, so a project that
-- writes a tagged union differently is covered. What it cannot cover is a project that
-- dispatches some other way (a method table, a metatable) — that is a different rule.
local function unq(x) return (x:gsub('^([\'"])(.*)%1$', '%2')) end
-- one file's visitor (a treewalk walker, run beside the other walking rules in ONE walk of the file — lint.run)
local function tagcover_walker(store, file, src, out)
    -- ⚠ THE DISCRIMINANT IS DERIVED, NOT NAMED. The first cut hardcoded `k`, which is
    -- THIS repo's expression-IR spelling — a rule that fires on its author's codebase and
    -- nowhere else is calibrated to an idiom, not to a defect. A discriminant is
    -- recognisable by what it DOES: a field set to a string LITERAL in several
    -- constructors of one module and compared with `==` against string literals in it.
    -- `kind`, `type`, `tag`, `op` all qualify on that test and none of them is written
    -- down here.
    -- field -> set of literal values CONSTRUCTED for it in this module
    -- field -> fn -> set of literal values TESTED against it
    local built, tested, fnline = {}, {}, {}
    local fnstack = {} -- the enclosing functions' keys, innermost last
    local function enter_fn(n)
        local nm = n:field('name')[1]
        local fnk = nm and vim.treesitter.get_node_text(nm, src)
            or ('@' .. tostring(select(1, n:range()) + 1))
        fnline[fnk] = select(1, n:range()) + 1
        fnstack[#fnstack + 1] = fnk
    end
    local function leave_fn() fnstack[#fnstack] = nil end
    return {
        enter = {
            function_declaration = enter_fn, function_definition = enter_fn,
            field = function (n)
                local nmn, vl = n:field('name')[1], n:field('value')[1]
                if nmn and vl and vl:type() == 'string' then
                    local key = vim.treesitter.get_node_text(nmn, src)
                    if key:match('^[%a_][%w_]*$') then
                        built[key] = built[key] or {}
                        built[key][unq(vim.treesitter.get_node_text(vl, src))] = true
                    end
                end
            end,
            binary_expression = function (n)
                local fnk = fnstack[#fnstack]
                if not fnk then return end
                local txt = vim.treesitter.get_node_text(n, src)
                local lhs, rhs = txt:match(
                    "^%s*([%w_%.]+)%s*==%s*(['\"][^'\"]*['\"])%s*$")
                local field = lhs and (lhs:match('%.([%w_]+)$') or lhs)
                if field and rhs then
                    tested[field] = tested[field] or {}
                    tested[field][fnk] = tested[field][fnk] or {}
                    tested[field][fnk][unq(rhs)] = true
                end
            end,
        },
        leave = { function_declaration = leave_fn, function_definition = leave_fn },
        finish = function ()
            for TAG, values in pairs(built) do
            local all = {}
            for tag in pairs(values) do all[#all + 1] = tag end
            table.sort(all)
            -- a family worth checking at all: fewer than four tags is not a
            -- dispatch, it is a couple of comparisons
            if #all >= 4 then
                for fnk, set in pairs(tested[TAG] or {}) do
                    local have, miss = 0, {}
                    for _, tag in ipairs(all) do
                        if set[tag] then have = have + 1
                        else miss[#miss + 1] = tag end
                    end
                    -- COVERS MOST AND MISSES FEW is the shape. A walker handling
                    -- half the family is making a different choice deliberately.
                    if have >= math.ceil(#all * 0.75) and #miss > 0 and #miss <= 3 then
                        table.sort(miss)
                        out[#out + 1] = { file = store.abs(file),
                            line = fnline[fnk] or 1,
                            message = ('%s dispatches on `%s` for %d of this'
                                .. " module's %d tag(s) and has no case for %s —"
                                .. ' does the fallback hold for those, or does it'
                                .. ' assume something they do not satisfy?')
                                :format(fnk, TAG, have, #all,
                                    table.concat(miss, ', ')) }
                    end
                end
            end
            end
        end,
    }
end
local function tagcover_sort(out)
    table.sort(out, function (a, b)
        if a.file ~= b.file then return a.file < b.file end
        return (a.line or 0) < (b.line or 0)
    end)
    return out
end

-- multi-return truncation: `local a, b = x and f() or y` adjusts f's
-- returns to ONE value (b = nil silently). Three real bugs in one day
-- of cartograph's own development. AST-precise: 2+ targets, ONE rhs
-- expression that is an and/or chain whose operand is a call.
-- one file's visitor (run in lint.run's shared walk, beside tagcover)
local function truncation_walker(store, file, src, out)
    local function has_call(n) -- a call anywhere in the and/or chain
        local t = n:type()
        if t == 'function_call' then return true end
        if t == 'binary_expression' or t == 'parenthesized_expression' then
            for _, c in tsutil.inext, n, -1 do
                if c:named() and has_call(c) then return true end
            end
        end
        return false
    end
    return { enter = { assignment_statement = function (n)
        local vl, el = n:named_child(0), n:named_child(1)
        if vl and el and vl:named_child_count() >= 2
            and el:named_child_count() == 1 then
            local e = el:named_child(0)
            if e:type() == 'binary_expression' then
                local isao = false
                for i = 0, e:child_count() - 1 do
                    local ch = e:child(i)
                    if not ch:named() then
                        local ct = ch:type()
                        if ct == 'and' or ct == 'or' then isao = true break end
                    end
                end
                if isao and has_call(e) then
                    local l = select(1, n:range())
                    out[#out + 1] = { file = store.abs(file), line = l + 1,
                        message = 'and/or ADJUSTS a call to one value — the extra targets are silently nil (use an explicit if)' }
                end
            end
        end
    end } }
end

-- A FIELD / GLOBAL FUNCTION DEFINED TWICE AT CHUNK LEVEL (CART-2082). Lua assigns in order, so the second
-- `function M.f` overwrites the first, and when nothing between them can read M.f the first definition is dead at
-- runtime: spec/tsutil.lua carried two `M.unparen` for ~2 months and the earlier, PARENS-aware one never ran
-- (CART-1114). Only the unconditional shape is this: both definitions DIRECT statements of the chunk (a definition
-- under `if` / `do` / a function is a deliberate override), a field or global name (a `local function` twice is two
-- bindings, not an overwrite). Conservative on READS: any statement between the two that names M.f, or uses the table
-- M as a whole value (`register(M)`, `setmetatable(M, …)`), may have read the first, and the pair is not reported.
-- Suggestive: a __newindex proxy table could record both definitions.
local function redefined_walker(store, file, src, out)
    local function norm(n) return (tsutil.node_text(n, src):gsub('%s+', ''):gsub(':', '.')) end
    -- the name a chunk-level statement defines, or nil
    local function defined(st, fname)
        if fname == 'local_declaration' then return nil end
        local t = st:type()
        if t == 'function_declaration' then
            local nm = st:field('name')[1]
            return nm and norm(nm) or nil
        elseif t == 'assignment_statement' then
            local vl, el = st:named_child(0), st:named_child(1)
            if vl and el and vl:named_child_count() == 1 and el:named_child_count() == 1
                and el:named_child(0):type() == 'function_definition' then
                local tgt = vl:named_child(0)
                local tt = tgt:type()
                if tt == 'identifier' or tt == 'dot_index_expression' then return norm(tgt) end
            end
        end
        return nil
    end
    -- does `n` (a statement between the two) possibly read `name`, whose root table is `base`?
    local function reads(n, name, base)
        local t = n:type()
        if t == 'dot_index_expression' or t == 'method_index_expression' then
            if norm(n) == name then return true end
        elseif t == 'identifier' and tsutil.node_text(n, src) == base then
            local p = n:parent()
            local pt = p and p:type()
            -- the table as the PREFIX of another member (`M.g`) is not a read of M.f; any other use of it is
            if name == base or not ((pt == 'dot_index_expression' or pt == 'method_index_expression')
                and p:named_child(0) == n) then return true end
        end
        for _, c in tsutil.inamed, n, -1 do if reads(c, name, base) then return true end end
        return false
    end
    return { enter = { chunk = function (root)
        local sts, defs = {}, {}
        for child, fname in root:iter_children() do
            if child:named() then
                sts[#sts + 1] = child
                local d = defined(child, fname)
                if d then defs[#sts] = d end
            end
        end
        local last = {} -- name -> index of its latest definition
        for i = 1, #sts do
            local d = defs[i]
            if d then
                local j = last[d]
                if j then
                    local base = d:match('^([^.]+)')
                    local read = false
                    for k = j + 1, i - 1 do
                        if reads(sts[k], d, base) then read = true; break end
                    end
                    if not read then
                        out[#out + 1] = { file = store.abs(file), line = select(1, sts[j]:range()) + 1,
                            message = ('%s is defined AGAIN at line %d and nothing between reads it — Lua assigns in order, so this definition never runs'):format(
                                d, select(1, sts[i]:range()) + 1) }
                    end
                end
                last[d] = i
            end
        end
    end } }
end

-- THE WALKING RULES' SHARED PASS (CART-1659): every selected rule that declares `walk = { lang, files, make, done? }`
-- sees each file's tree in ONE treewalk walk — make(store, file, src, out) returns the file's visitor (its `finish`,
-- if any, runs after the walk), done(out) post-processes the rule's whole list. Tagcover and truncation each walked
-- every Lua tree on their own. rules -> { [rule] = findings }
local function walk_rules(store, rules)
    local res, langs = {}, {}
    for _, r in ipairs(rules) do
        res[r] = {}
        local l = r.walk.lang
        if not langs[l] then langs[l] = {}; langs[#langs + 1] = l end
        table.insert(langs[l], r)
    end
    local tw, pcache, pview = require 'cartograph.treewalk', require 'cartograph.parsecache', require 'cartograph.parseview'
    for _, lang in ipairs(langs) do
        if pcall(vim.treesitter.language.add, lang) then
            for _, file in ipairs(store.files) do
                local here
                for _, r in ipairs(langs[lang]) do
                    if file:match(r.walk.files) then here = here or {}; here[#here + 1] = r end
                end
                local fd = here and io.open(store.abs(file), 'r')
                if fd then
                    local src = fd:read('*a'); fd:close()
                    local root = pcache.root(pview.view(src, lang), lang) -- (the shared tree: one parse per text)
                    if root then
                        local vs = {}
                        for i, r in ipairs(here) do vs[i] = r.walk.make(store, file, src, res[r]) end
                        tw.walk(root, vs)
                        for _, v in ipairs(vs) do if v.finish then v.finish() end end
                    end
                end
            end
        end
    end
    for _, r in ipairs(rules) do if r.walk.done then res[r] = r.walk.done(res[r]) end end
    return res
end

-- require cycles: SCCs over the import edges. HEDGED: import edges do
-- not record load-time vs lazy (an in-function require breaks the cycle
-- at runtime), so a cycle is "fragile IF load-time", not a certain bug.
local function cycle_findings(store)
    local scc = require 'cartograph.scc'
    local ids, adj = {}, {}
    -- (a LAZY require — a namespace's __index, CART-1619 — loads on first use: it closes no load-time cycle)
    local eager, hedged = {}, {}
    for to, ins in pairs(store.imports_in) do
        for _, r in ipairs(ins) do
            if not r.lazy then eager[r.from .. '\0' .. to] = true end
            -- (a HEDGED import — every site of the pair inferred — may not exist: a cycle through it is a guess, CART-2126)
            local k = r.from .. '\0' .. to
            if r.inferred then
                if hedged[k] == nil then hedged[k] = r.via or 'inferred' end
            else hedged[k] = false end
        end
    end
    for f, tos in pairs(store.imports_out) do
        ids[#ids + 1] = f
        local keep = {}
        for _, to in ipairs(tos) do if eager[f .. '\0' .. to] then keep[#keep + 1] = to end end
        adj[f] = keep
    end
    table.sort(ids)
    local con = scc.condense(adj, ids)
    local out = {}
    for ci = 1, con.n do
        local m = con.members[ci]
        if #m > 1 then
            table.sort(m)
            -- the cycle's own edges: those between two of its members
            -- (one per PAIR: imports_out lists a pair once per site)
            local inm, ne, nh, vias, seen = {}, 0, 0, {}, {}
            for _, f in ipairs(m) do inm[f] = true end
            for _, f in ipairs(m) do
                for _, to in ipairs(adj[f] or {}) do
                    if inm[to] and not seen[f .. '\0' .. to] then
                        seen[f .. '\0' .. to] = true
                        ne = ne + 1
                        local h = hedged[f .. '\0' .. to]
                        if h then nh = nh + 1; vias[h] = (vias[h] or 0) + 1 end
                    end
                end
            end
            local hedge = ''
            if nh > 0 then
                local vl = {}
                for v, c in pairs(vias) do vl[#vl + 1] = ('%s %d'):format(v, c) end
                table.sort(vl)
                hedge = (' — %d of its %d imports are HEDGED (%s): the cycle may not exist'):format(nh, ne, table.concat(vl, ', '))
            end
            out[#out + 1] = { file = store.abs(m[1]), line = 1, hedged = nh > 0 or nil,
                message = ('require cycle (%d modules): %s — fragile if any require is load-time (lazy requires break it; load-time-ness unrecorded)%s')
                    :format(#m, table.concat(m, ' → '), hedge) }
        end
    end
    return out
end

-- SILENT HONESTY GAP (the uniform-honesty invariant, read as a lint): a BARE
-- call whose callee is a LOCAL or PARAM of the enclosing function, yet resolved
-- to NOTHING and was NOT refused — resolution silently gave up on a callable it
-- can see the binding for. This is the function-value-flow / forward-decl class
-- (`local g = f; g()`, `local ra; ra = function…; ra()`): the engine should
-- either RESOLVE it (fn-value alias) or SPEAK a refusal; silence violates the
-- invariant. Bare-only (a qualified `obj.m` receiver-typing drop is the separate
-- narrowable-refusal work-list); local-only (a free external name resolving to
-- nil is an honest "not ours", not a gap). Gated on UNBOUND-ness (the fn_locals
-- membership IS the boundedness test), NOT length: the resolver's honesty pass
-- (resolve_local_callable) now resolves-or-refuses these regardless of name
-- length, so a residual finding of ANY length is a real regression — the old
-- `#callee >= 3` guard would have hidden a short one (a `nm`/`go` re-broken).
-- the calls silent-drop EXAMINES: resolved to nothing, refused nothing, a plain callee in a function (CART-1927 — one
-- predicate for the rule and for the population the matrix reports it looked at)
local function silent_candidate(c)
    return not callrec.to(c) and not c.refused and not c.dynamic and not callrec.full(c)
        and callrec.fn(c) and callrec.callee(c)
end
--- how many calls silent-drop examined: its POPULATION (CART-1927) — a clean 0 findings over 0 candidates is silence
function M.silent_drop_population(store)
    local n = 0
    for _, c in ipairs((store.data and store.data.calls) or {}) do if silent_candidate(c) then n = n + 1 end end
    return n
end

local function silent_drop_findings(store)
    local calls = store.data.calls
    if not calls or #calls == 0 then return {}, na('the graph has no calls') end
    local df = require 'cartograph.df'
    local at = require 'cartograph.at'
    local locals, seen, out = {}, {}, {}
    local function fn_locals(id) -- params ∪ df-def names of the enclosing fn
        local s = locals[id]
        if s then return s end
        s = {}
        local n = store.node(id)
        if n then
            for _, p in ipairs(n.params or {}) do s[p] = true end
            for _, st in ipairs(df.stmts(n)) do
                for _, d in ipairs(st.def or {}) do s[d] = true end
            end
        end
        locals[id] = s
        return s
    end
    for _, c in ipairs(calls) do
        if silent_candidate(c) and fn_locals(callrec.fn(c))[callrec.callee(c)] then
            local k = callrec.fn(c) .. '\31' .. callrec.callee(c) -- one finding per (fn, local)
            if not seen[k] then
                seen[k] = true
                local fn = store.node(callrec.fn(c))
                out[#out + 1] = {
                    file = fn and store.abs(fn.file) or (callrec.file(c) and store.abs(callrec.file(c))) or '',
                    line = c.at and at.sl(c.at) + 1 or ((callrec.line(c) or 0) + 1),
                    message = ("call to local '%s' resolved to nothing and was not refused — a silent honesty gap (the local is a callable in scope: resolution neither linked it nor spoke a refusal)")
                        :format(callrec.callee(c)),
                }
            end
        end
    end
    return out
end

-- Resource leak — the manual-pair regime ([[cartograph-resource-pairing]]).
-- A raw `p = new T()` acquire whose reference is KILLED by a later REDEFINITION
-- of `p` with no release (`p->drop()` / `delete p`) in between leaks the
-- previously-allocated object. C++ manual-refcount / raw-pointer code only: the
-- `= new` acquire gate skips RAII smart pointers (a `unique_ptr` reassign has no
-- raw `new`, and its old value auto-releases). The REASSIGN case is sound WITHOUT
-- escape analysis — a redefinition definitively kills the old reference, so unlike
-- a scope-exit-without-release it cannot have escaped via return/store/grab. Reads
-- the shipped substrate: flow.rows def-positions (cpp pointer-declarator fix) pick
-- out the acquire + the kill; a per-line source scan classifies the RHS/release
-- (hedged `~` — a macro or an aliased pointer could fool the text match). Member/
-- object-graph leaks (release belongs in a destructor) are a separate harder regime
-- (banked). Validated on the luanti wieldmesh oracle: catches the extrusion-mesh
-- leak, 0 false positives on 14 fns / 9 correct release sites.
local LEAK_CPP_EXT = { cpp = true, cc = true, cxx = true, hpp = true, hxx = true, h = true }
local function resource_leak_findings(store)
    local out = {}
    local flow = require 'cartograph.flow'
    for _, n in ipairs(store.data.nodes) do
        if (n.kind == 'function' or n.kind == 'method') and n.file
            and LEAK_CPP_EXT[(n.file:match('%.([%w]+)$') or ''):lower()] then
            local rows = flow.rows(n)
            if rows and #rows > 0 then
                local lines = store.content(n) or {}
                local acq = {} -- var -> acquire line, while a live un-released raw `new` holds
                for _, r in ipairs(rows) do
                    local text = lines[r.l] or '' -- flow line() is 1-based; content is 1-based
                    for v in pairs(acq) do -- a release of a tracked var clears it
                        if text:find(v .. '%s*->%s*drop%s*%(')
                            or text:find(v .. '%s*->%s*remove%s*%(')
                            or text:find('delete%s+%[?%]?%s*' .. v .. '%f[^%w_]') then
                            acq[v] = nil
                        end
                    end
                    for _, v in ipairs(r.def or {}) do
                        if acq[v] then -- redefinition of a live acquire, no release since → leak
                            out[#out + 1] = { file = store.abspath(n), line = r.l,
                                message = ("resource leak (~): '%s' was allocated with `new` at line %d and is reassigned here without a release (`->drop()`/`delete`) — the previous allocation leaks")
                                    :format(v, acq[v]) }
                            acq[v] = nil
                        end
                        if text:find('=%s*new%s') or text:find('=%s*%b()%s*new%s') then
                            acq[v] = r.l -- a fresh raw-`new` acquire on the LHS var
                        end
                    end
                end
            end
        end
    end
    return out
end

-- Member leak — the OBJECT-GRAPH regime of resource-pairing
-- ([[cartograph-resource-pairing]], the class-lifetime sibling of the intra-fn
-- reassign leak). A pointer MEMBER `m_x = new T()` acquired somewhere but with NO
-- release (`delete m_x` / `m_x->drop()`) ANYWHERE in the program leaks for the
-- object's lifetime (the release belongs in the destructor or a cleanup). Whole-
-- program: accumulate acquires + frees across every C++ file, then flag members
-- acquired-but-never-freed. Keyed GLOBALLY by member name = SOUND-CONSERVATIVE on
-- the free side: a name freed in ANY class excludes it (a safe false-negative on a
-- collision, never a false-positive). Hedged (~): OWNERSHIP-TRANSFER is not modeled
-- — a member handed to another object (a setter/ctor arg that takes ownership) is
-- freed by that owner, not this class, so it can be a false positive; the finding
-- is a review candidate, not a definite leak. `m_` member convention (irrlicht/
-- luanti); raw `= new` only (a unique_ptr member is `.reset(new…)`, auto-released).
-- Validated on luanti: recovers BOTH member-leak oracles (m_mapper ebe7b3153,
-- m_minimap_mapblock 88a6b9f52), 6 candidates whole-codebase (56 freed excluded).
local function member_leak_findings(store)
    local acquired, freed = {}, {} -- member name -> {file,line} first acquire / freed-anywhere
    for _, n in ipairs(store.data.nodes) do
        if n.kind == 'module' and n.file and LEAK_CPP_EXT[(n.file:match('%.([%w]+)$') or ''):lower()] then
            local lines = store.content({ file = n.file })
            if lines then
                local src = table.concat(lines, '\n')
                -- (the tree extraction read: repaired under the graph's packs, CART-0441)
                local parser = require('cartograph.providers.treesitter').repaired_parser(src, 'cpp', store.data and store.data.packs)
                if parser then
                    local root = parser:parse()[1]:root()
                    local function txt(t) return vim.treesitter.get_node_text(t, src) end
                    local function walk(t)
                        local ty = t:type()
                        if ty == 'assignment_expression' then
                            local l, r = t:field('left')[1], t:field('right')[1]
                            if l and r and r:type() == 'new_expression' then
                                -- a member LHS: bare `m_x` or `this->m_x`
                                local nm = txt(l):match('^m_[%w_]+$') or txt(l):match('->%s*(m_[%w_]+)$')
                                if nm and not acquired[nm] then
                                    acquired[nm] = { file = n.file, line = (select(1, t:range())) + 1 }
                                end
                            end
                        elseif ty == 'delete_expression' then
                            local nm = txt(t):match('m_[%w_]+'); if nm then freed[nm] = true end
                        elseif ty == 'call_expression' then
                            local f = t:field('function')[1]
                            if f and f:type() == 'field_expression' then
                                local base = f:field('argument')[1]
                                local mem = txt(f:field('field')[1])
                                if base and (mem == 'drop' or mem == 'remove') then
                                    local nm = txt(base):match('^m_[%w_]+$')
                                    if nm then freed[nm] = true end
                                end
                            end
                        end
                        for _, c in tsutil.inext, t, -1 do walk(c) end
                    end
                    walk(root)
                end
            end
        end
    end
    local out = {}
    for m, a in pairs(acquired) do
        if not freed[m] then
            out[#out + 1] = { file = store.abs(a.file), line = a.line,
                message = ("possible member leak (~): '%s' is assigned `new` here but never released (`delete`/`->drop()`) anywhere — a class-lifetime leak unless ownership transfers to another object"):format(m) }
        end
    end
    table.sort(out, function (x, y) return (x.file .. x.line) < (y.file .. y.line) end)
    return out
end

-- Null dereference — the reverse-guards_over reading ([[cartograph-nil-flow]] N1,
-- [[cartograph-luanti-corpus]] oracle). A deref `p->x` whose base was assigned from
-- a NULLABLE-returning call (`p = m->getBlockNoCreateNoEx(...)`) and is NOT narrowed
-- non-nil by a dominating guard (`if(p)` / `if(!p) return|continue` / `assert(p)`)
-- can crash. The nullness seed is PER-DEF (nilflow tracks the last assignment in tree
-- order), so a `p` param — which has no nullable-return def — never fires: the fix for
-- the name-global seed that gave 50:1 FP in the probe. Hedged (~): the nullable-return
-- set is a name heuristic and tree-order tracking isn't branch-merge precise. Validated
-- on the luanti environment.cpp oracle (fix 67997af67): flags the unguarded emergeBlock
-- deref, 0 FP across the file (params, if(block), assert, `if(!block) continue` all excl).
local function null_deref_findings(store)
    local nilflow = require 'cartograph.nilflow'
    local files, out, seen = {}, {}, {}
    for _, n in ipairs(store.data.nodes) do
        if n.kind == 'module' and n.file and LEAK_CPP_EXT[(n.file:match('%.([%w]+)$') or ''):lower()] then
            files[n.file] = true
        end
    end
    for file in pairs(files) do
        local lines = store.content({ file = file })
        if lines then
            for _, d in ipairs(nilflow.null_derefs(table.concat(lines, '\n'), { packs = store.data and store.data.packs })) do
                local k = file .. '\31' .. (d.fn or '') .. '\31' .. d.var -- one finding per (fn,var)
                if not seen[k] then
                    seen[k] = true
                    out[#out + 1] = { file = store.abs(file), line = d.line,
                        message = ("possible null dereference (~): '%s' was assigned from a nullable-returning call and is dereferenced here with no null-guard (`if`/`assert`) — can crash if the call returned null")
                            :format(d.var) }
                end
            end
        end
    end
    return out
end

-- ── DISPOSITION: what a finding CLAIMS, declared per rule (CART-0192/0225) ───
-- User design ([[greenspun-is-suggestive]]): "The greenspun analyzer is supposed to
-- be suggestive, not authoritative. User would make it authoritative by supplying it
-- with a template." That distinction existed only in the user's head; nothing in this
-- registry recorded it, so every count read alike — and the plan to RATCHET all of
-- them would have made suggestions authoritative.
--
-- WHY A RATCHET NEEDS THIS. A ratchet says "this count may not rise". That is right
-- for a defect-by-construction and WRONG for a proposal: a suggestive rule finds MORE
-- when a language's expressions become visible for the first time. Measured — adding
-- java `field_access` doubled registry-audit 6->12 (expr.lua:80-95). Under a uniform
-- ratchet, improving grammar coverage would break the fence and the cheapest way to
-- stay green would be to keep languages OPAQUE. Worst possible incentive for a
-- polyglot tool.
--
--   authoritative  a finding is a DEFECT BY CONSTRUCTION. Ratchetable.
--   suggestive     a PROPOSAL. Needs a human, or a user-supplied template, to become
--                  a verdict. Track the trend; never gate.
--   calibration    the count is dominated by a known calibration question, so pinning
--                  it would pin the miscalibration. Triage first (CART-0193/0196).
--   annotation     not a defect at all — it LABELS structure for readers and views.
--                  Ratcheting it would be meaningless.
--
-- THE BAR FOR `authoritative` IS POSITIVE JUSTIFICATION, not absence of doubt — the
-- same discipline as profile.env_usable. Default to `suggestive`: mis-marking a real
-- defect rule as suggestive loses a gate we could have had (a miss, fixable by
-- triage), while mis-marking a proposal as authoritative fails builds for doing the
-- right thing. Those costs are not symmetric.
-- tests/lint_spec.lua fails if any rule omits this field, so a new rule cannot ship
-- without someone deciding.
M.DISPOSITIONS = { authoritative = true, suggestive = true, calibration = true,
    annotation = true }

-- ── QUANTIFIER: WHICH WAY THE EVIDENCE RUNS, declared per rule (CART-0513) ───
-- The second per-rule declaration, living here because it answers the sibling
-- question: `disposition` says how much a finding is WORTH, `quantifier` says what
-- shape of claim it IS. [[cartograph-witness-and-promise]]
--
--   witness   the finding asserts that something EXISTS — a cycle, a raw seam
--             read, a taint path, a clone. One sighting is the whole claim, and
--             more sightings add nothing to any one of them.
--   promise   the finding asserts an ABSENCE — no caller, no release, no
--             registration, no guard. Refutable by one counterexample and
--             confirmable never.
--
-- ★★ WHY IT IS WORTH DECLARING: IT DECIDES WHETHER THE RULE MAY BE SCOPED.
-- Running an analysis over a SUBSET of the graph needs a policy for evidence
-- outside the boundary, and which policies are legal is not a preference —
--   a WITNESS rule may be CLIPPED (pretend the outside is absent). It then
--   under-reports, which is the safe direction and costs nothing but recall.
--   a PROMISE rule may NOT. Clipping it FABRICATES: absence inside the scope
--   reads as absence everywhere, so a function whose only caller is out of scope
--   becomes "dead" and a var whose only writer is out of scope becomes `const`.
--   It must HEDGE (look outside, mark any finding whose support crosses) or emit
--   its premises as demands.
-- So `M.policies` below is DERIVED from this field and never declared: n + m
-- declarations, not an n×m matrix ([[cartograph-scope-boundaries]]).
--
-- ★ AND IT IS NOT THE SAME AXIS AS `disposition`, however much the two rhyme.
-- All four combinations are populated, and here is one of each so nobody collapses
-- them: silent-drop is authoritative+witness · dead-confined authoritative+promise
-- · sql suggestive+witness · dead-function suggestive+promise.
--
-- CLASSIFY FROM WHAT A FINDING ASSERTS, NEVER FROM THE RULE'S NAME. Read the
-- message it emits: "never read", "no callers", "names no handler", "without a
-- release", "with no null-guard" are all promises however the rule is titled, and
-- `null-deref` reads like a sighting until you notice its message is about a
-- MISSING guard. Where a rule emits both shapes — route-audit reports "never
-- registered" (promise) beside "registered in more than one place" (witness) —
-- declare the STRICTER one. A wrong `promise` costs recall under scoping; a wrong
-- `witness` licenses a clip that fabricates, and those are not symmetric.
M.QUANTIFIERS = { witness = true, promise = true }

-- ── THE DENOMINATOR: what a promise had to search (CART-0512) ────────────────
-- The witness/promise split is sound but COARSE, and the coarseness had a visible
-- cost: at a FUNCTION, `:CartographLint!` refused null-deref, resource-leak,
-- member-leak and annotation-mismatch -- the four rules whose whole question is
-- about that function -- while permitting require-cycle, layering, clone and
-- greenspun, which are corpus-shaped and near-meaningless there. The scoped lint
-- declined everything local and allowed everything global.
--
-- The fix is one step finer: a promise is clip-legal when THE CUT CONTAINS ITS
-- DENOMINATOR. So each promise rule declares what it had to search.
--
-- ★ READ FROM THE IMPLEMENTATION, NOT THE MESSAGE, and that changed three answers
-- from what the ticket guessed. member-leak SAYS "never released anywhere" and
-- iterates MODULE nodes -- its denominator is the FILE, not the class. null-deref
-- reads like an intra-function guard search and also iterates module nodes: FILE.
-- resource-leak really is per-function (it walks one fn's rows). And the nicest
-- one: dead-confined's denominator is the FILE, because its premises ARE
-- file-locality -- exported == false, escapes == false, the name occurs exactly
-- once in its file, a file-keyed shadow test. The most authoritative dead-code
-- rule is clip-legal at file granularity precisely because it proved its own
-- locality first.
M.CLOSED_OVER = { fn = true, file = true, corpus = true }

--- Which CUT GRAINS contain a denominator of each kind. A RELATION, declared, not
--- a numeric ladder: `region` is finer than `fn` and does NOT contain one, so an
--- ordering would get it backwards. An unlisted grain (`set`, `node`, `region`)
--- yields no clip -- conservative, and an under-report is the safe direction.
M.CLOSURE = {
    fn     = { fn = true, file = true },   -- a fn-cut IS one function; a file holds it
    file   = { file = true },
    corpus = {},                            -- nothing but the corpus, and that is not a cut
}

--- Which boundary policies may this rule run under? DERIVED, never declared.
--- @param grain string|nil  the CUT's granularity; nil = ask conservatively
--- @return table { clip = bool, hedge = true, refuse = true }
function M.policies(rule, grain)
    local t = type(rule) == 'table'
    local q = t and rule.quantifier or rule
    -- hedge and refuse are always legal: looking outside and marking, or
    -- declining, cannot turn a true finding false. Only CLIP is gated.
    if q == 'witness' then return { clip = true, hedge = true, refuse = true } end
    -- a promise clips only when the cut demonstrably holds everything it searched
    local co = t and rule.closed_over
    local ok = (grain and co and M.CLOSURE[co] and M.CLOSURE[co][grain]) == true
    return { clip = ok, hedge = true, refuse = true }
end

--- The rules a cut of this GRAIN may clip. Without a grain, the conservative
--- answer: the witness rules only.
function M.clippable(grain)
    local out = {}
    for _, r in ipairs((M.all_rules())) do
        if M.policies(r, grain).clip then out[#out + 1] = r.name end
    end
    table.sort(out)
    return out
end

-- ── WHO INVOKES lint.run, AND WITH WHAT SCOPE (CART-0513) ────────────────────
-- ★ EVERY ROW SAYS `corpus`, AND THAT IS THE FINDING. Scope is part of the call
-- convention, not a mode — but `M.run` has never taken one, so every entry point
-- gets the whole store by omission. A table where every row reads the same makes
-- "corpus" visible as an omission rather than a decision, and the test below fails
-- when a NEW caller ships without declaring what it supplies.
--
-- `natural` is what the entry point could supply from its own context, and is
-- documentation until step 3 wires it — not a promise that it will.
--
-- NOTE THE ROW THAT LOOKS LIKE A SCOPE AND IS NOT: annotcensus and guards pass
-- `opts.only`, which filters WHICH RULES RUN, never what they run OVER. That is
-- exactly the confusion this design dissolves — a rule filter is not a scope.
M.ENTRY_POINTS = {
    { at = 'lua/cartograph/lsp.lua',            supplies = 'corpus',
      natural = 'the open buffer, or the workspace folder' },
    { at = 'lua/cartograph/dogfood.lua',        supplies = 'corpus',
      natural = 'corpus — correct already: it is a whole-tree dashboard' },
    -- ★ THE ONE ROW THAT NO LONGER SAYS `corpus` (CART-0514). `:CartographLint!`
    -- cuts at the browser's current frame — `scope.of_frame` reads
    -- symbols.view.level plus the key the altitudes registry declares, which is
    -- the same view table the pane navigates with. The plain command still
    -- supplies the corpus, so nothing changed for anyone who did not ask.
    { at = 'lua/cartograph/commands/lint.lua',  supplies = 'corpus | frame',
      natural = "the browser's current frame subject — WIRED" },
    -- the AGENT surface (T3, CART-0144). It passes `only` (a RULE filter) and,
    -- when the caller named a file, filters the FINDINGS after the run. That is a
    -- display slice, NOT a cut: every rule still searched the corpus it declares,
    -- so no promise rule is clipped and "no findings in x.lua" stays corpus-closed.
    { at = 'lua/cartograph/agent.lua',          supplies = 'corpus',
      natural = 'corpus; a `file` argument filters the OUTPUT, it does not scope the run' },
    -- the lint REGRESSION GATE (CART-1561): every finding over a tree as join rows, two trees compared
    { at = 'tools/experiments/instruments/lintrows.lua', supplies = 'corpus',
      natural = 'corpus — a whole-tree comparison, by design' },
    { at = 'tools/annotcensus.lua',             supplies = 'corpus',
      natural = 'corpus; passes `only`, a RULE filter and not a scope' },
    { at = 'tools/guards.lua',                  supplies = 'corpus',
      natural = 'corpus; passes `only`, a RULE filter and not a scope' },
    { at = 'tools/matrix.lua',                  supplies = 'corpus',
      natural = 'corpus — one row per corpus is the whole point' },
}

-- ── DEAD BY CONSTRUCTION (CART-0249) ─────────────────────────────────────────────
-- dead-function below is SUGGESTIVE for a stated reason: "an entry point, an export, or a
-- dynamically dispatched target reads as dead". For a FILE-LOCAL the confinement fact closes
-- every one of those doors, because each is a VALUE POSITION and that is exactly what
-- `escapes` records (CART-0230):
--     put in a dispatch table   -> a value position -> escapes = true
--     passed as a callback      -> a value position -> escapes = true
--     fetched from another file -> impossible: the name is local AND never escaped
-- So with three premises, "no callers" stops being a proposal:
--   1. exported == false     the SOURCE says file-local (spec.exported_def), not a heuristic
--   2. escapes == false      never read in a value position in its own file
--   3. not refusal-shadowed  no refused call in that file could be this function
--
-- PREMISE 3 IS LOAD-BEARING AND WAS MEASURED, not guessed: without it our own tree reports
-- 149 and 137 are FALSE — every one a `walk` / `visit` / `seq` / `rec`, the same-named nested
-- helper idiom, two per file, so `walk(root)` is refused as ambiguous-WITHIN-file and its
-- target reads as callerless. Refusal victims, not dead code. A refused call already carries
-- its candidates ("refusals are places"), so this is a lookup, not new analysis.
--
-- MEASURED with all three: self 12 · factorio 11 · desynced 0 (that codebase puts everything
-- in tables, so everything escapes — the right answer for it) · lua/ alone 0, which is why
-- this can be AUTHORITATIVE without the dogfood fence going red on day one.
-- Hand-verified: a fixture literally named `genuinely_dead`; `edge_at` in tests/flow_spec.lua
-- (one occurrence, its own def); factorio's `mili`/`rock`/`spac`/`deep`, one occurrence each
-- while siblings `auto`/`logi`/`chem` have four call sites.
--
-- NOT CLAIMED: anything about exported functions, anything where `escapes` is nil (a language
-- whose spec declares no escape_names — lua only, today), and nothing about `load()`/_G
-- tricks, which cannot reach a local without a value position anyway.
--
-- ⚠ PREMISE 3 HAS A THIRD SET, AND WITHOUT IT THE OTHER TWO ARE A LIE AT SCALE
-- (CART-0670). A refusal keeps at most EIGHT candidate ids and records the true
-- count as `n`. The id set below is therefore a SAMPLE, so on any name with nine
-- or more definitions the ninth onward cast no shadow, every other premise holds,
-- and a LIVE function is reported dead — with which definitions get that verdict
-- decided by the candidate list's emission order, i.e. by filename. Measured on an
-- 8k-file Java monorepo: 25,559 truncated refusals, 525 names, and 11 of 19 live
-- implementations of one interface method reported callerless.
--
-- The elided tail cannot be enumerated — it was never kept — so the only sound
-- reading of `n > #cands` is "a candidate you cannot see may be this one", and the
-- only thing left to match on is the CALLEE NAME. That is weaker than the id set
-- and MUST stay a separate set, because it is repo-wide where the other two are
-- not: `by_name` asks whether a refused call IN THIS FILE spelled the name;
-- `by_trunc` asks whether ANY refusal anywhere kept less than it saw of a list
-- this name could be in. Keying it on the name and not on the mere existence of
-- truncation is what stops it from becoming "nothing is ever dead".
--
-- DO NOT FIX THIS BY RAISING THE CAP. Any finite window fails at window+1, and the
-- cap is load-bearing elsewhere (a refusal record is stored per call site).
local function refusal_shadow(data)
    local by_id, by_name, by_trunc = {}, {}, {}
    local cv = callview.of(data)
    for i = 1, cv.n do
        local r = cv.get(i, 'refused')
        if r then
            for _, cand in ipairs((type(r) == 'table' and r.cands) or {}) do
                by_id[type(cand) == 'table' and cand.id or cand] = true
            end
            local callee, f = cv.get(i, 'callee'), cv.get(i, 'file')
            if callee and f then by_name[f .. '\31' .. tostring(callee)] = true end
            if callee and tsutil.truncated(r) then
                by_trunc[tostring(callee)] = true
            end
        end
    end
    return by_id, by_name, by_trunc
end

--- is `n` provably dead? (false = not provable, so the suggestive rule keeps it)
--- `xmlh` = manifest-referenced handlers (WoW .toc / XML): the ENGINE dispatches those by
--- name from outside the lua source entirely, so they are file-local, never a value in lua,
--- and callerless while being perfectly alive. Confinement cannot see a reference that is not
--- in the lua at all — the same alibi the suggestive rule already respects, and without it
--- this rule would be authoritative AND WRONG on exactly the corpus with the most addons.
--- THE INHERITANCE-CONTRACT ALIBI (CART-0674). A method that implements a declared
--- interface member, or overrides one its superclass declares, is reached through the
--- SUPERTYPE: a caller holding a `Validator` writes `v.check()`, the name graph binds
--- that to `Validator::check`, and the implementation gets ZERO callers while being the
--- only thing that can run. On an 8k-file Spring monorepo 91 of 164 surviving false
--- `absent` verdicts sat on exactly this — 68 literally `@Override` — which makes it a
--- SECOND, INDEPENDENT route to a false deletion licence beside the truncated candidate
--- list (CART-0670), reachable at any candidate count.
---
--- The premise is keyed on THIS CLASS'S OWN clause resolved to a DECLARED MEMBER, never
--- on "some supertype in the corpus declares this name" — the negative fixture pins all
--- four ways that could go wrong: same name WRONG ARITY stays dead, a private member in
--- no contract stays dead, a look-alike in a class that implements nothing stays dead,
--- and a MARKER interface (`Serializable` declares no members) alibis nothing.
---
--- ARITY, not signature, is the discriminator, and it is deliberately the weak one: the
--- graph has no types, and over-inclusion only makes us DECLINE to claim death, which is
--- the safe direction (same argument the occurs_once premise above makes). The tier is
--- `matched` for that reason and not `proven`.
---
--- ⚠ SIMPLE NAMES. `implements`/`extends` rows carry a bare class name, so two classes
--- spelled alike in different packages share an entry and can mint an alibi for each
--- other. Same limitation the rest of the java front-end carries, and it errs toward
--- declining a deletion.
---
--- LANGUAGE-NEUTRAL BY CONSTRUCTION: it reads whatever `super_query`/`iface_query` the
--- spec declared and is simply inert where none is (measured: 0 hits on 39,748 wow lua
--- methods, 0 on cartograph's own lua, 13 on grocy php, 1,436 on elasticsearch libs).
---
--- ★ AND THE REVERSE (CART-0714): a SUPERTYPE member is kept alive BY ITS IMPLEMENTORS. Deleting
--- `Validator::check` breaks every `@Override public void check(String)` beneath it, even when nothing calls it
--- through the interface — the same two maps read downward (an inverted `sup`). Measured upstream on cni-cross:
--- 1,013 of 4,435 surviving dead-function findings were interface members with an in-corpus implementor. The
--- guards mirror the forward ones: a member with NO implementor stays dead (the discrimination — "an interface
--- member is never dead" would pass trivially and destroy the surface), an implementor of a DIFFERENT ARITY is
--- not an implementor, and an implementor OUTSIDE the corpus cannot be seen, so it alibis nothing (the member
--- stays reported; the honest verdict there is frontier, which this rule does not claim either way).
--- ⚠ WHAT IT DOES NOT MEASURE: a member AND all its implementors with zero callers are a dead FAMILY; each alibis
--- the other here. The rule answers "may I delete THIS node alone", not "is the family used".
---
--- ★ AND ERLANG'S CONTRACT (CART-1117): `-behaviour(B)` obliges a module to define B's callbacks, and B's
--- engine (gen_mod, gen_server's loop) invokes them through a VARIABLE module — no name graph binds that
--- call. Measured on ejabberd: 1258 of 3313 dead-function findings (38%) named such a callback. Same premise
--- shape as the java one (a declaration the caller binds to, NAME + ARITY, tier `matched`), so it lives in
--- this ONE predicate and all three consumers see it or none does. The erlang half (the parser read of
--- -behaviour / -callback, the producer choice) is cartograph.erlbehaviour; it is asked only of `.erl` nodes,
--- so no other language pays a read. Its guards: a same-named function of a different ARITY stays dead, a
--- module that does not DECLARE the behaviour gets nothing, and an OPTIONAL callback that is defined is
--- still a callback.
local function contract_alibi(store)
    local data = store.data
    local beh = require('cartograph.erlbehaviour').contract(store.files,
        function (f)
            local l = store.content({ file = f })
            return l and table.concat(l, '\n') or nil
        end,
        -- the runtime's behaviours come from the DISTILLED artifact (tools/erldistill.lua), never a name table;
        -- a SCOPED setting may restrict them to OTP's own applications — the split is derived too (the artifact's
        -- per-behaviour `otp`, from the runtime's installed_application_versions), only the choice is configured
        function ()
            local A = require('cartograph.spec.profile').load('otp-api')
            local want = require('cartograph.config').for_root(store.data and store.data.root, 'behaviour_suppliers')
            if A and want == 'otp' and A.behaviours then
                local kept = {}
                for m, b in pairs(A.behaviours) do if b.otp then kept[m] = b end end
                A = setmetatable({ behaviours = kept }, { __index = A })
            end
            return A
        end)
    local sup, sub, mem = {}, {}, {}
    local function add(child, kind, name)
        if not (child and name) then return end
        local l = sup[child]; if not l then l = {}; sup[child] = l end
        l[#l + 1] = { kind = kind, name = name }
        local d = sub[name]; if not d then d = {}; sub[name] = d end
        d[#d + 1] = { kind = kind, name = child }
    end
    for _, r in ipairs(data.implements or {}) do
        if r.child ~= r.iface and not r.ext then add(r.child, 'implements', r.iface) end -- (CART-2080 / CART-2079)
    end
    for _, r in ipairs(data.extends or {}) do
        if r.child ~= r.parent and not r.ext then add(r.child, 'extends', r.parent) end -- (CART-2080 / CART-2079)
    end
    for _, n in ipairs(data.nodes) do
        if n.kind == 'function' or n.kind == 'method' then
            local c, m = (n.name or ''):match('^(.*)::([^:]+)$')
            if c then
                local t = mem[c]; if not t then t = {}; mem[c] = t end
                local k = t[m]; if not k then k = {}; t[m] = k end
                k[#(n.params or {})] = n -- arity → the declaring node
            end
        end
    end
    return function (n)
        local cls, m = (n.name or ''):match('^(.*)::([^:]+)$')
        -- no `Class::member` shape: the only contract left to ask is a behaviour's (inert off `.erl`)
        if not cls then return beh(n) end
        local ar = #(n.params or {})
        -- breadth-first over the supertype chain (a class may reach its contract
        -- through an abstract base), visited-guarded because a corpus can spell a
        -- cycle even when the language cannot, and depth-bounded so a pathological
        -- one costs nothing.
        local seen, q, depth = { [cls] = true }, { cls }, 0
        while #q > 0 and depth < 12 do
            local nq = {}
            for _, c in ipairs(q) do
                for _, sp in ipairs(sup[c] or {}) do
                    if not seen[sp.name] then
                        seen[sp.name] = true
                        local hit = mem[sp.name] and mem[sp.name][m] and mem[sp.name][m][ar]
                        if hit and hit.id ~= n.id then
                            return { via = sp.kind, supertype = sp.name,
                                member = hit.name, file = hit.file, arity = ar }
                        end
                        nq[#nq + 1] = sp.name
                    end
                end
            end
            q = nq; depth = depth + 1
        end
        -- the REVERSE: down the subtype chain, to an in-corpus class that defines this member at this arity
        seen, q, depth = { [cls] = true }, { cls }, 0
        while #q > 0 and depth < 12 do
            local nq = {}
            for _, c in ipairs(q) do
                for _, sb in ipairs(sub[c] or {}) do
                    if not seen[sb.name] then
                        seen[sb.name] = true
                        local hit = mem[sb.name] and mem[sb.name][m] and mem[sb.name][m][ar]
                        if hit and hit.id ~= n.id then
                            return { via = sb.kind == 'extends' and 'overridden-by' or 'implemented-by',
                                subtype = sb.name, member = hit.name, file = hit.file, arity = ar, reverse = true }
                        end
                        nq[#nq + 1] = sb.name
                    end
                end
            end
            q = nq; depth = depth + 1
        end
        return nil
    end
end

-- CART-0703. `cbarg` (referenced as DATA — a callback arg, a table-field def)
-- and `registered` (a framework INVOKES this — an annotation/decorator) used to
-- be one flag. They were split because only the first may gate RESOLUTION.
-- LIVENESS wants both: either one means a caller exists that the call graph
-- cannot see. Stated once here so the three premise sites cannot drift apart —
-- CART-0674 is what it costs when two of them disagree.
-- CART-0722 adds a third: `regfrom` is the OBSERVED half of `registered` — a
-- file in THIS corpus reads an annotation on this def by reflection and invokes
-- reflectively. It rides its own field because it is DERIVED at ingest and
-- recomputed there, while `registered` is minted at extract from a supplied
-- list; keeping the producers apart is what CART-0703 bought.
local function reached_from_outside(n) return n.cbarg or n.registered or n.regfrom end

local function provably_dead(n, band, shadow_id, shadow_name, shadow_trunc, xmlh, occurs_once, contract)
    if n.exported ~= false or n.escapes ~= false then return false end
    if not (n.kind == 'function' or n.kind == 'method') then return false end
    if n.decl or reached_from_outside(n) or n.entry or metamethod(n) then return false end
    if xmlh and xmlh[n.name] then return false end
    -- the inheritance contract: reached through a supertype, so the call graph
    -- attributes the caller to the DECLARATION and this node reads callerless
    if contract and contract(n) then return false end
    -- PREMISE 4, and a false positive on wow is what demanded it: the name must occur EXACTLY
    -- ONCE in its file — at its own definition. A CALL GRAPH CANNOT CLOSE THIS HOLE BY
    -- ITSELF, because a construct the extractor does not model produces no call record at all,
    -- so premise 3 (a refused call) has nothing to see. Swatter.lua's `keyPairs` is called by
    -- `for addon, reg in keyPairs(addons) do` — a generic-for header, which is the LARGEST `?`
    -- class we have (19036 on wow, CART-0233), so the lint called a live function dead.
    -- An occurrence count subsumes the escape test for this purpose and covers every
    -- unmodelled construct at once; extra matches (a comment, a string) only ever make us
    -- DECLINE to claim death, which is the safe direction.
    if not occurs_once(n) then return false end
    local tl = n.name and (n.name:match('([%w_]+)$') or n.name)
    if shadow_id[n.id] or (tl and n.file and shadow_name[n.file .. '\31' .. tl])
        or (tl and shadow_trunc and shadow_trunc[tl]) then
        return false
    end
    return band:n_callers(n.id) == 0 and band:n_registrants(n.id) == 0
end

--- does this local's name appear ONCE in its file (its own definition)? Text-level on
--- purpose: the question is whether ANY construct mentions it, including ones the extractor
--- does not model. Word-bounded so `iterate_over` is not matched by `find_iterate_over`.
local function occurs_once_in_file(store)
    local cache = {}
    return function (n)
        local tl = n.name and (n.name:match('([%w_]+)$') or n.name)
        if not tl then return false end
        local lines = cache[n.file]
        if lines == nil then
            lines = store.content({ file = n.file }) or false
            cache[n.file] = lines
        end
        if not lines then return false end -- unreadable: claim nothing
        local seen = 0
        for _, l in ipairs(lines) do
            local from = 1
            while true do
                local a, b = l:find(tl, from, true)
                if not a then break end
                local before = a > 1 and l:sub(a - 1, a - 1) or ' '
                local after = l:sub(b + 1, b + 1)
                if not before:match('[%w_]') and not after:match('[%w_]') then
                    seen = seen + 1
                    if seen > 1 then return false end
                end
                from = b + 1
            end
        end
        return seen == 1
    end
end

local function dead_confined_findings(store)
    local out = {}
    local band = store.topo()
    local xmlh = store.toc and store.toc.handlers or {}
    local occurs_once = occurs_once_in_file(store)
    local contract = contract_alibi(store)
    local shadow_id, shadow_name, shadow_trunc = refusal_shadow(store.data)
    for _, n in ipairs(store.data.nodes) do
        if provably_dead(n, band, shadow_id, shadow_name, shadow_trunc, xmlh, occurs_once, contract) then
            out[#out + 1] = { file = store.abspath(n), line = atr.sl(n.range) + 1,
                -- the message states the PROOF, because that is what makes it actionable:
                -- a reader can check it without trusting the analyzer
                message = ("local function '%s' is DEAD: its name appears only at this"
                    .. ' definition, and a local cannot be reached from anywhere else')
                    :format(n.name) }
        end
    end
    return out
end

-- ── THE ALIBI: why is this function NOT dead? (CART-0143) ────────────────────────
--
-- The two rules above answer "is it dead". An agent about to DELETE something needs
-- the OPPOSITE question with its evidence attached, and it needs to tell three empty
-- answers apart: nothing keeps this alive (deleting is safe), something might and a
-- rule declined to say which (ask first), nothing was looked at (nobody knows). Those
-- three render identically today — a caller sees `no callers` and cannot tell which
-- it got, which is this repo's recurring defect landing on its most dangerous verb.
--
-- SAME PREDICATES, NO NEW ANALYSIS. `provably_dead` stays the SOLE authority for
-- "genuinely nothing": this function never reports `absent` where the authoritative
-- lint would not, so the envelope can never license a deletion the lint refuses.
--
-- TWO FACT SHAPES COME BACK and they are not interchangeable
-- ([[cartograph-witness-and-promise]]):
--   alibis    POSITIVE, a WITNESS — something was SEEN that keeps this alive. One is
--             enough; a caller may stop at the first.
--   blockers  NEGATIVE — nothing was seen, AND here is the premise that stops us
--             claiming there is nothing to see. Each names its own `absence` value,
--             so the caller learns WHICH premise failed (CART-0576's rule: a refusal
--             aimed at an agent must name the premise, or it is a wall).
--
-- THE TIER RULE, stated because the ladder was built for a different question.
-- tier.lua ranks HOW A NAME WAS RESOLVED; half the evidence here (a spec visibility
-- verdict, a manifest handler, an `entry` flag, a registration) is not a resolution
-- at all. So an alibi's tier is the WEAKEST rung its evidence supports — under-
-- claiming makes a reader MORE careful about a deletion and over-claiming makes them
-- less — and every alibi carries the evidence itself, so the rung never has to be
-- trusted on its own. No rung is minted here; every name comes from tier.LADDER.

--- The SITES behind a refusal shadow — refusal_shadow's two sets, but carrying WHERE
--- instead of `true`. Same one pass, same keys, so provably_dead reads it unchanged
--- (it only ever tests truthiness, and a site list is truthy). It exists because a
--- refusal that does not say where the candidates are is a WALL to an agent, which is
--- the whole complaint CART-0576 files against the write side.
local function refusal_sites(data)
    local by_id, by_name, by_trunc = {}, {}, {}
    local cv = callview.of(data)
    -- (each candidate's ARITY rides with the site, and the call's ARGUMENT COUNT — the information that shows an arity
    -- refusal is decidable, CART-1385 / F17: "the evidence lists the sites and their candidate counts, but not …")
    local node_of
    local function arity(id)
        if not node_of then
            node_of = {}
            for _, n in ipairs(data.nodes or {}) do node_of[n.id] = n end
        end
        local n = node_of[id]
        if not (n and n.params) then return nil end
        return n.variadic and (#n.params .. '+') or #n.params
    end
    for i = 1, cv.n do
        local r = cv.get(i, 'refused')
        if r then
            local cat = cv.get(i, 'at')
            local kept = #((type(r) == 'table' and r.cands) or {})
            -- BOTH HALVES OR NEITHER (CART-0682). `candidates` was the retained
            -- count and nothing carried the true one, so two verbs answered
            -- 8 and 19 about the SAME refusal and the smaller one was the number
            -- deciding deletability. `candidates_total` is what the refusal saw.
            -- (the WRITTEN argument count. argv is folded at ingest: the columnar store answers through the view, a record
            -- through argv.lua's dual-mode accessors — the view's record path reads the raw table the fold removed. A Lua
            -- `:` call records its receiver as argv[1] (argv.lua's header), which is no written argument)
            local nargs, kind_at
            if data._callstore then
                nargs, kind_at = cv.argn(i), function (j) return cv.aget(i, j, 'k') end
            else
                local A, rec = require('cartograph.argv'), (data.calls or {})[i]
                nargs = rec and A.n(rec) or 0
                kind_at = function (j) local a = A.at(rec, j); return a and a.k end
            end
            local spread = false
            for j = 1, nargs do if kind_at(j) == 'spread' then spread = true end end
            if nargs > 0 and cv.get(i, 'method') then nargs = nargs - 1 end
            local arities
            for _, cand in ipairs((type(r) == 'table' and r.cands) or {}) do
                local a = arity(type(cand) == 'table' and cand.id or cand)
                if a ~= nil then arities = arities or {}; arities[#arities + 1] = a end
            end
            local site = { file = cv.get(i, 'file'), callee = cv.get(i, 'callee'),
                line = cat and (atr.sl(cat) + 1) or nil,
                rule = (type(r) == 'table' and r.rule) or nil,
                candidates = kept,
                candidates_total = (type(r) == 'table' and r.n) or nil,
                truncated = tsutil.truncated(r) or nil,
                argc = (not spread) and nargs or nil, arities = arities }
            for _, cand in ipairs((type(r) == 'table' and r.cands) or {}) do
                local id = type(cand) == 'table' and cand.id or cand
                local l = by_id[id]; if not l then l = {}; by_id[id] = l end
                l[#l + 1] = site
            end
            if site.callee and site.file then
                local k = site.file .. '\31' .. tostring(site.callee)
                local l = by_name[k]; if not l then l = {}; by_name[k] = l end
                l[#l + 1] = site
            end
            if site.callee and site.truncated then
                local k = tostring(site.callee)
                local l = by_trunc[k]; if not l then l = {}; by_trunc[k] = l end
                l[#l + 1] = site
            end
        end
    end
    return by_id, by_name, by_trunc
end

--- Alibi context over a store. Returns `fn(node) -> { alibis, blockers, dead }`:
---   alibis   { { kind, tier, why, evidence } }  positive facts (empty = no alibi)
---   blockers { { kind, absence, why, evidence } } the premises that failed, in the
---            MOST-SPECIFIC-FIRST reporting order (first = the one that decided)
---   dead     provably_dead(node) — true only when EVERY premise holds
--- Pure; builds the shadow/occurrence maps once, like the two rules above.
--- @param store table
--- @return fun(n: table): table
function M.alibi(store)
    local band = store.topo()
    local xmlh = (store.toc and store.toc.handlers) or {}
    local occurs_once = occurs_once_in_file(store)
    local contract = contract_alibi(store)
    local shadow_id, shadow_name, shadow_trunc = refusal_sites(store.data) -- site LISTS, truthy like the boolean sets
    local content = {}
    local has_unparsed -- (nil until asked: does this graph hold a module that never parsed — CART-1394's byte premise)
    -- the lines a name occurs on, for the frontier evidence. Same word-bounded text
    -- test occurs_once_in_file makes — it is reported here, not re-decided.
    local function occurrence_lines(n)
        local tl = n.name and (n.name:match('([%w_]+)$') or n.name)
        if not tl then return nil end
        local lines = content[n.file]
        if lines == nil then
            lines = store.content({ file = n.file }) or false
            content[n.file] = lines
        end
        if not lines then return nil end
        local hits = {}
        for i, l in ipairs(lines) do
            local from = 1
            while true do
                local a, b = l:find(tl, from, true)
                if not a then break end
                local before = a > 1 and l:sub(a - 1, a - 1) or ' '
                if not before:match('[%w_]') and not l:sub(b + 1, b + 1):match('[%w_]') then
                    hits[#hits + 1] = i
                end
                from = b + 1
            end
        end
        return hits
    end

    return function (n)
        local A, B = {}, {}
        local function alibi(kind, t, why, ev)
            A[#A + 1] = { kind = kind, tier = t, why = why, evidence = ev }
        end
        local function blocker(kind, absence, why, ev)
            B[#B + 1] = { kind = kind, absence = absence, why = why, evidence = ev }
        end

        -- ── alibis: everything SEEN that keeps this function alive ──────────────
        local callers = band:callers(n.id)
        if #callers > 0 then
            local ev, best = {}, nil
            for _, from in ipairs(callers) do
                -- a ref edge's tier IS its resolution tier: read it, never re-derive
                local t = band:tier(from, n.id) or 'matched'
                ev[#ev + 1] = { from = from, tier = t,
                    sites = #(store.occurrences(from, n.id) or {}) }
                if not best or (tiers.rank(t) or math.huge) < (tiers.rank(best) or math.huge) then
                    best = t
                end
            end
            alibi('callers', best, ('%d function(s) call it'):format(#callers), ev)
        end
        local regs = band:registrants_detail(n.id)
        if #regs > 0 then
            local ev = {}
            for _, r in ipairs(regs) do ev[#ev + 1] = { from = r.from } end
            -- a reg edge carries NO tier flags, so there is nothing to read: the
            -- weakest rung consistent with "a name was matched to this def" is the
            -- honest report, and the site list is the checkable part.
            alibi('registrants', 'inferred',
                ('registered by %d site(s) — a dispatch table keeps it alive'):format(#regs), ev)
        end
        if reached_from_outside(n) then
            -- the OBSERVED premise is named first and carries its witness: it
            -- is the one of the three a reader can go and check, and saying
            -- WHERE a premise came from is the whole of R10 / CART-0702
            alibi('callback-arg', 'matched',
                n.regfrom
                    and ('an annotation on it is read by reflection in %s, which invokes reflectively: that file is the registrar')
                        :format(n.regfrom)
                or n.registered
                    and 'registered by an annotation / attribute ON the definition: a framework invokes it'
                    or 'referenced as data (a callback argument, a dispatch-table field), so a caller exists outside the call graph',
                n.regfrom and { file = n.regfrom } or nil)
        end
        local ct = contract(n)
        if ct and ct.via == 'behaviour' then
            -- the EVIDENCE is the pair a reader can open: the module's -behaviour line, and the callback
            -- declaration it obliges (a -callback in the tree, or the runtime's behaviour_info, by app)
            alibi('behaviour-callback', 'matched',
                ('a callback of -behaviour(%s)%s: %s invokes it through a variable module, which no call graph binds%s')
                    :format(ct.behaviour, ct.macro and (' (via ?' .. ct.macro .. ')') or '',
                        ct.behaviour, ct.optional and ' (an optional callback, defined here)' or ''),
                { behaviour = ct.behaviour, macro = ct.macro, define_line = ct.define_line,
                  file = ct.behaviour_file, line = ct.behaviour_line,
                  producer = ct.producer, callback = ct.callback, arity = ct.arity, optional = ct.optional,
                  callback_file = ct.callback_file, callback_line = ct.callback_line,
                  app = ct.app, release = ct.release, otp = ct.otp })
        elseif ct and ct.reverse then
            -- the reverse: the EVIDENCE is the implementor a deletion would break
            alibi('inheritance-contract', 'matched',
                ('%s %s: deleting this declaration breaks that member (a compile error under @Override)')
                    :format(ct.via == 'overridden-by' and 'overridden by' or 'implemented by', ct.subtype),
                { via = ct.via, subtype = ct.subtype, member = ct.member, file = ct.file, arity = ct.arity })
        elseif ct then
            -- the EVIDENCE is the offending pair — the supertype declaration a reader
            -- can open — not a sentence about inheritance
            alibi('inheritance-contract', 'matched',
                ('%s a supertype member: a caller reaching it through %s binds to the declaration, not to this body')
                    :format(ct.via == 'extends' and 'overrides' or 'implements', ct.supertype),
                { via = ct.via, supertype = ct.supertype,
                  member = ct.member, file = ct.file, arity = ct.arity })
        end
        if n.entry then
            alibi('entry-point', 'proven', 'the manifest/spec declares it an entry point', nil)
        end
        if xmlh[n.name] then
            alibi('manifest-handler', 'proven',
                'named as a handler in the project manifest — the engine dispatches it from outside the source',
                { handler = n.name })
        end
        if n.decl then
            alibi('declaration', 'proven', 'a prototype/declaration, not a body — there is nothing to delete here', nil)
        end
        if n.exported == true then
            alibi('exported', 'proven', "the source declares it public (spec visibility verdict)", nil)
        elseif n.exported == nil and exported(n) then
            -- no spec verdict: this is the NAME heuristic (a dot, or a method), which
            -- is a guess about visibility and is reported as one
            alibi('exported', 'inferred',
                'no visibility verdict for this language — the name shape (dotted / method) reads as public surface', nil)
        end
        if metamethod(n) then
            alibi('metamethod', 'inferred',
                'the name matches the metamethod shape (__*) — invoked through a metatable, never by name', nil)
        end

        -- ── blockers: why an EMPTY alibi list may still not mean "nothing" ──────
        -- ORDER IS A REPORTING PRECEDENCE, NOT provably_dead's PREMISE ORDER, and
        -- that distinction was measured rather than reasoned (CART-0143). The
        -- premises are not independent: a refusal shadow means a call site SPELLED
        -- this name, so `name-occurs-again` is true whenever `refusal-shadow` is.
        -- Ordered by premise, the specific finding ("candidates existed and a rule
        -- declined — here they are") is therefore ALWAYS masked by the generic one
        -- ("the name appears somewhere else"), and `refused` becomes an absence
        -- value nothing can ever report. provably_dead only needs a boolean, so any
        -- order does for it; a REPORT needs the most specific evidence first.
        -- The FIRST blocker decides the absence; the rest are still returned, so a
        -- caller that discharges one premise learns at once what waits behind it.
        if n.unparsed then
            blocker('unparsed', 'frontier',
                'the source never parsed — it was landed by text search, so nothing in this file was analysed', nil)
        end
        if not (n.kind == 'function' or n.kind == 'method') then
            blocker('not-a-function', 'unavailable',
                ('alibi answers "why is this not dead" for functions; this node is a %s'):format(tostring(n.kind)), nil)
        end
        local tl = n.name and (n.name:match('([%w_]+)$') or n.name)
        local by_id = shadow_id[n.id]
        local by_name = tl and n.file and shadow_name[n.file .. '\31' .. tl]
        local by_trunc = tl and shadow_trunc and shadow_trunc[tl]
        if by_id or by_name or by_trunc then
            -- REFUSALS ARE PLACES: name the sites, not just the fact. THREE routes,
            -- kept apart because they are three different strengths of evidence and
            -- a reader must not be told they were the same:
            --   candidate-list  a refusal listed THIS def among its candidates
            --   name-in-file    a refusal in THIS FILE spelled the name and recorded
            --                   no candidate list to check (five of the eight refusal
            --                   rules carry none) — a weaker link
            --   truncated-tail  a refusal ANYWHERE kept fewer candidates than it saw,
            --                   for a call spelling this name. The elided tail was
            --                   never stored, so this cannot be checked against ids —
            --                   which is exactly why it must block: an unseeable
            --                   candidate may be this one. (CART-0670: without it a
            --                   name with 9+ definitions was handed `absent`.)
            -- ⚠ THE FIRST TWO ARE FILE-SCOPED AND THE THIRD IS NOT, so the `why`
            -- states the scope PER ROUTE rather than claiming one for all three.
            -- ★ ONE ROW PER CALL SITE (CART-0579). A refused call commonly matches BOTH file-scoped routes, and each
            -- route appended its own row: two sites read as "4 site(s)" — a fabricated count on the agent-facing
            -- evidence, invisible to a reader who cannot see the lines repeat. refusal_sites hands every route the SAME
            -- site record for one call, so identity is the key; `matched` stays the strongest route that found it
            -- (candidate-list, then name-in-file, then truncated-tail) and `ways` keeps EVERY route — that a site
            -- matched two ways is real information the de-dup must not destroy.
            local sites, row_of = {}, {}
            local function add(list, matched)
                for _, s in ipairs(list or {}) do
                    local row = row_of[s]
                    if row then
                        row.ways[#row.ways + 1] = matched
                    else
                        row = { file = s.file, line = s.line, callee = s.callee,
                            rule = s.rule, candidates = s.candidates,
                            candidates_total = s.candidates_total, truncated = s.truncated,
                            argc = s.argc, arities = s.arities, -- (CART-1385: is the refusal decidable by arity?)
                            matched = matched, ways = { matched } }
                        row_of[s] = row
                        sites[#sites + 1] = row
                    end
                end
            end
            add(by_id, 'candidate-list')
            add(by_name, 'name-in-file')
            add(by_trunc, 'truncated-tail')
            local why
            if by_id or by_name then
                why = ('a REFUSED call in this file could be this function — candidates existed at %d site(s) and a rule declined to pick')
                    :format(#sites)
            else
                local n_seen, n_kept = 0, 0
                for _, s in ipairs(by_trunc) do
                    n_seen = math.max(n_seen, s.candidates_total or 0)
                    n_kept = math.max(n_kept, s.candidates or 0)
                end
                why = ('a REFUSED call spelling this name kept only %d of the %d candidates it saw, and the rest were never stored — this function may be one of them')
                    :format(n_kept, n_seen)
            end
            blocker('refusal-shadow', 'refused', why,
                { by_candidate_list = by_id ~= nil, by_name_in_file = by_name ~= nil,
                  by_truncated_tail = by_trunc ~= nil, sites = sites })
        end
        if n.escapes == true then
            blocker('escapes', 'frontier',
                'the name is read in a VALUE position in its own file — it can reach a dispatch table, a callback or another file without a call record',
                nil)
        end
        if not occurs_once(n) then
            local hits = occurrence_lines(n)
            if hits == nil then
                blocker('unreadable', 'frontier',
                    'the file could not be read, so no occurrence check was possible', nil)
            else
                blocker('name-occurs-again', 'frontier',
                    ('the name occurs %d times in this file, not only at its definition — a construct the extractor does not model may reference it'):format(#hits),
                    { lines = hits })
            end
        end
        -- ★ AND IN THE OTHER FILES, where another file CAN reach it (CART-0673). The occurrence test above reads the
        -- defining file only — the whole question for a file-local definition, none of it for one another file can name:
        -- a member called on an untyped receiver, reflection, a framework. Style.getOptlckVersion occurs once in
        -- Style.java and in 246 other files, and the verdict had said "the name occurs only at its own definition". A
        -- file-local def (exported == false) skips this: no other file can name it. The scope confines it as the
        -- resolver does (another WoW addon's mention reaches nothing here)
        if n.exported ~= false then
            local tl = n.name and (n.name:match('([%w_]+)$') or n.name)
            if tl and n.file then
                if not (store.has_mention_index and store.has_mention_index()) then
                    blocker('mention-index-absent', 'unavailable',
                        'another file can name this definition and this graph has no identifier mention index, so whether one does cannot be read (the thin index skips the pass that builds it)',
                        { capability = 'mention index' })
                else
                    local files = (store.scopes and store.scopes()) and store.mentioning_in(tl, n.file) or store.mentioning(tl)
                    local others = {}
                    for _, f in ipairs(files or {}) do if f ~= n.file then others[#others + 1] = f end end
                    if #others > 0 then
                        table.sort(others)
                        local shown = {}
                        for i = 1, math.min(10, #others) do shown[i] = others[i] end
                        blocker('name-occurs-elsewhere', 'frontier',
                            ('the name occurs in %d other file(s) and another file can name this definition — a reference the graph did not resolve (a member on an untyped receiver, reflection, a framework) may be among them'):format(#others),
                            { files = shown, n_files = #others })
                    end
                end
                -- ★ AND IN THE FILES THAT NEVER PARSED (CART-1394, mentions' byte scan — CART-1386 — shared): the mention
                -- index holds parsed files only, so a caller inside a vendored bundle was invisible here, silently. The
                -- bytes answer the name-shaped question: in none of them -> closed, nothing to say; in one -> a frontier
                -- naming the file; a file the scan could not read -> a frontier naming it too, never a guess
                if has_unparsed == nil then
                    has_unparsed = false
                    for _, m in ipairs(store.data and store.data.nodes or {}) do
                        if m.kind == 'module' and m.unparsed then has_unparsed = true; break end
                    end
                end
                if has_unparsed then
                    local sc = require('cartograph.frontierscan').scan(store, tl)
                    if #sc.hits > 0 then
                        blocker('name-in-unparsed-file', 'frontier',
                            ('the name occurs in the bytes of %d file(s) that never parsed — nothing in them was analysed, so a call there is invisible to the graph: %s'):format(#sc.hits, table.concat(sc.hits, ', ', 1, math.min(10, #sc.hits))),
                            { files = vim.list_slice(sc.hits, 1, 10), n_files = #sc.hits })
                    end
                    if #sc.unread > 0 then
                        blocker('unparsed-unreadable', 'frontier',
                            ('%d file(s) never parsed and could not be byte-scanned (over the cap, a NUL byte, unreadable) — whether they name it cannot be read: %s'):format(#sc.unread, table.concat(sc.unread, ', ', 1, math.min(10, #sc.unread))),
                            { files = vim.list_slice(sc.unread, 1, 10), n_files = #sc.unread })
                    end
                end
            end
        end
        if n.exported == nil then
            blocker('visibility-undeclared', 'unavailable',
                'this language declares no visibility rule (spec.exported_def), so "file-local" cannot be read from the source',
                { capability = 'spec.exported_def' })
        end
        if n.escapes == nil then
            blocker('escape-analysis-absent', 'unavailable',
                'this language declares no escape rule (spec.escape_names), so a value-position reference to this function is invisible',
                { capability = 'spec.escape_names' })
        end

        return { alibis = A, blockers = B,
            dead = provably_dead(n, band, shadow_id, shadow_name, shadow_trunc, xmlh, occurs_once, contract) }
    end
end

-- ── annotations: the part of a CLAIM that is checkable without a type system ──
--
-- CART-0240. An annotation is a human's claim about a type, so almost nothing in it
-- can be verified — which is why that ticket's resolution ambitions were de-funded on
-- measurement. But ONE thing in it is not a type claim at all: `---@param NAME` names
-- a parameter, and a function either has a parameter of that name or it does not.
-- That is a FACT, so this rule is authoritative, and the fix is on the annotation's
-- side (or the signature's — we say which names exist and let the reader choose).
--
-- MEASURED (8 findings across cartograph + nvim's runtime + oil + plenary, every one
-- hand-read): 2 stranded docblocks in OUR OWN TREE, where an edit inserted a helper
-- between a doc comment and the function it documents; 1 stale `@param cb` on a
-- function that no longer takes a callback; 2 malformed `@param nil ...`; 2 on
-- vararg forwarders. lua-language-server independently reports undefined-doc-param
-- on ALL of these shapes, including the forwarder and including a block separated
-- from its def by a plain `--` comment — so our adhesion rule and its binding rule
-- agree, which is the bar for calling a disagreement OUR finding rather than a
-- difference of opinion.
--
-- THREE SOUNDNESS EXCLUSIONS, none of them corpus-calibrated:
--   * `...` is a real parameter that `params` does not list, so `@param ...` is never
--     a finding (34 such lines in the fuel corpus).
--   * a DOTTED name (`@param opts.field`, LuaLS's way of documenting a table field)
--     is checked against its ROOT segment. Zero occurrences in the fuel corpus —
--     excluded because the shape is legal, not because it showed up.
--   * a language that declares no `annot_tag` is not asked. Absence of a reader is
--     not absence of annotations.
local function annotation_findings(store)
    local ts = require 'cartograph.providers.treesitter'
    local annot = require 'cartograph.annot'
    local txn = require 'cartograph.txn'
    local out = {}
    local lines_of, pat_of, adh_of = {}, {}, {}
    for _, n in ipairs(store.data.nodes) do
        if (n.kind == 'function' or n.kind == 'method') and n.file and n.range then
            local pat = pat_of[n.file]
            if pat == nil then
                pat = ts.annot_tag(n.file) or false
                pat_of[n.file] = pat
            end
            if pat then
                local lines = lines_of[n.file]
                if lines == nil then
                    lines = store.content({ file = n.file }) or false
                    lines_of[n.file] = lines
                end
                local adh = adh_of[n.file]
                if adh == nil then
                    adh = ts.attach_pats(n.file)
                    adh_of[n.file] = adh
                end
                local s = atr.sl(n.range)
                if lines and #adh > 0 then
                    local top = txn.attach_above(lines, s, adh)
                    if top < s then
                        local blk = {}
                        for i = top + 1, s do blk[#blk + 1] = lines[i] end
                        local params, plist = {}, {}
                        for _, p in ipairs(n.params or {}) do
                            params[p] = true
                            plist[#plist + 1] = p
                        end
                        for _, r in ipairs(annot.read_block(blk, top, pat)) do
                            if r.kind == 'param' and r.name and r.name ~= '...' then
                                local root = r.name:match('^([^%.]+)') or r.name
                                if not params[root] then
                                    out[#out + 1] = { file = store.abspath(n),
                                        line = r.line + 1,
                                        message = ("@param '%s' names no parameter of '%s' (%s)")
                                            :format(r.name, n.name,
                                                #plist > 0
                                                    and ('parameters: ' .. table.concat(plist, ', '))
                                                    or 'it takes no named parameters') }
                                end
                            end
                        end
                    end
                end
            end
        end
    end
    return out
end

M.rules = {
    { name = 'resource-leak', severity = 'warn', quantifier = 'promise', closed_over = 'fn', disposition = 'suggestive',
        -- recovered all 3 luanti oracles, but it is CONVENTION-specific: precision on
        -- known positives is not evidence of no false positives off-convention
        run = resource_leak_findings },
    { name = 'member-leak', severity = 'warn', quantifier = 'promise', closed_over = 'file', disposition = 'suggestive',
        run = member_leak_findings },
    { name = 'null-deref', severity = 'warn', quantifier = 'promise', closed_over = 'file', disposition = 'suggestive',
        -- the message says `possible` and the nilflow lattice hedges: a guard we do
        -- not model reads as unguarded
        run = null_deref_findings },
    { name = 'silent-drop', severity = 'warn', quantifier = 'witness', disposition = 'authoritative',
        -- its own comment: "a residual finding of ANY length is a real regression" —
        -- the resolver resolves-or-refuses these, so a survivor is a resolver bug
        run = silent_drop_findings },
    { name = 'seam-guard', severity = 'warn', quantifier = 'witness', disposition = 'authoritative',
        -- the original gated count: a raw wide-index read outside band.lua/store.lua
        -- is wrong by definition, not by judgement
        run = seam_findings },
    { name = 'tag-coverage', severity = 'info', quantifier = 'witness',
        disposition = 'suggestive',
        -- a hole in a tag dispatch is SILENT: the value falls to whatever the fallback
        -- assumes. Suggestive because a subset may be deliberate and a fallback may be
        -- right — the finding is the question, not the verdict (CART-0662)
        walk = { lang = 'lua', files = '%.lua$', make = tagcover_walker, done = tagcover_sort } },
    { name = 'truncation', severity = 'info', quantifier = 'witness', disposition = 'authoritative',
        -- AST-precise (2+ targets, one and/or rhs whose operand is a call) and the
        -- semantics are unambiguous: the second target silently becomes nil. Three
        -- real bugs in one day of our own development
        walk = { lang = 'lua', files = '%.lua$', make = truncation_walker } },
    { name = 'redefined-function', severity = 'warn', quantifier = 'witness', disposition = 'suggestive',
        -- the second chunk-level `function M.f` overwrites the first with nothing reading it between (CART-2082);
        -- suggestive, since a __newindex proxy table could record both
        walk = { lang = 'lua', files = '%.lua$', make = redefined_walker } },
    { name = 'require-cycle', severity = 'info', quantifier = 'witness', disposition = 'suggestive',
        -- HEDGED BY ITS OWN COMMENT: import edges do not record load-time vs lazy, so
        -- a cycle is "fragile IF load-time", not a certain bug
        run = cycle_findings },
    { name = 'sql', severity = 'info', quantifier = 'witness', disposition = 'suggestive', run = sql_findings },
    { name = 'sink-concat', severity = 'warn', quantifier = 'witness', disposition = 'suggestive',
        run = function (store) return require('cartograph.sinkflow').findings(store) end },
    { name = 'sink-source', severity = 'warn', quantifier = 'witness', disposition = 'suggestive',
        run = function (store) return require('cartograph.sinkflow').source_findings(store) end },
    { name = 'sink-reach', severity = 'warn', quantifier = 'witness', disposition = 'suggestive',
        run = function (store) return require('cartograph.sinkflow').reach_findings(store) end },
    {
        -- the state atlas's lint face: state that is written but never
        -- read is dead weight — or reached dynamically in a way the graph
        -- cannot see, so the hedge is spoken, severity stays info
        name = 'dead-state', severity = 'info', quantifier = 'promise', closed_over = 'corpus', disposition = 'suggestive',
        run = function (store)
            local out = {}
            -- ★ ASK FOR THE DERIVED READS (CART-0507). "written but never read" is
            -- a PROMISE, and a promise that ignores refuting evidence it could
            -- have consulted is WRONG rather than conservative -- a var read only
            -- as `config_get('x')` is read. MEASURED DELTA: exactly ONE finding on
            -- mantis, because the ladder reaches `const` before `dead` and the
            -- string-keyed population is overwhelmingly unwritten. Wired for
            -- correctness, not for the number; the cost is ~525 ms once per graph
            -- and only when this rule runs.
            local census = require('cartograph.atlas').census(store, { derived = true })
            for _, v in ipairs(census.vars.dead) do
                local n = store.node(v.id)
                out[#out + 1] = {
                    file = n and store.abs(n.file) or '',
                    line = n and require('cartograph.at').sl(n.range) + 1 or 1,
                    message = ("'%s' is written (%d fn%s) but never read — dead state, or dynamic access")
                        :format(v.name or '?', v.nw, v.nw == 1 and '' or 's'),
                }
            end
            return out
        end,
    },
    {
        -- the code<->database audit (needs setup{ db = ... }): tables the
        -- code queries but the database lacks are typos or missing
        -- migrations; tables the database holds but nothing queries are
        -- dead weight. The wiretap shape, at the schema boundary.
        name = 'db-audit', severity = 'warn', quantifier = 'promise', closed_over = 'corpus', disposition = 'suggestive',
        -- AUTHORITATIVE CANDIDATE: it compares code against a declared schema, so a
        -- reference to a column that does not exist may be a defect by construction.
        -- Left suggestive until someone reads it and can justify the promotion.

        run = function (store)
            local d = store.data.dblink
            if not d then return {}, na('no database schema is linked (config.db)') end
            local out = {}
            for _, m in ipairs(d.missing) do
                local n = store.node('sql::table:' .. m.name)
                out[#out + 1] = {
                    file = n and (store.abs(n.file)) or '',
                    line = n and atr.sl(n.range) + 1 or 1,
                    message = ("table '%s' is queried in code but %s")
                        :format(m.name, m.why
                            and ('ambiguous in the database (' .. m.why .. ')')
                            or 'absent from the database'),
                }
            end
            for _, t in ipairs(d.unused) do
                out[#out + 1] = { file = '', line = 1, severity = 'info',
                    message = ("table '%s' exists in the database but no"
                        .. " code queries it"):format(t) }
            end
            return out
        end,
    },
    {
        -- the wiretap audit at the URL boundary: a {% url %} or reverse()
        -- naming an unregistered route is a render-time error waiting; a
        -- registered route nothing names is dead surface; a cross-file
        -- name collision resolves silently in Django and loudly here
        name = 'route-audit', severity = 'warn', quantifier = 'promise', closed_over = 'corpus', disposition = 'suggestive',
        -- AUTHORITATIVE CANDIDATE, same reasoning as db-audit (declared routes).

        run = function (store)
            local out = {}
            -- django and symfony feed the same URL-boundary audit; the only
            -- difference is the runtime symptom named for each ecosystem
            local sources = {
                { d = store.data.django, sym = 'NoReverseMatch' },
                { d = store.data.symfony, sym = 'RouteNotFoundException' },
            }
            for _, s in ipairs(sources) do
                local d = s.d
                if d then
                    for _, u in ipairs(d.unregistered) do
                        out[#out + 1] = { file = store.abs(u.file),
                            line = u.line + 1,
                            message = ("route '%s' is named here but never"
                                .. ' registered (renders as %s)')
                                :format(u.name, s.sym) }
                    end
                    for _, name in ipairs(d.duplicate) do
                        out[#out + 1] = { file = '', line = 1,
                            message = ("route name %s is registered in more than"
                                .. ' one place — the router picks one silently')
                                :format(name) }
                    end
                    for _, name in ipairs(d.unused) do
                        out[#out + 1] = { file = '', line = 1, severity = 'info',
                            message = ("route '%s' is registered but nothing names"
                                .. ' it (dead surface?)'):format(name) }
                    end
                end
            end
            return out
        end,
    },
    {
        -- Ansible's URL-boundary equivalent: a notify naming no handler is a
        -- SILENT no-op (the handler never runs, no error); a handler nothing
        -- notifies is dead; an include pointing at a missing file breaks at
        -- runtime. The notify no-op is the classic footgun (a typo'd name).
        name = 'ansible-audit', severity = 'warn', quantifier = 'promise', closed_over = 'corpus', disposition = 'suggestive',
        run = function (store)
            local a = store.data.ansible
            if not a then return {}, na('not an ansible tree') end
            local out = {}
            for _, u in ipairs(a.noop) do
                out[#out + 1] = { file = store.abs(u.file),
                    line = u.line + 1,
                    message = ("notify '%s' names no handler — a SILENT no-op"
                        .. ' (the handler never runs)'):format(u.name) }
            end
            for _, b in ipairs(a.broken) do
                out[#out + 1] = { file = store.abs(b.file),
                    line = b.line + 1,
                    message = ("include target '%s' does not exist"):format(b.target) }
            end
            for _, name in ipairs(a.dead) do
                out[#out + 1] = { file = '', line = 1, severity = 'info',
                    message = ("handler '%s' is defined but nothing notifies"
                        .. ' it (dead?)'):format(name) }
            end
            return out
        end,
    },
    {
        -- dead config: a role variable declared in defaults/ or vars/ whose
        -- name appears nowhere else in the role (tasks, handlers, jinja). A
        -- soft signal — a var could still be read via hostvars/lookup — so
        -- INFO, but on a large role it surfaces accumulated cruft.
        name = 'ansible-vars', severity = 'info', quantifier = 'promise', closed_over = 'corpus', disposition = 'suggestive',
        run = function (store)
            local a = store.data.ansible
            if not a then return {}, na('not an ansible tree') end
            local out = {}
            for _, name in ipairs(a.unused_vars or {}) do
                out[#out + 1] = { file = '', line = 1, severity = 'info',
                    message = ("role variable '%s' is declared but referenced"
                        .. ' nowhere in the role (dead config?)'):format(name) }
            end
            return out
        end,
    },
    { name = 'layering', severity = 'info', quantifier = 'witness', disposition = 'suggestive',
        -- a DOMINANT-direction heuristic: a against-the-grain import may be correct
        run = layering_findings },
    { name = 'clone', severity = 'info', quantifier = 'witness', disposition = 'calibration', -- CART-0196
        run = clone_findings },
    { name = 'access-point', severity = 'info', quantifier = 'witness', disposition = 'annotation',
        -- not a defect: it MARKS node.access so views treat fan-in as plumbing
        run = access_point_findings },
    { name = 'registry-audit', severity = 'warn', quantifier = 'witness', disposition = 'suggestive',
        run = registry_audit_findings },
    -- the environment's OWN idioms, reimplemented in the project (CART-0226). An
    -- ANNOTATION, not a defect: a library providing its own event layer is a deliberate
    -- abstraction. What it states is the fact a reader needs — this name is not the
    -- platform's. Requires the active profile to declare `templates`, so it is silent
    -- for every environment that does not.
    { name = 'idiom-shadow', severity = 'info', quantifier = 'witness', disposition = 'annotation',
        run = function (store)
            -- (every runtime the graph applies — a polyglot root's boundaries, CART-2108 — contributes its templates)
            local tpls
            for _, rt in ipairs(require('cartograph.boundary').runtimes_of(store.data)) do
                local prof = require('cartograph.spec.profile').load(rt)
                for _, t in ipairs((prof and prof.templates) or {}) do tpls = tpls or {}; tpls[#tpls + 1] = t end
            end
            return require('cartograph.greenspun').idiom_shadows(store.data, tpls)
        end },
    { name = 'pair-audit', severity = 'warn', quantifier = 'promise', closed_over = 'corpus', disposition = 'suggestive',
        run = pair_audit_findings },
    { name = 'schema-mirror', severity = 'info', quantifier = 'witness', disposition = 'calibration', -- CART-0196
        run = mirror_findings },
    { name = 'greenspun', severity = 'info', quantifier = 'witness', disposition = 'suggestive',
        -- THE NAMED CASE: suggestive by design; a user-supplied TEMPLATE is what would
        -- make it authoritative ([[greenspun-is-suggestive]])
        run = greenspun_findings },
    { name = 'dynamic-dispatch', severity = 'info', quantifier = 'witness', disposition = 'suggestive',
        run = dynamic_findings },
    { name = 'load-order', severity = 'warn', quantifier = 'promise', closed_over = 'corpus', disposition = 'authoritative',
        -- the manifest IS the load order (store.toc), so this is read from DATA, not
        -- inferred: a load-time call into a later-loading file hits nil
        run = load_order_findings },
    { name = 'listener-audit', severity = 'warn', quantifier = 'promise', closed_over = 'corpus', disposition = 'suggestive',
        run = listener_findings },
    { name = 'swallowed-type', severity = 'info', quantifier = 'witness', disposition = 'calibration',
        -- `calibration` IS THE MEASURED LABEL, not a placeholder — CART-0227 sampled the
        -- wrong-rate this comment used to be waiting on. What the count measures is the
        -- PRECISION of whole-graph unique-name matching (the `M` in "M type is swallowed"
        -- is the PREFIX OF THE MATCHED DEF, not a receiver type — `M` is 79% only because
        -- 371 of our files write `local M = {}`). Of 7199 cross-file `inferred`
        -- resolutions, 4780 (66.4%) are PROVEN correct mechanically: the receiver is a
        -- local bound to a require OF THE FILE THE CALL RESOLVED INTO. 50 hand-read from
        -- the 2419-edge residual came back 35 CORRECT / 15 wrong, so ~10% of the
        -- population is fabricated (~726 edges, 95% CI 6.4–14.7%). Reading these findings
        -- as a defect queue would be wrong by ~8x, which is what CART-0193 said before
        -- either of my rereadings.
        -- THE PHANTOM EDGES ARE STILL REAL and they do not belong to this lint: a
        -- fabricated `to` is the class [[cartograph-concern-layering]] rates WORSE than a
        -- phantom absence because untangle/optimize/taint act on it. CART-0230 carries the
        -- structural refusal that removes 427 of them at a measured 9-of-9 precision.
        -- Do not relabel this rule as a way of registering that concern — an honest
        -- lower-tier count and a phantom-edge population are two different things.
        run = swallowed_findings },

    {   -- the PROVABLE tier (CART-0249): three premises, so a finding is a defect by
        -- construction. Beside dead-function, not replacing it — a rule carries ONE
        -- disposition, and the suggestive tier still has a job wherever we cannot know.
        name = 'dead-confined', severity = 'warn', quantifier = 'promise', closed_over = 'file', disposition = 'authoritative',
        run = dead_confined_findings,
    },
    {   -- a NAME check, not a type check — see annotation_findings for why that is
        -- what makes it authoritative, and for the three soundness exclusions
        name = 'annotation-mismatch', severity = 'warn', quantifier = 'promise', closed_over = 'fn',
        disposition = 'authoritative',
        run = annotation_findings,
    },
    {
        name = 'dead-function', severity = 'warn', quantifier = 'promise', closed_over = 'corpus', disposition = 'suggestive',
        -- an entry point, an export, or a dynamically dispatched target reads as dead

        run = function (store)
            local out = {}
            -- topology through the RESIDENT fold-backed Band (rung c)
            local band = store.topo()
            -- manifest projects: XML-referenced handlers are engine-dispatched
            local xmlh = store.toc and store.toc.handlers or {}
            -- whatever dead-confined can PROVE is reported there, at its own disposition;
            -- reporting the same function twice under two dispositions is noise
            local shadow_id, shadow_name, shadow_trunc = refusal_shadow(store.data)
            local occurs_once = occurs_once_in_file(store)
            -- THIS LIST IS THE ONE THAT DECIDES THE POPULATION, not provably_dead's:
            -- the rule reports what that predicate could NOT prove, so a premise added
            -- there alone suppresses nothing here. Both, or neither (CART-0674).
            local contract = contract_alibi(store)
            for _, n in ipairs(store.data.nodes) do
                if not provably_dead(n, band, shadow_id, shadow_name, shadow_trunc, xmlh, occurs_once, contract)
                    and (n.kind == 'function' or n.kind == 'method')
                    and not n.decl -- a prototype is a declaration, not dead code
                    and not exported(n) and not metamethod(n) and not reached_from_outside(n)
                    and not n.entry and not xmlh[n.name]
                    -- reached through a supertype: the caller binds to the DECLARATION
                    and not contract(n)
                    and band:n_callers(n.id) == 0
                    -- a registration is an alibi: a dispatch table keeps it alive
                    and band:n_registrants(n.id) == 0
                    -- and so is a VALUE read (`escapes`, CART-0230): returned, passed, stored — its calls run through
                    -- the value and no call edge names it. 42 of 54 findings on lua/cartograph were such values, every
                    -- one sampled alive: a sort comparator, `return bind_of, reaches`, `M.elem = elem` (CART-1655)
                    and n.escapes ~= true then
                    out[#out + 1] = { file = store.abspath(n), line = atr.sl(n.range) + 1,
                        message = ("local function '%s' has no callers (possibly dead)"):format(n.name) }
                end
            end
            return out
        end,
    },
    {
        name = 'redundant-require', severity = 'warn', quantifier = 'promise', closed_over = 'corpus', disposition = 'suggestive',
        -- AUTHORITATIVE CANDIDATE: it fires off store.classify(file)=='deadimport', a
        -- derived FACT rather than a heuristic. Held back only because 'has no effect'
        -- depends on the effect analysis being complete for that language.

        run = function (store)
            local out = {}
            for _, file in ipairs(store.files) do
                if store.classify(file) == 'deadimport' then
                    out[#out + 1] = { file = store.abs(file), line = 1,
                        message = ("'%s' is required only for effect, but has none — the require is redundant"):format(file) }
                end
            end
            return out
        end,
    },
    {   -- THE REVERSE OF redundant-require ([[cartograph-bidirectional-instruments]]):
        -- a lua file that uses what another file defines as a GLOBAL with no require of
        -- it — it works through load order, a leaked global, or someone else's require.
        -- The classification (and why most uses without a require are NOT this) lives in
        -- cartograph.userequire, shared with tools/userequire.lua so the census and the
        -- rule cannot drift. A PROMISE over the corpus: "nothing requires G here" and
        -- the load-order sub-class read every file's imports, so a scope cut refuses it.
        -- SUGGESTIVE: a manifest-loaded global API (a .toc, Factorio's data stage) is a
        -- design, not a defect — this is a work list.
        name = 'use-without-require', severity = 'info', quantifier = 'promise', closed_over = 'corpus',
        disposition = 'suggestive',
        run = function (store)
            local ur = require 'cartograph.userequire'
            -- the same reader store.lua uses for source text (a file it cannot read
            -- comes back nil, and the classifier files that as `unread`, never a finding)
            local transport = require 'cartograph.transport'
            local res = ur.classify(store.data, function (f)
                return transport.read_source(store.abs(f))
            end)
            local out = {}
            for _, g in ipairs(ur.findings(res)) do
                local names = table.concat(g.names, ', ', 1, math.min(#g.names, 4))
                    .. (#g.names > 4 and (', +' .. (#g.names - 4)) or '')
                local msg
                if g.via then
                    -- the global is PUBLISHED by g.via; g.gfile's own table is local
                    msg = ("uses global %s — '%s' publishes '%s' — without requiring it (%s)")
                        :format(names, g.via, g.gfile, g.sub)
                else
                    msg = ("uses global %s defined in '%s' without requiring it (%s)")
                        :format(names, g.gfile, g.sub)
                end
                out[#out + 1] = { file = store.abs(g.file), line = (g.line or 0) + 1, message = msg }
            end
            return out
        end,
    },
    {
        name = 'call-cycle', severity = 'warn', quantifier = 'witness', disposition = 'suggestive',
        -- a cycle is a FACT, but mutual recursion is legal: the defect is a judgement

        run = function (store)
            local band = store.topo()
            local ids, adj = {}, {}
            for _, n in ipairs(store.data.nodes) do
                if n.kind ~= 'module' then ids[#ids + 1] = n.id; adj[n.id] = band:callees(n.id) end
            end
            local out = {}
            -- (the cycles WITHOUT the pin-only edges: a cycle that does not survive them closes only through a pin, CART-1925)
            local pins = M._pin_only(store)
            local without
            if pins then
                local adj2 = {}
                for id, cs in pairs(adj) do
                    local l = {}
                    for _, t in ipairs(cs) do if not pins[id .. '\31' .. t] then l[#l + 1] = t end end
                    adj2[id] = l
                end
                without = {}
                for ci, comp in ipairs(sccs(ids, adj2)) do
                    if #comp > 1 then for _, id in ipairs(comp) do without[id] = ci end end
                end
            end
            for _, comp in ipairs(sccs(ids, adj)) do
                if #comp > 1 then -- size-1 (plain recursion) is not a smell
                    local names = {}
                    for _, id in ipairs(comp) do names[#names + 1] = store.node(id).name end
                    table.sort(names)
                    local n0 = store.node(comp[1])
                    out[#out + 1] = { file = store.abspath(n0), line = atr.sl(n0.range) + 1,
                        message = 'call cycle: ' .. table.concat(names, ' <-> ') }
                    if without then
                        -- (the whole component one cycle without the pins too? else the pins close it)
                        local c0 = without[comp[1]]
                        local whole = c0 ~= nil
                        for _, id in ipairs(comp) do if without[id] ~= c0 then whole = false; break end end
                        if not whole then M._supplied(out[#out]) end
                    end
                end
            end
            return out
        end,
    },
}
-- a walking rule run on its own (a caller of rule.run, or a run that selects only it): the shared pass with one rule
for _, r in ipairs(M.rules) do
    if r.walk and not r.run then r.run = function (store) return walk_rules(store, { r })[r] end end
end

-- ── USER RULES: config.lints (CART-0127) ────────────────────────────────────
-- A project's OWN conventions are where a graph-aware lint pays, and a rule the user cannot add is a core change.
-- `config.lints` is a list of rules in the built-in shape, run beside them by :CartographLint, the signs and the agent:
--   { name = 'no-raw-db', run = function (store) return { { file =, line =, message = }, … } end,
--     severity = 'warn',          error | warn | info | hint                     (default warn)
--     quantifier = 'witness',     witness: a finding says something EXISTS       (default promise: an absence)
--     closed_over = 'file',       what a promise searched: fn | file | corpus    (default: unstated)
--     disposition = 'suggestive' } authoritative | suggestive | calibration | annotation (default suggestive)
-- ★ THE DEFAULTS ARE THE CONSERVATIVE ONES: an undeclared quantifier is a PROMISE over an unstated space, so a
--   scoped run (:CartographLint!) refuses the rule rather than clipping an absence it cannot support. Declare
--   `witness` to have it run under a scope.
-- ★ A BAD RULE IS SAID, NEVER SKIPPED AND NEVER FATAL: a malformed entry, a name a built-in already owns (its findings
--   could not be told apart), or a run() that raises comes back in run()'s second return beside the scope
--   refusals, and every other rule still runs. A rule that silently did not run reads as a rule that found nothing.
local SEVS = { error = true, warn = true, info = true, hint = true }
local QUANTS = { witness = true, promise = true }
local DISPS = { authoritative = true, suggestive = true, calibration = true, annotation = true }

--- The valid rules of config.lints, normalised, and the refusals for the invalid ones.
--- @return table rules, table refused  { { rule, user = true, why } }
function M.user_rules()
    local cfg = require('cartograph.config').lints
    local ok, bad = {}, {}
    if cfg == nil then return ok, bad end
    if type(cfg) ~= 'table' then
        bad[1] = { rule = 'config.lints', user = true, why = 'config.lints must be a list of rules, not a ' .. type(cfg) }
        return ok, bad
    end
    local builtin, seen = {}, {}
    for _, r in ipairs(M.rules) do builtin[r.name] = true end
    for i, r in ipairs(cfg) do
        local name = type(r) == 'table' and r.name or nil
        local label = (type(name) == 'string' and name ~= '') and name or ('config.lints[' .. i .. ']')
        local why
        if type(r) ~= 'table' then why = 'is not a table'
        elseif type(name) ~= 'string' or name == '' then why = 'has no name'
        elseif builtin[name] then why = 'has the name of a built-in rule, so their findings could not be told apart'
        elseif seen[name] then why = 'is declared twice'
        elseif type(r.run) ~= 'function' then why = 'has no run(store) function'
        elseif r.severity ~= nil and not SEVS[r.severity] then
            why = ('has severity %q: one of error, warn, info, hint'):format(tostring(r.severity))
        elseif r.quantifier ~= nil and not QUANTS[r.quantifier] then
            why = ('has quantifier %q: witness or promise'):format(tostring(r.quantifier))
        elseif r.closed_over ~= nil and not M.CLOSURE[r.closed_over] then
            why = ('has closed_over %q: fn, file or corpus'):format(tostring(r.closed_over))
        elseif r.disposition ~= nil and not DISPS[r.disposition] then
            why = ('has disposition %q: authoritative, suggestive, calibration or annotation'):format(tostring(r.disposition))
        end
        if why then
            bad[#bad + 1] = { rule = label, user = true, why = 'config.lints: ' .. label .. ' ' .. why }
        else
            seen[name] = true
            ok[#ok + 1] = { name = name, user = true, run = r.run, severity = r.severity or 'warn',
                quantifier = r.quantifier or 'promise', closed_over = r.closed_over,
                disposition = r.disposition or 'suggestive' }
        end
    end
    return ok, bad
end

--- The built-in rules followed by the valid user rules: what a lint run runs.
--- @return table rules, table refused (the invalid user rules)
function M.all_rules()
    local user, bad = M.user_rules()
    if #user == 0 then return M.rules, bad end
    local out = {}
    for _, r in ipairs(M.rules) do out[#out + 1] = r end
    for _, r in ipairs(user) do out[#out + 1] = r end
    return out, bad
end

--- ★ THE INDEX ROOT IS A PREMISE OF EVERY ABSENCE VERDICT (CART-0678). A rule closed over the CORPUS (dead-function:
--- "nothing in the graph calls this") is only as wide as the root: indexing one Maven module of an 8k-file repo alone
--- gave 1,958 dead-function findings where the whole-repo index gave 741 for the same files, and nothing in the output
--- told the 62% of graph-boundary artifacts from the rest. The boundary is DETECTABLE: a root that is not itself a
--- repository's top but sits inside one (a `.git` at an ancestor) has callers the index never read. Returns nil when
--- the root IS a repository top, is in none, or the only enclosing repository is the HOME directory's own (a dotfiles
--- repo is not the project).
function M.root_boundary(root)
    if type(root) ~= 'string' or root == '' then return nil end
    root = (vim.fn.fnamemodify(root, ':p'):gsub('/+$', ''))
    if vim.uv.fs_stat(root .. '/.git') then return nil end
    local home = (vim.fn.fnamemodify(vim.env.HOME or '', ':p'):gsub('/+$', ''))
    local dir = vim.fs.dirname(root)
    while dir and dir ~= '' and dir ~= '/' and dir ~= home do
        if vim.uv.fs_stat(dir .. '/.git') then return { root = root, project = dir, how = 'git' } end
        local up = vim.fs.dirname(dir)
        if up == dir then break end
        dir = up
    end
    return nil
end

--- Run all (enabled) rules over the store. Returns a flat findings list.
---@param store table
---@param opts { only:table? }?  optional set of rule names to include
---@return table[]  { {rule, severity, file, line, message}, ... }
--- @param opts table|nil
---   only   = { [rule name] = true }  WHICH RULES RUN (not a scope)
---   scope  = a cartograph.cut        WHAT THEY RUN OVER (CART-0514)
--- @return table findings
--- @return table refused  { { rule, quantifier, why } } — the rules a SCOPE made
---   illegal. Second return, so every existing caller is untouched.
--- @return table inapplicable  { [rule] = { status = 'not-applicable', why } } — the rules that ran and said a
---   precondition was unmet, so their empty answer is not a clean one (CART-0228)
function M.run(store, opts)
    local only = opts and opts.only
    local sc = opts and opts.scope
    local cut = sc and require 'cartograph.cut'
    local findings, refused, inapplicable = {}, {}, {}
    local rules, bad = M.all_rules()
    for _, b in ipairs(bad) do
        if not only or only[b.rule] then refused[#refused + 1] = b end
    end
    -- the walking rules this run selects, all in one walk per file (a refused rule is not walked)
    local walking = {}
    for _, rule in ipairs(rules) do
        if rule.walk and (not only or only[rule.name]) and not (sc and not M.policies(rule, sc.grain).clip) then
            walking[#walking + 1] = rule
        end
    end
    local walked = #walking > 0 and walk_rules(store, walking) or {}
    -- (a corpus-closed absence over a root inside a larger project carries that boundary, CART-0678)
    local boundary = M.root_boundary(store.data and store.data.root)
    for _, rule in ipairs(rules) do
        if not only or only[rule.name] then
            if sc and not M.policies(rule, sc.grain).clip then
                -- ★ THE ILLEGAL CELL IS UNREACHABLE, NOT DISCOURAGED. A promise
                -- rule asks whether something does NOT exist, and clipping it to a
                -- subset fabricates: the only caller of a dead function may be
                -- outside the cut, and then "dead" is a lie the scope invented.
                -- The pair (what the entry point supplies, what the analysis
                -- admits) decides legality, and this is that decision executing.
                refused[#refused + 1] = { rule = rule.name,
                    quantifier = rule.quantifier,
                    closed_over = rule.closed_over,
                    why = ('asserts an absence over %s — this %s cut cannot hold it')
                        :format(rule.closed_over or 'an unstated space', sc.grain) }
            else
                local got, cov = walked[rule], nil
                if not got and rule.user then
                    -- (a user rule that raises, or answers something other than a list, is refused and SAID)
                    local okr, res, ucov = pcall(rule.run, store)
                    cov = okr and ucov or nil
                    if not okr then
                        refused[#refused + 1] = { rule = rule.name, user = true, quantifier = rule.quantifier,
                            closed_over = rule.closed_over, why = 'config.lints: ' .. rule.name .. ' raised: ' .. tostring(res) }
                        res = {}
                    elseif type(res) ~= 'table' then
                        refused[#refused + 1] = { rule = rule.name, user = true, quantifier = rule.quantifier,
                            closed_over = rule.closed_over,
                            why = ('config.lints: %s returned a %s, not a list of findings'):format(rule.name, type(res)) }
                        res = {}
                    end
                    -- (a finding with no position cannot be placed or sorted: dropped, and the count said)
                    local kept, dropped = {}, 0
                    for _, f in ipairs(res) do
                        if type(f) == 'table' and type(f.file) == 'string' and type(f.line) == 'number' then
                            kept[#kept + 1] = f
                        else
                            dropped = dropped + 1
                        end
                    end
                    if dropped > 0 then
                        refused[#refused + 1] = { rule = rule.name, user = true, quantifier = rule.quantifier,
                            closed_over = rule.closed_over,
                            why = ('config.lints: %s returned %d finding(s) without a file and a numeric line; they were dropped')
                                :format(rule.name, dropped) }
                    end
                    got = kept
                elseif not got then
                    got, cov = rule.run(store)
                end
                -- (only a marked value counts: a run() that forwards a helper's extra returns says nothing by it)
                if type(cov) == 'table' and cov.status == 'not-applicable' and #got == 0 then
                    inapplicable[rule.name] = { status = cov.status, why = tostring(cov.why or '') }
                end
                for _, f in ipairs(got) do
                    -- `not sc` FIRST: the unscoped path must not touch `cut` at
                    -- all, and it is the path every existing caller takes
                    if not sc or cut.contains(store, sc, f.file, f.line) then
                        f.rule, f.severity = rule.name, f.severity or rule.severity
                        -- ★ THE FINDING CARRIES ITS SCOPE (the INVERSION LAW:
                        -- every stage declares its inverse). Without this field
                        -- the same rule run at two altitudes produces answers
                        -- nothing can tell apart, which is the provenance hole
                        -- that keeps derived reads from being minted as edges.
                        if sc then f.scope = sc.label end
                        if boundary and rule.closed_over == 'corpus' and rule.quantifier == 'promise' then
                            f.boundary = boundary
                        end
                        findings[#findings + 1] = f
                    end
                end
            end
        end
    end
    table.sort(findings, function (a, b)
        if a.file ~= b.file then return a.file < b.file end
        if a.line ~= b.line then return a.line < b.line end
        -- (TOTAL: several findings share a line — 139 ties under sort-ties, CART-1442)
        if tostring(a.rule) ~= tostring(b.rule) then return tostring(a.rule) < tostring(b.rule) end
        if (a.col or 0) ~= (b.col or 0) then return (a.col or 0) < (b.col or 0) end
        return tostring(a.message or a.msg) < tostring(b.message or b.msg)
    end)
    return findings, refused, inapplicable
end

return M
