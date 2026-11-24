-- The token provider: stack languages (Forth, PostScript) produce the
-- neutral schema WITHOUT tree-sitter. These languages cannot have a
-- faithful grammar even in principle — Forth's parsing words mutate the
-- syntax at runtime — but everything cartograph needs is token-level
-- convention: a definer table, literal-name mentions, load-order binding.
--
-- Honesty posture (v1):
--   · defs come from definer words only; a word conjured dynamically
--     (EXECUTE on a computed xt, PostScript cvx/exec) is simply absent —
--     an honest frontier, not a guess.
--   · conditional compilation ([IF]/[IFUNDEF]) is NOT evaluated: both
--     branches' defs exist, and Forth's own semantics (redefinition
--     shadows for subsequent uses) make nearest-preceding-def the
--     correct same-file binding either way.
--   · cross-file: unique def matches (~ inferred); several files
--     defining one name is a CANDIDATE SET — refused with the
--     candidates, never picked from.
--   · volume discipline (the at-ranges lesson): every token is a call
--     site here (1.7M tokens in openfirmware), so occurrences ride
--     DEDUPED edges with a capped-but-counted at list (e.atn = truth),
--     and unresolved/ambiguous mentions AGGREGATE per (file, name) —
--     capabilities.calls declares the shape.

local M = {}
local transport = require 'cartograph.transport' -- single owner of the validity key (stamp)

local MAX_AT = 8 -- occurrences kept per edge; e.atn carries the full count

