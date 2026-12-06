-- CART-2383, the user's decision (2026-12-06): "a framework-invoked edge from the declaration to the method resolved in
-- its class; verbs as a declared list in the Ruby spec (before_/after_/around_ callbacks and validate); if:/unless:
-- symbols get the same edge tagged as a condition". `before_save :normalize_title` registers Post#normalize_title with
-- the framework's callback chain: a `reg` edge via = 'callback' (cond = an if:/unless: condition), from the module the
-- declaration sits in, to the same file's def. Nothing was linked before, so the method read as unreferenced.
local ts = require 'cartograph.providers.treesitter'

local POST = table.concat({
    'module Blog',
    '  class Post < ApplicationRecord',
    '    before_save :normalize_title, if: :title_changed?',
    '    validate :sane',
    '    after_commit :ping, unless: [:draft?, :quiet?]',
    '    before_action :audit, if: :audit',                  -- one pair reached plainly AND as a condition: not cond
    '    self.after_create :welcome',                         -- `self.` is the class itself
    '    validates :title, presence: true',                   -- names an ATTRIBUTE: not a callback verb
    '    prepend_before_action :pre',                         -- not one of the decision\'s verbs
    '    Other.before_save :foreign',                         -- another receiver: not this class\'s callback
    '    before_save :inherited_or_generated',                -- no def in this class here: nothing to link
    '    before_save "stringy"',                              -- not a symbol
    '    after_save :ping, on: :create',                      -- `on:` is a lifecycle filter, not a method: no edge to #create
    '    def again; before_save :again; end',                 -- a method naming ITSELF is no registration of itself
    '    class << self',
    '      before_save :singleton',                           -- inside class << self: not emitted',
    '    end',
    '    def normalize_title; end',
    '    def title_changed?; end',
    '    def sane; end',
    '    def ping; end',
    '    def draft?; end',
    '    def quiet?; end',
    '    def audit; end',
    '    def welcome; end',
    '    def title; end',
    '    def pre; end',
    '    def foreign; end',
    '    def singleton; end',
    '    def stringy; end',
    '    def unused; end',
    '    def create; end',
    '  end',
    'end',
    '' }, '\n')

local function regs(data)
    local out = {}
    for _, e in ipairs(data.edges) do
        if e.kind == 'reg' and e.via == 'callback' then out[(e.to:match('#([^@]+)@') or e.to)] = e end
    end
    return out
end

local function write(root, name, text)
    local fd = assert(io.open(root .. '/' .. name, 'w')); fd:write(text); fd:close()
end

test('ruby callbacks: a callback / validate symbol registers its class\'s method; if:/unless: symbols are conditions (CART-2383)', function ()
    if not parser_available('ruby') then skip 'no ruby parser' end
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    write(root, 'post.rb', POST)
    local d = ts.extract(root)
    local r = regs(d)
    for _, m in ipairs({ 'normalize_title', 'sane', 'ping', 'audit', 'welcome' }) do
        ok(r[m], 'a callback registers Post#' .. m)
        eq(nil, r[m] and r[m].cond, m .. ': a callback, not a condition')
    end
    for _, m in ipairs({ 'title_changed?', 'draft?', 'quiet?' }) do
        ok(r[m], 'an if:/unless: symbol registers Post#' .. m)
        eq(true, r[m] and r[m].cond, m .. ': tagged as a condition')
    end
    for _, m in ipairs({ 'title', 'pre', 'foreign', 'singleton', 'stringy', 'unused', 'create', 'again' }) do
        eq(nil, r[m], 'no callback edge to Post#' .. m)
    end
    eq('post.rb', r.normalize_title.from, 'from the module the declaration sits in')
    eq(1, #r.normalize_title.at); eq(2, r.normalize_title.at[1].start.line, 'its site is the symbol')
    eq(2, #r.audit.at, 'both sites of the pair')
    local res = require('cartograph.validate').check(d)
    ok(res.ok, 'the graph validates (cond is a registered edge field): ' .. vim.inspect(res.violations))
    vim.fn.delete(root, 'rf')
end)

test('ruby callbacks: a worker slice mints the same registrations as the whole-tree extract (CART-2383)', function ()
    if not parser_available('ruby') then skip 'no ruby parser' end
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    write(root, 'post.rb', POST)
    write(root, 'other.rb', 'class Other\n  def go; 1; end\nend\n')
    local inline = regs(ts.extract(root))
    local got
    require('cartograph.parallel').extract(root, { workers = 2, batch = 1, on_done = function (d) got = d end })
    vim.wait(120000, function () return got ~= nil end, 50)
    ok(got and got._ipc_bytes ~= nil, 'parallel ran WORKERS, not the inline fallback')
    local par = regs(got)
    eq(vim.tbl_keys(inline) and vim.fn.sort(vim.tbl_keys(inline)), vim.fn.sort(vim.tbl_keys(par)), 'the same registered methods')
    for k, e in pairs(inline) do eq(e.cond, par[k] and par[k].cond, k .. ': the same condition tag') end
    vim.fn.delete(root, 'rf')
end)
