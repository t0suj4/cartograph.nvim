-- ROW CENSUS — the gate for the FINE row model (CART-0389).
--
-- ★★ NOTHING GATED IT. Measured on colobot-base by disabling cpp `for_range_loop`:
-- 2522 rows and 988 opened control structures appeared and disappeared with EVERY EXISTING
-- COLUMN GREEN. That is structural, not accidental:
--   · `struct` gates nodes / edges / calls, and opening a control form repartitions rows
--     WITHIN a function — it mints no node and moves no edge.
--   · `dfpar` gates the COARSE projection, and coarse groups a control row TOGETHER WITH its
--     body under the top-level ancestor, so an opened loop and an unopened one are the SAME
--     coarse statement with the SAME def/use union.
--   · `fold` / `cache` / `par` are round-trips: they check that what we stored comes back,
--     not that what we stored was right.
-- So the fine row model — the entire subject of CART-0363, 0382 and 0386 — was gated only by
-- unit tests on hand-written fixtures. That is why java's switch and ruby's begin/rescue
-- could be 100% opaque for a long time in a repo with 21 gated corpora and 10 invariant
-- columns: not carelessness, but THERE WAS NO NUMBER THAT COULD MOVE.
--
-- ★ THE OPENED/OPAQUE TEST IS STRUCTURAL AND CANNOT DRIFT. "A control row is OPENED iff some
-- OTHER row names it as parent" asks the rows themselves. The obvious alternative — keep a
-- set of control node types and check membership — is the exact defect this repo has now hit
-- four times (flow's CTRL vs cfg.lua's COND, a stale copy inside the probe MEASURING that
-- fix, four disagreeing LOOPISH tables, and a base CATCH the spec seam never reached). An
-- audit tool holding its own copy of the answer audits itself.
--
-- ★ AND WHAT COUNTS AS A CONTROL ROW IS READ OFF flow's OWN OUTPUT, not restated: flow sets
-- `kind = <raw node type>` for a control statement and `kind = 'stmt'` for everything else,
-- plus 'catch'/'case' for clause rows. So `kind ~= 'stmt'` IS flow's answer to "is this row
-- structural", by construction.

local M = {}

--- Census the fine rows of an extracted graph.
--- Returns { rows, fns, cats } where `cats` is the DIFFABLE map, mirroring dfparity:
---   rows / opened / opaque  — the totals
---   <node type>             — opened count for that control form
--- A form that stops opening drives its own key to zero, so the diff names it.
---@param data table  an extracted graph (production; no second walk needed)
function M.check(data)
    local flow = require 'cartograph.flow'
    local cats = { rows = 0, opened = 0, opaque = 0 }
    local fns = 0
    for _, n in ipairs(data.nodes or {}) do
        if flow.present(n) then
            local fl = flow.record(n)
            local stmts = fl and fl.stmts
            if stmts then
                fns = fns + 1
                -- which rows have a child? (the structural OPENED test)
                local haskid = {}
                for _, s in ipairs(stmts) do
                    cats.rows = cats.rows + 1
                    if s.parent and s.parent > 0 then haskid[s.parent] = true end
                end
                for i, s in ipairs(stmts) do
                    local kind = s.kind
                    if kind and kind ~= 'stmt' then
                        -- key by the RAW node type where there is one (control rows), else
                        -- by kind ('catch'/'case' clause rows carry no `t`)
                        local key = s.t or kind
                        if haskid[i] then
                            cats.opened = cats.opened + 1
                            cats[key] = (cats[key] or 0) + 1
                        else
                            cats.opaque = cats.opaque + 1
                            -- ★ AN OPAQUE FORM GETS ITS OWN KEY, not silence. A control row
                            -- with no children is either an empty body (fine) or a form we
                            -- failed to open (the bug). Counting them together under
                            -- `opaque` would hide WHICH form went dark.
                            cats[key .. ':opaque'] = (cats[key .. ':opaque'] or 0) + 1
                        end
                    end
                end
            end
        end
    end
    return { rows = cats.rows, fns = fns, cats = cats }
