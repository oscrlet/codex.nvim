local M = {}

local results = { completed = "Completed", interrupted = "Interrupted", failed = "Failed" }
local explorations = { read = "Read", search = "Search", listFiles = "List files" }
local item_states = { inProgress = "In progress", completed = "Completed", failed = "Failed", declined = "Declined",
  interrupted = "Interrupted", started = "Started", interacted = "Interacted" }
local agent_states = { pendingInit = "Starting", running = "Running", completed = "Completed", errored = "Failed",
  interrupted = "Interrupted", shutdown = "Closed", notFound = "Not found" }
local agent_tools = { spawnAgent = "Start", sendInput = "Send", resumeAgent = "Resume", wait = "Wait",
  closeAgent = "Close", sendMessage = "Message", followupTask = "Follow up", interruptAgent = "Interrupt", listAgents = "List" }
local output_limit = 64 * 1024

local function brief(value)
  if type(value) ~= "string" then return "" end
  local clean = vim.trim(value:gsub("%c", " "))
  return vim.fn.strchars(clean) > 48 and vim.fn.strcharpart(clean, 0, 47) .. "…" or clean
end

local function seconds(ms)
  if type(ms) == "number" and ms >= 0 then return ("%ds"):format(math.floor(ms / 1000 + 0.5)) end
end

local function elapsed(entry)
  if entry.duration then return seconds(entry.duration) end
  if entry.started and not entry.disconnected and not results[entry.status] then
    return seconds(math.max(0, os.time() - entry.started) * 1000)
  end
end

local function set_output(record, text, truncated)
  local start = #text - output_limit + 1
  if start > 1 then
    -- Discard trailing bytes of the first character when trimming UTF-8.
    while text:byte(start) and text:byte(start) >= 128 and text:byte(start) < 192 do start = start + 1 end
    record.output, record.truncated = text:sub(start), true
  else
    record.output, record.truncated = text, truncated
  end
end

local function get(t, id)
  if type(id) ~= "string" then return end
  t.activity = t.activity or {}
  if not t.activity[id] then
    t.activity[id] = { items = {}, order = {} }
  end
  return t.activity[id]
end

function M.turn(t, turn)
  local entry = get(t, turn.id)
  if not entry then return end
  if results[turn.status] or not results[entry.status] then
    entry.status = turn.status or entry.status
    entry.disconnected = nil
  end
  if type(turn.durationMs) == "number" and turn.durationMs >= 0 then
    entry.duration = turn.durationMs
  end
  if type(turn.startedAt) == "number" then entry.started = turn.startedAt
  elseif turn.status == "inProgress" and not entry.started then entry.started = os.time() end
  t.activity_dirty = true
end

local function agents(item)
  if item.type == "subAgentActivity" then
    if type(item.agentThreadId) ~= "string" then return {} end
    local path = type(item.agentPath) == "string" and item.agentPath or nil
    local name = path and brief(path:match("[^/]+$")) or ""
    return { { id = item.agentThreadId, name = name ~= "" and name or item.agentThreadId:sub(-8),
      path = path, status = item.kind, state = item_states[item.kind] } }
  end
  local targets = {}
  for _, id in ipairs(item.receiverThreadIds or {}) do targets[id] = true end
  for id in pairs(item.agentsStates or {}) do targets[id] = true end
  local result = {}
  local ids = vim.tbl_keys(targets)
  table.sort(ids)
  for _, id in ipairs(ids) do
    local info = (item.agentsStates or {})[id] or {}
    result[#result + 1] = { id = id, name = id:sub(-8), status = info.status,
      state = agent_states[info.status], message = brief(info.message) }
  end
  return result
end

