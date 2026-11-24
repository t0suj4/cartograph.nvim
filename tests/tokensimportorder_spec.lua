-- CART-2236: the token provider emitted its import edges in pairs(perfile) order — a hash walk — so two extracts of one
-- tree differed byte-wise (edge order only; found by CART-2181's byte-identity check on 425 gforth files). The edges now
-- follow the file list: sorted when discovered, the caller's order when given.
--
-- (A sortedness check alone is PROBABILISTIC — a hash walk sometimes lands in file order: a mutation run of the bug once
-- passed it. Two given orders, sorted and reversed, cannot both be one hash walk's order, so this check is exact.)

local tok = require 'cartograph.providers.tokens'

test('tokens: import edges follow the file list, in whatever order it is given (CART-2236)', function ()
    local root = vim.fn.tempname()
    vim.fn.mkdir(root, 'p')
    local n, files = 40, {}
    for i = 1, n do
        local name = ('f%03d.fs'):format(i)
        files[#files + 1] = name
        local fd = assert(io.open(root .. '/' .. name, 'w'))
        fd:write((i < n and ('include f%03d.fs\n'):format(i + 1) or '') .. (': w%03d ( -- ) ;\n'):format(i))
        fd:close()
    end
    local function order(list)
        local d = tok.extract(root, { files = list })
        local from = {}
        for _, e in ipairs(d.edges) do if e.kind == 'import' then from[#from + 1] = e.from end end
        return from
    end
    local fwd = order(files)
    local rev_files = {}
    for i = #files, 1, -1 do rev_files[#rev_files + 1] = files[i] end
    local rev = order(rev_files)
    vim.fn.delete(root, 'rf')
    local want_fwd, want_rev = {}, {}
    for i = 1, n - 1 do want_fwd[#want_fwd + 1] = files[i] end
    for i = n - 1, 1, -1 do want_rev[#want_rev + 1] = files[i] end
    eq(want_fwd, fwd, 'the list as given')
    eq(want_rev, rev, 'and reversed: the same edges, in the reversed order')
end)
