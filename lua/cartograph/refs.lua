-- The reference layer (pure). Node IDS embed line numbers and never leave
-- the session; anything durable — pins, staged plans, journals — holds a
-- REF instead and resolves it at use time:
--
--   ref = { file, kind, name, ordinal?, witness?, body? }
--
-- The WITNESS is the clone detector's insight reused as identity evidence:
-- df shape + param count + callee set — insensitive to renames and moves,
-- sensitive to what the function does. It disambiguates reordered
-- same-named siblings, detects probable renames (offered, never assumed),
-- and lets a transaction verify at commit time that what it staged still
-- looks like what it staged.
--
-- Resolution policy, edit by edit: edits elsewhere survive; body edits
-- survive with a drift note; renames break by name and recover by witness
-- WITH a note; true clones (identical witnesses) refuse loudly; deletion
-- is 'missing', which is the truth.
--
-- ★ THE WITNESS IS A SHAPE, NOT A BODY (CART-1154): `return x * 2` and `return x + 1` share it (12,149 such pairs on
-- lua/cartograph — the witness-shape-collision discovery). Rename succession asked for a UNIQUE witness among what
-- REMAINS in the file, so the moment the real target left, a same-shaped sibling became "unique" and the ref followed
-- it. BODY (refs.body: a hash of the node's text with its own name masked) is the stricter witness, used ONLY for
-- succession — a rename keeps the body, so a successor must match it; the shape keeps its other jobs (drift, same-named
-- siblings), where a body edit must not break identity. A ref minted before `body` existed keeps the shape-only rule.

local M = {}

--- Behavior witness for a node: a small stable hash over df shape,
--- param count and callee names. nil when the node has no data flow
--- (blocks, vars — those fall back to name resolution).
---@param node table
---@param callees string[]?  callee names of this node's calls
function M.witness(node, callees)
    local dfa = require 'cartograph.df'
    if not dfa.present(node) then return nil end
    local sig = { tostring(#(node.params or {})) }
    for _, st in ipairs(dfa.stmts(node)) do
        local deps = {}
        for _, d in ipairs(st.dep or {}) do deps[#deps + 1] = d.from end
        table.sort(deps)
        sig[#sig + 1] = ('%d/%d/%s'):format(
            #(st.def or {}), #(st.use or {}), table.concat(deps, ','))
    end
    local cs = {}
    for _, x in ipairs(callees or {}) do cs[#cs + 1] = x end
    table.sort(cs)
    sig[#sig + 1] = table.concat(cs, ',')
    local s = table.concat(sig, ';')
    local h = 5381
    for i = 1, #s do
        h = (h * 33 + s:byte(i)) % 4294967296
    end
    return ('%08x'):format(h)
end

--- The BODY witness: a hash of a node's source text with whitespace runs collapsed and its OWN name masked (the full
--- name, then its last segment as a word — a recursive call by the bare name), so a rename keeps it and any other edit
--- moves it. `text` = the node's lines joined; nil when there is no text.
---@param text string|nil
---@param name string|nil
function M.body(text, name)
    if type(text) ~= 'string' or text == '' then return nil end
    if type(name) == 'string' and name ~= '' then
        -- (as WORDS: a bare `f` masked inside `function` would mask the body, not the name)
        text = text:gsub('%f[%w_]' .. name:gsub('(%W)', '%%%1') .. '%f[^%w_]', '\0')
        local seg = name:match('[^.:]+$')
        if seg and seg ~= name and seg:match('^[%w_]+$') then
            text = text:gsub('%f[%w_]' .. seg .. '%f[^%w_]', '\0')
        end
    end
    text = text:gsub('%s+', ' ')
    return vim.fn.sha256(text):sub(1, 16)
end

--- Build the ref for a node. `siblings` = same-file nodes of the same
--- kind and name (including the node itself); an ordinal is only present
--- when there is more than one.
function M.of(node, siblings, callees, body)
    local ordinal
    if siblings and #siblings > 1 then
        local sorted = {}
        for _, s in ipairs(siblings) do sorted[#sorted + 1] = s end
        table.sort(sorted, function (a, b) return (a.order or 0) < (b.order or 0) end)
        for i, s in ipairs(sorted) do
            if s.id == node.id then ordinal = i break end
        end
    end
    return { file = node.file, kind = node.kind, name = node.name,
        ordinal = ordinal, witness = M.witness(node, callees), body = body }
end

--- Resolve a ref against candidate nodes. `ctx.callees(node)` supplies
--- callee names; `ctx.all` (optional) enables rename recovery over the
--- ref's whole file; `ctx.body(node)` (optional) supplies a node's refs.body,
--- which a ref carrying `body` demands of its successor. Returns (id, note?) or (nil, why).
--- note = nil is a clean resolve; 'witness drifted…' and 'renamed?…'
--- are for the caller to judge.
function M.resolve(ref, candidates, ctx)
    ctx = ctx or {}
    local callees = ctx.callees or function () return nil end
    local cands = {}
    for _, n in ipairs(candidates or {}) do
        if n.file == ref.file and n.kind == ref.kind and n.name == ref.name then
            cands[#cands + 1] = n
        end
    end
    if #cands == 0 then
        -- rename succession: same file and kind, any name, UNIQUE witness — and, for a ref that carries one, the same
        -- BODY (a same-shaped sibling is not a successor: CART-1154). No body here to compare = no succession.
        if ref.witness and ctx.all then
            local hit
            local body = ref.body and (ctx.body or function () return nil end)
            for _, n in ipairs(ctx.all) do
                if n.file == ref.file and n.kind == ref.kind
                    and M.witness(n, callees(n)) == ref.witness
                    and (not body or body(n) == ref.body) then
                    if hit then hit = false break end
                    hit = n
                end
            end
            if hit then
                return hit.id, ("renamed? now '%s'"):format(hit.name)
            end
        end
        return nil, 'missing'
    end
    if #cands == 1 then
        local w = ref.witness and M.witness(cands[1], callees(cands[1]))
        return cands[1].id,
            (ref.witness and w and w ~= ref.witness)
                and 'witness drifted (body changed)' or nil
    end
    -- several same-named siblings: the witness picks; identical witnesses
    -- (true clones) fall through to the ordinal; still tied -> refuse
    if ref.witness then
        local hit
        for _, n in ipairs(cands) do
            if M.witness(n, callees(n)) == ref.witness then
                if hit then hit = false break end
                hit = n
            end
        end
        if hit then return hit.id end
    end
    if ref.ordinal then
        table.sort(cands, function (a, b) return (a.order or 0) < (b.order or 0) end)
        if cands[ref.ordinal] then
            return cands[ref.ordinal].id, 'by ordinal (witnesses inconclusive)'
        end
    end
    return nil, ('ambiguous: %d same-named candidates'):format(#cands)
end

--- ★ ONE TAIL RULE (CART-0718, moved here CART-1989): `name` ends with `query` after a `.` or `:` (`M.foo`, `M:foo`,
--- `T::foo` ~ `foo`), case-insensitive. node_find's match, the agent's ref fallback and the tactic ref params share it, so
--- no two surfaces disagree about whether a tail is a name.
function M.tail_match(name, query)
    local ln, lq = tostring(name):lower(), tostring(query):lower()
    return ln ~= lq and ln:match('[.:]' .. lq:gsub('(%W)', '%%%1') .. '$') ~= nil
end

return M
