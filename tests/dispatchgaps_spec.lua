-- CART-2345: a function reached through a dispatch read dispatchtab cannot follow answered `escapes` with no site.
-- edges_callers now names the read: unnamed-arm, dispatch-alias-unfollowed, dispatch-root-untyped, and an `escapes`
-- premise carries the tables that hold the function. Notes only: no row, no edge, no change of the answer's absence.

local ts    = require 'cartograph.providers.treesitter'
local store = require 'cartograph.store'
local agent = require 'cartograph.agent'
local DT    = require 'cartograph.dispatchtab'

local function open(files, between)
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    for f, t in pairs(files) do
        local fd = assert(io.open(root .. '/' .. f, 'w')); fd:write(table.concat(t, '\n') .. '\n'); fd:close()
    end
    local data = ts.extract(root); data.root = root
    DT.attach(data)
    if between then between(data) end -- (before ingest folds the ranges a post-pass reads)
    store.ingest(data)
    return root, data
end
-- -> notes by kind, the answer
local function callers(file, name)
    local a = agent.answer(store, 'edges_callers', { ref = { file = file, kind = 'function', name = name } })
    ok(a.result, name .. ': answered')
    local notes = {}
    for _, x in ipairs(a.notes or {}) do if x.kind then notes[x.kind] = x end end
    return notes, a
end
local function gap_kinds(notes)
    local out = {}
    for k, x in pairs(notes) do if x.premise == 'dispatch-gap' then out[#out + 1] = k end end
    table.sort(out); return out
end
local LIB = {
    'local L = {}',
    'function L.imported(x) return x end',
    'function L.keep(t) L.kept = t end',
    'return L',
}

test('edges_callers: an arm naming an imported function is an unnamed-arm note on THAT module\'s function, with table, key and read (CART-2345)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = open({ ['lib.lua'] = LIB,
        ['other.lua'] = { 'local O = {}', 'function O.imported(x) return x end', 'return O' },       -- same name, another module
        ['m.lua'] = {
            "local lib = require 'lib'",
            'local function here(x) return x end',
            'local H = { a = here, c = lib.imported }',                                                -- 3
            'local COLD = { a = here, c = lib.keep }',                                                 -- never read
            'local function go(k, x) return H[k](x) end',                                              -- 5
            'return { go, COLD }',
        } })
    local notes, a = callers('lib.lua', 'L.imported')
    eq({}, a.result, 'a note, never a row')
    eq({ 'unnamed-arm' }, gap_kinds(notes))
    local s = notes['unnamed-arm'].evidence.sites[1]
    eq({ 'm.lua', 5, 'H', 'c', 'lib.imported', true, 3 }, { s.file, s.line, s.table, s.key, s.ref, s.decided, s.table_at.line })
    eq({}, gap_kinds((callers('other.lua', 'O.imported'))), 'the arm is bound to lib: a same-named function elsewhere is not it')
    eq({}, gap_kinds((callers('lib.lua', 'L.keep'))), 'a table no dispatch reads makes no gap')
    local _, h = callers('m.lua', 'here')
    eq(1, #h.result, 'a named arm is a row as before')
    vim.fn.delete(root, 'rf')
end)

test('edges_callers: a table read through a local assigned again is a dispatch-alias-unfollowed note citing every assignment (CART-2345)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = open({ ['m.lua'] = {
        'local function a1(x) return x end',
        'local function a2(x) return x end',
        'local A = { a = a1, b = a2 }',                                                                -- 3
        'local function alias(k, x)',
        '    local h = A[k]',                                                                          -- 5
        '    if not h then h = print end',                                                             -- 6
        '    return h(x)',                                                                             -- 7
        'end',
        'local function b1(x) return x end',
        'local function b2(x) return x end',
        'local B = { a = b1, b = b2 }',
        'local function both(k, x)',
        '    local h = B[k]',
        '    if not h then h = print end',
        '    h(x)',
        '    return B[k](x)',                                                                          -- and a read that IS followed
        'end',
        'return { alias, both }',
    } })
    local notes, a = callers('m.lua', 'a1')
    eq({}, a.result)
    eq({ 'dispatch-alias-unfollowed' }, gap_kinds(notes))
    local s = notes['dispatch-alias-unfollowed'].evidence.sites[1]
    eq({ 'm.lua', 7, 'h', 'A', 'reassigned', 5 }, { s.file, s.line, s.name, s.table, s.reason, s.read_line })
    eq({ 6 }, s.also_lines, 'where its other value comes from')
    local n2, b = callers('m.lua', 'b1')
    eq(1, #b.result, 'the followed read makes the row')
    eq({}, gap_kinds(n2), 'a caller already shown is no gap')
    vim.fn.delete(root, 'rf')
end)

