--[[--
Background execution engine for the WebDAV Auto Sync plugin.

Runs a whole sync flow inside a Lua coroutine so the UI loop keeps
turning while the flow works: page flips, menu taps and repaints all
proceed while a WebDAV request is in flight. The coroutine communicates
through three yield tokens consumed by this module's pump:

  * SOCKET — "the socket I yielded with would block in this mode".
    The pump re-resumes the coroutine on a fixed 25 ms UIManager tick.
    The tick cadence is deliberately dumb (no fd polling): each resume
    lets the transport drain greedily until the socket is empty again,
    and between resumes the reader handles any pending input. UI
    latency is bounded by the tick; CPU cost is one coroutine resume
    per tick while a transfer is active.
  * WAIT — "park me until someone wakes me". Used for UI callbacks
    (dialog buttons, NetworkMgr:turnOnWifi) via `bg.await`, and for
    backoff sleeps via `bg.sleep`. Nothing reschedules; `bg.wake` (or
    the sleep timer) re-enters the pump.

Exactly one job runs at a time — the sync in-flight lock already
guarantees one sync, and `spawn` refuses (returns false) if another job
is still active. Chained phases (sync-everything: progress then books)
hand off from inside the parent coroutine's tail: spawning from within
the live job defers the child to `UIManager:nextTick`, i.e. to just
after the parent retires, so the two coroutines never overlap.

Transport coupling is deliberately loose: `webdav.do_request` asks
`bg.in_async()` (job alive + LuaSocket present + engine not marked
broken) and picks the non-blocking transport only inside such a job.
Outside — plain calls from tests, or after `bg.async_broken()` was
called when a non-blocking attempt failed on an environment surprise —
the exact pre-1.9 blocking LuaSocket path runs instead. Dialogs, WiFi
waits and sleeps keep working in that degraded mode because they only
need the coroutine, never the async socket.
--]]--

local UIManager = require("ui/uimanager")
local logger = require("logger")
local _ = require("gettext")

-- socket / socket.gettime: only needed by the async transport; the
-- coroutine machinery (await/sleep) works without them, so load lazily
-- and degrade instead of failing the whole plugin.
local socket_ok, socket = pcall(require, "socket")
if not socket_ok then socket = nil end

local POLL_INTERVAL = 0.025 -- s between resumes of a socket-blocked job

-- Adaptive pacing. UIManager dispatches ONE pending input event per loop
-- iteration, so while the loop is saturated (crengine PDF hint chunks,
-- cover generation, big repaints) every socket cycle we run pushes the
-- user's queued taps one iteration further back. The 12/05 crash.log
-- proved the UX cost: opening a PDF while a chain walked the server made
-- page-turn button presses wait ~13 s (event-timestamp vs log-timestamp).
-- A tick that lands far behind its own deadline is exactly the signal
-- that the loop is saturated: step aside (skip the resume) and slow the
-- cadence until ticks land on time again. Idle or file-manager loops
-- never trip this — the same walks showed 0 input lag there.
local LATE_BACKOFF_THRESHOLD = 0.15 -- s of overshoot that counts as "busy loop"
local LATE_BACKOFF_MAX = 0.25       -- never slow the cadence beyond this

local clock_now
if socket and socket.gettime then
    clock_now = socket.gettime
else
    -- No LuaSocket => no async transport anyway; ticks are rare and the
    -- blocking path runs inside one resume regardless. Second-granularity
    -- lateness only makes us more conservative.
    clock_now = os.time
end

local SOCKET = "SOCKET"
local WAIT = "WAIT"

local bg = {}

-- The single live job: { name, co, on_finish, manual, finished }.
local current = nil

-- Set once an async transport attempt fails in a way that says "this
-- environment does not like our non-blocking plumbing" (missing LuaSec,
-- socket API difference, …). All later requests take the proven blocking
-- path; background UI behavior (dialogs, no modal) is unaffected.
local async_broken = false

local function in_job()
    return current ~= nil and current.co == coroutine.running()
end

--- Can the async (non-blocking socket) transport run right now?
--- True only while executing inside the live job's coroutine.
function bg.in_async()
    return socket ~= nil and not async_broken and in_job()
end

--- Mark the async transport unusable for the rest of the process.
--- Called by webdav when a non-blocking attempt fails structurally;
--- the in-flight request falls back to the blocking transport itself.
function bg.async_broken_mark()
    if not async_broken then
        async_broken = true
        logger.warn("webdav_autosync: bg async transport disabled for this process")
    end
end

local finish -- forward decl (resume -> finish)

