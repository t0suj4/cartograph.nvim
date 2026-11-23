-- THE SUITE RUNS OUT OF THE TREE IT IS IN. A fence, not a feature.
--
-- CART-0440, measured: four specs named the author's own checkout instead of the
-- running one. Two consequences, and the second is the worse:
--   1. THE SUITE WAS NOT LOCATION-INDEPENDENT. `profile.load` resolves its artifact
--      through the RUNNING tree while the fixed path pointed elsewhere, so the file
--      a test stamped was not the file it loaded: 1780/1 from a worktree against
--      1780/0 from the main tree, same commit.
--   2. A RUN FROM ANY OTHER TREE MUTATED THE MAIN CHECKOUT. One spec `touch`ed a
--      TRACKED artifact there. Content unchanged, mtime not — and mtime is exactly
--      what this project's cache validity is keyed on, so a worktree suite could
--      invalidate the main tree's warm cache, and two workers running suites in
--      parallel perturbed each other through a file neither was working on.
-- That is what made tools/worktree.sh's isolation claim true of edits and FALSE of the
-- suite. It survived because nothing fenced it; this is the fence.
--
-- Scope is tests/ only. tools/ drivers legitimately name external corpora
-- (~/git/discourse, ~/git/zig) — they are dev drivers a human points at a corpus,
-- not a suite that must be green from any checkout.

-- Built by concatenation so this fence does not match ITSELF: the needles must not
-- appear contiguously in this file's own source.
local NEEDLES = {
    ['~/gi' .. 't/'] = 'a checkout under the home dir',
    ['/hom' .. 'e/'] = 'an absolute home path',
    ['/User' .. 's/'] = 'an absolute home path',
    ['cartograph.nvi' .. 'm/'] = 'a named checkout of this project',
}

-- the ONE allowed home-relative path: the treesitter parser install, which is a
-- machine-level dependency of nvim itself and read-only (every use is guarded by an
-- isdirectory check and skips when absent). It is not a checkout of this project.

--- Every CODE line of the suite, as (basename, lineno, text). Full-line comments are
--- skipped and that is deliberate, measured on the first run of this fence: it flagged
--- three comments, all of them provenance citing an external corpus by path
--- (luals_known_wrong's LESSONS.md, treesitter_spec's zig census, and this file's own
--- prose). A comment naming where a fixture CAME FROM is documentation; it makes
--- nothing location-dependent, because nothing reads it. What must be fenced is a path
--- the suite USES.
local function code_lines(fn)
    for _, path in ipairs(vim.fn.glob(repo('tests') .. '/*.lua', false, true)) do
        local fd = io.open(path, 'rb')
        if fd then
            local n = 0
            for line in fd:lines() do
                n = n + 1
                if not line:match('^%s*%-%-') then
                    fn(vim.fn.fnamemodify(path, ':t'), n, line)
                end
            end
            fd:close()
        end
    end
end

