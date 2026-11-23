-- Plugin configuration. Keys are one flat table so any binding can be remapped
-- for a different layout (dvorak, colemak) without touching pane code:
--
--   require('cartograph').setup { keys = { jump = '<C-j>', back = '<C-h>' } }
--
-- Defaults assume qwerty and reuse standard vim idioms (tags, jumplist, gf).

local M = {}

-- clangd resolution for C/C++ directory opens: tree-sitter builds the
-- skeleton, a headless clangd session proves the call edges. `false`
-- disables; clangd_bin overrides binary discovery (PATH, ~/.local/bin).
M.clangd = true
M.clangd_bin = nil
-- where compile_commands.json lives (a dir or the file). nil = auto-discover
-- (project root, then build*/cmake-build*/out* dirs). Without it clangd has
-- no include paths/defines and degrades to open-file resolution.
M.clangd_compile_commands = nil

-- STOCK lua-language-server as the lua oracle: references per ~-marked
-- def, intersected with known call sites — upgrades what it can prove,
-- refutes wrong guesses, leaves the rest ~. `false` disables;
-- luals_bin overrides binary discovery.
M.luals = true
M.luals_bin = nil

-- the proven template algebra, which settles structural questions the counting
-- heuristic can only bound. `false` disables it — the consumers then render
-- their `unavailable` rung, which is the only way that path is still reachable.
-- ★ VENDORED 2026-09-13 (CART-0912): the algebra is cartograph's own code at
-- `cartograph.algebra.core` and is no longer loaded from anywhere. `false` is
-- therefore the only setting that changes behaviour.
-- ⚠ `algebra_path` / $CARTOGRAPH_ALGEBRA NO LONGER SELECT WHAT IS LOADED. They
-- name the DONOR the copy came from, and their only readers are the drift fence
-- (`tools/vendordrift.lua`) and the absorption ledger — both of which read that
-- file as TEXT. Nothing `dofile`s it any more, so the execution hazard the old
-- note warned about is gone rather than merely managed; the declared-source
-- rule still governs the path because a reader is still a reader.
M.algebra = true
-- Token-provider dialect OPTIONS (CART-2183), off unless set: { forth = { cross = true } } switches on gforth's
-- cross-compiler definers (`Cond:`, `Builder`, `Code:`, `Label`, `Doer:`) for a cross-compiled Forth tree.
M.token_dialect_options = nil
M.algebra_path = nil

-- go-to-def into an environment profile's source (RBS/stdlib): overrides the
-- root the profile's distilled symbol locations are relative to. nil = use the
-- artifact's root (now a NAME resolved on this host: source_roots below, CART-2278); when neither resolves to a
-- readable file, go-to-def on a minted profile symbol is an honest frontier (never a fabricated location).
M.rbs_root = nil

