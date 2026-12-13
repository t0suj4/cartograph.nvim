-- effectsdistill — the MECHANICAL slice of `effects/1` from Factorio's runtime-api.json (CART-2396)
--
--   nvim --headless -u NONE -l tools/effectsdistill.lua <runtime-api.json>
--
-- Writes lua/cartograph/spec/profile/lua-factorio-effects-<major.minor>.json, generated and never hand-edited
-- (flowpath probes/fields/RULE.md §4.1: "Generated from runtime-api.json and keyed by its application_version"). Only
-- what CART-2396's engine-entry seeding reads, the user's decision "handlers and globals seeded from effects/1":
--   globals  the engine's global objects (runtime-api.json `global_objects`, each with its class), plus `defines` and
--            `storage` — neither is a global object of the API file, both are engine-provided at load (`storage`: the
--            user's D2, "Seed as outside now; versioned storage + migrations in a follow-up ticket", CART-2405)
--   events   every event's payload fields: name, type (as the API file writes it: a name, or a complex type object),
--            optional
--   classes  the API's class names (a payload field typed by one is a class instance)
-- The rest of effects/1's mechanical layer (per member: params, returns, raises) and its whole AUTHORED layer are NOT
-- generated here (RULE §6 N4). No network, no graph mutation: metadata in, one JSON artifact out.
local repo = vim.fn.fnamemodify(debug.getinfo(1, 'S').source:sub(2), ':p:h:h')
local path = arg and arg[1]
if not path then io.stderr:write('usage: effectsdistill <runtime-api.json>\n'); os.exit(2) end
local fd = io.open(path, 'rb')
if not fd then io.stderr:write('no runtime-api.json at ' .. path .. '\n'); os.exit(2) end
local A = vim.json.decode(fd:read('a'))
fd:close()

local ver = tostring(A.application_version or '')
local minor = ver:match('^(%d+%.%d+)')
if not minor then io.stderr:write('no application_version in ' .. path .. '\n'); os.exit(2) end

local globals = {}
for _, g in ipairs(A.global_objects or {}) do
    globals[#globals + 1] = { name = g.name, class = type(g.type) == 'string' and g.type or vim.NIL }
end
globals[#globals + 1] = { name = 'defines', class = vim.NIL, note = 'the engine-defined enum table (runtime-api.json `defines`)' }
globals[#globals + 1] = { name = 'storage', class = vim.NIL,
    note = "the mod's persisted table, engine-provided at load; seeded as an outside value (CART-2396 D2; versioned storage + migrations: CART-2405)" }
table.sort(globals, function (a, b) return a.name < b.name end)

local events = {}
for _, e in ipairs(A.events or {}) do
    local fields = {}
    for _, d in ipairs(e.data or {}) do
        fields[#fields + 1] = { name = d.name, type = d.type, optional = d.optional and true or false }
    end
    events[e.name] = { fields = fields }
end

local classes = {}
for _, c in ipairs(A.classes or {}) do classes[#classes + 1] = c.name end
table.sort(classes)

local out = {
    format = 'effects/1',
    api = 'factorio ' .. ver,
    application_version = ver,
    api_version = A.api_version,
    layer = 'mechanical',
    generated_by = 'tools/effectsdistill.lua',
    source = vim.fn.fnamemodify(path, ':t'),
    globals = globals,
    events = events,
    classes = classes,
}
local dst = ('%s/lua/cartograph/spec/profile/lua-factorio-effects-%s.json'):format(repo, minor)
local w = assert(io.open(dst, 'wb'))
w:write(vim.json.encode(out), '\n')
w:close()
local ne = 0
for _ in pairs(events) do ne = ne + 1 end
io.write(('effects/1 (mechanical) factorio %s: %d globals, %d events, %d classes -> %s\n'):format(
    ver, #globals, ne, #classes, vim.fn.fnamemodify(dst, ':~:.')))
