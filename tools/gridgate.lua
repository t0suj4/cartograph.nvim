-- gridgate — run the COMBINATORIAL grid (tools/genmatrix.lua) past the keyless oracles.
--
--   nvim --headless -u NONE -l tools/gridgate.lua [<lang>] [--show <class>] [--out DIR]
--
-- ★ NOTHING IS PERSISTED (CART-0405). The grid is minted into a tempdir per run and the
-- generator is the only artifact. tools/bench.lua materializes a synthetic corpus ONLY WHEN
-- ITS DIRECTORY IS MISSING, so a cached corpus is authoritative and the sole guard against
-- staleness is a hand-bumped GEN_VERSION inside the path — the stale-cache shape, one layer
-- above the extractor's own. Regenerating removes the guard by removing what it guards.
-- `--out DIR` writes a copy for a HUMAN to read; no check below ever reads from it.
--
-- ★ WHICH MAKES DETERMINISM A GATE, NOT A PROPERTY. If the corpus is minted per run, a
-- non-deterministic emitter turns every pinned number into a flake — and an INDISTINGUISHABLE
-- one, because a generator wobble and a real regression produce the same delta. So step 1
-- mints it TWICE and requires the bytes to match. (The hazard is not the RNG — this grid has
-- none. It is a `pairs()` over a hash table deciding file or method ORDER.)
--
-- ★ AND A DOUBLE-MINT CANNOT SEE ACROSS PROCESSES, WHICH IS WHERE THE REST OF IT LIVES. Two
-- mints in ONE Lua state share everything a state has, so nondeterminism that is STABLE
-- WITHIN a process and varies BETWEEN them — a string-hash seed reaching a `pairs()`, an
-- environment variable, a clock — agrees with itself and passes. So the grid's sha256 is
-- PINNED alongside the census. That digest is the only check spanning runs, machines and
-- days, which is exactly the population a regenerate-every-time corpus lives in.
-- ★ It also answers a question the counts cannot: DID THE CORPUS MOVE, OR THE ANALYZER? A
-- census delta alone is ambiguous, and the "one attributable mover" discipline depends on
-- telling those apart. hash same + counts moved = the analyzer. hash moved = you edited the
-- grid, and the counts are a new baseline rather than a regression.
--
-- ── FIVE CHECKS, IN COST ORDER ──────────────────────────────────────────────────────────
--  0 IDENTITY     the grid's sha256, pinned — did the corpus change at all?
--  1 DETERMINISM  two mints, byte-identical
--  2 COVERAGE     every cell planted the node types it CLAIMS, at the exact counts it
--                 claims. "It parsed" is not "it planted the form": ctrlcensus --coverage
--                 exists because synjava held `if` and `for` and was called complete. Exact
--                 counts, not >= 1, so a SHELL `if` cannot stand in for a dropped inner one.
--  3 OPENED       every planted control row with a non-empty body must HAVE CHILD ROWS. This
--                 is the per-cell form of the rowcensus question, and it is the one that
--                 would have caught CART-0397 (a truncated elsif chain) and CART-0401 (a
--                 bare block) the day each shipped — a region with no rows, named by the
--                 coordinates that produced it.
--  4 EXPR         the expression IR's self-gate (CART-0395) over the whole grid.
--
-- ★ THE FIRST RUN IS EXPECTED TO BE RED, and that is the deliverable, not a setback. So the
-- result is a PINNED CENSUS (M.EXPECTED below), diffed like rowcensus/dfparity/exprcensus —
-- a count that ROSE is a new hole, a class that GOES is a fix. Each language's pin was reviewed
-- cell by cell before tests/gridgate_spec.lua started running it (CART-1892: until then nothing did).

local here = debug.getinfo(1, 'S').source:sub(2)
local repo = vim.fn.fnamemodify(here, ':p:h:h')
vim.opt.rtp:prepend(vim.fn.expand('~/.local/share/nvim/lazy/nvim-treesitter'))
package.path = repo .. '/lua/?.lua;' .. repo .. '/lua/?/init.lua;' .. package.path

