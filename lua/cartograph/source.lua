-- The source capability layer: a graph's treatment is decided by what
-- its source CAN DO, not by its provider's name. Capabilities are mostly
-- derived from the data's shape (stamps present? names present?); the
-- registry supplies the behavioral half (can it diff? re-extract a
-- slice?). The rules downstream are theorems over this contract:
--
--   persistable   <=> stamps      (wire-free validity keys)
--   warm-openable <=> stamps and diff and refresh
--   reconcilable  <=> refresh and idpass and names
--   stale-markable<=> stamps and a filesystem root
--   dated display <=> sample (fetched_at, no stamps)
--
-- This is what makes "a Postgres introspector that stamps its tables"
-- cache like a source tree: table <=> shard, catalog check <=> diff,
-- and a warm open re-scans only tables whose definition changed.

local M = { providers = {} }
local transport = require 'cartograph.transport' -- single owner of the validity key (stamp)

function M.register(p)
    M.providers[p.name] = p
end

--- Registry entry for a graph (provider prefix before ':').
function M.provider(data)
    local name = data and data.provider or ''
    return M.providers[name:match('^([^:]+)') or name]
end

--- The live transport stack for a graph: its own `transport` spec if it carries
--- one, else the provider's DECLARED composition, else the disk default. Built
--- fresh rather than memoised — a stack is cheap and a cached one would outlive
--- the substrate it describes (an unmounted archive).
--- (opts: passed to transport.build — `memo_stamps` for a stack that serves ONE pass, CART-2297)
function M.transport(data, opts)
    local spec = (data or {}).transport
    if not spec then
        local p = M.provider(data or {})
        spec = p and p.transports
    end
    if not spec then return transport end
    return transport.build(spec, opts)
end

--- A memoized line reader over one graph: `lines(rel)` = the file's SOURCE text (transport.read_source: `\r\n` -> `\n`)
--- split on `\n`, or false when the graph's transport cannot read it; each file is read once, a miss is cached too.
--- Read through the graph's own transport at the path store.abs_in names — an overlay world's text, an archive's
--- member, a multi-root (`self://loaded`) graph's label — never `io.open(root .. '/' .. rel)`, which reads the disk's
--- file or none (CART-1160, CART-2271; CART-2277 moved xlang, greenspun, django and symfony onto it).
--- `data` may be a bare ROOT string for a caller that has no graph (a tool over a directory): that is the disk.
function M.line_reader(data)
    local read = M.text_reader(data)
    local cache = {}
    return function (rel)
        local ls = cache[rel]
        if ls == nil then
            local src = read(rel)
            ls = src and vim.split(src, '\n', { plain = true }) or false
            cache[rel] = ls
        end
        return ls
    end
end

--- The whole-text companion of line_reader (CART-2279): `read(rel)` = the file's source text through the graph's
--- transport at store.abs_in, or nil; not memoized (a caller that reads a file twice keeps it). `data` may be a bare
--- root string (the disk).
function M.text_reader(data)
    if type(data) == 'string' then data = { root = data } end
    local T = M.transport(data)
    local abs_in = require('cartograph.store').abs_in
    return function (rel)
        return (T.read_source(abs_in(data, rel)))
    end
end

