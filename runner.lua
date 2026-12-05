--[[--
Sync runner + presentation layer for the WebDAV Auto Sync plugin.

Owns:
  * `run_planned(plan_fn, ctx, opts)` — the unified planned-sync runner.
    Replaces the bodies of runTwoWaySync, runProgressSync, and
    doProgressSyncForBook. plan_fn is one of sync.plan / sync.plan_progress
    / sync.plan_progress_book. Runs inside a bg.lua job coroutine
    (main.lua's entries spawn the job and own the in-flight lock):
    transient planning failures retry silently with backoff, dialogs
    park the coroutine instead of nesting continuations into callbacks,
    and deletions may be applied without a dialog when the user opted
    into "Delete files automatically".
  * `run_one_way(ctx)` — wraps sync.run_sync (legacy download-only path).
  * Conflict / deletion dialog chains (`resolve_*_interactive`).
  * Per-runner stats accumulator (`init_stats_from_plan`) and the action
    loop (`run_action_loop`).
  * Chain stats helpers (`make_empty_chain_stats`, `chain_total_failed`,
    `merge_chain_stats`, `merge_plan_failure`).
  * Summary popups (`show_summary`, `show_chain_summary`) and the
    background-mode toasts (`toast_summary`): manual runs always end
    with feedback — a compact auto-dismissing toast on success, the
    full click-to-dismiss report when anything failed.
  * Library refresh broadcast (`notify_library_refresh`).

Pure functions where possible; the few that touch UIManager do so
without holding any plugin reference. The only KOReader globals required
are UIManager + Event + InfoMessage + ButtonDialogTitle.
--]]--

local UIManager = require("ui/uimanager")
local InfoMessage = require("ui/widget/infomessage")
local ButtonDialogTitle = require("ui/widget/buttondialogtitle")
local Event = require("ui/event")
local logger = require("logger")
local sync = require("sync")
local T = require("ffi/util").template
local _ = require("gettext")

-- The flows here run inside a bg.lua job coroutine (spawned by the
-- entry points in main.lua): dialogs park the coroutine via bg.await
-- instead of nesting continuations into button callbacks, transient
-- plan failures sleep via bg.sleep, and every network call happens
-- while the reader keeps running.
local bg = require("bg")

-- Defensive: offline harnesses that load runner without the network
-- stack keep is_transient unavailable, which only disables the silent
-- plan-retry loop (they drive run_planned directly anyway).
local ok_webdav, webdav = pcall(require, "webdav")
if not ok_webdav then webdav = nil end
local is_transient = function(err)
    return webdav ~= nil and webdav.is_transient ~= nil and webdav.is_transient(err) == true
end
local settings = require("settings")

-- Silent backoffs between plan attempts when the failure is transient
-- (wantread stall, 5xx blip): the sync retries by itself a few moments
-- later and only reports after the last attempt fails.
local PLAN_RETRY_DELAYS = { 20, 60 }

-- Is the network *provably* down? Cheap, local-only probes (no DNS —
-- DNS is what fails ambiguously): radio off or no default route means
-- no retry ladder can possibly succeed, so the {20,60}s ladder must
-- abort and tell the user instead of grinding for 80 s. Anything less
-- conclusive (route up but server errors) keeps the ladder — the
-- network being up says nothing about the server.
local function network_down()
    local ok_nm, NetworkMgr = pcall(require, "ui/network/manager")
    if not ok_nm or not NetworkMgr then return false end
    if NetworkMgr.isWifiOn and not NetworkMgr:isWifiOn() then return true end
    if NetworkMgr.hasDefaultRoute and not NetworkMgr:hasDefaultRoute() then return true end
    return false
end

-- ---------- on-screen progress note (manual syncs only) ----------
-- A manual sync now runs fully in the background, which removed the old
-- modal "Syncing…" box — and left ~25 s of total silence after the
-- started-toast expired (field feedback: "feels frozen"). This is the
-- replacement: a non-modal Notification toast that stays up during the
-- job and re-paints (throttled) with scanning/transfer counts. It is a
-- toast (KOReader closes toasts on any tap and propagates the event —
-- reading is never blocked); the next throttled update brings it back.
-- Every widget call is pcall-guarded: a widget surprise must never
-- break the sync it is only annotating.
local ProgressNote = {}
ProgressNote.__index = ProgressNote

function ProgressNote.new(title)
    local ok_n, Notification = pcall(require, "ui/widget/notification")
    if not ok_n or not Notification then
        logger.warn("webdav_autosync: progress note disabled reason=widget-require-failed err="
            .. tostring(Notification))
        return nil
    end
    logger.dbg("webdav_autosync: progress note armed title=" .. tostring(title))
    return setmetatable({
        Notification = Notification,
        title = title,
        dirs = 0,
        done_actions = 0,
        total_actions = nil,
        shown = nil,
        last_paint = 0,
        dead = false,
    }, ProgressNote)
end

function ProgressNote:_paint(text, force)
    if self.dead then return end
    local now = os.time()
    if not force and (now - self.last_paint) < 2 then return end
    self.last_paint = now
    -- Field rule: every attempt is logged. The 12/05 round-2 boot showed
    -- ZERO repaints for this banner during a 13 s walk — no exception, no
    -- toast — so a silently-skipped or silently-failed paint must never be
    -- a mystery again. dbg = visible every paint on a debug device; the
    -- warn names the exact widget error if one path ever dies.
    logger.dbg("webdav_autosync: progress note paint text=" .. tostring(text))
    local ok, err = pcall(function()
        if self.shown then
            -- A toast auto-closes on any user input, so close may legally
            -- race us; a failure here must not kill the banner.
            pcall(function() UIManager:close(self.shown) end)
            self.shown = nil
        end
        self.shown = self.Notification:new{ text = text, timeout = false }
        UIManager:show(self.shown)
        -- SYNCHRONOUS FLUSH FOR THE FIRST (force) PAINT ONLY. The frame at
        -- tap time must reach the screen before the coroutine enters the
        -- blocking first request (LuaSocket resolves the hostname inside
        -- the connect; getaddrinfo cannot be made non-blocking), and a
        -- queued repaint would not drain until that request completes.
        -- Throttled counter updates must NOT force the screen: each forced
        -- flush is an e-ink marker wait (several hundred ms) inside the
        -- main loop every ~2 s of job time — exactly the main-loop pressure
        -- page turns need (12/05 round-3 field data). Own pcall: a paint
        -- flush surprise must not kill a notification that is on screen.
        if force then
            pcall(function() UIManager:forceRePaint() end)
        end
    end)
    if not ok then
        self.dead = true
        logger.warn("webdav_autosync: progress note disabled reason=paint-failed err="
            .. tostring(err))
    end
end

-- Paint at job start, BEFORE the first network call — "paint at the first
-- server reply" is precisely what made the banner arrive ~12 s late in
-- the field: everything before the first PROPFIND (radio state, DNS, TLS)
-- runs inside one main-loop tick, and a slow step there freezes the frame.
function ProgressNote:start()
    self:_paint(self.title, true)
end

function ProgressNote:dir()
    self.dirs = self.dirs + 1
    self:_paint(self.title .. "  " .. tostring(self.dirs))
end

function ProgressNote:begin_actions(total)
    self.total_actions = total
    if total > 0 then self:_paint(self.title .. "  0/" .. tostring(total), true) end
end

function ProgressNote:action()
    if self.total_actions and self.total_actions > 0 then
        self.done_actions = self.done_actions + 1
        self:_paint(self.title .. "  " .. tostring(self.done_actions)
            .. "/" .. tostring(self.total_actions))
    end
end

function ProgressNote:close()
    if self.dead then return end
    self.dead = true
    pcall(function()
        if self.shown then UIManager:close(self.shown); self.shown = nil end
    end)
end

-- Seconds an auto-dismissing toast stays up.
local TOAST_TIMEOUT = 4

-- ---------- per-runner stats ----------

local function init_stats_from_plan(plan_obj)
    return {
        downloaded = 0,
        uploaded = 0,
        unchanged = plan_obj.actions.skipped_unchanged,
        baselined = plan_obj.actions.baselined,
        conflicts_skipped = 0,
        deleted_remote = 0,
        deleted_local = 0,
        restored = 0,
        deferred_deletions = 0,
        failed = 0,
        failures = {},
        downloaded_rels = {},
    }
end

-- `open_document_path`, when given, marks download actions whose target IS
-- the file the reader currently has open: `sync.do_action` passes `atomic`
-- down to `webdav.download_file`, which then stages through <file>.part and
-- renames into place. On POSIX the reader's live handle keeps the old inode
-- readable while the download is in flight, and the rename publishes a
-- complete file — no window where a lazily-reading PDFium handle could see
-- a half-written book.
local function run_action_loop(plan_obj, stats, on_action_failure, open_document_path, on_progress)
    for _, a in ipairs(plan_obj.actions.to_download) do
        if open_document_path and a.local_path == open_document_path then
            a.atomic = true
        end
        local ok, msg = sync.do_action(plan_obj, "download", a)
        if on_progress then on_progress() end
        if ok then
            stats.downloaded = stats.downloaded + 1
            table.insert(stats.downloaded_rels, a.rel)
        else
            stats.failed = stats.failed + 1
            table.insert(stats.failures, a.rel .. " (" .. tostring(msg) .. ")")
            if on_action_failure then on_action_failure("download", a.rel, msg) end
        end
    end
    for _, a in ipairs(plan_obj.actions.to_upload) do
        local ok, msg = sync.do_action(plan_obj, "upload", a)
        if on_progress then on_progress() end
        if ok then
            stats.uploaded = stats.uploaded + 1
        else
            stats.failed = stats.failed + 1
            table.insert(stats.failures, a.rel .. " (" .. tostring(msg) .. ")")
            if on_action_failure then on_action_failure("upload", a.rel, msg) end
        end
    end
end

-- ---------- chain stats accumulator ----------

local function make_empty_chain_stats()
    return { progress = nil, books = nil, downloaded_rels = {} }
end

local function chain_total_failed(chain_stats)
    local n = 0
    if chain_stats.progress then n = n + (chain_stats.progress.failed or 0) end
    if chain_stats.books then n = n + (chain_stats.books.failed or 0) end
    return n
end

local function merge_chain_stats(chain_stats, stats, section)
    chain_stats[section] = {
        downloaded = stats.downloaded,
        uploaded = stats.uploaded or 0,
        unchanged = stats.unchanged or 0,
        baselined = stats.baselined or 0,
        conflicts_skipped = stats.conflicts_skipped or 0,
        deleted_remote = stats.deleted_remote or 0,
        deleted_local = stats.deleted_local or 0,
        restored = stats.restored or 0,
        deferred_deletions = stats.deferred_deletions or 0,
        failed = stats.failed,
        failures = stats.failures or {},
    }
    if stats.downloaded_rels then
        for _, r in ipairs(stats.downloaded_rels) do
            table.insert(chain_stats.downloaded_rels, r)
        end
    end
end

local function merge_plan_failure(chain_stats, err, section, label)
    merge_chain_stats(chain_stats, {
        downloaded = 0,
        uploaded = 0,
        unchanged = 0,
        baselined = 0,
        conflicts_skipped = 0,
        failed = 1,
        failures = { label .. " (" .. tostring(err) .. ")" },
    }, section)
end

-- ---------- summary formatters ----------

local function describe_chain_section(section)
    local parts = {}
    table.insert(parts, T(_("%1 downloaded"), tostring(section.downloaded)))
    table.insert(parts, T(_("%1 uploaded"), tostring(section.uploaded)))
    if section.unchanged > 0 then
        table.insert(parts, T(_("%1 unchanged"), tostring(section.unchanged)))
    end
    if section.baselined > 0 then
        table.insert(parts, T(_("%1 baselined"), tostring(section.baselined)))
    end
    if section.conflicts_skipped > 0 then
        table.insert(parts, T(_("%1 conflicts skipped"), tostring(section.conflicts_skipped)))
    end
    if (section.deleted_remote or 0) > 0 then
        table.insert(parts, T(_("%1 deleted on server"), tostring(section.deleted_remote)))
    end
    if (section.deleted_local or 0) > 0 then
        table.insert(parts, T(_("%1 deleted locally"), tostring(section.deleted_local)))
    end
    if (section.restored or 0) > 0 then
        table.insert(parts, T(_("%1 restored"), tostring(section.restored)))
    end
    if (section.deferred_deletions or 0) > 0 then
        table.insert(parts, T(_("%1 deletions deferred"), tostring(section.deferred_deletions)))
    end
    if section.failed > 0 then
        table.insert(parts, T(_("%1 failed"), tostring(section.failed)))
    end
    return table.concat(parts, ", ")
end

-- Did a run actually move anything? Drives the compact toast wording:
-- "unchanged" alone (the common manual-refresh outcome) must NOT print
-- a counts line — that's "Nothing to sync."
local function has_activity(s)
    if not s then return false end
    if (s.downloaded or 0) > 0 or (s.uploaded or 0) > 0 then return true end
    if (s.baselined or 0) > 0 or (s.conflicts_skipped or 0) > 0 then return true end
    if (s.deleted_remote or 0) > 0 or (s.deleted_local or 0) > 0 then return true end
    if (s.restored or 0) > 0 or (s.deferred_deletions or 0) > 0 then return true end
    return false
end

-- Compact auto-dismissing one-liner for backgrounded manual runs. Only
-- ever called for failure-free results (failures keep the full
-- click-to-dismiss show_summary), so no failure vocabulary here.
local function toast_summary(prefix, stats)
    local text
    if has_activity(stats) then
        text = prefix .. " " .. describe_chain_section(stats)
    else
        text = prefix .. " " .. _("Nothing to sync.")
    end
    UIManager:show(InfoMessage:new{ text = text, timeout = TOAST_TIMEOUT })
end

local function show_chain_summary(stats, toast)
    -- Successes in the backgrounded flows get a compact auto-dismissing
    -- toast; anything with failures (and every auto-chain report) keeps
    -- the full click-to-dismiss report.
    if toast and chain_total_failed(stats) == 0 then
        if not has_activity(stats.progress) and not has_activity(stats.books) then
            UIManager:show(InfoMessage:new{
                text = _("Sync done.") .. " " .. _("Nothing to sync."),
                timeout = TOAST_TIMEOUT,
            })
            return
        end
        local sections = {}
        if stats.progress then
            table.insert(sections, _("Reading progress sync:") .. " " .. describe_chain_section(stats.progress))
        end
        if stats.books then
            table.insert(sections, _("Book sync:") .. " " .. describe_chain_section(stats.books))
        end
        UIManager:show(InfoMessage:new{
            text = _("Sync done.") .. "\n" .. table.concat(sections, "\n"),
            timeout = TOAST_TIMEOUT,
        })
        return
    end
    local lines = { _("Sync done.") }
    local has_section = false
    if stats.progress then
        has_section = true
        table.insert(lines, "")
        table.insert(lines, _("Reading progress sync:") .. " " .. describe_chain_section(stats.progress) .. ".")
    end
    if stats.books then
        if not has_section then table.insert(lines, "") end
        has_section = true
        table.insert(lines, _("Book sync:") .. " " .. describe_chain_section(stats.books) .. ".")
    end
    local failures = {}
    if stats.progress and stats.progress.failures then
        for _, f in ipairs(stats.progress.failures) do table.insert(failures, f) end
    end
    if stats.books and stats.books.failures then
        for _, f in ipairs(stats.books.failures) do table.insert(failures, f) end
    end
    if #failures > 0 then
        table.insert(lines, "")
        table.insert(lines, _("Failures:"))
        for _, f in ipairs(failures) do table.insert(lines, "  " .. f) end
    end
    UIManager:show(InfoMessage:new{ text = table.concat(lines, "\n") })
end

local function show_summary(prefix, stats)
    local parts = {}
    table.insert(parts, T(_("%1 downloaded."), tostring(stats.downloaded)))
    table.insert(parts, T(_("%1 uploaded."), tostring(stats.uploaded)))
    if stats.unchanged > 0 then
        table.insert(parts, T(_("%1 unchanged."), tostring(stats.unchanged)))
    end
    if stats.baselined > 0 then
        table.insert(parts, T(_("%1 baselined."), tostring(stats.baselined)))
    end
    if stats.conflicts_skipped > 0 then
        table.insert(parts, T(_("%1 conflicts skipped."), tostring(stats.conflicts_skipped)))
    end
    if (stats.deleted_remote or 0) > 0 then
        table.insert(parts, T(_("%1 deleted on server."), tostring(stats.deleted_remote)))
    end
    if (stats.deleted_local or 0) > 0 then
        table.insert(parts, T(_("%1 deleted locally."), tostring(stats.deleted_local)))
    end
    if (stats.restored or 0) > 0 then
        table.insert(parts, T(_("%1 restored."), tostring(stats.restored)))
    end
    if (stats.deferred_deletions or 0) > 0 then
        table.insert(parts, T(_("%1 deletions deferred."), tostring(stats.deferred_deletions)))
    end
    if stats.failed > 0 then
        table.insert(parts, T(_("%1 failed."), tostring(stats.failed)))
    end
    local text = prefix .. " " .. table.concat(parts, " ")
    if stats.failed > 0 and #stats.failures > 0 then
        text = text .. "\n\n" .. table.concat(stats.failures, "\n")
    end
    UIManager:show(InfoMessage:new{ text = text })
end

-- ---------- library refresh ----------

-- Current file-manager folder, or nil when it cannot be determined.
-- Per-book cache invalidation is scoped to this folder: busting the
-- cover/metadata cache of books the user cannot currently see only
-- schedules a regeneration storm for whenever they next browse (the
-- 12/05 field log showed full-screen cover-regen flashes every ~2 s
-- while scrolling, caused by our own post-sync invalidation). Books in
-- other folders refresh on navigation anyway — the file browser
-- re-stats its rows on every folder visit.
local function current_fm_folder()
    local ok_fu, filemanagerutil = pcall(require, "apps/filemanager/filemanagerutil")
    if not ok_fu or not filemanagerutil or not filemanagerutil.getCurrentFolder then return nil end
    local ok_f, folder = pcall(filemanagerutil.getCurrentFolder)
    if ok_f and type(folder) == "string" and folder ~= "" then
        return folder:gsub("/+$", "")
    end
    return nil
end

local function notify_library_refresh(local_folder, downloaded_rels)
    if not downloaded_rels or #downloaded_rels == 0 then return end
    if type(local_folder) ~= "string" or local_folder == "" then return end
    local trimmed = local_folder:gsub("/+$", "")
    local fm_folder = current_fm_folder()
    local seen = {}
    local n_skipped = 0
    for _, rel in ipairs(downloaded_rels) do
        local book_path
        local stem, ext = rel:match("^(.+)%.sdr/metadata%.([^.]+)%.lua$")
        if stem and ext then
            book_path = trimmed .. "/" .. stem .. "." .. ext
        elseif not rel:match("%.sdr/") then
            book_path = trimmed .. "/" .. rel
        end
        if book_path and not seen[book_path] then
            seen[book_path] = true
            local dir = book_path:match("^(.*)/[^/]+$") or ""
            if fm_folder == nil or dir == fm_folder then
                UIManager:broadcastEvent(Event:new("InvalidateMetadataCache", book_path))
            else
                n_skipped = n_skipped + 1
            end
        end
    end
    local n = 0
    for _ in pairs(seen) do n = n + 1 end
    logger.dbg(string.format("webdav_autosync: notify_library_refresh affected_books=%d total_rels=%d scoped=%s invalidated=%d skipped=%d",
            n, #downloaded_rels, tostring(fm_folder), n - n_skipped, n_skipped))
    UIManager:broadcastEvent(Event:new("BookMetadataChanged"))
end

-- ---------- deletion dialog chain ----------

-- Map a deletion entry + user choice onto a sync.do_action call. For each
-- entry `kind`:
--   local_gone  (file vanished on device, still on server)
--     Delete  -> delete_remote (propagate the delete to the server)
--     Restore -> download      (bring the file back to the device)
--   remote_gone (file vanished on server, still on device)
--     Delete  -> delete_local  (remove the local file)
--     Restore -> upload        (push the file back to the server)
local function deletion_action_kind(entry, choice)
    if entry.kind == "local_gone" then
        return choice == "delete" and "delete_remote" or "download"
    end
    -- remote_gone
    return choice == "delete" and "delete_local" or "upload"
end

-- Bump the right stats counter after a successful delete/restore.
local function record_deletion_result(stats, entry, choice)
    if choice == "restore" then
        stats.restored = stats.restored + 1
        if entry.kind == "local_gone" and stats.downloaded_rels then
            table.insert(stats.downloaded_rels, entry.rel)
        end
    elseif entry.kind == "local_gone" then
        stats.deleted_remote = stats.deleted_remote + 1
    else
        stats.deleted_local = stats.deleted_local + 1
    end
end

-- Absolute, symlink-resolved view of a path via ffi/util.realpath (C
-- realpath). Resolves relative paths against the process CWD — the same
-- cwd the sync planner's io/lfs calls resolve `download_folder` against —
-- and collapses symlinks/`..` (e.g. Kobo's historical /mnt/onboard alias
-- vs the real mount a newer KOReader reports as the document path).
-- Falls back to the input when realpath fails (file already gone, exotic
-- platform) rather than erroring.
local function abspath(p)
    if type(p) ~= "string" or p == "" then return nil end
    local ok_fi, ffiutil = pcall(require, "ffi/util")
    if ok_fi and ffiutil and ffiutil.realpath then
        return ffiutil.realpath(p) or p
    end
    return p
end

-- Translate the plugin's open-document absolute path into a rel under the
-- download folder, or nil when there is no open document / it lives outside
-- the folder. Used to protect the open book (and its `<book>.sdr/`) from
-- deletion propagation, and to match downloads against the open book for
-- the reload prompt.
-- Both sides are canonicalized first: `download_folder` comes from a
-- PathChooser pick and may be relative to the KOReader data dir or contain
-- symlinked mount segments, while `document.file` is the absolute path the
-- document was opened through. Raw string prefixes disagree on exactly the
-- layouts where sync still works (the filesystem resolves the relative
-- form) — which made the open book look "outside the library" on disk and
-- silently disabled both the reload prompt and deletion protection.
local function open_document_rel(local_folder, open_document_path)
    local root = abspath(local_folder)
    local doc = abspath(open_document_path)
    if not root or not doc then return nil end
    root = root:gsub("/+$", "")
    if root == "" or doc:sub(1, #root + 1) ~= root .. "/" then return nil end
    local rel = doc:sub(#root + 2)
    if rel == "" then return nil end
    return rel
end

-- True when a deletion entry's rel belongs to the open book — either the book
-- file itself or any file under its `<book>.sdr/` sidecar directory.
local function deletion_touches_open_book(rel, book_rel)
    if not book_rel then return false end
    if rel == book_rel then return true end
    local stem = book_rel:gsub("%.[^/.]+$", "")
    local sdr_prefix = stem .. ".sdr/"
    return rel:sub(1, #sdr_prefix) == sdr_prefix
end

-- Filter out deletions that touch the currently open document. Filtered
-- entries simply re-surface on the next sync. Returns the kept list.
local function filter_open_document_deletions(deletions, local_folder, open_document_path)
    local book_rel = open_document_rel(local_folder, open_document_path)
    if not book_rel then return deletions end
    local kept = {}
    for _, d in ipairs(deletions) do
        if deletion_touches_open_book(d.rel, book_rel) then
            logger.dbg("webdav_autosync: deletion skip reason=document-open rel=" .. d.rel)
        else
            table.insert(kept, d)
        end
    end
    return kept
end

-- Batch-dialog title: a COMPACT count summary. The file list itself must
-- never live in the title zone — ButtonDialog only ever scrolls its
-- BUTTON table, never the title — so a long list used to push the decision
-- buttons past the screen bottom (the report that started this: dozens of
-- deletions, unreachable buttons). The list goes into a scrollable body
-- pane instead (see deletion_dialog_body); no capping needed any more.
local function count_deletions(deletions)
    local local_gone, remote_gone = {}, {}
    for _, d in ipairs(deletions) do
        if d.kind == "local_gone" then
            table.insert(local_gone, d)
        else
            table.insert(remote_gone, d)
        end
    end
    return local_gone, remote_gone
end

local function build_deletions_title(deletions)
    local local_gone, remote_gone = count_deletions(deletions)
    local parts = {}
    if #local_gone > 0 then
        table.insert(parts, T(_("%1 deleted on device"), tostring(#local_gone)))
    end
    if #remote_gone > 0 then
        table.insert(parts, T(_("%1 deleted on server"), tostring(#remote_gone)))
    end
    if #parts == 0 then
        return _("Files deleted since last sync.")
    end
    return T(_("Files deleted since last sync (%1):"), tostring(#deletions))
        .. " " .. table.concat(parts, ", ") .. "."
end

-- Full list for the scrollable body pane: every deleted file, grouped by
-- direction. Empty string when there is nothing to show (defensive — the
-- dialog only opens with a non-empty list).
local function build_deletions_body(deletions)
    local local_gone, remote_gone = count_deletions(deletions)
    local lines = {}
    local function group(header, entries)
        if #entries == 0 then return end
        table.insert(lines, header)
        for _, d in ipairs(entries) do
            table.insert(lines, "  " .. d.rel)
        end
    end
    group(_("Deleted on device:"), local_gone)
    if #local_gone > 0 and #remote_gone > 0 then
        table.insert(lines, "")
    end
    group(_("Deleted on server:"), remote_gone)
    return table.concat(lines, "\n")
end

-- Attach the file list to the batch dialog as a scrollable pane of capped
-- height, so the title (counts) and the four decision buttons ALWAYS stay
-- on screen and only the list scrolls. Widgets are required lazily — the
-- offline test harnesses load runner without stubbing the whole widget
-- tree unless they actually drive this dialog.
local function deletion_dialog_body(dialog, deletions)
    local text = build_deletions_body(deletions)
    if text == "" then return end
    local Font = require("ui/font")
    local Geom = require("ui/geometry")
    local Size = require("ui/size")
    local TextBoxWidget = require("ui/widget/textboxwidget")
    local ScrollableContainer = require("ui/widget/container/scrollablecontainer")
    local Screen = require("device").screen
    local avail_w = dialog:getAddedWidgetAvailableWidth()
    local list = TextBoxWidget:new{
        text = text,
        face = Font:getFace("infofont"),
        width = avail_w,
    }
    -- 45% of the screen max: leaves room for the count title, four button
    -- rows and margins even at the largest UI font size. Shorter lists
    -- shrink the pane to fit.
    local cap = math.floor(Screen:getHeight() * 0.45)
    local pane_h = math.min(list:getTextHeight() + 2 * Size.padding.default, cap)
    local body = ScrollableContainer:new{
        dimen = Geom:new{ w = avail_w, h = pane_h },
        show_parent = dialog,
        list,
    }
    body.not_focusable = true -- the decision buttons keep keyboard focus
    -- Physical PgFwd/PgBack (the Forma's page buttons) scroll through
    -- ScrollableContainer's own key handlers — but those report the new
    -- top row back to ButtonDialog for its BUTTON-grid focus bookkeeping,
    -- which dereferences step_scroll_grid. A TextBoxWidget provides no
    -- such grid, so the raw handlers nil-index and crash the widget
    -- stack (bomb icon on the device; touch scrolling never hit it — the
    -- swipe path skips this bookkeeping). Page without grid snapping and
    -- skip the button-grid notify; not scrollable => not handled, so the
    -- keys propagate like any other dialog key.
    body.onScrollPageUp = function(sc)
        if not sc._is_scrollable then return false end
        sc:_scrollBy(0, -sc._crop_h)
        return true
    end
    body.onScrollPageDown = function(sc)
        if not sc._is_scrollable then return false end
        sc:_scrollBy(0, sc._crop_h)
        return true
    end
    dialog:addWidget(body)
end

-- Apply one choice ("delete" | "restore") to one deletion entry, updating
-- stats. Returns nothing; failures append to stats.failures.
local function apply_deletion(plan_obj, entry, choice, stats)
    local action_kind = deletion_action_kind(entry, choice)
    logger.dbg("webdav_autosync: deletion apply rel=" .. entry.rel
        .. " kind=" .. entry.kind .. " choice=" .. choice .. " action=" .. action_kind)
    local ok, msg = sync.do_action(plan_obj, action_kind, entry)
    if ok then
        record_deletion_result(stats, entry, choice)
    else
        stats.failed = stats.failed + 1
        table.insert(stats.failures, entry.rel .. " (" .. tostring(msg) .. ")")
        logger.warn("webdav_autosync: deletion " .. choice .. " failed rel=" .. entry.rel
            .. " err=" .. tostring(msg))
    end
end

-- Dialog ask-primitives: build a ButtonDialogTitle, show it, and PARK
-- the flow coroutine (bg.await) until the user answers. Button taps
-- close the dialog and wake the flow with the choice; dismissal
-- (outside tap / Back key — ButtonDialog's tap_close_callback) wakes it
-- with a "dismissed" tag the resolvers map onto Later/Skip. The old
-- pre-1.9 machinery — per-choice continuation nesting and `handled`
-- flags guarding "continuation runs exactly once" against the
-- button+dismiss race — collapses into bg.await's single-fire done
-- guard: the flow just continues after the ask returns.

local function ask_deletions_batch(deletions)
    local dialog
    return bg.await(function(done)
        local function choose(choice)
            if choice ~= "dismissed" then UIManager:close(dialog) end
            done(choice)
        end
        dialog = ButtonDialogTitle:new{
            title = build_deletions_title(deletions),
            buttons = {
                {{ text = _("Delete all"),  callback = function() choose("delete")  end }},
                {{ text = _("Restore all"), callback = function() choose("restore") end }},
                {{ text = _("Review each"), callback = function() choose("review")  end }},
                {{ text = _("Later"),       callback = function() choose("later")   end }},
            },
            tap_close_callback = function() choose("dismissed") end,
        }
        deletion_dialog_body(dialog, deletions)
        UIManager:show(dialog)
    end)
end

local function ask_deletion_one(entry, idx, total)
    local dialog
    return bg.await(function(done)
        local header = entry.kind == "local_gone"
            and _("Deleted on device — propagate to server?")
            or _("Deleted on server — apply locally?")
        local function pick(choice)
            if choice ~= "dismissed" then UIManager:close(dialog) end
            done(choice)
        end
        dialog = ButtonDialogTitle:new{
            title = T(_("%1 (%2 of %3)"), header, tostring(idx), tostring(total))
                .. "\n" .. entry.rel,
            buttons = {
                {{ text = _("Delete"),  callback = function() pick("delete")  end }},
                {{ text = _("Restore"), callback = function() pick("restore") end }},
                {{ text = _("Later"),   callback = function() pick("later")   end }},
            },
            tap_close_callback = function() pick("dismissed") end,
        }
        UIManager:show(dialog)
    end)
end

-- Batch deletion dialog + application, straight-line in the flow
-- coroutine. Batch "delete"/"restore" propagate every entry; "review"
-- asks per file (dismissal counts as Later for that entry only); batch
-- Later — or dismissing the batch dialog — defers all N so the next
-- qualifying sync re-asks. NOT gated by silent_mode: deletions always
-- surface unless the user opted into auto-delete (see run_planned).
local function resolve_deletions_interactive(plan_obj, deletions, stats, on_done)
    local choice = ask_deletions_batch(deletions)
    if choice == "delete" or choice == "restore" then
        logger.info("webdav_autosync: deletion resolve choice="
            .. (choice == "delete" and "delete_all" or "restore_all"))
        for _, entry in ipairs(deletions) do
            apply_deletion(plan_obj, entry, choice, stats)
        end
    elseif choice == "review" then
        logger.info("webdav_autosync: deletion resolve choice=review")
        for idx, entry in ipairs(deletions) do
            local c = ask_deletion_one(entry, idx, #deletions)
            if c == "later" or c == "dismissed" then
                stats.deferred_deletions = stats.deferred_deletions + 1
                logger.dbg("webdav_autosync: deletion review rel=" .. entry.rel
                    .. " choice=later" .. (c == "dismissed" and " reason=dismissed" or ""))
            else
                apply_deletion(plan_obj, entry, c, stats)
            end
        end
    else -- later (button) or dismissed (tap outside / Back)
        logger.info("webdav_autosync: deletion resolve choice=later"
            .. (choice == "dismissed" and " reason=dismissed" or ""))
        stats.deferred_deletions = stats.deferred_deletions + #deletions
    end
    on_done()
end

-- ---------- conflict dialog chain ----------

local function ask_conflict(c)
    local dialog
    return bg.await(function(done)
        local function pick(action)
            if action ~= "dismissed" then UIManager:close(dialog) end
            done(action)
        end
        dialog = ButtonDialogTitle:new{
            title = T(_("Conflict on %1\nBoth local and remote changed since last sync."), c.rel),
            buttons = {
                {{ text = _("Keep local (upload)"),     callback = function() pick("upload")   end }},
                {{ text = _("Keep remote (download)"),  callback = function() pick("download") end }},
                {{ text = _("Skip"),                    callback = function() pick("skip")     end }},
            },
            tap_close_callback = function() pick("dismissed") end,
        }
        UIManager:show(dialog)
    end)
end

-- Conflict prompts chain in the flow coroutine: one dialog per
-- conflict, applied as answered. Dismissal counts as Skip (same
-- contract as the deletion dialogs).
local function resolve_conflicts_interactive(plan_obj, conflicts, stats, on_done, open_document_path)
    for _, c in ipairs(conflicts) do
        local action = ask_conflict(c)
        local dismissed = action == "dismissed"
        if dismissed then action = "skip" end
        logger.dbg("webdav_autosync: conflict resolution rel=" .. c.rel .. " choice=" .. action
            .. (dismissed and " reason=dismissed" or ""))
        if action == "skip" then
            stats.conflicts_skipped = stats.conflicts_skipped + 1
        else
            if action == "download" and open_document_path and c.local_path == open_document_path then
                c.atomic = true
            end
            local ok, msg = sync.do_action(plan_obj, action, c)
            if ok then
                if action == "download" then
                    stats.downloaded = stats.downloaded + 1
                    if stats.downloaded_rels then
                        table.insert(stats.downloaded_rels, c.rel)
                    end
                else
                    stats.uploaded = stats.uploaded + 1
                end
            else
                stats.failed = stats.failed + 1
                table.insert(stats.failures, c.rel .. " (" .. tostring(msg) .. ")")
            end
        end
    end
    on_done()
end

-- ---------- wifi teardown helper ----------

local function turn_off_wifi_if_requested(ctx)
    if not ctx.turn_off_wifi then return end
    local NetworkMgr = require("ui/network/manager")
    if NetworkMgr.turnOffWifi then NetworkMgr:turnOffWifi() end
end

-- ---------- one-way runner ----------

-- Lock ownership lives at the main.lua entries (acquired before the
-- bg job starts, released by the job's on_finish), never here: the
-- in-flight guard must cover the WiFi round-trip too, which happens
-- before the runner is even reached.

local function run_one_way(ctx)
    local silent_mode = ctx.silent_mode == true
    local chain_stats = ctx.chain_stats
    local syncing_msg
    local note
    if ctx.show_progress then note = ProgressNote.new(_("Syncing…")) end
    if note then
        ctx._on_dir = function() note:dir() end
        -- First paint at tap time, before any network call — never "at the
        -- first server reply" (that made the banner arrive after the whole
        -- walk in the 12/05 field round 2).
        note:start()
    end
    if not silent_mode and not note then
        -- Auto-dismissing "started" toast — the old modal InfoMessage +
        -- forceRePaint was the freeze the background engine removes.
        syncing_msg = InfoMessage:new{ text = _("Syncing…"), timeout = 2 }
        UIManager:show(syncing_msg)
    end
    local downloaded, skipped, failed, err, downloaded_rels
    for attempt = 0, #PLAN_RETRY_DELAYS do
        downloaded, skipped, failed, err, downloaded_rels = sync.run_sync(
                ctx.server_url, ctx.username, ctx.password,
                ctx.local_folder, nil, ctx.file_extensions, ctx._on_dir)
        if not err or not is_transient(err) then break end
        if network_down() then
            logger.info("webdav_autosync: book sync one-way plan aborted reason=network-offline")
            err = tostring(err) .. " — " .. _("network unavailable")
            break
        end
        if not bg.sleep(PLAN_RETRY_DELAYS[attempt + 1]) then break end
        logger.info(string.format(
            "webdav_autosync: book sync one-way plan transient err=%s attempt=%d — retrying silently",
            tostring(err), attempt + 1))
    end
    if syncing_msg then UIManager:close(syncing_msg) end
    if note then note:close() end
    logger.info(string.format(
        "webdav_autosync: book sync done mode=one_way downloaded=%d skipped=%d failed=%d",
        downloaded, skipped, failed))
    if chain_stats then
        local failures = {}
        if err then table.insert(failures, _("book sync") .. " (" .. tostring(err) .. ")") end
        merge_chain_stats(chain_stats, {
            downloaded = downloaded,
            uploaded = 0,
            unchanged = skipped,
            baselined = 0,
            conflicts_skipped = 0,
            failed = failed,
            failures = failures,
            downloaded_rels = downloaded_rels,
        }, "books")
    elseif ctx.toast and not err and failed == 0 then
        toast_summary(_("Sync done."), {
            downloaded = downloaded, uploaded = 0, unchanged = skipped, baselined = 0,
            conflicts_skipped = 0, failed = 0, failures = {},
            deleted_remote = 0, deleted_local = 0, restored = 0, deferred_deletions = 0,
        })
    elseif (not silent_mode) or failed > 0 or err then
        local parts = {}
        table.insert(parts, T(_("Downloaded %1 file(s)."), tostring(downloaded)))
        if skipped > 0 then
            table.insert(parts, T(_("%1 skipped (already exists)."), tostring(skipped)))
        end
        if failed > 0 then
            table.insert(parts, T(_("%1 failed."), tostring(failed)))
        end
        local text = _("Sync done.") .. " " .. table.concat(parts, " ")
        if err then text = text .. "\n\n" .. tostring(err) end
        UIManager:show(InfoMessage:new{ text = text })
    end
    notify_library_refresh(ctx.local_folder, downloaded_rels)
    -- Mirror of run_planned's opts.on_completed for the legacy path: the
    -- caller gets the same { downloaded_rels = ... } shape.
    if ctx.on_completed then
        local ok_cb, cb_err = pcall(ctx.on_completed, { downloaded_rels = downloaded_rels })
        if not ok_cb then
            logger.warn("webdav_autosync: on_completed failed: " .. tostring(cb_err))
        end
    end
    turn_off_wifi_if_requested(ctx)
    if ctx.on_done then ctx.on_done() end
end

-- ---------- planned runner (unified) ----------

local function run_planned(plan_fn, ctx, opts)
    opts = opts or {}
    local silent_mode = opts.silent_mode == true
    local chain_stats = opts.chain_stats
    local chain_section = opts.chain_section
    local syncing_text = opts.syncing_text or _("Syncing…")
    local summary_prefix = opts.summary_prefix or _("Sync done.")
    local plan_failure_label = opts.plan_failure_label or _("sync")
    local plan_failure_prefix = opts.plan_failure_prefix or _("Sync failed: %1")
    local on_action_failure = opts.on_action_failure
    local on_done = opts.on_done
    local toast = opts.toast == true

    local syncing_msg
    local note
    if opts.show_progress then note = ProgressNote.new(syncing_text) end
    if note then
        ctx._on_dir = function() note:dir() end
        -- First paint at tap time, before any network call — never "at the
        -- first server reply" (that made the banner arrive after the whole
        -- walk in the 12/05 field round 2).
        note:start()
    end
    if not silent_mode and not note then
        syncing_msg = InfoMessage:new{ text = syncing_text, timeout = 2 }
        UIManager:show(syncing_msg)
    end

    -- Planning is where oversized syncs used to die with wantread on
    -- strict servers. Transient failures retry silently in the
    -- background (the reader keeps running through the backoff sleep);
    -- only the last attempt's failure surfaces. A provably-down
    -- network (radio off / no default route) aborts the ladder
    -- immediately — an 80 s wait could never fix it, and the field
    -- report was indistinguishable from a hang.
    local plan_obj, err
    for attempt = 0, #PLAN_RETRY_DELAYS do
        plan_obj, err = plan_fn(ctx)
        if plan_obj or not is_transient(err) then break end
        if network_down() then
            logger.info(string.format(
                "webdav_autosync: %s plan aborted reason=network-offline err=%s",
                plan_failure_label, tostring(err)))
            err = tostring(err) .. " — " .. _("network unavailable")
            break
        end
        if not bg.sleep(PLAN_RETRY_DELAYS[attempt + 1]) then break end
        logger.info(string.format(
            "webdav_autosync: %s plan transient err=%s attempt=%d — retrying silently",
            plan_failure_label, tostring(err), attempt + 1))
    end
    if syncing_msg then UIManager:close(syncing_msg) end

    if not plan_obj then
        if note then note:close() end
        logger.warn(string.format(
            "webdav_autosync: %s plan failed: %s", plan_failure_label, tostring(err)))
        if chain_stats then
            merge_plan_failure(chain_stats, err, chain_section, plan_failure_label)
        else
            UIManager:show(InfoMessage:new{
                text = T(plan_failure_prefix, tostring(err)),
            })
        end
        turn_off_wifi_if_requested(ctx)
        if on_done then on_done() end
        return
    end

    local stats = init_stats_from_plan(plan_obj)
    if note then
        note:begin_actions(#plan_obj.actions.to_download + #plan_obj.actions.to_upload)
    end
    run_action_loop(plan_obj, stats, on_action_failure, opts.open_document_path,
        note and function() note:action() end)
    -- The note is job-phase furniture: retire it before cache flush and
    -- dialogs so the summary/dialog owns the screen from here on.
    if note then note:close() end

    -- Flush the cache BEFORE possibly parking for hours on the deletion
    -- / conflict dialogs: rows for actions that already ran must
    -- survive a reboot while the dialogs are still open, or the next
    -- sync would replay (or worse: re-download) completed transfers.
    sync.save_cache(plan_obj)

    local conflicts = plan_obj.actions.conflicts
    local function finish()
        sync.save_cache(plan_obj)
        notify_library_refresh(plan_obj.local_folder, stats.downloaded_rels)
        if opts.log_done then opts.log_done(stats) end
        -- Caller hook (e.g. "the book you are reading was just updated →
        -- offer reload"). pcall-guarded: a bug in the callback must never
        -- strand the sync flow.
        if opts.on_completed then
            local ok_cb, cb_err = pcall(opts.on_completed, stats)
            if not ok_cb then
                logger.warn("webdav_autosync: on_completed failed: " .. tostring(cb_err))
            end
        end
        if chain_stats then
            merge_chain_stats(chain_stats, stats, chain_section)
        elseif toast and stats.failed == 0 then
            -- Backgrounded manual run: small auto-dismissing toast.
            -- Failures deliberately keep the full click-to-dismiss
            -- summary — they need an answer (the tap).
            toast_summary(summary_prefix, stats)
        elseif (not silent_mode) or stats.failed > 0 then
            show_summary(summary_prefix, stats)
        end
        turn_off_wifi_if_requested(ctx)
        if on_done then on_done() end
    end

    local function do_conflicts()
        if #conflicts == 0 then
            finish()
            return
        end
        logger.info(string.format(
            "webdav_autosync: %s surfacing conflicts count=%d",
            plan_failure_label, #conflicts))
        resolve_conflicts_interactive(plan_obj, conflicts, stats, finish, opts.open_document_path)
    end

    -- Deletions run before conflicts (action loop → deletions → conflicts →
    -- summary). Filter out any entry touching the currently open document
    -- first — those re-surface next sync.
    local deletions = filter_open_document_deletions(
        plan_obj.actions.deletions or {}, plan_obj.local_folder, opts.open_document_path)
    if #deletions == 0 then
        do_conflicts()
        return
    end

    local local_gone, remote_gone = 0, 0
    for _, d in ipairs(deletions) do
        if d.kind == "local_gone" then local_gone = local_gone + 1
        else remote_gone = remote_gone + 1 end
    end
    logger.info(string.format(
        "webdav_autosync: deletions detected local_gone=%d remote_gone=%d",
        local_gone, remote_gone))

    -- Auto-delete opt-out: apply "delete" to every entry without the
    -- dialog. Safety nets stay in front of this line: the empty-index
    -- mount-failure guards (sync.lua) and the open-document filter just
    -- above.
    if settings.get("deletions_auto", false) then
        logger.info(string.format(
            "webdav_autosync: deletion resolve choice=auto-delete count=%d", #deletions))
        for _, entry in ipairs(deletions) do
            apply_deletion(plan_obj, entry, "delete", stats)
        end
        do_conflicts()
        return
    end
    resolve_deletions_interactive(plan_obj, deletions, stats, do_conflicts)
end

return {
    run_planned = run_planned,
    run_one_way = run_one_way,
    resolve_conflicts_interactive = resolve_conflicts_interactive,
    resolve_deletions_interactive = resolve_deletions_interactive,
    init_stats_from_plan = init_stats_from_plan,
    run_action_loop = run_action_loop,
    make_empty_chain_stats = make_empty_chain_stats,
    chain_total_failed = chain_total_failed,
    merge_chain_stats = merge_chain_stats,
    merge_plan_failure = merge_plan_failure,
    show_summary = show_summary,
    show_chain_summary = show_chain_summary,
    notify_library_refresh = notify_library_refresh,
    open_document_rel = open_document_rel,
    abspath = abspath,
    turn_off_wifi_if_requested = turn_off_wifi_if_requested,
    toast_summary = toast_summary,
    is_transient = is_transient,
}
