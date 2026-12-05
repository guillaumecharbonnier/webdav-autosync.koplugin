-- Offline harness for the keep-alive pool in webdav.lua's async transport.
-- A full sync fires hundreds of sequential requests at ONE host; without
-- pooling each costs a fresh TLS handshake. Contract under test:
--   * same job, same host -> the idle connection is REUSED (one handshake;
--     the second request begins directly with its send);
--   * reuse is BLIND — nothing may read from the socket before the request
--     is sent. KOReader's luasec receive(n) waits for a FULL byte, so a
--     pre-send "liveness peek" blocked ~75 s per pooled request in the
--     field (1.12.0 stall); the `peeks == 0` assertions pin that fix;
--   * a reused connection that dies before any status byte (RST on the
--     first write, or nothing readable) returns the STALE sentinel and the
--     request is transparently replayed ONCE on a fresh connection;
--   * an idle connection older than POOL_MAX_IDLE (50 s) is dropped
--     instead of reused (nginx-family keepalive_timeout is ~60-75 s);
--   * a response saying "Connection: close" must NOT be parked;
--   * the pool never outlives the job (bg.on_job_end): the idle socket is
--     closed at job end and the next job reconnects (between jobs the
--     radio can die without any FIN).
-- Responses carry content-length: 0 so no body reads occur; a numeric-arg
-- receive() can therefore ONLY be a peek — the fake counts those.
-- Run from repo root:  lua5.1 tests/test_keepalive.lua
package.path = (arg[0]:match("^(.*)/[^/]+?$") or ".") .. "/../?.lua;" .. package.path

local conns, plan_i, PLAN
local function reset_scenario()
    conns, plan_i = {}, 0
end

local function new_conn(spec)
    local c = { sends = 0, peeks = 0, closed = false, connects = 0,
                lines = {}, qi = 0,
                fail_send_after = spec.fail_send_after }
    for _ = 1, (spec.groups or 8) do
        table.insert(c.lines, "HTTP/1.1 207 Multi-Status")
        table.insert(c.lines, spec.hdr or "content-length: 0")
        if spec.hdr2 then table.insert(c.lines, spec.hdr2) end
        table.insert(c.lines, "")
    end
    function c:settimeout() end
    function c:connect(h, p) c.connects = c.connects + 1; return 1 end
    function c:dohandshake() return 1 end
    function c:sni() end
    function c:checkhostname() return true end
    function c:send(d, i)
        i = i or 1
        c.sends = c.sends + 1
        if c.fail_send_after and c.sends > c.fail_send_after then
            return nil, "closed"
        end
        return #d - i + 1   -- socket contract: bytes actually sent from i
    end
    function c:receive(n, prefix)
        if type(n) == "number" and prefix == nil then
            c.peeks = c.peeks + 1
            return nil, "timeout"          -- healthy idle keep-alive socket
        end
        c.qi = c.qi + 1
        local l = c.lines[c.qi]
        if l == nil then return nil, "closed" end
        return l
    end
    function c:close() c.closed = true end
    return c
end

-- Plain (pre-wrap) socket role: no bookkeeping — PLAN/conns index TLS
-- conns only.
local function new_plain()
    local p = {}
    function p:settimeout() end
    function p:connect() return 1 end
    function p:getfd() return 3 end
    function p:setfd() end
    function p:close() end
    return p
end

-- Controllable clock: POOL_MAX_IDLE ageing must be testable.
local clock = 0

package.loaded["ltn12"] = {
    source = { string = function(s)
        local pending = true
        return function() if pending then pending = false return s end end
    end },
    sink = { table = function(t)
        return function(chunk) if chunk then table.insert(t, chunk) end return 1 end
    end },
}
package.loaded["socket.http"] = { request = function() error("blocking path used") end }
package.loaded["socket"] = {
    tcp = new_plain,
    gettime = function() return clock end,
}
package.loaded["ssl"] = {
    get_system_ca = function() return nil end,
    wrap = function()
        plan_i = plan_i + 1
        local c = new_conn(PLAN and PLAN[plan_i] or {})
        conns[plan_i] = c
        return c
    end,
}
package.loaded["logger"] = { dbg = function() end, info = function() end, warn = function() end, error = function() end }
package.loaded["util"] = { makePath = function() return true end, partialMD5 = function() return "x" end }
package.loaded["gettext"] = setmetatable({}, { __call = function(_, s) return s end })
package.loaded["ui/uimanager"] = {
    show = function() end, close = function() end,
    nextTick = function(_, f) f() end, scheduleIn = function() end,
}