--- What an EXTRACTION records on its graph as `data.transport` (CART-2282): the DECLARATIVE stack it read through, so
--- every later reader (source.transport(data): resolution, postpasses, verbs, refresh) reads the same world. `tp` is a
--- spec ({ {kind=…}, … }) or a live stack (its `.spec` is the declarative half); nil when there is nothing to record —
--- no transport given, a live stack with no spec (the caller's to state), or exactly the provider's disk default
--- (recording it would change nothing and every graph's manifest).
function M.recordable(tp)
    local spec = tp and (tp.read and tp.spec or (not tp.read and tp)) or nil
    if type(spec) ~= 'table' or #spec == 0 then return nil end
    if #spec == 1 and spec[1].kind == 'disk' then
        local keys = 0
        for _ in pairs(spec[1]) do keys = keys + 1 end
        if keys == 1 then return nil end -- ({ { kind = 'disk' } }: the default, nothing to say)
    end
    return spec
end

--- What a CACHE may persist of `data.transport`: the stack minus nothing — but never one with an OVERLAY layer. An
--- overlay holds in-memory edits (world.edit, a caller's what-if); persisting it would freeze them into the root's
--- cache as if they were the tree. An archive / mods-dir stack persists, so a warm open diffs and reads through it.
function M.persistable(spec)
    if type(spec) ~= 'table' then return nil end
    for _, layer in ipairs(spec) do if layer.kind == 'overlay' then return nil end end
    return spec
end

--- The capability view of a graph.
function M.caps(data)
    local p = M.provider(data)
    local stamps = data.stamps ~= nil
    return {
        stamps  = stamps,
        names   = data.names ~= nil,
        diff    = (p and p.diff) ~= nil,
        refresh = (p and p.refresh_slice) ~= nil,
        idpass  = (p and p.idpass) or false,
        fs      = not (data.root or ''):match('^%w+://'),
        sample  = data.fetched_at ~= nil and not stamps,
        -- per-site calls: a provider may AGGREGATE call sites into reference
        -- edges instead of recording them one by one — the token provider does,
        -- because a Forth word mention IS a reference and nothing more, and it
        -- declares `capabilities.calls = 'aggregated'`. A verb answering FROM
        -- call records must then say THAT, rather than present its empty result
        -- as "nothing calls this": attributing an absence to the wrong cause is
        -- precisely what the honesty vocabulary forbids.
        per_site_calls = (data.capabilities or {}).calls ~= 'aggregated',
    }
end

-- ── the tree-sitter source: filesystem substrate, full contract ──────────────
M.register {
    name = 'treesitter',
    idpass = true,
    -- SUBSTRATE COMPOSITION, declared here rather than registered at runtime:
    -- extraction also runs in spawned worker processes, so the composition has to
    -- be data a jobfile can carry. A graph may override it (meta.transport) when
    -- its corpus lives somewhere else — a mods dir of zip archives, say — and
    -- diff/refresh then run over the SAME stack the extraction used, which is
    -- what makes a non-filesystem corpus warm-openable at all.
    transports = { { kind = 'disk' } },
    -- diff by walking the tree with extraction's own rules and comparing
    -- stamps; new files are 'changed' (no stamp), bundles count only when
    -- they appear or vanish (content churn is the frontier machinery's)
    --
    -- ★ A ROSTER CORPUS (CART-2293) — a mods dir of zips — has a `<scheme>://` root that is no directory: walking it
    -- listed nothing, so every recorded file came back DELETED and the warm open served (and saved) an empty graph.
    -- Its files are re-listed by re-deriving the roster from the recipe the graph recorded (a new or upgraded package
    -- included), stamped where the roster now puts them; the new label -> base map rides back as the third value. A
    -- URI root with no recipe cannot be listed at all, and says so (-> cold) instead of reading as empty.
    diff = function (meta)
        local ts = require 'cartograph.providers.treesitter'
        -- (ONE pass: each stamp asked of the substrate once — the zip kind re-stats its archive per entry, listing and
        -- read, CART-2297)
        local tp = M.transport(meta, { memo_stamps = true })
        local files, minified, where, extra, same
        if meta.roster then
            local rs = meta.roster
            local eco = require 'cartograph.spec.ecosystem'
            -- FAST PATH (CART-2301): the mods dir lists the same entries with the same stamps it did when the roster
            -- was derived — archive packages hold what they held, directory packages are walked again
            local fast
            fast, same = eco.unchanged(rs, meta, tp)
            if fast then
                local roots = meta.roots or {}
                files, minified = fast, {}
                where = function (f)
                    local label, rest = f:match('^([^/]+)/(.*)$')
                    local base = label and roots[label]
                    return base and transport.join(base, rest) or (meta.root .. '/' .. f)
                end
            else
                same = nil
                local r, why = eco.roster(rs.ecosystem, { dir = rs.dir, enabled_only = rs.enabled_only, transport = tp })
                if not r then return nil, 'the roster cannot be re-derived: ' .. tostring(why) end
                if r.root ~= meta.root then
                    return nil, ('the roster now roots at %s, the graph at %s'):format(r.root, tostring(meta.root))
                end
                -- (the fresh recipe rides back with its new snapshot: the next diff can take the fast path again)
                files, minified, where, extra = r.files, {}, r.abs, { roots = r.roots, roster = r.spec }
            end
        elseif type(meta.root) == 'string' and meta.root:match('^%w+://') then
            return nil, ('%s is a URI root and the graph records no roster to re-list it'):format(meta.root)
        else
            files, minified = ts.list_files(meta.root, nil, tp)
            where = function (f) return meta.root .. '/' .. f end
        end
        local changed, deleted, on_disk = {}, {}, {}
        for _, f in ipairs(files) do
            on_disk[f] = true
            -- the RECORD level asking the BYTE level for a validity key: the
            -- one call that lets a non-filesystem substrate be diffed and
            -- warm-opened at all (this used to fs_stat inline)
            local now = (same and same[f]) and meta.stamps[f] or tp.stamp(where(f))
            if meta.stamps[f] ~= now then changed[#changed + 1] = f end
        end
        local un = {}
        for _, f in ipairs(meta.unparsed or {}) do un[f] = true end
        for _, f in ipairs(minified) do
            on_disk[f] = true
            if not un[f] then changed[#changed + 1] = f end
        end
        for f in pairs(meta.stamps) do
            if not on_disk[f] then deleted[#deleted + 1] = f end
        end
        for f in pairs(un) do
            if not on_disk[f] then deleted[#deleted + 1] = f end
        end
        table.sort(changed)
        table.sort(deleted)
        return changed, deleted, extra
    end,
    refresh_slice = function (data, rels, fileset)
        -- (a roster corpus re-extracts exactly those files, located through its roots — its root is no directory to
        -- walk a sub-tree of, CART-2293)
        if data.roots then
            return require('cartograph.providers.treesitter').extract(data.root,
                { files = rels, roots = data.roots, roster = data.roster, fileset = fileset, skip_idpass = true,
                    transport = M.transport(data) })
        end
        return require('cartograph.providers.treesitter').extract(data.root,
            { subdirs = rels, fileset = fileset, skip_idpass = true,
                transport = M.transport(data) })
    end,
}

-- ── the MCP source: substrate iff the server stamps its keys ─────────────────
M.register {
    name = 'mcp',
    diff = function (meta)
        return require('cartograph.providers.mcp').diff(meta)
    end,
    refresh_slice = function (data, rels)
        local name = (data.provider or ''):match('^mcp:(.+)$')
        return require('cartograph.providers.mcp').extract(name, { only = rels })
    end,
}

return M
