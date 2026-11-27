-- The MATRIX runner: corpus × invariant, one command, one grid.
--
--   nvim --headless -u NONE -l tools/matrix.lua [<corpus>...] [--quick]
--        [--cols a,b,c] [--save] [--jobs N] [--mem-mb M] [--cap-mb M] [--timeout S]
--        [--file <lua-pattern>] [--no-retry]
--
-- ★★ MEMORY: --mem-mb IS AN ADMISSION BUDGET, --cap-mb IS THE LIMIT (CART-2151). --mem-mb only decides which rows
--   may START together (the in-flight sum of their budget_mb weights); a row bigger than it still runs, alone, and
--   nothing watches its RSS — v8 reached 4.8 GB under `--mem-mb 3000`. --cap-mb M runs EVERY row in its own cgroup
--   scope (`systemd-run --user --scope -p MemoryMax=M M -p MemorySwapMax=0 -p OOMPolicy=kill`): the kernel kills
--   the row AND everything it spawned (the `par` child, its workers) at M MiB, and the grid says CAPPED, not DIED —
--   a cap kill is deterministic, so it is never retried. --mem-mb M alone implies --cap-mb M (it is what everyone
--   passing it meant); --cap-mb 0 turns the cap off. No systemd user manager → the sweep REFUSES (exit 2) rather
--   than run uncapped under a flag that says capped. The cap is PER ROW: with --jobs N the sum can reach N x M.
-- ★ A ROW DIES WITH ITS PARENT: every row and `par` child sets PR_SET_PDEATHSIG, so a TERM / KILL / OOM of the
--   process above it kills it instead of orphaning it (the v8 row kept growing after its sweep was TERMed).
--
-- Every "these two computations must agree" claim the repo makes, swept
-- across the corpus registry in ONE run — the push-time sweep that used to
-- be 21 hand-fed gate/dfgate invocations. The economics: the expensive step
-- per corpus is the EXTRACT; every invariant column below is a cheap read
-- over that one extraction (only `par` pays for a second, parallel one). So
-- a full row costs about what `gate <corpus>` alone used to.
--
-- Columns (each an independent oracle; a red cell = a bug on ONE side):
--   counts  census refs/nodes == corpora.lua expected (the drift tripwire)
--   valid   validate.check — the closed schema as an executable registry
--   mem     inline peak RSS within the corpus budget (2x-regression tripwire) — judged LAST over the whole
--           row: extraction against budget_mb, a later phase over it REFUSED by name (CART-0425)
--   dfpar   coarse(flow)==df census + flow CFG invariants (tools/dfparity);
--           gated where EXPECTED is calibrated, reported (~) elsewhere —
--           this widens dfgate's 11-corpus coverage to the whole registry
--   fold    flow.fold round-trip: sampled per-fn row/param signatures are
--           bit-identical through the columnar fold; fold is idempotent
--   silent  the uniform-honesty invariant: silent-local gap == 0 (the
--           silent-drop lint swept per corpus, not just on self)
--   cache   cold==warm: cache.save → cache.load (redirected to a scratch
--           dir) reproduces the graph per-item (msgpack/shard fidelity)
--   dfshape the DF DISTRIBUTION (functions, statements, one-statement functions, histogram) vs the one the
--           baseline recorded at --save: a derived projection struct cannot see; reported (~), never gated
--   struct  per-item graphdiff vs the saved baseline snapshot (gate.lua's
--           diff half; --save re-baselines exactly like gate --save)
--   par     inline==parallel: a second, worker-pipeline extraction diffs
--           empty against the inline one (the previously UNSWEPT oracle —
--           gate --parallel existed but nothing ran it systematically)
--
-- Cell states: OK · FAIL · ~ (ran, report-only/uncalibrated) · -- (n/a)
--   · SAVED (--save) · NOBASE (no baseline yet). Row states: SKIP (pinned
--   corpus moved/dirty — mirror of gate's exit-2) · ERR (row crashed) · DIED (the row never finished: killed
--   by a signal, past its deadline, or never collected — no verdict about the code at all, CART-0408) · CAPPED
--   (the --cap-mb cgroup OOM-killed it: a DIED with its cause witnessed, never retried — CART-2151).
-- Exit: 1 any FAIL/ERR · 3 no FAIL but a row DIED (INCONCLUSIVE) · 2 clean but SKIP/NOBASE present · 0 all green.
-- ★ A ROW KILLED BY A SIGNAL WE DID NOT SEND IS RUN ONCE MORE, AND THE GRID SAYS SO (CART-0408): a row shot by the
--   OOM killer under contention read `MATRIX: FAIL`, and the learned answer to a flaky FAIL is to re-run the sweep —
--   which is how a real red gets waved through. The retry is the tool's, it is printed, and a row that died twice is
--   DIED, never FAIL. --no-retry turns it off.
--
-- Each corpus runs in a FRESH child process (this file re-invoked with
-- --row) — the same isolation discipline as one gate.lua run per corpus:
-- no cross-corpus module state, and a per-row crash costs one row, not
-- the sweep. The child prints one '@@MATRIX <json>' line; everything the
-- orchestrator renders comes from that. Rows run in a BOUNDED PARALLEL POOL
-- (--jobs N, default 4): the sweep wall drops from Σ to ≈ Σ/JOBS + longest,
-- making the full external sweep (v8 included) runnable in one command. The
-- bound is for MEMORY — scale extracts peak multiple GB, so ≈JOBS run at once.

local SELF = debug.getinfo(1, 'S').source:sub(2)
local here = SELF:match('^(.*)/matrix%.lua$')
local PV = dofile(here .. '/pinverdict.lua') -- a pin's movement as a verdict (CART-0446)

-- headless print() writes to STDERR; the row protocol and the grid must ride
-- stdout (vim.system captures them per stream), so write it explicitly
local function say(s) io.stdout:write(s .. '\n') end

local COLS = { 'counts', 'valid', 'mem', 'rows', 'expr', 'dfpar', 'fold', 'silent',
    'cache', 'key', 'struct', 'dfshape', 'par', 'xlang' }
-- the minutes-tier corpora (scale extracts); everything else is seconds
local HEAVY = { server = true, v8 = true, sylius = true, ghost = true,
    blesh = true, gforth = true, openfirmware = true, bwipp = true,
    zig = true, odin = true }

