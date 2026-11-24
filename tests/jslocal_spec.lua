-- CART-2311: a FUNCTION-LOCAL JS binding (`const at = (jid) => …` inside a `describe` callback, a nested `function`)
-- is no other file's name. The member join linked converse.js's 332 `feed.messages.at(0)` to such a test-local `at` in
-- another file. A local whose VALUE leaves (`return { at }`, `register(at)`, `exports.at = at`) keeps its cross-file
-- edges, as do member defs and top-level bindings — the CART-0230 confinement rule, now asked of JS.

local ts = require 'cartograph.providers.treesitter'

local function w(path, text)
    vim.fn.mkdir(vim.fs.dirname(path), 'p')
    local fd = assert(io.open(path, 'w')); fd:write(text); fd:close()
end

-- the `at` targets of b.js's member call, inline / relinked / parallel
local function targets(def)
    local root = vim.fn.tempname()
    w(root .. '/package.json', '{ "name": "p" }\n')
    w(root .. '/src/a.test.js', def)
    w(root .. '/src/b.js', 'export function first(m) { return m.messages.at(0); }\n')
    local function at(d)
        for _, c in ipairs(d.calls) do if c.callee == 'at' and c.file == 'src/b.js' then return c.to or false end end
    end
    local d = ts.extract(root)
    local inline = at(d)
    ts.relink(d, nil, {})
    local relinked = at(d)
    local done
    require('cartograph.parallel').extract(root, { workers = 2, batch = 1, on_done = function (x) done = x end })
    vim.wait(120000, function () return done ~= nil end, 50)
    vim.fn.delete(root, 'rf')
    assert(done, 'parallel finished')
    return { inline, relinked, at(done) }
end

test('a function-local binding that never escapes is no other file\'s call target (CART-2311)', function ()
    if not parser_available('javascript') then skip 'no javascript parser' end
    for label, def in pairs({
        ['a const arrow in a describe callback'] = "describe('x', () => {\n  const at = (jid) => jid;\n  it('y', () => at('a'));\n});\n",
        ['a const arrow in a function'] = "function outer() {\n  const at = (j) => j;\n  return at(1);\n}\nexport { outer };\n",
        ['a nested function declaration'] = "function outer() {\n  function at(j) { return j }\n  return at(1);\n}\nexport { outer };\n",
    }) do
        eq({ false, false, false }, targets(def), label)
    end
end)

test('a local whose VALUE leaves, a member def and a top-level binding keep their cross-file edge (CART-2311)', function ()
    if not parser_available('javascript') then skip 'no javascript parser' end
    for label, c in pairs({
        ['return { at }'] = { "export function make() {\n  const at = (j) => j;\n  return { at };\n}\n", 'src/a.test.js::at@1' },
        ['{ at: at }'] = { "export function make() {\n  const at = (j) => j;\n  return { at: at };\n}\n", 'src/a.test.js::at@1' },
        ['return at'] = { "export function make() {\n  const at = (j) => j;\n  return at;\n}\n", 'src/a.test.js::at@1' },
        ['register(at)'] = { "export function make(reg) {\n  const at = (j) => j;\n  reg(at);\n}\n", 'src/a.test.js::at@1' },
        ['exports.at = at'] = { "function make() {\n  const at = (j) => j;\n  exports.at = at;\n}\nmake();\n", 'src/a.test.js::at@1' },
        ['an object-literal method'] = { "export function make() {\n  return { at(j) { return j } };\n}\n", 'src/a.test.js::at@1' },
        ['a top-level const'] = { "const at = (j) => j;\nexport { at };\n", 'src/a.test.js::at@0' },
        -- (a script's top level is GLOBAL: called, never passed, it is still every file's name)
        ['a top-level const only called'] = { "const at = (j) => j;\nat(1);\n", 'src/a.test.js::at@0' },
    }) do
        eq({ c[2], c[2], c[2] }, targets(c[1]), label)
    end
end)

