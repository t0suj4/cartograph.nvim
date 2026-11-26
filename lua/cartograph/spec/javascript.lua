-- The JAVASCRIPT language spec (L0 grammar binding + L1 name model)
-- extracted from the engine ([[cartograph-spec-layering]] P1). Pure motion.

-- @langs javascript typescript tsx
-- NOT just javascript, despite the filename: treesitter.lua derives the typescript
-- and tsx specs FROM this one (`M.spec.typescript = tbl_extend({}, M.spec.javascript)`),
-- so it deliberately names TS-only nodes such as `public_field_definition`. The audit
-- found that by flagging exactly that comparison against a javascript-only claim —
-- the file's real language set was wider than its name and nothing said so.

local tsutil = require 'cartograph.spec.tsutil'
local node_text = tsutil.node_text

-- ONE owner for "what is a function scope here" — the spec field below and the
-- local-shadow walk inside `local_decls` both read this. They were two separate
-- literals that happened to agree; a set with two copies is a set that will
-- eventually disagree with itself (CART-0306). The generator forms are new:
-- omitting them made a node inside `function* g(){}` resolve to the OUTER
-- function, which is simply the wrong answer.
local FN_TYPES = {
    function_declaration = true, method_definition = true,
    arrow_function = true, function_expression = true,
    generator_function = true, generator_function_declaration = true,
}

