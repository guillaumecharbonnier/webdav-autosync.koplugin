-- Offline harness for the silent transient-error retry layers added with
-- the background engine:
--   * planning failures (wantread / timeouts / 5xx) retry in the job with
--     the PLAN_RETRY_DELAYS backoff and only report after the last try;
--   * action failures get ONE retry after ACTION_RETRY_DELAY via
--     sync.do_action's wrapper — but only inside a job (bg.sleep gates).
-- Loads the REAL runner, sync and webdav (for is_transient) against
-- stubbed widgets and a fake scheduler driving the REAL bg engine. The
-- transport itself is a flaky stub: webdav.download_file fails the first
-- time and succeeds on retry.
-- Run from repo root:  lua5.1 tests/test_transient_retry.lua
package.path = (arg[0]:match("^(.*)/[^/]+$") or ".") .. "/../?.lua;" .. package.path

local now = 0
local sched = {}
local shown = {}

package.loaded["ui/uimanager"] = {
    show = function(_, w) table.insert(shown, w) end,
    close = function() end,
    forceRePaint = function() end,
    broadcastEvent = function() end,
    nextTick = function(_, f) f() end,
    scheduleIn = function(_, secs, f) table.insert(sched, { at = now + (secs or 0), fn = f }) end,
}
package.loaded["ui/widget/infomessage"] = { new = function(_, t)
    return { class = "InfoMessage", text = t.text, timeout = t.timeout }
end }
package.loaded["ui/widget/buttondialogtitle"] = { new = function(_, t) return t end }
package.loaded["ui/event"] = { new = function(_, name) return { name = name } end }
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
-- Fake lfs: every path is a 10-byte file.
package.loaded["libs/libkoreader-lfs"] = {
    attributes = function() return { mode = "file", size = 10, modification = 1000 } end,
    dir = function() return function() return nil end end,
}
-- webdav loads against stubbed LuaSocket pieces; we keep its real
-- is_transient and only patch download_file per scenario.
package.loaded["ltn12"] = { source = {}, sink = {} }
package.loaded["socket.http"] = { request = function() error("no sync transport in tests") end }
package.loaded["settings"] = { get = function(_, default) return default end }

local webdav = require("webdav")
local bg = require("bg")
local runner = require("runner")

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
    return steps
end

local function reset()
    now, sched, shown = 0, {}, {}
end

local function fake_plan(actions)
    local a = actions or {}
    return {
        local_folder = "/mnt/onboard/lib",
        server_url = "https://x.example/dav", username = "u", password = "p",
        cache_files = {},
        actions = {
            to_download = a.to_download or {},
            to_upload = a.to_upload or {},
            conflicts = a.conflicts or {},
            deletions = a.deletions or {},
            skipped_unchanged = 0,
            baselined = 0,
        },
    }
end

-- ---------- 1: planning retry ladder ----------
reset()
local attempts, planned_ok = 0, false
local finish_calls = 0
bg.spawn("plan-retry", function()
    runner.run_planned(function()
        attempts = attempts + 1
        if attempts == 1 then return nil, "List failed: wantread (stalled mid-body)" end
        if attempts == 2 then return nil, "List failed: 503 Service Unavailable" end
        planned_ok = true
        return fake_plan()
    end, {}, { toast = true, plan_failure_label = "progress sync",
               on_done = function() finish_calls = finish_calls + 1 end })
end)
check("plan attempt 1 parks on the 20 s backoff",
    attempts == 1 and #sched == 1 and sched[1].at == 20 and not planned_ok,
    string.format("attempts=%d sched=%s", attempts, tostring(sched[1] and sched[1].at)))
-- Only the 2 s "started" toast may be on screen during the backoff —
-- no failure popup, no summary: retries are silent until they run out.
check("silent during backoff (only the started toast)",
    #shown == 1 and (shown[1].timeout or 0) > 0
    and (shown[1].text or ""):find("Syncing") ~= nil,
    shown[1] and tostring(shown[1].text))
advance(20)
check("plan attempt 2 parks on the 60 s backoff",
    attempts == 2 and #sched == 1 and sched[1].at == 80 and #shown == 1,
    string.format("attempts=%d sched=%s", attempts, tostring(sched[1] and sched[1].at)))
advance(100)
check("plan attempt 3 completes the sync", attempts == 3 and planned_ok and finish_calls == 1)
check("success ends with one auto-dismissing toast",
    #shown == 2 and shown[2].class == "InfoMessage" and (shown[2].timeout or 0) > 0
    and (shown[2].text or ""):find("Nothing to sync") ~= nil,
    shown[2] and tostring(shown[2].text))

