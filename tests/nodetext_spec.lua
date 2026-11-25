-- CART-1913 (flowpath FLOW-0038 / FLOW-0047): mentions + edges_callers found gfilter's definition and its callers, but
-- reading WHAT it does took sed on the snapshot — no verb returned a body. node_text answers a definition's source: whole
-- lines of its span, as the file holds them, or a window inside it; clipped by lines and bytes with a note naming where
-- to continue; and a file changed since the graph read it REFUSES rather than cutting new text at old lines.
--
-- The oracle is the FILE: the text returned is exactly lines start..end of what was written.

local ts = require 'cartograph.providers.treesitter'
local store = require 'cartograph.store'
local agent = require 'cartograph.agent'

local function w(path, text)
    vim.fn.mkdir(vim.fs.dirname(path), 'p')
    local fd = assert(io.open(path, 'w')); fd:write(text); fd:close()
end

local SRC = {
    'local M = {}',                      -- 1
    'local function gfilter(o, cls)',    -- 2
    '  if o.cls == cls then',            -- 3
    '    return o',                      -- 4
    '  end',                             -- 5
    '  return nil',                      -- 6
    'end',                               -- 7
    'M.gfilter = gfilter',               -- 8
    'return M',                          -- 9
}

local function open(files)
    local root = vim.fn.tempname()
    for rel, text in pairs(files) do w(root .. '/' .. rel, text) end
    local d = ts.extract(root); d.root = root
    store.ingest(d)
    return root
end

local function idof(name)
    for _, n in ipairs(store.data.nodes) do if n.name == name and n.kind == 'function' then return n.id end end
end

-- strict UTF-8: every lead byte followed by exactly its continuation bytes (vim.str_utf_end reads a truncated lead
-- byte as a whole one-byte character, so it cannot see a cut inside a character)
local function utf8_ok(s)
    local i = 1
    while i <= #s do
        local c = s:byte(i)
        local n = c < 0x80 and 0 or c >= 0xF0 and 3 or c >= 0xE0 and 2 or c >= 0xC0 and 1 or -1
        if n < 0 then return false end
        for j = 1, n do
            local d = s:byte(i + j)
            if not d or d < 0x80 or d >= 0xC0 then return false end
        end
        i = i + n + 1
    end
    return true
end

local function note(a, kind)
    for _, n in ipairs(a.notes or {}) do if n.kind == kind then return n end end
end

