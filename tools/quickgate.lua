-- quickgate — THE QUICK PINNED GATES AT EVERY COMMIT (CART-2240).
--
--   nvim --headless -u NONE -l tools/quickgate.lua [--list]
--
-- nio's pin went red at 50fc5815 (CART-2144) and stayed red for two days: that commit's own message counted "nio 4",
-- yet nothing re-ran a sub-second gate (CART-2239). The pre-commit hook now runs this.
--
-- WHICH GATES: derived, never listed. Every pinned corpus (corpora.lua `expected`) whose root is present and whose
-- source, .git aside, totals at most QUICK_BYTES (1 MB). Measured 2026-11-21: synjava / synjs / synlua 0.2-0.3 s,
-- mootools 0.8 s, nio 0.6 s, jquery 1.2 s; the next-smallest, ruby (2 MB), already takes 3 s. A corpus pinned to a rev
-- whose checkout moved or is dirty is SKIPPED, said so: its counts would measure the corpus, not the commit.
--
-- WHAT IT CHECKS: the gate's count claim only (refs, nodes; tools/gate.lua's own numbers, one cold extract each, all
-- in this one process). Not the per-item baseline diff: snapshots live in the local cache, so a fresh clone has none.
--
-- A GATE ALREADY RED is not a license to drift further. Its corpora.lua entry carries `red = { refs, nodes, ticket }`:
-- the counts it is KNOWN to show and the ticket that owns attributing them. The calibrated `expected` stays untouched
-- (a red gate is never re-pinned unread). The hook then holds the red gate to `red`: any further move fails, as does a
-- red gate that came back to `expected` with its `red` entry still there (delete it then).
local REPO = vim.fn.fnamemodify(debug.getinfo(1, 'S').source:sub(2), ':p:h:h')
local M = {}

M.QUICK_BYTES = 1024 * 1024
M.TIMEOUT_S = 600 -- the wall-clock budget of one whole run (measured 2026-11-21: about 4 s)

--- total size of the files under root (dot-dirs such as .git skipped), stopping once past `limit`; nil = no root
function M.source_bytes(root, limit)
    local uv = vim.uv or vim.loop
    if not uv.fs_stat(root) then return nil end
    local total = 0
    local function walk(dir)
        local fs = uv.fs_scandir(dir)
        while fs do
            local name, ty = uv.fs_scandir_next(fs)
            if not name then break end
            if name:sub(1, 1) ~= '.' then
                local p = dir .. '/' .. name
                if ty == 'directory' then
                    walk(p)
                elseif ty == 'file' then
                    local st = uv.fs_stat(p)
                    total = total + (st and st.size or 0)
                end
                if total > limit then return end
            end
        end
    end
    walk(root)
    return total
end

--- the quick set: names of pinned corpora (with a root on this machine) of at most `limit` source bytes, sorted.
--- `size` is injectable for the spec (name, corpus, limit -> bytes | nil)
function M.select(reg, limit, size)
    size = size or function (_, c, lim) return M.source_bytes(c.root, lim) end
    local out = {}
    for name, c in pairs(reg) do
        if c.expected and c.root then
            local b = size(name, c, limit)
            if b and b <= limit then out[#out + 1] = name end
        end
    end
    table.sort(out)
    return out
end

--- the verdict for one corpus's counts: ok, message
function M.verdict(c, refs, nodes)
    local e, r = c.expected, c.red
    local at_pin = (not e.refs or refs == e.refs) and (not e.nodes or nodes == e.nodes)
    if r then
        if at_pin then
            return false, ('back at its pin (refs %d, nodes %d): delete its `red` entry (%s)'):format(refs, nodes, tostring(r.ticket))
        end
        if refs == r.refs and nodes == r.nodes then
            return true, ('known red, unchanged: refs %d (pin %s), nodes %d (pin %s), %s'):format(
                refs, tostring(e.refs), nodes, tostring(e.nodes), tostring(r.ticket))
        end
        return false, ('known red and MOVED: refs %d (red %s, pin %s), nodes %d (red %s, pin %s), %s'):format(
            refs, tostring(r.refs), tostring(e.refs), nodes, tostring(r.nodes), tostring(e.nodes), tostring(r.ticket))
    end
    if at_pin then return true, ('refs %d, nodes %d'):format(refs, nodes) end
    return false, ('RED: refs %d==%s, nodes %d==%s — attribute and re-pin, or record `red` with a ticket'):format(
        refs, tostring(e.refs), nodes, tostring(e.nodes))
end

function M.run()
    local bench = dofile(REPO .. '/tools/bench.lua')
    bench.bootstrap()
    local census = require 'cartograph.census'
    local reg = dofile(REPO .. '/tools/corpora.lua')
    local names = M.select(reg, M.QUICK_BYTES)
    local failed = 0
    for _, name in ipairs(names) do
        local c = bench.corpus(name)
        if c.rev and not (bench.same_rev(c.rev, c.git and c.git.rev) and not c.git.dirty) then
            print(('quickgate %-10s SKIP: pinned @ %s, checkout @ %s%s'):format(name, c.rev,
                tostring(c.git and c.git.rev), c.git and c.git.dirty and ' (dirty)' or ''))
        else
            local data = bench.extract(name, { cold = true })
            local cs = census.take(data)
            local ok, msg = M.verdict(reg[name], cs.edges.by_kind.ref or 0, cs.nodes.total)
            print(('quickgate %-10s %s %s'):format(name, ok and 'ok  ' or 'FAIL', msg))
            if not ok then failed = failed + 1 end
        end
    end
    print(('quickgate: %d corpus(es) at <= %d bytes, %d failed'):format(#names, M.QUICK_BYTES, failed))
    return failed == 0 and 0 or 1
end

if not pcall(debug.getlocal, 4, 1) then
    if vim.tbl_contains(vim.v.argv or {}, '--list') then
        print(table.concat(M.select(dofile(REPO .. '/tools/corpora.lua'), M.QUICK_BYTES), ' '))
        os.exit(0)
    end
    -- (the whole quick run takes seconds; a hang here would block every commit, CART-2248)
    dofile(REPO .. '/tools/bench.lua').watchdog(M.TIMEOUT_S, 'quickgate')
    os.exit(M.run())
end
return M