-- ---------- 2: non-transient plan failure: NO retry, report once ----------
reset()
attempts = 0
bg.spawn("plan-4xx", function()
    runner.run_planned(function()
        attempts = attempts + 1
        return nil, "List failed: 403 Forbidden"
    end, {}, { plan_failure_label = "progress sync",
               plan_failure_prefix = "Progress sync failed: %1",
               on_done = function() finish_calls = finish_calls end })
end)
advance(3600)
check("403: exactly one attempt", attempts == 1, tostring(attempts))
check("403: reported click-to-dismiss", #shown == 2 and (shown[2].timeout == nil)
    and (shown[2].text or ""):find("403") ~= nil, shown[2] and tostring(shown[2].text))

-- ---------- 3: action-level retry inside the job ----------
reset()
local dl_calls = 0
webdav.download_file = function()
    dl_calls = dl_calls + 1
    if dl_calls == 1 then return nil, "HTTP wantread" end
    return true
end
local stats3
bg.spawn("action-retry", function()
    runner.run_planned(function()
        return fake_plan({ to_download = {
            { rel = "a.pdf", remote_url = "https://x/a.pdf", local_path = "/mnt/onboard/lib/a.pdf" },
        } })
    end, {}, { on_done = function() end, toast = true,
               log_done = function(s) stats3 = s end })
end)
check("action 1st try failed silently",
    dl_calls == 1 and stats3 == nil and #sched == 1 and sched[1].at == 10,
    string.format("dl=%d sched=%s", dl_calls, tostring(sched[1] and sched[1].at)))
advance(20)
check("action retried after 10 s and succeeded",
    dl_calls == 2 and stats3 and stats3.downloaded == 1 and stats3.failed == 0,
    stats3 and string.format("dl=%d failed=%d", stats3.downloaded, stats3.failed))
check("success toast, not a failure report",
    #shown == 2 and (shown[2].timeout or 0) > 0 and (shown[2].text or ""):find("1") ~= nil,
    shown[2] and tostring(shown[2].text))

-- ---------- 4: non-transient action failure: no retry ----------
reset()
dl_calls = 0
webdav.download_file = function() dl_calls = dl_calls + 1; return nil, "HTTP 404" end
stats3 = nil
bg.spawn("action-404", function()
    runner.run_planned(function()
        return fake_plan({ to_download = {
            { rel = "b.pdf", remote_url = "https://x/b.pdf", local_path = "/mnt/onboard/lib/b.pdf" },
        } })
    end, {}, { on_done = function() end, log_done = function(s) stats3 = s end })
end)
advance(3600)
check("404 action: one attempt only", dl_calls == 1, tostring(dl_calls))
check("404 action: counted as failure",
    stats3 and stats3.failed == 1 and stats3.downloaded == 0)

-- ---------- 5: outside a job there is no sleep, hence no retry ----------
reset()
dl_calls = 0
webdav.download_file = function() dl_calls = dl_calls + 1; return nil, "HTTP wantread" end
local plan5 = fake_plan({ to_download = {
    { rel = "c.pdf", remote_url = "https://x/c.pdf", local_path = "/mnt/onboard/lib/c.pdf" },
} })
local stats5 = runner.init_stats_from_plan(plan5)
runner.run_action_loop(plan5, stats5, nil, nil) -- main context, no bg job
check("no-job: transient action failure fails fast (no hang, no retry)",
    dl_calls == 1 and stats5.failed == 1,
    string.format("dl=%d failed=%d", dl_calls, stats5.failed))

-- ---------- 6: classifier contract ----------
check("is_transient: wantread/wantwrite/timeout/closed",
    webdav.is_transient("wantread") and webdav.is_transient("wantwrite")
    and webdav.is_transient("List failed: timeout") and webdav.is_transient("HTTP closed"))
check("is_transient: 5xx yes (except 501), 429 yes, 4xx no",
    webdav.is_transient(503) and webdav.is_transient(500) and webdav.is_transient(429)
    and not webdav.is_transient(501) and not webdav.is_transient(403)
    and not webdav.is_transient("HTTP 403") and webdav.is_transient("HTTP 503")
    and not webdav.is_transient("HTTP 501"))
check("is_transient: DNS/route blips yes, local rejections no",
    webdav.is_transient("host or service not provided, or not known")
    and webdav.is_transient("List failed: unreachable")
    and not webdav.is_transient("rename failed")
    and not webdav.is_transient(nil) and not webdav.is_transient(false))

os.exit(failures == 0 and 0 or 1)
