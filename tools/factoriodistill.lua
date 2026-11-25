-- factoriodistill — distill Factorio's runtime-api.json into an L2 profile
-- artifact for the lua-factorio profile ([[cartograph-stdlib-profile]] input
-- adapter, the factorio analog of tools/rbsdistill.lua for ruby RBS). runtime-
-- api.json is Factorio's DECLARED API export (the free-answer-key shape): classes
-- with typed methods + the global_objects name->class map + global_functions. We
-- emit the 9 GLOBAL objects' classes (game/script/rendering/...) — the sound
-- OWNER-PRECISE mintable set: a `<global>.<method>` call resolves unambiguously to
-- one documented class (measured 0 over-claim on the factorio corpus). Receiver-
-- typed methods (`player.insert`) need receiver typing (measured-negative for
-- dynamic langs) and stay a frontier — NOT distilled here.
--
--   nvim --headless -u NONE -l tools/factoriodistill.lua [<runtime-api.json>]
-- No network, no graph mutation — pure metadata → a version-keyed .mpack artifact.

local here = debug.getinfo(1, 'S').source:sub(2):match('^(.*)/factoriodistill%.lua$')
package.path = here .. '/../lua/?.lua;' .. here .. '/../lua/?/init.lua;' .. package.path

local API = (arg and arg[1]) or vim.fn.expand('~/git/Factorio-luacheckrc/.io/runtime-api.json')
-- VERSION-KEYED OUTPUT. arg[2] is a suffix, so one distiller produces the artifact
-- for each environment version and portability can DIFF them: an api absence is weak
-- evidence ("2.0 lacks this name"), while a status CHANGE between two versions is
-- strong ("1.1 had it, 2.0 does not"). Without a suffix the 2.0 artifact keeps its
-- historical name, so existing callers are untouched.
local SUFFIX = (arg and arg[2]) or ''
-- WHERE THE DOCUMENT CAME FROM, for the stamp. apifetch passes the resolved URL; a
-- hand run leaves it nil and the stamp then records only the path it was given, which
-- is the honest state — "we know where this file was, not where it came from".
local ORIGIN = (arg and arg[3] ~= '' and arg[3]) or nil -- ('' = no origin, so a hand run can still name arg[4])
local RUNTIME = 'lua-factorio-api' .. (SUFFIX ~= '' and ('-' .. SUFFIX) or '')
if vim.fn.filereadable(API) ~= 1 then
    io.write('no runtime-api.json at ' .. API .. '\n'); os.exit(2)
end
local fd = assert(io.open(API, 'r'))
local raw = fd:read('*a'); fd:close()
local api = vim.json.decode(raw)

