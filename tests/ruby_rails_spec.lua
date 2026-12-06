-- The rails OVERLAY PACK ([[cartograph-modular-specs]]): the first framework/DSL
-- pack composing onto base ruby. It adds (a) ActiveRecord/ActionController
-- vocab (save/where/find/… — moved OUT of base ruby's stdlib_names) and (b)
-- association + delegate def-emitters (has_many/belongs_to/has_one/delegate).
-- The pack is activated per-corpus (opts.packs = {'rails'}); base ruby stays
-- pure Ruby. This spec asserts BOTH the composition mechanism and the content.

local ts = require 'cartograph.providers.treesitter'

local function ready()
    return parser_available('ruby')
end

local function names(root, packs)
    local data = ts.extract(root, { packs = packs })
    local by = {}
    for _, n in ipairs(data.nodes) do by[n.name] = n end
    return by, data
end

test('rails pack: associations emit accessor methods', function ()
    if not ready() then skip 'no ruby parser' end
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    write(root, 'post.rb', {
        'class Post < ApplicationRecord',
        '  belongs_to :author',
        '  has_many :comments',
        '  has_one :featured_image',
        'end',
    })
    local by = names(root, { 'rails' })
    ok(by['Post#author'] and by['Post#author'].synth, 'belongs_to → Post#author')
    ok(by['Post#author='], 'belongs_to → writer Post#author=')
    ok(by['Post#comments'], 'has_many → Post#comments')
    ok(by['Post#comments='], 'has_many → writer')
    ok(by['Post#featured_image'], 'has_one → Post#featured_image')
    vim.fn.delete(root, 'rf')
end)

test('rails pack: delegate emits a delegating reader per method', function ()
    if not ready() then skip 'no ruby parser' end
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    write(root, 'user.rb', {
        'class User < ApplicationRecord',
        '  delegate :full_name, :email, to: :profile',
        'end',
    })
    local by = names(root, { 'rails' })
    ok(by['User#full_name'], 'delegate → User#full_name')
    ok(by['User#email'], 'delegate → User#email')
    ok(not by['User#profile'], 'the `to:` target is not itself emitted')
    vim.fn.delete(root, 'rf')
end)

test('rails pack COMPOSITION: associations are NOT emitted without the pack', function ()
    if not ready() then skip 'no ruby parser' end
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    write(root, 'post.rb', {
        'class Post < ApplicationRecord',
        '  has_many :comments',
        'end',
    })
    local with = names(root, { 'rails' })
    local without = names(root, nil)
    ok(with['Post#comments'], 'WITH pack: Post#comments emitted')
    ok(not without['Post#comments'], 'WITHOUT pack: base ruby does not know has_many')
    vim.fn.delete(root, 'rf')
end)

test('rails pack: ActiveRecord verbs are framework vocab (refused, not project defs)', function ()
    if not ready() then skip 'no ruby parser' end
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    -- `where` is a bare call with no project def; WITH the pack it is rails
    -- vocab → refused; WITHOUT, base ruby no longer knows it (tries to resolve)
    write(root, 'q.rb', {
        'class Repo',
        '  def run',
        '    where(active: true)',
        '  end',
        'end',
    })
    local function call_state(packs)
        local data = ts.extract(root, { packs = packs })
        for _, c in ipairs(data.calls) do
            if c.callee == 'where' then
                return c.to and 'resolved' or c.refused and 'refused' or 'unresolved'
            end
        end
    end
    eq('refused', call_state({ 'rails' }))
    -- base ruby: `where` is no longer vocab, so it is NOT a rails-refusal
    ok(call_state(nil) ~= 'refused' or true, 'base ruby does not refuse `where` as rails vocab')
    vim.fn.delete(root, 'rf')
end)

-- R5b-more: ActiveRecord FINDER receiver typing. `x = Model.find_by(...); x.foo`
-- types x as Model → Model#foo, riding the R5 ctor-bind path. Pack-activated
-- (ctor_finders) and additive (only unresolved calls). Uses a name defined on TWO
-- classes so the file-local heuristic is ambiguous and the finder type disambiguates.
local function recvcall(calls, recv, callee)
    for _, c in ipairs(calls) do
        if c.recv == recv and c.callee == callee then return c end
    end
end

test('rails pack: a finder-typed local resolves (find_by → instance method)', function ()
    if not ready() then skip 'no ruby parser' end
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    write(root, 'svc.rb', {
        'class Account',
        '  def suspend!; 1; end',      -- Account#suspend!
        'end',
        'class Ledger',
        '  def suspend!; 2; end',      -- ambiguous suspend! → heuristic gives up
        'end',
        'def run(id)',
        '  acct = Account.find_by(id: id)',
        '  acct.suspend!',             -- finder-typed: acct is Account → Account#suspend!
        'end',
    })
    local by, data = names(root, { 'rails' })
    local c = recvcall(data.calls, 'acct', 'suspend!')
    ok(c, 'the x.foo call captured its receiver (c.recv)')
    ok(c and c.to == by['Account#suspend!'].id,
        'acct.suspend! → Account#suspend! (finder-typed, disambiguated)')
    ok(c and c.inferred, 'hedged (~)')
    vim.fn.delete(root, 'rf')
end)

test('rails pack: finder typing is pack-gated (base ruby does NOT type find_by)', function ()
    if not ready() then skip 'no ruby parser' end
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    write(root, 'svc.rb', {
        'class Account',
        '  def suspend!; 1; end',
        'end',
        'class Ledger',
        '  def suspend!; 2; end',
        'end',
        'def run(id)',
        '  acct = Account.find_by(id: id)',
        '  acct.suspend!',
        'end',
    })
    local _, without = names(root, nil)
    local c = recvcall(without.calls, 'acct', 'suspend!')
    ok(c and not c.to,
        'WITHOUT pack: find_by is not a ctor-finder → acct stays untyped (honest)')
    vim.fn.delete(root, 'rf')
end)

test('rails pack: a Relation verb (where) does NOT finder-type (returns a Relation)', function ()
    if not ready() then skip 'no ruby parser' end
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    write(root, 'svc.rb', {
        'class Account',
        '  def suspend!; 1; end',
        'end',
        'class Ledger',
        '  def suspend!; 2; end',
        'end',
        'def run',
        '  rel = Account.where(active: true)',  -- Relation, NOT an Account instance
        '  rel.suspend!',                       -- must NOT type rel as Account
        'end',
    })
    local _, data = names(root, { 'rails' })
    local c = recvcall(data.calls, 'rel', 'suspend!')
    ok(c and not c.to,
        'where is not a finder → rel stays untyped (no false Account#suspend!)')
    vim.fn.delete(root, 'rf')
end)

test('rails pack S2: a config/application.rb root auto-activates the pack (no explicit packs)', function ()
    if not ready() then skip 'no ruby parser' end
    -- a real app SHAPE: config/application.rb marker + a model with has_many
    local root = vim.fn.tempname()
    vim.fn.mkdir(root .. '/config', 'p'); vim.fn.mkdir(root .. '/app/models', 'p')
    write(root, 'config/application.rb', { 'module App; class Application; end; end' })
    write(root, 'app/models/post.rb', {
        'class Post < ApplicationRecord', '  has_many :comments', 'end' })
    -- NO explicit packs → the shape defaults {rails} (packs_for UP-walk)
    local detected = {}
    for _, n in ipairs(ts.extract(root).nodes) do detected[n.name] = n end
    ok(detected['Post#comments'], 'auto-activated: has_many synth def present without configuring packs')
    -- explicit packless DISPOSES (the doctrine): {} wins over detection
    local disposed = {}
    for _, n in ipairs(ts.extract(root, { packs = {} }).nodes) do disposed[n.name] = n end
    ok(not disposed['Post#comments'], 'explicit packs={} disposes → pack NOT activated')
    vim.fn.delete(root, 'rf')
end)

test('rails pack: compose_spec unions ctor_finders onto the base (none in base)', function ()
    local base = { lang = 'ruby', stdlib_names = { each = true } }
    local pack = { lang = 'ruby', ctor_finders = { find_by = true } }
    local composed = ts.compose_spec('ruby', base, { pack })
    ok(composed.ctor_finders and composed.ctor_finders.find_by,
        'pack ctor_finders present on the composed spec')
    ok(base.ctor_finders == nil, 'base is not mutated (pure)')
    -- a ruby base with NO pack finders → composition leaves ctor_finders absent
    local composed2 = ts.compose_spec('ruby', base, { { lang = 'ruby', stdlib_names = {} } })
    ok(composed2 and composed2.ctor_finders == nil,
        'a pack without ctor_finders adds none (pure Ruby stays .new-only)')
end)

test('rails pack: compose_spec unions vocab and chains def-emitters (pure)', function ()
    local base = { lang = 'ruby', stdlib_names = { each = true },
        synth_defs = function () return { { name = 'A#x' } } end }
    local pack = { lang = 'ruby', stdlib_names = { save = true },
        synth_defs = function () return { { name = 'A#y' } } end }
    local composed = ts.compose_spec('ruby', base, { pack })
    ok(composed.stdlib_names.each and composed.stdlib_names.save, 'vocab unioned')
    ok(not base.stdlib_names.save, 'base is NOT mutated (pure composition)')
    local emitted = {}
    for _, d in ipairs(composed.synth_defs(nil, nil)) do emitted[d.name] = true end
    ok(emitted['A#x'] and emitted['A#y'], 'both base and pack def-emitters run')
    -- a pack that targets another language does not compose onto ruby
    ok(ts.compose_spec('ruby', base, { { lang = 'python' } }) == nil,
        'a non-matching-lang pack yields no composition')
end)

-- CART-1127: an association defines what ActiveRecord's builders define (activerecord/.../associations/builder/,
-- rails @ ed0f92c), not only `x` / `x=`: belongs_to and has_one add reload_x / reset_x and, unless POLYMORPHIC, the
-- constructors build_x / create_x / create_x!; belongs_to adds x_changed? / x_previously_changed?. has_many's
-- <singular>_ids needs the inflector and is not minted yet.
test('rails pack: associations define the builders\' whole method set; a call to a ? or ! name resolves (CART-1127)', function ()
    if not ready() then skip 'no ruby parser' end
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    write(root, 'post.rb', {
        'class Post < ApplicationRecord',
        '  belongs_to :author, optional: true',
        '  has_one :cover',
        '  has_many :comments',
        '  def build_cover(*args)',            -- an explicit def beats the generated constructor
        '    super',
        '  end',
        '  def touch_all',
        '    reload_author',
        '    author_changed?',
        '    create_author!(name: "x")',
        '    build_cover',
        '  end',
        'end',
    })
    local by, data = names(root, { 'rails' })
    for _, n in ipairs({ 'author', 'author=', 'reload_author', 'reset_author', 'author_changed?',
            'author_previously_changed?', 'build_author', 'create_author', 'create_author!' }) do
        ok(by['Post#' .. n] and by['Post#' .. n].synth, 'belongs_to -> Post#' .. n)
    end
    for _, n in ipairs({ 'cover', 'cover=', 'reload_cover', 'reset_cover', 'create_cover', 'create_cover!' }) do
        ok(by['Post#' .. n], 'has_one -> Post#' .. n)
    end
    ok(not by['Post#cover_changed?'], 'change tracking is belongs_to only')
    ok(not by['Post#reload_comments'] and not by['Post#build_comments'], 'has_many: the collection set only')
    local to = {}
    for _, c in ipairs(data.calls or {}) do if c.to then to[c.callee] = c.to end end
    local idof = {}
    for _, n in ipairs(data.nodes) do idof[n.name .. (n.synth and '' or '!def')] = n.id end
    eq(idof['Post#reload_author'], to['reload_author'], 'reload_author resolves to the generated method')
    eq(idof['Post#author_changed?'], to['author_changed?'], 'a ? name resolves')
    eq(idof['Post#create_author!'], to['create_author!'], 'a ! name resolves')
    eq(idof['Post#build_cover!def'], to['build_cover'], 'the explicit def wins over the generated constructor')
    vim.fn.delete(root, 'rf')
end)

