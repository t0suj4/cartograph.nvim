-- genmatrix — COMBINATORIAL control-form generation (CART-0405).
--
-- ★ THE BESTIARY IS A ONE-DIMENSIONAL CENSUS AND EVERY BUG WAS TWO-DIMENSIONAL.
-- tools/gen.lua's control bestiary plants each FORM once, and `ctrlcensus --coverage` asks
-- "does this corpus contain this form" — 13/13 for java, 10/10 for js, honest numbers about
-- the wrong question. Every defect the row model gave up this week was at an INTERSECTION:
--
--   elsif x CHAIN-LENGTH-2      CART-0397  everything past link 1 had NO ROWS (shipped)
--   block x CONDITION-POSITION  CART-0363B a different emit path entirely
--   block x ASSIGNMENT-RHS      CART-0363B no field on the row's node can find it
--   rescue x INSIDE-A-BLOCK     CART-0363B the clause routing had to survive one more level
--   block x NO-OWNER (bare)     CART-0401  a region with no rows, where no census looks
--   modifier x LOOP             CART-0394  the cell nobody has ever emitted
--
-- CART-0394 says it outright: "the missing cell is the INTERSECTION — MODIFIER x LOOP —
-- which no count asks about." A per-form bestiary cannot plant any of them, however complete
-- its form list. So: emit the CROSS PRODUCT, one method per cell, named by its coordinates.
--
-- ★ WHAT MAKES THIS AFFORDABLE IS THAT THE ANSWER KEY IS GONE. gen.lua's analysis tier
-- plants ground truth (~60 lines of emitter per scenario), which is why it is lua-only. A
-- grid feeds ORACLES THAT NEED NO KEY instead — rowcensus (a planted region must have rows),
-- expr.gate (reads == use u rmw), dfparity (coarse == the independent df), translit
-- (emit -> reparse -> identical IR). The cost is the emitter, not the key.
--
-- ★ AND NOTHING IS PERSISTED. tools/bench.lua materializes a synthetic corpus ONLY WHEN ITS
-- DIRECTORY IS MISSING, so a cached corpus is authoritative and the only guard against it
-- going stale is a hand-bumped GEN_VERSION inside the path (`java-g6-s1`). That is the
-- stale-cache shape, one layer up from the extractor's own. This module has NO version and
-- writes nowhere: tools/gridgate.lua mints it into a tempdir per run and checks determinism
-- by minting it TWICE. `--out` exists for a human inspecting a red cell; no gate reads it.
--
-- ── THE AXES ────────────────────────────────────────────────────────────────────────────
--   FORM   the control statement under test
--   SHELL  what encloses it — top / inside a loop / inside an if / inside a catch
--   BODY   empty / one statement / two / the SAME form nested once
--   CHAIN  1..3 links, for the forms that chain (else-if, catch, switch arms)
--
-- ★ EVERY CELL CARRIES THE NODE-TYPE HISTOGRAM IT CLAIMS TO HAVE PLANTED, counted by the
-- emitter as it writes. "It parsed" is not "it planted the form" — `ctrlcensus --coverage`
-- exists because synjava contained `if` and `for` and was called complete. A cell that does
-- not produce the node type it meant to is a SILENT ZERO, and the exact count (not >= 1)
-- is what makes a dropped INNER form visible when the SHELL contributes the same type.
--
-- ★ AND THE POPULATION IS DELIBERATELY WRONG. 82 of 92 real java `switch_rule`s are
-- expression-bodied; a uniform grid says otherwise. This answers "can this form be SEEN at
-- all", never "how much does it matter" — so its census is pinned APART from the real
-- corpora and must never be used to recalibrate one.

local M = {}

-- ── java ────────────────────────────────────────────────────────────────────────────────
-- `node` = the tree-sitter type the form is claimed to plant. `chain` = how many links the
-- form can carry (absent = 1). `nobody` = the BODY variants this form cannot legally take.
-- ★ `unbraced` IS THE C-FAMILY AXIS, and it is not a corner: `if (c) stmt;` with no block.
-- A braced body is a `block`, which flow's BODY set recognises and du stops at; an unbraced
-- one is the statement itself, which neither does — so the head row harvests its own body.
-- Illegal for the forms whose grammar REQUIRES a block (sync, try) and meaningless for a
-- switch arm, which is a statement LIST rather than a single statement.
local JAVA_FORMS = {
    { id = 'ifs',      node = 'if_statement',                  chain = 3 },
    { id = 'whiles',   node = 'while_statement' },
    { id = 'dowhile',  node = 'do_statement' },
    { id = 'for3',     node = 'for_statement' },
    { id = 'foreach',  node = 'enhanced_for_statement' },
    { id = 'switchg',  node = 'switch_block_statement_group',  chain = 3,
        nobody = { empty = true, unbraced = true } },
    { id = 'switchr',  node = 'switch_rule',                   chain = 3,
        nobody = { empty = true, unbraced = true } },
    { id = 'trycatch', node = 'catch_clause',                  chain = 3,
        nobody = { unbraced = true } },
    { id = 'tryres',   node = 'try_with_resources_statement',  nobody = { unbraced = true } },
    { id = 'sync',     node = 'synchronized_statement',        nobody = { unbraced = true } },
    { id = 'labeled',  node = 'labeled_statement' },
}
-- ★ SHELL IS "WHAT ENCLOSES THE FORM", and each entry is a DIFFERENT EMIT PATH, not decor.
-- `inelse` is not `inif` (the alternative branch is reached by other code than the
-- consequence); `indo` is a POST loop's body (the condition is re-emitted AFTER it);
-- `inlambda` is a body flow stops at on the promise that something else mints a node for it.
local SHELLS = { 'top', 'inloop', 'inif', 'inelse', 'indo', 'incatch', 'inlambda' }
local BODIES = { 'empty', 'one', 'two', 'nest', 'unbraced' }

