-- Offline harness for the PUT body pump in webdav.lua's async transport.
-- Field bug this pins: uploading a file KOReader keeps appending to
-- (crash.log — including the sync's own log lines) sent MORE bytes than
-- the declared Content-Length. The server consumed CL bytes as the body
-- and parsed the surplus as the NEXT request: the post-PUT Depth:0
-- PROPFIND 400'd on the poisoned connection (166-byte error page,
-- Connection: close), the cache row landed without remote fingerprints,
-- and remote_changed's conservative rule conflicted that file on every
-- single sync no matter which resolution the user picked (12/07 field
-- report: permanent "Conflict on <log file>" dialog).
-- Contract under test:
--   * a PUT whose file GROWS mid-upload puts exactly Content-Length bytes
--     of body on the wire — the connection stays framed for the next
--     request on it;
--   * a PUT whose file SHRINKS mid-read (log rotation) fails fast with a
--     "body truncated" error (classified transient: the retry re-opens
--     the file and succeeds) and does not park the connection;
--   * a STALE replay of a PUT resends the FULL body (reset_source
--     rebuilds the exhausted file source — without it the replay PUTs an
--     empty file over the server's copy).
-- Run from repo root:  lua5.1 tests/test_upload_body.lua
package.path = (arg[0]:match("^(.*)/[^/]+?$") or ".") .. "/../?.lua;" .. package.path

local conns, plan_i, PLAN
local function reset_scenario()
    conns, plan_i = {}, 0
end

local function new_conn(spec)
    local c = { sends = 0, closed = false, connects = 0,
                lines = {}, qi = 0, tx = "" }
    for _ = 1, (spec.groups or 4) do
        table.insert(c.lines, "HTTP/1.1 204 No Content")
        table.insert(c.lines, "content-length: 0")
        table.insert(c.lines, "")
    end
    c.on_send = spec.on_send
    function c:settimeout() end
    function c:connect() c.connects = c.connects + 1; return 1 end
    function c:dohandshake() return 1 end
    function c:sni() end
    function c:checkhostname() return true end
    function c:send(d, i)
        i = i or 1
        c.sends = c.sends + 1
        c.tx = c.tx .. d:sub(i)
        if c.on_send then c.on_send(c) end
        return #d - i + 1
    end
    function c:receive(n, prefix)
        if type(n) == "number" and prefix == nil then return nil, "timeout" end
        c.qi = c.qi + 1
        local l = c.lines[c.qi]
        if l == nil then return nil, "closed" end
        return l
    end
    function c:close() c.closed = true end
    return c
end

local function new_plain()
    local p = {}
    function p:settimeout() end
    function p:connect() return 1 end
    function p:getfd() return 3 end
    function p:setfd() end
    function p:close() end
    return p
end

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
package.loaded["socket"] = { tcp = new_plain, gettime = function() return 0 end }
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

local U = "https://body.example.org/dav/live.log"

-- Split a captured tx into request head and body-on-the-wire.
local function parse_body(tx)
    local head_end = tx:find("\r\n\r\n", 1, true)
    if not head_end then return nil, nil end
    return tx:sub(1, head_end - 1), tx:sub(head_end + 4)
end

local function write_file(path, size, ch)
    local w = io.open(path, "wb")
    w:write(string.rep(ch or "A", size))
    w:close()
end

local path = os.tmpname()

-- Scenario A: the file GROWS while the PUT is in flight (KOReader appends
-- to the very log being uploaded). The wire body must stop at exactly the
-- declared Content-Length.
reset_scenario(); PLAN = { [1] = { groups = 8, on_send = function(c)
    -- every body send appends more bytes to the live file underneath
    if c.sends >= 2 then
        local w = io.open(path, "ab"); w:write("appended line\n"); w:close()
    end
end } }
local CL0 = 30000
write_file(path, CL0)
local okA, etagA
bg.spawn("bodyA", function()
    okA, etagA = webdav.upload_file(U, path, "u", "p")
end)
local headA, bodyA = parse_body(conns[1].tx)
bodyA = bodyA or ""
local fsize = io.open(path); local grown = fsize:seek("end"); fsize:close()
check("growing file: upload reports success", okA == true, tostring(etagA))
check("growing file: file really grew during the PUT", grown > CL0,
    string.format("grown=%d CL=%d", grown, CL0))
check("growing file: head announces the open-time size",
    headA and headA:find("Content-Length: " .. CL0, 1, true) ~= nil,
    headA and headA:match("^[^\r]*") or "no head")
check("growing file: EXACTLY Content-Length bytes hit the wire (no surplus poisoning the next request)",
    #bodyA == CL0, string.format("body=%d CL=%d", #bodyA, CL0))
check("growing file: body is the first CL bytes of the file",
    bodyA == string.rep("A", CL0))

-- Scenario B: the file is TRUNCATED mid-read (log rotation). The request
-- must fail fast, transiently, and the connection must not be parked.
-- Same-inode truncation needs truncate(1); the open handle would keep
-- seeing the removed inode after an os.remove.
reset_scenario(); PLAN = { [1] = { groups = 4, on_send = function(c)
    if c.sends == 2 then
        -- cut the file right after the first 8 KiB chunk is on the wire:
        -- the next read hits EOF with only 8192 of the declared 16384 sent
        -- (os.tmpname() yields a /tmp/tmp.XXXX path: shell-safe by construction).
        os.execute(string.format("truncate -s 4096 %s", path))
    end
end } }
write_file(path, 16384)
local okB, errB
bg.spawn("bodyB", function()
    okB, errB = webdav.upload_file(U, path, "u", "p")
end)
check("shrinking file: upload fails instead of sending a short body",
    okB == nil and errB ~= nil and tostring(errB):lower():find("truncat") ~= nil,
    tostring(errB))
check("shrinking file: truncation is classified transient (retry re-opens the file)",
    errB ~= nil and webdav.is_transient(errB) == true, tostring(errB))
check("shrinking file: the half-sent connection was closed, not parked",
    conns[1] and conns[1].closed == true)

-- Scenario C: a PUT issued on a REUSED connection whose server end is dead
-- (no status byte back) replays once on a fresh connection — and the
-- replay must carry the FULL body, not the exhausted source's zero bytes.
reset_scenario(); PLAN = {
    [1] = { groups = 1 }, -- answers the first (GET-like) request, then goes mute
    [2] = { groups = 1 },
}
write_file(path, 5000, "B")
local rC1, okC, errC
bg.spawn("bodyC", function()
    rC1 = { webdav.list_one(U, "u", "p") } -- parks conn 1
    okC, errC = webdav.upload_file(U, path, "u", "p") -- reused conn 1 dies
end)
local headC, bodyC = parse_body(conns[2] and conns[2].tx or "")
bodyC = bodyC or ""
check("stale-replay: dead pooled connection replaced by a second handshake",
    #conns == 2 and rC1[1] ~= nil and okC == true,
    string.format("conns=%d ok=%s err=%s", #conns, tostring(okC), tostring(errC)))
check("stale-replay: replayed PUT carries the FULL body (source was re-seeked)",
    headC and headC:find("^PUT") ~= nil and #bodyC == 5000
    and bodyC == string.rep("B", 5000),
    string.format("body=%s", tostring(#bodyC)))

os.remove(path)
os.exit(failures == 0 and 0 or 1)
