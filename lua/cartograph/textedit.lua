-- textedit — a LINE-RANGE plan over any text file under the root (CART-1931).
--
-- The write verbs address the GRAPH: a definition, a node set, a container. A port touches files the graph never
-- parsed — info.json, changelog.txt, a manifest — and txn_plan_replace refused them (`unknown-file`), so one port's
-- edits split into journaled ones and hand edits nobody could preview, undo or replay. This plan addresses a FILE
-- and a line range and goes through the same protocol as every other write: stamp, guards, preview (dry run), apply
-- (journaled), undo.
--
-- ⚠ ITS GUARANTEE IS replace's, NOT MORE: the text is SUPPLIED. It checks that the path is contained (txn.contained —
-- LEXICAL, CART-0577: no absolute path, no `..` segment), that the file has not moved since planning (the stamp), and
-- `parses` — a real check where a grammar is registered for the path (JSON, YAML, Lua …), a NO-CLAIM with its reason
-- where none is (a .txt). Nothing about what the text means.
--
-- Lines are 1-based, `to` inclusive: from..to are replaced by `text`'s lines; `to = from - 1` INSERTS before `from`
-- (`from = n + 1` appends); an empty `text` DELETES the range. A file whose lines end in CR LF keeps them.

local M = {}
local txn = require 'cartograph.txn'

--- -> plan, nil | nil, why, class (hazard.CLASSES: every refusal here is 'ill-posed'), code ('outside-root' | 'no-such-file'
--- | 'not-text' | 'window', or nil for a missing argument — the agent's refusal rule)
function M.plan(store, opts)
    opts = opts or {}
    local file, text = opts.file, opts.text
    if type(file) ~= 'string' or file == '' then return nil, 'no file', 'ill-posed' end
    if type(text) ~= 'string' then return nil, 'no text (an empty string deletes the range)', 'ill-posed' end
    local okc, cwhy = txn.contained(file)
    if not okc then return nil, cwhy, 'ill-posed', 'outside-root' end
    local root = store.data.root
    local before = txn.read_file(root, file)
    if not before then return nil, ('%s names no file under the root'):format(file), 'ill-posed', 'no-such-file' end
    if before:find('%z') then return nil, ('%s holds a NUL byte: not a text file'):format(file), 'ill-posed', 'not-text' end
    local lines = vim.split(before, '\n', { plain = true })
    -- (n: the file's lines — a final newline ends the last one, it does not open another)
    local n = #lines
    if lines[n] == '' then n = n - 1 end
    local from, to = math.floor(tonumber(opts.from) or 0), math.floor(tonumber(opts.to) or -1)
    if from < 1 or to < from - 1 or to > n then -- (from <= n + 1 follows: to >= from - 1 and to <= n)
        return nil, ('lines %d..%d are not a range of %s (%d line(s)): 1 <= from <= %d, from - 1 <= to <= %d — to = from - 1 inserts before from')
            :format(from, to, file, n, n + 1, n), 'ill-posed', 'window'
    end
    local crlf = n > 0 and lines[1]:sub(-1) == '\r'
    local new = text == '' and {} or vim.split(text, '\n', { plain = true })
    if #new > 0 and new[#new] == '' then new[#new] = nil end -- ("a\n" is one line)
    if crlf then for i, l in ipairs(new) do if l:sub(-1) ~= '\r' then new[i] = l .. '\r' end end end
    local old = {}
    for i = from, to do old[#old + 1] = lines[i] end
    local plan = {
        verb = 'text',
        guards = { 'parses' },
        generation = store.generation,
        touched = { file },
        stamps = { [file] = txn.disk_stamp(root, file) },
        hazards = { require('cartograph.hazard').new('supplied-text', ('the text was supplied, not derived: this plan verifies'
            .. ' that %s is under the root, has not moved since planning and still PARSES where a grammar is registered'
            .. ' for it — NOTHING about what the new lines mean'):format(file), nil, nil, 'decision') },
        refspecs = {}, -- (no definition is resolved: the subject is a file and a line range)
        at = { from = from, to = to },
        old = old,
        new = new,
        preserves = 'none',
        preserves_why = 'the text was supplied by the caller, not derived from the tree: nothing here can claim anything about what it does',
        desc = { file = file, from = from, to = to, lines = #new },
    }
    return txn.protocol(plan, M.edits_for)
end

--- The splice: lines from..to out, the new lines in at `from` (to = from - 1: nothing out — an insertion).
function M.edits_for(plan)
    local file = plan.touched[1]
    return function (rel, before)
        if rel ~= file then return before end
        local lines = vim.split(before, '\n', { plain = true })
        for _ = plan.at.from, plan.at.to do table.remove(lines, plan.at.from) end
        for i = #plan.new, 1, -1 do table.insert(lines, plan.at.from, plan.new[i]) end
        return table.concat(lines, '\n')
    end
end

return M
