-- A project owns one App Server. Its threads can use different providers.
-- Keep only display data, never the full config, account or token response.
local M = {}

local function snapshot(result)
  if type(result) ~= "table" then return end
  local buckets = result.rateLimitsByLimitId
  if type(buckets) == "table" and type(buckets.codex) == "table" then return buckets.codex end
  if type(result.rateLimits) == "table" then return result.rateLimits end
end

local function week(limits)
  if type(limits) ~= "table" then return end
  if type(limits.limitId) == "string" and limits.limitId ~= "codex" then return end
  for _, key in ipairs({ "primary", "secondary" }) do
    local w = limits[key]
    if type(w) == "table" and w.windowDurationMins == 7 * 24 * 60 and type(w.usedPercent) == "number" then
      return { remaining = math.max(0, math.min(100, 100 - w.usedPercent)),
        reset = type(w.resetsAt) == "number" and w.resetsAt or nil }
    end
  end
end

function M.model(t)
  if not t.id and not t.model and t.status_defaults then return t.status_defaults end
  return t
end

local function meter(t)
  if t.id then return t.meter end
  return t.status_defaults and t.status_defaults.meter
end

function M.remaining(t)
  local m = meter(t)
  local w = m and m.week
  if w and (not w.reset or w.reset > os.time()) then return w.remaining end
end

local function store(m, w)
  local now = os.time()
  if w and w.reset and w.reset <= now then w = nil end
  m.week = w
  m.next_read = w and math.min(now + 300, w.reset or math.huge) or now + 60
  vim.cmd.redrawstatus()
end

-- /status can request a fresh snapshot. Automatic reads share one request
-- per provider, even when restoring many windows in the same project.
local function read(m, id, request, report)
  local now = os.time()
  if not report and (m.pending or now < (m.next_read or 0)) then return end
  local pending = {}
  m.pending = pending
  request("account/rateLimits/read", { threadId = id, excludeResetCreditDetails = true }, function(result, err)
    local limits = snapshot(result)
    if m.pending ~= pending then
      if report then report(nil, err or "Usage request expired") end
      return
    end
    m.pending = nil
    if not pending.updated then store(m, week(limits)) end
    if report then report(limits, err) end
  end)
end

function M.report(t, request, callback)
  read(meter(t) or {}, t.id, request, callback)
end

local function bind(p, target, provider, id)
  p.meters = p.meters or {}
  -- config/read leaves the built-in provider null. thread/start calls it openai.
  local key = provider or "openai"
  p.meters[key] = p.meters[key] or {}
  target.meter = p.meters[key]
  read(target.meter, id, p.client.request)
end

function M.watch(p, t)
  if t.id then
    if t.loaded and t.model_provider then bind(p, t, t.model_provider, t.id) end
    return
  end
  -- A visible local draft has no thread. Read the effective config without
  -- setting the draft's /model override or allocating a server thread.
  if not p.defaults then
    local defaults = {}
    p.defaults = defaults
    p.client.request("config/read", { cwd = p.root, includeLayers = false }, function(result)
      if p.defaults ~= defaults then return end
      local c = type(result) == "table" and result.config or nil
      if type(c) ~= "table" then
        p.defaults = nil
        return
      end
      defaults.model = type(c.model) == "string" and c.model or nil
      defaults.effort = type(c.model_reasoning_effort) == "string" and c.model_reasoning_effort or nil
      bind(p, defaults, type(c.model_provider) == "string" and c.model_provider or nil)
      vim.cmd.redrawstatus()
    end)
  elseif p.defaults.meter then
    read(p.defaults.meter, nil, p.client.request)
  end
  t.status_defaults = p.defaults
end

function M.updated(p, limits)
  local w = week(limits)
  if not w or not p.meters then return end
  -- Notifications have no provider or thread ID. Never copy an ambiguous
  -- account's usage into a different provider's indicator.
  local key, m = next(p.meters)
  if not m then return end
  if next(p.meters, key) then
    for _, entry in pairs(p.meters) do entry.next_read = nil end
    return
  end
  if m.pending then m.pending.updated = true end
  store(m, w)
end

function M.clear(p)
  if not p.meters and not p.defaults then return end
  for _, m in pairs(p.meters or {}) do
    m.week, m.pending, m.next_read = nil, nil, nil
  end
  p.defaults, p.meters = nil, nil
  vim.cmd.redrawstatus()
end

return M