local gm = dofile(repo .. '/tools/genmatrix.lua')
local ts = require 'cartograph.providers.treesitter'
local store = require 'cartograph.store'
local flow = require 'cartograph.flow'
local expr = require 'cartograph.expr'

-- ── args ────────────────────────────────────────────────────────────────────────────────
local lang, show, outdir = nil, nil, nil
local i = 1
while arg and arg[i] do
    local a = arg[i]
    if a == '--show' then show = arg[i + 1]; i = i + 1
    elseif a == '--out' then outdir = arg[i + 1]; i = i + 1
    elseif not a:match('^%-%-') then lang = a end
    i = i + 1
end
lang = lang or 'java'

local M = {}
local fail = 0
local function say(s) io.stdout:write(s .. '\n') end

-- ── 1. determinism ──────────────────────────────────────────────────────────────────────
-- the grid's IDENTITY: sha256 over the sorted (name, content) pairs, plus one per file so a
-- mismatch names the file rather than the corpus.
local function digest(g)
    local names = {}
    for k in pairs(g.files) do names[#names + 1] = k end
    table.sort(names)
    local per, acc = {}, {}
    for _, n in ipairs(names) do
        per[n] = vim.fn.sha256(g.files[n])
        acc[#acc + 1] = n .. '\1' .. per[n]
    end
    return vim.fn.sha256(table.concat(acc, '\2')), per, names
end

local g1 = gm.grid(lang)
local g2 = gm.grid(lang)
local HASH, PERFILE, FILENAMES = digest(g1)
do
    -- ── 0. SELFTEST: a digest that cannot fire proves nothing ────────────────────────────
    -- The house rule (tools/langaudit.lua carries the same one): an audit reports a clean
    -- zero for two reasons, and only one of them is good. So perturb ONE byte of the grid in
    -- memory and require the digest to move. Costs a hash; buys the right to believe a PASS.
    local probe = {}
    for k, v in pairs(g1.files) do probe[k] = v end
    probe[FILENAMES[1]] = probe[FILENAMES[1]] .. '\n// selftest\n'
    if digest({ files = probe }) == HASH then
        say('gridgate: the IDENTITY CHECK CANNOT FIRE — a perturbed grid hashes the same.')
        os.exit(1)
    end
end
do
    -- ── 1a. WITHIN a run: two mints must be byte-identical ──────────────────────────────
    local h2, per2, names2 = digest(g2)
    if HASH ~= h2 then
        say('gridgate: NON-DETERMINISTIC — two mints of the same grid differ IN ONE PROCESS.')
        for _, n in ipairs(FILENAMES) do
            if PERFILE[n] ~= per2[n] then say('    differs: ' .. n) end
        end
        if #FILENAMES ~= #names2 then say('    the FILE SET itself differs') end
        say('  Every pinned number below would be a flake, and a generator wobble is')
        say('  indistinguishable from a regression. Look for a pairs() deciding order.')
        os.exit(1)
    end
end

local dir = vim.fn.tempname()
gm.write(g1, dir)
if outdir then gm.write(g1, outdir); say('gridgate: copy for reading at ' .. outdir) end

say(('gridgate %s — %d cell(s), %d skipped, sha %s, into %s')
    :format(lang, #g1.cells, #g1.skipped, HASH:sub(1, 12), dir))
-- ★ A SKIPPED CELL IS REPORTED, NEVER SILENT: a combination dropped without a count reads
-- exactly like one that was covered, which is the defect this whole grid exists to remove.
if #g1.skipped > 0 then
    local by, ks = {}, {}
    for _, s in ipairs(g1.skipped) do
        local k = s.form .. ' / ' .. s.why
        if not by[k] then ks[#ks + 1] = k end
        by[k] = (by[k] or 0) + 1
    end
    -- SORTED, because the report is read by diffing it: an unordered `pairs()` here made two
    -- identical runs print their skip lines in different orders. Cosmetic, and caught within
    -- minutes of writing the comment above warning about exactly this.
    table.sort(ks)
    for _, k in ipairs(ks) do say(('  SKIPPED %3d  %s'):format(by[k], k)) end
end

-- ── 2. coverage: did each cell plant what it claims? ────────────────────────────────────
local src = table.concat(vim.fn.readfile(dir .. '/' .. g1.file), '\n')
local okp, parser = pcall(vim.treesitter.get_string_parser, src, lang)
if not (okp and parser) then say('gridgate: NO PARSER for ' .. lang); os.exit(2) end
local root = parser:parse()[1]:root()
-- ★ COVERAGE READS THE TREE THE EXTRACTOR READS. A spec's `src_repair` (cpp: a macro in a class head, TSGAP-0007)
-- re-parses a file its grammar demonstrably misread, with the extractor's own bound; counting the RAW tree would
-- score every macro-headed cell against the wreck. The raw tree is kept: its boxes are the grammar's own number.
local rawroot, rawsrc = root, src
local rep = (ts.spec[lang] or {}).src_repair
if rep then
    for _ = 1, 4 do
        local fixed = rep(root, src)
        if not fixed then break end
        local okr, p2 = pcall(vim.treesitter.get_string_parser, fixed, lang)
        local t2 = okr and p2:parse()[1]
        if not t2 then break end
        src, parser, root = fixed, p2, t2:root()
    end
end

-- method name -> node, so a cell is checked against ITS OWN subtree. A grid whose method node has no `name` field
-- (cpp's function_definition) hands its own locator, which also reports the method's BOX (its class chain).
local function locate(r, text)
    if g1.locate then return g1.locate(r, text) end
    local out = {}
    local function findm(n)
        if n:type() == (g1.method_node or 'method_declaration') then
            local nm = n:field('name')[1]
            if nm then out[vim.treesitter.get_node_text(nm, text)] = { node = n } end
        end
        for c in n:iter_children() do if c:named() then findm(c) end end
    end
    findm(r)
    return out
end
local mnode = locate(root, src)
local rawm = rep and g1.locate and locate(rawroot, rawsrc) or nil

local cats = { cells = #g1.cells, skipped = #g1.skipped }
local inst = {}
local function record(class, s)
    cats[class] = (cats[class] or 0) + 1
    local L = inst[class]; if not L then L = {}; inst[class] = L end
    L[#L + 1] = s
end

for _, c in ipairs(g1.cells) do
    local hit = mnode[c.m]
    local n = hit and hit.node
    -- ★ THE BOX: a method found under the wrong class chain is a wrecked container (TSGAP-0007 — the class
    -- dissolves and its methods re-emerge free). Repaired tree: must match. Raw tree: the grammar's own gap,
    -- pinned as evidence — if tree-sitter-cpp ever parses these heads, `grammar:wreck` goes GONE.
    if c.box and hit and hit.box ~= c.box then
        record('coverage:box', ('%s box %s, wanted %s'):format(c.m, tostring(hit.box), c.box))
    end
    if c.box and rawm then
        local r = rawm[c.m]
        if not r or r.box ~= c.box then record('grammar:wreck:' .. c.head, c.m) end
    end
    if not n then
        record('coverage:no-method', c.m)
    else
        local hist = {}
        local function count(x)
            hist[x:type()] = (hist[x:type()] or 0) + 1
            for y in x:iter_children() do if y:named() then count(y) end end
        end
        count(n)
        for t, want in pairs(c.want) do
            local got = hist[t] or 0
            if got ~= want then
                record('coverage:' .. t, ('%s wanted %d got %d'):format(c.m, want, got))
            end
        end
    end
end

-- ── 3+4. the ROW model and the expression IR, over the extracted grid ───────────────────
-- flow's OWN answer to "what is control in this language", never a copy: the same lesson
-- ctrlcensus records — an audit holding its own idea of the answer audits itself.
local JCLS = flow.classes(ts.spec[lang] or {})
local CTRLSET, CLAUSESET, CLAUSEMAP = JCLS.ctrl, JCLS.clause, JCLS.clausemap
store.ingest(ts.extract(dir))
local bym = {}
for _, nd in ipairs(store.data.nodes) do
    if nd.kind == 'function' or nd.kind == 'method' then bym[nd.name or ''] = nd end
end

for _, c in ipairs(g1.cells) do
    -- java methods are CLASS-QUALIFIED in the node name (`Grid::c_ifs_top_one_ch1`)
    local Q = g1.qualify or 'Grid::'
    -- ★ A STRICT GRID NAMES EACH CELL'S NODE EXACTLY. The bare-name fallback below is what a TSGAP-0007 wreck
    -- produces (the class gone, its methods FREE functions under bare names), so for cpp it would go green on
    -- the very failure the head axis plants: each cell carries its node name and kind, and nothing else answers.
    local nd
    if g1.strict then nd = bym[c.node]
    else nd = bym[c.m] or bym[Q .. c.m] end
    if not nd then record('rows:no-node', c.m) end
    if nd then
        -- ★ A CELL'S ROWS CAN LIVE IN MORE THAN ONE NODE, and assuming otherwise would
        -- have shown the CART-0406 fix as NO CHANGE AT ALL. A java lambda now MINTS its own
        -- node — that IS the fix — so an `inlambda` cell's control rows sit under the
        -- BINDING's name, not the method's. The emitter names that binding after the cell
        -- exactly so this lookup can find it; a shared name would collide 112 cells into one
        -- node and the grid would go green on the collision rather than on the fix.
        -- ★ AND THE SETS STAY SEPARATE. `parent` is an INDEX INTO ITS OWN ROW ARRAY, so
        -- concatenating two nodes' rows silently re-points every parent link — measured, it
        -- turned 112 honest `norow` into 203 fabricated `opaque`, a bigger number that looked
        -- like a worse bug. Two sets, checked independently, summed at the end.
        local SETS = { (flow.record(nd) or {}).stmts or {} }
        local sub = bym[c.lam or (Q .. 'lam_' .. c.m)]
        if sub then SETS[#SETS + 1] = (flow.record(sub) or {}).stmts or {} end
        local nrows = 0
        for _, s in ipairs(SETS) do nrows = nrows + #s end
      for _, S in ipairs(SETS) do
        local haskid = {}
        for _, s in ipairs(S) do if s.parent and s.parent > 0 then haskid[s.parent] = true end end
        -- ★ EVERY CONTROL ROW WITH A NON-EMPTY BODY MUST HAVE CHILDREN. A control row with
        -- none is either an honestly empty body or a form that failed to open, and the CELL
        -- knows which — `body == 'empty'` is the only legitimate case.
        for k, s in ipairs(S) do
            -- ★ A `cond` ROW IS A LEAF BY DESIGN, not a form that failed to open: a POST
            -- loop (do-while) strips its condition off the head and re-emits it AFTER the
            -- body, so the ordering is right for a var def'd in the body and read in the
            -- test. Same for a bare `label` marker. Measured before this exclusion: all 16
            -- `dowhile` cells reported opaque, which is the check being wrong rather than
            -- flow — and worth the two lines, because an oracle that cries wolf on a whole
            -- axis is how a real hole on that axis gets waved through.
            local leaf = s.kind == 'cond' or s.kind == 'label'
            if s.kind and s.kind ~= 'stmt' and not leaf and not haskid[k]
                and c.body ~= 'empty' then
                record('opaque:' .. (s.t or s.kind), ('%s L%d'):format(c.m, s.l))
            end
        end
      end
        if nrows == 0 then record('rows:empty', c.m) end
        -- ★ THE STRONGEST CHECK: PLANTED, BUT IS THERE A ROW? The coverage pass proved the
        -- node type exists in the tree; this asks whether flow made a row for it. A form with
        -- no row is invisible to every consumer at once — no CFG, no def/use, no lint — and
        -- it is the exact condition CART-0363 spent a week removing from five languages.
        -- ★ AND `underrow` IS THE CHAIN DETECTOR. CART-0397 (ruby's elsif truncated after
        -- link 1) would have shown here as want=3 rows=1: not "the form is missing" but "the
        -- form is there and SOME OF IT went dark", which no aggregate count can express.
        for t, want in pairs(c.want) do
            -- ★ A CLAUSE'S ROLE DECIDES HOW ITS ROW IS KEYED, AND SOME ROLES HAVE NO ROW AT
            -- ALL. flow.clause gives a CASE arm `kind='case'` AND `t`, an elseif `kind=t`, a
            -- CATCH `kind='catch'` and NO `t` — and for 'else'/'finally' it emits NO ROW,
            -- regioning the statements under the parent with a `pol` instead. So ruby's
            -- `ensure` is not a missing row, it is a role that never had one.
            -- MEASURED before this distinction: the ruby grid's first run reported
            -- norow:rescue=124 and norow:ensure=72 — 196 findings, every one of them THE
            -- CHECK rather than flow. Second time this grid has cried wolf across a whole
            -- axis (the `cond` leaf was the first), and the reason to keep chasing them down
            -- is that a noisy oracle is how a real hole on that axis gets waved through.
            local role = CLAUSEMAP and CLAUSEMAP[t]
            local norow_by_design = role == 'else' or role == 'finally'
            if (CTRLSET[t] or CLAUSESET[t]) and not norow_by_design then
                local n2 = 0
                for _, SS in ipairs(SETS) do
                for _, s in ipairs(SS) do
                    -- key by the row's OWN spelling: `t` where flow set one, else the `kind`
                    -- the clause role produced
                    if s.t == t or (role == 'catch' and s.kind == 'catch')
                        or (t == 'catch_clause' and s.kind == 'catch') then
                        n2 = n2 + 1
                    end
                end
                end
                if n2 == 0 then record('norow:' .. t, ('%s wanted %d'):format(c.m, want))
                elseif n2 < want then
                    record('underrow:' .. t, ('%s wanted %d got %d'):format(c.m, want, n2))
                end
            end
        end
        local oke, got = pcall(expr.of, store, nd.id)
        if oke and got and got.fl then
            for _, d in ipairs(expr.gate(got.fl, got.lang)) do
                local row = (got.fl.stmts or {})[d.row] or {}
                record('expr:' .. tostring(row.t or row.kind or '?'),
                    ('%s L%d missing={%s} extra={%s}'):format(c.m, d.line,
                        table.concat(d.missing, ','), table.concat(d.extra, ',')))
            end
        end
    end
end

-- ── report ──────────────────────────────────────────────────────────────────────────────
local ord = {}
for k, v in pairs(cats) do
    if k ~= 'cells' and k ~= 'skipped' then ord[#ord + 1] = { k = k, v = v } end
end
table.sort(ord, function (a, b)
    if a.v ~= b.v then return a.v > b.v end
    return a.k < b.k
end)
local parts = { ('cells=%d skipped=%d'):format(cats.cells, cats.skipped) }
for _, e in ipairs(ord) do parts[#parts + 1] = e.k .. '=' .. e.v end
say('  census: ' .. table.concat(parts, ' '))

if show then
    local L = inst[show]
    say(('%s: %d instance(s)'):format(show, L and #L or 0))
    for j = 1, math.min(#(L or {}), 40) do say('    ' .. L[j]) end
end

-- ★ PINNED, NOT ZERO. The grid's job is to make holes VISIBLE; a hole is not a reason to
-- keep the number hidden. Same discipline as rowcensus/dfparity/exprcensus.EXPECTED.
M.EXPECTED = {
    -- Calibrated on arrival, 2026-08-12, after reviewing every class the first run produced.
    -- ★ THE FIRST RUN PAID FOR THE GRID IMMEDIATELY, and in the way only a grid can:
    --   expr:if_statement 36  — EVERY `c_ifs_*_ch2` and `_ch3` cell, and NO `_ch1` cell.
    --     That pattern NAMES THE AXIS — if x CHAIN-LENGTH — without anyone guessing it. Java
    --     spells `else if` as a NESTED if_statement, which is neither a BODY nor a CLAUSE, so
    --     the outer head's expression IR swallowed the whole chain's bodies. FIXED in
    --     expr.lua (a nested control statement is its own row, so it is not this head's
    --     expression). The per-form bestiary HAS an `else if` — with exactly one link, so it
    --     never could have shown this.
    --   opaque: 16  — every `dowhile` cell, and it was THE CHECK that was wrong: a POST
    --     loop's re-emitted `cond` row is a leaf by design. Fixed above. Worth the two lines:
    --     an oracle that cries wolf across a whole axis is how a real hole on that axis gets
    --     waved through.
    -- WHAT REMAINS IS ONE KNOWN, TICKETED CLASS — CART-0400, the try-with-resources binder,
    -- declined on purpose in CART-0395 because its `resources` child holds the initializers
    -- too. Pinned rather than zeroed, for exactly the reason exprcensus is: an open class is
    -- not a reason to keep the number invisible.
    -- COVERAGE IS CLEAN: 0 cells failed to plant the node types they claim, at the exact
    -- counts they claim — so the numbers below are about the analyzer, not the emitter.
    --
    -- ── AXES WIDENED (same session): 280 -> 546 cells, and BOTH new axes fired ──────────
    -- BODY += `unbraced` (`if (c) stmt;` with no block) and SHELL += inelse / indo /
    -- inlambda. Two findings, each isolated to ONE product of two axes by its coordinates:
    --   norow:* = 112, and EVERY instance is the `inlambda` shell (CART-0406). A java lambda
    --     body has NO ROWS, IN NO NODE: flow stops at `lambda_expression` on the documented
    --     promise that "a node is MINTED to hold the rows", and for java nothing mints one.
    --     An anonymous class DOES get a node; a lambda does not. `norow` is a check no
    --     aggregate can express — a census counts rows that exist.
    --   expr:do_statement = 6, and every instance is `dowhile` x `unbraced` (CART-0407) —
    --     the POST-loop's deliberately blank head expr meeting a body du does not stop at.
    -- ★ AND ONE THING THE ORACLES CANNOT SEE, recorded here because a limit found late reads
    -- as an excuse: an UNBRACED body is over-collected onto the head by BOTH du and the IR,
    -- so the self-gate is silent on it. AGREEMENT IS NOT CORRECTNESS — a two-implementation
    -- oracle only finds the bugs the two implementations do not share.
    -- ★ JAVA IS CLEAN. Every class the grid ever reported on it has been closed:
    --   expr:if_statement 36  -> the else-if chain (CART-0405), fixed at first run
    --   norow:* 112           -> a java LAMBDA had no node (CART-0406)
    --   expr:try_with_resources_statement 30 -> flow blanks a TRY head's def/use and the
    --       harvest did not know (CART-0400) — and the head kept its `rmw`, so blanking
    --       def/use removed exactly the names the blanking meant to remove and no more
    --   expr:do_statement 6   -> the SAME rmw bug on a POST loop (CART-0407)
    -- A ZERO FROM A CHECK THAT HAS FIRED FIVE TIMES IS WORTH SOMETHING. The identity
    -- selftest below is what keeps it worth something when the count stops moving.
    java = { hash = '532943eb84e361a3de536ffea543ea7d501c02551a28e349eea47f00854da353',
        cells = 546, skipped = 119 },
    -- ★ RUBY IS THE SECOND LANGUAGE, and it exists to prove the DESIGN generalises rather
    -- than the java emitter. It plants two cells that open tickets NAME but nobody had ever
    -- emitted: MODIFIER x LOOP (CART-0394) and `for x in xs` (CART-0393).
    -- The 12 below ARE CART-0394's cell, with a mechanism the ticket did not have: a loop
    -- modifier is in NEITHER side's model, so du walks the whole statement (condition AND
    -- body) while the expression harvest takes the CONDITION ALONE via its
    -- `node:field('condition')` fallback for un-modelled control heads. Two different
    -- guesses about the same node, and `missing={acc,step}` is the gap between them. Fixing
    -- CART-0394 — putting the loop modifiers in ruby's ctrl — settles both sides at once.
    -- `for x in xs` (CART-0393) is planted and currently AGREES: du and the IR both read `x`
    -- as a use, so the self-gate is silent on it. AGREEMENT IS NOT CORRECTNESS.
    -- ★ RE-PINNED 2026-11-04 (CART-0405 / CART-0394 / CART-1889): THE GRID IS CLEAN. The 72 SKIPPED cells were
    -- not illegal — a modifier takes one statement, and that statement may be a `begin … end` holding any body
    -- (for while/until: ruby's post-test loop). Emitted, they fired norow:begin 30 — the whole form was one opaque
    -- row (CART-1889). The loop modifiers went into ruby's ctrl + preloop, for_init stopped taking a body that
    -- precedes the condition as the loop's init, and all four modifiers are HEADFIELD 'condition'. That also closed
    -- the 12 above (CART-0394's cell). And `for x in xs` no longer AGREES wrongly: CART-0377 made x a def.
    ruby = { hash = '16ce80058d0c1aa03bb14eec7946819d674980c41ae4d6c1c15a3b340b215139',
        cells = 456, skipped = 0 },
    -- ★ CPP IS THE THIRD LANGUAGE, AND THE FIRST WITH A HEAD AXIS (CART-1892): every cell is minted in 9 containers —
    -- free / plain class / out-of-line / `class MACRO Foo` with and without a base / `MACRO class Foo` with and without
    -- a base / inner class / namespace — so the TSGAP-0007 repair (CART-0439), expr's re-parse of it (CART-0404) and
    -- the macro-before-class repair (CART-1891) each have cells. Calibrated 2026-11-27 on its first mint; every class
    -- below was opened by --show and attributed:
    --   grammar:wreck:* 441 x4 — THE GRAMMAR'S OWN GAP, by design: on the RAW tree every macro-headed cell sits outside
    --     its class (TSGAP-0007). Evidence, not a defect of ours — if tree-sitter-cpp ever parses these heads, they go GONE.
    --   (first mint: rows:no-node 441 + coverage:no-method 221 + coverage:box 220 — ALL of `preb` (`GRID_OBJECT class
    --     GridQ : public GridBase {`): the CART-1891 repair missed it, because error recovery flips the wreck's shape on
    --     the BASE NAME'S BYTE LENGTH (6+ chars: `class` lands inside the ERROR). FIXED by CART-2357 the same day: the
    --     classes went GONE and `preb`'s inlambda cells joined the norow below, 664 -> 747.)
    --   (norow:* 747 — every `inlambda` cell in all 9 heads: a cpp lambda body had no rows in any node, java's
    --     CART-0406 hole in C++. FIXED by CART-2358: a lambda bound to a name, or passed as an argument, mints a node —
    --     bare `lam_<cell>` in every head, a lambda being no member — and all 747 went GONE. The `lambda` FORM's
    --     bindings are named after the cell since, `fl<k>_<cell>`, so no two cells' lambdas share a name.)
    -- WHAT REMAINS IS THE GRAMMAR'S OWN GAP ALONE: every analyzer class on the cpp grid is zero.
    -- ★ 9 -> 11 HEADS (CART-2362): `GRID_OBJECT template <class D>` / `class GridT : public GridBase {` (a macro before
    -- `template`) and `template <>` / `class GRID_POINTER GridS<int> : …` (a macro before a SPECIALIZATION's name) —
    -- v8's ordered-hash-table.h and tagged.h shapes, which no repair reached. Raw, each wrecks all 441 cells
    -- (grammar:wreck:tmpl / :spec); repaired, every analyzer class stays zero. 3969 -> 4851 cells, 441 -> 539 skipped.
    --   expr / opaque / underrow: 0. Every in-class cell opens its own `public:` section and every class head holds a
    --     friend declaration and a data member — what a re-parse WITHOUT the repair runs flow over (CART-0404's 360
    --     `friend` rows); removing expr's repair loop fires expr:declaration 6 — the first cell of each repaired
    --     macro head (exp, expb, pre), where flow runs over the class body and reads `friend GridFriend` as a use.
    -- NOT COVERED: a `.h` beside the `.cc` (a lone `.h` parses as C, cache v134) — one `.cc` holds the whole grid.
    cpp = { hash = '286eb582b46c87660a4d28e6d80e2e3f12e28a7c6f89b8fd40057efb3ea23eee',
        cells = 4851, skipped = 539,
        ['grammar:wreck:exp'] = 441, ['grammar:wreck:expb'] = 441,
        ['grammar:wreck:pre'] = 441, ['grammar:wreck:preb'] = 441,
        ['grammar:wreck:tmpl'] = 441, ['grammar:wreck:spec'] = 441 },
}
local pin = M.EXPECTED[lang]
if not pin then
    say('  NOT CALIBRATED: review the census above, then pin M.EXPECTED[' .. lang .. ']')
    say('       hash = ' .. HASH)
    os.exit(0)
end
-- ★ THE HASH ANSWERS A QUESTION THE COUNTS CANNOT: DID THE CORPUS MOVE, OR THE ANALYZER?
-- A census delta alone is ambiguous — an emitter edit and a flow/expr regression produce the
-- same shape of red, and the whole "one attributable mover" discipline depends on telling
-- them apart. The hash separates them: hash SAME + counts moved = the analyzer changed;
-- hash MOVED = you edited the grid, and the counts are a new baseline, not a regression.
-- ★ AND IT COVERS THE BLIND SPOT IN THE DOUBLE-MINT ABOVE. Two mints in ONE process share a
-- Lua state, so any nondeterminism that is STABLE WITHIN a process and varies ACROSS them —
-- a string-hash seed reaching a `pairs()`, an env var, a clock — agrees with itself and
-- passes. A pinned digest is the only check that spans runs, machines and days, which is
-- exactly the population a regenerate-every-time corpus lives in.
-- IT ADDS NO CEREMONY: an intentional grid edit already forces a census re-pin. This just
-- fails EARLIER and says which file, instead of leaving you to infer it from moved counts.
if pin.hash and pin.hash ~= HASH then
    say(('    hash %s→%s  — THE GRID ITSELF CHANGED, so every count below is a new baseline')
        :format(pin.hash:sub(1, 12), HASH:sub(1, 12)))
    for _, n in ipairs(FILENAMES) do say(('        %s  %s'):format(PERFILE[n]:sub(1, 12), n)) end
    fail = fail + 1
end
for k, v in pairs(cats) do
    if pin[k] ~= v then
        say(('    %s %s→%d'):format(k, pin[k] == nil and '(new)' or pin[k], v)); fail = fail + 1
    end
end
for k, v in pairs(pin) do
    if k ~= 'hash' and cats[k] == nil then
        say(('    %s %d→0 (GONE)'):format(k, v)); fail = fail + 1
    end
end
say(fail == 0 and 'GRIDGATE: PASS' or ('GRIDGATE: FAIL (' .. fail .. ' delta)'))
os.exit(fail == 0 and 0 or 1)
