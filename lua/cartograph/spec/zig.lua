-- The ZIG language spec (L0 grammar binding + L1 name model) — the FIRST
-- per-language module extracted from the engine ([[cartograph-spec-layering]]
-- P1 step 2, the proof move). zig was chosen for its dense typed hooks (the
-- TYPES capability group). PURE MOTION from providers/treesitter.lua: the
-- zig_* helpers + the M.spec.zig entry, verbatim; the engine now does
-- `M.spec.zig = require('cartograph.spec.zig')`. Shared node primitives come
-- from the tsutil substrate (the only cross-module dependency); everything
-- else is zig-local. Gate: matrix-identical (gate zig).

-- @langs zig — a spec IS one grammar's mapping, so every node type here is
-- zig's by construction.

local node_text = require('cartograph.spec.tsutil').node_text
local tsutil = require 'cartograph.spec.tsutil' -- (tsutil.inext: indexed child iteration, CART-1453)

-- zig_base_type peels *, ?, [], [N] wrappers to the base type identifier,
-- returning it only when PascalCase (Zig convention: types are PascalCase,
-- values camelCase — so `u32`/`usize`/`bool` builtins never key a struct).
local function zig_base_type(node, src)
    if not node then return nil end
    local t = node:type()
    if t == 'pointer_type' or t == 'optional_type'
        or t == 'slice_type' or t == 'array_type' then
        for _, c in tsutil.inamed, node, -1 do
            local inner = zig_base_type(c, src)
            if inner then return inner end
        end
        return nil
    end
    if t == 'identifier' then
        local nm = node_text(node, src)
        return nm:match('^%u') and nm or nil
    end
    return nil -- builtin_type / error_union / anonymous struct → not keyable
end

