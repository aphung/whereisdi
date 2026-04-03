--[[
  async_https.lua
  ================
  Coroutine-based async HTTPS client for game-engine embedded Lua.

  Design:
    - Each HTTP request runs inside a coroutine.
    - The coroutine yields back to the game loop whenever a socket
      operation would block (connect / send / receive).
    - The game calls  AsyncHTTPS.update()  once per frame, which
      resumes every pending coroutine so it can make progress.
    - Callbacks fire on the frame where the response completes
      (or an error / timeout is detected).

  Dependencies:
    - LuaSocket  (socket, socket.url)
    - LuaSec     (ssl)

  Usage:
    -- at init
    local AsyncHTTPS = require("async_https")

    -- somewhere in gameplay code
    AsyncHTTPS.request("https://api.example.com/data", {
      method  = "GET",
      headers = { ["Authorization"] = "Bearer tok_xxx" },
      timeout = 10,                       -- seconds, default 10
      on_success = function(status, headers, body)
        print("Got", status, #body, "bytes")
      end,
      on_error = function(err)
        print("Request failed:", err)
      end,
    })

    -- in your main loop
    function onFrameUpdate(dt)
      AsyncHTTPS.update(dt)
      -- ... rest of game logic
    end
]]

local socket = require("socket")
local ssl    = require("ssl")
local URLMODULE    = require("socket.url")

---------------------------------------------------------------------------
-- Module table
---------------------------------------------------------------------------
local AsyncHTTPS = {}

-- Active request coroutines:  { co = coroutine, elapsed = number, ... }
local pending = {}

---------------------------------------------------------------------------
-- Helpers
---------------------------------------------------------------------------

--- Parse a URL into components with sane defaults.
local function parse_url(raw)
  local parsed = URLMODULE.parse(raw)
  if not parsed or not parsed.host then
    return nil, "invalid URL: " .. tostring(raw)
  end
  parsed.scheme = (parsed.scheme or "https"):lower()
  parsed.port   = tonumber(parsed.port)
                   or (parsed.scheme == "https" and 443)
                   or 80
  parsed.path   = parsed.path or "/"
  if parsed.query then
    parsed.path = parsed.path .. "?" .. parsed.query
  end
  return parsed
end

--- Build an HTTP/1.1 request string.
local function build_request(parsed, opts)
  local method  = (opts.method or "GET"):upper()
  local body    = opts.body or ""
  local headers = opts.headers or {}

  -- Mandatory headers
  headers["Host"]            = headers["Host"] or parsed.host
  headers["Connection"]      = "close"
  headers["Content-Length"]   = headers["Content-Length"]
                                 or (#body > 0 and tostring(#body) or nil)
  headers["User-Agent"]      = headers["User-Agent"] or socket._VERSION

  local lines = { ("%s %s HTTP/1.1"):format(method, parsed.path) }
  for k, v in pairs(headers) do
    lines[#lines + 1] = k .. ": " .. v
  end
  lines[#lines + 1] = ""
  lines[#lines + 1] = body
  return table.concat(lines, "\r\n")
end

--- Parse the raw HTTP response into status, headers, body.
local function parse_response(raw)
  -- Status line
  local status_line, rest = raw:match("^(.-)\r\n(.*)$")
  if not status_line then
    return nil, nil, nil, "malformed response"
  end
  local status_code = tonumber(status_line:match("%s(%d%d%d)%s"))

  -- Headers
  local header_block, body = rest:match("^(.-)\r\n\r\n(.*)$")
  if not header_block then
    header_block = rest
    body = ""
  end
  local resp_headers = {}
  for line in header_block:gmatch("([^\r\n]+)") do
    local k, v = line:match("^(.-):%s*(.+)$")
    if k then resp_headers[k:lower()] = v end
  end

  return status_code, resp_headers, body
end

---------------------------------------------------------------------------
-- TLS parameters (LuaSec)
---------------------------------------------------------------------------
local TLS_PARAMS = {
  mode     = "client",
  protocol = "any",           -- negotiates highest available (TLS 1.2/1.3)
  verify   = "none",
  options  = { "all", "no_sslv2", "no_sslv3", "no_tlsv1" },
}

---------------------------------------------------------------------------
-- The coroutine body that drives a single request to completion.
-- It yields after every potentially-blocking socket call so the game
-- loop never stalls.
---------------------------------------------------------------------------
local function request_coroutine(raw_url, opts)
  local parsed, err = parse_url(raw_url)
  if not parsed then return nil, err end

  local is_https = parsed.scheme == "https"

  ---------------------------------------------------------------------------
  -- 1. Create TCP socket (non-blocking)
  ---------------------------------------------------------------------------
  local sock = socket.tcp()
  sock:settimeout(0)                    -- non-blocking mode
  ---------------------------------------------------------------------------
  -- 2. Async connect
  ---------------------------------------------------------------------------
  local res, connect_err = sock:connect(parsed.host, parsed.port)
  while not res do
    if connect_err == "timeout" or connect_err == "Operation already in progress" then
      coroutine.yield()                 -- resume next frame
      -- select() with zero timeout to poll for completion
      local _, writable = socket.select(nil, { sock }, 0)
      if writable and #writable > 0 then
        -- On some platforms getpeername succeeds once connected
        local ip = sock:getpeername()
        if ip then break end
      end
    else
      sock:close()
      return nil, "connect failed: " .. tostring(connect_err)
    end
  end

  ---------------------------------------------------------------------------
  -- 3. TLS handshake (async, yield per frame)
  ---------------------------------------------------------------------------
  if is_https then
    local ssl_params = {}
    for k, v in pairs(TLS_PARAMS) do ssl_params[k] = v end
    -- SNI support
    ssl_params.servername = parsed.host

    sock, err = ssl.wrap(sock, ssl_params)
    if not sock then
      return nil, "ssl.wrap failed: " .. tostring(err)
    end
    sock:sni(parsed.host)
    sock:settimeout(0)

    local ok, hs_err
    repeat
      ok, hs_err = sock:dohandshake()
      if not ok then
        if hs_err == "wantread" or hs_err == "wantwrite" or hs_err == "timeout" then
          coroutine.yield()
        else
          sock:close()
          return nil, "TLS handshake failed: " .. tostring(hs_err)
        end
      end
    until ok
  end

  ---------------------------------------------------------------------------
  -- 4. Send request (async, partial writes)
  ---------------------------------------------------------------------------
  local payload = build_request(parsed, opts)

  local total_sent = 0
  while total_sent < #payload do
    local chunk = payload:sub(total_sent + 1)
    local sent, send_err, partial = sock:send(chunk)
    if sent then
      total_sent = total_sent + sent
    elseif send_err == "wantwrite" or send_err == "timeout" then
      total_sent = total_sent + (partial or 0)
      coroutine.yield()
    else
      sock:close()
      return nil, "send failed: " .. tostring(send_err)
    end
  end

  ---------------------------------------------------------------------------
  -- 5. Receive response (async, accumulate chunks)
  ---------------------------------------------------------------------------
  local chunks = {}
  while true do
    local data, recv_err, partial = sock:receive("*a")
    if data then
      chunks[#chunks + 1] = data
      break                             -- full read done (connection closed)
    elseif recv_err == "closed" then
      if partial and #partial > 0 then
        chunks[#chunks + 1] = partial
      end
      break
    elseif recv_err == "wantread" or recv_err == "timeout" then
      if partial and #partial > 0 then
        chunks[#chunks + 1] = partial
      end
      coroutine.yield()
    else
      sock:close()
      return nil, "receive failed: " .. tostring(recv_err)
    end
  end
  sock:close()

  ---------------------------------------------------------------------------
  -- 6. Parse & return
  ---------------------------------------------------------------------------
  local raw_response = table.concat(chunks)
  local status, resp_headers, body, parse_err = parse_response(raw_response)
  if not status then
    return nil, parse_err or "failed to parse response"
  end

  -- Handle chunked transfer-encoding
  if resp_headers["transfer-encoding"]
     and resp_headers["transfer-encoding"]:find("chunked") then
    body = decode_chunked(body)
  end

  return status, resp_headers, body
end

---------------------------------------------------------------------------
-- Chunked transfer-encoding decoder
---------------------------------------------------------------------------
function decode_chunked(raw)
  local out = {}
  local pos = 1
  while pos <= #raw do
    local line_end = raw:find("\r\n", pos)
    if not line_end then break end
    local hex_len = raw:sub(pos, line_end - 1):match("^%s*(%x+)")
    if not hex_len then break end
    local chunk_len = tonumber(hex_len, 16)
    if chunk_len == 0 then break end
    local chunk_start = line_end + 2
    local chunk_end   = chunk_start + chunk_len - 1
    if chunk_end > #raw then break end
    out[#out + 1] = raw:sub(chunk_start, chunk_end)
    pos = chunk_end + 3                 -- skip trailing \r\n
  end
  return table.concat(out)
end

---------------------------------------------------------------------------
-- Public API
---------------------------------------------------------------------------

--- Issue an async HTTPS (or HTTP) request.
--
-- @param raw_url   string   Full URL ("https://example.com/path")
-- @param opts      table    {
--   method      = "GET" | "POST" | ...       (default "GET")
--   headers     = { [string] = string }      (optional)
--   body        = string                     (optional, for POST/PUT)
--   timeout     = number                     (seconds, default 10)
--   on_success  = function(status, headers, body)
--   on_error    = function(err_string)
-- }
function AsyncHTTPS.request(raw_url, opts)
  opts = opts or {}
  local co = coroutine.create(function()
    return request_coroutine(raw_url, opts)
  end)
  pending[#pending + 1] = {
    co         = co,
    elapsed    = 0,
    timeout    = opts.timeout or 10,
    on_success = opts.on_success or function() end,
    on_error   = opts.on_error   or function() end,
  }
end

--- Convenience wrapper that returns a "future"-style object.
-- Useful when you want to poll for completion rather than use callbacks.
--
--   local f = AsyncHTTPS.fetch("https://example.com/api")
--   -- later, each frame:
--   if f.done then
--     if f.ok then use(f.status, f.body)
--     else        handle(f.error) end
--   end
function AsyncHTTPS.fetch(raw_url, opts)
  opts = opts or {}
  local future = { done = false, ok = false }
  local orig_success = opts.on_success
  local orig_error   = opts.on_error
  opts.on_success = function(status, headers, body)
    future.done    = true
    future.ok      = true
    future.status  = status
    future.headers = headers
    future.body    = body
    if orig_success then orig_success(status, headers, body) end
  end
  opts.on_error = function(err)
    future.done  = true
    future.ok    = false
    future.error = err
    if orig_error then orig_error(err) end
  end
  AsyncHTTPS.request(raw_url, opts)
  return future
end

--- Resume all pending request coroutines.
--- Call this ONCE per game frame, passing the frame delta-time.
--
-- @param dt  number  seconds elapsed since last frame
function AsyncHTTPS.update(dt)
  dt = dt or 0
  local still_alive = {}
  for i = 1, #pending do
    local entry = pending[i]
    entry.elapsed = entry.elapsed + dt

    -- Timeout check
    if entry.elapsed >= entry.timeout then
      entry.on_error("timeout after " .. entry.timeout .. "s")
    else
      local status = coroutine.status(entry.co)
      if status == "suspended" then
        -- Resume the coroutine; it will run until the next yield or return.
        local ok, a, b, c = coroutine.resume(entry.co)
        if not ok then
          -- Lua error inside the coroutine
          entry.on_error("coroutine error: " .. tostring(a))
        elseif coroutine.status(entry.co) == "dead" then
          -- Coroutine finished: a = status_code | nil, b = headers | err, c = body
          if a then
            entry.on_success(a, b, c)
          else
            entry.on_error(tostring(b))
          end
        else
          -- Still running, keep it for next frame
          still_alive[#still_alive + 1] = entry
        end
      elseif status == "dead" then
        -- Already finished in a previous cycle (shouldn't happen, safety net)
      else
        still_alive[#still_alive + 1] = entry
      end
    end
  end
  pending = still_alive
end

--- Return the count of in-flight requests (useful for loading screens, etc.)
function AsyncHTTPS.pending_count()
  return #pending
end

--- Cancel all in-flight requests (e.g. on scene change).
function AsyncHTTPS.cancel_all()
  for i = 1, #pending do
    pending[i].on_error("cancelled")
  end
  pending = {}
end

return AsyncHTTPS