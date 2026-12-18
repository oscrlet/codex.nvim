local rpc = require("codex_workbench.slash.service_rpc")
local text = rpc.text

local function inventory(c, kind, params, callback)
  rpc.request(c, kind .. "/list", params, function(result)
    local items, issues = {}, 0
    if not vim.islist(result.data) then return c.fail("Invalid extension list response") end
    for _, entry in ipairs(result.data) do
      vim.list_extend(items, entry[kind])
      issues = issues + #(entry.errors or {}) + #(entry.warnings or {})
    end
    if issues > 0 then vim.notify(("Reading %s returned %d warnings or errors"):format(kind, issues), vim.log.levels.WARN) end
    if #items == 0 then
      if issues > 0 then return c.fail("Could not load available " .. kind) end
      return rpc.success(c, "No results for " .. kind)
    end
    callback(items)
  end)
end

local function skills(c)
  inventory(c, "skills", { cwds = { rpc.cwd(c) }, forceReload = true }, function(items)
    rpc.pick(c, "Codex skills", items, function(skill)
      return (skill.enabled and "● " or "○ ") .. text(skill.name) .. " · " .. text(skill.scope)
        .. " · " .. text(skill.shortDescription, text(skill.description))
    end, function(skill)
      local change = skill.enabled and "Disable skill" or "Enable skill"
      local choices = { "View description", change }
      if skill.enabled then table.insert(choices, 1, "Insert into draft") end
      c.select(choices, { prompt = text(skill.name) .. " · " .. text(skill.path) }, function(action)
        if action == "Insert into draft" then return c.replace("$" .. text(skill.name) .. " ") end
        if action == "View description" then
          return c.report("Codex skills", { text(skill.name), text(skill.path), "", text(skill.description, "No description") })
        end
        local enabled = not skill.enabled
        c.confirm(change .. " · User settings · " .. text(skill.path), function()
          rpc.commit(c, "skills/config/write", { path = skill.path, enabled = enabled }, function(result)
            if result.effectiveEnabled ~= enabled then return c.fail("The effective setting differs from your selection. Check user or project policies.") end
            rpc.success(c, (enabled and "Skill enabled · " or "Skill disabled · ") .. text(skill.name))
          end)
        end)
      end)
    end)
  end)
end

local function hooks(c)
  local params = c.thread.id and { threadId = c.thread.id } or { cwds = { rpc.cwd(c) } }
  inventory(c, "hooks", params, function(items)
    rpc.pick(c, "Codex lifecycle hooks", items, function(hook)
      return (hook.enabled and "● " or "○ ") .. text(hook.eventName) .. " · " .. text(hook.handlerType)
        .. " · " .. text(hook.trustStatus) .. " · " .. text(hook.key)
    end, function(hook)
      local choices = { "View details" }
      if not hook.isManaged then choices[2] = hook.enabled and "Disable" or "Enable" end
      c.select(choices, { prompt = text(hook.key) }, function(action, i)
        if i == 1 then
          return c.report("Codex hooks", {
            text(hook.eventName) .. " · " .. text(hook.handlerType),
            "Source · " .. text(hook.sourcePath),
            "Trust · " .. text(hook.trustStatus) .. (hook.isManaged and " · Managed by administrator" or ""),
            "Timeout · " .. tostring(hook.timeoutSec) .. " seconds",
          })
        end
        rpc.config(c, function(_, version)
          -- A key includes its source path and may contain dots. Merge the
          -- state object, never interpret the key as a config path or grant trust.
          local patch = { state = { [hook.key] = { enabled = not hook.enabled } } }
          rpc.write(c, version, "hooks", patch, action .. " " .. text(hook.key) .. " · Keep trust settings", "upsert")
        end)
      end)
    end)
  end)
end

local function mcp_login(c, name, env)
  if env and not c.thread.id then return c.fail("Create or resume a thread before selecting an environment") end
  local params = { name = name, threadId = c.thread.id, environmentId = env }
  c.confirm("Sign in to MCP in your browser · " .. name .. (env and " · " .. env or ""), function()
    rpc.request(c, "mcpServer/oauth/login", params, function(result)
      local url = result.authorizationUrl
      if type(url) ~= "string" or not url:match("^https://[^/?#@%s]+[/?#]") or url:find("[%s%c]") then
        return c.fail("No valid HTTPS sign-in URL received")
      end
      local ok, process = pcall(vim.ui.open, url)
      if not ok or not process then return c.fail("Could not open the sign-in URL. Check your browser.") end
      rpc.success(c, "Browser requested · Finish signing in to MCP in your browser")
    end)
  end)
end

