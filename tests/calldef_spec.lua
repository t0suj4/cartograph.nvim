-- CART-2304, the user's decision (b) (2026-11-26): a module-level CALL statement is a definition exactly when its ONLY
-- function argument is its LAST one — formatting-invariant. Before, it was a definition when a callback happened to
-- START on the statement's first line: `define(function () {…})` was a definition and the same call with its callback on
-- the next line was module code. A non-call statement keeps the structural rule (CART-2303).

local ts = require 'cartograph.providers.treesitter'

local function regions(files)
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    for f, s in pairs(files) do local fd = assert(io.open(root .. '/' .. f, 'w')); fd:write(s); fd:close() end
    local d = ts.extract(root); d.root = root
    local out = {}
    for _, n in ipairs(d.nodes) do if n.kind == 'region' then out[#out + 1] = n.id end end
    table.sort(out)
    vim.fn.delete(root, 'rf')
    return out
end

test('calldef: js — the only, last callback makes a definition however it is formatted; anything else is module code (CART-2304)', function ()
    if not parser_available('javascript') then skip 'no javascript parser' end
    eq({}, regions({ ['a.js'] = 'define([\n  "./core"\n], function (jQuery) {\n  return jQuery;\n});\n' }),
        'a dependency array on its own lines: still a definition')
    eq({}, regions({ ['b.js'] = 'describe("x", () => {\n  it("y", () => {});\n});\n' }), 'the one-line form, as before')
    eq({ 'c.js::region@0' }, regions({ ['c.js'] = 'setTimeout(function () {\n  go();\n}, 500);\n' }), 'a callback that is not last: code')
    eq({ 'd.js::region@0' }, regions({ ['d.js'] = '$("#s").on("keyup", Delay(function () {\n  go();\n}, 300));\n' }),
        'no DIRECT function argument (it is inside another call): code')
    eq({ 'e.js::region@0' }, regions({ ['e.js'] = 'both(function () {}, function () {});\n' }), 'two callbacks: code')
    eq({ 'f.js::region@0' }, regions({ ['f.js'] = 'new MutationObserver(function (m) {\n  go(m);\n}).observe(document, {});\n' }),
        'the OUTERMOST call has no callback: code')
end)

test('calldef: lua and ruby — the same rule; a non-call statement keeps the structural one (CART-2304)', function ()
    if not (parser_available('lua') and parser_available('ruby')) then skip 'no lua / ruby parser' end
    eq({}, regions({ ['a.lua'] = 'script.on_event(defines.events.on_tick,\n  function (e) return e end)\n' }), 'the callback on its own line, last: a definition')
    eq({ 'b.lua::region@0' }, regions({ ['b.lua'] = 'pcall(function () return 1 end, 2)\n' }), 'not last: code')
    eq({}, regions({ ['c_spec.rb'] = 'RSpec.describe Thing do\n  it "x" do\n  end\nend\n' }), 'a ruby block is the last argument')
    eq({}, regions({ ['d.lua'] = 'local function f() return 1 end\n' }), 'a plain definition, as before')
end)
