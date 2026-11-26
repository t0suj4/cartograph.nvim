-- The HASKELL language spec (L0 grammar binding + L1 name model)
-- extracted from the engine ([[cartograph-spec-layering]] P1). Pure motion.

-- @langs haskell — a spec IS one grammar's mapping, so every node type here is
-- haskell's by construction.

local tsutil = require 'cartograph.spec.tsutil'
local node_text = tsutil.node_text
local inext = tsutil.inext

return {
    -- CALL POSITIONS (CART-0499): parent node type -> which child holds the
    -- CALLEE NAME, as a field name or a named-child index. Replaces a
    -- hardcoded four-name or-chain inline in the provider that php, java,
    -- bash, rust macros, ruby and haskell were all missing from -- so a call
    -- to a corpus-unique function became a fn REFERENCE and minted a `reg`
    -- edge ("kept alive by top-level DATA"), a different fact. 96.6% of
    -- mantisbt's reg occurrences were mislabelled calls.
    call_positions = {
        apply = 0, -- g 1 -- `apply` WAS in the old list with the same defect as
        -- ruby: the callee is child 0 (a `variable`), not a field
    },
        exts = { 'hs' },
        functions = [=[
            (function name: (variable) @name) @def
            (bind name: (variable) @name) @def
        ]=],
        -- application is a nested spine; the innermost apply holds the head
        calls = [=[ (apply function: (variable) @name) @call ]=],
        vars = nil,
        params_field = 'patterns',
        body_field = nil, -- df comes from the custom hook below
        fn_types = { ['function'] = true, bind = true },
        mention_types = { variable = true },
        -- ★ A CALL THROUGH A PARAMETER IS THAT PARAMETER (CART-1929): `liftC comp x y = comp x y` had linked its call to
        -- a top-level `comp` by unique name. lua decides this with its scope model (cb == -1); haskell has none, and needs
        -- none: a pattern-bound name in an equation is never the module's def, so the parameter list answers alone
        bound_names_shadow = 'params',
        -- ★ A MODULE-QUALIFIED NAME IS A SCOPE PATH (CART-2265): `I.getCPUTime` names the imported module's def, and the
        -- same-file fallback (CART-2144) had linked it to this file's own getCPUTime — a self-edge in
        -- System/CPUTime/Javascript.hs. As a path the read stays eligible for the corpus-unique index; only the
        -- this-file's-own lookup is barred
        member_positions = { qualified = 'id' },
        scope_paths = { qualified = true },
        -- (and its qualifier names the module: the reduce resolves `Q.f` through the file's imports AS Q, CART-2268)
        qualified_member = { qualified = { operand = 'module', member = 'id', operand_type = 'module' } },
        -- (a TYPE SIGNATURE's name declares the function, it references nothing: `double :: Int -> Int` had been read as a
        -- module-level registration of double, CART-2170 — the non-read mark the mention walk honours, CART-2164 / 2144)
        nonread_fields = { signature = 'name' },
        -- ★ VISIBILITY IS THE MODULE HEADER'S EXPORT LIST (CART-2170). Without it every function read as file-local to the
        -- dead-function rule, and only the signature's phantom registration (gone with CART-2170) had kept the exported
        -- ones alive: ghc base 39 -> 55 findings, every new one an export. true = exported: no export list (`module X
        -- where` exports everything), the module re-exported by its own name, the name listed, or a class / instance
        -- method (reached by dispatch); a file with no header is `module Main (main) where`
        exported_def = function (defn, src)
            local p = defn:parent()
            while p do
                local t = p:type()
                if t == 'class' or t == 'instance' or t == 'class_declarations' or t == 'instance_declarations' then return true end
                p = p:parent()
            end
            local root = defn
            while root:parent() do root = root:parent() end
            local nm = defn:field('name')[1]
            local name = nm and vim.treesitter.get_node_text(nm, src)
            local header
            for _, c in tsutil.inext, root, -1 do if c:type() == 'header' then header = c end end
            if not header then return name == 'main' end
            local own, exports
            for _, c in tsutil.inext, header, -1 do
                if c:type() == 'module' then own = vim.treesitter.get_node_text(c, src)
                elseif c:type() == 'exports' then exports = c end
            end
            if not exports then return true end
            for _, e in tsutil.inext, exports, -1 do
                if e:type() == 'export' then
                    local v = e:named_child(0)
                    if v and v:type() == 'variable' and vim.treesitter.get_node_text(v, src) == name then return true end
                elseif e:type() == 'module_export' and own and vim.treesitter.get_node_text(e, src):match('module%s+' .. vim.pesc(own) .. '$') then
                    return true
                end
            end
            return false
        end,
        -- where-clause binds are a function's INTERIOR (df rows), not nodes:
        -- indexing `e`/`go`/`args` by name would link every pattern variable
        toplevel_only = true,
        merge_equations = true, -- step 0 = ...; step x = ... is ONE function
        cbarg_within = { instance_declarations = true }, -- typeclass dispatch
        block_container = 'declarations',
        block_skip = { signature = true, pragma = true },
        is_method = function () return false end,
        entry_names = { main = true },
        -- TWO PATTERNS, ONE SITE: `import qualified Data.Map as M` binds `M`, and
        -- the consumer dedupes on the @path NODE and merges the bind, so the edge
        -- set is unchanged.
        -- ⚠ NO import_bind_path FOR HASKELL, deliberately. A bare `import Data.List`
        -- binds NOTHING a single-identifier receiver can name: names come in
        -- unqualified, and the qualified spelling is `Data.List.sort`, whose first
        -- segment `Data` is not a module. Deriving `List` from the path would mint a
        -- binding the source never wrote — the fabrication this whole arc exists to
        -- remove. Only the ALIAS is evidence.
        import_query = [=[
            (import module: (module) @path alias: (module) @bind)
            (import module: (module) @path)
        ]=],
        resolve_import = function (mod, files)
            -- source roots differ (compiler/, libraries/x/src/) and the
            -- extraction root may sit INSIDE the module hierarchy: match
            -- path suffixes in either direction, unique-or-refuse
            local suffix, hit = mod:gsub('%.', '/') .. '.hs', nil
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
        -- df-lite from the equation body + where clause: each where-bind is
        -- a "statement" (def = its name), the match expression leads
        dataflow = function (def, spec, src)
            local stmts = {}
            local function names(n, out, seen)
                if n:type() == 'variable' then
                    local t = node_text(n, src)
                    if not seen[t] then seen[t] = true out[#out + 1] = t end
                    return
                end
                for _, c in inext, n, -1 do
                    if c:named() then names(c, out, seen) end
                end
            end
            local m = def:field('match')[1]
            if m then
                local use = {}
                names(m, use, {})
                stmts[#stmts + 1] = { l = m:range() + 1, def = {}, use = use, dep = {} }
            end
            local lb = def:field('binds')[1]
            if lb then
                for _, d in inext, lb, -1 do
                    if d:named() and (d:type() == 'bind' or d:type() == 'function') then
                        local namen = d:field('name')[1]
                        local use = {}
                        names(d, use, {})
                        stmts[#stmts + 1] = { l = d:range() + 1,
                            def = namen and { node_text(namen, src) } or {},
                            use = use, dep = {} }
                    end
                end
            end
            if #stmts == 0 then return nil end
            table.sort(stmts, function (a, b) return a.l < b.l end)
            return { inputs = {}, stmts = stmts }
        end,
}