--- emit the java grid. Returns { files = {name -> src}, cells = {...}, skipped = {...} }
--- A cell is { m = <method name>, form, shell, body, chain, want = { [node type] = n } }.
--- `skipped` is NOT silent: an illegal combination is recorded with its reason, because a
--- dropped cell that nobody counts reads exactly like a covered one.
local function java(opts)
    opts = opts or {}
    local fname = 'Grid.java'
    local B, cells, skipped = {}, {}, {}
    local function w(l) B[#B + 1] = l end
    local pad = function (n) return ('    '):rep(n) end

    w('import java.util.List;')
    w('')
    w('public class Grid {')
    w('    static int step(int v) { return v + 1; }')
    w('    static int twice(int v) { return v * 2; }')
    w('    enum Mode { FAST, SLOW, OFF }')
    w('')

    -- the per-cell emitter. `want` accumulates the node-type histogram AS IT WRITES, so the
    -- claim and the code cannot drift: there is one place that decides both.
    local function cell(form, shell, body, chain)
        local want = {}
        local function claim(t) want[t] = (want[t] or 0) + 1 end
        local lbl = 0

        -- BODY: the statements a form encloses. `nest` re-enters the SAME form at chain 1,
        -- which is the axis CART-0397 lived on (a chain, not a form, was truncated).
        local emit_form -- fwd
        local function emit_body(kind, ind)
            if kind == 'empty' then return end
            if kind == 'one' or kind == 'unbraced' then
                w(pad(ind) .. 'acc = step(acc);') return
            end
            if kind == 'two' then
                w(pad(ind) .. 'acc = step(acc);')
                w(pad(ind) .. 'acc = twice(acc);')
                return
            end
            emit_form(form, 1, 'one', ind) -- nest
        end
        -- `unbraced` drops the braces the other variants carry. Kept as a pair of helpers so
        -- every form opts in the same way and no form can half-support it.
        local function ob(kind, p, head) -- open brace (or not)
            w(p .. head .. (kind == 'unbraced' and '' or ' {'))
        end
        local function cb(kind, p, tail) -- close brace (or not)
            if kind ~= 'unbraced' then w(p .. '}' .. (tail or '')) elseif tail then w(p .. tail) end
        end

        function emit_form(f, nchain, bodykind, ind)
            local p = pad(ind)
            if f == 'ifs' then
                claim('if_statement')
                if bodykind == 'unbraced' then
                    -- the chain still chains; only the braces go
                    w(p .. 'if (m > 0)')
                    emit_body(bodykind, ind + 1)
                    for i = 2, nchain do
                        claim('if_statement')
                        w(p .. 'else if (m > ' .. i .. ')')
                        emit_body(bodykind, ind + 1)
                    end
                    if nchain > 1 then
                        w(p .. 'else')
                        emit_body(bodykind, ind + 1)
                    end
                else
                    w(p .. 'if (m > 0) {')
                    emit_body(bodykind, ind + 1)
                    for i = 2, nchain do
                        claim('if_statement') -- java spells `else if` as a NESTED if_statement
                        w(p .. '} else if (m > ' .. i .. ') {')
                        emit_body(bodykind, ind + 1)
                    end
                    if nchain > 1 then
                        w(p .. '} else {')
                        emit_body(bodykind, ind + 1)
                    end
                    w(p .. '}')
                end
            elseif f == 'whiles' then
                claim('while_statement')
                ob(bodykind, p, 'while (acc < 1)')
                emit_body(bodykind, ind + 1)
                if bodykind ~= 'unbraced' then w(p .. '    break;') end
                cb(bodykind, p)
            elseif f == 'dowhile' then
                claim('do_statement')
                ob(bodykind, p, 'do')
                emit_body(bodykind, ind + 1)
                if bodykind == 'unbraced' then w(p .. 'while (false);')
                else w(p .. '} while (false);') end
            elseif f == 'for3' then
                claim('for_statement')
                ob(bodykind, p, 'for (int i = 0; i < 2; i++)')
                emit_body(bodykind, ind + 1)
                cb(bodykind, p)
            elseif f == 'foreach' then
                claim('enhanced_for_statement')
                ob(bodykind, p, 'for (String x : xs)')
                emit_body(bodykind, ind + 1)
                if bodykind ~= 'unbraced' then w(p .. '    acc += x.length();') end
                cb(bodykind, p)
            elseif f == 'switchg' then
                claim('switch_expression')
                w(p .. 'switch (m) {')
                for i = 1, nchain do
                    claim('switch_block_statement_group')
                    w(p .. '    case ' .. i .. ':')
                    emit_body(bodykind, ind + 2)
                    w(p .. '        break;')
                end
                claim('switch_block_statement_group')
                w(p .. '    default:')
                emit_body(bodykind, ind + 2)
                w(p .. '}')
            elseif f == 'switchr' then
                claim('switch_expression')
                w(p .. 'switch (Mode.FAST) {')
                for i = 1, nchain do
                    claim('switch_rule')
                    -- both arm shapes: EXPRESSION-bodied is the real-world majority
                    -- (82 of 92 in the elasticsearch sample), block-bodied is the rarer
                    -- path a block-only fixture would exercise and call covered.
                    if bodykind == 'one' and i == 1 then
                        w(p .. '    case FAST -> acc = step(acc);')
                    else
                        w(p .. '    case ' .. ({ 'FAST', 'SLOW', 'OFF' })[i] .. ' -> {')
                        emit_body(bodykind, ind + 2)
                        w(p .. '    }')
                    end
                end
                claim('switch_rule')
                w(p .. '    default -> {')
                emit_body(bodykind, ind + 2)
                w(p .. '    }')
                w(p .. '}')
            elseif f == 'trycatch' then
                claim('try_statement')
                w(p .. 'try {')
                emit_body(bodykind, ind + 1)
                local ex = { 'IllegalStateException', 'IllegalArgumentException', 'RuntimeException' }
                for i = 1, nchain do
                    claim('catch_clause')
                    w(p .. '} catch (' .. ex[i] .. ' e' .. i .. ') {')
                    emit_body(bodykind, ind + 1)
                end
                w(p .. '}')
            elseif f == 'tryres' then
                claim('try_with_resources_statement')
                claim('catch_clause') -- Reader.close() throws, so the resource form needs one
                w(p .. 'try (java.io.StringReader r = new java.io.StringReader("s")) {')
                emit_body(bodykind, ind + 1)
                w(p .. '} catch (Exception e) {')
                w(p .. '    acc = twice(acc);')
                w(p .. '}')
            elseif f == 'sync' then
                claim('synchronized_statement')
                w(p .. 'synchronized (lock) {')
                emit_body(bodykind, ind + 1)
                w(p .. '}')
            elseif f == 'labeled' then
                lbl = lbl + 1
                claim('labeled_statement')
                claim('while_statement')
                ob(bodykind, p, 'L' .. lbl .. ': while (acc < 1)')
                emit_body(bodykind, ind + 1)
                if bodykind ~= 'unbraced' then w(p .. '    break L' .. lbl .. ';') end
                cb(bodykind, p)
            else
                error('genmatrix: no java emitter for form ' .. tostring(f))
            end
        end

        -- SHELL: what encloses the form. Each shell contributes its OWN node type to the
        -- claim, which is why the gate compares exact counts — a shell `if` must not be able
        -- to stand in for a dropped inner one.
        local name = ('c_%s_%s_%s_ch%d'):format(form, shell, body, chain)
        w('    static int ' .. name .. '(int m, List<String> xs, Object lock) {')
        w('        int acc = 0;')
        if shell == 'top' then
            emit_form(form, chain, body, 2)
        elseif shell == 'inloop' then
            claim('for_statement')
            w('        for (int s = 0; s < 2; s++) {')
            emit_form(form, chain, body, 3)
            w('        }')
        elseif shell == 'inif' then
            claim('if_statement')
            w('        if (m > 0) {')
            emit_form(form, chain, body, 3)
            w('        }')
        elseif shell == 'inelse' then
            -- ★ NOT THE SAME PATH AS `inif`: the ALTERNATIVE branch is reached by different
            -- code than the consequence, and CART-0397 was a bug that lived only there.
            claim('if_statement')
            w('        if (m > 0) {')
            w('            acc = step(acc);')
            w('        } else {')
            emit_form(form, chain, body, 3)
            w('        }')
        elseif shell == 'indo' then
            -- a POST loop's body: its condition is re-emitted AFTER the body, so anything
            -- ordering-sensitive sees a different row sequence here than in a pre-loop
            claim('do_statement')
            w('        do {')
            emit_form(form, chain, body, 3)
            w('        } while (false);')
        elseif shell == 'inlambda' then
            -- ★ flow STOPS at a lambda ("the nested-fn STOP, not the enclosure set: only
            -- where a node is MINTED to hold the rows"). Java mints one for an anonymous
            -- class method and NOT for a lambda, so this shell asks whether the promise
            -- holds. Measured before the axis existed: it does not — the body vanishes.
            -- ★ THE BINDING IS NAMED AFTER THE CELL, and that is not cosmetic. Once a lambda
            -- MINTS a node (CART-0406) its rows live under the binding's name, so a shared
            -- `r` would give all 112 inlambda cells the same node and the per-cell check
            -- could not tell them apart — the grid would go green on a collision. Every
            -- coordinate that can own rows has to be addressable by its coordinates.
            claim('lambda_expression')
            w('        Runnable lam_' .. name .. ' = () -> {')
            emit_form(form, chain, body, 3)
            w('        };')
            w('        lam_' .. name .. '.run();')
        elseif shell == 'incatch' then
            claim('try_statement')
            claim('catch_clause')
            w('        try {')
            w('            acc = step(acc);')
            w('        } catch (RuntimeException e0) {')
            emit_form(form, chain, body, 3)
            w('        }')
        end
        w('        return acc;')
        w('    }')
        w('')
        cells[#cells + 1] = { m = name, form = form, shell = shell,
            body = body, chain = chain, want = want }
    end

    for _, F in ipairs(JAVA_FORMS) do
        for _, shell in ipairs(SHELLS) do
            for _, body in ipairs(BODIES) do
                for chain = 1, (F.chain or 1) do
                    if F.nobody and F.nobody[body] then
                        skipped[#skipped + 1] = { form = F.id, shell = shell, body = body,
                            chain = chain, why = 'body variant not legal for this form' }
                    else
                        cell(F.id, shell, body, chain)
                    end
                end
            end
        end
    end
    w('}')
    return { files = { [fname] = table.concat(B, '\n') .. '\n' },
        cells = cells, skipped = skipped, file = fname, lang = 'java',
        method_node = 'method_declaration', qualify = 'Grid::' }
end


-- ── ruby ────────────────────────────────────────────────────────────────────────────────
-- ★ THE SECOND LANGUAGE IS PART OF THE CLAIM. A one-language "matrix" proves the emitter
-- works, not that the DESIGN does — and ruby is the language whose axes are already named on
-- open tickets nobody has ever emitted a cell for: MODIFIER x LOOP (CART-0394, "the missing
-- cell is the INTERSECTION") and `for x in xs` (CART-0393, the 4th phantom free variable).
-- Both are FORMS here, so they stop being arguments and start being numbers.
--
-- Ruby has no braces, so there is no `unbraced` axis — its equivalent split is the MODIFIER
-- form, which is a different node type rather than a different body shape. And its shells
-- include `inblock`: an attached `do…end`, the form 18-20% of ruby statements sit inside
-- (CART-0363 part B) and the ruby analogue of java's `inlambda`.
local RUBY_FORMS = {
    { id = 'ifs',        node = 'if',              chain = 3 },
    { id = 'unlesss',    node = 'unless' },
    { id = 'whiles',     node = 'while' },
    { id = 'untils',     node = 'until' },
    { id = 'forin',      node = 'for' },
    { id = 'cases',      node = 'when',            chain = 3 },
    { id = 'begins',     node = 'rescue',          chain = 3 },
    { id = 'doblock',    node = 'do_block' },
    { id = 'braceblock', node = 'block' },
    -- the MODIFIERS. A modifier takes exactly ONE statement — and that statement may be a `begin … end` holding any
    -- body, which for `while`/`until` is ruby's POST-TEST loop (`begin … end while c`: the body runs first). So every
    -- body variant is legal: `one` is the bare form, the others wrap their body in a begin (CART-0405: these 72 cells
    -- were SKIPPED as illegal, and the skip hid CART-1889 — that whole form was one opaque row)
    { id = 'ifmod',      node = 'if_modifier' },
    { id = 'unlessmod',  node = 'unless_modifier' },
    { id = 'whilemod',   node = 'while_modifier' },
    { id = 'untilmod',   node = 'until_modifier' },
}
local RUBY_SHELLS = { 'top', 'inloop', 'inif', 'inelse', 'inblock', 'inrescue' }
local RUBY_BODIES = { 'empty', 'one', 'two', 'nest' }
local MODKW = { ifmod = { 'if', 'm > 0' }, unlessmod = { 'unless', 'm > 0' },
    whilemod = { 'while', 'm > 100' }, untilmod = { 'until', 'm > 100' } }

local function ruby(opts)
    opts = opts or {}
    local fname = 'grid.rb'
    local B, cells, skipped = {}, {}, {}
    local function w(l) B[#B + 1] = l end
    local pad = function (n) return ('  '):rep(n) end

    w('class Grid')
    w('  def step(v)')
    w('    v + 1')
    w('  end')
    w('  def twice(v)')
    w('    v * 2')
    w('  end')
    w('')

    local function cell(form, shell, body, chain)
        local want = {}
        local function claim(t) want[t] = (want[t] or 0) + 1 end
        local name = ('c_%s_%s_%s_ch%d'):format(form, shell, body, chain)

        local emit_form
        local function emit_body(kind, ind)
            if kind == 'empty' then return end
            if kind == 'one' then w(pad(ind) .. 'acc = step(acc)') return end
            if kind == 'two' then
                w(pad(ind) .. 'acc = step(acc)')
                w(pad(ind) .. 'acc = twice(acc)')
                return
            end
            emit_form(form, 1, 'one', ind)
        end

        function emit_form(f, nchain, bodykind, ind)
            local p = pad(ind)
            if f == 'ifs' then
                claim('if')
                w(p .. 'if m > 0')
                emit_body(bodykind, ind + 1)
                for i = 2, nchain do
                    claim('elsif')
                    w(p .. 'elsif m > ' .. i)
                    emit_body(bodykind, ind + 1)
                end
                if nchain > 1 then w(p .. 'else'); emit_body(bodykind, ind + 1) end
                w(p .. 'end')
            elseif f == 'unlesss' then
                claim('unless')
                w(p .. 'unless m > 0')
                emit_body(bodykind, ind + 1)
                w(p .. 'end')
            elseif f == 'whiles' then
                claim('while')
                w(p .. 'while acc < 1')
                emit_body(bodykind, ind + 1)
                w(p .. '  break')
                w(p .. 'end')
            elseif f == 'untils' then
                claim('until')
                w(p .. 'until acc > 0')
                emit_body(bodykind, ind + 1)
                w(p .. '  break')
                w(p .. 'end')
            elseif f == 'forin' then
                -- ★ CART-0393's cell: LOOPVAR has no ruby entry, so `x` may be a free USE
                claim('for')
                w(p .. 'for x in xs')
                emit_body(bodykind, ind + 1)
                w(p .. 'end')
            elseif f == 'cases' then
                claim('case')
                w(p .. 'case m')
                for i = 1, nchain do
                    claim('when')
                    w(p .. 'when ' .. i)
                    emit_body(bodykind, ind + 1)
                end
                w(p .. 'else')
                emit_body(bodykind, ind + 1)
                w(p .. 'end')
            elseif f == 'begins' then
                claim('begin')
                w(p .. 'begin')
                emit_body(bodykind, ind + 1)
                local ex = { 'ArgumentError', 'TypeError', 'RuntimeError' }
                for i = 1, nchain do
                    claim('rescue')
                    w(p .. 'rescue ' .. ex[i] .. ' => e' .. i)
                    emit_body(bodykind, ind + 1)
                end
                claim('ensure')
                w(p .. 'ensure')
                emit_body(bodykind, ind + 1)
                w(p .. 'end')
            elseif f == 'doblock' then
                claim('do_block')
                w(p .. 'xs.each do |x|')
                emit_body(bodykind, ind + 1)
                w(p .. 'end')
            elseif f == 'braceblock' then
                claim('block')
                w(p .. 'xs.each { |x|')
                emit_body(bodykind, ind + 1)
                w(p .. '}')
            elseif MODKW[f] then
                -- ★ CART-0394's cell (whilemod / untilmod): the four block loops and the two IF modifiers both
                -- landed in part A, so every aggregate looked complete. This is the product.
                local kw, cond = MODKW[f][1], MODKW[f][2]
                claim(kw .. '_modifier')
                if bodykind == 'one' then
                    w(p .. 'acc = step(acc) ' .. kw .. ' ' .. cond)
                else
                    claim('begin')
                    w(p .. 'begin')
                    emit_body(bodykind, ind + 1)
                    w(p .. 'end ' .. kw .. ' ' .. cond)
                end
            else
                error('genmatrix: no ruby emitter for form ' .. tostring(f))
            end
        end

        w('  def ' .. name .. '(m, xs)')
        w('    acc = 0')
        if shell == 'top' then
            emit_form(form, chain, body, 2)
        elseif shell == 'inloop' then
            claim('while')
            w('    while acc < 1')
            emit_form(form, chain, body, 3)
            w('      break')
            w('    end')
        elseif shell == 'inif' then
            claim('if')
            w('    if m > 0')
            emit_form(form, chain, body, 3)
            w('    end')
        elseif shell == 'inelse' then
            claim('if')
            w('    if m > 0')
            w('      acc = step(acc)')
            w('    else')
            emit_form(form, chain, body, 3)
            w('    end')
        elseif shell == 'inblock' then
            -- an attached do…end: 18-20% of ruby statements live inside one
            claim('do_block')
            w('    xs.each do |y|')
            emit_form(form, chain, body, 3)
            w('    end')
        elseif shell == 'inrescue' then
            claim('begin'); claim('rescue')
            w('    begin')
            w('      acc = step(acc)')
            w('    rescue StandardError => e0')
            emit_form(form, chain, body, 3)
            w('    end')
        end
        w('    acc')
        w('  end')
        w('')
        cells[#cells + 1] = { m = name, form = form, shell = shell,
            body = body, chain = chain, want = want }
    end

    for _, F in ipairs(RUBY_FORMS) do
        for _, shell in ipairs(RUBY_SHELLS) do
            for _, body in ipairs(RUBY_BODIES) do
                for chain = 1, (F.chain or 1) do
                    cell(F.id, shell, body, chain)
                end
            end
        end
    end
    w('end')
    return { files = { [fname] = table.concat(B, '\n') .. '\n' },
        cells = cells, skipped = skipped, file = fname, lang = 'ruby',
        method_node = 'method', qualify = 'Grid#' }
end

-- ── cpp ─────────────────────────────────────────────────────────────────────────────────
-- ★ THE THIRD LANGUAGE ADDS AN AXIS THE OTHER TWO DO NOT HAVE: THE HEAD — what CONTAINS the method. In java and
-- ruby every cell sits in one plain class, because nothing about a class head can go wrong there. In C++ it can,
-- and NOT LOCALLY (TSGAP-0007): tree-sitter-cpp has no preprocessor, so `class GRID_EXPORT GridE {` names the class
-- GRID_EXPORT, turns its body into a function's compound_statement, and every method re-emerges as a FREE FUNCTION
-- under its bare name. The two calibrated cpp corpora (7kaa, colobot) use no export macro, so neither ever showed
-- it; v8 did, twice — CART-0404 (expr's re-parse skipped the repair: 472 rows) and CART-1891 (the macro BEFORE
-- `class`: 256 rows). Each repair now has a cell, minted per run, so removing either turns this grid red.
-- ★ A MACRO HEAD IS MINTED WITH AND WITHOUT A BASE CLAUSE: the wreck has no ERROR at all without one (`has_error()`
-- cannot see it), and with one the wreck's SHAPE depends on the base — measured on the first mint, where `MACRO class
-- Foo : public GridBase` was unrepaired because a 6+-byte base name moves `class` into the ERROR (CART-2357, fixed).
-- NOT planted: a macro IN the base clause (`: public NON_EXPORTED_BASE(Z)`), the shape the repair's
-- ERROR-before-declarator test exists for — TSGAP-0007 records it as a residue no repair claims.
-- ★ EVERY CLASS HEAD CARRIES `friend class` AND A DATA MEMBER, because those are what a wrecked class body turns
-- into statements (v8: 360 of the 472 CART-0404 rows were `friend`).
-- ★ ONE `.cc`, NO HEADER AXIS. A lone `.h` parses as C (cache v134); `.h` beside `.cc` is NOT covered here.
-- `exp`/`pre` macros are defined NOWHERE in the file, as in a real library (they come from an export header).
local CPP_FORMS = {
    { id = 'ifs',      node = 'if_statement',     chain = 3 },
    { id = 'whiles',   node = 'while_statement' },
    { id = 'dowhile',  node = 'do_statement' },
    { id = 'for3',     node = 'for_statement' },
    { id = 'rangefor', node = 'for_range_loop' },
    { id = 'switchc',  node = 'case_statement',   chain = 3, nobody = { unbraced = true } },
    { id = 'trycatch', node = 'catch_clause',     chain = 3, nobody = { unbraced = true } },
    { id = 'lambda',   node = 'lambda_expression', nobody = { unbraced = true } },
}
local CPP_SHELLS = { 'top', 'inloop', 'inif', 'inelse', 'indo', 'incatch', 'inlambda' }
-- HEAD: `q` = the node-name prefix the extractor gives a method there (namespaces are NOT part of it, and an inner
-- class qualifies by itself alone: `Inner::m`), `box` = the enclosing class/namespace chain the TREE must show,
-- `open`/`close` wrap the head's cells; `ool` declares in the class and defines outside.
local CPP_HEADS = {
    { id = 'free',  q = '',        box = '' },
    { id = 'cls',   q = 'GridC::', box = 'GridC', open = { 'class GridC {' } },
    { id = 'ool',   q = 'GridO::', box = 'GridO', open = { 'class GridO {' }, ool = true },
    { id = 'exp',   q = 'GridE::', box = 'GridE', open = { 'class GRID_EXPORT GridE {' } },
    { id = 'expb',  q = 'GridB::', box = 'GridB',
        open = { 'class GRID_EXPORT GridB : public GridBase {' } },
    { id = 'pre',   q = 'GridP::', box = 'GridP', open = { 'GRID_OBJECT class GridP {' } },
    { id = 'preb',  q = 'GridQ::', box = 'GridQ',
        open = { 'GRID_OBJECT class GridQ : public GridBase {' } },
    -- (CART-2362: a macro before `template`, and a macro before a SPECIALIZATION's name — `class MACRO Name<T>`)
    { id = 'tmpl',  q = 'GridT::', box = 'GridT',
        open = { 'GRID_OBJECT template <class D>', 'class GridT : public GridBase {' } },
    { id = 'spec',  q = 'GridS<int>::', box = 'GridS<int>',
        open = { 'template <>', 'class GRID_POINTER GridS<int> : public GridBase {' } },
    { id = 'inner', q = 'GridI::', box = 'GridOuter::GridI',
        open = { 'class GridOuter {', ' public:', '  int outer_ = 0;', 'class GridI {' }, close = { '};' } },
    { id = 'ns',    q = '',        box = 'gridns', open = { 'namespace gridns {' }, ns = true },
}

local function cpp(opts)
    opts = opts or {}
    local fname = 'grid.cc'
    local B, cells, skipped = {}, {}, {}
    local function w(l) B[#B + 1] = l end
    local pad = function (n) return ('    '):rep(n) end

    w('#include <stdexcept>')
    w('#include <vector>')
    w('')
    w('static int step(int v) { return v + 1; }')
    w('static int twice(int v) { return v * 2; }')
    w('class GridBase {};')
    w('class GridFriend;')
    w('template <typename T> class GridS;') -- (the primary the `spec` head specializes)
    w('')

    -- one method's text, plus its claim. Same shape as the java emitter: `want` is accumulated AS IT WRITES.
    local function cell(head, form, shell, body, chain, out, sig)
        local name = ('c_%s_%s_%s_%s_ch%d'):format(form, head.id, shell, body, chain)
        local nfl = 0 -- (the `lambda` form's bindings, numbered within the cell: `nest` puts one inside another)
        local want = {}
        local function claim(t) want[t] = (want[t] or 0) + 1 end
        local function o(l) out[#out + 1] = l end
        local emit_form
        local function emit_body(kind, ind)
            if kind == 'empty' then return end
            if kind == 'one' or kind == 'unbraced' then o(pad(ind) .. 'acc = step(acc);') return end
            if kind == 'two' then
                o(pad(ind) .. 'acc = step(acc);')
                o(pad(ind) .. 'acc = twice(acc);')
                return
            end
            emit_form(form, 1, 'one', ind) -- nest
        end
        local function ob(kind, p, hd) o(p .. hd .. (kind == 'unbraced' and '' or ' {')) end
        local function cb(kind, p, tail)
            if kind ~= 'unbraced' then o(p .. '}' .. (tail or '')) elseif tail then o(p .. tail) end
        end
        function emit_form(f, nchain, bodykind, ind)
            local p = pad(ind)
            if f == 'ifs' then
                -- C++ spells `else if` as an if_statement inside an else_clause: one if_statement per link
                claim('if_statement')
                if bodykind == 'unbraced' then
                    o(p .. 'if (m > 0)')
                    emit_body(bodykind, ind + 1)
                    for i = 2, nchain do
                        claim('if_statement')
                        o(p .. 'else if (m > ' .. i .. ')')
                        emit_body(bodykind, ind + 1)
                    end
                    if nchain > 1 then o(p .. 'else'); emit_body(bodykind, ind + 1) end
                else
                    o(p .. 'if (m > 0) {')
                    emit_body(bodykind, ind + 1)
                    for i = 2, nchain do
                        claim('if_statement')
                        o(p .. '} else if (m > ' .. i .. ') {')
                        emit_body(bodykind, ind + 1)
                    end
                    if nchain > 1 then o(p .. '} else {'); emit_body(bodykind, ind + 1) end
                    o(p .. '}')
                end
            elseif f == 'whiles' then
                claim('while_statement')
                ob(bodykind, p, 'while (acc < 1)')
                emit_body(bodykind, ind + 1)
                if bodykind ~= 'unbraced' then o(p .. '    break;') end
                cb(bodykind, p)
            elseif f == 'dowhile' then
                claim('do_statement')
                ob(bodykind, p, 'do')
                emit_body(bodykind, ind + 1)
                if bodykind == 'unbraced' then o(p .. 'while (false);') else o(p .. '} while (false);') end
            elseif f == 'for3' then
                claim('for_statement')
                ob(bodykind, p, 'for (int i = 0; i < 2; i++)')
                emit_body(bodykind, ind + 1)
                cb(bodykind, p)
            elseif f == 'rangefor' then
                claim('for_range_loop')
                ob(bodykind, p, 'for (int x : xs)')
                emit_body(bodykind, ind + 1)
                if bodykind ~= 'unbraced' then o(p .. '    acc += x;') end
                cb(bodykind, p)
            elseif f == 'switchc' then
                claim('switch_statement')
                o(p .. 'switch (m) {')
                for i = 1, nchain do
                    claim('case_statement')
                    o(p .. 'case ' .. i .. ':')
                    emit_body(bodykind, ind + 1)
                    o(p .. '    break;')
                end
                claim('case_statement') -- (tree-sitter-cpp: `default:` is a case_statement too)
                o(p .. 'default:')
                emit_body(bodykind, ind + 1)
                o(p .. '    break;')
                o(p .. '}')
            elseif f == 'trycatch' then
                claim('try_statement')
                o(p .. 'try {')
                emit_body(bodykind, ind + 1)
                local ex = { 'std::invalid_argument', 'std::range_error', 'std::exception' }
                for i = 1, nchain do
                    claim('catch_clause')
                    o(p .. '} catch (const ' .. ex[i] .. ' &e' .. i .. ') {')
                    emit_body(bodykind, ind + 1)
                end
                o(p .. '}')
            elseif f == 'lambda' then
                claim('lambda_expression')
                -- ★ NAMED AFTER THE CELL, like the inlambda shell's binding: a cpp lambda MINTS a node (CART-2358), and a
                -- shared `fl` would give hundreds of cells' lambdas one name — a collision no lookup could tell apart
                nfl = nfl + 1
                local fl = ('fl%d_%s'):format(nfl, name)
                o(p .. 'auto ' .. fl .. ' = [&]() {')
                emit_body(bodykind, ind + 1)
                o(p .. '};')
                o(p .. fl .. '();')
            else
                error('genmatrix: no cpp emitter for form ' .. tostring(f))
            end
        end

        -- ★ EVERY IN-CLASS CELL OPENS ITS OWN `public:` SECTION, because that is where a wreck hurts: in a dissolved
        -- class body the access specifier is a LABEL and the first member after it a `labeled_statement > declaration`,
        -- not a function_definition — so a re-parse without the repair finds no function there and falls back to the
        -- wreck's (CART-0404: flow over a whole class body). A method after a method still parses as a function, and
        -- the first grid placed none here: removing expr's repair left it green (measured by mutation).
        if head.open and not head.ns and not head.ool then o(' public:') end
        o(sig(name) .. ' {')
        o('    int acc = 0;')
        if shell == 'top' then
            emit_form(form, chain, body, 1)
        elseif shell == 'inloop' then
            claim('for_statement')
            o('    for (int s = 0; s < 2; s++) {')
            emit_form(form, chain, body, 2)
            o('    }')
        elseif shell == 'inif' then
            claim('if_statement')
            o('    if (m > 0) {')
            emit_form(form, chain, body, 2)
            o('    }')
        elseif shell == 'inelse' then
            claim('if_statement')
            o('    if (m > 0) {')
            o('        acc = step(acc);')
            o('    } else {')
            emit_form(form, chain, body, 2)
            o('    }')
        elseif shell == 'indo' then
            claim('do_statement')
            o('    do {')
            emit_form(form, chain, body, 2)
            o('    } while (false);')
        elseif shell == 'incatch' then
            claim('try_statement'); claim('catch_clause')
            o('    try {')
            o('        acc = step(acc);')
            o('    } catch (const std::exception &e0) {')
            emit_form(form, chain, body, 2)
            o('    }')
        elseif shell == 'inlambda' then
            -- the binding is named after the cell (java's CART-0406 lesson): a node minted for it must be addressable
            claim('lambda_expression')
            o('    auto lam_' .. name .. ' = [&]() {')
            emit_form(form, chain, body, 2)
            o('    };')
            o('    lam_' .. name .. '();')
        end
        o('    return acc;')
        o('}')
        cells[#cells + 1] = { m = name, node = head.q .. name, box = head.box,
            head = head.id, form = form, shell = shell, body = body, chain = chain, want = want,
            lam = 'lam_' .. name } -- (a lambda is no member: bare in every head, CART-2358)
    end

    for _, H in ipairs(CPP_HEADS) do
        local defs, decls = {}, {}
        local PARAMS = '(int m, std::vector<int> &xs)'
        local sig
        if H.ool then
            sig = function (nm) decls[#decls + 1] = '    int ' .. nm .. PARAMS .. ';'; return 'int GridO::' .. nm .. PARAMS end
        elseif H.open and not H.ns then
            sig = function (nm) return 'int ' .. nm .. PARAMS end
        else
            sig = function (nm) return 'static int ' .. nm .. PARAMS end
        end
        for _, F in ipairs(CPP_FORMS) do
            for _, shell in ipairs(CPP_SHELLS) do
                for _, body in ipairs(BODIES) do
                    for chain = 1, (F.chain or 1) do
                        if F.nobody and F.nobody[body] then
                            skipped[#skipped + 1] = { form = F.id, shell = shell, body = body, chain = chain,
                                head = H.id, why = 'body variant not legal for this form' }
                        else
                            cell(H, F.id, shell, body, chain, defs, sig)
                        end
                    end
                end
            end
        end
        for _, l in ipairs(H.open or {}) do w(l) end
        if H.open and not H.ns then
            -- what a wrecked body turns into statements: a friend declaration and a data member
            w(' public:')
            w('    friend class GridFriend;')
            w('    int field_ = 0;')
        end
        local inside = H.open and not H.ns and not H.ool
        for _, l in ipairs(H.ool and decls or defs) do w(inside and ('    ' .. l) or l) end
        if H.ns then w('}  // namespace gridns')
        elseif H.open then w('};') end
        for _, l in ipairs(H.close or {}) do w(l) end
        if H.ool then for _, l in ipairs(defs) do w(l) end end
        w('')
    end
    return { files = { [fname] = table.concat(B, '\n') .. '\n' },
        cells = cells, skipped = skipped, file = fname, lang = 'cpp', strict = true,
        -- a cpp `function_definition` has no `name` field: the name is the innermost declarator's last identifier,
        -- and its BOX is the class/namespace chain around it plus the qualifier of an out-of-line definition
        method_node = 'function_definition', locate = function (root, src) return M.cpp_locate(root, src) end }
end

--- cpp: method name -> { node, box } over a tree. `box` = enclosing class/struct/namespace names joined by `::`,
--- then an out-of-line definition's qualifier — so a wreck (the class gone, its methods free) shows as a box mismatch.
function M.cpp_locate(root, src)
    local out = {}
    local function text(n) return vim.treesitter.get_node_text(n, src) end
    local function walk(n, chain)
        local t = n:type()
        if t == 'function_definition' then
            local d = n:field('declarator')[1]
            while d and d:type() ~= 'function_declarator' do d = d:field('declarator')[1] end
            local id = d and d:field('declarator')[1]
            if id then
                local box = chain
                if id:type() == 'qualified_identifier' then
                    local sc, nm = id:field('scope')[1], id:field('name')[1]
                    if sc then box = (box ~= '' and (box .. '::') or '') .. text(sc) end
                    id = nm
                end
                if id then out[text(id)] = { node = n, box = box } end
            end
        end
        local nm = (t == 'class_specifier' or t == 'struct_specifier' or t == 'namespace_definition')
            and n:field('name')[1]
        local sub = nm and n:field('body')[1] and ((chain ~= '' and (chain .. '::') or '') .. text(nm)) or chain
        for c in n:iter_children() do if c:named() then walk(c, sub) end end
    end
    walk(root, '')
    return out
end

local LANGS = { java = java, ruby = ruby, cpp = cpp }

--- Emit the grid for `lang`. Pure: returns text, writes nothing.
---@param lang string
---@param opts table|nil
function M.grid(lang, opts)
    local f = LANGS[lang]
    if not f then
        error('genmatrix: no grid for ' .. tostring(lang)
            .. ' (have: ' .. table.concat(vim.tbl_keys(LANGS), ', ') .. ')')
    end
    return f(opts)
end

function M.langs()
    local out = {}
    for k in pairs(LANGS) do out[#out + 1] = k end
    table.sort(out)
    return out
end

--- Materialize a grid into `dir`. The ONLY writer, and nothing in a gate calls it with a
--- path that outlives the run (see the ★ note at the top).
function M.write(g, dir)
    vim.fn.mkdir(dir, 'p')
    for name, src in pairs(g.files) do
        vim.fn.writefile(vim.split(src, '\n', { plain = true }), dir .. '/' .. name)
    end
    return dir
end

return M
