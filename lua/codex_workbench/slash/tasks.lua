local activity = require("codex_workbench.activity")
local service = require("codex_workbench.slash.service_rpc")
local threads = require("codex_workbench.threads")
local account = require("codex_workbench.usage")
local ui = require("codex_workbench.ui")

local function info(text)
  vim.notify(text, vim.log.levels.INFO, { title = "Codex" })
end

local function goal(c, arg)
  local verbs = { edit = true, clear = true, pause = true, resume = true }
  local action = arg == "" and "get" or verbs[arg] and arg or "set"
  if action == "set" and verbs[arg:match("^%S+")] then return c.fail("Goal subcommands take no extra arguments") end
  if not c.thread.id and action ~= "set" then
    if action ~= "get" then return c.fail("No goal yet. Use /goal <objective> first.") end
    info("No goal set. Use /goal <objective> to set one.")
    return c.done()
  end

  c.ensure(function(t)
    local function apply(verb, text)
      threads.goal(t, verb, text, function(err)
        if err then return c.fail(err) end
        local current = t.goal
        if verb == "get" then
          if not c.current() then return end
          if action == "edit" then
            if not current then return c.fail("No goal yet. Use /goal <objective> first.") end
            return c.input({ prompt = "Edit goal", default = current.objective }, function(value)
              if vim.trim(value) == "" then return c.fail("Goal cannot be empty. Use /goal clear to remove it.") end
              if not t.goal or current.objective ~= t.goal.objective or current.createdAt ~= t.goal.createdAt then
                return c.fail("Goal changed. Edit it again.")
              end
              apply("edit", vim.trim(value))
            end)
          end
          if current then
            local budget = type(current.tokenBudget) == "number" and current.tokenBudget or "Not set"
            local lines = {
              "Status · " .. current.status,
              ("Tokens · %d used, budget %s"):format(current.tokensUsed or 0, budget),
              ("Elapsed · %d seconds"):format(current.timeUsedSeconds or 0), "",
            }
            return c.report("Goal", vim.list_extend(lines, vim.split(current.objective, "\n", { plain = true })))
          end
          info("No goal set. Use /goal <objective> to set one.")
        else
          if verb ~= "clear" and not current then return c.fail("Goal update not confirmed") end
          info(verb == "clear" and "Goal cleared" or ("Goal updated · " .. current.status))
        end
        c.done()
      end)
    end
    if action == "clear" then
      c.confirm("Clear the goal for this thread?", function() apply("clear") end)
    elseif action == "edit" then
      apply("get")
    else
      apply(action, action == "set" and arg or nil)
    end
  end)
end

local function state(t)
  return require("codex_workbench.chat").status(t) or "Idle"
end

