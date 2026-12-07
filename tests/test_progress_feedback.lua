-- Offline harness for the 1.12.4 field-feedback changes:
--   * manual syncs carry a persistent, non-modal ProgressNote (a
--     re-painting Notification toast) instead of dying after the 2 s
--     started-toast — the "feels frozen" complaint came from the ~25 s
--     of total silence between tap and result, not from a real freeze;
--   * a PROVABLY down network (radio off / no default route) aborts the
--     {20,60} plan-retry ladder immediately: waiting 80 s could never
--     fix a dead radio, and it reads exactly like a hang;
--   * the chain-scoped walk cache (webdav.walk_cache_enable) lets a
--     progress→books chain plan from ONE remote walk; .sdr writes (all
--     a progress phase can produce) never invalidate it, anything else
--     does; disabling restores per-call walking.
-- Run from repo root:  lua5.1 tests/test_progress_feedback.lua
package.path = (arg[0]:match("^(.*)/[^/]+$") or ".") .. "/../?.lua;" .. package.path

local now = 0
local sched = {}

-- Controllable wall clock. ProgressNote's 2 s paint throttle reads
-- os.time(); frozen harness time silently throttles every non-forced
-- paint away, which once let a flush-policy assertion pass while
-- measuring zero paints. Tests that want repeated paints advance
-- fake_wall.
local fake_wall = 100000
-- Intentional monkey-patch (frozen harness clock); selene's stdlib rule
-- cannot know a test is doing it on purpose.
-- selene: allow(incorrect_standard_library_use)
os.time = function() return fake_wall end
local shown, closed = {}, {}
-- Declared BEFORE the UIManager stub: the closure below captures it as an
-- upvalue only if the local already exists here; declared later it would
-- silently read a nil global and every broadcastEvent threw.
local events = {}
local repaints = 0
package.loaded["ui/uimanager"] = {
    show = function(_, w) table.insert(shown, w) end,
    close = function(_, w) table.insert(closed, w) end,
    forceRePaint = function() repaints = repaints + 1 end,
    broadcastEvent = function(_, ev) table.insert(events, ev) end,
    nextTick = function(_, f) f() end,
    scheduleIn = function(_, secs, f) table.insert(sched, { at = now + (secs or 0), fn = f }) end,
}
package.loaded["ui/widget/infomessage"] = { new = function(_, t)
    return { class = "InfoMessage", text = t.text, timeout = t.timeout }
end }
local notif_created = 0
package.loaded["ui/widget/notification"] = { new = function(_, t)
    notif_created = notif_created + 1
    return { class = "Notification", text = t.text, timeout = t.timeout }
end }
package.loaded["ui/widget/buttondialogtitle"] = { new = function(_, t) return t end }
package.loaded["ui/event"] = { new = function(_, name, arg) return { name = name, arg = arg } end }
package.loaded["logger"] = { dbg = function() end, info = function() end,
                             warn = function() end, error = function() end }
package.loaded["gettext"] = setmetatable({}, { __call = function(_, s) return s end })
package.loaded["ffi/util"] = { template = function(s, ...)
    local args = { ... }
    return (s:gsub("%%(%d)", function(i) return tostring(args[tonumber(i)]) end))
end, realpath = function(p) return p end }
package.loaded["luasettings"] = { open = function() return {
    saveSetting = function() end, flush = function() end, readSetting = function() return {} end } end }
package.loaded["datastorage"] = { getSettingsDir = function() return "/tmp" end }
package.loaded["util"] = { makePath = function() return true end,
                           partialMD5 = function() return "hash" end }
package.loaded["libs/libkoreader-lfs"] = {
    attributes = function() return { mode = "file", size = 10, modification = 1000 } end,
    dir = function() return function() return nil end end,
}
package.loaded["settings"] = { get = function(_, default) return default end }

-- Controllable NetworkMgr surface (the exact probes network_down uses).
local radio_on, route_up = true, true
package.loaded["ui/network/manager"] = {
    isWifiOn = function() return radio_on end,
    hasDefaultRoute = function() return route_up end,
}

-- Fake transport (same canned-PROPFIND style as test_list_all).
local req_log = {}
local scenario_fn = nil
local scenario_body = nil
package.loaded["ltn12"] = {
    source = { string = function(s)
        local done = false
        return function() if done then return nil end done = true; return s end
    end },
    sink = { table = function(t)
        return function(chunk) if chunk then table.insert(t, chunk) end return 1 end
    end },
}
package.loaded["socket.http"] = { request = function(req)
    table.insert(req_log, (req.method or "GET") .. " " .. req.url)
    local code = scenario_fn and scenario_fn(req.url, req.headers and tostring(req.headers.Depth)) or 500
    if req.sink and scenario_body then req.sink(scenario_body); req.sink(nil) end
    return 1, code, {}, "OK"
end }

