-- cartograph.frontierscan — THE UNPARSED FRONTIER, BYTE-SCANNED ONCE (CART-1386's scan, shared by CART-1394).
--
-- An unparsed file (a vendored *.min.js, a source with no grammar, a container whose code failed) is outside the index
-- but not outside the bytes: a NAME that occurs in none of them cannot be mentioned, called or imported there, so every
-- name-shaped question closes on the bytes; a name that occurs in one keeps the frontier OPEN and names that file. Not a
-- language filter — Java names a JavaScript function by string in an Eclipse RAP client. A file that cannot be read,
-- is over the cap, or holds a NUL byte (UTF-16, a binary: a name in it would be missed) keeps the frontier too, named;
-- the scan never guesses.
--
--   M.scan(store, name, cap?) -> { hits = { file … }, unread = { file … }, scanned = n }   (files sorted; cap = bytes)
--
-- The words of every unparsed module are read ONCE per graph generation (an identifier name is a set lookup — alibi asks
-- it for every function of a dead-code sweep); a name that is no plain identifier is scanned per file by its pattern.
local M = {}

M.BYTE_SCAN_CAP = 32 * 1024 * 1024

local function lines_of(store, n, cap)
    local st = vim.uv.fs_stat(store.abs and store.abs(n.file) or ((store.data.root or '') .. '/' .. n.file))
    if st and st.size > cap then return nil end
    local lines = store.content and store.content(n) or nil
    if not lines and not store.content then
        lines = require('cartograph.source').line_reader(store.data)(n.file) or nil -- (the graph's text: CART-2279)
    end
    -- (readfile turns a NUL into a NL inside the line)
    if lines then for _, l in ipairs(lines) do if l:find('[%z\n]') then return nil end end end
    return lines
end

local memo = setmetatable({}, { __mode = 'k' })
--- every unparsed module's lines, read once per generation -> { mods = { { file, lines } … }, unread = { … }, words? }
local function frontier(store, cap)
    local m = memo[store]
    if m and m.gen == store.generation and m.data == store.data and m.cap == cap then return m end
    m = { gen = store.generation, data = store.data, cap = cap, mods = {}, unread = {} }
    for _, n in ipairs(store.data and store.data.nodes or {}) do
        if n.kind == 'module' and n.unparsed then
            local lines = lines_of(store, n, cap)
            if lines then m.mods[#m.mods + 1] = { file = n.file, lines = lines }
            else m.unread[#m.unread + 1] = n.file end
        end
    end
    table.sort(m.unread)
    memo[store] = m
    return m
end

function M.scan(store, name, cap)
    local f = frontier(store, cap or M.BYTE_SCAN_CAP)
    local hits = {}
    if name:match('^[%w_]+$') then
        if not f.words then -- (word -> { file = true }, built on the first identifier asked)
            f.words = {}
            for _, mod in ipairs(f.mods) do
                for _, l in ipairs(mod.lines) do
                    for w in l:gmatch('[%w_]+') do
                        local s = f.words[w]; if not s then s = {}; f.words[w] = s end
                        s[mod.file] = true
                    end
                end
            end
        end
        for file in pairs(f.words[name] or {}) do hits[#hits + 1] = file end
    else
        local pat = (name:sub(1, 1):match('[%w_]') and '%f[%w_]' or '') .. vim.pesc(name)
            .. (name:sub(-1):match('[%w_]') and '%f[^%w_]' or '')
        for _, mod in ipairs(f.mods) do
            for _, l in ipairs(mod.lines) do if l:find(pat) then hits[#hits + 1] = mod.file; break end end
        end
    end
    table.sort(hits)
    return { hits = hits, unread = f.unread, scanned = #f.mods }
end

return M
