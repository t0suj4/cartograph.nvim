-- cartograph.apieffects — the generated `effects/1` artifacts, chosen by the tree's declared API version (CART-2396).
-- @langs any
--
-- (Not cartograph.effects, the write-axis effect summaries: this is the HOST API's declared effects, flowpath
-- probes/fields/RULE.md §4's format.) tools/effectsdistill.lua writes spec/profile/lua-factorio-effects-<major.minor>.json
-- from Factorio's runtime-api.json — the MECHANICAL slice: engine globals, event payloads, class names. This module picks
-- the one a tree targets and refuses every other case by name, never a guess:
--   M.load(minor)        -> effects | nil, why     (the artifact for "2.0" / "2.1"; nil when none was generated)
--   M.for_store(store)   -> effects | nil, why     (the lua-factorio profile is active AND the root's info.json
--                                                    `factorio_version` names a generated artifact)
-- A tree whose declared version has no artifact (a 1.1 mod) gets nil: seeding it from another version's payloads would
-- claim fields that version may not have. The effects table: { application_version, globals = { name… },
-- events = { [event] = { fields = { { name, type, optional } } } }, class = { [ClassName] = true } }.
local M = {}

local cache, why = {}, {}
local here = vim.fn.fnamemodify(debug.getinfo(1, 'S').source:sub(2), ':p:h')

function M.load(minor)
    if cache[minor] ~= nil then return cache[minor] or nil, why[minor] end
    local path = ('%s/spec/profile/lua-factorio-effects-%s.json'):format(here, minor)
    local fd = io.open(path, 'rb')
    if not fd then
        cache[minor], why[minor] = false, ('no effects/1 artifact for factorio %s (tools/effectsdistill.lua)'):format(minor)
        return nil, why[minor]
    end
    local ok, d = pcall(vim.json.decode, fd:read('a'))
    fd:close()
    if not ok or type(d) ~= 'table' or d.format ~= 'effects/1' or d.layer ~= 'mechanical' then
        cache[minor], why[minor] = false, ('%s is not a mechanical effects/1 artifact'):format(path)
        return nil, why[minor]
    end
    local e = { application_version = d.application_version, globals = {}, events = d.events or {}, class = {} }
    for _, g in ipairs(d.globals or {}) do e.globals[#e.globals + 1] = g.name end
    for _, c in ipairs(d.classes or {}) do e.class[c] = true end
    cache[minor] = e
    return e
end

--- the effects for the tree in `store`, or nil and why
function M.for_store(store)
    local data = store and store.data or {}
    local okb, rt = pcall(function () return require('cartograph.boundary').runtime_for_lang(data, 'lua') end)
    if not okb or rt ~= 'lua-factorio' then return nil, 'the lua-factorio profile is not active' end
    local root = data.root
    local fd = root and io.open(root .. '/info.json', 'rb')
    if not fd then return nil, 'no info.json at the root' end
    local okj, info = pcall(vim.json.decode, fd:read('a'))
    fd:close()
    local fv = okj and type(info) == 'table' and info.factorio_version
    local minor = type(fv) == 'string' and fv:match('^(%d+%.%d+)')
    if not minor then return nil, 'info.json declares no factorio_version' end
    return M.load(minor)
end

return M
