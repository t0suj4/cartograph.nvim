-- CART-2135: a VOCABULARY name (python's `add`, `get`: call words a project def must not absorb — spec.stdlib_names) was
-- ineligible as a function reference everywhere, so `OPS = {'add': add}` minted no `reg` edge to the module's own
-- `def add` (`plus` and `sub` beside it did) and add could read as dead. A bare value mention of such a name now
-- reaches a def of the SAME file; across files the vocabulary still keeps it out.

local ts = require 'cartograph.providers.treesitter'

local function tree(files)
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    for rel, text in pairs(files) do
        local fd = assert(io.open(root .. '/' .. rel, 'w')); fd:write(text); fd:close()
    end
    return root
end
local function regs(d)
    local out = {}
    for _, e in ipairs(d.edges) do
        if e.kind == 'reg' or (e.kind == 'ref' and not e.pop) then out[#out + 1] = e.kind .. ' ' .. e.from .. ' > ' .. e.to end
    end
    table.sort(out)
    return out
end
local FILES = {
    ['a.py'] = 'def add(x):\n    return x + 1\ndef plus(x):\n    return x + 1\nOPS = {\'add\': add, \'plus\': plus}\n'
        .. 'def run(f):\n    return f(1)\ndef use():\n    return run(add)\n',
    -- another file mentions `add` bare: python needs an import to see a.py's add, and the vocabulary keeps it out
    ['b.py'] = 'def other():\n    return add\n',
}

test('vocabulary name: a same-file value mention reaches the def, another file\'s does not (CART-2135)', function ()
    if not parser_available('python') then skip 'no python parser' end
    local root = tree(FILES)
    local d = ts.extract(root)
    local r = regs(d)
    ok(vim.tbl_contains(r, 'reg a.py > a.py::add@0'), 'the dict mention registers add: ' .. vim.inspect(r))
    ok(vim.tbl_contains(r, 'reg a.py > a.py::plus@2'), 'as it does plus')
    for _, x in ipairs(r) do ok(not x:find('b.py', 1, true), 'b.py\'s bare add reaches nothing: ' .. x) end
    vim.fn.delete(root, 'rf')
end)

test('vocabulary name: parallel extraction agrees (CART-2135)', function ()
    if not parser_available('python') then skip 'no python parser' end
    local root = tree(FILES)
    local inline = regs(ts.extract(root))
    local done
    require('cartograph.parallel').extract(root, { workers = 2, batch = 1, on_done = function (x) done = x end })
    vim.wait(120000, function () return done ~= nil end, 50)

    ok(done and done._ipc_bytes ~= nil, 'parallel ran WORKERS, not the inline fallback (CART-2175)')
    ok(done, 'parallel finished')
    eq(inline, regs(done))
    vim.fn.delete(root, 'rf')
end)

test('vocabulary name: a MEMBER name, and a shell word or variable, never take the exemption (CART-2135)', function ()
    if not parser_available('python') then skip 'no python parser' end
    -- django-oscar's string_filters.py: `value.split(separator)` inside `def split` is str.split, not the filter
    local root = tree({ ['f.py'] = 'def split(value, separator=" "):\n    return value.split(separator)\n' })
    for _, x in ipairs(regs(ts.extract(root))) do ok(not x:find('> f.py::split', 1, true), 'a member name reached the def: ' .. x) end
    vim.fn.delete(root, 'rf')
    if not parser_available('bash') then return end
    -- ble.sh: `builtin bind` runs the builtin; `x=exit` is a string; `local exit=0` / "$exit" a variable
    local broot = tree({ ['s.sh'] = table.concat({
        'function bind { builtin bind "$@"; }',
        'function exit { builtin exit "$@"; }',
        'f() { builtin bind -x "x"; local exit=0; done_=exit; return "$exit"; }' }, '\n') .. '\n' })
    for _, x in ipairs(regs(ts.extract(broot))) do
        ok(not x:find('s.sh::bind@', 1, true) and not x:find('s.sh::exit@', 1, true), 'a shell word or variable reached a wrapper: ' .. x)
    end
    vim.fn.delete(broot, 'rf')
end)
