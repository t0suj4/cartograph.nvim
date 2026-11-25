-- Unit tests for the narrowing lens (INC 1: Lua nil/truthiness). Pure; operates
-- over a store + focused fn id, riding cfg.guards_over.

local narrow = require 'cartograph.narrow'
local ts = require 'cartograph.providers.treesitter'
local store = require 'cartograph.store'

local function ready(lang)
    return pcall(vim.treesitter.language.add, lang or 'lua')
end

local function ingest(lines, ext)
    local root = vim.fn.tempname()
    vim.fn.mkdir(root, 'p')
    local fd = assert(io.open(root .. '/m.' .. (ext or 'lua'), 'w'))
    fd:write(table.concat(lines, '\n')); fd:close()
    store.ingest(ts.extract(root))
end

local function fn_id(name)
    for _, n in ipairs(store.data.nodes) do if n.name == name then return n.id end end
end

-- env (as {[var]=kind}) active at the statement on source line `ln`
local function env_at(name, ln)
    for _, p in ipairs(narrow.narrow(store, fn_id(name)).points) do
        if p.line == ln then return p.env end
    end
    return {}
end

test('narrow.facts_at: the RAW facts at a position — truthy stays truthy (it rules out false), file scope and an unknown function are refused (CART-1668)', function ()
    if not ready() then return end
    local lines = { 'local x = 1', 'local function f(a, b)', '  if a then', '    if b ~= nil then', '      return a + b', '    end', '  end', 'end', 'return f' }
    ingest(lines)
    local text = table.concat(lines, '\n')
    -- (row 4 = `return a + b`, 0-based; `a` at col 13)
    local env = assert(narrow.facts_at(store, 'm.lua', text, 4, 13))
    eq('truthy', env.a, 'the display env collapses this to non-nil; a rewrite asking about `false` needs it raw')
    eq('non-nil', env.b)
    local none, why = narrow.facts_at(store, 'm.lua', text, 0, 6)
    eq(nil, none); ok(tostring(why):find('file scope', 1, true), tostring(why))
    -- the same text under a name the graph does not hold: no flow record, so no fact is sound
    local n2, why2 = narrow.facts_at(store, 'other.lua', text, 4, 13)
    eq(nil, n2); ok(tostring(why2):find('no node of the graph', 1, true), tostring(why2))
end)

test('narrow.facts_at: a LOCAL\'S OWN DEFINITION — `local t = {}` never assigned again is a table; a closure that assigns it, a nearer parameter, or a call initializer proves nothing (CART-1668)', function ()
    if not ready() then return end
    local lines = {
        'local function f(p, q)',            -- 0
        '  local t, s, n = {}, "x", 1',      -- 1
        '  local u = {}',                    -- 2
        '  local g = function () u = false end', -- 3
        '  local c = io.open("x")',          -- 4
        '  local p, v = {}, q or {}',        -- 5: p shadows the parameter (the NEAREST binding); v READS q
        '  do',                              -- 6
        '    local function s() end',        -- 7: a nearer binder of s: no fact
        '    return t, s, n, u, c, p, v',    -- 8
        '  end',
        'end',
        'return f' }
    ingest(lines)
    local text = table.concat(lines, '\n')
    local env = assert(narrow.facts_at(store, 'm.lua', text, 8, 11))
    eq('type:table', env.t)
    eq('type:number', env.n)
    eq(nil, env.s, 'the nearer `local function s` binds it')
    eq(nil, env.u, 'a closure assigns u')
    eq(nil, env.c, 'a call proves no type')
    eq('type:table', env.p, 'the local that shadows the parameter')
    eq(nil, env.q, 'a parameter proves nothing')
    eq(nil, env.v, '`q or {}` reads q: a table only when q is falsy — the sandbox read nil there, the program need not')
end)