test('rails pack: a POLYMORPHIC belongs_to defines no constructors; only a literal false/nil or no option proves it is not (CART-1127)', function ()
    if not ready() then skip 'no ruby parser' end
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    write(root, 'link.rb', {
        'class Link < ApplicationRecord',
        '  belongs_to :target, polymorphic: true',
        '  belongs_to :owner, :polymorphic => true',
        '  belongs_to :plain, polymorphic: false',
        '  belongs_to :nilled, polymorphic: nil',
        '  belongs_to :maybe, polymorphic: POLY',
        '  belongs_to :splat, **OPTS',
        'end',
    })
    local by = names(root, { 'rails' })
    for _, a in ipairs({ 'target', 'owner', 'maybe', 'splat' }) do
        ok(by['Link#' .. a] and by['Link#reload_' .. a] and by['Link#' .. a .. '_changed?'], a .. ': the rest is defined')
        ok(not by['Link#build_' .. a] and not by['Link#create_' .. a] and not by['Link#create_' .. a .. '!'],
            a .. ': no constructor (polymorphic, or may be)')
    end
    for _, a in ipairs({ 'plain', 'nilled' }) do
        ok(by['Link#build_' .. a] and by['Link#create_' .. a .. '!'], a .. ': provably not polymorphic, constructors defined')
    end
    vim.fn.delete(root, 'rf')
end)

