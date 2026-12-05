-- CART-1385 (F17, the design corpus's examples/java-locator-callee): arity was never consulted at the CALLEE end.
-- `Beans.getBean(AttachmentChecker.class).isValid(file)` — the locator resolved and the receiver's type was inferred
-- (class-literal, CART-1077), yet the chained call stayed refused because the target overloads isValid on ARITY
-- (File / File, Set, String, Set). The return-type rounds now let the call's argument count decide among overloads
-- of ONE class (M._arity_pick, the arity pass's own sound rule), and refusal evidence carries the call's argc and each
-- candidate's arity. Negative guards: a same-count TYPE overload stays refused; varargs never wins over a fixed arity.
local ts = require 'cartograph.providers.treesitter'
local store = require 'cartograph.store'
local lint = require 'cartograph.lint'

local P = 'src/main/java/com/example/upload/'
local BEANS = 'package com.example.upload;\npublic final class Beans {\n    private static Context context;\n'
    .. '    public static <T> T getBean(Class<T> type) { return context.lookup(type); }\n}\n'
local CONTEXT = 'package com.example.upload;\npublic interface Context {\n    <T> T lookup(Class<T> type);\n'
    .. '    <T> T lookup(String name, Class<T> type);\n}\n'
local SINGLE = {
    [P .. 'Beans.java'] = BEANS, [P .. 'Context.java'] = CONTEXT,
    [P .. 'AttachmentChecker.java'] = table.concat({
        'package com.example.upload;', 'import java.io.File;', 'import java.util.Set;',
        'public class AttachmentChecker {',
        '    private Set<String> denied; private String deniedPattern; private Set<String> allowed;',
        '    public boolean isValid(File file) {',
        '        return this.isValid(file, this.denied, this.deniedPattern, this.allowed);',
        '    }',
        '    public boolean isValid(File file, Set<String> denied, String deniedPattern, Set<String> allowed) {',
        '        return file != null && allowed != null;',
        '    }', '}', '' }, '\n'),
    [P .. 'InputDialog.java'] = 'package com.example.upload;\npublic class InputDialog {\n    private String text;\n'
        .. '    protected boolean isValid() { return text != null; }\n}\n',
    [P .. 'UploadHandler.java'] = table.concat({
        'package com.example.upload;', 'import java.io.File;', 'public class UploadHandler {',
        '    public boolean accept(File dir, String name) {', '        File file = new File(dir, name);',
        '        return Beans.getBean(AttachmentChecker.class).isValid(file);', '    }', '}', '' }, '\n'),
}
local NEGATIVE = {
    [P .. 'Beans.java'] = BEANS, [P .. 'Context.java'] = CONTEXT,
    [P .. 'AttachmentChecker.java'] = table.concat({
        'package com.example.upload;', 'import java.io.File;', 'public class AttachmentChecker {',
        '    public boolean isValid(File file) { return file != null; }',
        '    public boolean isValid(String path) { return path != null; }',
        '    public boolean check(File file, String... tags) { return file != null; }',
        '    public boolean check(File file, String tag) { return file != null; }', '}', '' }, '\n'),
    [P .. 'UploadHandler.java'] = table.concat({
        'package com.example.upload;', 'import java.io.File;', 'public class UploadHandler {',
        '    public boolean sameArity(File file) { return Beans.getBean(AttachmentChecker.class).isValid(file); }',
        '    public boolean varargsOrFixed(File file) { return Beans.getBean(AttachmentChecker.class).check(file, "x"); }',
        '}', '' }, '\n'),
}

local function extract(files)
    local root = vim.fn.tempname()
    for rel, text in pairs(files) do
        vim.fn.mkdir(vim.fn.fnamemodify(root .. '/' .. rel, ':h'), 'p')
        local fd = assert(io.open(root .. '/' .. rel, 'w')); fd:write(text); fd:close()
    end
    local d = ts.extract(root)
    d.root = root
    local by, at = {}, {}
    for _, n in ipairs(d.nodes) do by[n.id] = n end
    for _, c in ipairs(d.calls) do at[c.file:gsub('^.*/', '') .. ':' .. (c.line + 1) .. ':' .. c.callee] = c end
    return d, by, at, root
end

test('java: a chained call on an inferred receiver picks the overload its ARGUMENT COUNT names; this.m(4 args) too (CART-1385)', function ()
    if not parser_available('java') then skip 'no java parser' end
    local d, by, at, root = extract(SINGLE)
    local chain = at['UploadHandler.java:6:isValid']
    ok(chain.to, 'resolved, not refused: ' .. vim.inspect(chain.refused))
    eq('AttachmentChecker::isValid', by[chain.to].name)
    eq(1, #by[chain.to].params, 'the 1-argument overload, not the 4 nor InputDialog\'s 0')
    local four = at['AttachmentChecker.java:7:isValid']
    eq(4, four.to and #by[four.to].params, 'this.isValid(4 args) -> the 4-parameter overload')
    vim.fn.delete(root, 'rf')
end)

test('java: arity decides nothing between same-count TYPE overloads, and never picks varargs over a fixed arity (CART-1385)', function ()
    if not parser_available('java') then skip 'no java parser' end
    local _, _, at, root = extract(NEGATIVE)
    local same = at['UploadHandler.java:4:isValid']
    eq(nil, same.to, 'isValid(File) / isValid(String): one argument each — refused')
    eq('ambiguous', same.refused and same.refused.rule)
    local va = at['UploadHandler.java:5:check']
    eq(nil, va.to, 'check(File, String...) / check(File, String) with 2 arguments: both accept — refused, never the varargs one')
    vim.fn.delete(root, 'rf')
end)

test('alibi: a refusal\'s evidence carries the call\'s ARGUMENT COUNT and each candidate\'s ARITY (CART-1385)', function ()
    if not parser_available('java') then skip 'no java parser' end
    local d, _, _, root = extract(NEGATIVE)
    store.ingest(d)
    local ctx = lint.alibi(store)
    local found
    for _, n in ipairs(store.data.nodes) do
        if n.name == 'AttachmentChecker::check' and n.variadic then
            for _, b in ipairs(ctx(n).blockers or {}) do
                if b.kind == 'refusal-shadow' then
                    for _, s in ipairs(b.evidence.sites) do if s.callee == 'check' then found = s end end
                end
            end
        end
    end
    ok(found, 'the varargs overload is shadowed by the refused call')
    eq(2, found.argc, 'the call passes two arguments')
    local ar = vim.deepcopy(found.arities); table.sort(ar, function (a, b) return tostring(a) < tostring(b) end)
    eq({ '1+', 2 }, { ar[1], ar[2] }, 'a varargs candidate reads `1+` (its fixed prefix and more), the fixed one 2')
    vim.fn.delete(root, 'rf')
end)

test('alibi: a Lua `:` call\'s argument count is what it WRITES — the receiver argv[1] is not counted (CART-1385)', function ()
    if not parser_available('lua') then skip 'no lua parser' end
    local d, _, _, root = extract({
        ['a.lua'] = 'local A = {}\nfunction A:go(x) return x end\nreturn A\n',
        ['b.lua'] = 'local B = {}\nfunction B:go(x) return x end\nreturn B\n',
        ['c.lua'] = 'local function f(o) return o:go(1) end\nreturn f\n' })
    store.ingest(d)
    local ctx = lint.alibi(store)
    local site
    for _, n in ipairs(store.data.nodes) do
        if n.name == 'A:go' then
            for _, b in ipairs(ctx(n).blockers or {}) do
                for _, s in ipairs((b.kind == 'refusal-shadow' and b.evidence.sites) or {}) do if s.callee == 'go' then site = s end end
            end
        end
    end
    ok(site, 'the refused o:go(1) shadows A:go')
    eq(1, site.argc, 'one written argument, not two')
    vim.fn.delete(root, 'rf')
end)

test('java: arity never chooses between two CLASSES of one name — a same-named class elsewhere is another receiver (CART-1385)', function ()
    if not parser_available('java') then skip 'no java parser' end
    -- two AttachmentChecker classes, NEITHER in the caller's package (so no package rule prefers one): one takes four
    -- arguments, the other one — the count would "match" the second, which would be a guess at the receiver's class
    local files = {
        [P .. 'Beans.java'] = BEANS, [P .. 'Context.java'] = CONTEXT,
        ['src/main/java/com/example/a/AttachmentChecker.java'] = 'package com.example.a;\nimport java.io.File;\n'
            .. 'public class AttachmentChecker {\n    public boolean isValid(File f, String a, String b, String c) { return f != null; }\n}\n',
        ['src/main/java/com/example/b/AttachmentChecker.java'] = 'package com.example.b;\nimport java.io.File;\n'
            .. 'public class AttachmentChecker {\n    public boolean isValid(File f) { return f != null; }\n}\n',
        [P .. 'UploadHandler.java'] = 'package com.example.upload;\nimport java.io.File;\npublic class UploadHandler {\n'
            .. '    public boolean accept(File file) { return Beans.getBean(AttachmentChecker.class).isValid(file); }\n}\n',
    }
    local _, _, at, root = extract(files)
    local c = at['UploadHandler.java:4:isValid']
    eq(nil, c.to, 'two classes of one name: the count decides nothing — resolved to ' .. tostring(c.to))
    vim.fn.delete(root, 'rf')
end)

-- CART-2382 (the user's ruling: "refuse a lone same-package candidate whose arity cannot take the call; the refusal names
-- the candidate and the mismatch; varargs methods count as able to take extra arguments"): `isValid(file)` had landed on
-- the same-package class's ONLY isValid, which takes four arguments.
local LONE = {
    [P .. 'Beans.java'] = BEANS, [P .. 'Context.java'] = CONTEXT,
    [P .. 'AttachmentChecker.java'] = table.concat({
        'package com.example.upload;', 'import java.io.File;', 'public class AttachmentChecker {',
        '    public boolean isValid(File f, String a, String b, String c) { return f != null; }',
        '    public boolean tags(File f, String g, String... t) { return f != null; }',
        '    public boolean one(File f) { return f != null; }', '}', '' }, '\n'),
    ['src/main/java/com/example/other/Other.java'] = 'package com.example.other;\nimport java.io.File;\n'
        .. 'public class Other {\n    public boolean far(File f, String a) { return f != null; }\n}\n',
    [P .. 'UploadHandler.java'] = table.concat({
        'package com.example.upload;', 'import java.io.File;', 'import com.example.other.Other;', 'public class UploadHandler {',
        '    public boolean chain(File file) { return Beans.getBean(AttachmentChecker.class).isValid(file); }', -- 5
        '    public boolean typed(AttachmentChecker c, File file) { return c.isValid(file); }',                  -- 6
        '    public boolean many(AttachmentChecker c, File file) { return c.tags(file, "g", "a", "b"); }',       -- 7
        '    public boolean few(AttachmentChecker c, File file) { return c.tags(file); }',                        -- 8
        '    public boolean ok1(AttachmentChecker c, File file) { return c.one(file); }',                         -- 9
        '    public boolean far(Other o, File file) { return o.far(file); }',                                     -- 10
        '}', '' }, '\n'),
}

test('java: a LONE same-package candidate whose arity cannot take the call is refused `arity`, naming it and the mismatch (CART-2382)', function ()
    if not parser_available('java') then skip 'no java parser' end
    local d, by, at, root = extract(LONE)
    for _, key in ipairs({ 'UploadHandler.java:5:isValid', 'UploadHandler.java:6:isValid' }) do
        local c = at[key]
        eq(nil, c.to, key .. ' is not linked')
        eq('arity', c.refused and c.refused.rule, key)
        eq('AttachmentChecker::isValid', by[c.refused.cands[1]].name, 'the candidate is named')
        eq({ 1, 4 }, { c.refused.argc, c.refused.arity }, 'and the mismatch: one argument, four parameters')
    end
    for _, e in ipairs(d.edges) do
        ok(not (e.kind == 'ref' and e.to:find('isValid', 1, true)), 'no ref edge to the refused candidate: ' .. e.from)
    end
    -- varargs take extra arguments; too FEW for the fixed prefix is the mismatch
    ok(at['UploadHandler.java:7:tags'].to, 'tags(File, String, String...) takes four arguments')
    local few = at['UploadHandler.java:8:tags']
    eq(nil, few.to); eq({ 'arity', 1, '2+' }, { few.refused and few.refused.rule, few.refused.argc, few.refused.arity })
    ok(at['UploadHandler.java:9:one'].to, 'a count that fits stays linked')
    -- the rule is about the SAME package: an imported class's method is not this rule's (whatever else decides it)
    eq(nil, at['UploadHandler.java:10:far'].refused and at['UploadHandler.java:10:far'].refused.rule == 'arity' or nil,
        'another package: not refused by the same-package arity rule')
    -- relink keeps the refusal
    ts.relink(d)
    for _, c in ipairs(d.calls) do
        if c.file:find('UploadHandler', 1, true) and c.callee == 'isValid' then eq('arity', c.refused and c.refused.rule, 'after relink') end
    end
    vim.fn.delete(root, 'rf')
end)
