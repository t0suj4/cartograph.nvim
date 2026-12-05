-- CART-0748: three bounded fixpoints exited on their round counter SILENTLY — `changed` still true, the map incomplete,
-- and used as if converged. The two interface fixpoints feed the liveness alibis (an incomplete service / impl map makes a
-- framework-reached member read unreached: the false `absent` that licenses a deletion). Exhaustion is now RECORDED —
-- data.unconverged, reported by census — and keyaccess's forwarder fixpoint returns it. The limits are not raised.
local ts = require 'cartograph.providers.treesitter'
local census = require 'cartograph.census'

local function tree(files)
    local root = vim.fn.tempname()
    for rel, text in pairs(files) do
        vim.fn.mkdir(vim.fn.fnamemodify(root .. '/' .. rel, ':h'), 'p')
        local fd = assert(io.open(root .. '/' .. rel, 'w')); fd:write(text); fd:close()
    end
    return root
end
-- IService (a java service marker) <- A <- B, and Impl implements B: one round changes both maps
local JAVA = {
    ['src/IService.java'] = 'public interface IService {}\n',
    ['src/A.java'] = 'public interface A extends IService { void run(); }\n',
    ['src/B.java'] = 'public interface B extends A {}\n',
    ['src/Impl.java'] = 'public class Impl implements B { public void run() {} }\n',
    ['src/Use.java'] = 'public class Use { void go(A a) { a.run(); } }\n',
}

test('fixpoints: an interface fixpoint that runs out of rounds is RECORDED and census says so; a converged one is not (CART-0748)', function ()
    if not parser_available('java') then skip 'no java parser' end
    local root = tree(JAVA)
    local d = ts.extract(root)
    eq(nil, d.unconverged and next(d.unconverged), 'at the default limit both converge: nothing recorded')
    eq({}, census.take(d).unconverged)
    local was = ts.FIXPOINT_ROUNDS
    ts.FIXPOINT_ROUNDS = 1
    local okx, d1 = pcall(ts.extract, root)
    ts.FIXPOINT_ROUNDS = was
    ok(okx, tostring(d1))
    eq({ 'interface-pushup:java', 'service-marker:java' }, census.take(d1).unconverged,
        'one round, still changing: both maps are incomplete, and said')
    local rep = census.report(d1)
    local lines = type(rep) == 'table' and table.concat(rep, '\n') or tostring(rep)
    ok(lines:find('UNCONVERGED', 1, true), 'the report says it')
    -- a relink at the default limit converges again and clears the record
    ts.relink(d1)
    eq({}, census.take(d1).unconverged, 'converged on relink: the record is cleared')
    vim.fn.delete(root, 'rf')
end)

test('keyaccess: the forwarder fixpoint returns whether it ran out of rounds (CART-0748)', function ()
    if not parser_available('php') then skip 'no php parser' end
    local root = tree({ ['f.php'] = '<?php\n$g_theme = \'dark\';\n'
        .. "function opt_get_global( $p_name ) {\n    return $GLOBALS['g_' . $p_name];\n}\n"
        .. 'function opt_get( $p_name ) {\n    return opt_get_global( $p_name );\n}\n'
        .. "function show() {\n    return opt_get( 'theme' );\n}\n" })
    local store = require 'cartograph.store'
    store.ingest(ts.extract(root))
    local K = require 'cartograph.keyaccess'
    local _, _, ex = K.accessors(store)
    eq(nil, ex, 'converged: the round after the forwarder adds nothing')
    local was = K.MAXROUNDS
    K.MAXROUNDS = 1
    local _, _, ex1 = K.accessors(store)
    K.MAXROUNDS = was
    eq(true, ex1, 'one round that still added a forwarder: incomplete, and said')
    vim.fn.delete(root, 'rf')
end)