end

--- Census one-liner (stable order: totals first, then forms by descending count).
function M.census(cats)
    local parts = { ('rows=%d opened=%d opaque=%d'):format(
        cats.rows or 0, cats.opened or 0, cats.opaque or 0) }
    local ord = {}
    for k, v in pairs(cats) do
        if k ~= 'rows' and k ~= 'opened' and k ~= 'opaque' then
            ord[#ord + 1] = { k = k, v = v }
        end
    end
    table.sort(ord, function (a, b)
        if a.v ~= b.v then return a.v > b.v end
        return a.k < b.k
    end)
    for _, e in ipairs(ord) do parts[#parts + 1] = e.k .. '=' .. e.v end
    return table.concat(parts, ' ')
end

--- Diff against a pinned census; returns report lines (empty = agree). Mirrors dfparity.diff
--- so a caller can treat the two columns identically.
function M.diff(cats, expected)
    local out, seen = {}, {}
    for k, v in pairs(cats) do
        seen[k] = true
        local e = expected[k]
        if e ~= v then out[#out + 1] = ('    %s %s→%d'):format(k, e == nil and '(new)' or e, v) end
    end
    for k, e in pairs(expected) do
        if not seen[k] then out[#out + 1] = ('    %s %d→0 (GONE)'):format(k, e) end
    end
    table.sort(out)
    return out
end

--- PINNED per-corpus census. Same discipline as dfparity.EXPECTED: only a corpus with a
--- pinned `rev` can hold one, because a LIVING corpus moves it every cut for free.
--- A deliberate flow change recalibrates the affected entry AFTER reviewing the delta —
--- and here the review question is always the same: did a form's opened count go DOWN?
M.EXPECTED = {
    -- recalib 2026-12-11 (CART-0401 / CART-0362, cache v448: a bare block is a region): synjs, bash, cpp, cppmodern,
    -- go re-pinned — every delta a bare-block class (statement_block / compound_statement / block now opened, with the
    -- control statements inside them); libs PARTIALLY (its own share only: block 67, block:opaque 1, if +2, opaque +1,
    -- opened +69, rows +287), so its pre-existing drift (if +2, opened +2, rows +390, red on the old code) stays red.
    -- Calibrated 2026-08-11 on arrival of this column, over the --quick tier. Every entry is
    -- a corpus with a pinned rev or a deterministic synthetic identity; the LIVING corpora
    -- (self, bnw, wow, desynced, factorio, se) deliberately have none, the same rule
    -- dfparity.EXPECTED follows -- a corpus that changes under the pin moves the number for
    -- free, so a delta there would never mean a regression.
    --
    -- ★ THE REVIEW QUESTION FOR ANY DELTA IS ALWAYS THE SAME: did a form's OPENED count go
    -- DOWN, or did a `<form>:opaque` count go UP? Either means a construct stopped opening,
    -- which is the class of bug this column exists for. Rows/opened rising is what a new
    -- language form looks like.
    --
    -- ★ AND THE ENTRIES BELOW ARE THE WEEK'S WORK MADE VISIBLE, which is the point: libs
    -- carries try_with_resources_statement=642 / enhanced_for_statement=431 / switch_rule=157
    -- / switch_expression=48 (CART-0363), ruby carries begin=26 (CART-0386), cppmodern
    -- for_range_loop=257 (CART-0363 + CART-0385), and synjava/synjs carry the control
    -- bestiary (CART-0377). Before this column, every one of those could have gone to zero
    -- with the whole matrix green.
    -- recalib 2026-11-22 (CART-2263, bisected; the old 9439 reads 9422 under today's parsers at its own commit): 9422 -> 11144 at
    -- 9300970d (CART-0667: bash's case / elif / for become control and open) and -> 11320 at 69139be0 (CART-0668: the
    -- arithmetic for is a control loop — c_style_for_statement 88). Intended.
    bash = { rows = 11322, opened = 2296, opaque = 23, c_style_for_statement = 88, case_item = 646,
        ['case_item:opaque'] = 23, case_statement = 110, catch = 1, elif_clause = 290, for_statement = 69,
        if_statement = 1057, try_statement = 1, while_statement = 32, compound_statement = 2 },
    -- recalib 2026-11-22 (CART-2263, bisected): rows 81377 -> 81473 at 817962b3 (CART-2220: src/OUNITAT.cpp no longer tears) and
    -- -> 81537 at b8aa614c (CART-2222 part 2: src/OUNITA.cpp) — the un-torn files' rows. Intended.
    cpp = { rows = 81753, opened = 20152, opaque = 260, case_statement = 1755, ['case_statement:opaque'] = 241,
        ['cond:opaque'] = 12, do_statement = 12, for_statement = 2232, if_statement = 14941,
        ['if_statement:opaque'] = 3, preproc_elif = 22, preproc_else = 89, preproc_if = 122, preproc_ifdef = 456,
        ['preproc_ifdef:opaque'] = 4, switch_statement = 319, while_statement = 178, compound_statement = 26 },
    -- recalib 2026-11-22 (CART-2263, bisected): rows 63383 -> 63386 in ONE step, 6c0d7ad0 (CART-1092: the parse view recovers a
    -- defaulted member with a return type; its rows appear). Intended.
    -- recalib 2026-11-28 (CART-2358, A CPP LAMBDA MINTS A NODE): rows 63386 -> 63559, opened 12999 -> 13025, if 11193 ->
    -- 11215, for_range_loop 259 -> 261, try / catch +1 — the 44 lambda bodies (named, and callback arguments) had no rows
    -- in any node; opaque unchanged. Intended.
    cppmodern = { rows = 63589, opened = 13032, opaque = 364, case_statement = 651, ['case_statement:opaque'] = 355,
        catch = 43, ['cond:opaque'] = 5, do_statement = 5, for_range_loop = 261, for_statement = 623,
        if_statement = 11218, ['if_statement:opaque'] = 4, preproc_else = 3, preproc_if = 3, preproc_ifdef = 2,
        switch_statement = 86, try_statement = 42, while_statement = 91, compound_statement = 4 },
    -- go / mootools / synjs recalib @ CART-0390: js/ts SWITCH BODIES now open (they were
    -- one opaque `switch_body` row). switch_case/switch_default are NEW keys; if_statement
    -- also rises, which is control NESTED INSIDE the bodies that were folded. go moves
    -- because its corpus carries js files too.
    -- recalib 2026-11-22 (CART-2261): go's type switch and select are SWITCHES now — type_case 366 and communication_case
    -- 15 are case rows with their bodies opened (rows 59034 -> 59956, opened 12758 -> 13344; if_statement / for_statement
    -- rise by the control nested in bodies that used to fold into the case row); dfparity and the expr census agree.
    go = { rows = 59990, opened = 13361, opaque = 74, catch = 18, ['catch:opaque'] = 6, communication_case = 15,
        ['communication_case:opaque'] = 9, default_case = 269, ['default_case:opaque'] = 8, expression_case = 974,
        ['expression_case:opaque'] = 33, expression_switch_statement = 322, for_in_statement = 7,
        for_statement = 2196, if_statement = 8953, ['if_statement:opaque'] = 1, select_statement = 12,
        switch_case = 23, ['switch_case:opaque'] = 4, switch_default = 4, switch_statement = 8, try_statement = 29,
        type_case = 366, ['type_case:opaque'] = 12, type_switch_statement = 140, while_statement = 16, block = 9, ['block:opaque'] = 1 },
    grocy = { rows = 8844, opened = 1872, opaque = 3, case_statement = 15, catch = 83,
        ['catch:opaque'] = 2, else_if_clause = 39, ['else_if_clause:opaque'] = 1,
        for_statement = 5, foreach_statement = 73, if_statement = 1572, switch_statement = 3,
        try_statement = 82 },
    haskell = { rows = 30, opened = 8, opaque = 0, if_statement = 6, while_statement = 2 },
    jquery = { rows = 3441, opened = 869, opaque = 6, catch = 9, ['catch:opaque'] = 5,
        for_in_statement = 31, for_statement = 56, if_statement = 713, try_statement = 14,
        while_statement = 46, ['while_statement:opaque'] = 1 },
    -- recalib @ CART-0406: +4680 rows / +151 opened = A JAVA LAMBDA NOW HAS A NODE, so its body
    -- has rows at all. Every form rose and none fell — the shape of the delta IS the review
    -- question's answer. `opaque` UNMOVED at 102, which is the sharper signal: 1579 new function
    -- bodies arrived and not one of them opened a control form it then failed to region.
    -- recalib 2026-11-22 (CART-2263, bisected): rows 55182 -> 55211 in ONE step, e28da676 (CART-0379: a java record's compact
    -- constructor is a minted constructor — a function, so its body's rows appear). Intended.
    libs = { rows = 55498, opened = 7626, opaque = 103, catch = 446, ['catch:opaque'] = 49, ['cond:opaque'] = 21,
        do_statement = 21, enhanced_for_statement = 442, for_statement = 1476, if_expression = 2,
        if_statement = 3485, match_block = 2, match_expression = 2, preproc_elif = 3, preproc_else = 3,
        preproc_if = 2, preproc_ifdef = 1, switch_block_statement_group = 88,
        ['switch_block_statement_group:opaque'] = 10, switch_expression = 50, switch_rule = 162,
        synchronized_statement = 1, try_statement = 490, try_with_resources_statement = 649,
        ['try_with_resources_statement:opaque'] = 21, while_statement = 234, ['while_statement:opaque'] = 1, block = 67, ['block:opaque'] = 1 },
    mootools = { rows = 2100, opened = 513, opaque = 4, catch = 6, ['catch:opaque'] = 3,
        for_in_statement = 30, for_statement = 43, if_statement = 370, switch_case = 31,
        ['switch_case:opaque'] = 1, switch_default = 5, switch_statement = 11,
        try_statement = 9, while_statement = 8 },
    -- recalib 2026-11-18 (CART-2140), bisected: 924 -> 1483 rows / 201 -> 238 opened at 1166f44c (CART-0813, a lua
    -- inline closure is a node: its control statements are its own rows), -> 1580 / 256 at 088669e0 (CART-0926/0927,
    -- nested returned closures and bracketed-key field fns are nodes). opaque stays 0.
    nio = { rows = 1580, opened = 256, opaque = 0, elseif_statement = 21, for_statement = 50,
        if_statement = 182, while_statement = 3 },
    php = { rows = 22372, opened = 5016, opaque = 282, case_statement = 434,
        ['case_statement:opaque'] = 276, catch = 13, ['cond:opaque'] = 4,
        default_statement = 78, ['default_statement:opaque'] = 1, do_statement = 4,
        else_if_clause = 38, for_statement = 47, foreach_statement = 538,
        if_statement = 3617, ['if_statement:opaque'] = 1, switch_statement = 123,
        try_statement = 13, while_statement = 111 },
    python = { rows = 10754, opened = 2090, opaque = 0, catch = 158, elif_clause = 61,
        for_in_statement = 1, for_statement = 279, if_statement = 1441, try_statement = 144,
        while_statement = 6 },
    -- ── recalib @ CART-0363 part B, all THREE ruby corpora ──────────────────────────────
    -- ATTACHED BLOCKS (`do…end` / `{…}`) open, and CART-0397 restored the tail of every
    -- NESTED elsif chain. Both are ROWS THAT DID NOT EXIST BEFORE, so every number here
    -- rises and none falls — the review question ("did a form's opened count go DOWN, or a
    -- `<form>:opaque` count go UP?") is answered by the shape of the delta itself.
    -- rails: rows 10257->13852 (+35%), opened 2135->3609. `do_block`+`block` = 970 new
    -- control rows; the other ~500 newly opened are control statements that live INSIDE a
    -- block and so had no rows at all (if 797->977, if_modifier 952->1172, elsif 50->75).
    -- `elsif:opaque` 0->1 is the review question firing, and CHECKED: cached_counting.rb:78
    -- is a genuinely EMPTY arm (`elsif PG::ReadOnlySqlTransaction === ex` whose body is a
    -- comment), not a form that went dark.
    -- recalib @ CART-0387: a case SUBJECT and a when PATTERN are not rows (10324 -> 10257)
    -- (2026-11-04, CART-1889/0394: ruby's loop modifiers are control rows — one `while_modifier` here, +1 opened)
    rails = { rows = 13817, opened = 3593, opaque = 22, begin = 35, block = 447, case = 17,
        catch = 65, ['catch:opaque'] = 21, do_block = 506, elsif = 75, ['elsif:opaque'] = 1,
        ['if'] = 977, if_modifier = 1172, unless = 54, unless_modifier = 190, when = 47,
        ['while'] = 7, while_modifier = 1 },
    -- ★ rspec IS THE BLOCK-DENSEST CORPUS WE OWN, and it shows what the gap actually was:
    -- an RSpec suite is `describe … do` / `it … do` all the way down, and it opened SIX
    -- control structures across 123 functions. Now 33, of which 25 are the blocks.
    rspec = { rows = 328, opened = 33, opaque = 0, block = 16, do_block = 9, ['if'] = 1,
        if_modifier = 7 },
    -- recalib @ CART-0387: rows 5893->5672. A ruby `case` SUBJECT and a `when` PATTERN are
    -- not statements that execute, so they stopped being rows. `when:opaque` 0->3 is the
    -- review question firing and CHECKED: all three are genuinely EMPTY arms
    -- (`when Integer` / `when nil` with no body, a deliberate ruby no-op), not a regression.
    -- …then @ part B: rows 5672->7745 (+37%), opened 1112->2027. `block:opaque` 0->1 is
    -- CHECKED the same way — group.rb:112 is `Dir::Tmpname.create([…]) { }`, a literally
    -- empty brace block, which is exactly what an honest opaque count is FOR.
    -- (2026-11-04, CART-1889/0394: as rails — one `while_modifier`, +1 opened)
    ruby = { rows = 7735, opened = 2023, opaque = 11, begin = 40, block = 311,
        ['block:opaque'] = 1, case = 70, catch = 65, ['catch:opaque'] = 7, do_block = 309,
        elsif = 78, ['if'] = 465, if_modifier = 298, unless = 67, unless_modifier = 138,
        ['until'] = 4, when = 163, ['when:opaque'] = 3, ['while'] = 14, while_modifier = 1 },
    -- recalib 2026-11-22 (CART-2263, bisected): rows 10986 -> 11015 in ONE step, 9300970d (CART-0667: the base class sets had
    -- bash backwards) — the corpus's bash files gain case_item 20 and the rows inside them. Intended.
    rust = { rows = 11015, opened = 1283, opaque = 1, case_item = 20, case_statement = 9, for_expression = 146,
        if_expression = 685, if_statement = 1, loop_expression = 9, match_block = 190, match_expression = 190,
        while_expression = 33, ['while_expression:opaque'] = 1 },
    synjava = { rows = 312, opened = 58, opaque = 1, catch = 2, ['cond:opaque'] = 1,
        do_statement = 1, enhanced_for_statement = 3, for_statement = 9, if_statement = 31,
        switch_block_statement_group = 3, switch_expression = 2, switch_rule = 3,
        synchronized_statement = 1, try_statement = 1, try_with_resources_statement = 1,
        while_statement = 1 },
    synjs = { rows = 728, opened = 55, opaque = 1, catch = 1, ['cond:opaque'] = 1,
        do_statement = 1, for_in_statement = 3, for_statement = 13, if_statement = 21,
        switch_case = 2, switch_default = 1, switch_statement = 1, try_statement = 1,
        while_statement = 1, statement_block = 10 },
    synlua = { rows = 554, opened = 101, opaque = 19, ['cond:opaque'] = 19, do_statement = 20,
        elseif_statement = 10, for_statement = 14, if_statement = 23, repeat_statement = 19,
        while_statement = 15 },
}

return M
