-- The LANGUAGE-ASSUMPTION AUDIT — find the places where a multi-language module
-- hardcodes ONE grammar's vocabulary (CART-0303). Sibling of tools/docaudit.lua
-- and tools/specaudit.lua: the subject is our OWN source, not user code, so it
-- lives in tools/ rather than behind a :Cartograph verb.
--
--   nvim --headless -u NONE -l tools/langaudit.lua [--all] [--table-ratchet N]
--
-- WHY IT EXISTS. Four instances in one arc, every one found by reading the code,
-- none by a gate, and one silently UNSOUND:
--   cfg.lua     `c:type() == 'if_statement'` in the early-exit scan → ruby's
--               `return unless p`, the dominant guard clause in the language, was
--               invisible (CART-0298).
--   narrow.lua  mutated_of matched `s.t == 'assignment_statement'` (LUA's name;
--               ruby's is `assignment`) → the reassignment staling that helper
--               EXISTS to provide was entirely absent on ruby. Unsound, and the
--               suite stayed green because the suite is lua-only (CART-0300).
--   narrow.lua  the statement walk matched `c:type() == 'block'` → ruby yielded an
--               EMPTY point list, which reads as "nothing to narrow here".
--   cfg.lua     `block` is also a TYPE-NAME COLLISION — ruby's brace block and
--               lua's statement block share it, so the naive fix would have
--               disabled guards_over for lua instead.
--
-- THE RULE, and it is what separates the defect from the CORRECT pattern. A
-- per-language TABLE holding one grammar's node names is right; that is how cfg and
-- narrow are built. The suspect is a DIRECT COMPARISON against a single node-type
-- literal — `x:type() == 'foo'`, `s.t == 'foo'` — inside a module that serves more
-- than one grammar. Three of the four match that shape exactly.
--
-- ★ BUT THE VERDICT IS NOT DECIDABLE, AND SAYING SO IS THE DESIGN. A deliberate
-- single-grammar branch (python's field-less positional ternary; a helper that only
-- the lua classifier calls) has exactly the same SHAPE as the bug. Whether the other
-- declared languages NEEDED handling is a question about intent, not syntax. So this
-- audit is CALIBRATION-BOUND in the dogfood sense: every hit is a review item, and a
-- deliberate one is WAIVED IN PLACE with `-- @langs-ok <reason>` on the line or the
-- line above. The waiver is the deliverable — all four historical bugs were
-- UNDOCUMENTED single-grammar assumptions, and a comparison someone had to justify
-- in writing is one nobody adds by reflex. A waiver with no reason is itself a
-- finding.
--
-- TWO ORACLES, neither of them a guess:
--   GRAMMAR VOCABULARY (proof) — `vim.treesitter.language.inspect(lang).symbols` is
--     `{ [node_type] = is_named }` for a real installed parser, and `.fields` is the
--     field list. So "is this literal a node type, and in WHICH grammars" is a fact
--     read out of the compiled grammar, not a heuristic name match.
--   DECLARED LANGUAGES (contract) — a module says what it serves with a `@langs`
--     line. Explicit rather than inferred: a module's language set is a design
--     decision, and inferring it from the literals present would make the audit
--     agree with whatever the code already does. Modules with no declaration are
--     REPORTED as undeclared rather than skipped silently, so the audit's own
--     coverage is visible — the same contract docaudit uses for its ratchets.
--
-- Exit 1 on a finding in a declared module.

local repo = vim.fn.fnamemodify(debug.getinfo(1, 'S').source:sub(2), ':p:h:h')
vim.opt.rtp:prepend(vim.fn.expand('~/.local/share/nvim/lazy/nvim-treesitter'))
package.path = repo .. '/lua/?.lua;' .. repo .. '/lua/?/init.lua;' .. package.path
local ts = require 'cartograph.providers.treesitter'

local ALL, RATCHET_ARG = false, nil
for i = 1, #(arg or {}) do
    if arg[i] == '--all' then ALL = true end
    -- (oracle 4's ratchet for THIS run: the spec runs the real tree one below it, which must fail, CART-0451)
    if arg[i] == '--table-ratchet' then RATCHET_ARG = tonumber(arg[i + 1]) end
end

-- ── oracle 1: the grammar vocabularies ──────────────────────────────────────
-- Every language the repo ships a spec for, when its parser is installed. A
-- missing parser is reported, never silently treated as "this grammar has no such
-- node" — that would turn absence of evidence into evidence of absence.
local langs, missing = {}, {}
for lang in pairs(ts.spec or {}) do
    if pcall(vim.treesitter.language.add, lang) then
        local ok, info = pcall(vim.treesitter.language.inspect, lang)
        if ok and info and info.symbols then
            local named = {}
            for name, is_named in pairs(info.symbols) do
                if is_named then named[name] = true end
            end
            langs[lang] = named
        else
            missing[#missing + 1] = lang
        end
    else
        missing[#missing + 1] = lang
    end
end
table.sort(missing)

-- which installed grammars define `lit` as a NAMED node type
local function grammars_with(lit)
    local out = {}
    for lang, named in pairs(langs) do
        if named[lit] then out[#out + 1] = lang end
    end
    table.sort(out)
    return out
end

-- ── oracle 2: the modules and their declarations ────────────────────────────
local function read(path)
    local fd = io.open(path, 'r'); if not fd then return nil end
    local s = fd:read('*a'); fd:close(); return s
end

-- `-- @langs lua ruby` (or `@langs any`) anywhere in the file's header comment.
-- `any` = deliberately language-agnostic, e.g. a module that only ever sees node
-- types through a spec; it silences the audit and SAYS SO, which is the point.
-- Every word must be an installed grammar (or `any`); the list ends at the first
-- em-dash so a declaration can carry its reason on the same line. An UNKNOWN word is
-- reported rather than ignored — the first version of this function took every word
-- after the marker, swallowed the prose that followed, and cheerfully audited against
-- languages named "spec" and "mapping". A declaration parser that accepts anything
-- makes the audit agree with nothing.
local function declared_langs(src)
    local line = src:match('@langs%s+([^\n]*)')
    if not line then return nil, nil end
    line = line:match('^(.-)%s*[—-][—-]?%s') or line
    local set, n, bad = {}, 0, {}
    for w in line:gmatch('[%w_]+') do
        if w == 'any' then return 'any', nil end
        if langs[w] then set[w] = true; n = n + 1 else bad[#bad + 1] = w end
    end
    if #bad > 0 then return nil, bad end
    return n > 0 and set or nil, nil
end

-- ── the scan: direct comparisons against a string literal ───────────────────
-- Parsed with OUR OWN lua grammar rather than matched with a regex, so `==` inside
-- a comment or a longer expression is structural rather than textual.
assert(pcall(vim.treesitter.language.add, 'lua'), 'the lua parser is required')

-- The other side must be a NODE-TYPE ACCESSOR, not just anything compared to a
-- string. Without this the audit drowns in `type(x) == 'string'`: lua's own type
-- names are node types in most grammars, so every type check would read as a
-- grammar claim. Both real shapes are here — `c:type()` (a live TS node) and `s.t`
-- (flow's recorded statement type, which is where the unsound one hid).
local function is_node_type_accessor(text)
    return text:match(':type%(%)$') ~= nil
        or text:match('^[%w_%.%[%]]-%.t$') ~= nil
        or text:match('_?type$') ~= nil and text:match('[%w_]+_type$') ~= nil
end

-- The outermost `or`-chain a comparison sits in, or the comparison itself. A
-- DISJUNCTION is the other correct multi-grammar pattern besides a table —
-- `t == 'field_definition' or t == 'public_field_definition'` covers js AND ts, and
-- flagging either half alone would be flagging code that already does the right
-- thing. So comparisons are grouped by their or-chain and the group's grammars are
-- UNIONED before anything is reported. (`and` does not merge: a conjunction narrows,
-- it does not offer alternatives.)
local function or_group(n, src)
    local top = n
    local p = n:parent()
    while p and p:type() == 'binary_expression' do
        if vim.treesitter.get_node_text(p:child(1), src) ~= 'or' then break end
        top = p
        p = p:parent()
    end
    return top
end

local function comparisons(src)
    local root = vim.treesitter.get_string_parser(src, 'lua'):parse()[1]:root()
    local out = {}
    local function walk(n)
        for c in n:iter_children() do
            if c:named() then
                if c:type() == 'binary_expression' then
                    local op = vim.treesitter.get_node_text(c:child(1), src)
                    if op == '==' or op == '~=' then
                        local l, r = c:named_child(0), c:named_child(1)
                        for _, side in ipairs { { l, r }, { r, l } } do
                            local lit, other = side[1], side[2]
                            if lit and lit:type() == 'string' then
                                local s = vim.treesitter.get_node_text(lit, src)
                                    :match('^["\'](.-)["\']$')
                                local otext = other and vim.treesitter
                                    .get_node_text(other, src):gsub('%s+', ' ') or ''
                                if s and is_node_type_accessor(otext) then
                                    local g = or_group(c, src)
                                    local key = g:id()
                                    local rec = out[key]
                                    if not rec then
                                        rec = { lits = {}, line = g:start() + 1,
                                            text = vim.treesitter.get_node_text(g, src)
                                                :gsub('%s+', ' ') }
                                        out[key] = rec
                                        out[#out + 1] = rec
                                    end
                                    rec.lits[s] = true
                                end
                            end
                        end
                    end
                end
                walk(c)
            end
        end
    end
    walk(root)
    return out
end

-- ── ORACLE 3: A LANGUAGE NAMED OUTRIGHT (CART-0304) ─────────────────────────
-- The scan above sees a module hardcode one grammar's VOCABULARY. It is blind to
-- the other half of the same defect: a module that hardcodes the grammar's NAME.
-- characterize.lua is the witness — `pm.base_for('lua')`, `effects.sig_of('lua',
-- …)`, no comparison against a node type anywhere, so the audit passed it in
-- silence while it characterized a Ruby function against Lua's stdlib profile.
-- hoistclosure's gate is the same shape read the other way: `file:match('%.lua$')`
-- is real, enforced, and invisible to a search for language comparisons.
--
-- THE SUSPECT SHAPE, and it reuses oracle 1's roster rather than a new list: a
-- string literal that IS an installed grammar's name, sitting in a CALL ARGUMENT
-- or on either side of a comparison. Those are the two positions where a language
-- name is a DECISION — which profile to load, which parser to build, which branch
-- to take.
--
-- WHAT STAYS SILENT, and it is the same correct pattern oracle 1 already honours:
-- a language name as a TABLE KEY or a table VALUE (`{ lua = 'lua', jsx =
-- 'javascript' }`) is a per-language DISPATCH, not an assumption. A module may
-- name every language it serves that way and say nothing here.
--
-- ⚠ IT CANNOT SEE THE TOO-WIDE DIRECTION. A module declaring `@langs lua ruby`
-- that only ever names lua is not reported: whether ruby NEEDED handling is a
-- question about intent, and inferring the declaration from the literals present
-- would make the audit agree with whatever the code already does — the same trap
-- oracle 2's comment names. This half is deliberately one-sided: it reports a
-- language the module NAMES but does not CLAIM, never a language it claims but
-- does not name.
local function lang_names(src)
    local root = vim.treesitter.get_string_parser(src, 'lua'):parse()[1]:root()
    local out = {}
    local function walk(n)
        for c in n:iter_children() do
            if c:named() then
                if c:type() == 'string' then
                    local s = vim.treesitter.get_node_text(c, src):match('^["\'](.-)["\']$')
                    local p = s and c:parent()
                    local pt = p and p:type()
                    if s and langs[s] and (pt == 'arguments' or pt == 'binary_expression') then
                        local ctx = p:parent() or p
                        out[#out + 1] = { lit = s, line = c:start() + 1,
                            role = pt == 'arguments' and 'argument' or 'comparison',
                            text = vim.treesitter.get_node_text(ctx, src)
                                :gsub('%s+', ' '):sub(1, 88) }
                    end
                end
                walk(c)
            end
        end
    end
    walk(root)
    return out
end

-- ── ORACLE 4: A TABLE OF NODE TYPES (CART-0451) ────────────────────────────
-- A per-language table is the CORRECT pattern (the rule above), and that is exactly why it rots unseen: it is still
-- a grammar claim, and nobody re-reads `{ for_numeric_statement = true }` when a grammar renames a node. Found adding
-- SUBSTMT_CASES & co. to the extractor (CART-0449): 20-odd new node-type names, and the waived count did not move.
--
-- WHICH TABLES. A table constructor that is a SET (every keyed field `= true`) or a LIST of strings, whose
-- compound entries are MOSTLY (a strict majority) named node types in some installed grammar — that majority is the
-- evidence the table is about node types. A config table (`{ max = 3 }`) is neither shape; a vocabulary that merely
-- shares words with grammars (`{ self = true, super = true, binder = true }`) has no compound entries to judge.
-- WHICH ENTRIES. Compound snake_case names only (`for_numeric_statement`, not `class` / `name` / `all`): a single word
-- is a node type in SOME grammar by accident far too often (measured on this tree: every single-word hit outside the
-- declared grammars was a field name, a keyword or a vocabulary word). That is a deliberate blind spot, said here.
-- THE FINDING. An entry that is a named node type in NONE of the module's declared grammars: in no installed grammar
-- at all (a typo, a name a grammar moved away from, or a grammar the repo does not ship) or only in undeclared ones
-- (the module serves a grammar its @langs does not claim). A deliberate one is waived in place, as everywhere here.
local function is_compound(name)
    return name:match('^%l[%l%d_]*$') ~= nil and name:find('_', 1, true) ~= nil
end
local function node_tables(src)
    local root = vim.treesitter.get_string_parser(src, 'lua'):parse()[1]:root()
    local out = {}
    local function walk(n)
        for c in n:iter_children() do
            if c:named() then
                if c:type() == 'table_constructor' then
                    local ents, set, list, nf = {}, true, true, 0
                    for fld in c:iter_children() do
                        if fld:type() == 'field' then
                            nf = nf + 1
                            local nm, val = fld:field('name')[1], fld:field('value')[1]
                            if nm and val then
                                list = false
                                local k = vim.treesitter.get_node_text(nm, src)
                                if nm:type() == 'string' then k = k:match('^["\'](.-)["\']$') end
                                if vim.treesitter.get_node_text(val, src) ~= 'true' then set = false end
                                if k then ents[#ents + 1] = { name = k, line = fld:start() + 1 } end
                            elseif val then
                                set = false
                                local str = val:type() == 'string'
                                    and vim.treesitter.get_node_text(val, src):match('^["\'](.-)["\']$')
                                if str then ents[#ents + 1] = { name = str, line = fld:start() + 1 } else list = false end
                            end
                        end
                    end
                    if nf > 0 and (set or list) then
                        local comp, nt = {}, 0
                        for _, e in ipairs(ents) do
                            if is_compound(e.name) then
                                comp[#comp + 1] = e
                                if #grammars_with(e.name) > 0 then nt = nt + 1 end
                            end
                        end
                        if #comp > 0 and nt * 2 > #comp then out[#out + 1] = { line = c:start() + 1, ents = comp } end
                    end
                end
                walk(c)
            end
        end
    end
    walk(root)
    return out
end

-- an inline waiver on the finding's line or the line above: `@langs-ok <reason>`.
-- The reason must be non-empty — a bare marker would let the audit be silenced
-- without anyone having to say what makes the assumption deliberate.
local function waiver(lines, ln)
    for _, i in ipairs { ln, ln - 1, ln - 2 } do
        local l = lines[i]
        local why = l and l:match('@langs%-ok%s*(.*)$')
        if why then return (why:gsub('%s+$', '')) end
    end
    return nil
end

-- ── the audit over one module ───────────────────────────────────────────────
-- Returns (findings, waived, named) for `src` given its declared language set:
-- oracle 1's vocabulary findings, the waived ones, and oracle 3's LANGUAGES NAMED
-- BUT NOT CLAIMED.
local function audit(src, decl, rel)
    local lines = vim.split(src, '\n', { plain = true })
    local findings, waived = {}, {}
    for _, cmp in ipairs(comparisons(src)) do
        -- the group's grammars are the UNION over its alternatives
        local has, hasset = {}, {}
        for lit in pairs(cmp.lits) do
            for _, lang in ipairs(grammars_with(lit)) do hasset[lang] = true end
        end
        for lang in pairs(hasset) do has[#has + 1] = lang end
        table.sort(has)
        if #has > 0 then
            local lacking = {}
            for lang in pairs(decl) do
                if not hasset[lang] then lacking[#lacking + 1] = lang end
            end
            table.sort(lacking)
            if #lacking > 0 then
                local names = {}
                for lit in pairs(cmp.lits) do names[#names + 1] = lit end
                table.sort(names)
                local rec = { file = rel, line = cmp.line, lit = table.concat(names, '/'),
                    text = cmp.text, lacking = lacking, has = has }
                local why = waiver(lines, cmp.line)
                if why and why ~= '' then
                    rec.why = why
                    waived[#waived + 1] = rec
                elseif why then
                    rec.text = rec.text .. '   [@langs-ok with NO reason]'
                    findings[#findings + 1] = rec
                else
                    findings[#findings + 1] = rec
                end
            end
        end
    end
    -- ── oracle 3 over a DECLARED module ─────────────────────────────────────
    -- A language this module NAMES in a decision position but does not CLAIM. The
    -- direction is the one that can be wrong silently: a declaration narrower than
    -- the code means an agent was told this verb does not serve a language it in
    -- fact reaches into, and `@langs lua` on a module that also builds a cpp parser
    -- is a claim about scope that the module itself contradicts.
    local named = {}
    for _, s in ipairs(lang_names(src)) do
        if not decl[s.lit] then
            local why = waiver(lines, s.line)
            if why and why ~= '' then
                s.why = why
                waived[#waived + 1] = s
            else
                if why then s.text = s.text .. '   [@langs-ok with NO reason]' end
                s.file = rel
                named[#named + 1] = s
            end
        end
    end
    -- ── oracle 4 over a DECLARED module ─────────────────────────────────────
    local stale = {}
    for _, tb in ipairs(node_tables(src)) do
        for _, e in ipairs(tb.ents) do
            local has, indecl = grammars_with(e.name), false
            for _, g in ipairs(has) do if decl[g] then indecl = true break end end
            if not indecl then
                local rec = { file = rel, line = e.line, lit = e.name, has = has, text = e.name }
                local why = waiver(lines, e.line)
                if why and why ~= '' then
                    rec.why = why
                    waived[#waived + 1] = rec
                else
                    if why then rec.text = rec.text .. '   [@langs-ok with NO reason]' end
                    stale[#stale + 1] = rec
                end
            end
        end
    end
    return findings, waived, named, stale
end

-- ── SELFTEST: a zero is meaningless from an audit that cannot fire ──────────
-- Same discipline as tools/pathsat.lua. The planted positive is the HISTORICAL bug
-- verbatim (mutated_of's lua-only `assignment_statement`); the controls are the
-- shapes that must stay silent — the tabled fix that replaced it, and lua's own
-- `type(x) == 'string'`, whose literal IS a node type in most grammars.
local SELFTEST = table.concat({
    '-- @langs lua ruby',
    'local function planted(s)',
    "    if s.t == 'assignment_statement' then return true end",   -- MUST fire
    'end',
    'local ASSIGN = { assignment_statement = true, assignment = true }',
    'local function tabled(s)',
    '    if ASSIGN[s.t] then return true end',                     -- must be silent
    'end',
    'local function typecheck(x)',
    "    if type(x) == 'string' then return true end",             -- must be silent
    'end',
    'local function waived_case(n)',
    "    if n:type() == 'dot_index_expression' then return true end -- @langs-ok lua-only helper",
    'end',
    'local function disjunction(n)',
    -- covers lua AND ruby between its two alternatives: must be silent
    "    if n:type() == 'assignment_statement' or n:type() == 'assignment' then return true end",
    'end',
    'local function half_disjunction(n)',
    -- an or-chain that still misses ruby: MUST fire, so the merge cannot become a
    -- blanket excuse for any expression containing an `or`
    "    if n:type() == 'variable_list' or n:type() == 'expression_list' then return true end",
    'end',
    -- ORACLE 3. `php` is named in a call argument and NOT declared: MUST fire.
    'local function names_undeclared(src)',
    "    return vim.treesitter.get_string_parser(src, 'php')",
    'end',
    -- a name INSIDE the declaration is the module doing its declared job: silent
    'local function names_declared()',
    "    return pm.base_for('ruby')",
    'end',
    -- THE COMPARISON BRANCH NEEDS ITS OWN PLANTED POSITIVE. The tree has zero live
    -- comparison hits today, so without this the branch could die and the selftest
    -- would stay green off the argument case alone — a dead predicate passes every
    -- negative test. This is moveapply's `lang_of(f) == 'go'` shape, the one the kb
    -- note recorded as invisible to search for 26 days.
    'local function compares_undeclared(lang)',
    "    if lang == 'python' then return true end",
    'end',
    -- a per-language DISPATCH TABLE names every language it serves and asserts
    -- nothing about scope — the table position must stay silent even for a
    -- language the module does not declare
    "local PARSE = { lua = 'lua', jsx = 'javascript' }",
    -- and the waiver works here too, on the same one-reason rule
    'local function waived_name(src)',
    "    return vim.treesitter.get_string_parser(src, 'go')  -- @langs-ok the payload is always Go",
    'end',
    -- ORACLE 4. A node-type SET with one name in no grammar and one only in an undeclared grammar: BOTH MUST fire;
    -- its declared names stay silent, a waived entry stays silent, and a config table / a vocabulary sharing words
    -- with grammars are not node-type tables at all.
    'local CTRL = { if_statement = true, while_statement = true,',
    '    for_numeric_statement = true,',                                    -- MUST fire: in no grammar
    '    lexical_declaration = true,',                                      -- MUST fire: javascript, undeclared
    '    repeat_statement = true }',
    "local LISTED = { 'function_declaration', 'function_call', 'method_declaration_zz' }", -- MUST fire (a list)
    'local WAIVED = { if_statement = true, elseif_statement = true,',
    '    tuple_expression_zz = true } -- @langs-ok a grammar the repo does not ship',
    'local CONF = { max_rounds = 3, if_statement = 1 }',                    -- not a set: silent
    'local HOW = { self = true, super = true, binder = true }',             -- no compound entries: silent
    'return { planted, tabled, typecheck, waived_case, disjunction, half_disjunction,',
    '    names_undeclared, names_declared, compares_undeclared, PARSE, waived_name, CTRL, LISTED, WAIVED, CONF, HOW }',
}, '\n') .. '\n'

-- the run's verdict: any finding, unclaimed name or malformed declaration fails; oracle 4 fails only ABOVE its ratchet
local function failing(nfind, nout, nmal, nstale, ratchet)
    return nfind > 0 or nout > 0 or nmal > 0 or nstale > ratchet
end

local function selftest()
    local fails = {}
    -- (the ratchet, both sides: at it is a pass, one over is a fail — the tree sits AT it, so only this can tell)
    if failing(0, 0, 0, 5, 5) then fails[#fails + 1] = 'a stale count AT the ratchet failed the run' end
    if not failing(0, 0, 0, 6, 5) then fails[#fails + 1] = 'a stale count OVER the ratchet passed the run' end
    if not failing(1, 0, 0, 0, 5) then fails[#fails + 1] = 'a vocabulary finding passed the run' end
    local f, w, nm, st = audit(SELFTEST, { lua = true, ruby = true }, 'selftest')
    local hit = {}
    for _, x in ipairs(f) do hit[x.lit] = x end
    if not hit['assignment_statement'] then
        fails[#fails + 1] = "the planted lua-only `s.t == 'assignment_statement'` was NOT found"
    end
    if hit['string'] then
        fails[#fails + 1] = "lua's own `type(x) == 'string'` was reported as a grammar claim"
    end
    if hit['dot_index_expression'] then
        fails[#fails + 1] = 'a waived comparison was still reported as a finding'
    end
    local wl = {}
    for _, x in ipairs(w) do wl[x.lit] = true end
    if not wl['dot_index_expression'] then
        fails[#fails + 1] = 'the waiver was not recognised at all (so waiving is untested)'
    end
    -- the DISJUNCTION pair covers lua+ruby together and must merge to silence…
    for _, x in ipairs(f) do
        if x.lit:find('assignment_statement/assignment', 1, true) then
            fails[#fails + 1] = 'an or-chain covering BOTH declared languages was reported'
        end
    end
    -- …but a half-covering one must still fire, or the merge is a blanket excuse
    if not hit['expression_list/variable_list'] then
        fails[#fails + 1] = 'an or-chain that still misses ruby was NOT reported'
    end
    if #f ~= 2 then
        fails[#fails + 1] = ('expected exactly 2 findings in the fixture, got %d'):format(#f)
    end
    -- ── oracle 3 ────────────────────────────────────────────────────────────
    local nml = {}
    for _, x in ipairs(nm) do nml[x.lit] = x end
    if not nml['php'] then
        fails[#fails + 1] = "the planted undeclared `get_string_parser(src, 'php')` was NOT found"
    end
    if not nml['python'] then
        fails[#fails + 1] = "the planted undeclared `lang == 'python'` COMPARISON was NOT found"
    end
    if nml['php'] and nml['php'].role ~= 'argument' then
        fails[#fails + 1] = 'the argument hit is not reported as an argument'
    end
    if nml['python'] and nml['python'].role ~= 'comparison' then
        fails[#fails + 1] = 'the comparison hit is not reported as a comparison'
    end
    if nml['ruby'] then
        fails[#fails + 1] = 'a language the module DECLARES was reported as unclaimed'
    end
    if nml['javascript'] then
        fails[#fails + 1] = 'a per-language DISPATCH TABLE was reported as a scope assumption'
    end
    if nml['go'] then
        fails[#fails + 1] = 'a waived language name was still reported'
    end
    if #nm ~= 2 then
        fails[#fails + 1] = ('expected exactly 2 unclaimed language names, got %d'):format(#nm)
    end
    -- ── oracle 4 ────────────────────────────────────────────────────────────
    local stl = {}
    for _, x in ipairs(st or {}) do stl[x.lit] = x end
    if not stl['for_numeric_statement'] then
        fails[#fails + 1] = 'the planted table entry in NO grammar (`for_numeric_statement`) was NOT found'
    end
    if not (stl['lexical_declaration'] and #stl['lexical_declaration'].has > 0) then
        fails[#fails + 1] = 'the planted entry only in an UNDECLARED grammar (`lexical_declaration`) was NOT found'
    end
    if not stl['method_declaration_zz'] then
        fails[#fails + 1] = 'a stale entry in a LIST of node types was NOT found'
    end
    if stl['if_statement'] or stl['repeat_statement'] or stl['elseif_statement'] then
        fails[#fails + 1] = 'a table entry in a DECLARED grammar was reported'
    end
    if stl['tuple_expression_zz'] then fails[#fails + 1] = 'a waived table entry was still reported' end
    if stl['max_rounds'] then fails[#fails + 1] = 'a config table (not a set) was read as a node-type table' end
    if #(st or {}) ~= 3 then
        fails[#fails + 1] = ('expected exactly 3 stale table entries, got %d'):format(#(st or {}))
    end
    return fails
end

-- ── report ──────────────────────────────────────────────────────────────────
print('langaudit SELFTEST (a zero is meaningless from an audit that cannot fire)')
local sfails = selftest()
for _, m in ipairs(sfails) do print('  FAIL ' .. m) end
if #sfails > 0 then
    print(('langaudit: SELFTEST FAILED (%d) — refusing to report'):format(#sfails))
    os.exit(1)
end
print('  ok — the historical bug, a half-covering or-chain and an unclaimed language'
    .. ' named BOTH WAYS (an argument and a comparison) are found; a tabled fix, a lua'
    .. ' type-check, two waivers, a fully-covering or-chain, a declared name and a'
    .. ' dispatch table stay silent; node-type table entries outside the declared grammars (a set and a list) are found,'
    .. ' declared ones, a waived one, a config table and a word vocabulary stay silent')
print('')

-- ── WHAT THIS FENCE MAY NOT ANNOTATE ────────────────────────────────────────
-- `lua/cartograph/algebra/` is the VENDORED template algebra, re-vendored from
-- the donor tree. A `@langs` line there would be OUR comment in SOMEONE ELSE'S
-- file, and the next re-vendor would either drop it or report it as drift — so
-- the fence declares its own boundary instead of quietly counting the directory
-- as clean. The exclusion is REPORTED with its file count, for the same reason
-- the undeclared list is: a limit nobody can see reads as coverage.
local EXCLUDE = { ['lua/cartograph/algebra/'] = 'vendored: the donor tree owns these files' }

local files = vim.fn.globpath(repo .. '/lua/cartograph', '**/*.lua', false, true)
table.sort(files)
local excluded = {}
do
    local keep = {}
    for _, path in ipairs(files) do
        local rel = path:sub(#repo + 2)
        local why
        for pre, w in pairs(EXCLUDE) do
            if rel:sub(1, #pre) == pre then why = w break end
        end
        if why then
            excluded[why] = (excluded[why] or 0) + 1
        else
            keep[#keep + 1] = path
        end
    end
    files = keep
end

local findings, waived, declared_n, undeclared, agnostic = {}, {}, 0, {}, 0
-- oracle 3's two lists: languages NAMED by a declared module outside its claim,
-- and undeclared modules that name one at all
local outside, undeclared_lang = {}, {}
local stale = {} -- oracle 4
local malformed = {}
for _, path in ipairs(files) do
    local src = read(path)
    if src then
        local rel = path:sub(#repo + 2)
        local decl, bad = declared_langs(src)
        if bad then
            malformed[#malformed + 1] = { file = rel, bad = bad }
        elseif decl == 'any' then
            agnostic = agnostic + 1
        elseif not decl then
            -- only worth naming if it actually compares against a node type
            for _, cmp in ipairs(comparisons(src)) do
                local any = false
                for lit in pairs(cmp.lits) do
                    if #grammars_with(lit) > 0 then any = true break end
                end
                if any then undeclared[#undeclared + 1] = rel break end
            end
            -- ORACLE 3, undeclared side. Reported SEPARATELY from the vocabulary
            -- list above rather than merged into it: the two say different things
            -- to whoever fixes them ("this module reads one grammar's node names"
            -- vs "this module picks a language by name"), and a module can be in
            -- one without being in the other — characterize is in neither list
            -- until this one exists.
            local ns = lang_names(src)
            if #ns > 0 then
                local lines2 = vim.split(src, '\n', { plain = true })
                local keep = {}
                for _, x in ipairs(ns) do
                    local why = waiver(lines2, x.line)
                    if why and why ~= '' then waived[#waived + 1] = x
                    else keep[#keep + 1] = x end
                end
                if #keep > 0 then
                    undeclared_lang[#undeclared_lang + 1] = { file = rel, sites = keep }
                end
            end
        else
            declared_n = declared_n + 1
            local f, w, nm, st = audit(src, decl, rel)
            for _, x in ipairs(st) do stale[#stale + 1] = x end
            for _, x in ipairs(f) do findings[#findings + 1] = x end
            for _, x in ipairs(w) do waived[#waived + 1] = x end
            for _, x in ipairs(nm) do outside[#outside + 1] = x end
        end
    end
end

print(('LANGUAGE-ASSUMPTION AUDIT — %d grammar(s) loaded · %d module(s) declared'
    .. ' · %d language-agnostic'):format(vim.tbl_count(langs), declared_n, agnostic))
if #missing > 0 then
    print(('  parsers NOT installed (their vocabulary is unknown, not empty): %s')
        :format(table.concat(missing, ' ')))
end
for why, n in pairs(excluded) do
    print(('  %d file(s) NOT audited — %s'):format(n, why))
end

print('')
print(('== A DECLARED LANGUAGE WHOSE GRAMMAR LACKS THE COMPARED NODE TYPE'
    .. ' (%d waived) =='):format(#waived))
if #findings == 0 then
    print('  (none)')
else
    for _, f in ipairs(findings) do
        print(('  %s:%d  `%s`'):format(f.file, f.line, f.text))
        print(('      "%s" is a node type in [%s] but NOT in [%s] — which this module declares')
            :format(f.lit, table.concat(f.has, ' '), table.concat(f.lacking, ' ')))
        print('      → put it behind a per-language table, or narrow the @langs claim')
    end
end

if ALL or #undeclared > 0 then
    print('')
    print('== UNDECLARED: compares against a node type, but claims no @langs ==')
    if #undeclared == 0 then
        print('  (none)')
    else
        -- a module without the declaration is not audited; say so rather than
        -- letting a green run imply it was checked
        for _, rel in ipairs(undeclared) do print('  ' .. rel) end
        print(('  (%d module(s) — add `-- @langs <lang>…` or `@langs any` to bring'
            .. ' them under the audit)'):format(#undeclared))
    end
end

print('')
print(('== A LANGUAGE NAMED BUT NOT CLAIMED (oracle 3) =='))
if #outside == 0 then
    print('  (none)')
else
    for _, f in ipairs(outside) do
        print(('  %s:%d  %s  `%s`'):format(f.file, f.line, f.role, f.text))
        print(('      names "%s", which this module does not declare'):format(f.lit))
        print('      -> widen the @langs claim, or waive the site with a reason')
    end
end

if ALL or #undeclared_lang > 0 then
    print('')
    print('== UNDECLARED: picks a language BY NAME, but claims no @langs ==')
    if #undeclared_lang == 0 then
        print('  (none)')
    else
        for _, m in ipairs(undeclared_lang) do
            local seen, names = {}, {}
            for _, x in ipairs(m.sites) do
                if not seen[x.lit] then seen[x.lit] = true; names[#names + 1] = x.lit end
            end
            table.sort(names)
            print(('  %s  [%s]'):format(m.file, table.concat(names, ' ')))
            for _, x in ipairs(m.sites) do
                print(('      %d  %s  %s'):format(x.line, x.role, x.text))
            end
        end
        print(('  (%d module(s) — the language is a DECISION here; declare it or waive'
            .. ' the site)'):format(#undeclared_lang))
    end
end

-- ORACLE 4's RATCHET (CART-0451). The tree carried these entries before the oracle existed, and telling a dead name
-- from a deliberate alias for a grammar the repo does not ship is a per-entry review (filed with the list), not this
-- fence's call. So the count may FALL, never RISE: a new stale table entry fails the run today, and each reviewed
-- one lowers it. Lower it whenever the run says it can.
local TABLE_RATCHET = RATCHET_ARG or 3
print('')
print(('== A NODE-TYPE TABLE ENTRY IN NONE OF THE DECLARED GRAMMARS (oracle 4) — %d (ratchet: %d) =='):format(#stale, TABLE_RATCHET))
if #stale == 0 then
    print('  (none)')
else
    for _, f in ipairs(stale) do
        print(('  %s:%d  %s  — %s'):format(f.file, f.line, f.text,
            #f.has == 0 and 'a node type in no SPEC language\'s grammar (other installed parsers are not read)'
                or ('only in undeclared [' .. table.concat(f.has, ' ') .. ']')))
    end
    print('      -> fix the name, drop a dead one, widen the @langs claim, or waive the entry with a reason')
end
if #stale < TABLE_RATCHET then
    print(('  the ratchet can drop: %d < %d — lower TABLE_RATCHET in tools/langaudit.lua'):format(#stale, TABLE_RATCHET))
end

if #malformed > 0 then
    print('')
    print('== MALFORMED @langs: not an installed grammar, so the module is NOT audited ==')
    for _, m in ipairs(malformed) do
        print(('  %s  unknown: %s'):format(m.file, table.concat(m.bad, ' ')))
    end
end

print('')
if failing(#findings, #outside, #malformed, #stale, TABLE_RATCHET) then
    print(('langaudit: %d FINDING(S), %d language(s) named but not claimed,'
        .. ' %d malformed declaration(s), %d stale table entr(ies) against a ratchet of %d')
        :format(#findings, #outside, #malformed, #stale, TABLE_RATCHET))
    os.exit(1)
end
print('langaudit: ok')
