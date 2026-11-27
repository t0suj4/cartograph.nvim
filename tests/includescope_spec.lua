-- ★★ THE INCLUDE SCOPE (CART-1903, the conditional promise's step 2). An included php file runs in its includer's scope,
-- so its file-level `$cfg` is shared with every file run in the same request — its includers, transitively, and what
-- they include. A function there writing `$cfg` lands on that file's own twin node; atlas now counts it as a writer, and
-- the write claim carries those files as premises (a premise record, CART-1902). An include the fold cannot resolve,
-- outside an includer's body, is an APERTURE: the record is incomplete.

local ts = require 'cartograph.providers.treesitter'
local store = require 'cartograph.store'
local atlas = require 'cartograph.atlas'

local function graph(files)
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    for rel, src in pairs(files) do
        local dir = vim.fn.fnamemodify(root .. '/' .. rel, ':h'); vim.fn.mkdir(dir, 'p')
        local fd = assert(io.open(root .. '/' .. rel, 'w')); fd:write(src); fd:close()
    end
    store.ingest(ts.extract(root))
    vim.fn.delete(root, 'rf')
end
local function var(file, name)
    for _, n in ipairs(store.data.nodes) do
        if n.kind == 'var' and n.file == file and (n.name or ''):gsub('^%$', '') == name then return n end
    end
end
local LIB = "<?php\n$cfg = 1;\nfunction get_cfg() { global $cfg; return $cfg; }\n"
local A = "<?php\ninclude 'lib.php';\n$cfg = 2;\nfunction set_cfg() { global $cfg; $cfg = 3; }\n"

test('include scope: a twin\'s function writer in an includer is the variable\'s writer; the request\'s files are its premises (CART-1903)', function ()
    if not parser_available('php') then skip 'no php parser' end
    graph({ ['lib.php'] = LIB .. "$solo = 1;\n", ['a.php'] = A .. "$solo = 2;\nfunction set_solo() { global $solo; $solo = 5; }\n",
        ['b.php'] = "<?php\nrequire_once 'lib.php';\n", ['c.php'] = "<?php\ninclude 'a.php';\n" })
    -- (a writer found through a twin is EVIDENCE: lib.php's $solo has no edge of its own, and is no longer `unobserved`)
    eq('dead', atlas.classify(store, var('lib.php', 'solo').id).label, 'written through a.php, read nowhere')
    local c = atlas.classify(store, var('lib.php', 'cfg').id)
    eq('single-writer', c.label, 'not const: a.php::set_cfg writes it — ' .. vim.inspect(c.writers))
    ok(c.include and c.include.via and c.include.via[1]:match('set_cfg'), vim.inspect(c.include))
    local at = {}
    for _, p in ipairs(c.include.demands.premises) do at[#at + 1] = p.at end
    eq({ 'a.php', 'b.php', 'c.php' }, at, 'its includers and their includer (c.php includes a.php)')
    ok(c.include.demands.complete, 'no aperture: every sharing file is listed')
    ok(not require('cartograph.premise').promotable(c.include.demands, function () return false end), 'never discharged from a one-file look')
end)

test('include scope: two entry pages that include one core file do not share scope with each other (CART-1903)', function ()
    if not parser_available('php') then skip 'no php parser' end
    graph({ ['core.php'] = "<?php\n$g = 1;\n",
        ['p1.php'] = "<?php\ninclude 'core.php';\n$x = 1;\nfunction w1() { global $x; $x = 2; }\n",
        ['p2.php'] = "<?php\ninclude 'core.php';\n$x = 1;\nfunction r2() { global $x; return $x; }\n" })
    local c = atlas.classify(store, var('p2.php', 'x').id)
    eq('const', c.label, 'p1.php runs in another request: its writer is not p2\'s — ' .. vim.inspect(c.writers))
    local at = {}
    for _, p in ipairs(c.include.demands.premises) do at[#at + 1] = p.at end
    eq({ 'core.php' }, at, 'p2 shares scope with what it includes, not with a sibling page')
end)

test('include scope: an include inside a FUNCTION shares no file scope (CART-1903)', function ()
    if not parser_available('php') then skip 'no php parser' end
    graph({ ['lib.php'] = LIB, ['f.php'] = "<?php\nfunction load() { include 'lib.php'; }\n$cfg = 9;\nfunction set_cfg() { global $cfg; $cfg = 3; }\n" })
    local c = atlas.classify(store, var('lib.php', 'cfg').id)
    eq('const', c.label, vim.inspect(c.writers))
    eq(nil, c.include, 'no file-site include: no shared scope, no aperture')
end)

test('include scope: an unresolvable computed include is an aperture; a folded one and an includer\'s body are not (CART-1903)', function ()
    if not parser_available('php') then skip 'no php parser' end
    local base = { ['lib.php'] = LIB, ['b.php'] = "<?php\nrequire_once 'lib.php';\n" }
    local function demands(extra)
        local files = vim.deepcopy(base)
        for k, v in pairs(extra) do files[k] = v end
        graph(files)
        return atlas.classify(store, var('lib.php', 'cfg').id).include.demands
    end
    local d = demands({ ['d.php'] = "<?php\ninclude( $page );\n" })
    ok(not d.complete and d.apertures and d.apertures[1].file == 'd.php', vim.inspect(d))
    -- (a computed path the fold resolves — __DIR__ . '/x' — is an edge, not an aperture)
    ok(demands({ ['e.php'] = "<?php\nrequire_once( __DIR__ . '/b.php' );\n" }).complete, 'a folded computed include')
    -- (an includer by its body, CART-2126: each call names the path)
    ok(demands({ ['api.php'] = "<?php\nfunction require_api( $p_name ) {\n  require_once( $g_core_path . $p_name );\n}\n" }).complete,
        'an includer\'s body is enumerable through its calls')
end)

test('include scope: the namespaced-name refuser reads eval apertures only, never a computed include (CART-1903)', function ()
    eq(nil, ts._eval_apertures({ { rule = 'computed-include', line = 1 } }))
    eq(1, #ts._eval_apertures({ { rule = 'computed-include', line = 1 }, { rule = 'eval', line = 4 } }))
    eq(nil, ts._eval_apertures(nil))
end)

-- (a function writes the SHARED variable only where it declares it `global`: a plain local `$cfg = …` in an includer's
-- function is that function's own — the same-file link joins it to the file's var, and it must not cross the include)
test('include scope: an includer\'s function LOCAL of the same name is not a writer (CART-1903)', function ()
    if not parser_available('php') then skip 'no php parser' end
    graph({ ['lib.php'] = LIB, ['v.php'] = "<?php\ninclude 'lib.php';\n$cfg = 0;\nfunction render() { $cfg = load(); return $cfg; }\n" })
    local c = atlas.classify(store, var('lib.php', 'cfg').id)
    eq('const', c.label, 'render()\'s $cfg is a local: ' .. vim.inspect(c.writers))
    eq(nil, c.include.via)
    -- (and the field the test reads: a function's declared globals)
    for _, n in ipairs(store.data.nodes) do
        if n.name == 'get_cfg' then eq({ 'cfg' }, n.globals) end
        if n.name == 'render' then eq(nil, n.globals) end
    end
end)
