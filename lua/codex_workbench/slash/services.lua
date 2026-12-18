local rpc = require("codex_workbench.slash.service_rpc")
local text = rpc.text

local function permissions(c)
  rpc.pages(c, "permissionProfile/list", { cwd = rpc.cwd(c) }, function(profiles)
    local settings = c.thread.thread_settings or {}
    local current = settings.activePermissionProfile
    local items = {}
    for _, profile in ipairs(profiles) do
      local label = text(profile.id) .. " · " .. text(profile.description, "Permission profile")
      if not profile.allowed then label = label .. " · Restricted" end
      items[#items + 1] = {
        label = label, value = profile.id, key = "permissions", allowed = profile.allowed,
        active = type(current) == "table" and current.id == profile.id,
      }
    end
    for _, item in ipairs({
      { "approvalPolicy", "untrusted", "Run only trusted commands automatically" },
      { "approvalPolicy", "on-request", "Ask for approval when needed" },
      { "approvalPolicy", "never", "Never ask for approval" },
      { "approvalsReviewer", "user", "Manual approval" },
      { "approvalsReviewer", "auto_review", "Automatic review" },
    }) do
      items[#items + 1] = {
        key = item[1], value = item[2], allowed = true,
        label = item[3] .. " · " .. item[2], active = settings[item[1]] == item[2],
      }
    end
    rpc.pick(c, "Thread permissions · Profile, policy and reviewer", items, function(item)
      return (item.active and "● " or "  ") .. item.label
    end, function(item)
      if not item.allowed then return c.fail("Permission profile blocked by policy") end
      local warning = item.value == ":danger-full-access" and "Remove sandbox restrictions · " or ""
      local scope = c.thread.id and "Future turns on this thread" or "Create a thread and configure future turns"
      c.confirm(warning .. scope .. " · " .. item.label, function()
        c.ensure(function(t)
          rpc.commit(c, "thread/settings/update", { threadId = t.id, [item.key] = item.value }, function()
            rpc.success(c, "Thread permissions updated · " .. item.value)
          end)
        end)
      end)
    end)
  end)
end

-- Only offer typed preferences. config/read also returns provider credentials,
-- project instructions and environment variables, none of which belong in UI.
local preferences = {
  { "model_verbosity", "Response detail", { "low", "medium", "high" } },
  { "web_search", "Web search", { "disabled", "cached", "live" } },
  { "model_reasoning_summary", "Reasoning summary", { "auto", "concise", "detailed", "none" } },
}

