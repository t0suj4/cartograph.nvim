-- The transaction journal: what git gives local files for free — undo,
-- drift detection, a record — supplied by cartograph itself, so every
-- apply verb (clone-merge today; move, extract-module, remote edits
-- later) rides the same substrate. Design rules, from the session's
-- write-side taxonomy:
--
--   * entries hold REFS and full BEFORE-CONTENT per touched file: undo
--     is a byte-exact restore, never a re-derivation;
--   * the commit-point discipline: an entry is written as 'pending',
--     files are mutated, then the entry flips to 'applied' — a crash
--     mid-apply leaves evidence (pending + before-content = a manual
--     rollback), never mystery;
--   * rollback verifies the CURRENT content matches what the apply
--     wrote (after_hash) before restoring — files that drifted since
--     are refused, loudly, not clobbered;
--   * entries are human-inspectable JSON in the STATE dir (user record,
--     not derived cache).

local M = {}

local function dir_of(root)
    local dir = vim.fn.stdpath('state') .. '/cartograph/'
        .. root:gsub('/+$', ''):gsub('[/\\:]', '%%') .. '.journal'
    vim.fn.mkdir(dir, 'p')
    return dir
end

local function hash(s)
    local h = 5381
    for i = 1, #s do h = (h * 33 + s:byte(i)) % 4294967296 end
    return ('%08x'):format(h)
end
M.hash = hash

local function entry_path(root, id)
    return dir_of(root) .. '/' .. id .. '.json'
end