test('edges_callers: a dispatch on a parameter / a call\'s result / a require is a note only where the table is seen to arrive (CART-2345)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = open({
        ['tab.lua'] = { 'local function t1(x) return x end', 'local function t2(x) return x end',
            'local T = { a = t1, b = t2 }', 'return T' },
        ['not.lua'] = { 'local function n1(x) return x end', 'local function n2(x) return x end',
            'local N = { a = n1, b = n2 }', 'print(N)', 'return print' },                              -- N leaves, but is not what it returns
        ['usenot.lua'] = { "local other = require 'not'", 'local function viaother(k) return other[k](1) end', 'return viaother' },
        ['use.lua'] = { "local tab = require 'tab'", 'local function viareq(k) return tab[k](1) end', 'return viareq' },
        ['deep.lua'] = { 'local function d1(x) return x end', 'local function d2(x) return x end',
            'local D = { a = { go = d1 }, b = { go = d2 } }', 'return D' },
        ['usedeep.lua'] = { "local deep = require 'deep'", 'local function viadeep(k) return deep[k].go(1) end', 'return viadeep' },
        ['m.lua'] = {
            'local function p1(x) return x end',
            'local function p2(x) return x end',
            'local P = { a = { go = p1 }, b = { go = p2, stop = p1 } }',                              -- 3
            'local function drive(t, k) return t[k].go(1) end',                                        -- 4
            'local function start(k) return drive(P, k) end',                                          -- 5
            'local function far(t, k) return t[k].go(1) end',                                          -- nobody hands it P
            'local function shut(t, k) t = {}; return t[k].go(1) end',                                 -- the parameter is replaced
            'local function start2(k) return shut(P, k) end',
            'local function c1(x) return x end',
            'local function c2(x) return x end',
            'local C = { a = c1, b = c2 }',
            'local function make() return C end',                                                      -- 12
            'local function viacall(k) local t = make(); return t[k](1) end',                          -- 13
            'local function held(t, k) local v = t[k]; return v.go(1) end',                            -- 14: through a local
            'local function start3(k) return held(P, k) end',                                          -- 15
            'return { start, far, start2, viacall, start3 }',
        } })
    local function sites(file, name)
        local notes, a = callers(file, name)
        eq({}, a.result, name .. ': no row')
        local x, out = notes['dispatch-root-untyped'], {}
        for _, s in ipairs(x and x.evidence.sites or {}) do
            out[#out + 1] = ('%s:%d %s=%s %s from %s:%d'):format(s.file, s.line, s.bind, s.root, s.table, s.arrives.file, s.arrives.line)
        end
        return out
    end
    local want = { 'm.lua:4 param=t P from m.lua:5', 'm.lua:14 param=t P from m.lua:15' }
    eq(want, sites('m.lua', 'p1'), 'only the functions P is handed to, and not the one that replaces it')
    eq(want, sites('m.lua', 'p2'))
    eq({ 'm.lua:13 call=t C from m.lua:13' }, sites('m.lua', 'c1'))
    eq({ 'usedeep.lua:2 require=deep D from deep.lua:3' }, sites('deep.lua', 'd1'))
    local nt, t = callers('tab.lua', 't1')
    eq({ 'viareq', {} }, { t.result[1].name, gap_kinds(nt) }, '`tab[k](1)` is followed: a row, no note (CART-2348)')
    eq({}, sites('not.lua', 'n1'), 'the module returns something else')
    vim.fn.delete(root, 'rf')
end)

test('edges_callers: an `escapes` premise names the tables that hold the function, their key, reads and leaves (CART-2345)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = open({ ['lib.lua'] = LIB, ['m.lua'] = {
        "local lib = require 'lib'",
        'local function es(x) return x end',
        'local E = { only = { run = es } }',                                                           -- 3
        'local function leak() return lib.keep(E) end',                                                -- 4
        'local function shadow(es) return { x = es } end',                                             -- a parameter: not this es
        'local function arg(x) return x end',
        'lib.keep({ 1, arg })',                                                                        -- 7
        'local function bare(x) return x end',
        'lib.keep(bare)',                                                                              -- in no table
        'return { leak, shadow }',
    } })
    local _, a = callers('m.lua', 'es')
    eq('frontier', a.absence); eq('escapes', a.absence_why.premise)
    local ev = a.absence_why.evidence
    eq(1, ev.n, 'the shadowing parameter\'s table is not one')
    local t = ev.tables[1]
    eq({ 'table', 'E', 'only.run', 'm.lua', 3, 0, 1, 4 },
        { t.owner, t.table, t.key, t.file, t.line, t.n_reads, t.n_leaves, t.leaves[1].line })
    local _, b = callers('m.lua', 'arg')
    local u = b.absence_why.evidence.tables[1]
    eq({ 'argument', 'lib.keep', '2', 7 }, { u.owner, u.table, u.key, u.line })
    local _, c = callers('m.lua', 'bare')
    eq('escapes', c.absence_why.premise)
    eq(vim.NIL, c.absence_why.evidence, 'no table holds it: no evidence, as before')
    vim.fn.delete(root, 'rf')
end)

test('dispatchtab.gaps: python\'s imported arm is a gap; a lambda has no name to look for; a second attach makes the same list (CART-2345)', function ()
    if not parser_available('python') then skip 'no python parser' end
    local again
    local root, data = open({ ['ops.py'] = { 'def neg(x):', '    return -x' },
        ['m.py'] = { 'from ops import neg', 'def add(x):', '    return x', "OPS = {'neg': neg, 'add': add, 'l': lambda x: x}",
            'def run(op, x):', '    return OPS[op](x)' } },
        function (data) again = DT.attach(data).gaps end)
    local function flat(gs)
        local out = {}
        for _, g in ipairs(gs) do out[#out + 1] = ('%s %s:%d %s.%s -> %s'):format(g.kind, g.file, g.line, g.tname, g.key, table.concat(g.to, ',')) end
        return out
    end
    local want = { 'unnamed-arm m.py:5 OPS.neg -> ops.py::neg@0' }
    eq(want, flat(data.dispatchtab.gaps))
    eq(want, flat(again), 'idempotent')
    vim.fn.delete(root, 'rf')
end)
