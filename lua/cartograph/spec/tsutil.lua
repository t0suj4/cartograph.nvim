-- Shared tree-sitter helpers for the spec modules AND the engine — the L0
-- grammar-binding substrate ([[cartograph-spec-layering]]). A spec module
-- (spec/<lang>.lua) requires this for the common node primitives instead of
-- reaching into the engine, which would be a require cycle (the engine
-- requires the spec modules). The engine aliases these too, so there is ONE
-- definition. Pure: depends on nothing.

-- @langs any — a SHARED helper over every spec: the node types it names are
-- cross-grammar UNIONS (see COMMENT below), never one grammar's vocabulary
-- imposed on the rest.

local M = {}

-- ★ WHAT EVERY GRAMMAR CALLS A COMMENT, and it is not one name. Most say
-- `comment`; JAVA and RUST say `line_comment`/`block_comment` (rust adds
-- `doc_comment`), and scheme has `block_comment` beside `comment`.
--
-- This table exists because 32 sites across flow, the extractor, the expression
-- IR and narrow each tested `type() ~= 'comment'` — so in java and rust a comment
-- was a STATEMENT, an expression CHILD and a narrowable point. Measured when the
-- first of them was fixed: elasticsearch/libs 42766 -> 40354 flow rows (-5.6%),
-- ripgrep 11906 -> 10955 (-8.0%), with defs and uses IDENTICAL — the signature of
-- phantom EMPTY rows disappearing rather than real statements being lost. Found by
-- tools/langaudit.lua (CART-0304); no test could see it, because the suite is
-- lua-only and lua calls its comments `comment`.
--
-- ONE definition, here, because the point of the finding was that thirty-two
-- copies of a language assumption drift independently — and the df/flow parity
-- gate's own header names exactly that hazard ("a per-language fix landed on ONE
-- side").
M.COMMENT = {
    comment = true,                             -- lua, ruby, php, python, go, js, c…
    line_comment = true, block_comment = true,  -- java, rust, scheme
    doc_comment = true,                         -- rust `///`
}

--- Is `node` a comment in ANY grammar we bind? Cheap membership, no language
--- parameter needed: the names do not collide across the roster.
function M.is_comment(node)
    return node ~= nil and M.COMMENT[node:type()] == true
end

