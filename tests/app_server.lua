local settings, history, injected = {}, {}, {}
local rejected_injection
local pending_activity
local function model(id)
  return { model = id, displayName = id, defaultReasoningEffort = "low", supportedReasoningEfforts = {
    { reasoningEffort = "low", description = "Fixture low" },
    { reasoningEffort = "high", description = "Fixture high" },
  } }
end
local function write(value)
  io.stdout:write(vim.json.encode(value) .. "\n")
  io.stdout:flush()
end
for line in io.lines() do
  local request = vim.json.decode(line)
  local p = request.params or {}
  local function reply(value) write({ id = request.id, result = value }) end
  local function event(name, params) write({ method = name, params = params }) end
  if request.id == "activity-approval" and not request.method then
    assert(pending_activity and request.result.decision == "accept")
    local turn, thread = pending_activity.turn, pending_activity.thread
    pending_activity = nil
    local command = turn.items[3]
    if turn.fixture == "disconnect" then return end
    command.status, command.exitCode = "completed", 0
    event("serverRequest/resolved", { threadId = thread, requestId = request.id })
    event("thread/status/changed", { threadId = thread, status = { type = "active", activeFlags = {} } })
    event("item/commandExecution/outputDelta", { threadId = thread, turnId = turn.id,
      itemId = command.id, delta = "fixture output\n" })
    command.aggregatedOutput = "fixture output\nall checks passed\n"
    event("item/completed", { threadId = thread, turnId = turn.id, item = command })
    local patch = { type = "fileChange", id = turn.id .. "-edits", status = "completed",
      changes = { { path = "file.lua" }, { path = "file.lua" } } }
    local response = { type = "agentMessage", id = turn.id .. "-answer", text = "## 验证\n\n检查已完成。" }
    turn.items[#turn.items + 1] = patch
    turn.items[#turn.items + 1] = response
    event("item/completed", { threadId = thread, turnId = turn.id, item = patch })
    event("item/completed", { threadId = thread, turnId = turn.id, item = response })
    turn.status, turn.durationMs = turn.fixture or "completed", 42000
    event("turn/completed", { threadId = thread, turn = turn })
  elseif request.method == "initialize" then
    reply({})
  elseif request.method == "config/read" then
    reply({ config = { model = "fixture-alpha", model_provider = vim.NIL, model_reasoning_effort = "high" } })
  elseif request.method == "account/rateLimits/read" then
    assert(p.excludeResetCreditDetails and (not p.threadId or settings[p.threadId]))
    local used = vim.fs.basename(vim.uv.cwd()) == "B" and 72 or 24
    reply({ rateLimits = { primary = { usedPercent = 18, windowDurationMins = 300 },
      secondary = { usedPercent = used, windowDurationMins = 10080, resetsAt = os.time() + 7200 } } })
  elseif request.method == "model/list" then
    if p.cursor then
      assert(p.cursor == "page-2")
      reply({ data = { model("fixture-alpha"), model("fixture-beta") } })
    else
      reply({ data = { model("fixture-alpha") }, nextCursor = "page-2" })
    end
  elseif request.method == "thread/start" or request.method == "thread/resume" then
    local id = p.threadId or "thread-test"
    if not p.threadId and vim.env.HARNESS_MULTI == "1" then
      id = vim.fs.basename(vim.uv.cwd()) .. tostring(vim.tbl_count(settings) + 1)
    end
    settings[id] = settings[id] or { model = p.model or "fixture-alpha", effort = p.config and p.config.model_reasoning_effort or "high" }
    history[id] = history[id] or {}
    reply({ model = settings[id].model, reasoningEffort = settings[id].effort, modelProvider = "openai",
      thread = { id = id, cwd = p.cwd or vim.uv.cwd(), name = "Fixture", turns = {} } })
  elseif request.method == "thread/name/set" then
    assert(settings[p.threadId])
    event("thread/name/updated", { threadId = p.threadId, threadName = p.name })
    reply({})
  elseif request.method == "thread/backgroundTerminals/clean" then
    assert(settings[p.threadId])
    reply({})
  elseif request.method == "thread/settings/update" then
    assert(settings[p.threadId])
    settings[p.threadId] = { model = p.model, effort = p.effort }
    event("thread/settings/updated", { threadId = p.threadId, threadSettings = settings[p.threadId] })
    reply({})
  elseif request.method == "turn/interrupt" then
    local hold = assert(pending_activity)
    assert(p.threadId == hold.thread and p.turnId == hold.turn.id)
    pending_activity, hold.turn.status = nil, "interrupted"
    reply({})
    event("turn/completed", { threadId = p.threadId, turn = hold.turn })
  elseif request.method == "turn/steer" then
    local hold = assert(pending_activity)
    assert(p.threadId == hold.thread and p.expectedTurnId == hold.turn.id)
    if hold.turn.items[2] and hold.turn.items[2].id == "q1" then
      local payload = vim.json.decode(vim.split(p.input[1].text, "\n")[2])
      assert(payload[1].answer == "two" and payload[1].questionItemId == '["request_user_input_async","q1",0]')
    end
    local item = { id = "steered", type = "userMessage", clientId = p.clientUserMessageId, content = p.input }
    table.insert(hold.turn.items, item)
    event("item/completed", { threadId = hold.thread, turnId = hold.turn.id, item = item })
    reply({ turnId = hold.turn.id })
  elseif request.method == "turn/start" then
    local text = p.input[1].text
    if text == "reconcile this" then
      assert(settings[p.threadId].model == "fixture-alpha" and settings[p.threadId].effort == "high")
    end
    local turn = { id = p.clientUserMessageId, status = "completed", items = {
      { id = "input:" .. p.clientUserMessageId, type = "userMessage", clientId = p.clientUserMessageId, content = p.input },
    } }
    table.insert(history[p.threadId], turn)
    if text == "activity" then
      event("account/rateLimits/updated", { rateLimits = {
        primary = { usedPercent = 25, windowDurationMins = 10080 }, secondary = vim.NIL } })
      event("thread/tokenUsage/updated", { threadId = p.threadId, turnId = turn.id,
        tokenUsage = { total = { totalTokens = 12345, inputTokens = 12000, outputTokens = 345 },
          last = { totalTokens = 7200 }, modelContextWindow = 256000 } })
    elseif vim.env.HARNESS_MULTI == "1" then
      event("thread/tokenUsage/updated", { threadId = p.threadId, turnId = turn.id,
        tokenUsage = { last = { totalTokens = p.threadId == "B1" and 36000 or 72000 }, modelContextWindow = 256000 } })
    end
    if text == "async question" then
      assert(p.collaborationMode.mode == "plan")
      turn.status = "inProgress"
      event("turn/started", { threadId = p.threadId, turn = turn })
      reply({ turn = turn })
      turn.items[2] = { type = "agentMessage", id = "q1", delivery = "async", text = "Which file?",
        questions = { { title = "Which file?", options = { "one", "two" } } } }
      pending_activity = { thread = p.threadId, turn = turn }
      event("item/completed", { threadId = p.threadId, turnId = turn.id, item = turn.items[2] })
    elseif text == "stream" then
      event("turn/started", { threadId = p.threadId, turn = { id = turn.id } })
      reply({ turn = turn })
      local item_id = "response:" .. turn.id
      event("item/agentMessage/delta", { threadId = p.threadId, turnId = turn.id, itemId = item_id, delta = "first" })
      vim.wait(250)
      event("item/agentMessage/delta", { threadId = p.threadId, turnId = turn.id, itemId = item_id, delta = " second" })
      turn.items[2] = { id = item_id, type = "agentMessage", text = "first second" }
      if vim.env.HARNESS_STAGE == "save" and p.threadId == "B1" then
        vim.fn.writefile({ vim.json.encode(history.B1) }, vim.env.HARNESS_OUTPUT .. "/restore-turns.json")
      end
      event("item/completed", { threadId = p.threadId, turnId = turn.id, item = turn.items[2] })
      event("turn/completed", { threadId = p.threadId, turn = turn })
    elseif text == "activity" or text:match("^hold%-%a+$") then
      turn.fixture = text:match("^hold%-(%a+)$")
      turn.status = "inProgress"
      event("turn/started", { threadId = p.threadId, turn = turn })
      reply({ turn = turn })
      local function report(item, method)
        event("item/" .. method, { threadId = p.threadId, turnId = turn.id, item = item })
      end
      local explore = { type = "commandExecution", id = turn.id .. "-explore", status = "completed",
        command = "rg fixture file.lua",
        commandActions = { { type = "search", query = "fixture", path = "." }, { type = "read", path = "file.lua" } } }
      local command = { type = "commandExecution", id = turn.id .. "-run", status = "inProgress",
        command = "smoke test", cwd = vim.uv.cwd(), commandActions = { { type = "unknown" } } }
      turn.items[#turn.items + 1] = explore
      turn.items[#turn.items + 1] = command
      report(explore, "completed")
      report(command, "started")
      vim.wait(280)
      write({ id = "activity-approval", method = "item/commandExecution/requestApproval",
        params = { threadId = p.threadId, turnId = turn.id, itemId = command.id, command = command.command } })
      event("thread/status/changed", { threadId = p.threadId,
        status = { type = "active", activeFlags = { "waitingOnApproval" } } })
      pending_activity = { thread = p.threadId, turn = turn }
    elseif text ~= "reconcile this" and text ~= "replace draft before confirmation" then
      local err = text == "fail" and { message = "workspace routing discovery failed" } or nil
      turn.error = err
      if err then turn.status = "failed" end
      if text == "interrupt fixture" then turn.status = "interrupted" end
      event("turn/started", { threadId = p.threadId, turn = { id = turn.id } })
      event("item/completed", { threadId = p.threadId, turnId = turn.id, item = turn.items[1] })
      event("turn/completed", { threadId = p.threadId, turn = turn })
      reply({ turn = turn })
    end
  elseif request.method == "thread/turns/list" then
    if vim.env.HARNESS_STAGE == "load" and p.threadId == "B1" then
      history.B1 = vim.json.decode(vim.fn.readfile(vim.env.HARNESS_OUTPUT .. "/restore-turns.json")[1])
    end
    reply({ data = history[p.threadId] or {} })
  elseif request.method == "thread/revert" then
    local original, retained = history[p.threadId], {}
    local found
    for _, turn in ipairs(original) do
      if turn.id == p.beforeTurnId then found = true; break end
      retained[#retained + 1] = turn
    end
    assert(found, "revert used a stale boundary")
    history[p.threadId] = retained
    reply({ thread = { id = p.threadId, cwd = vim.uv.cwd() } })
  elseif request.method == "thread/inject_items" then
    assert(#history[p.threadId] == 1 and history[p.threadId][1].items[1].content[1].text == "first")
    assert(#p.items == 2 and p.items[2].role == "assistant" and p.items[2].content[1].text == "custom second")
    if not rejected_injection then
      rejected_injection = true
      write({ id = request.id, error = { code = -32000, message = "fixture rejects once" } })
    else
      assert(not injected[p.threadId], "duplicate injection")
      vim.wait(180)
      injected[p.threadId] = p.items
      reply({})
    end
  end
end
