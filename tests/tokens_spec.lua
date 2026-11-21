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

-- ── the Forth search order (CART-2181 P1) ──
local function calls_of(data, callee)
    local out = {}
    for _, c in ipairs(data.calls) do if c.callee == callee then out[#out + 1] = c end end
    return out
end

test('forth order: searchordertest.fs\'s four `w2` cases bind the def the search order finds (CART-2181)', function ()
    -- the binding cases of gforth test/searchordertest.fs (Hayes/Jackson), lines 46-154: a wordlist kept in a
    -- VARIABLE, `alsowid2` replacing the top through GET-ORDER/SET-ORDER, two `w2` in two wordlists
    local data, byid, edges = fixture({ ['so.fs'] = table.concat({
        'ONLY FORTH DEFINITIONS',                                   -- 0
        'VARIABLE wid1  VARIABLE wid2',                             -- 1
        'T{ FORTH-WORDLIST wid1 ! -> }T',                           -- 2
        'T{ WORDLIST wid2 ! -> }T',                                 -- 3
        ': alsowid2 ALSO GET-ORDER wid2 @ ROT DROP SWAP SET-ORDER ;', -- 4
        'alsowid2',                                                 -- 5
        ': w2 1234  ;',                                             -- 6
        'DEFINITIONS',                                              -- 7
        ': w2 -9876 ; IMMEDIATE',                                   -- 8
        'ONLY FORTH',                                               -- 9
        'T{ w2 -> 1234 }T',                                         -- 10
        'DEFINITIONS',                                              -- 11
        'T{ w2 -> 1234 }T',                                         -- 12
        'alsowid2',                                                 -- 13
        'T{ w2 -> -9876 }T',                                        -- 14
        'DEFINITIONS',                                              -- 15
        'T{ w2 -> -9876 }T',                                        -- 16
    }, '\n') })
    local function lines(id)
        local e = edges['so.fs>' .. id .. '[reg]']
        local t = {}
        for _, a in ipairs(e and e.at or {}) do t[#t + 1] = a.start.line end
        return t
    end
    eq({ 10, 12 }, lines('so.fs::w2@6'), 'ONLY FORTH: the Forth w2, and still after DEFINITIONS')
    eq({ 14, 16 }, lines('so.fs::w2@8'), 'alsowid2 puts wid2 on top: its w2')
    eq(true, edges['so.fs>so.fs::w2@6[reg]'].inferred, 'not the lexical answer (the nearest preceding is the other w2): ~')
    eq(nil, edges['so.fs>so.fs::w2@8[reg]'].inferred, 'the lexical answer too: matched')
    eq('Forth', byid['so.fs::w2@6'].nsp)
    eq('wordlist@so.fs:4:3', byid['so.fs::w2@8'].nsp, 'made after DEFINITIONS: in the wordlist WORDLIST minted')
    eq(true, byid['so.fs::w2@8'].immediate)
    eq(nil, byid['so.fs::w2@6'].immediate)
    eq(nil, require('cartograph.validate').check(data).violations['node-field'], 'nsp / immediate are declared')
end)

test('forth order: a corpus that mints no second wordlist is untouched; one `vocabulary` switches the model on (CART-2181)', function ()
    local plain = { ['a.fs'] = 'also forth definitions previous\n: x ;\n: y x ;\nnowhere\n', ['b.fs'] = ': x ;\n' }
    local data = fixture(plain)
    for _, n in ipairs(data.nodes) do eq(nil, n.nsp, 'no wordlist field without a second wordlist: ' .. n.id) end
    for _, c in ipairs(data.calls) do eq(nil, c.why, 'no verdict field: ' .. c.callee); eq(nil, c.assume) end
    plain['c.fs'] = 'vocabulary v\n'
    local data2, byid2 = fixture(plain)
    eq('Forth', byid2['a.fs::x@1'].nsp, 'one vocabulary anywhere: every def records its wordlist')
    local nw = calls_of(data2, 'nowhere')
    eq('order-neutral', nw[1] and nw[1].assume, 'an external word carries the D2 marker')
end)

test('forth order: a def in a vocabulary outside the order is not-visible, with its holders; a derived switch makes it visible (CART-2181)', function ()
    local data, _, edges = fixture({ ['v.fs'] = table.concat({
        'vocabulary hidden',                                  -- 0
        'vocabulary other',                                   -- 1
        ': >hidden also hidden definitions previous ;',       -- 2: derived: current = hidden, order unchanged
        '>hidden',                                            -- 3
        ': secret ;',                                         -- 4: into hidden
        'forth definitions',                                  -- 5
        'only hidden secret',                                 -- 6: hidden on top: bound by the order
        'only other secret',                                  -- 7: neither hidden nor Forth searched: not-visible
        ': user secret ;',                                    -- 8: compile state, still out
        'only forth secret',                                  -- 9: Forth searched: it may be the host's, no claim
        's" x" evaluate secret',                              -- 10: an opaque effect: the order is unknown
    }, '\n') })
    local e = edges['v.fs>v.fs::secret@4[reg]']
    local at = {}
    for _, a in ipairs(e and e.at or {}) do at[#at + 1] = a.start.line end
    eq({ 6, 9, 10 }, at, 'bound where the order finds it, and where the walk defers to the old rules')
    local by = {}
    for _, c in ipairs(calls_of(data, 'secret')) do by[(c.why or '?') .. '/' .. (c.vis and c.vis.st or '-')] = c end
    local nv = by['not-visible/i']
    ok(nv, 'not-visible in interpret state: ' .. vim.inspect(vim.tbl_keys(by)))
    eq({ 7, 11 }, nv.occ)
    eq({ 'hidden' }, nv.vis.holders, 'the wordlist that holds it')
    eq({ 'other' }, nv.vis.order, 'and the order at the use')
    eq({ 8, 7 }, by['not-visible/c'] and by['not-visible/c'].occ, 'the compile-state use too')
    eq(2, vim.tbl_count(by), 'nothing else is claimed')
    -- the agent reads it per site (S1 is a filter over `why`): sites carries why, the state, holders and order
    local store = require 'cartograph.store'
    data.root = vim.fn.tempname()
    store.ingest(data)
    local rows = require('cartograph.agent').answer(store, 'sites', { name = 'secret' }).result
    local nvrow
    for _, r in ipairs(rows) do if r.why == 'not-visible' and r.vis.st == 'i' then nvrow = r end end
    ok(nvrow and nvrow.line == 8 and nvrow.vis.holders[1] == 'hidden', 'sites row: ' .. vim.inspect(rows))
end)

test('forth order: a later def binds a COMPILE-state use (a forward reference, ~), never an interpret-state one (CART-2181)', function ()
    local data, _, edges = fixture({ ['f.fs'] = table.concat({
        'vocabulary v',            -- 0
        'only v definitions',      -- 1: order [v], current v; Forth not searched
        'later',                   -- 2: interpret state: not yet defined
        ': user later ;',          -- 3: compile state: forward
        ': later ;',               -- 4
        'vocabulary w',            -- 5: (minted; keeps the model on)
    }, '\n') })
    local e = edges['f.fs::user@3>f.fs::later@4[ref]']
    ok(e and e.inferred, 'the compile-state use binds the later def, ~: ' .. vim.inspect(vim.tbl_keys(edges)))
    local nv
    for _, c in ipairs(calls_of(data, 'later')) do if c.why == 'not-visible' then nv = c end end
    ok(nv and nv.vis.st == 'i' and nv.occ[1] == 2, 'the interpret-state use is not bound forward')
end)

test('forth order: :noname compiles, a known top survives an unknown order, [IF] arms that disagree leave it unknown (CART-2181)', function ()
    local data, byid, edges = fixture({ ['k.fs'] = table.concat({
        'vocabulary a  vocabulary b  vocabulary other', -- 0
        'also a definitions previous  : ina ;',         -- 1: ina into a
        'also b definitions previous  : inb ;',         -- 2: inb into b
        'only other',                                   -- 3: order [other]
        ':noname definitions ; drop  : d1 ;',           -- 4: compiled, not run: current stays b
        'ina',                                          -- 5: not-visible
        's" x" evaluate',                               -- 6: order and current unknown
        'also a definitions previous  : ina2 ;',        -- 7: the top is known again: current a
        'only a',                                       -- 8
        '0 [if] forth [else] a [then]',                 -- 9: the arms disagree ([Forth] / [a]): unknown
        'inb',                                          -- 10: no claim (the old rules bind it)
    }, '\n') })
    local nv = {}
    for _, c in ipairs(data.calls) do if c.why == 'not-visible' then nv[c.callee] = c end end
    eq('b', byid['k.fs::d1@4'].nsp, ':noname did not run its body')
    ok(nv.ina and nv.ina.occ[1] == 5, 'a not-visible word: ' .. vim.inspect(vim.tbl_keys(nv)))
    eq('a', byid['k.fs::ina2@7'].nsp, '`also a definitions` knows current from the known top of an unknown order')
    eq(nil, nv.inb, 'after a disagreeing [IF] the walk claims nothing')
    ok(edges['k.fs>k.fs::inb@2[reg]'], 'and the old rules bind it')
end)

test('forth order: in an unknown region the newest def still RUNS, so a derived reset ends it; a def made with current unknown runs too (CART-2181)', function ()
    local _, byid = fixture({ ['u.fs'] = table.concat({
        'vocabulary t',                          -- 0
        ': reset  only t definitions ;',         -- 1: derived: sets the order completely
        's" x" evaluate  reset  : int ;',        -- 2: unknown, then reset runs (flat rule): int into t
        's" x" evaluate  vocabulary q',          -- 3: q made while current is unknown
        'only forth also q definitions  : inq ;', -- 4: the order misses q; q's def runs anyway: current q
    }, '\n') })
    eq('t', byid['u.fs::int@2'].nsp, 'the reset ran inside the unknown region (cross.fs LOCK -> turnkey)')
    eq('q', byid['u.fs::inq@4'].nsp, 'a vocabulary made while current was unknown still switches')
end)

test('forth order: an IMMEDIATE order word runs while a body compiles (cross.fs T / H), a plain one is compiled (CART-2181)', function ()
    local _, byid, edges = fixture({ ['i.fs'] = table.concat({
        'vocabulary cross  vocabulary target',          -- 0
        'only forth also target definitions  : tw ;',   -- 1: tw into target
        ': H  previous cross also ; immediate',         -- 2: H into target, as in cross.fs (found once T ran)
        'only forth also cross definitions',            -- 3: order [forth cross], current cross
        ': T  previous target also ; immediate',        -- 4
        ': plain  previous target also ;',              -- 5: not immediate (all three compiled with Forth searched)
        'only cross definitions',                       -- 6: order [cross]: Forth no longer searched
        ': user  T tw H ;',                             -- 7: T runs now: tw is visible inside the body
        ': user2  plain tw ;',                          -- 8: plain is compiled: tw stays invisible
        ': after ;',                                    -- 9: H ran: current/order back to cross
    }, '\n') })
    ok(edges['i.fs::user@7>i.fs::tw@1[ref]'], 'T switched the order at compile time')
    eq(true, byid['i.fs::T@4'].immediate)
    eq(nil, edges['i.fs::user2@8>i.fs::tw@1[ref]'] and 'bound' or nil, 'a non-immediate word does not run in a body')
    eq('cross', byid['i.fs::after@9'].nsp, 'the body did not change current; H restored the order')
end)

test('forth order: cross.fs\'s turnkey is DERIVED — a Constant holding a wordlist, `n set-order`, an xt executed, literal, value, defer (CART-2181)', function ()
    local data, byid = fixture({ ['t.fs'] = table.concat({
        'vocabulary target  vocabulary ghosts  vocabulary minimal  : fw ;', -- 0: fw in Forth
        "' ghosts >wordlist Constant ghosts-wordlist",                 -- 1: a Constant holding a wordlist
        ': turnkey  ghosts-wordlist 1 set-order also target definitions also minimal also ;', -- 2
        "' turnkey execute  : t1 ;  fw",                               -- 3: execute of a known xt: current target; fw unseen
        "only forth definitions  : wl-min [ ' minimal >wordlist ] literal ;", -- 4: literal folds a wordlist into a body
        'wl-min set-current  : m1 ;',                                  -- 5: current minimal
        "forth definitions  0 value vwl  ' ghosts >wordlist to vwl  vwl set-current  : g1 ;", -- 6: a value holding a wordlist
        "forth definitions  defer dd  ' turnkey is dd  only forth definitions  dd  : t2 ;", -- 7: a deferred word with a known `is`
    }, '\n') })
    eq('target', byid['t.fs::t1@3'].nsp, 'turnkey: Ghosts 1 set-order, also target definitions')
    local fw
    for _, c in ipairs(data.calls) do if c.callee == 'fw' and c.why == 'not-visible' then fw = c end end
    eq({ 'minimal', 'minimal', 'target', 'ghosts' }, fw and fw.vis.order, 'the whole order is known (the Constant held Ghosts)')
    eq('minimal', byid['t.fs::m1@5'].nsp)
    eq('ghosts', byid['t.fs::g1@6'].nsp)
    eq('target', byid['t.fs::t2@7'].nsp)
end)

test('forth order: roots that disagree about a shared file make no claim there; the old rules decide (CART-2181)', function ()
    local data, _, edges = fixture({
        ['defs.fs'] = ': fw ;\n',
        ['common.fs'] = 'fw\n',
        ['a.fs'] = 'include defs.fs\nvocabulary v  only v\ninclude common.fs\n', -- here fw is not visible
        ['b.fs'] = 'include defs.fs\ninclude common.fs\n',                      -- here it is
    })
    for _, c in ipairs(data.calls) do
        ok(not (c.file == 'common.fs' and c.why == 'not-visible'), 'one root alone does not decide: ' .. vim.inspect(c))
    end
    ok(edges['common.fs>defs.fs::fw@0[reg]'], 'the old rules bind it')
    local only_a = fixture({ ['defs.fs'] = ': fw ;\n', ['common.fs'] = 'fw\n',
        ['a.fs'] = 'include defs.fs\nvocabulary v  only v\ninclude common.fs\n' })
    local nv
    for _, c in ipairs(only_a.calls) do if c.file == 'common.fs' and c.why == 'not-visible' then nv = c end end
    ok(nv, 'with that root alone the claim is made')
end)

test('forth order: a root starts with the startup order (Forth Forth Root): replacing its top still searches Forth (CART-2181)', function ()
    local data, _, edges = fixture({ ['d.fs'] = table.concat({
        ': base ;',                                   -- 0: in Forth
        'vocabulary disassembler',                    -- 1
        'disassembler also definitions',              -- 2: gforth's arch/amd64/disasm.fs, no `only` first
        ': dis-word base ;',                          -- 3: Forth still searched below the replaced top
        'only disassembler  base',                    -- 4: after `only` the minimum: Forth gone
    }, '\n') })
    ok(edges['d.fs::dis-word@3>d.fs::base@0[ref]'], 'bound through the Forth below the top')
    local nv
    for _, c in ipairs(data.calls) do if c.callee == 'base' and c.why == 'not-visible' then nv = c end end
    ok(nv and nv.occ[1] == 4, 'and not-visible once `only` dropped it')
end)

test('forth order: a newer def made while current was unknown may shadow what the order finds: no claim (CART-2181)', function ()
    local data, _, edges = fixture({ ['s.fs'] = table.concat({
        'vocabulary v',            -- 0
        ': colour 1 ;',            -- 1: in Forth
        's" x" evaluate',          -- 2: current unknown
        ': colour 2 ;',            -- 3: into the unknown wordlist
        'only forth  colour',      -- 4: the order finds colour@1, but colour@3 may shadow it
    }, '\n') })
    local e = edges['s.fs>s.fs::colour@1[reg]']
    eq(nil, e, 'the older def is not claimed')
    ok(edges['s.fs>s.fs::colour@3[reg]'], 'the old rules decide (nearest preceding)')
    _ = data
end)

test('forth order: a locals declaration runs nothing, and its names make no claim (gforth `{ }`, Forth-2012 `{: :}`) (CART-2181)', function ()
    local data, byid = fixture({ ['l.fs'] = table.concat({
        'vocabulary locals',                                  -- 0
        ': {  also locals definitions ; immediate',           -- 1: gforth-like: `{` switches current
        'only locals',                                        -- 2: Forth not searched (so a claim COULD be made)
        ': user  { a b -- c }  a b ;',                        -- 3: a declaration: nothing runs, a / b are locals
        ': user2  {: x :}  x ;',                              -- 4
        ': after ;',                                          -- 5: current unchanged by the `{` above
    }, '\n') })
    eq(byid['l.fs::user@3'].nsp, byid['l.fs::after@5'].nsp, '`{` did not run')
    for _, c in ipairs(data.calls) do
        ok(not (c.why == 'not-visible' and (c.callee == 'a' or c.callee == 'b' or c.callee == 'x' or c.callee == 'c')),
            'a local name is not claimed: ' .. c.callee)
    end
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

-- ── words made by a defining word (CART-2232) ──
test('forth order: a word whose body runs a definer is a defining word; each interpret-state use defines the next name (CART-2232)', function ()
    local data, byid, edges = fixture({ ['c.fs'] = table.concat({
        'vocabulary v',                                -- 0 (the corpus mints a wordlist: the walk is on)
        ': const  create , does> @ ;',                 -- 1: CREATE ... DOES>
        ': konst  const ;',                            -- 2: calls a defining word: one too
        '5 const five',                                -- 3: five is a def
        '6 konst six',                                 -- 4
        ': user  five six ;',                          -- 5: both bind to the made defs
        ': inner  const seven ;',                      -- 6: compile state: `seven` is not defined
        ': in-brackets  [ 8 const eight ] eight ;',    -- 7: interpret state inside a body: eight is a def
        's" x" evaluate  9 const nine',                -- 8: order unknown: const runs (flat rule) but makes nothing
    }, '\n') })
    eq('var', byid['c.fs::five@3'] and byid['c.fs::five@3'].kind, 'five is made by const (CREATE: a var)')
    ok(byid['c.fs::six@4'], 'six is made through konst')
    ok(edges['c.fs::user@5>c.fs::five@3[use]'], 'a later use binds the made def')
    ok(edges['c.fs>c.fs::const@1[reg]'], 'the defining word itself is still a call')
    eq(nil, byid['c.fs::seven@6'], 'a defining word compiled in a body defines nothing now')
    ok(byid['c.fs::eight@7'], 'between [ and ] it runs')
    eq(nil, byid['c.fs::nine@8'], 'only a defining word the ORDER binds makes a def, never a fallback')
    for _, c in ipairs(data.calls) do ok(c.callee ~= 'five' and c.callee ~= 'six', 'the made name is a def site, not a use: ' .. c.callee) end
    eq(nil, edges['c.fs::in-brackets@7>c.fs::eight@7[use]'] and #edges['c.fs::in-brackets@7>c.fs::eight@7[use]'].at ~= 1 or nil, 'the def site is not a use')
end)

test('forth order: a homonym defines nothing where the order does not bind the defining one (CART-2232)', function ()
    local data, byid = fixture({ ['h.fs'] = table.concat({
        ': mark ;',                                    -- 0: Forth's plain `mark`
        'vocabulary meta  also meta definitions',      -- 1
        ': mark  create 0 , ;',                        -- 2: meta's `mark` is a defining word
        'previous definitions',                        -- 3: meta out of the order
        'mark plain',                                  -- 4: Forth's mark: `plain` is just a word
        'also meta  mark made',                        -- 5: meta's mark: `made` is a def
    }, '\n') })
    eq(nil, byid['h.fs::plain@4'], 'Forth`s mark makes nothing')
    ok(byid['h.fs::made@5'], 'meta`s mark makes `made`')
    local pl
    for _, c in ipairs(data.calls) do if c.callee == 'plain' then pl = c end end
    ok(pl, 'plain stays a (unresolved) mention')
end)

test('forth order: a word made by cross.fs `Builder` is a defining word (dialect option cross, CART-2232)', function ()
    local root = vim.fn.tempname(); vim.fn.mkdir(root, 'p')
    local fd = assert(io.open(root .. '/b.fs', 'w'))
    fd:write(table.concat({ 'vocabulary target', 'Builder AConstant', '10 AConstant ten', ': use-it ten ;' }, '\n'))
    fd:close()
    local data = tok.extract(root, { dialect_options = { forth = { cross = true } } })
    vim.fn.delete(root, 'rf')
    local ten, edge
    for _, n in ipairs(data.nodes) do if n.name == 'ten' then ten = n end end
    for _, e in ipairs(data.edges) do if e.to == (ten and ten.id) then edge = e end end
    ok(ten and ten.kind == 'var', 'AConstant makes ten: ' .. vim.inspect(ten))
    ok(edge, 'and its use binds it')
end)

test('forth order: only a straight-line body is a defining word; a loop or a branch that parses is not (CART-2232)', function ()
    local _, byid = fixture({ ['s.fs'] = table.concat({
        'vocabulary v',                                -- 0
        ': maker  create 0 , ;',                       -- 1: straight-line: a defining word
        ': loopy  begin maker again ;',                -- 2: a loop around it: not one
        ': iffy  0 if maker then ;',                   -- 3: a branch: not one
        'loopy l1  iffy i1  maker m1',                 -- 4
        ': iffy2  0 if create 0 , then ;',             -- 5: a definer directly under a branch: not one either
        'iffy2 i3',                                    -- 6
    }, '\n') })
    ok(byid['s.fs::m1@4'], 'the straight-line maker makes m1')
    eq(nil, byid['s.fs::l1@4'], 'a loop is not a defining word')
    eq(nil, byid['s.fs::i1@4'], 'a branch is not a defining word')
    eq(nil, byid['s.fs::i3@6'], 'nor a definer directly under a branch')
end)

test('forth order: a postponed [IF]-family word is compiled, not a conditional (cross.fs `: [IF] 0= IF postpone [ELSE] THEN ;`) (CART-2181)', function ()
    local _, byid = fixture({ ['p.fs'] = table.concat({
        'vocabulary v',                                   -- 0
        '0 [IF]',                                         -- 1: a frame opens (snapshot: current Forth)
        'only v definitions',                             -- 2: current v
        ': x  0= IF postpone [ELSE] THEN ; immediate',    -- 3: a postponed [ELSE]: no arm switch here
        '[THEN]',                                         -- 4
    }, '\n') })
    eq('v', byid['p.fs::x@3'].nsp, 'the postponed [ELSE] did not restore the [IF] snapshot')
end)

test('forth order: a derived body that reaches itself again is cut at once, not after an exponential walk (CART-2181)', function ()
    -- `r` calls the deferred `d2` twice and `d2` is `r`: without the re-entry guard every level runs both calls to the
    -- depth cap (2^24 runs, one UNKNOWN event each); with it the second entry is UNKNOWN right away
    local O = require 'cartograph.providers.forthorder'
    local walk, events = O.walk, 0
    O.walk = function (c)
        c.on_unknown = function () events = events + 1; if events > 1000 then error('exponential re-entry') end end
        return walk(c)
    end
    local ok_, err = pcall(fixture, { ['r.fs'] = table.concat({
        'vocabulary v',                        -- 0
        'defer d2',                            -- 1
        ': r  d2 d2 also previous ;',          -- 2: an order effect, so the body runs exactly
        "' r is d2",                           -- 3
        'r',                                   -- 4
    }, '\n') })
    O.walk = walk
    ok(ok_, 'the walk finished: ' .. tostring(err))
    ok(events <= 4, 'one UNKNOWN per re-entry, not an exponential walk: ' .. events)
end)

test('forth order: an order effect under control flow that is the IDENTITY on every path keeps the order known (cross.fs Make-Ghost, CART-2181)', function ()
    local data, byid = fixture({ ['g.fs'] = table.concat({
        'vocabulary ghosts  vocabulary target  variable flag',
        "' ghosts >wordlist constant ghosts-wl",                          -- 1
        ': make-ghost  get-current >r ghosts-wl set-current  r> set-current ;', -- 2: save / restore current
        ': ghost  flag @ if make-ghost then ;',                           -- 3: under an IF, but the identity
        ': bad  flag @ if also then ;',                                    -- 4: one arm changes the order: unknown
        ': swing  flag @ if also else previous then ;',                    -- 5: each arm alone changes it: unknown
        'only forth also target definitions  ghost  : after ;',            -- 6
        'only forth also target definitions  bad  : after2 ;',             -- 7
        'only forth also target definitions  swing  : after3 ;',           -- 8
        ': tailchg  flag @ if then also ;',                               -- 9: the LAST segment changes the order
        'only forth also target definitions  tailchg  : after4 ;',         -- 10
        ': pick  flag @ if get-current else get-current then also previous ;', -- 11: identity, but the stack is unknown
        'only forth also target definitions  forth definitions  pick set-current  : after5 ;', -- 12
        ': dual  [IF] also [ELSE] previous [THEN] ;',                     -- 13: both [IF] arms compiled, each its own segment
        'only forth also target definitions  dual  : after6 ;',            -- 14
        ': pre  also [IF] previous [THEN] ;',                              -- 15: split at [IF] too: [also] alone is no identity
        'only forth also target definitions  pre  : after7 ;',             -- 16
        ': post  [IF] also [THEN] previous ;',                             -- 17: split at [THEN]: [previous] alone is none
        'only forth also target definitions  post  : after8 ;',            -- 18
    }, '\n') })
    eq('target', byid['g.fs::after@6'].nsp, 'ghost changes neither order nor current on any path')
    eq(nil, byid['g.fs::after2@7'].nsp, 'one arm adds to the order: current unknown after it')
    eq(nil, byid['g.fs::after3@8'].nsp, '`if also else previous then` is no identity either')
    eq(nil, byid['g.fs::after4@10'].nsp, 'a change after the last control point is seen too')
    eq(nil, byid['g.fs::after5@12'].nsp, 'an identity body keeps order and current, not its stack: what it leaves is unknown')
    eq(nil, byid['g.fs::after6@14'].nsp, '`[IF] also [ELSE] previous [THEN]` in a body: each arm is a segment, no identity')
    eq(nil, byid['g.fs::after7@16'].nsp, '`also [IF] previous [THEN]`: no identity')
    eq(nil, byid['g.fs::after8@18'].nsp, '`[IF] also [THEN] previous`: no identity')
    _ = data
end)

test('forth order: the identity probe raises no UNKNOWN events of its own — only a body that RUNS does (CART-2181)', function ()
    local O = require 'cartograph.providers.forthorder'
    local walk, events = O.walk, {}
    O.walk = function (c)
        c.on_unknown = function (site, why) events[#events + 1] = tostring(site) .. ' ' .. tostring(why) end
        return walk(c)
    end
    local ok_, err = pcall(fixture, { ['p.fs'] = table.concat({
        'vocabulary v  variable flag',
        ': opq  flag @ if s" x" evaluate then ;',  -- 1: probed when compiled (an opaque word under an IF), never run
        'opq',                                       -- 2: runs: ONE event
    }, '\n') })
    O.walk = walk
    ok(ok_, tostring(err))
    eq(1, #events, 'only the run raises an event: ' .. vim.inspect(events))
end)

test('forth order: a body\'s own program ends at does> — the children\'s runtime neither poisons the order nor makes a definer (CART-2181)', function ()
    local _, byid = fixture({ ['d.fs'] = table.concat({
        'vocabulary ghosts  vocabulary target',
        "' ghosts >wordlist constant ghosts-wl",                                                  -- 1
        ': maker  get-current >r ghosts-wl set-current  create 0 ,  r> set-current  does> s" x" evaluate ;', -- 2
        'only forth also target definitions  maker m1  : after ;',                                -- 3
        ': kid  does> create 0 , ;',                                                              -- 4: a definer only after does>
        'kid k1',                                                                                 -- 5
    }, '\n') })
    eq('target', byid['d.fs::after@3'].nsp, 'maker restores current before its does>: the order stays known')
    ok(byid['d.fs::m1@3'], 'maker is a defining word')
    eq(nil, byid['d.fs::k1@5'], 'a definer after does> is the children\'s, not kid\'s')
end)

test('forth order: control flow only in the DOES> part still keeps a body from being a defining word (CART-2181, CART-2232)', function ()
    -- the does> cut is for the ORDER (what runs when the body runs); whether a body defines is CART-2232's rule, and
    -- there control flow anywhere blocks it
    local _, byid = fixture({ ['c.fs'] = table.concat({
        'vocabulary v',                                       -- 0
        ': mk  create , does> @ if 1 then ;',                 -- 1: control flow only after does>
        ': plain  create , does> @ ;',                        -- 2
        '5 mk n1  6 plain n2',                                -- 3
    }, '\n') })
    eq(nil, byid['c.fs::n1@3'], 'mk has control flow (in its does> part): it defines nothing')
    ok(byid['c.fs::n2@3'], 'plain is a defining word')
end)

test('forth order: a deferred word that is its own target is cut at the depth cap, not followed forever (CART-2181)', function ()
    -- openfirmware cpu/x86/assem.fth: `defer here  forth ' here  assembler is here`, then `(asm,)` calls it under an IF.
    -- The identity probe runs that body; the defer hop is a tail call, so without the cap the walk spins (no stack
    -- overflow, no UNKNOWN event to count): an instruction-count hook turns the spin into an error
    local O = require 'cartograph.providers.forthorder'
    local walk, whys = O.walk, {}
    O.walk = function (c)
        c.on_unknown = function (_, why) whys[#whys + 1] = why end
        return walk(c)
    end
    jit.off()
    local n = 0
    debug.sethook(function () n = n + 1; if n > 200 then error('the defer hop spins') end end, '', 1000000)
    local ok_, err = pcall(fixture, { ['h.fs'] = table.concat({
        'vocabulary v',                                        -- 0
        'defer here',                                          -- 1
        "' here is here",                                      -- 2: the walk binds `' here` to the new defer
        ': put  if here also previous then ;',                 -- 3: an order effect under control flow: probed
        'here',                                                -- 4: and run at interpret state
    }, '\n') })
    debug.sethook(); jit.on()
    O.walk = walk
    ok(ok_, 'the walk finished: ' .. tostring(err))
    ok(vim.tbl_contains(whys, 'recursion'), 'the self-target is UNKNOWN as recursion: ' .. table.concat(whys, ', '))
end)

test('forth order: what the identity probe writes stays in the probe — a probed `is` arms no deferred word (CART-2181)', function ()
    -- `arm` is an order effect under control flow that is the identity, so it is probed; its `is hook` runs on proxies.
    -- Leaked, `hook` would run `sw` at line 4 and put `after` in v; kept, `hook` has no known target: UNKNOWN
    local O = require 'cartograph.providers.forthorder'
    local walk, whys = O.walk, {}
    O.walk = function (c)
        c.on_unknown = function (_, why) whys[#whys + 1] = why end
        return walk(c)
    end
    local _, byid = fixture({ ['m.fs'] = table.concat({
        'vocabulary v',                                                  -- 0
        'defer hook',                                                    -- 1
        ': sw  also v definitions previous ;',                           -- 2: an order effect, straight-line
        ": arm  if ['] sw is hook then get-current set-current ;",       -- 3: probed: the identity on every path
        'hook',                                                          -- 4
        ': after ;',                                                     -- 5
    }, '\n') })
    O.walk = walk
    ok(vim.tbl_contains(whys, 'deferred hook'), 'hook has no target outside the probe: ' .. table.concat(whys, ', '))
    ok(byid['m.fs::after@5'] and byid['m.fs::after@5'].nsp ~= 'v', 'the probe\'s `is` did not leak: ' .. tostring(byid['m.fs::after@5'] and byid['m.fs::after@5'].nsp))
end)
