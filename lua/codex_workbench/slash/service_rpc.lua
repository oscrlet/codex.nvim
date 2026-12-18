-- Service payloads can contain credentials, command lines or OAuth URLs.
-- Keep raw objects out of notifications, reports and vim.ui.select providers.
local M = {}

function M.cwd(c)
  local t = c.thread
  if type(t.thread_settings and t.thread_settings.cwd) == "string" then return t.thread_settings.cwd end
  return type(t.meta and t.meta.cwd) == "string" and t.meta.cwd or t.root
end

function M.text(value, fallback)
  if type(value) ~= "string" or value == "" then return fallback or "Default" end
  return (value:gsub("%c", " "))
end

function M.success(c, message)
  c.done()
  vim.notify(message, vim.log.levels.INFO, { title = "Codex" })
end

local function send(c, method, params, callback, mutation)
  c.request(method, params, function(result, err, detail)
    if not mutation and not c.current() then return end
    if err or type(result) ~= "table" then
      local reason = detail and detail.kind
      if reason == "timeout" or reason == "disconnect" then
        return c.fail(method .. " · No confirmation received. Check the status before retrying.")
      end
      local code = detail and type(detail.code) == "number" and " · " .. detail.code or ""
      return c.fail(method .. " failed" .. code)
    end
    callback(result)
  end)
end

function M.request(c, method, params, callback)
  send(c, method, params, callback, false)
end

-- A confirmed mutation can finish after switching windows. The original
-- draft consumer still checks the write intent and exact draft snapshot.
function M.commit(c, method, params, callback)
  send(c, method, params, callback, true)
end

function M.pages(c, method, params, callback)
  local items, seen = {}, {}
  local function page(cursor)
    local query = vim.tbl_extend("force", params, { cursor = cursor, limit = 100 })
    M.request(c, method, query, function(result)
      if not vim.islist(result.data) then return c.fail(method .. " · Invalid list") end
      vim.list_extend(items, result.data)
      local next_cursor = result.nextCursor
      if not next_cursor or next_cursor == "" or next_cursor == vim.NIL then return callback(items) end
      if type(next_cursor) ~= "string" or seen[next_cursor] then
        return c.fail(method .. " · Invalid pagination cursor")
      end
      seen[next_cursor] = true
      page(next_cursor)
    end)
  end
  page()
end

function M.pick(c, prompt, items, label, callback)
  local labels = {}
  for i, item in ipairs(items) do labels[i] = label(item) end
  c.select(labels, { prompt = prompt }, function(_, index) callback(items[index]) end)
end

function M.config(c, callback)
  M.request(c, "config/read", { cwd = M.cwd(c), includeLayers = true }, function(result)
    if type(result.config) ~= "table" then return c.fail("Codex configuration unavailable") end
    local version
    for _, layer in ipairs(vim.islist(result.layers) and result.layers or {}) do
      if layer.name.type == "user" and type(layer.name.profile) ~= "string" then
        version = layer.version
        break
      end
    end
    callback(result.config, version)
  end)
end

function M.write(c, version, key, value, message, strategy)
  c.confirm("Write Codex user settings · " .. message, function()
    M.commit(c, "config/value/write", {
      keyPath = key, value = value, mergeStrategy = strategy or "replace", expectedVersion = version,
    }, function(result)
      if result.status == "okOverridden" then return M.success(c, "Saved but overridden by a higher-priority setting") end
      if result.status ~= "ok" then return c.fail("Settings change not confirmed") end
      M.success(c, "Saved · " .. message .. " · Restart Codex to verify the change")
    end)
  end)
end

return M
