-- cartograph.conserve (CART-2404): flowpath's conservation checker, transplanted by hand. The reference is the Lean checker:
-- tests/fixtures/conserve_reference.json holds certificates with the text and exit code `flowdump conserve` gave each.

local M = require 'cartograph.conserve'

test('conserve: every stored certificate gives the reference\'s text and exit code (CART-2404)', function ()
    local fd = assert(io.open(repo('tests/fixtures/conserve_reference.json')))
    local D = vim.json.decode(fd:read('a')); fd:close()
    local exits, bad = {}, {}
    for _, c in ipairs(D.cases) do
        local R = M.check(c.cert)
        local got = table.concat(M.lines(R, 'CERT'), '\n')
        exits[c.exit] = (exits[c.exit] or 0) + 1
        if got ~= c.out or R.exit ~= c.exit then bad[#bad + 1] = ('%s\n  got  %d %s\n  want %d %s'):format(c.name, R.exit, got, c.exit, c.out) end
    end
    eq('', table.concat(bad, '\n'), #bad .. ' differ')
    -- (the set still exercises all three outcomes)
    ok(exits[0] > 20 and exits[1] > 40 and exits[2] > 20, vim.inspect(exits))
end)

-- What the reference cannot show, because its annotation and witness are always right: the checks on them
test('conserve: an annotation that is not closed is `unchecked`, and a broken witness is refused', function ()
    local C = assert(M.read('{"format":"conserve/1","nodes":[{"id":0},{"id":1},{"id":2}],"succ":[[1,2],[2],[]],"exit":[2],'
        .. '"tokens":[{"birth":0,"rebirth":"dead","labels":[{"node":1,"lo":1,"hi":1}]}]}'))
    eq({}, M.problems(C))
    local g = M.graph(C, C.tokens[1])
    local A = M.annotate(g)
    eq('may-loss', M.verdict(g, A, 0))
    -- (every single dropped count of a reached node is seen)
    for v = 0, 2 do
        for b = 1, 6 do
            if A[v][b] then
                A[v][b] = false
                eq('unchecked', M.verdict(g, A, 0), ('node %d without flag %d'):format(v, b))
                A[v][b] = true
            end
        end
    end
    local w = M.findW(g, A, 0, 0, false)
    eq({ { 0, 0 }, { 2, 0 } }, w, 'the path that skips node 1')
    local function val(x) local c, u = M.validW(g, x); return c and { c, u } or 'invalid' end
    eq({ 0, false }, val(w))
    eq({ 1, false }, val({ { 0, 0 }, { 1, 1 }, { 2, 0 } }), 'the other path consumes one')
    eq('invalid', val({ { 0, 0 }, { 1, 1 } }), 'it ends at no exit')
    eq('invalid', val({ { 1, 1 }, { 0, 0 }, { 2, 0 } }), 'no such edge')
    eq('invalid', val({ { 0, 0 }, { 1, 0 }, { 2, 0 } }), 'the label does not allow 0 units')
    eq('invalid', val({ { 0, 0 }, { 1, 2 }, { 2, 0 } }), 'nor 2')
    eq('invalid', val({}), 'no path at all')
    eq(nil, M.findW(g, A, 0, 2, false), 'no path consumes two')
end)

test('conserve: the toolbelt entry answers from a file, and names a file it cannot read (CART-2404)', function ()
    local e = assert(require('cartograph.toolbelt').load('conserve-check'))
    local v = e.measure(nil, { file = '/nonexistent/c.json' })
    eq(false, (e.claim(v)))
    ok(v.error:find('cannot read the certificate', 1, true), v.error)
    local p = vim.fn.tempname()
    local fd = assert(io.open(p, 'w')); fd:write('{"format":"conserve/1"}'); fd:close()
    local held, why = e.claim(e.measure(nil, { file = p }))
    vim.fn.delete(p)
    ok(held and why:find('nothing was checked', 1, true), 'a certificate without a removal says so: ' .. why)
end)
