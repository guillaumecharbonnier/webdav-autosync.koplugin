-- Offline harness for the "Files deleted since last sync" batch dialog and
-- the per-file review chain. Regression for the device report "the popup
-- lists too many files so I can't reach the bottom buttons": the list must
-- NOT live in the (never-scrolling) title zone — it goes into a capped
-- scrollable body pane attached via ButtonDialog:addWidget, while the four
-- decision buttons stay pinned below. Drives the REAL exported
-- runner.resolve_deletions_interactive against stubbed widgets.
--
-- 1.9 note: the dialogs are now coroutine-parked (bg.await), so every
-- scenario runs the resolver inside a REAL bg job on the REAL bg engine —
-- the harness only fakes UIManager's scheduler. Showing a dialog parks the
-- flow and returns; pressing a button (or tap-closing) resumes it, so the
-- apply/stats/on_done side effects run inside the press call, mirroring a
-- real tap resuming the parked job.
-- Run from repo root:  lua5.1 tests/test_deletion_dialog.lua
package.path = (arg[0]:match("^(.*)/[^/]+$") or ".") .. "/../?.lua;" .. package.path

local shown, closed = {}, {}
local deferred = {}

package.loaded["ui/uimanager"] = {
    show = function(_, w) table.insert(shown, w) end,
    close = function(_, w) table.insert(closed, w) end,
    forceRePaint = function() end,
    broadcastEvent = function() end,
    scheduleIn = function() end,
    nextTick = function(_, f) table.insert(deferred, f) end,
}
package.loaded["ui/widget/infomessage"] = { new = function(_, t) return { class = "InfoMessage", text = t.text, timeout = t.timeout } end }
package.loaded["ui/event"] = { new = function(_, name) return { name = name } end }
package.loaded["logger"] = { dbg = function() end, info = function() end,
                             warn = function() end, error = function() end }
package.loaded["gettext"] = setmetatable({}, { __call = function(_, s) return s end })
package.loaded["ffi/util"] = { template = function(s, ...)
    local args = { ... }
    return (s:gsub("%%(%d)", function(i) return tostring(args[tonumber(i)]) end))
end }
package.loaded["triggers"] = {
    acquire_sync_lock = function() end,
    release_sync_lock = function() end,
    check_in_flight = function() return false end,
}
package.loaded["settings"] = { get = function(_, default) return default end }
package.loaded["luasettings"] = {}
package.loaded["datastorage"] = {}

-- Lazily required inside deletion_dialog_body.
package.loaded["ui/font"] = { getFace = function() return { size = 18 } end }
package.loaded["ui/geometry"] = { new = function(_, t) return t end }
package.loaded["ui/size"] = { padding = { default = 5 }, margin = {}, border = {} }
package.loaded["device"] = {
    screen = { getHeight = function() return 1404 end, getWidth = function() return 1072 end },
}
local text_height = 5000 -- tall list: forces the cap (per-scenario overridable)
package.loaded["ui/widget/textboxwidget"] = {
    new = function(_, t)
        return { class = "TextBoxWidget", text = t.text, width = t.width,
                 getTextHeight = function() return text_height end }
    end,
}
package.loaded["ui/widget/container/scrollablecontainer"] = {
    new = function(_, t)
        local o = { class = "ScrollableContainer", dimen = t.dimen,
                    show_parent = t.show_parent, content = t[1],
                    -- stand-in for the state ScrollableContainer lazily
                    -- builds on first paint:
                    _is_scrollable = true, _crop_h = 500, _calls = {},
                    _scrollBy = function(sc, dx, dy)
                        table.insert(sc._calls, { dx = dx, dy = dy })
                    end }
        return o
    end,
}

-- ButtonDialog-shaped stub: records addWidget, exposes buttons/title, and
-- is the widget closed by the dialog code paths.
local dialogs = {}
local ButtonDialogTitleStub = {}
ButtonDialogTitleStub.__index = ButtonDialogTitleStub
function ButtonDialogTitleStub:getAddedWidgetAvailableWidth() return 600 end
function ButtonDialogTitleStub:addWidget(w)
    self.added = self.added or {}
    table.insert(self.added, w)
end
-- ButtonDialog's real _onPageScrollToRow dereferences the button grid;
-- any call from the TEXT pane is the device-crash regression.
function ButtonDialogTitleStub:_onPageScrollToRow()
    error("button-grid page-scroll bookkeeping called from text pane")