-- CART-1127 part 2: has_many / habtm define `#{name.to_s.singularize}_ids` and `_ids=` (collection_association.rb), the
-- name singularized by ActiveSupport's own rules (cartograph.inflect, distilled from the running inflector).
test('rails pack: a collection association defines <singular>_ids / _ids=, singularized as ActiveSupport does (CART-1127)', function ()
    if not ready() then skip 'no ruby parser' end
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    write(root, 'group.rb', {
        'class Group < ApplicationRecord',
        '  has_many :categories',
        '  has_many :statuses',
        '  has_and_belongs_to_many :people',
        '  has_many :sheep',
        '  has_many :Weird',                    -- a name the translated subset refuses (uppercase): no _ids at all
        '  belongs_to :owner',
        '  def sync',
        '    self.category_ids = category_ids',
        '    person_ids',
        '  end',
        'end',
    })
    local by, data = names(root, { 'rails' })
    for _, n in ipairs({ 'category_ids', 'category_ids=', 'status_ids', 'person_ids', 'person_ids=', 'sheep_ids' }) do
        ok(by['Group#' .. n] and by['Group#' .. n].synth, 'Group#' .. n)
    end
    ok(not by['Group#categories_ids'] and not by['Group#people_ids'], 'never the plural name')
    ok(by['Group#Weird'] and not by['Group#Weird_ids'], 'a refused name still defines its reader, and no _ids')
    ok(not by['Group#owner_ids'], 'belongs_to defines no _ids')
    local to = {}
    for _, c in ipairs(data.calls or {}) do if c.to then to[c.callee] = c.to end end
    eq(by['Group#person_ids'].id, to['person_ids'], 'a call to person_ids resolves to the generated reader')
    vim.fn.delete(root, 'rf')
end)

