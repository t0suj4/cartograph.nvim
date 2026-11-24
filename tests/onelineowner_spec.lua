-- CART-1930 / CART-2302: three questions in extract — "is this call at module level?" (the cbarg pre-scan), "which
-- function's locals shadow this callee?" (the local-shadow gate) and "which function's dataflow holds this `$var`?"
-- (php's literal flow) — asked the call's owner by LINE alone, while the call's recorded owner (and relink, which reads it) is
-- column-aware since CART-0813. On a one-line program they answered with whichever function starts on that line: hugo's
-- greet.bundle.js (`…var g=function(r){…};w(g);`) kept a `reg` edge inline that the parallel graph dropped.
--
-- The oracle is FORMATTING INVARIANCE: the same program on one line and over several lines is the same graph.

local ts = require 'cartograph.providers.treesitter'

local function w(path, text)
    vim.fn.mkdir(vim.fs.dirname(path), 'p')
    local fd = assert(io.open(path, 'w')); fd:write(text); fd:close()
end

-- nodes, edges and call dispositions, ids without their `@line` (the only thing formatting may move)
local function shape(data)
    local out = {}
    local function strip(s) return (tostring(s):gsub('@%d+', '')) end
    for _, e in ipairs(data.edges) do out[#out + 1] = 'E ' .. strip(e.from) .. '|' .. strip(e.to) .. '|' .. e.kind end
    -- (and every node by id and kind: a region that formatting drops shows here even when no edge touches it, CART-2303)
    for _, n in ipairs(data.nodes) do out[#out + 1] = 'N ' .. strip(n.id) .. '|' .. tostring(n.kind) end
    for _, c in ipairs(data.calls) do
        out[#out + 1] = 'C ' .. c.file .. '|' .. tostring(c.callee) .. '|' .. strip(c.to)
            .. '|' .. (type(c.ext) == 'table' and tostring(c.ext.why) or tostring(c.ext))
    end
    table.sort(out)
    return out
end

local function both(file, oneline, multiline)
    local a, b = vim.fn.tempname(), vim.fn.tempname()
    w(a .. '/' .. file, oneline); w(b .. '/' .. file, multiline)
    local da, db = ts.extract(a), ts.extract(b)
    vim.fn.delete(a, 'rf'); vim.fn.delete(b, 'rf')
    return shape(da), shape(db), da
end

test('a module-level callback is judged the same on one line as on many — registrations, calls and the region (CART-1930, CART-2303)', function ()
    if not parser_available('javascript') then skip 'no javascript parser' end
    local one, many = both('m.js',
        '(()=>{function w(f){return f(1)}var g=function(r){return r};w(g);})();\n',
        '(()=>{\nfunction w(f){return f(1)}\nvar g=function(r){return r};\nw(g);\n})();\n')
    eq(many, one) -- (the whole graph: the region the IIFE is now minted as on one line too, CART-2303)
    eq({}, vim.tbl_filter(function (r) return r:match('|reg$') ~= nil end, one), 'no registration of `g` kept, as multi-line')
end)

test('a local value binding shadows another file\'s function by the call\'s column on a one-line file (CART-2302)', function ()
    if not parser_available('javascript') then skip 'no javascript parser' end
    -- (the gate decides only where the callee has NO same-file def — `const foo = make()` is a value, not a function
    -- node — and another file defines the name; the decoy after `outer` is what a line-only owner lookup returned)
    local function run(a)
        local root = vim.fn.tempname()
        w(root .. '/a.js', a)
        w(root .. '/b.js', 'function foo(){return 1}\nmodule.exports = { foo };\n')
        local d = ts.extract(root)
        vim.fn.delete(root, 'rf')
        for _, c in ipairs(d.calls) do if c.callee == 'foo' then return c.to end end
    end
    eq(nil, run('function outer(){\nconst foo=make();\nreturn foo()\n}\nfunction decoy(){return 3}\n'), 'multi-line: shadowed')
    eq(nil, run('function outer(){const foo=make(); return foo()} function decoy(){return 3}\n'),
        'one line: the same — not b.js::foo')
end)

test('php: a `$var` literal call reads the dataflow of the function that holds it, on one line too (CART-1930)', function ()
    if not parser_available('php') then skip 'no php parser' end
    local one, many = both('p.php',
        "<?php function b(){$f = 'a'; return $f();} function a(){return 1;}\n",
        "<?php\nfunction b(){\n$f = 'a';\nreturn $f();\n}\nfunction a(){return 1;}\n")
    eq(many, one)
end)

test('a top-level statement is a region by what it IS, not by the line it shares with a def (CART-2303)', function ()
    if not parser_available('javascript') then skip 'no javascript parser' end
    -- (a statement and a def on ONE line: the statement is module-level code either way)
    local one, many = both('b.js', 'go(); function f(){return 1}\n', 'go();\nfunction f(){return 1}\n')
    eq(many, one)
    -- (and the def BEFORE the statement on its line: it ends before `go()` begins)
    local one3, many3 = both('d.js', 'function f(){return 1} go();\n', 'function f(){return 1}\ngo();\n')
    eq(many3, one3)
    -- (and a def statement stays a def, whatever closes it)
    local one2, many2 = both('c.js', 'const g = () => 2; function f(){return 1}\n', 'const g = () => 2;\nfunction f(){return 1}\n')
    eq(many2, one2)
end)

test('controls: a defaulted C++ constructor and a bash `function a/b {` stay definitions — no region (CART-2303)', function ()
    local function regions(file, src)
        local root = vim.fn.tempname()
        w(root .. '/' .. file, src)
        local d = ts.extract(root)
        vim.fn.delete(root, 'rf')
        local r = {}
        for _, n in ipairs(d.nodes) do if n.kind == 'region' then r[#r + 1] = n.id end end
        return r
    end
    if parser_available('cpp') then
        -- (cpp's parse view turns `= default` into `{ ;}`: the definition, then a stray `;` statement on its line)
        eq({}, regions('a.cpp', 'class CConfigFile { CConfigFile(); };\nCConfigFile::CConfigFile() = default;\nint main() { return 0; }\n'))
    end
    if parser_available('bash') then
        eq({}, regions('b.sh', 'function ble/string#hash-pjw {\n  echo x\n}\nfoo() { echo y; }\n'))
    end
end)

test('the one-line program extracts the same inline and in parallel (CART-1930: hugo greet.bundle.js)', function ()
    if not parser_available('javascript') then skip 'no javascript parser' end
    local root = vim.fn.tempname()
    w(root .. '/greet.bundle.js', '(()=>{function w(f){return f(1)}var g=function(r){return r};w(g);})();\n')
    w(root .. '/other.js', 'function other(){return 2}\nmodule.exports = { other };\n')
    local inline = ts.extract(root)
    local done
    require('cartograph.parallel').extract(root, { workers = 2, batch = 1, on_done = function (d) done = d end })
    vim.wait(120000, function () return done ~= nil end, 50)
    vim.fn.delete(root, 'rf')
    ok(done, 'parallel finished')
    eq(shape(inline), shape(done))
end)