local function status(c)
  local t = c.thread
  account.report(t, c.request, function(limits, err)
    if not c.current() then return end
    local settings = t.thread_settings or {}
    local sandbox = settings.sandboxPolicy or settings.sandbox
    local approvals = settings.approvalPolicy
    local plan_mode = t.plan_mode
    if plan_mode == nil and type(settings.collaborationMode) == "table" then
      plan_mode = settings.collaborationMode.mode == "plan"
    end
    local lines = {
      "Project · " .. t.root,
      "Directory · " .. (settings.cwd or service.cwd(c)),
      "Thread · " .. (t.id or "New draft") .. " · " .. state(t),
      "Model · " .. threads.model_label(t),
      "Provider · " .. service.text(settings.modelProvider or t.model_provider, "Startup default"),
      "Collaboration · " .. (plan_mode and "Plan" or "Default"),
      "Approval · " .. (type(approvals) == "table" and vim.json.encode(approvals) or service.text(approvals, "Unknown")),
      "Sandbox · " .. (type(sandbox) == "table" and sandbox.type or "Unknown"),
      "",
    }
    local usage = t.token_usage
    if type(usage) == "table" and type(usage.total) == "table" then
      local total = usage.total
      lines[#lines + 1] = ("Tokens · %d total, %d input (%d cached), %d output (%d reasoning)"):format(
        total.totalTokens, total.inputTokens, total.cachedInputTokens or 0, total.outputTokens, total.reasoningOutputTokens or 0)
      if usage.last and type(usage.modelContextWindow) == "number" then
        lines[#lines + 1] = ("Last request · %d tokens, context window %d"):format(usage.last.totalTokens, usage.modelContextWindow)
      end
    else
      lines[#lines + 1] = "Tokens · No usage data yet"
    end
    if type(limits) ~= "table" then
      lines[#lines + 1] = err and "Limits · Read failed" or "Limits · Unavailable"
    else
      lines[#lines + 1] = "Limits · " .. (type(limits.planType) == "string" and limits.planType or "Current account")
      for _, key in ipairs({ "primary", "secondary" }) do
        local window = limits[key]
        if type(window) == "table" then
          local period = type(window.windowDurationMins) == "number" and (window.windowDurationMins .. " minutes") or key
          if window.windowDurationMins == 7 * 24 * 60 then period = "Weekly" end
          local reset = type(window.resetsAt) == "number" and os.date(", resets %m-%d %H:%M", window.resetsAt) or ""
          lines[#lines + 1] = ("%s · %s%% used%s"):format(period, window.usedPercent, reset)
        end
      end
    end
    c.report("Session status", lines)
  end)
end

local function processes(c)
  if not c.thread.id then return c.report("Background terminals", { "No background terminals for this thread" }) end
  service.pages(c, "thread/backgroundTerminals/list", { threadId = c.thread.id }, function(items)
    local lines = {}
    for _, item in ipairs(items) do
      lines[#lines + 1] = ("Process %s · %s"):format(item.processId, item.cwd)
      vim.list_extend(lines, vim.split(item.command, "\n", { plain = true }))
      lines[#lines + 1] = ""
    end
    if #lines == 0 then lines[1] = "No background terminals for this thread" end
    c.report("Background terminals", lines)
  end)
end

local function stop(c)
  local t = c.thread
  if not t.id then return c.fail("No background terminals for this draft") end
  c.confirm("Stop all background terminals on this thread? Use /interrupt to stop the current turn.", function()
    c.request("thread/backgroundTerminals/clean", { threadId = t.id }, function(result, err)
      if err or type(result) ~= "table" then return c.fail(err or "Terminal cleanup not confirmed") end
      info("Background terminals stopped")
      c.done()
    end)
  end)
end

local function interrupt(c)
  threads.interrupt(c.thread, function(err)
    if err then return c.fail(err) end
    info("Turn interruption requested")
    c.done()
  end)
end

local function plan(c, arg)
  local t = c.thread
  if t.busy or t.sending or t.submission then return c.fail("Turn running or awaiting confirmation. Wait for it to finish before changing modes.") end
  t.plan_mode = arg ~= "off"
  if arg ~= "" and arg ~= "off" then return c.prompt(arg) end
  info(t.plan_mode and "Plan mode enabled. Use /plan off to exit." or "Switched to default mode")
  c.done()
end

local function agents(c)
  local items = threads.opened()
  local function rank(t)
    return t.pending_label and 0 or t.busy and 1 or 2
  end
  table.sort(items, function(a, b)
    if rank(a) ~= rank(b) then return rank(a) < rank(b) end
    if a.root ~= b.root then return a.root < b.root end
    return a.id < b.id
  end)
  if #items == 0 then return c.report("Task overview", { "No connected tasks in this instance" }) end
  c.select(items, {
    prompt = "Chats in this instance · Select to open",
    format_item = function(t)
      local step = activity.latest(t)
      return ("%s · %s · %s · %s%s"):format(state(t), t.root, threads.label(t.meta), t.id:sub(-8),
        step and " · " .. step or "")
    end,
  }, function(t)
    if c.actions.open_thread(t, t.id) == false then return c.fail("Cannot open this project in the current workspace") end
    c.done()
  end)
end

-- Read a child in place. Source jumps and subsequent comments still belong to its parent.
local function subagent_details(c, child)
  local t = c.thread
  service.pages(c, "thread/turns/list", { threadId = child.id, itemsView = "full", sortDirection = "asc" }, function(turns)
    local lines, refs = { child.id, "Read only · Use gf on a location to open source. Direct agents from the main thread." }, {}
    for _, turn in ipairs(turns) do
      local snapshot = { turn_id = turn.id }
      activity.turn(snapshot, turn)
      for _, item in ipairs(turn.items or {}) do
        activity.item(snapshot, turn.id, item)
        if item.type == "agentMessage" and type(item.text) == "string" then
          vim.list_extend(lines, vim.split(item.text, "\n", { plain = true }))
        end
      end
      local detail = activity.details(snapshot, turn.id, true)
      if detail then
        for row, ref in pairs(detail.references) do refs[#lines + row] = ref end
        vim.list_extend(lines, detail.lines)
      end
    end
    local buf = c.report("Agent details", lines)
    if not buf then return end
    local header = vim.api.nvim_buf_line_count(buf) - #lines
    vim.keymap.set("n", "gf", function()
      local ref = refs[vim.api.nvim_win_get_cursor(0)[1] - header]
      if not ref then return ui.notify("No source location on this line") end
      local path = ref.path
      if not vim.startswith(path, "/") then path = vim.fs.joinpath(ref.cwd or child.cwd or t.root, path) end
      ui.open_file(path, ref.row, nil, t)
    end, { buffer = buf, desc = "Open agent source location" })
  end)
end

local function subagents(c)
  if not c.thread.id then return c.fail("No agents for this draft") end
  service.pages(c, "thread/list", {
    ancestorThreadId = c.thread.id,
    sourceKinds = { "subAgent", "subAgentThreadSpawn", "subAgentOther", "subAgentCompact", "subAgentReview" },
    sortKey = "updated_at",
  }, function(items)
    if #items == 0 then return c.report("Agent", { "No agents for this chat" }) end
    c.select(items, {
      prompt = "Agents · Select to view activity",
      format_item = function(child)
        local name = type(child.agentNickname) == "string" and child.agentNickname or threads.label(child)
        return ("%s · %s · %s"):format(child.status.type, name, child.id:sub(-8))
      end,
    }, function(child) subagent_details(c, child) end)
  end)
end

local function side(c, arg)
  local t = c.thread
  if not t.id then return c.fail("Start the main conversation first") end
  local parent = type(t.meta.attachedToThreadId) == "string" and t.meta.attachedToThreadId or t.id
  local function open(id)
    if not c.current() then return end
    if c.actions.open_side(t, id, arg ~= "" and arg or nil) == false then return c.fail("Could not open side chat") end
    c.done()
  end
  local function create()
    c.request("thread/fork", { threadId = parent, attachToSource = true, excludeTurns = true }, function(result, err)
      if err then return c.fail(err) end
      local child = type(result) == "table" and result.thread
      if type(child) ~= "table" or type(child.id) ~= "string" or child.attachedToThreadId ~= parent then
        return c.fail("Side chat owner unconfirmed. Run /side again to check.")
      end
      open(child.id)
    end)
  end
  if arg ~= "" then return create() end
  service.pages(c, "thread/list", { attachedToThreadId = parent, sortKey = "updated_at" }, function(items)
    table.insert(items, 1, { name = "New side chat" })
    if parent ~= t.id then table.insert(items, 1, { id = parent, name = "Return to main chat" }) end
    c.select(items, { prompt = "Side chat", format_item = threads.label }, function(item)
      if item.id then return open(item.id) end
      create()
    end)
  end)
end

return {
  { label = "/goal", description = "Show or set the goal for this thread", arguments = true, run = goal, options = {
    { label = "/goal edit", description = "Edit current goal" },
    { label = "/goal pause", description = "Pause goal" },
    { label = "/goal resume", description = "Resume goal" },
    { label = "/goal clear", description = "Clear goal" },
  } },
  { label = "/status", description = "Show session settings, usage and limits", run = status },
  { label = "/ps", description = "Show background terminals for this thread", run = processes },
  { label = "/stop", description = "Stop all background terminals. Use /interrupt to stop the turn.", run = stop },
  { label = "/interrupt", description = "Interrupt this turn and clear the queue", run = interrupt },
  { label = "/plan", description = "Enter plan mode with an optional task", arguments = true, run = plan, options = {
    { label = "/plan off", description = "Leave plan mode" },
  } },
  { label = "/agents", description = "View and switch tasks in this instance", run = agents },
  { label = "/subagents", description = "View agents and related source for this chat", run = subagents },
  { label = "/side", description = "Open or resume a side chat with an optional draft", arguments = true, run = side },
}
