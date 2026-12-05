--[[--
WebDAV Auto Sync plugin for KOReader.
Connect to a WebDAV server (optional credentials), choose a local folder,
and auto-download or manually pull all files.
@module koplugin.webdav_autosync
--]]--

local Dispatcher = require("dispatcher")
local DataStorage = require("datastorage")
local Event = require("ui/event")
local InfoMessage = require("ui/widget/infomessage")
local ConfirmBox = require("ui/widget/confirmbox")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local logger = require("logger")
local settings = require("settings")
local triggers = require("triggers")
local runner = require("runner")
local sync = require("sync")
local webdav = require("webdav")
local bg = require("bg")
local ui = require("ui")
local util = require("util")
local T = require("ffi/util").template
local _ = require("gettext")

local WebDAVSync = WidgetContainer:extend{
    name = "webdav_autosync",
    -- `is_doc_only = false` is deliberate: we need lifecycle events
    -- (CloseDocument/Suspend/Resume) from the reader AND the file-manager
    -- context for book auto-sync. KOReader instantiates the plugin once
    -- per UI surface, so onSuspend/onResume fire on both instances; the
    -- module-local debounce timestamps below are shared, so duplicate
    -- broadcasts collapse into a single sync.
    is_doc_only = false,
}

function WebDAVSync:init()
    Dispatcher:registerAction("webdav_sync_now", {
        category = "none",
        event = "WebDAVSyncNow",
        title = _("WebDAV sync books now"),
        general = true,
    })
    Dispatcher:registerAction("webdav_progress_sync_now", {
        category = "none",
        event = "WebDAVProgressSyncNow",
        title = _("WebDAV sync reading progress now"),
        general = true,
    })
    Dispatcher:registerAction("webdav_sync_all", {
        category = "none",
        event = "WebDAVSyncAllNow",
        title = _("WebDAV sync everything now"),
        general = true,
    })
    triggers.bind(self)
    self.ui.menu:registerToMainMenu(self)
    local ui_kind = (self.ui and self.ui.document) and "reader" or "filemanager"
    logger.dbg("webdav_autosync: init ui=" .. ui_kind)
    triggers.schedule_startup_sync()
end

local function event_toggle_row(text, event_key, help_text, separator)
    return {
        text = text,
        enabled_func = function() return settings.is_master_on() end,
        checked_func = function()
            return G_reader_settings:isTrue("webdav_autosync_" .. event_key)
        end,
        callback = function()
            G_reader_settings:flipNilOrFalse("webdav_autosync_" .. event_key)
        end,
        help_text = help_text,
        separator = separator,
    }
end

local function spin_setting_row(text_func, callback_fn, help_text)
    return {
        text_func = text_func,
        enabled_func = function() return settings.is_master_on() end,
        keep_menu_open = true,
        callback = callback_fn,
        help_text = help_text,
    }
end

