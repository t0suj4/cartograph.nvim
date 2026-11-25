-- cartograph.templatequery — a TEMPLATE QUERY over a tree's Lua files: every site where an example expression matches,
-- with what each hole bound (CART-1367's template-sites, its one home since CART-2054).
--
-- `example` is an expression written as code (`type(x) == t`), `holes` names its identifiers that are holes; every
-- other part is fixed. Built only from what exists: the prefilter's text filter (a file lacking a fixed token cannot
-- hold a match), the reader with a SIDE MAP of source rows keyed by term node, the prefilter's anchor candidates, and a
-- matcher — the COMPILED one (cartograph.compiledverb, accepted by its sample law) when the caller may run generated
-- code, else the algebra's own `match` (a read-only host: the agent's `template_counts`).

local M = {}
local function A() return require('cartograph.algebra').load() end

--- the template of `example` with the identifiers named in `holes` made holes -> template | nil, why
function M.template(example, holes)
    local a, R = A(), require 'cartograph.algebraread'
    local t = R.read('return ' .. example, 'lua')
    if not t then return nil, ('`%s` does not read as a Lua expression'):format(example) end
    -- the expression is the DEEPEST node that prints exactly as the example (an expression_list prints the same)
    local best
    for _, pos in ipairs(a.positions(t)) do
        if pos.node.kids and a.cst_print(pos.node) == example then best = pos.node end
    end
    if not best then return nil, ('`%s`: no expression node prints as the example'):format(example) end
    local want = {}
    for _, h in ipairs(holes or {}) do want[h] = true end
    local made = {}
    local function hole(n)
        if n.k == 'identifier' and n.kids and n.kids[1] and n.kids[1].k == 'lit' and want[n.kids[1].v] then
            made[n.kids[1].v] = true
            return a.hole(n.kids[1].v)
        end
        if not n.kids then return n end
        local kids = {}
        for i, c in ipairs(n.kids) do kids[i] = hole(c) end
        return a.rebuild(n, kids)
    end
    local body = hole(best)
    for h in pairs(want) do if not made[h] then return nil, ('hole `%s` names no identifier of `%s`'):format(h, example) end end
    return a.template(body)
end

--- every site of template T over `files` (default: every .lua file of the graph).
--- opts: trivia (match modulo whitespace and comments, CART-1404), compiled (use compiledverb's matcher), on_site(rel,
--- line, values) called per site with the bound TERMS (the caller prints or classifies them).
--- -> { files = read, prefiltered = ruled out by text }
function M.each_site(store, T, files, opts)
    opts = opts or {}
    local a, R = A(), require 'cartograph.algebraread'
    if opts.trivia then T = a.template(a.strip_trivia(T.body), T.holes) end
    local P = require 'cartograph.prefilter'
    local filter = P.text(T)
    local compiled = opts.compiled and require('cartograph.compiledverb').match(T, { refusal = 'none' }) or nil -- (only `ok` and a hit's `values` are read: CART-1465)
    if not files then
        files = {}
        for _, f in ipairs(store.files or {}) do if f:match('%.lua$') then files[#files + 1] = f end end
    end
    local text_of = require('cartograph.source').text_reader(store.data) -- (the graph's text: CART-2279)
    local read, skipped = 0, 0
    for _, rel in ipairs(files) do
        local src = text_of(rel)
        if src and filter(src) then
            local ok, parser = pcall(vim.treesitter.get_string_parser, src, 'lua')
            local rows = {}
            local t = ok and R.read_tree(src, 'lua', parser:parse()[1], function (node, term) rows[term] = (node:range()) end)
            if t then
                read = read + 1
                for _, pos in ipairs(P.candidates(t, T, src) or a.positions(t)) do
                    local subject = opts.trivia and a.strip_trivia(pos.node) or pos.node
                    local m = compiled and compiled(subject) or a.match(T, subject)
                    if m.ok then opts.on_site(rel, rows[pos.node] and rows[pos.node] + 1, m.values) end
                end
            end
        elseif src then skipped = skipped + 1 end
    end
    return { files = read, prefiltered = skipped }
end

--- what a bound term IS, for grouping: a string literal by its content (any quote style the same value; `escaped` when
--- the content holds a backslash — it is grouped as written, never decoded), a number by its text, else its printed
--- text. -> value, kind, spelling
function M.value_of(term)
    local a = A()
    local text = a.cst_print(term)
    if term.k == 'string' then
        local content = ''
        for _, c in ipairs(term.kids or {}) do
            if c.k == 'string_content' then content = a.cst_print(c) end
        end
        return content, content:find('\\', 1, true) and 'string-escaped' or 'string', text
    end
    if term.k == 'number' then return text, 'number', text end
    return text, tostring(term.k), text
end

return M
