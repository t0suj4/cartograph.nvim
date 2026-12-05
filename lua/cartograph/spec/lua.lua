-- The LUA language spec + its base helpers, extracted via the move-set flow
-- ([[cartograph-spec-layering]]). Contains the scope harvesters + LUA_LEXICAL_SCOPES
-- (scope-model step 3), lua_is_write, LUA_GUARDS, and the three per-root
-- ECOSYSTEM detectors (factorio_mods / nvim_lua_root / toc_scope) that were
-- deliberately embedded inline beside the spec — they are lua-import-resolution
-- helpers, not composable packs, so they travel with the spec. The guard
-- substrate (chain_eq/optext_is/unparen) and node_text/inext are the shared
-- deps, required from spec/tsutil.lua. NOOP is a trivial engine idiom, copied
-- local. RB_ASSOC/ruby_rails_synth are the RAILS pack and stay in the engine.
-- Pure motion; behaviour-identical.

-- @langs lua — a spec IS one grammar's mapping, so every node type here is
-- lua's by construction.

local tsutil = require 'cartograph.spec.tsutil'
local node_text = tsutil.node_text
local inext = tsutil.inext
local chain_eq = tsutil.chain_eq
local optext_is = tsutil.optext_is
local unparen = tsutil.unparen

-- the identifier query behind escape_names (CART-0230), parsed once per session
local ESCQ

-- BINDING MODIFIERS (CART-0234), declared ONCE: `binding_modifiers` below hands
-- this to the three collectors (mentions / expr / flow), and escape_names reads
-- the same table so the two expressions of the escape rule cannot disagree about
-- `local x <const>` (they did: the query saw a mention of a symbol named `const`).
local LUA_MODS = { attribute = true }

-- shared empty iterator: the `... or function () end` fallback used to avoid
-- allocating a fresh closure on every nil-children branch in hot loops
local function NOOP() end

