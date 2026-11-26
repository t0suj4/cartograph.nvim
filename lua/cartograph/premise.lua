-- ★★ ONE PREMISE RECORD (CART-1902, step 1 of the conditional promise — CART-0516's survey). A hedged claim stands on
-- premises, each independently dischargeable; the claim may be PROMOTED only when every one of them is discharged. Three
-- carriers held that shape apart and none said whether its list was WHOLE: effects' hedges (`h` / `gh`, kept to HCAP per
-- summary — 37.7% of self's hedged summaries held a truncated list), the param predicates (`gp` / `gh`) and flowtype's
-- R.assumes (the contracts a whole answer stands on, exact by drop-one). So a check "every LISTED premise discharged"
-- could promote a claim whose unlisted premise was not.
--
--   { claim = <what is claimed>, premises = { { kind, at, discharge }, … }, complete = bool, n = <total premises> }
--
-- Conjunctive; `discharge` is the premise's own discharge condition where it has one (a guarded hedge's ±param
-- predicate). `complete` is false exactly when premises exist that the list does not carry (n > #premises): such a claim
-- is NON-PROMOTABLE whatever happens to the listed ones. gw (a quantified fact over write occurrences) is not this shape
-- and stays out.
local M = {}

--- a record; `n` the total premise count when the list may be truncated (nil = the list is all of them)
function M.record(claim, premises, n)
    premises = premises or {}
    n = n or #premises
    return { claim = claim, premises = premises, n = n, complete = n <= #premises }
end

--- may the claim be promoted? Only a COMPLETE record whose every premise `discharged(p)` says is discharged — an
--- incomplete list is never promotable, the unlisted premises being undischarged by default
function M.promotable(rec, discharged)
    if not (rec and rec.complete) then return false end
    for _, p in ipairs(rec.premises) do
        if not discharged(p) then return false end
    end
    return true
end

--- an effects summary's premises (effects.lua): its hedges — `h` (unguarded) and `gh` ({ why, ±param }: discharged where
--- the caller's argument decides the predicate false) — and its tier flags, each a premise of the purity claim
function M.of_summary(sum, claim)
    if not sum then return nil end
    local ps = {}
    for _, why in ipairs(sum.h or {}) do ps[#ps + 1] = { kind = 'hedge', at = why } end
    for _, x in ipairs(sum.gh or {}) do ps[#ps + 1] = { kind = 'hedge', at = x[1], discharge = x[2] } end
    local flags = 0
    local function flag(on, kind, at) if on then flags = flags + 1; ps[#ps + 1] = { kind = kind, at = at } end end
    flag(sum.over, 'overflow', 'the write set past its cap')
    flag(sum.mh, 'method-name', 'a method matched to a builtin by name')
    flag(sum.jp, 'join', 'an ambiguous call joined over its candidates')
    flag(sum.cpo ~= nil and next(sum.cpo) ~= nil, 'pending-arg', 'calls a function it is handed')
    local n = (sum.nh or #(sum.h or {})) + (sum.ngh or #(sum.gh or {})) + flags
    return M.record(claim or 'purity', ps, n)
end

--- flowtype's R.assumes(c): the entry contracts a WHOLE answer stands on — exact by drop-one, so complete
function M.of_assumes(ids, claim)
    if not ids then return nil end
    local ps = {}
    for _, id in ipairs(ids) do ps[#ps + 1] = { kind = 'contract', at = id } end
    return M.record(claim or 'whole answer', ps)
end

return M