test('narrow: a call that CANNOT write its argument does not stale a field fact — by the callee\'s effect summary or a builtin\'s signature (CART-1677)', function ()
    if not ready() then return end
    ingest({
        'local M = {}',                                         -- 1
        'local log = {}',                                       -- 2
        'local function peek(t) return t.n end',                -- 3: writes nothing
        'local function poke(t) t.x = nil end',                -- 4: writes its param
        'local function tally(t) log.n = t end',                -- 5: writes MODULE state
        'function M.f(t)',                                      -- 6
        '  if t.x then',                                        -- 7
        '    peek(t)',                                          -- 8
        '    local a = type(t)',                                -- 9
        '    return t.x',                                       -- 10
        '  end',
        'end',
        'function M.g(t)',                                      -- 13
        '  if t.x then',                                        -- 14
        '    poke(t)',                                          -- 15
        '    return t.x',                                       -- 16
        '  end',
        'end',
        'function M.h(t)',                                      -- 19
        '  if t.x then',                                        -- 20
        '    tally(t)',                                         -- 21
        '    return t.x',                                       -- 22
        '  end',
        'end',
        'function M.s(t)',                                      -- 25
        '  if t.x then',                                        -- 26
        '    table.sort(t)',                                    -- 27
        '    return t.x',                                       -- 28
        '  end',
        'end',
        'return M' })
    ok(env_at('M.f', 10)['t.x'], 'peek writes nothing and type is a builtin that writes nothing: t.x survives')
    eq(nil, env_at('M.g', 16)['t.x'], 'poke writes its param: stale')
    eq(nil, env_at('M.h', 22)['t.x'], 'tally writes module state, which could alias t: stale')
    eq(nil, env_at('M.s', 28)['t.x'], 'table.sort writes its first argument: stale')
end)

test('narrow: a staling call BEFORE the guard cannot invalidate it — unless a loop around the use, or a goto, can bring it back (CART-1677)', function ()
    if not ready() then return end
    ingest({
        'local M = {}',                                         -- 1
        'local function poke(t) t.x = nil end',                -- 2: writes its param
        'function M.a(t)',                                      -- 3
        '  poke(t)',                                            -- 4: before the guard
        '  if t.x then',                                        -- 5
        '    return t.x',                                       -- 6
        '  end',
        'end',
        'function M.b(t)',                                      -- 9
        '  if t.x then',                                        -- 10
        '    poke(t)',                                          -- 11: after the guard
        '    return t.x',                                       -- 12
        '  end',
        'end',
        'function M.c(t, xs)',                                  -- 15
        '  for _ in ipairs(xs) do',                             -- 16
        '    poke(t)',                                          -- 17: before, but in the loop around the use
        '    if t.x then',                                      -- 18
        '      local y = t.x',                                  -- 19
        '    end',
        '  end',
        'end',
        'function M.d(t)',                                      -- 23
        '  ::again::',                                          -- 24
        '  poke(t)',                                            -- 25
        '  if t.x then',                                        -- 26
        '    local y = t.x',                                    -- 27
        '    goto again',                                       -- 28
        '  end',
        'end',
        'return M' })
    ok(env_at('M.a', 6)['t.x'], 'poke ran before the guard was checked')
    eq(nil, env_at('M.b', 12)['t.x'], 'poke after the guard: stale')
    eq(nil, env_at('M.c', 19)['t.x'], 'a loop around the use holds the call: stale (conservative)')
    eq(nil, env_at('M.d', 27)['t.x'], 'a goto: no position rule in this function')
end)

test('narrow: a variable REASSIGNED before its guard keeps the guard\'s fact; after it, or in a loop around the use, it does not (CART-1677)', function ()
    if not ready() then return end
    ingest({
        'local M = {}',                                         -- 1
        'function M.a(t)',                                      -- 2
        '  t = t or M.default',                                 -- 3: before the guard
        '  if t then',                                          -- 4
        '    return t',                                         -- 5
        '  end',
        'end',
        'function M.b(t)',                                      -- 8
        '  if t then',                                          -- 9
        '    t = nil',                                          -- 10: after the guard
        '    return t',                                         -- 11
        '  end',
        'end',
        'function M.c(t, xs)',                                  -- 14
        '  for _, x in ipairs(xs) do',                          -- 15
        '    t = x',                                            -- 16: in the loop around the use
        '    if t then',                                        -- 17
        '      local y = t',                                    -- 18
        '    end',
        '  end',
        'end',
        'return M' })
    ok(env_at('M.a', 5).t, 'the reassignment ran before the guard checked t')
    eq(nil, env_at('M.b', 11).t, 'reassigned after the guard')
    eq(nil, env_at('M.c', 18).t, 'a loop around the use holds the reassignment (conservative)')
end)

test('narrow: `if x then` proves x non-nil in the body', function ()

    if not ready('lua') then skip 'no lua parser' end
    ingest {
        'local function f(x)',
        '  if x then',
        '    use(x)',   -- L3
        '  end',
        'end',
        'return { f }',
    }
    eq('non-nil', env_at('f', 3).x)
end)

test('narrow: `if x == nil then return` proves x non-nil AFTER (early exit)', function ()
    if not ready('lua') then skip 'no lua parser' end
    ingest {
        'local function f(x)',
        '  if x == nil then return end',
        '  use(x)',   -- L3
        'end',
        'return { f }',
    }
    eq('non-nil', env_at('f', 3).x)
end)