-- Put our entry near the TOP of the Tools list instead of at its end.
-- MenuSorter builds the Tools submenu by walking the `tools` list of the
-- core order modules, so registering our id there fixes our position;
-- the `sorting_hint` on the menu item below is only consulted for orphans,
-- so it stays as graceful degradation (land at the END of Tools) if a
-- future KOReader ever reworks the order mechanism. This is the same
-- technique Storefront itself uses to sit right below "Read timer" — a
-- pure in-memory edit of the cached core order module, never a file on
-- disk; re-run on every menu rebuild, guarded against double insertion.
-- We anchor right after "Storefront" (either plugin load order converges:
-- if Storefront registers first we land after it; if we go first, its own
-- insert at slot 2 pushes us to slot 3). Without Storefront we take slot 2
-- (below "Read timer"). Degraded case: a user settings/*_menu_order.lua
-- overriding `tools` replaces the core list wholesale and our id won't be
-- in it — the sorting_hint then keeps us in Tools (at its end) rather than
-- orphaned at top level.
local function inject_into_tools_order()
    for _, order_path in ipairs({ "ui/elements/reader_menu_order",
                                  "ui/elements/filemanager_menu_order" }) do
        local ok, order = pcall(require, order_path)
        if ok and type(order) == "table" and type(order.tools) == "table" then
            local list = order.tools
            local already = false
            for i = 1, #list do
                if list[i] == "webdav_sync" then already = true break end
            end
            if not already then
                local pos = 2
                for i = 1, #list do
                    if list[i] == "Storefront" then pos = i + 1 break end
                end
                table.insert(list, pos, "webdav_sync")
            end
        end
    end
end

-- First-level icon tab: the glyph. Core's icon set (resources/icons/mdlight)
-- has no sync/refresh glyph, but IconWidget searches <data dir>/icons/
-- BEFORE the built-in set (see frontend/ui/widget/iconwidget.lua), so the
-- plugin ships its own SVG and self-installs it there. Copy runs only when
-- the destination is missing or stale (size differs — covers plugin updates
-- landing a new glyph through Storefront). Returns the icon name, or nil
-- when the copy could not happen (caller falls back to a core glyph).
local function ensure_tab_icon()
    local function filesize(p)
        local f = p and io.open(p, "rb")
        if not f then return nil end
        local s = f:seek("end")
        f:close()
        return s
    end
    local here = debug.getinfo(1, "S").source:gsub("^@", ""):match("^(.*)/[^/]*$")
    local src = here and (here .. "/webdav_sync.svg")
    local src_size = filesize(src)
    if not src_size then return nil end
    local dst = DataStorage:getDataDir() .. "/icons/webdav_sync.svg"
    if filesize(dst) ~= src_size then
        local dir = dst:match("^(.*)/[^/]*$")
        if util.makePath(dir) then
            local inf = io.open(src, "rb")
            if inf then
                local data = inf:read("*a")
                inf:close()
                local outf = io.open(dst, "wb")
                if outf then
                    outf:write(data)
                    outf:close()
                else
                    logger.warn("webdav_autosync: cannot write tab icon " .. dst)
                end
            end
        end
    end
    return filesize(dst) and "webdav_sync" or nil
end

-- Same in-memory technique as inject_into_tools_order, one level up: the
-- icon row itself is the `KOMenu:menu_buttons` list of the core order
-- modules. Registering our id there right after "tools" makes MenuSorter
-- emit a top-level tab; the accompanying EMPTY order[id] table routes it
-- through the submenu machinery, which is what keeps an action tab alive
-- through the sorter's cleanup pass (core does exactly this for its
-- `reader`/`plus_menu` tabs, and TouchMenu:switchMenuTab fires such a
-- tab's `callback` directly on tap — the file-browser tab works this way).
-- Degraded case: a user settings/*_menu_order.lua overriding the button
-- row drops our entry — the sorting_hint then at least surfaces the item
-- in the Tools panel instead of orphaning it.
local function inject_into_buttons_order()
    for _, order_path in ipairs({ "ui/elements/reader_menu_order",
                                  "ui/elements/filemanager_menu_order" }) do
        local ok, order = pcall(require, order_path)
        if ok and type(order) == "table"
                and type(order["KOMenu:menu_buttons"]) == "table" then
            local buttons = order["KOMenu:menu_buttons"]
            local already = false
            for i = 1, #buttons do
                if buttons[i] == "webdav_sync_all" then already = true break end
            end
            if not already then
                local pos = #buttons + 1
                for i = 1, #buttons do
                    if buttons[i] == "tools" then pos = i + 1 break end
                end
                table.insert(buttons, pos, "webdav_sync_all")
            end
            if type(order.webdav_sync_all) ~= "table" then
                order.webdav_sync_all = {}
            end
        end
    end
end

function WebDAVSync:addToMainMenu(menu_items)
    inject_into_tools_order()
    -- First-level icon tab (see inject_into_buttons_order for the
    -- mechanism). One tap = sync everything in the background (progress +
    -- books, one combined summary) and reload the open book in place if
    -- the server had a newer copy — the tap is the consent, same contract
    -- as the refresh button. `remember = false` keeps it out of the
    -- "last opened tab" memory, so its callback can never fire on menu
    -- open; only a direct tap runs it.
    local tab_icon = ensure_tab_icon()
    menu_items.webdav_sync_all = {
        text = _("Sync everything"),
        icon = tab_icon or "wifi",
        remember = false,
        sorting_hint = "tools",
        help_text = _("Sync reading progress and books with the WebDAV server now. If the book you are reading changed on the server it is reloaded in place at your position."),
        callback = function() self:onSyncEverythingTab() end,
    }
    inject_into_buttons_order()
    menu_items.webdav_sync = {
        text = _("WebDAV Sync"),
        sorting_hint = "tools",
        sub_item_table = {
            {
                text = _("Sync books now"),
                callback = function()
                    settings.mark_auto_run()
                    self:doSync()
                end,
            },
            {
                text = _("Sync reading progress now"),
                callback = function()
                    settings.mark_auto_run()
                    self:doProgressSync({ manual = true })
                end,
            },
            {
                text = _("WebDAV server"),
                keep_menu_open = true,
                callback = function() ui.set_webdav_server(self) end,
            },
            {
                text = _("Import from KOReader cloud storage"),
                keep_menu_open = true,
                callback = function() ui.import_from_cloud_storage(self) end,
            },
            {
                text = _("Choose download folder"),
                keep_menu_open = true,
                callback = function() ui.set_download_folder(self) end,
            },
            {
                text = _("Set file extensions (optional)"),
                keep_menu_open = true,
                callback = function() ui.set_file_extensions(self) end,
            },
            {
                text = _("Two-way book sync (upload local changes)"),
                checked_func = function()
                    return G_reader_settings:isTrue("webdav_autosync_books_two_way")
                end,
                callback = function()
                    G_reader_settings:flipNilOrFalse("webdav_autosync_books_two_way")
                end,
                help_text = _("Affects book sync only. Off: download-only. On: also upload local additions and changes; conflicts (a file changed on both sides) prompt per file."),
            },
            {
                text = _("Delete files automatically"),
                checked_func = function()
                    return G_reader_settings:isTrue("webdav_autosync_deletions_auto")
                end,
                callback = function()
                    G_reader_settings:flipNilOrFalse("webdav_autosync_deletions_auto")
                end,
                help_text = _("Affects deletion propagation (files deleted on one side since the last sync). Off (default): a dialog asks Delete / Restore / Later. On: deletions are applied without asking — files gone on the device are removed from the server, files gone on the server are removed locally. The safety nets stay in force: a mass deletion caused by an unmounted folder or an unreachable server is never propagated, and the book you are reading is never touched."),
            },
            {
                text = _("Auto sync triggers"),
                sub_item_table = {
                    {
                        text = _("Enable auto sync"),
                        checked_func = function()
                            return G_reader_settings:isTrue("webdav_autosync_master")
                        end,
                        callback = function()
                            G_reader_settings:flipNilOrFalse("webdav_autosync_master")
                        end,
                        help_text = _("Master switch for every automatic trigger below. Off: nothing fires automatically (manual sync still works). On: each individual trigger toggle takes effect."),
                        separator = true,
                    },
                    event_toggle_row(_("Sync books on startup"), "books_on_startup",
                        _("Run book sync once when KOReader starts. File-manager context only.")),
                    event_toggle_row(_("Sync books on wake"), "books_on_resume",
                        _("Run book sync after the device wakes from sleep. File-manager context only."),
                        true),
                    event_toggle_row(_("Sync reading progress on startup"), "progress_on_startup",
                        _("Reconcile every .sdr sidecar (reading position, bookmarks, highlights) once when KOReader starts. Conflicts pop a per-file dialog.")),
                    event_toggle_row(_("Sync reading progress on wake"), "progress_on_resume",
                        _("Reconcile every .sdr sidecar after the device wakes from sleep. Conflicts pop a per-file dialog.")),
                    event_toggle_row(_("Sync reading progress on book close"), "progress_on_close",
                        _("Push the just-closed book's .sdr sidecar (one network request, scoped to that book). Silent — conflicts surface immediately via the per-file dialog."),
                        true),
                    spin_setting_row(
                        function() return T(_("Auto sync cooldown: %1 s"), tostring(settings.get_cooldown())) end,
                        function() ui.set_cooldown() end,
                        _("Minimum seconds between auto-triggered full reconciles (device wake, KOReader startup). Manual syncs always run regardless. The book-close trigger has its own cooldown below. 0 disables. Default 300 s.")),
                    spin_setting_row(
                        function() return T(_("Close-trigger sync cooldown: %1 s"), tostring(settings.get_close_cooldown())) end,
                        function() ui.set_close_cooldown() end,
                        _("Minimum seconds between two consecutive close-trigger syncs of the same book. Closing a different book always runs regardless (each book's .sdr/ is independent). 0 disables. Default 30 s.")),
                    spin_setting_row(
                        function()
                            local secs = settings.get_resume_settle()
                            if secs <= 0 then return _("Wake settle delay: 0 s (disabled)") end
                            return T(_("Wake settle delay: %1 s"), tostring(secs))
                        end,
                        function() ui.set_resume_settle() end,
                        _("How long to wait after the device wakes before starting an auto-sync. Filters brief system wakes (RTC alarms, hall-sensor twitches, framework background tasks) so they don't burn the cooldown. 0 disables the gate (sync runs immediately on wake — pre-1.7.8 behavior). Default 15 s.")),
                },
            },
            {
                text = _("Help"),
                keep_menu_open = true,
                callback = function() ui.show_help() end,
            },
        },
    }
    -- The plugin gets one instance per UI surface (file manager / reader);
    -- only offer "Refresh this book" where there is a book to refresh.
    if self.ui and self.ui.document then
        table.insert(menu_items.webdav_sync.sub_item_table, 2, {
            text = _("Refresh this book from server"),
            help_text = _("Check the server for a newer copy of the book you are reading, and reload it in place if it changed."),
            callback = function()
                settings.mark_auto_run()
                self:doSync({ focus_open_book = true })
            end,
        })
    end
end

function WebDAVSync:onWebDAVSyncNow()
    settings.mark_auto_run()
    logger.info("webdav_autosync: trigger=manual_books")
    self:doSync()
    return true
end

function WebDAVSync:onWebDAVProgressSyncNow()
    settings.mark_auto_run()
    logger.info("webdav_autosync: trigger=manual_progress")
    self:doProgressSync({ manual = true })
    return true
end

function WebDAVSync:onWebDAVSyncAllNow()
    logger.info("webdav_autosync: trigger=gesture_all")
    self:syncEverything()
    return true
end

-- The icon tab's callback runs INSIDE TouchMenu:switchMenuTab, which then
-- still rebuilds the (empty) tab panel — so close the menu first (core's
-- own file-browser tab closes the menu from its tab callback too) and
-- start the chain on the next tick, outside the menu's own flow.
function WebDAVSync:onSyncEverythingTab()
    if self.ui.document then
        self.ui:handleEvent(Event:new("CloseReaderMenu"))
    else
        self.ui:handleEvent(Event:new("CloseFileManagerMenu"))
    end
    UIManager:nextTick(function() self:syncEverything() end)
    return true
end

-- Close trigger: scoped to just the closed book's `.sdr/` (one PROPFIND).
-- Per-book debounce: closing a *different* book always runs (different
-- sidecar dir, no overlap with the prior sync); closing the same book
-- within the cooldown is skipped. Conflicts surface immediately via the
-- per-file dialog (1.8.0+ — pre-1.8.0 they were deferred to the next
-- interactive trigger).
function WebDAVSync:onCloseDocument()
    if not settings.event_enabled("progress_on_close") then
        logger.dbg("webdav_autosync: trigger=close skip reason=disabled")
        return
    end
    local doc = self.ui and self.ui.document
    if not doc or not doc.file then
        logger.dbg("webdav_autosync: trigger=close skip reason=no-document")
        return
    end

    local local_folder = settings.get("download_folder", "")
    if type(local_folder) ~= "string" or local_folder == "" then
        logger.dbg("webdav_autosync: trigger=close skip reason=no-download-folder")
        return
    end
    local book_rel = runner.open_document_rel(local_folder, doc.file)
    if not book_rel then
        -- Book opened from outside the synced library — no remote mapping; no-op.
        -- Don't fall back to a full-library walk on close, that defeats the
        -- whole reason this trigger is scoped.
        logger.dbg("webdav_autosync: trigger=close skip reason=outside-library file=" .. tostring(doc.file))
        return
    end

    if not settings.should_run_close(book_rel) then
        logger.dbg("webdav_autosync: trigger=close skip reason=debounce book=" .. book_rel)
        return
    end
    settings.mark_close_run(book_rel)
    logger.info("webdav_autosync: trigger=close book=" .. book_rel)
    self:doProgressSyncForBook(book_rel)
end

function WebDAVSync:onResume()
    triggers.on_resume()
end

function WebDAVSync:onSuspend()
    triggers.on_suspend()
end

--- If the book currently open in this reader was among the files this sync
--- just downloaded, offer to swap in the new copy. ReaderUI:showReader is
--- KOReader's documented single entry point ("will sanely close the
--- existing ReaderUI instance for you"): the close flushes settings and
--- serializes the current page into the .sdr sidecar — and fires the
--- CloseDocument event our progress-sync trigger uses — then reopens the
--- file, so the reload comes back at the same position. Only applies when
--- the open file lives inside the synced folder.
function WebDAVSync:offerReloadIfUpdated(stats, local_folder, auto_reload)
    local doc = self.ui and self.ui.document
    if not doc then return false end
    local rel = runner.open_document_rel(local_folder, doc.file)
    logger.dbg("webdav_autosync: reload check doc=" .. tostring(doc.file)
        .. " rel=" .. tostring(rel)
        .. " downloaded=[" .. table.concat(stats.downloaded_rels or {}, ",") .. "]")
    if not rel then return false end
    local function reload()
        UIManager:nextTick(function()
            require("apps/reader/readerui"):showReader(doc.file)
        end)
    end
    -- NOTE the `__`: gettext lives in the file-local `_`, so the loop
    -- dummy must NOT be named `_` — the ConfirmBox strings below are built
    -- inside the loop body and would call the numeric index instead.
    for __, r in ipairs(stats.downloaded_rels or {}) do
        if r == rel then
            if auto_reload then
                -- "Refresh this book from server" already promised to
                -- "reload it in place if it changed" — asking again is
                -- tap-tax on an implied yes. Background syncs (wake,
                -- startup) still ask: mid-reading page flips must stay
                -- opt-in.
                logger.dbg("webdav_autosync: auto-reload open book rel=" .. tostring(rel))
                reload()
                return true
            end
            UIManager:show(ConfirmBox:new{
                text = _("This book was updated on the server and the new version has been downloaded."),
                ok_text = _("Reload now"),
                ok_callback = reload,
                cancel_text = _("Later"),
            })
            return true
        end
    end
    return false
end

-- Shared scaffolding for the three sync entries (books / progress /
-- close-scoped). Every entry point hands its whole flow to bg.spawn so
-- it runs as a backgrounded coroutine: the tap returns immediately,
-- the reader keeps working, WiFi enable and dialogs park the coroutine
-- instead of blocking or re-entering through callbacks.
--
-- Guarantees:
--   * on_done fires exactly once — normal completion, early return, or
--     a crashed job (a crash must never stall a chained caller).
--   * the in-flight lock is acquired before the job starts (covering
--     the WiFi round-trip, which is where double-taps used to slip in)
--     and released by the job's finish. Chained callers that already
--     hold the lock pass hold_lock = true and neither check nor touch
--     it; the chain owner acquires once and releases on chain end.
local function start_job(name, manual, opts, make_body)
    local done_called = false
    local function done()
        if done_called then return end
        done_called = true
        if opts.on_done then opts.on_done() end
    end
    local owns = opts.hold_lock ~= true
    if owns then triggers.acquire_sync_lock() end
    local started = bg.spawn(name, make_body(done), {
        manual = manual,
        on_finish = function(err)
            if owns then triggers.release_sync_lock() end
            if err then done() end
        end,
    })
    if not started then
        logger.dbg("webdav_autosync: " .. name .. " skip reason=job-busy")
        if owns then triggers.release_sync_lock() end
        done()
    end
end

function WebDAVSync:doSync(opts)
    opts = opts or {}
    local is_auto = opts.is_auto
    local turn_off_wifi = opts.turn_off_wifi
    local silent_mode = opts.silent_mode == true
    local chain_stats = opts.chain_stats
    local on_done = opts.on_done

    if opts.hold_lock ~= true and triggers.check_in_flight("book sync", not is_auto) then
        if on_done then on_done() end
        return
    end

    local NetworkMgr = require("ui/network/manager")
    if is_auto and NetworkMgr.isWifiOn and not NetworkMgr:isWifiOn() then
        logger.dbg("webdav_autosync: book sync skip reason=offline (auto)")
        if on_done then on_done() end
        return
    end

    local server_url = settings.get("server_url", "")
    if type(server_url) == "string" then
        server_url = server_url:gsub("^%s+", ""):gsub("%s+$", "")
    else
        server_url = ""
    end
    local username = settings.get("username", "")
    local password = settings.get("password", "")
    local local_folder = settings.get("download_folder", "")
    local file_extensions = settings.get("file_extensions", "")
    if not local_folder or local_folder == "" then
        UIManager:show(ConfirmBox:new{
            text = _("Download folder not set. Choose folder now?"),
            ok_text = _("Choose folder"),
            ok_callback = function() ui.set_download_folder(self) end,
        })
        return
    end
    if server_url == "" then
        UIManager:show(ConfirmBox:new{
            text = _("WebDAV server not set. Set it now?"),
            ok_text = _("WebDAV server"),
            ok_callback = function() ui.set_webdav_server(self) end,
        })
        return
    end

    local open_document_path = (self.ui and self.ui.document and self.ui.document.file) or nil
    local two_way = G_reader_settings and G_reader_settings:isTrue("webdav_autosync_books_two_way")
    -- Completion hook shared by both modes: reload prompt when the open
    -- book was just replaced; in "focus" mode (Refresh this book) also
    -- give explicit up-to-date feedback so the tap never looks ignored.
    local focus_open_book = opts.focus_open_book == true
    -- auto_reload: swap a freshly downloaded copy of the open book in
    -- without the "Reload now?" box. Set by the refresh button (via the
    -- focus mode) and by the sync-everything chain — in both cases the
    -- tap already promised the swap.
    local auto_reload = opts.auto_reload == true or focus_open_book
    -- Manual standalone runs end with a compact toast; focus mode has
    -- its own dedicated feedback, chains have the combined summary,
    -- auto runs stay silent-on-success.
    local toast = not is_auto and not silent_mode and not chain_stats and not focus_open_book
    -- On-screen progress note: manual runs always; chain owners opt their
    -- phases in explicitly (the book phase of a manual chain is is_auto
    -- behind the scenes but still user-visible).
    local show_progress = opts.show_progress == true
        or (opts.show_progress == nil and not is_auto)
    local function sync_completed(stats)
        if self:offerReloadIfUpdated(stats, local_folder, auto_reload) then return end
        if not focus_open_book then return end
        if not two_way then
            UIManager:show(InfoMessage:new{ text = _("Two-way book sync is off, so updates to files that already exist on this device cannot be detected. Turn it on in the WebDAV Sync menu.") })
        elseif self.ui.document and not runner.open_document_rel(local_folder, self.ui.document.file) then
            UIManager:show(InfoMessage:new{ text = _("This book is not inside the synced download folder, so there is nothing on the server to refresh it from.") })
        else
            UIManager:show(InfoMessage:new{ text = _("This book is already up to date."), timeout = 3 })
        end
    end
    local ctx = {
        server_url = server_url,
        username = username,
        password = password,
        local_folder = local_folder,
        file_extensions = file_extensions,
        is_auto = is_auto,
        turn_off_wifi = turn_off_wifi,
        silent_mode = silent_mode,
        chain_stats = chain_stats,
        on_completed = sync_completed,
        toast = toast,
        show_progress = show_progress,
    }

    start_job("book sync", not is_auto, opts, function(done)
        ctx.on_done = done
        return function()
            if NetworkMgr.isWifiOn and not NetworkMgr:isWifiOn() then
                -- Auto-accept: tapping "Sync books now" / "Refresh this
                -- book" / a bound gesture IS the WiFi consent; the
                -- confirm box was pure tap-tax on an intentional
                -- action. Auto triggers never reach here (they skip
                -- offline before the job starts), so the radio still
                -- never wakes in a pocket. The park replaces the old
                -- turnOnWifi callback + re-entrant doSync call — and
                -- carries the whole flow through the radio round-trip
                -- for free (once a dropped focus_open_book silently
                -- turned "Refresh this book" into a plain full sync).
                UIManager:show(InfoMessage:new{
                    text = _("Turning on WiFi… this can take ~10 s"),
                    timeout = 2,
                })
                -- KOReader's turnOnWifi blocks the main loop for the whole
                -- radio bring-up (~10 s: association + DHCP). Without this
                -- synchronous paint the notice would never reach the screen
                -- before the freeze — the message is what tells the user
                -- WHY the device is momentarily stuck.
                pcall(function() UIManager:forceRePaint() end)
                bg.await(function(wifi_done) NetworkMgr:turnOnWifi(wifi_done) end)
                ctx.turn_off_wifi = true
            end
            if two_way then
                logger.info("webdav_autosync: book sync start mode=two_way is_auto=" .. tostring(is_auto == true))
                runner.run_planned(
                    function(c) return sync.plan(c.server_url, c.username, c.password,
                            c.local_folder, c.file_extensions, c._on_dir) end,
                    ctx,
                    {
                        silent_mode = silent_mode,
                        chain_stats = chain_stats,
                        chain_section = "books",
                        syncing_text = _("Syncing…"),
                        summary_prefix = _("Sync done."),
                        plan_failure_label = _("book sync"),
                        plan_failure_prefix = _("Sync failed: %1"),
                        open_document_path = open_document_path,
                        on_completed = sync_completed,
                        on_done = done,
                        toast = toast,
                        show_progress = show_progress,
                        log_done = function(stats)
                            logger.info(string.format(
                                "webdav_autosync: book sync done mode=two_way downloaded=%d uploaded=%d unchanged=%d baselined=%d conflicts_skipped=%d failed=%d",
                                stats.downloaded, stats.uploaded, stats.unchanged, stats.baselined,
                                stats.conflicts_skipped, stats.failed))
                        end,
                    })
            else
                logger.info("webdav_autosync: book sync start mode=one_way is_auto=" .. tostring(is_auto == true))
                runner.run_one_way(ctx)
            end
        end
    end)
end

function WebDAVSync:maybeRunBookAutoSync(opts)
    opts = opts or {}
    local function done() if opts.on_done then opts.on_done() end end
    if self.ui.document then
        logger.dbg("webdav_autosync: book auto-sync skip reason=reader-context")
        return done()
    end
    local NetworkMgr = require("ui/network/manager")
    if NetworkMgr.isOnline and not NetworkMgr:isOnline() then
        logger.dbg("webdav_autosync: book auto-sync skip reason=offline")
        return done()
    end
    self:doSync({
        is_auto = true,
        silent_mode = opts.silent_mode,
        chain_stats = opts.chain_stats,
        hold_lock = opts.hold_lock,
        on_done = opts.on_done,
    })
end

--- Manual "sync everything": the full chain — progress first, then books
--- — mirroring the wake/startup chain (same phase order, same single
--- combined summary). Differences, all deliberate: the summary always
--- shows (a manual tap deserves feedback; the auto chain only reports
--- failures), and the books phase runs with auto_reload so a newer copy
--- of the book being read is swapped in at the current position without
--- asking — the icon tap already said yes. Progress runs first: it
--- pushes the CURRENT position before any book swap can happen, and by
--- the time the books phase can fire the reload, no progress walk is
--- touching the .sdr sidecars any more.
function WebDAVSync:syncEverything()
    settings.mark_auto_run()
    logger.info("webdav_autosync: trigger=manual_all")
    local server_url = settings.get("server_url", "")
    local local_folder = settings.get("download_folder", "")
    if type(server_url) ~= "string" then server_url = "" end
    if type(local_folder) ~= "string" then local_folder = "" end
    server_url = server_url:gsub("^%s+", ""):gsub("%s+$", "")
    if server_url == "" or local_folder == "" then
        UIManager:show(InfoMessage:new{
            text = _("WebDAV server or download folder is not configured."),
        })
        return
    end
    local NetworkMgr = require("ui/network/manager")
    -- The chain must put the radio back down only if it woke it: the
    -- progress phase's manual pre-flight auto-enables WiFi on tap, and
    -- the last phase (books) owns the teardown.
    local wifi_was_off = NetworkMgr.isWifiOn and not NetworkMgr:isWifiOn()
    local chain_stats = runner.make_empty_chain_stats()
    -- The chain owns ONE in-flight lock across both phases (acquired
    -- here, released at chain end): phases pass hold_lock so they
    -- neither re-check nor touch it, and a tap landing mid-chain sees
    -- "already in progress" instead of starting a parallel sync.
    triggers.acquire_sync_lock()
    -- One remote walk for both phases: the progress phase's walk is
    -- cached for the books phase (webdav.walk_cache_enable), halving the
    -- PROPFIND storm of a manual chain. Safe because progress writes live
    -- exclusively under .sdr/ paths, which the book planner does not
    -- index; any non-sidecar write invalidates the cache anyway. MUST be
    -- switched off in finish_chain — and only chains use it — so a plain
    -- later sync always re-reads the server.
    webdav.walk_cache_enable(true)
    local chain_finished = false
    local function finish_chain()
        if chain_finished then return end
        chain_finished = true
        webdav.walk_cache_enable(false)
        triggers.release_sync_lock()
        if chain_stats.books or chain_stats.progress then
            -- Manual chain: always report. Success = compact toast,
            -- any failure = full click-to-dismiss report.
            runner.show_chain_summary(chain_stats, true)
        end
    end
    self:doProgressSync({
        manual = true,      -- wifi auto-consent + honest skip messages
        silent_mode = true, -- no per-phase summaries
        chain_stats = chain_stats,
        hold_lock = true,
        on_done = function()
            self:doSync({
                silent_mode = true,
                chain_stats = chain_stats,
                auto_reload = true,
                turn_off_wifi = wifi_was_off,
                hold_lock = true,
                on_done = finish_chain,
            })
        end,
    })
end

function WebDAVSync:doProgressSync(opts)
    opts = opts or {}
    local manual = opts.manual == true
    local on_done = opts.on_done
    local silent_mode = opts.silent_mode == true
    local chain_stats = opts.chain_stats
    local function done() if on_done then on_done() end end

    if opts.hold_lock ~= true and triggers.check_in_flight("progress sync", manual) then
        return done()
    end

    local server_url = settings.get("server_url", "")
    local local_folder = settings.get("download_folder", "")
    if type(server_url) ~= "string" then server_url = "" end
    if type(local_folder) ~= "string" then local_folder = "" end
    server_url = server_url:gsub("^%s+", ""):gsub("%s+$", "")
    if server_url == "" or local_folder == "" then
        logger.dbg("webdav_autosync: progress sync skip reason=not-configured")
        if manual then
            UIManager:show(InfoMessage:new{
                text = _("WebDAV server or download folder is not configured."),
            })
        end
        return done()
    end

    local meta_mode = G_reader_settings and G_reader_settings:readSetting("document_metadata_folder") or "doc"
    if meta_mode ~= "doc" then
        logger.dbg("webdav_autosync: progress sync skip reason=metadata-folder-mode mode=" .. tostring(meta_mode))
        if manual then
            UIManager:show(InfoMessage:new{
                text = _("Reading-progress sync only works when KOReader's document-metadata folder is set to 'Book folder'."),
            })
        end
        return done()
    end

    local open_document_path = (self.ui and self.ui.document and self.ui.document.file) or nil
    local NetworkMgr = require("ui/network/manager")
    if not manual and NetworkMgr.isOnline and not NetworkMgr:isOnline() then
        logger.dbg("webdav_autosync: progress sync skip reason=offline (auto)")
        return done()
    end

    -- Manual standalone progress sync ends with a compact toast;
    -- chained phases stay silent (combined summary at chain end).
    local toast = manual and not chain_stats
    start_job("progress sync", manual, opts, function(job_done)
        return function()
            if manual and NetworkMgr.isWifiOn and not NetworkMgr:isWifiOn() then
                -- Auto-accept, same contract as the book sync pre-flight:
                -- the manual tap is the consent. The park replaces the
                -- old turnOnWifi callback + re-entrant doProgressSync
                -- call — a chained caller's silent_mode/chain_stats can
                -- no longer be dropped across the radio round-trip.
                UIManager:show(InfoMessage:new{
                    text = _("Turning on WiFi… this can take ~10 s"),
                    timeout = 2,
                })
                -- KOReader's turnOnWifi blocks the main loop for the whole
                -- radio bring-up (~10 s: association + DHCP). Without this
                -- synchronous paint the notice would never reach the screen
                -- before the freeze — the message is what tells the user
                -- WHY the device is momentarily stuck.
                pcall(function() UIManager:forceRePaint() end)
                bg.await(function(wifi_done) NetworkMgr:turnOnWifi(wifi_done) end)
            end
            local username = settings.get("username", "")
            local password = settings.get("password", "")
            logger.info("webdav_autosync: progress sync start")
            local ctx = {
                server_url = server_url,
                username = username,
                password = password,
                local_folder = local_folder,
            }
            runner.run_planned(
                function(c) return sync.plan_progress(c.server_url, c.username, c.password, c.local_folder, c._on_dir) end,
                ctx,
                {
                    silent_mode = silent_mode,
                    chain_stats = chain_stats,
                    chain_section = "progress",
                    syncing_text = _("Syncing reading progress…"),
                    summary_prefix = _("Reading progress synced."),
                    plan_failure_label = _("progress sync"),
                    plan_failure_prefix = _("Progress sync failed: %1"),
                    open_document_path = open_document_path,
                    on_done = job_done,
                    toast = toast,
                    show_progress = manual,
                    log_done = function(stats)
                        logger.info(string.format(
                            "webdav_autosync: progress sync done downloaded=%d uploaded=%d unchanged=%d baselined=%d conflicts_skipped=%d failed=%d",
                            stats.downloaded, stats.uploaded, stats.unchanged, stats.baselined,
                            stats.conflicts_skipped, stats.failed))
                    end,
                })
        end
    end)
end

function WebDAVSync:doProgressSyncForBook(book_rel)
    if triggers.check_in_flight("close-trigger sync", false) then return end

    local meta_mode = G_reader_settings and G_reader_settings:readSetting("document_metadata_folder") or "doc"
    if meta_mode ~= "doc" then
        logger.dbg("webdav_autosync: close-trigger sync skip reason=metadata-folder-mode mode=" .. tostring(meta_mode))
        return
    end

    local server_url = settings.get("server_url", "")
    local local_folder = settings.get("download_folder", "")
    if type(server_url) ~= "string" then server_url = "" end
    if type(local_folder) ~= "string" then local_folder = "" end
    server_url = server_url:gsub("^%s+", ""):gsub("%s+$", "")
    if server_url == "" or local_folder == "" then
        logger.dbg("webdav_autosync: close-trigger sync skip reason=not-configured book=" .. tostring(book_rel))
        return
    end

    local NetworkMgr = require("ui/network/manager")
    if NetworkMgr.isOnline and not NetworkMgr:isOnline() then
        logger.dbg("webdav_autosync: close-trigger sync skip reason=offline book=" .. tostring(book_rel))
        return
    end

    logger.info("webdav_autosync: close-trigger sync start book=" .. tostring(book_rel))
    start_job("close-trigger sync", false, {}, function()
        return function()
            local username = settings.get("username", "")
            local password = settings.get("password", "")
            local ctx = {
                server_url = server_url,
                username = username,
                password = password,
                local_folder = local_folder,
                book_rel = book_rel,
            }
            runner.run_planned(
                function(c) return sync.plan_progress_book(c.server_url, c.username, c.password,
                        c.local_folder, c.book_rel) end,
                ctx,
                {
                    silent_mode = true,
                    syncing_text = _("Syncing reading progress…"),
                    summary_prefix = _("Reading progress synced."),
                    plan_failure_label = _("progress sync"),
                    plan_failure_prefix = _("Progress sync failed: %1"),
                    on_action_failure = function(kind, rel, msg)
                        logger.warn("webdav_autosync: close-trigger " .. kind .. " failed rel=" .. rel .. " err=" .. tostring(msg))
                    end,
                    log_done = function(stats)
                        logger.info(string.format(
                            "webdav_autosync: close-trigger sync done book=%s downloaded=%d uploaded=%d unchanged=%d baselined=%d conflicts_skipped=%d failed=%d",
                            tostring(book_rel), stats.downloaded, stats.uploaded,
                            stats.unchanged, stats.baselined,
                            stats.conflicts_skipped, stats.failed))
                    end,
                })
        end
    end)
end

return WebDAVSync