test('jquery\'s AMD shape: a module\'s returned local, called through the loader\'s same-named parameter, keeps its edge (CART-2311)', function ()
    if not parser_available('javascript') then skip 'no javascript parser' end
    -- (an escaped local is NOT lua's case here — CART-2129's "only through its escape" would refuse this call: the
    -- parameter IS the escaped value. Measured: marking the local exported = false cost jquery 127 such calls)
    local root = vim.fn.tempname()
    w(root .. '/core/nodeName.js', 'define( function() {\nfunction nodeName( elem, name ) {\n  return elem.nodeName === name;\n}\nreturn nodeName;\n} );\n')
    w(root .. '/css.js', 'define( [ "./core/nodeName" ], function( nodeName ) {\nfunction css( elem ) {\n  return nodeName( elem, "col" );\n}\nreturn css;\n} );\n')
    local d = ts.extract(root)
    vim.fn.delete(root, 'rf')
    local to
    for _, c in ipairs(d.calls) do if c.callee == 'nodeName' and c.file == 'css.js' then to = c.to end end
    eq('core/nodeName.js::nodeName@1', to)
end)

test('nor is it another file\'s VALUE mention target: no ref edge into it (CART-2311, the mention side — CART-2142)', function ()
    if not parser_available('javascript') then skip 'no javascript parser' end
    local root = vim.fn.tempname()
    w(root .. '/package.json', '{ "name": "p" }\n')
    w(root .. '/src/a.test.js', "describe('x', () => {\n  const later = (jid) => jid;\n  it('y', () => later('a'));\n});\n")
    w(root .. '/src/b.js', 'export const h = () => later;\nexport function g(reg) { reg(later); }\n')
    local function into(d)
        local r = {}
        for _, e in ipairs(d.edges) do
            if e.from:find('src/b.js', 1, true) and e.to:find('later', 1, true) then r[#r + 1] = e.from .. ' -> ' .. e.to end
        end
        return r
    end
    eq({}, into(ts.extract(root)), 'inline')
    -- (the parallel parent reduces mentions over the merged graph through ts.lookups — its own fn_unique copy)
    local done
    require('cartograph.parallel').extract(root, { workers = 2, batch = 1, on_done = function (x) done = x end })
    vim.wait(120000, function () return done ~= nil end, 50)
    vim.fn.delete(root, 'rf')
    ok(done, 'parallel finished')
    eq({}, into(done), 'parallel')
end)

test('the confinement rides every resolution index: relink over the LIGHT symbol table too (CART-2311)', function ()
    if not parser_available('javascript') then skip 'no javascript parser' end
    local cfg = require 'cartograph.config'
    local root = vim.fn.tempname()
    w(root .. '/package.json', '{ "name": "p" }\n')
    w(root .. '/src/a.test.js', "describe('x', () => {\n  const at = (jid) => jid;\n  it('y', () => at('a'));\n});\n")
    w(root .. '/src/b.js', 'export function first(m) { return m.messages.at(0); }\n')
    local d = ts.extract(root)
    vim.fn.delete(root, 'rf')
    local was = cfg.federated_resolve
    cfg.federated_resolve = true
    local okr, err = pcall(ts.relink, d, nil, {})
    cfg.federated_resolve = was
    assert(okr, err)
    for _, c in ipairs(d.calls) do
        if c.callee == 'at' and c.file == 'src/b.js' then eq(nil, c.to, 'light-index relink') end
    end
end)

test('an escape counts only inside the binding\'s own scope — a same-spelled value elsewhere is another binding (CART-2311)', function ()
    if not parser_available('javascript') then skip 'no javascript parser' end
    -- (brotardcast's webapp/channel-list.js: a numeric `at` read in one branch, a local `at` arrow in the other; the
    -- file-wide name test called the arrow escaping, and 334 `feed.messages.at(0)` calls joined it by name)
    eq({ false, false, false }, targets(table.concat({
        'export class List {',
        '  move(item, from) {',
        '    if (item.kind === "channel") {',
        '      const at = 3;',
        '      return from < at ? at - 1 : at;',
        '    } else {',
        '      const at = (id) => id + 1;',
        '      return at(item.id);',
        '    }',
        '  }',
        '}', '' }, '\n')), 'a sibling block\'s value does not make this binding escape')
    eq({ 'src/a.test.js::at@6', 'src/a.test.js::at@6', 'src/a.test.js::at@6' }, targets(table.concat({
        'export function make(reg) {',
        '  if (reg) {',
        '    const at = 3;',
        '    reg(at);',
        '  }',
        '  {',
        '    const at = (id) => id + 1;',
        '    reg(at);',
        '  }',
        '}', '' }, '\n')), 'its own block\'s value does')
end)