test('narrow: `x ~= nil` narrows in the body', function ()
    if not ready('lua') then skip 'no lua parser' end
    ingest {
        'local function f(x)',
        '  if x ~= nil then',
        '    use(x)',   -- L3
        '  end',
        'end',
        'return { f }',
    }
    eq('non-nil', env_at('f', 3).x)
end)

test('narrow: an and-conjunction narrows every conjunct', function ()
    if not ready('lua') then skip 'no lua parser' end
    ingest {
        'local function f(a, b)',
        '  if a and b then',
        '    use(a, b)',   -- L3
        '  end',
        'end',
        'return { f }',
    }
    local env = env_at('f', 3)
    eq('non-nil', env.a)
    eq('non-nil', env.b)
end)

test('narrow: `or` does NOT narrow (unsound to)', function ()
    if not ready('lua') then skip 'no lua parser' end
    ingest {
        'local function f(x, y)',
        '  if x or y then',
        '    use(x)',   -- L3 — neither x nor y is proven
        '  end',
        'end',
        'return { f }',
    }
    eq(nil, next(env_at('f', 3)))
end)

test('narrow: `not x then return` proves x non-nil after', function ()
    if not ready('lua') then skip 'no lua parser' end
    ingest {
        'local function f(x)',
        '  if not x then return end',
        '  use(x)',   -- L3
        'end',
        'return { f }',
    }
    eq('non-nil', env_at('f', 3).x)
end)

test('narrow: a statement outside any guard has no narrowing', function ()
    if not ready('lua') then skip 'no lua parser' end
    ingest {
        'local function f(x)',
        '  use(x)',   -- L2 — no guard
        '  if x then use(x) end',
        'end',
        'return { f }',
    }
    eq(nil, next(env_at('f', 2)))
end)

-- ── INC 2: redundant-check elimination ──────────────────────────────────────

-- redundant checks of a fn as { line -> {always} }
local function redundant(name)
    local out = {}
    for _, c in ipairs(narrow.redundant(store, fn_id(name)).checks) do
        out[c.line] = { always = c.always }
    end
    return out
end

test('narrow: re-testing a proven fact is redundant (always true)', function ()
    if not ready('lua') then skip 'no lua parser' end
    -- non-nil determines `x ~= nil` (always true). NOTE `if x` would NOT be redundant
    -- here: x is non-nil but could be `false` — truthy is stronger than non-nil.
    ingest {
        'local function f(x)',
        '  if x ~= nil then',
        '    if x ~= nil then',   -- L3: x already non-nil -> always true
        '      use(x)',
        '    end',
        '  end',
        'end',
        'return { f }',
    }
    local r = redundant('f')
    ok(r[3], 'the inner `if x ~= nil` is redundant')
    eq(true, r[3].always)
end)

test('narrow: `if x` is NOT redundant under x~=nil (x could be false)', function ()
    if not ready('lua') then skip 'no lua parser' end
    ingest {
        'local function f(x)',
        '  if x ~= nil then',
        '    if x then use(x) end',   -- L3: non-nil does NOT prove truthy
        '  end',
        'end',
        'return { f }',
    }
    eq(nil, next(redundant('f')))
end)

test('narrow: a contradicting check is redundant (dead branch)', function ()
    if not ready('lua') then skip 'no lua parser' end
    ingest {
        'local function f(x)',
        '  if x ~= nil then',
        '    if x == nil then',   -- L3: contradicts -> always false, dead then
        '      bad()',
        '    end',
        '  end',
        'end',
        'return { f }',
    }
    local r = redundant('f')
    ok(r[3], 'the `if x == nil` is redundant')
    eq(false, r[3].always)
end)

test('narrow: a check on an unproven var is NOT redundant', function ()
    if not ready('lua') then skip 'no lua parser' end
    ingest {
        'local function f(x, y)',
        '  if x ~= nil then',
        '    if y then use(y) end',   -- L3: y unknown -> not redundant
        '  end',
        'end',
        'return { f }',
    }
    eq(nil, next(redundant('f')))
end)

test('narrow: a check outside the proving guard is NOT redundant', function ()
    if not ready('lua') then skip 'no lua parser' end
    ingest {
        'local function f(x)',
        '  if x ~= nil then use(x) end',
        '  if x then use(x) end',   -- L3: outside the first guard -> not redundant
        'end',
        'return { f }',
    }
    eq(nil, next(redundant('f')))
end)

test('narrow: report surfaces redundant checks', function ()
    if not ready('lua') then skip 'no lua parser' end
    ingest {
        'local function f(x)',
        '  if x ~= nil then',
        '    if x ~= nil then use(x) end',
        '  end',
        'end',
        'return { f }',
    }
    local joined = table.concat(narrow.report(store, fn_id('f')), '\n')
    ok(joined:match('redundant check'), 'the report has a redundant-check section')
    ok(joined:match('always true'), 'and the verdict')
end)

