-- TRACE-LOCKSTEP (discovery, CART-2204): two ORDERED observation streams compared row i against row i — the same
-- program from the same start runs identically up to its first divergence. `experiment`'s join and oraclejoin are
-- set / per-value comparisons; this is the ordered one (the loop research's tools/firstdiv.lua, outside cartograph).
-- Reports the FIRST DIVERGENCE (its index, the differing fields, both rows, `context` agreed rows before it), the CLASS
-- of every compared pair ('equal', 'differs:<fields>', '+crash' when an attribute is on one side only, 'only-a' /
-- 'only-b' once a stream ended), and per side: rows, non-row lines, unparsed half rows, rows with x/z values,
-- attribute counts. A stale field (a crash row's `val`) never compares.
-- Params: a, b (files, relative to the root or absolute); format (default `misc`, or declare `pattern` + `fields_decl`
-- with `value`); fields (the projection compared, comma list, default all); context (agreed rows kept, default 6).
-- The CLAIM: the class counts add up to the pairs compared, which is the longer stream's row count.
local T = require 'cartograph.tracerows'

local function csv(s) if not s or s == '' then return nil end local t = {} for x in s:gmatch('[^,%s]+') do t[#t + 1] = x end return t end
local function resolve(store, f)
    if f:sub(1, 1) == '/' then return f end
    local root = store and store.data and store.data.root
    return (root and (root .. '/') or '') .. f
end
local function spec_of(p)
    if p.pattern and p.pattern ~= '' then
        return T.format({ pattern = p.pattern, fields = csv(p.fields_decl) or {}, value = p.value or 'str' })
    end
    return T.format(p.format ~= '' and p.format or nil)
end

return {
    name = 'trace-lockstep',
    kind = 'discovery',
    tags = { 'find', 'compare', 'trace' },
    measures = 'CART-2204',
    summary = 'compare two ordered observation files (instruction traces) row i against row i: the first divergence with its differing fields and the agreed rows before it, the class of every pair, per-side counters: a, b, format (misc) or pattern+fields_decl+value, fields, context',
    params = { a = 'string', b = 'string', format = 'string?', pattern = 'string?', fields_decl = 'string?',
        value = 'string?', fields = 'string?', context = 'string?' },
    measure = function (store, p)
        local spec, why = spec_of(p)
        if not spec then return { error = why } end
        local r, err = T.lockstep(resolve(store, p.a), resolve(store, p.b), spec,
            { fields = csv(p.fields), context = tonumber(p.context) or 6 })
        if not r then return { error = 'cannot read the traces: ' .. tostring(err) } end
        local classes = {}
        for c, n in pairs(r.classes) do classes[#classes + 1] = { class = c, n = n, after_first = r.after[c] or 0 } end
        table.sort(classes, function (x, y) if x.n ~= y.n then return x.n > y.n end return x.class < y.class end)
        local counted = 0
        for _, c in ipairs(classes) do counted = counted + c.n end
        return { compared = r.compared, counted = counted, first = r.first, classes = classes,
            a = { rows = r.rows_a, other = r.other_a, unparsed = r.unparsed_a, xz_rows = r.xz_a, attrs = r.attrs_a },
            b = { rows = r.rows_b, other = r.other_b, unparsed = r.unparsed_b, xz_rows = r.xz_b, attrs = r.attrs_b } }
    end,
    claim = function (v)
        if v.error then return false, v.error end
        if v.counted ~= v.compared then return false, ('the classes count %d pairs, %d were compared'):format(v.counted, v.compared) end
        local longer = math.max(v.a.rows, v.b.rows)
        if v.compared ~= longer then return false, ('%d pairs compared, the longer stream has %d rows'):format(v.compared, longer) end
        if not v.first then
            return true, ('%d rows each, identical in lockstep'):format(v.compared)
        end
        return true, ('a %d rows, b %d rows; first divergence at row %d (%s); %d agreed row(s) before it'):format(
            v.a.rows, v.b.rows, v.first.i, v.first.class, v.first.i - 1)
    end,
    examples = {
        {
            name = 'emulator against HDL: x/z digits and a crash attribute, the first divergence and the classes after it',
            files = {
                ['emu.trace'] = table.concat({
                    'PC: 0010 : 0100 -( 0110 )-> 0008 ACCU: 0110',
                    'PC: 0012 : 0100 -( 0111 )-> 0008 ACCU: 0111',
                    'CRASH PC: 0014 : 0100 -( 0222 )-> 0008 ACCU: 0111',
                    'PC: 0016 : 0008 -( 0001 )-> 0100 ACCU: 0001',
                    'PC: 0018 : 0008 -( 0001 )-> 0100 ACCU: 0001',
                }, '\n') .. '\n',
                ['hw.out'] = table.concat({
                    'uart: hi',
                    'PC: 0010 : 0100 -( 0110 )-> 0008 ACCU: 0110',
                    'PC: 0012 : 0100 -( 0111 )-> 0008 ACCU: 0111',
                    'CRASH PC: 0014 : 0100 -( 0999 )-> 0008 ACCU: 0111',
                    'PC: 0016 : 0008 -( 00xx )-> 0100 ACCU: 0001',
                    'PC: 0018 : 0008 -( 0001 )-> 0100 ACCU: 0001',
                    'PC: 001a : 0008 -( 0001 )-> 0100 ACCU: 0001',
                    'PC: 001c : 00',
                }, '\n') .. '\n',
            },
            params = { a = 'emu.trace', b = 'hw.out', context = '2' },
            expect = { holds = true, check = function (v)
                -- the UART line is not a row: hw's first row is its second line, so the streams align
                if v.a.rows ~= 5 or v.b.rows ~= 6 or v.compared ~= 6 then return false, vim.inspect(v) end
                -- the crash row's stale val (0222 vs 0999) does not diverge; the x/z val at row 4 does
                local f = v.first
                if not f or f.i ~= 4 or f.class ~= 'differs:val' then return false, vim.inspect(f) end
                if #f.before ~= 2 or not f.before[2]:find('^CRASH pc=0014') then return false, vim.inspect(f.before) end
                if v.b.xz_rows ~= 1 or v.b.unparsed ~= 1 or v.b.other ~= 1 or (v.a.attrs.crash or 0) ~= 1 then return false, vim.inspect(v.b) end
                return true, 'first divergence at the x/z row'
            end },
        },
        {
            name = 'a stream that ends early: only-b pairs, and a one-sided attribute is its own class',
            files = {
                ['a.t'] = 'PC: 0010 : 0100 -( 0110 )-> 0008 ACCU: 0110\nPC: 0012 : 0100 -( 0110 )-> 0008 ACCU: 0110\n',
                ['b.t'] = 'PC: 0010 : 0100 -( 0110 )-> 0008 ACCU: 0110\nCRASH PC: 0012 : 0100 -( 0110 )-> 0008 ACCU: 0110\nPC: 0014 : 0100 -( 0110 )-> 0008 ACCU: 0110\n',
            },
            params = { a = 'a.t', b = 'b.t' },
            expect = { holds = true, check = function (v)
                local by = {}
                for _, c in ipairs(v.classes) do by[c.class] = c.n end
                if v.first.i ~= 2 or v.first.class ~= 'differs:+crash' then return false, vim.inspect(v.first) end
                return by.equal == 1 and by['differs:+crash'] == 1 and by['only-b'] == 1 and v.compared == 3, vim.inspect(v.classes)
            end },
        },
        {
            name = 'identical traces: no divergence',
            files = { ['x'] = 'PC: 0010 : 0100 -( 0110 )-> 0008 ACCU: 0110\n', ['y'] = 'PC: 0010 : 0100 -( 0110 )-> 0008 ACCU: 0110\n' },
            params = { a = 'x', b = 'y' },
            expect = { holds = true, check = function (v) return v.first == nil and v.compared == 1, vim.inspect(v) end },
        },
        {
            name = 'a missing trace is refused, naming the side',
            files = { ['x'] = 'PC: 0010 : 0100 -( 0110 )-> 0008 ACCU: 0110\n' },
            params = { a = 'x', b = 'missing' },
            expect = { holds = false, check = function (v) return (v.error or ''):find('b: ', 1, true) ~= nil, tostring(v.error) end },
        },
    },
}
