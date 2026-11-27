-- Cross-language linking (pure post-pass over a neutral-schema graph).
-- Engine boundaries dispatch by STRING KEY: JS calls chrome.send('x') and
-- the C++ handler registered under "x" runs; C exports a scheme-callable
-- with scm_c_define_gsubr("name", ...); lua_register binds a Lua global to
-- a C function. The key is the edge — this pass finds export calls, resolves
-- their handler, and links every import site to it, across languages.
--
-- Confidence: these edges are string-key matched — the same mechanism the
-- engine itself dispatches by — so they are NOT marked `~`. They carry
-- xlang = true. Handlers that don't resolve stay honest frontiers.

local M = {}

local callrec = require 'cartograph.callrec' -- used by verb_matches below (def'd
                                             -- before the module's other requires)

--- A key-site finder over one graph: `site(c, key, ai, def)` is where the key a pass read from call `c` IS — the
--- range of `key` inside the argument it came from (`ai`, its argv index: argv.range), else that argument's whole range
--- (a key that is not its spelling — erlang's `?NS_CAPTCHA`, whose value a vocabulary supplied — or an escaped one);
--- for a string a local carried to the call, `def` = { line, col } of the literal's own definition, and the key on
--- that line from there; with neither, the call's own callee token. CART-2273: this had been a text search over the
--- call line and the few lines below it, so a substring landed on an unrelated token (mantis: `bug` on
--- `bug_delete(` four lines down) and a resolved key matched nothing. The text comes through the graph's own
--- transport at the path store.abs_in names (CART-2271, CART-1160), and only to place a key INSIDE its argument.
function M.key_ranger(data)
    local atr, argvm = require 'cartograph.at', require 'cartograph.argv'
    local lines = require('cartograph.source').line_reader(data)
    -- the first occurrence of `key` wholly inside range r (multi-line: each line's part of it)
    local function within(ls, r, key)
        for l = r.start.line, r['end'].line do
            local text = ls[l + 1]
            if not text then return nil end
            local from = l == r.start.line and r.start.char + 1 or 1
            local to = l == r['end'].line and r['end'].char or #text
            local s, e = text:find(key, from, true)
            if s and e <= to then return { start = { line = l, char = s - 1 }, ['end'] = { line = l, char = e } } end
        end
    end
    return function (c, key, ai, def)
        local r
        if def then
            r = { start = { line = def[1], char = def[2] }, ['end'] = { line = def[1], char = math.huge } }
        elseif ai then
            r = argvm.range(c, ai)
        end
        if r then
            local ls = key and key ~= '' and lines(callrec.file(c))
            local hit = ls and within(ls, r, key)
            if hit then return hit end
            if def then r['end'].char = def[2] end -- (the literal's extent is unknown: its start)
            return r
        end
        local at = c.at
        if at then
            return { start = { line = atr.sl(at), char = atr.sc(at) }, ['end'] = { line = atr.el(at), char = atr.ec(at) } }
        end
        local line = callrec.line(c)
        return { start = { line = line, char = 0 }, ['end'] = { line = line, char = 0 } }
    end
end

--- A binding declares one boundary. `export` names the registering verb and
--- which (logical) arg is the key; `import` either names the sending verb
--- (chrome.send) or `any_call = true` (the exported key becomes a callable
--- name in the other language, as with gsubr/lua_register).
M.default_bindings = {
    -- chromium WebUI (fire-and-forget + request/response)
    { export = { verb = 'RegisterMessageCallback', name = 1 },
      import = { verb = { 'chrome.send', 'sendWithPromise' }, name = 1 } },
    -- guile: C function exported under a scheme name
    { export = { verb = 'scm_c_define_gsubr', name = 1 },
      import = { any_call = true } },
    -- lua C API
    { export = { verb = 'lua_register', name = 2 },
      import = { any_call = true } },
    -- wordpress hooks: handlers register by NAME STRING (or Class::method);
    -- one hook fans out to many handlers
    { export = { verb = { 'add_action', 'add_filter' }, name = 1, fn = 2 },
      import = { verb = { 'do_action', 'do_action_ref_array',
          'apply_filters', 'apply_filters_ref_array' }, name = 1 } },
    -- ★★★ ERLANG / ejabberd: an IQ handler registers under an XMPP NAMESPACE, and
    -- the handler is a MODULE + FUNCTION pair of atoms (CART-0794/0812).
    --   gen_iq_handler:add_iq_handler(ejabberd_local, Host, ?NS_MAM_2,
    --                                 ?MODULE, process_iq_v0_3)
    -- ONE-SIDED BY CONSTRUCTION: the importer is a remote XMPP client, not code in
    -- this tree, so there is nothing to link to and inventing one would fabricate.
    -- The registration edge is the whole point — it is the alibi for every handler
    -- the erlang call graph cannot otherwise reach.
    -- ⚠ The KEY is a `macro` slot carrying the namespace URI when a distilled
    -- vocabulary supplies it (tools/hrldistill.lua); with no vocabulary the key is
    -- absent and the handler edge is made anyway, which is the right split — the
    -- edge is a fact about THIS tree, the URI is a fact about a library.
    -- ⚠ THE BARE NAME, NOT `gen_iq_handler.add_iq_handler`. `verb_matches` tests
    -- the callee, the full, and the full's dotted tail — and an erlang remote
    -- call's `full` is ARITY-QUALIFIED (`gen_iq_handler.add_iq_handler/5`), so
    -- every qualified spelling misses and the binding silently matched NOTHING.
    -- The bare callee is what the erlang key model leaves comparable.
    { export = { verb = 'add_iq_handler', name = 3, mod = 4, fn = 5 } },
    -- ★★★ gRPC: the contract is DECLARED, not registered by a call (CART-0825).
    -- `cartograph.proto` mints one `method` node per rpc carrying `wire` — the
    -- exact method path the runtime dispatches on, `/hipstershop.CartService/
    -- AddItem`. Both generated stubs write that same string as a LITERAL, so
    -- this is a wire-path match and not a name match on `AddItem`, which is
    -- ambiguous across nine services.
    -- ⚠ ONLY THE PYTHON SIDE LINKS TODAY, and the reason is precise rather than
    -- a coverage gap: grpc-python passes the path as a CALL ARGUMENT
    -- (`channel.unary_unary('/hipstershop.CartService/AddItem', …)`), which argv
    -- reads, while grpc-go binds it to a `const` and passes the IDENTIFIER
    -- (`Invoke(ctx, CartService_AddItem_FullMethodName, …)`). argv sees that
    -- argument as `{k='local', name='CartService_AddItem_FullMethodName'}` — the
    -- name, not the value — because a Go const's literal never enters the graph.
    -- That is CART-0826; the identifier is a generator CONVENTION and would be a
    -- lower rung than this exact key, so it is not silently mixed in here.
    { export = { nodes = 'pb', mark = 'rpc', key = 'wire' },
      import = { verb = { 'unary_unary', 'unary_stream', 'stream_unary',
          'stream_stream' }, name = 1 } },
}

--- ★★ CALL INDEX FOR `verb_matches`, and it is the SAME DEFECT SHAPE as the one
--- CART-0785 found in greenspun: `link` scanned EVERY call once (twice, with an
--- import side) PER BINDING, so the pass was B x calls. Measured on our own tree,
--- 65674 calls, one arm per binding count:
---     bindings   0     1     2     4     8    16    24
---     link ms  14.8  55.7  73.0 147.4 251.9 531.2 830.9
--- 14.8 ms of setup and ~34 ms per binding, dead straight. The binding count is
--- not fixed either — discovery proposes one per registry it finds, so a
--- registry-rich tree pays twice: more bindings AND more calls.
---
--- WITH THE INDEX, arms interleaved, median of 5, output byte-identical on all 8:
---     corpus     calls    B     link OLD -> NEW
---     bnw          1185  12       1.5 ->    1.8 ms   (0.8x — see below)
---     ruby         8818   5      11.5 ->   11.4 ms   (1.0x)
---     grocy       15004   5      20.5 ->   15.6 ms   (1.3x)
---     factorio    21082   6     101.8 ->   29.8 ms   (3.4x)
---     desynced    21041  11     250.5 ->   29.8 ms   (8.4x)
---     self        65695  24     574.9 ->   48.8 ms  (11.8x)
---     ghost      130645  23     903.9 ->  169.5 ms   (5.3x)
---     zig        131619   4     189.1 ->  109.3 ms   (1.7x)
--- ★ bnw is 0.3 ms SLOWER and that is the honest shape of an index: 1185 calls
--- over 12 bindings is too little scanning to pay for one pass of string work.
--- It is 0.3 ms, and the tree it is measured on is a toy.
--- Together with the greenspun memo this takes `refresh.files` after a one-file
--- edit from 4.24 s to 1.78 s — 2.46 s off every edit an agent makes.
---
--- ★ THE INDEX IS EXACT, NOT A PREFILTER, and that is the claim to check.
--- `verb_matches` is true iff callee == verb, OR full == verb, OR full ENDS WITH
--- '.' .. verb. So a call is keyed under its callee, its full name, and every
--- DOT-SUFFIX of its full name — `window.chrome.send` under `chrome.send` and
--- `send`. Those three cases are the whole of `verb_matches`, so the index can
--- neither miss nor invent; `verb_matches` is still applied to each candidate,
--- which makes a bug here cost time rather than answers.
--- ⚠ ORDER IS PART OF THE OUTPUT. Handlers accumulate into `exports[key]` lists
--- and sites append to an edge's `at`, both in CALL ORDER, so candidate lists are
--- built and merged ASCENDING BY CALL INDEX. A set-union that lost the order
--- would produce a graph that is equal in content and different on disk.
local function verb_index(data)
    local by = {}
    local function put(k, i)
        if not k or k == '' then return end
        local l = by[k]
        if not l then l = {}; by[k] = l end
        if l[#l] ~= i then l[#l + 1] = i end
    end
    for i, c in ipairs(data.calls or {}) do
        put(c.callee, i)
        local f = c.full
        if f then
            put(f, i)
            local p = f:find('.', 1, true)
            while p do put(f:sub(p + 1), i); p = f:find('.', p + 1, true) end
        end
    end
    return by
end

--- Call indices a verb spec could match, ascending. `verb` is a name or a list.
--- Returns nil when the spec is unusable (empty/absent), meaning "scan them all"
--- — a refusal to narrow, never a silent empty result.
local function verb_candidates(idx, verb)
    if type(verb) ~= 'table' then
        if not verb or verb == '' then return nil end
        return idx[verb] or {}
    end
    if #verb == 0 then return nil end
    if #verb == 1 then return verb[1] ~= '' and (idx[verb[1]] or {}) or nil end
    local seen, out = {}, {}
    for _, v in ipairs(verb) do
        if not v or v == '' then return nil end
        for _, i in ipairs(idx[v] or {}) do
            if not seen[i] then seen[i] = true; out[#out + 1] = i end
        end
    end
    table.sort(out)
    return out
end

--- Iterate `calls` over a candidate index list, yielding (call index, call) just
--- as `callrec.each` does. `cand == nil` means the narrowing declined, so this
--- falls back to the full scan rather than to nothing.
local function each_candidate(calls, cand)
    if not cand then return ipairs(calls) end
    local k = 0
    return function ()
        k = k + 1
        local ci = cand[k]
        if ci then return ci, calls[ci] end
    end
end

local function verb_matches(c, verb)
    if type(verb) == 'table' then
        for _, v in ipairs(verb) do
            if verb_matches(c, v) then return true end
        end
        return false
    end
    return callrec.callee(c) == verb or callrec.full(c) == verb
        or (callrec.full(c) and c.full:sub(-#verb - 1) == '.' .. verb)
end

local argv = require 'cartograph.argv'

-- the argv index of logical argument i: a Lua `:` call records its receiver as argv[1] (argv.lua's header)
local function logical_index(c, i) return i + (callrec.method(c) and 1 or 0) end
local function logical_arg(c, i, ident)
    local j = logical_index(c, i)
    if j > argv.n(c) then return nil end
    -- `ident`: the key is an IDENTIFIER's own text — a stringifying macro (`#name` in `API_FCT(name)`) turns the
    -- identifier into the key string, so the name as written IS the key
    if ident then
        local a = argv.at(c, j)
        -- ⚠ `func` TOO: the macro stringifies the identifier AS WRITTEN, whatever it resolves to. MEASURED on the whole
        -- luanti tree: 6 of 154 `API_FCT(name)` keys (line_of_sight, compress, gettext, …) resolved to a same-named C++
        -- function elsewhere, so the arg read as `func`, the key was lost — on BOTH sides of peergate (they share this
        -- scan), so the gate still matched 284/284. Only the registration count dropping (154 -> 148) showed it.
        if a and (a.k == 'local' or a.k == 'callable' or a.k == 'func') and a.name then return a.name end
    end
    return argv.str(c, j)
end

--- The call's own source text, bounded by its paren balance — scanning
--- past the statement picks up the next definition as a phantom.
--- `data` is the graph (its transport and roots name the file — CART-2277); `lines` a line reader's result for
--- the call's file, when the caller already has one.
function M.call_text(data, c, lines)
    if not lines then
        lines = require('cartograph.source').line_reader(data)(callrec.file(c))
        if not lines then return '' end
    end
    local text, depth, opened = '', 0, false
    for l = callrec.line(c) + 1, math.min(callrec.line(c) + 12, #lines) do
        local chunk = lines[l]
        text = text .. chunk .. '\n'
        for ch in chunk:gmatch('[()]') do
            if ch == '(' then
                depth = depth + 1
                opened = true
            else
                depth = depth - 1
            end
        end
        if opened and depth <= 0 then break end
    end
    return text
end

--- ★ THE DEF INDEX, EXPORTED FOR THE SAME REASON AS handler_by_module: a
--- second carrier must resolve against the IDENTICAL index, tail rule included,
--- or the two carriers disagree about which names are ambiguous.
---@return table  name -> { node, … }
function M.def_index(data)
    local exact, tails = {}, {}
    for _, n in ipairs(data.nodes) do
        if n.kind == 'function' or n.kind == 'method' then
            exact[n.name] = exact[n.name] or {}
            table.insert(exact[n.name], n)
            local tail = n.name:match('([%w_]+)$')
            if tail and tail ~= n.name then
                tails[tail] = tails[tail] or {}
                table.insert(tails[tail], n)
            end
        end
    end
    -- a unique tail resolves too (Worker::work findable as 'work')
    for tail, list in pairs(tails) do
        if #list == 1 and not exact[tail] then exact[tail] = list end
    end
    -- the AMBIGUOUS tails too, as a second value: a handler derived by PATTERN (`l_%s`) is disambiguated by the
    -- registering call's own file (handler_by_module), which needs every candidate, not only a unique one
    return exact, tails
end

--- ★★ THE HANDLER RESOLUTION, EXPORTED BECAUSE A SECOND CARRIER NEEDS IT
--- (CART-0846). Given the def index, a function NAME and optionally the MODULE
--- that owns it, return the one node id or nil.
--- ⚠ A SEPARATE ARGUMENT MAY NAME THE HANDLER'S MODULE (CART-0226). erlang
--- registers `add_iq_handler(Component, Host, NS, mod_mam, process_iq_v0_3)` —
--- the handler is a PAIR, and the function atom alone is hopeless: `process_iq`
--- is defined by a dozen modules, so the uniqueness test refuses every one of
--- them. With the module in hand the candidate set is one file, and a name that
--- is ambiguous corpus-wide is unique inside it.
--- ⚠ IT DISAMBIGUATES, IT NEVER WIDENS: a module naming no file we have leaves
--- the candidates untouched, so an unknown module cannot turn a refusal into a
--- guess.
--- ★ EXPORTED RATHER THAN COPIED. erlang's SECOND registration carrier — a
--- `{iq_handler, …}` tuple returned from a callback — resolves its handler by
--- the same (name, module) pair, and "a probe and a verb that compute the same
--- thing SEPARATELY will disagree, and the disagreement will be discovered by a
--- reader who trusts the wrong one" (holes.lua's own reason for existing).
---@param exact table  name -> { node, … }, from M.def_index
---@param name string|nil
---@param mod string|nil  the module's basename, when a carrier names one
---@return string|nil  the resolved node id
function M.handler_by_module(exact, name, mod)
    local cands = name and exact[name] or nil
    if cands and mod and mod ~= '' then
        local fit
        for _, nd in ipairs(cands) do
            if (nd.file or ''):match('([^/]+)%.[%w]+$') == mod then
                fit = fit == nil and nd or false
            end
        end
        if fit then cands = { fit } end
    end
    if name and cands and #cands == 1 then return cands[1].id end
    return nil
end

--- Resolve the handler of an export call: a resolved function argv first,
--- then a textual scan of the call's source for a qualified/plain function
--- name (the &Class::Method inside base::BindRepeating spans lines).
local HANDLER_SHAPES = { '&([%w_]+::[%w_]+)', '([%w_]+::[%w_]+)', [=[%[[^%]]-,%s*['"]([%w_]+)['"]%s*%]]=],
    [=[array%s*%([^%)]-,%s*['"]([%w_]+)['"]]=], '&([%w_]+)' }
local function find_handler(c, lines_of, exact, export, tails, disc)
    -- ★ A DISCOVERED BINDING LINKS ONLY THROUGH THE GRAPH'S OWN RESOLUTION OF THE ARGUMENT (CART-2084). Discovery
    -- REPORTS a registry from call shapes; to LINK, the handler argument must be a function VALUE the extractor's
    -- binder-aware upgrade already resolved (`a.to`, CART-1498 / CART-1969) — never a NAME looked up here. On our own
    -- tree a discovered `answer(<fn>, <name>)` read `agent.answer(store, 'graph_info')` as registering a function named
    -- `store`, and the name lookup linked every caller's `store` parameter to irinterp.lua's local `store`: 283 of 287
    -- discovery-only edges. Declared bindings keep every fallback below; a discovered one stops here
    if disc then
        -- An IDENTIFIER argument resolves only by its BINDER (treesitter._arg_is_fn, CART-1715: a parameter never, an
        -- inner local only to a function its own file declares at or after it) and only to a function VALUE
        -- (_arg_may_name, CART-1969); a STRING / ARRAY callable (`callable`: php's 'fn', [$obj, 'm']) names its function
        -- by the language's own rule. Every candidate is in the CALL's language — php's 'log' had linked a lua `log`
        local ts = require 'cartograph.providers.treesitter'
        local cfile = callrec.file(c)
        local lang = cfile and ts.lang_of(cfile)
        local function by_name(a)
            local cands = {}
            for _, nd in ipairs((a.name and exact[a.name]) or {}) do
                if ts.lang_of(nd.file or '') == lang and (a.k == 'callable'
                    or (ts._arg_is_fn(a.bd, cfile, nd) and ts._arg_may_name(cfile, nd))) then
                    cands[#cands + 1] = nd
                end
            end
            return #cands == 1 and cands[1].id or nil
        end
        local function resolve(a)
            if not a then return nil end
            if a.to then return a.to end
            if a.k == 'local' or a.k == 'callable' then return by_name(a) end
            return nil
        end
        if export.fn then return resolve(argv.at(c, export.fn + (callrec.method(c) and 1 or 0))) end
        for i = 1, argv.n(c) do
            local h = resolve(argv.at(c, i))
            if h then return h end
        end
        return nil
    end
    -- ★ A HANDLER DERIVED FROM THE KEY BY PATTERN (plan step 7, 9c): luanti registers its Lua API with a MACRO,
    -- `#define API_FCT(name) registerFunction(L, #name, l_##name, top)` — the key is the stringified identifier and
    -- the handler the token-pasted `l_<name>`. `export.handler = 'l_%s'` names that rule; the handler is the
    -- definition of that name (exact, else among the ambiguous tails) IN THE REGISTERING CALL'S OWN FILE when several
    -- classes define it — it disambiguates, it never widens (handler_by_module's rule).
    if export.handler then
        local key = export.name and logical_arg(c, export.name, export.ident)
        if not key or key == '' then return nil end
        local name = export.handler:format(key)
        local pool = { [name] = exact[name] or (tails and tails[name]) }
        local mod = (callrec.file(c) or ''):match('([^/]+)%.[%w]+$')
        return M.handler_by_module(pool, name, mod)
    end
    if export.fn then
        local off = callrec.method(c) and 1 or 0
        local a = argv.at(c, export.fn + off)
        if a then
            if a.k == 'func' and a.to then return a.to end
            local name = a.k == 'lit' and a.v or a.k == 'local' and a.name
                or a.k == 'callable' and a.name
            -- ★★ A SEPARATE ARGUMENT MAY NAME THE HANDLER'S MODULE (CART-0226).
            -- erlang registers `add_iq_handler(Component, Host, NS, mod_mam,
            -- process_iq_v0_3)` — the handler is a pair, and the function atom
            -- alone is hopeless: `process_iq` is defined by a dozen modules, so
            -- the uniqueness test below refuses every one of them. With the module
            -- in hand the candidate set is one file, and a name that is ambiguous
            -- corpus-wide is unique inside it.
            -- ⚠ IT DISAMBIGUATES, IT NEVER WIDENS: a module that names no file we
            -- have leaves the candidates untouched, so an unknown module cannot
            -- turn a refusal into a guess.
            local mn
            if export.mod then
                local m = argv.at(c, export.mod + off)
                mn = m and (m.k == 'lit' and m.v or m.k == 'local' and m.name)
            end
            local hit = M.handler_by_module(exact, name, mn)
            if hit then return hit end
            -- an inline closure or unresolvable callable: don't fall through
            -- to the textual scan, it would grab neighbouring names
            if a.k ~= 'expr' then return nil end
        end
    end
    for i = 1, argv.n(c) do
        local a = argv.at(c, i)
        if a.k == 'func' and a.to then return a.to end
    end
    for i = 1, argv.n(c) do
        local a = argv.at(c, i)
        if (a.k == 'local' or a.k == 'callable') and a.name and exact[a.name]
            and #exact[a.name] == 1 then
            return exact[a.name][1].id
        end
    end
    -- the shapes a handler takes in an argument the steps above did not resolve — `&fn`, `&Cls::m`, `Cls::m`, an
    -- array callable ([$obj, 'method'] / array($obj, 'method')) naming the METHOD — read from that argument's OWN
    -- bytes (argv.text), the declared handler argument when the binding names one. CART-2277: this had scanned the
    -- call's whole line and the lines below it, so the call's own callee (`User::checkPermission(`) or a neighbour's
    -- argument read as the handler.
    local ls = lines_of(callrec.file(c))
    if not ls then return nil end
    local fi = export.fn and (export.fn + (callrec.method(c) and 1 or 0)) or nil
    for i = 1, argv.n(c) do
        local a = argv.at(c, i)
        local text = (not fi or i == fi) and argv.text(c, i, ls)
        if text then
            for _, pat in ipairs(HANDLER_SHAPES) do
                for name in text:gmatch(pat) do
                    local hit = exact[name]
                    if hit and #hit == 1 then return hit[1].id end
                end
            end
        end
    end
    return nil
end

--- The bindings actually in force for a graph: config (or defaults) plus
--- discovered registries (config.discover), deduped by export verb.
--- ★ EVERY HANDLER A PROFILE IDIOM REGISTERS (CART-1935): `script.on_event(id, handler)`, `on_init(handler)`,
--- `remote.add_interface(name, { f = function … end, g = h })` — every FUNCTION-VALUED argument, whatever position: an
--- inline closure (the callback upgrade's `a.to`), a named / local / dotted function by its unique full name, and a
--- TABLE — a local whose value is a constructor, or a constructor written in place — by the functions defined inside it.
--- The template names the idiom and its key, not which argument is the callable, and the platform's own API is
--- what calls every function it is handed. -> list of node ids
local function atr_in(outer, inner) -- (inner lies within outer: positions compared as (line, column))
    local A = require 'cartograph.at'
    local function le(l1, c1, l2, c2) return l1 < l2 or (l1 == l2 and c1 <= c2) end
    return le(A.sl(outer), A.sc(outer), A.sl(inner), A.sc(inner)) and le(A.el(inner), A.ec(inner), A.el(outer), A.ec(outer))
end
function M.profile_handlers(data, c, exact, byfile)
    local out, seen = {}, {}
    local function add(id) if id and not seen[id] then seen[id] = true; out[#out + 1] = id end end
    local file = callrec.file(c)
    local function inside(f, r) -- (every function / method defined inside range r of file f)
        for _, n in ipairs(byfile(f)) do
            if (n.kind == 'function' or n.kind == 'method') and n.range and atr_in(r, n.range) then add(n.id) end
        end
    end
    local off = callrec.method(c) and 2 or 1
    for j = off, argv.n(c) do
        local a = argv.at(c, j)
        if a.k == 'func' and a.to then add(a.to)
        elseif (a.k == 'local' or a.k == 'callable' or a.k == 'field') and a.name and exact[a.name] and #exact[a.name] == 1 then
            local nd = exact[a.name][1]
            if nd.kind == 'function' or nd.kind == 'method' then add(nd.id)
            elseif nd.range and nd.file then inside(nd.file, nd.range) end -- (a table bound to a name: its functions)
        elseif a.k == 'local' and a.name and file then
            -- (a LOCAL table the definition index does not hold — `local config_interface = { … }`: the one variable of
            -- that name in the call's own file, by the functions defined inside its value)
            local v
            for _, n in ipairs(byfile(file)) do
                if n.kind == 'var' and n.name == a.name and n.range then if v then v = false; break end; v = n end
            end
            if v then inside(file, v.range) end
        elseif a.k == 'ctor' and file then
            local r = argv.range and argv.range(c, j)
            if r then inside(file, r) end
        end
    end
    return out
end

--- The ACTIVE PROFILE's registry idioms, as export-only bindings (CART-0226).
---
--- User design: "I think the profiles should supply certain templates to turn
--- suggestions into lints." greenspun GUESSES a registry from call sites; a declared
--- API export KNOWS the shape from its signatures, so the environment can state its
--- own idioms and a discovered one that matches is correct platform usage rather than
--- an ad-hoc reimplementation. tools/factoriodistill derives them (7 on lua-factorio:
--- add_command, add_interface, on_event, on_init, on_load, on_configuration_changed,
--- on_nth_tick) and the hand profile republishes them.
---
--- EXPORT-ONLY, DELIBERATELY. Most of these are ENGINE-DISPATCHED: nothing in mod code
--- imports `script.on_event`, the game does. `M.default_bindings` entries all pair an
--- export with an importer because they describe language BOUNDARIES; a platform idiom
--- often has no second side, and inventing one would fabricate links.
--- WHERE THAT LEAVES THE GRAPH: link() skips a binding with no import side (see there),
--- so this changes no edges today. The registration→handler ref that `script.on_event(
--- id, handler)` implies is a REAL edge we do not yet have, and claiming it is a
--- deliberate separate step — it moves the open graph, so it needs a cache VERSION bump
--- and a gate re-save rather than riding along here.
local function profile_bindings(data)
    -- (every runtime the graph applies: one, or a polyglot root's boundaries' — CART-2108)
    local out = {}
    local ok, pm = pcall(require, 'cartograph.spec.profile')
    if not ok then return out end
    for _, name in ipairs(require('cartograph.boundary').runtimes_of(data)) do
        local prof = pm.load(name)
        for _, t in ipairs((prof or {}).templates or {}) do
            out[#out + 1] = { export = { verb = t.verb, name = t.key or 1 },
                -- provenance: which profile declared it, and what kind of idiom it is, so a
                -- consumer can say "this IS the platform's registry" rather than just
                -- suppressing a finding silently
                template = t, profile = name }
        end
    end
    return out
end

--- Every binding in effect: the built-in language BOUNDARIES, the active profile's own
--- IDIOMS, the user's additions, and finally whatever discovery proposes.
---
--- THE COMBINING RULE IS UNION WITH FIRST-DECLARED-WINS, stated because two functions
--- deciding this differently is how the shape/profile stamping gap happened
--- (CART-0218). Order matters only for the discovery guard below: a verb already
--- declared by ANY tier is not proposed again.
---
--- `cfg.bindings` NOW COMPOSES instead of replacing, which is what its own
--- documentation always said — config.lua:44-48 reads "nil = the defaults … Add your
--- own", while the code was `cfg.bindings or M.default_bindings`, so declaring one
--- binding silently dropped chromium WebUI, guile gsubr, lua_register and wordpress
--- hooks. Same dispose-vs-extend confusion the packs axis got right by declaring it.
--- Set `cfg.bindings_only = true` for the old replace-everything behaviour.
function M.effective_bindings(data)
    local cfg = require('cartograph.config')
    local bindings = {}
    if not cfg.bindings_only then
        vim.list_extend(bindings, M.default_bindings)
        vim.list_extend(bindings, profile_bindings(data))
    end
    vim.list_extend(bindings, cfg.bindings or {})
    if cfg.discover ~= false then
        local have = {}
        for _, b in ipairs(bindings) do
            for _, v in ipairs(type(b.export.verb) == 'table'
                and b.export.verb or { b.export.verb }) do
                have[v] = true
            end
        end
        for _, b in ipairs(require('cartograph.greenspun').registries(data)) do
            if not have[b.export.verb] then bindings[#bindings + 1] = b end
        end
    end
    return bindings
end

--- Link a graph's cross-language boundaries in place.
---@param data table  neutral-schema graph (mutated)
---@param bindings table?  defaults to config.bindings or M.default_bindings
---@return { links:integer, exports:integer, unresolved:integer }
--- opts.touched (optional): the files whose graph this link changed beyond the edges it adds from functions — the
--- module-level calls it resolves get their region edges here, and their files are marked (refresh's O(diff) account)
function M.link(data, bindings, opts)
    bindings = bindings or require('cartograph.config').bindings
        or M.default_bindings
    local newly_module = {}
    local coop = require 'cartograph.coop' -- tick() yields under coop.run; else no-op
    local exact, tails = M.def_index(data)
    local refEdge = {}
    for _, e in ipairs(data.edges) do
        if e.kind == 'ref' then refEdge[e.from .. '\31' .. e.to] = e end
    end
    -- ★ IDEMPOTENT OVER EXISTING EDGES (refresh's contract for its post-splice passes): link runs on EVERY save, and
    -- appended its sites again each time — `fn_at -> territory.lang` held 3, 6, 9 copies of one site after 1, 2, 3
    -- saves (refresh-parity, CART-1439). A site the edge held BEFORE this link is matched, as a MULTISET (two calls on
    -- one line stay two), and not appended again.
    local atr = require 'cartograph.at'
    local site_state = {}
    local function fresh_site(e, at)
        local st = site_state[e]
        if not st then st = { base = #e.at, used = {} }; site_state[e] = st end
        for j = 1, st.base do
            local x = e.at[j]
            if not st.used[j] and (rawequal(x, at) or (atr.sl(x) == atr.sl(at) and atr.sc(x) == atr.sc(at)
                and atr.el(x) == atr.el(at) and atr.ec(x) == atr.ec(at))) then
                st.used[j] = true
                return false
            end
        end
        return true
    end
    -- ★ A DISCOVERED BINDING'S KEY MATCH IS ITSELF A HYPOTHESIS (CART-0725). For a declared binding (a boundary, a
    -- profile idiom, the user's own) the key relation was ASSERTED, so it outranks a name match: the edge is `xlang`
    -- and its `inferred` is cleared. A binding greenspun DISCOVERED is a name/shape guess, and promoting its key match
    -- above name hypotheses is circular — on our own lua/ it minted 34 edges, every one wrong, and ladder counted each
    -- as PROVEN through `xlang`. Its edges stay inferred and say where they came from (`xdisc`), never `xlang`; an edge
    -- that already existed keeps whatever standing it had.
    local function addref(from, to, at, disc)
        local k = from .. '\31' .. to
        local e = refEdge[k]
        if not e then
            e = { from = from, to = to, kind = 'ref', at = {} }
            if disc then e.xdisc, e.inferred = true, true else e.xlang = true end
            refEdge[k] = e
            data.edges[#data.edges + 1] = e
        end
        -- (the key match outranks a name hypothesis — and is ON the edge, whoever made it first: a pin's edge is made
        -- before the key matching runs, and it stayed `decl` only, below the rung the code proved, CART-2334)
        if not disc then e.inferred = nil; e.xlang = true end
        e.declonly = nil -- (a key match joins a pinned edge: the pin is no longer its only evidence, CART-1925)
        if at and fresh_site(e, at) then e.at[#e.at + 1] = at end
        return e
    end
    -- ★ A PIN'S EDGE IS DECLARED, NOT KEY-MATCHED (CART-0610). The pin loop below used addref, so a target A PERSON
    -- TYPED became `xlang = true` — the 3rd rung, above typed and stdlib — and ladder.lua's proven set (xlang or proven)
    -- reported the pinned call as PROVEN. A supplied fact gets its own rung, `declared`; a key match on the same edge —
    -- before or after the pin (the pin loop runs FIRST, addref joins its edge) — sets its own (stronger) flag too,
    -- because the rung is the highest flag set (CART-2334).
    local function addpin(from, to, at)
        local k = from .. '\31' .. to
        local e = refEdge[k]
        if not e then
            -- (made FOR the pin: its only evidence — a finding resting on it rests on a person's assertion, CART-1925)
            e = { from = from, to = to, kind = 'ref', at = {}, declonly = true }
            refEdge[k] = e
            data.edges[#data.edges + 1] = e
        end
        e.decl = true
        if at and fresh_site(e, at) then e.at[#e.at + 1] = at end
    end
    local regEdge = {}
    for _, e in ipairs(data.edges) do
        if e.kind == 'reg' then regEdge[e.from .. '\31' .. e.to] = e end
    end
    local function addreg(from, to, at, disc)
        if not from or not to then return end
        local k = from .. '\31' .. to
        local e = regEdge[k]
        if not e then
            e = { from = from, to = to, kind = 'reg', at = {}, xlang = (not disc) or nil, xdisc = disc or nil }
            regEdge[k] = e
            data.edges[#data.edges + 1] = e
        end
        if at and fresh_site(e, at) then e.at[#e.at + 1] = at end
        return e
    end
    -- the site a key anchors at: inside the argument it came from (M.key_ranger, CART-2273)
    local key_range = M.key_ranger(data)
    local lines_of = require('cartograph.source').line_reader(data) -- (find_handler's call text, CART-2277)

    local stats = { links = 0, exports = 0, unresolved = 0, pinned = 0 }
    -- human declarations outrank everything: a pin names the target of a
    -- dynamic call site the analysis cannot see. Durable pins anchor by
    -- (file, enclosing fn NAME, callee text) — the refs discipline, no
    -- line numbers, so they survive edits. { file, line, to } is the
    -- legacy shape. A pin that attaches to nothing complains loudly:
    -- a silently-inert declaration is worse than none.
    for _, pin in ipairs(require('cartograph.config').pins or {}) do
        local target = exact[pin.to]
        if target and #target > 1 and pin.to_file then
            -- a target-qualified pin (from a refusal): the name is
            -- ambiguous by construction, so the file disambiguates
            local one
            for _, t in ipairs(target) do
                if t.file == pin.to_file then one = one and false or t end
            end
            target = one or nil
        else
            target = target and #target == 1 and target[1]
        end
        local hit = 0
        if target then
            local fnids -- ids of the pin's enclosing function, by name
            if pin.fn then
                fnids = {}
                for _, n in ipairs(data.nodes) do
                    if n.file == pin.file and n.name == pin.fn
                        and (n.kind == 'function' or n.kind == 'method') then
                        fnids[n.id] = true
                    end
                end
            end
            for _, c in callrec.each(data) do
                local match
                if pin.callee then
                    match = callrec.file(c) == pin.file and callrec.callee(c) == pin.callee
                        and (fnids and (callrec.fn(c) and fnids[callrec.fn(c)] or false)
                            or (not fnids and not callrec.fn(c))) -- fn-less = top level
                else -- legacy line anchor
                    match = callrec.file(c) == pin.file and callrec.line(c) == pin.line - 1
                end
                if match then
                    callrec.set(c, 'to', target.id)
                    callrec.set(c, 'dynamic', nil)
                    -- (the SITE says it was supplied: the edge's `decl` flag is shared with every other site of the
                    -- same caller -> target, so only the record can tell `why` which one a person typed, CART-2270)
                    callrec.set(c, 'pin', true)
                    if callrec.fn(c) then addpin(callrec.fn(c), target.id,
                        key_range(c, pin.to)) end
                    hit = hit + 1
                    stats.pinned = stats.pinned + 1
                end
            end
        end
        if hit == 0 then
            vim.notify(('cartograph: pin -> %s did not attach: %s'):format(
                tostring(pin.to),
                not target
                    and ('no unique function named %q in the graph')
                        :format(tostring(pin.to))
                    or pin.callee
                    and ('no call of %s%s in %s'):format(pin.callee,
                        pin.fn and (' inside ' .. pin.fn) or ' at top level',
                        pin.file)
                    or ('%s:%d moved? re-pin from the trace')
                        :format(pin.file, pin.line or 0)),
                vim.log.levels.WARN)
        end
    end
    -- built on first use, not up front: a binding set with no import side does
    -- no scanning, and paying for an index nobody reads is the mistake the
    -- greenspun memo's placement already cost a measurement over.
    local vidx
    local function idx()
        if not vidx then vidx = verb_index(data) end
        return vidx
    end
    local nbyfile -- (file -> its nodes, for a registered table's functions: CART-1935)
    local function byfile(f)
        if not nbyfile then
            nbyfile = {}
            for _, n in ipairs(data.nodes) do if n.file then local l = nbyfile[n.file]; if not l then l = {}; nbyfile[n.file] = l end; l[#l + 1] = n end end
        end
        return nbyfile[f] or {}
    end
    for _, b in ipairs(bindings) do
        coop.tick()
        local disc = b.discovered or nil -- (greenspun.registries stamps its proposals; CART-0725)
        -- A BINDING WITH NO IMPORT SIDE IS A DECLARATION, NOT A LINK (CART-0226): a
        -- profile's registry idiom is usually engine-dispatched, so there is no
        -- importer in the corpus to link to. Skipping it here is also what stops
        -- `b.import.verb` below from indexing nil — greenspun.audit already guards the
        -- same way (`if b.import and …`), so the two agree about what a one-sided
        -- binding means.
        -- ★★★ THE EXPORT SCAN RUNS FOR EVERY BINDING, ONE-SIDED OR NOT
        -- (CART-0226). It used to sit inside the import gate below, so a
        -- profile's registry idiom — `script.on_event(id, handler)`, which is
        -- engine-dispatched and has no importer in the corpus — was skipped
        -- entirely and its handler edge was never made. The comment on
        -- `M.profile_bindings` called that out as "a REAL edge we do not yet
        -- have"; this is it. LINKING still needs two sides. REGISTERING does not:
        -- "something outside the call graph invokes this function" is true the
        -- moment the registration is seen, and it is the alibi that keeps a
        -- handler off every dead-code list.
        local exports = {}
        local allcalls = data.calls or {}
        -- ★★★ AN EXPORT SIDE THAT IS A DECLARATION, NOT A CALL (CART-0825). Every
        -- binding above finds its export by scanning for a registering VERB,
        -- because in those boundaries the registration IS a call. A gRPC service
        -- is the other shape: the contract is DECLARED, in a .proto file, and
        -- `cartograph.proto` has already minted one `method` node per rpc
        -- carrying the exact wire path the runtime dispatches on. There is no
        -- call to find — the export exists as a node before any code runs.
        -- ⚠ THIS IS THE THIRD RUNG OF THE REGISTRATION RELATION and it was
        -- predicted: [[cartograph-registration-relation]] records one relation
        -- implemented three times with the RUNG decided by the syntactic
        -- carrier, and CART-0226 established that registering needs one side
        -- where linking needs two. A declared export is that idea's mirror —
        -- the side that exists without a call site — and the XMPP macro join
        -- wants exactly the same extension, which is why it lives here rather
        -- than in a parallel joiner.
        if b.export.nodes then
            for _, n in ipairs(data.nodes) do
                local mark = n[b.export.nodes]
                if mark and (not b.export.mark or mark == b.export.mark) then
                    local k = n[b.export.key or 'name']
                    if k then
                        exports[k] = exports[k] or {}
                        table.insert(exports[k], n.id)
                        stats.exports = stats.exports + 1
                    end
                end
            end
        else
        for ci, c in each_candidate(allcalls, verb_candidates(idx(), b.export.verb)) do
            if ci % 8192 == 0 then coop.tick() end
            if verb_matches(c, b.export.verb) then
                -- ⚠ A KEY IS REQUIRED TO LINK AND NOT TO REGISTER. A hook idiom
                -- (`script.on_init(handler)`) names no key at all, and demanding
                -- one dropped the whole class before it reached find_handler.
                local key = b.export.name and logical_arg(c, b.export.name, b.export.ident) or nil
                if key == '' then key = nil end
                -- ★ A PROFILE IDIOM REGISTERS WITHOUT A KEY (CART-1935): `script.on_event(defines.events.X, h)` keys by a
                -- value no literal holds, and `on_init(h)` has none — `t.key or 1` made every hook keyed — so all but
                -- the literal-keyed calls were dropped (1 of ~30 on_event on bravest-new-world). Its handlers are every
                -- function-valued argument (M.profile_handlers), and each edge says which idiom made it (`idiom`)
                local hs
                if b.template then hs = M.profile_handlers(data, c, exact, byfile)
                elseif key or not b.export.name then
                    local h1 = find_handler(c, lines_of, exact, b.export, tails, disc)
                    hs = { h1 }
                    if not h1 then stats.unresolved = stats.unresolved + 1 end
                else hs = {} end
                if b.template and #hs == 0 then stats.unresolved = stats.unresolved + 1 end
                for _, h in ipairs(hs) do
                    if h then
                        if key then
                            exports[key] = exports[key] or {}
                            table.insert(exports[key], h)
                        end
                        stats.exports = stats.exports + 1
                        -- the registration itself references the handler
                        local from = callrec.fn(c)
                        local idiom = b.template and (b.export.verb) or nil
                        -- (the SITE: the key's range, else — a keyless idiom registration — the call's own, so every
                        -- idiom edge says where it was registered)
                        local site = key and key_range(c, key, logical_index(c, b.export.name)) or (idiom and c.at) or nil
                        if from then
                            local e = addref(from, h, site, disc)
                            if idiom then e.idiom = idiom end
                        else
                            -- ★ A TOP-LEVEL REGISTRATION IS THE MODULE'S. Most of
                            -- them are: a factorio mod's control.lua registers its
                            -- handlers at load, an ejabberd module from a `start`
                            -- that is itself top-level. `reg` is the edge kind
                            -- store.lua already defines for exactly this — "the fn
                            -- is kept alive by `from` (a module, dispatch table)",
                            -- readable both ways — and it is what the callback
                            -- mirror in the resolver already emits when a call has
                            -- no enclosing function.
                            local e = addreg(callrec.file(c), h, site, disc)
                            if idiom and e then e.idiom = idiom end
                        end
                        stats.registered = (stats.registered or 0) + 1
                    end
                end
            end
        end
        end -- the declared-export branch
        -- the KEYS this band registers, for a caller linking ACROSS bands (federation, CART-1160 step 9c): the
        -- exporting band's own registrations are its ports' partners
        stats.keys = stats.keys or {}
        for k, hs in pairs(exports) do stats.keys[k] = hs end
        if b.import and (b.import.verb or b.import.any_call) then
        if next(exports) then
            -- the import side is either a named verb (index by that) or
            -- `any_call`, where the EXPORTED KEYS are themselves the callable
            -- names — so the candidates are the calls whose callee is one of the
            -- keys, which is the same index read with a different key set.
            local icand
            if b.import.verb then
                icand = verb_candidates(idx(), b.import.verb)
            else
                local ks = {}
                for k in pairs(exports) do ks[#ks + 1] = k end
                icand = verb_candidates(idx(), ks)
            end
            -- ★ WHICH importer verb matched, when the key position is per-verb.
            -- `import.names` (CART-0788) gives each importer its own argument
            -- position, because they genuinely differ — one shared position read
            -- the wrong argument for every importer that disagreed, and those
            -- simply never linked. Falls back to `name` for the declared
            -- bindings, which are hand-written with one position for the set.
            local names = b.import.names
            local function key_pos(c)
                if not names then return b.import.name or 1 end
                for _, v in ipairs(b.import.verb) do
                    if verb_matches(c, v) then return names[v] or b.import.name or 1 end
                end
                return b.import.name or 1
            end
            for ci, c in each_candidate(allcalls, icand) do
                if ci % 8192 == 0 then coop.tick() end
                local hs, key, kai
                if b.import.verb and verb_matches(c, b.import.verb) then
                    kai = logical_index(c, key_pos(c))
                    key = logical_arg(c, key_pos(c))
                    hs = key and key ~= '' and exports[key]
                elseif b.import.any_call and not callrec.to(c) and exports[callrec.callee(c)] then
                    key = callrec.callee(c)
                    hs = exports[key]
                end
                -- ★ A DISCOVERED BINDING LINKS WITHIN ONE LANGUAGE FAMILY (CART-0826). A registry greenspun discovered is
                -- an IN-PROCESS table (`query.addEventListener('change', onChange)`), and a key literal in another
                -- language's call cannot reach it: once go string arguments became literals, Go-RED's
                -- `propertyType(…, "change")` in mapping.go linked to theme.ts's onChange. A DECLARED boundary (grpc's
                -- wire path, a profile idiom) crosses languages by design and is untouched
                if hs and disc then
                    local cf, keep = callrec.file(c), {}
                    for _, h in ipairs(hs) do
                        local hf = h:match('^(.-)::')
                        if hf and cf and require('cartograph.providers.treesitter')._same_family(hf, cf) then keep[#keep + 1] = h end
                    end
                    hs = #keep > 0 and keep or nil
                end
                if hs then
                    -- a single handler is a descend target; a fan-out keeps
                    -- c.to empty (edges carry it, callers views show sites)
                    if #hs == 1 then
                        -- (a module-level call newly resolved here is OWNED below, now — not one relink later: CART-1474)
                        if not callrec.to(c) and not callrec.fn(c) then newly_module[#newly_module + 1] = c end
                        if not callrec.to(c) then
                            c.to = hs[1]
                            if disc then c.inferred = true end -- (a discovered binding's resolution is a hedge)
                        end
                    end
                    if callrec.fn(c) then
                        for _, h in ipairs(hs) do
                            addref(callrec.fn(c), h, key_range(c, key, kai), disc)
                        end
                    end
                    stats.links = stats.links + 1
                end
            end
        end
        end
    end
    stats.served = M.grpc_serve(data, addref)
    stats.owned = require('cartograph.providers.treesitter').own_module_calls_of(data, newly_module, opts and opts.touched)
    return stats
end

--- ★★★ THE SERVER SIDE OF THE gRPC CONTRACT: rpc -> the method that ANSWERS it (CART-0833). The client side joins on
--- the wire path its stub passes as a literal; the server side had nothing — `contract -> source` was ZERO on
--- microservices-demo. A NAME match (`PlaceOrder` + its request type) is no key: the generated client stub and
--- `Unimplemented*Server` carry both, a client helper `shipOrder` case-folds onto ShipOrder, and the health `Check`
--- methods are not what the mains register. The REGISTRATION is the key, and every hop is a fact the graph holds:
---   a DESCRIPTOR  a var whose literal (`data`, CART-0826) has `ServiceName` and `Methods[] { MethodName, Handler }` —
---                 grpc-go's `<Svc>_ServiceDesc`; "/" .. ServiceName .. "/" .. MethodName is the wire path, literal
---   its REGISTER  the function that USES the descriptor — the generated `Register<Svc>Server`
---   a CALL of it  resolved by its import path to the module's own copy (CART-2321), its LAST argument the server
---                 value, typed by its binder (`svc := new(checkoutService)` -> `ty`, CART-2322)
---   the METHOD    `<ty>.<MethodName>` in the calling package's directory — go's method set, by its name
--- Every rpc node with that wire path (the contract is vendored: one per copy, as the client side fans out) gets a
--- `ref` to the method, on the client side's rung (`xlang`). An untyped server value, or no such method, links nothing.
function M.grpc_serve(data, addref)
    local wires = {}
    for _, n in ipairs(data.nodes or {}) do
        if n.pb == 'rpc' and n.wire then wires[n.wire] = wires[n.wire] or {}; table.insert(wires[n.wire], n.id) end
    end
    if not next(wires) then return 0 end
    local desc = {} -- var id -> { wire -> method name }
    for _, n in ipairs(data.nodes) do
        local d = n.kind == 'var' and type(n.data) == 'table' and n.data
        if d and type(d.ServiceName) == 'string' and type(d.Methods) == 'table' then
            local ms = {}
            for _, m in ipairs(d.Methods) do
                if type(m) == 'table' and type(m.MethodName) == 'string' and type(m.Handler) == 'table' and m.Handler.ref then
                    ms['/' .. d.ServiceName .. '/' .. m.MethodName] = m.MethodName
                end
            end
            if next(ms) then desc[n.id] = ms end
        end
    end
    local reg = {} -- register fn id -> its descriptor's { wire -> method }
    for _, e in ipairs(data.edges) do
        -- (a function that READS the descriptor — `use` with the read bit, rw 1 / 3; one that only writes it registers nothing)
        if e.kind == 'use' and desc[e.to] and (e.rw or 1) % 2 == 1 then reg[e.from] = desc[e.to] end
    end
    local methods, infile = {}, {} -- dir \31 name -> method id; file \31 name -> method id
    for _, n in ipairs(data.nodes) do
        if n.kind == 'method' and n.file and n.name then
            local dir = n.file:match('^(.*)/[^/]*$') or ''
            methods[dir .. '\31' .. n.name] = n.id
            infile[n.file .. '\31' .. n.name] = n.id
        end
    end
    local cv, links = require('cartograph.callview').of(data), 0
    -- ★ THE PYTHON SERVER SIDE (CART-2323): grpc-python's generated `add_<Svc>Servicer_to_server(servicer, server)`
    -- holds the wire key itself — the service name a LITERAL (`method_handlers_generic_handler('pkg.Svc', …)`) and each
    -- method a FIELD of the servicer parameter (`unary_unary_rpc_method_handler(servicer.<M>, …)`, CART-2324). An
    -- ADDER is a function with a call passing a declared service name and calls passing `<param>.<M>` such that
    -- "/" .. service .. "/" .. M is a declared wire path. A resolved call of it passes, at that parameter's position, a
    -- value typed by its binder (CART-2325: a class of the caller's own module), and the rpc gets an xlang ref to
    -- `<Class>.<M>` in the caller's file. The method must be the class's OWN: an inherited one is not looked up.
    local services = {}
    for w in pairs(wires) do local sv = w:match('^/(.+)/[^/]+$'); if sv then services[sv] = true end end
    local byid = {}
    for _, n in ipairs(data.nodes) do byid[n.id] = n end
    local adders = {} -- fn id -> { svc = name, ms = { method -> param index } }
    for i = 1, cv.n do
        local fn = cv.get(i, 'fn')
        local f = fn and byid[fn]
        if f and type(f.params) == 'table' then
            local pidx = {}
            for k, pn in ipairs(f.params) do pidx[pn] = k end
            for j = 1, cv.argn(i) do
                local k, v = cv.aget(i, j, 'k'), cv.aget(i, j, 'v')
                if k == 'lit' and type(v) == 'string' and services[v] then
                    adders[fn] = adders[fn] or { ms = {} }; adders[fn].svc = v
                elseif k == 'field' then
                    local root, m = tostring(cv.aget(i, j, 'name') or ''):match('^([%w_]+)%.([%w_]+)$')
                    if root and pidx[root] then -- (a field of a PARAMETER: the servicer the caller passes)
                        adders[fn] = adders[fn] or { ms = {} }; adders[fn].ms[m] = pidx[root]
                    end
                end
            end
        end
    end
    for i = 1, cv.n do
        local a = adders[cv.get(i, 'to') or '']
        if a and a.svc then
            local file = cv.get(i, 'file') or ''
            for m, pi in pairs(a.ms) do
                local wire = '/' .. a.svc .. '/' .. m
                local ty = wires[wire] and pi <= cv.argn(i) and cv.aget(i, pi, 'ty')
                local impl = ty and infile[file .. '\31' .. ty .. '.' .. m]
                if impl then
                    for _, rpc in ipairs(wires[wire]) do addref(rpc, impl, nil, false); links = links + 1 end
                end
            end
        end
    end
    -- ★★ THE CONVENTION RUNG (CART-2326, the user's decision (a)): where the tree holds NO literal key, a server is
    -- linked by its generator's naming convention — LOUDLY: the edge is `inferred` (below xlang) and carries `conv`,
    -- the convention it rests on, which grpcjoin prints. JAVA: grpc-java's generated `<Svc>Grpc` is built at compile time,
    -- so only the implementation's clause names it — `class AdServiceImpl extends hipstershop.AdServiceGrpc.
    -- AdServiceImplBase` (data.extends_ext): the service `<pkg>.<Svc>`, and each rpc method by grpc-java's lowerCamel rule
    -- (GetAds -> getAds) on that class.
    local convEdge = {}
    for _, e in ipairs(data.edges) do if e.kind == 'ref' and e.conv then convEdge[e.from .. '\31' .. e.to] = e end end
    local function addconv(from, to, why)
        local k = from .. '\31' .. to
        local e = convEdge[k]
        if not e then
            for _, x in ipairs(data.edges) do if x.kind == 'ref' and x.from == from and x.to == to then e = x; break end end
        end
        if not e then
            e = { from = from, to = to, kind = 'ref', at = {}, inferred = true }
            data.edges[#data.edges + 1] = e
        end
        if not e.xlang then e.conv = why end -- (an exact key already made it: the convention adds nothing)
        convEdge[k] = e
        links = links + 1
    end
    local function lower_camel(m) return m:sub(1, 1):lower() .. m:sub(2) end
    local bysvc = {} -- service simple name -> { wire... }
    for w in pairs(wires) do
        local pkgsvc, m = w:match('^/(.+)/([^/]+)$')
        local sv = pkgsvc and pkgsvc:match('([%w_]+)$')
        if sv then bysvc[sv] = bysvc[sv] or {}; table.insert(bysvc[sv], { wire = w, svc = pkgsvc, m = m }) end
    end
    for _, x in ipairs(data.extends_ext or {}) do
        local pre, s1, s2 = tostring(x.written):match('^(.-)%.?([%w_]+)Grpc%.([%w_]+)ImplBase$')
        if s1 and s1 == s2 then
            for _, r in ipairs(bysvc[s1] or {}) do
                if pre == '' or r.svc == pre .. '.' .. s1 then
                    local impl = infile[x.file .. '\31' .. x.child .. '::' .. lower_camel(r.m)]
                    if impl then
                        for _, rpc in ipairs(wires[r.wire]) do
                            addconv(rpc, impl, ('grpc-java: %s extends %s; %s by the lowerCamel rule'):format(x.child, x.written, r.m))
                        end
                    end
                end
            end
        end
    end
    -- NODE: grpc-node loads the .proto at RUNTIME, so `server.addService(shopProto.CurrencyService.service, { convert })`
    -- names the service by a property path (`….<Svc>.service`) and each method by an object key in lowerCamel; the key's
    -- value names the handler (`convert`, `X.Y.bind(this)` -> X.Y), a function or method of the calling file. A service
    -- simple name declared under two packages is no key at all here: skipped.
    local svcpkgs = {}
    for sv, rs in pairs(bysvc) do
        local seen = {}
        for _, r in ipairs(rs) do seen[r.svc] = true end
        local n = 0
        for _ in pairs(seen) do n = n + 1 end
        svcpkgs[sv] = n
    end
    local fns = {}
    for _, n in ipairs(data.nodes) do
        if (n.kind == 'function' or n.kind == 'method') and n.file and n.name then fns[n.file .. '\31' .. n.name] = n.id end
    end
    for i = 1, cv.n do
        if cv.get(i, 'callee') == 'addService' and cv.argn(i) >= 2 and cv.aget(i, 1, 'k') == 'field' and cv.aget(i, 2, 'k') == 'ctor' then
            local path, pre = tostring(cv.aget(i, 1, 'name') or ''), tostring(cv.aget(i, 2, 'prefix') or '')
            local sv = path:match('([%w_]+)%.service$')
            if sv and svcpkgs[sv] == 1 then
                local keys = {}
                for kv in pre:gmatch('[^;]+') do local k, v = kv:match('^([^=]+)=(.+)$'); if k then keys[k] = v end end
                local file = cv.get(i, 'file') or ''
                for _, r in ipairs(bysvc[sv]) do
                    local key = lower_camel(r.m)
                    local impl = keys[key] and fns[file .. '\31' .. keys[key]]
                    if impl then
                        for _, rpc in ipairs(wires[r.wire]) do
                            addconv(rpc, impl, ('grpc-node: addService(%s, { %s: %s }); %s by the lowerCamel rule'):format(path, key, keys[key], r.m))
                        end
                    end
                end
            end
        end
    end
    for i = 1, cv.n do
        local ms = reg[cv.get(i, 'to') or '']
        local na = ms and cv.argn(i) or 0
        local ty = na > 0 and cv.aget(i, na, 'ty')
        if ty then
            local dir = (cv.get(i, 'file') or ''):match('^(.*)/[^/]*$') or ''
            for wire, mname in pairs(ms) do
                local impl = methods[dir .. '\31' .. ty .. '.' .. mname]
                if impl then
                    for _, rpc in ipairs(wires[wire] or {}) do addref(rpc, impl, nil, false); links = links + 1 end
                end
            end
        end
    end
    return links
end

return M