test('narrow: report renders facts; unknown language is reported unsupported', function ()
    if not ready('lua') then skip 'no lua parser' end
    ingest {
        'local function f(x)',
        '  if x then use(x) end',
        'end',
        'return { f }',
    }
    local joined = table.concat(narrow.report(store, fn_id('f')), '\n')
    ok(joined:match('narrowing guard'), 'the report summarizes the narrowing')
    ok(joined:match('x: non%-nil'), 'and the fact')
end)

-- ── field-path narrowing (narrow v2) ─────────────────────────────────────────
test('narrow v2: `if opts.subdirs then` narrows the field path', function ()
    if not ready('lua') then skip 'no lua parser' end
    ingest {
        'local function f(opts)',
        '  if opts.subdirs then',
        '    use(opts.subdirs)',   -- L3
        '  end',
        'end',
        'return { f }',
    }
    eq('non-nil', env_at('f', 3)['opts.subdirs'])
end)

test('narrow v2: discriminant `x.kind == "A"` narrows the path to a value', function ()
    if not ready('lua') then skip 'no lua parser' end
    ingest {
        'local function f(x)',
        '  if x.kind == "A" then',
        '    local v = x.value',   -- L3 — reads a sibling field, does not stale x.kind
        '  end',
        'end',
        'return { f }',
    }
    eq('eq:s:A', env_at('f', 3)['x.kind'])
end)

test('narrow v2: a field-write on the root STALES the path (sound kill)', function ()
    if not ready('lua') then skip 'no lua parser' end
    ingest {
        'local function f(opts)',
        '  if opts.mode then',
        '    opts.mode = nil',      -- field-write → opts unstable
        '    use(opts.mode)',   -- L4 — must NOT be narrowed
        '  end',
        'end',
        'return { f }',
    }
    eq(nil, env_at('f', 4)['opts.mode'])
end)

test('narrow v2: passing the root to a call STALES the path (call may mutate)', function ()
    if not ready('lua') then skip 'no lua parser' end
    ingest {
        'local function f(opts)',
        '  if opts.mode then',
        '    mutate(opts)',         -- opts escapes → unstable
        '    use(opts.mode)',   -- L4 — must NOT be narrowed
        '  end',
        'end',
        'return { f }',
    }
    eq(nil, env_at('f', 4)['opts.mode'])
end)

test('narrow v2: aliasing the root STALES the path (invisible mutation)', function ()
    if not ready('lua') then skip 'no lua parser' end
    ingest {
        'local function f(opts)',
        '  if opts.mode then',
        '    local y = opts',       -- alias → later y.mode=… invisible to opts.mode
        '    use(opts.mode)',   -- L4 — must NOT be narrowed
        '  end',
        'end',
        'return { f }',
    }
    eq(nil, env_at('f', 4)['opts.mode'])
end)

test('narrow v2: a bare var passed to a call is STILL narrowed (call-immune)', function ()
    if not ready('lua') then skip 'no lua parser' end
    ingest {
        'local function f(x)',
        '  if x then',
        '    use(x)',              -- call receives x, but cannot nil a caller local
        '    other(x)',   -- L4 — x still non-nil
        '  end',
        'end',
        'return { f }',
    }
    eq('non-nil', env_at('f', 4).x)
end)

test('narrow v2: redundant discriminant re-test on a field path (dead / always)', function ()
    if not ready('lua') then skip 'no lua parser' end
    ingest {
        'local function f(x)',
        '  if x.kind == "A" then',
        '    if x.kind == "B" then return 1 end',   -- L3 dead (A ~= B)
        '    if x.kind == "A" then return 2 end',   -- L4 always-true
        '  end',
        'end',
        'return { f }',
    }
    local r = redundant('f')
    eq(false, r[3] and r[3].always)   -- dead
    eq(true, r[4] and r[4].always)    -- always-true
end)

-- ── devirtualization report (narrow v2, the type-fact consumer) ──────────────
local function devirt(name) return narrow.devirt(store, fn_id(name)) end

test('devirt: a string-narrowed receiver certifies `s:m()` → string.m', function ()
    if not ready('lua') then skip 'no lua parser' end
    ingest {
        'local function f(s)',
        '  if type(s) == "string" then',
        '    return s:upper()',
        '  end',
        'end',
        'return { f }',
    }
    local r = devirt('f')
    eq(1, r.summary.certified)
    eq('certified', r.sites[1].status)
    eq('string.upper', r.sites[1].target)
end)

