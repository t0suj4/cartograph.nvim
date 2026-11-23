-- erldistill — distil the OTP stdlib surface into an L2 environment profile
-- ([[cartograph-stdlib-profile]]), from the INSTALLED RUNTIME.
--
--   nvim --headless -u NONE -l tools/erldistill.lua [--out <path>]
--
-- ★★ THE SOURCE IS AN ORACLE, NOT A CURATED LIST. `erl` is asked which modules
-- exist and what each exports; nothing here is authored, so nothing here can be
-- wrong in the way a hand-maintained name list goes wrong. That is the
-- convergence rule ([[cartograph-optimizer-oracle]]): external knowledge arrives
-- as an ORACLE or as DECLARED DATA, never as code someone wrote from memory.
--
-- ★★★ WHY IT IS WORTH BUILDING, sized before writing a line (CART-0793). Of
-- ejabberd's 14849 unresolved remote calls:
--     module IS a corpus file    4001   26.9%   (fixed by the module-to-file bind)
--     module is an OTP module   10175   68.5%   <- THIS
--     neither (deps, missing)     673    4.5%
-- 68.5% of what is left is one environment, and the environment is installed on
-- the machine.
--
-- ⚠⚠ AND A PROFILE CAN ONLY SUBTRACT. `prof_ext` is consulted in NODEF POSITION
-- ONLY — project resolution has already failed — so a profile turns "I could not
-- resolve this" into "that is the platform". It must never turn a real project
-- definition into an external one, which is why the two surfaces here are drawn
-- so differently:
--   nsset  EVERY OTP module name. Safe by construction: it is only reached
--          through a call that NAMES its module (`lists.foldl`), and a corpus
--          module of the same name already resolved through the module-to-file
--          bind before this is consulted.
--   free   THE 176 AUTO-IMPORTED BIFs ONLY, and emphatically not the 21388
--          exported names. A bare `foo()` must not be called external because
--          some OTP module happens to export `foo` — that is exactly the false
--          GUARANTEE the stdlib-profile memory warns is unsound. Erlang forbids
--          defining a function that clashes with an auto-imported BIF (short of
--          an explicit `-compile({no_auto_import, ...})`), so this set is the one
--          that genuinely cannot be a project function.
--   behaviours  EVERY OTP BEHAVIOUR's callbacks (CART-1117): `Mod:behaviour_info(callbacks)` and
--          `(optional_callbacks)`, asked of each module that exports behaviour_info/1. OTP's sources are
--          not on the machine but the runtime is, and the runtime's answer is the compiled -callback set.
--          Read by lint's `behaviour-callback` alibi ONLY when the analysed module's -behaviour line names
--          the behaviour — the tree selects, this supplies.

local repo = vim.fn.fnamemodify(debug.getinfo(1, 'S').source:sub(2), ':p:h:h')
-- the DATA artifact, composed by spec/profile/otp.lua — which adds the minting
-- closure, because mpack cannot hold a function. Same split as
-- lua-factorio.lua + lua-factorio-api.mpack.
local out = repo .. '/lua/cartograph/spec/profile/otp-api.mpack'
local i = 1
while arg and arg[i] do
    if arg[i] == '--out' then out = arg[i + 1]; i = i + 2 else i = i + 1 end
end

if vim.fn.executable('erl') ~= 1 then
    print('erldistill: no `erl` on PATH — this tool distils from the INSTALLED'
        .. ' runtime, so there is nothing to read. Not a failure to work around:'
        .. ' install Erlang/OTP or run it where OTP lives.')
    os.exit(2)
end

