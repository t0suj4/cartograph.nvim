-- Small pure helpers shared by otherwise-unrelated modules — kept here once
-- rather than duplicated. `defaults` shallow-merges caller opts over a base
-- table (the brush / textplates projections); `file_reader` builds a memoized,
-- root-relative line reader (the django / symfony adapters read source files to
-- recover routes). Both were byte-identical local copies before this.

local M = {}

--- A fresh table = `base` overlaid by `opts` (opts win). `opts` nil = empty.
--- Shallow — nested values are shared, not copied; `base` is never mutated.
function M.defaults(base, opts)
    local o = {}
    for k, v in pairs(base) do o[k] = v end
    for k, v in pairs(opts or {}) do o[k] = v end
    return o
end

return M