-- Optional job-end listener (webdav.lua parks/keeps a keep-alive
-- socket across requests; it must not outlive the job, where Wi-Fi
-- may drop or suspend with a dead socket held). Set once by the
-- consumer; called from finish() before on_finish runs.
local on_job_end_fn = nil
function bg.on_job_end(fn)
    on_job_end_fn = fn
end

-- ---------- main-loop probe (field forensics, 12/05 round 3) ----------
-- The round-3 log proved the FM's input events sit in the kernel queue
-- (kernel stamps lag the log by up to 14 s) while OUR ticks keep firing
-- and toasts keep painting — i.e. UIManager's frame loop runs but never
-- reaches Input:waitEvent, or waitEvent does not return them. UIManager's
-- only path that can skip input for seconds is its `repeat _checkTasks
-- until not _task_queue_dirty` loop: a self-rescheduling due task starves
-- the poll forever while timers keep running. Whether that is what
-- happens HERE (and which queue is jammed) is decided by this probe:
-- every ~40 job ticks (≈1 s) it logs the UIManager task-queue depth and
-- how far the earliest task is from due, plus the Input gesture-timer
-- queue. head_ms<=0 with a growing taskq while input starves == a task
-- chain is starving the poll; a quiet queue == the loss is below
-- UIManager (input layer), which changes the whole target. dbg-only, and
-- fully pcall-guarded: a probe bug must never break the job it watches.
local PROBE_EVERY_TICKS = 40
local function loop_probe(c)
    local ok, line = pcall(function()
        local tq = UIManager._task_queue or {}
        local head = tq[#tq] -- earliest task sits at the tail (descending queue)
        local now = UIManager:getTime()
        local head_ms = head and math.floor((head.time - now) / 1000) or -1
        local ntimers, timer_ms = 0, -1
        local ok_d, device = pcall(require, "device")
        local inp = ok_d and device and device.input
        if inp and inp.timer_callbacks and inp.timer_callbacks[1] then
            ntimers = #inp.timer_callbacks
            timer_ms = math.floor((inp.timer_callbacks[1].deadline - now) / 1000)
        end
        return string.format(
            "webdav_autosync: loop_probe name=%s ticks=%d taskq=%d head_ms=%d input_timers=%d timer_ms=%d",
            tostring(c.name), c.tick_count or 0, #tq, head_ms, ntimers, timer_ms)
    end)
    if ok then logger.dbg(line) end
end

--- Resume the job coroutine and route whatever it yields next.
--- Every entry into the coroutine goes through here so the state
--- machine has exactly one driver.
local function resume(co, ...)
    local c = current
    if not c or c.co ~= co then return end
    if coroutine.status(co) ~= "suspended" then return end
    local ok, kind, a = coroutine.resume(co, ...)
    if not ok then
        finish(c, kind) -- kind is the error message on failure
        return
    end
    if coroutine.status(co) == "dead" then
        finish(c)
        return
    end
    if kind == SOCKET then
        local interval = a or POLL_INTERVAL
        if c.pace_delay and c.pace_delay > interval then interval = c.pace_delay end
        local due = clock_now() + interval
        UIManager:scheduleIn(interval, function()
            if current ~= c then return end
            c.tick_count = (c.tick_count or 0) + 1
            if c.tick_count % PROBE_EVERY_TICKS == 0 then loop_probe(c) end
            local late = clock_now() - due
            if late > LATE_BACKOFF_THRESHOLD then
                -- Saturated main loop: skip this cycle entirely and
                -- double the cadence (bounded). The tap you were about
                -- to displace is the one the user is pressing right now.
                c.skipped_ticks = (c.skipped_ticks or 0) + 1
                if late > (c.max_late or 0) then c.max_late = late end
                local base = c.pace_delay or POLL_INTERVAL
                c.pace_delay = math.min(math.max(base * 2, late), LATE_BACKOFF_MAX)
                UIManager:scheduleIn(c.pace_delay, function()
                    if current == c then resume(co) end
                end)
                return
            end
            if c.pace_delay then
                -- Loop recovered (or is mildly busy): decay back to the
                -- fast cadence after two clean ticks.
                if late < LATE_BACKOFF_THRESHOLD / 3 then
                    c.pace_delay = nil
                else
                    c.pace_delay = POLL_INTERVAL
                end
            end
            resume(co)
        end)
    elseif kind == WAIT then
        -- parked on a UI callback / timer; nothing to schedule.
    else
        finish(c, "unknown bg yield token: " .. tostring(kind))
    end
end

finish = function(c, err)
    if not c or c.finished then return end
    c.finished = true
    if current == c then current = nil end
    if c.skipped_ticks and c.skipped_ticks > 0 then
        -- Field diagnostic: proof the job yielded the main loop to
        -- document loading / UI work, and how congested it was.
        logger.info(string.format(
            "webdav_autosync: bg job pacing name=%s skipped_ticks=%d max_late=%dms",
            tostring(c.name), c.skipped_ticks, math.floor((c.max_late or 0) * 1000)))
    end
    if on_job_end_fn then
        local ok_e, err_e = pcall(on_job_end_fn)
        if not ok_e then
            logger.warn("webdav_autosync: bg on_job_end failed: " .. tostring(err_e))
        end
    end
    if err then
        logger.warn("webdav_autosync: bg job failed name=" .. tostring(c.name)
            .. " err=" .. tostring(err))
        if c.manual then
            -- A crash mid-manual-sync must not be silent — the user
            -- tapped and deserves to know it died (and that the lock is
            -- gone, so they can retry).
            local ok_w, InfoMessage = pcall(require, "ui/widget/infomessage")
            if ok_w and InfoMessage then
                UIManager:show(InfoMessage:new{
                    text = _("WebDAV sync stopped with an error:") .. "\n" .. tostring(err),
                })
            end
        end
    end
    if c.on_finish then
        local ok_cb, cb_err = pcall(c.on_finish, err)
        if not ok_cb then
            logger.warn("webdav_autosync: bg on_finish failed: " .. tostring(cb_err))
        end
    end
end

--- Start a background job. Returns false when another job is still
--- live and the caller is not that job (caller must undo whatever it
--- pre-acquired). When called from inside the live job — the chained
--- handoff case — the start is deferred one tick, after the parent
--- coroutine retires, and true is returned (the handoff always lands
--- because refusal there would stall the chain permanently; a refusal
--- that late is logged as a warning instead).
function bg.spawn(name, fn, opts)
    opts = opts or {}
    if current then
        if current.co == coroutine.running() then
            UIManager:nextTick(function()
                if not bg.spawn(name, fn, opts) then
                    logger.warn("webdav_autosync: bg deferred spawn refused name=" .. tostring(name))
                    if opts.on_finish then pcall(opts.on_finish, "spawn refused") end
                end
            end)
            return true
        end
        logger.warn("webdav_autosync: bg spawn refused, job busy name=" .. tostring(name))
        return false
    end
    local co = coroutine.create(fn)
    current = {
        name = name,
        co = co,
        on_finish = opts.on_finish,
        manual = opts.manual == true,
    }
    logger.dbg("webdav_autosync: bg spawn name=" .. tostring(name))
    resume(co)
    return true
end

--- Wake a parked job (the other half of await/sleep). Safe to call
--- from a UI callback: if the job is gone or no longer suspended the
--- call is a no-op, so double-firing a dialog callback cannot crash
--- the pump.
function bg.wake(co, ...)
    if not current or current.co ~= co then return end
    resume(co, ...)
end

--- Park the job until the callback handed to `wrap` fires, and return
--- its (single) value. `wrap(cb)` must invoke cb(value) exactly when
--- the awaited event happens — dialog button, dismissal, NetworkMgr
--- radio-up callback. A callback that fires synchronously inside wrap
--- (e.g. WiFi already on) short-circuits without parking.
function bg.await(wrap)
    if not in_job() then
        error("bg.await called outside a bg job coroutine")
    end
    local co = coroutine.running()
    local fired, value = false, nil
    local function done(v)
        if fired then return end
        fired = true
        value = v
        if current and current.co == co then
            bg.wake(co, v)
        end
    end
    wrap(done)
    if not fired then
        coroutine.yield(WAIT)
    end
    return value
end

--- Sleep the job. Returns true when the sleep actually happened
--- (inside a job); false when called outside one, so callers can skip
--- retry logic that only makes sense with a live pump.
function bg.sleep(secs)
    if not in_job() then return false end
    local co = coroutine.running()
    local c = current
    UIManager:scheduleIn(secs, function()
        if current == c then bg.wake(co) end
    end)
    coroutine.yield(WAIT)
    return true
end

--- Yield "this socket would block in `mode` (\"r\"/\"w\")". Only ever
--- called from inside a job by the async transport (guard: bg.in_async).
function bg.wait_socket(mode, interval)
    if not in_job() then
        error("bg.wait_socket called outside a bg job coroutine")
    end
    -- mode ("r"/"w") travels for documentation and a possible future
    -- fd-precise pump; the current driver resumes on a plain timer.
    coroutine.yield(SOCKET, interval)
end

--- Test/diagnostic hook: the live job's name or nil.
function bg.job_name()
    return current and current.name or nil
end

return bg