local tmp = vim.fn.tempname()
-- Ask the runtime three things: its release, every module under the OTP lib
-- tree, and the exports of each. `erl_internal:bif/2` is the runtime's OWN
-- answer to "is this name callable without a module", which is the question the
-- `free` set is asking — deriving it from a documentation page would be a guess.
local script = ([[
  Rel = erlang:system_info(otp_release),
  {ok, F} = file:open("%s", [write]),
  io:format(F, "@release ~s~n", [Rel]),
  %% WHICH APPLICATIONS ARE OTP'S OWN: the OTP installer records the applications it shipped in
  %% releases/<Rel>/installed_application_versions. Everything else under lib/ was installed there by
  %% someone else (a distro's p1_utils, xmpp). Derived from the runtime, never a hand-kept list.
  case file:read_file(filename:join([code:root_dir(), "releases", Rel, "installed_application_versions"])) of
    {ok, IAV} -> lists:foreach(fun(A) -> io:format(F, "@otpapp ~s~n", [A]) end,
                               string:lexemes(binary_to_list(IAV), "\n\r "));
    _ -> io:format(F, "@otpapp-unknown~n", [])
  end,
  %% ⚠ THE LIB TREE IS NOT ALL OF OTP. `erlang`, `init`, `erl_prim_loader` and
  %% the rest are PRELOADED — compiled into the emulator, with no path under
  %% /lib/erlang/lib — so filtering on that path silently dropped the single most
  %% important module in the language. Measured: 519 unresolved `erlang:` calls on
  %% ejabberd, `erlang.error/1` and friends absent from sigs entirely.
  %% `erlang:pre_loaded()` is the runtime's own answer to "what else is there".
  Pre = [atom_to_list(M) || M <- erlang:pre_loaded()],
  Lib = [M || {M, P, _} <- code:all_available(),
              is_list(P), string:find(P, "/lib/erlang/lib/") =/= nomatch],
  Mods = lists:usort(Pre ++ Lib),
  lists:foreach(fun(MB) ->
      M = list_to_atom(MB),
      case catch M:module_info(exports) of
        L when is_list(L) ->
          lists:foreach(fun({Fn, A}) ->
            io:format(F, "~s ~s ~p~n", [MB, atom_to_list(Fn), A]) end, L),
          %% a BEHAVIOUR module answers behaviour_info/1 (the compiler generates it
          %% from the module's own -callback attributes): the callbacks, and which
          %% of them are optional. The runtime's answer, not a list from memory.
          case lists:member({behaviour_info, 1}, L) of
            true ->
              Emit = fun(Tag, Q) ->
                  case catch M:behaviour_info(Q) of
                    CL when is_list(CL) ->
                      lists:foreach(fun({CF, CA}) when is_atom(CF), is_integer(CA) ->
                          io:format(F, "~s ~s ~s ~p~n", [Tag, MB, atom_to_list(CF), CA]);
                         (_) -> ok end, CL);
                    _ -> ok
                  end
                end,
              %% WHICH APPLICATION supplies it: the runtime's lib tree holds whatever is installed there
              %% (a distro's ejabberd deps sit beside stdlib), so the evidence names the app and version
              W = code:which(M),
              io:format(F, "@app ~s ~s~n", [MB, case is_list(W) of true -> W; false -> "preloaded" end]),
              Emit("@cb", callbacks),
              Emit("@opt", optional_callbacks);
            false -> ok
          end;
        _ -> ok
      end
    end, Mods),
  lists:foreach(fun({Fn, A}) ->
      case erl_internal:bif(Fn, A) of
        true  -> io:format(F, "@bif ~s ~p~n", [atom_to_list(Fn), A]);
        false -> ok
      end
    end, erlang:module_info(exports)),
  file:close(F), halt().
]]):format(tmp)

vim.fn.system({ 'erl', '-noshell', '-eval', script })
if vim.v.shell_error ~= 0 then
    print('erldistill: erl exited ' .. vim.v.shell_error); os.exit(2)
end

local nsset, namespaces, free, vocab, sigs = {}, {}, {}, {}, {}
local release, nmod, nexp, nbif = 'unknown', 0, 0, 0
-- behaviour module -> { [name/arity] = { name, arity, optional } }, flattened to a sorted list below
local bcb, bopt, bapp, nbeh = {}, {}, {}, 0
local otp_apps, otp_known = {}, false
for line in io.lines(tmp) do
    local rel = line:match('^@release%s+(%S+)')
    local bif, bifa = line:match('^@bif%s+(%S+)%s+(%d+)$')
    local cbtag, cbm, cbf, cba = line:match('^@(%a+)%s+(%S+)%s+(%S+)%s+(%d+)$')
    if rel then
        release = rel
    elseif line:match('^@otpapp%s') then
        otp_apps[line:match('^@otpapp%s+(%S+)')] = true
        otp_known = true
    elseif line:match('^@app%s') then
        local am, ap = line:match('^@app%s+(%S+)%s+(%S+)$')
        -- `/usr/lib/erlang/lib/stdlib-4.3.1.3/ebin/gen_server.beam` -> `stdlib-4.3.1.3`
        if am then bapp[am] = ap:match('/lib/erlang/lib/([^/]+)/') or ap end
    elseif cbtag == 'cb' or cbtag == 'opt' then
        local t = cbtag == 'cb' and bcb or bopt
        t[cbm] = t[cbm] or {}
        t[cbm][cbf .. '/' .. cba] = { name = cbf, arity = tonumber(cba) }
    elseif bif then
        -- an auto-imported BIF: callable with no module, so it is a `free` name.
        -- ⚠⚠ KEYED BOTH BARE AND ARITY-QUALIFIED. `prof_ext` looks `free` up with
        -- the RESOLUTION KEY, and spec/erlang.lua keys a local call `is_map/1`
        -- (arity is part of an erlang function's identity). A bare-only table
        -- misses every one of them: measured, the disposition silently stopped
        -- firing and minting fell 560 -> 494 nodes with `is_map/1` (430 sites) at
        -- the top of the unresolved list. The arity form is the profile's job to
        -- carry, not the resolver's to strip — which keeps arity-keying language
        -- specific instead of leaking it into shared code.
        nbif = nbif + 1
        free[bif] = free[bif] or {}
        free[bif][#free[bif] + 1] = tonumber(bifa)
        free[bif .. '/' .. bifa] = free[bif]
        vocab[bif] = true
    else
        local m, fn, a = line:match('^(%S+)%s+(%S+)%s+(%d+)$')
        if m and fn then
            if not nsset[m] then
                nsset[m] = true
                namespaces[#namespaces + 1] = m
                nmod = nmod + 1
            end
            nexp = nexp + 1
            vocab[fn] = true
            -- the resolution key the provider builds for a remote call is
            -- `module.function` (spec/erlang.lua's qualify_call), so the sig table
            -- is keyed the same way and an arity list hangs off it
            local k = m .. '.' .. fn
            local s = sigs[k]
            if not s then s = { arities = {} }; sigs[k] = s end
            s.arities[#s.arities + 1] = tonumber(a)
        end
    end
end
os.remove(tmp)

if nmod == 0 then
    print('erldistill: the runtime answered with no modules — refusing to write an'
        .. ' empty profile, which would activate and disposition NOTHING while'
        .. ' looking installed.')
    os.exit(2)
end

-- ⚠ SORTED. `namespaces` is an ARRAY in the artifact and the artifact is written
-- to disk, so an unsorted set makes the bytes depend on LuaJIT's per-process hash
-- seed — a distilled artifact that differs every run for no reason (CART-0790).
table.sort(namespaces)
for _, s in pairs(sigs) do table.sort(s.arities) end

-- ★ BEHAVIOUR CALLBACKS (CART-1117). `behaviours[mod] = { app = 'stdlib-4.3.1.3', callbacks = { … } }`, each
-- callback { name, arity, optional = true|nil }, SORTED by name then arity (an array in a checked-in artifact must
-- not depend on the hash seed). lint's `behaviour-callback` alibi reads it when a module's -behaviour line
-- names an OTP behaviour: the analysed tree SELECTS the entry, this artifact SUPPLIES its obligation.
-- An optional callback is still a callback — optional means may-be-absent, not never-called.
local behaviours = {}
for m, t in pairs(bcb) do
    local l = {}
    for key, c in pairs(t) do
        l[#l + 1] = { name = c.name, arity = c.arity, optional = (bopt[m] and bopt[m][key]) and true or nil }
    end
    table.sort(l, function (a, b)
        if a.name ~= b.name then return a.name < b.name end
        return a.arity < b.arity
    end)
    -- otp: true = an application the OTP installer shipped (or a preloaded module), false = installed into the
    -- runtime's lib dir by someone else, nil = the runtime did not say (no installed_application_versions)
    local app = bapp[m]
    local otp
    if app == 'preloaded' then otp = true elseif otp_known then otp = otp_apps[app] == true end
    behaviours[m] = { app = app, callbacks = l, otp = otp }
    nbeh = nbeh + 1
end

local prof = {
    schema = 1,
    runtime = 'otp-api',
    lang = 'erlang',
    version = release,
    -- ⚠ NOT A WALL CLOCK. A timestamp makes the artifact differ on every run for
    -- no content reason, and this file is CHECKED IN — a regeneration would
    -- produce a whole-file diff that hides whether anything actually changed.
    -- Derived from what the artifact IS instead.
    stamp = ('otp-%s-%dm-%de-%db'):format(release, nmod, nexp, nbeh),
    sig_kind = 'erlang',
    sig_root = 'root:otp-lib', -- (this host's OTP lib dir, resolved where used: CART-2278)
    types = {},          -- erlang has no namespaced type surface of this shape
    namespaces = namespaces,
    nsset = nsset,
    free = free,
    vocab = vocab,
    sigs = sigs,
    behaviours = behaviours,
    otp_apps = (function () local l = {} for a in pairs(otp_apps) do l[#l + 1] = a end table.sort(l) return l end)(),
}

local fd = assert(io.open(out, 'wb'))
fd:write(vim.mpack.encode(prof))
fd:close()
print(('erldistill: OTP %s — %d modules, %d exports, %d auto-imported BIFs, %d behaviours -> %s')
    :format(release, nmod, nexp, nbif, nbeh, (out:gsub('^' .. vim.pesc(repo) .. '/', ''))))