local webdav = require("webdav")
local bg = require("bg")

local failures = 0
local function check(name, cond, extra)
    if cond then print("PASS  " .. name)
    else
        failures = failures + 1
        print("FAIL  " .. name .. (extra and ("  [" .. extra .. "]") or ""))
    end
end

local U1, U2 = "https://ka.example.org/dav/a", "https://ka.example.org/dav/b"
local r1, r2

-- Scenario A: two requests in ONE job -> one handshake, blind reuse.
reset_scenario(); PLAN = nil; clock = 0
bg.spawn("kaA", function()
    r1 = { webdav.list_one(U1, "u", "p") }
    r2 = { webdav.list_one(U2, "u", "p") }
end)
check("reuse: two requests cost exactly one TLS handshake",
    #conns == 1, string.format("conns=%d", #conns))
check("reuse: nothing was read from the idle socket before the second send (no peek)",
    conns[1].peeks == 0 and conns[1].connects == 0,
    string.format("peeks=%d connects=%d", conns[1].peeks, conns[1].connects))
check("reuse: both requests answered 207 (2 heads + 2 bodies sent)",
    r1[1] ~= nil and r2[1] ~= nil and conns[1].sends == 4,
    string.format("sends=%d", conns[1].sends))

-- Scenario B: reused socket RSTs on the first write -> transparent replay.
reset_scenario(); clock = 0
PLAN = { [1] = { fail_send_after = 2 } } -- both sends of req 1 succeed, req 2's head fails
bg.spawn("kaB", function()
    r1 = { webdav.list_one(U1, "u", "p") }
    r2 = { webdav.list_one(U2, "u", "p") }
end)
check("stale-write: dead pooled socket replaced by a second handshake",
    #conns == 2, string.format("conns=%d", #conns))
check("stale-write: the dead connection was closed, not parked again",
    conns[1] and conns[1].closed == true)
check("stale-write: replay on the fresh connection succeeded (user never sees it)",
    r2[1] ~= nil, tostring(r2[2] or r2[1]))

-- Scenario C: reused socket yields no status byte at all -> replay.
reset_scenario(); clock = 0
PLAN = { [1] = { groups = 1 } } -- conn 1 can answer exactly ONE response
bg.spawn("kaC", function()
    r1 = { webdav.list_one(U1, "u", "p") }
    r2 = { webdav.list_one(U2, "u", "p") }
end)
check("stale-read: silence after a blind reuse replays once on a fresh connection",
    #conns == 2 and r2[1] ~= nil and conns[1].closed == true,
    string.format("conns=%s", tostring(#conns)))

-- Scenario D: server says Connection: close -> must not be pooled.
reset_scenario(); clock = 0
PLAN = { [1] = { hdr2 = "connection: close" } }
bg.spawn("kaD", function()
    r1 = { webdav.list_one(U1, "u", "p") }
    r2 = { webdav.list_one(U2, "u", "p") }
end)
check("close-hdr: response with Connection: close was not parked",
    #conns == 2 and conns[1].closed == true and r2[1] ~= nil,
    string.format("conns=%d closed=%s", #conns, tostring(conns[1].closed)))

-- Scenario E: parked longer than POOL_MAX_IDLE -> dropped, fresh connect.
reset_scenario(); clock = 0
bg.spawn("kaE", function()
    r1 = { webdav.list_one(U1, "u", "p") }
    clock = clock + 51 -- > POOL_MAX_IDLE (50), typical edge keepalive_timeout zone
    r2 = { webdav.list_one(U2, "u", "p") }
end)
check("max-idle: a too-old parked socket is closed, request runs on a new one",
    #conns == 2 and conns[1].closed == true and conns[1].sends == 2
    and r2[1] ~= nil,
    string.format("conns=%d sends=%d closed=%s",
        #conns, conns[1].sends, tostring(conns[1].closed)))

-- Scenario F: pool lifetime == the job. Idle socket closed at job end.
reset_scenario(); clock = 0
bg.spawn("kaF1", function() r1 = { webdav.list_one(U1, "u", "p") } end)
check("job end: parked socket closed when the job finished",
    #conns == 1 and conns[1].closed == true,
    string.format("conns=%d closed=%s", #conns, tostring(conns[1].closed)))
bg.spawn("kaF2", function() r2 = { webdav.list_one(U1, "u", "p") } end)
check("next job: reconnects instead of resurrecting the old socket",
    #conns == 2 and r2[1] ~= nil, string.format("conns=%d", #conns))

os.exit(failures == 0 and 0 or 1)