test('devirt: an early-exit type guard certifies the fall-through dispatch', function ()
    if not ready('lua') then skip 'no lua parser' end
    ingest {
        'local function f(s)',
        '  if type(s) ~= "string" then return end',
        '  return s:match("%d+")',
        'end',
        'return { f }',
    }
    eq('string.match', devirt('f').sites[1].target)
end)

test('devirt: a truthy-only receiver is NOT a devirt site (type unknown)', function ()
    if not ready('lua') then skip 'no lua parser' end
    ingest {
        'local function f(s)',
        '  if s then return s:upper() end',   -- non-nil says nothing about the method
        'end',
        'return { f }',
    }
    local r = devirt('f')
    eq(0, r.summary.typed)
    eq(1, r.summary.method_calls)
end)

test('devirt: a table-narrowed receiver is a CANDIDATE (blocked on the VM)', function ()
    if not ready('lua') then skip 'no lua parser' end
    ingest {
        'local function f(t)',
        '  if type(t) == "table" then return t:method() end',
        'end',
        'return { f }',
    }
    local r = devirt('f')
    eq(0, r.summary.certified)
    eq(1, r.summary.candidate)
    eq('candidate', r.sites[1].status)
end)

-- ── parameter-nilability (Rung 2, the lua-ls disagreement oracle) ─────────────
-- verdict for param `pn` of fn `name`, plus its conflict flag
local function pnil(name, pn)
    for _, p in ipairs(narrow.param_nilability(store, fn_id(name)).params) do
        if p.name == pn then return p end
    end
end

test('paramnil: an unguarded deref infers a required (non-nil) parameter', function ()
    if not ready('lua') then skip 'no lua parser' end
    ingest {
        'local function f(p) return p.x end',      -- required
        'local function g(a, b) return a + b end',  -- both required (arithmetic)
        'return { f, g }',
    }
    eq('required', pnil('f', 'p').verdict)
    eq('required', pnil('g', 'a').verdict)
    eq('required', pnil('g', 'b').verdict)
end)

test('paramnil: a guarded / short-circuited / reassigned param is not required', function ()
    if not ready('lua') then skip 'no lua parser' end
    ingest {
        'local function f(p) if p then return p.x end end',   -- optional (guarded)
        'local function g(p) return p and p.x end',            -- optional (short-circuit)
        'local function h(p) if p == nil then bad() end return p.x end', -- optional (nil-tested, correlated)
        'local function i(p) p = p or {} return p.x end',      -- unknown (reassigned)
        'return { f, g, h, i }',
    }
    eq('optional', pnil('f', 'p').verdict)
    eq('optional', pnil('g', 'p').verdict)
    eq('optional', pnil('h', 'p').verdict)  -- the correlated-guard soundness case
    eq('unknown', pnil('i', 'p').verdict)
end)

test('paramnil: assert(p) enforces required', function ()
    if not ready('lua') then skip 'no lua parser' end
    ingest { 'local function f(p) assert(p) return p.x end', 'return { f }' }
    eq('required', pnil('f', 'p').verdict)
end)

test('paramnil: DISAGREEMENT — required deref of a param annotated optional (`?`)', function ()
    if not ready('lua') then skip 'no lua parser' end
    ingest {
        '---@param p? table',
        'local function f(p) return p.x end',    -- required vs @optional → conflict
        '---@param q table',
        'local function g(q) return q.x end',    -- required vs @non-nil → agree
        'return { f, g }',
    }
    local pf = pnil('f', 'p')
    eq('required', pf.verdict); eq('optional', pf.annotated); ok(pf.conflict, 'conflict flagged')
    local pg = pnil('g', 'q')
    eq('non-nil', pg.annotated); ok(not pg.conflict, 'agreement is not a conflict')
end)

test('paramnil: a complex `{…}?` annotation is not mis-read (no false conflict)', function ()
    if not ready('lua') then skip 'no lua parser' end
    ingest {
        '---@param opts { a:string }?',
        'local function f(opts) if opts then return opts.a end end',
        'return { f }',
    }
    local p = pnil('f', 'opts')
    eq('optional', p.verdict)
    ok(not p.conflict, 'a complex optional type is either parsed optional or skipped — never a false conflict')
end)

-- ── narrow v2: type-test narrowing (the devirtualization seed) ────────────────
test('narrow: type(x)==\'T\' narrows x to that type; `or` does not', function ()
    if not ready('lua') then skip 'no lua parser' end
    ingest {
        'local function f(a, c)',
        '  if type(a) == "string" then',
        '    use(a)',                       -- L3: a is type:string
        '  end',
        '  if type(a) == "table" or c then',
        '    use(a)',                       -- L6: `or` → not narrowed
        '  end',
        '  if type(a) ~= "number" then return end',
        '  step(a)',                        -- L9: early-exit → a is type:number
        'end', 'return { f }',
    }
    eq('type:string', env_at('f', 3).a)
    eq(nil, env_at('f', 6).a)
    eq('type:number', env_at('f', 9).a)
end)