local FM_DIR = nil -- mutable stand-in for the file manager's visible folder
package.loaded["apps/filemanager/filemanagerutil"] = {
    getCurrentFolder = function() return FM_DIR end,
}

local webdav = require("webdav")
local bg = require("bg")
local runner = require("runner")
local sync = require("sync")
sync.save_cache = function() end -- no real state cache in this harness

local failures = 0
local function check(name, cond, extra)
    if cond then print("PASS  " .. name)
    else
        failures = failures + 1
        print("FAIL  " .. name .. (extra and ("  [" .. extra .. "]") or ""))
    end
end
local function advance(until_secs)
    local target = now + (until_secs or 0)
    local steps = 0
    while steps < 500 do
        local best_i, best_at
        for i, e in ipairs(sched) do
            if e.at <= target and (not best_at or e.at < best_at) then
                best_i, best_at = i, e.at
            end
        end
        if not best_i then break end
        local e = table.remove(sched, best_i)
        now = math.max(now, e.at)
        steps = steps + 1
        e.fn()
    end
end
local function reset_ui() shown, closed = {}, {} end

local DNS_ERR = "List failed: temporary failure in name resolution"

-- ---- A: offline fast-fail vs. ladder ---------------------------------------
-- Radio off: a transient plan failure must NOT burn {20,60}s.
radio_on, route_up = false, false
reset_ui()
local attempts_a = 0
local done_a = 0
bg.spawn("offline-ladder", function()
    runner.run_planned(function() attempts_a = attempts_a + 1; return nil, DNS_ERR end,
        { server_url = "https://x/dav", username = "u", password = "p", local_folder = "/d" },
        { show_progress = false, plan_failure_label = "progress sync",
          plan_failure_prefix ="Progress sync failed: %1",
          on_done = function() done_a = done_a + 1 end })
end)
check("offline: exactly ONE plan attempt (ladder aborted, no 80 s wait)",
    attempts_a == 1, tostring(attempts_a))
