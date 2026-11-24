-- CART-2269: a bash word that is TEXT is no function reference. Where tree-sitter-bash tears (blesh core-complete.sh's
-- `elif`), a quoted string falls apart into words glued to its expansions, and `"${sgr1}ble-sabbrev$sgr0 …"` minted
-- ref auto-complete.idle -> ble-sabbrev. A word glued to an expansion in a concatenation is text: it stays a mention
-- and loses fn-ref eligibility. NOT "anywhere under an ERROR" — tree-sitter-bash wraps whole
-- files in one (blesh contrib/histdb.bash), and real callback arguments live there.

local ts = require 'cartograph.providers.treesitter'

local function refs_to(src, target)
    local root = vim.fn.tempname()
    vim.fn.mkdir(root, 'p')
    local fd = assert(io.open(root .. '/a.sh', 'w')); fd:write(src); fd:close()
    local d = ts.extract(root)
    vim.fn.delete(root, 'rf')
    local out = {}
    for _, e in ipairs(d.edges) do
        if (e.kind == 'ref' or e.kind == 'reg') and e.to:match('::' .. target:gsub('%p', '%%%0') .. '@') then
            out[#out + 1] = e.from:gsub('^a%.sh::', ''):gsub('@%d+$', '') .. ' ' .. e.kind
        end
    end
    table.sort(out)
    return out
end

test('bash: a word glued to an expansion names no function; a plain word argument still does (CART-2269)', function ()
    if not parser_available('bash') then skip 'no bash parser' end
    local src = table.concat({
        'ble-sabbrev() { :; }',
        'register() { "$@"; }',                 -- (a corpus function: its argument words may name functions, CART-2264)
        'glued() { x=${a}ble-sabbrev$b; }',     -- a concatenation: text, not a reference
        'plain() { register ble-sabbrev; }',    -- a bare word naming the function: a reference
    }, '\n') .. '\n'
    eq({ 'plain ref' }, refs_to(src, 'ble-sabbrev'))
end)
