-- Ruby R3 attr_* def-emitters: `attr_accessor :foo` DEFINES accessor methods
-- with no `def` keyword. Emit them as real method nodes (`Owner#foo` reader,
-- `Owner#foo=` writer) so calls resolve. attr_reader → reader only, attr_writer
-- → writer only; inside `class << self` they are singleton accessors
-- (`Owner.foo`). An explicit `def foo` overrides the generated accessor (ruby:
-- def beats attr_accessor) — the synth node is shadowed, no false ambiguity.

local ts = require 'cartograph.providers.treesitter'
local store = require 'cartograph.store'

local function ready()
    return parser_available('ruby')
end

local function extract(root)
    store.ingest(ts.extract(root))
    local byname, calls = {}, {}
    for _, n in ipairs(store.data.nodes) do byname[n.name] = n end
    for _, c in ipairs(store.data.calls or {}) do calls[#calls + 1] = c end
    return byname, calls
end

test('R3: attr_accessor emits reader Owner#foo and writer Owner#foo=', function ()
    if not ready() then skip 'no ruby parser' end
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    write(root, 'a.rb', {
        'class User',
        '  attr_accessor :name',
        '  attr_reader :id',
        '  attr_writer :secret',
        'end',
    })
    local byname = extract(root)
    ok(byname['User#name'] and byname['User#name'].synth, 'reader User#name (synth)')
    ok(byname['User#name='] and byname['User#name='].synth, 'writer User#name=')
    ok(byname['User#id'], 'attr_reader emits the reader')
    ok(not byname['User#id='], 'attr_reader emits NO writer')
    ok(byname['User#secret='], 'attr_writer emits the writer')
    ok(not byname['User#secret'], 'attr_writer emits NO reader')
    vim.fn.delete(root, 'rf')
end)

test('R3: a bare read of an attr resolves to the emitted accessor', function ()
    if not ready() then skip 'no ruby parser' end
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    write(root, 'b.rb', {
        'class Post',
        '  attr_reader :title',
        '  def describe',
        '    title',              -- bare read -> Post#title (via the ceiling + R3)
        '  end',
        'end',
    })
    local byname, calls = extract(root)
    local c
    for _, x in ipairs(calls) do if x.bare and x.callee == 'title' then c = x end end
    ok(c, 'bare `title` captured as a call')
    ok(c and c.to == byname['Post#title'].id, 'resolved to the emitted Post#title accessor')
    vim.fn.delete(root, 'rf')
end)

test('R3: attr_accessor inside `class << self` emits singleton accessors', function ()
    if not ready() then skip 'no ruby parser' end
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    write(root, 'c.rb', {
        'class Config',
        '  class << self',
        '    attr_accessor :root',
        '  end',
        'end',
    })
    local byname = extract(root)
    ok(byname['Config.root'], 'singleton reader Config.root (dot, not hash)')
    ok(byname['Config.root='], 'singleton writer Config.root=')
    ok(not byname['Config#root'], 'NOT an instance accessor')
    vim.fn.delete(root, 'rf')
end)

test('R3: an explicit def overrides attr_accessor (no false ambiguity)', function ()
    if not ready() then skip 'no ruby parser' end
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    write(root, 'd.rb', {
        'class Widget',
        '  attr_accessor :size',   -- synth Widget#size
        '  def size',              -- explicit def overrides it
        '    @size * 2',
        '  end',
        '  def render',
        '    size',                -- must resolve to the explicit def, not ambiguous
        '  end',
        'end',
    })
    local byname, calls = extract(root)
    local explicit
    for _, n in ipairs(store.data.nodes) do
        if n.name == 'Widget#size' and not n.synth then explicit = n end
    end
    ok(explicit, 'the explicit def Widget#size exists')
    local c
    for _, x in ipairs(calls) do if x.bare and x.callee == 'size' then c = x end end
    ok(c and c.to == explicit.id,
        'bare `size` resolves to the explicit def (synth accessor shadowed)')
    vim.fn.delete(root, 'rf')
end)

-- CART-1126: the RECEIVER of attr_* decides whose method it is. `singleton_class.attr_accessor :x` defines the singleton
-- method Owner.x (activesupport's `ActiveSupport.test_order`), `Thread.attr_accessor :x` defines Thread#x, and a value
-- receiver (`base.attr_accessor`) is a class we do not know. The reader minted `Owner#x` for all three.
test('R3: attr_* reads its receiver: singleton_class. -> Owner.x, Constant. -> Constant#x, a value -> nothing (CART-1126)', function ()
    if not ready() then skip 'no ruby parser' end
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    write(root, 'e.rb', {
        'module Settings',
        '  singleton_class.attr_accessor :test_order',
        'end',
        'module State',
        '  Thread.attr_accessor :exec_state',
        '  Foo::Bar.attr_reader :deep',
        '  self.attr_reader :own',
        '  def self.included(base)',
        '    base.attr_accessor :mixed',
        '  end',
        'end',
    })
    write(root, 'f.rb', {
        'class Runner',
        '  def go',
        '    Settings.test_order',
        '  end',
        'end',
    })
    local byname, calls = extract(root)
    ok(byname['Settings.test_order'] and byname['Settings.test_order='], 'singleton_class. defines the singleton pair')
    ok(not byname['Settings#test_order'], 'and no phantom instance method')
    ok(byname['Thread#exec_state'] and byname['Thread#exec_state='], 'a constant receiver owns the accessor')
    ok(not byname['State#exec_state'], 'not the enclosing module')
    ok(byname['Foo::Bar#deep'], 'a scoped constant receiver, by its text')
    ok(byname['State#own'], '`self.` is the enclosing owner, as bare')
    local mixed = {}
    for name in pairs(byname) do if name:find('mixed', 1, true) then mixed[#mixed + 1] = name end end
    eq(0, #mixed, 'a value receiver mints nothing, under no owner: ' .. table.concat(mixed, ' '))
    local c
    for _, x in ipairs(calls) do if x.callee == 'Settings.test_order' or (x.callee or ''):match('test_order$') then c = x end end
    ok(c, 'the read `Settings.test_order` is captured')
    eq(byname['Settings.test_order'].id, c and c.to, 'and resolves to the singleton accessor')
    vim.fn.delete(root, 'rf')
end)
