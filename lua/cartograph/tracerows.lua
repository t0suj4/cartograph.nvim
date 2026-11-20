-- tracerows.lua — ORDERED OBSERVATION FILES READ AS TERMS (CART-2203, CART-2204, CART-2186).
-- @langs any (a declared row format, not a grammar)
--
-- An instruction trace is an ordered stream of rows, one observation each: the loop-research MISC traces are
-- `PC: 0010 : 0100 -( 0110 )-> 0008 ACCU: 0110` from the emulator (sim.fs .stat, uppercase, a `CRASH ` prefix on a
-- caught crash) and from the HDL ($fwrite, lowercase, `x` / `z` digits where a bit is unknown). They were read by
-- hand-written tools outside cartograph (tools/trace.lua, firstdiv.lua, compare.lua); this is the reader.
--
-- A FORMAT is declared, never guessed:
--   pattern   a Lua pattern that ANCHORS a row anywhere in a line (UART bytes can share the stream), one capture
--             per field
--   fields    the captures' names, in order
--   value     how a capture is read: 'hex' (an integer; a value with an x / z digit is KEPT AS PRINTED — unknown is a
--             value, not a number, and 'X' (partly unknown) is not 'x' (all unknown)), 'int', or 'str'
--   prefixes  words right before the anchor that are ATTRIBUTES of the row, not another row: CRASH -> crash = true
--   stale     attribute -> fields whose value is not an observation when it is set (a crash row's `val`)
-- Non-row lines are skipped and counted (`other`); a line with the anchor's first word that does not parse is
-- counted as `unparsed` — a half row cut by $finish.
--
-- Everything STREAMS: a 2M-row trace is read line by line, never loaded whole.
local M = {}

local H4 = '([0-9a-fA-FxXzZ][0-9a-fA-FxXzZ][0-9a-fA-FxXzZ][0-9a-fA-FxXzZ])'

M.FORMATS = {
    -- the MISC CPU traces of the loop research: emulator and HDL share one row shape
    misc = {
        pattern = 'PC: ' .. H4 .. ' : ' .. H4 .. ' %-%( ' .. H4 .. ' %)%-> ' .. H4 .. ' ACCU: ' .. H4,
        anchor = 'PC: ',
        fields = { 'pc', 'src', 'val', 'dst', 'accu' },
        value = 'hex',
        prefixes = { CRASH = 'crash' },
        stale = { crash = { val = true } },
    },
}

--- a format by name, or a caller's own declaration (pattern + fields at least) -> spec | nil, why
function M.format(f)
    if type(f) == 'table' then
        if type(f.pattern) ~= 'string' or type(f.fields) ~= 'table' or #f.fields == 0 then
            return nil, 'a format declares `pattern` (one capture per field) and `fields`'
        end
        return f
    end
    local spec = M.FORMATS[f or 'misc']
    if not spec then return nil, ('no trace format %q (known: misc; or declare pattern + fields)'):format(tostring(f)) end
    return spec
end

local function read_value(how, s)
    if how == 'hex' then
        if s:find('[xXzZ]') then return s end
        return tonumber(s, 16)
    elseif how == 'int' then
        return tonumber(s) or s
    end
    return s
end
M.read_value = read_value

--- one line -> row | nil, unparsed (true when the line carried the anchor but did not parse)
--- row = { <field> = value …, attrs = { crash = true } | nil }
function M.parse_line(spec, line)
    local caps = { line:find(spec.pattern) }
    local s = caps[1]
    if not s then
        return nil, spec.anchor ~= nil and line:find(spec.anchor, 1, true) ~= nil
    end
    local row = {}
    for i, f in ipairs(spec.fields) do row[f] = read_value(spec.value or 'str', caps[i + 2]) end
    local pre = line:sub(1, s - 1)
    for word, attr in pairs(spec.prefixes or {}) do
        if pre:match(word .. '%s*$') then row.attrs = row.attrs or {}; row.attrs[attr] = true end
    end
    return row
end

--- the canonical text of one value: an integer as lowercase hex (when the format is hex), anything else as printed
local function show(spec, v)
    if type(v) == 'number' and spec.value == 'hex' then return ('%04x'):format(v) end
    return tostring(v)
end
M.show = show

--- the observation key of a row over `fields` (default all): a stale field reads as its attribute, so a crash row
--- never compares by its stale `val`
function M.key(spec, row, fields)
    local parts = {}
    for _, f in ipairs(fields or spec.fields) do
        local v = row[f]
        for attr, st in pairs(spec.stale or {}) do
            if row.attrs and row.attrs[attr] and st[f] then v = attr:upper() end
        end
        parts[#parts + 1] = show(spec, v)
    end
    return table.concat(parts, ' ')
end

--- a STREAM over a file: next() -> row, index (1-based among rows), lineno | nil; counters on the stream
function M.stream(path, spec)
    local fd, err = io.open(path, 'rb')
    if not fd then return nil, err end
    local st = { n = 0, lines = 0, other = 0, unparsed = 0, xz = 0, attrs = {} }
    function st.next()
        if st.closed then return nil end -- lockstep keeps asking a stream that has ended
        while true do
            local line = fd:read('*l')
            if not line then fd:close(); st.closed = true; return nil end
            st.lines = st.lines + 1
            local row, half = M.parse_line(spec, line)
            if row then
                st.n = st.n + 1
                for a in pairs(row.attrs or {}) do st.attrs[a] = (st.attrs[a] or 0) + 1 end
                for _, f in ipairs(spec.fields) do
                    if type(row[f]) == 'string' and spec.value == 'hex' then st.xz = st.xz + 1; break end
                end
                return row, st.n, st.lines
            elseif half then st.unparsed = st.unparsed + 1
            else st.other = st.other + 1 end
        end
    end
    function st.close() if not st.closed then fd:close(); st.closed = true end end
    return st
end

--- a row as a plain RECORD (the kv view the algebra reads: kv_generalize, drift, contrast-families): its fields and
--- its attributes; a stale field is dropped
function M.record(spec, row, fields)
    local r = {}
    for _, f in ipairs(fields or spec.fields) do
        local stale = false
        for attr, st in pairs(spec.stale or {}) do if row.attrs and row.attrs[attr] and st[f] then stale = true end end
        if not stale then r[f] = row[f] end
    end
    for a in pairs(row.attrs or {}) do r[a] = true end
    return r
end

--- DEDUPLICATE a stream to its distinct tuples over `fields` (default all), grouped by `group` (a field list, or nil
--- for one group). -> { rows, distinct, groups = { [gkey] = { key = gkey, tuples = { {record, n, first} … } } },
--- order = { gkey … }, counters } — a 2M-row trace becomes the few thousand distinct moves the algebra can take
function M.distinct(path, spec, fields, group)
    local st, err = M.stream(path, spec)
    if not st then return nil, err end
    local groups, order, seen, distinct = {}, {}, {}, 0
    while true do
        local row, i = st.next()
        if not row then break end
        local k = M.key(spec, row, fields)
        local gk = group and M.key(spec, row, group) or ''
        local g = groups[gk]
        if not g then g = { key = gk, tuples = {} }; groups[gk] = g; order[#order + 1] = gk end
        local t = seen[gk .. '\0' .. k]
        if t then t.n = t.n + 1
        else
            t = { record = M.record(spec, row, fields), key = k, n = 1, first = i }
            seen[gk .. '\0' .. k] = t
            g.tuples[#g.tuples + 1] = t
            distinct = distinct + 1
        end
    end
    return { rows = st.n, distinct = distinct, groups = groups, order = order,
        other = st.other, unparsed = st.unparsed, xz_rows = st.xz, attrs = st.attrs }
end

--- A ROW BACK IN TEXT, canonical (lowercase hex, attributes first): for reports
function M.text(spec, row)
    local parts = {}
    for a in pairs(row.attrs or {}) do parts[#parts + 1] = a:upper() end
    table.sort(parts)
    for _, f in ipairs(spec.fields) do parts[#parts + 1] = f .. '=' .. show(spec, row[f]) end
    return table.concat(parts, ' ')
end

--- the CLASS of one lockstep pair: 'equal', 'differs:<fields>' (sorted; a stale field never compares, an attribute
--- set on one side only is a field of its own, `+crash`, under any projection), 'only-a' / 'only-b' when one stream has ended
function M.pair_class(spec, a, b, fields)
    if not a then return 'only-b' end
    if not b then return 'only-a' end
    local diff = {}
    for _, f in ipairs(fields or spec.fields) do
        local sa, sb = false, false
        for attr, st in pairs(spec.stale or {}) do
            if st[f] then
                if a.attrs and a.attrs[attr] then sa = true end
                if b.attrs and b.attrs[attr] then sb = true end
            end
        end
        if not (sa or sb) and show(spec, a[f]) ~= show(spec, b[f]) then diff[#diff + 1] = f end
    end
    local attrs = {}
    for k in pairs(a.attrs or {}) do attrs[k] = true end
    for k in pairs(b.attrs or {}) do attrs[k] = true end
    for k in pairs(attrs) do
        if not ((a.attrs or {})[k] and (b.attrs or {})[k]) then diff[#diff + 1] = '+' .. k end
    end
    if #diff == 0 then return 'equal' end
    table.sort(diff)
    return 'differs:' .. table.concat(diff, ',')
end

--- LOCKSTEP over two ordered streams (CART-2204): row i of A against row i of B — the same program from the same start
--- runs identically up to its first divergence. -> { rows_a, rows_b, first = { i, class, a, b, before = {texts} } | nil,
--- classes = { [class] = n } (every compared row), after = { [class] = n } (rows after the first divergence: counted,
--- but no longer the same program point), counters }. `on_row(i, class, a, b)` sees every pair (the case-map
--- classification, CART-2186). Streams both files; keeps only `context` agreed rows.
function M.lockstep(path_a, path_b, spec, opts)
    opts = opts or {}
    -- a path, or a stream already open (folded, say)
    local A, ea = path_a, nil
    if type(A) ~= 'table' then A, ea = M.stream(path_a, spec) end
    if not A then return nil, 'a: ' .. tostring(ea) end
    local B, eb = path_b, nil
    if type(B) ~= 'table' then B, eb = M.stream(path_b, spec) end
    if not B then A.close(); return nil, 'b: ' .. tostring(eb) end
    local ctx = opts.context or 6
    local ring, first, classes, after = {}, nil, {}, {}
    local i = 0
    while true do
        local a, b = A.next(), B.next()
        if not a and not b then break end
        i = i + 1
        local cls = M.pair_class(spec, a, b, opts.fields)
        classes[cls] = (classes[cls] or 0) + 1
        if first then after[cls] = (after[cls] or 0) + 1 end
        if not first and cls ~= 'equal' then
            first = { i = i, class = cls, a = a and M.text(spec, a) or nil, b = b and M.text(spec, b) or nil,
                before = { (table.unpack or unpack)(ring) } }
        elseif not first then
            ring[#ring + 1] = M.text(spec, a)
            if #ring > ctx then table.remove(ring, 1) end
        end
        if opts.on_row then opts.on_row(i, cls, a, b) end
    end
    return { rows_a = A.n, rows_b = B.n, compared = i, first = first, classes = classes, after = after,
        other_a = A.other, other_b = B.other, unparsed_a = A.unparsed, unparsed_b = B.unparsed,
        xz_a = A.xz, xz_b = B.xz, attrs_a = A.attrs, attrs_b = B.attrs }
end

--- FOLD a stream's REPEATS: a row whose key equals the row before it on the same side is the machine standing still
--- (a halt loop, `jmp self`) — counted in `st.repeats`, not passed on. -> a stream with the same next() contract
function M.folded(st, spec, fields)
    local prev
    local f = setmetatable({ repeats = 0 }, { __index = st })
    function f.next()
        while true do
            local row, i, ln = st.next()
            if not row then return nil end
            local k = M.key(spec, row, fields) .. '|' .. M.text(spec, { attrs = row.attrs })
            if k ~= prev then prev = k; return row, i, ln end
            f.repeats = f.repeats + 1
        end
    end
    return f
end

--- A CASE MAP (CART-2186): `first last id` per line, first / last hex, inclusive; `#` comments and blank lines skipped.
--- Declared, never guessed: a malformed line refuses the file, by line number. -> { cases = { {first, last, id} },
--- overlaps = n (pairs of cases sharing an address: the first listed wins, as the research's compare.lua) } | nil, why
function M.cases(path)
    local fd, err = io.open(path, 'rb')
    if not fd then return nil, err end
    local cases, ln = {}, 0
    for line in fd:lines() do
        ln = ln + 1
        if not (line:match('^%s*$') or line:match('^%s*#')) then
            local a, b, id = line:match('^%s*(%x+)%s+(%x+)%s+(.-)%s*$')
            if not a or id == '' then fd:close(); return nil, ('%s:%d: not a case (`first last id`, hex): %s'):format(path, ln, line) end
            a, b = tonumber(a, 16), tonumber(b, 16)
            if b < a then fd:close(); return nil, ('%s:%d: last %x is before first %x'):format(path, ln, b, a) end
            cases[#cases + 1] = { first = a, last = b, id = id }
        end
    end
    fd:close()
    local overlaps = 0
    for i = 1, #cases do for j = i + 1, #cases do
        if cases[i].first <= cases[j].last and cases[j].first <= cases[i].last then overlaps = overlaps + 1 end
    end end
    local map = { cases = cases, overlaps = overlaps }
    --- the case a value falls in (the first listed), or nil — an x/z value is in no case
    function map.case_of(v)
        if type(v) ~= 'number' then return nil end
        for _, c in ipairs(cases) do if v >= c.first and v <= c.last then return c end end
    end
    return map
end

--- A KEYED JOIN over two ordered streams (CART-2186): the pair is (key value, occurrence) — row n of pc 0x12 against
--- row n of pc 0x12. In a straight-line probe every pc runs once, so a jump taken on one side leaves a ROW ON ONE SIDE
--- (only-a / only-b) instead of shifting every row after it, as lockstep would. Streams both sides; buffers only the
--- rows still waiting for their partner. `on_pair(at, class, a, b, seq)` sees every pair, `at` = '<key>#<occurrence>',
--- `seq` its place in program order (the earlier side's row index): a one-sided row is known only at the end, so pairs
--- arrive OUT of program order — sort by `seq` to rank them.
--- -> { pairs, classes, rows_a, rows_b, counters } (the same shape as lockstep's)
function M.keyjoin(A, B, spec, opts)
    opts = opts or {}
    local key = opts.key or { 'pc' }
    local wait = { {}, {} }
    local occ = { {}, {} }
    local classes, pairs_n = {}, 0
    local function emit(at, a, b, seq)
        local cls = M.pair_class(spec, a, b, opts.fields)
        classes[cls] = (classes[cls] or 0) + 1
        pairs_n = pairs_n + 1
        if opts.on_pair then opts.on_pair(at, cls, a, b, seq) end
    end
    local function take(side, row, idx)
        local kv = M.key(spec, row, key)
        occ[side][kv] = (occ[side][kv] or 0) + 1
        local at = kv .. '#' .. occ[side][kv]
        local other = wait[3 - side][at]
        if other then
            wait[3 - side][at] = nil
            local seq = math.min(idx, other.idx)
            if side == 1 then emit(at, row, other.row, seq) else emit(at, other.row, row, seq) end
        else wait[side][at] = { row = row, idx = idx } end
    end
    local da, db = false, false
    while not (da and db) do
        if not da then local r, i = A.next(); if r then take(1, r, i) else da = true end end
        if not db then local r, i = B.next(); if r then take(2, r, i) else db = true end end
    end
    -- the rows left waiting: one side only, in the order they were read
    local left = {}
    for side = 1, 2 do for at, w in pairs(wait[side]) do left[#left + 1] = { side = side, at = at, w = w } end end
    table.sort(left, function (x, y) if x.w.idx ~= y.w.idx then return x.w.idx < y.w.idx end return x.at < y.at end)
    for _, l in ipairs(left) do
        if l.side == 1 then emit(l.at, l.w.row, nil, l.w.idx) else emit(l.at, nil, l.w.row, l.w.idx) end
    end
    return { pairs = pairs_n, classes = classes }
end

return M
