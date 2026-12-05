-- SIZES: what every `sizeof(<operand>)` of a unit is, as the COMPILER sizes it — the unit's own text, with its own flags,
-- plus one `char __cart_sz_<i>[sizeof(<operand>)];` per operand its preprocessed text holds, compiled to assembly
-- (`gcc -S`: nothing linked, a unit-local struct sized too) and read back from the `.size` / `.comm` lines. An operand
-- that is no type in file scope (`sizeof(localvar)`) is refused by the compiler: dropped, and the rest recompiled.
-- -> { [unit name] = { [operand text, whitespace collapsed] = bytes } }
local function norm(t)
    -- (whitespace collapsed; outer parentheses stripped while the whole operand is one balanced group — as cinterp does)
    t = vim.trim((t or ''):gsub('%s+', ' '))
    while t:match('^%b()$') do t = vim.trim(t:sub(2, -2)) end
    return t
end

return {
    fact = 'sizes',
    needs = { 'sources', 'compdb' },
    summary = 'every sizeof operand a unit holds, sized by the compiler (gcc -S on the unit itself)',
    norm = norm,
    derive = function (_, got)
        local F = require 'cartograph.cinterp.facts'
        local db = got.compdb
        local byname = {}
        for _, u in ipairs(db.units) do
            local name = u.file:sub(1, #db.dir + 1) == db.dir .. '/' and u.file:sub(#db.dir + 2) or u.file
            byname[name] = u
        end
        local jobs = {}
        for _, s in ipairs(got.sources.units) do
            local u = byname[s.name]
            local ops, seen = {}, {}
            for arg in s.text:gmatch('%f[%w_]sizeof%s*(%b())') do
                local o = norm(arg)
                if o ~= '' and not seen[o] then seen[o] = true; ops[#ops + 1] = o end
            end
            if u and #ops > 0 then jobs[#jobs + 1] = { name = s.name, u = u, ops = ops, raw = F.readfile(u.file) or '' } end
        end
        -- (one compiler probe per unit — cinterp.facts.probe, CART-1254 — sixteen compiling at a time; an operand the
        -- compiler refuses is dropped and the rest compiled again)
        local out = {}
        local pending = {}
        for _, j in ipairs(jobs) do
            local exprs = {}
            for i, o in ipairs(j.ops) do exprs[i] = ('sizeof(%s)'):format(o) end
            j.p = F.probe(j.u, exprs, { tag = 'sz', raw = j.raw, env = db.env, tries = 4 })
            pending[#pending + 1] = j
        end
        while #pending > 0 do
            local batch = {}
            for i = 1, math.min(16, #pending) do batch[i] = table.remove(pending, 1) end
            for _, j in ipairs(batch) do j.p:launch() end
            for _, j in ipairs(batch) do
                local st, m = j.p:collect()
                if st == 'done' then
                    local t = {}
                    for i, o in ipairs(j.ops) do if m[i] then t[o] = m[i] end end
                    out[j.name] = t
                elseif st == 'retry' then pending[#pending + 1] = j end
            end
        end
        -- (a tree with no sizeof — or none the compiler sizes — has an EMPTY table: nothing to size is an answer)
        return out
    end,
}
