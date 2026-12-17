-- cartograph.conserve — the CONSERVATION CHECK of a `conserve/1` certificate: does every path from a removal reach exactly
-- one insertion? Zero is loss, two is duplication (CART-2404).
--
-- TRANSPLANTED BY HAND from flowpath, which is the reference: lean/Flowpath/Check/Conserve.lean (the counting theorem
-- `trace_mem`: a closed annotation holds the count of every path) and `flowdump conserve` (Check/Main.lean). The names here
-- are the Lean names, and the order is the Lean order: read them side by side. NOTHING IS PROVED ABOUT THIS COPY; it was
-- compared with the reference row by row. A change there must be made here.
--
-- THE INPUT IS A CERTIFICATE, NOT A PROGRAM. Its graph and labels are CLAIMS somebody made (flowpath probes/conserve/RULE.md
-- §3 says when each holds); the verdict is only as good as they are. Cartograph does not make certificates.
--   node label { lo, hi, unk }   how many of the tracked units one visit consumes; unk: the declarations do not settle it
--   count                        saturates at 2 ("two or more")
--   annotation                   per node, the set of (count, touched-unk) pairs a path from it may end with
local M = {}

local PAIRS = { { 0, false }, { 1, false }, { 2, false }, { 0, true }, { 1, true }, { 2, true } }

