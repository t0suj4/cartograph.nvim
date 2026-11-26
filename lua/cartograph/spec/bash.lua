-- The BASH language spec (L0 grammar binding + L1 name model)
-- extracted from the engine ([[cartograph-spec-layering]] P1). Pure motion.

-- @langs bash — a spec IS one grammar's mapping, so every node type here is
-- bash's by construction.

local tsutil = require 'cartograph.spec.tsutil'
local inext = tsutil.inext
local refusal = tsutil.refusal

return {
    -- CALL POSITIONS (CART-0499): parent node type -> which child holds the
    -- CALLEE NAME, as a field name or a named-child index. Replaces a
    -- hardcoded four-name or-chain inline in the provider that php, java,
    -- bash, rust macros, ruby and haskell were all missing from -- so a call
    -- to a corpus-unique function became a fn REFERENCE and minted a `reg`
    -- edge ("kept alive by top-level DATA"), a different fact. 96.6% of
    -- mantisbt's reg occurrences were mislabelled calls.
    -- A WORD THAT IS TEXT IS NO REFERENCE (CART-2269): where tree-sitter-bash tears (blesh core-complete.sh's `elif`), a
    -- quoted string falls apart into words glued to its expansions, and `"${sgr1}ble-sabbrev$sgr0 …"` minted a ref to the
    -- function ble-sabbrev. A word in a concatenation with one of these expansions is text
    text_words_not_refs = { concatenation = { expansion = true, simple_expansion = true, command_substitution = true } },
    call_positions = {
        command_name = 0, -- ★ NOT `command`: `command`'s `name` field holds a
        -- command_name NODE, and the identifier sits one level further down as
        -- its child 0. The ticket named `command` and would have matched nothing
    },
        exts = { 'sh', 'bash' },
        functions = [=[
            (function_definition name: (word) @name) @def
        ]=],
        -- every command is application; builtins/coreutils opt out via
        -- stdlib_names. `local`/`declare`/`export` are declaration_command
        -- in the grammar, so they never reach here.
        calls = [=[
            (command name: (command_name (word) @name)) @call
        ]=],
        -- top-level assignments (bash vars are PROCESS-GLOBAL by default —
        -- which is also why this spec has NO scopes table: name matching
        -- across files is the semantically honest default, and `local` is
        -- DYNAMIC scoping our lexical model must not fake; banked design)
        vars = [=[
            (program (variable_assignment name: (variable_name) @vname value: (_) @value) @vdef)
            (program (declaration_command (variable_assignment name: (variable_name) @vname value: (_) @value) @vdef))
        ]=],
        litdata_types = { string = true, raw_string = true, array = true,
            word = true, number = true },
        body_field = 'body',
        fn_types = { function_definition = true },
        -- $x expansions carry variable_name; a bare word in argument
        -- position can NAME a function (trap cleanup EXIT) — both mention
        -- kinds feed the id pass
        mention_types = { word = true, variable_name = true },
        -- ★ …AND A VARIABLE NAMES NO FUNCTION (CART-1929): bash keeps functions and variables in separate namespaces, so
        -- `"$dir"` is the variable dir whether or not a `local dir=` binds it — never a function `dir`. The mention stays
        -- (it reaches a top-level `dir=` definition); it loses only function eligibility, as a torn word does (CART-2269)
        var_refs = { variable_name = true },
        -- ★ …BUT ONLY WHERE THE COMMAND CAN TAKE A FUNCTION (CART-2264). An EXTERNAL command runs in another process and
        -- cannot call a shell function: `make clean` inside `clean()` had linked clean -> clean. A command's argument word
        -- names a function only when the command is itself a function of this corpus (a wrapper: `ble/function#try f`)
        -- or a builtin that takes one; a dynamic command (`$cmd f`) and a NAMESPACED one (`ns/x`, refused by the aperture
        -- rule, may be eval-defined) are not judged. `command` is not listed: it BYPASSES
        -- functions. Read by the id pass's reduce (providers/treesitter.lua), recorded by the mention walk.
        -- `forward`: a command that runs the builtin NAMED by its first word — `builtin unset -f f` names f (unset takes
        -- a function), `builtin printf -v ret` does not (ret is a variable): judged by the forwarded builtin
        -- `reserved`: bash's reserved words. One in COMMAND position is an error-recovery artefact (an `if …` inside a
        -- torn function reads as a command `if` whose argument is the real command, ble.sh core-complete.sh:4698), so
        -- such a "command" is not judged
        command_args = { command = 'command', name = 'name', word = 'word', arg = 'argument', forward = { builtin = true },
            reserved = { ['if'] = true, ['then'] = true, ['else'] = true, ['elif'] = true, ['fi'] = true, ['do'] = true,
                ['done'] = true, ['while'] = true, ['until'] = true, ['for'] = true, ['case'] = true, ['esac'] = true,
                ['in'] = true, ['function'] = true, ['select'] = true, ['time'] = true, ['coproc'] = true,
                ['{'] = true, ['}'] = true, ['!'] = true, ['[['] = true, [']]'] = true },
            -- (eval RUNS its words as a command, which may be a function; `time f`, likewise, is a reserved word above)
            takes_fn = { trap = true, complete = true, compgen = true, declare = true, typeset = true,
                export = true, unset = true, type = true, eval = true } },
        df_ids = { variable_name = true },
        -- BINDER NODES: `local i len` and `declare -a x` BIND their names. Without this
        -- the expression IR reported each bound name as a READ — 378 rows on testssl.sh,
        -- the largest single disagreement left after the interpolation fix, and every one
        -- of them a name du had in `def` and the IR in `use` (CART-0665).
        -- No `child`: the bound names are the declaration's own direct name children.
        -- `defs`: du puts these names in `def`, so the expression IR must not report
        -- them as reads. Measured on testssl.sh — binder:declaration_command 378 -> 0.
        -- OPT-IN because du disagrees across languages: lua's numeric-for binding lands
        -- in `use` there, and applying this to every binder regressed the self corpus by
        -- 1006 rows.
        binders = { { node = 'declaration_command', defs = true } },
        -- ⚠ THE BASE CLASS SETS HAD BASH BACKWARDS (CART-0667). flow's shared CASE set
        -- holds `case_statement`, which in C/php/java IS one arm — in bash it is the
        -- WHOLE `case X in … esac`, and the arms are `case_item`, which nothing
        -- classified. Measured on a 15-line fixture: the switch came out as an arm, each
        -- arm as a plain STATEMENT, and the four assignments inside them were never rows
        -- at all — one arm row carried `def=[a b]` for two separate assignments.
        -- (CART-0668) the ARITHMETIC for `for (( i=0; i<n; i++ )); do … done` is a control form with a pre-test:
        -- its head row owns initializer / condition / update and stops at the `do_group` body. As a plain statement
        -- du harvested the whole loop body onto the head row (testssl.sh:2413 read `s` from the printf inside it).
        ctrl = { case_statement = true, c_style_for_statement = true },
        preloop = { c_style_for_statement = true },
        -- …and its CONDITION names variables as bare words (`i <= len-16`): a read on both sides (contract
        -- `arith_reads`). NOT `update`: `i++` / `i+=16` reads AND writes, and du models it as a def — claiming
        -- it as a read only moves the disagreement into `extra` (measured in CART-0668's notes: 522 vs 513).
        arith_reads = { leaf = 'word', within = { c_style_for_statement = { condition = true } } },
        clause = { case_item = 'case', case_statement = false },
        -- typed-string SINK: eval's arg IS code — the literal head names
        -- the real callee (the aperture-analyzer side of the eval story)
        string_sinks = { eval = { arg = 1, ty = 'code' } },
        -- bash has NO qualification syntax: a command names its function
        -- literally (slashed ble/* names are exact identifiers) — never
        -- tail-match, never tail-vocab
        literal_names = true,
        -- APERTURE emission (scope-model memo: emit from day one, zero
        -- analyzers — the refusal IS the contract): eval conjures
        -- functions and vars no static pass can enumerate. Witness sites
        -- ride the module node; resolution turns "namespaced name with
        -- no def" into refusal-with-witness instead of presuming an
        -- external command. Capture name = the aperture rule.
        aperture_query = [=[
            ((command name: (command_name (word) @_kw)) @eval
                (#eq? @_kw "eval"))
            ((command name: (command_name (word) @_b)
                . argument: (word) @_arg) @eval
                (#eq? @_b "builtin") (#eq? @_arg "eval"))
        ]=],
        -- a bash function_definition is self-contained (no class context
        -- to escape), and tree-sitter-bash chokes locally on exotic
        -- parameter expansions (`${1//&/&amp;}` tears testssl.sh at line
        -- 580 of 26k): tear only defs whose OWN subtree holds the error
        torn_by_node = true,
        is_method = function () return false end,
        -- source/. splice a file in at RUN time: resolve like C includes —
        -- relative to the sourcing file, then the root, then a unique
        -- basename (ambiguity refuses, as everywhere). Runtime cwd is the
        -- honest unknowable; this is the conventional layout.
        -- THE SECOND LANGUAGE WHERE THE SITE DISCRIMINATES, and it is the
        -- honest end of the axis: `source` / `.` have no memoization at all, so
        -- sourcing a file in a loop re-executes it every pass. The `@path`'s
        -- enclosing node here is the `command` itself (see the bounded ancestor
        -- walk in the provider) -- one entry covers both spellings, because the
        -- query's #any-of? predicate already decided which commands match.
        import_kinds = { command = { once = false } },
        import_query = [=[
            ((command name: (command_name (word) @_kw) argument: (word) @path)
                (#any-of? @_kw "source" "."))
        ]=],
        resolve_import = function (path, files, from)
            local dir = from:match('^(.*)/[^/]*$')
            for _, cand in ipairs({ dir and (dir .. '/' .. path) or path,
                (path:gsub('^%./', '')) }) do
                if files[cand] then return cand end
            end
            local base, hit = path:match('([^/]+)$'), nil
            for f in pairs(files) do
                if f:match('([^/]+)$') == base then
                    if hit then return nil end
                    hit = f
                end
            end
            return hit
        end,
        -- a script IS its top level: any statement that isn't a function
        -- def / comment runs on load (a top-level assignment writes a
        -- process-global, which is an effect too)
        module_effects = function (root)
            for _, c in inext, root, -1 do
                local t = c:type()
                if c:named() and t ~= 'function_definition' and t ~= 'comment' then
                    return true
                end
            end
            return false
        end,
        stdlib_names = (function ()
            local t = {}
            for _, n in ipairs({
                -- builtins
                'echo', 'printf', 'read', 'cd', 'pwd', 'export', 'unset',
                'shift', 'exit', 'return', 'source', 'eval', 'exec', 'trap',
                'set', 'test', 'true', 'false', 'wait', 'kill', 'ulimit',
                'umask', 'getopts', 'command', 'type', 'hash', 'alias',
                'break', 'continue', 'let', 'readonly', 'caller', 'shopt',
                'complete', 'compgen', 'bind', 'builtin', 'enable', 'mapfile',
                'readarray', 'suspend', 'times', 'disown', 'bg', 'fg', 'jobs',
                -- ubiquitous externals
                'ls', 'cat', 'grep', 'egrep', 'fgrep', 'sed', 'awk', 'cut',
                'tr', 'sort', 'uniq', 'head', 'tail', 'wc', 'find', 'xargs',
                'rm', 'mv', 'cp', 'mkdir', 'rmdir', 'touch', 'chmod', 'chown',
                'ln', 'basename', 'dirname', 'date', 'sleep', 'curl', 'wget',
                'tar', 'gzip', 'git', 'which', 'env', 'id', 'whoami', 'uname',
                'hostname', 'tee', 'stat', 'du', 'df', 'ps', 'mktemp', 'seq',
                'expr', 'dig', 'openssl', 'sudo', 'apt', 'yum', 'dnf',
            }) do t[n] = true end
            return t
        end)(),
}
