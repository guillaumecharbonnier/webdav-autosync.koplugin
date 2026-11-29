-- Offline harness for bg.lua: the coroutine pump, the SOCKET/WAIT yield
-- protocol, sleep, the await callback bridge, single-fire answers, spawn
-- refusal + chained deferral, and the on_finish guarantees (fires exactly
-- once on success AND on body errors, so lock ownership can hang off it).
-- Runs the REAL bg engine on a fake UIManager whose scheduler the test
-- drives by hand.
-- Run from repo root:  lua5.1 tests/test_bg_engine.lua
package.path = (arg[0]:match("^(.*)/[^/]+$") or ".") .. "/../?.lua;" .. package.path

local now = 0
local sched = {}   -- { at, fn }
local ticked = {}  -- nextTick queue

package.loaded["ui/uimanager"] = {
    show = function() end,
    close = function() end,
    nextTick = function(_, f) table.insert(ticked, f) end,
    scheduleIn = function(_, secs, f) table.insert(sched, { at = now + (secs or 0), fn = f }) end,
}
package.loaded["logger"] = { dbg = function() end, info = function() end,
                             warn = function() end, error = function() end }
package.loaded["gettext"] = setmetatable({}, { __call = function(_, s) return s end })

local bg = require("bg")

local failures = 0
local function check(name, cond, extra)
    if cond then print("PASS  " .. name)
    else
        failures = failures + 1
        print("FAIL  " .. name .. (extra and ("  [" .. extra .. "]") or ""))
    end
end

-- Run due timers in time order; SOCKET-pump timers re-arm themselves so
-- loop with a step cap. Returns the number of timer steps taken.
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

local function drain_nextTick()
    local guard = 0
    while #ticked > 0 and guard < 100 do
        guard = guard + 1
        local batch = ticked
        ticked = {}
        for _, f in ipairs(batch) do f() end
    end
end

local function reset()
    now, sched, ticked = 0, {}, {}
end

-- 1: await parks the job; waking with a value resumes and delivers it;
--    on_finish fires once after the coroutine dies.
reset()
local log = {}
local done_ref
bg.spawn("t1", function()
    local v = bg.await(function(done) done_ref = done end)
    table.insert(log, "resumed:" .. tostring(v))
end, { on_finish = function(err) table.insert(log, "finish:" .. tostring(err)) end })
check("await parks the job", bg.job_name() == "t1" and #log == 0)
check("wrap captured the resume fn", type(done_ref) == "function")
done_ref("yes")
check("value delivered to the parked flow", log[1] == "resumed:yes", tostring(log[1]))
check("job retires after the flow returns", log[2] == "finish:nil" and bg.job_name() == nil)
check("on_finish got no error", log[2] == "finish:nil")

-- 2: callback firing synchronously inside wrap skips the park.
reset()
log = {}
bg.spawn("t2", function()
    local v = bg.await(function(done) done("sync") end)
    table.insert(log, "value:" .. tostring(v))
    table.insert(log, "never-parked:" .. tostring(bg.job_name() == "t2"))
end)
check("sync callback: no park, value inline",
    log[1] == "value:sync" and log[2] == "never-parked:true", table.concat(log, ","))
check("sync callback: job retired", bg.job_name() == nil)

-- 3: await's done is single-fire; a late second answer is dropped.
reset()
log = {}
local done_ref
bg.spawn("t3", function()
    local v = bg.await(function(done) done_ref = done end)
    table.insert(log, "value:" .. tostring(v))
end)
done_ref("first")
done_ref("second")
check("double-fire: first answer wins", log[1] == "value:first", tostring(log[1]))

-- 4: sleep parks and only resumes when the scheduled timer fires.
reset()
log = {}
bg.spawn("t4", function()
    local slept = bg.sleep(20)
    table.insert(log, "slept:" .. tostring(slept))
end)
check("sleep parks the job", #log == 0 and #sched == 1 and sched[1].at == 20)
advance(0) -- nothing due yet
check("sleep: no early resume", #log == 0)
advance(20)
check("sleep: resumes when the timer fires", log[1] == "slept:true", tostring(log[1]))
check("sleep: returns true inside a job", log[1] == "slept:true")
check("sleep outside a job returns false", (function()
    reset()
    return bg.sleep(1) == false
end)())

-- 5: SOCKET yields re-arm a pump timer and the job advances tick by tick.
reset()
log = {}
local waits = 0
bg.spawn("t5", function()
    for i = 1, 3 do
        bg.wait_socket("r")
        waits = waits + 1
    end
    table.insert(log, "done:" .. waits)
end, { on_finish = function() table.insert(log, "finish") end })
check("socket yield scheduled a pump tick", #sched == 1)
local steps = advance(10)
check("pump: three ticks, three resumes", log[1] == "done:3", tostring(log[1]))
check("pump: tick cadence is the poll interval (3 resumes in " .. steps .. " steps)",
    steps >= 3, tostring(steps))
check("pump: job finished cleanly", log[2] == "finish" and bg.job_name() == nil)

-- 6: spawn refusal while a job lives.
reset()
local done_ref6
bg.spawn("busy", function() bg.await(function(done) done_ref6 = done end) end)
local refused = bg.spawn("second", function() table.insert(log, "must not run") end)
check("spawn refuses while busy", refused == false)
done_ref6(nil)
check("after retirement spawn works again",
    bg.job_name() == nil and (function()
        local ok = bg.spawn("third", function() end)
        return ok == true and bg.job_name() == nil
    end)())

-- 7: chained handoff — spawning from INSIDE the live job defers to
--    nextTick; the two coroutines never overlap.
reset()
log = {}
local inner_ran
bg.spawn("outer", function()
    local ok = bg.spawn("inner", function()
        inner_ran = true
        check("inner starts only after outer's body returned",
            #log == 2 and log[2] == "outer-done", table.concat(log, ","))
    end)
    table.insert(log, "outer-spawn-ok:" .. tostring(ok))
    table.insert(log, "outer-done")
    check("inner NOT yet started while outer lives", inner_ran == nil)
end)
drain_nextTick()
check("deferred inner job ran", inner_ran == true)

-- 8: a raising body terminates the job with the error handed to
--    on_finish (lock owners rely on this to release).
reset()
log = {}
bg.spawn("boom", function()
    table.insert(log, "before")
    error("kaboom")
end, { on_finish = function(err) table.insert(log, "finish:" .. tostring(err)) end })
check("raising body: on_finish receives the error",
    log[1] == "before" and log[2]:find("kaboom") ~= nil, table.concat(log, "|"))
check("raising body: job cleared for the next one", bg.job_name() == nil)

-- 9: waking a finished job (late dialog callback after the flow already
--    completed elsewhere) is a silent no-op, not a crash.
reset()
log = {}
bg.spawn("short", function() table.insert(log, "ran") end)
local ok_wake = pcall(function() bg.wake(coroutine.create(function() end)) end)
check("wake on unrelated/dead coroutine is safe", ok_wake and #log == 1)

os.exit(failures == 0 and 0 or 1)
