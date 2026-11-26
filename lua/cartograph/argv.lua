-- ARGV FOLD: argument shapes, eager-but-folded. The per-call argv is an
-- array of small tables ({k=,name=,v=,kw=,prefix=}) — measured at 69 MB
-- (server) / 197 MB (v8) resident, ~750k entry tables on v8. But argv is
-- HOT: trace.origins and the framework lints read it at query time, and
-- the df-eager lesson says paging it regresses tracing. So we FOLD, not
-- drop: one GLOBAL columnar store per graph (mutually-exclusive fields
-- collapse to few columns), each call an offset+count slice — the fat
-- entry tables gone, argv stays resident and instant.
--
-- The accessor is DUAL-MODE: it reads the folded columns when a call has
-- been folded (c._av set) and the raw c.argv/c.args tables otherwise. So
-- consumers migrate to the accessor with ZERO behavior change (raw path),
-- and fold() can later drop the raw tables with nothing to crash — the
-- API-first swap, exactly as the topology fold did with the Band.
--
-- a.to (the callback upgrade's resolved target) IS query-read — xlang's
-- find_handler reads it on refresh re-attach — so it's folded too. a.up
-- (the upgrade marker) is resolution/merge-only (audit/relink, all pre-fold)
-- and is dropped. Query-read fields: k, name, v, prefix, kw, to, l, p (the argument's range, M.range).
--
-- ★ POSITION 1 AND THE RECEIVER (CART-0342), measured, not designed in one place: a Lua METHOD call `a:b(x)` is
-- recorded DESUGARED — argv[1] is the receiver (k = 'expr', even when it is a plain name), argv[2..] the written
-- arguments — and it lines up with a `:`-defined function's params, which begin with the implicit `self`. EVERY
-- OTHER form records the SYNTACTIC list, receiver excluded: Lua's `a.b(a, x)` (the receiver is written, so it is
-- argv[1] as an ordinary argument), python's `o.m(x)`, javascript's `o.m(x)` — while python's params begin with
-- `self`. So a consumer aligning argv with params by position must know the language and the form
-- (callrec.method: true for a Lua `:` call), as fabcensus's one-hop pin does; a `.` call to a `:` function shifts
-- every index by one.
-- ⚠ AND WHAT SLOT 1 HOLDS ON A METHOD CALL IS PROVIDER-DEPENDENT (CART-0248): the tree-sitter provider writes the
-- `{ k = 'expr' }` PLACEHOLDER above, while the lua-ls CLI graph writes the receiver's OWN shape there
-- (`{ k = 'local', name = 't', l = 21 }`). Both are kept (the CLI fact is real and the placeholder is cheap: the fold
-- exists because argv was 69 MB on server), so slot 1's POSITION is specified and its CONTENT is not. Read the
-- receiver from `full` (callrec.full), never from argv[1]; a consumer that needs argv[1]'s shape must ask both ways,
-- as the swallowed-type repair does since CART-0241 (it had read the CLI shape and repaired 0 of 1,987 tree-sitter
-- findings).

local M = {}

-- kind enum (the k column); 0 = absent slot
-- ★ `macro` (9) is APPENDED, never inserted: the numbers are stored in the
-- columnar fold, so reordering them would silently reinterpret every persisted
-- graph. A macro argument is neither a literal nor a local — its VALUE may be
-- unknowable (erlang's `?NS_MAM_2` expands in a library that is not in the tree)
-- while its NAME is right there in the syntax, and a named key can be linked,
-- counted and refused where an opaque `expr` can do none of those (CART-0812).
-- `ctor` (10, appended likewise) is a table CONSTRUCTOR — `setmetatable({}, mt)`: a table the argument list makes,
-- fresh, which effects tells from an `expr` that may alias module state (CART-1547).
-- `field` (11) is a Lua index path rooted in a name — `w.order`: `name` = the dotted path from the root, up to
-- a bracket (`S.list.inner`; never `v`, which argv.str reads as a literal) — so a builtin mutating it writes that name's field (CART-1560).
M.K = { lit = 1, concat = 2, ['local'] = 3, func = 4, callable = 5,
    expr = 6, spread = 7, scalar = 8, macro = 9, ctor = 10, field = 11 }
M.KNAME = { [0] = nil, 'lit', 'concat', 'local', 'func', 'callable',
    'expr', 'spread', 'scalar', 'macro', 'ctor', 'field' }

-- ── dual-mode accessor ───────────────────────────────────────────────────
-- number of args on call `c`
function M.n(c)
    if c._av then return c._avn end
    return c.argv and #c.argv or 0
end

-- the i-th argument as a view { k, name, v, prefix, kw } (1-based). From
-- the folded columns (materialized fresh — transient, cheap) or the raw
-- entry table. Fields absent in the fold read nil, matching raw.
function M.at(c, i)
    if c._av then
        if i < 1 or i > c._avn then return nil end -- out of range, like raw
        local col, r = c._av, c._av0 + i
        return { k = M.KNAME[col.k[r] or 0], name = col.name[r], v = col.v[r],
            prefix = col.prefix[r], kw = col.kw[r], to = col.to[r], l = col.l[r], bd = col.bd and col.bd[r],
            ty = col.ty and col.ty[r] }
    end
    return c.argv and c.argv[i]
end

-- the i-th arg's flat STRING value (the old c.args[i]: literal value or '')
function M.str(c, i)
    if c._av then return c._av.v[c._av0 + i] or '' end
    return (c.args and c.args[i]) or ''
end

-- ── an argument's own range (CART-2273) ──────────────────────────────────
-- `p` on an entry is the argument node's range RELATIVE TO ITS CALL'S LINE, packed into one number so a raw entry
-- grows by one scalar and the fold by one column: lines below the call (6 bits), lines spanned (7), start byte
-- column (20), end byte column (20) — 53 bits, exact in a double. An argument further down, longer or wider than that
-- keeps no `p`, and a consumer falls back to the call's own range. Passes that anchor a site at a key read it here,
-- never by scanning the text near the call (a substring there is not the argument, and a resolved key is not text).
local B20, B7 = 2 ^ 20, 2 ^ 7
function M.pack_range(call_line, sr, sc, er, ec)
    local dl, span = sr - call_line, er - sr
    if dl < 0 or dl >= 64 or span < 0 or span >= B7 or sc >= B20 or ec >= B20 then return nil end
    return ((dl * B7 + span) * B20 + sc) * B20 + ec
end

-- the i-th argument's range { start = { line, char }, ['end'] = … } (0-based line, byte column), or nil
function M.range(c, i)
    local p
    if c._av then
        if i < 1 or i > c._avn then return nil end
        p = c._av.p and c._av.p[c._av0 + i]
    else
        p = c.argv and c.argv[i] and c.argv[i].p
    end
    if not p then return nil end
    local ec = p % B20; p = (p - ec) / B20
    local sc = p % B20; p = (p - sc) / B20
    local span = p % B7
    local dl = (p - span) / B7
    local sl = require("cartograph.callrec").line(c) + dl
    return { start = { line = sl, char = sc }, ['end'] = { line = sl + span, char = ec } }
end

-- the i-th argument's own source bytes, cut from `ls` (its file's lines, a source.line_reader result) by M.range;
-- nil when it has no range or the lines do not reach it (CART-2277: a shape is read from the argument, not the line)
function M.text(c, i, ls)
    local r = ls and M.range(c, i)
    if not r then return nil end
    local parts = {}
    for l = r.start.line, r['end'].line do
        local t = ls[l + 1]
        if not t then return nil end
        local from = l == r.start.line and r.start.char + 1 or 1
        local to = l == r['end'].line and r['end'].char or #t
        parts[#parts + 1] = t:sub(from, to)
    end
    return table.concat(parts, '\n')
end

-- ── the fold: raw argv/args tables → one columnar store, tables dropped ──
-- the fields a folded entry can carry (columns). The neutral-schema argv is
-- OPEN — trace/other providers emit richer kinds (param/call/field) with
-- extra fields (i/callee/path/…) the columnar store doesn't model. An entry
-- outside this shape keeps its CALL raw (the accessor's dual mode serves the
-- mix); the fold still collapses the tree-sitter majority (the 197MB win).
local FOLDABLE = { k = true, name = true, v = true, prefix = true,
    kw = true, to = true, l = true, up = true, bound = true, bate = true, bd = true, p = true, ty = true } -- up / bound are read pre-fold (resolution), ignored; bd = the binder (M._binder); ty = the binder's type (spec.arg_type, CART-2322)
local function simple(a)
    if not M.K[a.k] then return false end -- unknown kind (param/call/field/…)
    for f in pairs(a) do if not FOLDABLE[f] then return false end end
    return true
end

function M.fold(data)
    if data._argvcol then return 0 end -- already folded (idempotent)
    local col = { k = {}, name = {}, v = {}, prefix = {}, kw = {}, to = {}, l = {}, bd = {}, p = {}, ty = {} }
    local n = 0
    for _, c in ipairs(data.calls or {}) do
        if c.argv and not c._av then
            local foldable = true
            for _, a in ipairs(c.argv) do
                if not simple(a) then foldable = false; break end
            end
            if foldable then
                local base = n
                for i, a in ipairs(c.argv) do
                    n = n + 1
                    col.k[n] = M.K[a.k]
                    col.name[n] = a.name
                    col.v[n] = a.v or (c.args and c.args[i] ~= '' and c.args[i]) or nil
                    col.prefix[n] = a.prefix
                    col.kw[n] = a.kw
                    col.to[n] = a.to
                    col.l[n] = a.l
                    col.bd[n] = a.bd
                    col.p[n] = a.p
                    col.ty[n] = a.ty
                end
                c._av, c._av0, c._avn = col, base, #c.argv
                c.argv, c.args = nil, nil -- the fat tables, gone
            end
        end
    end
    data._argvcol = col
    return n
end

-- resident byte estimate of the folded store (5 columns, mixed scalar/ref)
function M.bytes(data)
    local col = data._argvcol
    if not col then return 0 end
    return #col.k * (1 + 8 * 8) -- k byte + 8 ref slots (name/v/prefix/kw/to/l/bd/p)
end

return M
