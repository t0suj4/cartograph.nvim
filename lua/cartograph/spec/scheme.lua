-- The SCHEME language spec (L0 grammar binding + L1 name model)
-- extracted from the engine ([[cartograph-spec-layering]] P1). Pure motion.

-- @langs scheme — a spec IS one grammar's mapping, so every node type here is
-- scheme's by construction.

local tsutil = require 'cartograph.spec.tsutil'
local node_text = tsutil.node_text

-- Forms whose keyword arguments are DECLARATIONS (import/export specs), not
-- expressions — so a list after a #:keyword inside them is data, never a call.
-- (the let-family forms whose second element — third after a named let's name — is a binding list, CART-1929)
local SCHEME_LET = { let = true, ['let*'] = true, letrec = true, ['letrec*'] = true, ['let-values'] = true,
    ['let*-values'] = true, ['do'] = true }
local DECL_FORM = { ['define-module'] = true, ['define-library'] = true,
    library = true }

return {
    -- CALL POSITIONS (CART-0499): parent node type -> which child holds the
    -- CALLEE NAME, as a field name or a named-child index. Replaces a
    -- hardcoded four-name or-chain inline in the provider that php, java,
    -- bash, rust macros, ruby and haskell were all missing from -- so a call
    -- to a corpus-unique function became a fn REFERENCE and minted a `reg`
    -- edge ("kept alive by top-level DATA"), a different fact. 96.6% of
    -- mantisbt's reg occurrences were mislabelled calls.
    call_positions = {
        list = 0, -- the sexp head IS the callee -- this was the old `head`
        -- special case, now declared like everything else
    },
        exts = { 'scm' },
        functions = [=[
            ((list . (symbol) @_kw . (list . (symbol) @name)) @def
                (#eq? @_kw "define"))
            ((list . (symbol) @_kw . (symbol) @name . (list . (symbol) @_l)) @def
                (#eq? @_kw "define") (#eq? @_l "lambda"))
            ((list . (symbol) @_kw . (list . (symbol) @name)) @def
                (#eq? @_kw "define-public"))
            ((list . (symbol) @_kw . (symbol) @name . (list . (symbol) @_l)) @def
                (#eq? @_kw "define-public") (#eq? @_l "lambda"))
        ]=],
        -- every list head is application — special forms opt out below
        calls = [=[ (list . (symbol) @name) @call ]=],
        vars = [=[
            ((list . (symbol) @_kw . (symbol) @vname . (number) @value) @vdef
                (#eq? @_kw "define"))
            ((list . (symbol) @_kw . (symbol) @vname . (string) @value) @vdef
                (#eq? @_kw "define"))
        ]=],
        body_field = nil,
        -- ★ A DECLARED REFUSAL, not an omission. Scheme's function node type is
        -- `list` — the same type as every other s-expression — so "is this node a
        -- function?" is UNANSWERABLE from the type alone; it takes the head symbol
        -- (`define`, `lambda`), which is structure, not vocabulary. An empty set
        -- says so out loud. Leaving the field absent instead would fall back to the
        -- shared default (`function_definition`/`function_declaration`), neither of
        -- which exists in this grammar — so every scheme answer would be nil and
        -- read as "no functions here" rather than "this language cannot say".
        -- Absence rendered as silence, again ([[cartograph-concern-layering]]).
        -- The fix is a positional `fn_of` hook, the twin of odin's body_of: CART-0307.
        fn_types = {},
        mention_types = { symbol = true },
        -- ★ NODE-LOCAL TEARING (nvim 0.12, CART-1092). A lisp def is a top-level `(define ...)` form with no enclosing
        -- qualifier to lose, so an error tears only the def it sits in. Under the default policy ONE error hid the rest of
        -- the file: the new tree-sitter-scheme rejects Guile's `@`-prefixed symbols (`@prompt`, boot-9.scm line 66 of
        -- 4323; `@apply`, r4rs.scm line 35), and the guile gate lost 716 refs, edges like %print-module -> module-name.
        torn_by_node = true,
        toplevel_parent = 'program', -- internal defines are a function's interior
        -- ★ THE NAMES A DEFINE BINDS (CART-1929): scheme's function node is a `(define …)` list with no parameter
        -- field, so it carried no binder list and the mention pass linked `(define (same dir) (keep dir))`'s `dir` to a
        -- top-level function dir. Its binders: the signature's parameters (`(define (f a b) …)`, or the lambda's in
        -- `(define f (lambda (a b) …))` — a bare symbol is a rest list), every let-family / do / lambda binding inside
        -- it, a named let's name, and an internal define. POSITION-BLIND, as every fn.locals: a name bound anywhere in
        -- the body is bound everywhere in it — a mention outside the `let` loses its link, never gains a wrong one
        fn_locals = function (def, src, t)
            local function sym(n) return n and n:type() == 'symbol' and node_text(n, src) or nil end
            local function params(lst, skip_first)
                if not lst then return end
                if lst:type() == 'symbol' then local nm = sym(lst); if nm then t[nm] = true end; return end
                if lst:type() ~= 'list' then return end
                local i = 0
                for _, c in tsutil.inext, lst, -1 do
                    if c:named() then
                        i = i + 1
                        local nm = sym(c)
                        if nm and nm ~= '.' and not (skip_first and i == 1) then t[nm] = true end
                    end
                end
            end
            local function kids(n)
                local out = {}
                for _, c in tsutil.inext, n, -1 do if c:named() then out[#out + 1] = c end end
                return out
            end
            local LET = { let = true, ['let*'] = true, letrec = true, ['letrec*'] = true, ['let-values'] = true,
                ['let*-values'] = true, ['do'] = true }
            local LAMBDA = { lambda = true, ['lambda*'] = true }
            local DEFINE = { define = true, ['define*'] = true, ['define-public'] = true }
            local function walk(n, top)
                if n:type() ~= 'list' then return end
                local k = kids(n)
                local head = sym(k[1])
                if top and head and DEFINE[head] then
                    -- (this define: its signature's parameters — a `(define f (lambda (a) …))` binds through the lambda
                    -- branch below, which the walk reaches)
                    if k[2] and k[2]:type() == 'list' then params(k[2], true) end
                elseif head and DEFINE[head] then
                    -- (an internal define binds its name in the enclosing body)
                    local nm = k[2] and (sym(k[2]) or (k[2]:type() == 'list' and sym(kids(k[2])[1])))
                    if nm then t[nm] = true end
                    if k[2] and k[2]:type() == 'list' then params(k[2], true) end
                elseif head and LAMBDA[head] then params(k[2])
                elseif head and LET[head] then
                    local b = k[2]
                    if b and b:type() == 'symbol' then t[sym(b)] = true; b = k[3] end -- (a named let: its loop name)
                    if b and b:type() == 'list' then
                        for _, bind in ipairs(kids(b)) do
                            if bind:type() == 'list' then
                                local first = kids(bind)[1]
                                if first and first:type() == 'list' then params(first) -- (let-values: a formals list)
                                else local nm = sym(first); if nm then t[nm] = true end end
                            end
                        end
                    end
                end
                for _, c in ipairs(k) do walk(c, false) end
            end
            walk(def, true)
        end,
        is_method = function () return false end,
        entry_names = { main = true },
        -- the R5RS core + named-let idiom names: guile DEFINES apply/map in
        -- scheme (self-hosted), but a call to `apply` means the primitive
        stdlib_names = { apply = true, map = true, error = true, list = true,
            cons = true, car = true, cdr = true, append = true, filter = true,
            assoc = true, assq = true, assv = true, member = true, memq = true,
            length = true, reverse = true, vector = true, string = true,
            format = true, display = true, write = true, equal = true,
            loop = true, lp = true, iter = true, recur = true, rec = true,
            fold = true, reduce = true, cont = true, ['for-each'] = true },
        call_skip = { define = true, ['define*'] = true, ['define-public'] = true,
            ['define-syntax'] = true, ['define-module'] = true,
            ['define-record-type'] = true, lambda = true, ['lambda*'] = true,
            let = true, ['let*'] = true, letrec = true, ['letrec*'] = true,
            ['if'] = true, cond = true, case = true, when = true, unless = true,
            begin = true, ['and'] = true, ['or'] = true, ['else'] = true,
            ['set!'] = true, quote = true, quasiquote = true, unquote = true,
            ['do'] = true, delay = true, parameterize = true,
            ['with-syntax'] = true, ['syntax-rules'] = true, ['syntax-case'] = true,
            ['use-modules'] = true, export = true, import = true },
        -- the signature/param list of a define/lambda is NOT an application:
        -- `(define (f x) …)` / `(lambda (x) …)` — the `(f x)` / `(x)` is the
        -- form's SECOND element, and treating it as a call made every fn its
        -- own (bogus) caller. Real calls are the body forms (3rd+ elements).
        skip_call = function (calln, src)
            local p = calln:parent()
            if not (p and p:type() == 'list') then return false end
            -- Inside a DECLARATION form, a list following a #:keyword is that
            -- keyword's DATA: `#:export (step limit)` names two exports, and only
            -- looks like a call because scheme writes code and data alike. Latent
            -- until v107 gave module-level calls an owner — before that the bogus
            -- call resolved and was dropped for having no enclosing fn, and the
            -- graph gate caught it as `step` acquiring a second caller.
            --
            -- SCOPED TO DECLARATION FORMS, and measured why: keyword arguments
            -- elsewhere are ordinary expressions, so a blanket rule LOSES real
            -- calls. `#:on-error (repl-option-ref repl 'on-error)`
            -- (guile system/repl/repl.scm:204) is a keyword whose value IS a call —
            -- the scheme gate reported it as the one edge removed.
            local phead = p:named_child(0)
            if phead and phead:type() == 'symbol' and DECL_FORM[node_text(phead, src)] then
                for i = 0, p:named_child_count() - 1 do
                    if p:named_child(i) == calln then
                        local prev = i > 0 and p:named_child(i - 1)
                        if prev and prev:type() == 'keyword' then return true end
                        break
                    end
                end
            end
            -- ★ A LET BINDING IS NOT AN APPLICATION (CART-1929): `(let ((dir 1)) …)` reads `(dir 1)` as a call of `dir`
            -- by the calls query's shape alone, and linked the function to a top-level dir. A list whose parent is the
            -- BINDING LIST of a let-family / do form (its 2nd element, or the 3rd after a named let's name) is a binding;
            -- under let-values the binding's formals list is one too. Its VALUE — `(let ((x (f 1))) …)` — has the pair
            -- as its parent, so a real call there stays a call
            local function let_bindings(b)
                local f = b and b:parent()
                local h = f and f:type() == 'list' and f:named_child(0)
                local w = h and h:type() == 'symbol' and node_text(h, src)
                if not (w and SCHEME_LET[w]) then return false end
                local k = f:named_child(1)
                if k and k:type() == 'symbol' then k = f:named_child(2) end -- (a named let)
                return k == b, w
            end
            local isb, w = let_bindings(p)
            if isb then return true end
            -- (let-values: `(((a b) (values 1 2)))` — the formals list is the pair's first element)
            isb, w = let_bindings(p:parent())
            if isb and w:match('values$') and p:named_child(0) == calln then return true end
            local head = p:named_child(0)
            if not (head and head:type() == 'symbol') then return false end
            local kw = node_text(head, src)
            local sig = kw == 'lambda' or kw == 'lambda*' or kw:match('^define')
            return sig and calln == p:named_child(1) or false
        end,
        -- a call runs at load unless its OUTERMOST form is a define
        is_top = function (calln, src)
            local n, outer = calln, calln
            while n:parent() do
                if n:parent():type() == 'program' then outer = n break end
                n = n:parent()
            end
            if outer == calln then return true end
            local head = outer:named_child(0)
            local t = head and node_text(head, src) or ''
            return not t:match('^define')
        end,
        import_query = [=[
            ((list . (symbol) @_kw (list) @path) (#eq? @_kw "use-modules"))
            ((keyword) @_k . (list) @path (#eq? @_k "#:use-module"))
        ]=],
        resolve_import = function (mod, files)
            local parts = {}
            for w in mod:gmatch('[^%s()]+') do parts[#parts + 1] = w end
            local suffix, hit = table.concat(parts, '/') .. '.scm', nil
            for f in pairs(files) do
                local m = f == suffix
                    or f:sub(-#suffix - 1) == '/' .. suffix
                    or suffix:sub(-#f - 1) == '/' .. f
                if m then
                    if hit then return nil end
                    hit = f
                end
            end
            return hit
        end,
}
