-- CART-2264: a bash command's ARGUMENT word read as a reference to a same-named function. An EXTERNAL command runs in
-- another process and cannot call a shell function: `make clean` inside clean() linked clean -> clean, `tput bold` to a
-- function bold in another file, `echo check1` to check1. The command decides: a function of the corpus or a builtin
-- that takes a function (trap / unset -f / eval …) may receive one; a plain name with no def is external, exactly as the
-- call resolver presumes; a namespaced or dynamic command, and a reserved word misparsed into command position, are not
-- judged.

local ts = require 'cartograph.providers.treesitter'

local A = table.concat({
    'clean() {',                        -- 1
    '  make clean',                     -- 2   external make: NO link
    '}',
    'cleanup() {',                      -- 4
    '  :',
    '}',
    'trap cleanup EXIT',                -- 7   trap takes a function: link (file level)
    'wrap() {',                         -- 8
    '  "$@"',
    '}',
    'use() {',                          -- 11
    '  wrap cleanup',                   -- 12  a corpus function as the command: link
    '  echo cleanup',                   -- 13  external echo: no link
    '  builtin unset -f cleanup',       -- 14  forwarded unset takes a function: link
    '  builtin printf -v cleanup x',    -- 15  forwarded printf: no link (a variable name)
    '  eval cleanup',                   -- 16  eval runs its words: link
    '  ns/run cleanup',                 -- 17  a namespaced command (aperture): not judged, link
    '  $cmd cleanup',                   -- 18  a dynamic command: not judged, link
    '  ucmd=$cmd qcmds=("$cmd")',       -- 19  (the grammar then reads the next line as a command named `if`)
    '  if cleanup "$cmd"; then :; fi',  -- 20  a reserved word in command position is a misparse: not judged, link
    '}', '' }, '\n')

local function extract()
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    local fd = assert(io.open(root .. '/a.sh', 'w')); fd:write(A); fd:close()
    local data = ts.extract(root)
    vim.fn.delete(root, 'rf')
    return data
end
--- the 1-based lines at which `from` (a function name, or the file) references `to`
local function sites(data, from, to)
    local lines = {}
    for _, e in ipairs(data.edges) do
        local fname = e.from == 'a.sh' and 'a.sh' or (e.from or ''):match('::([^@]+)@')
        local tname = (e.to or ''):match('::([^@]+)@')
        if (e.kind == 'ref' or e.kind == 'reg') and fname == from and tname == to then
            for _, r in ipairs(e.at or {}) do lines[#lines + 1] = r.start.line + 1 end
        end
    end
    table.sort(lines)
    return lines
end

test('bash: an EXTERNAL command\'s argument word names no function — `make clean` inside clean() (CART-2264)', function ()
    if not parser_available('bash') then skip 'no bash parser' end
    local data = extract()
    eq({}, sites(data, 'clean', 'clean'), 'make is external: no self-edge')
    local got = sites(data, 'use', 'cleanup')
    eq({ 12, 14, 16, 17, 18, 20 }, got, 'a wrapper, forwarded unset, eval, a namespaced and a dynamic command, a misparsed `if`')
    ok(not vim.tbl_contains(got, 13), 'echo is external')
    ok(not vim.tbl_contains(got, 15), 'builtin printf -v names a variable')
    eq({ 7 }, sites(data, 'a.sh', 'cleanup'), 'trap takes a function (file level)')
end)

test('bash: the refresh / parallel lookups carry the corpus function index the veto needs (CART-2264)', function ()
    if not parser_available('bash') then skip 'no bash parser' end
    local data = extract()
    local L = ts.lookups(data.nodes, data.root)
    ok(L.fn_any and L.fn_any.cleanup, 'cleanup is a corpus function to the refresh / parallel id pass too')
    ok(L.fn_any and not L.fn_any.make, 'make is not')
end)