local function mcp(c, arg)
  if arg ~= "" and arg ~= "verbose" then
    local server, env = arg:match("^login%s+([^%s]+)%s+%-%-environment%s+(%S+)$")
    server = server or arg:match("^login%s+(%S+)$")
    if not server or server:sub(1, 1) == "-" or env and env:sub(1, 1) == "-" then
      return c.fail("Usage · /mcp verbose or /mcp login <name> [--environment <environment>]")
    end
    return mcp_login(c, server, env)
  end
  local verbose = arg == "verbose"
  local params = { threadId = c.thread.id, detail = verbose and "full" or "toolsAndAuthOnly" }
  rpc.pages(c, "mcpServerStatus/list", params, function(servers)
    local lines = {}
    for _, server in ipairs(servers) do
      local tools = vim.tbl_keys(server.tools or {})
      table.sort(tools)
      local env = type(server.environmentId) == "string" and " · " .. text(server.environmentId) or ""
      lines[#lines + 1] = text(server.name) .. env .. " · " .. text(server.runtimeStatus, "Unknown connection state")
        .. " · " .. text(server.authStatus)
      if type(server.toolsError) == "string" then lines[#lines + 1] = "  Could not load tools" end
      for _, name in ipairs(tools) do
        lines[#lines + 1] = "  " .. text(name) .. (verbose and " · " .. text(server.tools[name].description, "No description") or "")
      end
      if verbose then
        for _, resource in ipairs(server.resources or {}) do lines[#lines + 1] = "  Resource · " .. text(resource.name) end
        for _, template in ipairs(server.resourceTemplates or {}) do lines[#lines + 1] = "  Template · " .. text(template.name) end
      end
      lines[#lines + 1] = ""
    end
    if #lines == 0 then lines[1] = "No MCP servers found" end
    c.report("MCP tools", lines)
  end)
end

local function plugins(c)
  rpc.request(c, "plugin/list", { cwds = { rpc.cwd(c) } }, function(result)
    local items = {}
    for _, market in ipairs(result.marketplaces or {}) do
      for _, plugin in ipairs(market.plugins) do
        items[#items + 1] = { plugin = plugin, market = market }
      end
    end
    if #(result.marketplaceLoadErrors or {}) > 0 then
      if #items == 0 then return c.fail("Could not load Codex plugin marketplaces") end
      vim.notify("Some Codex plugin marketplaces failed to load", vim.log.levels.WARN)
    end
    if #items == 0 then return rpc.success(c, "No Codex plugins found") end
    rpc.pick(c, "Codex plugins", items, function(entry)
      local p = entry.plugin
      return (p.installed and "● " or "○ ") .. text(p.name) .. " · " .. text(entry.market.name)
    end, function(entry)
      local p, market = entry.plugin, entry.market
      local info = type(p.interface) == "table" and p.interface or {}
      local choices = { "View details" }
      if p.installed then
        choices[2] = "Uninstall"
      elseif p.availability == "AVAILABLE" and p.installPolicy == "AVAILABLE" and p.mustShowInstallationInterstitial ~= true then
        choices[2] = "Install"
      end
      c.select(choices, { prompt = text(p.name) .. " · " .. text(market.name) }, function(action, i)
        if i == 1 then
          return c.report("Codex plugins", {
            text(p.name) .. " · " .. text(market.name), text(info.developerName, "Unknown developer"),
            "Install policy · " .. text(p.installPolicy) .. " · " .. text(p.availability),
            "Installed version · " .. text(p.localVersion, "Not installed"), "Marketplace version · " .. text(p.version, "Unknown"),
            text(info.longDescription, text(info.shortDescription, "No description")),
          })
        end
        local source = text(market.path, text(market.name))
        c.confirm(action .. " Codex plugin · " .. text(p.name) .. " · " .. source, function()
          if p.installed then
            return rpc.commit(c, "plugin/uninstall", { pluginId = p.id }, function()
              rpc.success(c, "Uninstalled · " .. text(p.name))
            end)
          end
          local params = { pluginName = p.name }
          if type(market.path) == "string" then params.marketplacePath = market.path
          else params.remoteMarketplaceName = market.name end
          rpc.commit(c, "plugin/install", params, function(installed)
            local needs_auth = #(installed.appsNeedingAuth or {}) > 0
            rpc.success(c, "Installed · " .. text(p.name) .. (needs_auth and " · App authorization still required" or ""))
          end)
        end)
      end)
    end)
  end)
end

local function import(c)
  local cwd = rpc.cwd(c)
  c.select({ "Current project only", "Include home directory and recent sessions" }, { prompt = "Find Claude Code settings · " .. cwd }, function(_, i)
    local params = { includeHome = i == 2, cwds = { cwd } }
    rpc.request(c, "externalAgentConfig/detect", params, function(result)
      local items = {}
      for _, item in ipairs(result.items or {}) do
        local home = type(item.cwd) ~= "string" or item.cwd == ""
        if (home and params.includeHome) or item.cwd == cwd then
          local sessions = type(item.details) == "table" and item.details.sessions
          if item.itemType == "SESSIONS" and vim.islist(sessions) then
            for _, session in ipairs(sessions) do
              local one = vim.tbl_extend("force", item, { details = vim.tbl_extend("force", item.details, { sessions = { session } }) })
              items[#items + 1] = { migration = one, label = "Session · " .. text(session.cwd) .. " · " .. text(session.title, text(session.path)) }
            end
          else
            items[#items + 1] = { migration = item, label = item.itemType .. " · " .. (home and "Home directory" or cwd) }
          end
        end
      end
      if #items == 0 then return rpc.success(c, "No Claude Code settings or sessions to import") end
      rpc.pick(c, "Choose one item to import", items, function(entry) return entry.label end, function(entry)
        c.confirm("Write to Codex and possibly change existing settings · " .. entry.label, function()
          rpc.commit(c, "externalAgentConfig/import", { migrationItems = { entry.migration } }, function(result)
            if type(result.importId) ~= "string" then return c.fail("Import request not confirmed") end
            rpc.success(c, "Import submitted · Waiting for the server")
          end)
        end)
      end)
    end)
  end)
end

return {
  { label = "/skills", description = "Insert a skill reference or manage discovered skills", run = skills },
  { label = "/hooks", description = "View and toggle Codex lifecycle hooks", run = hooks },
  { label = "/mcp", description = "List MCP servers and tools", arguments = true, run = mcp, options = {
    { label = "/mcp verbose", description = "View tool descriptions and resources" },
    { label = "/mcp login", description = "Sign in to <name> [--environment <environment>]" },
  } },
  { label = "/plugins", description = "Browse and manage Codex plugins", run = plugins },
  { label = "/import", description = "Import Claude Code projects, settings or sessions", run = import },
}
