-- TRACE-CASES (discovery, CART-2186): two ordered observation streams compared pair by pair and every pair CLASSIFIED
-- BY AN EXTERNAL CASE MAP — `first last id` per line (images/*.cases in the loop research: which probe case a pc
-- belongs to). The case id is reported AS GIVEN: what a case means (a hypothesis it tests, H1 / H2 / H3) stays with
-- the case map's owner, joined on the id outside cartograph (the research's compare.lua does both, by hand).
-- Two joins:
--   lockstep  row i against row i (a kernel run: one program from one start; trace-lockstep)
--   key       (key value, occurrence): a straight-line probe, where a jump taken on one side leaves a row on ONE
--             side (only-a / only-b) instead of shifting every row after it
-- `fold=1` folds REPEATS: a row identical to the one before it on its side is the machine standing still (the final
-- halt loop), counted per side, not compared.
-- Per case: pairs, agreed, diverged, the class counts ('differs:<fields>', '+crash', only-a / only-b); every
-- divergence listed (up to `limit`) with its case, its place (`pc#occurrence` or the row index), its class, its rank
-- among its case's divergences (`nth`: 1 = the case's first, later ones may be its consequences) and both rows.
-- Rows outside every case go to case '-'.
-- Params: a, b (files); cases (the case map file); join (lockstep | key, default key); key (the join field(s), comma
-- list, default pc); case_field (default pc); fold ('1'); fields (the compared projection); format / pattern +
-- fields_decl + value; limit (divergences listed, default 100).
-- The CLAIM: per case agreed + diverged = pairs, the cases' pairs add up to every pair the join made, and the class
-- counts add up to the divergences.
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
    name = 'trace-cases',
    kind = 'discovery',
    tags = { 'find', 'compare', 'trace' },
    measures = 'CART-2186',
    summary = 'compare two ordered observation files (instruction traces) and classify every pair by an external case map (`first last id`): per case agreed / diverged and the class counts, each divergence with its case, place and rank in its case; join lockstep or key (pc#occurrence), fold=1 folds halt-loop repeats: a, b, cases, join, key, case_field, fold, fields, format, limit',
    params = { a = 'string', b = 'string', cases = 'string', join = 'string?', key = 'string?', case_field = 'string?',
        fold = 'string?', fields = 'string?', format = 'string?', pattern = 'string?', fields_decl = 'string?',
        value = 'string?', limit = 'string?' },
    measure = function (store, p)
        local spec, why = spec_of(p)
        if not spec then return { error = why } end
        local map, merr = T.cases(resolve(store, p.cases))
        if not map then return { error = 'cannot read the case map: ' .. tostring(merr) } end
        local join = (p.join and p.join ~= '') and p.join or 'key'
        if join ~= 'key' and join ~= 'lockstep' then return { error = ('join is lockstep or key, not %q'):format(join) } end
        local A, ea = T.stream(resolve(store, p.a), spec)
        if not A then return { error = 'a: ' .. tostring(ea) } end
        local B, eb = T.stream(resolve(store, p.b), spec)
        if not B then A.close(); return { error = 'b: ' .. tostring(eb) } end
        local fold = p.fold == '1' or p.fold == 'true'
        local fields = csv(p.fields)
        local FA, FB = A, B
        if fold then FA, FB = T.folded(A, spec, fields), T.folded(B, spec, fields) end
        local cf = (p.case_field and p.case_field ~= '') and p.case_field or 'pc'
        local limit = tonumber(p.limit) or 100
        local per, order, divs, ndiv, pairs_n = {}, {}, {}, 0, 0
        -- the key join's pairs arrive out of program order (a one-sided row is known only at the end): its divergences
        -- are held and ranked by `seq` after the join (a probe's few); lockstep's arrive in order and stream
        local held = join == 'key' and {} or nil
        local function on_pair(at, cls, a, b, seq)
            pairs_n = pairs_n + 1
            local r = a or b
            local c = map.case_of(r[cf])
            local id = c and c.id or '-'
            local k = per[id]
            if not k then k = { id = id, pairs = 0, agreed = 0, diverged = 0, classes = {} }; per[id] = k; order[#order + 1] = id end
            k.pairs = k.pairs + 1
            if cls == 'equal' then k.agreed = k.agreed + 1; return end
            k.diverged = k.diverged + 1
            k.classes[cls] = (k.classes[cls] or 0) + 1
            ndiv = ndiv + 1
            local d = { case = id, at = tostring(at), class = cls, nth = k.diverged, seq = seq or at,
                a = a and T.text(spec, a) or nil, b = b and T.text(spec, b) or nil }
            if held then held[#held + 1] = d elseif #divs < limit then divs[#divs + 1] = d end
        end
        local r, err
        if join == 'key' then
            r, err = T.keyjoin(FA, FB, spec, { key = csv(p.key) or { 'pc' }, fields = fields, on_pair = on_pair })
        else
            r, err = T.lockstep(FA, FB, spec, { fields = fields, context = 0, on_row = on_pair })
        end
        if not r then return { error = err } end
        if held then
            table.sort(held, function (x, y) if x.seq ~= y.seq then return x.seq < y.seq end return x.at < y.at end)
            local nth = {}
            for _, d in ipairs(held) do
                nth[d.case] = (nth[d.case] or 0) + 1; d.nth = nth[d.case]
                if #divs < limit then divs[#divs + 1] = d end
            end
        end
        local cases, classes = {}, {}
        for _, id in ipairs(order) do
            local k = per[id]
            local cl = {}
            for c, n in pairs(k.classes) do cl[#cl + 1] = c .. '=' .. n; classes[c] = (classes[c] or 0) + n end
            table.sort(cl)
            cases[#cases + 1] = { id = id, pairs = k.pairs, agreed = k.agreed, diverged = k.diverged,
                classes = #cl > 0 and table.concat(cl, ' ') or nil }
        end
        local touched = 0
        for _, c in ipairs(map.cases) do if per[c.id] then touched = touched + 1 end end
        return { join = join, pairs = pairs_n, diverged = ndiv, classes = classes, cases = cases, divergences = divs,
            listed = #divs, ncases = #map.cases, cases_hit = touched, overlaps = map.overlaps,
            a = { rows = A.n, repeats = fold and FA.repeats or nil, other = A.other, unparsed = A.unparsed, xz_rows = A.xz, attrs = A.attrs },
            b = { rows = B.n, repeats = fold and FB.repeats or nil, other = B.other, unparsed = B.unparsed, xz_rows = B.xz, attrs = B.attrs } }
    end,
    claim = function (v)
        if v.error then return false, v.error end
        local pairs_n, div, cls = 0, 0, 0
        for _, c in ipairs(v.cases) do
            if c.agreed + c.diverged ~= c.pairs then return false, ('case %s: %d agreed + %d diverged ~= %d pairs'):format(c.id, c.agreed, c.diverged, c.pairs) end
            pairs_n, div = pairs_n + c.pairs, div + c.diverged
        end
        for _, n in pairs(v.classes) do cls = cls + n end
        if pairs_n ~= v.pairs then return false, ('the cases hold %d pairs, the join made %d'):format(pairs_n, v.pairs) end
        if div ~= v.diverged or cls ~= v.diverged then return false, ('%d divergences, the cases count %d, the classes %d'):format(v.diverged, div, cls) end
        return true, ('%s join: %d pairs, %d diverged, in %d of %d case(s)%s'):format(v.join, v.pairs, v.diverged,
            v.cases_hit, v.ncases, v.overlaps > 0 and (', %d overlapping case pair(s): the first listed wins'):format(v.overlaps) or '')
    end,
    examples = {
        {
            name = 'a straight-line probe: a jump taken on one side is one row on one side, the halt loop folds, each divergence carries its case',
            files = {
                ['p.cases'] = '# probe cases\n0010 0012 src4/A\n0014 0016 dst7/A\n',
                ['emu.t'] = table.concat({
                    'PC: 0010 : 0004 -( 0001 )-> 0008 ACCU: 0000',
                    'PC: 0012 : 0008 -( 0001 )-> 09f0 ACCU: 0000',
                    'PC: 0014 : 0100 -( 0002 )-> 0007 ACCU: 0000',
                    'CRASH PC: 0016 : 0100 -( 0003 )-> 0007 ACCU: 0000',
                    'PC: 0018 : 0000 -( 0018 )-> 0000 ACCU: 0000',
                    'PC: 0018 : 0000 -( 0018 )-> 0000 ACCU: 0000',
                    'PC: 0018 : 0000 -( 0018 )-> 0000 ACCU: 0000',
                    'END steps=7 crashes=1',
                }, '\n') .. '\n',
                ['hw.t'] = table.concat({
                    'PC: 0010 : 0004 -( 00xx )-> 0008 ACCU: 0000',
                    'PC: 0014 : 0100 -( 0002 )-> 0007 ACCU: 0000',
                    'PC: 0016 : 0100 -( 0003 )-> 0007 ACCU: 0000',
                    'PC: 0018 : 0000 -( 0018 )-> 0000 ACCU: 0000',
                    'PC: 0018 : 0000 -( 0018 )-> 0000 ACCU: 0000',
                }, '\n') .. '\n',
            },
            params = { a = 'emu.t', b = 'hw.t', cases = 'p.cases', fold = '1' },
            expect = { holds = true, check = function (v)
                if v.pairs ~= 5 or v.diverged ~= 3 or v.a.repeats ~= 2 or v.b.repeats ~= 1 then return false, vim.inspect(v) end
                local by = {}
                for _, c in ipairs(v.cases) do by[c.id] = c end
                if by['src4/A'].diverged ~= 2 or by['src4/A'].classes ~= 'differs:val=1 only-a=1' then return false, vim.inspect(by['src4/A']) end
                if by['dst7/A'].classes ~= 'differs:+crash=1' or by['-'].agreed ~= 1 then return false, vim.inspect(v.cases) end
                local d = v.divergences[1]
                -- ranked in program order: the skipped marker move (0012, known one-sided only at the end) is src4/A's 2nd
                if d.case ~= 'src4/A' or d.at ~= '0010#1' or d.nth ~= 1 then return false, vim.inspect(v.divergences) end
                local m = v.divergences[2]
                if m.at ~= '0012#1' or m.class ~= 'only-a' or m.nth ~= 2 or v.divergences[3].nth ~= 1 then return false, vim.inspect(v.divergences) end
                return true, 'classified by case'
            end },
        },
        {
            name = 'lockstep join: the same pairs by row index, a skipped row shifts the rows after it',
            files = {
                ['p.cases'] = '0010 0016 all\n',
                ['emu.t'] = 'PC: 0010 : 0004 -( 0001 )-> 0008 ACCU: 0000\nPC: 0012 : 0008 -( 0001 )-> 09f0 ACCU: 0000\nPC: 0014 : 0100 -( 0002 )-> 0007 ACCU: 0000\n',
                ['hw.t'] = 'PC: 0010 : 0004 -( 0001 )-> 0008 ACCU: 0000\nPC: 0014 : 0100 -( 0002 )-> 0007 ACCU: 0000\n',
            },
            params = { a = 'emu.t', b = 'hw.t', cases = 'p.cases', join = 'lockstep' },
            expect = { holds = true, check = function (v)
                return v.pairs == 3 and v.diverged == 2 and v.divergences[1].at == '2' and v.classes['only-a'] == 1, vim.inspect(v)
            end },
        },
        {
            name = 'a malformed case map is refused by line number',
            files = { ['bad.cases'] = '0010 0012 a\nnot a case\n', ['t'] = 'PC: 0010 : 0004 -( 0001 )-> 0008 ACCU: 0000\n' },
            params = { a = 't', b = 't', cases = 'bad.cases' },
            expect = { holds = false, check = function (v)
                return (v.error or ''):find('bad.cases:2: not a case', 1, true) ~= nil, tostring(v.error)
            end },
        },
        {
            name = 'ranked in PROGRAM order, not pc order: a later occurrence of an early pc ranks after the rows between',
            files = {
                ['p.cases'] = '0010 0016 all\n',
                ['emu.t'] = 'PC: 0010 : 0001 -( 0001 )-> 0002 ACCU: 0000\nPC: 0012 : 0001 -( 0001 )-> 0002 ACCU: 0000\nPC: 0014 : 0001 -( 0001 )-> 0002 ACCU: 0000\nPC: 0010 : 0001 -( 0005 )-> 0002 ACCU: 0000\n',
                ['hw.t'] = 'PC: 0010 : 0001 -( 0001 )-> 0002 ACCU: 0000\nPC: 0014 : 0001 -( 0001 )-> 0002 ACCU: 0000\nPC: 0016 : 0001 -( 0001 )-> 0002 ACCU: 0000\nPC: 0010 : 0001 -( 0006 )-> 0002 ACCU: 0000\n',
            },
            params = { a = 'emu.t', b = 'hw.t', cases = 'p.cases' },
            expect = { holds = true, check = function (v)
                local got = {}
                for _, d in ipairs(v.divergences) do got[#got + 1] = d.nth .. ':' .. d.at end
                return table.concat(got, ' ') == '1:0012#1 2:0016#1 3:0010#2', table.concat(got, ' ')
            end },
        },
        {
            name = 'an unknown join is refused',
            files = { ['c'] = '0010 0012 a\n', ['t'] = 'PC: 0010 : 0004 -( 0001 )-> 0008 ACCU: 0000\n' },
            params = { a = 't', b = 't', cases = 'c', join = 'zip' },
            expect = { holds = false, check = function (v) return (v.error or ''):find('join is lockstep or key', 1, true) ~= nil, tostring(v.error) end },
        },
    },
}
