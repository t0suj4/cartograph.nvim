-- CART-2310: the TAIL join's list (qualified defs, `T.f`) answered first and the exact list (bare defs) only when the
-- tail list was empty — so a tail list holding only ANOTHER LANGUAGE's definitions shadowed the caller's own bare def,
-- and the language filter (CART-1568) then emptied it: one python `Stream.login` turned every JS `x.api.user.login(…)`
-- (an object literal's bare `login`) into external:no-def. brotardcast's parent: 8 `_converse.api.user.login` calls.

local ts = require 'cartograph.providers.treesitter'

local function w(path, text)
    vim.fn.mkdir(vim.fs.dirname(path), 'p')
    local fd = assert(io.open(path, 'w')); fd:write(text); fd:close()
end

local function tree(extra)
    local root = vim.fn.tempname()
    w(root .. '/web/package.json', '{ "name": "web" }\n')
    w(root .. '/web/src/api.js', 'export const api = { user: { async login(jid, pw) { return jid + pw; } } };\n')
    w(root .. '/web/src/t.js', 'import { api } from "./api.js";\nasync function go(c) { await c.api.user.login("a", "b"); }\nexport { go };\n')
    for rel, text in pairs(extra or {}) do w(root .. '/' .. rel, text) end
    return root
end

local function login(data)
    for _, c in ipairs(data.calls) do if c.callee == 'login' then return c.to, c.ext end end
end

local PY = { ['tools/p.py'] = 'class Stream:\n    def login(self):\n        return 1\n' }

test('a JS member call reaches its bare def when the only QUALIFIED def of the name is another language\'s (CART-2310)', function ()
    if not (parser_available('javascript') and parser_available('python')) then skip 'no javascript / python parser' end
    local root = tree(PY)
    local d = ts.extract(root)
    eq('web/src/api.js::login@0', (login(d)), 'extract: not shadowed by tools/p.py::Stream.login')
    ts.relink(d, nil, {})
    eq('web/src/api.js::login@0', (login(d)), 'relink: the same')
    local done
    require('cartograph.parallel').extract(root, { workers = 2, batch = 1, on_done = function (x) done = x end })
    vim.wait(120000, function () return done ~= nil end, 50)
    vim.fn.delete(root, 'rf')
    ok(done, 'parallel finished')
    eq('web/src/api.js::login@0', (login(done)), 'parallel: the same')
end)

test('control: a SAME-language qualified def still answers before the bare one (CART-2310)', function ()
    if not parser_available('javascript') then skip 'no javascript parser' end
    local root = tree({ ['web/src/s.js'] = 'export class Session { login(a) { return a; } }\n' })
    local d = ts.extract(root)
    vim.fn.delete(root, 'rf')
    eq('web/src/s.js::Session.login@0', (login(d)))
end)

test('a FOREIGN definition never changes a call\'s disposition — the same tree with and without it (CART-2310)', function ()
    if not (parser_available('lua') and parser_available('javascript')) then skip 'no lua / javascript parser' end
    -- (cartograph's own case: luajs/pack.js's `STRING.sub` is JS; a Lua `t:sub(…)` beside a Lua helper `sub` was judged
    -- by the JS def's presence — no-def with it, the helper's refusal without it. 1,919 calls on this repo)
    local function run(with_js)
        local root = vim.fn.tempname()
        w(root .. '/a.lua', 'local function sub(s) return s end\nreturn sub\n')
        w(root .. '/b.lua', 'local M = {}\nfunction M.f(t) return t:sub(1, 2) end\nreturn M\n')
        if with_js then w(root .. '/c.js', 'const STRING = {};\nSTRING.sub = (s, i, j) => s.slice(i, j);\nmodule.exports = STRING;\n') end
        local d = ts.extract(root)
        vim.fn.delete(root, 'rf')
        for _, c in ipairs(d.calls) do
            if c.callee == 'sub' and c.file == 'b.lua' then
                return { to = c.to, ext = c.ext, refused = c.refused and c.refused.rule }
            end
        end
    end
    local without = run(false)
    ok(without, 'the call is extracted')
    eq(without, run(true))
end)
