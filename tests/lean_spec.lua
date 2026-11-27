-- CART-1882: a Lean 4 spec (tree-sitter-lean, installed through pkgit after vetting). Definitions named by their
-- namespace, references joined by name — a DOTTED one only as an exact suffix of a definition's full name, never a tail
-- guess — the names a declaration binds shadowing globals, imports, and a definition torn only when its NAME or its
-- namespace is damaged, not when its proof body is.

local ts = require 'cartograph.providers.treesitter'

local function extract(files)
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    for rel, src in pairs(files) do
        vim.fn.mkdir(vim.fn.fnamemodify(root .. '/' .. rel, ':h'), 'p')
        local fd = assert(io.open(root .. '/' .. rel, 'w')); fd:write(src); fd:close()
    end
    local data = ts.extract(root)
    vim.fn.delete(root, 'rf')
    return data
end
local function nodes(data)
    local out = {}
    for _, n in ipairs(data.nodes) do if n.kind ~= 'module' and n.kind ~= 'region' then out[n.name] = n end end
    return out
end
-- the target of the reference spelled `full` (or the bare callee) in function `fn`
local function to_of(data, fn, full)
    for _, c in ipairs(data.calls) do
        if tostring(c.fn):find('::' .. fn .. '@', 1, true) and (c.full or c.callee) == full then return c.to or false end
    end
end

local A = table.concat({
    'namespace Foo',
    'theorem cinv_step (n : Nat) : n = n := rfl',
    'def kill_call (x : Nat) : Nat := x + 1',
    'def map (x : Nat) : Nat := x',
    'section S',
    'def inner (y : Nat) : Nat := kill_call y',
    'end S',
    'namespace Bar',
    'def deep : Nat := 1',
    'end Bar',
    'theorem uses (h : 1 = 1) (y : Nat) : 1 = 1 := by',
    '  simp [cinv_step, Bar.deep]',
    '  exact h.symm',
    'def lists (xs : List Nat) : List Nat := List.map id xs',
    'def fld (T : Nat) : Nat := T.hp',
    'def caller (y : Nat) : Nat := kill_call y',
    'structure Window where',
    '  call : Nat',
    'end Foo',
    'theorem outer : True := by',
    '  apply Foo.cinv_step',
}, '\n') .. '\n'

test('lean: definitions are named by their namespace; structures are type nodes (CART-1882)', function ()
    if not parser_available('lean') then skip 'no lean parser' end
    local N = nodes(extract({ ['A.lean'] = A }))
    for _, want in ipairs({ 'Foo.cinv_step', 'Foo.kill_call', 'Foo.inner', 'Foo.Bar.deep', 'Foo.uses', 'outer' }) do
        ok(N[want] and N[want].kind == 'function', want .. ': ' .. vim.inspect(vim.tbl_keys(N)))
    end
    eq(nil, N['Foo.S.inner'], 'a section adds no namespace')
    ok(N['Window'] and N['Window'].ctype == 'struct', 'a structure is a type node')
end)

test('lean: references resolve by namespace suffix; a dotted name never by its tail (CART-1882)', function ()
    if not parser_available('lean') then skip 'no lean parser' end
    local data = extract({ ['A.lean'] = A })
    eq('A.lean::Foo.cinv_step@1', to_of(data, 'Foo.uses', 'cinv_step'), 'a bare name inside the namespace')
    eq('A.lean::Foo.Bar.deep@8', to_of(data, 'Foo.uses', 'Bar.deep'), 'a dotted SUFFIX of the full name')
    eq('A.lean::Foo.cinv_step@1', to_of(data, 'outer', 'Foo.cinv_step'), 'fully qualified, outside the namespace')
    eq('A.lean::Foo.kill_call@2', to_of(data, 'Foo.inner', 'kill_call'), 'inside a section')
    eq(false, to_of(data, 'Foo.lists', 'List.map'), 'List.map is not this tree\'s Foo.map — no tail guess')
    eq(nil, to_of(data, 'Foo.fld', 'T.hp'), 'dot notation on a BINDER: a projection off a local, no reference')
    eq(nil, to_of(data, 'Foo.uses', 'h.symm'), 'a projection off a LOCAL is no reference at all')
    eq(false, to_of(data, 'Foo.caller', 'y'), 'a binder is no global')
end)

