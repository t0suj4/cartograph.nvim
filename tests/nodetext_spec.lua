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
        eq(vim.NIL, n.evidence.next_from, 'nothing to continue from inside one line')
        eq(2, c.result[1].to)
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
