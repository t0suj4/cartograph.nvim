-- cartograph.flowtype_js — the JAVASCRIPT / TYPESCRIPT walker of cartograph.flowtype (CART-1621): the same inclusion
-- flow, every TYPE ANNOTATION ignored — so the TypeScript checker can score it (tools/experiments/flowtype_oracle/ts).
-- JS is Lua's shape, which is the point: object literals are tables, a dynamic key `o[k]` may reach any field (loads
-- are NOT strict), functions are values. A class is a prototype object holding its methods (`extends` links the
-- prototypes), `new C(…)` allocates an instance of C's prototype and calls C's constructor on it (parameter
-- properties `constructor(private svc)` store `this.svc`); `this` is every function's first parameter (an arrow
-- function's is its enclosing one's), so a call passes its receiver first. Modules: each file's exports are the
-- fields of its module object; an import reads them. Every member call `x.m(…)` is a PROBE.
local tsutil = require 'cartograph.spec.tsutil'

local M = {}

local EMPTY_NODE = { child = function () return nil end, named_child = function () return nil end }
local function kids(n) return tsutil.inext, n or EMPTY_NODE, -1 end
local WRAP = { as_expression = true, satisfies_expression = true, non_null_expression = true, type_assertion = true,
    parenthesized_expression = true, await_expression = true }
local EXTS = { '', '.ts', '.tsx', '.js', '.jsx', '.mjs', '.cjs', '/index.ts', '/index.tsx', '/index.js' }

