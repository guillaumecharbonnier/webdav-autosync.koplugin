-- Offline harness for the adaptive tick pacing added after the 12/05
-- field round 3: opening a PDF (crengine hint chunks) while a chain
-- walked the server made queued page-turn presses wait ~13 s, because
-- UIManager dispatches one input event per loop iteration and every
-- socket cycle displaced a tap. The pump now MEASURES its own lateness:
-- a tick landing far behind its deadline means the loop is saturated,
-- so the job skips the resume and doubles its cadence (bounded), and
-- returns to full speed as soon as ticks land on time again.
-- Run from repo root:  lua5.1 tests/test_bg_pacing.lua
package.path = (arg[0]:match("^(.*)/[^/]+$") or ".") .. "/../?.lua;" .. package.path

local now = 0            -- fake seconds (shared with the socket.gettime stub)
local sched = {}
local infos = {}

package.loaded["ui/uimanager"] = {
    show = function() end,
    close = function() end,
    forceRePaint = function() end,
    nextTick = function(_, f) f() end,
    scheduleIn = function(_, secs, f) table.insert(sched, { at = now + (secs or 0), fn = f }) end,
}
package.loaded["logger"] = {
    dbg = function() end, warn = function() end, error = function() end,
    info = function(s) table.insert(infos, s) end,
}
package.loaded["gettext"] = setmetatable({}, { __call = function(_, s) return s end })
package.loaded["socket"] = { gettime = function() return now end }

local bg = require("bg")

local failures = 0
local function check(name, cond, extra)
    if cond then print("PASS  " .. name)
    else
        failures = failures + 1
        print("FAIL  " .. name .. (extra and ("  [" .. extra .. "]") or ""))
    end
end

-- Pump one step: run the earliest task after advancing `now` past its
-- deadline by `late` seconds (simulating a main loop busy elsewhere for
-- that long). Returns the task's deadline overshoot.
local function step(late)
    local best_i
    for i, e in ipairs(sched) do
        if e.at <= now + 10 and (not best_i or e.at < sched[best_i].at) then best_i = i end
    end
    if not best_i then return nil end
    local e = table.remove(sched, best_i)
    now = math.max(now, e.at) + late
    e.fn()
    return now
end

-- ---- A: congested loop — job keeps progressing but at a slowed cadence ----
local resumes = {}
local finish_hits = 0
bg.spawn("congested", function()
    for _ = 1, 10 do
        table.insert(resumes, now)
        bg.wait_socket("r")
    end
end, { on_finish = function() finish_hits = finish_hits + 1 end })

for _ = 1, 60 do if not sched[1] then break end step(0.5) end

-- Under a loop busy 500 ms per iteration the job still ran (never
-- starved), but far fewer resumes per second than the 40 Hz ideal.
local secs = resumes[#resumes] - resumes[1]
local rate = (#resumes - 1) / (secs > 0 and secs or 1)
check("pacing: job still progresses under sustained congestion", #resumes >= 8, tostring(#resumes))
check("pacing: effective cadence capped near 4 Hz when loop is saturated",
    rate <= 8, string.format("%.1f resumes/s", rate))
local pacing_log
for _, s in ipairs(infos) do if s:find("bg job pacing") then pacing_log = s end end
check("pacing: completion log names skipped ticks and lateness",
    pacing_log ~= nil and pacing_log:find("skipped_ticks=") ~= nil
    and pacing_log:find("max_late=500ms") ~= nil, tostring(pacing_log))
check("pacing: on_finish fired exactly once", finish_hits == 1, tostring(finish_hits))

-- ---- B: idle loop — zero interference, full 25 ms cadence ----
now = 0; sched = {}; infos = {}
local resumes_b = {}
bg.spawn("idle", function()
    for _ = 1, 20 do
        table.insert(resumes_b, now)
        bg.wait_socket("r")
    end
end)
for _ = 1, 60 do if not sched[1] then break end step(0) end
local gaps_b = {}
for i = 2, #resumes_b do table.insert(gaps_b, resumes_b[i] - resumes_b[i - 1]) end
local max_gap_b = 0
for _, g in ipairs(gaps_b) do if g > max_gap_b then max_gap_b = g end end
check("pacing: responsive loop keeps the 25 ms cadence",
    #resumes_b == 20 and max_gap_b < 0.03,
    string.format("n=%d maxgap=%.3f", #resumes_b, max_gap_b))
local any_log_b = false
for _, s in ipairs(infos) do if s:find("bg job pacing") then any_log_b = true end end
check("pacing: healthy jobs say nothing about pacing", not any_log_b)

-- ---- C: congestion ends -> cadence recovers to full speed ----
now = 0; sched = {}; infos = {}
local resumes_c = {}
bg.spawn("recovering", function()
    for _ = 1, 20 do
        table.insert(resumes_c, now)
        bg.wait_socket("r")
    end
end)
for _ = 1, 12 do if not sched[1] then break end step(0.5) end   -- congested phase
for _ = 1, 60 do if not sched[1] then break end step(0) end     -- loop frees up
local tail = 0
for i = math.max(2, #resumes_c - 3), #resumes_c do
    tail = math.max(tail, resumes_c[i] - resumes_c[i - 1])
end
check("pacing: cadence returns to 25 ms once the loop recovers",
    #resumes_c == 20 and tail < 0.03,
    string.format("n=%d tailgap=%.3f", #resumes_c, tail))

os.exit(failures == 0 and 0 or 1)