test('node_text: a definition\'s whole span, by id, by ref and by a line inside it — the file\'s own lines (CART-1913)', function ()
    local root = open({ ['a.lua'] = table.concat(SRC, '\n') .. '\n' })
    local want = table.concat(SRC, '\n', 2, 7)
    local a, st = agent.answer(store, 'node_text', { node = idof('gfilter') })
    eq('ok', st)
    eq(1, #a.result)
    local r = a.result[1]
    eq({ 2, 7, 2, 7 }, { r.start_line, r.end_line, r.from, r.to })
    eq(want, r.text)
    eq(nil, note(a, 'clipped'), 'the whole span fits: no clip note')
    eq(nil, note(a, 'unstamped'), 'a stamped, unchanged file: no age note')
    eq({ vim.NIL, vim.NIL }, { r.from_col, r.to_col }, 'whole lines: no column cut (CART-2313)')
    eq({ 1, 3 }, { r.start_col, r.end_col }, 'the span\'s columns: `local` .. `end` of line 7')
    -- (the durable ref from the same row addresses the same text; a line inside it too)
    eq(want, agent.answer(store, 'node_text', { ref = r.ref }).result[1].text)
    eq(want, agent.answer(store, 'node_text', { file = 'a.lua', line = 4 }).result[1].text)
    -- a WINDOW inside the span
    local b = agent.answer(store, 'node_text', { node = idof('gfilter'), from = 3, to = 5 })
    eq(table.concat(SRC, '\n', 3, 5), b.result[1].text)
    eq({ 3, 5 }, { b.result[1].from, b.result[1].to })
    eq(table.concat(SRC, '\n', 6, 7), agent.answer(store, 'node_text', { node = idof('gfilter'), from = 6 }).result[1].text)
    vim.fn.delete(root, 'rf')
end)

test('node_text: a window outside the span is a usage error naming the span — never clamped (CART-1913)', function ()
    local root = open({ ['a.lua'] = table.concat(SRC, '\n') .. '\n' })
    for _, win in ipairs({ { from = 1 }, { to = 8 }, { from = 5, to = 4 } }) do
        win.node = idof('gfilter')
        local a, st = agent.answer(store, 'node_text', win)
        eq('usage', st, vim.inspect(win))
        ok(a.error.reason:find('span 2..7', 1, true), a.error.reason)
    end
    vim.fn.delete(root, 'rf')
end)

test('node_text: a long span is CLIPPED by lines and by bytes, the note naming where to continue (CART-1913)', function ()
    local root = open({ ['a.lua'] = table.concat(SRC, '\n') .. '\n' })
    local L, B = agent.TEXT_LINES, agent.TEXT_BYTES
    agent.TEXT_LINES = 2
    local ok1, a = pcall(agent.answer, store, 'node_text', { node = idof('gfilter') })
    agent.TEXT_LINES = L
    assert(ok1, a)
    eq(table.concat(SRC, '\n', 2, 3), a.result[1].text)
    eq(3, a.result[1].to)
    local n = note(a, 'clipped')
    ok(n, 'a clip says so')
    eq(4, n.evidence.next_from, 'and where to continue')
    eq(7, n.evidence.window_end)
    -- by BYTES: the lines that fit, whole
    agent.TEXT_BYTES = #SRC[2] + 1 + #SRC[3] + 3
    local ok2, b = pcall(agent.answer, store, 'node_text', { node = idof('gfilter') })
    agent.TEXT_BYTES = B
    assert(ok2, b)
    eq(table.concat(SRC, '\n', 2, 3), b.result[1].text)
    eq(4, note(b, 'clipped').evidence.next_from)
    vim.fn.delete(root, 'rf')
end)

test('node_text: a window\'s first line longer than the byte cap is cut at a CHARACTER boundary, and ends the text (CART-1913)', function ()
    -- (a minified file's one line. `é` is bytes 14..15 of line 2: a cap landing between them backs up to before it, so
    -- the text stays valid UTF-8; and the cut ENDS the answer — line 3 is not appended after it)
    local root = open({ ['m.lua'] = 'local function f()\n  return "abcé" .. "' .. ('x'):rep(50) .. '"\nend\n' })
    local B = agent.TEXT_BYTES
    for cap = 10, 20 do
        agent.TEXT_BYTES = cap
        local okc, c = pcall(agent.answer, store, 'node_text', { node = idof('f'), from = 2 })
        agent.TEXT_BYTES = B
        assert(okc, c)
        local t = c.result[1].text
        ok(#t <= cap and #t >= cap - 1, cap .. ': ' .. #t)
        ok(utf8_ok(t), 'cap ' .. cap .. ' split a character: ' .. t)
        eq(nil, t:find('\n', 1, true), 'cap ' .. cap .. ': nothing after the cut line')
        ok(pcall(vim.json.encode, c), 'and the answer still encodes')
        local n = note(c, 'clipped')
        eq(true, n.evidence.line_cut)
        eq(2, n.evidence.next_from, 'the cut line itself is where to continue (CART-2313)')
        eq(vim.str_utfindex(t) + 1, n.evidence.next_col, 'the CHARACTER after the cut (`é` before it: not bytes + 1)')
        eq(2, c.result[1].to)
        eq(vim.str_utfindex(t), c.result[1].to_col, 'the last character returned')
    end
    -- from the span's start the first line fits, so the long one is left whole for the next ask
    agent.TEXT_BYTES = 30
    local ok1, a = pcall(agent.answer, store, 'node_text', { node = idof('f') })
    agent.TEXT_BYTES = B
    assert(ok1, a)
    eq('local function f()', a.result[1].text)
    eq(2, note(a, 'clipped').evidence.next_from)
    vim.fn.delete(root, 'rf')
end)

test('node_text: a file changed since the graph read it REFUSES `stale-file` — the old span never cuts new text (CART-1913)', function ()
    local root = open({ ['a.lua'] = table.concat(SRC, '\n') .. '\n' })
    local id = idof('gfilter')
    w(root .. '/a.lua', '-- a new first line\n' .. table.concat(SRC, '\n') .. '\n')
    local a, st = agent.answer(store, 'node_text', { node = id })
    eq('refusal', st)
    eq('stale-file', a.refusal.rule)
    ok(a.refusal.reason:find('2..7', 1, true), a.refusal.reason)
    eq(vim.NIL, a.result)
    -- a graph with NO stamp for the file cannot tell: it answers the file as it is now, and says so
    local s0 = store.data.stamps['a.lua']
    ok(s0, 'the fixture graph stamps its files')
    store.data.stamps['a.lua'] = nil
    local b, st2 = agent.answer(store, 'node_text', { node = id })
    store.data.stamps['a.lua'] = s0
    eq('ok', st2)
    ok(note(b, 'unstamped'), 'the answer says the file\'s age is unknown: ' .. vim.inspect(b.notes))
    vim.fn.delete(root, 'rf')
end)

-- ── CART-2313: a minified file — every definition on ONE line ─────────────────────────────────────────────────────
-- (`é` before the target makes the agent's CHARACTER columns differ from bytes: a byte column passed as from_col, or
-- returned as next_col, lands elsewhere)
local function minified(body_len)
    local parts = { 'local M={}' }
    for i = 1, 12 do parts[#parts + 1] = ('local function f%d() return "é%d" end'):format(i, i) end
    local target = 'local function target() return "' .. ('é'):rep(body_len) .. 'z" end'
    parts[#parts + 1] = target
    parts[#parts + 1] = 'local function after() return 1 end return M'
    return table.concat(parts, ' '), target
end

local function with_cap(cap, fn)
    local B = agent.TEXT_BYTES
    agent.TEXT_BYTES = cap
    local okc, r = pcall(fn)
    agent.TEXT_BYTES = B
    assert(okc, r)
    return r
end

test('node_text: a definition PAST the cap on a minified line is its own columns, not the line\'s first bytes (CART-2313)', function ()
    local line, target = minified(3)
    local root = open({ ['min.lua'] = line .. '\n' })
    local a = with_cap(200, function () return agent.answer(store, 'node_text', { node = idof('target') }) end)
    local r = a.result[1]
    ok(line:find(target, 1, true) > 200, 'the fixture puts it past the cap')
    eq(target, r.text)
    eq(nil, note(a, 'clipped'), 'the span fits: no clip')
    local b0 = line:find(target, 1, true) - 1
    local c0 = vim.str_utfindex(line:sub(1, b0)) + 1
    eq(c0, r.start_col, 'a CHARACTER column')
    eq(c0, r.from_col)
    eq(c0 + vim.str_utfindex(target) - 1, r.end_col)
    eq(r.end_col, r.to_col)
    -- (a line under the cap stays whole, as before)
    eq(line, with_cap(1e6, function () return agent.answer(store, 'node_text', { node = idof('target') }) end).result[1].text)
    vim.fn.delete(root, 'rf')
end)

test('node_text: a long definition on one line continues by next_col until the span is read, exactly (CART-2313)', function ()
    local line, target = minified(120) -- (~250 bytes of body: several asks at a 64-byte cap)
    local root = open({ ['min.lua'] = line .. '\n' })
    local got, args, asks = {}, { node = idof('target') }, 0
    repeat
        asks = asks + 1
        local a, st = with_cap(64, function () return { agent.answer(store, 'node_text', args) } end)[1], nil
        local r = a.result[1]
        ok(#r.text <= 64 and #r.text > 0, #r.text)
        got[#got + 1] = r.text
        local n = note(a, 'clipped')
        if n then
            eq(true, n.evidence.line_cut)
            eq(1, n.evidence.next_from)
            args = { node = idof('target'), from = n.evidence.next_from, from_col = n.evidence.next_col }
        end
    until not n or asks > 20
    ok(asks > 3, 'it took several asks: ' .. asks)
    eq(target, table.concat(got), 'the pieces are the span, no byte lost or repeated')
    vim.fn.delete(root, 'rf')
end)

test('node_text: from_col outside the span, or past the line, is a usage error naming the span (CART-2313)', function ()
    local line = minified(3)
    local root = open({ ['min.lua'] = line .. '\n' })
    local id = idof('target')
    local start = agent.answer(store, 'node_text', { node = id }).result[1].start_col
    for _, fc in ipairs({ 1, start - 1, vim.str_utfindex(line) + 5 }) do
        local a, st = agent.answer(store, 'node_text', { node = id, from_col = fc })
        eq('usage', st, 'from_col ' .. fc)
        ok(a.error.reason:find('the span starts at column ' .. start, 1, true), a.error.reason)
    end
    eq('ok', select(2, agent.answer(store, 'node_text', { node = id, from_col = start + 2 })))
    vim.fn.delete(root, 'rf')
    -- (a MIDDLE line of a multi-line span: the end-of-line position is a column pos accepts, and still no character)
    local root2 = open({ ['a.lua'] = table.concat(SRC, '\n') .. '\n' })
    local a, st = agent.answer(store, 'node_text', { node = idof('gfilter'), from = 3, from_col = #SRC[3] + 1 })
    eq('usage', st)
    ok(a.error.reason:find('from_col', 1, true), a.error.reason)
    eq('return nil\nend', agent.answer(store, 'node_text', { node = idof('gfilter'), from = 6, from_col = 3 }).result[1].text,
        'a from_col inside a short line starts there')
    vim.fn.delete(root2, 'rf')
end)