local function lua_locals(node, src, out) -- chunk/block statement locals
    for _, stmt in inext, node, -1 do
        local t = stmt:type()
        if t == 'variable_declaration' then
            -- `local a, b = 1, 2` wraps an assignment_statement; a bare
            -- `local a` holds the variable_list directly
            -- (a binder carries its statement's BYTES, ab/abe: a use inside `local x = x or {}` reads the OUTER x; and
            -- `byname` when it is no value of its own — a bare `local f` is the forward declaration of a later
            -- `function f`, a same-name field alias `local cmd = H.cmd` is the member of that name: the call resolves
            -- by name, CART-1651)
            local row = select(1, stmt:range())
            local ab, abe = select(3, stmt:start()), select(3, stmt:end_())
            for _, a in inext, stmt, -1 do
                local vl = a:type() == 'variable_list' and a or nil
                local vals = {}
                if not vl and a:type() == 'assignment_statement' then
                    for _, c in inext, a, -1 do
                        if c:type() == 'variable_list' then vl = c
                        elseif c:type() == 'expression_list' then
                            for _, e in inext, c, -1 do if e:named() then vals[#vals + 1] = e end end
                        end
                    end
                end
                local i = 0
                for _, v in (vl and inext or NOOP), vl, -1 do
                    if v:type() == 'identifier' then
                        i = i + 1
                        local name, e = node_text(v, src), vals[i]
                        -- (`alias`: the same-name FIELD alias — its member is found by the field's NAME, a guess the
                        -- resolver hedges, CART-1715)
                        local alias = (e and e:type() == 'dot_index_expression'
                            and e:named_child(1) and node_text(e:named_child(1), src) == name) or nil
                        local byname = a:type() == 'variable_list' or alias
                        out[name] = { row = row, ab = ab, abe = abe, byname = byname, alias = alias }
                    end
                end
            end
        elseif t == 'function_declaration' then
            local islocal = false
            for _, c in inext, stmt, -1 do
                if c:type() == 'local' then islocal = true break end
            end
            if islocal then
                local nm = stmt:field('name')[1]
                if nm and nm:type() == 'identifier' then
                    out[node_text(nm, src)] = { row = select(1, stmt:range()) }
                end
            end
        end
    end
end
local function lua_params(node, src, out)
    local ps = node:field('parameters')[1]
    for _, c in (ps and inext or NOOP), ps, -1 do
        if c:type() == 'identifier' then out[node_text(c, src)] = {} end
    end
end
local function lua_forvars(node, src, out)
    local row = select(1, node:range())
    for _, cl in inext, node, -1 do
        local t = cl:type()
        if t == 'for_numeric_clause' then
            local v = cl:named_child(0) -- ONLY the loop var; bounds are exprs
            if v and v:type() == 'identifier' then
                out[node_text(v, src)] = { row = row }
            end
        elseif t == 'for_generic_clause' then
            for _, c in inext, cl, -1 do
                if c:type() == 'variable_list' then -- the vars, not the iterator
                    for _, v in inext, c, -1 do
                        if v:type() == 'identifier' then
                            out[node_text(v, src)] = { row = row }
                        end
                    end
                end
            end
        end
    end
end
local LUA_LEXICAL_SCOPES = {
    chunk                = { kind = 'module', harvest = lua_locals },
    block                = { kind = 'local', harvest = lua_locals },
    function_declaration = { kind = 'param', harvest = lua_params },
    function_definition  = { kind = 'param', harvest = lua_params },
    for_statement        = { kind = 'local', harvest = lua_forvars },
}

-- WRITE-position classifier (the write axis, rung 1: syntactic). A mention is a
-- WRITE when it sits anywhere on an assignment-target chain. Called from the
-- engine's collect_mentions only when the parent type is in spec.write_gate.
local function lua_is_write(c, n)
    local cur, p = c, n
    while true do
        local pt = p:type()
        if pt == 'dot_index_expression' then
            -- both base and field ride the write path
        elseif pt == 'bracket_index_expression' then
            if p:named_child(0) ~= cur then return false end -- key = a read
        else
            break
        end
        cur = p
        p = tsutil.parent(p)
        if not p then return false end
    end
    if p:type() ~= 'variable_list' then return false end
    local asg = tsutil.parent(p)
    if not asg or asg:type() ~= 'assignment_statement' then return false end
    local wrap = tsutil.parent(asg) -- `local x = v` BINDS a name, writes nothing
    return not (wrap and wrap:type() == 'variable_declaration')
end

-- the Lua builtins whose (first) result is a STRING: a receiver `f(…):m()` with f among them is a string (string_receiver)
local STRING_RETURNS = {
    tostring = true, ['table.concat'] = true, ['string.format'] = true, ['string.rep'] = true, ['string.sub'] = true,
    ['string.gsub'] = true, ['string.lower'] = true, ['string.upper'] = true, ['string.reverse'] = true,
    ['string.char'] = true,
}

--- Which file-local name this file binds as its MODULE TABLE, from its own lines.
--- Deliberately STRICT: a trailing `return X` AND a bare `local X = {}` must both be
--- present. A file that builds its export some other way (`return { helper = helper }`,
--- a table literal with fields, a setmetatable) gets nil, and every caller treats nil as
--- "do not write" — the strictness fails toward doing nothing.
--- Shared by module_table (the write side, CART-0542) and alt_keys (the read side,
--- CART-0612) so the two cannot drift: an export is an export by ONE definition.
-- the methods whose result is a string when their receiver is one (`s:sub(1)`; `s:match(p)` may be nil, which can only
-- raise — it never reaches a project function)
local STRING_METHODS = { sub = true, gsub = true, format = true, lower = true, upper = true, rep = true,
    reverse = true, match = true }

-- the string library's members: the only methods a string receiver has — DERIVED from the distilled `luajit` profile
-- (tools/luadistill.lua introspects `string` in the interpreter that runs the code), not listed; the 5.1 set if the
-- profile is missing
local STRING_LIB = (function ()
    local ok, P = pcall(function () return require('cartograph.spec.profile').load('luajit') end)
    local m = ok and P and P.types and P.types.string and P.types.string.members
    if type(m) == 'table' and next(m) then
        local out = {}
        for k in pairs(m) do out[k] = true end
        return out
    end
    return { byte = true, char = true, dump = true, find = true, format = true, gmatch = true, gsub = true,
        len = true, lower = true, match = true, rep = true, reverse = true, sub = true, upper = true }
end)()

local stringish -- forward: an identifier is typed by the expressions assigned to it
local STRING_CACHE = { src = nil, seen = {} } -- the last file's verdicts, keyed by declaration node id

-- ★ A LOCAL THAT IS ONLY EVER A STRING (CART-1150). The receiver `s` of `s:gsub(…)` is typed when its nearest
-- declaration AND every assignment to that name anywhere in the declaring scope are string expressions — a
-- flow-INSENSITIVE superset of the reaching definitions, so it can only be more conservative than they are (a
-- shadowing `local s` in a nested block counts against it too). Parameters and loop variables are never typed here:
-- what a caller passes is a claim about the whole program (CART-1150's next step, gated on the caller set).
local function assigned(vl, el, name, src)
    -- the expression a `name` in variable list `vl` receives from expression list `el` (by position), or false
    local i = 0
    for _, v in tsutil.inamed, vl, -1 do
        i = i + 1
        if v:type() == 'identifier' and node_text(v, src) == name then
            local ei, e = 0, nil
            for _, x in tsutil.inamed, el, -1 do
                ei = ei + 1; if ei == i then e = x end
            end
            return e or false
        end
    end
    return nil
end
-- every assignment and declaration in a scope, by the names they bind, read ONCE per scope: the per-declaration rescan
-- of the whole declaring scope was quadratic in a big function body (measured CART-1621). name -> { { statement id,
-- the value it assigns | false (none: a bare `local s`, a short list) } }. (It also fixed a pessimism: ANY bare
-- `local x` in the scope, of any name, had failed every typing there — only one of THIS name does)
local function scope_assigns(p, src, seen)
    seen.amaps = seen.amaps or {}
    local m = seen.amaps[p:id()]
    if m then return m end
    m = {}
    local function put(nm, sid, e)
        local l = m[nm]
        if not l then l = {}; m[nm] = l end
        l[#l + 1] = { sid, e or false }
    end
    local function record(vl, el, sid)
        local exprs, k = {}, 0
        for _, x in tsutil.inext, el or vl, -1 do if el and x:named() then k = k + 1; exprs[k] = x end end
        local i = 0
        for _, v in tsutil.inamed, vl, -1 do
            i = i + 1
            if v:type() == 'identifier' then put(node_text(v, src), sid, exprs[i]) end
        end
    end
    local function walk(x)
        local t = x:type()
        if t == 'assignment_statement' and x:parent():type() ~= 'variable_declaration' then
            record(x:named_child(0), x:named_child(1), x:id())
        elseif t == 'variable_declaration' then
            local a2 = x:named_child(0)
            if a2 and a2:type() == 'assignment_statement' then record(a2:named_child(0), a2:named_child(1), x:id())
            elseif a2 and a2:type() == 'identifier' then put(node_text(a2, src), x:id(), nil)
            elseif a2 then record(a2, nil, x:id()) end
        end
        for _, y in tsutil.inext, x, -1 do walk(y) end
    end
    walk(p)
    seen.amaps[p:id()] = m
    return m
end
local function local_all(id, src, depth, seen, pred, tag)
    local name = node_text(id, src)
    local n = id
    while n do
        local p = n:parent()
        if not p then return false end
        local t = p:type()
        if t == 'function_declaration' or t == 'function_definition' or t == 'for_generic_clause'
            or t == 'for_numeric_clause' then
            -- a parameter or a loop variable of this name shadows anything further out: not typed here
            for _, c in tsutil.inext, p, -1 do
                if c:type() == 'parameters' or c:type() == 'variable_list' then
                    for _, v in tsutil.inext, c, -1 do
                        if v:named() and node_text(v, src) == name then return false end
                    end
                end
            end
        end
        -- the declarations among p's children, indexed ONCE per block by the names they bind (the linear rescan of
        -- every preceding statement made a big top-level chunk quadratic); the nearest one BEFORE n is the binding
        local idx = seen.decls and seen.decls[p:id()]
        if not idx then
            idx = {}
            for _, c in tsutil.inext, p, -1 do
                if c:type() == 'variable_declaration' then
                    local a = c:named_child(0)
                    local vl = a and (a:type() == 'assignment_statement' and a:named_child(0) or a)
                    for v in (vl and vl:type() == 'variable_list' and vl:iter_children() or function () end) do
                        if v:named() and v:type() == 'identifier' then
                            local nm = node_text(v, src)
                            idx[nm] = idx[nm] or {}
                            table.insert(idx[nm], c)
                        end
                    end
                    if vl and vl:type() == 'identifier' then
                        local nm = node_text(vl, src)
                        idx[nm] = idx[nm] or {}
                        table.insert(idx[nm], c)
                    end
                end
            end
            seen.decls = seen.decls or {}
            seen.decls[p:id()] = idx
        end
        -- BYTE offsets: a row compares two statements on one line as equal (`local s = …; s:gsub()`)
        local nbyte = select(3, n:start())
        local nearest
        for _, c in ipairs(idx[name] or {}) do
            if select(3, c:end_()) <= nbyte and c:id() ~= n:id() then nearest = c end
        end
        for _, c in ipairs(nearest and { nearest } or {}) do
            if c:type() == 'variable_declaration' then
                local a = c:named_child(0)
                if a and a:type() == 'assignment_statement' then
                    local e = assigned(a:named_child(0), a:named_child(1), name, src)
                    if e == false then return false end
                    if e then
                        -- the declaration; now every assignment to the name in the declaring scope
                        local key = tag .. ':' .. c:id()
                        if seen[key] ~= nil then return seen[key] end
                        seen[key] = false -- a cycle (s = s .. x) is decided by the other expressions
                        if not pred(e, src, depth + 1, seen) then return false end
                        local ok = true
                        local cid = c:id()
                        for _, r in ipairs(scope_assigns(p, src, seen)[name] or {}) do
                            if r[1] ~= cid and (r[2] == false or not pred(r[2], src, depth + 1, seen)) then ok = false; break end
                        end
                        seen[key] = ok
                        return ok
                    end
                elseif a and node_text(a, src):match('^%s*' .. name:gsub('%p', '%%%0') .. '%s*$') then
                    return false -- `local s` with no value: nil until assigned
                end
            end
        end
        n = p
    end
    return false
end

-- ★ A MODULE VALUE THROUGH A LOADER (CART-1406): `local A = require('cartograph.algebra').load(); A.eq(x, y)` — the
-- receiver's value is what `load` RETURNS, and load returns `require('cartograph.algebra.core')`'s module through a
-- `pcall(require, …)` local and an upvalue cache. LV.value classifies an expression where its value is a module:
--   { mod = 'name' }  a `require 'name'` (the global require, unshadowed), or a local only ever bound to one — its
--                     nearest declaration and every assignment in the declaring scope, `pcall(require, 'name')`'s second
--                     result included (a flow-insensitive superset of the reaching definitions, as `stringish`'s)
--   { call = node }   the result of a call to an in-tree function: the CALLEE expression (the call record's `at`), so
--                     the resolver can ask what that function returns
--   LV.NIL            nil (a bare `local x`, `return nil, err`): skipped — a member call on nil raises, and a caller
--                     that tests the result before use takes the other value
--   nil               anything else, or values that disagree: no claim
-- `assert(e)` is e (the global assert, unshadowed). Depth-bounded, cycle-guarded per binding.
local LV = { NIL = {} }
-- (one pass per SOURCE, by a query — the scan runs in C: the names the file BINDS anywhere (a local, a parameter, a loop
-- variable, a local function) and, per name, every statement that binds it in source order: { statement, 'fn' for a
-- `function name()` | false })
LV.FQ_SRC = [[
    (variable_declaration (variable_list (identifier) @n)) @s
    (variable_declaration (assignment_statement (variable_list (identifier) @n))) @s
    (assignment_statement (variable_list (identifier) @a)) @as
    (parameters (identifier) @n)
    (for_generic_clause (variable_list (identifier) @n))
    (for_numeric_clause name: (identifier) @n)
    (function_declaration "local" name: (identifier) @n)
    (function_declaration name: (identifier) @fn) @f
    (return_statement) @ret
]]
function LV.file(n, src)
    if LV.src == src and LV.F then return LV.F end
    LV.src = src
    local r = n
    while tsutil.parent(r) do r = tsutil.parent(r) end
    LV.FQ = LV.FQ or vim.treesitter.query.parse('lua', LV.FQ_SRC)
    local binds, stmts, rets = {}, {}, {}
    local function put(nm, st, fn)
        local l = stmts[nm]; if not l then l = {}; stmts[nm] = l end
        l[#l + 1] = { st, fn }
    end
    for _, match in LV.FQ:iter_matches(r, src, 0, -1, { all = true }) do
        local nm, st, fn
        for id, nodes in pairs(match) do
            local cap = LV.FQ.captures[id]
            local x = nodes[#nodes]
            if cap == 'n' then binds[node_text(x, src)] = true; nm = nm or node_text(x, src)
            elseif cap == 'a' or cap == 'fn' then nm = node_text(x, src); fn = cap == 'fn' and 'fn' or false
            elseif cap == 's' or cap == 'as' or cap == 'f' then st = x
            elseif cap == 'ret' then
                -- (a return, grouped by its nearest enclosing function: LV.returns)
                local q = tsutil.parent(x)
                while q and q:type() ~= 'function_definition' and q:type() ~= 'function_declaration' do q = tsutil.parent(q) end
                if q then local l = rets[q:id()]; if not l then l = {}; rets[q:id()] = l end; l[#l + 1] = x end
            end
        end
        if st and nm then put(nm, st, fn or false) end
    end
    for _, l in pairs(stmts) do table.sort(l, function (a, b) return select(3, a[1]:start()) < select(3, b[1]:start()) end) end
    LV.F = { binds = binds, stmts = stmts, rets = rets }
    return LV.F
end
function LV.shadowed(name, n, src)
    -- (the extractor's scope model, where the hook was handed one: lexical and memoized — no file scan for a builtin)
    if LV.sm then return LV.sm.binder(name, n) ~= nil end
    return LV.file(n, src).binds[name] or false
end
function LV.same(a, b)
    if a == LV.NIL or b == LV.NIL then return a == b end
    if a.mod then return b.mod == a.mod end
    return b.call ~= nil and a.call:id() == b.call:id()
end
function LV.combine(vals)
    local out
    for _, v in ipairs(vals) do
        if v == nil then return nil end
        if v ~= LV.NIL then
            if out and not LV.same(out, v) then return nil end
            out = out or v
        end
    end
    return out or LV.NIL
end
-- (the string a `require` call names, or nil)
function LV.reqlit(call, src)
    local nm = call:field('name')[1]
    if not (nm and nm:type() == 'identifier' and node_text(nm, src) == 'require') then return nil end
    if LV.shadowed('require', call, src) then return nil end
    local args = call:field('arguments')[1]
    local a = args and (args:type() == 'string' and args or (args:named_child_count() == 1 and args:named_child(0)))
    if not (a and a:type() == 'string') then return nil end
    local t = node_text(a, src)
    return t:match('^"([^"]*)"$') or t:match("^'([^']*)'$")
end
-- (the value a name in variable list `vl` receives from expression list `el`, by position; a position past a CALL at
-- the end is that call's extra result — `pcall(require, 'x')`'s second is the module; LV.NIL when nothing is assigned)
function LV.slot(vl, el, name, src, depth, seen)
    local i, at = 0, nil
    for _, v in tsutil.inamed, vl, -1 do
        i = i + 1
        if v:type() == 'identifier' and node_text(v, src) == name then at = i; break end
    end
    if not at then return nil end
    local exprs = {}
    if el then for _, x in tsutil.inamed, el, -1 do exprs[#exprs + 1] = x end end
    if at <= #exprs then return LV.value(exprs[at], src, depth, seen) end
    local last = exprs[#exprs]
    if last and last:type() == 'function_call' then
        local nm = last:field('name')[1]
        local args = last:field('arguments')[1]
        if at - #exprs + 1 == 2 and nm and nm:type() == 'identifier' and node_text(nm, src) == 'pcall'
            and not LV.shadowed('pcall', last, src) and args and args:named_child_count() == 2 then
            local f, a = args:named_child(0), args:named_child(1)
            if f:type() == 'identifier' and node_text(f, src) == 'require' and not LV.shadowed('require', last, src)
                and a:type() == 'string' then
                local t = node_text(a, src)
                local lit = t:match('^"([^"]*)"$') or t:match("^'([^']*)'$")
                if lit then return { mod = lit } end
            end
        end
        return nil
    end
    return LV.NIL
end
-- (every value a local name holds: its nearest declaration and every assignment to it in the declaring scope; nil when
-- the name is a parameter, a loop variable, a global, or any binding is not classifiable)
function LV.local_value(id, src, depth, seen)
    local name = node_text(id, src)
    -- (a global, or a parameter, holds no value this file proves: answered by the scope model before any scan)
    if LV.sm then
        local b = LV.sm.binder(name, id)
        if not b or b.kind == 'param' then return nil end
    elseif not LV.shadowed(name, id, src) then return nil end
    local n = id
    while n do
        local p = tsutil.parent(n)
        if not p then return nil end
        local t = p:type()
        if t == 'function_declaration' or t == 'function_definition' or t == 'for_generic_clause' or t == 'for_numeric_clause' then
            for _, c in tsutil.inext, p, -1 do
                if c:type() == 'parameters' or c:type() == 'variable_list' then
                    for _, v in tsutil.inext, c, -1 do if v:named() and node_text(v, src) == name then return nil end end
                end
            end
        end
        local nbyte = select(3, n:start())
        -- (p's direct declarations, by the names they bind, indexed ONCE per scope node per source: { statement, is a
        -- function declaration } in order — the per-call scan of every statement of a big chunk was the cost)
        if LV.dsrc ~= src then LV.dsrc, LV.didx = src, {} end
        local idx = LV.didx[p:id()]
        if not idx then
            idx = {}
            for _, c in tsutil.inext, p, -1 do
                local function put(nm, fn) local l = idx[nm]; if not l then l = {}; idx[nm] = l end; l[#l + 1] = { c, fn } end
                if c:type() == 'variable_declaration' then
                    local a = c:named_child(0)
                    local vl = a and (a:type() == 'assignment_statement' and a:named_child(0) or a)
                    if vl then
                        if vl:type() == 'identifier' then put(node_text(vl, src), false) end
                        if vl:type() == 'variable_list' then
                            for _, v in tsutil.inamed, vl, -1 do if v:type() == 'identifier' then put(node_text(v, src), false) end end
                        end
                    end
                elseif c:type() == 'function_declaration' then
                    local nm = c:field('name')[1]
                    if nm and nm:type() == 'identifier' then put(node_text(nm, src), true) end
                end
            end
            LV.didx[p:id()] = idx
        end
        local nearest
        for _, e in ipairs(idx[name] or {}) do
            if select(3, e[1]:end_()) <= nbyte then
                if e[2] then return nil end -- (a function declaration of this name: a function, no module)
                nearest = e[1]
            end
        end
        if nearest then
            local key = 'lv:' .. nearest:id() .. ':' .. name
            if seen[key] ~= nil then return seen[key] or nil end
            -- (memo per SOURCE: a file-level `M` is the receiver of most of a file's calls, and its declaring scope is the
            -- whole file — walked once, not once per call. A value a query's cycle guard cut is conservative: cached)
            if LV.msrc ~= src then LV.msrc, LV.mval = src, {} end
            local mv = LV.mval[key]
            if mv ~= nil then return mv or nil end
            seen[key] = false -- (a cycle — `x = y; y = x` — decides nothing)
            -- (an unclassifiable binding is `bad`: appending a nil would append nothing and drop it)
            local vals, bad = {}, false
            local function push(v) if v == nil then bad = true else vals[#vals + 1] = v end end
            local function bind(stmt)
                local a = stmt:named_child(0)
                if stmt:type() == 'variable_declaration' then
                    if a and a:type() == 'assignment_statement' then
                        push(LV.slot(a:named_child(0), a:named_child(1), name, src, depth + 1, seen))
                    elseif a then
                        local vl = a:type() == 'variable_list' and a or nil
                        if vl or (a:type() == 'identifier' and node_text(a, src) == name) then
                            push(vl and LV.slot(vl, nil, name, src, depth + 1, seen) or LV.NIL)
                        end
                    end
                else
                    push(LV.slot(stmt:named_child(0), stmt:named_child(1), name, src, depth + 1, seen))
                end
            end
            -- (every statement in p's subtree that binds the name, from the file's index: those inside p's bytes, from the
            -- nearest declaration on)
            local nstart = select(3, nearest:start())
            local pend = select(3, p:end_())
            for _, e in ipairs(LV.file(p, src).stmts[name] or {}) do
                local st = e[1]
                local sb = select(3, st:start())
                if sb >= nstart and sb < pend then
                    if e[2] == 'fn' then bad = true else bind(st) end
                end
            end
            local v = not bad and LV.combine(vals) or nil
            seen[key] = v or false
            LV.mval[key] = v or false
            return v
        end
        n = p
    end
    return nil
end
function LV.value(e, src, depth, seen)
    if not e or depth > 12 then return nil end
    local t = e:type()
    if t == 'parenthesized_expression' then return LV.value(e:named_child(0), src, depth + 1, seen) end
    if t == 'nil' then return LV.NIL end
    if t == 'identifier' then return LV.local_value(e, src, depth + 1, seen) end
    if t == 'function_call' then
        local lit = LV.reqlit(e, src)
        if lit then return { mod = lit } end
        local nm = e:field('name')[1]
        if nm and nm:type() == 'identifier' and node_text(nm, src) == 'assert' and not LV.shadowed('assert', e, src) then
            local args = e:field('arguments')[1]
            return LV.value(args and args:named_child(0), src, depth + 1, seen)
        end
        if nm and (nm:type() == 'identifier' or nm:type() == 'dot_index_expression' or nm:type() == 'method_index_expression') then
            return { call = nm }
        end
    end
    return nil
end
-- (the function's RETURNED value where it is a module, over every return statement of its own body — nested functions
-- excluded; nil when any return is unclassifiable or two disagree)
function LV.returns(fn, src)
    local body = fn:field('body')[1]
    if not body then return nil end
    -- (every return statement of the FILE, from the file's one query pass (LV.file), grouped by its nearest enclosing
    -- function: a query per function body cost a cursor each and rescanned nested functions' returns)
    local vals, seen = {}, {}
    for _, x in ipairs(LV.file(fn, src).rets[fn:id()] or {}) do
        do
            local el = x:named_child(0)
            local e = el and (el:type() == 'expression_list' and el:named_child(0) or el)
            local v
            if e then v = LV.value(e, src, 0, seen) else v = LV.NIL end
            if v == nil then return nil end
            vals[#vals + 1] = v
        end
    end
    if #vals == 0 then return nil end
    local v = LV.combine(vals)
    return v ~= LV.NIL and v or nil
end

-- (the statements that bind `name` in the file — a declaration's inner assignment_statement is the same statement)
function LV.binds(n, src, name)
    local out = {}
    for _, e in ipairs(LV.file(n, src).stmts[name] or {}) do
        local st = e[1]
        local p = st:type() == 'assignment_statement' and tsutil.parent(st)
        if not (p and p:type() == 'variable_declaration') then out[#out + 1] = st end
    end
    return out
end
-- ★ A CALL ARGUMENT'S MODULE (CART-2158): what an identifier argument holds where that is a module — LV.value's
-- { mod } / { call }; the file's OWN module table (`apply_to(M, …)` in core.lua: a file-level local the chunk returns
-- and never rebinds) as { own = true }; or a PARAMETER of the call's nearest enclosing function as { param = index },
-- for the resolver to substitute at that function's callers
function LV.arg_module(a, src)
    if a:type() ~= 'identifier' then return nil end
    local name = node_text(a, src)
    local b, top, sn = nil, nil, nil
    if LV.sm then b, top, sn = LV.sm.binder(name, a) end
    if not b then return nil end
    if b.kind == 'param' then
        -- (the function that declares it — the nearest enclosing one whose parameters name it; a closure inside reads the
        -- same binding: substituted at THAT function's callers, where the function never rebinds it)
        local fn = a
        while true do
            repeat fn = tsutil.parent(fn) until not fn or fn:type() == 'function_declaration' or fn:type() == 'function_definition'
            if not fn then return nil end
            local ps = fn:field('parameters')[1]
            local i = 0
            for _, x in tsutil.inamed, ps or fn, -1 do
                if not ps then break end
                i = i + 1
                if x:type() == 'identifier' and node_text(x, src) == name then
                    local fb, fe = select(3, fn:start()), select(3, fn:end_())
                    for _, st in ipairs(LV.binds(fn, src, name)) do
                        local sb = select(3, st:start())
                        if sb >= fb and sb < fe then return nil end
                    end
                    local fnm = fn:field('name')[1]
                    if fnm and fnm:type() == 'method_index_expression' then i = i + 1 end -- (after the implicit self)
                    return { param = i, owner = (fn:start()) }
                end
            end
        end
    end
    if top then
        local root = a
        while tsutil.parent(root) do root = tsutil.parent(root) end
        local last
        for _, c in tsutil.inamed, root, -1 do last = c end
        local e = last and last:type() == 'return_statement' and last:named_child(0)
        e = e and e:type() == 'expression_list' and e:named_child_count() == 1 and e:named_child(0) or e
        if e and e:type() == 'identifier' and node_text(e, src) == name and #LV.binds(a, src, name) == 1 then
            return { own = true }
        end
    end
    local v = LV.value(a, src, 0, {})
    return v ~= LV.NIL and v or nil
end
-- ★ A BASIS TABLE (CART-2158): a function that binds a FILE-LEVEL local B to a fresh table (`{}`, `setmetatable({}, mt)`)
-- and fills it from its parameter P over a constant list of names — `for _, k in ipairs(L) do rawset(B, k, P[k]) end`
-- or `B[k] = P[k]` — makes `B.x` P's x for x in L (algebra/derive.lua's apply_to). Claimed only where every other use
-- of B is a member READ (`B.x`, `B.x(…)`, `B:x(…)`) and its declaration; L a file-level local bound once to a table of
-- string literals, used only as `ipairs(L)`; P not rebound in the function. -> { var, node (B in the binding), param,
-- keys } | nil
function LV.basis(fn, src)
    if not LV.sm then return nil end
    local body = fn:field('body')[1]
    local ps = fn:field('parameters')[1]
    local fnm = fn:field('name')[1]
    if not (body and ps) or (fnm and fnm:type() == 'method_index_expression') then return nil end
    local function top_local(name, at)
        local b, top = LV.sm.binder(name, at)
        return b and top and b.kind ~= 'param' and b or nil
    end
    local function call_of(n, fname)
        if n:type() ~= 'function_call' then return nil end
        local nm = n:field('name')[1]
        if not (nm and nm:type() == 'identifier' and node_text(nm, src) == fname) or LV.shadowed(fname, n, src) then return nil end
        local args = n:field('arguments')[1]
        local out = {}
        if args then for _, x in tsutil.inamed, args, -1 do out[#out + 1] = x end end
        return out
    end
    local function empty_ctor(n) return n and n:type() == 'table_constructor' and n:named_child_count() == 0 end
    local function idx_of(n, tname, kname) -- `tname[kname]`
        if not (n and n:type() == 'bracket_index_expression') then return false end
        local t, k = n:field('table')[1], n:field('field')[1]
        return t and k and t:type() == 'identifier' and k:type() == 'identifier' and node_text(t, src) == tname and node_text(k, src) == kname
    end
    local var, vnode, bind
    local loop
    for _, st in tsutil.inamed, body, -1 do
        local t = st:type()
        if t == 'assignment_statement' and not var then
            local vl, el = st:named_child(0), st:named_child(1)
            local v = vl and vl:named_child_count() == 1 and vl:named_child(0)
            local e = el and el:named_child_count() == 1 and el:named_child(0)
            if v and e and v:type() == 'identifier' then
                local sa = call_of(e, 'setmetatable')
                if empty_ctor(e) or (sa and #sa == 2 and empty_ctor(sa[1])) then
                    local b = top_local(node_text(v, src), v)
                    if b then var, vnode, bind = node_text(v, src), v, b end
                end
            end
        elseif t == 'for_statement' and var and not loop then
            local cl = st:named_child(0)
            local vl, el = cl and cl:type() == 'for_generic_clause' and cl:named_child(0), cl and cl:named_child(1)
            local itc = el and el:named_child_count() == 1 and el:named_child(0)
            local ia = itc and call_of(itc, 'ipairs')
            local kv = vl and vl:named_child_count() == 2 and vl:named_child(1)
            local blk = st:field('body')[1]
            local one, nst = nil, 0
            if blk then for _, x in tsutil.inamed, blk, -1 do if x:type() ~= 'comment' then nst = nst + 1; one = x end end end
            if nst ~= 1 then one = nil end
            if ia and #ia == 1 and ia[1]:type() == 'identifier' and kv and one then
                local k = node_text(kv, src)
                local P, ok
                local ra = call_of(one, 'rawset')
                if ra and #ra == 3 and ra[1]:type() == 'identifier' and node_text(ra[1], src) == var
                    and ra[2]:type() == 'identifier' and node_text(ra[2], src) == k and ra[3]:type() == 'bracket_index_expression' then
                    P = ra[3]:field('table')[1]; ok = idx_of(ra[3], P and node_text(P, src) or '', k)
                elseif one:type() == 'assignment_statement' then
                    local l, r = one:named_child(0), one:named_child(1)
                    l = l and l:named_child_count() == 1 and l:named_child(0)
                    r = r and r:named_child_count() == 1 and r:named_child(0)
                    if idx_of(l, var, k) and r and r:type() == 'bracket_index_expression' then
                        P = r:field('table')[1]; ok = idx_of(r, P and node_text(P, src) or '', k)
                    end
                end
                if ok then loop = { L = ia[1], P = node_text(P, src), st = st } end
            end
        end
    end
    if not loop then return nil end
    -- (P: a parameter of this function, never rebound in it)
    local pi
    local i = 0
    for _, x in tsutil.inamed, ps, -1 do
        i = i + 1
        if x:type() == 'identifier' and node_text(x, src) == loop.P then pi = i end
    end
    if not pi then return nil end
    local fb, fe = select(3, fn:start()), select(3, fn:end_())
    for _, e in ipairs(LV.file(fn, src).stmts[loop.P] or {}) do
        local sb = select(3, e[1]:start())
        if sb >= fb and sb < fe then return nil end
    end
    -- (L: a file-level local bound once, to string literals)
    local lname = node_text(loop.L, src)
    local lb = top_local(lname, loop.L)
    local lst = LV.binds(fn, src, lname)
    if not lb or #lst ~= 1 or lst[1]:type() ~= 'variable_declaration' then return nil end
    local la = lst[1]:named_child(0)
    local lel = la and la:type() == 'assignment_statement' and la:named_child(1)
    local ctor = lel and lel:named_child_count() == 1 and lel:named_child(0)
    if not (ctor and ctor:type() == 'table_constructor') then return nil end
    local keys, seenk = {}, {}
    for _, f in tsutil.inamed, ctor, -1 do
        if f:type() ~= 'comment' then
            local v = f:type() == 'field' and f:named_child_count() == 1 and f:named_child(0)
            local s = v and v:type() == 'string' and node_text(v, src)
            s = s and (s:match('^"([%w_]+)"$') or s:match("^'([%w_]+)'$"))
            if not s then return nil end
            if not seenk[s] then seenk[s] = true; keys[#keys + 1] = s end
        end
    end
    -- (every use of B and of L through those binders: B a member read, its binding, the loop's; L only `ipairs(L)`)
    local root = fn
    while tsutil.parent(root) do root = tsutil.parent(root) end
    local okall = true
    local function walk(n)
        if not okall then return end
        if n:type() == 'identifier' then
            local nm = node_text(n, src)
            if nm == var or nm == lname then
                local b = LV.sm.binder(nm, n, true)
                if b == (nm == var and bind or lb) then
                    local p = tsutil.parent(n)
                    local pt = p and p:type()
                    if nm == lname then
                        local g = p and tsutil.parent(p)
                        local isdecl = p and pt == 'variable_list' and g and g:type() == 'assignment_statement' and tsutil.parent(g) and tsutil.parent(g):type() == 'variable_declaration'
                        if not (isdecl or (pt == 'arguments' and g and call_of(g, 'ipairs'))) then okall = false end
                    elseif n:id() ~= vnode:id() then
                        local nb = select(3, n:start())
                        local inloop = nb >= select(3, loop.st:start()) and nb < select(3, loop.st:end_())
                            and (pt == 'arguments' or pt == 'bracket_index_expression')
                        local isdecl = pt == 'variable_list' and p and tsutil.parent(p) and tsutil.parent(p):type() == 'variable_declaration'
                            or pt == 'variable_declaration'
                        local read = (pt == 'dot_index_expression' or pt == 'method_index_expression') and p:field('table')[1]
                            and p:field('table')[1]:id() == n:id()
                        if read then -- (not a write `B.x = v`)
                            local q = tsutil.parent(p)
                            if q and q:type() == 'variable_list' and tsutil.parent(q) and tsutil.parent(q):type() == 'assignment_statement' then okall = false end
                        elseif not (inloop or isdecl) then okall = false end
                    end
                end
            end
        end
        for _, c in tsutil.inamed, n, -1 do walk(c) end
    end
    walk(root)
    if not okall then return nil end
    return { var = var, node = vnode, param = pi, keys = keys }
end

-- ★ BUILT-IN RECORDS (CART-1150, record types): the Lua builtins whose result is a TABLE of known shape, and the
-- fields of it that are strings — the reference manual's own statement, declared here. `debug.getinfo(1, 'S').source`
-- is the tools' bootstrap idiom: 179 of the remaining `:sub` receivers on this repo. A PROJECT record's fields need
-- the whole-program value inference this file does not do (their writes flow through locals, params and returns).
local RECORD_FIELDS = {
    ['debug.getinfo'] = { source = 'string', short_src = 'string', what = 'string', name = 'string',
        namewhat = 'string', currentline = 'number', linedefined = 'number', lastlinedefined = 'number' },
    ['io.open'] = {}, ['io.popen'] = {}, ['io.tmpfile'] = {},
}
-- and the METHODS of a built-in record that return a string: a file handle's `read` (string, or nil at EOF — a nil
-- receiver only raises, it never reaches a project function)
local RECORD_METHODS = {
    ['io.open'] = { read = 'string' }, ['io.popen'] = { read = 'string' }, ['io.tmpfile'] = { read = 'string' },
}
-- which built-in record an expression is: a call to one, or a local only ever assigned such a call
local function record_of(e, src, depth, seen)
    while e and e:type() == 'parenthesized_expression' do e = e:named_child(0) end
    if not e then return nil end
    if e:type() == 'function_call' then
        local f = e:field('name')[1]
        local fname = f and node_text(f, src)
        return fname and RECORD_FIELDS[fname] and fname or nil
    end
    if e:type() == 'identifier' then
        for rname in pairs(RECORD_FIELDS) do
            local is_it = function (x) return record_of(x, src, depth + 1, seen) == rname end
            if local_all(e, src, depth, seen, is_it, 'rec:' .. rname) then return rname end
        end
    end
    return nil
end

stringish = function (e, src, depth, seen)
    depth = depth or 0
    seen = seen or {}
    if depth > 6 or not e then return false end
    while e and e:type() == 'parenthesized_expression' do e = e:named_child(0) end
    if not e then return false end
    local t = e:type()
    if t == 'string' then return true end
    if t == 'binary_expression' then
        local op
        for _, c in tsutil.inext, e, -1 do if not c:named() then op = node_text(c, src) end end
        if op == '..' then return true end
        if op == 'or' then
            return stringish(e:named_child(0), src, depth + 1, seen) and stringish(e:named_child(1), src, depth + 1, seen)
        end
        return false
    end
    if t == 'function_call' then
        local f = e:field('name')[1]
        if not f then return false end
        if f:type() == 'method_index_expression' then
            local m = f:field('method')[1]
            local mname = m and node_text(m, src)
            if mname and STRING_METHODS[mname] and stringish(f:named_child(0), src, depth + 1, seen) then return true end
            -- a built-in record's string-returning method: `fd:read('a')` on `fd = io.open(…)`
            local rec = mname and record_of(f:named_child(0), src, depth + 1, seen)
            return rec ~= nil and RECORD_METHODS[rec] ~= nil and RECORD_METHODS[rec][mname] == 'string'
        end
        local fname = node_text(f, src)
        if STRING_RETURNS[fname] then return true end
        -- ★ THE ENVIRONMENT'S DECLARED RETURN (CART-1150): the active profile's signature for this callee, when its
        -- first return is a string (`string?` / `string|nil` too: nil only raises). `vim.fn.system`, `vim.api.
        -- nvim_buf_get_name`, `vim.treesitter.get_node_text` — the Neovim runtime's own annotations, distilled.
        local prof = seen.profile
        local owner, member = fname:match('^([%w_%.]+)%.([%w_]+)$')
        local sig = prof and prof.sigs and owner and prof.sigs[owner .. '#' .. member]
        local r1 = sig and sig.returns and sig.returns[1]
        local ty = r1 and r1.type
        if ty then
            for part in (ty .. '|'):gmatch('([^|]*)|') do
                part = vim.trim(part):gsub('%?$', '')
                if part ~= 'string' and part ~= 'nil' then return false end
            end
            return ty:find('string', 1, true) ~= nil
        end
        return false
    end
    if t == 'identifier' then return local_all(e, src, depth, seen, stringish, 'str') end
    if t == 'dot_index_expression' then
        local fld = e:field('field')[1]
        local rec = record_of(e:field('table')[1], src, depth + 1, seen)
        return rec ~= nil and fld ~= nil and RECORD_FIELDS[rec][node_text(fld, src)] == 'string'
    end
    return false
end

local function module_table_name(lines)
    local last
    for i = #lines, 1, -1 do
        if lines[i]:match('%S') then last = i break end
    end
    local name = last and lines[last]:match('^%s*return%s+([%a_][%w_]*)%s*$')
    if not name then return nil end
    for _, l in ipairs(lines) do
        if l:match('^%s*local%s+' .. name .. '%s*=%s*{%s*}%s*$') then
            return name
        end
    end
    return nil
end

--- local-name -> { extra exact keys }, for one file's RE-EXPORTS: the
--- `M.member = existing_local` assignments that the `functions` query cannot see.
--- MEMOIZED ON THE SOURCE STRING because alt_keys is called once per def and this
--- reads the whole file — without the memo a 3000-line module would rescan itself
--- once per function it defines.
local reexport_src, reexport_map
local function reexports(src)
    if src == reexport_src then return reexport_map end
    local map = {}
    if type(src) == 'string' then
        local lines = vim.split(src, '\n', { plain = true })
        local mt = module_table_name(lines)
        if mt then
            local pat = '^%s*' .. mt .. '%.([%w_]+)%s*=%s*([%a_][%w_]*)%s*$'
            for _, l in ipairs(lines) do
                local member, rhs = l:match(pat)
                -- `M.x = M` and `M.x = x` are both legal; the second is the case
                -- this exists for. Self-reference is skipped: keying the module
                -- table itself as one of its own members is not a def alias.
                if member and rhs ~= mt then
                    map[rhs] = map[rhs] or {}
                    -- BOTH spellings, and the BARE one is the load-bearing half.
                    -- resolve_module_alias answers `fb.dir(…)` by looking the BARE
                    -- member up in the bound module's FILE (fit_in_file filters by
                    -- file, so a bare key is not promiscuous here); the dotted key
                    -- serves a call written `M.dir` and costs nothing.
                    map[rhs][#map[rhs] + 1] = member
                    map[rhs][#map[rhs] + 1] = mt .. '.' .. member
                end
            end
        end
    end
    -- …and a FILE-LEVEL TABLE OF LOCALS (CART-1497): `local PARTS = { key = key, child = child, … }` hands the table to
    -- whoever receives it (core's PARTS, installed into every algebra part as SHARED): field `f` IS the local `id`. The
    -- DOTTED key only (`PARTS.f`) — a bare `f` would let any file's bare call reach this local. Top-level `name = id`
    -- fields only: a nested table's fields are not this table's.
    if type(src) == 'string' then
        for tname, body in src:gmatch('\nlocal%s+([%a_][%w_]*)%s*=%s*(%b{})') do
            local flat = body:sub(2, -2):gsub('%b{}', '{}')
            for f, id in (flat .. ','):gmatch('([%a_][%w_]*)%s*=%s*([%a_][%w_]*)%s*[,;]') do
                if id ~= tname then
                    map[id] = map[id] or {}
                    map[id][#map[id] + 1] = tname .. '.' .. f
                end
            end
        end
    end
    reexport_src, reexport_map = src, map
    return map
end

-- ── the memo idiom's EARLY-EXIT spelling (CART-1433) ─────────────────────────
-- `if c[k] then return c[k] end … c[k] = v` and `local v = c[k]; if v then return v end … c[k] = v`: a preceding
-- statement that RETURNS when the written chain is PRESENT dominates the write exactly as `if not c[k] then c[k] = v end`
-- does. The census of our own caches (CART-1430) found the classifier saw 3 of ~15 real memos as absence-guarded.
-- `local v = X` (one name, one value) -> v, X
local function lua_alias_decl(stmt)
    if stmt:type() ~= 'variable_declaration' then return nil end
    local asg = stmt:named_child(0)
    if not (asg and asg:type() == 'assignment_statement') then return nil end
    local vl, el = asg:named_child(0), asg:named_child(1)
    if not (vl and el and vl:named_child_count() == 1 and el:named_child_count() == 1) then return nil end
    local v, x = vl:named_child(0), el:named_child(0)
    if v:type() ~= 'identifier' then return nil end
    return v, x
end
-- `local v = X`, X the written chain -> v (its name), else nil
local function lua_alias_of(stmt, src, chain)
    local v, x = lua_alias_decl(stmt)
    if v and chain_eq(x, src, chain) then return vim.treesitter.get_node_text(v, src) end
    return nil
end
-- is `n` the written chain, or a local alias of it?
local function lua_is_chain(n, src, chain, aliases)
    n = unparen(n)
    if chain_eq(n, src, chain) then return true end
    return n:type() == 'identifier' and aliases[vim.treesitter.get_node_text(n, src)] == true
end
-- `if X then … return … end` / `if X ~= nil then … return … end` -> X, the expression an EARLY EXIT tests for presence
local function lua_exit_target(stmt, src)
    if stmt:type() ~= 'if_statement' then return nil end
    local cond, body = stmt:named_child(0), stmt:field('consequence')[1]
    if not (cond and body) then return nil end
    local last = body:named_child(body:named_child_count() - 1)
    if not (last and last:type() == 'return_statement') then return nil end
    cond = unparen(cond)
    if cond:type() == 'binary_expression' and optext_is(cond, src, { ['~='] = true }) then
        local a, b = cond:named_child(0), cond:named_child(1)
        if a and b then
            if a:type() == 'nil' then return b end
            if b:type() == 'nil' then return a end
        end
        return nil
    end
    return cond
end

-- the locals DERIVED from a function's params (CART-1566), in document order: `local v = X[k]` / `X.f` / `X.f[k]…` —
-- an index chain rooted at a param or a derived local —, and the VALUE of `for k, v in pairs(X)` / `ipairs(X)` (a key
-- is no table). A write through one is the param's mutation; one handed to a mutating callee is the param, not an
-- opaque alias. -> { name -> param index } over pmap (the params' own map) | nil
local LUA_ITERS = { pairs = true, ipairs = true }
local function lua_chain_root(e)
    while e and (e:type() == 'dot_index_expression' or e:type() == 'bracket_index_expression') do
        e = e:field('table')[1]
    end
    return e and e:type() == 'identifier' and e or nil
end
local function lua_derived_locals(fn, src, pmap)
    if not pmap then return nil end
    local known, out = {}, nil
    for k, v in pairs(pmap) do known[k] = v end
    local function root_of(e) -- (a bare alias `local v = opt` too)
        local r = e and (e:type() == 'identifier' and e
            or (e:type() == 'dot_index_expression' or e:type() == 'bracket_index_expression') and lua_chain_root(e))
        return r and known[node_text(r, src)]
    end
    local function walk(n)
        for _, c in tsutil.inamed, n, -1 do -- (named children only: a token matches no case below and has no children)
            local t = c:type()
            if t == 'function_definition' or t == 'function_declaration' then -- (a nested function: its own params)
            else
                if t == 'variable_declaration' or t == 'assignment_statement' then
                    local a = t == 'variable_declaration' and c:named_child(0) or c
                    if a and a:type() == 'assignment_statement' then
                        local vl, el = a:named_child(0), a:named_child(1)
                        for i = 0, (vl and vl:named_child_count() or 0) - 1 do
                            local nm, val = vl:named_child(i), el and el:named_child(i)
                            local pi = nm and nm:type() == 'identifier' and root_of(val)
                            if pi then -- (`x = opt.y` aliases too: x now references part of opt)
                                local s = node_text(nm, src)
                                known[s] = pi; out = out or {}; out[s] = pi
                            end
                        end
                    end
                elseif t == 'for_generic_clause' then
                    local vl, el = c:named_child(0), c:named_child(1)
                    local call = el and el:named_child(0)
                    local f = call and call:type() == 'function_call' and call:field('name')[1]
                    local arg = f and LUA_ITERS[node_text(f, src)] and call:field('arguments')[1]
                    local x = arg and arg:named_child(0)
                    local pi = x and x:type() == 'identifier' and known[node_text(x, src)]
                    local val = pi and vl and vl:named_child(1)
                    if val and val:type() == 'identifier' then
                        local s = node_text(val, src)
                        known[s] = pi; out = out or {}; out[s] = pi
                    end
                end
                walk(c)
            end
        end
    end
    local body = fn:field('body')[1]
    if body then walk(body) end
    return out
end

-- ★ WHAT A STORE THROUGH A CAPTURED OR ALIASED NAME WRITES (CART-1693): `local q = state; q.cur = nil`,
-- `do local s = state; f = function () s.cur = nil end end` and a closure writing its FACTORY's parameter all read
-- `pure` — the write's root resolved to no var, so no edge carried it. The root is resolved LEXICALLY here: the nearest
-- binding visible at the store (a param of an enclosing function, a `local` before it in an enclosing block), an alias
-- `local x = y` / `y.f…` followed to y's binding. -> 'var\31<file-level local>\31<first field>' (an alias of a module
-- var: the write is that var's), or 'cap\31<owner row:col | chunk>\31<name>\31<param index | 0>' (a value captured from
-- an enclosing function, or a block-level local of the chunk), or nil (a direct module var — its own edge has it —, a
-- param or local of the writer itself, a global)
local LUA_FN = { function_definition = true, function_declaration = true }
local function lua_enclosing_fn(n)
    local p = tsutil.parent(n)
    while p and not LUA_FN[p:type()] do p = tsutil.parent(p) end
    return p
end
-- the names a block statement declares, with their values: `local a, b = x, y`, `local a`, `local function f`
local function lua_decls(st, src)
    local t = st:type()
    if t == 'variable_declaration' then
        local a = st:named_child(0)
        local vl, el = a, nil
        if a and a:type() == 'assignment_statement' then vl, el = a:named_child(0), a:named_child(1) end
        if not (vl and vl:type() == 'variable_list') then return nil end
        local out = {}
        for i = 0, vl:named_child_count() - 1 do
            local nm = vl:named_child(i)
            if nm:type() == 'identifier' then out[#out + 1] = { node_text(nm, src), el and el:named_child(i) or false } end
        end
        return out
    elseif t == 'function_declaration' and node_text(st, src):match('^local%s') then
        local nm = st:field('name')[1]
        return nm and nm:type() == 'identifier' and { { node_text(nm, src), false } } or nil
    end
end
local function lua_binding(x, at, src)
    local n = at
    while true do
        local p = tsutil.parent(n)
        if not p then return nil end
        local t = p:type()
        if LUA_FN[t] then
            local ps = p:field('parameters')[1]
            for i = 0, (ps and ps:named_child_count() or 0) - 1 do
                local q = ps:named_child(i)
                if q:type() == 'identifier' and node_text(q, src) == x then return { kind = 'param', fn = p, index = i + 1 } end
            end
        elseif t == 'block' or t == 'chunk' then
            local _, _, nb = n:start()
            local found
            for _, st in tsutil.inamed, p, -1 do
                local _, _, sb = st:start()
                if sb >= nb then break end
                for _, d in ipairs(lua_decls(st, src) or {}) do
                    if d[1] == x then found = { kind = 'local', node = st, value = d[2], top = t == 'chunk' } end
                end
            end
            if found then return found end
        elseif t == 'for_statement' then
            local cl = p:named_child(0)
            if cl and node_text(cl, src):find(x, 1, true) then
                local names = cl:type() == 'for_generic_clause' and cl:named_child(0) or cl
                for i = 0, (names and names:named_child_count() or 0) - 1 do
                    local q = names:named_child(i)
                    if q:type() == 'identifier' and node_text(q, src) == x then return { kind = 'local', node = p, value = false } end
                end
            end
        end
        n = p
    end
end
local function lua_store_root(c, src)
    local fnnode = lua_enclosing_fn(c)
    if not fnnode then return nil end -- (module-level code: the region's own effects)
    local p = tsutil.parent(c)
    local fld = p and p:type() == 'dot_index_expression' and p:field('field')[1]
    local field = fld and node_text(fld, src) or ''
    local x, at, hops = node_text(c, src), c, 0
    for _ = 1, 8 do
        local b = lua_binding(x, at, src)
        if not b then return nil end -- (a global)
        local owner = b.kind == 'param' and b.fn or lua_enclosing_fn(b.node)
        local v = b.kind == 'local' and b.value
        local y = v and lua_chain_root(v)
        if y then -- (an alias: the write is y's; a chain's first field is the field written)
            if v ~= y then -- (`y.a.b…`: the field written below y is `a`; a bracket there is no named field)
                local e, first = v, nil
                while e and (e:type() == 'dot_index_expression' or e:type() == 'bracket_index_expression') do
                    local tb = e:field('table')[1]
                    if tb == y then first = e break end
                    e = tb
                end
                local ff = first and first:type() == 'dot_index_expression' and first:field('field')[1]
                field = ff and node_text(ff, src) or ''
            end
            x, at, hops = node_text(y, src), b.node, hops + 1
        else
            if owner == fnnode then return nil end -- (the writer's own param or local: pw, or a fresh table — settling at the owner would drop it anyway; this keeps every local write from minting a fact)
            if owner == nil then
                if b.top then return hops > 0 and ('var\31' .. x .. '\31' .. field) or nil end -- (a module var)
                return 'cap\31chunk\31' .. x .. '\31' .. 0
            end
            local r, col = owner:start()
            return ('cap\31%d:%d\31%s\31%d'):format(r, col, x, b.kind == 'param' and b.index or 0)
        end
    end
    return nil
end

local LUA_GUARDS = {
    -- the early-exit memo guard (CART-1433): the BLOCK kinds whose earlier statements are scanned, an alias reader, the
    -- guard test (providers/treesitter.lua guard_class)
    block = { block = true }, alias_of = lua_alias_of, alias_decl = lua_alias_decl, exit_target = lua_exit_target,
    cond = { if_statement = true, elseif_statement = true, while_statement = true },
    else_t = 'else_statement', elseif_t = 'elseif_statement',
    fn = { function_declaration = true, function_definition = true },
    binop = 'binary_expression', andops = { ['and'] = true },
    negop = 'unary_expression', negtok = 'not', pfield = 'parameters',
    pw_refsem = true, -- tables are reference-typed: param writes escape
    derived_locals = lua_derived_locals, -- (a write through a local derived from a param is the param's, CART-1566)
    store_root = lua_store_root, -- (a store through a captured or aliased name: what it writes, CART-1693)
    -- `not X` / `X == nil` / `nil == X`, X the written chain
    -- (`aliases`: the `local v = X` names before the `if` — `local v = c[k]; if not v then … c[k] = v end`, CART-1433)
    abs_test = function (n, src, chain, aliases)
        aliases = aliases or {}
        local t = n:type()
        if t == 'unary_expression' then
            local op = n:child(0)
            if op and not op:named() and op:type() == 'not' then
                local x = n:named_child(0)
                return x ~= nil and lua_is_chain(x, src, chain, aliases)
            end
        elseif t == 'binary_expression' and optext_is(n, src, { ['=='] = true }) then
            local a, b = n:named_child(0), n:named_child(1)
            if a and b then
                if a:type() == 'nil' then return lua_is_chain(b, src, chain, aliases) end
                if b:type() == 'nil' then return lua_is_chain(a, src, chain, aliases) end
            end
        end
        return false
    end,
    -- else arm of `if X then` / `if X ~= nil then`
    presence = function (cond, src, chain)
        cond = unparen(cond)
        if chain_eq(cond, src, chain) then return true end
        if cond:type() == 'binary_expression'
            and optext_is(cond, src, { ['~='] = true }) then
            local a, b = cond:named_child(0), cond:named_child(1)
            if a and b then
                if a:type() == 'nil' then return chain_eq(b, src, chain) end
                if b:type() == 'nil' then return chain_eq(a, src, chain) end
            end
        end
        return false
    end,
    -- `X = X or v` (the memoize idiom); positional in multi-assignment
    rhs_setonce = function (top, src, chain)
        local vl = top:parent()
        if not vl or vl:type() ~= 'variable_list' then return false end
        local pos, i = nil, 0
        for _, ch in tsutil.inamed, vl, -1 do
            i = i + 1
            if ch == top then pos = i break end
        end
        local asg = vl:parent()
        local exprs = asg and asg:named_child(1)
        if not (pos and exprs) then return false end
        local rhs, j = nil, 0
        for _, ch in tsutil.inamed, exprs, -1 do
            j = j + 1
            if j == pos then rhs = ch break end
        end
        if not rhs or rhs:type() ~= 'binary_expression'
            or not optext_is(rhs, src, { ['or'] = true }) then return false end
        local l = rhs:named_child(0)
        return l ~= nil and chain_eq(l, src, chain())
    end,
}

-- factorio mod-name -> top dir, from each dir's manifest "name" (the mod's
-- IDENTITY — dir names carry versions and may not match: space-exploration-
-- postprocess lives in space-exploration_0.7.5; MEASURED, 112 of 195 local
-- archives disagree with their filename). The root's OWN manifest maps its name
-- to '' (self-references resolve in a single-mod extraction too). Memoized per
-- root.
--
-- The identity RULE is no longer restated here: it comes from the package-
-- ecosystem spec (spec/ecosystem/lua-factorio.lua), which is the abstraction the
-- comment below this one has been asking for. Reaching OUTSIDE the corpus — into
-- a mods dir of zip archives — then uses the SAME declared rule rather than a
-- second copy of it.
-- the package-IDENTITY rule, from the ecosystem spec — resolved ONCE so every
-- consumer in this file reads the same source instead of restating it
local validity = require 'cartograph.validity'

local ECO = require('cartograph.spec.ecosystem').load('lua-factorio')
local IDENT = ECO and ECO.identity or nil

-- the cross-package require FORM, from the same spec
local REQFORM = ECO and ECO.require_form or nil

-- EPOCH-keyed, not memoized forever. A stamp is not available cheaply here: to
-- know whether this map is stale you must scan the top-level directories and stat
-- every candidate manifest, which is exactly what computing it does. So it turns
-- over per EXTRACTION RUN instead — which was also the live bug, since adding a
-- package to a tree left the identity map stale for the rest of the session.
local factorio_mods = validity.memo { name = 'factorio-mods', epoch = 'extract',
    compute = function (root, files)
    local map = {}
    if not IDENT then return map end -- no spec, no claim (never a guessed rule)
    local segs = { [''] = true }
    for f in pairs(files) do
        local seg = f:match('^([^/]+)/')
        if seg then segs[seg] = true end
    end
    -- THIS ECOSYSTEM'S OWN ROSTER (root carries the declared roster_scheme, keys
    -- are `Package/rel`) has already done this work: the label IS the package
    -- identity, established from each manifest when the roster was built.
    -- Re-deriving it would mean reading a manifest at `<uri>/<seg>/info.json`,
    -- which is not a path at all — which is why a cross-package require into an
    -- ARCHIVE resolved to nothing until this branch existed.
    -- Gated on the DECLARED scheme, not on "root is a URI": self://loaded is a
    -- labelled corpus too, and a non-empty map here switches on Factorio's
    -- dir-relative require matching below — the over-reach self_spec catches.
    local scheme = ECO and ECO.roster_scheme
    if scheme and type(root) == 'string'
        and root:sub(1, #scheme + 3) == scheme .. '://' then
        for seg in pairs(segs) do
            if seg ~= '' then map[seg] = seg end
        end
        return map
    end
    for seg in pairs(segs) do
        local p = root .. (seg == '' and '' or '/' .. seg) .. '/' .. IDENT.manifest
        local txt = require('cartograph.transport').read(p)
        if txt then
            local okj, m = pcall(vim.json.decode, txt)
            if okj and type(m) == 'table' and type(m[IDENT.name_key]) == 'string' then
                map[m[IDENT.name_key]] = seg
            end
        end
    end
    return map
end }

-- CLUSTER RESOLVED. This was three per-root detectors inline here —
-- factorio_mods / toc_scope / nvim_lua_root — which the comment that used to live
-- at this spot called "one missing-abstraction" for the resolution-health
-- analyzer's scattered-special-case rule to find ([[cartograph-cross-project]]
-- repo shapes). All three are now DECLARED ecosystems under spec/ecosystem/, and
-- what remains here is the mechanism that consults them.
--
-- Reading the code is what showed they belonged together: toc_scope was never
-- WoW-specific — it tested `.toc` OR factorio's `info.json`, so it was already the
-- package-boundary question with both answers hardcoded. The functions below now
-- ask that question of whatever is declared, and a fourth ecosystem participates
-- by declaring a marker rather than by editing this file.
--
-- The three are genuinely different ANSWERS, which is the point of one axis:
--   factorio  a fixed manifest name, per-package boundary, __mod__/path requires
--   wow       a manifest named for its own directory, per-package boundary, no
--             require at all (load order via the .toc)
--   nvim      no manifest — a package ROOT (`lua/`) that dotted requires resolve
--             from, and NO per-package boundary (a tree of plugins is a multi-root
--             corpus instead)
-- the nvim-plugin PACKAGE ROOT, from its declared ecosystem rather than a literal
-- here: `require 'foo.bar'` reaches <package_root>/foo/bar.lua. MARKER-GATED — it
-- fires only when that layout is actually present, because stock Lua's require is
-- package.path-based and resolving relative to the requiring file is the guess that
-- was tried and reverted.
local PKGROOT, NVIMIDX = (function ()
    local e = require('cartograph.spec.ecosystem').load('lua-nvim')
    if not e then return nil, nil end
    return e.package_root, (e.require_form or {}).index
end)()

local nvim_lua_root = validity.memo { name = 'nvim-lua-root', epoch = 'extract',
    compute = function (root, files)
        if not PKGROOT then return false end
        local pat = '^' .. PKGROOT:gsub('%p', '%%%0') .. '/.+%.lua$'
        for f in pairs(files) do
            if f:match(pat) then return true end
        end
        return false
    end }

-- IS THIS TOP-LEVEL DIRECTORY A PACKAGE? — asked over every DECLARED ecosystem
-- that says its packages form a resolution boundary, instead of over two markers
-- inlined here. Reading the code this replaced is what showed the shape: it tested
-- `.toc` OR factorio's `info.json`, i.e. it was already this question with both
-- answers hardcoded. A new ecosystem now participates by declaring a marker.
--
-- THREE MARKER SHAPES, because packages really are identified three ways:
--   manifest                 a fixed filename        (factorio: info.json)
--   manifest_named_after_dir named for its own dir   (wow: Bagnon/Bagnon.toc)
--   manifest_ext             any file of that type   (wow: a variant .toc)
-- Memoized per (root, segment) on the extract epoch: one scandir per directory at
-- worst, which matters on a 353-addon / 2.27M-line tree.
local BOUNDED, BOUNDN = (function ()
    local out, names = {}, {}
    local ecomod = require 'cartograph.spec.ecosystem'
    for _, name in ipairs(ecomod.names()) do
        local e = ecomod.load(name)
        if e and e.lang == 'lua' and (e.boundary or {}).per_package
            and e.identity then
            out[#out + 1] = e.identity
            names[#out] = name
        end
    end
    return out, names
end)()

local pkg_dir = validity.memo { name = 'package-dir', epoch = 'extract',
    -- (`tp`: the graph's transport — a manifest is looked for, and a directory listed, in the world the graph was
    -- extracted from, not the disk: CART-2286; nil = the disk)
    compute = function (_, dir, seg, tp)
        tp = tp or require 'cartograph.transport'
        -- (the answer is the NAME of the ecosystem whose marker matched — truthy, so
        -- toc_scope reads it as before; package_of hands it on, CART-1822)
        local need_scan = false
        for i, ident in ipairs(BOUNDED) do
            if ident.manifest
                and tp.stamp(dir .. '/' .. ident.manifest) ~= nil then
                return BOUNDN[i]
            end
            if ident.manifest_named_after_dir and tp.stamp(
                dir .. '/' .. seg .. ident.manifest_named_after_dir) ~= nil then
                return BOUNDN[i]
            end
            if ident.manifest_ext then need_scan = true end
        end
        -- the extension fallback costs a scandir, so it runs only if some declared
        -- ecosystem actually asks for one, and only after the cheap stats missed
        if need_scan then
            for name in tp.dir(dir) do
                for i, ident in ipairs(BOUNDED) do
                    local ext = ident.manifest_ext
                    if ext and name:sub(-#ext) == ext then return BOUNDN[i] end
                end
            end
        end
        return false
    end }

-- ★ A ROSTER ROOT (CART-2295): `<scheme>://<dir>` with the scheme a per-package ecosystem declares (`roster_scheme`).
-- Its labels ARE its packages — the roster admitted each by its manifest — so a label is that ecosystem's package
-- outright, as factorio_mods above already reads it. Asking pkg_dir instead stamped `<uri>/<label>/info.json`, a path no
-- transport serves: no zipped mod was a scope, and names resolved across mods. -> the ecosystem's name, or nil.
local ROSTER_ECO = {}
for i in ipairs(BOUNDED) do
    local e = require('cartograph.spec.ecosystem').load(BOUNDN[i])
    if e and e.roster_scheme then ROSTER_ECO[e.roster_scheme] = BOUNDN[i] end
end
local function roster_eco(root)
    local scheme = type(root) == 'string' and root:match('^(%w+)://')
    return scheme and ROSTER_ECO[scheme] or nil
end

local function toc_scope(file, _, root, tp)
    local seg = file:match('^([^/]+)/')
    -- multi-root corpora (self://) pass a table root: never an addon tree
    if not seg or type(root) ~= 'string' then return '' end
    if roster_eco(root) then return seg end
    local hit = pkg_dir(root .. '\31' .. seg, root .. '/' .. seg, seg, tp)
    return hit and seg or ''
end

-- THE PACKAGE A FILE BELONGS TO, and the ecosystem that declared it (CART-1822): toc_scope's
-- segment plus the ecosystem's name, so a consumer reads what THAT ecosystem says about its
-- packages — e.g. what its loader passes each file's chunk (`chunk_args`). nil outside one.
local function package_of(file, root, tp)
    local seg = type(file) == 'string' and file:match('^([^/]+)/')
    if not seg or type(root) ~= 'string' then return nil end
    local reco = roster_eco(root)
    if reco then return seg, reco end
    local eco = pkg_dir(root .. '\31' .. seg, root .. '/' .. seg, seg, tp)
    if not eco then return nil end
    return seg, eco
end

-- LAZY NAMESPACES (CART-1619): a table whose __index requires `<prefix> .. key` IS a module namespace — nvim-dap's
-- `local lazy = setmetatable({}, { __index = function (_, key) return require('dap.' .. key) end })`, conform's
-- `return setmetatable(M, { __index = function (_, k) return require('conform.formatters.' .. k) end })`. Each `N.k`
-- the file names is `require('<prefix>k')`: an import edge bound to `N.k` (lazy: it loads on first use, so it closes no
-- load-time cycle), which resolve_module_alias answers `N.k.member()` through. Derived from the __index body itself
-- (the two helpers below are shared with module_meta's GLOBAL lazy namespace, CART-1619 part 3)
-- the literal prefix of `require('<prefix>' .. key)` anywhere in the __index body -> prefix | nil
local function lazy_prefix_in(n, key, src)
    if n:type() == 'function_call' then
        local nm, ra = n:field('name')[1], n:field('arguments')[1]
        local b = nm and node_text(nm, src) == 'require' and ra and ra:named_child_count() == 1 and ra:named_child(0)
        local op = b and b:type() == 'binary_expression' and b:child(1)
        if op and op:type() == '..' then
            local l, r = b:field('left')[1], b:field('right')[1]
            local c = l and l:type() == 'string' and l:field('content')[1]
            if c and r and r:type() == 'identifier' and node_text(r, src) == key then return node_text(c, src) end
        end
    end
    for _, c in inext, n, -1 do
        local p = lazy_prefix_in(c, key, src)
        if p then return p end
    end
end
-- the namespace a `setmetatable(T, { __index = … })` call makes -> name, prefix, direct | nil (direct: T is the call's
-- own identifier argument, not a `local N = setmetatable({…}, …)` binding)
local function lazy_ns_of(call, src)
    local args = call:field('arguments')[1]
    local a1, a2 = args and args:named_child(0), args and args:named_child(1)
    if not (a2 and a2:type() == 'table_constructor') then return nil end
    for _, f in inext, a2, -1 do
        local fname, fv = f:type() == 'field' and f:field('name')[1], f:type() == 'field' and f:field('value')[1]
        if fname and node_text(fname, src) == '__index' and fv and fv:type() == 'function_definition' then
            local pl = fv:field('parameters')[1]
            local key = pl and pl:named_child(1)
            local prefix = key and key:type() == 'identifier' and lazy_prefix_in(fv, node_text(key, src), src)
            if not prefix then return nil end
            if a1 and a1:type() == 'identifier' then return node_text(a1, src), prefix, true end
            -- `local N = setmetatable({…}, …)`: a single-name assignment
            local el = call:parent()
            local as = el and el:type() == 'expression_list' and el:parent()
            local vl = as and as:type() == 'assignment_statement' and as:named_child(0)
            local v = vl and vl:type() == 'variable_list' and vl:named_child_count() == 1 and vl:named_child(0)
            if v and v:type() == 'identifier' and el:named_child_count() == 1 then return node_text(v, src), prefix end
            return nil
        end
    end
end
local function lua_lazy_imports(tsroot, src)
    if not (src:find('__index', 1, true) and src:find('require', 1, true)) then return {} end
    local function lazy_ns(call) return lazy_ns_of(call, src) end
    local ns, uses = {}, {}
    local function walk(n, pass)
        local t = n:type()
        if pass == 1 and t == 'function_call' then
            local nm = n:field('name')[1]
            if nm and node_text(nm, src) == 'setmetatable' then
                local name, prefix = lazy_ns(n)
                if name then ns[name] = prefix end
            end
        elseif pass == 2 and t == 'dot_index_expression' then
            local tb, fd = n:field('table')[1], n:field('field')[1]
            local name = tb and tb:type() == 'identifier' and node_text(tb, src)
            if name and ns[name] and fd then uses[name .. '.' .. node_text(fd, src)] = ns[name] .. node_text(fd, src) end
        end
        for _, c in inext, n, -1 do walk(c, pass) end
    end
    walk(tsroot, 1)
    if not next(ns) then return {} end
    walk(tsroot, 2)
    local out = {}
    for alias, path in pairs(uses) do out[#out + 1] = { path = path, alias = alias, lazy = true } end
    table.sort(out, function (a, b) return a.alias < b.alias end)
    return out
end

-- MODULE-LEVEL FACTS a whole tree reads (CART-1619, part 3): `vim.iter(t)` calls the MODULE vim/iter.lua through its
-- __call — the runtime's `setmetatable(vim, { __index = … require('vim.' .. key) … })` makes `vim.iter` that module,
-- and the module returns `setmetatable(M, { __call = function … })`. Neither half is in the calling file, so each is
-- recorded on its own file's module node and a resolver pass joins them:
--   lazyg = { name, prefix }  a top-level setmetatable(G, { __index = … require(prefix .. key) … }) where G is no
--                             top-level local of the file: a GLOBAL lazy namespace, every file's `G.k` is require(prefix..k)
--   mcall = { line, char }    the function a top-level `setmetatable(X, { __call = function … })` installs, where X is
--                             what the file returns (`return X`) or the setmetatable call is the return value itself
-- ⚠ The namespace reading ignores any key GUARD in the __index body (the runtime's `if vim._submodules[key]`), as the
-- per-file lazy namespace does: `vim.k` is taken as require('vim.k') when that module exists in the tree.
local function lua_module_meta(tsroot, src)
    local idx = src:find('__index', 1, true) and src:find('require', 1, true)
    local cl = src:find('__call', 1, true)
    if not (idx or cl) then return nil end
    local locals, ret_id, ret_call, calls = {}, nil, nil, {}
    for st, f in tsroot:iter_children() do
        if st:named() then
            local t = st:type()
            if f == 'local_declaration' then
                if t == 'function_declaration' then
                    local nm = st:field('name')[1]
                    if nm then locals[node_text(nm, src)] = true end
                else
                    for _, d in inext, st, -1 do
                        local vl = d:type() == 'variable_list' and d or (d:type() == 'assignment_statement' and d:named_child(0))
                        for _, v in inext, (vl and vl:type() == 'variable_list') and vl or d, -1 do
                            if v:type() == 'identifier' then locals[node_text(v, src)] = true end
                        end
                    end
                end
            elseif t == 'function_call' then
                calls[#calls + 1] = st
            elseif t == 'return_statement' then
                local el = st:named_child(0)
                local e = el and el:type() == 'expression_list' and el:named_child_count() == 1 and el:named_child(0)
                if e and e:type() == 'identifier' then ret_id, ret_call = node_text(e, src), nil
                elseif e and e:type() == 'function_call' then ret_id, ret_call = nil, e end
            end
        end
    end
    local function is_setmeta(c)
        local nm = c and c:field('name')[1]
        return nm and node_text(nm, src) == 'setmetatable'
    end
    local function call_fn(c) -- the __call function of `setmetatable(X, { __call = function … })` -> X, fn | nil
        local args = c:field('arguments')[1]
        local a1, a2 = args and args:named_child(0), args and args:named_child(1)
        if not (a1 and a1:type() == 'identifier' and a2 and a2:type() == 'table_constructor') then return nil end
        for _, f in inext, a2, -1 do
            local fname, fv = f:type() == 'field' and f:field('name')[1], f:type() == 'field' and f:field('value')[1]
            if fname and node_text(fname, src) == '__call' and fv and fv:type() == 'function_definition' then
                return node_text(a1, src), fv
            end
        end
    end
    local out
    for _, c in ipairs(calls) do
        if is_setmeta(c) then
            if idx and not (out and out.lazyg) then
                local name, prefix, direct = lazy_ns_of(c, src)
                if name and direct and not locals[name] then out = out or {}; out.lazyg = { name = name, prefix = prefix } end
            end
            if cl and ret_id then
                local x, fv = call_fn(c)
                if x == ret_id then local r, ch = fv:range(); out = out or {}; out.mcall = { line = r, char = ch } end
            end
        end
    end
    if cl and ret_call and is_setmeta(ret_call) then
        local _, fv = call_fn(ret_call)
        if fv then local r, ch = fv:range(); out = out or {}; out.mcall = { line = r, char = ch } end
    end
    return out
end

-- a LuaLS DECLARATION file (CART-1615): a `---@meta` tag in the leading comments (`--- @meta _` is the same tag) says
-- the file only declares what is implemented elsewhere — vim/_meta/api.gen.lua is `function vim.api.x(a, b) end` per
-- native function. The tag also silences diagnostics on REAL code (nvim-treesitter's vendored async.lua is 740 lines
-- under `---@meta nvim-treesitter.async …`), so a function DECLARES only where its body is empty as well
local META_SRC, META_IS
local function lua_meta_file(src)
    if src ~= META_SRC then
        local is, pos = false, 1
        while pos <= #src do
            local e = src:find('\n', pos, true) or #src + 1
            local l = src:sub(pos, e - 1)
            if l:match('^%-%-%-%s*@meta') then is = true; break end
            if not (l:match('^%s*$') or l:match('^%s*%-%-')) then break end
            pos = e + 1
        end
        META_SRC, META_IS = src, is
    end
    return META_IS
end
-- reserved_uses(text, profile) — the identifiers in `text` spelled with a word the analysed code's Lua VERSION
-- reserves (CART-1012). ★★★ USER CONDITION (2026-11-07): reserved words are LANGUAGE AND VERSION-SENSITIVE, not an
-- unconditional per-language blacklist — `goto` is a keyword from 5.2 on and a plain name in 5.1 and LuaJIT, and
-- nvim's loadstring (spec.compiles) answers for LuaJIT only. The word sets are DISTILLED from each version's interpreter
-- (tools/luareserved.lua → spec/luareserved.lua); the version is the profile's `lua_version`, read the way flowtype reads
-- it (tonumber, CART-1802), and an UNSTATED or UNDISTILLED version is not guessed:
--   known (a distilled version)  -> { version, n = identifiers it reserves, words }
--   unknown                       -> { version = nil|'5.3', n = identifiers some distilled version reserves and another
--                                     does not (the VERSION-DEPENDENT words), words, unknown = why }
-- Words every distilled version reserves are left to `compiles` (LuaJIT refuses them already) and the parse.
local function lua_reserved_uses(text, prof)
    local R = require 'cartograph.spec.luareserved'
    local lv = prof and tonumber(prof.lua_version)
    local key = lv and ('%.1f'):format(lv) or nil
    local known = key and R.versions[key]
    local set, any, cnt, nver = {}, {}, {}, 0
    if known then
        for _, w in ipairs(known.words) do set[w] = true end
    else
        for _, v in pairs(R.versions) do
            nver = nver + 1
            for _, w in ipairs(v.words) do cnt[w] = (cnt[w] or 0) + 1 end
        end
        for w, c in pairs(cnt) do if c < nver then any[w] = true end end
        set = any
    end
    local out = { version = key, n = 0, words = {} }
    if not known then
        out.unknown = key and ('Lua %s has no distilled reserved-word set (no interpreter for it when '
            .. 'tools/luareserved.lua ran)'):format(key)
            or 'the project states no Lua version (its profile has no lua_version)'
    end
    if next(set) == nil then return out end
    local okp, parser = pcall(vim.treesitter.get_string_parser, text, 'lua')
    if not okp or not parser then return nil end
    local tree = parser:parse()[1]
    local q = vim.treesitter.query.parse('lua', '(identifier) @id')
    local seen = {}
    for _, node in q:iter_captures(tree:root(), text) do
        local w = vim.treesitter.get_node_text(node, text)
        if set[w] then
            out.n = out.n + 1
            if not seen[w] then seen[w] = true; out.words[#out.words + 1] = w end
        end
    end
    table.sort(out.words)
    return out
end

-- ★ COMPILING IS A FACT ABOUT THE LUA *VERSION* (CART-2000), the reserved words' rule (CART-1012) for the compiler: nvim's
-- loadstring is LuaJIT, which refuses `1 // 2`, `1 & 2`, `local x <const> = 1` — valid 5.3 / 5.4 — so an edit to a 5.4
-- project read "no longer COMPILES". The version: the profile's `lua_version`; else a LuaJIT runtime's profile (luajit,
-- nvim); else what the project declares (luadialect.resolve: .luarc / .luacheckrc / a Neovim plugin's layout). Then:
--   LuaJIT ('jit')                  -> nvim's own loadstring answers (CART-1559's 61 upvalues stays refused)
--   a PUC version, interpreter here -> that interpreter compiles it (`lua5.x`, loadfile from stdin: compile only)
--   a stated version, no compiler    -> nil + "Lua X compiler unavailable" (no-claim): no other version answers for X
--   no version stated                -> every INSTALLED compiler (LuaJIT, lua5.x): one accepting -> true; all refusing ->
--                                      false, naming the versions checked and those with no compiler here (CART-1198)
-- A shebang line is the interpreter's, not the chunk's (loadfile skips it; loadstring does not).
local LUA_BIN = {}
local function lua_bin(v)
    if LUA_BIN[v] == nil then
        local b = 'lua' .. v
        LUA_BIN[v] = vim.fn.executable(b) == 1 and b or false
    end
    return LUA_BIN[v] or nil
end
local function lua_version_of(prof, root)
    local lv = prof and tonumber(prof.lua_version)
    if lv then return ('%.1f'):format(lv), 'the profile\'s lua_version' end
    -- (a LuaJIT runtime's profile, as its artifact declares it — `lua_runtime` — not by its name, CART-2305)
    if prof and require('cartograph.luadialect').of_profile(prof) == 'jit' then
        return 'jit', 'the ' .. tostring(prof.runtime) .. ' profile'
    end
    if root then
        local ok, ld = pcall(require, 'cartograph.luadialect')
        if ok then local v, src = ld.resolve(root); if v then return v, src end end
    end
    return nil, nil
end
local LUA_COMPILE = 'local f, e = loadfile() if not f then io.stderr:write(tostring(e)) os.exit(1) end'
local function lua_compiles(text, prof, root)
    local body = (text:gsub('^#![^\n]*', ''))
    local f, err = loadstring(body)
    local v, src = lua_version_of(prof, root)
    if v == 'jit' then return f ~= nil, err end
    local function puc(bin, ver, from)
        local r = vim.system({ bin, '-e', LUA_COMPILE }, { stdin = text, text = true }):wait()
        if r.code == 0 then return true end
        return false, ('%s (%s: Lua %s%s)'):format(vim.trim((r.stderr or ''):gsub('^stdin:', 'line ')), bin, ver,
            from and (', from ' .. from) or '')
    end
    if v then
        local bin = lua_bin(v)
        if bin then return puc(bin, v, src) end
        -- ★ THE NAMED VERSION'S COMPILER IS ABSENT (CART-1198, the user: "the target version might not be always available
        -- and we should be able to gracefully handle that"): said plainly — no other version's verdict, LuaJIT's included,
        -- is passed off as this version's, a YES no more than a NO
        -- (third value 'unavailable': the parses guard says it whatever the pre-edit text did — never a silent pass)
        return nil, ('Lua %s compiler unavailable (no lua%s installed; the code is Lua %s, from %s)'):format(v, v, v, src), 'unavailable'
    end
    -- ★ NO VERSION STATED (CART-1198): every compiler INSTALLED answers. One that accepts it -> it compiles under some Lua;
    -- every installed one refusing -> refused, the claim naming each version checked AND each it could not check — a
    -- version with no compiler here is said, never assumed to agree
    if f then return true end
    local refusals, missing = { ('LuaJIT: %s'):format(tostring(err)) }, {}
    for _, ver in ipairs(require('cartograph.luadialect').VERSIONS) do
        if ver ~= 'jit' then
            local bin = lua_bin(ver)
            if not bin then missing[#missing + 1] = ver
            else
                local okc, why = puc(bin, ver)
                if okc then return true end
                refusals[#refusals + 1] = why
            end
        end
    end
    return false, ('every installed Lua compiler refuses it (the code states no Lua version): %s%s'):format(
        table.concat(refusals, '; '),
        #missing > 0 and ('; not checked — no compiler installed for Lua %s'):format(table.concat(missing, ', ')) or '')
end

-- ★ A STRING LITERAL'S VALUE (CART-2026, shared since CART-2027): its `content` child is SOURCE TEXT — `'\102oo'` is "foo".
-- Without a backslash the text is the value, as in a long string `[[…]]`, which has no escapes. A short string's escapes
-- are DECODED, one pass, no code run: `\ddd`, `\n` `\t` … `\\` `\"` `\'`, a backslash-newline. One whose meaning is the
-- VERSION's — `\x` `\z` `\u` (5.1 reads `\x66` as "x66") — or that 5.2+ refuses (`\q`, `\256`) is no value: nil.
-- Used by flowtype (keys, require names) and by the extractor's argument reader (require's module name, any lit argument)
local LUA_ESC = { a = '\a', b = '\b', f = '\f', n = '\n', r = '\r', t = '\t', v = '\v', ['\\'] = '\\', ['"'] = '"', ["'"] = "'" }
local function lua_string_value(x, src)
    local c = x:field('content')[1]
    local ct = c and node_text(c, src) or ''
    if not ct:find('\\', 1, true) or node_text(x, src):match('^%[=*%[') then return ct end
    local out, i = {}, 1
    while i <= #ct do
        local j = ct:find('\\', i, true)
        if not j then out[#out + 1] = ct:sub(i); break end
        out[#out + 1] = ct:sub(i, j - 1)
        local ch = ct:sub(j + 1, j + 1)
        if ch:match('%d') then
            local d = ct:match('^%d%d?%d?', j + 1)
            if tonumber(d) > 255 then return nil end
            out[#out + 1] = string.char(tonumber(d)); i = j + 1 + #d
        elseif ch == '\n' or ch == '\r' then -- (a backslash-newline: one newline, CR LF either way)
            out[#out + 1] = '\n'; i = j + 2
            local nx = ct:sub(i, i)
            if (nx == '\n' or nx == '\r') and nx ~= ch then i = i + 1 end
        elseif LUA_ESC[ch] then out[#out + 1] = LUA_ESC[ch]; i = j + 2
        else return nil end
    end
    return table.concat(out)
end

local function lua_declaration(defn, src)
    return type(src) == 'string' and defn:field('body')[1] == nil and lua_meta_file(src) or false
end

return {
    -- INDEX POSITIONS (CART-0533): parent node type -> the child holding the
    -- OBJECT of a BRACKET-style access. Separate from `member_positions` because
    -- the two answer different questions: a member name is a NAME (and must not
    -- be matched against the bare-name function index), while a bracket key is an
    -- EXPRESSION and the mention inside it is a genuine value read.
    -- ★ TEN LANGUAGES SPELL ONE CONCEPT SIX WAYS — array / operand / object /
    -- value / argument / bare child 0 — which is why this is declared and not
    -- hardcoded. It was hardcoded, and java's `array_access` was absent, so
    -- `atanTab[i] = v` against `private static final double[] atanTab` recorded a
    -- WHOLE-VAR write: a claimed REBIND of a `final` field, which is a compile
    -- error. 47 of those in libs alone.
    index_positions = {
        bracket_index_expression = 0, -- t[k] · child 0, no field
    },
    -- MEMBER-NAME POSITIONS (CART-0529): parent node type -> the child holding a
    -- MEMBER NAME, i.e. a name that is reached THROUGH A RECEIVER. Same shape as
    -- `call_positions`, and read for the opposite purpose: a mention here must
    -- NOT be matched against the corpus-wide unique-function index, because a
    -- bare name match says nothing about which object the receiver holds.
    -- Measured on wow_addons: 724 of 2988 reg occurrences (24.2%) sat in member
    -- position, and the sample held outright cross-file fabrication
    -- (`db.ResetProfile = DBObjectLib.ResetProfile` pointing at an unrelated
    -- addon's local ResetProfile).
    -- ★ BRACKET FORMS ARE DELIBERATELY ABSENT (`t[k]`, `t["k"]`, subscript_*):
    -- their key is an EXPRESSION, so the mention inside is a genuine value read
    -- and vetoing it would lose a real reference. Only dot-style member NAMES
    -- belong here.
    member_positions = {
        dot_index_expression = 'field', -- t.NAME
        method_index_expression = 1, -- o:NAME() -- child 1, NO field. lua's call node
        -- is `function_call` whose `name` is this whole node, so the method NAME
        -- was never a call position: `_G.debugstack():match(…)` bound `match` to
        -- an unrelated corpus-unique local (CART-0501 measured that exact edge)
    },
    -- CALL POSITIONS (CART-0499): parent node type -> which child holds the
    -- CALLEE NAME, as a field name or a named-child index. Replaces a
    -- hardcoded four-name or-chain inline in the provider that php, java,
    -- bash, rust macros, ruby and haskell were all missing from -- so a call
    -- to a corpus-unique function became a fn REFERENCE and minted a `reg`
    -- edge ("kept alive by top-level DATA"), a different fact. 96.6% of
    -- mantisbt's reg occurrences were mislabelled calls.
    call_positions = {
        function_call = 'name', -- foo(1) -- the only bare call form; `t.m(2)` puts the
        -- name under dot_index_expression, which escape_nonvalue already
        -- classifies as a KEY rather than a value read
    },
    exts = { 'lua' },
    -- BINDER NODES ([[cartograph-cross-project]]): node types that BIND names, so a
    -- loop variable is known to be local. Neither df's `def` nor the expression IR
    -- records them — `for _, g in pairs(t)` puts `g` in `use` and never in `def` —
    -- which made a loop-bound receiver look like an unknown global.
    -- `child` names a container holding the bound names; without it, the binder's
    -- own direct name children are the bindings.
    binders = {
        -- `tree`: the IR COLLAPSES a one-element container to its element, so `for k in pairs(t)` reaches the IR as a
        -- bare name with no variable_list and the IR-side rule binds nothing; the clone key reads this binder from the
        -- tree, where the variable_list is always there (CART-2328). Only the container's names: the clause's own
        -- direct children are the variable_list and the expression_list, so the iterated value is never one.
        { node = 'for_generic_clause', child = 'variable_list', tree = true },
        -- `field`: only the child in that grammar field binds. `for i = a, n, step` has FOUR direct
        -- name children and binds one; collecting all four read `n` as a local (CART-1065: loopcost
        -- saw `for i = 1, n` as a constant loop, externals missed a global limit). clones.lua's
        -- binder walk already stopped at the first name.
        { node = 'for_numeric_clause', field = 'name' },
    },
    -- RESOLUTION BOUNDARY (the .toc scoping adapter): in a WoW-addon
    -- tree every addon vendors the same libraries (353 Ace3 copies),
    -- and whole-tree name resolution drowns in the ambiguity — the
    -- hedge census measured 63.6% of wow's hedge mass as refused-
    -- with-candidates. Each addon dir (identified by its .toc
    -- manifest) becomes a scope: calls resolve against the addon's
    -- OWN files (incl. its vendored libs); cross-addon names stay
    -- honestly unresolved (runtime cross-addon calls go through
    -- globals — name-matching them would be a guess). A lua tree
    -- with no .toc dirs partitions to ONE scope: behavior unchanged.
    scope = toc_scope,
    -- (a file's package and the ecosystem that declared it — what its loader passes the chunk, CART-1822)
    package_of = package_of,
    -- qualified/method names resolve within the addon boundary too:
    -- self:RegisterEvent means THIS addon's vendored AceEvent; a
    -- cross-addon unique-name match is a guess, not a fact
    qualified_scope_local = true,
    write_gate = { variable_list = true, dot_index_expression = true,
        bracket_index_expression = true },
    is_write = lua_is_write,
    -- A CONSTRUCTOR KEY RE-SPELLED IN ANOTHER FORM (CART-0768): lua writes a key bare (`start = …`, an identifier that is
    -- no keyword) or bracketed (`['end'] = …`, any value). `v` is the key's literal as the IR holds it — a bracketed
    -- string AS WRITTEN (quotes, escapes, long brackets), a bare name. -> the text for the donor's key span | nil. A
    -- bare span takes a bracketed key whole — the payload's own literal, escapes and all, inside brackets (`['\\']`),
    -- unwrapped only to a plain identifier; a bracketed span is its string, so a bare name is quoted there. Nothing is
    -- decoded, so nothing can be decoded wrong
    key_spell = function (v, from, to)
        local KW = { ['and'] = 1, ['break'] = 1, ['do'] = 1, ['else'] = 1, ['elseif'] = 1, ['end'] = 1, ['false'] = 1,
            ['for'] = 1, ['function'] = 1, ['goto'] = 1, ['if'] = 1, ['in'] = 1, ['local'] = 1, ['nil'] = 1, ['not'] = 1,
            ['or'] = 1, ['repeat'] = 1, ['return'] = 1, ['then'] = 1, ['true'] = 1, ['until'] = 1, ['while'] = 1 }
        if to == 'bare' and from == 'bracketed' then
            local q, inner = v:match('^([\'"])(.*)%1$')
            if q and inner:match('^[%a_][%w_]*$') and not KW[inner] then return inner end
            if v:match('^[\'"]') then return '[' .. v .. ']' end
            if v:match('^%[=*%[') then return '[ ' .. v .. ' ]' end -- (a long string: `[[[` would open another)
        elseif to == 'bracketed' and from == 'bare' and v:match('^[%a_][%w_]*$') then
            return ('%q'):format(v)
        end
        return nil
    end,
    -- (a name in a `local a, b` declaration WITHOUT a value: a binder, no mention — CART-2136)
    decl_binder = function (c, n)
        if n:type() ~= 'variable_list' or c:type() ~= 'identifier' then return false end
        local p = tsutil.parent(n)
        return p ~= nil and p:type() == 'variable_declaration'
    end,
    -- ── DYNAMIC DISPATCH: THE MEMBER IS RUNTIME STATE (CART-0345) ────────────
    -- `fsm[event]()` selects its callee at run time, so no static answer exists.
    -- That is the `dynamic` rung — "a call the graph KNOWS IT CANNOT SEE" — and it
    -- is a different fact from `frontier`, which says only that WE failed to
    -- resolve. lua declared neither, so every such call landed in frontier:
    -- measured 2 in bravest-new-world (both the FSM idiom that mod is built on)
    -- and 11 here — ZERO of thirteen flagged.
    dynamic_callee_types = { bracket_index_expression = true },
    -- ★ A LITERAL KEY IS NOT DYNAMIC. `lsp.handlers['initialize']()` names its
    -- member in the source, and calling that dynamic would claim we cannot see
    -- something written down. Measured here: 11 literal-keyed callees against 11
    -- computed ones — an even split, so a bare node-type set would have been wrong
    -- half the time. The key is the LAST NAMED CHILD (base, key), which holds for
    -- the bracket/subscript grammars this contract targets.
    dynamic_callee_static_key = { string = true, number = true },
    -- `t['k']` and `t.k` are one index in lua: a literal identifier key keys the call `t.k` (CART-0470)
    bracket_literal_member = true,
    -- a lua def name is FULLY SELF-CONTAINED (`function X.prototype:m` carries its
    -- own qualifier — no enclosing class block to truncate, unlike php/c). So tear
    -- only defs whose OWN subtree holds the error, not everything after the first
    -- error row: one invalid-escape string (`"[^\.]+"` at Waterfall-1.0.lua:370)
    -- otherwise torns ~2000 downstream defs — measured 481 clean defs corpus-wide
    -- torned to protect just 2 genuinely-in-error. Same rationale as bash.
    torn_by_node = true,
    guards = LUA_GUARDS,
    lexical_scopes = LUA_LEXICAL_SCOPES, -- lexical-first id pass (scope-model step 3); was `scopes` (CART-1160 step 7)
    functions = [[
        (function_declaration name: (_) @name) @def
        (assignment_statement
            (variable_list name: (_) @name)
            (expression_list value: (function_definition) @def))
        (field name: (identifier) @name value: (function_definition) @def)
        ; ★★★ AN INLINE CALLBACK (CART-0813). `script.on_event(id, function(e) ... end)`
        ; is how a factorio mod says what it DOES, and the closure was not a node at
        ; all: bravest-new-world had 3 `#`-named nodes in the whole tree while the JS
        ; front end has minted `#cb` nodes since v51. With no node there is nothing
        ; for a registration edge to point at, so every inline handler was invisible
        ; to the call graph AND absent from the registration roster — it could not
        ; even be reported as "kept alive by a registration" (CART-0226).
        (arguments (function_definition) @adef)
        ; ★★★ A BRACKETED KEY IS STILL A KEY (CART-0927). The clause above requires
        ; `name: (identifier)`, which `{ k = fn }` and `{ [K] = fn }` both satisfy —
        ; a bracketed IDENTIFIER key lands in the same field. A bracketed STRING or
        ; NUMBER does not, and nothing minted it: 2904 + 7 of wow's 45445 functions,
        ; 6.5% of our largest lua witness, led by the Ace3 widget idiom
        ;     local methods = { ["OnAcquire"] = function(self) … end }
        ; and by migration tables keyed `[1] = function(self)`. Same argument as the
        ; inline callback above: with no node there is nothing for a registration
        ; edge to point at, and the body's flow rows have no owner to be relocated
        ; to, so they are DELETED rather than over-collected (providers/treesitter
        ; .lua:988-1035). ⚠ THE SHAPES WERE READ FROM THE GRAMMAR, not guessed —
        ; `field`'s `name:` holds a `string`/`number` node for these two forms.
        (field name: (string) @name value: (function_definition) @def)
        (field name: (number) @name value: (function_definition) @def)
        ; ★★★ A NESTED RETURNED CLOSURE (CART-0926). `@rdef` and not `@def`
        ; because the query cannot ask the question that decides it: a TOP-LEVEL
        ; `return function () … end` stays part of its REGION (user's decision,
        ; 2026-09-15; tests/toplevel_spec.lua:70) and a NESTED one must be a node
        ; or its body has no owner and the flow walk DELETES its rows. The
        ; ancestor test lives in `handle_ret_fn`.
        (return_statement (expression_list (function_definition) @rdef))
    ]],
    -- a function VALUE in a table field is registry-style: invoked
    -- through the table, invisible to a name graph
    field_fn_cbarg = { field = true },
    calls = [[ (function_call name: (_) @name) @call ]],
    -- OO inheritance/instancing via metatables: `setmetatable(X, {__index =
    -- P})` makes X's `:method` dispatch fall through to P (and P's own
    -- __index chain). The __index relation is what matters for method
    -- resolution — X may be a subclass OR an instance, both sound (X's
    -- methods come from P either way). Emitted as an extends edge X->P
    -- (data.extends), consumed by resolve_super for `X:m()`/`X.m()` calls
    -- (V0, [[cartograph-linker]] receiver-typing foundation). Two forms of the
    -- explicit `{__index = <id>}` inheritance (both unambiguous): PATTERN A
    -- `setmetatable(X, {__index=P})` (named first arg) and PATTERN B
    -- `local X = setmetatable(_, {__index=P})` (the LHS local is the child, so
    -- the common `local Sub = setmetatable({}, {__index=Base})` subclass form is
    -- captured — needed for a complete inheritance graph). The bare-2nd-arg
    -- `setmetatable(X, P)` heuristic stays deferred (soundness-first).
    super_query = [=[
        (function_call
            name: (identifier) @_smt (#eq? @_smt "setmetatable")
            arguments: (arguments
                (identifier) @child
                (table_constructor
                    (field name: (identifier) @_k (#eq? @_k "__index")
                           value: (identifier) @parent))))
        (variable_declaration
            (assignment_statement
                (variable_list name: (identifier) @child)
                (expression_list value: (function_call
                    name: (identifier) @_smt2 (#eq? @_smt2 "setmetatable")
                    arguments: (arguments (_)
                        (table_constructor
                            (field name: (identifier) @_k2 (#eq? @_k2 "__index")
                                   value: (identifier) @parent)))))))
    ]=],
    -- V2 constructor binds: `obj = C.new(...)` / `C:new(...)` (the callee is
    -- captured as text and filtered to the `.new`/`:new` convention in
    -- handle_ctor). Matches the inner assignment of `local obj = …` AND bare
    -- reassignments, so a rebind is counted (single-assignment gate).
    ctor_query = [=[
        (assignment_statement
            (variable_list name: (identifier) @cvar)
            (expression_list value: (function_call name: (_) @cctor)))
    ]=],
    -- V2 cut 2: any `setmetatable(_, {__index = C})` (first arg unconstrained,
    -- so the anonymous `setmetatable({}, …)` return form is caught) → C at its
    -- line; a fn whose body contains one has return-class C.
    smt_query = [=[
        (function_call
            name: (identifier) @_s (#eq? @_s "setmetatable")
            arguments: (arguments (_)
                (table_constructor
                    (field name: (identifier) @_ki (#eq? @_ki "__index")
                           value: (identifier) @smtclass))))
    ]=],
    vars = [[
        (variable_declaration
            (assignment_statement
                (variable_list name: (identifier) @vname)
                (expression_list value: (_) @value))) @vdef
        (chunk
            (assignment_statement
                (variable_list name: (identifier) @vname)
                (expression_list value: (_) @value)) @vdef)
    ]],
    -- a `local` module var is visible in its file only (CART-1473): the @vdef of a `local x = …` is the declaration,
    -- of a global `x = …` the bare assignment
    var_local = function (defn) return defn:type() == 'variable_declaration' end,
    params_field = 'parameters',
    body_field = 'body',
    -- see spec/php.lua for what these two are for. `_G[k]` is lua's index form;
    -- `rawget(_G, k)` / `rawset(_G, k, v)` are the CALL spellings and are not
    -- modelled here -- a call is a different IR shape, and rawset is already
    -- CART-0490's (definition by call) rather than this one's.
    global_table = { _G = true },
    concat_op = '..',
    -- ★ NO `global_scope_vars` HERE, AND IT IS A REFUSAL WITH A MEASUREMENT
    -- BEHIND IT. lua's file-scope vars split on one keyword: `local x = 1` is
    -- invisible to _G, bare `x = 1` is not -- and a var node records neither
    -- (`exported` is set by handle_fn only, so every var carries nil = "never
    -- asked"). Measured on ~/work/wow_addons, resolving anyway FABRICATES:
    -- `_G["OnTooltipSetItem"]` in four separate addons resolved to
    -- Panda/GemTooltip.lua's `local OnTooltipSetItem`, which is not in _G at
    -- all, while !swatter's `SetItemRef = …` (no keyword, genuinely global) was
    -- right for the same reason. One correct hit does not license the other
    -- four. Unblocked by CART-0500: once a var's binding FORM is recorded,
    -- `exported` becomes answerable for vars and this becomes per-node instead
    -- of per-language.
    -- `function_definition` is BOTH the anonymous form and the value half of
    -- `M.f = function () … end`, so the two types cover every lua fn scope.
    fn_types = { function_declaration = true, function_definition = true },
    is_method = function (name) return name:find(':') ~= nil end,
    -- VISIBILITY (CART-0231). Lua's is purely syntactic — a `local` binding is
    -- invisible outside its file BY NAME, everything else is reachable (a dotted
    -- name through its table, a bare `function g()` through _G). Until this existed
    -- every lua node carried `exported = nil`, and consumers that read the field as
    -- a boolean read ABSENCE AS FALSENESS: lsp hover labelled `function M.abs`
    -- `_local_`, for the whole language we dogfood on.
    --
    -- THE THREE SHAPES ARE THE THREE the `functions` query captures, no more:
    --   (1) function_declaration  — `function g/M.f/M:m` AND `local function l`;
    --       the only difference is a leading anonymous `local` token.
    --   (2) function_definition under assignment_statement — `M.h = function()`,
    --       `g = function()`. `local a = function()` reaches the same capture but
    --       carries a `variable_declaration` ancestor, which is its `local`.
    --   (3) function_definition under a table `field` — `{ k = function() end }`.
    --
    -- BIASED TOWARD `true` ON PURPOSE. A wrong `false` is the harmful direction:
    -- it lets a consumer refuse a live edge (CART-0230) or call a reachable
    -- function dead. So only syntax that PROVES a local binding returns false, and
    -- case (3) returns true — whether the containing table escapes is a different
    -- question, and answering it wrong here would be answering it in the harmful
    -- direction.
    exported_def = function (defn, src)
        if defn:type() == 'function_declaration' then
            local first = defn:child(0)
            return not (first and not first:named() and first:type() == 'local')
        end
        -- an anonymous function VALUE: the `local` lives on the enclosing STATEMENT,
        -- not on the value, so walk up to find the statement that BINDS it.
        local a, asn = defn:parent(), nil
        while a do
            local t = a:type()
            -- case (3) first: inside a table constructor the fn is a MEMBER, not a
            -- name binding, and the enclosing statement's `local` belongs to the
            -- table rather than to this function.
            if t == 'table_constructor' then return true end
            if t == 'variable_declaration' then return false end -- `local x = function()`
            if t == 'assignment_statement' then asn = a end
            if t == 'chunk' or t == 'return_statement' or t == 'block' then break end
            a = a:parent()
        end
        if not asn then return true end
        -- `NAME = function()`. A dotted/bracketed target is a table member, so
        -- reachable. A PLAIN IDENTIFIER is a local iff some enclosing scope declares
        -- it — the DEFERRED-ASSIGNMENT idiom, `local abs` … `abs = function()`, which
        -- is how worker.lua's `abs`, gen.lua's `body` and the factorio profiles'
        -- `mint_path` are written. Reading only the assignment calls all five of those
        -- exported, so the declaration has to be looked for.
        local vlist = asn:child(0)
        local target = vlist and vlist:type() == 'variable_list' and vlist:child(0)
        if not (target and target:type() == 'identifier') then return true end
        local name = node_text(target, src)
        local scope = asn:parent()
        while scope do
            local st = scope:type()
            if st == 'block' or st == 'chunk' then
                for _, c in tsutil.inext, scope, -1 do
                    if c:type() == 'variable_declaration' then
                        -- child(0) is the UNNAMED `local` token, not the binding list.
                        -- (A dump filtered to named children hides that and makes
                        -- `c:child(0)` look like the variable_list.) The list is a
                        -- named child: a variable_list directly for `local x`, or one
                        -- nested under an assignment_statement for `local x = v`.
                        local l
                        for _, k in tsutil.inext, c, -1 do
                            local kt = k:type()
                            if kt == 'variable_list' then l = k break end
                            if kt == 'assignment_statement' then
                                for _, k2 in tsutil.inext, k, -1 do
                                    if k2:type() == 'variable_list' then l = k2 break end
                                end
                                break
                            end
                        end
                        for id in (l and l:iter_children() or function () end) do
                            if id:type() == 'identifier'
                                and node_text(id, src) == name then return false end
                        end
                    end
                end
            end
            scope = scope:parent()
        end
        return true
    end,
    -- BINDING MODIFIERS (CART-0234): node types that decorate a DECLARATION and carry
    -- neither a value nor a name read. Lua 5.4's `local x <const>` / `<close>` parse as
    -- `attribute` — which is ALSO python's name for `a.b`, so the shared node-type maps in
    -- expr.lua and flow.lua cannot tell them apart without asking the language. Both sides
    -- fabricated a read of a variable called `const` from this, and the expr self-gate
    -- reported AGREEMENT because they fabricated it identically.
    binding_modifiers = LUA_MODS,
    -- CONFINEMENT (CART-0230), the other half of exported_def. `exported = false`
    -- says a name is invisible OUTSIDE its file; it does not say the VALUE cannot
    -- leave, and in lua it routinely does — commands.lua's `local function cmd` is
    -- put in a handoff table the commands/* submodules destructure, and calls to it
    -- from those files are real.
    --
    -- The distinguishing fact is whether the name is ever mentioned in its own file
    -- somewhere OTHER than as the callee of a call: `t.f = NAME`, `return NAME`,
    -- `g(NAME)`, `{ NAME }`, `NAME.x`. If it never is, the value never left, and a
    -- cross-file call the name matcher wants to point here is not reaching it.
    --
    -- Returns the set of names this file mentions in a VALUE position. Deliberately
    -- OVER-inclusive: a same-named parameter used as a value in some unrelated
    -- function of this file lands in the set too, which only ever means "we do not
    -- refuse". Under-inclusiveness is what would cost a live edge.
    --
    -- ONE query, parsed once per session and iterated in C. The first cut walked
    -- every named node from lua and cost +26% of the whole extract on desynced
    -- (6.6s -> 8.9s) — a per-file whole-tree walk in interpreted lua, for a fact
    -- that changes a few hundred resolutions. Same answers, a fraction of the cost.
    --
    -- STILL A SECOND WALK, though, and CART-0236 measured it at +14% of the whole
    -- extract on desynced. `escape_nonvalue` below is the SAME RULE in a form the
    -- mention walk can apply as it goes, so the full front-end pays no extra
    -- traversal. This hook stays because the index-only front-ends never walk
    -- mentions: there it is the only walk, not a duplicate one. Two expressions of
    -- one rule can drift, so treesitter_spec pins them equal on the shapes below.
    escape_names = function (root, src)
        local set = {}
        ESCQ = ESCQ or vim.treesitter.query.parse('lua', '(identifier) @id')
        for _, n in ESCQ:iter_captures(root, src) do
            local p = n:parent()
            local pt = p and p:type()
            local mention = true
            if LUA_MODS[pt] then
                -- a binding modifier names nothing (CART-0234). The mention walk
                -- skips the whole subtree; here the parent test is equivalent,
                -- because `<const>` holds exactly one identifier.
                mention = false
            elseif pt == 'function_call' then
                -- the callee: `NAME(...)` is a use of the binding but not an
                -- escape of the value
                local nm = p:field('name')[1]
                mention = not (nm and nm:id() == n:id())
            elseif pt == 'function_declaration' then
                mention = false -- the def's own name
            elseif pt == 'dot_index_expression' or pt == 'method_index_expression' then
                -- only the KEY is a non-mention. The OBJECT is a value read:
                -- `NAME.x` reads NAME. (Excluding both children instead would
                -- call such a file confined — wrong in the one direction that
                -- costs a live edge.)
                for _, f in ipairs { 'field', 'method' } do
                    local k = p:field(f)[1]
                    if k and k:id() == n:id() then mention = false end
                end
            end
            if mention then set[node_text(n, src)] = true end
        end
        return set
    end,
    -- ANNOTATIONS (CART-0240): how a tag line looks in THIS language, captured as
    -- (tag, body). The lua family writes LuaLS/EmmyLua `---@tag body`; jsdoc's
    -- `/** @tag {Type} name */` is a different shape and gets its own pattern when
    -- it is built. The tag VOCABULARY is shared (cartograph.annot.TAGS) because
    -- @param/@return/@field mean the same thing in every dialect that has them;
    -- only the spelling is per-language, which is why only the pattern lives here.
    annot_tag = '^%s*%-%-%-@([%a_]+)%s*(.*)$',
    -- escape_names, expressed for the mention walk (CART-0236). Keyed by the
    -- PARENT type of an identifier; the walk records the identifier as a value
    -- mention unless it is the callee of a call (which the walk already knows) or
    -- this table vetoes it:
    --   true = no identifier under this parent is a value mention
    --   N    = named-child N is the non-value part; every OTHER child is a read
    -- The number is a child INDEX rather than a field name because `field()`
    -- allocates a table per call and this runs on every member access in the
    -- corpus; lua's index expressions are (object, key) in that order, and it is
    -- the OBJECT that is read (`NAME.x` reads NAME — excluding both children would
    -- call the file confined, wrong in the one direction that costs a live edge).
    escape_nonvalue = {
        function_declaration = true,    -- the def's own name
        dot_index_expression = 1,       -- `t.NAME` — the KEY only
        method_index_expression = 1,    -- `t:NAME`
    },
    -- FIELD ALIAS (CART-0237): `local f = mod.field`, the sibling of import_bind. The
    -- import binds a MODULE to a local; this binds one of its MEMBERS, and a later bare
    -- `f()` is then a call into that module — evidence from the caller's own file, which
    -- beats any corpus-wide name match. Returns (recv, member) or nil.
    -- Single-segment base only: `a.b.c` is a chain whose root type we do not know here,
    -- and the require-alias map is keyed on one name.
    field_alias = function (valn, src)
        if valn:type() ~= 'dot_index_expression' then return nil end
        local b, f = valn:named_child(0), valn:named_child(1)
        if not (b and f and b:type() == 'identifier' and f:type() == 'identifier') then
            return nil
        end
        return node_text(b, src), node_text(f, src)
    end,
    -- `require "x"` / `local x = require "x"`: module -> file
    import_call = 'require',
    resolve_import = function (mod, files, from, root)
        local slashed = mod:gsub('%.', '/')
        for _, cand in ipairs({ slashed .. '.lua', slashed .. '/init.lua', mod .. '.lua' }) do
            if files[cand] then return cand end
        end
        -- nvim-plugin repo shape: the package lives under lua/ (require
        -- 'foo.bar' → lua/foo/bar.lua) — marker-gated, so a non-nvim corpus
        -- without a lua/ layout is unaffected
        if type(root) == 'string' and PKGROOT and nvim_lua_root(root, files) then
            -- the ROOT and the index filename both come from the declaration; the
            -- literal 'lua/' used to sit here as a second copy of package_root,
            -- which the rule-consumption audit cannot catch (the field IS read —
            -- just somewhere else)
            local pre = PKGROOT .. '/'
            for _, cand in ipairs({ pre .. slashed .. '.lua',
                pre .. slashed .. '/' .. (NVIMIDX or 'init.lua') }) do
                if files[cand] then return cand end
            end
        end
        -- FACTORIO-ONLY semantics (stock lua require is package.path
        -- based — dir-relative matching elsewhere would be a GUESS,
        -- exactly what the self oracle exists to confirm instead; the
        -- self_spec caught the over-reach): factorio resolves requires
        -- relative to the CURRENT FILE's directory (bnw's
        -- migrations/lib/ is the proof), and in a multi-project root
        -- the project dir prefixes mod-root-relative requires (SE's
        -- require("scripts.zone") = space-exploration/scripts/zone.lua)
        if from and type(root) == 'string'
            and next(factorio_mods(root, files)) then
            local dir = from:match('^(.*)/[^/]*$')
            local pre = from:match('^([^/]+)/')
            local tries = {}
            if dir then
                tries[#tries + 1] = dir .. '/' .. slashed .. '.lua'
                tries[#tries + 1] = dir .. '/' .. slashed .. '/init.lua'
            end
            if pre and pre ~= dir then
                tries[#tries + 1] = pre .. '/' .. slashed .. '.lua'
                tries[#tries + 1] = pre .. '/' .. slashed .. '/init.lua'
            end
            for _, cand in ipairs(tries) do
                if files[cand] then return cand end
            end
        end
        -- factorio cross-mod require: __name__/path or __name__.dotted
        -- — the DECLARED cross-project import (cross-project layer 1).
        -- The FORM comes from the ecosystem spec, not a second copy of it: this
        -- line held an inline duplicate of require_form.pattern, which
        -- tools/specaudit.lua flagged as a declared rule nothing reads. The
        -- target dir comes from manifest identity; __base__/__core__ (engine
        -- data, not in corpus) stay unresolved, honest.
        -- NB `local a, b = cond and f()` truncates f() to ONE value, so the
        -- guard cannot live in the expression — `rest` would always be nil
        local mn, rest
        if REQFORM then mn, rest = mod:match(REQFORM.pattern) end
        if mn and type(root) == 'string' then
            local dir = factorio_mods(root, files)[mn]
            if dir then
                local pre = dir == '' and '' or dir .. '/'
                local rs = rest:gsub('%.', '/')
                for _, cand in ipairs({ pre .. rest, pre .. rs .. '.lua',
                    pre .. rs .. '/init.lua' }) do
                    if files[cand] then return cand end
                end
            end
        end
    end,
    -- which LOCAL names this import: `local util = require 'x'`
    -- binds util (positional in multi-assignments; nil when unclear)
    -- (CART-1406) what a member call's RECEIVER holds where it is a module — { mod = name } | { call = callee node } | nil
    -- — and what a function RETURNS so: the loader chain `require('x').load().f()`, `local A = A_(); A.f()` (LV above)
    receiver_value = function (calln, src, sm)
        LV.sm = sm
        local nm = calln:field('name')[1]
        if not nm then return nil end
        local t = nm:type()
        if t ~= 'dot_index_expression' and t ~= 'method_index_expression' then return nil end
        local v = LV.value(nm:field('table')[1], src, 0, {})
        return v ~= LV.NIL and v or nil
    end,
    -- (CART-2158) an identifier ARGUMENT's module — LV.arg_module — and a function that fills a BASIS table from a parameter
    arg_value = function (a, src, sm)
        LV.sm = sm
        return LV.arg_module(a, src)
    end,
    basis_of = function (defn, src, sm)
        LV.sm = sm
        local t = defn:type()
        if t ~= 'function_declaration' and t ~= 'function_definition' then return nil end
        return LV.basis(defn, src)
    end,
    fn_returns = function (defn, src, sm)
        LV.sm = sm
        local t = defn:type()
        if t ~= 'function_declaration' and t ~= 'function_definition' then return nil end
        return LV.returns(defn, src)
    end,
    import_bind = function (calln, src)
        local el = calln:parent()
        if not el or el:type() ~= 'expression_list' then return nil end
        local as = el:parent()
        if not as or as:type() ~= 'assignment_statement' then return nil end
        local vl
        for _, c in inext, as, -1 do
            if c:type() == 'variable_list' then vl = c break end
        end
        if not vl then return nil end
        local vi, i = 0, 0
        for _, c in inext, el, -1 do
            if c:named() then
                i = i + 1
                if c:equal(calln) then vi = i end
            end
        end
        i = 0
        for _, c in inext, vl, -1 do
            if c:named() then
                i = i + 1
                if i == vi then
                    local n = node_text(c, src)
                    return n:match('^[%w_]+$') and n or nil
                end
            end
        end
    end,
    -- how an extracted helper and its call are WRITTEN (CART-2096: extract.plan's text, moved here verbatim — the
    -- spelling is the language's, and a language that declares none is refused by name)
    extract_helper = {
        fn = function (base, name, params, body, returns)
            local out = { ('%slocal function %s(%s)'):format(base, name, table.concat(params, ', ')) }
            for _, l in ipairs(body) do out[#out + 1] = l end
            if #returns > 0 then out[#out + 1] = ('%s    return %s'):format(base, table.concat(returns, ', ')) end
            out[#out + 1] = base .. 'end'
            return out
        end,
        call = function (indent, name, params, returns, reassigned)
            if #returns == 0 then return ('%s%s(%s)'):format(indent, name, table.concat(params, ', ')) end
            if reassigned then
                return ('%s%s = %s(%s)'):format(indent, table.concat(returns, ', '), name, table.concat(params, ', '))
            end
            return ('%slocal %s = %s(%s)'):format(indent, table.concat(returns, ', '), name, table.concat(params, ', '))
        end,
    },
    -- what a NEW import of `dest` looks like here, and the alias it
    -- introduces — the write side of the wiring the verbs disclose
    import_line = function (dest, ctx)
        -- ★ THE PACKAGE ROOT IS NOT PART OF THE MODULE PATH (CART-0917). Strip it
        -- through the SAME declaration and the SAME marker gate the resolver uses
        -- above — a literal 'lua/' here would be the second copy of the
        -- declaration that this file's line 829 comment says not to write.
        local rel = dest
        if ctx and type(ctx.root) == 'string' and ctx.files and PKGROOT
            and nvim_lua_root(ctx.root, ctx.files) then
            rel = rel:gsub('^' .. PKGROOT:gsub('%p', '%%%0') .. '/', '')
        end
        local mod = rel:gsub('%.lua$', ''):gsub('/init$', ''):gsub('/', '.')
        local alias = dest:match('([%w_]+)%.lua$')
        if alias == 'init' then alias = dest:match('([%w_]+)/init%.lua$') end
        if not alias then return nil end
        return ('local %s = require \'%s\''):format(alias, mod), alias
    end,
    -- lines that ARE imports (placement: a new one goes after the last)
    import_pats = { '^local%s+[%w_,%s]-=%s*require%f[%W]', '^require%f[%W]' },
    -- ★ A RECEIVER THAT IS A STRING BY SYNTAX (CART-1062): `('%s'):format(x)`, `('a' .. b):gsub(…)`,
    -- `tostring(x):sub(1)`. Lua's `(s):m(…)` IS `string.m(s, …)` for a string s, so the call is the stdlib's and no
    -- project function can be its target. MEASURED on this repo: 4,624 of the calls to the six method names the
    -- name-match fabricated (format 4,330) have a parenthesized string-literal receiver, and every one of them had
    -- resolved into a project def (terraform's FUNCS.format, hazard.lua's string-API delegates, algebra's M.rep).
    -- A LANGUAGE FACT, declared here: which expressions are strings (a literal, a `..` concatenation, and the
    -- builtins below that return one).
    -- …and (CART-1150) a LOCAL that is only ever assigned string expressions, or a string method called on one
    string_receiver = function (namen, src, mem, profile)
        if not namen then return false end
        -- a method no string has: only a LITERAL-shaped receiver is worth a look (it is then a runtime error, but a
        -- string one: `('x'):foo()` still reaches no project def) — and for a NAME receiver, nothing at all
        if mem and not STRING_LIB[mem] then
            local r0 = namen:named_child(0)
            local t0 = r0 and r0:type()
            if t0 ~= 'string' and t0 ~= 'parenthesized_expression' then return false end
        end
        if namen:type() ~= 'method_index_expression' then return false end
        local r = namen:named_child(0)
        -- ★ ONLY A STRING-LIBRARY METHOD CAN BE A STRING'S: `frame:SetPoint()` is never string.SetPoint, so its receiver
        -- is not worth typing. Without this guard the declaration search ran for every method call on a name, and
        -- WoW's huge top-level chunks made it quadratic: extraction +32% there (131.6 -> 173.9 s) for +137 calls.
        local m = namen:field('method')[1]
        if r and r:type() ~= 'string' and r:type() ~= 'parenthesized_expression' and r:type() ~= 'function_call'
            and not (m and STRING_LIB[node_text(m, src)]) then
            return false
        end
        -- one verdict per DECLARATION per file: a big scope is scanned once, not once per method call in it
        if STRING_CACHE.src ~= src or STRING_CACHE.seen.profile ~= profile then
            STRING_CACHE.src, STRING_CACHE.seen = src, { profile = profile }
        end
        return stringish(r, src, 0, STRING_CACHE.seen) == true
    end,
    -- ★ A STRING-LIBRARY METHOD ON AN UNTYPED RECEIVER HAS TWO OWNERS (CART-1150, the sizing probe): the string
    -- library AND whatever project def shares the name — hazard.lua deliberately gives its objects the string API, so
    -- 301 of 315 parameter receivers were string-OR-hazard by their own requirement sets. The resolver refuses such a
    -- call as ambiguous (rule `vocab`, the project candidates named) instead of tail-matching the project def. A
    -- receiver the string_receiver rule TYPED was keyed `string.*` before resolution and never reaches this.
    method_vocab = STRING_LIB,
    -- THE REBIND AND THE EXPORT a move writes when a LOCAL it takes is still called by name in its old file
    -- (CART-1146): the new home exports it, the old one binds the name again where the definition was
    local_bind = function (name, expr) return ('local %s = %s'):format(name, expr) end,
    member_export = function (tbl, name) return ('%s.%s = %s'):format(tbl, name, name) end,
    -- the alias a line binds when it is ONE import and nothing else (`local X = require 'm'`, any indentation),
    -- else nil: a dead one may be removed or replaced whole (CART-1147), anything richer is left alone
    import_alias = function (line)
        return line:match("^%s*local%s+([%a_][%w_]*)%s*=%s*require%s*%(?%s*['\"][^'\"]+['\"]%s*%)?%s*$")
    end,
    -- THE MODULE IDIOM, read side (CART-0542): which file-local name this file
    -- binds as its module table. Answered from the file's own LINES, and
    -- deliberately STRICTLY: the trailing `return X` and a bare `local X = {}`
    -- must BOTH be present. A file that builds its export some other way
    -- (`return { helper = helper }`, a table literal with fields, a
    -- setmetatable) gets nil, and every caller of this hook treats nil as "do
    -- not write" -- so the strictness fails toward disclosure, never toward a
    -- guessed prologue.
    module_table = function (lines) return module_table_name(lines) end,
    -- ★ A MEMBER THE MODULE TABLE HOLDS, WHATEVER ITS VALUE (CART-1888): `M.load = validity.memo { … }` mints no def —
    -- the value is a callable table, not a function — so a spec's runtime patch `pm.load = function … end` (pm the
    -- required module) was the only `load` the name join knew, and 25 product calls joined into the test. The names the
    -- file assigns into its module table at the top level -> module node `mfld`; drop_overrides counts them as declared
    module_fields = function (tsroot, src, lines)
        local mt = module_table_name(lines)
        if not mt then return nil end
        local out
        for _, st in tsutil.inamed, tsroot, -1 do
            if st:type() == 'assignment_statement' then
                local vl = st:named_child(0)
                for _, v in tsutil.inamed, vl or st, -1 do
                    if v:type() == 'dot_index_expression' then
                        local t, f = v:field('table')[1], v:field('field')[1]
                        if t and f and t:type() == 'identifier' and node_text(t, src) == mt then
                            out = out or {}; out[#out + 1] = node_text(f, src)
                        end
                    end
                end
            end
        end
        if out then table.sort(out) end
        return out
    end,
    -- ★ A MODULE MEMBER ASSIGNED FROM A CALL IS AN INSTANCE OF THAT CALL'S FACTORY (CART-1115, the user's ruling: "a load
    -- is like a template instantiation"). `M.load = validity.memo { … }` minted no def, so `pm.load(…)` and
    -- `require('…profile').load(…)` reached nothing (39 call sites on lua/). Each top-level `MT.x = F(args)` into the
    -- module table — ONE target, ONE value, the value a call — is returned as { member, name = 'MT.x', target, stmt,
    -- call, callee, args } (tree nodes; extraction turns them into an instance node and its `inst` link). Behaviour is not
    -- decided here: it comes from specializing F's returned closure ON DEMAND.
    module_instances = function (tsroot, src, lines)
        local mt = module_table_name(lines)
        if not mt then return nil end
        local out
        for _, st in tsutil.inamed, tsroot, -1 do
            if st:type() == 'assignment_statement' then
                local vl, el = st:named_child(0), st:named_child(1)
                if vl and el and vl:type() == 'variable_list' and el:type() == 'expression_list'
                    and vl:named_child_count() == 1 and el:named_child_count() == 1 then
                    local v, call = vl:named_child(0), el:named_child(0)
                    local t, f = v:field('table')[1], v:field('field')[1]
                    if v:type() == 'dot_index_expression' and call:type() == 'function_call'
                        and t and f and t:type() == 'identifier' and node_text(t, src) == mt then
                        local callee, an = call:field('name')[1], call:field('arguments')[1]
                        local args = {}
                        for _, a in tsutil.inamed, an or call, -1 do
                            if an and a:type() ~= 'comment' then args[#args + 1] = a end
                        end
                        local member = node_text(f, src)
                        out = out or {}
                        out[#out + 1] = { member = member, name = mt .. '.' .. member, target = v, stmt = st, call = call,
                            callee = callee and node_text(callee, src) or nil, args = args }
                    end
                end
            end
        end
        return out
    end,
    -- ★ A MODULE MEMBER ASSIGNED FROM ANOTHER TABLE'S FIELD IS A RE-EXPORT (CART-1149). `M.term = erllit.term` minted no
    -- def, so xmppspec's own `M.term(…)` was refused ambiguous among four `term`s and callers through the module reached
    -- nothing — the field-read sibling of module_instances' call. Each top-level `MT.k = A.j` into the module table — ONE
    -- target, ONE value, A a plain identifier other than MT — is returned as { member = k, recv = A, field = j, value }
    -- (`value` the tree node, whose root key decides which binding of A it reads); extraction records them on the module
    -- node (`reexp`) and the reexport pass follows A's binding to j's def.
    module_reexports = function (tsroot, src, lines)
        local mt = module_table_name(lines)
        if not mt then return nil end
        local out
        for _, st in tsutil.inamed, tsroot, -1 do
            if st:type() == 'assignment_statement' then
                local vl, el = st:named_child(0), st:named_child(1)
                if vl and el and vl:type() == 'variable_list' and el:type() == 'expression_list'
                    and vl:named_child_count() == 1 and el:named_child_count() == 1 then
                    local v, val = vl:named_child(0), el:named_child(0)
                    local t, f = v:field('table')[1], v:field('field')[1]
                    local vt, vf = val:field('table')[1], val:field('field')[1]
                    if v:type() == 'dot_index_expression' and val:type() == 'dot_index_expression'
                        and t and f and t:type() == 'identifier' and node_text(t, src) == mt
                        and vt and vf and vt:type() == 'identifier' and node_text(vt, src) ~= mt then
                        out = out or {}
                        out[#out + 1] = { member = node_text(f, src), recv = node_text(vt, src), field = node_text(vf, src),
                            value = val }
                    end
                end
            end
        end
        return out and { tbl = mt, list = out } or nil
    end,
    -- ★ A DEF ASSIGNED INTO A FOREIGN METATABLE IS A RUNTIME PATCH, NOT A MEMBER (CART-1888). tests/treewalk_spec.lua's
    -- `local idx = getmetatable(root).__index; idx.named_child = function … end` instruments TSNode, and the name join read
    -- it as THE `named_child` def: 78 product `x:named_child(i)` calls joined into the test. A function assigned into a
    -- table whose root is a local bound to `getmetatable(…)` (indexed or not) — the nearest binding before the statement,
    -- in any enclosing block — is marked an override: kept as a node, left out of the name indexes
    def_patch = function (defn, src)
        local el = defn:parent()
        local asg = el and el:parent()
        if not (asg and asg:type() == 'assignment_statement') then return nil end
        local vl = asg:named_child(0)
        local var = vl and vl:named_child(0)
        local t = var
        while t and (t:type() == 'dot_index_expression' or t:type() == 'method_index_expression'
            or t:type() == 'bracket_index_expression') do t = t:field('table')[1] end
        if not (t and t ~= var and t:type() == 'identifier') then return nil end
        local name = node_text(t, src)
        local function getmeta(e)
            while e and (e:type() == 'dot_index_expression' or e:type() == 'bracket_index_expression') do e = e:field('table')[1] end
            if not (e and e:type() == 'function_call') then return false end
            local callee = e:field('name')[1]
            local cn = callee and node_text(callee, src)
            return cn == 'getmetatable' or cn == 'debug.getmetatable'
        end
        local stmt = asg
        while stmt do
            local blk = stmt:parent()
            if not blk then return nil end
            local before = {}
            for _, c in tsutil.inamed, blk, -1 do
                if c:id() == stmt:id() then break end
                before[#before + 1] = c
            end
            for k = #before, 1, -1 do
                local c = before[k]
                if c:type() == 'variable_declaration' then
                    local a = c:named_child(0)
                    local names, vals = a and a:named_child(0), a and a:named_child(1)
                    local i = 0
                    for _, nm in tsutil.inamed, names or c, -1 do
                        i = i + 1
                        if nm:type() == 'identifier' and node_text(nm, src) == name then
                            return getmeta(vals and vals:named_child(i - 1)) or nil
                        end
                    end
                end
            end
            stmt = blk
        end
        return nil
    end,
    -- (CART-2141) a file ending in `return { k = f, … }` names each export as exactly as `M.k`: key -> the local def it
    -- names — an identifier value names that local, a function literal the field def minted under the key. Any other
    -- field (a computed key, a call, a nested table) is left out; a chunk ending otherwise answers nil
    module_literal = function (tsroot, src)
        local last
        for _, c in tsutil.inamed, tsroot, -1 do if c:type() ~= 'comment' then last = c end end
        if not (last and last:type() == 'return_statement') then return nil end
        local el = last:named_child(0)
        local e = el and (el:type() == 'expression_list' and el:named_child_count() == 1 and el:named_child(0) or el)
        if not (e and e:type() == 'table_constructor') then return nil end
        local out, any = {}, false
        for _, f in tsutil.inamed, e, -1 do
            if f:type() == 'field' then
                local k, v = f:field('name')[1], f:field('value')[1]
                if k and v and k:type() == 'identifier' then
                    local key = node_text(k, src)
                    if v:type() == 'identifier' then out[key] = node_text(v, src); any = true
                    elseif v:type() == 'function_definition' then out[key] = key; any = true end
                end
            end
        end
        return any and out or nil
    end,
    -- RE-EXPORT ALT KEYS (CART-0612). `M.dir = dir_of` is an EXPORT written as an
    -- assignment of an existing local, and the `functions` query cannot see it: its
    -- assignment pattern requires `value: (function_definition)`, and a bare
    -- identifier RHS contains none. So `M.dir` existed nowhere, the name `dir` was
    -- workspace-unique somewhere ELSE (transport.lua's `S.dir`), and three
    -- `fb.dir(...)` calls resolved confidently into the wrong module.
    --
    -- ★ THE FIX IS A KEY, NOT A NODE. `dir_of` already has a def node; the
    -- assignment says that node ALSO answers to `M.dir`. Minting a second node
    -- would add a body-less def, inflate the node count on every corpus, and give
    -- the name index a new fabrication candidate. alt_keys is exactly the
    -- mechanism for "one def, another exact key" and is already persisted on the
    -- node (n.altkeys) so relink and the parallel path agree.
    --
    -- GATED ON THE MODULE TABLE, which is what keeps it from firing on every
    -- `cfg.x = y` in the corpus: the receiver must be THIS FILE'S OWN module
    -- table, read by the same strict predicate the write side uses. A file whose
    -- export idiom we do not recognise gets nil and no keys — absence, not a guess.
    -- (The mirror case, an assignment to somebody ELSE'S imported table, is
    -- CART-0616 and is deliberately NOT handled here: that one must LOSE a global
    -- key, and taking one away is a different risk from adding one.)
    alt_keys = function (name, defn, src)
        if name:find('.', 1, true) then return {} end -- already dotted
        local out = {}
        for _, k in ipairs(reexports(src)[name] or {}) do
            -- ⚠ NEVER RE-REGISTER THE DEF'S OWN NAME. `exports.handler = handler`
            -- is the common re-export spelling, and there the bare member name IS
            -- the def's name — adding it as an alt key files the same node into
            -- exact[] twice, which double-counts its occurrences and made a
            -- definition-side member key read as a second reference (the exact
            -- defect CART-0529 removed, reintroduced from the other end).
            if k ~= name then out[#out + 1] = k end
        end
        return out
    end,
    -- ...and the write side: the prologue and epilogue a NEW file must carry to
    -- bind the same name, so an extracted module LOADS instead of raising
    -- "attempt to index global 'M' (a nil value)" on first require.
    module_scaffold = function (name)
        return { ('local %s = {}'):format(name), '' },
            { ('return %s'):format(name) }
    end,
    litdata_types = { table_constructor = true },
    -- a BARE call reaches a bare name only: Lua has no implicit receiver, so `tonumber(x)` is never some file's
    -- `T.tonumber` (the resolver's tail join otherwise links it there, CART-1487)
    bare_calls_bind_bare = true,
    -- a BARE name its site binds — a parameter, a local value — is THAT binding, never another file's definition of the
    -- name (CART-1651: transport's `local kind = M.kinds[k]; kind(e)` had been linked to oraclejoin's `local function
    -- kind`). The scope model names the binder; one marked `byname` (a forward declaration, a same-name field alias)
    -- still resolves by name
    bound_names_shadow = true,
    -- a table constructor's bare KEY (`{ k = 2 }`) is a literal, not a read of k; `{ [a] = 3 }` is (CART-0403)
    nonread_fields = { field = 'name' },
    -- a MEMBER name reads no variable: lua's variables (locals, globals) are bare names, so `Log.debug_log` and
    -- `storage.x.space_collision_layer` are table fields, never data.lua's globals of that spelling — except through the
    -- global table, `_G.x` (CART-1116). `receiver` = the index expression's receiver field
    member_reads_no_var = { receiver = 'table', global_table = '_G' },
    -- and the converse (CART-2128): a bare name FREE at its site — no binder in any enclosing scope — is a global, so it
    -- never reaches a def whose syntax made it a LOCAL (exported_def -> false: `local function f`, `local f = function`).
    -- The function-level picks could not see blocks: a call after `if … local function h … end` reached that h, as did
    -- `later()` called before its `local function later` and `lv()` inside `local lv = function () return lv() end`.
    -- Needs the scope model (a cb on every bare call, which bound_names_shadow's spec computes) and exported_def's
    -- meaning here; go's `exported = false` is a lowercase name, visible package-wide, so go does not declare it.
    free_names_skip_locals = true,
    -- a statement directly in a `return function (…) … end` wrapper: an INSTALLER part's body, which is its module scope
    -- (CART-1497 — its `local key = SHARED.key` aliases are recorded like a file's own)
    installer_scope = function (defn)
        local b = defn:parent()
        local f = b and b:parent()
        local e = f and f:parent()
        local r = e and e:parent()
        local c = r and r:parent()
        return (b and b:type() == 'block' and f:type() == 'function_definition' and e and e:type() == 'expression_list'
            and r and r:type() == 'return_statement' and c and c:type() == 'chunk') or false
    end,
    -- `x:f()` passes x as the first argument: its target is a method (`T:f` or a first parameter `self`), never a
    -- plain function of the same name (CART-1491)
    colon_calls_pass_self = true,
    -- a function that only DECLARES (an empty body in a `---@meta` file): its effects are the native implementation's
    declaration = lua_declaration,
    -- a string literal node's VALUE, escapes decoded; nil where the escape's meaning is the version's (CART-2026 / 2027)
    string_value = lua_string_value,
    -- does the text COMPILE (CART-1559: a parse accepts 61 upvalues, the compiler does not) — under the analysed code's
    -- OWN Lua version (CART-2000), lua_compiles: true | false, why | nil, why (no oracle for that version)
    compiles = lua_compiles,
    -- the identifiers spelled with a word the profile's Lua version reserves (CART-1012: version-sensitive, distilled)
    reserved_uses = lua_reserved_uses,
    -- a table whose __index requires `<prefix> .. key` is a module namespace (CART-1619)
    scan_imports = lua_lazy_imports,
    module_meta = lua_module_meta, -- a global lazy namespace / the module's __call (CART-1619)
    -- stdlib receivers must not tail-match a project def: string.format
    -- would otherwise link to the one module that defines M.format
    stdlib_prefixes = { 'string.', 'table.', 'math.', 'os.', 'io.',
        'coroutine.', 'debug.', 'bit.', 'jit.', 'ffi.', 'vim.' },
    -- what a builtin CALL costs, for loopcost (CART-1057): an entry per spelled name, each cited;
    -- a call with no entry and no graph node is a HOLE, never a zero (spec/lua_costs.lua)
    call_costs = require 'cartograph.spec.lua_costs',
    -- the calls that ADD a slot to a table or REMOVE one, for retained.lua: `{ [spelled name] = the
    -- container's argument position }`. `wipe`/`table.wipe` are WoW's, `table.clear` is LuaJIT's
    -- (require 'table.clear'); `table.insert` of any arity adds one element.
    -- effects that are IDEMPOTENT: once has the effect of twice (redundancy.lua). A premise that PRODUCES
    -- "hoist it" / "delete it" suggestions, so each entry is MEASURED and cites it. `arg` = the argument that
    -- names what is established (the fact is the step plus that argument).
    -- calls that return the SAME value for the same arguments within one run (redundancy.lua's closed arguments):
    -- a premise that MERGES facts across sites (produces suggestions), so each is cited. Not vim.fn.tempname,
    -- which returns a new name per call.
    deterministic_calls = {
        ['vim.fn.expand'] = 'expands `~` and $VARS from an environment fixed for the process',
        ['vim.fn.stdpath'] = 'a fixed directory per kind for the process',
        ['vim.fn.fnamemodify'] = 'a pure string transform of its arguments (for a fixed cwd)',
        ['vim.fs.joinpath'] = 'a pure string join',
    },
    -- calls that READ state and change nothing (hoistsetup.lua may delete a guard `if` whose condition only calls
    -- these, or deterministic_calls): a premise that PRODUCES an edit, so each is cited
    effect_free_calls = {
        ['vim.fn.isdirectory'] = ':help isdirectory() — returns whether a directory exists; no side effect',
        ['vim.fn.filereadable'] = ':help filereadable() — returns whether a file is readable; no side effect',
        ['os.getenv'] = 'Lua 5.1 manual §5.8: returns the value of an environment variable',
        ['vim.o.runtimepath:find'] = 'string.find on the option\'s current value (Lua 5.1 manual §5.4.1): a pure search',
    },
    -- calls that NEED a fact established first (redundancy.lua's missing half): `lang` = the argument naming the
    -- language, `step` = the FAMILY (idempotent_steps' `family`) any spelling of which satisfies the need. A need PRODUCES a finding (the safe
    -- direction), and each is cited. `pcall(f, ...)` of one of these needs it too (the argument shifts by one).
    needs_facts = {
        ['vim.treesitter.get_string_parser'] = { lang = 2, step = 'runtimepath',
            src = 'measured 2026-09-25, nvim 0.11.5 -u NONE: raises for a non-bundled language until its parser dir is on the runtimepath' },
        ['vim.treesitter.get_parser'] = { lang = 2, step = 'runtimepath', src = 'as get_string_parser (the same loader)' },
        ['vim.treesitter.language.add'] = { lang = 1, step = 'runtimepath',
            src = 'measured 2026-09-25, nvim 0.11.5: returns nil (does NOT raise) for a non-bundled language without its parser dir' },
    },
    -- the parsers nvim SHIPS (no setup needed): a need for one of these is no need. It SUPPRESSES findings, so it is
    -- measured, not recalled.
    bundled_parsers = { c = true, lua = true, vim = true, vimdoc = true, query = true, markdown = true, markdown_inline = true,
        src = 'measured 2026-09-25, nvim 0.11.5 -u NONE --noplugin: exactly these seven load; bash/python/js/cpp/php/scheme/rust/haskell do not' },
    idempotent_steps = {
        -- `family`: what the step establishes, for a NEED to match any spelling of it (needs_facts name families)
        ['vim.opt.rtp:append'] = { arg = 1, family = 'runtimepath', src = 'measured 2026-09-25, nvim 0.11.5: two appends of one dir leave one runtimepath entry' },
        ['vim.opt.runtimepath:append'] = { arg = 1, family = 'runtimepath', src = 'as vim.opt.rtp:append (the same option)' },
        ['vim.opt.rtp:prepend'] = { arg = 1, family = 'runtimepath', src = 'runtimepath denies duplicates (as :append, measured there)' },
        ['vim.opt.runtimepath:prepend'] = { arg = 1, family = 'runtimepath', src = 'as vim.opt.rtp:prepend (the same option)' },
        ['vim.treesitter.language.add'] = { arg = 1, family = 'treesitter-language', src = 'measured 2026-09-25, nvim 0.11.5: a second add of a loaded language succeeds' },
    },
    container_ops = {
        grow = { ['table.insert'] = 1, rawset = 1 },
        shrink = { ['table.remove'] = 1, wipe = 1, ['table.wipe'] = 1, ['table.clear'] = 1 },
    },
    -- how far a PATTERN can backtrack (an upper bound, a hole in loopcost; spec/lua_patterns.lua)
    pattern_degree = require('cartograph.spec.lua_patterns').degree,
    -- a short string literal's source text -> its value, before a pattern is measured
    unescape = require('cartograph.spec.lua_patterns').unescape,
    -- load-time side effects (ported from the retired lua-ls --graph
    -- CLI): assigning a global, mutating a global-rooted table
    -- (function table.x() included), or a bare call at the top
    -- level. Feeds sideeffect-vs-deadimport classification and the
    -- move verbs' load-order hazard.
    module_effects = function (root, src)
        local locals = {}
        local function collect_names(vl)
            for _, v in inext, vl, -1 do
                if v:named() then
                    local n = node_text(v, src)
                    locals[n:match('^[%w_]+') or n] = true
                end
            end
        end
        for _, stmt in inext, root, -1 do
            local t = stmt:type()
            if t == 'variable_declaration' then
                for _, c in inext, stmt, -1 do
                    if c:type() == 'assignment_statement' then
                        for _, vl in inext, c, -1 do
                            if vl:type() == 'variable_list' then
                                collect_names(vl)
                            end
                        end
                    end
                end
            elseif t == 'function_declaration' then
                local islocal = false
                for _, c in inext, stmt, -1 do
                    if c:type() == 'local' then islocal = true end
                end
                if islocal then
                    local nm = stmt:field('name')[1]
                    if nm then
                        locals[node_text(nm, src)] = true
                    end
                end
            end
        end
        for _, stmt in inext, root, -1 do
            local t = stmt:type()
            if t == 'function_call' then
                return true -- a bare call runs at load time
            elseif t == 'assignment_statement' then
                for _, vl in inext, stmt, -1 do
                    if vl:type() == 'variable_list' then
                        for _, v in inext, vl, -1 do
                            if v:named() then
                                local rootname = node_text(v, src):match('^[%w_]+')
                                if rootname and not locals[rootname] then
                                    return true -- global(-rooted) write
                                end
                            end
                        end
                    end
                end
            elseif t == 'function_declaration' then
                local islocal = false
                for _, c in inext, stmt, -1 do
                    if c:type() == 'local' then islocal = true end
                end
                if not islocal then
                    local nm = stmt:field('name')[1]
                    local rootname = nm and node_text(nm, src):match('^[%w_]+')
                    if rootname and not locals[rootname] then
                        return true -- global fn / global-rooted method
                    end
                end
            end
        end
    end,
}
