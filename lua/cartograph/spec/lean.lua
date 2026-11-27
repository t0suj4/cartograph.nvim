-- The LEAN 4 language spec (L0 grammar binding + L1 name model), CART-1882.
-- Grammar: tree-sitter-lean (github.com/Julian/tree-sitter-lean), vetted at f35fa9b1ad and installed through pkgit
-- as ~/.local/share/nvim/site/parser/lean.so (the vetting note is on CART-1882).

-- @langs lean — a spec IS one grammar's mapping, so every node type here is lean's by construction.

-- ★ WHAT THIS SPEC MODELS, AND WHAT IT DOES NOT (the coverage it must not overclaim):
--   MODELLED  definitions — theorem / def / abbrev / instance (named) / axiom / opaque as callable defs, structure /
--             inductive as type nodes — named by the NAMESPACE they sit in (`namespace A … end A` around
--             `theorem B.c` is `A.B.c`: the module's namespace / end commands, read in order); references — an
--             identifier applied (`f x`), passed (`exact foo`, `apply foo`), or listed (`simp [foo, A.bar]`), joined to
--             those definitions by name; the names a declaration BINDS (binders, fun / have / let / intro, anonymous-
--             constructor patterns, match alternatives) shadow a global of the same name.
--   NOT MODELLED (a reference here is unresolved or refused, never a fabricated edge):
--     · Lean's own name resolution: `open` / `export` / `protected` (a dotted reference matches a definition's
--       dotted SUFFIX exactly — the namespaces it sits in — or is a frontier), dot notation on a typed value
--       (`h.symm` off a local is skipped; `T.vtc` off a section variable is a frontier: no type), auto-bound
--       implicits, structure fields and inductive constructors as definitions (`.nil`, `S.f`), type names
--       qualified by their namespace (a structure is named bare);
--     · EXTENSIBLE SYNTAX — `notation` / `infix` / `macro` / `syntax` / `macro_rules` / `elab` define names and forms
--       the grammar cannot know: what they introduce is no node, and code written in a user notation may not parse;
--     · PARSE COVERAGE — tree-sitter-lean recovers with ERROR regions where Lean 4's grammar outruns it (measured on
--       flowpath/lean at CART-1882: 43% of bytes inside an outermost ERROR, ~23% of declaration keywords not seen
--       as declarations). A definition inside an ERROR region is no node: `node_find` misses it and the honesty
--       ladder's "the file parsed" premise is what says so for a caller question.
--     · `where` helpers (`where_aux_def`), `mutual` blocks, `section` variables — not definitions here.

local tsutil = require 'cartograph.spec.tsutil'
local node_text = tsutil.node_text

-- (the declaration kinds a module holds; a declaration node wraps one of them, beside doc comments / attributes)
local DECL = { theorem = true, def = true, abbrev = true, instance = true, axiom = true, opaque = true,
    structure = true, inductive = true }
-- (binder forms: each names what it binds in its `name` field or, for an anonymous-constructor pattern, as plain
-- identifiers inside it)
local BINDER = { explicit_binder = true, implicit_binder = true, strict_implicit_binder = true, instance_binder = true,
    big_op_binder = true, tuple_binder = true }
local LOCAL_NAMED = { have = true, let = true }

