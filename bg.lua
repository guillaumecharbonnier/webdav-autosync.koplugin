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
        UIManager:scheduleIn(interval, function()
            if current == c then resume(co) end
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