test('narrow: redundant + dead type-checks; a type implies non-nil', function ()
    if not ready('lua') then skip 'no lua parser' end
    ingest {
        'local function f(x, z)',
        '  if type(x) == "table" then',
        '    if type(x) == "table" then a() end',  -- L3 redundant (always true)
        '    if type(x) == "number" then b() end', -- L4 contradiction (dead)
        '    if x == nil then c() end',             -- L5 dead (type ⟹ non-nil)
        '    if type(z) == "number" then d() end',  -- L6 different var → NOT flagged
        '  end',
        'end', 'return { f }',
    }
    local checks = {}
    for _, c in ipairs(narrow.redundant(store, fn_id('f')).checks) do checks[c.line] = c.always end
    eq(true, checks[3])   -- always-true
    eq(false, checks[4])  -- dead
    eq(false, checks[5])  -- dead (type implies non-nil)
    eq(nil, checks[6])    -- undetermined (different var) → not a check
end)

test('narrow: a shadowed `type` disables type-test narrowing (soundness)', function ()
    if not ready('lua') then skip 'no lua parser' end
    ingest {
        'local function g(x, type)',            -- `type` is a PARAM → not the builtin
        '  if type(x) == "string" then',
        '    use(x)',                            -- must NOT narrow (type is shadowed)
        '  end',
        'end', 'return { g }',
    }
    eq(nil, env_at('g', 3).x)
end)

-- ── RUBY (CART-0300) ────────────────────────────────────────────────────────
-- The vocab was sized by a CENSUS of 6494 real guard conditions before it was
-- written, and the census overturned the obvious design: `x.nil?` is the RAREST
-- form (1.8%), while presence predicates and plain method dispatch dominate. A
-- nil-centred port of the lua vocab would have measured as nearly dead.

local function rb(lines) ingest(lines, 'rb') end

test('narrow ruby: `return unless p` leaves p narrowed AFTER it', function ()
    if not ready('ruby') then skip 'no ruby parser' end
    -- the rails guard-clause idiom, and the reason cfg needed the INVERTED set
    rb {
        'class K',
        '  def f(p)',
        '    return unless p',
        '    use(p)',        -- L4
        '  end',
        'end',
    }
    eq('non-nil', env_at('K#f', 4).p)
end)

test('narrow ruby: present? narrows, blank? narrows its ELSE, nil? inverts', function ()
    if not ready('ruby') then skip 'no ruby parser' end
    rb {
        'class K',
        '  def f(a, b, c)',
        '    if a.present?',
        '      use(a)',      -- L4
        '    end',
        '    if b.blank?',
        '      noop(b)',     -- L7  — blank? holding proves nothing positive
        '    else',
        '      use(b)',      -- L9  — ¬blank? ⇒ present ⇒ truthy
        '    end',
        '    unless c.nil?',
        '      use(c)',      -- L12 — `unless x.nil?` body: NOT nil? ⇒ non-nil
        '    end',
        '  end',
        'end',
    }
    eq('non-nil', env_at('K#f', 4).a)
    eq('non-nil', env_at('K#f', 9).b)
    eq('non-nil', env_at('K#f', 12).c)
    -- L7 stands on `b.blank?` being TRUE, which says b is nil-or-empty: the only
    -- thing we know is that b answered the call, and blank? is a method NilClass
    -- HAS under ActiveSupport, so not even that. No fact.
    eq(nil, env_at('K#f', 7).b)
end)

test('narrow ruby: ★ dispatching ANY method proves the receiver non-nil, BOTH ways', function ()
    if not ready('ruby') then skip 'no ruby parser' end
    -- The rung the census found largest (47-55% of all facts) and the only
    -- polarity-INDEPENDENT one here: `nil.empty?` raises NoMethodError, so if
    -- execution got past the condition at all, x was not nil — in the then AND the
    -- else. Nothing in the lua vocab works like this.
    rb {
        'class K',
        '  def f(x)',
        '    if x.empty?',
        '      a(x)',        -- L4
        '    else',
        '      b(x)',        -- L6
        '    end',
        '  end',
        'end',
    }
    eq('non-nil', env_at('K#f', 4).x)
    eq('non-nil', env_at('K#f', 6).x, 'the ELSE branch too — the call happened either way')
end)

