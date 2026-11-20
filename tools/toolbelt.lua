-- toolbelt — list, run and check the named tactics in lua/cartograph/tactics/ (CART-1152 follow-on).
--
--   nvim --headless -u NONE -l tools/toolbelt.lua list
--   nvim --headless -u NONE -l tools/toolbelt.lua run <name> <dir> [key=value ...]   (a discovery re-measures <dir>;
--                                                                                   a write tactic PREVIEWS, add apply=1;
--                                                                                   json=1 prints JSON, a refusal too)
--   nvim --headless -u NONE -l tools/toolbelt.lua examples [name]                    (run the examples: usage AND test)
--   nvim --headless -u NONE -l tools/toolbelt.lua find <name> | tag=<t> [at=<path>] [root=<dir>]   (the binding and what
--                                                   it shadows; tags with their source: declared | derived | scope)
--   nvim --headless -u NONE -l tools/toolbelt.lua tags [root]                        (the tag vocabulary, derived)
--   nvim --headless -u NONE -l tools/toolbelt.lua run mutation-check - file=<f> before='<expr>' after='<expr>' spec=<x>_spec
--                                                   (`-` = no graph: does the spec CATCH the mutation? in a scratch copy)
--   a tactic FROM AN EXAMPLE is itself a tactic — learn into a project, then promote:
--     run learn-from-example <project> name=<n> before=@<file> after=@<file> apply=1
--     run promote-tactic <cartograph-repo> name=<n> from=<project> apply=1   (stops on the `promote` decision)
local REPO = vim.fn.fnamemodify(debug.getinfo(1, 'S').source:sub(2), ':p:h:h')
package.path = REPO .. '/lua/?.lua;' .. REPO .. '/lua/?/init.lua;' .. package.path
vim.opt.rtp:append(vim.fn.expand('~/.local/share/nvim/lazy/nvim-treesitter'))
require('cartograph.jittune').batch() -- (a batch process: LuaJIT's trace budgets, measured in jittune)
local tb = require 'cartograph.toolbelt'
local cmd = arg[1] or 'list'
if cmd == 'list' then
    local entries, broken = tb.list(nil, arg[2] and vim.fn.fnamemodify(arg[2], ':p'):gsub('/$', '') or nil)
    for _, e in ipairs(entries) do
        io.write(('%-26s %-9s %-8s %s%s%s\n'):format(e.name, e.kind, e.scope, e.summary, e.measures and (' [' .. e.measures .. ']') or '',
            e.tags and #e.tags > 0 and (' {' .. table.concat(e.tags, ' ') .. '}') or ''))
        for _, ex in ipairs(e.examples) do io.write(('  e.g. %s\n'):format(ex.name)) end
    end
    for k, v in pairs(broken) do io.write(('BROKEN %s: %s\n'):format(k, v)) end
elseif cmd == 'find' then
    -- find <name> | tag=<t> [at=<path>] [root=<dir>]: the binding(s) and the shadow chain, each tag with its source
    local query, at, root
    for i = 2, #arg do
        local k, v = arg[i]:match('^([%w_]+)=(.*)$')
        if k == 'tag' then query = { tag = v } elseif k == 'at' then at = vim.fn.fnamemodify(v, ':p'):gsub('/$', '')
        elseif k == 'root' then root = vim.fn.fnamemodify(v, ':p'):gsub('/$', '') elseif not k then query = arg[i] end
    end
    if not query then io.stderr:write('usage: find <name> | tag=<t> [at=<path>] [root=<dir>]\n'); os.exit(2) end
    local rows, notes = tb.find(query, { root = root, at = at })
    for _, r in ipairs(rows) do
        local ts = {}
        for _, t in ipairs(r.tags) do ts[#ts + 1] = t.tag .. (t.source ~= 'declared' and ('(' .. t.source .. (t.scope and (':' .. t.scope) or '') .. ')') or '') end
        io.write(('%-26s %-9s %s%s\n'):format(r.name, r.kind or 'BROKEN', table.concat(ts, ' '),
            r.applicable == false and ('  — not applicable here: ' .. r.why_not) or ''))
        if r.broken then io.write('    does not load: ' .. r.broken .. '\n') end
        for _, b in ipairs(r.chain or {}) do io.write(('    %s %-9s %s — %s\n'):format(b.chosen and '*' or ' ', b.scope, b.path, b.why)) end
    end
    for _, n in ipairs(notes) do io.write('NOTE ' .. n .. '\n') end
    if #rows == 0 then io.write('no tactic matches\n'); os.exit(1) end
elseif cmd == 'tags' then
    -- tags [root]: the vocabulary, derived from the entries, with counts; a tag only one entry carries is flagged
    local root = arg[2] and vim.fn.fnamemodify(arg[2], ':p'):gsub('/$', '') or nil
    local counts, singles = tb.tag_census(nil, root, root)
    local ks = vim.tbl_keys(counts); table.sort(ks)
    for _, t in ipairs(ks) do io.write(('%-16s %d\n'):format(t, counts[t])) end
    if #singles > 0 then io.write('SINGLETONS (one entry each — a misspelling?): ' .. table.concat(singles, ', ') .. '\n') end
elseif cmd == 'examples' then
    -- examples [name] [--dir <d>]: --dir confines the toolbelt to one directory (a new entry is validated this way)
    local only, d
    local i = 2
    while arg[i] do
        if arg[i] == '--dir' then d = arg[i + 1]; i = i + 2 else only = arg[i]; i = i + 1 end
    end
    local bad, seen = 0, 0
    local list, broken = tb.list(d)
    for name, why in pairs(broken) do
        if not only or only == name then bad = bad + 1; io.write(('%-26s FAIL  does not load: %s\n'):format(name, why)) end
    end
    for _, e in ipairs(list) do
        if not only or only == e.name then
            seen = seen + 1
            for _, ex in ipairs(e.examples) do
                local ok, why = tb.example(e, ex)
                if not ok then bad = bad + 1 end
                io.write(('%-26s %s  %s%s\n'):format(e.name, ok and 'ok  ' or 'FAIL', ex.name, ok and '' or ('\n      ' .. tostring(why))))
            end
        end
    end
    if only and seen == 0 and bad == 0 then io.write('no entry ', only, '\n'); os.exit(1) end
    os.exit(bad == 0 and 0 or 1)
elseif cmd == 'run' then
    local name, dir = arg[2], arg[3]
    if not (name and dir) then io.stderr:write('usage: run <name> | @<file> | @- <dir> [key=value ...]   (@: a THROWAWAY — any source, nothing registered)\n'); os.exit(2) end
    local params, apply, on_stop, approvals, json = {}, false, nil, nil, false
    for i = 4, #arg do
        local k, v = arg[i]:match('^([%w_]+)=(.*)$')
        -- rollback=1: a run that does not finish is UNDONE (journaled writes by the journal, compensable ones by their
        -- compensation — CART-1186); without it a stopped run keeps what it completed (forward recovery)
        -- approvals=<dir>: a directory of SIGNED approval tokens (tools/approvals.lua) that may answer the run's decisions
        -- json=1: the result as JSON (toolbelt.jsonable), for a caller with a JSON parser rather than `load` (CART-2213)
        if k == 'apply' then apply = v == '1' elseif k == 'json' then json = v == '1' elseif k == 'rollback' then on_stop = v == '1' and 'rollback' or nil
        elseif k == 'approvals' then approvals = v elseif k then params[k] = v end
    end
    local store = require 'cartograph.store'
    -- `-` = no graph: a discovery that measures something else (mutation-check, spec-fails) need not extract a tree
    -- `stub`: there is no graph behind this world, so a write has nothing to refresh (txn.execute skips it)
    if dir == '-' then store.ingest({ root = vim.fn.getcwd(), nodes = {}, edges = {}, calls = {}, stub = true })
    else store.ingest((require('cartograph.cache').graph((vim.fn.fnamemodify(dir, ':p'):gsub('/$', ''))))) end -- (warm when unchanged, CART-1449)
    -- `@<file>` / `@-` (stdin): a THROWAWAY — an entry from a source anywhere, run by the same machinery, committed to
    -- nothing (toolbelt.throwaway)
    -- one exit for a refusal: text, or { refused, class } as JSON
    local function refuse(why, class)
        if json then io.write(vim.json.encode(tb.jsonable({ refused = tostring(why), class = class })), '\n')
        else io.write('refused: ', tostring(why), '\n') end
        os.exit(1)
    end
    local entry
    if name:sub(1, 1) == '@' then
        local path = name:sub(2)
        local src
        if path == '-' then src = io.read('a') else local fd = io.open(path); src = fd and fd:read('a'); if fd then fd:close() end end
        if not src then refuse('no throwaway source at ' .. path, 'ill-posed') end
        local e, ewhy = tb.throwaway(src, path == '-' and 'stdin' or vim.fn.fnamemodify(path, ':t:r'))
        if not e then refuse(ewhy, 'unbuilt') end
        entry, name = e, e.name
    end
    local res, why, class = tb.run(store, name, params, { apply = apply, on_stop = on_stop, approvals = approvals, entry = entry })
    if not res then refuse(why, class) end
    local out = res.value ~= nil and { holds = res.holds, why = res.why, value = res.value, throwaway = res.throwaway }
        or { status = res.status, class = res.class, why = res.why, applied = res.applied, residue = res.residue,
            -- a stop's options carry each question's `key`: tools/decisions.lua remember key=<key> kind=<kind> answers it for good
            options = res.options }
    io.write(json and vim.json.encode(tb.jsonable(out)) or vim.inspect(out), '\n')
else
    io.stderr:write('toolbelt: unknown command ' .. cmd .. '\n'); os.exit(2)
end
