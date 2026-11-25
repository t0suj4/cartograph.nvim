-- NUMBERS: the number tag (the one `tvisnumber` holds for) at several VALUES — a check may accept 10 and refuse 1.5 —
-- each a representative of its own that joins back into the tag. ⚠ adds the variants to reps.tag.
return {
    fact = 'numbers',
    needs = { 'reps' },
    summary = 'the number tag at several values (10, 1.5, 0, -1, 3), each its own representative',
    derive = function (_, got)
        local R = got.reps
        if not R.matrix then return nil, 'the representatives carry no tvis* predicate matrix' end
        local numtag
        for name in pairs(R.tag) do if R.matrix.tvisnumber and R.matrix.tvisnumber[name] == 1 then numtag = name end end
        if not numtag then return nil, 'no tag tvisnumber holds for' end
        local out = { numtag = numtag, numvars = {}, numof = {} }
        local f64_bits = require('cartograph.bitcast').f64_bits -- (CART-1588: a union, never a pointer-cast pun)
        for i, v in ipairs({ 10, 1.5, 0, -1, 3 }) do
            local u = f64_bits(v)
            local nm = numtag .. '#' .. i
            R.tag[nm] = { value = R.tag[numtag].value, u64 = ('%08x%08x'):format(tonumber(bit.rshift(u, 32)), tonumber(bit.band(u, 0xffffffff))) }
            out.numvars[#out.numvars + 1] = nm
            out.numof[nm] = numtag
        end
        return out
    end,
}