test('narrow ruby: safe navigation and NilClass methods prove NOTHING', function ()
    if not ready('ruby') then skip 'no ruby parser' end
    -- `&.` exists precisely to permit nil, and nil really does answer to_s/class/
    -- nil?/present?, so dispatching one of those is not evidence. Both are the
    -- soundness edge of the rung above: get either wrong and the biggest rung
    -- becomes the biggest source of false facts.
    rb {
        'class K',
        '  def f(x, y)',
        '    if x&.valid?',
        '      use(x)',      -- L4 — must NOT narrow
        '    end',
        '    if y.to_s == "q"',
        '      use(y)',      -- L7 — must NOT narrow: nil.to_s is legal
        '    end',
        '  end',
        'end',
    }
    eq(nil, env_at('K#f', 4).x)
    eq(nil, env_at('K#f', 7).y)
end)

test('narrow ruby: is_a? gives a type, == a discriminant, x.y.z gives NO path', function ()
    if not ready('ruby') then skip 'no ruby parser' end
    rb {
        'class K',
        '  def f(x, y, z)',
        '    if x.is_a?(Numeric)',
        '      use(x)',      -- L4
        '    end',
        '    if y == :draft',
        '      use(y)',      -- L7
        '    end',
        '    if z.owner.active?',
        '      use(z)',      -- L10 — z non-nil (it answered .owner), but NOT z.owner
        '    end',
        '    if z.to_s.empty?',
        '      use(z)',      -- L13 — NO fact: nil answers to_s, so z may be nil
        '    end',
        '  end',
        'end',
    }
    eq('type:Numeric', env_at('K#f', 4).x)
    eq('eq:sym:draft', env_at('K#f', 7).y)
    -- ★ NO FIELD PATHS IN RUBY. In lua `z.owner` is a table read, stable until
    -- written, so lua narrows it under a staling gate. In ruby it is a METHOD
    -- DISPATCH that may answer differently on each call, and nothing syntactic
    -- distinguishes an attr_reader from a computation — so depth-≥1 is refused.
    eq(nil, env_at('K#f', 10)['z.owner'])
    eq('non-nil', env_at('K#f', 10).z, 'but the chain ROOT is still proven non-nil')
    -- and the method judged is the one dispatched ON THE ROOT, not the outermost
    eq(nil, env_at('K#f', 13).z, 'z.to_s.empty? proves nothing: nil answers to_s')
end)

test('narrow ruby: a REASSIGNED variable is not narrowed (the mutated_of gate)', function ()
    if not ready('ruby') then skip 'no ruby parser' end
    -- ★ THE SOUNDNESS PIN. mutated_of matched the single literal
    -- 'assignment_statement' — LUA's node type. Ruby's is `assignment`, so wiring
    -- ruby into EXT_LANG made it return EMPTY for every ruby function: 6168
    -- assignments' worth of staling silently absent on discourse alone, and this
    -- test's narrowing would be reported as if the rebind never happened.
    rb {
        'class K',
        '  def f(p)',
        '    return unless p',
        '    p = fetch()',
        '    use(p)',        -- L5 — the guard is STALE, no fact
        '  end',
        'end',
    }
    eq(nil, env_at('K#f', 5).p)
end)

test('narrow ruby: the OTHER three verbs refuse ruby by name, not by silence', function ()
    if not ready('ruby') then skip 'no ruby parser' end
    -- redundant/devirt/param_nilability still find their SUBJECTS with lua node
    -- types, and landing vocab.ruby was enough on its own to let them past the old
    -- `vocab[lang]` check — after which they would walk a ruby tree, match nothing
    -- and return an empty list, which reads as "nothing to report" rather than
    -- "not wired up". Refusing by name keeps the absence legible.
    rb {
        'class K',
        '  def f(x)',
        '    if x',
        '      use(x)',
        '    end',
        '  end',
        'end',
    }
    local id = fn_id('K#f')
    eq(nil, narrow.narrow(store, id).unsupported, 'the LENS serves ruby')
    eq(true, narrow.redundant(store, id).unsupported)
    eq(true, narrow.devirt(store, id).unsupported)
    eq(true, narrow.param_nilability(store, id).unsupported)
end)