local function config(c)
  rpc.config(c, function(cfg, version)
    local choices = { "Show effective project settings" }
    for _, pref in ipairs(preferences) do
      choices[#choices + 1] = pref[2] .. " · " .. text(cfg[pref[1]])
    end
    c.select(choices, { prompt = "Codex user preferences" }, function(_, i)
      if i == 1 then
        local lines = { "Project · " .. rpc.cwd(c) }
        for _, key in ipairs({
          "model", "model_provider", "model_reasoning_effort", "model_reasoning_summary", "model_verbosity",
          "service_tier", "web_search", "approval_policy", "approvals_reviewer", "sandbox_mode", "default_permissions",
        }) do
          lines[#lines + 1] = key .. " · " .. text(cfg[key], type(cfg[key]) == "table" and "Custom" or nil)
        end
        return c.report("Codex settings summary", lines)
      end
      local pref = preferences[i - 1]
      c.select(pref[3], { prompt = pref[2] }, function(value)
        rpc.write(c, version, pref[1], value, pref[2] .. " · " .. value)
      end)
    end)
  end)
end

local function experimental(c)
  rpc.pages(c, "experimentalFeature/list", { threadId = c.thread.id }, function(data)
    local beta = vim.tbl_filter(function(feature) return feature.stage == "beta" end, data)
    if #beta == 0 then return rpc.success(c, "No experimental features available to toggle") end
    rpc.pick(c, "Codex experimental features · User settings", beta, function(feature)
      return (feature.enabled and "● " or "○ ") .. text(feature.displayName, feature.name)
        .. " · " .. text(feature.description, feature.name)
    end, function(feature)
      if not feature.name:match("^[%w_-]+$") then return c.fail("Invalid experimental feature name") end
      rpc.config(c, function(_, version)
        local label = (feature.enabled and "Disable " or "Enable ") .. feature.name
        rpc.write(c, version, "features." .. feature.name, not feature.enabled, label)
      end)
    end)
  end)
end

local function memories(c)
  rpc.config(c, function(cfg, version)
    local options = type(cfg.memories) == "table" and cfg.memories or {}
    local features = type(cfg.features) == "table" and cfg.features or {}
    local function state(v) return type(v) == "boolean" and (v and "On" or "Off") or "Default" end
    local items = {
      "Check memory readiness", "User settings · Memory · " .. state(features.memories),
      "User settings · Use memories · " .. state(options.use_memories),
      "User settings · Generate memories · " .. state(options.generate_memories),
      "View the memory summary for this thread", "Enable memory for this thread", "Disable memory for this thread",
    }
    c.select(items, { prompt = "Codex memory" }, function(item, i)
      if i == 1 then
        return rpc.request(c, "memory/status", vim.empty_dict(), function(result)
          c.report("Memory status", {
            "V2 · " .. (result.v2Ready and "Ready" or "Not ready"),
            "Consolidated threads · " .. tostring(result.v2ConsolidatedThreads),
          })
        end)
      end
      if i <= 4 then
        local key = ({ "features.memories", "memories.use_memories", "memories.generate_memories" })[i - 1]
        return c.select({ "Enable", "Disable" }, { prompt = item }, function(value, index)
          rpc.write(c, version, key, index == 1, key .. " · " .. value)
        end)
      end
      if not c.thread.id then return c.fail("Create or resume a thread first") end
      if i == 5 then
        return rpc.request(c, "thread/memory/read", { threadId = c.thread.id }, function(result)
          local summary = type(result.summary) == "string" and result.summary or "Memory is disabled or no summary is available for this thread"
          c.report("Thread memory", vim.split(summary, "\n", { plain = true }), "markdown")
        end)
      end
      c.confirm(item, function()
        rpc.commit(c, "thread/memoryMode/set", {
          threadId = c.thread.id, mode = i == 6 and "enabled" or "disabled",
        }, function() rpc.success(c, i == 6 and "Thread memory enabled" or "Thread memory disabled") end)
      end)
    end)
  end)
end

local function remote_clients(c, env)
  rpc.pages(c, "remoteControl/client/list", { environmentId = env }, function(items)
    if #items == 0 then return rpc.success(c, "No remote clients") end
    rpc.pick(c, "Revoke client access", items, function(client)
      return text(client.displayName, "Unnamed") .. " · " .. text(client.platform, "Unknown platform") .. " · " .. client.clientId
    end, function(client)
      c.confirm("Revoke remote access · " .. client.clientId, function()
        rpc.commit(c, "remoteControl/client/revoke", { environmentId = env, clientId = client.clientId },
          function() rpc.success(c, "Remote access revoked") end)
      end)
    end)
  end)
end

local function remote(c)
  rpc.request(c, "remoteControl/status/read", nil, function(status)
    if type(status.status) ~= "string" then return c.fail("Invalid remote control status") end
    local method = status.status == "disabled" and "enable" or "disable"
    local action = method == "enable" and "Temporarily enable remote control" or "Temporarily disable remote control"
    local choices = { "Show connection status", action, "Manage remote control for the shared daemon in the CLI" }
    if type(status.environmentId) == "string" then choices[#choices + 1] = "Manage connected clients" end
    local server = text(status.serverName, rpc.cwd(c))
    c.select(choices, { prompt = "Project App Server · " .. server .. " · " .. status.status }, function(_, i)
      if i == 1 then
        return c.report("Remote control", { "Project · " .. rpc.cwd(c), "Server · " .. server, "Connection · " .. status.status })
      end
      if i == 3 then return c.native("/rc", "Manage shared daemon") end
      if i == 4 then return remote_clients(c, status.environmentId) end
      c.confirm(action .. " · Changes remote access to the project server · " .. server, function()
        rpc.commit(c, "remoteControl/" .. method, { ephemeral = true }, function(result)
          rpc.success(c, "Remote control · " .. text(result.status, "Unknown status"))
        end)
      end)
    end)
  end)
end

local function warnings(c)
  local lines = {}
  for _, message in ipairs(require("codex_workbench.threads").warnings(c.thread)) do
    local line = text(message, "Warning")
    local lower = line:lower()
    if lower:find("secret") or lower:find("token") or lower:find("api[_%- ]?key")
      or lower:find("authorization") or lower:find("password") or lower:find("sk%-") or lower:find("://") then
      line = "Message hidden because it may contain credentials"
    end
    lines[#lines + 1] = line
  end
  if #lines == 0 then lines[1] = "No warnings received" end
  c.report("Codex warnings", lines)
end

local function logout(c)
  c.confirm("Sign out of Codex? This affects other projects and clients using this login.", function()
    rpc.commit(c, "account/logout", nil, function() rpc.success(c, "Signed out of Codex") end)
  end)
end

local function feedback(c)
  c.select({ "Save diagnostic ZIP locally", "Send feedback to Codex maintainers", "Send feedback with logs" },
    { prompt = "Feedback · Diagnostics and logs may contain private information" }, function(item, i)
      local save = i == 1
      local params = { classification = "bug", threadId = c.thread.id, includeLogs = i ~= 2 }
      local prompt = save and "Absolute path for a new ZIP file" or "Feedback · Omit secrets and personal information"
      c.input({ prompt = prompt, completion = save and "file" or nil }, function(input)
        if vim.trim(input) == "" then return c.fail("Enter " .. prompt) end
        if save then
          if not input:match("^/.*%.zip$") or vim.uv.fs_lstat(input) then
            return c.fail("Provide an absolute path to a new .zip file")
          end
          params.savePath = input
        else
          params.reason = input
        end
        local scope = save and "Includes logs · " .. input or "Send feedback and thread diagnostics externally? They may contain private information."
        c.confirm(item .. " · " .. scope, function()
          rpc.commit(c, save and "feedback/save" or "feedback/upload", params, function(result)
            if save and result.savedPath ~= input then return c.fail("ZIP location not confirmed") end
            rpc.success(c, save and ("Diagnostics saved · " .. input) or "Feedback sent")
          end)
        end)
      end)
    end)
end

return {
  { label = "/permissions", description = "Set thread permissions and approval policy", run = permissions },
  -- The V2 review summary is not a serialized GuardianAssessmentEvent. Never
  -- fabricate that event or answer an unrelated pending approval in its place.
  { label = "/approve", description = "Native CLI only · Retry an action denied by automatic review", run = function(c)
    c.native("/approve", "The original review event is unavailable here. No action was approved. Use /approve in the CLI session that received the denial.")
  end },
  { label = "/memories", description = "Manage user memory preferences and thread memory", run = memories },
  { label = "/config", description = "View effective settings and change user preferences", run = config },
  { label = "/experimental", description = "Toggle Codex experimental features", run = experimental },
  { label = "/rc", description = "Manage remote control for the project App Server", run = remote },
  { label = "/warnings", description = "View recent server warnings", run = warnings },
  { label = "/logout", description = "Sign out of Codex", run = logout },
  { label = "/feedback", description = "Save local diagnostics or send feedback", run = feedback },
}
