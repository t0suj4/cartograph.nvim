-- The TRANSPORT layer: WHERE bytes come from, separated from what reads them.
-- store.content's docstring has long promised this ("disk now; a fetch/stream
-- over the wire eventually"), but it only ever covered DISPLAY reads. The
-- extractor acquired its own bytes directly — 6 io.open sites, an inline
-- fs_scandir walk and an fs_stat stamp in providers/treesitter.lua — so a new
-- substrate (a zip, an archive, a wire) would have meant a branch inside each.
-- This is that seam, made real.
--
-- THREE OPS, not one read(). They are separate because their DEPENDENCY
-- FOOTPRINTS differ, which is the whole reason a contract beats a helper:
--
--   list   enumerate a container            (disk: fs_scandir + resolve_entry)
--   stamp  a validity key for cache/refresh (disk: mtime+size)
--   read   the bytes                        (disk: io.open)
--
-- For a zip, list and stamp need only the central directory — which is stored
-- UNCOMPRESSED — while read needs inflate. So a transport can be partially
-- capable: enumerable and stampable but not readable (no libz). That is a
-- capability fact source.lua can carry, not a hard failure. A single read()
-- would have hidden the distinction and turned a missing library into a dead
-- corpus.
--
-- read has a RANGED form (read_range), and that is what makes a container
-- COMPOSABLE over another substrate instead of special-cased inside it: a zip
-- asks its backing transport for byte ranges and never learns whether they came
-- from disk, an archive, or a wire — read_range IS HTTP Range. Optional; a
-- substrate that cannot seek inherits a whole-read-and-slice fallback that is
-- correct and slow. Measured stake on a 201 MB mod archive: reading the trailer
-- as a range is 40.5 ms against 2179 ms and 201 MB resident for the whole file.
--
-- WHAT NOT TO BUILD, measured 2026-07-26: SPAN COALESCING. In that same archive
-- the 165 .lua entries total 132 KB scattered over a 138.8 MB span — 0.1%
-- density — so ONE coalesced span read is 6x SLOWER than 165 separate ranges.
-- The cost driver is round-trip COUNT, not bytes, so the wire lever is
-- multi-range requests plus adjacency-merge for genuinely adjacent ranges. Never
-- bulk prefetch.
--
-- WHAT A TRANSPORT IS: a table with `name`, `claims(path)` and the ops it can
-- serve. Registration order decides; disk is the fallback and claims nothing,
-- so it answers whatever no other transport wants. Ops are OPTIONAL — a
-- transport that cannot read returns nil from M.read for its paths, exactly as
-- an unreadable file does, so callers need no new failure branch.
--
-- FIDELITY (step A): disk is the ONLY transport, and its implementation is a
-- behavioural copy of the sites it replaced, deliberately down to the edge
-- cases — including returning nil when a path OPENS but yields no bytes, which
-- is how a directory reads on Linux. That is what makes the refactor provable
-- against the corpus gates rather than merely plausible.

local M = {}

-- ── failure has two kinds, and conflating them is unsound ────────────────────
-- Every op returns (value, err). The distinction is NOT ergonomics: the
-- extractor turns "no content" into a CONFIDENT NEGATIVE FACT. Measured on a
-- 2-file fixture — make the callee's file unreadable and its module node
-- disappears, while the call to it is classified `external`, i.e. "this is the
-- project boundary". That claim feeds :CartographExternals, the portability
-- report and the negative-facts linker kind.
--
-- On disk that needs a chmod, so it is nearly unreachable. Over a wire a
-- timeout or a 5xx produces it routinely — a blip would silently redraw the
-- project boundary, and (with no stamp written) a warm open could persist it.
-- So:
--
--   ABSENT       authoritative: ENOENT, HTTP 404. A negative fact MAY be minted.
--   UNAVAILABLE  indeterminate: EACCES, timeout, 5xx, no libz, opened-but-empty.
--                A negative fact MUST NOT be minted. The caller records an
--                opaque FRONTIER instead (data.unparsed + an unparsed module
--                node), which ladder.lua already classifies as "neither
--                resolved nor refused" — the honest state.
M.ABSENT = 'absent'
M.UNAVAILABLE = 'unavailable'

local ENOENT = 2 -- the one errno that means absence; every other means unknown

-- ── the disk transport ───────────────────────────────────────────────────────