--- A NAME's canonical spelling (CART-2223): the node's text with every COMMENT node inside it cut out, then whitespace
--- squeezed. A C++ specialization names itself as written — `ArgArray<N, true/*IsPacked*/>` — and the class node and the
--- qualifier its inline methods carry were two spellings of it (one squeezed, one not; both with the comment), so they
--- could not join. Comments are cut by node TYPE (M.COMMENT), never by a text pattern.
function M.name_bare(node, src)
    local _, _, s0 = node:start()
    local _, _, e0 = node:end_()
    local cuts
    local function walk(n)
        for _, c in M.inext, n, -1 do
            if M.is_comment(c) then
                local _, _, cs = c:start()
                local _, _, ce = c:end_()
                cuts = cuts or {}
                cuts[#cuts + 1] = { cs, ce }
            elseif c:child_count() > 0 then
                walk(c)
            end
        end
    end
    walk(node)
    if not cuts then return (src:sub(s0 + 1, e0):gsub('%s+', '')) end
    table.sort(cuts, function (a, b) return a[1] < b[1] end)
    local parts, at = {}, s0
    for _, cut in ipairs(cuts) do
        if cut[1] > at then parts[#parts + 1] = src:sub(at + 1, cut[1]) end
        if cut[2] > at then at = cut[2] end
    end
    if e0 > at then parts[#parts + 1] = src:sub(at + 1, e0) end
    return (table.concat(parts):gsub('%s+', ''))
end

-- PAREN WRAPPERS to peel before reading a condition or a literal. Ruby's is
-- `parenthesized_statements`, not `_expression` — so `while (true)` and every
-- parenthesised guard went unpeeled there. Three sites had their own copy of the
-- single-name test (flow's const_cond, the extractor's param_conj and its else-arm
-- negation); one definition, for the reason COMMENT above is one definition.
M.PARENS = {
    parenthesized_expression = true,   -- most grammars
    parenthesized_statements = true,   -- ruby
    condition_clause = true,           -- c++ `if (x)` / `while (x)` (CART-1576)
}

-- THE ELSEIF VOCABULARY, third resident of this file for the same reason as the
-- two above (CART-0304). Lived as a cfg.lua local; exprlint and optimize each
-- reached for the single literal `elseif_statement` instead, which is LUA's name.
--
-- ★ AND THE TWO GRAMMAR FAMILIES ARE THE POINT, not the spellings. FLAT grammars
-- give an elseif its own node type (lua `elseif_statement`, python `elif_clause`,
-- ruby `elsif`) and it is a SIBLING alternative. NESTED grammars (c, php, js) have
-- NO elseif node at all — `else if` is a plain `if_statement` inside an
-- `else_clause`. So a table can never answer "is this an elseif" for the nested
-- family, and a consumer that walks an if-CHAIN by node type is not merely missing
-- entries there, it is asking a question the grammar does not answer. That is a
-- REFUSAL to declare, not a table row to add.
M.ELSEIF = {
    elseif_statement = true,   -- lua
    elseif_clause = true,
    else_if_clause = true,
    elif_clause = true,        -- python
    elsif = true,              -- ruby
}

-- if-statement HEADS. Deliberately NOT cfg's `COND`, which also carries while /
-- ternary / comprehension because it answers "does this node guard something".
-- An if-chain walker wants the `if` family alone (the FNDECL test from CART-0308:
-- same shape is not the same question).
M.IF_HEAD = {
    if_statement = true,       -- lua, python, c, php, js, java, go, …
    ['if'] = true,             -- ruby
    if_expression = true,      -- rust
    if_modifier = true,        -- ruby `x if cond`
}

--- Peel paren wrappers off `node`, returning the innermost named child.
--- ★ ONE DEFINITION (CART-1114): a second, narrower `M.unparen` further down this file was assigned LAST and won at
--- runtime, so ruby's parenthesized_statements was never peeled and 350de63's fix was dead at its three sites.
--- A wrapper is peeled only when it holds EXACTLY ONE non-comment named child. Both copies took named_child(0), which
--- is the comment in `if (/*c*/ w)`, the init statement in c++'s `if (int y = g(); y)` and the assignment in ruby's
--- `(x = 1; x)` — none of them the condition. Several children: the wrapper itself comes back, an unpeeled node every
--- consumer already treats as not-a-simple-condition.
function M.unparen(node)
    while node and M.PARENS[node:type()] do
        local inner, n = nil, 0
        for _, c in M.inamed, node, -1 do
            if not M.COMMENT[c:type()] then inner, n = c, n + 1 end
        end
        if n ~= 1 then break end
        node = inner
    end
    return node
end

-- Node text, hot-path fast form. vim.treesitter.get_node_text allocates two
-- throwaway tables (opts, metadata) on EVERY call before doing this same
-- byte-slice; over a big corpus that is millions of dead tables feeding the
-- GC. We only ever pass a string source and never metadata, so the slice is
-- byte-for-byte identical (multiline included) without the allocation.
function M.node_text(n, src)
    return src:sub(select(3, n:start()) + 1, select(3, n:end_()))
end

-- indexed child iteration, replacing TSNode:iter_children() everywhere:
-- iter_children allocates a TSTreeCursor userdata + a closure PER CALL —
-- measured 2.7x slower and ~2x more transient garbage than indexed access.
-- STATELESS iterator (zero alloc), same sequence as iter_children (ALL
-- children, anonymous tokens included — existing named()/type() guards
-- filter):  for _, c in tsutil.inext, node, -1 do ... end
-- a Lua index path's ROOT name, FIRST field and dotted PATH: `S.list.inner` -> 'S', 'list', 'S.list.inner'; `S[k].x` -> 'S', nil, 'S' (a bracket is no
-- known field); rooted in a call or a parenthesis -> nil (CART-1560: the extractor's `field` argument kind)
function M.lua_field_root(a, src)
    local chain, n = {}, a
    while n and (n:type() == 'dot_index_expression' or n:type() == 'bracket_index_expression') do
        chain[#chain + 1] = n
        n = n:field('table')[1]
    end
    if not (n and n:type() == 'identifier') then return nil end
    -- (and the DOTTED PATH from the root up to the first bracket: `vim.treesitter.get_parser`, `S.a` of `S.a[k].b` —
    -- a function passed by reference is named by it, CART-1563)
    local root = M.node_text(n, src)
    local path, first = root, nil
    for i = #chain, 1, -1 do
        local f = chain[i]:type() == 'dot_index_expression' and chain[i]:field('field')[1]
        if not f then break end
        local seg = M.node_text(f, src)
        first = first or seg
        path = path .. '.' .. seg
    end
    return root, first, path
end

function M.inext(n, i)
    i = i + 1
    local c = n:child(i)
    if c then return i, c end
end
-- node:parent(), MEMOIZED: tree-sitter re-descends from the root for every parent() (~1.2 us; id() is ~64 ns), and the
-- extractor's climbs — scope resolution, a call's guard, a write's guard, the enclosing function — walk the same
-- ancestors from every mention under them (370 K parent() calls in an 80-file extraction, CART-1659). An entry keeps
-- the CHILD as well and a hit must compare equal to it: an id is only unique among LIVE trees, and TSNode equality
-- includes the tree, so a stale entry from a freed tree is never returned. An entry holds its nodes, and a node holds its
-- TREE alive: the extractor resets the memo per file (parent_reset), and it is cleared past PMAX entries regardless.
-- (two parallel maps, not an entry table per node: the { n, p } entries were 540 K tables per corpus run — the
-- allocation census's third site)
local PCHILD, PPARENT, PN, PMAX = {}, {}, 0, 50000
function M.parent_reset() PCHILD, PPARENT, PN = {}, {}, 0 end
function M.parent(n)
    local id = n:id()
    if PCHILD[id] == n then return PPARENT[id] or nil end
    local p = n:parent()
    if PN >= PMAX then PCHILD, PPARENT, PN = {}, {}, 0 end
    PCHILD[id], PPARENT[id] = n, p or false
    PN = PN + 1
    return p
end
-- the NAMED children only (`for _, c in tsutil.inamed, n, -1 do`): a walk that skips anonymous tokens never
-- materializes them — 40% of lua/cartograph's nodes are punctuation and keywords, and every child the walk touches
-- is a fresh userdata (a named-only walk of flowtype.lua is 1.8x faster than inext + `if c:named()`)
function M.inamed(n, i)
    i = i + 1
    local c = n:named_child(i)
    if c then return i, c end
end

-- a REFUSAL is a place: when resolution declines to pick, the call keeps the
-- rule that refused and (capped, sorted — worker == inline) the candidate ids
-- it refused between, so the browser can descend into the fork, not a dead end.
function M.refusal(rule, list)
    if not list or #list == 0 then return { rule = rule } end
    local ids = {}
    for i = 1, math.min(#list, 8) do ids[i] = list[i].id end
    table.sort(ids)
    return { rule = rule, cands = ids, n = #list }
end

-- THE CAP IS A PROPERTY OF THE INSTRUMENT, NOT OF THE CODE (CART-0670/0682).
-- `M.refusal` records both halves — `cands` is a capped SAMPLE and `n` is the
-- true count — and a consumer that reads one without the other is silently
-- wrong wherever they differ. On an 8k-file Java monorepo that was 21.6% of the
-- refusals carrying a list, and the consumer reading `#cands` was the premise
-- deciding whether a definition may be DELETED.
--
-- ⚠ TWO PREDICATES, NOT ONE, AND THE GAP BETWEEN THEM IS REAL. `n` is absent on
-- refusals this constructor did not build (providers/tokens.lua:832 mints an
-- `ambiguous` record from an UNCAPPED roster and records no count), so "known
-- incomplete" and "known complete" are not negations of each other — a record
-- with no `n` is neither. Ask the question you actually need:
--   truncated  the elided tail EXISTS   → a candidate you cannot see may be it
--   complete   the list is ALL of them  → an argument may quantify over it
function M.truncated(r)
    return type(r) == 'table' and r.cands ~= nil
        and r.n ~= nil and r.n > #r.cands
end

-- ★ C LINKAGE (CART-1079): is this C/C++ declaration inside `extern "C"`, i.e. under a linkage_specification whose
-- value is "C"? `extern "C" int f() {}` and `extern "C" { int f(); }` both parse that way. A C++ function a C file
-- can call must have C linkage, so this is the evidence the name join's C/C++ bridge asks for (providers/treesitter.lua
-- M._join_lang_ok): a definition, or a prototype in a header, is enough.
-- ★ FILE-LOCAL C/C++ NAMES (CART-1081): a `static` free function and a function-like macro defined in a SOURCE file are
-- invisible to every other file by name, however unique the name looks corpus-wide. Headers are exempt: their contents
-- are included textually, so a header's `static inline` or macro IS visible to each includer. A static MEMBER function
-- (in a class body) has class linkage and is exempt too. Found when the C/C++ join bridge (CART-1079) linked
-- luanti's noise.cpp `next()` to lua's llex.c `next` macro and codeql's scanner.cc `advance` to another grammar's static.
local C_HEADER = { h = true, hh = true, hpp = true, hxx = true, inl = true, ipp = true, tcc = true }
-- (CART-2224) is this var's declaration an `extern` one with no initializer — a declaration of a variable defined
-- elsewhere (`extern UnitArray unit_array;` in a header), not a definition? `extern int x = 1;` defines, and is no
-- such declaration. defn is the var's @vdef node: the declaration itself, or something inside it.
-- ★ AND A HEADER'S declaration with no initializer and no `static` (CART-2226): guile writes `SCM_API SCM scm_nullstr;`,
-- SCM_API being its `extern` macro. Once the decoration repair blanks the macro the text no longer says extern, yet a
-- header's initializer-less global is a declaration (or a C tentative one) and the source file holds the definition:
-- left unmarked it made the name ambiguous and dropped 53 cross-file uses on libguile. It only steps aside where a
-- definition elsewhere remains (M._var_defs), so a header var that IS the only one of its name still links.
function M.c_var_extern(defn, src, file)
    local d = defn
    while d and d:type() ~= 'declaration' do d = d:parent() end
    if not d then return false end
    local ext, static = false, false
    for _, c in M.inext, d, -1 do
        local t = c:type()
        if t == 'storage_class_specifier' then
            local w = M.node_text(c, src)
            if w == 'extern' then ext = true elseif w == 'static' then static = true end
        end
        if t == 'init_declarator' then return false end
    end
    if ext then return true end
    local e = file and file:match('%.([%w]+)$')
    return e ~= nil and C_HEADER[e:lower()] == true and not static
end

function M.c_file_local(defn, src, file)
    local ext = file and file:match('%.([%w]+)$')
    if not ext or C_HEADER[ext:lower()] then return false end
    local t = defn:type()
    if t == 'preproc_function_def' then return true end
    if t ~= 'function_definition' then return false end
    local p = defn:parent()
    if p and p:type() == 'field_declaration_list' then return false end
    for _, c in M.inext, defn, -1 do
        if c:type() == 'storage_class_specifier' and M.node_text(c, src) == 'static' then return true end
    end
    return false
end

-- ★ C/C++ TEARING BY CONTEXT, NOT BY POSITION (CART-1084). The default torn policy tears every def after a file's first
-- parse error, calibrated on truncated PHP classes whose later methods float unqualified. In C/C++ that tore 58.5% of v8's
-- functions (41k of them torn by POSITION ALONE: clean subtree, clean ancestors) and hid the real definitions of v8's
-- CHECK and scip's SCIP_CALL behind a distant error. What the default protects against is real, and it has a SHAPE in
-- C++: error recovery parses a class body as a FUNCTION body, so its inline methods come out as free functions nested
-- inside a bogus function_definition (v8 instruction.h `successors`, bigint.cc `set_digit`, sampled). A genuine
-- definition only ever sits under structural containers. So a def is torn when its HEAD has an error (a function's
-- body may hold errors without moving its name), an ancestor is an ERROR node, or an ancestor is anything but a
-- structural container. A function-like macro is
-- self-contained (its extent is the #define and its continuations): only its own error or an ERROR ancestor tears it.
local C_STRUCTURAL = {
    translation_unit = true, declaration_list = true, namespace_definition = true, linkage_specification = true,
    template_declaration = true, field_declaration_list = true, class_specifier = true, struct_specifier = true,
    union_specifier = true, friend_declaration = true, preproc_if = true, preproc_ifdef = true, preproc_else = true,
    preproc_elif = true, preproc_elifdef = true,
}
-- does `n` hold an actual ERROR node? has_error() alone is not the question: it is also true for MISSING tokens, and on
-- a preproc_function_def it can be true with NO ERROR or MISSING node anywhere below (scip def.h SCIP_CALL_ABORT@342,
-- luanti mini-gmp.c gmp_umul_ppmm@102, both kept by the old positional rule because they precede the first ERROR). The
-- positional rule only ever looked at ERROR nodes, so this does too; has_error() is only the pruning hint.
local function has_error_node(n)
    if n:type() == 'ERROR' then return true end
    if not n:has_error() then return false end
    for _, c in M.inext, n, -1 do
        if has_error_node(c) then return true end
    end
    return false
end
-- is this function_definition's declarator a qualified name (`X::m`, `ns::f`, `X::~X`, `X::operator=`)?
local C_DECL_WRAP = { pointer_declarator = true, reference_declarator = true, parenthesized_declarator = true,
    attributed_declarator = true }
local function c_qualified_def(dn)
    if dn:type() ~= 'function_definition' then return false end
    local d = dn:field('declarator')[1]
    while d and C_DECL_WRAP[d:type()] do d = d:field('declarator')[1] or d:named_child(0) end
    if not (d and d:type() == 'function_declarator') then return false end
    local name = d:field('declarator')[1]
    return name ~= nil and name:type() == 'qualified_identifier'
end
function M.c_torn_context(dn, dname)
    -- the def's IDENTITY is its head (type, declarator, name), not its body: an error inside the body does not move
    -- the name, and the old positional rule kept exactly those defs when they started before the first error (7kaa
    -- OGAMENCY.cpp disp_picture, OSPREOFF.cpp use_offset_method: clean heads at top level, ERRORs in the body)
    local body = dn:type() == 'function_definition' and dn:field('body')[1] or nil
    if body then
        local bid = body:id()
        for _, c in M.inext, dn, -1 do
            if c:id() ~= bid and has_error_node(c) then return true end
        end
    elseif has_error_node(dn) then
        return true
    end
    -- a QUALIFIED declarator (`void MacroAssembler::LoadPC(...)`) names its own class: what the structural check guards
    -- against is an UNQUALIFIED inline method that lost its class, and a qualified one cannot. v8's
    -- macro-assembler-ppc.cc nests every later definition inside a function body (an #if/#else with braces split across
    -- the branches), and 213 correctly named methods there were torn by the structural check alone.
    -- and so does a def cartograph NAMED with its class (`JSCallReducerAssembler::ReceiverInput`, recovered from a class
    -- body parsed as a function body, the old rule's pre-error survivors): only an UNQUALIFIED name is at risk
    local free = dn:type() == 'preproc_function_def' or c_qualified_def(dn)
        or (dname ~= nil and dname:find('::', 1, true) ~= nil)
    local p = dn:parent()
    while p do
        local t = p:type()
        if t == 'ERROR' then return true end
        if not free and not C_STRUCTURAL[t] then return true end
        p = p:parent()
    end
    return false
end

function M.c_linkage(defn, src)
    local p = defn
    while p do
        if p:type() == 'linkage_specification' then
            local v = p:field('value')[1]
            return v ~= nil and M.node_text(v, src) == '"C"'
        end
        p = p:parent()
    end
    return false
end

function M.complete(r)
    return type(r) == 'table' and r.cands ~= nil
        and r.n ~= nil and r.n <= #r.cands
end

-- ── guard substrate ──────────────────────────────────────────────────────
-- Shared by the language `guards` specs (lua, php, …) AND the engine's generic
-- guard machinery. Grammar-agnostic node predicates; each language's GUARDS
-- table wires them into its own set-once/presence/absence tests. Lives here
-- (not the engine) so a spec module can require them without a require cycle.

-- whitespace-stripped node text, for the rare longer-span comparison fallback
local function ntext(x, src) return (M.node_text(x, src):gsub('%s', '')) end

-- text-equality of a node's source span against a target `chain` string,
-- span-length-gated (most comparisons reject on a cheap byte-length check).
-- A longer span falls back to whitespace-insensitive compare (format variance).
function M.chain_eq(x, src, chain)
    local d = select(3, x:end_()) - select(3, x:start())
    if d < #chain then return false end
    if d == #chain then return M.node_text(x, src) == chain end
    return ntext(x, src) == chain -- longer: whitespace variance, rare
end

-- anonymous nodes' type() IS their literal text: no string extraction
function M.optext_is(n, _, want)
    for i = 0, n:child_count() - 1 do
        local ch = n:child(i)
        if not ch:named() and want[ch:type()] then return true end
    end
    return false
end

--- IS THIS MENTION A WRITE, for the C FAMILY (CART-0532). Shared by c.lua and
--- cpp.lua because the two grammars spell every write form identically — the same
--- reason chain_eq/optext_is live here rather than in lua.lua and php.lua twice.
--- Declared as a PAIR with each spec's `write_gate`, which the suite enforces.
---
--- MEASURED BEFORE BUILDING: c/cpp is the largest population with no write facts —
--- 2073 var nodes on the cpp corpus (.h 1181 · .cpp 829 · .c 31) and 686 on
--- cppmodern, all carrying no `rw`, no `gw`, no `gp`, no `flds`. It was missing from
--- the write-axis census entirely because the `zig` corpus's 35 vars and 52 use
--- edges — which ARE C++, that corpus being the zig compiler — had been read as
--- zig's (CART-0538).
---
--- THE BINDINGS ARE `init_declarator` (`int x = 7;`) and `declaration` (`int x;`),
--- neither of which is a write: that is what keeps set-once reachable, and the
--- initializer-less form is CART-0537's case one language over (`extern int x;` in
--- a header, where headers hold MORE vars than sources on this corpus).
-- ★ AN UPDATE EXPRESSION READS ITS TARGET WHEN ITS VALUE IS USED (CART-1595): `'runs ' + count++` reads count; a
-- bare `count++;`, a for-loop update or a comma sequence discards the value, the honest dead-state shape. The
-- holders that DISCARD, as a cross-grammar union (js / java / c / c++ / php).
local UPDATE_DISCARD = { expression_statement = true, for_statement = true, sequence_expression = true,
    comma_expression = true }
--- the names of `set` that a subtree mentions as a bare `identifier` -> { name = true } | nil (a binding's SELF-INIT:
--- rust's `let x = x()`, go's `x := x()` call the OUTER x — the binding starts after its initializer, CART-1598)
function M.mentions_of(node, src, set)
    local hit
    local function walk(n)
        if n:type() == 'identifier' then
            local t = M.node_text(n, src)
            if set[t] then hit = hit or {}; hit[t] = true end
        end
        for _, c in M.inext, n, -1 do walk(c) end
    end
    if node then walk(node) end
    return hit
end
--- is_write's READS answer for an update_expression `u` (the third value, see spec/contract.lua)
function M.update_reads(u)
    local h = u:parent()
    return h ~= nil and not UPDATE_DISCARD[h:type()]
end

function M.cfamily_is_write(c, n)
    local cur, p = c, n
    while p do
        local pt = p:type()
        if pt == 'field_expression' or pt == 'qualified_identifier'
            or pt == 'pointer_expression' then
            -- `o.f` · `s->f` (one node type for both) · `N::q` · `*p`. Every level
            -- of a nested chain rides, as in lua/go/java.
            cur, p = p, p:parent()
        elseif pt == 'subscript_expression' then
            -- `a[i] = v` writes a; the INDEX reads. cpp wraps the index in a
            -- `subscript_argument_list`, so an index mention never even reaches
            -- this arm — it breaks out below and fails the assignment test.
            if p:field('argument')[1] ~= cur then return false end
            cur, p = p, p:parent()
        else
            break
        end
    end
    if not p then return false end
    local pt = p:type()
    if pt == 'assignment_expression' then
        return p:named_child(0) == cur -- one node type for `=` and `+=`
    elseif pt == 'update_expression' then
        return true, nil, M.update_reads(p) -- g++ / --g (and a READ when its value is used, CART-1595)
    end
    return false
end


-- ── THE C-FAMILY GUARD GRAMMAR (CART-1576), shared by c and c++ ──────────────────────────────────────────────────────
-- Lazy initialisation of globals and statics: `if (!g) g = …`, `if (p == NULL)` / `== nullptr` / `NULL == p`, the
-- else arm of `if (p)` / `if (p != NULL)`. `x == 0` is NOT an absence test: for an integer it is a value. C keeps
-- its parameters under the declarator, so param_map reads none (no pw / gp yet) — the guard classes do not need them.
local function c_is_null(n) return n ~= nil and n:type() == 'null' end
M.CFAMILY_GUARDS = {
    cond = { if_statement = true, while_statement = true, conditional_expression = true },
    else_t = 'else_clause',
    fn = { function_definition = true, lambda_expression = true },
    binop = 'binary_expression', andops = { ['&&'] = true, ['and'] = true },
    negop = 'unary_expression', negtok = '!', pfield = 'parameters',
    abs_test = function (n, src, chain)
        local t = n:type()
        if t == 'unary_expression' then
            local op = n:child(0)
            if op and not op:named() and (op:type() == '!' or op:type() == 'not') then
                local x = M.unparen(n:named_child(0))
                return x ~= nil and M.chain_eq(x, src, chain)
            end
        elseif t == 'binary_expression' and M.optext_is(n, src, { ['=='] = true }) then
            local a, b = M.unparen(n:named_child(0)), M.unparen(n:named_child(1))
            if a and b then
                if c_is_null(a) then return M.chain_eq(b, src, chain) end
                if c_is_null(b) then return M.chain_eq(a, src, chain) end
            end
        end
        return false
    end,
    presence = function (cond, src, chain)
        cond = M.unparen(cond)
        if cond == nil then return false end
        if M.chain_eq(cond, src, chain) then return true end
        if cond:type() == 'binary_expression' and M.optext_is(cond, src, { ['!='] = true }) then
            local a, b = M.unparen(cond:named_child(0)), M.unparen(cond:named_child(1))
            if a and b then
                if c_is_null(a) then return M.chain_eq(b, src, chain) end
                if c_is_null(b) then return M.chain_eq(a, src, chain) end
            end
        end
        return false
    end,
    rhs_setonce = function () return false end, -- (no memo idiom in the language)
}

-- ── C / C++ LEXICAL SCOPES (CART-1598) ────────────────────────────────────────────────────────────────────────────
-- c / c++ declared no scope model, so the cross-file unique join claimed every param and local. A declarator names
-- its identifier through pointer / array / reference / parenthesized / init wrappers; a function definition and a
-- lambda bind their params, a compound statement its declarations from the declaring row (never a local PROTOTYPE,
-- `int g(int);` — a function, not a variable), `for` / range-for / an if-while-switch condition_clause / a catch
-- their own. A file-scope declaration binds nothing: it IS the global.
local function c_decl_name(d)
    while d do
        local t = d:type()
        if t == 'identifier' then return d end
        if t == 'function_declarator' then
            -- (a function POINTER `int (*fp)(int)` wraps its name in parentheses: a variable; a bare `int g(int)`
            -- is a prototype, a function — not a binder)
            d = d:field('declarator')[1]
            if not (d and d:type() == 'parenthesized_declarator') then return nil end
        elseif t ~= 'init_declarator' and t ~= 'pointer_declarator' and t ~= 'array_declarator'
            and t ~= 'reference_declarator' and t ~= 'parenthesized_declarator' then return nil
        else d = d:field('declarator')[1] or d:named_child(0) end
    end
end
local function c_param_name(d) -- a param may itself be a function pointer: `int (*cb)(int)` (c_decl_name) or `int cb(int)`
    if d and d:type() == 'function_declarator' and not (d:field('declarator')[1] and d:field('declarator')[1]:type() == 'parenthesized_declarator') then
        d = d:field('declarator')[1]
    end
    return c_decl_name(d)
end
-- ★ THE DECLARED CLASS OF A BINDER (CART-2111): `ty` = the class name a declaration's type names, `ptr` = its pointer
-- depth (0 for a value or a reference). Only a NAMED type that could be a project class: a type_identifier, the last
-- segment of a non-std qualified name, an elaborated `struct T`; nothing for a primitive, `auto` / decltype, a
-- template instance or std::. A typedef alias keys as its own name — and matches no class unless one is so named
local function c_decl_type(tynode, d, src)
    if not tynode then return nil end
    local t, ty = tynode:type(), nil
    if t == 'type_identifier' then ty = M.node_text(tynode, src)
    elseif t == 'qualified_identifier' then
        local txt = M.node_text(tynode, src)
        if txt:match('^%s*::') or txt:match('^std::') or txt:find('<', 1, true) then return nil end
        ty = txt:match('([%a_][%w_]*)%s*$')
    elseif t == 'struct_specifier' or t == 'class_specifier' or t == 'union_specifier' then
        local nm = tynode:field('name')[1]
        if nm and #tynode:field('body') == 0 and nm:type() == 'type_identifier' then ty = M.node_text(nm, src) end
    end
    if not ty then return nil end
    local ptr = 0
    while d do
        local dt = d:type()
        if dt == 'pointer_declarator' then ptr = ptr + 1
        elseif dt == 'array_declarator' or dt == 'function_declarator' then return nil
        elseif dt ~= 'init_declarator' and dt ~= 'reference_declarator' and dt ~= 'parenthesized_declarator' then break end
        d = d:field('declarator')[1] or d:named_child(0)
    end
    return ty, ptr
end
M.c_decl_type = c_decl_type

--- THE CLASS A BINDER IS DECLARED AS (CART-2119): c_decl_type's narrow answer (a class name + pointer depth, nothing
--- for a primitive / auto / std:: / template) read from the binder's identifier — the declarator containing it, up to
--- its declaration. Stored on a module var (tcls / tptr) so the recv pass can type a GLOBAL receiver
function M.c_binder_class(id, src)
    local d, n = id, id and id:parent()
    while n do
        local t = n:type()
        if t == 'pointer_declarator' or t == 'reference_declarator' or t == 'init_declarator'
            or t == 'parenthesized_declarator' or t == 'array_declarator' then
            d = n
        elseif t == 'declaration' or t == 'field_declaration' or t == 'parameter_declaration' then
            return c_decl_type(n:field('type')[1], d, src)
        else
            return nil
        end
        n = n:parent()
    end
    return nil
end

--- ★ THE DECLARED TYPE OF A BINDER, AS WRITTEN (CART-0696): from the binder's identifier up through its declarator to
--- the declaration / parameter, -> the `type:` text with the declarator's pointers and reference spelled after it
--- (`Foo*`, `const char*` — the declaration's qualifiers lead), or nil when no type is
--- WRITTEN (`auto`, decltype) or the declarator is not a plain one (an array, a function pointer). Stored on the graph
--- (var node `ty`, function `ptypes`); the class KEY the recv pass needs stays c_decl_type's narrower answer
function M.c_binder_type(id, src)
    local ptr, ref = 0, false
    local n = id and id:parent()
    while n do
        local t = n:type()
        if t == 'pointer_declarator' then ptr = ptr + 1
        elseif t == 'reference_declarator' then ref = true
        elseif t == 'init_declarator' or t == 'parenthesized_declarator' then -- (transparent)
        elseif t == 'declaration' or t == 'parameter_declaration' or t == 'optional_parameter_declaration'
            or t == 'field_declaration' then
            local ty = n:field('type')[1]
            if not ty or ty:type() == 'placeholder_type_specifier' then return nil end
            local txt = M.node_text(ty, src):gsub('%s+', ' ')
            if txt == 'auto' or txt:match('^decltype') then return nil end
            -- (the grammar puts `const` / `volatile` BESIDE the type: a declaration's qualifiers lead its text)
            local q = {}
            for _, c in M.inamed, n, -1 do
                if c:type() == 'type_qualifier' then q[#q + 1] = M.node_text(c, src) end
            end
            if #q > 0 then txt = table.concat(q, ' ') .. ' ' .. txt end
            return txt .. string.rep('*', ptr) .. (ref and '&' or '')
        else
            return nil
        end
        n = n:parent()
    end
    return nil
end
local function c_declaration(st, src, out, row)
    local sr, _, er = st:range() -- (at / ate / ab / abe: a binder's own initializer is not in its scope, CART-1602)
    local sb, eb = select(3, st:start()), select(3, st:end_())
    local tyn = st:field('type')[1]
    for _, d in ipairs(st:field('declarator')) do
        local id = c_decl_name(d)
        if id then
            local ty, ptr = c_decl_type(tyn, d, src)
            out[M.node_text(id, src)] = { row = row, at = sr, ate = er, ab = sb, abe = eb, ty = ty, ptr = ptr }
        end
    end
end
local function c_fn_declarator(node)
    local d = node:field('declarator')[1]
    while d and d:type() ~= 'function_declarator' and d:type() ~= 'lambda_declarator' do
        d = d:field('declarator')[1] -- (`int *f(…)`: the function_declarator sits under the pointer)
    end
    return d
end
local function c_param_list(pl, src, out)
    for _, p in M.inext, pl, -1 do
        local t = p:type()
        if t == 'parameter_declaration' or t == 'optional_parameter_declaration' then
            local d = p:field('declarator')[1]
            local id = c_param_name(d)
            if id then
                local ty, ptr = c_decl_type(p:field('type')[1], d, src)
                out[M.node_text(id, src)] = { ty = ty, ptr = ptr }
            end
        end
    end
end
local function c_params(node, src, out)
    local fd = c_fn_declarator(node)
    local pl = fd and fd:field('parameters')[1]
    if pl then c_param_list(pl, src, out) end
end
local function c_block(node, src, out)
    for _, st in M.inext, node, -1 do
        if st:type() == 'declaration' then c_declaration(st, src, out, (select(1, st:range()))) end
    end
end
local function c_ctrl(node, src, out) -- for (int i…) / for (auto &e : xs) / if (int w = h(); w) / catch (E e)
    local init = node:field('initializer')[1]
    if init and init:type() == 'declaration' then c_declaration(init, src, out) end
    if node:type() == 'for_range_loop' then
        local d = node:field('declarator')[1]
        local id = c_decl_name(d)
        if id then
            local ty, ptr = c_decl_type(node:field('type')[1], d, src)
            out[M.node_text(id, src)] = { ty = ty, ptr = ptr }
        end
    end
    local cc = node:field('condition')[1]
    if cc and cc:type() == 'condition_clause' then
        local is = cc:field('initializer')[1]
        local d = is and is:named_child(0)
        if d and d:type() == 'declaration' then c_declaration(d, src, out) end
        local v = cc:field('value')[1]
        if v and v:type() == 'declaration' then c_declaration(v, src, out) end
    end
    if node:type() == 'catch_clause' then
        local pl = node:field('parameters')[1]
        if pl then c_param_list(pl, src, out) end
    end
end
M.CFAMILY_LEXICAL_SCOPES = {
    function_definition = { kind = 'param', harvest = c_params }, lambda_expression = { kind = 'param', harvest = c_params },
    compound_statement = { kind = 'local', harvest = c_block },
    for_statement = { kind = 'local', harvest = c_ctrl }, for_range_loop = { kind = 'local', harvest = c_ctrl },
    if_statement = { kind = 'local', harvest = c_ctrl }, while_statement = { kind = 'local', harvest = c_ctrl },
    switch_statement = { kind = 'local', harvest = c_ctrl }, catch_clause = { kind = 'local', harvest = c_ctrl },
}
-- the CALLEE gate's binders (fn.locals, CART-1597's hook), narrowed as go / rust's (CART-1598): the top block's
-- declarations (a function POINTER `int (*fp)(int) = f; fp(1)` calls the binding; self-init excluded) and a lambda's
-- params and top block (it mints no node)
function M.cfamily_fn_locals(def, src, out)
    local function top(b)
        for _, st in M.inext, b, -1 do
            if st:type() == 'declaration' then
                for _, d in ipairs(st:field('declarator')) do
                    local id = c_decl_name(d)
                    if id then
                        local nm = M.node_text(id, src)
                        local v = d:type() == 'init_declarator' and d:field('value')[1] or nil
                        if not (v and M.mentions_of(v, src, { [nm] = true })) then out[nm] = {} end
                    end
                end
            end
        end
    end
    local body = def:field('body')[1]
    if not body then return end
    top(body)
    local function lambdas(n)
        for _, c in M.inext, n, -1 do
            if c:type() == 'lambda_expression' then
                c_params(c, src, out)
                local lb = c:field('body')[1]
                if lb then top(lb) end
            end
            lambdas(c)
        end
    end
    lambdas(body)
end

-- (a DEF HEAD, CART-2150: a scope path `C::f` that is a definition's declarator — through nested paths `a::b::f` —
-- names the def itself; the mention walk's scope-path read exemption (CART-2145) must not link it by name.
-- spec.scope_paths: the path node types; spec.def_heads: { root = { definition type = field }, through = { declarator
-- wrapper type = field, or a named-child index where the grammar names no field } })
function M.defhead(n, spec)
    local spaths, x, p = spec.scope_paths, n, n:parent()
    while p and spaths[p:type()] do
        local nm = p:field('name')[1]
        if not nm or nm:id() ~= x:id() then return false end
        x, p = p, p:parent()
    end
    -- (then up through the declarator wrappers — `f(…)`, `*f`, `&f` — to a DEFINITION's declarator)
    local dh = spec.def_heads
    while p do
        local t = p:type()
        local f = dh.root[t] or dh.through[t]
        local d = f and (type(f) == 'number' and p:named_child(f) or p:field(f)[1])
        if not d or d:id() ~= x:id() then return false end
        if dh.root[t] then return true end
        x, p = p, p:parent()
    end
    return false
end

-- (the QUALIFIER of a scope-path name, CART-2150: `a::b::f` -> 'a::b', `::f` -> '' (global), template arguments dropped —
-- `Arr<T>::f` -> 'Arr'. n: the scope-path node whose name is the mention; text(node, src) reads a node's text)
-- (is `name` a TYPE PARAMETER of a template enclosing n? spec.template_params = { decl = node type, field = its
-- parameter list, kinds = { parameter node type = true } } — a template-template parameter names itself in its own
-- type-parameter child. CART-2174)
function M.is_tparam(n, name, tp, src, text)
    local function pname(p)
        for _, c in M.inamed, p, -1 do
            local t = c:type()
            if t == 'type_identifier' then return text(c, src) end
            if tp.kinds[t] then local r = pname(c); if r then return r end end
        end
    end
    local a = n:parent()
    while a do
        if a:type() == tp.decl then
            local l = a:field(tp.field)[1]
            if l then
                for _, p in M.inamed, l, -1 do
                    if tp.kinds[p:type()] and pname(p) == name then return true end
                end
            end
        end
        a = a:parent()
    end
    return false
end
function M.scopequal(n, spaths, src, text, tp)
    local segs, x = {}, n
    while true do
        local sc = x:field('scope')[1]
        if sc then
            local t = text(sc, src):gsub('%b<>', ''):gsub('%s', '')
            table.insert(segs, 1, t)
        end
        local p = x:parent()
        local nm = p and spaths[p:type()] and p:field('name')[1]
        if not (nm and nm:id() == x:id()) then break end
        x = p
    end
    -- (a qualifier that is an enclosing template's TYPE PARAMETER — `Base::New` in a reducer template — names a class
    -- the instantiation supplies, no scope of the tree's: marked '?', which no def fits, CART-2174)
    if tp and segs[1] and segs[1] ~= '' and M.is_tparam(n, segs[1], tp, src, text) then return '?' .. table.concat(segs, '::') end
    return table.concat(segs, '::')
end
-- (a def's SCOPE PATH: its namespace path (n.nsp) and its class prefix (`Arr<T>::SizeFor` -> Arr), nil where the def
-- records no namespace path — CART-2150)
function M.defpath(n)
    if n.nsp == nil then return nil end
    local cls = type(n.name) == 'string' and n.name:match('^(.*)::[^:]+$')
    cls = cls and cls:gsub('%b<>', '') or nil
    if cls and cls ~= '' then return n.nsp ~= '' and (n.nsp .. '::' .. cls) or cls end
    return n.nsp
end
-- (every name a scope path can check: the namespaces and classes defs live in, and the tree's type names — CART-2150.
-- nil where no def records a namespace path)
function M.scopenames(nodes)
    local set, any = {}, false
    for _, n in ipairs(nodes) do
        local p = (n.kind == 'function' or n.kind == 'method') and M.defpath(n)
        if p then
            any = true
            for seg in p:gmatch('[^:]+') do set[seg] = true end
        elseif n.kind == 'var' and type(n.id) == 'string' and n.id:find('::type:', 1, true) then
            set[(n.name:gsub('%b<>', ''))] = true
        elseif n.kind == 'module' and n.nsal then
            -- (namespace ALIASES, under the key '=' — no identifier: alias -> target, false where two files disagree)
            local al = set['=']
            if not al then al = {}; set['='] = al end
            for a, t in pairs(n.nsal) do
                if al[a] == nil then al[a] = t elseif al[a] ~= t then al[a] = false end
            end
        end
    end
    return any and set or nil
end
-- (does a scope path's qualifier q fit the def u (its path u.sp)? A qualifier with a segment the tree cannot check — an
-- alias `i::` — or a def with no recorded path decides nothing: true. '' names global scope. NOT rescued: a class member
-- the parse named BARE (v8 isolate.h's `Current`, whose class dissolved; opcodes.h's IrOpcode statics, past the class
-- the parse closed early) loses `Isolate::Current()` — right only by its bare name's uniqueness, CART-2150)
function M.scopefits(q, u, names)
    if q:byte(1) == 63 then return false end -- ('?': a template parameter's scope, CART-2174)
    local sp = u.sp
    if sp == nil then return true end
    if q == '' then return sp == '' end
    -- (an ALIAS the tree declares once expands: `i::IsNull` is v8::internal::IsNull, CART-2174)
    local al = names['=']
    if al then
        local a, rest = q:match('^([^:]+)(.*)$')
        local t = a and al[a]
        if t then q = t .. rest end
    end
    for seg in q:gmatch('[^:]+') do if not names[seg] then return true end end
    return sp == q or (#sp > #q + 2 and sp:sub(-(#q + 2)) == '::' .. q)
end

-- ★ A BRACE ONE PREPROCESSOR GROUP OPENS AND ANOTHER CLOSES (CART-2220). 7kaa's OUNITAT.cpp writes
--     #ifdef DEBUG
--         if(!debug_sim_game_type) {
--     #endif
--             …
--     #ifdef DEBUG
--         }
--     #endif
-- and tree-sitter, which parses every group as its own statement list, cannot match the brace: the function is
-- one ERROR and every def after it in the file is torn (31 there, Unit::actual_damage among them). The repair
-- blanks the DIRECTIVE LINES of each simple group (#if / #ifdef / #ifndef … #endif, no #else / #elif) whose
-- content does not balance its braces, so the content reads as if the condition held, which is what the grammar
-- already does with every group's content. Length-preserving (spaces), gated on the parse being wrong (root has
-- an error) and on a `#if` in the text; a group with an #else / #elif is left alone, since its branches are
-- alternatives and keeping both would duplicate the brace. -> repaired source | nil
function M.preproc_brace_repair(root, src)
    if not (root and root:has_error()) or not src:find('#%s*if') then return nil end
    -- lines with their byte starts
    local lines, starts, pos = {}, {}, 1
    while pos <= #src + 1 do
        local e = src:find('\n', pos, true)
        local l = src:sub(pos, (e or (#src + 1)) - 1)
        lines[#lines + 1] = l; starts[#starts + 1] = pos
        if not e then break end
        pos = e + 1
    end
    -- the brace balance of a line, outside comments, strings and char literals (incomment carries a /* */ across lines)
    local incomment = false
    local function balance(l)
        local b, i, n = 0, 1, #l
        while i <= n do
            if incomment then
                local e = l:find('*/', i, true)
                if not e then return b end
                incomment = false; i = e + 2
            else
                local ch = l:sub(i, i)
                if ch == '/' and l:sub(i + 1, i + 1) == '/' then return b
                elseif ch == '/' and l:sub(i + 1, i + 1) == '*' then incomment = true; i = i + 2
                elseif ch == '"' or ch == "'" then
                    local j = i + 1
                    while j <= n and l:sub(j, j) ~= ch do if l:sub(j, j) == '\\' then j = j + 1 end; j = j + 1 end
                    i = j + 1
                else
                    if ch == '{' then b = b + 1 elseif ch == '}' then b = b - 1 end
                    i = i + 1
                end
            end
        end
        return b
    end
    -- a directive line and the continuation lines it spans
    local function directive(i)
        local d = not incomment and lines[i]:match('^%s*#%s*(%a+)')
        if not d then return nil end
        local last = i
        while lines[last]:match('\\%s*$') and last < #lines do last = last + 1 end
        return d, last
    end
    local stack, blank = {}, {}
    local i = 1
    while i <= #lines do
        local d, last = directive(i)
        if d == 'if' or d == 'ifdef' or d == 'ifndef' then
            stack[#stack + 1] = { open = { i, last }, bal = 0, simple = true }
            i = last + 1
        elseif d == 'elif' or d == 'else' or d == 'elifdef' or d == 'elifndef' then
            if stack[#stack] then stack[#stack].simple = false end
            i = last + 1
        elseif d == 'endif' then
            local g = table.remove(stack)
            if g then
                if g.simple and g.bal ~= 0 then
                    blank[#blank + 1] = g.open; blank[#blank + 1] = { i, last }
                end
                if stack[#stack] then stack[#stack].bal = stack[#stack].bal + g.bal end
            end
            i = last + 1
        elseif d then
            i = last + 1
        else
            local b = balance(lines[i])
            if stack[#stack] then stack[#stack].bal = stack[#stack].bal + b end
            i = i + 1
        end
    end
    if #blank == 0 then return nil end
    local out = {}
    local blanked = {}
    for _, r in ipairs(blank) do for k = r[1], r[2] do blanked[k] = true end end
    for k, l in ipairs(lines) do out[k] = blanked[k] and (' '):rep(#l) or l end
    return table.concat(out, '\n')
end

-- ★ AN INITIALIZER SPLIT ACROSS #if BRANCHES (CART-2222). 7kaa's OGAMEMP.cpp / OGAMSING.cpp write
--     static char race_table[MAX_RACE] =
--     #if(MAX_RACE == 10)
--     { … };
--     #else
--     { … };
--     #endif
-- tree-sitter parses the branches as statements of their own, so the declaration ends at a dangling `=` and the rest
-- of the file is one ERROR: 196 + 56 defs torn. The same holds for a statement HEAD written once per configuration
-- (OUNITA.cpp `#ifdef DEBUG` / `if (a && b)` / `#else` / `if (b)` / `#endif` / `{ … }`, and with the `{` inside each
-- branch in enet/multiplayer.cpp). The repair keeps the FIRST branch and blanks (length-preserving) the group's
-- directive lines and every other branch, for a group with alternatives (#else / #elif) whose branches are not
-- complete on their own: it starts right after a line ending in `=`, or EVERY branch ends mid-statement (its last
-- code character is not `;` / `}`), or every branch leaves its braces unbalanced. The code then reads as the first
-- configuration wrote it. Gated, like the brace repair, on the parse already having an error. A directive and its
-- continuation lines are no statement: a branch of multi-line `#define`s is complete (read as code, gettext-gnu.h's
-- macro branches looked unfinished and lost 15 real function declarations). -> repaired source | nil
function M.preproc_init_repair(root, src)
    if not (root and root:has_error()) or not src:find('#%s*if') then return nil end
    local lines = vim.split(src, '\n', { plain = true })
    local incomment = false
    local code = {} -- line -> its text outside comments ('' for a comment-only line)
    for k, l in ipairs(lines) do
        local out, i, n = {}, 1, #l
        while i <= n do
            if incomment then
                local e = l:find('*/', i, true)
                if not e then i = n + 1 else incomment = false; i = e + 2 end
            else
                local a, b = l:find('/*', i, true), l:find('//', i, true)
                if b and (not a or b < a) then out[#out + 1] = l:sub(i, b - 1); i = n + 1
                elseif a then out[#out + 1] = l:sub(i, a - 1); incomment = true; i = a + 2
                else out[#out + 1] = l:sub(i); i = n + 1 end
            end
        end
        code[k] = table.concat(out)
    end
    local function directive(k)
        local d = code[k]:match('^%s*#%s*(%a+)')
        if not d then return nil end
        local last = k
        while lines[last]:match('\\%s*$') and last < #lines do last = last + 1 end
        return d, last
    end
    local function ends_with_eq(k) -- the nearest earlier line with code ends in `=` (not `==`, `<=`, …)
        for j = k - 1, 1, -1 do
            local c = code[j]:gsub('%s+$', '')
            if c ~= '' then
                if c:match('^%s*#') then return false end
                return c:sub(-1) == '=' and not c:sub(-2, -2):match('[=!<>+%-*/%%&|^]') or false
            end
        end
        return false
    end
    local stack, blank = {}, {}
    local k = 1
    while k <= #lines do
        local d, last = directive(k)
        if d == 'if' or d == 'ifdef' or d == 'ifndef' then
            stack[#stack + 1] = { dirs = { { k, last } }, branches = { { last + 1 } }, eq = ends_with_eq(k) }
            k = last + 1
        elseif (d == 'elif' or d == 'else' or d == 'elifdef' or d == 'elifndef') and stack[#stack] then
            local g = stack[#stack]
            g.branches[#g.branches][2] = k - 1
            g.dirs[#g.dirs + 1] = { k, last }
            g.branches[#g.branches + 1] = { last + 1 }
            k = last + 1
        elseif d == 'endif' and stack[#stack] then
            local g = table.remove(stack)
            g.branches[#g.branches][2] = k - 1
            g.dirs[#g.dirs + 1] = { k, last }
            -- (every branch incomplete: ends mid-statement, or opens / closes more braces than it matches)
            local open_end, unbal = #g.branches > 1, #g.branches > 1
            for _, b in ipairs(g.branches) do
                local lastc, bal = nil, 0
                local j = b[1]
                while j <= (b[2] or 0) do
                    local dd, dl = directive(j)
                    if dd then
                        j = dl + 1 -- (a directive and its continuation lines: a `#define` body is no statement)
                    else
                        local c = code[j]:gsub('"[^"]*"', '""'):gsub("'[^']*'", "''")
                        local _, o = c:gsub('{', ''); local _, cl = c:gsub('}', '')
                        bal = bal + o - cl
                        local t = c:match('(%S)%s*$')
                        if t then lastc = t end
                        j = j + 1
                    end
                end
                if lastc == nil or lastc == ';' or lastc == '}' then open_end = false end
                if bal == 0 then unbal = false end
            end
            if (g.eq or open_end or unbal) and #g.branches > 1 then
                for _, r in ipairs(g.dirs) do blank[#blank + 1] = r end
                for b = 2, #g.branches do blank[#blank + 1] = g.branches[b] end
            end
            k = last + 1
        else
            k = (last or k) + 1
        end
    end
    if #blank == 0 then return nil end
    local blanked = {}
    for _, r in ipairs(blank) do for j = r[1], r[2] do blanked[j] = true end end
    local out = {}
    for j, l in ipairs(lines) do out[j] = blanked[j] and (' '):rep(#l) or l end
    return table.concat(out, '\n')
end

-- ★ A DECORATION MACRO IN A DECLARATION'S HEAD (CART-2225). 7kaa's IMGFUN.h declares `void IMGcall IMGbar(char*, …);`
-- with IMGcall #defined in ANOTHER header as `_stdcall`, `__attribute__((stdcall))` or nothing. tree-sitter keeps the
-- declaration and wraps the macro in an ERROR between the type and the declarator, and that error in the HEAD tears
-- the def (45 in IMGFUN.h, the generic implementations too). The gate is STRUCTURAL and fires only where the parse is
-- already wrong, with no macro list (as cpp's class-macro repair): an ERROR whose only content is ONE token, standing
-- before a declaration's or definition's declarator, is blanked (length-preserving) when that token is an ORDINARY
-- identifier. A macro there can only decorate the declaration (calling convention, export, attribute):
-- `static int DECOR value = 3;` reads the same way. The identifier test asks the GRAMMAR, not a keyword list: in
-- `DECOR void f(int);` tree-sitter takes DECOR as the type and labels the keyword `void` an identifier inside the
-- ERROR. The probe is an assignment, `void f() { X = 1; }`: tree-sitter accepts `int void;`, but no keyword or
-- builtin type (`void`, `const`, `size_t`, `__stdcall`) parses as an assignment target. -> repaired source | nil
local DECL_HOLDERS = { declaration = true, function_definition = true, field_declaration = true }
local PLAIN_IDENT = {}
local function plain_ident(name)
    local v = PLAIN_IDENT[name]
    if v == nil then
        local probe = 'void f() { ' .. name .. ' = 1; }'
        local ok, p = pcall(vim.treesitter.get_string_parser, probe, 'cpp')
        v = ok and not p:parse()[1]:root():has_error() or false
        PLAIN_IDENT[name] = v
    end
    return v
end
-- (CART-2226) which of `A X name(` is the macro? `void IMGcall f` (A a keyword type: X is it) reads the other way from
-- `SCM_API SCM f` / `SCM_API int f`, where tree-sitter takes the leading macro as the TYPE and puts the real type in the
-- ERROR. A real type also stands in unambiguous type positions of the same file (a parameter's type, a typedef name,
-- a struct / union / enum / class name, a `using` alias, a template type parameter, the type of a declaration that
-- parses); a decoration macro never does.
local TYPE_HOLDERS = { parameter_declaration = true, field_declaration = true, declaration = true }
local function known_types(root, src)
    local k = {}
    local function walk(n)
        local t = n:type()
        if TYPE_HOLDERS[t] and not n:has_error() then
            local ty = n:field('type')[1]
            if ty and ty:type() == 'type_identifier' then k[M.node_text(ty, src)] = true end
        elseif t == 'type_definition' and not n:has_error() then
            for _, d in ipairs(n:field('declarator')) do
                if d:type() == 'type_identifier' then k[M.node_text(d, src)] = true end
            end
        elseif (t == 'struct_specifier' or t == 'union_specifier' or t == 'enum_specifier' or t == 'class_specifier'
                or t == 'alias_declaration') then -- (C++: a class, and `using Allocator = …;`, CART-2360)
            local nm = n:field('name')[1]
            if nm then k[M.node_text(nm, src)] = true end
        elseif t == 'type_parameter_declaration' or t == 'optional_type_parameter_declaration'
            or t == 'variadic_type_parameter_declaration' then -- (`template <class Derived>`: a real type, CART-2360)
            local nm = n:field('name')[1]
            if not nm then for _, c in M.inext, n, -1 do if c:type() == 'type_identifier' then nm = c end end end
            if nm then k[M.node_text(nm, src)] = true end
        end
        for _, c in M.inext, n, -1 do if c:named() then walk(c) end end
    end
    walk(root)
    return k
end
local TYPE_KW = {}
local function type_keyword(name) -- (a builtin type the grammar knows: `int`, `unsigned`, `size_t` — `X v;` declares)
    local v = TYPE_KW[name]
    if v == nil then
        local ok, p = pcall(vim.treesitter.get_string_parser, name .. ' v;', 'c')
        v = ok and not p:parse()[1]:root():has_error() and not plain_ident(name) or false
        TYPE_KW[name] = v
    end
    return v
end
-- ★ A KEYWORD IS NEVER A MACRO (CART-2360): the language's reserved words, derived from its GRAMMAR — the anonymous word
-- tokens tree-sitter itself lexes as keywords (cpp: 116, `friend` `class` `virtual` `typedef` …), never a hand list.
-- Inside a class body still wrecked when the repair runs, `friend class X;` reads as a declaration whose TYPE is
-- `friend` with `class` in an ERROR — the decoration shape, on two keywords — and blanking one made it a forward
-- declaration (v8 src/objects: 245 `friend` blanked). Per language: `friend` is an ordinary name in C.
local KEYWORDS = {}
function M.keywords(lang)
    local k = KEYWORDS[lang]
    if k == nil then
        k = {}
        local ok, info = pcall(vim.treesitter.language.inspect, lang)
        for name, named in pairs(ok and info.symbols or {}) do
            local w = not named and type(name) == 'string' and name:match('^"([%a_][%w_]*)"$')
            if w then k[w] = true end
        end
        KEYWORDS[lang] = k
    end
    return k
end
-- `lang`: whose keywords may never be blanked (default c).
-- ★ WHICH TOKEN IS THE MACRO, DECIDED PER FILE (CART-2360). `A X name(` — the misread TYPE A, the ERROR's one token X:
--   * X a keyword (`V8_INLINE_STATEMENT return`), a keyword type (`SCM_API int f`) or a QUALIFIED name (`V8_EXPORT_PRIVATE std::ostream& operator<<`: a macro is
--     a plain identifier, never `ns::T`) -> X is the type, A the macro. That also PROVES A a decoration in this file;
--   * else A proven so elsewhere in the file (`V8_EXPORT_PRIVATE static void SmiPrint` beside `V8_EXPORT_PRIVATE static
--     Address LexicographicCompare` in v8's smi.h, where `Address` is declared in another header) -> A;
--   * else the file's known types decide (`SCM_API SCM f`), and with no evidence X (`void IMGcall f`).
function M.decl_macro_repair(root, src, lang)
    if not (root and root:has_error()) then return nil end
    local kw = M.keywords(lang or 'c')
    local hits, known
    local function blank(node)
        local _, _, sb = node:start(); local _, _, eb = node:end_()
        hits = hits or {}; hits[#hits + 1] = { sb, eb }
    end
    local cand, proven = {}, {}
    local function walk(n)
        if not n:has_error() then return end
        if DECL_HOLDERS[n:type()] then
            local decl, ty = n:field('declarator')[1], n:field('type')[1]
            if decl then
                for _, c in M.inext, n, -1 do
                    if c:id() == decl:id() then break end
                    if c:type() == 'ERROR' and c:named_child_count() == 1 and c:child_count() == 1 then
                        local x = c:named_child(0)
                        local xt = x and M.node_text(x, src)
                        local lead = ty and ty:type() == 'type_identifier' and M.node_text(ty, src)
                        if lead and kw[lead] then lead = nil end -- (a keyword read as the TYPE is no macro)
                        if xt then
                            -- (nor is a keyword in the ERROR: there the LEAD is the macro — `V8_INLINE_STATEMENT return …`
                            -- — and with both keywords, `friend class X;`, nothing is. type_keyword already reads every
                            -- keyword so, a keyword never parsing as a plain identifier: no second test — measured equal)
                            local typed = type_keyword(xt) or xt:find('::', 1, true) ~= nil
                            if typed and lead then proven[lead] = true end
                            cand[#cand + 1] = { ty = ty, c = c, xt = xt, lead = lead, typed = typed }
                        end
                    end
                end
            end
        end
        for _, c in M.inext, n, -1 do walk(c) end
    end
    walk(root)
    for _, e in ipairs(cand) do
        if e.typed then
            if e.lead then blank(e.ty) end -- (`SCM_API int f`: a keyword or qualified type is never the decoration)
        elseif plain_ident(e.xt) then -- (the probe also refuses a non-name: `3`)
            if e.lead and proven[e.lead] then blank(e.ty) -- (the file already showed the lead is the macro)
            else
                known = known or known_types(root, src)
                if e.lead and known[e.xt] and not known[e.lead] then blank(e.ty) -- (`SCM_API SCM f`)
                else blank(e.c) end -- (`void IMGcall f`)
            end
        end
    end
    if not hits then return nil end
    table.sort(hits, function (a, b) return a[1] > b[1] end)
    for _, h in ipairs(hits) do src = src:sub(1, h[1]) .. (' '):rep(h[2] - h[1]) .. src:sub(h[2] + 1) end
    return src
end

-- ★★ A REPAIR MUST NOT MAKE THE PARSE GLOBALLY WORSE (CART-2357). Error recovery is not local: in v8's string.h,
-- repairing all 13 macro-headed classes in one round turned the whole include guard into ONE ERROR (1,441 lines),
-- though leaving out any one of the last ten blanks parsed — a cost cliff, not a bad blank (a 33-line reproducer
-- needs the classes, a macro-call member and the `} V8_OBJECT_END;` trailers together). So a round is SCORED in the
-- view the extractor parses, and taken whole when its score does not drop (the common case: one extra parse, and only
-- for a file a repair already fired on); otherwise SPAN BY SPAN in position order — a repair is a set of
-- length-preserving blanks — keeping each span that does not drop it; nil when none survives.
-- ★★ THE SCORE, LEXICOGRAPHIC (CART-2363): first the TOP-LEVEL CLASSES (with a body, not inside a class body,
-- a function body or an ERROR), then minus the bytes under outermost ERROR nodes. Bytes alone refused a CORRECT
-- repair: v8 instruction-stream.h's `V8_OBJECT class InstructionStream` wreck held 138 bytes under ERROR, the
-- repaired class 356 — its body's X-macro block (`DEFINE_FIELD_OFFSET_CONSTANTS(…, ISTREAM_FIELDS)`) parses worse
-- as members than as the wreck's statements — so the class stayed a function body and, once CART-2360 stopped blanking
-- its `friend`, `friend class Factory;` read as 138 binder:declaration rows. A repaired class is one more top-level
-- class; the cliff above is a collapse of them (all into one ERROR), and a class left unclosed SWALLOWS the ones
-- after it into its body (measured: discounting errors inside class bodies instead took exactly that parse in
-- string.h, losing FlatStringReader). Measured on v8 src/objects against bytes alone: torn functions 970 -> 738,
-- and against an untorn-definition count, which re-tore ordered-hash-table.h's classes and could not see a swallow
-- (a def nested in the wrong class is still named with a class).
local function err_bytes(root)
    local total = 0
    local function walk(n)
        if n:type() == 'ERROR' then
            local _, _, sb = n:start()
            local _, _, eb = n:end_()
            total = total + (eb - sb)
            return
        end
        for _, c in M.inext, n, -1 do walk(c) end
    end
    walk(root)
    return total
end
M._err_bytes = err_bytes
local CLASSLIKE = { class_specifier = true, struct_specifier = true, union_specifier = true }
local NESTS = { field_declaration_list = true, compound_statement = true, ERROR = true }
local function top_classes(root)
    local top = 0
    local function walk(n, nested)
        local t = n:type()
        if not nested and CLASSLIKE[t] and n:field('body')[1] then top = top + 1 end
        local nn = nested or NESTS[t] == true
        for _, c in M.inext, n, -1 do walk(c, nn) end
    end
    walk(root, false)
    return top
end
M._top_classes = top_classes
local function score(root) return { top_classes(root), -err_bytes(root) } end
local function ge(a, b) -- lexicographic a >= b
    if a[1] ~= b[1] then return a[1] > b[1] end
    return a[2] >= b[2]
end
function M.guard_repair(rep, lang)
    return function (root, src)
        local fixed = rep(root, src)
        if not fixed then return nil end
        local view = require('cartograph.parseview').view
        local function measure(text)
            local ok, p = pcall(vim.treesitter.get_string_parser, view(text, lang), lang)
            local t = ok and p:parse()[1]
            return t and score(t:root()) or nil
        end
        local base = score(root)
        local f = measure(fixed)
        if f and ge(f, base) then return fixed end
        -- the spans the round blanked (length-preserving, so byte runs where the two texts differ)
        local spans, i, n = {}, 1, #src
        while i <= n do
            if src:byte(i) ~= fixed:byte(i) then
                local j = i
                while j < n and src:byte(j + 1) ~= fixed:byte(j + 1) do j = j + 1 end
                spans[#spans + 1] = { i, j }
                i = j + 1
            else
                i = i + 1
            end
        end
        local cur, cost, took = src, base, false
        for _, sp in ipairs(spans) do
            local try = cur:sub(1, sp[1] - 1) .. fixed:sub(sp[1], sp[2]) .. cur:sub(sp[2] + 1)
            local c = measure(try)
            if c and ge(c, cost) then cur, cost, took = try, c, true end
        end
        return took and cur or nil
    end
end

-- ★ A TRAILING DECORATION MACRO (CART-2226): GCC-attribute macros written AFTER what they decorate. guile writes
-- `scm_print_state *pstate SCM_UNUSED` in a parameter list and `static inline SCM f (double z) SCM_UNUSED;` after a
-- declarator; an error in a definition's HEAD tears it (libguile: 32 first errors). Two shapes, both
-- length-preserving, gated on the parse already having an error:
--   * an identifier AFTER a function_declarator's parameter list: never C, always a decoration — blanked;
--   * a parameter whose declarator identifier follows an ERROR holding the real name (`pstate`) — the trailing token
--     is the macro, but `int MACRO a` reads the same, so it is blanked only where the SAME token stands in that role
--     at least twice in the file (a macro repeats; parameter names vary). -> repaired source | nil
function M.trailing_decor_repair(root, src)
    if not (root and root:has_error()) then return nil end
    local after_params, param_tail = {}, {}
    local function walk(n)
        local t = n:type()
        if t == 'function_declarator' then
            local seen_params = false
            for _, c in M.inext, n, -1 do
                if c:type() == 'parameter_list' then seen_params = true
                elseif seen_params and c:type() == 'identifier' and plain_ident(M.node_text(c, src)) then
                    after_params[#after_params + 1] = c
                end
            end
        elseif (t == 'parameter_declaration' or t == 'pointer_declarator') and n:has_error() then
            local prev
            for _, c in M.inext, n, -1 do
                if c:type() == 'identifier' and prev and prev:type() == 'ERROR' and prev:named_child_count() == 1
                    and prev:named_child(0):type() == 'identifier' and not c:next_sibling() then
                    local nm = M.node_text(c, src)
                    param_tail[nm] = param_tail[nm] or {}
                    table.insert(param_tail[nm], c)
                end
                prev = c
            end
        end
        for _, c in M.inext, n, -1 do if c:named() or c:type() == 'ERROR' then walk(c) end end
    end
    walk(root)
    local hits
    local function blank(node)
        local _, _, sb = node:start(); local _, _, eb = node:end_()
        hits = hits or {}; hits[#hits + 1] = { sb, eb }
    end
    for _, c in ipairs(after_params) do blank(c) end
    for _, list in pairs(param_tail) do if #list >= 2 then for _, c in ipairs(list) do blank(c) end end end
    if not hits then return nil end
    table.sort(hits, function (a, b) return a[1] > b[1] end)
    for _, h in ipairs(hits) do src = src:sub(1, h[1]) .. (' '):rep(h[2] - h[1]) .. src:sub(h[2] + 1) end
    return src
end

-- ★ A FUNCTION HEADER WRITTEN AS A MACRO CALL (CART-2227). guile defines every primitive as
--     SCM_DEFINE (scm_string_length, "string-length", 1, 0, 0, (SCM string), "doc…")
--     #define FUNC_NAME s_scm_string_length
--     { … }
-- and snarf.h expands it to `SCM scm_string_length (SCM string)`. tree-sitter reads a top-level call and a stray
-- block: the body's defs and calls are torn (libguile's largest class). A framework PACK declares such macros
-- (names, the argument that is the C name, the one that is the parenthesized parameter list, the return type) and
-- this rewrites each use, length-preserving: the return type over the macro's name, the C name and the parameter
-- list kept where they stand, everything else in the call blanked (newlines kept), and the directive lines between
-- the call and the body's `{` blanked. -> fn(root, src) -> repaired source | nil
function M.header_macro_repair(decl)
    local names = decl.names
    return function (root, src)
        if not (root and root:has_error()) then return nil end
        local edits -- { from, to (inclusive), keep = { {a, b}, … }, head = text }
        local pos = 1
        while true do
            local s, e, nm = src:find('\n[ \t]*([%a_][%w_]*)[ \t]*%(', pos)
            if not s then break end
            pos = e
            if names[nm] then
                -- scan the argument list: strings, char literals, comments and nested parens
                local open = e
                local depth, i, n = 1, open + 1, #src
                local args, astart = {}, open + 1
                while i <= n and depth > 0 do
                    local ch = src:sub(i, i)
                    if ch == '"' or ch == "'" then
                        local j = i + 1
                        while j <= n and src:sub(j, j) ~= ch do if src:sub(j, j) == '\\' then j = j + 1 end; j = j + 1 end
                        i = j + 1
                    elseif ch == '/' and src:sub(i + 1, i + 1) == '*' then
                        local j = src:find('*/', i + 2, true); i = j and j + 2 or n + 1
                    elseif ch == '/' and src:sub(i + 1, i + 1) == '/' then
                        local j = src:find('\n', i, true); i = j or n + 1
                    else
                        if ch == '(' then depth = depth + 1
                        elseif ch == ')' then
                            depth = depth - 1
                            if depth == 0 then args[#args + 1] = { astart, i - 1 }; break end
                        elseif ch == ',' and depth == 1 then args[#args + 1] = { astart, i - 1 }; astart = i + 1 end
                        i = i + 1
                    end
                end
                local close = i
                local fa, la = args[decl.name_arg], args[decl.params_arg]
                if depth == 0 and fa and la and #decl.ret <= #nm then
                    -- the gap to the body: only blank space and directive lines may stand between `)` and `{`
                    local j, gapdirs, ok = close + 1, {}, false
                    while j <= n do
                        local line_end = src:find('\n', j, true) or n + 1
                        local line = src:sub(j, line_end - 1)
                        if line:match('^%s*{') then ok = true; break end
                        if line:match('^%s*#') then
                            local last = line_end
                            while src:sub(j, last - 1):match('\\%s*$') and last <= n do
                                last = (src:find('\n', last + 1, true) or n + 1)
                            end
                            gapdirs[#gapdirs + 1] = { j, last - 1 }
                            j = last + 1
                        elseif line:match('^%s*$') then j = line_end + 1
                        else break end
                    end
                    if ok then
                        edits = edits or {}
                        edits[#edits + 1] = { from = s + 1, to = close, keep = { fa, la }, head = decl.ret, gap = gapdirs,
                            at = src:find(nm, s + 1, true) } -- (where the macro's NAME starts: the return type goes there)
                    end
                end
                pos = close
            end
        end
        if not edits then return nil end
        local b = {}
        for k = 1, #src do b[k] = src:sub(k, k) end
        local function blank(a, z) for k = a, z do if b[k] ~= '\n' then b[k] = ' ' end end end
        for _, ed in ipairs(edits) do
            local keep = {}
            for _, r in ipairs(ed.keep) do for k = r[1], r[2] do keep[k] = true end end
            for k = ed.from, ed.to do if not keep[k] and b[k] ~= '\n' then b[k] = ' ' end end
            for k = 1, #ed.head do b[ed.at + k - 1] = ed.head:sub(k, k) end
            for _, g in ipairs(ed.gap) do blank(g[1], g[2]) end
        end
        return table.concat(b)
    end
end

--- (CART-2273) record an argument's own range on its argv entry `e`, so a pass anchors a key at the argument, not at
--- a text search near the call — and (CART-2277) so a pass that must read an argument's source shape reads THAT
--- argument's bytes, not the whole line (where every call on the line shared one text). Every kind: an expression is
--- exactly the argument whose shape the classifier left undecided. `line0` is the call's line; argv.pack_range says
--- what does not fit.
function M.arg_range(e, a, line0)
    local sr, sc, er, ec = a:range()
    e.p = require('cartograph.argv').pack_range(line0, sr, sc, er, ec)
end

return M
