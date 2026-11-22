-- CART-2268: a haskell MODULE-QUALIFIED read `Q.f` names f in the module Q stands for, and nothing else. It had resolved
-- through the corpus-unique index by spelling: ghc base's `List.intersperse` inside NonEmpty's own intersperse linked to
-- itself, `F.foldl'` to Data/Functor/Compose.hs's instance-local, `BS.readFile` (bytestring, outside the tree) to
-- System/IO.hs's. Q is the file's import AS Q (several imports may share an alias), else the module name an unaliased
-- import or the file's own header gives; one def there, or no edge.

local ts = require 'cartograph.providers.treesitter'

local FILES = {
    ['Data/F.hs'] = 'module Data.F where\n\ntoList :: [a] -> [a]\ntoList x = x\n\nshared :: Int\nshared = 3\n',
    ['X.hs'] = 'module X where\n\ntoList :: [a] -> [a]\ntoList x = x\n',               -- toList is no unique name
    ['Data/G.hs'] = 'module Data.G where\n\ngather :: Int\ngather = 1\n\nshared :: Int\nshared = 4\n',
    ['C.hs'] = 'module C where\n\nfoldlish :: Int\nfoldlish = 2\n',                     -- unique: the spelling trap
    ['N.hs'] = 'module N where\n\nimport qualified Data.F as L\nimport qualified Data.G as L (gather)\n'
        .. 'import qualified Data.F\nimport qualified Data.Out as O\n\n'
        .. 'aaa = L.toList . Data.F.toList\nbbb = L.gather\nccc = O.foldlish\nddd = L.shared\neee toList = map L.toList toList\n',
    ['M.hs'] = 'module M (M.mine) where\n\nmine :: Int\nmine = 1\n',                    -- its own name as qualifier
}

local function extract()
    local root = vim.fn.tempname(); vim.fn.mkdir(root .. '/Data', 'p')
    for rel, text in pairs(FILES) do local fd = assert(io.open(root .. '/' .. rel, 'w')); fd:write(text); fd:close() end
    return ts.extract(root), root
end
local function links(edges)
    local out = {}
    for _, e in ipairs(edges) do
        if (e.kind == 'ref' or e.kind == 'reg') and not e.to:match('^Prelude') then
            out[#out + 1] = e.kind .. ' ' .. e.from .. '>' .. e.to .. ' x' .. #e.at
        end
    end
    table.sort(out)
    return out
end
local WANT = {
    'ref N.hs::aaa@7>Data/F.hs::toList@3 x2', -- `L.toList` and the unaliased `Data.F.toList`
    'ref N.hs::bbb@8>Data/G.hs::gather@3 x1', -- L is Data.F AND Data.G: gather is only in the second
    'ref N.hs::eee@11>Data/F.hs::toList@3 x1', -- `L.toList` beside a parameter toList: a qualified name is no local
    'reg M.hs>M.hs::mine@3 x1',               -- `M.mine` in M's own export list
    'reg N.hs>Data/G.hs::gather@3 x1',        -- (the import list's `(gather)`: an unqualified name, as before)
}                                             -- and no `O.foldlish` -> C.hs: Data.Out is outside the tree; no
                                              -- `L.shared`: both modules L names define it, so it is ambiguous

test('haskell: a qualified read reaches its qualifier\'s module, never a def that merely shares the spelling (CART-2268)', function ()
    if not parser_available('haskell') then skip 'no haskell parser' end
    local d, root = extract()
    eq(WANT, links(d.edges))
    vim.fn.delete(root, 'rf')
end)

test('haskell: a re-run id pass (refresh / a materialized file) resolves a qualified read as extract does (CART-2268)', function ()
    if not parser_available('haskell') then skip 'no haskell parser' end
    local d, root = extract()
    local atr = require 'cartograph.at'
    local kept = {}
    for _, e in ipairs(d.edges) do if e.kind ~= 'ref' and e.kind ~= 'reg' then kept[#kept + 1] = e end end
    local L = ts.lookups(d.nodes, d.root, nil, kept)
    local ranges, files = {}, {}
    for _, n in ipairs(d.nodes) do
        if n.kind == 'function' or n.kind == 'method' then
            if not ranges[n.file] then ranges[n.file] = {}; files[#files + 1] = n.file end
            table.insert(ranges[n.file], { s = atr.sl(n.range), sc = atr.sc(n.range), e = atr.el(n.range), ec = atr.ec(n.range), id = n.id })
        end
    end
    table.sort(files)
    L.fn_ranges = ranges
    local out = ts.id_pass(d.root, files, L, d.abs, require('cartograph.source').transport(d))
    eq(WANT, links(out.edges), 'the id pass\'s L carries every lookup, the import index included')
    vim.fn.delete(root, 'rf')
end)