end
package.loaded["ui/widget/buttondialogtitle"] = {
    new = function(_, tbl)
        local o = setmetatable({ title = tbl.title, buttons = tbl.buttons,
                                 tap_close_callback = tbl.tap_close_callback },
            ButtonDialogTitleStub)
        table.insert(dialogs, o)
        return o
    end,
}

local applied = {}
package.loaded["sync"] = {
    do_action = function(plan_obj, action, entry)
        table.insert(applied, { action = action, rel = entry.rel })
        return true
    end,
    save_cache = function() end,
}

local runner = require("runner")
local bg = require("bg")

local failures = 0
local function check(name, cond, extra)
    if cond then print("PASS  " .. name)
    else
        failures = failures + 1
        print("FAIL  " .. name .. (extra and ("  [" .. extra .. "]") or ""))
    end
end

-- Run fn inside a real bg job; drain any nextTick deferrals afterwards.
local function run_flow(fn)
    bg.spawn("test-flow", fn)
    local guard = 0
    while #deferred > 0 and guard < 50 do
        guard = guard + 1
        local batch = deferred
        deferred = {}
        for _, f in ipairs(batch) do f() end
    end
end

local function scenario()
    shown, closed, dialogs, applied, deferred = {}, {}, {}, {}, {}
    text_height = 5000
end

local function mk_deletions()
    local d = {}
    for i = 1, 3 do
        table.insert(d, { kind = "local_gone", rel = string.format("kook/gone%d.pdf", i) })
    end
    for i = 1, 2 do
        table.insert(d, { kind = "remote_gone", rel = string.format("kontes/lost%d.pdf", i) })
    end
    return d
end

local function fresh_stats()
    local stats = runner.init_stats_from_plan({ actions = { downloads = {}, uploads = {} } })
    stats.downloaded_rels = {}
    return stats
end

local function press(dialog, text)
    for _, row in ipairs(dialog.buttons) do
        for _, b in ipairs(row) do
            if b.text == text then b.callback() return true end
        end
    end
    return false
end

local PLAN = { local_folder = "/mnt/onboard/Vahid", actions = { conflicts = {} } }
local function resolve_with(deletions, stats, on_done)
    run_flow(function()
        runner.resolve_deletions_interactive(PLAN, deletions, stats, on_done)
    end)
end

-- 1: batch dialog layout contract — compact title, scrollable full list,
--    all five rels present, pane capped below half the screen.
scenario()
local deletions, stats, done_calls = mk_deletions(), fresh_stats(), 0
resolve_with(deletions, stats, function() done_calls = done_calls + 1 end)
local batch = dialogs[1]
check("batch dialog shown", batch ~= nil and shown[1] == batch)
check("flow parked on the dialog", done_calls == 0 and bg.job_name() == "test-flow")
check("title compact: counts, no file names",
    batch.title:find("5") ~= nil and batch.title:find("3 deleted on device") ~= nil
    and batch.title:find("2 deleted on server") ~= nil
    and not batch.title:find("%.pdf"),
    batch.title)
local body = batch.added and batch.added[1]
check("body pane attached via addWidget", body ~= nil and body.class == "ScrollableContainer")
check("body lists EVERY file (no cap)",
    body and body.content.text:find("kook/gone3.pdf") ~= nil
    and body.content.text:find("kontes/lost2.pdf") ~= nil)
check("body grouped by direction",
    body and body.content.text:find("Deleted on device:") ~= nil
    and body.content.text:find("Deleted on server:") ~= nil)
check("pane height capped (<= 45% of screen)",
    body and body.dimen.h <= math.floor(1404 * 0.45) and body.dimen.h > 0,
    body and tostring(body.dimen.h))
-- Retire this scenario's parked job before the next scenario() resets
-- state: only one bg job lives at a time.
dialogs[1].tap_close_callback()
check("short list shrinks the pane", (function()
    scenario()
    text_height = 100
    resolve_with(mk_deletions(), fresh_stats(), function() end)
    local b = dialogs[1].added[1]
    local h = b and b.dimen.h
    dialogs[1].tap_close_callback()
    return h == 100 + 2 * 5
end)())

