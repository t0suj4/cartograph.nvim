-- The token provider: stack languages (Forth, PostScript) into the
-- neutral schema without tree-sitter. Fixtures cover the definer tables,
-- Forth's nearest-preceding redefinition binding, tick/writer forms,
-- comment discipline (\, \G, multi-line parens), imports, cross-file
-- candidate-set refusals, PostScript proc attribution + local
-- suppression, and the volume discipline (at-cap with counted truth).

local tok = require 'cartograph.providers.tokens'

local function fixture(files)
    local root = vim.fn.tempname()
    vim.fn.mkdir(root, 'p')
    for f, t in pairs(files) do
        local dir = f:match('^(.*)/[^/]*$')
        if dir then vim.fn.mkdir(root .. '/' .. dir, 'p') end
        local fd = assert(io.open(root .. '/' .. f, 'w'))
        fd:write(t)
        fd:close()
    end
    local data = tok.extract(root)
    vim.fn.delete(root, 'rf')
    local byid, edges = {}, {}
    for _, n in ipairs(data.nodes) do byid[n.id] = n end
    for _, e in ipairs(data.edges) do
        edges[e.from .. '>' .. e.to .. '[' .. e.kind .. ']'] = e
    end
    return data, byid, edges
end

test('tokens: forth defs, redefinition binds nearest-preceding', function ()
    local _, byid, edges = fixture({
        ['a.fs'] = table.concat({
            ': greet ( -- ) 1 ;',
            ': hail greet ;',      -- binds greet@0
            ': greet ( -- ) 2 ;',  -- redefinition (an [IF] branch shape)
            ': shout greet ;',     -- binds greet@2, Forth semantics
        }, '\n'),
    })
    ok(byid['a.fs::greet@0'] and byid['a.fs::greet@2'], 'both defs exist')
    ok(edges['a.fs::hail@1>a.fs::greet@0[ref]'], 'earlier use binds earlier def')
    ok(edges['a.fs::shout@3>a.fs::greet@2[ref]'], 'later use binds the redefinition')
end)

test('tokens: forth tick/writer/variable and comment discipline', function ()
    local data, byid, edges = fixture({
        ['b.fs'] = table.concat({
            'variable counter',
            '\\ counter mentioned in a comment must not count',
            '\\G doc comment: counter counter counter',
            '( multi-line comment opens here',
            '  counter counter still commented )',
            ': bump 1 counter +! ;',
            ": vec ['] bump ;",
            'code raw end-code',
            '5 constant limit',
        }, '\n'),
    })
    ok(byid['b.fs::counter@0'] and byid['b.fs::counter@0'].kind == 'var', 'variable def')
    ok(byid['b.fs::raw@7'] and byid['b.fs::limit@8'], 'code and constant defs')
    local e = edges['b.fs::bump@5>b.fs::counter@0[use]']
    ok(e, 'use edge from bump to counter')
    eq(1, e.atn, 'comment mentions do not count')
    ok(edges['b.fs::vec@6>b.fs::bump@5[ref]'], "['] bump is a reference")
    for _, c in ipairs(data.calls) do
        ok(c.callee ~= 'multi-line' and c.callee ~= 'doc', 'no comment words leak')
    end
end)

test('tokens: forth include edge + cross-file candidate-set refusal', function ()
    local data, _, edges = fixture({
        ['lib/util.fs'] = ': helper 1 ;\n: shared 1 ;\n',
        ['app.fs'] = table.concat({
            'require lib/util.fs',
            ': shared 2 ;',      -- second FILE defining shared
            ': go helper ;',     -- unique elsewhere: ~ inferred',
        }, '\n'),
        ['other.fs'] = ': test shared ;\n', -- two defining files -> refuse
    })
    ok(edges['app.fs>lib/util.fs[import]'], 'require resolves the import edge')
    local e = edges['app.fs::go@2>lib/util.fs::helper@0[ref]']
    ok(e and e.inferred, 'cross-file unique match is ~')
    local refused
    for _, c in ipairs(data.calls) do
        if c.refused and c.callee == 'shared' and c.file == 'other.fs' then
            refused = c
        end
    end
    ok(refused, 'two defining files refuse')
    eq('ambiguous', refused.refused.rule)
    -- (the shared refusal record, CART-0689: ids, sorted, capped, and the TRUE count — the old assertion here was the
    -- tautology `eq(2, #c - (#c - 2))`, true for any list)
    eq(2, refused.refused.n, 'the true candidate count')
    eq({ 'app.fs::shared@1', 'lib/util.fs::shared@1' }, refused.refused.cands, 'node IDS, sorted')
    local tsutil = require 'cartograph.spec.tsutil'
    ok(tsutil.complete(refused.refused) and not tsutil.truncated(refused.refused), 'and the record answers complete')
end)

