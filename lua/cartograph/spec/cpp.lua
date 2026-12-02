-- The CPP language spec (L0 grammar binding + L1 name model)
-- extracted from the engine ([[cartograph-spec-layering]] P1). Pure motion.

-- @langs cpp — a spec IS one grammar's mapping, so every node type here is
-- cpp's by construction.

local tsutil = require 'cartograph.spec.tsutil'
local node_text = tsutil.node_text

--- ★★ THE REAL SIGNATURE OF A MACRO-TYPED CONSTRAINED CONSTRUCTOR SITS IN AN ERROR NODE
--- (CART-1090, the tree-sitter-cpp that came with nvim 0.12 / nvim-treesitter `main`).
---
---     V8_INLINE Handle(Handle<S> handle)
---       requires(is_subtype_v<S, T>)
---         : HandleBase(handle) {}
---
---     function_definition
---       type: type_identifier "V8_INLINE"          <- the macro takes the type slot
---       ERROR                                      <- BEFORE the declarator field
---         function_declarator                      <- the REAL signature
---           declarator: identifier "Handle"
---           parameters: parameter_list "(Handle<S> handle)"
---           requires_clause "requires(…)"          <- now placed correctly, INSIDE it
---         ":"
---       declarator: function_declarator            <- what `declarator: (_) @name` sees
---         declarator: identifier "HandleBase"      <- the member-init's BASE, not a name
---         parameters: parameter_list "(handle)"    <- its ARGUMENTS
---       body: compound_statement
---
--- The older grammar (CART-0435) nested the real signature one level INSIDE the def's
--- declarator instead; name_text's function_declarator descent still covers that shape.
--- Here the capture never reaches the signature at all, so the constructor was minted as
--- `Handle::HandleBase` / `Tagged::Base` — a method that does not exist.
---
--- ★ THE GATE IS FOUR STRUCTURAL CONDITIONS, NO TEXT: a direct ERROR child that sits
--- BEFORE the `declarator` field, holding a direct `function_declarator`, which carries a
--- `requires_clause`. An ordinary member-init ctor (`V8_INLINE Widget(int a) : n(a) {}`)
--- puts its ERROR AFTER the declarator and holds no declarator there; a well-formed
--- constrained function (`void f(S s) requires C<S> {}`) has no ERROR at all. The
--- `requires_clause` condition keeps this to the one measured construct.
local function constrained_sig(def)
    if def:type() ~= 'function_definition' then return nil end
    for c, field in def:iter_children() do
        if field == 'declarator' then return nil end
        if c:type() == 'ERROR' then
            for _, d in tsutil.inext, c, -1 do
                if d:type() == 'function_declarator' then
                    for _, r in tsutil.inext, d, -1 do
                        if r:type() == 'requires_clause' then return d end
                    end
                end
            end
        end
    end
    return nil
end

--- ★ THE RECEIVER'S CLASS (CART-2111): `x->m()` / `x.m()` with x a param or local whose declaration names a class
--- (the scope model's binder `ty`, tsutil.c_decl_type), `this->m()` and a bare `m()` inside a member function (its
--- enclosing class). -> class, how ('binder' | 'self') | nil. A SIDE FACT, not a key: the `recv` resolve pass reads it
--- for calls still unresolved, so nothing resolved today is traded, and no qualify_call switches on the class gate
--- for the qualified calls the source writes. SOUND ONLY WHEN THE OPERATOR FITS THE DECLARATOR: `->` on a pointer,
--- `.` on a value or reference — `->` on a class value is its operator-> (a smart pointer, an iterator). A type named
--- by an enclosing template's parameter keys nothing.
local function cpp_enclosing_class(n, src)
    while n do
        local t = n:type()
        if t == 'function_definition' then
            local d = n:field('declarator')[1]
            while d and d:type() ~= 'function_declarator' do d = d:field('declarator')[1] end
            local nm = d and d:field('declarator')[1]
            if nm and nm:type() == 'qualified_identifier' then
                -- (`ns::Cls::m` nests: the class is the INNERMOST scope)
                while nm:field('name')[1] and nm:field('name')[1]:type() == 'qualified_identifier' do nm = nm:field('name')[1] end
                local sc = nm:field('scope')[1]
                if not (sc and (sc:type() == 'namespace_identifier' or sc:type() == 'type_identifier')) then return nil end
                return node_text(sc, src)
            end
            local p = n:parent()
            while p and p:type() ~= 'class_specifier' and p:type() ~= 'struct_specifier'
                and p:type() ~= 'union_specifier' do
                if p:type() == 'function_definition' or p:type() == 'translation_unit' then return nil end
                p = p:parent()
            end
            local cn = p and p:field('name')[1]
            return cn and cn:type() == 'type_identifier' and node_text(cn, src) or nil
        end
        n = n:parent()
    end
end
-- is `n` inside a MEMBER function (a qualified `C::m` definition, or one written in a class body)? A member whose class
-- cannot be named must not be read as a free function: its unbound names may be fields
local function cpp_in_member(n)
    while n do
        local t = n:type()
        if t == 'function_definition' then
            local d = n:field('declarator')[1]
            while d and d:type() ~= 'function_declarator' do d = d:field('declarator')[1] end
            local nm = d and d:field('declarator')[1]
            if nm and nm:type() == 'qualified_identifier' then return true end
            local p = n:parent()
            while p do
                local pt = p:type()
                if pt == 'class_specifier' or pt == 'struct_specifier' or pt == 'union_specifier' then return true end
                if p:type() == 'translation_unit' then return false end
                p = p:parent()
            end
            return false
        end
        n = n:parent()
    end
    return false
end
local function cpp_template_param(n, name, src)
    while n do
        if n:type() == 'template_declaration' then
            local pl = n:field('parameters')[1]
            for _, p in tsutil.inamed, pl or n, -1 do
                if pl and (p:type() == 'type_parameter_declaration' or p:type() == 'variadic_type_parameter_declaration') then
                    for _, c in tsutil.inamed, p, -1 do
                        if c:type() == 'type_identifier' and node_text(c, src) == name then return true end
                    end
                end
            end
        end
        n = n:parent()
    end
    return false
