-- The RUBY language spec + its base helpers and constant tables, extracted
-- via the move-set flow ([[cartograph-spec-layering]]). close_moveset(the 5 BASE
-- helpers) → the ordered 8-symbol base cluster (+RB_ATTR/RB_REJECT_PARENT/
-- RB_BIND_PARENT); RB_ASSOC + ruby_rails_synth are RAILS-PACK-only and stay in
-- the engine with M.packs.rails. node_text is the shared dep. Pure motion.

-- @langs ruby — a spec IS one grammar's mapping, so every node type here is
-- ruby's by construction.

local tsutil = require 'cartograph.spec.tsutil' -- (tsutil.inext: indexed child iteration, CART-1453)
local node_text = require('cartograph.spec.tsutil').node_text

-- Ruby bare-call capture (the "open ceiling"): a bare identifier `save` with
-- no parens/args parses as a plain `identifier`, not a `call`, so the calls
-- query never sees it — yet most idiomatic ruby method calls (attribute reads,
-- `save`/`reload`/`params`) take this form. This scans identifiers in
-- READ/expression positions and returns those that are METHOD CALLS, applying
-- ruby's own var-vs-call rule: a bare name is a local-variable read iff a local
-- of that name is bound in the enclosing method (param, block param, or
-- assignment LHS) — otherwise it is a call on implicit self. Conservative
-- toward SOUNDNESS: any same-named local anywhere in the enclosing method
-- suppresses the call (never emit a call for what might be a var read). The
-- caller keys survivors through qualify_call (R2 → Owner#m). Only identifiers
-- inside a method body are considered (class-body bare calls are DSL = R3; the
-- top level can't key).
local RB_REJECT_PARENT = {
    call = true, method = true, singleton_method = true, alias = true,
    undef = true, scope_resolution = true, setter = true,
    method_parameters = true, block_parameters = true, lambda_parameters = true,
    keyword_parameter = true, optional_parameter = true, splat_parameter = true,
    hash_splat_parameter = true, block_parameter = true, forward_parameter = true,
    destructured_parameter = true,
}

    -- every node type that BINDS its identifier children as locals: params,
    -- block/lambda params, rescue variables (`rescue => e`), for-loop vars, and
    -- pattern-match captures. Over-marking a local only SUPPRESSES a bare call
    -- (sound: never a false call); missing a binder would emit a var read as a
    -- phantom call — so err toward listing more.
    local RB_BIND_PARENT = {
        method_parameters = true, block_parameters = true,
        lambda_parameters = true, keyword_parameter = true,
        optional_parameter = true, splat_parameter = true,
        hash_splat_parameter = true, block_parameter = true,
        destructured_parameter = true, exception_variable = true,
        array_pattern = true, find_pattern = true, hash_pattern = true,
        ['for'] = true,
    }

local function ruby_bare_calls(tsroot, src)
    -- per-method local set (params + block/rescue/for/pattern binds + assignment
    -- LHS in the whole method subtree), memoized by method node id.
    local locals = {}
    local function method_locals(mnode)
        local key = mnode:id()
        local set = locals[key]
        if set then return set end
        set = {}
        locals[key] = set
        local function harvest(n) -- all identifiers in a binding subtree
            if n:type() == 'identifier' then set[node_text(n, src)] = true end
            for _, c in tsutil.inext, n, -1 do harvest(c) end
        end
        local function scan(n)
            local t = n:type()
            if t == 'identifier' then
                local pt = n:parent() and n:parent():type()
                if pt and RB_BIND_PARENT[pt] then set[node_text(n, src)] = true end
            elseif t == 'assignment' or t == 'operator_assignment' then
                local l = n:field('left')[1]
                local lt = l and l:type()
                -- a plain / multiple / destructuring LHS binds; a call/setter/
                -- element_reference LHS (`obj.x =`, `arr[i] =`) is a WRITE call,
                -- not a binding — its identifiers are reads, leave them be
                if lt == 'identifier' then
                    set[node_text(l, src)] = true
                elseif lt and (lt:find('assignment_list')
                    or lt == 'destructured_left_assignment') then
                    harvest(l)
                end
            end
            for _, c in tsutil.inext, n, -1 do scan(c) end
        end
        local body = mnode:field('body')[1]
        if body then scan(body) end
        local params = mnode:field('parameters')[1]
        if params then scan(params) end
        return set
    end

    local out = {}
    local function enclosing_method(n)
        local p = n:parent()
        while p do
            local t = p:type()
            if t == 'method' or t == 'singleton_method' then return p end
            if t == 'class' or t == 'module' or t == 'singleton_class' then
                -- reached a class/module body without a def: not in a method
                -- (unless a singleton_class holds defs — keep walking past it)
                if t == 'singleton_class' then p = p:parent()
                else return nil end
            else
                p = p:parent()
            end
        end
        return nil
    end
    local function walk(n)
        if n:type() == 'identifier' then
            local par = n:parent()
            local pt = par and par:type()
            local ok = pt and not RB_REJECT_PARENT[pt]
            -- assignment/pair: keep only the read side (RHS / value), never
            -- the binding (LHS / key)
            if ok and (pt == 'assignment' or pt == 'operator_assignment') then
                ok = par:field('left')[1] ~= n
            elseif ok and pt == 'pair' then
                ok = par:field('key')[1] ~= n
            end
            if ok then
                local name = node_text(n, src)
                -- method names only (lowercase / _; constants are `constant`
                -- nodes, not identifiers, but guard anyway). `?`/`!`/`=` suffix
                -- predicate/bang methods stay identifiers only with `?`/`!`.
                if name:match('^[a-z_]') then
                    local m = enclosing_method(n)
                    if m and not method_locals(m)[name] then
                        out[#out + 1] = { node = n, name = name }
                    end
                end
            end
        end
        for _, c in tsutil.inext, n, -1 do walk(c) end
    end
    walk(tsroot)
    return out
end

-- Ruby attr_* def-emitters: `attr_accessor :foo` DEFINES accessor methods with
-- no `def` keyword, so nothing is extracted and every `foo` read is an
-- unresolved frontier. This synthesizes the method nodes (`C#foo` reader,
-- `C#foo=` writer) the DSL creates — base-ruby (Module#attr_*), the def-emitter
-- mechanism the rails overlay pack will reuse for associations. Returns
-- {name, node} per emitted method (node = the symbol, for go-to-def).
local RB_ATTR = { attr_reader = 'r', attr_writer = 'w', attr_accessor = 'rw',
    attr = 'r' }

local function ruby_synth_defs(tsroot, src)
    local out = {}
    local function owner_kind(callnode)
        local p, inst, owner = callnode:parent(), true, nil
        while p do
            local t = p:type()
            if t == 'singleton_class' then inst = false
            elseif t == 'class' or t == 'module' then
                local nn = p:field('name')[1]
                owner = nn and node_text(nn, src); break
            end
            p = p:parent()
        end
        return owner, inst
    end
    local function walk(n)
        if n:type() == 'call' then
            local m = n:field('method')[1]
            local mode = m and RB_ATTR[node_text(m, src)]
            local args = mode and n:field('arguments')[1]
            if args then
                -- THE RECEIVER DECIDES WHOSE METHOD IT IS (CART-1126): none / `self` is the enclosing owner;
                -- `singleton_class.attr_*` defines a SINGLETON method `Owner.x`; a constant receiver
                -- (`Thread.attr_accessor`) defines an instance method of THAT class, `Thread#x`; any other
                -- receiver (`base.attr_accessor`) is a value we do not know, so it mints nothing
                local recv = n:field('receiver')[1]
                local rt = recv and recv:type()
                local owner, inst
                if not recv or rt == 'self' then
                    owner, inst = owner_kind(n)
                elseif rt == 'identifier' and node_text(recv, src) == 'singleton_class' then
                    owner = owner_kind(n); inst = false
                elseif rt == 'constant' or rt == 'scope_resolution' then
                    owner, inst = node_text(recv, src), true
                end
                if owner then
                    local sep = inst and '#' or '.'
                    for _, c in tsutil.inext, args, -1 do
                        local sym
                        if c:type() == 'simple_symbol' then
                            sym = node_text(c, src):sub(2)
                        elseif c:type() == 'string' then
                            sym = node_text(c, src):gsub('[\'"]', '')
                        end
                        if sym and sym:match('^[%a_][%w_]*$') then
                            if mode:find('r') then
                                out[#out + 1] = { name = owner .. sep .. sym, node = c }
                            end
                            if mode:find('w') then
                                out[#out + 1] = { name = owner .. sep .. sym .. '=', node = c }
                            end
                        end
                    end
                end
            end
        end
        for _, ch in tsutil.inext, n, -1 do walk(ch) end
    end
    walk(tsroot)
    return out
end

-- ★ THE SAME DSL AS A GENERATOR DECLARATION (CART-1125, first step): built from RB_ATTR, read by the shared engine
-- (cartograph.generators), and joined row for row against ruby_synth_defs above by tools/generatorjoin.lua. One
-- form per verb: (call (identifier "attr_accessor") (argument_list <symbols…>)); what it generates is a reader
-- `Owner#sym` and/or a writer `Owner#sym=`. ⚠ The owner walk below is written INDEPENDENTLY of owner_kind on
-- purpose, so the join tests it rather than reading the same helper twice.
-- ★ A CALLBACK SYMBOL NAMES A METHOD THE FRAMEWORK WILL CALL (CART-2383, the user's decision 2026-12-06: "a
-- framework-invoked edge from the declaration to the method resolved in its class; verbs as a declared list in the Ruby
-- spec (before_/after_/around_ callbacks and validate); if:/unless: symbols get the same edge tagged as a condition").
-- `before_save :normalize_title` DEFINES nothing (that is the def-emitters' job) and CALLS nothing at its site: it
-- registers Owner#normalize_title with a callback chain the framework runs. So the method has a caller the graph never
-- saw, and read as dead. THE VERBS, declared (rails checkout @ ed0f92c, cited per line):
--   activerecord callbacks.rb:280      CALLBACKS (the 19 model callbacks)
--   activerecord transactions.rb:290-308   after_save_commit, after_create_commit, after_update_commit, after_destroy_commit
--   actionpack abstract_controller/callbacks.rb:232   before_action, after_action, around_action
--   activejob callbacks.rb:50-162      before/after/around_perform, before/after/around_enqueue
--   activemodel validations            validate (singular: a METHOD; `validates` names attributes and is not here)
-- NOT here, on purpose: prepend_/append_/skip_*_action (not the decision's before_/after_/around_ verbs; skip_ REMOVES a
-- callback), before_commit (:nodoc:, internal). The emitter: (tsroot, src) -> { { name = 'Owner#sym', node, cond } }
-- where cond = the symbol came from an `if:` / `unless:` option (a condition the framework evaluates). The owner is
-- the nearest class or module; a call with a receiver other than `self`, or inside `class << self`, emits nothing.
local RB_CALLBACKS = {}
for _, v in ipairs({ 'after_initialize', 'after_find', 'after_touch', 'before_validation', 'after_validation',
        'before_save', 'around_save', 'after_save', 'before_create', 'around_create', 'after_create',
        'before_update', 'around_update', 'after_update', 'before_destroy', 'around_destroy', 'after_destroy',
        'after_commit', 'after_rollback',
        'after_save_commit', 'after_create_commit', 'after_update_commit', 'after_destroy_commit',
        'before_action', 'after_action', 'around_action',
        'before_perform', 'after_perform', 'around_perform', 'before_enqueue', 'after_enqueue', 'around_enqueue',
        'validate' }) do
    RB_CALLBACKS[v] = true
end
local RB_CB_COND = { ['if'] = true, unless = true }
-- @langs-ok ruby `call` / `simple_symbol` / `pair` / `array` / `singleton_class` — the ruby spec's own harvest
local function ruby_callback_refs(tsroot, src)
    local out = {}
    local function owner(n)
        local p = n:parent()
        while p do
            local t = p:type()
            if t == 'singleton_class' then return nil end
            if t == 'class' or t == 'module' then
                local nn = p:field('name')[1]
                return nn and node_text(nn, src)
            end
            p = p:parent()
        end
    end
    local function sym(c) -- a `:name` symbol's method name, or nil
        if c:type() ~= 'simple_symbol' then return nil end
        local s = node_text(c, src):sub(2)
        return s:match('^[%a_][%w_]*[?!]?$') and s or nil
    end
    local function walk(n)
        if n:type() == 'call' then
            local m, recv = n:field('method')[1], n:field('receiver')[1]
            local args = m and RB_CALLBACKS[node_text(m, src)] and n:field('arguments')[1]
            local C = args and (not recv or recv:type() == 'self') and owner(n)
            if C then
                for _, c in tsutil.inamed, args, -1 do
                    local s = sym(c)
                    if s then
                        out[#out + 1] = { name = C .. '#' .. s, node = c }
                    elseif c:type() == 'pair' then
                        local k, v = c:field('key')[1], c:field('value')[1]
                        local kt = k and node_text(k, src):gsub('^:', ''):gsub(':$', '')
                        if kt and RB_CB_COND[kt] and v then
                            local vs = { v }
                            if v:type() == 'array' then
                                vs = {}
                                for _, e in tsutil.inamed, v, -1 do vs[#vs + 1] = e end
                            end
                            for _, e in ipairs(vs) do
                                local es = sym(e)
                                if es then out[#out + 1] = { name = C .. '#' .. es, node = e, cond = true } end
                            end
                        end
                    end
                end
            end
        end
        for _, ch in tsutil.inamed, n, -1 do walk(ch) end
    end
    walk(tsroot)
    return out
end

local ruby_attr_generator = {
    name = 'ruby.attr', source = 'spec', why = 'Module#attr_* defines accessor methods (RB_ATTR)',
    context = function (node, src)
        local sing = false
        local p = node:parent()
        while p do
            local t = p:type()
            if t == 'singleton_class' then sing = true
            elseif t == 'class' or t == 'module' then
                local nn = p:field('name')[1]
                if not nn then return nil, 'an anonymous class' end
                return { owner = node_text(nn, src), sep = sing and '.' or '#' }
            end
            p = p:parent()
        end
        return nil, 'no enclosing class or module'
    end,
    project = { simple_symbol = function (s) return (s:gsub('^:', '')) end },
    lang = 'ruby',
    forms = (function ()
        -- per verb, the three receivers as SOURCE: bare (the owner, `#` or `.` from context), `singleton_class.`
        -- (a singleton method, `Owner.x`; ruby_synth_defs reads the receiver too since CART-1126) and a constant
        -- (`Thread.attr_accessor :x` defines `Thread#x`)
        local fs, verbs = {}, {}
        for v in pairs(RB_ATTR) do verbs[#verbs + 1] = v end
        table.sort(verbs)
        local syms = { 'simple_symbol', 'string' }
        for _, v in ipairs(verbs) do
            local function outs(prefix)
                local o = {}
                if RB_ATTR[v]:find('r') then o[#o + 1] = { prefix .. '$s', each = 'syms', as = 's', ok = '^[%a_][%w_]*$' } end
                if RB_ATTR[v]:find('w') then o[#o + 1] = { prefix .. '$s=', each = 'syms', as = 's', ok = '^[%a_][%w_]*$' } end
                return o
            end
            fs[#fs + 1] = { name = v, site = v .. ' __syms__', holes = { syms = syms }, out = outs('$owner$sep') }
            fs[#fs + 1] = { name = 'singleton_class.' .. v, site = 'singleton_class.' .. v .. ' __syms__',
                holes = { syms = syms }, out = outs('$owner.') }
            fs[#fs + 1] = { name = 'Constant.' .. v, site = '__recv.' .. v .. ' __syms__',
                holes = { syms = syms, recv = { 'constant', 'scope_resolution' } }, out = outs('$recv#') }
        end
        return fs
    end)(),
}

-- Ruby R4 inheritance + mixin scan: the ancestor edges that recover R2/R3's
-- inherited-method frontiers. `class C < D` → C inherits D's instance methods
-- (D#m) and singleton methods (D.m). `include M` / `prepend M` → C gains M's
-- INSTANCE methods (M#m). `extend M` → C gains M's instance methods as its own
-- SINGLETON methods. Returns edges {c=child, p=parent, mode}: 'inst' (look up
-- p#member), 'sings' (superclass singleton, look up p.member), 'singe' (extend
-- module, look up p#member). resolve_ruby_ancestors walks these when a keyed
-- `C#m`/`C.m` misses (nearest-ancestor, unique-or-skip, hedged ~).
local function ruby_ancestors(tsroot, src)
    local out = {}
    local function tailc(node)
        return node_text(node, src):match('([%w_]+)%s*$')
    end
    local function walk(n, cls)
        local t = n:type()
        local mine = cls
        if t == 'class' then
            local nm = n:field('name')[1]
            mine = nm and tailc(nm)
            local sc = n:field('superclass')[1]
            if mine and sc then
                local par = tailc(sc)
                if par then
                    out[#out + 1] = { c = mine, p = par, mode = 'inst' }
                    out[#out + 1] = { c = mine, p = par, mode = 'sings' }
                end
            end
        elseif t == 'module' then
            local nm = n:field('name')[1]
            mine = nm and tailc(nm)
        elseif t == 'call' and cls then
            local m = n:field('method')[1]
            local mn = m and node_text(m, src)
            if mn == 'include' or mn == 'prepend' or mn == 'extend' then
                local a = n:field('arguments')[1]
                if a then
                    for _, ac in tsutil.inext, a, -1 do
                        local at = ac:type()
                        if at == 'constant' or at == 'scope_resolution' then
                            out[#out + 1] = { c = cls, p = tailc(ac),
                                mode = mn == 'extend' and 'singe' or 'inst' }
                        end
                    end
                end
            end
        end
        for _, ch in tsutil.inext, n, -1 do walk(ch, mine) end
    end
    walk(tsroot, nil)
    return out
end

-- Ruby R4 `super` keyword: bare `super` / `super(args)` inside `C#foo` calls the
-- ANCESTOR's `foo` (the enclosing method's own name), skipping C's definition.
-- Returns super sites {node, member (enclosing def name), sing (singleton
-- context), cls (enclosing class/module)}; resolve_ruby_ancestors chases the
-- ancestor chain for `member` (its chase already looks at PARENTS, so C's own
-- def is skipped). `super` is its own grammar node (bare → parent body_statement;
-- `super(x)` → the method-child of a call) — NOT captured by the calls query.
local function ruby_super_calls(tsroot, src)
    local out = {}
    local function walk(n)
        if n:type() == 'super' then
            local p, member, sing, cls = n:parent(), nil, false, nil
            while p do
                local t = p:type()
                if (t == 'method' or t == 'singleton_method') and not member then
                    local nm = p:field('name')[1]
                    member = nm and node_text(nm, src)
                    if t == 'singleton_method' then sing = true end
                elseif t == 'singleton_class' then
                    sing = true
                elseif t == 'class' or t == 'module' then
                    local nm = p:field('name')[1]
                    cls = nm and node_text(nm, src):match('([%w_]+)%s*$')
                    break
                end
                p = p:parent()
            end
            if member and cls and member:match('^[%a_]') then
                out[#out + 1] = { node = n, member = member, sing = sing, cls = cls }
            end
        end
        for _, c in tsutil.inext, n, -1 do walk(c) end
    end
    walk(tsroot)
    return out
end

-- Ruby R5 (rescoped, ADDITIVE) constructor binding scan: `u = Const.new` types
-- the local `u` to `Const`, so an unresolved `u.foo` resolves to `Const#foo`
-- (own or inherited). Restricted to `.new` on a bare constant (sound — a
-- constructor returns exactly an instance). Returns {var, cls}; a var assigned
-- more than once in the file drops to ambiguous (the single-assignment gate at
-- resolve time). This is the SAME scan the reverted exact-only R5 used — the
-- rescope is purely in HOW it's consumed (additive, `full` kept bare, only
-- unresolved calls), not in the typing.
--
-- R5b-more ([[cartograph-ruby-arc]]): `finders` (a set, threaded from the RAILS
-- pack's ctor_finders — nil for pure Ruby) extends the typing to ActiveRecord
-- class FINDERS that return a model instance (`u = User.find/find_by/find_or_*`).
-- SAME shape as `.new` (the receiver is the constant, the result is an instance
-- of it), so it rides the identical bind/gate/resolve machinery. DELIBERATELY a
-- pack input, not base ruby: `find_by` is only instance-returning under Active-
-- Record — a pure-Ruby project must not assume it. Relation-returning verbs
-- (where/all/order) are NOT finders (they yield a Relation, not an instance);
-- generic first/last/take are excluded too (measured: 0 wins, collection over-
-- reach risk — ormfinder probe 2026-07-24).
local function ruby_ctor_binds(tsroot, src, finders)
    local out = {}
    local function walk(n)
        if n:type() == 'assignment' then
            local l = n:field('left')[1]
            local r = n:field('right')[1]
            -- R5: a local `x = C.new`; R5b: an ivar `@x = C.new` (per-file keyed
            -- by `@x`; a same-named ivar across two classes in one file → the
            -- single-assignment gate drops it — conservative, no wrong type).
            local lt = l and l:type()
            if (lt == 'identifier' or lt == 'instance_variable')
                and r and r:type() == 'call' then
                local recv = r:field('receiver')[1]
                local m = r:field('method')[1]
                if recv and recv:type() == 'constant' and m then
                    local mn = node_text(m, src)
                    if mn == 'new' or (finders and finders[mn]) then
                        out[#out + 1] = { var = node_text(l, src),
                            cls = node_text(recv, src) }
                    end
                end
            end
        end
        for _, c in tsutil.inext, n, -1 do walk(c) end
    end
    walk(tsroot)
    return out
end

-- ── THE WRITE AXIS (CART-1584) ────────────────────────────────────────────────────────────────────────────────────
-- IS THIS MENTION A WRITE? ruby's targets: `x = v`, `@x ||= v`, `a, b = …` (a left_assignment_list), `h[k] = v` (the
-- element_reference's object writes, as lua's `t[k]`), and a SETTER `obj.attr = v` (a call whose receiver rides the
-- chain). Declared as a pair with write_gate (the prefilter): without it the classifier never runs (CART-0532).
local function ruby_is_write(c, n)
    local cur, p = c, n
    while p do
        local pt = p:type()
        if pt == 'element_reference' and p:named_child(0) == cur then cur, p = p, p:parent()
        elseif pt == 'call' and p:field('receiver')[1] == cur then cur, p = p, p:parent()
        else break end
    end
    if p and p:type() == 'left_assignment_list' then cur, p = p, p:parent() end
    if not p then return false end
    local pt = p:type()
    return (pt == 'assignment' or pt == 'operator_assignment') and p:field('left')[1] == cur
end

-- ── THE GUARD GRAMMAR (CART-1584) ─────────────────────────────────────────────────────────────────────────────────
-- ruby's memos: `@x ||= v` (the commonest idiom of the language), `@y = … if @y.nil?`, `@h[k] = … unless
-- @h.key?(k)`, `if !@n`. `unless` and `until` INVERT the condition — their body is the else arm of it, their own
-- `else` a then arm — and a MODIFIER puts its body before the condition, so `cond_of` / `arm` say which is which. A
-- block does not rebind self but may run later: it stops the guard search (a write in it is unguarded).
local chain_eq, optext_is, unparen = tsutil.chain_eq, tsutil.optext_is, tsutil.unparen
local RB_MEMBER = { ['key?'] = true, ['has_key?'] = true, ['include?'] = true, ['member?'] = true }
-- `r.m` / `r.m(a)` -> receiver, method name, the single argument (nil when none)
local function rb_call(n, src)
    if n:type() ~= 'call' then return nil end
    local r, m = n:field('receiver')[1], n:field('method')[1]
    if not (r and m) then return nil end
    local args = n:field('arguments')[1]
    local a = args and args:named_child_count() == 1 and args:named_child(0) or nil
    return r, node_text(m, src), a, args
end
local function rb_member_chain(n, src, chain) -- `h.key?(k)` names `h[k]`
    local r, m, a = rb_call(n, src)
    return r ~= nil and a ~= nil and RB_MEMBER[m] and chain == node_text(r, src) .. '[' .. node_text(a, src) .. ']'
end
local function rb_negated(n) -- `!x` / `not x` -> x
    if n:type() ~= 'unary' then return nil end
    local op = n:child(0)
    if op and not op:named() and (op:type() == '!' or op:type() == 'not') then return unparen(n:named_child(0)) end
    return nil
end
local function rb_nil_operand(n, ops)
    if n:type() ~= 'binary' or not optext_is(n, nil, ops) then return nil end
    local a, b = unparen(n:named_child(0)), unparen(n:named_child(1))
    if b and b:type() == 'nil' then return a end
    if a and a:type() == 'nil' then return b end
    return nil
end
local RB_INVERTED = { unless = true, unless_modifier = true, ['until'] = true, until_modifier = true }
local RUBY_GUARDS = {
    cond = { ['if'] = true, unless = true, elsif = true, if_modifier = true, unless_modifier = true, ['while'] = true,
        ['until'] = true, while_modifier = true, until_modifier = true, conditional = true },
    cond_of = function (p) return p:field('condition')[1] end,
    arm = function (p, node)
        local pt = p:type()
        if RB_INVERTED[pt] then
            if p:field('alternative')[1] == node then return 'then' end -- (`unless c … else <here>`: c holds)
            return 'else'                                                -- (the body: c failed)
        end
        if p:field('alternative')[1] == node then return node:type() == 'elsif' and 'elseif' or 'else' end
        return nil
    end,
    else_t = 'else', elseif_t = 'elsif',
    fn = { method = true, singleton_method = true, lambda = true, block = true, do_block = true },
    binop = 'binary', andops = { ['&&'] = true, ['and'] = true },
    negop = 'unary', negtok = '!', pfield = 'parameters',
    pw_refsem = true,
    abs_test = function (n, src, chain)
        local r, m, a = rb_call(n, src)
        if r and m == 'nil?' and a == nil then return chain_eq(unparen(r), src, chain) end
        local x = rb_nil_operand(n, { ['=='] = true })
        if x then return chain_eq(x, src, chain) end
        local y = rb_negated(n)
        if y then return chain_eq(y, src, chain) or rb_member_chain(y, src, chain) end
        return false
    end,
    presence = function (cond, src, chain)
        cond = unparen(cond)
        if cond == nil then return false end
        if chain_eq(cond, src, chain) then return true end
        local x = rb_nil_operand(cond, { ['!='] = true })
        if x then return chain_eq(x, src, chain) end
        return rb_member_chain(cond, src, chain)
    end,
    -- `X ||= v` / `X = X || v`
    rhs_setonce = function (top, src, chain)
        local p = top:parent()
        if not p then return false end
        if p:type() == 'operator_assignment' and p:field('left')[1] == top and optext_is(p, src, { ['||='] = true }) then return true end
        if p:type() == 'assignment' and p:field('left')[1] == top then
            local rhs = unparen(p:field('right')[1])
            if rhs and rhs:type() == 'binary' and optext_is(rhs, src, { ['||'] = true, ['or'] = true }) then
                local l = unparen(rhs:named_child(0))
                return l ~= nil and chain_eq(l, src, chain())
            end
        end
        return false
    end,
}

-- ── LEXICAL SCOPES (CART-1598, ruby) ──────────────────────────────────────────────────────────────────────────────
-- ruby declared no scope model, so the cross-file unique join claimed every param and local. A method binds its
-- params and every local its body assigns (`x = …`, `a, b = …`, `x += …`, a for / rescue variable) — FROM THE
-- ASSIGNING ROW: before it a bare `x` is a method call —; a block / lambda binds its params. No fn_locals: a local
-- is never CALLED as `x(…)` in ruby (that is always a method), so the callee gate has nothing to shadow.
local function rb_names(n, src, out, row)
    if not n then return end
    local t = n:type()
    if t == 'identifier' then
        local nm = node_text(n, src)
        local b = out[nm]
        if not b or (b.row and row and row < b.row) then out[nm] = { row = row } end -- (the FIRST assignment)
    elseif t == 'left_assignment_list' or t == 'destructured_parameter' or t == 'destructured_left_assignment'
        or t == 'rest_assignment' or t == 'exception_variable' then
        for _, c in tsutil.inamed, n, -1 do rb_names(c, src, out, row) end
    end
end
local function rb_params(node, src, out)
    local ps = node:field('parameters')[1]
    if not ps then return end
    for _, c in tsutil.inext, ps, -1 do
        local t = c:type()
        if t == 'identifier' or t == 'destructured_parameter' then rb_names(c, src, out)
        elseif c:named() then rb_names(c:field('name')[1], src, out) end -- (optional / splat / keyword / block params)
    end
end
local function rb_method(node, src, out)
    rb_params(node, src, out)
    local function walk(n)
        for _, c in tsutil.inext, n, -1 do
            local t = c:type()
            if t == 'method' or t == 'singleton_method' or t == 'class' or t == 'module' then
                -- (a nested def / class is its own scope)
            else
                local row = select(1, c:range())
                if t == 'assignment' or t == 'operator_assignment' then rb_names(c:field('left')[1], src, out, row)
                elseif t == 'for' then rb_names(c:field('pattern')[1], src, out, row)
                elseif t == 'exception_variable' then rb_names(c, src, out, row) end
                walk(c)
            end
        end
    end
    local body = node:field('body')[1]
    if body then walk(body) end
end
local RUBY_LEXICAL_SCOPES = {
    method = { kind = 'param', harvest = rb_method }, singleton_method = { kind = 'param', harvest = rb_method },
    block = { kind = 'param', harvest = rb_params }, do_block = { kind = 'param', harvest = rb_params },
    lambda = { kind = 'param', harvest = rb_params },
}

return {
    lexical_scopes = RUBY_LEXICAL_SCOPES, -- CART-1598
    is_write = ruby_is_write,
    write_gate = { assignment = true, operator_assignment = true, element_reference = true, call = true,
        left_assignment_list = true },
    guards = RUBY_GUARDS,
    -- CALL POSITIONS (CART-0499): parent node type -> which child holds the
    -- CALLEE NAME, as a field name or a named-child index. Replaces a
    -- hardcoded four-name or-chain inline in the provider that php, java,
    -- bash, rust macros, ruby and haskell were all missing from -- so a call
    -- to a corpus-unique function became a fn REFERENCE and minted a `reg`
    -- edge ("kept alive by top-level DATA"), a different fact. 96.6% of
    -- mantisbt's reg occurrences were mislabelled calls.
    call_positions = {
        call = 'method', -- ★ `call` WAS in the old global list, but the old test
        -- only tried the `function` and `name` fields -- ruby names it `method`,
        -- so ruby's callees were never marked either. Not in the ticket
    },
        exts = { 'rb' },
        functions = [=[
            (method name: (_) @name) @def
            (singleton_method name: (_) @name) @def
            (call block: (do_block) @adef)
            (call block: (block) @adef)
        ]=],
        -- ★ A BLOCK IS MINTED WHERE NO METHOD ENCLOSES IT (CART-0008): `<callee>#cb`, owning the calls inside it —
        -- an rspec `it` body, a `describe`, a class-body `included do`. The call's type -> the field naming its callee.
        -- It carries NO flow record: the walk below does not stop at a block (see fn_types), so its rows stay in the
        -- enclosing record and the node is a range only (treesitter handle_anon_block).
        anon_block = { call = 'method' },
        calls = [=[
            (call method: (identifier) @name) @call
            (call method: (constant) @name) @call
        ]=],
        vars = [=[
            (program (assignment
                left: (constant) @vname right: (_) @value) @vdef)
        ]=],
        params_field = 'parameters',
        body_field = 'body',
        -- `block` / `do_block` are deliberately ABSENT. A ruby block is not a
        -- function scope: it CLOSES OVER the enclosing method's locals, so
        -- treating one as a scope boundary would cut a def from its uses.
        -- `lambda` DOES introduce one — for ENCLOSURE. It is listed here and
        -- excluded from the flow stop below, and the distinction is the whole
        -- lesson of CART-0308: "which function encloses this node" and "where
        -- does the flow walk stop" are two different sets, and a stop is only
        -- sound where the extractor mints a node to receive the rows.
        fn_types = { method = true, singleton_method = true, lambda = true },
        -- `lambda` is a scope for ENCLOSURE but the `functions` query above mints
        -- only method/singleton_method, so it is not a sound flow STOP: stopping
        -- there deletes the closure's rows instead of relocating them (CART-0308).
        fn_unminted = { lambda = true },
        is_method = function (_, def)
            if def:type() == 'singleton_method' then return true end
            local p = def:parent()
            while p do
                local t = p:type()
                if t == 'class' or t == 'module'
                    or t == 'singleton_class' then return true end
                p = p:parent()
            end
            return false
        end,
        -- Owner#full_name (instance) / Owner.find_by_city (singleton).
        -- A plain `def m` inside `class << self` is a SINGLETON (class)
        -- method — key it with `.`, not `#` (else `Owner.m` calls miss it
        -- and tail-collide onto an unrelated `X#m`). Detected by a
        -- singleton_class ancestor whose receiver is `self`.
        qualify = function (name, defn, src)
            local sep = defn:type() == 'singleton_method' and '.' or '#'
            local p = defn:parent()
            while p do
                local t = p:type()
                if t == 'singleton_class' then
                    local v = p:field('value')[1]
                    if v and node_text(v, src) == 'self' then sep = '.' end
                elseif t == 'class' or t == 'module' then
                    local cn = p:field('name')[1]
                    return cn and (node_text(cn, src)
                        .. sep .. name) or name
                end
                p = p:parent()
            end
            return name
        end,
        -- classes/modules wrap the real content
        block_skip = { class = true, module = true, singleton_class = true },
        -- bare calls dispatch on self, and inheritance/mixins make the
        -- target unknowable beyond the file: ruby's scope IS the file —
        -- bare names never link cross-file. Honesty over reach: most
        -- ruby calls SHOULD stay unresolved frontiers.
        scope = function (file, _)
            return file
        end,
        id_fn_refs = false,
        -- BASE-RUBY vocabulary: the Object protocol, Enumerable, String/Array/
        -- Hash core — never absorbed by a project def. The RAILS framework verbs
        -- (save/where/find/create/params/render/…) moved OUT to the `rails`
        -- overlay pack (M.packs.rails) — a pure-Ruby project's `save` should
        -- resolve to its OWN def, not be refused as ActiveRecord vocab. The pack
        -- unions its vocab back in for a Rails corpus. ([[cartograph-modular-specs]])
        stdlib_names = { new = true,
            all = true, first = true, last = true, count = true,
            name = true, id = true, to_s = true, to_a = true, to_h = true,
            each = true, map = true, select = true, reject = true,
            include = true, empty = true,
            length = true, size = true, push = true,
            call = true, run = true, inspect = true,
            hash = true, dup = true, freeze = true, fetch = true,
            dig = true, merge = true, join = true, split = true,
            strip = true, gsub = true, sub = true, match = true,
            scan = true, upcase = true, downcase = true, key = true,
            keys = true, values = true, sort = true, uniq = true,
            flatten = true, compact = true, reduce = true, inject = true,
            title = true, body = true, value = true, type = true,
            status = true, message = true, user = true },
        -- R1 constant-receiver keying: `Foo.bar` / `A::B.baz` name a
        -- SINGLETON (class/module) method of the receiver constant, so the
        -- resolution key is `Receiver.method` — an exact match against the
        -- singleton def (`def self.bar` in `class Foo` → `Foo.bar`, per the
        -- `qualify` hook). `A::B::C.m` keys on the TAIL constant `C` (defs
        -- qualify by the innermost class name only). A constant explicitly
        -- NAMES the class, so the key legally crosses files (class reopening
        -- is corpus-wide) via the dotted-global path in resolve(). `.new` is
        -- R1b (needs constructor keying + callee preservation), not yet done.
        --
        -- R2 implicit-self keying: a bare call (no receiver) or explicit
        -- `self.m` dispatches on `self`. In an INSTANCE method body self is
        -- an instance → `Owner#m`; in a singleton context (`def self.x` /
        -- `class << self`) self is the class → `Owner.m`; at pure class-body
        -- level a bare call is class-level DSL (attr_accessor…) = R3, left
        -- bare. Corpus-wide (classes reopen). HEDGED (~): the static owner
        -- is the nearest definition, but dynamic dispatch can land on a
        -- subclass override (the B3 position).
        qualify_call = function (calln, name, src)
            local ct = calln:type()
            -- `call` = paren'd/command/receiver call; `identifier` = a bare
            -- no-paren call surfaced by scan_bare_calls (an implicit-self call).
            if ct ~= 'call' and ct ~= 'identifier' then return nil end
            if name:find('.', 1, true) or name:find(':', 1, true) then
                return nil
            end
            local recv = calln:field('receiver')[1]
            local rt = recv and recv:type()
            if rt == 'constant' or rt == 'scope_resolution' then
                local cn = rt == 'constant' and node_text(recv, src)
                    or node_text(recv, src):match('([%w_]+)%s*$')
                if not cn or cn == '' then return nil end
                if name == 'new' then return nil end -- R1b
                return cn .. '.' .. name, nil, nil, nil, nil, 'written' -- (CART-0695)
            end
            if recv == nil or rt == 'self' then
                local p, inst, owner = calln:parent(), nil, nil
                while p do
                    local t = p:type()
                    if t == 'method' then
                        if inst == nil then inst = true end
                    elseif t == 'singleton_method'
                        or t == 'singleton_class' then
                        inst = false
                    elseif t == 'class' or t == 'module' then
                        local nn = p:field('name')[1]
                        owner = nn and node_text(nn, src)
                        break
                    end
                    p = p:parent()
                end
                -- inst==nil → a class-body call (no enclosing def): DSL, R3.
                if not owner or inst == nil then return nil end
                -- hedge = { rule } (the documented shape): the census groups
                -- by it, and the edge caps at ~ (dynamic dispatch may hit a
                -- subclass override of this self-method).
                return owner .. (inst and '#' or '.') .. name,
                    { rule = 'self-dispatch' }, nil, nil, nil, 'self' -- (the enclosing class, CART-0695)
            end
            return nil
        end,
        -- receiver evidence (a constant-named class) demands an EXACT match:
        -- `Foo.bar` with no `Foo.bar` def is an honest frontier (inherited via
        -- mixin/superclass = R4, or external), NEVER a promiscuous tail guess
        -- onto some unrelated `C#bar` (arc trap #1: bare tail-match is
        -- promiscuous). The dotted-global exact path stays; only the tail
        -- fallback is suppressed for these keys.
        exact_only_key = function (name)
            return name:match('^%u[%w_]*[.#]') ~= nil
        end,
        -- `#` is ruby's instance-method separator (`Owner#m`): a qualified
        -- name that, like `.`/`::`, legally crosses files (a reopened class
        -- is corpus-wide). Gated so JS private-field `#priv` is untouched.
        hash_qualified = true,
        -- the "open ceiling" fix: surface bare no-paren calls (`save`, an
        -- attribute read) that parse as `identifier`, not `call` — the calls
        -- query can't see them. Returns {node,name} for identifiers that are
        -- METHOD CALLS (var-vs-call resolved); the caller keys each through
        -- qualify_call (R2 → Owner#m) and emits a call record.
        scan_bare_calls = ruby_bare_calls,
        -- attr_* DSL def-emitters: synthesize the accessor method nodes
        -- `attr_accessor :foo` creates (`Owner#foo` / `Owner#foo=`) so calls
        -- (esp. bare attribute reads) resolve. See ruby_synth_defs.
        synth_defs = ruby_synth_defs,
        callback_refs = ruby_callback_refs, -- framework-invoked callback symbols (CART-2383)
        generators = { ruby_attr_generator }, -- CART-1125: the same DSL, declared for the shared engine
        -- R4 inheritance + mixins: ancestor edges (superclass / include / prepend
        -- / extend) so a keyed `C#m`/`C.m` that misses walks the chain. See
        -- ruby_ancestors + resolve_ruby_ancestors.
        scan_ancestors = ruby_ancestors,
        -- R4 `super` keyword: bare/paren'd super calls the ancestor's same-named
        -- method. See ruby_super_calls + resolve_ruby_ancestors (superx path).
        scan_super = ruby_super_calls,
        -- R5 (additive) receiver-typing: the identifier-receiver local of a
        -- `x.foo` call, stored as c.recv (full stays bare → heuristic intact).
        recv_local = function (calln, src)
            if calln:type() ~= 'call' then return nil end
            local r = calln:field('receiver')[1]
            -- identifier (`x.foo`) or ivar (`@x.foo`, R5b) receiver
            if r and (r:type() == 'identifier'
                or r:type() == 'instance_variable') then
                return node_text(r, src)
            end
        end,
        -- R5 constructor bindings (`u = Const.new`) → data.ruby_ctor, consumed
        -- by resolve_ruby_ancestors' recv path. See ruby_ctor_binds.
        scan_ctors = ruby_ctor_binds,
        import_call = 'require_relative',
        resolve_import = function (mod, files, from)
            local dir = from and from:match('^(.*)/[^/]*$') or ''
            local rel = (dir ~= '' and dir .. '/' or '') .. mod .. '.rb'
            -- normalize ../ segments
            while rel:find('/[^/]+/%.%./') do
                rel = rel:gsub('/[^/]+/%.%./', '/', 1)
            end
            rel = rel:gsub('^%./', '')
            if files[rel] then return rel end
        end,
}
