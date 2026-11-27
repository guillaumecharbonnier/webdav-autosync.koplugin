-- Offline harness for the first-level "Sync everything" icon tab: tapping
-- it closes the menu and runs the full chain — progress phase first, then
-- books — with one combined summary at the end, auto-reload (NO dialog)
-- when the books phase replaced the open book, and the WiFi radio put
-- back down only if the chain itself woke it. Loads the REAL main.lua and
-- runner against stubbed widgets; runner.run_planned is replaced by a
-- driver that replays production's completion order (merge chain stats ->
-- on_completed -> on_done).
-- Run from repo root:  lua5.1 tests/test_sync_everything.lua
package.path = (arg[0]:match("^(.*)/[^/]+$") or ".") .. "/../?.lua;" .. package.path

local shown = {}     -- widgets passed to UIManager:show
local ticked = {}    -- closures passed to UIManager:nextTick
local opened = {}    -- files passed to ReaderUI:showReader

local function class_stub(name)
    local cls = {}
    cls.new = function(_, tbl)
        local o = setmetatable({ class = name }, { __index = cls })
        for k, v in pairs(tbl or {}) do o[k] = v end
        return o
    end
    return cls
end

package.loaded["ui/uimanager"] = {
    show = function(_, w) table.insert(shown, w) end,
    nextTick = function(_, f) table.insert(ticked, f) end,
    close = function() end,
}
package.loaded["ui/widget/infomessage"] = class_stub("InfoMessage")
package.loaded["ui/widget/confirmbox"] = class_stub("ConfirmBox")
package.loaded["ui/widget/buttondialogtitle"] = class_stub("ButtonDialogTitle")
package.loaded["ui/widget/container/widgetcontainer"] = {
    extend = function(self, o) return setmetatable(o, { __index = self }) end,
}
package.loaded["ui/event"] = {
    new = function(_, name) return { name = name } end,
}
package.loaded["dispatcher"] = { registerAction = function() end }
package.loaded["ui"] = { show_help = function() end }
package.loaded["luasettings"] = {}
package.loaded["datastorage"] = {}
package.loaded["util"] = { makePath = function() return true end }
package.loaded["webdav"] = {}
package.loaded["logger"] = { dbg = function() end, info = function() end,
                             warn = function() end, error = function() end }
package.loaded["gettext"] = setmetatable({}, { __call = function(_, s) return s end })
package.loaded["ffi/util"] = { template = function(s) return s end, realpath = function(p) return p end }
package.loaded["apps/reader/readerui"] = {
    showReader = function(_, file) table.insert(opened, file) end,
}

local cfg = { server_url = "https://x.example/dav", username = "u", password = "p",
              download_folder = "/mnt/onboard/Vahid", file_extensions = "" }
package.loaded["settings"] = {
    mark_auto_run = function() end,
    is_master_on = function() return true end,
    get = function(key, default) return cfg[key] or default end,
}
package.loaded["triggers"] = { check_in_flight = function() return false end }

local wifi = { state = true, on_calls = 0 }
package.loaded["ui/network/manager"] = {
    isWifiOn = function() return wifi.state end,
    isOnline = function() return wifi.state end,
    turnOnWifi = function(_, cb) wifi.on_calls = wifi.on_calls + 1; wifi.state = true; cb() end,
    turnOffWifi = function() wifi.state = false end,
}

local WebDAVSync = require("main")

-- Production module under test; only its entry points are replaced so no
-- network code runs. The real chain helpers (make_empty_chain_stats,
-- merge_chain_stats, show_chain_summary) stay live — the summary text and
-- the rels merge are exactly what we assert on.
local runner = require("runner")
local planned, specs, spec_n = {}, {}, 0
runner.run_planned = function(plan_fn, ctx, opts)
    spec_n = spec_n + 1
    table.insert(planned, { ctx = ctx, opts = opts, section = opts.chain_section })
    local spec = specs[spec_n] or {}
    local stats = spec.stats or {}
    if opts.chain_stats then
        runner.merge_chain_stats(opts.chain_stats, stats, opts.chain_section)
    end
    if opts.on_completed then opts.on_completed(stats) end
    if opts.on_done then opts.on_done() end
end
runner.run_one_way = runner.run_planned

G_reader_settings = {
    isTrue = function() return true end,
    readSetting = function() return "doc" end,
    nilOrTrue = function() return true end,
}

local failures = 0
local function check(name, cond, extra)
    if cond then print("PASS  " .. name)
    else failures = failures + 1; print("FAIL  " .. name .. (extra and ("  [" .. extra .. "]") or "")) end
end

local DOC = "/mnt/onboard/Vahid/fusion-panel/book.pdf"
local BOOK_REL = "fusion-panel/book.pdf"

local function ok_stats(extra)
    local s = { downloaded = 0, uploaded = 0, unchanged = 0, baselined = 0,
                conflicts_skipped = 0, failed = 0, failures = {} }
    for k, v in pairs(extra or {}) do s[k] = v end
    return s
end
local PROGRESS_OK = ok_stats({ uploaded = 1 })

local function scenario(wifi_on)
    shown, ticked, opened, planned, specs = {}, {}, {}, {}, {}
    spec_n = 0
    wifi.state = wifi_on
    wifi.on_calls = 0
    cfg.server_url = "https://x.example/dav"
