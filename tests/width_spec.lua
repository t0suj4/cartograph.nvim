-- THE WIDTH GATE. The symbols pane has `config.symbols_width` columns of text and
-- no more — `wrap` is off, so nvim clips a longer row with NO marker and the pane
-- silently withholds what it rendered. Measured on a real project before any of
-- this existed: 28 of 35 file rows clipped at 30 columns, and the per-file symbol
-- COUNT was the first casualty because it sits at the far right of the row.
--
-- THE BUDGET LAW (user, [[cartograph-concern-layering]]): "if it cannot fit within
-- that budget, it's probably detail better to be shown somewhere else or a place
-- to descend into." So a row carries ONE identity that FITS, and this spec is the
-- fence for it. The 5 pre-existing pane specs assert what a row SAYS; none assert
-- that a row can be SEEN.
--
-- ★ RE-DECIDED 2026-11-04 (CART-0453, USER 2026-08-19: "we only need to truncate only unreasonably long lines, that
-- way it will stay searchable"). The pane is an ORDINARY BUFFER and `/` over its file list is its best feature — but
-- `/` searches BUFFER TEXT, and names fitted to 30 columns made 24% of mantis's roster unsearchable. So an IDENTITY is
-- no longer fitted to the pane: it stays WHOLE up to IDENT_MAX (80, a semantic bound), the count LEADS the row, and the
-- WINDOW marks a row cut at its edge (`list` + `listchars=extends:>`). FREE TEXT and LISTS still fit the budget — they
-- are detail, not search targets. The cases below that inverted say so, case by case.

local store   = require 'cartograph.store'
local symbols = require 'cartograph.panes.symbols'
local config  = require 'cartograph.config'

local function R(l1, l2)
    return { start = { line = l1, char = 0 }, ['end'] = { line = l2 or l1, char = 0 } }
end
local function mod(file)
    return { id = file, name = file, kind = 'module', file = file, range = R(0), order = 0 }
end
local function fn(id, name, file, l1)
    return { id = id, name = name, kind = 'function', file = file,
        range = R(l1 or 1), order = l1 or 1 }
end

--- Render a level into the real pane buffer and hand back its lines.
local function render(level, ctx_val)
    symbols.buf = nil
    symbols.create()
    symbols.show(level, ctx_val)
    return vim.api.nvim_buf_get_lines(symbols.buf, 0, -1, false)
end

local function widest(lines)
    local w, worst = 0, nil
    for _, l in ipairs(lines) do
        local lw = vim.fn.strdisplaywidth(l)
        if lw > w then w, worst = lw, l end
    end
    return w, worst
end

-- A tree with the three shapes that break naive rendering: a deep path, a
-- basename SHARED by two directories (Von-Neumann really has two railbot.lua),
-- and a basename longer than the whole budget.
local DEEP  = 'prototypes/entity/crash-site-assembling-machine.lua'
local RB1   = 'prototypes/entity/railbot.lua'
local RB2   = 'scenarios/vonNeumann/railbot.lua'
local SHORT = 'data.lua'
local function tree()
    store.ingest({ schema = 1, root = '/x', edges = {}, nodes = {
        mod(SHORT), mod(DEEP), mod(RB1), mod(RB2),
        fn('f1', 'build_it', DEEP, 3), fn('f2', 'tick', RB1, 4),
        fn('f3', 'spawn', RB2, 5), fn('f4', 'main', SHORT, 6),
    } })
end

-- ── the budget is DECLARED, not hardcoded ───────────────────────────────────

test('width: an identity row is the SAME TEXT at any pane budget — names are not fitted to it (CART-0453)',
    function ()
    eq(30, config.symbols_width)   -- still the declared pane; free text and lists fit it
    tree()
    local at30 = render('files')
    config.symbols_width = 20
    local at20 = render('files')
    config.symbols_width = 30
    eq(at30, at20, 'the roster does not change with the pane: `/` finds the same names at any width')
end)

-- ── identity fits, and stays UNAMBIGUOUS ────────────────────────────────────

test('width: every file row LEADS with its count and carries its WHOLE name, at every files mode (CART-0453)',
    function ()
    tree()
    for _, mode in ipairs({ 'flat', 'layers' }) do
        symbols.files_mode = mode
        local lines = render('files')
        local rows = 0
        for i, l in ipairs(lines) do
            local f = symbols.line_file[i]
            if f and symbols.line_kind[i] == 'file' then
                rows = rows + 1
                ok(l:find('^%s*%(%d+%) '), ('%s mode: the count leads: %s'):format(mode, l))
                ok(l:find(symbols.shortpath(f), 1, true), ('%s mode: the name is whole: %s'):format(mode, l))
                ok(not l:find('…', 1, true), ('%s mode: nothing elided under IDENT_MAX: %s'):format(mode, l))
            end
        end
        ok(rows >= 4, mode .. ' mode: every file has a row: ' .. rows)
    end
    symbols.files_mode = 'flat'
end)

test('width: the pane WINDOW marks a row cut at its edge — `list` + extends / precedes (CART-0453)', function ()
    tree()
    symbols.buf = nil
    symbols.create()
    vim.cmd('vsplit')
    local win = vim.api.nvim_get_current_win()
    vim.api.nvim_win_set_buf(win, symbols.buf)
    symbols.attach(win)
    local wl, lc = vim.wo[win].list, vim.wo[win].listchars
    vim.api.nvim_win_close(win, true)
    ok(wl, 'list is on, so the cut is drawn')
    ok(lc:find('extends:>', 1, true) and lc:find('precedes:<', 1, true), 'both edges are marked: ' .. lc)
    ok(lc:find('tab:', 1, true), 'and tab is set, or `list` would show source tabs as ^I: ' .. lc)
end)

-- ── the LAYER roster: what replaced the include tree ────────────────────────
-- Reported from the browser: 524 files rendered 3353 rows, `/config_api.php`
-- matched 252 of them, and a 42-column indent left rows blank in a 30-column
-- pane. The measured cause was that a drawn tree's DEPTH is not a property of a
-- file (37% of mantis's files, 50% of ours, were drawn at more than one depth;
-- config_api.php at 23). These pin the three properties that fix made load-
-- bearing. RED before it: the old renderer expanded every root.

--- Two leaves, one layer above them, and a 3-file CYCLE — the shape a fixture
--- without cycles cannot fence at all. THE NAMES FIGHT THE LAYERING ON PURPOSE:
--- alphabetical order is the exact REVERSE of level order, so a test that passes
--- under the flat renderer is not testing this one. (Written after the first cut
--- of these specs stayed green with the layer roster stashed out.)
local function layered()
    local function imp(a, b) return { kind = 'import', from = a, to = b } end
    store.ingest({ schema = 1, root = '/x', nodes = {
        mod('z_leaf_a.lua'), mod('z_leaf_b.lua'), mod('m_mid.lua'),
        mod('a_ring1.lua'), mod('a_ring2.lua'), mod('a_ring3.lua'),
    }, edges = {
        imp('m_mid.lua', 'z_leaf_a.lua'), imp('m_mid.lua', 'z_leaf_b.lua'),
        imp('a_ring1.lua', 'a_ring2.lua'), imp('a_ring2.lua', 'a_ring3.lua'),
        imp('a_ring3.lua', 'a_ring1.lua'), imp('a_ring1.lua', 'm_mid.lua'),
    } })
end

test('layers: EVERY file appears EXACTLY once — `/` over the pane is a total search',
    function ()
    layered()
    symbols.files_mode = 'layers'
    local lines = render('files')
    local seen, dups = {}, {}
    for r = 1, #lines do
        local f = symbols.line_file[r]
        if f then
            if seen[f] then dups[#dups + 1] = f end
            seen[f] = true
        end
    end
    eq({}, dups)                        -- the old tree drew a shared file 5.9x on average
    eq(6, vim.tbl_count(seen))          -- and every file is still here
    -- 6 files + the one cycle announcement, and nothing else: the flat renderer
    -- would give exactly 6, so this row count is what makes the test discriminate
    eq(7, #lines)
    symbols.files_mode = 'flat'
end)

test('layers: level ASCENDS, so the roster reads as load order', function ()
    layered()
    symbols.files_mode = 'layers'
    local lines = render('files')
    local at = {}
    for r = 1, #lines do
        local f = symbols.line_file[r]
        if f then at[f] = r end
    end
    -- a leaf requires nobody, so it comes first; mid needs the leaves; the ring
    -- needs mid. Depth is the CONDENSED one: the three ring files share a level
    -- and so are adjacent, in any order among themselves.
    ok(at['z_leaf_a.lua'] < at['m_mid.lua'], 'leaves before what requires them')
    ok(at['m_mid.lua'] < at['a_ring1.lua'], 'and before the component above')
    local ring = { at['a_ring1.lua'], at['a_ring2.lua'], at['a_ring3.lua'] }
    table.sort(ring)
    eq(ring[1] + 2, ring[3], 'a cycle renders as one contiguous run')
    symbols.files_mode = 'flat'
end)

test('layers: a cycle ANNOUNCES itself, and the announcement fits the budget',
    function ()
    layered()
    symbols.files_mode = 'layers'
    local lines = render('files')
    local said
    for _, l in ipairs(lines) do if l:find('cycle', 1, true) then said = l end end
    ok(said, 'the mutually-recursive component is named, not drawn as depth')
    ok(said:find('3', 1, true), 'and says how many files: ' .. tostring(said))
    -- the row that was written to FIX clipping must not itself clip: the first
    -- cut of it read "── cycle: N files, mutually recursive ──" at 41 columns
    ok(vim.fn.strdisplaywidth(said) <= 30,
        ('the cycle row is chrome and obeys the budget: %d cols'):format(
            vim.fn.strdisplaywidth(said)))
    symbols.files_mode = 'flat'
end)

test('width: a SHARED basename keeps the parent that separates it', function ()
    -- the failure this prevents: two rows both reading `railbot.lua`, or twelve
    -- reading `init.lua`. Dropping the prefix is allowed; ambiguity is not.
    tree()
    local lines = render('files')
    local hits = {}
    for _, l in ipairs(lines) do
        if l:find('railbot', 1, true) then hits[#hits + 1] = l end
    end
    eq(2, #hits)
    ok(hits[1] ~= hits[2], 'the two railbot rows are distinguishable: '
        .. table.concat(hits, ' | '))
    ok(hits[1]:find('entity') or hits[2]:find('entity'),
        'and the separating parent is what was kept: ' .. table.concat(hits, ' | '))
end)

test('width: a UNIQUE basename drops its prefix entirely', function ()
    tree()
    local lines = render('files')
    local found
    for _, l in ipairs(lines) do if l:find('machine', 1, true) then found = l end end
    ok(found, 'the deep file has a row')
    ok(not found:find('prototypes', 1, true),
        'the directory prefix is gone (it is detail): ' .. found)
    ok(found:find('%(1%)'), 'and the COUNT survived — it is what the roster is scanned for: '
        .. found)
end)

test('width: an identity elides only past IDENT_MAX, and then with a MARK, never silently (CART-0453)',
    function ()
    tree()
    local lines = render('files')
    local found
    for _, l in ipairs(lines) do if l:find('machine', 1, true) then found = l end end
    -- `crash-site-assembling-machine.lua` is 33 cols: past the 30-col pane, far under IDENT_MAX — WHOLE, so `/`
    -- finds it (it used to read `crash-sit…chine.lua` and `/assembling` found nothing)
    ok(found:find('crash-site-assembling-machine.lua', 1, true), 'whole in the buffer: ' .. found)
    local long = ('k'):rep(60) .. '_' .. ('z'):rep(40) .. '.lua'
    local cut = symbols.fit_identity(long, '', '')
    ok(cut:find('…', 1, true), 'past IDENT_MAX the elision is marked: ' .. cut)
    ok(cut:find('^kkk') and cut:find('lua$'), 'both ends kept (both carry signal): ' .. cut)
    ok(vim.fn.strdisplaywidth(cut) <= symbols.IDENT_MAX, 'and it fits the bound')
end)

test('width: the full path is never LOST — line_file keeps it', function ()
    -- the label is for the eye; every consumer (hover, gf, staging, the source
    -- pane) reads line_file, so shortening a row must not shorten a path
    tree()
    render('files')
    local paths = {}
    for _, f in pairs(symbols.line_file) do paths[f] = true end
    ok(paths[DEEP], 'the deep path is intact behind its row')
    ok(paths[RB1] and paths[RB2], 'both railbot paths are intact')
end)

-- ── the disclosure home: descend ────────────────────────────────────────────

test('width: descending a file DISCLOSES the directory it dropped', function ()
    -- the law says overflow goes somewhere else or behind a descend. This is the
    -- descend: a dim breadcrumb above the header, only when something was dropped.
    tree()
    local lines = render('file', DEEP)
    ok(lines[1]:find('prototypes/entity'), 'the dropped prefix is here: ' .. lines[1])
    ok(lines[2]:find('machine'), 'above the file itself: ' .. tostring(lines[2]))
    ok(lines[1]:find('prototypes/entity/', 1, true), 'the breadcrumb is WHOLE (CART-0453): ' .. lines[1])
    ok(lines[2]:find('^%(%d+%) crash%-site%-assembling%-machine%.lua'), 'the header leads with its count, name whole: '
        .. tostring(lines[2]))
    -- a root file dropped nothing, so it gets no breadcrumb (no empty chrome)
    local flat = render('file', SHORT)
    ok(flat[1]:find('data%.lua'), 'a root file has no breadcrumb: ' .. flat[1])
end)

test('width: the file header still maps to its row after a breadcrumb', function ()
    -- the header row is no longer row 1 when a breadcrumb precedes it; anything
    -- reading file_header (the move destination marker) must follow it
    tree()
    render('file', DEEP)
    eq(2, symbols.file_header[DEEP])
    render('file', SHORT)
    eq(1, symbols.file_header[SHORT])
end)

-- ── free TEXT rows: the detail lens ─────────────────────────────────────────
-- Found by a :CartographFeedback entry, which froze the rows it was filed on and
-- so made them measurable after the fact: the detail lens emitted rows up to 82
-- columns — 7 of 15 on one function — into a 30-column pane. The budget work had
-- reached identity rows and never these, and the ratchet below only ever measured
-- the `files` and `ws` altitudes, so nothing was watching.

test('width: free TEXT elides at the TAIL, where an identity elides the middle',
    function ()
    -- a statement reads left to right: the front says which local is being
    -- assigned, so keeping the front is what keeps the row meaningful
    local got = symbols.fit_text('local vonnCharacter = player.surface.create_entity{x=1}', '  ')
    eq(28, vim.fn.strdisplaywidth(got))     -- 30 minus the 2-column indent
    eq('local vonnCharacter = playe…', got) -- head kept, loss MARKED
    -- and an identity elides the MIDDLE instead — once it is past IDENT_MAX (CART-0453)
    local id = symbols.fit_identity('crash-site-' .. ('assembling-'):rep(8) .. 'machine.lua', '', '')
    assert(id:match('^crash'), id)
    assert(id:match('lua$'), id)  -- both ends carry signal for a name
    assert(id:find('…', 1, true), 'the elision must be marked')
end)

test('width: text that already fits is passed through byte-identical', function ()
    eq('local x = 1', symbols.fit_text('local x = 1', '  '))
end)

test('width: the budget, not a hardcoded bound, decides the fit', function ()
    local saved = config.symbols_width
    config.symbols_width = 50
    eq(48, vim.fn.strdisplaywidth(symbols.fit_text(('x'):rep(200), '  ')))
    config.symbols_width = saved
end)

--- The PROSE rows of the files + ws altitudes over this file's tree: rows wider than 30 columns that are not a file row.
--- ★ IT MEASURES ITS OWN FIXTURE (CART-1255). A parallel worker runs many specs in one process, and the count reads
--- the WORKING SET, which is process state. A working set another spec left under the same root `/x` survives this
--- tree's ingest (a refresh of the same root keeps the set: CART-1293), and each of its unresolved refs is a
--- `? name file — unresolved` prose row that also replaces the empty note: 2 leaked refs read 2, one short one read 0.
--- So the count pins an empty set and puts the found one back. (The pane budget and the files mode were measured too:
--- a leaked 50 or `layers` leaves this count unchanged — the empty note is not fitted and every files row is a file row.)
local function prose_rows()
    local saved = store.workset
    tree()
    store.workset = { ids = {}, refs = {}, pending = {}, last = nil }
    local rows = {}
    for _, level in ipairs({ 'files', 'ws' }) do
        for i, l in ipairs(render(level)) do
            -- (an IDENTITY row may overflow by design since CART-0453 — whole for `/`, marked by the window — so the
            -- ratchet counts PROSE rows: those that are not a file row)
            if vim.fn.strdisplaywidth(l) > 30 and not symbols.line_file[i] then rows[#rows + 1] = level .. ': ' .. l end
        end
    end
    store.workset = saved
    return rows
end

test('width: PROSE rows are the known overflow class, and it does not grow',
    function ()
    -- Notes and empty-state sentences ("(no callers found — entry point, or
    -- dynamically dispatched)") are prose, not identities: they cannot fit 30
    -- columns and shrinking a name to make room would be the worse trade. They
    -- are DEBT with a home already designed (hover / virt_lines), so this counts
    -- them and refuses growth rather than pretending the pane is clean.
    local rows = prose_rows()
    eq(1, #rows, vim.inspect(rows)) -- the ws empty note: "(empty — 'm' on a symbol marks it)"
end)

test('width: the PROSE count is the fixture\'s, whatever working set an earlier spec in the worker left (CART-1255)',
    function ()
    -- what a co-tenant spec under the same root can leave behind: two marked members that did not resolve here
    local saved = store.workset
    store.workset = { ids = {}, refs = {}, last = nil, pending = {
        { name = 'a_member_another_spec_marked', file = RB2 },
        { name = 'and_a_second_one', file = DEEP } } }
    local rows = prose_rows()
    eq(1, #rows, vim.inspect(rows))
    eq(2, #store.workset.pending, 'and the set it found is put back')
    store.workset = saved
end)

-- ── LISTS: packed, with the remainder COUNTED ─────────────────────────────────
-- MEASURED on a real function (k-lib.lua::script.register_object, reported via
-- :CartographFeedback): the plain `fn` altitude — the most-seen view in the pane —
-- put 4 of its 7 rows past the budget, the widest at 81 columns in a 30-column
-- window. `inputs:` and the per-statement reads are LISTS, and a list must not be
-- elided like an identity: a truncated list reads as complete. So it packs what fits
-- and counts what it withheld, the same way the mode strip degrades.

test('append_list: packs what fits and counts the rest', function ()
    config.symbols_width = 30
    local got = symbols.append_list('inputs:', ' ',
        { 'events', 'k_lib_events', 'on_init', 'k_lib_on_init', 'on_nth_tick' })
    ok(vim.fn.strdisplaywidth(got) <= 30, ('%d cols: %s'):format(
        vim.fn.strdisplaywidth(got), got))
    ok(got:find('+%d'), 'the withheld names are counted: ' .. got)
    ok(got:find('events', 1, true), 'and what fit is shown: ' .. got)
end)

test('append_list: a list that fits whole gains no count', function ()
    config.symbols_width = 30
    local got = symbols.append_list('inputs:', ' ', { 'a', 'b' })
    eq('inputs: a, b', got)
end)

test('append_list: an empty list adds nothing at all', function ()
    eq('inputs:', symbols.append_list('inputs:', ' ', {}))
end)

test('append_list: the LEAD survives even when no item fits, so the count says'
    .. ' what it counts', function ()
    config.symbols_width = 14
    local got = symbols.append_list('  x', '  ← ',
        { 'a_very_long_identifier', 'another_one' })
    ok(got:find('←', 1, true), 'the relation is still named: ' .. got)
    ok(got:find('+2', 1, true), 'and both are counted: ' .. got)
    config.symbols_width = 30
end)

test('append_list: the count is honest about the exact remainder', function ()
    config.symbols_width = 20
    local got = symbols.append_list('·', ' ', { 'alpha', 'beta', 'gamma', 'delta' })
    local n = tonumber(got:match('%+(%d+)'))
    local shown = 0
    for _, name in ipairs({ 'alpha', 'beta', 'gamma', 'delta' }) do
        if got:find(name, 1, true) then shown = shown + 1 end
    end
    eq(4, shown + (n or 0), 'shown + counted must equal the whole list: ' .. got)
    config.symbols_width = 30
end)

test('fn view: a real function with many inputs fits every row', function ()
    config.symbols_width = 30
    local root = vim.fn.tempname()
    vim.fn.mkdir(root, 'p')
    local fd = assert(io.open(root .. '/m.lua', 'w'))
    fd:write(table.concat({
        'local alpha, beta, gamma, delta, epsilon = 1, 2, 3, 4, 5',
        'local function register_object(object)',
        '\tobject.one = alpha',
        '\tobject.two = beta',
        '\tobject.three = gamma',
        '\tobject.four = delta',
        '\tobject.five = epsilon',
        '\treturn object',
        'end',
        'return register_object',
    }, '\n'))
    fd:close()
    local data = require('cartograph.providers.treesitter').extract(root, {})
    store.ingest(data)
    local id
    for _, n in ipairs(data.nodes) do
        if n.name == 'register_object' then id = n.id end
    end
    ok(id, 'the fixture fn was extracted')
    symbols.buf = nil
    symbols.create()
    symbols.view = { level = 'fn', fn = id }
    symbols.render()
    local over = {}
    for i, l in ipairs(vim.api.nvim_buf_get_lines(symbols.buf, 0, -1, false)) do
        local w = vim.fn.strdisplaywidth(l)
        if w > 30 then over[#over + 1] = ('row %d = %d cols: %s'):format(i, w, l) end
    end
    eq({}, over, 'the default altitude must not clip')
end)

test('width: with the count leading, the NAME is still the highlighted section and the count is dim (CART-0453)',
    function ()
    tree()
    local lines = render('files')
    local row
    for i, l in ipairs(lines) do if l:find('crash-site-assembling-machine.lua', 1, true) then row = i end end
    ok(row, 'the deep file has a row')
    local l = lines[row]
    local c0 = l:find('crash', 1, true) - 1 -- 0-based byte where the name starts
    local sec, dim
    for _, m in ipairs(vim.api.nvim_buf_get_extmarks(symbols.buf, -1, { row - 1, 0 }, { row - 1, -1 }, { details = true })) do
        local d = m[4]
        if d.hl_group == 'CartographSection' then sec = { m[3], d.end_col } end
        if d.hl_group == 'CartographDim' and m[3] == 0 then dim = { m[3], d.end_col } end
    end
    eq({ c0, c0 + #'crash-site-assembling-machine.lua' }, sec, 'the section highlight is exactly the name: ' .. l)
    eq({ 0, c0 }, dim, 'and the leading count is dim')
end)