function M.walker(S, files)
    local new, newobj, addobj, edge, ofp, field, storec, callc, port, fnports =
        S.new, S.newobj, S.addobj, S.edge, S.ofp, S.field, S.storec, S.callc, S.port, S.fnports
    local inset = {}
    -- (CART-2155: the GLOBALS the tree reads, writes and declares at a file's top level — a global it only READS is the
    -- host's or unknown code's: `window`, `globalThis`, `JSON`, CommonJS `require` — seeded EXT once every file is walked)
    local gread, gwrite, gdecl, dynimport = {}, {}, {}, false
    local stops = {} -- { name, port }: a SCRIPT's top-level bindings, linked to gjs:<name> at finish (CART-2178)
    -- (CART-2159: host calls modelled in place of the unknown-code call — { callee, args, res }, made for real at finish
    -- when the tree turns out to bind the global itself)
    local hostcalls = {}
    local gnews = {} -- (`new G(…)` of a global G: { name, constructor port, value port } — routed at finish, CART-2172)
    for _, f in ipairs(files) do inset[f] = true end
    local function norm(p)
        local out = {}
        for seg in p:gmatch('[^/]+') do
            if seg == '..' then out[#out] = nil elseif seg ~= '.' then out[#out + 1] = seg end
        end
        return table.concat(out, '/')
    end
    local function try(base)
        for _, e in ipairs(EXTS) do
            local cand = base:gsub('%.js$', '') .. e
            if inset[cand] then return cand end
            -- (TypeScript's ESM / CommonJS rule: `./x.mjs` names the source x.mts, `./x.cjs` x.cts — CART-2218)
            local mc = base:match('%.([mc])js$')
            if mc and e == '' and inset[base:sub(1, -4) .. mc .. 'ts'] then return base:sub(1, -4) .. mc .. 'ts' end
            if inset[base .. e] then return base .. e end
        end
        return nil
    end
    -- (a bare specifier through the nearest tsconfig.json's `paths`: `"@sinclair/typebox-codegen": ["src/index.ts"]`,
    -- `"@/*": ["src/*"]`, relative to `baseUrl` or else the tsconfig's own directory; `extends` is not followed)
    local tsconf = {}
    -- (the graph's own text — its transport, its roots — when the solver carries the graph: CART-2279)
    local read = (S.data or type(S.root) == 'string') and require('cartograph.source').text_reader(S.data or S.root)
    local function tsconfig_of(dir)
        local c = tsconf[dir]
        if c == nil then
            c = false
            local raw = read and read((dir ~= '' and dir .. '/' or '') .. 'tsconfig.json')
            if raw then
                local ok, j = pcall(vim.json.decode, raw)
                if not ok then -- (JSONC: comments, trailing commas — stripped only when plain JSON fails: `"@/*"` is a key)
                    raw = raw:gsub('/%*.-%*/', ''):gsub('\n%s*//[^\n]*', '\n'):gsub(',(%s*[}%]])', '%1')
                    ok, j = pcall(vim.json.decode, raw)
                end
                local co = ok and type(j) == 'table' and type(j.compilerOptions) == 'table' and j.compilerOptions
                if co and type(co.paths) == 'table' then
                    local bu = type(co.baseUrl) == 'string' and co.baseUrl or '.'
                    c = { base = norm((dir ~= '' and dir .. '/' or '') .. bu), paths = co.paths }
                end
            elseif dir ~= '' then
                c = tsconfig_of(dir:match('^(.*)/[^/]+$') or '')
            end
            tsconf[dir] = c
        end
        return c
    end
    -- (the PACKAGES the tree holds — every package.json in a directory above a walked file, by its `name`: a pnpm / yarn
    -- workspace's `@ark/util` is the tree's own code, not unknown code (CART-2155). A name two package.json files claim
    -- is held but resolves nowhere.)
    local pkgs
    local function pkgmap()
        if not pkgs then
            pkgs = {}
            local seen = {}
            for _, f in ipairs(files) do
                local d = f:match('^(.*)/[^/]+$')
                while d and not seen[d] do
                    seen[d] = true
                    local raw = read and read(d .. '/package.json')
                    if raw then
                        local ok, j = pcall(vim.json.decode, raw)
                        if ok and type(j) == 'table' and type(j.name) == 'string' then
                            pkgs[j.name] = pkgs[j.name] == nil and { dir = d, json = j } or false
                        end
                    end
                    d = d:match('^(.*)/[^/]+$')
                end
            end
        end
        return pkgs
    end
    local function pkgname(spec) return spec:match('^(@[^/]+/[^/]+)') or spec:match('^([^/]+)') end
    local function treepkg(spec)
        local name = pkgname(spec)
        return name and pkgmap()[name] ~= nil or false
    end
    -- (a bare import of a package the tree holds, the way node resolves it from the package's own package.json
    -- (CART-2156): with `exports`, only the subpath it maps — an exact key, else a one-`*` pattern — to the one file the
    -- tree holds among its condition targets (`"ark-ts": "./index.ts"` beside a build output `"default": "./out/…js"`
    -- the tree does not hold; two held files that differ answer nothing); without it, `main` / `module` or the
    -- package's index for ".", the path under the package for a subpath)
    local function workspace(spec)
        local name = pkgname(spec)
        local pk = name and pkgmap()[name]
        if not pk then return nil end
        local sub = '.' .. spec:sub(#name + 1)
        local ex = pk.json.exports
        local function held(rel) return try(norm(pk.dir .. '/' .. rel)) end
        if ex == nil then
            if sub == '.' then
                for _, k in ipairs({ 'main', 'module' }) do
                    local hit = type(pk.json[k]) == 'string' and held(pk.json[k])
                    if hit then return hit end
                end
                return held('index')
            end
            return held(sub)
        end
        if type(ex) == 'string' or vim.islist(ex) then ex = { ['.'] = ex }
        elseif type(ex) == 'table' then -- (a conditions object at the top is the "." entry: no key starts with '.')
            local keyed = false
            for k in pairs(ex) do if type(k) == 'string' and k:sub(1, 1) == '.' then keyed = true end end
            if not keyed then ex = { ['.'] = ex } end
        else return nil end
        local val, star = ex[sub], nil
        if val == nil then
            for pat, v in require('cartograph.flowtype').sorted(ex) do
                local pre, post = pat:match('^(.-)%*(.*)$')
                if pre and #sub >= #pre + #post and sub:sub(1, #pre) == pre and sub:sub(#sub - #post + 1) == post then
                    local s = sub:sub(#pre + 1, #sub - #post)
                    if val == nil or #pre > #star.pre then val, star = v, { pre = pre, s = s } end
                end
            end
        end
        local hit, many = nil, false
        local function leaf(v)
            if type(v) == 'string' then
                local h = held(star and v:gsub('%*', (star.s:gsub('%%', '%%%%'))) or v)
                if h and hit and h ~= hit then many = true end
                hit = hit or h
            elseif type(v) == 'table' then
                for _, x in pairs(v) do leaf(x) end
            end
        end
        leaf(val)
        return not many and hit or nil
    end
    local function resolve(from, spec)
        local dir = from:match('^(.*)/[^/]+$') or ''
        if not spec:match('^%.') then
            local c = tsconfig_of(dir)
            if c then
                for pat, outs in require('cartograph.flowtype').sorted(c.paths) do
                    local pre, post = pat:match('^(.-)%*(.*)$')
                    local star
                    if pre then
                        if #spec >= #pre + #post and spec:sub(1, #pre) == pre and spec:sub(#spec - #post + 1) == post then
                            star = spec:sub(#pre + 1, #spec - #post)
                        end
                    elseif pat == spec then star = '' end
                    if star and type(outs) == 'table' then
                        for _, o in ipairs(outs) do
                            local hit = type(o) == 'string' and try(norm(c.base .. '/' .. o:gsub('%*', (star:gsub('%%', '%%%%')), 1)))
                            if hit then return hit end
                        end
                    end
                end
            end
            return workspace(spec)
        end
        return try(norm((dir ~= '' and (dir .. '/') or '') .. spec))
    end
    local modobj = {}
    local stars = {} -- { module object, source module object }: `export * from './x'`, linked once every file is walked
    local function module_of(file)
        local o = modobj[file]
        if not o then
            o = newobj('module:' .. file); modobj[file] = o; addobj(port('mod:' .. file), o)
            -- (an EXPORT ROOT of the open seeding, as a Lua module's value is: outside code may call what it exports — its
            -- parameters may hold anything. A tree file only: a resolved import of a file not walked has no exports here)
            if inset[file] and S.modports then S.modports[#S.modports + 1] = port('mod:' .. file) end
        end
        return o
    end
    local function walk(file, src)
        local lang = file:match('%.tsx$') and 'tsx' or ((file:match('%.tsx?$') or file:match('%.[mc]ts$')) and 'typescript' or 'javascript')
        local okp, parser = pcall(vim.treesitter.get_string_parser, src, lang)
        if not okp then return end
        local tree = parser:parse()[1]:root()
        local fnmap = S.fn_at[file] or {}
        local function txt(n) local _, _, s, _, _, e = n:range(true); return src:sub(s + 1, e) end
        -- ★ instanceof MAY NOT BE THE PROTOTYPE WALK (CART-1914): `C[Symbol.hasInstance]` is an arbitrary predicate, and a
        -- Proxy's getPrototypeOf trap returns any chain. Two slots are modelled exactly: a class's STATIC member named
        -- `[… .hasInstance]` marks that class's prototype (S.gfhi — a guard on it or a subclass knows nothing), and
        -- `new Proxy(…)` marks its object (S.gfany — it passes every guard). Any OTHER mention — `Symbol["hasInstance"]`,
        -- an assignment or defineProperty, `Proxy.revocable`, an alias of Proxy — widens every guard of the solve
        -- (S.gfwide), as does a query that does not parse. From the tree, never the text; a shadowed name counts too
        local function hislot(nm) -- (a class member's name node: `[x.hasInstance]`, the member static)
            if not nm or nm:type() ~= 'computed_property_name' then return false end
            local e = nm:named_child(0)
            local pr = e and e:type() == 'member_expression' and e:field('property')[1]
            return pr and txt(pr) == 'hasInstance' or false
        end
        local function isstatic_m(m) for _, c in kids(m) do if not c:named() and txt(c) == 'static' then return true end end return false end
        if S.gfwide then
            local okq, q = pcall(vim.treesitter.query.parse, lang,
                '((property_identifier) @p (#eq? @p "hasInstance")) ((string_fragment) @s (#eq? @s "hasInstance")) ((identifier) @i (#eq? @i "Proxy"))')
            if not okq then S.gfwide() else
                for id, nd in q:iter_captures(tree, src) do
                    local nm, par = q.captures[id], nd:parent()
                    local modelled
                    if nm == 'p' then
                        local cp = par and par:parent()
                        local m = cp and cp:parent()
                        modelled = cp and m and (m:type() == 'method_definition' or m:type() == 'public_field_definition')
                            and m:field('name')[1] and m:field('name')[1]:id() == cp:id()
                    elseif nm == 'i' then
                        modelled = par and par:type() == 'new_expression' and par:field('constructor')[1]
                            and par:field('constructor')[1]:id() == nd:id()
                    end
                    if not modelled then S.gfwide(); break end
                end
            end
        end
        local mod = module_of(file)
        -- (where `export` writes: the module object, or a NAMESPACE's while its body is walked)
        local exportto = { mod }
        local function export(name, v) edge(v, ofp(exportto[#exportto], name)) end
        local scopes = { {} }
        -- ★ A SCRIPT'S TOP LEVEL IS THE GLOBAL SCOPE (CART-2178): `function Maker(){}` in a.js is the `Maker` b.js reads.
        -- Each top-level binding is linked to gjs:<name> at finish — only when the file is a SCRIPT: no
        -- import / export statement and no free read of CommonJS's `require` / `module` / `exports` (a CommonJS file's
        -- top level is its wrapper function's, so its names are its own). An .mjs / .mts file is an ES module and a .cjs /
        -- .cts file CommonJS, whatever they contain (CART-2215, CART-2218)
        local tops, ownscope = {}, file:match('%.[mc][jt]s$') ~= nil
        for _, c in kids(tree) do
            local ct = c:type()
            if ct == 'import_statement' or ct == 'export_statement' then ownscope = true; break end
        end
        local function lookup(name, w)
            for i = #scopes, 1, -1 do local p = scopes[i][name]; if p then return p end end
            if w then gwrite[name] = true else gread[name] = true end
            if name == 'require' or name == 'module' or name == 'exports' then ownscope = true end
            return port('gjs:' .. name) -- (JS's globals, never Lua's: a tree may hold both)
        end
        -- ★ HOISTING (CART-2217): a statement list's function / class / let / const / var names are bound BEFORE its
        -- statements run — an earlier function's body may call one declared below it. Each is pre-bound to a placeholder
        -- port; the declaration then flows into that port instead of binding a new one. Without it the earlier read fell
        -- through to gjs:<name> and answered a confident none. (Not namespaces: namespace() reads an existing binding as
        -- the namespace object. Not a destructuring pattern: its names bind as they are reached, as before)
        local hoisted = {} -- placeholder port -> true while its declaration has not been reached
        local function hoist(list)
            local sc = scopes[#scopes]
            for _, d in kids(list) do
                if d:type() == 'export_statement' then d = d:field('declaration')[1] or d end
                local t = d:type()
                local names = {}
                if t == 'function_declaration' or t == 'generator_function_declaration' or t == 'class_declaration'
                    or t == 'abstract_class_declaration' then
                    local nm = d:field('name')[1]
                    if nm then names[1] = txt(nm) end
                elseif t == 'lexical_declaration' or t == 'variable_declaration' then
                    for _, v in kids(d) do
                        local nm = v:type() == 'variable_declarator' and v:field('name')[1]
                        if nm and nm:type() == 'identifier' then names[#names + 1] = txt(nm) end
                    end
                end
                for _, nm in ipairs(names) do
                    if not sc[nm] then local h = new(); hoisted[h] = true; sc[nm] = h end
                end
            end
        end
        local function declare(name, p)
            local h = scopes[#scopes][name]
            -- (the hoisted binding: the declaration binds no new port, CART-2217. A caller with its own value p — an import,
            -- a namespace, a narrowed guard — never names a hoisted declaration today, and keeps binding p if one ever does)
            if h and hoisted[h] and not p then
                hoisted[h] = nil
                if #scopes == 1 then tops[#tops + 1] = { name, h } end
                return h
            end
            local q = p or new()
            if #scopes == 1 then tops[#tops + 1] = { name, q } end -- (a top-level binding: global if the file is a script)
            scopes[#scopes][name] = q; return q
        end
        local fnstack = {} -- { fp, this port }
        local guard_of -- (cond) -> name, prototype port | nil: an `x instanceof C` condition
        local guards = {} -- { name, the guarding class's `prototype` port }: active `instanceof` narrowings
        local expr, stmt, namespace
        guard_of = function (cond)
            local inner = cond
            while inner and inner:type() == 'parenthesized_expression' do inner = inner:named_child(0) end
            if inner and inner:type() == 'binary_expression' then
                local op = inner:field('operator')[1]
                local l, r = inner:field('left')[1], inner:field('right')[1]
                if op and txt(op) == 'instanceof' and l and l:type() == 'identifier' and r then
                    return txt(l), field(expr(r), 'prototype')
                end
            end
            return nil
        end
        local function fnid(n)
            local l, c = n:start()
            return fnmap[l .. ':' .. c] or ('ts:' .. file .. ':' .. l .. ':' .. c)
        end
        -- a destructuring pattern bound to the value port v
        local function bind(pat, v, decl)
            if not pat then return end
            local t = pat:type()
            if t == 'identifier' or t == 'shorthand_property_identifier_pattern' then
                local nm = txt(pat)
                local target = decl and declare(nm) or lookup(nm, true)
                edge(v, target)
            elseif t == 'object_pattern' then
                for _, c in kids(pat) do
                    local ct = c:type()
                    if ct == 'shorthand_property_identifier_pattern' then bind(c, field(v, txt(c)), decl)
                    elseif ct == 'pair_pattern' then
                        local k, val = c:field('key')[1], c:field('value')[1]
                        bind(val, field(v, k and txt(k) or '[]'), decl)
                    elseif ct == 'object_assignment_pattern' then
                        local l = c:field('left')[1]
                        bind(l, field(v, l and txt(l) or '[]'), decl)
                    elseif ct == 'rest_pattern' then bind(c:named_child(0), v, decl) end
                end
            elseif t == 'array_pattern' then
                for _, c in kids(pat) do if c:named() then bind(c, field(v, '[]'), decl) end end
            elseif t == 'assignment_pattern' then
                bind(pat:field('left')[1], v, decl)
                local r = pat:field('right')[1]
                if r then bind(pat:field('left')[1], expr(r), decl) end
            elseif t == 'rest_pattern' then bind(pat:named_child(0), v, decl)
            elseif t == 'required_parameter' or t == 'optional_parameter' then
                bind(pat:field('pattern')[1], v, decl)
            end
        end
        local function func(n, own_this, ctor_props, ctorfn)
            local id = fnid(n)
            local p = new()
            local o = newobj(id)
            addobj(p, o)
            local fp = { params = {}, ret = port('r:' .. id) }
            for k = 1, 16 do fp.params[k] = port('a:' .. id .. ':' .. k) end
            fnports[o] = fp
            -- ★ A PLAIN FUNCTION IS A CONSTRUCTOR (CART-2177): a `function` declaration or expression — not an arrow, a
            -- method, a generator or an async function — has a default `prototype` object whose `constructor` is the
            -- function, and `new F(…)` runs F itself with `this` = the instance (its `()ctor`, as a class's constructor).
            -- Neither existed: `F.prototype.m = …` stored into nothing and `this.v = …` in F reached no instance, so a
            -- function-style class answered `none`. A replaced prototype (`F.prototype = {…}`) is stored beside the
            -- default one: both are read, as the store's union reads any write
            if ctorfn then
                local async = false
                for _, c in kids(n) do if not c:named() and c:type() == 'async' then async = true; break end end
                if not async then
                    local pr = new()
                    local po = newobj('fproto:' .. id)
                    addobj(pr, po)
                    edge(pr, ofp(o, 'prototype'))
                    edge(p, ofp(po, 'constructor'))
                    edge(p, ofp(o, '()ctor'))
                end
            end
            -- (what `new` of it evaluates to beside the instance: its RETURNS — JS's rule, an object returned replaces the
            -- instance. A field of the function's own object, read at the new site; an arrow is no constructor, CART-2172)
            if own_this then edge(fp.ret, ofp(o, '()cret')) end
            scopes[#scopes + 1] = {}
            -- (THIS: parameter 1 of every function; an arrow function sees its enclosing one's)
            local this = own_this and fp.params[1] or (fnstack[#fnstack] and fnstack[#fnstack].this) or new()
            local i = 1
            local ps = n:field('parameters')[1] or n:field('parameter')[1]
            if ps and ps:type() == 'identifier' then
                i = 2; bind(ps, fp.params[2], true)
            else
                for _, x in kids(ps) do
                    if x:named() and x:type() ~= 'comment' then
                        i = i + 1
                        fp.params[i] = fp.params[i] or port('a:' .. id .. ':' .. i) -- (past 16: arktype's tests)
                        bind(x, fp.params[i], true)
                        -- (a constructor PARAMETER PROPERTY `private svc: Svc` is `this.svc = svc`)
                        if ctor_props and (x:type() == 'required_parameter' or x:type() == 'optional_parameter') then
                            local mod0 = x:named_child(0)
                            local pat = x:field('pattern')[1]
                            if mod0 and (mod0:type() == 'accessibility_modifier' or txt(mod0) == 'readonly') and pat
                                and pat:type() == 'identifier' then
                                storec(this, txt(pat), fp.params[i])
                            end
                        end
                    end
                end
            end
            fnstack[#fnstack + 1] = { fp = fp, this = this }
            local body = n:field('body')[1]
            if body then
                if body:type() == 'statement_block' then hoist(body); for _, s in kids(body) do if s:named() then stmt(s) end end
                else edge(expr(body), fp.ret) end -- (an arrow function's expression body is its value)
            end
            fnstack[#fnstack] = nil
            scopes[#scopes] = nil
            return p, o
        end
        -- a class: its PROTOTYPE object (methods), the class value (statics, `prototype`, the constructor)
        local function class(n)
            local cv = new()
            local co = newobj('class:' .. fnid(n))
            addobj(cv, co)
            local pr = new()
            local po = newobj('proto:' .. fnid(n))
            addobj(pr, po)
            edge(pr, ofp(co, 'prototype'))
            local selfo = newobj('self:' .. fnid(n)) -- (the instance a method's `this` stands for)
            local sp = new()
            addobj(sp, selfo)
            S.proto(sp, pr)
            for _, h in kids(n) do
                if h:type() == 'class_heritage' then
                    for _, ec in kids(h) do
                        if ec:type() == 'extends_clause' then
                            local base = ec:field('value')[1]
                            if base then
                                local bp = expr(base)
                                S.proto(pr, field(bp, 'prototype')) -- (instances read the base's methods)
                                S.proto(cv, bp) -- (statics too)
                            end
                        end
                    end
                end
            end
            local body = n:field('body')[1]
            for _, m in kids(body) do
                local mt = m:type()
                if (mt == 'method_definition' or mt == 'public_field_definition') and S.gfhi and isstatic_m(m) and hislot(m:field('name')[1]) then
                    S.gfhi(po) -- (a static hasInstance: instanceof this class, or a subclass, runs it)
                end
                if mt == 'method_definition' then
                    local nm = m:field('name')[1]
                    local isstatic = false
                    for _, c in kids(m) do if not c:named() and txt(c) == 'static' then isstatic = true end end
                    local name = nm and txt(nm)
                    -- ★ A GETTER IS READ, NOT CALLED (CART-2168): `get throws() { … }` makes `x.throws` the getter's RETURN
                    -- value. As a method it was the function object, so `attest(x).throws.snap()` looked for snap on a
                    -- function and answered none~ (294 sites on arktype). Its `this` is an instance, as a method's below
                    local getter = false
                    for _, c in kids(m) do if not c:named() and txt(c) == 'get' then getter = true end end
                    local fpv, fo = func(m, true, name == 'constructor')
                    local fp = fnports[fo]
                    if name == 'constructor' then
                        edge(fpv, ofp(co, '()ctor'))
                        if fp then edge(fp.ret, ofp(co, '()cret')) end -- (a class's `new` value: its constructor's returns, CART-2172)
                    elseif name and getter and fp then edge(fp.ret, ofp(isstatic and co or po, name))
                    elseif name then edge(fpv, ofp(isstatic and co or po, name)) end
                    -- (THIS inside C's method: an instance of C — the checker's static view; a subclass instance that
                    -- flows in adds its overrides. A static method's `this` is the class itself)
                    if fp then
                        if isstatic then addobj(fp.params[1], co) else addobj(fp.params[1], selfo) end
                    end
                elseif mt == 'public_field_definition' then
                    local nm, v = m:field('name')[1], m:field('value')[1]
                    local isstatic = false
                    for _, c in kids(m) do if not c:named() and txt(c) == 'static' then isstatic = true end end
                    -- (an instance field initializer runs per instance: through the prototype it reads like one; a
                    -- STATIC field is the class's own — `CodeActionKind.Source`)
                    if nm and v then
                        local fstack = { fp = { params = {}, ret = new() }, this = isstatic and cv or pr }
                        fnstack[#fnstack + 1] = fstack
                        edge(expr(v), ofp(isstatic and co or po, txt(nm)))
                        fnstack[#fnstack] = nil
                    end
                end
            end
            return cv
        end
        local function args_of(n)
            local out = {}
            for _, a in kids(n:field('arguments')[1]) do
                if a:named() and a:type() ~= 'comment' then
                    out[#out + 1] = a:type() == 'spread_element' and field(expr(a:named_child(0)), '[]') or expr(a)
                end
            end
            return out
        end
        local function callv(n)
            local f = n:field('function')[1]
            local res = new()
            -- (tree-sitter-typescript parses `await c.m<T>(…)` as `(await c.m)<T>(…)`: the await is the call's, not
            -- the callee's — found by OCCLUDING the types, which made the call parse right and appear)
            while f and f:type() == 'await_expression' and n:field('type_arguments')[1] do f = f:named_child(0) end
            if not f then return res end
            local ft = f:type()
            if ft == 'import' then dynimport = true; return port('mod:?') end
            local aps
            if ft == 'member_expression' then
                local obj, prop = f:field('object')[1], f:field('property')[1]
                local recv = expr(obj)
                local m = prop and txt(prop) or '[]'
                local callee = field(recv, m)
                -- ★ THE HOST'S OBJECT BUILDERS (CART-2159). `Object.assign(t, …s)` returns t with every s's fields copied in;
                -- `Object.setPrototypeOf(o, p)` returns o, its prototype p. As calls of unknown code they returned EXT, so
                -- a class whose constructor returns one — arktype's Callable: `return Object.assign(Object.setPrototypeOf(
                -- fn.bind(…), this.constructor.prototype), attach)` — made every subclass instance unknown. Modelled where
                -- `Object` is the host's: no scope binds it here, and (decided at finish) the tree neither writes nor
                -- declares it anywhere; else the real call is made instead
                if obj:type() == 'identifier' and txt(obj) == 'Object' and (m == 'assign' or m == 'setPrototypeOf') then
                    local bound = false
                    for i = #scopes, 1, -1 do if scopes[i].Object then bound = true; break end end
                    if not bound then
                        local as = args_of(n)
                        local fa = { recv }
                        for _, x in ipairs(as) do fa[#fa + 1] = x end
                        -- (decided at finish, when the walk knows whether the tree writes or declares `Object` anywhere)
                        hostcalls[#hostcalls + 1] = { callee, fa, res, m, as }
                        -- (the call is still a probe: `Object.assign` is a member call on a host value)
                        local l0, c0 = obj:start()
                        S.probes[#S.probes + 1] = { file = file, line = l0, col = c0, member = m, recv = recv, dynkeys = true }
                        return res
                    end
                end
                -- (`f.bind(t, …)` — Function.prototype.bind: the result is f itself, called with `this` = t and the bound
                -- arguments first. Beside the call: a tree's own `bind` method (`$(el).bind('click', h)`) is called as
                -- before. f is CALLED here with t, so t reaches f's `this` — what the bound call does when it runs)
                local isbind = m == 'bind'
                local l, c = obj:start()
                -- (inside `if (x instanceof C)` the receiver x is a C: the guard filters the verdict)
                local guard
                if obj:type() == 'identifier' then
                    local nm = txt(obj)
                    for gi = #guards, 1, -1 do if guards[gi][1] == nm then guard = guards[gi][2]; break end end
                end
                S.probes[#S.probes + 1] = { file = file, line = l, col = c, member = m, recv = recv, guard = guard, dynkeys = true }
                aps = args_of(n)
                if isbind then
                    edge(recv, res)
                    local ba = {}
                    for i = 1, #aps do ba[i] = aps[i] end
                    if #ba == 0 then ba[1] = new() end
                    callc(recv, ba, new())
                end
                table.insert(aps, 1, recv)
                callc(callee, aps, res)
                return res
            end
            if ft == 'super' then
                local top = fnstack[#fnstack]
                aps = args_of(n)
                table.insert(aps, 1, top and top.this or new())
                return res
            end
            local callee = expr(f)
            aps = args_of(n)
            table.insert(aps, 1, new()) -- (no receiver: `this` undefined)
            callc(callee, aps, res)
            return res
        end
        expr = function (n)
            local t = n:type()
            if WRAP[t] then
                for _, c in kids(n) do if c:named() and not c:type():find('type', 1, true) then return expr(c) end end
                return new()
            end
            if t == 'identifier' or t == 'shorthand_property_identifier' then return lookup(txt(n)) end
            if t == 'this' then local top = fnstack[#fnstack]; return top and top.this or new() end
            if t == 'member_expression' then
                local obj, prop = n:field('object')[1], n:field('property')[1]
                return field(expr(obj), prop and txt(prop) or '[]')
            end
            if t == 'subscript_expression' then
                local obj, idx = n:field('object')[1], n:field('index')[1]
                local key = '[]'
                if idx and idx:type() == 'string' then
                    local fr = idx:named_child(0)
                    key = fr and txt(fr) or '[]'
                elseif idx then expr(idx) end
                return field(expr(obj), key)
            end
            if t == 'call_expression' then return callv(n) end
            if t == 'new_expression' then
                local ctor = n:field('constructor')[1]
                local cv = ctor and expr(ctor) or new()
                local ip = new()
                local o = newobj('new:' .. file .. ':' .. (n:start()))
                addobj(ip, o)
                if S.gfany and ctor and ctor:type() == 'identifier' and txt(ctor) == 'Proxy' then S.gfany(o) end
                S.proto(ip, field(cv, 'prototype'))
                local aps = n:field('arguments')[1] and args_of(n) or {}
                table.insert(aps, 1, ip)
                callc(field(cv, '()ctor'), aps, new())
                -- ★ THE VALUE OF `new C(…)` (CART-2172): the instance, and whatever C's code RETURNS (an object it returns
                -- replaces the instance — mootools' `new Class({…})` is the class function its constructor builds). Read
                -- from the TREE function's own `()cret` field, never the call's result: an unknown constructor's result
                -- (`new Proxy(…)` through arktype's saturated global) had saturated the value and tainted 2,053 exact
                -- answers. The instance keeps its own port — `this` and the prototype link. A global the tree only READS
                -- (a host constructor) is no tree function: its read waits for finish, where gdecl / gwrite decide
                local p = new()
                edge(ip, p)
                local gname = ctor and ctor:type() == 'identifier' and txt(ctor)
                if gname then for i = #scopes, 1, -1 do if scopes[i][gname] then gname = nil; break end end end
                if gname then gnews[#gnews + 1] = { gname, cv, p } else edge(field(cv, '()cret'), p) end
                return p
            end
            if t == 'arrow_function' then return (func(n, false)) end
            if t == 'function_expression' or t == 'function' or t == 'generator_function' then return (func(n, true, nil, t ~= 'generator_function')) end
            if t == 'class' then return class(n) end
            if t == 'internal_module' then return (namespace(n)) end
            if t == 'string' then local p = new(); addobj(p, S.STR); return p end
            if t == 'template_string' then -- (its `${…}` substitutions are expressions: calls, probes)
                for _, c in kids(n) do
                    if c:type() == 'template_substitution' then
                        for _, x in kids(c) do if x:named() then expr(x) end end
                    end
                end
                local p = new(); addobj(p, S.STR); return p
            end
            if t == 'object' then
                local p = new()
                local o = newobj('obj:' .. file .. ':' .. (n:start()))
                addobj(p, o)
                for _, c in kids(n) do
                    local ct = c:type()
                    if ct == 'pair' then
                        local k, v = c:field('key')[1], c:field('value')[1]
                        local key = '[]'
                        if k and (k:type() == 'property_identifier' or k:type() == 'number') then key = txt(k)
                        elseif k and k:type() == 'string' then local fr = k:named_child(0); key = fr and txt(fr) or '' end
                        if v then edge(expr(v), ofp(o, key)) end
                    elseif ct == 'method_definition' then
                        local nm = c:field('name')[1]
                        if nm then edge((func(c, true)), ofp(o, txt(nm))) end
                    elseif ct == 'shorthand_property_identifier' then edge(lookup(txt(c)), ofp(o, txt(c)))
                    elseif ct == 'spread_element' then
                        -- ★ A SPREAD COPIES THE SOURCE'S OWN FIELDS (CART-2167). Through the dynamic key alone it carried no
                        -- NAMED field: `const o = { ...src }; o.m()` answered a confident none where src has m. The source is a
                        -- PROTOTYPE of the literal now, so a named load finds its fields through the chain (an over-
                        -- approximation: a later write to src is seen too, and its prototype's fields). A probe unions an
                        -- object's own field with its prototypes', so a key the literal wrote before the spread (which src
                        -- overrides at run time) answers both. No copy through the dynamic key: the chain reaches src's
                        -- own computed-key fields too, and a `[]` load of src pulls every NAMED field, which made each
                        -- spread literal hold "functions under an unnamed key" — every member call on it unknown
                        S.proto(p, expr(c:named_child(0)))
                    end
                end
                return p
            end
            if t == 'array' then
                local p = new()
                local o = newobj('arr:' .. file .. ':' .. (n:start()))
                addobj(p, o)
                for _, c in kids(n) do if c:named() then edge(expr(c), ofp(o, '[]')) end end
                return p
            end
            if t == 'assignment_expression' then
                local l, r = n:field('left')[1], n:field('right')[1]
                local v = r and expr(r) or new()
                if l then
                    local lt = l:type()
                    if lt == 'member_expression' then
                        local obj, prop = l:field('object')[1], l:field('property')[1]
                        storec(expr(obj), prop and txt(prop) or '[]', v)
                    elseif lt == 'subscript_expression' then
                        local obj, idx = l:field('object')[1], l:field('index')[1]
                        local key = '[]'
                        if idx and idx:type() == 'string' then local fr = idx:named_child(0); key = fr and txt(fr) or '[]' end
                        local op = expr(obj)
                        storec(op, key, v)
                        if idx then storec(op, '{k}', expr(idx)) end
                    else bind(l, v, false) end
                end
                return v
            end
            if t == 'binary_expression' then
                local op = n:field('operator')[1]
                local a, b = n:field('left')[1], n:field('right')[1]
                local ap, bp = a and expr(a), b and expr(b)
                local o = op and txt(op)
                if o == '||' or o == '&&' or o == '??' then local r = new(); if ap then edge(ap, r) end; if bp then edge(bp, r) end; return r end
                return new()
            end
            if t == 'ternary_expression' then
                local c, a, b = n:field('condition')[1], n:field('consequence')[1], n:field('alternative')[1]
                if c then expr(c) end
                local r = new()
                -- (`x instanceof C ? x.m() : …`: the consequence sees x as a C)
                local gname, gproto = guard_of(c)
                if gname then
                    local narrowed = new()
                    S.gfilter(lookup(gname), narrowed, gproto)
                    scopes[#scopes + 1] = {}
                    declare(gname, narrowed)
                    guards[#guards + 1] = { gname, gproto }
                end
                if a then edge(expr(a), r) end
                if gname then guards[#guards] = nil; scopes[#scopes] = nil end
                if b then edge(expr(b), r) end
                return r
            end
            for _, c in kids(n) do
                if c:named() and not c:type():find('type', 1, true) then
                    if c:type() == 'statement_block' then stmt(c) else expr(c) end
                end
            end
            return new()
        end
        local function decls(n, exported)
            for _, d in kids(n) do
                if d:type() == 'variable_declarator' then
                    local nm, v = d:field('name')[1], d:field('value')[1]
                    local vp = v and expr(v) or new()
                    bind(nm, vp, true)
                    if exported and nm and nm:type() == 'identifier' then export(txt(nm), lookup(txt(nm))) end
                end
            end
        end
        -- a TS NAMESPACE `namespace X { export function f() … }`: an object whose exports are its fields (merged with
        -- an earlier X in scope — declaration merging); typebox-codegen's `Character.IsNumeric(…)`
        namespace = function (d)
            local nm = d:field('name')[1]
            local name = nm and nm:type() == 'identifier' and txt(nm)
            local p = name and scopes[#scopes][name]
            if not p then
                p = new()
                addobj(p, newobj('ns:' .. file .. ':' .. (d:start())))
                if name then declare(name, p) end
            end
            local o
            for x in S.each(p) do o = x end
            local body = d:field('body')[1]
            if body and o then
                exportto[#exportto + 1] = o
                stmt(body)
                exportto[#exportto] = nil
            end
            return p, name
        end
        local function declaration(d, exported)
            local t = d:type()
            if t == 'internal_module' or t == 'module' then
                local p, name = namespace(d)
                if exported and name then export(name, p) end
                return true
            end
            if t == 'function_declaration' or t == 'generator_function_declaration' then
                local nm = d:field('name')[1]
                local target = nm and declare(txt(nm))
                local p = func(d, true, nil, t == 'function_declaration')
                if target then edge(p, target) end
                if exported and nm then export(txt(nm), target) end
            elseif t == 'class_declaration' or t == 'abstract_class_declaration' then
                local nm = d:field('name')[1]
                local target = nm and declare(txt(nm))
                local cv = class(d)
                if target then edge(cv, target) end
                if exported and nm then export(txt(nm), target) end
            elseif t == 'lexical_declaration' or t == 'variable_declaration' then decls(d, exported)
            else return false end
            return true
        end
        stmt = function (n)
            local t = n:type()
            if declaration(n, false) then return end
            if t == 'import_statement' then
                local srcn = n:field('source')[1]
                local fr = srcn and srcn:named_child(0)
                local target = fr and resolve(file, txt(fr))
                -- (a module the tree does not hold — a package, a host module — is unknown code: CART-2155)
                local mp = target and port('mod:' .. target) or new()
                if not target and S.EXT and fr and not txt(fr):match('^%.') and not treepkg(txt(fr)) then addobj(mp, S.EXT) end
                for _, c in kids(n) do
                    if c:type() == 'import_clause' then
                        for _, x in kids(c) do
                            local xt = x:type()
                            if xt == 'identifier' then declare(txt(x), field(mp, 'default'))
                            elseif xt == 'namespace_import' then
                                local id = x:named_child(0)
                                if id then declare(txt(id), mp) end
                            elseif xt == 'named_imports' then
                                for _, sp in kids(x) do
                                    if sp:type() == 'import_specifier' then
                                        local nm, al = sp:field('name')[1], sp:field('alias')[1]
                                        if nm then declare(txt(al or nm), field(mp, txt(nm))) end
                                    end
                                end
                            end
                        end
                    end
                end
            elseif t == 'export_statement' then
                local d = n:field('declaration')[1]
                local v = n:field('value')[1]
                local srcn = n:field('source')[1]
                local fr = srcn and srcn:named_child(0)
                local target = fr and resolve(file, txt(fr))
                if srcn then
                    -- (a RE-EXPORT: `export * from`, `export * as ns from`, `export { a as b } from`)
                    if not target then return end
                    local smod = module_of(target)
                    local any = false
                    for _, c in kids(n) do
                        local ct = c:type()
                        if ct == 'namespace_export' then
                            any = true
                            local id = c:named_child(0)
                            if id then export(txt(id), port('mod:' .. target)) end
                        elseif ct == 'export_clause' then
                            any = true
                            for _, sp in kids(c) do
                                if sp:type() == 'export_specifier' then
                                    local nm, al = sp:field('name')[1], sp:field('alias')[1]
                                    if nm then export(txt(al or nm), ofp(smod, txt(nm))) end
                                end
                            end
                        end
                    end
                    if not any then stars[#stars + 1] = { mod, smod } end
                elseif d then declaration(d, true)
                elseif v then export('default', expr(v))
                else
                    for _, c in kids(n) do
                        if c:type() == 'export_clause' then
                            for _, sp in kids(c) do
                                if sp:type() == 'export_specifier' then
                                    local nm, al = sp:field('name')[1], sp:field('alias')[1]
                                    if nm then export(txt(al or nm), lookup(txt(nm))) end
                                end
                            end
                        end
                    end
                end
            elseif t == 'return_statement' then
                local top = fnstack[#fnstack]
                local v = n:named_child(0)
                if v then local vp = expr(v); if top then edge(vp, top.fp.ret) end end
            elseif t == 'for_in_statement' then
                scopes[#scopes + 1] = {}
                local l, r = n:field('left')[1], n:field('right')[1]
                local isof = false
                for _, c in kids(n) do if not c:named() and txt(c) == 'of' then isof = true end end
                local rp = r and expr(r) or new()
                if l then bind(l, field(rp, isof and '[]' or '{k}'), true) end
                local body = n:field('body')[1]
                if body then stmt(body) end
                scopes[#scopes] = nil
            elseif t == 'statement_block' or t == 'class_body' then
                scopes[#scopes + 1] = {}
                if t == 'statement_block' then hoist(n) end
                for _, c in kids(n) do if c:named() then stmt(c) end end
                scopes[#scopes] = nil
            elseif t == 'if_statement' then
                -- (`if (x instanceof C) { … }`: a RUNTIME type check — inside, x is a C)
                local cond = n:field('condition')[1]
                local gname, gproto = guard_of(cond)
                if cond then expr(cond) end
                local cons, alt = n:field('consequence')[1], n:field('alternative')[1]
                if cons then
                    if gname then
                        -- (the branch sees x NARROWED: a port of the C instances among x's — the flow, not only the verdict)
                        local narrowed = new()
                        S.gfilter(lookup(gname), narrowed, gproto)
                        scopes[#scopes + 1] = {}
                        declare(gname, narrowed)
                        guards[#guards + 1] = { gname, gproto }
                    end
                    stmt(cons)
                    if gname then guards[#guards] = nil; scopes[#scopes] = nil end
                end
                if alt then stmt(alt) end
            elseif t == 'expression_statement' then
                for _, c in kids(n) do if c:named() then expr(c) end end
            elseif t == 'catch_clause' then
                scopes[#scopes + 1] = {}
                local p = n:field('parameter')[1]
                if p then bind(p, new(), true) end
                local body = n:field('body')[1]
                if body then stmt(body) end
                scopes[#scopes] = nil
            else
                for _, c in kids(n) do
                    if c:named() then
                        local ct = c:type()
                        if ct:find('statement', 1, true) or ct:find('declaration', 1, true) or ct == 'statement_block'
                            or ct:find('clause', 1, true) or ct == 'switch_body' or ct == 'switch_case' or ct == 'switch_default' then
                            stmt(c)
                        elseif not ct:find('type', 1, true) then expr(c) end
                    end
                end
            end
        end
        hoist(tree)
        for _, s in kids(tree) do if s:named() then stmt(s) end end
        -- (only a SCRIPT's top level is global, so only a script's declaration makes the name the tree's own: a module's
        -- `export function Mk` kept EXT off gjs:Mk, and another file's free `Mk().go()` answered a confident none,
        -- CART-2216. gdecl is read at finish only)
        if not ownscope then for _, t in ipairs(tops) do stops[#stops + 1] = t; gdecl[t[1]] = true end end
    end
    -- (`export * from`: every field either side knows — the source's exports, the names importers read — flows
    -- source → re-exporter; a chain of barrels to a fixpoint. `default` is not re-exported)
    local function finish()
        -- (CART-2178: each script's top-level binding flows INTO its global, so another script's read sees it. Back from
        -- the global — another script's assignment reaching the declaring script's own name — only when ONE script
        -- declares the name: two scripts that each define `init` are often never loaded together (a page each, a .js and
        -- its .min.js), and the back edge made each one's own `init().go()` a set of both. AT FINISH, not as each file
        -- ends: the solve propagates as edges arrive and CAP drops out by arrival order, and the same edges added
        -- per file took magento/js's closed solve from 1.1 GB to past the 2.86 GB cap)
        local ndecl = {}
        for _, t in ipairs(stops) do ndecl[t[1]] = (ndecl[t[1]] or 0) + 1 end
        for _, t in ipairs(stops) do
            local g = port('gjs:' .. t[1])
            edge(t[2], g)
            if ndecl[t[1]] == 1 then edge(g, t[2]) end
        end
        -- (CART-2155: a global the tree only reads holds unknown code's value — it was an EMPTY port, so `JSON.parse(s).m()`
        -- or `window.foo.m()` answered none, and an instanceof guard over it narrowed. One the tree writes or declares at
        -- a top level is the tree's own; a dynamic import() of anything, unknown code's too)
        -- (the host Object calls modelled in callv: where the tree itself writes or declares `Object`, its own runs too)
        for _, g in ipairs(gnews) do if gwrite[g[1]] or gdecl[g[1]] then edge(field(g[2], '()cret'), g[3]) end end
        local ownobject = gwrite.Object or gdecl.Object
        for _, h in ipairs(hostcalls) do
            if ownobject then callc(h[1], h[2], h[3])
            else
                local m, as, res = h[4], h[5], h[3]
                local t = as[1] or new()
                edge(t, res)
                if m == 'assign' then
                    -- (each source as a PROTOTYPE of the target: a named load on t finds s's fields through the chain — the
                    -- copy through the dynamic key, as spread does it, carries no named field and answered a confident
                    -- none; an over-approximation: a later write to s is seen too)
                    for i = 2, #as do S.proto(t, as[i]) end
                elseif as[2] then
                    S.proto(t, as[2])
                end
            end
        end
        if S.EXT then
            for nm in require('cartograph.flowtype').sorted(gread) do
                if not gwrite[nm] and not gdecl[nm] then addobj(port('gjs:' .. nm), S.EXT) end
            end
            if dynimport then addobj(port('mod:?'), S.EXT) end
        end
        local done = {}
        for _ = 1, 20 do
            local grew = false
            for i, st in ipairs(stars) do
                local m, src = st[1], st[2]
                for _, o in ipairs({ src, m }) do
                    for f in require('cartograph.flowtype').sorted(S.fields(o) or {}) do
                        local k = i .. '\0' .. f
                        if f ~= 'default' and not done[k] then
                            done[k] = true; grew = true
                            edge(ofp(src, f), ofp(m, f))
                        end
                    end
                end
            end
            if not grew then break end
        end
    end
    return walk, finish
end

return M
