-- CONSERVE-CHECK (discovery, CART-2404): a `conserve/1` certificate says, for one handler, where an item is removed, which
-- program points may consume it and how the handler runs; this checks whether every path puts the item back exactly once.
-- flowpath's `flowdump conserve`, transplanted (cartograph.conserve): the same verdicts, witnesses and refusals.
-- Params: file (the certificate, absolute or relative to the root).
-- The CLAIM: the certificate is well formed and each verdict is the one it claims. The labels are taken as given: a wrong
-- label gives a wrong verdict, and nothing here reads the program. Cartograph does not produce certificates.
local C = require 'cartograph.conserve'

local function cert(labels, claim, more)
    return ('{"format":"conserve/1","scope":{"handler":"m.lua::h","errors":"aborted","end":"handler-return"},'
        .. '"nodes":[{"id":0,"at":"m.lua:3","kind":"call remove"},{"id":1,"at":"m.lua:4","kind":"branch"},'
        .. '{"id":2,"at":"m.lua:5","kind":"call spill"},{"id":3,"at":"m.lua:7","kind":"exit"}],'
        .. '"succ":[[1],[2,3],[3],[]],"exit":[3],"tokens":[{"birth":0,"what":"player.remove_item","claim":"%s","rebirth":"dead",'
        .. '"labels":[%s]}]%s}'):format(claim, labels, more or '')
end
local SPILL = '{"node":2,"lo":1,"hi":1,"why":"spills all of it"}'

return {
    name = 'conserve-check',
    kind = 'discovery',
    tags = { 'find', 'check', 'effects' },
    measures = 'CART-2404',
    summary = 'check a conserve/1 certificate (flowpath\'s format): does every path from a removal consume the item exactly once? Per removal conserved / loss / duplication / may-… with a witness path / unknown with the unsettled effects; a malformed certificate is refused with every reason. The labels are taken as given: no program is read',
    params = { file = 'string' },
    measure = function (store, p)
        local root = store and store.data and store.data.root
        local path = p.file:sub(1, 1) == '/' and p.file or ((root and (root .. '/') or '') .. p.file)
        local fd, why = io.open(path, 'rb')
        if not fd then return { error = 'cannot read the certificate: ' .. tostring(why) } end
        local s = fd:read('a')
        fd:close()
        if not s then return { error = 'cannot read the certificate: ' .. path .. ' is no file' } end
        local r = C.check(s)
        if r.unreadable then return { error = 'the certificate is no conserve/1 JSON: ' .. r.unreadable } end
        r.lines = C.lines(r, p.file)
        return r
    end,
    claim = function (v)
        if v.error then return false, v.error end
        if #v.refused > 0 then return false, 'certificate refused: ' .. table.concat(v.refused, ', ') end
        if #v.tokens == 0 then return v.exit == 0, 'well formed, but it tracks no removal: nothing was checked' end
        local said = {}
        for i, t in ipairs(v.tokens) do
            said[i] = ('%s @ %s: %s%s'):format(t.what, t.at, t.verdict, t.agrees and '' or (' (the certificate claims ' .. t.claim .. ')'))
        end
        return v.exit == 0, table.concat(said, '; ')
    end,
    examples = {
        {
            name = 'a branch that puts nothing back: may-loss, with the path that loses it',
            files = { ['c.json'] = cert(SPILL, 'may-loss') },
            params = { file = 'c.json' },
            expect = { holds = true, check = function (v)
                local w = v.tokens[1].witness[1]
                return #v.tokens[1].witness == 1 and w.count == 0 and w.valid
                    and table.concat(w.path, ' ') == 'm.lua:3 call remove[0] m.lua:4 branch[0] m.lua:7 exit[0]', vim.inspect(v.tokens)
            end },
        },
        {
            name = 'the same certificate claiming `conserved`: the claim does not hold',
            files = { ['c.json'] = cert(SPILL, 'conserved') },
            params = { file = 'c.json' },
            expect = { holds = false, check = function (v) return v.exit == 1 and v.tokens[1].verdict == 'may-loss', vim.inspect(v.tokens) end },
        },
        {
            name = 'an effect nobody settled: unknown, and it says which one',
            files = { ['c.json'] = cert('{"node":1,"lo":1,"hi":1,"unk":true}', 'unknown') },
            params = { file = 'c.json' },
            expect = { holds = true, check = function (v) return vim.deep_equal(v.tokens[1].unsettled, { 'm.lua:4 branch' }), vim.inspect(v.tokens) end },
        },
        {
            name = 'a key it does not know is refused, never skipped: it could have changed the meaning',
            files = { ['c.json'] = cert(SPILL, 'may-loss', ',"assume":"no events"') },
            params = { file = 'c.json' },
            expect = { holds = false, check = function (v) return vim.deep_equal(v.refused, { 'unknown key assume (fail closed)' }), vim.inspect(v.refused) end },
        },
    },
}
