-- CART-2321: a go file belongs to its NEAREST go.mod. The import lookup started at the graph root and walked up, so a
-- root CONTAINING several modules (microservices-demo: one go.mod per service, each vendoring its own genproto/) had no
-- module: `pb "…/src/checkoutservice/genproto"` resolved to nothing and `pb.RegisterCheckoutServiceServer` was refused
-- `ambiguous` among four vendored copies. The importing file's own module answers first now; a sub-module importing
-- its PARENT module (go's `replace ../`) still reaches it through the root's module, as before.

local ts = require 'cartograph.providers.treesitter'

local GEN = 'package genproto\n\nfunc RegisterSvc(s int) int { return s }\n'
local function build(files)
    local root = vim.fn.tempname()
    for f, s in pairs(files) do
        vim.fn.mkdir(vim.fn.fnamemodify(root .. '/' .. f, ':h'), 'p')
        local fd = assert(io.open(root .. '/' .. f, 'w')); fd:write(s); fd:close()
    end
    local d = ts.extract(root); d.root = root
    local cv, to = require('cartograph.callview').of(d), {}
    for i = 1, cv.n do to[cv.get(i, 'file') .. ':' .. cv.get(i, 'line')] = cv.get(i, 'to') or false end
    vim.fn.delete(root, 'rf')
    return to
end

test('gomultimod: under a root holding SIBLING modules (no go.mod at the root), a package-qualified call resolves to its own module\'s vendored copy (CART-2321)', function ()
    if not parser_available('go') then skip 'no go parser' end
    local to = build({
        ['svc/a/go.mod'] = 'module example.com/demo/svc/a\n\ngo 1.21\n',
        ['svc/a/genproto/gen.go'] = GEN,
        ['svc/a/main.go'] = 'package main\n\nimport (\n\tpb "example.com/demo/svc/a/genproto"\n\t"example.com/elsewhere/genproto"\n'
            .. '\tab "example.com/demo/svc/ab/genproto"\n)\n\n'
            .. 'func main() {\n\tpb.RegisterSvc(1)\n\tgenproto.RegisterSvc(2)\n\tab.RegisterSvc(3)\n}\n',
        ['svc/b/go.mod'] = 'module example.com/demo/svc/b\n\ngo 1.21\n',
        ['svc/b/genproto/gen.go'] = GEN,
        ['svc/b/main.go'] = 'package main\n\nimport pb "example.com/demo/svc/b/genproto"\n\nfunc main() {\n\tpb.RegisterSvc(1)\n}\n',
    })
    eq('svc/a/genproto/gen.go::RegisterSvc@2', to['svc/a/main.go:9'], 'svc/a\'s own copy, not svc/b\'s')
    eq('svc/b/genproto/gen.go::RegisterSvc@2', to['svc/b/main.go:5'], 'and svc/b\'s')
    eq(false, to['svc/a/main.go:10'], 'a module that is not in the tree names no directory here')
    eq(false, to['svc/a/main.go:11'], '…nor one whose path merely STARTS with this module\'s (svc/ab is not inside svc/a)')
end)

test('gomultimod: a SUB-module importing its parent module (go\'s replace ../) still resolves through the root\'s go.mod (CART-2321)', function ()
    if not parser_available('go') then skip 'no go parser' end
    local to = build({
        ['go.mod'] = 'module example.com/top\n\ngo 1.21\n',
        ['shared/util.go'] = 'package shared\n\nfunc Helper() int { return 1 }\n',
        ['other/util.go'] = 'package other\n\nfunc Helper() int { return 2 }\n', -- (two Helpers: no unique-name join can stand in)
        ['tool/go.mod'] = 'module example.com/top/tool\n\ngo 1.21\n\nreplace example.com/top => ../\n',
        ['tool/main.go'] = 'package main\n\nimport "example.com/top/shared"\n\nfunc main() {\n\tshared.Helper()\n}\n',
    })
    eq('shared/util.go::Helper@2', to['tool/main.go:5'])
end)
