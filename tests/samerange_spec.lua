-- CART-2320: one DSL call can mint several defs over its own span — ruby's `attr_accessor :url` (and rails'
-- `belongs_to :created_by`) mints the reader and the writer with the IDENTICAL range. build_parent_fn's stack made the
-- one sorted first the other's PARENT, so the reader read as a def nested inside the writer and was invisible
-- everywhere else (M._nested_unseen, CART-1562): an argument `url` / `created_by` that names the reader no longer linked.
-- discourse's `after_create { log_history(:created, created_by) }` lost its only edge to Reviewable#created_by.
-- An identical range is a SIBLING; a def nested in another function stays nested (treesitter_spec, CART-1562).

local ts = require 'cartograph.providers.treesitter'
local store = require 'cartograph.store'
local agent = require 'cartograph.agent'

local SRC = table.concat({
    'class Emoji',                          -- 0
    '  attr_accessor :url',                 -- 1
    '  after_create { log_it(url) }',       -- 2
    '  def cdn_url',                        -- 3
    '    return nil if url.nil?',           -- 4
    '    store(url)',                       -- 5
    '  end',                                -- 6
    '  def log_it(x) x end',                -- 7
    '  def store(x) x end',                 -- 8
    '  def shadow(url)',                    -- 9
    '    store(url)',                       -- 10
    '  end',                                -- 11
    'end',                                  -- 12
}, '\n') .. '\n'

test('samerange: a reader minted with its writer\'s range is visible — an argument naming it links (CART-2320)', function ()
    if not parser_available('ruby') then skip 'no ruby parser' end
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    local fd = assert(io.open(root .. '/emoji.rb', 'w')); fd:write(SRC); fd:close()
    local d = ts.extract(root); d.root = root
    local reader, writer
    for _, n in ipairs(d.nodes) do
        if n.id == 'emoji.rb::Emoji#url@1' then reader = n end
        if n.id == 'emoji.rb::Emoji#url=@1' then writer = n end
    end
    ok(reader and writer, 'the fixture mints both')
    eq(vim.inspect(reader.range), vim.inspect(writer.range), 'and they share one range (else this test proves nothing)')
    require('cartograph.postpass').run(d, { say = function () end })
    store.ingest(d)
    local e = agent.answer(store, 'edges_callers', { node = 'emoji.rb::Emoji#url@1' })
    local from = {}
    for _, r in ipairs(e.result or {}) do from[r.id] = r end
    ok(from['emoji.rb::after_create#cb@2'], 'the class-body block passing `url`: ' .. vim.inspect(vim.tbl_keys(from)))
    ok(from['emoji.rb::Emoji#cdn_url@3'], 'the method passing `url`')
    eq(nil, from['emoji.rb::Emoji#shadow@9'], 'a PARAMETER named url is that parameter, never the reader')
    vim.fn.delete(root, 'rf')
end)

test('samerange: a def nested in another on the SAME LINE stays nested — only an identical range is a sibling (CART-2320)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    local fd = assert(io.open(root .. '/m.lua', 'w'))
    fd:write('local function a() local function require() return 1 end return require end\n'
        .. 'local function b(m) return pcall(require, m) end\nreturn { a = a, b = b }\n'); fd:close()
    local d = ts.extract(root); d.root = root
    require('cartograph.postpass').run(d, { say = function () end })
    store.ingest(d)
    for _, e in ipairs(store.data.edges) do
        ok(not (e.from:find('::b@', 1, true) and e.to:find('require', 1, true)), 'b must not reach a\'s local require: ' .. e.from .. ' -> ' .. e.to)
    end
    vim.fn.delete(root, 'rf')
end)