end

local function new_self(with_doc)
    local events = {}
    local ui = {
        document = with_doc and { file = DOC } or false,
        handleEvent = function(_, ev) table.insert(events, ev.name) end,
    }
    return setmetatable({ ui = ui }, { __index = WebDAVSync }), events
end

local function any_confirmbox()
    for _, w in ipairs(shown) do if w.class == "ConfirmBox" then return true end end
    return false
end
local function last_infomessage()
    for i = #shown, 1, -1 do
        if shown[i].class == "InfoMessage" then return shown[i] end
    end
end

-- 1: reader tap, WiFi already on, open book updated on the server.
scenario(true)
specs = { { stats = PROGRESS_OK },
          { stats = ok_stats({ downloaded = 1, unchanged = 2,
                               downloaded_rels = { BOOK_REL } }) } }
local s, events = new_self(true)
WebDAVSync.onSyncEverythingTab(s)
check("tap: reader menu closed", events[1] == "CloseReaderMenu", tostring(events[1]))
check("tap: work deferred out of the menu flow", #planned == 0 and #ticked == 1,
    string.format("planned=%d ticked=%d", #planned, #ticked))
ticked[1]()
check("chain: progress phase runs first, then books",
    planned[1] and planned[1].section == "progress"
    and planned[2] and planned[2].section == "books",
    planned[1] and tostring(planned[1].section))
check("chain: shared stats accumulator",
    planned[1].opts.chain_stats == planned[2].opts.chain_stats)
check("chain: both phases silent (single summary)",
    planned[1].opts.silent_mode and planned[2].opts.silent_mode)
check("book swap: no confirmation dialog", not any_confirmbox())
check("book swap: reload queued via nextTick", #ticked == 2, tostring(#ticked))
ticked[2]()
check("book swap: showReader got the open file", opened[1] == DOC, tostring(opened[1]))
local sum = last_infomessage()
check("summary: one combined report",
    sum and sum.class == "InfoMessage"
    and (sum.text or ""):find("Book sync:") ~= nil
    and (sum.text or ""):find("Reading progress sync:") ~= nil,
    sum and tostring(sum.text))
check("radio: untouched teardown when it was already on",
    not planned[2].ctx.turn_off_wifi)

-- 2: WiFi off at tap time -> progress pre-flight enables it, books phase
-- carries turn_off_wifi so the chain puts the radio back down; the
-- re-entry after the radio must carry silent_mode + chain_stats (once it
-- didn't: stray per-phase summary, orphaned stats).
scenario(false)
specs = { { stats = PROGRESS_OK },
          { stats = ok_stats({ downloaded = 1, downloaded_rels = { BOOK_REL } }) } }
s = new_self(true)
WebDAVSync.syncEverything(s)
check("wifi-off: radio enabled once by the chain", wifi.on_calls == 1, tostring(wifi.on_calls))
check("wifi-off: chain survived the radio round-trip",
    #planned == 2 and planned[1].section == "progress" and planned[2].section == "books",
    tostring(#planned))
check("wifi-off: re-entered progress phase stayed silent",
    planned[1].opts.silent_mode and planned[1].opts.chain_stats == planned[2].opts.chain_stats)
check("wifi-off: books phase owns the teardown", planned[2].ctx.turn_off_wifi == true)
check("wifi-off: no confirmation dialog", not any_confirmbox())

-- 3: open book NOT updated -> no reload, no dialog, summary only.
scenario(true)
specs = { { stats = PROGRESS_OK }, { stats = ok_stats({ unchanged = 5 }) } }
s = new_self(true)
WebDAVSync.syncEverything(s)
check("no update: nothing reloaded", #ticked == 0 and #opened == 0,
    string.format("ticked=%d opened=%d", #ticked, #opened))
check("no update: no dialog", not any_confirmbox())
sum = last_infomessage()
check("no update: still reported", sum and (sum.text or ""):find("Book sync:") ~= nil)

-- 4: file-manager instance -> closes the FM menu, no reload machinery.
scenario(true)
specs = { { stats = PROGRESS_OK },
          { stats = ok_stats({ downloaded = 1, downloaded_rels = { BOOK_REL } }) } }
s, events = new_self(false)
WebDAVSync.onSyncEverythingTab(s)
check("fm tap: FM menu closed", events[1] == "CloseFileManagerMenu", tostring(events[1]))
ticked[1]()
check("fm tap: chain ran", #planned == 2, tostring(#planned))
-- ticked[1] was the deferred chain kickoff; no reload closure may follow.
check("fm tap: nothing to reload", #ticked == 1 and #opened == 0,
    string.format("ticked=%d opened=%d", #ticked, #opened))

-- 5: unconfigured server -> honest message, no chain at all.
scenario(true)
cfg.server_url = ""
s = new_self(true)
WebDAVSync.syncEverything(s)
check("unconfigured: warned", #shown == 1 and shown[1].class == "InfoMessage"
    and (shown[1].text or ""):find("not configured") ~= nil,
    shown[1] and tostring(shown[1].text))
check("unconfigured: no chain", #planned == 0)

os.exit(failures == 0 and 0 or 1)