check("offline: no backoff was ever scheduled", #sched == 0, tostring(#sched))
local failure_msg
for _, w in ipairs(shown) do
    if w.class == "InfoMessage" and w.text:find("network unavailable") then failure_msg = w end
end
check("offline: user told within seconds, wording names the network",
    failure_msg ~= nil and failure_msg.timeout == nil)
check("offline: on_done fired (chain lock owners see a clean end)", done_a == 1)

-- Radio up, route up: the ladder must still grind (server blips).
radio_on, route_up = true, true
reset_ui()
local attempts_b = 0
bg.spawn("online-ladder", function()
    runner.run_planned(function() attempts_b = attempts_b + 1; return nil, DNS_ERR end,
        { server_url = "https://x/dav", username = "u", password = "p", local_folder = "/d" },
        { show_progress = false, plan_failure_label = "progress sync",
          plan_failure_prefix ="Progress sync failed: %1",
          on_done = function() end })
end)
advance(300)
check("online: full ladder runs (1 + 2 silent retries)", attempts_b == 3, tostring(attempts_b))

-- Route up but radio OFF is equally conclusive (some servers/DNS lie):
radio_on, route_up = false, true
reset_ui()
local attempts_c = 0
bg.spawn("radio-off-ladder", function()
    runner.run_planned(function() attempts_c = attempts_c + 1; return nil, DNS_ERR end,
        { server_url = "https://x/dav", username = "u", password = "p", local_folder = "/d" },
        { show_progress = false, plan_failure_label = "progress sync",
          plan_failure_prefix ="Progress sync failed: %1",
          on_done = function() end })
end)
check("radio-off (route cached up): ladder aborted too", attempts_c == 1, tostring(attempts_c))

-- ---- B: ProgressNote lifecycle (manual, show_progress = true) --------------
radio_on, route_up = true, true
reset_ui()
local notif_before = notif_created
local dirs_seen = 0
bg.spawn("banner", function()
    runner.run_planned(function(c)
        for _ = 1, 3 do dirs_seen = dirs_seen + 1; c._on_dir() end -- planner's per-dir hook
        return { actions = { to_download = {}, to_upload = {}, conflicts = {}, deletions = {} },
                 local_folder = "/d" }
    end,
        { server_url = "https://x/dav", username = "u", password = "p", local_folder = "/d" },
        { show_progress = true, silent_mode = true, -- chain-style: note IS the feedback
          plan_failure_label = "progress sync", on_done = function() end })
end)
local notes_shown, notes_closed = 0, 0
for _, w in ipairs(shown) do if w.class == "Notification" then notes_shown = notes_shown + 1 end end
for _, w in ipairs(closed) do if w.class == "Notification" then notes_closed = notes_closed + 1 end end
check("note: banner was painted at least once during planning",
    notes_shown >= 1, string.format("shown=%d created=%d", notes_shown, notif_created - notif_before))
check("note: banner retired before the flow ends (close called)",
    notes_closed >= notes_shown and notes_shown >= 1,
    string.format("shown=%d closed=%d", notes_shown, notes_closed))
local no_started_infomsg = true
for _, w in ipairs(shown) do
    if w.class == "InfoMessage" and w.timeout then no_started_infomsg = false end
end
check("note: the 2 s 'started' InfoMessage is replaced, not doubled", no_started_infomsg)
check("note: planner dir hook fired (3 dirs counted)", dirs_seen == 3, tostring(dirs_seen))

-- Same scenario, but watching the flush counter: the dir-hook paints must
-- NOT re-force the screen (each flush costs an e-ink marker wait inside
-- the main loop — round-3 lesson: that is pressure page turns need).
reset_ui()
local rp2_before = repaints
local notif2_before = notif_created
bg.spawn("no-flush", function()
    runner.run_planned(function(c)
        for _ = 1, 8 do
            fake_wall = fake_wall + 2   -- outlive the 2 s paint throttle
            dirs_seen2 = (dirs_seen2 or 0) + 1
            c._on_dir()
        end
        return { actions = { to_download = {}, to_upload = {}, conflicts = {}, deletions = {} },
                 local_folder = "/d" }
    end,
        { server_url = "https://x/dav", username = "u", password = "p", local_folder = "/d" },
        { show_progress = true, silent_mode = true,
          plan_failure_label = "progress sync", on_done = function() end })
end)
-- Without this guard the flush assertion is vacuous: a frozen clock
-- throttles every dir paint away (that is how 1.12.5 shipped still
-- force-flushing every paint despite a green suite).
local dir_paints = notif_created - notif2_before
check("note: throttled dir paints actually run when 2 s elapse",
    dir_paints >= 7, string.format("paints=%d", dir_paints))
check("note: only the start paint force-flushes (dir paints go via the queue)",
    repaints == rp2_before + 1,
    string.format("flushes=%d paints=%d", repaints - rp2_before, dir_paints))

-- The tap-time paint rule: the banner must appear BEFORE any planner
-- work (a slow first request must never gate the first frame). A planner
-- that never calls _on_dir at all still gets exactly one forced paint.
reset_ui()
local rp_before = repaints
bg.spawn("start-paint", function()
    runner.run_planned(function()
        return { actions = { to_download = {}, to_upload = {}, conflicts = {}, deletions = {} },
                 local_folder = "/d" }
    end,
        { server_url = "https://x/dav", username = "u", password = "p", local_folder = "/d" },
        { show_progress = true, silent_mode = true,
          plan_failure_label = "progress sync", on_done = function() end })
end)
local start_notifs = 0
for _, w in ipairs(shown) do if w.class == "Notification" then start_notifs = start_notifs + 1 end end
check("note: painted at job start even when the planner reports no dirs",
    start_notifs == 1, tostring(start_notifs))
local rp_after = repaints
check("note: start paint flushes synchronously (only flush)",
    rp_after == rp_before + 1, string.format("%d vs %d", rp_after, rp_before + 1))

-- show_progress off (auto runs): no Notification may appear at all.
reset_ui()
bg.spawn("silent", function()
    runner.run_planned(function()
        return { actions = { to_download = {}, to_upload = {}, conflicts = {}, deletions = {} },
                 local_folder = "/d" }
    end,
        { server_url = "https://x/dav", username = "u", password = "p", local_folder = "/d" },
        { show_progress = false, silent_mode = true,
          plan_failure_label = "progress sync", on_done = function() end })
end)
local any_notif = false
for _, w in ipairs(shown) do if w.class == "Notification" then any_notif = true end end
check("auto runs stay silent (no banner)", not any_notif)

-- ---- C: chain walk cache ----------------------------------------------------
local function ms(...) return '<?xml version="1.0"?><d:multistatus xmlns:d="DAV:">'
    .. table.concat({ ... }) .. '</d:multistatus>' end
local function resp(href, coll)
    return '<d:response><d:href>' .. href .. '</d:href><d:propstat><d:prop><d:resourcetype>'
        .. (coll and '<d:collection/>' or '') .. '</d:resourcetype><d:getetag>"e1"</d:getetag>'
        .. '<d:getlastmodified>Sun, 15 Nov 2026 15:37:41 GMT</d:getlastmodified>'
        .. '<d:getcontentlength>123</d:getcontentlength></d:prop>'
        .. '<d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>'
end
local CA = "https://cache-a.example.org/dav/lib"
scenario_fn = function(url, depth)
    if depth == "infinity" then return 403 end -- force the recursive walk (like the real edge)
    if url == CA .. "/" or url == CA then
        scenario_body = ms(resp("/dav/lib", true), resp("/dav/lib/book.pdf"), resp("/dav/lib/a.sdr", true))
    elseif url:find("a%.sdr") then
        scenario_body = ms(resp("/dav/lib/a.sdr", true), resp("/dav/lib/a.sdr/metadata.epub.lua"))
    end
    return 207
end

webdav.walk_cache_enable(true)
local w1 = webdav.list_all(CA, "u", "p")
local props_1 = 0
for _, l in ipairs(req_log) do if l:find("^PROPFIND") then props_1 = props_1 + 1 end end
local w2 = webdav.list_all(CA, "u", "p")
local props_2 = 0
for _, l in ipairs(req_log) do if l:find("^PROPFIND") then props_2 = props_2 + 1 end end
check("walk cache: second list_all costs zero requests",
    props_2 == props_1 and w1 and w2 and #w1 == #w2,
    string.format("props %d->%d", props_1, props_2))

-- A sidecar deletion (all the progress phase can do) must NOT invalidate.
webdav.delete(CA .. "/a.sdr/metadata.epub.lua", "u", "p")
local w3 = webdav.list_all(CA, "u", "p")
local props_3 = 0
for _, l in ipairs(req_log) do if l:find("^PROPFIND") then props_3 = props_3 + 1 end end
check("walk cache: .sdr writes leave the cache intact", props_3 == props_2,
    string.format("props %d->%d", props_2, props_3))

-- A book-path deletion (impossible in a progress phase, possible in a
-- books phase) MUST invalidate: next list_all re-walks.
webdav.delete(CA .. "/book.pdf", "u", "p")
local w4 = webdav.list_all(CA, "u", "p")
local props_4 = 0
for _, l in ipairs(req_log) do if l:find("^PROPFIND") then props_4 = props_4 + 1 end end
check("walk cache: non-sidecar write invalidates", props_4 > props_3 and w4 and #w4 == 3,
    string.format("props %d->%d", props_3, props_4))

webdav.walk_cache_enable(false)
local w5 = webdav.list_all(CA, "u", "p")
local props_5 = 0
for _, l in ipairs(req_log) do if l:find("^PROPFIND") then props_5 = props_5 + 1 end end
check("walk cache: disabled => plain walking is back", props_5 > props_4)

-- ---- D: library refresh scope (cover-storm suppression) ---------------------
local function invalidations()
    local n = 0
    for _, e in ipairs(events) do if e.name == "InvalidateMetadataCache" then n = n + 1 end end
    return n
end
events = {}
FM_DIR = "/dl/kopencode"
runner.notify_library_refresh("/dl", {
    "kopencode/a.epub",             -- book IN the visible folder -> invalidate
    "kobo-dev/crash.log",           -- elsewhere -> no cover-regen trigger
    "notes.sdr/metadata.epub.lua",  -- sidecar of /dl/notes.epub -> elsewhere
})
check("library refresh: per-book invalidation scoped to the visible folder",
    invalidations() == 1, tostring(invalidations()))
check("library refresh: global BookMetadataChanged still broadcast",
    events[#events] and events[#events].name == "BookMetadataChanged")
events = {}
FM_DIR = nil  -- folder unknown (harness/edge context) -> legacy unscoped behavior
runner.notify_library_refresh("/dl", { "kopencode/a.epub", "kobo-dev/crash.log" })
check("library refresh: unknown folder falls back to full invalidation",
    invalidations() == 2, tostring(invalidations()))

os.exit(failures == 0 and 0 or 1)