--- Allocate an entry id: a MONOTONIC PER-ROOT SEQUENCE, reserved atomically, and the PARENT the writer follows.
---
--- ★ THE ORDER IS THE SEQUENCE, NOT THE CLOCK (CART-2378, the user's ruling 2026-12-05: "identify journal entries by a
--- monotonic per-root sequence plus a parent link to the entry it follows; time stays informational"). The id was
--- `<sec>.<usec>-<verb>` from gettimeofday — the WALL clock — and M.list / M.last / M.rollback / M.redo order entries by
--- id, so a clock that stepped BACK between two applies (WSL / VM host resume, NTP) made the older entry the undo
--- target: rollback restored the wrong entry's files, and rollback(id) refused the real newest as 'not-latest'.
---
--- The id is now `s` + the sequence, zero-padded to 12: the next number above every sequence on disk, reserved with
--- O_EXCL ('wx') and bumped on EEXIST (another writer took it), so it is unique across processes — two mcpserve hosts on
--- one root (CART-0582's constraint, kept). STRING ORDER STAYS THE ORDER, which is why nothing that sorts ids changes:
--- `s` (0x73) sorts above every digit, so a pre-sequence id (`<epoch>-<verb>`, `<sec>.<usec>-<verb>`) sorts FIRST — an
--- existing journal's history stays below everything new, in its own (clock) order — and the zero padding keeps the
--- sequence numeric.
---
--- ★ THE PARENT IS THE NEWEST ENTRY THE WRITER SAW when it scanned, kept through a retry. A writer that loses the race
--- for a number keeps the parent it observed, so two writers on one root become two children of one parent — a VISIBLE
--- BRANCH (M.forks), never a silent reorder. The first entry after a pre-sequence history names that history's newest
--- entry: the chain links into the old journal.
--- @return string? id, integer|string? seq_or_why, string? parent
local function alloc_id(root, verb)
    local dir = dir_of(root)
    local maxseq, head = 0, nil
    local it = vim.uv.fs_scandir(dir)
    while it do
        local name = vim.uv.fs_scandir_next(it)
        if not name then break end
        local id = name:match('^(.*)%.json$')
        if id then
            if not head or id > head then head = id end
            local n = tonumber(id:match('^s(%d+)$') or '')
            if n and n > maxseq then maxseq = n end
        end
    end
    local seq = maxseq + 1
    for _ = 1, 1000 do
        local id = ('s%012d'):format(seq)
        -- 'wx' is O_CREAT|O_EXCL: the reservation IS the uniqueness check, so
        -- there is no exists-then-create window for a second host to slip into.
        local fd = vim.uv.fs_open(entry_path(root, id), 'wx', 420)
        if fd then
            vim.uv.fs_close(fd)
            return id, seq, head
        end
        seq = seq + 1
    end
    return nil, ('cannot allocate a journal entry id for %s (1000 collisions)'):format(tostring(verb))
end

local function write_entry(root, e)
    local fd = io.open(entry_path(root, e.id), 'w')
    if not fd then return false end
    fd:write(vim.json.encode(e))
    fd:close()
    return true
end

--- Open a transaction: records the verb, the plan description (refs,
--- never ids) and each touched file's full before-content. A value of
--- `false` means the file did NOT exist before (a create) — its undo
--- is deletion, never an empty husk. Returns the entry (status
--- 'pending') or nil, why.
--- ★★★ `undo` IS THE REPLAY RECORD'S DESTRUCTIVE HALF (CART-1004). USER: "I guess we can
--- do soft deletes" — and the bytes were never actually lost: `e.files[rel].before` has
--- held every touched file's prior text since this module shipped, hashed. WHAT WAS LOST
--- IS THE ADDRESS: nothing said WHICH SPAN of that text mattered, and the plan that knew
--- (`removed[].lines`) was not stored.
--- ⇒ SO THIS CARRIES SPANS, NOT BYTES. Duplicating the source into the entry would store
--- twice what `before` already holds, and store it in the half that can drift.
--- ⚠ ADDITIVE, AND OLD ENTRIES SIMPLY LACK IT. `M.recover` reports that absence by name
--- rather than treating a missing record as an empty one — an entry written before this
--- existed is not an entry with nothing to recover.
--- ★★★ THE CONSUMER, AND IT SHIPS IN THE SAME CHANGE (CART-1004). A record nobody reads
--- is the defect this session found six times; this is what makes `undo` a fact with a
--- reader. It resolves a `kind = 'removed'` record against the entry's OWN before-text and
--- hands back what the transaction deleted.
--- ⚠ IT IS THE *SOFT DELETE* MADE GOOD: nothing was ever erased, and this is the pointer
--- that was missing.
--- @return table|nil removed { {file, name, lines = {…}} }, string|nil why
function M.recover(e)
    if type(e) ~= 'table' then return nil, 'not a journal entry' end
    local u = e.undo
    if not u then
        return nil, ('entry %s carries no undo record — it was written before the verb'
            .. ' declared one, or the verb declares none'):format(tostring(e.id))
    end
    if u.kind ~= 'removed' then
        return nil, ('this undo record is a `%s`, not a removal — nothing to recover from'
            .. ' the before-text'):format(tostring(u.kind))
    end
    local out = {}
    for _, sp in ipairs(u.spans or {}) do
        local f = e.files[sp.file]
        if not f then
            return nil, ('the removal names %s, which this entry never touched')
                :format(tostring(sp.file))
        end
        if f.absent or not f.before then
            return nil, ('%s had no before-text (a create) — nothing was removed from it')
                :format(tostring(sp.file))
        end
        local lines = vim.split(f.before, '\n', { plain = true })
        -- ⚠ 0-BASED SPANS, because that is what `at.sl`/`at.el` give and what the plans
        -- record. Converting here rather than at every writer is the single place the two
        -- coordinate systems meet — the trap expr.lua names as SILENT AND WIDENING.
        local got = {}
        for i = (sp.s or 0) + 1, (sp.e or 0) + 1 do got[#got + 1] = lines[i] end
        if #got == 0 then
            return nil, ('the removal names lines %s..%s of %s, which the before-text does'
                .. ' not have'):format(tostring(sp.s), tostring(sp.e), tostring(sp.file))
        end
        out[#out + 1] = { file = sp.file, name = sp.name, lines = got }
    end
    if #out == 0 then return nil, 'the undo record names no spans' end
    return out
end

function M.begin(root, verb, plan, files, undo)
    local id, seq, parent = alloc_id(root, verb)
    if not id then return nil, seq end
    local e = {
        -- the ENTRY format. ⚠ NOT bumped for a plan change: an entry's shape and
        -- the plan it describes version independently, and conflating them would
        -- invalidate every recoverable entry for a change to something the
        -- recovery path does not read.
        -- (2: `seq` + `parent`, CART-2378 — additive: a version-1 entry lacks both and sorts below every version 2)
        version = 2,
        -- ★ WHICH PLAN SCHEMA THE DESCRIPTION BELOW WAS WRITTEN AGAINST
        -- (CART-0922). Undo and redo restore BYTES and never consult this — they
        -- must keep working for every entry ever written. It is here for anything
        -- that would REPLAY `e.plan`, which is exactly the thing that needs to
        -- know it is reading an old recording.
        plan_version = require('cartograph.schema').PLAN,
        id = id,
        -- the ORDER (the sequence) and the entry this one follows; `ts` is for display only (CART-2378)
        seq = seq, parent = parent,
        verb = verb, root = root, ts = os.time(),
        status = 'pending',
        plan = plan,
        undo = undo,
        files = {},
    }
    for rel, before in pairs(files) do
        if before == false then
            e.files[rel] = { absent = true }
        else
            e.files[rel] = { before = before, before_hash = hash(before) }
        end
    end
    if not write_entry(root, e) then
        -- the reservation is a real (empty) file; do not leave it behind. An
        -- empty file is inert to M.list (json decode fails, the entry is
        -- skipped) but it would still hold the id against a retry.
        vim.uv.fs_unlink(entry_path(root, e.id))
        return nil, 'cannot write journal entry'
    end
    return e
end

--- Flip an entry to 'applied', recording what each file became — the
--- full text, not just the hash, so an undone entry can be REDONE
--- (changing your mind is symmetric).
function M.commit(root, e, after)
    e.status = 'applied'
    for rel, text in pairs(after) do
        e.files[rel].after = text
        e.files[rel].after_hash = hash(text)
    end
    return write_entry(root, e)
end

--- Abort a pending entry (apply refused after begin): keep the record,
--- mark it so nobody rolls "back" to it.
function M.abort(root, e, why)
    e.status = 'aborted'
    e.abort_reason = why
    write_entry(root, e)
end

--- Entries for a root, newest first.
function M.list(root)
    local dir = dir_of(root)
    local out = {}
    local it = vim.uv.fs_scandir(dir)
    while it do
        local name = vim.uv.fs_scandir_next(it)
        if not name then break end
        local id = name:match('^(.*)%.json$')
        if id then
            local fd = io.open(dir .. '/' .. name, 'r')
            if fd then
                local ok, e = pcall(vim.json.decode, fd:read('a'))
                fd:close()
                if ok and type(e) == 'table' and e.id then
                    out[#out + 1] = e
                end
            end
        end
    end
    table.sort(out, function (a, b) return a.id > b.id end)
    return out
end

--- ★ THE BRANCHES (CART-2378): every parent that more than one entry follows — two writers that began from the same
--- newest entry, in sequence order. -> { { parent = id, children = { id, … } } } (empty: a linear journal)
function M.forks(root)
    local kids, order = {}, {}
    local list = M.list(root)
    for i = #list, 1, -1 do -- oldest first
        local e = list[i]
        if e.parent then
            if not kids[e.parent] then kids[e.parent] = {}; order[#order + 1] = e.parent end
            table.insert(kids[e.parent], e.id)
        end
    end
    local out = {}
    for _, p in ipairs(order) do
        if #kids[p] > 1 then out[#out + 1] = { parent = p, children = kids[p] } end
    end
    return out
end

--- The newest 'applied' entry (the undo target): newest by SEQUENCE (the id order), never by the clock.
function M.last(root)
    for _, e in ipairs(M.list(root)) do
        if e.status == 'applied' then return e end
    end
    return nil
end

--- Roll back the newest applied entry: every touched file must still
--- contain EXACTLY what the apply wrote (after_hash) — drifted files
--- refuse the whole rollback, listing them. On success files are
--- restored byte-exact and the entry flips to 'rolled_back'.
--- Returns (entry, nil) or (nil, why, class).
---
--- ★ `id` NAMES THE ENTRY THE CALLER MEANS (CART-1917). Without it this undoes the newest applied entry WHOEVER applied
--- it: two MCP clients on one root, A applies x.lua, B applies y.lua, A's undo rolled back B's work (the drift check
--- only looks at the files of the entry it pops). With it the entry must be the newest applied one, checked in the
--- same call that restores (a separate last() check races a concurrent apply). Refusal classes: 'unknown-entry',
--- 'not-applied' (rolled back or aborted already), 'not-latest' (the 4th return lists the newer applied entries).
function M.rollback(root, id)
    local e = M.last(root)
    if id ~= nil then
        local target, newer = nil, {}
        for _, x in ipairs(M.list(root)) do -- newest first
            if x.id == id then target = x; break end
            if x.status == 'applied' then newer[#newer + 1] = x end
        end
        if not target then
            return nil, ('no journal entry %s for this root'):format(tostring(id)), 'unknown-entry'
        end
        if target.status ~= 'applied' then
            return nil, ('journal entry %s is %s, not applied: there is nothing of it to roll back')
                :format(tostring(id), tostring(target.status)), 'not-applied'
        end
        if #newer > 0 then
            local names = {}
            for _, x in ipairs(newer) do names[#names + 1] = ('%s (%s)'):format(tostring(x.id), tostring(x.verb or '?')) end
            return nil, ('journal entry %s is not the newest applied one: %d newer entr(ies) must be rolled back first — %s')
                :format(tostring(id), #newer, table.concat(names, ', ')), 'not-latest', newer
        end
        e = target
    end
    if not e then return nil, 'nothing applied to roll back' end
    local drifted = {}
    for rel, f in pairs(e.files) do
        local fd = io.open(root .. '/' .. rel, 'r')
        local now = fd and fd:read('a')
        if fd then fd:close() end
        -- a file the apply deleted entirely reads as nil: hash of '' set
        -- at commit covers it
        if hash(now or '') ~= f.after_hash then
            drifted[#drifted + 1] = rel
        end
    end
    if #drifted > 0 then
        return nil, ('refused: %s changed since the apply — rolling back'
            .. ' would clobber newer edits'):format(table.concat(drifted, ', '))
    end
    for rel, f in pairs(e.files) do
        if f.absent then
            -- the apply CREATED this file: undo removes it
            vim.fn.delete(root .. '/' .. rel)
        else
            local fd = io.open(root .. '/' .. rel, 'w')
            if not fd then
                return nil, 'cannot write ' .. rel
            end
            fd:write(f.before)
            fd:close()
        end
    end
    e.status = 'rolled_back'
    write_entry(root, e)
    return e
end

--- Redo the most recently undone entry. Undo/redo form a stack over
--- the id-ordered entries: applied entries are the prefix, rolled-back
--- the suffix — redo re-applies the LOWEST rolled-back entry above
--- every applied one. Every touched file must still contain exactly
--- the entry's before-content (or be absent, for creates); drift
--- refuses. Returns (entry, nil) or (nil, why).
function M.redo(root)
    local top_applied, cand
    for _, e in ipairs(M.list(root)) do -- newest first
        if e.status == 'applied' and not top_applied then top_applied = e end
        if e.status == 'rolled_back'
            and (not top_applied or e.id > top_applied.id) then
            cand = e -- keep walking: the OLDEST such entry wins
        end
    end
    if not cand then return nil, 'nothing rolled back to redo' end
    local drifted = {}
    for rel, f in pairs(cand.files) do
        local fd = io.open(root .. '/' .. rel, 'r')
        local now = fd and fd:read('a')
        if fd then fd:close() end
        local clean = f.absent and now == nil
            or (not f.absent and now ~= nil and hash(now) == f.before_hash)
        if not clean then drifted[#drifted + 1] = rel end
        if not f.after then
            return nil, cand.id .. ' predates redo support (no after-content)'
        end
    end
    if #drifted > 0 then
        return nil, ('refused: %s changed since the undo — redoing would'
            .. ' clobber newer edits'):format(table.concat(drifted, ', '))
    end
    for rel, f in pairs(cand.files) do
        local path = root .. '/' .. rel
        local dir = path:match('^(.*)/[^/]*$')
        if dir then vim.fn.mkdir(dir, 'p') end
        local fd = io.open(path, 'w')
        if not fd then return nil, 'cannot write ' .. rel end
        fd:write(f.after)
        fd:close()
    end
    cand.status = 'applied'
    write_entry(root, cand)
    return cand
end

--- Remove a root's journal entirely (tests, spring cleaning).
function M.wipe(root)
    vim.fn.delete(dir_of(root), 'rf')
end

-- ── RETENTION (CART-0644) ───────────────────────────────────────────────────
-- Nothing pruned these, ever, and `wipe` was called from nowhere in the tree. The
-- entries are a USER RECORD by design — an apply's before-content is the only thing
-- between a bad edit and a lost file — so age is the wrong predicate and "clear the
-- cache" is the wrong instinct.
--
-- ★★ THERE IS A SOUND ONE AND IT NEEDS NO HEURISTIC: A JOURNAL WHOSE ROOT NO LONGER
-- EXISTS IS UNROLLBACKABLE BY CONSTRUCTION. `rollback` verifies the CURRENT content
-- of each file against after_hash before restoring; with the root gone there is no
-- current content, so the entry can never do its job again — today, or in a year.
-- Removing it destroys nothing that was still reachable.
--
-- Measured when this shipped: 27798 journal directories, 27794 of them for
-- `vim.fn.tempname()` roots from ~1949 test runs. 237 MB.

--- The parent of every per-root journal directory.
local function journals_root()
    return vim.fn.stdpath('state') .. '/cartograph'
end

--- The root a journal directory belongs to, read from an ENTRY rather than by
--- reversing the directory name.
--- ⚠ THE NAME IS NOT REVERSIBLE. `dir_of` maps `/`, `\` and `:` all to `%`, so the
--- escape is lossy and un-escaping would guess. Every entry records `root` verbatim,
--- so the authoritative answer is inside the file — read that, and treat a directory
--- with no decodable entry as having no root rather than inventing one.
--- Returns (root, n_entries) or (nil, 0).
local function root_of_dir(dir)
    local n, root = 0, nil
    local it = vim.uv.fs_scandir(dir)
    while it do
        local name = vim.uv.fs_scandir_next(it)
        if not name then break end
        if name:match('%.json$') then
            local fd = io.open(dir .. '/' .. name, 'r')
            if fd then
                local ok, e = pcall(vim.json.decode, fd:read('a'))
                fd:close()
                if ok and type(e) == 'table' and e.id then
                    n = n + 1
                    root = root or e.root
                end
            end
        end
    end
    return root, n
end

--- Every journal directory, classified. Never deletes.
--- Each row: { dir, root, entries, keep = bool, why }
---   keep   the root still exists — the entry can still be rolled back
---   'root-gone'  the root is gone; nothing here is reachable
---   'no-entries' the directory holds no decodable entry, so it protects nothing
---                (and its root cannot be read — see root_of_dir)
function M.survey()
    local base = journals_root()
    local out, it = {}, vim.uv.fs_scandir(base)
    while it do
        local name, ty = vim.uv.fs_scandir_next(it)
        if not name then break end
        if ty == 'directory' and name:match('%.journal$') then
            local dir = base .. '/' .. name
            local root, n = root_of_dir(dir)
            local row = { dir = dir, root = root, entries = n }
            if n == 0 then row.keep, row.why = false, 'no-entries'
            elseif root and vim.uv.fs_stat(root) then row.keep, row.why = true, 'root-exists'
            else row.keep, row.why = false, 'root-gone' end
            out[#out + 1] = row
        end
    end
    table.sort(out, function (a, b) return a.dir < b.dir end)
    return out
end

--- Remove the journals `survey` says are unreachable.
--- ⚠ DRY BY DEFAULT. `opts.apply` must be set explicitly; without it this reports
--- what it would remove and touches nothing. Deleting a user record is not a thing
--- to do as a side effect of asking about it.
--- Returns { removed, kept, entries_removed, rows }
function M.prune(opts)
    local apply = opts and opts.apply
    local rows = M.survey()
    local st = { removed = 0, kept = 0, entries_removed = 0, rows = rows }
    for _, r in ipairs(rows) do
        if r.keep then st.kept = st.kept + 1
        else
            st.removed = st.removed + 1
            st.entries_removed = st.entries_removed + r.entries
            if apply then vim.fn.delete(r.dir, 'rf') end
        end
    end
    st.applied = apply and true or false
    return st
end

return M