-- ── args ────────────────────────────────────────────────────────────────
local names, opts = {}, { save = false, row = false, quick = false, cols = nil }
do
    local i = 1
    while i <= #(arg or {}) do
        local a = arg[i]
        if a == '--row' then opts.row = true
        elseif a == '--save' then opts.save = true
        elseif a == '--no-retry' then opts.noretry = true
        elseif a == '--quick' then opts.quick = true
        elseif a == '--weights' then opts.weights = true
        elseif a == '--jobs' then
            i = i + 1
            opts.jobs = tonumber(arg[i])
        elseif a == '--mem-mb' then
            i = i + 1
            opts.mem_mb = tonumber(arg[i])
        elseif a == '--cap-mb' then
            i = i + 1
            opts.cap_mb = tonumber(arg[i])
        elseif a == '--parent' then
            i = i + 1
            opts.parent = tonumber(arg[i])
        elseif a == '--timeout' then
            i = i + 1
            opts.timeout = tonumber(arg[i])
        elseif a == '--par-dump' then
            i = i + 1
            opts.pardump = arg[i]
        elseif a == '--file' then
            i = i + 1
            opts.file = arg[i]
        elseif a == '--cols' then
            i = i + 1
            opts.cols = {}
            for c in (arg[i] or ''):gmatch('[^,]+') do opts.cols[c] = true end
        else
            names[#names + 1] = a
        end
        i = i + 1
    end
end
-- ── A CHILD DIES WITH ITS PARENT (CART-2151) ─────────────────────────────────────────────────
--
-- A TERM to the sweep left its v8 row running, orphaned, RSS still climbing, until it was killed by PID. A signal
-- handler in the parent cannot fix that (a SIGKILL or an OOM kill runs no handler), and a timer in the child cannot
-- either (the extract is one synchronous Lua run, no event loop turns). The kernel can: PR_SET_PDEATHSIG delivers
-- SIGKILL to this process when the one that spawned it exits, however it exits. --parent closes the race where the
-- parent died before the prctl: then the parent pid we were handed is no longer our parent, and we leave at once.
if opts.row or opts.pardump then
    pcall(function ()
        local ffi = require('ffi')
        if ffi.os ~= 'Linux' then return end
        pcall(ffi.cdef, 'int prctl(int option, unsigned long a2, unsigned long a3, unsigned long a4, unsigned long a5);')
        ffi.C.prctl(1 --[[PR_SET_PDEATHSIG]], 9 --[[SIGKILL]], 0, 0, 0)
    end)
    if opts.parent and vim.uv.os_getppid() ~= opts.parent then os.exit(1) end
end

-- ── --file: SCOPE EVERY COLUMN AT ONCE (CART-0429) ────────────────────────────────────
--
-- ★ WHY IT LIVES HERE AND NOT IN THE CENSUS TOOLS. I filed this as "--file on rowcensus /
-- ctrlcensus / dfparity" and the premise was wrong: rowcensus and dfparity have NO CLI at
-- all — they are libraries matrix drives — and ctrlcensus is a standalone script with its
-- own extraction whose `--files N` is a CAP, not a filter. THE TOOL THAT OWNS THEIR EXTRACT
-- IS THIS ONE, so one flag here scopes every column instead of four flags scoping one each.
--
-- ★★ AND A SCOPED ROW IS NOT A GATE. Every baseline in this file is a CORPUS-WIDE claim:
-- `expected` refs/nodes, `budget_mb`, the rows/expr/dfpar EXPECTED pins, the saved struct
-- baseline. Comparing a two-file extract against any of them produces a red cell that means
-- nothing, which is worse than no cell — so:
--   REPORTED, NOT GATED (`~`): rows, expr, dfpar — the census still PRINTS, which is the
--     whole point of a scoped run, it just stops pretending to be a verdict. `~` already
--     means exactly this here ("ran, census not yet calibrated").
--   NOT APPLICABLE (`--`): counts, mem, key, struct — nothing meaningful survives scoping,
--     and `par` because bench.extract_parallel would re-extract the WHOLE corpus and
--     compare it against a subset, i.e. a guaranteed false FAIL.
--   STILL GATED: valid, fold, silent, cache — INTRINSIC checks. Referential integrity,
--     fold round-trip, silent-local and cold==warm are properties of whatever graph they
--     are handed, so a subset is a perfectly good subject for them.
local SCOPE_UNGATED = { rows = true, expr = true, dfpar = true, xlang = true }
local SCOPE_NA = { counts = true, mem = true, key = true, struct = true, dfshape = true, par = true }
local SCOPE_NOTE = { 'SCOPED (--file): a corpus-wide baseline cannot judge a subset' }

-- `--file` also SKIPS the not-applicable columns rather than merely refusing their verdict:
-- `par` would otherwise re-extract the WHOLE corpus to compare against a subset, paying the
-- most expensive column in the file for a cell that cannot mean anything.
local function wanted(col)
    if opts.file and SCOPE_NA[col] then return false end
    return not opts.cols or opts.cols[col]
end

-- ── row mode: one corpus, all columns, one JSON line ────────────────────

-- the canonical row/param signature — exactly the fields flow.fold stores,
-- readable off both a raw record row and a folded row_view: byte-equality
-- of these strings IS the round-trip contract (mirrors flow_spec's check)
local function fnsig(rec)
    if not rec then return '' end
    local parts = { table.concat(rec.params or {}, ',') }
    for _, s in ipairs(rec.stmts or {}) do
        parts[#parts + 1] = table.concat({
            s.l or 0, s.c or 0, s.parent or 0, s.kind or '', s.pol or '',
            s.t or '', s.regime or '', tostring(s.const), tostring(s.suspend),
            s.label or '', table.concat(s.def or {}, ','),
            table.concat(s.use or {}, ',') }, '|')
    end
    return table.concat(parts, '\n')
end

-- --par-dump <path>: the PRISTINE-process half of the `par` column — run ONLY
-- the parallel pipeline and dump its slim projection. Isolation is the point:
-- running parallel inside the row process (after its inline extract) was
-- observed to change which edges resolve — allocation history shifts a
-- pairs()-order-dependent choice somewhere in resolution. The claim gated
-- here is "a fresh parallel run == a fresh inline run", each in its own
-- process, exactly how gate.lua --parallel measures it.
if opts.pardump then
    local bench = dofile(here .. '/bench.lua')
    local snapshot = dofile(here .. '/snapshot.lua')
    local okp, pdata = pcall(function ()
        return (bench.extract_parallel(names[1]))
    end)
    if okp then
        local fd = assert(io.open(opts.pardump, 'wb'))
        fd:write(vim.mpack.encode(snapshot.slim(pdata)))
        fd:close()
        say('@@PAR OK')
    else
        say('@@PAR ERR ' .. tostring(pdata):gsub('\n', ' '))
    end
    os.exit(0)
end

local function run_row(name)
    local bench = dofile(here .. '/bench.lua')
    local snapshot = dofile(here .. '/snapshot.lua')
    bench.bootstrap()
    local gd = require 'cartograph.graphdiff'

    local corpus = bench.corpus(name)
    local now = corpus.git and corpus.git.rev
    -- corpus identity BEFORE the extract (mirror gate.lua): a moved/dirty
    -- pinned checkout answers no question — any diff would be corpus drift
    if corpus.rev then
        if not bench.same_rev(corpus.rev, now) then
            return { corpus = name, skip = ('pinned @ %s but checkout @ %s')
                :format(corpus.rev, now or '?') }
        end
        if corpus.git.dirty then
            return { corpus = name, skip = ('checkout @ %s has uncommitted'
                .. ' changes'):format(now) }
        end
    end

    local cells = {}
    local hwm = {} -- { column, VmHWM when it reported }: which phase raised the row's peak (CART-0425)
    local parse -- the expr column's parse-cache reuse (see the `expr` column below)
    -- ★ ONE CHOKEPOINT FOR THE SCOPED VERDICT. Every column reports through `cell`, so the
    -- downgrade lives here rather than in eight column bodies — there is no way to add a
    -- ninth baseline-comparing column that forgets to honour `--file`, because it cannot
    -- report without passing through this function. The DETAIL is kept: a `~` row still
    -- prints its census, which is the entire point of scoping.
    -- ★ AND EVERY VERDICT STATES ITS POPULATION (CART-1927): `pop` = { n = how much the oracle LOOKED AT, unit }. A
    -- verdict over nothing is SILENT, and a green cell reads exactly like a passing one — the collector after the grid
    -- renders ORACLE x CORPUS from these, and a verdict that states none is itself a finding
    local function cell(col, s, d, pop)
        if opts.file and SCOPE_UNGATED[col] and (s == 'OK' or s == 'FAIL') then s = '~' end
        cells[col] = { s = s, d = d, p = pop }
        if col ~= 'mem' then hwm[#hwm + 1] = { col, bench.peak_now() } end
    end
    if opts.file then
        for col in pairs(SCOPE_NA) do
            if not opts.cols or opts.cols[col] then cells[col] = { s = '--', d = SCOPE_NOTE } end
        end
    end

    -- ★ THE MATRIX IS A GATE, SO IT IS EXPLICITLY COLD (CART-0429). bench honours
    -- $CARTOGRAPH_BENCH_WARM so a dev loop can reuse a cache; a sweep that produces
    -- PASS/FAIL must never inherit that from the environment. ★ AND THE `cache` COLUMN
    -- BELOW WOULD GO CIRCULAR IF IT DID — it exists to prove warm == cold, which it cannot
    -- do while reading the warm graph as its own baseline.
    local xopts = { cold = true }
    if opts.file then
        local corpus0 = bench.corpus(name)
        local all = require('cartograph.providers.treesitter')
            .list_files(corpus0.root, corpus0.subdirs)
        local keep = {}
        for _, f in ipairs(all or {}) do
            if f:match(opts.file) then keep[#keep + 1] = f end
        end
        if #keep == 0 then
            return { corpus = name, err = ('--file %q matched none of %d files (it is a LUA'
                .. ' PATTERN, not a glob)'):format(opts.file, #(all or {})) }
        end
        xopts.files = keep
    end
    local data, stats = bench.extract(name, xopts)
    local c = require('cartograph.census').take(data)
    -- (the graph's own size: the population of every column that compares the whole graph, and the corpus scale the
    -- collector reads a population AGAINST — a population that does not grow with this has not been exercised)
    local ITEMS = { n = c.nodes.total + c.edges.total + c.calls.total, unit = 'items' }

    -- GRACEFUL DEGRADE (perf-cut P1 follow-on): a corpus whose extract alone
    -- budgets ≳ 40% of this machine's RAM cannot safely DOUBLE-HOLD — the dfpar
    -- legacy re-extract and the cache warm-load each transiently hold a 2nd
    -- full copy alongside the inline `data` (~2× the ~5GB v8 extract ≈ 10GB,
    -- over an 11GB ceiling → the OOM that ERR'd v8's row). Skip those two
    -- columns with an honest note rather than OOM-killing the whole row; a
    -- bigger machine (RAM scales the threshold) or --mem-mb headroom runs them.
    -- 0.4 so v8 (budget 7500 on ~15 GB) triggers with margin; server (3000)
    -- does not. v8's dfpar is uncalibrated (~) anyway, so the only real loss is
    -- v8's cold==warm parity here.
    local ram_mb = (vim.uv.get_total_memory() or (8 * 2 ^ 30)) / 2 ^ 20
    local no_double_hold = corpus.budget_mb and corpus.budget_mb >= ram_mb * 0.4
    local DH_NOTE = { 'skipped: extract too large to double-hold on this RAM'
        .. ' (see --mem-mb / a bigger machine)' }

    if wanted('counts') then
        local expected = corpus.expected
        if not expected then
            cell('counts', '--', { 'no expected refs / nodes pin for this corpus' })
        else
            local refs = c.edges.by_kind.ref or 0
            local okref = not expected.refs or refs == expected.refs
            local oknode = not expected.nodes or c.nodes.total == expected.nodes
            cell('counts', (okref and oknode) and 'OK' or 'FAIL',
                (okref and oknode) and nil or {
                    ('refs %d expected %s · nodes %d expected %s'):format(
                        refs, tostring(expected.refs), c.nodes.total,
                        tostring(expected.nodes)) }, { n = c.nodes.total, unit = 'nodes' })
        end
    end

    if wanted('valid') then
        local validate = require 'cartograph.validate'
        local vr = validate.check(data)
        cell('valid', vr.ok and 'OK' or 'FAIL',
            vr.ok and nil or { validate.report(vr) }, ITEMS)
    end


    -- ★ THE FINE ROW MODEL (CART-0389). No other column can see it: struct gates
    -- nodes/edges/calls and opening a control form mints neither; dfpar gates the COARSE
    -- projection, which groups a control row together with its body and so reads the same
    -- whether the loop opened or not. Measured, 2522 rows and 988 opened control structures
    -- could appear and vanish with every existing column green. Runs on the SHARED production
    -- `data` -- flow rows are already there, so this costs a walk, not an extract.
    if wanted('rows') then
        local rc = dofile(here .. '/rowcensus.lua')
        local r = rc.check(data)
        if r.fns == 0 then
            cell('rows', '--', { 'no flow-bearing functions (a token provider)' })
        else
            local d = { ('fns=%d · %s'):format(r.fns, rc.census(r.cats)) }
            if rc.EXPECTED[name] then
                local diffs = rc.diff(r.cats, rc.EXPECTED[name])
                for _, l in ipairs(diffs) do d[#d + 1] = l end
                cell('rows', #diffs == 0 and 'OK' or 'FAIL', d, { n = r.fns, unit = 'fns' })
            else
                cell('rows', '~', d, { n = r.fns, unit = 'fns' }) -- ran, census not yet calibrated
            end
        end
    end

    -- ★ THE EXPRESSION IR (CART-0395), and the argument is CART-0389's one column over.
    -- `expr.gate` is a real two-implementation oracle — `expr.reads(row)` vs `use ∪ rmw`,
    -- derived independently over the same node — and NOTHING RAN IT ON A REAL CORPUS.
    -- syngate calls it over a generated LUA corpus, iterating `kind == 'function'`, and
    -- prints a clean zero that was read as a statement about the IR rather than about lua
    -- functions. Pointed anywhere else it fires: elasticsearch 3128, activesupport 450, and
    -- 88 across the three SYNTHETIC corpora this matrix already pins.
    -- PINNED, NOT ASSERTED ZERO, for rowcensus's reason: four open defect classes cannot
    -- block the number from being visible. The review question is directional — a count that
    -- ROSE is a new disagreement; a class that GOES is a fix.
    if wanted('expr') then
        local ec = dofile(here .. '/exprcensus.lua')
        -- a SHIM store over the shared production `data` — expr.of needs node lookup and
        -- file content, not a second ingest (which would double the peak the mem column
        -- measures). One-file line cache: extract emits nodes file by file.
        local nidx = {}
        for _, nn in ipairs(data.nodes or {}) do nidx[nn.id] = nn end
        local cf, cl
        local shim = { data = data, node = function (id) return nidx[id] end,
            content = function (n)
                if not (n and n.file) then return nil end
                if n.file ~= cf then
                    cf = n.file
                    local p = corpus.root .. '/' .. n.file
                    cl = vim.fn.filereadable(p) == 1 and vim.fn.readfile(p) or nil
                end
                return cl
            end }
        local okc, r = pcall(ec.check, shim)
        -- ★★ A CRASH IS NOT AN ABSENCE (CART-0423). Both branches below used to emit the
        -- same neutral `--`, so a census that RAISED read exactly like a Forth corpus that
        -- honestly has no expressions — and a reader scanning the column for red saw
        -- neither. A raise is a FAILURE of this column and must be red; an empty subject
        -- set is a fact about the corpus and must SAY SO rather than render as a bare dash.
        -- The same conflation one layer up is what hid four timed-out corpora for a whole
        -- sweep: a harness that cannot report its own failure manufactures silence.
        if not okc then
            cell('expr', 'FAIL', { 'census RAISED: ' .. tostring(r):gsub('^.*/', '') })
        elseif (r.fns + r.methods) == 0 then
            cell('expr', '--', { ('no expression-bearing subjects (fns=%d methods=%d) —'
                .. ' this corpus cannot gate the expression IR'):format(r.fns, r.methods) })
        elseif select(2, ec.coverage(r)) < ec.COVERAGE_FLOOR then
            -- ★ COVERAGE, NOT PRESENCE (CART-0430): `== 0` is dodged by any stray file, and a language's own repo
            -- is exactly where C shims and python harnesses live — haskell's pin was a green zero over 3 of 1696
            cell('expr', '--', { ec.coverage(r), ('below the %d%% floor: this census does not speak for the'
                .. ' corpus, so no pin is checked'):format(ec.COVERAGE_FLOOR * 100) })
        else
            -- INSTANCES and DISTINCT ROWS are different numbers and the pin is on the first
            -- (CART-0410): M.check iterates functions, so a row reachable from several
            -- function nodes is counted once per node — 25.8× on cpp's missing:declaration,
            -- 1.0× on binder:if_statement. Reporting only the inflated one is what let a
            -- ranking artifact be read as "the single biggest gap" for a week.
            local dist = ec.distinct(r.instances)
            parse = r.parse
            local d = { ('fns=%d methods=%d · %s'):format(r.fns, r.methods,
                ec.census_distinct(r.cats, dist)), (ec.coverage(r)) } -- (one value: coverage also returns the ratio)
            if ec.EXPECTED[name] then
                local diffs = ec.diff(r.cats, ec.EXPECTED[name])
                -- ★ WHICH WAY, before the rows (CART-0446): strengthened / lateral / WEAKENED — only the last is a
                -- regression. The colour stays FAIL either way: a moved pin is re-pinned, never left to drift
                if #diffs > 0 then d[#d + 1] = '    ' .. PV.line(PV.classify(r.cats, ec.EXPECTED[name], true)) end
                for _, l in ipairs(diffs) do d[#d + 1] = l end
                cell('expr', #diffs == 0 and 'OK' or 'FAIL', d, { n = r.fns + r.methods, unit = 'subjects' })
            else
                cell('expr', '~', d, { n = r.fns + r.methods, unit = 'subjects' }) -- ran, census not yet calibrated
            end
        end
    end

    -- dfpar runs on a SEPARATE legacy_df extract (df-strangler step 6): the
    -- shared `data` above is production, whose df IS flow.coarse — comparing it
    -- to flow.coarse would be circular. legacy_df builds the INDEPENDENT dfreg
    -- df (double walk, oracle-only), exactly like dfgate. Kept out of `data` so
    -- the mem column still measures the real single-walk production peak.
    if wanted('dfpar') and no_double_hold then
        cell('dfpar', '--', DH_NOTE)
    elseif wanted('dfpar') then
        local dfp = dofile(here .. '/dfparity.lua')
        -- ★ THE SECOND EXTRACT MUST INHERIT THE SCOPE TOO. dfpar re-extracts with the legacy
        -- df path, and leaving `files` off here made a scoped run report the WHOLE corpus in
        -- this column (fns=8381 beside a 433-node graph) and pay zig's full 107s extract for
        -- it. One flag, every extract in the row — a scope that reaches all but one call
        -- site is a scope that silently lies in exactly one column.
        local ldata = bench.extract(name,
            { legacy_df = true, cold = true, files = xopts.files })
        local r = dfp.check(ldata)
        if r.nfn == 0 then
            cell('dfpar', '--', { 'no df-bearing functions (a token provider)' })
        else
            -- `unpaired` is printed BESIDE the compared count on purpose (CART-0381):
            -- "0 divergences" must never be readable as "we compared nothing".
            local d = { ('fns=%d stmts=%d%s ferr=%d · %s'):format(
                r.nfn, r.nstmt, (r.nskip or 0) > 0 and (' unpaired=' .. r.nskip) or '',
                r.ferr, dfp.census(r.cats)) }
            local dp = { n = r.nstmt, unit = 'stmts' }
            if r.ferr > 0 then
                cell('dfpar', 'FAIL', d, dp)
            elseif dfp.EXPECTED[name] then
                local diffs = dfp.diff(r.cats, dfp.EXPECTED[name])
                if #diffs > 0 then d[#d + 1] = '    ' .. PV.line(PV.classify(r.cats, dfp.EXPECTED[name])) end -- (CART-0446)
                for _, l in ipairs(diffs) do d[#d + 1] = l end
                cell('dfpar', #diffs == 0 and 'OK' or 'FAIL', d, dp)
            else
                cell('dfpar', '~', d, dp) -- ran clean, census not yet calibrated
            end
        end
    end

    -- cold==warm through the REAL cache module, redirected to a scratch dir
    -- so the sweep never touches (or trusts) the user's live cache. MUST run
    -- before the fold column: shards encode the RAW flow records — folding
    -- happens after ingest in the real lifecycle too (folded nodes carry
    -- closure-backed _flow accessors the codec rightly refuses)
    if wanted('cache') and no_double_hold then
        cell('cache', '--', DH_NOTE)
    elseif wanted('cache') then
        if not data.stamps then
            cell('cache', '--', { 'unstamped source: the cache never persists it' })
        else
            local cache = require 'cartograph.cache'
            local realpath = cache.path
            local scratch = vim.fn.tempname() .. '.matrixcache'
            local base = cache.base() -- (the base cache.path joins under, CART-2299)
            cache.path = function (root)
                local p, nroot = realpath(root)
                vim.fn.mkdir(scratch, 'p')
                return scratch .. p:sub(#base + 1), nroot
            end
            local okc, warm = pcall(function ()
                cache.save(data)
                return (cache.load(data.root))
            end)
            cache.path = realpath
            vim.fn.delete(scratch, 'rf')
            if not okc or not warm then
                cell('cache', 'FAIL', { 'cache save/load failed: '
                    .. tostring(warm) })
            else
                -- VALIDATE THE WARM GRAPH TOO (CART-0247). validate.check already enforces
                -- referential integrity — edge-dangling-from/to and call-dangling-to — but
                -- the `valid` column above runs it on the COLD extract, and nothing ran it
                -- on the artifact the cache produces. That is how CART-0245 shipped a warm
                -- zig graph carrying 4122 edges into nodes that were never saved while
                -- `valid` stayed green: the check existed, the graph it needed to see did
                -- not reach it. MEASURED before adding this: 0 dangling endpoints on the
                -- cold graph of all 35 registry corpora, and the check costs 0-205 ms
                -- (v8 the worst, against a 178s extract) — so the invariant is real, it is
                -- already written down, and it only needed running here.
                local vw = require('cartograph.validate').check(warm)
                local cs, ws = snapshot.slim(data), snapshot.slim(warm)
                local det, d = gd.detail(cs, ws, { a = 'cold', b = 'warm', limit = 5 })
                det = det or {}
                if not vw.ok then
                    -- validate.report returns ONE string (the `valid` cell above wraps it
                    -- in a table for the same reason), not a list of lines
                    det[#det + 1] = 'WARM GRAPH INVALID: '
                        .. require('cartograph.validate').report(vw)
                end
                local good = gd.empty(d) and vw.ok
                cell('cache', good and 'OK' or 'FAIL', good and nil or det, ITEMS)
            end
        end
    end

    if wanted('fold') then
        local flow = require 'cartograph.flow'
        local bearing = {}
        -- ★ RE-ARMED (CART-2105). Since flow is folded at PRODUCTION (P3) the shared graph holds no raw rows, and this
        -- column found nothing to round-trip on any corpus for months — a `--` the liveness collector exposed
        -- (CART-1927). Its subject is now a RAW extraction of a deterministic SAMPLE of the flow-bearing files
        -- (opts.raw_flow skips only the production fold): the real extraction path's rows, at a few dozen files'
        -- memory, never a second copy of the corpus (the double-hold the scale corpora cannot afford)
        local subject, nfiles, nall = data, nil, nil
        if data._flowcol ~= nil then
            local files, seen = {}, {}
            for _, n in ipairs(data.nodes or {}) do
                if n.file and not seen[n.file] and flow.has(n) then seen[n.file] = true; files[#files + 1] = n.file end
            end
            table.sort(files)
            nall = #files
            local sample = {}
            local step = math.max(1, math.floor(#files / 40))
            for i = 1, #files, step do sample[#sample + 1] = files[i] end
            if #sample > 0 and (corpus.provider or 'treesitter') == 'treesitter' then
                subject = bench.extract(name, { cold = true, files = sample, raw_flow = true })
                nfiles = #sample
            end
        end
        for _, n in ipairs(subject.nodes or {}) do
            if n.flow and n.flow.stmts then bearing[#bearing + 1] = n end
        end
        if #bearing == 0 then
            cell('fold', '--', { data._flowcol ~= nil and nfiles
                and ('the raw re-extraction of %d sampled file(s) holds no raw flow rows — the production fold is not skipped (CART-2105)'):format(nfiles)
                or 'no flow-bearing functions' })
        else
            -- deterministic sample (cap ~2000 fns): copying EVERY raw row
            -- pre-fold would transiently double flow's memory on the scale
            -- corpora; the sample is the round-trip check at corpus breadth
            local step = math.max(1, math.floor(#bearing / 2000))
            local picked, pre = {}, {}
            for i = 1, #bearing, step do
                picked[#picked + 1] = bearing[i]
                pre[bearing[i]] = fnsig(flow.record(bearing[i]))
            end
            flow.fold(subject)
            local again = flow.fold(subject) -- idempotence: second fold no-ops
            local bad = {}
            for _, n in ipairs(picked) do
                if fnsig(flow.record(n)) ~= pre[n] then bad[#bad + 1] = n.id end
            end
            if again ~= 0 then
                cell('fold', 'FAIL', { ('fold not idempotent: second call'
                    .. ' folded %d rows'):format(again) })
            elseif #bad > 0 then
                local d = { ('%d/%d sampled fns changed through the fold')
                    :format(#bad, #picked) }
                for i = 1, math.min(#bad, 5) do d[#d + 1] = bad[i] end
                cell('fold', 'FAIL', d, { n = #picked, unit = 'fns sampled' })
            else
                cell('fold', 'OK',
                    { ('%d fns sampled (of %d)%s'):format(#picked, #bearing, nfiles
                        and (' from %d of %d flow-bearing files re-extracted raw'):format(nfiles, nall) or '') },
                    { n = #picked, unit = 'fns sampled' })
            end
        end
    end

    -- the silent-drop lint needs a store shape; a shim over the raw data
    -- reuses the REAL rule (no reimplemented logic to drift)
    if wanted('silent') then
        local index = {}
        for _, n in ipairs(data.nodes or {}) do index[n.id] = n end
        local shim = { data = data,
            node = function (id) return index[id] end,
            abs = function (f) return f end }
        local findings = require('cartograph.lint').run(shim,
            { only = { ['silent-drop'] = true } })
        local sp = { n = require('cartograph.lint').silent_drop_population(shim), unit = 'unresolved calls' }
        -- ★ NOTHING TO EXAMINE IS A DECLINE, NOT AN OK (CART-1927): the first sweep found this column answering OK over
        -- 0 candidates on five corpora (the token providers, and synjs where every call resolves) — a green that said
        -- nothing. The oracle declines, by name, and the liveness collector lists the reason
        if sp.n == 0 and #findings == 0 then
            cell('silent', '--', { 'nothing to examine: 0 unresolved calls in a function' })
        elseif #findings == 0 then
            cell('silent', 'OK', nil, sp)
        else
            local d = { ('%d silent-local gaps'):format(#findings) }
            for i = 1, math.min(#findings, 5) do
                d[#d + 1] = ('%s:%d %s'):format(findings[i].file,
                    findings[i].line, findings[i].message)
            end
            cell('silent', 'FAIL', d, sp)
        end
    end

    -- the ANSWER KEY (synthetic corpora only): the generator's per-call
    -- intended outcomes, regenerated in-memory (deterministic) and checked
    -- against the extracted graph. The SEMANTIC gate: every other column
    -- asks "did the answer change" — this one asks "is the answer RIGHT".
    -- A key edit is a REVIEWED claim ("the new resolution is correct
    -- because…"), not count acceptance.
    if wanted('key') then
        if not corpus.synthetic then
            cell('key', '--', { 'not a synthetic corpus: no answer key' })
        else
            local gen = dofile(here .. '/gen.lua')
            local ans = gen.answers(corpus.synthetic.lang,
                corpus.synthetic.files, corpus.synthetic.seed)
            local cidx = {}
            for _, cc in ipairs(data.calls or {}) do
                cidx[(cc.file or '') .. '\31' .. ((cc.line or -1) + 1)
                    .. '\31' .. (cc.callee or '')] = cc
            end
            local nidx = {}
            for _, nn in ipairs(data.nodes or {}) do nidx[nn.id] = nn end
            local bad = {}
            for _, a in ipairs(ans) do
                local cc = cidx[a.file .. '\31' .. a.line .. '\31' .. a.callee]
                local why
                if not cc then
                    why = 'no call extracted at keyed site'
                elseif a.want == 'to' then
                    local tn = cc.to and nidx[cc.to] and nidx[cc.to].name
                    local tier = cc.tinf and 'tinf' or cc.inferred and '~'
                        or 'plain'
                    if not cc.to then
                        why = ('expected → %s, got %s'):format(a.target,
                            cc.refused and ('refused ' .. tostring(cc.refused.rule))
                            or 'UNRESOLVED (silent)')
                    elseif tn ~= a.target then
                        why = ('expected → %s, got → %s'):format(
                            a.target, tostring(tn))
                    elseif a.tier and tier ~= a.tier then
                        why = ('right target, tier %s ≠ expected %s')
                            :format(tier, a.tier)
                    elseif a.nparams and #((nidx[cc.to] or {}).params or {}) ~= a.nparams then
                        -- (WHICH overload, where overloads share the name: CART-2106)
                        why = ('right name, but the %d-parameter overload — expected the %d-parameter one')
                            :format(#((nidx[cc.to] or {}).params or {}), a.nparams)
                    end
                elseif a.want == 'silent' then
                    -- a DOCUMENTED honesty gap, encoded as the current rung
                    -- (e.g. resolve()'s #name<3 silent skip): this site must
                    -- stay silent until the gap is FIXED — then it fails
                    -- loudly and the key upgrade is the reviewed claim
                    if cc.to then
                        why = ('expected SILENT (documented gap), got → %s')
                            :format(nidx[cc.to] and nidx[cc.to].name or cc.to)
                    elseif cc.refused then
                        why = ('expected SILENT (documented gap), got refusal %s')
                            :format(tostring(cc.refused.rule))
                    end
                elseif a.want == 'refused' then
                    if cc.to then
                        why = ('expected refusal %s, got → %s'):format(
                            tostring(a.rule),
                            nidx[cc.to] and nidx[cc.to].name or cc.to)
                    elseif not cc.refused then
                        why = ('expected refusal %s, got SILENT')
                            :format(tostring(a.rule))
                    elseif a.rule and cc.refused.rule ~= a.rule then
                        why = ('refusal rule %s ≠ expected %s'):format(
                            tostring(cc.refused.rule), a.rule)
                    end
                elseif a.want == 'registry' then
                    -- string-keyed registry (stage 3): the retrieval resolves,
                    -- via c.registry, to the registered table (a var node)
                    local rn = cc.registry and nidx[cc.registry]
                        and nidx[cc.registry].name
                    if not cc.registry then
                        why = ('expected registry → %s, got %s'):format(a.target,
                            cc.to and ('call → ' ..
                                (nidx[cc.to] and nidx[cc.to].name or cc.to))
                            or 'nothing')
                    elseif rn ~= a.target then
                        why = ('expected registry → %s, got → %s'):format(
                            a.target, tostring(rn))
                    end
                end
                if why then
                    bad[#bad + 1] = ('%s:%d %s — %s'):format(
                        a.file, a.line, a.callee, why)
                end
            end
            cell('key', #bad == 0 and 'OK' or 'FAIL',
                #bad > 0 and bad
                or { ('%d keyed sites verified'):format(#ans) }, { n = #ans, unit = 'keyed sites' })
        end
    end

    local slim = snapshot.slim(data)

    -- dfshape: the DF DISTRIBUTION against the one the baseline recorded when it was saved (snapshot.dfshape). df is
    -- a derived projection struct never compares — a flow change once collapsed every merged erlang function to one
    -- df statement and no column moved. Reported (`~`), never gated: a df change can be an improvement.
    if wanted('dfshape') and not opts.save then
        local base, meta = snapshot.load(name)
        if not (base and meta and meta.dfshape) then
            cell('dfshape', 'NOBASE', { base and 'baseline predates the dfshape field: --save records it' or tostring(meta) })
        else
            local shape = snapshot.dfshape(data)
            local line = snapshot.dfshape_diff(meta.dfshape, shape)
            if shape.fns == 0 and not line then
                -- (an unchanged distribution of NOTHING is no reading: declined by name, CART-1927)
                cell('dfshape', '--', { 'no df-bearing functions: the distribution is empty on both sides' })
            else
                cell('dfshape', line and '~' or 'OK', line and { line } or nil, { n = shape.fns, unit = 'fns' })
            end
        end
    end

    if wanted('struct') then
        if opts.save then
            snapshot.save(name, data, { corpus = name, corpus_rev = now,
                corpus_dirty = corpus.git and corpus.git.dirty or nil })
            cell('struct', 'SAVED')
        else
            local base, meta = snapshot.load(name)
            if not base then
                cell('struct', 'NOBASE', { tostring(meta) })
            else
                local det, d = gd.detail(base, slim,
                    { a = 'baseline', b = 'current', decides = 'b', limit = 5 })
                -- MIRROR gate.lua's three cases (CART-0219). Only pinned-and-clean or
                -- UNPINNED corpora reach here (a moved/dirty pinned checkout returned a
                -- skip above), and an unpinned corpus can fail to certify it held still
                -- three ways: identity UNRECORDABLE on either side (same_rev(nil,nil) is
                -- false, so "unknown" was being reported as drift), REV DRIFT, or a DIRTY
                -- tree (a rev names a commit, not a working tree). In those cases the
                -- diff is CONTEXT and the cell is `~` — matrix's own convention for
                -- reported-not-gated — never FAIL.
                -- A PINNED corpus never goes advisory: its rev and cleanliness were
                -- verified above, so a diff there is always the extractor.
                local unknown = not (meta.corpus_rev and now)
                local drifted = not unknown and not bench.same_rev(meta.corpus_rev, now)
                local dirty = (meta.corpus_dirty and true or false)
                    or (corpus.git and corpus.git.dirty and true or false)
                local advisory = (not corpus.rev) and (unknown or drifted or dirty)
                -- ★ THE TOOL SIDE, and here it changes a LABEL that was wrong
                -- (CART-0502). Every branch below asks whether the CORPUS moved,
                -- and when the answer is no the detail line concludes 'extractor
                -- drift' — which is a LIE when the baseline predates an
                -- extraction VERSION bump: the diff is then a MIXTURE of that
                -- change and yours, and 17 of 37 baselines were in exactly that
                -- state. The verdict is untouched (a pinned diff still FAILS);
                -- only the sentence naming the cause is corrected, because
                -- 'extractor drift' sends the reader to the wrong commit.
                local stale, tooldirty, projstale = snapshot.tool_verdict(meta)
                stale = projstale or stale -- a stale PROJECTION explains more
                if det then
                    table.insert(det, 1, unknown
                        and ('corpus identity UNRECORDABLE (baseline %s, now %s) —'
                            .. ' diff is CONTEXT'):format(meta.corpus_rev or '?', now or '?')
                        or (drifted
                            and ('corpus rev drift (baseline @ %s, now @ %s) — may be'
                                .. ' corpus change, not extractor')
                                :format(meta.corpus_rev or '?', now or '?')
                            or (dirty
                                and 'corpus has UNCOMMITTED changes — diff is CONTEXT'
                                or stale or 'extractor drift')))
                    if tooldirty then table.insert(det, 2, tooldirty) end
                end
                cell('struct', gd.empty(d) and 'OK' or (advisory and '~' or 'FAIL'), det, ITEMS)
            end
        end
    end

    -- ★ CROSS-LANGUAGE LINKS (CART-0789). bench.extract stops at the raw extract, so the one place a `ref` edge is
    -- minted by string-key matching rather than resolution had NO gated expectation anywhere: CART-0788 swung
    -- desynced's links 40-292 between identical processes and every gate stayed green, because none looked. This runs
    -- xlang.link exactly as the open path does (effective bindings: declared + discovered) and counts the ref edges it
    -- ★ BEFORE `par` (CART-1927): par frees the shared `data` while its child runs, and xlang after it linked a nil graph
    -- — every row running both FAILED xlang with "greenspun.lua:99: attempt to index local 'data'". It compares nothing
    -- the slim above holds, so ordering it first moves no other verdict.
    -- owns: `xlang` (a declared binding's key match) and `xdisc` (a discovered binding's hedge, CART-0725), pinned per
    -- corpus as `expected_xlang`. ★ IT RUNS LAST because link MUTATES the shared graph, and every column above compares
    -- the raw extract against a baseline; `mem` after it judges extraction's budget, and a later phase over it is refused.
    if wanted('xlang') then
        local xl = require 'cartograph.xlang'
        local xb
        local okx, st = pcall(function () xb = xl.effective_bindings(data); return xl.link(data, xb) end)
        local xp = { n = type(xb) == 'table' and #xb or 0, unit = 'bindings' }
        if not okx then
            cell('xlang', 'FAIL', { 'xlang.link raised: ' .. tostring(st):sub(1, 300) })
        else
            local nx, nd = 0, 0
            for _, e in ipairs(data.edges or {}) do
                if e.kind == 'ref' then
                    if e.xlang then nx = nx + 1 end
                    if e.xdisc then nd = nd + 1 end
                end
            end
            local d = { ('xlang refs %d · discovered %d · linked sites %d'):format(nx, nd, (st and st.links) or 0) }
            local exp = corpus.expected_xlang
            if not exp then
                cell('xlang', (nx + nd) > 0 and '~' or '--', d, xp) -- ran, not yet pinned / nothing to link
            else
                local ok = (exp.xlang or 0) == nx and (exp.xdisc or 0) == nd
                cell('xlang', ok and 'OK' or 'FAIL', ok and nil or {
                    ('xlang refs %d expected %d · discovered %d expected %d'):format(nx, exp.xlang or 0, nd, exp.xdisc or 0) }, xp)
            end
        end
    end

    -- the second extraction, in a PRISTINE child process (--par-dump above
    -- explains why in-process would measure a different claim); free the
    -- inline data (the slim is all the diff needs) while the child runs
    if wanted('par') then
        if (corpus.provider or 'treesitter') ~= 'treesitter' then
            cell('par', '--', { 'no parallel pipeline for the token provider' })
        else
            data = nil
            collectgarbage(); collectgarbage()
            local tmp = vim.fn.tempname() .. '.parslim'
            local proc = vim.system({ vim.v.progpath, '--headless', '-u',
                'NONE', '-l', SELF, name, '--par-dump', tmp, '--parent', tostring(vim.uv.os_getpid()) },
                { text = true }):wait(3600 * 1000)
            local pslim
            local fd = io.open(tmp, 'rb')
            if fd then
                local blob = fd:read('a'); fd:close()
                local okd, t = pcall(vim.mpack.decode, blob)
                if okd then pslim = t end
            end
            vim.fn.delete(tmp)
            if not pslim then
                cell('par', 'FAIL', { 'parallel child failed: '
                    .. ((proc.stdout or '') .. (proc.stderr or '')):sub(-300) })
            else
                local det, d = gd.detail(slim, pslim,
                    { a = 'sequential', b = 'parallel', limit = 5 })
                cell('par', gd.empty(d) and 'OK' or 'FAIL', det, ITEMS)
            end
        end
    end

    -- ★ THE mem CELL IS JUDGED LAST, OVER THE WHOLE ROW (CART-0425). It used to read `stats.peak` — the EXTRACT
    -- window — straight after extraction, so every phase after it (the expr census, dfpar's re-extract, the cache
    -- warm-load) was STRUCTURALLY outside the only window it sampled: ghost's census ran at 4256 MB against a 1600 MB
    -- budget and the column said OK. VmHWM is monotonic within a window, so the sample `cell` takes as each column
    -- reports names the phase that raised it. budget_mb is calibrated against EXTRACTION (~2x its peak), so it judges
    -- extraction; a LATER phase over it has no budget of its own and is REFUSED (`~`, named) — not passed. (`par`'s
    -- parallel child is a separate process: its peak is not in this one's VmHWM.)
    if wanted('mem') then
        if corpus.budget_mb and stats.peak then
            cell('mem', bench.mem_verdict(corpus.budget_mb, stats.peak, hwm))
        else
            cell('mem', '--', { 'no budget_mb declared, or no peak measured' })
        end
    end

    return { corpus = name, cells = cells, wall = stats.wall, parse = parse, items = ITEMS.n,
        -- extraction-floor facts for generated-corpus callers (tools/gen.lua):
        -- a syntax-error wipeout would leave every invariant vacuously green
        fns = (c.nodes.by_kind['function'] or 0)
            + (c.nodes.by_kind.method or 0),
        unparsed = c.nodes.unparsed,
        info = ('nodes %d · edges %d · refs %d · refused %d'):format(
            c.nodes.total, c.edges.total, c.edges.by_kind.ref or 0,
            c.calls.refused) }
end

if opts.row then
    local okr, res = pcall(run_row, names[1])
    if not okr then res = { corpus = names[1], err = tostring(res) } end
    say('@@MATRIX ' .. vim.json.encode(res))
    os.exit(0) -- verdicts travel in the JSON; the exit code is the parent's
end

-- ── orchestrator ────────────────────────────────────────────────────────
local reg = dofile(here .. '/corpora.lua')
-- ★ AN UNDECLARED CORPUS IS WEIGHED BY ITS SOURCE, NOT AS A FLAT 500 MB (CART-0235). 27 of 35 corpora declare no
-- budget_mb, and the flat default assumed an unmeasured corpus CHEAP — the dangerous side, since cheap means
-- co-scheduled. The declared budgets run 80-162 MB per MB of the source the providers READ (median 116, openfirmware's
-- forth the outlier at 785); budgets are ~2x peak, and wow at 81 MB of source predicted 4.7 GB of budget against a
-- measured 4,077 MB peak. So: source MB x 116, never below the old 500. A SCHEDULING WEIGHT ONLY — never the `mem`
-- gate's threshold, which needs a measurement (openfirmware shows the ratio can be ~6x off). Derived once per corpus.
local MB_BUDGET_PER_SOURCE_MB = 116
local derived_weights, wbench = {}, nil
local function derived_weight(name)
    local w = derived_weights[name]
    if w then return w.mb, w.src end
    local okw, src = pcall(function ()
        if not wbench then wbench = dofile(here .. '/bench.lua'); wbench.bootstrap() end
        local c = wbench.corpus(name)
        local files, _, tok = require('cartograph.providers.treesitter').list_files(c.root, c.subdirs)
        local bytes = 0
        for _, list in ipairs({ files or {}, tok or {} }) do
            for _, f in ipairs(list) do
                local st = vim.uv.fs_stat(c.root .. '/' .. f)
                if st then bytes = bytes + st.size end
            end
        end
        return bytes / 2 ^ 20
    end)
    local mb = okw and src and math.max(500, math.floor(src * MB_BUDGET_PER_SOURCE_MB + 0.5)) or 500
    derived_weights[name] = { mb = mb, src = okw and src or nil }
    return mb, okw and src or nil
end
if opts.weights then
    -- (what admission charges each named corpus, and where the figure came from)
    for _, name in ipairs(names) do
        if reg[name] and reg[name].budget_mb then
            say(('%-14s %6d MB  declared budget_mb'):format(name, reg[name].budget_mb))
        else
            local mb, src = derived_weight(name)
            say(('%-14s %6d MB  derived: %s MB of source x %d (floor 500)'):format(name, mb,
                src and ('%.2f'):format(src) or '?', MB_BUDGET_PER_SOURCE_MB))
        end
    end
    os.exit(0)
end

if #names == 0 then
    -- default roster: every corpus with PINNED EXPECTED COUNTS — the push-time
    -- sweep. Quick tier first so a systematic breakage surfaces in seconds, not
    -- after server.
    --
    -- `self` used to be special-cased in here on a snapshot-only baseline, and it
    -- could not work: self IS this repo, so every commit changes the corpus and
    -- invalidates the baseline by construction. It went red by DRIFT rather than
    -- by regression — the worst kind of gate, because the only way to green it is
    -- to re-save, which blesses whatever drifted unread. Still a fine corpus to
    -- name EXPLICITLY (observe/callmatrix/rescolmatrix do); just not a gate.
    -- Self-analysis is gated instead by tools/dogfood.lua, which asserts
    -- RATCHETS (counts that may not rise) — the shape of invariant a LIVING
    -- corpus can actually hold.
    local quick, heavy = {}, {}
    for k, v in pairs(reg) do
        if v.expected then
            table.insert(HEAVY[k] and heavy or quick, k)
        end
    end
    table.sort(quick); table.sort(heavy)
    vim.list_extend(names, quick)
    if not opts.quick then vim.list_extend(names, heavy) end
end
for _, n in ipairs(names) do
    -- a literal directory is a row too (bench.corpus accepts it): ad-hoc
    -- roots and GENERATED corpora (tools/gen.lua) sweep like any corpus
    if not reg[n] and vim.fn.isdirectory(n) ~= 1 then
        say(('matrix: unknown corpus %q (see tools/corpora.lua, or pass a'
            .. ' directory)'):format(n))
        os.exit(2)
    end
end

local colnames = {}
for _, col in ipairs(COLS) do
    if wanted(col) then colnames[#colnames + 1] = col end
end
local JOBS = math.max(1, opts.jobs or 4) -- bounded parallel pool (see below)

-- ── PER-ROW DEADLINE (CART-0429) ────────────────────────────────────────────────────────
--
-- ★ THE ONLY CLOCK IN THIS FILE USED TO BE THE POOL'S. `vim.wait` bounded the WHOLE sweep
-- at four hours and no individual row had a deadline, so a wedged corpus could not produce
-- a timeout — it stalled the sweep, and then rendered, four hours later, as "no process was
-- started", which is simply FALSE about a process that had been started and was still
-- running. Nothing downstream could name a death that nothing upstream could inflict.
--
-- This is the half of the CART-0423 verification harness (sweep4.sh) worth folding in. The
-- other half — an rc column — is NOT folded, because this file's naming is already the
-- better one: a shell reading `$?` through `timeout` cannot see a signal at all, while the
-- ERR branch below reads `proc.signal` FIRST. A grid column printing `0` on thirty green
-- rows would be vestigial; the surface for a row's status here is ERR + wall.
--
-- ★ THE NUMBER IS THE FOLDED HARNESS'S, AND IT IS A MEASUREMENT. 2400 s is the deadline all
-- 37 corpora ran under in that sweep without one trip, against a largest MEASURED row of
-- 174.4 s (v8, five columns) — roughly 14× margin, which is the point: a deadline exists to
-- catch a WEDGE, and one tight enough to fire on a slow-but-live row would be a false FAIL
-- on the biggest corpus, i.e. the wrong-population trap one more time. `--timeout S`
-- overrides it and `--timeout 0` disables it.
--
-- ★★ AND `vim.system{timeout=}` IS NOT A DEADLINE — IT IS A REQUEST. MEASURED, and it cost
-- two wrong cuts of this change to find out. It sends SIGTERM and does NOT escalate, and an
-- `nvim --headless -l` child DOES NOT DIE ON TERM: a child given a 2 s timeout ran its full
-- 20 s of work, printed its output, and exited on its own — while the parent reported
-- `code = 124`. My first cut passed `timeout` and trusted `code == 124` to name the death,
-- so `matrix zig --timeout 5` printed `timeout 5s/row` in its own header and then a green
-- 118.8 s row. It probed clean beforehand only because the probe's child was `sleep`, which
-- dies on TERM; the real child is the one that doesn't.
--
-- ★★ AND 124 IS THE PARENT'S INTENT, NOT THE CHILD'S FATE. It is set when the timer fires
-- whether or not the kill landed — so the one field the first cut chose as its discriminator
-- reads identically for "killed at the deadline" and "ignored the deadline and finished
-- fine". A harness must not infer from an exit code what it already KNOWS: `timedout` below
-- is set by the code that does the killing, which is the only witness that cannot be wrong.
--
-- So the escalation is OWNED here: TERM at the deadline, SIGKILL after GRACE. Verified on
-- the same TERM-surviving child — 4.00 s instead of 20, `code = 0 signal = 9`, empty stdout.
-- ★ Note that signature: a hard-killed row arrives as code 0, which is precisely the
-- laundering the ERR branch below already warns about, and precisely what an OOM kill looks
-- like. GRACE is pure margin (10 s against a 2400 s deadline, 240×); it exists so a row that
-- is merely SLOW rather than wedged can still shut down and flush, and the measured cost of
-- not escalating at all is that the deadline does nothing whatsoever.
local TIMEOUT = opts.timeout or 2400
local GRACE = 10 -- seconds between the TERM and the SIGKILL

-- ── THE ENFORCED PER-ROW MEMORY CAP (CART-2151; the header explains --mem-mb vs --cap-mb) ───────────────────────────
-- ★ A CAP THAT IS NOT APPLIED MUST NOT BE PRINTED. The flag is honoured by a probe of the real mechanism, not by its
-- presence on this machine's PATH: a scope that cannot be created (no user manager — a container, a plain ssh login)
-- refuses the sweep, because the failure this replaces was a run whose command line said 3000 and whose row was not
-- limited at all.
local CAP = opts.cap_mb
if CAP == nil then CAP = opts.mem_mb end
if CAP and CAP <= 0 then CAP = nil end
local CAP_PROPS -- the systemd-run prefix, minus the per-launch --unit
if CAP then
    CAP = math.floor(CAP)
    CAP_PROPS = { 'systemd-run', '--user', '--scope', '-q', '-p', ('MemoryMax=%dM'):format(CAP),
        '-p', 'MemorySwapMax=0', '-p', 'OOMPolicy=kill' }
    local probe = vim.list_extend(vim.deepcopy(CAP_PROPS), { 'true' })
    local okp, pr = pcall(function () return vim.system(probe, { text = true }):wait(30000) end)
    if not okp or pr.code ~= 0 then
        say(('matrix: --cap-mb %d (or --mem-mb, which implies it) needs a systemd user scope, and creating one'
            .. ' failed: %s — refusing to run UNCAPPED under a flag that says capped (--cap-mb 0 runs without one)')
            :format(CAP, okp and ((pr.stderr or '') .. ' code ' .. tostring(pr.code)) or tostring(pr)))
        os.exit(2)
    end
end
local unit_seq, units, capped = 0, {}, {} -- name -> this launch's scope unit · name -> true when the CAP killed it
-- (the unit's Result after the row exited: 'oom-kill' is the kernel's cgroup OOM, i.e. the cap — the one witness
-- that tells a cap kill from a machine-wide OOM or a stray SIGKILL, all of which arrive as signal 9)
-- (pure Lua: these run from on_exit, a fast context where vim.fn.shellescape raises E5560 and the row is lost)
local function shq(x) return "'" .. tostring(x):gsub("'", "'\\''") .. "'" end
-- (★ THE ROW'S EXIT ARRIVES BEFORE systemd HAS STOPPED ITS SCOPE: read at once, an oom-killed unit still says
-- Result=success, so the row was retried instead of CAPPED, and the reset-failed that followed found nothing failed
-- yet and left the unit behind — matrixcap_spec failed that way in 3 of 6 runs, and every later run failed on the
-- leftover, CART-2276. So wait, at most 3 s, for the scope to leave active / deactivating before asking.)
local function unit_settle(u)
    for _ = 1, 60 do
        local fd = io.popen(('systemctl --user show -p ActiveState --value %s 2>/dev/null'):format(shq(u .. '.scope')))
        local st = fd and fd:read('a') or ''
        if fd then fd:close() end
        st = st:match('^%s*(.-)%s*$')
        if st ~= 'active' and st ~= 'deactivating' and st ~= 'activating' then return st end
        os.execute('sleep 0.05')
    end
end
local function unit_result(u)
    local fd = io.popen(('systemctl --user show -p Result --value %s 2>/dev/null'):format(shq(u .. '.scope')))
    if not fd then return nil end
    local r = fd:read('a'); fd:close()
    return (r or ''):match('^%s*(.-)%s*$')
end
local function unit_reset(u) os.execute(('systemctl --user reset-failed %s >/dev/null 2>&1'):format(shq(u .. '.scope'))) end

say(('matrix: %d corpora × %s%s  [jobs %d%s%s]'):format(#names,
    table.concat(colnames, ','), opts.save and '  [--save]' or '', JOBS,
    TIMEOUT > 0 and (', timeout %ds/row'):format(TIMEOUT) or ', NO row deadline',
    CAP and (', cap %d MiB/row (cgroup)'):format(CAP) or ', NO memory cap'))

local W = 14 -- corpus column width
local head = { ('%-' .. W .. 's %7s'):format('corpus', 'wall') }
for _, col in ipairs(colnames) do head[#head + 1] = ('%-6s'):format(col) end
say(table.concat(head, ' '))

-- BOUNDED PARALLEL POOL (perf-cut P1): the rows are already isolated child
-- processes, so run up to JOBS of them at once instead of one-at-a-time — the
-- sweep wall drops from Σ to ≈ (Σ / JOBS) + longest-single. BOUNDED because the
-- scale corpora are MEMORY-heavy (v8 ~3.8 GB inline peak) and unbounded spawn
-- OOMs/SIGTERMs; JOBS keeps ≈JOBS concurrent extracts. Tunable via --jobs on a
-- bigger/smaller machine. Live per-corpus completion prints to STDERR; the grid
-- renders in roster order once all rows land (deterministic output).
local function build_cmd(name)
    local cmd = { vim.v.progpath, '--headless', '-u', 'NONE', '-l', SELF,
        name, '--row', '--parent', tostring(vim.uv.os_getpid()) }
    if CAP then
        -- (one unit per LAUNCH, so a retried row never meets its first run's failed unit; `--scope` EXECs the command,
        -- so the row's parent is still this process and its PDEATHSIG still fires)
        unit_seq = unit_seq + 1
        units[name] = ('cartograph-matrix-%d-%d-%s'):format(vim.uv.os_getpid(), unit_seq,
            (tostring(name):gsub('[^%w_.-]', '_')):sub(-80))
        local pre = vim.deepcopy(CAP_PROPS)
        table.insert(pre, 5, '--unit=' .. units[name])
        cmd = vim.list_extend(pre, cmd)
    end
    if opts.save then cmd[#cmd + 1] = '--save' end
    -- ★ THE ROW RUNS IN A CHILD, SO EVERY FLAG THAT CHANGES THE ROW MUST BE FORWARDED.
    -- Omitting this made `--file` a silent no-op: the parent trimmed the column list and
    -- printed a scoped-looking header while the child extracted the WHOLE corpus and
    -- compared it against the full pins — 410s, `nodes 9768`, and an `expr OK` that was a
    -- verdict about zig rather than about the one file asked for. A flag the parent
    -- understands and the child does not is worse than an unimplemented flag.
    if opts.file then
        cmd[#cmd + 1] = '--file'
        cmd[#cmd + 1] = opts.file
    end
    if opts.cols then
        cmd[#cmd + 1] = '--cols'
        cmd[#cmd + 1] = table.concat(colnames, ',')
    end
    return cmd
end

-- launch HEAVY (long-pole) corpora first — longest-processing-time-first keeps
-- the makespan ≈ the slowest single row instead of stranding v8 in the tail.
-- (render order stays the roster order below; results are keyed by name.)
local pending = {}
for _, n in ipairs(names) do if HEAVY[n] then pending[#pending + 1] = n end end
for _, n in ipairs(names) do if not HEAVY[n] then pending[#pending + 1] = n end end

-- MEMORY-AWARE admission: the scale extracts peak multiple GB (v8's par/dfpar
-- phase ~10 GB), so a flat JOBS count is NOT safe — two big corpora overlapping
-- exhausts RAM and silently loses their rows (observed: server+v8 both ERR'd at
-- jobs=4 flat, yet each passes solo). So gate on a memory budget too: admit a
-- corpus only if the in-flight budget_mb sum leaves room; the biggest always
-- runs via the running==0 escape. budget_mb (corpora.lua's ~2x-peak figure) is
-- the relative weight. At 0.5×RAM the biggest (v8, budget 7500) runs SOLO — its
-- real par/dfpar peak (~10 GB) is close to the machine ceiling, so nothing may
-- share with it — while server(3000)+mids still co-run and v8/server never
-- overlap (the pair that OOM'd). --mem-mb overrides.
-- ★ ADMISSION ONLY: nothing here limits a row once it runs — that is --cap-mb (CART-2151, the header).
local total_mb = (vim.uv.get_total_memory() or (8 * 2 ^ 30)) / 2 ^ 20
local MEM_BUDGET = opts.mem_mb or math.floor(total_mb * 0.5)
local function weight(name) return (reg[name] and reg[name].budget_mb) or (derived_weight(name)) end


local procs = {} -- name -> raw vim.SystemCompleted (parsed after the pool drains)
-- ★ `procs` IS SET IN on_exit, so its absence means "did not FINISH", not "did not START".
-- Conflating those is what printed "no process was started" for a row that was running at
-- that very moment. `launched` is the field that tells them apart.
local launched, timedout, hardkill, timers = {}, {}, {}, {}
local retried = {} -- name -> the FIRST death's signal, for a row run once more (CART-0408)
-- the signal that KILLED a row, or nil: the runner's own field, or a shell-style 128+n for KILL / TERM only — a 134
-- (an abort) is a crash of the code under test and stays an ERR
local function KILLED(proc)
    if not proc then return nil end
    if type(proc.signal) == 'number' and proc.signal ~= 0 then return proc.signal end
    if proc.code == 137 or proc.code == 143 then return proc.code - 128 end
    return nil
end
local running, finished, inflight_mb = 0, 0, 0
local function launch(name)
    running = running + 1
    launched[name] = true
    inflight_mb = inflight_mb + weight(name)
    -- on_exit runs in a fast context: only stash the raw result + a stderr tick
    -- (pure io/Lua, no vim API); all parsing/rendering happens after the wait
    local obj = vim.system(build_cmd(name), { text = true }, function (proc)
        running = running - 1
        inflight_mb = inflight_mb - weight(name)
        for _, t in ipairs(timers[name] or {}) do
            if not t:is_closing() then t:stop(); t:close() end
        end
        timers[name] = nil
        -- (killed by a signal WE did not send — not our deadline — and not yet retried: once more, at the front)
        local ksig = KILLED(proc)
        local u = units[name]
        if u then
            unit_settle(u)
            if ksig and not timedout[name] and unit_result(u) == 'oom-kill' then capped[name] = true end
            unit_reset(u)
        end
        if not opts.noretry and ksig and not timedout[name] and not retried[name] and not capped[name] then
            retried[name] = ksig
            table.insert(pending, 1, name)
            io.stderr:write(('  [retry] %s was killed by signal %d — running it once more\n'):format(name, proc.signal))
            return
        end
        procs[name] = proc
        finished = finished + 1
        io.stderr:write(('  [%d/%d] %s\n'):format(finished, #names, name))
    end)
    if TIMEOUT <= 0 then return end
    timers[name] = {}
    -- uv timers, not vim.system's `timeout`, for the reason argued above. Both steps are
    -- guarded on `procs[name]`: a row that finished normally is never signalled, and the
    -- handles are closed from on_exit so a completed row leaves nothing armed.
    local function at(sec, fn)
        local t = assert(vim.uv.new_timer())
        table.insert(timers[name], t)
        t:start(sec * 1000, 0, function ()
            if not t:is_closing() then t:stop(); t:close() end
            if procs[name] then return end
            fn()
        end)
    end
    at(TIMEOUT, function ()
        timedout[name] = true
        pcall(function () obj:kill(15) end)
    end)
    at(TIMEOUT + GRACE, function ()
        hardkill[name] = true
        pcall(function () obj:kill(9) end)
        -- (under a cap the whole scope goes: the row's `par` child and its workers with it)
        if units[name] then
            os.execute(('systemctl --user kill --signal=KILL %s >/dev/null 2>&1'):format(shq(units[name] .. '.scope')))
        end
    end)
end
-- pump: keep the pool full under BOTH the job count and the memory budget,
-- scanning past a corpus that doesn't fit so it never head-of-line-blocks a
-- smaller one behind it. Relaunches from the wait callback as slots/RAM free.
-- ★ THE ROW DEADLINE MUST BE THE BINDING CLOCK, so the pool's wait is DERIVED from it
-- rather than left at a flat four hours. 31 rows at jobs 4, each hitting a 2400 s deadline,
-- is ~5.2 h of makespan: a flat 4 h would expire FIRST and truncate live rows into exactly
-- the stall the deadline was added to remove — the pool cutting in ahead of the per-row
-- clock is the same bug wearing the other clock's coat.
local POOL_WAIT = math.max(3600 * 1000 * 4,
    TIMEOUT > 0 and (math.ceil(#names / JOBS) + 1) * TIMEOUT * 1000 or 0)
vim.wait(POOL_WAIT, function ()
    while running < JOBS and #pending > 0 do
        local pick
        if running == 0 then
            pick = 1 -- always run at least one, even if it alone exceeds budget
        else
            for i, name in ipairs(pending) do
                if inflight_mb + weight(name) <= MEM_BUDGET then pick = i; break end
            end
        end
        if not pick then break end -- nothing fits now; wait for a slot to free
        launch(table.remove(pending, pick))
    end
    return finished >= #names
end, 25)

local anyfail, anysoft, anydied = false, false, false
local details = {}
local parselines = {} -- the folded census log (see below the grid)
local liverows = {} -- every completed row, for the oracle-liveness collector (CART-1927)
for _, name in ipairs(names) do
    io.stdout:write(('%-' .. W .. 's '):format(name)); io.stdout:flush()
    local proc = procs[name]
    local res
    for line in ((proc and proc.stdout) or ''):gmatch('[^\n]+') do
        local j = line:match('^@@MATRIX (.+)$')
        if j then
            local okj, t = pcall(vim.json.decode, j)
            if okj then res = t end
        end
    end
    if not res then
        -- ★ "row process failed (code 0)" IS A SELF-CONTRADICTION, and it was the printed
        -- text for the case that matters most (CART-0423): the child EXITED CLEANLY and
        -- emitted no @@MATRIX line. That is a REPORTING failure, not a crash, and it reads
        -- completely differently — a crash has a stack, this has a silence. Name the three
        -- states apart, and say the code is a SIGNAL when it looks like one, because a
        -- 137 that prints as "137" is one lookup away from being understood and a 137 that
        -- prints as "failed" is not.
        local code, sig = proc and proc.code, proc and proc.signal
        local why, died
        -- ★★ `code` ALONE LAUNDERS A KILL INTO A CLEAN EXIT. A row child SIGKILLed by the
        -- OOM killer or a deadline arrives here with signal=9 and code=0, so the first
        -- version of this branch printed "exited 0 but emitted no @@MATRIX line — a
        -- REPORTING failure, not a crash" for a process that had been SHOT. That sentence
        -- was true about what the parent SAW and false about what happened.
        -- ★ Read the SIGNAL first, always: it is the only field that distinguishes "the
        -- child chose to stop" from "the child was stopped". Third layer in this one
        -- ticket to lose a death on the way to a reader — after `$?` through a pipe and a
        -- sweep harness with no rc column — and the lesson each time is the same: BEFORE
        -- improving how a status is printed, check that the status is TRUE, or the better
        -- message just states the wrong thing more clearly.
        -- ★ THE DEADLINE BRANCH GOES ABOVE THE SIGNAL BRANCH, and it reads OUR OWN FLAG
        -- rather than the child's exit status. A row we hard-killed arrives as code 0 /
        -- signal 9 — identical to an OOM kill — so the signal-first branch below, correct
        -- for everything else, would report a deadline as "KILLED by signal 9 — a timeout
        -- or an OOM looks like this". It does. And here we are the ones who know which.
        died = not proc or timedout[name] or KILLED(proc) ~= nil
        if not proc then
            why = launched[name]
                and ('the row was LAUNCHED and was STILL RUNNING when the pool deadline'
                    .. ' expired — it was not killed and no result was ever collected')
                or ('the row was NEVER LAUNCHED — it was still queued when the pool'
                    .. ' deadline expired')
        elseif capped[name] then
            why = ('the row was KILLED BY THE MEMORY CAP: its cgroup (row + `par` child + workers) passed --cap-mb %d'
                .. ' MiB and the kernel OOM-killed it (systemd Result=oom-kill) — no verdict about the code; it needs'
                .. ' more than the cap, so it is not retried'):format(CAP)
        elseif timedout[name] then
            why = ('the row hit its %ds DEADLINE (--timeout) and was %s — it did not FAIL,'
                .. ' it never finished (code %s, signal %s)'):format(TIMEOUT,
                    hardkill[name] and ('SIGKILLed %ds later, having ignored the TERM')
                        :format(GRACE) or 'terminated',
                    tostring(code), tostring(sig))
        elseif type(sig) == 'number' and sig ~= 0 then
            why = ('the row process was KILLED by signal %d — a timeout or an OOM looks'
                .. ' like this, and it is NOT a clean exit however `code` reads'):format(sig)
        elseif type(code) == 'number' and code > 128 then
            why = ('the row process was KILLED by signal %d (exit %d)'):format(code - 128, code)
        elseif code == 0 then
            why = 'the row process exited 0 (signal 0) but emitted no @@MATRIX line — it'
                .. ' really did run and say nothing, which is a REPORTING failure'
        else why = ('the row process exited %s'):format(tostring(code)) end
        res = { corpus = name, died = died or nil, capped = capped[name] or nil, err = why .. (proc and proc.stderr and #proc.stderr > 0
            and ': ' .. proc.stderr:sub(-400) or '') }
    end

    -- ★ THE EDGE THE OWNED ESCALATION CREATES: the deadline fired, TERM was sent, and the
    -- row finished and REPORTED inside the grace window anyway. Its numbers are a completed
    -- row's and are fine — but it overran a limit this run declared, and a green cell would
    -- be the only trace. Say it, and make the run soft-fail so the exit code carries it.
    if timedout[name] and res and not res.err then
        details[#details + 1] = { name, { ('★ the %ds DEADLINE fired for this row, which then'
            .. ' finished and reported inside the %ds grace window — the cells below are a'
            .. ' COMPLETED row\'s, but it overran the limit this run declared')
            :format(TIMEOUT, GRACE) } }
        anysoft = true
    end

    -- (a row run twice: said beside it, whatever the second run did)
    if retried[name] then
        details[#details + 1] = { name, { ('★ RETRIED: the first run was killed by signal %d (not this run\'s'
            .. ' deadline) and the row was run once more — %s'):format(retried[name],
                res.died and 'it died again' or 'these cells are the SECOND run\'s') } }
        anysoft = true
    end
    if res.skip then
        io.stdout:write(('%7s SKIP: %s\n'):format('', res.skip))
        anysoft = true
    elseif res.died then
        -- (a row that never finished says nothing about the code: INCONCLUSIVE, not FAIL — CART-0408)
        io.stdout:write(('%7s %s\n'):format('', res.capped and 'CAPPED' or 'DIED'))
        details[#details + 1] = { name, { res.err } }
        anydied = true
    elseif res.err then
        io.stdout:write(('%7s ERR\n'):format(''))
        details[#details + 1] = { name, { res.err } }
        anyfail = true
    else
        local line = { ('%6.1fs'):format(res.wall or 0) }
        local rowdet = {}
        for _, col in ipairs(colnames) do
            local cellr = res.cells[col]
            local s = cellr and cellr.s or '?'
            line[#line + 1] = ('%-6s'):format(s)
            if s == 'FAIL' or s == '?' then anyfail = true end
            if s == 'NOBASE' or s == '~' then anysoft = true end
            if cellr and cellr.d and s ~= 'OK' and s ~= '--' then
                rowdet[#rowdet + 1] = col .. ':'
                for _, l in ipairs(cellr.d) do
                    rowdet[#rowdet + 1] = '  ' .. l
                end
            end
        end
        io.stdout:write(table.concat(line, ' ') .. '\n')
        liverows[#liverows + 1] = res
        if res.parse then parselines[#parselines + 1] = { name, res.parse } end
        if #rowdet > 0 then
            if res.info then rowdet[#rowdet + 1] = res.info end
            details[#details + 1] = { name, rowdet }
        end
    end
end

for _, d in ipairs(details) do
    say('')
    say(d[1] .. ':')
    for _, l in ipairs(d[2]) do say('  ' .. l) end
end

-- ── ORACLE LIVENESS (CART-1927): one line per oracle, from the population every cell states — tools/liveness.lua ─────
if #liverows > 0 then
    local lines, soft = dofile(here .. '/liveness.lua').render(liverows, colnames)
    say('')
    for _, l in ipairs(lines) do say(l) end
    if soft then anysoft = true end
end

-- ── the parse-cache reuse log (CART-0429) ───────────────────────────────────────────────
--
-- The second half of the folded harness. ★ IT PRINTS UNCONDITIONALLY, AND THAT IS THE FOLD:
-- the details section above suppresses a cell's detail when the cell is OK, so hanging this
-- off the `expr` column's detail lines would have hidden it on exactly the green rows the
-- old harness showed it on — a fold that only reports when something else is already red is
-- a drop wearing a fold's name.
--
-- ★ REPORTED, NOT GATED, and deliberately: `miss` IS the parse count, so the by-file walk's
-- claim is that it tracks the FILE count — but a miss also happens once per SUBJECT in a
-- file that fails to parse (`expr.parse_root` counts the miss before its pcall and caches
-- nothing on failure). The same two numbers therefore mean "the grouping regressed" and
-- "this corpus has an unparseable file", so a threshold here would be an invention. What
-- makes it worth printing at all is that the census output is IDENTICAL under both — the
-- performance defect that cost four corpora their census for months is invisible to every
-- verdict in this grid, and visible in this one line.
if #parselines > 0 then
    say('')
    say('parse cache (expr column) — `miss` IS the parse count; the by-file walk\'s claim'
        .. ' is that it tracks FILES:')
    for _, e in ipairs(parselines) do
        local pp = e[2]
        say(('  %-' .. W .. 's %7d hit %6d miss (%d shared) over %5d file(s)  %5.1f%% reuse%s'):format(
            e[1], pp.hit or 0, pp.miss or 0, pp.shared or 0, pp.files or 0,
            100 * (pp.hit or 0) / math.max(1, (pp.hit or 0) + (pp.miss or 0)),
            (pp.nofile or 0) > 0
                and (' · %d subject(s) with no file'):format(pp.nofile) or ''))
    end
end

say('')
say('MATRIX: ' .. (anyfail and 'FAIL' or anydied and 'INCONCLUSIVE — a row DIED, so the sweep has no verdict for it'
    or anysoft and 'PASS (with notes)' or 'PASS'))
os.exit(anyfail and 1 or anydied and 3 or (anysoft and 2 or 0))