test('narrow: a write reaching the guarded table through ANOTHER name stales the fact — the interim rule (CART-1684)', function ()
    if not ready('lua') then return end
    local lines = {
        'local state = {}',
        'local function clear() state.cur = nil end',
        'local function wipe(t) t.cur = nil end',
        'local function pure(x) return x end',
        'local function use_upvalue()',       -- 4
        '  if state.cur then',
        '    clear()',                        -- a zero-argument call that writes the upvalue
        '    return state.cur.name',          -- 7
        '  end',
        'end',
        'local function use_alias(a, b)',
        '  if a.cur then',
        '    b.cur = nil',                    -- use_alias(s, s): the same table
        '    return a.cur.name',              -- 13
        '  end',
        'end',
        'local function use_field(a, ctx)',
        '  if a.cur then',
        '    wipe(ctx.a)',                    -- ctx.a == a
        '    return a.cur.name',              -- 19
        '  end',
        'end',
        'local function use_pure(a)',
        '  if a.cur then',
        '    pure(1)',                        -- a pure call: harmless
        '    return a.cur.name',              -- 25
        '  end',
        'end',
        'return { use_upvalue, use_alias, use_field, use_pure }' }
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    local fd = assert(io.open(root .. '/m.lua', 'w')); fd:write(table.concat(lines, '\n')); fd:close()
    store.ingest(ts.extract(root))
    local text = table.concat(lines, '\n')
    local function fact(row, var) local env = narrow.facts_at(store, 'm.lua', text, row, 11); return env and env[var] end
    eq(nil, fact(7, 'state.cur'), 'clear() writes state.cur through its upvalue')
    eq(nil, fact(13, 'a.cur'), 'b.cur = nil may write a.cur')
    eq(nil, fact(19, 'a.cur'), 'wipe(ctx.a) may write a.cur')
    ok(fact(25, 'a.cur') ~= nil, 'a pure call keeps the fact')
    vim.fn.delete(root, 'rf')
end)

-- (CART-1960, flowpath FLOW-0144: the WoW client runs a frame's script handler INSIDE some methods — `frame:Show()` fires
-- OnShow — so a fact kept across the call is false when the handler clears it. The ecosystem's `fires` list (verified
-- against the API docs) names those methods; one whose script has a registered handler is never a harmless call.
-- Today the wow profile types no frame, so such a call is `method~` and already a suspect: the profile is stubbed here
-- to type it pure, as a typed one would, and the guard must hold anyway)
test('narrow: a host method that FIRES a registered script handler is never harmless — WoW frame:Show() (CART-1960)', function ()
    if not ready('lua') then return end
    local E = require 'cartograph.effects'
    local function facts(body)
        local root = vim.fn.tempname(); vim.fn.mkdir(root .. '/MyAddon', 'p')
        local fd = assert(io.open(root .. '/MyAddon/MyAddon.toc', 'w')); fd:write('## Interface: 110000\n## Title: A\nm.lua\n'); fd:close()
        local lines = { 'local state = {}', 'local frame = CreateFrame("Frame")', body,
            'local function f()', '  if state.cur then', '    frame:Show()', '    return state.cur.name', '  end', 'end',
            'local function g()', '  if state.cur then', '    frame:GetWidth()', '    return state.cur.name', '  end', 'end',
            'return f, g' }
        fd = assert(io.open(root .. '/MyAddon/m.lua', 'w')); fd:write(table.concat(lines, '\n')); fd:close()
        local d = ts.extract(root); d.root = root
        store.ingest(d)
        local real = E.sig_of
        E.sig_of = function (lang, name, method)
            if name == 'frame:Show' or name == 'frame:GetWidth' then return { pure = true }, 'exact' end
            return real(lang, name, method)
        end
        local text = table.concat(lines, '\n')
        local okf, a, b = pcall(function ()
            local fa = narrow.facts_at(store, 'MyAddon/m.lua', text, 6, 11)
            local fb = narrow.facts_at(store, 'MyAddon/m.lua', text, 12, 11)
            return fa and fa['state.cur'], fb and fb['state.cur']
        end)
        E.sig_of = real
        vim.fn.delete(root, 'rf')
        assert(okf, a)
        return a, b
    end
    local shown, width = facts('frame:SetScript("OnShow", function (self) state.cur = nil end)')
    eq(nil, shown, 'OnShow is registered: Show() may run it — the fact is stale')
    ok(width ~= nil, 'GetWidth fires no script: a typed pure call keeps the fact')
    shown = facts('frame:SetScript("OnEvent", function (self) end)')
    ok(shown ~= nil, 'no OnShow registered: Show() runs no tree code, the typed pure call keeps the fact')
    shown = facts('frame:SetScript(select(1, ...), function (self) state.cur = nil end)')
    eq(nil, shown, 'a script name that is not a literal may be OnShow')
    -- (the declared data: every entry names its method, its scripts and the documentation it rests on)
    for _, f in ipairs(require('cartograph.spec.ecosystem').load('lua-wow').fires) do
        ok(type(f.method) == 'string' and #f.scripts >= 1 and type(f.evidence) == 'string' and f.evidence:find('—', 1, true),
            'a fires entry with its evidence: ' .. vim.inspect(f))
    end
end)
