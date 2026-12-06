-- EXPR — the per-flow-row EXPRESSION layer ([[cartograph-expression-layer]] INC 1).
-- flow rows carry def/use/parent/rmw but NOTHING about the value expression
-- (operator, operands, callee, literals, allocations); every consumer re-derived
-- that from SOURCE TEXT or a private AST re-walk (optimize's `{`/`function` scans,
-- narrow's re-parse, sinkflow's ~20 text probes). This module harvests ONE
-- canonical, closed, language-agnostic expression IR per row and exposes derived
-- predicates that subsume those heuristics.
--
-- CLOSED SCHEMA (the uniform-honesty invariant applied to expressions — any
-- construct the harvest doesn't model becomes `?`, never a lie):
--   { k='lit',   ty='num'|'str'|'bool'|'nil', v=<value>, base=16|8|2?, form=…? }
--       `base` = the RADIX THE SOURCE IS WRITTEN IN, absent for decimal. A fact
--       about the SPELLING, recorded here for the same reason as `selid` below:
--       this is the only point where the node's text and type are both in hand.
--       `0x10` and `16` are the same VALUE and not the same SOURCE, and a
--       consumer that computes a new value and emits it (characterize's `v+1`)
--       has no other way to write it back in the base the author chose.
--       `form` = how a constructor's KEY is WRITTEN (CART-0768): 'bare' (an identifier, `{ x = 1 }`, `{ x: 1 }`),
--       'quoted' (a string literal, `{ "x": 1 }`, `['x' => 1]`) or 'bracketed' (lua's `{ ['end'] = 1 }`). The same
--       kind of fact as `base`: `start` and `['end']` are one shape (the algebra's terms read ty and v only), and a
--       render that moves a key from one spelling to the other needs to know which one its donor has
--   { k='name',  n='x' }
--   { k='field', b=<expr>, n='sel', method=<bool>, selid=<bool> }  -- a.b / a:b
--       `selid` = does du count this SELECTOR as an identifier leaf in this language?
--       A property of the GRAMMAR, not of the code: lua/java/python/ruby/php/odin/zig
--       spell the `k` in `a.k` with a type in their `ids` set, while c/cpp/go/rust/js/
--       ts spell it `field_identifier`/`property_identifier`, which du never counts.
--       Recorded at BUILD time because that is the only point where the selector's
--       node TYPE is in hand — by `reads` there is only a string (CART-0402).
--   { k='index', b=<expr>, i=<expr> }                 -- a[b]
--   { k='call',  f=<expr>, a={<expr>...}, method=<bool> }
--   { k='un',    op='-'|'not'|'#'|..., e=<expr> }
--   { k='bin',   op='+'|'..'|'and'|'or'|'=='|..., l=<expr>, r=<expr> }
--   { k='type',  n='Foo'?, prim=true?, kids={<type>...} }  -- A TYPE WHERE AN
--       EXPRESSION GOES: `new Foo()`, `(String) o`, `new int[n]`. `n` only when
--       the node IS a bare named type; a COMPOUND (generic, array, scoped) has
--       n=nil and carries its parts as kids, so a consumer composes the name
--       rather than parsing one. `prim=true` = a KEYWORD, which names nothing —
--       a positive fact, not a gap. ⚠ A TYPE IS NOT A READ HERE: du's leaf set
--       does not count type nodes either, and keeping both sides silent is what
--       holds the names≡use∪rmw self-gate. Whether a type SHOULD be a read is a
--       real question and a much larger one.
--   { k='table' }                                     -- ALLOCATION (fresh identity)
--   { k='pair',  key=<expr>, val=<expr>? }            -- a constructor's k=v entry;
--       `key` is a str lit when the property name is KNOWN, an expression when the
--       key is computed. `kids` carries both halves so kids-walkers still see them.
--   { k='assign', t=<target>, v=<value>, kids={t,v} } -- an assignment used as a VALUE
--       (`a = b = c`, a for-init comma list). The TARGET is a def, not a read — which is
--       the whole reason this is a kind and not a `?` (CART-0415). Augmented forms
--       (`a += b`) stay on the `?` path: they DO read their target.
--   { k='fn' }                                        -- ALLOCATION (closure)
--   { k='vararg' }
--   { k='?', t=<node type>, kids={<expr>...} }         -- honest unknown; kids keep
--       the sub-expressions so `?` NEVER hides a name (the self-gate can't be
--       fooled by an unmapped construct).
-- Per row: { lhs={<expr>...}, rhs={<expr>...}, cond=<expr>? }.
--
-- ALIGNMENT BY CONSTRUCTION: the harvest is CO-EMITTED inside flow.build's own
-- statement walk (via the cfg.expr seam), at the single row-birth point — by then
-- rust/labeled unwrapping has happened and `node` IS the row's node, so row↔expr
-- is 1:1 with no fragile (l,c)→node mapping. `expr.of` re-runs that build on demand
-- (INC 1 is in-memory, not folded → no cache VERSION bump); the FOLD lands as its
-- own later cut (id-equality = free CSE key).
--
-- THE FREE SELF-GATE: `expr.reads(row)` (identifier leaves the expr tree reads) is
-- an INDEPENDENT derivation of `row.use ∪ row.rmw` (du's read census over the same
-- node). They must match exactly — a mismatch is a real bug on ONE side (the
-- disagreement-oracle discipline, inside the substrate). `expr.gate` runs it.

-- @langs bash c cpp go haskell java javascript lua odin php python ruby rust scheme tsx typescript zig
-- The IR is LANGUAGE-AGNOSTIC by design (a closed schema, `?` for anything unmodelled),
-- so the harvest runs on every extracted language and its node-type knowledge belongs in
-- per-language tables. Declared so the language fence checks that claim.

local at = require 'cartograph.at'
local tsutil = require 'cartograph.spec.tsutil'

local M = {}

-- a sentinel distinguishing a KNOWN nil value (`eval` of a `nil` literal) from
-- "unknown" (eval returning nil,nil). Never leaks into the schema.
local NIL = setmetatable({}, { __tostring = function () return 'nil' end })
M.NIL = NIL

-- calls returning a FRESH mutable object (new identity each call) — pure w.r.t. the
-- world but unsafe to reuse/hoist the same way `{}` is. Matched by callee base name.
-- Mirrors optimize.KNOWN_ALLOC; kept here so `allocates` is a pure fn of the IR.
local KNOWN_ALLOC = { deepcopy = true, setmetatable = true, tbl_extend = true,
    tbl_deep_extend = true, list_extend = true, list_slice = true, split = true,
    tbl_keys = true, tbl_values = true, tbl_map = true, tbl_filter = true }

local function txt(n, src) return n and vim.treesitter.get_node_text(n, src) or '' end

--- A numeric literal's VALUE from its source text. `tonumber` first, so every
--- answer that worked before is byte-identical; the two fallbacks only ever turn
--- a nil into a value and can never change one.
---   `1_000`  digit separators — java, rust, python, js, c#
---   `5L` `1.5f` `10UL`  a trailing TYPE SUFFIX — java, c, c++, rust
--- ⚠ NEITHER FALLBACK CHANGES THE BASE. A literal whose base Lua reads
--- differently than the source language (java's octal `010` is 8, Lua reads 10)
--- must not reach here at all — see the LIT note; it stays `?`.
--- Node types whose `0NNN` form is OCTAL, so reading it base-10 is not a missing
--- answer but a WRONG one — C's `010` is 8 and Lua's `tonumber` says 10. Keyed on
--- the node type because it is a property of the SPELLING: lua's `number` node
--- means 10 by the same text, and refusing it there would break a working answer.
--- ★★ AND MEMBERSHIP HERE IS A PER-LANGUAGE FACT, NOT A FAMILY ONE (CART-0745).
--- GO's `0755` IS OCTAL 493. RUST's `0755` IS DECIMAL 755 — rust spells octal
--- `0o` ONLY, and a bare leading zero is just a decimal digit. The two grammars
--- name the node differently (`int_literal` vs `integer_literal`), so the
--- distinction is expressible; putting rust's in here would mint 493 where the
--- source says 755, which is the fabrication this table exists to prevent.
local OCTAL_ZERO_PREFIX = { number_literal = true,   -- c, c++
    int_literal = true }                             -- go  (NOT rust's integer_literal)
--- ...and node types that NAME their base outright, so no text is sniffed at all.
--- java gives each base its own spelling; C gives them all one.
local RADIX_BY_NODE = { hex_integer_literal = 16, octal_integer_literal = 8,
    binary_integer_literal = 2 }

--- The BASE a numeric literal is WRITTEN in — 16 / 8 / 2, or nil for decimal.
--- A property of the SPELLING, available only here: by the time a consumer holds
--- the IR the text is gone. Same argument as `field.selid`, and the same place.
local function num_base(body, nodetype)
    local by_node = RADIX_BY_NODE[nodetype]
    if by_node then return by_node end
    if body:match('^0[xX]') then return 16 end
    if body:match('^0[bB]') then return 2 end
    -- `0o755` — go, rust, python, js. UNAMBIGUOUS, so it needs no node-type gate:
    -- the bare `0755` form is the one whose meaning differs by language, and that
    -- is what OCTAL_ZERO_PREFIX keys. Same standing as `0x`/`0b` above.
    if body:match('^0[oO]') then return 8 end
    if OCTAL_ZERO_PREFIX[nodetype] and body:match('^0[0-7]+$') then return 8 end
    return nil
end

--- A numeric literal's VALUE and BASE from its source text. Value is NIL when it
--- cannot be read FAITHFULLY; base is nil for decimal.
---   `1_000` / `1'000`  digit separators — java, rust, python, js, c#, c++14
---   `5L` `1.5f` `10UL` a trailing TYPE SUFFIX — java, c, c++, rust
--- ⚠ NIL VALUE IS LOAD-BEARING: the caller mints NO literal at all when this
--- returns nil, because `eval` answers `true, e.v` for a lit — so a valueless
--- numeric literal would claim it EVALUATED TO NIL rather than that it is
--- unknown. A wrong value is worse than an honest `?`.
---
--- ★★ RAW `tonumber` FIRST, AND THE SUFFIX STRIP IS BASE-AWARE. `f`, `d`, `a`-`e`
--- ARE HEX DIGITS: stripping `[fFdD]+$` from `0x1f` leaves `0x1` and reads ONE
--- where the source says THIRTY-ONE. A confident wrong value that looks
--- complete is the exact failure this whole arc has been about, so only
--- `[uUlL]` — which are never hex digits — come off a radix-prefixed body.
--- rust writes the TYPE into the literal: `1u32`, `2.0f64`, `7usize`.
--- ⚠ AND `f` IS A HEX DIGIT, so the strip is BASE-AWARE for the same reason the
--- java/C one is: `0x1f64` is hex 8036, and treating its trailing `f64` as a
--- suffix would read ONE. On a hex body only `i`/`u` may introduce a suffix —
--- neither is a hex digit — while `f` may on a decimal one. The width is checked
--- against rust's real set rather than `%d+`, so nothing else can look like one.
local RUST_WIDTH = { ['8'] = true, ['16'] = true, ['32'] = true,
    ['64'] = true, ['128'] = true }
local RUST_SUFFIXED = { integer_literal = true, float_literal = true }
local function strip_rust_suffix(body, base)
    local letters = (base == 16) and '[iu]' or '[iuf]'
    local head, digits = body:match('^(.-)' .. letters .. '(%d+)$')
    if head and RUST_WIDTH[digits] then return head end
    local h = body:match('^(.-)[iu]size$')
    return h or body
end

local function num_value(raw, nodetype)
    local nosep = raw:gsub("[_']", '')
    local base = num_base(nosep, nodetype)
    if RUST_SUFFIXED[nodetype] then nosep = strip_rust_suffix(nosep, base) end
    -- the answer every currently-working literal already gives, unchanged
    if base ~= 8 and base ~= 2 then
        local v = tonumber(raw)
        if v then return v, base end
    end
    if base == 16 then
        local body = nosep:gsub('^0[xX]', '')
        if body:match('[pP]') then return tonumber(nosep), 16 end -- hex FLOAT
        return tonumber((body:gsub('[uUlL]+$', '')), 16), 16
    end
    if base == 2 then
        return tonumber((nosep:gsub('^0[bB]', ''):gsub('[uUlL]+$', '')), 2), 2
    end
    if base == 8 then
        -- ⚠ BOTH SPELLINGS. This stripped a bare leading `0` only — written for
        -- C, which has no other form — and go/rust/python's `0o755` then reached
        -- `tonumber('o755', 8)` = NIL, so the literal silently stayed `?`. Caught
        -- by parsing one snippet per form rather than by trusting the base
        -- lookup, which was answering 8 perfectly well the whole time.
        return tonumber((nosep:gsub('^0[oO]?', ''):gsub('[uUlL]+$', '')), 8), 8
    end
    local v = tonumber(nosep)
    if v then return v, nil end
    return tonumber((nosep:gsub('[a-zA-Z]+$', ''))), nil
end

-- literal node types (Lua-first; the shared cross-language names). A per-language
-- harvest can extend these — anything unlisted falls to the `?` honest-unknown path.
local LIT = { number = 'num', integer = 'num', float = 'num', string = 'str',
    string_literal = 'str', true_ = 'bool', ['true'] = 'bool', ['false'] = 'bool',
    boolean = 'bool', ['nil'] = 'nil', null = 'nil',
    -- ── java (CART-0224 step 3, group 1). VERIFIED BY PARSING, one snippet per
    -- name, before any of them was written down. None of these names is used by
    -- another of the 17 loaded grammars, so they are added bare rather than
    -- vetoed (the `attribute` collision above is what that check is for).
    -- `string_literal`, `true` and `false` were already here and java reuses
    -- them exactly.
    decimal_integer_literal = 'num', hex_integer_literal = 'num',
    decimal_floating_point_literal = 'num', hex_floating_point_literal = 'num',
    character_literal = 'str', null_literal = 'nil',
    -- admitted once the base could be PRESERVED rather than guessed: their node
    -- type names it outright, so no text is sniffed (RADIX_BY_NODE)
    octal_integer_literal = 'num', binary_integer_literal = 'num',
    -- ── C / C++ (CART-0742). `nullptr` parses as `null` and `true`/`false` as
    -- themselves, all three already above. ⚠ AND `number_literal` IS ONE NODE
    -- TYPE FOR EVERY BASE — decimal, hex, OCTAL, binary, float — so the java
    -- trick of excluding octal by node type is not available here. The base is
    -- decided from the TEXT instead; see num_value and OCTAL_ZERO_PREFIX.
    number_literal = 'num', char_literal = 'str',
    -- ── go (CART-0745). `true`/`false`/`nil` are their own node types and were
    -- already covered by the shared names above, so only these are new.
    int_literal = 'num', rune_literal = 'str',
    interpreted_string_literal = 'str',
    -- ⚠ `imaginary_literal` IS DELIBERATELY ABSENT. `1i` is a COMPLEX number and
    -- the IR has no complex value, so the honest reading is `?`. Admitting it
    -- would reach the decimal fallback, which strips a trailing letter and would
    -- mint `{v = 1}` for `1i` — a real number where the source says an imaginary
    -- one, and a value `eval` and const-fold would then propagate.
    -- ── rust (CART-0745). `string_literal`, `char_literal` and `float_literal`
    -- are shared with the names above and mean the same thing.
    integer_literal = 'num', boolean_literal = 'bool',
    -- ── go + rust, one meaning
    float_literal = 'num',
    -- ── go, rust AND c++ all spell an escape-free string this way, and all three
    -- mean the same: a string whose body is text. Verified against the three
    -- symbol tables before admitting it (CART-0744's rule).
    raw_string_literal = 'str',
    -- ⚠ THE NOTE BELOW IS KEPT AND ITS EXAMPLES ARE NOW STALE — READ IT AS THE
    -- RULE, NOT AS A LIST. It said java's `octal_integer_literal` and
    -- `binary_integer_literal` were absent; b7afe5a ADMITTED BOTH once
    -- `num_base` could preserve the base, and they sit eleven lines above. The
    -- REASONING is exactly why this file can now carry go's `int_literal` and
    -- rust's `integer_literal` separately, so it earns its keep:
    --
    -- the reason is a measured wrong ANSWER rather than a missing one. Java's
    -- `010` is EIGHT; Lua's `tonumber('010')` is TEN. Mapping such a name here
    -- WITHOUT a radix-correct parse would mint `{k='lit', v=10}` — a confident,
    -- wrong constant feeding eval, const-fold and optimize, which APPLIES
    -- rewrites. INCOMPLETE MAPS UNDER-REPORT; COLLIDING MAPS FABRICATE — and so
    -- does a map that reads a value in the wrong base.
}
local NAME = { identifier = true, name = true,
    var = true } -- erlang's variable (CART-0957); `var` is a node type in no other loaded grammar
-- THE PARTS OF A STRING THAT CARRY NO EXPRESSION. Everything else nested in a string node
-- is one — see the interpolation note in build_core. Named per grammar because these are
-- the pieces themselves, not a list of the languages that interpolate:
--   string_content / string_fragment   the text between the quotes (bash, lua, js, python)
--   escape_sequence                    \n and friends
--   string_start / string_end          python's f-string delimiters, which are NAMED
--- The node types that ARE a name in some grammar — what a binder binds when it names no
--- `child` container. `variable_name` is bash's and php's; `identifier` everyone else's.
local NAMEISH = { identifier = true, name = true, variable_name = true,
    word = false }  -- bash's `word` is an ARGUMENT, never a binding: `local -i` is a flag

--- A language's declared binder node types, memoised. The spec is the single owner of
--- "what binds a name here" and it already declares them for the locality pass; expr
--- reading the same declaration is what stops this being a second, drifting copy.
local binder_cache = {}
local function binder_nodes(lang)
    if not lang then return nil end
    local hit = binder_cache[lang]
    if hit ~= nil then return hit or nil end
    local ok, ts = pcall(require, 'cartograph.providers.treesitter')
    local set = false
    if ok and ts.spec and ts.spec[lang] and ts.spec[lang].binders then
        set = {}
        for _, b in ipairs(ts.spec[lang].binders) do
            -- ⚠ `defs` IS OPT-IN AND MEASURED, NOT INFERRED FROM `binders`. A binder's
            -- names being pure DEFS is a claim about what du counts in THIS language, and
            -- du does not agree across them: bash's `local i len` puts both in `def`,
            -- while lua's `for i = 1, n` puts `i` in `use`. Applying it to every declared
            -- binder took the self corpus from 1961 disagreements to 2967 —
            -- missing:for_numeric_clause 0 -> 504 — trading one language's fix for
            -- another's regression. So a spec opts in per binder, and the number that
            -- justifies it is in that spec's comment.
            -- (where the names hang: only the `field` child when one is declared, and inside a `child` LIST
            -- container — go's `for k, v := range m` holds them in an expression_list, CART-1896)
            if b.node and b.defs then set[b.node] = { field = b.field, child = b.child } end
        end
    end
    binder_cache[lang] = set
    return set or nil
end

local STRING_INERT = { string_content = true, string_fragment = true,
    escape_sequence = true, string_start = true, string_end = true,
    raw_string_content = true,
    character = true,   -- the sole child of a C/C++ `char_literal`: text, not an
                        -- expression, so `'c'` is a literal and not an interpolation
    -- go names its string bodies after the string (CART-0745), and C++'s raw
    -- string carries its own `R"delim(` marker as a child. Both are TEXT; without
    -- them the enclosing literal reads as an INTERPOLATION and every one of these
    -- strings stays `?`.
    interpreted_string_literal_content = true,   -- go
    raw_string_literal_content = true,           -- go
    raw_string_delimiter = true }                -- c++
-- LANGUAGE COVERAGE IS PARTIAL, AND JAVA IS ESSENTIALLY UNMODELLED. Measured
-- 2026-07-26 on 200 java functions from the elasticsearch libs corpus: 766 rows
-- carrying expressions, 2074 OPAQUE (`?`) nodes, ZERO field nodes, zero dotted
-- reads — and optimize found 0 hoists and 0 CSE across 120 methods. The
-- expression-based analyzers (optimize's LICM/CSE, narrow, untangle, exprlint) are
-- therefore blind on Java, not because Java lacks opportunities but because an
-- opaque node has an opaque key: no two expressions compare equal and no purity
-- gate passes.
--
-- THE GAP IS BROAD, NOT ONE ENTRY. Top opaque node types: argument_list 532,
-- method_invocation 501 (java's CALL, absent from the CALL table below),
-- expression_statement 301, decimal_integer_literal 98, line_comment 62,
-- type_identifier 52, assignment_expression 45, object_creation_expression 31,
-- null_literal 29, array_access 21. Calls, literals, assignment, allocation and
-- indexing are all unmodelled.
--
-- ADDING `field_access` ALONE WAS TRIED AND REVERTED, deliberately. It did what it
-- said (opaque 2074 -> 1966, 108 field nodes, 91 dotted reads) but unblocked
-- nothing — optimize stayed at 0/0, since the surrounding method_invocation nodes
-- remain opaque. That is the reason it was reverted: no analyzer got more capable.
--
-- IT ALSO DOUBLED greenspun's registry-audit findings 6 -> 12, and THAT HALF WAS
-- MISREAD as a second reason. registry-audit is `disposition = 'suggestive'`
-- (lint.lua) — a proposal, not a verdict — so finding more when a language's
-- expressions first become visible is EXPECTED, and java is full of genuine handler
-- maps and listener registries. Whoever measured it judged the 12 "all spurious"
-- (`assertRectangleResult`, `setBucket`, `getRank` reported as registries); that may
-- well be right, but it is a NOISE observation to be resolved by a user-supplied
-- template ([[greenspun-is-suggestive]]), not evidence of unsoundness. Do NOT cite it
-- as a canary for a grammar change.
--
-- THE ACTUAL CANARY for this work is the purity/allocation semantics below, because
-- those feed rewrites that get APPLIED.
--
-- SO JAVA COVERAGE IS A PROJECT, not a one-word change, and it carries SEMANTIC
-- risk rather than merely structural: method_invocation decides is_pure,
-- object_creation_expression decides allocates, and optimize can APPLY rewrites. A
-- wrong entry there proposes an UNSOUND edit rather than a missing one. Whoever
-- takes it should add the entries together, with the purity/allocation semantics
-- checked, and re-measure registry-audit as the canary.
-- FIELD / INDEX node names, per language, VERIFIED BY PARSING (CART-0224). The IR
-- was effectively a LUA IR with partial JS: measured `?` share was 5.4% on our own
-- tree but ~40% on php and ~38% on python, and php had ZERO `field` nodes while
-- python had zero `field` AND zero `index` — their node names simply were not here.
-- Each addition below was confirmed by parsing a snippet and reading the grammar's own
-- child list, not from memory:
--   php    member_access_expression  "$a->b"    operands: variable_name , name
--   python attribute                 "a.b"      operands: identifier , identifier
--   python subscript                 "a[1]"     operands: identifier , integer
--   go     selector_expression       "a.b"      operands: identifier , field_identifier
-- All four are base-first / selector-second with exactly two named children, which is
-- what the FIELD and INDEX branches below assume, and all four NEST correctly (`a.b.c`
-- has the inner `a.b` node as its base) so a chain still forms for expr.dotted.
-- php's base is `variable_name`, which line ~210 already unwraps.
--
-- DELIBERATELY NOT ADDED: php's `member_call_expression` ($a->b(1)). That is a CALL
-- form, and CALL decides is_pure / allocates and feeds rewrites optimize can APPLY, so
-- it needs the callee-position and method-flag semantics checked together — the same
-- care the java note below demands, and the same reason `field_access` alone was
-- reverted there. A read-position addition cannot propose an unsound edit; a call-form
-- one can.
local FIELD = { dot_index_expression = true, field_expression = true,
    member_expression = true,
    member_access_expression = true,  -- php   $a->b
    attribute = true,                 -- python a.b — AND lua 5.4 `<const>`, see COLLIDE
    selector_expression = true,       -- go    a.b
    field_access = true }             -- java  o.f / this.f (CART-0224 group 2)

-- ── WHERE A NODE NAME MEANS TWO THINGS (CART-0234) ────────────────────────────────
-- These maps are keyed on the tree-sitter node TYPE and shared by every language, which
-- is only safe while no two grammars reuse a name for a different construct. MEASURED
-- FALSE: `attribute` is python's `a.b` AND lua 5.4's variable attribute (`local x
-- <const>`). A shared map keyed on a bare node type is a collision waiting for the next
-- grammar (TSGAP-0004), so a collision gets named here rather than being resolved by
-- luck.
--
-- A VETO, not a per-language rebuild of every map: the global tables stay the fast path
-- and only a MEASURED collision carries an entry. `lang` is nil on the `expr.build`
-- entry point (the transliterator, tests), and a nil lang vetoes nothing — the shape
-- check above is what protects that path, which is why containment had to be part of
-- this fix rather than an alternative to it.
-- The set lives in the SPEC (`spec.binding_modifiers`), which is the per-language home and
-- is also what flow.lua's du reads — one declared fact, two consumers, so the two sides of
-- the expr self-gate cannot drift apart again the way they did here.
-- LAZY on purpose: `spec` is required further down this file (module load order), so a
-- direct reference here would read a nil GLOBAL and silently disable both consumers — the
-- absence-as-falseness failure this very ticket is about.
local specs
local function modset(lang)
    if not lang then return nil end
    specs = specs or require('cartograph.providers.treesitter').spec
    local s = specs and specs[lang]
    return s and s.binding_modifiers or nil
end
local function VETO(lang, t)
    local m = modset(lang)
    return m ~= nil and m[t] == true
end
-- DESTRUCTURING/IMPORT BINDERS (CART-0358) — the same declared fact du reads, reached the
-- same LAZY way and for the same reason as `modset` above: `spec` is required further down
-- this file, so a direct reference here compiles to a nil GLOBAL and silently disables the
-- consumer. Returns (binder_fields, leaf-ids) so a caller gets both halves of the rule or
-- neither.
local function binderset(lang)
    if not lang then return nil end
    specs = specs or require('cartograph.providers.treesitter').spec
    local s = specs and specs[lang]
    if not (s and s.binder_fields) then return nil end
    return s.binder_fields, require('cartograph.flow').leaf_ids(s.df_ids), s.binder_paren
end

-- A declaration modifier standing in an assignment TARGET list. It binds nothing, reads
-- nothing, and the def side already reports the name it modifies — so it is not an
-- expression and must not enter the row at all.
--
-- THE VETO ALONE WOULD NOT HAVE BEEN ENOUGH: it routes `attribute` to `?`, and `?`
-- deliberately keeps its children so a name can never be hidden — so the identifier
-- `const` would still be a kid and expr.reads would still report a read of it. MEASURED on
-- desynced: 7 phantom fields and 7 fabricated `const` reads before, 0 and 0 after, with
-- the `?` census unchanged at 4582 (the modifier leaves the row entirely rather than
-- becoming an honest-unknown). The ticket's "23 fabricated reads" counted 16 legitimate
-- reads of a real field named `close` alongside them — there was only ever ONE leak path,
-- not two.
local function is_modifier(lang, node)
    local m = modset(lang)
    return m ~= nil and m[node:type()] == true
end
local INDEX = { bracket_index_expression = true, subscript_expression = true,
    index_expression = true,
    subscript = true,                 -- python a[1] (a[1:2] keeps `?` for the slice)
    array_access = true }             -- java  a[0] (CART-0224 group 2)
-- ── CART-0224 group 2, and why these two are added BARE ───────────────────────
-- Both arms above assume BASE-FIRST / SELECTOR-SECOND with exactly two named
-- children, and reading `o[2]` without checking it exists is what turned lua's
-- `local x <const>` into a read of a variable called `const`. So the assumption
-- was VERIFIED BY PARSING on every java form that reaches these nodes, not on
-- the simple one:
--     this.f · o.f · o.f.g (base is itself a field_access) · Outer.this ·
--     ((Outer) o).f (a parenthesized base) · a[0] · g[1][2] (chained)
-- All seven yield exactly two named operands, base first. `Outer.this` puts
-- `this` in SELECTOR position, where sel_is_id correctly answers false.
-- Neither name is used by another of the 17 grammars, so no VETO entry is
-- needed — checked across every spec module rather than assumed.
--
-- ★ THE CALLEE IS A DIFFERENT PROBLEM AND IS NOT SOLVED THIS WAY. java's
-- `method_invocation` is [object?, name, argument_list], so the FIRST NAMED
-- CHILD is the RECEIVER, not the callee — `call_parts` would read `o.g(1)` as
-- `o(g, 1)`, a call that does not exist. That is group 3, and it reads the
-- spec's declared `call_positions` instead of child order.
local METHOD = { method_index_expression = true }
local CALL = { function_call = true, call_expression = true, call = true,
    function_call_expression = true,
    -- CART-0224 group 3. ★ THESE THREE CANNOT USE THE CHILD-ORDER CALLEE and
    -- that is why they were absent rather than forgotten. `call_parts` takes the
    -- FIRST NAMED CHILD as the callee, which is right for `f(x)` and wrong for
    -- every receiver-qualified call: java's `o.g(1)` parses as
    -- [object, name, argument_list], so the callee would be `o` and `g` would
    -- become an ARGUMENT — the IR would assert a call `o(g, 1)` THAT DOES NOT
    -- EXIST IN THE SOURCE. A missing entry under-reports; that one fabricates.
    -- They are admitted together with the spec-declared shape below.
    method_invocation = true,        -- java  o.g(1) / g(1) / super.g(1)
    member_call_expression = true,   -- php   $o->m(2)
    scoped_call_expression = true }  -- php   C::s(3)
-- FILE INCLUSION SPELLED AS A KEYWORD, NOT A CALL (CART-0947). php's four
-- inclusion forms are dedicated grammar nodes, so they matched nothing above and
-- harvested as the opaque `k = '?'` -- no IR analysis could see a php file
-- inclusion at all, and a wrapper search over the IR found 0 wrappers in the
-- corpus that has two (core.php:278, plugin_api.php:989).
--
-- ★★★ THE DISCRIMINATOR IS THE ARGUMENT, NOT THE SPELLING, and it is why this
-- table is php-only rather than a general "inclusion" arm. Measured across
-- corpora (probe, both populations), inclusion is opaque in EVERY keyword-form
-- language, and by a much larger margin than php:
--     go    import_spec 5703 · import_declaration 829 · import_spec_list 795
--     cpp   preproc_include 3464
--     py    import_from_statement 1417 · import_statement 161 · aliased_import 158
--     rust  use_declaration 298 · use_list 297 · use_wildcard 26
--     php   require_once_expression 35 · include_once_expression 1
--     ruby  NONE -- `require 'x'` is a method call and was always modelled
-- ⚠ AND THEY SHOULD STAY OPAQUE. go's `import_spec`, cpp's `#include`, python's
-- `import a.b` and rust's `use` take a STATIC PATH by grammar: there is no
-- expression to model, the import_query already captures them as import EDGES,
-- and minting IR nodes for them would add structure carrying no information.
-- php's `require_once( $dir . $f )` takes an ARBITRARY EXPRESSION -- that is the
-- whole difference, and it is the only keyword-form inclusion measured that has
-- one. A language that grows a dynamic-import EXPRESSION belongs here; one whose
-- inclusion names a literal path does not. (Dynamic forms that are already CALLS
-- -- js `import()`, python `__import__`/`importlib.import_module` -- need no
-- entry: they were modelled the day CALL was.)
--
-- ⚠⚠ THE CALLEE IS SYNTHETIC AND ITS SPAN IS THE KEYWORD'S, NOT THE NODE'S. A
-- span is a SUBSTITUTION SITE (CART-0940): clones.render and cloneextract
-- rewrite the range a hole reports, so giving the synthetic callee the whole
-- statement's range would let a rewrite replace the statement. The keyword is an
-- anonymous child whose own `:type()` IS its text, so it supplies both.
local INCLUDE = { require_expression = true, require_once_expression = true,
    include_expression = true, include_once_expression = true }

-- BINARY operator nodes. `comparison_operator`/`boolean_operator` are PYTHON's
-- spellings, and their absence is why every purity-gated analyzer was dead there:
-- `x > 1` fell to the honest-unknown `?` path, and `is_pure` correctly refuses an
-- unknown, so narrow / exprlint / optimize all declined python conditions without
-- ever saying they could not read them (CART-0314).
-- ★ `comparison_operator` IS N-ARY. Python chains: `1 < x < 9` has THREE operands,
-- and the 2-operand model below would silently drop the third — a vanished read,
-- which is the one thing the closed schema exists to prevent. The build guard sends
-- any arity but 2 to `?`, whose `kids` keep every sub-expression, so a chain stays
-- honest rather than becoming wrong. (`not x` is `not_operator`, a separate UN
-- entry that is deliberately still unmodelled — it reads as `?`.)
local BIN = { binary_expression = true, binary_operation = true,
    comparison_operator = true, boolean_operator = true }
local UN = { unary_expression = true, unary_operation = true }
-- CONSTRUCTOR / AGGREGATE-LITERAL nodes = the ALLOCATION marker (CART-0357). VERIFIED
-- per language by parsing a snippet and asking which node is the PARENT of a PAIR-set
-- node — the same discipline, and the same question, as the PAIR table below.
--   lua           table_constructor          javascript/typescript/tsx  object, array
--   python        dictionary, list, set      ruby                       hash, array
--   php           array_creation_expression  rust    field_initializer_list, array_expression
--   haskell       record   (the record UPDATE `r { a = 2 }` — an expression)
--
-- ★ THE FAILURE IS ASYMMETRIC HERE, WHICH IS WHY THIS SET MAY BE GENEROUS AND THE PAIR
-- SET BELOW MUST NOT BE. A MISSING entry makes allocates() answer FALSE for a fresh
-- object — and false is a positive claim, not an honest unknown — so optimize's
-- `not allocates(r)` guard opens and LICM certifies hoisting an allocation out of a
-- loop, which is semantics-changing. That is exactly what shipped for every non-Lua
-- language until this list existed. An EXTRA entry only makes allocates() over-report,
-- which refuses a legal rewrite: lossy, never wrong. So an immutable python `tuple` or
-- a stack-allocated rust `[1,2]` belongs here even though hoisting it would have been
-- safe — the cost of including them is a declined optimisation, and the cost of
-- omitting them is a broken program.
--
-- ★ DELIBERATELY ABSENT, each verified and each for a reason:
--   haskell `fields` / odin `struct_declaration` — these hold PAIR-set nodes but they are
--     TYPE DECLARATIONS (`data R = R { a :: Int }`), not values. Nothing is allocated by
--     writing one, and calling a declaration an allocation is a lie in the other direction.
--   go `literal_value > keyed_element` and cpp `initializer_list > initializer_pair` —
--     these DO reproduce now (the PAIR note below says they did not), but their pair nodes
--     are not in PAIR, so adding the container alone buys nothing. Add both together, with
--     a parse check, and decide the identity question first: a go struct literal and a C++
--     aggregate init are VALUES, whereas a go map/slice literal is a fresh object.
--   zig / java — no pair node reproduces (zig has struct_initializer / initializer_list,
--     java array_initializer). Consistent with the PAIR note. Unverified stays out.
local TABLE = { table_constructor = true, table = true,
    object = true, array = true,                      -- javascript / typescript / tsx
    dictionary = true, list = true, set = true, tuple = true,  -- python
    hash = true,                                      -- ruby (array shared with js)
    array_creation_expression = true,                 -- php
    field_initializer_list = true, array_expression = true,    -- rust
    record = true,                                    -- haskell record UPDATE
    -- ★ `new T(...)` — java AND php, VERIFIED BY PARSING in both grammars,
    -- which spell it the same and mean the same (CART-0224 group 3). It lands
    -- in the ALLOCATION set rather than in CALL because the safety question is
    -- allocation, not dispatch: `allocates()` answering FALSE for a fresh
    -- object is a POSITIVE CLAIM, not an honest unknown, and it opens
    -- optimize's `not allocates(r)` guard so LICM certifies hoisting an
    -- allocation out of a loop. That was the state for java until now: every
    -- `new` read as non-allocating. The constructor's ARGUMENTS ride as kids,
    -- so the read-set stays faithful, and `is_pure` is false either way.
    -- (java's `array_creation_expression` — `new int[4]` — is covered by the
    -- php entry above: same name, different construct, same allocation
    -- semantics, which is the only thing this set claims.)
    object_creation_expression = true }
-- ★★ AN ALLOCATION CLAIM, NOT A WALK CLAIM (CART-0928). These five name node types
-- whose evaluation CREATES A FRESH IDENTITY — which is why `is_pure` refuses them and
-- `allocates` answers yes. It is NOT the walk boundary: that is `FNSTOP_OF` below, which
-- the language owns and can withdraw from. Until CART-0928 this table was ORed in FRONT
-- of that one, so it silently answered both questions and the withdrawal could not take.
-- ⚠ THE TWO SETS COINCIDE ON ALL 18 SHIPPED SPECS, so every closure today is both, and
-- the branch that handles "allocation, not boundary" is exercised only by the tests.
local ALLOCFN = { function_definition = true, function_declaration = true,
    anonymous_function = true, arrow_function = true, lambda_expression = true }
-- ★ THE ONE OWNER OF "WHAT IS A REGION / CLAUSE / ATTACHED BLOCK IN THIS LANGUAGE" is
-- flow.classes, and this module used to keep its own base-only copy (see the BODY/CLAUSE
-- tables further down, and the ★ note beside them for what that cost on ruby). Memoised per
-- language because build_core consults it per node. Lazy requires: expr is loaded from both
-- flow's callers and treesitter, so a module-level require here would close a cycle.
local CLS_OF = setmetatable({}, { __index = function (t, lang)
    local c = require('cartograph.flow').classes(
        require('cartograph.providers.treesitter').spec[lang] or {})
    rawset(t, lang, c)
    return c
end })
-- ★ THE NESTED-FUNCTION STOP, THE SAME ONE du USES, for the same reason (CART-0395).
-- ★★ AND SINCE CART-0928 IT IS THE *SOLE* OWNER OF THE BOUNDARY QUESTION whenever the
-- language is known — the relationship below inverted. ALLOCFN no longer supplements this
-- set; it answers a different question (is the VALUE an allocation) and is consulted for
-- the boundary only when there is no language to ask.
-- ALLOCFN above is a five-name base list, so a nested body spelled anything else was walked
-- straight into by the `?` honest-unknown path — and its names counted as reads of the
-- enclosing row. MEASURED on elasticsearch/libs: a `return new Runnable() { @Override public
-- void run() {…} }` made its `return` row read `Override, closeInternal, onClose, run,
-- toString`, none of which du sees, because du stops at `method_declaration`. That is the
-- bulk of a 1076-instance class. Reading the stop from `ts.flow_stop(lang)` makes the two
-- sides agree BY CONSTRUCTION rather than by two lists happening to match — which is exactly
-- the drift CART-0308 found between flow's FN set and this module's copy of it.
local FNSTOP_OF = setmetatable({}, { __index = function (t, lang)
    local s = require('cartograph.providers.treesitter').flow_stop(lang)
    rawset(t, lang, s)
    return s
end })
-- A TRUE VARARG IS A KID-LESS LEAF — lua's `...`, which names nothing. js's
-- `spread_element` shares the SPELLING and not the semantics: `{...base}` / `[...xs]` /
-- `f(...args)` all carry an OPERAND that is READ, and mapping them here made every one of
-- those reads vanish while du counted them (CART-0422).
-- ★ A LUA-SHAPED ASSUMPTION INSIDE A LANGUAGE-AGNOSTIC IR, which is CART-0402's shape
-- exactly one construct over: the kind was right for the language it was written against
-- and silently wrong for every other. So `spread_element` is a vararg ONLY when it has no
-- operand — which in js it never does, and the test costs nothing where it does.
local VARARG = { vararg_expression = true, vararg = true, spread_element = true }
-- KEY-VALUE PAIRS inside a constructor (CART-0220). VERIFIED per language by
-- parsing a snippet and reading the grammar's own node names — not guessed:
--   lua           `field`   in table_constructor   (name/value field accessors)
--   javascript    `pair`    in object
--   typescript    `pair`    in object
--   python        `pair`    in dictionary
--   ruby          `pair`    in hash (and in keyword arguments, which is the same shape)
--   php           `array_element_initializer` in array_creation_expression
--   rust          `field_initializer` in field_initializer_list
--   haskell       `field_update` in record
-- DELIBERATELY ABSENT, each for a reason:
--   zig — its `.key = 1` parses as `assignment_expression`, a node used for ordinary
--     assignment everywhere else. Adding it would re-kind every assignment in the
--     language, which is the "a wrong entry proposes an unsound edit" hazard the java
--     note above describes.
--   go / c / cpp / odin — their pair nodes (`keyed_element`, `initializer_pair`, …)
--     did not reproduce in the verification snippets, so they are unverified. Add one
--     only with its own parse check; an unverified name is a silent no-op, and a
--     WRONG one is worse.
local PAIR = { field = true, pair = true, array_element_initializer = true,
    field_initializer = true, field_update = true }
-- ── A TYPE IN EXPRESSION POSITION (CART-0742) ────────────────────────────────
-- Types appear where an expression is expected — `new Foo()`, `(String) o`,
-- `new int[n]`, `Vec::<i32>` — and every one of them fell to `?`. Measured on
-- elasticsearch/libs it was the LARGEST remaining unread population: 1196
-- type_identifier + 833 integral_type + 435 type_descriptor + 415
-- floating_point_type, ~3500 divergences the census could not name.
--
-- ★ THE READ SET IS UNCHANGED BY CONSTRUCTION, and that is the whole safety
-- argument. `?type_identifier` carries NO kids and contributes NO name today —
-- java declares no `df_ids`, so du's leaf set is {identifier, name} and a
-- `type_identifier` is not a read on EITHER side. A `type` node that also
-- contributes no read keeps both sides agreeing, so the names≡use∪rmw self-gate
-- cannot move. Promoting types to reads is a different question, and a much
-- bigger one — [[cartograph-types-as-values]] is where it belongs.
--
-- ★ AND `prim` IS A POSITIVE FACT, NOT A GAP. `int` is a KEYWORD: it names
-- nothing, and saying so is different from failing to read it. `Inst.Ref` in
-- zig is the opposite case and needs no entry here at all — zig spells its
-- types as ordinary `identifier`s, which is exactly why "a type is a value"
-- already works there. NONE of the names below appears in the zig grammar.
--
-- COMPOUNDS GET `n=nil` AND KEEP THEIR KIDS. `generic_type` is not named
-- "List<String>"; its base `type_identifier` becomes a nested type node named
-- "List" and its arguments become nested type nodes of their own, so a consumer
-- composes the full name instead of parsing a string. Kids are built from EVERY
-- named child, exactly as the `?` path did, so no walker sees fewer names.
local TYPE = { type_identifier = true,        -- c, c++, go, java, rust
    integral_type = true, floating_point_type = true,   -- java
    boolean_type = true, void_type = true,              -- java
    generic_type = true, array_type = true,             -- java, rust
    type_descriptor = true,                             -- c, c++
    scoped_type_identifier = true }                     -- java  a.b.C
--- ...of which these NAME something: the node's own text IS the type's name.
local TYPE_NAMED = { type_identifier = true }
--- ...and these are KEYWORDS, which name nothing — a fact, not a failure.
local TYPE_PRIM = { integral_type = true, floating_point_type = true,
    boolean_type = true, void_type = true }

local PAREN = { parenthesized_expression = true }
local UNWRAP = { expression_list = true, variable_list = true }

-- STATEMENT WRAPPERS: a grammar that makes an assignment an EXPRESSION needs a
-- statement node around it, and every one of them spells it
-- `expression_statement`. TEN of the sixteen roster grammars declare it — java,
-- php, c, c++, js, ts, python, go, rust, zig — which is not a guess: it is
-- `vim.treesitter.language.inspect(lang).symbols`, the grammar's own symbol
-- table, asked of all sixteen (CART-0744). CART-0742 said "eight" from a corpus
-- SAMPLE and undercounted by two; a sample can only report the languages whose
-- corpora happen to contain the node.
--
-- ★★ IT IS A SEPARATE TABLE FROM `UNWRAP` ON PURPOSE. `list_children` reads
-- UNWRAP to mean "these children ARE the operands of the row" — true of an
-- `expression_list`, false of a statement, whose sole child is the whole
-- expression rather than one of several. Two meanings, two tables; putting
-- `expression_statement` in UNWRAP would silently widen `list_children` too.
--
-- ★ AND IT IS ONE TABLE FOR BOTH USES. `harvest_row` reads it to split a
-- wrapped PLAIN assignment into lhs/rhs (CART-0314); `build_core` reads it to
-- unwrap the wrapper when the row falls through to the whole-node-is-a-value
-- default (CART-0742). Two questions, one grammar fact — a second table would
-- be one more place to forget a language.
local STMT_WRAP = { expression_statement = true }

-- SOLE WRAPPERS: a node the GRAMMAR needs and the LANGUAGE does not have — it
-- exists only to hold one expression, and it means nothing itself (CART-0744).
-- Measured as the largest unread node types left after CART-0742, and each is
-- BIGGER on its own corpus than `expression_statement` was: php `argument` 2741,
-- C++ `subscript_argument_list` 1358, `condition_clause` 941 (+92 on C).
--
-- ★★ 100%-SINGLE-KID IS A CANDIDATE FILTER, NOT A VERDICT, and that is why this
-- table is short. Four other node types are ALSO 100% single-kid and are NOT
-- here: php `unary_op_expression` and C++ `update_expression` are OPERATORS —
-- unwrapping `i++` to `i` would claim the expression's value is the variable's
-- AND SILENTLY DELETE A WRITE — while go's `var_declaration` is a ROW and
-- belongs to harvest_row. The split is by MEANING; the measurement only says
-- which nodes are cheap to decide.
--
-- ★ EVERY HAZARD IS HANDLED BY THE SOLE-CHILD RULE ITSELF, verified by parsing
-- one snippet per case before any of these was written down:
--   php  `f(x: 1)`            -> 2 named kids (name + value)   REFUSED, correctly
--   php  `f(...$xs)`          -> 1 kid, a `variadic_unpacking` node that SURVIVES
--   c++  `if (auto p = f(); p)` -> 2 named kids (init + value) REFUSED, correctly
-- so the named argument keeps its name and the init-statement condition keeps
-- its initialiser, without either needing a rule of its own.
--
-- ⚠ THIS IS A THIRD TABLE AND NOT A MERGE, because each of the three has a
-- SECOND reader that the others must not reach: UNWRAP is read by
-- `list_children` (its children ARE the row's operands), STMT_WRAP by
-- `harvest_row` (to split a wrapped assignment), and this one by `build_core`
-- alone. Merging them would have `harvest_row` hunting for an assignment inside
-- a php argument.
-- ★★ AND NO NAME HERE COLLIDES, WHICH IS CHECKED AND NOT ASSUMED. A node name
-- means whatever ITS grammar says, so admitting one by name is only safe if no
-- other grammar in the roster uses it for something else — the hazard the
-- `attribute` collision (CART-0611) was. Asked of all sixteen symbol tables:
-- `argument` is php ALONE, `condition_clause` and `subscript_argument_list` are
-- C++ ALONE (the C grammar has NEITHER — the 92 `condition_clause` measured on
-- the `cpp` corpus are its .cc files). tests/expr_spec.lua fences it, so a
-- grammar update that introduces a collision fails the suite instead of
-- silently unwrapping something that means something else.
local SOLE_WRAP = { argument = true,                    -- php ONLY
    subscript_argument_list = true,                     -- c++ ONLY (a[i], a[i,j])
    condition_clause = true }                           -- c++ ONLY (if/while head)

-- ── the recursive harvest: a TS node → a schema expr ─────────────────────────
local build, build_core

-- OPERAND nodes = named, non-COMMENT children. Comments are named children, so a
-- `--` between operands of a multi-line expression would otherwise shift
local ASSIGN = { assignment_statement = true, assignment = true,
    assignment_expression = true, augmented_assignment_expression = true,
    variable_assignment = true,
    short_var_declaration = true } -- go `x, y := a, b`: {left, right}, the targets written (CART-1896)
-- ASSIGN minus the augmented forms — the ones whose target is written and NOT read.
-- Ruby's `operator_assignment` is in neither table: ruby `x += 1` is unmodelled
-- today, and widening that here would be a separate change with its own measurement
-- (CART-0316).
local PLAIN_ASSIGN = { assignment_statement = true, assignment = true,
    assignment_expression = true, variable_assignment = true, short_var_declaration = true,
    -- go's select-arm receive `v, ok := <-ch` / `w = <-ch` (CART-2261): its label is BUILT as an assignment — the
    -- target written, the channel read — which is all a case label needs (flow's du defines the same targets)
    receive_statement = true }
local compound_tok -- (defined beside assign_sides below; forward-declared because build() reads it first, CART-0433)
-- erlang (CART-0957), tabled because this module's @langs does not include it:
--   PATMATCH  `Pat = Expr`: the pattern side BINDS (flow.pattern_names, the rule du uses), the value side reads
--   RECFIELD  `X#rec.f`: a field read that also names its record
local PATMATCH = { match_expr = true } -- @langs-ok erlang, tabled ON PURPOSE: this module does not declare erlang (the comment above, CART-0957)
local RECFIELD = { record_field_expr = true } -- @langs-ok erlang, tabled ON PURPOSE: this module does not declare erlang (the comment above, CART-0957)
--   RECCONS   `#r{f = V}` / `X#r{f = V}` in a VALUE position: a constructed record (CART-1112)
local RECCONS = { record_expr = true, record_update_expr = true } -- @langs-ok erlang, tabled ON PURPOSE: this module does not declare erlang (the comment above, CART-0957)
--   WILDCARD  a name node whose text `_` is the wildcard (erlang `var`; `_` is an ordinary name elsewhere)
local WILDCARD = { var = true }

-- ★ DOES du COUNT THIS SELECTOR? (CART-0402) The `k` in `a.k` is a leaf du reads only
-- when the grammar spells it with a type in that language's `ids` set — `identifier` in
-- lua/java/python/ruby/odin/zig and `name` in php, but `field_identifier` in c/cpp/go/
-- rust and `property_identifier` in js/ts, neither of which du has ever counted. The IR
-- counted it UNCONDITIONALLY, which is a LUA-SHAPED ASSUMPTION INSIDE A LANGUAGE-AGNOSTIC
-- IR — the closed schema's own defect one level down: the schema is language-agnostic and
-- the reads function was not.
--
-- The set comes from flow.leaf_ids, never a local copy: du is the other implementation in
-- this two-implementation oracle, and an oracle whose two sides read different copies of
-- the same rule tests the copies.
-- LAZY, for the reason `modset` above already gives: `spec` is required further down
-- this file, so touching it here would read a nil GLOBAL and quietly answer false for
-- every language — which in THIS function means "no selector is ever an identifier",
-- i.e. the absence-as-falseness failure the ticket is about, reintroduced by the fix.
-- ★ AND AN UNKNOWN LANGUAGE FALLS BACK TO du's DEFAULT SET, NOT TO `false`. Returning
-- false for a nil lang would mean "no selector is ever an identifier" — the same
-- absence-as-falseness the paragraph above warns about, committed by the fix for it.
-- (It cost one red spec: a harness that builds a lua flow without threading lang, where
-- `t.k = b` correctly reads `k`.) `leaf_ids(nil)` is DFID — identifier/name — which is
-- exactly what du falls back to for a spec with no df_ids, so the two sides still agree.
local IDS_OF = {}
local function sel_is_id(seln, lang)
    if not seln then return false end
    local key = lang or '\0default'
    local ids = IDS_OF[key]
    if not ids then
        if lang then specs = specs or require('cartograph.providers.treesitter').spec end
        ids = require('cartograph.flow').leaf_ids(lang and (specs[lang] or {}).df_ids or nil)
        IDS_OF[key] = ids
    end
    return ids[seln:type()] == true
end

-- `named_child(N)` onto the comment and drop the real operand ([[self-gate found
-- this]]). Filtering comments makes operand extraction position-stable.
-- ★ A COMPUTED MEMBER NAME (CART-1895). php's `$o->{$k}`, `$o->$k` and `$o->{'a' . $b}` name the member by an
-- EXPRESSION: the grammar puts a `variable_name` (or any expression, braced) where a static member has a plain `name`.
-- Read as a selector, its variable vanished: du reads `k` there, the IR read only `o` — grocy's census rose by exactly
-- these (`->{$args['entity']}()`, `->{$propertyName} +=`). It is an INDEX by that expression, and is built as one.
-- `variable_name` is the same discriminator the variable arm below uses.
local function dyn_sel(seln)
    if not seln then return false end
    -- @langs-ok variable_name is php's and bash's; this runs only on a MEMBER selector, which bash has none of
    if seln:type() == 'variable_name' then return true end
    local prev = seln:prev_sibling()
    return prev ~= nil and not prev:named() and prev:type() == '{'
end

local function operands(node)
    local out = {}
    for _, c in tsutil.inext, node, -1 do
        if c:named() and not tsutil.is_comment(c) then out[#out + 1] = c end
    end
    return out
end
-- the OPERATOR token = the first UNNAMED child (operators are anonymous tokens;
-- operands and comments are named). Robust to interspersed comments.
local function op_token(node, src)
    for _, c in tsutil.inext, node, -1 do
        if not c:named() then
            local x = vim.trim(txt(c, src))
            if x ~= '' then return x end
        end
    end
    return ''
end

-- callee + flattened argument nodes of a call (handles `f(a,b)`, `f{}`, `f"s"`)
local function call_parts(node)
    local callee, args, i = nil, {}, 0
    for _, c in tsutil.inext, node, -1 do
        if c:named() and not tsutil.is_comment(c) then
            if i == 0 then callee = c
            -- @langs-ok the WRAPPER is what varies: haskell/scheme/bash have no
            -- argument-list node at all (juxtaposition / list / word call models) and
            -- odin exposes each argument directly, and all of those land in the `else`
            -- below, which takes an unwrapped child AS an argument. Verified: odin call
            -- args do reach the IR.  @langs-ok the wrapper varies; the else-branch covers it
            elseif c:type() == 'arguments' or c:type() == 'argument_list' then
                for _, a in tsutil.inext, c, -1 do
                    if a:named() and not tsutil.is_comment(a) then args[#args + 1] = a end
                end
            else args[#args + 1] = c end
            i = i + 1
        end
    end
    return callee, args
end

--- The callee/receiver/arguments of a call whose shape the SPEC declares
--- (`call_positions`: node type -> the child holding the callee NAME). Returns
--- nil when this language declares nothing for this node type, and the caller
--- falls back to child order.
---
--- ★ THE RECEIVER IS DERIVED, NOT DECLARED, and deliberately: it is the FIRST
--- named child that is neither the name nor the argument list. Taking the LAST
--- would pick up java's `type_arguments` in `o.<T>m()`; requiring a second
--- declaration would be a second thing to forget for the next grammar.
local callpos_cache = {}
local function declared_call_parts(node, lang, t)
    if not lang then return nil end
    local map = callpos_cache[lang]
    if map == nil then
        specs = specs or require('cartograph.providers.treesitter').spec
        map = (specs[lang] or {}).call_positions or false
        callpos_cache[lang] = map
    end
    local pos = map and map[t]
    if not pos then return nil end
    local namen = type(pos) == 'string' and node:field(pos)[1] or nil
    if not namen then return nil end
    -- ⚠ POSITION DECIDES, NOT TYPE. Not every grammar HAS an argument-list node:
    -- zig, odin, haskell, scheme and bash expose each argument as a direct child
    -- of the call (call_parts' own comment says so), so a rule that only reads a
    -- wrapper silently drops every argument in those languages. Caught by the
    -- zig control the moment this landed: `.fromInterned(raw)` lost `raw` from
    -- the read set — a VANISHED READ, the one thing the closed schema exists to
    -- prevent. So: a child BEFORE the callee name is the receiver, a child AFTER
    -- it is an argument, and a wrapper is expanded wherever it appears.
    local _, _, nb = namen:start()
    local objn, args = nil, {}
    for _, c in tsutil.inext, node, -1 do
        if c:named() and not tsutil.is_comment(c) and not c:equal(namen) then
            local ct = c:type()
            if ct == 'arguments' or ct == 'argument_list' then
                for _, a in tsutil.inext, c, -1 do
                    if a:named() and not tsutil.is_comment(a) then args[#args + 1] = a end
                end
            else
                local _, _, cb = c:start()
                if cb < nb then
                    if not objn then objn = c end   -- FIRST one: `o.<T>m()` has
                                                    -- type_arguments after the receiver
                else
                    args[#args + 1] = c
                end
            end
        end
    end
    return namen, objn, args
end

-- build_core produces the schema node; `build` (below) wraps it to stamp `.at`
-- (the source byte-range) on every node — the enabler for source-precise consumers
-- (clone-extraction hole substitution, refactoring). `.at` is a plain range table
-- { start={line,char}, end={line,char} } (0-based rows, as at.sl/sc/el/ec read); the
-- coordinates are FILE-ABSOLUTE because expr.of parses the whole file. The IR is rebuilt
-- on demand (never folded/persisted) so this is additive — no cache/VERSION impact.
function build_core(node, src, lang)
    if not node then return { k = '?', t = '<nil>', kids = {} } end
    local t = node:type()
    -- ★★★ `lang` IS PASSED THROUGH (CART-0931). This was the only `build` call in
    -- the module that omitted it, and the whole subtree under a parenthesised
    -- expression was therefore classified with NO LANGUAGE. Two symptoms, both
    -- measured:
    --   1. the boundary test fell back to ALLOCFN (five names) instead of the
    --      language's stop set, so `method_declaration` and ruby's attached
    --      `block` were not boundaries inside brackets -- the elasticsearch
    --      closure-leak class coming back through the parentheses, which is what
    --      CART-0931 was filed on.
    --   2. ⚠⚠ AND THE WORSE ONE: `declared_call_parts` needs the lang to find the
    --      spec's receiver-qualified call shape. Without it a parenthesised
    --      method call fell through to the generic "first named child is the
    --      callee" rule and the IR ASSERTED A CALL THAT DOES NOT EXIST IN THE
    --      SOURCE -- exactly the failure the CALL table's own comment says
    --      method_invocation / member_call_expression / scoped_call_expression
    --      were admitted to prevent. Measured, same code both ways:
    --        java   o.g(1)    -> CMNo.g(Lnum:1)      (o . g applied to 1)
    --             ( o.g(1) )  -> CNo(Ng,Lnum:1)      (o applied to g and 1)
    --        php    $o->m(2)  -> CMNo.m(Lnum:2)
    --             ($o->m(2))  -> CNo(Nm,Lnum:2)
    --      That is not imprecision: `expr.key` is the clone index's key and CSE's
    --      key, so the same call read as two different expressions depending on
    --      whether someone wrapped it in brackets.
    if PAREN[t] then return build(node:named_child(0), src, lang) end
    -- a bare `word` that is a variable by the language's arithmetic field rule (bash `for (( …; i <= len; … ))`,
    -- CART-0668) — the same predicate du counts with, so the two sides cannot draw it differently
    if lang then
        specs = specs or require('cartograph.providers.treesitter').spec
        local ar = (specs[lang] or {}).arith_reads
        if ar and t == ar.leaf and require('cartograph.flow').arith_name(node, src, ar) then
            return { k = 'name', n = txt(node, src) }
        end
    end
    -- ★ A STATEMENT WRAPPER IS NOT A VALUE (CART-0742). A row that is a bare
    -- call — `foo();`, the commonest statement in every C-family language — falls
    -- through `harvest_row` to its whole-node-is-a-value default, so `build` met
    -- the `expression_statement` and emitted `?expression_statement(<call>)`. The
    -- reads were always right (a `?` walks its kids) and everything keyed off the
    -- STRUCTURE was wrong: `M.key` produced `?expression_statement(Cfoo())`, so a
    -- call as a statement and the same call anywhere else were different
    -- expressions to CSE, to the clone index and to the divergence census.
    -- MEASURED as the top unread node type in EIGHT corpora, not the six the
    -- ticket predicted — go and rust wrap their statements too.
    --
    -- ⚠ ONLY WHEN IT REALLY IS A SOLE CHILD, which is the same rule UNWRAP
    -- already uses and it is load-bearing here: python's `expression_statement`
    -- also spells a bare tuple (`a, b`), where the children are N operands and no
    -- single one of them is the value. Those keep falling to `?`, correctly.
    if UNWRAP[t] or STMT_WRAP[t] or SOLE_WRAP[t] then -- one expr expected: sole child, else `?`
        local only, n = nil, 0
        for _, c in tsutil.inext, node, -1 do if c:named() and not tsutil.is_comment(c) then only = c; n = n + 1 end end
        if n == 1 then return build(only, src, lang) end
    end
    local lty = LIT[t]
    -- ★★ AN INTERPOLATED STRING IS NOT A LITERAL, AND CALLING IT ONE DISCARDS EVERY READ
    -- INSIDE IT. `"$prefix-${n}"` in bash is a `string` node whose kids are a
    -- simple_expansion and an expansion — two variable READS — and the literal branch
    -- returned `{k='lit'}` and dropped them. Measured on the pinned bash corpus: 17360
    -- `string` nodes, 13287 simple_expansions, 4011 expansions, none of them reaching the
    -- expression IR. The same shape is a python f-string and a ruby/js interpolation.
    --
    -- ⚠ THE TEST IS THE KIDS, NOT A LANGUAGE LIST. A string is inert when its named
    -- children are only content and escapes; anything else in there is an expression the
    -- grammar chose to nest, and it is a read whatever the language calls it. A
    -- per-language list of interpolation node names would be one more place to forget
    -- bash — the failure tools/langaudit.lua exists for.
    if lty == 'str' then
        local interp = nil
        for _, c in tsutil.inext, node, -1 do
            if c:named() and not tsutil.is_comment(c) and not STRING_INERT[c:type()] then
                interp = interp or {}
                interp[#interp + 1] = build(c, src, lang)
            end
        end
        -- kept as the honest unknown WITH ITS KIDS, not as a fabricated concat: what the
        -- pieces mean together is the language's business, and every kids-walker (reads,
        -- vars, dotted_reads) sees the reads either way
        if interp then return { k = '?', t = t, kids = interp } end
    end
    if lty then
        local v, base
        if lty == 'num' then v, base = num_value(txt(node, src), t)
        elseif lty == 'str' then v = txt(node, src) -- raw text incl. quotes; eval strips
        elseif lty == 'bool' then v = (txt(node, src) == 'true')
        elseif lty == 'nil' then v = NIL end
        -- ★ A NUMBER WHOSE VALUE WE CANNOT READ IS NOT A LITERAL, IT IS AN
        -- UNKNOWN. Minting `{k='lit', ty='num', v=nil}` would make `eval` answer
        -- `true, nil` — "it evaluated, to nil" — for something that is in fact a
        -- number we failed to parse. Falling through to `?` keeps the honest
        -- answer and the node's own text, and it is what makes admitting C's
        -- all-bases `number_literal` safe at all.
        if lty ~= 'num' or v ~= nil then
            -- `base` only when NOT decimal, so every existing lit node is
            -- byte-identical and no consumer sees anything unless it asks
            return { k = 'lit', ty = lty, v = v, base = base }
        end
    end
    -- ★ A SHORTHAND PROPERTY IN AN OBJECT LITERAL IS A REFERENCE (CART-0418). `{a}` is
    -- `{a: a}`, so it READS `a`. Its pattern-position sibling is one letter longer
    -- (`shorthand_property_identifier_pattern`) and BINDS instead — handled by
    -- `binder_fields`, and the two must not be confused. Base-set rather than per-language
    -- because the node name is javascript's alone across the 17 loaded grammars, and
    -- because BOTH sides move together here: js `df_ids` gains the same name, so the
    -- self-gate stays a test of the rule and not of one copy of it.
    if NAME[t] or t == 'shorthand_property_identifier' then
        local nm = txt(node, src)
        -- erlang's wildcard `_` (CART-0957) names nothing: it neither binds nor reads, and du drops it
        if nm == '_' and WILDCARD[t] then return { k = '?', t = t, kids = {} } end
        return { k = 'name', n = nm }
    end
    if t == 'variable_name' then -- php $x: the inner name is the variable
        local inner = node:named_child(0)
        return { k = 'name', n = (txt(inner or node, src):gsub('^%$', '')) }
    end
    -- CONTAINMENT (CART-0234). Every one of these arms is documented above as
    -- base-first / selector-second with TWO named children. Reading `o[2]` without
    -- checking it exists is how a one-operand node from some other grammar became a
    -- confident field access with an EMPTY name: lua 5.4's `local x <const>` parses as
    -- `attribute` — which is python's name for `a.b` — with the single child `const`,
    -- so `txt(nil)` returned '' and the IR claimed a read of a variable called `const`.
    -- The `?` arm exists for exactly this, and the shape check is what routes there.
    -- INCOMPLETE MAPS UNDER-REPORT; COLLIDING MAPS FABRICATE.
    if FIELD[t] and not VETO(lang, t) then
        local o = operands(node)
        if o[1] and o[2] then
            if dyn_sel(o[2]) then return { k = 'index', b = build(o[1], src, lang), i = build(o[2], src, lang) } end
            return { k = 'field', b = build(o[1], src, lang), n = txt(o[2], src),
                method = false, selid = sel_is_id(o[2], lang) }
        end
    end
    -- ★ A NAME THAT IS NOT A VARIABLE (CART-1121): spec.name_skip names the field (erlang's macro name in
    -- `?MODULE`); the node builds from its other children, so a macro's arguments are still read. du and
    -- flow.pattern_parts skip the same field, from the same declaration.
    do
        specs = specs or require('cartograph.providers.treesitter').spec
        local sp = specs and lang and specs[lang]
        local sf = sp and sp.name_skip and sp.name_skip[t]
        if sf then
            local sn = node:field(sf)[1]
            local kids = {}
            for _, c in tsutil.inext, node, -1 do
                if c:named() and not (sn and c:id() == sn:id()) and not tsutil.is_comment(c) then
                    kids[#kids + 1] = build(c, src, lang)
                end
            end
            return { k = '?', t = t, kids = kids }
        end
    end
    -- ★ A PATTERN NESTED IN A VALUE BINDS, IT DOES NOT READ (CART-0957): a `fun({_N, C}, []) -> …` or a
    -- `case … of {ok, X} -> …` inside an expression. Its pattern field contributes only what the pattern
    -- EVALUATES (flow.pattern_parts), the rest of the node builds as usual — du draws the same line.
    do
        specs = specs or require('cartograph.providers.treesitter').spec
        local sp = specs and lang and specs[lang]
        local pf = sp and sp.pattern and sp.pattern.fields and sp.pattern.fields[t]
        local pn = pf and node:field(pf)[1]
        if pn then
            local flow = require 'cartograph.flow'
            local _, reads = flow.pattern_parts(pn, src, flow.leaf_ids(sp.df_ids), sp.pattern.reads, sp.name_skip)
            local kids = {}
            for _, c in tsutil.inext, node, -1 do
                if c:named() and c:id() ~= pn:id() and not tsutil.is_comment(c) then kids[#kids + 1] = build(c, src, lang) end
            end
            for _, x in ipairs(reads) do kids[#kids + 1] = build(x, src, lang) end
            return { k = '?', t = t, kids = kids }
        end
    end
    -- ★ A RECORD BUILT IN A VALUE POSITION IS A TABLE (CART-1112): `#disco_info{node = N}` is an allocation whose
    -- field values READ names, exactly the shape `table` already gives Lua/JS constructors, tagged with its RECORD.
    -- An update `X#r{f = V}` carries its BASE as the first kid (it is read) and as `base`. A pattern never gets
    -- here: the nested-pattern branch above skips a pattern field before it is built.
    if RECCONS[t] then
        local rn = node:field('name')[1]
        rn = rn and (rn:field('name')[1] or rn)
        local kids, base = {}, nil
        local bn = node:field('expr')[1]
        if bn then base = build(bn, src, lang); kids[1] = base end
        for _, rf in ipairs(node:field('fields')) do
            local fname = rf:field('name')[1]
            local fe = rf:field('expr')[1]
            local vn = fe and (fe:field('expr')[1] or fe)
            local key = { k = 'lit', ty = 'str', v = fname and txt(fname, src) or '_' }
            local val = vn and build(vn, src, lang) or nil
            kids[#kids + 1] = { k = 'pair', key = key, val = val, kids = val and { key, val } or { key } }
        end
        return { k = 'table', rec = rn and txt(rn, src) or nil, base = base, kids = kids }
    end
    -- erlang `X#rec.f` (CART-0957): a field READ whose base is X, and which also names the RECORD the
    -- field belongs to (`rec`), because an erlang field name means nothing without its record
    if RECFIELD[t] then
        local b, f, r = node:field('expr')[1], node:field('field')[1], node:field('name')[1]
        -- the field and record NAMES are their inner atoms: the wrappers' text carries `.` / `#`
        f = f and (f:field('name')[1] or f)
        r = r and (r:field('name')[1] or r)
        if b and f then
            return { k = 'field', b = build(b, src, lang), n = txt(f, src), rec = r and txt(r, src) or nil,
                method = false, selid = false } -- the field name is an atom: du never counts it
        end
    end
    if METHOD[t] and not VETO(lang, t) then
        local o = operands(node)
        if o[1] and o[2] then
            return { k = 'field', b = build(o[1], src, lang), n = txt(o[2], src),
                method = true, selid = sel_is_id(o[2], lang) }
        end
    end
    if INDEX[t] and not VETO(lang, t) then
        local o = operands(node)
        if o[1] and o[2] then
            return { k = 'index', b = build(o[1], src, lang), i = build(o[2], src, lang) }
        end
    end
    if INCLUDE[t] then
        -- one anonymous keyword token + exactly one named child (the path
        -- expression, which PAREN unwraps transparently on the way down)
        local kwn, argn
        for _, c in tsutil.inext, node, -1 do
            if not c:named() then
                if not kwn then kwn = c end
            elseif not tsutil.is_comment(c) and not argn then
                argn = c
            end
        end
        -- (`kw`: the callee is the KEYWORD, a grammar token and no identifier, so no read walker may count it as a
        -- variable read — du never could: it was 11 `extra` disagreements on php and a `require_once` in names(),
        -- CART-1895. Callee-name searches, the reason for the arm, still read `n`)
        local f = { k = 'name', n = kwn and kwn:type() or t, kw = true }
        if kwn then
            local sr, sc, er, ec = kwn:range()
            f.at = { start = { line = sr, char = sc }, ['end'] = { line = er, char = ec } }
        end
        return { k = 'call', f = f, a = { build(argn, src, lang) }, method = false }
    end
    if CALL[t] then
        -- ★ THE CALLEE IS SPEC-DECLARED WHERE THE SPEC DECLARES IT (CART-0224
        -- group 3). `call_positions` already names the child holding the callee
        -- NAME, verified against each grammar for CART-0499, and the provider
        -- has read it since. expr reading the SAME declaration is what stops
        -- this being a second, drifting copy — the rule binder_nodes follows.
        -- Where nothing is declared, the child-order extraction below is
        -- unchanged, so every language that worked before is byte-identical.
        local namen, objn, argnodes = declared_call_parts(node, lang, t)
        if namen then
            local a = {}
            for _, an in ipairs(argnodes) do a[#a + 1] = build(an, src, lang) end
            -- a RECEIVER-QUALIFIED call reads as a call THROUGH A FIELD, which
            -- is exactly lua's `o:m()`, so every downstream predicate composes
            -- without a per-language branch
            --
            -- ★★★ AND IT CARRIES A SPAN, WHICH IT DID NOT (CART-0940). This is the
            -- ONE field constructor that does not return through `build`, so it
            -- never got the range `build` stamps on everything else. MEASURED: 0 of
            -- 16694 ruby field nodes had an `at` (rails, 2880 of 4527 fns), and php
            -- lost exactly its method calls (2064 spanned property accesses, 631
            -- spanless method ones) while lua, go, rust, python and javascript were
            -- clean — they hand `declared_call_parts` a callee node that already
            -- spans `o.m`, so `objn` stays nil and this branch is never reached.
            --
            -- ⚠ THE RANGE IS COMPOSED BECAUSE NO NODE HAS IT. A grammar that splits
            -- the receiver and the method into SIBLING FIELDS has no node spanning
            -- `o.m` — that absence is why this branch exists at all. `objn` precedes
            -- `namen` by construction (`declared_call_parts` takes a child BEFORE
            -- the callee name as the receiver), so the field runs from one start to
            -- the other end, which is exactly the extent `FIELD[t]`'s own node gives
            -- in the grammars that have one.
            --
            -- ⚠⚠ THE SPAN IS A SUBSTITUTION SITE, not decoration: `anti_unify`
            -- records it as a field hole's `at_a`, and `clones.render` /
            -- `cloneextract` rewrite THAT RANGE. A missing one made the hole
            -- unkeyable (`element_template.unkeyed`, on which `M.match` refuses
            -- outright); a WRONG one would silently rewrite the wrong text, so the
            -- extent is asserted by test rather than assumed from the node types.
            local f
            if objn and dyn_sel(namen) then
                -- (a computed method name: the callee is an index by that expression, CART-1895)
                f = { k = 'index', b = build(objn, src, lang), i = build(namen, src, lang) }
                local osr, osc = objn:range()
                local _, _, ner, nec = namen:range()
                f.at = { start = { line = osr, char = osc }, ['end'] = { line = ner, char = nec } }
            elseif objn then
                f = { k = 'field', b = build(objn, src, lang), n = txt(namen, src),
                      method = true, selid = sel_is_id(namen, lang) }
                local osr, osc = objn:range()
                local _, _, ner, nec = namen:range()
                f.at = { start = { line = osr, char = osc },
                    ['end'] = { line = ner, char = nec } }
            else
                f = build(namen, src, lang)
            end
            return { k = 'call', f = f, a = a, method = (f.k == 'field' and f.method) or false }
        end
        local callee, an2 = call_parts(node)
        local a = {}
        for _, an in ipairs(an2) do a[#a + 1] = build(an, src, lang) end
        local f = build(callee, src, lang)
        return { k = 'call', f = f, a = a, method = (f.k == 'field' and f.method) or false }
    end
    if BIN[t] and #operands(node) == 2 then
        local o = operands(node)
        return { k = 'bin', op = op_token(node, src), l = build(o[1], src, lang), r = build(o[2], src, lang) }
    end
    if UN[t] then
        local o = operands(node)
        return { k = 'un', op = op_token(node, src), e = build(o[1], src, lang) }
    end
    if TYPE[t] then
        -- kids from EVERY named child, exactly as the `?` path did, so nothing a
        -- kids-walker used to see disappears
        local kids = {}
        for _, c in tsutil.inext, node, -1 do
            if c:named() and not tsutil.is_comment(c) then
                kids[#kids + 1] = build(c, src, lang)
            end
        end
        return { k = 'type', n = TYPE_NAMED[t] and txt(node, src) or nil,
            prim = TYPE_PRIM[t] or nil, kids = kids }
    end
    if TABLE[t] then
        -- an ALLOCATION (fresh identity) but its field VALUES/keys READ names — carry
        -- them as kids so the read-set stays faithful to du (which descends the table).
        local kids = {}
        for _, c in tsutil.inext, node, -1 do
            if c:named() and not tsutil.is_comment(c) then kids[#kids + 1] = build(c, src, lang) end
        end
        return { k = 'table', kids = kids }
    end
    if PAIR[t] then
        -- A KEY-VALUE PAIR. `key`/`val` name the halves so a consumer never has to
        -- know the grammar; `kids` is kept as well so every traversal that walks kids
        -- keeps seeing both, which is what stops a name inside a constructor from
        -- disappearing from the read-set.
        --
        -- THE KEY IS NORMALIZED HERE, because only the harvest knows the language:
        -- in Lua `{x = 1}` and `{["x"] = 1}` are the SAME key, while `{[x] = 1}` is a
        -- computed one — and the grammar reports `name=identifier` for both the first
        -- and the last. A bracketed key is detected by the `[` token and kept as an
        -- EXPRESSION; a bare identifier becomes a string literal, so a consumer's test
        -- is uniform: `key.k == 'lit'` means the property name is known.
        -- NB a synthesized key literal carries no quotes, exactly as its source text
        -- has none; a real `["x"]` keeps the source quotes like every other str lit.
        local kn = node:field('name')[1] or node:field('key')[1]
        local vn = node:field('value')[1]
        local ops = operands(node)
        if not (kn or vn) then vn = ops[1] end
        -- POSITIONAL element (`{1, 2}`): no key at all, so emit the VALUE itself
        -- rather than a pair with a hole. Keeps the read-set byte-identical to before
        -- for array-style constructors, which are the common case in every language.
        if not kn then return vn and build(vn, src, lang) or { k = '?', t = t, kids = {} } end
        local bracketed = false
        for _, c in tsutil.inext, node, -1 do
            if not c:named() and vim.trim(txt(c, src)) == '[' then bracketed = true; break end
        end
        local key
        if not bracketed and kn:type():match('identifier') then
            -- ★ STAMPED WITH ITS RANGE (CART-0754). This is the ONE node the IR
            -- builds without going through `build`, which is the wrapper that
            -- stamps `.at` — so `{ x = 1 }` had a key with NO SOURCE SPAN while
            -- `{ ['x'] = 1 }` had one. It could not go through `build` (that
            -- would rebuild the identifier as a `name` and lose the string
            -- value), so it stamps the same way `build` does.
            -- ⚠ AND THE CONSUMER IS REAL, WHICH IS WHY THIS MOVED FROM P3:
            -- `clones.element_template` renders an insert by substituting at a
            -- hole's span, and a KEYED table — SOLE_WRAP, LIT, RADIX_BY_NODE,
            -- every spec slot — produced holes with no span at all (CART-0766).
            local ksr, ksc, ker, kec = kn:range()
            key = { k = 'lit', ty = 'str', v = txt(kn, src), form = 'bare',
                at = { start = { line = ksr, char = ksc },
                    ['end'] = { line = ker, char = kec } } }
        else
            key = build(kn, src, lang)
            -- (a string key: written in brackets, or as a quoted literal — CART-0768)
            if key and key.k == 'lit' and key.ty == 'str' then key.form = bracketed and 'bracketed' or 'quoted' end
        end
        local val = vn and build(vn, src, lang) or nil
        return { k = 'pair', key = key, val = val,
            kids = val and { key, val } or { key } }
    end
    -- ★ AN ATTACHED BLOCK IS A CLOSURE LITERAL AND THE IR ALREADY HAS THE RIGHT SHAPE FOR
    -- ONE. `xs.each do |x| … end` is syntactically an anonymous function passed to `each`,
    -- and `{k='fn'}` is exactly "an allocation whose body is not this row's business" —
    -- which is also what du now says, since the block's names live on the block's OWN rows.
    -- Without this the call row's expr read the whole block while its `use` did not, and the
    -- self-gate is the thing that would have caught it (had it ever been run on ruby).
    -- ★★★ TWO QUESTIONS, AND ONE TABLE USED TO ANSWER BOTH (CART-0928).
    --   IS IT A WALK BOUNDARY?  where THIS row's business ends. Language-owned, and
    --                           withdrawable through `fn_unminted`.
    --   IS IT AN ALLOCATION?    a claim about the VALUE. `function () end` creates a
    --                           fresh identity whatever the walk does with its body.
    -- `ALLOCFN` used to be ORed in FRONT of the language-owned set, so it answered the
    -- FIRST question too and no language could withdraw any of its five names. That was
    -- unreachable until CART-0929 (the same five sit in LEGACY_FN_STOP, which refused
    -- first), and it is why arm A moved du and left the IR still rendering an opaque
    -- `{k='fn'}` — the CART-0308 drift signature, produced by the guard built to
    -- prevent it.
    -- ★ WITH NO LANGUAGE, ALLOCFN IS STILL THE BOUNDARY: it is the cross-language base
    -- and there is nothing better to ask. ⚠ AND THAT ARM IS LIVE, not ceremonial — I
    -- wrote it up as unreachable (every public entry refuses a nil lang) and then
    -- CHECKED, which is the only reason this says the opposite: `build` at the PAREN
    -- branch above recurses as `build(child, src)` and DROPS `lang`, so everything
    -- inside a parenthesised expression is classified with no language. MEASURED on
    -- java — `Runnable r = (new Runnable(){ public void run(){ FOO(); } });` reads
    -- {FOO, run} where the unparenthesised form reads {} — i.e. the exact
    -- `method_declaration` leak FNSTOP_OF exists to stop, coming back through the
    -- parentheses. PRE-EXISTING and unchanged here (the old `or` behaved identically
    -- with a nil lang); filed as CART-0931 rather than fixed inside this one.
    local boundary
    if lang then
        -- `~= nil`: a block's value is its binder field, and erlang's `fun` declares `false` (its binders
        -- are per clause) — it is a boundary all the same (CART-1106)
        boundary = FNSTOP_OF[lang][t]
            or (CLS_OF[lang].blocks and CLS_OF[lang].blocks[t] ~= nil) or false
    else
        boundary = ALLOCFN[t] or false
    end
    if boundary then
        return { k = 'fn' } -- NEVER descend a closure body (du doesn't either)
    end
    -- ★★ AN ALLOCATION THE LANGUAGE SAYS IS *NOT* A BOUNDARY. Unreachable on every
    -- shipped spec (ALLOCFN is a SUBSET of the boundary set on all 18, verified by
    -- running the intersection, and pinned by a tripwire in tests/exprfn_spec.lua), and
    -- it still has to be RIGHT: falling through to the generic `?` path would drop
    -- `k='fn'` and with it the ALLOCATION FACT, so `is_pure` would call
    -- `function () end` pure and every key-equality lint would be free to fold two
    -- distinct closures together. That is the trap the ticket's "just delete ALLOCFN"
    -- option walks into.
    -- ⚠ THE CONSTANT KEY IS SAFE ONLY THROUGH THE `is_pure` GATE. `M.key` answers a
    -- bare 'Fn' for a descended closure too, so two closures with DIFFERENT BODIES key
    -- equal; a consumer that compares keys without gating on `is_pure` would fold them.
    -- That is already `M.key`'s documented contract ("equality-based consumers MUST gate
    -- on is_pure"), and a descended `fn` makes it load-bearing rather than theoretical.
    -- ★ IT DESCENDS THE WHOLE NODE, PARAMETER LIST INCLUDED — MEASURED, NOT ASSUMED.
    -- Under arm A (`fn_unminted = { function_definition = true }` for lua) du reads
    -- {DEEP, a, p} from `local cb = function (p) return DEEP + p + a end`: `p` is the
    -- closure's OWN PARAMETER and du counts it as a read of the ENCLOSING row, because
    -- the mention pass is a textual sweep attributing to the innermost MINTED function
    -- (CART-0926). A body-only descent reads {DEEP, a} and leaves `p` a fresh `missing`.
    -- The gate's contract is agreement with du, so the IR follows it; whether du is
    -- RIGHT to count a binder as a read is a different question, filed apart.
    if ALLOCFN[t] then
        local kids = {}
        for _, c in tsutil.inext, node, -1 do
            if c:named() and not tsutil.is_comment(c) then
                kids[#kids + 1] = build(c, src, lang)
            end
        end
        return { k = 'fn', kids = kids }
    end
    -- ★ AN ASSIGNMENT IN AN EXPRESSION POSITION (CART-0415). C spells `a = b = c` as
    -- `a = (b = c)` and a for-init comma list as a chain of assignment_expressions, so the
    -- inner assignment reaches build() as a value. It used to land on the `?` path below —
    -- which is HONEST (it keeps both names) and still wrong for `reads`, because a `?`'s
    -- kids are walked uniformly and one of them is in DEF POSITION. `?` is for constructs
    -- the harvest does not model; an assignment is very much modellable.
    -- PLAIN_ASSIGN, not ASSIGN: an augmented form (`a += b`) genuinely READS its target, so
    -- it keeps falling through to `?`, where both kids are read — which is correct there.
    -- `kids` is carried for the same reason `pair` carries it: kids-walkers keep seeing
    -- both halves, so a consumer that has never heard of this kind loses nothing.
    if PLAIN_ASSIGN[t] and not compound_tok(node, src) then -- (compound: falls to `?`, both read — CART-0433)
        local o = operands(node)
        local tgt = node:field('left')[1] or o[1]
        local val = node:field('right')[1] or o[2]
        if tgt and val then
            local T, V = build(tgt, src, lang), build(val, src, lang)
            -- ★ A TARGET LIST WRITES EACH NAME IN IT (CART-1896). go's `if str, ok := v.(string); ok {` puts a
            -- two-name expression_list in an assignment that is an EXPRESSION here (the if's initializer), and the
            -- list built as one `?` read both names: 484 hugo rows where du defines `str` and the IR read it. The
            -- row-level path already splits a target list (list_children); this one did not. Each NAME is a
            -- valueless assign (the binder convention, CART-0665); a field / index target still reads its base.
            if UNWRAP[tgt:type()] and tgt:named_child_count() > 1 then
                local tk = {}
                for _, c in tsutil.inext, tgt, -1 do
                    if c:named() and not tsutil.is_comment(c) then
                        local cn = build(c, src, lang)
                        tk[#tk + 1] = cn.k == 'name' and { k = 'assign', t = cn, v = nil, kids = { cn } } or cn
                    end
                end
                T = { k = '?', t = tgt:type(), kids = tk, at = T.at }
            end
            return { k = 'assign', t = T, v = V, kids = { T, V } }
        end
    end
    if VARARG[t] then
        local op = operands(node)[1]
        -- an operand means this is a SPREAD, not a vararg: model it as the honest unknown
        -- with the operand as a kid, so every traversal that walks kids sees the read.
        -- Not a pass-through to the operand: `...base` is not `base`, and `is_pure`/`canon`
        -- must keep treating it as unmodelled rather than as a plain name.
        if op then return { k = '?', t = t, kids = { build(op, src, lang) } } end
        return { k = 'vararg' }
    end
    -- ★ A BINDER'S OWN NAME CHILDREN ARE BINDINGS, NOT READS (CART-0665). `local i len`
    -- declares two variables; the honest-unknown path below would emit them as `name`
    -- nodes, which `reads` counts — 378 rows on the bash corpus where du had the name in
    -- `def` and the IR claimed a use. Emitted as an `assign` with NO VALUE, which is what
    -- a bare declaration is: `target_reads` already knows a plain-name target is a pure
    -- def, so this needs no new kind and no new rule in reads.
    --
    -- ⚠ SPEC-DECLARED, NOT A NODE LIST HERE. The spec already names its binder nodes for
    -- the locality pass ([[cartograph-cross-project]]); reading the same declaration is
    -- what keeps this from being one more place a grammar can be forgotten.
    local bnd = binder_nodes(lang)
    local bspec = bnd and bnd[t]
    local kids = {}
    for c, fld in node:iter_children() do
        if c:named() and not tsutil.is_comment(c) then
            local binds = bspec and (not bspec.field or fld == bspec.field)
            if binds and bspec.child and c:type() == bspec.child then
                -- a LIST of bound names (CART-1896): each name a valueless assign, anything else read as usual
                local inner = {}
                for _, g in tsutil.inext, c, -1 do
                    if g:named() and not tsutil.is_comment(g) then
                        if NAMEISH[g:type()] then
                            local gn = build(g, src, lang)
                            inner[#inner + 1] = { k = 'assign', t = gn, v = nil, kids = { gn } }
                        else
                            inner[#inner + 1] = build(g, src, lang)
                        end
                    end
                end
                kids[#kids + 1] = { k = '?', t = c:type(), kids = inner }
            elseif binds and NAMEISH[c:type()] then
                -- ⚠ BUILT ONCE AND SHARED, not built twice (CART-0743). This
                -- used to call `build` for `t` and again for `kids[1]`, so the
                -- node's two accessors held EQUAL BUT DISTINCT tables — and a
                -- traversal reading `kids` then saw a different object from one
                -- reading `t`. Harmless while every walker agreed by accident;
                -- a trap the moment one of them keys on identity.
                local bn = build(c, src, lang)
                kids[#kids + 1] = { k = 'assign', t = bn, v = nil, kids = { bn } }
            else
                kids[#kids + 1] = build(c, src, lang)
            end
        end
    end
    return { k = '?', t = t, kids = kids }
end

-- stamp the source range on every node built (see build_core's note). A node built
-- from no TS node (build(nil)) has no range → `.at` stays nil.
function build(node, src, lang)
    local e = build_core(node, src, lang)
    if node and type(e) == 'table' then
        local sr, sc, er, ec = node:range()
        e.at = { start = { line = sr, char = sc }, ['end'] = { line = er, char = ec } }
    end
    return e
end

-- A BINDER IS A NAME even when its node type is outside the base NAME set — js spells the
-- binder of `const {SHIFT} = …` (the commonest destructuring form) as a
-- `shorthand_property_identifier_pattern`, which `build` models as an opaque `?`. Leaving
-- it opaque hands every consumer an unknown TARGET for a name we can plainly read.
--
-- ★ AND THIS DELIBERATELY DOES NOT LIVE INSIDE `build` (CART-0358). Widening the GLOBAL
-- leaf rule to each language's `df_ids` fixed the targets and simultaneously made those
-- leaves readable INSIDE opaque `?` subtrees — a nested callback that the IR descends and
-- du stops at — converting a PRE-EXISTING IR over-reach into 30+ fresh gate findings on
-- ghost. The widening is only sound where a node is KNOWN to be a binder, which is here.
-- A capability that widens WHICH leaves you can name is a test of every stage downstream.
local function build_binder(node, src, lang)
    local e = build(node, src, lang)
    if type(e) == 'table' and e.k ~= 'name' then
        return { k = 'name', n = txt(node, src), at = e.at }
    end
    return e
end
M.build = build

-- ── per-row harvest ──────────────────────────────────────────────────────────
-- assignment left/right targets (fields for php/js, node types for lua)
-- ★ ONE OWNER, IN flow (CART-0431). Both the positional `assign_sides` split below and the
-- FLAT-DECLARATION split in harvest_row must land on the same token du's `k = 4` branch
-- splits on, and a second copy of this table is precisely the "kept in step" arrangement
-- that let du and the IR disagree about a zig declaration for as long as they did. Resolved
-- lazily so module load order stays free; flow never requires expr.
local ASSIGN_OP = setmetatable({}, { __index = function (_, k)
    return require('cartograph.flow').ASSIGN_TOK[k]
end })
-- ★ A COMPOUND OPERATOR ON A PLAIN ASSIGNMENT NODE (CART-0433): c / cpp / java spell `a += b` as the same
-- `assignment_expression` as `a = b`, bash as the same `variable_assignment`, zig as the same flat declaration — the
-- operator token is the only difference, and a compound one READS its target. flow's du records that read in rmw;
-- the IR must read it too, or the gate reports `missing={a}` on every accumulator. Same token table as du (flow's).
function compound_tok(node, src)
    for _, c in tsutil.inext, node, -1 do
        if not c:named() then
            local tk = vim.treesitter.get_node_text(c, src)
            if tk ~= '=' and tk ~= ':=' and ASSIGN_OP[tk] then return true end
        end
    end
    return false
end
local function assign_sides(node, src)
    local left = node:field('left')[1]
    local right = node:field('right')[1] or node:field('value')[1]
    if not left or not right then
        for _, c in tsutil.inamed, node, -1 do
            local ct = c:type()
            if ct == 'variable_list' and not left then left = c
            elseif ct == 'expression_list' and not right then right = c end
        end
    end
    -- ★ POSITIONAL FALLBACK. Odin's `assignment_statement` carries NO fields and no
    -- *_list wrappers — its children are just `identifier`, the operator TOKEN, and
    -- the value — so both branches above came back empty and every odin assignment
    -- harvested to an EMPTY expression row. The IR's whole promise is that an
    -- unmodelled construct becomes `?` rather than a lie, and this was neither: it
    -- was silence. Split on the operator token, which is the one thing every
    -- assignment grammar has in common. (CART-0304, found by declaring expr's @langs.)
    if not (left and right) and src then
        local before, after, seen = {}, {}, false
        for _, c in tsutil.inext, node, -1 do
            if not c:named() then
                if ASSIGN_OP[vim.treesitter.get_node_text(c, src)] then seen = true end
            elseif not tsutil.is_comment(c) then
                if seen then after[#after + 1] = c else before[#before + 1] = c end
            end
        end
        -- N targets and M values, because odin's multi-return idiom (`v, ok := m[k]`)
        -- is a QUARTER of its assignments — a 1:1-only fallback would have left the
        -- most characteristic shape in the language unharvested. The separator commas
        -- are anonymous tokens, so the named children ARE the operands.
        if seen and #before > 0 and #after > 0 then return nil, nil, before, after end
    end
    return left, right
end
local function list_children(node) -- the named exprs of a *_list (or the node itself)
    if not node then return {} end
    if UNWRAP[node:type()] then
        local out = {}
        for _, c in tsutil.inext, node, -1 do
            if c:named() and not tsutil.is_comment(c) then out[#out + 1] = c end
        end
        return out
    end
    return { node }
end

local LOCALDECL = { variable_declaration = true,
    local_variable_declaration = true,
    -- js/ts `let`/`const`. Its absence had the same effect as the missing
    -- expression_statement unwrap one line up: `let y = x` harvested whole, so the
    -- declared NAME counted as a read (gate extra=[y]) (CART-0314).
    lexical_declaration = true }
-- the name=value pair inside a declaration, where the grammar uses one rather than
-- nesting a whole assignment node (js/ts `let y = x`, java `int y = x`). The bare
-- path below cannot serve these: it collects every NAME child as a target, which
-- for a declarator would put the VALUE `x` in the lhs and leave rhs empty.
local DECLARATOR = { variable_declarator = true, init_declarator = true }
-- C/C++ wrap the declared name in a pointer/array declarator (`Foo *p`, `int a[4]`) — the
-- same set du walks through with DECLWRAP, so the two find the same name.
-- ★ AND IN A REFERENCE DECLARATOR, WHICH C DOES NOT HAVE (CART-0404). `Config &tempConfig =
-- config;` is `init_declarator(reference_declarator(identifier), value)` — identical in shape
-- to the pointer case one line above, and absent from this set because the set was written
-- against C, where `&` in a declarator does not exist. So the unwrap loop stopped at the
-- wrapper, `build` fell to its `?` path, and the DECLARED NAME was read: the whole
-- `binder:declaration` residual on the cpp corpus is `Type &name = value`.
-- ★ du needs no matching change — it reaches the name through the `declarator`-FIELD list
-- (its k=7 branch) rather than by unwrapping, which is why this is a one-sided defect and
-- why the census could see it at all.
local DECLWRAP = { pointer_declarator = true, array_declarator = true,
    reference_declarator = true }
-- ★ THE LOCAL-DECLARATION SET, PER LANGUAGE (CART-0404). C spells it `declaration`, and
-- `declaration` is a node type in NINE of the seventeen grammars — several of them as a
-- SUPERTYPE, a distinction a name-keyed base set cannot make. So it lives in the spec
-- (`spec.localdecl`) and merges here, memoised, exactly like CLS_OF above. Same lesson as
-- `pattern` in six grammars and `block` in eight.
local LOCALDECL_OF = setmetatable({}, { __index = function (t, lang)
    local base = require('cartograph.providers.treesitter').spec[lang]
    local out = {}
    for k in pairs(LOCALDECL) do out[k] = true end
    for k in pairs((base or {}).localdecl or {}) do out[k] = true end
    rawset(t, lang, out)
    return out
end })
local RET = { return_statement = true }
-- sub-region boundaries harvest must NOT descend from a control HEAD (mirrors du's
-- stop_body: the head owns its condition/clause, not the body or sibling clauses).
local BODY = { block = true, compound_statement = true, statement_block = true }
local CLAUSE = { else_statement = true, elseif_statement = true,
    else_clause = true, else_if_clause = true, elif_clause = true,
    case_statement = true, default_statement = true, expression_case = true,
    default_case = true, catch_clause = true, except_clause = true, finally_clause = true }
-- ★ …AND THOSE TWO ARE THE SIXTH COPY OF FLOW'S CLASS SETS, ALREADY DRIFTED (part B).
-- They hold the BASE spellings, so ruby's `then` and `do` are not in them, so a ruby control
-- head's expression IR harvested its ENTIRE BODY while the row's own `use` correctly stopped
-- at the boundary. Measured on an 8-line ruby fixture: the `if` head's expr read `r`, a name
-- assigned in its consequence — SIX self-gate disagreements, in a language the self-gate has
-- never been run on (syngate's corpora are lua/java/js). Same seam-feeds-one-function shape
-- as PRELOOP, IF_T, TRY_T, CATCH and du's stop_body before it. So neither table is consulted
-- any more when the language is known: `CLS_OF` (declared above build_core, which needs it)
-- asks flow, the one owner. They remain as the `lang == nil` fallback — the lua-only fixtures.

--- harvest a statement node into a row-expr record. `hint` (set by flow.build at the
--- row-birth point, so flow's emit policy drives the boundary):
---   'cond'     — the node IS a bare condition expression (POST-loop cond re-emit)
---   'ctrlhead' — a control head: condition + clause, NOT the body (du's stop_body)
---   'casehead' — a switch case: only its `value` label
---   (nil)      — a plain statement (assignment / return / bare expression)
--- @return table { lhs={expr...}, rhs={expr...}, cond=expr? }
function M.harvest_row(node, src, hint, lang)
    if hint == 'cond' then return { lhs = {}, rhs = {}, cond = build(node, src, lang) } end
    if hint == 'casehead' then
        -- ★ THE LABEL IS NOT ALWAYS A `value` FIELD, AND NOT ALWAYS ONE NODE (CART-0395).
        -- C/go spell it `value`; java hangs a `switch_label` CHILD; ruby's `when 1, 2` has
        -- TWO `pattern` fields. flow.clause has read all three since CART-0387 — this side
        -- read `value` alone and so MISSED java's label entirely (`missing={FAST}` on the
        -- bestiary: a name du counts and the IR does not). flow.case_labels is now the one
        -- reader, so the two cannot drift apart again.
        local labels = require('cartograph.flow').case_labels(node)
        if #labels == 0 then return { lhs = {}, rhs = {} } end
        if #labels == 1 then
            return { lhs = {}, rhs = {}, cond = build(labels[1], src, lang) }
        end
        -- several labels guard the same arm: they are alternatives, all read
        local rhs = {}
        for _, x in ipairs(labels) do rhs[#rhs + 1] = build(x, src, lang) end
        return { lhs = {}, rhs = rhs }
    end
    if hint == 'ctrlhead' then
        local cond = node:field('condition')[1] or node:field('value')[1]
        local rhs = {}
        -- the language's OWN region spellings, not the base ones (see CLS_OF above)
        local cls = lang and CLS_OF[lang]
        local B, C = (cls and cls.body) or BODY, (cls and cls.clause) or CLAUSE
        local BLK = cls and cls.blocks
        -- ★ A NESTED CONTROL CHILD IS HARVESTED AS A HEAD, NOT AS AN EXPRESSION. Java (and
        -- C, C++, js) spell `else if` as a NESTED `if_statement` in the `alternative` field —
        -- neither a BODY nor a CLAUSE, so it fell through to build(), whose `?` path recurses
        -- every named child and dragged the WHOLE chain's BODIES into the outer head's IR.
        -- du walks the nested statement too but stops at ITS block, so what the two disagreed
        -- about was exactly the chain's bodies — not its conditions.
        -- ★ SO SKIPPING THE CHILD OUTRIGHT IS WRONG, AND MEASURED WRONG: it drops the nested
        -- CONDITION, which du does keep, trading 36 `extra` for 51 `missing` on cpp and 12 on
        -- bash. Recursing as a 'ctrlhead' keeps the condition and drops the body, which is
        -- what du does — the boundary belongs at the same place on both sides.
        -- ★ FOUND BY THE COMBINATORIAL GRID ON ITS FIRST RUN (CART-0405), the way only a grid
        -- can: EVERY `c_ifs_*_ch2` and `_ch3` cell fired and NO `_ch1` cell did, which NAMES
        -- the axis — if x CHAIN-LENGTH — without anyone having to guess it. The per-form
        -- bestiary has an `else if`; it has exactly ONE link, so it never could.
        local CT = (cls and cls.ctrl) or {}
        -- ★ A CONTROL HEAD THAT BINDS DOES NOT READ WHAT IT BINDS. ruby's `|x|`, java's
        -- `for (String x : xs)`, js's for-of `left`, cpp's range-for declarator: all DEFS in
        -- du, all read as names here until this existed. What a binder genuinely READS is a
        -- default expression (`|opt = f(z)|` evaluates `f(z)`), and the split comes from
        -- flow.head_binders so du and this cannot draw it differently.
        -- ★ A TRY HEAD EVALUATES NOTHING, and flow has said so since CART-0386 — it blanks
        -- the row's def/use because a container is not a computation. This side did not
        -- know, and for java/js/python it did not matter: their `try` holds a `block`, which
        -- the BODY skip below already excludes. RUBY'S `begin` HANGS ITS STATEMENTS DIRECTLY,
        -- so the harvest walked the whole body and read every name in it while du read none.
        -- MEASURED by the ruby grid on its first run: expr:begin = 190, every instance an
        -- `inrescue` shell. The two sides agree by MIRRORING flow's rule, not by re-deriving
        -- it — the same reason head_binders and case_labels are exported rather than copied.
        if cls and cls.try and cls.try[node:type()] then return { lhs = {}, rhs = {} } end
        -- ★ A HEAD-ONLY FORM EVALUATES EXACTLY ITS HEAD FIELD (CART-0380). Conditional
        -- compilation hangs its statements DIRECTLY under the directive, so the child loop
        -- below — which skips by TYPE — has nothing to skip and would harvest the whole
        -- branch, exactly as ruby's `begin` did before CART-0386. Mirrored from flow, not
        -- re-derived: `false` means the form has no head at all (`#else`).
        local hf = require('cartograph.flow').head_field(node:type())
        if hf ~= nil then
            local h = hf and node:field(hf)[1] or nil
            return { lhs = {}, rhs = {}, cond = h and build(h, src, lang) or nil }
        end
        local bn, bskip, bvals = require('cartograph.flow').head_binders(node, src, cls)
        local lhs = {}
        if bn then
            for _, n in ipairs(bn) do lhs[#lhs + 1] = { k = 'name', n = n } end
            for _, v in ipairs(bvals or {}) do rhs[#rhs + 1] = build(v, src, lang) end
            -- a BLOCK head has nothing else to evaluate; a loop head still has its collection
            if BLK and BLK[node:type()] then return { lhs = lhs, rhs = rhs } end
        end
        -- ★ AND A BODY IS A ROLE, NOT A TYPE (CART-0414). Every skip below is a TYPE test,
        -- so an UNBRACED body — `if (c) x = 1;` — is a bare `expression_statement` that
        -- none of them name, and the head harvested it: 985 instances on 7kaa, the largest
        -- class in the census once the selector fix stopped masking it. flow.body_children
        -- asks the GRAMMAR for the body FIELD, and this side calls it rather than
        -- re-deriving — the same reason head_binders and case_labels are exported. A
        -- mirrored rule is one rule; two rules that agree today are two rules.
        local bodyc = require('cartograph.flow').body_children(node, CT, C)
        for _, c in tsutil.inamed, node, -1 do
            local ct = c:type()
            if not tsutil.COMMENT[ct] and not B[ct] and not C[ct]
                and not (BLK and BLK[ct] ~= nil) and not (bskip and bskip[c:id()])
                and not (bodyc and bodyc[c:id()]) then
                if CT[ct] then -- a nested head: its condition, never its body
                    local sub = M.harvest_row(c, src, 'ctrlhead', lang)
                    if sub.cond then rhs[#rhs + 1] = sub.cond end
                    for _, e in ipairs(sub.rhs or {}) do rhs[#rhs + 1] = e end
                    for _, e in ipairs(sub.lhs or {}) do lhs[#lhs + 1] = e end
                else
                    rhs[#rhs + 1] = build(c, src, lang)
                end
            end
        end
        return { lhs = lhs, rhs = rhs, cond = cond and build(cond, src, lang) or nil }
    end
    local t = node:type()
    -- ★ A MATCH BINDS ITS PATTERN (CART-0957): the names in the pattern are the row's targets, the value is
    -- read. A name already bound is a match test, which single_assignment moves to du's `use` and this side
    -- cannot see (one row): the self-gate hands those back as `match` (single_assignment records them in
    -- `st.match`), the honest residue — NOT as `missing`, which is what they read as before CART-1106.
    if PATMATCH[t] then
        local l, r = node:field('lhs')[1], node:field('rhs')[1]
        if l and r then
            specs = specs or require('cartograph.providers.treesitter').spec
            local s = specs and lang and specs[lang]
            local flow = require 'cartograph.flow'
            local lhs, rhs = {}, { build(r, src, lang) }
            local names, reads = flow.pattern_parts(l, src, flow.leaf_ids(s and s.df_ids),
                s and s.pattern and s.pattern.reads, s and s.name_skip)
            for _, nm in ipairs(names) do lhs[#lhs + 1] = { k = 'name', n = nm } end
            for _, x in ipairs(reads) do rhs[#rhs + 1] = build(x, src, lang) end
            return { lhs = lhs, rhs = rhs }
        end
    end
    -- ★ AN `expression_statement` WRAPPING A PLAIN ASSIGNMENT, unwrapped exactly as
    -- lua's `local x = e` is below. js and python put `y = x` inside one, so the
    -- ASSIGN branch never saw it and the whole statement harvested as a single rhs
    -- value: `lhs` came back EMPTY and the assignment TARGET counted as a read. Not
    -- silence this time but a real disagreement, and expr.gate was already reporting
    -- it (extra=[y]) — on real js and python, where nobody was running it, while the
    -- synthetic js corpus happens to contain no bare `y = x;` to catch it.
    -- PLAIN forms only. An augmented `x += 1` must keep the whole-node reading:
    -- du records x in `rmw`, the IR has no rmw concept on a target, so splitting it
    -- would make reads={x,1} disagree with use∪rmw={x} — trading a fixed gate
    -- finding for a new one (CART-0314).
    if STMT_WRAP[t] then
        -- ★ THE ASSIGNMENT CAN SIT INSIDE PARENTHESES (CART-0358). `({body: b} = await x)`
        -- is the only way to destructure into EXISTING bindings, because a statement may
        -- not begin with `{` — so js wraps it, the unwrap below looked for an assignment
        -- CHILD and found a `parenthesized_expression`, and the whole row fell to the `?`
        -- default where every binder read as a use. du was never affected: its walk
        -- descends every child and meets the pattern regardless of what encloses it.
        -- A STRUCTURAL WALK AND A POSITIONAL READ DO NOT FAIL ON THE SAME INPUTS, which is
        -- the whole reason the two-implementation gate earns its keep.
        local _, _, wrapt = binderset(lang)
        for _, c in tsutil.inext, node, -1 do
            if wrapt and c:named() and c:type() == wrapt then
                local inner = c:named_child(0)
                if inner and PLAIN_ASSIGN[inner:type()] then
                    return M.harvest_row(inner, src, nil, lang)
                end
            end
        end
        for _, c in tsutil.inext, node, -1 do
            -- (a COMPOUND one unwraps too: the ASSIGN branch below keeps its target as a write AND a read, CART-0433)
            if c:named() and PLAIN_ASSIGN[c:type()] then
                return M.harvest_row(c, src, nil, lang)
            end
        end
    end
    -- ★ AN IMPORT STATEMENT IS A BINDING STATEMENT (CART-0358). It fell to the `?` default,
    -- whose kids made every imported name a READ — so a module's own imports came back as
    -- reads of names nothing defines, i.e. external-surface material. The row is its
    -- binders and nothing else: the module path is a string, not a name, and the linkage
    -- rides the import EDGE. Keyed on the same declared `binder_fields` du uses, so a
    -- language that declares no import binders is untouched.
    do
        local bindf, bids = binderset(lang)
        if bindf and bindf[t] then
            local bn, br = require('cartograph.flow').pattern_binders(node, bindf, bids)
            if #bn > 0 or #br > 0 then
                local ilhs, irhs = {}, {}
                for _, x in ipairs(bn) do ilhs[#ilhs + 1] = build_binder(x, src, lang) end
                for _, x in ipairs(br) do irhs[#irhs + 1] = build(x, src, lang) end
                return { lhs = ilhs, rhs = irhs }
            end
        end
    end
    -- lua `local x = e` wraps an assignment_statement; unwrap to it
    if (lang and LOCALDECL_OF[lang][t]) or LOCALDECL[t] then
        for _, c in tsutil.inext, node, -1 do
            if c:named() and ASSIGN[c:type()] then return M.harvest_row(c, src, nil, lang) end
        end
        -- a DECLARATOR child carries name/value as fields — split it like an assignment
        -- ★ ALL OF THEM, NOT THE FIRST. This used to `return` inside the loop, which is right
        -- for js/java (one declarator per statement is the idiom) and WRONG for C, where
        -- `int c = g(n), d = 7;` is one `declaration` with two `init_declarator` children —
        -- the second name and its initialiser both vanished from the row. du has always read
        -- the declarator FIELD as a LIST (its k==7 branch); this now matches.
        -- ★ AND IT UNWRAPS `Foo *p` / `int a[4]`: the declared name is inside a pointer or
        -- array declarator, which is the same DECLWRAP walk du does, so the two arrive at the
        -- same identifier instead of one of them reading the wrapper.
        local dlhs, drhs, seen = {}, {}, false
        for _, c in tsutil.inext, node, -1 do
            if c:named() and DECLARATOR[c:type()] then
                seen = true
                local nm = c:field('name')[1] or c:field('declarator')[1]
                -- ★ …AND `reference_declarator` HAS NO `declarator` FIELD (CART-0404), while
                -- `pointer_declarator` and `array_declarator` both do. Adding it to DECLWRAP
                -- alone changed NOTHING — the walk is by FIELD, so membership without a
                -- matching accessor just made `nm` nil and the row fell through unchanged.
                -- A NULL RESULT IS WHAT SURFACED IT: the census total held still after a fix
                -- that should have moved it, which is only readable if you re-measure a
                -- one-line change instead of assuming it landed.
                while nm and DECLWRAP[nm:type()] do
                    nm = nm:field('declarator')[1] or nm:named_child(0)
                end
                local vl = c:field('value')[1]
                -- ★ A DESTRUCTURING PATTERN IS N TARGETS, NOT ONE OPAQUE ONE (CART-0358).
                -- `build` has no pattern case, so the whole `{a, b}` came back as a `?`
                -- whose kids made every BOUND name read as a USE — the IR half of the same
                -- defect du had. Expanded through flow's own rule so the two cannot draw
                -- it differently, and the pattern's genuine reads (a default's right side,
                -- a computed key) join the RHS, exactly where du counts them as uses.
                local bindf, bids = binderset(lang)
                if nm and bindf and bindf[nm:type()] then
                    local bn, br = require('cartograph.flow')
                        .pattern_binders(nm, bindf, bids)
                    for _, x in ipairs(bn) do dlhs[#dlhs + 1] = build_binder(x, src, lang) end
                    for _, x in ipairs(br) do drhs[#drhs + 1] = build(x, src, lang) end
                elseif nm then dlhs[#dlhs + 1] = build(nm, src, lang) end
                if vl then drhs[#drhs + 1] = build(vl, src, lang) end
            elseif c:named() and DECLWRAP[c:type()] then
                -- a declarator with NO initialiser (`Foo *p;`) hangs directly off the
                -- declaration, with no init_declarator to wrap it
                seen = true
                local nm = c
                while nm and DECLWRAP[nm:type()] do nm = nm:field('declarator')[1] end
                if nm then dlhs[#dlhs + 1] = build(nm, src, lang) end
            end
        end
        if seen and #dlhs > 0 then return { lhs = dlhs, rhs = drhs } end
        -- ★ A FLAT DECLARATION: `names = value` with NO declarator node at all (CART-0404).
        -- zig spells `const x: u31 = f(i);` as a `variable_declaration` whose children are
        -- the bare identifier, an optional `type` FIELD, the `=` token and the initialiser —
        -- no `init_declarator`, no `variable_declarator`, nothing for the loop above to key
        -- on. So `seen` stayed false, the lossy fallback below refused it (correctly: a
        -- builtin_function is not a NAME), and the row fell to the generic `?` path, which
        -- reads every identifier it meets — INCLUDING THE DECLARED NAME. 14002 distinct rows,
        -- 87% of zig's entire census and the largest single class in any corpus.
        --
        -- ★★ AND THE MACHINERY FOR IT WAS ONE BRANCH AWAY, BUILT FOR ANOTHER LANGUAGE.
        -- `assign_sides`'s positional fallback splits on the assignment OPERATOR TOKEN and
        -- returns N targets / M values; it exists because odin's `assignment_statement`
        -- carries no fields either (CART-0304). A zig `variable_declaration` is that same
        -- syntactic shape wearing a declaration's name, and zig.lua's own import walk
        -- already reads it exactly this way (`if t == '=' then eq = true`). So this is not a new
        -- zig-shaped rule inside a language-agnostic IR — it is the operator split, reused,
        -- which is also what makes it agree with du instead of merely disagreeing less.
        --
        -- ★ IT CANNOT FIRE FOR THE SHAPES THAT MADE THIS TICKET'S FIRST CUT WORSE. Both
        -- earlier paths win first, and this one needs an assignment OPERATOR: C's
        -- `Foo f(x);` and `int a, b;` have none, so they still reach the honest fallback
        -- below and the `?` path. The failure mode that cost 139174 rows was a fallback
        -- claiming shapes it did not model; this one claims only `<targets> = <values>`.
        do
            -- ★ THE SPLIT IS DONE HERE RATHER THAN THROUGH `assign_sides` (CART-0431), and
            -- the reason is a row du found first: `var result: T = undefined;` has NO NAMED
            -- CHILD after the operator — zig's `undefined` is a keyword token — so
            -- assign_sides, which requires operands on BOTH sides (it was written for odin's
            -- `v, ok := m[k]`), declined the row and the TYPE's read was lost. du reads `T`.
            -- ★★ AND WRITING THE SCAN OUT HERE IS THE POINT, NOT A COST: flow's `k = 4`
            -- branch now runs the same walk over the same operator set to decide DEF
            -- position, so the two implementations split at the same token BY CONSTRUCTION
            -- rather than by two tables being kept in step. That is the one duplication this
            -- gate rewards — the sides must AGREE, and they agree because they ask the same
            -- question of the same node, not because someone remembered to update both.
            -- ★ IT IS ASSIGN_OP AND NOT A LITERAL `=`, MEASURED: my first cut tested `'='`
            -- and put three rows BACK — zig spells `extra_index += items.len;` as a
            -- `variable_declaration` too, so a compound operator that the scan does not
            -- recognise drops the whole row to the `?` walk, which reads the target. The
            -- rows it broke were not the rows it fixed, so the TOTAL barely moved (4 -> 4)
            -- while every row underneath it changed: a count that holds still is not a count
            -- that means nothing changed.
            local before, after, past, cmp = {}, {}, false, false
            for _, c in tsutil.inext, node, -1 do
                if not c:named() then
                    local tk = vim.treesitter.get_node_text(c, src)
                    if ASSIGN_OP[tk] then past = true; if tk ~= '=' and tk ~= ':=' then cmp = true end end
                elseif not tsutil.is_comment(c) then
                    local into = past and after or before
                    into[#into + 1] = c
                end
            end
            if past then
                -- ★ THE DECLARED TYPE IS A READ, NOT A DROP — and that is a zig fact, not a
                -- taste. `const items: []const Inst.Ref = @ptrCast(…)` has du reading
                -- {Inst, Ref}: in zig a type IS a value (`const T = struct {…}`), so naming
                -- one really is a read of that binding. The fallback below drops types
                -- because C's `int` is a KEYWORD and names nothing — right there, wrong
                -- here. Dropping it cost 5 `missing:{Inst,Ref}` rows on one file, which is
                -- how the difference surfaced at all. `field` returns a LIST because a
                -- grammar may hang more than one.
                local tys, frhs = {}, {}
                for _, ty in ipairs(node:field('type')) do
                    tys[ty:id()] = true
                    frhs[#frhs + 1] = build(ty, src, lang)
                end
                local flhs = {}
                for _, tn in ipairs(before) do
                    if not tys[tn:id()] then flhs[#flhs + 1] = build(tn, src, lang) end
                end
                for _, tn in ipairs(after) do
                    if not tys[tn:id()] then frhs[#frhs + 1] = build(tn, src, lang) end
                end
                -- a COMPOUND operator reads its target too (`extra_index += items.len`, CART-0433)
                if cmp then
                    for _, tn in ipairs(before) do
                        if not tys[tn:id()] then frhs[#frhs + 1] = build(tn, src, lang) end
                    end
                end
                if #flhs > 0 then return { lhs = flhs, rhs = frhs } end
            end
        end
        -- bare `local a, b` (no initializer): the names are defs, no value exprs
        -- ★ THIS FALLBACK IS LOSSY BY CONSTRUCTION — it keeps NAMES and drops everything
        -- else — and that was fine while only lua/js/java reached it, where a declaration
        -- with no declarator really is just names. C++ broke the assumption: `Foo f(x);` is
        -- a `declaration` whose declarator is a `function_declarator`, and dropping it loses
        -- the READ of `x`. MEASURED when this branch first took C's `declaration`:
        -- binder:declaration 75190 -> 102 (the fix working) but missing:declaration 0 ->
        -- 139174 (the fallback swallowing shapes it does not model) — a NET WORSE number,
        -- from a change that was right about the case it aimed at.
        -- So the fallback now only claims a row when every named child is ACCOUNTED FOR;
        -- anything else falls through to the generic `?` path below, which keeps the names
        -- rather than inventing an lhs. An honest unknown beats a confident partial answer.
        local lhs, all = {}, true
        local tyf = node:field('type')[1]
        for _, c in tsutil.inext, node, -1 do
            if c:named() and not tsutil.is_comment(c) then
                local cn = false
                if tyf and c:id() == tyf:id() then cn = true end -- a TYPE reads no variable
                -- ...and so does a declaration MODIFIER, per the language's own declared set
                -- (`spec.binding_modifiers`): `static`, `const`, lua's `<close>`. Accounting
                -- for them is what lets an initialiser-less declaration claim its row here
                -- instead of falling to the `?` walk that reads the name it declares.
                if is_modifier(lang, c) then cn = true end
                for _, tn in ipairs(list_children(c)) do
                    -- @langs-ok `variable_list` is lua's bare-`local a, b` target wrapper;
                    -- no other grammar in the roster wraps an initialiser-less declaration
                    if NAME[tn:type()] or tn:type() == 'variable_list' then
                        lhs[#lhs + 1] = build(tn, src, lang); cn = true
                    end
                end
                if not cn then all = false end
            end
        end
        if all and #lhs > 0 then return { lhs = lhs, rhs = {} } end
    end
    if ASSIGN[t] then
        local left, right, lpos, rpos = assign_sides(node, src)
        local lhs, rhs = {}, {}
        local abindf, abids, awrapt = binderset(lang)
        for _, tn in ipairs(lpos or list_children(left)) do
            -- a declaration MODIFIER in a target list is not a target (CART-0234)
            if is_modifier(lang, tn) then goto nexttarget end
            -- ★ AN ASSIGNMENT TARGET CAN BE A PATTERN TOO — `[a, b] = [b, a]` (CART-0358).
            -- du keys on the PATTERN node, so it covers the declarator, the assignment and
            -- a js `catch` alike; the IR has three separate construction paths, and fixing
            -- only the declarator one made the gate WORSE, not better: du started defining
            -- these binders while the IR still READ them, so `binder:expression_statement`
            -- ROSE by 37 on ghost. Fixing one side of a shared error moves the number the
            -- wrong way — the disagreement is the thing to drive to zero, not either side.
            --
            -- ★ AND THE TARGET CAN BE PARENTHESISED: `({body: b} = await agent…)` is the
            -- idiomatic way to destructure into EXISTING bindings, because a statement may
            -- not begin with `{`. du never noticed — its walk descends every child and
            -- meets the pattern regardless of what wraps it — so the wrapper stayed
            -- invisible until the IR had to find that same node BY POSITION. A structural
            -- walk and a positional read do not fail on the same inputs, which is exactly
            -- what makes the two-implementation gate worth running.
            while awrapt and tn and tn:type() == awrapt do
                local inner = tn:named_child(0)
                if not inner then break end
                tn = inner
            end
            if abindf and abindf[tn:type()] then
                local bn, br = require('cartograph.flow')
                    .pattern_binders(tn, abindf, abids)
                for _, x in ipairs(bn) do lhs[#lhs + 1] = build_binder(x, src, lang) end
                for _, x in ipairs(br) do rhs[#rhs + 1] = build(x, src, lang) end
            else
                lhs[#lhs + 1] = build(tn, src, lang)
                -- a COMPOUND operator reads its target too (bash `a+=x`, CART-0433)
                if compound_tok(node, src) then rhs[#rhs + 1] = build(tn, src, lang) end
            end
            ::nexttarget::
        end
        for _, vn in ipairs(rpos or list_children(right)) do rhs[#rhs + 1] = build(vn, src, lang) end
        return { lhs = lhs, rhs = rhs }
    end
    -- control heads carry a condition (the switched value for go switch)
    -- (a go SEND `ch <- v` is no head: its `value` is only half of it, and taking it as the condition dropped the
    -- channel, which du reads — missing:send_statement on every send, CART-2261. The default below builds both)
    local cond = t ~= 'send_statement' and (node:field('condition')[1] or node:field('value')[1]) or nil
    if cond then return { lhs = {}, rhs = {}, cond = build(cond, src, lang) } end
    if RET[t] then
        local rhs = {}
        for _, c in tsutil.inext, node, -1 do
            for _, vn in ipairs(list_children(c)) do
                if vn:named() and not tsutil.is_comment(vn) then rhs[#rhs + 1] = build(vn, src, lang) end
            end
        end
        return { lhs = {}, rhs = rhs }
    end
    -- default: a bare expression statement (a call, etc.) — the whole node is a value
    return { lhs = {}, rhs = { build(node, src, lang) } }
end

-- ── traversal + predicates ─────────────────────────────────────────────────
-- visit every expr node in a tree (pre-order)
--- THE ONE PLACE THAT SAYS WHICH FIELDS OF A NODE ARE ITS CHILDREN (CART-0882).
--- Extracted verbatim out of `walk`, which now CONSUMES it -- so this is not a
--- new authority, it is the old one with a name. Every existing test of `walk`,
--- `is_pure`, `allocates` and `reads_content` is therefore a test of this table.
---
--- ★★ WHY IT WAS EXTRACTED. The enumeration below has been WRONG BY OMISSION
--- TWICE, both times SILENTLY: `assign` (CART-0743 -- `is_pure`, "the single
--- safety gate for every key-equality lint", answered PURE for `x = f()`), and
--- zig's `type` (90 reads and 73 names vanished; THE FIXTURE SUITE STAYED
--- GREEN). A second consumer that needed one-level children would have copied
--- it -- and A COPIED WALKER IS A COPIED BUG (CART-0746, tools/probe.lua's
--- reason for existing). The algebra driver needs exactly that, so the fix is
--- one source, not a careful copy.
---
--- ⚠ IT DESCENDS `t`/`v` AND NOT `kids` FOR `assign`, deliberately -- see the
--- note in that branch below; changing it would silently re-point every
--- identity-keyed consumer at a twin node.
---
--- ⚠⚠ NIL CHILDREN ARE SKIPPED, NOT HELD AS EMPTY SLOTS. For a WALK that is
--- correct and was always the behaviour. For a POSITION LENS it is not: with
--- `e.b` nil on an `index`, `e.i` becomes child 1 rather than child 2, so a path
--- recorded against one node does not address the same place on another. Any
--- lens built over this must decide that question explicitly rather than inherit
--- it -- recorded here because it is invisible at the call site.
local function children(e, out)
    out = out or {}
    if not e then return out end
    local k = e.k
    if k == 'field' then out[#out + 1] = e.b
    elseif k == 'index' then out[#out + 1] = e.b; out[#out + 1] = e.i
    elseif k == 'call' then
        out[#out + 1] = e.f
        for _, a in ipairs(e.a) do out[#out + 1] = a end
    elseif k == 'un' then out[#out + 1] = e.e
    elseif k == 'bin' then out[#out + 1] = e.l; out[#out + 1] = e.r
    -- ★★ AND `assign` BELONGS HERE TOO — IT WAS THE SOUNDNESS BUG (CART-0743).
    -- `walk` is what `is_pure` is built on, and `is_pure` is documented as "the
    -- single safety gate for every key-equality lint (comparing two
    -- side-effecting operands is unsound)". Without this line an `assign` is a
    -- LEAF to the walk, so `x = f()` in expression position contains no `call`
    -- that is_pure can see and it answers PURE. `allocates` and `reads_content`
    -- are built on the same walk and were blind the same way.
    --
    -- ★ IT DESCENDS `t`/`v` AND NOT `kids`, deliberately. Both exist and hold
    -- the same two halves, but a bare declaration builds its `kids` entry as a
    -- SECOND node with the same content, so a kids-walk visits a twin of `e.t`
    -- rather than `e.t` itself. Same counts, different identity — and identity
    -- is exactly what a `walk` callback is entitled to key on.
    elseif k == 'assign' then out[#out + 1] = e.t; out[#out + 1] = e.v
    -- ★ `fn` DESCENDS ITS KIDS, AND ONLY A NON-BOUNDARY CLOSURE HAS ANY
    -- (CART-0928). The opaque `{k='fn'}` — every closure on every shipped spec
    -- today — carries no kids and stays a LEAF here, which is the alignment the
    -- self-gate depends on. Omitting it would make the new branch a SILENT NO-OP:
    -- a kind holding `kids` that nothing descends is a VANISHED READ.
    elseif k == '?' or k == 'table' or k == 'pair' or k == 'type' or k == 'fn' then
        -- ★ `type` BELONGS HERE OR ITS CONTENTS VANISH. Caught by measurement,
        -- not by the suite: adding the kind without this line lost 90 reads and
        -- 73 names on the zig corpus, because zig's `[N]Air` array type carries
        -- a real element-type READ in its kids and nothing descended into them.
        -- A kind that holds `kids` and is absent from this list is a VANISHED
        -- READ — the one thing the closed schema exists to prevent — and it is
        -- silent: the fixture suite stayed green through it.
        for _, c in ipairs(e.kids or {}) do out[#out + 1] = c end
    end
    return out
end

local function walk(e, fn)
    if not e then return end
    fn(e)
    for _, c in ipairs(children(e)) do walk(c, fn) end
end
M.walk = walk

--- One level of children, in walk order. The algebra driver (tools/algebradrive.lua)
--- reads it to build positional terms; see the nil-slot warning above.
function M.children(e) return children(e) end

--- canonical STRUCTURAL key — equal keys ⟺ structurally-identical expressions.
--- Order-sensitive (commutativity is a later refinement). ALLOCATIONS (table/fn)
--- get a constant opaque key; equality-based consumers MUST gate on `is_pure`
--- (two `{}` are NOT the same value). The free CSE identity once folded.
function M.key(e)
    if not e then return '_' end
    local k = e.k
    if k == 'lit' then return 'L' .. e.ty .. ':' .. tostring(e.v) end
    if k == 'name' then return 'N' .. e.n end
    if k == 'field' then return (e.method and 'M' or 'F') .. M.key(e.b) .. '.' .. e.n end
    if k == 'index' then return 'I' .. M.key(e.b) .. '[' .. M.key(e.i) .. ']' end
    if k == 'call' then
        local parts = {}
        for _, a in ipairs(e.a) do parts[#parts + 1] = M.key(a) end
        return 'C' .. M.key(e.f) .. '(' .. table.concat(parts, ',') .. ')'
    end
    if k == 'un' then return 'U' .. e.op .. M.key(e.e) end
    if k == 'bin' then return 'B' .. e.op .. '(' .. M.key(e.l) .. ',' .. M.key(e.r) .. ')' end
    if k == 'pair' then
        return 'P' .. M.key(e.key) .. ':' .. (e.val and M.key(e.val) or '')
    end
    -- ★ A TYPE MUST KEY BY ITS NAME OR EVERY TYPE IS THE SAME TYPE. `type` sets
    -- no `.t`, so without this it fell to the generic branch below and keyed as
    -- `?()` — and a bare named type has NO KIDS, so `new Foo()` and `new Bar()`
    -- would be STRUCTURALLY IDENTICAL to CSE and to the clone index. Exactly the
    -- hazard the `assign` case above records, one kind later.
    if k == 'type' then
        local ps = {}
        for _, c in ipairs(e.kids or {}) do ps[#ps + 1] = M.key(c) end
        return 'Y' .. (e.n or (e.prim and '#prim') or '') .. '(' .. table.concat(ps, ',') .. ')'
    end
    if k == 'assign' then
        -- ⚠ `t` IS THE TARGET EXPRESSION HERE, NOT A TYPE STRING. The builder writes
        -- `{ k = 'assign', t = T, v = V }`, and clones.lua carries this warning twice —
        -- so the hazard was known and this function was never given the case. An assign
        -- therefore fell through to the generic branch below and concatenated a table.
        -- ★ MEASURED FROM A USER'S FEEDBACK: pressing Tab to the `lints` lens on a bash
        -- function threw, and it was 267 of testssl.sh's 395 functions — every one whose
        -- body holds an assignment in EXPRESSION position, which in bash is most of them.
        -- Lua never hit it because its assignments are statements the flow layer owns.
        return 'A' .. M.key(e.t) .. '=' .. M.key(e.v)
    end
    if k == 'table' then return 'T' end
    if k == 'fn' then return 'Fn' end
    if k == 'vararg' then return 'V' end
    local parts = {}
    for _, c in ipairs(e.kids or {}) do parts[#parts + 1] = M.key(c) end
    -- ⚠ AND THE FALLBACK MUST NOT ASSUME `t` IS A STRING. It is one for every kind the
    -- harvest does not model, and NOT for `assign` — the case above. Guarding here as
    -- well is the difference between one missing case and every future kind whose `t`
    -- holds something else taking a pane down with it.
    return '?' .. (type(e.t) == 'string' and e.t or '')
        .. '(' .. table.concat(parts, ',') .. ')'
end

--- the DOTTED path of a name/field chain (`vim.api.nvim_x`), or nil if it isn't a
--- pure name.field.field… chain (an index/call/etc. in the way → nil).
function M.dotted(e)
    if not e then return nil end
    if e.k == 'name' then return e.n end
    if e.k == 'field' then
        local b = M.dotted(e.b)
        return b and (b .. '.' .. e.n) or nil
    end
    return nil
end

--- the ROOT name of a name/field/index/call chain (`vim` in `vim.api.f(x)`), or nil.
function M.rootname(e)
    if not e then return nil end
    if e.k == 'name' then return e.n end
    if e.k == 'field' or e.k == 'index' then return M.rootname(e.b) end
    if e.k == 'call' then return M.rootname(e.f) end
    return nil
end

--- The OUTERMOST dotted chains READ inside an expression — every `a.b.c` that is
--- not merely a prefix of a longer one. M.dotted answers for a whole expression and
--- returns nil the moment an index or call is in the way, so it cannot see the
--- `game.entity_prototypes` inside `game.entity_prototypes["x"]`; this walks in and
--- reports the chains it finds. Descent STOPS at a hit, so prefixes (`game`) are not
--- reported alongside the chain that contains them.
---
--- THE CALLEE POSITION IS NOT A READ, and is skipped. `string.find(x)` is a CALL —
--- the call surface already holds it — so including it here would make the two
--- surfaces overlap and neither could be reported as evidence of its own kind. What
--- remains is precisely "names touched but not invoked", which is the class the
--- call-derived surface can never see. Arguments ARE read, so they descend.
---
--- The traversal lives here because this layer owns the closed schema: a consumer
--- hand-rolling the `k` cases would be a second place to update when it changes.
function M.dotted_reads(e, out)
    out = out or {}
    if not e then return out end
    local d = M.dotted(e)
    if d and d:find('%.') then out[#out + 1] = d; return out end
    if e.k == 'field' then M.dotted_reads(e.b, out)
    elseif e.k == 'index' then M.dotted_reads(e.b, out); M.dotted_reads(e.i, out)
    elseif e.k == 'call' then
        -- e.f (the callee) deliberately NOT descended: see above
        for _, a in ipairs(e.a or {}) do M.dotted_reads(a, out) end
    elseif e.k == 'un' then M.dotted_reads(e.e, out)
    elseif e.k == 'bin' then M.dotted_reads(e.l, out); M.dotted_reads(e.r, out)
    -- ★ BOTH HALVES, TARGET INCLUDED (CART-0743). This collects dotted names for
    -- the EXTERNAL SURFACE, and `externals.lua` already walks a row's `lhs` with
    -- this function for exactly that reason: writing `global.foo` puts it on the
    -- surface as surely as reading it. So unlike `expr_reads` below, an assign's
    -- target is NOT skipped here — the two functions answer different questions
    -- about the same node, which is why one blanket rule would have been wrong.
    elseif e.k == 'assign' then M.dotted_reads(e.t, out); M.dotted_reads(e.v, out)
    -- `fn` for the reason given in `children` (CART-0928), and a dotted name inside a
    -- DESCENDED closure is on the external surface as surely as one written beside it.
    elseif e.k == '?' or e.k == 'table' or e.k == 'pair' or e.k == 'type'
        or e.k == 'fn' then
        for _, c in ipairs(e.kids or {}) do M.dotted_reads(c, out) end
    end
    return out
end

--- PURE = no call / allocation / unknown / vararg anywhere. The single safety gate
--- for every key-equality lint (comparing two side-effecting operands is unsound).
function M.is_pure(e)
    local pure = true
    walk(e, function (n)
        if n.k == 'call' or n.k == 'table' or n.k == 'fn' or n.k == '?' or n.k == 'vararg' then
            pure = false
        end
    end)
    return pure
end

--- ALLOCATES = does evaluating this expression create a fresh-identity object
--- (a table constructor, a closure, or a KNOWN_ALLOC call)? Subsumes optimize's
--- `{`/`function` text scan + alloc-callee line map, structurally.
function M.allocates(e)
    local yes = false
    walk(e, function (n)
        if n.k == 'table' or n.k == 'fn' then yes = true
        elseif n.k == 'call' then
            -- base name of the callee (name / field selector)
            local base = (n.f.k == 'name' and n.f.n) or (n.f.k == 'field' and n.f.n)
            if base and KNOWN_ALLOC[base] then yes = true end
        end
    end)
    return yes
end

--- READS-CONTENT = does it structurally read a container's contents (index / field /
--- length)? These are values a mutation elsewhere can change (du can't see them) —
--- what optimize's `[%[%]#]` scan approximated. A pure MODULE receiver (string in
--- string.format) is exempt STRUCTURALLY: a field whose base is a bare name used as
--- a call target isn't a content read. INC 1 keeps it simple: any field/index/`#`.
--- The pure TRAVERSAL, exported (CART-0280) so a consumer walking for a construct does not
--- have to reimplement it. Every duplicate walker in this codebase has eventually disagreed
--- with the original about one node kind; there is one walk.
---
--- ★★ THAT SENTENCE WAS ALREADY HERE AND IT DID NOT STOP ANYTHING (CART-0758). In one day
--- SIX throwaway probes hand-rolled the descent, and the copy was wrong in BOTH DIRECTIONS:
---   UNDER  `ipairs({ e.a, e.kids })` leaves a NIL HOLE at index 1, so ipairs stops before
---          its first iteration and `kids` is NEVER walked — only `call` nodes descend.
---          jquery's `?` count read 1133 where the true figure is 13272 (CART-0746).
---   OVER   the fix for that walked `key`/`val` from a key list AND `e.kids` — but a `pair`
---          CARRIES `kids = { key, val }`, so `{ a = 1, b = 2 }` reported EIGHT literals
---          where there are four.
--- ⚠ THE WARNING WAS NOT THE PROBLEM; REACHABILITY WAS. The copies happened in scratch files
--- that never open this one. `tools/probe.lua` exists so this walk is available over a whole
--- corpus WITHOUT writing a file — reach for it before writing a throwaway.
function M.walk(e, fn) return walk(e, fn) end

function M.reads_content(e)
    local yes = false
    walk(e, function (n)
        if n.k == 'field' or n.k == 'index' then yes = true
        elseif n.k == 'un' and n.op == '#' then yes = true end
    end)
    return yes
end

-- identifier-leaf READS of one expression, du-faithfully: a `name` is a read; a
-- dot/method field SELECTOR counts (du counts the `k` identifier in `a.k`); an
-- allocation/`?` recurses its operands. This is the leaf census the self-gate
-- reconciles with du — NOT the semantic variable set (a field selector isn't a var).
local target_reads -- fwd: an `assign`'s target is a DEF, and target_reads knows the rule
local function expr_reads(e, acc)
    if not e then return end
    local k = e.k
    if k == 'name' then if not e.kw then acc[e.n] = true end -- (a keyword callee is no read, CART-1895)
    elseif k == 'field' then
        expr_reads(e.b, acc)
        -- the SELECTOR counts only where du counts it — `selid`, decided at build time
        -- from the grammar (CART-0402). Unconditionally counting it was 88% of the cpp
        -- census: `a->action_para` reported a read of `action_para`, which du has never
        -- claimed and which is not a variable in any of these languages.
        if e.selid and e.n and e.n ~= '' then acc[e.n] = true end
    elseif k == 'assign' then target_reads(e.t, acc); expr_reads(e.v, acc)
    elseif k == 'index' then expr_reads(e.b, acc); expr_reads(e.i, acc)
    elseif k == 'call' then expr_reads(e.f, acc); for _, a in ipairs(e.a) do expr_reads(a, acc) end
    elseif k == 'un' then expr_reads(e.e, acc)
    elseif k == 'bin' then expr_reads(e.l, acc); expr_reads(e.r, acc)
    -- ★ `fn` DESCENDS ITS KIDS, AND ONLY A NON-BOUNDARY CLOSURE HAS ANY
    -- (CART-0928). The opaque `{k='fn'}` — every closure on every shipped spec
    -- today — carries no kids and stays a LEAF here, which is the alignment the
    -- self-gate depends on. Omitting it would make the new branch a SILENT NO-OP:
    -- a kind holding `kids` that nothing descends is a VANISHED READ.
    elseif k == '?' or k == 'table' or k == 'pair' or k == 'type' or k == 'fn' then
        for _, c in ipairs(e.kids or {}) do expr_reads(c, acc) end
    end
    -- lit / vararg: no leaf reads. An OPAQUE `fn` has none either — but a descended
    -- one does, which is why it moved up into the branch above (CART-0928).
end

-- the READS of an lhs TARGET: a plain name is a DEF (not read); a field/index target
-- reads its base + key + selector (`t.k = v` reads t and the selector k).
function target_reads(e, acc)
    if not e then return end
    if e.k == 'name' then return end -- pure def
    expr_reads(e, acc)
end

--- the identifier leaves READ by a whole row (rhs values + lhs target bases/keys +
--- condition). Equals `row.use ∪ row.rmw` when the harvest is faithful (the gate).
--- @return string[] (sorted)
function M.reads(row)
    local acc = {}
    for _, e in ipairs(row.rhs or {}) do expr_reads(e, acc) end
    for _, e in ipairs(row.lhs or {}) do target_reads(e, acc) end
    if row.cond then expr_reads(row.cond, acc) end
    local out = {}
    for n in pairs(acc) do out[#out + 1] = n end
    table.sort(out)
    return out
end

--- names semantically READ (a field selector is NOT a variable) — for lints / eval env.
function M.names(row)
    local acc = {}
    local function vars(e)
        if not e then return end
        local k = e.k
        if k == 'name' then if not e.kw then acc[e.n] = true end -- (a keyword callee is no variable, CART-1895)
        elseif k == 'field' then vars(e.b)
        elseif k == 'index' then vars(e.b); vars(e.i)
        elseif k == 'call' then vars(e.f); for _, a in ipairs(e.a) do vars(a) end
        elseif k == 'un' then vars(e.e)
        elseif k == 'bin' then vars(e.l); vars(e.r)
        -- ★ A PLAIN-NAME TARGET IS A DEF, NOT A READ (CART-0743) — the same rule
        -- this function already applies to a row's `lhs` two lines below, and to
        -- an assign in EXPRESSION position it was applying nothing at all. A
        -- field or index target IS read (`t.k = v` reads t), so it descends.
        elseif k == 'assign' then
            if e.t and e.t.k ~= 'name' then vars(e.t) end
            vars(e.v)
        -- `fn` for the reason given in `children` (CART-0928): opaque = leaf.
        elseif k == '?' or k == 'table' or k == 'pair' or k == 'type' or k == 'fn' then
            for _, c in ipairs(e.kids or {}) do vars(c) end
        end
    end
    for _, e in ipairs(row.rhs or {}) do vars(e) end
    for _, e in ipairs(row.lhs or {}) do if e.k ~= 'name' then vars(e) end end
    vars(row.cond)
    local out = {}
    for n in pairs(acc) do out[#out + 1] = n end
    table.sort(out)
    return out
end

--- EVAL — the VM's value layer, INC-1 minimal: fold LITERALS and pure operations
--- over them (arith / comparison / concat / and-or / not / unary minus). ⊤ (returns
--- nil) for anything with a name, call, allocation, or unmapped op. Grows into
--- const-fold steps 2/4 ([[cartograph-const-fold]]) and the VM.
--- @return boolean known, any value  (value may be M.NIL for a known-nil)
function M.eval(e)
    if not e then return false end
    if e.k == 'lit' then
        if e.ty == 'str' then
            -- strip one layer of matching quotes for value comparison; leave raw if odd
            local s = e.v or ''
            local q = s:sub(1, 1)
            if (q == '"' or q == "'") and s:sub(-1) == q and #s >= 2 then return true, s:sub(2, -2) end
            return true, s
        end
        return true, e.v
    end
    if e.k == 'un' then
        local ok, v = M.eval(e.e)
        if not ok then return false end
        if e.op == 'not' or e.op == '!' then return true, not (v and v ~= NIL) end
        if e.op == '-' then if type(v) == 'number' then return true, -v end end
        return false
    end
    if e.k == 'bin' then
        local okl, l = M.eval(e.l)
        -- short-circuit and/or need only sometimes evaluate the right
        if e.op == 'and' then
            if not okl then return false end
            if not (l and l ~= NIL) then return true, l end -- falsy → l
            return M.eval(e.r)
        end
        if e.op == 'or' then
            if not okl then return false end
            if l and l ~= NIL then return true, l end -- truthy → l
            return M.eval(e.r)
        end
        local okr, r = M.eval(e.r)
        if not (okl and okr) then return false end
        local op = e.op
        if op == '..' then
            local ls = (l == NIL) and nil or l; local rs = (r == NIL) and nil or r
            if (type(ls) == 'string' or type(ls) == 'number')
                and (type(rs) == 'string' or type(rs) == 'number') then
                return true, tostring(ls) .. tostring(rs)
            end
            return false
        end
        if op == '==' then return true, l == r end
        if op == '~=' or op == '!=' then return true, l ~= r end
        if type(l) == 'number' and type(r) == 'number' then
            if op == '+' then return true, l + r end
            if op == '-' then return true, l - r end
            if op == '*' then return true, l * r end
            if op == '/' then if r ~= 0 then return true, l / r end return false end
            if op == '%' then if r ~= 0 then return true, l % r end return false end
            if op == '<' then return true, l < r end
            if op == '<=' then return true, l <= r end
            if op == '>' then return true, l > r end
            if op == '>=' then return true, l >= r end
        end
        return false
    end
    return false -- name / call / field / index / table / fn / vararg / '?'
end

-- truthiness of an eval result (lua semantics: nil and false are falsy)
function M.truthy(v) return v ~= nil and v ~= false and v ~= NIL end

-- ── on-demand entry (INC 1: re-parse + rebuild; not folded) ────────────────
local ts = require('cartograph.providers.treesitter')
local spec = ts.spec
-- THE FUNCTION-NODE set fn_node walks up to. A language whose function node is not
-- in it gets NO expression records at all, however complete the rest of the layer is —
-- which is how ruby came to have 2104 flow records and zero expression ones
-- (CART-0228): its nodes are `method` / `singleton_method`, and neither was listed.
--
-- ★ IT USED TO BE A HARDCODED UNION, and a union is the wrong shape for a
-- per-language set: it is right for whichever language you last checked and
-- silently partial for the rest. Measured on the sampled def population it named
-- 0% of haskell, 0% of scheme, 35% of javascript, 66% of typescript, 87% of java
-- and 99% of rust — and it DISAGREED with the provider, which was already reading
-- `spec.fn_types` for the same question, so two modules gave two answers about
-- which function encloses the same node. Now there is one owner per language and
-- the spec audit checks it (CART-0306).
-- ★★ THE SUPPORT FILTER IS OURS; THE LANGUAGE IS NOT (CART-0410). This used to be a
-- private ext→lang table, i.e. A SECOND COPY OF THE ANSWER — the same defect the
-- comment directly above describes for fn_types, one field over. It cost a real bug:
-- the provider and this module both decided what a file's language is, so nothing
-- could make them disagree LOUDLY, and when `.h` turned out to be wrong it was wrong
-- in two places independently.
--
-- ★ AND THE OWNER IS `parse_lang`, NOT `lang_of`. lang_of folds typescript/tsx into
-- the javascript RESOLUTION family; this module RE-PARSES, and TS syntax errors out
-- under the JS grammar. VERIFIED EXT-BY-EXT before the swap: the old table agreed
-- with parse_lang on all 27 registered extensions and with lang_of on 25 — the two
-- exceptions being exactly .ts and .tsx. So this substitution is behaviour-identical
-- today and, unlike the copy, follows the provider when the provider learns something.
local SUPPORTED = {} -- langs with a body-bearing flow
for lang, s in pairs(spec) do
    -- body_of is the POSITIONAL twin of body_field (CART-0305): a language that
    -- reaches its body by descent is just as supported as one that names it.
    if s.body_field or s.body_of then SUPPORTED[lang] = true end
end

--- The language to RE-PARSE `file` as, or nil when this layer does not support it.
---
--- ★ THE CONTAINER GUARD IS NOT DEFENSIVE, IT RESTORES A REFUSAL. The private table
--- this replaces was built from spec `exts`, and vue/svelte are in NO spec's exts —
--- so containers resolved to nil and this layer refused them. `parse_lang` answers
--- `javascript` for them (the SCRIPT REGION's grammar), so routing without this guard
--- would silently START parsing whole SFCs as JS. ★ MY EXT-BY-EXT VERIFICATION MISSED
--- IT BECAUSE IT ITERATED THE 27 REGISTERED SPEC EXTS — and a container is precisely
--- an extension no spec claims. A check over the wrong population, in the change that
--- exists to fix a check over the wrong population.
local function lang_of_file(file)
    if not file or ts.is_container(file) then return nil end
    local lang = ts.parse_lang(file)
    return (lang and SUPPORTED[lang]) and lang or nil
end

-- ── the one-entry parse cache (CART-0423) ──────────────────────────────────
--
-- ★ THE MEASUREMENT THAT FORCED IT. This layer re-parses the WHOLE FILE once per
-- subject, which is right for a single interactive visit and quadratic-ish for a
-- consumer that sweeps every function in a file. MEASURED: one tree-sitter parse
-- costs 21–53 BYTES OF RSS PER SOURCE BYTE — 16.9 MB for zig's InternPool.zig,
-- 564 MB for its 11 MB CodeGen.zig — and the census's growth rate inside a file
-- (16.9 MB/subject) equals the isolated per-parse cost EXACTLY, so the re-parse
-- was the whole of it. zig and odin died at 6 GB; nothing else was near.
--
-- ★★ AND THE LUA GC CANNOT SEE ANY OF IT. The allocation is tree-sitter's, C-side:
-- while RSS tripled the Lua heap FELL, 834 → 465 MB. Forcing a collection every 20
-- subjects recovered only ~30% and still died — measured, not assumed. So this could
-- never have been fixed by collecting harder; the parse had to stop happening.
--
-- ★ WHY IT IS KEYED ON CONTENT AND NOT ON A FILE PATH. A path key needs a lifetime
-- and an invalidation story, and gets one wrong the first time a buffer changes
-- under a live cockpit. Keying on the source ITSELF makes a stale hit impossible by
-- construction: identical bytes, identical tree, no lifetime to get wrong. The cost
-- is one comparison, against a parse that costs megabytes.
--
-- TWO KEYS, cheapest first. `lines` is the table `store.content` handed back: when a
-- caller holds one file's lines across its subjects (matrix's shim does, and so does
-- the census), identity alone answers and we skip the `table.concat` as well — which
-- on CodeGen.zig is an 11 MB string per subject that no longer gets built. When the
-- store returns a fresh table each call the identity misses and the STRING compare
-- still saves the parse, so a store that does not cooperate loses the concat and
-- keeps the win that matters.
--
-- ONE ENTRY, deliberately: the point is to bound retention, and holding N trees to
-- serve a walk that only ever looks at one file is the same bug in a new place.
local pc = { hit = 0, miss = 0, concat = 0, shared = 0 }

--- Drop the cached tree. A sweeping consumer calls this at a FILE BOUNDARY so the
--- outgoing tree is released BEFORE the next one is parsed, instead of holding both
--- across the handover — 564 MB of overlap on zig's largest file.
---
--- Returns the SOURCE BYTES just released, which is the only honest proxy a caller has
--- for how much C-side memory is now collectable: the Lua GC cannot see a tree-sitter
--- tree (measured: heap 1.4 MB while RSS grew 337 MB), so a consumer deciding when to
--- collect has to count what the GC will not.
---@return integer bytes  source bytes of the dropped tree, 0 if nothing was cached
function M.parse_release()
    local n = pc.src and #pc.src or 0
    pc.lines, pc.src, pc.lang, pc.root, pc.parser = nil, nil, nil, nil, nil
    return n
end

--- Cache counters, so a consumer can PROVE the cache engaged rather than assume it.
--- A silent no-hit degrades to exactly the old behaviour, which is the failure mode
--- this codebase keeps paying for — so the number is reportable.
function M.parse_stats() return { hit = pc.hit, miss = pc.miss, concat = pc.concat, shared = pc.shared } end -- (shared: a miss served by the extractor's tree, CART-1890)

--- The tree ROOT for `src`, reusing the cached tree when the bytes are identical.
--- `lines` is optional and only ever a FAST PATH — the string compare is the truth.
local function parse_root(src, lang, lines, packs)
    local pkey = packs and table.concat(packs, ',') or ''
    if pc.root and pc.lang == lang and pc.packs == pkey and (
            (lines ~= nil and rawequal(pc.lines, lines)) or pc.src == src) then
        pc.hit = pc.hit + 1
        return pc.root
    end
    pc.miss = pc.miss + 1
    -- a tree the process already holds (the extractor's, shared through parsecache) costs nothing to reuse; this
    -- cache's own bounded parse is only for a text nobody parsed — peek never parses, so the bound still holds
    local view = require('cartograph.parseview').view(src, lang)
    local shared = require('cartograph.parsecache').peek(view, lang)
    -- ★ AND UNDER THE FILE'S OWN BYTES (CART-1890): `src` is store.content's lines joined, which lose the file's final
    -- newline, while the extractor put its tree under the bytes it read — for nearly every file the keys differed, and
    -- the tree the process held was parsed again. The tree of src .. '\n' is src's with a longer root: every node inside
    -- the text has the same range, and it is the tree extraction itself read (a CRLF file still misses: readfile drops
    -- the CRs)
    if not shared and src ~= '' then
        local vnl = require('cartograph.parseview').view(src .. '\n', lang)
        shared = require('cartograph.parsecache').peek(vnl, lang)
        if shared then view = vnl end
    end
    -- release BEFORE parsing: two trees alive at once is the peak we are cutting
    M.parse_release()
    -- (CART-0404, below: a shared tree the repair would change is no hit) — and the repair is the one EXTRACTION ran:
    -- the base spec composed over the graph's packs (CART-0441), not the base alone, which misses a pack's macros
    local eff = require('cartograph.providers.treesitter').effective_spec(lang, packs)
    local rep = eff and eff.src_repair
    if shared and not (rep and rep(shared, view)) then -- (held here as the current entry; parsecache owns the tree, so there is no parser to keep)
        pc.shared = pc.shared + 1
        pc.lines, pc.src, pc.lang, pc.root, pc.parser, pc.packs = lines, src, lang, shared, false, pkey
        return shared
    end
    local ok, parser = pcall(vim.treesitter.get_string_parser, view, lang)
    if not ok then return nil end
    local tree = parser:parse()[1]
    local root = tree and tree:root() or nil
    if not root then return nil end
    -- ★ THE EXTRACTOR'S SOURCE REPAIR, HERE TOO (CART-0404). Extraction re-parses a file its grammar demonstrably
    -- misread (spec.src_repair: cpp's macro between `class` and its name, which turns the class BODY into a
    -- function's), and this re-parse did not — so `fn_node` found the wreck's function around a method and
    -- flow.build ran over a CLASS BODY: `friend class X;`, `using T = …;`, `HeapBase& heap_;` became statements the
    -- IR read and du defined (v8: 472 distinct `binder:declaration` rows, 360 of them `friend`). Same fixpoint bound.
    if rep then
        local text = view
        for _ = 1, 4 do
            local fixed = rep(root, text)
            if not fixed then break end
            local okr, p2 = pcall(vim.treesitter.get_string_parser, fixed, lang)
            local t2 = okr and p2:parse()[1]
            if not t2 then break end
            text, parser, root = fixed, p2, t2:root()
        end
    end
    -- the PARSER is kept alive alongside the root: a TSNode is only valid while its
    -- tree is, and the tree's owner is the parser
    pc.lines, pc.src, pc.lang, pc.root, pc.parser, pc.packs = lines, src, lang, root, parser, pkey
    return root
end

--- The source for `node`, skipping the concat when the cached tree already holds it.
--- Returns (src, lines) — `src` is nil only when the file is unreadable, which the
--- caller must keep distinguishing from an empty one.
---
--- ★ THE ONE ASSUMPTION THE "no stale hit" CONSTRUCTION RESTS ON. The string compare is
--- exact and needs nothing; the `rawequal` fast path additionally assumes a store never
--- re-serves the SAME table with DIFFERENT bytes. VERIFIED for every store that exists:
--- `store.content` keys its cache on the transport stamp and replaces the entry with a
--- fresh `readfile` table when the stamp moves — it never mutates lines in place — and the
--- matrix/census shims re-read into a new table per file. So identity inherits exactly
--- store.content's stamp guarantee, no weaker. A future store that hands back a mutated
--- buffer-backed table would break this path and only this path.
local function file_src(store, node)
    local lines = store.content(node)
    if lines == nil then return nil, nil end
    if pc.src and rawequal(pc.lines, lines) then return pc.src, lines end
    pc.concat = pc.concat + 1
    return table.concat(lines, '\n'), lines
end

--- the flow config for one language. FACTORED so `M.of` and `M.of_text` cannot
--- drift: a snippet reparsed under a different config is not a reparse of the
--- same thing, and the difference would show up as a mismatch attributed to the
--- text rather than to the harness.
local function flow_cfg(lang, s, method)
    return { pfield = s.params_field, df_ids = s.df_ids, regime = s.regime,
        ctrl = s.ctrl, preloop = s.preloop, body = s.body, clause = s.clause, -- CART-0363
        blocks = s.blocks,                          -- attached blocks (part B)
        mods = s.binding_modifiers, -- CART-0234
        binder_fields = s.binder_fields, -- destructuring/imports (CART-0358)
        pattern = s.pattern, -- pattern binding (CART-0957); FOUR cfg sites, all must agree
        name_skip = s.name_skip, -- a name that is not a variable (CART-1121)
        nonread_fields = s.nonread_fields, -- a literal key / a type's name (CART-0403)
        arith_reads = s.arith_reads, -- a bare word that is a variable by field (CART-0668)
        body_of = s.body_of, params_of = s.params_of, -- CART-0305
        fn_types = ts.flow_stop(lang), -- the STOP set, not enclosure (CART-0308)
        method = method or false,
        -- (each row's whole statement span, `at`: the renderer splices statement runs by it — the on-demand rows only,
        -- extraction's cached rows never carry it, CART-1155)
        spans = true,
        expr = function (n, ns, hint) return M.harvest_row(n, ns, hint, lang) end }
end

local function fn_node(node, root, lang)
    if not root then return nil end
    local d = root:named_descendant_for_range(at.sl(node.range), at.sc(node.range),
        at.el(node.range), at.ec(node.range))
    local fnt = ts.fn_types(lang)
    while d do if fnt[d:type()] then return d end; d = d:parent() end
    return nil
end

-- ★ THE HEADS AS READ SETS (CART-0957): per clause, the spec's pattern.paths over each argument — the names a
-- head binds WITH the path each comes from, and the constants it demands (`#iq.type = get`). A PARALLEL field:
-- fl.params stays a list of names, which dfparity, coarse and the du gate read that way.
local function head_facts(clauses, src, s)
    local paths = s.pattern and s.pattern.paths
    if not paths then return nil end
    local out = {}
    for k, c in ipairs(clauses) do
        local args = s.params_field and c:field(s.params_field)[1]
        local facts, i = {}, 0
        if args then
            for _, a in tsutil.inext, args, -1 do
                if a:named() and not tsutil.is_comment(a) then
                    i = i + 1
                    for _, f in ipairs(paths(a, src)) do f.arg = i; facts[#facts + 1] = f end
                end
            end
        end
        out[k] = { line = (select(1, c:range())) + 1, arity = i, facts = facts }
    end
    return out
end

-- the CLAUSES of a merged equation (CART-0957): the function-type nodes that START inside the node's
-- range, in order, not descending into one. Only asked when fn_node found no single enclosing node, which
-- is exactly the merged case (the range spans several sibling clauses, so their common ancestor is the
-- file). nil unless there are at least two.
local function merged_clauses(node, root, lang)
    if not root then return nil end
    local sl, el = at.sl(node.range), at.el(node.range)
    local fnt = ts.fn_types(lang)
    local out = {}
    local function walk(n)
        for _, c in tsutil.inamed, n, -1 do
            local r0, _, r1 = c:range()
            if r1 >= sl and r0 <= el then
                if fnt[c:type()] then
                    if r0 >= sl then out[#out + 1] = c end
                else walk(c) end
            end
        end
    end
    walk(root)
    return (#out > 1) and out or nil
end

--- the focused fn's flow record WITH per-row `.expr` harvested (aligned 1:1). INC 1
--- rebuilds on demand (re-parse, like narrow) — not folded, no VERSION bump.
--- @return table? { fl={stmts,params}, lang, node } or nil
function M.of(store, fn_id)
    local node = store.node and store.node(fn_id)
    if not node or not node.file then return nil end
    local lang = lang_of_file(node.file)
    if not lang or not spec[lang] then return nil end
    local s = spec[lang]
    -- `or ''` keeps M.of's existing answer for an unreadable file: an empty source
    -- parses to a childless root, fn_node finds no enclosing function, and this
    -- returns nil. of_module refuses EXPLICITLY because it would otherwise report
    -- "no statements"; here the refusal already falls out, so nothing changes.
    local src, lines = file_src(store, node)
    src = src or ''
    local root = parse_root(src, lang, lines, store.data and store.data.packs)
    local fn = fn_node(node, root, lang)
    if not fn and s.merge_equations then
        -- ★ A MERGED EQUATION HAS NO ONE NODE (CART-0957): stitch its clauses as arms of one record
        local cls = merged_clauses(node, root, lang)
        if not cls then return nil end
        local flow = require 'cartograph.flow'
        local cfg = flow_cfg(lang, s, false)
        local acc, bound = nil, {}
        for _, c in ipairs(cls) do
            acc = flow.append_clause(acc, flow.build(c, src, cfg), c, cls[1])
            for k, v in pairs(M.bound_names(c, src, s.binders) or {}) do bound[k] = v end
        end
        return { fl = acc, lang = lang, node = node, clauses = #cls, bound = bound,
            heads = head_facts(cls, src, s) }
    end
    if not fn then return nil end
    local cfg = flow_cfg(lang, s, (node.kind == 'method') and lang == 'lua')
    local flow = require 'cartograph.flow'
    local fl = flow.build(fn, src, cfg)
    return { fl = fl, lang = lang, node = node,
        bound = M.bound_names(fn, src, s.binders),
        heads = s.pattern and head_facts({ fn }, src, s) or nil,
        -- (the function's tree and its source, for a reader of a construct the IR does not lower — prototypes'
        -- loop binder inside a data-stage function, CART-0648)
        fn = fn, src = src }
end

--- The 1-based FILE lines extract.plan frames a function with (CART-2094): `fn_start`, the definition's first line,
--- and `body_end`, the body's LAST line — where the last statement's span stops.
---
--- ★ body_end WAS `at.el(range)`, a 0-based value in a 1-based field. It came out right only by accident: in a grammar
--- that closes a body with a token on its own line (lua `end`, a brace) the 0-based closer row IS the 1-based line
--- above it. Python has no closer, so the pun dropped the body's last line: a statement ending there was extracted
--- without its continuation, and a selection covering it was refused as "ends inside a body".
---
--- So it is read off the TREE, not the range: the end row of the body node's last named child (a comment counts, as it
--- did, and so does one after the body before its closer), with the body found by flow's own `body_node`. Re-parses through the one-entry cache `M.of` uses.
--- Refuses (nil, why) when no tree can answer — never falls back to the range.
---@return table|nil frame { fn_start = integer, body_end = integer }, string|nil why
function M.body_frame(store, fn_id)
    local node = store.node and store.node(fn_id)
    if not (node and node.file and node.range) then return nil, 'no such node' end
    local P = require 'cartograph.pos'
    local lang = lang_of_file(node.file)
    if not lang then return nil, "no tree for this file's language: the body's last line cannot be read" end
    local src, lines = file_src(store, node)
    local fn = fn_node(node, parse_root(src or '', lang, lines, store.data and store.data.packs), lang)
    if not fn then return nil, "the function is not in its file's tree" end
    local body = require('cartograph.flow').body_node(fn, spec[lang].body_of)
    local n = body and body:named_child_count() or 0
    if n == 0 then return nil, 'the function has no body statements' end
    local last = body:named_child(n - 1)
    -- a comment between the body and its closer (lua's `-- …` before `end`) is the fn's child, not the body's: the
    -- last statement's span has always reached it, so it still does
    local nx = body:next_named_sibling()
    while nx and tsutil.is_comment(nx) do last = nx; nx = nx:next_named_sibling() end
    local sr, _, er, ec = last:range()
    -- a node ending at column 0 ends on the line BEFORE (it carries that line's newline)
    if ec == 0 and er > sr then er = er - 1 end
    return { fn_start = P.line(P.of_range(node.range), 1), body_end = P.line(P.new(er, nil, 'GRAPH'), 1) }
end

--- The language `M.of` would use for a file, or nil when this layer does not
--- support it. Exported because a caller that has a FILE and needs `of_text`
--- must resolve the language the SAME way, or it verifies under a spec the
--- original was never harvested with.
---@param file string
---@return string|nil lang
function M.lang_of(file) return lang_of_file(file) end

--- The language's spec MODULE (`cartograph.spec.<lang>`) -> spec | nil. ★ ONE LOADER (CART-1156): seven analyses spelled
--- `pcall(require, 'cartograph.spec.' .. lang)` and read ANY error as "this language has no spec", so a spec that raised
--- on load — or failed for want of its OWN dependency — made the analysis go on blind (hoistsetup's an EMPTY spec, the
--- quietest version). Here only the module's own absence is nil; everything else raises. Stateless: `require` memoizes
--- a hit, and a caller that wants a miss memoized keeps its own memo (a module-level one would be worker-shared state).
--- ⚠ NOT the extractor's registry (`providers.treesitter.spec`): that also holds DERIVED entries (typescript = the
--- javascript table) with no module of their own, which every caller of this read as nil before it existed.
---@param lang string|nil
---@return table|nil spec
function M.spec_module(lang)
    if not lang or lang == '' then return nil end
    -- (the discriminator is cartograph.modload's, shared with the profile / ecosystem loaders — CART-2379)
    local sp = require('cartograph.modload').require('cartograph.spec.' .. lang)
    return type(sp) == 'table' and sp or nil
end

--- The statement sequence of the FIRST function in a source STRING — the same
--- shape `M.of` returns, so `.fl.stmts[i].expr` and `clones.fn_rows` read it
--- identically.
---
--- ★★★ THIS IS THE ARROW A REPARSE ORACLE NEEDS (CART-0893). Everything else in
--- this layer starts from a STORE NODE, which means a round-trip check —
--- render text, read it back, compare to what it was built from — had nowhere to
--- put the text. `flow.build` never wanted a store: it takes a node, a source
--- string and a config, and `M.of` only used the store to find the file, its
--- text and its language. So the snippet path is the same machinery with those
--- three supplied directly.
---
--- ⚠ IT PARSES DIRECTLY, NOT THROUGH `parse_root`. That cache holds ONE entry
--- and releases the previous tree on a miss, so verifying a snippet would evict
--- the live file's parse and the next real query would pay for it. A snippet is
--- a one-shot: it should not disturb a cache sized for the file being read.
---
--- ⚠ A TREE WITH AN ERROR NODE IS A REFUSAL, not a parse. That is the whole
--- point at the oracle's altitude: substituting into text buys nothing about
--- surface the IR erased inside a hole, and the failure mode is text that looks
--- well-formed and is not (THE BRACKET BUG in clones.render, 5.3% of renders on
--- our own tree).
---@param src string   source text containing one function
---@param lang string  the language name, as `ts.parse_lang` reports it
---@param opts table|nil { method = true for a lua method body }
---@return table|nil eo { fl, lang }, string|nil why
function M.of_text(src, lang, opts)
    if type(src) ~= 'string' or src == '' then return nil, 'no text' end
    if not lang or not spec[lang] then
        return nil, 'no expression spec for ' .. tostring(lang)
    end
    local okp, parser = pcall(vim.treesitter.get_string_parser, require('cartograph.parseview').view(src, lang), lang)
    if not okp or not parser then return nil, 'no parser for ' .. tostring(lang) end
    local okt, trees = pcall(parser.parse, parser)
    if not okt or not trees or not trees[1] then return nil, 'the text did not parse' end
    local root = trees[1]:root()
    if root:has_error() then
        return nil, 'the text does not parse cleanly — the grammar rejects it'
    end
    local fnt = ts.fn_types(lang)
    local function find(n)
        if fnt[n:type()] then return n end
        for _, c in tsutil.inamed, n, -1 do
            local r = find(c); if r then return r end
        end
    end
    local fn = find(root)
    if not fn then return nil, 'no function node in the text' end
    local flow = require 'cartograph.flow'
    local ok, fl = pcall(flow.build, fn, src, flow_cfg(lang, spec[lang], opts and opts.method))
    if not ok or not fl then return nil, 'the flow layer refused the text' end
    return { fl = fl, lang = lang }
end

--- A MODULE's TOP-LEVEL statement sequence, harvested with the same machinery.
--- Same shape as M.of, so a consumer reads `.fl.stmts[i].expr` identically.
---
--- WHY THIS EXISTS. `M.of` is function-scoped: it locates the enclosing function
--- node and walks its body, so it returns nil for a module. That is the whole
--- reason config-as-code is invisible to the expression layer — MEASURED on a
--- Factorio 1.1 mod, `harvest_row` parses 344/344 of its field-shaping
--- assignments perfectly while the graph represents 0, and **249 of those sites
--- (72%) are module top level**: every prototype, every `data:extend` argument,
--- every `deepcopy(base)` + field-override sequence. Not a parser gap and not
--- Factorio-specific — a Rails initializer and a webpack config are the same
--- shape ([[cartograph-bench]] item 0).
---
--- A SEPARATE ENTRY, not a widening of M.of, deliberately: exprlint / optimize /
--- untangle / hoistclosure take the FOCUSED node, so teaching M.of about modules
--- would silently start analyzing module top-level code in four analyzers at
--- once — a lint-output change nobody measured. Module-level analysis is opt-in;
--- each consumer migrates with its own gate check.
---
--- Nested function bodies stay OPAQUE: a top-level `function f() … end` is one
--- row of the sequence (emit does not recurse into a non-control node), which is
--- what a module's own statement list means. Their insides are M.of's job.
--- @return table? { fl={stmts,params={}}, lang, node, bound } or nil
function M.of_module(store, mod_id)
    local node = store.node and store.node(mod_id)
    if not (node and node.file and node.kind == 'module') then return nil end
    -- the SAME resolution as M.of (one helper, one support set), so this never
    -- claims a language M.of refuses
    local lang = lang_of_file(node.file)
    if not lang or not spec[lang] then return nil end
    local s = spec[lang]
    -- a MISSING file must refuse, not report an empty module. store.content
    -- returns nil when the file is gone and a (possibly empty) table when it is
    -- readable, so the distinction lives here and nowhere else: `or {}` would
    -- concat to '', parse to a childless root, and hand back a record with zero
    -- rows — an unreadable file rendered as "this module has no statements",
    -- which is the absence-as-silence class this codebase keeps paying for.
    local src, lines = file_src(store, node)
    if not src then return nil end
    local root = parse_root(src, lang, lines, store.data and store.data.packs)
    if not root then return nil end
    local cfg = { seq = true, df_ids = s.df_ids, regime = s.regime,
        ctrl = s.ctrl, preloop = s.preloop, body = s.body, clause = s.clause, -- CART-0363
        blocks = s.blocks,                  -- THREE cfg sites; all must agree
        mods = s.binding_modifiers, -- CART-0234
        binder_fields = s.binder_fields, -- destructuring/imports (CART-0358)
        pattern = s.pattern, -- pattern binding (CART-0957); FOUR cfg sites, all must agree
        name_skip = s.name_skip, -- a name that is not a variable (CART-1121)
        nonread_fields = s.nonread_fields, -- a literal key / a type's name (CART-0403)
        arith_reads = s.arith_reads, -- a bare word that is a variable by field (CART-0668)
        expr = function (n, ns, hint) return M.harvest_row(n, ns, hint, lang) end }
    local flow = require 'cartograph.flow'
    return { fl = flow.build(root, src, cfg), lang = lang, node = node,
        bound = M.bound_names(root, src, s.binders),
        -- (the tree and its source, for a reader of a construct the IR does not lower — a generic `for` head,
        -- prototypes' loop binder, CART-0648)
        root = root, src = src }
end

-- NAME-ish leaves, across the languages that declare binders
local BINDNAME = { identifier = true, name = true, variable_name = true }

--- Names BOUND by a declared binder node inside `fn` — loop variables, chiefly.
--- Read from the TREESITTER tree, not the expression IR: the IR keeps node TYPES on
--- opaque nodes but discards FIELD names, and JS's `for (const g of t)` has binding
--- and iterated as two indistinguishable identifier children. So the tree is the only
--- place the answer exists.
---
--- THE RULE, one shape for three grammars: a binder's own direct name children are
--- bindings, plus every name inside a declared `child` container. The `body` field is
--- never descended. A declared `field` narrows the direct children to that grammar
--- field (lua's numeric `for`: `name`, not `start`/`end`/`step`, CART-1065).
--- Lua `for_generic_clause` puts them in a `variable_list`; `for_numeric_clause` has
--- the name directly. JS `for_in_statement` has it directly. PHP `foreach_statement`
--- binds through a `pair`, or directly.
---
--- IMPRECISION, deliberate and in the safe direction: where the ITERATED expression
--- is itself a bare name (`for (const g of items)`), it is collected as a binding
--- too. That can only make a genuinely external name look LOCAL, which
--- under-reports rather than over-claims. A chain or call on the right — the common
--- case, and the one that matters (`pairs(global.saved)`) — is untouched.
--- `stop` (optional): node types whose subtree is not entered below the root — a NESTED function, whose rows are not
--- the outer function's, so its loop variable cannot be the binding of any name those rows read (CART-1973).
function M.bound_names(fn, src, binders, stop)
    local out = {}
    if not (fn and binders and #binders > 0) then return out end
    local by_node = {}
    for _, b in ipairs(binders) do by_node[b.node] = b end
    -- `through`: a LIST-declared `child` is the set of pattern containers to descend, and only those — python's
    -- `for k, (a, *rest) in xs` nests a tuple_pattern and a list_splat_pattern in a pattern_list, while an attribute
    -- target (`for self.k in xs`) binds no local and its `self` must stay a read (CART-1973). A STRING `child` keeps
    -- the old rule: every name anywhere inside the container.
    local function collect_names(n, through)
        if BINDNAME[n:type()] then out[txt(n, src)] = true end
        for _, c in tsutil.inamed, n, -1 do
            if not through or BINDNAME[c:type()] or through[c:type()] then collect_names(c, through) end
        end
    end
    local function walk(n)
        local b = by_node[n:type()]
        if b then
            local through = type(b.child) == 'table' and {} or nil
            for _, t in ipairs(through and b.child or {}) do through[t] = true end
            for c, field in n:iter_children() do
                if c:named() and field ~= 'body' and (not b.field or field == b.field) then
                    if BINDNAME[c:type()] then out[txt(c, src)] = true
                    elseif through and through[c:type()] then collect_names(c, through)
                    elseif b.child and c:type() == b.child then collect_names(c) end
                end
            end
        end
        for _, c in tsutil.inamed, n, -1 do
            if not (stop and stop[c:type()]) then walk(c) end
        end
    end
    walk(fn)
    return out
end

-- a row whose OWN node is a function declaration: `du` counts the whole closure
-- body as uses (its FN-stop only fires on a CHILD fn node, never the root), while
-- the expr layer honestly models the row as a `fn` ALLOCATION. This is a documented
-- du over-reach — the ONE row class where reads ≠ use∪rmw by design (anonymous-fn
-- ASSIGNMENTS, where the fn is a child, du stops and both agree). The gate skips it.
-- ★ SO THIS SET IS NOT A SEPARATE JUDGEMENT — IT IS FLOW'S STOP-SET. The exclusion
-- exists precisely because `du`'s FN-stop did not fire at the root, so the two must
-- name the same node types or the gate mis-fires. They were written out separately
-- and DID NOT AGREE (CART-0308): flow's set had php `anonymous_function` and java
-- `constructor_declaration` that this one lacked; this one had rust `function_item`
-- and js `method_definition` that flow's lacked, plus `local_function`, which is a
-- node type in NO installed grammar — the same dead-name defect the spec audit
-- caught in `spec.fn_types`, one table over, where the audit cannot see it.
-- Both now derive from the language's declared set, so they agree by construction.
local FN_FALLBACK = require('cartograph.providers.treesitter').flow_stop('lua')

--- the SELF-GATE: for each row, `expr.reads(row)` must equal `use ∪ rmw`. Returns a
--- list of disagreements (empty = clean). Used by syngate + tests + dogfooding.
--- `lang` must be the language the flow was BUILT for — pass `of()`'s `lang` field.
--- Omitting it falls back to lua, which is what the lua-only test fixtures want and
--- is wrong for anything else, so pass it.
--- ★ `match` (CART-1106): the part of `missing` that is a MATCH TEST — a pattern naming an already-bound
--- variable, which flow.single_assignment settles over the rows in order (`st.match`) and this side cannot
--- see from one row. A row whose every missing name is one is still returned, so a caller can count the
--- class; `missing` keeps them, so nothing that compared `missing` before moves.
--- @return table[] { row, line, reads, du, missing, extra, match }
function M.gate(fl, lang)
    local FNDECL = lang
        and require('cartograph.providers.treesitter').flow_stop(lang)
        or FN_FALLBACK
    local bad = {}
    for i, s in ipairs(fl.stmts or {}) do
        if s.expr and not FNDECL[s.t or ''] then
            local reads = {}
            for _, n in ipairs(M.reads(s.expr)) do reads[n] = true end
            local du = {}
            for _, n in ipairs(s.use or {}) do du[n] = true end
            for _, n in ipairs(s.rmw or {}) do du[n] = true end
            local missing, extra = {}, {} -- du has it, expr doesn't / expr has it, du doesn't
            for n in pairs(du) do if not reads[n] then missing[#missing + 1] = n end end
            for n in pairs(reads) do if not du[n] then extra[#extra + 1] = n end end
            if #missing > 0 or #extra > 0 then
                table.sort(missing); table.sort(extra)
                local mt = {}
                if s.match then
                    local ms = {}
                    for _, n in ipairs(s.match) do ms[n] = true end
                    for _, n in ipairs(missing) do if ms[n] then mt[#mt + 1] = n end end
                end
                bad[#bad + 1] = { row = i, line = s.l, missing = missing, extra = extra, match = mt }
            end
        end
    end
    return bad
end

--- ★★★ WHICH NAMES DOES THIS FUNCTION READ THAT IT DOES NOT DEFINE (CART-0912).
--- Promoted out of `hoistclosure`, where it was correct and private, because THREE
--- other instruments were each answering the same question badly over TEXT:
---
---     impact's capture rung   `body:find(name)` — matches prose and strings too
---     a free-identifier scan  CALL targets only — blind to values and indexes
---     the parts fence         what a part ASKS for, not what it NEEDS
---
--- ⇒ TEXT HAS SYNTACTIC ROLES AND THE IR DOES NOT. Measured on a fixture naming
---   one local per role: the IR reports a CALL, a VALUE and an INDEX alike, and
---   reports neither the comment nor the string that spell the same names. Each of
---   those three roles had already cost a real defect — `slice` (call), `key`
---   (value), `RUNG_RANK` (index) — one per instrument.
---
--- ⚠ `s.def`, NOT `s.defs`. A throwaway that guessed the plural reported every
--- local of the function as free, which is the failure mode a shared query exists
--- to stop being re-invented.
---
--- @param store table
--- @param id string  a function/method node id
--- @param opts table|nil { skip = { ranges } } — nested function ranges whose
---   statements belong to the nested function, not to this one. ⚠ EVERY nested
---   range, not just one: a SIBLING closure's locals are attributed to the parent
---   too (CART-0908), and the ranges are 0-BASED while `s.l` is 1-BASED.
--- @return table|nil facts { params, defs, reads, vararg, locals }
function M.free(store, id, opts)
    local skip = (opts or {}).skip
    local eo = M.of(store, id)
    if not eo then return nil end
    local pset, dset = {}, {}
    for _, p in ipairs(eo.fl.params or {}) do pset[p] = true end
    -- ⚠ EVERY nested range, not just the target's. A SIBLING closure's locals
    -- are attributed to the parent too, so skipping only the closure under test
    -- still left `pad` (declared in cb2) looking like an enclosing local of cb1.
    -- ⚠⚠ TWO COORDINATE SYSTEMS. `s.l` is 1-BASED (the flow layer's statement
    -- line) and `at.sl`/`at.el` are 0-BASED (node ranges). Comparing them raw
    -- shifts every test by one line, and the failure is SILENT AND WIDENING: a
    -- declaration on the first line of a sibling closure reads as being INSIDE
    -- it, drops out of the enclosing facts, and the capture it should have
    -- blocked is allowed through. Measured exactly that — `local cap = x + 1`
    -- at 1-based line 4 fell inside a closure spanning 0-based 4..6.
    local function outside(s)
        if not skip or not s.l then return true end
        local l0 = s.l - 1
        for _, rng in ipairs(skip) do
            if l0 >= at.sl(rng) and l0 <= at.el(rng) then return false end
        end
        return true
    end
    -- ★★★ WHERE A NAME WAS BOUND, NOT ONLY THAT IT WAS (CART-0979). The position
    -- is already in hand — `s.l` — and was thrown away, so every consumer treated a
    -- function's locals as a flat set visible everywhere in it. Lua does not work
    -- that way: a local is in scope from its DECLARATION onward, so a name bound
    -- AFTER a nested closure is invisible inside it. hoistclosure refused on exactly
    -- that, calling `local s, e = …` inside a closure a write to an `e` declared
    -- twenty lines BELOW the closure.
    -- ⚠ THE EARLIEST BINDING WINS. A name bound before the closure AND again after
    -- it IS in scope inside it, so recording the last one would hide a real capture.
    -- ⚠ 1-BASED, like `s.l` and unlike `at.sl` — see the coordinate warning above.
    -- The field is named `def_line` rather than `line` so a caller cannot mistake
    -- which system it is in without reading this.
    local dline = {}
    for _, s in ipairs(eo.fl.stmts or {}) do
        if outside(s) then
            for _, d in ipairs(s.def or {}) do
                dset[d] = true
                if s.l and (dline[d] == nil or s.l < dline[d]) then dline[d] = s.l end
            end
        end
    end
    -- ★★★ READS COME FROM `k == 'name'` NODES, NOT FROM `s.use` (CART-0259).
    -- `s.use` is FLATTENED: it lists the field selector of `rec.file` and the
    -- KEY of `{ ref = x }` alongside genuine variable reads, so a closure that
    -- merely touched a field named like an enclosing local was refused as
    -- capturing it. MEASURED on our own tree: of 135,885 uses, 44,397 (33%) are
    -- NOT name nodes — 32,812 fields and 11,585 table-constructor keys.
    --
    -- ⚠ NARROWING `reads` WIDENS THIS VERB, which is the unsafe direction, so
    -- the residue was checked before the change rather than after: every one of
    -- the 44,397 is a selector or a key, and neither is a variable read. The
    -- expression tree already carries the distinction — a field is `k='field'`
    -- with its name in `n`, not a `name` node — and this loop was ALREADY
    -- walking it for vararg.
    local reads, vararg = {}, false
    for _, s in ipairs(eo.fl.stmts or {}) do
        if s.expr then
            local function scan(e)
                if not e then return end
                M.walk(e, function (x)
                    if x.k == 'vararg' then vararg = true end
                    if x.k == 'name' then
                        local u = tostring(x.n)
                        if not pset[u] and not dset[u] then reads[u] = true end
                    end
                end)
            end
            for _, x in ipairs(s.expr.lhs or {}) do scan(x) end
            for _, x in ipairs(s.expr.rhs or {}) do scan(x) end
            -- ⚠ REDUNDANT TODAY, KEPT DELIBERATELY. A conditional row encodes
            -- its guard TWICE — once as the row's `rhs` and once as `cond` — so
            -- dropping this scan currently breaks no test (mutation-checked).
            -- That is a property of the row model, not a guarantee: a language
            -- whose rows do not duplicate the guard would lose every
            -- condition-only capture, silently and in the widening direction.
            scan(s.expr.cond)
        end
    end
    -- `def_line` is ADDITIVE: every existing caller reads params/defs/reads and is
    -- untouched. A name with no recorded line (a statement carrying no `s.l`) is
    -- simply absent from it, which a consumer must read as "unknown", never as
    -- "declared at line 0".
    return { params = pset, defs = dset, reads = reads, vararg = vararg, locals = pset,
        def_line = dline }
end

--- ★★★ THE FREE NAMES OF A NODE SET — `(∪ reads) \ (∪ defs ∪ params)`.
---
--- `M.free` answers for ONE function and subtracts only THAT function's own
--- bindings, which is right for one function and wrong for a SET. Unioning the
--- reads without subtracting the set's bindings fails in both directions, and I
--- shipped neither failure only because a test caught each:
---
---   over the SEED alone      a private helper that travels reads a name nobody
---                            else reads -> the name is missed, and a filter
---                            built on it SUPPRESSES A REAL CAPTURE
---   over the CLOSURE, no     a nested closure's own reads include its PARENT's
---   subtraction              locals — free for the child, BOUND in the set —
---                            so the set looks to read names nothing outside
---                            supplies
---
--- ⇒ IT IS NOT A HEURISTIC, IT IS SET ALGEBRA, and subtracting is what makes it
---   an answer rather than a guess. MEASURED on one section of the vendored
---   algebra: 14 nodes, 39 names read, 21 free after subtraction — the five real
---   captures free, the two long-standing phantoms not read at all.
---
--- ⚠ `partial` IS PART OF THE ANSWER. If `expr.free` cannot answer for even ONE
--- node in the set, the free set is a LOWER BOUND: names the unreadable node
--- reads are missing from it, so anything deciding on this must not treat an
--- absence as evidence. Callers get the flag, not a silent short set.
--- @param store table
--- @param ids table   node ids (the whole travelling set, contained nodes too)
--- @return table free (set), boolean partial
function M.free_set(store, ids)
    local reads, bound, partial = {}, {}, false
    for _, id in ipairs(ids) do
        local ok, f = pcall(M.free, store, id)
        if not ok or not f then partial = true
        else
            for n in pairs(f.reads or {}) do reads[n] = true end
            for n in pairs(f.defs or {}) do bound[n] = true end
            for n in pairs(f.params or {}) do bound[n] = true end
        end
    end
    local free = {}
    for n in pairs(reads) do if not bound[n] then free[n] = true end end
    return free, partial
end

return M
