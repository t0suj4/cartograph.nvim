-- cartograph.inflect — ActiveSupport's English SINGULARIZE, from its own distilled rules (CART-1127).
-- @langs any
--
-- `has_many :categories` defines `category_ids` (activerecord builder/collection_association.rb: `#{name.to_s.singularize}_ids`),
-- so naming what an association defines needs the inflector. The RULES are not written here: tools/inflectdistill.lua
-- dumps them from a running ActiveSupport (the `singulars` list in application order, the uncountables) into
-- spec/inflect_en.lua. This module only EXECUTES them: Ruby regex source -> Lua patterns, Ruby's `sub!` semantics.
--
--   M.singularize(word) -> singular | nil, why       nil when the word or a rule is outside what is translated
--
-- THE TRANSLATED SUBSET is what the distilled rules use, and anything else REFUSES at load (a rule that does not
-- translate fails loudly, never silently drops out of the list): literals [a-z], `^` / `$` anchors, a character class
-- `[...]`, groups `(...)` with `|` alternation, `?` on a group. A group's alternatives and an optional group expand into
-- several Lua patterns, each remembering which Ruby group each Lua capture is; a `\N` in a replacement reads the Ruby
-- group (empty when its branch did not take part). Ruby tries a regex at each start position, the alternatives in
-- order, so the expansion picks the LEFTMOST start and, at a tie, the earliest alternative.
--
-- CASE: every distilled rule is /i. A word with an uppercase letter is refused rather than half-handled (association
-- names are snake_case symbols); a lowercase word matches the lowercased rules exactly as /i would.
-- The acceptance test is a row diff against the real inflector (tests/inflect_spec.lua, its rows frozen by the distiller).
local M = {}

