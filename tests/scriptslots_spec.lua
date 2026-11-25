-- CART-1962 (flowpath FLOW-0144): WoW's frame:GetScript(name) hands back the handler a SetScript / HookScript put in that
-- script's slot. It was an unknown-receiver host method that returned NOTHING, so a hook chain's wrapper called nothing
-- (`local old = f:GetScript("OnEvent"); f:SetScript("OnEvent", function (self, ...) old(self, ...) end)`) and a handler
-- moved to another frame (`B:SetScript("OnShow", A:GetScript("OnShow"))`) was never called with self = B. The slots are
-- one host-side table keyed by script name (spec/ecosystem/lua-wow.lua `handler_reads`), stored and loaded in the IR.

local ts = require 'cartograph.providers.treesitter'
local store = require 'cartograph.store'
local flowtype = require 'cartograph.flowtype'

local function addon(src)
    local root = vim.fn.tempname()
    vim.fn.mkdir(root .. '/MyAddon', 'p')
    local fd = assert(io.open(root .. '/MyAddon/MyAddon.toc', 'w')); fd:write('## Interface: 110000\n## Title: A\nh.lua\n'); fd:close()
    fd = assert(io.open(root .. '/MyAddon/h.lua', 'w')); fd:write(src); fd:close()
    local d = ts.extract(root); d.root = root
    store.ingest(d)
    local R = flowtype.solve(store, { open = false, ctx = false, dump = true })
    vim.fn.delete(root, 'rf')
    local D = vim.json.decode(R.dump)
    local lab, V, fnsite = {}, {}, {}
    for _, s in ipairs(D.sites) do lab[s.id] = s.label; if s.kind == 'function' and s.fn then fnsite[s.label] = s end end
    for _, e in ipairs(D.solution.v) do V[e[1]] = e[2] end
    local function labels(p) local t = {}; for _, i in ipairs(V[p] or {}) do t[#t + 1] = lab[i] end; table.sort(t); return t end
    local function fn(pat) for l, s in pairs(fnsite) do if l:find(pat, 1, true) then return D.functions[s.fn + 1], l end end end
    return D, labels, fn
end

local function calls_in(F, labels)
    local out = {}
    for _, ins in ipairs(F.body) do if ins[1] == 'call' then for _, l in ipairs(labels(ins[3])) do out[#out + 1] = l end end end
    return out
end

test('scriptslots: a hook chain\'s wrapper calls the original through GetScript (CART-1962)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local D, labels, fn = addon(table.concat({
        'local A = {}', 'local f = CreateFrame("Frame")',
        'f:SetScript("OnEvent", function (self, ev) self.cur = A end)',      -- the original (line 2)
        'local old = f:GetScript("OnEvent")',
        'f:SetScript("OnEvent", function (self, ...) old(self, ...) end)',   -- the wrapper (line 4)
        'local none = f:GetScript("OnHide")', 'NONE = none' }, '\n') .. '\n')
    local W = fn('SetScript#cb@4')
    ok(W, 'the wrapper is dumped')
    ok(vim.tbl_contains(calls_in(W, labels), 'MyAddon/h.lua::SetScript#cb@2'), 'old(self, ...) calls the original: ' .. vim.inspect(calls_in(W, labels)))
    eq(0, require('cartograph.flowcheck').check(D).failed, 'closed')
    -- (a script no frame registers: its slot holds nothing)
    local held, seen = {}, false
    for _, F in ipairs(D.functions) do
        for _, ins in ipairs(F.body) do
            -- (a field name in the IR is an index into names.fields, from 0)
            if ins[1] == 'load' and D.names.fields[ins[4] + 1] == 'OnHide' then
                seen = true
                for _, l in ipairs(labels(ins[2])) do held[#held + 1] = l end
            end
        end
    end
    ok(seen, 'GetScript("OnHide") is a load of the slot table')
    eq({}, held, 'GetScript("OnHide") with no OnHide registered holds nothing')
end)

test('scriptslots: a handler MOVED to another frame is called with self = that frame (CART-1962)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local _, labels, fn = addon(table.concat({
        'local f = CreateFrame("Frame")',
        'local fa, fb = { name = "fa" }, { name = "fb" }',                                   -- line 1 (0-based): fa col 15, fb col 32
        'fa.SetScript, fa.GetScript, fb.SetScript = f.SetScript, f.GetScript, f.SetScript',
        'local function onshow(self) SEEN = self end',
        'fa:SetScript("OnShow", onshow)',
        'fb:SetScript("OnShow", fa:GetScript("OnShow"))' }, '\n') .. '\n')
    local F = fn('::onshow@')
    ok(F, 'onshow is dumped')
    local self = labels(F.params[1])
    ok(vim.tbl_contains(self, 'tbl:MyAddon/h.lua:1:32'), 'self holds fb, the frame it was moved to: ' .. vim.inspect(self))
    ok(vim.tbl_contains(self, 'tbl:MyAddon/h.lua:1:15'), 'and fa, where it was registered: ' .. vim.inspect(self))
end)

test('scriptslots: a script name that is not a literal stores and reads every slot (CART-1962)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local _, labels, fn = addon(table.concat({
        'local f = CreateFrame("Frame")',
        'local function h1(self) end',
        'local function h2(self) end',
        'f:SetScript("OnShow", h1)',
        'f:SetScript(select(1, ...), h2)',
        'local function use()',
        '  local a = f:GetScript("OnShow")',     -- h1, and h2 (its name may be OnShow)
        '  local b = f:GetScript(select(2, ...))', -- every slot: h1 and h2
        '  a(f); b(f)',
        'end', 'use()' }, '\n') .. '\n')
    local U = fn('::use@')
    local called = calls_in(U, labels)
    local n1, n2 = 0, 0
    for _, l in ipairs(called) do if l:find('::h1@', 1, true) then n1 = n1 + 1 elseif l:find('::h2@', 1, true) then n2 = n2 + 1 end end
    eq({ 2, 2 }, { n1, n2 }, 'both reads hold both handlers: ' .. vim.inspect(called))
end)