-- where a profile's SOURCE ROOT lives on this host, by name (CART-2278): a shipped profile records `root:<name>`, never
-- the distilling machine's path. Unset names are discovered from an install where one can be (nvim-runtime,
-- luals-meta, otp-lib, zig-std, rbs); 'wow-api' (a vscode-wow-api checkout's Annotations/Core) and
-- 'gem-rbs-collection' (its gems/ dir) come only from here. e.g. { ['zig-std'] = '~/git/zig/lib/std' }
M.source_roots = {}

-- where an installed PACKAGE ECOSYSTEM lives, keyed by ecosystem name — the roots
-- spec/ecosystem/<name>.lua declares candidates for. An override always wins over
-- autodetection, and for a root the spec marks `derivable = false` it is the ONLY
-- way the root can be known: measured, Factorio's install is absent from every
-- standard location on a machine that has the game's user dir, so guessing would
-- hand back a mods directory and silently no base/core data. nil = autodetect the
-- ones that are derivable and REPORT the rest as unspecified (:CartographRoster
-- says which, and how each was established).
--   setup{ ecosystem_roots = { ['lua-factorio'] = { install = '/games/Factorio' } } }
M.ecosystem_roots = nil

-- cross-language bindings (string-key dispatch boundaries); nil = the
-- defaults in cartograph/xlang.lua (chromium WebUI, guile gsubr,
-- lua_register). Add your own: { export = { verb, name = argN },
-- import = { verb, name = argN } | { any_call = true } }.
M.bindings = nil

-- minified bundles (*.min.js): true = keep them as opaque frontier modules
-- (visible in the files view; descending an unresolved call reaches into
-- them by text search); false = invisible, as if they don't exist
M.unparsed = true

-- human dispatch declarations: pins name the target of a dynamic call
-- site the analysis can't resolve. 1-based lines, target by function name.
--   setup{ pins = { { file = 'src/hooks.php', line = 88, to = 'my_handler' } } }
M.pins = nil

-- SCOPED SETTINGS: a deliberate exception to what cartograph derives, for one part of the world. User rule
-- (2026-09-26): "I'll choose derivation over a hand-maintained list almost every time. The only exceptions to the
-- rule is when I want it there, expressed through scoped configuration." So a derived answer is the default
-- everywhere, and an override is keyed by the SCOPE it applies to — a dir, a file, or a QUERY — looked up by the
-- subject that needs it: M.at(subject, key) (the most specific containing scope wins; two that disagree are
-- AMBIGUOUS; a key no scope sets falls back to the global setting of that name). See "POLICY OVER VIEWS" below.
--   setup{ scoped = { ['/home/me/work/brotardcast/ejabberd'] = { behaviour_suppliers = 'otp' } } }
-- Keys read today:
--   behaviour_suppliers  'derived' (default: every supplier the runtime proves — OTP's own applications and
--                        libraries installed into it, each named in the alibi) | 'otp' (only applications the OTP
--                        installer shipped, per the runtime's releases/<rel>/installed_application_versions)
--   exclude              directory NAMES excluded under that scope (read per directory the walk enters)
--   entrypoints          entry-point patterns for files under that scope (store.classify; a real disagreement
--                        between two covering scopes classifies the file `ambiguous`, never `orphan`)
--   program              the PROGRAM the files under that scope belong to — a name (they share one globals table and
--                        string library with each other, apart from the rest) or 'per-file' (each its own); unset:
--                        one program for the whole tree (cartograph.programs, CART-1737 — :CartographShapes explains)
--   tactic_overrides     { ['<tactic>'] = { use = 'sha256:<project file>', over = 'sha256:<built-in>' } }: run the
--                        project's .cartograph/tactics/<tactic>.lua INSTEAD of the built-in one. Your explicit choice,
--                        for that exact pair of texts — either side changing voids it (the refusal prints the entry)
--   entry_contracts      { { id, module = '<require name>' | site = 'file:line:col', clauses = { 'no-write' [,
--                        'no-callback'] }, src = '<where the promise comes from>', says? } … }: declared promises about
--                        the UNKNOWN CODE a file under that scope hands values to (flowtype M.contracts, CART-1861) —
--                        what it is handed does not escape there; every answer it makes whole stands on it
--                        (R.assumes), and `toolbelt.lua run entry-contracts <root>` is the ledger. A bad record, or two
--                        scopes that disagree on a file's list, is an error, never ignored
M.scoped = nil

-- registry auto-discovery (Greenspun detection): verbs that register
-- callables under string keys are found and linked without configuration
M.discover = true

-- factorio PROJECTION surface (cartograph.textplates): write the browser
-- view into a running Factorio world as text plates via an MCP server that
-- exposes a `run_lua` tool (FactoMCP). `cmd` spawns the server; `env` is
-- optional (omit to inherit nvim's, so exported RCON_* reach the child).
-- anchor/material/surface tune the projection; :CartographProject drives it,
-- :CartographProject! re-projects live on navigation. nil = not configured.
--   setup{ factorio = { cmd = { 'python', '/path/FactoMCP/server.py' },
--     surface = 'nauvis', anchor = { x = 300, y = -300 }, material = 'gold' } }
M.factorio = nil

-- live refresh: re-extract a saved file and splice it into the graph
-- (tree-sitter graphs only; frozen while changes are staged)
M.refresh = true

-- extra directory NAMES to exclude from extraction (vendored deps the
-- defaults don't know: setup{ exclude = { 'warpc', 'go_templates' } })
M.exclude = {}

-- incremental open: persist the raw graph per project root; the next
-- open re-extracts only files whose stamps changed and relinks. false =
-- always extract cold. cache_max_diff: above this many changed files a
-- warm open steps aside for the parallel cold path (nil = auto,
-- ≈ total files / workers — the break-even where cold's parallelism
-- beats warm's sequential splice).
M.cache = true
M.cache_max_diff = nil

-- RESIDENT columnar call-store (record-fold arc, brick 3). When true, store
-- ingest replaces `data.calls` (the record-table array) with callcols.view —
-- the heavy syntactic fields ride u32 columns, the rest a per-row residual, and
-- callrec.each/get/set route through the proxy transparently. Default off: the
-- swap is behaviour-faithful (tools/callgate.lua gates callcols.view == records
-- over every corpus) but the OWNER layer (fold/cache/argv/at) still reads raw
-- records, so flipping this on is gated on the owner migration (tools/callmigrate.lua).
-- Env override CARTOGRAPH_CALLCOLS=1 flips it on for a whole run so the suite +
-- gates validate the LIVE path without a setup{} call.
M.callcols_store = vim.env.CARTOGRAPH_CALLCOLS == '1'

-- RESIDENT columnar NODE / EDGE stores (record-fold arc, the node/edge twins of
-- callcols). Same contract: store ingest replaces data.nodes / data.edges with
-- nodecols.view / edgecols.view and rebuilds their indexes over the proxies.
-- Default off + gated independently so bring-up isolates failures (a covered-
-- field write or a pairs() over a proxy asserts loudly — the discovery seam).
-- Env CARTOGRAPH_NODECOLS=1 / CARTOGRAPH_EDGECOLS=1 for a whole run.
M.nodecols_store = vim.env.CARTOGRAPH_NODECOLS == '1'
M.edgecols_store = vim.env.CARTOGRAPH_EDGECOLS == '1'

-- record-fold PEAK arc, step 2-live: the parallel parent folds worker chunks
-- into the columnar rescols store as they arrive (never building the full call-
-- record array at the merge peak) and hands back data._callstore for index-form
-- audit/relink. The record-based consumers (store.ingest, gate --parallel) that
-- run OUTSIDE the measured extract window materialize it back. Env
-- CARTOGRAPH_MERGECOLS=1. Default off (experimental; peak.lua --parallel measures it).
M.merge_callstore = vim.env.CARTOGRAPH_MERGECOLS == '1'

-- WORKER FOLD-EMIT (fat-record peak, [[cartograph-thin-index]] fix B / multi-store collect):
-- each worker FOLDS its own chunk's df/flow (in the worker process) and ships the columnar
-- store ONCE (chunk._dfcol/_flowcol) with nodes detached, instead of shipping fat raw
-- records for the PARENT to fold. The parent re-attaches (df/flow.attach) and COLLECTS —
-- nodes keep per-chunk stores (reads resolve via each node's own n._df). Confines the df/flow
-- fat to worker processes → the parent peak loses the whole fold transient; smaller IPC.
-- Graph-identical (per-node stores; f2graphdet), bloat-safe on disk (fix A materializes raw).
-- Env CARTOGRAPH_WORKERFOLD=1. Default off — the peak isn't binding, this is a MEASURED lever
-- (peak.lua --parallel + f2determ/f2graphdet across the strategy matrix).
M.merge_worker_fold = vim.env.CARTOGRAPH_WORKERFOLD == '1'

-- FEDERATED RESOLVE (F2 step 3b, [[cartograph-band-federation]]): M.relink resolves off the
-- LIGHT symbol table (ts.build_symtab — compact stubs {id,kind,file,name,ret,retclass,arrow,
-- exported,cbarg}, none of flow/df) instead of the full-node build_index. The correctness
-- milestone: resolution reads only light fields (audited), so the graph must be per-item
-- IDENTICAL (gate --parallel is the oracle). Env CARTOGRAPH_FEDERATED=1. Default off — the
-- peak DROP needs detail streamed off residency (step 3c); this proves resolution is faithful.
M.federated_resolve = vim.env.CARTOGRAPH_FEDERATED == '1'

-- EFFECTS BY FLOW (CART-1621): effects ask cartograph.flowtype — an inclusion points-to analysis — what reaches an
-- AMBIGUOUS call's receiver, before joining every same-named candidate: the one function (or the few) that flows
-- there, or the type (`string`). The answer is a premise, hedged (~) like the join. Env CARTOGRAPH_EFFECTS_FLOW=1.
-- Default off: the analysis is ~23 s and ~650 MB over an extraction on lua/cartograph (measured 2026-10-10)
M.effects_flow = vim.env.CARTOGRAPH_EFFECTS_FLOW == '1'
-- FLOW LINKS (CART-1715 step 1, cartograph.flowlinks): a Lua call no BINDING links takes its link from flowtype's callee
-- set instead of the name join — one whole function: a confirmed edge; partial: ~; a set: refused with flow's
-- candidates; nothing: refused, the name join's pick kept as a candidate. Off by default while it is measured
-- (env CARTOGRAPH_FLOW_LINKS=1). Costs one flowtype solve per graph.
M.flow_links = vim.env.CARTOGRAPH_FLOW_LINKS == '1'

-- INCREMENTAL REFRESH (CART-1439, EARLY CUTOFF): a save whose files keep their INTERFACE re-resolves only the calls
-- that edit can change (ts.relink opts.only). ACCEPTED by the refresh-parity oracle on 122 real edits of our tree: the
-- graph equals the full refresh's after every step; the 88 cutoff saves 1.28 -> 0.99 s. ON BY DEFAULT since the oracle
-- ran on four more languages' histories (2026-10-05): java spring-petclinic 144 edits, go hugo 34, python django-oscar
-- 64, typescript typescript-language-server 124 — equal at every step, every changed file reported dirty. Off:
-- setup{ incremental_refresh = false } or env CARTOGRAPH_INCREMENTAL=0.
M.incremental_refresh = vim.env.CARTOGRAPH_INCREMENTAL ~= '0'

-- parallel cold extraction: worker processes parse file slices while the
-- browser opens immediately and fills in as chunks arrive. Kicks in at
-- parallel_threshold files; workers defaults to cores-1 (capped at 8).
-- WIDER THAN ITS NAME: both knobs also gate the WARM streamed open, which
-- forks no processes and extracts nothing — cache.warm_streamable returns
-- false when parallel == false or the roster is under parallel_threshold,
-- and init.lua then takes the synchronous cache.open, decoding every shard
-- on the main loop. So `parallel = false` to stop cartograph forking nvim
-- buys a blocking whole-cache decode on every warm open of a large repo.
-- (kb note: parallel-false-kills-warm-streaming)
M.parallel = true
M.parallel_threshold = 300
M.workers = nil
-- profile the streaming open: report P50/P90/P95/P99 of the main-loop stalls
-- (chunk merges + progressive re-ingests) at completion. The summary is always
-- stashed on `require('cartograph.parallel')._last_stalls`; this surfaces it.
M.profile = false

-- ascending (h) in the symbols pane: does the source pane follow the view
-- you land on IMMEDIATELY, or keep showing where you were until you MOVE?
-- Default TRUE — ascend and both panes agree at once. It shipped false, on the
-- theory that h is a cheap "peek up" and the body you came from is what you
-- still want to read; USE SAID OTHERWISE (CART-0473). The panes disagreed for
-- one keystroke and every ascent made you remember which of the two states you
-- were in, which is a worse tax than the re-render it saved.
-- false = keep the peek: the descended body stays until the first j/k.
M.sync_on_ascend = true

-- cross-link code's SQL entities to a live database's tables:
-- { source = '<mcp name>', prefix = 'wp_'? } (prefix auto-detects)
M.db = nil

-- RENDER a helmfile's `.gotmpl` values layers with helmfile itself during the post-pass (CART-1318). Off by default
-- (CART-1919): helmfile templates can exec commands and read files, so rendering RUNS what the analysed repo says, as
-- you, with only the network cut. Turn it on for a repo you trust; off, a templated layer is a lower bound, and
-- helmfile_releases says why it was not rendered.
M.helmfile_render = vim.env.CARTOGRAPH_HELMFILE_RENDER == '1'

-- YOUR OWN lint rules, run beside the built-in ones by :CartographLint, :CartographLintSigns and the agent's
-- lint_run (CART-0127). A list of { name, run = function (store) -> { {file, line, message, col?}, … },
-- severity?, quantifier?, closed_over?, disposition? } — the shape and the defaults are in cartograph/lint.lua.
-- An invalid rule, or one whose run() raises, is reported and the others still run.
M.lints = nil

-- MCP graph sources: open 'mcp://name' to pull a neutral-schema graph
-- from the named server's tool (default tool name: 'graph')
--   setup{ mcp = { game = { cmd = { 'my-mcp-server' }, tool = 'graph' } } }
M.mcp = nil

-- the live oracle (:CartographLive): queries a RUNNING system over MCP
-- and diffs it against the static model. Entirely project config — what
-- to ask and how to read the answer is your system's shape, so there is
-- no default. See examples/factorio.lua for a complete wiring.
M.live = nil

-- the symbols pane's TEXT BUDGET, in columns — NOT the window width. The gutter
-- (line numbers + the marker column) sits outside it, so the window is sized to
-- budget + gutter at layout time. This is the number the row renderers honour:
-- a row carries ONE identity and that identity must FIT, because a clipped row
-- is a row that lies (nvim cuts it with no marker, `wrap` off). Whatever cannot
-- fit is detail, and detail belongs somewhere else — hover, the source pane, or
-- behind a descend. Measured before this existed: 28 of 35 file rows clipped at
-- 30 columns, and the per-file symbol COUNT was the first thing to go.
M.symbols_width = 30

M.keys = {
    -- navigation
    pivot      = '<CR>',    -- re-root on / expand this entry (like descend)
    jump       = '<C-]>',   -- source: go to the callee under the cursor (tags idiom)
    back       = '<C-o>',   -- jumplist back
    back_alt   = '<C-t>',   -- also back (tag-pop idiom; works where <C-o> may be taken)
    forward    = '<C-i>',   -- jumplist forward (bound only where <Tab> isn't the lens)
    open_file  = 'gf',      -- open the real file here
    refresh    = '<C-l>',   -- vim's redraw; also re-samples the live altitude's values (CART-2088)
    ascend     = 'h',       -- symbols: zoom out (function -> file -> file tree);
    descend    = 'l',       -- symbols: zoom in — h/l are free in a linear list
                            -- (<CR> also descends, like the tree's pivot)
    -- h is HISTORY, H is CONTAINMENT. h returns the way you came (one press per
    -- descent, however many altitudes that descent crossed); H breaks off the
    -- trail and goes up by what ENCLOSES this — from a use inside an `if`, that
    -- `if`'s row in its function. It takes vim's H (top of screen) in THIS PANE
    -- ONLY, where the rows are an altitude and not a screenful; false gives it back.
    ascend_structural = 'H',
    down       = 'j',       -- symbols: next row; at a block's last row it steps
    up         = 'k',       -- OUT to the parent (and k mirrors upward)
    cycle      = '<Tab>',   -- symbols: cycle the altitude's lens / files view mode
    cycle_back = '<S-Tab>',
    close      = 'q',
    -- staging (symbols pane)
    cut        = 'dd',
    cut_visual = 'd',
    paste      = 'p',
    unstage    = 'u',
    -- node MARKS (symbols pane): the ONE working-set-adjacent thing that IS a
    -- vim idiom — `m{a-z}` remembers the node under the cursor, `` `{a-z} ``
    -- jumps (pivots) to it and records the jumplist, exactly like vim marks
    -- but keyed by NODE, not line. Meaning matches vim, so it keeps the key.
    set_mark   = 'm',
    goto_mark  = '`',
    -- GRAPH OPERATIONS with NO vim idiom (a reachability cone, a curated
    -- working-set bag) do NOT squat on a vim key. They ship as COMMANDS
    -- (:CartographMark / :CartographWorkingSet / :CartographCone) and are
    -- UNBOUND by default so we never clobber vim (`m` marks, `M` middle-of-
    -- screen). Bind your own leader keys — e.g.:
    --   setup{ keys = { mark = ',m', set_view = ',M', set_next = ']w',
    --     set_prev = '[w', cone_in = ',c', cone_out = ',C' } }
    mark       = false,     -- toggle the cursor row in the working set
    set_view   = false,     -- the working-set altitude
    set_next   = false,     -- cycle working-set members
    set_prev   = false,
    cone_in    = false,     -- cone: ancestors (what REACHES this)
    cone_out   = false,     -- cone: descendants (what this REACHES)
    -- The NAME PICK labels every name on the row and jumps to the one you press.
    -- UNBOUND for the same reason as the four above: it is not a vim verb, and the
    -- browser's own verb for "go to this name" is already `descend` with the cursor
    -- ON the name. The pick is for the rows where that cannot work -- a flattened
    -- summary row, where the names are not at their source columns -- and for
    -- reaching a name without moving the cursor onto it first. Bind it if you want
    -- it: setup{ keys = { pick = ',n' } }
    pick       = false,
}

--- The label alphabet for the row-local name pick, in order. DIGITS FIRST on
--- purpose: they occupy the same physical keys on qwerty and on programmer dvorak,
--- and a measured p90 of 9 names per line means the digits alone answer nine rows
--- in ten. Letters carry the tail (max measured: 28 names on one line).
M.pick_labels = '123456789abcdefghijklmnopqrstuvwxyz'

-- THE AXIS BAND on a subject's altitude (CART-0482). Every declared axis gets a
-- row naming the relation and carrying its count — the shape that won the A/B
-- outright; the one-aggregate-door alternative hid every count behind a keypress.
--   'default' the cheap axes only, plus a row saying how many are held back and
--             which. The line is `walk` (a count that costs a traversal), not
--             taste: measured 6.08 ms vs 4.49 ms per render on mantis.
--   'all'     every axis of the subject, always.
--   false     no axis rows at all — they spend rows the statements also want, so
--             "none" has to be sayable. The axis altitude stays reachable.
-- This is the band's INITIAL width; the toggle row switches it live, and the
-- value is read at render time, so setting it by hand and redrawing also works.
M.axes = 'default'

-- Entry points: files EXPECTED to have no inbound require (a runtime loads
-- them directly). They classify as 'entry' (▶) instead of 'orphan' (○ — the
-- warning), and sort first among the include tree's roots. Lua patterns,
-- matched against the workspace-relative path. Framework lifecycles are
-- project config — see examples/ (factorio.lua lists the mod lifecycle).
M.entrypoints = {
    'main%.[%w]+$',
}

-- FSM adapter: the ~20 lines of domain semantics a generic analysis
-- cannot infer — WHICH data table is the transition spec, which maps
-- state -> subscriptions, which table holds the callbacks, and the
-- register verb. nil = shape autodetection only ({name,from,to} tables).
-- See examples/factorio.lua for a filled-in adapter.
M.fsm = nil

-- project-shape detection (see cartograph/shapes.lua): marker files at
-- the root preset INERT analysis hints — entry points, excludes —
-- never runtime dialing. false disables; :CartographShapes explains.
M.shapes = true

-- which keys the USER set via setup{} — shape presets never override
-- an explicit choice (shapes.lua consults this)
M.user_set = {}

--- Merge user options (called from cartograph.setup). `keys` merges
--- per-binding; every other field replaces its default.
function M.apply(opts)
    for k, v in pairs(opts or {}) do
        if k == 'keys' then
            for kk, vv in pairs(v) do M.keys[kk] = vv end
        elseif k ~= 'apply' and k ~= 'user_set' then
            M[k] = v
        end
        M.user_set[k] = true
    end
end

-- ── POLICY OVER VIEWS (CART-1120, CART-1160 step 6) ─────────────────────────────
-- A scoped entry is (scope, key, value). `scoped` holds two forms, both user-side (setup{}; the tree never supplies):
--   scoped = {
--       ['/abs/dir'] = { key = value, ... },                          a DIR anchor (a path to a FILE is a FILE anchor)
--       { query = function (path) return ... end, name = 'hrl', values = { key = value } },   a QUERY: re-derived on
--       { dir = '/abs/dir', values = { ... } }, { file = '/abs/f', values = { ... } },          every read
--   }
-- The lookup is by the SUBJECT that needs the answer (a file, a directory, a tree root), not by the analysis root.
-- ★ PRECEDENCE BY CONTAINMENT: among the entries whose scope contains the subject and set the key, a SUBSET beats
-- its superset (longest-prefix is the special case of nested dirs). Containment of a QUERY is EXTENSIONAL: over the
-- files of the loaded graph, Q ⊆ S when every file Q selects lies in S — derived, never declared; with no graph it is
-- unknown. ★ When the most specific entries DISAGREE (neither contains the other), the answer is AMBIGUOUS: both are
-- reported, none is picked (pairs() order used to pick silently).
-- ★ PROVENANCE: every answer says which entry decided it — `scoped:<scope>`, `global`, or AMBIGUOUS with the entries.

local function abs(p) return (vim.fn.fnamemodify(vim.fn.expand(p), ':p'):gsub('/+$', '')) end

--- the scoped entries, normalized: { { kind = 'dir'|'file'|'query', at?, query?, name, values } }
function M.scoped_entries()
    local out = {}
    if type(M.scoped) ~= 'table' then return out end
    for k, t in pairs(M.scoped) do
        if type(k) == 'string' and type(t) == 'table' then
            local a = abs(k)
            local kind = (vim.fn.isdirectory(a) == 0 and vim.fn.filereadable(a) == 1) and 'file' or 'dir'
            out[#out + 1] = { kind = kind, at = a, name = kind .. ':' .. a, values = t }
        end
    end
    for _, e in ipairs(M.scoped) do
        if type(e) == 'table' and type(e.values) == 'table' then
            if type(e.query) == 'function' then
                out[#out + 1] = { kind = 'query', query = e.query, name = 'query:' .. tostring(e.name or '?'), values = e.values }
            elseif e.dir or e.file then
                local a = abs(e.dir or e.file)
                out[#out + 1] = { kind = e.dir and 'dir' or 'file', at = a, name = (e.dir and 'dir:' or 'file:') .. a, values = e.values }
            end
        end
    end
    table.sort(out, function (a, b) return a.name < b.name end)
    return out
end

--- does scope `e` hold the path `p`?
local function holds(e, p)
    if e.kind == 'query' then local ok, r = pcall(e.query, p); return ok and r and true or false end
    if e.kind == 'file' then return p == e.at end
    return p == e.at or p:sub(1, #e.at + 1) == e.at .. '/'
end

--- the files of the loaded graph, absolute — the universe a QUERY's containment is measured over (nil: no graph)
local function universe()
    local store = package.loaded['cartograph.store']
    local data = store and store.data
    -- the file roster is the STORE's (store.files, built at ingest), not a field of the extraction
    if not (data and data.root and type(store.files) == 'table') then return nil end
    local out = {}
    for _, f in ipairs(store.files) do out[#out + 1] = data.root .. '/' .. f end
    return out
end

--- is scope `a` a subset of scope `b`? true | false | nil (unknown)
local function subset(a, b, U)
    if a.kind ~= 'query' and b.kind ~= 'query' then
        if a.kind == 'dir' and b.kind == 'file' then return false end
        return holds(b, a.at)
    end
    if not U then return nil end
    for _, f in ipairs(U) do if holds(a, f) and not holds(b, f) then return false end end
    return true
end

--- the value of `key` for `subject` (an absolute path: a file, a directory, a tree root), with its provenance.
--- -> value, { source = 'scoped' | 'global', scope?, entries? } — or nil, { source = 'ambiguous', entries = { { scope, value } } }
function M.at(subject, key)
    if type(M.scoped) ~= 'table' then return M[key], { source = 'global' } end -- the common case: nothing scoped
    local p = subject and abs(subject)
    local cands = {}
    if p then
        for _, e in ipairs(M.scoped_entries()) do
            if e.values[key] ~= nil and holds(e, p) then cands[#cands + 1] = e end
        end
    end
    if #cands == 0 then return M[key], { source = 'global' } end
    local U = (function () for _, e in ipairs(cands) do if e.kind == 'query' then return universe() end end end)()
    -- the MOST SPECIFIC candidates: those no other candidate is a strict subset of
    local minimal = {}
    for _, a in ipairs(cands) do
        local dominated = false
        for _, b in ipairs(cands) do
            if a ~= b and subset(b, a, U) == true and subset(a, b, U) ~= true then dominated = true; break end
        end
        if not dominated then minimal[#minimal + 1] = a end
    end
    local first = minimal[1]
    for _, e in ipairs(minimal) do
        if not vim.deep_equal(e.values[key], first.values[key]) then
            local rows = {}
            for _, m in ipairs(minimal) do rows[#rows + 1] = { scope = m.name, value = m.values[key] } end
            return nil, { source = 'ambiguous', entries = rows }
        end
    end
    local names = {}
    for _, e in ipairs(minimal) do names[#names + 1] = e.name end
    return first.values[key], { source = 'scoped', scope = table.concat(names, ' + ') }
end

--- every scoped key's effective value for `subject`: { [key] = { value, provenance } } — the effective-configuration view
function M.explain(subject)
    local keys, out = {}, {}
    for _, e in ipairs(M.scoped_entries()) do for k in pairs(e.values) do keys[k] = true end end
    for k in pairs(keys) do
        local v, prov = M.at(subject, k)
        out[k] = { value = v, provenance = prov }
    end
    return out
end

--- the value of `key` for a tree at `root` — the dir-anchor case of M.at (kept for its callers; ambiguous -> nil)
function M.for_root(root, key)
    if not root then return M[key] end
    return (M.at(root, key))
end

return M
