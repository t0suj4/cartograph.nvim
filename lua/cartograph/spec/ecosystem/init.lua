-- PACKAGE-ECOSYSTEM loader ([[cartograph-cross-project]] repo shapes). Mirrors
-- spec/profile/init.lua deliberately: same schema marker, same memoized load, same
-- stamp_of — and cache.lua composes that stamp into graph validity, so editing a
-- layout rule invalidates warm caches whose resolution used it. (The first version
-- of this file claimed that while nothing consumed stamp_of, which left every warm
-- cache confidently stale after a spec edit. The lesson kept: a stamp nobody
-- composes is not invalidation, it is a comment.)
--
-- An ecosystem answers "where do OTHER packages live, how are they identified,
-- which one wins" — the axis spec/lua.lua:216 flags as the missing abstraction
-- behind factorio_mods / toc_scope / nvim_lua_root. Only lua-factorio is
-- declared so far; the other two collapse in later.
--
-- The specs are DATA. Everything here is resolution over that data, so the facts
-- stay auditable (tools/specaudit.lua) and shippable to a worker process.

local M = {}

local DIR = debug.getinfo(1, 'S').source:sub(2):match('^(.*)/init%.lua$')
local validity = require 'cartograph.validity'

--- Load an ecosystem spec by name (e.g. 'lua-factorio'). Memoized. nil when
--- absent or malformed (no schema 1) — a half-loaded layout spec would be worse than none,
--- since callers would silently resolve against half the rules.
--- ★ A MODULE THAT RAISES IS BROKEN, NOT ABSENT (CART-2379, the user's ruling: "not-found keeps today's behavior and
--- fallbacks, broken surfaces as an error … naming the module"): only the module's own not-found is nil; one that
--- raises while loading, or lacks its own dependency, raises naming it (cartograph.modload).
--- KEYED ON THE ARTIFACT STAMP (see profile/init.lua for why caching forever was
--- wrong: it returned a stale spec while the manifest recorded the fresh stamp).
M.load = validity.memo {
    name = 'ecosystem',
    stamp = function (name) return M.stamp_of(name) end,
    compute = function (name)
        -- evict Lua's module cache: see profile/init.lua — a moved stamp must
        -- actually re-read the artifact, and `require` would return the stale table
        local modname = 'cartograph.spec.ecosystem.' .. name
        package.loaded[modname] = nil
        local mod = require('cartograph.modload').require(modname)
        if type(mod) == 'table' and mod.schema == 1 then return mod end
        return nil
    end,
}

--- WHICH ECOSYSTEM DESCRIBES THIS PROFILE ARTIFACT (CART-0645). Profile names and
--- ecosystem names are two key spaces, and the only thing that ever joined them was a
--- coincidence: `lua-factorio` is spelled the same in both. So a caller holding a
--- version-pinned profile (`lua-factorio-11`, `lua-factorio-proto-20`) got nil and
--- reported it as a fact about the tree it was auditing.
---
--- An ecosystem now DECLARES the profiles it covers, so a new artifact joins by being
--- listed rather than by being named a particular way — a prefix rule would have made
--- the spelling load-bearing, which is how the coincidence became a bug in the first
--- place. The exact-name match is kept as a fallback so an ecosystem that never
--- declares a list behaves as it always did.
--- Returns (ecosystem, name) or nil.
function M.for_profile(profile)
    if type(profile) ~= 'string' then return nil end
    for _, n in ipairs(M.names()) do
        local eco = M.load(n)
        for _, p in ipairs(eco and (eco.identity or {}).profiles or {}) do
            if p == profile then return eco, n end
        end
    end
    -- a DERIVED profile (CART-1938: lua-factorio-21 over an on-demand api) DECLARES its ecosystem — by a field the
    -- derivation sets, never by its spelling
    local pm = require('cartograph.modload').require('cartograph.spec.profile') -- (broken raises, CART-2379)
    local dr = pm and pm.derive_rule and pm.derive_rule(profile)
    if dr and dr.ecosystem then
        local eco = M.load(dr.ecosystem)
        if eco then return eco, dr.ecosystem end
    end
    local direct = M.load(profile)
    if direct then return direct, profile end
    return nil
end

--- Graph-validity CONTRIBUTOR: package-layout rules (identity, manifest name,
--- precedence) shape resolution, so a cached graph must invalidate when they move.
--- Composed over EVERY declared spec, so one added later enters the key for free.
validity.contribute('ecosystem', function ()
    local parts = {}
    for _, n in ipairs(M.names()) do
        local st = M.stamp_of(n)
        if st then parts[#parts + 1] = n .. '=' .. st end
    end
    return #parts > 0 and table.concat(parts, ';') or nil
end)

--- Content-identity stamp of the backing artifact, for cache invalidation. Same
--- contract as profile.stamp_of: cheap (one fs_stat), nil for an unknown name.
function M.stamp_of(name)
    local st = vim.uv.fs_stat(DIR .. '/' .. name .. '.lua')
    return st and ('lua:%d:%d'):format(st.mtime.sec, st.size) or nil
end

--- The ecosystems that ship, derived from the directory rather than listed, so a
--- newly declared one needs no edit here.
function M.names()
    local out = {}
    local it = vim.uv.fs_scandir(DIR)
    while it do
        local n = vim.uv.fs_scandir_next(it)
        if not n then break end
        local base = n:match('^(.+)%.lua$')
        if base and base ~= 'init' then out[#out + 1] = base end
    end
    table.sort(out)
    return out
end

--- Resolve a declared root ('user' / 'install') to a real directory, or nil.
--- `override` (from user config) always wins — the install in particular is NOT
--- derivable (measured: absent from every standard location on a machine that
--- has the game's user dir), so autodetection alone would hand back a mods dir
--- and silently no base data.
--- Returns (path, how) where how = 'override' | 'candidate' — a caller that
--- reports its own state needs to say WHICH, not just the path.
function M.root(eco, which, override)
    if override and override ~= '' then
        local p = vim.fn.expand(override):gsub('/+$', '')
        if vim.fn.isdirectory(p) == 1 then return p, 'override' end
        return nil, 'override-missing'
    end
    local decl = ((eco or {}).roots or {})[which]
    for _, c in ipairs((decl or {}).candidates or {}) do
        if c.path then
            local p = vim.fn.expand(c.path):gsub('/+$', '')
            if vim.fn.isdirectory(p) == 1 then return p, 'candidate' end
        elseif c.glob then
            -- a WSL mount cannot know the Windows user name, hence globs
            for _, p in ipairs(vim.fn.glob(c.glob, false, true)) do
                if vim.fn.isdirectory(p) == 1 then
                    return (p:gsub('/+$', '')), 'candidate'
                end
            end
        end
    end
    return nil, 'not-found'
end

--- THE INTERFACE between this axis and the byte layer: declared package-form
--- PRECEDENCE becomes a transport stack spec (see the `forms` note in
--- lua-factorio.lua). The ecosystem knows Factorio and nothing about bytes;
--- transport knows bytes and nothing about Factorio.
---
--- Forms whose transport kind is not registered yet are REPORTED, not silently
--- dropped and not passed to transport.build — an unknown kind there is a hard
--- error by design, and a spec must not be able to turn that into a crash.
--- Returns { spec = <transport spec>, unsupported = { kind, … } }.
function M.stack_spec(eco, cfg)
    local transport = require 'cartograph.transport'
    local out, unsupported = {}, {}
    for _, f in ipairs((eco or {}).forms or {}) do
        local kind = f.transport
        if not kind then
            -- a form with no transport is a spec bug, not a runtime condition
        elseif transport.kinds[kind] then
            local e = { kind = kind }
            for k, v in pairs(cfg and cfg[kind] or {}) do e[k] = v end
            out[#out + 1] = e
        else
            unsupported[#unsupported + 1] = kind
        end
    end
    return { spec = out, unsupported = unsupported }
end

-- ── the ROSTER: a package directory as a multi-root corpus ───────────────────
-- The consumer everything else was for. A mods directory holds packages in two
-- FORMS (unpacked directory, zip archive) at a declared PRECEDENCE, each with its
-- own manifest identity; this turns that into the shape extraction already
-- understands — the `roots` label map providers/self.lua established for a
-- multi-root corpus, where a label's base may now be a CONTAINER rather than a
-- directory (transport.join composes either).
--
-- WHY NO NEW PATH CONVENTION: a package is a LABEL, so a file key stays
-- `Name/control.lua` — the shape the graph already parses (first segment = scope,
-- extension = language). The `archive::entry` composite exists only between abs()
-- and a transport. That was the whole point of keeping it out of n.file.

--- Recursively collect a package's source files, relative to its base, through
--- whatever transport serves it. Uniform across forms: a directory and an archive
--- are both enumerated with dir(), so the caller writes one loop.
local function collect(stack, base, exts, out, prefix, depth)
    if depth > 24 then return end -- a container cannot nest forever
    local key = stack.join and stack.join(base, prefix == '' and '.' or prefix) or nil
    -- join needs a rest; for enumeration ask for the base itself
    local at
    if type(base) == 'table' then
        at = base.container .. '::' .. (base.prefix
            and (base.prefix .. (prefix == '' and '' or '/' .. prefix))
            or prefix)
    else
        at = prefix == '' and base or (base .. '/' .. prefix)
    end
    for name, ty in stack.dir(at) do
        if name:sub(1, 1) ~= '.' then
            local rel = prefix == '' and name or (prefix .. '/' .. name)
            if ty == 'directory' then
                collect(stack, base, exts, out, rel, depth + 1)
            else
                local e = name:match('%.([%w]+)$')
                if e and exts[e:lower()] then out[#out + 1] = rel end
            end
        end
    end
end

-- ── THE ROSTER'S SNAPSHOT (CART-2301) ────────────────────────────────────────────────────────────────────────────────
-- What a roster was derived FROM, so a warm diff can tell it would derive the same one without re-deriving it (2.9 s
-- of a 5 s warm open on the user's 196-zip mods dir, against 0.5 s to list and stat the directory). Per mods-dir entry:
-- a file's stamp (an archive's stamp moves with any change to it), or for a DIRECTORY `dir:` + its manifest's stamp
-- ('none' when it has none) — so a plain directory that gains a manifest, or a package whose manifest changes, counts
-- as changed; plus the mod list's stamp (enablement decides an enabled_only roster).
local function modlist_at(eco, dir)
    local ml = (((eco.roots or {}).user) or {}).mod_list
    return ml and ((dir:gsub('/[^/]+$', '')) .. '/' .. ml) or nil
end
local function snapshot(eco, stack, dir)
    local ident = eco.identity or {}
    local seen = { entries = {} }
    for ename, ty in stack.dir(dir) do
        if ty == 'directory' then
            seen.entries[ename] = 'dir:' .. tostring(ident.manifest
                and stack.stamp(dir .. '/' .. ename .. '/' .. ident.manifest) or 'none')
        else
            seen.entries[ename] = tostring(stack.stamp(dir .. '/' .. ename) or 'none')
        end
    end
    local ml = modlist_at(eco, dir)
    seen.modlist = ml and tostring(stack.stamp(ml) or 'none') or nil
    return seen
end

--- THE FAST PATH OF A ROSTER'S WARM DIFF (CART-2301): the file list the roster recipe `rs` would derive now, WITHOUT
--- re-deriving it — or (nil, why) when anything it was derived from moved, and the caller re-rosters in full. Taken
--- only when every mods-dir entry is the same name with the same stamp and the mod list is unchanged. Then an ARCHIVE
--- package holds exactly what it held (its files come back from the graph's recorded stamps, unchanged: `same`), and a
--- DIRECTORY package is walked again — its files change without its directory's stamp moving.
--- -> files (sorted), same (set of files whose recorded stamp still holds) | nil, why
function M.unchanged(rs, meta, stack)
    local eco = rs and M.load(rs.ecosystem)
    if not (eco and type(rs.seen) == 'table' and type(rs.seen.entries) == 'table') then
        return nil, 'no snapshot recorded'
    end
    local now = snapshot(eco, stack, rs.dir)
    for k, v in pairs(now.entries) do
        if rs.seen.entries[k] ~= v then return nil, k .. (rs.seen.entries[k] == nil and ' is new' or ' changed') end
    end
    for k in pairs(rs.seen.entries) do
        if now.entries[k] == nil then return nil, k .. ' is gone' end
    end
    if now.modlist ~= rs.seen.modlist then return nil, 'the mod list changed' end
    local roots, files, same = meta.roots or {}, {}, {}
    for f in pairs(meta.stamps or {}) do
        local label = f:match('^([^/]+)/')
        if label and type(roots[label]) == 'table' then files[#files + 1] = f; same[f] = true end
    end
    local exts = {}
    for _, e in ipairs(eco.source_exts or { eco.lang }) do exts[e:lower()] = true end
    for label, base in pairs(roots) do
        if type(base) == 'string' then
            local rels = {}
            collect(stack, base, exts, rels, '', 0)
            for _, rel in ipairs(rels) do files[#files + 1] = label .. '/' .. rel end
        end
    end
    table.sort(files)
    return files, same
end

--- The packages in a directory, and the corpus shape to extract them as.
--- opts = { dir, user, transport, enabled_only }
--- Returns (roster, nil) or (nil, why). roster =
---   { root, roots, files, transport, packages = { {name, version, target, form,
---     base, enabled} } }
function M.roster(name, opts)
    opts = opts or {}
    local eco = M.load(name)
    if not eco then return nil, 'no ecosystem spec ' .. tostring(name) end
    local ident = eco.identity or {}
    local transport = require 'cartograph.transport'
    -- REFUSE AN ECOSYSTEM THAT CANNOT BE ROSTERED, rather than reporting zero
    -- packages. lua-wow declares identity and a boundary but no `forms` and no
    -- `roots`, and without this it CRASHED on eco.roots when a dir was given and
    -- otherwise returned an empty roster — a confident "this install holds nothing"
    -- about a directory full of addons. What it needs is a roster generalized to
    -- name_from = 'directory'; until then the refusal names the missing rule.
    if not (eco.forms and #eco.forms > 0) then
        return nil, ('%s declares no package `forms`, so its packages cannot be'
            .. ' enumerated (identity.name_from = %s needs a roster that reads a'
            .. ' name from the directory)'):format(name,
            tostring(ident.name_from or 'nil'))
    end
    local roots_user = (eco.roots or {}).user or {}

    local dir = opts.dir
    if not dir then
        local user, how = M.root(eco, 'user', opts.user)
        if not user then
            return nil, 'no package directory: user root ' .. tostring(how)
        end
        dir = user .. '/' .. (roots_user.mods or 'mods')
    end
    dir = (vim.fn.expand(dir):gsub('/+$', ''))
    if vim.fn.isdirectory(dir) ~= 1 then return nil, 'not a directory: ' .. dir end

    local stack = opts.transport
    if not stack then stack = transport.build(M.stack_spec(eco).spec)
    elseif not stack.read then stack = transport.build(stack) end
    -- (the snapshot is taken FIRST, before the mod list or any manifest is read or a package walked: whatever moves
    -- after it moves the next diff's snapshot away from this one, so the next diff re-derives, CART-2301)
    local seen = snapshot(eco, stack, dir)

    -- ENABLEMENT is an honesty input, never a resolution one: a disabled package is
    -- still present and still readable, so it stays in the roster and carries the
    -- fact instead of vanishing from it.
    local enabled = {}
    local mlpath = roots_user.mod_list
    if mlpath then
        local base = opts.dir and dir:gsub('/[^/]+$', '') or nil
        local at = base and (base .. '/' .. mlpath)
            or (dir:gsub('/[^/]+$', '') .. '/' .. mlpath)
        local txt = stack.read(at)
        local okj, ml = pcall(vim.json.decode, txt or '')
        if okj and type(ml) == 'table' then
            local ek = eco.enablement or {}
            for _, e in ipairs(ml[ek.list_key or 'mods'] or {}) do
                if type(e) == 'table' and e[ek.name_key or 'name'] ~= nil then
                    enabled[e[ek.name_key or 'name']] = e[ek.enabled_key or 'enabled']
                        and true or false
                end
            end
        end
    end

    local exts = {}
    for _, e in ipairs(eco.source_exts or { eco.lang }) do exts[e:lower()] = true end

    -- FORMS IN PRECEDENCE ORDER: the first form to claim a package name wins, which
    -- is how an unpacked directory shadows an archive of the same package (the
    -- normal state while editing one).
    local claimed, packages = {}, {}
    local function manifest_at(base, inner)
        local at = type(base) == 'table'
            and (base.container .. '::' .. (base.prefix and (base.prefix .. '/') or '')
                .. inner)
            or (base .. '/' .. inner)
        local txt = stack.read(at)
        if not txt then return nil end
        local okj, m = pcall(vim.json.decode, txt)
        if okj and type(m) == 'table' and type(m[ident.name_key]) == 'string' then
            return m
        end
    end

    local entries = {}
    for ename, ty in stack.dir(dir) do entries[#entries + 1] = { ename, ty } end
    table.sort(entries, function (a, b) return a[1] < b[1] end)

    for _, form in ipairs(eco.forms or {}) do
        for _, ent in ipairs(entries) do
            local ename, ty = ent[1], ent[2]
            local base, m
            if form.form == 'directory' and ty == 'directory' then
                base = dir .. '/' .. ename
                m = manifest_at(base, ident.manifest)
            elseif form.form == 'archive' and ty ~= 'directory'
                and form.ext and ename:sub(-#form.ext) == form.ext then
                local archive = dir .. '/' .. ename
                -- the manifest sits under ONE top directory whose name may differ
                -- from the package name (measured: 112 of 195 disagree), so it is
                -- FOUND, never derived from the filename
                for iname, ity in stack.dir(archive .. '::') do
                    if ity == 'directory' and not m then
                        local cand = { container = archive, prefix = iname }
                        m = manifest_at(cand, ident.manifest)
                        if m then base = cand end
                    end
                end
            end
            if m and base then
                local pname = m[ident.name_key]
                if not claimed[pname] then
                    claimed[pname] = true
                    packages[#packages + 1] = {
                        name = pname,
                        version = m[ident.version_key],
                        target = m[ident.target_key],
                        deps = m[ident.deps_key],
                        form = form.form, base = base,
                        enabled = enabled[pname],
                        -- what is odd about the ARCHIVE (CART-2296): duplicate entry names, said — a read serves the last
                        -- copy; nil when none or when the form is not a container
                        anomalies = type(base) == 'table' and (function ()
                            local a = stack.anomalies and stack.anomalies(base.container .. '::')
                            return a and #a > 0 and a or nil
                        end)() or nil,
                    }
                end
            end
        end
    end

    local roots, files = {}, {}
    for _, pkg in ipairs(packages) do
        if not (opts.enabled_only and pkg.enabled == false) then
            roots[pkg.name] = pkg.base
            local rels = {}
            collect(stack, pkg.base, exts, rels, '', 0)
            table.sort(rels)
            for _, rel in ipairs(rels) do files[#files + 1] = pkg.name .. '/' .. rel end
        end
    end
    table.sort(files)
    return {
        root = (eco.roster_scheme or 'pkg') .. '://' .. dir,
        roots = roots, files = files,
        transport = M.stack_spec(eco).spec, packages = packages, dir = dir,
        -- HOW TO RE-DERIVE THIS ROSTER, as data (CART-2293): an extraction records it (opts.roster) and the cache
        -- persists it, so a warm open re-lists the packages — a new or upgraded zip included — instead of walking the
        -- `<scheme>://` root, which is no directory and listed nothing (every file read as deleted)
        -- (`seen`: what it was derived from — a later diff re-derives it only when that moved, CART-2301)
        spec = { ecosystem = name, dir = dir, enabled_only = opts.enabled_only and true or nil,
            seen = seen },
        -- a LIVE convenience: `roots` is the serialisable truth (a worker rebuilds
        -- abs from it, as worker.lua already does), this saves an in-process caller
        -- repeating the join every extraction
        abs = function (file)
            local label, rest = file:match('^([^/]+)/(.*)$')
            local base = label and roots[label]
            if base then return transport.join(base, rest) end
            return dir .. '/' .. file
        end,
    }
end

return M