--- The range semantics, ONCE, so the one-shot read_range and the bound reader
--- cannot drift: a suffix range clamps, a short read at EOF is normal, at/past EOF
--- is '' rather than nil. Returns nil only when the SEEK failed.
local function seek_range(fd, off, len)
    local pos
    if off and off < 0 then
        -- seek('end', -n) errors when n exceeds the file, so clamp to the start
        local size = fd:seek('end')
        pos = fd:seek('set', math.max(0, (size or 0) + off))
    else
        pos = fd:seek('set', off or 0)
    end
    if not pos then return nil end
    local got = len and fd:read(len) or fd:read('a')
    return got or ''
end

local disk = {
    name = 'disk',
    -- the fallback: it claims nothing and is chosen only when no registered
    -- transport wants the path
    claims = function () return false end,

    read = function (path)
        local fd, _, errno = io.open(path, 'r')
        if not fd then
            -- ENOENT is the ONLY authoritative absence. Everything else
            -- (EACCES, EIO, ELOOP, …) means "could not determine", which must
            -- not be reported as absence — see M.ABSENT below.
            return nil, (errno == ENOENT) and M.ABSENT or M.UNAVAILABLE
        end
        -- 'a' matches every site this replaced. A directory OPENS on Linux and
        -- reads nil; that is not absence either, so it is indeterminate too.
        local src = fd:read('a')
        fd:close()
        if src == nil then return nil, M.UNAVAILABLE end
        return src
    end,

    --- A BYTE RANGE: at most `len` bytes from 0-based offset `off`. A NEGATIVE
    --- off is a SUFFIX range counted from EOF (HTTP `bytes=-N`), which is the
    --- primitive a container needs to find its trailer without pulling the whole
    --- thing. Semantics pinned by measurement, because they are all reachable:
    ---   · a short read is normal — len past EOF returns what is there
    ---   · at or past EOF, Lua's read returns nil; that is ZERO BYTES AVAILABLE,
    ---     not a failure, so it comes back '' and leaves the error channel
    ---     meaning only "could not determine"
    ---   · seek('end', -n) ERRORS when n exceeds the file, so a suffix range
    ---     clamps to the start rather than failing
    ---   · len <= 0 is '' with no I/O at all
    --- 'rb' here, unlike read()'s 'r': ranges are for binary containers, and this
    --- op has no fidelity constraint to a site it replaced.
    read_range = function (path, off, len)
        if len ~= nil and len <= 0 then return '' end
        local fd, _, errno = io.open(path, 'rb')
        if not fd then
            return nil, (errno == ENOENT) and M.ABSENT or M.UNAVAILABLE
        end
        local got = seek_range(fd, off, len)
        fd:close()
        if got == nil then return nil, M.UNAVAILABLE end
        return got
    end,

    --- A BOUND READER: the same ranged reads against an already-open handle. For a
    --- caller that makes SEVERAL ranged reads of one path — a container parsing its
    --- trailer, then its directory, then an entry — where the cost is the reopen,
    --- not the bytes. Measured on /mnt/c: an open is ~3.3 ms, so a per-entry read
    --- that reopens twice pays that twice.
    ---
    --- OPTIONAL, like every other op: a substrate with no handle concept has none,
    --- and callers must work without it (the zip kind falls back to read_range).
    --- The handle is a RESOURCE, so the contract is deliberately narrow: acquire for
    --- one burst, close it, do NOT hold it across a whole corpus. A 199-archive
    --- roster holding one handle each would exhaust file descriptors, which is why
    --- there is no pool here — that is a further optimisation with a lifetime
    --- problem of its own, not a free win.
    reader = function (path)
        local fd, _, errno = io.open(path, 'rb')
        if not fd then
            return nil, (errno == ENOENT) and M.ABSENT or M.UNAVAILABLE
        end
        local closed = false
        return {
            read_range = function (off, len)
                if closed then return nil, M.UNAVAILABLE end
                if len ~= nil and len <= 0 then return '' end
                local got = seek_range(fd, off, len)
                if got == nil then return nil, M.UNAVAILABLE end
                return got
            end,
            close = function ()
                if not closed then closed = true; fd:close() end
            end,
        }
    end,

    stamp = function (path)
        local st = vim.uv.fs_stat(path)
        if not st then return nil, M.ABSENT end
        -- NOTE: stat succeeds on an unreadable (chmod 000) file, so a file that
        -- cannot be READ can still be STAMPED. That is what keeps an
        -- unavailable file cache-honest: it gets a validity key, and a later
        -- refresh notices when it becomes readable.
        return ('%d:%d:%d'):format(st.mtime.sec, st.mtime.nsec, st.size)
    end,

    --- Directory entries as an iterator yielding (name, type). An unreadable
    --- directory yields nothing rather than erroring — the `while it do` guard
    --- the walk used to carry, moved in here where every transport inherits it.
    --- ORDER IS THE FILESYSTEM'S, preserved: symlink dedup (seen_real) depends
    --- on which alias is visited first.
    dir = function (path)
        local it = vim.uv.fs_scandir(path)
        if not it then return function () return nil end end
        return function () return vim.uv.fs_scandir_next(it) end
    end,

    --- WHAT A DIRECTORY ENTRY ACTUALLY IS, in this substrate's terms. Only a
    --- filesystem has symlinks, so the whole policy lives HERE rather than in the
    --- extractor's walk: follow a symlinked DIRECTORY only when it points OUTSIDE
    --- the root (a corpus assembled from symlinks — factorio-mods), and skip an
    --- INTERNAL alias (ripgrep's HomebrewFormula -> pkg/brew) because the real
    --- path is walked normally and following both would duplicate every file
    --- under two keys.
    --- Returns (type, canonical) — `canonical` is a cross-entry identity the
    --- CALLER dedups on (two aliases to one real directory), and is nil whenever
    --- there is nothing to dedup. A substrate with no link semantics needs no
    --- resolve_entry at all: the walk then uses the type as given.
    --- FIDELITY: a broken or non-file/dir link returns the type UNCHANGED, which
    --- is what the inline version did — it left `link` in place and let the
    --- language check downstream decide. Returning nil here would silently drop
    --- a dangling `foo.lua` symlink the old walk collected.
    --- HOW BIG, in bytes, or nil when unknown. Substrate-NEUTRAL, unlike the stat
    --- it replaces: a wire answers it with Content-Length, an archive from its
    --- central directory. Its one consumer is a container deciding read-once vs
    --- ranged, and "unknown" is a legitimate answer that biases toward read-once.
    size = function (path)
        local st = vim.uv.fs_stat(path)
        return st and st.size or nil
    end,

    resolve_entry = function (root, rel, ty)
        if ty ~= 'link' then return ty end
        local p = root .. '/' .. rel
        local st = vim.uv.fs_stat(p)
        if st and st.type == 'directory' then
            local rp, rootrp = vim.uv.fs_realpath(p), vim.uv.fs_realpath(root)
            if rp and rootrp and rp:sub(1, #rootrp + 1) ~= rootrp .. '/' then
                return 'directory', rp
            end
            return ty -- internal alias: unchanged, skipped downstream
        elseif st and st.type == 'file' then
            return 'file'
        end
        return ty
    end,
}

M.disk = disk

-- ── KINDS: the load-time registry ────────────────────────────────────────────
-- Declared in-file, like source.lua's provider registry and shapes.lua's
-- M.registry — NOT mutated at runtime. A kind is a constructor: config table in,
-- transport out (or nil when the substrate is unavailable, e.g. no libz).
--
-- WHY A KIND NAME AND NOT THE TRANSPORT ITSELF: extraction runs in SPAWNED nvim
-- processes (parallel.lua:149) that receive their job as JSON (worker.lua:17-21).
-- A transport table has function fields and cannot cross vim.json.encode, so the
-- parent ships a DECLARATIVE SPEC and the worker rebuilds it — exactly how a
-- multi-root corpus ships `job.roots` and the worker reconstructs `abs`, and how
-- `job.packs` ships pack NAMES. A module-global registry would simply not exist
-- in a worker: every claimed path would silently fall back to disk.
M.kinds = {
    disk = function () return disk end,

    --- ★ AN OVERLAY: texts that exist only in memory, claimed by ABSOLUTE path — the upper layer of an overlay WORLD
    --- (CART-1160 step 3; overlayfs's upper dir, Glean's stacked layer). `{ kind = 'overlay', files = { [abs] = text } }`
    --- is plain data, so it ships in a jobfile like every other spec. It claims only the paths it holds; everything
    --- else falls through to the layers below it. Its stamp is a CONTENT hash, so a virtual file never passes for the
    --- disk file it replaces.
    overlay = function (e)
        local files = e.files or {}
        local function slice(text, off, len)
            local from = (off and off < 0) and math.max(0, #text + off) or (off or 0)
            return len and text:sub(from + 1, from + len) or text:sub(from + 1)
        end
        return {
            name = 'overlay',
            claims = function (path) return files[path] ~= nil end,
            read = function (path) return files[path] end,
            read_range = function (path, off, len)
                if len ~= nil and len <= 0 then return '' end
                return slice(files[path], off, len)
            end,
            reader = function (path)
                local text = files[path]
                return { read_range = function (off, len)
                    if len ~= nil and len <= 0 then return '' end
                    return slice(text, off, len)
                end, close = function () end }
            end,
            stamp = function (path) return 'overlay:' .. vim.fn.sha256(files[path]) end,
            size = function (path) return #files[path] end,
            -- (CART-2283) the entries this layer ADDS under a directory: its files' direct children, a deeper file as its
            -- first path segment typed 'directory'. An overlay claims only the file paths it holds, never a directory,
            -- so S.dir merges these into whatever layer serves the directory — else a walk never finds a file that
            -- exists only in the overlay world.
            entries = function (path)
                local pre = path:gsub('/+$', '') .. '/'
                local out, seen = {}, {}
                for f in pairs(files) do
                    if f:sub(1, #pre) == pre then
                        local first, more = f:sub(#pre + 1):match('^([^/]+)(/?)')
                        if first and not seen[first] then
                            seen[first] = true
                            out[#out + 1] = { first, more == '/' and 'directory' or 'file' }
                        end
                    end
                end
                table.sort(out, function (a, b) return a[1] < b[1] end)
                return out
            end,
        }
    end,

    --- A ZIP ARCHIVE as a substrate. Claims the composite keys transport.join
    --- produces for a CONTAINER root value (`<archive>::<entry>`), which is why
    --- that form never appears in n.file: it exists only between abs() and here.
    ---
    --- COMPOSES rather than opening files itself — it asks its BACKING stack for
    --- byte ranges via attach() below, so a zip on disk, a zip inside a zip and a
    --- zip over a wire are the same code. No recursion risk: the archive's own key
    --- has no '::', so the zip never claims it and disk answers.
    ---
    --- PARTIAL CAPABILITY, by design: enumerating and stamping need only the
    --- central directory (stored uncompressed), so they work with no zlib at all.
    --- Only content needs inflate. Without libz the whole kind returns nil and
    --- build() SKIPS it — the corpus degrades to "archives unreadable", which the
    --- ops then report per-path as UNAVAILABLE, never as absence.
    ---
    --- cfg.whole_max: archives at or below this size are read ONCE and served from
    --- memory from their SECOND entry read (CART-2297: a roster reads one entry per
    --- archive and should not hold it whole); larger ones use per-entry ranges. Both directions are measured, and
    --- they disagree by orders of magnitude, which is why this is a policy and not
    --- a constant: a 759 KB archive over /mnt/c costs 7.55 ms whole (0.0167
    --- ms/entry amortised over 453 entries) against 3.267 ms PER ENTRY when each
    --- read reopens it — 196x. But reading a 201 MB archive whole costs 2179 ms and
    --- 201 MB resident, where its trailer alone is 40.5 ms. Default 8 MB sits well
    --- above the many-small-entries case and far below the pathological one.
    zip = function (cfg)
        local zip = require 'cartograph.zip'
        if not zip.available() then return nil end
        cfg = cfg or {}
        local ext = cfg.ext or '.zip'
        local whole_max = cfg.whole_max or (8 * 1024 * 1024)
        local backing, cache = nil, {}

        local function split(key)
            local archive, entry = key:match('^(.-' .. ext:gsub('%p', '%%%0')
                .. ')::(.*)$')
            return archive, entry
        end

        --- The parsed central directory for an archive, keyed by the archive's own
        --- validity stamp — so an edited archive re-parses and a stable one is
        --- parsed once. Cheap to hold: entry records, not content.
        --- A range reader for ONE burst of reads against one archive: a bound
        --- reader when the backing substrate offers handles (halves the opens — a
        --- trailer plus a central directory is two reads, and each reopen costs
        --- ~3.3 ms on /mnt/c), else the plain per-call form. Returns (rr, release).
        --- Acquired per burst and released immediately: holding one per archive
        --- across a 199-package roster would exhaust file descriptors.
        local function burst(archive)
            local h = backing.reader and backing.reader(archive)
            if h then
                return function (_, off, len) return h.read_range(off, len) end,
                    h.close
            end
            return function (pth, off, len) return backing.read_range(pth, off, len) end,
                function () end
        end

        -- (`known`: the archive's stamp when the caller already holds it — stamp() does, so a diff stats each archive once
        -- per entry, not twice)
        local function handle(archive, known)
            local stamp = known or backing.stamp(archive)
            if not stamp then return nil, 'archive unstampable' end
            local c = cache[archive]
            if c and c.stamp == stamp then return c.z, c.err end
            local size = backing.size(archive)
            -- ★ READ-ONCE IS EARNED, NOT ASSUMED (CART-2297). A small archive (<= whole_max; an unknown size counts as
            -- small — a substrate that cannot stat is usually one where round trips hurt most) used to be read WHOLE
            -- on open: the many-small-entries case, 196x on a high-latency substrate. But a ROSTER opens every archive
            -- for one manifest, and held all 149 small ones whole — 211 MB resident for one info.json each. Now the
            -- central directory comes by ranges and the archive is read whole at its SECOND entry read (read() below).
            -- Measured on the user's mods dir: roster 3.23 -> 2.94 s and 282 -> 48 MB resident; a cold extraction
            -- 59.1 -> 59.3 s (noise), peak 1,743 -> 1,650 MB, graph identical.
            local small = size == nil or size <= whole_max
            local rr, release = burst(archive)
            local z, err = zip.open(rr, archive)
            release()
            if z and small then z.small = true end -- (read whole at the second entry read)
            cache[archive] = { stamp = stamp, z = z, err = err }
            return z, err
        end

        return {
            name = 'zip',
            claims = function (path)
                return select(1, split(path)) ~= nil
            end,
            --- ATTACH: capture the stack this transport lives in, so container
            --- bytes come from whatever serves the archive.
            attach = function (stack) backing = stack end,

            read = function (key)
                local archive, entry = split(key)
                if not archive then return nil, M.UNAVAILABLE end
                local z, err = handle(archive)
                if not z then
                    -- a missing ARCHIVE is authoritative absence; anything else
                    -- (truncated, unstampable, zip64) is indeterminate
                    local _, aerr = backing.stamp(archive)
                    return nil, (aerr == M.ABSENT) and M.ABSENT or M.UNAVAILABLE
                end
                if not z.byname[entry] then return nil, M.ABSENT end
                -- (a small archive's second entry read reads it WHOLE, once: the read-once win where it is earned)
                if z.small and not z.whole then
                    z.nread = (z.nread or 0) + 1
                    if z.nread >= 2 then
                        local whole = backing.read_range(archive, 0)
                        local z2 = whole and zip.open(nil, archive, whole)
                        if z2 then cache[archive].z = z2; z = z2 end
                    end
                end
                -- the local header and the entry data are two reads of one
                -- archive, so one burst lets a handle-capable substrate open once
                -- instead of twice. NOT when the archive is memory-backed: replacing
                -- that reader would send every entry back to the substrate and undo
                -- the read-once win.
                local out
                if z.whole then
                    out = zip.read(z, entry)
                else
                    local rr, release = burst(archive)
                    local prev = z.read
                    z.read = rr
                    out = zip.read(z, entry)
                    z.read = prev
                    release()
                end
                if not out then return nil, M.UNAVAILABLE end
                return out
            end,

            --- The ARCHIVE's stamp plus the entry name. Coarser than per-file by
            --- nature — any edit to the archive changes every entry's key at once,
            --- which is correct: the container IS the unit of change. Cheaper too:
            --- one stat covers a whole package.
            --- ★ ONLY WHAT THE ARCHIVE HOLDS (CART-2298). This returned `<archive stamp>|<entry>` for ANY name: a missing
            --- entry stamped as present while read() said absent, so shapes' has() found every marker inside an archive
            --- (a probe of flib's zip matched 16 shapes — rails, django, rust, go…). Now the central directory decides:
            --- an entry, or a directory its entry names imply (dir() lists those), is present; anything else ABSENT;
            --- the archive itself (`<archive>::`) is present. An archive that cannot be opened cannot say: UNAVAILABLE.
            --- The value for a present name is unchanged, so no cached stamp moves.
            stamp = function (key)
                local archive, entry = split(key)
                if not archive then return nil, M.UNAVAILABLE end
                local st, err = backing.stamp(archive)
                if not st then return nil, err end
                local name = entry:gsub('/+$', '')
                if name == '' then return st .. '|' .. entry end
                local z = handle(archive, st)
                if not z then return nil, M.UNAVAILABLE end
                if not z.byname[name] then
                    -- the directories the entry names imply, built once per parsed archive (a directory's own entry,
                    -- `d/`, implies `d` here too)
                    if not z.implied then
                        z.implied = {}
                        for _, e in ipairs(z.entries) do
                            local d = e.name:match('^(.*)/[^/]*$')
                            while d and d ~= '' and not z.implied[d] do
                                z.implied[d] = true
                                d = d:match('^(.*)/[^/]*$')
                            end
                        end
                    end
                    if not z.implied[name] then return nil, M.ABSENT end
                end
                return st .. '|' .. entry
            end,

            --- WHAT IS ODD ABOUT AN ARCHIVE (CART-2296), for a key inside it (`<archive>::` names the archive itself):
            --- a list of { kind, entry, copies } — today the duplicate entry names, each with its copies in directory
            --- order (offset, csize, usize, crc). A read serves the LAST copy and dir() lists the name once; this is
            --- where that choice is said. {} = none; (nil, why) when the archive cannot be opened.
            anomalies = function (key)
                local archive = split(key)
                if not archive then return nil, M.UNAVAILABLE end
                local z, err = handle(archive)
                if not z then return nil, err or M.UNAVAILABLE end
                local out = {}
                for _, d in ipairs(z.dups or {}) do
                    out[#out + 1] = { kind = 'duplicate-entry', entry = d.name, copies = d.copies }
                end
                return out
            end,

            --- Entries directly under a key's prefix, yielding (name, type) like a
            --- directory walk. Nested paths report their first segment as a
            --- 'directory' exactly once, so a caller can descend the same way it
            --- descends a filesystem.
            dir = function (key)
                local archive, prefix = split(key)
                if not archive then return function () return nil end end
                local z = handle(archive)
                if not z then return function () return nil end end
                if prefix ~= '' and not prefix:match('/$') then prefix = prefix .. '/' end
                local names, seen, i = {}, {}, 0
                for _, e in ipairs(z.entries) do
                    if e.name:sub(1, #prefix) == prefix and #e.name > #prefix then
                        local rest = e.name:sub(#prefix + 1)
                        local seg, more = rest:match('^([^/]+)(/?)')
                        if seg and not seen[seg] then
                            seen[seg] = true
                            names[#names + 1] = { seg, (more == '/') and 'directory'
                                or 'file' }
                        end
                    end
                end
                return function ()
                    i = i + 1
                    local n = names[i]
                    if not n then return nil end
                    return n[1], n[2]
                end
            end,
        }
    end,
}

-- ── STACKS: composition is a VALUE ───────────────────────────────────────────
-- A stack answers the same op set as a single transport, so it is substitutable
-- for one and callers never learn which they hold: `(opts.transport or
-- transport).read(path)`. Order matters — the first kind that CLAIMS a path
-- serves it, and disk is the implicit tail.
--
-- A transport MISSING an op reports UNAVAILABLE, never ABSENT: "I cannot answer"
-- is not "it is not there", which is the conflation the two kinds exist to
-- prevent (a zip with no libz can list but not read).

local function make(transports, spec, opts)
    local S = { spec = spec }
    -- (opts.memo_stamps: see M.build)
    local smemo = opts and opts.memo_stamps and {} or nil

    --- Which transport serves this path. Never nil: disk answers by default.
    function S.for_path(path)
        for _, t in ipairs(transports) do
            if t.claims(path) then return t end
        end
        return disk
    end

    --- Whole-file contents as a string. Returns (nil, err) when unreadable — see
    --- M.ABSENT / M.UNAVAILABLE. Callers that only branch on nil are unaffected.
    function S.read(path)
        local t = S.for_path(path)
        if not t.read then return nil, M.UNAVAILABLE end
        return t.read(path)
    end

    --- THE SAME BYTES AS SOURCE TEXT: `\r\n` normalized to `\n`, and nothing else
    --- touched. Use this wherever the bytes are about to be PARSED, hashed, sliced by a
    --- node range, or compared against another read of the same file; use plain read()
    --- when the bytes are bytes (an archive, a stamp, the write path).
    ---
    --- WHY IT HAS TO EXIST (CART-0238). The display path reads with vim.fn.readfile,
    --- which strips the CR; extraction read with plain read(), which keeps it. On a CRLF
    --- corpus the same file was therefore TWO DIFFERENT STRINGS, and the extract-time IR
    --- and the on-demand rebuild (expr.of → store.content) disagreed about the value of
    --- every multi-line string literal — 15 on desynced, 152 on wow, found by translit
    --- --text and by nothing else, because both sides of every other oracle share a
    --- reader. MEASURED before choosing this fix: 0 of 4186 node ranges on desynced end
    --- past the CR-stripped line, so COLUMNS were never exposed (no token sits at the
    --- trailing CR) — the exposure was values and text, not offsets.
    ---
    --- `\r\n` -> `\n` and NOT gsub('\r', ''): a lone CR inside a string literal is data
    --- the program means to carry, and this must match readfile, which only ever drops
    --- the CR of a CRLF pair. It also matches LUA ITSELF, whose lexer normalizes any
    --- end-of-line sequence inside a long string to a single newline — so the normalized
    --- text is what the running program sees, and the raw text never was.
    ---
    --- AND IT BUYS COVERAGE, which turned out to be the bigger half. A backslash line
    --- continuation inside a short string takes ANY end-of-line sequence in real lua, but
    --- the tree-sitter grammar accepts `\` + LF and NOT `\` + CRLF — so on a CRLF file it
    --- raises an ERROR, and the torn policy then refuses every def past that row.
    --- MEASURED on wow: SuperDuperMacro.lua errored at row 15 of 1528 and the graph was
    --- missing 90 defs, 159 edges and 623 calls; normalized, it parses clean. A whole
    --- 1500-line addon was 1% extracted because of two bytes per line.
    ---
    --- THE WRITE PATH DELIBERATELY DOES NOT USE THIS. txn.read_file stays raw, so a
    --- refactoring splices CRLF lines back exactly as it found them instead of silently
    --- reformatting every line ending in the file.
    function S.read_source(path)
        local src, err = S.read(path)
        if not src then return nil, err end
        return (src:gsub('\r\n', '\n'))
    end

    --- Contents split into lines. Returns (nil, err) when unreadable; callers
    --- that distinguish "tried and failed" from "not tried" keep `or false`.
    function S.lines(path)
        local src, err = S.read(path)
        if not src then return nil, err end
        return vim.split(src, '\n', { plain = true })
    end

    --- A byte range. Falls back to a whole read plus a slice when the substrate
    --- cannot seek (a stream, a `git show` pipe) — CORRECT but O(file) per range,
    --- which is exactly why a container transport should implement the op instead
    --- of inheriting this. Callers that care can ask: for_path(p).read_range.
    --- Measured stake: on a 201 MB archive, the trailer via a range is 40.5 ms
    --- against 2179 ms and 201 MB resident for the whole-read path.
    function S.read_range(path, off, len)
        local t = S.for_path(path)
        if t.read_range then return t.read_range(path, off, len) end
        if not t.read then return nil, M.UNAVAILABLE end
        if len ~= nil and len <= 0 then return '' end
        local src, err = t.read(path)
        if not src then return nil, err end
        local start = (off and off < 0) and math.max(0, #src + off) or (off or 0)
        return src:sub(start + 1, len and (start + len) or nil)
    end

    --- The validity key for a path. Returns (nil, err) when it has none.
    function S.stamp(path)
        if smemo then
            local m = smemo[path]
            if m then return m[1], m[2] end
        end
        local t = S.for_path(path)
        if not t.stamp then return nil, M.UNAVAILABLE end
        local st, err = t.stamp(path)
        if smemo then smemo[path] = { st, err } end
        return st, err
    end

    --- Iterator over a container's entries, yielding (name, type): the serving layer's, then (CART-2283) the entries a
    --- layer that claims no directory ADDS under it (an overlay's own files), each name once. A stack without such a
    --- layer is unchanged — the serving layer's iterator, order and all.
    function S.dir(path)
        local t = S.for_path(path)
        local base = t.dir and t.dir(path) or function () return nil end
        local extra
        for _, x in ipairs(transports) do
            if x.entries then
                local e = x.entries(path)
                if #e > 0 then extra = extra or {}; vim.list_extend(extra, e) end
            end
        end
        if not extra then return base end
        local seen, i, base_done = {}, 0, false
        return function ()
            if not base_done then
                local name, ty = base()
                if name then seen[name] = true; return name, ty end
                base_done = true
            end
            while true do
                i = i + 1
                local e = extra[i]
                if not e then return nil end
                if not seen[e[1]] then seen[e[1]] = true; return e[1], e[2] end
            end
        end
    end

    --- A bound reader for repeated ranged reads of one path, or nil when the
    --- serving substrate has no handle concept. The caller MUST close it.
    function S.reader(path)
        local t = S.for_path(path)
        if not t.reader then return nil end
        return t.reader(path)
    end

    --- A container's anomalies (CART-2296): the serving layer's list, or (nil, UNAVAILABLE) when it keeps none.
    function S.anomalies(path)
        local t = S.for_path(path)
        if not t.anomalies then return nil, M.UNAVAILABLE end
        return t.anomalies(path)
    end

    --- Byte size, or nil when the substrate cannot say.
    function S.size(path)
        local t = S.for_path(path)
        return t.size and t.size(path) or nil
    end

    --- Resolve a directory entry's real type. Substrate-neutral by default: a
    --- transport with no link semantics simply gets its type back, so the walk
    --- carries no filesystem policy of its own.
    function S.resolve_entry(root, rel, ty)
        local t = S.for_path(root .. '/' .. rel)
        if not t.resolve_entry then return ty end
        return t.resolve_entry(root, rel, ty)
    end

    --- COMPOSE A KEY from a root value and a relative rest. This is where "a
    --- path" stops being assumed: a root value may be a DIRECTORY (a string, the
    --- only form until now) or a CONTAINER — an archive plus an optional
    --- in-container prefix — in which case the composed key names a place inside
    --- it. The `::` form is INTERNAL to the byte layer: it appears only between
    --- abs() and a transport, never in n.file, never in a node id, never in a
    --- cache key. That is deliberate — the graph parses a file key's FIRST
    --- SEGMENT as a scope label in six places and its extension as the language,
    --- so a composite in n.file would collide with an existing convention rather
    --- than extend it. A packed package is a LABEL whose root value is a
    --- container; the graph keeps seeing `Name/file.lua`.
    function S.join(base, rest)
        if type(base) ~= 'table' then return base .. '/' .. rest end
        local inner = base.prefix and (base.prefix .. '/' .. rest) or rest
        return base.container .. '::' .. inner
    end

    return S
end

--- Build a live stack from a DECLARATIVE spec: { {kind='zip', …}, {kind='disk'} }.
--- The spec is plain data, so it ships in a jobfile and a worker rebuilds the
--- identical stack. An unknown kind is an error, not a silent fallback to disk —
--- a typo must not degrade a corpus to "everything unreadable but no complaint".
--- A kind that returns nil is SKIPPED: the substrate is genuinely unavailable
--- (no libz), which the ops then report per-path as UNAVAILABLE.
--- opts.memo_stamps: every stamp is asked of the substrate ONCE for the life of this stack (CART-2297). For a stack
--- built for ONE pass — a warm diff — never for a long-lived one: a memoized stamp cannot see an edit made after it.
--- The diff's stamps were 2.4 ms stats over /mnt/c, and the zip kind re-stats its archive on every entry stamp,
--- listing and read, so one archive was stat'ed thousands of times per diff.
function M.build(spec, opts)
    local ts = {}
    for _, e in ipairs(spec or {}) do
        local kind = M.kinds[e and e.kind]
        if not kind then
            error(('transport: unknown kind %q (have: %s)')
                :format(tostring(e and e.kind), table.concat(vim.tbl_keys(M.kinds), ', ')))
        end
        local t = kind(e)
        if t then ts[#ts + 1] = t end
    end
    local S = make(ts, spec, opts)
    -- LATE BINDING so a container transport can delegate to the stack it lives in:
    -- constructors run before the stack exists, so this is the only order that
    -- lets a zip read its archive through whatever serves it.
    for _, t in ipairs(ts) do if t.attach then t.attach(S) end end
    return S
end

-- ── the front door ───────────────────────────────────────────────────────────
-- The module IS a disk-only stack, so a caller with no threaded transport can
-- use `transport.read(path)` unchanged. Derived from make() rather than written
-- twice, so the two can never drift.

local disk_only = make({}, { { kind = 'disk' } })
M.for_path, M.read, M.lines = disk_only.for_path, disk_only.read, disk_only.lines
M.read_source = disk_only.read_source
M.read_range = disk_only.read_range
M.resolve_entry, M.join = disk_only.resolve_entry, disk_only.join
M.size, M.reader, M.anomalies = disk_only.size, disk_only.reader, disk_only.anomalies
M.stamp, M.dir = disk_only.stamp, disk_only.dir
M.spec = disk_only.spec

return M