test('isolation: no spec names a checkout — the suite reads only the RUNNING tree',
    function ()
    ok(vim.fn.isdirectory(repo('tests')) == 1, 'repo() found the suite: ' .. repo())
    local hits = {}
    code_lines(function (file, n, line)
        for needle, why in pairs(NEEDLES) do
            if line:find(needle, 1, true) then
                hits[#hits + 1] = ('%s:%d %s (%s)'):format(file, n, why, needle)
            end
        end
    end)
    table.sort(hits)
    -- use repo() from tests/run.lua instead: it resolves the tree this suite is
    -- running from, and a path built from it can never point at another checkout
    eq({}, hits)
end)

test('isolation: repo() names the very tree the modules were loaded from', function ()
    -- the fix is only worth anything if repo() and `require` agree. If a suite ever
    -- ran in tree A against modules from tree B, every repo()-resolved path would be
    -- honest about the wrong tree — the same class of bug one layer up.
    local root = repo()
    ok(root:sub(1, 1) == '/', 'repo() is absolute: ' .. root)
    eq(1, vim.fn.filereadable(root .. '/tests/run.lua'), 'and holds this runner')
    local src = vim.fn.fnamemodify(
        debug.getinfo(require('cartograph.validity').contribute, 'S').source:sub(2), ':p')
    eq(root .. '/lua/cartograph/validity.lua', src,
        'the loaded module comes from the tree repo() names')
end)

test('isolation: a spec that moves a file stamp owns the file it moves', function ()
    -- the WRITE half of CART-0440. A stamp-moving test either works in a temp dir or
    -- restores what it changed; what it must never do is leave a tracked artifact of
    -- ANY checkout with a moved mtime, because that silently invalidates a warm cache.
    -- Shelling out to `touch` is how the original did it, and it cannot restore
    -- (there is nothing to restore TO once the old mtime is gone) — so it is banned
    -- in tests/ outright. vim.uv.fs_utime takes an explicit time and is reversible — on a PRIVATE file: inside the
    -- checkout even a restored move is seen by the parallel workers beside it, and tests/run.lua refuses it (CART-2300).
    local hits = {}
    code_lines(function (file, n, line)
        if line:find("'touc" .. "h'", 1, true) or line:find('"touc' .. 'h"', 1, true) then
            hits[#hits + 1] = ('%s:%d'):format(file, n)
        end
    end)
    table.sort(hits)
    eq({}, hits) -- move a stamp with vim.uv.fs_utime, on a private copy
end)

test('isolation: the runner refuses to move a stamp inside the checkout, or write under its lua/ (CART-2300)', function ()
    -- validity_spec once moved a tracked profile's mtime and put it back; a worker beside it saved a graph on one side
    -- of that window and reopened it on the other: a silent cold, 6 of 15 full runs. The refusal must come BEFORE the
    -- move — a check after it is the window again. (The calls below would be no-ops if they went through: the file's
    -- own times, and an append of nothing.)
    local root = repo()
    local art = root .. '/lua/cartograph/spec/profile/lua-factorio.lua'
    local st = assert(vim.uv.fs_stat(art))
    local okm, err = pcall(vim.uv.fs_utime, art, st.atime.sec, st.mtime.sec)
    eq(false, okm, 'fs_utime inside the checkout is refused')
    ok(tostring(err):find('CART-2300', 1, true), tostring(err))
    local okw, werr = pcall(io.open, art, 'a')
    eq(false, okw, 'opening a file under lua/ to write is refused')
    ok(tostring(werr):find('CART-2300', 1, true), tostring(werr))
    -- and what a spec SHOULD do still works: a private file
    local priv = vim.fn.tempname()
    local fd = assert(io.open(priv, 'w')); fd:write('x'); fd:close()
    local ps = assert(vim.uv.fs_stat(priv))
    ok(vim.uv.fs_utime(priv, ps.atime.sec, ps.mtime.sec + 5), 'a private stamp moves')
    local r = assert(io.open(art, 'r')); r:close() -- reading the checkout is fine
    vim.fn.delete(priv)
end)

test('isolation: the runner FAILS a test that leaves a validity contributor registered, and removes it (CART-2300)', function ()
    -- validity_spec left `aaa_test` registered; every graph its worker saved afterwards carried it in its key, and a
    -- fresh process read those graphs as stale (a silent cold). Run the REAL runner over a fixture suite.
    local root = vim.fn.tempname()
    vim.fn.mkdir(root .. '/tests', 'p')
    local me = repo()
    vim.fn.writefile(vim.fn.readfile(me .. '/tests/run.lua'), root .. '/tests/run.lua')
    local fd = assert(io.open(root .. '/tests/a_spec.lua', 'w'))
    fd:write(([[
vim.opt.rtp:prepend(%q)
local V = require 'cartograph.validity'
test('leaks', function () V.contribute('leaky_test', function () return 'L' end) end)
test('after', function () assert(V.contributor('leaky_test') == nil, 'the runner removed it') end)
]]):format(me))
    fd:close()
    local r = vim.system({ 'nvim', '--headless', '-u', 'NONE', '--noplugin', '-l', root .. '/tests/run.lua' },
        { cwd = root, text = true, env = { JOBS = '1', SPEC = '' } }):wait(120000)
    local out = (r.stderr or '') .. (r.stdout or '')
    vim.fn.delete(root, 'rf')
    ok(out:find('1 passed, 1 failed', 1, true), out)
    ok(out:find('FAIL  leaks', 1, true) and out:find('leaky_test', 1, true) and out:find('CART-2300', 1, true), out)
    ok(out:find('ok    after', 1, true), 'the next test runs with it removed: ' .. out)
end)
