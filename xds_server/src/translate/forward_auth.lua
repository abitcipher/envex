-- envex forward auth: Traefik ForwardAuth semantics, run by Envoy's Lua
-- filter on routes with a ForwardAuth policy. The route's settings arrive in
-- the filter context (built in translate/forward_auth.rs):
--   cluster, authority, path, timeout_ms, response_headers (list)
--
-- A GET goes to the auth service with the client's headers plus
-- X-Forwarded-{Method,Proto,Host,Uri} and X-Original-{URL,Method}.
-- 2xx: the request continues, with `response_headers` copied from the answer
-- (removed when the answer lacks them, so a client can't supply its own) and
-- the answer's Set-Cookie added to the response. Anything else goes back to
-- the client as the auth service sent it. Any failure here answers 503: a
-- request is never let through unchecked.

local NS = "envex.forward_auth"

-- Not passed on: hop-by-hop and framing headers.
local SKIP = {
  ["connection"] = true, ["keep-alive"] = true, ["proxy-connection"] = true,
  ["te"] = true, ["trailer"] = true, ["transfer-encoding"] = true,
  ["upgrade"] = true, ["content-length"] = true, ["expect"] = true,
}

local function values(v)
  if type(v) == "table" then return v end
  return { v }
end

local function check(handle)
  -- Read everything before httpCall: it yields, and handles taken before
  -- it (headers, filter context) are no longer valid afterwards.
  local ctx = handle:filterContext()
  local cluster = ctx:get("cluster")
  local timeout_ms = ctx:get("timeout_ms")
  local copy = {}
  for _, name in ipairs(ctx:get("response_headers") or {}) do
    copy[#copy + 1] = name
  end
  local h = handle:headers()
  local scheme = h:get(":scheme") or "http"
  local host = h:get(":authority") or ""
  local uri = h:get(":path") or "/"
  local method = h:get(":method") or "GET"

  local req = {}
  for name, value in pairs(h) do
    if string.sub(name, 1, 1) ~= ":" and not SKIP[name] then
      if req[name] then
        req[name] = req[name] .. (name == "cookie" and "; " or ", ") .. value
      else
        req[name] = value
      end
    end
  end
  req[":method"] = "GET"
  req[":path"] = ctx:get("path")
  req[":authority"] = ctx:get("authority")
  req["x-forwarded-method"] = method
  req["x-forwarded-proto"] = scheme
  req["x-forwarded-host"] = host
  req["x-forwarded-uri"] = uri
  req["x-original-method"] = method
  req["x-original-url"] = scheme .. "://" .. host .. uri

  local headers, body = handle:httpCall(cluster, req, "", {
    timeout_ms = timeout_ms,
    return_duplicate_headers = true,
  })
  local status = tonumber(values(headers[":status"])[1]) or 503

  if status >= 200 and status < 300 then
    h = handle:headers()
    for _, name in ipairs(copy) do
      local v = headers[name]
      if v == nil then
        h:remove(name)
      else
        h:replace(name, table.concat(values(v), ", "))
      end
    end
    if headers["set-cookie"] then
      handle:streamInfo():dynamicMetadata():set(NS, "set_cookie",
        table.concat(values(headers["set-cookie"]), "\n"))
    end
    return
  end

  local out = { [":status"] = tostring(status) }
  for name, value in pairs(headers) do
    if string.sub(name, 1, 1) ~= ":" and not SKIP[name] then
      out[name] = value
    end
  end
  handle:respond(out, body or "")
end

function envoy_on_request(handle)
  local ok, err = pcall(check, handle)
  if not ok then
    handle:logErr("envex forward auth: " .. tostring(err))
    handle:respond({ [":status"] = "503", ["content-type"] = "text/plain" },
      "envex: the auth service could not be asked\n")
  end
end

function envoy_on_response(handle)
  local md = handle:streamInfo():dynamicMetadata():get(NS)
  if md and md["set_cookie"] then
    for cookie in string.gmatch(md["set_cookie"], "[^\n]+") do
      handle:headers():add("set-cookie", cookie)
    end
  end
end