test('lean: an import reaches another file\'s definitions (CART-1882)', function ()
    if not parser_available('lean') then skip 'no lean parser' end
    local data = extract({
        ['Pkg/Core.lean'] = 'namespace Pkg\ntheorem entryB_sound : True := trivial\nend Pkg\n',
        ['Pkg/Use.lean'] = 'import Pkg.Core\nnamespace Pkg\ntheorem insB_sound : True := entryB_sound\nend Pkg\n',
    })
    local imp = 0
    for _, e in ipairs(data.edges) do if e.kind == 'import' and e.from == 'Pkg/Use.lean' and e.to == 'Pkg/Core.lean' then imp = imp + 1 end end
    eq(1, imp, 'the import edge')
    eq('Pkg/Core.lean::Pkg.entryB_sound@1', to_of(data, 'Pkg.insB_sound', 'entryB_sound'))
end)

test('lean: torn only when the NAME or the namespace is damaged — not by an error in the body (CART-1882)', function ()
    if not parser_available('lean') then skip 'no lean parser' end
    local N = nodes(extract({
        ['B.lean'] = table.concat({
            'theorem broken_body : True := by',
            '  trivial )',            -- an error in the proof body (recovery also swallows the next declaration)
            'theorem swallowed : True := trivial',
            'theorem bad_binder {st : List Nat} (hu : st = st) ) : True := trivial', -- an error after the name
            'def tail_ref : Nat := 1',
        }, '\n') .. '\n',
        ['C.lean'] = 'namespace 123\ndef lost : Nat := 1\n', -- a namespace command that did not parse
        -- (recovery swallows `namespace Q` into the theorem's broken `by` block: the keyword sits under an ERROR INSIDE
        -- a declaration, and `qlost` is not `Q.qlost`)
        ['E.lean'] = 'theorem t : True := by\n  trivial )\nnamespace Q\ndef qlost : Nat := 1\n',
    }))
    ok(N['broken_body'] and not N['broken_body'].torn, 'an error in the body moves no name')
    ok(N['bad_binder'] and not N['bad_binder'].torn, 'an error after the name, among the binders, moves no name')
    ok(N['tail_ref'] and not N['tail_ref'].torn, 'a definition after an error in another one\'s binders')
    ok(N['lost'] and N['lost'].torn, 'after a namespace command that did not parse, the namespace is unknown: torn')
    ok(N['qlost'] and N['qlost'].torn, 'a namespace command swallowed inside a declaration: torn too')
end)

test('lean: a binder shadows a global of its name; a defining name is no reference (CART-1882)', function ()
    if not parser_available('lean') then skip 'no lean parser' end
    local data = extract({ ['D.lean'] = table.concat({
        'def shadowme : Nat := 1',
        'def usesparam (shadowme : Nat) : Nat := shadowme', -- (the parameter, not the global)
        'def callsglobal : Nat := shadowme',                -- (the global)
    }, '\n') .. '\n' })
    eq(false, to_of(data, 'usesparam', 'shadowme'), 'the binder is no global')
    eq('D.lean::shadowme@0', to_of(data, 'callsglobal', 'shadowme'), 'the global, where nothing binds the name')
    -- (the names at their DEFINITIONS — the def's own, the binder's — are no reference: two references in all)
    local n = 0
    for _, c in ipairs(data.calls) do if c.callee == 'shadowme' then n = n + 1 end end
    eq(2, n, 'shadowme is referenced twice — not at its definition, not as the binder\'s name')
end)