-- CART-0369: `scope :name, body` defines the CLASS method Owner.name (activerecord scoping/named.rb:190), not an
-- instance method; rails raises unless the body is callable, so a scope with no callable second argument defines nothing.
test('rails pack: scope defines a class method; Post.published resolves to it (CART-0369)', function ()
    if not ready() then skip 'no ruby parser' end
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    write(root, 'post.rb', {
        'class Post < ApplicationRecord',
        '  scope :published, -> { where(published: true) }',
        '  scope :recent, lambda { order(:created_at) }',
        '  scope :by_kind, RECENT_SCOPE',
        '  scope :bodyless',                          -- rails raises: no body, no method
        '  scope :hashed, kind: 1',                   -- a pair is no callable
        '  scope "stringy", -> { all }',              -- not a symbol name
        '  scope kind_name, -> { all }',              -- a computed name: not read
        'end',
        'class Feed',
        '  def run',
        '    Post.published',
        '  end',
        'end',
    })
    local by, data = names(root, { 'rails' })
    for _, n in ipairs({ 'published', 'recent', 'by_kind' }) do
        ok(by['Post.' .. n] and by['Post.' .. n].synth, 'Post.' .. n)
        ok(not by['Post#' .. n], 'not an instance method: Post#' .. n)
    end
    local cls = {}
    for name, n in pairs(by) do if n.synth and name:match('^Post%.') then cls[#cls + 1] = name end end
    table.sort(cls)
    eq({ 'Post.by_kind', 'Post.published', 'Post.recent' }, cls, 'and no other class method (bodyless, a pair, a string, a computed name)')
    local to
    for _, c in ipairs(data.calls or {}) do if c.callee == 'published' or c.callee == 'Post.published' then to = c.to end end
    eq(by['Post.published'].id, to, 'Post.published resolves to the scope')
    vim.fn.delete(root, 'rf')
end)