--- Ruby regex source (the subset above) -> list of { pat = <lua pattern>, caps = { rubygroup… } }, or nil, why
function M.expand(src)
    local i, ngroup = 1, 0
    local parse_alts
    local function item()
        local c = src:sub(i, i)
        if c == '(' then
            i = i + 1
            if src:sub(i, i) == '?' then return nil, 'a (?…) construct' end
            ngroup = ngroup + 1
            local g = ngroup
            local alts, why = parse_alts()
            if not alts then return nil, why end
            if src:sub(i, i) ~= ')' then return nil, 'an unclosed group' end
            i = i + 1
            local node = { group = g, alts = alts }
            if src:sub(i, i) == '?' then node.opt = true; i = i + 1 end
            return node
        elseif c == '[' then
            local j = src:find(']', i + 2, true)
            if not j then return nil, 'an unclosed class' end
            local body = src:sub(i + 1, j - 1)
            if not body:match('^%^?[%a%-]+$') then return nil, 'a class with ' .. body end
            i = j + 1
            if src:sub(i, i):match('[%?%*%+{]') then return nil, 'a quantified class' end
            return { pat = '[' .. body .. ']' }
        elseif c == '^' or (c == '$' and i == #src) then
            i = i + 1
            return { pat = c }
        elseif c:match('%a') then
            i = i + 1
            if src:sub(i, i):match('[%?%*%+{]') then return nil, 'a quantified literal' end
            return { pat = c:lower() }
        end
        return nil, ('%q at %d'):format(c, i)
    end
    local function parse_seq()
        local seq = {}
        while i <= #src and not src:sub(i, i):match('[|)]') do
            local it, why = item()
            if not it then return nil, why end
            seq[#seq + 1] = it
        end
        return seq
    end
    function parse_alts()
        local alts = {}
        repeat
            if src:sub(i, i) == '|' then i = i + 1 end
            local s, why = parse_seq()
            if not s then return nil, why end
            alts[#alts + 1] = s
        until src:sub(i, i) ~= '|'
        return alts
    end
    -- seq -> list of { pat, caps } (the cartesian product of its items' expansions, in alternative order)
    local function expand_seq(seq)
        local acc = { { pat = '', caps = {} } }
        for _, it in ipairs(seq) do
            local opts = {}
            if it.group then
                for _, alt in ipairs(it.alts) do
                    for _, e in ipairs(expand_seq(alt)) do
                        opts[#opts + 1] = { pat = '(' .. e.pat .. ')', caps = { it.group, unpack(e.caps) } }
                    end
                end
                if it.opt then opts[#opts + 1] = { pat = '', caps = {} } end
            else
                opts[1] = { pat = it.pat, caps = {} }
            end
            local nxt = {}
            for _, a in ipairs(acc) do
                for _, o in ipairs(opts) do
                    local caps = { unpack(a.caps) }
                    vim.list_extend(caps, o.caps)
                    nxt[#nxt + 1] = { pat = a.pat .. o.pat, caps = caps }
                end
            end
            acc = nxt
        end
        return acc
    end
    local alts, why = parse_alts()
    if not alts then return nil, why end
    if i <= #src then return nil, ('%q at %d'):format(src:sub(i, i), i) end
    local out = {}
    for _, alt in ipairs(alts) do vim.list_extend(out, expand_seq(alt)) end
    -- (`^` mid-pattern is no anchor in Lua: one behind only open groups, `(^analy)`, is still the start and moves
    -- in front of them; any other refuses)
    for _, e in ipairs(out) do
        local opens, rest = e.pat:match('^(%(+)%^(.*)$')
        if opens then e.pat = '^' .. opens .. rest end
        if e.pat:gsub('%[%^', ''):find('.%^') then return nil, 'a ^ not at the start' end
    end
    return out
end

--- apply one expanded rule to a word, Ruby `sub!` style -> the new word, or nil when it does not match
local function apply(rule, word)
    local best, bs
    for _, e in ipairs(rule.exp) do
        local r = { word:find(e.pat) }
        if r[1] and (not bs or r[1] < bs) then best, bs = { e = e, r = r }, r[1] end
    end
    if not best then return nil end
    local s, f = best.r[1], best.r[2]
    local byg = {}
    for k, g in ipairs(best.e.caps) do byg[g] = best.r[2 + k] end
    local repl = rule.repl:gsub('\\(%d)', function (d) return byg[tonumber(d)] or '' end)
    return word:sub(1, s - 1) .. repl .. word:sub(f + 1)
end

--- (for the spec: one Ruby rule applied as `sub!` — the default rules never exercise every branch of `apply`)
function M._sub(src, repl, word)
    local exp, why = M.expand(src)
    if not exp then return nil, why end
    return apply({ exp = exp, repl = repl }, word)
end

local compiled
local function rules()
    if compiled then return compiled end
    local D = require 'cartograph.spec.inflect_en'
    local out = { singulars = {}, uncountables = {} }
    for n, r in ipairs(D.singulars) do
        local src, icase, repl = r[1], r[2], r[3]
        if not icase then error(('inflect: singular rule %d /%s/ is not /i, outside the translated subset'):format(n, src), 0) end
        local exp, why = M.expand(src)
        if not exp then error(('inflect: singular rule %d /%s/: %s'):format(n, src, why), 0) end
        out.singulars[n] = { exp = exp, repl = repl }
    end
    for _, w in ipairs(D.uncountables) do out.uncountables[#out.uncountables + 1] = w:lower() end
    compiled = out
    return out
end

--- ActiveSupport::Inflector.singularize(word) for an :en default inflector
function M.singularize(word)
    if type(word) ~= 'string' then return nil, 'not a string' end
    if word:find('%u') then return nil, 'an uppercase letter (the rules are /i; only lowercase is translated)' end
    if word == '' then return word end
    local R = rules()
    -- uncountable?: /\b(member|…)\Z/i — the member ends the word and a word boundary precedes it
    for _, u in ipairs(R.uncountables) do
        if #word >= #u and word:sub(-#u) == u then
            local before = word:sub(#word - #u, #word - #u)
            if #word == #u or not before:match('[%w_]') then return word end
        end
    end
    for _, rule in ipairs(R.singulars) do
        local w = apply(rule, word)
        if w then return w end
    end
    return word
end

return M