-- ★ THE FILE'S SCOPE COMMANDS, IN DOCUMENT ORDER — parsed ones wherever recovery put them. tree-sitter-lean wraps a run
-- of declarations in an ERROR when one of them fails, and a `namespace Flowpath.Check` / `section` / `end` command
-- caught in that run is still a whole, NAMED command node (flowpath Check/Sound.lean: the file's own namespace, row 21).
-- A bare scope KEYWORD directly under an ERROR is a command that did NOT parse: from its row on, the namespace stack is
-- unknown (the DAMAGE row). One scan per file, memoized (the defs of a file are visited together)
local SCOPE = { namespace = true, section = true, ['end'] = true }
local EV = { key = nil }
local function scope_scan(root, src)
    local key = tostring(root:id()) .. ':' .. root:end_()
    if EV.key == key and (src == nil or EV.named) then return EV end
    local ev, damage = {}, nil
    -- (named commands count only OUTSIDE a declaration; a bare keyword under an ERROR is damage WHEREVER it sits —
    -- recovery can swallow `namespace Q` into the previous theorem's broken `by` block)
    local function walk(n, indecl)
        local t = n:type()
        if DECL[t] then indecl = true end
        if SCOPE[t] then
            if n:named() then
                if not indecl then
                    local nm = n:field('name')[1]
                    ev[#ev + 1] = { row = n:start(), op = t, name = (src and nm) and node_text(nm, src) or nil }
                end
                return
            elseif n:parent() and n:parent():type() == 'ERROR' then
                local r = n:start(); if not damage or r < damage then damage = r end
            end
        end
        if not n:has_error() and indecl then return end -- (a clean declaration holds no damage)
        for _, c in tsutil.inext, n, -1 do walk(c, indecl) end
    end
    walk(root, false)
    EV = { key = key, ev = ev, damage = damage, named = src ~= nil }
    return EV
end
-- the namespace prefix in force at `defn`: the scope commands before it, in order. A section opens no namespace (its
-- `end` closes it). -> 'A.B' | ''
local function namespace_at(defn, src)
    local root = defn
    while root:parent() do root = root:parent() end
    local S = scope_scan(root, src)
    local at = defn:start()
    local stack = {}
    for _, e in ipairs(S.ev) do
        if e.row >= at then break end
        if e.op == 'namespace' then stack[#stack + 1] = e.name or false
        elseif e.op == 'section' then stack[#stack + 1] = false
        else stack[#stack] = nil end
    end
    local parts = {}
    for _, x in ipairs(stack) do if x then parts[#parts + 1] = x end end
    return table.concat(parts, '.')
end

-- every name a declaration BINDS (its binders and the locals its body introduces) -> set
local function bound_in(decl, src, out)
    out = out or {}
    local function add(n) if n and n:type() == 'identifier' then out[node_text(n, src)] = true end end
    local function walk(n)
        local t = n:type()
        if BINDER[t] then
            local nm = n:field('name')
            if #nm > 0 then for _, x in ipairs(nm) do add(x) end
            else for _, x in tsutil.inamed, n, -1 do if x:type() == 'identifier' then add(x) end end end
        elseif t == 'anon_ctor_binder' then
            for _, x in tsutil.inamed, n, -1 do add(x) end
        elseif LOCAL_NAMED[t] then
            add(n:field('name')[1])
        elseif t == 'fun' then
            -- (`fun x y => …`: the identifiers before the body)
            local body = n:field('body')[1]
            for _, x in tsutil.inamed, n, -1 do
                if body and x:id() == body:id() then break end
                if x:type() == 'identifier' then add(x) end
            end
        elseif t == 'match_alt' then
            for _, p in ipairs(n:field('pattern')) do
                if p:type() == 'identifier' then add(p) end
                for _, x in tsutil.inamed, p, -1 do if x:type() == 'identifier' then add(x) end end
            end
        elseif t == 'app' then
            -- (`intro h₁ h₂` / `rintro …` / `obtain …`: the tactic's arguments are the names it binds)
            local fn = n:field('fn')[1]
            local verb = fn and fn:type() == 'identifier' and node_text(fn, src)
            if verb == 'intro' or verb == 'intros' or verb == 'rintro' then
                for _, a in ipairs(n:field('arg')) do if a:type() == 'identifier' then add(a) end end
            end
        end
        for _, c in tsutil.inamed, n, -1 do walk(c) end
    end
    walk(decl)
    return out
end

-- ★ TORN BY DAMAGED CONTEXT, NOT BY POSITION (the C/C++ rule, CART-1084). The default tears every definition after
-- a file's first error row, because a def there may have lost its enclosing qualifier. A Lean declaration's identity is
-- its HEAD (name, binders, type) plus the NAMESPACE in force: an error inside a proof BODY moves neither, and on
-- flowpath/lean the positional rule had torn 1801 of 2904 definitions (62%), every reference to them `no-def`. Torn
-- here when (1) the declaration's NAME is missing, holds an ERROR, or follows one; or (2) a scope command BEFORE it did not parse (scope_scan's
-- damage row) — the namespace stack after it is unknown, so its qualified name is too
local function has_error_node(n)
    if n:type() == 'ERROR' then return true end
    if not n:has_error() then return false end
    for _, c in tsutil.inext, n, -1 do if has_error_node(c) then return true end end
    return false
end
-- (2) a scope command before `dn` that did not parse: its namespace is unknown
local function damaged_after(dn)
    local root = dn
    while root:parent() do root = root:parent() end
    local row = scope_scan(root).damage
    return row ~= nil and dn:start() > row
end
local function torn_context(dn)
    -- (an ERROR AROUND the declaration — recovery wraps a whole run of declarations — damages nothing by itself: its
    -- name is its own, and its namespace comes from the module-level commands, which (2) checks for swallowed ones)
    -- (the NAME is the identity: torn when no name was parsed, the name holds an error, or an error comes BEFORE it.
    -- An error after it — in the binders, the type, the body — moves no name: flowpath's `unwind_len {st : …}` had an
    -- ERROR among its binders and every reference to it read `no-def`)
    for c, fld in dn:iter_children() do
        if fld == 'name' then return has_error_node(c) or damaged_after(dn) end
        if has_error_node(c) then return true end
    end
    return true
end

local NOREF = { import = true, open = true, namespace = true, section = true, ['end'] = true }
local BOUND = setmetatable({}, { __mode = 'k' })
local function decl_of(n)
    while n and not DECL[n:type()] do n = n:parent() end
    return n
end

return {
    exts = { 'lean' },
    functions = [=[
        (theorem name: (identifier) @name) @def
        (def name: (identifier) @name) @def
        (abbrev name: (identifier) @name) @def
        (instance name: (identifier) @name) @def
        (axiom name: (identifier) @name) @def
        (opaque name: (identifier) @name) @def
    ]=],
    -- (types: browse-only type nodes — `node_find` finds them; they take no call edges)
    interface = [=[
        (structure name: (identifier) @struct) @def
        (inductive name: (identifier) @struct) @def
    ]=],
    -- (references: EVERY identifier in a term — applied `f x`, passed `exact foo`, listed `simp [foo]`, a bare term
    -- `:= foo`, an operand, an anonymous constructor's part — less the DEFINING ones, skip_call below. Only three
    -- positions at first and `theorem t : P := entryB_sound` named nothing). Rooted at the PARENT: the extractor's walk
    -- gathers call matches at nodes with children only (a call is never a leaf there), and an identifier is one)
    calls = [=[ (_ (identifier) @name @call) ]=],
    mention_types = { identifier = true },
    -- (CALL POSITIONS, CART-0499: an application's callee is its `fn` field — `f x`; every other identifier in a term
    -- is a reference by value)
    call_positions = { app = 'fn' },
    torn_context = torn_context,
    -- (`import Flowpath.Check.Sound` binds the module file Flowpath/Check/Sound.lean: a cross-file reference reaches the
    -- definitions of what the file imports. An import binds no alias — names come in by their full name)
    import_query = [=[ (import name: (identifier) @path) ]=],
    resolve_import = function (mod, files)
        -- (the extraction root may sit above or inside the source root: match the path suffix either way,
        -- unique-or-refuse, as haskell's modules do)
        local suffix, hit = mod:gsub('%.', '/') .. '.lean', nil
        for f in pairs(files) do
            if f == suffix or f:sub(-#suffix - 1) == '/' .. suffix or suffix:sub(-#f - 1) == '/' .. f then
                if hit then return nil end
                hit = f
            end
        end
        return hit
    end,
    is_method = function () return false end,
    -- (a definition is named by the namespace it sits in: `namespace A … theorem B.c` is A.B.c)
    qualify = function (name, defn, src)
        local ns = namespace_at(defn, src)
        if ns == '' then return name end
        return ns .. '.' .. name
    end,
    -- ★ A DOTTED REFERENCE IS A PATH, MATCHED AS A SUFFIX — never a tail guess. `Tables.vtc` inside namespace
    -- Flowpath.Check names Flowpath.Check.Tables.vtc: every definition is also keyed by each dotted SUFFIX of its full
    -- name (two segments or more), and a dotted reference resolves exactly or not at all. A tail join had linked
    -- `Tables.hp` (a structure FIELD, no definition) and `T.hp` (dot notation on a value of type Tables) to an unrelated
    -- Flowpath.Js.Ex.hp: 1455 of 2631 dotted references on flowpath/lean landed on a target whose name did not end with
    -- the spelling. Dot notation on a typed value (`h.symm`, `T.vtc`) is now a frontier — no type is known
    alt_keys = function (name)
        local out, parts = {}, vim.split(name, '.', { plain = true })
        for i = 2, #parts - 1 do out[#out + 1] = table.concat(parts, '.', i) end
        return out
    end,
    exact_only_key = function (name) return name:find('.', 1, true) ~= nil end,
    -- (a declaration's BINDERS are its parameters, and a parameter shadows a global of its name — even one defined in
    -- the same file, which a local's shadow does not: the parameter list answers alone, as haskell's does. fn_params
    -- takes each binder's FIRST name: `(x y : Nat)`'s y is a local of fn_locals below)
    params_of = function (def)
        for _, c in tsutil.inamed, def, -1 do if c:type() == 'binders' then return c end end
    end,
    bound_names_shadow = 'params',
    -- (the names a declaration binds shadow a global of the same name: a call through one is that local)
    fn_locals = function (def, src, t)
        bound_in(def, src, t)
    end,
    -- (`h.symm` where h is a LOCAL of the declaration: a projection off a value, no global name — skipped rather than
    -- tail-joined to some `Foo.symm`)
    skip_call = function (calln, src)
        local nm = calln:type() == 'identifier' and calln or calln:field('fn')[1]
        if not (nm and nm:type() == 'identifier') then return false end
        -- (a DEFINING identifier is no reference: the `name` field of what holds it — a declaration, a binder, a
        -- namespace / section / end, a constructor, a have / let — and an import's or an open's operand)
        local par = nm:parent()
        if par then
            for _, x in ipairs(par:field('name')) do if x:id() == nm:id() then return true end end
            if NOREF[par:type()] then return true end
        end
        local text = node_text(nm, src)
        local head = text:match('^([^%.]+)%.')
        if not head then return false end
        local d = decl_of(calln)
        if not d then return false end
        local b = BOUND[d]
        if not b then b = bound_in(d, src); BOUND[d] = b end
        return b[head] == true
    end,
}
