-- TRACE-ROWS (discovery, CART-2203): an ordered observation file (an instruction trace) read as KEYED TERMS and
-- DEDUPLICATED to its distinct tuples, ready for the algebra. The loop research's stage 4 did this by hand before
-- calling contrast-families: 2M emulator rows are a few thousand distinct moves. Grouped by `group` (the move's
-- (src, dst), say), each group's distinct records go to kv_generalize (`generalize=1`: a template with value holes per
-- group) or out as contrast-families input (`out=<path>`: JSON { pos = [records] }, each record's `_where` its first
-- row). Streaming: the file is read line by line (cartograph.tracerows).
-- Params: file (relative to the root, or absolute); format (default `misc`, or declare `pattern` + `fields`, comma
-- list, with `value` hex|int|str); fields (the projection to deduplicate on, comma list, default all); group (comma
-- list); generalize ('1'); out (a path); limit (groups shown, default 20).
-- The CLAIM: the distinct tuples' counts add up to every row read, and with generalize=1 each group's template
-- re-instantiates every one of its records (the algebra's own law, checked).
local T = require 'cartograph.tracerows'

local function csv(s) if not s or s == '' then return nil end local t = {} for x in s:gmatch('[^,%s]+') do t[#t + 1] = x end return t end
local function resolve(store, f)
    if f:sub(1, 1) == '/' then return f end
    local root = store and store.data and store.data.root
    return (root and (root .. '/') or '') .. f
end
local function spec_of(p)
    if p.pattern and p.pattern ~= '' then
        return T.format({ pattern = p.pattern, fields = csv(p.fields_decl or p.fields) or {}, value = p.value or 'str' })
    end
    return T.format(p.format ~= '' and p.format or nil)
end

-- a template as text: every key, a hole shown as ?hN (with the kind when it is not a plain value hole)
local function show_template(A, g)
    local at = {}
    for _, h in ipairs(g.holes) do for _, s in ipairs(h.sites) do at[s] = h end end
    local keys = {}
    for k in pairs(g.template.o or {}) do keys[#keys + 1] = k end
    table.sort(keys)
    local parts = {}
    for _, k in ipairs(keys) do
        local h = at['$.' .. k] or at['$.' .. k .. '?']
        local v = h and ('?' .. h.id .. (h.kind ~= 'value' and (':' .. h.kind) or '')) or A.kv_ser(g.template.o[k]):gsub('^%a+:', '')
        parts[#parts + 1] = k .. '=' .. v
    end
    return '{' .. table.concat(parts, ', ') .. '}'
end

return {
    name = 'trace-rows',
    kind = 'discovery',
    tags = { 'find', 'algebra', 'trace' },
    measures = 'CART-2203',
    summary = 'read an ordered observation file (an instruction trace) as keyed terms and deduplicate it to distinct tuples, grouped by `group`; generalize=1 anti-unifies each group (kv_generalize), out=<path> writes contrast-families input: file, format (misc) or pattern+fields, fields, group, generalize, out, limit',
    params = { file = 'string', format = 'string?', pattern = 'string?', fields = 'string?', fields_decl = 'string?',
        value = 'string?', group = 'string?', generalize = 'string?', out = 'string?', limit = 'string?' },
    measure = function (store, p)
        local spec, why = spec_of(p)
        if not spec then return { error = why } end
        local d, err = T.distinct(resolve(store, p.file), spec, p.pattern and nil or csv(p.fields), csv(p.group))
        if not d then return { error = 'cannot read the trace: ' .. tostring(err) } end
        local gen = p.generalize == '1' or p.generalize == 'true'
        local A = gen and require('cartograph.algebra').load() or nil
        local limit = tonumber(p.limit) or 20
        local groups, total, all = {}, 0, {}
        for gi, gk in ipairs(d.order) do
            local g = d.groups[gk]
            local count = 0
            for _, t in ipairs(g.tuples) do
                count = count + t.n
                local r = vim.deepcopy(t.record); r._where = 'row ' .. t.first; all[#all + 1] = r
            end
            total = total + count
            local row = { group = gk, distinct = #g.tuples, rows = count }
            if gen then
                local kv = {}
                for i, t in ipairs(g.tuples) do kv[i] = A.lua_kv(t.record) end
                local gg = A.kv_generalize(kv)
                local back = true
                for i = 1, gg.n do if not A.kv_eq(gg.instantiate(i), kv[i]) then back = false end end
                row.template, row.holes, row.rebuilt = show_template(A, gg), #gg.holes, back
            end
            if gi <= limit then groups[#groups + 1] = row else row.hidden = true end
            if not row.hidden or gen then groups.__all = groups.__all or {}; groups.__all[#groups.__all + 1] = row end
        end
        if p.out and p.out ~= '' then
            local fd, e = io.open(resolve(store, p.out), 'w')
            if not fd then return { error = 'cannot write ' .. tostring(p.out) .. ': ' .. tostring(e) } end
            fd:write(vim.json.encode({ pos = all, neg = {} })); fd:close()
        end
        local rebuilt = true
        for _, r in ipairs(groups.__all or {}) do if r.rebuilt == false then rebuilt = false end end
        groups.__all = nil
        return { rows = d.rows, counted = total, distinct = d.distinct, groups = groups, ngroups = #d.order,
            other = d.other, unparsed = d.unparsed, xz_rows = d.xz_rows, attrs = d.attrs,
            generalized = gen or nil, rebuilt = gen and rebuilt or nil, out = (p.out ~= '' and p.out) or nil }
    end,
    claim = function (v)
        if v.error then return false, v.error end
        if v.counted ~= v.rows then return false, ('the distinct tuples count %d rows, the stream read %d'):format(v.counted, v.rows) end
        if v.generalized and not v.rebuilt then return false, 'a group template does not re-instantiate one of its records' end
        return true, ('%d rows -> %d distinct tuples in %d group(s); %d non-row line(s), %d unparsed, %d row(s) with x/z values%s')
            :format(v.rows, v.distinct, v.ngroups, v.other, v.unparsed, v.xz_rows,
                v.generalized and '; each group anti-unified (templates re-instantiate their records)' or '')
    end,
    examples = {
        {
            name = 'a MISC trace: crash is an attribute, x/z digits a value, UART bytes and a half row are counted, duplicates collapse',
            files = { ['emu.trace'] = table.concat({
                'boot',
                'PC: 0010 : 0100 -( 0110 )-> 0008 ACCU: 0110 ',
                'CRASH PC: 0012 : 0100 -( 0110 )-> 0008 ACCU: 0110 ',
                'PC: 0014 : 0100 -( 00xx )-> 0008 ACCU: 0110',
                'PC: 0010 : 0100 -( 0110 )-> 0008 ACCU: 0110',
                'PC: 0020 : 0008 -( 0001 )-> 0100 ACCU: 0001',
                'PC: 0016 : 01',
            }, '\n') .. '\n' },
            params = { file = 'emu.trace', group = 'src,dst', generalize = '1' },
            expect = { holds = true, check = function (v)
                if v.rows ~= 5 or v.distinct ~= 4 or v.ngroups ~= 2 then return false, vim.inspect(v) end
                if v.other ~= 1 or v.unparsed ~= 1 or v.xz_rows ~= 1 or (v.attrs.crash or 0) ~= 1 then return false, vim.inspect(v) end
                local g = v.groups[1]
                if g.group ~= '0100 0008' or g.distinct ~= 3 or g.rows ~= 4 then return false, vim.inspect(g) end
                -- the template: (src, dst) constant, pc and val holes, crash a presence hole
                if not (g.template:find('src=256', 1, true) and g.template:find('dst=8', 1, true) and g.template:find('pc=?h', 1, true)) then
                    return false, g.template
                end
                return v.rebuilt, 'templates re-instantiate'
            end },
        },
        {
            name = 'a declared format: pattern + fields, read as integers',
            files = { ['t.log'] = 'step 1 a=3\nstep 2 a=3\nnoise\nstep 3 a=4\n' },
            params = { file = 't.log', pattern = 'step (%d+) a=(%d+)', fields_decl = 'i,a', value = 'int', fields = '' },
            expect = { holds = true, check = function (v)
                return v.rows == 3 and v.distinct == 3 and v.other == 1, vim.inspect(v)
            end },
        },
        {
            name = 'an unknown format is refused, by name',
            files = { ['t.log'] = 'x\n' },
            params = { file = 't.log', format = 'nope' },
            expect = { holds = false, check = function (v) return (v.error or ''):find('no trace format "nope"', 1, true) ~= nil, tostring(v.error) end },
        },
    },
}