local function sat(n) if n > 2 then return 2 end return n end
local function bitOf(c, u) if u then return c + 4 end return c + 1 end
-- the units a label allows at one visit, saturated
local function ks(l)
    local out, lo, hi = {}, sat(l.lo), sat(l.hi)
    for k = 0, 2 do if lo <= k and k <= hi then out[#out + 1] = k end end
    return out
end
local function fitsB(l, k) return l.lo <= k and (2 <= l.hi or k <= l.hi) end

-- a graph: { n, lab = { [id] = label }, succ = { [id] = { ids } }, exit = { [id] = true } }, ids from 0
local function round(g, A)
    local B = {}
    for v = 0, g.n - 1 do
        local l, s = g.lab[v], {}
        for b = 1, 6 do s[b] = A[v][b] end
        local kl = ks(l)
        if g.exit[v] then for _, k in ipairs(kl) do s[bitOf(sat(k), l.unk)] = true end end
        for _, m in ipairs(g.succ[v]) do
            for _, p in ipairs(PAIRS) do
                if A[m][bitOf(p[1], p[2])] then
                    for _, k in ipairs(kl) do s[bitOf(sat(k + p[1]), l.unk or p[2])] = true end
                end
            end
        end
        B[v] = s
    end
    return B
end

function M.annotate(g)
    local A = {}
    for v = 0, g.n - 1 do A[v] = { false, false, false, false, false, false } end
    for _ = 1, 6 * g.n + 1 do
        local B, same = round(g, A), true
        for v = 0, g.n - 1 do for b = 1, 6 do if A[v][b] ~= B[v][b] then same = false end end end
        if same then return A end
        A = B
    end
    return A
end

-- an exit holds its own counts, and a node every successor's count shifted by its own units
local function closedAt(g, A, v)
    local l = g.lab[v]
    local kl = ks(l)
    if g.exit[v] then for _, k in ipairs(kl) do if not A[v][bitOf(sat(k), l.unk)] then return false end end end
    for _, m in ipairs(g.succ[v]) do
        for _, p in ipairs(PAIRS) do
            if A[m][bitOf(p[1], p[2])] then
                for _, k in ipairs(kl) do if not A[v][bitOf(sat(k + p[1]), l.unk or p[2])] then return false end end
            end
        end
    end
    return true
end
function M.closed(g, A)
    for v = 0, g.n - 1 do if not closedAt(g, A, v) then return false end end
    return true
end

local function all(s, c)
    for b = 1, 6 do if s[b] and b ~= bitOf(c, false) then return false end end
    return true
end
--- the verdict at the birth node `r`, from a CLOSED annotation (else `unchecked`)
function M.verdict(g, A, r)
    if not M.closed(g, A) then return 'unchecked' end
    local s = A[r]
    if not (s[1] or s[2] or s[3] or s[4] or s[5] or s[6]) then return 'no-run' end
    if all(s, 1) then return 'conserved' end
    if all(s, 0) then return 'loss' end
    if all(s, 2) then return 'duplication' end
    if s[1] and s[3] then return 'may-loss+may-duplication' end
    if s[1] then return 'may-loss' end
    if s[3] then return 'may-duplication' end
    return 'unknown'
end

-- ── the witness of a "may" verdict ── a path of the GRAPH; that a real run takes it is not claimed

--- the (count, unk) of a witness `{ { node, units }, … }`, or nil when it is no path to an exit with fitting units
function M.validW(g, w)
    local c, u
    for i = #w, 1, -1 do
        local v, k = w[i][1], w[i][2]
        local l = g.lab[v]
        if not l or not fitsB(l, k) then return nil end
        if i == #w then
            if not g.exit[v] then return nil end
            c, u = sat(k), l.unk
        else
            local is = false
            for _, m in ipairs(g.succ[v]) do if m == w[i + 1][1] then is = true end end
            if not is then return nil end
            c, u = sat(k + c), l.unk or u
        end
    end
    return c, u
end

--- search a witness from `v` for (c, u): depth first, each (node, count, flag) visited once -> list | nil
function M.findW(g, A, v, c, u)
    local seen = {}
    local function go(v1, c1, u1)
        local key = v1 * 6 + bitOf(c1, u1)
        if seen[key] or not A[v1][bitOf(c1, u1)] then return nil end
        seen[key] = true
        local l = g.lab[v1]
        local kl = ks(l)
        if g.exit[v1] and l.unk == u1 then
            for _, k in ipairs(kl) do if sat(k) == c1 then return { { v1, k } } end end
        end
        for _, m in ipairs(g.succ[v1]) do
            for _, k in ipairs(kl) do
                for _, p in ipairs(PAIRS) do
                    if sat(k + p[1]) == c1 and (l.unk or p[2]) == u1 then
                        local w = go(m, p[1], p[2])
                        if w then
                            local out = { { v1, k } }
                            for _, x in ipairs(w) do out[#out + 1] = x end
                            return out
                        end
                    end
                end
            end
        end
        return nil
    end
    return go(v, c, u)
end

--- the graph of one token over the certificate's control flow: an unlabelled node is [0, 0]; an edge back INTO the birth
--- node goes to an added exit, where the old units are dead ([0, 0], `rebirth = dead`) or unsettled
function M.graph(C, t)
    local n = #C.nodes
    local g = { n = n + 1, lab = {}, succ = {}, exit = {} }
    for i = 0, n - 1 do
        g.lab[i] = { lo = 0, hi = 0, unk = false }
        local l = {}
        for _, m in ipairs(C.succ[i + 1] or {}) do if m == t.birth then l[#l + 1] = n else l[#l + 1] = m end end
        g.succ[i] = l
    end
    for _, l in ipairs(t.labels) do if l.node < n then g.lab[l.node] = { lo = l.lo, hi = l.hi, unk = l.unk or false } end end
    if t.rebirth == 'dead' then g.lab[n] = { lo = 0, hi = 0, unk = false } else g.lab[n] = { lo = 0, hi = 2, unk = true } end
    g.succ[n] = {}
    for _, e in ipairs(C.exit) do if e < n then g.exit[e] = true end end
    g.exit[n] = true
    return g
end

-- ── the reader ── every key as written: `vim.json.decode` drops a repeated key, and RULE.md §5 refuses one. It accepts
-- what flowpath's reader accepts (Check/Dump.lean). A string's bytes are kept as they are (the reference re-reads invalid
-- UTF-8 as Latin-1: only the printed text differs)

local function utf8(cp)
    if cp >= 0xD800 and cp <= 0xDFFF then cp = 0 end -- (a lone surrogate is no character: the reference reads NUL)
    if cp < 0x80 then return string.char(cp) end
    if cp < 0x800 then return string.char(0xC0 + math.floor(cp / 64), 0x80 + cp % 64) end
    return string.char(0xE0 + math.floor(cp / 4096), 0x80 + math.floor(cp / 64) % 64, 0x80 + cp % 64)
end
local ESC = { n = '\n', t = '\t', r = '\r', b = '\b', f = '\f' }

-- a reader over `s`: each method reads one value at the position; after the first error every method returns at once
local function reader(s)
    local R = { i = 1, err = nil }
    local function fail(why) if not R.err then R.err = ('%s at byte %d'):format(why, R.i - 1) end end
    function R.ws() R.i = s:find('[^ \n\r\t]', R.i) or #s + 1 end
    function R.eat(c) R.ws(); if s:sub(R.i, R.i) == c then R.i = R.i + 1; return true end return false end
    local function expect(c) if not R.eat(c) then fail("expected '" .. c .. "'" .. (R.i > #s and ', got end of input' or '')) end end
    local function lit(w)
        R.ws()
        for j = 1, #w do
            if s:sub(R.i, R.i) ~= w:sub(j, j) then fail('expected ' .. w); return end
            R.i = R.i + 1
        end
    end
    function R.nat()
        R.ws()
        local d = s:match('^%d+', R.i)
        if not d then fail('expected a natural number'); return 0 end
        R.i = R.i + #d
        return tonumber(d)
    end
    function R.bool()
        R.ws()
        local c = s:sub(R.i, R.i)
        if c == 't' then lit('true'); return true elseif c == 'f' then lit('false'); return false end
        fail('expected a boolean'); return false
    end
    function R.str()
        expect('"')
        local out = {}
        while not R.err do
            local e = s:find('["\\]', R.i)
            if not e then R.i = #s + 1; fail('unterminated string'); break end
            out[#out + 1] = s:sub(R.i, e - 1)
            R.i = e + 1
            if s:sub(e, e) == '"' then break end
            local c = s:sub(R.i, R.i)
            if c == '' then fail('unterminated escape')
            elseif c == 'u' then
                local h = s:match('^%x*', R.i + 1):sub(1, 4)
                R.i = R.i + 1 + #h
                if #h == 4 then out[#out + 1] = utf8(tonumber(h, 16)) else fail('bad \\u escape') end
            else out[#out + 1] = ESC[c] or c; R.i = R.i + 1 end
        end
        return table.concat(out)
    end
    function R.arr(p)
        local out = {}
        expect('[')
        if R.err or R.eat(']') then return out end
        while not R.err do
            out[#out + 1] = p()
            if not R.eat(',') then expect(']'); break end
        end
        return out
    end
    -- an object: f(key) reads that key's value
    function R.obj(f)
        expect('{')
        if R.err or R.eat('}') then return end
        while not R.err do
            local k = R.str()
            expect(':')
            if R.err then return end
            f(k)
            if not R.eat(',') then expect('}'); break end
        end
    end
    function R.skip()
        if R.err then return end
        R.ws()
        local c = s:sub(R.i, R.i)
        if c == '"' then R.str() elseif c == '{' then R.obj(R.skip) elseif c == '[' then R.arr(R.skip)
        elseif c == 't' then lit('true') elseif c == 'f' then lit('false') elseif c == 'n' then lit('null')
        elseif c == '' then fail('expected a value')
        else
            R.eat('-'); R.nat()
            if R.eat('.') then R.nat() end
        end
    end
    return R
end

--- a certificate's text -> { format, scope = { { key, value } }, nodes, succ, exit, tokens, keys, unknown, trailing } | nil, why
function M.read(s)
    local R = reader(s)
    local C = { format = '', scope = {}, nodes = {}, succ = {}, exit = {}, tokens = {}, keys = {}, unknown = {} }
    -- an object of declared fields: each key is kept in `keys`, the unknown ones too (M.problems refuses them)
    local function record(x, fields)
        x.keys = {}
        R.obj(function (k)
            x.keys[#x.keys + 1] = k
            if fields[k] then x[k] = fields[k]() else R.skip() end
        end)
        return x
    end
    local LABEL = { node = R.nat, lo = R.nat, hi = R.nat, unk = R.bool, why = R.str }
    local NODE = { id = R.nat, at = R.str, kind = R.str }
    local TOKEN = { birth = R.nat, what = R.str, claim = R.str, rebirth = R.str, may_be_empty = R.bool,
        labels = function () return R.arr(function () return record({ node = 0, lo = 0, hi = 0, unk = false, why = '' }, LABEL) end) end }
    local TOP = {
        format = R.str,
        scope = function () local l = {}; R.obj(function (k) l[#l + 1] = { k, R.str() } end); return l end,
        nodes = function () return R.arr(function () return record({ id = 0, at = '', kind = '' }, NODE) end) end,
        succ = function () return R.arr(function () return R.arr(R.nat) end) end,
        exit = function () return R.arr(R.nat) end,
        tokens = function ()
            return R.arr(function () return record({ birth = 0, what = '', claim = '', rebirth = '', may_be_empty = false, labels = {} }, TOKEN) end)
        end,
    }
    record(C, TOP)
    if R.err then return nil, R.err end
    for _, k in ipairs(C.keys) do if not TOP[k] then C.unknown[#C.unknown + 1] = k end end
    R.ws()
    C.trailing = R.i <= #s
    return C
end

local function int(n) return ('%.0f'):format(n) end
local function count(l, x) local n = 0; for _, y in ipairs(l) do if y == x then n = n + 1 end end return n end
local function uniq(l) local out, seen = {}, {}; for _, x in ipairs(l) do if not seen[x] then seen[x] = true; out[#out + 1] = x end end return out end

--- why the certificate is refused, every reason in the reference's order and words ({} = well formed). It fails CLOSED: a key
--- it does not know might have changed the meaning
function M.problems(C)
    local n, ps = #C.nodes, {}
    local function p(f, ...) ps[#ps + 1] = f:format(...) end
    local function known(where, keys, allowed, required)
        for _, k in ipairs(keys) do if count(allowed, k) == 0 then p('%s: unknown key %s (fail closed)', where, k) end end
        for _, k in ipairs(uniq(keys)) do if count(keys, k) > 1 then p('%s: key %s twice', where, k) end end
        for _, k in ipairs(required) do if count(keys, k) == 0 then p('%s: missing %s', where, k) end end
    end
    if C.format ~= 'conserve/1' then p('format %s (want conserve/1)', C.format) end
    if C.trailing then p('bytes after the top-level object') end
    for _, k in ipairs(C.unknown) do p('unknown key %s (fail closed)', k) end
    for _, k in ipairs(uniq(C.keys)) do if count(C.keys, k) > 1 then p('top-level key %s twice', k) end end
    for _, kv in ipairs(C.scope) do
        local k, v = kv[1], kv[2]
        if k == 'errors' and v ~= 'aborted' and v ~= 'counted' then p('scope errors=%s (want aborted | counted)', v) end
        if k ~= 'handler' and k ~= 'errors' and k ~= 'end' then p('scope: unknown key %s (fail closed)', k) end
    end
    for i, nd in ipairs(C.nodes) do known('node ' .. i - 1, nd.keys, { 'id', 'at', 'kind' }, { 'id' }) end
    for i, t in ipairs(C.tokens) do
        known('token ' .. i - 1, t.keys, { 'birth', 'what', 'claim', 'labels', 'rebirth', 'may_be_empty' }, { 'birth' })
        if t.rebirth ~= '' and t.rebirth ~= 'dead' and t.rebirth ~= 'live' then p('token %d: rebirth %s (want dead | live)', i - 1, t.rebirth) end
        for _, l in ipairs(t.labels) do
            known(('token %d label on %s'):format(i - 1, int(l.node)), l.keys, { 'node', 'lo', 'hi', 'unk', 'why' }, { 'node', 'lo', 'hi' })
        end
    end
    -- (a node that is no exit and has no successor would end paths silently)
    for i = 0, n - 1 do if #(C.succ[i + 1] or {}) == 0 and count(C.exit, i) == 0 then p('node %d: no successor and no exit', i) end end
    for i, nd in ipairs(C.nodes) do if nd.id ~= i - 1 then p('node %d has id %s', i - 1, int(nd.id)) end end
    if #C.succ > n then p('succ longer than nodes') end
    for i, ss in ipairs(C.succ) do for _, m in ipairs(ss) do if m >= n then p('edge %d -> %s: no such node', i - 1, int(m)) end end end
    for _, e in ipairs(C.exit) do if e >= n then p('exit %s: no such node', int(e)) end end
    for _, t in ipairs(C.tokens) do
        if t.birth >= n then p('token at %s: no such node', int(t.birth)) end
        local on = {}
        for i, l in ipairs(t.labels) do
            on[i] = l.node
            if l.node >= n then p('label on %s: no such node', int(l.node)) end
            if l.hi < l.lo then p('label on %s: hi < lo', int(l.node)) end
            if l.lo > 2 then p('label on %s: lo %s > 2 (counts saturate at 2: use lo = 2)', int(l.node), int(l.lo)) end
        end
        for _, nd in ipairs(uniq(on)) do if count(on, nd) > 1 then p('two labels on %s', int(nd)) end end
    end
    return ps
end

-- ── the report ──

--- check a certificate's text -> { exit, unreadable = why } | { exit, nodes, scope, refused = { reasons }, tokens = { { what, at,
--- verdict, claim, agrees, may_be_empty, witness = { { count, path | nil, valid } }, unsettled | nil, settled } } }
--- exit (the reference's): 0 well formed and every claim agrees, 1 refused or a claim disagrees, 2 unreadable
function M.check(s)
    local C, why = M.read(s)
    if not C then return { exit = 2, unreadable = why } end
    local R = { exit = 0, nodes = #C.nodes, scope = C.scope, refused = M.problems(C), tokens = {} }
    if #R.refused > 0 then R.exit = 1; return R end
    local function at(i)
        local nd = C.nodes[i + 1]
        if nd then return nd.at .. ' ' .. nd.kind end
        return '(back at the removal)' -- (the added exit: the one id past the nodes)
    end
    for ti, t in ipairs(C.tokens) do
        local g = M.graph(C, t)
        local A = M.annotate(g)
        local vd = M.verdict(g, A, t.birth)
        local r = { what = t.what, at = at(t.birth), verdict = vd, claim = t.claim, agrees = t.claim == '' or t.claim == vd,
            may_be_empty = t.may_be_empty, witness = {}, settled = {} }
        if not r.agrees or vd == 'unchecked' then R.exit = 1 end
        local s1 = A[t.birth]
        for _, c in ipairs { 0, 2 } do
            if s1[c + 1] and not all(s1, 0) and not all(s1, 2) then
                local w = M.findW(g, A, t.birth, c, false)
                local x = { count = c, valid = false }
                if w then
                    local c2, u2 = M.validW(g, w)
                    x.valid, x.path = c2 == c and u2 == false, {}
                    for i, vk in ipairs(w) do x.path[i] = ('%s[%d]'):format(at(vk[1]), vk[2]) end
                end
                if not x.valid then R.exit = 1 end
                r.witness[#r.witness + 1] = x
            end
        end
        if vd == 'unknown' then
            -- (every node reached from the removal, in the reference's order: round by round over the list so far)
            local l, seen = { t.birth }, { [t.birth] = true }
            for _ = 0, g.n do
                for i = 1, #l do
                    for _, m in ipairs(g.succ[l[i]]) do if not seen[m] then seen[m] = true; l[#l + 1] = m end end
                end
            end
            r.unsettled = {}
            for _, v in ipairs(l) do if g.lab[v].unk then r.unsettled[#r.unsettled + 1] = at(v) end end
        end
        -- (a `park` is an obligation on whoever takes the item back, a `destroy` a declared judgment: shown with the reason)
        for _, l in ipairs(t.labels) do
            local k = C.nodes[l.node + 1].kind
            if l.lo >= 1 and (k == 'park' or k == 'destroy' or k == 'empty') then r.settled[#r.settled + 1] = { at = at(l.node), why = l.why } end
        end
        R.tokens[ti] = r
    end
    return R
end

--- the report as `flowdump conserve` prints it, `name` standing for the certificate
function M.lines(R, name)
    if R.unreadable then return { ('%s: flowdump: %s'):format(name, R.unreadable) } end
    if #R.refused > 0 then return { ('%s: certificate refused (malformed): [%s]'):format(name, table.concat(R.refused, ', ')) } end
    local sc = {}
    for i, kv in ipairs(R.scope) do sc[i] = kv[1] .. '=' .. kv[2] end
    local out = { ('%s: %d nodes, %d tracked removals; scope [%s]'):format(name, R.nodes, #R.tokens, table.concat(sc, ', ')) }
    for _, r in ipairs(R.tokens) do
        local lossy = r.may_be_empty and (r.verdict == 'loss' or r.verdict == 'may-loss' or r.verdict == 'may-loss+may-duplication')
        out[#out + 1] = ('  %s @ %s: %s%s%s'):format(r.what, r.at, r.verdict, lossy and ' (whenever not empty)' or '',
            r.claim == '' and '' or r.agrees and ' (claim agrees)' or (' — CLAIM ' .. r.claim .. ' DISAGREES'))
        for _, w in ipairs(r.witness) do
            out[#out + 1] = w.path and ('    witness (%s consumed; a path of the graph, feasibility not claimed%s): [%s]'):format(
                w.count == 0 and 'zero' or 'two or more', w.valid and '' or '; INVALID', table.concat(w.path, ', '))
                or ('    (NO witness found for count %d: refused)'):format(w.count)
        end
        if r.unsettled then out[#out + 1] = ('    unsettled effects: [%s]'):format(table.concat(r.unsettled, ', ')) end
        for _, s in ipairs(r.settled) do out[#out + 1] = ('    settled by %s: %s'):format(s.at, s.why) end
    end
    return out
end

return M
