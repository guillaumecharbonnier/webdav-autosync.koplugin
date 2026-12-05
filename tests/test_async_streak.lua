-- Offline harness for the async-throw tolerance policy in webdav.do_request:
-- a STRUCTURAL async failure (thrown, e.g. an ssl.wrap config rejection on an
-- unexpected LuaSec build) must NOT pin the blocking transport for the whole
-- process on the first occurrence — that field bug silently reintroduced the
-- full reader freeze for days (one LuaSec "invalid protocol (all)" throw at
-- first use disabled async forever). Policy: every throw reruns THAT request
-- blocking; only ASYNC_THROW_LIMIT(=3) CONSECUTIVE throws mark the engine
-- broken. After that, requests stop attempting async entirely (no new warn
-- lines) and go straight blocking.
-- Runs the REAL webdav + bg engine against stubbed sockets: the fake socket
-- makes every async attempt throw, the fake socket.http counts blocking
-- fallbacks. Run from repo root:  lua5.1 tests/test_async_streak.lua
package.path = (arg[0]:match("^(.*)/[^/]+$") or ".") .. "/../?.lua;" .. package.path

local blocking_calls = {}
local warns = {}

package.loaded["ltn12"] = {
    source = { string = function(s)
        local done = false
        return function() if done then return nil end done = true; return s end
    end },
    sink = { table = function(t)
        return function(chunk) if chunk then table.insert(t, chunk) end return 1 end
    end },
}
package.loaded["socket.http"] = {
    request = function(req)
        table.insert(blocking_calls, req.url or "?")
        return 1, 500, {}, "stub"
    end,
}
-- Plain socket module present (so async is ATTEMPTED) but tcp() always
-- fails -> do_request_async throws structurally before touching the wire.
package.loaded["socket"] = { tcp = function() return nil end, gettime = function() return 0 end }
package.loaded["logger"] = {
    dbg = function() end, info = function() end, error = function() end,
    warn = function(m) table.insert(warns, m) end,
}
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

local function count_streak_warns()
    local n = 0
    for _, w in ipairs(warns) do if w:find("async transport failed", 1, true) then n = n + 1 end end
    return n
end

-- Outside a job: async is never attempted, so no throws at all.
webdav.list_one("https://x.example/dav/", "u", "p")
check("outside job: no async attempt", #warns == 0 and #blocking_calls == 1,
    string.format("warns=%d blocking=%d", #warns, #blocking_calls))

-- Inside one job: 5 requests, every async attempt throws.
bg.spawn("streak", function()
    for _ = 1, 5 do
        webdav.list_one("https://x.example/dav/", "u", "p")
    end
end)
check("throws 1-2 are recoverable (attempted again next request)",
    warns[1] and warns[1]:find("streak=1/3", 1, true) ~= nil
    and warns[2] and warns[2]:find("streak=2/3", 1, true) ~= nil,
    table.concat(warns, " | "))
check("third consecutive throw disables the engine",
    warns[3] and warns[3]:find("streak=3/3", 1, true) ~= nil
    and warns[4] and warns[4]:find("disabled for this process", 1, true) ~= nil,
    table.concat(warns, " | "))
check("every request still reached the user via the blocking path",
    #blocking_calls == 6, tostring(#blocking_calls)) -- 5 in-job + 1 pre-job
check("engine stays disabled for the process (later jobs too)", (function()
    bg.spawn("after", function()
        webdav.list_one("https://x.example/dav/", "u", "p")
    end)
    -- requests 4, 5 and the later job never touch async again: still only
    -- the 3 streak warns + 1 disable note, every request went blocking.
    return count_streak_warns() == 3 and #warns == 4 and #blocking_calls == 7
end)(), string.format("warns=%d blocking=%d", #warns, #blocking_calls))

os.exit(failures == 0 and 0 or 1)
