-- Offline harness pinning the async TLS handshake contract in webdav.lua.
-- Field regressions this guards (all three hit real devices):
--   * protocol = "all"  -> luasec >=1.x C create() rejects it ("invalid
--     protocol (all)") — v1.11.0, disabled async for whole days.
--   * no protocol at all -> context.create(cfg.protocol) is MANDATORY at
--     KOReader's pinned commit ("bad argument #1 to 'create'") — v1.11.1.
--   * wrap-before-connect was never exercised in the field; ssl.https
--     (the proven blocking path on the same device) connects first, then
--     wrap -> sni -> dohandshake -> checkhostname. This harness asserts
--     the exact ssl.https-mirroring contract against a fake ssl module:
--     cfg { mode="client", protocol="any", options={all,no_sslv2,
--     no_sslv3,no_tlsv1}, verify+cafile from get_system_ca } and the
--     call order. Also: missing sni/checkhostname methods must NOT kill
--     async (pcall-tolerated), a failed hostname check is a returned
--     error (not a throw), and verify falls back to "none" without a CA.
-- Run from repo root:  lua5.1 tests/test_tls_config.lua
package.path = (arg[0]:match("^(.*)/[^/]+$") or ".") .. "/../?.lua;" .. package.path

local seq = {}
local last_cfg = nil
local sent_bytes = ""
local ssl_enabled = true
local sys_ca = "/koreader/data/ca-bundle.crt"
local hostcheck_ok = true
local fake_methods = true   -- fake wrapped socket carries sni/checkhostname?
local fake_settimeout = true -- fake wrapped socket carries settimeout?

-- One canned PROPFIND exchange: status + CL header + empty headers tail.
local RESP = { "HTTP/1.1 207 Multi-Status", "content-length: 0", "" }
local resp_i

local function make_plain()
    local p = {}
    function p:settimeout() end
    function p:connect() seq[#seq + 1] = "connect"; return 1 end
    function p:close() seq[#seq + 1] = "close" end
    return p
end

local function make_wrapped()
    local w = {}
    -- LuaSec keeps its own timeout on the WRAPPED socket: without
    -- settimeout(0) after wrap, dohandshake/receive/send block inside
    -- LuaSec's poll() and NEVER return want* — the async coroutine
    -- would never yield and the UI would freeze for every round-trip
    -- (the field freeze of every round until the 12/05 round-4 log
    -- caught it: <40 pump ticks across a 14 s TLS walk). So the call,
    -- its argument, and its position (right after wrap, before the
    -- handshake) are all pinned here.
    if fake_settimeout then
        function w:settimeout(t) seq[#seq + 1] = "settimeout:" .. tostring(t) end
    end
    function w:dohandshake() seq[#seq + 1] = "handshake"; return 1 end
    function w:send(d) seq[#seq + 1] = "send"; sent_bytes = sent_bytes .. d; return #d end
    function w:receive()
        resp_i = resp_i + 1
        return RESP[resp_i]
    end
    function w:close() seq[#seq + 1] = "close" end
    if fake_methods then
        function w:sni(h) seq[#seq + 1] = "sni:" .. h end
        function w:checkhostname(h)
            seq[#seq + 1] = "hostcheck:" .. h
            return hostcheck_ok
        end
    end
    return w
end

package.loaded["ltn12"] = {
    -- REAL ltn12 convention (validated against the v1.11.2 field crash):
    -- a source IS the chunk producer; each call returns the next chunk,
    -- nil at EOF. (An earlier stub wrongly made source() RETURN a filter
    -- and masked a production bug: "attempt to call local 'read'" on
    -- every PROPFIND, disabled async on-device 12/05 09:19.)
    source = { string = function(s)
        local pending = true
        return function()
            if pending then pending = false return s end
            return nil
        end
    end },
    sink = { table = function(t)
        return function(chunk) if chunk then table.insert(t, chunk) end return 1 end
    end },
}
package.loaded["socket.http"] = { request = function() error("blocking path used") end }
local plain
package.loaded["socket"] = {
    tcp = function() plain = make_plain(); return plain end,
    gettime = function() return 0 end,
}
package.loaded["logger"] = { dbg = function() end, info = function() end, warn = function() end, error = function() end }
package.loaded["util"] = { makePath = function() return true end, partialMD5 = function() return "x" end }
package.loaded["gettext"] = setmetatable({}, { __call = function(_, s) return s end })
package.loaded["ui/uimanager"] = {
    show = function() end, close = function() end,
    nextTick = function(_, f) f() end, scheduleIn = function() end,
}
package.loaded["ssl"] = {
    get_system_ca = function() return sys_ca end,
    wrap = function(_, cfg)
        seq[#seq + 1] = "wrap"
        last_cfg = cfg
        return make_wrapped()
    end,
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

local function do_propfind()
    seq, last_cfg, resp_i, sent_bytes = {}, nil, 0, ""
    local out
    bg.spawn("tls", function()
        out = { webdav.list_one("https://dav.example.net/dav/x", "u", "p") }
    end)
    return out
end

-- Scenario 1: happy path with a CA bundle present.
local out = do_propfind()
check("happy: request completed via async (207)", out and out[1] ~= nil,
    out and (tostring(out[1]) .. " / " .. tostring(out[2]) .. " / " .. tostring(out[3])))
check("body: PROPFIND XML actually sent on the wire (ltn12 producer contract)",
    sent_bytes:find("<%?xml", 1) ~= nil and sent_bytes:find("\r\n\r\n", 1, true) ~= nil
    and sent_bytes:find("propfind", 1, true) ~= nil,
    string.format("%d bytes: %q", #sent_bytes, sent_bytes:sub(1, 120)))
check("order: connect BEFORE wrap (ssl.https sequence)",
    (function()
        local ci, wi = nil, nil
        for i, e in ipairs(seq) do
            if e == "connect" and not ci then ci = i end
            if e == "wrap" then wi = i end
        end
        return ci ~= nil and wi ~= nil and ci < wi
    end)(), table.concat(seq, " > "))
check("wrapped socket: settimeout(0) called right after wrap, before handshake", (function()
    local wi, si, hi = nil, nil, nil
    for i, e in ipairs(seq) do
        if e == "wrap" then wi = i end
        if e == "settimeout:0" and not si then si = i end
        if e == "handshake" and not hi then hi = i end
    end
    return wi ~= nil and si ~= nil and hi ~= nil and wi < si and si < hi
end)(), table.concat(seq, " > "))
check("order: wrap -> sni -> handshake -> hostname check", (function()
    local s = table.concat(seq, " ")
    local a = s:find("wrap", 1, true)
    local b = s:find("sni:dav.example.net", 1, true)
    local c = s:find("handshake", 1, true)
    local d = s:find("hostcheck:dav.example.net", 1, true)
    return a and b and c and d and a < b and b < c and c < d
end)(), table.concat(seq, " > "))
check("cfg: mode=client, protocol='any' (mandatory string, ssl.https's value)",
    last_cfg and last_cfg.mode == "client" and last_cfg.protocol == "any",
    last_cfg and tostring(last_cfg.protocol))
local opts = last_cfg and last_cfg.options or {}
local optset = {}
for _, o in ipairs(opts) do optset[o] = true end
check("cfg: options list mirrors ssl.https exactly",
    #opts == 4 and optset.all and optset.no_sslv2 and optset.no_sslv3 and optset.no_tlsv1,
    table.concat(opts, ","))
check("cfg: verify=peer against get_system_ca()'s bundle (KOReader patch policy)",
    last_cfg and last_cfg.verify == "peer"
    and last_cfg.cafile == "/koreader/data/ca-bundle.crt",
    last_cfg and tostring(last_cfg.verify) .. "/" .. tostring(last_cfg.cafile))

-- Scenario 2: no CA store found -> verify "none" (the patched https.lua
-- fallback), NOT an omission that would inherit whatever C defaults exist.
sys_ca = nil
out = do_propfind()
check("no CA: verify='none', no cafile",
    out and out[1] ~= nil and last_cfg and last_cfg.verify == "none"
    and last_cfg.cafile == nil,
    last_cfg and tostring(last_cfg.verify) .. "/" .. tostring(last_cfg.cafile))
sys_ca = "/koreader/data/ca-bundle.crt"

-- Scenario 3: hostname mismatch is a RETURNED error (real outcome), never
-- a throw — a throw would feed the streak counter and could kill async.
hostcheck_ok = false
out = do_propfind()
check("hostcheck false: request fails with hostname error, async survives",
    out and out[1] == nil and out[2] ~= nil
    and tostring(out[2]):find("hostname", 1, true) ~= nil,
    out and tostring(out[2]))
hostcheck_ok = true

-- Scenario 4: a build without sni/checkhostname methods must still work
-- (pcall-tolerated), not lose backgrounding over a missing fork method.
fake_methods = false
out = do_propfind()
check("missing sni/checkhostname tolerated (request still succeeds)",
    out and out[1] ~= nil,
    out and tostring(out[1]))

os.exit(failures == 0 and 0 or 1)
