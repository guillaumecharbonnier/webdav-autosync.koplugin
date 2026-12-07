--[[--
WebDAV client for KOReader plugin.
Uses PROPFIND to list files and GET to download.
Matches KOReader's apps/cloudstorage/webdavapi.lua: socket.http, user/password in request table.
--]]--

local ltn12 = require("ltn12")
local http = require("socket.http")
local logger = require("logger")
local util = require("util")
-- Use KOReader's socketutil for timeouts (same as WebDavApi)
local socketutil
local ok_su = pcall(function() socketutil = require("socketutil") end)
if not ok_su or not socketutil then socketutil = false end

--- URL encode a string (encode spaces and special characters)
local function url_encode(str)
    if not str then return "" end
    str = str:gsub("([^%w%-%.%_%~%/:])", function(c)
        return string.format("%%%02X", string.byte(c))
    end)
    return str
end

local function normalize_url(url)
    if not url or type(url) ~= "string" then return "" end
    url = url:gsub("^%s+", ""):gsub("%s+$", ""):gsub("/*$", "")
    if url == "" then return "" end
    if not url:match("^https?://") then
        url = "https://" .. url
    end
    return url
end

--- Return true if URL has a non-empty host (e.g. https://host/path -> true).
local function url_has_host(url)
    local u = normalize_url(url)
    if u == "" then return false end
    local host = u:match("^https?://([^/%s]+)")
    return host and host ~= ""
end

--- PROPFIND body. Mirrors KOReader's apps/cloudstorage/webdavapi.lua at
--- v2026.03 (prefixed namespace, explicit <prop> list rather than <allprop/>),
--- extended with getetag and getlastmodified because two-way sync needs them
--- for change detection. Some strict WebDAV servers (e.g. certain ownCloud
--- builds and some hosted providers) return 400 Bad Request on <allprop/>,
--- so the explicit list isn't optional.
local PROPFIND_BODY = '<?xml version="1.0"?>' ..
    '<a:propfind xmlns:a="DAV:">' ..
        '<a:prop>' ..
            '<a:resourcetype/>' ..
            '<a:getcontentlength/>' ..
            '<a:getetag/>' ..
            '<a:getlastmodified/>' ..
        '</a:prop>' ..
    '</a:propfind>'

local MONTHS = {
    Jan=1, Feb=2, Mar=3, Apr=4, May=5, Jun=6,
    Jul=7, Aug=8, Sep=9, Oct=10, Nov=11, Dec=12,
}

--- Local-vs-UTC offset in seconds (positive west of GMT, e.g. +18000 in EST).
--- Computed once at module load. KOReader's process is short-lived enough
--- that DST transitions mid-process aren't a real concern.
local function compute_tz_offset()
    local now = os.time()
    -- os.date("!*t", now) returns a table with UTC wall-clock components; passing
    -- it to os.time interprets those components AS LOCAL TIME, so the result is
    -- shifted from `now` by exactly the local TZ offset.
    local utc_table = os.date("!*t", now)
    if type(utc_table) ~= "table" then return 0 end
    utc_table.isdst = false
    local local_interpretation = os.time(utc_table)
    if type(local_interpretation) ~= "number" then return 0 end
    return math.floor(os.difftime(local_interpretation, now))
end
local TZ_OFFSET = compute_tz_offset()

--- Parse RFC 1123 HTTP-date ("Wed, 31 Oct 2025 12:34:56 GMT") to UTC epoch
--- seconds. The header is always GMT, but os.time interprets its argument as
--- local time, so we subtract the local TZ offset to recover the true UTC
--- epoch. Pre-v1.7.1 the result was a local-time epoch — stable enough for
--- comparison at one device's fixed TZ, but a TZ change (travel) would shift
--- every previously-cached remote_mtime by the delta and trigger a mass
--- re-download on the next sync.
local function parse_http_date(s)
    if not s or type(s) ~= "string" then return nil end
    local day, mon, year, hour, minute, sec = s:match("(%d+)%s+(%a+)%s+(%d+)%s+(%d+):(%d+):(%d+)")
    if not day then return nil end
    local m = MONTHS[mon]
    if not m then return nil end
    local ok, t = pcall(os.time, {
        year = tonumber(year), month = m, day = tonumber(day),
        hour = tonumber(hour), min = tonumber(minute), sec = tonumber(sec),
        isdst = false,
    })
    if ok and type(t) == "number" then return t - TZ_OFFSET end
    return nil
end

--- Unescape XML entities in element text. Some servers percent-encode
--- everything in a href EXCEPT the bare `&`: a file named `A & B.pdf`
--- comes back as `<D:href>.../A%20&amp;%20B.pdf</D:href>` — the ampersand
--- is XML-escaped rather than written as `%26`. Without this pass the
--- parsed filename keeps the literal `&amp;`, which matches nothing on
--- the server: the download 404s on every sync (real device case: one
--- permanent failed=1 per books sync for a title containing "&"), and the
--- entry never matches its local counterpart. Entities are expanded
--- BEFORE percent-decoding so a filename containing a literal `%xx`
--- sequence (server-encoded as `%25xx`) can't fake an escape.
local XML_ENTS = { amp = "&", lt = "<", gt = ">", quot = '"', apos = "'" }
local function xml_unescape(s)
    return (s:gsub("&(#?%w+);", function(ent)
        if ent:sub(1, 1) ~= "#" then
            return XML_ENTS[ent:lower()] -- nil => unknown entity, kept verbatim
        end
        local num = ent:sub(2)
        local n
        if num:sub(1, 1):lower() == "x" then n = tonumber(num:sub(2), 16)
        else n = tonumber(num, 10) end
        if n and n >= 1 and n <= 255 then return string.char(n) end
        -- nil => leave the original text untouched
    end))
end

--- Parse PROPFIND XML response into list of { href, href_raw, is_collection,
--- path, etag, mtime }. Accept any namespace prefix like WebDavApi
--- (<*:response>, <*:href>, etc.).
---
--- `href_raw` is the wire-format href XML-unescapeDED (percent-encoding
--- intact — see xml_unescape); `href` and `path` are the percent-DECODED
--- forms used for filename matching and local-path comparisons. Any code
--- that issues a follow-up HTTP request (e.g. PROPFIND on a child
--- collection during recursion) MUST use `href_raw`, since handing a
--- decoded URL with literal spaces or other reserved chars to
--- socket.http produces a malformed request line that strict servers
--- (some hosted providers, for instance) reject with 400 Bad Request.
local function parse_propfind_response(body)
    local list = {}
    for block in (body or ""):gmatch("<[^:]*:response[^>]*>.-</[^:]*:response>") do
        local href_wire = block:match("<[^:]*:href[^>]*>([^<]+)</[^:]*:href>")
        if href_wire then
            local href_raw = xml_unescape(href_wire)
            local href = href_raw:gsub("%%(%x%x)", function(x) return string.char(tonumber(x, 16)) end)
            local is_collection = not not block:match("<[^:]*:collection[^/]*/>")
            -- Normalize: remove server base and leading slashes for path
            local path = href
            if path:match("^https?://") then
                path = path:gsub("^https?://[^/]+", "")
            end
            path = path:gsub("^/+", ""):gsub("/+$", "")
            if path == "" then path = "/" end
            local etag = block:match("<[^:]*:getetag[^>]*>([^<]+)</[^:]*:getetag>")
            if etag then
                etag = etag:gsub('^%s*"', ''):gsub('"%s*$', '')
            end
            local lastmod = block:match("<[^:]*:getlastmodified[^>]*>([^<]+)</[^:]*:getlastmodified>")
            local mtime = parse_http_date(lastmod)
            table.insert(list, {
                href = href,
                href_raw = href_raw,
                is_collection = is_collection,
                path = path,
                etag = etag,
                mtime = mtime,
            })
        end
    end
    return list
end

-- ---------- background (non-blocking) transport ----------
--
-- Inside a bg.lua job coroutine, do_request routes through the machinery
-- below instead of blocking LuaSocket. The reader keeps painting and
-- turning pages while bytes flow: every would-block point yields the
-- sync coroutine to the bg pump and returns control to UIManager. The
-- wire contract (the code/headers/status triple, transport failures as
-- a string code) is identical to the blocking path, so every caller
-- above do_request is transport-agnostic.
--
-- bg is loaded defensively: offline test harnesses stub out just enough
-- of KOReader to load webdav.lua, and a bg that fails to require simply
-- pins us to the blocking path forever.
local ok_bg, bg = pcall(require, "bg")
if not ok_bg then bg = nil end
-- Plain socket module (socket.http alone doesn't expose .tcp/.gettime).
-- Same defensive pcall: without it the async path can't run and
-- async_enabled stays false.
local ok_sk, socket = pcall(require, "socket")
if not ok_sk then socket = nil end

local function async_enabled()
    return socket ~= nil and bg ~= nil and type(bg.in_async) == "function" and bg.in_async() == true
end

--- base64 for the Basic auth header (LuaSocket's own http path uses
--- mime.b64; we keep a tiny local copy so the async path needs no mime).
local B64_CH = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
local function b64(s)
    local out = {}
    for i = 1, #s, 3 do
        local b1, b2, b3 = s:byte(i, i + 2)
        local v = b1 * 65536 + (b2 or 0) * 256 + (b3 or 0)
        local chars = {}
        for e = 3, 0, -1 do
            local d = math.floor(v / 64 ^ e) % 64 + 1
            table.insert(chars, B64_CH:sub(d, d))
        end
        -- 1 leftover byte -> 2 chars + "==", 2 -> 3 chars + "=", 3 -> 4 chars
        local keep = 2 + (b2 and 1 or 0) + (b3 and 1 or 0)
        table.insert(out, table.concat(chars, "", 1, keep) .. string.rep("=", 4 - keep))
    end
    return table.concat(out)
end

local ASYNC_BLOCK_TIMEOUT = 30      -- s of total silence before giving up
local ASYNC_CHUNK = 64 * 1024       -- read granularity; bounds the prefix buffer

-- ---- keep-alive (async transport only) -------------------------------------
-- One idle-connection cache. A full-library sync fires hundreds of
-- requests at ONE host and every fresh TLS handshake to the far edge
-- costs real wall-clock; ssl.https's per-request "Connection: close"
-- was pure waste. Rules:
--   * a connection is parked only after a FULLY framed response (CL or
--     chunked consumed to the end, or bodiless 204/304), no server
--     "Connection: close", and only when the sink took every byte;
--   * reuse is BLIND — never probed with a read first. KOReader's
--     luasec receive(n) WAITS FOR A FULL BYTE: a pre-send receive(1)
--     "liveness peek" on an idle socket blocked ~75 s until the edge's
--     keepalive FIN arrived, stalling EVERY pooled request for over a
--     minute in the field (1.12.0 crash.log: request gaps of exactly
--     75 s, 75 s, 75 s, ... then plan failures once the flaky radio
--     finally died). Dead sockets are instead discovered by the
--     request itself: a REUSED connection that fails before any
--     status byte arrives (RST on first write, or nothing readable)
--     returns the STALE sentinel and the wrapper replays the request
--     once on a fresh connection. Safe for every verb we issue —
--     PROPFIND/GET are pure, PUT replays identical bytes, MKCOL-405
--     and DELETE-404 count as success — and invisible to the caller;
--   * an idle connection older than POOL_MAX_IDLE seconds is dropped
--     rather than reused (nginx-family keepalive_timeout is typically
--     60-75 s; 50 s stays under it, so a reuse after a long park
--     reconnects instead of gambling on a FIN race);
--   * the pool never outlives the live job (bg.on_job_end closes it):
--     between jobs the radio can die without any FIN, and a job-tied
--     pool makes stale-cross-job sockets structurally impossible.
-- Blocking-path requests (outside jobs) are untouched: socket.http
-- keeps closing per request, exactly as before.
local POOL_MAX_IDLE = 50            -- s; below typical keepalive_timeout
local pool = nil   -- { key, sock, parked_at }

local STALE = "\1keep-alive-stale"  -- run() sentinel; consumed by the wrapper

local function pool_close()
    if pool and pool.sock then
        pcall(function() pool.sock:close() end)
    end
    pool = nil
end

if bg and bg.on_job_end then bg.on_job_end(pool_close) end

-- ---- single-walk cache (chain-scoped, opt-in) --------------------------------
-- A "sync everything" chain plans TWO phases (progress, then books) and both
-- walk the same remote tree: the recursive Depth:1 fallback makes that ~350
-- requests twice per tap. walk_cache_enable(true) pins the first completed
-- list_all result for the duration of the chain; the chain owner MUST close
-- it (false) on every exit path. Safe to share between phases because the
-- progress phase only writes inside .sdr paths, which the book planner's
-- view of the tree does not contain — so writes below .sdr/ do not
-- invalidate; anything else does, immediately.
local walk_cache_on = false
local walk_cache = nil          -- { url = <normalized base>, entries = {...} }

local function walk_cache_enable(on)
    walk_cache_on = on == true
    walk_cache = nil            -- never carry a result across enable/disable
    logger.dbg("webdav_autosync: walk_cache on=" .. tostring(walk_cache_on))
end

local function walk_cache_touch(label, url, code)
    if (label == "PUT" or label == "DELETE" or label == "MKCOL")
            and type(code) == "number" and code < 400 then
        if not walk_cache then return end
        local low = tostring(url):lower()
        if low:find("%.sdr/") or low:find("%.sdr$") then return end
        walk_cache = nil
        logger.dbg("webdav_autosync: walk_cache invalidated by " .. label
            .. " url=" .. tostring(url))
    end
end

--- One non-blocking exchange on a FRESH or POOLED connection. Takes the
--- URL already parsed (see the do_request_async wrapper below for the
--- contract). `pooled_ok` allows grabbing the keep-alive connection for
--- `key`; a pooled connection that fails before any status byte arrives
--- returns the STALE sentinel (the wrapper then reruns with
--- pooled_ok=false — a safe replay, see the pool rules above).
local function attempt(label, request, key, scheme, host, port, path, method,
                       block, pooled_ok)
    local sock
    local reused = false
    if pooled_ok and pool and pool.key == key
            and socket.gettime() - (pool.parked_at or 0) <= POOL_MAX_IDLE then
        sock = pool.sock
        pool = nil
        reused = true
    else
        if pool then pool_close() end -- other endpoint, or too idle to risk
        sock = socket.tcp()
        if not sock then error("socket.tcp() failed") end
        sock:settimeout(0)
    end
    local ssl_mod
    if scheme == "https" then
        local ok_ssl, mod = pcall(require, "ssl")
        if not ok_ssl or not mod then error("ssl module unavailable") end
        ssl_mod = mod
    end

    local deadline = socket.gettime() + block
    local function note_progress()
        deadline = socket.gettime() + block
    end
    -- Would-block helper: yield to the pump, or fail once the inactivity
    -- budget dies. Deliberately no total-time cap: the blocking path's
    -- socketutil "total" budget is what killed big Koofr transfers with
    -- wantread; silence is the only meaningful failure signal when bytes
    -- keep arriving.
    local function wait_io(mode)
        if socket.gettime() > deadline then return false end
        bg.wait_socket(mode)
        return true
    end

    -- Declared before the read helpers so sink-failure inside a_bytes
    -- binds to the upvalue, not a stray global.
    local body_read = 0
    local sink = request.sink or function() return true end
    local sink_failed = nil
    local pooled_out = false   -- run() parked `sock` in `pool`; don't close

    local function a_send(data)
        local i = 1
        while i <= #data do
            local res, err = sock:send(data, i)
            if res then
                i = i + res
                note_progress()
            elseif err == "timeout" or err == "wantwrite" then
                if not wait_io("w") then return nil, "timeout" end
            elseif err == "wantread" then
                if not wait_io("r") then return nil, "timeout" end
            else
                return nil, err
            end
        end
        return true
    end

    -- Line read (status/header lines); returns line, or nil, err.
    local function a_line()
        local prefix
        while true do
            local line, err, partial = sock:receive("*l", prefix)
            if line then return line end
            prefix = (partial and partial ~= "") and partial or prefix
            if err == "closed" then return nil, "closed" end
            if err ~= "timeout" and err ~= "wantread" and err ~= "wantwrite" then
                return nil, err
            end
            if not wait_io("r") then return nil, "timeout" end
        end
    end

    -- Exact n-byte read; feeds chunks to `feed`. Early "closed" is a
    -- truncated body -> error, like LuaSocket's http on CL bodies.
    local function a_bytes(n, feed)
        local acc
        local left = n
        while left > 0 do
            if sink_failed then return sink_failed end
            local want = math.min(left, ASYNC_CHUNK)
            local data, err, partial = sock:receive(want, acc)
            if data then
                acc = nil
                feed(data)
                left = left - #data
                note_progress()
            else
                if partial and partial ~= "" then acc = partial end
                if err == "closed" then return nil, "closed" end
                if err ~= "timeout" and err ~= "wantread" and err ~= "wantwrite" then
                    return nil, err
                end
                if not wait_io("r") then return nil, "timeout" end
            end
        end
        return true
    end

    local function feed(chunk)
        body_read = body_read + #chunk
        local okc, errc = sink(chunk)
        if not okc then sink_failed = tostring(errc) end
    end
    local function finish_sink()
        -- ltn12 sinks close their file on the nil pump signal.
        pcall(function() sink(nil) end)
    end
    local function close_sock()
        pcall(function() sock:close() end)
    end

    local function run()
        if not reused then
            -- Connect with the plain non-blocking socket FIRST, then wrap and
            -- drive dohandshake() through its want* states — the exact order
            -- ssl.https (KOReader's blocking path) uses on every request.
            while true do
                local res, cerr = sock:connect(host, port)
                if res or cerr == "already connected" then break end
                if cerr == "timeout" or cerr == "Operation already in progress" then
                    if not wait_io("w") then close_sock(); return "timeout" end
                else
                    close_sock()
                    return cerr
                end
            end
            if ssl_mod then
                -- TLS replicates the KOReader-patched ssl.https that serves
                -- every blocking request on the device successfully. luasec
                -- >=1.x (KOReader ships v1.3.2-15) REQUIRES a protocol string
                -- in context.create: nil throws "bad argument #1 to 'create'"
                -- and the 0.x "all" is rejected as "invalid protocol (all)"
                -- — both burned us in the field (crash.log 1.11.0/1.11.1).
                -- "any" is ssl.https's own value; the options list is its
                -- exact list. Verification mirrors KOReader's patches:
                -- verify=peer against the bundled CA store (certifi) when
                -- get_system_ca() finds one, "none" otherwise; SNI before
                -- the handshake and checkhostname after, like their
                -- default_verify / check_hostname patches.
                local wrap_cfg = {
                    mode = "client",
                    protocol = "any",
                    options = { "all", "no_sslv2", "no_sslv3", "no_tlsv1" },
                }
                local ok_ca, ca = pcall(ssl_mod.get_system_ca)
                if ok_ca and ca then
                    wrap_cfg.cafile = ca
                    wrap_cfg.verify = "peer"
                else
                    wrap_cfg.verify = "none"
                end
                local wrapped, werr = ssl_mod.wrap(sock, wrap_cfg)
                if not wrapped then error("ssl wrap failed: " .. tostring(werr)) end
                -- THE wrapped socket carries LuaSec's OWN timeout: the raw
                -- socket's settimeout(0) does not propagate through the wrap,
                -- and LuaSec's default is to BLOCK inside poll() until data
                -- arrives instead of returning wantread/wantwrite. Without
                -- this line every TLS request ran "async" yet never yielded:
                -- the whole UI froze for every round-trip of the walk (the
                -- device-side freeze of every field round, proven by the
                -- 12/05 round-4 log — fewer than 40 pump ticks across a 14 s
                -- walk). luasec's own samples/wantread and copas set the
                -- timeout on the wrapped socket for exactly this reason.
                -- No pcall: a LuaSec without settimeout must NOT silently
                -- re-freeze the UI — throw, fall back blocking, mark async
                -- broken (the 3-streak guard) like any structural surprise.
                wrapped:settimeout(0)
                sock = wrapped
                -- sni/checkhostname are the fork's methods; tolerate builds
                -- that lack them (pcall) rather than losing async wholesale.
                pcall(function() sock:sni(host) end)
                while true do
                    local res, herr = sock:dohandshake()
                    if res then break end
                    if herr == "wantread" then
                        if not wait_io("r") then close_sock(); return "timeout" end
                    elseif herr == "wantwrite" then
                        if not wait_io("w") then close_sock(); return "timeout" end
                    else
                        close_sock()
                        return "ssl handshake failed: " .. tostring(herr)
                    end
                end
                local ok_h, matched = pcall(function() return sock:checkhostname(host) end)
                if ok_h and matched == false then
                    close_sock()
                    return "ssl: hostname mismatch"
                end
                note_progress()
            end
        end

        -- Request head. Header keys arrive as the caller spelled them
        -- (Content-Type/Depth/Content-Length) and go out verbatim.
        local lines = {
            string.format("%s %s HTTP/1.1", method, path),
            "Host: " .. ((port == (scheme == "https" and 443 or 80)) and host or (host .. ":" .. port)),
            "User-Agent: " .. (socketutil and socketutil.USER_AGENT or "webdav-autosync/KOReader"),
            "Accept: */*",
            -- Keep-alive by default; the pool decides after reading the
            -- response whether the socket is actually parkable (server
            -- "Connection: close", unframed bodies, sink errors all
            -- force a close).
            "Connection: keep-alive",
        }
        if request.user and request.user ~= "" and request.password and request.password ~= "" then
            table.insert(lines, "Authorization: Basic " .. b64(request.user .. ":" .. request.password))
        end
        for k, v in pairs(request.headers or {}) do
            table.insert(lines, tostring(k) .. ": " .. tostring(v))
        end
        local head_ok, head_err = a_send(table.concat(lines, "\r\n") .. "\r\n\r\n")
        if not head_ok then
            close_sock()
            -- RST on the first write of a REUSED connection is the normal
            -- signature of a socket the server closed while idle: nothing
            -- reached it (TLS records were discarded), so a fresh replay
            -- is safe -> STALE, not a user-visible failure.
            if reused then return STALE end
            return head_err
        end

        -- Request body via the ltn12 source, if any. A send failure
        -- mid-body (server hung up early on e.g. 401) ends the body and
        -- falls through to response reading; the response (or its
        -- absence) is what the caller hears about, like on the blocking
        -- path. Source-side read errors are swallowed for the same
        -- reason: one final read of a half-closed file must not mask a
        -- real server answer. NOTE the ltn12 contract: a source IS the
        -- chunk producer — each source() call returns the next chunk,
        -- nil at EOF (that is what ltn12.pump.all / socket.http do).
        -- Calling source() once and then calling its RESULT was a real
        -- device failure ("attempt to call local 'read'"): with real
        -- ltn12 the first call returns the body STRING.
        --
        -- The pump is BOUNDED by the declared Content-Length: a correct
        -- client sends EXACTLY the bytes it announced, even when the file
        -- grows underneath it. crash.log was the field case — KOReader (and
        -- this plugin's own logging) appends to the very file being PUT,
        -- so an unbounded pump sent the surplus PAST the declared body; the
        -- server consumed CL bytes and parsed the remainder as the NEXT
        -- request: every request issued right after a log-file upload 400'd
        -- on its own connection (the post-PUT get_props), the cache row
        -- landed without remote fingerprints, and remote_changed's
        -- conservative rule then conflicted that file forever. A file
        -- shrinking mid-read (log rotation) ends the source early instead:
        -- fail the request fast rather than let the server wait on a short
        -- body and answer garbage.
        local declared
        for k, v in pairs(request.headers or {}) do
            if tostring(k):lower() == "content-length" then declared = tonumber(v) end
        end
        if request.source then
            local sent, eof = 0, false
            while not (declared and sent >= declared) do
                local chunk = request.source()
                if chunk == nil then eof = true break end
                if chunk ~= "" then
                    if declared and sent + #chunk > declared then
                        chunk = chunk:sub(1, declared - sent)
                    end
                    if chunk ~= "" then
                        if not a_send(chunk) then break end
                        sent = sent + #chunk
                    end
                end
            end
            if eof and declared and sent < declared then
                close_sock()
                return "request body truncated: sent " .. sent .. " of " .. declared .. " bytes"
            end
        end

        -- Response head.
        local status_line, lerr = a_line()
        if not status_line then
            close_sock()
            -- A reused connection that yields no status line at all never
            -- carried a request the server answered (it was gone before
            -- or during the write): replay once on a fresh connection.
            if reused then return STALE end
            return lerr
        end
        local code = tonumber(tostring(status_line):match("^HTTP/%d%.%d%s+(%d%d%d)"))
        local reason = tostring(status_line):match("^HTTP/%d%.%d%s+%d%d%d%s*(.*)$") or ""
        local headers = {}
        while true do
            local line, herr = a_line()
            if not line then close_sock(); return herr end
            if line == "" then break end
            local name, value = line:match("^([^:]+):%s*(.*)$")
            if name then headers[name:lower()] = value end
        end

        -- Response body.
        local cl = tonumber(headers["content-length"] or "")
        local chunked = headers["transfer-encoding"]
            and headers["transfer-encoding"]:lower():find("chunked") ~= nil
        -- Parkable once fully read? Needs complete framing (the next
        -- request's status line must start exactly where this response
        -- ends), a numeric status, and no server-side close intent.
        local reusable = type(code) == "number"
            and (cl ~= nil or chunked or code == 204 or code == 304)
            and tostring(headers["connection"] or ""):lower() ~= "close"
        if code ~= 204 and code ~= 304 then
            if chunked then
                while true do
                    local size_line, serr = a_line()
                    if not size_line then close_sock(); return serr end
                    local size = tonumber(tostring(size_line):match("^(%x+)"), 16) or 0
                    if size == 0 then
                        while true do
                            local t, terr = a_line()
                            if not t then close_sock(); return terr end
                            if t == "" then break end
                        end
                        break
                    end
                    local b_ok, b_err = a_bytes(size, feed)
                    if not b_ok then close_sock(); return b_err end
                    local _, cerr2 = a_line() -- CRLF after each chunk
                    if cerr2 then close_sock(); return cerr2 end
                    if sink_failed then close_sock(); return sink_failed end
                end
            elseif cl then
                local b_ok, b_err = a_bytes(cl, feed)
                if not b_ok then close_sock(); return b_err end
            elseif code and code >= 200 and code < 300 then
                -- Unknown length: read until the connection closes.
                local acc
                while true do
                    local data, err, partial = sock:receive(ASYNC_CHUNK, acc)
                    if data then
                        acc = nil
                        feed(data)
                        note_progress()
                    else
                        if partial and partial ~= "" then feed(partial) end
                        acc = nil
                        if err == "closed" then break end
                        if err ~= "timeout" and err ~= "wantread" and err ~= "wantwrite" then
                            close_sock(); return err
                        end
                        if not wait_io("r") then close_sock(); return "timeout" end
                    end
                    if sink_failed then close_sock(); return sink_failed end
                end
            end
        end
        finish_sink()
        if reusable and code and not sink_failed then
            pool = { key = key, sock = sock, parked_at = socket.gettime() }
            pooled_out = true
        else
            close_sock()
        end
        if sink_failed then return sink_failed end
        logger.dbg(string.format(
            "webdav_autosync: %s url=%s status=%s bytes=%d async=1 ka=%s",
            label, request.url, tostring(code), body_read,
            pooled_out and "keep" or "close"))
        if not code then return "closed" end
        return code, headers, code .. " " .. reason
    end

    local ok_run, r1, r2, r3 = pcall(run)
    if not pooled_out then close_sock() end
    if not ok_run then error(r1) end -- structural: propagate to do_request fallback
    return r1, r2, r3
end

--- One non-blocking HTTP exchange (keep-alive wrapper around attempt()).
--- `request` uses the same table shape socket.http.request accepts (url,
--- method, headers, source, sink, user, password). Throws on *structural*
--- failures (our own bug or an API surprise) so do_request can fall back
--- to the blocking transport; ordinary network outcomes are RETURNED as
--- values like on the blocking path. Returns code, headers, status — the
--- blocking path's triple.
local function do_request_async(label, request)
    local url = request.url
    local scheme, hostport, rest = url:match("^(https?)://([^/%?]+)(.*)$")
    if not scheme then error("cannot parse url: " .. tostring(url)) end
    local host = hostport:match("^(.*)@[^@]*$") or hostport:gsub(":%d+$", "")
    local port = tonumber(hostport:match(":(%d+)$")) or (scheme == "https" and 443 or 80)
    local path = rest
    if path == "" then path = "/" end
    local method = request.method or "GET"
    local block = request._async_block or ASYNC_BLOCK_TIMEOUT
    local key = scheme .. "|" .. host .. "|" .. port

    -- Callers without a rewind hook (the two PROPFIND sites, whose allprop
    -- body is a few dozen bytes) get a replayable source for free: capture
    -- the chunks as the first attempt pumps them so a STALE replay resends
    -- the identical body. The replay source chains the captured prefix
    -- with the origin: a stale-write failure reaches the replay with the
    -- source UNtouched (capture empty → origin still yields the full
    -- body), a stale-read failure with it exhausted (capture holds
    -- everything → origin stays nil). Bodies that can be large re-read
    -- their origin instead (upload_file's reset_source) and skip this.
    if request.source and not request.reset_source then
        local orig = request.source
        local captured = {}
        request.source = function()
            local chunk = orig()
            if chunk ~= nil then table.insert(captured, chunk) end
            return chunk
        end
        request.reset_source = function()
            local i = 0
            return function()
                i = i + 1
                if captured[i] ~= nil then return captured[i] end
                return orig()
            end
        end
    end

    local r1, r2, r3 = attempt(label, request, key, scheme, host, port,
        path, method, block, true)
    if r1 == STALE then
        logger.dbg("webdav_autosync: keep-alive stale key=" .. key
            .. " — reconnecting")
        -- A replay reaches attempt() a SECOND time with the same request
        -- table, and a source already pumped to EOF would resend zero
        -- bytes: a request announcing Content-Length but carrying nothing
        -- (a bodyless PROPFIND at best, an empty-file PUT silently
        -- emptying the server's copy at worst). Rebuild the body before
        -- the replay — from the caller's rewind hook when it has one
        -- (upload_file re-reads the file), else from the capture below.
        if request.reset_source then request.source = request.reset_source() end
        return attempt(label, request, key, scheme, host, port,
            path, method, block, false)
    end
    return r1, r2, r3
end

--- Send one HTTP request, threading socketutil's timeout pair around it
--- and emitting one dbg line on the way out. Caller passes a fully-formed
--- `request` table (already has url + method + headers + sink/source +
--- user/password) and a label for the log line. `timeout_pair` is either
--- nil (use socketutil's default) or `{block, total}` for the file-transfer
--- methods.
---
--- Returns the same triple the original socket.skip(1, http.request(req))
--- call produced: code, headers, status. The status string is what
--- socket.http puts after the status code; on transport-level failure the
--- code is a string (e.g. "timeout", "closed") and headers/status are nil.
---
--- Transport selection: inside a live bg job coroutine (and with a
--- healthy async engine) the non-blocking path runs, so the UI loop
--- never stalls. A *structural* async failure (thrown, not returned)
--- re-runs THIS request over the blocking path; ASYNC_THROW_LIMIT
--- consecutive throws disable the async engine for the rest of the
--- process. Returned error codes are real outcomes and are passed
--- straight to the caller. Re-running is safe because a throw only
--- happens before any sink byte was produced — a half-fed sink (file
--- handle mid-write) can never be replayed, and the async path never
--- throws once bytes started flowing.
-- Tolerance for STRUCTURAL async failures (thrown, not returned): ONE
-- throw already costs the user a fully blocking request — and with the
-- engine pinned off, every later sync freezes the reader again (a real
-- field regression: a LuaSec config throw on first use silently disabled
-- backgrounding for days). So a single throw only reruns THIS request
-- blocking; only ASYNC_THROW_LIMIT consecutive throws, with no async
-- success in between, declare the engine broken for the process.
local ASYNC_THROW_LIMIT = 3
local async_throw_streak = 0
local async_active_logged = false

local function do_request(label, request, timeout_pair)
    if async_enabled() then
        local ok_a, a1, a2, a3 = pcall(do_request_async, label, request)
        if ok_a then
            async_throw_streak = 0
            if not async_active_logged then
                async_active_logged = true
                logger.info("webdav_autosync: async transport active")
            end
            walk_cache_touch(label, request.url, a1)
            return a1, a2, a3
        end
        async_throw_streak = async_throw_streak + 1
        logger.warn("webdav_autosync: async transport failed (" .. tostring(a1)
            .. ") streak=" .. async_throw_streak .. "/" .. ASYNC_THROW_LIMIT
            .. " — falling back to blocking path")
        if async_throw_streak >= ASYNC_THROW_LIMIT
                and bg and bg.async_broken_mark then
            bg.async_broken_mark()
        end
    end
    if socketutil and socketutil.set_timeout then
        if timeout_pair then
            socketutil:set_timeout(timeout_pair[1], timeout_pair[2])
        else
            socketutil:set_timeout()
        end
    end
    local _, code, headers, status = http.request(request)
    if socketutil and socketutil.reset_timeout then
        socketutil:reset_timeout()
    end
    logger.dbg(string.format(
        "webdav_autosync: %s url=%s status=%s",
        label, request.url, tostring(code)))
    walk_cache_touch(label, request.url, code)
    return code, headers, status
end

--- Classify an error as transient — a blip worth retrying silently —
--- versus a real answer that deserves the user's attention.
---
--- Transient: transport-level stalls and resets, plus 5xx/429 server
--- answers. That class covers exactly what the server throws on oversized
--- syncs: LuaSec returns "wantread"/"wantwrite" whenever its blocking
--- wait expires mid-transfer on a big body — the bytes are fine, the
--- server is fine, the wait was just too short. Not transient: 4xx
--- (auth, missing, forbidden — config problems), 501 (permanent refusal),
--- and anything our own code rejects (rename failures, path guards).
--- Input is whatever surfaced as the error: a numeric HTTP status, a
--- socket code ("timeout"/"closed"), or an assembled message string
--- ("List failed: timeout ...", "HTTP 503 ...") — matched case-
--- insensitively.
local TRANSIENT_PATTERNS = {
    "wantread", "wantwrite", "timeout", "closed", "connection reset",
    "broken pipe", "host or service not provided", "not known",
    "unreachable", "connection refused", "no route to host",
    "network is unreachable", "network is down",
    -- glibc's EAI_AGAIN phrasing: THE post-suspend DNS blip (resolver
    -- answers before the route is fully up). Retrying a moment later is
    -- the fix; the runner's offline check aborts the ladder when the
    -- radio is provably down instead.
    "name resolution",
    -- File truncated (rotated) mid-PUT. Retrying re-opens and re-sizes the
    -- file, so the retry succeeds where the first attempt raced.
    "body truncated",
    "internal server error", "bad gateway", "service unavailable",
    "gateway time", "too many requests", "temporarily unavailable",
}
local function is_transient(v)
    if type(v) == "number" then
        if v == 429 then return true end
        return v >= 500 and v < 600 and v ~= 501
    end
    if type(v) ~= "string" then return false end
    local s = v:lower()
    for _, p in ipairs(TRANSIENT_PATTERNS) do
        if s:find(p, 1, true) then return true end
    end
    -- "HTTP 5xx" assembled by the action-layer messages, minus 501.
    if s:find("http 5%d%d") and not s:find("http 501") then return true end
    if s:find("http 429") then return true end
    return false
end

--- List a WebDAV URL (single level). Returns list of { href, is_collection, path }.
--- Matches KOReader WebDavApi: trailing slash on URL, empty body, Content-Length, user/password, socketutil.
local function list_one(url, username, password, depth)
    url = normalize_url(url)
    if not url_has_host(url) then
        return nil, nil, "host or service not provided, or not known"
    end
    if url:sub(-1) ~= "/" then url = url .. "/" end
    depth = depth or "1"
    local body = {}
    local code, _, status = do_request(
        "PROPFIND", {
            url = url,
            method = "PROPFIND",
            headers = {
                ["Content-Type"] = "application/xml",
                ["Depth"] = depth,
                ["Content-Length"] = #PROPFIND_BODY,
            },
            source = ltn12.source.string(PROPFIND_BODY),
            sink = ltn12.sink.table(body),
            user = (username and username ~= "") and username or nil,
            password = (password and password ~= "") and password or nil,
        })
    local body_str = table.concat(body)
    if type(code) ~= "number" or code < 200 or code > 299 then
        -- Truncate body for the error return: servers typically reply with
        -- multi-KB HTML on 4xx/5xx, and the caller surfaces this string in
        -- an InfoMessage popup. Keep the first 200 chars so the dialog stays
        -- legible; full body is still available via the dbg log above.
        local err_msg = body_str or tostring(status) or ""
        if #err_msg > 200 then err_msg = err_msg:sub(1, 200) .. "…" end
        return nil, code or status, err_msg
    end
    local list = parse_propfind_response(body_str)
    logger.dbg("webdav_autosync: PROPFIND url=" .. url .. " entries=" .. tostring(#list))
    return list, code
end

--- Fetch a single resource's WebDAV properties (Depth: 0). Returns the first
--- entry from parse_propfind_response, or nil, code/error.
--- Used after a PUT upload to re-read the server's canonical etag/mtime so
--- the cache matches what the next PROPFIND will return (avoids "I just
--- uploaded but now mtime changed → redownload" loops on servers that don't
--- echo a useful ETag from PUT).
local function get_props(url, username, password)
    url = normalize_url(url)
    if not url_has_host(url) then
        return nil, "host or service not provided, or not known"
    end
    -- Encode internally like download_file / upload_file / mkcol do — caller
    -- passes a decoded URL (e.g. build_remote_url output, or an action's
    -- remote_url). Only list_one keeps the encoded-URL contract because
    -- list_all's recursion feeds it pre-encoded `href_raw`. Pre-v1.5.4 the
    -- missing encode here meant the post-PUT property re-fetch silently
    -- 400'd on any filename containing spaces or other reserved chars; the
    -- cache then carried `etag_from_put` but no `remote_mtime`.
    url = url_encode(url)
    local body = {}
    local code = do_request(
        "PROPFIND depth=0", {
            url = url,
            method = "PROPFIND",
            headers = {
                ["Content-Type"] = "application/xml",
                ["Depth"] = "0",
                ["Content-Length"] = #PROPFIND_BODY,
            },
            source = ltn12.source.string(PROPFIND_BODY),
            sink = ltn12.sink.table(body),
            user = (username and username ~= "") and username or nil,
            password = (password and password ~= "") and password or nil,
        })
    if type(code) ~= "number" or code < 200 or code > 299 then
        return nil, code
    end
    local list = parse_propfind_response(table.concat(body))
    logger.dbg("webdav_autosync: PROPFIND depth=0 url=" .. url .. " entries=" .. tostring(#list))
    return list[1]
end

--- Hosts that returned a hard refusal to PROPFIND Depth: infinity (4xx/5xx)
--- during this KOReader process. Subsequent list_all calls for those hosts
--- skip straight to the recursive Depth: 1 fallback so we don't pay a failed
--- request per sync. Keyed by `https://host[:port]` so multi-server users
--- don't lose the fast path on a permissive server because a strict one
--- refused once. Cleared at process restart, which is fine: server config
--- changes are rare, and a stale memo only costs the recursive walk we'd
--- have done anyway pre-v1.7.0.
local infinity_unsupported = {}

--- Hosts that answered a Depth: infinity PROPFIND with a 2xx that listed no
--- children beyond the base collection itself. Koofr's WebDAV frontend does
--- this: it silently degrades `infinity` to `0` and returns a valid 207 with
--- a single self-entry, which the self-skip below filters to an empty list.
--- Trusting that answer would make the whole remote tree invisible — the
--- planner would see an empty remote index and no server-side change could
--- ever trigger a download. A genuinely empty library produces the same
--- shape; there the recursive walk costs one extra Depth: 1 PROPFIND per
--- host process and returns the same empty list, so treating "2xx, zero
--- children" as untrustworthy is safe in both cases. Memoed per host like
--- infinity_unsupported so subsequent syncs go straight to the recursion.
local infinity_degenerate = {}

--- Collect all file URLs under base_url. Returns flat list of
--- { href, href_raw, is_collection, path, href_full } for all resources.
--- `href_full` is the absolute decoded URL (compatible with existing
--- download_file/upload_file consumers, which re-encode via url_encode).
---
--- Fast path: one PROPFIND with `Depth: infinity` returns the entire
--- subtree in a single round trip. On a library with N book directories
--- and N sidecar directories that's 1 request instead of ~2N+1, dominating
--- planning time on Resume / startup. Falls back to the legacy recursive
--- Depth: 1 walk when the server refuses (some hosted providers return
--- 403, 507 Insufficient Storage, or 501 Not Implemented; we don't try
--- to enumerate them — any 4xx/5xx triggers fallback and is memoed), and
--- also when it answers 2xx but lists no children (Koofr silently
--- degrades Depth: infinity to Depth: 0 and returns a valid 207 with
--- only the base itself — see infinity_degenerate).
--- The recursion itself uses the raw (percent-encoded) form as the request
--- URL so strict servers don't 400 on paths containing spaces or other
--- reserved chars.
local function list_all(base_url, username, password, on_dir)
    base_url = normalize_url(base_url)
    local base_domain = base_url:match("^(https?://[^/]+)") or ""

    if walk_cache_on and walk_cache and walk_cache.url == base_url then
        logger.dbg("webdav_autosync: list_all cache hit entries=" .. tostring(#walk_cache.entries))
        if on_dir then on_dir() end
        return walk_cache.entries
    end

    if base_domain ~= "" and not infinity_unsupported[base_domain]
            and not infinity_degenerate[base_domain] then
        local list, code, err = list_one(base_url, username, password, "infinity")
        if list then
            -- Same self-skip key derivation as the recursive path: the
            -- request URL's own entry must not be re-emitted as a child.
            local req_path = base_url:gsub("^https?://[^/]+", ""):gsub("^/+", ""):gsub("/+$", "")
            req_path = req_path:gsub("%%(%x%x)", function(x) return string.char(tonumber(x, 16)) end)
            local all = {}
            for _, e in ipairs(list) do
                local href_full = e.href
                if not href_full:match("^https?://") then
                    href_full = base_domain .. (href_full:gsub("^/+", "/"))
                end
                local e_path_norm = (e.path or ""):gsub("^/+", ""):gsub("/+$", "")
                if e_path_norm ~= req_path and e_path_norm ~= "" then
                    e.href_full = href_full
                    table.insert(all, e)
                end
            end
            if #all > 0 then
                logger.dbg("webdav_autosync: list_all depth=infinity entries=" .. tostring(#all))
                if on_dir then on_dir() end
                if walk_cache_on then walk_cache = { url = base_url, entries = all } end
                return all
            end
            -- Degenerate answer: valid 2xx, but not one child of the base
            -- (only its self-entry). Koofr silently degrades Depth: infinity
            -- to Depth: 0 and replies 207, so the 4xx/5xx fallbacks below
            -- never fire and the remote tree would read as empty forever —
            -- no download can ever be planned from an empty remote index.
            -- A genuinely empty library also lands here; the recursive walk
            -- reproduces the empty list at the cost of one extra PROPFIND.
            logger.info("webdav_autosync: list_all depth=infinity listed no children host="
                .. base_domain .. " — falling back to recursive Depth: 1")
            infinity_degenerate[base_domain] = true
        end
        if type(code) == "number" and code >= 400 and code < 500 then
            -- 4xx is a hard refusal — config-level, won't change in this
            -- process: 403 Forbidden, 501 Not Implemented (yes, 501 is 5xx
            -- but it's also config-level — see below), 405 Method Not
            -- Allowed, etc. Memo the host so subsequent syncs skip the
            -- failed request.
            logger.info("webdav_autosync: list_all depth=infinity refused status=" .. tostring(code)
                .. " host=" .. base_domain .. " — falling back to recursive Depth: 1")
            infinity_unsupported[base_domain] = true
        elseif type(code) == "number" and code == 501 then
            -- 501 Not Implemented is structurally a permanent refusal.
            logger.info("webdav_autosync: list_all depth=infinity refused status=501 host="
                .. base_domain .. " — falling back to recursive Depth: 1")
            infinity_unsupported[base_domain] = true
        elseif type(code) == "number" and code >= 500 and code < 600 then
            -- Other 5xx (502, 503, 504, 507) is typically transient — overload,
            -- maintenance window, quota throttling. Don't memo: a network blip
            -- or a single 503 should not permanently disable the fast path
            -- for the rest of the process. Recursive fallback will retry on
            -- the next sync's first PROPFIND anyway.
            logger.info("webdav_autosync: list_all depth=infinity transient status=" .. tostring(code)
                .. " host=" .. base_domain .. " — trying recursive (will retry fast path next sync)")
        else
            -- Non-HTTP failure (timeout, DNS, auth string from socket layer).
            -- Don't memo — the recursive fallback will likely hit the same
            -- error and surface it to the caller. Pre-v1.7.0 behavior.
            logger.dbg("webdav_autosync: list_all depth=infinity error code=" .. tostring(code)
                .. " err=" .. tostring(err) .. " — trying recursive")
        end
    end

    local all = {}
    local function recurse(url)
        local list, code, err = list_one(url, username, password, "1")
        if not list then
            return nil, code, err
        end
        if on_dir then on_dir() end
        -- Self-skip key: e.path is decoded, so decode the request URL's path
        -- the same way before comparing. Otherwise a recursive call (whose
        -- url is encoded) would never match its own decoded e.path entry,
        -- the parent would re-list itself, and infinite recursion would only
        -- be averted by an eventual server error.
        local url_path = url:gsub("^https?://[^/]+", ""):gsub("^/+", ""):gsub("/+$", "")
        url_path = url_path:gsub("%%(%x%x)", function(x) return string.char(tonumber(x, 16)) end)
        for _, e in ipairs(list) do
            local href_full = e.href
            if not href_full:match("^https?://") and base_domain ~= "" then
                href_full = base_domain .. (href_full:gsub("^/+", "/"))
            end
            local href_request = e.href_raw or e.href
            if not href_request:match("^https?://") and base_domain ~= "" then
                href_request = base_domain .. (href_request:gsub("^/+", "/"))
            end
            local e_path_norm = (e.path or ""):gsub("^/+", ""):gsub("/+$", "")
            if e_path_norm ~= url_path and e_path_norm ~= "" then
                e.href_full = href_full
                table.insert(all, e)
                if e.is_collection then
                    local ok, c, m = recurse(href_request)
                    if not ok then return nil, c, m end
                end
            end
        end
        return true
    end
    local ok, c, m = recurse(base_url)
    if not ok then return nil, c, m end
    if walk_cache_on then walk_cache = { url = base_url, entries = all } end
    return all
end

--- Download one file from WebDAV URL to local path. Creates parent dirs.
--- Returns true, or nil, error_message. Streams the response straight to
--- disk via ltn12.sink.file — books on a typical KOReader library can be
--- 50–500 MB and pre-v1.7.1 the response was buffered in a Lua table for
--- the entire download, OOMing on devices with limited RAM (Kindle/Kobo
--- often run with 256–512 MB total). Parent directories are created with
--- util.makePath (recursive); plain lfs.mkdir failed for nested sidecar
--- paths whose intermediate dirs hadn't been touched yet (fresh install,
--- or first time syncing into a new subfolder). Side effect of streaming:
--- a request that fails mid-transfer leaves a truncated file on disk,
--- where the old buffered approach would leave nothing — we delete it on
--- non-2xx so the next sync re-downloads cleanly rather than treating
--- the partial file as legitimate local content.
--- `atomic` (set by the runner when the target is the currently open
--- document): stage the body at <local_path>.part and rename into place on
--- success. On POSIX the reader's open handle keeps the OLD inode intact
--- while the download runs (a lazily-reading PDFium handle never observes a
--- truncated file), and the same-directory rename publishes a complete new
--- file in one step.
local function download_file(remote_url, local_path, username, password, atomic)
    local url = url_encode(normalize_url(remote_url))
    local dir = local_path:match("^(.+)/[^/]+$")
    if dir then
        local ok_mp, mp_err = util.makePath(dir)
        if not ok_mp then return nil, mp_err end
    end
    local write_path = atomic and (local_path .. ".part") or local_path
    local f, ferr = io.open(write_path, "wb")
    if not f then return nil, ferr end
    local code = do_request("GET", {
        url = url,
        method = "GET",
        sink = ltn12.sink.file(f), -- closes f on EOF/error
        user = (username and username ~= "") and username or nil,
        password = (password and password ~= "") and password or nil,
    }, socketutil and { socketutil.FILE_BLOCK_TIMEOUT, socketutil.FILE_TOTAL_TIMEOUT } or nil)
    -- The ltn12 sink closes the handle on any pump that reached its end;
    -- on transport errors raised before the sink ran the handle would
    -- leak (KOReader keeps no GC grace for io files worth relying on).
    pcall(function() f:close() end)
    if type(code) ~= "number" or code ~= 200 then
        os.remove(write_path)
        return nil, "HTTP " .. tostring(code)
    end
    if atomic then
        -- Same-directory rename: atomic on every filesystem KOReader runs on.
        if not os.rename(write_path, local_path) then
            os.remove(write_path)
            return nil, "rename failed"
        end
    end
    return true
end

--- Create a WebDAV collection (directory). Returns true on success (any 2xx
--- — 201 Created is the spec response, but some servers reply 200 OK if the
--- collection already exists), or 405 Method Not Allowed (RFC 4918's "already
--- a collection here"). Returns nil, error_message otherwise.
local function mkcol(remote_url, username, password)
    local url = url_encode(normalize_url(remote_url))
    if url:sub(-1) ~= "/" then url = url .. "/" end
    local body = {}
    local code = do_request("MKCOL", {
        url = url,
        method = "MKCOL",
        sink = ltn12.sink.table(body),
        user = (username and username ~= "") and username or nil,
        password = (password and password ~= "") and password or nil,
    })
    if type(code) == "number" and ((code >= 200 and code < 300) or code == 405) then
        return true
    end
    return nil, "HTTP " .. tostring(code)
end

--- Ensure every parent collection of `rel_path` exists under `server_url`.
--- Idempotent: existing collections (HTTP 405) are treated as success.
--- Returns true on success, or nil, error_message.
local function ensure_remote_dirs(server_url, rel_path, username, password)
    if not rel_path or rel_path == "" then return true end
    local parts = {}
    for segment in rel_path:gmatch("[^/]+") do
        table.insert(parts, segment)
    end
    if #parts < 2 then return true end -- no subdirectories to create
    local base = normalize_url(server_url):gsub("/+$", "")
    local accum = base
    for i = 1, #parts - 1 do
        accum = accum .. "/" .. parts[i]
        local ok, err = mkcol(accum, username, password)
        if not ok then return nil, err end
    end
    return true
end

--- Bounded file source: yields EXACTLY `size` bytes from `f` (reads in
--- 8 KiB chunks, nil at the cap), whatever the file does while we read it.
--- ltn12.source.file runs to EOF — correct only for a file that stands
--- still. Uploads of a live-appended file (crash.log: KOReader writes to
--- it while the sync uploads it, including this sync's own log lines) then
--- emit more bytes than the declared Content-Length and desynchronize the
--- server's request parser for the request that follows. See the body-pump
--- note in do_request_async; that pump enforces the cap again as a
--- belt-and-braces for any other caller.
local function capped_file_source(f, size)
    local sent = 0
    return function()
        if sent >= size then return nil end
        local chunk = f:read(math.min(8192, size - sent))
        if chunk == nil or chunk == "" then return nil end
        sent = sent + #chunk
        return chunk
    end
end

--- Upload a local file to WebDAV via PUT. Returns true, etag_or_nil on success,
--- or nil, error_message on failure. Creates parent collections as needed.
--- Caller must pass an absolute local_path; every in-tree caller does
--- (the planner builds them as `local_folder .. "/" .. rel`, where
--- local_folder comes from the user's PathChooser pick which is always
--- absolute).
local function upload_file(remote_url, local_path, username, password)
    local f, ferr = io.open(local_path, "rb")
    if not f then return nil, ferr end
    local size = f:seek("end") or 0
    f:seek("set", 0)

    local url = url_encode(normalize_url(remote_url))
    local response_body = {}
    logger.dbg("webdav_autosync: PUT prepare url=" .. url .. " size=" .. tostring(size))
    local function make_source()
        f:seek("set", 0)
        return capped_file_source(f, size)
    end
    local code, headers = do_request("PUT", {
        url = url,
        method = "PUT",
        headers = {
            ["Content-Length"] = tostring(size),
            ["Content-Type"] = "application/octet-stream",
        },
        source = make_source(),
        reset_source = make_source,
        sink = ltn12.sink.table(response_body),
        user = (username and username ~= "") and username or nil,
        password = (password and password ~= "") and password or nil,
    }, socketutil and { socketutil.FILE_BLOCK_TIMEOUT, socketutil.FILE_TOTAL_TIMEOUT } or nil)
    pcall(function() f:close() end) -- see download_file: abort-safe handle close
    if type(code) ~= "number" or code < 200 or code > 299 then
        return nil, "HTTP " .. tostring(code)
    end
    local etag = headers and (headers.etag or headers.ETag)
    if etag then etag = etag:gsub('^%s*"', ''):gsub('"%s*$', '') end
    return true, etag
end

--- DELETE a WebDAV resource (file or collection). Accepts a DECODED url and
--- encodes internally like download_file / upload_file / mkcol / get_props do.
--- Success = 2xx (200 OK / 202 Accepted / 204 No Content), AND 404 Not Found
--- is treated as success — the resource is already gone, so the delete is
--- idempotent. Returns true on success, or nil, error_message otherwise.
--- NOTE: WebDAV DELETE on a collection is recursive; callers that delete a
--- collection must first confirm it is genuinely empty (see
--- prune_empty_remote_dirs).
local function delete(remote_url, username, password)
    local url = url_encode(normalize_url(remote_url))
    local body = {}
    local code = do_request("DELETE", {
        url = url,
        method = "DELETE",
        sink = ltn12.sink.table(body),
        user = (username and username ~= "") and username or nil,
        password = (password and password ~= "") and password or nil,
    })
    if type(code) == "number" and ((code >= 200 and code < 300) or code == 404) then
        return true
    end
    return nil, "HTTP " .. tostring(code)
end

--- Best-effort cleanup of empty parent collections after a remote file was
--- deleted. Walks upward from `dir_rel` (the deleted file's parent directory,
--- as a relpath under the server base) toward the base, and for each level
--- does a FRESH Depth: 1 PROPFIND: only if the collection contains nothing
--- but its own self entry is it DELETEd, then we continue to its parent.
--- The fresh PROPFIND is MANDATORY — planner indices are extension-filtered,
--- and WebDAV DELETE on a collection is recursive, so deleting a directory
--- that merely looked empty in the index could destroy unsynced files.
--- Stops at the first non-empty parent, the server base, or any error.
--- Failures log at dbg and are never surfaced as sync failures.
local function prune_empty_remote_dirs(server_url, dir_rel, username, password)
    local base = normalize_url(server_url):gsub("/+$", "")
    local rel = (dir_rel or ""):gsub("^/+", ""):gsub("/+$", "")
    while rel ~= "" do
        local dir_url = base .. "/" .. rel
        -- list_one wants an already-encoded URL (see encoding contract).
        local list = list_one(url_encode(dir_url), username, password, "1")
        if not list then
            logger.dbg("webdav_autosync: prune_empty_remote_dirs stop rel=" .. rel .. " reason=propfind-failed")
            return
        end
        -- Derive the self path the same way the recursion self-skip does so a
        -- collection with only its own entry counts as empty.
        local self_path = dir_url:gsub("^https?://[^/]+", ""):gsub("^/+", ""):gsub("/+$", "")
        self_path = self_path:gsub("%%(%x%x)", function(x) return string.char(tonumber(x, 16)) end)
        local child_count = 0
        for _, e in ipairs(list) do
            local e_path_norm = (e.path or ""):gsub("^/+", ""):gsub("/+$", "")
            if e_path_norm ~= self_path and e_path_norm ~= "" then
                child_count = child_count + 1
            end
        end
        if child_count > 0 then
            logger.dbg("webdav_autosync: prune_empty_remote_dirs stop rel=" .. rel .. " reason=non-empty children=" .. tostring(child_count))
            return
        end
        local ok, err = delete(dir_url, username, password)
        if not ok then
            logger.dbg("webdav_autosync: prune_empty_remote_dirs stop rel=" .. rel .. " reason=delete-failed err=" .. tostring(err))
            return
        end
        logger.dbg("webdav_autosync: prune_empty_remote_dirs removed rel=" .. rel)
        rel = rel:match("^(.+)/[^/]+$") or ""
    end
end

return {
    normalize_url = normalize_url,
    url_has_host = url_has_host,
    url_encode = url_encode,
    list_one = list_one,
    list_all = list_all,
    walk_cache_enable = walk_cache_enable,
    download_file = download_file,
    upload_file = upload_file,
    mkcol = mkcol,
    ensure_remote_dirs = ensure_remote_dirs,
    get_props = get_props,
    delete = delete,
    prune_empty_remote_dirs = prune_empty_remote_dirs,
    parse_http_date = parse_http_date,
    is_transient = is_transient,
}
