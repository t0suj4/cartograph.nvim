-- CART-2281: an argument array is a CALLABLE only as `[$obj_or_class, 'method']` — exactly two POSITIONAL elements, the
-- second a string. callable_arg took any array of two or more ending in a string, and a keyed element's first named
-- child is its KEY, so `['user' => $u, 'mode' => 'x']` read as a callable named `mode`: greenspun counted every keyed
-- array argument as a registry's callable, and find_handler could resolve the key as a handler.

local ts = require 'cartograph.providers.treesitter'
local argv = require 'cartograph.argv'

local function project(files)
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    for rel, text in pairs(files) do
        local fd = assert(io.open(root .. '/' .. rel, 'w')); fd:write(text); fd:close()
    end
    return root
end

test('callable_arg: exactly two positional elements, the second a string — a keyed or longer array is an expression (CART-2281)', function ()
    if not parser_available('php') then skip 'no php parser' end
    local root = project { ['r.php'] = table.concat({
        '<?php',
        "reg('a', [$w, 'log']);",
        "reg('b', array('Worker', 'work'));",
        "reg('c', ['user' => $u, 'mode' => 'x']);",
        "reg('d', [$a, 'b', 'c']);",
        "reg('e', ['k' => $x, 'm']);",
        "reg('f', [&$w, 'log']);",
        "reg('g', ['only']);",
    }, '\n') .. '\n' }
    local data = ts.extract(root)
    vim.fn.delete(root, 'rf')
    local got = {}
    for _, c in ipairs(data.calls) do
        if c.callee == 'reg' then
            local a = argv.at(c, 2)
            got[argv.str(c, 1)] = a.k .. (a.name and (':' .. a.name) or '')
        end
    end
    eq({ a = 'callable:log', b = 'callable:work', c = 'expr', d = 'expr', e = 'expr', f = 'callable:log', g = 'expr' }, got)
end)

test('greenspun: an argument of KEYED arrays is no callable, so it makes no registry (CART-2281)', function ()
    if not parser_available('php') then skip 'no php parser' end
    local g = require 'cartograph.greenspun'
    local root = project { ['r.php'] = table.concat({
        '<?php',
        "page('alpha', ['user' => $u, 'mode' => 'x']);",
        "page('beta', ['user' => $u, 'mode' => 'y']);",
        "page('gamma', ['user' => $u, 'mode' => 'z']);",
        "show('alpha');", "show('beta');",
        "on('one', [$w, 'a']);", "on('two', [$w, 'b']);", "on('three', [$w, 'c']);",
        "fire('one');", "fire('two');",
    }, '\n') .. '\n' }
    local data = ts.extract(root)
    data.root = root
    local v = {}
    for _, b in ipairs(g.registries(data)) do v[b.export.verb] = b end
    vim.fn.delete(root, 'rf')
    eq(nil, v.page, 'three keyed arrays are no callables')
    ok(v.on, 'the control: three real array callables still make one')
end)