-- A fileChange owns its own diff. Never borrow the (potentially newer) turn patch.
-- Keep the first hunk bounded even when restoring a thread with large generated files.
local function preview(diff)
  local old, new = diff:match("@@ %-(%d+)[^ ]* %+(%d+)[^ ]* @@[^\n]*\n")
  if not old then return end
  old, new = tonumber(old), tonumber(new)
  local rows, inside = { start = new }, false
  for line in diff:gmatch("[^\n]+") do
    if inside then
      local op = line:sub(1, 1)
      if op ~= "+" and op ~= "-" and op ~= " " then break end
      local nr = op == "-" and old or new
      rows[#rows + 1] = {
        text = ("    %4d  %s"):format(nr, vim.fn.strcharpart(line, 0, 96):gsub("%c", " ")),
        row = op ~= "-" and new or nil,
        group = op == "+" and "DiffAdd" or op == "-" and "DiffDelete" or "MdPreviewCode",
      }
      if op ~= "-" then new = new + 1 end
      if op ~= "+" then old = old + 1 end
      if #rows == 6 then break end
    elseif line:match("^@@ ") then
      inside = true
    end
  end
  if #rows > 0 then return rows end
end

function M.item(t, turn_id, item)
  if type(item.id) ~= "string" or item.source == "userShell" then return end
  local entry = get(t, turn_id)
  if not entry then return end
  local previous = entry.items[item.id]
  if previous and previous.status ~= "inProgress" and item.status == "inProgress" then return end
  -- The first notification fixes the event's place, even if its result arrives after more prose.
  local anchor = t.messages and t.messages[#t.messages]
  local record = { status = item.status or item.kind, type = item.type }
  if previous then record.after = previous.after
  elseif anchor and anchor.turn_id == turn_id then record.after = anchor.id end
  record.state = item_states[record.status]
  record.elapsed = seconds(item.durationMs)
  if not record.elapsed and type(item.startedAtMs) == "number" and type(item.completedAtMs) == "number" then
    record.elapsed = seconds(item.completedAtMs - item.startedAtMs)
  end
  if item.type == "commandExecution" then
    local actions = item.commandActions or {}
    if #actions > 0 and vim.iter(actions):all(function(action) return explorations[action.type] end) then
      record.explored = #actions
    end
    record.actions = actions
    record.command = type(item.command) == "string" and item.command or nil
    record.verb, record.subject = record.explored and "Explore" or "Run", brief(record.command)
    if record.explored then
      local action = actions[1]
      local name = brief(action.type == "search" and action.query or action.path)
      if name ~= "" then record.subject = name end
    end
    record.cwd = type(item.cwd) == "string" and item.cwd or nil
    if type(item.aggregatedOutput) == "string" then
      set_output(record, item.aggregatedOutput)
    elseif previous then
      record.output, record.truncated = previous.output, previous.truncated
    end
    record.exit_code = item.exitCode
  elseif item.type == "fileChange" then
    local seen = {}
    record.paths = {}
    for _, change in ipairs(item.changes or {}) do
      if type(change.path) == "string" and not seen[change.path] then
        seen[change.path] = true
        record.paths[#record.paths + 1] = change.path
        if #record.paths == 1 and type(change.diff) == "string" then
          record.preview = preview(change.diff)
        end
      end
    end
    record.verb, record.subject = "Edit", brief(record.paths[1])
  elseif item.type == "collabAgentToolCall" or item.type == "subAgentActivity" then
    record.agents = agents(item)
    record.verb = "Agent"
    record.subject = vim.trim((agent_tools[item.tool] or "") .. " " .. (record.agents[1] and record.agents[1].name or ""))
  else
    return
  end
  if not previous then entry.order[#entry.order + 1] = item.id end
  entry.items[item.id] = record
  t.activity_dirty = true
end

function M.latest(t)
  local id = t.turn_id or (t.turns and t.turns[#t.turns])
  local entry = t.activity and t.activity[id]
  if not entry then return end
  local item = entry.items[entry.order[#entry.order]]
  if item then return vim.trim(item.verb .. " " .. item.subject), elapsed(entry) end
  return nil, elapsed(entry)
end

function M.output(t, turn_id, item_id, delta)
  local entry = t.activity and t.activity[turn_id]
  local record = entry and entry.items[item_id]
  if not record or record.status ~= "inProgress" or type(delta) ~= "string" then return false end
  set_output(record, (record.output or "") .. delta, record.truncated)
  t.activity_dirty = true
  return true
end

function M.thread_status(t, status)
  t.activity_dirty = true
  t.activity_wait = nil
  if type(status) ~= "table" or status.type ~= "active" then return end
  local flags = status.activeFlags or {}
  if vim.list_contains(flags, "waitingOnApproval") then
    t.activity_wait = "Approval needed"
  elseif vim.list_contains(flags, "waitingOnUserInput") then
    t.activity_wait = "Input needed"
  end
end

function M.disconnect(t)
  local entry = t.activity and t.activity[t.turn_id]
  if entry then entry.disconnected = true end
  t.activity_wait = nil
  t.activity_dirty = true
end

function M.retain(t, turns)
  if not t.activity then return end
  local keep = {}
  for _, id in ipairs(turns) do keep[id] = true end
  for id in pairs(t.activity) do
    if not keep[id] then
      t.activity[id] = nil
      t.activity_dirty = true
    end
  end
end

function M.label(t, id)
  local entry = t.activity and t.activity[id]
  if not entry then return end
  local result = results[entry.status]
  local label, detail, highlight
  if result then
    label = result
    highlight = entry.status == "failed" and "WorkbenchStateDanger" or "Comment"
    detail = elapsed(entry)
  elseif entry.disconnected then
    label, highlight = "Disconnected · Outcome unknown", "WorkbenchStateAttention"
  elseif id == t.turn_id then
    local waiting = t.approval_turn_id == id and (t.pending_label or "Approval needed") or t.activity_wait
    label = waiting or "Running"
    highlight = waiting and "WorkbenchStateAttention" or "Comment"
    if not waiting then
      for index = #entry.order, 1, -1 do
        local item = entry.items[entry.order[index]]
        if item.status == "inProgress" then
          if item.agents then
            detail = vim.trim("Agent " .. item.subject)
          elseif item.type == "fileChange" then
            detail = "Applying changes"
          elseif item.explored then
            detail = "Explore"
          else
            detail = item.subject ~= "" and item.subject or "Command"
          end
          break
        end
      end
    end
  else
    return
  end

  local parts = { label, detail }
  if not result and not entry.disconnected then
    parts[#parts + 1] = elapsed(entry)
    return table.concat(parts, " · "), highlight
  end
  local explored, ran, paths, children = 0, 0, {}, {}
  for _, item in pairs(entry.items) do
    if item.agents then
      for _, agent in ipairs(item.agents) do children[agent.id] = true end
    elseif item.type == "fileChange" then
      if item.status == "completed" then
        for _, path in ipairs(item.paths) do paths[path] = true end
      end
    elseif item.status == "completed" or (item.status == "failed" and type(item.exit_code) == "number") then
      if item.explored then explored = explored + item.explored else ran = ran + 1 end
    end
  end
  if explored > 0 then parts[#parts + 1] = ("Explored %d"):format(explored) end
  if ran > 0 then parts[#parts + 1] = ("Ran %d"):format(ran) end
  local edited = vim.tbl_count(paths)
  if edited > 0 then parts[#parts + 1] = ("Edited %d"):format(edited) end
  if next(children) then parts[#parts + 1] = ("Agents %d"):format(vim.tbl_count(children)) end
  return table.concat(parts, " · "), highlight
end

local function add_text(lines, value)
  if type(value) == "string" and value ~= "" then
    local clean = value:gsub("\r\n", "\n"):gsub("\r", "\n"):gsub("\027%[[0-?]*[ -/]*[@-~]", "")
    vim.list_extend(lines, vim.split(clean, "\n", { plain = true }))
  end
end

local function answer_excerpt(t, id)
  for i = #(t.messages or {}), 1, -1 do
    local msg = t.messages[i]
    if msg.turn_id == id and (msg.role == "Codex" or msg.role == "计划") then
      local excerpt = brief(msg.text)
      if excerpt ~= "" then return excerpt end
    end
  end
  if not vim.list_contains(t.turns or {}, id) then
    return "Result no longer in local history · " .. id:sub(-8)
  end
end

function M.details(t, id, include_output, reviewable)
  local summary, summary_highlight = M.label(t, id)
  -- An answer can survive a restore without its tool records.
  if not summary and reviewable then summary, summary_highlight = "Completed", "Comment" end
  if not summary then return end
  local entry = t.activity and t.activity[id] or { order = {} }
  local lines, highlights, references = {}, {}, {}
  local function add(text, group, surface)
    local first = #lines + 1
    add_text(lines, text)
    if group or surface then
      for row = first, #lines do
        highlights[#highlights + 1] = { row = row, group = group, surface = surface }
      end
    end
  end

  local review_row
  add(summary, summary_highlight == "Comment" and "WorkbenchTextPrimary" or summary_highlight)
  if reviewable then
    local excerpt = #entry.order == 0 and answer_excerpt(t, id)
    if excerpt then add(excerpt, "WorkbenchTextSecondary") end
    add("Mark reviewed", "WorkbenchAccentFocus")
    review_row = #lines
  elseif #entry.order == 0 then
    lines[#lines + 1] = ""
    add("No tool activity yet.", "Comment")
  end

  for index, item_id in ipairs(entry.order) do
    local item = entry.items[item_id]
    local title = item.agents and "Agent" or item.type == "fileChange" and "File changes" or (item.explored and "Explore" or "Command")
    if include_output or (index == 1 and not review_row) then lines[#lines + 1] = "" end
    -- The summary already counts successful actions. Preserve their timing
    -- and flag a non-zero exit even if the provider called it completed.
    local status = item.status ~= "completed" and item.state or nil
    if item.elapsed then status = status and (status .. " · " .. item.elapsed) or item.elapsed end
    local nonzero = type(item.exit_code) == "number" and item.exit_code ~= 0
    if nonzero then
      status = (status and status .. " · " or "") .. ("Exit %d"):format(item.exit_code)
    end
    lines[#lines + 1] = title .. (status and " · " .. status or "")
    highlights[#highlights + 1] = { row = #lines, end_col = #title, group = "WorkbenchAccentContext" }
    if status then
      local group = (item.status == "failed" or nonzero) and "WorkbenchStateDanger" or "WorkbenchTextMuted"
      highlights[#highlights + 1] = { row = #lines, col = #title, group = group }
    end
    if item.agents then
      for _, agent in ipairs(item.agents) do
        add("  " .. (agent.path or agent.name) .. (agent.state and " · " .. agent.state or ""), "WorkbenchTextSecondary")
        if agent.message and agent.message ~= "" then add("  " .. agent.message, "Comment") end
      end
    elseif item.type == "fileChange" then
      for index, path in ipairs(item.paths) do
        add("  " .. path, "WorkbenchTextPrimary")
        local preview = index == 1 and item.preview
        references[#lines] = { path = path, row = preview and preview.start or 1 }
        if include_output then
          for _, patch in ipairs(preview or {}) do
            add(patch.text, patch.group)
            if patch.row then references[#lines] = { path = path, row = patch.row } end
          end
        end
      end
    else
      if item.command then add("  " .. item.command, "WorkbenchTextPrimary") end
      if include_output and item.cwd then add("Directory  " .. item.cwd, "Comment") end
      for _, action in ipairs(item.actions) do
        local verb = explorations[action.type]
        local parts = {}
        if type(action.query) == "string" then parts[#parts + 1] = action.query end
        if type(action.path) == "string" then parts[#parts + 1] = action.path
        elseif type(action.name) == "string" then parts[#parts + 1] = action.name end
        if verb then add("    " .. vim.trim(verb .. " " .. table.concat(parts, " · ")), "WorkbenchTextMuted") end
        if action.type == "read" and type(action.path) == "string" then
          references[#lines] = { path = action.path, cwd = item.cwd, row = 1 }
        end
      end
      if include_output and item.output and item.output ~= "" then
        add(item.truncated and "Output · Last 64 KiB" or "Output", "Comment")
        add(item.output, "WorkbenchTextSecondary", "MdPreviewCode")
      end
    end
  end
  return { lines = lines, highlights = highlights, references = references, review_row = review_row }
end

return M