-- IS THIS MENTION A WRITE? (CART-0532) The largest population of the whole arc:
-- ghost carries 7804 .js + 942 .ts var nodes and 34577 + 1279 use edges, every one
-- of them with no rw / gw / gp / flds. One spec covers js, ts and tsx.
--
-- ★ AND I NEARLY CONCLUDED JAVASCRIPT WAS INERT, from the small corpora — jquery
-- has 0 var nodes and mootools 7. That is the zig mistake in reverse (CART-0538):
-- judging a language by whichever corpus happens to be named for it. ghost is the
-- one that answers.
local function js_is_write(c, n)
    local cur, p = c, n
    while p do
        local pt = p:type()
        if pt == 'member_expression' then
            cur, p = p, p:parent() -- `o.prop = v`, nesting through `o.inner.deep`
        elseif pt == 'subscript_expression' then
            -- `a[i] = v` writes a; the INDEX reads — and js does NOT wrap the
            -- index (unlike cpp's subscript_argument_list), so both mentions
            -- arrive here and the object test is what separates them
            if p:field('object')[1] ~= cur then return false end
            cur, p = p, p:parent()
        elseif pt == 'object_pattern' or pt == 'array_pattern'
            or pt == 'object_assignment_pattern' or pt == 'rest_pattern'
            or pt == 'pair_pattern' then
            -- destructuring TARGETS: `({q} = o)` · `[w] = a` · `{a: b} = o`.
            -- The same node types appear under a variable_declarator for
            -- `const {q} = o`, which is a BINDING — climbing and then testing the
            -- top is what tells the two apart.
            cur, p = p, p:parent()
        elseif pt == 'parenthesized_expression' then
            cur, p = p, p:parent() -- `({q} = o)` needs the parens to be transparent
        else
            break
        end
    end
    if not p then return false end
    local pt = p:type()
    if pt == 'assignment_expression' or pt == 'augmented_assignment_expression' then
        return p:named_child(0) == cur -- js spells `=` and `+=` as DIFFERENT types
    elseif pt == 'update_expression' then
        return true, nil, tsutil.update_reads(p) -- g++ / --g (and a READ when its value is used, CART-1595)
    end
    -- variable_declarator (let/const/var, incl. destructuring) BINDS
    return false
end

-- ★★★ THE DETERMINING CALL OF A SET-ONCE LOCAL (CART-0800). `resolve_returns` is
-- a fixpoint over calls: it follows `c.rt` — the POSITION of the call whose return
-- value this call is invoked on — to that call's target, reads the target's `ret`,
-- and resolves `ret.member`. It has shipped unfed on JS because nothing ever set
-- `rt`, and `rt` comes from `spec.local_ret`, which only zig declared.
-- So `const stub = sinon.stub(); stub.returns(...)` had no link between the two
-- statements at all. This builds it, modelled on zig_local_retpos.
-- ⚠ SET-ONCE ONLY. A name declared twice in the same function is recorded as
-- `false` — ambiguous — because the second binding may carry a different type and
-- a wrong `rt` propagates through the fixpoint rather than merely failing.
-- ⚠ AND PER-FUNCTION, not per-file: two functions may each bind `res` to a
-- different call, and merging them would cross the streams.
local js_ret_map, js_ret_src
-- the scope key for a binding with no enclosing function: the MODULE BODY. A
-- sentinel rather than a name, so it can never collide with a node id.
local FILE_SCOPE = '\0file'
local JS_FN = { function_declaration = true, method_definition = true,
    arrow_function = true, function_expression = true, generator_function = true,
    generator_function_declaration = true }

local function build_js_ret_map(tsroot, src)
    local map = {}
    local function walk(n, curfn)
        if JS_FN[n:type()] then curfn = n end
        -- ★ THE MODULE BODY IS A SCOPE TOO (CART-0808). This required an enclosing
        -- function, so every TOP-LEVEL binding was invisible — and a top-level
        -- `const sandbox = sinon.createSandbox()` above a test file's suites is
        -- exactly where the interesting ones live. The set-once rule is unchanged;
        -- only the scope key is, and a file cannot collide with a function id.
        if n:type() == 'variable_declarator' and not curfn then curfn = FILE_SCOPE end
        if n:type() == 'variable_declarator' and curfn then
            local nm = n:field('name')[1]
            local val = n:field('value')[1]
            -- `const x = await f()` is the dominant JS shape; unwrap it
            if val and val:type() == 'await_expression' then val = val:named_child(0) end
            if nm and nm:type() == 'identifier' and val
                and val:type() == 'call_expression' then
                local fe = val:field('function')[1]
                local namenode
                if fe and fe:type() == 'identifier' then namenode = fe
                elseif fe and fe:type() == 'member_expression' then
                    namenode = fe:field('property')[1]
                end
                if namenode then
                    local key = node_text(nm, src)
                    local fid = curfn == FILE_SCOPE and FILE_SCOPE or curfn:id()
                    map[fid] = map[fid] or {}
                    if map[fid][key] == nil then
                        -- ⚠ THE POSITION OF THE CALL, NOT OF THE CALLEE NAME
                        -- (CART-0808). `resolve_returns` looks the determining
                        -- call up in an index keyed by each call's `at` START,
                        -- and a JS call's `at` starts at the RECEIVER: for
                        -- `sinon.createSandbox()` that is column 23, while
                        -- `createSandbox` begins at 29. Six columns, and every
                        -- lookup missed — `rt` was set on 5128 ghost calls and
                        -- not one of them ever found its determining call. The
                        -- zig hook this was modelled on returns the name position
                        -- because zig's `at` convention starts there; the
                        -- convention is per-language and was copied without being
                        -- re-derived.
                        local r, c = val:start()
                        map[fid][key] = { r = r, c = c }
                    else map[fid][key] = false end -- rebound → ambiguous
                end
            end
        end
        for _, c in tsutil.inext, n, -1 do walk(c, curfn) end
    end
    walk(tsroot, nil)
    return map
end

-- ── THE GUARD GRAMMAR (CART-1573) ─────────────────────────────────────────────────────────────────────────────────
-- What providers/treesitter.lua guard_class needs to say a write is GUARDED (some enclosing condition) or SET-ONCE
-- (it cannot overwrite: an absence test of the same chain through `&&`, the else arm of a presence test, or a memo
-- idiom). Without it every js / ts / tsx write was class 0 — `cache[k] ??= build(k)` an unguarded overwrite, so two
-- memo calls never commuted. `||=` / `X = X || v` count as the memo idiom with the caveat lua's `X = X or v` carries:
-- a stored FALSY value is overwritten; `??=` is exact.
local chain_eq, optext_is, unparen = tsutil.chain_eq, tsutil.optext_is, tsutil.unparen
local function js_absent_literal(n) local t = n and n:type(); return t == 'null' or t == 'undefined' end
local JS_GUARDS = {
    cond = { if_statement = true, while_statement = true, ternary_expression = true },
    else_t = 'else_clause', -- (`else if` is an else_clause holding an if_statement: its arm still runs only when the
                            -- outer condition failed, so no elseif type of its own)
    fn = FN_TYPES,
    binop = 'binary_expression', andops = { ['&&'] = true },
    negop = 'unary_expression', negtok = '!', pfield = 'parameters',
    pw_refsem = true, -- objects are reference-typed: a store into a param mutates the caller's
    -- `!X` / `X == null` / `X === undefined` / `null === X` / `typeof X === 'undefined'`, X the written chain
    abs_test = function (n, src, chain)
        local t = n:type()
        if t == 'unary_expression' then
            local op = n:child(0)
            if op and not op:named() and op:type() == '!' then
                local x = unparen(n:named_child(0))
                return x ~= nil and chain_eq(x, src, chain)
            end
        elseif t == 'binary_expression' and optext_is(n, src, { ['=='] = true, ['==='] = true }) then
            local a, b = unparen(n:named_child(0)), unparen(n:named_child(1))
            if a and b then
                if js_absent_literal(a) then return chain_eq(b, src, chain) end
                if js_absent_literal(b) then return chain_eq(a, src, chain) end
                -- typeof X === 'undefined'
                for _, pair in ipairs({ { a, b }, { b, a } }) do
                    local ty, s = pair[1], pair[2]
                    if ty:type() == 'unary_expression' and ty:child(0) and ty:child(0):type() == 'typeof'
                        and s:type() == 'string' and node_text(s, src):match('^["\']undefined["\']$') then
                        local x = unparen(ty:named_child(0))
                        return x ~= nil and chain_eq(x, src, chain)
                    end
                end
            end
        end
        return false
    end,
    -- the else arm of `if (X)` / `if (X != null)` / `if (X !== undefined)`
    presence = function (cond, src, chain)
        cond = unparen(cond)
        if cond == nil then return false end
        if chain_eq(cond, src, chain) then return true end
        if cond:type() == 'binary_expression' and optext_is(cond, src, { ['!='] = true, ['!=='] = true }) then
            local a, b = unparen(cond:named_child(0)), unparen(cond:named_child(1))
            if a and b then
                if js_absent_literal(a) then return chain_eq(b, src, chain) end
                if js_absent_literal(b) then return chain_eq(a, src, chain) end
            end
        end
        return false
    end,
    -- `X ??= v` / `X ||= v` / `X = X ?? v` / `X = X || v`
    rhs_setonce = function (top, src, chain)
        local p = top:parent()
        if not p then return false end
        local pt = p:type()
        if pt == 'augmented_assignment_expression' and p:field('left')[1] == top
            and optext_is(p, src, { ['??='] = true, ['||='] = true }) then
            return true
        end
        if pt == 'assignment_expression' and p:field('left')[1] == top then
            local rhs = unparen(p:field('right')[1])
            if rhs and rhs:type() == 'binary_expression' and optext_is(rhs, src, { ['??'] = true, ['||'] = true }) then
                local l = unparen(rhs:named_child(0))
                return l ~= nil and chain_eq(l, src, chain())
            end
        end
        return false
    end,
}

-- ── LEXICAL SCOPES, PARAMETERS ONLY (CART-1589) ───────────────────────────────────────────────────────────────────
-- A PARAMETER is BOUND in its function, so the cross-file unique-name join must not claim it: ghost's
-- `function addColumn(tableName, column, transaction = db.knex)` linked `transaction.schema` to models/base's method
-- `transaction`, 21 refs from one file, because js declared no scope model and no mention was ever MF_BOUND. Only the
-- binders that can never be a cross-file reference are harvested — params, `catch (e)`, `for (const k of xs)` — and
-- NOT module / block locals: `const parse = require('./parse')` reaches parse.js through that very join today.
-- Destructuring binds every leaf name (`{x, y: z, w = 2}`, `[p, ...q]`); ts wraps a param in required_parameter /
-- optional_parameter (`pattern`), and `this: C` binds nothing.
local function js_pattern_names(p, src, out)
    if not p then return end
    local t = p:type()
    if t == 'identifier' or t == 'shorthand_property_identifier_pattern' then out[node_text(p, src)] = {}
    elseif t == 'assignment_pattern' or t == 'object_assignment_pattern' then js_pattern_names(p:field('left')[1], src, out)
    elseif t == 'pair_pattern' then js_pattern_names(p:field('value')[1], src, out)
    elseif t == 'required_parameter' or t == 'optional_parameter' then js_pattern_names(p:field('pattern')[1], src, out)
    elseif t == 'rest_pattern' or t == 'object_pattern' or t == 'array_pattern' then
        for _, c in tsutil.inamed, p, -1 do js_pattern_names(c, src, out) end
    end
end
local function js_params(node, src, out)
    local ps = node:field('parameters')[1]
    if ps then
        for _, c in tsutil.inamed, ps, -1 do js_pattern_names(c, src, out) end
    end
    js_pattern_names(node:field('parameter')[1], src, out) -- `v => v` (an arrow's lone param), `catch (e)`
end
local function js_loopvars(node, src, out) -- `for (const k of xs)` binds k; `for (k of xs)` writes an outer k
    if node:field('kind')[1] then js_pattern_names(node:field('left')[1], src, out) end
end
-- `require('./p')` / `require('./p').x` — the one initializer whose binding the cross-file join gets RIGHT today: a
-- `const {f} = require('./p')` mention reaches p's f only through it, no import edge resolves a value mention
local function js_require_init(v, src)
    while v and v:type() == 'member_expression' do v = v:field('object')[1] end
    if not (v and v:type() == 'call_expression') then return false end
    local f = v:field('function')[1]
    return f ~= nil and f:type() == 'identifier' and node_text(f, src) == 'require'
end
local function js_locals(node, src, out) -- `const x = …` / `let {a, b: c} = …` / `var x`, visible from their row
    for _, st in tsutil.inext, node, -1 do
        local t = st:type()
        if t == 'lexical_declaration' or t == 'variable_declaration' then
            local row, names = select(1, st:range()), {}
            for _, d in tsutil.inext, st, -1 do
                if d:type() == 'variable_declarator' and not js_require_init(d:field('value')[1], src) then
                    js_pattern_names(d:field('name')[1], src, names)
                end
            end
            for nm in pairs(names) do out[nm] = { row = row } end
        end
    end
end
local JS_LEXICAL_SCOPES = { catch_clause = { kind = 'param', harvest = js_params },
    for_in_statement = { kind = 'local', harvest = js_loopvars },
    program = { kind = 'module', harvest = js_locals }, statement_block = { kind = 'local', harvest = js_locals } }
for t in pairs(FN_TYPES) do JS_LEXICAL_SCOPES[t] = { kind = 'param', harvest = js_params } end

-- ★ ARGUMENT SHAPES grpc-node's `server.addService(pkg.Svc.service, { method: handler })` is made of (CART-2326):
-- a MEMBER PATH rooted in a name (`shopProto.CurrencyService.service` -> a `field` argv entry, python's and lua's shape),
-- and an OBJECT LITERAL whose values name functions (-> a `ctor` entry, `key=name;…` in prefix, lua's table shape):
-- `{ convert }` -> convert=convert, `{ charge: X.Y.bind(this) }` -> charge=X.Y (a bound function is still that function)
local function js_member_path(n, src)
    local segs = {}
    while n and n:type() == 'member_expression' do
        local p = n:field('property')[1]
        if not p then return nil end
        table.insert(segs, 1, node_text(p, src))
        n = n:field('object')[1]
    end
    if not (n and n:type() == 'identifier') or #segs == 0 then return nil end
    local root = node_text(n, src)
    return root, segs[1], root .. '.' .. table.concat(segs, '.')
end
local function js_value_name(v, src)
    if not v then return nil end
    local t = v:type()
    if t == 'identifier' then return node_text(v, src) end
    if t == 'member_expression' then local _, _, path = js_member_path(v, src); return path end
    if t == 'call_expression' then -- (`X.Y.bind(this)`: the function bound)
        local f = v:field('function')[1]
        local p = f and f:type() == 'member_expression' and f:field('property')[1]
        if p and node_text(p, src) == 'bind' then return js_value_name(f:field('object')[1], src) end
    end
    return nil
end
local function js_arg_table(a, src)
    if a:type() ~= 'object' then return nil end
    local fv = {}
    for _, c in tsutil.inext, a, -1 do
        local t = c:type()
        if t == 'shorthand_property_identifier' then
            local k = node_text(c, src); fv[#fv + 1] = k .. '=' .. k
        elseif t == 'pair' then
            local k, v = c:field('key')[1], c:field('value')[1]
            local vn = k and k:type() == 'property_identifier' and js_value_name(v, src)
            if vn then fv[#fv + 1] = node_text(k, src) .. '=' .. vn end
        end
    end
    return fv
end

return {
    lexical_scopes = JS_LEXICAL_SCOPES, -- params only, CART-1589
    arg_field = js_member_path, -- CART-2326
    arg_table = js_arg_table, -- CART-2326
    -- the MENTION node types: an object literal's SHORTHAND `{storagePath, writeDisabled}` means `{writeDisabled:
    -- writeDisabled}`, a READ — df_ids has carried it since CART-0418, the use axis had not (CART-1593)
    mention_types = { identifier = true, shorthand_property_identifier = true },
    -- a function VALUE in an object literal is a registry entry, invoked through the object: `make({ getTimezone:
    -- () => … })`, `{ m() {} }` — never a bare same-file call target, and alive by the object (CART-1592)
    field_fn_cbarg = { pair = true, object = true },
    is_write = js_is_write,
    guards = JS_GUARDS,
    -- the PREFILTER: every immediate parent type a write mention can have.
    -- Without it the classifier is never invoked (v147 shipped that mistake).
    write_gate = { assignment_expression = true,
        augmented_assignment_expression = true, update_expression = true,
        member_expression = true, subscript_expression = true,
        object_pattern = true, array_pattern = true,
        object_assignment_pattern = true, rest_pattern = true,
        pair_pattern = true },
    -- INDEX POSITIONS (CART-0533): parent node type -> the child holding the
    -- OBJECT of a BRACKET-style access. Separate from `member_positions` because
    -- the two answer different questions: a member name is a NAME (and must not
    -- be matched against the bare-name function index), while a bracket key is an
    -- EXPRESSION and the mention inside it is a genuine value read.
    -- ★ TEN LANGUAGES SPELL ONE CONCEPT SIX WAYS — array / operand / object /
    -- value / argument / bare child 0 — which is why this is declared and not
    -- hardcoded. It was hardcoded, and java's `array_access` was absent, so
    -- `atanTab[i] = v` against `private static final double[] atanTab` recorded a
    -- WHOLE-VAR write: a claimed REBIND of a `final` field, which is a compile
    -- error. 47 of those in libs alone.
    index_positions = {
        subscript_expression = 'object', -- t[k] · shared by ts/tsx
    },
    -- MEMBER-NAME POSITIONS (CART-0529): parent node type -> the child holding a
    -- MEMBER NAME, i.e. a name that is reached THROUGH A RECEIVER. Same shape as
    -- `call_positions`, and read for the opposite purpose: a mention here must
    -- NOT be matched against the corpus-wide unique-function index, because a
    -- bare name match says nothing about which object the receiver holds.
    -- Measured on wow_addons: 724 of 2988 reg occurrences (24.2%) sat in member
    -- position, and the sample held outright cross-file fabrication
    -- (`db.ResetProfile = DBObjectLib.ResetProfile` pointing at an unrelated
    -- addon's local ResetProfile).
    -- ★ BRACKET FORMS ARE DELIBERATELY ABSENT (`t[k]`, `t["k"]`, subscript_*):
    -- their key is an EXPRESSION, so the mention inside is a genuine value read
    -- and vetoing it would lose a real reference. Only dot-style member NAMES
    -- belong here.
    member_positions = {
        member_expression = 'property', -- o.NAME -- shared by ts/tsx
    },
    -- CALL POSITIONS (CART-0499): parent node type -> which child holds the
    -- CALLEE NAME, as a field name or a named-child index. Replaces a
    -- hardcoded four-name or-chain inline in the provider that php, java,
    -- bash, rust macros, ruby and haskell were all missing from -- so a call
    -- to a corpus-unique function became a fn REFERENCE and minted a `reg`
    -- edge ("kept alive by top-level DATA"), a different fact. 96.6% of
    -- mantisbt's reg occurrences were mislabelled calls.
    call_positions = {
        call_expression = 'function', -- foo(1) -- shared by ts/tsx
    },
    -- ★ A FUNCTION-LOCAL BINDING IS NO OTHER FILE'S NAME (CART-2311). `const at = (jid) => …` inside a `describe`
    -- callback, `function inner() {}` inside a function: lexically scoped, so another file reaches it by VALUE or not
    -- at all — never by name. The member join had linked converse.js's 332 `feed.messages.at(0)` to such a test-local
    -- `at` in another file. Returns the binding's scope { start byte, end byte } — else false — only where the SYNTAX
    -- proves it: a function declaration, or a declarator
    -- whose value is the function, with a function around it. A member def (an object-literal method, a `pair`
    -- value, a class method, `X.y = function`) has no declarator and is never local here; a top-level binding is
    -- not either (a script's top level is global, a module's can be exported). The provider asks whether the VALUE
    -- escapes (escape_nonvalue below) and marks only one that never does `fnlocal` (confined), so `return { at }` /
    -- `register(at)` keep their cross-file edges (the CART-0230 rule). `exported` stays nil: lua's escaped-local rule
    -- (CART-2129) does not hold here — jquery's AMD `nodeName(…)` IS the escaped value, bound as a module parameter.
    local_def = function (defn)
        local t, bind, block = defn:type(), nil, false
        if t == 'function_declaration' or t == 'generator_function_declaration' then
            bind = defn
        else
            local p = defn:parent()
            if p and p:type() == 'variable_declarator' then -- (a function under a declarator is its value)
                bind = p
                local d = p:parent()
                block = d ~= nil and d:type() == 'lexical_declaration' -- let / const: block-scoped; var: the function's
            end
        end
        -- (its SCOPE, as a byte range: the binding's value can only be mentioned inside it — the nearest block for a
        -- let / const, the enclosing function for a var or a function declaration (sloppy-mode hoisting: the wider one).
        -- The mention walk counts an escape only there, so a same-spelled name elsewhere in the file is not this
        -- binding's — brotardcast's channel-list.js has a numeric `at` beside a local `at` arrow, CART-2311)
        local a, scope = bind and bind:parent(), nil
        while a do
            local at = a:type()
            if not scope and block and at == 'statement_block' then scope = a end
            if FN_TYPES[at] then
                scope = scope or a
                return { select(3, scope:start()), select(3, scope:end_()) }
            end
            a = a:parent()
        end
        return false
    end,
    -- A CONSTRUCTOR KEY RE-SPELLED IN ANOTHER FORM (CART-0768): an object key is bare (`errorThrown: …`, an identifier
    -- name — a reserved word is one too) or quoted (`"errorThrown": …`, `'control down': …`, any value). `v` is the key
    -- as the IR holds it — a quoted one AS WRITTEN. -> the text for the donor's key span | nil. A quoted key is valid
    -- in a bare span as written (nil: the payload's own text stands), unwrapped only to a plain identifier; a bare name
    -- is quoted for a quoted span (JSON's
    -- encoding of it is a JS string literal). Nothing is decoded
    key_spell = function (v, from, to)
        if to == 'bare' and from == 'quoted' then
            local q, inner = v:match('^([\'"])(.*)%1$')
            if q and inner:match('^[%a_$][%w_$]*$') then return inner end -- (else: the quoted key as written is valid there)
        elseif to == 'quoted' and from == 'bare' and v:match('^[%a_$][%w_$]*$') then
            return vim.json.encode(v)
        end
        return nil
    end,
    -- the CART-0230 escape rule for the mention walk (CART-0236's form): an identifier is a VALUE mention unless it is
    -- the callee of a call or this table vetoes its position. `true` = no identifier under this parent is a value,
    -- N = named child N is the non-value part. Only the binding's own name is vetoed; a shorthand `{ at }`, an
    -- `export { at }`, an argument, a return, a reassignment all stay mentions — over-inclusive on purpose, since a
    -- missed escape is the direction that kills a live edge.
    escape_nonvalue = {
        variable_declarator = 0,                 -- `const NAME = …`: the name (the value is a read)
        function_declaration = true,             -- `function NAME() {}`
        generator_function_declaration = true,   -- `function* NAME() {}`
    },
        exts = { 'js', 'mjs', 'cjs', 'jsx' }, -- the JS grammar handles JSX
        -- BINDER NODES: see spec/lua.lua. `for (const g of t)` binds g as a direct
        -- identifier child; a classic `for` binds inside its initializer.
        binders = {
            { node = 'for_in_statement' },
            { node = 'for_statement', child = 'lexical_declaration' },
        },
        -- MEMBER-TARGET FUNCTION LITERALS. MEASURED (tools/assigndef.lua):
        -- `X.y = function(){}` minted NOTHING, while the declarator form
        -- (`const f = function(){}`) and the prototype form both did — worth 6.4% of
        -- jquery's unresolved calls and 1.9% of ghost's (jQuery.extend,
        -- jQuery.Callbacks, opt.complete). Lua has always minted the same shape
        -- (`M.f = function() end`), so this closes a gap BETWEEN TWO FRONT ENDS rather
        -- than adding a new kind of claim, and it is no more aggressive than the
        -- object-literal `pair` patterns already here (`{ complete: () => {} }` mints
        -- a bare `complete`; the assignment form at least carries its receiver).
        -- ONE pattern now serves the prototype case too: the collapse
        -- (`X.prototype.m` -> `X.m`) lives in qualify and keys on the literal
        -- `.prototype.` in the name, so the old `#eq? @_pp "prototype"` gate is no
        -- longer what distinguishes the two forms.
        -- Note a CHAINED assignment (`a.b = c.d = function(){}`) still mints only the
        -- INNERMOST name: the outer right-hand side is an assignment_expression, not a
        -- function. jQuery's `jQuery.extend = jQuery.fn.extend = function(){}` is that
        -- shape, so `jQuery.fn.extend` is minted and `jQuery.extend` is not — one def
        -- per function NODE, which is the constraint that keeps a def a fact.
        functions = [=[
            (function_declaration name: (identifier) @name) @def
            (method_definition name: (property_identifier) @name) @def
            (variable_declarator name: (identifier) @name value: (arrow_function) @def)
            (variable_declarator name: (identifier) @name value: (function_expression) @def)
            (pair key: (property_identifier) @name value: (arrow_function) @def)
            (pair key: (property_identifier) @name value: (function_expression) @def)
            (arguments (arrow_function) @adef)
            (arguments (function_expression) @adef)
            ; ANY member target, not just X.prototype.m — see the note above the field
            (assignment_expression
                left: (member_expression) @name
                right: (function_expression) @def)
            (assignment_expression
                left: (member_expression) @name
                right: (arrow_function) @def)
        ]=],
        calls = [=[
            (call_expression function: (identifier) @name) @call
            (call_expression function: (member_expression) @name) @call
        ]=],
        vars = [=[
            (program (lexical_declaration
                (variable_declarator name: (identifier) @vname value: (_) @value) @vdef))
            (program (variable_declaration
                (variable_declarator name: (identifier) @vname value: (_) @value) @vdef))
        ]=],
        -- V2 ctor-typing: `const o = new C(...)` (ANYWHERE, incl. in-function)
        -- binds o to class C; resolve_local_ctor types o.member → C.member. The
        -- callee stored is the bare class C (not lua's `C.new` convention) → the
        -- JS cut in resolve_local_ctor keys on is_class[callee] directly.
        -- the receiver is a set-once local bound to a call: hand
        -- `resolve_returns` the position of that determining call.
        local_ret = function (calln, src)
            if calln:type() ~= 'call_expression' then return nil end
            local fe = calln:field('function')[1]
            if not fe or fe:type() ~= 'member_expression' then return nil end
            local obj = fe:field('object')[1]
            if not obj then return nil end
            -- ★★★ THE RECEIVER IS ITSELF A CALL — the DIRECT chain
            -- (`sinon.stub(obj, 'm').resolves(v)`, 789 `.returns` and 870
            -- `.resolves` sites on ghost). No binding to look up and no set-once
            -- question to answer: the determining call is right there, and its
            -- position is where `resolve_returns` will look. `await f()` first,
            -- which is the dominant async spelling.
            -- unwrap the two wrappers that stand between a chained call and its
            -- receiver: `(await g()).h()` is the async spelling and needs BOTH,
            -- and a parenthesis is exactly why `binder_paren` exists elsewhere in
            -- this spec
            local direct = obj
            for _ = 1, 3 do
                local t = direct:type()
                if t == 'await_expression' or t == 'parenthesized_expression' then
                    direct = direct:named_child(0) or direct
                else break end
            end
            if direct:type() == 'call_expression' then
                local r, c = direct:start()
                return { r = r, c = c }
            end
            if obj:type() ~= 'identifier' then return nil end
            if src ~= js_ret_src then
                local r = calln
                while r:parent() do r = r:parent() end
                js_ret_map = build_js_ret_map(r, src)
                js_ret_src = src
            end
            local name = node_text(obj, src)
            local p = calln:parent()
            while p do
                if JS_FN[p:type()] then
                    local e = js_ret_map[p:id()]
                    local hit = e and e[name]
                    if hit then return hit end
                end
                if p:type() == 'program' then
                    -- no enclosing function bound this name: the module body may
                    local e = js_ret_map[FILE_SCOPE]
                    local hit = e and e[name]
                    return hit or nil
                end
                p = p:parent()
            end
        end,
        ctor_query = [=[
            (variable_declarator name: (identifier) @cvar
                value: (new_expression constructor: (identifier) @cctor))
            (assignment_expression left: (identifier) @cvar
                right: (new_expression constructor: (identifier) @cctor))
        ]=],
        -- THE LOCALITY VETO for the member-target pattern above. `X.y = function(){}`
        -- is a definition worth naming when X is a module namespace (`jQuery.param`,
        -- `module.exports.x`) and JUNK when X is a function-local object: MEASURED on
        -- jquery, `opt.complete = function(){}` inside jQuery.speed minted a def whose
        -- tail then answered every bare `complete()` callback call in the corpus —
        -- four confident wrong resolutions replacing four honest refusals.
        -- A query cannot ask this, so the spec does: is the receiver's ROOT bound as a
        -- parameter or a local declaration in an enclosing function?
        -- `this.x = …` is deliberately NOT vetoed — it is the pre-class instance-method
        -- form, and its receiver is not a local binding.
        skip_def = function (defn, _, src)
            local asg = defn:parent()
            if not (asg and asg:type() == 'assignment_expression') then return false end
            local lhs = asg:field('left')[1]
            if not (lhs and lhs:type() == 'member_expression') then return false end
            -- NEVER veto the prototype form. It minted before this veto existed, and a
            -- prototype assignment defines a CLASS method however its constructor
            -- variable is scoped (`var K = function(){}; K.prototype.m = …` inside a
            -- module closure is the normal pre-ES6 idiom). Without this the veto
            -- REMOVED 62 pre-existing defs on ghost and 4 on mootools — a change that
            -- is supposed to be purely additive.
            if node_text(lhs, src):find('%.prototype%.') then return false end
            -- the receiver ROOT: the leftmost identifier of the member chain
            local root = lhs
            while root and root:type() == 'member_expression' do
                root = root:field('object')[1]
            end
            -- `this.x = function(){}` is vetoed too. It IS the pre-class instance-method
            -- idiom, but the def name `this.x` names no owner — it is a key nothing can
            -- match on purpose, and its TAIL then answers unrelated calls. MEASURED on
            -- mootools: `this.$each = function(){}` has tail `each` (a `$` is not a word
            -- character), so it captured bare `each(…)` calls corpus-wide. Naming these
            -- properly needs the enclosing constructor's name — a separate piece of work.
            if root and root:type() == 'this' then return true end
            if not (root and root:type() == 'identifier') then return false end
            local want = node_text(root, src)
            local fn_types = FN_TYPES
            -- A POSITIONAL IDENTIFIER PARAMETER IS NOT TREATED AS LOCAL, which
            -- fn_locals already argues for the local-shadow gate: in the AMD/IIFE shape
            -- every pre-ES6 library uses, `define(["./core"], function (jQuery) { … })`
            -- passes the namespace itself as a positional parameter. Vetoing those
            -- removed 36 of jquery's 52 new defs — the whole `jQuery.*` surface, i.e.
            -- most of the measured value. A DESTRUCTURED param has no such reading and
            -- is vetoed below.
            local seen_fn = false
            local up = asg:parent()
            while up do
                if fn_types[up:type()] then
                    seen_fn = true
                    local ps = up:field('parameters')[1]
                    if ps then
                        for _, p in tsutil.inext, ps, -1 do
                            local pt = p:type()
                            if (pt == 'object_pattern' or pt == 'array_pattern')
                                and node_text(p, src):find(
                                    '%f[%w_]' .. want .. '%f[^%w_]') then
                                return true
                            end
                        end
                    end
                end
                up = up:parent()
            end
            if not seen_fn then return false end -- top level: not a local
            -- a local DECLARATION (`var opt = …` / `const o = {}`) anywhere in an
            -- enclosing function body. Scanning the enclosing function's TEXT for a
            -- declaration of that name is deliberately coarse in the SAFE direction:
            -- a false "local" only withholds a def, never invents one.
            -- a local DECLARATION in an enclosing function. STRUCTURAL, not a text
            -- scan: a scan for `var <name>` misses every declarator after the first in
            -- a comma-separated list, which is how jquery declares most of its locals
            -- (`var opts = …, hooks, oldfire`) — it let `hooks.empty.fire`,
            -- `elemData.handle` and `xhr.onreadystatechange` through on the first try.
            local function declares(fnnode)
                local body = fnnode:field('body')[1]
                if not body then return false end
                local found = false
                local function walk(n)
                    if found then return end
                    for _, c in tsutil.inext, n, -1 do
                        if found then return end
                        if c:named() then
                            local ct = c:type()
                            if fn_types[ct] then -- a nested fn: its own scope
                            elseif ct == 'variable_declaration'
                                or ct == 'lexical_declaration' then
                                for _, d in tsutil.inext, c, -1 do
                                    if d:type() == 'variable_declarator' then
                                        local nm = d:field('name')[1]
                                        -- destructuring binds several names; any
                                        -- identifier leaf counts
                                        if nm and node_text(nm, src):find(
                                            '%f[%w_]' .. want .. '%f[^%w_]') then
                                            found = true; return
                                        end
                                    end
                                end
                            else walk(c) end
                        end
                    end
                end
                walk(body)
                return found
            end
            up = asg:parent()
            while up do
                if fn_types[up:type()] and declares(up) then return true end
                up = up:parent()
            end
            return false
        end,
        params_field = 'parameters',
        body_field = 'body',
        fn_types = FN_TYPES,
        -- ── DYNAMIC DISPATCH: THE MEMBER IS RUNTIME STATE (CART-0345/0344) ──
        -- `obj[k]()` selects its callee at run time — the `dynamic` rung, "a call the
        -- graph KNOWS IT CANNOT SEE", which is a different fact from `frontier`
        -- ("we failed to resolve"). Undeclared here until now, so every such call
        -- landed in frontier and any measurement of dynamic dispatch on a javascript
        -- corpus would have reported it as absent.
        -- ★ A LITERAL KEY IS NOT DYNAMIC: `obj["lit"]()` names its member in
        -- the source, and claiming we cannot see it would be a false negative
        -- FACT. Node names verified by parsing a snippet per grammar, not guessed.
        dynamic_callee_types = { subscript_expression = true },
        dynamic_callee_static_key = { string = true, number = true },
        -- ★ "MINTED" HAS TO MEAN *ALWAYS* MINTED, NOT SOMETIMES. The generator
        -- forms are never captured by the `functions` query above. But
        -- `function_expression` is worse than never — it is CONDITIONAL: minted
        -- as a variable_declarator value, a pair value, an `arguments` child or
        -- an assignment_expression right, and NOT minted anywhere else. The
        -- position that matters is the IIFE, `(function(){ … })()`, which is
        -- what jquery and ghost are built out of. Treating it as a flow stop
        -- deleted every IIFE body's rows: dfgate ghost 6986 -> 28406.
        -- A conditionally-minted type must be listed here, because the cost of
        -- being wrong is DELETED rows and the cost of being conservative is only
        -- the pre-existing over-collection into the enclosing function (CART-0308).
        -- `method_definition` goes the same way, for the same reason one step
        -- down: the query names `name: (property_identifier)`, so a `#private`
        -- or `[computed]` method is not minted. Ghost kept +440 divergences over
        -- its baseline until this was listed; jquery and mootools are pre-ES6 and
        -- had already returned to their EXACT pinned counts, which is what showed
        -- the residual was method_definition and nothing else.
        --
        -- ★★ SO JAVASCRIPT GAINS NO STOP AT ALL, and that is the honest outcome
        -- rather than a failure: this query is POSITIONAL — it mints a function by
        -- where it SITS, not by what it IS — so no js scope type is unconditionally
        -- minted except `function_declaration`, which LEGACY already stops at. A
        -- language whose def query is positional cannot support scope stops until
        -- the query does (CART-0313). The measurable win here is ruby, rust and
        -- odin, whose `method`/`function_item`/`procedure_declaration` always are.
        fn_unminted = { generator_function = true,
            generator_function_declaration = true, function_expression = true,
            method_definition = true },
        is_method = function (_, def) return def:type() == 'method_definition' end,
        -- ES6 methods carry their class: `class C { m(){} }` -> `C.m` (the JS
        -- analog of lua `C:m` / php `C::m`). A method_definition is a class
        -- member IFF its DIRECT parent is class_body — object-literal methods
        -- (`{ m(){} }`, incl. ones nested inside a class method) parent an
        -- `object`, so they stay bare, never falsely borrowing an outer class.
        -- `.` separator: aligns the key with how methods are called (obj.m),
        -- so a `ClassName.m()` reference exact-matches, while the tail index
        -- ([%w_]+$ -> `m`) still catches the unqualified `x.m()` receiver calls.
        -- Anonymous class expressions borrow their binding variable's name
        -- (`const C = class {…}`); a truly nameless class leaves methods bare.
        qualify = function (name, defn, src)
            -- pre-ES6 prototype method (pivot B4): `X.prototype.m = function` is
            -- captured with @name = the whole LHS `X.prototype.m`; collapse to the
            -- class key `X.m` (the same shape B1 gives ES6 methods, so B3
            -- this-typing / resolve_super treat a prototype "class" identically).
            -- `A.B.prototype.m` → `A.B.m`. The query's #eq? "prototype" gate means
            -- only genuine prototype assignments reach here in this form.
            local powner, pmethod = name:match('^(.+)%.prototype%.([%w_]+)$')
            if powner then return powner .. '.' .. pmethod end
            local body = defn:parent()
            -- field-arrow (`class C { m = () => {} }`): the fn's parent is the
            -- field def, whose parent is class_body — unwrap so C.m keys like a method.
            if body and (body:type() == 'field_definition'
                or body:type() == 'public_field_definition') then
                body = body:parent()
            end
            if not (body and body:type() == 'class_body') then return name end
            local cls = body:parent()
            if not cls then return name end
            local nm = cls:field('name')[1]
            local owner = nm and node_text(nm, src)
            if not owner and cls:type() == 'class' then
                local par = cls:parent() -- `const C = class {…}`
                if par and par:type() == 'variable_declarator' then
                    local vn = par:field('name')[1]
                    owner = vn and node_text(vn, src)
                end
            end
            return owner and (owner .. '.' .. name) or name
        end,
        -- in-function local declarations, for fn_locals (the local-shadow gate);
        -- df doesn't track JS locals so the destructured `const [x,setX]=…` hook
        -- setters would name-match a global without this.
        local_decls = { lexical_declaration = true, variable_declaration = true },
        -- ★ DESTRUCTURING AND IMPORTS BIND NAMES (CART-0358). Every one of them was lost:
        -- `const {k: ren} = src` gave `def=[] use=[ren,src]` — the bound name counted as a
        -- READ OF THE STATEMENT THAT DEFINES IT. Two wrong behaviours by spelling, which is
        -- why no single symptom could census the population: the SHORTHAND form vanished
        -- entirely (its binder is `shorthand_property_identifier_pattern`, in nobody's ids
        -- set) while renames, arrays and rest LEAKED AS USES. Measured on ghost: 2732
        -- patterns binding 4413 names, of which 1466 sites / 2094 names are destructured
        -- `require()` imports — the population the const-index census read as ZERO.
        --
        -- FIELD-PRECISE, from the grammar's own output, because two children of a pattern
        -- genuinely READ: `object_assignment_pattern`'s `right` and a `computed_property_name`
        -- key (reached by NOT being the `value` field of its pair_pattern, so it needs no
        -- entry — the absence of a rule is what makes it a read).
        binder_fields = {
            object_pattern = true, array_pattern = true, rest_pattern = true,
            pair_pattern = { 'value' },              -- the KEY is not a name at all
            object_assignment_pattern = { 'left' },  -- `right` is a default EXPRESSION
            -- imports. The linkage itself rides the import EDGE (the @path capture in
            -- import_query, which is unconditional), so nothing is lost by the foreign
            -- name of an aliased specifier ceasing to be a phantom local read.
            import_statement = true, import_clause = true,
            named_imports = true, namespace_import = true,
            import_specifier = { 'alias', 'name' },  -- `N2 as N3` binds N3
        },
        -- a binding target may be PARENTHESISED: `({body: b} = await x)`, the only way to
        -- destructure into existing bindings. du never needed this — its walk descends
        -- every child and meets the pattern regardless of the wrapper.
        binder_paren = 'parenthesized_expression',
        -- the shorthand PATTERN binder is a name; its object-LITERAL sibling
        -- `shorthand_property_identifier` is one letter apart and is a genuine READ that
        -- is ALSO missing — deliberately not fixed here, it moves the use axis (CART-0418).
        df_ids = { identifier = true, name = true,
            shorthand_property_identifier_pattern = true,
            -- and its LITERAL sibling, one letter shorter, which REFERENCES rather than
            -- binds: `const o = {a}` reads `a`. Both were missing, and because both sides
            -- missed the literal one the self-gate could not see it (CART-0418).
            shorthand_property_identifier = true },
        stdlib_prefixes = { 'console.', 'JSON.', 'Object.', 'Array.', 'Math.',
            'Promise.', 'window.', 'document.', 'chrome.' },
        -- the WORKSPACE PACKAGE (nearest package.json ancestor) scopes
        -- bare names: monorepo packages import across, never leak across
        scope = function (file, _, root)
            if not root then return '' end
            local dir = file:match('^(.*)/[^/]*$') or ''
            while dir ~= '' do
                if vim.uv.fs_stat(root .. '/' .. dir .. '/package.json') then
                    return dir
                end
                dir = dir:match('^(.*)/[^/]*$') or ''
            end
            return ''
        end,
        -- dom/framework vocabulary
        stdlib_names = { getAttribute = true, setAttribute = true,
            addEventListener = true, removeEventListener = true,
            querySelector = true, querySelectorAll = true,
            createElement = true, appendChild = true, dispatch = true,
            subscribe = true, push = true, pop = true, shift = true,
            slice = true, splice = true, join = true, split = true,
            filter = true, map = true, forEach = true, reduce = true,
            find = true, includes = true, indexOf = true, replace = true,
            trim = true, toString = true, concat = true, keys = true,
            values = true, entries = true, assign = true, freeze = true,
            stringify = true, parse = true, emit = true, on = true,
            off = true, once = true, get = true, set = true, has = true,
            add = true, delete = true, clear = true, next = true,
            startsWith = true, endsWith = true, some = true, every = true,
            sort = true, reverse = true, flat = true, substring = true,
            toLowerCase = true, toUpperCase = true, padStart = true,
            charAt = true,
            ['$emit'] = true, ['$on'] = true, ['$nextTick'] = true },
        litdata_types = { object = true, array = true },
        -- ESM imports + CommonJS require + dynamic import(). require/import
        -- match ONLY a lone string literal argument — computed paths stay
        -- unresolved (honest frontier, not a guess). Predicates demand
        -- iter_matches in the consumer (iter_captures ignores #eq?).
        -- @bind is the LOCAL NAME an import introduces, which is what lets a call
        -- through that name be attributed to the imported file (resolve_module_alias,
        -- and the `unread-file` disposition for a call into an opaque bundle). Only
        -- SINGLE-bind forms are captured: a default import, a namespace import, and
        -- CommonJS `const x = require(...)`. NAMED imports (`import {a, b}`) bind
        -- several names to one edge and the edge carries one `bind`, so they stay
        -- uncaptured rather than being represented wrongly — a deliberate gap, not
        -- an oversight.
        --
        -- Several patterns can match ONE import site (a namespace import matches the
        -- general form too, and a CJS require matches both the declaration and the
        -- bare-call form). The consumer dedupes on the @path NODE, so the edge set is
        -- exactly what it was before binds existed; only the bind is added.
        import_query = [=[
            (import_statement
                (import_clause [
                    (identifier) @bind
                    (namespace_import (identifier) @bind)
                ])?
                source: (string) @path)
            (lexical_declaration (variable_declarator
                name: (identifier) @bind
                value: (call_expression
                    function: (identifier) @_rq (#eq? @_rq "require")
                    arguments: (arguments . (string) @path .))))
            (call_expression
                function: (identifier) @_fn (#eq? @_fn "require")
                arguments: (arguments . (string) @path .))
            (call_expression
                function: (import)
                arguments: (arguments . (string) @path .))
        ]=],
        --- ★★★ A DESTRUCTURED IMPORT BINDS EACH NAME TO A PACKAGE MEMBER
        --- (CART-0804). `const {expect} = require('chai')` and `import {stub} from
        --- 'sinon'` bind a name that is called BARE thereafter, so the call carries
        --- no receiver and nothing connects it to the package — `expect` alone is
        --- 2242 unresolved calls on ghost, from one line repeated across the test
        --- tree. v183's pkgbind covers only the whole-namespace form
        --- (`const sinon = require('sinon')`), because its `@bind` capture is a
        --- single identifier and a destructuring pattern is not one.
        ---
        --- Returns { [local name] = member name } for the enclosing binding, or
        --- nil. The LOCAL may differ from the MEMBER (`{expect: e}`, `{stub as s}`)
        --- and both are needed: the member is what the surface can confirm, the
        --- local is what the call site says.
        ---
        --- ⚠ THIS IS A BINDING, NOT A GUESS — which is what makes it the sound half
        --- of CART-0801's argument. The syntax NAMES the package; the only thing
        --- inferred is that a destructured name is a member of it, and the caller
        --- still gates the rewrite on the profile confirming that member exists.
        import_members = function (pathn, src, text)
            local n = pathn
            for _ = 1, 4 do -- arguments -> call_expression -> declarator
                n = n and n:parent()
                if not n then return nil end
                local t = n:type()
                if t == 'variable_declarator' or t == 'assignment_expression'
                    or t == 'import_statement' then break end
            end
            if not n then return nil end
            local out, found = {}, false
            local function shorthand(id)
                local nm = text(id, src)
                if nm and nm:match('^[%w_$]+$') then out[nm] = nm; found = true end
            end
            local function pair(keyn, valn)
                local k, v = text(keyn, src), text(valn, src)
                if k and v and k:match('^[%w_$]+$') and v:match('^[%w_$]+$') then
                    out[v] = k; found = true
                end
            end
            local function walk(node)
                for _, ch in tsutil.inamed, node, -1 do
                    local t = ch:type()
                    if t == 'shorthand_property_identifier_pattern' then
                        shorthand(ch)
                    elseif t == 'pair_pattern' then
                        -- `{ expect: e }` — key is the MEMBER, value the local
                        local k = ch:field('key')[1]
                        local v = ch:field('value')[1]
                        if k and v and v:type() == 'identifier' then pair(k, v) end
                    elseif t == 'import_specifier' then
                        -- `{ stub }` or `{ stub as s }` — alias is the local
                        local nm = ch:field('name')[1]
                        local al = ch:field('alias')[1]
                        if nm and al then pair(nm, al)
                        elseif nm then shorthand(nm) end
                    elseif t == 'object_pattern' or t == 'named_imports'
                        or t == 'import_clause' then
                        walk(ch)
                    end
                end
            end
            local tn = n:type()
            if tn == 'variable_declarator' or tn == 'assignment_expression' then
                local target = n:field('name')[1] or n:field('left')[1]
                if target and target:type() == 'object_pattern' then walk(target) end
            else
                walk(n) -- import_statement: descend to its named_imports
            end
            return found and out or nil
        end,
        resolve_import = function (path, files, from)
            path = path:gsub('^["\']', ''):gsub('["\']$', '')
            local function norm(p) -- ./ and ../ segments
                local parts = {}
                for seg in p:gmatch('[^/]+') do
                    if seg == '..' then parts[#parts] = nil
                    elseif seg ~= '.' then parts[#parts + 1] = seg end
                end
                return table.concat(parts, '/')
            end
            local function try(cand)
                cand = norm(cand)
                for _, c in ipairs({ cand, cand .. '.js', cand .. '.ts',
                    (cand:gsub('%.js$', '.ts')),
                    cand .. '/index.js', cand .. '/index.ts' }) do
                    if files[c] then return c end
                end
            end
            local dir = from:match('^(.*)/[^/]*$')
            if path:match('^[@~]/') then
                -- bundler alias ('@/x', '~/x'): the package's src/ (vite)
                -- or the app root itself (nuxt). The package.json isn't in
                -- the fileset, so walk ancestors and let existence decide
                local x = path:sub(3)
                local anc = dir
                while anc do
                    local hit = try(anc .. '/src/' .. x) or try(anc .. '/' .. x)
                    if hit then return hit end
                    anc = anc:match('^(.*)/[^/]*$')
                end
                return try('src/' .. x) or try(x)
            end
            return try(dir and (dir .. '/' .. path) or path)
        end,
}
