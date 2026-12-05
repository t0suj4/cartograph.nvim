-- cartograph.modload — REQUIRE A MODULE BY NAME, TELLING "NOT THERE" FROM "BROKEN" (CART-1156, CART-2379).
--
-- `pcall(require, name)` read every error as absence: a module that RAISED while loading — or failed for want of its
-- OWN dependency — became "no such module", and its caller fell back to a default (a language with no spec, an
-- ecosystem with no layout rules, a profile replaced by a distilled blob) with nothing said. Only the module's own
-- not-found is absence; anything else is broken, and raises naming the module.
--   require(name) -> the module (any value require returns) | nil (the module itself does not exist) | raises
local M = {}

function M.require(name)
    local ok, mod = pcall(require, name)
    if ok then return mod end
    -- (the not-found message names THIS module; a missing dependency of it names that one, and is broken)
    if tostring(mod):find(("module '%s' not found"):format(name), 1, true) then return nil end
    error(('module %s is broken: %s'):format(name, tostring(mod)), 0)
end

return M
