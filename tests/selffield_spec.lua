-- THROUGH A FIELD OF SELF, NOT SELF (CART-2137). `self.F….X(...)` calls what is stored in self's field F. AceHook keeps
-- the ORIGINAL hooked function in `self.hooks[name]` and the module defines its replacement handler under the same
-- name, so Prat's `addon:ChatFrame_MessageEventHandler` calling `self.hooks.ChatFrame_MessageEventHandler(...)` was
-- tail-matched to ITSELF; AceGUI's `WidgetBase.SetWidth` calling `self.frame:SetWidth(w)` (the frame's method) the
-- same. A method of the caller's own object is no candidate, a DOT call on a stored value reaches no colon method, and
-- once a candidate is vetoed the call is refused `blocked` — never bound by whatever candidate is left.

local ts = require 'cartograph.providers.treesitter'

local FILES = {
    ['addon.lua'] = table.concat({
        'local addon = {}',
        'function addon:ChatFrame_Handler(this, event)',
        '  if not this then return self.hooks.ChatFrame_Handler(this, event) end', -- 2: the original, not itself
        '  return self.hooks["ChatFrame_Handler"](this, event)',                    -- 3: the bracket key alike
        'end',
        'function addon:AddMessage(frame, text) self.hooks[frame].AddMessage(frame, text) end', -- 5
        'function addon:Helper() return 1 end',
        'function addon:UsesHelper() return self:Helper() end',                     -- 7: no field: binds
        'function addon:Tick() return self.hooks.Other_Update(1) end',             -- 8: a DOT call: no colon method
        'return addon', '' }, '\n'),
    ['other.lua'] = table.concat({
        'local module = {}',
        'function module:AddMessage(frame, text) return text end', -- another module's hook handler of the same name
        'function module:ChatFrame_Handler() end',
        'function module:Other_Update() end',                   -- the only candidate addon.lua:8 has
        'local Item = {}',
        'function Item:SetPoint(p) end',                         -- the only candidate LEFT once widget.lua:4 vetoes W's
        'return module', '' }, '\n'),
    ['widget.lua'] = table.concat({
        'local W = {}',
        'function W:SetWidth(w) self.frame:SetWidth(w) end', -- 1: delegation to the frame's method
        'function W:Show() end',
        'function W:OnEnter() self.highlight:Show() end',    -- 3: self's own object's method, through a field
        'function W:SetPoint(p) self.frame:SetPoint(p) end', -- 4: W's vetoed; Item:SetPoint is left, and still no answer
        'return W', '' }, '\n'),
    ['db.lua'] = 'local DB = {}\nfunction DB:GetProfile() return 1 end\nreturn DB\n',
    ['user.lua'] = table.concat({
        'local U = {}',
        'function U:Load() return self.db:GetProfile() end', -- 1: another object's method through a field: binds
        'local lib = {}',
        'function lib.helper(x) return x end',
        'function U:Run() return self.lib.helper(1) end',    -- 4: a dot call to a dot-defined function: binds
        'return U', '' }, '\n'),
}

local function sites(d)
    local by = {}
    for _, c in ipairs(d.calls) do
        by[c.file .. ':' .. c.line] = { full = c.full, to = c.to, rule = c.refused and c.refused.rule, cands = c.refused and c.refused.cands }
    end
    return by
end

local function check(by)
    for _, k in ipairs({ 'addon.lua:2', 'addon.lua:3', 'addon.lua:5', 'addon.lua:8', 'widget.lua:1', 'widget.lua:3', 'widget.lua:4' }) do
        local s = by[k]
        ok(s, 'a call at ' .. k)
        eq(nil, s and s.to, k .. ' binds nothing: ' .. vim.inspect(s))
        eq('blocked', s and s.rule, k .. ' is refused blocked')
    end
    ok(vim.tbl_contains(by['addon.lua:2'].cands or {}, 'addon.lua::addon:ChatFrame_Handler@1'), 'the vetoed handler stays a CANDIDATE')
    ok(vim.tbl_contains(by['addon.lua:5'].cands or {}, 'other.lua::module:AddMessage@1'),
        'another module\'s handler is a candidate, never the answer: ' .. vim.inspect(by['addon.lua:5']))
    eq('addon.lua::addon:Helper@6', by['addon.lua:7'].to, 'self:Helper() still binds')
    eq('db.lua::DB:GetProfile@1', by['user.lua:1'].to, 'self.db:GetProfile() still binds another object\'s method')
    eq('user.lua::lib.helper@3', by['user.lua:4'].to, 'self.lib.helper() still binds a dot-defined function')
end

local function tree()
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    for rel, src in pairs(FILES) do local fd = assert(io.open(root .. '/' .. rel, 'w')); fd:write(src); fd:close() end
    return root
end

test('lua: self.hooks.X(...) / self.frame:X(...) from a method named X is not that method; it is refused blocked with its candidates (CART-2137)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = tree()
    local data = ts.extract(root)
    vim.fn.delete(root, 'rf')
    check(sites(data))
end)

test('lua: the self-field veto holds through parallel extraction and relink too (CART-2137)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = tree()
    local done
    require('cartograph.parallel').extract(root, { workers = 2, batch = 1, on_done = function (d) done = d end })
    vim.wait(120000, function () return done ~= nil end, 50)
    vim.fn.delete(root, 'rf')
    ok(done and done._ipc_bytes ~= nil, 'parallel ran workers')
    check(sites(done))
end)

test('the self-field veto is Lua\'s: python `self.child.walk()` from Node.walk still binds (CART-2137)', function ()
    if not parser_available('python') then skip 'no python parser' end
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    local fd = assert(io.open(root .. '/n.py', 'w'))
    fd:write('class Node:\n    def walk(self):\n        return self.child.walk()\n')
    fd:close()
    local data = ts.extract(root)
    vim.fn.delete(root, 'rf')
    local s = sites(data)['n.py:2']
    ok(s and s.to, 'python is untouched: ' .. vim.inspect(s))
end)

