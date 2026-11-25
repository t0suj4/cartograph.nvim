-- PACKAGE-ECOSYSTEM spec: World of Warcraft addons.
--
-- The second half of the cluster spec/lua.lua:252 named as one missing
-- abstraction. Reading the code it replaces made the shape clear: `toc_scope` was
-- never WoW-specific — it tested the `.toc` marker OR Factorio's `info.json`, i.e.
-- it was already the package-boundary question asked over two ecosystems with both
-- answers inlined. This declares WoW's half; the test now loops over whatever is
-- declared.
--
-- WHY THE BOUNDARY IS THE POINT (measured, [[wow-addons-corpus]]): 353 addons /
-- 2.27M lines, and they VENDOR their libraries — 353 copies of Ace3. Without a
-- per-package resolution boundary a call to `AceGUI:Create` has 353 equally good
-- candidates and every one of them is wrong except the one in the calling addon.
-- The boundary is what makes that answerable rather than ambiguous.

return {
    schema = 1,
    ecosystem = 'lua-wow',
    lang = 'lua',
    source_exts = { 'lua' },

    -- ── package identity ─────────────────────────────────────────────────────
    -- A .toc is NAMED AFTER ITS OWN DIRECTORY (`Bagnon/Bagnon.toc`), which is a
    -- different rule from Factorio's fixed filename and the reason `identity`
    -- needs more than one shape. The extension alone is the fallback: an addon
    -- whose toc is named for a variant (`Bagnon_Config.toc`, `Bagnon-Mainline.toc`)
    -- still marks its directory.
    identity = {
        manifest_named_after_dir = '.toc',
        manifest_ext = '.toc',
        -- the addon NAME is its directory name; a .toc carries display metadata
        -- (## Title, ## Interface) but not a package id that differs from the dir,
        -- so unlike Factorio there is nothing to read out of it
        name_from = 'directory',
    },

    -- ── the resolution boundary ──────────────────────────────────────────────
    -- Each top-level package directory is its own resolution scope. This is the
    -- fact the whole spec exists for; see the measurement above.
    boundary = {
        per_package = true,
        notes = { why = '353 addons vendor their own copies of the same libraries,'
            .. ' so a name that is unique inside one addon is 353-way ambiguous'
            .. ' across the tree' },
    },

    -- ── WHAT THE LOADER PASSES EACH FILE (CART-1822) ─────────────────────────
    -- The client runs every file an addon's .toc lists as a chunk called with
    -- two values: `...` = (the addon's NAME — its directory, as identity says —,
    -- the addon's PRIVATE TABLE, one table shared by every file of that addon).
    -- `local addonName, ns = ...` is the idiom; without this the analyzer can only
    -- read `...` as unknown host values, and a call through `ns` has no callee.
    chunk_args = { 'package-name', 'package-table' },

    -- ── HOOK FORMS: patching a table you did not define ──────────────────────
    -- CART-0618. A monkey-patch is "you modified a table you did not define", and
    -- HOW it is spelled is per-ecosystem. Plain Lua spells it as an assignment
    -- (`mod.member = f`) and needs no declaration. WoW spells it as a CALL, and a
    -- predicate that only knew assignments reported ZERO patches on a corpus that
    -- contains 249 of them — measured, and the reason this key exists.
    --
    -- DECLARED DATA, NOT CODE (the convergence rule): a hook form is a name plus
    -- which argument carries the table and which names the member. Hardcoding
    -- `hooksecurefunc` into an analyzer would have been the wrong-shaped fix and
    -- is exactly what an unmeasured version of this would have shipped.
    --
    -- MEASURED IN ~/work/wow_addons: hooksecurefunc 249 calls / 113 files;
    -- `require(` 0 occurrences in 2.27M lines, which is why the assignment form
    -- finds nothing here.
    hooks = {
        -- hooksecurefunc(table, "method", fn) — the 3-arg form. The 2-arg form
        -- hooksecurefunc("GlobalFn", fn) patches a GLOBAL rather than a member,
        -- so it carries no member argument and is declared separately rather than
        -- squeezed into the same shape.
        -- host_calls (CART-1990): the CLIENT calls the hooked function too — the targets are Blizzard functions and
        -- frame methods (SendChatMessage, DropDownList1:Show) — so the hook runs at host calls no tree code makes;
        -- flowtype emits the host's call of the wrapper at the hooksecurefunc (contract:host-handlers)
        { call = 'hooksecurefunc', table_arg = 1, member_arg = 2, arity = 3,
            kind = 'post-hook', host_calls = true,
            notes = { why = 'appends to the existing function; the original still runs,'
                .. ' so this is ADDITIVE and cannot silently replace behaviour' } },
        { call = 'hooksecurefunc', member_arg = 1, arity = 2,
            kind = 'post-hook-global', host_calls = true,
            notes = { why = 'patches a global function by name, not a table member' } },
    },

    -- ── HANDLERS THE HOST CALLS (CART-1955) ──────────────────────────────────
    -- A frame's script handler is handed to the client, which calls it at the
    -- frame's events — nothing in the tree calls it. A METHOD on the frame names
    -- the registration: `frame:SetScript("OnEvent", fn)` replaces the script,
    -- `frame:HookScript("OnEvent", fn)` runs fn after it. The client calls fn with
    -- the frame, then the script's own values (the event name and its payload,
    -- OnUpdate's elapsed time …). `handler_arg` counts the method's arguments
    -- after the receiver. Without this, flowtype ran nothing at such a call (its
    -- callee is a host method no profile declares), so a handler's writes reached
    -- no reader.
    --
    -- MEASURED IN ~/work/wow_addons: `:SetScript(` 7,268 lines / 1,071 files,
    -- `:HookScript(` 186 lines / 92 files.
    -- (`name_arg`: the argument, after the receiver, that names the SCRIPT — the slot the handler goes into, CART-1962)
    handlers = {
        { method = 'SetScript', handler_arg = 2, name_arg = 1, kind = 'replace',
            notes = { why = 'the client calls the handler at each of the frame\'s script events' } },
        { method = 'HookScript', handler_arg = 2, name_arg = 1, kind = 'post-hook',
            notes = { why = 'the client calls the handler after the frame\'s existing script, with the same arguments' } },
    },
    -- ── THE HANDLER HANDED BACK (CART-1962, flowpath FLOW-0144) ───────────────
    -- `frame:GetScript("OnEvent")` returns the handler a SetScript / HookScript put in that script's slot: a hook chain
    -- (`local old = f:GetScript("OnEvent"); f:SetScript("OnEvent", function (self, ...) old(self, ...) end)`) calls
    -- the original through it, and `B:SetScript("OnShow", A:GetScript("OnShow"))` moves a handler to another frame,
    -- which the client then calls with self = B. The method's own callee is a host method no profile declares (it
    -- returned nothing). `name_arg`: the argument, after the receiver, naming the script.
    -- MEASURED IN ~/work/wow_addons (2026-11-05, FLOW-01): `:GetScript(` 311 lines / 116 files.
    handler_reads = {
        { method = 'GetScript', name_arg = 1,
            notes = { why = 'returns the handler registered for that script on the frame (nil when none)' } },
    },

    -- ── HOST METHODS THAT FIRE SCRIPTS (CART-1960, flowpath FLOW-0144) ─────────
    -- A frame method can run a REGISTERED script handler inside the client: `frame:Show()` fires OnShow. CART-1955 calls
    -- a handler at its registration, which is sound for flow-insensitive flow; a flow-SENSITIVE consumer (narrow's facts,
    -- devirt) must also treat such a method call as a call of the handlers registered for the scripts it fires — a fact
    -- `state.cur` kept across `frame:Show()` is false when OnShow clears it.
    -- VERIFIED AGAINST the WoW API documentation (warcraft.wiki.gg, read 2026-11-25; no client run). The pages name the
    -- TRIGGER; none states whether the handler runs inside the call or later — so the sound reading for a flow-sensitive
    -- consumer is that it MAY run inside it. Listed only where a page names the method. NOT listed, no page names the
    -- trigger: SetShown, SetSize / SetWidth / SetHeight / SetPoint -> OnSizeChanged, EditBox:SetText -> OnTextSet /
    -- OnTextChanged.
    fires = {
        { method = 'Show', scripts = { 'OnShow' },
            evidence = 'API:ScriptRegion_Show — "Fires OnShow if the region was previously hidden."' },
        { method = 'Hide', scripts = { 'OnHide' },
            evidence = 'UIHANDLER_OnHide — "Hiding / Showing a frame that is already hidden / visible does not invoke the OnHide event."' },
        { method = 'SetAttribute', scripts = { 'OnAttributeChanged' },
            evidence = 'API:Frame_SetAttribute — "Calling Frame:SetAttribute() triggers the OnAttributeChanged script handler."' },
        { method = 'SetValue', scripts = { 'OnValueChanged' },
            evidence = 'UIHANDLER_OnValueChanged — userInput is "false if set by Slider:SetValue"' },
        { method = 'Click', scripts = { 'PreClick', 'OnClick', 'PostClick' },
            evidence = 'API:Button_Click — "The arguments to this function will be passed to the widget\'s PreClick, OnClick, and PostClick script handlers."' },
    },

    -- WoW addons have no require: files are listed in load order by the .toc and
    -- share one global table. Declaring the absence is not decoration — it is why
    -- no require_form appears here, and why load ORDER (banked) is the axis that
    -- would matter next. It is also why the ASSIGNMENT form of a monkey-patch is
    -- invisible in this ecosystem and the hook form above carries all of it.
    notes = {
        no_require = 'files are listed in .toc load order and share globals;'
            .. ' there is no import form to resolve',
    },
}