M.DIALECTS = {
    forth = {
        exts = { fs = true, ['4th'] = true, fth = true },
        ci = true, -- traditional Forth finds DUP and dup alike
        -- definer word -> kind of the word it defines (name = NEXT token)
        definers = {
            [':'] = 'function', code = 'function', defer = 'function',
            synonym = 'function', alias = 'function', -- (alias: `xt ALIAS name`, the target ticked BEFORE, CART-2180)
            variable = 'var', ['2variable'] = 'var', fvariable = 'var',
            cvariable = 'var', constant = 'var', ['2constant'] = 'var',
            fconstant = 'var', value = 'var', ['2value'] = 'var',
            fvalue = 'var', create = 'var', ['buffer:'] = 'var',
            user = 'var', vocabulary = 'var', ['field:'] = 'var',
        },
        enders = { [';'] = ':', ['end-code'] = 'code' },
        opens = { [':'] = true, code = true }, -- (definers whose body runs to an ender: mentions inside are the def's)
        -- words whose next token is a word NAMED, never run (a definer after one defines nothing)
        refparsers = { ['[ifdef]'] = true, ['[ifundef]'] = true, ['[defined]'] = true, ['[undefined]'] = true },
        -- next token is a WORD REFERENCE, not a call
        tickers = { ["'"] = true, ["[']"] = true, postpone = true },
        -- next token is WRITTEN (value/defer stores)
        writers = { to = true, is = true },
        imports = { include = true, require = true, needs = true,
            fload = true },
        -- tokens that CONSUME the next token for parsing (skip both)
        eaters = { char = true, ['[char]'] = true },
    },
    postscript = {
        -- ps.src = bwipp's pre-assembly encoder fragments (two-segment ext)
        exts = { ps = true, ['ps.src'] = true },
        ci = false,
        ps = true, -- structurally different: /name … def, brace procs
    },
    -- AGC assembly (yaYUL, the Apollo Guidance Computer: Comanche/Luminary).
    -- LINE-oriented and POSITIONAL, unlike the two above: a token's field is
    -- its visual column (8-wide tabs), not its order — label at column 0,
    -- opcode before column 24 (16, or 15 for a `-GENADR`), operands from 24.
    -- Measured on apollo-11: 79652 of 79943 code lines sit exactly there; the
    -- rest are margin annotations (`+3`, `-21D`) and labels that push the
    -- opcode left (`OCT6200 OCT`). `$FILE.agc` at column 0 is an include.
    -- One assembly is ONE global symbol table (two passes, duplicates an
    -- error), so a cross-file reference is normal, not ambiguity.
    agc = {
        exts = { agc = true },
        ci = false,
        agc = true,
        -- SPEC (a language fact, not policy): the pseudo-ops whose label names
        -- DATA — a constant, an address word, an erasable cell, an alias.
        -- Every other labelled line labels an instruction: a code entry.
        data_ops = {
            ['='] = true, EQUALS = true, ERASE = true,
            DEC = true, ['DEC*'] = true, ['2DEC'] = true, ['2DEC*'] = true,
            OCT = true, OCTAL = true, ['2OCT'] = true,
            ADRES = true, REMADR = true, GENADR = true, ['-GENADR'] = true,
            CADR = true, ['-CADR'] = true, ['2CADR'] = true, ['-2CADR'] = true,
            ECADR = true, FCADR = true, ['2FCADR'] = true, ['2BCADR'] = true,
            BBCON = true, ['BBCON*'] = true, ['-1DNADR'] = true,
            ['1DNADR'] = true, ['2DNADR'] = true, ['3DNADR'] = true,
            ['4DNADR'] = true, ['5DNADR'] = true, ['6DNADR'] = true,
            DNCHAN = true, DNPTR = true, ['-DNCHAN'] = true, ['-DNPTR'] = true,
            MM = true, VN = true, NV = true, NOUN = true,
        },
        -- SPEC: the instructions after which control never reaches the next word
        -- (basic TCF; interpretive GOTO, RVQ, RETURN). `TC Q` returns too — Q
        -- holds the return address. Anything else FALLS THROUGH to the next label.
        jumps = { TCF = true, GOTO = true, RVQ = true, RETURN = true },
    },
}

-- ★ DIALECT OPTIONS (CART-2183): a variant a project switches on, never on by default. `cross`: gforth's
-- cross-compiler (cross.fs) defines its target's words with definers ordinary Forth does not have — `Cond: name …
-- ;Cond` (162 uses in gforth), `Builder name` (99), `Code: name … end-code` (42), `Label name` (93), `Doer: name` (32).
-- Without them every such name read as undefined. NOT here: `c:` (arch/misc's colon-alike is also gforth's char-LOCAL
-- syntax inside `{ … }`, which this reader does not skip), `Build:` / `DO:` bodies (no name of their own), and the
-- `T` / `H` switches (they change VISIBILITY — the wordlist model, CART-2181). Passed as opts.dialect_options or set
-- in config.token_dialect_options: { forth = { cross = true } }.
M.DIALECT_OPTIONS = {
    forth = {
        cross = {
            definers = { ['cond:'] = 'function', builder = 'function', ['code:'] = 'function',
                label = 'function', ['doer:'] = 'function' },
            enders = { [';cond'] = 'cond:' },
            opens = { ['cond:'] = true, ['code:'] = true },
            -- `by X` / `buildby X` / `by: X` NAME the builder or doer X (cross.fs:3333 / 3495 / 3099, each `Ghost` /
            -- `ghost` the next word): a definer there defines nothing. `buildby Variable` / `by Variable` defined
            -- `by` and `Builder` and swallowed the real `Builder AUser` (CART-2238)
            refparsers = { by = true, buildby = true, ['by:'] = true },
        },
    },
}
--- the dialect `name` with the options `on` (a set of option names) merged in; memoized per (name, options)
local DIALECT_MEMO = {}
function M.dialect_with(name, on)
    local base = M.DIALECTS[name]
    if not (base and on and next(on)) then return base end
    local keys = {}
    for k, v in pairs(on) do if v then keys[#keys + 1] = k end end
    if #keys == 0 then return base end
    table.sort(keys)
    local mk = name .. '\0' .. table.concat(keys, ',')
    if DIALECT_MEMO[mk] then return DIALECT_MEMO[mk] end
    local d = setmetatable({}, { __index = base })
    for _, k in ipairs(keys) do
        local o = (M.DIALECT_OPTIONS[name] or {})[k]
        assert(o, ('tokens: no dialect option %q for %s'):format(k, name))
        for field, add in pairs(o) do
            local t = {}
            for kk, vv in pairs(d[field] or {}) do t[kk] = vv end
            for kk, vv in pairs(add) do t[kk] = vv end
            d[field] = t
        end
    end
    DIALECT_MEMO[mk] = d
    return d
end

M.ext_dialect = {}
for dname, d in pairs(M.DIALECTS) do
    for e in pairs(d.exts) do M.ext_dialect[e] = dname end
end

-- longest extension wins: name.ps.src is postscript-source, not ".src"
local function dialect_of(name)
    local two = name:match('%.([^%.]+%.[^%.]+)$')
    if two and M.ext_dialect[two:lower()] then
        return M.ext_dialect[two:lower()]
    end
    local one = name:match('%.([^%.]+)$')
    return one and M.ext_dialect[one:lower()]
end

--- Which dialect (if any) claims this filename. Exposed because the tree-sitter
--- provider's file walk asks it: ONE walk then classifies BOTH providers' file
--- sets, and ours inherits that walk's exclusions (vendored dirs, the
--- config.exclude names, the symlink rules) instead of rolling its own.
M.dialect_of = dialect_of

--- THE PROVIDER FOR A ROOT — one rule for every host (CART-1608). A root whose
--- walk finds dialect files and NO tree-sitter files opens through this
--- provider; a MIXED root opens as tree-sitter and leaves the dialect files out
--- (the caller discloses how many). The rule used to live only in the editor
--- open (init.lua), so mcpserve and cache.graph folded a pure Forth /
--- PostScript / AGC root to an EMPTY tree-sitter graph and served "0 nodes".
--- -> 'tokens', tokfiles | 'treesitter', nil, n_dialect_files_left_out, tsfiles
--- (tsfiles: the walk's tree-sitter list, so a caller need not walk twice)
function M.choose(root, subdirs)
    local tsfiles, _, tokfiles = require('cartograph.providers.treesitter').list_files(root, subdirs)
    if #tokfiles > 0 and #tsfiles == 0 then return 'tokens', tokfiles end
    return 'treesitter', nil, #tokfiles, tsfiles
end

-- ── tokenizers ─────────────────────────────────────────────────────────
-- Both return { {t=, l=, c=}, ... } (0-based line, byte col). Comments
-- and string CONTENTS are dropped here; stack-effect comments are a v2
-- concern and will hang off the def site, not the token stream.

-- ★ A WORD NAMED, NOT A COMMENT (CART-2235): the token after a ticker, an eater or `:` is a word NAME taken raw,
-- so `' .(` ticks the word `.(` (searchordertest.fs read it as an unclosed comment and lost 50 lines), `postpone \`
-- compiles `\` (the rest of the line is not a comment) and `: c"dup"` defines the word `c"dup"` (no string opens).
-- Only `:` among the definers: the others are also COMPILED inside colon bodies, where `Constant ( label )` is a
-- comment (gforth's m68k assembler), and the token reader does not know the state.
-- `dialect` is the file's dialect (its tickers and eaters); without one nothing is raw.
local function forth_tokens(src, dialect)
    local out, l = {}, 0
    local tk, ea = dialect and dialect.tickers or {}, dialect and dialect.eaters or {}
    local parens = {} -- first ( … ) comment per line: l -> {c=, text=}
    local incomment = false -- an unclosed ( … comment spans lines
    local opentext -- the paren record still accumulating text
    for line in (src .. '\n'):gmatch('(.-)\n') do
        local c = 1
        if incomment then
            local close = line:find(')', 1, true)
            if close then
                incomment = false
                if opentext then
                    opentext.text = opentext.text .. ' '
                        .. line:sub(1, close - 1)
                    opentext = nil
                end
                c = close + 1
            else
                if opentext then
                    opentext.text = opentext.text .. ' ' .. line
                end
                c = #line + 1
            end
        end
        while true do
            local s, e = line:find('%S+', c)
            if not s then break end
            local t = line:sub(s, e)
            local prev = out[#out]
            local pk = prev and prev.l == l and prev.t:lower()
            -- (a raw token never makes the next one raw: in `: '    ( "name" -- xt )` the name is the tick word and
            -- what follows it is a comment again)
            if pk and not prev.raw and (tk[pk] or ea[pk] or pk == ':') then
                out[#out + 1] = { t = t, l = l, c = s - 1, raw = true }
                c = e + 1
                goto continue
            end
            -- \ comments to EOL — and so do gforth's \G doc comments
            if t == '\\' or t:lower() == '\\g' then break end
            if t == '(' or t == '.(' then
                local close = line:find(')', e + 1, true)
                local rec
                if t == '(' and not parens[l] then
                    rec = { c = s - 1,
                        text = line:sub(e + 1, (close or #line + 1) - 1) }
                    parens[l] = rec
                end
                if not close then
                    incomment = true
                    opentext = rec
                    break
                end
                c = close + 1
            elseif #t > 1 and t:sub(-1) == '"' and not t:match("^'.$") then
                -- (not gforth's char literal `'"`, the `'x` form: CART-2237)
                -- s" ." c" abort" s\" …: string runs to the next "
                local close = line:find('"', e + 1, true)
                out[#out + 1] = { t = t, l = l, c = s - 1 }
                if not close then break end
                c = close + 1
            else
                out[#out + 1] = { t = t, l = l, c = s - 1 }
                c = e + 1
            end
            ::continue::
        end
        l = l + 1
    end
    return out, parens
end

-- declared stack effect: the community's own summary format, extracted
-- as a DECLARED contract (documentation tier — v3's checker will derive
-- effects and grade these). `n1 n2 -- n3` parses to ins/outs; anything
-- fancier (compilation/run-time double effects) keeps the raw text only
-- — never guessed at.
local function parse_effect(text)
    text = text:match('^%s*(.-)%s*$')
    if text == '' then return nil end
    local eff = { raw = text }
    local seps = 0
    for w in text:gmatch('%S+') do
        if w == '--' then seps = seps + 1 end
    end
    if seps == 1 and not text:find('[;:]') then
        local ins, outs, after = {}, {}, false
        for w in text:gmatch('%S+') do
            if w == '--' then after = true
            elseif after then outs[#outs + 1] = w
            else ins[#ins + 1] = w end
        end
        eff.ins, eff.outs = ins, outs
    end
    return eff
end

-- AGC: one record per code line, fields by VISUAL column (see DIALECTS.agc).
-- { l, label = tok?, op = tok?, args = { tok, ... }, inc = path? }
-- tok = { t, c, col }: `c` is the byte offset in the raw line (what a range
-- points at); the field decision uses `col`, the tab-expanded column.
local function agc_lines(src)
    local out, l = {}, 0
    for line in (src .. '\n'):gmatch('(.-)\n') do
        local hash = line:find('#', 1, true)
        local code = hash and line:sub(1, hash - 1) or line
        if code:sub(1, 1) == '$' then
            local path = code:match('^%$(%S+)')
            if path then out[#out + 1] = { l = l, inc = path, c = 0 } end
        elseif code:find('%S') then
            local toks, col, i = {}, 0, 1
            while i <= #code do
                local ch = code:sub(i, i)
                if ch == '\t' then col = col + 8 - col % 8; i = i + 1
                elseif ch == ' ' or ch == '\r' then col = col + 1; i = i + 1
                else
                    local s, e = code:find('^[^ \t\r]+', i)
                    toks[#toks + 1] = { t = code:sub(s, e), c = s - 1, col = col }
                    col = col + (e - s + 1)
                    i = e + 1
                end
            end
            local rec, k = { l = l, args = {} }, 1
            -- margin annotations: a relative location (`+3`, `-21D`) left of the opcode,
            -- at ANY margin column including 0 (`-1  ADS  ADDRWD`): never a label
            if toks[1] and toks[1].col == 0 and not toks[1].t:match('^[+-]%d+D?$') then rec.label = toks[1]; k = 2 end
            while toks[k] and toks[k].col < 15 and toks[k].t:match('^[+-]%d+D?$') do k = k + 1 end
            if toks[k] and toks[k].col < 24 then rec.op = toks[k]; k = k + 1
            end -- else operand column only: agc_ops decides (`S2GETUM  GETUM`)
            for j = k, #toks do rec.args[#rec.args + 1] = toks[j] end
            out[#out + 1] = rec
        end
        l = l + 1
    end
    return out
end

-- an operand token that names nothing: numbers, relative locations, scale
-- factors (`B-3`, `E-2`, `B+1*`), and the assembler's own `$$/P40` tags
local function agc_literal(t)
    return t:match('^[+-]?%d') or t:match('^[+-]?%.%d') or t:match('^[+-]$')
        or t:match('^[BE][+-]?%d+%*?$') or t:sub(1, 1) == '$'
end

-- does control run off the end of a code label's body into the next label?
-- `last` is the body's last INSTRUCTION record (nil: the label holds none)
local function agc_falls(dialect, last)
    if not last then return true end
    if dialect.jumps[last.op.t] then return false end
    if last.op.t == 'TC' and last.args[1] and last.args[1].t == 'Q' then return false end
    for _, a in ipairs(last.args) do -- a packed second interpretive opcode (`DLOAD GOTO`)
        if dialect.jumps[a.t] then return false end
    end
    return true
end

local function ps_tokens(src)
    local out, l = {}, 0
    local instr, depth = false, 0 -- (…) strings NEST in PostScript
    for line in (src .. '\n'):gmatch('(.-)\n') do
        local i, len = 1, #line
        while i <= len do
            local ch = line:sub(i, i)
            if instr then
                if ch == '(' then depth = depth + 1
                elseif ch == ')' then
                    depth = depth - 1
                    if depth == 0 then instr = false end
                elseif ch == '\\' then i = i + 1 end
                i = i + 1
            elseif ch == '%' then
                break -- comment to EOL (incl. %% DSC lines)
            elseif ch == '(' then
                instr, depth = true, 1
                i = i + 1
            elseif ch == '<' and line:sub(i + 1, i + 1) ~= '<' then
                local close = line:find('>', i + 1, true) -- hex string
                i = close and close + 1 or len + 1
            elseif ch:match('%s') then
                i = i + 1
            elseif ch == '{' or ch == '}' or ch == '[' or ch == ']' then
                out[#out + 1] = { t = ch, l = l, c = i - 1 }
                i = i + 1
            elseif line:sub(i, i + 1) == '<<' or line:sub(i, i + 1) == '>>' then
                out[#out + 1] = { t = line:sub(i, i + 1), l = l, c = i - 1 }
                i = i + 2
            else
                -- a name runs to the next delimiter; /name keeps its slash
                local j = ch == '/' and i + 1 or i
                local k = j
                while k <= len
                    and not line:sub(k, k):match('[%s%(%)<>{}%[%]/%%]') do
                    k = k + 1
                end
                if k > j then
                    out[#out + 1] = { t = line:sub(i, k - 1), l = l, c = i - 1 }
                    i = k
                else
                    i = i + 1 -- lone delimiter-ish char: skip
                end
            end
        end
        l = l + 1
    end
    return out
end

local function is_forth_number(t)
    return t:match('^%-?%d[%d%.,]*$') or t:match('^%$%-?%x+$')
        or t:match('^#%-?%d+$') or t:match('^%%[01]+$')
        or t:match("^'.'$") or t:match("^'.$") -- (`'x` without the closing quote is a char too, gforth; CART-2237)
end

local function is_ps_number(t)
    return t:match('^%-?[%d%.]+$') or t:match('^%-?%d+%.%d*[eE]') ~= nil
        or t:match('^%d+#%x+$')
end

-- ── the positional checker (v3) ────────────────────────────────────────
-- Derive each colon def's data-stack arity by composing its body left to
-- right (the Wasm-validation shape: track current height h and deepest
-- reach low; a callee (p,q) does h-=p, low=min, h+=q; the word's effect
-- is (-low, h-low)). Callees contribute their DECLARED effects — modular
-- checking, no fixpoint — with a builtin table for primitives the corpus
-- defines below .fs level. Everything beyond the model BAILS with a
-- reason code (the hedge-reason discipline): loops, return-stack
-- juggling, execute/evaluate, fp literals, unbalanced IF joins. Factor
-- proves combinator inference is possible; it costs macro expansion —
-- deliberately out of scope, quotations stay honest bails.

-- data-stack arities for core primitives (Forth-2012 core; the corpus
-- can't declare these — gforth's live in Vmgen's prim, not .fs)
local FORTH_FX = {
    dup = { 1, 2 }, drop = { 1, 0 }, swap = { 2, 2 }, over = { 2, 3 },
    rot = { 3, 3 }, ['-rot'] = { 3, 3 }, nip = { 2, 1 }, tuck = { 2, 3 },
    ['2dup'] = { 2, 4 }, ['2drop'] = { 2, 0 }, ['2swap'] = { 4, 4 },
    ['2over'] = { 4, 6 }, ['2nip'] = { 4, 2 },
    ['+'] = { 2, 1 }, ['-'] = { 2, 1 }, ['*'] = { 2, 1 }, ['/'] = { 2, 1 },
    mod = { 2, 1 }, ['/mod'] = { 2, 2 }, ['*/'] = { 3, 1 },
    ['*/mod'] = { 3, 2 }, ['um*'] = { 2, 2 }, ['um/mod'] = { 3, 2 },
    ['m*'] = { 2, 2 }, ['fm/mod'] = { 3, 2 }, ['sm/rem'] = { 3, 2 },
    ['and'] = { 2, 1 }, ['or'] = { 2, 1 }, xor = { 2, 1 },
    lshift = { 2, 1 }, rshift = { 2, 1 }, min = { 2, 1 }, max = { 2, 1 },
    ['1+'] = { 1, 1 }, ['1-'] = { 1, 1 }, ['2+'] = { 1, 1 },
    ['2-'] = { 1, 1 }, ['2*'] = { 1, 1 }, ['2/'] = { 1, 1 },
    negate = { 1, 1 }, invert = { 1, 1 }, abs = { 1, 1 },
    ['='] = { 2, 1 }, ['<>'] = { 2, 1 }, ['<'] = { 2, 1 },
    ['>'] = { 2, 1 }, ['u<'] = { 2, 1 }, ['u>'] = { 2, 1 },
    ['<='] = { 2, 1 }, ['>='] = { 2, 1 }, ['0='] = { 1, 1 },
    ['0<'] = { 1, 1 }, ['0>'] = { 1, 1 }, ['0<>'] = { 1, 1 },
    ['@'] = { 1, 1 }, ['!'] = { 2, 0 }, ['c@'] = { 1, 1 },
    ['c!'] = { 2, 0 }, ['w@'] = { 1, 1 }, ['w!'] = { 2, 0 },
    ['2@'] = { 1, 2 }, ['2!'] = { 3, 0 }, ['+!'] = { 2, 0 },
    ['.'] = { 1, 0 }, ['u.'] = { 1, 0 }, emit = { 1, 0 }, cr = { 0, 0 },
    space = { 0, 0 }, spaces = { 1, 0 }, type = { 2, 0 },
    count = { 1, 2 }, bl = { 0, 1 }, ['true'] = { 0, 1 },
    ['false'] = { 0, 1 }, depth = { 0, 1 }, here = { 0, 1 },
    allot = { 1, 0 }, [','] = { 1, 0 }, ['c,'] = { 1, 0 },
    cells = { 1, 1 }, ['cell+'] = { 1, 1 }, chars = { 1, 1 },
    ['char+'] = { 1, 1 }, aligned = { 1, 1 }, cell = { 0, 1 },
    move = { 3, 0 }, fill = { 3, 0 }, erase = { 2, 0 },
    compare = { 4, 1 }, ['s='] = { 4, 1 },
}
-- beyond the arity model: bail, with the reason as the code
local FORTH_BAIL = {
    ['begin'] = 'loop', ['until'] = 'loop', ['while'] = 'loop',
    ['repeat'] = 'loop', ['again'] = 'loop', ['do'] = 'loop',
    ['?do'] = 'loop', ['loop'] = 'loop', ['+loop'] = 'loop',
    leave = 'loop', unloop = 'loop', i = 'loop', j = 'loop',
    ['>r'] = 'rstack', ['r>'] = 'rstack', ['r@'] = 'rstack',
    ['2>r'] = 'rstack', ['2r>'] = 'rstack', ['2r@'] = 'rstack',
    ['rdrop'] = 'rstack',
    execute = 'execute', evaluate = 'execute', perform = 'execute',
    ['catch'] = 'exception', throw = 'exception', abort = 'exception',
    exit = 'early-exit', ['?dup'] = 'conditional-push',
    ['case'] = 'case', ['does>'] = 'does', postpone = 'immediate',
    ['['] = 'immediate', [']'] = 'immediate', immediate = 'immediate',
    recurse = 'recurse', ['{:'] = 'locals', ['{'] = 'locals',
    pick = 'computed-depth', roll = 'computed-depth',
}

local function is_fp_literal(t)
    return t:match('^%-?%d[%d%.]*[eE][%-+]?%d*$') ~= nil
end

-- effect of one body token; returns p, q | nil, bailreason
local function forth_token_fx(t, bind, file, line)
    local key = t:lower()
    local bail = FORTH_BAIL[key]
    if bail then return nil, bail end
    if is_fp_literal(t) then return nil, 'fpstack' end
    if is_forth_number(t) then return 0, 1 end
    if t:sub(-1) == '"' then
        local k2 = key
        if k2 == 's"' or k2 == 's\\"' then return 0, 2 end
        if k2 == 'c"' then return 0, 1 end
        if k2 == '."' then return 0, 0 end
        if k2 == 'abort"' then return 1, 0 end
        return nil, 'string-word'
    end
    local fx = FORTH_FX[key]
    if fx then return fx[1], fx[2] end
    local node, amb = bind(key, file, line)
    if amb then return nil, 'callee-ambiguous' end
    if node then
        if node.kind == 'var' then return 0, 1 end -- addr/value push
        local e = node.effect
        if e and e.ins then return #e.ins, #e.outs end
        return nil, 'callee-undeclared'
    end
    return nil, 'callee-unknown'
end

-- derive a body slice; returns {ins,outs} | nil, reason
local function derive_effect(toks, s, e, dialect, bind, file)
    local h, low = 0, 0
    local frames = {}
    local i = s
    while i <= e do
        local tk = toks[i]
        local key = tk.t:lower()
        if key == 'if' then
            h = h - 1
            if h < low then low = h end
            frames[#frames + 1] = { h = h, arm = nil }
        elseif key == 'else' then
            local f = frames[#frames]
            if not f then return nil, 'if-join' end
            f.arm = h
            h = f.h
        elseif key == 'then' or key == 'endif' then
            local f = table.remove(frames)
            if not f then return nil, 'if-join' end
            -- both arms (or arm and fallthrough) must agree on net
            local other = f.arm ~= nil and f.arm or f.h
            if h ~= other then return nil, 'if-join' end
        elseif FORTH_BAIL[key] then
            -- checked before tickers: postpone is a ticker for reference
            -- extraction but compile-time for stack semantics
            return nil, FORTH_BAIL[key]
        elseif dialect.tickers[key] or dialect.eaters[key] then
            h = h + 1 -- pushes an xt / char
            i = i + 1 -- and consumes the next token from the source
        elseif dialect.writers[key] then
            h = h - 1
            if h < low then low = h end
            i = i + 1
        elseif dialect.imports[key] then
            i = i + 1 -- include path: no stack effect
        else
            local p, q = forth_token_fx(tk.t, bind, file, tk.l)
            if not p then return nil, q end
            h = h - p
            if h < low then low = h end
            h = h + q
        end
        i = i + 1
    end
    if #frames > 0 then return nil, 'if-join' end
    -- low<0 guard: LuaJIT's -0 is a float and poisons snapshots
    return { ins = low < 0 and -low or 0, outs = h - low }
end

-- ── extraction ─────────────────────────────────────────────────────────

function M.extract(root, opts)
    local uv = vim.uv or vim.loop
    local data = { schema = 1, root = root, provider = 'tokens', pos_base = require('cartograph.at').BASE,
        capabilities = { calls = 'aggregated' },
        nodes = {}, edges = {}, calls = {}, stamps = {} }
    local nodes, edges, calls = data.nodes, data.edges, data.calls
    local abs = (opts and opts.abs) or function (f) return root .. '/' .. f end
    -- WHERE BYTES COME FROM, as ts.extract threads it (CART-2286): the walk, the reads and the stamps go through the
    -- caller's stack (a spec or a live one; the disk by default), and the graph records it (CART-2282)
    local tp = opts and opts.transport
    if tp and not tp.read then tp = transport.build(tp) end
    tp = tp or transport
    data.transport = require('cartograph.source').recordable(opts and opts.transport)
    -- (the dialect options in force, CART-2183: the caller's, else config's; recorded on the graph)
    local dopts = (opts and opts.dialect_options) or require('cartograph.config').token_dialect_options or {}
    if next(dopts) then data.dialect_options = dopts end

    -- file discovery (or an explicit list, mirroring ts.extract)
    local files = opts and opts.files
    if not files then
        files = {}
        local function scan(dir, rel)
            for name, ty in tp.dir(dir) do
                if name:sub(1, 1) ~= '.' then
                    local r = rel and (rel .. '/' .. name) or name
                    if ty == 'directory' then
                        scan(dir .. '/' .. name, r)
                    else
                        if dialect_of(name) then
                            files[#files + 1] = r
                        end
                    end
                end
            end
        end
        scan(root)
        table.sort(files)
    end

    local fileset = {}
    for _, f in ipairs(files) do fileset[f] = true end

    -- per-file: defs (in token order), mentions, imports
    local roster = {}       -- key -> { def node, ... } in discovery order
    local perfile = {}      -- file -> { defs = {..}, mentions = {..} }

    local idseen = {}
    -- (CART-2181: the search-order walk's inputs — the definer word behind each def, the xt-form aliases, and whether
    -- the corpus mints a second wordlist at all; side tables, never on a node, so a corpus that mints none is unchanged)
    local defkey, xtalias, mints = {}, {}, false
    local order = require 'cartograph.providers.forthorder'
    local function add_def(file, name, kind, l, c, el, dialect)
        local id = ('%s::%s@%d'):format(file, name, l)
        -- same-name defs on one line must not alias (validator: dup-id)
        if idseen[id] then
            local k = 2
            while idseen[id .. '~' .. k] do k = k + 1 end
            id = id .. '~' .. k
        end
        idseen[id] = true
        local node = { id = id, name = name, kind = kind, file = file,
            order = l, range = { start = { line = l, char = c },
                ['end'] = { line = el or l, char = 0 } } }
        nodes[#nodes + 1] = node
        local key = dialect.ci and name:lower() or name
        roster[key] = roster[key] or {}
        table.insert(roster[key], node)
        table.insert(perfile[file].defs, node)
        return node
    end

    local agc_ops, agc_pending = {}, {} -- AGC opcode vocabulary (derived) and held operands
    local agc_fall = {} -- AGC code labels that run off their end into the next: { pf, from, to, l, c }

    for _, file in ipairs(files) do
        local src = (tp.read(abs(file)))
        -- (src kept for the search-order pass below: ONE read per file, through the stack — CART-2286)
        perfile[file] = { defs = {}, mentions = {}, imports = {}, spans = {}, src = src }
        nodes[#nodes + 1] = { id = file, name = file, kind = 'module',
            file = file, order = -1,
            range = { start = { line = 0, char = 0 },
                ['end'] = { line = 0, char = 0 } } }
        local s = tp.stamp(abs(file))
        if s then data.stamps[file] = s end
        if src then
            local dname = dialect_of(file)
            local dialect = M.dialect_with(dname, dopts[dname])
            local pf = perfile[file]
            pf.dialect = dialect
            if dialect.agc then
                -- ── AGC: column-0 labels; a code label's range runs to the next ──
                -- Operands are HELD (agc_pending), not mentioned yet: whether `CLEAR`
                -- in `VLOAD CLEAR` is an operand or the second packed interpretive
                -- opcode needs the whole corpus's opcode vocabulary and label roster.
                local open      -- the code label whose range is open
                local owner     -- the data label whose unlabelled data lines follow it (a table's rows)
                local bare      -- a bare `X EQUALS`: X is the address of the NEXT word
                local last_ins  -- the last INSTRUCTION in open's body (a parameter word is data)
                for _, r in ipairs(agc_lines(src)) do
                    if r.inc then
                        pf.imports[#pf.imports + 1] = { path = r.inc, l = r.l, c = r.c }
                    else
                        local op = r.op and r.op.t
                        if op then agc_ops[op] = true end
                        local isdata = op and dialect.data_ops[op]
                        local node
                        if r.label then
                            if bare then
                                -- the next word HAS a label: the bare EQUALS is an alias of it
                                bare.agc_alias = true
                                agc_pending[#agc_pending + 1] = { pf = pf, name = r.label.t, l = r.l,
                                    c = r.label.c, from = bare.id, alias = true }
                            end
                            local kind = isdata and 'var' or 'function'
                            node = add_def(file, r.label.t, kind, r.l, r.label.c, nil, dialect)
                            if kind == 'function' then
                                if open then
                                    open.range['end'].line = math.max(open.order, r.l - 1)
                                    if agc_falls(dialect, last_ins) then
                                        agc_fall[#agc_fall + 1] = { pf = pf, from = open, to = node,
                                            l = r.l, c = r.label.c }
                                    end
                                end
                                open, owner, last_ins = node, nil, nil
                            else
                                owner = node
                            end
                        end
                        bare = (node and node.kind == 'var' and (op == 'EQUALS' or op == '=')
                            and #r.args == 0) and node or nil
                        if op and not isdata then last_ins = r; owner = nil end -- an instruction ends a data run
                        -- `X = Y` / `X EQUALS Y` with ONE symbolic operand is an ALIAS: the assembler
                        -- gives X Y's address. `X = Y +2` is address ARITHMETIC — X is not Y.
                        local alias = node and node.kind == 'var' and (op == 'EQUALS' or op == '=')
                            and #r.args == 1 and not agc_literal(r.args[1].t)
                        if alias then node.agc_alias = true end
                        -- a data line's operands are its own label's, or its table's (`X ADRES Y`)
                        local from = owner or open
                        for _, a in ipairs(r.args) do
                            if not agc_literal(a.t) then
                                agc_pending[#agc_pending + 1] = { pf = pf, name = a.t, l = r.l,
                                    c = a.c, from = from and from.id, alias = alias or nil }
                            end
                        end
                    end
                end
                if open then open.range['end'].line = math.max(open.order, select(2, src:gsub('\n', '')) - 1) end
            elseif dialect.ps then
                -- ── PostScript: /name {…} def | /name … def ──
                local toks = ps_tokens(src)
                local i, ndef = 1, nil
                local opendefs = {} -- named procs by token span
                local depth = 0 -- only top-level /name … def DEFINES;
                -- /x exch def inside a body is a proc-LOCAL (suppressed
                -- below), never a node — the roster must not learn 'x'
                while i <= #toks do
                    local tk = toks[i]
                    local t = tk.t
                    if t == '{' then depth = depth + 1
                    elseif t == '}' then depth = depth - 1
                    end
                    if depth == 0 and t:sub(1, 1) == '/' and #t > 1 then
                        local nm = t:sub(2)
                        -- find the matching def for this literal
                        local j, d2 = i + 1, 0
                        local isproc = toks[i + 1] and toks[i + 1].t == '{'
                        while j <= #toks do
                            local u = toks[j].t
                            if u == '{' then d2 = d2 + 1
                            elseif u == '}' then d2 = d2 - 1
                            elseif d2 == 0 and u == 'def' then break
                            elseif d2 == 0 and u:sub(1, 1) == '/' and #u > 1 then
                                j = nil; break -- next literal first: no def
                            end
                            j = j + 1
                        end
                        if j and j <= #toks then
                            local node = add_def(file, nm,
                                isproc and 'function' or 'var',
                                tk.l, tk.c, toks[j].l, dialect)
                            if isproc then
                                opendefs[#opendefs + 1] =
                                    { node = node, s = i + 1, e = j,
                                        locals = {} }
                            end
                            ndef = j -- mentions between i and j belong here
                            _ = ndef
                        end
                    end
                    i = i + 1
                end
                -- locals: /x … def INSIDE a proc body binds locally —
                -- suppress those names within that proc (boundness lite)
                for _, od in ipairs(opendefs) do
                    for k = od.s, od.e do
                        local u = toks[k].t
                        if u:sub(1, 1) == '/' and #u > 1 then
                            od.locals[u:sub(2)] = true
                        end
                    end
                end
                -- mentions: bare names, attributed to the innermost
                -- enclosing named proc (token-span containment)
                for k, tk2 in ipairs(toks) do
                    local t2 = tk2.t
                    if t2:sub(1, 1) ~= '/' and t2 ~= '{' and t2 ~= '}'
                        and t2 ~= '[' and t2 ~= ']' and t2 ~= '<<'
                        and t2 ~= '>>' and not is_ps_number(t2) then
                        local from, best
                        for _, od in ipairs(opendefs) do
                            if k > od.s and k < od.e
                                and (not best or od.s > best.s) then
                                best = od
                            end
                        end
                        if best and best.locals[t2] then goto skip end
                        from = best and best.node
                        pf.mentions[#pf.mentions + 1] =
                            { name = t2, l = tk2.l, c = tk2.c,
                                from = from and from.id }
                        ::skip::
                    end
                end
            else
                -- ── Forth: definer tables + a colon-def range stack ──
                local toks, parens = forth_tokens(src, dialect)
                local open -- the current : … ; definition
                local i = 1
                -- the walk's op stream, in token order (flat: code, arg): 1 mention (index), 2 def (index),
                -- 3 ender, 4 import (index), 5 number (its text), 6 a string word (its key)
                local ops = {}
                pf.ops = ops
                local function mention(rec)
                    local ms = pf.mentions
                    ms[#ms + 1] = rec
                    ops[#ops + 1] = 1; ops[#ops + 1] = #ms
                    if order.mints(dialect.ci and rec.name:lower() or rec.name) then mints = true end
                end
                while i <= #toks do
                    local tk = toks[i]
                    local key = tk.t:lower()
                    local kind = dialect.definers[key]
                    -- (a definer NAMED, not run: `[IFDEF] Label` tests whether Label exists — cross.fs's
                    -- `[IFDEF] Label : Label … ; [THEN]` lost its colon def to a Label read as a definer, CART-2183)
                    -- Only the REAL argument: on the same line (gforth's `\g` comments out the rest of a line, a
                    -- `TESTING [DEFINED] [UNDEFINED]` heading ends one), and not a refparser that is itself ticked
                    -- (`' [defined] alias defined` defines `defined`)
                    local rp = i > 1 and toks[i - 1]
                    if kind and rp and dialect.refparsers and dialect.refparsers[rp.t:lower()] and rp.l == tk.l
                        and not (i > 2 and dialect.tickers[toks[i - 2].t:lower()]) then kind = nil end
                    if kind and toks[i + 1] then
                        local nm = toks[i + 1].t
                        local node = add_def(file, nm, kind, toks[i + 1].l,
                            toks[i + 1].c, nil, dialect)
                        defkey[node] = key
                        if order.mints(key) then mints = true end
                        ops[#ops + 1] = 2; ops[#ops + 1] = #pf.defs
                        -- declared stack effect: the ( … ) right after
                        -- the name; ins double as params (arity for free)
                        local pc = parens[toks[i + 1].l]
                        if pc and pc.c > toks[i + 1].c then
                            local eff = parse_effect(pc.text)
                            if eff then
                                node.effect = eff
                                if kind == 'function' and eff.ins then
                                    node.params = eff.ins
                                end
                            end
                        end
                        if dialect.opens and dialect.opens[key] then
                            if open then
                                open.node.range['end'].line = tk.l
                                if open.sidx then
                                    pf.spans[#pf.spans + 1] = { node = open.node,
                                        s = open.sidx, e = i - 1 }
                                end
                            end
                            open = { node = node, opener = key,
                                sidx = key == ':' and (i + 2) or nil }
                        end
                        -- ★ TWO ALIAS FORMS SHARE ONE WORD (CART-2180). gforth's `xt ALIAS name` takes its TARGET
                        -- BEFORE, as an execution token (`' special? ALIAS special>?`), and only the name after; read
                        -- as two names it swallowed the next token (sim.fs lost the `: dotable` after an ALIAS line).
                        -- Open Firmware's `alias new old` is SYNONYM-shaped. The ticked word right before decides:
                        -- measured, gforth writes 301 ticked forms, Open Firmware 0 of its 495
                        local x, tick = toks[i - 1], toks[i - 2]
                        local xt_form = key == 'alias' and x and tick and dialect.tickers[tick.t:lower()]
                        if xt_form then
                            xtalias[node] = true
                            mention({ name = x.t, l = x.l, c = x.c, from = node.id, ref = true })
                        elseif key == 'synonym' or key == 'alias' then
                            -- SYNONYM new old / alias new old: old is a mention
                            if toks[i + 2] then
                                mention({ name = toks[i + 2].t, l = toks[i + 2].l,
                                        c = toks[i + 2].c, from = node.id, ref = true })
                                i = i + 1
                            end
                        end
                        i = i + 2
                    elseif dialect.enders[key] then
                        ops[#ops + 1] = 3; ops[#ops + 1] = false
                        if open then
                            open.node.range['end'].line = tk.l
                            if open.sidx then
                                pf.spans[#pf.spans + 1] = { node = open.node,
                                    s = open.sidx, e = i - 1 }
                            end
                            open = nil
                        end
                        i = i + 1
                    elseif dialect.imports[key] and toks[i + 1] then
                        -- position kept: the load-order walk interleaves
                        -- includes with defs and mentions in source order
                        pf.imports[#pf.imports + 1] =
                            { path = toks[i + 1].t, l = tk.l, c = tk.c }
                        ops[#ops + 1] = 4; ops[#ops + 1] = #pf.imports
                        i = i + 2
                    elseif dialect.eaters[key] and toks[i + 1] then
                        ops[#ops + 1] = 5; ops[#ops + 1] = false
                        i = i + 2 -- char X / [char] X: X is data
                    elseif dialect.tickers[key] and toks[i + 1] then
                        local nx = toks[i + 1]
                        mention({ name = nx.t, l = nx.l, c = nx.c,
                                from = open and open.node.id, tk = key })
                        i = i + 2
                    elseif dialect.writers[key] and toks[i + 1] then
                        local nx = toks[i + 1]
                        mention({ name = nx.t, l = nx.l, c = nx.c,
                                from = open and open.node.id, write = true, wr = key })
                        i = i + 2
                    else
                        -- punctuation IS identity in Forth (+! @ , are
                        -- words) — only numbers and string openers skip
                        if is_forth_number(tk.t) then
                            ops[#ops + 1] = 5; ops[#ops + 1] = tk.t
                        elseif tk.t:sub(-1) == '"' then
                            ops[#ops + 1] = 6; ops[#ops + 1] = key
                        else
                            -- (a refparser's argument is NAMED, not run: `[IFDEF] x`)
                            local named = rp and rp.l == tk.l and dialect.refparsers and dialect.refparsers[rp.t:lower()]
                            mention({ name = tk.t, l = tk.l, c = tk.c,
                                    from = open and open.node.id, ref = named or nil })
                        end
                        i = i + 1
                    end
                end
                if open then
                    open.node.range['end'].line =
                        toks[#toks] and toks[#toks].l or 0
                    if open.sidx then
                        pf.spans[#pf.spans + 1] = { node = open.node,
                            s = open.sidx, e = #toks }
                    end
                end
            end
        end
    end

    -- ── AGC operands -> mentions, now that the corpus is known ──
    -- An operand that is an OPCODE somewhere in the corpus and a label nowhere is
    -- the second packed interpretive opcode (`VLOAD CLEAR`), not a reference:
    -- the vocabulary is DERIVED from the opcode column, never a hand list. An
    -- index suffix (`VEX,1`) is stripped only when the exact name misses, so a
    -- label spelled with a comma (`S40.2,3`) still binds whole.
    for _, a in ipairs(agc_pending) do
        local name = a.name
        if not roster[name] then
            local base = name:match('^(.-),[12]$')
            if base and roster[base] then name = base end
        end
        if roster[name] or not agc_ops[name] then
            a.pf.mentions[#a.pf.mentions + 1] = { name = name, l = a.l, c = a.c, from = a.from, alias = a.alias }
        end
    end

    -- ── imports (Forth include/require/fload) ──
    local impEdge = {}
    local imported = {} -- files with an incoming import (root detection)
    -- (in FILE ORDER, not pairs(perfile): a hash walk made the import edges' order differ run to run — two extracts of
    -- one tree byte-different, edge order only; CART-2236, found by CART-2181's byte-identity check)
    for _, file in ipairs(files) do
        local pf = perfile[file]
        for _, imp in ipairs(pf and pf.imports or {}) do
            local path = imp.path
            local dir = file:match('^(.*)/[^/]*$')
            local cand = dir and (dir .. '/' .. path) or path
            -- normalize ./ and ../
            local parts = {}
            for seg in cand:gmatch('[^/]+') do
                if seg == '..' then parts[#parts] = nil
                elseif seg ~= '.' then parts[#parts + 1] = seg end
            end
            cand = table.concat(parts, '/')
            local target = fileset[cand] and cand
                or fileset[path] and path or nil
            if target and target ~= file then
                imp.to = target
                imported[target] = true
                local k = file .. '\31' .. target
                if not impEdge[k] then
                    impEdge[k] = true
                    edges[#edges + 1] =
                        { from = file, to = target, kind = 'import' }
                end
            end
        end
    end

    -- ── the load-order walk ──
    -- Forth's loader semantics, made static: from each root (a file no
    -- one imports), DFS the include graph in SOURCE ORDER threading the
    -- dictionary — later defs shadow earlier ones, include/require load
    -- once (visited set; a real `include` reloads, approximated as once
    -- and disclosed here). A mention of a MULTI-FILE-ambiguous name
    -- binds to the dictionary top at its (file, line) in that walk; if
    -- every root that reaches the mention agrees on one target, the
    -- binding is a ~ edge — the walk is approximate (partial import
    -- graph, unevaluated [IF] includes), never `matched`. Disagreement
    -- or no coverage keeps the refusal. This is the census-priced cut:
    -- callee-ambiguous dominated the checker bails (2777 + 8448).
    local walkbind = {} -- file\31key\31line -> node | false (conflict)
    do
        -- names defined in more than one file: the only ones the walk
        -- must arbitrate (single-file chains already bind lexically)
        local ambkeys = {}
        for key, cands in pairs(roster) do
            local f1
            for _, n in ipairs(cands) do
                if not f1 then f1 = n.file
                elseif n.file ~= f1 then ambkeys[key] = true; break end
            end
        end
        -- per-file event streams, source order: defs, imports, and
        -- mentions of ambiguous names only (volume discipline)
        local events = {}
        for _, file in ipairs(files) do
            local pf = perfile[file]
            if pf.dialect and not pf.dialect.ps then
                local ev = {}
                for _, n in ipairs(pf.defs) do
                    ev[#ev + 1] = { l = n.order,
                        c = n.range.start.char, def = n,
                        key = pf.dialect.ci and n.name:lower() or n.name }
                end
                for _, imp in ipairs(pf.imports) do
                    if imp.to then
                        ev[#ev + 1] = { l = imp.l, c = imp.c, imp = imp.to }
                    end
                end
                for _, m in ipairs(pf.mentions) do
                    local key = pf.dialect.ci and m.name:lower() or m.name
                    if ambkeys[key] then
                        ev[#ev + 1] = { l = m.l, c = m.c, key = key, m = true }
                    end
                end
                table.sort(ev, function (a, b)
                    if a.l ~= b.l then return a.l < b.l end
                    return (a.c or 0) < (b.c or 0)
                end)
                events[file] = ev
            end
        end
        local roots = {}
        for _, file in ipairs(files) do
            if events[file] and not imported[file] then
                roots[#roots + 1] = file
            end
        end
        for _, root_f in ipairs(roots) do
            local dict, visited = {}, {}
            local function load(file)
                if visited[file] or not events[file] then return end
                visited[file] = true
                for _, ev in ipairs(events[file]) do
                    if ev.def then
                        dict[ev.key] = ev.def
                    elseif ev.imp then
                        load(ev.imp)
                    else
                        local t = dict[ev.key]
                        if t then
                            local wk = file .. '\31' .. ev.key
                                .. '\31' .. ev.l
                            local prev = walkbind[wk]
                            if prev == nil then
                                walkbind[wk] = t
                            elseif prev ~= t then
                                walkbind[wk] = false -- roots disagree
                            end
                        end
                    end
                end
            end
            load(root_f)
        end
    end

    -- ── the search-order walk (CART-2181) ──
    -- Only in a corpus that mints a second wordlist (forthorder.mints): there, every mention a root reaches gets a
    -- VERDICT — the def its search order finds, an external word, or why nothing was found. The flat walk above stays:
    -- it still decides the mentions the order walk leaves open (unreached, roots disagreeing, order unknown).
    local ow
    if mints then
        local roots = {}
        for _, file in ipairs(files) do
            if perfile[file].ops and not imported[file] then roots[#roots + 1] = file end
        end
        -- (CART-2232) a def the walk finds a derived defining word making: minted once per site, whichever roots
        -- reach it; the name's mention is retired (it is the def's site, not a use)
        local made = {}
        local function mkdef(file, mi, kind)
            local k = file .. '\31' .. mi
            if made[k] then return made[k] end
            local pf = perfile[file]
            local m = pf.mentions[mi]
            local node = add_def(file, m.name, kind, m.l, m.c, nil, pf.dialect)
            defkey[node] = 'derived'
            m.made = node
            made[k] = node
            return node
        end
        ow = order.walk({ perfile = perfile, roster = roster, defkey = defkey, xtalias = xtalias, roots = roots,
            mkdef = mkdef })
        for d, n in pairs(ow.nsp) do d.nsp = n end
        for d in pairs(ow.immediate) do d.immediate = true end
    end
    for _, file in ipairs(files) do perfile[file].ops = nil end

    -- ── resolution: literal names against the roster ──
    -- same-file nearest-preceding def = Forth's actual redefinition
    -- semantics (matched); same-file following def = forward use (~);
    -- unique elsewhere = ~ ; several files = a candidate set, refused.
    local refEdge, regEdge = {}, {}
    local unres, ambig = {}, {} -- (file:name) aggregation
    local alias_to, via_alias = {}, {} -- AGC: alias id -> the node its operand bound; mentions bound to an alias
    local function emit(from, node, m, inferred, file)
        if m.alias and from then alias_to[from] = node end
        if node.agc_alias then via_alias[#via_alias + 1] = { from = from, node = node, m = m, file = file } end
        local kind = node.kind == 'var' and 'use' or 'ref'
        local src_id = from or file
        local ek = src_id .. '\31' .. node.id .. '\31' .. kind
        local reg = not from
        local book = reg and regEdge or refEdge
        local e = book[ek]
        if not e then
            e = { from = src_id, to = node.id,
                kind = reg and 'reg' or kind, at = {}, atn = 0,
                inferred = inferred or nil,
                self = (src_id == node.id) or nil }
            book[ek] = e
            edges[#edges + 1] = e
        end
        if not inferred then e.inferred = nil end
        e.atn = e.atn + 1
        if e.atn <= MAX_AT then
            e.at[#e.at + 1] = { start = { line = m.l, char = m.c },
                ['end'] = { line = m.l, char = m.c + #m.name } }
        end
        return e
    end
    -- an unresolved word, aggregated per (file, name) — and, under the order walk, per (why, state) too
    local function unresolved(file, key, m, v)
        local uk = file .. '\31' .. key
        if v then uk = uk .. '\31' .. (v.why or '') .. '\31' .. (v.st or '') .. '\31' .. (v.assume or '') end
        local u = unres[uk]
        if not u then
            -- ★ EVERY OCCURRENCE, not a first line and a count (CART-2185): "where is this undefined word
            -- used" needs each file:line:col (loop-research S1 / S2 hand-scanned for them). `occ` is FLAT,
            -- line, col, line, col, … (graph positions), two numbers an occurrence — 80k on openfirmware. No
            -- `at` range table per record: on openfirmware's ~100k records it cost more than the occurrences
            u = { file = file, callee = m.name, n = 0, line = m.l, occ = {} }
            if v then
                -- (CART-2181) why the search order found nothing, and in which STATE (i interpret / c compile);
                -- a not-visible word names the wordlists that hold it and the order at its first occurrence.
                -- `assume`: the default decision the verdict rests on (D2 order-neutral; an external word placed
                -- in Forth), a marker for CART-2234
                u.why = v.why
                if v.st or v.holders then u.vis = { st = v.st, holders = v.holders, order = v.order } end
                u.assume = v.assume
            end
            unres[uk] = u
            calls[#calls + 1] = u
        end
        u.n = u.n + 1
        u.occ[#u.occ + 1] = m.l; u.occ[#u.occ + 1] = m.c
    end
    local EXT_V = { assume = 'order-neutral' }
    for _, file in ipairs(files) do
        local pf = perfile[file]
        local dialect = pf.dialect
        local fverd = ow and ow.verdict[file]
        for mi, m in ipairs(pf.mentions) do
            local key = (dialect and dialect.ci) and m.name:lower() or m.name
            local cands = roster[key]
            local v, fb
            if ow and dialect and dialect.definers then
                v = fverd and fverd[mi]
                if v == nil then fb = 'unwalked' elseif v == false then fb = 'roots-disagree'
                elseif v == 'host' then fb = 'forth-resident'
                elseif type(v) == 'table' and v.why == 'order-unknown' then fb = 'order-unknown' end
            end
            if fb then v = nil end
            if m.made then
                -- the site of a def a derived defining word made (CART-2232): not a use
            elseif v == 'ext' then
                unresolved(file, key, m, EXT_V)
            elseif type(v) == 'table' and v.why then
                if v.ext then
                    unresolved(file, key, m, { why = v.why, st = v.st, holders = v.holders, order = v.order,
                        assume = 'forth-resident' })
                else
                    unresolved(file, key, m, v)
                end
            elseif v then
                -- the search order's def; `matched` exactly when it is the lexical answer too (same file, nearest
                -- preceding), else ~
                if v.id ~= m.from then
                    local same
                    for _, n in ipairs(cands) do
                        if n.file == file and n.order <= m.l and (not same or n.order > same.order) then same = n end
                    end
                    emit(m.from, v, m, v ~= same, file)
                end
            elseif cands then
                -- same-file: nearest def at-or-before the mention line
                local same, fwd
                for _, n in ipairs(cands) do
                    if n.file == file then
                        if n.order <= m.l then
                            if not same or n.order > same.order then
                                same = n
                            end
                        elseif not fwd or n.order < fwd.order then
                            fwd = n
                        end
                    end
                end
                if same and same.id ~= m.from then
                    emit(m.from, same, m, false, file)
                elseif fwd and fwd.id ~= m.from then
                    emit(m.from, fwd, m, true, file)
                else
                    -- cross-file: count DEFINING FILES, not defs — one
                    -- file redefining a word is a chain, not ambiguity
                    local byfile, nfiles, last = {}, 0, nil
                    for _, n in ipairs(cands) do
                        if not byfile[n.file] then
                            byfile[n.file] = true
                            nfiles = nfiles + 1
                        end
                        last = n
                    end
                    if same then
                        -- only candidate was the mention's own def site
                    elseif nfiles == 1 then
                        emit(m.from, last, m, true, file)
                    elseif walkbind[file .. '\31' .. key .. '\31' .. m.l] then
                        -- every root's load order agrees on one def: ~
                        emit(m.from,
                            walkbind[file .. '\31' .. key .. '\31' .. m.l],
                            m, true, file)
                    else
                        local ak = file .. '\31' .. key .. (fb and ('\31' .. fb) or '')
                        local a = ambig[ak]
                        if not a then
                            -- (THE SHARED REFUSAL RECORD, CART-0689: `cands` ids capped at 8, `n` the true count — it
                            -- carried the whole uncapped NODE list and no `n`, so neither `truncated` nor `complete`
                            -- could be answered and the refusal-shadow / chain-continuation premises declined on it)
                            a = { file = file, callee = m.name, n = 0,
                                line = m.l, occ = {},
                                refused = require('cartograph.spec.tsutil').refusal('ambiguous', cands) }
                            if fb then a.why = fb end
                            ambig[ak] = a
                            calls[#calls + 1] = a
                        end
                        a.n = a.n + 1
                        a.occ[#a.occ + 1] = m.l; a.occ[#a.occ + 1] = m.c
                    end
                end
            else
                -- not in the corpus at all: stdlib/primitive/external —
                -- outside the graph, aggregated per (file, name)
                unresolved(file, key, m, fb and { why = fb } or nil)
            end
        end
    end

    -- ── AGC: resolve THROUGH aliases, then the fall-through edges ──
    -- An alias is its own node (it is a real name with a real definition site), and a
    -- use of it ALSO reaches what it names: the assembler substitutes the address, so
    -- "who uses CDUT" must include every `OPTY`. Chains are followed (an alias of an
    -- alias); a cycle or an unbound operand stops the walk with no edge. Both kinds of
    -- edge are ~ — derived, not read off one token — and carry what derived them.
    local function final(n)
        local seen = {}
        while n and n.agc_alias and not seen[n] do seen[n] = true; n = alias_to[n.id] end
        return n and not n.agc_alias and n or nil
    end
    for _, v in ipairs(via_alias) do
        local t = final(v.node)
        if t and t.id ~= v.from then
            local e = emit(v.from, t, { name = v.m.name, l = v.m.l, c = v.m.c }, true, v.file)
            if e.inferred then e.via = e.via or v.node.id end
        end
    end
    for _, f in ipairs(agc_fall) do
        local e = emit(f.from.id, f.to, { name = f.to.name, l = f.l, c = f.c }, true, f.from.file)
        if e.inferred then e.fall = true end
    end

    -- ── the checker pass: derive arities, grade declared contracts ──
    -- Re-tokenizes (deterministic, and cheaper than retaining 1.7M token
    -- tables across the file loop — the volume rule again). Callees are
    -- bound with the same rule as mentions; the derivation itself never
    -- guesses — anything outside the model is a reason-coded bail.
    local function bind(key, file, line)
        local cands = roster[key]
        if not cands then return nil end
        local same
        for _, n in ipairs(cands) do
            if n.file == file and n.order <= line
                and (not same or n.order > same.order) then
                same = n
            end
        end
        if same then return same end
        local one, multi
        for _, n in ipairs(cands) do
            if not one then one = n
            elseif n.file ~= one.file then multi = true; break
            elseif n.order > one.order then one = n end -- redefinition chain
        end
        if multi then
            -- the load-order walk may have arbitrated this exact site
            local wb = walkbind[file .. '\31' .. key .. '\31' .. line]
            if wb then return wb end
            return nil, true
        end
        return one
    end
    for _, file in ipairs(files) do
        local pf = perfile[file]
        local src = pf.src
        pf.src = nil -- (held only until here)
        if pf.dialect and not pf.dialect.ps and #pf.spans > 0 then
            if src then
                local toks = forth_tokens(src, pf.dialect)
                for _, sp in ipairs(pf.spans) do
                    local d, reason = derive_effect(toks, sp.s, sp.e,
                        pf.dialect, bind, file)
                    local node = sp.node
                    if d then
                        node.derived = d
                        local eff = node.effect
                        if eff and eff.ins then
                            node.echeck = (#eff.ins == d.ins
                                and #eff.outs == d.outs) and 'ok' or 'mismatch'
                        else
                            node.echeck = 'undeclared'
                        end
                    else
                        node.echeck = reason
                    end
                end
            end
        end
    end

    return data
end

return M