-- ── type + signature rendering ───────────────────────────────────────────────
-- a param/return TYPE is a plain string ("LocalisedString") or a complex_type
-- table (union/array/dictionary/...). Render a compact, readable native form.
local function render_type(t, depth)
    depth = depth or 0
    if type(t) == 'string' then return t end
    if type(t) ~= 'table' then return '?' end
    if depth > 4 then return '…' end
    local ct = t.complex_type
    if ct == 'union' then
        local os = {}
        for _, o in ipairs(t.options or {}) do os[#os + 1] = render_type(o, depth + 1) end
        return table.concat(os, ' | ')
    elseif ct == 'array' then return render_type(t.value, depth + 1) .. '[]'
    elseif ct == 'dictionary' or ct == 'LuaCustomTable' then
        return '{[' .. render_type(t.key, depth + 1) .. ']: ' .. render_type(t.value, depth + 1) .. '}'
    elseif ct == 'literal' then
        return type(t.value) == 'string' and ('"' .. t.value .. '"') or tostring(t.value)
    elseif ct == 'type' then return render_type(t.value, depth + 1)
    elseif ct == 'function' then
        local ps = {}
        for _, p in ipairs(t.parameters or {}) do ps[#ps + 1] = render_type(p, depth + 1) end
        return 'function(' .. table.concat(ps, ', ') .. ')'
    elseif ct == 'table' or ct == 'tuple' or ct == 'struct' or ct == 'LuaLazyLoadedValue' then
        return ct
    elseif ct == 'builtin' then return t.name or 'builtin'
    end
    return ct or '?'
end

-- ★ IN CALL ORDER (CART-2104): v6 lists `parameters` ALPHABETICALLY and gives the position in `order`, so walking the
-- array rendered script.on_event as (event, filters?, handler) — 12 of 19 multi-parameter 2.0 sigs were misordered.
local function in_order(params)
    local ps = {}
    for i, p in ipairs(params or {}) do ps[#ps + 1] = { p = p, k = p.order or (i - 1) } end
    table.sort(ps, function (a, b) return a.k < b.k end)
    local out = {}
    for _, x in ipairs(ps) do out[#out + 1] = x.p end
    return out
end

local function method_sig(m)
    local ps = {}
    if m.takes_table then                        -- a single-table argument: {f1=T1, f2?=T2}
        local fields = {}
        for _, p in ipairs(in_order(m.parameters)) do
            fields[#fields + 1] = p.name .. (p.optional and '?' or '') .. '=' .. render_type(p.type)
        end
        ps[1] = '{' .. table.concat(fields, ', ') .. '}'
    else
        for _, p in ipairs(in_order(m.parameters)) do
            ps[#ps + 1] = p.name .. (p.optional and '?' or '') .. ': ' .. render_type(p.type)
        end
    end
    if m.variadic_parameter then
        ps[#ps + 1] = '...: ' .. render_type(m.variadic_parameter.type or 'any')
    end
    local rets = {}
    for _, r in ipairs(m.return_values or {}) do
        rets[#rets + 1] = render_type(r.type) .. (r.optional and '?' or '')
    end
    local sig = '(' .. table.concat(ps, ', ') .. ')'
    if #rets > 0 then sig = sig .. ' -> ' .. table.concat(rets, ', ') end
    return sig
end

-- ── distill the 9 global objects' classes + the free functions ───────────────
local class_by_name = {}
for _, c in ipairs(api.classes) do class_by_name[c.name] = c end

-- BOTH methods AND attributes. Emitting methods only made the member set useless
-- for adjudication: `game.tick`, `game.players`, `game.surfaces` are ATTRIBUTES, so
-- they looked absent, and a genuinely REMOVED name was indistinguishable from a
-- perfectly fine one — `game.entity_prototypes` (renamed to prototypes.entity in
-- 2.0, real porting work) versus `game.tick` (fine). With both kinds in, a miss on
-- a global's member is EVIDENCE, and `complete` below is what lets a consumer rely
-- on that instead of guessing.
local global2class, members, sigs, complete = {}, {}, {}, {}
local n_members, n_attrs = 0, 0
for _, g in ipairs(api.global_objects) do
    global2class[g.name] = g.type
    local c = class_by_name[g.type]
    if c then
        for _, m in ipairs(c.methods or {}) do
            local key = g.type .. '::' .. m.name
            if not members[key] then
                members[key] = true
                sigs[key] = { sig = method_sig(m) }
                n_members = n_members + 1
            end
        end
        for _, a in ipairs(c.attributes or {}) do
            local key = g.type .. '::' .. a.name
            if not members[key] then
                members[key] = true
                -- an attribute has a TYPE and access flags, not a call signature;
                -- rendering it as `: T [read-only]` keeps hover honest about which
                -- kind of member it is
                -- ★ TWO SCHEMA SPELLINGS, AND READING ONLY THE OLD ONE FAILS SILENTLY.
                -- api v5 gives an attribute `type` + boolean `read`/`write`; api v6
                -- (Factorio 2.0) replaced all three with `read_type` / `write_type`,
                -- each present only when that access exists. Reading v5's names against
                -- a v6 document yields nil for every attribute — so render_type(nil)
                -- printed `?` and `a.write` being nil made every writable attribute
                -- read-only. It did not error and it did not warn: all 104 attributes
                -- in the 2.0 profile rendered `: ? [read]` and looked like data.
                -- Member NAMES were unaffected, which is why presence/absence survived
                -- and only the TYPES were quietly wrong.
                local acc, ty = {}, nil
                if a.read_type ~= nil or a.write_type ~= nil then -- v6
                    if a.read_type ~= nil then acc[#acc + 1] = 'read' end
                    if a.write_type ~= nil then acc[#acc + 1] = 'write' end
                    ty = a.read_type ~= nil and a.read_type or a.write_type
                else -- v5
                    if a.read ~= false then acc[#acc + 1] = 'read' end
                    if a.write then acc[#acc + 1] = 'write' end
                    ty = a.type
                end
                sigs[key] = { sig = (': %s [%s]'):format(render_type(ty),
                    table.concat(acc, '/')), attribute = true }
                n_members = n_members + 1
                n_attrs = n_attrs + 1
            end
        end
        -- COMPLETENESS, declared rather than assumed: this class's documented member
        -- surface is now fully enumerated (methods + attributes), so a consumer may
        -- treat a miss as absence. Operators (`[]`, `#`) are deliberately excluded —
        -- they are not name-addressable, so they cannot make a NAME look absent.
        complete[g.type] = true
    end
end
-- ── REGISTRY TEMPLATES: the environment's own idioms, DERIVED (CART-0226) ────
-- greenspun guesses a registry from call sites (a verb called many times with a
-- string key and a callable). A declared export already KNOWS the shape from types,
-- so the same predicate over signatures yields the environment's idioms
-- authoritatively — and a template turns a suggestion into a lint
-- ([[greenspun-is-suggestive]]).
--
-- FOUR KINDS, measured on this export rather than assumed. Only the first is a shape
-- greenspun could ever have suggested; the rest a profile can supply and a call-site
-- heuristic cannot:
--   string-key  a STRING param + a CALLABLE param      commands.add_command
--   dict        one `{[string]: function()}` param      remote.add_interface
--   enum-key    a NAMED-CONCEPT key + a callable        script.on_event (LuaEventType)
--   hook        a callable and NO key at all            script.on_init / on_load
--
-- `order` IS THE CALL POSITION, NOT THE ARRAY INDEX, and this is not a nicety: for
-- add_command the array is [function, help, name] while the orders are 2, 1, 0 — the
-- real call is add_command(name, help, fn). Using the array index would have put the
-- key at arg 3 and the binding would have matched nothing, silently. xlang's `name`
-- field is 1-based, so it is order + 1.
local function looks_str(t)
    if t == 'string' then return true end
    if type(t) == 'table' then
        if t.complex_type == 'union' then
            for _, o in ipairs(t.options or {}) do if looks_str(o) then return true end end
        elseif t.complex_type == 'literal' then return type(t.value) == 'string'
        elseif t.complex_type == 'type' then return looks_str(t.value) end
    end
    return false
end
-- SYMMETRIC with looks_str: see through unions. `handler: function() | nil` is how an
-- optional callback is declared, and a non-union-aware test misses every one — which
-- is exactly what the first measurement did, reporting 0 where there were 5.
local function looks_fn(t)
    if type(t) ~= 'table' then return false end
    if t.complex_type == 'function' then return true end
    if t.complex_type == 'union' then
        for _, o in ipairs(t.options or {}) do if looks_fn(o) then return true end end
    elseif t.complex_type == 'type' then return looks_fn(t.value) end
    return false
end
local function str_fn_dict(t)
    if type(t) ~= 'table' then return false end
    if t.complex_type ~= 'dictionary' and t.complex_type ~= 'LuaCustomTable' then return false end
    return looks_str(t.key) and looks_fn(t.value)
end
local function concept_key(t)
    if type(t) == 'string' and t:match('^Lua') then return t end
    if type(t) == 'table' then
        if t.complex_type == 'union' then
            for _, o in ipairs(t.options or {}) do
                local n = concept_key(o); if n then return n end
            end
        elseif t.complex_type == 'array' or t.complex_type == 'type' then
            return concept_key(t.value)
        end
    end
    return nil
end

local templates, n_tpl = {}, 0
for _, g in ipairs(api.global_objects) do
    local c = class_by_name[g.type]
    for _, m in ipairs((c or {}).methods or {}) do
        local key_arg, fn_arg, dict_arg, key_type
        for _, p in ipairs(m.parameters or {}) do
            local pos = (p.order or 0) + 1
            if str_fn_dict(p.type) then dict_arg = pos
            elseif looks_fn(p.type) then fn_arg = fn_arg or pos
            elseif looks_str(p.type) then key_arg = key_arg or pos
            elseif not key_type then
                local ck = concept_key(p.type)
                if ck then key_arg, key_type = key_arg or pos, ck end
            end
        end
        local kind
        if dict_arg then kind = 'dict'
        elseif fn_arg and key_arg and key_type then kind = 'enum-key'
        elseif fn_arg and key_arg then kind = 'string-key'
        elseif fn_arg then kind = 'hook' end
        if kind then
            n_tpl = n_tpl + 1
            templates[#templates + 1] = {
                verb = g.name .. '.' .. m.name,       -- how mod code writes it
                member = g.type .. '::' .. m.name,    -- owner-precise identity
                via = g.name, kind = kind,
                key = key_arg or dict_arg, fn = fn_arg or dict_arg,
                key_type = key_type,
            }
        end
    end
end
table.sort(templates, function (x, y) return x.verb < y.verb end)

-- ── THE FULL CLASS TABLE — every declared class, NAMES ONLY (CART-0590) ─────
-- A SECOND, additive face of the same export, and deliberately NOT a second
-- artifact: spec/profile/init.lua registers that directory as a validity
-- CONTRIBUTOR and folds every basename into one key, so a new file there
-- cold-invalidates every cached graph on the machine. New fields, same artifact.
--
-- WHAT IT IS FOR, and why it is not the `members` set above. `members` is the
-- OWNER-PRECISE mintable set: the 9 global objects' classes, where a
-- `<global>.<method>` call resolves to exactly one documented owner. That contract
-- is untouched. This table serves a different question — SHAPE MATCHING
-- ([[cartograph-anonymous-types]] "you need the partition, not the name"): the
-- members OBSERVED on an unresolved base are its shape, and a class that declares
-- every one of them is a CANDIDATE. Measured on four 2.0 mods (21082 calls), a
-- shape of >=3 distinct members picks a unique class 94.9% of the time. That is a
-- HYPOTHESIS, not a resolution — lua/cartograph/classmatch.lua carries the hedge.
--
-- ★ `parent` IS LOAD-BEARING AND MUST BE EMITTED. v6 declares `parent` on 79 of
-- the 148 classes, and `insert` is NOT a member of LuaPlayer — it is on LuaControl.
-- A matcher without transitive closure FALSE-ZEROES `player`, the single most
-- observed receiver in the corpus. The closure is the consumer's (a raw table plus
-- the edge is the honest export; a pre-closed one could not say which class
-- actually declared a name).
--
-- METHODS AND ATTRIBUTES BOTH, for the same reason the mintable set takes both:
-- `player.character.insert()` is observed as a chain whose first segment is the
-- ATTRIBUTE `character`, so a methods-only table makes a real member look absent.
-- Operators (`[]`, `#`) stay out — they are not name-addressable.
-- ── EVERY METHOD'S PARAMETER LIST, STRUCTURED (CART-1934) ─────────────────────
-- `sigs` above is a RENDERING for hover, and only for the 9 global objects' classes; a port needs the parameters
-- themselves for every class: `LuaPlayer::set_quick_bar_slot` went (index, filter) -> (page_index, slot_index,
-- filter) in 2.1, a break no name diff sees. Keyed `Class::method` on the DECLARING class (the consumer walks
-- `parent`, as the class table's closure does). A parameter is { n = name, o = optional }, in CALL ORDER:
-- ⚠ v6 lists `parameters` ALPHABETICALLY and gives the position in `order` (set_quick_bar_slot is
-- [filter, index] with orders 1, 0), so the array index is not the position. `tt` = takes ONE table argument
-- (v5 `takes_table`, v6 `format.takes_table`) — its parameters are that table's fields, not positions; `va` = a
-- variadic tail.
local params, n_params = {}, 0
for _, c in ipairs(api.classes or {}) do
    for _, m in ipairs(c.methods or {}) do
        local ps = {}
        for i, p in ipairs(m.parameters or {}) do ps[#ps + 1] = { n = p.name, o = p.optional == true, k = p.order or (i - 1) } end
        table.sort(ps, function (a, b) return a.k < b.k end)
        for _, p in ipairs(ps) do p.k = nil end
        local tt = m.takes_table or (type(m.format) == 'table' and m.format.takes_table) or false
        params[c.name .. '::' .. m.name] = { p = ps, tt = tt == true, va = (m.variadic_parameter ~= nil or m.variadic_type ~= nil) }
        n_params = n_params + 1
    end
end

local classes, n_class, n_parent, n_cmembers = {}, 0, 0, 0
for _, c in ipairs(api.classes or {}) do
    local mem = {}
    for _, m in ipairs(c.methods or {}) do mem[m.name] = true end
    for _, a in ipairs(c.attributes or {}) do mem[a.name] = true end
    for _ in pairs(mem) do n_cmembers = n_cmembers + 1 end
    -- `parent` is a plain class NAME in v5 and v6 (verified: 0 of 148 carry a
    -- list). A future multi-parent spelling would arrive here as a table and must
    -- be handled rather than concatenated into a bogus name, so say so loudly.
    local parent = c.parent
    if parent ~= nil and type(parent) ~= 'string' then
        io.write(('  WARN class %s has a non-string parent (%s) — NOT emitted\n')
            :format(c.name, type(parent)))
        parent = nil
    end
    if parent then n_parent = n_parent + 1 end
    -- (and which ATTRIBUTES may be WRITTEN — an attribute that turned read-only is a port finding a presence set cannot
    -- see: LuaEntity.active / .minable lost their writers in 2.1, CART-1952. v6 `write_type`, v5 `write`)
    local wr
    for _, a in ipairs(c.attributes or {}) do
        local v6 = a.read_type ~= nil or a.write_type ~= nil
        if (v6 and a.write_type ~= nil) or (not v6 and a.write) then
            wr = wr or {}; wr[a.name] = true
        end
    end
    classes[c.name] = { parent = parent, members = mem, abstract = c.abstract or nil, writes = wr }
    n_class = n_class + 1
end

local free, free_sigs, n_free = {}, {}, 0
for _, fn in ipairs(api.global_functions or {}) do
    free[fn.name] = true
    free_sigs[fn.name] = { sig = method_sig(fn) }
    n_free = n_free + 1
end

-- ── THE `defines` TREE, ENUMERATED (CART-0651 (c)) ──────────────────────────
-- `defines` is a closed, documented, versioned set of value namespaces (defines.events.on_tick, defines.inventory.
-- chest), and without it every `defines.x` read was "PRESENT, or not adjudicable" — the root known, the members not.
-- enums[path] = { member = true } for the root and every nested namespace (a define's `values`, and its `subkeys`,
-- which are namespaces of their own: defines.control_behavior.inserter …). A VALUE has no entry: it is a leaf.
-- ⚠ KEPT APART FROM global2class / members on purpose: those are the 9 global OBJECTS, and the minting path and the
-- class consumers read them as classes with receivers; a define is no receiver.
local enums = {}
local function enum_of(path, list)
    local set = enums[path] or {}
    enums[path] = set
    for _, d in ipairs(list or {}) do
        set[d.name] = true
        if d.subkeys or d.values then
            local sub = path .. '.' .. d.name
            enums[sub] = enums[sub] or {}
            for _, v in ipairs(d.values or {}) do enums[sub][v.name] = true end
            if d.subkeys then enum_of(sub, d.subkeys) end
        end
    end
end
if api.defines then enum_of('defines', api.defines) end

local profile = {
    schema = 1, runtime = RUNTIME, lang = 'lua',
    version = api.application_version, api_version = api.api_version,
    -- ⚠ THE SOURCE IS WHERE IT CAME FROM, NOT WHICH TEMP FILE HELD IT. This recorded
    -- the input PATH, so the artifacts on disk named a scratch file from a session that
    -- had ended, and apifetch writes each fetch to a fresh tempname. A stamp is
    -- provenance, and a path that no longer exists is worse than none.
    --
    -- ⚠ THIS DOES NOT MAKE THE ARTIFACT BYTE-REPRODUCIBLE, and it was worth checking
    -- rather than assuming: two runs over the identical document still differ, because
    -- mpack encodes a table in `pairs()` order and that is not stable across processes.
    -- What IS stable is the CONTENT — a decoded deep compare of two runs is 10785
    -- scalars and 0 differences (15053 for the 2.0 artifact). And nothing rests on the
    -- bytes anyway: `profile.stamp_of` is mtime+size, so a re-distil invalidates caches
    -- by construction whatever the encoder does.
    -- ⚠ TWO FACTS, NOT ONE, AND THEY CAN DISAGREE. `origin` is where the document is
    -- published; `input` is the file this artifact was actually distilled from. A local
    -- file that has been edited distils perfectly happily, and an origin URL alone would
    -- vouch for it — so WHAT was distilled is not noise to be replaced, it is the audit trail.
    -- The reverse failure is what prompted this: `source` recorded ONLY the path, so the
    -- shipped artifacts named a tempfile from a session that had ended and a checkout in
    -- an unrelated repo, and neither says where to get the document again.
    -- `origin` is absent for a hand run rather than guessed, and `source` is kept as the
    -- best single answer (origin when known, else the file's name) so existing readers move.
    -- ★ AND `input` IS THE CONTENT, NOT THE PATH (CART-2275): the path was itself the next failure — the shipped 1.1
    -- artifacts named an agent scratchpad and a /tmp/nvim.* tempfile that no longer exist. The sha256 keeps the audit
    -- (an edited copy hashes differently from what `origin` publishes) on any machine.
    stamp = { source = ORIGIN or vim.fs.basename(API), origin = ORIGIN,
        input = require('cartograph.spec.profile').input_record(API, raw),
        application_version = api.application_version,
        api_version = api.api_version, stage = api.stage },
    -- `members` / `complete` are THIS ARTIFACT'S names, and they are deliberate: the
    -- artifact is an INGREDIENT, not a portability target. spec/profile/lua-factorio-11
    -- reads `api.members` / `api.complete` and republishes them as the api_members /
    -- api_complete that portability.provides consults. Renaming them here to match the
    -- consumer looks tidier and silently cuts that bridge (measured: the hand profile's
    -- api_members went empty, so `game.entity_prototypes` degraded from "member of
    -- LuaGameScript" to "namespace game" and stopped being adjudicable as porting work).
    -- If these ever need renaming, move lua-factorio-11.lua in the same commit.
    global2class = global2class, members = members, sigs = sigs,
    complete = complete, -- classes whose member surface is fully enumerated
    -- THE FULL CLASS TABLE (names + parent edge) — the shape-matching face. Additive:
    -- nothing above changes, and a consumer that does not know this field behaves
    -- exactly as before. See the block that builds it.
    classes = classes,
    -- the environment's REGISTRY IDIOMS, derived from the declared signatures. The
    -- hand profile republishes these; xlang composes them with its global defaults so
    -- a discovered registry that MATCHES one is correct platform usage rather than a
    -- finding, and an ad-hoc one that DUPLICATES one is a real finding.
    templates = templates,
    free = free, free_sigs = free_sigs,
    -- the `defines` value namespaces, enumerated (CART-0651): path -> { member = true }; nil when the document has none
    enums = next(enums) and enums or nil,
    -- every class method's parameters in call order (CART-1934): `Class::method` -> { p = { { n, o } }, tt, va }
    params = params,
}

-- arg[4]: another OUTPUT DIRECTORY (a scratch run beside the shipped artifacts; default: the shipped profile dir)
local outdir = (arg and arg[4] and arg[4] ~= '') and arg[4] or (here .. '/../lua/cartograph/spec/profile')
local out = outdir .. '/' .. RUNTIME .. '.mpack'
local tmp = out .. '.tmp.' .. vim.fn.getpid()
local wf = assert(io.open(tmp, 'wb'))
wf:write(vim.mpack.encode(profile)); wf:close()
assert(os.rename(tmp, out))

io.write('=== factoriodistill ===\n')
io.write(('  runtime-api %s (api v%s, %s) — %d classes, %d globals\n'):format(
    api.application_version, api.api_version, api.stage, #api.classes, #api.global_objects))
io.write(('  global objects: %d ; members: %d (%d attributes) ; free fns: %d\n')
    :format(#api.global_objects, n_members, n_attrs, n_free))
for _, g in ipairs(api.global_objects) do
    local c = class_by_name[g.type]
    io.write(('    %-12s -> %-22s %d methods + %d attributes%s\n'):format(g.name,
        g.type, c and #(c.methods or {}) or 0, c and #(c.attributes or {}) or 0,
        complete[g.type] and ' [complete]' or ''))
end
io.write(('  full class table: %d classes, %d with a parent, %d member names\n')
    :format(n_class, n_parent, n_cmembers))
io.write(('  method parameter lists: %d\n'):format(n_params))
io.write(('  registry TEMPLATES derived: %d\n'):format(n_tpl))
for _, t in ipairs(templates) do
    io.write(('    %-34s %-11s key=%s fn=%s%s\n'):format(t.verb, t.kind,
        tostring(t.key), tostring(t.fn),
        t.key_type and (' <' .. t.key_type .. '>') or ''))
end
io.write('  sample: LuaGameScript::print = ' .. (sigs['LuaGameScript::print']
    and sigs['LuaGameScript::print'].sig or '?') .. '\n')
io.write('  wrote ' .. out .. '\n')