test('tokens: postscript procs, locals suppressed, top-level reg', function ()
    local data, byid, edges = fixture({
        ['draw.ps'] = table.concat({
            '/helper { 1 add } def',
            '/size 10 def',
            '/main { /x exch def x helper size } bind def',
            'main',
            '% helper mentioned in a comment',
            '(helper in a (nested) string)',
        }, '\n'),
    })
    ok(byid['draw.ps::helper@0'] and byid['draw.ps::helper@0'].kind == 'function',
        'proc def')
    ok(byid['draw.ps::size@1'] and byid['draw.ps::size@1'].kind == 'var', 'var def')
    local e = edges['draw.ps::main@2>draw.ps::helper@0[ref]']
    ok(e, 'proc -> proc ref')
    eq(1, e.atn, 'comment and string mentions do not count')
    ok(edges['draw.ps::main@2>draw.ps::size@1[use]'], 'proc -> var use')
    ok(edges['draw.ps>draw.ps::main@2[reg]'], 'top-level invocation is a reg edge')
    for _, c in ipairs(data.calls) do
        ok(c.callee ~= 'x', 'proc-local /x is suppressed, not unresolved')
    end
end)

test('tokens: at-cap keeps counted truth (no silent caps)', function ()
    local uses = {}
    for _ = 1, 12 do uses[#uses + 1] = 'helper' end
    local _, _, edges = fixture({
        ['n.fs'] = ': helper 1 ;\n: caller ' .. table.concat(uses, ' ') .. ' ;\n',
    })
    local e = edges['n.fs::caller@1>n.fs::helper@0[ref]']
    ok(e, 'edge exists')
    eq(12, e.atn, 'full occurrence count kept')
    eq(8, #e.at, 'at list capped at MAX_AT')
end)

test('tokens: declared stack effects — parsed, raw-only, multi-line', function ()
    local _, byid = fixture({
        ['e.fs'] = table.concat({
            ': square ( n -- n^2 ) dup * ;',
            ': noop ( -- ) ;',
            ': weird ( compilation: x -- ; run-time: -- y ) ;',
            ': multi ( a b', '  -- c ) + ;',
            ': bare 1 ;',
            'variable ptr ( -- addr )',
        }, '\n'),
    })
    eq({ 'n' }, byid['e.fs::square@0'].params, 'ins ride params')
    eq({ 'n^2' }, byid['e.fs::square@0'].effect.outs)
    eq({}, byid['e.fs::noop@1'].params, 'declared-zero is {} not nil')
    local w = byid['e.fs::weird@2']
    ok(w.effect and w.effect.raw and not w.effect.ins,
        'double effect stays raw-only, never guessed')
    eq({ 'a', 'b' }, byid['e.fs::multi@3'].params, 'multi-line effect assembles')
    ok(byid['e.fs::bare@5'].effect == nil and byid['e.fs::bare@5'].params == nil,
        'no comment, no fields')
    local p = byid['e.fs::ptr@6']
    ok(p.effect and p.effect.outs[1] == 'addr' and p.params == nil,
        'var effect attaches without params')
end)

test('tokens: the positional checker — derive, grade, bail with reasons', function ()
    local _, byid = fixture({
        ['c.fs'] = table.concat({
            ': sq ( n -- n2 ) dup * ;',
            ': bad ( a b -- c ) drop ;',
            ': pick1 ( f a b -- x ) rot if drop else nip then ;',
            ': odd if dup then ;',
            ': looper ( -- ) begin dup until ;',
            ': juggler ( a -- a ) >r r> ;',
            ': plus2 2 + ;',
            ': chain sq sq ;',
            'variable v',
            ': getv ( -- n ) v @ ;',
            ': dyn ( xt -- ) execute ;',
        }, '\n'),
    })
    local function chk(id, verdict, ins, outs)
        local n = byid[id]
        eq(verdict, n.echeck, id)
        if ins then
            eq(ins, n.derived.ins, id .. ' ins')
            eq(outs, n.derived.outs, id .. ' outs')
        else
            ok(n.derived == nil, id .. ' underivable')
        end
    end
    chk('c.fs::sq@0', 'ok', 1, 1)
    chk('c.fs::bad@1', 'mismatch', 1, 0)
    chk('c.fs::pick1@2', 'ok', 3, 1)          -- IF/ELSE/THEN arms join
    chk('c.fs::odd@3', 'if-join')             -- unbalanced arm: honest bail
    chk('c.fs::looper@4', 'loop')
    chk('c.fs::juggler@5', 'rstack')
    chk('c.fs::plus2@6', 'undeclared', 1, 1)  -- derived fills missing docs
    chk('c.fs::chain@7', 'undeclared', 1, 1)  -- composes via sq's DECLARED
    chk('c.fs::getv@9', 'ok', 0, 1)           -- var mention pushes addr
    chk('c.fs::dyn@10', 'execute')            -- quotations stay honest
end)

test('tokens: load-order walk — shadowing, islands, checker callees', function ()
    local data, _, edges = fixture({
        ['boot.fs'] = 'include early.fs\ninclude late.fs\ninclude user.fs\n',
        ['early.fs'] = ': shared ( -- n ) 1 ;\n',
        ['late.fs'] = ': shared ( -- n ) 2 ;\n',
        ['user.fs'] = ': go ( -- n ) shared ;\n',
        ['island.fs'] = ': lost shared ;\n', -- no root reaches it
    })
    local e = edges['user.fs::go@0>late.fs::shared@0[ref]']
    ok(e and e.inferred, 'walk binds the LATEST def in load order, as ~')
    ok(not edges['user.fs::go@0>early.fs::shared@0[ref]'],
        'the shadowed def is not bound')
    local refused
    for _, c in ipairs(data.calls) do
        if c.refused and c.file == 'island.fs' then refused = c end
    end
    ok(refused, 'unreached files keep the honest refusal')
    local byid = {}
    for _, n in ipairs(data.nodes) do byid[n.id] = n end
    eq('ok', byid['user.fs::go@0'].echeck,
        'checker resolves callees through the walk')
end)

-- ── WIRING: the token provider is reachable from an :Cartograph open ───────
-- It produced correct graphs for a long while with nothing routing to it, so
-- these cover the seam rather than the tokenizer: one file walk classifies both
-- providers' files, and a token graph survives store.ingest.

local ts = require 'cartograph.providers.treesitter'

local function tree(files)
    local root = vim.fn.tempname()
    for rel, src in pairs(files) do
        local dir = (root .. '/' .. rel):match('^(.*)/[^/]+$')
        vim.fn.mkdir(dir, 'p')
        local fd = assert(io.open(root .. '/' .. rel, 'w')); fd:write(src); fd:close()
    end
    return root
end

test('list_files: stack-language files come back separately from ts files', function ()
    local root = tree {
        ['core.fs']     = ': double dup + ;\n',
        ['sub/main.fs'] = ': main double ;\n',
        ['art.ps']      = '/box { 4 2 rectfill } def\n',
        ['build.lua']   = 'local M = {}\nreturn M\n',
    }
    local tsf, _, tok = ts.list_files(root)
    eq({ 'build.lua' }, tsf, 'tree-sitter claims only what it has a grammar for')
    eq({ 'art.ps', 'core.fs', 'sub/main.fs' }, tok, 'the dialects come back third, sorted')
    vim.fn.delete(root, 'rf')
end)

test('list_files: the token list inherits the walk\'s exclusions', function ()
    local root = tree {
        ['core.fs'] = ': double dup + ;\n',
        ['node_modules/vendored.fs'] = ': junk ;\n',
        ['vendor/also.fs'] = ': junk2 ;\n',
    }
    local _, _, tok = ts.list_files(root)
    eq({ 'core.fs' }, tok, 'vendored dirs are skipped for dialects too, not just for ts')
    vim.fn.delete(root, 'rf')
end)

test('a token graph ingests, and declares that its calls are aggregated', function ()
    local root = tree { ['core.fs'] = ': double dup + ;\n: quad double double ;\n' }
    local data = tok.extract(root, { files = { 'core.fs' } })
    eq('tokens', data.provider, 'the graph carries its own provider identity')
    eq('aggregated', (data.capabilities or {}).calls,
        'and says calls are aggregated — the reason this is not merged into a ts graph')
    local store = require 'cartograph.store'
    store.ingest(data)
    local words = {}
    for _, n in pairs(store.by_id) do
        if n.kind == 'function' then words[#words + 1] = n.name end
    end
    table.sort(words)
    eq({ 'double', 'quad' }, words, 'words are browsable nodes after ingest')
    vim.fn.delete(root, 'rf')
end)

-- ── attributing an ABSENCE needs the capability ────────────────────────────
-- A graph that aggregates call sites into reference edges has no per-site
-- records to find. Reporting that as "nothing calls this" would blame the code
-- for a property of the provider — the one thing the honesty vocabulary bans.

test('caps: an aggregated-calls graph reports per_site_calls = false', function ()
    local root = tree { ['core.fs'] = ': double dup + ;\n: quad double double ;\n' }
    local data = tok.extract(root, { files = { 'core.fs' } })
    eq(false, require('cartograph.source').caps(data).per_site_calls,
        'the token provider aggregates, and the capability layer says so')
    -- and a graph that says nothing about calls keeps per-site semantics
    eq(true, require('cartograph.source').caps({ root = '/x' }).per_site_calls,
        'silence means per-site, so every existing provider is unaffected')
    vim.fn.delete(root, 'rf')
end)

test('trace: names the AGGREGATION, not "dynamic dispatch or dead"', function ()
    local root = tree { ['core.fs'] = ': double dup + ;\n: quad double double ;\n' }
    local store = require 'cartograph.store'
    store.ingest(tok.extract(root, { files = { 'core.fs' } }))
    local id
    for k, n in pairs(store.by_id) do if n.name == 'quad' then id = k end end
    ok(id, 'found the word')
    local origins, note = require('cartograph.trace').origins(store, id, 1)
    eq(0, #origins, 'no per-site origins exist')
    ok(note and note:find('aggregat', 1, true),
        'the note blames the provider shape: ' .. tostring(note))
    ok(not (note or ''):find('dead', 1, true),
        'and does NOT guess "dynamic dispatch or dead", which would be false here')
    vim.fn.delete(root, 'rf')
end)

test('ladder: discloses that its call count is not the whole structure', function ()
    local root = tree { ['core.fs'] = ': double dup + ;\n: quad double double ;\n' }
    local store = require 'cartograph.store'
    store.ingest(tok.extract(root, { files = { 'core.fs' } }))
    local lines = table.concat(require('cartograph.ladder').report(store), '\n')
    ok(lines:find('aggregates references into edges', 1, true),
        'the ladder says why its count understates the graph')
    vim.fn.delete(root, 'rf')
end)

test('tokens: agc labels by COLUMN, data vs code kinds, operands, includes (CART-1610)', function ()
    local data, byid, edges = fixture({
        ['MAIN.agc'] = '$A.agc\t\t\t# p. 1\n$B.agc\n',
        ['A.agc'] = table.concat({
            'BURNBABY\tTC\tPHASCHNG\t# BANKCALL in a comment names nothing',
            '\t\tTC\tBANKCALL',
            '\t\tCADR\tR60LEM',
            '-1\t\tCA\tPRIO3',          -- a margin annotation, never a label
            'P40SXT4\t\tEXTEND',
            '\t\tTC\tINTPRET',
            '\t\tVLOAD\tCLEAR',        -- CLEAR: the second PACKED opcode
            '\t\t\tS40.2,3',           -- operand-only line; a label with a comma
            '\t\tSTORE\tVEX,1',        -- index suffix, stripped only on a miss
        }, '\n'),
        ['B.agc'] = table.concat({
            'BANKCALL\tDXCH\tBUF2',
            'R60LEM\t\tCLEAR\tFLAG1',  -- CLEAR in the opcode column: vocabulary
            'PRIO3\t\tOCT\t3000',
            'VEX\t\tERASE\t+2',
            'OPTY\t\t=\tCDUT',         -- the name is BEFORE the definer
            'CDUT\t\tEQUALS\t35',
            'S40.2,3\t\tCA\tA',
            'INTPRET\t\tCA\tA',
        }, '\n'),
    })
    eq('function', byid['A.agc::BURNBABY@0'].kind, 'an instruction label is code')
    eq('var', byid['B.agc::PRIO3@2'].kind, 'a constant label is data')
    eq('var', byid['B.agc::OPTY@4'].kind, '`X = Y` defines X, not Y')
    for _, n in ipairs(data.nodes) do
        ok(n.name ~= '-1', 'a margin annotation is not a def')
        ok(not (n.file == 'A.agc' and n.name == 'BANKCALL'), 'a comment defines nothing')
    end
    eq(3, byid['A.agc::BURNBABY@0'].range['end'].line, 'a code label runs to the next one')
    ok(edges['A.agc::BURNBABY@0>B.agc::BANKCALL@0[ref]'], 'cross-file TC target')
    ok(edges['A.agc::BURNBABY@0>B.agc::R60LEM@1[ref]'], 'an address constant references')
    ok(edges['A.agc::BURNBABY@0>B.agc::PRIO3@2[use]'], 'the annotated line stays in BURNBABY')
    ok(edges['A.agc::P40SXT4@4>B.agc::S40.2,3@6[ref]'], 'a comma label binds whole')
    ok(edges['A.agc::P40SXT4@4>B.agc::VEX@3[use]'], 'VEX,1 binds VEX')
    ok(edges['B.agc::OPTY@4>B.agc::CDUT@5[use]'], 'an alias references its target')
    ok(edges['MAIN.agc>A.agc[import]'] and edges['MAIN.agc>B.agc[import]'], '$FILE includes')
    for _, c in ipairs(data.calls) do
        ok(c.callee ~= 'CLEAR', 'a packed opcode is not an unresolved mention')
        ok(c.callee ~= '+2' and c.callee ~= '3000', 'literals are not mentions')
    end
end)

test('tokens: one provider rule for every host — choose() (CART-1608)', function ()
    local root = tree { ['MAIN.agc'] = '$A.agc\n', ['A.agc'] = 'GO\t\tTC\tGO\n' }
    local prov, files = tok.choose(root)
    eq('tokens', prov, 'a pure AGC root opens through the token provider')
    eq(2, #files, 'with every dialect file')
    vim.fn.delete(root, 'rf')
    local mixed = tree { ['a.lua'] = 'return 1\n', ['x.agc'] = 'GO\t\tTC\tGO\n' }
    local p2, f2, nleft, tsfiles = tok.choose(mixed)
    eq('treesitter', p2, 'a mixed root opens as tree-sitter')
    eq(nil, f2)
    eq(1, nleft, 'and counts the dialect files it leaves out')
    eq(1, #tsfiles, 'handing back the walk it already did')
    vim.fn.delete(mixed, 'rf')
end)

test('tokens: agc aliases resolve THROUGH, offsets do not, a bare EQUALS names the next word', function ()
    local _, byid, edges = fixture({
        ['A.agc'] = table.concat({
            'CDUT\t\tERASE',
            'OPTY\t\t=\tCDUT',              -- an alias
            'OPTZ\t\tEQUALS\tOPTY',         -- an alias of an alias
            'OPTX\t\tEQUALS\tCDUT\t+1',     -- arithmetic: NOT an alias
            'USER\t\tCA\tOPTZ',
            '\t\tCA\tOPTX',
            '\t\tTCF\tUSER',
            'DNLIST\t\tEQUALS',             -- bare: the next word, unlabelled
            '\t\tDNPTR\tCDUT',
            'NEXTW\t\tEQUALS',              -- bare: the next word HAS a label
            'TABLE\t\tCADR\tUSER',
        }, '\n'),
    })
    ok(edges['A.agc::USER@4>A.agc::OPTZ@2[use]'], 'the use of the alias itself stays')
    local through = edges['A.agc::USER@4>A.agc::CDUT@0[use]']
    ok(through and through.inferred and through.via == 'A.agc::OPTZ@2', 'and reaches the end of the chain, ~, saying via what')
    ok(edges['A.agc::USER@4>A.agc::OPTX@3[use]'], 'an offset alias is used')
    ok(edges['A.agc::OPTX@3>A.agc::CDUT@0[use]'] and not edges['A.agc::OPTX@3>A.agc::CDUT@0[use]'].via,
        'and references its base, without resolving through')
    ok(edges['A.agc::DNLIST@7>A.agc::CDUT@0[use]'], 'a bare EQUALS owns the unlabelled word after it')
    ok(byid['A.agc::NEXTW@9'].agc_alias, 'a bare EQUALS before a label is an alias of it')
    ok(edges['A.agc::TABLE@10>A.agc::USER@4[ref]'], "a table row is its table's reference")
end)

test('tokens: agc code falls through to the next label unless it jumps away', function ()
    local _, _, edges = fixture({
        ['A.agc'] = table.concat({
            'ONE\t\tCA\tTWO',
            'TWO\t\tTC\tBANKCALL',
            '\t\tCADR\tONE',            -- a parameter word, not the last instruction
            'THREE\t\tTCF\tONE',
            'FOUR\t\tTC\tQ',            -- return
            'FIVE\t\tTC\tINTPRET',
            '\t\tDLOAD\tGOTO',          -- a packed GOTO
            '\t\t\tONE',
            'SIX\t\tCA\tONE',
            'BANKCALL\tTC\tQ',
        }, '\n'),
    })
    local f = edges['A.agc::ONE@0>A.agc::TWO@1[ref]']
    ok(f and f.inferred, 'ONE runs into TWO (and it also names it: one edge, not two)')
    local t = edges['A.agc::TWO@1>A.agc::THREE@3[ref]']
    ok(t and t.fall and t.inferred, 'TC returns past its parameter word and falls through, ~')
    ok(not edges['A.agc::THREE@3>A.agc::FOUR@4[ref]'], 'TCF does not fall through')
    ok(not edges['A.agc::FOUR@4>A.agc::FIVE@5[ref]'], 'TC Q returns')
    ok(not edges['A.agc::FIVE@5>A.agc::SIX@8[ref]'], 'a packed GOTO does not fall through')
    ok(edges['A.agc::SIX@8>A.agc::BANKCALL@9[ref]'].fall, 'SIX falls into BANKCALL')
end)

-- CART-2180: gforth's `xt ALIAS name` takes its TARGET before (an execution token, usually ticked) and only the NAME
-- after. Read as `SYNONYM new old`, the token after the name was swallowed as the "old" word — loop-research sim.fs:132
-- `' special? ALIAS special>?  ' special? ALIAS >special?` lost the `: dotable` on the next line.
test('tokens: forth xt ALIAS name defines one name and swallows nothing; it refers to the ticked target (CART-2180)', function ()
    local _, byid, edges = fixture({
        ['sim.fs'] = table.concat({
            ': special? ( c -- f ) 0= ;',
            "' special? ALIAS special>?  ' special? ALIAS >special?",
            ': dotable ( a -- b ) special>? ;',
            ': use dotable ;',
            'SYNONYM same special?',
        }, '\n'),
    })
    ok(byid['sim.fs::special>?@1'] and byid['sim.fs::>special?@1'], 'both aliases are defined')
    ok(byid['sim.fs::dotable@2'], 'the definition after the ALIAS line is not swallowed')
    ok(edges['sim.fs::use@3>sim.fs::dotable@2[ref]'], 'a use of it resolves')
    ok(edges['sim.fs::dotable@2>sim.fs::special>?@1[ref]'], 'a use of an alias resolves to the alias')
    ok(edges['sim.fs::special>?@1>sim.fs::special?@0[ref]'], 'the alias refers to its ticked target')
    -- SYNONYM keeps its own order: new old
    ok(edges['sim.fs::same@4>sim.fs::special?@0[ref]'], 'SYNONYM new old still reads old after the name')
end)

-- (and Open Firmware's `alias new old`, no execution token before it, keeps the two-name reading: 495 of its aliases)
test('tokens: an alias with no ticked target before it is the two-name form, alias new old (CART-2180)', function ()
    local _, byid, edges = fixture({
        ['ofw.fth'] = table.concat({
            ': probe-usb ( -- ) ;',
            'alias probe-usb2 probe-usb',
            ': boot probe-usb2 ;',
        }, '\n'),
    })
    ok(byid['ofw.fth::probe-usb2@1'], 'the alias is defined')
    ok(byid['ofw.fth::boot@2'], 'the next definition is not swallowed')
    ok(edges['ofw.fth::probe-usb2@1>ofw.fth::probe-usb@0[ref]'], 'the alias refers to the old name after it')
    ok(edges['ofw.fth::boot@2>ofw.fth::probe-usb2@1[ref]'], 'a use of the alias resolves')
    ok(not byid['ofw.fth::probe-usb@1'], 'the old name is no definition')
end)

-- CART-2183: gforth's cross-compiler (cross.fs) defines its target's words with definers ordinary Forth lacks. As a
-- dialect OPTION (off unless asked for): `Cond: name … ;Cond`, `Builder name`, `Code: name … end-code`, `Label name`,
-- `Doer: name`.
test('tokens: forth dialect option `cross` reads the cross-compiler definers; off by default (CART-2183)', function ()
    local src = table.concat({
        'Cond: IF ( -- ) helper ;Cond  after',
        'Builder Variable',
        'Code: :docol  next-op end-code',
        'Label start',
        'Doer: :dovar',
        ': helper ;',
        ': next-op ;',
        ': use IF start ;',
        ': after ;',
        '[IFDEF] Label  : Label ( -- ) helper ; [THEN]',
        "' [defined] alias defined immediate",
        '[UNDEFINED]',
        'variable flag',
    }, '\n')
    local function run(dopts)
        local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
        local fd = assert(io.open(root .. '/k.fs', 'w')); fd:write(src); fd:close()
        local data = tok.extract(root, dopts and { dialect_options = dopts } or nil)
        vim.fn.delete(root, 'rf')
        local byid, edges = {}, {}
        for _, n in ipairs(data.nodes) do byid[n.id] = n end
        for _, e in ipairs(data.edges) do edges[e.from .. '>' .. e.to .. '[' .. e.kind .. ']'] = e end
        return data, byid, edges
    end
    local d, byid, edges = run({ forth = { cross = true } })
    for _, id in ipairs({ 'k.fs::IF@0', 'k.fs::Variable@1', 'k.fs:::docol@2', 'k.fs::start@3', 'k.fs:::dovar@4' }) do
        ok(byid[id], 'defined with the option: ' .. id)
    end
    ok(edges['k.fs::IF@0>k.fs::helper@5[ref]'], 'a Cond: body\'s mention is the cond word\'s')
    ok(not edges['k.fs::IF@0>k.fs::after@8[ref]'], ';Cond ends the body: what follows is not the cond word\'s')
    ok(edges['k.fs:::docol@2>k.fs::next-op@6[ref]'], 'a Code: body\'s mention is the code word\'s')
    ok(edges['k.fs::use@7>k.fs::IF@0[ref]'] and edges['k.fs::use@7>k.fs::start@3[ref]'], 'uses resolve to them')
    eq({ forth = { cross = true } }, d.dialect_options, 'recorded on the graph')
    ok(byid['k.fs::Label@9'], '[IFDEF] names Label, it defines nothing: the colon def after it stands')
    ok(byid['k.fs::defined@10'], 'a TICKED [defined] parses nothing: the alias after it defines')
    ok(byid['k.fs::flag@12'], 'a refparser on an EARLIER line does not reach this definer')
    -- without the option nothing of it is read as a definer
    local _, plain = run(nil)
    ok(not plain['k.fs::IF@0'] and not plain['k.fs::start@3'], 'off by default')
end)

-- CART-2185: an unresolved (or ambiguous) word is AGGREGATED per (file, name) — volume discipline — and kept only its
-- first line and a count. "Where is this undefined word used" needs every file:line:col.
test('tokens: an aggregated unresolved / ambiguous word keeps every occurrence, and `sites` lists each (CART-2185)', function ()
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    local function put(f, t) local fd = assert(io.open(root .. '/' .. f, 'w')); fd:write(t); fd:close() end
    put('a.fs', table.concat({ ': one  nowhere nowhere ;', ': two  nowhere twin ;' }, '\n'))
    put('b.fs', ': twin ;\n')
    put('c.fs', ': twin ;\n')
    local data = tok.extract(root)
    local un, am
    for _, c in ipairs(data.calls) do
        if c.file == 'a.fs' and c.callee == 'nowhere' then un = c end
        if c.file == 'a.fs' and c.callee == 'twin' then am = c end
    end
    ok(un and am, 'both aggregated records exist')
    eq(3, un.n)
    eq({ 0, 7, 0, 15, 1, 7 }, un.occ, 'every occurrence, flat: line, col (graph positions, 0-based)')
    eq(0, un.line, 'line is still the first occurrence\'s')
    eq({ 1, 15 }, am.occ, 'an ambiguous word keeps its occurrences too')
    -- through the agent: one site row per occurrence (protocol positions, 1-based)
    local store = require 'cartograph.store'
    data.root = root
    store.ingest(data)
    local agent = require 'cartograph.agent'
    local res = agent.answer(store, 'sites', { name = 'nowhere' }).result
    local got = {}
    for _, r in ipairs(res) do got[#got + 1] = r.file .. ':' .. r.line .. ':' .. r.col .. ':' .. r.status end
    table.sort(got)
    eq({ 'a.fs:1:16:unresolved', 'a.fs:1:8:unresolved', 'a.fs:2:8:unresolved' }, got)
    eq(nil, require('cartograph.validate').check(data).violations['call-field'], 'the field is declared')
    vim.fn.delete(root, 'rf')
end)

test('tokens: the token after a ticker, an eater or a definer is a word name, never a comment or a string (CART-2235)', function ()
    local data, byid, edges = fixture({
        ['a.fs'] = table.concat({
            ': .( ;',                          -- 0: a word named .(
            "variable xti ' .( xti !",         -- 1: ticks it; no comment opens
            ': after ;',                       -- 2: still read
            ': c"dup" 1 ;',                    -- 3: a name ending in a quote; no string opens
            ': user postpone \\ after ;',       -- 4: postpone \ compiles \; the line goes on
            ": paren [char] ( after ;",        -- 5: [char] ( is a char, not a comment
            ": '    ( \"name\" -- xt ) after ;", -- 6: the tick word defined; what follows the raw name is a comment
            ': last ;',
        }, '\n'),
    })
    ok(byid['a.fs::after@2'], 'the line after a ticked .( is code')
    ok(byid['a.fs::c"dup"@3'], 'the quoted name is a def')
    ok(byid['a.fs::last@7'], 'and the file reads to its end')
    ok(byid["a.fs::'@6"], 'a def named by the tick')
    ok(edges["a.fs::'@6>a.fs::after@2[ref]"], 'its body after the comment is code')
    for k in pairs(edges) do ok(not k:find("^a%.fs::'@6>.*xt"), 'the comment after a raw name is not code: ' .. k) end
    for _, c in ipairs(data.calls) do ok(not (c.file == 'a.fs' and c.callee == '--'), 'no mention of the comment text') end
    -- (a quoted name USED mid-line still opens a string: telling it from s" needs the dictionary, not a token)
    ok(edges['a.fs::user@4>a.fs::after@2[ref]'], 'the rest of the line after postpone \\ is code')
    ok(edges['a.fs::paren@5>a.fs::after@2[ref]'], '[char] ( opens no comment')
    local tickref = edges['a.fs>a.fs::.(@0[ref]'] or edges['a.fs>a.fs::.(@0[reg]']
    ok(tickref, 'the tick names .(: ' .. vim.inspect(vim.tbl_keys(edges)))
    _ = data
end)

test('tokens: gforth\'s char literal `\'"` opens no string; `\'x` is a number (CART-2237)', function ()
    local data, byid, edges = fixture({ ['a.fs'] = table.concat({
        ': after ;',                                -- 0
        [[: t,  '" parse after ;]],                 -- 1: the `;` is code
        ': last  after ;',                          -- 2
        ": quote  'a after ;",                      -- 3: 'a is a char
    }, '\n') })
    ok(edges['a.fs::t,@1>a.fs::after@0[ref]'], 'the rest of the line after `\'"` is code')
    eq(1, byid['a.fs::t,@1'].range['end'].line, 't, ends on its own line')
    ok(edges['a.fs::last@2>a.fs::after@0[ref]'], 'the next def reads')
    for _, c in ipairs(data.calls) do ok(c.callee ~= "'a" and c.callee ~= [['"]], 'a char literal is not a mention: ' .. c.callee) end
end)

test('tokens: under the cross option `by X` / `buildby X` / `by: X` name a word; a definer there defines nothing (CART-2238)', function ()
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    local fd = assert(io.open(root .. '/c.fs', 'w'))
    fd:write(table.concat({ 'Builder AUser', 'buildby Variable', 'by Variable', 'Builder 2User', 'by: Constant ;DO' }, '\n'))
    fd:close()
    local data = tok.extract(root, { dialect_options = { forth = { cross = true } } })
    vim.fn.delete(root, 'rf')
    local names = {}
    for _, n in ipairs(data.nodes) do if n.kind ~= 'module' then names[#names + 1] = n.name end end
    table.sort(names)
    eq({ '2User', 'AUser' }, names, 'only the two builders are defs')
end)