-- 1b: physical page keys (Forma side buttons). Regression for the device
-- bomb: the stock ScrollableContainer key handlers notify ButtonDialog's
-- button-grid bookkeeping, which nil-indexes the (absent) text-pane grid.
-- The pane must instead page by a full crop and never call the notify
-- (the stub's _onPageScrollToRow raises, so any call surfaces as a FAIL).
scenario()
resolve_with(mk_deletions(), fresh_stats(), function() end)
local pane = dialogs[1].added[1]
local ok_down, ret_down = pcall(pane.onScrollPageDown, pane)
check("keys: PgFwd pages the pane down, no crash/notify",
    ok_down and ret_down == true and pane._calls[1]
    and pane._calls[1].dy == pane._crop_h,
    tostring(ok_down) .. "/" .. tostring(ret_down))
local ok_up, ret_up = pcall(pane.onScrollPageUp, pane)
check("keys: PgBack pages the pane up",
    ok_up and ret_up == true and pane._calls[2]
    and pane._calls[2].dy == -pane._crop_h,
    tostring(ok_up) .. "/" .. tostring(ret_up))
pane._is_scrollable = false
local ok_none, ret_none = pcall(pane.onScrollPageDown, pane)
check("keys: non-scrollable pane leaves keys unhandled",
    ok_none and ret_none == false)
dialogs[1].tap_close_callback() -- retire the parked job

-- 2: Delete all -> every entry propagated, on_done exactly once, job
--    retires (lock would be released here in production via on_finish).
scenario()
deletions, stats, done_calls = mk_deletions(), fresh_stats(), 0
resolve_with(deletions, stats, function() done_calls = done_calls + 1 end)
press(dialogs[1], "Delete all")
check("delete all: propagated all 5", #applied == 5, tostring(#applied))
check("delete all: right kinds",
    applied[1].action == "delete_remote" and applied[4].action == "delete_local")
check("delete all: stats", stats.deleted_remote == 3 and stats.deleted_local == 2)
check("delete all: on_done once", done_calls == 1 and closed[1] == dialogs[1])
check("delete all: job retired", bg.job_name() == nil)

-- 3: dismissal (outside tap) -> Later semantics, no action, flow resumed.
scenario()
deletions, stats, done_calls = mk_deletions(), fresh_stats(), 0
resolve_with(deletions, stats, function() done_calls = done_calls + 1 end)
dialogs[1].tap_close_callback()
check("dismiss: deferred all", stats.deferred_deletions == 5 and #applied == 0)
check("dismiss: on_done once", done_calls == 1)

-- 4: Review each -> one dialog per file, ordered "k of N" counters, mixed
--    choices, continuation runs exactly once at the very end.
scenario()
deletions, stats, done_calls = mk_deletions(), fresh_stats(), 0
resolve_with(deletions, stats, function() done_calls = done_calls + 1 end)
press(dialogs[1], "Review each")
local n = #deletions
local expectations = { "delete", "restore", "later", "dismiss", "delete" }
for k = 1, n do
    local d = dialogs[1 + k]
    if not d then check("review " .. k .. ": dialog shown", false); break end
    check("review " .. k .. ": counter and file in title",
        d.title:find(k .. " of " .. n) ~= nil
        and d.title:find(deletions[k].rel, 1, true) ~= nil,
        d.title)
    local choice = expectations[k]
    if choice == "dismiss" then d.tap_close_callback()
    elseif choice == "later" then press(d, "Later")
    elseif choice == "delete" then press(d, "Delete")
    else press(d, "Restore") end
end
check("review: on_done once after the chain", done_calls == 1, tostring(done_calls))
check("review: applied exactly the non-later non-dismiss entries", #applied == 3, tostring(#applied))
check("review: counters",
    stats.deleted_remote == 1 -- entry1 local_gone deleted
    and stats.restored == 1   -- entry2 local_gone restored
    and stats.deferred_deletions == 2 -- Later + dismissed
    and stats.deleted_local == 1,     -- entry5 remote_gone deleted
    string.format("dr=%d rs=%d df=%d dl=%d",
        stats.deleted_remote, stats.restored, stats.deferred_deletions, stats.deleted_local))

-- 5: double-answer guard — the parked flow resumes exactly once even if a
--    button and a dismissal both fire (bg.await single-fire contract).
scenario()
deletions, stats, done_calls = mk_deletions(), fresh_stats(), 0
resolve_with(deletions, stats, function() done_calls = done_calls + 1 end)
press(dialogs[1], "Delete all")
dialogs[1].tap_close_callback() -- late dismiss after the button already answered
press(dialogs[1], "Restore all") -- and a stray second button press
check("double-answer: still exactly one resolution",
    done_calls == 1 and stats.deleted_remote == 3 and stats.restored == 0,
    string.format("done=%d dr=%d rs=%d", done_calls, stats.deleted_remote, stats.restored))

os.exit(failures == 0 and 0 or 1)
