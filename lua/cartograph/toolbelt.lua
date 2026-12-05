-- cartograph.toolbelt — NAMED TACTICS, discovered from lua/cartograph/tactics/, each carrying the EXAMPLES that
-- explain it and test it (CART-1152's follow-on).
--
-- USER (2026-09-28): "I think we can now create a toolbelt of tactics" · "We can always parse the lua when we need it
-- as data" · "Recording the discoveries was there because we had no way to record the tactic concept" · "an example
-- (or several) can be a part of it, which explains usage and works also as a test".
--
-- So an entry is a PLAIN LUA FILE (its source is its serialized form — lift it with qlower when it is needed as data)
-- and there is NO CENTRAL LIST: dropping a file into tactics/ adds a tactic, which lets parallel sessions add their own
-- without sharing a registry. Two kinds:
--   write      a tactic TERM over write verbs:  build(params) -> term, run by tactic.run (forward recovery, stops only
--              on a decision), optionally accepted by the entry's `oracle`
--   discovery  a FINDING kept as the procedure that produced it: measure(store, params) -> value, and claim(value) ->
--              ok, why. The prose that used to record a discovery now points here; re-running says whether it still
--              holds. `measures` names the ticket whose claim it tracks.
-- Every entry carries `examples` = { { name, files, params(store) -> params, expect } }: the usage documentation, and
-- the toolbelt fence runs every one. An example's `expect` is checked against the run's result:
--   write:      { status = 'done' | 'stopped' | ..., applied = n?, check = fn(root, result) -> ok, why }
--   discovery:  { holds = true | false, check = fn(value) -> ok, why }
-- An entry that EXECUTES declares it (CART-1915): `executes = { 'lua' }`, `{ 'process' }` or both — it runs Lua that is
-- not cartograph's own (a caller's workload, the tree's functions compiled and called, a tree file), or starts a process
-- (the tree's specs, a compiler, git). A read-only host refuses a declared executor before it runs, and traps the doors
-- of an undeclared one while it runs (cartograph.doors). The declaration is PINNED by the toolbelt fence: every example
-- runs with those doors recorded, and what an entry opens must be what it declares.
local M = {}

local REQUIRED = { name = 'string', kind = 'string', summary = 'string', examples = 'table' }
local KINDS = { write = true, discovery = true }
local TAG = '^[a-z][a-z0-9-]*$'
local EXECUTES = { lua = true, process = true }
M.EXECUTES = EXECUTES

--- the BUILT-IN directory, derived from this module's own path
local function dir()
    local here = debug.getinfo(1, 'S').source:gsub('^@', '')
    return (here:gsub('toolbelt%.lua$', 'tactics'))
end
M.builtin_dir = dir

--- ★ THE PROJECT'S OWN TACTICS: `<root>/.cartograph/tactics/`. USER (2026-09-28): a tactic "can be created
--- project-local and then promoted". A session learns into the analysed project (contained, journaled, undoable);
--- promotion into the built-in toolbelt is a separate, reviewed act (the promote-tactic entry).
function M.project_dir(root) return root and (root .. '/.cartograph/tactics') or nil end

--- ★ THE USER'S OWN TACTICS (CART-1448): `<stdpath config>/cartograph/tactics/` — every project of this user, between
--- the built-in toolbelt and a project's own. A function, so a caller (a spec) may point it elsewhere.
function M.user_dir() return vim.fn.stdpath('config') .. '/cartograph/tactics' end

local function slurp(path) local fd = io.open(path); if not fd then return nil end; local x = fd:read('a'); fd:close(); return x end

--- ★ WHERE TACTICS COME FROM, AS A NAMESPACE (CART-1160 step 4): the built-in directory mounted at `tactics`, and a
--- project's `.cartograph/tactics/` UNIONED after it — two mounts and a precedence, not two hard-wired scans. `d`
--- confines it to one directory (a single mount). -> namespace value; each target is { dir, scope }
function M.namespace(d, root)
    local namespace = require 'cartograph.namespace'
    local ns = namespace.empty()
    if d then return (namespace.mount(ns, 'tactics', { dir = d, scope = 'given' })) end
    ns = namespace.mount(ns, 'tactics', { dir = dir(), scope = 'built-in' })
    -- (the USER mount, unioned after the built-in and before the project: the same rule as a project's — a name it
    -- shares with an earlier layer is a promoted copy when identical, else a DECISION or a pinned override)
    local ud = M.user_dir()
    if ud and vim.fn.isdirectory(ud) == 1 then
        ns = namespace.mount(ns, 'tactics', { dir = ud, scope = 'user' }, { union = 'after' })
    end
    local pd = M.project_dir(root)
    if pd and vim.fn.isdirectory(pd) == 1 then
        ns = namespace.mount(ns, 'tactics', { dir = pd, scope = 'project' }, { union = 'after' })
    end
    return ns
end

--- every entry file, by name -> path. No central list: the mounted directories ARE the list, read in the union's
--- precedence order (the first layer holding a name provides it).
--- ⚠ A NAME IN TWO LAYERS: byte-identical is a PROMOTED copy (the earlier layer wins, noted); different is a DECISION
--- — a project tactic never silently shadows a built-in one. ★ OVERRIDING IS AN EXPLICIT USER CHOICE, CONTENT-HASHED
--- (USER 2026-09-28): the choice lives in the user's SCOPED config, never in the analysed tree (the tree may select,
--- never supply — a project file cannot grant itself precedence), and it pins BOTH texts:
---   setup{ scoped = { ['<root>'] = { tactic_overrides = { ['<name>'] = { use = 'sha256:<project file>', over = 'sha256:<built-in>' } } } } }
--- Either side changing voids it: the choice was made about THAT pair, and a built-in that moved on may carry a fix the
--- override would now hide. The refusal prints the exact entry for the current pair; nothing writes it for the user.
--- -> files, conflicts { name -> why }, promoted { name -> later layer's path }, overridden { name -> { path, over, use } }
local function hash(path) local t = slurp(path); return t and ('sha256:' .. vim.fn.sha256(t)) or nil end

local function override_of(root, name, path, over)
    local use, was = hash(path), hash(over)
    local entry = ("setup{ scoped = { [%q] = { tactic_overrides = { [%q] = { use = %q, over = %q } } } } }")
        :format(tostring(root), name, tostring(use), tostring(was))
    local pins = root and require('cartograph.config').for_root(root, 'tactic_overrides')
    local pin = type(pins) == 'table' and pins[name] or nil
    if type(pin) == 'table' and pin.use == use and pin.over == was then return { path = path, over = over, use = use } end
    if type(pin) == 'table' then
        local moved = {}
        if pin.use ~= use then moved[#moved + 1] = ('the project file (%s) changed since you chose it'):format(path) end
        if pin.over ~= was then moved[#moved + 1] = ('the built-in it overrides (%s) changed since you chose it'):format(over) end
        return nil, ('your override of `%s` no longer holds: %s — re-choose it with %s, or drop it'):format(name,
            table.concat(moved, '; '), entry), 'decision'
    end
    return nil, entry, 'decision'
end

function M.files(d, root)
    local out, conflicts, promoted, owner, overridden = {}, {}, {}, {}, {}
    local hit = require('cartograph.namespace').resolve(M.namespace(d, root), 'tactics')
    for _, layer in ipairs(hit and hit.layers or {}) do
        for _, path in ipairs(vim.fn.globpath(layer.target.dir, '*.lua', false, true)) do
            local name = vim.fn.fnamemodify(path, ':t:r')
            if not out[name] then out[name], owner[name] = path, layer.target.scope
            elseif slurp(path) == slurp(out[name]) then promoted[name] = path
            else
                local ov, why = override_of(root, name, path, out[name])
                if ov then
                    overridden[name] = ov
                    out[name], owner[name] = path, layer.target.scope
                elseif why:find('no longer holds', 1, true) then
                    conflicts[name] = why
                else
                    conflicts[name] = ('the %s tactic %s has the name of a %s one and differs from it — rename it, promote it, or override it by your own choice: %s')
                        :format(layer.target.scope, path, owner[name]:upper(), why)
                end
            end
        end
    end
    return out, conflicts, promoted, overridden, owner
end

--- the mount a tactic file is from: 'built-in' (cartograph's own) | 'user' | 'project'
function M.scope_of(path)
    local ud = M.user_dir()
    return (path:sub(1, #dir()) == dir()) and 'built-in' or (ud and path:sub(1, #ud + 1) == ud .. '/') and 'user' or 'project'
end

--- a READ entry (M.meta), its shape checked as M.load checks a loaded one — a required field that is no literal is
--- refused by name: it cannot be listed without running the file
function M.read(name, path, over)
    local e, why = M.meta(path)
    if not e then return nil, why, 'unbuilt' end
    -- (examples BUILT by code — `examples = make()` — are there, not readable: listed as none, never counted as missing)
    if e.examples == nil and e.unknown.examples then e.examples, e.examples_computed = {}, true end
    for field, ty in pairs(REQUIRED) do
        if type(e[field]) ~= ty then
            return nil, ('%s: `%s` must be a %s%s'):format(path, field, ty,
                e.unknown[field] and (' literal — it is ' .. e.unknown[field] .. ', and a tactic outside the built-in mount is read, not run, to list it') or ''), 'unbuilt'
        end
    end
    if e.name ~= name then return nil, ('%s declares name `%s` — an entry is named by its FILE'):format(path, e.name), 'unbuilt' end
    if not KINDS[e.kind] then return nil, ('%s: kind `%s` is not write | discovery'):format(path, e.kind), 'unbuilt' end
    if e.kind == 'write' and e.build ~= true then return nil, path .. ': a write tactic needs build(params)', 'unbuilt' end
    if e.kind == 'discovery' and (e.measure ~= true or e.claim ~= true) then
        return nil, path .. ': a discovery needs measure(store, params) and claim(value)', 'unbuilt'
    end
    if #e.examples == 0 and not e.examples_computed then return nil, path .. ': at least one example — it is the usage AND the test', 'unbuilt' end
    if e.tags ~= nil then
        if type(e.tags) ~= 'table' then return nil, path .. ': `tags` must be a list of words', 'unbuilt' end
        for _, t in ipairs(e.tags) do
            if type(t) ~= 'string' or not t:match(TAG) then return nil, ('%s: tag `%s` is not a lowercase word (%s)'):format(path, tostring(t), TAG), 'unbuilt' end
        end
    end
    if e.executes ~= nil then
        if type(e.executes) ~= 'table' then return nil, path .. ': `executes` must be a list of lua | process', 'unbuilt' end
        for _, x in ipairs(e.executes) do
            if not EXECUTES[x] then return nil, ('%s: `executes` names `%s`, not lua | process'):format(path, tostring(x)), 'unbuilt' end
        end
    end
    e.path, e.scope = path, M.scope_of(path)
    if over then e.overrides, e.override_hash = over.over, over.use end
    return e
end

--- a loaded entry, or nil, why — the SHAPE is checked here, by name, not trusted
function M.load(name, d, root)
    local files, conflicts, _, overridden = M.files(d, root)
    -- which of two tactics a name means is the USER's decision: never taken here, by precedence or by guess
    if conflicts[name] then return nil, conflicts[name], 'decision' end
    local path = files[name]
    if not path then return nil, ('no tactic `%s` in the toolbelt (%s%s)'):format(tostring(name), d or dir(),
        (not d) and (' + ' .. M.user_dir() .. (root and (' + ' .. M.project_dir(root)) or '')) or ''), 'ill-posed' end
    local okl, e = pcall(dofile, path)
    if not okl then return nil, ('the tactic file %s raised: %s'):format(path, tostring(e)), 'unbuilt' end
    if type(e) ~= 'table' then return nil, ('%s returns no entry table'):format(path), 'unbuilt' end
    for field, ty in pairs(REQUIRED) do
        if type(e[field]) ~= ty then return nil, ('%s: `%s` must be a %s'):format(path, field, ty), 'unbuilt' end
    end
    if e.name ~= name then return nil, ('%s declares name `%s` — an entry is named by its FILE'):format(path, e.name), 'unbuilt' end
    if not KINDS[e.kind] then return nil, ('%s: kind `%s` is not write | discovery'):format(path, e.kind), 'unbuilt' end
    if e.kind == 'write' and type(e.build) ~= 'function' then return nil, path .. ': a write tactic needs build(params)', 'unbuilt' end
    if e.kind == 'discovery' and (type(e.measure) ~= 'function' or type(e.claim) ~= 'function') then
        return nil, path .. ': a discovery needs measure(store, params) and claim(value)', 'unbuilt'
    end
    if #e.examples == 0 then return nil, path .. ': at least one example — it is the usage AND the test', 'unbuilt' end
    -- TAGS (CART-1446): a list of lowercase words — a malformed one is refused by name, never dropped
    if e.tags ~= nil then
        if type(e.tags) ~= 'table' then return nil, path .. ': `tags` must be a list of words', 'unbuilt' end
        for _, t in ipairs(e.tags) do
            if type(t) ~= 'string' or not t:match(TAG) then
                return nil, ('%s: tag `%s` is not a lowercase word (%s)'):format(path, tostring(t), TAG), 'unbuilt'
            end
        end
    end
    -- EXECUTES (CART-1915): a list from the closed vocabulary — a malformed one is refused by name, never read as "none"
    if e.executes ~= nil then
        if type(e.executes) ~= 'table' then return nil, path .. ': `executes` must be a list of lua | process', 'unbuilt' end
        for _, x in ipairs(e.executes) do
            if not EXECUTES[x] then return nil, ('%s: `executes` names `%s`, not lua | process'):format(path, tostring(x)), 'unbuilt' end
        end
    end
    if e.applies ~= nil and type(e.applies) ~= 'function' then return nil, path .. ': `applies` must be a function (subject) -> ok, why', 'unbuilt' end
    e.path = path
    e.scope = M.scope_of(path)
    -- an override says so on the entry: what it replaced, and the hash the user chose
    if overridden[name] then e.overrides, e.override_hash = overridden[name].over, overridden[name].use end
    return e
end

-- ★ AN ENTRY'S METADATA, READ — NOT RUN (CART-1916, found by the CART-0607 audit). Listing a tactic dofile'd it, and a
-- project's mount is the ANALYSED tree: an agent host serving any root ran that root's Lua on its first toolbelt_list.
-- So a tactic from outside cartograph's own built-in mount is LISTED from its source ([[code is data by parsing]]): the
-- table the file returns — `return { … }`, or `local E = { … } … return E` with its top-level `E.k = …` — read as a
-- literal: strings (a `..` of literals folded), numbers, booleans, tables of those. A function-valued field is noted
-- as PRESENT (build / measure / claim / applies), never run; any other value (a call, a variable) is UNKNOWN, by name.
-- It runs only when RUN (M.load), where a read-only host refuses it (CART-1915).
-- -> entry { name, kind, summary, params, tags, executes, measures, examples = { { name } }, build / measure / claim /
--    applies = true when a function is there, parsed = true, unknown = { field -> why } } | nil, why
local FN, UNK = {}, {} -- (the markers for a function value and for a value that is no literal, inside a table)
function M.meta(path)
    local src = slurp(path)
    if not src then return nil, ('cannot read %s'):format(path), 'unbuilt' end
    local okp, parser = pcall(vim.treesitter.get_string_parser, src, 'lua')
    if not okp or not parser then return nil, 'no Lua parser to read ' .. path, 'unbuilt' end
    local root = parser:parse()[1]:root()
    local function txt(n) return vim.treesitter.get_node_text(n, src) end
    local tsutil = require 'cartograph.spec.tsutil'
    local function kids(n) local l = {}; for _, c in tsutil.inamed, n, -1 do l[#l + 1] = c end; return l end
    local function lit(n) -- -> value | nil, why
        local ty = n:type()
        if ty == 'string' or ty == 'number' then
            -- (a node the parser says IS one literal: evaluating its text alone, in an empty environment, runs nothing)
            local f = load('return ' .. txt(n), '=literal', 't', {})
            local ok, v = pcall(f or error)
            if f and ok then return v end
            return nil, 'an unreadable literal', 'unbuilt'
        elseif ty == 'true' then return true
        elseif ty == 'false' then return false
        elseif ty == 'function_definition' then return FN
        elseif ty == 'parenthesized_expression' then return lit(kids(n)[1])
        elseif ty == 'binary_expression' then
            local op
            for _, c in tsutil.inext, n, -1 do if not c:named() then op = txt(c) end end
            local l, r = n:field('left')[1], n:field('right')[1]
            if op == '..' and l and r then
                local a, wa = lit(l); local b, wb = lit(r)
                if type(a) == 'string' and type(b) == 'string' then return a .. b end
                return nil, wa or wb or 'a concatenation of non-strings', 'unbuilt'
            end
            return nil, 'an expression (' .. tostring(op) .. ')', 'unbuilt'
        elseif ty == 'table_constructor' then
            local out, i = {}, 0
            for _, fld in ipairs(kids(n)) do
                if fld:type() == 'field' then
                    local nm, key, val = fld:field('name')[1], nil, fld:field('value')[1]
                    if nm and nm:type() == 'identifier' then key = txt(nm)
                    elseif nm then key = lit(nm); if key == nil then return nil, 'a computed key', 'unbuilt' end
                    else i = i + 1; key = i end
                    -- (a value that is no literal stays UNKNOWN inside the table, its siblings read: an example's `files =
                    -- SRC` does not hide its name)
                    local v = val and lit(val)
                    if v == nil then v = UNK end
                    out[key] = v
                end
            end
            return out
        end
        return nil, ('%s, not a literal'):format(ty), 'unbuilt'
    end
    -- the returned table: the chunk's last top-level return
    local top = kids(root)
    local ret
    for _, c in ipairs(top) do if c:type() == 'return_statement' then ret = c end end
    if not ret then return nil, path .. ' returns nothing at its top level', 'unbuilt' end
    local rx = kids(ret)[1]
    if rx and rx:type() == 'expression_list' then rx = kids(rx)[1] end
    if not rx then return nil, path .. ' returns nothing', 'unbuilt' end
    local tbl, extra = rx, {}
    if rx:type() == 'identifier' then
        local name = txt(rx)
        tbl = nil
        for _, c in ipairs(top) do
            if c:type() == 'variable_declaration' then
                local a = kids(c)[1]
                if a and a:type() == 'assignment_statement' then
                    local vl, el = a:named_child(0), a:named_child(1)
                    if vl and el and vl:named_child_count() == 1 and txt(vl:named_child(0)) == name then tbl = el:named_child(0) end
                end
            elseif c:type() == 'assignment_statement' and tbl then
                -- (`E.k = v` at the top level, after the table: a field of the entry)
                local vl, el = c:named_child(0), c:named_child(1)
                local v0 = vl and vl:named_child(0)
                if vl and vl:named_child_count() == 1 and v0:type() == 'dot_index_expression' and txt(v0:field('table')[1]) == name then
                    extra[#extra + 1] = { txt(v0:field('field')[1]), el:named_child(0) }
                end
            end
        end
        if not tbl then return nil, ('%s returns `%s`, which no top-level `local %s = { … }` declares'):format(path, name, name), 'unbuilt' end
    end
    if tbl:type() ~= 'table_constructor' then return nil, ('%s does not return a table literal'):format(path), 'unbuilt' end
    local e, unknown = { parsed = true, unknown = {} }, nil
    unknown = e.unknown
    -- (a FUNCTION's role — build / measure / claim / applies — is known by the field being there: `measure = measure`
    -- names a local function; it is never run here)
    local ROLE = { build = true, measure = true, claim = true, applies = true }
    local function take(k, node)
        local v, why = lit(node)
        if ROLE[k] then e[k] = true; unknown[k] = nil
        elseif v == nil then unknown[k] = why or 'not a literal'
        else e[k] = v; unknown[k] = nil end
    end
    for _, fld in ipairs(kids(tbl)) do
        local nm, val = fld:field('name')[1], fld:field('value')[1]
        if fld:type() == 'field' and nm and nm:type() == 'identifier' and val then take(txt(nm), val) end
    end
    for _, x in ipairs(extra) do take(x[1], x[2]) end
    for k, v in pairs(e) do if v == FN then e[k] = true elseif v == UNK then e[k] = nil; unknown[k] = 'not a literal' end end
    -- (a list's unknown members: tags / executes holding a variable are not readable as a whole)
    for _, k in ipairs({ 'tags', 'executes', 'params' }) do
        if type(e[k]) == 'table' then for _, x in pairs(e[k]) do if x == UNK or x == FN then e[k] = nil; unknown[k] = 'a member is not a literal'; break end end end
    end
    -- (the examples: their NAMES, what a listing shows; a function-valued field inside one is fine, never run)
    if type(e.examples) == 'table' then
        local ex = {}
        for i, x in ipairs(e.examples) do ex[i] = { name = type(x) == 'table' and type(x.name) == 'string' and x.name or ('example ' .. i) } end
        e.examples = ex
    end
    return e
end

--- every entry, loaded: { entries }, { broken = { name -> why } }, { promoted = { name -> path } }, { overridden }
--- (one from outside the built-in mount is READ, not run — M.meta, CART-1916)
function M.list(d, root)
    local entries, broken = {}, {}
    local files, conflicts, promoted, overridden, owner = M.files(d, root)
    local names = {}
    for name in pairs(files) do names[#names + 1] = name end
    for name in pairs(conflicts) do if not files[name] then names[#names + 1] = name end end
    table.sort(names)
    for _, name in ipairs(names) do
        local e, why
        local path = files[name]
        -- (READ: the mounts from outside — the USER's config and the analysed PROJECT. The built-in mount and a directory
        -- the caller named (`d`) are the caller's own choice: loaded as before)
        local sc = owner and owner[name]
        if path and not conflicts[name] and (sc == 'project' or sc == 'user') then e, why = M.read(name, path, overridden[name])
        else e, why = M.load(name, d, root) end
        if e then entries[#entries + 1] = e else broken[name] = why end
    end
    return entries, broken, promoted, overridden
end

-- ── LOOKUP (CART-1446, under CART-1447: the universality of scopes) ────────────────────────────────────────────────
-- A tactic is a BINDER in the namespace mounted at `tactics` (built-in, then a project's .cartograph/tactics/ unioned
-- after it); finding one is the scope contract every resolver here shares — the nearest binding, the bindings it
-- shadows, the scope that decided — composed from what exists: namespace.resolve gives the mounts in precedence
-- order, M.files settles a name by precedence / a promoted copy / a pinned override, and config.at gives what a
-- SCOPE says about the subject (the tags it adds), with the scope that decided. No new resolver.

-- the tags an entry DERIVES — never declared, so never out of step: `act` for a write
local function derived_tags(e)
    local out = {}
    if e.kind == 'write' then out[#out + 1] = 'act' end
    return out
end

--- every tag on entry `e` at `subject`, each with its SOURCE -> { { tag, source = 'declared' | 'derived' | 'scope',
--- scope? } }, note? (a scope disagreement: config.at's `ambiguous`, named, its tags not applied)
function M.tags_of(e, subject)
    local out, seen = {}, {}
    local function add(t, source, scope)
        if not seen[t] then seen[t] = true; out[#out + 1] = { tag = t, source = source, scope = scope } end
    end
    for _, t in ipairs(e.tags or {}) do add(t, 'declared') end
    for _, t in ipairs(derived_tags(e)) do add(t, 'derived') end
    local note
    if subject then
        local v, prov = require('cartograph.config').at(subject, 'tactic_tags')
        if prov and prov.source == 'ambiguous' then
            note = ('scopes disagree on tactic_tags at %s: %s'):format(subject, vim.inspect(prov.entries):gsub('%s+', ' '))
        elseif type(v) == 'table' and type(v[e.name]) == 'table' then
            for _, t in ipairs(v[e.name]) do if type(t) == 'string' and t:match(TAG) then add(t, 'scope', prov and prov.scope) end end
        end
    end
    return out, note
end

--- the BINDINGS of a name: every mount holding a tactic file by that name, nearest first, the one that runs marked
--- -> { { scope, path, chosen, why? } }
local function chain_of(name, d, root)
    local files, conflicts, promoted, overridden = M.files(d, root)
    local hit = require('cartograph.namespace').resolve(M.namespace(d, root), 'tactics')
    local out = {}
    for _, layer in ipairs(hit and hit.layers or {}) do
        local path = layer.target.dir .. '/' .. name .. '.lua'
        if vim.uv.fs_stat(path) then
            local chosen = files[name] == path
            local why
            if chosen and overridden[name] then why = 'your pinned override (tactic_overrides)'
            elseif chosen then why = 'the nearest mount holding it'
            elseif promoted[name] == path then why = 'a promoted copy: identical to the one that runs'
            elseif conflicts[name] then why = 'shadowed, undecided: ' .. conflicts[name]
            else why = 'shadowed' end
            out[#out + 1] = { scope = layer.target.scope, path = path, chosen = chosen, why = why }
        end
    end
    return out
end

--- FIND tactics: `query` is a NAME, or { tag = <t> } -> rows { name, kind, scope, path, summary, chain, tags,
--- applicable, why_not }, notes. opts: { d, root, at = subject } — `at` (an absolute path: a file, a dir, a tree)
--- decides the scoped tags and applicability; an entry with `applies(subject) -> ok, why` that refuses there is
--- RETURNED, marked inapplicable with the reason — never silently hidden.
function M.find(query, opts)
    opts = opts or {}
    local at = opts.at or opts.root
    local entries, broken = M.list(opts.d, opts.root)
    local rows, notes = {}, {}
    local want_name = type(query) == 'string' and query or nil
    local want_tag = type(query) == 'table' and query.tag or nil
    for _, e in ipairs(entries) do
        if not want_name or e.name == want_name then
            local tags, note = M.tags_of(e, at)
            if note then notes[#notes + 1] = note end
            local has = not want_tag
            for _, t in ipairs(tags) do if t.tag == want_tag then has = true end end
            if has then
                local applicable, why_not = true, nil
                local ae = e
                if e.parsed and e.applies and at then
                    -- (a READ entry's applies() is code. A LOOKUP FOR USE — T.use of a tag, the CLI's find — loads it, as
                    -- running would (on a read-only host under CART-1915's trap); a LISTING (opts.exec == false: the
                    -- agent's toolbelt_list) does not, and says so — CART-1916)
                    if opts.exec == false then ae = nil; applicable, why_not = nil, 'its applies() is not evaluated: a tactic outside the built-in mount is read, not run, to list it'
                    else
                        local le, lwhy = M.load(e.name, opts.d, opts.root)
                        if le then ae = le else ae = nil; applicable, why_not = false, 'it does not load: ' .. tostring(lwhy) end
                    end
                end
                if ae and ae.applies and at then
                    e = ae
                    local okp, r, w = pcall(e.applies, at)
                    if not okp then applicable, why_not = false, 'its applies() raised: ' .. tostring(r)
                    elseif not r then applicable, why_not = false, tostring(w or 'it does not apply here') end
                end
                rows[#rows + 1] = { name = e.name, kind = e.kind, scope = e.scope, path = e.path, summary = e.summary,
                    chain = chain_of(e.name, opts.d, opts.root), tags = tags, applicable = applicable, why_not = why_not }
            end
        end
    end
    -- a NAME that does not load is still a binding: say why, with its chain, rather than "no such tactic"
    if want_name and #rows == 0 and broken[want_name] then
        rows[1] = { name = want_name, broken = broken[want_name], chain = chain_of(want_name, opts.d, opts.root), tags = {} }
    end
    return rows, notes
end

--- the TAG VOCABULARY, derived from the entries (no central list): { [tag] = count }, and the SINGLETONS — a tag only
--- one entry carries, the likeliest misspelling of another
function M.tag_census(d, root, at)
    local counts = {}
    for _, e in ipairs((M.list(d, root))) do
        for _, t in ipairs((M.tags_of(e, at))) do counts[t.tag] = (counts[t.tag] or 0) + 1 end
    end
    local singletons = {}
    for t, n in pairs(counts) do if n == 1 then singletons[#singletons + 1] = t end end
    table.sort(singletons)
    return counts, singletons
end

--- ★ PARAMETERS, COERCED BY THEIR DECLARED TYPE — one function for every caller (the CLI's strings, an MCP client's
--- JSON, a `T.use` in a term), so a param means the same thing however it arrives. `params = { name = 'type' }`, a
--- trailing `?` marks it optional:
---   ref     a durable ref table, or `file::name` — resolved against the graph; a miss says DID YOU MEAN, with the
---           near names in that file (cartograph.near), never a guess applied. An underqualified name (`foo` for
---           `M.foo`) is node_find's tail rule: one match resolves for a discovery, a write refuses naming it (CART-1989);
---           a TABLE ref is resolved by the tactic through store.ref_param (same rule)
---   string  as given; `@path` reads the file (a tactic's `text` is usually a whole definition)
---   list    a table, or `a,b,c`
---   term    an algebra term, template or term graph, as a table (from a `T.use`, an example, an MCP client) — no text
---           form
--- An undeclared param, a missing required one, and a param of a type this list does not name refuse as ill-posed BY
--- NAME (an unknown type used to pass the value through unchecked).
--- -> params | nil, why, class
--- WHERE an `@path` param value points (CART-2211). An absolute path (or `~/…`) is itself. A RELATIVE one has two
--- natural bases: the process's directory (a CLI caller's shell — what `@file` always meant there) and the GRAPH ROOT (the
--- subject — the only base an MCP caller can know: the server's own directory is invisible to it, and a relative
--- `examples=@x.json` over MCP was refused as unreadable). Both are tried; one existing file is the answer; two DIFFERENT
--- files are refused as ambiguous, never picked between; none names every path tried.
--- -> absolute path | nil, why, 'ill-posed'
function M.at_path(store, path)
    if path:sub(1, 1) == '/' then return path end
    if path:sub(1, 2) == '~/' then return vim.fn.expand('~') .. path:sub(2) end
    local cands, seen = {}, {}
    local function add(base)
        if not base or base == '' then return end
        local full = vim.fn.fnamemodify(base .. '/' .. path, ':p')
        if not seen[full] then seen[full] = true; cands[#cands + 1] = full end
    end
    add(vim.fn.getcwd())
    add(store and store.data and store.data.root)
    local found, real = {}, {}
    for _, c in ipairs(cands) do
        if vim.fn.filereadable(c) == 1 then
            local r = vim.uv.fs_realpath(c) or c
            if not real[r] then real[r] = true; found[#found + 1] = c end
        end
    end
    if #found == 1 then return found[1] end
    if #found > 1 then
        return nil, ('@%s is ambiguous: %s (the working directory) and %s (the graph root) are different files — give an absolute path')
            :format(path, found[1], found[2]), 'ill-posed'
    end
    return nil, ('cannot read %s (tried %s)'):format(path, table.concat(cands, ', ')), 'ill-posed'
end

function M.coerce(store, e, raw)
    raw = raw or {}
    local decl = e.params or {}
    local out = {}
    for k in pairs(raw) do
        if decl[k] == nil then
            local names = {}
            for n in pairs(decl) do names[#names + 1] = n end
            table.sort(names)
            return nil, ('%s takes no param `%s` (it takes: %s)'):format(e.name, tostring(k),
                #names > 0 and table.concat(names, ', ') or 'none'), 'ill-posed'
        end
    end
    for k, ty in pairs(decl) do
        local base, optional = tostring(ty):gsub('%?$', '')
        optional = optional > 0
        local v = raw[k]
        if v == nil then
            if not optional then return nil, ('%s needs param `%s` (%s)'):format(e.name, k, base), 'ill-posed' end
        elseif base == 'ref' then
            if type(v) == 'string' then
                local file, name = v:match('^(.-)::(.+)$')
                if not file then return nil, ('param `%s`: a ref is `file::name`, got %q'):format(k, v), 'ill-posed' end
                local hit, names, tails = nil, {}, {}
                local tail_match = require('cartograph.refs').tail_match
                for _, n in ipairs((store.data and store.data.nodes) or {}) do
                    if n.file == file and (n.kind == 'function' or n.kind == 'method') then
                        names[#names + 1] = n.name
                        if n.name == name then hit = n elseif tail_match(n.name, name) then tails[#tails + 1] = n end
                    end
                end
                -- ★ AN UNDERQUALIFIED NAME (CART-1989): `f.lua::foo` for `M.foo` — node_find's tail rule. One match on a
                -- READ (discovery) resolves; a WRITE refuses and names the qualified ref (the agent's write-side rule,
                -- ref-caveat); several name them all. Never the edit-distance guess below, which may name a stranger.
                if not hit and #tails == 1 and e.kind ~= 'write' then hit = tails[1] end
                if not hit and #tails > 0 then
                    local qs = {}
                    for i, n in ipairs(tails) do qs[i] = file .. '::' .. n.name end
                    table.sort(qs)
                    return nil, ('param `%s`: %s is UNDERQUALIFIED in %s — %s; pass %s'):format(k, name, file,
                        #tails == 1 and 'a write is not made on a tail match' or ('%d definitions end with it'):format(#tails),
                        table.concat(qs, ' or ')), 'ill-posed'
                end
                if not hit then
                    local near = {}
                    for _, c in ipairs(require('cartograph.near').within(name, names)) do near[#near + 1] = file .. '::' .. c.value end
                    return nil, ('param `%s`: no function %s in %s%s'):format(k, name, file,
                        #near > 0 and (' — did you mean ' .. table.concat(near, ' or ') .. '?') or ''), 'ill-posed'
                end
                v = store.ref_of(hit.id)
            elseif type(v) ~= 'table' then
                return nil, ('param `%s` must be a ref (a table or file::name)'):format(k), 'ill-posed'
            end
        elseif base == 'string' then
            if type(v) ~= 'string' then return nil, ('param `%s` must be a string'):format(k), 'ill-posed' end
            local path = v:match('^@(.+)$')
            if path then
                local at, awhy = M.at_path(store, path)
                if not at then return nil, ('param `%s`: %s'):format(k, awhy), 'ill-posed' end
                local fd = io.open(at)
                if not fd then return nil, ('param `%s`: cannot read %s'):format(k, at), 'ill-posed' end
                -- ★ THE FILE'S BYTES, EXACTLY: stripping a final newline here (for a definition written by writefile) made
                -- every file CREATED through the edit verb lose its own (19 files, 2026-09-28) — a caller that wants a
                -- trimmed text trims it
                v = fd:read('a'); fd:close()
            end
        elseif base == 'list' then
            if type(v) == 'string' then
                local l = {}
                for item in v:gmatch('[^,]+') do l[#l + 1] = item end
                v = l
            elseif type(v) ~= 'table' then
                return nil, ('param `%s` must be a list (a table or a,b,c)'):format(k), 'ill-posed'
            end
        elseif base == 'term' then
            if type(v) ~= 'table' or not (v.body or v.k or (v.root and v.eqs)) then
                return nil, ('param `%s` must be an algebra term, template or term graph (a table with `k`, `body` or `root` + `eqs`)'):format(k), 'ill-posed'
            end
        else
            return nil, ('%s declares param `%s` of the unknown type `%s` (ref, string, list, term)'):format(e.name, k, base), 'ill-posed'
        end
        out[k] = v
    end
    return out
end

--- ★ A TACTIC FROM AN EXAMPLE, as SOURCE: learn the rule `before -> after` demonstrates (cartograph.byexample) and render
--- the toolbelt entry that carries it. The file stores the EXAMPLE, not the learned rule — the rule is re-derived each
--- run, so the example stays the single source of truth — and the DEMONSTRATION IS ITS FIRST EXAMPLE, so the tactic is
--- born with its own test. Writing it is the `learn-tactic` verb's (a journaled create, run by learn-from-example).
--- opts: { name, before, after, summary? } -> source | nil, why
function M.learned_source(opts)
    opts = opts or {}
    local name = opts.name
    if type(name) ~= 'string' or not name:match('^[%w][%w%-_]*$') then
        return nil, 'a tactic needs a NAME of letters, digits, - and _ (it is the file name)', 'ill-posed'
    end
    local rules, why, why_class = require('cartograph.byexample').learn(opts.before or '', opts.after or '')
    if not rules then return nil, why, why_class or 'ill-posed' end
    local rt = {}
    for _, r in ipairs(rules) do rt[#rt + 1] = ('%s -> %s'):format(r.lhs_text, r.rhs_text) end
    -- a long-bracket level no line of either text can close
    local lvl = 0
    while (opts.before .. opts.after):find(']' .. ('='):rep(lvl) .. ']', 1, true) do lvl = lvl + 1 end
    local function q(s) return '[' .. ('='):rep(lvl) .. '[\n' .. s .. ']' .. ('='):rep(lvl) .. ']' end
    -- (a rule the sample shows CHANGES behaviour says so in the summary: each run stops there unless changes = 'accept')
    local BXm, changes = require('cartograph.byexample'), {}
    for _, r in ipairs(rules) do if r.sample and r.sample.verdict == 'differs' then changes[#changes + 1] = BXm.behaviour_text(r) end end
    local summary = opts.summary or ('rewrite by example: %s (scope = all | a,b)%s'):format(table.concat(rt, ', '),
        #changes > 0 and (' — %s: runs only with changes = accept'):format(table.concat(changes, '; ')) or '')
    local src = table.concat({
        ('-- %s: a tactic LEARNED FROM AN EXAMPLE (toolbelt.learn, %s). The rule is re-derived from BEFORE -> AFTER'):format(name, os.date('%Y-%m-%d')),
        ('-- each run (cartograph.byexample): %s. The example is a CLAIM, not a proof — the specs are the oracle.'):format(table.concat(rt, ', ')),
        "local T = require('cartograph.tactic').T",
        'local BEFORE = ' .. q(opts.before),
        'local AFTER = ' .. q(opts.after),
        'local function read(root, rel) local fd = io.open(root .. "/" .. rel); if not fd then return nil end; local s = fd:read("a"); fd:close(); return s end',
        'return {',
        ('    name = %q,'):format(name),
        "    kind = 'write',",
        ('    summary = %q,'):format(summary),
        "    params = { scope = 'string?', changes = 'string?' },",
        "    build = function (p) return T.step('rewrite-by-example', { before = BEFORE, after = AFTER, scope = p.scope, changes = p.changes }) end,",
        '    examples = {',
        '        {',
        "            name = 'the demonstration itself: run on BEFORE with scope = all, it produces AFTER',",
        "            files = { ['example.lua'] = BEFORE .. '\\n' },",
        "            params = { scope = 'all', changes = 'accept' },",
        "            expect = { status = 'done', applied = 1, check = function (root)",
        "                return read(root, 'example.lua') == AFTER .. '\\n', 'the demonstration did not reproduce AFTER'",
        '            end },',
        '        },',
        '        {',
        "            name = 'without a scope it STOPS to ask where — the matches are inferred',",
        "            files = { ['example.lua'] = BEFORE .. '\\n' },",
        "            expect = { status = 'stopped', applied = 0 },",
        '        },',
        '    },',
        '}',
        '',
    }, '\n')
    return src
end

--- ★ BORN WITH ITS OWN TEST: load an entry SOURCE from a scratch directory and run every one of its examples. In
--- process: each example runs in a SCOPED LENS (M.example), so the caller's graph is untouched. (This ran in a
--- separate nvim for a while: an in-process example used to re-ingest the singleton store, and the learn plan was then
--- built against the example's temp root — the learned file landed in a vanished directory while the run said done.)
--- -> true | false, why
function M.validate_source(name, src)
    local d = vim.fn.tempname(); vim.fn.mkdir(d, 'p')
    local fd = assert(io.open(d .. '/' .. name .. '.lua', 'w')); fd:write(src); fd:close()
    local e, why = M.load(name, d)
    if not e then vim.fn.delete(d, 'rf'); return false, 'it does not load: ' .. tostring(why) end
    for _, ex in ipairs(e.examples) do
        local ok, xwhy = M.example(e, ex)
        if not ok then vim.fn.delete(d, 'rf'); return false, ('it fails its own examples (%s): %s'):format(ex.name, tostring(xwhy)) end
    end
    vim.fn.delete(d, 'rf')
    return true
end

--- a plan CREATING one file `rel` under the graph root with `src` (the learn-tactic and promote-tactic verbs)
local function create_plan(store, verb, rel, src, desc, hazards, root)
    local txn = require 'cartograph.txn'
    return txn.protocol({ verb = verb, guards = { 'parses' }, generation = store.generation,
        touched = { rel }, creates = { [rel] = true }, stamps = { [rel] = txn.disk_stamp(root or store.data.root, rel) },
        refspecs = {}, hazards = hazards or {}, src = src, rel = rel,
        -- a NEW file: no existing symbol's behaviour changes
        preserves = 'all', preserves_why = 'it creates a new tactic file and edits nothing that exists',
        desc = desc },
        function (p) return function (r, before) if r == p.rel then return p.src end return before end end)
end

--- the `learn-tactic` verb: a journaled CREATE of `.cartograph/tactics/<name>.lua` in the analysed project, planned
--- only after the rendered entry passes its own examples. Re-run: an identical file is `empty`; a different one is
--- never overwritten.
function M.plan_learn(store, args)
    local txn = require 'cartograph.txn'
    local src, why, why_class = M.learned_source(args)
    if not src then return nil, why, why_class or 'ill-posed' end
    local rel = '.cartograph/tactics/' .. args.name .. '.lua'
    local existing = txn.read_file(store.data.root, rel)
    if existing == src then return nil, ('%s already holds this learned tactic'):format(rel), 'empty' end
    if existing then return nil, ('%s already exists and differs — a learned tactic never overwrites one'):format(rel), 'ill-posed' end
    if M.files()[args.name] then
        return nil, ('a BUILT-IN tactic is named `%s` — a project tactic never shadows one; pick another name'):format(args.name), 'ill-posed'
    end
    local ok, vwhy = M.validate_source(args.name, src)
    if not ok then return nil, ('the learned tactic was not written: %s'):format(vwhy), 'unbuilt' end
    return create_plan(store, 'learn-tactic', rel, src, ('learn tactic %s from an example'):format(args.name))
end

--- the `promote-tactic` verb: copy a PROJECT tactic into the BUILT-IN toolbelt. The graph must be the repository that
--- holds the built-in directory (the write is journaled against it). ★ ALWAYS A DECISION (`promote`): a promoted tactic
--- is in every session's toolbelt, so someone reads it first. Re-run: an identical built-in is `empty`.
--- args: { name, from = the project root, into? = the built-in directory (a test points it elsewhere) }
function M.plan_promote(store, args)
    local txn = require 'cartograph.txn'
    local name = args.name
    if type(name) ~= 'string' or name == '' then return nil, 'promote which tactic? (`name`)', 'ill-posed' end
    local src_path = M.project_dir(args.from or store.data.root) .. '/' .. name .. '.lua'
    local src = slurp(src_path)
    if not src then return nil, ('no project tactic %s'):format(src_path), 'ill-posed' end
    local root = store.data.root
    local into = (args.into or dir()):gsub('/+$', '')
    -- ★ INSIDE this graph's world, a plain write; OUTSIDE it, a CROSS-WORLD write into the toolbelt's own world
    -- (CART-1160 step 5) — it used to refuse with "run it with that repository as the graph"
    local inside = into:sub(1, #root + 1) == root .. '/'
    local wroot = inside and root or into
    local rel = inside and (into:sub(#root + 2) .. '/' .. name .. '.lua') or (name .. '.lua')
    local existing = txn.read_file(wroot, rel)
    if existing == src then return nil, ('`%s` is already promoted'):format(name), 'empty' end
    if existing then return nil, ('a built-in `%s` exists and differs — promotion never overwrites one'):format(name), 'ill-posed' end
    local ok, vwhy = M.validate_source(name, src)
    if not ok then return nil, ('`%s` was not promoted: %s'):format(name, vwhy), 'unbuilt' end
    -- the ONE question: promoting reaches every session, and (outside this world) it is also the grant to write there
    local hz = require('cartograph.hazard').new('promote', ('promoting `%s` puts it in EVERY session\'s toolbelt — read %s and its examples first%s')
        :format(name, src_path, inside and '' or (' (it writes %s, another world)'):format(into)),
        nil, { from = src_path, target = (not inside) and into or nil }, 'decision')
    local plan = create_plan(store, 'promote-tactic', rel, src, ('promote tactic %s into the built-in toolbelt'):format(name), { hz }, wroot)
    if plan and not inside then txn.target(plan, into, 'promotion writes the built-in toolbelt') end
    return plan
end

--- run an entry against the current graph.
--- write:     -> tactic.run's result (opts: apply, on_stop, correct), with the entry's oracle as the kernel
--- discovery: -> { value, holds, why }
--- a THROWAWAY tactic: an entry from a source ANYWHERE — a scratch file, stdin — run by the SAME machinery (a write's
--- term through tactic.run: the journal, `apply`, the decisions; a discovery's measure and claim), with none of an
--- entry's commitments: no file in tactics/, no name (it is `throwaway:<label>`), no examples, no declared params
--- (every param passes as given), no claim (a discovery then returns its value alone). Kept, it becomes an entry by the
--- usual road — a file in .cartograph/tactics WITH its examples, then promote-tactic; the commitment is at promotion.
--- src (Lua source returning the entry table) -> entry | nil, why, class
function M.throwaway(src, label)
    local chunk, err = load(src, '=' .. (label or 'throwaway'))
    if not chunk then return nil, 'the throwaway does not load: ' .. tostring(err), 'unbuilt' end
    local okl, e = pcall(chunk)
    if not okl then return nil, 'the throwaway raised: ' .. tostring(e), 'unbuilt' end
    if type(e) ~= 'table' then return nil, 'a throwaway returns an entry table ({ build = … } or { measure = … })', 'unbuilt' end
    e.kind = e.kind or (type(e.build) == 'function' and 'write') or (type(e.measure) == 'function' and 'discovery') or nil
    if not KINDS[e.kind] then return nil, 'a throwaway needs build(params) (a write) or measure(store, params) (a discovery)', 'unbuilt' end
    if e.kind == 'write' and type(e.build) ~= 'function' then return nil, 'a write throwaway needs build(params)', 'unbuilt' end
    if e.kind == 'discovery' and type(e.measure) ~= 'function' then return nil, 'a discovery throwaway needs measure(store, params)', 'unbuilt' end
    e.name = e.name or ('throwaway:' .. (label or '?'))
    e.examples = e.examples or {}
    e.throwaway, e.scope = true, 'throwaway'
    return e
end

--- A VALUE AS JSON-SAFE DATA (CART-2213): what `run json=1` prints, so a caller reads a run with a JSON parser
--- instead of `load`ing vim.inspect text. A list (keys exactly 1..n) stays a list; any other table becomes an object
--- with string keys (a sparse or mixed table would otherwise encode as a padded array or not at all); a function,
--- userdata or thread becomes `<type>`; NaN and ±inf become their text; a table met again on its own path is `<cycle>`.
--- An empty table is `[]` (vim.json's choice; Lua cannot tell an empty list from an empty map).
function M.jsonable(v, path)
    local t = type(v)
    if t == 'number' then
        if v ~= v or v == math.huge or v == -math.huge then return tostring(v) end
        return v
    elseif t == 'string' or t == 'boolean' or v == nil or v == vim.NIL then return v
    elseif t ~= 'table' then return '<' .. t .. '>' end
    path = path or {}
    if path[v] then return '<cycle>' end
    path[v] = true
    local n, count = #v, 0
    for _ in pairs(v) do count = count + 1 end
    local out = {}
    if count == n then
        for i = 1, n do out[i] = M.jsonable(v[i], path) end
    else
        for k, x in pairs(v) do out[tostring(k)] = M.jsonable(x, path) end
    end
    path[v] = nil
    return out
end

--- MEASURE a discovery (CART-2231): -> value | nil, why, class. A measure REFUSES its input with `nil, why`; the
--- second value used to be dropped at every call site, so the refusal reached the claim as `nil` and crashed it
--- (contrast-families with no positive examples). A measure that RAISES is 'unbuilt'; one that refuses is 'ill-posed'.
--- (`{ error = why }` stays a VALUE its claim reads — the older convention, unchanged.) A throwaway that declares no
--- claim may still measure nothing: nil with no reason is its value, as before.
function M.measure(e, store, params)
    local okm, value, why = pcall(e.measure, store, params or {})
    if not okm then return nil, ('%s: the measurement raised: %s'):format(e.name, tostring(value)), 'unbuilt' end
    if value == nil and (why ~= nil or e.claim) then
        return nil, ('%s refused: %s'):format(e.name, why ~= nil and tostring(why) or 'the measurement returned nothing'), 'ill-posed'
    end
    return value
end

--- run an entry by name — or opts.entry, an entry already in hand (a throwaway) -> result | nil, why, class
function M.run(store, name, params, opts)
    opts = opts or {}
    -- (this layer's own keys — `dir`, `entry` — and every key a tactic run takes; anything else is refused by name, never
    -- dropped: CART-1189)
    local tactic = require 'cartograph.tactic'
    local bad = tactic.unknown_opts(opts, { dir = true, entry = true })
    if #bad > 0 then
        return nil, ('unknown option(s): %s — toolbelt.run takes dir, entry and tactic.RUN_OPTS'):format(table.concat(bad, ', ')),
            'ill-posed'
    end
    local e, why, why_class = opts.entry, nil, nil
    if not e then e, why, why_class = M.load(name, opts.dir, store.data and store.data.root) end
    if not e then return nil, why, why_class or 'ill-posed' end
    name = e.name
    local cls
    -- (a throwaway that declares no params takes them as given)
    if e.throwaway and not e.params then params = params or {}
    else params, why, cls = M.coerce(store, e, params) end
    if not params then return nil, why, cls or 'ill-posed' end
    if e.kind == 'discovery' then
        local value, mwhy, mclass = M.measure(e, store, params)
        if value == nil and mwhy then return nil, mwhy, mclass or 'ill-posed' end
        if not e.claim then return { value = value, throwaway = e.throwaway or nil } end -- (a throwaway may claim nothing)
        local holds, cwhy = e.claim(value)
        return { value = value, holds = holds and true or false, why = cwhy, throwaway = e.throwaway or nil }
    end
    local term, bwhy, bclass = e.build(params or {}, store)
    if not term then
        -- a write that cannot BUILD (the code is a shape it does not rewrite) is a run that failed at its first step, by
        -- name and class — the same result a refused step gives, so a caller reads one shape
        bclass = bclass or 'ill-posed'
        return { status = bclass == 'decision' and 'stopped' or 'failed', class = bclass, why = ('%s: %s'):format(name, tostring(bwhy)),
            where = 'build', residue = {}, trace = {}, completed = {}, resumable = true, applied = 0, rolled_back = 0, corrections = {},
            work_orders = bclass == 'unbuilt' and { { where = 'build', why = tostring(bwhy) } } or {}, worlds = 0 }
    end
    -- (an entry may declare its own `on_stop`: the optimize loop ROLLS BACK a rewrite its A/B check rejects)
    -- every option a tactic run takes, forwarded (CART-1189: this was a hand-listed five, and toolbelt_dir / ns /
    -- remembered / a caller's oracle never reached the run)
    local ropts = {}
    for k in pairs(tactic.RUN_OPTS) do ropts[k] = opts[k] end
    ropts.on_stop = opts.on_stop or e.on_stop
    if e.oracle then ropts.oracle = function (st, res) return e.oracle(st, res, params or {}) end end
    return tactic.run(store, term, ropts)
end

--- ★ THE EXECUTES FENCE (CART-1915): run every example of `e` with the lua and process doors RECORDED. -> {
---   observed = { kind -> { example names } }, skipped = n, failed = { 'example: why' }, mismatch = why | nil }
--- `mismatch`: an observed kind the entry does not declare, or — when no example was skipped — a declared kind no
--- example opened (a declaration nothing pins is a claim nobody checks). With a skip, only the first direction holds.
--- ⚠ Examples prove PRESENCE, never absence: a code path no example takes is not seen, which is why a read-only host
--- also TRAPS the doors at run time rather than trusting this declaration alone.
function M.audit_executes(e)
    local doors = require 'cartograph.doors'
    local out = { observed = {}, skipped = 0, failed = {} }
    for _, ex in ipairs(e.examples or {}) do
        local okw, events, okx, why, res = doors.watch({ lua = true, process = true, trusted = { e.path } }, 'record', M.example, e, ex)
        if not okw then out.failed[#out.failed + 1] = ('%s: raised %s'):format(ex.name, tostring(events))
        else
            if not okx then out.failed[#out.failed + 1] = ('%s: %s'):format(ex.name, tostring(why)) end
            if res and res.skipped then out.skipped = out.skipped + 1 end
            for _, k in ipairs(doors.kinds(events)) do
                out.observed[k] = out.observed[k] or {}
                table.insert(out.observed[k], ex.name)
            end
        end
    end
    local declared = {}
    for _, k in ipairs(e.executes or {}) do declared[k] = true end
    local why = {}
    for k, exs in pairs(out.observed) do
        if not declared[k] then why[#why + 1] = ('opens a %s door (example: %s) and does not declare it'):format(k, exs[1]) end
    end
    if out.skipped == 0 then
        for k in pairs(declared) do
            if not out.observed[k] then why[#why + 1] = ('declares %s, and no example opens that door'):format(k) end
        end
    end
    table.sort(why)
    out.mismatch = #why > 0 and table.concat(why, '; ') or nil
    return out
end

--- run ONE example of an entry on a fresh temp root: -> ok, why, result
--- ★ IN A SCOPED LENS (store.scoped, CART-1160): the example's scratch graph is active only while it runs, and the
--- CALLER's graph comes back afterwards — so any caller may run an example, a live session included. Before, an
--- example re-ingested the singleton store and replaced whatever the caller had loaded.
--- An example may declare `requires = function () -> ok, why end` (a compiler, a parser): unmet, it is SKIPPED —
--- ok, nil, { skipped = why } — and a caller counts it as a skip, never as a pass.
function M.example(e, ex)
    -- (a READ entry — listed from its source, CART-1916 — holds no code to run: its function fields are mere `true`)
    if e.parsed then return false, ('%s was read, not loaded: load it (toolbelt.load) to run its examples'):format(tostring(e.name)) end
    if ex.requires then
        local met, why = ex.requires()
        if not met then return true, nil, { skipped = tostring(why) } end
    end
    local store = require 'cartograph.store'
    local root = vim.fn.tempname()
    vim.fn.mkdir(root, 'p')
    for rel, text in pairs(ex.files or {}) do
        local d = (root .. '/' .. rel):match('^(.*)/[^/]*$')
        vim.fn.mkdir(d, 'p')
        local fd = assert(io.open(root .. '/' .. rel, 'w')); fd:write(text); fd:close()
    end
    return store.scoped(require('cartograph.providers.treesitter').extract(root), function ()
        local params = type(ex.params) == 'function' and ex.params(store) or (ex.params or {})
        local res, why = M.run(store, e.name, params, { apply = e.kind == 'write', on_stop = ex.on_stop, entry = e.throwaway and e or nil,
            dir = e.path and vim.fn.fnamemodify(e.path, ':h') })
        if not res then return false, why end
        local want = ex.expect or {}
        if e.kind == 'discovery' then
            if want.holds ~= nil and res.holds ~= want.holds then
                return false, ('expected the claim to %s, it %s: %s'):format(want.holds and 'hold' or 'fail',
                    res.holds and 'held' or 'failed', tostring(res.why)), res
            end
            if want.check then local okc, cw = want.check(res.value); if not okc then return false, cw, res end end
        else
            if want.status and res.status ~= want.status then
                return false, ('expected status %s, got %s (%s)'):format(want.status, tostring(res.status), tostring(res.why)), res
            end
            if want.applied and res.applied ~= want.applied then
                return false, ('expected %d applied, got %d'):format(want.applied, res.applied), res
            end
            if want.check then local okc, cw = want.check(root, res); if not okc then return false, cw, res end end
        end
        return true, nil, res
    end)
end

return M
