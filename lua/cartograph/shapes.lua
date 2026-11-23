-- Project SHAPES: recognizable project types, detected from marker
-- files at the root, presetting what the markers honestly imply. The
-- discovery doctrine applied to whole projects — and like every
-- auto-detect here, it ships with an explainer (:CartographShapes).
--
-- The preset surface is deliberately INERT: entry-point patterns and
-- extra excludes only — hints for the analysis, no behavior. A shape
-- never wires runtime dialing (mcp/live/db) and never overrides a key
-- the user set in setup{} (config.user_set): detection proposes,
-- explicit config disposes.

local M = {}

-- ★ THE TRANSPORT A PROBE READS THROUGH (CART-2284): the environment is chosen from the SAME world the extraction reads
-- — an overlay's package.json, an archive's go.mod — not the disk's. M.probe sets it for the duration of one probe
-- (restored after, so a nested probe is safe); every marker test and configure read below goes through it. The disk
-- module when nobody says otherwise. A path no layer claims (an ancestor ABOVE the root) falls through to the disk.
local CUR = require 'cartograph.transport'

local function has(root, rel)
    local path = root .. '/' .. rel
    if CUR.stamp(path) ~= nil then return true end
    -- (a directory an overlay implies has no stamp of its own: it is in its parent's merged listing)
    local parent, name = path:match('^(.*)/([^/]+)$')
    if not parent then return false end
    for n in CUR.dir(parent) do if n == name then return true end end
    return false
end

-- any file matching `*.<ext>` at the root (for variable-named markers like
-- <pkg>.cabal); returns the filename or nil
local function has_ext(root, ext)
    for name, ty in CUR.dir(root) do
        if ty ~= 'directory' and name:match('%.' .. ext .. '$') then return name end
    end
end
local function read(path) return (CUR.read_source(path)) end

-- Each entry: name, detect(root) -> evidence string | nil, and a preset given as
-- a static `config`, a `configure(root)` that reads files, or BOTH — the two
-- COMPOSE, with configure winning a key collision (CART-0802).
-- THE FACTORIO ENTRY POINTS, in ONE place (CART-0635). The engine loads exactly
-- these by name; a mod ships any subset and requires everything else.
--
-- ⚠ THIS FACT WAS WRITTEN DOWN THREE TIMES AND ONLY THE SHORT COPY WAS LOAD-BEARING.
-- `config.entrypoints` below listed all seven; the profile's STAGES table
-- (spec/profile/lua-factorio.lua) lists all seven, and its comment records having
-- been fixed for exactly this bug once already ("a `^data%.lua$`-only list placed
-- ZERO data-stage files … 111 files placed, all runtime, 335 orphans"). The DETECTOR
-- that gates both still asked for `control.lua or data.lua`, so a mod with only
-- `data-updates.lua` was never shaped at all — and `Squeak Through`, whose entire job
-- is rewriting collision boxes, reported "no data stage here".
--
-- ★★ WHEN AN ECOSYSTEM FACT IS WRITTEN DOWN TWICE, FIXING ONE COPY LEAVES A BUG THAT
-- LOOKS LIKE THE ORIGINAL WAS NEVER FIXED. tests/shapes_spec.lua now cross-checks
-- this list against the profile's root-anchored stage patterns, so the remaining two
-- copies cannot drift silently.
--
-- Measured over the real mods folder (198 with info.json): 163 detected by the old
-- control/data pair, 5 MISSED while carrying a real entry point (Squeak Through,
-- better_poles_ranges, BottleneckLite, enhanced-shadows, space-exploration-postprocess
-- — the last in a work corpus), 30 with no entry point at all (asset and locale packs,
-- correctly not detected).
--
-- ★ SETTINGS-ONLY IS A DELIBERATE YES. A mod whose only entry is `settings.lua`
-- defines mod-setting prototypes and nothing else; that is a real Factorio mod and a
-- real data-stage question, so it is included rather than left to fall out of a list
-- that happened to be about `data`.
M.FACTORIO_ENTRY = {
    'control.lua',
    'data.lua', 'data-updates.lua', 'data-final-fixes.lua',
    'settings.lua', 'settings-updates.lua', 'settings-final-fixes.lua',
}

local function any_entry(root)
    for _, f in ipairs(M.FACTORIO_ENTRY) do
        if has(root, f) then return f end
    end
end

M.registry = {
    {
        name = 'factorio-mod',
        detect = function (root)
            local e = any_entry(root)
            -- the evidence NAMES the file that matched, not the category: a reader
            -- checking why a root shaped (or did not) needs the actual marker
            if has(root, 'info.json') and e then return 'info.json + ' .. e end
            if has(root, 'control.lua') and has(root, 'data.lua') then
                return 'control.lua + data.lua at the root'
            end
        end,
        config = {
            -- derived from the ONE list above rather than restated: this used to be
            -- the complete copy while `detect` was the short one
            entrypoints = (function ()
                local pats = {}
                for _, f in ipairs(M.FACTORIO_ENTRY) do
                    pats[#pats + 1] = f:gsub('([%-%.])', '%%%1') .. '$'
                end
                return pats
            end)(),
            -- the L2 environment profile this shape implies ([[cartograph-
            -- stdlib-profile]]): a factorio-mod root runs Factorio's Lua, so its
            -- stdlib/global calls classify to the `stdlib` disposition. Read by
            -- the extractor (active_profile_for); apply()'s inert-preset
            -- allowlist (entrypoints/exclude only) ignores it in the setup path.
            profile = 'lua-factorio',
        },
    },
    {
        -- ERLANG/OTP (CART-0793). rebar3 and mix are the two build systems an OTP
        -- project actually uses; `*.app.src` is the application resource file the
        -- compiler itself reads, so a tree with one IS an OTP application even
        -- when neither build tool is checked in.
        -- ★ THE POINT OF DETECTING IT IS THE PROFILE. 68.5% of ejabberd's
        -- unresolved remote calls name an OTP module, and until a shape activates
        -- `otp` the profile sits on disk unread.
        name = 'otp-app',
        detect = function (root)
            if has(root, 'rebar.config') then return 'rebar.config' end
            if has(root, 'mix.exs') then return 'mix.exs' end
            if has(root, 'erlang.mk') then return 'erlang.mk' end
            for _, d in ipairs({ 'src', '.' }) do
                local g = vim.fn.glob(root .. '/' .. d .. '/*.app.src', false, true)
                if #g > 0 then return (d == '.' and '' or d .. '/') .. '*.app.src' end
            end
        end,
        config = {
            -- an OTP application's entry points are its supervision roots; they
            -- are named in the .app.src `mod` tuple, which this does not read yet,
            -- so nothing is claimed rather than a pattern guessed.
            profile = 'otp',
        },
    },
    {
        name = 'nvim-plugin',
        detect = function (root)
            -- @langs-ok 'lua' is the nvim DIRECTORY name here, not a grammar — these
            -- detectors read the layout of a project, never its source text
            if has(root, 'plugin') and has(root, 'lua') then
                return 'plugin/ + lua/ directories'
            end
        end,
        -- the Neovim runtime's Lua API, distilled from its own annotations (tools/nvimdistill.lua, CART-1150)
        config = { entrypoints = { '^plugin/[%w_%-]+%.lua$' }, profile = 'nvim' },
    },
    {
        -- WORLD OF WARCRAFT (CART-1827): an addon is a directory with its `.toc` manifest, `<Dir>/<Dir>.toc`, and the
        -- client loads every one under AddOns/ — so a root is an addon (the manifest here) or a folder of them (one a
        -- level down). A `.toc` is also LaTeX's table of contents: the evidence is a manifest's `## Interface:` line.
        name = 'wow-addon',
        detect = function (root)
            local function manifest(path)
                local head = (CUR.read_range(path, 0, 512)) or ''
                return head:find('## *Interface *:') ~= nil
            end
            local dirs = {}
            for name, ty in CUR.dir(root) do
                if ty ~= 'directory' and name:match('%.toc$') and manifest(root .. '/' .. name) then return name end
                if ty == 'directory' then dirs[#dirs + 1] = name end
            end
            table.sort(dirs)
            for _, d in ipairs(dirs) do
                local rel = d .. '/' .. d .. '.toc'
                if manifest(root .. '/' .. rel) then return rel end
            end
        end,
        -- the WoW Lua environment, distilled from vscode-wow-api's annotations (tools/wowdistill.lua, CART-1827)
        config = { profile = 'wow' },
    },
    {
        name = 'nvim-config',
        detect = function (root)
            -- @langs-ok the nvim DIRECTORY name again, not a grammar
            if has(root, 'init.lua') and has(root, 'lua')
                and not has(root, 'plugin') then
                return 'init.lua + lua/ directory'
            end
        end,
        config = { entrypoints = { '^init%.lua$' }, profile = 'nvim' },
    },
    {
        name = 'wordpress',
        detect = function (root)
            if has(root, 'wp-settings.php') then return 'wp-settings.php' end
        end,
        config = { entrypoints = {
            '^index%.php$', '^wp%-[%w%-]+%.php$',
        } },
    },
    {
        name = 'django',
        detect = function (root)
            if has(root, 'manage.py') then return 'manage.py' end
        end,
        config = { entrypoints = {
            'manage%.py$', 'wsgi%.py$', 'asgi%.py$',
        } },
    },
    {
        name = 'rails',
        detect = function (root)
            if has(root, 'config/application.rb') then
                return 'config/application.rb'
            end
        end,
        config = {
            entrypoints = {
                '^config%.ru$', 'config/application%.rb$', '^Rakefile$',
            },
            -- the L2 environment profile a Rails root implies ([[cartograph-
            -- stdlib-profile]]): app code runs on Ruby core + ActiveSupport +
            -- ActiveRecord/ActionController, so its framework method calls
            -- classify to the `stdlib` disposition. Read by active_profile_for
            -- in the extractor; apply()'s inert allowlist ignores it.
            profile = 'ruby-rails',
            -- S2 ([[cartograph-repo-shapes]]): the overlay PACK a Rails app
            -- implies — ActiveRecord assoc/delegate def-emitters + the ORM-finder
            -- receiver typing. Defaulted from this shape (UP-walk, packs_for) when
            -- no explicit packs are given, so opening a Rails app (or a sub-dir of
            -- one) auto-activates the pack alongside the profile. The
            -- `config/application.rb` MARKER is APP-shaped evidence → a framework-
            -- SOURCE repo (rails/activesupport, no such marker) never activates it.
            packs = { 'rails' },
        },
    },
    {
        -- (CART-2227) guile itself: its snarf macros write each primitive's C header as a macro call. The marker is
        -- the snarf header in its source layout, so only guile's own tree activates the pack
        name = 'guile',
        detect = function (root)
            if has(root, 'libguile/snarf.h') then return 'libguile/snarf.h' end
        end,
        config = { packs = { 'guile' } },
    },
    {
        name = 'symfony',
        detect = function (root)
            if has(root, 'bin/console') and has(root, 'composer.json') then
                return 'bin/console + composer.json'
            end
        end,
        config = { entrypoints = { '^public/index%.php$' } },
    },
    {
        name = 'ansible',
        detect = function (root)
            if has(root, 'ansible.cfg') then return 'ansible.cfg' end
            if has(root, 'tasks/main.yml') and has(root, 'meta/main.yml') then
                return 'tasks/main.yml + meta/main.yml (role layout)'
            end
            if has(root, 'site.yml') and has(root, 'tasks') then
                return 'site.yml + tasks/'
            end
        end,
        -- playbooks and role mains are the entry points (no importer);
        -- vendored galaxy roles live under collections/ (already excluded)
        config = { entrypoints = {
            '^site%.ya?ml$', 'tasks/main%.ya?ml$', 'playbook.*%.ya?ml$',
        } },
    },
    {
        -- an Ansible COLLECTION (galaxy.yml) — a different layout from a
        -- role: plugins/, roles/, playbooks/. The role at ~/git/*-CIS is a
        -- role; ~/git/community.general is a collection the role shape misses.
        name = 'ansible-collection',
        detect = function (root)
            if has(root, 'galaxy.yml') and (has(root, 'plugins')
                or has(root, 'roles')) then
                return 'galaxy.yml + plugins/roles'
            end
        end,
        -- playbooks, role task mains, and plugin modules are entry points
        -- (loaded by Ansible, no in-repo importer)
        config = { entrypoints = {
            '^playbooks/.*%.ya?ml$', 'tasks/main%.ya?ml$',
            '^plugins/modules/.*%.py$',
        } },
    },
    {
        -- a Python PACKAGE (pyproject.toml / setup.py) — the non-django
        -- python case. Excludes venv/__pycache__ (NOT dot-prefixed, so not
        -- auto-skipped); .venv/.tox already are.
        name = 'python-package',
        detect = function (root)
            if has(root, 'pyproject.toml') then return 'pyproject.toml' end
            if has(root, 'setup.py') then return 'setup.py' end
        end,
        config = {
            entrypoints = { '^setup%.py$', '__main__%.py$', 'conftest%.py$' },
            exclude = { 'venv', '__pycache__' },
        },
    },
    {
        -- a Haskell project (stack.yaml / cabal.project / <pkg>.cabal, or
        -- GHC's hadrian build). Excludes dist-newstyle and hadrian's _build
        -- (both non-dotted); .stack-work is already skipped.
        name = 'haskell',
        detect = function (root)
            if has(root, 'stack.yaml') then return 'stack.yaml' end
            if has(root, 'cabal.project') then return 'cabal.project' end
            if has(root, 'hadrian') then return 'hadrian/ (GHC build)' end
            local cabal = has_ext(root, 'cabal')
            if cabal then return cabal end
        end,
        config = {
            entrypoints = { 'Main%.hs$', '^Setup%.hs$' },
            exclude = { 'dist-newstyle', '_build' },
        },
    },
    {
        -- a Rust crate / workspace (Cargo.toml). Excludes target/ (build
        -- output — huge, NOT globally excluded). Entry points are crate
        -- roots, bins, build scripts, benches/examples (unanchored so
        -- workspace members like crates/foo/src/main.rs match too).
        name = 'rust',
        detect = function (root)
            if has(root, 'Cargo.toml') then return 'Cargo.toml' end
        end,
        -- crate roots matched unanchored: workspace members AND non-standard
        -- path overrides (ripgrep's crates/core/main.rs isn't under src/)
        config = {
            entrypoints = { 'main%.rs$', 'lib%.rs$', 'src/bin/.*%.rs$',
                '^build%.rs$', 'benches/.*%.rs$', 'examples/.*%.rs$' },
            exclude = { 'target' },
        },
    },
    {
        -- a Go module (go.mod). vendor/ is already excluded; the value here
        -- is the entry points — package-main files (main.go, cmd/*/main.go).
        name = 'go',
        detect = function (root)
            if has(root, 'go.mod') then return 'go.mod' end
        end,
        config = { entrypoints = { 'main%.go$' } },
    },
    {
        -- a JVM build (Maven pom.xml / Gradle build.gradle[.kts]). Maven's
        -- target/ is not globally excluded (Gradle's build/ and .gradle
        -- already are). Java entry classes are conventionally *Application
        -- or *Main; the entry is a method, so filename is only a heuristic.
        name = 'jvm',
        detect = function (root)
            if has(root, 'pom.xml') then return 'pom.xml (Maven)' end
            if has(root, 'build.gradle') or has(root, 'build.gradle.kts') then
                return 'build.gradle (Gradle)'
            end
        end,
        config = {
            entrypoints = { 'Application%.java$', 'Main%.java$' },
            exclude = { 'target' },
        },
    },
    {
        name = 'node-package',
        detect = function (root)
            if has(root, 'package.json') then return 'package.json' end
        end,
        -- ★★ THE L2 ENVIRONMENT PROFILE THIS SHAPE IMPLIES (CART-0800): a
        -- package.json root runs node and the JS language surface, so its
        -- unresolved `assert.equal` / `Math.floor` / `parseInt` calls classify to
        -- the `stdlib` disposition and mint against `spec/profile/node.lua`.
        -- Measured: ghost 29.7% -> 42.3%, and `assert` alone was 13182 unresolved
        -- calls there — 10% of that corpus's entire call population, one import.
        -- ⚠ A SEPARATE `node-js` SHAPE WAS WRITTEN FIRST, WITH THIS EXACT DETECTOR,
        -- AND DELETED. Two shapes probing `package.json` is one question answered
        -- twice, and the duplicate sat ABOVE the rails shape — which cost the rails
        -- gate 4848 refs on discourse, a tree carrying both markers, because
        -- `select_env` takes the NEAREST dir and then the FIRST matching shape.
        -- THIS shape is already last, which is where a marker this generic belongs.
        config = { profile = 'node' },
        -- the manifest NAMES its entry points: read main/bin/module
        configure = function (root)
            local text = read(root .. '/package.json')
            if not text then return nil end
            local ok, pkg = pcall(vim.json.decode, text)
            if not ok or type(pkg) ~= 'table' then return nil end
            local eps = {}
            local function add(p)
                if type(p) == 'string' and p ~= '' then
                    eps[#eps + 1] = '^' .. vim.pesc((p:gsub('^%./', ''))) .. '$'
                end
            end
            add(pkg.main)
            add(pkg.module)
            if type(pkg.bin) == 'string' then
                add(pkg.bin)
            elseif type(pkg.bin) == 'table' then
                for _, p in pairs(pkg.bin) do add(p) end
            end
            if #eps == 0 then return nil end
            return { entrypoints = eps }
        end,
    },
}

--- Every registry entry probed against `root`: { {name, evidence?,
--- config?}, ... } — evidence nil = did not match (the explainer
--- shows both).
--- `tp`: the transport to probe through (a live stack or a spec; nil = the disk) — CART-2284.
function M.probe(root, tp)
    if tp and not tp.read then tp = require('cartograph.transport').build(tp) end
    local saved = CUR
    CUR = tp or require 'cartograph.transport'
    local ok, out = pcall(M._probe, root)
    CUR = saved
    if not ok then error(out, 0) end
    return out
end
function M._probe(root)
    local out = {}
    for _, s in ipairs(M.registry) do
        local ev = s.detect(root)
        local cfg
        if ev then
            -- ★★ THE TWO SOURCES COMPOSE, THEY ARE NOT ALTERNATIVES (CART-0802).
            -- This was `s.configure and s.configure(root) or s.config`, so the one
            -- shape declaring both lost its static half the moment configure
            -- returned anything: node-package's `profile = 'node'` vanished on
            -- every package.json naming a `main`, and the JS environment profile
            -- activated on exactly the one corpus whose manifest declares none.
            -- ⚠ THE TELL WAS A NUMBER THAT DID NOT MOVE. jquery and converse.js
            -- reported their pre-profile resolution to the decimal, and "browser
            -- code, node's surface does not pay there" is a plausible wrong story
            -- that fits that evidence exactly and would have survived indefinitely.
            -- `configure` WINS a collision — it read the tree; `config` is the
            -- shape's default. A FRESH TABLE, never a mutation: `s.config` is the
            -- registry's, shared by every root probed in the process.
            local dyn = s.configure and s.configure(root)
            cfg = (dyn and s.config) and vim.tbl_extend('force', s.config, dyn)
                or dyn or s.config
            if not cfg then ev = ev .. ' (no usable preset)' end
        end
        out[#out + 1] = { name = s.name, evidence = ev, config = cfg }
    end
    return out
end

-- The bounded ancestor chain to probe for an UP-direction claim: root first,
-- then parents, stopping AFTER the repo boundary (a dir carrying `.git`) or at a
-- small level cap — so a claim never wanders past the project into an unrelated
-- parent (a framework-SOURCE repo like rails/activesupport carries no app
-- `config/application.rb`, so it correctly contributes nothing). Shared by
-- profile_for (NEAREST wins) and packs_for (UNION). ([[cartograph-repo-shapes]] UP)
local function ancestor_dirs(root)
    local out, dir, levels = {}, root, 0
    while dir and dir ~= '' and levels <= 5 do
        out[#out + 1] = dir
        if has(dir, '.git') then break end -- probe the repo root, then halt
        local parent = dir:match('^(.*)/[^/]+$')
        if not parent or parent == dir then break end
        dir, levels = parent, levels + 1
    end
    return out
end

local function shapes_disabled()
    local ok, cfg = pcall(require, 'cartograph.config')
    return ok and cfg and cfg.shapes == false
end

-- ── ENVIRONMENT SELECTION: one walk, the differences DECLARED (CART-0218) ────
-- profile_for and packs_for were the same ancestor walk over the same probe with
-- the same evidence gate, written twice, differing in exactly three things — and
-- the two disagreed about the COMBINING RULE (nearest vs union) with neither
-- saying so. Both rules are correct; that they were implicit is what made this
-- worth unifying. GATE: the unified selector reproduced both functions exactly on
-- 43 real roots (0 mismatches) before this replaced them.
--
--   key      which shape-config field carries the answer
--   combine  NEAREST (the first match down the chain wins — one answer) or
--            UNION (every matched shape contributes — a set)
--   tier     DISPOSITION (only labels calls; a cross-language match is inert) or
--            EXTRACTION (changes the graph, so an explicit opt must DISPOSE)
local SELECT = {
    profile = { key = 'profile', combine = 'nearest', tier = 'disposition' },
    packs   = { key = 'packs',   combine = 'union',   tier = 'extraction' },
}

--- Select the environment `what` for `root` off shape evidence, UP the bounded
--- ancestor chain. Returns, for a NEAREST rule, { value, dir, name, evidence,
--- inherited } or nil; for a UNION rule, { values = list, by = {value -> {dir,
--- name, evidence}} }.
---
--- THE INVERSE IS PART OF THE CONTRACT: every selection can name the directory and
--- the shape evidence that produced it, so a verdict downstream is explainable
--- rather than asserted. NEAREST already carried its inverse; UNION dropped it.
--- A RECORD, not a list with an extra key, deliberately: `packs_for`'s list is
--- serialized into worker opts (parallel.lua) and compared with deep equality by
--- the shape specs, so a stowaway field would ride over the wire and break both.
function M.select_env(root, what, tp)
    local d = assert(SELECT[what], 'no such environment axis: ' .. tostring(what))
    local union = d.combine == 'union'
    if type(root) ~= 'string' or shapes_disabled() then
        return union and { values = {}, by = {} } or nil
    end
    local seen, out, by = {}, {}, {}
    for _, dir in ipairs(ancestor_dirs(root)) do
        for _, p in ipairs(M.probe(dir, tp)) do
            local v = p.evidence and p.config and p.config[d.key]
            if v then
                if not union then
                    return { value = v, dir = dir, name = p.name,
                        evidence = p.evidence, inherited = dir ~= root }
                end
                for _, x in ipairs(v) do
                    if not seen[x] then
                        seen[x] = true; out[#out + 1] = x
                        by[x] = { dir = dir, name = p.name, evidence = p.evidence }
                    end
                end
            end
        end
    end
    if not union then return nil end
    return { values = out, by = by }
end

--- The L2 environment profile a root implies, searched UP the ancestor chain
--- ([[cartograph-repo-shapes]] UP direction). An extraction root INSIDE a shaped
--- repo — e.g. `discourse/app/models` under a Rails app whose `config/
--- application.rb` marker is two levels up — inherits the shape's profile: root-
--- only probing cannot see the marker even in principle. NEAREST match wins.
--- Returns { profile, dir, name, evidence, inherited } or nil. DISPOSITION-tier:
--- a profile only affects files of its own language, so a cross-language ancestor
--- match is inert (eff_spec wraps it per-lang).
function M.profile_for(root, tp)
    local r = M.select_env(root, 'profile', tp)
    if not r then return nil end
    return { profile = r.value, dir = r.dir, name = r.name,
        evidence = r.evidence, inherited = r.inherited }
end

--- THE PROFILES BELOW A ROOT (CART-0815) — build-system shapes one or two directories DOWN that select a profile,
--- which UP-only selection never sees. A monorepo parent (brotardcast: ejabberd/rebar.config, converse.js/package.json)
--- got NO profile and 14,735 OTP stdlib calls read as external, silently. This does not select anything — selection
--- stays nearest-up and single-valued — it lets an answer NAME what the root does not apply. Bounded: depth <= 2,
--- hidden / vendored directories skipped, at most `cap` directories probed.
--- Returns { { dir = rel, name = shape, profile = runtime } }, sorted by dir.
-- (CART-2108: exactly the approved boundary design's skip list — .git, node_modules, deps, _build; kb polyglot-root-boundaries-design §3)
M.BELOW_SKIP = { ['.git'] = true, node_modules = true, deps = true, _build = true }
function M.profiles_below(root, depth, cap, tp)
    depth, cap = depth or 2, cap or 200
    local out, probed = {}, 0
    if tp and not tp.read then tp = require('cartograph.transport').build(tp) end
    local T = tp or require 'cartograph.transport'
    if type(root) ~= 'string' or shapes_disabled() then return out end
    -- (the root exists in the transport's world: a stamp, or — a directory an overlay or archive only implies has none —
    -- an entry under it)
    if T.stamp(root) == nil and T.dir(root)() == nil then return out end
    -- ★ A SYMLINKED DIRECTORY IS WHAT THE EXTRACTION WALK SAYS IT IS (CART-2294): followed when it leaves the root, an
    -- internal alias skipped, two aliases of one real directory probed once — the substrate's resolve_entry, the rule
    -- list_files applies. Testing the raw entry type skipped every link, so the symlink-assembled factorio corpus
    -- (each mod a link) had its files extracted and no mod's marker seen: no boundary, no lua-factorio profile.
    local seen_real = {}
    local function walk(dir, rel, d)
        if d > depth or probed >= cap then return end
        local subs = {}
        for n, t in T.dir(dir) do
            local r = rel == '' and n or (rel .. '/' .. n)
            local rty, canon = t, nil
            if T.resolve_entry then rty, canon = T.resolve_entry(root, r, t) end
            if canon then
                if seen_real[canon] then rty = t else seen_real[canon] = true end
            end
            if rty == 'directory' and not M.BELOW_SKIP[n] then subs[#subs + 1] = n end
        end
        table.sort(subs)
        for _, n in ipairs(subs) do
            if probed >= cap then return end
            local sd, sr = dir .. '/' .. n, rel == '' and n or (rel .. '/' .. n)
            probed = probed + 1
            for _, p in ipairs(M.probe(sd, T)) do
                local v = p.evidence and p.config and p.config.profile
                if v then out[#out + 1] = { dir = sr, name = p.name, profile = v } end
            end
            walk(sd, sr, d + 1)
        end
    end
    walk(root, '', 1)
    return out
end

--- The overlay PACKS a root implies, from shape evidence, searched UP the same
--- bounded ancestor chain (S2 shape-activated packs, [[cartograph-repo-shapes]]).
--- UNION across matched shapes (compose_spec is additive). Activation is gated on
--- APP-shaped evidence (the rails shape's `config/application.rb` marker), so a
--- framework-SOURCE repo (no app marker) contributes nothing — the design's
--- false-positive fence. Returns a PLAIN list (possibly empty) — it is serialized
--- into worker opts, so it stays a bare list; ask `select_env(root, 'packs').by`
--- for which shape and directory activated each pack, which nothing could answer
--- before CART-0218. EXTRACTION-tier: a pack changes the graph (synth defs), so
--- this only DEFAULTS when no explicit packs were given; explicit opts.packs
--- (incl. {}) DISPOSES (the doctrine).
function M.packs_for(root, tp)
    return M.select_env(root, 'packs', tp).values
end

-- what THIS module added to config (per key): stripped before the next
-- root's presets apply, so one project's shape never leaks into another
M._added = {}

--- Detect and apply shape presets for `root`. Matched shapes COMPOSE
--- (entry points and excludes union); a key the user set explicitly
--- is never touched; a previous root's presets are stripped first.
--- Returns the applied {name, evidence} list.
function M.apply(root)
    local cfg = require 'cartograph.config'
    -- strip the previous root's additions (never user entries)
    for key, added in pairs(M._added) do
        local keep, drop = {}, {}
        for _, x in ipairs(added) do drop[x] = true end
        for _, x in ipairs(cfg[key] or {}) do
            if not drop[x] then keep[#keep + 1] = x end
        end
        cfg[key] = keep
    end
    M._added = {}
    if cfg.shapes == false then return {} end
    local applied = {}
    for _, p in ipairs(M.probe(root)) do
        if p.evidence and p.config then
            for key, val in pairs(p.config) do
                if not cfg.user_set[key]
                    and (key == 'entrypoints' or key == 'exclude') then
                    -- anything else a shape might carry is ignored:
                    -- the preset surface stays inert
                    local seen = {}
                    for _, x in ipairs(cfg[key] or {}) do seen[x] = true end
                    for _, x in ipairs(val) do
                        if not seen[x] then
                            seen[x] = true
                            cfg[key] = cfg[key] or {}
                            table.insert(cfg[key], x)
                            M._added[key] = M._added[key] or {}
                            table.insert(M._added[key], x)
                        end
                    end
                end
            end
            applied[#applied + 1] = { name = p.name, evidence = p.evidence }
        end
    end
    return applied
end

--- The explainer: what was probed, what matched, what it changed.
function M.explain(root)
    local cfg = require 'cartograph.config'
    local lines = { 'project shapes @ ' .. root,
        cfg.shapes == false and '(disabled: setup{ shapes = false })' or '' }
    for _, p in ipairs(M.probe(root)) do
        if p.evidence then
            lines[#lines + 1] = ('  ✓ %-14s %s'):format(p.name, p.evidence)
            for key, val in pairs(p.config or {}) do
                -- list values (entrypoints/exclude) join; scalars (profile) print as-is
                local shown = type(val) == 'table' and table.concat(val, '  ')
                    or tostring(val)
                lines[#lines + 1] = ('      %s%s: %s'):format(
                    cfg.user_set[key] and '(user setup{} wins) ' or '', key, shown)
            end
        else
            lines[#lines + 1] = ('  · %-14s no marker'):format(p.name)
        end
    end
    -- UP-direction ([[cartograph-repo-shapes]]): a profile inherited from an
    -- ancestor shape (the extraction root is INSIDE a shaped repo) — root-only
    -- probing above cannot show it, so name it explicitly.
    local pf = M.profile_for(root)
    if pf and pf.inherited then
        lines[#lines + 1] = ''
        lines[#lines + 1] = ('  ↑ profile %s inherited from %s @ %s')
            :format(pf.profile, pf.name, pf.dir)
    end
    lines[#lines + 1] = ''
    lines[#lines + 1] = 'presets are inert hints (entry points, excludes) —'
        .. ' runtime wiring stays in setup{} (see examples/)'
    return lines
end

return M