-- Def-side companion to zig_recv_type: the receiver type of a TOP-LEVEL fn is
-- its first parameter's type, when that param is a POINTER to a PascalCase
-- struct (`fn m(self: *T, ...)` — the Zig method convention; `x.m()` resolves
-- `m` in x's type namespace passing x first). Keying the def `T.m` here meets
-- the call `x.m()` (x:*T) keyed `T.m` on zig_recv_type's side, so `@This()`
-- aliasing (`const Func = @This()`) is irrelevant: both use the type NAME as
-- written in the receiver param. Gated to POINTER receivers (`self: *T`) on
-- BOTH sides — symmetric, and measured the best config: value-receiver methods
-- stay bare (keeping their same-file tail reach), which both resolves MORE
-- (they'd otherwise strand on cross-module exact misses) and avoids keying the
-- constructor's value first-param (`gpa: Allocator`) as a bogus method owner.
-- Receiver-less (static) fns and non-struct first params stay bare.
local function zig_method_owner(defn, src)
    for _, c in tsutil.inext, defn, -1 do
        if c:type() == 'parameters' then
            for _, pc in tsutil.inext, c, -1 do
                if pc:type() == 'parameter' then
                    -- parameter = (identifier <name>) <type>; the receiver
                    -- type is the second named child.
                    local seen_name, tynode
                    for _, cc in tsutil.inamed, pc, -1 do
                        if not seen_name then seen_name = true
                        else tynode = cc break end
                    end
                    if tynode and tynode:type() == 'pointer_type' then
                        return zig_base_type(tynode, src)
                    end
                    return nil -- first param isn't a pointer receiver
                end
            end
            return nil -- no params → static/free fn
        end
    end
end

-- Value-receiver dual-key (the sound half zig_method_owner leaves out). A
-- top-level `fn eql(self: Foo, ...)` takes its receiver BY VALUE, so qualify
-- keeps it bare (its same-file `eql()` reach). But a POINTER-typed caller
-- (`p.eql()`, p:*Foo) keys `Foo.eql` exact — and exact-only refuses rather
-- than fall back to bare, so today that call misses its own value-recv method.
-- alt_keys adds the `Foo.eql` exact key IN ADDITION to the bare one: unique
-- cross-file → resolves, same-named across modules → honest ambiguous-refuse,
-- same-file → same-file priority picks it. Gated to a GENUINE receiver — the
-- first param named `self` (the @This file-struct idiom; `Self` is never
-- unique so those keys only ever resolve same-file) OR the lowercased type
-- (`symbol: Symbol`) — which dodges the constructor trap (`init(gpa: Allocator)`
-- keys nothing: gpa is neither `self` nor `allocator`... it's an arg, not a
-- receiver). Value (identifier) type ONLY — pointers are zig_method_owner's.
local function zig_value_owner(defn, src)
    for _, c in tsutil.inext, defn, -1 do
        if c:type() == 'parameters' then
            for _, pc in tsutil.inext, c, -1 do
                if pc:type() == 'parameter' then
                    local nm, tynode
                    for _, cc in tsutil.inamed, pc, -1 do
                        if not nm then nm = node_text(cc, src)
                        else tynode = cc break end
                    end
                    if tynode and tynode:type() == 'identifier' then
                        local ty = node_text(tynode, src)
                        if ty:match('^%u') and nm
                            and (nm == 'self' or nm == ty:lower()) then
                            return ty
                        end
                    end
                    return nil -- first param isn't a value receiver
                end
            end
            return nil
        end
    end
end

local function zig_recv_type(calln, recv, src)
    local p = calln:parent()
    while p do
        local t = p:type()
        if t == 'function_declaration' then
            for _, c in tsutil.inext, p, -1 do
                if c:type() == 'parameters' then
                    for _, pc in tsutil.inext, c, -1 do
                        if pc:type() == 'parameter' then
                            local nm, tynode
                            for _, cc in tsutil.inamed, pc, -1 do
                                if cc:type() == 'identifier' and not nm then
                                    nm = node_text(cc, src)
                                elseif nm and not tynode then
                                    tynode = cc
                                end
                            end
                            if nm == recv then
                                -- symmetric with zig_method_owner (def side):
                                -- type ONLY pointer receivers (`recv: *T`). A
                                -- value receiver (`mir: Mir`) is left bare so
                                -- it takes the same-file tail path — otherwise
                                -- a value-receiver call would key `T.method`
                                -- and mis-match a DIFFERENT file's pointer-
                                -- receiver `T` (same-named type, other module).
                                if tynode and tynode:type() == 'pointer_type' then
                                    return zig_base_type(tynode, src)
                                end
                                return nil
                            end
                        end
                    end
                end
            end
            return nil -- reached the fn; recv is not one of its params
        end
        if t == 'source_file' then return nil end
        p = p:parent()
    end
end

-- The base TYPE of an identifier `name` declared as a parameter of node's
-- enclosing function (ANY receiver form — value or pointer, unlike zig_recv_type
-- which is pointer-only). Used to type an instance-chain ROOT (`analysis` in
-- `analysis.air.extraData()`, from `fn f(analysis: *Analysis)`). `self` is a
-- normal param (`fn m(self: *Foo)`), so it is covered too. Returns a PascalCase
-- base or nil (a builtin/generic/unknown param type is not keyable).
local function zig_ident_type(node, name, src)
    local p = node:parent()
    while p do
        local t = p:type()
        if t == 'function_declaration' then
            for _, c in tsutil.inext, p, -1 do
                if c:type() == 'parameters' then
                    for _, pc in tsutil.inext, c, -1 do
                        if pc:type() == 'parameter' then
                            local pn, tynode
                            for _, cc in tsutil.inamed, pc, -1 do
                                if not pn then pn = node_text(cc, src)
                                else tynode = cc break end
                            end
                            if pn == name then return zig_base_type(tynode, src) end
                        end
                    end
                end
            end
            return nil
        end
        if t == 'source_file' then return nil end
        p = p:parent()
    end
end

-- LOCAL FIELD-ACCESS TYPING (one hop): a local `const x = ROOT.field` where ROOT
-- is a parameter of the enclosing fn. So a call `x.method()` is treated as the
-- field chain `ROOT.field.method()` and resolved by resolve_field_chain (no new
-- post-pass). The dominant local idiom (`const sema = …; sema.typeOf()`).
-- PERF: the map is built ONCE PER FILE (a single traversal, fn-scoped) and cached
-- on the src string — a per-call body walk was O(calls×body) and blew extraction
-- from 90s to >400s. zig_local_field then does an O(depth) walk-up + O(1) lookup.
-- Single-binding only: a name declared >1× in a fn → false (ambiguous, sound).
local function build_zig_lf_map(tsroot, src)
    local map = {} -- fn:id() -> { localname -> {ptype, field} | false }
    local function walk(n, curfn)
        local t = n:type()
        if t == 'function_declaration' then curfn = n end
        if t == 'variable_declaration' and curfn then
            local nm, rhs, seen
            for _, c in tsutil.inamed, n, -1 do
                if not seen and c:type() == 'identifier' then
                    nm = node_text(c, src); seen = true
                elseif seen and not rhs then rhs = c end
            end
            if nm and rhs and rhs:type() == 'field_expression' then
                local ro = rhs:field('object')[1]
                local fld = rhs:field('member')[1]
                if ro and ro:type() == 'identifier' and fld then
                    local pt = zig_ident_type(rhs, node_text(ro, src), src)
                    if pt then
                        local fid = curfn:id()
                        map[fid] = map[fid] or {}
                        if map[fid][nm] == nil then
                            map[fid][nm] = { ptype = pt, field = node_text(fld, src) }
                        else map[fid][nm] = false end -- redeclared → ambiguous
                    end
                end
            end
        end
        for _, c in tsutil.inext, n, -1 do walk(c, curfn) end
    end
    walk(tsroot, nil)
    return map
end
local zig_lf_src, zig_lf_map
local function zig_local_field(calln, name, src)
    if src ~= zig_lf_src then
        local r = calln
        while r:parent() do r = r:parent() end
        zig_lf_map = build_zig_lf_map(r, src)
        zig_lf_src = src
    end
    local p = calln:parent()
    while p do
        local t = p:type()
        if t == 'function_declaration' then
            local e = zig_lf_map[p:id()]
            local rec = e and e[name]
            if rec then return rec.ptype, rec.field end
            return nil
        end
        if t == 'source_file' then return nil end
        p = p:parent()
    end
end

-- Z1b return-type LOCAL inference ([[cartograph-local-type-inference]]): set-once
-- local const bound to a CALL — `const x = C.init(...)` / `const x = f(...)` —
-- typed by that call's declared return. Map: fn:id() → { localname → {r,c} of
-- the callee's @name | false }. The {r,c} matches how extract keys the callee
-- call (identifier, or field_expression member) so resolve_returns' callidx
-- finds the determining call and reads its target's n.ret. CONST only (provably
-- set-once; `var` can be reassigned → skip, sound). Redeclared → false.
local function build_zig_ret_map(tsroot, src)
    local map = {}
    local function walk(n, curfn)
        local t = n:type()
        if t == 'function_declaration' then curfn = n end
        if t == 'variable_declaration' and curfn
            and node_text(n, src):match('^const%f[%W]') then
            local nm, rhs, seen
            for _, c in tsutil.inamed, n, -1 do
                if not seen and c:type() == 'identifier' then
                    nm = node_text(c, src); seen = true
                elseif seen and not rhs then rhs = c end
            end
            if nm and rhs and rhs:type() == 'call_expression' then
                local fe = rhs:field('function')[1]
                local namenode
                if fe and fe:type() == 'identifier' then namenode = fe
                elseif fe and fe:type() == 'field_expression' then
                    namenode = fe:field('member')[1]
                end
                if namenode then
                    local fid = curfn:id()
                    map[fid] = map[fid] or {}
                    if map[fid][nm] == nil then
                        local r, c = namenode:start()
                        map[fid][nm] = { r = r, c = c }
                    else map[fid][nm] = false end -- redeclared → ambiguous
                end
            end
        end
        for _, c in tsutil.inext, n, -1 do walk(c, curfn) end
    end
    walk(tsroot, nil)
    return map
end
local zig_ret_src, zig_ret_map
local function zig_local_retpos(calln, name, src)
    if src ~= zig_ret_src then
        local r = calln
        while r:parent() do r = r:parent() end
        zig_ret_map = build_zig_ret_map(r, src)
        zig_ret_src = src
    end
    local p = calln:parent()
    while p do
        local t = p:type()
        if t == 'function_declaration' then
            local e = zig_ret_map[p:id()]
            return (e and e[name]) or nil -- {r,c}, or nil (nil/false = no set-once call binding)
        end
        if t == 'source_file' then return nil end
        p = p:parent()
    end
end

-- Zig @import module binding: scan `const NAME = @import("path.zig")` binds so
-- the module-alias pass (resolve_module_alias) can resolve `NAME.member()` to
-- that file's export — binding beats name-match ([[cartograph-linker]] layer 1).
-- Returns {alias, path} per bind; only `.zig` paths (a project file); std/
-- builtin imports ("std", "builtin") are left for resolve_import to reject.
-- A file-duplicated alias (two imports, same name) is dropped — ambiguous.
local function zig_imports(tsroot, src)
    local seen, dup = {}, {}
    local function walk(n)
        if n:type() == 'variable_declaration' then
            local alias, bf
            for _, c in tsutil.inext, n, -1 do
                local t = c:type()
                if t == 'identifier' and not alias then alias = node_text(c, src)
                elseif t == 'builtin_function' then bf = c end
            end
            if alias and bf then
                local bi, path
                for _, c in tsutil.inext, bf, -1 do
                    local t = c:type()
                    if t == 'builtin_identifier' then bi = node_text(c, src)
                    elseif t == 'arguments' then
                        for _, a in tsutil.inext, c, -1 do
                            if a:type() == 'string' then
                                path = node_text(a, src):gsub('^["\']', '')
                                    :gsub('["\']$', '')
                                break
                            end
                        end
                    end
                end
                if bi == '@import' and path then
                    if seen[alias] and seen[alias] ~= path then dup[alias] = true
                    else seen[alias] = path end
                end
            end
        end
        for _, c in tsutil.inext, n, -1 do walk(c) end
    end
    walk(tsroot)
    -- ⚠ SORTED, because THIS LIST'S ORDER BECOMES THE GRAPH'S. The caller appends
    -- one `import` edge per entry (providers/treesitter.lua, the @import module
    -- binding block), so `pairs(seen)` — hash order over alias names — decided the
    -- order 374 of zig's 25172 edges were written in. LuaJIT 2.1 randomises its
    -- string hash seed PER PROCESS, so the same tree produced a differently
    -- ordered graph on every run (CART-0790; found by tools/determinism.lua, which
    -- named `edges_pre` as the earliest moving layer on zig and on no other corpus
    -- of the 19 swept).
    -- ★ THE MULTISET WAS ALWAYS IDENTICAL — the same 25172 edges, permuted — which
    -- is why every check passed: `refs` is a COUNT, and a count is stable under
    -- permutation. The alias is unique in `seen`, so sorting on it is total.
    local out = {}
    for alias, path in pairs(seen) do
        if not dup[alias] then out[#out + 1] = { alias = alias, path = path } end
    end
    table.sort(out, function (a, b) return a.alias < b.alias end)
    return out
end

-- Zig STD-ALIAS binding ([[cartograph-stdlib-profile]] bucket A, the 34% lever
-- sized on tigerbeetle): names bound to the standard library via an explicit
-- `const NAME = @import("std"|"builtin")` or a field-chain ROOTED at such a name
-- (`const assert = std.debug.assert`, `const mem = std.mem`, `const pa =
-- std.heap.page_allocator`). std is ALIAS-imported in real zig apps — it almost
-- never appears as a literal `std.` receiver — so bare `assert()` / `mem.eql()`
-- are the dominant unresolved shape. The binding is AUTHORITATIVE and SELF-
-- EVIDENCING: the RHS literally names std, so a call whose ROOT is NAME is a
-- standard-library call regardless of any project def sharing the leaf (a
-- file-scoped const shadows them). This is the SOUND activation the distilled
-- free-set lacked (the type-precise revert): no curation, no profile — the
-- source declares it. Returns a per-file MAP name -> CANONICAL std path
-- (`assert`→"std.debug.assert", `mem`→"std.mem", `h`→"std.Build.Cache.hasher_init"
-- transitively) — the disposition pass keys the call root against it (a present
-- value is truthy = membership) AND the mint pass rebuilds the symbol from it.
-- Ambiguous names (also bound to a non-std value in the file) are dropped, like
-- zig_imports.
local function zig_std_aliases(tsroot, src)
    -- the leftmost identifier of a field-chain (std.debug.assert -> "std");
    -- a bare identifier RHS (const x = mem) returns its own text
    local function chain_root(v)
        while v and v:type() == 'field_expression' do v = v:field('object')[1] end
        if v and v:type() == 'identifier' then return node_text(v, src) end
    end
    -- @import("std")/("builtin") on a builtin_function node -> the arg, else nil
    local function std_import(v)
        if not v or v:type() ~= 'builtin_function' then return nil end
        local bi, path
        for _, c in tsutil.inext, v, -1 do
            local t = c:type()
            if t == 'builtin_identifier' then bi = node_text(c, src)
            elseif t == 'arguments' then
                for _, a in tsutil.inext, c, -1 do
                    if a:type() == 'string' then
                        path = node_text(a, src):gsub('^["\']', ''):gsub('["\']$', '')
                        break
                    end
                end
            end
        end
        if bi == '@import' and (path == 'std' or path == 'builtin') then return path end
    end

    local decls = {} -- ordered { name, root, rhs (chain text), imp (std/builtin) }
    local function walk(n)
        if n:type() == 'variable_declaration' then
            local name, value, eq = nil, nil, false
            for _, c in tsutil.inext, n, -1 do
                local t = c:type()
                if t == '=' then eq = true
                elseif not eq and t == 'identifier' and not name then
                    name = node_text(c, src)
                elseif eq and not value and c:named() then value = c end
            end
            if name and value then
                decls[#decls + 1] = { name = name, root = chain_root(value),
                    rhs = node_text(value, src):gsub('%s+', ''), imp = std_import(value) }
            end
        end
        for _, c in tsutil.inext, n, -1 do walk(c) end
    end
    walk(tsroot)

    -- seed: names bound directly to @import("std"|"builtin") — path = the arg
    local paths = {}
    for _, d in ipairs(decls) do if d.imp then paths[d.name] = d.imp end end
    -- fixpoint: a decl whose chain-root is already std gets the canonical path
    -- of that root with the RHS's post-root suffix appended (std.mem → the
    -- root "std" resolves to "std", suffix ".mem" → "std.mem").
    local changed = true
    while changed do
        changed = false
        for _, d in ipairs(decls) do
            if not d.imp and d.root and paths[d.root] and not paths[d.name] then
                local suffix = d.rhs and d.rhs:sub(#d.root + 1) or ''
                paths[d.name] = paths[d.root] .. suffix
                changed = true
            end
        end
    end
    -- drop names that ALSO carry a non-std binding in the file (ambiguous)
    local other = {}
    for _, d in ipairs(decls) do
        if not d.imp and not (d.root and paths[d.root]) then other[d.name] = true end
    end
    local out = {}
    for name, p in pairs(paths) do if not other[name] then out[name] = p end end
    return out
end

-- THE WRITE AXIS FOR ZIG (CART-2130; CART-0532 left zig out until it had var nodes, CART-0538). A zig assignment is a
-- variable_declaration with NO leading `const` / `var` token — the same node type as a declaration, which BINDS and is
-- never a write: `counter = loc;`, `counter += 1;`, `arr[i] = 2;`, `s.a = 3;`. The target chains up through the OBJECT
-- side of a field_expression (its member is a field name, not the var) and of an index_expression (the index reads);
-- it must stand BEFORE the assignment operator — the value side reads. A compound `+=` is a write, as rust's.
-- ORACLE: zig refuses to reassign a container `const`, so a rebind reported against one is a false write (lib/std: 0).
local ZIG_DECL_TOK = { const = true, var = true }
local function zig_is_write(c, n)
    local cur, p = c, n
    while p do
        local pt = p:type()
        if pt == 'field_expression' then
            -- (only the OBJECT side is the written var: the MEMBER names a field of whatever the object holds —
            -- `ais.indent_delta = x` had counted as a rebind of the file's `const indent_delta`, a zig compile error)
            local obj = p:field('object')[1]
            if not (obj and obj:id() == cur:id()) then return false end
            cur, p = p, p:parent()
        elseif pt == 'index_expression' then
            if p:named_child(0) ~= cur then return false end -- the INDEX reads
            cur, p = p, p:parent()
        else
            break
        end
    end
    if not (p and p:type() == 'variable_declaration') then return false end
    local cid = cur:id()
    for _, ch in tsutil.inext, p, -1 do
        if not ch:named() then
            local t = ch:type()
            if ZIG_DECL_TOK[t] then return false end -- a declaration binds
            if t:sub(-1) == '=' then return false end -- past the operator: the value reads
        elseif ch:id() == cid then
            return true
        end
    end
    return false
end

return {
    -- DESCENT (CART-0466): zig's `enum_declaration` holds its members as direct children
    -- (`enum { a, b }` -> container_field, container_field), so it IS a block — in zig.
    -- java spells its enum the same way with a different shape, which is why this is
    -- declared here and not in the browser's global set.
    descent_blocks = { enum_declaration = true },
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
        index_expression = 'object', -- s[i]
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
        field_expression = 1, -- ★ o.NAME is child 1 with NO field, where c/cpp/rust
        -- spell the SAME node type with a `field` field. One node-type name, two
        -- relations -- the defect that kept ruby and haskell silently broken
        -- inside the old call list (CART-0499)
    },
    -- CALL POSITIONS (CART-0499): parent node type -> which child holds the
    -- CALLEE NAME, as a field name or a named-child index. Replaces a
    -- hardcoded four-name or-chain inline in the provider that php, java,
    -- bash, rust macros, ruby and haskell were all missing from -- so a call
    -- to a corpus-unique function became a fn REFERENCE and minted a `reg`
    -- edge ("kept alive by top-level DATA"), a different fact. 96.6% of
    -- mantisbt's reg occurrences were mislabelled calls.
    call_positions = {
        call_expression = 'function', -- g(1)
    },
        exts = { 'zig' },
        functions = [=[
            (function_declaration name: (identifier) @name) @def
        ]=],
        -- CONTAINER-SCOPE bindings (CART-0538): a zig file IS a struct, and its `var x: T = …` / `const x = …` are its
        -- state. No vars query minted ZERO var nodes, so the write axis, the atlas ladder and every var consumer were
        -- empty for zig whatever is_write said. At source_file scope every variable_declaration declares (an
        -- assignment cannot stand there), and the name is the identifier right after the `const` / `var` token — the
        -- value sits after `=`, never there. `extern var x: T;` / `extern const x: T addrspace(.input);` declare with no
        -- value (@vdecl: no `=` in the declaration at all — an `addrspace(…)` after the type defeated a positional form).
        is_write = zig_is_write, -- CART-2130
        -- the PREFILTER: every immediate parent type a zig write mention can have (the classifier is never called
        -- without it)
        write_gate = { variable_declaration = true, field_expression = true, index_expression = true },
        vars = [=[
            (source_file (variable_declaration ["const" "var"] . (identifier) @vname "=" . _ @value) @vdef)
            (source_file ((variable_declaration ["const" "var"] . (identifier) @vname) @vdecl (#not-match? @vdecl "=")))
        ]=],
        calls = [=[
            (call_expression function: (identifier) @name) @call
            (call_expression
                function: (field_expression member: (identifier) @name)) @call
        ]=],
        params_field = 'parameters',
        -- ★ `parameters` IS A CHILD, NOT A FIELD of zig's function_declaration (CART-1929 — CART-0438's c / cpp defect
        -- again): `params_field` alone found nothing, so every zig function carried no parameters, flow had no
        -- parameter defs, and the mention pass had no binder list — `fn same(dir: u32)` linked its `dir` to a function
        -- dir. The positional twin answers the child; each `parameter`'s first identifier is its name
        params_of = function (def)
            for _, c in tsutil.inext, def, -1 do
                if c:type() == 'parameters' then return c end
            end
        end,
        body_field = 'body',
        fn_types = { function_declaration = true },
        -- a fn nested in a struct_declaration is a member (of the enclosing
        -- `const T = struct`); a top-level fn is free
        is_method = function (_, def)
            local p = def:parent()
            while p do
                local t = p:type()
                if t == 'struct_declaration' then return true end
                if t == 'source_file' then break end
                p = p:parent()
            end
            return false
        end,
        -- member fn → T.method (T = the const the struct value is bound to)
        qualify = function (name, defn, src)
            local p = defn:parent()
            while p do
                local t = p:type()
                if t == 'struct_declaration' then
                    local vd = p:parent()
                    if vd and vd:type() == 'variable_declaration' then
                        for _, c in tsutil.inext, vd, -1 do
                            if c:type() == 'identifier' then
                                return node_text(c, src) .. '.' .. name
                            end
                        end
                    end
                    return name
                end
                if t == 'source_file' then break end
                p = p:parent()
            end
            -- R5 method keying: a top-level fn whose first param is a pointer
            -- receiver (`fn fail(func: *Func, ...)`) is a method of that type →
            -- key `Func.fail`. It lands in exact['Func.fail'] (so a receiver
            -- call `func.fail()` resolves) AND in tail['fail'] (so same-file
            -- bare `fail()` calls keep their file-local reach). The type is
            -- taken from the receiver param (not the filename), so the
            -- `const Func = @This()` alias pattern keys consistently with the
            -- call side. Receiver-less / value-receiver fns stay bare.
            local owner = zig_method_owner(defn, src)
            if owner then return owner .. '.' .. name end
            return name
        end,
        -- value-receiver dual-key: a bare (value-receiver) top-level method also
        -- gets a `Type.method` exact key so a pointer-typed receiver call finds
        -- it (see zig_value_owner). Only bare names (top-level, non-pointer);
        -- struct-nested / pointer-receiver defs already carry a dotted key.
        alt_keys = function (name, defn, src)
            if name:find('.', 1, true) then return {} end
            local owner = zig_value_owner(defn, src)
            return owner and { owner .. '.' .. name } or {}
        end,
        -- R5 receiver typing (call side): `recv.method()` keys `Type.method`
        -- exact. A PascalCase receiver IS the type (`Foo.init` → `Foo.init`); a
        -- lowercase receiver is an instance typed from the enclosing fn's params
        -- (`sema: *Sema` → `sema.x()` = `Sema.x`). The def side (qualify above +
        -- struct methods) keys the same `Type.method`, so the two meet. Hedged
        -- (~): dispatch is static-nearest; a comptime-generic call could differ.
        qualify_call = function (calln, name, src)
            if calln:type() ~= 'call_expression' then return nil end
            local fe = calln:field('function')[1]
            if not fe or fe:type() ~= 'field_expression' then return nil end
            local obj = fe:field('object')[1]
            -- a multi-level chain `root.Type.method()` (obj is itself a
            -- field_expression) is NOT keyed here: it already resolves via the
            -- bare-tail + same-file path, and diverting it to an exact-only
            -- `Type.method` key LOSES those same-file hits on a miss. The
            -- cross-file chains (bare tail refuses) are upgraded additively by
            -- resolve_chain_type (a post-pass, unresolved-only).
            if not obj or obj:type() ~= 'identifier' then return nil end
            local recv = node_text(obj, src)
            if recv:match('^%u') then -- PascalCase receiver = the type itself
                return recv .. '.' .. name, { rule = 'type-recv' }, nil, nil, nil, 'written' -- (CART-0695)
            end
            local ty = zig_recv_type(calln, recv, src)
            if ty then return ty .. '.' .. name, { rule = 'recv-typed' }, nil, nil, nil, 'binder' end
            return nil
        end,
        -- a typed receiver key (`Type.method`) is exact-or-nothing: a miss is an
        -- honest frontier (an external/std method, or file-as-struct not in the
        -- corpus), NEVER a promiscuous tail guess onto some unrelated `X.method`.
        exact_only_key = function (name)
            return name:match('^%u[%w_]*%.') ~= nil
        end,
        entry_names = { main = true },
        -- a .zig file is a namespace (imported by @import path); bare names are
        -- file-local, struct-qualified `T.method` cross files via the type name
        scope = function (file, _) return file end,
        -- `pub` = exported (visible through @import); no in-file caller says nothing
        exported_def = function (defn, src)
            return node_text(defn, src):match('^pub%f[%A]') ~= nil
        end,
        id_fn_refs = false,
        -- Zig builtins are @-prefixed (their own node, not identifier calls);
        -- these are common std/method verbs that must not absorb a project def
        stdlib_names = { init = true, deinit = true, alloc = true, free = true,
            create = true, destroy = true, append = true, print = true,
            format = true, expect = true, expectEqual = true, len = true,
            deref = true, ptr = true, items = true, slice = true, next = true,
            reset = true, deinitialize = true, allocator = true, dupe = true,
            writeAll = true, write = true, read = true, close = true,
            toOwnedSlice = true, ensuretotal = true, get = true, put = true,
            contains = true, count = true, clone = true, resize = true,
            -- std.io.Writer verbs — a `writer.writeInt()` names the std writer,
            -- never a project method (kept out of the receiver-typed index)
            writeInt = true, writeByte = true, writeByteNTimes = true,
            writeStruct = true, flush = true },
        -- @import module binding: `const Foo = @import("foo.zig")` binds Foo to
        -- that file; a `Foo.member()` call then resolves to foo.zig's export via
        -- resolve_module_alias (binding beats name-match). scan_imports collects
        -- the binds; resolve_import maps a `.zig` path (relative to the importing
        -- file) to a corpus file; recv_local preserves the single-identifier
        -- receiver so a LOWERCASE alias (`const bar = @import(…); bar.run()`,
        -- which R5 leaves bare) is still recognized by the alias pass.
        scan_imports = zig_imports,
        -- std-alias binding: the per-file name-set bound to the standard library
        -- (`const assert = std.debug.assert`) — resolve_std_alias dispositions a
        -- call whose root is in this set to the std-alias external face.
        std_aliases = zig_std_aliases,
        resolve_import = function (path, files, from)
            if not path:match('%.zig$') then return nil end -- std/builtin → ext
            local dir = from and from:match('^(.*)/[^/]*$') or ''
            local rel = (dir ~= '' and dir .. '/' or '') .. path
            rel = rel:gsub('/%./', '/')                 -- collapse /./
            while rel:find('/[^/]+/%.%./') do           -- collapse a/../
                rel = rel:gsub('/[^/]+/%.%./', '/', 1)
            end
            rel = rel:gsub('^%./', '')
            while rel:find('^%.%./') do rel = rel:gsub('^%.%./', '') end
            if files[rel] then return rel end
        end,
        recv_local = function (calln, src)
            if calln:type() ~= 'call_expression' then return nil end
            local fe = calln:field('function')[1]
            if not fe or fe:type() ~= 'field_expression' then return nil end
            local obj = fe:field('object')[1]
            if obj and obj:type() == 'identifier' then
                return node_text(obj, src)
            end
        end,
        -- the leftmost identifier of a DEEP receiver chain: `std.mem.eql()` →
        -- "std" ([[cartograph-stdlib-profile]] deep-chain rung). Complements
        -- recv_local — it fires ONLY when the receiver is itself a field
        -- expression (multi-level), so a single-identifier receiver stays
        -- recv_local's job and nothing is stored twice. Used by
        -- resolve_std_alias to catch std written WITHOUT an alias
        -- (`std.mem.eql`, not `const eql = std.mem.eql`). A chain rooted at a
        -- call (`foo().bar.m()`) has no static root → nil (conservative).
        recv_root = function (calln, src)
            if calln:type() ~= 'call_expression' then return nil end
            local fe = calln:field('function')[1]
            if not fe or fe:type() ~= 'field_expression' then return nil end
            local obj = fe:field('object')[1]
            if not obj or obj:type() ~= 'field_expression' then return nil end
            while obj and obj:type() == 'field_expression' do
                obj = obj:field('object')[1]
            end
            if obj and obj:type() == 'identifier' then
                return node_text(obj, src)
            end
        end,
        -- the full receiver-chain TEXT of a field call, ONLY when it is a pure
        -- dotted identifier chain (`std.mem.eql` → "std.mem", `mem.eql` → "mem",
        -- `Io.Dir.rename` → "Io.Dir"). nil if the receiver contains a call/index/
        -- deref (no static path). The std-alias mint pass rebuilds the canonical
        -- symbol as: alias-path(root) ++ (recvpath minus root) ++ "." ++ callee.
        recv_path = function (calln, src)
            if calln:type() ~= 'call_expression' then return nil end
            local fe = calln:field('function')[1]
            if not fe or fe:type() ~= 'field_expression' then return nil end
            local obj = fe:field('object')[1]
            if not obj then return nil end
            -- pure identifier chain only: every node down the .object spine is a
            -- field_expression, bottoming out at an identifier
            local n = obj
            while n and n:type() == 'field_expression' do n = n:field('object')[1] end
            if not (n and n:type() == 'identifier') then return nil end
            return (node_text(obj, src):gsub('%s+', ''))
        end,
        -- multi-level chain type: `root.Type.method()` — the segment right
        -- before the method (this field_expression's object's member). When
        -- PascalCase it names the method's TYPE namespace (`link.File.open` →
        -- File), persisted as c.chainty for the additive chain post-pass
        -- (resolve_chain_type). A lowercase penult (`l.air_instructions.items`)
        -- is an instance field → left nil (needs field-type inference).
        chain_type = function (calln, src)
            if calln:type() ~= 'call_expression' then return nil end
            local fe = calln:field('function')[1]
            if not fe or fe:type() ~= 'field_expression' then return nil end
            local obj = fe:field('object')[1]
            if not obj or obj:type() ~= 'field_expression' then return nil end
            local pmem = obj:field('member')[1]
            if pmem and pmem:type() == 'identifier' then
                local ty = node_text(pmem, src)
                if ty:match('^%u') then return ty end
            end
        end,
        -- instance chain `root.field.method()` (LOWERCASE penult = a struct
        -- field, not a type). Returns (root TYPE, field name): the root's type
        -- from the enclosing fn's params (`fn f(a: *Analysis)` → a → Analysis),
        -- the field name verbatim (`air`). Persisted as c.chainroot / c.chainfield
        -- so resolve_field_chain can look the field's type up in the global field
        -- map and resolve the method on it. Root type unknown (a local, not a
        -- param) → nil (needs local type inference, a separate arc).
        chain_root = function (calln, src)
            if calln:type() ~= 'call_expression' then return nil end
            local fe = calln:field('function')[1]
            if not fe or fe:type() ~= 'field_expression' then return nil end
            local obj = fe:field('object')[1]
            if not obj then return nil end
            if obj:type() == 'field_expression' then -- `root.field.method()`
                local penult = obj:field('member')[1]
                local robj = obj:field('object')[1]
                if not (penult and penult:type() == 'identifier'
                    and robj and robj:type() == 'identifier') then return nil end
                local field = node_text(penult, src)
                if field:match('^%u') then return nil end -- PascalCase → chain_type's job
                local rt = zig_ident_type(calln, node_text(robj, src), src)
                if rt then return rt, field end
                return nil
            end
            -- LOCAL FIELD-ACCESS typing: `const x = P.field; x.method()` — x is a
            -- local (NOT a param — params are qualify_call/R5's job), bound to a
            -- param's field. Treat as the field chain `P.field.method` so
            -- resolve_field_chain resolves it (the dominant `const sema=…; sema.x()`
            -- idiom). obj is the bare receiver identifier here.
            if obj:type() == 'identifier' then
                local x = node_text(obj, src)
                if zig_ident_type(calln, x, src) then return nil end -- x is a param → R5
                local pt, field = zig_local_field(calln, x, src)
                if pt and field then return pt, field end
            end
        end,
        -- struct field types: `const T = struct { air: Air, count: u32, p: *Bar }`
        -- → {typename=T, field, ftype} per field with a keyable (PascalCase, base-
        -- peeled) type. Feeds data.fieldtypes; a generic/builtin field (u32,
        -- std.MultiArrayList(x)) yields no base → skipped (not keyable).
        scan_fields = function (tsroot, src)
            local out = {}
            local function walk(n)
                if n:type() == 'struct_declaration' then
                    local vd, tn = n:parent(), nil
                    if vd and vd:type() == 'variable_declaration' then
                        for _, c in tsutil.inext, vd, -1 do
                            if c:type() == 'identifier' then
                                tn = node_text(c, src) break
                            end
                        end
                    end
                    if tn then
                        for _, c in tsutil.inext, n, -1 do
                            if c:type() == 'container_field' then
                                local fname, tynode
                                for _, cc in tsutil.inamed, c, -1 do
                                    if not fname and cc:type() == 'identifier' then
                                        fname = node_text(cc, src)
                                    elseif fname and not tynode then tynode = cc end
                                end
                                local b = tynode and zig_base_type(tynode, src)
                                if fname and b then
                                    out[#out + 1] = { typename = tn,
                                        field = fname, ftype = b }
                                end
                            end
                        end
                    end
                end
                for _, c in tsutil.inext, n, -1 do walk(c) end
            end
            walk(tsroot)
            return out
        end,
        -- declared RETURN TYPE of a fn def (the per-def summary n.ret feeds
        -- local-type inference / return-typing, [[cartograph-local-type-inference]]).
        -- Zig writes the return type in the signature: `fn f(...) RET { }` — the
        -- named child after `parameters`, before the block. SYNTAX-read, not
        -- inference: Self/@This() → the receiver's own type (zig_method_owner /
        -- zig_value_owner); peel error-union/optional/pointer wrappers to a
        -- keyable PascalCase payload; anything else (builtin, anon struct,
        -- generic) → nil (honest — no keyable summary).
        def_ret = function (defn, src)
            local params_seen, rt
            for _, c in tsutil.inext, defn, -1 do
                local t = c:type()
                if t == 'parameters' then params_seen = true
                elseif params_seen and c:named() and t ~= 'block' then
                    rt = c; break
                end
            end
            if not rt then return nil end
            local function resolve_rt(node, depth)
                if not node or depth > 4 then return nil end
                local txt = node_text(node, src)
                if txt == 'Self' or txt == '@This()' then
                    return zig_method_owner(defn, src) or zig_value_owner(defn, src)
                end
                local t = node:type()
                if t == 'error_union_expression' or t == 'error_union'
                    or t == 'optional_type' or t == 'pointer_type'
                    or t == 'slice_type' or t == 'array_type' then
                    for _, c in tsutil.inamed, node, -1 do
                        local r = resolve_rt(c, depth + 1)
                        if r then return r end
                    end
                    return nil
                end
                return zig_base_type(node, src)
            end
            return resolve_rt(rt, 0)
        end,
        -- method-key separator for return-typed qualification (Ret<sep>method).
        -- Zig keys `Type.method`; the generic resolve_returns defaults to '::'
        -- (java), so this makes it build `Ret.method` for zig.
        methodsep = '.',
        -- Z1b: an unresolved `x.m()` whose receiver x is a set-once local const
        -- bound to a CALL is typed by that call's declared return. Returns the
        -- determining call's @name position as c.rt → the generic resolve_returns
        -- reads its target's n.ret and keys Ret.m. x a param → nil (R5's job);
        -- not a const-call binding → nil (honest frontier).
        local_ret = function (calln, src)
            if calln:type() ~= 'call_expression' then return nil end
            local fe = calln:field('function')[1]
            if not fe or fe:type() ~= 'field_expression' then return nil end
            local obj = fe:field('object')[1]
            if not (obj and obj:type() == 'identifier') then return nil end
            local x = node_text(obj, src)
            if zig_ident_type(calln, x, src) then return nil end -- param → R5
            return zig_local_retpos(calln, x, src)
        end,
}
