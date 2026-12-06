-- Tree-sitter GraphProvider: the SECOND provider, and the one that makes the
-- cockpit language-agnostic. It produces the same neutral schema the lua-ls
-- CLI emits (nodes/edges/calls), from nothing but parse trees — in-editor,
-- no server, any language with a parser and a spec below.
--
-- Honesty contract: tree-sitter has no type resolution, so every cross-file
-- link is NAME-MATCHED — exactly the `~`/inferred vocabulary the browser
-- already renders. Same-file exact matches are kept plain; cross-file unique
-- names are inferred; ambiguous names refuse to link (the lua-ls fallback
-- rule). Capabilities are partial by construction: `df` is a lite
-- approximation (statement lines, def/use names), `effects`/`rets` are not
-- emitted; consumers already degrade to honest frontiers.

local atr = require 'cartograph.at' -- dual-mode range reads: relink/refresh re-run these paths over the FOLDED store
-- @langs bash c cpp erlang go haskell java javascript lua odin php python ruby rust scheme tsx typescript zig
-- THE EXTRACTOR: every shipped language passes through here, which is why its
-- node-type knowledge is supposed to live in the per-language SPECS rather than in
-- this file. Declared so the language fence checks that separation holds.
local flowmod = require 'cartograph.flow' -- df-strangler step 4: eager per-fn fine flow rows, folded at ingest (flow requires nothing back → no cycle)
local dfmod = require 'cartograph.df' -- fat-record migration: the DUAL-MODE df.stmts accessor (folded OR raw), so relink readers are fold-agnostic (df requires nothing → no cycle)
local constfold = require 'cartograph.constfold' -- const-fold ladder step 1: same-file scalar-const index + argv fold (no cycle)
local transport = require 'cartograph.transport' -- WHERE bytes come from: the list/stamp/read contract, disk today (transport requires nothing back → no cycle)
local M = {}

-- Call DISPOSITION reasons ([[cartograph-graph-improvements]] #1): the
-- resolver's otherwise-SILENT nil returns become tagged. A callee outside the
-- graph is EXTERNAL (with the gate that placed it there) or below the noise
-- floor — a fact the resolver KNOWS and used to discard, forcing the D-census
-- to reconstruct it by regexing source. Stamped on `c.ext` (see census.disp
-- for the total disposition). Shared read-only literals — many calls point at
-- the same table, so nothing may mutate them in place.
M.EXT = {
    vocab  = { disp = 'external', why = 'vocab' },     -- a stdlib_names word
    prefix = { disp = 'external', why = 'prefix' },    -- a stdlib_prefixes head
    exact  = { disp = 'external', why = 'exact-key' }, -- exact-only key miss
    nodef  = { disp = 'external', why = 'no-def' },    -- no def anywhere
    short  = { disp = 'noise',    why = 'short' },      -- sub-3-char noise floor
    stdlib = { disp = 'external', why = 'stdlib' },     -- an L2 environment-profile
                                                        -- surface ([[cartograph-stdlib-profile]]):
                                                        -- known external, version-keyed,
                                                        -- refines no-def when a profile is active
    -- the answering file is KNOWN and is NOT external: an import binds the receiver
    -- to it, but that file was never parsed. "I know which file would answer and
    -- could not read it" is a FRONTIER, not a boundary — minting `external` here
    -- would state a project boundary on the strength of a failure.
    -- WHICH CASES REACH THIS, measured rather than assumed: an UNAVAILABLE read (a
    -- corrupt archive member, EACCES, a wire failure, no libz for a deflated entry)
    -- and a missing grammar. NOT bundles, which this was originally written for: a
    -- bundle is an OUTPUT ARTIFACT referenced by URL, never imported by the module
    -- graph, and across ghost/grocy/sylius/jquery/mootools/desynced there are ZERO
    -- import edges — zero edges of ANY kind — pointing at one.
    unread  = { disp = 'frontier', why = 'unread-file' },
    -- ★★★ THE UNIQUE-OWNER RUNG (CART-0806): a member name that belongs to exactly
    -- ONE callable type in the distilled surface, and that the project never
    -- names, types its own receiver. `elem.getAttribute()` is Element's, because
    -- nothing else in the platform declares a callable `getAttribute` and this
    -- corpus declares none either. It reads as `stdlib` to census and levers —
    -- the same bucket, because it IS the platform — but it carries `inferred`, so
    -- the resolution lands at the TYPE-INFERRED tier rather than as a lexical
    -- fact: the name is certain, the RECEIVER is a hedge.
    stdlib_uniq = { disp = 'external', why = 'stdlib', inferred = true },
    -- a call whose receiver's DECLARED class is not the project's (CART-1077): `TProtocol::getScheme` with no
    -- project class TProtocol and none deriving from it. Known external by the code's own type annotation.
    typed  = { disp = 'external', why = 'typed-receiver' },
    stdalias = { disp = 'external', why = 'std-alias' },-- a call whose root name is
                                                        -- bound to the stdlib via an explicit
                                                        -- `const X = std....` binding in its file
                                                        -- (self-evidencing, needs no profile);
                                                        -- shadows any project def of the leaf
}
local EXT = M.EXT

-- L2 environment-profile activation ([[cartograph-stdlib-profile]] P2): a repo
-- SHAPE (cartograph/shapes.lua) can imply a runtime profile (factorio-mod →
-- lua-factorio). Resolved ONCE per extraction from the root; a factorio-shaped
-- tree's Lua calls then classify to the `stdlib` disposition instead of a bare
-- no-def. NB the shape detector is root-marker only for now (multi-mod trees are
-- a known review item); a non-matching root → nil → behaviour unchanged.
local _profile_mod = require 'cartograph.spec.profile'
local _shapes_mod -- lazy (avoid a load cycle: shapes → config, never us)
--- `override` DISPOSES of shape inference, exactly as an explicit `opts.packs` does
--- (CART-0217): a string names the profile to activate, and `false` means NONE — so
--- nil (absent) triggers detection while `false` does not. That nil/false asymmetry
--- IS the packs doctrine, repeated here rather than reinvented.
---
--- AN UNUSABLE NAME IS AN ERROR, NOT A FALLBACK. Quietly reverting to shape
--- detection would let a typo change how a whole graph resolves while reporting
--- success — the same failure that let an INGREDIENT artifact be selected as a
--- portability target and report "0 LOST" (CART-0209). env_usable is the fence.
local function active_profile_for(root, override, tp)
    if override == false then return nil end -- explicit NONE: the `{}` of this axis
    if override ~= nil then
        local prof, err = _profile_mod.env_usable(override)
        if not prof then
            error('cartograph: profile override — ' .. tostring(err), 0)
        end
        return prof
    end
    if type(root) ~= 'string' then return nil end
    _shapes_mod = _shapes_mod or require 'cartograph.shapes'
    -- UP-direction ([[cartograph-repo-shapes]]): a sub-root inside a shaped repo
    -- (discourse/app/models under a Rails app) inherits its L2 profile — root-
    -- only probing can't see a marker two levels up. Bounded ancestor walk,
    -- .git-boundary-stopped, so a framework-SOURCE repo never false-activates.
    local pf = _shapes_mod.profile_for(root, tp) -- (probed through the extraction's transport: CART-2284)
    if pf then return _profile_mod.load(pf.profile) end
    return nil
end

-- EXT.stdlib if the effective spec's active profile covers `name` (a bare free
-- fn, or a call rooted at a profile namespace) — else nil (caller falls back to
-- its own no-def). The nodef-position gate: project resolution has already
-- failed here, so profile-labelling cannot shadow a real def.
local function prof_ext(spec, name)
    local prof = spec and spec._profile
    if not prof then return nil end
    if prof.free[name] then return EXT.stdlib end
    local r = name:match('^([%w_]+)%.')
    if r and prof.nsset and prof.nsset[r] then return EXT.stdlib end
    return nil
end

-- P0 EXTRACTION PROFILER ([[cartograph-perf-cut]]): per-phase wall accumulators,
-- gated on M.PROFILE so a normal run pays only a bool short-circuit (pstart
-- returns nil when off → padd is a nil no-op; the hot flow.build site never even
-- calls hrtime). tools/profile.lua flips it and reads data.prof. Nanoseconds.
M.PROFILE = false
local prof
local function pstart() return M.PROFILE and vim.uv.hrtime() or nil end
local function padd(key, t0)
    if t0 then prof[key] = (prof[key] or 0) + (vim.uv.hrtime() - t0) end
end

-- shared node primitives live in the spec substrate so spec modules share ONE
-- definition without a require cycle ([[cartograph.spec.tsutil]]). Aliased
-- locals → all call sites here are unchanged.
local tsutil = require 'cartograph.spec.tsutil'
local node_text = tsutil.node_text

--- The NAME text of a declarator capture, with whitespace squeezed out.
---
--- ★★ A `qualified_identifier` WHOSE `::` IS A *MISSING* TOKEN IS A MISPARSE, NOT A
--- QUALIFIED NAME (CART-0434). tree-sitter's error recovery inserts a ZERO-WIDTH `::` where
--- the grammar demanded one, so the node LOOKS qualified and its separator has EMPTY TEXT.
--- Every genuine qualified name — `ns::f`, `a::b::c`, `C<T>::m`, `i::MaybeHandle<i::String>`
--- — carries a `::` token with real text. Squeezing the whitespace out of a misparsed one
--- FABRICATES a symbol:
---
---     ZIG_EXTERN_C LLVMTargetMachineRef ZigLLVMCreateTargetMachine(…);   // zig_llvm.h:107
---       cpp: function_declarator > qualified_identifier
---              namespace_identifier "LLVMTargetMachineRef"   <- the RETURN TYPE
---              identifier           "ZigLLVMCreateTargetMachine"
---       -> node named `LLVMTargetMachineRefZigLLVMCreateTargetMachine`
---
--- The macro eats the type slot, so the next two identifiers look like `ns name`. Worse than
--- a wrong name: the return type is presented as a NAMESPACE, so qualified resolution hunts
--- for a member of something that does not exist and every caller of the real function
--- resolves to nothing. The honest name is the TRAILING identifier — what a C parse of the
--- same bytes produces, where the type lands in an ERROR node and the declarator is clean.
---
--- ★★ AND THE FIRST CUT OF THIS TESTED THE WRONG THING — "does the TEXT contain `::`" —
--- which is true of the zig case and FALSE OF v8's whole class, where the glued-on return
--- type is itself qualified or templated:
---
---     V8_WARN_UNUSED_RESULT MaybeLocal<Function> ScriptCompiler::CompileFunction(…)
---       -> qualified_identifier "MaybeLocal<Function> ScriptCompiler::CompileFunction"
---          contains `::`, so a text test passes it straight through
---
--- I measured zig, cpp and cppmodern, found 1 + 2 + 0, and called it small. v8 — the corpus
--- the ticket itself named as the gate — was the population that had the answer. THE
--- STRUCTURAL SIGNAL IS EXACT WHERE THE TEXT ONE IS NOT: read the token, not the string.
---
--- The unglue drops everything up to and INCLUDING the missing separator, so a real
--- qualifier behind one survives: `ScriptCompiler::CompileFunction`, not `CompileFunction`.
---
--- ★★ AND THE MISSING SEPARATOR IS NOT ALWAYS AT THE TOP — v8 again, second correction:
---
---     V8_WARN_UNUSED_RESULT
---     inline i::MaybeHandle<i::String> NewString(…)
---       qualified_identifier "i::MaybeHandle<i::String> NewString"   <- `::` here is REAL
---         namespace_identifier "i" · [::] · qualified_identifier
---            "MaybeHandle<i::String> NewString"                      <- `::` here is MISSING
---
--- A return type that is ITSELF qualified puts a real separator above the fabricated one, so
--- checking this node's own children finds nothing and the whole glued string is returned.
--- The walk therefore descends the LAST named child looking for a deeper missing token, and
--- the answer is everything after the DEEPEST one: `NewString`, since every level above it
--- is the return type. ★ Twice now the fix was right about the case it was written against
--- and blind one shape over — both times v8 held the shape, and both times the correction
--- came from MEASURING it rather than from re-reading the code.
--- ★ IT CANNOT FIRE ON REAL C++ by construction — a written `::` is never zero-width.
--- ONE recursive walk for both shapes, because they are two spellings of one recovery and
--- each of them can sit at ANY depth: a qualified return type puts a real separator above the
--- fabricated one (`std::optional<T> OS::method`), so a check of the top node's children
--- finds nothing in either form. Returns the corrected text, or nil when nothing is glued.
local function qname(namen, src)
    -- ★★ THE DEEPEST SIGNAL WINS, AND THAT ORDERING IS THE WHOLE FUNCTION. Two macros before
    -- a qualified template return type put BOTH shapes in one node, at different depths:
    --
    --     V8_NOINLINE V8_PRESERVE_MOST std::pair<IntType, uint32_t> read_leb_slowpath(…)
    --       qualified_identifier
    --         namespace_identifier "V8_PRESERVE_MOST"    <- the second macro, as a namespace
    --         ERROR "std"                                <- SHAPE 2, at the top
    --         [tok] :: "::"  (real)
    --         qualified_identifier "pair<…> read_leb_slowpath"
    --           template_type · [tok] :: ""  MISSING     <- SHAPE 1, one level down
    --           identifier "read_leb_slowpath"
    --
    -- Checking this level first answered `std::pair<IntType,uint32_t>read_leb_slowpath` —
    -- it stripped one macro and glued the rest. EVERYTHING ABOVE THE DEEPEST SIGNAL IS
    -- RETURN TYPE, so the descent has to come before either local test. Measured: fixing the
    -- nested case without this made the v8 residual go 15 -> 17, because three names that had
    -- been fully glued became half-glued and my detector counts both the same.
    local last
    for _, c in tsutil.inamed, namen, -1 do last = c end
    -- @langs-ok `qualified_identifier` is a CPP-ONLY node type; the comparison
    -- being false in every other grammar is exactly what confines this unglue to
    -- C++ misparses, and they fall through to the plain squeezed text (the
    -- @langs-ok cpp-only node type; false in every other grammar BY DESIGN
    if last and last:type() == 'qualified_identifier' then
        local deep = qname(last, src)
        if deep then return deep end
    end
    -- shape 1: a MISSING (zero-width) `::` — everything after it is the real name
    local past, tail = false, nil
    for _, c in tsutil.inext, namen, -1 do
        if not c:named() then
            if c:type() == '::' and node_text(c, src) == '' then past = true end
        elseif past then tail = c; break end
    end
    if tail then
        -- @langs-ok `qualified_identifier` is a CPP-ONLY node type; the comparison
        -- being false in every other grammar is exactly what confines this unglue to
        -- C++ misparses, and they fall through to the plain squeezed text (the
        -- @langs-ok cpp-only node type; false in every other grammar BY DESIGN
        return (tail:type() == 'qualified_identifier' and qname(tail, src))
            or (node_text(tail, src):gsub('%s+', ''))
    end
    -- shape 2: an ERROR child — the real name starts there
    local parts, seen = {}, false
    for _, c in tsutil.inext, namen, -1 do
        if not seen and c:named() and c:type() == 'ERROR' then seen = true end
        if seen then parts[#parts + 1] = node_text(c, src) end
    end
    if seen and #parts > 0 then return (table.concat(parts):gsub('%s+', '')) end
    return nil
end

--- ★★ A NAME THAT IS ITSELF A DECLARATOR IS NOT A NAME (CART-0435). A C++20 CONSTRAINED
--- constructor — `requires` after the parameter list, then a member-initializer list —
--- nests one `function_declarator` inside another, and `declarator: (_) @name` in the cpp
--- spec's `functions`/`interface` queries happily captures the inner one:
---
---     V8_INLINE Handle(Handle<S> handle)
---       requires(is_subtype_v<S, T>)
---         : HandleBase(handle) {}
---
---     function_definition
---       type: type_identifier "V8_INLINE"           <- the macro takes the type slot
---       declarator: function_declarator             <- the OUTER one
---         declarator: function_declarator           <- @name captures THIS
---           declarator: identifier "Handle"         <- the name actually is HERE
---           parameters: parameter_list "(Handle<S> handle)"
---           requires_clause "requires(…) : HandleBase"
---         parameters: parameter_list "(handle)"     <- the member-init ARGS, misparsed
---
--- ★ THE GRAMMAR DOES PLACE `requires_clause` — this is not a pre-C++20 parser, and the
--- ERROR-node recovery CART-0434 added for `qualified_identifier` cannot see this at all
--- (the captured node is a `function_declarator`, never a qualified name). What the grammar
--- gets wrong is the MEMBER-INITIALIZER LIST: `: HandleBase` is swallowed into the
--- requires_clause and its argument list `(handle)` is left over as a second parameter_list,
--- which is what forces the second declarator level. BOTH spellings of the constraint —
--- `requires(expr)` and the paren-less `requires std::is_same_v<This, MaybeObject>` — produce
--- the identical signature, so one descent covers both.
--- ★ AN ORDINARY CONSTRUCTOR NEVER NESTS: `Widget(int a) : count_(a) {}` puts the
--- field_initializer_list beside the declarator, one level, and this loop does not fire.
--- Measured: 14 fabricated names in v8's handles.h / maybe-handles.h / tagged.h, 0 after.
--- ★ THIS IS THE OLDER GRAMMAR'S SHAPE. The tree-sitter-cpp that came with nvim 0.12 parks the
--- real signature in an ERROR child BEFORE the def's declarator instead, and the capture lands
--- on the member-init `HandleBase(handle)`; that one is cpp's `name_node` hook (CART-1090).
--- Kept for an older parser; under the installed one no test reaches this loop.
--- ★ ONLY `function_declarator`. A function returning a function pointer nests through
--- `parenthesized_declarator`/`pointer_declarator` and is named `(*makeFn(inta))` today —
--- the same class of defect, a different (unmeasured) population, its own ticket.
local function name_text(namen, src)
    -- @langs-ok `function_declarator` is a C/CPP-ONLY node type; the comparison is false in
    -- every other grammar BY DESIGN, which is what confines this descent to C++ misparses
    while namen:type() == 'function_declarator' do
        local inner = namen:field('declarator')[1]
        if not inner then break end
        namen = inner
    end
    -- @langs-ok `qualified_identifier` is a CPP-ONLY node type; the comparison
    -- being false in every other grammar is exactly what confines this unglue to
    -- C++ misparses, and they fall through to the plain squeezed text (the
    -- @langs-ok cpp-only node type; false in every other grammar BY DESIGN
    if namen:type() == 'qualified_identifier' then
        local fixed = qname(namen, src)
        if fixed then return fixed end
    end
    -- ★★ A NAME SPELLED AS A STRING IS THE STRING'S CONTENT, NEVER ITS DELIMITERS
    -- (CART-0927). `{ ["OnAcquire"] = function … }` must mint `OnAcquire`, not
    -- `"OnAcquire"` — a quoted name matches no call site, indexes wrong under the
    -- `tail` map, and reads as a distinct symbol to every consumer keying on
    -- `.name`. Measured before the strip: name="\"OnAcquire\"".
    -- ⚠ CONFINED BY THE FACT THAT NOTHING ELSE REACHES IT: lua's new `field name:
    -- (string)` clause is the ONLY `@name` capture of a string type in the whole
    -- spec directory (checked across all 65 query blocks), so this branch is
    -- unreachable for every other language and cannot move their names. It is
    -- written as a general rule rather than a lua special case because the rule IS
    -- general — the same one `litval` applies to a string leaf.
    -- @langs-ok `string_content` is a PREFERENCE WITH A TOTAL FALLBACK, not a
    -- branch this depends on: a grammar that has no such child (erlang, go,
    -- haskell, java, javascript, scheme, tsx, typescript) falls through to the
    -- delimiter strip below and loses nothing. Preferred where it exists because
    -- a long bracket (`[==[k]==]`) has no fixed-width delimiter to strip, and
    -- because the grammar knows where its own string starts better than a regex.
    local nt = namen:type()
    if nt == 'string' or nt == 'string_literal' then
        for _, c in tsutil.inext, namen, -1 do
            -- @langs-ok a PREFERENCE with a total fallback; see the note above
            if c:named() and c:type() == 'string_content' then
                return (node_text(c, src):gsub('%s+', ''))
            end
        end
        local txt = node_text(namen, src):gsub('%s+', '')
        return (txt:gsub('^%[=*%[', ''):gsub('%]=*%]$', '')
                   :gsub('^["\']', ''):gsub('["\']$', ''))
    end
    -- (a comment inside a name is no part of it: `ArgArray<N, true/*IsPacked*/>`, CART-2223)
    return tsutil.name_bare(namen, src)
end
local inext = tsutil.inext
local refusal = tsutil.refusal

-- shared empty iterator: the `... or function () end` fallback used to allocate
-- a fresh closure on every nil-children branch in hot loops
local function NOOP() end

-- CONFINEMENT REFUSAL (CART-0230). A def the source declares file-local, whose
-- name is never mentioned in a value position anywhere in its own file, cannot have
-- escaped that file — so a call from ANOTHER file is not reaching it, however
-- unique the name happens to be workspace-wide. Both resolve drivers consult this
-- before minting a cross-file edge; an honest unresolved call replaces a
-- manufactured one.
--
-- MEASURED on our own tree (526 files, 2430 cross-file inferred edges, 2419-edge
-- residual hand-sampled at 50): refuses 435 edges, of which the sample says 10 are
-- wrong and 0 are right. Both premises are load-bearing — `exported == false`
-- alone refuses 598 and kills 5 CORRECT edges, the commands/*.lua calls into
-- commands.lua's `local function cmd`/`live`, which DO escape through the `H`
-- handoff table those submodules destructure. n=50 with 0 observed false
-- positives bounds the FP rate near 8.6%, not at zero.
--
-- TRI-STATE, and the test is `== false` in both premises on purpose. A language
-- with no exported_def leaves `exported` nil; a spec with no escape_names leaves
-- `escapes` nil; either nil means NOT ASKED. Reading those as "no" is exactly the
-- absence-as-falseness bug that made this guard's first version fire on 99.5% of
-- the population and kill every correct edge in the sample.
-- source files some other file #includes (a UNITY build: odin's main.cpp includes every .cpp). Such a file is a header
-- in all but name: its statics and macros are visible to the whole translation unit, so its file-local marks do not
-- confine. Rebuilt from the import edges by each resolver driver (M._set_clink). Measured: without it, 6,451 of odin's
-- calls into string.cpp's macros went from resolved to blocked.
local C_INCLUDED = {}
local function confined(n, cfile)
    -- (or file-local by LINKAGE, which no escape widens: a C `static` reached through a pointer is still not reachable
    -- by NAME from another file, CART-1081)
    return n.file ~= cfile and ((n.exported == false and n.escapes == false)
        or (n.flocal == true and not C_INCLUDED[n.file])
        -- (or a FUNCTION-LOCAL binding whose value never escapes its file: no other file can name it, CART-2311)
        or n.fnlocal == true)
end

-- ── per-language specs ───────────────────────────────────────────────────────
-- Each spec: file extensions, tree-sitter queries with a shared capture
-- protocol (@def/@name for functions and vars, @call/@name for calls), and
-- small hooks where grammars genuinely differ.

-- ONE scope model per parse tree, shared by extract_defs (df binder tags)
-- and extract_calls (receiver typing) — keyed by TREE IDENTITY (the same
-- tsroot userdata flows to both passes), so per-tree lifetime is
-- structural: node ids cannot alias across trees, and the two-models-per-
-- file redundancy is gone. nil when the language has no scope spec.
local jvt_sm, jvt_root, jvt_src = nil, nil, nil
local function tree_model(tsroot, src, spec)
    if jvt_root ~= tsroot then
        jvt_root, jvt_src = tsroot, src
        jvt_sm = spec.lexical_scopes
            and require('cartograph.scope').model(src, spec.lexical_scopes) or nil
    end
    return jvt_sm
end

-- WRITE-position classifiers (the write axis, rung 1: syntactic). A mention
-- is a WRITE when it sits anywhere on an assignment-target chain: the base
-- is MUTATED, the final field ASSIGNED, intermediates mutated too — all
-- writes in the "does this fn change state reachable through this name"
-- sense the use edge answers. Bracket KEYS are reads:
--   x = v          x writes            state.x = 1    state AND x write
--   t[k] = v       t writes, k reads   a.b.c = v      a, b, c all write
-- Policy per language, called from collect_mentions only when the mention's
-- parent type is in spec.write_gate (zero cost on the read-heavy common
-- path). Languages without a classifier ship no mode — absent, not wrong.

-- GUARD CLASS of a write (the guard-summaries rung, census-justified:
-- ~half of all in-fn writes are guarded). Returns a SOUND chain:
--   0 = unguarded   1 = guarded (some enclosing condition — the hedge)
--   2 = SET-ONCE    (the write provably cannot overwrite: an absence test
--                    of the SAME target chain in conjunct position, an
--                    else-arm of a presence test, or an idiom form —
--                    `X = X or v`, `$x ??= v`)
-- Set-once matching is AST-hardened: the tested chain's source text must
-- equal the written chain's (the text census's word-match over-credited
-- receiver mentions). Conjunct-sound: absence tests are only accepted
-- through `and` — under `or`/`not` the branch can run with the target
-- present. elseif arms never claim set-once (the top condition is FALSE
-- there). Everything unprovable stays class 1 — a named hedge, not a lie.

-- scalar literal node types across the grammars (lua/php/js/python/java…)
local SCALAR_LIT = { ['true'] = true, ['false'] = true, ['nil'] = true,
    number = true, boolean = true, null = true, integer = true, float = true,
    none = true, true_ = true, false_ = true }

local IDXC = { dot_index_expression = true, bracket_index_expression = true,
    subscript_expression = true, member_access_expression = true,
    variable_name = true,
    member_expression = true, -- (js / ts / tsx `o.p`: without it `t.y = 1` chained as `t`, and `if (!t.y)` never matched, CART-1573)
    attribute = true, subscript = true, -- (python `o.p` / `t[k]`, CART-1574)
    field_expression = true, -- (c / c++ `s.f` / `p->f`, CART-1576)
    selector_expression = true, index_expression = true, -- (go `s.f` / `m[k]`, CART-1579)
    field_access = true, array_access = true, -- (java `this.f` / `a[i]`, CART-1583)
    element_reference = true } -- (ruby `@h[k]`, CART-1584)

-- the written chain's top node (same climb as is_write; bracket KEYS stop it)
local function chain_top(c, n)
    local cur, p = c, n
    while p do
        local pt = p:type()
        if not IDXC[pt] then break end
        if (pt == 'bracket_index_expression' or pt == 'subscript_expression')
            and p:named_child(0) ~= cur then break end
        cur = p
        p = p:parent()
    end
    return cur
end

local function ntext(x, src) return (node_text(x, src):gsub('%s', '')) end

-- guard substrate lives in spec/tsutil.lua (shared with the spec modules'
-- GUARDS without a require cycle); the engine's generic guard machinery
-- (conj_abs, guard_class) uses optext_is. chain_eq/unparen were used only by
-- the lua/php GUARDS and moved with them into their spec modules.
local optext_is = tsutil.optext_is

-- absence test anywhere in CONJUNCT position (descend parens + and only)
local function conj_abs(G, n, src, chain, aliases)
    n = tsutil.unparen(n)
    if n:type() == G.binop and optext_is(n, src, G.andops) then
        return conj_abs(G, n:named_child(0), src, chain, aliases)
            or conj_abs(G, n:named_child(1), src, chain, aliases)
    end
    return G.abs_test(n, src, chain, aliases)
end

-- param-name map of a fn node: name -> 1-based index (nil when no params)
local function param_map_of(fnnode, src, pfield)
    local ps = fnnode:field(pfield)[1]
    if not ps then return nil end
    local map, i = nil, 0
    for _, ch in tsutil.inamed, ps, -1 do
        local nm
        local t = ch:type()
        if t == 'identifier' then nm = node_text(ch, src)
        elseif t == 'simple_parameter' or t == 'variable_name'
            or t == 'property_promotion_parameter' then
            nm = node_text(ch, src):match('%$[%w_]+')
        end
        i = i + 1
        if nm then
            map = map or {}
            map[nm] = i
        end
    end
    return map
end
-- (memoized per function of the current text: guard_class asks once per WRITE, _call_gp once per guarded CALL and
-- _derived_of once per def — 9.5 maps per function before. The map is shared, so a caller copies before adding to it,
-- as _with_derived does)
local PM_SRC, PM_MEMO = nil, {}
local function param_map(fnnode, src, pfield)
    if PM_SRC ~= src then PM_SRC, PM_MEMO = src, {} end
    local k = fnnode:id() .. '\0' .. tostring(pfield)
    local m = PM_MEMO[k]
    if m == nil then m = param_map_of(fnnode, src, pfield) or false; PM_MEMO[k] = m end
    return m or nil
end

-- the immediate FIELD of a base-position mention (`state.x` at the state
-- mention -> 'x'; computed keys -> '[]'; not a field access -> nil).
-- Language-generic over the IDXC types; php unwraps the $ sigil.
--- WHICH FIELD does this mention access — i.e. the mention is the OBJECT of a
--- member access, and this returns the member's name (or '[]' for a dynamic key).
--- @param mempos table|nil  spec.member_positions — the DOT forms (`o.NAME`)
--- @param idxpos table|nil  spec.index_positions — the BRACKET forms (`o[key]`)
--- Both were once one hardcoded four-name set (lua's two + php's two), so eight
--- languages captured nothing. Two tables rather than one because the questions
--- differ: a member name is a NAME, a bracket key is an EXPRESSION. And ten
--- languages spell the bracket object SIX ways (array / operand / object / value /
--- argument / bare child 0), which is what a hardcoded list cannot survive:
--- java's `array_access` was missing, so `atanTab[i] = v` against a `final` array
--- recorded a WHOLE-VAR write — a claimed rebind of something the compiler
--- forbids rebinding (CART-0533).
local function mention_field(c, n, src, mempos, idxpos)
    local p = n
    -- @langs-ok php/bash `$var` mention shape; the other grammars use a plain identifier, handled by the arm above
    if p:type() == 'variable_name' then c = p; p = p:parent() end
    if not p then return nil end
    local t = p:type()
    -- THE DECLARED DOT FORMS. `c` is the object exactly when it is NOT the
    -- member-name child, and then that child names the field. This subsumes
    -- lua's dot_index_expression and php's member_access_expression, which used
    -- to be spelled out here, and adds js/python/go/rust/zig/java/c/cpp/odin.
    local mk = mempos and mempos[t]
    if mk ~= nil then
        local mc = type(mk) == 'number' and p:named_child(mk) or p:field(mk)[1]
        if mc == nil or mc == c then return nil end -- c IS the member, not the object
        return node_text(mc, src)
    end
    -- THE DECLARED BRACKET FORMS. `c` must be the OBJECT; its sibling is the KEY,
    -- and a STRING literal key names a field while anything else is dynamic.
    local ik = idxpos and idxpos[t]
    if ik ~= nil then
        local obj = type(ik) == 'number' and p:named_child(ik) or p:field(ik)[1]
        if obj == nil or obj ~= c then return nil end -- c is the KEY: a read
        local key
        for i = 0, p:named_child_count() - 1 do
            local ch = p:named_child(i)
            if ch ~= obj then key = ch break end
        end
        -- the type NAME is matched loosely on purpose: grammars spell it `string`,
        -- `string_literal`, `interpreted_string_literal`. A miss costs '[]' — the
        -- honest dynamic answer — never a wrong field name.
        if key and key:type():find('string', 1, true) then
            -- ★ NO FALLBACK TO THE NODE'S OWN TEXT. An EMPTY string literal has no
            -- content child, and `node_text` would hand back the quotes — a
            -- fabricated field name. Worse, the un-quoted reading is the empty
            -- string, which IS the whole-var sentinel, so `t[''] = nil` would
            -- record a whole-var WRITE: exactly the rebind-vs-mutation confusion
            -- this change exists to remove. Caught by ONE changed edge on the lua
            -- control (Skillet's AceComm `del(t)` does `t[''] = nil`), visible
            -- only because CART-0531 put the field count in the signature.
            -- ★ AND THE CONTENT, NOT THE FIRST NAMED CHILD (CART-1596): python spells a string string_start /
            -- string_content / string_end, so `_tab['x']` named its field `'`. The one child whose type says
            -- content / fragment is the name; an escape or a second piece (`'a\\nb'`, an f-string's
            -- interpolation) is no plain name — '[]', the honest coarse answer.
            local one
            for i = 0, key:named_child_count() - 1 do
                local ch = key:named_child(i)
                local ct = ch:type()
                if ct:find('content', 1, true) or ct:find('fragment', 1, true) then
                    one = ch -- (a second piece is always split off by an escape / interpolation: the arm below)
                elseif not (ct:find('start', 1, true) or ct:find('end', 1, true)) then
                    one = false break
                end
            end
            -- (python nests the escape INSIDE string_content: a content node with any named child is no plain name)
            if one and one:named_child_count() == 0 then return node_text(one, src) end
        end
        return '[]'
    end
    return nil
end

-- the leftmost identifier of a chain (its BASE): `t.x['k']` -> t
local function leftmost(top)
    local x = top
    while true do
        local ch = x:named_child(0)
        if not ch then return x end
        x = ch
    end
end

-- a bare param (or its negation) in CONJUNCT position: returns ±index.
-- Sound in the SKIP direction only: "no write unless param i truthy" —
-- additional conjuncts merely restrict further, they cannot fire a write.
local function param_conj(G, n, src, params)
    n = tsutil.unparen(n)
    local t = n:type()
    if t == G.binop and optext_is(n, src, G.andops) then
        return param_conj(G, n:named_child(0), src, params)
            or param_conj(G, n:named_child(1), src, params)
    end
    if t == G.negop then
        local op = n:child(0)
        if op and not op:named() and op:type() == G.negtok then
            local x = n:named_child(0)
            if x then
                local i = params[node_text(x, src)]
                if i then return -i end
            end
        end
        return nil
    end
    local i = params[node_text(n, src)]
    return i
end

-- ★ THE EARLY-EXIT GUARD (CART-1433): `if c[k] then return c[k] end … c[k] = v` — a statement BEFORE the write, in a
-- block that encloses it, that returns when the written chain is present (directly or through a `local v = c[k]` alias)
-- makes the write set-once exactly as `if not c[k] then … end` does. Only a language that declares the hooks
-- (G.block / G.alias_decl / G.exit_target) is read, and only function-body blocks (never the chunk: a load-time write is
-- no memo). Each block's early exits are read ONCE — the tested text, resolved through the `local v = X` aliases before
-- it, and where the exit ends — so a write costs a lookup and a text compare: the classifier runs per write x per
-- ancestor and is measured hot (a per-write scan of the preceding statements cost ~6% of an extraction).
-- ⚠ memoized for the CURRENT SOURCE only: a node id is reused once its tree is freed, so the memo is one-slot per file.
local exit_src, exit_memo = nil, {}
local function block_exits(G, blk, src)
    if exit_src ~= src then exit_src, exit_memo = src, {} end
    local id = blk:id()
    local ex = exit_memo[id]
    if ex == nil then
        ex = {}
        local alias = {}
        for _, st in tsutil.inamed, blk, -1 do
            local v, x = G.alias_decl(st)
            if v then alias[node_text(v, src)] = ntext(x, src) end
            local tgt = G.exit_target(st, src)
            if tgt then
                local t = ntext(tgt, src)
                ex[#ex + 1] = { e = select(3, st:end_()), t = t, a = alias[t] }
            end
        end
        exit_memo[id] = ex
    end
    return ex
end
local function exit_guarded(G, node, src, ch)
    local ex = block_exits(G, node:parent(), src)
    if #ex == 0 then return false end
    local s = select(3, node:start())
    for _, x in ipairs(ex) do
        if x.e <= s and (x.t == ch() or x.a == ch()) then return true end
    end
    return false
end
-- the `local v = <chain>` aliases among the statements before `stmt` — for an absence test spelled on the alias:
-- `local v = c[k]; if not v then … c[k] = v end` (CART-1433). Asked only when the direct test failed.
local function aliases_before(G, stmt, src, ch)
    local al, s = nil, stmt:prev_named_sibling()
    while s do
        -- (the statement's shape is the LANGUAGE's question: alias_of reads it in the spec)
        local a = G.alias_of(s, src, ch())
        if a then al = al or {}; al[a] = true end
        s = s:prev_named_sibling()
    end
    return al
end

local function guard_class(c, n, src, G)
    local top = chain_top(c, n)
    local chain -- LAZY: most writes never reach a text comparison
    local function ch()
        if not chain then chain = ntext(top, src) end
        return chain
    end
    if G.rhs_setonce(top, src, ch) then return 2 end
    local class = 0
    local conds, nc, negcond, fnnode
    local node, p = top, tsutil.parent(top)
    while p do
        local pt = p:type()
        if G.fn[pt] then fnnode = p break end
        if G.exit_target and G.block[pt] and exit_guarded(G, node, src, ch) then return 2 end
        if G.cond[pt] then
            -- the condition is the first named child in both grammars
            -- (field() allocates a result table per call — this loop is
            -- per-write × per-ancestor, measured hot)
            -- (a grammar whose `if` may start with an INITIALIZER, or whose arms are told apart by FIELD and not by
            -- node type — go: `if v, ok := m[k]; !ok {` / `} else {` as a bare block — declares cond_of / arm, CART-1579)
            local cond = G.cond_of and G.cond_of(p) or p:named_child(0)
            local arm = G.arm and G.arm(p, node)
            if arm == 'init' then
                -- (an initializer runs unconditionally: no guard of this `if` covers it)
            elseif cond and node ~= cond then
                class = 1
                local at = node:type()
                if arm == 'else' or (arm == nil and at == G.else_t) then
                    if G.presence(cond, src, ch()) then return 2 end
                    negcond = negcond or cond
                elseif arm ~= 'elseif' and at ~= G.elseif_t then
                    -- (an arm 'then' — runs when the condition HOLDS though its node type reads as an else, ruby's
                    -- `unless … else`, CART-1584 — lands here: only the branch above had to be kept from it)
                    if conj_abs(G, cond, src, ch()) then return 2 end
                    if G.alias_of then
                        local al = aliases_before(G, p, src, ch)
                        if al and conj_abs(G, cond, src, ch(), al) then return 2 end
                    end
                    nc = (nc or 0) + 1
                    conds = conds or {}
                    conds[nc] = cond
                end
            end
        end
        node = p
        p = tsutil.parent(p)
    end
    -- pw: this write's BASE is a param of the enclosing fn — the
    -- param-MUTATION fact the purity fixpoint needs, and it is a
    -- LANGUAGE SEMANTIC: lua/js tables are reference-typed (`function
    -- f(t) t.x = 1` writes the CALLER's table), php arrays/scalars are
    -- VALUE-typed (a param write mutates a local copy — no fact; php
    -- object mutation and &-params belong to the by-ref rung).
    -- Name-matched to THIS fn's own params (~): closure writes to an
    -- outer fn's param are not attributed — a known honesty gap.
    local params = fnnode and param_map(fnnode, src, G.pfield)
    -- (and the locals DERIVED from them — `for _, spec in pairs(opt) do local v = spec[2]; v.k = 1` mutates opt,
    -- CART-1566 — per the language's own reading, memoized per function of this file)
    if params and G.derived_locals then params = M._with_derived(fnnode, src, params, G) end
    local pw
    -- (a STORE into the param — `t.x = 1`, `t[k] = 1` —, never the param itself: `t = t.kids[i]` rebinds a local and
    -- writes nothing the caller holds; it made core's `at`, and so locate_at, read as 'writes')
    if params and G.pw_refsem and leftmost(top) == c and top ~= c then
        pw = params[node_text(c, src)]
    end
    -- the param predicate (gp): only when guarded, not set-once, in a fn
    if class == 1 and params then
        for i = 1, nc or 0 do
            local gp = param_conj(G, conds[i], src, params)
            if gp then return 1, gp, pw end
        end
        if negcond then -- else-arm: the whole condition, negated
            local x = negcond
            x = tsutil.unparen(x)
            local i = params[node_text(x, src)]
            if i then return 1, -i, pw end
        end
    end
    return class, nil, pw
end

-- exported for on-demand re-analysis (the field atlas re-parses a file
-- and reruns the write/guard classifiers on live nodes)
M.guard_class = guard_class

--- the param predicate guarding a CALL (CART-1567): ±i when the call runs only if param i of its function `fn` is truthy
--- (+) / falsy (−) — a then-arm whose condition is (a conjunction over) the param, or an else / ELSEIF arm of `if <param>`.
--- vim.validate calls vim.deprecate only in `elseif type(name) == 'table'` after `if validator then`: −3, and every
--- caller passing a validator never reaches it. The innermost such guard (one is enough: the call runs only under it)
function M._call_gp(calln, src, G, fn)
    local params
    local node, p = calln, tsutil.parent(calln)
    while p and p ~= fn do
        if G.cond[p:type()] then
            local cond = G.cond_of and G.cond_of(p) or p:named_child(0)
            local arm = G.arm and G.arm(p, node)
            if arm ~= 'init' and cond and node ~= cond then
                params = params or param_map(fn, src, G.pfield)
                if not params then return nil end
                local at = node:type()
                if arm == 'else' or arm == 'elseif' or (arm == nil and (at == G.else_t or at == G.elseif_t)) then
                    local i = params[node_text(tsutil.unparen(cond), src)]
                    if i then return -i end
                else
                    local gp = param_conj(G, cond, src, params)
                    if gp then return gp end
                end
            end
        end
        node, p = p, tsutil.parent(p)
    end
end


-- The RAILS overlay pack's def-emitters ([[cartograph-modular-specs]]): reuse
-- the R3 def-emitter mechanism for ActiveRecord associations and `delegate`.
-- An association `has_many :posts` / `belongs_to :author` DEFINES instance
-- accessors (`Model#posts`, `Model#posts=`); `delegate :name, :email, to: …`
-- defines a delegating reader per method. These are Rails DSL, not base Ruby —
-- so they live in the pack, composed on only for a Rails corpus.
--
-- WHAT AN ASSOCIATION DEFINES is read off ActiveRecord's own builders (rails @ ed0f92c,
-- activerecord/lib/active_record/associations/builder/), `%s` the association's name (CART-1127):
--   every association      x, x=                                  association.rb:102-120 (define_readers/_writers)
--   belongs_to, has_one    reload_x, reset_x                      singular_association.rb:18-30
--                          build_x, create_x, create_x!           singular_association.rb:34-53, `unless polymorphic?`
--   belongs_to             x_changed?, x_previously_changed?      belongs_to.rb:165-178
--   has_many               <singular>_ids, <singular>_ids=        collection_association.rb:58-80 (`sing`: `%s` is the
--                          name SINGULARIZED, by ActiveSupport's own distilled rules — cartograph.inflect; a name the
--                          inflector refuses mints neither)
--   habtm                  `has_many name` (associations.rb:2042): the collection set
-- `ctor`: the constructors, defined unless the association is polymorphic. (The rails.dsl declaration below reads
-- `sing` NOT: the generator engine has no output transform, so generatorjoin reports those rows as a known difference.)
-- (one module-level local: this chunk is at Lua's 200-local ceiling)
local RB_ASSOC = (function ()
    local ctor = { 'build_%s', 'create_%s', 'create_%s!' }
    return {
        belongs_to = { '%s', '%s=', 'reload_%s', 'reset_%s', '%s_changed?', '%s_previously_changed?', ctor = ctor },
        has_one = { '%s', '%s=', 'reload_%s', 'reset_%s', ctor = ctor },
        has_many = { '%s', '%s=', sing = { '%s_ids', '%s_ids=' } },
        has_and_belongs_to_many = { '%s', '%s=', sing = { '%s_ids', '%s_ids=' } },
    }
end)()
local function ruby_rails_synth(tsroot, src)
    local out = {}
    -- may the association be POLYMORPHIC? (then ActiveRecord defines no constructors). Only a literal answers no: no
    -- `polymorphic:` option, or one whose value is `false` / `nil`; `polymorphic: true`, any other value, or a `**opts`
    -- splat that could carry it answers yes — a constructor that may not exist is not minted.
    -- @langs-ok ruby `pair` / `hash_splat_argument` / `hash_key_symbol` — the rails pack's own option harvest
    local function rails_maybe_polymorphic(args, src)
        for _, c in tsutil.inext, args, -1 do
            local t = c:type()
            if t == 'hash_splat_argument' then return true end
            if t == 'pair' then
                local k, v = c:field('key')[1], c:field('value')[1]
                local kt = k and k:type()
                if (kt == 'hash_key_symbol' or kt == 'simple_symbol') and k:named_child_count() == 0 then
                    local text = node_text(k, src):gsub('^:', '')
                    -- @langs-ok ruby `false` / `nil` literals of a ruby option pair (the rails pack is ruby-only)
                    if text == 'polymorphic' and not (v and (v:type() == 'false' or v:type() == 'nil')) then return true end
                end
            end
        end
        return false
    end
    local function owner(callnode)
        local p = callnode:parent()
        while p do
            local t = p:type()
            if t == 'class' or t == 'module' then
                local n = p:field('name')[1]
                return n and node_text(n, src)
            end
            p = p:parent()
        end
    end
    local function walk(n)
        -- @langs-ok ruby/python `call` node — this walk is the ruby symbol-argument harvest below
        if n:type() == 'call' then
            local m = n:field('method')[1]
            local mn = m and node_text(m, src)
            local args = mn and n:field('arguments')[1]
            if args and RB_ASSOC[mn] then
                local C = owner(n)
                if C then
                    -- the FIRST symbol is the association name → every method RB_ASSOC[mn] lists
                    for _, c in tsutil.inext, args, -1 do
                        -- @langs-ok ruby `simple_symbol` (`:sym`) — ruby-only literal, no analogue to mirror
                        if c:type() == 'simple_symbol' then
                            local sym = node_text(c, src):sub(2)
                            if sym:match('^[%a_][%w_]*$') then
                                local tpls = { unpack(RB_ASSOC[mn]) }
                                if RB_ASSOC[mn].ctor and not rails_maybe_polymorphic(args, src) then
                                    vim.list_extend(tpls, RB_ASSOC[mn].ctor)
                                end
                                for _, t in ipairs(tpls) do
                                    out[#out + 1] = { name = C .. '#' .. t:format(sym), node = c }
                                end
                                local one = RB_ASSOC[mn].sing and require('cartograph.inflect').singularize(sym)
                                for _, t in ipairs(one and RB_ASSOC[mn].sing or {}) do
                                    out[#out + 1] = { name = C .. '#' .. t:format(one), node = c }
                                end
                            end
                            break
                        end
                    end
                end
            elseif args and mn == 'scope' then
                -- `scope :name, body` defines the CLASS method Owner.name (activerecord scoping/named.rb:190,
                -- `singleton_class.define_method(name, …)`, rails @ ed0f92c); the body must be callable or rails
                -- raises, so a second positional argument of a callable SHAPE is required (a lambda, a `lambda {…}` /
                -- `proc {…}` call, a name holding one) — a routes.rb `scope "/admin" do` has no owner anyway (CART-0369)
                local C = owner(n)
                local kids = {}
                for _, c in tsutil.inamed, args, -1 do -- (NAMED kids: the commas are children too)
                    if not tsutil.is_comment(c) then kids[#kids + 1] = c end
                end
                -- @langs-ok ruby `simple_symbol` / callable shapes — the rails pack's own harvest
                local SCOPE_BODY = { lambda = true, call = true, identifier = true, constant = true, scope_resolution = true }
                if C and kids[1] and kids[1]:type() == 'simple_symbol' and kids[2] and SCOPE_BODY[kids[2]:type()] then
                    local sym = node_text(kids[1], src):sub(2)
                    if sym:match('^[%a_][%w_]*$') then out[#out + 1] = { name = C .. '.' .. sym, node = kids[1] } end
                end
            elseif args and mn == 'delegate' then
                local C = owner(n)
                if C then
                    -- every top-level symbol is a delegated method; the `to:`/
                    -- `prefix:`/`allow_nil:` options are pairs, skipped
                    for _, c in tsutil.inext, args, -1 do
                        -- @langs-ok ruby `simple_symbol` again, same harvest
                        if c:type() == 'simple_symbol' then
                            local sym = node_text(c, src):sub(2)
                            if sym:match('^[%a_][%w_]*$') then
                                out[#out + 1] = { name = C .. '#' .. sym, node = c }
                            end
                        end
                    end
                end
            end
        end
        for _, ch in tsutil.inext, n, -1 do walk(ch) end
    end
    walk(tsroot)
    return out
end

-- ★ THE SAME DSL AS A GENERATOR DECLARATION (CART-1125, the third reader): read by cartograph.generators, joined row
-- for row against ruby_rails_synth by tools/generatorjoin.lua. An association's FIRST argument is its name (the
-- rest are options: a scope lambda, `dependent:`); `delegate`'s symbol arguments are methods and its pairs are
-- options. The owner is the nearest class or module (associations are instance methods).
local rails_generator = {
    name = 'rails.dsl', source = 'spec', why = 'ActiveRecord associations and ActiveSupport delegate define methods',
    -- the owner is the nearest class or module: the same context the ruby.attr declaration reads (its `sep` unused)
    context = function (node, src) return require('cartograph.spec.ruby').generators[1].context(node, src) end,
    project = { simple_symbol = function (s) return (s:gsub('^:', '')) end },
    lang = 'ruby',
    forms = (function ()
        local IDENT, fs, verbs = '^[%a_][%w_]*$', {}, {}
        for v in pairs(RB_ASSOC) do verbs[#verbs + 1] = v end
        table.sort(verbs)
        local function outs(tpls)
            local o = {}
            for _, t in ipairs(tpls) do o[#o + 1] = { '$owner#' .. t:gsub('%%s', '${assoc}'), check = 'assoc', ok = IDENT } end
            return o
        end
        -- (read INDEPENDENTLY of rails_maybe_polymorphic, over the site's terms: the join tests it)
        local G = require 'cartograph.generators'
        local function monomorphic(V)
            for _, k in ipairs((V.rest and V.rest.kids) or {}) do
                if k.k == 'hash_splat_argument' then return 'no', 'a **splat may carry polymorphic:' end
                if k.k == 'pair' and k.kids and k.kids[1] and k.kids[2]
                        and G.text(k.kids[1]):gsub('^:', '') == 'polymorphic'
                        and k.kids[2].k ~= 'false' and k.kids[2].k ~= 'nil' then
                    return 'no', 'polymorphic: ' .. G.text(k.kids[2])
                end
            end
            return 'yes'
        end
        for _, v in ipairs(verbs) do
            local site, holes = v .. ' __assoc, __rest__', { assoc = { 'simple_symbol' } }
            local base = { unpack(RB_ASSOC[v]) }
            if RB_ASSOC[v].ctor then -- (the constructors only where the association is provably not polymorphic)
                fs[#fs + 1] = { name = v .. '+ctor', site = site, holes = holes, guard = monomorphic,
                    out = outs(vim.list_extend({ unpack(base) }, RB_ASSOC[v].ctor)) }
            end
            fs[#fs + 1] = { name = v, site = site, holes = holes, out = outs(base) }
        end
        -- `scope :name, body` -> the class method Owner.name; the body's domain is the callable shapes (CART-0369)
        fs[#fs + 1] = { name = 'scope', site = 'scope __name, __body, __rest__',
            holes = { name = { 'simple_symbol' }, body = { 'lambda', 'call', 'identifier', 'constant', 'scope_resolution' } },
            out = { { '$owner.$name', check = 'name', ok = IDENT } } }
        fs[#fs + 1] = { name = 'delegate', site = 'delegate __args__',
            out = { { '$owner#$s', each = 'args', as = 's', only = { 'simple_symbol' }, ok = IDENT } } }
        return fs
    end)(),
}

-- Zig-R5 receiver typing. `fn m(self: *Foo, x: Bar) { self.a(); x.b() }` — a
-- call `recv.method()` is typed by finding `recv` in the NEAREST enclosing
-- function_declaration's parameter list and reading its declared type. The
-- type is lexical + explicit, so this is sound and unambiguous — `self`
-- resolves per-method (no file-level collision), and a miss is honest.



M.spec = {
}

-- zig's spec (L0+L1) lives in its own module now — the first per-language
-- extraction ([[cartograph-spec-layering]] P1 step 2). Same table the inline
-- entry produced; the engine reads M.spec.zig identically.
M.spec.zig = require 'cartograph.spec.zig'
-- the simple languages (no dedicated helpers) — extracted modules, same tables
-- ([[cartograph-spec-layering]] P1). Before the typescript/tsx derivations,
-- which tbl_extend M.spec.javascript.
M.spec.c = require 'cartograph.spec.c'
M.spec.cpp = require 'cartograph.spec.cpp'
M.spec.scheme = require 'cartograph.spec.scheme'
M.spec.javascript = require 'cartograph.spec.javascript'
M.spec.go = require 'cartograph.spec.go'
M.spec.haskell = require 'cartograph.spec.haskell'
M.spec.lean = require 'cartograph.spec.lean' -- (CART-1882: tree-sitter-lean, installed through pkgit)
M.spec.erlang = require 'cartograph.spec.erlang'
M.spec.rust = require 'cartograph.spec.rust'
M.spec.python = require 'cartograph.spec.python'
M.spec.bash = require 'cartograph.spec.bash'
M.spec.odin = require 'cartograph.spec.odin' -- 11th module (moved via the move-set flow)
M.spec.ruby = require 'cartograph.spec.ruby' -- 12th (move-set flow; rails-pack helpers stay)
M.spec.php = require 'cartograph.spec.php' -- 13th (move-set flow; guard substrate → tsutil)
M.spec.lua = require 'cartograph.spec.lua' -- 14th (move-set flow; scope/guards/ecosystem detectors)
-- java (15th, LAST inline spec): java_var_type takes the scope model as a param
-- (threaded via qualify_call), so the generic tree_model/jvt_sm cache stays here;
-- the resolver reads _jdk_types back off the module (the interface gates are spec fields, CART-0692).
local javaspec = require 'cartograph.spec.java'
M.spec.java = javaspec

-- typescript is the javascript spec under another parser
M.spec.typescript = vim.tbl_extend('force', {}, M.spec.javascript)
M.spec.typescript.exts = { 'ts', 'mts', 'cts' } -- (.mts / .cts: TypeScript's ES-module and CommonJS files, CART-2218)

-- SCOPE-REGIME per language: declaration node types that are BLOCK-scoped (the
-- binding dies at its region's end); everything unlisted = function-scoped. The
-- per-language config home for flow's fine reaching (consumed via flow.build's
-- cfg.regime seam; was flow.REGIME, consolidated here alongside params_field /
-- is_method / df_ids). php/python/ruby have no block scope → no regime.
M.spec.lua.regime = { variable_declaration = 'block', local_declaration = 'block',
    local_variable_declaration = 'block' }
M.spec.javascript.regime = { lexical_declaration = 'block' } -- let/const; var = hoisted

-- ── EXTRA CONTROL NODES, PER LANGUAGE (CART-0363) ────────────────────────────
-- flow.lua's CTRL/PRELOOP sets are `*_statement`-shaped, which is one language's
-- spelling. A control node absent from them is emitted as a PLAIN ROW and du then
-- harvests its whole subtree, so THE BODY GETS NO ROWS AT ALL — no CFG, no
-- per-statement def/use, nothing for df / reaching / liveness / LICM / untangle /
-- extract / the clone tiers to read. MEASURED before this existed: ruby opened ZERO
-- control structures (2219 opaque on rails/activerecord alone), ghost lost 594
-- for-of/for-in sites and jquery 91.
--
-- ★ THREADED FROM THE SPEC RATHER THAN GROWN AS A UNION, which is the v120 precedent
-- recorded in cache.lua: "flow's nested-function stop was a hardcoded cross-language
-- union ... now threaded per-language from the spec". A union is how the set got one
-- language's spelling in the first place.
--
-- `ctrl` = also a control statement (recurse its sub-regions).
-- `preloop` = of those, the ones tested BEFORE the body, so a zero-trip skip is
-- feasible and the back-edge wires to the head.
M.spec.javascript.ctrl = { for_in_statement = true }   -- for…of AND for…in share the type
M.spec.javascript.preloop = { for_in_statement = true }
-- ★ THE JS SWITCH BODY WAS 100% OPAQUE (CART-0390) — java's situation before CART-0363, one
-- language over. js spells it `switch_statement > switch_body > switch_case / switch_default`,
-- and flow classified NONE of the three, so the body was emitted by the generic fallback as
-- ONE plain row and every statement inside folded into it. Measured: a two-arm switch with
-- four statements produced exactly TWO rows.
-- ★ IN THE SPEC, NOT THE BASE SETS, and that distinction is the whole `pattern` lesson again:
-- `switch_body`/`switch_default` are js-family only, but `switch_case` IS ALSO ZIG AND ODIN
-- (checked via language.inspect across all 17 grammars). A base entry would have silently
-- re-modelled two other languages' switches. The seam exists for exactly this.
M.spec.javascript.body = { switch_body = true }
M.spec.javascript.clause = { switch_case = 'case', switch_default = 'case' }
-- ('case' for BOTH: the arm-vs-default distinction is made by whether the arm has a LABEL,
--  not by its spelling, so `switch_default` gets a proper case row like C's `default_statement`)
M.spec.typescript.ctrl = M.spec.javascript.ctrl
M.spec.typescript.preloop = M.spec.javascript.preloop
M.spec.typescript.body = M.spec.javascript.body
M.spec.typescript.clause = M.spec.javascript.clause

-- RUBY (CART-0363). Verified by parsing each form and reading the grammar's own names:
--   if / unless   {condition, consequence -> `then`, alternative -> `elsif` | `else`}
--   while / until {condition, body -> `do`}
--   case          {value}, with `when` {pattern, body} children
--   for           {pattern, value, body -> `do`}
-- ★ ALL FOUR CLASSES ARE NEEDED. `ctrl` alone opens the loop and then folds its whole body
-- into one row, because `then`/`do` are not `block` and so are not recognised as regions.
-- Ruby opened ZERO control structures before this: 2219 opaque on rails/activerecord alone.
-- ★ A MAP FROM NODE TYPE TO ROLE, not a bare set (CART-0382). `true` = a control statement
-- with no special role; 'if' = successors' IF branch, which detects an EXHAUSTIVE false arm
-- and WITHHOLDS the skip edge. Ruby's `if` is spelled `if`, so it never matched flow's base
-- IF_T (`if_statement`/`if_expression`) and fell to the generic branch, which adds an edge to
-- every child AND to the next statement — so `if a … else … end` claimed control could skip
-- BOTH arms. Sound (over-approximate) but false, and optapply's PRE is built on exactly that
-- exhaustiveness. The role lives on `ctrl` so it cannot drift away from it.
M.spec.ruby.ctrl = { ['if'] = 'if', ['unless'] = 'if', ['while'] = true,
    ['until'] = true, ['case'] = 'switch', ['for'] = true,
    -- `begin … rescue … ensure … end`, role 'try': its handlers are reachable from any point
    -- in the body, which is what the TRY branch of successors models. It was `kind=stmt`
    -- before, so the WHOLE block folded into one row and body + handler had no rows at all
    -- (CART-0386). 187 sites in activerecord/lib, 632 in discourse/app.
    ['begin'] = 'try',
    -- THE MODIFIER FORMS ARE THE DOMINANT REMAINDER, not a corner: measured 738 `x if c`
    -- and 311 `x unless c` on rails/activerecord alone, against 1575 rows the block forms
    -- opened. `{condition, body}` where body is a single statement rather than a region —
    -- the emit fallback handles that, which is the same path a C-family unbraced body takes.
    -- cfg.lua already models both in its COND set (and unless_modifier in INVERTED), so this
    -- brings the ROW model level with the dominance model rather than ahead of it.
    if_modifier = 'if', unless_modifier = 'if',
    -- ★ AND THE LOOP MODIFIERS, which were in no set at all (CART-1889): `x while c` and ruby's post-test loop
    -- `begin … end while c` were each ONE plain row — the begin's statements had no rows anywhere. The grid's
    -- `begin`-wrapped modifier cells (CART-0405) found 30 of them; they had been SKIPPED as illegal before.
    while_modifier = true, until_modifier = true }
-- PRE-condition: the test runs before the body, so a zero-trip skip is feasible and the
-- back-edge wires to the head. `until` is a while with an INVERTED condition, which cfg.lua
-- already models (its INVERTED set) — the loop STRUCTURE is identical, so it belongs here.
-- ★ The loop MODIFIERS too, though `begin … end while c` runs its body FIRST: a node-type set cannot tell
-- `x while c` (tests first) from the begin form, and pre-test is the SOUND side of the two — it adds a zero-trip
-- edge the begin form never takes, where post-test would claim `x while c` always runs x (CART-1889).
M.spec.ruby.preloop = { ['while'] = true, ['until'] = true, ['for'] = true,
    while_modifier = true, until_modifier = true }
M.spec.ruby.body = { ['then'] = true, ['do'] = true }
-- a MAP, not a set: the value names WHICH clause class, so clause() can dispatch without
-- two more spec keys. `elsif` is a guard over a body (condition + consequence), `when` is a
-- switch case (pattern + body), `else` is the plain alternative.
-- ★ THE VALUE NAMES THE ROLE, and for `rescue`/`ensure` it has to: neither spelling contains
-- a tell the name-substring fallback could match, so `ensure` would have become a generic
-- 'clause' that successors' TRY branch routes as an ordinary sibling rather than the
-- normal-completion path. 'catch' also routes `rescue` to the BINDING treatment, so
-- `rescue E => e` defs `e` instead of reading a variable nothing defines.
M.spec.ruby.clause = { ['elsif'] = 'elseif', ['else'] = 'else', ['when'] = 'case',
    ['rescue'] = 'catch', ['ensure'] = 'finally' }
-- ── ATTACHED BLOCKS (CART-0363 part B) ──────────────────────────────────────────────
-- ★ THE FORM RUBY IS ACTUALLY WRITTEN IN. Measured: activesupport 464 `do…end` + 403 brace
-- blocks, 18% of its statements inside one; activerecord 1200 + 708, 20%. Until now a whole
-- block was ONE row — `xs.each do |x| g(x); h(x) end` came back as a single `call` row with
-- use={xs,each,x,g,h} — so the largest single population of ruby statements had no rows at
-- all, exactly the condition part A removed for `if`/`while`/`case`/`begin`.
-- ★ AND `x` WAS A USE. The block parameter is the THIRD phantom free variable this ticket
-- found, after the collection-loop variable and the exception variable: a read of a name
-- nothing defines, which liveness, reaching and narrowing all believe.
--
-- ★ MODELLED AS A PRE-CONDITION LOOP, WHICH IS THE ONE SOUND CHOICE FOR ALL THREE USES.
-- A block is a loop body for `each` (0..n times), a once-runner for `tap`, and a DEFERRED
-- body for `lambda`. A plain region would claim exactly-once, which is UNSOUND for `each` —
-- the same way a missing back edge was for js for-of. Pre-condition covers all three: the
-- zero-trip skip admits "never ran", the back edge admits "ran many times". A method ->
-- semantics table (each=loop, tap=once, lambda=deferred) is the PRECISION refinement and
-- belongs in a profile, not in the base model, where a wrong entry would be unsound.
--
-- ★ `block` IS IN EIGHT GRAMMARS — go java lua odin python ruby rust zig, checked via
-- language.inspect — AND IN LUA IT IS THE REGION CONTAINER ITSELF. So this can only ever
-- live in the spec. A base entry would have re-modelled seven other languages' bodies as
-- ruby blocks. `do_block`/`block_body`/`body_statement`/`block_parameters` are ruby-only.
M.spec.ruby.ctrl['do_block'] = true
M.spec.ruby.ctrl['block'] = true
M.spec.ruby.preloop['do_block'] = true
M.spec.ruby.preloop['block'] = true
-- the two block body containers. `body_statement` is also a METHOD's body, which is reached
-- through fn_body's `body` FIELD and region()'s named-children walk — neither consults this
-- set — and `begin` hangs its statements DIRECTLY (verified by parse), so adding it here
-- moves nothing but the block case.
M.spec.ruby.body['body_statement'] = true
M.spec.ruby.body['block_body'] = true
-- ★ THE FIFTH CLASS: <attached block type> -> <field holding its binder list>. A MAP because
-- the field is needed anyway (the head's defs are read off it) and a sibling key would be a
-- drift pair — the same argument that made `ctrl` a role map. flow's du stops at these
-- UNCONDITIONALLY and hands them back, because a block can hang off a call ANYWHERE in the
-- statement (`q = xs.map { … }` puts it under an assignment's RHS), so no field on the ROW's
-- own node can find it.
M.spec.ruby.blocks = { do_block = 'parameters', block = 'parameters' }
M.spec.typescript.regime = M.spec.javascript.regime
-- TS-ONLY declarations (interface/enum) — added to the typescript spec ALONE:
-- these node types don't exist in the JS grammar, so they can't live in the
-- shared `functions` query (it must compile under both). Routed to handle_iface
-- via the @tsiface/@tsenum catch-all capture (defn+cat, no @name → the
-- handle_iface branch of the dispatch), which mints a browse-only TYPE node +
-- its members. Concatenated into `combined` through the `interface` slot.
M.spec.typescript.interface = [=[
    (interface_declaration name: (type_identifier) @tsiface) @def
    (enum_declaration name: (identifier) @tsenum) @def
    (type_alias_declaration name: (type_identifier) @tstype) @def
    (internal_module name: (identifier) @tsns) @def
]=]
-- CLASS INHERITANCE (pivot B2) → data.extends → resolve_super. The two grammars
-- shape `extends` DIFFERENTLY, so each spec gets its own query: JS's class_heritage
-- holds the superclass expression DIRECTLY; TS wraps it in an extends_clause. A
-- dotted superclass (`extends ns.Base`) captures the member_expression's PROPERTY
-- (the bare `Base` a class node is keyed by), so handle_super's name matches.
-- A mixin-call superclass (`extends mix(Base)`) is deliberately NOT captured —
-- not statically a named class. (class name = identifier in JS, type_identifier
-- in TS.) implements/interface-extends are set-valued → the resolve_interface
-- linker's territory, not this single-parent extends map.
M.spec.javascript.super_query = [=[
    (class_declaration name: (identifier) @child
        (class_heritage (identifier) @parent))
    (class_declaration name: (identifier) @child
        (class_heritage (member_expression property: (property_identifier) @parent)))
]=]
M.spec.typescript.super_query = [=[
    (class_declaration name: (type_identifier) @child
        (class_heritage (extends_clause (identifier) @parent)))
    (class_declaration name: (type_identifier) @child
        (class_heritage (extends_clause
            (member_expression property: (property_identifier) @parent))))
]=]
-- INTERFACES (CART-0692) → data.implements, the SET-valued arm handle_super's single parent cannot hold: a class's /
-- abstract class's `implements I, ns.J, G<T>` and an interface's `extends L, M` (cintf). ROWS ONLY, NO REDIRECT:
-- typescript is STRUCTURAL — any object of the right shape conforms, so an `implements` clause does not bound the
-- implementer set — and the javascript family declares no iface_bean / iface_markers, so resolve_interface draws no
-- candidate from these rows (a language redirects only through gates it declares). What reads them: the LSP
-- textDocument/implementation handler (interface → implementers, I.m → each C.m), the hierarchy lint's maps.
M.spec.typescript.iface_query = [=[
    (class_declaration name: (type_identifier) @ichild
        (class_heritage (implements_clause
            [ (type_identifier) (generic_type) (nested_type_identifier) ] @iface))) @idecl
    (abstract_class_declaration name: (type_identifier) @ichild
        (class_heritage (implements_clause
            [ (type_identifier) (generic_type) (nested_type_identifier) ] @iface))) @idecl
    (interface_declaration name: (type_identifier) @ichild
        (extends_type_clause
            [ (type_identifier) (generic_type) (nested_type_identifier) ] @iface)) @idecl
]=]
-- A supertype's KEY (shared by handle_super and the iface pass): a type keys by its bare name as classes and interfaces
-- are keyed — `G<T>` by `G`, a namespace-qualified `ns.J` by `J` (the same last-segment rule super_query applies to
-- `extends ns.Base`) with `written` = ns.J. A qualified name whose last segment is the child's own (`class Logger
-- implements types.Logger`) names ANOTHER module's type, and keyed bare it would be a row C → C: none. The extends
-- captures (identifier / property_identifier) pass through unchanged. (A `do` block: the chunk is at Lua's 200-local cap)
do
local function ts_super_name(node, src, child)
    if not node then return nil end
    local t = node:type()
    if t == 'generic_type' then return ts_super_name(node:field('name')[1], src, child) end
    if t == 'nested_type_identifier' then
        local written = node_text(node, src):gsub('%s+', '')
        local last = written:match('([%w_$]+)$')
        if not last or last == child then return nil end
        return last, written
    end
    return node_text(node, src)
end
M.spec.typescript.super_name = ts_super_name
end
-- CLASS FIELD-ARROWS: `class C { m = () => {} }` / `private m = async () => {}` —
-- a field whose value is a function is a method in all but grammar (React class
-- components + services define handlers this way, called via this.m()). Keyed
-- `C.m` (qualify unwraps the field def to class_body), so B3 this-typing resolves
-- them. Per-grammar: JS field_definition `property:`, TS public_field_definition
-- `name:` (the query for one doesn't compile under the other → separate slots).
M.spec.javascript.fields = [=[
    (field_definition property: (property_identifier) @name value: (arrow_function) @def)
    (field_definition property: (property_identifier) @name value: (function_expression) @def)
]=]
M.spec.typescript.fields = [=[
    (public_field_definition name: (property_identifier) @name value: (arrow_function) @def)
    (public_field_definition name: (property_identifier) @name value: (function_expression) @def)
]=]
-- .tsx (React TS): the tsx grammar is typescript + JSX, so the typescript spec
-- (all its queries/hooks) applies verbatim under another PARSER — the same
-- "TS is the JS family under another grammar" move as typescript. Cloned AFTER
-- typescript's interface/super_query are set so tsx inherits them; exts override
-- to {tsx}. elang_for folds tsx → the javascript family (so .tsx↔.ts↔.js↔.jsx are
-- one resolution language); parse_lang_for keeps the tsx grammar for parsing.
M.spec.tsx = vim.tbl_extend('force', {}, M.spec.typescript)
M.spec.tsx.exts = { 'tsx' }
M.spec.rust.regime = { let_declaration = 'block' }
M.spec.c.regime = { declaration = 'block' }
M.spec.cpp.regime = { declaration = 'block' }
M.spec.java.regime = { local_variable_declaration = 'block' }
M.spec.go.regime = { short_var_declaration = 'block', var_declaration = 'block' }

local LIT_DEPTH, LIT_ITEMS, NAME_CAP = 6, 64, 48

-- ── helpers ──────────────────────────────────────────────────────────────────


local function pos_of(n)
    local sr, sc, er, ec = n:range()
    return { start = { line = sr, char = sc }, ['end'] = { line = er, char = ec } }
end
--- (CART-1406) a module VALUE as the extractor records it: the spec's { mod = name } -> the module FILE (the import
--- resolution an import edge gets), { call = callee node } -> that callee's range 'sl:sc:el:ec' (the call record's `at`)
--- -> { file | nil, rangekey | nil } | nil
M._MODVAL = setmetatable({}, { __mode = 'k' })
function M._modval(v, spec, file, importable, root, tp)
    if not v then return nil end
    if v.mod then
        -- (memo per importable set: `M.f()` through `local M = require 'x'` asks for x at every call)
        local memo = M._MODVAL[importable]
        if not memo then memo = {}; M._MODVAL[importable] = memo end
        local key = file .. '\0' .. v.mod
        local f = memo[key]
        if f == nil then
            f = spec.resolve_import and spec.resolve_import(v.mod, importable, file, root, nil, tp) or false
            memo[key] = f
        end
        return f and { f } or nil
    end
    if v.call then
        local sr, sc, er, ec = v.call:range()
        return { nil, sr .. ':' .. sc .. ':' .. er .. ':' .. ec }
    end
end

-- ★ INSTANCE STATE ON THE WRITE AXIS (CART-1575): a method's reads and writes through its RECEIVER (`self.f`, `this.f`)
-- become `use` edges to one `field` node per (file, class, field) — rw from the language's own is_write, the guard
-- class from guard_class (so `if self._cache is None: self._cache = …` is SET-ONCE like a module memo). The records
-- come from cartograph.fieldstate (which binds the receiver only where the language does). File-local facts, minted in
-- the definition pass, so the parallel audit keeps them (only killed `ref` pairs are dropped). A `field` node is no
-- `var`: every census and lint over module variables is unchanged by it.
function M._mint_fields(file, lang, tsroot, src, spec, data, uid)
    local FS = require 'cartograph.fieldstate'
    if not (FS.LANGS[lang] and spec and spec.is_write and spec.write_gate) then return end
    local recs = FS.collect(lang, tsroot, src)
    if #recs == 0 then return end
    local fn_id = {} -- the minted functions of this file, by where their node starts
    for _, n in ipairs(data.nodes) do
        if n.file == file and (n.kind == 'function' or n.kind == 'method') and type(n.range) == 'table' and n.range.start then
            fn_id[n.range.start.line .. ':' .. n.range.start.char] = n.id
        end
    end
    local fields, edges, G = {}, {}, spec.guards
    for _, r in ipairs(recs) do
        local fsr, fsc = r.fn:range()
        local from = fn_id[fsr .. ':' .. fsc]
        if from then
            local key = r.class .. '.' .. r.field
            local fnode = fields[key]
            if not fnode then
                local fp = pos_of(r.parent)
                fnode = { id = uid(('%s::field:%s@%d'):format(file, key, fp.start.line)), name = key, kind = 'field',
                    file = file, range = fp, order = fp.start.line }
                fields[key] = fnode
                data.nodes[#data.nodes + 1] = fnode
            end
            local write, reads = false, nil
            if spec.write_gate[r.parent:type()] then
                local w, _, rd = spec.is_write(r.node, r.parent, src)
                write, reads = w and true or false, rd -- (reads: a memo call tests its slot too, CART-1585)
            end
            local k = from .. '\31' .. fnode.id
            local e = edges[k]
            if not e then
                e = { from = from, to = fnode.id, kind = 'use', at = {} }
                edges[k] = e
                data.edges[#data.edges + 1] = e
            end
            e.at[#e.at + 1] = pos_of(r.node)
            local mode = write and (reads and 3 or 2) or 1
            if e.rw ~= mode and e.rw ~= 3 then e.rw = e.rw and 3 or mode end
            if write then
                local g = (G and guard_class(r.node, r.parent, src, G) or 0) + 1
                if not e.gw or g < e.gw then e.gw = g end
            end
        end
    end
end

local function cap_node(ns)
    if type(ns) == 'table' and ns[1] ~= nil then return ns[#ns] end
    return ns
end

-- A MULTI-ASSIGNMENT's value for ONE of its names (CART-1488): a vars query `(list (identifier) @vname) (list (_)
-- @value)` hands every name the FIRST value — `local pack_u32, getter = bytecol.pack_u32, bytecol.reader_u32` made
-- `getter` an alias of pack_u32 (a wrong call edge), and const-fold would read `local a, b = 'x', 'y'` as b = 'x'.
-- Name i takes value i; past the last value (`local a, b = f()`: b is f's SECOND return) it has none. A name and
-- value under one parent, or a single name, are left as captured.
local function pair_value(vnamen, valn)
    if not (vnamen and valn) then return valn end
    local np, vp = vnamen:parent(), valn:parent()
    if not (np and vp) or np == vp or np:id() == vp:id() then return valn end
    local function items(p)
        local out = {}
        for i = 0, p:named_child_count() - 1 do
            local c = p:named_child(i)
            if not c:extra() then out[#out + 1] = c end -- (a comment is an EXTRA in every grammar, whatever it is named)
        end
        return out
    end
    local names = items(np)
    if #names < 2 then return valn end
    local idx
    for i, c in ipairs(names) do if c:id() == vnamen:id() then idx = i end end
    if not idx then return valn end
    return items(vp)[idx]
end
M._pair_value = pair_value
M._mention_field = mention_field
--- is identifier `a` (named `an`) BOUND at its own site — the nearest binder the scope model sees there? -> that
--- binder's DECLARATION ROW (-1 for a param: scope-wide), or nil when free. An argument bound so is that binding: the
--- callback upgrade joins it to no function by name — except the same-file def that starts ON that row, which the
--- binder IS (`local function f`, `local f = function`, java's `Function<A, B> KEY = v -> …`) (CART-1598)
function M._bound_value(an, a)
    if not jvt_sm then return nil end
    local chain, k = jvt_sm.resolve(an, a)
    if k == 0 then return nil end
    -- (a use INSIDE its binder's own declaration — `x := x()`, `let p = wrap(p)`, lua's `local x = x or {}` —
    -- reads the OUTER binding: the new one's scope starts after it, CART-1602. The next binder out answers, not "none":
    -- go's `index, err := prep(index)` inside `for _, index := range xs` reads the range variable, and nil had let the
    -- callback upgrade join the argument to the file's `func index` by name, CART-2152)
    local ub = select(3, a:start())
    local b
    for i = 1, k do
        local x = chain[i]
        -- (BYTES, not rows: `x := mk(); x()` on one line is a use AFTER the declaration)
        if not (x.ab and x.abe and ub >= x.ab and ub < x.abe) then b = x; break end
    end
    if not b then return nil end
    if b.byname then return nil, nil, b.alias end -- (no value of its own: the name decides, CART-1651; a same-name FIELD alias says so — the third value, CART-1715)
    return b.at or b.row or -1, b.ate -- (the declaration's first and last row: a def starting in it is the binder's)
end
--- the BINDER an argument name has at its own site, as one number (argv's `bd`, CART-1715 — so a consumer decides by
--- the binding, never by the name): row >= 0 = bound at the file's OUTERMOST scope, declared on that row; -1 = no
--- binder (a global); -2 = a parameter of an inner scope; <= -3 = an inner local declared on row -bd - 3; nil = the
--- language has no scope model
function M._binder(an, a)
    if not jvt_sm then return nil end
    local b, top = jvt_sm.binder(an, a)
    if not b then return -1 end
    if top then return b.row or 0 end
    return b.row and (-b.row - 3) or -2
end
--- the BINDER an expression's ROOT name has at its site, as a key (CART-1715): `L` in `L.scratch()` / `function
--- L.scratch()` -> 'local@<scope row>:<binder row>' | 'param@<scope row>:nil' | 'g' (a global) | nil (a bare name, or no
--- scope model). Two dotted names with the same spelling name the same table only where their roots' keys agree
--- `obj['name']` -> 'obj.name' when the LAST named child is a quoted identifier-shaped string and the object's text
--- holds no bracket of its own (`a[i]['x']` stays as it is) | nil (CART-0470)
function M._bracket_member(n, src)
    local nk = n:named_child_count()
    if nk < 2 then return nil end
    local key, obj = n:named_child(nk - 1), n:named_child(0)
    local kn = key and node_text(key, src):match('^["\']([%a_][%w_]*)["\']$')
    local ot = kn and obj and node_text(obj, src)
    if not (ot and ot:match('^[%a_][%w_.]*$')) then return nil end
    return ot .. '.' .. kn
end
function M._root_key(x)
    if not jvt_sm or not x then return nil end
    local t = x:type()
    if t ~= 'dot_index_expression' and t ~= 'method_index_expression' then return nil end
    -- @langs-ok lua index expressions only: the early return above admits no other grammar's node
    while x and x:type() ~= 'identifier' do
        t = x:type()
        if t ~= 'dot_index_expression' and t ~= 'method_index_expression' and t ~= 'bracket_index_expression' then return nil end
        x = x:field('table')[1]
    end
    if not x then return nil end
    local b, _, sn = jvt_sm.binder(vim.treesitter.get_node_text(x, jvt_src), x)
    if not b then return 'g' end
    return ('%s@%d:%s'):format(tostring(b.kind), sn and select(1, sn:start()) or -1, tostring(b.row))
end
--- the binder key (M._root_key's) of the NAME a statement binds, asked at a node inside that statement — `A` in
--- `local A = require('x')` is this declaration's own A, `A = require('x')` the A in scope there (CART-2157) | nil (no
--- scope model)
function M._bind_key(name, n)
    if not jvt_sm or not n then return nil end
    local b, _, sn = jvt_sm.binder(name, n, true)
    if not b then return 'g' end
    return ('%s@%d:%s'):format(tostring(b.kind), sn and select(1, sn:start()) or -1, tostring(b.row))
end
--- does an identifier ARGUMENT with binder `bd` (argv's, M._binder) name the function `n`? (CART-1715 / 1733: the cbarg
--- pre-scans marked the globally-unique function of the argument's NAME — tools/erldistill.lua's own `local release`
--- marked transport.lua's `release`, and the mark depended on which pass saw it.) No scope model / no binder (a global):
--- the language names it. A binder with a row: n must be declared in that file at or after it (a forward declaration's
--- later `function f`). A parameter: never
-- ★ WHERE A BARE NAME NEVER DENOTES A DECLARED FUNCTION (CART-1969). In java an identifier argument is a VARIABLE — a
-- local, parameter, field or record component — and a method is passed only as a method reference (`Foo::m`), another
-- node. So `f(x)` names a function only when x's VALUE is one: a lambda bound to the name, minted as a `vfn` node
-- (`static final Function<A, B> KEY_NAME = v -> …; xs.map(KEY_NAME)`, also inherited from a superclass or another
-- file). A declared method or a record's accessor is never it: `new Status(growCount, capacity, …)` had linked the
-- FIELDS to Status::capacity() / growCount(), `assertSliceOffsets(…, numCentroids)` the component to a method.
-- A spec that says so (`arg_fn_values = false`) gates the callback upgrade on the TARGET. (The cbarg pre-scans need no
-- gate: they look the argument up in the EXACT index, and java's functions are keyed qualified — `Status::capacity` —
-- so a bare argument never reaches one there; measured, a gate in _arg_is_fn changed nothing and survived mutation.)
-- (memo per file on M: this chunk is at Lua's 200-local limit)
M._arg_fn_values_memo = {}
function M._arg_fn_values(file)
    if not file then return true end
    local v = M._arg_fn_values_memo[file]
    if v == nil then
        local lang = M.lang_of(file)
        local sp = lang and M.spec[lang]
        v = not (sp and sp.arg_fn_values == false)
        M._arg_fn_values_memo[file] = v
    end
    return v
end
--- may an identifier argument in `file` name function node `n` at all? (CART-1969: only a function VALUE, where the
--- language has no bare method values)
function M._arg_may_name(file, n)
    return M._arg_fn_values(file) or (n and n.vfn) == true
end
function M._arg_is_fn(bd, file, n)
    if bd == nil or bd == -1 then return true end
    local row = bd >= 0 and bd or (bd <= -3 and -bd - 3) or nil
    local nrow = n.order or (n.range and n.range.start and n.range.start.line)
    return row ~= nil and n.file == file and nrow ~= nil and nrow >= row
end
--- the same rule from the fn RANGES alone (the id pass has no parent map): the innermost range strictly enclosing
--- def `id`'s must contain the mention (line, col); a top-level def is visible everywhere in its file (CART-1562)
local VIS_ENC = setmetatable({}, { __mode = 'k' }) -- ranges list -> { n = #ranges, [id] = enclosing range | false }
function M._visible_from(id, ranges, line, col)
    local memo = VIS_ENC[ranges]
    if not memo or memo.n ~= #ranges then memo = { n = #ranges }; VIS_ENC[ranges] = memo end
    local enc = memo[id]
    if enc == nil then
        local own
        for _, r in ipairs(ranges) do if r.id == id then own = r break end end
        enc = false
        if own then
            for _, r in ipairs(ranges) do
                if r ~= own and (r.s < own.s or (r.s == own.s and (r.sc or 0) < (own.sc or 0)))
                    and (r.e > own.e or (r.e == own.e and (r.ec == nil or own.ec == nil or r.ec >= own.ec)))
                    and (not enc or r.s > enc.s or (r.s == enc.s and (r.sc or 0) > (enc.sc or 0))) then enc = r end
            end
        end
        memo[id] = enc
    end
    if not enc then return true end
    local after = line > enc.s or (line == enc.s and col >= (enc.sc or 0))
    local before = line < enc.e or (line == enc.e and (enc.ec == nil or col < enc.ec))
    return after and before
end
--- a function's params plus the locals DERIVED from them (G.derived_locals, CART-1566), memoized per (file text,
--- function node) — guard_class asks it once per WRITE
local DERIVED_SRC, DERIVED_MEMO, DERIVED_RAW = nil, {}, {}
-- the derived locals alone, memoized the same way (both entry points share it: _derived_of had walked every def's body
-- again, 2.4 walks per function)
local function derived_raw(fnnode, src, params, G)
    if DERIVED_SRC ~= src then DERIVED_SRC, DERIVED_MEMO, DERIVED_RAW = src, {}, {} end
    local k = fnnode:id()
    local d = DERIVED_RAW[k]
    if d == nil then d = G.derived_locals(fnnode, src, params) or false; DERIVED_RAW[k] = d end
    return d or nil
end
function M._with_derived(fnnode, src, params, G)
    local d = derived_raw(fnnode, src, params, G) -- (also resets both memos on a new text)
    local k = fnnode:id()
    local m = DERIVED_MEMO[k]
    if m == nil then
        if d then
            m = {}
            for nm, i in pairs(params) do m[nm] = i end
            for nm, i in pairs(d) do if m[nm] == nil then m[nm] = i end end
        else m = false end
        DERIVED_MEMO[k] = m
    end
    return m or params
end
--- the candidates a call under a STDLIB PREFIX may bind (CART-1499, CART-1614). A def in the call's own file: a runtime
--- OVERRIDE (`table.sort = function …` in a tactic) reaches only the file it runs in. Else a def the active PROFILE
--- names as the runtime's own source: the tree IS the stdlib ($VIMRUNTIME's editor.lua defines vim.deprecate for
--- shared.lua's 6 calls; 964 runtime calls were refused `prefix` on such a def). The test is the FILE, not the key: the
--- profile's keys miss `vim.x = function` defs. Never a declaration stub (`decl`, CART-1615)
local SIGFILES = setmetatable({}, { __mode = 'k' })
function M._prefix_own(cands, file, spec)
    local own = {}
    for _, n in ipairs(cands) do if n.file == file then own[#own + 1] = n end end
    -- (an own-file def AND the runtime's both stay: the resolver's same-file preference picks the override)
    local prof = spec and spec._profile
    if not (prof and prof.sigs) then return own end
    local sf = SIGFILES[prof]
    if not sf then
        sf = {}
        for _, sg in pairs(prof.sigs) do if sg.file then sf[sg.file] = true end end
        SIGFILES[prof] = sf
    end
    for _, n in ipairs(cands) do
        local f = not n.decl and n.file ~= file and n.file
        -- (relative to the runtime's lua/ dir; the tree may be rooted above it: `lua/vim/_core/editor.lua`)
        local hit = f and sf[f]
        local s = f and not hit and f:find('/', 1, true)
        while s and not hit do hit = sf[f:sub(s + 1)]; s = f:find('/', s + 1, true) end
        if hit then own[#own + 1] = n end
    end
    return own
end
--- a stdlib-prefixed call with NO def of its exact name, inside the stdlib's own tree (CART-1619): the PROFILE names the
--- file defining it (`vim.fs#joinpath` -> vim/fs.lua), where it is a module MEMBER (`M.joinpath`) — the runtime loads
--- `vim.fs` lazily through vim's __index (`require('vim.' .. key)`), the same file the distiller keyed it by. The
--- unique non-decl def of that tail in that file answers (hedged: the profile's claim); nil else. 309 runtime calls
--- were refused `prefix` on such a member (vim.fs.joinpath 26, vim.fs.normalize 22, vim.treesitter.get_node_text 14)
function M._prefix_profile_def(name, spec, tail)
    local sigs = spec and spec._profile and spec._profile.sigs
    if not sigs then return nil end
    local owner, member = name:match('^(.+)%.([%w_]+)$')
    local sg = owner and sigs[owner .. '#' .. member]
    local sf = sg and sg.file
    if not sf then return nil end
    local fit
    for _, n in ipairs(tail[member] or {}) do
        local f = not n.decl and (n.kind == 'function' or n.kind == 'method') and n.file
        if f and (f == sf or f:sub(-#sf - 1) == '/' .. sf) then
            if fit and fit.id ~= n.id then return nil end
            fit = n
        end
    end
    return fit
end
--- the derived locals ALONE, for the function node (effects' arg_target maps a handed-on derived local to its param)
function M._derived_of(defn, src, G)
    if not (G and G.derived_locals) then return nil end
    local pm = param_map(defn, src, G.pfield)
    return pm and derived_raw(defn, src, pm, G) or nil
end
--- a def NESTED in another function is visible only inside it (CART-1562): `pcall(require, m)` in one function had
--- upgraded to ANOTHER function's `local require = function () end`. -> true when t2's enclosing fn does not enclose
--- the call's function fnid (a top-level t2, or one the call sits inside, is visible)
function M._nested_unseen(t2, fnid, parent_fn)
    local owner = parent_fn and t2 and parent_fn[t2.id]
    if not owner then return false end
    local f = fnid
    while f do
        if f == owner.id then return false end
        local p = parent_fn[f]
        f = p and p.id or nil
    end
    return true
end
--- the bare CALL's veto (CART-1602): a callee bound at its site resolves to no function but the def its binder
--- declares -> the fn-value refusal, or nil
--- ★ THE CLASS VETO (CART-0735): a call whose key names a class (`T::m`, `T::__construct`) resolves into a target
--- only when the two are the SAME CLASS by the language's own name rules — the call's class as written, read through
--- the CALLING file's namespace and `use` aliases, against the target class in ITS file's namespace. A definition key
--- is a bare class name, so the lookup alone bound `new Request()` to the project's Request while the file uses
--- Symfony's. A mismatch, or a name either side cannot decide (a multi-namespace file), refuses: the veto only ever
--- turns an edge into a refusal, it never picks one.
--- AN INHERITED METHOD IS ADMITTED through the class's SUPERTYPE CHAIN, read by the same rules: `$this->save()` in
--- `class Product extends BaseModel` (`use App\Base\Model as BaseModel`) reaches App\Base\Model::save — each
--- data.extends row's parent, as written, resolved through ITS file's names — and its TRAITS (`use Helps;` in the class
--- body, recorded in the file's names), whose methods are the class's.
local function class_fqcn_of(spec, classnames, file, cls)
    local cn = classnames[file]
    return cn and spec.class_fqcn(cls, { ns = cn.ns, alias = {}, multi = cn.multi }) -- (a DECLARED class: its own ns)
end
local SUPERS = setmetatable({}, { __mode = 'k' }) -- data -> FQCN(lower) -> { parent FQCN(lower) ... }
local function class_supers(data, spec)
    local m = SUPERS[data]
    if m then return m end
    m = {}
    local cns = data.classnames or {}
    for _, e in ipairs(data.extends or {}) do
        local c = e.child and class_fqcn_of(spec, cns, e.file, e.child)
        local p = e.parent and spec.class_fqcn(e.written or e.parent, cns[e.file])
        if c and p then
            local l = m[c:lower()]; if not l then l = {}; m[c:lower()] = l end
            l[#l + 1] = p:lower()
        end
    end
    -- (and each class's TRAITS, recorded with its file's names: a trait's method is the class's)
    for f, cn in pairs(cns) do
        for cls, list in pairs(cn.traits or {}) do
            local c = class_fqcn_of(spec, cns, f, cls)
            for _, tw in ipairs(list) do
                local p = c and spec.class_fqcn(tw, cn)
                if p then
                    local l = m[c:lower()]; if not l then l = {}; m[c:lower()] = l end
                    l[#l + 1] = p:lower()
                end
            end
        end
    end
    SUPERS[data] = m
    return m
end
--- ★ THE CLASS-CHAIN PICK (CART-2069): a class-keyed call the resolver left WITHOUT a target — an exact miss the veto
--- did not pass — is looked up along its class's chain BY FQCN: the class, then its parents, traits and parent
--- interfaces, level by level. A member matches CASE-INSENSITIVELY, as PHP's do (`$this->getStockService()` is
--- BaseService::getStockservice). The nearest level with exactly one match answers; two at that level refuse (nil).
--- It never replaces a resolution: it fills only an empty slot, and inherits the veto's own reading of the chain.
local MEMBERS = setmetatable({}, { __mode = 'k' }) -- data -> FQCN(lower) .. '::' .. member(lower) -> { node ... }
local function class_members(data, spec)
    local m = MEMBERS[data]
    if m then return m end
    m = {}
    local cns = data.classnames or {}
    for _, n in ipairs(data.nodes or {}) do
        local cls, mem = (n.name or ''):match('^([%w_]+)::([%w_]+)$')
        if cls and n.file and cns[n.file] and (n.kind == 'method' or n.kind == 'function') then
            local fq = class_fqcn_of(spec, cns, n.file, cls)
            if fq then
                local k = fq:lower() .. '::' .. mem:lower()
                local l = m[k]; if not l then l = {}; m[k] = l end
                l[#l + 1] = n
            end
        end
    end
    MEMBERS[data] = m
    return m
end
M._NAMEIDX = setmetatable({}, { __mode = 'k' })
M._BASENAMES = setmetatable({}, { __mode = 'k' })
--- does the graph hold a file of this basename (`ImmutableOpenMap.java`)? memo per data
function M._has_basename(data, base)
    if not data then return false end
    local set = M._BASENAMES[data]
    if not set then
        set = {}
        for f in pairs(data.stamps or {}) do local b = f:match('([^/]+)$'); if b then set[b] = true end end
        for _, n in ipairs(data.nodes or {}) do
            if n.kind == 'module' and n.file then local b = n.file:match('([^/]+)$'); if b then set[b] = true end end
        end
        M._BASENAMES[data] = set
    end
    return set[base] == true
end
function M._class_chain_pick(qcls, full, file, data, spec)
    -- (the nested-class pick, CART-1963: the ONE `Inner::m` defined in the outer class's file)
    if qcls and full and spec and spec.nested_file and qcls:find('.', 1, true) then
        local want = spec.nested_file(qcls)
        if not (want and M._has_basename(data, want)) then return nil end
        local idx = data and M._NAMEIDX[data]
        if data and not idx then
            idx = {}
            for _, n in ipairs(data.nodes or {}) do
                if n.name and (n.kind == 'method' or n.kind == 'function') then
                    local l = idx[n.name]; if not l then l = {}; idx[n.name] = l end
                    l[#l + 1] = n
                end
            end
            M._NAMEIDX[data] = idx
        end
        local hit
        for _, n in ipairs((want and idx and idx[full]) or {}) do
            if (n.file or ''):match('([^/]+)$') == want then
                if hit then return nil end
                hit = n
            end
        end
        return hit
    end
    local classnames = data and data.classnames
    if not (qcls and full and spec and spec.class_fqcn and classnames) then return nil end
    local mem = full:match('::([%w_]+)$')
    local fq = mem and spec.class_fqcn(qcls, classnames[file])
    if not fq then return nil end
    local idx, sup = class_members(data, spec), class_supers(data, spec)
    local cur, seen = { fq:lower() }, {}
    for _ = 1, 16 do
        local hits, nxt = {}, {}
        for _, c in ipairs(cur) do
            if not seen[c] then
                seen[c] = true
                for _, n in ipairs(idx[c .. '::' .. mem:lower()] or {}) do hits[#hits + 1] = n end
                for _, p in ipairs(sup[c] or {}) do nxt[#nxt + 1] = p end
            end
        end
        if #hits == 1 then return hits[1] end
        if #hits > 1 then return nil end
        if #nxt == 0 then return nil end
        cur = nxt
    end
    return nil
end
-- ★ A NAMESPACE-QUALIFIED CALL NAMES A FREE FUNCTION OF THAT NAMESPACE (CART-2148). Where the spec says a dotted call is a
-- method call (dot_calls_are_methods: C++), `Math::Rand()` admitted only methods, so the free `Rand` declared in
-- `namespace Math` — its ONE candidate — was refused `blocked`; colobot's 1,005 such sites linked only through the
-- mention walk's bare-name index. A def whose namespace path (spec.def_namespace -> n.nsp, '' at global scope) is the
-- call's qualifier, or ends with it at a `::` boundary (`B::f` inside namespace A, for A::B), is admitted; `::f` names
-- a global f. Nothing else changes: uniqueness, confinement, the language join still decide.
-- (`::f` — an EMPTY qualifier — names a function at global scope and never a method: 7kaa's `return ::seek(file, …)`
-- inside FileInputStream::seek was ambiguous between file_util.cpp's seek and five classes' seek methods. `::A::m` keeps
-- its methods: a class may follow the leading `::`)
function M._union_ids(a, b) -- (two candidate lists, each node once, a's order first)
    local out, seen = {}, {}
    for _, l in ipairs({ a, b }) do
        for _, n in ipairs(l) do if not seen[n.id] then seen[n.id] = true; out[#out + 1] = n end end
    end
    return out
end
function M._global_q(name)
    return type(name) == 'string' and name:match('^::[^:]+$') ~= nil
end
function M._ns_fits(spec, name, n)
    local nsp = n.nsp
    if not (nsp and spec and spec.def_namespace and n.kind ~= 'method' and type(name) == 'string') then return false end
    local q = name:match('^(.*)::[^:]+$')
    if not q then return false end
    if q == '' then return nsp == '' end
    return nsp == q or (#nsp > #q + 2 and nsp:sub(-(#q + 2)) == '::' .. q)
end
-- ★ A CLASS-QUALIFIED CALL NAMES THAT CLASS'S METHOD (CART-2173). spec.dot_calls_are_methods admitted EVERY method
-- of the called name for a `::` call, so `CpuFeatures::IsSupported(1)` — a class that only DECLARES it — resolved to
-- s.cpp's SeekPath::IsSupported, the tree's one defined method of that name. Where the qualifier's last segment is a
-- class whose declaration the tree parsed (a type node), a method must be THAT class's here; a base's is the class-chain
-- pass's answer (resolve_super, prov `super` — through a templated base too since CART-2176). A qualifier the tree does
-- not know as a class (a namespace, an outside or template-parameter type) decides nothing.
M._QCLS = setmetatable({}, { __mode = 'k' }) -- (a field: the chunk is at Lua's 200 locals)
function M._qclass_index(data)
    local nodes = data.nodes or {}
    local ix = M._QCLS[data]
    if ix and ix.nn == #nodes then return ix end
    local function last(s) return ((s:gsub('%b<>', '')):match('([^:]+)$')) end
    local classes = {}
    for _, n in ipairs(nodes) do
        -- (a class whose DECLARATION parsed — a type node — has trustworthy bases: none recorded means none. One known
        -- only by its out-of-line methods (`OrderedHashMap::Allocate` in a .cc, its export-macro head unparsed) has
        -- bases the tree cannot see, so it decides nothing: v8's OrderedHashMap::NumberOfElementsOffset is its base
        -- OrderedHashTable's)
        if n.kind == 'var' and type(n.id) == 'string' and n.id:find('::type:', 1, true) and n.name then
            local c = last(n.name); if c then classes[c] = true end
        end
    end
    ix = { nn = #nodes, classes = classes }
    M._QCLS[data] = ix
    return ix
end
function M._qclass_fits(spec, name, n, ix)
    if not (spec and spec.def_namespace and n.kind == 'method' and type(name) == 'string') then return true end
    -- (only `Q::m` itself: `Vga::active_buf->put_bitmap()` and `NodeProperties::GetType(t).AsWasm` call through a
    -- MEMBER of Q's — the method is the member's class's, not Q's)
    local q, m = name:match('^(.*)::([^:]+)$')
    if not q or q == '' or not m:match('^[%w_~]+$') then return true end
    local Q = (q:gsub('%b<>', '')):match('([^:]+)$')
    if not (Q and ix.classes[Q]) then return true end
    local cq = (n.name or ''):match('^(.*)::[^:]+$')
    local C = cq and (cq:gsub('%b<>', '')):match('([^:]+)$')
    return not C or C == Q
end
function M._class_veto(target, qcls, file, data, spec)
    -- ★ A NESTED CLASS WRITTEN QUALIFIED (java `ImmutableOpenMap.Builder`, CART-1963): the target must live in the
    -- outer class's file — the same-file tier had landed it on the CALLER's own nested Builder
    -- outer class's file — the same-file tier had landed it on the CALLER's own nested Builder. NARROW, measured on
    -- elasticsearch/server: only when the tree HAS a file named for the outer class (`TestClusterNodes.TestClusterNode`
    -- names an outer class that is itself nested, `DocValuesParameter.Values` too) and only against a target in the
    -- caller's OWN file (a target elsewhere may be the inner class's INHERITED method, FieldMapper.Builder ->
    -- Mapper.Builder::leafName)
    if target and qcls and spec and spec.nested_file and qcls:find('.', 1, true) then
        local want = spec.nested_file(qcls)
        local base = (file or ''):match('([^/]+)$')
        if want and M._has_basename(data, want) and target.file == file and base ~= want then
            return tsutil.refusal('blocked', { target })
        end
        return nil
    end
    local classnames = data and data.classnames
    if not (target and qcls and spec and spec.class_fqcn and classnames) then return nil end
    local fq = spec.class_fqcn(qcls, classnames[file])
    local cls = (target.name or ''):match('^([%w_]+)::')
    local tq = cls and class_fqcn_of(spec, classnames, target.file, cls)
    if fq and tq then
        local want, cur, seen = tq:lower(), { fq:lower() }, {}
        local sup = class_supers(data, spec)
        for _ = 1, 16 do -- (a chain deeper than 16, or a cycle, decides nothing more)
            local nxt = {}
            for _, c in ipairs(cur) do
                if c == want then return nil end
                if not seen[c] then seen[c] = true; for _, p in ipairs(sup[c] or {}) do nxt[#nxt + 1] = p end end
            end
            if #nxt == 0 then break end
            cur = nxt
        end
    end
    return tsutil.refusal('blocked', { target })
end
function M._callee_veto(target, cb, cbe, full, file, cfree, cba)
    -- (a name FREE at its site — the scope model found no binder, cfree — never reaches a lexical local OF ITS OWN FILE,
    -- CART-2128. NOT `cb == nil`: a forward declaration's binder is `byname`, cb nil, and `local walk; walk = function`
    -- IS bound. Another file's local is decided below, by the escape rule)
    if target and cfree and not full and target.exported == false and target.file == file and M._free_skips_locals(file) then
        return tsutil.refusal('blocked', { target })
    end
    if target and cb and not full and M._bound_veto(cb, cbe, target, file) then
        return tsutil.refusal('fn-value', { target })
    end
    -- (after the binder's verdict: a bound callee's own refusal is the more specific one)
    -- ★ ANOTHER FILE'S LOCAL IS REACHED THROUGH ITS ESCAPE, NEVER BY ITS NAME (CART-2129, the user's ruling narrowing
    -- CART-0230). A `local function f` that ESCAPES (`M.H = { f = f }`, returned, passed) left its file as a VALUE: code
    -- elsewhere reaches it through the table it went into — `H.f()`, or `local f = H.f; f()` (a same-name field alias,
    -- cba) — and a bare `f()` in another file reads the global f, which the escape never set. Measured before the
    -- ruling: 70 such bare calls on this repository, every one a global read in LuaJIT's bytecode (GGET). Asked only
    -- where the spec asks escapes (tri-state: nil = not asked, CART-0230); a never-escaping local is already confined.
    if target and target.file ~= file and target.exported == false and target.escapes == true
        and (full == nil or full:find('^[%w_]+$')) and not cba then
        return tsutil.refusal('blocked', { target })
    end
    return nil
end
-- (memo per file on M: this chunk is at Lua's 200-local limit)
M._free_skips_memo = {}
function M._free_skips_locals(file)
    if not file then return false end
    local v = M._free_skips_memo[file]
    if v == nil then
        local lang = M.lang_of(file)
        local sp = lang and M.spec[lang]
        v = (sp and sp.free_names_skip_locals) == true
        M._free_skips_memo[file] = v
    end
    return v
end
--- the callback upgrade's veto for a bound argument (above): every target but a same-file def that STARTS inside the
--- binder's declaration — an annotation, a wrapped `KEY =⏎ v -> …` keep the lambda off the declaration's first row
-- (★ a SYNTHETIC def is never what a binder IS: a java record component's binder spans its declaration, and the
-- component's implicit accessor is minted at that very name — so `check(count)` in a method of `record R(int count)` read
-- as passing the accessor R::count, a ref edge to a method no source line names, CART-2071)
function M._bound_veto(bound, bate, t2, file)
    return bound ~= nil and (t2.synth or not (t2.file == file and t2.order >= bound and t2.order <= (bate or bound)))
end -- (atlas.fields asks the SAME accessor as the use edges' flds, CART-1591)

-- The raw-parser rider (fusion Stage C): the extract hot loop parses via
-- a REUSED raw TSParser per language — LanguageTree construction
-- (injection scanning, a per-file object graph) measured ~16% of parse
-- cost, and extraction queries only ever visit the host tree. Containers
-- keep LanguageTree (injections ARE their content); anything raw can't
-- serve falls back to it. Trees are immutable: reusing one parser across
-- files is safe, earlier trees stay valid while referenced.
local RAW_PARSERS = {} -- lang -> TSParser | false (raw unavailable)
local function raw_parse(lang, src)
    local p = RAW_PARSERS[lang]
    if p == nil then
        p = false
        if vim._create_ts_parser then
            local ok, added = pcall(vim.treesitter.language.add, lang)
            if ok and added then
                local okc, np = pcall(vim._create_ts_parser, lang)
                if okc then p = np end
            end
        end
        RAW_PARSERS[lang] = p
    end
    if not p then return nil end
    local ok, tree = pcall(p.parse, p, nil, src)
    if ok then return tree end
    return nil
end

local QUERY_ERRORS = {}
local function parse_query(lang, q)
    if not q then return nil end -- the spec doesn't define this concept
    local ok, query = pcall(vim.treesitter.query.parse, lang, q)
    if not ok then
        -- a broken query must be LOUD: silently emitting nothing for a
        -- whole language looks like an empty project
        local key = lang .. '\31' .. q:sub(1, 40)
        if not QUERY_ERRORS[key] then
            QUERY_ERRORS[key] = true
            vim.notify(('cartograph/treesitter: %s query failed: %s')
                :format(lang, tostring(query):match('[^\n]*')), vim.log.levels.WARN)
        end
        return nil
    end
    return query
end

local DEFAULT_FN_TYPES = { function_definition = true, function_declaration = true }

--- Which node types bound a FUNCTION SCOPE in `lang` — the one answer to
--- "which function encloses this node?", which four modules used to answer
--- from four private tables (CART-0306).
---
--- ★ AN EMPTY DECLARED SET IS A REFUSAL, NOT AN UNSET FIELD. `spec.fn_types = {}`
--- is scheme saying it cannot answer from node types at all (its function node is
--- `list`, the same type as every s-expression). It must stay empty rather than
--- fall through to the two names below, neither of which exists in that grammar —
--- the fallback would answer nil everywhere and read as "this file has no
--- functions". `{}` is truthy in lua so `or` happens to work today; the explicit
--- nil test is here so that stays true if a spec ever declares `false`.
--- @param lang string
--- @return table<string, true>
function M.fn_types(lang)
    local s = M.spec[lang]
    if s and s.fn_types ~= nil then return s.fn_types end
    return DEFAULT_FN_TYPES
end

-- ★★ THE SECOND SET, AND CONFLATING IT WITH THE FIRST IS A SOUNDNESS BUG.
-- "Which function encloses this node?" (fn_types, above) and "where does the flow
-- walk STOP?" are different questions, because a flow stop is only sound at a node
-- type whose interior gets its OWN flow record. Stop at a type the extractor never
-- mints and the rows are not relocated to a better owner — they are DELETED.
-- Absence rendered as silence, this time inside the walk (CART-0308).
--
-- MEASURED, by threading fn_types straight through and reading dfgate: go 30 ->
-- 1772 divergences (`func_literal` is a scope but go's `functions` query captures
-- only function_declaration/method_declaration, so every closure body in the corpus
-- was orphaned), python 3 -> 66 (`lambda`), ruby and rust likewise. Confirmed
-- against the QUERIES, not a sample — a type absent from a 120-file sample may
-- still be minted; a type absent from the query never is.
--
-- LEGACY is the union flow carried before this change. It is kept WHOLE and
-- deliberately: it already stopped at unminted types for cpp/java (`lambda_
-- expression`) and php (`anonymous_function`, `arrow_function`), so that orphaning
-- is PRE-EXISTING and pinned into every dfparity census. Removing those is a real
-- fix and a separate one — folding it in here would double the blast radius and
-- confound the recalibration. This change only stops making it worse.
-- ★ IT IS NO LONGER KEPT WHOLE *UNCONDITIONALLY* (CART-0929). It is still the
-- DEFAULT — nothing shrinks unless a spec asks — but `fn_unminted` can now withdraw
-- from it, because an override the seven names were immune to was not an override.
-- ⚠ AND THE PARAGRAPH ABOVE HAS SINCE EXPIRED, which is recorded rather than
-- rewritten because the deferral was the right call at the time. Every type it names
-- is now DECLARED in its language's `fn_types` (php:274 `anonymous_function` +
-- `arrow_function`, java:539 + cpp:256 `lambda_expression`), so each has a minting
-- owner and the stop is sound. MEASURED by walking parse trees for LEGACY-typed
-- nodes the language does not declare — the population that gets its rows DELETED:
-- grocy/mantisbt php, elasticsearch java, jquery js, cartograph lua, luanti cpp,
-- ripgrep rust, guile scheme — 1794 files, ZERO occurrences. Dropping LEGACY
-- outright is therefore inert today and is CART-0930, still separate, because that
-- is a corpus claim that can rot and this one is a set intersection that cannot.
local LEGACY_FN_STOP = { function_definition = true, function_declaration = true,
    method_declaration = true, anonymous_function = true, arrow_function = true,
    lambda_expression = true, constructor_declaration = true }

--- Where flow's walk stops descending: every LEGACY stop UNION the language's own
--- scope types, MINUS the ones it declares it does not mint (`fn_unminted`).
---
--- ★★★ THE SUBTRACTION IS OUTERMOST, AND THAT IS THE WHOLE POINT (CART-0929).
--- It used to read `LEGACY u (fn_types \ fn_unminted)` — the withdrawal reached only the
--- fn_types arm, so the seven LEGACY names were beyond any language's reach. That is not
--- a partial override, it is an UNREACHABLE one: `ALLOCFN` (expr.lua:526), the other
--- hard-coded stop list, is a PROPER SUBSET of LEGACY, so every type it blocks is a type
--- LEGACY re-added first. No spec could produce the half-application CART-0928 describes
--- no matter what it declared — it took a patched copy of THIS function to expose it. A
--- mechanism whose stated purpose (expr.lua:545) is that du and the IR agree BY
--- CONSTRUCTION cannot have an unreachable override standing in front of it.
--- ⚠ ZERO-DELTA WHEN IT LANDED, AND PROVABLY SO — no corpus needed, the proof is a set
--- intersection. LEGACY n fn_unminted was EMPTY for all five declarers: ruby `lambda`,
--- python `lambda`, rust `closure_expression`, go `func_literal`, js `generator_function`
--- / `generator_function_declaration` / `function_expression` / `method_definition`.
--- js MISSES BY ONE NAME — `arrow_function` is in LEGACY, and js declares it in
--- `fn_types` rather than `fn_unminted`. One spec edit away from live, which is the
--- reason to repair the mechanism before someone needs it rather than after.
---
--- ★ `fn_unminted` MEANS "NOT *ALWAYS* MINTED", and the distinction is not pedantic.
--- A type minted in only SOME syntactic positions is unsound as a stop, because the
--- other positions get no node to receive the rows. js `function_expression` is the
--- case: minted as a declarator/pair value, an argument, or an assignment right —
--- and NOT as an IIFE head, which is the shape jquery and ghost are built out of.
--- Listing it costs the pre-existing over-collection into the enclosing function;
--- omitting it cost 21420 deleted rows on ghost alone. When in doubt, list it: the
--- failure modes are not symmetric.
--- @param lang string
--- @return table<string, true>
function M.flow_stop(lang)
    local s = M.spec[lang]
    local unminted = (s and s.fn_unminted) or {}
    local out = {}
    for t in pairs(LEGACY_FN_STOP) do out[t] = true end
    for t in pairs(M.fn_types(lang)) do out[t] = true end
    -- ★ AFTER BOTH ARMS, NOT INSIDE ONE OF THEM. See the ★★★ note above.
    for t in pairs(unminted) do out[t] = nil end
    return out
end

-- `memo` (optional, PER TREE — node ids alias across trees) caches the
-- answer at every ancestor visited: call sites in the same function stop
-- one level up instead of re-walking to the root each time.
local IF_PATH = {} -- scratch: ids visited this walk (single-threaded)
-- UNCONDITIONAL TOP-LEVEL? a def node is a module-load statement that runs
-- exactly once, in load order, iff its AST ancestry reaches the chunk root
-- without passing through a `block` — every conditional/loop/function body (and
-- a `do…end`) introduces a block, so any of them makes the def guarded/nested,
-- NOT a load-order sibling. Consumed by resolve_reassign (the reassignment-
-- override / value-flow resolver): a slot whose defs are all top-level HAS a
-- last-write winner; a branch-selected def (DebugLib `if nLog then … else …`)
-- does NOT, and must never redirect. Conservative: `do`-blocks read as guarded
-- (sound — we skip a rare unconditional case rather than risk a false winner).
local function toplevel_def(defn)
    local a = defn:parent()
    while a do
        local t = a:type()
        if t == 'block' then return false end
        if t == 'chunk' then return true end
        a = a:parent()
    end
    return false
end

local function in_function(n, spec, memo)
    local types = spec and spec.fn_types or DEFAULT_FN_TYPES
    local p = tsutil.parent(n)
    if not memo then
        while p do
            if types[p:type()] then return p end
            p = tsutil.parent(p)
        end
        return nil
    end
    local np = 0
    while p do
        local id = p:id()
        local hit = memo[id]
        if hit == nil and types[p:type()] then hit = p end
        if hit ~= nil then
            for i = 1, np do memo[IF_PATH[i]] = hit end
            memo[id] = hit
            return hit or nil
        end
        np = np + 1
        IF_PATH[np] = id
        p = tsutil.parent(p)
    end
    for i = 1, np do memo[IF_PATH[i]] = false end
    return nil
end

-- literal data, the lua-ls litdata contract: strings/numbers/booleans,
-- {ref='name'} for identifiers, {expr='...'} frontiers for the rest,
-- nested tables recurse (mixed array+hash stringifies integer keys)
--- a literal WRAPPER the spec declares (`lit_unwrap`, CART-0826): go's `const X = "…"` holds its value in an
--- expression_list, a composite literal's elements in literal_element — the value is the one named child. A list of
--- several values (`a, b = 1, 2`) is no single literal: pair_value picks the element first.
function M._lit_unwrap(n, spec) -- (on M, not a local: the main chunk is at Lua's 200-local limit)
    local uw = spec.lit_unwrap
    while n and uw and uw[n:type()] and n:named_child_count() == 1 do n = n:named_child(0) end
    return n
end
local function litval(n, src, spec, depth)
    n = M._lit_unwrap(n, spec)
    local t = n:type()
    if t == 'string' or t == 'string_literal' or (spec.lit_strings or {})[t] then
        local txt = node_text(n, src)
        if (spec.lit_strings or {})[t] == 'raw' then return (txt:gsub('^`', ''):gsub('`$', '')) end -- (go's `raw`)
        return (txt:gsub('^["\'%[=]+', ''):gsub('["\'%]=]+$', ''))
    end
    if t == 'number' or t == 'number_literal' or t == 'integer' or t == 'float' then
        return tonumber(node_text(n, src)) or node_text(n, src)
    end
    if t == 'true' then return true end
    if t == 'false' then return false end
    if t == 'identifier' or t == 'dot_index_expression' or t == 'field_expression'
        or t == 'attribute' or t == 'dotted_name' then
        return { ref = node_text(n, src) }
    end
    if t == 'function_definition' or t == 'lambda' then return { expr = 'function' } end
    if t == 'function_call' or t == 'call_expression' or t == 'call' then
        return { expr = node_text(n, src):gsub('%s+', ' '):sub(1, NAME_CAP) }
    end
    if (spec.litdata_types or {})[t] and depth < LIT_DEPTH then
        local arr, map, count = {}, {}, 0
        -- (a literal whose elements hang off a FIELD — go's composite_literal keeps them in `body`, CART-0826)
        local bf = (spec.lit_body or {})[t]
        if bf then n = n:field(bf)[1] or n end
        for _, item in inext, n, -1 do
            if item:named() and not tsutil.is_comment(item) then
                count = count + 1
                -- (a TRUNCATED literal is no complete roster: the var says so, dtrunc — dispatchtab reads it open, CART-2339)
                if count > LIT_ITEMS then M._LIT_CUT = true; break end
                local it = item:type()
                if it == 'initializer_pair' then
                    -- C designated initializer: .field = value
                    local des = item:field('designator')
                    local vf = item:field('value')[1]
                    local v = vf and litval(vf, src, spec, depth + 1)
                    local k = des and des[1]
                        and node_text(des[1], src):gsub('^[%.%[]', ''):gsub('%]$', '')
                    if k and v ~= nil then
                        map[k] = v
                    elseif v ~= nil then
                        arr[#arr + 1] = v
                    end
                elseif it == 'array_element_initializer' then
                    -- php: positional children; 2 = key => value, 1 = element
                    local kids = {}
                    for _, c2 in inext, item, -1 do
                        if c2:named() and not tsutil.is_comment(c2) then kids[#kids + 1] = c2 end
                    end
                    local v = kids[#kids] and litval(kids[#kids], src, spec, depth + 1)
                    if #kids >= 2 and v ~= nil then
                        local k = node_text(kids[1], src):gsub('^["\']', ''):gsub('["\']$', '')
                        map[k] = v
                    elseif v ~= nil then
                        arr[#arr + 1] = v
                    end
                elseif it == 'field' or it == 'pair' or (spec.lit_pairs or {})[it] then -- (go's keyed_element: key / value)
                    local kf = item:field('name')[1] or item:field('key')[1]
                    local vf = item:field('value')[1]
                    local v = vf and litval(vf, src, spec, depth + 1)
                    if kf and v ~= nil then
                        local k = node_text(kf, src):gsub('^["\']', ''):gsub('["\']$', '')
                        map[k] = v
                    elseif not kf and v ~= nil then
                        arr[#arr + 1] = v
                    end
                else
                    local v = litval(item, src, spec, depth + 1)
                    arr[#arr + 1] = v ~= nil and v or { expr = '?' }
                end
            end
        end
        local hasA, hasM = #arr > 0, next(map) ~= nil
        if hasA and hasM then
            for i, v in ipairs(arr) do map[tostring(i)] = v end
            return map
        end
        if hasA then return arr end
        return map
    end
    return nil
end
M._litval = litval -- (a post-pass reads a literal the graph did not keep: `M.VERBS = { … }`, dispatchtab, CART-2339)

-- a callable ARGUMENT shape, classified at parse time (they are free
-- here; recovering them later means re-reading source):
--   [obj, 'method'] / array($o, 'm')  -> the string names the method
--   &Class::method (possibly inside a Bind-style wrapper call)
local function callable_arg(a, src)
    local t = a:type()
    if t == 'array_creation_expression' or t == 'array' then
        -- ★ AN ARRAY CALLABLE IS EXACTLY TWO POSITIONAL ELEMENTS, `[$obj_or_class, 'method']` (CART-2281). The first cut
        -- took any array of two or more whose last element was a string, and a KEYED element's first named child is its
        -- KEY — so `['user' => $u, 'mode' => 'x']` read as a callable named `mode`, and greenspun counted every keyed
        -- array argument as a registry's callable. A keyed element (key => value: two named children) or any other
        -- count is no callable.
        local els, keyed = {}, false
        for _, el in inext, a, -1 do
            if el:named() and not tsutil.is_comment(el) then
                -- @langs-ok php `array_element_initializer` — php's array-literal element wrapper
                if el:type() == 'array_element_initializer' then
                    if el:named_child_count() > 1 then keyed = true end
                    el = el:named_child(0) or el
                end
                els[#els + 1] = el
            end
        end
        local last = els[2]
        if not keyed and #els == 2 and last:type():find('string') then
            return node_text(last, src):gsub('^["\']', ''):gsub('["\']$', '')
        end
        return nil
    end
    if t == 'pointer_expression' or t == 'call_expression' then
        local found
        local function hunt(n, depth)
            if found or depth > 4 then return end
            -- @langs-ok cpp `qualified_identifier` / `pointer_expression` — C++ name+deref shapes
            if n:type() == 'qualified_identifier'
                and n:parent() and n:parent():type() == 'pointer_expression' then
                found = node_text(n, src)
                return
            end
            for _, c in inext, n, -1 do
                if c:named() then hunt(c, depth + 1) end
            end
        end
        hunt(a, 0)
        return found
    end
    return nil
end

-- in-function LOCAL binding names (const/let/var, INCLUDING destructuring), for
-- the local-shadow gate: a bare callee bound locally must not name-match a global
-- (the local shadows it — Promise reject/resolve params are handled by fn.params;
-- this covers `const [x, setX] = useState()` hook setters etc. that df does not
-- track for the JS family). Opt-in via spec.local_decls; walks the body but STOPS
-- at nested fns (their bindings are their own scope, not this one's).
local function fn_locals(def, spec, src)
    -- (a language whose binders are not declarations — python's `x = …` / for / with targets — answers through its
    -- own hook: the names its scope model binds, CART-1597)
    if spec.fn_locals then
        local t, out = {}, {}
        spec.fn_locals(def, src, t)
        for nm in pairs(t) do out[#out + 1] = nm end
        table.sort(out)
        return out[1] and out or nil
    end
    if not spec.local_decls then return nil end
    local body = spec.body_field and def:field(spec.body_field)[1]
    local out, seen = {}, {}
    local function add(id)
        local t = node_text(id, src)
        if t ~= '' and not seen[t] then seen[t] = true; out[#out + 1] = t end
    end
    local function binding_ids(n) -- identifier leaves of a binding pattern
        local t = n:type()
        if t == 'identifier' or t == 'shorthand_property_identifier_pattern' then add(n)
        else
            for _, c in inext, n, -1 do
                if c:named() then binding_ids(c) end
            end
        end
    end
    local function walk(n)
        for _, c in inext, n, -1 do
            if c:named() then
                local ct = c:type()
                if spec.fn_types[ct] then -- nested fn: its own scope
                elseif spec.local_decls[ct] then
                    for _, d in inext, c, -1 do
                        -- @langs-ok java/js `variable_declarator` — those grammars wrap a declared name
                        if d:type() == 'variable_declarator' then
                            local nm = d:field('name')[1]
                            if nm then binding_ids(nm) end
                        end
                    end
                else walk(c) end
            end
        end
    end
    if body then walk(body) end
    -- DESTRUCTURED params (`({onFocus}) =>`, `([a,b]) =>`) bind local names too —
    -- and unlike a POSITIONAL identifier param (which may be an AMD `define(…,
    -- function(dep){})` dep whose global name-match is correct), a destructured
    -- param is NEVER an AMD dep → unambiguously local, safe to gate. Positional
    -- identifier params stay in node.params (fn_params, ungated).
    local ps = spec.params_field and def:field(spec.params_field)[1]
    if ps then
        for _, c in inext, ps, -1 do
            local ct = c:type()
            if ct == 'object_pattern' or ct == 'array_pattern' then
                binding_ids(c)
            elseif ct == 'required_parameter' or ct == 'optional_parameter' then
                for _, pc in inext, c, -1 do -- TS wraps the pattern
                    local pt = pc:type()
                    if pt == 'object_pattern' or pt == 'array_pattern' then binding_ids(pc) end
                end
            end
        end
    end
    return #out > 0 and out or nil
end

-- @langs-ok c / cpp declarators that wrap a parameter's identifier (fn_params, CART-2118)
M._PARAM_WRAP = { pointer_declarator = true, reference_declarator = true, array_declarator = true }
local function fn_params(def, spec, src, method)
    -- ★ `params_of` IS THE POSITIONAL TWIN OF `params_field`, and this reader did not consult
    -- it while flow's `param_names` did (CART-0438). A hook honoured by ONE of its two
    -- readers is worse than no hook: odin's flow got its parameters and its NODES did not,
    -- and nothing said so.
    local ps = (spec.params_field and def:field(spec.params_field)[1])
        or (spec.params_of and spec.params_of(def))
    local out = method and { 'self' } or {}
    -- ★ THE DECLARED TYPES, aligned with `out` (CART-0696): spec.decl_type reads each binder's written type; '' = none
    -- written. The SECOND value — nil unless the spec declares the slot and one parameter is typed
    local pt, typed = spec.decl_type and {} or nil, false
    local function typeof(idn)
        if not pt then return end
        local ty = spec.decl_type(idn, src)
        pt[#out] = ty or ''
        if ty then typed = true end
    end
    if ps then
        for _, c in inext, ps, -1 do
            -- @langs-ok the per-language PARAM-NAME chain: each arm names the grammar it serves (`variable` scheme, `variable_name` php, `pointer_declarator` c/cpp) and the arms together cover the roster
            if c:type() == 'identifier' or c:type() == 'variable' then
                out[#out + 1] = node_text(c, src); typeof(c)
            -- @langs-ok same param-name chain (php/bash $var)
            elseif c:type() == 'variable_name' then -- php $param
                out[#out + 1] = node_text(c, src):gsub('^%$', '')
            elseif c:named() then -- c parameter_declaration / defaulted params
                for _, id in inext, c, -1 do
                    -- @langs-ok same param-name chain
                    if id:type() == 'identifier' then
                        out[#out + 1] = node_text(id, src); typeof(id)
                        break
                    end
                    -- @langs-ok same param-name chain (php $param)
                    if id:type() == 'variable_name' then
                        out[#out + 1] = node_text(id, src):gsub('^%$', '')
                        break
                    end
                    -- @langs-ok same param-name chain (c/cpp pointer declarator)
                    -- ★ A WRAPPING DECLARATOR names its identifier inside: `Foo *p`, `Foo **pp`, `const Foo &r`, `Foo &&rv`,
                    -- `int a[]` (CART-2118 — a reference, a double pointer and an array were never params: 1,506 reference
                    -- parameters on luanti alone). A function pointer (`int (*cb)(int)`) stays out, as before
                    -- @langs-ok same param-name chain (c/cpp pointer / reference / array declarator inner name)
                    local WRAP = M._PARAM_WRAP
                    if WRAP[id:type()] then
                        local inner = id
                        -- @langs-ok same param-name chain (c/cpp declarators unwrap to the identifier)
                        while inner and (WRAP[inner:type()] or inner:type() == 'parenthesized_declarator') do
                            inner = inner:field('declarator')[1] or inner:named_child(0)
                        end
                        -- @langs-ok same param-name chain (c/cpp pointer declarator inner name)
                        if inner and inner:type() == 'identifier' then
                            out[#out + 1] = node_text(inner, src); typeof(inner)
                        end
                        break
                    end
                end
            end
        end
    end
    if pt and typed then
        for i = 1, #out do if pt[i] == nil then pt[i] = '' end end
    else
        pt = nil
    end
    if #out == 0 then return nil end
    return out, pt
end

-- ── extraction ───────────────────────────────────────────────────────────────

-- ★★ WHAT `.h` MEANS IS A PROPERTY OF THE TREE, NOT OF THE EXTENSION (CART-0410).
-- spec/c.lua claims `.h` and spec/cpp.lua claims only .hpp/.hh/.hxx — so every C++
-- project that names its headers `.h`, which is most of them, had every header parsed
-- with the C grammar. `class Foo { … }` is not a syntax error in C: `class Foo` reads
-- as type + declarator and the body reads as its compound_statement, so THE WHOLE
-- CLASS BECOMES ONE function_definition and every method prototype inside it resolves
-- to that one node, inheriting the class's field list as its own statement rows.
-- MEASURED on 7kaa: ~3700 fabricated `function` nodes across 189 headers, and the
-- expression census counted one class's rows 25.8 times over.
--
-- ★ AND UNCONDITIONAL `.h → cpp` IS A NO-GO, MEASURED, NOT ASSUMED. Def nodes in `.h`
-- files, same corpus, two processes:
--     openfirmware (pure C)  2196 → 2050   (-232 real decls, +86 mostly garbage)
--     gforth       (pure C)  6189 → 6157
--     7kaa         (C++)     5634 → 2514   (the fabrication leaving)
-- The C++ grammar loses real declarations on real C headers — a run of file-scope
-- `int curcol;` swallowed after one construct puts the parser in an error state.
--
-- So the rule is REPO SHAPE: a tree containing any C++ source names its headers C++,
-- and a pure-C tree pays nothing because it never triggers. Decided ONCE from the full
-- file list, which is also why it is not derived per-file or per-shard — a shard
-- holding only `include/` sees no `.cpp` and would answer C for a C++ repo.
local CXX_SRC = { cpp = true, cc = true, cxx = true, hpp = true, hh = true, hxx = true }
local H_LANG = 'c' -- until a tree says otherwise; `.h` stays in c.exts as the default

-- the two by-EXTENSION memos, declared here because set_h_lang below must clear them
-- (their own commentary lives at their original definition sites further down)
-- ★★ THE ANON FN'S NODE ID, BY (FILE, POSITION) — CART-0813. The argument
-- classifier marks an inline closure `k = 'func'` and had nothing to put in `to`,
-- so the node minted for it was unreachable from the call carrying it:
-- `find_handler`'s `a.k == 'func' and a.to` branch could never fire and a
-- registration had no handler to point at.
-- ⚠ MODULE-LEVEL AND KEYED BY FILE, not a closure local, because the functions
-- pass and the calls pass are DIFFERENT FUNCTIONS (`extract_calls`) — a per-file
-- upvalue is simply not in scope there. Keyed by file so two files' identical
-- positions cannot collide.
-- ★ RESET PER FILE (CART-1067). It was "never cleared: a worker is a process", but
-- extraction also runs IN the long-lived process — the editor session, the MCP
-- server, every on-demand re-extract — and there it kept every callback position
-- of every extraction for the life of the process (found by retained.lua; wow: 2753
-- entries, 2.9 MB of heap per extraction). A file's defs pass and calls pass run
-- back to back inside the per-file loop, and on-demand materialization re-extracts
-- a file with BOTH passes, so an entry is dead once its file is done: the loop
-- starts each file with an empty table.
local ANON_AT = {}
--- how many callback positions ANON_AT holds right now (tests and measurements, CART-1067)
function M._anon_at_count() local n = 0; for _ in pairs(ANON_AT) do n = n + 1 end; return n end
local EXT_ELANG = {} -- ext -> { lang|false, spec|false }
-- file -> { lang|false, spec|false }: elang_for's answer PER FILE (CART-1056). The resolver asks it once per
-- (pending call x same-name candidate) pair, and on hive's standalone-metastore that pattern match on the path was
-- 32% of every sample. A file's answer is PURE within one extraction (`.h` is decided once per tree; the disclaim
-- depends only on the full name), so it is computed once. Reset by set_h_lang, which runs once at the start of
-- every extraction: it holds at most one tree's files (retained.lua's rule, applied to itself).
local FILE_ELANG = {}
local EXT_PLANG = {} -- ext -> lang|false

--- The language `.h` means for a tree, from its FULL file list. Pure — the caller
--- decides when to ask, so a worker can be handed the parent's answer instead.
function M.h_lang_for(files)
    for _, f in ipairs(files or {}) do
        local e = f:match('%.([%w]+)$')
        if e and CXX_SRC[e:lower()] then return 'cpp' end
    end
    return 'c'
end

--- Adopt a tree's answer. ★ THIS IS THE ONE THING THAT MAKES THE BY-EXTENSION MEMOS
--- STALE, so it is the one thing that clears them — see the note above EXT_ELANG.
-- ★ It also RESETS the per-file memo on EVERY call, change or not: set_h_lang is called exactly once per extraction,
-- at its start, which makes it the per-extraction reset (CART-1056). It is done HERE and not in M.extract because
-- M.extract sits at LuaJIT's 60-upvalue limit: one more local referenced there fails the module load.
function M.set_h_lang(v)
    v = (v == 'cpp') and 'cpp' or 'c'
    FILE_ELANG = {}
    if v ~= H_LANG then
        H_LANG = v
        EXT_ELANG['h'], EXT_PLANG['h'] = nil, nil
    end
    return H_LANG
end

function M.h_lang() return H_LANG end

-- ★ THE LUA DIALECT (lua/cartograph/luadialect.lua): tree-sitter-lua reads `global` as Lua 5.5's keyword, which
-- deletes every read of Factorio 1.x's `global` table. A pre-5.5 root is parsed from a VIEW with each whole word
-- `global` spelled `_lobal` (same length, an identifier to the grammar); node text is always read from the original
-- bytes, so the name is still `global`. Like h_lang this is a per-TREE decision: the parent resolves it (.luarc.json,
-- .luacheckrc, profile, else the pre-5.5 default), threads it to workers, records it on the graph, and store.ingest
-- re-adopts it for later re-parses. On M because M.extract is at LuaJIT's upvalue limit.
function M.lua_dialect_for(root, opts)
    local ld = require('cartograph.luadialect')
    local d = opts and opts.lua_dialect
    local v, src
    if type(d) == 'table' then v, src = d.version, d.source else v, src = ld.resolve(root, opts and opts.profile) end
    ld.set(v)
    return { version = v, source = src }
end
function M.parse_view(lang, src)
    -- lua's dialect view, scheme's `@` mask, cpp's misread `= default` (lua/cartograph/parseview.lua); identity elsewhere
    return require('cartograph.parseview').view(src, lang)
end

-- ★★ THE SOURCE AN ANALYSIS PARSE SHOULD SEE: REPAIRED THE WAY EXTRACTION REPAIRED IT (CART-0441). Extraction runs the
-- effective spec's `src_repair` (the base spec composed over the active PACKS, CART-2227) to a fixpoint before it
-- builds a single node; every other parse seam read the RAW bytes. Measured on guile/libguile, packs {guile} (CART-0441,
-- 2026-12-02): 1,209 of 2,892 untorn C functions had NO function_definition at their row in a raw re-parse, 0 through
-- this helper — the graph and the analyses looked at two different trees. Every repair is LENGTH-PRESERVING, so offsets, lines and columns agree; only
-- the tree's shape differs. Write paths never take this: an edit applies to the user's bytes.
-- `packs`: the pack names the graph was extracted with (`store.data.packs`), nil for none. Memoized per (lang, packs,
-- source) — a seam asks once per function, and a repair is several parses.
-- Returns (text, parser): the parser is the one the fixpoint already built for `parse_view(text)` — handed back so a
-- seam does not parse the same bytes twice — and nil on a memo hit, a non-converging repair, or no repair at all.
-- (its memo rides on M: this chunk is at Lua's 200-local limit)
M._repaired = { memo = {}, n = 0, eff = {} }
--- The spec extraction ran `lang` with: the base composed over `packs` (nil when `lang` has none), and its memo key.
function M.effective_spec(lang, packs)
    local R = M._repaired
    local base = lang and M.spec[lang]
    if not base then return nil end
    local key = lang .. '\0' .. table.concat(packs or {}, ',')
    local eff = R.eff[key]
    if eff == nil then
        eff = base
        if packs and #packs > 0 then
            local plist = {}
            for _, pn in ipairs(packs) do if M.packs[pn] then plist[#plist + 1] = M.packs[pn] end end
            if #plist > 0 then eff = M.compose_spec(lang, base, plist) end
        end
        R.eff[key] = eff
    end
    return eff, key
end
function M.repaired_source(src, lang, packs)
    local R = M._repaired
    local eff, key = M.effective_spec(lang, packs)
    if not (eff and eff.src_repair and type(src) == 'string') then return src end
    local m = R.memo[key]
    if m and m[src] then return m[src] end
    local cur, last = src, nil
    for _ = 1, 4 do -- (extraction's bound: a repair that does not converge must not spin)
        local ok, p = pcall(vim.treesitter.get_string_parser, M.parse_view(lang, cur), lang)
        local t = ok and p and p:parse()[1]
        if not t then break end
        local fixed = eff.src_repair(t:root(), cur)
        if not fixed then last = p; break end
        cur = fixed
    end
    if R.n > 256 then R.memo, R.n = {}, 0 end
    R.memo[key] = R.memo[key] or {}
    R.memo[key][src] = cur
    R.n = R.n + 1
    return cur, last
end
--- The parser an ANALYSIS reads `src` with: extraction's view of extraction's repaired bytes (above). Returns
--- (parser, text) or nil when the grammar is missing. Node offsets are the caller's own `src`'s (every repair and every
--- view is length-preserving), so text keeps coming from `src` — the user's bytes, not the blanked ones.
function M.repaired_parser(src, lang, packs)
    local text, p = M.repaired_source(src, lang, packs)
    if not p then
        local ok
        ok, p = pcall(vim.treesitter.get_string_parser, M.parse_view(lang, text), lang)
        if not ok then return nil end
    end
    return p, text
end

-- ★★ THE QUESTION SPLITS IN TWO, AND CONFLATING THEM WAS A BUG (CART-0412).
-- "which spec claims this EXTENSION" depends on nothing but the extension and is
-- worth caching. "does this spec DISCLAIM this particular FILE" depends on the whole
-- filename and must be asked every time. They used to be one function behind one
-- by-extension memo, which meant the first `.php` file resolved decided for every
-- `.blade.php` after it AND VICE VERSA — restoring CART-0347's fabrication in one
-- direction, blanking every real php file in the other, picked by walk order.
--
-- ★ THE RULE THIS ENCODES: a cache key must be as fine as the answer. Staleness was
-- never the risk here — the registry really is static — and the old comment argued
-- exactly that, about the wrong thing.
local EXT_BASE = {} -- ext -> { lang|false, spec|false, disclaim|false }
local function base_for(ext)
    local hit = EXT_BASE[ext]
    if hit then return hit[1] or nil, hit[2] or nil, hit[3] or nil end
    local lang, spec
    for l, s in pairs(M.spec) do
        for _, e in ipairs(s.exts) do
            if e == ext then lang, spec = l, s; break end
        end
        if lang then break end
    end
    EXT_BASE[ext] = { lang or false, spec or false,
        (spec and spec.ext_disclaim) or false }
    return lang, spec, spec and spec.ext_disclaim or nil
end

--- ★ A SPEC MAY DISCLAIM A COMPOUND SUFFIX THAT REUSES ITS EXTENSION (CART-0347).
--- `x.blade.php` ends in `.php`, so the registry claimed 96 Laravel templates per
--- grocy — and the php grammar does NOT error on them: a blade file has no `<?php`
--- tag, so the whole thing parses as inline text, `has_error=false`, one named child.
--- Valid php, semantically empty. What came out was 192 FABRICATED NODES (a module +
--- a region per file) named after template directives — `region
--- @extends('layout.default')` — and ZERO of the 1608 calls those templates contain.
--- Refusing the file is the honest answer: we do not have a blade grammar, and parsing
--- a template as its host language invents structure rather than finding it.
--- PER FILE, NEVER MEMOIZED BY EXTENSION — that is the whole of CART-0412.
local function disclaims(file, discl)
    for _, d in ipairs(discl or {}) do
        if file:sub(-#d - 1) == '.' .. d then return true end
    end
    return false
end

local function lang_for(file)
    local ext = file:match('%.([%w]+)$')
    if not ext then return nil end
    -- the repo-shape override, ahead of the registry scan (see above). No spec
    -- disclaims `.h`, so nothing is skipped by taking this early exit.
    if ext == 'h' then return H_LANG, M.spec[H_LANG] end
    local lang, spec, discl = base_for(ext)
    if not lang or disclaims(file, discl) then return nil end
    return lang, spec
end

-- container files: one FILE, several language regions (vue/svelte SFCs).
-- The container grammar's injection queries yield host-language trees at
-- ABSOLUTE positions, so extraction runs the host spec over each region
-- with no offset arithmetic anywhere.
local CONTAINERS = { vue = 'vue', svelte = 'svelte' }

local function container_for(file)
    local ext = file:match('%.([%w]+)$')
    return ext and CONTAINERS[ext] or nil
end

-- effective language: what governs a file's RESOLUTION semantics (the
-- never-cross-languages gate, stdlib vocabulary, scope hook). Containers
-- resolve as their host; typescript IS the javascript spec under another
-- parser — so js/ts/vue/svelte collapse to ONE family, the way TS
-- legally imports JS (allowJs) and SFC scripts import both.
-- memoized by EXTENSION: elang_for runs once per call site during
-- resolution (87k on server), and lang_for underneath is a spec-registry
-- scan.
--
-- ★ THE OLD CLAIM HERE — "the registry is static, so the memo cannot go stale" — was
-- true about the REGISTRY and is the wrong question. What matters is whether the KEY
-- is as fine as the ANSWER, and twice it has not been:
--   · `.h` depends on the TREE, not the extension (CART-0410). `set_h_lang` is the
--     single writer and clears this memo and EXT_PLANG when the answer changes.
--   · `ext_disclaim` depends on the FULL FILENAME — `x.php` and `v.blade.php` share
--     the key `php` and must NOT share the answer (CART-0412). So what is cached is
--     the by-extension half only, WITH the disclaim list; the per-file test runs on
--     every call, hit or miss. Cheap: a handful of suffix compares against a list
--     that is empty for every language but php.
-- (declared above, next to set_h_lang, so the writer can reach it)
local elang_uncached
local function elang_for(file)
    local fh = FILE_ELANG[file]
    if fh then return fh[1] or nil, fh[2] or nil end
    local lang, spec = elang_uncached(file)
    FILE_ELANG[file] = { lang or false, spec or false }
    return lang, spec
end
--- a file's RESOLUTION language — typescript / tsx folded into javascript, a `.h` as the tree decided, a disclaimed
--- template none. ★ EXPORTED SO NO SECOND COPY GROWS (CART-0818): it was local, so portability answered "is this file
--- the profile's language?" from the EXTRACTION registry, where `.ts` is `typescript`, and dropped every TypeScript
--- file from a javascript profile's stage partition (ghost: 73 `.test.ts` entry files invisible).
function M.elang_for(file) return (elang_for(file)) end
-- ★ THE NAME JOIN, PARTITIONED BY LANGUAGE (profile of resolve_setup on hive's metastore, CART-1056). `admits` rejects
-- a candidate from another language unconditionally, so filtering the list first is the same answer, but it was paid
-- per call and per candidate: a thrift C++ `read` walked ~5,750 `read` defs, most of them Java and PHP, to keep its
-- own language's. 67k calls made 53M candidate visits, 49.7M of them from C++ and PHP. The filtered list is cached
-- per list and rebuilt when the list grows. It is keyed by linkage FAMILY (below), and the only language that moves
-- at runtime is a `.h` file's (set_h_lang), which stays inside the C family either way, so the language memo is not
-- part of the key. Order is preserved, so the fit set, and every refusal built from it, is what admits alone would
-- give. Exposed on M because M.extract is at LuaJIT's upvalue limit.
-- ★ C AND C++ ARE ONE LINKAGE FAMILY (CART-1079). A name never crosses languages in the join, and c/cpp were two
-- languages, so a `.cpp` call through an `extern "C"` header into a `.c` definition was REFUSED `blocked` (probed), in
-- every tree mixing the two: 11 checkouts with >=20 files of each (llvm 11.6k .c / 32.8k C++, chromium, wine, zig,
-- scip, hadoop, luanti...). The bridge is exactly what C linkage can carry: a FREE function (no method, no `::`
-- scope) reached by a BARE call. A C++ method or a namespaced function is not callable from C, and a qualified C++
-- call does not name a C function. The candidate list is filtered by FAMILY; join_lang_ok decides per candidate.
-- Direction matters. A `.c` definition has C linkage, so a C++ call may reach it. A C++ definition is callable from C
-- only with C linkage: the name must be declared inside `extern "C"` somewhere (the definition, or a prototype in a
-- header), which is CLINK, rebuilt from the nodes by each resolver driver (M._set_clink). A NAMESPACED C++ function
-- has an unqualified node name, so without that evidence `ns::f` would read as a free `f` (the fixture caught it).
-- A header's own definitions (static inline) are shared by both languages whatever set_h_lang guessed.
local JOIN_FAMILY = { c = 'c-family', cpp = 'c-family' }
local function join_key(l) return (l and JOIN_FAMILY[l]) or l or false end
local CLINK = {}
-- ★ UNIQUE BY ELIMINATION IS NOT UNIQUE WHEN THE REAL DEFINITION IS TORN (CART-1081/1084). Confinement removes the
-- file-local copies of a name (d8.cc's own `#define CHECK`), and when what is left is ONE candidate the join resolves to
-- it. But a torn definition is never indexed: v8's base/logging.h::CHECK is torn (58.5% of v8's functions are), so the
-- survivor was bigint-inl.h's private CHECK and 2,866 calls resolved to it; scip's def.h::SCIP_CALL likewise left a TEST
-- header's copy answering 43k calls. So: when confinement is what made the fit unique, a torn definition of the same
-- name in another file is a candidate we can see and cannot index, and the call is refused with both named. Resolution
-- that did not depend on confinement is untouched; the general rule (a torn twin always blocks) is CART-1084's.
local C_TORN = {}
function M._torn_twins(name, fit)
    if not (fit and JOIN_FAMILY[elang_for(fit.file) or '']) then return nil end
    local tl = name:match('([%w_]+)$')
    local out
    for _, n in ipairs((tl and C_TORN[tl]) or {}) do
        if n.file ~= fit.file then out = out or {}; out[#out + 1] = n end
    end
    return out
end
function M._set_clink(nodes, edges)
    CLINK = {}
    C_TORN = {}
    for _, n in ipairs(nodes or {}) do
        if n.clink then CLINK[n.name] = true end
        if n.torn and (n.kind == 'function' or n.kind == 'method') and not n.decl and JOIN_FAMILY[elang_for(n.file) or ''] then
            local tl = n.name:match('([%w_]+)$')
            if tl then local l = C_TORN[tl]; if not l then l = {}; C_TORN[tl] = l end; l[#l + 1] = n end
        end
    end
    C_INCLUDED = {}
    for _, e in ipairs(edges or {}) do
        if e.kind == 'import' and type(e.to) == 'string' then C_INCLUDED[e.to] = true end
    end
end
function M._join_lang_ok(n, clang, dotted)
    local nl = elang_for(n.file)
    if nl == clang then return true end
    if dotted or not (nl and clang) or JOIN_FAMILY[nl] == nil or JOIN_FAMILY[nl] ~= JOIN_FAMILY[clang] then return false end
    if n.kind ~= 'function' or n.name:find('::', 1, true) or n.name:find('.', 1, true) then return false end
    if n.file:match('%.h$') or nl == 'c' then return true end
    return CLINK[n.name] == true
end
local LANG_LISTS = setmetatable({}, { __mode = 'k' })
-- does `list` hold a definition joinable from language `clang`? (the unique-owner rung's "the project never names it":
-- a JS re-implementation of `named_child` is no Lua name, CART-1568)
function M._lang_any(list, clang) return list ~= nil and #M._lang_list(list, clang) > 0 end
--- the TAIL join's candidate list for last segment `tl`: the tail list (qualified defs, `T.f`) answers first, else the
--- exact list (bare defs). A tail list holding NO definition of the caller's language is none: it used to shadow the exact
--- list, and the language filter then emptied it — one python `Stream.login` turned every JS `x.user.login(…)` (whose
--- def is the bare `login` of an object literal) into external:no-def, CART-2310
function M._tail_list(tail, exact, tl, clang)
    if not tl then return nil end
    local t = tail[tl]
    if t and M._lang_any(t, clang) then return t end
    return exact[tl] or t
end
--- do two files share a linkage FAMILY (the partition _lang_list keys on)? — a name never joins across it (CART-1604)
function M._same_family(fa, fb) return join_key(elang_for(fa)) == join_key(elang_for(fb)) end
function M._lang_list(list, clang)
    local e = LANG_LISTS[list]
    if not e or e.n ~= #list then
        e = { n = #list, by = {} }
        LANG_LISTS[list] = e
    end
    local key = join_key(clang)
    local out = e.by[key]
    if not out then
        out = {}
        for _, n in ipairs(list) do
            if join_key(elang_for(n.file)) == key then out[#out + 1] = n end
        end
        e.by[key] = out
    end
    return out
end
function elang_uncached(file)
    local ext = file:match('%.([%w]+)$') or ''
    local hit = EXT_ELANG[ext]
    if hit then
        if disclaims(file, hit[3] or nil) then return nil end
        return hit[1] or nil, hit[2] or nil
    end
    local lang, spec, discl
    if CONTAINERS[ext] then
        lang, spec = 'javascript', M.spec.javascript
    elseif ext == 'h' then
        lang, spec = H_LANG, M.spec[H_LANG]
    else
        -- base_for, NOT lang_for: the memo must hold the UNDISCLAIMED answer, or the
        -- first `.blade.php` seen would cache `nil` for every `.php` behind it —
        -- which is the bug this structure exists to make unrepresentable.
        lang, spec, discl = base_for(ext)
        -- typescript AND tsx fold to the javascript RESOLUTION family + spec (one
        -- language across .js/.jsx/.ts/.tsx); the real PARSER differs per file
        -- (parse_lang_for keeps typescript/tsx). .jsx is already 'javascript'.
        if lang == 'typescript' or lang == 'tsx' then
            lang, spec = 'javascript', M.spec.javascript
        end
    end
    EXT_ELANG[ext] = { lang or false, spec or false, discl or false }
    if disclaims(file, discl) then return nil end
    return lang, spec
end

-- the GRAMMAR to parse a file with. elang_for collapses typescript→javascript
-- for the resolution FAMILY + spec (so .ts and .js resolve as ONE language —
-- the way TS legally imports JS under allowJs, and the never-cross gate must
-- treat a .ts↔.js edge as same-family). The PARSER must NOT collapse: TS
-- syntax (annotations, interfaces, generics) ERRORS OUT under the JS grammar,
-- blanking every on-demand re-parse lens (forms/detail/lens flow). So the
-- resolution lang is javascript but the parse grammar stays typescript — the
-- "TS is the JS spec under another PARSER" the elang_for comment describes.
-- Extraction (lang_for, not elang_for) already parses .ts under typescript;
-- this is the analysis-side counterpart. Containers keep elang_for's host
-- grammar (their region trees are JS). Memoized by extension like elang_for —
-- EXT_PLANG is declared next to set_h_lang, which is its invalidator.
-- Same two-halves structure as elang_for (CART-0412): the memo holds the
-- UNDISCLAIMED by-extension answer plus the disclaim list; the per-file suffix test
-- runs on every call. A blade template must refuse here too — this is the entry point
-- every on-demand RE-PARSE uses (lens, forms, optimize, expr), which is precisely
-- where the loss direction of that bug was live.
local function parse_lang_for(file)
    local ext = file:match('%.([%w]+)$') or ''
    local hit = EXT_PLANG[ext]
    if hit then
        if disclaims(file, hit[2] or nil) then return nil end
        return hit[1] or nil
    end
    local plang, discl
    if CONTAINERS[ext] then
        plang = 'javascript'
    elseif ext == 'h' then
        plang = H_LANG
    else
        -- base_for, not lang_for: cache the undisclaimed answer (see elang_for)
        local _
        plang, _, discl = base_for(ext) -- the REAL registered grammar (typescript for .ts)
    end
    EXT_PLANG[ext] = { plang or false, discl or false }
    if disclaims(file, discl) then return nil end
    return plang
end

-- Transitive superclass resolution. `parent::m()` where the DIRECT parent
-- only INHERITS m (no exact `Parent::m` def) tail-refuses across every
-- class's m; walk the `extends` chain (data.extends: bare child->parent
-- names) to the nearest ancestor that actually DEFINES m. Sound for single
-- inheritance (php/java): if nothing between the two overrides m, the
-- inherited m IS that ancestor's. Runs as an enrichment over the fully
-- built graph, not the hot resolve loop, and is BOUNDED by a step limit +
-- cycle guard so a deep or malformed hierarchy can never walk away.
local SUPER_STEP_LIMIT = 32
--- the ROUND limit of the two interface fixpoints (service markers, impls pushed up the extends DAG) — a different
--- quantity from SUPER_STEP_LIMIT's chain depth, which they had borrowed (CART-0748); exhaustion is recorded, not hidden
M.FIXPOINT_ROUNDS = 32
--- ★ A SUPERTYPE FROM OUTSIDE THE TREE (CART-2079): a row whose head was IMPORTED (`imp`, the single-type import the
--- spec read) and whose import binds into no file of the tree is a library type — log4j's AbstractStringLayout.Builder,
--- xcontent's ParseField.CommonFields — however many project classes share its simple name. Marked `ext` here, where
--- the import edges exist, and skipped by every supertype reader (simple-name and file-keyed alike: the file-keyed
--- fallback to the same package would land on a homonym). Recomputed on every extract / relink
function M._mark_ext_supers(data, edges)
    local bind_of
    local function mark(rows, pname)
        for _, e in ipairs(rows or {}) do
            if e.imp then
                bind_of = bind_of or M._binding_index(edges or data.edges or {})
                local head = (e.written and e.written:match('^([%w_$]+)%.')) or e[pname]
                local b = bind_of[e.file] and bind_of[e.file][head]
                e.ext = (not b) or nil
            end
        end
    end
    mark(data.extends, 'parent')
    mark(data.implements, 'iface')
end

local function build_super(extends)
    local super = {}
    for _, e in ipairs(extends or {}) do
        -- (a same-named nested parent, `Builder extends FieldMapper.Builder`, is no simple-name edge: CART-2080; a library
        -- supertype is none either, CART-2079)
        if e.child == e.parent or e.ext then goto next_row end
        local prev = super[e.child]
        if prev == nil then super[e.child] = e.parent
        elseif prev ~= e.parent then super[e.child] = false end -- name collision
        ::next_row::
    end
    return super
end

-- member in class C: own defs (`:` then `.`), else walk the extends `super`
-- chain; unique fit or nil. Shared by resolve_self (self:m) and
-- resolve_local_ctor (obj:m) — the receiver-typing chain resolver.
--- `file` + `scope_of` are OPTIONAL and additive: omit them and this behaves exactly as it
--- always did (any corpus-wide duplicate = give up). Pass them and a duplicate falls back
--- to the SCOPE LADDER the main resolver already walks — same file, then same scope.
---
--- WHY (CART-0241, measured on wow): a corpus of addons VENDORS its libraries, so
--- `AceConfigDialog:GetStatusTable` exists 24 times, once per addon. `dup` then refused all
--- 24 when the answer is obviously the copy in the calling file. 298 `self:m()` calls were
--- unresolved for exactly that reason — 184 whose enclosing method has no call site at all
--- (so the lexical V3 stage below was eligible and only its LOOKUP missed) and 114 where
--- call-site typing had already determined the class and stage (2) then found nothing.
--- The other 83 stay unresolved BY DESIGN: their enclosing method is demonstrably called on
--- a different receiver, which is evidence that self is NOT the owner.
local function chain_lookup(super, exact, C, member, clang, file, scope_of)
    local seen, cur = {}, C
    for _ = 1, SUPER_STEP_LIMIT do
        for _, sep in ipairs({ ':', '.' }) do
            local fit, dup
            local same, sscope, nsame, nscope = nil, nil, 0, 0
            local sc = file and scope_of and scope_of(file)
            for _, nd in ipairs(exact[cur .. sep .. member] or {}) do
                if elang_for(nd.file) == clang then
                    if fit and fit.id ~= nd.id then dup = true else fit = nd end
                    if file and nd.file == file then nsame = nsame + 1; same = nd end
                    if sc ~= nil and scope_of(nd.file) == sc then
                        nscope = nscope + 1; sscope = nd
                    end
                end
            end
            if dup then
                if nsame == 1 then return same end
                if nscope == 1 then return sscope end
                return nil
            end
            if fit then return fit end
        end
        local par = super[cur]
        if not par or seen[par] then break end
        seen[par] = true; cur = par
    end
    return nil
end

-- parent_fn[id] = innermost ENCLOSING fn node — precomputed ONCE (stack over
-- range-sorted fns, O(n log n)) so an enclosing-chain walk is a parent-link chase
-- (O(nesting depth)), NOT an O(fns-in-file) scan per call (quadratic on minified
-- JS). Shared by the B3 this-typing arrow-walk, the local-shadow gate, and
-- resolve_local_callable. range is a TABLE at extract but a PACKED NUMBER after
-- store.ingest (relink path) — read via atr, which handles both.
local function build_parent_fn(node_index)
    local parent_fn, byfile = {}, {}
    for _, node in pairs(node_index) do
        if (node.kind == 'function' or node.kind == 'method')
            and node.file and node.range then
            local l = byfile[node.file]; if not l then l = {}; byfile[node.file] = l end
            l[#l + 1] = node
        end
    end
    for _, fns in pairs(byfile) do
        -- STRICT weak ordering (a<b and b<a must never both hold, else table.sort
        -- garbles the array → inverted parents): asc start, OUTER (later end)
        -- first, id as a stable tiebreak.
        table.sort(fns, function (a, b)
            local asl, bsl = atr.sl(a.range), atr.sl(b.range)
            if asl ~= bsl then return asl < bsl end
            local asc, bsc = atr.sc(a.range), atr.sc(b.range)
            if asc ~= bsc then return asc < bsc end
            local ael, bel = atr.el(a.range), atr.el(b.range)
            if ael ~= bel then return ael > bel end
            local aec, bec = atr.ec(a.range), atr.ec(b.range)
            if aec ~= bec then return aec > bec end
            return a.id < b.id
        end)
        local function le(fr, gr) -- f is inside g iff f.start <= g.end
            local fl, gl = atr.sl(fr), atr.el(gr)
            if fl ~= gl then return fl < gl end
            return atr.sc(fr) <= atr.ec(gr)
        end
        -- ★ AN IDENTICAL RANGE IS A SIBLING, NOT AN ENCLOSER (CART-2320). One DSL call can mint several defs over its own
        -- span — ruby's `belongs_to :created_by` mints the reader `created_by` and the writer `created_by=` — and the sort
        -- puts one right after the other, so the stack made the writer the reader's PARENT: the reader read as a def
        -- nested in another function, invisible outside it (M._nested_unseen, CART-1562), and discourse's
        -- `after_create { log_history(:created, created_by) }` lost its only edge to Reviewable#created_by
        local function same(a, b)
            return atr.sl(a) == atr.sl(b) and atr.sc(a) == atr.sc(b) and atr.el(a) == atr.el(b) and atr.ec(a) == atr.ec(b)
        end
        local stack = {}
        for _, f in ipairs(fns) do
            while #stack > 0 and not le(f.range, stack[#stack].range) do
                stack[#stack] = nil
            end
            local p = #stack
            while p > 0 and same(f.range, stack[p].range) do p = p - 1 end
            if p > 0 then parent_fn[f.id] = stack[p] end
            stack[#stack + 1] = f
        end
    end
    return parent_fn
end
-- Upgrade still-refused `Head::method` calls in place (addref + inferred);
-- returns how many resolved. `exact` and `addref` come from whichever pass
-- calls this (extract or relink) so it reads the CURRENT full node set.
-- ★ THE C++ CLASS CHAIN (CART-2176): a class-qualified call `[ns::]C[<T>]::m` whose method C does not define is looked
-- up in C's BASES — every base, breadth first (`class Simulator : public DecoderVisitor, public SimulatorBase` is two
-- rows, which build_super's single-parent map reads as a collision and drops), the nearest level that defines m
-- deciding, uniquely or not at all (C++'s own rule: one found in two bases at one depth is ambiguous). The namespace
-- and template arguments of the head are dropped (`Gfx::CEngine::GetInstancePointer`, `V<None>::Invalid`), and a
-- templated base's methods are keyed with ITS parameters (`OrderedHashTable<D,N>::m`): looked up with every
-- argument list dropped too (tmpl: that index). Same-named classes in different files share their parents' union.
function M._cpp_chain(cfull, extends, exact, tmpl, clang)
    local q, m = (cfull:gsub('%b<>', '')):match('^(.-)::([%w_~]+)$')
    local head = q and q:match('([%w_]+)$')
    if not head then return nil end
    local par = M._CPPPAR and M._CPPPAR[extends]
    if not par then
        par = {}
        for _, e in ipairs(extends or {}) do
            if e.child and e.parent and e.child ~= e.parent and not e.ext then
                local l = par[e.child]; if not l then l = {}; par[e.child] = l end
                local dup = false
                for _, x in ipairs(l) do if x == e.parent then dup = true; break end end
                if not dup then l[#l + 1] = e.parent end
            end
        end
        M._CPPPAR = M._CPPPAR or setmetatable({}, { __mode = 'k' })
        M._CPPPAR[extends or {}] = par
    end
    if not par[head] then return nil end
    local seen, level = { [head] = true }, { head }
    for _ = 1, SUPER_STEP_LIMIT do
        local nxt, fit, many = {}, nil, false
        for _, c in ipairs(level) do
            for _, p in ipairs(par[c] or {}) do
                if not seen[p] then
                    seen[p] = true
                    nxt[#nxt + 1] = p
                    local key = p .. '::' .. m
                    for _, node in ipairs(exact[key] or tmpl()[key] or {}) do
                        if elang_for(node.file) == clang then
                            if fit and fit.id ~= node.id then many = true else fit = node end
                        end
                    end
                end
            end
        end
        if many then return nil end -- (defined in two bases at one depth: ambiguous, refuse)
        if fit then return fit end
        if #nxt == 0 then return nil end
        level = nxt
    end
    return nil
end
local function resolve_super(cv, extends, exact, addref, node_index, edges)
    if not (extends and extends[1]) then return 0 end
    local super = build_super(extends)
    local cget, cset = cv.get, cv.set
    local n = 0
    -- ★ A CLASS IS (FILE, NAME) WHERE THE LANGUAGE SAYS SO (CART-1964): build_super keys a child by its SIMPLE NAME, so
    -- every java class named Bound shared one parent — a call on an imported p.a.Bound (no parent) reached the parent
    -- of an unrelated nested Holder.Bound. Where the spec resolves class names by package (spec.class_by_package), the
    -- head is the class its name means FROM THE CALLING FILE (that file's own, its import binding, the same package's
    -- Head.java) and each hop is that declaring file's extends row. A head whose file cannot be named keeps the old
    -- simple-name answer
    local superAt, classfiles, bind_of
    local tmplx -- (exact keyed with template argument lists dropped: `A<D,N>::m` -> `A::m`, built on first need, CART-2176)
    local function tmplidx()
        if not tmplx then
            tmplx = {}
            for k, l in pairs(exact) do
                if k:find('<', 1, true) then
                    local sk = k:gsub('%b<>', '')
                    local t = tmplx[sk]; if not t then t = {}; tmplx[sk] = t end
                    for _, nd in ipairs(l) do t[#t + 1] = nd end
                end
            end
        end
        return tmplx
    end
    local function class_file(name, from)
        if not superAt then
            superAt, classfiles = {}, {}
            for _, e in ipairs(extends) do
                if e.file and e.child and not e.ext then -- (a library supertype: CART-2079)
                    local t = superAt[e.file]; if not t then t = {}; superAt[e.file] = t end
                    -- (the parent AS WRITTEN when qualified: `FieldMapper.Builder` names another file's Builder, CART-2080)
                    local pw = (e.written and e.written:find('.', 1, true)) and e.written or e.parent
                    if t[e.child] == nil then t[e.child] = pw elseif t[e.child] ~= pw then t[e.child] = false end
                    local c = classfiles[e.child]; if not c then c = {}; classfiles[e.child] = c end
                    c[e.file] = true
                end
            end
            for _, nd in pairs(node_index or {}) do
                local c0 = (nd.kind == 'method' or nd.kind == 'function') and nd.name and nd.name:match('^([%w_$]+)::')
                if c0 and nd.file then local c = classfiles[c0]; if not c then c = {}; classfiles[c0] = c end; c[nd.file] = true end
            end
            bind_of = M._binding_index(edges or {})
        end
        if classfiles[name] and classfiles[name][from] then return from end
        local b = bind_of and bind_of[from] and bind_of[from][name]
        if b then return b end
        local dir = from:match('^(.*)/[^/]*$')
        local cand = (dir and (dir .. '/') or '') .. name .. '.java'
        if classfiles[name] and classfiles[name][cand] then return cand end
        return nil
    end
    for i = 1, cv.n do
        local crefused, cfull = cget(i, 'refused'), cget(i, 'full')
        if not cget(i, 'to') and crefused and crefused.cands and cfull then
            -- separator is language-relative: `::` (php/java), `:`/`.` (lua
            -- colon/dot methods). Captured so the ancestor lookup key reuses the
            -- SAME separator the def keys and this call use — one path, all langs.
            local head, sep, method = cfull:match('^([%w_]+)([:.]+)([%w_]+)$')
            local cfn = cget(i, 'fn')
            -- `super.m()` (JS/TS): the receiver IS the enclosing class's parent.
            -- Rewrite head to the enclosing class (from the call's fn owner) so
            -- the SAME ancestor walk resolves it — super[owner] is the parent,
            -- and the loop then finds parent.m up the chain. Sound: `super`
            -- unambiguously names the lexical parent; skip if the enclosing fn
            -- isn't a class method (e.g. a nested callback → owner underivable).
            if head == 'super' then
                local fn = node_index and cfn and node_index[cfn]
                head = fn and fn.name and fn.name:match('^(.+)[.:][%w_]+$') or nil
            end
            local _, cspec = elang_for(cget(i, 'file'))
            local cxx
            if cspec and cspec.def_namespace and cfull:find('::', 1, true) then
                cxx = M._cpp_chain(cfull, extends, exact, tmplidx, elang_for(cget(i, 'file')))
                head = nil -- (C++ answers through its own chain, CART-2176)
            end
            local byfile = head and sep and cspec and cspec.class_by_package and edges
            local curfile = byfile and class_file(head, cget(i, 'file')) or nil
            -- (the file-aware path has its OWN rows — a same-named nested parent is in superAt, never in `super`)
            if head and sep and (super[head] ~= nil or (curfile and superAt[curfile] and superAt[curfile][head])) then
                local clang = elang_for(cget(i, 'file'))
                local seen, cur, target = { [(curfile or '') .. '\0' .. head] = true }, head, nil
                for _ = 1, SUPER_STEP_LIMIT do
                    local par, parfile
                    if curfile then
                        local pw = superAt[curfile] and superAt[curfile][cur]
                        if pw == false or not pw then break end -- (two rows in one file disagree / top: decide nothing)
                        -- (a QUALIFIED parent `Outer.Inner`: the file Outer means from here that also declares Inner)
                        local qhead, qlast = pw:match('^([%w_$]+)%..-([%w_$]+)$')
                        if qhead then
                            par = qlast
                            local hf = class_file(qhead, curfile)
                            parfile = hf and classfiles[qlast] and classfiles[qlast][hf] and hf or nil
                            -- (the outer class's file cannot be named: the simple name as before — EXCEPT a same-named
                            -- parent, which would name the child itself)
                            if not parfile then
                                if qlast == cur then break end
                                parfile = class_file(qlast, curfile)
                            end
                        else
                            par = pw
                            parfile = class_file(par, curfile)
                        end
                    else
                        par = super[cur]
                    end
                    if not par or seen[(parfile or '') .. '\0' .. par] then break end -- top of chain / cycle
                    seen[(parfile or '') .. '\0' .. par] = true
                    local cands = exact[par .. sep .. method]
                    if cands then
                        local fit, dup = nil, false
                        for _, node in ipairs(cands) do
                            if elang_for(node.file) == clang and (not parfile or node.file == parfile) then
                                if fit then dup = true else fit = node end
                            end
                        end
                        if dup then break end -- ambiguous where defined: refuse
                        if fit then target = fit; break end
                    end
                    cur, curfile = par, parfile
                end
                cxx = target
            end
            do
                local target = cxx
                if target then
                    cset(i, 'to', target.id)
                    cset(i, 'inferred', true)
                    cset(i, 'refused', nil)
                    if cfn then
                        local cline = cget(i, 'line')
                        addref(cfn, target.id, cget(i, 'at')
                            or { start = { line = cline, char = 0 },
                                ['end'] = { line = cline, char = 0 } }, true)
                    end
                    n = n + 1
                end
            end
        end
    end
    return n
end

-- Find the def of `cls<sep>method`, separator-generic (`::` java/php,
-- `:`/`.` lua): cls's OWN def first, else walk its superclass `super` chain to
-- the nearest ancestor that defines it. Unique language-fitting node or nil
-- (ambiguous-where-defined → nil, refuse). Mirrors resolve_super's walk but
-- starts AT cls (checks cls itself), so an impl that defines the method
-- directly resolves without a chain.
local function find_def(cls, sep, method, super, exact, clang)
    local seen, cur = {}, cls
    for _ = 1, SUPER_STEP_LIMIT do
        local cands = exact[cur .. sep .. method]
        if cands then
            local fit, dup = nil, false
            for _, nd in ipairs(cands) do
                if elang_for(nd.file) == clang then
                    if fit and fit.id ~= nd.id then dup = true else fit = nd end
                end
            end
            if dup then return nil end
            if fit then return fit end
        end
        local par = super[cur]
        if not par or seen[par] then break end
        seen[par] = true; cur = par
    end
    return nil
end

-- Interface→impl DI resolution (F1 — [[cartograph-linker]]'s first Java kind,
-- SET-valued). A call lands on an interface's ABSTRACT method `I::m` (the stub
-- exact-matches the receiver's declared interface type — the edge "stubbed at
-- the service boundary"). If exactly ONE @stereotype bean class implements I
-- (directly or through I's super-interfaces), REDIRECT the call to that impl's
-- concrete `C::m` — the only dispatch target an @Autowired receiver can hold.
-- Linker set semantics: singleton → resolve (inferred ~, since reflection/
-- manual instantiation could differ); >1 → leave at the interface (honest
-- polymorphic frontier) UNLESS the receiver field carries a @Qualifier that
-- names one of the impls (bean name = explicit @Service("x") or the
-- decapitalized class name) → narrow to it; 0 → leave (no-impl frontier).
--
-- TWO SOUNDNESS GATES select the candidate implementer set — do NOT drop
-- either to "generalize" to plain Java (counting all named implementers is
-- UNSOUND: a functional interface has one named impl but many anonymous/lambda
-- impls that `implements` never captures → a false "unique"):
--   (1) BEAN gate (Spring @Autowired): candidates = @stereotype implementers.
--       An injected receiver holds the bean, so "unique bean impl" is the real
--       dispatch target. @Qualifier narrows an ambiguous set by bean name.
--   (2) SERVICE-MARKER gate (a service-locator idiom like metasfresh's
--       `Services.get(IFoo.class)`): when the interface transitively extends a
--       MARKER (ISingletonService/…), candidates = ALL implementers. Sound
--       here precisely because a marked service interface is FAT (many methods,
--       so no lambda impls) and single-impl by convention; the receiver is the
--       registered singleton. The marker is the certificate that lifts the
--       "no lambdas" assumption the bean gate gets from @stereotype.
-- Both: singleton → resolve (~inferred); >1 → leave at the interface (honest
-- polymorphic frontier); 0 → leave (no-impl frontier). Simple-name keyed, so a
-- cross-package name COLLISION stays refused. No markers present (e.g. plain
-- non-Spring Java) → gate (2) is inert, behaviour is exactly the bean gate —
-- verified: `gate libs` (elasticsearch) stays identical. Bounded like
-- resolve_super by the step limit + cycle guard.
local function resolve_interface(cv, implements, beans, extends, exact, addref, data)
    if not (implements and implements[1]) then return 0 end
    beans = beans or {}
    local super = build_super(extends)
    -- ★ PER LANGUAGE (CART-0692). The candidate sets, the interface-extends edges and the markers are built for each
    -- language from its own `implements` rows, and a call reads only its own language's: a same-named class in another
    -- language is not an implementer, and the markers are the calling language's declaration (spec.iface_markers),
    -- not Java's applied to everyone.
    local parts = {} -- lang -> { allimpls, beanimpls, ifext, svc }
    local function part(lang)
        local P = parts[lang]
        if not P then P = { allimpls = {}, beanimpls = {}, ifext = {}, svc = {} }; parts[lang] = P end
        return P
    end
    local function add(map, iface, cls)
        local s = map[iface]; if not s then s = {}; map[iface] = s end
        s[cls] = true
    end
    for _, e in ipairs(implements) do
        -- (a same-named nested interface, `Bucket implements MultiBucketsAggregation.Bucket`, is no simple-name edge:
        -- read by name it would make Bucket its own implementer, CART-2080; the file-keyed reach resolves `written`)
        if e.child == e.iface or e.ext then goto next_impl end
        local P = part(elang_for(e.file) or false)
        if e.cintf then
            local l = P.ifext[e.child]; if not l then l = {}; P.ifext[e.child] = l end
            l[#l + 1] = e.iface
        else
            add(P.allimpls, e.iface, e.child)
            if beans[e.child] then add(P.beanimpls, e.iface, e.child) end
        end
        ::next_impl::
    end
    for lang, P in pairs(parts) do
        local allimpls, beanimpls, ifext, svc = P.allimpls, P.beanimpls, P.ifext, P.svc
        local markers = (lang and M.spec[lang] and M.spec[lang].iface_markers) or {}
        -- SERVICE TYPES: interfaces transitively extending a marker (fixpoint over
        -- the interface-extends edges, seeded by the marker set)
        --
        -- ★★ THE VALUE IS THE MARKER, NOT `true` (CART-0756). This widens a call's
        -- candidate set from `beanimpls` to ALL implementers, so "why does this
        -- interface draw from every implementer?" is a question the answer has to be
        -- able to carry — and a boolean cannot. sinkflow's taint fixpoint already
        -- shows the shape: it propagates a WITNESS, with a precedence rule for which
        -- witness survives, rather than a bit.
        --
        -- ★ AND IT RECORDS THE ORIGIN MARKER, NOT THE PARENT THAT PASSED IT ALONG.
        -- Naming the immediate parent is the attribution bug CART-0755 measured on a
        -- derivation chain: after two hops the accused step is one that merely
        -- inherited the property, while the marker that actually justified it goes
        -- unnamed. `svc[p]` already holds ITS origin, so inheriting the value —
        -- rather than storing `p` — keeps the root at every depth for free.
        -- ★ A FIXPOINT THAT RUNS OUT OF ROUNDS SAYS SO (CART-0748): leaving on the counter means `changed` was still
        -- true — the map is INCOMPLETE, and an incomplete service / impl map makes framework-reached members read
        -- unreached (the false `absent` that licenses a deletion). Recorded per fixpoint and language on
        -- data.unconverged (cleared when it converges), which census reports; the limit is not raised (8x headroom
        -- measured on libs / server)
        local function settle(what, converged)
            if not data then return end
            local k = what .. ':' .. tostring(lang)
            if converged then
                if data.unconverged then data.unconverged[k] = nil end
            else
                data.unconverged = data.unconverged or {}
                data.unconverged[k] = M.FIXPOINT_ROUNDS
            end
        end
        local svc_done = false
        for _ = 1, M.FIXPOINT_ROUNDS do
            local changed = false
            for child, parents in pairs(ifext) do
                if not svc[child] then
                    for _, p in ipairs(parents) do
                        -- a DIRECT marker names itself; an inherited one carries the
                        -- root through unchanged
                        local origin = markers[p] and p or svc[p]
                        if origin then svc[child] = origin; changed = true; break end
                    end
                end
            end
            if not changed then svc_done = true; break end
        end
        settle('service-marker', svc_done)
        -- push each interface's members up its extends chain (I extends J ⟹ J's
        -- impls include I's) to a fixpoint, for both maps; bounded rounds
        local push_done = false
        for _ = 1, M.FIXPOINT_ROUNDS do
            local changed = false
            for child, parents in pairs(ifext) do
                for _, p in ipairs(parents) do
                    for _, map in ipairs({ allimpls, beanimpls }) do
                        if map[child] then
                            for cls in pairs(map[child]) do
                                if not (map[p] and map[p][cls]) then
                                    add(map, p, cls); changed = true
                                end
                            end
                        end
                    end
                end
            end
            if not changed then push_done = true; break end
        end
        settle('interface-pushup', push_done)
    end
    local cget, cset = cv.get, cv.set
    local n = 0
    for i = 1, cv.n do
        local cfull = cget(i, 'full')
        if cfull then
            local head, sep, method = cfull:match('^([%w_]+)([:.]+)([%w_]+)$')
            -- a service-marked interface draws from ALL implementers; otherwise
            -- only @stereotype beans are candidates
            -- ⚠ `svc[head]` IS NOW A MARKER NAME, NOT A BOOLEAN, and this test
            -- is unchanged BECAUSE it only asks truthiness — which is also the
            -- honest limit of this fix: the marker is recorded and nothing yet
            -- reads it. `svc` never leaves this function, so no alibi can cite
            -- it; carrying it across the seam is a `data` field, with the
            -- closed-schema and parallel-merge cost that implies (CART-0756).
            local P = head and parts[elang_for(cget(i, 'file')) or false]
            local set = P and (P.svc[head] and P.allimpls[head] or P.beanimpls[head])
            if set then
                local only, cnt = nil, 0
                for cls in pairs(set) do cnt = cnt + 1; only = cls end
                -- @Qualifier narrows an ambiguous set to the named bean: the
                -- impl whose bean name (explicit @Service("x"), else the
                -- decapitalized class name) matches the receiver's qualifier
                local cqual = cget(i, 'qualifier')
                if cnt > 1 and cqual then
                    for cls in pairs(set) do
                        local bn = beans[cls]
                        local name = (type(bn) == 'string' and bn)
                            or (cls:sub(1, 1):lower() .. cls:sub(2))
                        if name == cqual then only = cls; cnt = 1; break end
                    end
                end
                if cnt == 1 then
                    local target = find_def(only, sep, method, super, exact,
                        elang_for(cget(i, 'file')))
                    if target and target.id ~= cget(i, 'to') then
                        cset(i, 'to', target.id)
                        cset(i, 'inferred', true)
                        cset(i, 'refused', nil)
                        local cfn = cget(i, 'fn')
                        if cfn then
                            local cline = cget(i, 'line')
                            addref(cfn, target.id, cget(i, 'at')
                                or { start = { line = cline, char = 0 },
                                    ['end'] = { line = cline, char = 0 } }, true)
                        end
                        n = n + 1
                    end
                end
            end
        end
    end
    return n
end

--- Does a candidate def's own name AGREE with the RECEIVER PATH of a call name?
--- `def` agrees with `call` when def's whole dotted name is a suffix of call's at a
--- separator boundary AND carries a qualifier of its own — so for a call
--- `jQuery.find.attr`, the candidate `find.attr` agrees (its receiver `find` is right
--- there in the call) while a bare `attr` does not (it says nothing about a receiver)
--- and `Expr.attr` disagrees.
---
--- WHY ONLY MULTI-SEGMENT: a BARE candidate is neutral, never agreeing. Treating a bare
--- `m` as agreeing with `R.m` is the rule that looks obvious and is wrong — it would
--- make a free function outrank a method for every receiver call in every corpus (a
--- `foo.bar()` whose receiver type we do not know is far more likely to be `Class.bar`
--- than a bare `bar`). Deciding THAT needs the receiver's TYPE, which is receiver typing
--- ([[cartograph-local-type-inference]]: shipped for zig, measured-low for the dynamic
--- languages). This predicate deliberately answers only the part a NAME can settle.
local function recv_agrees(call, defname)
    if not defname or #defname >= #call then return false end
    -- the candidate must name a receiver of its own; a bare name is neutral
    if not defname:find('[%.:>#]') then return false end
    if call:sub(-#defname) ~= defname then return false end
    local sep = call:sub(-#defname - 1, -#defname - 1)
    return sep == '.' or sep == ':' or sep == '>' or sep == '#'
end

--- The UNIQUE fn/method named `key` defined in `file` — the shared question behind two
--- passes that both had it subtly wrong. Returns (fit, dup).
---
--- Both wrote `tail[key] or exact[key]`, which selects an index by whether the tail list
--- is empty ANYWHERE IN THE CORPUS, not by whether it answers HERE. So the moment any
--- file defines `<anything>.key`, a module's own BARE `key` becomes unreachable:
--- MEASURED on jquery, `jQuery.error(…)` resolved to a foreign `find.error` because
--- core.js's bare `error` sat in `exact` while `tail` was non-empty — and the correction
--- resolve_module_alias exists to make could not fire.
---
--- FALLBACK, not union: consult `tail` first and `exact` only when tail answered nothing
--- in this file. A union would also change answers the old code got right — zig files
--- hold both `Config.resolve` and a bare `resolve`, and merging the two sets makes a
--- previously-unique fit ambiguous.
---
--- NOTE FOR ANYONE EDITING THIS: do NOT write `for _, l in ipairs({ tail[k], exact[k] })`.
--- ipairs STOPS AT THE FIRST NIL, so a nil tail list (the common case — a bare-named def
--- is not tail-indexed) skips the exact index too. That hole cost module_alias 845 of its
--- 1054 fills on zig, and I mis-attributed the loss to a pipeline cascade before finding
--- it. The lists are named explicitly here for exactly that reason.
--- Every fn/method with this key defined in `file`, in index order. The sibling
--- of `fit_in_file`, which collapses the same scan to unique-or-refuse; a caller
--- that can BREAK a tie needs to see the tie.
local function cands_in_file(tail, exact, key, file)
    -- ⚠ NOT `ipairs({ tail[key], exact[key] })` — that stops at index 1 the moment
    -- `tail[key]` is nil, and a BARE name is never tail-indexed (the tail is only
    -- recorded when it differs from the name), so it iterated ZERO times and this
    -- helper silently returned nothing. Same shape as the probe-walker bug in
    -- [[cartograph-capabilities]]; fit_in_file avoids it by scanning the two
    -- lists in separate statements.
    local out, seen = {}, {}
    for _, list in ipairs({ tail[key] or {}, exact[key] or {} }) do
        for _, nd in ipairs(list) do
            if nd.file == file and (nd.kind == 'function' or nd.kind == 'method')
                and not seen[nd.id] then
                seen[nd.id] = true
                out[#out + 1] = nd
            end
        end
    end
    return out
end

local function fit_in_file(tail, exact, key, file)
    local function scan(list)
        local fit, dup = nil, false
        for _, nd in ipairs(list or {}) do
            if nd.file == file and (nd.kind == 'function' or nd.kind == 'method') then
                if fit and fit.id ~= nd.id then dup = true else fit = nd end
            end
        end
        return fit, dup
    end
    local fit, dup = scan(tail[key])
    if fit then return fit, dup end
    return scan(exact[key])
end

-- ── FIELD-ALIAS RESOLUTION (CART-0237) ────────────────────────────────────────────
-- `local make_recipe = data_util.make_recipe` … then 226 bare `make_recipe{…}` calls.
-- resolve_module_alias above answers `alias.member()`; this answers the case where the
-- MEMBER itself was bound to a local and the call is BARE. Same evidence class — an
-- explicit binding in the caller's own file — and the same authority: a binding beats any
-- corpus-wide name match ([[cartograph-linker]] layer 1).
--
-- WHY IT MATTERS: before this, those calls name-matched to whatever unique `make_recipe`
-- the corpus happened to hold — SE's private `local function make_recipe` in
-- arcosphere.lua, 226 phantom edges — and once CART-0230 refused that, they resolved to
-- nothing while the answer sat on line 3 of every caller.
--
-- MEASURED, before -> after (a textual pre-count of the same shape as the check)
--   factorio   242 unresolved -> 10,   43 already-correct -> 275
--   self       121 unresolved ->  1,   33 already-correct -> 155  (our own
--              `local node_text = tsutil.node_text` idiom, 122 calls)
--   desynced     0 — it has no require-based module aliasing at all
-- ZERO corrections anywhere, so this is purely additive coverage, not a rewrite stage.
--
-- MODULE-LEVEL ALIASES ONLY, and that is a soundness boundary rather than a gap to close
-- later: handle_var (where the alias is recorded) is gated on `not in_function`, so a
-- `local add_fn = data_util.tech_add_…` written INSIDE a function is never collected. It
-- must not be: this map is keyed by FILE, and a function-local binding is visible only in
-- its own function, so applying it file-wide would resolve calls that never saw it. The
-- residual above (10 on factorio, 1 on self) is exactly those, left unclaimed on purpose.
--
-- SOUNDNESS: gated on (1) an explicit require BINDING for the receiver in this file,
-- (2) a SINGLE binding of the local (n > 1 = rebound = dropped, the ctorbinds
-- discipline — which is also what stops a same-named local elsewhere in the file from
-- being mistaken for the alias), and (3) a UNIQUE fn with that member name in the bound
-- module's file. Any of the three missing → no edge.
--
-- The tier is `inferred` to MATCH resolve_module_alias, which resolves on the same
-- evidence. CART-0237 argued for exact; whether a binding-derived edge should outrank a
-- name match is a real question, but it must be decided for BOTH passes at once, not
-- introduced as a silent difference between two siblings.
--- does module file `mod`'s OWN export name `fit` as its member `member`? (CART-1715: the file's named module table —
--- `M.f` / `M:f` of `local M = {} … return M`; CART-2141: or the `return { member = f }` literal it ends with, whose key
--- names the local def as exactly)
function M._module_names(mn, fit, member)
    local T = mn and mn.mtab
    if T and (fit.name == T .. '.' .. member or fit.name == T .. ':' .. member) then return true end
    local L = mn and mn.mlit
    return L ~= nil and L[member] ~= nil and L[member] == fit.name
end
-- ★ AN IMPORT ALIAS BELONGS TO ITS BINDER (CART-2157 / CART-2163). The bind maps are file -> alias -> module, built
-- from import edges' `bind`; where an edge also names the BINDER of that name (`bk`, the scope model's key — lua), the
-- keyed half answers instead: a lookup with a key (a call's receiver root `crk`, a def's `drk`, a field alias's `rk`)
-- reaches only the import that bound THAT binder, and one binder two imports fill is no alias. A name no keyed import
-- binds, or a lookup without a key (a language with no scope model), reads the flat map as before
M._KEYED = setmetatable({}, { __mode = 'k' })
function M._keyed_binds(flat, edges)
    local km = {}
    for _, e in ipairs(edges or {}) do
        if e.kind == 'import' and e.bind and e.bk and e.from and e.to then
            local f = km[e.from]; if not f then f = {}; km[e.from] = f end
            local kb = f[e.bind]; if not kb then kb = {}; f[e.bind] = kb end
            if kb[e.bk] == nil then kb[e.bk] = e.to elseif kb[e.bk] ~= e.to then kb[e.bk] = false end
        end
    end
    M._KEYED[flat] = km
    return flat
end
function M._bound_at(flat, file, name, key)
    if not (flat and file and name) then return nil end
    local km = M._KEYED[flat]
    local kb = key and km and km[file] and km[file][name]
    if kb then return kb[key] or nil end
    return flat[file] and flat[file][name]
end
local function resolve_field_alias(cv, edges, exact, tail, addref, node_index, faliases)
    if not (faliases and next(faliases)) then return 0 end
    local amap = {} -- file -> { require-alias -> module file }
    for _, e in ipairs(edges or {}) do
        if e.kind == 'import' and e.bind and e.from and e.to then
            local m = amap[e.from]; if not m then m = {}; amap[e.from] = m end
            m[e.bind] = e.to
        end
    end
    if not next(amap) then return 0 end
    M._keyed_binds(amap, edges)
    local cget, cset = cv.get, cv.set
    local n = 0
    for i = 1, cv.n do
        do
            local cfile = cget(i, 'file')
            -- (the alias is a FILE-LEVEL local: a bare call through a binder of an inner scope is not it, CART-2163)
            local fa = cfile and not cget(i, 'cin') and faliases[cfile]
            local callee = fa and tostring(cget(i, 'callee') or '')
            local b = callee and fa[callee]
            -- BARE call only: a dotted/method form is resolve_module_alias's job, and a
            -- `full` carrying a receiver means this local was not the callee.
            local cfull = b and cget(i, 'full')
            if b and b.n == 1 and not (cfull and tostring(cfull):find('[%.:]')) then
                local mod = M._bound_at(amap, cfile, b.recv, b.rk)
                local fit, dup = nil, false
                if mod then fit, dup = fit_in_file(tail, exact, b.member, mod) end
                -- FILL an unresolved call, OR CORRECT one that landed OUTSIDE the bound
                -- module — the binding is authoritative, exactly as in
                -- resolve_module_alias. Needed for more than symmetry: a same-named
                -- private helper in a THIRD file that escapes its file (so CART-0230
                -- cannot refuse it) is a live name-match competitor, and without the
                -- override the phantom wins over the binding written in the caller.
                local cto = cget(i, 'to')
                local cur = cto and node_index and node_index[cto]
                local foreign = cur ~= nil and cur.file ~= mod
                if fit and not dup and fit.id ~= cto and (not cto or foreign) then
                    cset(i, 'to', fit.id)
                    -- NOT `inferred`. The ladder's own label for that flag is
                    -- "inferred (~ unique name)", and the name is exactly what this
                    -- resolution did NOT use — the caller's own binding line names the
                    -- module member. Marking it `~` also made swallowed-type fire on every
                    -- one of these (MEASURED +156 findings on our own tree) telling the
                    -- user their receiver type was laundered, when the type is written on
                    -- line 3 of the file. resolve_module_alias DOES mark its (same-
                    -- evidence) resolutions `~`; that looks like the same mislabel, but it
                    -- is a calibrated pass with its own count, so it gets its own ticket
                    -- and its own measurement rather than a silent change here.
                    cset(i, 'inferred', nil)
                    cset(i, 'refused', nil)
                    cset(i, 'ext', nil)
                    local cfn = cget(i, 'fn')
                    if cfn then
                        local cline = cget(i, 'line')
                        -- 4th arg nil: I marked the CALL unhedged in 019ad4b but left the
                        -- EDGE `~`, so the two disagreed about the same resolution
                        -- (CART-0244 found it while auditing module_alias's tier)
                        addref(cfn, fit.id, cget(i, 'at')
                            or { start = { line = cline, char = 0 },
                                 ['end'] = { line = cline, char = 0 } }, nil)
                    end
                    n = n + 1
                end
            end
        end
    end
    return n
end

-- Upgrade still-refused MODULE-ALIAS calls: `alias.member(...)` where `alias` is
-- bound to require('mod') in this file (the import edge's `bind`) → mod's `member`
-- export. The receiver's module is KNOWN, so the ambiguous tail (`get`/`has`/…)
-- narrows to the unique fn/method defined in that module file. This is RUNG-1
-- receiver resolution ([[cartograph-scope-model]]) — require-alias, VM-INDEPENDENT
-- — wiring the import edges + the tail index, no new analysis. Marked inferred
-- (~): a derived resolution via the alias binding (a single-assignment/reaching
-- check would promote it, and rule out reassigned aliases — banked). Lua-only
-- today (only lua's spec captures import_bind); js/php import forms come later.
-- a position in either shape — a range table, a packed number, or a one-element list of either (an import edge's
-- `at` is `{ pos }`) -> line, col (0-based)
local function at_pos(a)
    if type(a) == 'table' and a[1] ~= nil and not a.start then a = a[1] end
    if type(a) == 'number' or (type(a) == 'table' and a.start) then return atr.sl(a), atr.sc(a) end
end
-- every require's import edge keyed by its PATH ARGUMENT (CART-1122): file -> { 'line:col' of the string -> module file }
local function require_index(edges)
    local inl = {}
    for _, e in ipairs(edges or {}) do
        if e.kind == 'import' and e.from and e.to then
            local l, c = at_pos(e.at)
            if l then
                local m = inl[e.from]; if not m then m = {}; inl[e.from] = m end
                m[l .. ':' .. c] = e.to
            end
        end
    end
    return inl
end
-- the module file a call whose TEXT begins with `require('m')` names (CART-1113): the call starts at `require`, its path
-- string at the quote's offset in the call text — the import edge there
local function required_module(inl, file, text, at)
    local l, c = at_pos(at)
    local q = l and tostring(text):find('[\'"]')
    return q and inl[file] and inl[file][l .. ':' .. (c + q - 1)] or nil
end

local function resolve_module_alias(cv, edges, exact, tail, addref, node_index, unparsed)
    -- files that are KNOWN but never PARSED (bundle / missing grammar / UNAVAILABLE
    -- read). THREADED, not derived from node_index: in the extract driver the
    -- frontier module nodes are appended AFTER the resolution pipeline runs, so
    -- deriving them here saw an empty set and a call into a bundle stayed disposed
    -- `external` — the bug this parameter exists to fix. Each driver supplies it
    -- from whatever it has at that moment (extract: its in-flight roster; relink:
    -- data.unparsed), and resolveparity is what holds the two honest.
    local unread = {}
    for _, f in ipairs(unparsed or {}) do unread[f] = true end
    for _, n in pairs(node_index or {}) do
        if n.unparsed and n.file then unread[n.file] = true end
    end
    local amap = {} -- file -> { alias -> module-file }, from require binds
    -- (INLINE requires, CART-1113: `require('m').f(…)` names its module at the call site — require_index)
    local inl = require_index(edges)
    for _, e in ipairs(edges or {}) do
        if e.kind == 'import' and e.bind and e.from and e.to then
            local m = amap[e.from]; if not m then m = {}; amap[e.from] = m end
            m[e.bind] = e.to
        end
    end
    M._keyed_binds(amap, edges) -- (a call reaches an alias only through the binder its import bound, CART-2157)
    if not next(amap) and not next(inl) then return 0 end
    local cget, cset = cv.get, cv.set
    local n = 0
    for i = 1, cv.n do
        -- a require-alias `recv` (a SINGLE segment before member — not an a.b.c chain).
        -- BINDING beats corpus name-match ([[cartograph-linker]] layer 1): `git.m` where
        -- git=require("M") means M's export m, INDEPENDENT of what other files name their
        -- locals. So resolve — or CORRECT a resolution that landed OUTSIDE M — to M's OWN
        -- def, whenever M's file uniquely defines m. This kills the class where a FOREIGN
        -- file's `alias.m = …` (a test mock / monkey-patch of the imported module) wrongly
        -- wins over the module's real export. Re-exports (M lacks its own m → no fit) and
        -- extensions (m added elsewhere, not in M → no fit) are untouched: no override fires.
        do
            local cfull, cfile = cget(i, 'full'), cget(i, 'file')
            local recv, member = nil, nil
            -- a key MAY carry the call's arity (`econf.options/1`): a language
            -- where arity is identity supplies it, because the argument count is
            -- the only thing that can break a same-name tie inside the bound
            -- module. Captured separately so the LOOKUP still uses the bare
            -- member — the def is named `options`, not `options/1`.
            local mar
            if cfull then
                recv, member, mar = cfull:match('^([%w_]+)[.:]([%w_]+)/(%d+)$')
                if not recv then recv, member = cfull:match('^([%w_]+)[.:]([%w_]+)$') end
                -- (a LAZY NAMESPACE binds TWO segments, `lazy.utils` -> dap/utils.lua, CART-1619)
                if not recv and amap[cfile] then
                    local r2, m2 = cfull:match('^([%w_]+%.[%w_]+)[.:]([%w_]+)$')
                    if r2 and amap[cfile][r2] then recv, member = r2, m2 end
                end
            end
            -- fallback: the receiver preserved separately (zig field calls key
            -- only the member into `full`, but recv_local kept the object) — so
            -- a lowercase alias `bar.run()` is still recognized here.
            local crecv, ccallee = cget(i, 'recv'), cget(i, 'callee')
            if not recv and crecv and ccallee then
                recv, member = crecv, ccallee
            end
            local mod = recv and M._bound_at(amap, cfile, recv, cget(i, 'crk'))
            if not recv and cfull and inl[cfile] then
                local m2 = cfull:match('^require%s*%(?%s*[\'"][^\'"]+[\'"]%s*%)?%.([%w_]+)$')
                if m2 then member, mod = m2, required_module(inl, cfile, cfull, cget(i, 'at')) end
            end
            if mod then
                -- the UNIQUE fn/method with this tail defined in the alias's module
                local fit, dup = fit_in_file(tail, exact, member, mod)
                -- ★★★ ARITY BREAKS THE TIE, where the language says arity is
                -- IDENTITY (CART-0797). `ejabberd_hooks:add(A,B,C)` finds three
                -- `add` definitions in ejabberd_hooks.erl — add/3, add/4, add/5 —
                -- and unique-or-refuse refuses. The call site names the argument
                -- count; nothing else is needed and no type information is
                -- involved. MEASURED on ejabberd: 3217 of 7664 refused remote
                -- calls are exactly this, worth +7.7 resolution points.
                -- ⚠ GATED ON THE SPEC, and the gate is the soundness argument.
                -- Comparing #params to the argument count is only valid in a
                -- language with NO varargs and NO default arguments — erlang.
                -- Java's `f(String...)` accepts any count above a fixed prefix, so
                -- the same filter there fabricates a resolution (CART-0676 records
                -- that trap); it must declare itself before it gets this.
                if dup then
                    local _, sp = elang_for(cfile)
                    if sp and sp.arity_is_identity and mar then
                        -- ⚠ MATCHED AGAINST THE DEF'S OWN ALT KEY, NOT `#params`.
                        -- The first cut compared the argument count to
                        -- `#(nd.params or {})` and broke ZERO ties out of 3159:
                        -- an erlang clause head is a PATTERN, not a parameter list
                        -- (`handle({A,B}, _, S)`), so the shared param extractor
                        -- does not count it as three. The spec ALREADY publishes
                        -- the arity as an alt key (`add/3`) via `spec.alt_keys`,
                        -- computed by the language's own counter — so ask that,
                        -- and the two can never drift.
                        local want = mar and (member .. '/' .. mar) or nil
                        local only, many = nil, false
                        for _, nd in ipairs(cands_in_file(tail, exact, member, mod)) do
                            for _, k in ipairs(nd.altkeys or {}) do
                                if k == want then
                                    if only then many = true else only = nd end
                                    break
                                end
                            end
                        end
                        -- still ambiguous at this arity => leave the refusal alone
                        if only and not many then fit, dup = only, false end
                    end
                end
                local cto = cget(i, 'to')
                -- NO fit, and the bound module is a file we never read: the
                -- disposition the main resolver left (`no-def`, i.e. external =
                -- "the project boundary") is a claim it cannot support. We know
                -- exactly which file would answer. Say UNREAD instead. Narrow by
                -- construction: it needs an explicit import BINDING plus an
                -- unparsed target, so a corpus full of bundles does not become one
                -- big frontier — only calls actually aimed INTO a bundle do. Not
                -- counted as a resolution (it resolves nothing); the pass's return
                -- stays the number of calls it actually linked.
                if not fit and not cto and unread[mod] then
                    cset(i, 'ext', EXT.unread)
                end
                -- ★ A GUESS THE BINDING CONFIRMS (CART-2160): the base resolver's name join (inferred: a unique name, a tail
                -- fit) already landed on the bound module's unique def — the require binding proves it as surely as a link
                -- this pass makes, so it is confirmed under the same module-table rule (CART-1715), and its edge site too
                if fit and not dup and fit.id == cto and cget(i, 'inferred') then
                    local _, msp = elang_for(mod)
                    local guess = nil
                    if msp and msp.module_table then
                        local mn = node_index and node_index[mod]
                        local T = mn and mn.mtab
                        if not M._module_names(mn, fit, member) then guess = true end
                    end
                    if not guess then
                        cset(i, 'inferred', nil)
                        local cfn = cget(i, 'fn')
                        if cfn and cget(i, 'at') then addref(cfn, fit.id, cget(i, 'at'), nil) end
                    end
                end
                if fit and not dup and fit.id ~= cto then
                    -- fill an UNRESOLVED call (refused-with-candidates, or a
                    -- clean exact-only refusal that leaves no refusal record —
                    -- zig's `Foo.method` typed key), OR correct a FOREIGN
                    -- resolution (current target outside M) to M's own export.
                    -- In-module resolutions are left alone. Sound: gated on a
                    -- UNIQUE fit in the bound module (the binding is authoritative).
                    local cur = cto and node_index and node_index[cto]
                    local foreign = cur ~= nil and cur.file ~= mod
                    if not cto or foreign then
                        cset(i, 'to', fit.id)
                        -- NOT hedged (CART-0244). The `inferred` flag means "resolved by
                        -- unique NAME" — the ladder's own label is "inferred (~ unique
                        -- name)" and its complement is called `matched`/`linked` by census,
                        -- graphdiff and the ladder. This resolution used no corpus-wide
                        -- name: the require BINDING pins the file, the CALL names the
                        -- member, and fit_in_file requires it to be unique inside that
                        -- file. MEASURED on the `self` corpus (the whole repo): all 1775
                        -- module_alias resolutions carried the ~, and they were 26.6% of
                        -- the calls feeding swallowed-type — a quarter of that lint's
                        -- population telling the user to annotate a type that
                        -- `local m = require 'x'` already states. Unhedging it drops
                        -- swallowed-type from 1986 to 1748 on lua/ (dogfood's corpus) and
                        -- moves 219 edges from ~inferred to matched; resolution% does not
                        -- move, because these are the SAME edges. resolve_field_alias (the
                        -- `local f = m.field` sibling) was already unhedged; the two agree
                        -- now, on the call flag AND the edge flag.
                        -- ★ …BUT ONLY THE BINDING IS NOT A GUESS (CART-1715). The member lookup is: the def whose
                        -- name merely ENDS in the member. Where the language names a file's module table (lua:
                        -- `local M = {}` … `return M`, the extractor's `mtab`), `m.f` is M's own `M.f` / `M:f`;
                        -- any other fit (a local `f` exported by an alias the pass cannot see, a file whose export
                        -- has no named table) is the name's guess — inferred. Repo: 9,514 module-table members stay
                        -- confirmed, 2,217 become ~ (20 purity verdicts gain ~)
                        local _, msp = elang_for(mod)
                        local guess = nil
                        if msp and msp.module_table then
                            local mn = node_index and node_index[mod]
                            local T = mn and mn.mtab
                            if not M._module_names(mn, fit, member) then guess = true end
                        end
                        cset(i, 'inferred', guess)
                        cset(i, 'refused', nil)
                        local cfn = cget(i, 'fn')
                        if cfn then
                            local cline = cget(i, 'line')
                            -- 4th arg: the EDGE carries the call's flag (CART-0244)
                            addref(cfn, fit.id, cget(i, 'at')
                                or { start = { line = cline, char = 0 },
                                    ['end'] = { line = cline, char = 0 } }, guess)
                        end
                        n = n + 1
                    end
                end
            end
        end
    end
    return n
end

-- ★ A MEMBER CALL ON A LOADER'S RESULT (CART-1406): `local A = require('cartograph.algebra').load(); A.eq(x, y)`,
-- `A().eq(…)` through `local function A() return assert(require(…).load()) end`, `require(…).direct().f()`. The
-- extractor records the receiver's module where the spec proves one (c.rmod: a module file; c.rcall: the callee range of
-- the call producing it) and what each function returns so (n.retmod / n.retcall). Here a producing call names its
-- function only through a link a BINDING made (to, not inferred — never a name guess), and that function's module is
-- its retmod or, through its returning call, the next one's: depth-bounded, cycle-guarded. Then the member is the
-- module file's UNIQUE def of that name (fit_in_file, as module_alias). Fills a still-unresolved call, or corrects a
-- name-join guess (inferred) that landed elsewhere; never a binding's link. Rounds: a call this pass links may be the
-- next chain's producing call. Members the module gains from OTHER files (the algebra's parts attach to core's M) are no
-- fit and stay as they were.
-- (the loader's chain readers over one call view — shared with the basis pass: the call at a callee range, the function
-- a producing call runs, and the module a function returns)
function M._loader_ctx(cv, node_index, exact, tail)
    local cget = cv.get
    local byr = {}
    for i = 1, cv.n do
        local a = cget(i, 'at')
        a = type(a) == 'table' and a[1] ~= nil and not a.start and a[1] or a
        if a then byr[cget(i, 'file') .. '\31' .. atr.sl(a) .. ':' .. atr.sc(a) .. ':' .. atr.el(a) .. ':' .. atr.ec(a)] = i end
    end
    local modof_fn
    -- (the FUNCTION a producing call runs: through its own receiver's module where it has one — `require('x').load`'s
    -- module is x, whatever the name join said — else its link, where a binding made it; nil on a name guess)
    local modof_call
    local function fn_of(i, depth, seen)
        local member = cget(i, 'callee')
        local rm = cget(i, 'rmod')
        if not rm and cget(i, 'rcall') then rm = modof_call(cget(i, 'file'), cget(i, 'rcall'), depth, seen) end
        if rm then
            local f, d = fit_in_file(tail, exact, member, rm)
            return (f and not d) and f.id or nil
        end
        local to = cget(i, 'to')
        if to and not cget(i, 'inferred') then return to end
        return nil
    end
    modof_call = function (file, rk, depth, seen)
        local i = byr[file .. '\31' .. rk]
        if not i or depth > 8 then return nil end
        local fid = fn_of(i, depth + 1, seen)
        return fid and modof_fn(fid, depth + 1, seen) or nil
    end
    modof_fn = function (id, depth, seen)
        if depth > 8 or seen[id] then return nil end
        seen[id] = true
        local nd = node_index[id]
        if not nd then return nil end
        return nd.retmod or (nd.retcall and modof_call(nd.file, nd.retcall, depth, seen)) or nil
    end
    return { modof_call = modof_call, modof_fn = modof_fn, fn_of = fn_of }
end
function M._resolve_loader(cv, node_index, exact, tail, addref)
    local cget, cset = cv.get, cv.set
    local any = false
    for i = 1, cv.n do if cget(i, 'rmod') or cget(i, 'rcall') then any = true; break end end
    if not any then return 0 end
    local modof_call = M._loader_ctx(cv, node_index, exact, tail).modof_call
    local n = 0
    for _ = 1, 4 do
        local progress = false
        for i = 1, cv.n do
            local rmod, rcall = cget(i, 'rmod'), cget(i, 'rcall')
            local cto = (rmod or rcall) and cget(i, 'to')
            if (rmod or rcall) and (not cto or cget(i, 'inferred')) then
                local cfile, member = cget(i, 'file'), cget(i, 'callee')
                local mod = rmod or modof_call(cfile, rcall, 0, {})
                local fit, dup
                if mod and member then fit, dup = fit_in_file(tail, exact, member, mod) end
                -- (a name-join guess that already landed on the module's own def is CONFIRMED by the proof, call and edge
                -- site — as module_alias does, CART-2160 / CART-2163)
                if fit and not dup and fit.id == cto then
                    local _, msp = elang_for(mod)
                    local mn = node_index[mod]
                    local T = msp and msp.module_table and mn and mn.mtab
                    if not (msp and msp.module_table) or M._module_names(mn, fit, member) then
                        cset(i, 'inferred', nil)
                        local cfn = cget(i, 'fn')
                        if cfn and cget(i, 'at') then addref(cfn, fit.id, cget(i, 'at'), nil) end
                    end
                end
                if fit and not dup and fit.id ~= cto then
                    -- (a member the module's own table names is the module's; any other fit is the name's guess — as
                    -- module_alias decides it, CART-1715)
                    local _, msp = elang_for(mod)
                    local guess = nil
                    if msp and msp.module_table then
                        local mn = node_index[mod]
                        local T = mn and mn.mtab
                        if not M._module_names(mn, fit, member) then guess = true end
                    end
                    cset(i, 'to', fit.id)
                    cset(i, 'inferred', guess)
                    cset(i, 'refused', nil)
                    cset(i, 'ext', nil)
                    cset(i, 'prov', nil) -- (a corrected name-join guess is this pass's now: the runner stamps it)
                    local cfn = cget(i, 'fn')
                    if cfn then
                        local cline = cget(i, 'line')
                        addref(cfn, fit.id, cget(i, 'at') or { start = { line = cline, char = 0 },
                            ['end'] = { line = cline, char = 0 } }, guess)
                    end
                    n = n + 1
                    progress = true
                end
            end
        end
        if not progress then break end
    end
    return n
end

-- ★ A MEMBER CALL THROUGH A BASIS TABLE (CART-2158): algebra/derive.lua's `B.eq(x, y)`, B filled by
-- `D.apply_to(M, which)` — `for _, k in ipairs(ALLOWED) do rawset(B, k, M[k]) end` — so B.eq is apply_to's argument's
-- eq. The extractor records the basis on the function that fills it (n.basis: B's binder key, the parameter index, the
-- names) and, per call, what each identifier argument holds where that is a module (c.aval: a module file, a producing
-- call's callee range, or a parameter of the function that declares it). Here every call site of the filling function
-- must agree on the module its argument holds — a parameter is substituted at its function's callers, depth-bounded —
-- and a site that classifies to no module, or a disagreement, means no claim at all (the installer's rule: a table
-- filled from two modules is neither's). Then `B.x` (its receiver root's binder is B's, x one of the names) is the
-- module file's UNIQUE def of x: fills an unresolved call or corrects a name-join guess, never a binding's link.
-- ALWAYS HEDGED (~), as the installer's links are: the claim rests on the call sites the graph SEES being all of them,
-- and a filler handed on as a value runs where no call names it (`pcall(require('x').apply_to, A)` records its first
-- argument as an expression; `local f = D.apply_to` records nothing). A member the module gains from another file (the
-- algebra's installed parts) is no fit and stays.
function M._resolve_basis(cv, node_index, exact, tail, addref)
    local cget, cset = cv.get, cv.set
    local fills = {}
    for id, nd in pairs(node_index or {}) do if nd.basis then fills[#fills + 1] = id end end
    if #fills == 0 then return 0 end
    table.sort(fills)
    local L = M._loader_ctx(cv, node_index, exact, tail)
    local fnat = {} -- (file .. row -> the function defined there: a parameter's owner)
    for id, nd in pairs(node_index) do
        local row = type(id) == 'string' and id:match('@(%d+)$')
        if nd.file and row and (nd.kind == 'function' or nd.kind == 'method') then
            local k = nd.file .. '\31' .. row
            fnat[k] = (fnat[k] == nil or fnat[k] == id) and id or false
        end
    end
    local into = {} -- (function id -> the calls linked to it)
    for i = 1, cv.n do
        local to = cget(i, 'to')
        if to then local l = into[to]; if not l then l = {}; into[to] = l end; l[#l + 1] = i end
    end
    -- (the module call i's argument k holds | nil)
    local function argmod(i, k, depth, seen)
        local av = cget(i, 'aval')
        local v = type(av) == 'table' and av[k]
        if not v or depth > 4 then return nil end
        local tag, rest = v:sub(1, 1), v:sub(3)
        if tag == 'f' then return rest end
        if tag == 'c' then return L.modof_call(cget(i, 'file'), rest, 0, {}) end
        -- (a parameter of the function that declares it — the caller's own, or one around a closure it sits in — every
        -- caller of THAT function must agree)
        local pk, prow = rest:match('^(%d+):(%d+)$')
        local fid = prow and fnat[cget(i, 'file') .. '\31' .. prow]
        if not fid or seen[fid] then return nil end
        seen[fid] = true
        local sites = into[fid] or {}
        if #sites == 0 then return nil end
        local mod
        for _, j in ipairs(sites) do
            local m = argmod(j, tonumber(pk), depth + 1, seen)
            if not m or (mod and m ~= mod) then return nil end
            mod = m
        end
        return mod
    end
    local n = 0
    for _, fid in ipairs(fills) do
        local nd = node_index[fid]
        local b = nd.basis
        local sites = into[fid] or {}
        local mod
        for _, i in ipairs(sites) do
            local m = argmod(i, b.p, 0, {})
            if not m or (mod and m ~= mod) then mod = nil; break end
            mod = m
        end
        if mod and b.key then
            local names = {}
            for _, k in ipairs(b.keys or {}) do names[k] = true end
            for i = 1, cv.n do
                local member = cget(i, 'callee')
                local full = cget(i, 'full')
                if cget(i, 'file') == nd.file and names[member] and cget(i, 'crk') == b.key
                    and (full == b.var .. '.' .. member or full == b.var .. ':' .. member) then
                    local cto = cget(i, 'to')
                    if not cto or cget(i, 'inferred') then
                        local fit, dup = fit_in_file(tail, exact, member, mod)
                        if fit and not dup and fit.id ~= cto then
                            cset(i, 'to', fit.id)
                            cset(i, 'inferred', true)
                            cset(i, 'refused', nil)
                            cset(i, 'ext', nil)
                            cset(i, 'prov', nil)
                            local cfn = cget(i, 'fn')
                            if cfn then
                                local cline = cget(i, 'line')
                                addref(cfn, fit.id, cget(i, 'at') or { start = { line = cline, char = 0 },
                                    ['end'] = { line = cline, char = 0 } }, true)
                            end
                            n = n + 1
                        end
                    end
                end
            end
        end
    end
    return n
end

-- MULTI-LEVEL CHAIN TYPE ([[cartograph-zig-arc]]): a chained call
-- `root.Type.method()` names its method in the PascalCase segment right before
-- it (c.chainty — a TYPE namespace, e.g. `link.File.open` → File). ADDITIVE and
-- unresolved-only: same-file chains already resolve via the bare-tail path, so
-- this only fills chains the tail LEFT UNRESOLVED (cross-file: bare `open` is
-- ambiguous, but `File.open` is unique). Sound — the type is explicit in the
-- source, keyed exact, and filled only on a UNIQUE fit (else left refused,
-- honest). Instance chains (`l.field.method`, lowercase penult) carry no
-- chainty → untouched (they need struct field-type inference, a separate arc).
local function resolve_chain_type(cv, exact, addref, node_index)
    local cget, cset = cv.get, cv.set
    local n = 0
    for i = 1, cv.n do
        local cchainty, ccallee = cget(i, 'chainty'), cget(i, 'callee')
        if not cget(i, 'to') and cchainty and ccallee then
            local key = cchainty .. '.' .. ccallee
            local fit, dup = nil, false
            for _, nd in ipairs(exact[key] or {}) do
                if nd.kind == 'function' or nd.kind == 'method' then
                    if fit and fit.id ~= nd.id then dup = true else fit = nd end
                end
            end
            if fit and not dup then
                cset(i, 'to', fit.id)
                cset(i, 'inferred', true)
                cset(i, 'refused', nil)
                local cfn = cget(i, 'fn')
                if cfn then
                    local cline = cget(i, 'line')
                    addref(cfn, fit.id, cget(i, 'at')
                        or { start = { line = cline, char = 0 },
                            ['end'] = { line = cline, char = 0 } }, true)
                end
                n = n + 1
            end
        end
    end
    return n
end

-- Std-alias DISPOSITION ([[cartograph-stdlib-profile]] bucket A): a call whose
-- ROOT name is bound to the standard library in its file (`const assert =
-- std.debug.assert; assert()` / `const mem = std.mem; mem.eql()`) is a stdlib
-- call — the const binding is authoritative and shadows any project def of the
-- same leaf. Sets c.ext = std-alias AND reconstructs the CANONICAL symbol into
-- c.stdpath (the mint pass turns that into a real resolution). Relabels an
-- UNRESOLVED call (c.to == nil, whether a bare no-def OR a refused-with-cands
-- name collision). Runs LAST so it only speaks for what every resolver left
-- unresolved. Self-evidencing: needs no active profile and no curated free-set
-- (the soundness gap that reverted the profile's type-precise free-match face).
local function resolve_std_alias(cv, stdaliases)
    if not stdaliases or not next(stdaliases) then return 0 end
    local cget, cset = cv.get, cv.set
    local n = 0
    for i = 1, cv.n do
        if not cget(i, 'to') then
            local cfile, ccallee = cget(i, 'file'), cget(i, 'callee')
            local paths = stdaliases[cfile]
            -- bare call: recv is nil, the name is the callee; receiver call:
            -- the chain root is the receiver (recv = single-id `mem.eql`,
            -- recvroot = deep chain `std.mem.eql` → "std"). Either way key the
            -- ROOT (never the member) — `x.assert()` where x is a project alias
            -- must NOT fire just because `assert` is elsewhere std-bound.
            local crecv, crecvroot = cget(i, 'recv'), cget(i, 'recvroot')
            local root = crecv or crecvroot or ccallee
            local base = paths and root and paths[root]
            if base then
                cset(i, 'refused', nil)
                cset(i, 'ext', EXT.stdalias)
                -- CANONICAL symbol: alias-path(root) ++ (receiver-chain minus
                -- root) ++ "." ++ callee. A bare call (no receiver) IS the
                -- aliased callable → the base path itself.
                local crecvpath = cget(i, 'recvpath')
                if crecvpath and crecvpath:sub(1, #root) == root then
                    cset(i, 'stdpath', base .. crecvpath:sub(#root + 1) .. '.' .. ccallee)
                elseif crecv then
                    cset(i, 'stdpath', base .. '.' .. ccallee)
                else
                    cset(i, 'stdpath', base)
                end
                n = n + 1
            end
        end
    end
    return n
end

-- MINT the stdlib RESOLUTION face ([[cartograph-stdlib-profile]]): turn the
-- std-alias disposition (c.stdpath) into a real RESOLUTION — one synthetic
-- EXTERNAL node per canonical std symbol, the call resolved to it and its ref
-- edge stamped the `stdlib` tier ([[cartograph-tier]]) so census/LSP treat it as
-- resolved-but-external (go-to-def / hover target a real node; no local def =
-- honest frontier). GLOBAL + IDEMPOTENT: runs once on the assembled graph
-- (post-merge / post-idpass) and again on relink, reusing minted nodes/edges
-- keyed by the canonical path — so re-runs and inline-vs-parallel agree (the
-- node id is a deterministic function of the symbol). Never touches a call that
-- already resolved to a project def (guarded by `not c.to`, which stdpath calls
-- are by construction).
-- generic external-node minting CORE, shared by the zig std-alias face and the
-- L2 profile face. `pathfor(cget, i)` returns call i's canonical external symbol
-- (or nil to skip); scheme/file namespace the minted nodes so distinct sources
-- (zig-std vs ruby-rails vs …) never collide. GLOBAL + IDEMPOTENT (reuses nodes/
-- edges keyed by path), guarded by `not c.to` (never clobbers a project def).
local function mint_nodes(data, node_index, scheme, file, pathfor)
    -- INDEX-FORM over the columnar store when the parent holds one, else records
    -- (the record-fold PEAK path — relink runs fully columnar with no records)
    local cv = require('cartograph.callview').of(data)
    local cget, cset = cv.get, cv.set
    -- reuse existing minted nodes (idempotent re-run) keyed by canonical path
    local bypath = {}
    for _, nd in ipairs(data.nodes) do
        if nd.external and nd.file == file then bypath[nd.name] = nd end
    end
    -- existing stdlib ref edges: from\31to → edge (dedup + append occurrences)
    local refkey = {}
    for _, e in ipairs(data.edges) do
        if e.kind == 'ref' and e.stdlib then refkey[e.from .. '\31' .. e.to] = e end
    end
    local resolved, minted = 0, 0
    for i = 1, cv.n do
        -- ★ `pathfor` MAY ALSO NAME THE RETURN TYPE. A profile distilled from
        -- declarations knows that `sinon.stub()` yields a `SinonStub`, and
        -- `resolve_returns` — a fixpoint that has shipped unfed on JS — follows
        -- exactly that field. Carrying it costs one value; discarding it left the
        -- bottom of every JS return chain missing (CART-0800).
        -- ⚠⚠ NOT `local path, pret = (not cget(i,'to')) and pathfor(...)`. An
        -- and/or chain ADJUSTS A CALL TO ONE VALUE, so `pret` was silently nil on
        -- every mint and the return type never arrived. cartograph's own
        -- `truncation` lint caught it — the rule exists because this cost three
        -- real bugs in one day — and it caught it in the commit that was about to
        -- report the missing types as a property of the DATA.
        local path, pret
        -- read the disposition BEFORE the mint clears it: a record may say the
        -- resolution it authorises is INFERRED rather than lexical (CART-0806)
        local e0 = cget(i, 'ext')
        if not cget(i, 'to') then path, pret = pathfor(cget, i) end
        if path then
            local nd = bypath[path]
            if not nd then
                nd = { id = scheme .. path, name = path, ret = pret,
                    kind = 'external', file = file, external = true, order = -1,
                    range = { start = { line = 0, char = 0 },
                        ['end'] = { line = 0, char = 0 } } }
                data.nodes[#data.nodes + 1] = nd
                bypath[path] = nd
                if node_index then node_index[nd.id] = nd end
                minted = minted + 1
            end
            if pret and not nd.ret then nd.ret = pret end
            cset(i, 'to', nd.id)
            cset(i, 'ext', nil)
            cset(i, 'refused', nil)
            cset(i, 'prov', 'stdlib') -- the by_prov axis: minted external resolution
            if type(e0) == 'table' and e0.inferred then
                -- the TYPE-INFERRED tier: the member is certain, the receiver is
                -- a hedge, and the honesty ladder should say so
                cset(i, 'inferred', true)
                cset(i, 'tinf', true)
            end
            resolved = resolved + 1
            local cfn = cget(i, 'fn')
            if cfn then
                local k = cfn .. '\31' .. nd.id
                local e = refkey[k]
                if not e then
                    e = { from = cfn, to = nd.id, kind = 'ref', at = {}, stdlib = true }
                    refkey[k] = e
                    data.edges[#data.edges + 1] = e
                end
                local cline = cget(i, 'line')
                e.at[#e.at + 1] = cget(i, 'at') or { start = { line = cline, char = 0 },
                    ['end'] = { line = cline, char = 0 } }
            end
        end
    end
    return resolved, minted
end
local STD_FILE = 'zig-std'          -- synthetic file of a minted std node
local STD_SCHEME = 'zig-std::'      -- deterministic id prefix (symbol-keyed)
local function mint_std_nodes(data, node_index)
    return mint_nodes(data, node_index, STD_SCHEME, STD_FILE,
        function (cget, i) return cget(i, 'stdpath') end)
end
M.mint_std_nodes = mint_std_nodes

-- PROFILE resolution face ([[cartograph-stdlib-profile]]): promote the L2 profile
-- DISPOSITION (c.ext why='stdlib', set by prof_ext at the no-def fallback) into a
-- real resolution — mint one `<runtime>::<callee>` external node per framework
-- method, resolved at the `stdlib` tier so LSP def/hover target a node. OPT-IN per
-- profile (`profile.mint`) so a disposition-only profile (lua-factorio) stays gate-
-- neutral. The disposition already language-scoped the calls (prof_ext fires only
-- for profile.lang files) and left c.to nil, so this never shadows a project def.
--- ★ THE PROFILE PORT RULE, ONE COPY (CART-1160 step 9): which canonical profile symbol a disposed call names. The
--- in-graph mint below and the FEDERATED linkage (cartograph.federation, a profile mounted as its own band) both ask
--- this function — two copies of the port semantics would be the drift CART-1153 removed.
--- -> fn(cget, i) -> path, ret | nil
local function profile_port(profile)
    local canon = profile.canon or {}
    -- a profile MAY supply its own receiver-aware mapper (factorio: a
    -- `<global>.<method>` call → the documented `Class::method`, read from c.full);
    -- when present it OWNS the mint decision. Otherwise the default member-canon
    -- path applies (ruby: dispatch-by-member-name → canonical `Owner#member`).
    local mint_path = profile.mint_path
    return function (cget, i)
            local e = cget(i, 'ext')
            if type(e) ~= 'table' then return nil end
            local callee = cget(i, 'callee')
            if not callee then return nil end
            -- the whole record, not just `why`: a disposition may carry HOW it
            -- was reached (CART-0806's unique-owner rung), and a profile that
            -- ignores the extra argument is unaffected
            if mint_path then return mint_path(callee, cget(i, 'full'), e.why, e) end
            -- prof_ext disposition (no-def framework method the profile covers):
            -- OWNER-PRECISE canonical `Owner#member` path, else the bare name.
            if e.why == 'stdlib' then return canon[callee] or callee end
            -- stdlib_names VOCAB: a DECLARED framework name (base ruby + rails pack —
            -- e.g. the primary AR verbs find/where/save/create dispatched to vocab
            -- before prof_ext). Mint it too, but ONLY when the profile knows its owner
            -- (canon) — so generic domain-name vocab (name/id/value) that isn't a
            -- curated profile method stays unminted, not over-claimed at the tier.
            if e.why == 'vocab' and canon[callee] then return canon[callee] end
            return nil
        end
end
M.profile_port = profile_port

local function mint_profile_nodes(data, node_index, profile)
    return mint_nodes(data, node_index, profile.runtime .. '::', profile.runtime, profile_port(profile))
end
M.mint_profile_nodes = mint_profile_nodes

-- INSTANCE-CHAIN FIELD TYPING ([[cartograph-zig-arc]]): an instance chain
-- `root.field.method()` resolves when the root's TYPE is known (c.chainroot, a
-- param type from extraction) AND that type's FIELD has a keyable type
-- (data.fieldtypes). FILE-BOUND, not bare-name: the field's type name is bound
-- to a specific FILE — (A) an @import alias in the field-declaring file (`strtab:
-- StringTable` where `const StringTable = @import("../StringTable.zig")` → that
-- file), else (B) a same-file local `const T = struct` (the type has a method in
-- the field's own file) — and the method is resolved as the UNIQUE fn/method IN
-- THAT FILE. Bare-name exact[ftype.method] is UNSOUND: same-named types collide
-- across subsystems (measured 25% wrong — MachO's StringTable is `link/`, not the
-- unrelated mingw one). Binding to a file (resolve_module_alias's posture) kills
-- that. ADDITIVE, unresolved-only. The bulk of instance chains stay unresolved —
-- their root is a local (needs local type inference) or the field is a generic/
-- builtin (needs generics modelling).
local function resolve_field_chain(cv, fieldtypes, edges, exact, tail, addref, node_index)
    if not (fieldtypes and fieldtypes[1]) then return 0 end
    -- field map: typename -> field -> {ftype, file} (cross-file conflict on one
    -- typename.field → false = ambiguous → skip)
    local fm = {}
    for _, f in ipairs(fieldtypes) do
        local t = fm[f.typename]; if not t then t = {}; fm[f.typename] = t end
        if t[f.field] == nil then t[f.field] = { ftype = f.ftype, file = f.file }
        elseif t[f.field] and t[f.field].ftype ~= f.ftype then t[f.field] = false end
    end
    -- import alias map: file -> alias -> target file (the @import binding)
    local amap = {}
    for _, e in ipairs(edges or {}) do
        if e.kind == 'import' and e.bind and e.from and e.to then
            amap[e.from] = amap[e.from] or {}; amap[e.from][e.bind] = e.to
        end
    end
    -- typefiles: type name -> set of files defining a method of it (`T.m` keys),
    -- for the same-file-local binding
    local typefiles = {}
    for key, nds in pairs(exact) do
        local ty = key:match('^([%w_]+)%.[%w_]+$')
        if ty then
            for _, nd in ipairs(nds) do
                if nd.kind == 'function' or nd.kind == 'method' then
                    typefiles[ty] = typefiles[ty] or {}; typefiles[ty][nd.file] = true
                end
            end
        end
    end
    local cget, cset = cv.get, cv.set
    local n = 0
    for i = 1, cv.n do
        local cchainroot, cchainfield, ccallee =
            cget(i, 'chainroot'), cget(i, 'chainfield'), cget(i, 'callee')
        if not cget(i, 'to') and cchainroot and cchainfield and ccallee then
            local byfield = fm[cchainroot]
            local fe = byfield and byfield[cchainfield]
            if fe then -- (false = ambiguous → skip)
                -- bind the field's TYPE to a file, then resolve the method there
                local tfile = amap[fe.file] and amap[fe.file][fe.ftype] -- (A) @import
                if not tfile and typefiles[fe.ftype] and typefiles[fe.ftype][fe.file] then
                    tfile = fe.file -- (B) same-file local type
                end
                if tfile then
                    local fit, dup = fit_in_file(tail, exact, ccallee, tfile)
                    if fit and not dup then
                        cset(i, 'to', fit.id)
                        cset(i, 'inferred', true)
                        cset(i, 'refused', nil)
                        local cfn = cget(i, 'fn')
                        if cfn then
                            local cline = cget(i, 'line')
                            addref(cfn, fit.id, cget(i, 'at')
                                or { start = { line = cline, char = 0 },
                                    ['end'] = { line = cline, char = 0 } }, true)
                        end
                        n = n + 1
                    end
                end
            end
        end
    end
    return n
end

-- REASSIGNMENT-OVERRIDE (value-flow resolution, [[cartograph-linker]] /
-- [[graph-vm-type-resolution]]): a table slot `Owner.field` written by SEVERAL
-- unconditional top-level defs is, at runtime, the LAST write in load order —
-- the monkey-patch idiom `function T:m() … end; T.m = function(self) … end` calls
-- the reassignment, not the colon-def. A call name-matched to a NON-last def of
-- such a slot is REDIRECTED to the last (value-flow beats the separator/first-def
-- name-match, generalizing v55's binding-beats-name-match). SOUND-GATED on
-- node.top: fires ONLY when every participating def is an unconditional load-order
-- sibling. A branch-selected slot (`if nLog then function kit:Debug … else … end`,
-- the measured-dominant real case) has NO load-order winner and is left exactly as
-- name-matched — no false redirect. Slot unifies `:`/`.` (T:m and T.m are one slot).
-- Same-file only (the winner is keyed by file): a cross-file "override" is not a
-- load-order fact. The redirect is marked inferred (~) — it is an inference.
local function resolve_reassign(cv, node_index, addref)
    local function slot_of(name)
        local owner, _, field = name:match('^(.+)([:.])([%w_]+)$')
        return owner and (owner .. '.' .. field) or nil
    end
    -- bucket top-level fn/method defs by (file, slot); a bucket with >=2 defs has
    -- a winner = the max-order (last-in-load) def.
    local byslot = {}
    for _, nd in pairs(node_index) do
        if nd.top and (nd.kind == 'function' or nd.kind == 'method') then
            local slot = slot_of(nd.name)
            if slot then
                local k = (nd.file or '?') .. '\31' .. slot
                byslot[k] = byslot[k] or {}
                byslot[k][#byslot[k] + 1] = nd
            end
        end
    end
    local winner = {}
    for k, defs in pairs(byslot) do
        if #defs >= 2 then
            local last = defs[1]
            for i = 2, #defs do
                if (defs[i].order or 0) > (last.order or 0) then last = defs[i] end
            end
            winner[k] = last
        end
    end
    if not next(winner) then return 0 end
    local cget, cset = cv.get, cv.set
    local n = 0
    for i = 1, cv.n do
        local cto = cget(i, 'to')
        local tn = cto and node_index[cto]
        if tn and tn.top and (tn.kind == 'function' or tn.kind == 'method') then
            local slot = slot_of(tn.name)
            local w = slot and winner[(tn.file or '?') .. '\31' .. slot]
            if w and w.id ~= cto then
                cset(i, 'to', w.id)
                cset(i, 'inferred', true)
                local cfn = cget(i, 'fn')
                if cfn then
                    local cline = cget(i, 'line')
                    addref(cfn, w.id, cget(i, 'at')
                        or { start = { line = cline, char = 0 },
                            ['end'] = { line = cline, char = 0 } }, true)
                end
                n = n + 1
            end
        end
    end
    return n
end

-- STRING-KEYED REGISTRY (the linker kind; the read-dual of `reg` edges,
-- [[cartograph-linker]] stage 3). A retrieval keyed by a string literal resolves
-- to the value REGISTERED under that key, WITHIN the same sharing scope — a WoW
-- addon bundles its own library copies, so LibStub("AceAddon-3.0") in addon A
-- binds to A's OWN AceAddon (same .toc scope); a key with no in-scope registration
-- stays unresolved (the honest external boundary, and it never mints the
-- cross-addon edge the .toc scoping killed). Keys arrive as folded literals
-- (const-fold, v50). Register: `local L = <recv>:NewLibrary("X")` /
-- `:NewModule("Y")` / `:NewAddon("Z")` → the bound local (the registered table).
-- Retrieve: LibStub("X") (fn-call form) + :GetLibrary/:GetModule/:GetAddon("X").
-- Emits a ref edge to the registered table + records `c.registry` (inferred ~);
-- does NOT set c.to (the target is a table, not a call target). INERT on any
-- corpus without these idioms (non-WoW) → no gate recalibration there.
local REG_REGISTER = { NewLibrary = 'lib', NewModule = 'module', NewAddon = 'addon' }
local REG_RETRIEVE = { GetLibrary = 'lib', GetModule = 'module', GetAddon = 'addon' }
local function resolve_registry(cv, node_index, addref, scope_of, consts, exact)
    local cget, cset = cv.get, cv.set
    -- class-owner set: a name that owns a method (`X:m`/`X.m` in exact). A register
    -- line `local Lib, oldminor = :NewLibrary(...)` gives BOTH vars start.char 0 (the
    -- extraction attributes them to the statement, not the identifier), so the
    -- leftmost-by-char tiebreak below is a coin-flip decided by unstable pairs() order
    -- — the returned-minor could win, so LibStub("AceConsole-3.0") resolved to
    -- `oldminor` not `AceConsole`. Prefer the var that is a CLASS (the registered lib
    -- OWNS methods; oldminor owns nothing) — sound + deterministic.
    local is_class = {}
    for name in pairs(exact or {}) do
        local owner = name:match('^([%w_]+)[:.]')
        if owner then is_class[owner] = true end
    end
    -- the key as a STRING: a folded literal (k='lit', warm/relink argv) OR a
    -- k='local' whose name resolves to a same-file scalar-string const (the
    -- INITIAL extract runs before const-fold's post-pass, so fold the key here
    -- from the same const index — `consts` is nil on relink where argv is folded).
    -- Index-form: (call index ci, argv slot j) instead of the element table.
    local function keyof(ci, j, file)
        if j > cv.argn(ci) then return nil end
        local ak = cv.aget(ci, j, 'k')
        if ak == 'lit' then return cv.aget(ci, j, 'v') end
        if ak == 'local' then
            local aname = cv.aget(ci, j, 'name')
            if aname and consts and consts[file] then
                local v = consts[file][aname]
                return type(v) == 'string' and v or nil
            end
        end
    end
    -- the local a register call's result binds to = the registered table, found
    -- by (file, line): `local L = recv:NewLibrary("X")` puts L on the call's line
    local varAt
    local index, n = {}, 0
    for i = 1, cv.n do
        local cfile = cget(i, 'file')
        local kind = cget(i, 'method') and REG_REGISTER[cget(i, 'callee')]
        local key = kind and keyof(i, 2, cfile)
        if key then
            if not varAt then
                varAt = {}
                for _, nd in pairs(node_index) do
                    if nd.kind == 'var' and nd.file and nd.range then
                        -- the primary binding of the register line. Prefer a CLASS-
                        -- owner (the lib table owns methods; a sibling `oldminor`
                        -- owns nothing), then the leftmost by start.char. Fixes the
                        -- char-0 tie where the returned-minor could win the toss.
                        local vk = nd.file .. '\0' .. atr.sl(nd.range)
                        local cur = varAt[vk]
                        local ndc, curc = is_class[nd.name], cur and is_class[cur.name]
                        if not cur or (ndc and not curc)
                            or (ndc == curc and atr.sc(nd.range) < atr.sc(cur.range)) then
                            varAt[vk] = nd
                        end
                    end
                end
            end
            local def = varAt[cfile .. '\0' .. cget(i, 'line')]
            if def then
                index[(scope_of(cfile) or '') .. '\0' .. kind .. '\0' .. key] = def
            end
        end
    end
    if not next(index) then return 0 end
    -- a retrieval RESOLVES TO the LibStub/Get* function as a normal call target;
    -- the registry link is about what it RETURNS (the registered table), so it
    -- rides ALONGSIDE c.to (additive ref edge + c.registry marker), not instead.
    for i = 1, cv.n do
        if not cget(i, 'registry') then
            local cfile, ccallee = cget(i, 'file'), cget(i, 'callee')
            local kind, key
            if cget(i, 'method') and REG_RETRIEVE[ccallee] then
                kind, key = REG_RETRIEVE[ccallee], keyof(i, 2, cfile)
            elseif ccallee == 'LibStub' and not cget(i, 'method') then
                kind, key = 'lib', keyof(i, 1, cfile)
            end
            local def = kind and key
                and index[(scope_of(cfile) or '') .. '\0' .. kind .. '\0' .. key]
            -- the resolution FACT (c.registry) is recorded even at top level
            -- (c.fn nil — the common `local X = LibStub("Y")` module form); the
            -- navigable ref edge rides only when there's an enclosing fn `from`
            local cfn = cget(i, 'fn')
            if def and def.id ~= cfn then
                local cat = cget(i, 'at')
                if cfn and cat then addref(cfn, def.id, cat, true) end
                cset(i, 'registry', def.id)
                n = n + 1
            end
        end
    end
    return n
end

-- V1: SOUND self:member resolution ([[cartograph-linker]] receiver-typing).
-- `self` is param-0 of a colon-method; its type is the JOIN of receiver types
-- over the method's RESOLVED call sites (backward flow) — NOT the lexical owner,
-- which the census showed is ~89% wrong (handler-self = an API frame; mixin-self
-- = a derived instance). Once self's class C is DETERMINED (all call sites agree
-- on one class), self:member resolves in C's own defs + extends chain. The
-- soundness gate: any untypeable call site POISONS the method to hedge, and a
-- receiver that is `self` inherits the ENCLOSING method's class — so a resolution
-- happens only when every path types self to a single class; otherwise the call
-- is left unresolved (never a lexical guess). Bounded fixpoint: typing a method
-- propagates to the methods it reaches via self:. Marked inferred (~) — a derived
-- resolution (known limit: a local shadowing a class NAME could mis-seed; the ~
-- tier is honest about it). Lua-shaped (self as an explicit param-0).
--- THE SELF-TYPE MAP (`selft`) IS GLOBAL EVIDENCE, and `seed` is how a PARTIAL call
--- set borrows the whole-graph version of it ([[cartograph-merging-strategies]], the
--- calls half). Two of this pass's conditions read ABSENCE as positive evidence, so
--- both misfire when call sites are merely not resident:
---   · selft[mid] == false (POISONED — called somewhere with an untypeable receiver)
---     gates V1/V2. Fewer resident calls means less poison, so MORE self-typing.
---   · selft[cfn] == nil (UNTOUCHED — no in-corpus call site at all, hence framework-
---     invoked) gates the V3 lexical tier. Fewer resident calls means more ids look
---     untouched, so MORE lexical typing.
--- Both err toward over-claiming, and ANTI-monotonically: the less you materialize the
--- more you assert. Measured on rust — 4 calls resolved at ~ that a full graph refuses.
--- `seed` (nil on every whole-graph path, so extract and relink are unchanged) starts
--- the map from a full graph's outcome, making the pass behave as if it had seen every
--- call site. M._selft exposes the computed map so it can be captured and carried.
local function resolve_self(cv, node_index, extends, exact, addref, seed, scope_of)
    local cget, cset = cv.get, cv.set
    -- class-name set: any table T that owns a method (`T:x` / `T.x` in exact)
    local is_class = {}
    for name in pairs(exact) do
        local owner = name:match('^([%w_]+)[:.]')
        if owner then is_class[owner] = true end
    end
    if not next(is_class) then return 0 end
    local super = build_super(extends)
    local selft = {}    -- method-id -> { [class]=true } accumulator, or false=poisoned
    -- borrow a whole-graph outcome when one was carried in (COPIED, so the seed stays
    -- reusable across materializations and this run cannot mutate a shared artifact)
    for mid, v in pairs(seed or {}) do
        if v == false then selft[mid] = false
        else
            local s = {}
            for c in pairs(v) do s[c] = true end
            selft[mid] = s
        end
    end
    local function addtype(mid, C)
        if selft[mid] == false then return end
        selft[mid] = selft[mid] or {}
        selft[mid][C] = true
    end
    local function selfclass(mid) -- the SINGLE determined class, or nil (hedge)
        local s = selft[mid]
        if not s then return nil end
        local one
        for c in pairs(s) do if one then return nil else one = c end end
        return one
    end
    local n = 0
    for round = 1, 6 do
        local progress = false
        -- (1) accumulate self-types from resolved method call sites (backward)
        for i = 1, cv.n do
            local cto, cfull = cget(i, 'to'), cget(i, 'full')
            if cto and cfull and node_index[cto] and node_index[cto].kind == 'method' then
                local recv = cfull:match('^([%w_]+)[:.]')
                local cfn = cget(i, 'fn')
                if recv == 'self' then
                    local CE = cfn and selfclass(cfn) -- enclosing method's self
                    if CE then addtype(cto, CE)
                    elseif cfn and selft[cfn] == false then selft[cto] = false end
                elseif recv and is_class[recv] then
                    addtype(cto, recv)            -- literal class receiver
                elseif recv then
                    selft[cto] = false            -- untypeable receiver → hedge
                end
            end
        end
        -- (2) resolve self:member calls whose enclosing method is typed to one class
        for i = 1, cv.n do
            local cfull, cfn = cget(i, 'full'), cget(i, 'fn')
            if not cget(i, 'to') and cfull and cfn then
                local member = cfull:match('^self[:.]([%w_]+)$')
                local C = member and selfclass(cfn)
                if C then
                    -- scope-aware: a vendored library is duplicated per addon (CART-0241)
                    local fit = chain_lookup(super, exact, C, member,
                        elang_for(cget(i, 'file')), cget(i, 'file'), scope_of)
                    if fit then
                        cset(i, 'to', fit.id); cset(i, 'inferred', true); cset(i, 'refused', nil)
                        local cline = cget(i, 'line')
                        addref(cfn, fit.id, cget(i, 'at')
                            or { start = { line = cline, char = 0 },
                                 ['end'] = { line = cline, char = 0 } }, true)
                        n = n + 1; progress = true
                    end
                end
            end
        end
        if not progress and round > 1 then break end
    end
    -- V3: FRAMEWORK-INVOKED methods have NO in-corpus call site, so the backward-
    -- flow fixpoint above left them untyped. Type self LEXICALLY for a colon-method
    -- `M:foo` whose owner M is a GENUINE OBJECT (owns >=2 colon-methods): the OO/
    -- framework contract invokes M:foo with M as self (Ace3 :NewModule modules,
    -- widget mixins, event handlers). Chain-walked so a member inherited from a
    -- mixin/base resolves; unique-hit only; inferred (~). This is NOT the naive
    -- ~89%-wrong lexical guess — it fires ONLY where call-site typing hedged, gated
    -- to multi-method owners, and the extends chain fixes the mixin misses that
    -- sank the naive form. ([[cartograph-linker]] V3 framework adapters)
    -- colon-method count per FULL DOTTED owner: `Widget.prototype:m` counts for
    -- owner `Widget.prototype`, NOT the first segment `Widget` — the prototype-OOP
    -- idiom (Ace2 widgets: `X.prototype:method`) is a genuine object in its own
    -- right, and truncating the owner made it invisible to the >=2 gate.
    local methodcount = {}
    for name in pairs(exact) do
        local owner = name:match('^(.+):[%w_]+$')
        if owner then methodcount[owner] = (methodcount[owner] or 0) + 1 end
    end
    for i = 1, cv.n do
        -- ONLY methods with NO in-corpus call site (selft untouched = truly
        -- framework-invoked). A POISONED method (selft==false, called with an
        -- untypeable receiver) keeps V1's hedge — lexical self would be unsound
        -- there (the method IS invoked on an unknown receiver, maybe not M).
        local cfull, cfn = cget(i, 'full'), cget(i, 'fn')
        if cfull and cfn and node_index[cfn] and selft[cfn] == nil then
            local member = cfull:match('^self[:.]([%w_]+)$')
            local fn = node_index[cfn]
            -- FULL dotted owner (`Widget.prototype:Refresh` → `Widget.prototype`),
            -- so self is typed to the prototype and self:m resolves in ITS members.
            local owner = member and fn.name and fn.name:match('^(.+)[:.][%w_]+$')
            if owner and (methodcount[owner] or 0) >= 2 then
                local fit = chain_lookup(super, exact, owner, member,
                    elang_for(cget(i, 'file')), cget(i, 'file'), scope_of)
                -- FILL an unresolved call, OR OVERRIDE a FOREIGN promiscuous match:
                -- the main resolve()'s member-name tail-match resolves `self:m` to an
                -- UNRELATED same-named method when the owner truncated (all
                -- `Waterfall*.prototype:SetText` landed on `FuBarPlugin:SetText`).
                -- self IS `owner` here (a colon-method of a genuine object), so
                -- owner's own m is definitively the target — receiver-type beats
                -- name-match (generalizing v55/v56 to self-typing). MEASURED: the
                -- override fires 0× on non-dotted owners (all already correct), so
                -- it can't regress the correct self:member resolutions.
                local cto = cget(i, 'to')
                if fit and fit.id ~= cto then
                    local cur = cto and node_index[cto]
                    local curowner = cur and cur.name and cur.name:match('^(.+)[:.][%w_]+$')
                    if not cto or (curowner ~= nil and curowner ~= owner) then
                        cset(i, 'to', fit.id); cset(i, 'inferred', true); cset(i, 'refused', nil)
                        local cline = cget(i, 'line')
                        addref(cfn, fit.id, cget(i, 'at')
                            or { start = { line = cline, char = 0 },
                                 ['end'] = { line = cline, char = 0 } }, true)
                        n = n + 1
                    end
                end
            end
        end
    end
    -- B3: JS/TS `this.member()` typing (pivot B3, [[cartograph-jsts-pivot]]). `this`
    -- inside a class method IS the instance; type it LEXICALLY to the enclosing
    -- class (from the method's `C.member` key, B1) and resolve member through C's
    -- extends chain (B2). Separate from the lua self machinery above: `this` is
    -- never param-0 and JS methods called on instances get V1-poisoned, so this
    -- block does NOT consult selft — it's an independent lexical pass. ~-tier
    -- (honest: JS `this` can be rebound by detach/bind/arrow, and virtual dispatch
    -- can pick a subclass override — chain_lookup returns the lexically-visible
    -- definition, unique-or-hedge). Gated to a GENUINE object (owner owns >=2 dot-
    -- methods) so a bare data-holder object doesn't seed a guess; JS/TS only.
    local dotcount = {}
    for name in pairs(exact) do
        local owner = name:match('^(.+)%.[%w_]+$')
        if owner then dotcount[owner] = (dotcount[owner] or 0) + 1 end
    end
    -- what class does `this` refer to at a call whose enclosing fn is `fnid`?
    -- `this` in an ARROW is inherited lexically → walk up through arrows; `this`
    -- in a REGULAR function is REBOUND at call time → stop (dynamic, don't type).
    -- The establishing fn is the nearest class MEMBER (a method or field-arrow,
    -- keyed `C.member` with C a genuine object owning >=2 methods) reached without
    -- crossing a regular-function boundary. This is the function()/()=>{} `this`
    -- semantics, made sound: `class C{ m(){ f(()=>this.x()) } }` types (arrow),
    -- `class C{ m(){ function g(){ this.x() } } }` does NOT (g rebinds this).
    local this_parent = build_parent_fn(node_index)
    local function this_owner(fnid)
        local cur = node_index[fnid]
        while cur do
            local owner = cur.name and cur.name:match('^(.+)%.[%w_]+$')
            if owner and is_class[owner] and (dotcount[owner] or 0) >= 2 then
                return owner -- a class member (method / field-arrow): this = C
            end
            if not cur.arrow then return nil end -- regular fn / top-level: this rebound
            cur = this_parent[cur.id] -- arrow: inherit this from the enclosing fn
        end
    end
    for i = 1, cv.n do
        local cfull, cfn = cget(i, 'full'), cget(i, 'fn')
        if not cget(i, 'to') and cfull and cfn and node_index[cfn]
            and elang_for(cget(i, 'file')) == 'javascript' then
            local member = cfull:match('^this%.([%w_]+)$')
            local owner = member and this_owner(cfn)
            if owner then
                local fit = chain_lookup(super, exact, owner, member, 'javascript')
                if fit then
                    cset(i, 'to', fit.id); cset(i, 'inferred', true); cset(i, 'refused', nil)
                    local cline = cget(i, 'line')
                    addref(cfn, fit.id, cget(i, 'at')
                        or { start = { line = cline, char = 0 },
                             ['end'] = { line = cline, char = 0 } }, true)
                    n = n + 1
                end
            end
        end
    end
    -- publish the map so a whole-graph run can be CARRIED to a partial one (see the
    -- header). Read-only for consumers; a fresh run overwrites it.
    M._selft = selft
    return n
end

-- V2: locals typed by a constructor ([[cartograph-linker]] receiver-typing).
-- `local obj = C.new(...)` / `obj = make()` etc. → obj:member / obj.member
-- resolves through obj's class's extends chain. Reads per-file ctor binds
-- (data.ctorbinds: file -> { local -> {callee, n} }, collected at extraction).
-- The class is derived two ways:
--   CUT 1 — the `.new`/`:new` CONVENTION: callee `C.new` → class C (C a class).
--   CUT 2 — the constructor's RETURN-CLASS: the callee resolves to a fn whose
--     body setmetatable's a table to C (a setmetatable-extends edge INSIDE the
--     fn's range) → that fn's return-class is C. Bypasses the naming convention
--     (works for `.make`/`.create`/any name, and inline setmetatable). Reuses V0's
--     extends edges + `line`.
-- SINGLE-ASSIGNMENT gated (n ~= 1 dropped — a rebind would change the type).
-- Inferred (~): a reassignment to a non-ctor value escapes the count (cut 3 =
-- reaching-verify the returned value IS the setmetatable'd one → promote ~→proven).
local function resolve_local_ctor(cv, node_index, ctorbinds, smtclasses, extends, exact, addref)
    if not (ctorbinds and next(ctorbinds)) then return 0 end
    local super = build_super(extends)
    local is_class = {}
    for name in pairs(exact) do
        local owner = name:match('^([%w_]+)[:.]')
        if owner then is_class[owner] = true end
    end
    -- CUT 2: return-class per fn NAME = the unique __index class of a setmetatable
    -- inside the fn's range (data.smtclasses: file -> {{class,line}}). A fn whose
    -- body builds one instance-metatable returns that instance. Ambiguous (2+
    -- distinct classes in range) → nil (hedge).
    local retclass = {}
    if smtclasses and next(smtclasses) then
        for _, nd in pairs(node_index or {}) do
            if (nd.kind == 'function' or nd.kind == 'method') and nd.name and nd.range
                and smtclasses[nd.file] then
                local s, en = atr.sl(nd.range), atr.el(nd.range)
                local one, amb
                for _, sm in ipairs(smtclasses[nd.file]) do
                    if sm.line >= s and sm.line <= en then
                        if one and one ~= sm.class then amb = true else one = sm.class end
                    end
                end
                if one and not amb then retclass[nd.name] = one end
            end
        end
    end
    local cget, cset = cv.get, cv.set
    local n = 0
    for i = 1, cv.n do
        local cfull, cfn = cget(i, 'full'), cget(i, 'fn')
        if not cget(i, 'to') and cfull and cfn then
            local cfile = cget(i, 'file')
            local recv, member = cfull:match('^([%w_]+)[:.]([%w_]+)$')
            local fb = recv and recv ~= 'self' and ctorbinds[cfile]
            local b = fb and fb[recv]
            if b and b.n == 1 and b.callee then
                -- CUT 1 (.new convention) then CUT 2 (callee fn's return-class)
                local cls = b.callee:match('^([%w_]+)[.:]new$')
                if not (cls and is_class[cls]) then cls = retclass[b.callee] end
                -- CUT 3 (JS/TS): `const o = new C()` stores the bare class C as
                -- the callee (no `.new`), so the callee IS the class. `new C()`
                -- constructs exactly a C instance → o.member walks C's chain.
                -- elang-gated so lua/php callable-class idioms are untouched.
                if not (cls and is_class[cls]) and is_class[b.callee]
                    and elang_for(cfile) == 'javascript' then cls = b.callee end
                if cls and is_class[cls] then
                    local fit = chain_lookup(super, exact, cls, member, elang_for(cfile))
                    if fit then
                        cset(i, 'to', fit.id); cset(i, 'inferred', true); cset(i, 'refused', nil)
                        local cline = cget(i, 'line')
                        addref(cfn, fit.id, cget(i, 'at')
                            or { start = { line = cline, char = 0 },
                                 ['end'] = { line = cline, char = 0 } }, true)
                        n = n + 1
                    end
                end
            end
        end
    end
    return n
end

-- Ruby R4 — inheritance + mixin ancestor resolution. When R2/R3 keyed a bare
-- (or self) call `C#m` / `C.m` and it MISSED (the method is inherited, not
-- defined on C), walk C's ancestors — superclass chain + include/prepend
-- modules (instance) + extend modules (singleton) — for the nearest UNIQUE
-- definition. Recovers exactly the frontiers R2/R3 honestly declined. HEDGED
-- (~): dynamic dispatch + Ruby's full MRO aren't modeled, this is the nearest
-- static ancestor. `anc` = the edge list {c,p,mode} from ruby_ancestors.
-- ALSO does rescoped-R5 additive ctor-typing: an unresolved `x.foo` whose
-- receiver `x` is `ctorbinds`-typed to C (from `x = C.new`, single-assignment)
-- resolves to C#foo — C's own def, else up C's ancestors. ADDITIVE: only
-- touches calls the file-local heuristic left unresolved (c.recv + not c.to).
local function resolve_ruby_ancestors(cv, anc, exact, addref, node_index, ctorbinds)
    local have_anc = anc and #anc > 0
    if not (have_anc or (ctorbinds and next(ctorbinds))) then return 0 end
    anc = anc or {}
    -- adjacency by mode: inst (p#m), sings (superclass p.m), singe (extend p#m)
    local inst, sings, singe = {}, {}, {}
    local function add(map, k, v) map[k] = map[k] or {}; map[k][#map[k] + 1] = v end
    for _, e in ipairs(anc) do
        if e.mode == 'inst' then add(inst, e.c, e.p)
        elseif e.mode == 'sings' then add(sings, e.c, e.p)
        elseif e.mode == 'singe' then add(singe, e.c, e.p) end
    end
    -- nearest unique def of `member` up an adjacency chain, looking up
    -- `parent .. sep .. member`. BFS (nearest first); >1 distinct at the same
    -- frontier depth → ambiguous, give up (honest).
    local function chase(start, member, adj, sep)
        local seen, frontier = { [start] = true }, { start }
        for _ = 1, SUPER_STEP_LIMIT do
            local nextf, hit = {}, nil
            for _, cur in ipairs(frontier) do
                for _, p in ipairs(adj[cur] or {}) do
                    if not seen[p] then
                        seen[p] = true
                        nextf[#nextf + 1] = p
                        for _, nd in ipairs(exact[p .. sep .. member] or {}) do
                            if elang_for(nd.file) == 'ruby' then
                                if hit and hit.id ~= nd.id then return nil end
                                hit = nd
                            end
                        end
                    end
                end
            end
            if hit then return hit end
            if #nextf == 0 then break end
            frontier = nextf
        end
        return nil
    end
    -- the UNIQUE ruby def at an exact key (C's own def, before chasing up)
    local function uniq(key)
        local hit
        for _, nd in ipairs(exact[key] or {}) do
            if elang_for(nd.file) == 'ruby' then
                if hit and hit.id ~= nd.id then return nil end
                hit = nd
            end
        end
        return hit
    end
    local cget, cset = cv.get, cv.set
    local n = 0
    for i = 1, cv.n do
        local cfn = cget(i, 'fn')
        if not cget(i, 'to') and cfn then
            local fit
            local crecv, ccallee = cget(i, 'recv'), cget(i, 'callee')
            local csuperx, cfull = cget(i, 'superx'), cget(i, 'full')
            if crecv and ctorbinds then
                -- rescoped R5: x.foo where x = C.new (single-assignment) →
                -- C#foo (own), else C's ancestors. Additive (call was unresolved).
                local fb = ctorbinds[cget(i, 'file')]
                local b = fb and fb[crecv]
                if b and b.n == 1 and b.cls and ccallee then
                    fit = uniq(b.cls .. '#' .. ccallee)
                        or chase(b.cls, ccallee, inst, '#')
                end
            elseif csuperx then
                -- `super`: chase the enclosing method's name up the ancestors,
                -- skipping C's own def (chase looks at PARENTS). instance
                -- method → superclass/include chain (p#m); singleton → the
                -- superclass singleton chain (p.m).
                local sx = csuperx
                if sx.sing then fit = chase(sx.cls, sx.member, sings, '.')
                else fit = chase(sx.cls, sx.member, inst, '#') end
            elseif cfull then
                local cls, csep, member = cfull:match('^(%u[%w_]*)([#.])([%w_?!=]+)$')
                if cls and csep == '#' then
                    fit = chase(cls, member, inst, '#')
                elseif cls and csep == '.' then
                    -- superclass singletons (p.m) then extend-modules (m#member)
                    fit = chase(cls, member, sings, '.')
                    if not fit then fit = chase(cls, member, singe, '#') end
                end
            end
            if fit then
                cset(i, 'to', fit.id); cset(i, 'inferred', true); cset(i, 'refused', nil)
                local cline = cget(i, 'line')
                addref(cfn, fit.id, cget(i, 'at')
                    or { start = { line = cline, char = 0 },
                         ['end'] = { line = cline, char = 0 } }, true)
                n = n + 1
            end
        end
    end
    return n
end

-- Return-type rounds (the graph-VM MVP — see the graph-vm design memo).
-- A call whose receiver is ANOTHER call (f().g()) or a local typed only by
-- its initializer's return (`var x = f(); x.g()`) could not be qualified
-- lexically; extract recorded the DETERMINING call site on it (c.rt). Once
-- that call resolves, its target's declared return type (n.ret — the
-- per-method summary) qualifies this one: Ret::method, exact-matched with
-- the same language-fit/ambiguity discipline as resolve_super. Chains
-- settle in ROUNDS — a().b().c() unlocks one link per pass: the
-- types⇄call-graph mutual fixpoint in its smallest form. Round count is
-- returned for the measurement protocol. Shared by extract and relink.
--- the SIGNATURES of the graph's minting profile(s): one profile's table, or — a polyglot root (CART-2108) — a
--- read-through over each minting runtime's (keys are the profile's own spellings, so they do not collide in practice)
function M._minting_sigs(data)
    if not data then return nil end
    local names = {}
    if data.profiles then
        names = require('cartograph.boundary').runtimes(require('cartograph.boundary').from_data(data.profiles))
    elseif data.profile then
        names = { data.profile }
    end
    local list = {}
    for _, rt in ipairs(names) do
        local okp, prof = pcall(_profile_mod.load, rt)
        if okp and prof and prof.mint and prof.sigs then list[#list + 1] = prof.sigs end
    end
    if #list <= 1 then return list[1] end
    return setmetatable({}, { __index = function (_, k)
        for _, t in ipairs(list) do local v = t[k]; if v ~= nil then return v end end
    end })
end

local function resolve_returns(cv, node_index, exact, addref, data)
    local cget, cset = cv.get, cv.set
    -- ★★★ THE CHAIN HAD NO WAY TO REACH THE PROFILE (CART-0808). Every rung below
    -- ends at `exact[ret .. sep .. callee]` — the CORPUS index — so a return type
    -- naming a LIBRARY interface could never continue. Measured on ghost before
    -- this: `sinon.createSandbox` mints with `ret = SinonSandbox`, the surface
    -- declares `SinonSandbox.stub`, and `sandbox.stub(...)` still resolved to
    -- nothing, because `SinonSandbox` is not a node in the corpus and never will
    -- be. 13 of 138 minted nodes carried a ret and not one of them was ever read.
    -- The profile is consulted only AFTER the corpus lookup fails, so a project
    -- type of the same name still wins — the nodef ordering the profile law asks
    -- for, applied to the chain.
    local psigs = M._minting_sigs(data)
    -- ci -> the return type of a call this pass STAGED for the profile mint. The
    -- mint runs after every resolution pass, so a staged call has no `to` yet and
    -- a longer chain (`sinon.stub().returns(x).withArgs(y)`) would stall on its
    -- own first link. Carrying the type here lets the rounds continue without
    -- inventing a node the mint pass owns.
    local staged = {}
    local callidx = {}
    -- the deferred WORKLIST: rounds iterate only the calls still carrying
    -- unresolved rt provenance, not the whole call array per round (which
    -- profiled at ~2% of extract on server — 3 rounds x 240k calls). Both
    -- callidx and the worklist hold call INDICES, not record handles (index-form).
    local deferred, dn = {}, 0
    for i = 1, cv.n do
        local cat = cget(i, 'at')
        if cat then
            callidx[cget(i, 'file') .. '\31' .. atr.sl(cat) .. '\31' .. atr.sc(cat)] = i
        end
        if cget(i, 'rt') and not cget(i, 'to') and cget(i, 'callee') then
            dn = dn + 1
            deferred[dn] = i
        end
    end
    -- ★ FIELD DEFERRALS (CART-1077): `var.f.m()` with var's class known records rt = { owner, fld }. f's DECLARED type,
    -- read from data.fieldtypes and inherited along data.extends, is the receiver type. A field two files declare
    -- differently for one owner name is ambiguous (false) and settles nothing.
    local fmap, fsuper
    local function field_type(owner, fld)
        if not fmap then
            fmap = {}
            for _, f in ipairs((data and data.fieldtypes) or {}) do
                local t = fmap[f.typename]; if not t then t = {}; fmap[f.typename] = t end
                if t[f.field] == nil then t[f.field] = f.ftype
                elseif t[f.field] ~= f.ftype then t[f.field] = false end
            end
            fsuper = build_super((data and data.extends) or {})
        end
        local cur, seen = owner, {}
        while cur and not seen[cur] do
            seen[cur] = true
            local t = fmap[cur]
            local ft = t and t[fld]
            if ft ~= nil then return ft or nil end
            cur = fsuper[cur]
        end
        return nil
    end
    -- ★ RETURN FLOW (CART-1077): a head returning its own type variable carries `retflow`, its return expressions as
    -- terms (spec/java.lua java_ret_flow): `=C` exactly C, `C` C or a project subclass, `>m` = m's declared returns.
    -- Evaluated here, against every file: the TARGETS of `callee` on the classes the flow yields, or nil when any step
    -- leaves the project (a library class, an inherited library method, a duplicate name) — a partial set would be a
    -- claim about every runtime class, so there is none. Class names resolve in the file that named them first (a
    -- nested class shadows a same-named one elsewhere), then corpus-wide only when unique.
    local fsup2, fkids
    local function flow_targets(flow, file0, callee, clang)
        if not fkids then
            fsup2, fkids = {}, {}
            local function base(t) return t and (t:gsub('<.*$', ''):match('([%w_$]+)%s*$')) end
            for _, e in ipairs((data and data.extends) or {}) do
                local c, p = e.child, base(e.parent)
                if c and p and c ~= p and not e.ext then -- (a same-named nested parent / a library one: CART-2080 / 2079)
                    if fsup2[c] == nil then fsup2[c] = p elseif fsup2[c] ~= p then fsup2[c] = false end
                    local k = fkids[p]; if not k then k = {}; fkids[p] = k end
                    k[#k + 1] = c
                end
            end
            for _, e in ipairs((data and data.implements) or {}) do
                local c, p = e.child, base(e.iface)
                if c and p and c ~= p and not e.ext then -- (a same-named nested interface / a library one: CART-2080 / 2079)
                    local k = fkids[p]; if not k then k = {}; fkids[p] = k end
                    k[#k + 1] = c
                end
            end
        end
        local sep = (M.spec[clang] and M.spec[clang].methodsep) or '::'
        -- a method OWN to class c: the unique fit, same-file first; false = ambiguous
        local function own(c, m, file)
            local fit, dup
            for _, node in ipairs(exact[c .. sep .. m] or {}) do
                if elang_for(node.file) == clang then
                    if fit then dup = true else fit = node end
                end
            end
            if not dup then return fit end
            fit = nil
            for _, node in ipairs(exact[c .. sep .. m]) do
                if node.file == file and elang_for(node.file) == clang then
                    if fit then return false end
                    fit = node
                end
            end
            return fit or false
        end
        -- own or inherited through PROJECT classes; nil = not found in the project (it may be a library's)
        local function inh(c, m, file)
            local cur, seen = c, {}
            while cur and not seen[cur] do
                seen[cur] = true
                local f = own(cur, m, file)
                if f ~= nil then return f or nil end
                cur = fsup2[cur]
            end
            return nil
        end
        -- the methods `m` dispatches to on the set; nil on any hole
        local function dispatch(set, m)
            local out, have = {}, {}
            for _, el in ipairs(set) do
                local f = inh(el.c, m, el.file)
                if not f then return nil end
                if not have[f.id] then have[f.id] = true; out[#out + 1] = f end
                if not el.exact then -- every project subclass may override it
                    local stack, seen = { el.c }, { [el.c] = true }
                    while #stack > 0 do
                        local cur = table.remove(stack)
                        for _, k in ipairs(fkids[cur] or {}) do
                            if not seen[k] then
                                seen[k] = true
                                if #out > 64 then return nil end
                                stack[#stack + 1] = k
                                local o = own(k, m, el.file)
                                if o == false then return nil end
                                if o and not have[o.id] then have[o.id] = true; out[#out + 1] = o end
                            end
                        end
                    end
                end
            end
            return out
        end
        local set = {}
        for term in flow:gmatch('[^|]+') do
            local ex = term:sub(1, 1) == '='
            local steps = {}
            for part in (ex and term:sub(2) or term):gmatch('[^>]+') do steps[#steps + 1] = part end
            local cur = { { c = steps[1], exact = ex, file = file0 } }
            for si = 2, #steps do
                local ms = dispatch(cur, steps[si])
                if not ms then return nil end
                cur = {}
                for _, mnode in ipairs(ms) do
                    if not mnode.ret or mnode.retflow then return nil end
                    cur[#cur + 1] = { c = mnode.ret, exact = false, file = mnode.file }
                end
            end
            for _, el in ipairs(cur) do set[#set + 1] = el end
        end
        if #set == 0 then return nil end
        return dispatch(set, callee)
    end
    local n, rounds = 0, 0
    repeat
        local progress = false
        rounds = rounds + 1
        local keep, kn = {}, 0
        for di = 1, dn do
            local ci = deferred[di]
            local settled = false
            do
                local crt = cget(ci, 'rt')
                local dci = not crt.fld and not crt.flow and callidx[cget(ci, 'file') .. '\31' .. crt.r .. '\31' .. crt.c] or nil
                local dto = dci and cget(dci, 'to')
                local dnode = dto and node_index[dto]
                local ret = dnode and dnode.ret
                if crt.fld then ret = field_type(crt.owner, crt.fld) end
                if not ret and dci then ret = staged[dci] end
                -- ⚠ AND THE DETERMINING CALL MAY NOT BE RESOLVED YET, because the
                -- profile MINT runs after every resolution pass — so `sinon
                -- .createSandbox()` has no `to` while this pass is deciding what
                -- `sandbox.restore()` is, even though the surface has stated its
                -- return type all along. Reading the type off the surface by the
                -- call's own name closes that ordering gap without moving the mint
                -- (which would reorder every profile-bearing corpus's pipeline).
                if not ret and dci and psigs then
                    local dfull = cget(dci, 'full')
                    local ds = dfull and psigs[dfull]
                    if ds then
                        -- ★★★ THE ARITY IS THE KEY, NOT AMBIGUITY (CART-0808).
                        -- A .d.ts spells an overloaded function as a callable
                        -- interface with one call signature per shape, and they
                        -- can return DIFFERENT types: `sinon.stub()` is a
                        -- SinonStub, `sinon.stub(obj)` a SinonStubbedInstance,
                        -- `sinon.stub(obj, 'm')` a SinonStub again. A single
                        -- answer would be a guess and the wrong one FABRICATES —
                        -- `sinon.stub(obj).reset()` would claim sinon's own reset
                        -- when it means the stubbed object's. The call site states
                        -- its argument count, so ask it. `ds.ret` remains the
                        -- answer only where every overload agreed.
                        local rets = ds.rets
                        ret = (rets and rets[cv.argn(dci)]) or ds.ret
                    end
                end
                -- GENERIC Class<T> return: the determining call's target binds
                -- its return type to a Class<T> parameter, so the concrete
                -- return is the type its class-literal argument names
                -- (Services.get(IFoo.class) → IFoo). Reads the call's own arg —
                -- signature-driven, general to any `<T> T m(Class<T>)`.
                if dnode and dnode.retclass and dci and cv.argn(dci) >= dnode.retclass then
                    local ak = cv.aget(dci, dnode.retclass, 'k')
                    local av = cv.aget(dci, dnode.retclass, 'v')
                    if ak == 'class' and av then ret = av end
                end
                local drefused = dci and cget(dci, 'refused')
                if not ret and tsutil.complete(drefused) then
                    -- overloads refuse the CALL, but when every candidate
                    -- declares the same return type, the TYPE is unambiguous
                    -- and the chain continues (untruncated cands only — a
                    -- capped list can't prove agreement)
                    local agree
                    for _, id in ipairs(drefused.cands) do
                        local r = node_index[id] and node_index[id].ret
                        if not r or (agree and r ~= agree) then agree = nil break end
                        agree = r
                    end
                    ret = agree
                end
                -- a JDK return type dispatches into the stdlib (java's stdlib
                -- gate; other langs skip — their stdlib disposition handles it).
                -- The method-key separator is per-language: java `::`, zig `.`
                -- (spec.methodsep, default `::` so java stays identical).
                local ccallee = cget(ci, 'callee')
                local clang = ret and elang_for(cget(ci, 'file'))
                local jdk_gated = clang == 'java' and javaspec._jdk_types[ret]
                if ret and not jdk_gated then
                    local sep = (M.spec[clang] and M.spec[clang].methodsep) or '::'
                    local rkey = ret .. sep .. ccallee
                    local fit, dup
                    local own_cands = {}
                    for _, node in ipairs(exact[rkey] or {}) do
                        if elang_for(node.file) == clang then
                            if fit then dup = true else fit = node end
                            own_cands[#own_cands + 1] = node
                        end
                    end
                    -- ★ ARITY AT THE CALLEE END (CART-1385, F17): the receiver's type is known now — `Beans.getBean(X.class)
                    -- .isValid(file)` lands on X — and X overloads the method on arity (isValid(File) / isValid(File, Set,
                    -- String, Set)), so the corpus index holds two and the chain stayed refused. The call's ARGUMENT COUNT
                    -- decides it, by the arity pass's own sound rule (M._arity_pick: fixed arity before varargs, a same-
                    -- count type overload never), and only among overloads of ONE class: one file, one nested-class path —
                    -- a same-named class elsewhere is another receiver, never an overload
                    if dup and M.spec[clang] and M.spec[clang].arity_overloads then
                        local one = true
                        for _, node in ipairs(own_cands) do
                            if node.file ~= own_cands[1].file or node.cpath ~= own_cands[1].cpath then one = false; break end
                        end
                        local pick = one and M._arity_pick(own_cands, cget(ci, 'argv')) or nil
                        if pick then fit, dup = pick, false end
                    end
                    -- ★ THE PROFILE ANSWERS WHERE THE CORPUS CANNOT. `ret` names
                    -- a library interface, so `exact` was never going to hold it;
                    -- the distilled surface does. Staging `full` is all that is
                    -- needed — mint_profile_nodes runs after every pass and mints
                    -- exactly the calls carrying an `ext` disposition, and its
                    -- mint_path asks the same surface again, so nothing is minted
                    -- here that the oracle does not confirm twice.
                    if not fit and psigs then
                        local pk = ret .. '.' .. ccallee
                        local psig = psigs[pk]
                        if psig then
                            cset(ci, 'full', pk)
                            cset(ci, 'rtfull', true)
                            cset(ci, 'ext', EXT.stdlib)
                            cset(ci, 'refused', nil)
                            cset(ci, 'inferred', true)
                            cset(ci, 'tinf', true)
                            staged[ci] = psig.ret
                            progress = true
                            settled = true
                        end
                    end
                    if fit and not dup then
                        cset(ci, 'to', fit.id)
                        -- a deferred chained call had no lexical qualification;
                        -- record the one the return type gives it, so a later
                        -- pass (resolve_interface) can act on it — e.g. redirect
                        -- an interface-typed return `Ret::m` to its impl.
                        -- rtfull MARKS the synthesis: this full is part of the
                        -- ROUNDS' verdict, not lexical fact — the parallel
                        -- audit nulls it with the resolution it belongs to (a
                        -- kept one changed relink's question from the bare
                        -- stdlib-gated callee to a qualified name, minting
                        -- edges inline never had; the par gate caught it)
                        if not cget(ci, 'full') then
                            cset(ci, 'full', rkey)
                            cset(ci, 'rtfull', true)
                        end
                        cset(ci, 'inferred', true) -- type INFERRED through a summary
                        cset(ci, 'tinf', true) -- the TYPE-INFERRED tier (the VM's own
                        -- output: resolved via a return-type summary, a
                        -- stronger signal than a name-matched ~ guess; the
                        -- honesty ladder's middle rung). inferred STAYS so
                        -- the parallel audit still nulls + relink re-derives.
                        cset(ci, 'refused', nil)
                        -- c.rt STAYS: a worker settles chains slice-locally,
                        -- the parallel audit nulls every inferred resolution,
                        -- and relink must re-derive from the provenance
                        -- (idempotent — the `not c.to` guard skips settled
                        -- calls; name-ambiguous chains have no tail rescue)
                        local cfn = cget(ci, 'fn')
                        if cfn then addref(cfn, fit.id, cget(ci, 'at'), true, true) end
                        n = n + 1
                        progress = true
                        settled = true
                    end
                end
                -- the head's declared return is its own type variable and says nothing; its RETURN FLOW may — and a receiver
                -- whose own expression carries the flow (a ternary of final fields, CART-2122) is evaluated the same way
                local rflow = (crt.flow and not settled) and crt.flow
                    or (not settled and dnode and dnode.retflow and ret == dnode.ret and not crt.fld and dnode.retflow) or nil
                if rflow then
                    local tg = flow_targets(rflow, crt.flow and cget(ci, 'file') or dnode.file, ccallee, elang_for(cget(ci, 'file')))
                    if tg and #tg == 1 then
                        local fit = tg[1]
                        cset(ci, 'to', fit.id)
                        if not cget(ci, 'full') then
                            cset(ci, 'full', fit.name)
                            cset(ci, 'rtfull', true)
                        end
                        cset(ci, 'inferred', true)
                        cset(ci, 'tinf', true)
                        cset(ci, 'refused', nil)
                        cset(ci, 'ext', nil)
                        local cfn = cget(ci, 'fn')
                        if cfn then addref(cfn, fit.id, cget(ci, 'at'), true, true) end
                        n = n + 1
                        progress = true
                        settled = true
                    elseif tg and #tg > 1 then
                        -- DYNAMIC DISPATCH over a set the flow proved complete: refused, with every target named
                        -- instead of every same-named method in the corpus
                        table.sort(tg, function(a, b) return a.id < b.id end)
                        cset(ci, 'refused', refusal('ambiguous', tg))
                        cset(ci, 'ext', nil)
                        settled = true
                    end
                end
            end
            if not settled then
                kn = kn + 1
                keep[kn] = ci
            end
        end
        deferred, dn = keep, kn
    until not progress or dn == 0
    return n, rounds
end

-- HONESTY (the uniform-honesty invariant, read as a resolver pass): a bare call
-- whose callee is a PARAM or a LOCAL of the enclosing fn must resolve OR refuse
-- — never drop silently (it is a callable we can SEE the binding for; silence
-- is the gap the silent-drop lint exists to catch). Two regimes, keyed by what
-- the binding IS:
--   * a PARAM callee is HIGHER-ORDER — its target is whatever the caller
--     passed, unknowable at the def site → an honest refusal (rule
--     'higher-order'); the effects machinery already inherits its summary via
--     CALLS={i}, but the REF edge has no single static target.
--   * a LOCAL callee (a df-def of the fn) that names a UNIQUE same-file
--     function/method def resolves to it, INFERRED — this is the forward-decl /
--     short-name local fn the `#name<3` name gate dropped: we gate on
--     UNBOUND-ness, not length (a BOUND short name like `nm`/`go` resolves; a
--     free one — a loop counter — has no matching def and stays silent). A
--     local with no unique matching def is an honest refusal (rule 'fn-value').
-- Only touches calls the main pass + the resolve_* siblings left SILENT
-- (to==nil AND refused==nil), so it can neither override a resolution nor a
-- prior refusal. Runs last, after every other call resolver. Returns a count.
-- The binding may live in the IMMEDIATE fn or in an ENCLOSING (lexical) one:
-- a callback fn is its own node (v51), so a param/local CAPTURED from an outer
-- scope and called inside the callback is not in the callback's own params/df —
-- walk the enclosing-fn chain (innermost→outermost, nearest binding wins). The
-- fast path (immediate fn) covers the common case; ancestors only on a miss.
-- is `callee` bound in fn's enclosing chain? 'higher-order' (a PARAM), 'local' (a
-- local DECL), or nil (free — a genuine global candidate). THE LOCAL-SHADOW basis:
-- a locally-bound bare callee must NOT name-match a global (the local shadows it).
-- Reads fn.params + fn.locals (js-family in-function decls, incl. destructuring)
-- + df.stmts (langs whose df tracks locals — lua). Nearest binding wins; walks
-- captures across callback boundaries via parent_fn.
-- 'higher-order' (a PARAM), 'localdecl' (a fn.locals binding — a JS const/let/var,
-- incl. destructuring: a VALUE, never a resolvable fn def), 'local' (a df-tracked
-- local — lua's `local f; function f() end` forward-decl, IS the same-file fn), or
-- nil (free). The two local kinds are DISJOINT by language (js sets fn.locals + has
-- no df locals; lua the reverse), so the check order is unambiguous.
-- ★ THE NAMES A FUNCTION'S df DEFINES, once per node (CART-1440): hasdf decoded the whole df (dfmod.stmts: folded
-- columns read through bytecol) once PER CALL — 60,613 decodes in one relink of our graph, half of relink's time,
-- because only build_symtab (federated_resolve) carries the precomputed `dfdef`. Weak by node object: a refreshed
-- file's nodes are NEW objects, so a memo entry can never describe a node's old df.
local dfdef_of = setmetatable({}, { __mode = 'k' })
local function dfdef_set(f)
    local s = dfdef_of[f]
    if s == nil then
        s = false
        for _, st in ipairs(dfmod.stmts(f)) do -- dual-mode: folded OR raw (fold-agnostic)
            for _, d in ipairs(st.def or {}) do s = s or {}; s[d] = true end
        end
        dfdef_of[f] = s
    end
    return s
end
-- -> regime, and for 'higher-order' the OWNER fn node and the parameter's index (CART-1495: the effects fixpoint
-- substitutes what a call to the owner passes there)
-- ★ A df DEF IS A BINDING ONLY WHERE ASSIGNING DECLARES (CART-1896). `hasdf` reads every name a function's df defines
-- as a local of it — lua's convention, where df tracks locals and fn.locals is empty. In go an assignment WRITES an
-- existing binding (`for x = range xs`, `x = f()`) and declares nothing, and the gate is position-blind, so once go's
-- df started defining its targets `gwrp := wrap(gwrp)` read its own argument as the new local and a package function
-- named by an outer-scope write lost its link. A spec that says so (`df_binds = false`) has its own declared-locals
-- model (fn_locals -> fn.locals, the `x := x()` exception included), and only that answers.
-- (fields, not locals: this chunk is at Lua's 200-local limit)
M._df_binds_memo = {}
function M._df_binds(f)
    local file = f and f.file
    if not file then return true end
    local v = M._df_binds_memo[file]
    if v == nil then
        local lang = M.lang_of(file)
        local sp = lang and M.spec[lang]
        v = not (sp and sp.df_binds == false)
        M._df_binds_memo[file] = v
    end
    return v
end
local function callee_binding(callee, fn, parent_fn)
    local function hasp(f) for pi, p in ipairs(f.params or {}) do if p == callee then return pi end end end
    local function hasdecl(f) for _, l in ipairs(f.locals or {}) do if l == callee then return true end end end
    local function hasdf(f)
        if not M._df_binds(f) then return nil end
        -- light path (F2 build_symtab): dfdef is the precomputed set of names df defines
        -- — the only projection of df resolution reads. Else the set read once per node.
        if f.dfdef then return f.dfdef[callee] == true end
        local s = dfdef_set(f)
        return s and s[callee] == true or nil
    end
    local f = fn
    while f do
        local pi = hasp(f)
        if pi then return 'higher-order', f, pi end
        if hasdecl(f) then return 'localdecl', f end -- (the owner too: a plain copy is read off its df, CART-0066)
        if hasdf(f) then return 'local', f end
        f = parent_fn and parent_fn[f.id]
    end
end

-- the CALLBACK UPGRADE's shadow gate (CART-1498): an identifier ARGUMENT bound in the calling function's chain is that
-- binding, never a function of the corpus by name. A PARAMETER (`child(path, i) … unpack(path)`) or a JS local decl
-- is a value handed in — measured: core's `child` passing its `path` param was linked to stampcache.lua's function
-- `path`, which glued core into a 53-member cycle with ir.lua and every basis fn read its hedges. A df-tracked LOCAL
-- (lua's `local function f` / forward decl) may still be a same-file function, never another file's. -> true = skip.
function M._arg_shadowed(name, fn, parent_fn, target, file)
    if not fn then return false end
    local b = callee_binding(name, fn, parent_fn)
    if b == 'higher-order' or b == 'localdecl' then return true end
    if b == 'local' and target and target.file ~= file then return true end
    return false
end

-- the LOCAL-SHADOW gate: a bare callee is a shadow iff it's a JS/TS localdecl
-- binding (const/let/var, incl. destructuring) AND no same-file fn/method of that
-- name exists for it to legitimately BE. `const f = ()=>{}` HAS a same-file fn
-- node → NOT a shadow, the main loop resolves it same-file (plain); `const
-- [x,setX]=useState()` has none → a shadow, so a cross-file global name-match
-- would be the bug → skip the match (resolve_local_callable refuses fn-value).
-- Only 'localdecl' (not params: an AMD `define([…],function(dep){})` dep is a
-- param whose global name-match is correct) — UNLESS the language's spec says
-- `bound_names_shadow` (Lua, CART-1651): there a PARAMETER shadows (a local VALUE
-- is the binder veto's: the call's `cb`, M._bound_value) — when the SCOPE MODEL
-- agrees the nearest binder is one (cb == -1): this chain walk is position-blind, and
-- mixalg's `local function root` inside M.program(root, …) is nearer than the param.
local function localdecl_shadow(callee, file, fn, parent_fn, exact, cb)
    local b = callee_binding(callee, fn, parent_fn)
    if b == 'higher-order' then
        local _, spec = elang_for(file)
        -- ('params': the parameter list alone, for a language with no scope model whose parameters can never be the
        -- module's def — haskell, CART-1929)
        return spec and spec.bound_names_shadow and (cb == -1 or spec.bound_names_shadow == 'params') or false
    end
    if b ~= 'localdecl' then return false end
    for _, d in ipairs(exact[callee] or {}) do
        if d.file == file and (d.kind == 'function' or d.kind == 'method') then
            return false -- a same-file def exists → the main loop resolves it plain
        end
    end
    return true
end

-- LEXICAL SCOPE for a same-file refusal (CART-1485): a name defined several times in ONE file — core.lua's many nested
-- `local function walk` — is one binding at each call. A definition is VISIBLE from the call when the function
-- enclosing it (parent_fn; none = file level) is on the call's enclosing chain; the INNERMOST visible one wins, and
-- within one scope the latest declared before the call (a re-declaration shadows the earlier one). A forward-declared
-- `local f; … function f(…)` is a definition in that scope like any other. -> the node, or nil (still ambiguous).
-- Lua's scoping, asked only for Lua files; the acceptance joined it against the algebra's lua_scope_graph over lua/:
-- 617 calls resolved alike, 0 to different targets.
local function lexical_pick(cands, file, fn, call_at, parent_fn, node_index)
    if not (fn and call_at and file:match('%.lua$')) then return nil end
    local depth, d, f = {}, 0, fn
    while f do depth[f.id] = d; d = d + 1; f = parent_fn[f.id] end
    local cl, cc = atr.sl(call_at), atr.sc(call_at)
    -- (glob: a NON-LOCAL declaration — `function walk()`, exported — shares the innermost scope: which one a call reaches
    -- is the last ASSIGNMENT executed, a run-time order, so it stays refused)
    local best, bdepth, bl, bc, tie, glob
    for _, cid in ipairs(cands or {}) do
        local n = type(cid) == 'table' and cid or node_index[cid] -- (a refusal's candidates are node IDS)
        if n and n.file == file and not n.cbarg and n.range then
            local p = parent_fn[n.id]
            local nd = p == nil and d or depth[p.id]
            if nd then
                local l, c = atr.sl(n.range), atr.sc(n.range)
                local before = l < cl or (l == cl and c <= cc)
                if not best or nd < bdepth then best, bdepth, bl, bc, tie, glob = n, nd, l, c, not before, false
                elseif nd == bdepth then
                    if n.exported or best.exported then glob = true end
                    -- (one scope, two declarations: the latest one declared before the call)
                    local bbefore = bl < cl or (bl == cl and bc <= cc)
                    if before and (not bbefore or l > bl or (l == bl and c > bc)) then best, bl, bc, tie = n, l, c, false
                    elseif not bbefore and not before then tie = true end
                end
            end
        end
    end
    if tie or glob then return nil end
    return best
end
M._lexical_pick = lexical_pick
--- ★ THE BINDER THE SCOPE MODEL SAW (CART-1885). A bare call's `cb` is its binder's declaration row (CART-1602): the
--- one same-file candidate DEFINED on that row is the binding. lexical_pick decides by function nesting and returns
--- nothing for a call outside every function, so a file-level `walk(root)` between block-local `local function walk`s
--- stayed `refused samefile` (tools/navcensus.lua's three walks at file level, each in a loop or if block) and the walks
--- read dead. The binder knows the BLOCK, which nesting depth alone does not (a depth-0 "latest declared" rule would
--- pick a block-local def whose block has closed). -> the node, or nil
function M._binder_pick(cands, cb, file, node_index)
    if type(cb) ~= 'number' then return nil end -- (a parameter's -1 equals no def's row)
    local pick
    for _, cid in ipairs(cands or {}) do
        local n = type(cid) == 'table' and cid or node_index[cid]
        if n and n.file == file and n.range and atr.sl(n.range) == cb then
            if pick and pick.id ~= n.id then return nil end
            pick = n
        end
    end
    return pick
end
-- (CART-1883: a samefile refusal's `cands` is a capped SAMPLE — tsutil.refusal, 8 of n — and the binder must see EVERY
-- same-file definition: a name defined more than 8 times left the later ones' calls refused. The whole list rides beside
-- the refusal, weakly keyed, never into the graph)
local SAMEALL = setmetatable({}, { __mode = 'k' })
function M._samefile_refusal(list) local r = refusal('samefile', list); SAMEALL[r] = list; return r end
function M._samefile_all(r) return SAMEALL[r] or r.cands end
-- the NESTED-CLASS PATH pick for a same-file refusal (CART-1077): a call whose spec named the lexical class its key
-- means (call.cpath, java_call_path) takes the ONE same-file candidate declared in that class (node.cpath). Two on the
-- path are overloads — arity's question, not scope's — and stay refused. A same-file candidate WITHOUT a path is a node
-- the spec did not place (a mint that never learned cpath): it may be the one on the path, so the pick declines.
-- ★ AN ANONYMOUS CLASS'S MEMBER IS NAMED ONLY FROM INSIDE ITS BODY (CART-2124). A member of an anonymous / enum-constant
-- body (path '', `abody` = the body's range) is keyed to the named class around it (`Outer::execute`), and the joins had
-- landed 1,258 calls on elasticsearch server on one (`masterClient().execute(..)` on an anonymous ClusterStateUpdateTask's
-- execute). It STAYS in the name indexes — for a receiver of unknown type an anonymous implementation is a possible
-- runtime target, and its presence keeps the name join ambiguous where it should be — but it is never the RESOLVED
-- target of a call outside its body (M._anon_veto). From INSIDE, Java looks a name up in the innermost class declaring it:
-- a `this` / implicit-this call (call path '') takes the member of the innermost body around it that declares the name —
-- one such member resolves, several are overloads and refuse; a body that declares none leaves the usual reading.
-- -> node | nil, the overload list | nil
M._ANONIDX = setmetatable({}, { __mode = 'k' }) -- (on M: the main chunk is at its 200-local limit)
function M._anon_index(nodes)
    local c = M._ANONIDX[nodes]
    if c and c.n == #nodes then return c.by end
    local by = {}
    for _, n in ipairs(nodes) do
        if n.cpath == '' and n.abody and n.file then
            local l = by[n.file]
            if not l then l = {}; by[n.file] = l end
            l[#l + 1] = n
        end
    end
    M._ANONIDX[nodes] = { n = #nodes, by = by }
    return by
end
function M._anon_inside(b, at) -- (on M: the main chunk is at its 200-local limit)
    local cl, cc = atr.sl(at), atr.sc(at)
    return (cl > b[1] or (cl == b[1] and cc >= b[2])) and (cl < b[3] or (cl == b[3] and cc <= b[4]))
end
--- the veto: a resolved target inside an anonymous body, reached from outside that body -> refusal | nil
function M._anon_veto(target, file, at)
    if not (target and target.cpath == '') then return nil end
    if target.abody and target.file == file and at and M._anon_inside(target.abody, at) then return nil end
    return tsutil.refusal('blocked', { target })
end
function M._anon_own_pick(by, file, at, key)
    local list = by and by[file]
    if not (list and at and key) then return nil end
    local best, bsize, hits
    for _, n in ipairs(list) do
        local b = n.abody
        if n.name == key and M._anon_inside(b, at) then
            local size = (b[3] - b[1]) * 100000 + (b[4] - b[2])
            if not best or size < bsize then best, bsize, hits = b, size, { n }
            elseif size == bsize and b[1] == best[1] and b[2] == best[2] then hits[#hits + 1] = n end
        end
    end
    if not hits then return nil end
    if #hits == 1 then return hits[1] end
    return nil, hits
end
function M._path_pick(cands, cpath, file, node_index)
    -- ('' on the call: undecidable; '' on a def: an anonymous body's member, on no named path — never equal to a call's)
    if not cpath or cpath == '' then return nil end
    local one
    for _, cid in ipairs(cands or {}) do
        local n = type(cid) == 'table' and cid or node_index[cid]
        if n and n.file == file then
            if n.cpath == nil then return nil end
            if n.cpath == cpath then
                if one then return nil end
                one = n
            end
        end
    end
    return one
end

-- can definition `n` RECEIVE a `x:f()` call (CART-1491)? The colon passes x as the first argument, so in a language
-- whose spec sets `colon_calls_pass_self` (Lua) the target is a method — `T:f`, or a first parameter `self`. A plain
-- function (`M.root(...)`, a local `is_closing`) never is: `tree:root()` had been linked to ecosystem's M.root.
function M._takes_self(n)
    if n.kind == 'method' or tostring(n.name):find(':', 1, true) then return true end
    local p = n.params
    return type(p) == 'table' and (p[1] == 'self' or (type(p[1]) == 'table' and p[1].name == 'self'))
end

-- a resolution VETO (CART-1491): `x:f()` resolved to a definition that cannot receive self, in a language whose spec
-- sets colon_calls_pass_self, is no edge — a `blocked` refusal naming the candidate. It only VETOES: an ambiguous set
-- is left as it is, because dropping its impossible members turns a refusal into a name-only guess about the receiver
-- (measured: `fd:close()` → mcp's Client:close, `node:named()` → band's Band:named). -> the refusal, or nil.
function M._method_veto(target, name, file)
    if not (target and name and file and tostring(name):find(':', 1, true)) then return nil end
    local _, spec = elang_for(file)
    if not (spec and spec.colon_calls_pass_self) or M._takes_self(target) then return nil end
    return tsutil.refusal('blocked', { target })
end

-- ★ A LOCAL BOUND TO A FACTORY'S CLOSURE IS THAT CLOSURE (CART-1681): `local eff_spec = spec_overlay(packs, profile)`
-- where spec_overlay's ONE return is `return function (lang, spec) … end` — minted `spec_overlay#ret` — makes every
-- `eff_spec(…)` a call to that closure. It refused `fn-value`, and the hedge reached 2660 effect summaries of the repo.
-- Sound only on the exact shape, each checked: the local is defined ONCE in its owner (df), on a line that is exactly
-- `local NAME = CALLEE(…)` (not `c and F() or g`, not `F()()`), that call resolved to F, F mints ONE `F#ret`, and F has
-- ONE `return` outside the closure (no other value on another path). -> the #ret node | nil
local function returned_closure(ccallee, owner, cv, node_index, data, cache)
    if not (owner and data and data.root) then return nil end
    -- (the owner's df decoded ONCE, however many calls ask: name -> its defining statements, CART-1440)
    cache.defs = cache.defs or {}
    local bydef = cache.defs[owner]
    if not bydef then
        bydef = {}
        for _, st in ipairs(dfmod.stmts(owner)) do
            for _, d in ipairs(st.def or {}) do local l = bydef[d]; if not l then l = {}; bydef[d] = l end; l[#l + 1] = st end
        end
        cache.defs[owner] = bydef
    end
    local defs = bydef[ccallee] or {}
    if #defs ~= 1 or #(defs[1].def or {}) ~= 1 or not defs[1].l then return nil end
    -- (the graph's own text, through its transport at the path it names — CART-2279)
    cache.read = cache.read or require('cartograph.source').line_reader(data)
    local function lines_of(file) return cache.read(file) or nil end
    local ls = lines_of(owner.file)
    local text = ls and ls[defs[1].l]
    if not text then return nil end
    text = text:gsub('%-%-.*$', '')
    local cname = text:match('^%s*local%s+' .. vim.pesc(ccallee) .. '%s*=%s*([%w_%.:]+)%b()%s*$')
    if not cname then return nil end
    -- the call on that line, in the owner, resolved
    if not cache.calls then
        cache.calls = {}
        for j = 1, cv.n do
            local k = tostring(cv.get(j, 'fn')) .. '\31' .. tostring(cv.get(j, 'line'))
            local l = cache.calls[k]; if not l then l = {}; cache.calls[k] = l end
            l[#l + 1] = j
        end
    end
    local target
    for _, j in ipairs(cache.calls[owner.id .. '\31' .. (defs[1].l - 1)] or {}) do
        if (cv.get(j, 'full') or cv.get(j, 'callee')) == cname then
            if target then return nil end
            target = cv.get(j, 'to') and node_index[cv.get(j, 'to')]
        end
    end
    if not (target and target.name and target.range) then return nil end
    -- F's ONE minted closure
    if not cache.rets then
        cache.rets = {}
        for _, nd in pairs(node_index) do
            if nd.name and nd.file and tostring(nd.name):sub(-4) == '#ret' then
                local k = nd.file .. '\31' .. nd.name
                cache.rets[k] = cache.rets[k] == nil and nd or false
            end
        end
    end
    local ret = cache.rets[target.file .. '\31' .. target.name .. '#ret']
    if not (ret and ret.range) then return nil end
    -- F's ONE return, outside the closure's own body
    local fls = lines_of(target.file)
    if not fls then return nil end
    local atr = require 'cartograph.at'
    local fs, fe = atr.sl(target.range) + 1, atr.el(target.range) + 1
    local rs, rc, re, rec = atr.sl(ret.range) + 1, atr.sc(ret.range), atr.el(ret.range) + 1, atr.ec(ret.range)
    local nret = 0
    for ln = fs, fe do
        local s = fls[ln] or ''
        -- (only F's own text: on the closure's first and last lines, what lies OUTSIDE its columns — a one-line
        -- `return function (x) …; return x end` holds the closure's own return too)
        if ln == rs and ln == re then s = s:sub(1, rc) .. ' ' .. s:sub(rec + 1)
        elseif ln == rs then s = s:sub(1, rc)
        elseif ln == re then s = s:sub(rec + 1)
        elseif ln > rs and ln < re then s = '' end
        s = s:gsub('%-%-.*$', '')
        local _, k = s:gsub('%f[%w_]return%f[^%w_]', '')
        nret = nret + k
    end
    if nret ~= 1 then return nil end
    return ret
end

-- ★ A CALL THROUGH A PLAIN COPY IS A CALL TO WHAT WAS COPIED (CART-0066). `local f = helper; f(1)` refused fn-value:
-- the local's NAME matches no def, and nothing read its VALUE. flow records a statement whose whole effect is `D = U`
-- (row.cp, kept by the coarse df as st.cp — the tree decided it, not the text), so the call follows D to U when:
--   * D has exactly ONE defining statement in its owner, and it is that copy (a second assignment — `if c then h =
--     other end` — is a set of values, and stays refused);
--   * the copy sits on a line BEFORE the call (the binding is position-blind; a call above the copy is no call to it);
--   * no function NESTED in the owner writes D (a closure's `f = other` is invisible to the owner's df);
--   * U then resolves the way a local's own name does: the unique same-file function / method of that name, or, when
--     U is itself a local of the owner's chain, through ITS copy (bounded).
-- -> the target node | nil
M._copyres = { nest = setmetatable({}, { __mode = 'k' }) }
function M._copy_target(name, owner, cline, parent_fn, data, exact, file, cache, depth)
    if not (owner and data) or (depth or 0) > 4 then return nil end
    -- (the owner's df decoded ONCE, however many calls ask — the SAME name -> defining-statements map returned_closure
    -- keeps in the pass cache, so the two share one decode: CART-1440)
    cache = cache or {}
    cache.defs = cache.defs or {}
    local bydef = cache.defs[owner]
    if not bydef then
        bydef = {}
        for _, s in ipairs(dfmod.stmts(owner)) do
            for _, d in ipairs(s.def or {}) do local l = bydef[d]; if not l then l = {}; bydef[d] = l end; l[#l + 1] = s end
        end
        cache.defs[owner] = bydef
    end
    local defs = bydef[name] or {}
    local st = defs[1]
    if #defs ~= 1 or not st.cp or #st.def ~= 1 or st.cp == name then return nil end
    if cline and st.l and st.l > cline then return nil end -- (st.l is 1-based, cline 0-based: the copy's line < the call's)
    -- (the names every function nested in `owner` defines, built once per owner's file)
    local nest = M._copyres.nest[owner]
    if nest == nil then
        for _, nd in ipairs(data.nodes or {}) do
            if nd.file == owner.file and (nd.kind == 'function' or nd.kind == 'method') then M._copyres.nest[nd] = {} end
        end
        for _, nd in ipairs(data.nodes or {}) do
            if nd.file == owner.file and (nd.kind == 'function' or nd.kind == 'method') then
                local s = dfdef_set(nd)
                local up = parent_fn[nd.id]
                while s and up do
                    local acc = M._copyres.nest[up]
                    if acc then for k in pairs(s) do acc[k] = true end end
                    up = parent_fn[up.id]
                end
            end
        end
        nest = M._copyres.nest[owner] or {}
    end
    if nest[name] then return nil end
    local u = st.cp
    local hit, dup
    for _, d in ipairs(exact[u] or {}) do
        if d.file == file and (d.kind == 'function' or d.kind == 'method') then
            if hit then dup = true; break end
            hit = d
        end
    end
    if hit and not dup then
        -- (U must not be a PARAMETER of the owner's chain: a parameter's value is the caller's, whatever its name)
        local r = callee_binding(u, owner, parent_fn)
        if r == 'higher-order' then return nil end
        return hit
    end
    if dup then return nil end
    local r, o2 = callee_binding(u, owner, parent_fn)
    if (r == 'local' or r == 'localdecl') and o2 then
        return M._copy_target(u, o2, st.l and (st.l - 1) or cline, parent_fn, data, exact, file, cache, (depth or 0) + 1)
    end
    return nil
end

local function resolve_local_callable(cv, node_index, exact, addref, parent_fn, data)
    local cget, cset = cv.get, cv.set
    local n = 0
    local rcache = { lines = {} }
    parent_fn = parent_fn or build_parent_fn(node_index)
    for i = 1, cv.n do
        local ccallee, cfn = cget(i, 'callee'), cget(i, 'fn')
        -- ★ A RECEIVER-QUALIFIED CALL STILL REACHES HERE, AND IT SHOULD NOT — but the
        -- obvious guard was MEASURED and is worse (CART-0398). This pass declines a call
        -- with a dotted `full` (`a.b()`), because a member dispatch is not a call through a
        -- local of the member's name; `full` is only the DOTTED spelling, and ruby
        -- (dispatch-by-member-name) and zig (field calls) keep the receiver separately in
        -- `recv`, so theirs fall through: `if match = message.match(/…/)` comes back refused
        -- `fn-value`, a positive claim about a method on `message`, and false.
        -- ADDING `and not cget(i, 'recv')` FIXES THAT AND FAILS THE SILENT GATE: 35 calls on
        -- activesupport alone stop refusing and start being SILENT, which is the invariant
        -- lint.lua names ("a call must RESOLVE or SPEAK a refusal"). The honest answer is a
        -- receiver-shaped REFUSAL RULE, not silence, and that is a design change.
        if ccallee and not cget(i, 'full') and not cget(i, 'dynamic') and not cget(i, 'to')
            and not cget(i, 'refused') and cfn then
            local fn = node_index[cfn]
            if fn then
                local regime, owner, pidx = callee_binding(ccallee, fn, parent_fn)
                local bowner = regime == 'local' and owner or nil
                local cowner = (regime == 'local' or regime == 'localdecl') and owner or nil -- (CART-0066)
                if regime == 'higher-order' then
                    -- (whose parameter, which one: a call to the owner says what runs here — CART-1495)
                    cset(i, 'refused', { rule = 'higher-order', owner = owner and owner.id, param = pidx })
                    n = n + 1
                elseif regime == 'local' or regime == 'localdecl' then
                    -- resolve to the UNIQUE same-file function/method def the local
                    -- names — a lua forward-decl (`local f; function f()`) or a JS
                    -- `const f = function/arrow` binding IS that def. A binding to a
                    -- non-fn value (destructured `const [x,setX]=useState()` hook
                    -- setter, cross-file shadow) finds none → refused fn-value.
                    local cfile = cget(i, 'file')
                    local hit, dup
                    for _, d in ipairs(exact[ccallee] or {}) do
                        if d.file == cfile
                            and (d.kind == 'function' or d.kind == 'method') then
                            if hit then dup = true; break end
                            hit = d
                        end
                    end
                    if not (hit and not dup) and bowner then
                        local ret = returned_closure(ccallee, bowner, cv, node_index, data, rcache)
                        if ret then hit, dup = ret, nil end
                    end
                    if not (hit or dup) and cowner then
                        local via = M._copy_target(ccallee, cowner, cget(i, 'line'), parent_fn, data, exact, cfile, rcache)
                        if via then hit = via end
                    end
                    if hit and not dup then
                        cset(i, 'to', hit.id)
                        cset(i, 'inferred', true)
                        local cat = cget(i, 'at')
                        if cat then addref(cfn, hit.id, cat, true) end
                    else
                        cset(i, 'refused', { rule = 'fn-value' })
                    end
                    n = n + 1
                elseif not regime and cget(i, 'cb') ~= nil and cget(i, 'cin') then
                    -- ★ BOUND AT ITS SITE, IN A BLOCK fn.locals DOES NOT HOLD (CART-2146). callee_binding reads fn.locals,
                    -- which is POSITION-BLIND and so holds only the binders visible across the body (go_fn_locals: a
                    -- nested block's `:=` and a range clause's variables stay out, or they would shadow every call of
                    -- the name in the function). The scope model saw the binder at the call's own site (cb, CART-1602):
                    -- hugo `if … { d := debounce.New(…); d(…) }`, `for _, handler := range xs { handler(e) }`. Such a
                    -- call goes through a local value, so it is refused fn-value — never searched by name (a same-file
                    -- `func d` is shadowed, which the callee veto already says when one exists), never stamped external
                    -- (no-def was a wrong fact) and never noise for being short. Only an INNER binder (cin): a file-level
                    -- `local assert = assert` / `local unpack = unpack or table.unpack` is a module alias the stdlib
                    -- reading already answers (se, bnw).
                    cset(i, 'ext', nil)
                    cset(i, 'refused', { rule = 'fn-value' })
                    n = n + 1
                end
            end
        end
    end
    return n
end

-- THE RESOLUTION PIPELINE ([[cartograph-resolution-pipeline]]): the 12 post-
-- passes as ONE ordered list, so extract and relink share it instead of hand-
-- mirroring the sequence (two drivers kept in sync by hand was the standing
-- drift hazard). Each pass adapts the shared ctx to its resolver's signature
-- and returns the count it resolved. ORDER IS SEMANTIC (it used to live as
-- prose at the call site): super/module_alias/chains/registry feed the
-- receiver typing; `reassign` is a REWRITE stage (redirect a name-match to the
-- load-order-effective def) placed BEFORE the return rounds so a corrected
-- target feeds receiver typing; `returns` settles receiver-deferred calls once
-- determining calls exist; the receiver passes (self/local_ctor/ruby) run
-- next; `local_callable` is LAST — the honesty residual, catching only what
-- every other resolver left silent. Additive / unresolved-only EXCEPT reassign
-- (the one flagged rewrite). ctx = { calls, data, exact, tail, addref,
-- node_index, scope_of, consts, parent_fn } — `data` carries the per-language
-- fact tables. Z1 (local type inference) lands as a NEW ENTRY here, never a
-- new inline arm.
-- THE INSTALLER FAMILY (CART-1493): a part file that `return function (M, SHARED)` and a host that calls
-- `require('part')(M, PARTS)` — the algebra's sixteen parts installed into core's M. The part's parameter i IS the
-- host's argument i: one table, written by every member, so `M.node` in linkvalue.lua is core's `M.node` (it had been
-- refused ambiguous against store.lua's M.node and the rest). Derived from the code: the part's returned function
-- (its `return function (…)` region), the installer call (its callee is the require's text, its argument a local),
-- the module through the import edge at the path argument. A family is (host file, argument name) -> { [member file]
-- = the name it binds the table to }; a part installed into two tables is no member of either (which table it
-- writes is the run's). A dotted call `B.f` in a member, B its binding, resolves to the ONE `<binding>.f` defined in
-- the family's files — or is CORRECTED when the name join landed outside them — hedged ~ like module_alias.
local function resolve_installer(cv, edges, exact, addref, node_index, fieldalias)
    local argv = require 'cartograph.argv'
    local params_of = {}
    for _, n in pairs(node_index or {}) do
        if n.kind == 'region' and n.file then
            local pl = tostring(n.name):match('^return%s+function%s*%(([^)]*)%)')
            if pl then
                local ps = {}
                for p in pl:gmatch('[%a_][%w_]*') do ps[#ps + 1] = p end
                params_of[n.file] = ps
            end
        end
    end
    if not next(params_of) then return 0 end
    local inl = require_index(edges)
    local cget, cset = cv.get, cv.set
    local installs = {}
    for i = 1, cv.n do
        local callee = cget(i, 'callee')
        if callee and tostring(callee):match('^require%s*%(?%s*[\'"][^\'"]+[\'"]%s*%)?$') then
            local host = cget(i, 'file')
            local part = required_module(inl, host, callee, cget(i, 'at'))
            local ps = part and params_of[part]
            if ps then
                local rec = { _av = cget(i, '_av'), _av0 = cget(i, '_av0'), _avn = cget(i, '_avn'), argv = cget(i, 'argv') }
                for k, p in ipairs(ps) do
                    local a = argv.at(rec, k)
                    if a and a.k == 'local' and a.name then installs[#installs + 1] = { host = host, arg = a.name, part = part, param = p } end
                end
            end
        end
    end
    -- families, and each member file's bindings: of[file][name] = family
    local fams, of = {}, {}
    local function bind(f, file, name)
        of[file] = of[file] or {}
        if of[file][name] and of[file][name] ~= f then of[file][name] = false; return end -- (two families: neither)
        if of[file][name] ~= false then of[file][name] = f; f[file] = name end
    end
    for _, x in ipairs(installs) do
        local key = x.host .. '\0' .. x.arg
        local f = fams[key]
        if not f then f = {}; fams[key] = f; bind(f, x.host, x.arg) end
        bind(f, x.part, x.param) -- (a part installed into two tables binds its name to two families: neither — bind)
    end
    -- (an INLINE shared table, CART-1681: `require('part')({ tx = tx, … })` — the argument is a constructor, no local
    -- names it, but its simple fields say what each member IS: the part's `H.tx` / `local tx = H.tx` is the host's
    -- function `tx`. ctor_of[part][param] = { host, fields }; installed twice, differently, it is neither's)
    local ctor_of = {}
    for i = 1, cv.n do
        local callee = cget(i, 'callee')
        if callee and tostring(callee):match('^require%s*%(?%s*[\'"][^\'"]+[\'"]%s*%)?$') then
            local host = cget(i, 'file')
            local part = required_module(inl, host, callee, cget(i, 'at'))
            local ps = part and params_of[part]
            if ps then
                local rec = { _av = cget(i, '_av'), _av0 = cget(i, '_av0'), _avn = cget(i, '_avn'), argv = cget(i, 'argv') }
                for k, p in ipairs(ps) do
                    local a = argv.at(rec, k)
                    if a and a.k == 'ctor' and a.prefix then
                        local fields = {}
                        for kk, vv in tostring(a.prefix):gmatch('([%w_]+)=([%w_]+)') do fields[kk] = vv end
                        ctor_of[part] = ctor_of[part] or {}
                        local prev = ctor_of[part][p]
                        if prev == nil then ctor_of[part][p] = { host = host, fields = fields }
                        elseif prev and (prev.host ~= host or vim.inspect(prev.fields) ~= vim.inspect(fields)) then ctor_of[part][p] = false end
                    end
                end
            end
        end
    end
    local n = 0
    if next(ctor_of) then
        for i = 1, cv.n do
            local cfull, cfile = cget(i, 'full'), cget(i, 'file')
            local cc = ctor_of[cfile]
            if cc then
                local recv, member
                if cfull then recv, member = tostring(cfull):match('^([%a_][%w_]*)%.([%w_]+)$')
                else
                    local b = fieldalias and fieldalias[cfile] and fieldalias[cfile][tostring(cget(i, 'callee'))]
                    if b and b.n == 1 then recv, member = b.recv, b.member end
                end
                local inst = recv and cc[recv]
                local vname = inst and inst.fields[member]
                if vname then
                    local fit, dup
                    for _, d in ipairs(exact[vname] or {}) do
                        if d.file == inst.host and (d.kind == 'function' or d.kind == 'method') then
                            if fit then dup = true end
                            fit = fit or d
                        end
                    end
                    -- (or CORRECTED: a name join that landed outside the host — `H.kids` on another file's M.kids —
                    -- read the member by its name; the table it is a member of says which function it is)
                    local cto = cget(i, 'to')
                    local cur = cto and node_index[cto]
                    if fit and not dup and fit.id ~= cto and (not cto or (cur and cur.file ~= inst.host)) then
                        cset(i, 'to', fit.id)
                        cset(i, 'inferred', true)
                        cset(i, 'refused', nil)
                        cset(i, 'ext', nil)
                        local cfn = cget(i, 'fn')
                        if cfn then
                            local cline = cget(i, 'line')
                            addref(cfn, fit.id, cget(i, 'at') or { start = { line = cline, char = 0 }, ['end'] = { line = cline, char = 0 } }, true)
                        end
                        n = n + 1
                    end
                end
            end
        end
    end
    if not next(fams) then return n end
    for i = 1, cv.n do
        local cfull, cfile = cget(i, 'full'), cget(i, 'file')
        local recv, member = nil, nil
        if cfull then recv, member = tostring(cfull):match('^([%a_][%w_]*)%.([%w_]+)$')
        else
            -- a BARE call through a field alias of the shared table (CART-1497): `local key = SHARED.key` in a part,
            -- `key(path)` — the member `key` of the family's table (the host's `PARTS = { key = key }` gives its local
            -- the alt key `PARTS.key`)
            local b = fieldalias and fieldalias[cfile] and fieldalias[cfile][tostring(cget(i, 'callee'))]
            if b and b.n == 1 then recv, member = b.recv, b.member end
        end
        local f = recv and of[cfile] and of[cfile][recv]
        if f then
            local fit, dup
            for file, name in pairs(f) do
                for _, d in ipairs(exact[name .. '.' .. member] or {}) do
                    if d.file == file then
                        if fit and fit.id ~= d.id then dup = true end
                        fit = fit or d
                    end
                end
            end
            local cto = cget(i, 'to')
            local cur = cto and node_index[cto]
            local outside = cur ~= nil and not f[cur.file]
            if fit and not dup and fit.id ~= cto and (not cto or outside) then
                cset(i, 'to', fit.id)
                cset(i, 'inferred', true)
                cset(i, 'refused', nil)
                cset(i, 'ext', nil)
                local cfn = cget(i, 'fn')
                if cfn then
                    local cline = cget(i, 'line')
                    addref(cfn, fit.id, cget(i, 'at') or { start = { line = cline, char = 0 }, ['end'] = { line = cline, char = 0 } }, true)
                end
                n = n + 1
            end
        end
    end
    return n
end

-- ★ THE PROFILE TYPES A RECEIVER (CART-1570, user 2026-10-08: "use a profile to make some callees known"). Within one
-- function, the methods called on one receiver name are evidence of its type: a member that exactly ONE type of the
-- active L2 profile declares, and that the language's own code never defines (`named_child`: TSNode's, and no Lua
-- file names it), types the receiver. Every still-REFUSED call on it whose member that type declares (`n:type()`, a
-- name ir.lua also defines) is then that type's member — EXTERNAL, typed-receiver, `inferred` (the member is the
-- profile's, the receiver is a hedge: a name rebound to another type in the same function breaks it). Two uniquely
-- owned members naming DIFFERENT types type nothing. A DISPOSITION: no edge is added, a wrong join is withdrawn.
local function resolve_receiver_type(cv, data, exact, tail, rtname)
    local P = require 'cartograph.spec.profile'
    -- (rtname: one runtime of a polyglot root's boundaries, CART-2108 — the pass runs once per runtime)
    rtname = rtname or data.profile
    local prof = rtname and P.load(rtname)
    if not (prof and prof.sigs and prof.lang) then return 0 end
    -- every TYPE a receiver could be: the profile's, its language's BASE profile's (luajit: string, file — a file
    -- handle is never mistyped as an nvim type for want of the competitor), and the project's own classes
    local members = {} -- type key -> { [member] = true }; profile types as `profile:<T>`
    local owners = {} -- member -> { n = owner count, one = an owner } over the profile types
    local function add_profile(sigs)
        for key, sig in pairs(sigs or {}) do
            local ty, m = tostring(key):match('^(.-)#(.+)$')
            -- (a METHOD only: a colon call reaches nothing else — `io#write` is the io namespace's function, and as a
            -- member it made `f:write(); f:close()` fit both `file` and `io`)
            if ty and type(sig) == 'table' and sig.method then
                local mk = 'profile:' .. ty
                members[mk] = members[mk] or {}
                members[mk][m] = true
                local o = owners[m]
                if not o then o = { n = 0, set = {} }; owners[m] = o end
                if not o.set[ty] then o.set[ty] = true; o.n = o.n + 1; o.one = ty end
            end
        end
    end
    add_profile(prof.sigs)
    local base = P.base_for(prof.lang)
    if base and base ~= rtname then local bp = P.load(base); add_profile(bp and bp.sigs) end
    for _, nd in ipairs(data.nodes or {}) do
        if (nd.kind == 'function' or nd.kind == 'method') and nd.file and elang_for(nd.file) == prof.lang then
            local owner, m = tostring(nd.name):match('^(.+):([%w_]+)$')
            if not owner then
                local o2, m2 = tostring(nd.name):match('^(.+)%.([%w_]+)$')
                local p1 = type(nd.params) == 'table' and nd.params[1]
                if type(p1) == 'table' then p1 = p1.name end
                if o2 and p1 == 'self' then owner, m = o2, m2 end
            end
            if owner then
                local tk = nd.file .. '::' .. owner
                members[tk] = members[tk] or {}
                members[tk][m] = true
            end
        end
    end
    local cget, cset = cv.get, cv.set
    local groups = {}
    for i = 1, cv.n do
        local file = cget(i, 'file')
        if cget(i, 'method') and file and elang_for(file) == prof.lang then
            local r = tostring(cget(i, 'full') or ''):match('^([%a_][%w_]*):')
            local fn = cget(i, 'fn')
            if r and fn then
                local k = fn .. '\0' .. r
                local g = groups[k]
                if not g then g = {}; groups[k] = g end
                g[#g + 1] = i
            end
        end
    end
    local n = 0
    -- (CART-1887: a call that already JOINED BY NAME — inferred — to a project def is withdrawn as well, and its site
    -- leaves the ref edge the join added; an edge left with no site goes. `c:named()` on a node had reached band.lua's
    -- Band:named, `n:named_child()` a test's mock of TSNode: 634 such on our tree. A matched join stays)
    local refidx, emptied
    local function unref(from, to, at)
        if not refidx then
            refidx = {}
            for _, e in ipairs(data.edges or {}) do if e.kind == 'ref' then refidx[e.from .. '\31' .. e.to] = e end end
        end
        local e = refidx[from .. '\31' .. to]
        if not (e and at) then return end
        for j = #e.at, 1, -1 do
            local x = e.at[j]
            if rawequal(x, at) or (atr.sl(x) == atr.sl(at) and atr.sc(x) == atr.sc(at)) then table.remove(e.at, j); break end
        end
        if #e.at == 0 then emptied = emptied or {}; emptied[e] = true end
    end
    for _, g in pairs(groups) do
        -- (1) a UNIQUELY OWNED member the language's code never defines names the type
        local ty, conflict
        local called = {}
        for _, i in ipairs(g) do
            local m = cget(i, 'callee')
            if m then called[m] = true end
            local o = m and owners[m]
            if o and o.n == 1 and not M._lang_any(exact[m], prof.lang) and not M._lang_any(tail[m], prof.lang) then
                if ty and ty ~= o.one then conflict = true end
                ty = ty or o.one
            end
        end
        if conflict then ty = nil end
        -- (2) else STRUCTURE: the ONE type — profile or project — declaring every member called on the receiver
        -- (`node:type()` + `node:named()`: TSNode; ir.lua's Mod has no `named`, band's Band no `type`). Only a
        -- PROFILE type answers here: typing a receiver as a project class would add an edge, not withdraw one
        if not ty and not conflict then
            local fit, nfit = nil, 0
            for tk, ms in pairs(members) do
                local all = true
                for m in pairs(called) do if not ms[m] then all = false; break end end
                if all then nfit = nfit + 1; fit = tk; if nfit > 1 then break end end
            end
            if nfit == 1 then ty = fit:match('^profile:(.+)$') end
        end
        if ty then
            for _, i in ipairs(g) do
                local m = cget(i, 'callee')
                -- (a REFUSED call is withdrawn from its wrong join; an unresolved one, already external, carries the
                -- type too — `n:parent()` has no project def, and a chain `local p = n:parent()` reads it, CART-1621)
                local cto = cget(i, 'to')
                if m and members['profile:' .. ty][m] and cto and cget(i, 'inferred') then
                    if cget(i, 'fn') then unref(cget(i, 'fn'), cto, cget(i, 'at')) end
                    cset(i, 'to', nil); cset(i, 'inferred', nil); cto = nil
                end
                if m and members['profile:' .. ty][m] and not cto then
                    cset(i, 'refused', nil)
                    cset(i, 'ext', { disp = 'external', why = 'typed-receiver', inferred = true, type = ty })
                    n = n + 1
                end
            end
        end
    end
    if emptied then
        local E, w = data.edges, 0
        for r = 1, #E do local e = E[r]; if not emptied[e] then w = w + 1; E[w] = e end end
        for r = #E, w + 1, -1 do E[r] = nil end
    end
    return n
end

--- ARITY OVERLOADS (CART-0676): a call refused `ambiguous` whose candidates are ALL overloads of the ONE class its
--- key names (`Class::m`) is decided by its ARGUMENT COUNT, in a language that declares this overload model
--- (spec.arity_overloads) and marks its varargs defs (spec.variadic_def -> node.variadic, whose params are the fixed
--- prefix). THE SOUND SUBSET, and only it:
---   · exactly one FIXED overload takes this count and no VARARGS one accepts it -> that overload;
---   · no fixed overload takes it and exactly one varargs overload accepts it (count >= its prefix) -> that one;
---   · anything else stays refused: a fixed AND a varargs overload both accepting the count is the trap (a varargs
---     def read as a fixed number is a fabricated resolution), and overloads differing only in parameter TYPE
---     (f(String) vs f(int)) share a count and keep refusing.
--- Only a COMPLETE candidate list is read (tsutil.complete): a truncated one may hide the real overload. A call
--- with a spread argument has no knowable count. A tail join across classes is never decided here — choosing by
--- arity between two classes would be guessing the receiver's type.
--- the ONE overload an argument count decides, among candidates the caller has already established are overloads of
--- ONE class (CART-0676's sound subset, shared with the return-type rounds — CART-1385): exactly one FIXED overload takes
--- the count and no VARARGS one accepts it, or no fixed one takes it and exactly one varargs one does (count >= its
--- prefix). A spread argument has no count; a synthesized member with no parameter list has no arity. -> node | nil
function M._arity_pick(cands, argv)
    if not argv then return nil end
    local argc = #argv
    for _, a in ipairs(argv) do if a.k == 'spread' then return nil end end
    local fixed, var = {}, {}
    for _, nd in ipairs(cands) do
        if nd.synth and nd.params == nil then return nil end
        local np = #(nd.params or {})
        if nd.variadic then
            if argc >= np then var[#var + 1] = nd end
        elseif argc == np then fixed[#fixed + 1] = nd end
    end
    return (#fixed == 1 and #var == 0 and fixed[1]) or (#fixed == 0 and #var == 1 and var[1]) or nil
end

--- ★ A LONE SAME-PACKAGE CANDIDATE THAT CANNOT TAKE THE CALL IS REFUSED (CART-2382, the user's ruling: "refuse a lone
--- same-package candidate whose arity cannot take the call; the refusal names the candidate and the mismatch; varargs
--- methods count as able to take extra arguments"). A call the package rule (or the name join's same-package
--- preference) linked to the ONLY method of that name in a class of the caller's own package — `isValid(file)` (1
--- argument) -> isValid(File, String, String, String) — is withdrawn when the count cannot fit: a fixed method whose
--- parameter count differs, a varargs one whose fixed prefix needs more. -> refused { rule = 'arity', cands = { id },
--- argc, arity } (`n+` for varargs). In a language declaring arity_overloads and class_by_package; a spread argument
--- or a member with no parameter list decides nothing. Returns 0: a withdrawal resolves nothing
function M._veto_arity(cv, data, node_index)
    local cget, cset = cv.get, cv.set
    local per -- (file \31 name) -> how many methods of that name the class's file declares
    local refidx, emptied
    local function unref(from, to, at)
        if not refidx then
            refidx = {}
            for _, e in ipairs(data.edges or {}) do if e.kind == 'ref' then refidx[e.from .. '\31' .. e.to] = e end end
        end
        local e = refidx[from .. '\31' .. to]
        if not (e and at) then return end
        for j = #e.at, 1, -1 do
            local x = e.at[j]
            if rawequal(x, at) or (atr.sl(x) == atr.sl(at) and atr.sc(x) == atr.sc(at)) then table.remove(e.at, j); break end
        end
        if #e.at == 0 then emptied = emptied or {}; emptied[e] = true end
    end
    local function dir(f) return f and (f:match('^(.*)/[^/]*$') or '') end
    for i = 1, cv.n do
        local to = cget(i, 'to')
        local t = to and node_index[to]
        local cfile = cget(i, 'file')
        local sp -- (not `cfile and elang_for(cfile)`: an `and` keeps ONE of a call's values, and the spec is the second)
        if cfile then sp = select(2, elang_for(cfile)) end
        if t and sp and sp.arity_overloads and sp.class_by_package and t.params ~= nil and t.name
            and t.name:find('::', 1, true) and dir(t.file) == dir(cfile) then
            if not per then
                per = {}
                for _, n in ipairs(data.nodes or {}) do
                    if (n.kind == 'function' or n.kind == 'method') and n.file and n.name then
                        local k = n.file .. '\31' .. n.name
                        per[k] = (per[k] or 0) + 1
                    end
                end
            end
            local argv = cget(i, 'argv')
            local spread = false
            for _, a in ipairs(argv or {}) do if a.k == 'spread' then spread = true end end
            if argv and not spread and per[t.file .. '\31' .. t.name] == 1 then
                local argc, np = #argv, #t.params
                if (t.variadic and argc < np) or (not t.variadic and argc ~= np) then
                    local cfn = cget(i, 'fn')
                    if cfn then unref(cfn, to, cget(i, 'at')) end
                    cset(i, 'to', nil); cset(i, 'inferred', nil); cset(i, 'tinf', nil)
                    cset(i, 'refused', { rule = 'arity', cands = { to }, n = 1, argc = argc,
                        arity = t.variadic and (np .. '+') or np })
                end
            end
        end
    end
    if emptied then
        local E, w = data.edges, 0
        for r = 1, #E do local e = E[r]; if not emptied[e] then w = w + 1; E[w] = e end end
        for r = #E, w + 1, -1 do E[r] = nil end
    end
    return 0
end

function M._resolve_arity(cv, node_index, addref)
    local cget, cset = cv.get, cv.set
    local n = 0
    for i = 1, cv.n do
        local r = cget(i, 'refused')
        local full = cget(i, 'full')
        -- (a SAMEFILE refusal is the same question when its candidates are overloads of ONE class: the full list rides
        -- beside the refusal, and same-named nested classes in one file are told apart by their path, CART-2121)
        local sf = type(r) == 'table' and r.rule == 'samefile'
        local cands = type(r) == 'table' and ((sf and SAMEALL[r]) or (tsutil.complete(r) and r.cands)) or nil
        if type(r) == 'table' and (r.rule == 'ambiguous' or sf) and full and cands then
            local _, sp = elang_for(cget(i, 'file'))
            local argv = sp and sp.arity_overloads and full:match('^[%w_$]+::[%w_$]+$') and cget(i, 'argv')
            if argv then
                local takes, same = {}, true
                -- (one class: the call's own path when it names one — candidates on ANOTHER path are another class's, not
                -- its overloads; without one, every candidate must share a path. A candidate with NO path (nil) is a
                -- member the spec could not place, and refuses the call)
                local cpath = sf and cget(i, 'cpath') or nil
                if cpath == '' then same = false end -- (the call is UNDECIDABLE: an anonymous body, a foreign qualifier)
                local path = cpath
                for _, id in ipairs(same and cands or {}) do
                    local nd = type(id) == 'table' and id or node_index[id]
                    if not (nd and nd.name == full) then same = false; break end
                    if sf and nd.cpath == nil then same = false; break end -- (a member the spec could not place)
                    -- (in a samefile refusal: an anonymous body's member, path '', is no candidate of a call outside that
                    -- body — an anonymous class's members are reachable only from inside it; a call naming its path takes
                    -- that path's candidates; one naming none needs every candidate on one path)
                    local take = not sf or (cpath and nd.cpath == cpath) or (not cpath and nd.cpath ~= '')
                    if take and sf and not cpath then
                        if path and nd.cpath ~= path then same = false; break end
                        path = nd.cpath
                    end
                    if take then takes[#takes + 1] = nd end
                end
                local pick = same and M._arity_pick(takes, argv) or nil
                if pick then
                    cset(i, 'to', pick.id)
                    cset(i, 'refused', nil)
                    local cfn = cget(i, 'fn')
                    if cfn then
                        local cline = cget(i, 'line')
                        addref(cfn, pick.id, cget(i, 'at') or { start = { line = cline, char = 0 },
                            ['end'] = { line = cline, char = 0 } }, false)
                    end
                    n = n + 1
                end
            end
        end
    end
    return n
end

--- A CLASS NAME IN TWO PACKAGES (CART-2074): a `Class::m` call refused `ambiguous` whose candidates are all `Class::m`
--- in DIFFERENT files — `u.foo()` with `U u` in package b, where a.U and b.U both declare foo() — is decided the way
--- Java decides which `U` the simple name means, in a language that declares this visibility (spec.class_by_package):
---   · the calling file's single-type IMPORT binding of the class name (`import a.U;`, the import edge's bind) -> the
---     file it resolves to;
---   · else the SAME PACKAGE: the candidate whose file sits in the calling file's directory AND is that class's own
---     top-level file (`U.java`) — a class NESTED in another top-level class of the package is not visible by its
---     simple name, so it is never picked by this rule.
--- One candidate in the chosen file -> resolved; several (overloads of the chosen class) -> the refusal is NARROWED to
--- them, for the arity pass after this one. A truncated candidate list, an import naming a file no candidate is in, or
--- no same-package top-level class decides nothing.
function M._resolve_class_package(cv, node_index, addref, edges)
    local cget, cset = cv.get, cv.set
    local n, bind_of = 0, nil
    for i = 1, cv.n do
        local r = cget(i, 'refused')
        local full = cget(i, 'full')
        local cls = full and full:match('^([%w_$]+)::[%w_$]+$')
        if cls and type(r) == 'table' and r.rule == 'ambiguous' and tsutil.complete(r) then
            local file = cget(i, 'file')
            local _, sp = elang_for(file)
            if sp and sp.class_by_package then
                local byfile, nfiles, same = {}, 0, true
                for _, id in ipairs(r.cands) do
                    local nd = node_index[id]
                    if not (nd and nd.name == full and nd.file) then same = false; break end
                    if not byfile[nd.file] then byfile[nd.file] = {}; nfiles = nfiles + 1 end
                    table.insert(byfile[nd.file], nd)
                end
                if same and nfiles >= 2 then
                    bind_of = bind_of or (M._binding_index(edges))
                    local pick = bind_of and bind_of[file] and bind_of[file][cls]
                    if not pick then
                        local dir = file:match('^(.*)/[^/]*$') or ''
                        for f in pairs(byfile) do
                            if (f:match('^(.*)/[^/]*$') or '') == dir and f:match('([^/]+)%.%w+$') == cls then pick = f end
                        end
                    end
                    local keep = pick and byfile[pick]
                    if keep and #keep == 1 then
                        cset(i, 'to', keep[1].id)
                        cset(i, 'refused', nil)
                        local cfn = cget(i, 'fn')
                        if cfn then
                            local cline = cget(i, 'line')
                            addref(cfn, keep[1].id, cget(i, 'at') or { start = { line = cline, char = 0 },
                                ['end'] = { line = cline, char = 0 } }, false)
                        end
                        n = n + 1
                    elseif keep then
                        local ids = {}
                        for _, nd in ipairs(keep) do ids[#ids + 1] = nd.id end
                        table.sort(ids)
                        cset(i, 'refused', { rule = 'ambiguous', cands = ids, n = #ids })
                    end
                end
            end
        end
    end
    return n
end

-- ★ A NAME A NAMED IMPORT BINDS IS THAT MEMBER OF THE TARGET (CART-0419). `import {N1, N2 as N3} from './a'` and
-- `const {N2: Q} = require('./c')` bind N1 / N3 / Q to members of an IN-TREE module; the edge says which (`members`,
-- from spec.import_members — the same reading CART-0804 gave a bare package's members). A bare call through such a
-- local resolves to the unique def of that member in the target file. Like field_alias, the binding is authoritative:
-- it fills a silent call and CORRECTS one the name join landed outside the bound module. Not when the call's own
-- function chain binds the name — a parameter or local declaration shadows the import — and not for a local two
-- imports of this file bind differently. Not `inferred`: the caller's import line names the member.
function M._resolve_import_member(cv, edges, tail, exact, addref, node_index, parent_fn)
    local mmap = {} -- file -> local -> { member, mod } | false (bound twice, differently)
    for _, e in ipairs(edges or {}) do
        if e.kind == 'import' and e.members and e.from and e.to then
            local m = mmap[e.from]; if not m then m = {}; mmap[e.from] = m end
            for l, mem in pairs(e.members) do
                local prev = m[l]
                if prev == nil then m[l] = { member = mem, mod = e.to }
                elseif prev and (prev.member ~= mem or prev.mod ~= e.to) then m[l] = false end
            end
        end
    end
    if not next(mmap) then return 0 end
    local cget, cset = cv.get, cv.set
    local n = 0
    for i = 1, cv.n do
        local cfile = cget(i, 'file')
        local m = cfile and mmap[cfile]
        local callee = m and tostring(cget(i, 'callee') or '')
        local b = callee and m[callee]
        local cfull = b and cget(i, 'full')
        if b and (cfull == nil or cfull == callee) then
            local fid = cget(i, 'fn')
            local fnn = fid and node_index[fid]
            local kind = fnn and callee_binding(callee, fnn, parent_fn)
            -- (a df-tracked local of the MODULE region is the import itself; anywhere else it is a shadow)
            local shadow = kind == 'higher-order' or kind == 'localdecl'
                or (kind == 'local' and fnn.kind ~= 'region' and fnn.kind ~= 'module')
            local fit, dup
            if not shadow then fit, dup = fit_in_file(tail, exact, b.member, b.mod) end
            local cto = cget(i, 'to')
            local cur = cto and node_index[cto]
            if fit and not dup and fit.id ~= cto and (not cto or (cur and cur.file ~= b.mod)) then
                cset(i, 'to', fit.id)
                cset(i, 'inferred', nil); cset(i, 'refused', nil); cset(i, 'ext', nil)
                if fid then
                    local cline = cget(i, 'line')
                    addref(fid, fit.id, cget(i, 'at') or { start = { line = cline, char = 0 },
                        ['end'] = { line = cline, char = 0 } }, nil)
                end
                n = n + 1
            end
        end
    end
    return n
end

local RESOLVE_PASSES = {
    { name = 'super', run = function (x)
        return resolve_super(x.cv, x.data.extends, x.exact, x.addref, x.node_index, x.data.edges) end },
    -- the receiver's CLASS keys a still-unresolved call (cpp, CART-2111); named `recv` so it stamps that provenance
    { name = 'recv', run = function (x)
        return M._resolve_recv_class(x.cv, x.exact, x.addref, x.tail,
            M._recv_env(x.data.fieldtypes, x.data.extends, x.data.typealiases, x.data.nodes)) end },
    { name = 'module_alias', run = function (x)
        return resolve_module_alias(x.cv, x.data.edges, x.exact, x.tail, x.addref,
            x.node_index, x.unparsed) end },
    { name = 'installer', run = function (x) -- `require('part')(M, …)`: the part's M IS the host's (CART-1493)
        return resolve_installer(x.cv, x.data.edges, x.exact, x.addref, x.node_index, x.data.fieldalias) end },
    { name = 'field_alias', run = function (x) -- `local f = mod.field` then bare f()
        return resolve_field_alias(x.cv, x.data.edges, x.exact, x.tail, x.addref,
            x.node_index, x.data.fieldalias) end },
    { name = 'reexport', run = function (x) -- `M.k = A.j`: a call of M.k reaches A's j (CART-1149)
        return M._reexport(x.cv, x.data, x.exact, x.tail, x.addref) end },
    { name = 'import_member', run = function (x) -- `import {N2 as N3} from './a'` then bare N3() (CART-0419)
        return M._resolve_import_member(x.cv, x.data.edges, x.tail, x.exact, x.addref, x.node_index, x.parent_fn) end },
    -- `local A = loader(); A.f()` / `F().f()`: the receiver is what a function RETURNS (CART-1406) — after the passes that
    -- link the producing calls (module_alias: `require('x').load`; import_member / field_alias: a bound loader)
    -- (WHOLE: a producing call and a filler's call sites sit in other files than the call they decide — an early-cutoff
    -- relink of one file must still see them, CART-2158)
    { name = 'loader', whole = true, run = function (x)
        return M._resolve_loader(x.cv, x.node_index, x.exact, x.tail, x.addref) end },
    { name = 'basis', whole = true, run = function (x)
        return M._resolve_basis(x.cv, x.node_index, x.exact, x.tail, x.addref)
    end },
    { name = 'chain_type', run = function (x)
        return resolve_chain_type(x.cv, x.exact, x.addref, x.node_index) end },
    { name = 'field_chain', run = function (x)
        return resolve_field_chain(x.cv, x.data.fieldtypes, x.data.edges, x.exact, x.tail, x.addref, x.node_index) end },
    { name = 'registry', run = function (x)
        return resolve_registry(x.cv, x.node_index, x.addref, x.scope_of, x.consts, x.exact) end },
    { name = 'reassign', run = function (x) -- REWRITE stage (see header)
        return resolve_reassign(x.cv, x.node_index, x.addref) end },
    -- ★ ARITY SEPARATES OVERLOADS OF ONE CLASS (CART-0676). Ahead of `returns`, because the return-type rounds need
    -- the base resolved: `getBean(X.class)` refused ambiguous between getBean(Class) and getBean(Class, String), so
    -- the shipped class-literal inference never ran, on cross_db's top unresolved callee (882 sites).
    -- (a class name in two packages is decided by import / package FIRST, CART-2074: what it narrows to one class's
    -- overloads, arity then decides)
    { name = 'class_package', run = function (x) return M._resolve_class_package(x.cv, x.node_index, x.addref, x.data.edges) end },
    { name = 'arity', run = function (x) return M._resolve_arity(x.cv, x.node_index, x.addref) end },
    { name = 'returns', run = function (x)
        local retn, rounds = resolve_returns(x.cv, x.node_index, x.exact, x.addref, x.data)
        x.ret_resolved, x.ret_rounds = retn, rounds
        return retn end },
    -- ★ THE FALLBACK FOR FIELD DEFERRALS (CART-1077): a `var.f.m()` the rounds could not type (an undeclared field, a
    -- generic or JDK field type), or a type-variable chain whose return flow did not settle, gets the name join it skipped, now, BEFORE every later pass, so they see the same
    -- state they always did. The same resolve() the first pass uses: identical to the old path for these calls.
    { name = 'field_fallback', run = function (x)
        if not x.resolve then return 0 end
        local cget, cset = x.cv.get, x.cv.set
        local n = 0
        for i = 1, x.cv.n do
            local rt = cget(i, 'rt')
            if rt and (rt.fld or rt.tv or rt.flow) and not cget(i, 'to') and not cget(i, 'refused') and not cget(i, 'ext') then
                local file = cget(i, 'file')
                local rname = cget(i, 'full') or cget(i, 'callee')
                M._RSELFNODE = rname and rname:sub(1, 5) == 'self.' and x.node_index and x.node_index[cget(i, 'fn') or ''] or nil -- (CART-2137)
                local target, inferred, refused, ext = M._self_field_settle(x.resolve(rname, file))
                M._RSELFNODE = nil
                if target then
                    local hedged = inferred or cget(i, 'hedge') ~= nil
                    cset(i, 'to', target.id)
                    cset(i, 'inferred', hedged or nil)
                    local cfn = cget(i, 'fn')
                    if cfn then
                        local cline = cget(i, 'line')
                        x.addref(cfn, target.id, cget(i, 'at') or { start = { line = cline, char = 0 },
                            ['end'] = { line = cline, char = 0 } }, hedged)
                    end
                    n = n + 1
                else
                    cset(i, 'refused', refused)
                    cset(i, 'ext', not refused and ext or nil)
                end
            end
        end
        return n end },
    { name = 'self', whole = true, run = function (x)
        -- data.selft_seed: a whole-graph self-type map carried into a PARTIAL call set
        -- (demand materialization). nil on every whole-graph path, so extract/relink
        -- are byte-identical — the gates are the proof.
        local r = resolve_self(x.cv, x.node_index, x.data.extends, x.exact, x.addref,
            x.data.selft_seed, x.scope_of)
        -- STAMP the map with the graph it describes. Without this, a consumer could
        -- carry a map left over from a DIFFERENT corpus in the same process — a stale
        -- self-type map is worse than none, since it types against foreign classes.
        M._selft_root = x.data.root
        return r end },
    { name = 'local_ctor', run = function (x)
        return resolve_local_ctor(x.cv, x.node_index, x.data.ctorbinds, x.data.smtclasses, x.data.extends, x.exact, x.addref) end },
    { name = 'ruby_ancestors', run = function (x)
        return resolve_ruby_ancestors(x.cv, x.data.ruby_anc, x.exact, x.addref, x.node_index, x.data.ruby_ctor) end },
    { name = 'interface', run = function (x)
        return resolve_interface(x.cv, x.data.implements, x.data.beans, x.data.extends, x.exact, x.addref, x.data) end },
    { name = 'local_callable', run = function (x)
        return resolve_local_callable(x.cv, x.node_index, x.exact, x.addref, x.parent_fn, x.data) end },
    -- DISPOSITION (not resolution): label std-aliased calls the resolvers left
    -- unresolved. Last, so it only speaks for genuine no-defs / refusals.
    { name = 'std_alias', run = function (x)
        return resolve_std_alias(x.cv, x.data.stdaliases) end },
    -- DISPOSITION too: a receiver the profile types withdraws the wrong join of its other members (CART-1570)
    -- (WHOLE: the project's classes compete for every receiver, so a subset — ts.relink's early cutoff — saw fewer
    -- competitors and typed `tree:root()` the full graph leaves refused: refresh-parity's step 13, CART-1571)
    { name = 'typed_receiver', whole = true, run = function (x)
        if x.data.profiles then
            local B = require 'cartograph.boundary'
            local n = 0
            for _, rt in ipairs(B.runtimes(B.from_data(x.data.profiles))) do
                n = n + resolve_receiver_type(x.cv, x.data, x.exact, x.tail, rt)
            end
            return n
        end
        return resolve_receiver_type(x.cv, x.data, x.exact, x.tail) end },
    -- a C++ name match the receiver's DECLARED class contradicts is withdrawn (CART-2114): LAST, so no later pass
    -- re-joins it by name; it returns 0 — a withdrawal resolves nothing
    { name = 'recv_veto', run = function (x)
        x.recv_vetoed = M._veto_recv(x.cv, x.data, x.node_index,
            M._recv_env(x.data.fieldtypes, x.data.extends, x.data.typealiases, x.data.nodes))
        return 0 end },
    -- a lone same-package candidate whose arity cannot take the call is withdrawn as an `arity` refusal (CART-2382): after
    -- every rung that links one, before anything reads the final answers; it returns 0 — a withdrawal resolves nothing
    { name = 'arity_veto', run = function (x) M._veto_arity(x.cv, x.data, x.node_index); return 0 end },
    -- a whole MODULE called through a global lazy namespace -> the module's __call (CART-1619): after every name rung, so
    -- it fills only what they left (the runtime's vim.iter(…) was marked external by the stdlib name rung)
    { name = 'lazy_global', run = function (x) return M._lazy_global(x.cv, x.data, x.addref) end },
    -- LINK, not resolution: an instance node's `inst` edge to the def its factory call resolved to (CART-1115). Last, so
    -- it reads every call's final answer; it resolves nothing
    { name = 'instance_link', run = function (x) return M._inst_link(x.cv, x.data) end },
}
M.RESOLVE_PASSES = RESOLVE_PASSES -- exposed for ablation/attribution + the gate

--- the mechanisms of qualify_call's 6th value that are RECEIVER TYPING (CART-0695): the key's class was inferred for
--- the receiver, not written at the call. `written` (a class the source names) and any other value are not
M.RECV_HOW = { binder = true, self = true, super = true, ctor = true, field = true, global = true }
--- ★ THROUGH A FIELD OF SELF, NOT SELF (CART-2137). `self.F….X(...)` calls what is STORED in self's field F, never a
--- method of self: AceHook keeps the ORIGINAL hooked function in `self.hooks[name]` and the module defines its
--- replacement handler under the same name, so Prat's `addon:ChatFrame_MessageEventHandler` calling
--- `self.hooks.ChatFrame_MessageEventHandler(...)` (the original) was tail-matched to ITSELF. A candidate that is a method
--- of the caller's own object (same file, same owner as the calling method) is therefore no candidate; another object's
--- method still is. M._RSELFNODE carries the calling function (the resolver is at the 60-upvalue limit).
function M._self_field_veto(name, n, fnnode)
    if not fnnode or not name:match('^self%.[%w_]+[%.%[:]') then return false end
    -- (Lua only, the ticket's population: python's `self.child.walk()` from Node.walk may well be Node.walk)
    if not (fnnode.file or ''):match('%.lua$') then return false end
    -- a DOT call on the stored value (`self.hooks.X(this, …)`, the object passed by hand) never reaches a COLON method
    -- (`function Owner:X`): with the caller's own handler gone, every other module's same-named hook handler was
    -- still a candidate and the ambiguous set collapsed onto one of them (Prat Timestamps.lua -> addon:AddMessage)
    if name:match('%.[%w_]+$') and (n.name or ''):match(':[%w_]+$') then return true end
    if n.file ~= fnnode.file then return false end
    local own = (fnnode.name or ''):match('^(.+)[:%.][%w_]+$')
    return own ~= nil and own == (n.name or ''):match('^(.+)[:%.][%w_]+$')
end
--- A VETO IS EVIDENCE, NOT A FILTER: a method that calls `self.F:X` / `self.hooks.X` under its OWN name X is a
--- delegation or a hook, and the callee is the wrapped object's member, usually outside the graph (a WoW frame's
--- SetPoint, the original hooked global). Letting the veto merely drop the caller's own candidate collapsed an ambiguous
--- set onto whatever remained (AceGUI `self.frame:SetPoint` -> a dropdown item's SetPoint). So once a candidate was
--- vetoed the call is REFUSED `blocked` with its candidates (the vetoed ones too), never bound by what is left.
function M._self_field_settle(target, inferred, refused, ext)
    local vetoed = M._RSELFVETOED
    M._RSELFVETOED = nil
    if not vetoed then return target, inferred, refused, ext end
    if target then vetoed[#vetoed + 1] = target end
    if refused and refused.cands then return nil, nil, refused, ext end
    return nil, nil, require('cartograph.spec.tsutil').refusal('blocked', vetoed), ext
end

--- 'recv' when the call's typed key itself matched its target exactly, else 'base'
function M._base_prov(how, full, to, exact, rkey, node_index)
    -- (rkey: the receiver-class key a spec recorded as a side fact — cpp's rcls::callee, CART-2111 — counts the same,
    -- and so does a target named `ns::<rkey>`: the class declared in a namespace, as the recv pass reads it)
    local key = rkey or full
    if how and M.RECV_HOW[how] and key and exact then
        for _, n in ipairs(exact[key] or {}) do
            if n.id == to then return 'recv' end
        end
        local nd = rkey and node_index and node_index[to]
        local sfx = rkey and ('::' .. rkey)
        if nd and nd.name and #nd.name > #sfx and nd.name:sub(-#sfx) == sfx then return 'recv' end
    end
    return 'base'
end

--- THE `recv` PASS (CART-2111): a call still UNRESOLVED whose receiver's class a spec recorded (c.rcls — cpp's declared
--- binder class / enclosing class) resolves to `<class>::<callee>` when exactly one definition of that key, in the
--- call's language, exists. ADDITIVE: it never touches a resolved call; an overload pair or a missing key leaves the
--- call as it was (an inherited method is the super pass's)
--- the C++ RECEIVER ENVIRONMENT shared by the recv pass and its veto (CART-2111..2116, CART-2114): the bases of a
--- class, a field receiver's declared class (inherited fields too), and a class name through its typedef / using alias
function M._recv_env(fieldtypes, extends, aliases, nodes)
    -- ★ THE BASES (CART-2116): child -> its parent list, from data.extends rows of C / C++ files only; a class named in
    -- two files with different base lists keys nothing (false). Walked level by level, nearest level answering
    local parents
    local function bases(c)
        if not parents then
            parents = {}
            local where = {}
            for _, e in ipairs(extends or {}) do
                local lang = e.file and elang_for(e.file)
                if (lang == 'cpp' or lang == 'c') and e.child and e.parent then
                    local p = parents[e.child]
                    if p == nil then parents[e.child] = { e.parent }; where[e.child] = e.file
                    elseif p and where[e.child] ~= e.file then parents[e.child] = false
                    elseif p then p[#p + 1] = e.parent end
                end
            end
        end
        return parents[c] or nil
    end
    local gmap, declared
    local function global_of(name)
        if not gmap then
            gmap, declared = {}, {}
            for _, nd in ipairs(nodes or {}) do
                -- (a TORN var is a declaration a damaged parse surfaced at file level — 7kaa's UnitArray::process local
                -- `Unit* unitPtr;` — never a global)
                if nd.kind == 'var' and nd.file and not nd.torn then
                    local l = elang_for(nd.file)
                    if l == 'cpp' or l == 'c' then
                        if nd.ctype then declared[nd.name] = true
                        else
                            local cur = gmap[nd.name]
                            local v = nd.tcls and { nd.tcls, nd.tptr or 0 } or false
                            if cur == nil then gmap[nd.name] = v
                            elseif not (cur and v and cur[1] == v[1] and cur[2] == v[2]) then gmap[nd.name] = false end
                        end
                    end
                end
            end
        end
        return gmap[name] or nil
    end
    local function global_ok(own)
        if own == '' then return true end
        global_of('') -- (builds `declared`)
        -- the owner and every ancestor declared in the tree, no ambiguous base list
        local seen, st = { [own] = true }, { own }
        while #st > 0 do
            local x = table.remove(st)
            if not declared[x] then return false end
            bases(x)
            local ps = parents and parents[x]
            if ps == false then return false end
            for _, p in ipairs(ps or {}) do if not seen[p] then seen[p] = true; st[#st + 1] = p end end
        end
        return true
    end
    -- (CART-2112) owner \31 field -> { ftype, ptr } from data.fieldtypes; two different declarations of one owner's field
    -- (same-named classes in two files) decide nothing — false
    local fmap
    local function field_type(rf)
        local own, fld, op = rf:match('^(.-)\31(.-)\31(.*)$')
        if not own then return nil end
        if not fmap then
            fmap = {}
            for _, f in ipairs(fieldtypes or {}) do
                if f.ptr ~= nil then
                    local k = f.typename .. '\31' .. f.field
                    local cur = fmap[k]
                    if cur == nil then fmap[k] = { f.ftype, f.ptr }
                    elseif cur and (cur[1] ~= f.ftype or cur[2] ~= f.ptr) then fmap[k] = false end
                end
            end
        end
        local t = own ~= '' and fmap[own .. '\31' .. fld] or nil
        if t == nil and own ~= '' then -- an INHERITED field: the nearest base declaring it, one per level (CART-2116)
            local level, seen = { own }, { [own] = true }
            for _ = 1, 8 do
                local nxt, hit = {}, nil
                for _, c in ipairs(level) do
                    for _, p in ipairs(bases(c) or {}) do
                        if not seen[p] then
                            seen[p] = true; nxt[#nxt + 1] = p
                            local ft = fmap[p .. '\31' .. fld]
                            if ft ~= nil then
                                if hit ~= nil then return nil end -- two bases declare it: ambiguous
                                hit = ft
                            end
                        end
                    end
                end
                if hit ~= nil then t = hit; break end
                if #nxt == 0 then break end
                level = nxt
            end
        end
        -- ★ A GLOBAL (CART-2119): no field of that name — in a free function (own '') or a member of a class whose whole
        -- chain the tree declares (members shadow globals, and an unknown base may hold the field) — is the ONE c / cpp
        -- module var so named, typed by its declaration (tcls / tptr)
        local glob = false
        if t == nil and global_ok(own) then t = global_of(fld); glob = t ~= nil end
        if not t then return nil end
        -- the operator must fit the declarator, as for a binder: `->` on a pointer, `.` on a value / reference
        if (op == '->') ~= (t[2] == 1) or (op == '.' and t[2] ~= 0) then return nil end
        return t[1], glob
    end
    -- (CART-2114) alias -> its target class: a non-pointer alias only (a pointer alias changes the operator a receiver
    -- needs), and one every row agrees on
    local amap
    local function unalias(c)
        if not c then return nil end
        if not amap then
            amap = {}
            for _, a in ipairs(aliases or {}) do
                if a.alias and a.target then
                    local cur = amap[a.alias]
                    local v = (a.ptr == 0) and a.target or false
                    if cur == nil then amap[a.alias] = v elseif cur ~= v then amap[a.alias] = false end
                end
            end
        end
        for _ = 1, 4 do
            local t = amap[c]
            if not t then break end
            c = t
        end
        return c
    end
    return { bases = bases, field_type = function (rf) local c, g = field_type(rf); return unalias(c), g end, unalias = unalias,
        parents_of = function (c) bases(c); return parents[c] end } -- (nil = no row, false = ambiguous)
end

--- ★ THE VETO (CART-2114): a call the name lookup resolved (`base`) into a METHOD of class T, whose receiver's class
--- C is known (a declared binder, the enclosing class, a field's type — through aliases), is withdrawn when T is
--- neither C, nor an ancestor of C, nor a descendant of C (a virtual override: the dynamic target is right). The
--- withdrawn call becomes external, typed by its receiver. NOT vetoed, because the relation is unknowable here:
--- a class with an ambiguous base list, a target whose ancestry leaves the tree (a base the project does not
--- define — it may derive from C through it), a constructor, and a target class that ENCLOSES the caller (a nested
--- class calls its outer class's members unqualified). Measured on luanti/src: IImage.fill had joined
--- MeshMakeData::fill, Client's bare free() CurlHandlePool::free
function M._veto_recv(cv, data, node_index, env)
    local cget, cset = cv.get, cv.set
    -- projclass: a class the tree has METHODS or bases of; declared: a class whose DECLARATION the tree holds (a C / C++
    -- type node, ctype) — only then is its base list known. 7kaa's root is src/ and its classes are declared in
    -- ../include: `Nation : public NationBase` is never seen, and reading that as "no bases" vetoed 616 right calls
    local projclass, declared
    local function index()
        projclass, declared = {}, {}
        for _, nd in ipairs(data.nodes or {}) do
            local k = nd.kind == 'method' and nd.name and nd.name:match('([%w_]+)::[%w_~]+$')
            if k then projclass[k] = true end
            if nd.kind == 'var' and nd.ctype and nd.file then
                local l = elang_for(nd.file)
                if l == 'cpp' or l == 'c' then declared[nd.name] = true end
            end
        end
        for _, e in ipairs(data.extends or {}) do if e.child then projclass[e.child] = true end end
    end
    local function project_class(c) if not projclass then index() end return projclass[c] end
    local function is_declared(c) if not declared then index() end return declared[c] end
    local function reaches(from, to) -- is `to` among from's ancestors? nil when the walk meets an ambiguous base list
        local seen, st = { [from] = true }, { from }
        while #st > 0 do
            local x = table.remove(st)
            local ps = env.parents_of(x)
            if ps == false then return nil end
            for _, p in ipairs(ps or {}) do
                if p == to then return true end
                if not seen[p] then seen[p] = true; st[#st + 1] = p end
            end
        end
        return false
    end
    local function leaves_tree(c) -- some ancestor of c is no project class (or an ambiguous list)
        local seen, st = { [c] = true }, { c }
        while #st > 0 do
            local x = table.remove(st)
            local ps = env.parents_of(x)
            if ps == false then return true end
            for _, p in ipairs(ps or {}) do
                if not project_class(p) then return true end
                if not seen[p] then seen[p] = true; st[#st + 1] = p end
            end
        end
        return false
    end
    local refidx, emptied
    local function unref(from, to, at)
        if not refidx then
            refidx = {}
            for _, e in ipairs(data.edges or {}) do if e.kind == 'ref' then refidx[e.from .. '\31' .. e.to] = e end end
        end
        local e = refidx[from .. '\31' .. to]
        if not (e and at and e.at) then return end
        for j = #e.at, 1, -1 do
            local x = e.at[j]
            if rawequal(x, at) or (atr.sl(x) == atr.sl(at) and atr.sc(x) == atr.sc(at)) then table.remove(e.at, j); break end
        end
        if #e.at == 0 then emptied = emptied or {}; emptied[e] = true end
    end
    local n = 0
    for i = 1, cv.n do
        local to = cget(i, 'prov') == 'base' and cget(i, 'to')
        if to then
            local how = cget(i, 'qhow')
            local C = (how == 'binder' or how == 'self') and env.unalias(cget(i, 'rcls')) or nil
            if not C and cget(i, 'rfld') then C = env.field_type(cget(i, 'rfld')) end
            local tn = C and node_index[to]
            local T = tn and tn.kind == 'method' and tn.name and tn.name:match('([%w_]+)::[%w_~]+$')
            local callee = cget(i, 'callee')
            if T and T ~= C and T ~= callee then
                local cfn = cget(i, 'fn')
                local fnn = cfn and node_index[cfn]
                local encl = fnn and fnn.name and ('::' .. fnn.name):find('::' .. T .. '::', 1, true)
                local up, down = reaches(C, T), reaches(T, C)
                -- (C's bases are known when the tree declares C; a C the tree only has methods of is a project class
                -- declared elsewhere — unknown. A C the tree neither declares nor implements is a library type)
                local cknown = is_declared(C) or not project_class(C)
                if not encl and cknown and is_declared(T) and up == false and down == false and not leaves_tree(T) then
                    if cfn then unref(cfn, to, cget(i, 'at')) end
                    cset(i, 'to', nil); cset(i, 'prov', nil); cset(i, 'inferred', nil)
                    cset(i, 'ext', { disp = 'external', why = 'typed-receiver', inferred = true, type = C })
                    n = n + 1
                end
            end
        end
    end
    if emptied then
        local E, w = data.edges, 0
        for r = 1, #E do local e = E[r]; if not emptied[e] then w = w + 1; E[w] = e end end
        for r = #E, w + 1, -1 do E[r] = nil end
    end
    return n
end

function M._resolve_recv_class(cv, exact, addref, tail, env)
    local cget, cset = cv.get, cv.set
    local n = 0
    local bases, field_type = env.bases, env.field_type
    for i = 1, cv.n do
        local rc = not cget(i, 'to') and env.unalias(cget(i, 'rcls'))
        local rf = not rc and not cget(i, 'to') and cget(i, 'rfld')
        local byfield, glob = false, false
        if rf then rc, glob = field_type(rf); byfield = rc ~= nil end
        if rc then
            local file = cget(i, 'file')
            local callee = tostring(cget(i, 'callee'))
            local clang = elang_for(file)
            -- the definitions of `<c>::<callee>`, the language's: exact, or (a class declared in a NAMESPACE names its
            -- methods `ns::Cls::m`, and a binder written inside the namespace says `Cls`) a name ENDING in ::Cls::m
            local function defs_of(c)
                local k = c .. '::' .. callee
                local cs = exact[k]
                if not cs and tail and tail[callee] then
                    local sfx = '::' .. k
                    for _, nd in ipairs(tail[callee]) do
                        if nd.name and #nd.name > #sfx and nd.name:sub(-#sfx) == sfx then
                            cs = cs or {}
                            cs[#cs + 1] = nd
                        end
                    end
                end
                return cs and M._lang_list(cs, clang) or {}
            end
            local cands = defs_of(rc)
            if #cands == 0 then
                -- ★ INHERITED (CART-2116): the nearest base level defining it, exactly once (two bases at one level that
                -- both define it refuse, as C++'s own lookup does)
                local level, seen = { rc }, { [rc] = true }
                for _ = 1, 8 do
                    local nxt, found, have = {}, {}, {}
                    for _, c in ipairs(level) do
                        for _, p in ipairs(bases(c) or {}) do
                            if not seen[p] then
                                seen[p] = true; nxt[#nxt + 1] = p
                                for _, nd in ipairs(defs_of(p)) do
                                    if not have[nd.id] then have[nd.id] = true; found[#found + 1] = nd end
                                end
                            end
                        end
                    end
                    if #found > 0 or #nxt == 0 then cands = found; break end
                    level = nxt
                end
            end
            if cands and #cands == 1 then
                cset(i, 'to', cands[1].id)
                cset(i, 'refused', nil)
                cset(i, 'ext', nil)
                if byfield then cset(i, 'qhow', glob and 'global' or 'field') end
                local cfn = cget(i, 'fn')
                if cfn then
                    local cline = cget(i, 'line')
                    addref(cfn, cands[1].id, cget(i, 'at') or { start = { line = cline, char = 0 },
                        ['end'] = { line = cline, char = 0 } }, false)
                end
                n = n + 1
            end
        end
    end
    return n
end

-- run the pipeline over a ctx; returns the total count resolved. THE one place
-- the pass order lives — extract runs it over the full call set, relink over
-- the touched subset (ctx.consts differs: extract folds const keys, relink nil).
local function run_resolve_passes(ctx)
    -- CALL ACCESS is representation-neutral (callview, the record-fold PEAK arc):
    -- INDEX-FORM over the columnar store when the parent holds one (ctx.data.
    -- _callstore — no records, no proxies), else raw records (the default path,
    -- byte-identical). Each pass reads/writes through this cv instead of an
    -- `ipairs(calls)` over record handles. [[cartograph-record-fold-arc]]
    local cv = require('cartograph.callview').of(ctx.data)
    ctx.cv = cv
    local cget, cset = cv.get, cv.set
    -- PROVENANCE (the by_prov axis, [[cartograph-provenance-surfacing]]): stamp
    -- c.prov = which stage landed the resolution. This is the pipeline memo's
    -- "ablation = free attribution" — the ONE driver, so attribution is a diff
    -- of the resolved set, no per-pass return-contract change. FIRST-resolver-
    -- wins: anything already resolved when the pipeline starts rode the base
    -- exact/name-match resolution ('base'); each pass then claims the calls it
    -- newly resolves (c.to now set, prov still unstamped). A later REWRITE
    -- (reassign) that retargets an already-attributed call does NOT re-stamp —
    -- prov names who first linked it. (Minting stamps 'stdlib' at mint time.)
    -- ★ `base` SPLITS (CART-0695): an exact match on a key the spec QUALIFIED FROM A TYPE it inferred for the receiver
    -- (qualify_call's mechanism, c.qhow: a binder's declared type, the enclosing class of an implicit this / self /
    -- super, a `new T()` receiver) is `recv`; a bare name match, a class the source WROTE (`T::m`, `Class.m()`) and a
    -- typed key that missed exact and landed by its tail stay `base`. Decided here, once, for extract and relink alike
    local exact = ctx.exact
    for i = 1, cv.n do
        local to = cget(i, 'to')
        if to and not cget(i, 'prov') then
            local rc = cget(i, 'rcls')
            cset(i, 'prov', M._base_prov(cget(i, 'qhow'), cget(i, 'full'), to, exact,
                rc and (rc .. '::' .. tostring(cget(i, 'callee'))) or nil, ctx.node_index))
        end
    end
    local n = 0
    -- ★ A PASS THAT READS THE WHOLE CALL POPULATION (`whole = true`) gets the whole graph's calls even when the
    -- driver handed a SUBSET (ts.relink's early cutoff, CART-1439): its evidence is global — resolve_self's type map
    -- reads ABSENCE as positive evidence, so a subset types more than the whole graph does (refresh-parity's third
    -- difference: a `self:walk` the full graph refuses as ambiguous). The pass then resolves over every call, as the
    -- full relink would; the rest see only the subset.
    local whole_data = ctx.whole_data
    -- ★ NO PASS RESOLVES A CALL TO AN ANONYMOUS BODY'S MEMBER FROM OUTSIDE THAT BODY (CART-2124): the base sites veto it
    -- (M._anon_veto); a pass's reference to one is not added, and the call is refused `blocked` below, as the base's is
    local nidx, raw_addref = ctx.node_index, ctx.addref
    local function anon_out(to, file, at) local t = nidx and nidx[to]; return t and t.cpath == '' and M._anon_veto(t, file, at) end
    if raw_addref and nidx then
        ctx.addref = function (from, to, at, ...)
            if anon_out(to, from and from:match('^(.-)::'), at) then return end
            return raw_addref(from, to, at, ...)
        end
    end
    for _, p in ipairs(RESOLVE_PASSES) do
        local saved_cv, saved_data = ctx.cv, ctx.data
        if p.whole and whole_data then ctx.data = whole_data; ctx.cv = require('cartograph.callview').of(whole_data) end
        n = n + (p.run(ctx) or 0)
        local pcv = ctx.cv
        ctx.cv, ctx.data = saved_cv, saved_data
        for i = 1, pcv.n do
            local to = pcv.get(i, 'to')
            if to and not pcv.get(i, 'prov') then
                local veto = anon_out(to, pcv.get(i, 'file'), pcv.get(i, 'at'))
                if veto then
                    pcv.set(i, 'to', nil); pcv.set(i, 'inferred', nil); pcv.set(i, 'refused', veto)
                    n = n - 1
                else
                    pcv.set(i, 'prov', p.name)
                end
            end
        end
    end
    ctx.addref = raw_addref
    M._wrapper_imports(ctx.whole_data or ctx.data, ctx.cv, nidx) -- (includers by their bodies, CART-2126)
    return n
end
M._run_resolve_passes = run_resolve_passes

-- ★ AN INCLUDER'S CALLS ARE INCLUDES (CART-2126). A function whose body includes a path ending in one of its own
-- parameters (spec.def_includes -> node.incl) includes, at each call RESOLVED to it, that path with the call's
-- literal argument in the parameter's place. mantis's 2,823 require_api('x.php') sites had their edge from the verb's
-- NAME (import_call_like, via = 'loader-name'); the body proves the verb an includer and says which parameter, and
-- plugin_require_api (no require_* name) gets its sites. The path resolves as a folded include does (M._fold_target):
-- exact under a rooted prefix (`__DIR__ . '/lib/'`), a hedged unique tail under an unknown one (require_api's
-- `$g_core_path` is a global) — via = 'path-tail', the hedge now naming the PATH, not the verb.
-- Runs after resolution on the WHOLE graph (both drivers: a slice extract skips the passes and relink runs them
-- globally): the body and the calls sit in different files. An edge the name heuristic minted at the same call line is
-- UPGRADED in place; an edge already there is not added twice (relink runs this again). A name-matched edge at a call
-- whose body is no includer is LEFT: a body may hand its parameter to another wrapper, which is not modelled here.
function M._wrapper_imports(data, cv, node_index)
    if not (data and cv and node_index and data.edges) then return 0 end
    local cget = cv.get
    local sigs = false
    for _, nd in pairs(node_index) do if nd.incl then sigs = true; break end end
    if not sigs then return 0 end
    -- (MAY a function include? its own include (incl.i), or a call it makes that may — an unresolved call that is not
    -- the language's vocabulary is unknown, so may; a cycle may. Only a body with no include whose every call is a
    -- builtin or a function that provably cannot include is `false`: mantis's require_css, which records a stylesheet)
    local outc = {}
    for i = 1, cv.n do
        local f = cget(i, 'fn')
        if f then local l = outc[f]; if not l then l = {}; outc[f] = l end; l[#l + 1] = i end
    end
    local memo = {}
    local function may(id)
        if memo[id] ~= nil then return memo[id] end
        local nd = node_index[id]
        if not (nd and nd.incl) or nd.incl.i or not nd.incl.noinc then memo[id] = true; return true end
        memo[id] = true -- (in progress: a cycle may)
        local res = false
        for _, ci in ipairs(outc[id] or {}) do
            local t = cget(ci, 'to')
            if t then if may(t) then res = true; break end
            else
                -- (only the language's own vocabulary / a stdlib member cannot include: `no-def` is a function this
                -- tree does not define — a library's, which may. A builtin that runs a CALLBACK (call_user_func) is
                -- an indirection not modelled here)
                local x = cget(ci, 'ext')
                if not (x and (x.why == 'vocab' or x.disp == 'stdlib')) then res = true; break end
            end
        end
        memo[id] = res
        return res
    end
    local drop = {}
    local importable = {}
    for _, nd in ipairs(data.nodes or {}) do if nd.kind == 'module' and nd.file then importable[nd.file] = true end end
    local function line_of(at) return at and atr.sl(at) or nil end -- (packed after ingest, a table before)
    local byline, have = {}, {}
    for k, e in ipairs(data.edges) do
        if e.kind == 'import' then
            local l = line_of(e.at and e.at[1])
            if l then
                have[e.from .. '\31' .. e.to .. '\31' .. l] = true
                if e.via == 'loader-name' then
                    local key = e.from .. '\31' .. l
                    local b = byline[key]; if not b then b = {}; byline[key] = b end
                    b[#b + 1] = k
                end
            end
        end
    end
    local n = 0
    for i = 1, cv.n do
        local to = cget(i, 'to')
        local nd = to and node_index[to]
        local sig = nd and nd.incl
        if sig and not sig.i and not may(to) then
            -- (the name said loader, the body says it includes nothing: the edge at this call line goes)
            local l = line_of(cget(i, 'at')) or cget(i, 'line')
            local ex = l and byline[cget(i, 'file') .. '\31' .. l]
            if ex and #ex == 1 then drop[ex[1]] = true; byline[cget(i, 'file') .. '\31' .. l] = nil; n = n + 1 end
        elseif sig and sig.i then
            local argv = cget(i, 'argv')
            local a = argv and argv[sig.i]
            local _, sp = elang_for(nd.file)
            if a and a.k == 'lit' and type(a.v) == 'string' and a.v ~= '' and sp and sp.include_path then
                local file, at = cget(i, 'file'), cget(i, 'at')
                local t, inf = M._fold_target(sp.include_path(sig, a.v), importable)
                local l = line_of(at) or cget(i, 'line')
                if t and t ~= file and l then
                    local via = inf and 'path-tail' or nil
                    local ex = byline[file .. '\31' .. l]
                    if ex and #ex == 1 then
                        local e = data.edges[ex[1]]
                        e.to, e.inferred, e.via = t, inf or nil, via
                        byline[file .. '\31' .. l] = nil
                        have[file .. '\31' .. t .. '\31' .. l] = true
                        n = n + 1
                    elseif not have[file .. '\31' .. t .. '\31' .. l] then
                        data.edges[#data.edges + 1] = { from = file, to = t, kind = 'import',
                            inferred = inf or nil, via = via, at = { at } }
                        have[file .. '\31' .. t .. '\31' .. l] = true
                        n = n + 1
                    end
                end
            end
        end
    end
    if next(drop) then
        local keep = {}
        for k, e in ipairs(data.edges) do if not drop[k] then keep[#keep + 1] = e end end
        for k = #data.edges, 1, -1 do data.edges[k] = nil end
        for k, e in ipairs(keep) do data.edges[k] = e end
    end
    return n
end -- (the driver, for a spec that runs a probe pass through it, CART-2124)

-- leading lines that BELONG to a def — comments, decorators,
-- attributes, annotations: what must travel with its text when an
-- edit verb moves it. Keyed by effective language.
local ATTACH = {
    lua = { '^%s*%-%-' },
    haskell = { '^%s*%-%-' },
    erlang = { '^%s*%%' },   -- `%` and the `%%`/`%%%` doc conventions all start `%`
    scheme = { '^%s*;' },
    c = { '^%s*//', '^%s*/%*', '^%s*%*' },
    cpp = { '^%s*//', '^%s*/%*', '^%s*%*' },
    javascript = { '^%s*//', '^%s*/%*', '^%s*%*', '^%s*@' },
    php = { '^%s*//', '^%s*#', '^%s*/%*', '^%s*%*' },
    ruby = { '^%s*#' },
    java = { '^%s*//', '^%s*/%*', '^%s*%*', '^%s*@' },
    go = { '^%s*//' },
    rust = { '^%s*//', '^%s*/%*', '^%s*%*', '^%s*#%[' },
    python = { '^%s*#', '^%s*@' },
    zig = { '^%s*//' },
    odin = { '^%s*//' },
}

function M.attach_pats(file)
    local lang = elang_for(file)
    return lang and ATTACH[lang] or {}
end

--- The annotation tag-line pattern for `file`, or nil where the language declares
--- none — which is the honest answer for "this file has no annotations we can
--- read", NOT "this file has none" (CART-0240).
function M.annot_tag(file)
    local lang, spec = elang_for(file)
    return lang and spec and spec.annot_tag or nil
end

-- the effective language, for verbs that need a hazard decision
function M.lang_of(file)
    return (elang_for(file))
end

-- the grammar a re-parse of `file` must use (typescript for .ts, not the
-- javascript family lang) — see parse_lang_for. Callers that RE-PARSE for
-- analysis (lens flow, forms) parse with this and resolve with lang_of's spec.
function M.parse_lang(file)
    return parse_lang_for(file)
end

--- The PACKAGE a raw import specifier names, or nil when the specifier is a path.
--- `'lodash/fp'` -> `lodash`, `"@scope/pkg/sub"` -> `@scope/pkg`; a leading dot, a
--- leading slash or a protocol is a path and answers nil.
---
--- ★ EXPORTED BECAUSE TWO READERS NEED THE SAME RULE (CART-0804). The import loop
--- asks it to bind a local name to a package; `tools/npmdistill.lua` asks it to
--- rank which packages a corpus actually imports, so it fetches the surface the
--- code demands instead of the first N package names alphabetically. A second
--- copy of this rule in the distiller would be a second copy of every future bug
--- in it — the copied-walker lesson, applied before the copy exists.
function M.bare_package(rawpath)
    if type(rawpath) ~= 'string' then return nil end
    local s = rawpath:gsub('^["\']', ''):gsub('["\']$', '')
    if s == '' or s:match('^%.') or s:match('^/') or s:match('^%a+:') then
        return nil
    end
    return s:match('^(@[%w%-%._]+/[%w%-%._]+)') or s:match('^([%w%-%._]+)')
end

--- Is this file a CONTAINER (one file, several language regions — vue/svelte SFC)?
---
--- ★ EXPORTED BECAUSE `parse_lang` ANSWERS FOR A CONTAINER AND THE ANSWER IS A TRAP
--- (CART-0410). `parse_lang('App.vue')` returns `javascript` — correct for "which
--- grammar parses the SCRIPT REGION", and catastrophic for a caller that reads it as
--- "parse this FILE as javascript": an SFC's template and style are not JS, so a
--- whole-file re-parse invents structure the way parsing a blade template as php does
--- (see lang_for's ext_disclaim comment — same defect, one layer up).
--- A caller that re-parses WHOLE FILES must exclude containers; extraction does not,
--- because it walks the injection regions instead.
function M.is_container(file)
    return file ~= nil and container_for(file) ~= nil
end

-- a NEW file's obligatory first lines (extract-module creates files)
function M.file_header(file)
    if elang_for(file) == 'php' then return { '<?php', '' } end
    return {}
end

-- the module idiom (extract-module, CART-0542): which file-local name `lines`
-- bind as this file's module table, and the prologue/epilogue a NEW file needs
-- to bind the same one. nil when this language's spec declares no idiom --
-- absence is NOT DECLARED, and every caller must read it as "disclose, do not
-- write" (spec/contract.lua names who has opted in, and why the rest have not).
function M.module_table(file, lines)
    local _, spec = elang_for(file)
    if not (spec and spec.module_table) then return nil end
    return spec.module_table(lines)
end

function M.module_scaffold(file, name)
    local _, spec = elang_for(file)
    if not (spec and spec.module_scaffold) then return nil end
    return spec.module_scaffold(name)
end

-- the import line a file would use to reach `dest`, and its alias —
-- nil when this language's wiring is not mechanically writable.
--
-- ★★★ `ctx` IS WHAT MAKES THE MODULE PATH RIGHT, AND IT WAS MISSING (CART-0917).
-- A language may resolve dotted module names from a PACKAGE ROOT (nvim: `lua/`),
-- and that root is DECLARED in the ecosystem, marker-gated on the layout actually
-- being present. The read side has consulted it since the declaration existed;
-- this hook took only `dest`, so it could not, and emitted
-- `require 'lua.cartograph.x'` for `lua/cartograph/x.lua` — a path that resolves
-- to nothing from runtimepath. Passing the context lets the SAME declaration
-- answer in both directions instead of the write side guessing.
-- ⚠ `ctx` IS OPTIONAL AND ITS ABSENCE IS NOT A ROOT-LESS ANSWER: without it the
-- spec cannot run the marker gate, so it must fall back to the path-as-written.
-- Every in-tree caller passes one; the fallback exists for a caller with no store.
function M.import_line(from_file, dest, ctx)
    local _, spec = elang_for(from_file)
    if not (spec and spec.import_line) then return nil end
    return spec.import_line(dest, ctx)
end

--- build the context `import_line` needs from a store's own two facts. The file
--- SET is what the marker gate iterates; the store keeps an array, and handing
--- the array straight in would iterate integer keys and raise on the first match.
--- @return table ctx
function M.import_ctx(root, files)
    local set = {}
    for _, f in ipairs(files or {}) do set[f] = true end
    return { root = root, files = set }
end

-- the rebind / export / dead-import hooks a move writes through (CART-1146, CART-1147); nil = not declared
function M.local_bind(file, name, expr)
    local _, spec = elang_for(file)
    return spec and spec.local_bind and spec.local_bind(name, expr) or nil
end
function M.member_export(file, tbl, name)
    local _, spec = elang_for(file)
    return spec and spec.member_export and spec.member_export(tbl, name) or nil
end
function M.import_alias(file, line)
    local _, spec = elang_for(file)
    return spec and spec.import_alias and spec.import_alias(line) or nil
end

-- patterns matching this file's import lines (new-import placement)
function M.import_pats(file)
    local _, spec = elang_for(file)
    return spec and spec.import_pats or nil
end

-- ── body-descent (browser) ────────────────────────────────────────────────
-- The block/scope nodes whose named children ARE statements (imperative
-- langs), and the clause wrappers a block hides behind (else/elif/case…).
-- Used to walk ONE level of nesting into a compound statement.
local SUBSTMT_BLOCKS = {
    block = true, compound_statement = true, statement_block = true,
    -- go's statement_list (tree-sitter-go 2346a3a): the wrapper between a block or case and its statements, so a
    -- block holding only it flattens and a case's body is found through it (go-only node type)
    statement_list = true,
    suite = true, do_block = true, declaration_list = true,
    field_declaration_list = true, class_body = true, switch_body = true,
    -- php/java `switch_block`, rust `match_block`; ruby's `then` is the BODY
    -- wrapper of a when/if — a block, not a clause, its children ARE the
    -- statements — and `body_statement` is a ruby method's body.
    switch_block = true, match_block = true, ['then'] = true,
    body_statement = true,
    -- zig (and `struct_declaration` is odin's spelling too), from the navigation
    -- census (CART-0463). zig's grammar wraps a body TWICE -- `if_statement >
    -- block_expression > block` -- and names a container declaration as the VALUE of a
    -- variable declaration: `const S = struct { ... }`. Both read as blocks here, and
    -- the wrapper flattens because emit_block collapses a block whose only remaining
    -- child is another block.
    -- NOT `enum_declaration`: JAVA SPELLS ITS ENUM THAT WAY TOO, and there the node
    -- holds modifiers and a name beside its enum_body, so opening it would put a
    -- `Foo` row and a body row where a member list belongs. zig's enum members stay
    -- unreachable for now (60 traps, filed) rather than trading a silence for junk.
    block_expression = true, labeled_type_expression = true,
    struct_declaration = true, union_declaration = true, opaque_declaration = true,
    -- java's FOUR OTHER bodies (CART-0459). `class_body` was here from the start and
    -- the rest never were, so a CONSTRUCTOR's statements -- 79 traps in 40 files of
    -- elasticsearch, the largest single java cause -- had no route in at all, while the
    -- method beside it worked.
    constructor_body = true, enum_body = true, interface_body = true,
    annotation_type_body = true,
    -- rust's enum body (CART-0464): the same shape as java's enum_body, rust's alone across the 45 grammars. Without
    -- it an enum descended into nothing — ripgrep 14 traps, and a struct-like variant's fields behind them.
    enum_variant_list = true,
}
-- A block whose children belong to the ENCLOSING list rather than to a row of their own:
-- java's enum_body holds `enum_body_declarations` beside its constants, and that node is
-- pure grammar -- a row for it would read as a second copy of the methods below it. This
-- is deliberately a named set and not a general rule: splicing every block-inside-a-block
-- would dissolve a bare `{ }` scope in c++ into its parent, which is a real construct.
local SPLICE_BLOCKS = { enum_body_declarations = true }
-- a pure statement WRAPPER that starts on the row of its first statement but is never itself the statement: position
-- mode descends into it (go's statement_list, tree-sitter-go 2346a3a; the only grammar of the 18 with that node type)
local STMT_WRAPPERS = { statement_list = true } -- go
-- Named children of a block that are NOT statements. ruby's do_block carries its
-- `|x|` parameter list beside the body; the parameters have a home in the detail lens
-- and the signature, not in a list of statements.
-- A label hangs BESIDE the thing it labels, in four spellings: zig `block_label`
-- (`outer:` / `blk:`), c and cpp `statement_identifier`, go `label_name`. Java spells
-- it plain `identifier` and is deliberately NOT here -- ruby's bare `private` is an
-- identifier that IS a statement, and this set is consulted for every language.
-- (No field name to lean on either: only c/cpp declare `label:`, probed.)
local PARAM_SKIP = { block_parameters = true, block_label = true,
    statement_identifier = true, label_name = true }
local SUBSTMT_CLAUSES = {
    else_statement = true, elseif_statement = true, else_clause = true,
    elif_clause = true, catch_clause = true,
    finally_clause = true, do_statement = true,
    case_statement = true, switch_case = true,
    -- php AND odin spell the `elseif` KEYWORD `else_if_clause`, one underscore
    -- away from the `elseif_clause` this table once held (no installed grammar has it, dropped by CART-2384);
    -- ruby spells it `elsif`. Both were
    -- absent, so those branches' bodies had no descent route, and both were found
    -- by navcensus (CART-0458) rather than by reading the table — which is the
    -- point: a name set is only as complete as the last person to edit it.
    else_if_clause = true, elsif = true,
    -- python's `except`, and PEP 654's `except*` (probed: the node is
    -- `except_group_clause`). Its `else_clause` and `finally_clause` were already here
    -- under names it happens to SHARE with other grammars, so a try statement showed
    -- its body, its else and its finally and silently dropped every HANDLER — the one
    -- and only python cause in the census (CART-0460).
    -- @langs-ok except_group_clause: a tree-sitter-python VERSION's name for `except*` (probed then); the installed
    -- python parses `except*` as except_clause, so it is an alias for another grammar version, not a dead name
    except_clause = true, except_group_clause = true,
}
-- A CASE is a place you GO, not a wrapper to see through: it stays ONE form of
-- its own (so a switch reads as its arms) and its body statements are its DIRECT
-- children — `case 1: g(); break;` has no block between them. Checked BEFORE the
-- clause set, which two of these are also in.
-- NB langaudit cannot fence this: it reads `x:type() == 'literal'` comparisons,
-- and a TABLE of node types is correct-by-construction to it. The attribution on
-- each line is the only record of which grammar the name came from.
local SUBSTMT_CASES = {
    case_statement = true, default_statement = true,             -- php, c, cpp
    switch_case = true, switch_default = true,                   -- js/ts, zig, odin
    switch_block_statement_group = true, switch_rule = true,      -- java (`:` and `->`)
    expression_case = true, type_case = true, default_case = true, -- go
    match_arm = true,                                            -- rust
    when = true, ['else'] = true,                                -- ruby
    case_clause = true,                                          -- python
}
-- Wrappers a compound form hides behind in expression-oriented grammars: rust's
-- `match` is an EXPRESSION, so a bare `match x { … }` statement is an
-- expression_statement around a match_expression and the arms sit two levels
-- down. Seen THROUGH; never a form of their own.
-- zig's labeled_statement wraps BOTH a labeled loop (`outer: for (...) |i| {`) and a
-- plain braced block (an `else { }` parses as a labeled_statement with no label), and
-- transparent answers for both: as a child it is kept as the LABEL row, and descending
-- that row unwraps past the label to the loop or the block.
local SUBSTMT_TRANSPARENT = { expression_statement = true, match_expression = true,
    labeled_statement = true }
-- Where a case's LABEL ends and its body begins. Grammars mark it three ways and
-- a case may use any one, so all three are consulted: a separator TOKEN (php/c/
-- js/go/odin/python `:`, rust/zig `=>`, java's arrow form `->`), a label NODE of
-- its own (java's `switch_label`), or a named FIELD (ruby's `when`). The field
-- cannot be read blind — php's `case_statement.value` is the LABEL while rust's
-- `match_arm.value` is the BODY, so one blanket field rule would drop the body
-- of one language to keep the label of another.
local CLAUSE_SEP = { [':'] = true, ['=>'] = true, ['->'] = true }
local CLAUSE_LABEL_TYPE = { switch_label = true } -- java
local CLAUSE_LABEL_FIELD = { when = 'pattern' }   -- ruby
-- lisp: nesting is child LIST forms, not blocks
local LISP_LANGS = { scheme = true, commonlisp = true, clojure = true, fennel = true, janet = true }
-- the quote sigils and their unquotes: a wrapper the descent looks THROUGH
-- ★ THE UNQUOTES COME IN TWO FAMILIES AND I GUESSED ONE. `,`/`,@` inside a quasiquote
-- are `unquote`/`unquote_splicing`; `#,`/`#,@` inside a QUASISYNTAX are `unsyntax`/
-- `unsyntax_splicing`, separate node types. Adding only the first pair left 178 of
-- scheme's 546 traps and the census named the other two in one run -- the fix's own
-- gap, found by the tool the fix came from.
local LISP_QUOTE = { quote = true, quasiquote = true, syntax = true, quasisyntax = true,
    unquote = true, unquote_splicing = true, unsyntax = true, unsyntax_splicing = true }
-- top-of-file containers whose named children are statements (position mode)
local ROOT_TYPES = { chunk = true, program = true, source_file = true,
    translation_unit = true, module = true, block = true, ['end'] = true }

-- immediate sub-forms of `node`: nested statements (through block/clause
-- wrappers) for imperative langs; child list forms for lisp (the head symbol
-- and, for a def/lambda, the signature list are not sub-forms).
-- the descent BLOCK set for a language: the global SUBSTMT_BLOCKS plus the spec's own `descent_blocks`, for the
-- node-type names whose SHAPE differs by grammar (CART-0466: zig's enum_declaration is a block, java's is not)
local BLOCKS_BY_LANG = {}
local function blocks_for(lang)
    local b = lang and BLOCKS_BY_LANG[lang]
    if b then return b end
    local extra = lang and M.spec[lang] and M.spec[lang].descent_blocks
    b = extra and setmetatable({}, { __index = function (_, k) return SUBSTMT_BLOCKS[k] or extra[k] end })
        or SUBSTMT_BLOCKS
    if lang then BLOCKS_BY_LANG[lang] = b end
    return b
end

local function child_forms(node, lisp, lang)
    local out = {}
    local BLK = blocks_for(lang)
    if lisp then
        -- every child list is a nested form (the caller drops the signature
        -- list of a def/lambda); bare symbols/atoms are leaves, not forms.
        -- A QUOTE SIGIL IS PUNCTUATION, not a level: `'`, `#'`, `` ` ``, `#\`` and the
        -- unquotes inside them each wrap the form they quote, and the wrapper carries no
        -- information a row could show that its content does not. Seeing through them is
        -- what opens guile's macro TEMPLATES (CART-0461): 575 of scheme's 584 trapped
        -- forms sat behind quasisyntax, quasiquote or syntax, i.e. behind `#`(begin
        -- #,@(fold ...))` -- code being built, holding lambdas and conditionals.
        -- The remaining 9 sat behind a plain `'`, which is DATA -- a literal alist -- and
        -- it is descendable on purpose: a collection literal is structure, and the
        -- browser draws structure ([[cartograph-vision]]: a general graph viewer).
        -- A VECTOR is not punctuation, so it keeps its row and descends like a list.
        local function emit_lisp(n)
            for _, c in inext, n, -1 do
                if c:named() then
                    local t = c:type()
                    -- @langs-ok scheme `list`/`vector` and the four quote sigils --
                    -- s-expression node types, scheme-only by construction
                    if t == 'list' or t == 'vector' then
                        out[#out + 1] = c
                    elseif LISP_QUOTE[t] then
                        emit_lisp(c)
                    end
                end
            end
        end
        emit_lisp(node)
        return out
    end
    -- A block's statements, for a block met as a CHILD or handed in as the node
    -- itself. Two subtractions: a PARAMETER list is not a statement (ruby's do_block
    -- holds `block_parameters` beside its body, and it was rendering as a `|x|` row --
    -- which the navigation census cannot see, because a census of what is MISSING is
    -- blind to what is spurious), and a block whose only remaining child is another
    -- block is a pure WRAPPER, so it flattens (ruby `do_block > body_statement`).
    local function emit_block(b)
        local kids = {}
        for _, g in inext, b, -1 do
            if g:named() and not tsutil.is_comment(g) and not PARAM_SKIP[g:type()] then
                kids[#kids + 1] = g
            end
        end
        if #kids == 1 and BLK[kids[1]:type()] then return emit_block(kids[1]) end
        for _, g in ipairs(kids) do
            if SPLICE_BLOCKS[g:type()] then emit_block(g) else out[#out + 1] = g end
        end
    end

    -- `case` is true when `n` IS a case clause: then its own children are the
    -- body, so they are emitted from here -- everything past the label.
    -- `host` is the type of the node we were ASKED about, so a child of that same
    -- type is an `else if` WRITTEN AS TWO WORDS and must be seen through. It needs
    -- no name list, which is why it is threaded rather than tabled: the grammars
    -- disagree about where the nested if hangs (php/js/c/cpp/zig/rust put it under
    -- an else_clause, java/go make it the outer if's own child) and agree that it
    -- is spelled the same as its host.
    local function scan(n, case, host)
        local past, label = true, nil
        if case then
            for _, c in inext, n, -1 do
                if not c:named() and CLAUSE_SEP[c:type()] then past = false break end
            end
            local f = CLAUSE_LABEL_FIELD[n:type()]
            if f then label = n:field(f)[1] end
        end
        for _, c in inext, n, -1 do
            if not c:named() then
                if CLAUSE_SEP[c:type()] then past = true end
            elseif not tsutil.is_comment(c) then
                local t = c:type()
                if BLK[t] then
                    emit_block(c)
                elseif SUBSTMT_CASES[t] then
                    out[#out + 1] = c -- an arm is a form, not a wrapper
                elseif SUBSTMT_CLAUSES[t] then
                    scan(c, false, host)
                elseif SUBSTMT_TRANSPARENT[t] and not case then
                    -- see through it to the block/arms inside -- but KEEP IT if there
                    -- is nothing in there. A transparent node exists to be looked past
                    -- when it wraps a control form (rust's `match` under an
                    -- expression_statement); when it wraps a plain call it IS the
                    -- statement, and looking past it dropped the entire body of every
                    -- braceless `if (x) a();` (CART-0457).
                    local before = #out
                    scan(c, false, host)
                    if #out == before then out[#out + 1] = c end
                elseif host and t == host and not case then
                    scan(c, false, host) -- `} else if (...) {`: the same form again
                elseif case and past and not CLAUSE_LABEL_TYPE[t]
                    and not (label and c:equal(label)) then
                    out[#out + 1] = c
                end
            end
        end
    end
    -- ★ THE NODE ITSELF. Every rule above reads the node's CHILDREN, so a block or a
    -- transparent wrapper HANDED IN was a dead end: ruby's `do |x|` body row, a bare
    -- `{ }` scope block in c++, and rust's whole if/for/while family (an if_expression
    -- under an expression_statement) all descended into nothing. The navigation census
    -- found all three as one family (CART-0457); they are one fix because the scan
    -- never asked what it was standing ON.
    local entry = node
    while SUBSTMT_TRANSPARENT[entry:type()] do
        local only
        for _, c in inext, entry, -1 do
            -- PARAM_SKIP is subtracted here for the same reason as in emit_block: a
            -- label is not a candidate body, and counting it would make zig's
            -- labeled_statement look like two children and stop the unwrap.
            if c:named() and not tsutil.is_comment(c) and not PARAM_SKIP[c:type()] then
                if only then only = nil break end -- more than one: do not guess
                only = c
            end
        end
        if not only then break end
        entry = only
    end
    if BLK[entry:type()] then
        emit_block(entry)
        return out
    end
    scan(entry, SUBSTMT_CASES[entry:type()] or false, entry:type())
    return out
end

--- The descent step itself, for the NAVIGATION CENSUS (tools/navcensus.lua).
--- Exported rather than copied: ctrlcensus exists because a second copy of
--- flow's control set had drifted inside the probe that was measuring the fix,
--- which then reported the fix had not worked. An audit holding its own idea of
--- the answer audits itself, so the census walks THIS function -- the one the
--- browser descends with.
--- Takes the LANGUAGE, not the lisp flag: which languages nest by child lists
--- is this file's knowledge, and a caller that had to answer it would be holding
--- exactly the second copy this export exists to avoid.
--- @param node userdata  a TSNode
--- @param lang string    the grammar the node was parsed with
--- @return userdata[] the immediate sub-forms
function M.child_forms(node, lang)
    local lisp = LISP_LANGS[lang] or false
    -- THE ROOT IS THE ONE NODE child_forms CANNOT ANSWER FOR, and the browser
    -- never asks: it enters a file at the fn/region level, so the file's own
    -- statements arrive from the symbol list, not from a descent. A census that
    -- walks the whole file needs that first step, and taking it as "the root's
    -- named children" here keeps the census from owning a ROOT_TYPES copy. Lisp
    -- needs no special case -- its child-list rule already answers for the root.
    if not lisp and not node:parent() then
        local out = {}
        for _, c in inext, node, -1 do
            if c:named() and not tsutil.is_comment(c) then out[#out + 1] = c end
        end
        return out
    end
    return child_forms(node, lisp, lang)
end

-- (binder_at — the scope-model shadow-attribution service — was RETIRED here
-- with df-strangler step-5 fine half: extract.plan, its last consumer, now takes
-- flow's scope-correct CFG reaching, so a shadowed name resolves by def ROW
-- without a separate on-demand binder resolver. [[cartograph-df-strangler]])

--- One form record. The form's OWN text (first line), so several forms sharing
--- a source line read distinctly; whitespace collapsed and truncated.
local function form_rec(node, src, lisp, lang)
    local sr, sc, er, ec = node:range()
    return { sr = sr, sc = sc, er = er, ec = ec,
        text = node_text(node, src):gsub('%s+', ' '):gsub('^%s*', ''):sub(1, 80),
        branch = #child_forms(node, lisp, lang) > 0 }
end

--- The node spanning an EXACT range. `named_descendant_for_range` answers the
--- ENCLOSING node whenever the range's end is not inside its own node — a
--- go/odin case arm's range runs on to the NEXT arm's indent, so the probe
--- answers `switch` and both the block view and its detail lens hand back the
--- arms you descended FROM. Detect that (the answer does not begin where the
--- range does), re-probe from the START and climb to the widest node that
--- begins there and still fits. Narrowed to that case on purpose: probing from
--- the start unconditionally regresses lua's nested `if`, where a `block` and
--- the `if_statement` inside it share a range and the climb takes the outer,
--- which child_forms cannot answer for.
local function node_for_range(root, sr, sc, er, ec)
    local n = root:named_descendant_for_range(sr, sc, er, math.max(sc, ec - 1))
    if not n then return nil end
    local nsr, nsc = n:range()
    if nsr == sr and nsc == sc then return n end
    local a = root:named_descendant_for_range(sr, sc, sr, sc)
    while a and a:parent() do
        local psr, psc, per, pec = a:parent():range()
        if psr == sr and psc == sc and (per < er or (per == er and pec <= ec)) then
            a = a:parent()
        else break end
    end
    if a then
        local asr, asc = a:range()
        if asr == sr and asc == sc then return a end
    end
    return n
end

--- Immediate sub-forms of a form in `file`, for the browser's block descent.
--- Three modes:
---   * EXACT node — pass the full range (sr,sc,er,ec) of a known node (a
---     function's body, or a sub-form returned by a previous call).
---   * POSITION — pass only (sr,sc): the enclosing STATEMENT at that point
---     (walking up but stopping before its block), e.g. a df row's line.
---   * RUN — pass a range plus `{ run = true }`: the top-level statements
---     INSIDE that range, for a subject that is a run of siblings rather than a
---     node (a region). Explicit because it cannot be inferred: a one-statement
---     run and that statement itself are the same range.
--- Returns a list of { sr, sc, er, ec (0-based, ec exclusive), text, branch },
--- branch = true when that sub-form has its own sub-forms (descend again).
--- Recomputed on demand — nothing is cached in the graph.
function M.forms(file, sr, sc, er, ec, opts)
    local _, spec = elang_for(file)
    local lang = parse_lang_for(file) -- TS parses under typescript, not js
    if not (lang and spec) then return {} end
    local src = transport.read_source(file)
    if not src then return {} end
    local ok, parser = pcall(vim.treesitter.get_string_parser, M.parse_view(lang, src), lang)
    if not ok then return {} end
    local tree = parser:parse()[1]
    if not tree then return {} end
    local root = tree:root()
    local lisp = LISP_LANGS[lang] or false

    local n
    if opts and opts.run then
        -- RUN MODE. A sibling run is not a node: a region — the browser's fold
        -- over a stretch of top-level statements between two function
        -- definitions — spans several siblings, and nothing in the tree carries
        -- exactly that range. The probe answers the enclosing `program` (whose
        -- forms would be the whole file) and the start-anchored climb answers
        -- the run's FIRST statement (whose forms are nothing). Neither is the
        -- run. So the caller, who knows it is asking about a run, says so — a
        -- heuristic here would have to guess between "this range IS one node,
        -- show me inside it" and "this range is a run, show me its members",
        -- and those are the same range whenever a run has one member.
        local host = root:named_descendant_for_range(sr, sc, er, math.max(sc, ec - 1))
        local out = {}
        for _, c in inext, host, -1 do
            if c:named() and not tsutil.is_comment(c) then
                local csr, csc, cer, cec = c:range()
                if (csr > sr or (csr == sr and csc >= sc))
                    and (cer < er or (cer == er and cec <= ec)) then
                    out[#out + 1] = form_rec(c, src, lisp, lang)
                end
            end
        end
        return out
    end
    if er then
        -- exact node spanning the given range (ec exclusive -> inclusive probe)
        n = node_for_range(root, sr, sc, er, ec)
    else
        -- position mode: the statement that STARTS on row `sr` — the child of
        -- a block/root that begins there (indentation-agnostic; col ignored)
        local function find_stmt(node)
            local container = blocks_for(lang)[node:type()] or ROOT_TYPES[node:type()]
                or SUBSTMT_CASES[node:type()] -- a case holds its statements directly
            for _, c in inext, node, -1 do
                if c:named() and not tsutil.is_comment(c) then
                    local csr, _, cer = c:range()
                    -- a pure statement WRAPPER (go's statement_list) starts on the same row as its first
                    -- statement but is never the statement: descend into it instead of answering it
                    if container and csr == sr and not STMT_WRAPPERS[c:type()] then return c end
                    if sr >= csr and sr <= cer then
                        local f = find_stmt(c)
                        if f then return f end
                    end
                end
            end
        end
        n = find_stmt(root)
    end
    if not n then return {} end

    -- a lisp def/lambda/let: the first list child is the signature/bindings,
    -- not a body form
    local drop_first_list = false
    if lisp then
        local head = n:named_child(0)
        -- @langs-ok scheme `symbol` — the s-expression head
        if head and head:type() == 'symbol' then
            local h = node_text(head, src)
            if h:match('^define') or h:match('^lambda') or h:match('^let')
                or h == 'named-lambda' then
                drop_first_list = true
            end
        end
    end

    local subs = child_forms(n, lisp, lang)
    -- ...and it is the signature only if it sits IMMEDIATELY AFTER THE HEAD. Dropping
    -- the first list unconditionally was safe only while a quoted form could not be a
    -- form at all: the moment the quote sigils opened (CART-0461), `(define roman
    -- '((1000 #\M) ...))` had its alist taken for an argument list and
    -- `(define-syntax c (syntax-rules ...))` lost its whole transformer. Second named
    -- child or it stays.
    if lisp and drop_first_list and subs[1] then
        local second = n:named_child(1)
        if second and second:equal(subs[1]) then table.remove(subs, 1) end
    end

    local out = {}
    for _, s in ipairs(subs) do out[#out + 1] = form_rec(s, src, lisp, lang) end
    return out
end

--- Every NAME MENTION in a source range, in source order, for the row-local pick
--- (CART-0471: reaching a variable inside a call is a POSITION question, not a
--- containment one). The type set is `spec.mention_types` -- the SAME declared set
--- the mention collector resolves with, so the pick can only offer names the graph
--- could have an opinion about, and no new per-language table is minted (php `name`,
--- haskell `variable`, bash `word`/`variable_name`, scheme `symbol`, identifier
--- elsewhere).
--- @return {text:string, sr:integer, sc:integer, er:integer, ec:integer}[]
function M.names(file, sr, sc, er, ec)
    local _, spec = elang_for(file)
    local lang = parse_lang_for(file)
    if not (lang and spec) then return {} end
    local src = transport.read_source(file)
    if not src then return {} end
    local ok, parser = pcall(vim.treesitter.get_string_parser, M.parse_view(lang, src), lang)
    if not ok then return {} end
    local tree = parser:parse()[1]
    if not tree then return {} end
    local idt = spec.mention_types or { identifier = true }
    local out, seen = {}, {}
    local function walk(n)
        local nsr, nsc, ner, nec = n:range()
        if ner < sr or nsr > er then return end -- no overlap with the asked range
        if n:named() and idt[n:type()] then
            local inside = (nsr > sr or (nsr == sr and nsc >= sc))
                and (ner < er or (ner == er and nec <= ec))
            local k = nsr .. ',' .. nsc
            if inside and not seen[k] then
                seen[k] = true
                out[#out + 1] = { text = node_text(n, src), sr = nsr, sc = nsc,
                    er = ner, ec = nec }
            end
        end
        for _, c in tsutil.inext, n, -1 do walk(c) end
    end
    walk(tree:root())
    table.sort(out, function(a, b)
        if a.sr ~= b.sr then return a.sr < b.sr end
        return a.sc < b.sc
    end)
    return out
end

local function container_trees(parser, clang)
    if not clang then return nil end
    -- injection queries may use nvim-treesitter's CUSTOM directives
    -- (svelte: set-lang-from-mimetype! for lang="ts" attributes). Workers
    -- have the plugin on their rtp but never load it — register the
    -- directives before the first injected parse. Idempotent.
    pcall(require, 'nvim-treesitter.query_predicates')
    local out = {}
    -- a failed injection parse degrades to an EMPTY region list (module
    -- skeleton, honest frontier), never to misreading the container tree
    -- as host code
    --
    -- ★★ ...AND IT SAYS SO, which it did not (CART-0747). The DEGRADE is right;
    -- returning a bare `{}` was not, because that is exactly what a container
    -- with no injected regions returns. "There was nothing to read" and "we
    -- could not read it" rendered identically, and no consumer could tell —
    -- while the honest channel for precisely this (`unparsed` + `cunparsed`)
    -- sits TEN LINES AWAY in the caller, handling the CONTAINER parse failure.
    -- One failure mode was counted and its sibling was silent.
    --
    -- ⚠ AND I COULD NOT REACH THIS BRANCH TO TEST IT. The failure was real and
    -- observed when containers shipped (8e1741d: "workers have nvim-treesitter
    -- on rtp but never LOAD it, so svelte's set-lang-from-mimetype! injection
    -- directive was unregistered"), and the `pcall(require, …)` above is the fix
    -- for that cause. Trying to reproduce it now — unregistering the module,
    -- re-registering the directive as a THROWING function, a bogus `lang=`
    -- attribute — nvim swallows all of them and `parse(true)` returns cleanly.
    -- So this is a DISTINGUISHABILITY fix with no live repro: if the branch is
    -- dead in today's nvim the change costs one boolean, and if a parser or nvim
    -- update reopens it the failure is countable instead of invisible.
    if not pcall(parser.parse, parser, true) then return out, true end
    -- ★ ONE REGION PER (language, range). Query files from two places on the runtimepath can inject the same text
    -- twice: a stale master-era nvim-treesitter queries/svelte/injections.scm still says `; inherits: html_tags`, so
    -- html_tags was inherited twice and every <script> became two identical javascript trees, which minted every
    -- script definition twice (bump@5 and bump@5~2) and made each handler name ambiguous (CART-1091). Two identical
    -- trees can never be two regions, whatever the query setup, so the second is dropped.
    local seen = {}
    parser:for_each_tree(function (tree, ltree)
        local hl = ltree:lang()
        if hl ~= clang and M.spec[hl] then
            local rt = tree:root()
            local sr, sc, er, ec = rt:range()
            local key = hl .. ':' .. sr .. ':' .. sc .. ':' .. er .. ':' .. ec
            if not seen[key] then
                seen[key] = true
                out[#out + 1] = { root = rt, lang = hl, spec = M.spec[hl],
                    s = sr, c = sc, e = er }
            end
        end
    end)
    table.sort(out, function (a, b)
        if a.s ~= b.s then return a.s < b.s end
        if a.c ~= b.c then return a.c < b.c end
        return a.e > b.e
    end)
    return out
end

local EXCLUDE_DIRS = { node_modules = true, vendor = true, dist = true,
    build = true, cache = true, minified = true,
    -- vendored-source conventions (hugo's deps/, azerothcore's deps/)
    deps = true, third_party = true, thirdparty = true, external = true }
-- ★ EXPORTED SO THE RULE HAS ONE HOME (CART-0824). A post-pass adapter reads
-- files no spec claims — ansible's yaml, symfony's twig, proto's .proto — so it
-- cannot use this walk's output and must scan for itself. Three such scans exist
-- and each hardcodes its OWN exclusion list: ansible.lua:176 skips `molecule /
-- node_modules / .git / collections`, which is neither this set nor anyone
-- else's. Sharing the SET is the half that actually drifts; unifying the four
-- WALKS is CART-0817's, and is deliberately not done here — this table is read
-- by nothing in extraction, so exporting it changes no behaviour.
M.EXCLUDE_DIRS = EXCLUDE_DIRS

local function list_files(root, subdirs, tp)
    tp = tp or transport
    local out, minified, tokens = {}, {}, {}
    -- ★ AN EXTENSION NOTHING CLAIMS IS COUNTED, NOT DROPPED (CART-1607): apollo-11's 175 `.agc` files fell through every
    -- claim with no counter, and graph_info answered files 0 / unparsed 0 over a non-empty tree. Fourth return:
    -- extension (lower case, '' for none) -> in-scope files no spec, container or dialect claims
    local unclaimed = {}
    local seen_real = {} -- external symlink targets already walked (cycles/dups)
    -- stack languages (forth/postscript) can't have a faithful grammar even in
    -- principle, so they're a SEPARATE provider — but they share this walk, and
    -- with it every exclusion rule. Third return, disjoint from `out` by
    -- extension: a file no spec claims, that a dialect does.
    local dialect_of = require('cartograph.providers.tokens').dialect_of
    local function in_scope(rel)
        if not subdirs then return true end
        for _, p in ipairs(subdirs) do
            if rel == p or rel:sub(1, #p + 1) == p .. '/' then return true end
        end
        return false
    end
    local function want(rel)
        if rel:match('%.min%.js$') then -- bundles: opaque frontiers, not source
            if in_scope(rel) then minified[#minified + 1] = rel end
            return false
        end
        return in_scope(rel)
    end
    local function rec(rel)
        -- transport.dir yields nothing for an unreadable container, which is
        -- what the old `while it do` guard did for a nil scandir handle
        for name, t in tp.dir(rel == '' and root or (root .. '/' .. rel)) do
            if name:sub(1, 1) ~= '.' then
                local r = rel == '' and name or (rel .. '/' .. name)
                -- WHAT THIS ENTRY REALLY IS is the SUBSTRATE's question, not the
                -- walk's: symlinks exist only on a filesystem, so the policy
                -- (follow a dir-link only when it leaves the root, skip an
                -- internal alias) lives in the disk transport. The walk keeps
                -- just the cross-entry DEDUP, which is generic set logic over
                -- whatever canonical identity the substrate hands back — two
                -- aliases to one real directory must not yield every file twice.
                local rty, canon = tp.resolve_entry(root, r, t)
                if canon then
                    if seen_real[canon] then rty = t else seen_real[canon] = true end
                end
                t = rty
                if t == 'directory' then
                    local ex = EXCLUDE_DIRS[name:lower()]
                    if not ex then
                        -- the names to exclude HERE: a scoped setting for the subtree this directory lies in, else the
                        -- global one (config.at, CART-1120). ⚠ AMBIGUOUS scopes exclude nothing extra: the walk then
                        -- extracts MORE, which hides nothing — the safe side of the failure asymmetry
                        for _, x in ipairs(require('cartograph.config').at(root .. '/' .. r, 'exclude') or {}) do
                            if name == x then ex = true break end
                        end
                    end
                    if not ex then rec(r) end
                elseif (lang_for(r) or container_for(r)) and want(r) then
                    out[#out + 1] = r
                elseif dialect_of(r) and want(r) then
                    tokens[#tokens + 1] = r
                elseif in_scope(r) then
                    local ext = (name:match('%.([^.]+)$') or ''):lower()
                    unclaimed[ext] = (unclaimed[ext] or 0) + 1
                end
            end
        end
    end
    rec('')
    table.sort(out)
    table.sort(minified)
    table.sort(tokens)
    return out, minified, tokens, unclaimed
end
-- the cache diffs the tree with the same walk/exclusion rules extraction uses.
-- Third return = the stack-language files, for the token provider; every
-- existing caller keeps at most two, so it costs them nothing.
function M.list_files(root, subdirs, tp) return list_files(root, subdirs, tp) end

-- ── mentions: collect (phase 1, tree live) + reduce (lookups ready) ──────
-- The id pass needs GLOBAL lookups (uniqueness is corpus-wide), so it used
-- to be a second read+parse of every file after the node set settled. Split
-- it instead: collect_mentions rides the phase-1 tree and packs every
-- identifier occurrence into a per-file varint string; reduce_mentions
-- replays the id-pass decisions over that buffer — pure table lookups, no
-- tree, no second parse. Lexical boundness (scope-model step 3) is the one
-- decision that needs the tree, so collect computes it EAGERLY with a scope
-- STACK folded on the fly during its single DFS: harvest a scope's symtab
-- on entry, pop on exit, answer per identifier from that name's active
-- binders — measured 3x cheaper than per-mention resolve() ancestor walks,
-- bound-for-bound identical on libs/self/server. Buffers stay small
-- (server: ~7 MB packed occurrences + ~4 MB interned names).

local MENTION_ID = { identifier = true }
local NO_NAMES = {}
-- pure-content pieces of a string literal, per grammar: anything ELSE
-- inside a string is interpolation (typed-strings v1: k='lit' means KNOWN)
-- ★ A STRING LITERAL'S VALUE, NOT ITS SPELLING (CART-2051, CART-2027 for every grammar): the argument reader kept the
-- source text minus ONE quote at each end, so python's `r"…"` / `b'…'` kept its prefix and opening quote, a
-- `"""…"""` its extra quotes, and every escape stayed a backslash (`"\n"` read as backslash-n). The value, from what
-- the GRAMMAR marks: the delimiters it marks (`string_start` / `string_end`: the prefix and the triple quote with them),
-- else one quote at each end as before; each marked `escape_sequence` decoded when it is a one-character escape every
-- C-family grammar here reads alike (\n \t \r \0 \a \b \f \v \\ \" \'); any other marked escape (\u…, \x…,
-- \N{…}, \e) has no value here: nil, and the caller records an expression, never the raw spelling. A raw string
-- marks no escapes, so its backslashes stay (r"\w" is backslash-w). A spec with its own decoder (lua's
-- string_value) answers instead. LIMIT: an escape the grammar does not mark stays as written (tree-sitter-ruby
-- marks no `\u00A0` and no single-quoted `\'`)
local COMMON_ESC = { n = '\n', t = '\t', r = '\r', ['0'] = '\0', a = '\a', b = '\b', f = '\f', v = '\v',
    ['\\'] = '\\', ['"'] = '"', ["'"] = "'" }
local function string_lit_value(a, src, spec)
    local text = node_text(a, src)
    if spec.string_value then return spec.string_value(a, src) end
    local _, _, s0 = a:start()
    local _, _, e0 = a:end_()
    local lo, hi = s0, e0 -- (the value's byte range, [lo, hi))
    local esc = {}
    local function scan(n)
        for _, ch in inext, n, -1 do
            local t = ch:type()
            if t == 'string_start' then local _, _, b = ch:end_(); lo = b
            elseif t == 'string_end' then local _, _, b = ch:start(); hi = b
            elseif t == 'escape_sequence' then esc[#esc + 1] = ch
            elseif ch:named() then scan(ch) end
        end
    end
    scan(a)
    if lo == s0 and hi == e0 then
        local raw = (spec.lit_strings or {})[a:type()] == 'raw' -- (go's `raw`: backtick-delimited, no escapes, CART-0826)
        if text:match(raw and '^`' or '^["\']') then lo = lo + 1 end
        if hi > lo and text:sub(-1):match(raw and '`' or '["\']') then hi = hi - 1 end
    end
    table.sort(esc, function (x, y) return select(3, x:start()) < select(3, y:start()) end)
    local out, at = {}, lo
    for _, e in ipairs(esc) do
        local _, _, b = e:start()
        local _, _, c = e:end_()
        if b >= lo and c <= hi then
            local ch = src:sub(b + 1, c):match('^\\(.)$')
            local d = ch and COMMON_ESC[ch]
            if not d then return nil end
            out[#out + 1] = src:sub(at + 1, b)
            out[#out + 1] = d
            at = c
        end
    end
    out[#out + 1] = src:sub(at + 1, hi)
    return table.concat(out)
end
local STR_PARTS = { string_content = true,
    string_fragment = true, string_start = true, string_end = true,
    escape_sequence = true, heredoc_start = true, heredoc_end = true,
    interpreted_string_literal_content = true, raw_string_literal_content = true } -- (go's, CART-0826)

--- Fold an expression to a KNOWN string against the same-file const index.
---
--- CART-0944. `require(path .. "power")` with `local path = "prototypes/.../"`
--- at the top of the file is 93 of se's 661 requires -- 14.1% of the FACTORIO
--- REFERENCE CORPUS -- and produced NO IMPORT EDGE AT ALL, because the argument
--- reader's concat arm is guarded on the LEFT being a string (php's
--- `'prefix_' . x` prefix family) and everything else falls through to
--- `{ k = 'expr' }` with an EMPTY `args` slot, which the import branch reads as
--- "nothing to resolve".
---
--- ★ THE ANALYSIS ALREADY EXISTS; ONLY THE ORDER WAS WRONG. `constfold` indexes
--- exactly this population -- a same-file SET-ONCE STRING local, poisoned by any
--- rebind or non-string binding -- and `constfold.fold` is a POST-PASS over
--- `argv` (the end of M.extract). Import edges are minted DURING the call walk,
--- so the fold ran one pass too late to be seen. `extract_defs` runs before
--- `extract_calls` for the same file, so at the import branch the index is
--- already complete for this file and the lookup is just a table read.
---
--- ⚠ SOUNDNESS IS INHERITED, NOT RE-ARGUED. Every leaf must be a plain string
--- literal or a name the const index calls a string; a poisoned name, an
--- interpolated string, a call, a field read or a number returns nil and the
--- site stays honestly unresolved. That is constfold's gate, unchanged.
---
--- ⚠⚠ THE OPERATOR IS READ, NOT ASSUMED. `x - "3"` is a `binary_expression`
--- too. `spec.concat_op` is already declared (lua `..`, php `.`) and already
--- read by keyaccess, so this needs no new spec field. A language that does not
--- declare one never folds a concat -- which is the honest default, not a gap:
--- `+` is overloaded in every language that spells concatenation with it.
---@param n userdata    the expression node
---@param src string
---@param spec table
---@param consts table|nil  the const index FOR THIS FILE ({ name = string|false })
---@param depth integer|nil
---@return string|nil
local function fold_str(n, src, spec, consts, depth)
    depth = (depth or 0) + 1
    if not n or depth > 6 then return nil end
    local t = n:type()
    if t == 'parenthesized_expression' then
        for _, c in inext, n, -1 do
            if c:named() and not tsutil.is_comment(c) then
                return fold_str(c, src, spec, consts, depth)
            end
        end
        return nil
    end
    if t == 'string' or t == 'string_literal' or t == 'encapsed_string' then
        -- an INTERPOLATED string is not a literal: "$dir/x" names a variable,
        -- and the typed-strings rule above says k='lit' must mean KNOWN
        for _, c in inext, n, -1 do
            if c:named() and not STR_PARTS[c:type()] then return nil end
        end
        local txt = node_text(n, src)
        return (txt:gsub('^["\'%[=]+', ''):gsub('["\'%]=]+$', ''))
    end
    if t == 'identifier' or t == 'variable_name' then
        if not consts then return nil end
        local v = consts[(node_text(n, src):gsub('^%$', ''))]
        return type(v) == 'string' and v or nil
    end
    if t == 'binary_expression' and spec.concat_op then
        local opn = n:field('operator')[1]
        local op = opn and node_text(opn, src)
        if not op then -- lua exposes no `operator` field; the token IS the type
            for _, c in tsutil.inext, n, -1 do
                if not c:named() then op = c:type(); break end
            end
        end
        if op ~= spec.concat_op then return nil end
        local l = fold_str(n:field('left')[1], src, spec, consts, depth)
        local r = l and fold_str(n:field('right')[1], src, spec, consts, depth)
        if l and r then return l .. r end
    end
    return nil
end

--- the module string an import site names: the argument reader's slot when it
--- filled one, else the const fold over the argument's TREE.
--- ⚠ FILE-SCOPE, NOT A CLOSURE IN THE CALL WALK. It is reached once per call
--- site in every file of every corpus, and a closure built there would allocate
--- per site for a function that captures nothing it cannot be handed.
--- a FOLDED computed include (spec.import_fold, CART-0944) -> target file, inferred. `path`: root-relative and exact,
--- the file or nothing. `tail`: a prefix the fold could not know — matched at a PATH-SEGMENT boundary (`'.txt'` names
--- no file; `api/soap/x.php` names one) and only while UNIQUE; the edge is hedged, because which root the unknown
--- prefix names is a guess.
function M._fold_target(r, importable)
    if not (r and importable) then return nil end
    if r.path then return importable[r.path] and r.path or nil, nil end
    if r.tail then
        local idx = M._FOLDBASE[importable]
        if not idx then
            idx = {}
            for f in pairs(importable) do
                local b = f:match('([^/]+)$')
                local l = idx[b]; if not l then l = {}; idx[b] = l end
                l[#l + 1] = f
            end
            M._FOLDBASE[importable] = idx
        end
        local hit
        for _, f in ipairs(idx[r.tail:match('([^/]+)$') or ''] or {}) do
            if f == r.tail or f:sub(-#r.tail - 1) == '/' .. r.tail then
                if hit then return nil end
                hit = f
            end
        end
        return hit, hit and true or nil
    end
    return nil
end
M._FOLDBASE = setmetatable({}, { __mode = 'k' }) -- (basename -> files, per file set)

local function import_path(args, arg1n, src, spec, consts)
    if args[1] and args[1] ~= '' then return args[1] end
    return arg1n and fold_str(arg1n, src, spec, consts) or nil
end

-- LEB128, little-endian base-128
local function vput(parts, v)
    while v >= 0x80 do
        parts[#parts + 1] = string.char(v % 0x80 + 0x80)
        v = math.floor(v / 0x80)
    end
    parts[#parts + 1] = string.char(v)
end
local function vget(s, i)
    local v, m = 0, 1
    local b = s:byte(i)
    while b >= 0x80 do
        v = v + (b - 0x80) * m
        m = m * 0x80
        i = i + 1
        b = s:byte(i)
    end
    return v + b * m, i + 1
end

local MF_ELIGIBLE = 1 -- >=3 chars, non-stdlib: fn-ref / name-index candidate
local MF_CALLEE = 2   -- call position (the call pass already owns it)
local MF_BOUND = 4    -- lexically bound at the use site (scope stack)
local MF_SCOPED = 8   -- collected under a spec WITH a scope model
local MF_RANGE = 16   -- token isn't single-line name-width: explicit end follows
local MF_WRITE = 32   -- write position (anywhere on an assign-target chain)
local MF_GW = 64      -- x2 bits: write's guard class (0 unguarded / 1 guarded
                      -- / 2 set-once) — only meaningful when MF_WRITE set

-- the buffer must SHIP (worker chunk, binary codec): no spec table (it
-- holds functions), just the two spec facts the reduce needs
local function mention_buf(spec)
    return { names = {}, nidx = {}, ok = {}, parts = {}, n = 0,
        -- (the generic name kind, `identifier`: a vocabulary word mentioned as one is a value that may name a function,
        -- CART-2135. NOT spec.df_ids — bash's is `variable_name`, where only variables are named: `local exit=0` linked
        -- to ble.sh's exit wrapper. Carried here because the walk is at LuaJIT's 60-upvalue limit)
        vid = MENTION_ID,
        fnrefs = spec.id_fn_refs ~= false,
        noindex = spec.name_index == false,
        -- a write classifier ran: use edges may carry rw. Absent = the
        -- language ships NO mode (unknown), never a claimed "read".
        wmode = spec.is_write ~= nil or nil }
end

--- One DFS over a phase-1 tree: pack identifier occurrences (with
--- eligible/callee/bound flags) into buf — and, when extract registered
--- function bodies in `dfreg`, compute df-lite IN THE SAME WALK (the
--- second rider). df-lite: each body's top-level statements with def/use
--- NAME lists and def->use dependencies — approximate (no scoping) but
--- structurally the lua-ls df contract, so the fn altitude and extract
--- engine work. Nested fn bodies feed EVERY enclosing context (a stack),
--- exactly as the old per-fn walks did. Binder tags (scope-model phase 2)
--- come straight off the LIVE scope stack at the def site — the same
--- answer jvt_sm.resolve gave post-walk, without retaining nodes.
--- Shared by the fused extract and the standalone id_pass (refresh path,
--- which passes no dfreg — extract already computed df for those files).
-- dfrec: build the legacy df RECORD off the fn-node stack (the oracle's
-- independent df, opts.legacy_df). When false, the stack is still tracked for
-- write-axis (pw) attribution, but no def/use/dep is accumulated — df comes
-- from flow.coarse (df-strangler step 6).
-- esc (CART-0236): the THIRD rider. A table = collect into it the names this
-- file mentions in a VALUE position (the confinement fact, CART-0230), which is
-- the same question `callee` already answers for one shape; the rest of the rule
-- is grammar and lives in spec.escape_nonvalue. Its own walk was +14% of the
-- whole extract, and it asked a tree this one is already holding.
-- dfreg[DFREG_TYPES] = the set of node TYPES a registered body has: the mention walk asks dfreg[n:id()] only for a node
-- of such a type (node:id() builds a string, and the walk asked it of EVERY node of every file — the walk's hottest
-- line, CART-1659). A table key, so it cannot collide with an id string.
local DFREG_TYPES = {}
-- register body `b` in dfreg (a function on M: M.extract is at LuaJIT's 60-upvalue limit, and a new local captured by
-- extract_defs broke it)
function M._parent_reset() tsutil.parent_reset() end
function M._dfreg_put(dfreg, b, rec)
    dfreg[b:id()] = rec
    local ty = dfreg[DFREG_TYPES]
    if not ty then ty = {}; dfreg[DFREG_TYPES] = ty end
    ty[b:type()] = true
end
local function collect_mentions(buf, tsroot, src, spec, dfreg, dfrec, esc)
    local lexscopes = spec.lexical_scopes
    local wrapctx -- statement wrapper node id -> the body context its children belong to (see stmtctx)
    local idt = spec.mention_types or MENTION_ID
    local wgate, is_write, guards = spec.write_gate, spec.is_write, spec.guards
    local wq, wqn = {}, 0 -- queued write mentions (stride 5, see below)
    local nm = buf.nm or 0 -- mention ordinal (continues across region calls)
    -- WHICH PARENT TYPES CARRY A FIELD ACCESS. The bracket forms and php's
    -- `variable_name` sigil are listed (their key is an expression, so they are
    -- not in member_positions); the DOT forms are folded in from the spec, so a
    -- language declaring a member form gets field capture for free instead of
    -- waiting for someone to remember this table (CART-0530).
    -- WHICH PARENT TYPES CARRY A FIELD ACCESS — folded in from BOTH declarations,
    -- so a language gets field capture by declaring its forms rather than by
    -- someone remembering this table. `variable_name` is php's sigil wrapper and
    -- has no other home.
    local FLDGATE = { variable_name = true }
    for nt in pairs(spec.member_positions or {}) do FLDGATE[nt] = true end
    for nt in pairs(spec.index_positions or {}) do FLDGATE[nt] = true end
    local dfid = spec.df_ids
    local modskip = spec.binding_modifiers -- CART-0234
    local nread = spec.nonread_fields -- CART-0403: the legacy df skips the child du skips (flow.nonread_child)
    local nonread_child = nread and require('cartograph.flow').nonread_child
    local escnv = esc and spec.escape_nonvalue -- CART-0236
    -- WHICH PARENT NODE TYPES HOLD A CALLEE NAME, declared per language rather
    -- than guessed from a global list (CART-0499). Same shape as escape_nonvalue
    -- above and keyed the same way — on the PARENT type, which is what the walk
    -- has in hand — because the four-name `or` chain this replaces was inline in
    -- the provider, where nothing could audit it: langaudit cannot see a table of
    -- node-type names (CART-0451) and it certainly cannot see an or-chain.
    local callpos = spec.call_positions
    -- WHICH PARENT NODE TYPES HOLD A MEMBER NAME (CART-0529) — a name reached
    -- THROUGH A RECEIVER. Shipped out of band like buf.fld rather than as a
    -- mention flag, because the flag byte is FULL (MF_GW takes the top two bits,
    -- and its "free when not MF_WRITE" is no help here: the LHS of
    -- `private.Hook.X = X` is exactly a member name in write position).
    local mempos = spec.member_positions
    -- a PACKAGE-QUALIFIED member (go's `htesting.IsTest`): the member is a field_identifier, no mention type, so the
    -- read of another package's var was invisible — declared per spec, resolved through the import binding (CART-1580)
    local qualmem = spec.qualified_member
    -- a macro BODY is opaque text to the grammar (c's preproc_arg): its identifiers are no mentions, so a var read only
    -- through `#define CUR (scm_i_current_thread)` read as dead state — its text is kept for the reduce (CART-1578)
    local mtext = spec.macro_text
    local idxpos = spec.index_positions -- the BRACKET forms (CART-0533)
    local stdlib = spec.stdlib_names or NO_NAMES
    local names, nidx, nok, parts = buf.names, buf.nidx, buf.ok, buf.parts
    local scoped = lexscopes and MF_SCOPED or 0
    local active = {} -- name -> stack of visibility rows (false = scope-wide)
    -- (and, parallel to it, each binding's scope KIND and its declaration's byte span — CART-1010: a mention bound by an
    -- INNER scope names that local, not the module variable of the same name)
    local akind, aspan = {}, {}
    local ctxs, nctx = {}, 0 -- open df contexts (dfrec only), innermost last
    local fnstack, fdepth = {}, 0 -- enclosing fn NODES, for pw attribution
    -- (tracked always — decoupled from the df-record build ctxs above)
    -- ★ A DEEP TREE CONTINUES ON A FRESH LUA STACK (CART-1082). walk recurses once per
    -- tree level, and one Lua stack holds ~2000-3000 of its frames: wine's d3d11 test has
    -- a 3177-deep `comma_expression` chain, and the overflow killed the WHOLE extraction.
    -- Every WALK_SEG levels the next call runs inside a new coroutine, which owns its own
    -- Lua stack; upvalues are shared, so the walk's state is untouched, and a tree
    -- shallower than WALK_SEG (all normal code) never takes the branch — output and JIT
    -- traces are unchanged. An explicit stack would mean rewriting this hot walk's
    -- pre/post hooks (scope push/pop, the df body finalize) for one pathological shape.
    local WALK_SEG, wdepth = 1000, 0
    local dftypes = dfreg and dfreg[DFREG_TYPES]
    -- (the tree's scope model, shared with extract_defs / extract_calls: a scope resolution already harvested is not
    -- harvested again here, and one harvested here is cached for them)
    local sm = lexscopes and tree_model(tsroot, src, spec)

    -- (CART-1659: the CALLS query rides this walk — buf.callm is its compiled matcher (cartograph.tsquery), every
    -- node's matches gathered into buf.callrows with their completion key; extract_calls reads them after. The walk
    -- recurses into every named child with children, and a call is never a leaf: the oracle and graphrows hold it)
    local callm, crows, cdepth = buf.callm, buf.callrows, 1
    local tq_at = callm and require('cartograph.tsquery').at
    local function gather(_, caps, b, dd) crows[#crows + 1] = { caps = caps, byte = b, depth = dd } end
    local croots, cwild = callm and callm.roots, callm and #callm.wild > 0
    local function walk(n, defpos, dfon)
        local nt = n:type()
        if croots and (croots[nt] or cwild) then tq_at(callm, n, gather, cdepth, nt) end
        local pushed
        local entry = lexscopes and lexscopes[nt]
        if entry then
            local t
            if sm then t = sm.symtab(n, entry) else t = {}; entry.harvest(n, src, t) end
            pushed = {}
            for name, b in pairs(t) do
                local a = active[name]
                if not a then a = {} active[name] = a; akind[name] = {}; aspan[name] = {} end
                a[#a + 1] = b.row or false
                local ak, asp = akind[name], aspan[name]
                ak[#ak + 1] = entry.kind or false
                asp[#asp + 1] = b.ab and { b.ab, b.abe } or false
                pushed[#pushed + 1] = name
            end
        end
        local bodyctx = dftypes and dftypes[nt] and dfreg[n:id()] or nil
        -- the statements' owner: the body itself, or a body's STATEMENT WRAPPER (go's statement_list) whose
        -- children are the body's statements
        local stmtctx = bodyctx or (wrapctx and wrapctx[n:id()])
        if bodyctx then
            fdepth = fdepth + 1
            fnstack[fdepth] = bodyctx.node -- always: pw attribution
            if dfrec then                  -- oracle df record build only
                nctx = nctx + 1
                ctxs[nctx] = bodyctx
                bodyctx.stmts = {}
            end
        end
        local callk = callpos and callpos[nt]
        local memk = mempos and mempos[nt]
        -- df def positions are THIS node's gift to its children:
        -- assignment lefts, declarators, transparent wrappers
        local asgleft, decld, dfk, declist
        if nctx > 0 then
            if nt == 'assignment_statement' or nt == 'assignment'
                or nt == 'assignment_expression'
                or nt == 'augmented_assignment_expression'
                or nt == 'variable_assignment' -- bash x=… (name field)
                -- python / ruby / rust COMPOUND assignment (`a += b`): its target is a DEF too — flow's du got this in
                -- CART-0433, and this independent builder must say the same or dfparity reads the fix as a mismatch
                or nt == 'augmented_assignment' or nt == 'operator_assignment'
                or nt == 'compound_assignment_expr'
                -- go `x := …` and `i++` / `i--` write their target (CART-1896, mirrored from flow's du for the same
                -- reason as CART-0433's line above)
                or nt == 'short_var_declaration' or nt == 'inc_statement' or nt == 'dec_statement'
                -- go's select-arm receive WITH a target, `case v, ok := <-ch:` (CART-2261, mirrored from flow's du; a bare
                -- `case <-ch:` has no left and stays a read)
                or (nt == 'receive_statement' and n:field('left')[1] ~= nil)
                or nt == 'update_expression' then -- c / c++ / js / ts / java / php `i++` (CART-2099, mirrored from flow)
                asgleft = n:field('left')[1] or n:field('name')[1] or n:field('argument')[1]
                    or (nt == 'update_expression' and n:named_child(0)) or n:child(0)
                dfk = 1
            elseif nt == 'var_spec' or nt == 'const_spec' then -- go `var a, b = …`: every `name` binds (CART-1896)
                declist = n:field('name')
                dfk = 7
            elseif nt == 'range_clause' then -- go `for k, v := range m`: the left list binds (CART-1896)
                decld = n:field('left')[1]
                dfk = 3
            elseif nt == 'type_switch_statement' then -- go `switch x := v.(type)`: the alias binds (CART-2261, as flow)
                decld = n:field('alias')[1]
                dfk = 3
            elseif nt == 'declaration_command' then -- bash local/declare
                dfk = 2
            elseif nt == 'init_declarator' or nt == 'variable_declarator' then
                decld = n:field('declarator')[1] or n:field('name')[1]
                dfk = 3
            elseif defpos and (nt == 'pointer_declarator'
                or nt == 'array_declarator'
                -- a FUNCTION POINTER's declarator, `(*f)(int)` (CART-2375, mirrored from flow's du): only through a
                -- parenthesized declarator, never a plain prototype's name, never its parameter list
                or (nt == 'function_declarator' and n:field('declarator')[1]
                    -- @langs-ok `parenthesized_declarator` is a C/CPP-ONLY node type, reached only under a C/CPP
                    -- function_declarator; the comparison is false in every other grammar BY DESIGN
                    and n:field('declarator')[1]:type() == 'parenthesized_declarator')) then
                -- C/C++ `Type *p`, `**pp`, `arr[N]`: def-position continues down
                -- the `declarator` field to the inner name (NOT to array `size`
                -- or pointer `type_qualifier`, which are uses/non-names).
                decld = n:field('declarator')[1]
                dfk = 3
            elseif nt == 'declaration' then
                -- C/C++ declaration: EVERY `declarator`-field child is
                -- def-position (bare `int x;` / `Foo *p;`, multi `int a, b;`,
                -- and `= init` via init_declarator). The `type` field is left
                -- alone. This is what defs a NO-INITIALIZER declaration's name
                -- (init_declarator only exists WITH `=`).
                declist = n:field('declarator')
                dfk = 7
            else
                -- def position survives transparent wrappers only; C++
                -- `reference_declarator` (`Type &r`) has no declarator field —
                -- its lone named child IS the inner declarator.
                dfk = defpos and (nt == 'variable_list'
                    or nt == 'variable_name' or nt == 'reference_declarator'
                    or nt == 'parenthesized_declarator' -- (CART-2375, as flow)
                    or nt == 'expression_list' -- go's target list (CART-1896): only ever reached in def position
                    -- php `list($p, $q) = …` / `[$p, $q] = …`: flow made it a def-position wrapper in CART-1667 and
                    -- this builder was never told, so dfparity read 4 mantisbt rows as BOTH over-collects (CART-2100)
                    or nt == 'list_literal')
            end
        end
        local nrc = nctx > 0 and dfon and nread and nread[nt] and nonread_child(n, nread[nt]) -- (CART-0403)
        nrc = nrc and nrc:id() or nil
        -- (the same position for the MENTION: a literal key `{ a = f }` / an annotation's name is no read of a variable
        -- of that spelling — its mention stays, its var link does not, CART-2164)
        local nrk = nread and nread[nt] and nonread_child(n, nread[nt])
        nrk = nrk and nrk:id() or nil
        local i, c = 0, n:named_child(0) -- (named children only: every per-child action below needs a named one — a mention, a statement, a df use — and the 40% that are tokens were 7.9 M node handles per corpus run, CART-1664)
        while c do
            local ct = c:type()
            -- A BINDING MODIFIER (lua 5.4 `<const>`/`<close>`) decorates a declaration and
            -- references nothing, so its subtree is skipped ENTIRELY — no mention, no df
            -- use. Without this the identifier inside it became a mention of a symbol named
            -- `const`, which is a phantom REFERENCE the moment a corpus really has one
            -- (`local const = require 'const'` is idiomatic). Language-declared, because the
            -- same node name is python's field access. CART-0234, the third collector: expr
            -- and flow's du had the identical fabrication.
            if modskip and modskip[ct] then
                i = i + 1
                c = n:named_child(i)
                goto continue_child
            end
            -- LAZY per-child facts: named() is an FFI call and most java
            -- children are anonymous tokens — pay it only on paths that
            -- consume it (the regression the first fused draft measured)
            local cnamed, cdfon, name
            local cdefpos, cdfid
            if nctx > 0 then
                cnamed = c:named()
                if stmtctx and cnamed and not tsutil.COMMENT[ct] then
                    if STMT_WRAPPERS[ct] then
                        -- ★ A WRAPPER IS NOT A STATEMENT (go 0.12's statement_list sits between a block and
                        -- its statements): its children are, exactly as flow's region() flattens it. Without
                        -- this the oracle df saw ONE statement per block while flow saw the real ones, and
                        -- dfparity read 5405 partition mismatches on go that were the ORACLE's (CART-1104).
                        wrapctx = wrapctx or {}
                        wrapctx[c:id()] = stmtctx
                    else
                        -- a body's direct named children ARE its statements
                        stmtctx.cur = { l = c:range() + 1,
                            def = {}, use = {}, dep = {} }
                        stmtctx.sd, stmtctx.su = {}, {}
                        stmtctx.stmts[#stmtctx.stmts + 1] = stmtctx.cur
                    end
                end
                if dfon and cnamed then
                    if dfk == 1 then cdefpos = c == asgleft
                    elseif dfk == 2 then cdefpos = ct == 'variable_name'
                    elseif dfk == 3 then cdefpos = c == decld
                    elseif dfk == 7 then
                        cdefpos = false
                        for _, dd in ipairs(declist) do if c == dd then cdefpos = true break end end
                    else cdefpos = dfk end
                    if ct == 'identifier' or ct == 'name'
                        or (dfid and dfid[ct]) then cdfid = true end
                end
                -- (a literal key / a type's name: no df read, and nothing under it either — CART-0403)
                if nrc and cnamed and c:id() == nrc then cdfid = nil; cdfon = false
                else cdfon = dfon and cnamed and not cdfid end
            else
                cdfon = true -- df restarts fresh at the next body anyway
            end
            if cdfid then
                name = node_text(c, src)
                for k = 1, nctx do
                    local x = ctxs[k]
                    local st = x.cur
                    if st then
                        if cdefpos then
                            if not x.sd[name] then
                                x.sd[name] = true
                                st.def[#st.def + 1] = name
                            end
                        elseif not x.su[name] and not x.sd[name] then
                            x.su[name] = true
                            st.use[#st.use + 1] = name
                        end
                    end
                end
            end
            if mtext and mtext[ct] then
                local l = buf.mtext
                if not l then l = {}; buf.mtext = l end
                local msr, msc = c:range()
                -- (a function-like macro's PARAMETERS are its own names, no var: `#define X(a) (a + g)` reads g only)
                local ps, pset = n:field('parameters')[1], ''
                if ps then
                    for _, pc in tsutil.inamed, ps, -1 do
                        pset = pset .. ',' .. node_text(pc, src)
                    end
                    pset = pset .. ','
                end
                l[#l + 1] = msr; l[#l + 1] = msc; l[#l + 1] = node_text(c, src); l[#l + 1] = pset
            end
            local qop -- (the qualifier's name when c is a qualified member: `pkg` of `pkg.Var`, CART-1580)
            if qualmem then -- (a member that is itself a mention type too: haskell's `M.f` names `f` by a `variable`, CART-2268)
                local qm = qualmem[nt]
                if qm and n:field(qm.member)[1] == c then
                    local op = n:field(qm.operand)[1]
                    if op and op:type() == qm.operand_type then -- (a bare name: the spec's)
                        -- (haskell's `module` node carries its separator — `Foldable.` of `Foldable.toList`; CART-2268)
                        qop = node_text(op, src):gsub('%.$', '')
                    end
                end
            end
            -- (a DECLARATION WITHOUT A VALUE binds the name and reads nothing: lua's `local K` before a later `K = { … }` had
            -- been a whole-value READ of the var on the use axis, so every forward-declared table read as passed around whole
            -- — open to dispatchtab, escaped to effects — CART-2136)
            if (idt[ct] or qop) and (cnamed or cnamed == nil and c:named()) and not (spec.decl_binder and spec.decl_binder(c, n)) then
                if name == nil then name = node_text(c, src) end
                local sr, sc, er, ec = c:range()
                -- THE CALLEE TEST, from the declaration. `callk` is a FIELD NAME
                -- or a named-child INDEX (see spec/contract.lua); the index form
                -- is for grammars that give the position no field at all — a
                -- sexp's head, a rust macro name, bash's command_name — and it
                -- also costs nothing, where field() allocates a table per call.
                -- This is now ONE field() lookup instead of the two the old chain
                -- did for every mention inside any call node.
                local callee = false
                if callk ~= nil then
                    callee = (type(callk) == 'number' and n:named_child(callk)
                        or n:field(callk)[1]) == c
                end
                if escnv and not callee then
                    -- a value mention unless the grammar says this position is
                    -- not one. `nt` is the PARENT type (n is c's parent), which is
                    -- exactly what the spec table is keyed on.
                    local k = escnv[nt]
                    if k == nil or (k ~= true and n:named_child(k) ~= c) then
                        esc[name] = true
                        -- (and where, for a function-local binding's name: its escape counts only inside its scope)
                        local ep = esc['\0pos'] -- (no upvalue: this walk is at LuaJIT's 60)
                        if ep and ep.want[name] then
                            local l = ep.pos[name]
                            if not l then l = {}; ep.pos[name] = l end
                            l[#l + 1] = select(3, c:start())
                        end
                    end
                end
                local idx = nidx[name]
                if not idx then
                    idx = buf.n + 1
                    buf.n = idx
                    nidx[name] = idx
                    names[idx] = name
                    nok[idx] = (#name >= 3 and not stdlib[name]) or nil
                end
                local bound
                local a = active[name]
                if a then
                    for j = #a, 1, -1 do
                        local r = a[j]
                        if r == false or r <= sr then
                            bound = true
                            -- (the FILE-LEVEL binder that names it here, by its row: a same-file function reaches this
                            -- mention only where that binder is its own declaration, CART-2144. Bare ordinals, as buf.inb)
                            if type(r) == 'number' and akind[name] and akind[name][j] == 'module' then
                                local l = buf.bdr
                                if not l then l = {}; buf.bdr = l end
                                l[#l + 1] = nm + 1; l[#l + 1] = r
                            end
                            break
                        end
                    end
                    -- ★ A LOCAL THAT SHADOWS A MODULE BINDING (CART-1010): the innermost binding VISIBLE here — a
                    -- declaration's own value is not yet in its scope (`local level = level` reads the OUTER level; the
                    -- name in the variable list IS the inner binder) — is a block / function / loop local or a parameter,
                    -- over a module-scope binding of the name: the mention names that local, never the module variable.
                    -- Bare ordinals, as buf.rdw
                    local ak, asp = akind[name], aspan[name]
                    local mb = select(3, c:start())
                    -- (a MEMBER name is reached through a receiver — `this.size = size` writes the FIELD — and no local
                    -- binds it, CART-2075)
                    local ismem = false
                    if memk ~= nil then
                        ismem = (type(memk) == 'number' and n:named_child(memk) or n:field(memk)[1]) == c
                    end
                    for j = #a, 1, -1 do
                        local r = a[j]
                        if r == false or r <= sr then
                            local sp = asp[j]
                            if not (sp and mb >= sp[1] and mb < sp[2] and nt ~= 'variable_list') then
                                -- (only a SHADOW: a local / parameter over a MODULE binding of the name further out —
                                -- a java field's own scope, or php, whose scope model holds no module bindings, keep
                                -- their linking. ★ A java FIELD is such an outer binding too (CART-2075): `U(int size) {
                                -- check(size); }` reads the parameter, and had made `use U::U -> var:size`)
                                -- ★ AND WITH NO OUTER BINDING IN THE CHAIN TOO (CART-2076): a local / parameter names that
                                -- local whatever else in the FILE bears its name. java `IndexInput input = values.getSlice()`
                                -- in Int4VectorScorer.create linked `use create -> var:input` — the field of the NESTED class
                                -- ScorerImpl, in no binder of create's chain, reached by the same-file name match
                                local outer = ak[j] == 'local' or ak[j] == 'param'
                                -- (EXCEPT where the language declares a function's variable may BE the file's — php, whose
                                -- included file runs in its includer's function scope: there only a real shadow of an outer
                                -- binding counts, CART-1010's rule as it was)
                                if outer and spec.function_vars_reach_file then
                                    outer = false
                                    for k = j - 1, 1, -1 do
                                        if ak[k] == 'module' or ak[k] == 'field' then outer = true; break end
                                    end
                                end
                                if outer and not ismem then
                                    local l = buf.inb
                                    if not l then l = {}; buf.inb = l end
                                    l[#l + 1] = nm + 1 -- (this mention's ordinal: nm is bumped below)
                                end
                                break
                            end
                        end
                    end
                end
                -- (a word GLUED to an expansion in a concatenation is TEXT, never a function reference, where the spec says
                -- so — bash, CART-2269: `${sgr1}ble-sabbrev$sgr0` is what a torn parse leaves of a quoted string, and `foo$x`
                -- builds a name, it names no function. NOT "anywhere under an ERROR": tree-sitter-bash wraps whole files in
                -- one (blesh contrib/histdb.bash, lines 1..1607), and that dropped real callback arguments with the noise. A
                -- word directly in a `string` would be text too, but tree-sitter-bash never makes one: 0 in 438 files. It
                -- stays a mention; it loses only fn-ref eligibility)
                local torn = false
                if spec.text_words_not_refs then
                    -- (the spec names the container type and the expansion types that glue a word into text)
                    local a = c:parent()
                    local glue = a and spec.text_words_not_refs[a:type()]
                    if glue then
                        for _, sib in tsutil.inext, a, -1 do
                            if sib:named() and glue[sib:type()] then torn = true; break end
                        end
                    end
                end
                -- (a VARIABLE reference names no function where the spec declares its node type one — bash `$x`, CART-1929)
                if spec.var_refs and spec.var_refs[ct] then torn = true end
                local flags = scoped + (nok[idx] and not torn and MF_ELIGIBLE or 0)
                    + (callee and MF_CALLEE or 0) + (bound and MF_BOUND or 0)
                local simple = er == sr and ec == sc + #name
                if not simple then flags = flags + MF_RANGE end
                -- (src: a memo CALL is a write by its method's name; its second answer is the field it writes, `'[]'`
                -- for `cache.computeIfAbsent(k, f)` — a dynamic key, where the capture below says '' or the method's
                -- own name; its third, that the occurrence READS too — the call returns the slot's value, so the
                -- memo is no dead state, CART-1585)
                local iswrite, wfld, wread
                if wgate and wgate[nt] then iswrite, wfld, wread = is_write(c, n, src) end
                if iswrite then flags = flags + MF_WRITE end
                nm = nm + 1
                -- ★ A VOCABULARY WORD AS A VALUE (CART-2135). stdlib_names are CALL words a project def must not absorb
                -- (python's `add`, `get`), so such a name is never an eligible reference — and `OPS = {'add': add}`
                -- registered nothing to the module's own `def add`. A plain IDENTIFIER of that name (the grammar's name
                -- kind, `identifier`) not in call position still names a def of THIS file; the walk lets it
                -- through same-file only. Not a shell WORD or VARIABLE: `builtin bind`, `x=exit`, `local exit=0` in bash
                -- name the builtin, a string or a variable (ble.sh: 31 such links to its own bind / exit / read
                -- wrappers, every one wrong); nor a member name (`value.split`, checked at the walk). Bare
                -- ordinals, as buf.rdw: the flag byte has no bit left.
                if not callee and #name >= 3 and stdlib[name] and buf.vid[ct] then
                    local l = buf.voc
                    if not l then l = {}; buf.voc = l end
                    l[#l + 1] = nm
                end
                -- (and anything BELOW one, CART-2376: a C parameter list's names sit two levels down — `int (*f)(int x)`)
                if (nrk and c:id() == nrk) or (buf.nrdepth or 0) > 0 then -- (CART-2164: bare ordinals, as buf.rdw)
                    local l = buf.nrd
                    if not l then l = {}; buf.nrd = l end
                    l[#l + 1] = nm
                end
                if wread and iswrite then -- (bare ordinals, as buf.mem: the flag byte has no bit left)
                    local l = buf.rdw
                    if not l then l = {}; buf.rdw = l end
                    l[#l + 1] = nm
                end
                -- FIELD CAPTURE: which field does this mention access —
                -- ships as (ordinal, name-id) pairs; the reduce aggregates
                -- per use edge (e.flds). Gated on the parent type: zero
                -- cost for plain mentions.
                if wfld or FLDGATE[nt] then
                    local fname = wfld or mention_field(c, n, src, mempos, idxpos)
                    if fname then
                        local fidx = nidx[fname]
                        if not fidx then
                            fidx = buf.n + 1
                            buf.n = fidx
                            nidx[fname] = fidx
                            names[fidx] = fname
                            nok[fidx] = (#fname >= 3 and not stdlib[fname]) or nil
                        end
                        local l = buf.fld
                        if not l then l = {}; buf.fld = l end
                        l[#l + 1] = nm
                        l[#l + 1] = fidx
                    end
                end
                -- A COMMAND'S ARGUMENT WORD (CART-2264): which command receives it, by name — the reduce decides whether
                -- that command can take a function. Only a command named by a plain word: a dynamic one is not judged.
                -- Ships as (ordinal, name-id) pairs, buf.fld's shape.
                -- (read through `spec`, not a local: the walk is at LuaJIT's 60-upvalue limit)
                local cmdargs = spec.command_args
                if cmdargs and nt == cmdargs.command then
                    local cn = n:field(cmdargs.name)[1]
                    local w = cn and cn:named_child(0)
                    local cname = w and w:type() == cmdargs.word and w:id() ~= c:id() and node_text(w, src) or nil
                    if cname and cmdargs.reserved and cmdargs.reserved[cname] then cname = nil end -- (a misparse: not judged)
                    if cname then
                        -- (a FORWARDER — `builtin X …` — is judged by X, for the words after X; X itself stays `builtin`'s)
                        if cmdargs.forward and cmdargs.forward[cname] then
                            local x = n:field(cmdargs.arg)[1]
                            if x and x:type() == cmdargs.word and x:id() ~= c:id() then cname = node_text(x, src) end
                        end
                        local cidx = nidx[cname]
                        if not cidx then
                            cidx = buf.n + 1
                            buf.n = cidx
                            nidx[cname] = cidx
                            names[cidx] = cname
                            nok[cidx] = (#cname >= 3 and not stdlib[cname]) or nil
                        end
                        local l = buf.cmda
                        if not l then l = {}; buf.cmda = l end
                        l[#l + 1] = nm
                        l[#l + 1] = cidx
                    end
                end
                -- MEMBER NAME (CART-0529): this mention is reached through a
                -- receiver, so the unique-function index must not claim it.
                -- Ships as bare ordinals, the cheap half of buf.fld's shape.
                if memk ~= nil then
                    local mc = type(memk) == 'number' and n:named_child(memk)
                        or n:field(memk)[1]
                    if mc == c then
                        local l = buf.mem
                        if not l then l = {}; buf.mem = l end
                        l[#l + 1] = nm
                        -- (a member name READS NO VARIABLE where the language says so — lua, whose variables are bare
                        -- names: `Log.debug_log`, `storage.x.space_collision_layer` linked data.lua's globals, CART-1116 —
                        -- except through the global table, `_G.x` being the global x. Bare ordinals, as buf.mem)
                        local mnv = spec.member_reads_no_var
                        if mnv then
                            local rv = n:field(mnv.receiver)[1]
                            if not (rv and buf.vid[rv:type()] and node_text(rv, src) == mnv.global_table) then
                                local ml = buf.mnv
                                if not ml then ml = {}; buf.mnv = ml end
                                ml[#ml + 1] = nm
                            end
                        end
                        -- (a SCOPE PATH, `Math::Rand`: the qualifier is a namespace / class, not a receiver value —
                        -- the read veto spares it, CART-2145; the write veto does not)
                        if spec.scope_paths and spec.scope_paths[nt] then
                            local sl = buf.msp
                            if not sl then sl = {}; buf.msp = sl end
                            sl[#sl + 1] = nm
                            if spec.def_heads and tsutil.defhead(n, spec) then -- (CART-2150: bare ordinals, as buf.nrd's)
                                local l = buf.nrd
                                if not l then l = {}; buf.nrd = l end
                                l[#l + 1] = nm
                            end
                            if spec.def_namespace then -- (its qualifier, for the reduce's path check: ordinal, text — CART-2150)
                                local l = buf.msq
                                if not l then l = {}; buf.msq = l end
                                l[#l + 1] = nm
                                l[#l + 1] = tsutil.scopequal(n, spec.scope_paths, src, node_text, spec.template_params)
                            end
                        end
                    end
                end
                if qop then -- (ordinal + qualifier name: the reduce resolves it through the import binding)
                    local l = buf.qual
                    if not l then l = {}; buf.qual = l end
                    l[#l + 1] = nm
                    l[#l + 1] = qop
                end
                vput(parts, idx)
                vput(parts, sr)
                vput(parts, sc)
                parts[#parts + 1] = string.char(flags)
                if iswrite and guards then
                    -- classify OUT OF LINE (its loops would break the JIT
                    -- trace of this hot loop): queue node + flag-slot index
                    -- + ordinal + the enclosing fn's node (pw attribution)
                    wqn = wqn + 1
                    local b = wqn * 5
                    wq[b - 4], wq[b - 3], wq[b - 2], wq[b - 1] = c, n, #parts, nm
                    wq[b] = fdepth > 0 and fnstack[fdepth] or false
                end
                if not simple then
                    vput(parts, er)
                    vput(parts, ec)
                end
            end
            if c:child_count() > 0 then -- (a count: child(0) materialized a node to test for a leaf)
                -- (a NON-READ child's whole subtree is no variable read: its mentions keep, their var links do not —
                -- CART-2376; a depth on the per-file buffer, so a deep-tree segment below sees it too)
                local nrin = nrk and c:id() == nrk
                if nrin then buf.nrdepth = (buf.nrdepth or 0) + 1 end
                if wdepth < WALK_SEG then
                    wdepth = wdepth + 1; cdepth = cdepth + 1; walk(c, cdefpos, cdfon); wdepth = wdepth - 1; cdepth = cdepth - 1
                else
                    local saved = wdepth; wdepth = 0
                    local co = coroutine.create(walk)
                    cdepth = cdepth + 1
                    local ok, err = coroutine.resume(co, c, cdefpos, cdfon)
                    cdepth = cdepth - 1
                    wdepth = saved
                    if not ok then error(err, 0) end
                    -- a yield inside the segment would stop HERE and leave the walk half done: refuse
                    if coroutine.status(co) ~= 'dead' then error('collect_mentions: a deep-tree segment yielded (CART-1082)', 0) end
                end
                if nrin then buf.nrdepth = buf.nrdepth - 1 end
            end
            i = i + 1
            c = n:named_child(i)
            ::continue_child::
        end
        if bodyctx then
            fdepth = fdepth - 1
        end
        if bodyctx and dfrec then
            nctx = nctx - 1
            bodyctx.cur, bodyctx.sd, bodyctx.su = nil, nil, nil
            local stmts = bodyctx.stmts
            if #stmts > 0 then
                -- dependencies + free inputs
                local defined, inputs, inset = {}, {}, {}
                for _, p in ipairs(bodyctx.params or {}) do defined[p] = 0 end
                for si, st in ipairs(stmts) do
                    for _, u in ipairs(st.use) do
                        local from = defined[u]
                        if from and from > 0 then
                            st.dep[#st.dep + 1] = { from = from, var = u }
                        elseif from == nil and not inset[u] then
                            inset[u] = true
                            inputs[#inputs + 1] = u
                        end
                    end
                    for _, d in ipairs(st.def) do
                        defined[d] = defined[d] or si
                    end
                end
                bodyctx.node.df = { inputs = inputs, stmts = stmts }
            end
            bodyctx.stmts = nil
        end
        if pushed then
            for k = #pushed, 1, -1 do
                local nm_ = pushed[k]
                local a = active[nm_]
                a[#a] = nil
                local ak, asp = akind[nm_], aspan[nm_]
                ak[#ak] = nil; asp[#asp] = nil
            end
        end
    end
    walk(tsroot, false, true)
    buf.nm = nm
    -- the deferred guard classification: a tight monomorphic loop, the
    -- flag byte patched in place (each flag is its own parts slot). The
    -- param predicate (±index) can't ride the FULL flag byte — it ships
    -- as flat (ordinal, gp) pairs on the buffer (JSON-safe for workers).
    local pwseen, swseen
    for i = 1, wqn do
        local b = i * 5
        local g, gp, pw = guard_class(wq[b - 4], wq[b - 3], src, guards)
        if g > 0 then
            local slot = wq[b - 2]
            parts[slot] = string.char(parts[slot]:byte() + g * MF_GW)
        end
        if gp then
            local l = buf.gp
            if not l then l = {}; buf.gp = l end
            l[#l + 1] = wq[b - 1]
            l[#l + 1] = gp
        end
        -- the param-write fact lands on the FN NODE (a node fact, minted
        -- at extract; refresh re-extracts the file, so it stays fresh)
        local fnode = pw and wq[b]
        if fnode then
            local set = fnode._pwset
            if not set then set = {}; fnode._pwset = set; pwseen = pwseen or {}; pwseen[#pwseen + 1] = fnode end
            set[pw] = true
        end
        -- (a STORE through a captured or aliased name — what it writes, a node fact like pw: CART-1693)
        if guards.store_root and wq[b] then
            local c = wq[b - 4]
            local top = chain_top(c, wq[b - 3])
            if top ~= c and leftmost(top) == c then
                local sw = guards.store_root(c, src)
                if sw then
                    local fn2 = wq[b]
                    local set = fn2._swset
                    if not set then set = {}; fn2._swset = set; swseen = swseen or {}; swseen[#swseen + 1] = fn2 end
                    set[sw] = true
                end
            end
        end
    end
    for _, fn2 in ipairs(swseen or {}) do
        local set = fn2._swset
        for _, x in ipairs(fn2.sw or {}) do set[x] = true end
        local arr = {}
        for x in pairs(set) do arr[#arr + 1] = x end
        table.sort(arr)
        fn2.sw, fn2._swset = arr, nil
    end
    if pwseen then
        for _, fnode in ipairs(pwseen) do
            local set = fnode._pwset
            if set then
                local arr = fnode.pw or {}
                for _, x in ipairs(arr) do set[x] = true end
                local out2, k2 = {}, 0
                for x in pairs(set) do k2 = k2 + 1; out2[k2] = x end
                table.sort(out2)
                fnode.pw = out2
                fnode._pwset = nil
            end
        end
    end
end

--- WHICH FILES DEFINE A VAR, derived from the lookups the pass already holds
--- rather than threaded alongside `fn_ranges`. Four call paths supply that table
--- (fused inline, refresh, the parallel accumulator, the demand materializer)
--- and a fifth field would have to survive worker serialization on one of them;
--- `var_named` is already on all four, so the answer is a fold over it.
--- Memoized on L, which lives exactly as long as one pass.
--- NARROW CAVEAT: under `narrow` (the demand path) var_named is name-filtered,
--- so this set is too -- a file whose only var is outside the wanted name set
--- reads as having none. That path materializes one file for one query and its
--- mentions were already narrowed; noted rather than papered over.
--- THE INNERMOST FUNCTION RANGE CONTAINING A LINE, as an index built once per range list
--- (CART-1056). `fn_at` was a linear scan of the file's ranges, called once per call site and
--- once per mention: calls x functions per file. Hive's 12 MB ThriftHiveMetastore.java made
--- resolve_setup QUADRATIC (3.6 s -> 16.2 s -> 53.9 s over 5/10/20% of the file) and the whole
--- repo ran for hours. Found blind by cartograph's own loopcost lens (CART-1057).
--- ★ THE SAME ANSWER, NOT A NEW RULE: of the ranges that contain the line, the greatest start
--- wins and, among equal starts, the LAST in list order (the scan's `r.s >= best.s`). `A[L]` holds
--- that answer over the ranges that contain L unconditionally; with `col_aware`, a range STARTING
--- on L contains L only when it opens at or before `col` (CART-0813), so those sit in `S[L]` and
--- are decided per query. Pinned against the linear scan in tests/loopcost_spec.lua.
local function innermost_index(ranges, col_aware)
    local A, S, E, pos = {}, {}, {}, {}
    for i, r in ipairs(ranges) do
        pos[r] = i
        local from, to = r.s, r.e
        if col_aware then
            local b = S[r.s] or {}; b[#b + 1] = r; S[r.s] = b
            from = r.s + 1
            -- (and a range ENDING on a later line with an end column contains that line only BEFORE it: a mention
            -- after a same-line callback — `run(function () … end, t)` — is not the callback's, CART-1590)
            if r.ec and r.e > r.s then
                local x = E[r.e] or {}; x[#x + 1] = r; E[r.e] = x
                to = r.e - 1
            end
        end
        for L = from, to do
            local cur = A[L]
            if not cur or r.s >= cur.s then A[L] = r end
        end
    end
    -- the scan's order: the LATEST start wins, a tie the LAST in list order
    local function better(r, best) return not best or r.s > best.s or (r.s == best.s and pos[r] > pos[best]) end
    return function(line, col)
        local best = A[line]
        local b = S[line]
        if b then
            for _, r in ipairs(b) do
                if (col == nil or (r.sc or 0) <= col)
                    and (r.e > line or col == nil or r.ec == nil or col < r.ec) and better(r, best) then best = r end
            end
        end
        local x = E[line]
        if x then
            for _, r in ipairs(x) do
                if (col == nil or col < r.ec) and better(r, best) then best = r end
            end
        end
        return best
    end
end
M._innermost_index = innermost_index

local function var_files(L)
    local s = L._varfiles
    if not s then
        s = {}
        for _, lst in pairs(L.var_named or {}) do
            for _, v in ipairs(lst) do s[v.file] = true end
        end
        L._varfiles = s
    end
    return s
end

--- Replay the id-pass decisions over a collected buffer: pure lookups
--- against L (the same callback contract id_pass always took).
local function reduce_mentions(file, buf, L)
    -- NO EARLY RETURN ON A FILE WITHOUT FUNCTIONS. `fn_at` below is allowed to
    -- answer nil now (the mention belongs to the module), so an empty extent
    -- list is a working input rather than a reason to stop -- and stopping here
    -- was the third gate, after the two in extract, that made a php config
    -- file's file-scope writes unreachable (CART-0479).
    local ranges = L.fn_ranges[file] or {}
    -- ...but the FN-REF half of this pass stays scoped to files that always had
    -- it. Opening the gate for var-only files scaled `reg` edges on mantis from
    -- 751 to 4047 (CART-0501 holds that measurement, and it must be RE-RUN: it
    -- was taken while `iscall` was still blind to php, so most of those 4047
    -- were mislabelled calls that v145 has since removed).
    -- ★ THE ENTANGLEMENT THIS COMMENT USED TO CLAIM IS GONE. It said fixing the
    -- call-position list was blocked on owner-less call sites, because "the reg
    -- edge is today the only record the call happened". It was not:
    -- own_module_calls (v107) already adds a REF EDGE FROM THE ENCLOSING REGION
    -- for every resolved module-level call — measured on full mantisbt, 10949
    -- owner-less resolved calls and exactly 10949 region-sourced ref
    -- occurrences. So v145 named the call positions on its own, and of 724
    -- removed (file -> target) reg pairs ZERO were left without a surviving
    -- edge. What CART-0455 still owns is the `fn` FIELD (own_module_calls adds
    -- an edge and never sets it), which is why no altitude can list those calls
    -- — a different fact from reachability, and not touched here.
    local fnref_ok = L.fn_ranges[file] ~= nil
    local fnrefs = buf.fnrefs
    local names = buf.names
    local at_line -- built on the first query (innermost_index; a file may ask none)
    -- (COLUMN-aware, as the call sites' fn_at is since CART-0813: a callback opened on the mention's line contains
    -- only what follows its start — `cache.computeIfAbsent(k, x -> 1)` reads cache in the METHOD, CART-1586)
    local function fn_at(line, col)
        at_line = at_line or innermost_index(ranges, true)
        local best = at_line(line, col)
        return best and best.id
    end
    -- does a function CONTAINING (line, col) bind `name` itself (fnRanges[].b, CART-0629)? Not when the target IS one
    -- of that function's bindings of the name: the target itself, or a plain function def written INSIDE it, which
    -- rebinds the local (`def f(wraps=None): if wraps is None: def wraps(): …; Mock(wraps=wraps)` — the mention may be
    -- that def; an object-literal method `locked: function` binds no local, so it does not count). The index
    -- name -> binding ranges is built on first use.
    local bindIdx
    local function binds_name(name, line, col, target)
        if not bindIdx then
            bindIdx = {}
            for _, r in ipairs(ranges) do
                for _, nm in ipairs(r.b or {}) do
                    local l = bindIdx[nm]
                    if not l then l = {}; bindIdx[nm] = l end
                    l[#l + 1] = r
                end
            end
        end
        for _, r in ipairs(bindIdx[name] or {}) do
            local rebound = target.rebinds and target.file == file and target.line >= r.s and target.line <= r.e
            if r.id ~= target.id and not rebound
                and (line > r.s or (line == r.s and (r.sc or 0) <= col))
                and (line < r.e or (line == r.e and (r.ec == nil or col < r.ec))) then
                return true
            end
        end
        return false
    end
    local useEdge, regEdge = {}, {}
    local wmode = buf.wmode
    local gpmap
    if buf.gp then
        gpmap = {}
        for i = 1, #buf.gp, 2 do gpmap[buf.gp[i]] = buf.gp[i + 1] end
    end
    local memset
    if buf.mem then
        memset = {}
        for _, o in ipairs(buf.mem) do memset[o] = true end
        -- (a scope-path member is no receiver read: the READ veto below skips it, CART-2145)
        for _, o in ipairs(buf.msp or {}) do memset[o] = 'path' end
    end
    local qualmap -- ordinal -> the qualifier's name, for a package-qualified member (CART-1580)
    if buf.qual then
        qualmap = {}
        for i = 1, #buf.qual, 2 do qualmap[buf.qual[i]] = buf.qual[i + 1] end
    end
    local fldmap
    if buf.fld then
        fldmap = {}
        for i = 1, #buf.fld, 2 do fldmap[buf.fld[i]] = buf.fld[i + 1] end
    end
    local cmdamap -- ordinal -> the name-id of the command an argument word is passed to (CART-2264)
    if buf.cmda then
        cmdamap = {}
        for i = 1, #buf.cmda, 2 do cmdamap[buf.cmda[i]] = buf.cmda[i + 1] end
    end
    local vocset -- the vocabulary-word VALUE mentions (by ordinal): eligible for a SAME-FILE function only (CART-2135)
    if buf.voc then
        vocset = {}
        for _, v in ipairs(buf.voc) do vocset[v] = true end
    end
    local inbset -- the occurrences bound by an INNER scope's local (CART-1010)
    if buf.inb then
        inbset = {}
        for _, o in ipairs(buf.inb) do inbset[o] = true end
    end
    local nrdset -- the occurrences in a NON-READ position (a literal key, an annotation's name): no var link (CART-2164)
    if buf.nrd then
        nrdset = {}
        for _, o in ipairs(buf.nrd) do nrdset[o] = true end
    end
    -- the MEMBER names that read no variable (spec.member_reads_no_var, CART-1116): never a var link, here or across files
    if buf.mnv then
        nrdset = nrdset or {}
        for _, o in ipairs(buf.mnv) do nrdset[o] = true end
    end
    local msqmap -- ordinal -> a scope path's qualifier text (`a::b` of `a::b::f`), CART-2150
    if buf.msq then
        msqmap = {}
        for i = 1, #buf.msq, 2 do msqmap[buf.msq[i]] = buf.msq[i + 1] end
    end
    local bdrset -- ordinal -> the row of the file-level binder naming the occurrence (CART-2144)
    if buf.bdr then
        bdrset = {}
        for i = 1, #buf.bdr, 2 do bdrset[buf.bdr[i]] = buf.bdr[i + 1] end
    end
    local rdwset -- the occurrences that write AND read (a memo call, CART-1585)
    if buf.rdw then
        rdwset = {}
        for _, o in ipairs(buf.rdw) do rdwset[o] = true end
    end
    local ord = 0
    local m = buf.m
    local i, len = 1, #m
    while i <= len do
        local idx, sr, sc, flags
        idx, i = vget(m, i)
        sr, i = vget(m, i)
        sc, i = vget(m, i)
        flags = m:byte(i)
        i = i + 1
        ord = ord + 1
        local name = names[idx]
        local er, ec = sr, sc + #name
        local gw = 0
        if flags >= MF_GW then
            gw = (flags - flags % MF_GW) / MF_GW
            flags = flags % MF_GW
        end
        local write
        if flags >= MF_WRITE then
            write = true
            flags = flags - MF_WRITE
        end
        if flags >= MF_RANGE then
            flags = flags - MF_RANGE
            er, i = vget(m, i)
            ec, i = vget(m, i)
        end
        local scoped = flags >= MF_SCOPED
        local bound = flags % MF_SCOPED >= MF_BOUND
        local callee = flags % MF_BOUND >= MF_CALLEE
        local eligible = flags % MF_CALLEE >= MF_ELIGIBLE
        local sameonly = not eligible and vocset and vocset[ord] and not (memset and memset[ord]) or false
        if sameonly then eligible = true end
        -- (a QUALIFIED member `pkg.Var` names the var of that name in the package the file imports as pkg — the import
        -- binding's directory, unique there — and nothing else: no fn-ref, no name join; a qualifier that is no import
        -- (a struct value's field) names nothing. CART-1580)
        local qualord = qualmap and qualmap[ord]
        local qvar
        if qualord then
            local tgt = L.bind_of and L.bind_of[file] and L.bind_of[file][qualord]
            local list = tgt and L.var_named[name]
            if list then
                local dir = tgt:match('^(.*)/[^/]*$') or ''
                for _, v in ipairs(list) do -- (a package declares a var name once: the directory's is THE one)
                    if (v.file:match('^(.*)/[^/]*$') or '') == dir then qvar = v end
                end
            end
        end
        -- `memset[ord]`: a MEMBER NAME has a receiver, and
        -- L.fn_unique is a corpus-wide index of BARE names — matching one against
        -- the other is not evidence, it is a coincidence of spelling. Measured
        -- fabrications this removes: `db.ResetProfile = DBObjectLib.ResetProfile`
        -- -> an unrelated addon's local ResetProfile;
        -- `_G.debugstack():match(…)` -> another module's local `match`.
        -- The REFERENCE is real; the target was invented, and absence beats a
        -- fabricated target until receiver typing can name the right one.
        -- ★ READS TOO, NOT ONLY WRITES (CART-2145). The veto had been `write and …`, so a member READ still reached
        -- any unique def that was not confined: `x:gsub(…)` -> hazard.lua's gsub (1,155 sites on self),
        -- `basket.currency` -> a template filter, `data.components` -> library.lua's, a def head
        -- `function Command.teleport_to_zone(` -> another file's function. Measured over 17 corpora: ~4,800 edges
        -- gone, every sampled one wrong but two that a unique name made right by coincidence.
        -- ✗ EXCEPT A SCOPE PATH (spec.scope_paths): C++ `Math::Rand()` names the namespace's def, and today this
        -- index is the only route to it (cppmodern 367 right edges) — CART-2148 is the resolver's own path.
        local mk = memset and memset[ord]
        if eligible and not callee and fnrefs and fnref_ok
            and not (mk and (write or mk ~= 'path')) then
            local u
            -- ★ A QUALIFIED NAME NAMES ITS QUALIFIER'S MODULE'S DEF, NOT A SPELLING (CART-2268). `Q.f` reaches f only in a file
            -- the mentioning file imports AS Q (haskell lets several imports share one alias: `import qualified Data.List as
            -- List` beside `import qualified Data.Maybe as List (mapMaybe)`), or — no alias — whose module the spec's own
            -- resolve_import names among this file's imports (`Data.List.sort` after `import qualified Data.List`); exactly
            -- one such def, else nothing. The corpus-unique index had answered by spelling: ghc base's `List.intersperse`
            -- inside NonEmpty's own intersperse linked to itself, `F.foldl'` to Data/Functor/Compose.hs's instance-local
            if qualord and L.qual_of then
                local q = L.qual_of[file]
                local tos = q and q.binds[qualord]
                if not tos then
                    -- (the module's OWN name is a qualifier too: GHC/Weak/Finalize.hs's export list names
                    -- `GHC.Weak.Finalize.runFinalizerBatch`, which no import binds)
                    local cand = { [file] = true }
                    for f in pairs(q and q.imports or {}) do cand[f] = true end
                    local _, qsp = elang_for(file)
                    local hit = qsp and qsp.resolve_import and qsp.resolve_import(qualord, cand)
                    tos = hit and { hit } or nil
                end
                for _, to in ipairs(tos or {}) do
                    local fu = L.fn_unique[name]
                    local c = fu and fu.file == to and fu or (L.fn_infile[to] and L.fn_infile[to][name]) or nil
                    if c then
                        if u and u ~= c then u = false; break end
                        u = c
                    end
                end
                u = u or nil
            else
                u = L.fn_unique[name]
            end
            -- ★ A SCOPE PATH NAMES ITS SCOPE'S DEF (CART-2150): `CpuFeatures::IsSupported(AVX)` is no reference to maglev's
            -- free IsSupported. Where every segment of the qualifier is a namespace / class the tree knows, the unique
            -- def must live in it (its path ends with the qualifier); an alias (`i::`) or an outside namespace decides nothing
            if u and mk == 'path' and msqmap and L.scope_names then
                local q = msqmap[ord]
                if q and not tsutil.scopefits(q, u, L.scope_names) then u = nil end
            end
            -- ★ A NAME SEVERAL FILES DEFINE IS THIS FILE'S OWN, WHERE IT DEFINES ONE (CART-2144). Only a corpus-unique name
            -- had been looked up, so 7kaa's OGAMEMP.cpp, passing its `static void disp_virtual_button` as a callback 99
            -- times, reached nothing (one of three same-named statics; before CART-2142, the wrong file's). The guards
            -- below still hold: visible at the site (not nested in another function), not a binding the function makes
            -- (a PLAIN def only — one that binds its name where it is written: a table field's `text = function …` is no
            -- bare name, and `text:gsub(…)` on a local of that spelling had reached it)
            -- and not a SCOPE PATH (`StrUtils::ToString` names the namespace's, not this file's ToString), and never where an
            -- INNER scope's local or parameter binds the name at the site (inbset, CART-1010): `local paths = {}` inside an
            -- anonymous callback is that local — binds_name knows only named functions' binders
            if not u and L.fn_infile and not mk and not (inbset and inbset[ord]) then
                local fi = L.fn_infile[file]; u = fi and fi[name] or nil
                if u and not u.rebinds then u = nil end
                -- (where the language has a scope model and the def is a LEXICAL binder in it, the mention must be BOUND: a
                -- free name is a global, and lua's model keeps one binder per name per scope, so `local tally = {}` before
                -- `local function tally` leaves the earlier mention unbound — the table, not the function below it. A C /
                -- C++ static (flocal, file-local by linkage) is no scope binder: its mentions are unbound by design)
                if u and scoped and not bound and not u.flocal then u = nil end
                -- (and where a FILE-LEVEL binder names it at the site, that binder must be the function's own declaration:
                -- `local tally = {}` at file level is not a `local function tally` declared inside a block further down)
                local br = bdrset and bdrset[ord]
                if u and br and br ~= u.line then u = nil end
            end
            -- (a mention in a NON-READ position — lua's table-constructor key, CART-2164's mark — names no function either:
            -- `{ value = v }` had linked the key to a function called value)
            if u and nrdset and nrdset[ord] then u = nil end
            -- ★ AN EXTERNAL COMMAND'S ARGUMENT NAMES NO FUNCTION (CART-2264): `make clean` inside clean() is a word handed
            -- to make, which cannot call a shell function. The command is EXTERNAL exactly where the call resolver presumes
            -- so: a PLAIN name (no `ns/` / `ns#` prefix — the aperture rule's pattern, which REFUSES a namespaced name
            -- because eval may define it: ble.sh's `ble/util/idle.push f` is no external) that no corpus function has
            -- (L.fn_any) and that is no builtin taking a function (spec.command_args.takes_fn). Without the index nothing
            -- is vetoed
            if u and cmdamap and cmdamap[ord] and L.fn_any then
                local cmd = names[cmdamap[ord]]
                local _, csp = elang_for(file)
                local tf = csp and csp.command_args and csp.command_args.takes_fn
                if not L.fn_any[cmd] and not (tf and tf[cmd]) and not cmd:match('^[^/#]+[/#]') then u = nil end
            end
            -- ★ ANOTHER FILE'S CONFINED LOCAL IS NO TARGET BY NAME (CART-2142) — the call resolver's rule (CART-0230 /
            -- CART-1081, `confined`), which this walk never asked: nvim-nio's `tasks.wrap(...)` sites, and its own
            -- `function nio.tasks.wrap`, linked (hedged) to scripts/gendocs.lua's never-escaping `local function wrap`
            if u and L.confined and L.confined(u, file) then u = nil end
            if u and sameonly and u.file ~= file then u = nil end -- (a vocabulary word reaches only this file's def)
            if u and L.scopes and L.scopes[u.file] ~= L.scopes[file] then
                u = nil -- unique, but across a boundary
            end
            -- (and never across LANGUAGES: a lua mention `desc` named luajs/pack.js's function, CART-1604 — the var
            -- fallback's partition, CART-1587)
            if u and u.file ~= file and not M._same_family(u.file, file) then u = nil end
            -- lexical-first (scope-model step 3): a BOUND name never
            -- crosses the file boundary
            if u and scoped and u.file ~= file and bound then u = nil end
            -- (a same-file def NESTED in another function is that function's: a mention outside it names no such fn —
            -- `pcall(require, m)` had reached another function's `local require = function () end`, CART-1562)
            if u and u.file == file and not M._visible_from(u.id, ranges, sr, sc) then u = nil end
            -- ★ A NAME A FUNCTION BINDS ITSELF IS THAT BINDING (CART-0629). A mention inside a function whose params or
            -- own locals name it — that function, or any enclosing one — is the binding, never a top-level function of
            -- the name: `def same(dir): return len(dir)` had linked `same -> dir` at the parameter and at `len(dir)`.
            -- The lexical guard above fences only CROSS-file and only where a spec declares scopes; this needs neither,
            -- because the binder lists ride the ranges (fnRanges[].b). Absence beats a fabricated target.
            if u and not qualord and binds_name(name, sr, sc, u) then u = nil end -- (`Q.f` is no local: CART-2268)
            if u and not (u.file == file and sr == u.line) then
                local from = fn_at(sr, sc)
                -- (a mention of a function AT COLUMN 0 INSIDE ITSELF is a further clause's head — haskell's
                -- `double 0 = 0` / `double x = x * 2` — no reference, CART-2144)
                if from == u.id and sc == 0 then u = nil end
            end
            if u and not (u.file == file and sr == u.line) then
                local from = fn_at(sr, sc)
                local at = { start = { line = sr, char = sc },
                    ['end'] = { line = er, char = ec } }
                if from then
                    L.addref(from, u.id, at, true)
                else
                    -- referenced from top-level DATA (a dispatch table /
                    -- registry): the fn is kept alive, and the reference is
                    -- a REGISTRATION edge from this module — an alibi you
                    -- can descend into.
                    -- This used to ALSO set the node's cbarg mark. It no longer
                    -- does: the `reg` edge below is minted from the same branch,
                    -- so the flag was a strictly redundant copy of an edge —
                    -- and being a node field it was INDISTINGUISHABLE from the
                    -- two cbarg classes that mean something else (a table-field
                    -- def; a callback argument). That mattered because cbarg
                    -- gates the same-file CONFIRMED tier while this pass runs
                    -- AFTER resolution: extract resolved before the mark existed
                    -- and confirmed, relink read it off the ingested node and
                    -- hedged — the whole extract-vs-relink divergence
                    -- tools/resolveparity measures. Extract was the one that was
                    -- RIGHT (`local function f` called directly from the same
                    -- file is confirmed; appearing in the module's `return {...}`
                    -- export table does not make that call dynamic), so the cure
                    -- is to stop feeding this class to resolution at all.
                    -- Consumers that want "referenced from data" ask the edge:
                    -- band:registrants(id) / :n_registrants(id).
                    -- [[cartograph-merging-strategies]]
                    local rk = file .. '\31' .. u.id
                    local e = regEdge[rk]
                    if not e then
                        e = { from = file, to = u.id, kind = 'reg', at = {} }
                        regEdge[rk] = e
                        L.adduse(e)
                    end
                    e.at[#e.at + 1] = at
                end
            end
        end
        local cands
        if qualord then cands = qvar and { qvar } or nil else cands = L.var_named[name] end
        if nrdset and nrdset[ord] then cands = nil end
        if cands then
            -- THE NEAREST SAME-FILE DECLARATION, not the first one in the list
            -- (CART-0505). One file can hold several vars of one name — java
            -- makes it idiomatic, a `static final … PARSER` per NESTED CLASS —
            -- and taking `cands[1]` gave every mention in the file to whichever
            -- happened to be emitted first: ObjectParserTests.java's
            -- `var:PARSER@811` collected occurrences from line 817 to 1198,
            -- across several classes. Measured populations: 215 same-file links
            -- in libs, 14113 in wow, 0 in django-oscar.
            -- ABOVE WINS, THEN BELOW. The declaration preceding the use is the
            -- one lexical scoping would pick in every language here; the
            -- nearest-below fallback is for java, whose fields are visible to
            -- methods written above them. Distance, not list order, either way —
            -- `cands` order is node-emission order and nothing promises it.
            local var
            do
                local up, down
                for _, v in ipairs(cands) do
                    if v.file == file then
                        if v.line <= sr then
                            if not up or v.line > up.line then up = v end
                        elseif not down or v.line < down.line then down = v end
                    end
                end
                var = up or down
            end
            -- (never to a FILE-LOCAL var, CART-1473: lua's `local x` in one file is not the `x` a free mention in
            -- another file names — it read as a global write rebinding approvals.lua's `verified`)
            -- (and never across LANGUAGES, CART-1587: the unique candidate is unique among the mention's OWN
            -- language's vars — 1007 of 8159 use edges on lua/cartograph linked a free lua name to a var of
            -- luajs/pack.js, the partition CART-1568 gave the call join)
            local xc = not var and M._var_defs(M._lang_list(cands, M.lang_of(file)))
            if xc and #xc == 1 and not xc[1].vlocal
                and not (L.scopes and L.scopes[xc[1].file]
                    ~= L.scopes[file]) then
                -- the cross-file unique fallback only for FREE names:
                -- bound never crosses the file boundary
                if not (scoped and bound) then var = xc[1] end
            end
            if qvar then var = qvar end -- (the import binding decided it, across the package boundary)
            -- (a mention an INNER scope's local binds is that local: no module variable's use — `local level = level;
            -- level = level - 1` had charged a whole-reference write to the module's `level`, CART-1010)
            if inbset and inbset[ord] and not qvar then var = nil end
            -- A MENTION ON *ANY* SAME-FILE HOMONYM'S DEF LINE IS NOT A USE.
            -- The skip used to name only the RESOLVED candidate's line, which
            -- was enough while a file-scope mention was dropped anyway. It is
            -- not enough now: `local x = 1` … `local x = 2` in one lua chunk
            -- mints two var nodes, the loop above resolves both mentions to the
            -- FIRST, and the second one's own def line would arrive here as a
            -- write claiming x@1 was reassigned. Lua says it was not -- that is
            -- a NEW binding shadowing the old -- so the edge would be a
            -- fabrication, and cartograph's own tree holds 90 such pairs.
            -- Whether a redefinition is a re-assignment (php `$g = …` twice) or
            -- a shadow (lua `local` twice) is the declaration-vs-assignment
            -- axis the specs do not carry yet (CART-0500), so this widens the
            -- SKIP: php rival re-assignments stay invisible as writes until
            -- then. Under-reporting is the safe direction; a colliding claim
            -- fabricates. [[cartograph-expr-attribute-collision]]
            local ownline = false
            if var then
                for _, v in ipairs(cands) do
                    if v.file == file and sr == v.line then ownline = true break end
                end
            end
            if var and not ownline then
                -- ★ A FILE-SCOPE MENTION BELONGS TO THE MODULE. `fn_at` is nil
                -- for a mention outside every function extent, and this branch
                -- used to drop it -- while the fn-ref branch twenty lines above
                -- has always fallen back to the FILE node for the same reason
                -- ("referenced from top-level DATA"). The consequence measured
                -- on mantis: 2129 of 2537 vars had NO use edge of any kind and
                -- the state atlas read `const` over the empty set, 84% of every
                -- var the browser can open. A module node's id IS its file
                -- path, so `from` stays a resolvable node id either way.
                -- (The `do` is what the `if from then` guard became: `from`
                -- can no longer be nil, and the block still scopes k/e.)
                local from = fn_at(sr, sc) or file
                do
                    local k = from .. '\31' .. var.id
                    local e = useEdge[k]
                    if not e then
                        e = { from = from, to = var.id, kind = 'use', at = {} }
                        useEdge[k] = e
                        L.adduse(e)
                    end
                    e.at[#e.at + 1] = { start = { line = sr, char = sc },
                        ['end'] = { line = er, char = ec } }
                    -- FIELD FACTS: per-edge per-field packed rw+gw*4
                    -- ('' = whole-var access — rebinds, f(state), pairs)
                    if wmode then
                        local fi = fldmap and fldmap[ord]
                        local fname = fi and names[fi] or ''
                        local fl = e.flds
                        if not fl then fl = {}; e.flds = fl end
                        local cur = fl[fname] or 0
                        local prevrw = cur % 4
                        local rwb = write and (rdwset and rdwset[ord] and 3 or 2) or 1
                        if prevrw ~= rwb and prevrw ~= 3 then
                            prevrw = prevrw == 0 and rwb or 3
                        end
                        local g = (cur - cur % 4) / 4
                        if write then
                            local gg = gw + 1
                            if g == 0 or gg < g then g = gg end
                        end
                        fl[fname] = prevrw + g * 4
                    end
                    -- the write axis: 1 read / 2 write / 3 both, OR of the
                    -- edge's occurrences — only where a classifier ran
                    -- (buf.wmode); elsewhere mode stays ABSENT, never "read"
                    if wmode then
                        local mode = write and (rdwset and rdwset[ord] and 3 or 2) or 1
                        if e.rw ~= mode and e.rw ~= 3 then
                            e.rw = e.rw and 3 or mode
                        end
                        -- guard chain, MIN over write occurrences (a true
                        -- claim about ALL writes): 1 some-unguarded /
                        -- 2 all-guarded / 3 all-SET-ONCE (commutative)
                        if write then
                            local g = gw + 1
                            if not e.gw or g < e.gw then e.gw = g end
                            -- param predicate: kept only when EVERY write
                            -- agrees on the same ±param index (false = dead)
                            local gp = gpmap and gpmap[ord]
                            if e.gp == nil then e.gp = gp or false
                            elseif gp ~= e.gp then e.gp = false end
                        end
                    end
                end
            end
        end
    end
    -- MACRO-BODY READS (CART-1578): every identifier token of a macro body that names a var — the nearest same-file
    -- one, else the unique one in the file's scope — is a READ, owned by the file (whoever expands the macro is not
    -- known here; that the var is read is). Text is scanned, not parsed: a token that is no var names nothing.
    if wmode and buf.mtext then
        local mt = buf.mtext
        for i = 1, #mt, 4 do
            local row, col0, text, pset = mt[i], mt[i + 1], mt[i + 2], mt[i + 3]
            local lrow, lcol = row, col0
            local p = 1
            for s, tok in text:gmatch('()([%a_][%w_]*)') do
                -- (the token's position: rows and columns advance over the text before it)
                local seg = text:sub(p, s - 1)
                local nl = 0
                for _ in seg:gmatch('\n') do nl = nl + 1 end
                if nl > 0 then lrow = lrow + nl; lcol = #seg:match('[^\n]*$') else lcol = lcol + #seg end
                p = s
                local cands = not (pset ~= '' and pset:find(',' .. tok .. ',', 1, true)) and L.var_named[tok] or nil
                local var
                if cands then
                    for _, v in ipairs(cands) do
                        if v.file == file and (not var or v.line > var.line) and v.line <= lrow then var = v end
                    end
                    if not var and #cands == 1 and not cands[1].vlocal and M._same_family(cands[1].file, file)
                        and not (L.scopes and L.scopes[cands[1].file] ~= L.scopes[file]) then var = cands[1] end
                end
                if var then
                    local k = file .. '\31' .. var.id
                    local e = useEdge[k]
                    if not e then
                        e = { from = file, to = var.id, kind = 'use', at = {} }
                        useEdge[k] = e
                        L.adduse(e)
                    end
                    e.at[#e.at + 1] = { start = { line = lrow, char = lcol }, ['end'] = { line = lrow, char = lcol + #tok } }
                    if e.rw ~= 1 and e.rw ~= 3 then e.rw = e.rw and 3 or 1 end
                    local fl = e.flds or {}
                    e.flds = fl
                    local cur = fl[''] or 0
                    local prevrw = cur % 4
                    if prevrw ~= 1 and prevrw ~= 3 then fl[''] = cur - prevrw + (prevrw == 0 and 1 or 3) end
                end
            end
        end
    end
    -- a dead param predicate (conflicting/unguarded writes) reads as absent
    for _, e in pairs(useEdge) do
        if e.gp == false then e.gp = nil end
    end
    -- the per-file identifier NAME SET (the mention index): what lets a
    -- later splice answer "which files mention this global?" without a
    -- corpus scan
    if L.add_names and not buf.noindex and buf.n > 0 then
        local ns = {}
        for j = 1, buf.n do
            if buf.ok[j] then ns[#ns + 1] = names[j] end
        end
        if #ns > 0 then
            table.sort(ns) -- deterministic pack (worker == inline)
            L.add_names(file, '\31' .. table.concat(ns, '\31') .. '\31')
        end
    end
end

-- The id pass: identifier occurrences naming a known top-level var (same
-- file, or unique across the workspace) or — outside call position — a
-- unique function (dispatch tables, registry values). A top-level
-- function reference becomes a `reg` edge, which is what says a
-- dispatch-table entry is not dead code (it used to also flag the node
-- cbarg; see reduce_mentions for why that stopped). Takes SUPPLIED lookups because
-- every decision is corpus-global: slice-local uniqueness is not global
-- uniqueness. This standalone form (read + parse + collect + reduce) is
-- the REFRESH path; the fused extract collects during phase 1 and only
-- reduces here-style at the end — no second parse.
-- L = { fn_unique = name -> {id,file,line,node?} (globally unique fns),
--       var_named = name -> { {id,file,line}, ... } (top-level vars),
--       fn_ranges = file -> { {s,e,id}, ... },
--       addref(from,to,at,inferred), adduse(edge),
--       add_names(file, packed)? — per-file identifier NAME SET (the
--       mention index: \31-separated, sorted; ≥3 chars, stdlib excluded),
--       recorded while we're iterating every identifier anyway. This is
--       what lets a later splice answer "which files mention this
--       global?" without a corpus scan. Gated per language:
--       spec.name_index = false opts a language out (when bare-identifier
--       mention does not imply potential global use). }
local function id_pass(root, files, L, abs, tp)
    tp = tp or transport
    abs = abs or function (f) return root .. '/' .. f end
    for _, file in ipairs(files) do
        -- same widening as the fused gate: a var-only file has mentions
        if L.fn_ranges[file] or var_files(L)[file] then
            local lang, spec = lang_for(file)
            local clang = container_for(file)
            if clang then lang, spec = 'javascript', M.spec.javascript end
            local src = tp.read_source(abs(file))
            local okp, parser = pcall(vim.treesitter.get_string_parser,
                M.parse_view(clang or lang, src or ''), clang or lang)
            if src and okp then
                local troots = container_trees(parser, clang)
                    or { { root = parser:parse()[1]:root(), spec = spec,
                        lang = lang } }
                local buf = mention_buf(spec)
                for _, tr in ipairs(troots) do
                    collect_mentions(buf, tr.root, src, tr.spec)
                end
                buf.m = table.concat(buf.parts)
                reduce_mentions(file, buf, L)
            end
        end
    end
end

--- Global name lookups for the standalone id pass, from a full node set.
--- Used by the parallel driver (phase 2) and refresh (changed files).
--- The global lookups the id pass / mention reduce resolve against.
---
--- NARROWING (`narrow`, index-and-reduce step 2, [[cartograph-merging-strategies]]):
--- a demand query touches a handful of names, and holding the whole corpus's
--- fn_unique/var_named resident to answer it is the cost the thin index exists to
--- avoid. `narrow = { names = <set>, files = <set> }` restricts the RESULT to
--- those names — identical, for every name in the set, to the unnarrowed build.
---
--- The invariant, and it is the whole reason this is a name filter and not a file
--- filter: NARROW THE OUTPUT, NEVER THE EVIDENCE.
---
---   · fn_unique is a CORPUS-WIDE uniqueness claim (count[name] == 1). Filter the
---     nodes by FILE and count undercounts, so a name that is ambiguous across the
---     repo looks unique in the slice and resolves to the wrong def — the ghost/v8
---     bug the parity gate caught, and why a worker slice's "unique" is a batch
---     artifact (see the pre-scan note in extract). Filter by NAME and every
---     bearer of a retained name is still counted, so count is exact.
---   · scopes: `sp.scope(f, fileset, root)` walks UP through `fileset` for a crate
---     root (rust lib.rs/main.rs). Narrowing that fileset erases roots, so two
---     files in different crates would compare equal and cross-crate matches would
---     stop being refused. So `narrow` limits WHICH files get a scope computed —
---     the retained candidates plus the caller's own files, since the reduce
---     compares scopes[candidate.file] against scopes[mention.file] — while the
---     fileset it is computed AGAINST stays the complete module roster.
---
--- That roster is why the module nodes must stay resident wholesale under any
--- future demand loading of `nodes`: one node per file, and the scope evidence
--- depends on all of them.
---@param nodes table
---@param root string
---@param narrow table|nil  { names = set, files = set } — nil = the whole corpus
--- (edges: the graph's IMPORT edges, for the import binding a qualified member resolves through — bind_of, CART-1580)
function M.lookups(nodes, root, narrow, edges, tp)
    local want = narrow and narrow.names or nil
    -- ★ A DEF'S ALT KEYS ARE NAMES TOO (CART-2140). Inline extraction builds fn_unique from `exact`, which holds every
    -- def under its name AND its persisted altkeys (the escape aliases `T.alias = f` gives f, zig's dual key); this
    -- parent-built index for the parallel workers counted names only, so a top-level mention through an alias
    -- (`script.on_event(ev, BnwForce.handle_pre_surface_deleted)`, f = handle_clear) linked inline and not in parallel.
    -- One key list per node, counted together, so uniqueness means what it means inline.
    local function keys_of(n)
        if not n.altkeys then return { n.name } end
        local ks, seen = { n.name }, { [n.name] = true }
        for _, k in ipairs(n.altkeys) do if not seen[k] then seen[k] = true; ks[#ks + 1] = k end end
        return ks
    end
    local count = {}
    for _, n in ipairs(nodes) do
        if (n.kind == 'function' or n.kind == 'method') and not n.torn
            and not n.decl then -- a prototype declaration is not a call target
            for _, k in ipairs(keys_of(n)) do
                if not want or want[k] then count[k] = (count[k] or 0) + 1 end
            end
        end
    end
    local fn_unique, var_named, fn_infile = {}, {}, {}
    for _, n in ipairs(nodes) do
        if n.torn then -- beyond a parse error: never name-matched
        elseif (n.kind == 'function' or n.kind == 'method') and not n.decl then
            for _, k in ipairs(keys_of(n)) do
                if (not want or want[k]) and count[k] == 1 then
                    fn_unique[k] = { id = n.id, file = n.file, sp = tsutil.defpath(n), -- (its scope path, CART-2150)
                        line = atr.sl(n.range), rebinds = (n.kind == 'function' and not n.cbarg) or nil, -- (CART-0629)
                        exported = n.exported, escapes = n.escapes, flocal = n.flocal, fnlocal = n.fnlocal } -- (confined(), CART-2142)
                elseif (not want or want[k]) and count[k] > 1 and n.file then
                    -- (a name several files define: the mentioning file's own one, CART-2144)
                    local fi = fn_infile[n.file]; if not fi then fi = {}; fn_infile[n.file] = fi end
                    fi[k] = fi[k] == nil and { id = n.id, file = n.file, line = atr.sl(n.range),
                        rebinds = (n.kind == 'function' and not n.cbarg) or nil,
                        exported = n.exported, escapes = n.escapes, flocal = n.flocal } or false
                end
            end
        elseif want and not want[n.name] then -- outside the narrowed name set
        elseif n.kind == 'var' and not n.sql and not n.ctype then
            -- interface types/macros (ctype) are browse-only, not use targets
            var_named[n.name] = var_named[n.name] or {}
            table.insert(var_named[n.name],
                { id = n.id, file = n.file, line = atr.sl(n.range), vlocal = n.vlocal, vext = n.vext })
        end
    end
    -- scope map: languages with a resolution boundary (rust crates) get
    -- their id-pass matches confined to it
    local fileset, scopes, any = {}, {}, false
    for _, n in ipairs(nodes) do
        if n.kind == 'module' then fileset[n.file] = true end
    end
    -- which files need one (see the header): the retained candidates' files, so
    -- the reduce can compare a candidate's scope, plus the caller's own files,
    -- whose mentions are the other side of that comparison
    local only
    if narrow then
        only = {}
        for _, e in pairs(fn_unique) do only[e.file] = true end
        for _, lst in pairs(var_named) do
            for _, e in ipairs(lst) do only[e.file] = true end
        end
        for f in pairs(narrow.files or {}) do only[f] = true end
    end
    for f in pairs(fileset) do
        if not only or only[f] then
            local _, sp = elang_for(f)
            if sp and sp.scope then
                scopes[f] = sp.scope(f, fileset, root, tp) -- fileset stays COMPLETE (tp: CART-2286)
                any = true
            end
        end
    end
    -- (confined rides here too: refresh builds its id pass's L from this table, and without it a refreshed file's
    -- mentions reached another file's confined local, which extract and the parallel workers refuse — CART-2142's rule)
    return { fn_unique = fn_unique, fn_infile = fn_infile, var_named = var_named, confined = confined,
        fn_any = count, -- (CART-2264: a command's argument word names a function only if the command is one)
        scope_names = tsutil.scopenames(nodes), -- (CART-2150)
        scopes = any and scopes or nil, bind_of = edges and (M._binding_index(edges)) or nil,
        qual_of = edges and M._qual_index(edges) or nil } -- (CART-2268)
end

--- Fold a standalone id-pass result into a graph: ref pairs dedup into
--- existing edges (like addref). Shared by refresh and the parallel driver.
function M.merge_idpass(data, out, touched)
    local refEdge = {}
    for _, e in ipairs(data.edges) do
        if e.kind == 'ref' then refEdge[e.from .. '\31' .. e.to] = e end
    end
    for _, e in ipairs(out.edges or {}) do
        local k = e.kind == 'ref' and (e.from .. '\31' .. e.to)
        local ex = k and refEdge[k]
        if ex then
            for _, at in ipairs(e.at or {}) do ex.at[#ex.at + 1] = at end
            if not e.inferred then ex.inferred = nil end
        else
            if k then refEdge[k] = e end
            data.edges[#data.edges + 1] = e
        end
        if touched then
            touched[e.from:match('^(.-)::') or e.from] = true
        end
    end
    if out.names then
        data.names = data.names or {}
        for f, s in pairs(out.names) do data.names[f] = s end
        -- (the TOUCHED files, nil = every file: a file the identifier pass left without an entry — a record-only java file
        -- has no function body — is not in out.names, and its definitions still belong in an entry, CART-1008)
        M.index_definitions(data, touched)
    end
end

-- ★ A NAME IS WRITTEN WHERE IT IS DEFINED (CART-1008), so it belongs to its defining file's entry in the mention index.
-- The index records IDENTIFIER occurrences, and a definition whose name is a PROPERTY KEY — an object-literal key
-- (`getJSON: function …` in jQuery.extend({ … })), a class method / field name — is no identifier node: jquery/src
-- had 104 of its 392 nameable definitions in NO file's entry, and `mentions` / lint's "name occurs elsewhere" read
-- "0 files" about a name printed on the defining line. Each file's own definition tails are unioned in, under the
-- index's own rule (3+ characters, the language's stdlib excluded, an identifier-shaped tail — a bracket string
-- `M.handlers['x/y']` has none). NOT "a property key is a mention": a key that defines nothing (`{ type = 'x' }`) stays
-- out. A file the identifier pass gave NO entry (it visits files with a function body or a module variable: a java
-- `record Details(String name, …) {}` has neither, and 38 libs files held 7-9 definitions in no entry) gets one when
-- its language indexes names; a language that opted out (spec.name_index = false, erlang's empty mention_types) gains
-- no entry. `files` = a set keyed by file (nil = every file).
M._DEF_NOINDEX = { module = true, region = true, external = true, file = true }
--- does the mention index hold `file`'s language at all? (an opt-out is a decision: no entry is invented for it)
function M._names_indexed(file)
    local _, sp = lang_for(file)
    return sp ~= nil and sp.name_index ~= false and not (sp.mention_types and next(sp.mention_types) == nil)
end
function M.index_definitions(data, files)
    local names = data.names
    if not names then return 0 end
    local add = {}
    for _, n in ipairs(data.nodes or {}) do
        local f, nm = n.file, n.name
        if f and nm and (not files or files[f]) and not M._DEF_NOINDEX[n.kind] and not n.anon
            and (names[f] or M._names_indexed(f)) then
            local tail = nm:match('([^%.:#>]+)$')
            if tail and #tail >= 3 and tail:match('^[%a_$][%w_$]*[?!=]?$')
                and not (names[f] or ''):find('\31' .. tail .. '\31', 1, true) then
                local _, sp = lang_for(f)
                if not (sp and sp.stdlib_names and sp.stdlib_names[tail]) then
                    local a = add[f]
                    if not a then a = {}; add[f] = a end
                    a[tail] = true
                end
            end
        end
    end
    local n = 0
    for f, set in pairs(add) do
        local all = {}
        for w in (names[f] or ''):gmatch('[^\31]+') do all[#all + 1] = w end
        for w in pairs(set) do all[#all + 1] = w; n = n + 1 end
        table.sort(all)
        names[f] = '\31' .. table.concat(all, '\31') .. '\31'
    end
    return n
end

--- Standalone id pass over `files` with global lookups (parallel phase
--- 2, run inside a worker). Returns { edges = {...}, names = {...} }.
local function idpass_sink(lookups)
    local out = { edges = {}, names = {} }
    local refEdge = {}
    local L = {
        fn_unique = lookups.fn_unique,
        fn_infile = lookups.fn_infile, -- (CART-2144)
        confined = confined, -- (CART-2142)
        var_named = lookups.var_named,
        fn_ranges = lookups.fn_ranges,
        scopes = lookups.scopes,
        scope_names = lookups.scope_names, -- (CART-2150: a hand-kept copy — dropped here, parallel linked what inline refused)
        add_names = function (f, s) out.names[f] = s end,
        addref = function (from, to, at, inferred, tinf)
            local k = from .. '\31' .. to
            local e = refEdge[k]
            if not e then
                e = { from = from, to = to, kind = 'ref', at = {},
                    self = (from == to) or nil, inferred = inferred or nil }
                refEdge[k] = e
                out.edges[#out.edges + 1] = e
            end
            if not inferred then e.inferred = nil end
            e.at[#e.at + 1] = at
        end,
        adduse = function (e) out.edges[#out.edges + 1] = e end,
    }
    -- ★ EVERY OTHER LOOKUP RIDES ALONG, NOT A HAND-KEPT LIST (CART-2268). The list above had dropped bind_of (CART-1580's
    -- `pkg.Var`), fn_any (CART-2264's argument-word veto) and qual_of, so a refreshed file's id pass linked what extract
    -- refuses — the drift scope_names had shown before (CART-2150)
    for k, v in pairs(lookups) do if L[k] == nil then L[k] = v end end
    return L, out
end

function M.id_pass(root, files, lookups, abs, tp)
    local L, out = idpass_sink(lookups)
    id_pass(root, files, L, abs, tp)
    return out
end

--- Parallel phase 2 without processes: reduce SHIPPED mention buffers
--- (collected by phase-1 workers) against parent-built global lookups.
--- Same output contract as M.id_pass.
function M.mention_reduce(files, mentions, lookups)
    local L, out = idpass_sink(lookups)
    for _, file in ipairs(files) do
        local buf = mentions[file]
        if buf then reduce_mentions(file, buf, L) end
    end
    return out
end

-- OVERLAY PACKS ([[cartograph-modular-specs]]): a framework/DSL layer that
-- COMPOSES onto a base language spec — the unit of modularity is the framework,
-- not the language. A pack targets a `lang` and contributes additive vocab
-- (`stdlib_names`, unioned) and def-emitters (`synth_defs`, chained). The base
-- ruby spec stays pure Ruby; the `rails` pack adds the ActiveRecord/ActiveSupport
-- verbs (moved out of ruby.stdlib_names) + association/delegate def-emitters.
-- Activated per-corpus (corpus.packs / opts.packs); measurable with-vs-without.
M.packs = {
    -- (CART-2227) guile's snarf macros: a primitive's C header written as a macro call. The four that DEFINE a C
    -- function share snarf.h's signature (FNAME, PRIMNAME, REQ, OPT, VAR, ARGLIST, DOCSTRING) and expand to
    -- `SCM FNAME ARGLIST`; SCM_PROC / SCM_GPROC only register one and are no header
    guile = {
        lang = 'c',
        src_repair = require('cartograph.spec.tsutil').header_macro_repair({
            names = { SCM_DEFINE = true, SCM_PRIMITIVE_GENERIC = true, SCM_DEFINE_PUBLIC = true, SCM_DEFINE_GSUBR = true },
            name_arg = 1, params_arg = 6, ret = 'SCM' }),
    },
    rails = {
        lang = 'ruby',
        -- ActiveRecord / ActionController / ActiveSupport verbs: framework
        -- methods, refused rather than absorbed by a project def
        stdlib_names = { save = true, update = true, destroy = true,
            find = true, where = true, create = true, build = true,
            params = true, render = true, perform = true, process = true,
            valid = true, present = true, blank = true, errors = true },
        synth_defs = ruby_rails_synth,
        generators = { rails_generator }, -- CART-1125: the same DSL, declared for the shared engine
        -- R5b-more receiver typing ([[cartograph-ruby-arc]]): ActiveRecord class
        -- FINDERS that return a model INSTANCE. `x = User.find(id); x.foo` types
        -- x as User (→ User#foo), riding the R5 ctor-bind path (spec.ctor_finders
        -- threaded into ruby_ctor_binds). ONLY instance-returning finders —
        -- where/all/order return a Relation (NOT an instance), and generic
        -- first/last/take are collection methods on any receiver (measured 0
        -- wins, over-reach risk). Measured +40 sound / 0 loss on the rails corpus.
        ctor_finders = { find = true, find_by = true, ['find_by!'] = true,
            find_or_create_by = true, ['find_or_create_by!'] = true,
            find_or_initialize_by = true, find_sole_by = true },
    },
    -- the test-DSL pack (RSpec + factory_bot) — the second ruby pack, proving
    -- MULTI-PACK composition (rails + rspec) and cleaning the spec-dir census
    -- skew (measured: 45% of spec calls are DSL verbs, all "unresolved" without
    -- it). v1 = VOCAB only: the DSL verbs become honest framework refusals. The
    -- `let`/`subject`/`described_class` DEF-EMITTERS (which need an example-group
    -- block scoping model — spec code is blocks, not methods) are a v2 sub-rung.
    rspec = {
        lang = 'ruby',
        stdlib_names = {
            -- structure + hooks
            describe = true, context = true, it = true, specify = true,
            example = true, before = true, after = true, around = true,
            let = true, ['let!'] = true, subject = true, its = true,
            described_class = true, xit = true, fit = true, pending = true,
            skip = true,
            -- expectations + matchers
            expect = true, to = true, to_not = true, not_to = true,
            eq = true, eql = true, equal = true, be = true, match = true,
            include = true, contain_exactly = true, raise_error = true,
            change = true, have_attributes = true, respond_to = true,
            satisfy = true, start_with = true, end_with = true, be_within = true,
            -- mocks / stubs
            allow = true, receive = true, double = true, instance_double = true,
            class_double = true, spy = true, have_received = true,
            receive_messages = true, expect_any_instance_of = true,
            allow_any_instance_of = true,
            -- shared examples/context
            shared_examples = true, shared_context = true,
            it_behaves_like = true, it_should_behave_like = true,
            include_examples = true, include_context = true,
            -- factory_bot (build/create overlap the rails pack — union is fine)
            build_stubbed = true, attributes_for = true, create_list = true,
            build_list = true, create_pair = true, ['stub_const'] = true,
        },
    },
}

-- Build the effective spec for `lang` when overlay `packs` (a list of pack
-- tables) are active: union stdlib_names, chain synth_defs; everything else is
-- inherited from the base via metatable. Returns nil when no pack targets this
-- lang (the caller keeps the base spec). Pure — never mutates the base.
function M.compose_spec(lang, base, packs)
    if not base then return nil end
    local applicable = {}
    for _, p in ipairs(packs) do
        if p.lang == lang then applicable[#applicable + 1] = p end
    end
    if #applicable == 0 then return nil end
    local composed = setmetatable({}, { __index = base })
    local sn = {}
    for k in pairs(base.stdlib_names or {}) do sn[k] = true end
    local synths = base.synth_defs and { base.synth_defs } or {}
    -- ctor_finders (rails R5b-more): union the packs' instance-returning finder
    -- sets onto the base's (base ruby has none → pure-Ruby stays `.new`-only).
    local cf, cf_any = {}, base.ctor_finders ~= nil
    for k in pairs(base.ctor_finders or {}) do cf[k] = true end
    for _, p in ipairs(applicable) do
        for k in pairs(p.stdlib_names or {}) do sn[k] = true end
        if p.synth_defs then synths[#synths + 1] = p.synth_defs end
        if p.ctor_finders then
            cf_any = true
            for k in pairs(p.ctor_finders) do cf[k] = true end
        end
    end
    composed.stdlib_names = sn
    if cf_any then composed.ctor_finders = cf end
    -- (a pack's source repair runs BEFORE the base spec's: a framework macro the grammar cannot read, CART-2227)
    local reps = {}
    for _, p in ipairs(applicable) do if p.src_repair then reps[#reps + 1] = p.src_repair end end
    if #reps > 0 then
        local base_rep = base.src_repair
        composed.src_repair = function (root, src)
            for _, r in ipairs(reps) do local x = r(root, src); if x then return x end end
            return base_rep and base_rep(root, src) or nil
        end
    end
    if #synths > 0 then
        composed.synth_defs = function (tsroot, src)
            local all = {}
            for _, fn in ipairs(synths) do
                for _, d in ipairs(fn(tsroot, src)) do all[#all + 1] = d end
            end
            return all
        end
    end
    return composed
end

-- A memoized spec-overlay resolver: eff_spec(lang, spec) applies the active pack
-- composition (base ⊕ packs) and the L2 profile overlay (base ⊕ L2), once per
-- lang. extract and relink build the SAME thing over their own active_packs /
-- active_profile — this is that shared closure, memo per call (fresh per builder).
local function spec_overlay(active_packs, active_profile, bounds)
    local composed_spec = {}
    return function (lang, spec, file)
        if not lang then return spec end
        -- ★ PER BOUNDARY (CART-2108): a POLYGLOT root's profile is the file's shard boundary's for its language — the
        -- memo keys on (language, profile), never the language alone: two boundaries of one language may carry two
        -- profiles. A trivial root (bounds nil) keeps the one active profile by language, as before
        local rt = bounds and file and require('cartograph.boundary').resolve(bounds, file, lang) or nil
        local key = bounds and (lang .. '\0' .. (rt or '')) or lang
        local c = composed_spec[key]
        if c == nil then
            c = (#active_packs > 0 and M.compose_spec(lang, spec, active_packs)) or spec
            local prof = bounds and rt and _profile_mod.load(rt) or (not bounds and active_profile and lang == active_profile.lang and active_profile) or nil
            if prof and prof.lang == lang then
                c = setmetatable({ _profile = prof }, { __index = c })
            end
            composed_spec[key] = c
        end
        return c
    end
end

--- MINT per boundary profile (CART-2108): each minting profile mints only the calls whose file its boundary assigns it
--- — otp's port must not mint a javascript call, node's not an erlang one
function M._mint_bounds(data, node_index, bounds)
    local B = require 'cartograph.boundary'
    local total = 0
    for _, rt in ipairs(B.runtimes(bounds)) do
        local prof = _profile_mod.load(rt)
        if prof and prof.mint then
            local port = profile_port(prof)
            local memo = {}
            local function mine(file)
                local m = memo[file]
                if m == nil then m = B.resolve(bounds, file, M.lang_of(file)) == rt; memo[file] = m end
                return m
            end
            total = total + (mint_nodes(data, node_index, prof.runtime .. '::', prof.runtime, function (cget, i)
                local f = cget(i, 'file')
                if not (f and mine(f)) then return nil end
                return port(cget, i)
            end) or 0)
        end
    end
    return total
end

--- ★ THE MINT, THEN THE RETURN ROUNDS ONCE MORE (CART-2110). The profile mint runs after every resolution pass, so a
--- chained call whose determining call only the MINT resolves (`xform.querySelectorAll('f').forEach(…)`: the receiver
--- is untyped, the profile's mint path names ParentNode.querySelectorAll, whose return is NodeListOf) was decided before
--- that return type existed — refused `vocab` cold, while a warm relink, which starts from the minted node, typed it to
--- NodeListOf.forEach. Re-running the rounds over the still-deferred calls when the mint resolved anything, then minting
--- what they staged, gives the cold graph the warm one's answer. Both are idempotent: on a warm relink nothing new lands.
function M._mint_with_returns(data, node_index, exact, addref, mint)
    local r = mint() or 0
    if r == 0 then return end
    local cv = require('cartograph.callview').of(data)
    resolve_returns(cv, node_index, exact, addref, data)
    for i = 1, cv.n do
        if cv.get(i, 'to') and not cv.get(i, 'prov') then cv.set(i, 'prov', 'returns') end
    end
    mint()
end

-- A namespace-aperture refusal resolver: if `name` is prefixed by a registered
-- namespace (ns_pfx) and something conjures that namespace — a per-file aperture,
-- else the global witness — the ref is refused with that witness; nil = no
-- aperture story (stay silent). extract and relink build the same resolver over
-- their own ns_pfx / apertures / global_witness (all final by construction time).
--- the apertures the namespaced-name refuser reads: every rule but php's `computed-include`, which is an include-scope
--- fact (atlas, CART-1903), not a function conjured by eval — nil when none is left
function M._eval_apertures(aps)
    if not aps then return nil end
    local out
    for _, a in ipairs(aps) do if a.rule ~= 'computed-include' then out = out or {}; out[#out + 1] = a end end
    return out
end
local function aperture_refuser(ns_pfx, apertures, global_witness)
    return function (name, file)
        local pfx = name:match('^([^/#]+)[/#]')
        if not (pfx and ns_pfx[pfx]) then return nil end
        local w = apertures[file]
            and { file = file, line = apertures[file][1].line }
            or global_witness
        if not w then return nil end
        return { rule = 'aperture', witness = w.file .. ':' .. (w.line + 1) }
    end
end

-- A ref-edge adder: dedups (from,to) 'ref' edges through `refEdge` and appends
-- each new one to `edges`; a re-add accumulates the occurrence range in e.at and
-- upgrades tiers (a confirmed ref clears `inferred`; `tinf` is upgrade-only).
-- extract and relink share this over their own refEdge + edge list (data.edges,
-- which extract aliases as a local `edges`).
-- MODULE-LEVEL OWNERSHIP (v107). A call outside any function resolves fine —
-- target found, call.to set — and its edge used to be dropped because `from` was
-- nil, so top-level code contributed nothing to the call graph. Von-Neumann
-- measured 69 region nodes over 2045 source lines and 0 of its 110 call edges;
-- `createScript`, called from a top-level `return function() … end`, read as 0
-- callers AND 0 registrants. The bare-NAME path already kept its top-level
-- evidence as a registration from the module, so the WEAKER evidence survived
-- while an actual CALL was discarded.
--
-- A POST-PASS, and that is the whole point. Resolution happens in several passes,
-- each ending `if fn then addref(...)`, and patching them one by one produced an
-- INLINE-VS-PARALLEL SPLIT: the inline passes dropped what they resolved while
-- relink's single fallback kept it, so a parallel extraction grew edges (and one
-- tier flip) that the inline one lacked. The matrix `par` column caught it on 12
-- corpora. Running once over the FINISHED call records makes the rule
-- pass-independent, so both paths attribute exactly the same set: in parallel a
-- worker owns what it resolved and relink owns the rest, and addref dedupes by
-- (from,to) so a union is safe.
--- The region index, derived from the NODES rather than from extraction-time
--- bookkeeping. Both drivers have nodes, so both build the SAME index — which is
--- the point: the first version had extract read its own `regionRanges` while
--- relink rebuilt from node_index, and the two disagreed on 2 of 12 sites in
--- haskell alone (inline 10 region-owned edges, parallel 12). Identical call sets
--- and identical region sets make the rule deterministic per call, so a worker's
--- share plus relink's share is exactly the inline set.
--- Ranges are read through `atr`: a TABLE at extract, a packed NUMBER after ingest.
--- CART-2304 (b): stmt's outermost expression, if it is a CALL -> true (a definition: exactly one function argument, and
--- it is the last — a ruby block counts as the last argument), false (module code), nil (no call: the caller's own rule).
--- A FUNCTION ARGUMENT is one the extractor minted as a definition: its span is a fnDefSpans entry.
function M._call_def_shape(stmt, fnDefSpans)
    local e = stmt
    if e:type():match('statement$') and e:named_child_count() == 1 then e = e:named_child(0) end
    local args = e:field('arguments')[1]
    if not args then return nil end
    local list = {}
    for _, a in tsutil.inamed, args, -1 do if not tsutil.is_comment(a) then list[#list + 1] = a end end
    local blk = e:field('block')[1]
    if blk then list[#list + 1] = blk end
    local function minted(a)
        local sl, sc = a:start()
        local el, ec = a:end_()
        for _, d in ipairs(fnDefSpans[sl] or {}) do
            if d.start.char == sc and d['end'].line == el and d['end'].char == ec then return true end
        end
        return false
    end
    local fnat, nfn = nil, 0
    for i, a in ipairs(list) do if minted(a) then nfn = nfn + 1; fnat = i end end
    return nfn == 1 and fnat == #list
end

local function region_index(nodes)
    local byfile = {}
    for _, nd in pairs(nodes) do
        if nd.kind == 'region' and nd.stmtrun and nd.file and nd.range then
            local l = byfile[nd.file]
            if not l then l = {}; byfile[nd.file] = l end
            l[#l + 1] = nd
        end
    end
    return function (file, line)
        local best
        for _, nd in ipairs(byfile[file] or {}) do
            local sl, el = atr.sl(nd.range), atr.el(nd.range)
            if sl <= line and line <= el
                and (not best or sl >= atr.sl(best.range)) then best = nd end
        end
        return best and best.id
    end
end

--- @param count integer  how many call records there are
--- @param get fun(i:integer, field:string):any  field accessor for record `i`
--- Takes an ACCESSOR rather than a list because relink reads its calls through a
--- COLUMN VIEW while extract holds plain records. One rule, two adapters — writing
--- the rule twice is exactly what produced the split this pass exists to close.
--- the ids of the corpus's own code in `nodes` (a node with a file, not a minted `external` one — whose `file` is the
--- profile's name, `ruby-rails`), as a predicate — own_module_calls' is_code
function M._code_ids(nodes)
    local set = {}
    for _, n in ipairs(nodes or {}) do if n.file and not n.external then set[n.id] = true end end
    return function (to) return set[to] == true end
end
--- (`is_code(to)`: the target is the corpus's own code — a node with a file, not a minted library node; CART-1885)
local function own_module_calls(count, get, region_at, addref, is_code)
    local added = 0
    for i = 1, count do
        local to, fn, file = get(i, 'to'), get(i, 'fn'), get(i, 'file')
        if to and not fn and file then
            local at = get(i, 'at')
            -- at is a call record's range: an INTEGER index once the range column
            -- is folded (d057518), a table before it. atr is dual-mode — indexing
            -- .start here crashed every post-write refresh (CART-0541).
            local line = (at and atr.sl(at)) or get(i, 'line')
            -- ★ NO REGION, THE MODULE (CART-1885): a statement that is a DEFINITION by its shape (CART-2304: its only
            -- function argument is its last — `drop('label', function () … end)`) mints no region, so its call had no
            -- owner and no edge: tools/peakattr.lua's drop and tools/peak.lua's run, called only so, read dead. The call
            -- still runs at load; the file's module node is its caller, as it is a load-time registrant (addreg).
            -- Only for the corpus's OWN code: a class body's `belongs_to :x` reaches a minted library node, region-less
            -- for the same reason — 1,018 such module edges on rails, owned by the class rather than the file, and no
            -- question of deadness. Those stay as they were
            local reg = line and (region_at(file, line) or (is_code and is_code(to) and file) or nil)
            -- reg ~= to guards the degenerate self-edge (a region that IS the target)
            if reg and reg ~= to then
                addref(reg, to, at
                    or { start = { line = line, char = 0 },
                        ['end'] = { line = line, char = 0 } }, get(i, 'inferred'))
                added = added + 1
            end
        end
    end
    return added
end

M._own_module_calls = own_module_calls -- (for the spec, CART-1885)

--- ★ A FUNCTION REACHES THE CALLBACKS IT DEFINES (CART-2319). An anonymous callable (`anon`: a `#cb` argument, a
--- `#ret` closure, a ruby block) owns the calls inside it, and nothing linked its ENCLOSING function to it: js's
--- `function run(xs) { xs.forEach((x) => helper(x)) }` had an empty cone and no callees, `forEach#cb` was a root, and
--- a helper used only from a dead function got an alibi from it. Each anonymous callable now gets a `ref` FROM its
--- innermost enclosing function (parent_fn), else the statement-run REGION holding it, marked `encl` — what the
--- lexical structure says (the function creates it), not a claim that it runs. One with neither (a top-level callback
--- whose statement is a definition) keeps no caller and stays a root, as before. Both drivers run it: extract and relink.
function M._anon_edges(nodes, parent_fn, region_at, addref, refEdge)
    local n = 0
    for _, nd in pairs(nodes) do
        if nd.anon and nd.file and nd.range then
            local p = parent_fn[nd.id]
            local from = (p and p.id) or region_at(nd.file, atr.sl(nd.range))
            if from and from ~= nd.id then
                addref(from, nd.id, nd.range, false)
                local e = refEdge[from .. '\31' .. nd.id]
                if e then e.encl = true end
                n = n + 1
            end
        end
    end
    return n
end

local function ref_adder(refEdge, edges)
    return function (from, to, at, inferred, tinf)
        local k = from .. '\31' .. to
        local e = refEdge[k]
        if not e then
            e = { from = from, to = to, kind = 'ref', at = {},
                self = (from == to) or nil, inferred = inferred or nil }
            refEdge[k] = e
            edges[#edges + 1] = e
        end
        if not inferred then e.inferred = nil end
        if tinf then e.tinf = true end -- type-inferred tier (upgrade-only)
        -- (a site the edge already holds is not added twice: a pass that CONFIRMS a guess another pass linked re-adds
        -- its site to clear the flag, CART-2160 — relink's adder decides the same way)
        if at ~= nil then
            for j = #e.at, 1, -1 do
                local x = e.at[j]
                if rawequal(x, at) or (type(x) == type(at) and atr.sl(x) == atr.sl(at) and atr.sc(x) == atr.sc(at)
                    and atr.el(x) == atr.el(at) and atr.ec(x) == atr.ec(at)) then return end
            end
        end
        e.at[#e.at + 1] = at
    end
end

--- ★ OWN THESE module-level calls NOW (CART-1474): a pass that resolves a module-level call AFTER relink's ownership
--- pass — xlang.link's registry imports set `c.to` on calls with no enclosing function — left its region edge to the
--- NEXT relink, so a graph's edges depended on how many saves had happened (a freshly opened graph lacked them).
--- `calls` = the call records just resolved; their files are marked in `touched` (the O(diff) save's account).
function M.own_module_calls_of(data, calls, touched)
    if not calls or #calls == 0 then return 0 end
    local refEdge = {}
    for _, e in ipairs(data.edges) do if e.kind == 'ref' then refEdge[e.from .. '\31' .. e.to] = e end end
    local add = ref_adder(refEdge, data.edges)
    local function addref(from, to, at, inferred)
        local e = refEdge[from .. '\31' .. to]
        if e then
            for _, x in ipairs(e.at) do
                if rawequal(x, at) or (atr.sl(x) == atr.sl(at) and atr.sc(x) == atr.sc(at) and atr.el(x) == atr.el(at) and atr.ec(x) == atr.ec(at)) then return end
            end
        end
        add(from, to, at, inferred)
        if touched then touched[from:match('^(.-)::') or from] = true end
    end
    return own_module_calls(#calls, function (i, f) return calls[i][f] end, region_index(data.nodes), addref, M._code_ids(data.nodes))
end


--- INDEX-ONLY front-end ([[cartograph-thin-index]]): the thin symbol index — parse +
--- DEF nodes only (no calls, df, flow, mentions, or resolution). Reuses extract's own
--- extract_defs, so the def set is byte-faithful to a full extract's; ~10x cheaper in
--- time + memory (thinindex probe). LSP def/symbol/nav serve off this; calls/df/flow
--- defer to on-demand full extraction. Returns a schema-1 graph with nodes only.
function M.index_only(root, opts)
    local o = { defs_only = true }
    for k, v in pairs(opts or {}) do o[k] = v end
    o.defs_only = true
    local data = M.extract(root, o)
    -- HONESTY MARKER ([[cartograph-thin-index]]): this graph has NO call graph / effect
    -- PDG (calls were never built). Whole-graph verbs — untangle/reorder/references/call-
    -- hierarchy AND the call-graph SUMMARIES (census/ladder/externals/escalate) — refuse
    -- (commands.whole_graph) rather than serve a degraded/empty answer that reads as
    -- "none" (e.g. census "nodes 0", ladder "0 calls", externals "0 external"). A full
    -- :Cartograph open ingests fresh data without the marker → clears it.
    -- The FIELD is provenance and stays set for the lifetime of this graph, because the
    -- cache decides on it (warm_decision must never serve a thin cache to a full open,
    -- and a partial graph's self-type map must not overwrite a whole one). The verbs go
    -- through store.is_index_only(), which answers the narrower CAPABILITY question and
    -- goes false once on-demand materialization has covered every file — see the
    -- provenance-vs-capability note there.
    data.index_only = true
    return data
end

--- A MODULE'S OWN DECLARATION OUTRANKS A MONKEY-PATCH OF IT (CART-0616).
---
--- `store.is_index_only = function() … end` in a spec file that required `store` is
--- a monkey-patch — here, restored three lines later — and the extractor mints a def
--- node named `store.is_index_only`, keyed corpus-globally by that spelling. A
--- production caller whose receiver is a PARAMETER has no binding to resolve
--- through, falls back to the global name match, and lands in the spec file.
---
--- ⚠ THE TWO CANDIDATES SIT UNDER DIFFERENT KEYS, which is why "prefer the
--- non-foreign candidate for this key" cannot work and was my first cut: store.lua
--- declares `M.is_index_only` and the patch is `store.is_index_only`. Nothing
--- competes under either key. The question has to be asked ACROSS the import edge:
--- does the module this file bound `store` to declare `is_index_only`?
---   YES -> an OVERRIDE. It must not be a corpus-global resolution target.
---   NO  -> an EXTENSION, the member's only definition, and it must stay one.
--- That distinction is cross-file knowledge, which is why a previous mint-time
--- attempt could not express it and broke the extension test.
---
--- ★ IT KEYS ON `edge.bind`, NOT ON `spec.module_table`. The ticket proposed the
--- module-table rule; module_table is declared by ONE of fifteen specs (lua), so
--- that rule could not have moved ghost — the corpus this ticket names as its own
--- verification. Import binds exist for lua, javascript, zig, go and rust.
--- A WRITTEN-DOWN BINDING OUTRANKS A NAME MATCH (CART-0628).
---
--- `urlUtils.relativeToAbsolute(…)` in a file whose line 3 says
--- `const urlUtils = require('../../shared/url-utils')`, where url-utils.js is
--- `module.exports = urlUtils` — a PACKAGE re-export declaring no such member. The
--- honest answer is EXTERNAL; the resolver instead tail-matched
--- `relativeToAbsolute` into an unrelated service. 114 edges on ghost across 18
--- groups, every one a caller whose receiver IS bound and whose bound module lacks
--- the member.
---
--- ⚠ THE BINDING IS EVIDENCE THE CALL SITE WROTE DOWN; a tail match is a guess over
--- the whole corpus. When they disagree the guess loses, and losing means a REFUSAL
--- WITH CANDIDATES rather than silence — resolution% down, honesty up, which is the
--- trade the charter names explicitly.
---
--- `reaches` allows the three reconciliations fabcensus already allows, because this
--- is the same question asked at resolution time instead of audit time: the module
--- itself, a file it RE-EXPORTS (a barrel, up to two hops), or a file sharing its
--- import UNIT (a go package directory, where an import names a directory and one
--- representative file stands for it).
local function binding_index(edges, hier)
    local bind_of, imports_of = {}, {}
    for _, e in ipairs(edges or {}) do
        if e.kind == 'import' and e.from and e.to then
            if e.bind then
                local b = bind_of[e.from]
                if not b then b = {}; bind_of[e.from] = b end
                b[e.bind] = e.to
            end
            local im = imports_of[e.from]
            if not im then im = {}; imports_of[e.from] = im end
            im[e.to] = true
        end
    end
    M._keyed_binds(bind_of, edges) -- (CART-2163: M._bound_at with the call's crk)
    --- ⚠ `dir_unit` IS DECLARED, NOT ASSUMED. An import names a FILE in lua and
    --- javascript and a DIRECTORY in go, where `import "x/y"` names a package and
    --- resolve_import picks one representative file — so a definition in a sibling
    --- of that representative is correctly reached. Applying the directory rule
    --- everywhere admits any two files that happen to share a folder, which in a
    --- file-per-module language is most of them; a fixture in a flat tempdir caught
    --- it immediately. The caller passes its own language's answer.
    --- ⚠ AND A RE-EXPORT IS DECLARED TOO (`spec.import_reexports = false`, CART-0671): a Java import is a DEPENDENCY,
    --- never a re-export. Walking import hops there admitted whatever the bound class's file happens to import:
    --- `LegacyReaderContext::indexShard` (inherited from ReaderContext, same package, imported by nobody) became
    --- RecoveryTarget::indexShard, two imports away — 25 calls on elasticsearch server resolved elsewhere, every
    --- witness wrong. What a CLASS binding reaches is its file and its SUPERTYPES' files — `extends` and `implements`,
    --- transitively, by the project's own declarations (`hier`: data.extends / data.implements and the exact index's
    --- `Class::member` keys). Own-file-only had blocked `IndexVersion::onOrAfter`, a default method of the VersionId
    --- interface it implements. A supertype outside the tree (RuntimeException) reaches nothing: the call is refused
    local supermemo
    -- (BY FILE, NOT BY SIMPLE NAME: `Script` is also ValuesSource's nested Bytes.Script / Numeric.Script and `Index` is
    -- RecoveryState's nested Index extends Timer — a hierarchy keyed by the simple name merged them, and a call on
    -- org.elasticsearch.script.Script reached FieldMapper.java by that coincidence. A class is (file, name); its
    -- supertype clauses are the ones its own file declares for it; a supertype's simple name resolves as Java does —
    -- a class of the same file, the file's own import bind, else a class of the same package (directory). A wildcard
    -- import names no class: nothing is reached through it, the call is refused)
    local function superfiles(from, cls)
        if not supermemo then
            supermemo = { cache = {} }
            local ext, impl, exact -- (not `hier and hier()`: an `and` keeps ONE value of a call's several)
            if hier then ext, impl, exact = hier() end
            local up, defines, files_of = {}, {}, {}
            -- (a supertype's simple name: the last segment, `Listener<R>` arriving as `Listener` — java's rows are
            -- keyed by spec.super_name, which drops type arguments)
            local function simple(t) return (t or ''):match('([%w_$]+)%s*$') end
            local function place(c, f)
                if not (c and f) then return end
                local d = defines[f]; if not d then d = {}; defines[f] = d end; d[c] = true
                local fo = files_of[c]; if not fo then fo = {}; files_of[c] = fo end; fo[f] = true
            end
            local function link(f, c, p)
                if not (f and c and p) then return end
                place(c, f)
                local k = f .. '\0' .. c
                local l = up[k]; if not l then l = {}; up[k] = l end; l[#l + 1] = p
            end
            -- (a NESTED supertype keeps its dotted head, `Outer.Inner`, CART-0690: Java imports and resolves the OUTER
            -- class, so `where` names the head's files and keeps those that define the last segment)
            local function sup(w, n) return (w and w:match('^[%w_$]+%.[%w_$.]+$')) or simple(n) end
            for _, e in ipairs(ext or {}) do if not e.ext then link(e.file, e.child, sup(e.written, e.parent)) end end
            for _, e in ipairs(impl or {}) do if not e.ext then link(e.file, e.child, sup(e.written, e.iface)) end end
            for k, list in pairs(exact or {}) do
                local c = type(k) == 'string' and k:match('^([%w_$]+)::')
                if c then for _, nd in ipairs(list) do place(c, nd.file) end end
            end
            supermemo.up, supermemo.defines, supermemo.files_of = up, defines, files_of
        end
        local key = from .. '\0' .. tostring(cls)
        local hit = supermemo.cache[key]
        if hit then return hit end
        hit = {}
        local up, defines, files_of = supermemo.up, supermemo.defines, supermemo.files_of
        local function where(f, p) -- the files the simple name p names, seen from file f
            local head, last = p:match('^([%w_$]+)%..-([%w_$]+)$')
            if head then
                local out = {}
                for _, g in ipairs(where(f, head)) do if defines[g] and defines[g][last] then out[#out + 1] = g end end
                return out
            end
            if defines[f] and defines[f][p] then return { f } end
            local b = bind_of[f] and bind_of[f][p]
            if b then return { b } end
            local dir, out = f:match('^(.*)/[^/]*$') or '', {}
            for g in pairs(files_of[p] or {}) do if (g:match('^(.*)/[^/]*$') or '') == dir then out[#out + 1] = g end end
            return out
        end
        local seen, q = { [key] = true }, { { from, cls } }
        local i = 1
        while i <= #q do
            local f, c = q[i][1], q[i][2]; i = i + 1
            for _, p in ipairs(up[f .. '\0' .. c] or {}) do
                -- (the supertype's OWN clauses are keyed by its simple name: `Outer.I` continues as I in Outer's file)
                local pc = p:match('([%w_$]+)$') or p
                for _, g in ipairs(where(f, p)) do
                    local k2 = g .. '\0' .. pc
                    if not seen[k2] then seen[k2] = true; hit[g] = true; q[#q + 1] = { g, pc } end
                end
            end
        end
        supermemo.cache[key] = hit
        return hit
    end
    local function reaches(from, to, dir_unit, noreexp, cls)
        if noreexp then return cls ~= nil and superfiles(from, cls)[to] == true end
        if from == to then return true end
        if dir_unit
            and (from:match('^(.*)/[^/]*$') or '') == (to:match('^(.*)/[^/]*$') or '') then
            return true
        end
        local one = imports_of[from]
        if not one then return false end
        if one[to] then return true end
        for mid in pairs(one) do
            local two = imports_of[mid]
            if two and two[to] then return true end
        end
        return false
    end
    return bind_of, reaches
end
M._binding_index = binding_index -- (M.lookups / the id pass read it: a qualified member's import binding, CART-1580)

--- file -> { binds = alias -> { imported file, … }, imports = { imported file = true } }: EVERY import a qualifier can name.
--- binding_index keeps one file per alias (the last), and haskell lets several imports share one (CART-2268)
function M._qual_index(edges)
    local out = {}
    for _, e in ipairs(edges or {}) do
        if e.kind == 'import' and e.from and e.to then
            local q = out[e.from]
            if not q then q = { binds = {}, imports = {} }; out[e.from] = q end
            q.imports[e.to] = true
            if e.bind then
                local l = q.binds[e.bind]
                if not l then l = {}; q.binds[e.bind] = l end
                local seen = false
                for _, t in ipairs(l) do if t == e.to then seen = true end end
                if not seen then l[#l + 1] = e.to end
            end
        end
    end
    return out
end

local function drop_overrides(nodes, edges, exact, tail)
    local bound = {}                    -- file -> local name -> imported file
    for _, e in ipairs(edges or {}) do
        if e.kind == 'import' and e.bind and e.from and e.to then
            local b = bound[e.from]
            if not b then b = {}; bound[e.from] = b end
            b[e.bind] = e.to
        end
    end
    M._keyed_binds(bound, edges) -- (a def `alias.m` through ANOTHER binder of the name is no override, CART-2163)
    local declares = {}                 -- file -> member name -> true
    -- (a module table's members of ANY value — `M.load = memo { … }` — are declared too: a patch replacing one is an
    -- override, CART-1888)
    for _, nd in ipairs(nodes or {}) do
        if nd.kind == 'module' and nd.mfld and nd.file then
            local d = declares[nd.file]
            if not d then d = {}; declares[nd.file] = d end
            for _, m in ipairs(nd.mfld) do d[m] = true end
        end
    end
    for _, nd in ipairs(nodes or {}) do
        if nd.file and nd.name and (nd.kind == 'function' or nd.kind == 'method') then
            local mem = nd.name:match('([%w_]+)$')
            if mem then
                local d = declares[nd.file]
                if not d then d = {}; declares[nd.file] = d end
                d[mem] = true
            end
        end
    end
    local drop, n = {}, 0
    for _, nd in ipairs(nodes or {}) do
        if nd.file and nd.name and (nd.kind == 'function' or nd.kind == 'method') then
            local recv, mem = nd.name:match('^([%w_]+)[%.:]([%w_]+)$')
            local target = recv and M._bound_at(bound, nd.file, recv, nd.drk)
            if target and target ~= nd.file and declares[target]
                and declares[target][mem] then
                nd.override = true      -- kept on the node: a finding, not a secret
                drop[nd.id] = true
                n = n + 1
            end
        end
    end
    if n == 0 then return 0 end
    -- remove them from the NAME INDEXES only. The node itself survives — it is a
    -- real definition and the monkey-patch census (CART-0618) reads it — it simply
    -- stops being something a foreign call can land on.
    for _, idx in ipairs({ exact, tail }) do
        for k, list in pairs(idx) do
            local keep, cut = {}, false
            for _, nd in ipairs(list) do
                if drop[nd.id] then cut = true else keep[#keep + 1] = nd end
            end
            if cut then idx[k] = keep end
        end
    end
    return n
end
-- ★ AN `extern` DECLARATION IS THE DEFINITION'S OWN NAME, NOT A SECOND VARIABLE (CART-2224). C / C++ mint
-- `extern UnitArray unit_array;` in a header as a var (CART-0537: a declaration with no initializer is still the place
-- writes are charged to), so a global has TWO var nodes, the header's declaration and the source's definition, and
-- the cross-file fallback, which takes a name only when ONE var of it exists, dropped every use in every other file:
-- 646 use edges on 7kaa (479 to unit_array) from e9c84ec3 on. The extern declarations step aside when exactly one
-- definition remains. -> the list without them | the list as given
function M._var_defs(list)
    if not list or #list < 2 then return list end
    local defs = {}
    for _, v in ipairs(list) do if not v.vext then defs[#defs + 1] = v end end
    if #defs == 1 then return defs end
    return list
end
M._drop_overrides = drop_overrides -- (relink applies it to the merged graph: via M, the function is at the upvalue limit)
-- ★ A RUNTIME PATCH IS A WITNESS, NOT A TARGET (CART-1888). `local idx = getmetatable(node).__index; idx.id = function`
-- replaces a member of a FOREIGN type (a tree-sitter node), so the name names that type's member, and the original has
-- no node in the graph. Dropped from the name indexes, the patch stopped witnessing anything: `it.id(k)` (an
-- interner) fell to the one `id` left, approvals.lua's M.id, 12 wrong joins on our own tree. Kept, it keeps a name
-- ambiguous; and a call it would be picked for alone is refused `ambiguous` with it (the patch + the unseen original)
-- — unless the call is in the patch's own file, where the patch has run. -> resolve's results, gated
function M._patch_gate(file, t, inferred, refused, ext)
    if t and t.rtpatch and t.file ~= file then return nil, nil, refusal('ambiguous', { t }) end
    return t, inferred, refused, ext
end

--- ONE REGISTRATION, ONE RECORD (CART-0627, and it is what made CART-0623's
--- `par` column red on six corpora).
---
--- Two independent passes mint `reg` edges and NEITHER CAN SEE THE OTHER: the
--- id-pass runs while `edges` still holds ZERO reg records (measured: 0 of 74 on
--- grocy), and the per-file DATA-MENTION scan adds its own afterwards. So a pair
--- both passes saw ended up with two records, and the graph reported roughly twice
--- the registrations it had. It survived because every consumer asks
--- `n_registrants > 0` — a zero-test a doubled count does not cross.
---
--- ⚠ THEY ANCHOR DIFFERENTLY, so this MERGES BY CHOOSING, never by unioning. The
--- mention scan records the ARGUMENT's position, the id-pass synthesises the
--- CALL's:
---     mention  1259  `upload_to=get_image_upload_path,`
---     id-pass  1258  `value_file = models.FileField(`
--- the same registration seen twice, one line apart. A union would have turned one
--- registration into two occurrences under a new name — which is the same defect
--- wearing different clothes, and it is why "dedupe by (from,to)" was not enough of
--- a specification to write from.
---
--- THE RULE: keep the record with the MOST occurrences, ties broken by the earliest
--- first LINE, then by the LATER first column (CART-2147: on one line the argument lies inside its call). The mention scan wins on membership wherever they differ — it
--- also sees the IMPORT site, which the id-pass cannot — so "most" selects it
--- without this code needing to know which pass produced what. Deterministic, and
--- it does not care which pass ran first, which is exactly the property the
--- parallel path needs: workers run skip_idpass, so their mixture differs.
local function first_at(e)
    local a = e.at and e.at[1]
    return (a and a.start and a.start.line) or math.huge
end

--- Exported because the PARALLEL parent mints its last reg edges in `phase2()`,
--- which runs AFTER ts.relink (parallel.lua) — so neither of this module's own
--- call sites is the last word there, and the finalizer has to ask for it.
--- `touched` (optional): every file a dropped copy came from is marked — a collapse changes that file's shard, and
--- the O(diff) cache save trusts the account (refresh-parity on django-oscar: a reg edge in abstract_models.py
--- vanished on a save of admin.py, its file never reported)
function M.dedupe_reg(edges, touched)
    -- (the first site's COLUMN, for a tie on its line: CART-2147 — a local here, the main chunk is at its 200-local limit)
    local function first_col(e)
        local a = e.at and e.at[1]
        return (a and a.start and a.start.char) or -1
    end
    local best, drop, dropped = {}, {}, 0
    for i, e in ipairs(edges) do
        if e.kind == 'reg' then
            local k = e.from .. '\31' .. e.to
            local cur = best[k]
            if not cur then
                best[k] = i
            else
                local a, b = edges[cur], e
                local na, nb = #(a.at or {}), #(b.at or {})
                -- ★ A TIE ON ONE LINE IS DECIDED BY THE COLUMN, LATER WINS (CART-2147). `first_at` compares lines, so two
                -- copies whose first sites share a line fell to LIST ORDER — the order the passes ran in, which the
                -- parallel path does not share. On one line the argument lies INSIDE its call, so the later column is
                -- the mention scan's argument (`Event.addListener(defines.events.X, X)`: 1400:52, not the call's 1400:0).
                local la, lb = first_at(a), first_at(b)
                local newer = nb > na or (nb == na and (lb < la or (lb == la and first_col(b) > first_col(a))))
                if newer then drop[cur] = true; best[k] = i else drop[i] = true end
                dropped = dropped + 1
                if touched then touched[e.from:match('^(.-)::') or e.from] = true end
            end
        end
    end
    if dropped == 0 then return 0 end
    local keep = {}
    for i, e in ipairs(edges) do
        if not drop[i] then keep[#keep + 1] = e end
    end
    for i = #edges, 1, -1 do edges[i] = nil end
    for i = 1, #keep do edges[i] = keep[i] end
    return dropped
end

--- Extract a neutral-schema graph from a directory tree. Any file whose
--- extension has a spec (and an available parser) participates.
---@param root string
---@return table data  the schema-1 graph (ready for store.ingest)
function M.extract(root, opts)
    if M.PROFILE then prof = { files = {} }; prof._t0 = vim.uv.hrtime() end
    -- turn over per-EXTRACTION derived state ([[cartograph-validity]]): the spec
    -- layer's per-root memos (package identity, addon/plugin layout) derive from a
    -- TREE, so a cheap validity key does not exist for them — they key on this
    -- epoch instead. Bumping here is what makes a second extraction see a tree that
    -- changed since the first, which it previously could not.
    require('cartograph.validity').bump('extract')
    -- a URI root (self://loaded — the running instance's multi-root corpus)
    -- keeps off the filesystem's path rules: its files are plugin-labelled
    -- keys (telescope.nvim/lua/…) that resolve to real directories through
    -- opts.abs. A plain directory root joins as before.
    if not root:match('^%w+://') then
        root = vim.fn.fnamemodify(vim.fn.expand(root), ':p'):gsub('/+$', '')
    end
    -- a ROSTER corpus (CART-2293): `opts.roots` maps each label to its base (a directory, or {container, prefix}
    -- inside an archive) — the serialisable form of opts.abs, so a warm refresh can rebuild it from the graph
    local roots = opts and type(opts.roots) == 'table' and opts.roots or nil
    local abs = (opts and opts.abs) or (roots and function (f)
        local label, rest = f:match('^([^/]+)/(.*)$')
        local base = label and roots[label]
        if base == nil then return '/' .. (rest or f) end
        return transport.join(base, rest)
    end) or function (f) return root .. '/' .. f end
    -- WHERE BYTES COME FROM, threaded exactly like opts.abs above (which says
    -- how to LOCATE a file; this says how to READ one). A declarative spec
    -- rebuilds into a live stack — opts.transport may be either, since a stack
    -- answers the same op set as the module's disk-only default. Threaded rather
    -- than global because extraction also runs in spawned worker processes
    -- (parallel.lua), which a module-level registry could never reach.
    -- accepts EITHER a live stack (it has the ops) or a declarative spec (it does
    -- not, so build it): a worker receives the spec, an in-process caller may
    -- pass either. Nothing threaded = the module's disk-only stack.
    local tp = opts and opts.transport
    if tp and not tp.read then tp = transport.build(tp) end
    tp = tp or transport
    -- INDEX-ONLY front-end ([[cartograph-thin-index]] M.index_only): parse + DEF nodes
    -- only — no per-def flow/df, no calls, no mentions/refs, no resolution. Yields the
    -- thin symbol index (id/name/kind/file/range/exported/torn/decl/ret) the LSP/nav
    -- def-and-symbol path needs; calls/df/flow defer to on-demand full extraction.
    local defs_only = opts and opts.defs_only or nil
    -- DATAFLOW-ONLY ([[cartograph-thin-index]] on-demand materialization): defs + per-def
    -- df/flow, but NO calls, mentions, or resolution. df/flow are LOCAL (per-function), so a
    -- file's df/flow extracted alone is byte-faithful to a full extract's — used to fill a
    -- file's dataflow on demand (analysis/refactoring verbs) over the resident def index,
    -- without the whole-graph relink calls would need. (defs_only skips df/flow; this keeps it.)
    local dataflow_only = opts and opts.dataflow_only or nil
    local files, minified
    if opts and opts.files then
        -- explicit work list (parallel batches, demand extraction):
        -- no tree walk, no bundle synthesis — the caller owns both
        files, minified = opts.files, {}
    else
        local _plf = pstart()
        files, minified = list_files(root, opts and opts.subdirs, tp)
        padd('list_files', _plf)
    end
    -- ★ WHAT `.h` MEANS, DECIDED ONCE, FROM THE WHOLE TREE (CART-0410). The rule needs
    -- the FULL file list, and a worker never has one — `opts.files` is a BATCH, and a
    -- batch of `include/*.h` contains no C++ source and would answer C for a C++ repo.
    -- So the parent decides and threads `opts.h_lang` down, exactly as it threads
    -- transport and packs, and for the same reason the comment above gives: a
    -- module-level registry cannot reach a spawned process.
    -- opts.fileset is the parent's full list when one was passed (demand extraction).
    M.set_h_lang(opts and opts.h_lang
        or M.h_lang_for(opts and opts.fileset or files))

    local fileset = {}
    for _, f in ipairs(opts and opts.fileset or files) do fileset[f] = true end
    for _, f in ipairs(files) do fileset[f] = true end
    -- IMPORTABLE is fileset plus the OPAQUE FRONTIERS (bundles): a `*.min.js` is a
    -- real file that a real import targets, and leaving it unresolvable meant the
    -- import edge vanished AND every call through the imported name was disposed
    -- `external` — a project-boundary claim about a file we simply never parsed.
    -- Kept SEPARATE from fileset because fileset also drives the SCOPE map (rust
    -- crates, addon/package boundaries), and a bundle has no business acquiring a
    -- scope; only import resolution should see it.
    local importable = {}
    for f in pairs(fileset) do importable[f] = true end
    for _, f in ipairs(minified or {}) do importable[f] = true end

    -- stamps: what each parsed file's truth is keyed to (mtime+size — a
    -- display-honesty gate for edits that arrive OUTSIDE nvim, not an
    -- eviction key, so no content hash needed). store.stale() compares.
    local data = { schema = 1, root = root, provider = 'treesitter', pos_base = require('cartograph.at').BASE,
        -- the stack this extraction READ THROUGH, declaratively, so every later reader of the graph reads the same
        -- world (CART-2282: an overlay's defs were extracted and every reader after the extract read the disk)
        transport = require('cartograph.source').recordable(opts and opts.transport),
        -- (a roster corpus: its label -> base map and the recipe that re-derives it, for the cache's warm diff, CART-2293)
        roots = roots, roster = opts and opts.roster,
        capabilities = { calls = true, litdata = true, df = 'lite' },
        -- CARRIED ON THE GRAPH so a later re-parse agrees with the build (CART-0410).
        -- Analysis re-parses (expr, lens, optimize) run long after extraction and often
        -- in another process off a CACHE LOAD, with only a repo-relative path in hand —
        -- they cannot re-derive this, and deriving it from a loaded SHARD would be
        -- wrong anyway (a shard can be all headers). store.ingest re-adopts it.
        h_lang = M.h_lang(),
        -- the Lua dialect this graph was parsed under (see M.lua_dialect_for), with where it came from
        lua_dialect = M.lua_dialect_for(root, opts),
        nodes = {}, edges = {}, calls = {}, stamps = {} }
    local nodes, edges, calls = data.nodes, data.edges, data.calls
    local no_parser = {}

    -- overlay packs (rails): compose the pack's vocab + def-emitters onto the
    -- base spec per language. Stored on data.packs so relink/refresh re-apply
    -- the same. `eff_spec` wraps a base spec with the composition (memoized).
    -- S2 ([[cartograph-repo-shapes]]): with NO explicit packs, DEFAULT from the
    -- project shape (packs_for's UP-walk) — opening a Rails app (or a sub-dir)
    -- auto-activates the pack. Explicit opts.packs DISPOSES, incl. an explicit
    -- `{}` (packless) — so nil (absent) triggers detection, {} does not.
    local packnames = opts and opts.packs
    if packnames == nil then
        _shapes_mod = _shapes_mod or require 'cartograph.shapes'
        packnames = _shapes_mod.packs_for(root, tp) -- (through the extraction's transport: CART-2284)
    end
    local active_packs = {}
    for _, pn in ipairs(packnames) do
        if M.packs[pn] then active_packs[#active_packs + 1] = M.packs[pn] end
    end
    if #packnames > 0 then data.packs = packnames end
    -- L2 env profile the repo shape implies (factorio-mod → lua-factorio); nil
    -- for an unshaped root. Composed AFTER packs (base ⊕ L2 ⊕ L3), memoized/lang.
    -- opts.profile DISPOSES of the shape's choice (CART-0217): a name activates that
    -- profile, `false` activates none. Recorded on data.profile like the detected
    -- case, so relink/refresh and the cache identity see what was actually used.
    local active_profile = active_profile_for(root, opts and opts.profile, tp)
    -- ★ BOUNDARIES (CART-2108): with no override, a POLYGLOT root (a build marker below adds a language's profile the
    -- upward probe lacks) resolves its profile per file — boundary, then language. data.profiles carries the structure
    -- (relink, workers, the cache); data.profile becomes the display summary. A TRIVIAL root takes the path above,
    -- unchanged: same profile, same data.profile, same cache key. opts.profiles = the structure a parent decided
    local bounds
    if opts and opts.profiles then
        bounds = require('cartograph.boundary').from_data(opts.profiles)
    elseif not (opts and opts.profile ~= nil) and type(root) == 'string' then
        -- (a declared ROSTER's packages are its boundaries, CART-2295)
        local Bd = require('cartograph.boundary').detect(root, { transport = tp, roster = opts and opts.roster,
            roots = roots })
        if not Bd.trivial then bounds = Bd end
    end
    if bounds then
        local Bm = require 'cartograph.boundary'
        data.profiles = Bm.to_data(bounds)
        data.profile = Bm.summary(bounds)
        active_profile = nil
    end
    if active_profile then data.profile = active_profile.runtime end
    -- a FEDERATED extraction keeps the profile's disposed calls as PORTS (no mint): recorded on the graph so relink
    -- keeps honouring it (CART-1160 step 9)
    if opts and opts.profile_mint == false then data.profile_mint = false end
    local eff_spec = spec_overlay(active_packs, active_profile, bounds)

    -- per-name def indexes for the resolution pass
    local exact, tail = {}, {} -- name -> {fn node,...}; last segment -> {...}
    local varsByName = {}      -- name -> {var node,...}
    local constDefs = {}       -- file -> name -> string|false (const-fold index,
                               -- set-once scalar-string bindings; false=poisoned)
    local lastFn = {}          -- file -> last emitted fn node (equation merging)
    -- file -> { local binding -> npm/package name }, from BARE import specifiers.
    -- FILE-KEYED because the import scan and the call scan are different closures;
    -- a plain local declared beside the imports is not in scope at the call site
    -- (it was, briefly, and every extract raised "bad argument #1 to 'next'").
    local pkgbinds = {}
    -- ★ THE DESTRUCTURED HALF of the package bind (CART-0804), file-keyed for the
    -- same reason pkgbinds is: the map is built in the IMPORT loop and read in the
    -- CALL loop, two separate passes over the file.
    local membinds = {}
    -- and its merge DISCRIMINATOR, kept BESIDE the node rather than on it: a node
    -- carries only registered schema fields, and this is extraction bookkeeping
    local lastKey = {}         -- file -> spec.merge_key of the last emitted fn
    local fnRanges = {}        -- file -> { {s=line, e=line, id=id}, ... }
    local varFiles = {}       -- file -> true if it DEFINES a var (a mention target)
    local mentions = {}        -- file -> packed mention buffer (Stage B)
    local pending = {}         -- unresolved references, matched after all files
    local funrefs = {}         -- `fun f/N` values (spec.fun_refs, CART-1132), minted after resolution
    local cbrefs = {}          -- callback symbols (spec.callback_refs, CART-2383), minted after resolution

    -- ids are file::name@line — two same-name defs on ONE line (minified
    -- bundles, same-line C++ prototypes) must not silently ALIAS in every
    -- by-id index; a collision appends ~2, ~3… (validator: node-dup-id)
    local idseen = {}
    local function uid(id)
        if not idseen[id] then idseen[id] = true; return id end
        local k = 2
        while idseen[id .. '~' .. k] do k = k + 1 end
        id = id .. '~' .. k
        idseen[id] = true
        return id
    end

    --- the innermost function containing (line, col). `col` is optional and the
    --- test degrades to the old line-only rule without it — only the CALL-OWNER
    --- path has a column to give, and that is the path where a callback opening on
    --- its caller's line produced a self-loop (CART-0813).
    --- ⚠ THE START SIDE ONLY. A function ENDING on a later call's line is the
    --- opposite error and needs the end column to fix; it has never been observed,
    --- so it is left alone rather than changed without a witness.
    local fn_index = {} -- file -> { n = #ranges when built, at = innermost_index(...) }
    local function fn_at(file, line, col)
        local rs = fnRanges[file]
        if not rs then return nil end
        local ix = fn_index[file]
        -- rebuilt if the file's ranges changed since (every caller today runs after extraction)
        if not ix or ix.n ~= #rs then ix = { n = #rs, at = innermost_index(rs, true) }; fn_index[file] = ix end
        local best = ix.at(line, col)
        return best and best.id
    end


    local function stamp(file)
        local s = tp.stamp(abs(file))
        if s then data.stamps[file] = s end
    end

    -- defs: functions, top-level vars, blocks, imports — one TREE at
    -- a time, so container files (vue/svelte SFCs) can run it once per
    -- script region while plain files run it on their single root
    -- escpend (CART-0236): a table = the mention walk will answer the confinement
    -- question for this file, so collect the fn nodes that WANT the answer and let
    -- the caller stamp them once the set exists (a post-pass per file, still well
    -- before resolution, which runs after the whole file loop). nil = no mention
    -- walk is coming (index-only front-ends): fall back to the spec's own walk,
    -- which is then the file's ONLY walk.
-- ── CART-0734: THE QUERY SILENTLY DROPPED MATCHES ───────────────────────────
-- nvim's Query:iter_matches caps IN-PROGRESS matches (default 256) and, past the
-- cap, DISCARDS them without erroring. On a file whose statements are long fluent
-- chains — Symfony's TreeBuilder DSL is the worst case, hundreds of nested
-- member_call_expression in one statement — the cap is reached and calls simply
-- never appear. Not refused, not dynamic: ABSENT, which is the one disposition
-- nothing can hedge.
-- MEASURED on sylius at the SHIPPED build, before any php change: 112015 calls at
-- the default cap vs 112188 with it raised. 173 calls the graph never saw, in the
-- files that chain the most, and no counter moved. Raising it is a correction,
-- not a tuning knob — the cap exists to bound pathological queries, and ours are
-- authored, fixed and few.
local MATCH_OPTS = { match_limit = 65536 }

    local function extract_defs(file, lang, spec, src, tsroot, dfreg, escpend)
        -- (one enclosing-function memo per tree, as extract_calls keeps: each def asked in_function up to five times,
        -- each a climb of node:parent() steps that re-descend from the root)
        local difmemo = {}
        -- df-strangler step 6: production DERIVES df from flow.coarse (no
        -- second AST walk). The legacy dfreg df-build survives ONLY as the
        -- parity ORACLE, gated on opts.legacy_df (bench.extract) so dfparity
        -- compares flow.coarse against an INDEPENDENT df, not a circular echo.
        local legacy_df = opts and opts.legacy_df or false
        tree_model(tsroot, src, spec) -- df binder tags read the shared model
        -- a def extracted from BEYOND a parse error has escaped its
        -- context (magento's php5 `$s{0}` truncates the class; the
        -- methods after it float unqualified and absorb tails). Torn
        -- defs stay visible — jumpable nodes — but are never indexed
        -- for name matching: refuse, don't absorb
        local errow
        if tsroot:has_error() then
            local function rec(n)
                if n:type() == 'ERROR' then return (n:range()) end
                if not n:has_error() then return nil end
                local best
                for _, c in inext, n, -1 do
                    local r = rec(c)
                    if r and (not best or r < best) then best = r end
                end
                return best
            end
            errow = rec(tsroot)
        end
        -- torn policy. Default: everything beyond the FIRST error row —
        -- calibrated on truncated class contexts (magento php5), where a
        -- def after the error has lost its enclosing qualifier. Languages
        -- whose defs carry no enclosing context opt into NODE-LOCAL
        -- tearing (spec.torn_by_node): torn only when the error sits
        -- inside the def's own subtree. bash needs this — one exotic
        -- parameter expansion at line 580 must not tear the remaining 98%
        -- of a 26k-line script (testssl.sh, ble.sh contribs measured).
        local function torn_of(dn, sp, dname)
            if spec.torn_by_node then
                return errow ~= nil and dn:has_error() or nil
            end
            -- C/C++ (CART-1084): torn when the def's own CONTEXT is damaged, wherever the file's first error is
            if spec.torn_context then
                return errow ~= nil and spec.torn_context(dn, dname) or nil
            end
            return errow and sp.start.line >= errow or nil
        end
        -- functions / vars / interface / super: ONE cursor (fusion
        -- Stage A). Every query cursor walks the WHOLE tree in C, and
        -- this ran four of them per file; the sections' captures are
        -- disjoint (@name = function, @vname = var, @child/@parent =
        -- super, a category capture = interface), so each match of the
        -- CONCATENATED query self-identifies and dispatches inline.
        -- Section-relative match order is a subsequence of tree order —
        -- all the order the sections ever relied on (merge_equations,
        -- seen_var). Underscore captures (@_kw) are predicate helpers
        -- and never dispatch.
        -- start line of every fn/method def, for block flushing. Keyed by
        -- LINE, not node: TSNode identity does not survive across
        -- traversals (== is a metamethod, table keys are raw).
        local fnDefLines = {}
        -- (start line -> the spans of the defs starting there: the region pass asks whether a top-level STATEMENT is a def,
        -- which a line cannot say when several things share it, CART-2303)
        local fnDefSpans = {}
        -- `defn`: the def's tree node. A def NESTED in another function's body (by the spec's own fn_types — the "which
        -- function encloses this node" set) is no top-level statement's def: a one-line IIFE's inner functions start on its
        -- line but the statement is the IIFE's call. Decided from the tree, never from the text around it
        local fnt_here = M.fn_types(lang)
        local function def_span(sp, defn)
            local l = fnDefSpans[sp.start.line]
            if not l then l = {}; fnDefSpans[sp.start.line] = l end
            local nested = false
            local a = defn and defn:parent()
            while a do
                if fnt_here[a:type()] then nested = true; break end
                a = a:parent()
            end
            -- (a SNAPSHOT: a merged equation's later clauses extend the node's range in place, and the first clause's
            -- span is that very table — by region time it would read as the whole function, CART-2303)
            l[#l + 1] = { start = sp.start, ['end'] = sp['end'], nested = nested }
        end
        -- a MERGED EQUATION's clauses (CART-0957), per node: the first clause's tree node and the FULL flow
        -- record the later clauses are stitched into as arms (flow.append_clause), so node.flow/df cover
        -- every clause rather than the first one alone.
        local mergeFirst, mergeFlow = {}, {}
        -- a multi-assignment (`a, b = 1, 2`) cross-products name×value in
        -- the query, so dedup by the (name,line) id it produces
        local seen_var = {}
        -- CONFINEMENT (CART-0230). For a def the spec calls file-local, does its name
        -- ever appear in this file in a VALUE position? One walk per file, lazily, and
        -- only for languages that answer the question at all. Tri-state like
        -- `exported`: nil = never asked, and every consumer must test `== false`.
        -- (Per REGION, not per file, for container files — a name defined in one
        -- script region and passed as a value in another would read as confined. Only
        -- lua defines the hook and lua files are single-region, but a spec adding it
        -- for an SFC language needs to widen this first.)
        local escset
        local function escapes_file(nm)
            if not spec.escape_names then return nil end
            escset = escset or spec.escape_names(tsroot, src)
            return escset[nm] == true
        end
        -- `aname` (optional): an ANONYMOUS fn (a callback arrow/function passed
        -- as a call argument, no binding name) — extracted as its own fn node so
        -- its body has a home (its own df/flow, its inner calls attribute to IT
        -- via fn_at). Given a synthetic display name; NOT added to the name
        -- resolution index (exact/tail) — it is never a call target by name.
        -- `spec.skip_def`: a per-def veto, for a captured def that must not become a
        -- NAME in the graph. The other gates are per-language blankets (toplevel_only /
        -- toplevel_parent); this one asks about THIS def, because a query can match a
        -- shape whose soundness depends on something no query can test — js
        -- `X.y = function(){}` is a definition when X is a module namespace and junk
        -- when X is a function-local object (MEASURED: a local `opt.complete = …` in
        -- jquery answered every bare `complete()` callback call in the corpus).
        --- `noflow` (CART-0008): mint the node and its range, NOT a flow / df record or a dfreg body — an anonymous
        --- callable the language's flow walk does not STOP at (a ruby block) already has its rows in the enclosing
        --- record; building them again here would put every row in two records
        local function handle_fn(defn, namen, aname, noflow)
            if defn and (namen or aname)
                and not (not aname and spec.toplevel_only
                    and in_function(defn, spec, difmemo))
                and not (not aname and spec.skip_def
                    and spec.skip_def(defn, namen, src))
                and not (not aname and spec.toplevel_parent and defn:parent()
                    and defn:parent():type() ~= spec.toplevel_parent) then
                local name = aname
                if not name then
                    -- a spec may say the capture landed on the WRONG node (cpp: a
                    -- constrained ctor's member-init, CART-1090) and hand back the real one
                    if spec.name_node then namen = spec.name_node(defn) or namen end
                    name = name_text(namen, src)
                    -- (the CALL side's rule, applied to the def: `M0['assert'] = function` defines `M0.assert`, so a
                    -- call spelled either way meets it — CART-0470)
                    if spec.bracket_literal_member and spec.dynamic_callee_types and spec.dynamic_callee_types[namen:type()] then
                        name = M._bracket_member(namen, src) or name
                    end
                    if spec.qualify then name = spec.qualify(name, defn, src) end
                end
                local sp = pos_of(defn)
                local method = not aname and spec.is_method(name, defn)
                local id = uid(('%s::%s@%d'):format(file, name, sp.start.line))
                local params, ptypes = fn_params(defn, spec, src, method and lang == 'lua')
                -- tri-state visibility: true/false = the provider's
                -- verdict (lint trusts it over kind heuristics);
                -- nil = this language has no visibility concept
                local exp
                if spec.exported_def then
                    exp = spec.exported_def(defn, src) == true
                end
                -- (a language with no visibility model still knows a FUNCTION-LOCAL binding when the syntax proves one,
                -- CART-2311. It is NOT `exported = false`: that carries lua's rules — CART-2129's "another file reaches an
                -- escaped local only through its escape", which in JS would refuse jquery's AMD `nodeName(…)`, the module
                -- parameter bound to exactly that escaped value. The mention walk decides it below: `fnlocal` only where
                -- the value never escapes)
                local nloc = exp == nil and not aname and spec.local_def and spec.local_def(defn) or nil
                -- and if it IS file-local: did the value ever leave? Asked only where
                -- the answer can change a resolution (exp == false), so no file pays
                -- the walk for a language or a def the guard cannot use.
                local wantesc = (exp == false or nloc) and not aname
                local esc
                if wantesc and not escpend and not nloc then esc = escapes_file(name) end
                -- (`field_fn_cbarg`: the node types whose function VALUE is a registry entry — lua's table `field`, js's
                -- `pair` and object-literal method, CART-1592 —, asked of the definition's container)
                local ffc, dpar = spec.field_fn_cbarg, defn:parent()
                local isfield = aname and true or (ffc and dpar and ffc[dpar:type()] == true)
                if spec.cbarg_within and not isfield then
                    local a = defn:parent()
                    while a do
                        if spec.cbarg_within[a:type()] then isfield = true break end
                        a = a:parent()
                    end
                end
                -- ── CART-0703: TWO FACTS, ONE FLAG, NOW SPLIT ──────────────
                -- `cbarg` answers "is this definition REFERENCED AS DATA?" — a
                -- callback argument, a table-field def, a def inside a
                -- dispatch-table literal. That is a RESOLUTION fact: a bare
                -- same-file name may not mean a call to something the file
                -- passes around as a value, so such a candidate does not take
                -- same-file priority (:7075, :7909).
                --
                -- `spec.cbarg_def` answers a DIFFERENT question — "does a
                -- framework INVOKE this member?" (a java annotation, a python
                -- decorator). That is a LIVENESS fact and it is NOT evidence
                -- either way about a name contest: a @Bean called by an
                -- unqualified name in its own file is, if anything, MORE likely
                -- to be the one meant.
                --
                -- ★ THE PRECEDENT IS cache.lua's v103, which did this once
                -- already for a third producer: the id pass used to set cbarg
                -- when a module-level mention put a fn in a dispatch table, and
                -- v103 removed it because "being a NODE field it was
                -- indistinguishable from the two classes that legitimately feed
                -- that gate (a table-field def; a callback argument)". Those
                -- two are exactly what `cbarg` keeps below. The annotation
                -- marker is the same mistake through a different producer.
                --
                -- MEASURED COST OF THE CONFLATION, both directions: adding
                -- cbarg lost 6 resolved edges and gained 1 on a Spring monorepo
                -- (CART-0701's @Bean-calls-@Bean idiom); removing it moved
                -- elasticsearch/server 91467 -> 91323 resolved. Neither is a
                -- decision the flag was introduced to make.
                local isreg, annos = false, nil
                if spec.cbarg_def then
                    -- SECOND RETURN (CART-0722): the registration-CANDIDATE
                    -- marks on this def — annotation names the spec's supplied
                    -- list does not recognise. They are carried, not decided:
                    -- the reader that would speak for them lives in another
                    -- file, so the verdict is joined at store.ingest once the
                    -- whole corpus is in hand. Specs that do not answer return
                    -- nil and nothing is minted.
                    local r, a = spec.cbarg_def(defn, src)
                    isreg = r or false
                    annos = a
                end
                -- multi-equation definitions (haskell) are ONE function:
                -- fold this equation into the previous node.
                -- ★ UNLESS THE SPEC SUPPLIES A DISCRIMINATOR. Name alone is right
                -- for haskell (`step 0 = ...; step x = ...` is one function) and
                -- wrong for erlang, where arity is identity: `store_room/4` and
                -- `store_room/5` are two functions a name-only merge folds into
                -- one. Measured on ejabberd: 802 of 9650 (8.3%) lost that way.
                local prev = not aname and spec.merge_equations and lastFn[file]
                local mkey = spec.merge_key and spec.merge_key(defn, src) or nil
                if prev and spec.merge_key and lastKey[file] ~= mkey then prev = nil end
                local function fl_cfg()
                    return {
                    pfield = spec.params_field, df_ids = spec.df_ids,
                    mods = spec.binding_modifiers, -- CART-0234
                    body_of = spec.body_of, params_of = spec.params_of, -- CART-0305
                    fn_types = M.flow_stop(lang), -- the nested-fn STOP, not the
                    -- enclosure set: only where a node is minted to hold the rows
                    ctrl = spec.ctrl, preloop = spec.preloop,
                    body = spec.body, clause = spec.clause, -- CART-0363
                    blocks = spec.blocks,                   -- attached blocks (part B)
                    binder_fields = spec.binder_fields,     -- destructuring/imports (CART-0358)
                    pattern = spec.pattern,                 -- pattern binding (CART-0957)
                    name_skip = spec.name_skip,             -- a name that is not a variable (CART-1121)
                    nonread_fields = spec.nonread_fields,   -- a literal key / a type's name (CART-0403)
                    arith_reads = spec.arith_reads,         -- a bare word that is a variable by field (CART-0668)
                    regime = spec.regime, method = method and lang == 'lua' }
                end
                if prev and prev.name == name then
                    -- this clause's rows join the node's flow as a new arm (CART-0957), and the
                    -- coarse df is re-derived from the stitched record, as it is for any def
                    local acc = mergeFlow[prev]
                    if acc and not defs_only then
                        flowmod.append_clause(acc, flowmod.build(defn, src, fl_cfg()), defn, mergeFirst[prev])
                        prev.flow = { stmts = acc.stmts, params = acc.params }
                        if not spec.dataflow and not legacy_df then
                            local co, inputs = flowmod.coarse(acc)
                            prev.df = { inputs = inputs, stmts = co }
                        end
                    end
                    prev.range['end'] = sp['end']
                    -- (the END COLUMN moves with the end line, CART-2115: it stayed the first clause's, so on the last
                    -- clause's last line every call past that column was owned by no function — 156 on ejabberd,
                    -- `str:join(lists:sort(L), …)` had its inner call orphaned)
                    for _, r in ipairs(fnRanges[file] or {}) do
                        if r.id == prev.id then r.e = sp['end'].line; r.ec = sp['end'].char break end
                    end
                    fnDefLines[sp.start.line] = true
                    def_span(sp, defn) -- (the CLAUSE's own span: erlang's clauses are separate top-level statements)
                    goto fn_done
                end
                local torn = torn_of(defn, sp, name)
                -- FINE flow rows (df-strangler step 4): eager per-fn flow, folded
                -- at ingest (store.ingest). Coverage MATCHES the generic df
                -- (body_field langs) — haskell's custom-dataflow model isn't
                -- imperative, so flow skips it and df's hook stays sole there.
                -- cfg mirrors df: method seeds 'self' exactly as df's fn_params
                -- (`method and lang=='lua'`) so flow.params ≡ df params → coarse
                -- parity is airtight. Keep only {stmts,params} (cfg is build-time).
                -- flow/df are per-def dataflow — the bulk. defs_only skips them (the
                -- symbol stub carries none); the declared-return summary (dret) stays,
                -- it's a cheap signature read the index/summaries want.
                local _pf = pstart()
                local fl = not defs_only and not noflow and (spec.body_field or spec.body_of)
                    and flowmod.build(defn, src, fl_cfg()) or nil
                padd('flow.build', _pf)
                local dret, dretclass, dretflow
                if spec.def_ret then dret, dretclass, dretflow = spec.def_ret(defn, src) end
                -- df (step 6): a custom-df lang (haskell) builds its own; every
                -- generic body_field lang DERIVES df from flow.coarse — the
                -- coarse projection of the fine rows already built, no second
                -- walk. Under legacy_df the derivation is SKIPPED so the dfreg
                -- rider below can build df independently (the oracle target).
                local dfrec
                local _pco = pstart()
                if not defs_only and spec.dataflow then
                    dfrec = spec.dataflow(defn, spec, src, params)
                elseif fl and not legacy_df then
                    local co, inputs = flowmod.coarse(fl)
                    dfrec = { inputs = inputs, stmts = co }
                end
                padd('flow.coarse', _pco)
                nodes[#nodes + 1] = { id = id, name = name,
                    kind = method and 'method' or 'function', file = file,
                    range = sp, order = sp.start.line, params = params, ptypes = ptypes, -- (ptypes: CART-0696)
                    -- (a VARARGS def: its params are the FIXED prefix and it accepts any count above it, CART-0676)
                    variadic = (spec.variadic_def and spec.variadic_def(defn)) or nil,
                    -- in-function local bindings (js family; local-shadow gate)
                    locals = not aname and fn_locals(defn, spec, src) or nil,
                    -- an arrow inherits `this` lexically; a regular function
                    -- rebinds it — the B3 this-typing walk needs to tell them apart
                    -- @langs-ok js/ts `arrow_function` — the B3 this-typing walk is a JS-family concern
                    arrow = defn:type() == 'arrow_function' or nil,
                    -- a FUNCTION VALUE bound to a name (java `Function<A, B> KEY = v -> …`): the def node is one of the
                    -- spec's value types, not a declaration — what an identifier argument may name where a bare name
                    -- never denotes a declared method (spec.arg_fn_values = false, CART-1969)
                    vfn = (spec.fn_value_types and spec.fn_value_types[defn:type()] and not aname) or nil,
                    cbarg = isfield or nil,
                    -- locals DERIVED from params (CART-1566): effects maps one handed to a mutating callee to its param
                    derived = not aname and M._derived_of(defn, src, spec.guards) or nil,
                    -- a DECLARATION only (CART-1615): a call to it links (goto-declaration), but its empty body is not
                    -- the callee's effects
                    decl = spec.declaration and spec.declaration(defn, src) or nil,
                    -- an ANONYMOUS fn (aname: a callback, a returned closure `X#ret`) is never a call target BY NAME: link
                    -- leaves it out of exact/tail, and the mark makes relink's index do the same (CART-1490: 148 `X#ret`
                    -- nodes under the tail `ret` answered `syn.ret(…)` after a refresh, 2 same-file cands at extract)
                    anon = aname and true or nil,
                    -- a framework INVOKES this member (annotation/decorator).
                    -- Liveness reads it beside `cbarg`; resolution must not
                    -- (CART-0703). ★ This is a node FLAG standing in for a
                    -- relation that wants to be an EDGE with a named registrar
                    -- — see CART-0723; splitting it is the step that makes that
                    -- promotion expressible.
                    registered = isreg or nil,
                    -- registration-candidate marks (CART-0722): annotation
                    -- names no supplied list claims. store.ingest joins them
                    -- against data.regobs — the names this corpus is OBSERVED
                    -- to read reflectively in a file that also invokes
                    -- reflectively — and sets `registered` + `regfrom` where
                    -- they meet. Persisted because the join is recomputed on
                    -- every ingest (warm load included) rather than baked in:
                    -- a derived fact whose inputs are persisted cannot go
                    -- stale, which is the CART-0715 lesson stated as a shape.
                    annos = annos,
                    -- unconditional module-load def (lua): a load-order sibling
                    -- for the reassignment-override resolver (resolve_reassign)
                    top = (lang == 'lua' and toplevel_def(defn)) or nil,
                    exported = exp,
                    -- CART-0230: only meaningful with exported == false. true = the
                    -- name is mentioned in a value position in its own file, so the
                    -- value may have escaped; false = it provably never did.
                    escapes = esc,
                    -- (a DOTTED def's root binder — `L` in `function L.f()` — CART-1715: a same-spelled call through
                    -- another binding of L is not this def's call by binding)
                    drk = (not aname and namen and M._root_key(namen)) or nil,
                    torn = torn,
                    entry = (spec.entry_names or {})[name] or nil,
                    -- declared return type (base name): the per-function
                    -- SUMMARY the return-type rounds ride (graph-VM MVP)
                    ret = dret,
                    -- generic `Class<T>` return: the arg index binding T (the
                    -- return-type rounds read the call's class-literal there)
                    retclass = dretclass,
                    -- a type-variable return's RETURN FLOW: terms the rounds evaluate (java_ret_flow, CART-1077)
                    retflow = dretflow,
                    -- the NESTED-CLASS PATH of its class (java `Outer.a_args._Fields`): a same-file pick by lexical class (CART-1077)
                    cpath = spec.def_path and spec.def_path(defn, src) or nil,
                    -- its enclosing NAMESPACE path (c++ `A::B`, '' at global scope): what a qualified call may name (CART-2148)
                    nsp = spec.def_namespace and spec.def_namespace(defn, src) or nil,
                    -- the ANONYMOUS body around it (java): its name reaches it only from inside that body (CART-2124)
                    abody = spec.def_abody and spec.def_abody(defn, src) or nil,
                    -- an INCLUDER by its body (php): which parameter ends the path it includes (CART-2126)
                    incl = spec.def_includes and spec.def_includes(defn, src, file) or nil,
                    globals = spec.fn_globals and spec.fn_globals(defn, src) or nil, -- (php `global $x`, CART-1903)
                    -- (a runtime patch into a foreign metatable: an override that STAYS in the name indexes as a
                    -- witness the member belongs to a foreign type, never a foreign call's target — CART-1888)
                    rtpatch = spec.def_patch and spec.def_patch(defn, src) or nil,
                    -- declared inside `extern "C"` (C/C++ join bridge, CART-1079)
                    clink = spec.clink and spec.clink(defn, src) or nil,
                    -- file-local by linkage (C `static`, a macro in a source file): confined (CART-1081)
                    flocal = spec.flocal and spec.flocal(defn, src, file) or nil,
                    df = dfrec,
                    flow = fl and { stmts = fl.stmts, params = fl.params } or nil }
                -- what it RETURNS where that is a module (lua's loader: `return require 'x'`, a pcall-require local, a
                -- call whose function does): the module file, or the returning call's callee range (CART-1406)
                if spec.fn_returns then
                    local mv = M._modval(spec.fn_returns(defn, src, jvt_sm), spec, file, importable, root, tp)
                    if mv then nodes[#nodes].retmod, nodes[#nodes].retcall = mv[1], mv[2] end
                end
                -- (a BASIS it fills from a parameter — `B.x` is that parameter's x, for x in a constant list: the binder key
                -- of B, the parameter's index and the names, CART-2158)
                if spec.basis_of then
                    local b = spec.basis_of(defn, src, jvt_sm)
                    if b then nodes[#nodes].basis = { key = M._bind_key(b.var, b.node), var = b.var, p = b.param, keys = b.keys } end
                end
                lastFn[file] = nodes[#nodes]
                if spec.merge_equations and fl then mergeFirst[nodes[#nodes]], mergeFlow[nodes[#nodes]] = defn, fl end
                lastKey[file] = mkey
                if wantesc and escpend then
                    escpend[#escpend + 1] = nodes[#nodes]
                    -- (a function-local binding's SCOPE: only a value mention inside it is this binding's, CART-2311)
                    if nloc then escpend.scope = escpend.scope or {}; escpend.scope[nodes[#nodes]] = nloc end
                end
                -- register this body in dfreg: ALWAYS (cheap — one entry) so
                -- the mention DFS keeps a fn-node stack for write-axis (pw)
                -- attribution. The df-record ACCUMULATION off that stack runs
                -- only under legacy_df (the oracle's independent df); in
                -- production the stack is used for pw alone, df stays the
                -- flow.coarse derived above.
                if not spec.dataflow and spec.body_field and not noflow then
                    local b = defn:field(spec.body_field)[1]
                    if b then
                        M._dfreg_put(dfreg, b, { params = params, node = nodes[#nodes] })
                    end
                end
                fnDefLines[sp.start.line] = true
                def_span(sp, defn)
                -- the outermost query pattern may match a nested def too;
                -- ranges keep the innermost containing fn for attribution
                fnRanges[file] = fnRanges[file] or {}
                -- ⚠ THE START COLUMN TOO (CART-0813). `fn_at` picks the innermost
                -- function CONTAINING a call, and a line-granular test says a
                -- callback contains the call that PASSES it:
                -- `wiretap:register_listener("x", function(e) ... end)` opens the
                -- closure on the call's own line, so every such registration was
                -- attributed to its own argument — 7 self-loops on
                -- bravest-new-world the moment lua closures became nodes.
                -- (b: the names this function BINDS itself — its params and its own locals — so the mention pass never
                -- links a mention of one of them to a top-level function of that name, CART-0629; it travels with the
                -- range to parallel workers, so both paths decide alike)
                local fnode = nodes[#nodes]
                local binds
                if fnode and fnode.id == id and (fnode.params or fnode.locals) then
                    binds = {}
                    for _, p in ipairs(fnode.params or {}) do if type(p) == 'string' then binds[#binds + 1] = p end end
                    for _, l in ipairs(fnode.locals or {}) do if type(l) == 'string' then binds[#binds + 1] = l end end
                    if #binds == 0 then binds = nil end
                end
                table.insert(fnRanges[file], { s = sp.start.line, sc = sp.start.char, ec = sp['end'].char, -- (ec: CART-1590)
                    e = sp['end'].line, id = id, b = binds })
                if not torn and not aname then
                    exact[name] = exact[name] or {}
                    table.insert(exact[name], nodes[#nodes])
                    local tl = name:match('([%w_]+)$')
                    if tl and tl ~= name then
                        tail[tl] = tail[tl] or {}
                        table.insert(tail[tl], nodes[#nodes])
                    end
                    -- extra EXACT keys for one def (zig value-receiver dual-key):
                    -- the def keeps its bare same-file reach above AND gains a
                    -- Type.method key so a pointer-typed cross-file receiver call
                    -- can meet it. exact-only (no tail) — an alias key must not
                    -- become a promiscuous tail target. PERSISTED on the node
                    -- (n.altkeys) because alt_keys reads the live tree (defn/src),
                    -- which is gone by relink — the parallel/rebuild resolver
                    -- (M.relink) re-derives exact from n.name + n.altkeys, so
                    -- inline and parallel stay identical (the `par` gate).
                    if spec.alt_keys then
                        local ak = spec.alt_keys(name, defn, src)
                        if #ak > 0 then
                            nodes[#nodes].altkeys = ak
                            for _, k in ipairs(ak) do
                                exact[k] = exact[k] or {}
                                table.insert(exact[k], nodes[#nodes])
                            end
                        end
                    end
                end
                ::fn_done::
            end
        end
        -- an anonymous callback fn (arrow/function_expression passed as a call
        -- argument): name it after the call it is an argument to, for
        -- navigability (`forEach#cb`), then take handle_fn's anonymous path.
        -- ★ THE CALL SPELLINGS ARE PER-LANGUAGE and this used to know only js's, so a java
        -- lambda captured as @adef would have been named `fn#cb` — the same name for every
        -- callback in the file (CART-0406). java spells the call `method_invocation` and
        -- keeps the callee under `name`, not `function`. Kept as one table rather than a spec
        -- key: it is two entries per language and the FIELD fallback chain below already
        -- covers the difference, so a seam here would be ceremony around four names.
        local ANONCALL = { call_expression = true, new_expression = true,     -- js/ts
            method_invocation = true, object_creation_expression = true,      -- java
            function_call = true }                                            -- lua
        -- ★★ THE ANON FN'S NODE ID, BY ITS POSITION (CART-0813). The argument
        -- classifier marks an inline closure `k = 'func'` and had nothing to put in
        -- `to`, so the node minted here was unreachable from the call that carries
        -- it — `find_handler`'s `a.k == 'func' and a.to` branch could never fire and
        -- a registration had no handler to point at. The functions query runs before
        -- the calls query on the same file, so the id is already known by the time
        -- the argument is classified; this carries it across.
        -- ★★★ A NESTED RETURNED CLOSURE IS A NODE; A TOP-LEVEL ONE IS NOT
        -- (CART-0926, and the USER'S DECISION 2026-09-15: "return function () …
        -- end should stay a part of its region"). ONE PARENT CHAIN, TWO SHAPES:
        --   TOP-LEVEL  `return function (M, SHARED) … end` closing a chunk — the
        --              module-factory idiom. The REGION owns it and owns the calls
        --              inside it (tests/toplevel_spec.lua:70, "the reported
        --              shape"). 25 in this tree, 0 in wow. REFUSED HERE.
        --   NESTED     `local function reader(V) return function (spec) … end end`
        --              — no region owns it, so its body had NO OWNER AT ALL: the
        --              flow walk stops at `function_definition` and, finding
        --              nothing minted to relocate the rows to, DELETES them
        --              (treesitter.lua:988-1035). Measured on a fixture: `reader`
        --              had 2 statement rows for a 3-statement function, and a name
        --              read only at depth 1 was invisible to every capture rung.
        --              57 in this tree, 57 in wow — all of wow's. MINTED HERE.
        -- ⚠ THE TEST CANNOT BE WRITTEN IN THE QUERY: tree-sitter cannot ask "has a
        -- function ancestor". `in_function` already answers it, memoised, against
        -- the language's own `fn_types` — reused rather than re-walked, because a
        -- copied walker is a copied bug (CART-0746).
        local function handle_ret_fn(defn)
            local encl = in_function(defn, spec, difmemo)
            if not encl then return end -- TOP-LEVEL: the region keeps it. Decided.
            local nm = 'fn'
            local f = encl:field('name')[1]
            local seg = f and node_text(f, src):match('([%w_$%.:]+)%s*$')
            if seg then nm = seg end
            handle_fn(defn, nil, nm .. '#ret')
        end
        -- ★★ A BLOCK ATTACHED TO A CALL (ruby `it "…" do … end`, `xs.each { … }`, CART-0008). It hangs off the call
        -- ITSELF (the call's `block` field), not inside its argument list, so `anon_block` maps the call's type to the
        -- field holding the callee name (ruby: `call` -> `method`; `any?` / `map!` keep their suffix).
        -- ONLY A BLOCK NO METHOD ENCLOSES IS MINTED: one inside a method stays the method's. Minting it would move the
        -- method's own edges onto a callerless anonymous node — `Foo#bar -> helper` became `each#cb -> helper`, and
        -- the method's cone lost what its blocks call (measured on js, where `run`'s cone is empty for exactly that
        -- reason). A top-level block's old owner was the file REGION, already a root, so nothing is lost there and an
        -- rspec `it` body gets its own owner instead of the whole file's.
        -- NO FLOW RECORD (`noflow`): ruby's flow walk does not stop at a block (a block closes over the enclosing
        -- scope, CART-0308), so its rows are already in the region's record; the node carries the range only.
        local function handle_anon_block(defn, field)
            local call = defn:parent()
            local f = call and call:field(field)[1]
            local seg = f and node_text(f, src):match('([%w_]+[!?]?)%s*$')
            handle_fn(defn, nil, (seg or 'fn') .. '#cb', true)
        end
        local function handle_anon_fn(defn)
            local ab = spec.anon_block
            local p0 = defn:parent()
            if ab and p0 and ab[p0:type()] then
                return handle_anon_block(defn, ab[p0:type()])
            end
            local nm = 'fn'
            local args = defn:parent()
            local call = args and args:parent()
            if call and ANONCALL[call:type()] then
                local f = call:field('function')[1]
                    or call:field('constructor')[1]
                    or call:field('name')[1]      -- java: method_invocation.name
                    or call:field('type')[1]      -- java: object_creation_expression.type
                local seg = f and node_text(f, src):match('([%w_$]+)%s*$')
                if seg then nm = seg end
            end
            local n0 = #nodes
            handle_fn(defn, nil, nm .. '#cb')
            -- handle_fn refuses some defs (spec gates), so the append is the
            -- witness that a node exists rather than an assumption that one does
            -- ⚠ THE FIRST *FUNCTION* APPENDED, NOT THE LAST NODE. handle_fn emits
            -- the fn AND whatever else it derives from it, so `nodes[#nodes]` is
            -- whichever of those came last — and pointing the argument at that
            -- produced SELF LOOPS on bravest-new-world, a callback registered as
            -- its own handler. The kind is the discriminator.
            for i = n0 + 1, #nodes do
                if nodes[i].kind == 'function' or nodes[i].kind == 'method' then
                    local r, c0 = defn:start()
                    ANON_AT[file .. '\31' .. (r * 4096 + c0)] = nodes[i].id
                    break
                end
            end
        end
        --- @param declonly boolean|nil  a DECLARATION with no initializer, from a
        --- `@vdecl` capture. It is a var (named, typed, in scope) but nothing was
        --- assigned HERE, so it carries `decl` — the same field a C prototype or an
        --- interface method already uses for "declared, not defined". Measured on
        --- libs: 1130 of 2656 java field declarators have no initializer (42.5%),
        --- and they were invisible as vars because the query required a value
        --- (CART-0537). The population is not random — `private final byte[] idPage;`
        --- is assigned in a constructor, so the missing 42.5% is ENRICHED in exactly
        --- the set-once cases the write axis has most to say about.
        local function handle_var(defn, namen, valn, declonly)
            if defn and namen and not in_function(defn, spec, difmemo)
                and not (spec.toplevel_parent and defn:parent()
                    and defn:parent():type() ~= spec.toplevel_parent) then
                local name = node_text(namen, src)
                local sp = pos_of(defn)
                -- raw id, NOT uid(): the seen_var dedup below is the
                -- multi-assign cross-product guard and works BY colliding
                -- (pos, bb = a.p, a.b visits pos twice); a var can never
                -- reach the graph with a dup id because this guard drops it
                local id = ('%s::var:%s@%d'):format(file, name, sp.start.line)
                if not seen_var[id] then
                    seen_var[id] = true
                    local uv = valn and M._lit_unwrap(valn, spec) -- (go's expression_list, CART-0826; through M: extract is at the 60-upvalue limit)
                    M._LIT_CUT = nil
                    local d = uv and (spec.litdata_types or {})[uv:type()]
                        and litval(uv, src, spec, 0) or nil
                    local torn = torn_of(defn, sp)
                    nodes[#nodes + 1] = { id = id, name = name, kind = 'var',
                        file = file, range = sp, order = sp.start.line,
                        torn = torn, decl = declonly or nil,
                        ty = spec.decl_type and spec.decl_type(namen, src) or nil, -- the declared type as written (CART-0696)
                        data = type(d) == 'table' and d or nil,
                        dtrunc = (type(d) == 'table' and M._LIT_CUT) or nil, -- (past LIT_ITEMS somewhere inside, CART-2339)
                        vlocal = spec.var_local and spec.var_local(defn) or nil,
                        vext = spec.var_extern and spec.var_extern(defn, src, file) or nil } -- (CART-2224, CART-2226)
                    if spec.decl_class then -- (CART-2119: a global receiver's class)
                        local vn = nodes[#nodes]
                        vn.tcls, vn.tptr = spec.decl_class(namen, src)
                    end
                    if not torn then
                        varsByName[name] = varsByName[name] or {}
                        table.insert(varsByName[name], nodes[#nodes])
                        -- THIS FILE HAS SOMETHING A MENTION CAN ATTACH TO. The
                        -- mention gates below used to read "has functions", as
                        -- a proxy for "a mention could have an owner" -- true
                        -- while every use edge hung off a function, and that is
                        -- what CART-0479 killed: a file-scope mention now
                        -- attributes to the MODULE, so a var-only file (a php
                        -- config, a lua data table) has mentions worth reducing
                        -- and was skipped before its first one was read.
                        --
                        -- ★ INSIDE `not torn`, DELIBERATELY, and it must stay
                        -- in lockstep with the ONE predicate on the other side:
                        -- M.lookups indexes a var into `var_named` iff
                        -- `not n.torn and not n.sql and not n.ctype`. The fused
                        -- extract reads THIS set and the standalone id pass
                        -- (refresh, workers) derives its own from var_named, so
                        -- any difference between the two is an inline-vs-refresh
                        -- divergence -- a file scanned by one path and not the
                        -- other, which is the exact shape the parity gates
                        -- exist to catch. ctype vars never reach handle_var
                        -- (handle_iface mints those) and sql vars are minted by
                        -- a later pass, so `not torn` is the whole difference.
                        varFiles[file] = true
                    end
                    -- CONST-FOLD index (ladder step 1): a set-once STRING
                    -- literal binding lets identifier args fold to k='lit'
                    -- (constfold.fold, post-pass). A non-string / torn / rebind
                    -- binding POISONS the name — sound, string-only keeps the
                    -- k='lit' contract. [[cartograph-const-fold]]
                    local sv
                    if not torn and valn then
                        local cv = litval(valn, src, spec, 0)
                        if type(cv) == 'string' then sv = cv end
                    end
                    constfold.record(constDefs, file, name, sv)
                    -- FIELD ALIAS (CART-0237): `local f = mod.field`. Recorded per (file,
                    -- local) with a REBIND COUNTER, exactly like ctorbinds — a name bound
                    -- twice in one file is not a stable alias and the pass drops it. That
                    -- is also what protects against a same-named local elsewhere in the
                    -- file shadowing the module member.
                    if spec.field_alias and valn and not torn then
                        local arecv, amember = spec.field_alias(valn, src)
                        if arecv and amember then
                            data.fieldalias = data.fieldalias or {}
                            local fa = data.fieldalias[file]
                            if not fa then fa = {}; data.fieldalias[file] = fa end
                            local b = fa[name]
                            if not b then fa[name] = { recv = arecv, member = amember, n = 1, rk = M._root_key(valn) }
                            else b.n = b.n + 1 end
                        end
                    end
                end
            elseif defn and namen and valn and spec.field_alias and spec.installer_scope and spec.installer_scope(defn) then
                -- an INSTALLER part's body IS its module scope (CART-1497): `return function (M, SHARED) local key =
                -- SHARED.key … end` — its field aliases are recorded like a file's own (and nothing else: no var node).
                -- Once per name (seen_var: the vars query matches a multi-assignment's name once per value)
                local name = node_text(namen, src)
                local id = ('%s::alias:%s@%d'):format(file, name, pos_of(defn).start.line)
                if not seen_var[id] then
                    seen_var[id] = true
                    local arecv, amember = spec.field_alias(valn, src)
                    if arecv and amember then
                        data.fieldalias = data.fieldalias or {}
                        local fa = data.fieldalias[file]
                        if not fa then fa = {}; data.fieldalias[file] = fa end
                        local b = fa[name]
                        if not b then fa[name] = { recv = arecv, member = amember, n = 1 }
                        else b.n = b.n + 1 end
                    end
                end
            end
        end
        -- header/interface elements (C/C++): prototypes, macros and types.
        -- A prototype is a DECLARATION (never indexed, marked decl); a
        -- function-like macro IS a call target and indexes. namen here is
        -- the CATEGORY capture node; cat its capture name.
        local function handle_iface(defn, namen, cat)
            -- (the per-def veto asks a PROTOTYPE too: a C++ member declared in a class body is no free function, CART-2364)
            if cat == 'proto' and defn and spec.skip_def and spec.skip_def(defn, namen, src) then return end
            if defn and namen then
                local name = name_text(namen, src)
                local sp = pos_of(defn)
                local torn = torn_of(defn, sp)
                if cat == 'proto' or cat == 'macrofn' then
                    local node = { name = name, kind = 'function',
                        id = uid(('%s::%s@%d'):format(file, name, sp.start.line)),
                        file = file, range = sp, order = sp.start.line,
                        torn = torn, decl = cat == 'proto' or nil,
                        macro = cat == 'macrofn' or nil,
                        clink = spec.clink and spec.clink(defn, src) or nil,
                        flocal = spec.flocal and spec.flocal(defn, src, file) or nil }
                    nodes[#nodes + 1] = node
                    -- prototypes never index; a fn-like macro resolves
                    if not torn and cat == 'macrofn' then
                        exact[name] = exact[name] or {}
                        table.insert(exact[name], node)
                        local tl = name:match('([%w_]+)$')
                        if tl and tl ~= name then
                            tail[tl] = tail[tl] or {}
                            table.insert(tail[tl], node)
                        end
                    end
                elseif cat == 'tstype' or cat == 'tsns' then
                    -- TS type alias (`type Id = …`) / namespace (`namespace NS {}`):
                    -- a browse-only TYPE node (ctype excludes it from value
                    -- resolution). Faithful representation; namespace MEMBER
                    -- qualification (NS.helper) is a banked follow-on — the
                    -- contents are still captured (bare) by the normal fn/class query.
                    nodes[#nodes + 1] = { name = name, kind = 'var',
                        id = uid(('%s::type:%s@%d'):format(file, name, sp.start.line)),
                        file = file, range = sp, order = sp.start.line,
                        torn = torn, ctype = cat == 'tstype' and 'type' or 'namespace' }
                elseif cat == 'tsiface' or cat == 'tsenum' then
                    -- TS interface/enum (pivot A1-tail). The declaration itself
                    -- is a browse-only TYPE node (kind='var' + ctype), like a C
                    -- struct/enum: ctype EXCLUDES it from value resolution (the
                    -- lookups var_named gate), so this is purely ADDITIVE — no
                    -- resolution edge changes. Then its members: interface method
                    -- signatures are DECL methods keyed `Iface.method` (a
                    -- signature, not an impl → decl=true, never indexed as a call
                    -- target, like a C prototype); interface property signatures
                    -- and enum members are browse-only `Owner.member` var nodes.
                    local kindname = cat == 'tsiface' and 'interface' or 'enum'
                    nodes[#nodes + 1] = { name = name, kind = 'var',
                        id = uid(('%s::type:%s@%d'):format(file, name, sp.start.line)),
                        file = file, range = sp, order = sp.start.line,
                        torn = torn, ctype = kindname }
                    local body = defn:field('body')[1]
                    if body and not torn then
                        for _, m in inext, body, -1 do
                            local mt = m:type()
                            local mn, mkind, mctype
                            if cat == 'tsiface' and mt == 'method_signature' then
                                mn, mkind = m:field('name')[1], 'method'
                            elseif cat == 'tsiface' and mt == 'property_signature' then
                                mn, mkind, mctype = m:field('name')[1], 'var', 'field'
                            elseif cat == 'tsenum' and mt == 'property_identifier' then
                                mn, mkind, mctype = m, 'var', 'enumMember'
                            elseif cat == 'tsenum' and mt == 'enum_assignment' then
                                mn, mkind, mctype = m:field('name')[1], 'var', 'enumMember'
                            end
                            if mn then
                                local msp = pos_of(mn)
                                local mname = name .. '.' .. node_text(mn, src):gsub('%s+', '')
                                nodes[#nodes + 1] = { name = mname, kind = mkind,
                                    id = uid(('%s::%s@%d'):format(file, mname, msp.start.line)),
                                    file = file, range = msp, order = msp.start.line,
                                    decl = mkind == 'method' or nil, ctype = mctype }
                            end
                        end
                    end
                else -- struct / union / enum / typedef / object macro
                    nodes[#nodes + 1] = { name = name, kind = 'var',
                        id = uid(('%s::type:%s@%d'):format(file, name, sp.start.line)),
                        file = file, range = sp, order = sp.start.line,
                        torn = torn, ctype = cat }
                end
            end
        end
        local function handle_super(childn, parentn)
            local child = node_text(childn, src)
            local t = node_text(parentn, src)
            local parent = t:match('[^\\]+$') or t
            -- (a language that captures the whole type node keys it itself: nil = the clause names no class this graph
            -- keys, and `written` the clause as written — java's `Outer.Inner`, CART-0690)
            local imp
            if spec.super_name then
                parent, t, imp = spec.super_name(parentn, src, child)
                if not parent then
                    -- (a clause the class rules do not key — java's PACKAGE-qualified `hipstershop.AdServiceGrpc.
                    -- AdServiceImplBase` — is still a fact about the child: kept apart as `extends_ext`, which no
                    -- resolve pass reads, so it can never key a same-named project class, CART-2326)
                    local w = spec.super_ext and spec.super_ext(parentn, src)
                    if w then
                        data.extends_ext = data.extends_ext or {}
                        data.extends_ext[#data.extends_ext + 1] = { child = child, written = w, file = file }
                    end
                    return
                end
                t = t or parent
            end
            data.extends = data.extends or {}
            -- (`written`: the parent AS WRITTEN when it differs — `\Base_Handler`, `A\B` — so a language's class rules
            -- can read it through the file's names: php's class veto walks the chain by FQCN, CART-0735)
            data.extends[#data.extends + 1] =
                { child = child, parent = parent, file = file, written = t ~= parent and t or nil, imp = imp }
        end
        -- V2 cut 2: a `setmetatable(_, {__index = C})` ANYWHERE (any first arg,
        -- incl. the anonymous `setmetatable({}, …)` return form) records C + its
        -- line, so a fn whose body contains one has return-class C (the fn returns
        -- a C-instance). Separate from extends (which needs a NAMED child).
        local function handle_smt(clsn)
            local cls = node_text(clsn, src)
            data.smtclasses = data.smtclasses or {}
            local fs = data.smtclasses[file]
            if not fs then fs = {}; data.smtclasses[file] = fs end
            fs[#fs + 1] = { class = cls, line = ({ clsn:range() })[1] }
        end
        -- V2: `local obj = <call>(...)` → obj may be a class instance. Record the
        -- CALLEE text per (file, local); n>1 (rebound) drops it at resolve time
        -- (single-assignment gate). resolve_local_ctor derives the class two ways:
        -- the `.new`/`:new` convention (cut 1) OR the callee fn's return-class
        -- (cut 2 — bypasses the naming convention). Only constructor-SHAPED callees
        -- (`X`, `X.m`, `X:m`) are recorded; deeper chains skipped.
        local function handle_ctor(varn, calln)
            local callee = node_text(calln, src)
            if not callee:match('^[%w_]+[:.]?[%w_]*$') then return end
            local lv = node_text(varn, src)
            data.ctorbinds = data.ctorbinds or {}
            local fb = data.ctorbinds[file]
            if not fb then fb = {}; data.ctorbinds[file] = fb end
            local b = fb[lv]
            if not b then fb[lv] = { callee = callee, n = 1 } else b.n = b.n + 1 end
        end
        -- (a file's namespace + `use` aliases, where the language declares them: the class veto reads a qualified
        -- call's class by the CALLING file's names, and its target's by the target file's — CART-0735)
        if spec.class_names then
            local cn = spec.class_names(tsroot, src)
            if cn then data.classnames = data.classnames or {}; data.classnames[file] = cn end
        end
        local combined = spec._defs_query
        if combined == nil then
            combined = table.concat({ spec.functions or '', spec.vars or '',
                spec.interface or '', spec.super_query or '',
                spec.ctor_query or '', spec.smt_query or '',
                spec.fields or '' }, '\n')
            spec._defs_query = combined
        end
        local q = parse_query(lang, combined)
        if q then
            for _, match in q:iter_matches(tsroot, src, 0, -1, MATCH_OPTS) do
                local defn, namen, vdefn, vnamen, valn, adefn, vdecln, rdefn
                local childn, parentn, catn, cat, cvarn, cctorn, smtn
                for id, ns in pairs(match) do
                    local capn = q.captures[id]
                    local n = cap_node(ns)
                    if capn == 'def' then defn = n
                    elseif capn == 'adef' then adefn = n
                    elseif capn == 'rdef' then rdefn = n
                    elseif capn == 'name' then namen = n
                    elseif capn == 'vdef' then vdefn = n
                    elseif capn == 'vdecl' then vdecln = n
                    elseif capn == 'vname' then vnamen = n
                    elseif capn == 'value' then valn = n
                    elseif capn == 'child' then childn = n
                    elseif capn == 'parent' then parentn = n
                    elseif capn == 'cvar' then cvarn = n
                    elseif capn == 'cctor' then cctorn = n
                    elseif capn == 'smtclass' then smtn = n
                    elseif capn:sub(1, 1) ~= '_' then catn, cat = n, capn end
                end
                if smtn then
                    handle_smt(smtn)
                elseif cvarn and cctorn then
                    handle_ctor(cvarn, cctorn)
                elseif childn and parentn then
                    handle_super(childn, parentn)
                elseif vdefn and vnamen then
                    -- (handle_var keeps a name's FIRST match only — seen_var, the cross-product guard — and the query
                    -- pairs every name with the first value first: pair_value picks the name's own value)
                    handle_var(vdefn, vnamen, M._pair_value(vnamen, valn)) -- (via M: M.extract is at the 60-upvalue limit)
                elseif vdecln and vnamen then
                    -- an EXPLICIT capture rather than "valn happened to be nil":
                    -- three specs' vars queries capture no @value at all, so
                    -- inferring declaration-ness from absence would silently mark
                    -- their vars too. A language opts in by writing the pattern.
                    handle_var(vdecln, vnamen, nil, true)
                elseif defn and catn then
                    handle_iface(defn, catn, cat)
                elseif defn and namen then
                    -- (the same cross-product as vars: `rr, release = nil, function () end` matches the function with
                    -- EVERY name — it is only its OWN name's value, CART-1601)
                    -- (asked only where the names and the values are SIBLING lists — an assignment's variable_list /
                    -- expression_list —; a `function f()` holds its own name)
                    local np, dp = namen:parent(), defn:parent()
                    local lists = np and dp and np:id() ~= dp:id() and np:parent() and dp:parent()
                        and np:parent():id() == dp:parent():id()
                    local pv = lists and M._pair_value(namen, defn) or defn
                    if pv and pv:id() == defn:id() then handle_fn(defn, namen) end
                elseif adefn then
                    handle_anon_fn(adefn)
                elseif rdefn then
                    handle_ret_fn(rdefn)
                end
            end
        end
        -- synthetic defs (ruby attr_*): DSL calls that DEFINE accessor methods
        -- with no `def` keyword. Emit them as real method nodes + register in
        -- the exact/tail indexes so calls resolve to them.
        if spec.synth_defs then
            for _, sd in ipairs(spec.synth_defs(tsroot, src)) do
                local sp = pos_of(sd.node)
                local id = uid(('%s::%s@%d'):format(file, sd.name, sp.start.line))
                local node = { id = id, name = sd.name, kind = 'method',
                    file = file, range = sp, order = sp.start.line, synth = true, ovl = sd.ovl or nil,
                    cpath = sd.cpath, -- (a synthesized member's nested-class path, CART-1077)
                    params = sd.params, variadic = sd.variadic } -- (its parameter list when the spec knows it: the arity pass, CART-2121)
                nodes[#nodes + 1] = node
                exact[sd.name] = exact[sd.name] or {}
                table.insert(exact[sd.name], node)
                local tl = sd.name:match('([%w_]+)$')
                if tl and tl ~= sd.name then
                    tail[tl] = tail[tl] or {}
                    table.insert(tail[tl], node)
                end
            end
        end
        -- instance state: receiver-field reads and writes as `field` nodes + `use` edges (CART-1575)
        M._mint_fields(file, lang, tsroot, src, spec, data, uid)
        -- R4 ancestor edges (ruby inheritance + mixins): collected corpus-wide
        -- (classes reopen), consumed by resolve_ruby_ancestors.
        if spec.scan_ancestors then
            data.ruby_anc = data.ruby_anc or {}
            local ra = data.ruby_anc
            for _, e in ipairs(spec.scan_ancestors(tsroot, src)) do
                e.file = file -- file-tagged so the parallel merge dedups it
                ra[#ra + 1] = e
            end
        end
        -- R5 ctor bindings (`u = Const.new`): per-file var→class, single-
        -- assignment gated (a var bound twice → false = ambiguous, dropped).
        -- spec.ctor_finders (rails pack, R5b-more) extends the scan to AR finders
        -- (`u = User.find_by`) — same bind/gate/resolve path as `.new`.
        if spec.scan_ctors then
            data.ruby_ctor = data.ruby_ctor or {}
            local fb = data.ruby_ctor[file] or {}
            data.ruby_ctor[file] = fb
            for _, cb in ipairs(spec.scan_ctors(tsroot, src, spec.ctor_finders)) do
                if fb[cb.var] == nil then fb[cb.var] = { cls = cb.cls, n = 1 }
                elseif fb[cb.var] then fb[cb.var].n = fb[cb.var].n + 1 end
            end
        end

        -- regions: runs of top-level statements that aren't function defs
        do
            local lines = vim.split(src, '\n', { plain = true })
            local container = tsroot
            if spec.block_container then
                for _, c in inext, tsroot, -1 do
                    if c:type() == spec.block_container then container = c break end
                end
            end
            local run = nil
            -- A STATEMENT IS A DEF when a def starts on its first line (HEAD's rule), lies INSIDE it, and is not nested in
            -- another function within it (CART-2303). By line alone, a one-line `(()=>{function w(f){…}…;w(g);})();` was a
            -- "def" because w starts on that line, so no region was minted for its module-level code; and `go(); function
            -- f(){}` on one line counted `go();` as a def. Structural only: what a module-level call with a callback
            -- argument IS (a def, or code) is left as HEAD has it — a decision, not this fix
            local function is_def_stmt(p, stmt)
                -- ★ A MODULE-LEVEL CALL IS A DEFINITION BY ITS SHAPE, NOT ITS LINE BREAKS (CART-2304, the user's decision
                -- (b), 2026-11-26): when the statement's outermost expression is a CALL, it is a definition exactly when its
                -- ONLY function argument is its LAST one (`define(function () … )`, `describe('x', () => …)`, a ruby
                -- `describe X do … end`), wherever the callback starts. Any other call is module code with a region
                -- (`new MutationObserver(function (m) {…}).observe(…)`, a call with no callback, two callbacks).
                local shape = M._call_def_shape(stmt, fnDefSpans)
                if shape ~= nil then return shape end
                for _, d in ipairs(fnDefSpans[p.start.line] or {}) do
                    if not d.nested and d.start.char >= p.start.char
                        and (d['end'].line < p['end'].line
                            or d['end'].line == p['end'].line and d['end'].char <= p['end'].char) then
                        return true
                    end
                    -- (a statement with no named child right after a def on its line is that def's TERMINATOR: cpp's
                    -- parse view turns `X::X() = default;` into a definition and a stray `;` statement)
                    if not d.nested and stmt:named_child_count() == 0 and d['end'].line == p.start.line
                        and d['end'].char <= p.start.char then
                        return true
                    end
                end
                return false
            end
            local function flush()
                if run then
                    local id = uid(('%s::region@%d'):format(file, run.s.start.line))
                    nodes[#nodes + 1] = { id = id, name = run.name, kind = 'region',
                        file = file, order = run.s.start.line,
                        -- `stmtrun` = a run of TOP-LEVEL STATEMENTS, as opposed to a
                        -- container region (a vue/svelte `template`). Only these own
                        -- module-level code, and the mark is what keeps extract's
                        -- index and relink's identical: relink rebuilds from
                        -- node_index, which holds every region, and without the mark
                        -- it attributed a template's ref to the template — a
                        -- parallel-vs-sequential divergence the graph-identity gate
                        -- caught.
                        stmtrun = true,
                        range = { start = run.s.start, ['end'] = run.e['end'] } }
                    run = nil
                end
            end
            for _, stmt in inext, container, -1 do
                if stmt:named() and not tsutil.is_comment(stmt)
                    and not (spec.block_skip or {})[stmt:type()] then
                    local p = pos_of(stmt)
                    -- a top-level fn def statement starts on the def's line
                    -- (`function f()`, and `f = function()` share the line);
                    -- it ends the current run rather than joining it.
                    -- ★ THE STATEMENT IS THE DEF, NOT MERELY ITS LINE (CART-2303): a def must start on the statement's
                    -- line, lie inside it, and END WHERE IT ENDS (up to two closing characters: `);`, `};`). By line
                    -- alone, a one-line `(()=>{function w(f){…}var g=…;w(g);})();` was a "def" because w starts on line 1
                    -- inside it, so no region was minted and its module-level call had no owner — while the same program
                    -- over several lines got one. A def ending mid-statement (`a(); function f(){}`) no longer turns
                    -- the statement into one either
                    if is_def_stmt(p, stmt) then
                        flush()
                    elseif not run then
                        run = { s = p, e = p,
                            name = (lines[p.start.line + 1] or ''):match('^%s*(.-)%s*$'):sub(1, NAME_CAP) }
                    else
                        run.e = p
                    end
                end
            end
            flush()
        end

        -- ★★★ WHAT A BARE SPECIFIER BINDS (CART-0800). `const _ = require('lodash')`
        -- binds `_` to the PACKAGE `lodash`, and until now that was dropped: the
        -- bind is computed inside `if target`, and a package resolves to no file,
        -- so the whole site vanished. MEASURED on ghost's unresolved `recv.method()`
        -- calls, by where the receiver comes from IN ITS OWN FILE:
        --     import  [module]      28.6%   <- this, and it is DECLARED not inferred
        --     other/not-in-file     29.9%
        --     param   [signature]   18.9%
        --     call return           18.0%
        --     new C() [ctor]         4.6%
        -- The largest tractable rung of receiver typing needs no inference at all —
        -- the source says what the name is bound to.
        local pkgbind = {}
        pkgbinds[file] = pkgbind
        local membind = {}
        membinds[file] = membind
        -- imports
        if spec.import_query then
            q = parse_query(lang, spec.import_query)
            local ictx = spec.import_context and spec.import_context(tsroot, src, file)
            if q then
                -- iter_matches, not iter_captures: predicates (#eq?) only
                -- apply to matches; iter_captures would yield raw captures
                -- ONE EDGE PER IMPORT SITE, keyed by the @path node's position:
                -- several query patterns can match the same site (a namespace
                -- import also matches the general import form; a CJS require
                -- matches both its declaration and the bare call), and a spec may
                -- supply @bind on only one of them. Deduping here keeps the edge
                -- set identical to what it was before binds existed and merges the
                -- bind into it, rather than emitting a second edge that would move
                -- every JS corpus gate.
                local at_site = {}
                for _, match in q:iter_matches(tsroot, src, 0, -1, MATCH_OPTS) do
                    local pathn, bindn, folded
                    for id, ns in pairs(match) do
                        local cn = q.captures[id]
                        if cn == 'path' then pathn = cap_node(ns)
                        elseif cn == 'bind' then bindn = cap_node(ns)
                        elseif cn == 'cpath' and spec.import_fold then
                            -- (a COMPUTED path the spec folds, CART-0944: exact when rooted, a hedged unique tail match
                            -- when only a prefix is unknown — M._fold_target)
                            local cn2 = cap_node(ns)
                            local t, inf = M._fold_target(spec.import_fold(cn2, src, file), importable)
                            if t then pathn, folded = cn2, { target = t, inferred = inf } end
                        end
                    end
                    if pathn then
                        local sr, sc = pathn:start()
                        local site = sr * 4096 + sc
                        local rawpath = node_text(pathn, src)
                        local target = folded and folded.target or spec.resolve_import(
                            rawpath, importable, file, root, ictx, tp)
                        if not target and bindn then
                            -- a BARE specifier: not relative, not absolute, not a
                            -- URL. `lodash/fp` and `@scope/pkg` keep their package
                            -- part; anything with a protocol or a leading dot is a
                            -- path, not a package.
                            local pkg = M.bare_package(rawpath)
                            local b = node_text(bindn, src)
                            if pkg and b and b:match('^[%w_$]+$') then
                                pkgbind[b] = pkg
                            end
                        end
                        -- ★ AND THE DESTRUCTURED FORM, which has no @bind at all:
                        -- `const {expect} = require('chai')`. The query captures a
                        -- single identifier, so a pattern never reaches the branch
                        -- above — a spec that knows its language's destructuring
                        -- reads the enclosing binder instead (CART-0804).
                        if not target and spec.import_members then
                            local pkg = M.bare_package(rawpath)
                            if pkg then
                                local ms = spec.import_members(pathn, src, node_text)
                                for lname, member in pairs(ms or {}) do
                                    membind[lname] = pkg .. '.' .. member
                                end
                            end
                        end
                        if target and target ~= file then
                            -- ★ THE IMPLICIT BIND (CART-0624). An ALIAS is a
                            -- capture (`import f "fmt"`, `use a::b as c`), but the
                            -- common form has no alias and still binds a name: go
                            -- binds the package, rust the last path segment. That
                            -- name is a property of the PATH, not of a node the
                            -- query can capture, so a spec that knows its language's
                            -- rule supplies it here. Absent hook = absent bind, which
                            -- is the honest reading for a language whose imports
                            -- bind nothing (php's `require` is a file inclusion, not
                            -- a binding — a fact that survived my guess that it was
                            -- "the cheapest win").
                            local bind = bindn and node_text(bindn, src) or nil
                            -- (the MEMBERS a destructuring / named import binds — `import {N2 as N3}`, `const {N2: Q} =
                            -- require(..)` — { local = member }: each local IS that member of the target, CART-0419)
                            local members = spec.import_members and spec.import_members(pathn, src, node_text) or nil
                            if not bind and spec.import_bind_path then
                                bind = spec.import_bind_path(node_text(pathn, src))
                            end
                            -- WHAT KIND OF IMPORT IS THIS SITE (CART-0510)?
                            -- A BOUNDED ANCESTOR WALK, because @path sits at a
                            -- different depth in every language's query and the
                            -- capture name cannot carry two independent bits:
                            --   php   (require_once_expression (string) @path)
                            --         -> the kind node is the PARENT
                            --   bash  (command … argument: (word) @path)
                            --         -> also the parent (the #any-of? already
                            --            decided which commands match)
                            --   js    (call_expression … arguments: (…) @path)
                            --         -> `arguments` is the parent, so the kind
                            --            node is TWO up. That counter-example is
                            --            why one level is not enough and three is.
                            -- The table only names import-expression types, so a
                            -- walk that finds nothing sets NOTHING: absence means
                            -- "this language's syntax does not discriminate",
                            -- never "once".
                            local kind
                            if spec.import_kinds then
                                local n2, hops = pathn, 0
                                while n2 and hops <= 3 do
                                    kind = spec.import_kinds[n2:type()]
                                    if kind then break end
                                    n2, hops = n2:parent(), hops + 1
                                end
                            end
                            local idx = at_site[site]
                            if idx then
                                if bind and not edges[idx].bind then
                                    edges[idx].bind = bind
                                end
                                if members and not edges[idx].members then edges[idx].members = members end
                                -- MERGE LIKE `bind`: several patterns match one
                                -- site (a CJS require matches its declaration AND
                                -- the bare call), and only some carry a kind. Test
                                -- `once == nil` — "not asked" — because a kindless
                                -- pattern landing first must not block a real
                                -- `once = false`, which is a POSITIVE answer.
                                if kind and edges[idx].once == nil then
                                    edges[idx].once = kind.once
                                    edges[idx].soft = kind.soft
                                    edges[idx].site = in_function(pathn, spec, difmemo)
                                        and 'fn' or 'file'
                                end
                            else
                                -- ★ THE SITE IS THE PATH (CART-1122), as a call's is its callee name: import
                                -- edges carried no `at`, so an import could not be navigated to from its edge
                                -- and the loss report counted every import statement dark (2586 on converse.js)
                                local e = { from = file, to = target, members = members,
                                    kind = 'import', bind = bind, at = { pos_of(pathn) },
                                    inferred = folded and folded.inferred or nil, -- (a tail-matched computed path: CART-0944)
                                    via = folded and folded.inferred and 'path-tail' or nil }
                                -- all three fields together or none: setting
                                -- `site` on a site whose KIND is unknown would
                                -- claim half a fact
                                if kind then
                                    e.once, e.soft = kind.once, kind.soft
                                    e.site = in_function(pathn, spec, difmemo)
                                        and 'fn' or 'file'
                                end
                                edges[#edges + 1] = e
                                at_site[site] = #edges
                            end
                        end
                    end
                end
            end
        end

        -- interface→impl: its own pass (SET-valued @iface — one `implements`
        -- clause captures many interfaces, and the shared defs loop's cap_node
        -- would keep only the last). Records data.implements (child→iface, with
        -- cintf marking the interface-extends-interface arm) + data.beans (the
        -- @stereotype implementers). resolve_interface consumes both.
        if spec.iface_query then
            q = parse_query(lang, spec.iface_query)
            if q then
                for _, match in q:iter_matches(tsroot, src, 0, -1, MATCH_OPTS) do
                    local decl, childn, ifaces = nil, nil, {}
                    for id, ns in pairs(match) do
                        local cn = q.captures[id]
                        if cn == 'idecl' then decl = cap_node(ns)
                        elseif cn == 'ichild' then childn = cap_node(ns)
                        elseif cn == 'iface' then
                            if type(ns) == 'table' and ns[1] ~= nil then
                                for _, x in ipairs(ns) do ifaces[#ifaces + 1] = x end
                            else ifaces[#ifaces + 1] = ns end
                        end
                    end
                    if childn and decl then
                        local child = node_text(childn, src)
                        -- @langs-ok java/php/ts `interface_declaration` — languages without interfaces have nothing to mirror (java + typescript bind iface_query; php waits on CART-0692's gate decision)
                        local cintf = decl:type() == 'interface_declaration'
                        data.implements = data.implements or {}
                        for _, ifn in ipairs(ifaces) do
                            local iface, written, imp = node_text(ifn, src), nil, nil
                            if spec.super_name then iface, written, imp = spec.super_name(ifn, src, child) end
                            if iface then
                                data.implements[#data.implements + 1] = { child = child,
                                    iface = iface, cintf = cintf, file = file, written = written, imp = imp }
                            end
                        end
                        if not cintf and spec.iface_bean then
                            local bn = spec.iface_bean(decl, src)
                            if bn then
                                data.beans = data.beans or {}
                                data.beans[child] = bn -- explicit name or `true`
                            end
                        end
                    end
                end
            end
        end

        -- OBSERVED REGISTRARS (CART-0722): a file that READS an annotation
        -- reflectively by class literal AND invokes reflectively is, for the
        -- names it reads, a registrar this corpus can point at. Records
        -- data.regobs rows {file, anno}; store.ingest joins them against every
        -- node's `annos`.
        --
        -- ★ BOTH CONJUNCTS OR NOTHING. A read alone is not evidence: measured
        -- on elasticsearch, PluginIntrospector reads Deprecated.class twice to
        -- REPORT deprecation and never invokes anything, so a read-only rule
        -- would revive the false @Deprecated alibi CART-0720 removes. The
        -- invoke query matches EVERY method call in the file, so it runs only
        -- where the (rare, cheap) read query already hit — reads are a handful
        -- of files per corpus, and the broad pattern never touches the rest.
        if spec.reg_read_query and spec.reg_invoke_query then
            local rq = parse_query(lang, spec.reg_read_query)
            local names
            if rq then
                for _, match in rq:iter_matches(tsroot, src, 0, -1, MATCH_OPTS) do
                    for id, ns in pairs(match) do
                        if rq.captures[id] == 'rcls' then
                            local cn = cap_node(ns)
                            -- `Foo.Bar.class` → `Bar`: the def side stores the
                            -- qualified-name TAIL too, so the join key is a tail
                            -- on both ends or it silently never matches
                            local t = cn and node_text(cn, src)
                                :gsub('%s*%.%s*class%s*$', '')
                                :match('([%w_]+)%s*$')
                            if t then names = names or {}; names[t] = true end
                        end
                    end
                end
            end
            if names then
                local iq = parse_query(lang, spec.reg_invoke_query)
                local invokes = false
                if iq then
                    for _ in iq:iter_matches(tsroot, src, 0, -1, MATCH_OPTS) do
                        invokes = true
                        break
                    end
                end
                if invokes then
                    -- sorted: the row order reaches the cache and the gate
                    -- snapshot, and `pairs` over a set is not stable across runs
                    local ks = {}
                    for k in pairs(names) do ks[#ks + 1] = k end
                    table.sort(ks)
                    data.regobs = data.regobs or {}
                    for _, k in ipairs(ks) do
                        data.regobs[#data.regobs + 1] = { file = file, anno = k }
                    end
                end
            end
        end

    end

    -- calls: inventory + reference sites (resolved after all files).
    -- Containers also run this over TEMPLATE EXPRESSION trees — an
    -- @click="save(item)" is a real call_expression at absolute rows
    local function extract_calls(file, lang, spec, src, tsroot, pre)
        tree_model(tsroot, src, spec) -- shared with extract_defs (same tree)
        local ifmemo = {} -- per TREE by construction (dies with this call)
        -- calls (inventory + reference sites, resolved after all files)
        local q = parse_query(lang, spec.calls)
        if q then
            -- (the calls query COMPILED to a per-node matcher when it can be — cartograph.tsquery, equal to
            -- iter_matches row for row by tools/experiments/tsquery_oracle.lua; CART-1659)
            for caps in require('cartograph.tsquery').iter(q, spec.calls, tsroot, src, MATCH_OPTS, pre) do
                local calln, namen = caps.call, caps.name
                -- context skip: constructs that merely LOOK like calls
                -- (C++ constructor member-initializers: count(count))
                if calln and spec.call_skip_within then
                    local a, hops = calln:parent(), 0
                    while a and hops < 3 do
                        if spec.call_skip_within[a:type()] then
                            calln = nil
                            break
                        end
                        a = a:parent()
                        hops = hops + 1
                    end
                end
                -- positional skip: a list that only LOOKS like an application
                -- because of the syntax (scheme: a define/lambda's parameter
                -- list `(f x)` is not a call to f — it was the self-caller bug)
                if calln and spec.skip_call and spec.skip_call(calln, src) then
                    calln = nil
                end
                if calln and namen
                    and not (spec.call_skip or {})[node_text(namen, src)] then
                    local full = name_text(namen, src)
                    -- ★ A LITERAL KEY IS THE MEMBER where the language says so (CART-0470): lua's `H['b'](x)` is
                    -- `H.b(x)`, but keyed by its text it named no def and was stamped external no-def. Rewritten
                    -- HERE, before qualification, so every pass below sees the dotted spelling it already handles
                    if spec.bracket_literal_member and spec.dynamic_callee_types and spec.dynamic_callee_types[namen:type()] then
                        full = M._bracket_member(namen, src) or full
                    end
                    -- ★★ THE VERB IS THE SOURCE'S NAME, NOT THE RESOLUTION KEY.
                    -- `callee` is derived below by taking `full`'s last `[%w_]+`
                    -- run, and `full` is REWRITTEN by qualify_call — so a spec
                    -- that appends anything non-identifier destroys the verb.
                    -- MEASURED: erlang keys a call `ejabberd_hooks.add/5` so the
                    -- arity is identity, and 98.6% of its callees became BARE
                    -- NUMBERS (`1` x16035, `2` x13453). Resolution never noticed
                    -- because it reads `full`; the inventory, the lints and
                    -- greenspun all read `callee`. Captured BEFORE qualification,
                    -- which is what this file's own comment below already says the
                    -- two fields are for.
                    local rawfull = full
                    -- method-ness reads the SOURCE text: a receiver-aware
                    -- rewrite below must not shift the implicit-self arg
                    local method = full:find(':') ~= nil
                    -- receiver-aware qualification: a $this->/self:: call
                    -- names a method of the ENCLOSING class, so the spec
                    -- may rewrite the resolution key to Class::name —
                    -- exact match beats every tail fallback; inheritance
                    -- still falls through to tails
                    -- (6th: the qualification's MECHANISM, CART-0695 — binder / self / super / ctor / written)
                    local qhedge, qdefer, qqual, qcls, qhow
                    if spec.qualify_call then
                        local q, h, d, qn, qc, hw = spec.qualify_call(calln, full, src, jvt_sm)
                        full, qhedge, qdefer, qqual, qcls = q or full, h, d, qn, qc
                        qhow = q and hw or nil
                    end
                    -- the receiver's CLASS as a side fact (cpp, CART-2111): read by the `recv` pass, never a key here
                    local rcls, rfld
                    if spec.recv_class then
                        local rc, rh, rf = spec.recv_class(calln, src, jvt_sm)
                        if rc then rcls, qhow = rc, qhow or rh end
                        rfld = rf
                    end
                    -- ★ A STRING RECEIVER MAKES IT THE STDLIB'S (CART-1062): `('%s'):format(x)` keys `string.format`,
                    -- which the spec's stdlib prefixes answer as external — instead of the name-match landing it on
                    -- the one project def called `format` (4,330 of them did, on terraform's FUNCS.format)
                    if method and spec.string_receiver then
                        local mem = rawfull:match(':([%w_]+)$')
                        -- the method name is already TEXT here: the hook needs no tree call to reject a non-string one
                        if mem and spec.string_receiver(namen, src, mem, spec._profile) then full = 'string.' .. mem end
                    end
                    -- ★ AND A PACKAGE-BOUND RECEIVER BECOMES ITS PACKAGE. `_.map()`
                    -- keys `lodash.map`, which is what the L2 profile's namespace
                    -- set and its member check are keyed by — so the npm surface
                    -- becomes reachable for a binding that is NOT the package name,
                    -- which was the gap that made `_` (819 calls on ghost) and
                    -- friends unresolvable however good the surface was.
                    -- ⚠ AFTER `rawfull`, DELIBERATELY: `callee` is derived from the
                    -- UNQUALIFIED name, and deriving it from a rewritten `full` is
                    -- what turned 98.6% of erlang's callees into arity digits an
                    -- hour ago. The verb is the source's; the key is ours.
                    -- ⚠ ONLY WHEN THE PROFILE CONFIRMS THE MEMBER. An
                    -- unconditional rewrite replaces a key that MIGHT have
                    -- name-matched a project definition with one that certainly
                    -- will not — measured: jquery fell 37.3% -> 36.1% before this
                    -- gate, because its bindings name packages the profile does
                    -- not model. The rewrite must ADD a resolution, never trade one.
                    -- (the FILE's profile on a polyglot root — its boundary's, CART-2108; else the one active)
                    local fprof = (bounds and spec._profile) or active_profile
                    local pb = pkgbinds[file]
                    if pb and next(pb) and fprof and fprof.sigs then
                        local r, mem = full:match('^([%w_$]+)%.([%w_$]+)$')
                        local pkg = r and pb[r]
                        if pkg and fprof.sigs[pkg .. '.' .. mem] then
                            full = pkg .. '.' .. mem
                        end
                    end
                    -- and the BARE form a destructured import leaves behind:
                    -- `expect(x)` after `const {expect} = require('chai')`. Same
                    -- gate, and it has to be the same gate — the local name is
                    -- ordinary and often shadows something, so the profile
                    -- confirming the member is the whole warrant.
                    local mb = membinds[file]
                    if mb and next(mb) and fprof and fprof.sigs then
                        local key = full:match('^[%w_$]+$') and mb[full]
                        if key and fprof.sigs[key] then full = key end
                    end
                    -- the inventory names the VERB (lint configs match on it);
                    -- the full expression text drives resolution. A dynamic
                    -- callee keeps its sigil: `→ $op` says what it is
                    local dynamic = spec.dynamic_callee_types
                        and spec.dynamic_callee_types[namen:type()] or nil
                    -- ★ A CALL WHOSE TARGET IS COMPUTED ELSEWHERE THAN ITS NAME NODE (CART-1129): erlang's
                    -- `Mod:start(Host)` captures the atom `start` as @name — its type says nothing — and the
                    -- COMPUTED part is the module, on the parent `remote`. Left undeclared, the bare name went to
                    -- the name resolver: 270 of 519 such calls on ejabberd "resolved", each to a wrong same-named
                    -- function (ejabberd_auth:183 `M:start(Host)` -> ejabberd_auth:start/2, its own enclosing fn).
                    if not dynamic and spec.dynamic_call and spec.dynamic_call(calln, src) then dynamic = true end
                    -- A LITERAL KEY TAKES IT BACK TO STATIC (CART-0345):
                    -- `handlers['init']()` names its member in the source, so
                    -- claiming the graph cannot see it would be a false negative
                    -- fact. The key is the LAST named child. Only consulted when
                    -- the spec declares the set, so php's `$op()` is untouched.
                    if dynamic and spec.dynamic_callee_static_key then
                        local nk = namen:named_child_count()
                        local key = nk > 0 and namen:named_child(nk - 1) or nil
                        if key and spec.dynamic_callee_static_key[key:type()] then
                            dynamic = nil
                        end
                    end
                    local callee = dynamic and full
                        or rawfull:match('([%w_]+)$') or rawfull
                    local sp = pos_of(calln)
                    local encl = in_function(calln, spec, ifmemo)
                    local is_top = encl == nil
                    if spec.is_top then is_top = spec.is_top(calln, src) end
                    local args, argv = {}, {}
                    local aval -- (CART-2158: argument index -> 'f:<module file>' | 'c:<callee range>' | 'p:<param index>')
                    if method then
                        args[1] = ''
                        argv[1] = { k = 'expr' }
                    end
                    -- ⚠⚠ THE FIELD NAME IS NOT UNIVERSAL, and assuming it was
                    -- made an entire language's arguments invisible. erlang's
                    -- `call` node holds them in `args`, so `field('arguments')`
                    -- found nothing and EVERY erlang call recorded ZERO
                    -- arguments — `ejabberd_hooks:add(A,B,C)` included. Nothing
                    -- errored: argv consumers simply concluded "no literal
                    -- arguments here", which is why greenspun's registry
                    -- discovery proposed almost nothing on a corpus built out of
                    -- registry idioms (CART-0799).
                    local argsn = calln:field(spec.call_args_field or 'arguments')[1]
                    -- @langs-ok lua's sugar call forms `f"s"` / `f{...}`, which only lua's grammar admits
                    if argsn and (argsn:type() == 'string' or argsn:type() == 'table_constructor') then
                        local v = argsn:type() == 'string'
                            and node_text(argsn, src):gsub('^["\']', ''):gsub('["\']$', '') or ''
                        args[#args + 1] = v
                        argv[#argv + 1] = v ~= '' and { k = 'lit', v = v } or { k = 'expr' }
                        tsutil.arg_range(argv[#argv], argsn, sp.start.line)
                        argsn = nil
                    end
                    local argnodes
                    if not argsn then
                        -- bash: arguments are repeated `argument:` fields
                        -- on the command itself, no container node
                        local fa = calln:field('argument')
                        if fa and #fa > 0 then argnodes = fa end
                    end
                    local arg1n
                    for _, a in (argsn and argsn.child and inext)
                        or (argnodes and ipairs(argnodes)) or NOOP,
                        argnodes or argsn, argnodes and 0 or -1 do
                        if a:named() and not tsutil.is_comment(a) then
                            -- KEYWORD arguments: unwrap to the VALUE node
                            -- (classified exactly like a positional) and
                            -- remember the name — f(callback=handler) is
                            -- dispatch testimony regardless of slot, and
                            -- sink tables may index by name (MaD's
                            -- Argument[name:]). Position semantics: kw
                            -- entries don't occupy a positional index.
                            local kw
                            local t0 = a:type()
                            if t0 == 'keyword_argument' then -- python
                                local nf = a:field('name')[1]
                                local vf = a:field('value')[1]
                                if nf and vf then
                                    kw = node_text(nf, src)
                                    a = vf
                                end
                            elseif t0 == 'pair' then -- ruby kwargs
                                local kf = a:field('key')[1]
                                local vf = a:field('value')[1]
                                if kf and vf then
                                    kw = node_text(kf, src):gsub(':$', '')
                                    a = vf
                                end
                            elseif t0 == 'argument' then -- php wraps each arg
                                -- PHP 8 named: (argument name: (name) value)
                                local nf = a:field('name')[1]
                                if nf and a:named_child_count() > 1 then
                                    kw = node_text(nf, src)
                                    a = a:named_child(a:named_child_count() - 1) or a
                                else
                                    a = a:named_child(0) or a
                                end
                            end
                            local nargv = #argv
                            -- the FIRST positional argument's NODE, kept for the
                            -- import fold below (CART-0944): the `args` slot it
                            -- produces is empty for a computed path, and the fold
                            -- needs the tree, not the empty string
                            if #args == 0 and not kw then arg1n = a end
                            local t = a:type()
                            -- ★★ A LANGUAGE MAY NAME ITS OWN ARGUMENT KINDS. The
                            -- chain below tests grammar node types by hand
                            -- (`string`, `identifier`, ...), which silently
                            -- classifies everything a language spells differently
                            -- as an opaque `expr`. erlang's ATOM is a literal —
                            -- `ejabberd_hooks:add(remove_user, ...)` has a
                            -- constant first argument — and its VAR is a local;
                            -- neither type appears here, so every erlang key read
                            -- as an expression and registry discovery found
                            -- nothing on a corpus made of registries (CART-0799).
                            local ak = spec.arg_kinds and spec.arg_kinds[t]
                            -- ★★ AN ARGUMENT KIND MAY BE A DECISION, NOT A LABEL
                            -- (CART-0812). erlang's `macro_call_expr` covers both
                            -- `?MODULE` — whose value is the file itself, knowable
                            -- with no preprocessor at all — and `?NS_MAM_2`, whose
                            -- value lives in a library the tree does not contain.
                            -- One node type, two answers, so the spec computes it
                            -- rather than naming it. A function returns (kind,
                            -- value); anything else keeps the plain table form.
                            local akv, akval
                            if type(ak) == 'function' then
                                ak, akv, akval = ak(a, src, file)
                            end
                            if ak == 'macro' then
                                -- the NAME is the fact; the VALUE is present only
                                -- when a distilled vocabulary states it, and it
                                -- stays on a `macro` slot rather than becoming a
                                -- `lit` — the source did not say it, a library did
                                args[#args + 1] = akval or ''
                                argv[#argv + 1] = { k = 'macro', name = akv,
                                    v = akval }
                            elseif ak == 'lit' and akv then
                                args[#args + 1] = akv
                                argv[#argv + 1] = { k = 'lit', v = akv }
                            elseif ak == 'lit' then
                                -- a quoted atom carries its quotes in the source
                                local v = node_text(a, src):gsub("^'", ""):gsub("'$", "")
                                args[#args + 1] = v
                                argv[#argv + 1] = { k = 'lit', v = v }
                            elseif ak == 'local' then
                                args[#args + 1] = ''
                                argv[#argv + 1] = { k = 'local', name = node_text(a, src),
                                    l = select(1, a:range()) } -- (erlang's var: no scope model, so never `bound`)
                            elseif t == 'list_splat' or t == 'dictionary_splat'
                                or t == 'spread_element'
                                or t == 'splat_argument'
                                or t == 'variadic_unpacking' then
                                -- spread DESTROYS positional knowledge for
                                -- everything after it — consumers must not
                                -- silently mis-index (knowledge lattice)
                                args[#args + 1] = ''
                                argv[#argv + 1] = { k = 'spread' }
                            elseif t == 'class_literal' then
                                -- java `X.class` — carry the named TYPE so a
                                -- generic `Class<T>` return can bind T = X in
                                -- the return-type rounds (resolve_returns)
                                local ti = a:named_child(0)
                                args[#args + 1] = ''
                                argv[#argv + 1] = { k = 'class',
                                    -- @langs-ok `type_identifier` in a typed-argument position; the grammars lacking it are untyped or name types differently, and this arm only fires where the spec supplies a typed arg
                                    v = ti and ti:type() == 'type_identifier'
                                        and node_text(ti, src) or nil }
                            elseif t == 'string' or t == 'string_literal'
                                or t == 'encapsed_string' -- php "..."
                                or (spec.lit_strings or {})[t] then -- (a spec's own string types: go's, CART-0826)
                                -- interpolated string (typed-strings v1):
                                -- k='lit' must mean KNOWN — "$var" IS the
                                -- variable, "lead $x…" only proves a PREFIX
                                local exp
                                for _, sc2 in inext, a, -1 do
                                    if sc2:named() and not STR_PARTS[sc2:type()] then
                                        exp = sc2
                                        break
                                    end
                                end
                                if exp then
                                    local txt = node_text(a, src)
                                    local asr, asc = a:range()
                                    local esr, esc = exp:range()
                                    local head = esr == asr
                                        and txt:sub(2, esc - asc) or nil
                                    local lone = txt:gsub('^["\']', '')
                                        :gsub('["\']$', '')
                                        :match('^%${?([%w_]+)}?$')
                                    args[#args + 1] = ''
                                    if head and head ~= '' then
                                        argv[#argv + 1] = { k = 'concat',
                                            prefix = head }
                                    elseif lone then
                                        -- (a lone `$x` / `${x}` names the VARIABLE x — bash, php: a binding with no
                                        -- declaration a function could be, never the function x, CART-1929. Bound as a
                                        -- parameter is — `bound` / `bd` -2 — so the callback upgrade, the cbarg pre-scans
                                        -- and effects' callee lookup join it to no function by name)
                                        argv[#argv + 1] = { k = 'local',
                                            name = lone,
                                            l = select(1, a:range()), bound = -1, bd = -2 }
                                    else
                                        argv[#argv + 1] = { k = 'expr' }
                                    end
                                else
                                    -- ★ THE VALUE, NOT THE SPELLING (CART-2027 lua, CART-2051 every grammar): the
                                    -- delimiters the grammar marks off, its marked escapes decoded; an escape with no
                                    -- fixed value here (`\u`, `\x`, a version's) is no known value — an expression
                                    local dv = string_lit_value(a, src, spec)
                                    if dv then
                                        args[#args + 1] = dv
                                        argv[#argv + 1] = { k = 'lit', v = dv }
                                    else
                                        args[#args + 1] = ''
                                        argv[#argv + 1] = { k = 'expr' }
                                    end
                                end
                            elseif SCALAR_LIT[t] then
                                -- boolean/nil/number literals: the FLAG
                                -- pattern (f(x, true)) — dischargeable
                                -- against param-guarded writes (e.gp)
                                args[#args + 1] = ''
                                argv[#argv + 1] = { k = 'scalar', v = node_text(a, src) }
                            elseif t == 'identifier' then
                                args[#args + 1] = ''
                                local an = node_text(a, src)
                                -- (BOUND at its own site — a param / local the scope model sees there: the callback upgrade
                                -- joins it to no function by name but the def its binder declares, M._bound_value — CART-1598)
                                local bnd, bate = M._bound_value(an, a)
                                -- (and the binder's TYPE where the spec's scope model knows it — `svc := &checkoutService{}`
                                -- -> checkoutService: what a registration call registers, CART-2322)
                                argv[#argv + 1] = { k = 'local', name = an, l = select(1, a:range()), bound = bnd, bate = bate, bd = M._binder(an, a),
                                    ty = spec.arg_type and spec.arg_type(a, src, jvt_sm) or nil }
                                if spec.arg_value then
                                    local av = spec.arg_value(a, src, jvt_sm)
                                    local s1
                                    if av and av.own then s1 = 'f:' .. file
                                    elseif av and av.param then s1 = 'p:' .. av.param .. ':' .. av.owner
                                    elseif av then
                                        local mv = M._modval(av, spec, file, importable, root, tp)
                                        s1 = mv and (mv[1] and ('f:' .. mv[1]) or ('c:' .. mv[2])) or nil
                                    end
                                    if s1 then aval = aval or {}; aval[#argv] = s1 end
                                end
                            elseif t == 'function_definition' or t == 'lambda' then
                                args[#args + 1] = ''
                                local ar, ac = a:start()
                                argv[#argv + 1] = { k = 'func',
                                    to = ANON_AT[file .. '\31' .. (ar * 4096 + ac)] }
                            elseif t == 'variable_name' then -- php $var
                                args[#args + 1] = ''
                                argv[#argv + 1] = { k = 'local',
                                    name = node_text(a, src):gsub('^%$', ''),
                                    l = select(1, a:range()) }
                            elseif t == 'binary_expression'
                                and a:field('left')[1]
                                and a:field('left')[1]:type():find('string') then
                                -- 'prefix_' . x — the key is a PREFIX FAMILY
                                local pre = node_text(a:field('left')[1], src)
                                    :gsub('^["\']', ''):gsub('["\']$', '')
                                args[#args + 1] = ''
                                argv[#argv + 1] = { k = 'concat', prefix = pre }
                            elseif (t == 'dot_index_expression' or t == 'bracket_index_expression') and tsutil.lua_field_root(a, src) then
                                -- a FIELD PATH rooted in a name — `w.order`, `S[k].x`: its root and first field, so a
                                -- builtin that mutates the argument writes that name's field (CART-1560; the helper
                                -- lives in tsutil because this function is at LuaJIT's 60-upvalue limit)
                                -- (`name` = the dotted path from the root, never `v`: argv.str reads v as a LITERAL)
                                local froot, _, path = tsutil.lua_field_root(a, src)
                                args[#args + 1] = ''
                                argv[#argv + 1] = { k = 'field', name = path, bd = M._binder(froot, a) }
                            elseif spec.arg_field and spec.arg_field(a, src) then
                                -- (the same FIELD PATH in another grammar, its own hook: python's `servicer.ListRecommendations`,
                                -- grpc's generated adder naming the method it registers, CART-2324)
                                local froot, _, path = spec.arg_field(a, src)
                                args[#args + 1] = ''
                                argv[#argv + 1] = { k = 'field', name = path, bd = M._binder(froot, a) }
                            elseif t == 'table_constructor' then
                                -- `{ … }` — a table this call's argument list MAKES: fresh, so a write into it (setmetatable's) is
                                -- the call's own business, never module state (CART-1547)
                                args[#args + 1] = ''
                                -- (its simple `key = name` fields, `k=v;k=v` in `prefix` — never `v`, which argv.str reads as the
                                -- literal; prefix is read only for concat — an INSTALLER's shared table built inline —
                                -- `require('part')({ tx = tx, … })` — names what each member IS, CART-1681)
                                local fv = {}
                                for _, fld in tsutil.inamed, a, -1 do
                                    local fk, fvv = fld:field('name')[1], fld:field('value')[1]
                                    if fk and fvv and fk:type() == 'identifier' and fvv:type() == 'identifier' then -- @langs-ok lua table_constructor fields
                                        fv[#fv + 1] = node_text(fk, src) .. '=' .. node_text(fvv, src)
                                    end
                                end
                                local fs = table.concat(fv, ';')
                                argv[#argv + 1] = { k = 'ctor', prefix = #fs > 0 and #fs <= 4096 and fs or nil }
                            elseif spec.arg_table and spec.arg_table(a, src) then
                                -- (the same table shape in another grammar, its own hook: js's object literal, CART-2326)
                                local fs = table.concat(spec.arg_table(a, src), ';')
                                args[#args + 1] = ''
                                argv[#argv + 1] = { k = 'ctor', prefix = #fs > 0 and #fs <= 4096 and fs or nil }
                            else
                                local cname = callable_arg(a, src)
                                args[#args + 1] = ''
                                argv[#argv + 1] = cname
                                    and { k = 'callable', name = cname }
                                    or { k = 'expr' }
                            end
                            if kw and #argv > nargv then
                                argv[#argv].kw = kw
                            end
                            if #argv > nargv then tsutil.arg_range(argv[#argv], a, sp.start.line) end
                        end
                    end
                    -- an import call also emits the module edge — with
                    -- the LOCAL it binds, when the spec can read it
                    -- (requalification needs to know which name means
                    -- which module)
                    -- ★ A COMPUTED PATH BUILT FROM SET-ONCE STRINGS IS STILL A
                    -- PATH (CART-0944). `args[1]` is empty for anything the
                    -- argument reader classified as an expression, which is where
                    -- `require(path .. "power")` landed -- 93 sites in se, 14.1%
                    -- of the factorio reference corpus, all of them a file-scope
                    -- `local path = "<literal>"` plus a literal tail. The fold is
                    -- constfold's own gate applied one pass EARLIER, so the
                    -- resulting edge is exactly the one the literal spelling would
                    -- have produced -- and is NOT hedged, for the same reason a
                    -- folded `k='lit'` argument is not: the set-once gate is the
                    -- soundness claim, and marking these `inferred` would put a ~
                    -- on a path the file states outright in two pieces.
                    if spec.import_call and full == spec.import_call then
                        local p1 = import_path(args, arg1n, src, spec,
                            constDefs[file])
                        local target = p1
                            and spec.resolve_import(p1, importable, file, root, nil, tp)
                        if target and target ~= file then
                            local ibind = spec.import_bind and spec.import_bind(calln, src) or nil
                            local pt = calln:parent()
                            local ptt = pt and pt:type() or ''
                            edges[#edges + 1] = { from = file, to = target, kind = 'import',
                                at = { pos_of(arg1n or calln) }, -- the path argument (CART-1122)
                                bind = ibind,
                                -- (the binder the bound name has there: an alias reaches only calls through THAT binder, CART-2157)
                                bk = ibind and M._bind_key(ibind, calln) or nil,
                                sideeffect = (ptt == 'chunk' or ptt == 'block'
                                    or ptt:find('expression_statement')) and true or nil }
                        end
                    end
                    -- custom loader verbs (mantis require_api): the spec
                    -- recognizes loader-SHAPED names with a source-file
                    -- literal; the edge is name-matched, so it carries ~
                    local pl = spec.import_call_like
                        and import_path(args, arg1n, src, spec, constDefs[file])
                    if pl and spec.import_call_like(full, pl) then
                        local target = spec.resolve_import(pl, importable, file, root, nil, tp)
                        if target and target ~= file then
                            -- (via: WHY it is hedged — a loader recognised by its NAME, CART-2126)
                            edges[#edges + 1] = { from = file, to = target,
                                kind = 'import', inferred = true, via = 'loader-name', at = { pos_of(arg1n or calln) } }
                        end
                    end
                    -- instance chain `root.field.method()`: the root's TYPE and
                    -- the field name (see chain_root) — resolve_field_chain looks
                    -- the field's type up in the global field map.
                    local chroot, chfield
                    if spec.chain_root then
                        chroot, chfield = spec.chain_root(calln, src)
                    end
                    -- (a BARE callee BOUND at its site — a local / param the scope model sees there — is a call through
                    -- that binding: no function of its name but the def the binder declares. Only where a bare call CAN
                    -- go through a local — the languages declaring fn_locals; ruby / java / php call a method or a
                    -- function by name; and lua, whose forward declaration IS the later def — CART-1602 — once its
                    -- binders said which are no value of their own, `byname`: CART-1651)
                    local cb, cbe, cba, cfree, cin
                    if (spec.fn_locals or spec.bound_names_shadow) and not method and (full == nil or full == callee) and namen then
                        cb, cbe, cba = M._bound_value(callee, namen)
                        -- (FREE: no binder at all in any enclosing scope — true or absent, a flag; CART-2128)
                        if cb == nil and spec.free_names_skip_locals and M._binder(callee, namen) == -1 then cfree = true end
                        -- (bound in an INNER scope — a block, a function — not at the file's outermost one: the binders
                        -- fn.locals may miss, CART-2146. A file-level `local assert = assert` keeps its stdlib reading)
                        if cb ~= nil then local bd = M._binder(callee, namen); if bd and bd < -1 then cin = true end end
                    end
                    local c = { callee = callee, args = args, argv = argv, cb = cb, cbe = cbe, cba = cba, cfree = cfree, cin = cin,
                        crk = (full and full ~= callee and namen) and M._root_key(calln:field('name')[1]) or nil,
                        -- (a flag is true or absent, never false: the cache's segment stores flags as bits, so a false
                        -- came back absent and a warm call was another record than the cold one, CART-1844)
                        file = file, line = sp.start.line, method = method or nil,
                        full = full ~= callee and full or nil,
                        chainroot = chroot, chainfield = chfield,
                        dynamic = dynamic,
                        hedge = qhedge, -- hedged qualification: edge gets ~
                        rt = qdefer -- receiver typed by ANOTHER call's return:
                        -- the return-type rounds settle it (java: qualify_call's
                        -- defer). Z1b: a set-once local const bound to a call
                        -- (`const x = C.init(); x.m()`) records the determining
                        -- call's position via local_ret ([[cartograph-local-type-inference]]).
                            or (spec.local_ret and spec.local_ret(calln, src)) or nil,
                        qualifier = qqual, -- @Qualifier bean name on the
                        -- receiver field (resolve_interface narrows on it)
                        qcls = qcls, -- the class AS WRITTEN that the key names (php, CART-0735: the class veto)
                        qhow = qhow, -- how qualify_call keyed it: `recv` vs `base` provenance (CART-0695)
                        rcls = rcls, -- the receiver's class (cpp spec.recv_class): the `recv` pass's key (CART-2111)
                        -- the NESTED-CLASS PATH of the class the key names (java, CART-1077): the same-file path pick
                        cpath = qhow and spec.call_path and spec.call_path(calln, src, qhow, full, qcls, jvt_sm) or nil,
                        rfld = rfld, -- a FIELD receiver: owner class \31 field \31 operator, typed via data.fieldtypes (CART-2112)
                        at = pos_of(namen), -- callee token range: relink
                        -- rebuilds edges at full fidelity, not line-anchored
                        -- identifier receiver (`x.foo`): the local name, for
                        -- ADDITIVE ctor-typing (rescoped R5). `full` stays bare
                        -- so the file-local heuristic is untouched.
                        recv = spec.recv_local and spec.recv_local(calln, src) or nil,
                        -- leftmost id of a DEEP receiver chain (`std.mem.eql` →
                        -- "std") — complements recv (single-id only); the
                        -- std-alias disposition keys either as the call root.
                        recvroot = spec.recv_root and spec.recv_root(calln, src) or nil,
                        -- full receiver-chain text (`std.mem.eql` → "std.mem"):
                        -- the mint pass rebuilds the canonical std symbol from it.
                        recvpath = spec.recv_path and spec.recv_path(calln, src) or nil,
                        -- multi-level chain `root.Type.method()`: the PascalCase
                        -- segment right before the method (its type namespace),
                        -- persisted for the additive chain post-pass. Bare `full`
                        -- untouched, so the same-file tail path (which already
                        -- resolves same-file chains) is unchanged.
                        chainty = spec.chain_type and spec.chain_type(calln, src) or nil,
                        top = is_top or nil }
                    -- (the RECEIVER's module, where it is one: a module file, or the callee range of the call that produces
                    -- it — the loader chain `require('x').load().f()` / `local A = load(); A.f()`, CART-1406)
                    if spec.receiver_value then
                        local mv = M._modval(spec.receiver_value(calln, src, jvt_sm), spec, file, importable, root, tp)
                        if mv then c.rmod, c.rcall = mv[1], mv[2] end
                    end
                    c.aval = aval
                    -- (a call that runs only under a param predicate: effects discharge it per call site, CART-1567)
                    if spec.guards and encl then c.gp = M._call_gp(calln, src, spec.guards, encl) end
                    calls[#calls + 1] = c
                    local indirect = (spec.indirect_calls or {})[callee]
                    indirect = indirect and args[indirect + (method and 1 or 0)]
                    indirect = indirect ~= '' and indirect or nil
                    c.indirect = indirect
                    pending[#pending + 1] = { call = c, file = file, full = full,
                        indirect = indirect,
                        at = pos_of(namen), encl = encl and pos_of(encl) }
                end
            end
        end
        -- bare no-paren calls (the open ceiling): identifiers that are
        -- implicit-self method calls, keyed through qualify_call (R2 → Owner#m)
        -- like any other call. No args (a bare call takes none), method=false.
        if spec.scan_bare_calls then
            for _, bc in ipairs(spec.scan_bare_calls(tsroot, src)) do
                local id, name = bc.node, bc.name
                if not (spec.call_skip or {})[name] then
                    local full, qhedge, qhow = name, nil, nil
                    if spec.qualify_call then
                        local qk, h, _, _, _, hw = spec.qualify_call(id, name, src, jvt_sm)
                        full, qhedge, qhow = qk or name, h, qk and hw or nil
                    end
                    local sp = pos_of(id)
                    local encl = in_function(id, spec, ifmemo)
                    local is_top = encl == nil
                    if spec.is_top then is_top = spec.is_top(id, src) end
                    local c = { callee = name, args = {}, argv = {},
                        file = file, line = sp.start.line,
                        full = full ~= name and full or nil, hedge = qhedge, qhow = qhow,
                        at = pos_of(id), top = is_top or nil, bare = true }
                    calls[#calls + 1] = c
                    pending[#pending + 1] = { call = c, file = file, full = full,
                        at = pos_of(id), encl = encl and pos_of(encl) }
                end
            end
        end
        -- ★ A FUNCTION PASSED AS A VALUE (CART-1132): erlang's `fun f/N` names a function of THIS module without
        -- calling it — `lists:map(fun pp/2, …)`, `[fun handler/7]`. It minted nothing, so the function had no caller:
        -- 47 of the 76 dead-function findings left on ejabberd after the export fix. Collected here and minted after
        -- the resolution loop, the callback convention (a hedged ref from the enclosing fn, a reg at module level).
        if spec.fun_refs then
            for _, r in ipairs(spec.fun_refs(tsroot, src)) do
                funrefs[#funrefs + 1] = { file = file, key = r.key, at = pos_of(r.node) }
            end
        end
        if spec.callback_refs then
            for _, r in ipairs(spec.callback_refs(tsroot, src)) do
                cbrefs[#cbrefs + 1] = { file = file, name = r.name, at = pos_of(r.node), cond = r.cond }
            end
        end
        -- R4 `super` keyword: emit a call resolved by resolve_ruby_ancestors
        -- (superx path) to the ANCESTOR's same-named method. full=nil so the
        -- main loop leaves it unresolved (and sets c.fn); it never self-matches
        -- the enclosing method.
        if spec.scan_super then
            for _, s in ipairs(spec.scan_super(tsroot, src)) do
                local sp = pos_of(s.node)
                local encl = in_function(s.node, spec, ifmemo)
                local c = { callee = 'super', args = {}, argv = {}, file = file,
                    line = sp.start.line, at = pos_of(s.node),
                    superx = { cls = s.cls, member = s.member, sing = s.sing } }
                calls[#calls + 1] = c
                pending[#pending + 1] = { call = c, file = file, full = 'super',
                    at = pos_of(s.node), encl = encl and pos_of(encl) }
            end
        end
        -- @import module binding: `const NAME = @import("f.zig")` is a
        -- builtin_function (not a captured call), so scan for it and emit the
        -- module edge with its alias — resolve_module_alias resolves the
        -- `NAME.member()` calls against it (same edge shape as import_call).
        if spec.scan_imports and spec.resolve_import then
            for _, imp in ipairs(spec.scan_imports(tsroot, src)) do
                local target = spec.resolve_import(imp.path, importable, file, root, nil, tp)
                if target and target ~= file then
                    edges[#edges + 1] = { from = file, to = target,
                        kind = 'import', bind = imp.alias, inferred = true, lazy = imp.lazy }
                end
            end
        end
        -- std-alias bindings (zig): a per-file name-set bound to the standard
        -- library (`const assert = std.debug.assert`), consumed by the
        -- resolve_std_alias disposition pass ([[cartograph-stdlib-profile]]).
        if spec.std_aliases then
            local set = spec.std_aliases(tsroot, src)
            if next(set) then
                data.stdaliases = data.stdaliases or {}
                data.stdaliases[file] = set
            end
        end
        -- struct field types (zig): a file-tagged side-table typename→field→type
        -- for resolve_field_chain (instance chains `root.field.method()`)
        if spec.scan_fields then
            for _, f in ipairs(spec.scan_fields(tsroot, src)) do
                data.fieldtypes = data.fieldtypes or {}
                data.fieldtypes[#data.fieldtypes + 1] = { typename = f.typename,
                    field = f.field, ftype = f.ftype, file = file, ptr = f.ptr } -- (ptr: cpp's pointer depth, CART-2112)
            end
        end
        -- type references (java fields, CART-0697): the type graph a cycle lint reads — never a resolver input
        if spec.scan_typerefs then
            for _, r in ipairs(spec.scan_typerefs(tsroot, src)) do
                data.typerefs = data.typerefs or {}
                data.typerefs[#data.typerefs + 1] = { typename = r.typename, field = r.field, refs = r.refs,
                    static = r.static, file = file,
                    -- (the entity model, CART-2120: JPA relation + mappedBy, Lombok exclusions / generated methods)
                    jpa = r.jpa, mappedby = r.mappedby, xeq = r.xeq, xts = r.xts, lombok = r.lombok }
            end
        end
        -- type aliases (cpp typedef / using, CART-2114): the recv pass and its veto read a receiver's class through them
        if spec.scan_aliases then
            for _, a in ipairs(spec.scan_aliases(tsroot, src)) do
                data.typealiases = data.typealiases or {}
                data.typealiases[#data.typealiases + 1] = { alias = a.alias, target = a.target, ptr = a.ptr, file = file }
            end
        end
    end

    local cunparsed = {}

    -- container SFCs: the injection queries hand back host-language
    -- trees at absolute positions — script regions get the full pass,
    -- template expression trees the call pass (the id pass walks both
    -- later). Missing grammar → an opaque frontier module, like *.min.js.
    local function extract_container(file, clang, src)
        local okp, parser = pcall(vim.treesitter.get_string_parser, src, clang)
        if not okp then
            no_parser[clang] = true
            nodes[#nodes + 1] = { id = file, name = file, kind = 'module',
                file = file, unparsed = true, noparser = clang, order = -1,
                range = { start = { line = 0, char = 0 }, ['end'] = { line = 0, char = 0 } } }
            cunparsed[#cunparsed + 1] = file
            return
        end
        local regions, injfailed = container_trees(parser, clang)
        regions = regions or {}
        local croot = parser:trees()[1]:root()
        stamp(file)
        -- ★ THE CONTAINER PARSED AND ITS EMBEDDED CODE DID NOT, so the module
        -- node is REAL (it has a true range) and carries the frontier flag: for
        -- every consumer of `unparsed` the meaning is "do not expect this file's
        -- code to resolve", which is exactly true here. Slightly over-claiming —
        -- the template WAS read — and over-claiming in the sound direction, which
        -- is the charter's rule when the choice is between knowing less than we
        -- do and appearing to know more.
        nodes[#nodes + 1] = { id = file, name = file, kind = 'module', file = file,
            range = pos_of(croot), order = -1,
            unparsed = injfailed or nil }
        if injfailed then cunparsed[#cunparsed + 1] = file end
        -- which regions are <script>? (the rest are template expressions)
        local scripts = {}
        local cq = parse_query(clang, '(script_element (raw_text) @s)')
        if cq then
            for _, n in cq:iter_captures(croot, src, 0, -1) do
                local s, _, e = n:range()
                scripts[#scripts + 1] = { s = s, e = e }
            end
        end
        local regdfs = {}
        for ri, r in ipairs(regions) do
            local script = false
            for _, x in ipairs(scripts) do
                if r.s >= x.s and r.s <= x.e then script = true break end
            end
            -- per-REGION df registry: regions are separate trees, and
            -- node ids alias across trees
            regdfs[ri] = {}
            if script then
                extract_defs(file, r.lang, r.spec, src, r.root, regdfs[ri])
            end
            extract_calls(file, r.lang, r.spec, src, r.root)
        end
        if fnRanges[file] or varFiles[file] then
            local buf = mention_buf(M.spec.javascript)
            for ri, r in ipairs(regions) do
                collect_mentions(buf, r.root, src, r.spec, regdfs[ri],
                    opts and opts.legacy_df)
            end
            buf.m = table.concat(buf.parts)
            buf.parts, buf.nidx = nil, nil
            mentions[file] = buf
        end
        -- the template as ONE visible block row (a jump target): its
        -- extent is the top-level markup that isn't script/style
        local tps, tpe
        for _, c in inext, croot, -1 do
            local t = c:type()
            if c:named() and t ~= 'script_element' and t ~= 'style_element'
                and not tsutil.COMMENT[t] then
                local s, _, e = c:range()
                if not tps or s < tps then tps = s end
                if not tpe or e > tpe then tpe = e end
            end
        end
        if tps then
            nodes[#nodes + 1] = { id = uid(('%s::template@%d'):format(file, tps)),
                name = 'template', kind = 'region', file = file, order = tps,
                range = { start = { line = tps, char = 0 },
                    ['end'] = { line = tpe, char = 0 } } }
        end
    end

    -- PER-FILE WALL (CART-1056): a phase total cannot say WHICH INPUT is slow, and "narrow a
    -- performance issue down" means to a file first. Each file's wall is closed when the NEXT
    -- iteration starts (the loop body ends on a goto label, which admits no statement after it)
    -- and the last one after the loop. Off by default, like every accumulator here.
    local _pfile, _pfile_name
    for _, file in ipairs(files) do
        ANON_AT = {} -- the previous file's callback positions are dead (CART-1067)
        if _pfile then prof.files[_pfile_name] = (prof.files[_pfile_name] or 0) + (vim.uv.hrtime() - _pfile) end
        _pfile = pstart(); _pfile_name = file
        local src, rerr = tp.read_source(abs(file))
        if not src then
            -- UNAVAILABLE is not absence: the file is known to exist, we simply
            -- could not read it. Dropping it would delete its module node and
            -- silently reclassify every call into it as `external` — a
            -- CONFIDENT BOUNDARY CLAIM derived from a failure. So it lands as an
            -- opaque frontier instead, the same shape a *.min.js bundle or a
            -- missing grammar gets: visible, stamped, unparsed. ABSENT (the file
            -- vanished between the walk and the read) is a real race and stays a
            -- silent skip.
            if rerr == transport.UNAVAILABLE then
                stamp(file) -- stat still works on an unreadable file
                nodes[#nodes + 1] = { id = file, name = file, kind = 'module',
                    file = file, unparsed = true, order = -1,
                    range = { start = { line = 0, char = 0 },
                        ['end'] = { line = 0, char = 0 } } }
                cunparsed[#cunparsed + 1] = file
            end
            goto next_file
        end
        local clang = container_for(file)
        if clang then
            extract_container(file, clang, src)
            goto next_file
        end
        do
            local lang, spec = lang_for(file)
            spec = eff_spec(lang, spec, file) -- overlay pack composition (rails); the file's boundary profile (CART-2108)
            -- vendored bundles that dodge the *.min.js name (nocodb's
            -- swagger-ui-bundle.js): a line no human wrote means BUNDLE —
            -- content decides what the filename doesn't say. Opaque
            -- frontier, same as *.min.js
            if lang == 'javascript' or lang == 'typescript' then
                for line in src:sub(1, 32768):gmatch('[^\n]+') do
                    if #line > 5000 then
                        stamp(file)
                        nodes[#nodes + 1] = { id = file, name = file,
                            kind = 'module', file = file, unparsed = true,
                            order = -1, range = { start = { line = 0, char = 0 },
                                ['end'] = { line = 0, char = 0 } } }
                        cunparsed[#cunparsed + 1] = file
                        goto next_file
                    end
                end
            end
            local tsroot
            local rawtree, keepparser -- keep referenced: nodes below live
            -- only as long as their tree (and its owning parser) does
            local function parse_into()
                local _pp = pstart()
                local view = M.parse_view(lang, src)
                rawtree = raw_parse(lang, view)
                if rawtree then
                    tsroot = rawtree:root()
                    require('cartograph.parsecache').put(view, lang, rawtree, tsroot) -- (flowtype and lint reuse it)
                else
                    local okp, parser =
                        pcall(vim.treesitter.get_string_parser, M.parse_view(lang, src), lang)
                    if not okp then padd('parse', _pp) return false end
                    keepparser = parser
                    tsroot = parser:parse()[1]:root()
                end
                padd('parse', _pp)
                return true
            end
            if not parse_into() then
                -- ★ NO PARSER IS A FRONTIER, NOT AN ABSENCE (CART-2131). A host whose runtimepath lacks a grammar (an
                -- isolated XDG_DATA_HOME / NVIM_APPNAME drops every non-bundled parser) used to skip the file here: no
                -- module node, so the graph and every envelope read complete while whole languages were missing —
                -- 1,590 -> 1,414 files on this repo, dead-function 153 -> 21, said nowhere. It lands as the opaque
                -- frontier a missing container grammar already gets: visible, stamped, unparsed, naming its language
                no_parser[lang] = true
                stamp(file)
                nodes[#nodes + 1] = { id = file, name = file, kind = 'module', file = file, unparsed = true,
                    noparser = lang or '?', order = -1,
                    range = { start = { line = 0, char = 0 }, ['end'] = { line = 0, char = 0 } } }
                cunparsed[#cunparsed + 1] = file
                goto next_file
            end
            -- ★★ SOURCE REPAIR, ITERATED (CART-0439). A spec may declare a shape its
            -- grammar CANNOT parse and hand back length-preserving repaired bytes;
            -- see spec/cpp.lua's `src_repair` for the case that forced it (a macro
            -- between `class` and its name dissolves the class, every method, the base
            -- clause and the access specifiers, in one). The hook is handed the TREE,
            -- not the text, so the repair is gated on the parse being demonstrably
            -- wrong — and it costs one extra parse only for the files that are.
            -- Bounded: a repair that does not converge (v8's EXPORT_TEMPLATE_DECLARE(…)
            -- can never become a class) must not spin.
            if spec.src_repair then
                for _ = 1, 4 do
                    local fixed = spec.src_repair(tsroot, src)
                    if not fixed then break end
                    src = fixed
                    if not parse_into() then break end
                end
            end
            stamp(file)
            nodes[#nodes + 1] = { id = file, name = file, kind = 'module', file = file,
                range = pos_of(tsroot), order = -1,
                effects = spec.module_effects
                    and spec.module_effects(tsroot, src) or nil,
                -- (the file-local name it exports as its MODULE TABLE, where the language names one: what an
                -- import's `m.f` binds to, CART-1715)
                mtab = spec.module_table and spec.module_table(vim.split(src, '\n', { plain = true })) or nil,
                -- (or the `return { k = f }` literal it ends with: export key -> the local def it names, CART-2141)
                mlit = spec.module_literal and spec.module_literal(tsroot, src) or nil,
                -- (the namespace aliases it declares, `namespace i = v8::internal;` -> { i = 'v8::internal' }, CART-2174)
                nsal = spec.ns_aliases and spec.ns_aliases(tsroot, src) or nil,
                -- (the members its module table holds, any value — drop_overrides' declared set, CART-1888)
                mfld = spec.module_fields and spec.module_fields(tsroot, src, vim.split(src, '\n', { plain = true })) or nil }
            -- (a GLOBAL lazy namespace / the module's __call, read tree-wide by the lazy_global pass, CART-1619)
            if spec.module_meta then
                local mm = spec.module_meta(tsroot, src)
                if mm then nodes[#nodes].lazyg, nodes[#nodes].mcall = mm.lazyg, mm.mcall end
            end
            -- ★ THE ROOT KEYS BELOW READ THIS TREE'S SCOPE MODEL (CART-2381): tree_model is a per-tree cache built on first
            -- use, so in a file with no function def before this point M._root_key read the PREVIOUS file's model — an
            -- instance node's drk came out 'g' (global) and the module's own `M.load(…)` was marked inferred. Built once here.
            if spec.module_reexports or spec.module_instances then tree_model(tsroot, src, spec) end
            -- (a module member assigned from another table's field is a RE-EXPORT, followed by the reexport pass, CART-1149;
            -- a member assigned twice is no stable alias — the counter, as field_alias keeps one)
            if spec.module_reexports then
                local rx = spec.module_reexports(tsroot, src, vim.split(src, '\n', { plain = true }))
                if rx then
                    local m = {}
                    for _, r in ipairs(rx.list) do
                        local b = m[r.member]
                        if b then b.n = b.n + 1
                        else m[r.member] = { recv = r.recv, member = r.field, n = 1, rk = M._root_key(r.value) } end
                    end
                    nodes[#nodes].reexp = { tbl = rx.tbl, m = m }
                end
            end
            -- (a module member assigned from a CALL is an instance of that call's factory, CART-1115)
            if spec.module_instances then
                M._mint_instances(nodes, spec.module_instances(tsroot, src, vim.split(src, '\n', { plain = true })), file, pos_of,
                    exact, tail)
            end
            if spec.aperture_query then
                local aq = parse_query(lang, spec.aperture_query)
                if aq then
                    local aps
                    for cid, an in aq:iter_captures(tsroot, src, 0, -1) do
                        local cap = aq.captures[cid]
                        if cap:sub(1, 1) ~= '_' then
                            aps = aps or {}
                            aps[#aps + 1] = { rule = cap, line = (an:range()) }
                        end
                    end
                    nodes[#nodes].apertures = aps
                end
            end
            local dfreg = {}
            M._parent_reset() -- (the memoized parent() holds trees alive: one file's at a time)
            -- CART-0236: hand the confinement question to the mention walk when one
            -- is coming. The list stays empty for a file with no file-local def, and
            -- a non-empty list implies fnRanges[file] (handle_fn fills both), so the
            -- stamping pass below cannot be skipped out from under it.
            local escpend = (spec.escape_nonvalue
                and not (defs_only or dataflow_only)) and {} or nil
            local _pd = pstart()
            extract_defs(file, lang, spec, src, tsroot, dfreg, escpend)
            padd('extract_defs', _pd) -- incl. flow.build (timed separately)
            -- calls + mentions/refs are deferred entirely in the index-only / dataflow-only
            -- front-ends (they, and the resolution they feed, are the bulk that defers on-demand)
            if not (defs_only or dataflow_only) then
            -- (extract_calls runs AFTER the mention walk, which gathers its matches — CART-1659; neither reads what
            -- the other writes: calls / edges / pending vs the mention buffer)
            local callrows
            -- fusion Stage B: mentions ride the SAME tree — the id pass
            -- never parses again. df rides the same walk via dfreg
            -- (registered by extract_defs above).
            -- THE GATE IS "HAS A MENTION TARGET", not "has functions". It read
            -- `fnRanges[file]` for as long as every use edge needed an owning
            -- function, and a file with only file-scope vars therefore never
            -- had its mentions collected -- so the fix in reduce_mentions
            -- (attribute to the module) would have been dead code for exactly
            -- the files that carry the most module state (CART-0479: mantis's
            -- config_defaults_inc.php defines the globals the whole app reads).
            if fnRanges[file] or varFiles[file] then
                local buf = mention_buf(spec)
                local escset = escpend and escpend[1] and {} or nil
                -- (and for a function-local binding, WHERE its name is a value mention: byte offsets, its names only)
                if escset and escpend.scope then
                    local want = {}
                    for fn in pairs(escpend.scope) do want[fn.name] = true end
                    escset['\0pos'] = { want = want, pos = {} } -- (a key no identifier spells)
                end
                local _pm = pstart()
                buf.callm = spec.calls and require('cartograph.tsquery').compiled(spec.calls) or nil
                buf.callrows = buf.callm and {} or nil
                collect_mentions(buf, tsroot, src, spec, dfreg,
                    opts and opts.legacy_df, escset)
                padd('collect_mentions', _pm)
                callrows, buf.callm, buf.callrows = buf.callrows, nil, nil
                buf.m = table.concat(buf.parts)
                buf.parts, buf.nidx = nil, nil
                mentions[file] = buf
                if escset then
                    -- tri-state, like `exported`: this is the ASKED answer, so a
                    -- name absent from the set is a definite false (confined), never
                    -- a nil standing in for "we did not look".
                    for _, fn in ipairs(escpend) do
                        if fn.exported == false then fn.escapes = escset[fn.name] == true
                        -- (a function-local binding of a language with no visibility model, CART-2311: confined iff its
                        -- value never left — no field otherwise, so every other reader sees the def as before)
                        else
                            local sc, ep = escpend.scope and escpend.scope[fn], escset['\0pos']
                            local left = escset[fn.name] == true
                            if left and sc and ep then
                                left = false
                                for _, b in ipairs(ep.pos[fn.name] or {}) do
                                    if b >= sc[1] and b < sc[2] then left = true; break end
                                end
                            end
                            if not left then fn.fnlocal = true end
                        end
                    end
                end
            end
            local _pc = pstart()
            extract_calls(file, lang, spec, src, tsroot, callrows)
            padd('extract_calls', _pc)
            end -- if not defs_only (calls + mentions deferred)
        end
        ::next_file::
    end
    if _pfile then prof.files[_pfile_name] = (prof.files[_pfile_name] or 0) + (vim.uv.hrtime() - _pfile) end

    -- the monkey-patch fence: mark foreign assignments now that every file's
    -- imports are known, then let a module's own declaration win the key
    drop_overrides(nodes, edges, exact, tail)
    M._mark_ext_supers(data, edges) -- (library supertypes, before anything reads the hierarchy: CART-2079)
    local bind_of, binding_reaches = binding_index(edges, function () return data.extends, data.implements, exact end)

    -- ── resolution pass: name-matched, ambiguity refuses to link ─────────────
    local _prs = pstart()
    local scope_cache = {}
    local function scope_of(f)
        if scope_cache[f] == nil then
            local _, sp = elang_for(f)
            scope_cache[f] = sp and sp.scope
                and sp.scope(f, fileset, root, tp) or false
        end
        return scope_cache[f] or nil
    end
    local refEdge = {}
    local addref = ref_adder(refEdge, edges)
    -- a REGISTRATION edge: fn passed as data at load time (a callback
    -- list, an operations table) is kept alive by its module — an alibi
    local regEdge = {}
    local function addreg(from, to, at)
        local k = from .. '\31' .. to
        local e = regEdge[k]
        if not e then
            e = { from = from, to = to, kind = 'reg', at = {} }
            regEdge[k] = e
            edges[#edges + 1] = e
        end
        if at then e.at[#e.at + 1] = at end
    end
    -- aperture witnesses + corpus fn NAMESPACES (literal-name languages):
    -- an unresolved call whose first /-or-# segment matches a known fn
    -- namespace is corpus-internal (ble/bash/read), not an external
    -- command — with conjuring sites in the corpus, the honest answer is
    -- refusal-with-witness, not silence. Witness pick is deterministic
    -- (same file first, else lexicographically smallest file's first site)
    local apertures, ns_pfx, global_witness = {}, {}, nil
    for _, n in ipairs(nodes) do
        if n.kind == 'module' and M._eval_apertures(n.apertures) then
            local ap = M._eval_apertures(n.apertures)
            apertures[n.file] = ap
            if not global_witness or n.file < global_witness.file then
                global_witness = { file = n.file, line = ap[1].line }
            end
        elseif n.kind == 'function' or n.kind == 'method' then
            local pfx = n.name:match('^([^/#]+)[/#]')
            if pfx then
                local _, dsp = elang_for(n.file)
                if dsp and dsp.literal_names then ns_pfx[pfx] = true end
            end
        end
    end
    local aperture_refusal = aperture_refuser(ns_pfx, apertures, global_witness)
    local project_classes -- CART-1077: lazily, the class names the project defines, extends or implements
    M._set_clink(nodes, edges) -- the C/C++ join bridge's extern "C" evidence + included sources (CART-1079/1081)
    local function resolve_name(name, file)
        -- 1-2 char names are shadow-bait for WORKSPACE matching (pattern
        -- vars, loop counters — noise-dominated in every language), but a
        -- name with a SAME-FILE def has a definite binder: silently
        -- skipping those was a real honesty gap (the synjs min.js `q3()`
        -- key witness). Short names get the same-file tier ONLY; every
        -- cross-file fallback below stays behind the noise floor.
        local short = #name < 3
        local clang, spec = elang_for(file)
        spec = eff_spec(clang, spec, file) -- overlay pack (rails vocab in stdlib_names)
        local snames = spec and spec.stdlib_names or {}
        if snames[name] then return nil, nil, nil, EXT.vocab end
        local cands = exact[name]
        -- (a name never crosses LANGUAGES — the fit below refuses every foreign candidate — so a list of only foreign
        -- ones is NO candidate at all: luajs/pack.js re-implements `sub`, `gsub`, `parent`, `named_child` in JS, and
        -- 2458 Lua calls were refused `blocked` on them instead of reaching the profile's rungs, CART-1568)
        if cands then cands = M._lang_list(cands, clang); if #cands == 0 then cands = nil end end
        -- (a project def UNDER A STDLIB PREFIX — `table.sort = function …` inside a tactic — is a RUNTIME OVERRIDE: a
        -- call in another file reaches the builtin unless that code has run, so only its own file binds to it. Through
        -- this tier core's `table.sort` had reached sort-ties.lua's override, and every basis fn that sorts read
        -- workload.lua's hedges — CART-1499)
        if cands and spec and spec.stdlib_prefixes then
            for _, pre in ipairs(spec.stdlib_prefixes) do
                if name:sub(1, #pre) == pre then
                    local own = M._prefix_own(cands, file, spec)
                    if #own == 0 then return nil, nil, nil, EXT.prefix end
                    cands = own
                    break
                end
            end
        end
        -- the stdlib TAIL gate guards the fallbacks below; an exact match
        -- on a fully-qualified name (Engine::new) clears first. Literal-
        -- name languages (bash) have no qualification syntax at all — a
        -- slashed fn like ble/bash/read must not vocab-die on tail `read`
        if not cands and not (spec and spec.literal_names)
            and snames[name:match('([%w_%-]+)$') or ''] then
            -- ★★★ AN ORACLE THAT CONFIRMS THE WHOLE PATH OUTRANKS A HAND-WRITTEN
            -- TAIL WORD (CART-0805). This gate exists to stop promiscuous tail
            -- matching, and the word list it consults is a curated guess — the JS
            -- spec's `stdlib_names` lists createElement, appendChild,
            -- querySelectorAll and forty more by hand. A distilled surface states
            -- `document.createElement` EXACTLY, and it was being refused before it
            -- was ever asked: every DOM call in jquery died here as `refused:
            -- vocab`, with the browser profile loaded and holding the key.
            -- ⚠ THE TEST IS THE EXACT DOTTED NAME, not the profile's namespace
            -- set: `prof_ext` would answer for anything rooted at a known
            -- namespace, which would trade a refusal for an UNMINTED disposition
            -- and move counts without resolving anything. Only a path the oracle
            -- spells out earns the bypass, and mint_path asks it again at mint
            -- time, so the surface answers twice.
            local prof = spec and spec._profile
            if prof and prof.sigs and prof.sigs[name] then
                return nil, nil, nil, EXT.stdlib
            end
            -- ★★★ AND THE UNIQUE-OWNER RUNG (CART-0806). The path is not one the
            -- surface states — `elem.getAttribute` names a local — but the MEMBER
            -- is: `getAttribute` is a callable member of Element and of nothing
            -- else in the platform. Two gates, and the second is the one that
            -- makes this sound rather than merely plausible:
            --   · the surface must name exactly ONE callable owner, so `get`
            --     (14 owners), `add` (10) and `addEventListener` (230) refuse;
            --   · ⚠ THE PROJECT MUST NEVER NAME IT. If this corpus defines a
            --     `find` anywhere, `find` is a word this project uses for its own
            --     purposes and Array's is a coincidence — measured, jquery blocks
            --     25 calls that way and converse.js 1371. The evidence is the
            --     corpus's own index, which is why this decision cannot live in
            --     the profile.
            local tn = prof and name:match('([%w_%-]+)$')
            if tn and prof.uniq_member and not M._lang_any(tail[tn], clang) and not M._lang_any(exact[tn], clang)
                and prof.uniq_member(tn) then
                return nil, nil, nil, EXT.stdlib_uniq
            end
            return nil, nil, { rule = 'vocab' }
        end
        if cands then
            -- an explicit `def` overrides a synthesized accessor (ruby: a real
            -- method beats attr_accessor). When both share this exact name, the
            -- synth nodes are shadowed — drop them so the def resolves cleanly
            -- instead of a false ambiguity.
            do
                local hasreal = false
                for _, n in ipairs(cands) do
                    if not n.synth then hasreal = true break end
                end
                if hasreal then
                    local filt = {}
                    for _, n in ipairs(cands) do
                        -- (a synthetic OVERLOAD stays: it is another signature of the name, not the same one emitted
                        -- twice — a java record's implicit canonical constructor beside a declared one, CART-2070)
                        if not n.synth or n.ovl then filt[#filt + 1] = n end
                    end
                    cands = filt
                end
            end
            -- same-file priority is a FILE-SCOPE assumption (lua locals, C
            -- statics); dynamically-dispatched defs (instance methods) don't
            -- get it — they link only when globally unique
            local same, samedup
            for _, n in ipairs(cands) do
                if n.file == file and not n.cbarg then
                    if same then -- ambiguous within the file: refuse
                        samedup = samedup or { same }
                        samedup[#samedup + 1] = n
                    else
                        same = n
                    end
                end
            end
            if samedup then return nil, nil, M._samefile_refusal(samedup) end
            if same then return same, false end
            if short then return nil, nil, nil, EXT.short end -- no same-file binder: noise floor
            -- workspace-unique, but never across a scope boundary (rust
            -- crates: bare names cannot legally cross); dotted callees
            -- are method syntax and never match free functions
            local sc = scope_of(file)
            -- QUALIFIED references (pkg.Fn, x.method) are how code legally
            -- crosses a scope boundary, so they match globally — rust
            -- additionally knows x.f() is method dispatch; bare
            -- identifiers never cross, so their uniqueness is scope-local
            -- (`::` is a qualified receiver too — Class::m explicitly names
            -- the class and crosses packages, same as the tail path below)
            local dotted = name:find('.', 1, true) ~= nil
                or name:find('->', 1, true) ~= nil
                or name:find('::', 1, true) ~= nil
                or (spec and spec.hash_qualified
                    and name:find('#', 1, true) ~= nil)
            local fitset = {}
            local elim = 0 -- candidates dropped ONLY by file-local confinement (see M._torn_twins)
            for _, n in ipairs(cands) do
                local fits
                if dotted then
                    fits = not (spec and spec.dot_calls_are_methods)
                        or n.kind == 'method'
                    -- WoW addons: a qualified/method name's receiver is
                    -- the addon's OWN object (its vendored Ace copy) —
                    -- qualified names stay scope-local too. Single-scope
                    -- trees ('' everywhere) are unaffected.
                    if fits and spec and spec.qualified_scope_local then
                        fits = sc == nil or scope_of(n.file) == sc
                    end
                else
                    fits = sc == nil or scope_of(n.file) == sc
                end
                -- a name never crosses LANGUAGES: that is xlang's job,
                -- explicit and string-keyed — js .replace() must not
                -- tail-match a ruby #replace
                if fits and not M._join_lang_ok(n, clang, dotted) then fits = false end
                -- a confined file-local is not a candidate for a call in another
                -- file, however unique its name is here (CART-0230)
                if fits and confined(n, file) then fits = false; if n.flocal then elim = elim + 1 end end
                if fits then fitset[#fitset + 1] = n end
            end
            if #fitset == 1 then
                local tw = elim > 0 and M._torn_twins(name, fitset[1])
                if tw then
                    for _, t in ipairs(tw) do fitset[#fitset + 1] = t end
                    return nil, nil, refusal('ambiguous', fitset)
                end
                return fitset[1], true
            end
            -- the refusal is a PLACE: who was refused, and by which rule
            return nil, nil, refusal(#fitset > 1 and 'ambiguous' or 'blocked',
                #fitset > 0 and fitset or cands)
        end
        if short then return nil, nil, nil, EXT.short end -- free short name: noise floor holds
        -- receiver-evidence keys (ruby `Foo.bar`) are exact-or-nothing: an
        -- exact miss is an honest frontier, never a promiscuous tail guess
        if spec and spec.exact_only_key and spec.exact_only_key(name) then
            return nil, nil, nil, EXT.exact
        end
        for _, pre in ipairs(spec and spec.stdlib_prefixes or {}) do
            if name:sub(1, #pre) == pre then
                local pd = M._prefix_profile_def(name, spec, tail)
                if pd then return pd, true end
                return nil, nil, nil, EXT.prefix
            end
        end
        -- literal-name languages never tail-match: a bash command names
        -- its function EXACTLY (slashes are just characters), so `split`
        -- must not fuzzy-hit thousands of ble/string#split-style defs —
        -- an unknown name is an external command, not a near-miss...
        -- UNLESS it wears a known fn namespace and the corpus contains
        -- conjuring sites: then refusal-with-witness (the aperture)
        if spec and spec.literal_names then
            local ar = aperture_refusal(name, file)
            if ar then return nil, nil, ar end
            return nil, nil, nil, prof_ext(spec, name) or EXT.nodef
        end
        -- ★ A TYPED RECEIVER OF A NON-PROJECT CLASS (CART-1077): `TProtocol::getScheme`, `TBaseHelper::compareTo`.
        -- qualify_call named the receiver's DECLARED class; no project def carries that class and no project class
        -- extends or implements it, so no project method can be the target: external. The tail join below (every
        -- getScheme in the tree) answered a question the code had already answered. A PROJECT class without the
        -- method (inherited from a parent) keeps the old path, and so does any class a project class derives from.
        -- (a language whose `::` is also a MODULE PATH — rust's `Self::m`, `util::f` — opts out: qualified_external = false)
        if spec and spec.qualify_call and spec.qualified_external ~= false then
            local qcls = name:match('^([%w_$%.]+)::[%w_]+$') -- a dotted head is a FULLY qualified JDK class
            if qcls then
                if not project_classes then
                    project_classes = {}
                    for k in pairs(exact) do
                        local c = k:match('^([%w_$]+)::')
                        if c then project_classes[c] = true end
                    end
                    for _, e in ipairs(data.extends or {}) do
                        if e.child then project_classes[e.child] = true end
                        if e.parent and not e.ext then project_classes[e.parent] = true end -- (a library parent: CART-2079)
                    end
                    for _, e in ipairs(data.implements or {}) do
                        -- (not the head's IMPORT, and not a library supertype's name: `imp` is a fully qualified
                        -- java.time... path, and as a "project class" it opened the tail join to DateTime::query, CART-2079)
                        for k, v in pairs(e) do
                            if type(v) == 'string' and k ~= 'imp' and not (e.ext and k ~= 'child' and k ~= 'file') then
                                project_classes[v] = true
                            end
                        end
                    end
                end
                if not project_classes[qcls] then return nil, nil, nil, EXT.typed end
            end
        end
        local tl = name:match('([%w_]+)$')
        local tc = M._tail_list(tail, exact, tl, clang)
        -- (a `::`-qualified call reaches the BARE definitions too, where the spec records namespaces: the tail list holds the
        -- `X::f` methods and answers first, so the free `f` of a namespace — exact's — was never a candidate: 7kaa's
        -- `::seek(file, …)` saw five classes' seek and not file_util.cpp's, CART-2148)
        if tc and tail[tl] and exact[tl] and spec and spec.def_namespace and name:find('::', 1, true) then
            tc = M._union_ids(tail[tl], exact[tl])
        end
        -- (a BARE call binds a bare name only, in a language with no implicit receiver — Lua's `tonumber(x)` is the
        -- builtin, never some file's `T.tonumber` field: the tail join linked 714 such calls on lua/ to a wrong def and
        -- refused ~3,100 more as ambiguous (CART-1487). The exact tier above already tried the bare definitions, so
        -- the call falls through to the profile / nodef disposition)
        if tc and spec and spec.bare_calls_bind_bare and not name:find('[%.:]') and not name:find('->', 1, true) then tc = nil end
        -- (and a tail list of only FOREIGN definitions is none: admits() refuses each, and the call was refused `blocked`
        -- on luajs/pack.js's JS STRING.sub instead of reaching the profile / nodef disposition — 2423 Lua calls, CART-1568)
        if tc then tc = M._lang_list(tc, clang); if #tc == 0 then tc = nil end end
        if tc then
            local sc = scope_of(file)
            local dotted = name:find('.', 1, true) ~= nil
                or name:find('->', 1, true) ~= nil
                or name:find('::', 1, true) ~= nil
                or (spec and spec.hash_qualified
                    and name:find('#', 1, true) ~= nil)
            local elim = 0 -- candidates dropped ONLY by file-local confinement (see M._torn_twins)
            local function admits(n)
                local fits
                if dotted then
                    fits = not (spec and spec.dot_calls_are_methods)
                        or (n.kind == 'method' and not M._global_q(name)) or M._ns_fits(spec, name, n)
                    -- (a class-qualified call: that class's method or a base's, CART-2173)
                    if fits and n.kind == 'method' and spec and spec.dot_calls_are_methods
                        and not M._qclass_fits(spec, name, n, M._qclass_index(data)) then fits = false end
                    -- WoW addons: a qualified/method name's receiver is
                    -- the addon's OWN object (its vendored Ace copy) —
                    -- qualified names stay scope-local too. Single-scope
                    -- trees ('' everywhere) are unaffected.
                    if fits and spec and spec.qualified_scope_local then
                        fits = sc == nil or scope_of(n.file) == sc
                    end
                else
                    fits = sc == nil or scope_of(n.file) == sc
                end
                -- a name never crosses LANGUAGES: that is xlang's job,
                -- explicit and string-keyed — js .replace() must not
                -- tail-match a ruby #replace
                if fits and not M._join_lang_ok(n, clang, dotted) then fits = false end
                if fits and confined(n, file) then fits = false; if n.flocal then elim = elim + 1 end end -- CART-0230
                -- the binding the CALL SITE wrote down beats a corpus-wide
                -- name match (CART-0628)
                -- ★ A BOUND RECEIVER IS NOT THIS PASS'S BUSINESS AT ALL. The
                -- first cut admitted candidates the binding could REACH, which
                -- resolved the right target and marked it `inferred` — pre-empting
                -- resolve_module_alias and DOWNGRADING a binding-derived edge to a
                -- name-match tier. Caught by the luals-oracle spec, which asserts
                -- exactly that tier. So: decline, and let the alias pass answer.
                -- Where it cannot (the bound module does not declare the member,
                -- nor re-export it) the call stays REFUSED WITH CANDIDATES, which
                -- is the honest end of CART-0628.
                if fits and dotted and M._RSELFNODE and M._self_field_veto(name, n, M._RSELFNODE) then -- (extract's copy)
                    fits = false
                    M._RSELFVETOED = M._RSELFVETOED or {}
                    M._RSELFVETOED[#M._RSELFVETOED + 1] = n
                end
                if fits and dotted then
                    local recv = name:match('^([%w_]+)[%.:]')
                    local tgt = recv and M._bound_at(bind_of, file, recv, M._RCRK)
                    if tgt then
                        -- THE DIRECT CASE IS THE ALIAS PASS'S, NOT THIS ONE'S.
                        -- Admitting it here resolves the right target and stamps it
                        -- `inferred`, DOWNGRADING a binding-derived edge to a
                        -- name-match tier — the luals-oracle spec asserts exactly
                        -- that tier and caught it.
                        -- A RE-EXPORT IS THE OPPOSITE CASE: resolve_module_alias
                        -- does not follow barrels, so declining those too would
                        -- trade ghost's 114 wrong edges for ~372 correct ones.
                        -- Anything the binding cannot reach at all is the bug this
                        -- guard exists for and is refused.
                        -- (a DEEPER chain `pkg.Var.Method` is no direct case: the alias pass resolves `pkg.Member`, and the
                        -- binding only says which package the receiver lives in — hugo's metadecoders.Default.Unmarshal…
                        -- went blocked the moment its import resolved, CART-1580)
                        local deep = name:match('^[%w_]+[%.:][%w_]+[%.:]') ~= nil
                        -- (a CLASS binding — no re-exports, CART-0671 — makes only the bound class's own member the
                        -- direct case: another class of the same file is reached as a supertype or not at all)
                        local noreexp = spec and spec.import_reexports == false
                        local direct = tgt == n.file and (not noreexp or (n.name or ''):sub(1, #recv + 2) == recv .. '::')
                        fits = (deep or not direct) and binding_reaches(tgt, n.file,
                            spec and spec.import_unit == 'directory', noreexp, recv)
                    end
                end
                return fits
            end
            -- ── RECEIVER-PATH AGREEMENT, before the tail-vs-exact preference.
            -- A call `a.b.m` and a candidate named `b.m` agree on the RECEIVER, which
            -- the bare tail `m` says nothing about. Where exactly one admitted
            -- candidate agrees, that is a better answer than whichever index happened
            -- to answer first — and it is the only receiver question a NAME can settle
            -- (see recv_agrees). ADDITIVE BY CONSTRUCTION: a unique agreement either
            -- fills a call the tail preference left ambiguous, or corrects one it
            -- resolved to a candidate whose receiver contradicts the call's; with no
            -- unique agreement the block below runs exactly as it did.
            if dotted then
                local agree
                local lt, le = tail[tl], exact[tl]
                for _, list in ipairs({ lt and M._lang_list(lt, clang) or {}, le and M._lang_list(le, clang) or {} }) do
                    for _, n in ipairs(list) do
                        if (recv_agrees(name, n.name) or M._ns_fits(spec, name, n)) and admits(n) then -- (a namespace path agrees as well, CART-2148)
                            if agree and agree.id ~= n.id then agree = nil; goto no_agree end
                            agree = n
                        end
                    end
                end
                if agree then return agree, true end
                ::no_agree::
            end
            local fitset = {}
            elim = 0
            for _, n in ipairs(M._lang_list(tc, clang)) do
                if admits(n) then fitset[#fitset + 1] = n end
            end
            if #fitset == 1 then
                local tw = elim > 0 and M._torn_twins(name, fitset[1])
                if tw then
                    for _, t in ipairs(tw) do fitset[#fitset + 1] = t end
                    return nil, nil, refusal('ambiguous', fitset)
                end
                -- ★ A BUILTIN TYPE'S METHOD ON AN UNTYPED RECEIVER HAS TWO OWNERS (CART-1150): the string library's and this
                -- one project def's. This line is the GUESS — the workspace-unique name, no receiver evidence (a receiver
                -- that AGREES by name returned above) — so a string-library member refuses here instead, its candidate
                -- named. Several candidates already refused as `ambiguous`, none left the call outside: both unchanged.
                -- `self:m()` resolves before this; a receiver typed as a string was keyed `string.*` at extraction.
                local mem = spec and spec.method_vocab and name:match(':([%w_]+)$')
                if mem and spec.method_vocab[mem] then return nil, nil, refusal('vocab', fitset) end
                return fitset[1], true
            end
            return nil, nil, refusal(#fitset > 1 and 'ambiguous' or 'blocked',
                #fitset > 0 and fitset or tc)
        end
        return nil, nil, nil, prof_ext(spec, name) or EXT.nodef
    end
    -- (a runtime patch is a WITNESS, not a target: a foreign call it would be picked for is refused, CART-1888)
    local function resolve(name, file) return M._patch_gate(file, resolve_name(name, file)) end
    -- single-assignment literal flow: `$fn = 'compute'; $fn(3)` resolves —
    -- but ONLY when the variable has exactly one def in the function (two
    -- defs mean a branch chose, and we will not pick sides)
    local src_cache = {}
    local node_index = {}
    for _, n in ipairs(nodes) do node_index[n.id] = n end
    local function literal_flow(p)
        local fnid = fn_at(p.file, p.at.start.line, p.at.start.char) -- (the call's OWNER, column-aware: CART-1930)
        local varname = p.full:match('^%$([%w_]+)$')
        if not (varname and fnid) then return nil end
        local fnode_n = node_index[fnid]
        local stmts = fnode_n and dfmod.stmts(fnode_n) -- dual-mode df accessor
        if not stmts then return nil end
        local defstmt, ndefs = nil, 0
        for _, st in ipairs(stmts) do
            for _, d in ipairs(st.def) do
                if d == varname then
                    ndefs = ndefs + 1
                    defstmt = st
                end
            end
        end
        if ndefs ~= 1 or not defstmt then return nil end
        if src_cache[p.file] == nil then
            -- `or false` is the "tried and failed" sentinel, distinct from the
            -- nil that means "not tried yet"
            src_cache[p.file] = tp.lines(abs(p.file)) or false
        end
        local line = src_cache[p.file] and src_cache[p.file][defstmt.l] or ''
        local lit = line:match('%$' .. varname .. [=[%s*=%s*['"]([%w_:\]+)['"]]=])
        if not lit then return nil end
        return resolve(lit, p.file), lit
    end
    -- typed-strings: STRING recovery for a sink arg — the prize is the
    -- VALUE: the def line's quoted string, full when the quote closes
    -- into plain punctuation, otherwise an honest PREFIX (multiline SQL,
    -- '…' . $x concatenation). One def in the fn = CONFIDENT. Several
    -- defs = the NEAREST ABOVE the use, HEDGED: right for sequential
    -- reuse (mantis redefines $t_query per query), but a branch may have
    -- chosen — the tier says so (the literal-flow analyzer, mantis cut).
    local function flow_string(file, line0, varname)
        local fnid = fn_at(file, line0)
        if not (varname and fnid) then return nil end
        local fnode_n = node_index[fnid]
        local stmts = fnode_n and dfmod.stmts(fnode_n) -- dual-mode df accessor
        if not stmts then return nil end
        local ndefs = 0
        for _, st in ipairs(stmts) do
            for _, d in ipairs(st.def) do
                if d == varname then ndefs = ndefs + 1 end
            end
        end
        if ndefs == 0 then return nil end
        local hedged = ndefs > 1 or nil
        local fnrow = 0
        for _, r in ipairs(fnRanges[file] or {}) do
            if r.id == fnid then fnrow = r.s break end
        end
        if src_cache[file] == nil then
            src_cache[file] = tp.lines(abs(file)) or false
        end
        -- the assignment may sit NESTED inside its statement (an
        -- if-guard) and `.=` appends may follow it — appends PRESERVE the
        -- base as a prefix, so scan the source upward from the use over
        -- the whole fn for the nearest PLAIN assignment (`.=` never
        -- matches); df already hedged multi-def flows
        local line, qch, pos, defl
        for l = line0, fnrow + 1, -1 do
            local cand = src_cache[file] and src_cache[file][l] or ''
            qch, pos = cand:match('%$?' .. varname .. [=[%s*=%s*(['"])()]=])
            if qch then
                line, defl = cand, l
                break
            end
            -- php heredoc (<<<SQL … SQL;): the following lines ARE the
            -- literal, until the terminator (or the use = still a prefix)
            local hd = cand:match('%$?' .. varname .. '%s*=%s*<<<%s*[\'"]?(%u+)')
            if hd then
                local parts = {}
                for hl = l + 1, line0 do
                    local t2 = src_cache[file][hl] or ''
                    if t2:match('^%s*' .. hd .. '%s*;?%s*$') then
                        return table.concat(parts, ' '), nil, hedged, { l, 0 }
                    end
                    parts[#parts + 1] = t2
                end
                return table.concat(parts, ' '), true, hedged, { l, 0 }
            end
        end
        if not qch then return nil end
        -- (the 4th value, CART-2273: where the literal is DEFINED — { 0-based line, 0-based byte column of its first
        -- character } — the site a key it carries anchors at, never a later token that happens to spell it)
        local def = { defl - 1, pos - 1 }
        local rest = line:sub(pos)
        local close = rest:find(qch, 1, true)
        if not close then return rest, true, hedged, def end -- off the line: prefix
        local v = rest:sub(1, close - 1)
        local after = rest:sub(close + 1):match('^%s*(%p?)')
        if after == '' or after == ';' or after == ',' or after == ')' then
            return v, nil, hedged, def
        end
        return v, true, hedged, def -- concatenation continues: a prefix
    end

    -- cbarg marks are RESOLUTION INPUT (same-file priority skips dispatched
    -- defs), so they must be COMPLETE BEFORE the pass, not minted during it:
    -- a mid-pass mint made the tier depend on call order, and a cross-pass
    -- one (worker pass vs relink pass) made inline and parallel disagree —
    -- both found by the --parallel parity gate. The pre-scan marks
    -- module-level identifier args naming a globally-unique fn (the
    -- name-only core of the upgrade's criterion; the upgrade itself still
    -- runs in the pass, it just no longer marks).
    -- ... and they must be GLOBAL evidence: a worker slice's "unique" is a
    -- batch artifact (one arch header per slice makes GENERAL_REGISTERS
    -- unique), and a slice-minted mark RIDES THE NODE through merge into
    -- relink, denying the same-file priority inline grants — the parity
    -- gate caught it (ghost/v8). Slice extracts skip the pre-scan; the
    -- audit's dispatched[] recompute + relink's own global pre-scan are
    -- the authoritative correction.
    if not (opts and (opts.skip_idpass or opts.defs_only or opts.dataflow_only)) then
        for _, p in ipairs(pending) do
            -- ★ MODULE LEVEL IS THE CALL'S OWNER, ASKED WITH ITS COLUMN (CART-1930) — the question relink's pre-scan asks of
            -- the recorded `fn`. By LINE alone, a one-line program (hugo's greet.bundle.js: `…var g=function(r){…};w(g);`)
            -- put the module-level `w(g)` inside the function that starts on line 1, so extract never marked `g` while
            -- relink did: inline kept a `reg` edge the parallel graph dropped
            if not fn_at(p.file, p.at.start.line, p.at.start.char) then
                for _, a in ipairs(p.call.argv) do
                    if a.k == 'local' and a.name then
                        local cands = exact[a.name]
                        if cands and #cands == 1 and (cands[1].kind == 'function'
                            or cands[1].kind == 'method') and M._arg_is_fn(a.bd, p.file, cands[1])
                            and M._join_lang_ok(cands[1], (elang_for(p.file)), false) then
                            cands[1].cbarg = true
                        end
                    end
                end
            end
        end
    end
    -- local-shadow gate: a bare callee bound in its enclosing fn (param or local
    -- decl) must NOT name-match a corpus global — the local shadows it. Built once.
    local parent_fn = build_parent_fn(node_index)
    for _, p in ipairs(pending) do
        -- typed-string SINKS (typed-strings v1): recover the sink arg —
        -- literal, literal-headed concat (PREFIX), or single-assignment
        -- local (flow). ty='sql' rides the call for the sql miner;
        -- ty='code' (eval) exposes the head token as the REAL callee via
        -- the traced machinery (relink re-derives after a parallel audit,
        -- exactly like $fn literal flow).
        do
            local _, psp = elang_for(p.file)
            local sink = psp and psp.string_sinks
                and psp.string_sinks[p.full or p.call.callee]
            -- a sink arg is a POSITION (int) or a KEYWORD name (string —
            -- MaD's Argument[name:]; python execute(sql=...) style)
            local a, ai
            if sink then
                if type(sink.arg) == 'string' then
                    for xi, x in ipairs(p.call.argv) do
                        if x.kw == sink.arg then a, ai = x, xi; break end
                    end
                else
                    a, ai = p.call.argv[sink.arg], sink.arg
                    if a and (a.kw or a.k == 'spread') then a = nil end
                    -- positional index past a spread is unknowable
                    for i = 1, math.min(sink.arg or 0, #p.call.argv) do
                        if p.call.argv[i].k == 'spread' and i < sink.arg then
                            a = nil
                            break
                        end
                    end
                end
            end
            if a then
                local v, pre, hedged, def
                if a.k == 'lit' then v = a.v
                elseif a.k == 'concat' then v, pre = a.prefix, true
                elseif a.k == 'local' and a.name then
                    v, pre, hedged, def =
                        flow_string(p.file, p.at.start.line, a.name)
                end
                if v and v ~= '' then
                    -- (where the string IS, CART-2273: `ai` = the argument it was written in, `def` = { line, col } of
                    -- the literal a local carried here — the site a key mined from it anchors at)
                    p.call.strarg = { ty = sink.ty, v = v, pre = pre or nil,
                        hedge = hedged or nil, ai = not def and ai or nil, def = def }
                    -- a hedged head must not mint a confident dispatch
                    if sink.ty == 'code' and not hedged
                        and not p.call.traced then
                        -- head only when its boundary is PROVEN: trailing
                        -- whitespace, or the whole string was read
                        local head = pre
                            and v:match('^%s*([^%s$\'"`;|&<>]+)%s')
                            or v:match('^%s*([^%s$\'"`;|&<>]+)%s*$')
                            or v:match('^%s*([^%s$\'"`;|&<>]+)%s')
                        if head and #head >= 3 then p.call.traced = head end
                    end
                end
            end
        end
        -- ── SLICE EXTRACTS DO NOT RESOLVE (CART-0232) ────────────────────────────
        -- `exact`/`tail` here are built from THIS SLICE's nodes, so "the only def with
        -- that name" is a batch artifact: a name that is ambiguous across the corpus
        -- looks unique inside one worker's files and resolves. That edge then RIDES THE
        -- MERGE into relink, which only re-resolves calls whose `to` is still nil — so
        -- the phantom is never revisited and the parallel graph gains edges the inline
        -- one refuses. MEASURED on ghost: jobs=1 identical to inline, jobs=2 stable but
        -- +2 edges, jobs=4 VARYING run to run (the partition itself varies), which is
        -- what left the matrix `par` column permanently red.
        --
        -- This is the THIRD time this exact shape has been found here, and the fix is
        -- the one the other two already use: a slice skips the global-evidence step and
        -- relink is authoritative. See the id pass ("slice-local uniqueness is not
        -- global uniqueness") and the cbarg pre-scan ("a worker slice's unique is a
        -- batch artifact... slice extracts skip the pre-scan"). Resolution was the one
        -- stage still doing it.
        --
        -- The typed-string / traced / dynamic EXTRACTION facts above stay: they are
        -- properties of the call's own text, not of the name index.
        local resolve_here = not (opts and opts.skip_idpass)
        local target, inferred, refused, ext
        if p.call.dynamic then
            -- $fn(...): frontier — unless single-assignment literal flow
            -- pins the name down within the function
            local lit, t = nil, nil
            t, lit = literal_flow(p)
            -- traced carries the LITERAL whenever one was found (truthy as
            -- before) so relink can re-resolve it — a parallel slice may
            -- know the literal but not see its target.
            -- RUN EVEN IN A SLICE: the literal is a FILE-LOCAL fact (a single
            -- assignment inside this function), and recording it is exactly how the
            -- design intends a slice to hand the call to relink. Skipping the whole
            -- block cost phpproj's `$handler = 'scale'; $handler(4)` edge — the
            -- parity test caught it immediately.
            if lit then p.call.traced = lit end
            if resolve_here then
                target = t
                if target then
                    p.call.dynamic = nil -- pinned down: no longer a frontier
                end
            end
        elseif not resolve_here then
            -- a slice leaves the call unresolved for the parent's relink, exactly as a
            -- fresh call arrives there (see the note above)
        elseif p.indirect then
            target = resolve(p.indirect, p.file)
            inferred = false -- the literal IS the dispatch mechanism
        else
            -- local-shadow gate: a BARE callee bound in the enclosing fn (a param,
            -- e.g. a Promise `reject`, or a local decl, e.g. a `const [x,setX]=…`
            -- hook setter) is NOT a global — leave it for resolve_local_callable
            -- (refuse higher-order / resolve the same-file local) instead of
            -- name-matching a foreign global of the same name.
            -- p.call.full (NOT p.full — that's the resolve KEY, = the callee for
            -- bare calls); a bare call has no full receiver. Gate ONLY 'localdecl'
            -- (a JS/TS const/let/var binding, incl. destructured hook setters): an
            -- unambiguous local VALUE that shadows any global. NOT params — an AMD
            -- `define([…], function(jQuery,…){})` dep is a param whose name-match
            -- to the global IS correct; only a genuine callback param (reject) is a
            -- false global, and the two are indistinguishable here (banked).
            -- (the call's OWNER by its column, as relink's cfn (CART-2302): by line alone, a one-line `function outer(){const
            -- foo=make(); return foo()} function decoy(){}` handed the gate decoy's locals, and `foo()` linked to another
            -- file's foo that outer's own `const foo` shadows)
            local from = not p.call.full and fn_at(p.file, p.at.start.line, p.at.start.char)
            local shadowed = from and node_index[from]
                and localdecl_shadow(p.call.callee, p.file, node_index[from], parent_fn, exact, p.call.cb)
            -- ★ A FIELD-DEFERRED CALL SKIPS THE NAME JOIN HERE (CART-1077): its receiver's type is settled by the
            -- return-type rounds once every file is in; the join runs afterwards ONLY if they cannot (field_fallback).
            -- (and a TYPE-VARIABLE head with a return flow, rt.tv, the same way)
            local fdef = p.call.rt and (p.call.rt.fld or p.call.rt.tv or p.call.rt.flow) -- (a receiver flow: CART-2122)
            if not shadowed and not fdef then
                M._RCRK = p.call.crk -- (the receiver root's binder: the bound-receiver gate reads the alias it binds, CART-2163)
                local rname = p.full or p.call.callee
                M._RSELFNODE = rname and rname:sub(1, 5) == 'self.' and node_index[fn_at(p.file, p.at.start.line, p.at.start.char) or ''] or nil -- (CART-2137)
                target, inferred, refused, ext = M._self_field_settle(resolve(rname, p.file))
                M._RCRK, M._RSELFNODE = nil, nil
                if refused and refused.rule == 'samefile' then
                    local pick = M._lexical_pick(M._samefile_all(refused), p.file, from and node_index[from], p.at, parent_fn, node_index) -- (via M: this function is at the 60-upvalue limit)
                        or M._path_pick(M._samefile_all(refused), p.call.cpath, p.file, node_index) -- (the nested-class path, CART-1077)
                        or (not p.call.full and M._binder_pick(M._samefile_all(refused), p.call.cb, p.file, node_index)) -- (CART-1885)
                    if pick then target, inferred, refused = pick, false, nil end
                end
                if p.call.cpath == '' and p.call.qhow == 'self' then -- (inside an anonymous body: its own member first, CART-2124)
                    local ap, al = M._anon_own_pick(M._anon_index(nodes), p.file, p.at, p.full or p.call.callee)
                    if ap then target, inferred, refused, ext = ap, false, nil, nil
                    elseif al then target, inferred, refused, ext = nil, nil, M._samefile_refusal(al), nil end
                end
                local veto = M._method_veto(target, p.full or p.call.callee, p.file) -- (CART-1491)
                    or M._anon_veto(target, p.file, p.at) -- (an anonymous body's member, from outside it: CART-2124)
                    or M._callee_veto(target, p.call.cb, p.call.cbe, p.call.full, p.file, p.call.cfree, p.call.cba) -- (CART-1602, CART-2128, CART-2129)
                    or (p.call.qcls and M._class_veto(target, p.call.qcls, p.file, data, select(2, elang_for(p.file)))) -- (CART-0735)
                if veto then target, inferred, refused = nil, nil, veto end
                if not target and p.call.qcls then -- (the class-chain pick, CART-2069: fills an empty slot only)
                    local pick = M._class_chain_pick(p.call.qcls, p.full or p.call.callee, p.file, data, select(2, elang_for(p.file)))
                    if pick and M._anon_veto(pick, p.file, p.at) then pick = nil end -- (CART-2124)
                    if pick then target, inferred, refused, ext = pick, true, nil, nil end
                end
                -- (a call through a same-name FIELD alias `local f = H.f` reaches the def of that NAME — the binder's value is
                -- H's field, not the def: a guess, INFERRED, CART-1715)
                if target and p.call.cba then inferred = true end
                -- (a DOTTED call whose root is another binding than the def's root: the same spelling, not the same
                -- table — `L.scratch()` on a parameter's lattice reached another function's local L's, CART-1715)
                if target and p.call.crk and target.drk and p.call.crk ~= target.drk then inferred = true end
            end
        end
        if not target and not p.call.dynamic
            and type(p.call.traced) == 'string' then
            -- code sink: the eval'd HEAD is the dispatch (literal, so not ~)
            local t2 = resolve(p.call.traced, p.file)
            if t2 then target, inferred, refused = t2, false, nil end
        end
        if target then
            p.call.to = target.id
            -- a hedged qualification caps the edge at ~ even where the
            -- name-match itself is confident (same-file): the RECEIVER TYPE
            -- was a shadow-walkout guess, and the edge must say so
            local hedged = inferred or p.call.hedge ~= nil
            p.call.inferred = hedged or nil
            local from = fn_at(p.file, p.at.start.line, p.at.start.char)
            p.call.fn = from
            -- a module-level call (from == nil) is owned by its REGION, attributed
            -- in ONE post-pass after every resolution pass has run — see
            -- own_module_calls below
            if from then addref(from, target.id, p.at, hedged) end
        else
            p.call.fn = fn_at(p.file, p.at.start.line, p.at.start.char)
            p.call.refused = refused
            -- the resolver knew WHY it stayed silent (external/noise): keep it
            -- ([[cartograph-graph-improvements]] #1). refused and ext are
            -- mutually exclusive — a refusal has candidates, ext does not.
            p.call.ext = not refused and ext or nil
        end
        -- callback pattern: an identifier argument naming a unique function
        for _, a in ipairs(p.call.argv) do
            if a.k == 'local' and a.name then
                local t2, _ = resolve(a.name, p.file)
                if t2 and (t2.kind == 'function' or t2.kind == 'method')
                    and M._arg_may_name(p.file, t2) -- (a declared method is no argument's value in java, CART-1969)
                    -- (BOUND at its site: its binder alone decides — the def it declares, `const cb = () => …; f(cb)`, and
                    -- nothing else; FREE: the fn-chain shadow gate, CART-1498 — CART-1598)
                    and not M._nested_unseen(t2, p.call.fn, parent_fn) -- (another function's local def, CART-1562)
                    and (a.bound ~= nil and not M._bound_veto(a.bound, a.bate, t2, p.file)
                        or a.bound == nil and not M._arg_shadowed(a.name, p.call.fn and node_index[p.call.fn], parent_fn, t2, p.file)) then
                    a.k, a.to, a.up = 'func', t2.id, true
                    local from = p.call.fn
                    if from then
                        addref(from, t2.id, p.at, true)
                    else
                        -- passed as data at load time (RunPython(forward),
                        -- operations lists): registered, not dead — and the
                        -- module is the registrant (a descendable alibi).
                        -- The cbarg MARK happened in the pre-scan; minting
                        -- it here made resolution order-dependent
                        addreg(p.file, t2.id, p.at)
                    end
                end
            end
        end
    end

    -- `fun f/N` references (collected per file above): the target is in the SAME file by the language's rule, so
    -- this needs no resolver — the file's function with that name/arity key. A function naming itself (a recursive
    -- `fun loop/1`) is not a reason it is alive, and is skipped.
    if #funrefs > 0 then
        local byk = {}
        for _, n in ipairs(nodes) do
            if (n.kind == 'function' or n.kind == 'method') and n.file then
                for _, k in ipairs(n.altkeys or {}) do byk[n.file .. '\0' .. k] = byk[n.file .. '\0' .. k] or n end
            end
        end
        for _, r in ipairs(funrefs) do
            local t = byk[r.file .. '\0' .. r.key]
            if t then
                local from = fn_at(r.file, r.at.start.line, r.at.start.char)
                if from and from ~= t.id then addref(from, t.id, r.at, true)
                elseif not from then addreg(r.file, t.id, r.at) end
            end
        end
    end

    -- ★ CALLBACK SYMBOLS (CART-2383, the user's decision): `before_save :normalize_title` registers the method with a
    -- framework's callback chain. The target is the SAME FILE's def of `Owner#sym` (the class the declaration sits in —
    -- same-file, so a worker's slice mints it exactly as the whole-tree extract does); a symbol naming no def there
    -- (an inherited or a generated method) mints nothing. The edge is a REGISTRATION, not a call: `reg`, from the
    -- declaration's owner (the enclosing fn, else the module, as every load-time registration here) to the method,
    -- `via = 'callback'`, the symbol's site in `at`. `cond`: an `if:` / `unless:` symbol — the framework evaluates it
    -- as the callback's condition; one pair reached both ways keeps cond only when EVERY site is a condition.
    if #cbrefs > 0 then
        local byn = {}
        for _, n in ipairs(nodes) do
            if (n.kind == 'function' or n.kind == 'method') and n.file and n.name then byn[n.file .. '\0' .. n.name] = n end
        end
        local mine = {} -- (pair -> { e, plain }): the edges this pass minted
        for _, r in ipairs(cbrefs) do
            local t = byn[r.file .. '\0' .. r.name]
            if t then
                local from = fn_at(r.file, r.at.start.line, r.at.start.char) or r.file
                if from ~= t.id then
                    local k = from .. '\31' .. t.id
                    local fresh = not regEdge[k]
                    addreg(from, t.id, r.at)
                    local e = regEdge[k]
                    if fresh then mine[k] = { e = e }; e.via = 'callback' end
                    local m = mine[k]
                    if m then
                        if not r.cond then m.plain = true end
                        e.cond = (not m.plain) or nil
                    end
                end
            end
        end
    end

    padd('resolve_setup', _prs)
    local _pr = pstart()
    -- run THE RESOLUTION PIPELINE — the 12 post-passes, one ordered list shared
    -- with relink ([[cartograph-resolution-pipeline]]). ctx.consts folds the
    -- const-fold k='local' keys for the registry pass; ret_* carries the
    -- return-round report back out.
    -- the frontier roster AS IT STANDS NOW: bundles from the walk plus whatever
    -- the file loop turned into an opaque frontier (missing grammar, UNAVAILABLE
    -- read). Their module nodes are minted after this point, which is exactly why
    -- the set has to travel rather than be read back off the graph.
    local unparsed_now = {}
    for _, f in ipairs(minified or {}) do unparsed_now[#unparsed_now + 1] = f end
    for _, f in ipairs(cunparsed or {}) do unparsed_now[#unparsed_now + 1] = f end
    local resolve_ctx = { calls = calls, data = data, exact = exact, resolve = resolve,
        tail = tail, addref = addref, node_index = node_index,
        scope_of = scope_of, consts = constDefs, parent_fn = parent_fn,
        unparsed = unparsed_now }
    -- slice extracts skip the passes too (CART-0232): every one of them reads the
    -- slice-local exact/tail index, and relink re-runs the whole pipeline globally.
    if not (opts and opts.skip_idpass) then run_resolve_passes(resolve_ctx) end
    if (resolve_ctx.ret_resolved or 0) > 0 then
        data.ret_resolved = resolve_ctx.ret_resolved
        data.ret_rounds = resolve_ctx.ret_rounds
    end
    padd('resolve', _pr)

    -- use edges + function references (the id pass — factored so parallel
    -- extraction can run it in workers against PARENT-built global
    -- lookups; slice-local uniqueness is not global uniqueness)
    if not (opts and (opts.skip_idpass or opts.defs_only or opts.dataflow_only)) then
        local fn_unique, fn_infile = {}, {}
        for name, fns in pairs(exact) do
            if #fns > 1 then
                -- (a name several files define: each file's own one, unique in it — CART-2144)
                for _, f1 in ipairs(fns) do
                    if f1.file then
                        local fi = fn_infile[f1.file]; if not fi then fi = {}; fn_infile[f1.file] = fi end
                        fi[name] = fi[name] == nil and { id = f1.id, file = f1.file, line = atr.sl(f1.range), node = f1,
                            exported = f1.exported, escapes = f1.escapes, flocal = f1.flocal,
                            rebinds = (f1.kind == 'function' and not f1.cbarg) or nil } or false
                    end
                end
            end
            if #fns == 1 then
                fn_unique[name] = { id = fns[1].id, file = fns[1].file,
                    line = atr.sl(fns[1].range), node = fns[1], sp = tsutil.defpath(fns[1]), -- (its scope path, CART-2150)
                    exported = fns[1].exported, escapes = fns[1].escapes, flocal = fns[1].flocal, fnlocal = fns[1].fnlocal, -- (confined(), CART-2142)
                    -- (a plain function def — not a field / method value — BINDS its name where it is written, CART-0629)
                    rebinds = (fns[1].kind == 'function' and not fns[1].cbarg) or nil }
            end
        end
        local var_named = {}
        for name, vars in pairs(varsByName) do
            local list = {}
            for _, v in ipairs(vars) do
                list[#list + 1] = { id = v.id, file = v.file,
                    line = atr.sl(v.range), vlocal = v.vlocal, vext = v.vext }
            end
            var_named[name] = list
        end
        data.names = {}
        local seq_scopes, seq_any = {}, false
        for f in pairs(fileset) do
            local _, sp = elang_for(f)
            if sp and sp.scope then
                seq_scopes[f] = sp.scope(f, fileset, root, tp)
                seq_any = true
            end
        end
        local L = {
            fn_unique = fn_unique,
            fn_infile = fn_infile, -- (CART-2144)
            fn_any = exact, -- (is a name any function's at all — a command's argument word, CART-2264)
            confined = confined, -- (CART-2142)
            scope_names = tsutil.scopenames(data.nodes), -- (what a scope path's qualifier can be checked against, CART-2150)
            var_named = var_named,
            fn_ranges = fnRanges,
            scopes = seq_any and seq_scopes or nil,
            bind_of = (M._binding_index(edges)), -- (a qualified member's import binding, CART-1580)
            qual_of = M._qual_index(edges), -- (every import a qualifier names, CART-2268)
            addref = addref,
            adduse = function (e) edges[#edges + 1] = e end,
            add_names = function (f, s) data.names[f] = s end,
        }
        for _, file in ipairs(files) do
            local buf = mentions[file]
            if buf then reduce_mentions(file, buf, L) end
        end
        M.index_definitions(data) -- (a defined name is in its file's entry, CART-1008)
        -- stdlib RESOLUTION face ([[cartograph-stdlib-profile]]): mint external
        -- std nodes for std-aliased calls. Runs here for the INLINE full extract
        -- (global, single data); the parallel PARENT does it in relink instead.
        if data.stdaliases then mint_std_nodes(data, node_index) end
        -- profile resolution face: mint <runtime>::<method> nodes for a minting
        -- profile's disposed framework calls (ruby-rails). Same inline-vs-relink split.
        -- (a FEDERATED extraction — opts.profile_mint = false — leaves the disposed calls as PORTS: the profile is
        -- mounted as its own band and the linkage is derived over the namespace, cartograph.federation)
        if bounds and data.profile_mint ~= false then
            M._mint_with_returns(data, node_index, exact, addref, function () return M._mint_bounds(data, node_index, bounds) end)
        elseif active_profile and active_profile.mint and data.profile_mint ~= false then
            M._mint_with_returns(data, node_index, exact, addref, function () return (mint_profile_nodes(data, node_index, active_profile)) end)
        end
    else
        -- the parallel driver needs each slice's function extents AND
        -- mention buffers to run the reduce later (all decisions global)
        data.fn_ranges = fnRanges
        data.mentions = mentions
    end

    -- minified bundles as OPAQUE frontiers: visible modules, no parsed
    -- content — descend reaches into them by lazy text search (store)
    local okc, cfg = pcall(require, 'cartograph.config')
    if #minified > 0 and not (okc and cfg.unparsed == false) then
        data.unparsed = minified
        for _, f in ipairs(minified) do
            nodes[#nodes + 1] = { id = f, name = f, kind = 'module', file = f,
                unparsed = true, order = -1,
                range = { start = { line = 0, char = 0 }, ['end'] = { line = 0, char = 0 } } }
        end
    end
    -- container files whose grammar is missing already have their frontier
    -- module node; the list feeds the same lazy text-search descend
    if #cunparsed > 0 then
        data.unparsed = data.unparsed or {}
        for _, f in ipairs(cunparsed) do
            table.insert(data.unparsed, f)
        end
    end
    data.no_parser = next(no_parser) and vim.tbl_keys(no_parser) or nil
    -- CONST-FOLD post-pass (ladder step 1): upgrade identifier call args to
    -- literals where the name folds to a same-file set-once scalar constant.
    -- Baked into calls here so parallel workers + relink inherit folded argv.
    local _pcf = pstart()
    constfold.fold(calls, constDefs)
    padd('constfold', _pcf)
    -- Module-level calls get their REGION owner, off an index built from the NODES so
    -- both drivers see the same regions.
    --
    -- ONLY WHERE RESOLUTION IS FINAL. A worker CHUNK resolves against its slice, and
    -- relink later recomputes those verdicts against the whole graph ("a worker's
    -- slice-local refusal is stale"). An edge, once added, is never retracted — so
    -- attributing inside a chunk LEAKED two haskell edges whose calls relink then
    -- correctly un-resolved: inline had 10 region-owned edges, parallel 12, and the
    -- matrix `par` column failed on 12 corpora. Same guard, and the same reason, as
    -- the fold below: a chunk's work is provisional.
    if not (opts and (opts.skip_idpass or opts.defs_only or opts.dataflow_only)) then
        own_module_calls(#calls, function (i, f) return calls[i][f] end,
            region_index(data.nodes), addref, M._code_ids(data.nodes))
        M._anon_edges(data.nodes, parent_fn, region_index(data.nodes), addref, refEdge) -- (CART-2319)
    end
    -- fat-record migration P3: fold df/flow at PRODUCTION so the fat records never persist
    -- past extraction (ingest's fold becomes an idempotent no-op via data._dfcol/_flowcol;
    -- the folded columns are now serializable — P3a — so the cache round-trips the FOLDED
    -- form). SKIP for worker CHUNKS (skip_idpass): their per-chunk cols can't merge; the
    -- parallel PARENT folds the merged graph. Readers are fold-agnostic (P2), so unaffected.
    -- opts.raw_flow: an ORACLE's opt-out (CART-2105) — the matrix's fold column round-trips RAW rows through the fold,
    -- and since this fold no extracted graph held any, so the oracle had checked nothing on any corpus
    if not (opts and (opts.skip_idpass or opts.defs_only or opts.dataflow_only or opts.raw_flow)) then
        dfmod.fold(data)
        flowmod.fold(data)
    end
    -- both reg-minting passes have run by here; collapse the pair (CART-0627)
    M.dedupe_reg(data.edges)
    if M.PROFILE then padd('total', prof._t0); data.prof = prof end
    return data
end

-- THE RESOLUTION INDEX (merging-strategies first cut, [[cartograph-merging-
-- strategies]]): everything resolution needs to look a name/id up, derived PURELY
-- from the node set — `exact`/`tail` (name & last-segment → fn/method nodes,
-- torn/decl-filtered + zig altkeys), `node_index` (id → node), and the literal-
-- name aperture facts (apertures/ns_pfx/global_witness). relink built these inline
-- (the whole-graph merge peak = building this over the full node set + the edges);
-- factoring it into ONE first-class object is the seam that lets the index be
-- built compact/shared and resolution run somewhere OTHER than a central whole-
-- graph pass (index-and-reduce, per-shard, on-demand). Behavior-frozen: same
-- values relink built inline (node_index over ALL nodes is order-independent;
-- exact/tail insertion order preserved; global_witness is a min). elang_for
-- (module upvalue) supplies the literal-name disposition.
local function build_index(nodes)
    local exact, tail, node_index = {}, {}, {}
    local apertures, ns_pfx, global_witness = {}, {}, nil
    for _, n in ipairs(nodes) do
        node_index[n.id] = n
        if (n.kind == 'function' or n.kind == 'method') and not n.torn
            and not n.override
            and not n.decl -- a prototype declaration is not a call target
            and not n.anon then -- nor an anonymous fn (CART-1490: link leaves it out too)
            exact[n.name] = exact[n.name] or {}
            table.insert(exact[n.name], n)
            local tl = n.name:match('([%w_]+)$')
            if tl and tl ~= n.name then
                tail[tl] = tail[tl] or {}
                table.insert(tail[tl], n)
            end
            -- persisted extra exact keys (zig value-receiver dual-key)
            if n.altkeys then
                for _, k in ipairs(n.altkeys) do
                    exact[k] = exact[k] or {}
                    table.insert(exact[k], n)
                end
            end
        end
    end
    for _, n in ipairs(nodes) do
        if n.kind == 'module' and M._eval_apertures(n.apertures) then
            local ap = M._eval_apertures(n.apertures)
            apertures[n.file] = ap
            if not global_witness or n.file < global_witness.file then
                global_witness = { file = n.file, line = ap[1].line }
            end
        elseif n.kind == 'function' or n.kind == 'method' then
            local pfx = n.name:match('^([^/#]+)[/#]')
            if pfx then
                local _, dsp = elang_for(n.file)
                if dsp and dsp.literal_names then ns_pfx[pfx] = true end
            end
        end
    end
    return { exact = exact, tail = tail, node_index = node_index,
        apertures = apertures, ns_pfx = ns_pfx, global_witness = global_witness }
end
M.build_index = build_index -- exposed as the seam a per-shard / on-demand resolver reuses

-- build_symtab — the LIGHT resolution index (federation F2 step 3, [[cartograph-band-
-- federation]] / [[cartograph-consumer-federation]]). Same exact/tail keying as build_index,
-- but each entry is a compact STUB {id, kind, file, name} — the fields cross-band resolution
-- actually reads (bandlink/bandresolve touch id/kind/file(lang) only) — NOT the full node
-- (flow/df = 69-90% of a node's bytes, analysis payload never read by resolution; measured by
-- f2peak). This is the SYMBOL-TABLE INDIRECTION: hold this flat table, stream/defer the heavy
-- detail. Resolution-equivalent to build_index (symtabgate proves f2gate verdicts identical);
-- resident is ~5-20% of the full index (the fan-out-free peak win f2peak modelled).
local function build_symtab(nodes)
    local exact, tail, node_index = {}, {}, {}
    local apertures, ns_pfx, global_witness = {}, {}, nil
    for _, n in ipairs(nodes) do
        -- node_index covers EVERY node (mirrors build_index — call targets / enclosing fns
        -- are looked up by id regardless of kind/torn/decl). The resolution read-set (audited
        -- off M.relink): id/kind/file/name + ret/retclass/arrow/exported/escapes/cbarg; NOT flow/df
        -- (the analysis payload). exact/tail/node_index alias the SAME stub so a cbarg write
        -- via exact is visible via node_index (relink mutates cbarg in-pass).
        -- params/locals/dfdef feed callee_binding (the local-shadow / fn-value gate).
        -- dfdef = the light NAME-SET df defines (the only df projection resolution reads
        -- — hasdf) — carried instead of the heavy df.stmts.
        local dfdef
        for _, st in ipairs(dfmod.stmts(n)) do -- dual-mode: folded OR raw (fold-agnostic)
            for _, d in ipairs(st.def or {}) do
                dfdef = dfdef or {}; dfdef[d] = true
            end
        end
        local stub = { id = n.id, kind = n.kind, file = n.file, name = n.name, order = n.order or (n.range and n.range.start and n.range.start.line), mtab = n.mtab, mlit = n.mlit, drk = n.drk,
            ret = n.ret, retclass = n.retclass, retflow = n.retflow, cpath = n.cpath, nsp = n.nsp, retmod = n.retmod, retcall = n.retcall, basis = n.basis, abody = n.abody, incl = n.incl, clink = n.clink, flocal = n.flocal, arrow = n.arrow,
            vfn = n.vfn, -- (the callback upgrade's target test in a language without bare method values, CART-1969)
            exported = n.exported, escapes = n.escapes, fnlocal = n.fnlocal, cbarg = n.cbarg,
            -- `override` rides along or the monkey-patch fence dies in the copy
            -- and the parallel graph disagrees with the inline one (CART-0616)
            override = n.override,
            rtpatch = n.rtpatch, -- (the patch witness, M._patch_gate — CART-1888)
            -- (the arity pass reads a varargs mark and a synthesized member's mark; resolve's synth filter reads ovl, CART-2121)
            variadic = n.variadic, synth = n.synth, ovl = n.ovl,
            params = n.params, locals = n.locals, dfdef = dfdef }
        node_index[n.id] = stub
        if (n.kind == 'function' or n.kind == 'method') and not n.torn and not n.decl
            and not n.override and not n.anon then
            exact[n.name] = exact[n.name] or {}
            table.insert(exact[n.name], stub)
            local tl = n.name:match('([%w_]+)$')
            if tl and tl ~= n.name then
                tail[tl] = tail[tl] or {}
                table.insert(tail[tl], stub)
            end
            if n.altkeys then
                for _, k in ipairs(n.altkeys) do
                    exact[k] = exact[k] or {}
                    table.insert(exact[k], stub)
                end
            end
        end
    end
    -- aux tables relink also reads (light): apertures (literal-name langs), ns_pfx, witness.
    -- non-def nodes aren't in node_index (resolution never looks them up by id).
    for _, n in ipairs(nodes) do
        if n.kind == 'module' and M._eval_apertures(n.apertures) then
            local ap = M._eval_apertures(n.apertures)
            apertures[n.file] = ap
            if not global_witness or n.file < global_witness.file then
                global_witness = { file = n.file, line = ap[1].line }
            end
        elseif n.kind == 'function' or n.kind == 'method' then
            local pfx = n.name:match('^([^/#]+)[/#]')
            if pfx then
                local _, dsp = elang_for(n.file)
                if dsp and dsp.literal_names then ns_pfx[pfx] = true end
            end
        end
    end
    return { exact = exact, tail = tail, node_index = node_index,
        apertures = apertures, ns_pfx = ns_pfx, global_witness = global_witness }
end
M.build_symtab = build_symtab -- the F2 light index (drop-in for build_index's resolution reads)

--- Re-resolve name-matched links over a (possibly spliced) graph: every
--- call lacking `to` gets another chance against the CURRENT node set,
--- and its ref edge is added (deduped against existing edges). Mirrors
--- extract()'s resolution semantics — same-file non-cbarg priority,
--- unique-tail fallback, stdlib gates, min-length guard. Used by live
--- refresh, where a changed file's calls (and other files' calls INTO
--- the changed file) need relinking.
--- opts.only (CART-1439, EARLY CUTOFF): a set of files — re-resolve only THEIR calls (the main loop, the pipeline,
--- module ownership); every other call keeps its resolution. Sound only when the caller has established that nothing
--- outside those files can resolve differently: refresh.splice passes it for an edit that left every refreshed file's
--- INTERFACE unchanged (no name added, removed or re-shaped, no uniqueness flipped, nothing deleted), with `only` =
--- every file the splice touched (the refreshed ones and those whose calls it remapped or re-opened). The cbarg
--- pre-scan stays whole-graph (it reads module-level calls only: cheap), so a re-extracted node is marked as a full
--- relink marks it. The refresh-parity discovery is its oracle.
function M._relink(data, touched, opts)
    local only = opts and opts.only
    local relset = {}
    for _, n in ipairs(data.nodes) do
        if n.kind == 'module' then relset[n.file] = true end
    end
    -- overlay packs: mirror extract's composition so relink's resolve uses the
    -- same (rails) vocab. Synth nodes are already in data.nodes (indexed below).
    local active_packs = {}
    for _, pn in ipairs(data.packs or {}) do
        if M.packs[pn] then active_packs[#active_packs + 1] = M.packs[pn] end
    end
    -- PREFER WHAT THE GRAPH WAS BUILT WITH. data.profile is set by extract (detected
    -- or overridden) and restored by cache's empty_data on a warm graph, so it is the
    -- authoritative answer; re-deriving from the shape would silently drop an override
    -- at relink and refresh time. Falls back to detection when absent — the old
    -- behaviour on every graph with no profile recorded.
    --
    -- DELIBERATELY NOT THROUGH env_usable. That fence exists for USER input, where a
    -- bad name must be an error rather than a silent fallback. `data.profile` is our
    -- OWN recorded value, already validated when it was chosen, so re-validating it
    -- here would only create a new failure mode: a warm graph naming a profile since
    -- renamed or removed would make relink THROW instead of degrading to detection.
    -- ★ BOUNDARIES FIRST (CART-2108): a polyglot graph carries data.profiles — its per-file assignment — and its
    -- data.profile is only the display summary ('node+otp' loads nothing), so relink reads the structure, never the name
    local bounds = data.profiles and require('cartograph.boundary').from_data(data.profiles) or nil
    local active_profile = not bounds and ((data.profile and _profile_mod.load(data.profile))
        or active_profile_for(data.root, nil, require('cartograph.source').transport(data))) or nil
    -- record the active profile on the parallel-parent result too (extract stamps
    -- it inline; relink is the parallel path — keep the provenance field consistent)
    if active_profile then data.profile = active_profile.runtime end
    local eff_spec = spec_overlay(active_packs, active_profile, bounds)
    local scope_cache = {}
    local function scope_of(f)
        if scope_cache[f] == nil then
            local _, sp = elang_for(f)
            scope_cache[f] = sp and sp.scope
                and sp.scope(f, relset, data.root, require('cartograph.source').transport(data)) or false
        end
        return scope_cache[f] or nil
    end
    -- THE INDEX (one first-class object; the merging-strategies seam). node_index
    -- is available immediately (was built later inline — order-independent, so
    -- earlier is equivalent). federated_resolve (F2 step 3b, default off): resolution
    -- runs off the LIGHT symbol table (stubs, no flow/df) instead of full nodes —
    -- the correctness milestone (gate --parallel per-item IDENTITY is the oracle);
    -- the peak drop lands once detail is streamed off residency (step 3c).
    local index = (require('cartograph.config').federated_resolve and build_symtab
        or build_index)(data.nodes)
    local exact, tail, node_index = index.exact, index.tail, index.node_index
    -- (the MONKEY-PATCH FENCE over the merged graph, as extract applies it: a def that reassigns a member of a module
    -- another file declares is no call target. A slice cannot see the other file, so its nodes carry no `override` —
    -- and relink had linked 96 repo calls to a spec's stub `store.is_index_only = function` instead, CART-1733)
    M._drop_overrides(data.nodes, data.edges, exact, tail)
    local apertures, ns_pfx, global_witness = index.apertures, index.ns_pfx, index.global_witness
    local aperture_refusal = aperture_refuser(ns_pfx, apertures, global_witness)
    local refEdge, regEdge = {}, {}
    for _, e in ipairs(data.edges) do
        if e.kind == 'ref' then refEdge[e.from .. '\31' .. e.to] = e
        elseif e.kind == 'reg' then regEdge[e.from .. '\31' .. e.to] = e end
    end
    -- ★ RELINK RE-ADDS WHAT IT ALREADY HAS (measured on our tree, CART-1439): every module-level call's region edge
    -- re-appended its site on EVERY relink (own_module_calls walks every call) — ~280 duplicate sites a save, and
    -- xlang.link ~1,700 more (fixed there); 39,671 at-sites became 41,644 / 43,623 / 45,602 over three saves and the
    -- occurrence counts (`×N`) grew with them. A site the edge held
    -- BEFORE this relink is matched, as a MULTISET (two calls on one line stay two), and not appended again; what IS
    -- new — an edge, a site, a flag — marks its file touched, or the O(diff) cache save keeps the old shard.
    -- Extraction keeps the plain adder: there every site is new.
    local addref
    do
        local raw_add = ref_adder(refEdge, data.edges)
        local state = {}
        local function same_site(a, b)
            if rawequal(a, b) then return true end
            if a == nil or b == nil then return false end
            return atr.sl(a) == atr.sl(b) and atr.sc(a) == atr.sc(b) and atr.el(a) == atr.el(b) and atr.ec(a) == atr.ec(b)
        end
        local function mark(from) if touched then touched[from:match('^(.-)::') or from] = true end end
        addref = function (from, to, at, inferred, tinf)
            local e = refEdge[from .. '\31' .. to]
            if e then
                local st = state[e]
                if not st then st = { base = #e.at, used = {} }; state[e] = st end
                for j = 1, st.base do
                    if not st.used[j] and same_site(e.at[j], at) then
                        st.used[j] = true
                        if not inferred and e.inferred then e.inferred = nil; mark(from) end
                        if tinf and not e.tinf then e.tinf = true; mark(from) end
                        return
                    end
                end
            end
            raw_add(from, to, at, inferred, tinf)
            mark(from)
        end
    end
    local regok = {} -- (the reg pairs this relink minted or re-confirmed: a stale worker upgrade's pair is retracted)
    local function addreg(from, to, at)
        local k = from .. '\31' .. to
        regok[k] = true
        if regEdge[k] then return end -- already registered from this module
        local e = { from = from, to = to, kind = 'reg', at = at and { at } or {} }
        regEdge[k] = e
        data.edges[#data.edges + 1] = e
    end
    local regstale = {}
    -- (file .. '\31' .. def id) -> { [line] = true }: a module-level argument's occurrences of a registration the
    -- global judgment did not confirm (CART-0700)
    local regsite = {}
    M._mark_ext_supers(data, data.edges) -- (CART-2079)
    local bind_of, binding_reaches = binding_index(data.edges, function () return data.extends, data.implements, exact end)
    local project_classes -- CART-1077: lazily, the class names the project defines, extends or implements
    M._set_clink(data.nodes, data.edges) -- the C/C++ join bridge's extern "C" evidence + included sources (CART-1079/1081)
    local function resolve_name(name, file)
        -- short names: same-file tier only (see extract's resolve, the
        -- synjs q3 witness); cross-file fallbacks stay noise-gated
        local short = #name < 3
        local clang, spec = elang_for(file)
        spec = eff_spec(clang, spec, file) -- overlay pack (rails vocab in stdlib_names)
        local snames = spec and spec.stdlib_names or {}
        if snames[name] then return nil, nil, nil, EXT.vocab end
        local cands = exact[name]
        -- (a name never crosses LANGUAGES — the fit below refuses every foreign candidate — so a list of only foreign
        -- ones is NO candidate at all: luajs/pack.js re-implements `sub`, `gsub`, `parent`, `named_child` in JS, and
        -- 2458 Lua calls were refused `blocked` on them instead of reaching the profile's rungs, CART-1568)
        if cands then cands = M._lang_list(cands, clang); if #cands == 0 then cands = nil end end
        -- (a project def UNDER A STDLIB PREFIX — `table.sort = function …` inside a tactic — is a RUNTIME OVERRIDE: a
        -- call in another file reaches the builtin unless that code has run, so only its own file binds to it. Through
        -- this tier core's `table.sort` had reached sort-ties.lua's override, and every basis fn that sorts read
        -- workload.lua's hedges — CART-1499)
        if cands and spec and spec.stdlib_prefixes then
            for _, pre in ipairs(spec.stdlib_prefixes) do
                if name:sub(1, #pre) == pre then
                    local own = M._prefix_own(cands, file, spec)
                    if #own == 0 then return nil, nil, nil, EXT.prefix end
                    cands = own
                    break
                end
            end
        end
        -- the stdlib TAIL gate guards the fallbacks below; an exact match
        -- on a fully-qualified name (Engine::new) clears first. Literal-
        -- name languages (bash) have no qualification syntax at all — a
        -- slashed fn like ble/bash/read must not vocab-die on tail `read`
        if not cands and not (spec and spec.literal_names)
            and snames[name:match('([%w_%-]+)$') or ''] then
            -- ★★★ AN ORACLE THAT CONFIRMS THE WHOLE PATH OUTRANKS A HAND-WRITTEN
            -- TAIL WORD (CART-0805). This gate exists to stop promiscuous tail
            -- matching, and the word list it consults is a curated guess — the JS
            -- spec's `stdlib_names` lists createElement, appendChild,
            -- querySelectorAll and forty more by hand. A distilled surface states
            -- `document.createElement` EXACTLY, and it was being refused before it
            -- was ever asked: every DOM call in jquery died here as `refused:
            -- vocab`, with the browser profile loaded and holding the key.
            -- ⚠ THE TEST IS THE EXACT DOTTED NAME, not the profile's namespace
            -- set: `prof_ext` would answer for anything rooted at a known
            -- namespace, which would trade a refusal for an UNMINTED disposition
            -- and move counts without resolving anything. Only a path the oracle
            -- spells out earns the bypass, and mint_path asks it again at mint
            -- time, so the surface answers twice.
            local prof = spec and spec._profile
            if prof and prof.sigs and prof.sigs[name] then
                return nil, nil, nil, EXT.stdlib
            end
            -- ★★★ AND THE UNIQUE-OWNER RUNG (CART-0806). The path is not one the
            -- surface states — `elem.getAttribute` names a local — but the MEMBER
            -- is: `getAttribute` is a callable member of Element and of nothing
            -- else in the platform. Two gates, and the second is the one that
            -- makes this sound rather than merely plausible:
            --   · the surface must name exactly ONE callable owner, so `get`
            --     (14 owners), `add` (10) and `addEventListener` (230) refuse;
            --   · ⚠ THE PROJECT MUST NEVER NAME IT. If this corpus defines a
            --     `find` anywhere, `find` is a word this project uses for its own
            --     purposes and Array's is a coincidence — measured, jquery blocks
            --     25 calls that way and converse.js 1371. The evidence is the
            --     corpus's own index, which is why this decision cannot live in
            --     the profile.
            local tn = prof and name:match('([%w_%-]+)$')
            if tn and prof.uniq_member and not M._lang_any(tail[tn], clang) and not M._lang_any(exact[tn], clang)
                and prof.uniq_member(tn) then
                return nil, nil, nil, EXT.stdlib_uniq
            end
            return nil, nil, { rule = 'vocab' }
        end
        if cands then
            local same, samedup
            for _, n in ipairs(cands) do
                if n.file == file and not n.cbarg then
                    if same then -- ambiguous within the file: refuse
                        samedup = samedup or { same }
                        samedup[#samedup + 1] = n
                    else
                        same = n
                    end
                end
            end
            if samedup then return nil, nil, M._samefile_refusal(samedup) end
            if same then return same, false end
            if short then return nil, nil, nil, EXT.short end -- no same-file binder: noise floor
            -- workspace-unique, but never across a scope boundary (rust
            -- crates: bare names cannot legally cross); dotted callees
            -- are method syntax and never match free functions
            local sc = scope_of(file)
            -- QUALIFIED references (pkg.Fn, x.method) are how code legally
            -- crosses a scope boundary, so they match globally — rust
            -- additionally knows x.f() is method dispatch; bare
            -- identifiers never cross, so their uniqueness is scope-local
            -- (`::` is a qualified receiver too — Class::m explicitly names
            -- the class and crosses packages, same as the tail path below)
            local dotted = name:find('.', 1, true) ~= nil
                or name:find('->', 1, true) ~= nil
                or name:find('::', 1, true) ~= nil
                or (spec and spec.hash_qualified
                    and name:find('#', 1, true) ~= nil)
            local fitset = {}
            local elim = 0 -- candidates dropped ONLY by file-local confinement (see M._torn_twins)
            for _, n in ipairs(cands) do
                local fits
                if dotted then
                    fits = not (spec and spec.dot_calls_are_methods)
                        or n.kind == 'method'
                    -- WoW addons: a qualified/method name's receiver is
                    -- the addon's OWN object (its vendored Ace copy) —
                    -- qualified names stay scope-local too. Single-scope
                    -- trees ('' everywhere) are unaffected.
                    if fits and spec and spec.qualified_scope_local then
                        fits = sc == nil or scope_of(n.file) == sc
                    end
                else
                    fits = sc == nil or scope_of(n.file) == sc
                end
                -- a name never crosses LANGUAGES: that is xlang's job,
                -- explicit and string-keyed — js .replace() must not
                -- tail-match a ruby #replace
                if fits and not M._join_lang_ok(n, clang, dotted) then fits = false end
                -- a confined file-local is not a candidate for a call in another
                -- file, however unique its name is here (CART-0230)
                if fits and confined(n, file) then fits = false; if n.flocal then elim = elim + 1 end end
                if fits then fitset[#fitset + 1] = n end
            end
            if #fitset == 1 then
                local tw = elim > 0 and M._torn_twins(name, fitset[1])
                if tw then
                    for _, t in ipairs(tw) do fitset[#fitset + 1] = t end
                    return nil, nil, refusal('ambiguous', fitset)
                end
                return fitset[1], true
            end
            -- the refusal is a PLACE: who was refused, and by which rule
            return nil, nil, refusal(#fitset > 1 and 'ambiguous' or 'blocked',
                #fitset > 0 and fitset or cands)
        end
        if short then return nil, nil, nil, EXT.short end -- free short name: noise floor holds
        -- receiver-evidence keys (ruby `Foo.bar`) are exact-or-nothing: an
        -- exact miss is an honest frontier, never a promiscuous tail guess
        if spec and spec.exact_only_key and spec.exact_only_key(name) then
            return nil, nil, nil, EXT.exact
        end
        for _, pre in ipairs(spec and spec.stdlib_prefixes or {}) do
            if name:sub(1, #pre) == pre then
                local pd = M._prefix_profile_def(name, spec, tail)
                if pd then return pd, true end
                return nil, nil, nil, EXT.prefix
            end
        end
        -- literal-name languages never tail-match: a bash command names
        -- its function EXACTLY (slashes are just characters), so `split`
        -- must not fuzzy-hit thousands of ble/string#split-style defs —
        -- an unknown name is an external command, not a near-miss...
        -- UNLESS it wears a known fn namespace and the corpus contains
        -- conjuring sites: then refusal-with-witness (the aperture)
        if spec and spec.literal_names then
            local ar = aperture_refusal(name, file)
            if ar then return nil, nil, ar end
            return nil, nil, nil, prof_ext(spec, name) or EXT.nodef
        end
        -- ★ A TYPED RECEIVER OF A NON-PROJECT CLASS (CART-1077): `TProtocol::getScheme`, `TBaseHelper::compareTo`.
        -- qualify_call named the receiver's DECLARED class; no project def carries that class and no project class
        -- extends or implements it, so no project method can be the target: external. The tail join below (every
        -- getScheme in the tree) answered a question the code had already answered. A PROJECT class without the
        -- method (inherited from a parent) keeps the old path, and so does any class a project class derives from.
        -- (a language whose `::` is also a MODULE PATH — rust's `Self::m`, `util::f` — opts out: qualified_external = false)
        if spec and spec.qualify_call and spec.qualified_external ~= false then
            local qcls = name:match('^([%w_$%.]+)::[%w_]+$') -- a dotted head is a FULLY qualified JDK class
            if qcls then
                if not project_classes then
                    project_classes = {}
                    for k in pairs(exact) do
                        local c = k:match('^([%w_$]+)::')
                        if c then project_classes[c] = true end
                    end
                    for _, e in ipairs(data.extends or {}) do
                        if e.child then project_classes[e.child] = true end
                        if e.parent and not e.ext then project_classes[e.parent] = true end -- (a library parent: CART-2079)
                    end
                    for _, e in ipairs(data.implements or {}) do
                        -- (not the head's IMPORT, and not a library supertype's name: `imp` is a fully qualified
                        -- java.time... path, and as a "project class" it opened the tail join to DateTime::query, CART-2079)
                        for k, v in pairs(e) do
                            if type(v) == 'string' and k ~= 'imp' and not (e.ext and k ~= 'child' and k ~= 'file') then
                                project_classes[v] = true
                            end
                        end
                    end
                end
                if not project_classes[qcls] then return nil, nil, nil, EXT.typed end
            end
        end
        local tl = name:match('([%w_]+)$')
        local tc = M._tail_list(tail, exact, tl, clang)
        -- (a `::`-qualified call reaches the BARE definitions too, where the spec records namespaces: the tail list holds the
        -- `X::f` methods and answers first, so the free `f` of a namespace — exact's — was never a candidate: 7kaa's
        -- `::seek(file, …)` saw five classes' seek and not file_util.cpp's, CART-2148)
        if tc and tail[tl] and exact[tl] and spec and spec.def_namespace and name:find('::', 1, true) then
            tc = M._union_ids(tail[tl], exact[tl])
        end
        -- (a BARE call binds a bare name only, in a language with no implicit receiver — Lua's `tonumber(x)` is the
        -- builtin, never some file's `T.tonumber` field: the tail join linked 714 such calls on lua/ to a wrong def and
        -- refused ~3,100 more as ambiguous (CART-1487). The exact tier above already tried the bare definitions, so
        -- the call falls through to the profile / nodef disposition)
        if tc and spec and spec.bare_calls_bind_bare and not name:find('[%.:]') and not name:find('->', 1, true) then tc = nil end
        -- (and a tail list of only FOREIGN definitions is none: admits() refuses each, and the call was refused `blocked`
        -- on luajs/pack.js's JS STRING.sub instead of reaching the profile / nodef disposition — 2423 Lua calls, CART-1568)
        if tc then tc = M._lang_list(tc, clang); if #tc == 0 then tc = nil end end
        if tc then
            local sc = scope_of(file)
            local dotted = name:find('.', 1, true) ~= nil
                or name:find('->', 1, true) ~= nil
                or name:find('::', 1, true) ~= nil
                or (spec and spec.hash_qualified
                    and name:find('#', 1, true) ~= nil)
            local elim = 0 -- candidates dropped ONLY by file-local confinement (see M._torn_twins)
            local function admits(n)
                local fits
                if dotted then
                    fits = not (spec and spec.dot_calls_are_methods)
                        or (n.kind == 'method' and not M._global_q(name)) or M._ns_fits(spec, name, n)
                    -- (a class-qualified call: that class's method or a base's, CART-2173)
                    if fits and n.kind == 'method' and spec and spec.dot_calls_are_methods
                        and not M._qclass_fits(spec, name, n, M._qclass_index(data)) then fits = false end
                    -- WoW addons: a qualified/method name's receiver is
                    -- the addon's OWN object (its vendored Ace copy) —
                    -- qualified names stay scope-local too. Single-scope
                    -- trees ('' everywhere) are unaffected.
                    if fits and spec and spec.qualified_scope_local then
                        fits = sc == nil or scope_of(n.file) == sc
                    end
                else
                    fits = sc == nil or scope_of(n.file) == sc
                end
                -- a name never crosses LANGUAGES: that is xlang's job,
                -- explicit and string-keyed — js .replace() must not
                -- tail-match a ruby #replace
                if fits and not M._join_lang_ok(n, clang, dotted) then fits = false end
                if fits and confined(n, file) then fits = false; if n.flocal then elim = elim + 1 end end -- CART-0230
                -- the binding the CALL SITE wrote down beats a corpus-wide
                -- name match (CART-0628)
                -- ★ A BOUND RECEIVER IS NOT THIS PASS'S BUSINESS AT ALL. The
                -- first cut admitted candidates the binding could REACH, which
                -- resolved the right target and marked it `inferred` — pre-empting
                -- resolve_module_alias and DOWNGRADING a binding-derived edge to a
                -- name-match tier. Caught by the luals-oracle spec, which asserts
                -- exactly that tier. So: decline, and let the alias pass answer.
                -- Where it cannot (the bound module does not declare the member,
                -- nor re-export it) the call stays REFUSED WITH CANDIDATES, which
                -- is the honest end of CART-0628.
                if fits and dotted and M._RSELFNODE and M._self_field_veto(name, n, M._RSELFNODE) then -- (relink's copy)
                    fits = false
                    M._RSELFVETOED = M._RSELFVETOED or {}
                    M._RSELFVETOED[#M._RSELFVETOED + 1] = n
                end
                if fits and dotted then
                    local recv = name:match('^([%w_]+)[%.:]')
                    local tgt = recv and M._bound_at(bind_of, file, recv, M._RCRK)
                    if tgt then
                        -- THE DIRECT CASE IS THE ALIAS PASS'S, NOT THIS ONE'S.
                        -- Admitting it here resolves the right target and stamps it
                        -- `inferred`, DOWNGRADING a binding-derived edge to a
                        -- name-match tier — the luals-oracle spec asserts exactly
                        -- that tier and caught it.
                        -- A RE-EXPORT IS THE OPPOSITE CASE: resolve_module_alias
                        -- does not follow barrels, so declining those too would
                        -- trade ghost's 114 wrong edges for ~372 correct ones.
                        -- Anything the binding cannot reach at all is the bug this
                        -- guard exists for and is refused.
                        -- (a DEEPER chain `pkg.Var.Method` is no direct case: the alias pass resolves `pkg.Member`, and the
                        -- binding only says which package the receiver lives in — hugo's metadecoders.Default.Unmarshal…
                        -- went blocked the moment its import resolved, CART-1580)
                        local deep = name:match('^[%w_]+[%.:][%w_]+[%.:]') ~= nil
                        -- (a CLASS binding — no re-exports, CART-0671 — makes only the bound class's own member the
                        -- direct case: another class of the same file is reached as a supertype or not at all)
                        local noreexp = spec and spec.import_reexports == false
                        local direct = tgt == n.file and (not noreexp or (n.name or ''):sub(1, #recv + 2) == recv .. '::')
                        fits = (deep or not direct) and binding_reaches(tgt, n.file,
                            spec and spec.import_unit == 'directory', noreexp, recv)
                    end
                end
                return fits
            end
            -- ── RECEIVER-PATH AGREEMENT, before the tail-vs-exact preference.
            -- A call `a.b.m` and a candidate named `b.m` agree on the RECEIVER, which
            -- the bare tail `m` says nothing about. Where exactly one admitted
            -- candidate agrees, that is a better answer than whichever index happened
            -- to answer first — and it is the only receiver question a NAME can settle
            -- (see recv_agrees). ADDITIVE BY CONSTRUCTION: a unique agreement either
            -- fills a call the tail preference left ambiguous, or corrects one it
            -- resolved to a candidate whose receiver contradicts the call's; with no
            -- unique agreement the block below runs exactly as it did.
            if dotted then
                local agree
                local lt, le = tail[tl], exact[tl]
                for _, list in ipairs({ lt and M._lang_list(lt, clang) or {}, le and M._lang_list(le, clang) or {} }) do
                    for _, n in ipairs(list) do
                        if (recv_agrees(name, n.name) or M._ns_fits(spec, name, n)) and admits(n) then -- (a namespace path agrees as well, CART-2148)
                            if agree and agree.id ~= n.id then agree = nil; goto no_agree end
                            agree = n
                        end
                    end
                end
                if agree then return agree, true end
                ::no_agree::
            end
            local fitset = {}
            elim = 0
            for _, n in ipairs(M._lang_list(tc, clang)) do
                if admits(n) then fitset[#fitset + 1] = n end
            end
            if #fitset == 1 then
                local tw = elim > 0 and M._torn_twins(name, fitset[1])
                if tw then
                    for _, t in ipairs(tw) do fitset[#fitset + 1] = t end
                    return nil, nil, refusal('ambiguous', fitset)
                end
                -- ★ A BUILTIN TYPE'S METHOD ON AN UNTYPED RECEIVER HAS TWO OWNERS (CART-1150): the string library's and this
                -- one project def's. This line is the GUESS — the workspace-unique name, no receiver evidence (a receiver
                -- that AGREES by name returned above) — so a string-library member refuses here instead, its candidate
                -- named. Several candidates already refused as `ambiguous`, none left the call outside: both unchanged.
                -- `self:m()` resolves before this; a receiver typed as a string was keyed `string.*` at extraction.
                local mem = spec and spec.method_vocab and name:match(':([%w_]+)$')
                if mem and spec.method_vocab[mem] then return nil, nil, refusal('vocab', fitset) end
                return fitset[1], true
            end
            return nil, nil, refusal(#fitset > 1 and 'ambiguous' or 'blocked',
                #fitset > 0 and fitset or tc)
        end
        return nil, nil, nil, prof_ext(spec, name) or EXT.nodef
    end
    -- (a runtime patch is a WITNESS, not a target: a foreign call it would be picked for is refused, CART-1888)
    local function resolve(name, file) return M._patch_gate(file, resolve_name(name, file)) end
    local n = 0
    -- CALL ACCESS is representation-neutral (callview, the record-fold PEAK arc):
    -- relink's base resolve loop + the cbarg pre-scan + the pipeline (via ctx.cv)
    -- read/write calls INDEX-FORM over the columnar store when the parent holds
    -- one (data._callstore), else raw records. [[cartograph-record-fold-arc]]
    local full_cv = require('cartograph.callview').of(data)
    -- (the CUTOFF's view: the same call records, only those of `only`'s files — writes land on the records)
    local vdata = data
    if only then
        -- ... and every UNRESOLVED call elsewhere whose name (or its tail) a refreshed file defines: its refusal lists
        -- candidate IDS, and an id carries its line — an edit that moved `M.match` 102 -> 115 rewrites every refusal
        -- naming it (the oracle's second difference). A refusal depends only on the definitions sharing the name.
        local names = opts.names or {}
        local function named(c)
            local nm = c.full or c.callee
            return nm and (names[nm] or names[nm:match('([%w_]+)$') or ''])
        end
        local sub = {}
        for _, c in ipairs(data.calls or {}) do
            if only[c.file] or (not c.to and named(c)) then sub[#sub + 1] = c end
        end
        vdata = setmetatable({ calls = sub }, { __index = data })
    end
    local cv = only and require('cartograph.callview').of(vdata) or full_cv
    local cget, cset = cv.get, cv.set
    -- cbarg pre-scan, mirroring extract's: marks are resolution INPUT and
    -- must be complete before the pass (see extract; --parallel parity).
    -- An arg a WORKER already upgraded arrives as k='func' with a.up —
    -- it still testifies (skipping it hid the mark from relink while the
    -- inline pre-scan saw it: a tier flip the parity gate caught)
    for i = 1, full_cv.n do
        if not full_cv.get(i, 'fn') then
            for j = 1, full_cv.argn(i) do
                local ak, aname = full_cv.aget(i, j, 'k'), full_cv.aget(i, j, 'name')
                if (ak == 'local' or (ak == 'func' and full_cv.aget(i, j, 'up'))) and aname then
                    local cands = exact[aname]
                    -- ★ A NAME NEVER CROSSES LANGUAGES here either (CART-2109): an erlang pattern variable `E` passed at
                    -- a clause the call's fn did not cover (mod_admin_extra.erl `binary_to_list(E)`) marked the one
                    -- JavaScript arrow `const E = …` in the tree cbarg — denying its same-file calls their base tier in
                    -- the parallel graph only, since extract's pre-scan judged module level by line and skipped it
                    if cands and #cands == 1 and (cands[1].kind == 'function'
                        or cands[1].kind == 'method') and M._arg_is_fn(full_cv.aget(i, j, 'bd'), full_cv.get(i, 'file'), cands[1])
                        and M._join_lang_ok(cands[1], (elang_for(full_cv.get(i, 'file'))), false) then
                        cands[1].cbarg = true
                    end
                end
            end
        end
    end
    -- node_index came from build_index above (the local-shadow gate + super.m()
    -- owner lookup + module-alias foreign-override read it).
    -- local-shadow gate (see extract): built once, shared with resolve_local_callable
    local parent_fn = build_parent_fn(node_index)
    -- the region index for module-level ownership: the SAME helper extract uses, so
    -- the two drivers cannot disagree about which regions exist (see region_index)
    local region_at = region_index(node_index)
    for i = 1, cv.n do
        local cfile = cget(i, 'file')
        local cfn = cget(i, 'fn')
        -- dynamic calls stay frontiers UNLESS a literal-flow trace already
        -- named the callee (a parallel slice may know the literal but not
        -- have seen its target)
        local ctraced = cget(i, 'traced')
        if not cget(i, 'to') and (not cget(i, 'dynamic') or type(ctraced) == 'string') then
            local target, inferred, refused, ext
            local cfull, ccallee = cget(i, 'full'), cget(i, 'callee')
            if type(ctraced) == 'string' then
                target = resolve(ctraced, cfile)
                inferred = false
            elseif cget(i, 'indirect') then
                target = resolve(cget(i, 'indirect'), cfile)
                inferred = false
            elseif not cfull and cfn and node_index[cfn]
                and localdecl_shadow(ccallee, cfile, node_index[cfn], parent_fn, exact, cget(i, 'cb')) then
                -- local-shadow gate (see extract): a JS/TS const/let/var-bound bare
                -- callee with no same-file def is not a global — leave it for
                -- resolve_local_callable (refuse fn-value) below
            elseif not (cget(i, 'rt') and (cget(i, 'rt').fld or cget(i, 'rt').tv or cget(i, 'rt').flow)) then -- a field, type-variable or receiver-flow
                -- deferral waits for the rounds (see extract)
                M._RCRK = cget(i, 'crk') -- (as extract's: CART-2163)
                M._RSELFNODE = cfull and cfull:sub(1, 5) == 'self.' and cfn and node_index[cfn] or nil -- (CART-2137)
                target, inferred, refused, ext = M._self_field_settle(resolve(cfull or ccallee, cfile))
                M._RCRK, M._RSELFNODE = nil, nil
                if refused and refused.rule == 'samefile' and not cfull then
                    local pick = M._lexical_pick(M._samefile_all(refused), cfile, cfn and node_index[cfn], cget(i, 'at'), parent_fn, node_index) -- (via M: this function is at the 60-upvalue limit)
                        or M._binder_pick(M._samefile_all(refused), cget(i, 'cb'), cfile, node_index) -- (extract's, CART-1885)
                    if pick then target, inferred, refused = pick, false, nil end
                end
                if refused and refused.rule == 'samefile' and cget(i, 'cpath') then -- (the nested-class path, CART-1077: a keyed call)
                    local pick = M._path_pick(M._samefile_all(refused), cget(i, 'cpath'), cfile, node_index)
                    if pick then target, inferred, refused = pick, false, nil end
                end
                if cget(i, 'cpath') == '' and cget(i, 'qhow') == 'self' then -- (inside an anonymous body: its own member first, CART-2124)
                    local ap, al = M._anon_own_pick(M._anon_index(data.nodes), cfile, cget(i, 'at'), cfull or ccallee)
                    if ap then target, inferred, refused, ext = ap, false, nil, nil
                    elseif al then target, inferred, refused, ext = nil, nil, M._samefile_refusal(al), nil end
                end
                local veto = M._method_veto(target, cfull or ccallee, cfile) -- (CART-1491)
                    or M._anon_veto(target, cfile, cget(i, 'at')) -- (an anonymous body's member, from outside it: CART-2124)
                    or M._callee_veto(target, cget(i, 'cb'), cget(i, 'cbe'), cfull, cfile, cget(i, 'cfree'), cget(i, 'cba')) -- (CART-1602, CART-2128, CART-2129)
                    or (cget(i, 'qcls') and M._class_veto(target, cget(i, 'qcls'), cfile, data, select(2, elang_for(cfile)))) -- (CART-0735)
                if veto then target, inferred, refused = nil, nil, veto end
                if not target and cget(i, 'qcls') then -- (the class-chain pick, CART-2069: fills an empty slot only)
                    local pick = M._class_chain_pick(cget(i, 'qcls'), cfull or ccallee, cfile, data, select(2, elang_for(cfile)))
                    if pick and M._anon_veto(pick, cfile, cget(i, 'at')) then pick = nil end -- (CART-2124)
                    if pick then target, inferred, refused, ext = pick, true, nil, nil end
                end
                if target and cget(i, 'cba') then inferred = true end -- (a same-name field alias: a guess, CART-1715)
                if target and cget(i, 'crk') and target.drk and cget(i, 'crk') ~= target.drk then inferred = true end -- (another binding of the root)
            end
            if target then
                cset(i, 'to', target.id)
                -- the ~ mark is part of the resolution, not decoration:
                -- a relinked call must carry the same honesty as extract's
                -- (including the hedged-qualification cap, see extract)
                local hedged = inferred or cget(i, 'hedge') ~= nil
                cset(i, 'inferred', hedged or nil)
                cset(i, 'refused', nil)
                cset(i, 'ext', nil) -- was external/noise, now resolved (re-link mutates)
                if cget(i, 'dynamic') then cset(i, 'dynamic', nil) end -- pinned by the trace
                n = n + 1
                if touched then touched[cfile] = true end
                if cfn then
                    local cline = cget(i, 'line')
                    addref(cfn, target.id, cget(i, 'at')
                        or { start = { line = cline, char = 0 },
                            ['end'] = { line = cline, char = 0 } }, hedged)
                end
            else
                -- the refusal recomputed against the CURRENT global
                -- node set (a worker's slice-local refusal is stale)
                local old_refused, old_ext = cget(i, 'refused'), cget(i, 'ext')
                cset(i, 'refused', refused)
                cset(i, 'ext', not refused and ext or nil) -- else external/noise why
                -- ★ A CHANGED REFUSAL IS A CHANGE TO ITS FILE (refresh-parity, CART-1439): a refusal lists candidate
                -- ids and an id carries its line, so an edit elsewhere rewrites it — unreported, the O(diff) cache save
                -- kept the old shard and a warm load read the old ids. (Compared by value: interned or not.)
                if touched and not touched[cfile] and (old_ext ~= cget(i, 'ext')
                    or not vim.deep_equal(old_refused, refused)) then
                    touched[cfile] = true
                end
            end
        end
        -- callback-pattern mirror: an identifier argument naming a unique
        -- function upgrades to a resolved 'func' arg (extract does this;
        -- without the mirror a splice or audit loses the upgrade)
        for j = 1, cv.argn(i) do
            local ak, aname = cv.aget(i, j, 'k'), cv.aget(i, j, 'name')
            if ak == 'local' and aname then
                local t2 = resolve(aname, cfile)
                -- ★ A WORKER'S REGISTRATION IS RE-JUDGED HERE (CART-1711's parity witness): a slice resolves BEFORE the
                -- global cbarg pre-scan, so a module-level callback's same-file function — `table.sort(t, lt)` — bound
                -- there and the slice minted a reg edge, while the global mark denies it the same-file priority and a
                -- SHORT name then falls to the noise floor: sequential and parallel extraction disagreed. A short name
                -- the global resolution refuses keeps no registration of its same-file function (the data-reference
                -- path never registers a name under three characters, so nothing else minted that pair)
                if not t2 and not cfn and #aname < 3 then
                    for _, n in ipairs(exact[aname] or {}) do
                        if n.file == cfile then regstale[cfile .. '\31' .. n.id] = true end
                    end
                end
                local confirmed
                if t2 and (t2.kind == 'function' or t2.kind == 'method')
                    and M._arg_may_name(cfile, t2) -- (the extract's gate, mirrored: CART-1969 — parity needs both)
                    and not M._nested_unseen(t2, cfn, parent_fn) -- (another function's local def, CART-1562)
                    and (cv.aget(i, j, 'bound') ~= nil and not M._bound_veto(cv.aget(i, j, 'bound'), cv.aget(i, j, 'bate'), t2, cfile)
                        or cv.aget(i, j, 'bound') == nil and not M._arg_shadowed(aname, cfn and node_index[cfn], parent_fn, t2, cfile)) then -- (CART-1498 / 1598)
                    confirmed = t2.id
                    cv.aset(i, j, 'k', 'func'); cv.aset(i, j, 'to', t2.id); cv.aset(i, j, 'up', true)
                    if touched then touched[cfile] = true end
                    local cline = cget(i, 'line')
                    -- (the CALL's own range, as extract records it — `p.at`. A line-only site collapsed two calls on
                    -- one line passing the same callback, `table.sort(a, rank); table.sort(b, rank)`, into one
                    -- occurrence: inline 2, parallel 1, on 8 edges of this repo, CART-2140)
                    local cat = cget(i, 'at') or { start = { line = cline, char = 0 }, ['end'] = { line = cline, char = 0 } }
                    if cfn then
                        addref(cfn, t2.id, cat, true)
                    else
                        -- the MARK happened in the pre-scan (see extract)
                        addreg(cfile, t2.id, cat)
                        if touched then touched[t2.file] = true end
                    end
                end
                -- ★ A SLICE'S REGISTRATION IS RE-JUDGED AT ITS SITE (CART-0700). A worker resolved this argument against
                -- its slice's files only, so a name unique in the slice and ambiguous in the corpus registered a function
                -- the corpus refuses — `matrix server --cols par` named a different subset of five false `reg` edges per
                -- run, as file membership of the slices varied. Every same-named def this judgment did NOT confirm loses
                -- the occurrence on this call's line; the registration goes only when no occurrence is left. By SITE,
                -- not by pair: the same pair can be registered from another line (a data mention, another argument),
                -- and a confirmed site keeps its occurrence as extracted.
                if not cfn then
                    local cline = cget(i, 'line')
                    for _, list in ipairs({ exact[aname] or {}, tail[aname] or {} }) do -- (a method is in tail only)
                        for _, n in ipairs(list) do
                            if n.id ~= confirmed then
                                local k = cfile .. '\31' .. n.id
                                local ls = regsite[k]; if not ls then ls = {}; regsite[k] = ls end
                                ls[cline] = true
                            end
                        end
                    end
                end
            end
        end
    end
    if next(regstale) or next(regsite) then -- (compacted IN PLACE: the passes below hold this very list)
        local E, w = data.edges, 0
        for r = 1, #E do
            local e = E[r]
            local k = e.kind == 'reg' and (e.from .. '\31' .. e.to)
            local ls = k and regsite[k]
            if ls then
                local keep = {}
                for _, at in ipairs(e.at or {}) do
                    if not ls[atr.sl(at)] then keep[#keep + 1] = at end
                end
                if #keep < #(e.at or {}) then e.at = keep; if touched then touched[e.from] = true end end
            end
            if k and (regstale[k] and not regok[k] or ls and #e.at == 0) then regEdge[k] = nil else w = w + 1; E[w] = e end
        end
        for r = #E, w + 1, -1 do E[r] = nil end
    end
    -- run THE RESOLUTION PIPELINE over the full (merged/spliced) graph — the
    -- SAME ordered list extract runs, no longer a hand-mirrored copy
    -- ([[cartograph-resolution-pipeline]]): one list, two drivers. relink's ctx
    -- passes consts=nil (const-fold keys are extract-only); node_index was
    -- built above, before the resolve loop.
    n = n + run_resolve_passes({ calls = vdata.calls, data = vdata, whole_data = only and data or nil, exact = exact, resolve = resolve,
        tail = tail, addref = addref, node_index = node_index,
        scope_of = scope_of, consts = nil, parent_fn = parent_fn,
        -- relink reads the roster off the graph, where extract could not: by this
        -- point the frontier module nodes exist, so node_index would answer too —
        -- passing it keeps the two drivers giving the pass the same input rather
        -- than two different routes to it
        unparsed = data.unparsed })
    -- stdlib RESOLUTION face: mint std nodes for std-aliased calls. GLOBAL here
    -- (relink runs over the full merged graph → covers the parallel parent);
    -- idempotent, so re-running on an incremental relink is safe.
    if data.stdaliases then mint_std_nodes(data, node_index) end
    -- profile resolution face: covers the parallel parent (relink recomputes
    -- active_profile; data.profile isn't restamped here). Idempotent like above.
    if bounds and data.profile_mint ~= false then
        M._mint_with_returns(data, node_index, exact, addref, function () return M._mint_bounds(data, node_index, bounds) end)
    elseif active_profile and active_profile.mint and data.profile_mint ~= false then
        M._mint_with_returns(data, node_index, exact, addref, function () return (mint_profile_nodes(data, node_index, active_profile)) end)
    end
    -- federated_resolve: cbarg marks the pre-scan added went to the light STUBS
    -- (node_index/exact are stubs); replay them onto the real graph nodes (the sole
    -- node mutation relink makes — the light index otherwise touches no node detail).
    if require('cartograph.config').federated_resolve then
        for _, gn in ipairs(data.nodes) do
            local s = node_index[gn.id]
            if s and s.cbarg then gn.cbarg = true end
        end
    end
    -- module-level ownership, relink's half: the SAME post-pass extract runs, over
    -- the column view. Both must run — in a parallel extraction a worker owns what
    -- it resolved and relink owns the rest — and addref dedupes by (from,to), so the
    -- union is exactly the inline set.
    -- (WHOLE-GRAPH even under `only`: a module-level call the id pass resolved AFTER the last relink gets its region
    -- edge here, on whatever save comes next — a cutoff that skipped it would lag the full path by that edge)
    own_module_calls(full_cv.n, full_cv.get, region_at, addref, function (to) local n = node_index[to]; return n ~= nil and n.file ~= nil and not n.external end)
    M._anon_edges(node_index, parent_fn, region_at, addref, refEdge) -- (CART-2319: relink's half, as above)
    -- the parallel parent assembles its reg set from worker chunks plus relink's
    -- own minting, so the same collapse is owed here (CART-0623)
    M.dedupe_reg(data.edges, touched)
    return n
end

--- ★ A MODULE MEMBER ASSIGNED FROM A CALL IS AN INSTANCE NODE (CART-1115, the user's ruling: "mint M.load as its own
--- instance node, with an instantiates link to the factory recording the arguments; behavior comes from specializing the
--- factory's returned closure on demand" — "a load is like a template instantiation"). `M.load = validity.memo { … }`
--- had no def, so `pm.load(…)` / `require('…profile').load(…)` reached nothing; profile.load and ecosystem.load are now
--- two distinct targets. The node is a `function` (every call resolver and index admits it by kind, a new kind would be
--- invisible to all of them) and NOT a `decl` (it is the definition, not a prototype of one elsewhere). It has no body
--- and no df: nothing about its behaviour is decided at extraction. `inst` records what it instantiates — the callee as
--- written and the call's / each argument's span; the `inst` EDGE to the factory's def is added once the call resolves
--- (M._inst_link). It joins no fnRanges: the factory call stays owned by the module region — the member IS the call's
--- result, it does not call the factory each time it runs.
function M._mint_instances(nodes, insts, file, pos_of, exact, tail)
    for _, it in ipairs(insts or {}) do
        local sp = pos_of(it.stmt)
        local args = {}
        for k, a in ipairs(it.args or {}) do args[k] = pos_of(a) end
        nodes[#nodes + 1] = { id = file .. '::' .. it.name .. '@' .. sp.start.line, name = it.name, kind = 'function',
            file = file, range = sp, order = sp.start.line, top = true, exported = true,
            drk = it.target and M._root_key(it.target) or nil,
            inst = { callee = it.callee, call = pos_of(it.call), args = args } }
        -- (into the name indexes as a def's own name and tail, as the defs pass does; relink re-derives them from nodes)
        if exact then
            local n, name = nodes[#nodes], it.name
            exact[name] = exact[name] or {}; table.insert(exact[name], n)
            local tl = name:match('([%w_]+)$')
            if tail and tl and tl ~= name then tail[tl] = tail[tl] or {}; table.insert(tail[tl], n) end
        end
    end
end
--- ★ A CALL OF A WHOLE MODULE THROUGH A GLOBAL LAZY NAMESPACE (CART-1619, part 3). Inside the Neovim runtime
--- `vim.iter(t)` (29), `vim.inspect(x)` (29), `vim.pos(…)` (10), `vim.version()` (1) were marked external: `vim.iter` is
--- the module vim/iter.lua — the runtime's own `setmetatable(vim, { __index = … require('vim.' .. key) … })`, a GLOBAL
--- lazy namespace (module node `lazyg`) — and calling it runs the function its `setmetatable(M, { __call = … })`
--- installs (module node `mcall`). A call `G.k(…)` with no target, G a global lazy namespace some file of the tree
--- declares, resolves through `require(prefix .. k)` to that module's __call node — inferred (a metatable, read off the
--- code). Nothing changes in a tree that declares no such namespace (a plugin: `vim` stays the profile's).
function M._lazy_global(cv, data, addref)
    local ns, files, mcall_of = {}, {}, {}
    for _, n in ipairs(data.nodes or {}) do
        if n.kind == 'module' then
            files[n.id] = true
            if n.lazyg then ns[n.lazyg.name] = n.lazyg.prefix end
            if n.mcall then mcall_of[n.id] = n.mcall end
        end
    end
    if not next(ns) or not next(mcall_of) then return 0 end
    -- (a key the tree ASSIGNS directly — `function vim.ver() … end` — never reaches __index: such a G.k is that def,
    -- whatever the earlier rungs made of it, never the lazily required module)
    local defined, callnode = {}, {}
    for _, n in ipairs(data.nodes) do
        if (n.kind == 'function' or n.kind == 'method') and n.name then defined[n.name] = true end
        local m = n.file and mcall_of[n.file]
        if m and n.kind == 'function' and n.range and n.range.start.line == m.line and n.range.start.char == m.char then
            callnode[n.file] = n
        end
    end
    local sp = M.spec.lua
    local rimp = sp and sp.resolve_import
    if not rimp then return 0 end
    local cget, cset, k = cv.get, cv.set, 0
    for i = 1, cv.n do
        local full, file = cget(i, 'full'), cget(i, 'file')
        local g, key -- (not `full and full:match(…)`: an `and` keeps ONE value, and `key` would always be nil)
        if full then g, key = full:match('^([%a_][%w_]*)%.([%a_][%w_]*)$') end
        local pre = g and ns[g]
        if pre and not cget(i, 'to') and not defined[full] and file and file:match('%.lua$') then
            local tf = rimp(pre .. key, files, file, data.root)
            local tn = tf and callnode[tf]
            if tn then
                cset(i, 'to', tn.id); cset(i, 'inferred', true); cset(i, 'ext', nil); cset(i, 'refused', nil)
                local cfn = cget(i, 'fn')
                if cfn then addref(cfn, tn.id, cget(i, 'at'), true) end
                k = k + 1
            end
        end
    end
    return k
end
--- ★ A RE-EXPORTED MEMBER CARRIES ITS CALLERS THROUGH (CART-1149). `M.term = erllit.term` (xmppspec.lua) defines no
--- `M.term`: its own `M.term(…)` was refused ambiguous among four `term`s, and a caller through the module reached
--- nothing. The module node records each `MT.k = A.j` (reexp); a call of (F, k) — `MT.k(…)` in F itself, `alias.k(…)`
--- where alias is a require bound to F, or `require('F').k(…)` — resolves through A's binding in F to the UNIQUE def of j
--- in A's module, following a re-export of a re-export. F's own def of MT.k, a member assigned twice, an A that is no
--- require binding, or a tie in A's module: nothing. A binding beats a name join, so a call the name join landed
--- elsewhere is corrected; not `inferred` — the binding lines name the member, no name was matched (field_alias's posture).
function M._reexport(cv, data, exact, tail, addref)
    local rx = {}
    for _, n in ipairs(data.nodes or {}) do if n.kind == 'module' and n.reexp then rx[n.id] = n.reexp end end
    if not next(rx) then return 0 end
    local amap, edges = {}, data.edges or {}
    for _, e in ipairs(edges) do
        if e.kind == 'import' and e.bind and e.from and e.to then
            local m = amap[e.from]; if not m then m = {}; amap[e.from] = m end
            m[e.bind] = e.to
        end
    end
    M._keyed_binds(amap, edges)
    local inl = require_index(edges)
    local function own_def(F, name)
        for _, nd in ipairs(exact[name] or {}) do if nd.file == F then return true end end
    end
    local function target(F, k, depth)
        local r = rx[F]
        local b = r and r.m[k]
        if not b or b.n ~= 1 or own_def(F, r.tbl .. '.' .. k) then return nil end
        local mod = M._bound_at(amap, F, b.recv, b.rk)
        if not mod then return nil end
        local fit, dup = fit_in_file(tail, exact, b.member, mod)
        if fit then return not dup and fit or nil end
        if depth < 4 then return target(mod, b.member, depth + 1) end
    end
    local cget, cset, n = cv.get, cv.set, 0
    for i = 1, cv.n do
        local cfull, cfile = cget(i, 'full'), cget(i, 'file')
        local recv, member
        if cfull then recv, member = cfull:match('^([%w_]+)[.:]([%w_]+)$') end
        local F
        if recv and cfile then
            if rx[cfile] and rx[cfile].tbl == recv then F = cfile
            else F = M._bound_at(amap, cfile, recv, cget(i, 'crk')) end
        elseif cfull and cfile and inl[cfile] then
            local m2 = cfull:match('^require%s*%(?%s*[\'"][^\'"]+[\'"]%s*%)?%.([%w_]+)$')
            if m2 then member, F = m2, required_module(inl, cfile, cfull, cget(i, 'at')) end
        end
        local fit = F and rx[F] and target(F, member, 0)
        if fit and cget(i, 'to') ~= fit.id then
            cset(i, 'to', fit.id); cset(i, 'inferred', nil); cset(i, 'refused', nil); cset(i, 'ext', nil)
            local cfn = cget(i, 'fn')
            if cfn then addref(cfn, fit.id, cget(i, 'at'), nil) end
            n = n + 1
        end
    end
    return n
end
--- the `inst` edges (CART-1115): instance node -> the def its factory call resolved to, carrying the call span (`at`)
--- and the argument spans (`args`). An UPSERT over the calls in this pass's set: resolved -> the edge is added or
--- updated, unresolved -> a stale one is removed, a call outside the set (a partial relink) leaves its edge alone.
function M._inst_link(cv, data)
    local have, nodes = false, data.nodes or {}
    for _, n in ipairs(nodes) do if n.inst then have = true; break end end
    if not have then return 0 end
    local key = {}
    for i = 1, cv.n do
        local at, f = cv.get(i, 'at'), cv.get(i, 'file')
        if at and at.start and f then key[f .. '\31' .. at.start.line .. '\31' .. at.start.char] = i end
    end
    data.edges = data.edges or {}
    local byfrom = {}
    for _, e in ipairs(data.edges) do if e.kind == 'inst' then byfrom[e.from] = e end end
    local drop
    for _, n in ipairs(nodes) do
        local c = n.inst and n.inst.call
        local i = c and key[n.file .. '\31' .. c.start.line .. '\31' .. c.start.char]
        if i then
            local to, e = cv.get(i, 'to'), byfrom[n.id]
            if to then
                if e then e.to, e.at, e.args = to, { c }, n.inst.args
                else
                    e = { kind = 'inst', from = n.id, to = to, at = { c }, args = n.inst.args }
                    data.edges[#data.edges + 1] = e; byfrom[n.id] = e
                end
            elseif e then
                drop = drop or {}; drop[e] = true
            end
        end
    end
    if drop then
        local kept = {}
        for _, e in ipairs(data.edges) do if not drop[e] then kept[#kept + 1] = e end end
        data.edges = kept
    end
    return 0
end

--- ★ RELINK RESOLVES UNDER THE GRAPH'S OWN `.h` LANGUAGE (CART-2113). What `.h` meant is a property of the TREE,
--- decided at extraction (CART-0410) and carried on the graph; store.ingest re-adopts it, but a relink reached without
--- an ingest (cache.load then relink, a world overlay, providers/self, the parity tools) resolved under the process
--- default `c`. The never-cross-language fit then dropped every C++ HEADER candidate as foreign, and a refused
--- ambiguity collapsed onto the one candidate left in a .cpp: luanti/src relinked warm resolved 1,289 calls cold
--- extraction refuses — `f.next` on a Strfnd landed on PcgRandom::next. Adopted for the call, restored after it, so
--- a relink of another band's graph leaves the active graph's answer in place.
function M.relink(data, touched, opts)
    local want, prev = data and data.h_lang, H_LANG
    local swap = want ~= nil and (want == 'cpp' and 'cpp' or 'c') ~= prev
    if swap then M.set_h_lang(want) end
    local r = { pcall(M._relink, data, touched, opts) }
    if swap then M.set_h_lang(prev) end
    if not r[1] then error(r[2], 0) end
    return unpack(r, 2, table.maxn(r))
end

-- ★ AN EXTRACTION RUNS THE COLLECTOR AT A PAUSE OF 110 (CART-2134, the solve's rule, flowtype's build): LuaJIT never
-- returns its arena, so an extraction's GARBAGE peak becomes the process's floor for everything after it — the solve, the
-- MCP host's whole life. Scoped (the caller's pause comes back, error or not); opts.gcpause = false keeps the caller's.
-- The graph is the same by construction (the collector frees nothing reachable); measured w1 digest-identical
-- (the raw function rides on M: this chunk is at Lua's 200-local limit, and a block-scoped local still counts)
M._extract_raw = M.extract
function M.extract(root, opts)
    if opts and opts.gcpause == false then return M._extract_raw(root, opts) end
    local prev = collectgarbage('setpause', (opts and opts.gcpause) or 110)
    local ok, data = pcall(M._extract_raw, root, opts)
    collectgarbage('setpause', prev)
    if not ok then error(data, 0) end
    return data
end

return M