end
--- ★ A CLASS'S FIELDS AND THEIR DECLARED CLASS (CART-2112): data.fieldtypes rows { typename, field, ftype, ptr } for
--- every field a class / struct body declares with a named class type (tsutil.c_decl_type: no primitive, auto, std::,
--- template instance, or an enclosing template's parameter). The `recv` pass reads them for `m_env->step()` inside
--- a member function — the field lives in the class declaration, usually a header another worker parsed
local function cpp_scan_fields(tsroot, src)
    local out = {}
    local stack = { tsroot }
    while #stack > 0 do
        local n = table.remove(stack)
        local t = n:type()
        if t == 'class_specifier' or t == 'struct_specifier' or t == 'union_specifier' then
            local nm, body = n:field('name')[1], n:field('body')[1]
            if nm and nm:type() == 'type_identifier' and body then
                local cls = node_text(nm, src)
                for _, fd in tsutil.inamed, body, -1 do
                    if fd:type() == 'field_declaration' then
                        local tyn = fd:field('type')[1]
                        for _, d in ipairs(fd:field('declarator')) do
                            local id = d
                            while id and id:type() ~= 'field_identifier' do id = id:field('declarator')[1] end
                            local ty, ptr = tsutil.c_decl_type(tyn, d, src)
                            if id and ty and not cpp_template_param(n, ty, src) then
                                out[#out + 1] = { typename = cls, field = node_text(id, src), ftype = ty, ptr = ptr }
                            end
                        end
                    end
                end
            end
        end
        for _, c in tsutil.inamed, n, -1 do stack[#stack + 1] = c end
    end
    return out
end

--- ★ TYPE ALIASES (CART-2114): `typedef Foo Bar;` / `using Bar = ns::Foo;` -> rows { alias, target, ptr } (target =
--- the class the alias names, tsutil.c_decl_type; ptr = a pointer alias's depth). A receiver declared through an
--- alias is its target's — without this a typed receiver `Bar *b` would read as unrelated to Foo's methods
local function cpp_scan_aliases(tsroot, src)
    local out = {}
    local stack = { tsroot }
    while #stack > 0 do
        local n = table.remove(stack)
        local t = n:type()
        if t == 'type_definition' then
            local tyn = n:field('type')[1]
            for _, d in ipairs(n:field('declarator')) do
                local id = d
                while id and id:type() ~= 'type_identifier' do id = id:field('declarator')[1] end
                local ty, ptr = tsutil.c_decl_type(tyn, d, src)
                local a = id and node_text(id, src)
                if a and ty and a ~= ty then out[#out + 1] = { alias = a, target = ty, ptr = ptr } end
            end
        elseif t == 'alias_declaration' then
            local nm, td = n:field('name')[1], n:field('type')[1]
            local tyn = td and td:field('type')[1]
            local ty, ptr = tsutil.c_decl_type(tyn, td and td:field('declarator')[1], src)
            local a = nm and node_text(nm, src)
            if a and ty and a ~= ty then out[#out + 1] = { alias = a, target = ty, ptr = ptr } end
        end
        for _, c in tsutil.inamed, n, -1 do stack[#stack + 1] = c end
    end
    return out
end

local function cpp_recv_class(calln, src, model)
    if calln:type() ~= 'call_expression' or not model then return nil end
    local f = calln:field('function')[1]
    if not f then return nil end
    if f:type() == 'identifier' then
        local _, k = model.resolve(node_text(f, src), calln)
        if k > 0 then return nil end -- (a local / param of that name: a function pointer, not a member)
        local cls = cpp_enclosing_class(calln, src)
        return cls, cls and 'self' or nil
    end
    if f:type() ~= 'field_expression' then return nil end
    local arg, op = f:field('argument')[1], f:field('operator')[1]
    if not (arg and op) then return nil end
    local opt = node_text(op, src)
    if arg:type() == 'this' then
        if opt ~= '->' then return nil end
        local cls = cpp_enclosing_class(calln, src)
        return cls, cls and 'self' or nil
    end
    -- (3rd value, CART-2112: a FIELD receiver — `m_env->step()` with m_env bound by no param or local, or
    -- `this->m_env->step()` — as owner class \31 field \31 operator; the recv pass looks the field's type up)
    -- (outside any member function the owner is '' — the name can only be a GLOBAL, CART-2119)
    local function field_fact(fname)
        local own = cpp_enclosing_class(calln, src)
        if not own then
            if cpp_in_member(calln) then return nil end
            own = ''
        end
        return own .. '\31' .. fname .. '\31' .. opt
    end
    if arg:type() == 'field_expression' then
        local ta, top, tf = arg:field('argument')[1], arg:field('operator')[1], arg:field('field')[1]
        if ta and ta:type() == 'this' and top and node_text(top, src) == '->' and tf and tf:type() == 'field_identifier' then
            return nil, nil, field_fact(node_text(tf, src))
        end
        return nil
    end
    if arg:type() ~= 'identifier' then return nil end
    local chain, k = model.resolve(node_text(arg, src), calln)
    if k == 0 then return nil, nil, field_fact(node_text(arg, src)) end
    local b = chain[1]
    if not (b and b.ty) then return nil end
    if (opt == '->') ~= (b.ptr == 1) or (opt == '.' and b.ptr ~= 0) then return nil end
    if cpp_template_param(calln, b.ty, src) then return nil end
    return b.ty, 'binder'
end

local function cpp_macro_repair(root, src)
    -- ★ A PLAIN-TEXT SUPERSET FILTER FIRST, because the tree walk is paid by every
    -- C++ file and collected by almost none. The wreck ALWAYS reads
    -- `class <ident> <ident>` in the bytes (the macro then the real name), so a
    -- file without that text cannot hold one. MEASURED: it rejects 93% of colobot's
    -- 467 C++ files and 94% of 7kaa's 514 before any tree is walked, and what
    -- survives costs 2.9% / 4.0% of a cold extract. A superset — it can only save
    -- work, never skip a hit.
    -- (and `<ident> class <ident>`: the macro BEFORE the keyword, CART-1891)
    if not (src:find('%f[%w_]class%s+[%a_][%w_]*%s+[%a_]')
            or src:find('%f[%w_]struct%s+[%a_][%w_]*%s+[%a_]')
            or src:find('%f[%w_]union%s+[%a_][%w_]*%s+[%a_]')
            or src:find('[%w_]%s+class%s+[%a_]') or src:find('[%w_]%s+struct%s+[%a_]')
            or src:find('[%w_]%s+union%s+[%a_]')
            or src:find('[%w_]%s+template%s*<') -- (`V8_OBJECT template <…>`, CART-2362)
            or src:find('%f[%w_]class%s+[%a_][%w_]*%s*\n%s*#') or src:find('%f[%w_]struct%s+[%a_][%w_]*%s*\n%s*#')) then
            -- (a class head split by a conditional group, CART-2365)
        return nil
    end
    local hits
    local function fn_declarator(d)
        while d do
            local t = d:type()
            if t == 'function_declarator' then return true end
            if t ~= 'pointer_declarator' and t ~= 'reference_declarator' then
                return false
            end
            d = d:field('declarator')[1]
        end
        return false
    end
    -- ★ A MACRO BEFORE THE KEYWORD (CART-1891): v8's `V8_OBJECT class String : public Name { … }` (98 files) and
    -- `V8_OBJECT_INNER_CLASS class FlatContent { … }` read as a function_definition whose TYPE is the macro and whose
    -- DECLARATOR is an identifier spelled `class` — a keyword, which no C++ identifier can be, so the shape exists only
    -- as this misread and the gate fabricates nothing. The class body had become the function's compound_statement:
    -- `friend class X;` and the fields read as statements (v8: 215 friend + 41 other binder:declaration rows left
    -- after CART-0404). The macro is blanked like the in-between one; the genuine elaborated return
    -- (`class JitPage* JitPage()`) has a class_specifier TYPE and is untouched
    -- ★★ AND THE KEYWORD NEED NOT BE THE DECLARATOR (CART-2357). Error recovery picks the wreck's shape by TOKEN
    -- LENGTH and by the base's spelling: `M class Foo : public Basee` gives the declarator `class` above, but a base
    -- of 6+ bytes (`HeapObject`, v8's usual one) puts `class` inside an ERROR and makes the BASE the declarator; a
    -- qualified base (`ns::HeapObject`) reads `class` as a namespace_identifier, a template base (`Base<T>`) as a
    -- template_function's name; two macros (`A B class Foo`) put B first; and a multi-base `struct` reads as a
    -- DECLARATION; inside a class body (`V8_OBJECT_INNER_CLASS class FlatContent`) the keyword is a field_identifier
    -- of a field_declaration or function_definition. One tell covers them all: after the macro TYPE, the leaves run identifier, identifier, … and then
    -- a class keyword spelled as an IDENTIFIER-LIKE node — which no C++ token can be, so nothing is fabricated. The
    -- first macro is blanked; a second is the next round's (the caller iterates to a fixpoint). Found by the C++
    -- grid's first mint (gridgate cpp, head `preb`: 441 of 441 cells).
    local CLASS_KW = { class = true, struct = true, union = true }
    local IDLIKE = { identifier = true, namespace_identifier = true, type_identifier = true, field_identifier = true }
    -- ★ THE TYPE MUST BE A MACRO, AND A MACRO IS NEVER A KEYWORD. Inside a body still wrecked this round,
    -- `friend class X;` reads as a declaration whose TYPE is `friend` — and blanking it made v8's string.h lose 40
    -- friend declarations (measured, CART-2357). A specifier keyword read as a type is the same misread, never a macro.
    -- (the grammar's own keyword set, tsutil.keywords — derived, not listed: CART-2360)
    local NOT_MACRO = tsutil.keywords('cpp')
    local function kw_after_type(n, ty)
        local _, _, tb = ty:end_()
        local verdict
        local function walk(x)
            local _, _, eb = x:end_()
            if eb <= tb then return end
            if x:child_count() == 0 then
                if not IDLIKE[x:type()] then verdict = false return end -- (punctuation, a body's `{`: the run ended)
                if CLASS_KW[tsutil.node_text(x, src)] then verdict = true end
                return
            end
            for _, c in tsutil.inext, x, -1 do
                walk(c)
                if verdict ~= nil then return end
            end
        end
        walk(n)
        return verdict == true
    end
    local function scan (n)
        local nt = n:type()
        if nt == 'function_definition' or nt == 'declaration' or nt == 'field_declaration' then
            local ty = n:field('type')[1]
            if ty and ty:type() == 'type_identifier' and not NOT_MACRO[tsutil.node_text(ty, src)]
                and kw_after_type(n, ty) then
                local _, _, sb = ty:start()
                local _, _, eb = ty:end_()
                hits = hits or {}
                hits[#hits + 1] = { sb, eb }
            end
        end
        -- ★ TWO MORE CLASS-HEAD WRECKS, BOTH INSIDE AN ERROR (CART-2362). The parse is already wrong there, and each
        -- has a sibling sequence no valid C++ has:
        --   * a macro before `template` (v8 ordered-hash-table.h `V8_OBJECT template <class Derived>` / `class
        --     SmallOrderedHashTableImpl : public SmallOrderedHashTable {`): a type_identifier whose NEXT token is the
        --     keyword `template` — the dependent `::template` / `.template` follow punctuation, never a type name;
        --   * a macro before a SPECIALIZATION's name (tagged.h `class V8_GSL_POINTER Tagged<Weak<HeapObject>> : …`): a
        --     BODYLESS class/struct/union specifier whose next sibling is a template name — an elaborated type is
        --     never followed by one. The specifier's `name` is the macro.
        -- Blanked like the others; the class then parses with its body, its members and its base clause.
        if nt == 'ERROR' then
            local prev
            for _, c in tsutil.inext, n, -1 do
                if prev then
                    local pt = prev:type()
                    if pt == 'type_identifier' and c:type() == 'template' and not c:named()
                        and not NOT_MACRO[tsutil.node_text(prev, src)] then
                        local _, _, sb = prev:start()
                        local _, _, eb = prev:end_()
                        hits = hits or {}
                        hits[#hits + 1] = { sb, eb }
                    elseif (pt == 'class_specifier' or pt == 'struct_specifier' or pt == 'union_specifier')
                        and #prev:field('body') == 0
                        and (c:type() == 'template_function' or c:type() == 'template_type') then
                        local nm = prev:field('name')[1]
                        if nm and nm:type() == 'type_identifier' and not NOT_MACRO[tsutil.node_text(nm, src)] then
                            local _, _, sb = nm:start()
                            local _, _, eb = nm:end_()
                            hits = hits or {}
                            hits[#hits + 1] = { sb, eb }
                        end
                    end
                end
                prev = c
            end
        end
        -- ★ A CLASS HEAD SPLIT BY A CONDITIONAL GROUP (CART-2365). v8 trusted-pointer.h:
        --     class TrustedPointerMember
        --     #ifndef V8_ENABLE_SANDBOX
        --         : public TaggedMember<T>
        --     #endif
        --     {
        -- reads as a function_definition whose TYPE is the bodyless class specifier, the directives in ERRORs and the
        -- class body its compound_statement — every member a statement (its `friend class IndirectPointerSlot;` 12
        -- binder:declaration rows). A directive between a class NAME and its body is never anything else. Taken the way
        -- preproc_brace_repair takes a split brace: the FIRST arm stays (here the base clause), the directive lines and
        -- any later arm (#elif / #else) are blanked, length-preserving, newlines kept.
        if nt == 'function_definition' then
            local ty, body = n:field('type')[1], n:field('body')[1]
            local tt = ty and ty:type()
            if (tt == 'class_specifier' or tt == 'struct_specifier' or tt == 'union_specifier')
                and ty:field('name')[1] and #ty:field('body') == 0 and body then
                local _, _, hs = ty:end_()
                local _, _, he = body:start()
                local head = src:sub(hs + 1, he)
                if head:find('\n%s*#%s*if') then
                    local pos, arm, depth = hs, 1, 0
                    for line in head:gmatch('[^\n]*\n?') do
                        if line == '' then break end
                        local d = line:match('^%s*#%s*(%a+)')
                        local blank = false
                        if d == 'if' or d == 'ifdef' or d == 'ifndef' then
                            depth = depth + 1; blank = true
                        elseif depth > 0 and (d == 'elif' or d == 'else') then
                            arm = arm + 1; blank = true
                        elseif depth > 0 and d == 'endif' then
                            depth = depth - 1; arm = 1; blank = true
                        elseif depth > 0 and arm > 1 then
                            blank = true
                        end
                        if blank then
                            local len = #line:gsub('\n$', '')
                            if len > 0 then
                                hits = hits or {}
                                hits[#hits + 1] = { pos, pos + len }
                            end
                        end
                        pos = pos + #line
                    end
                end
            end
        end
        if n:type() == 'function_definition' then
            local ty = n:field('type')[1]
            local tt = ty and ty:type()
            if (tt == 'class_specifier' or tt == 'struct_specifier'
                    or tt == 'union_specifier')
                and ty:field('name')[1] and #ty:field('body') == 0 then
                local decl = n:field('declarator')[1]
                local genuine = fn_declarator(decl)
                if genuine and decl then
                    -- …unless an ERROR sits between the specifier and the
                    -- declarator: then the "function declarator" is a mangled
                    -- base clause, not a signature.
                    local _, _, db = decl:start()
                    for _, c in tsutil.inext, n, -1 do
                        if c:type() == 'ERROR' then
                            local _, _, eb = c:start()
                            if eb < db then genuine = false break end
                        end
                    end
                end
                if not genuine then
                    local nm = ty:field('name')[1]
                    local _, _, sb = nm:start()
                    local _, _, eb = nm:end_()
                    -- ★★ AND IS THE SPECIFIER'S `name` REALLY THE MACRO? A wreck can
                    -- ALSO come from a macro in the BASE CLAUSE
                    -- (`struct TSCallDescriptor : public NON_EXPORTED_BASE(ZoneObject)`,
                    -- 5 sites measured), where the specifier's name is the REAL CLASS
                    -- NAME and blanking it DESTROYS it — measured: it cost
                    -- operations.h its EffectHandler struct and both its methods. The
                    -- tell is what follows the name: another identifier means the name
                    -- was a macro and the real one is next; `:`/`{`/`(`/`<` means the
                    -- name is the class and the damage is downstream, which this
                    -- repair does not claim to fix. `final` is a class-virt-specifier,
                    -- not a name — the one keyword this has to know.
                    local body = n:field('body')[1]
                    local bb = eb
                    if body then local _, _, b = body:start(); bb = b end
                    local after = src:sub(eb + 1, bb):gsub('^%s+', '')
                    if after:match('^[A-Za-z_]') and not after:match('^final%f[%W]')
                    then
                        hits = hits or {}
                        hits[#hits + 1] = { sb, eb }
                    end
                end
            end
        end
        for _, c in tsutil.inext, n, -1 do
            if c:named() or c:type() == 'ERROR' then scan(c) end
        end
    end
    scan(root)
    if not hits then return nil end
    -- blank back-to-front so earlier offsets stay valid
    table.sort(hits, function (a, b) return a[1] > b[1] end)
    for _, h in ipairs(hits) do
        src = src:sub(1, h[1]) .. (' '):rep(h[2] - h[1]) .. src:sub(h[2] + 1)
    end
    return src
end

return {
    recv_class = cpp_recv_class, -- the receiver's declared / enclosing class, a side fact for the `recv` pass (CART-2111)
    scan_fields = cpp_scan_fields, -- a class's fields and their declared class: data.fieldtypes (CART-2112)
    scan_aliases = cpp_scan_aliases, -- typedef / using aliases of a class: data.typealiases (CART-2114)
    decl_type = tsutil.c_binder_type, -- a binder's declared type as written: var `ty`, function `ptypes` (CART-0696)
    decl_class = tsutil.c_binder_class, -- a module var's class + pointer depth: var `tcls` / `tptr` (CART-2119)
    -- ★ INHERITANCE (CART-2116): one data.extends row per BASE of a class / struct (C++ recorded none, so every typed
    -- pass stopped at the declared class). Multiple bases are several rows: build_super's single-parent map refuses
    -- such a class, the recv pass walks them level by level
    super_query = [=[
        (class_specifier name: [(type_identifier) (template_type)] @child
            (base_class_clause [(type_identifier) (qualified_identifier) (template_type)] @parent))
        (struct_specifier name: [(type_identifier) (template_type)] @child
            (base_class_clause [(type_identifier) (qualified_identifier) (template_type)] @parent))
    ]=],
    -- a base keys by its CLASS NAME: the last segment of `ns::Base`, the template of `Base<T>`; a std:: base, and a
    -- base named like the child, key nothing
    super_name = function (parentn, src, child)
        local t = parentn:type()
        local nm
        if t == 'type_identifier' then nm = node_text(parentn, src)
        elseif t == 'template_type' then
            local n = parentn:field('name')[1]; nm = n and node_text(n, src)
        else
            local txt = node_text(parentn, src)
            if txt:match('^%s*:?:?std::') then return nil end
            nm = txt:gsub('<.*$', ''):match('([%a_][%w_]*)%s*$')
        end
        if not nm or nm == child then return nil end
        return nm, node_text(parentn, src)
    end,
    var_extern = tsutil.c_var_extern, -- an `extern` declaration's var is the definition's own name (CART-2224)
    clink = tsutil.c_linkage, -- extern "C" evidence for the C/C++ join bridge (CART-1079)
    flocal = tsutil.c_file_local, -- `static` / source-file macro: invisible outside its file (CART-1081)
    torn_context = tsutil.c_torn_context, -- tear by damaged CONTEXT, not by position after an error (CART-1084)
    is_write = tsutil.cfamily_is_write,
    guards = tsutil.CFAMILY_GUARDS, -- (CART-1576)
    lexical_scopes = tsutil.CFAMILY_LEXICAL_SCOPES, fn_locals = tsutil.cfamily_fn_locals, -- (CART-1598)
    macro_text = { preproc_arg = true }, -- (a macro body's identifiers read their vars, CART-1578)
    -- ★ A FUNCTION TYPE'S PARAMETER LIST READS NOTHING (CART-2376): a local prototype `int g(int y);` and a function
    -- pointer `int (*f)(int x) = h;` name parameters of a TYPE — `y` / `x` are no variables of the enclosing function, and
    -- they read as uses of it (kitty test_xor64: `void (*func)(const uint8_t key[64], …) = xor_data64;` used key, data,
    -- data_sz). Both df builders and the mention walk's var link ask this table (CART-0403); the mentions themselves stay
    -- (a parameter's TYPE name is still a reference). A function DEFINITION's own parameters are its params, read
    -- elsewhere (params_field) — a body never holds its function's declarator.
    -- The NAME only (a parameter's `declarator` field), not the whole list: a C++ default argument `int n = kMax` and a
    -- parameter's array bound read real variables, and stay reads.
    nonread_fields = { parameter_declaration = 'declarator', optional_parameter_declaration = 'declarator',
        variadic_parameter_declaration = 'declarator' },
    -- the PREFILTER: every immediate parent type a write mention can have here.
    -- Without it the classifier is never invoked (v147 shipped that mistake).
    write_gate = { assignment_expression = true, update_expression = true,
        field_expression = true, subscript_expression = true,
        pointer_expression = true, qualified_identifier = true },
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
        subscript_expression = 'argument', -- a[i] — and cpp wraps the INDEX in a
        -- subscript_argument_list, so a literal key reads as dynamic here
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
        field_expression = 'field', -- o.NAME
        qualified_identifier = 'name', -- N::NAME
    },
    -- of those, the ones whose qualifier is a SCOPE (namespace / class), not a receiver: `Math::Rand` names that
    -- scope's def, so the mention walk's member-read veto spares it (CART-2145)
    scope_paths = { qualified_identifier = true },
    -- a scope path that is the DECLARATOR of a DEFINITION — `int SeekPath::seek(…) {`, `T* a::b::f(…) {` — names the def
    -- being defined, never a reference to another def of that name (v8: 1,679 def heads linked by bare name, CART-2150).
    -- A PROTOTYPE (a declaration) is not one: it names the def it declares, as a bare `int f(int);` does — and tree-sitter's
    -- recovery reads `EXPORT_MACRO Type\nName(…);` as a scope path `Type Name` with no `::` (v8 headers)
    -- an enclosing template's TYPE PARAMETERS: a scope path qualified by one (`Base::New`) names the class an
    -- instantiation supplies, never a free function of the tree's (CART-2174)
    template_params = { decl = 'template_declaration', field = 'parameters',
        kinds = { type_parameter_declaration = true, variadic_type_parameter_declaration = true,
            optional_type_parameter_declaration = true, template_template_parameter_declaration = true } },
    def_heads = {
        root = { function_definition = 'declarator' },
        -- (reference_declarator names no field: its declarator is its one named child)
        through = { function_declarator = 'declarator', pointer_declarator = 'declarator', reference_declarator = 0 },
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
    -- ★ C's `declaration` IS a local declaration and the expression IR did not know it
    -- (CART-0404). `int a = 5;` fell past expr's LOCALDECL unwrap, so the declared NAME was
    -- harvested as a READ while du correctly called it a def — 75190 rows on the cpp corpus,
    -- 14429 on cppmodern, the single largest IR/du disagreement class there was.
    -- ★ IN THE SPEC AND NOT A BASE TABLE, because `declaration` is a node type in NINE of the
    -- seventeen grammars (c cpp haskell java javascript lua odin tsx typescript — several as
    -- a SUPERTYPE, which is exactly the kind of distinction a name-keyed base set cannot
    -- make). Same lesson as `pattern` in six and `block` in eight.
    localdecl = { declaration = true },
    -- ★ A STORAGE CLASS AND A CV-QUALIFIER DECORATE A DECLARATION AND READ NOTHING
    -- (CART-0404). `static String str;` has no `init_declarator` and no declarator wrapper,
    -- so it reaches the IR's lossy fallback, which claims a row only when EVERY named child
    -- is accounted for — and `static` was not, so the row fell to the generic `?` walk that
    -- reads the DECLARED NAME. Same category as lua's `<const>`/`<close>` (CART-0234), which
    -- is why it belongs in this declared key and not in a base table: `storage_class_specifier`
    -- is a c/cpp node type and a name-keyed base set cannot say so.
    binding_modifiers = { storage_class_specifier = true, type_qualifier = true,
        preproc_params = true }, -- (a function-like macro's PARAMETERS declare its own names: they read no var, CART-1578)
    -- ★★ A MACRO BETWEEN `class` AND ITS NAME DISSOLVES THE WHOLE CLASS (CART-0439).
    -- `class V8_EXPORT_PRIVATE Foo : public Base { … };` does not parse as a class at
    -- all: the class_specifier TERMINATES AT THE MACRO (which becomes its `name`), the
    -- real name falls into an ERROR or a bare declarator, and the class BODY becomes a
    -- function_definition's compound_statement — so the class node, every method, the
    -- base clause and the access specifiers are all gone at once, and every member is
    -- harvested as a FREE FUNCTION. 903 declarations in v8 alone (611 V8_EXPORT_PRIVATE,
    -- 205 V8_NODISCARD, …), and it is the DOMINANT class-declaration idiom of any C++
    -- library with an export macro. src/objects/tagged.h: 59 functions, ZERO classes.
    --
    -- THE REPAIR IS THE ONE THE GRAMMAR CANNOT DO: blank the macro token with SPACES and
    -- re-parse. Length-preserving, so every byte offset, line and column is unchanged —
    -- the repaired tree is byte-for-byte addressable exactly as the raw one — and the
    -- resulting tree is the CONTROL tree, so `interface`, `qualify`, `is_method`,
    -- `block_skip` and flow all work unmodified. A query-level fix could only ever mint
    -- the class node back; it could not turn a labeled_statement into an access
    -- specifier or a compound_statement into a field_declaration_list.
    --
    -- ★ THE GATE IS STRUCTURAL, AND IT FIRES ONLY WHERE THE PARSE IS ALREADY WRONG —
    -- which is why this needs NO macro list and no SCREAMING_CAPS heuristic, and cannot
    -- fabricate. A function_definition whose `type:` is a BODYLESS class/struct/union
    -- specifier is either this wreck or a genuine elaborated-type return
    -- (`class JitPage* JitPage() { … }`, `struct Foo make() { … }`) — and the genuine one
    -- is exactly the case whose declarator unwraps to a function_declarator with no ERROR
    -- sitting BEFORE it. The ERROR-before-declarator test is load-bearing: v8's
    -- `class V8_EXPORT_PRIVATE AsmCallableType : public NON_EXPORTED_BASE(ZoneObject)`
    -- parses its BASE CLAUSE as the function_declarator, so declarator shape alone would
    -- have called 55 of 250 measured wrecks genuine.
    --
    -- Iterated to a fixpoint by the caller: `class V8_EXPORT_PRIVATE V8_NODISCARD Foo`
    -- needs two rounds, and `extern template class EXPORT_TEMPLATE_DECLARE(V8_EXPORT_PRIVATE)`
    -- never converges to a class — the `name` requirement stops it after one.
    -- (then a brace a preprocessor group opens and another closes, CART-2220: tsutil.preproc_brace_repair)
    -- (and an initializer split across #if branches, CART-2222: tsutil.preproc_init_repair)
    -- (each repair GUARDED: a round that grows the bytes under ERROR is taken span by span, CART-2357)
    src_repair = (function ()
        local G = {}
        for i, r in ipairs({ cpp_macro_repair, tsutil.preproc_brace_repair, tsutil.preproc_init_repair,
                function (r, s) return tsutil.decl_macro_repair(r, s, 'cpp') end, -- (a decoration macro in a declaration's head, CART-2225)
                tsutil.trailing_decor_repair }) do -- (a decoration macro after it, CART-2226)
            G[i] = tsutil.guard_repair(r, 'cpp')
        end
        return function (root, src)
            return G[1](root, src) or G[2](root, src) or G[3](root, src) or G[4](root, src) or G[5](root, src)
        end
    end)(),
        exts = { 'cpp', 'hpp', 'cc', 'hh', 'cxx', 'hxx' },
        functions = [=[
            (function_definition
                declarator: (function_declarator declarator: (_) @name)) @def
            (function_definition
                declarator: (pointer_declarator
                    declarator: (function_declarator declarator: (_) @name))) @def
            (function_definition
                declarator: (reference_declarator
                    (function_declarator declarator: (_) @name))) @def
            (declaration declarator: (init_declarator
                declarator: (identifier) @name value: (lambda_expression) @def))
            (argument_list (lambda_expression) @adef)
        ]=],
        calls = [=[
            (call_expression function: (identifier) @name) @call
            (call_expression function: (field_expression) @name) @call
            (call_expression function: (qualified_identifier) @name) @call
        ]=],
        vars = [=[
            (declaration declarator: (init_declarator
                declarator: (identifier) @vname value: (_) @value)) @vdef
            (declaration declarator: (init_declarator
                declarator: (array_declarator declarator: (identifier) @vname)
                value: (_) @value)) @vdef
            (declaration declarator: (identifier) @vname) @vdef
            (declaration declarator: (pointer_declarator declarator: (identifier) @vname)) @vdef
            (declaration declarator: (init_declarator
                declarator: (pointer_declarator declarator: (identifier) @vname) value: (_) @value)) @vdef
        ]=],
        -- the header interface, as in C, plus C++ class/struct definitions
        -- (a SPECIALIZATION names itself with a template_type — `template <> class Tagged<int>`, `struct Box<T*>` —
        -- and is a class of its own, named as written, which is how its methods already qualify:
        -- `Tagged<int>::IsSmi`. The primary template keeps its bare name, CART-0442)
        interface = [=[
            (declaration declarator:
                (function_declarator declarator: (_) @proto)) @def
            (declaration declarator: (pointer_declarator declarator:
                (function_declarator declarator: (_) @proto))) @def
            (preproc_function_def name: (identifier) @macrofn) @def
            (preproc_def name: (identifier) @macro) @def
            (struct_specifier name: [(type_identifier) (template_type)] @struct
                body: (field_declaration_list)) @def
            (union_specifier name: [(type_identifier) (template_type)] @struct
                body: (field_declaration_list)) @def
            (class_specifier name: [(type_identifier) (template_type)] @struct
                body: (field_declaration_list)) @def
            (enum_specifier name: (type_identifier) @enum
                body: (enumerator_list)) @def
            (type_definition declarator: (type_identifier) @typedef) @def
        ]=],
        params_field = 'parameters',
        -- ★★ A `function_definition` HAS NO `parameters` FIELD, so `params_field` alone found
        -- NOTHING and EVERY c/cpp function carried an EMPTY param list — silently, for as long as
        -- the spec has existed (CART-0438). The list hangs one level down, on the
        -- `function_declarator`, and through a pointer/reference wrapper for `int *f(int a)`.
        -- ★ THE INNERMOST declarator, not the first: a C++20 constrained constructor nests a
        -- SECOND `function_declarator` whose `parameters` is the misparsed member-init args
        -- (CART-0435), so the outermost one answers the wrong list. Same descent the name walk
        -- makes, for the same reason.
        -- ★ AND FIRST THE ERROR-HELD SIGNATURE (CART-1090): under the newer grammar the def's
        -- own declarator is the member-init `HandleBase(handle)`, so the descent above would
        -- answer its ARGUMENTS. `constrained_sig` is the same node `name_node` names the def
        -- from, so the name and the parameter list come from ONE declarator.
        params_of = function (def)
            local sig = constrained_sig(def)
            if sig then return sig:field('parameters')[1] end
            local d, last = def:field('declarator')[1], nil
            while d do
                if d:type() == 'function_declarator' then last = d end
                d = d:field('declarator')[1]
            end
            return last and last:field('parameters')[1] or nil
        end,
        -- ★ THE NAME NODE, when the capture landed on the wrong declarator (CART-1090): a
        -- macro-typed constrained constructor with a member-init list keeps its real
        -- signature in an ERROR child and exposes the member-init as `declarator:`. See
        -- `constrained_sig` above for the tree. nil = keep the query's capture.
        name_node = function (def)
            local sig = constrained_sig(def)
            return sig and sig:field('declarator')[1] or nil
        end,
        body_field = 'body',
        -- a lambda is a function SCOPE, not a def: it never reaches the
        -- `functions` query (no name), but "which function encloses this?"
        -- must answer the lambda, not the member it sits inside.
        fn_types = { function_definition = true, lambda_expression = true },
        litdata_types = { initializer_list = true },
        -- x.f() and x->f() are member dispatch: never a free function
        dot_calls_are_methods = true,
        -- ctor member-initializers (count(count)) parse as calls; skip
        call_skip_within = { field_initializer_list = true,
            field_initializer = true },
        -- inline class/struct methods carry their class (Unit::GetTarget);
        -- out-of-class definitions already capture the qualified text
        -- ★ A LAMBDA IS NO MEMBER (CART-2358): `auto f = [&]{…};` in a method is a LOCAL binding, so it keeps its bare
        -- name, kind function — as js's `const f = () => …` does. Class-qualified (`C::f`, java's convention) it posed as
        -- a method: `w.f()` from an unrelated class resolved to it, and its own `f()` call was refused, the binder
        -- declaring `f` and the node named `C::f`. (Calls FROM its body to the class's members still resolve: the
        -- enclosing class is read off the syntax, not off the node's name.)
        qualify = function (name, defn, src)
            if name:find('::', 1, true) then return name end
            if defn:type() == 'lambda_expression' then return name end
            local p = defn:parent()
            while p do
                local t = p:type()
                -- (a union is a class too: its member functions are U::f, CART-2359)
                if t == 'class_specifier' or t == 'struct_specifier' or t == 'union_specifier' then
                    local cn = p:field('name')[1]
                    -- (the class's CANONICAL spelling, the one its own node carries: comments cut, whitespace squeezed —
                    -- `ArgArray<N, true/*IsPacked*/>` and `ArgArray<N,true>` are one class, CART-2223)
                    return cn and (tsutil.name_bare(cn, src)
                        .. '::' .. name) or name
                end
                p = p:parent()
            end
            return name
        end,
        -- a def's enclosing NAMESPACE path, outermost first ('' at global scope; an anonymous namespace adds nothing, its
        -- members are named through the enclosing one): what `Math::Rand()` may name (CART-2148)
        def_namespace = function (defn, src)
            local parts, p = {}, defn:parent()
            while p do
                if p:type() == 'namespace_definition' then
                    local nn = p:field('name')[1]
                    if nn then table.insert(parts, 1, node_text(nn, src)) end
                end
                p = p:parent()
            end
            return table.concat(parts, '::')
        end,
        -- the NAMESPACE ALIASES a file declares (`namespace i = v8::internal;`), at file scope, in namespace bodies and
        -- conditional blocks: alias -> its target path. Rides on the module node (nsal) — v8 declares `i` once, in
        -- common/globals.h, and every file that includes it qualifies by it (CART-2174)
        ns_aliases = function (root, src)
            local out
            local function scan(n, depth)
                for _, c in tsutil.inamed, n, -1 do
                    local t = c:type()
                    if t == 'namespace_alias_definition' then
                        local nm, v = c:field('name')[1], c:named_child(1)
                        if nm and v then
                            out = out or {}
                            out[node_text(nm, src)] = (node_text(v, src):gsub('%s', ''))
                        end
                    elseif depth < 16 and (t == 'namespace_definition' or t == 'declaration_list'
                        or t:match('^preproc_')) then
                        scan(t == 'namespace_definition' and (c:field('body')[1] or c) or c, depth + 1)
                    end
                end
            end
            scan(root, 0)
            return out
        end,
        -- Engine::go, inline class methods, destructors: all dispatch-ish
        -- (the escape rule for local_def's mention walk, js's form: an identifier is a VALUE mention unless it is a call's
        -- callee or this vetoes its position — only the binding's own name, `auto NAME = …`; passing the lambda on, storing
        -- it, returning it all stay mentions, and an escaped lambda keeps its cross-file edges)
        escape_nonvalue = { init_declarator = 0 },
        -- ★ A MEMBER PROTOTYPE IS NO FREE FUNCTION (CART-2364). A plain one in a class body is a field_declaration and
        -- mints nothing; two shapes parse as a `declaration` there instead, and the interface query minted them as BARE
        -- free functions: template-headed (`template <class T> static int Add(T x);` — template_declaration >
        -- declaration) and behind a decoration macro, which tree-sitter splits in two with no ERROR
        -- (`V8_EXPORT_PRIVATE static MaybeHandle<C>` a field_declaration, `Put(Isolate* i, int v);` a declaration).
        -- v8 ordered-hash-table.h: 15 such phantoms. A `friend void f();` sits under friend_declaration and declares a
        -- real free function: kept.
        skip_def = function (defn)
            if defn:type() ~= 'declaration' then return false end
            local p = defn:parent()
            if p and p:type() == 'template_declaration' then p = p:parent() end
            return p ~= nil and p:type() == 'field_declaration_list'
        end,
        -- ★ A LAMBDA BOUND IN A FUNCTION IS NO OTHER FILE'S NAME (CART-2358, js's CART-2311 rule): `auto helper = [&]{…};`
        -- is block-scoped, so another file reaches it by value or not at all. Without this a bare `helper(2)` in another
        -- file bound to it — or turned ambiguous beside the real `helper` it named. -> its scope { start, end byte } (the
        -- nearest block around the declaration) | false (a file-, namespace- or class-scope binding is a global's)
        local_def = function (defn)
            if defn:type() ~= 'lambda_expression' then return false end
            local p = defn:parent()
            local decl = p and p:type() == 'init_declarator' and p:parent()
            if not (decl and decl:type() == 'declaration') then return false end
            local a, scope = decl:parent(), nil
            while a do
                local at = a:type()
                if not scope and at == 'compound_statement' then scope = a end
                if at == 'function_definition' or at == 'lambda_expression' then
                    return scope and { select(3, scope:start()), select(3, scope:end_()) } or false
                end
                if at == 'translation_unit' or at == 'namespace_definition' or at == 'field_declaration_list' then
                    return false
                end
                a = a:parent()
            end
            return false
        end,
        is_method = function (name, def)
            if name:find('::') or name:find('~', 1, true) then return true end
            if def:type() == 'lambda_expression' then return false end -- (a lambda is no member, CART-2358)
            local p = def:parent()
            while p do
                local t = p:type()
                if t == 'class_specifier' or t == 'struct_specifier' or t == 'union_specifier' then return true end
                p = p:parent()
            end
            return false
        end,
        entry_names = { main = true },
        -- namespaces/classes wrap real content; they are not "loose statements"
        block_skip = { namespace_definition = true, class_specifier = true,
            struct_specifier = true, union_specifier = true, template_declaration = true,
            enum_specifier = true, linkage_specification = true },
        -- STL vocabulary: a project method named `size` must not absorb
        -- every container .size() in the codebase
        stdlib_names = { size = true, empty = true, begin = true, ['end'] = true,
            clear = true, push_back = true, pop_back = true, insert = true,
            erase = true, find = true, count = true, at = true, data = true,
            c_str = true, front = true, back = true, reserve = true,
            resize = true, get = true, reset = true, str = true, swap = true,
            emplace_back = true, first = true, second = true, length = true,
            substr = true, append = true, record = true, type = true,
            value = true, key = true, name = true, id = true },
        -- both "quoted" and <angled> (see the C spec): a project's own
        -- headers reached through -Iinclude are angle-bracketed too
        import_query = [=[ (preproc_include path: [(string_literal) (system_lib_string)] @path) ]=],
        resolve_import = function (path, files, from)
            path = path:gsub('^[<"]', ''):gsub('[>"]$', '')
            local dir = from:match('^(.*)/[^/]*$')
            for _, cand in ipairs({ dir and (dir .. '/' .. path) or path, path }) do
                if files[cand] then return cand end
            end
            -- -I roots: unique path-suffix match (openmw: apps/, components/)
            local hit
            for f in pairs(files) do
                if f:sub(-#path - 1) == '/' .. path then
                    if hit then return nil end
                    hit = f
                end
            end
            return hit
        end,
}
