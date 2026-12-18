local M = {}
local activity = require("codex_workbench.activity")
local scope = require("codex_workbench.scope")
local rpc = require("codex_workbench.rpc")
local turns = require("agent_codex.turn")
local usage = require("codex_workbench.usage")
local review = require("codex_workbench.review")
local projects = {}
local stopping = false
local requests = require("codex_workbench.requests")
local options, launch
local changed, refresh_status

function M.model_label(t)
  local model = usage.model(t)
  return (model.model or "Startup default") .. (model.effort and " · " .. model.effort or "")
end

local function update_model(t, model, effort)
  if type(model) == "string" and model ~= "" then
    t.model = model
    t.effort = type(effort) == "string" and effort or nil
  end
end

function M.title(meta)
  for _, value in ipairs({ meta.name or false, meta.preview or false }) do
    if type(value) == "string" and vim.trim(value) ~= "" then return vim.trim(value):gsub("%s+", " ") end
  end
end

function M.label(meta)
  return M.title(meta) or (type(meta.id) == "string" and meta.id:sub(-8) or "New thread")
end

local function project(root)
  if projects[root] then return projects[root] end
  local p = { root = root, threads = {} }
  projects[root] = p
  return p
end

local function thread(p, id)
  if not p.threads[id] then
    p.threads[id] = { id = id, root = p.root, meta = { id = id }, messages = {}, by_item = {}, contexts = {} }
  end
  return p.threads[id]
end

local function remember_turn(t, id)
  t.turns = t.turns or {}
  if type(id) == "string" and not vim.list_contains(t.turns, id) then t.turns[#t.turns + 1] = id end
end

local function message(t, id, role, content, append, turn_id)
  if not id or type(content) ~= "string" then return end
  local item = t.by_item[id]
  if not item then
    item = { id = id, role = role, text = "" }
    t.messages[#t.messages + 1] = item
    t.by_item[id] = item
  end
  item.turn_id = turn_id or item.turn_id
  item.text = append and item.text .. content or content
end

local function user_id(item)
  return type(item.clientId) == "string" and "user:" .. item.clientId or item.id
end

local function failure(t, turn)
  local detail = type(turn.error) == "table" and turn.error.message or nil
  if type(detail) ~= "string" then return end
  if detail:find("workspace routing discovery failed", 1, true) then
    detail = detail .. "\nCheck the Codex App Server HTTPS proxy setting (NVIM_CODEX_HTTPS_PROXY)."
  end
  message(t, "failure:" .. turn.id, "错误", "Generation failed · " .. detail, false, turn.id)
  local submitted = t.sent and t.sent[turn.id]
  if submitted then t.retry = { text = submitted.text, contexts = submitted.contexts } end
end

local function accept(t, request, turn_id, started_at)
  if not request or t.submission ~= request or type(turn_id) ~= "string" then return end
  if request.steer and request.steer ~= turn_id then return end
  remember_turn(t, turn_id)
  if not request.steer and t.changes and t.changes.turn_id ~= turn_id then t.changes = nil end
  t.submission, t.sending, t.error = nil, false, nil
  t.sent = t.sent or {}
  if not request.steer then t.sent[turn_id] = { text = request.text, contexts = request.contexts } end
  if not t.by_item["user:" .. request.id] then
    message(t, "user:" .. request.id, "你", requests.readable(request.input), false, turn_id)
  end
  if request.steer then
    changed(t)
    return request.callback()
  end
  local finished = t.finished and t.finished[turn_id]
  if finished then
    if t.turn_id == turn_id then t.turn_id, t.busy = nil, false end
    failure(t, finished)
  else
    t.turn_id, t.busy = turn_id, true
    review.begin(t, turn_id)
    if options.inline_activity then activity.turn(t, { id = turn_id, status = "inProgress", startedAt = started_at }) end
  end
  changed(t)
  request.callback()
end

function M.visible_message(item)
  if item.type == "agentMessage" then return item.text or "", false end
  if item.type == "userMessage" then
    local parts = {}
    for _, input in ipairs(item.content or {}) do
      parts[#parts + 1] = input.type == "text" and input.text or ("[" .. input.type .. "]")
    end
    return requests.readable(table.concat(parts, "\n")), true
  end
end

local function ingest(t, item, turn_id, started)
  if type(item) ~= "table" then return end
  if item.type == "commandExecution" or item.type == "fileChange"
      or item.type == "collabAgentToolCall" or item.type == "subAgentActivity" then
    if options.inline_activity then
      remember_turn(t, turn_id)
      activity.item(t, turn_id, item)
      return true
    end
    return
  end
  if started and item.type ~= "userMessage" then return end
  remember_turn(t, turn_id)
  if item.type == "agentMessage" then
    message(t, item.id, "Codex", M.visible_message(item), false, turn_id)
  elseif item.type == "userMessage" then
    message(t, user_id(item), "你", M.visible_message(item), false, turn_id)
    if t.submission and item.clientId == t.submission.id then accept(t, t.submission, turn_id) end
  elseif item.type == "exitedReviewMode" and type(item.review) == "string" then
    message(t, item.id, "Codex", item.review, false, turn_id)
  elseif item.type == "plan" then
    message(t, item.id, "计划", item.text or "", false, turn_id)
  end
  return true
end

-- A live completion and a successful reconciliation of a local submission
-- are the two paths to a new result. Merely replaying history is separate.
local function completed(t, turn)
  remember_turn(t, turn.id)
  t.finished = t.finished or {}
  local first = not t.finished[turn.id]
  t.finished[turn.id] = { id = turn.id, error = turn.error }
  if options.inline_activity then activity.turn(t, turn) end
  for _, item in ipairs(turn.items or {}) do ingest(t, item, turn.id) end
  if first and options.inline_activity then review.completed(t, turn) end
end

local function on_event(p, method, params, request_id, client)
  if request_id ~= nil then
    return requests.push(p.threads[params.threadId], method, params, request_id, client, changed)
  end
  if method == "account/rateLimits/updated" then
    return usage.updated(p, params.rateLimits)
  elseif method == "account/updated" then
    usage.clear(p)
    if refresh_status then refresh_status() end
    return
  end
  if method == "serverRequest/resolved" then
    return requests.invalidate(client, function(entry) return entry.id == params.requestId end)
  end
  local t = p.threads[params.threadId]
  if method == "thread/name/updated" then
    return require("codex_workbench.slash.sessions").renamed(t, params, p.root)
  end
  if method == "warning" or method == "configWarning" or method == "guardianWarning" then
    local message_text = params.message or params.summary
    if type(message_text) ~= "string" then return end
    local owner = t or p
    owner.warnings = owner.warnings or {}
    table.insert(owner.warnings, message_text)
    if #owner.warnings > 50 then table.remove(owner.warnings, 1) end
    return
  elseif method == "mcpServer/oauthLogin/completed" then
    return vim.notify(params.success and "MCP sign-in successful" or "MCP sign-in failed")
  elseif method == "externalAgentConfig/import/completed" then
    local ok = type(params.itemTypeResults) == "table" and #params.itemTypeResults > 0
    for _, result in ipairs(params.itemTypeResults or {}) do
      if #(result.failures or {}) > 0 then ok = false end
    end
    return vim.notify(ok and "Imported external settings" or "Some external settings could not be imported")
  end
  if not t then return end
  if method == "item/agentMessage/delta" then
    remember_turn(t, params.turnId)
    message(t, params.itemId, "Codex", params.delta, true, params.turnId)
  elseif method == "item/commandExecution/outputDelta" and options.inline_activity then
    if not activity.output(t, params.turnId, params.itemId, params.delta) then return end
  elseif method == "item/completed" or method == "item/started" then
    local started = method == "item/started"
    if not ingest(t, params.item, params.turnId, started) and started then return end
    if not started and params.item.type == "agentMessage" then
      requests.message(t, params.item, params.turnId, client, changed, function(text, finish)
        if not t.busy or t.turn_id ~= params.turnId or not t.loaded then return finish(false) end
        M.send(t, text, function(err) finish(not err) end, text, {}, params.turnId)
      end)
    end
  elseif method == "turn/started" then
    if t.finished and t.finished[params.turn.id] then return end
    if t.queued and t.queued.turn ~= params.turn.id then t.queued = nil end
    remember_turn(t, params.turn.id)
    t.busy, t.turn_id, t.error = true, params.turn.id, nil
    review.begin(t, params.turn.id)
    if t.operation then
      t.owned_operation, t.operation, t.sending = t.turn_id, nil, false
    end
    if options.inline_activity then
      activity.turn(t, { id = params.turn.id, status = "inProgress", startedAt = params.turn.startedAt })
    end
    if t.changes and t.changes.turn_id ~= t.turn_id then t.changes = nil end
  elseif method == "turn/completed" then
    local turn = params.turn
    completed(t, turn)
    if t.turn_id == turn.id then t.busy, t.turn_id, t.activity_wait = false, nil, nil end
    if t.owned_operation == turn.id then t.owned_operation = nil end
    failure(t, turn)
    M.watch_status(t)
    local queued = t.queued
    if queued and queued.turn == turn.id then
      t.queued = nil
      if turn.status == "completed" and (not turn.error or turn.error == vim.NIL) and not t.busy then
        -- A saved draft is consumed only after the follow-up itself is acknowledged.
        queued.submit()
      end
    end
    requests.invalidate(client, function(entry) return entry.thread == t and entry.turn_id == turn.id end)
  elseif method == "turn/diff/updated" then
    -- A late update may follow completion, but must never displace a newer turn.
    local current = t.turn_id or (t.turns and t.turns[#t.turns])
    if not current or params.turnId ~= current or type(params.diff) ~= "string" then return end
    t.changes = { turn_id = current, diff = params.diff }
  elseif method == "thread/status/changed" and options.inline_activity then
    activity.thread_status(t, params.status)
  elseif method == "thread/goal/updated" then
    t.goal = params.goal
  elseif method == "thread/goal/cleared" then
    t.goal = nil
  elseif method == "thread/settings/updated" and type(params.threadSettings) == "table" then
    t.thread_settings = params.threadSettings
    local provider = params.threadSettings.modelProvider
    if type(provider) == "string" and provider ~= t.model_provider then
      t.model_provider = provider
      M.watch_status(t)
    end
    update_model(t, params.threadSettings.model, params.threadSettings.effort)
  elseif method == "thread/tokenUsage/updated" then
    t.token_usage, t.token_usage_model = params.tokenUsage, t.model
  else
    return
  end
  changed(t)
end

function M.launch(root, purpose, action)
  local resolve = project(root).launch or launch or require("codex_workbench.launch").new({})
  return resolve(purpose, action)
end

local function for_root(root)
  local p = project(root)
  if not p.client then
    -- Existing clients retain their original launcher across setup calls.
    p.launch = launch
    p.client = rpc.new({
      cwd = root, launch = p.launch, timeout = options.timeout,
      fast_exit = options.fast_exit,
      on_message = function(...) on_event(p, ...) end,
      on_disconnect = function(reason, generation)
        usage.clear(p)
        requests.invalidate(p.client, function(entry) return entry.generation == generation end)
        for _, t in pairs(p.threads) do
          if t.loaded or t.busy or t.sending then
            if options.inline_activity then activity.disconnect(t) end
            t.queued, t.operation, t.owned_operation = nil, nil, nil
            t.loaded, t.busy, t.turn_id, t.sending = false, false, nil, false
            t.error = reason
            changed(t)
          end
        end
      end,
    })
  end
  return p
end

function M.watch_status(t)
  if not refresh_status or stopping or t.retired then return end
  if t.id and not t.loaded then return end
  usage.watch(for_root(t.root), t)
end

function M.request(t, method, params, callback)
  return for_root(t.root).client.request(method, params, callback)
end

function M.opened()
  local items = {}
  for _, p in pairs(projects) do
    for _, t in pairs(p.threads) do
      if not t.retired and (t.loaded or t.busy or t.pending_label) then items[#items + 1] = t end
    end
  end
  return items
end

function M.warnings(t)
  return vim.list_extend(vim.list_extend({}, project(t.root).warnings or {}), t.warnings or {})
end

function M.get(root, id)
  if id then return thread(project(root), id) end
end

function M.lookup(root, id)
  local p = projects[root]
  return p and p.threads[id]
end

function M.list(root, cursor, callback, roots)
  local p = for_root(root)
  p.client.request("thread/list", { cwd = roots or root, cursor = cursor, limit = 100, sortKey = "updated_at" }, function(result, err)
    if err or type(result) ~= "table" or not vim.islist(result.data) then
      return callback(nil, err or "Invalid Codex thread list response")
    end
    for _, meta in ipairs(result.data) do
      if type(meta) ~= "table" or type(meta.id) ~= "string" or type(meta.cwd) ~= "string" then
        return callback(nil, "Invalid Codex thread summary")
      end
      local known = p.threads[meta.id]
      if meta.cwd == root and known and not known.loaded and type(known.meta.name) ~= "string" then known.meta = meta end
    end
    callback(result.data, nil, type(result.nextCursor) == "string" and result.nextCursor or nil)
  end)
end

function M.models(t, callback)
  local p = for_root(t.root)
  local provider = t.model_provider or ""
  p.catalogs = p.catalogs or {}
  local catalog = p.catalogs[provider]
  if catalog and catalog.expires and catalog.expires > vim.uv.hrtime() then return callback(catalog.items) end
  if catalog and catalog.waiters then
    catalog.waiters[#catalog.waiters + 1] = callback
    return
  end
  catalog = { items = {}, waiters = { callback } }
  p.catalogs[provider] = catalog
  local cursors, model_ids = {}, {}

  local function finish(err)
    local waiters = catalog.waiters
    catalog.waiters = nil
    if not err then catalog.expires = vim.uv.hrtime() + 60 * 1e9 end
    for _, waiter in ipairs(waiters) do waiter(not err and catalog.items or nil, err) end
  end

  local function page(cursor)
    p.client.request("model/list", {
      cursor = cursor, limit = 50, includeHidden = false,
      modelProvider = provider ~= "" and provider or nil,
    }, function(result, err)
      if err then return finish(err) end
      if type(result) ~= "table" or not vim.islist(result.data) then return finish("Invalid Codex model list response") end
      for _, model in ipairs(result.data) do
        if type(model) == "table" and type(model.model) == "string" and model.model ~= ""
          and not model.hidden and not model_ids[model.model] then
          model_ids[model.model] = true
          catalog.items[#catalog.items + 1] = model
        end
      end
      local next_cursor = result.nextCursor
      if type(next_cursor) ~= "string" or next_cursor == "" then return finish() end
      if cursors[next_cursor] then return finish("Repeated Codex model pagination cursor") end
      cursors[next_cursor] = true
      page(next_cursor)
    end)
  end

  page()
end

function M.set_model(t, model, effort, callback)
  if t.setting_model or t.submitting or t.sending or t.submission then
    return callback("Wait for the submission or model change to be confirmed before retrying")
  end
  if not t.id then
    update_model(t, model, effort)
    changed(t)
    return callback()
  end
  t.setting_model = true
  changed(t)
  for_root(t.root).client.request("thread/settings/update", { threadId = t.id, model = model, effort = effort }, function(_, err)
    t.setting_model = nil
    if not err then update_model(t, model, effort) end
    changed(t)
    callback(err)
  end)
end

local function history(p, id, callback)
  local all, cursors = {}, {}
  local function page(cursor)
    p.client.request("thread/turns/list", { threadId = id, limit = 100, cursor = cursor, itemsView = "full",
      sortDirection = "asc" }, function(result, err)
      if err then return callback(nil, err) end
      if type(result) ~= "table" or not vim.islist(result.data) then return callback(nil, "Invalid Codex history response") end
      vim.list_extend(all, result.data)
      local next_cursor = result.nextCursor
      if type(next_cursor) ~= "string" or next_cursor == "" then return callback(all) end
      if cursors[next_cursor] then return callback(nil, "Repeated Codex history pagination cursor") end
      cursors[next_cursor] = true
      page(next_cursor)
    end)
  end
  page()
end

local function connected(t, result, turns)
  local meta = result.thread
  update_model(t, result.model, result.reasoningEffort)
  t.model_provider = type(result.modelProvider) == "string" and result.modelProvider or nil
  t.meta, t.loaded, t.error = meta, true, nil
  t.thread_settings = { model = result.model, effort = result.reasoningEffort, cwd = result.cwd or meta.cwd,
    sandboxPolicy = result.sandbox, approvalPolicy = result.approvalPolicy, approvalsReviewer = result.approvalsReviewer,
    activePermissionProfile = result.activePermissionProfile, modelProvider = result.modelProvider,
    collaborationMode = result.collaborationMode }
  t.busy, t.turn_id = false, nil
  local live = t.messages
  t.messages, t.by_item, t.turns = {}, {}, {}
  for _, turn in ipairs(turns) do
    remember_turn(t, turn.id)
    if options.inline_activity then activity.turn(t, turn) end
    if turn.status ~= "inProgress" then
      t.finished = t.finished or {}
      t.finished[turn.id] = { id = turn.id, error = turn.error }
    end
    for _, item in ipairs(turn.items or {}) do ingest(t, item, turn.id) end
    if turn.status == "inProgress" then
      t.busy, t.turn_id = true, turn.id
      review.begin(t, turn.id)
    else
      failure(t, turn)
    end
  end
  activity.retain(t, t.turns)
  for _, item in ipairs(live) do
    if not t.by_item[item.id] and t.busy and item.turn_id == t.turn_id then
      message(t, item.id, item.role, item.text, false, item.turn_id)
    end
  end
  changed(t)
end

function M.attach(root, id, callback, seed)
  local p = for_root(root)
  local t = id and thread(p, id) or seed
  if t and t.retired then return callback(nil, "Thread archived or deleted") end
  if t and t.loaded then return callback(t) end
  if t and t.loading then t.loading[#t.loading + 1] = callback; return end
  if t then t.loading = { callback }; changed(t) end
  local params = id and { threadId = id, excludeTurns = true } or { cwd = root, model = t and t.model or nil }
  if not id and t and t.effort then params.config = { model_reasoning_effort = t.effort } end
  p.client.request(id and "thread/resume" or "thread/start", params, function(result, err)
    local meta = type(result) == "table" and result.thread
    if not err and (type(meta) ~= "table" or type(meta.id) ~= "string") then err = "Invalid Codex thread response" end
    if not err and id and meta.id ~= id then err = "Codex returned a different thread" end
    if not err and scope.root(meta.cwd) ~= root then err = "Thread directory differs from the current project" end
    local function finish(turns, load_err)
      local callbacks = t and t.loading or { callback }
      if t then t.loading = nil end
      if load_err then
        if t then changed(t) end
        for _, cb in ipairs(callbacks) do cb(nil, load_err) end
        return
      end
      t = t or thread(p, meta.id)
      t.id = meta.id
      p.threads[t.id] = t
      connected(t, result, turns)
      M.watch_status(t)
      if not id and t.local_name then require("codex_workbench.slash.sessions").promoted(t, p.client.request) end
      for _, cb in ipairs(callbacks) do cb(t) end
    end
    if err then return finish(nil, err) end
    if t and options.inline_activity and meta.status then activity.thread_status(t, meta.status) end
    if id then return history(p, id, finish) end
    finish(meta.turns or {})
  end)
end

local function keep_turns(t, retained)
  local keep = {}
  for _, id in ipairs(retained) do keep[id] = true end
  t.turns = vim.list_extend({}, retained)
  activity.retain(t, retained)
  t.messages = vim.tbl_filter(function(item) return keep[item.turn_id] end, t.messages)
  t.by_item = {}
  for _, item in ipairs(t.messages) do t.by_item[item.id] = item end
  for _, turn_map in ipairs({ t.sent or {}, t.finished or {} }) do
    for id in pairs(turn_map) do if not keep[id] then turn_map[id] = nil end end
  end
  if t.changes and not keep[t.changes.turn_id] then t.changes = nil end
  t.retry = nil
end

function M.rewrite(t, tx, checkpoint, callback)
  if tx.phase == "injecting" then return callback("Previous context update unconfirmed · Local snapshot kept · " .. tx.backup) end
  local p = for_root(t.root)
  local function set_phase(phase)
    local previous = tx.phase
    tx.phase = phase
    local ok, err = checkpoint()
    if not ok then tx.phase = previous; callback(err) end
    return ok
  end

  local function inject()
    keep_turns(t, tx.retained)
    if #tx.items == 0 then return callback() end
    local items = vim.tbl_map(function(item)
      local user = item.role == "你"
      return { type = "message", role = user and "user" or "assistant",
        content = { { type = user and "input_text" or "output_text", text = item.text } } }
    end, tx.items)
    if not set_phase("injecting") then return end
    p.client.request("thread/inject_items", { threadId = t.id, items = items }, function(_, err, detail)
      if err and detail and (detail.kind == "server" or not detail.written) then
        if not set_phase("reverted") then return end
      end
      callback(err)
    end)
  end

  history(p, t.id, function(turns, err)
    if err then return callback(err) end
    if t.busy or vim.iter(turns):any(function(turn) return turn.status == "inProgress" end) then
      return callback("Wait for the current turn to finish before applying context")
    end
    local ids = vim.tbl_map(function(turn) return turn.id end, turns)
    if tx.phase ~= "prepared" and vim.deep_equal(ids, tx.retained) then
      if set_phase("reverted") then inject() end
    elseif not vim.deep_equal(ids, tx.expected) then
      callback("Server history changed. Reopen the thread and check it before applying.")
    elseif not tx.before then
      if set_phase("reverted") then inject() end
    elseif set_phase("reverting") then
      p.client.request("thread/revert", { threadId = t.id, beforeTurnId = tx.before }, function(_, revert_err, detail)
        if revert_err then
          if detail and (detail.kind == "server" or not detail.written) and not set_phase("prepared") then return end
          return callback(revert_err)
        end
        if set_phase("reverted") then inject() end
      end)
    end
  end)
end

function M.reconcile(t)
  local request = t.submission
  if stopping or not request or request.state ~= "unknown" or request.reconciling then return end
  request.reconciling = true
  local p = for_root(t.root)
  p.client.request("thread/turns/list", { threadId = t.id, limit = 20, itemsView = "full" }, function(result)
    request.reconciling = nil
    if t.submission ~= request or type(result) ~= "table" then return end
    for _, turn in ipairs(result.data or {}) do
      local same = vim.iter(turn.items or {}):any(function(item) return item.clientId == request.id end)
      if same then
        if turn.status == "inProgress" then
          if options.inline_activity then activity.turn(t, turn) end
          for _, item in ipairs(turn.items) do ingest(t, item, turn.id) end
        else
          completed(t, turn)
        end
        changed(t)
        return
      end
    end
  end)
end

-- Operations with their own turn have no user message to acknowledge.
function M.start_operation(t, method, params, callback)
  if t.sending or t.busy or t.submission or t.applying_context or t.session_mutation or t.retired then
    return callback("Finish the current operation first")
  end
  local op = {}
  review.begin(t)
  t.operation, t.sending = op, true
  changed(t)
  M.request(t, method, params, function(result, err)
    local turn = type(result) == "table" and result.turn
    if not err and type(result) ~= "table" then err = "Invalid operation response" end
    if not err and method == "review/start" and (result.reviewThreadId ~= t.id or
        type(turn) ~= "table" or type(turn.id) ~= "string" or turn.id == "") then
      err = "Review thread or turn mismatch. Check the server state."
    end
    if t.operation == op then
      if err or (turn and t.finished and t.finished[turn.id]) then
        t.operation, t.sending = nil, false
      elseif method == "review/start" then
        on_event(project(t.root), "turn/started", { threadId = t.id, turn = turn })
      else
        -- compact/start acknowledges before turn/started and returns {}.
        vim.defer_fn(function()
          if t.operation ~= op then return end
          t.operation, t.sending, t.error = nil, false, "Operation start unconfirmed. Check the thread."
          changed(t)
        end, options.timeout or 30000)
      end
      changed(t)
    end
    callback(err)
  end)
end

function M.send(t, input, callback, text, contexts, steer)
  if t.retired or t.session_mutation then return callback("Thread changing or closed") end
  if t.setting_model then return callback("Model change is awaiting confirmation") end
  if steer and (not t.busy or t.turn_id ~= steer) then return callback("The original turn ended. Draft kept.") end
  if (t.busy and not steer) or t.sending or t.submission then return callback("Turn running or awaiting confirmation") end
  local id = turns.client_id()
  local request = { id = id, steer = steer, input = input, text = text or input, contexts = contexts or {}, callback = callback }
  if not steer then review.begin(t) end
  t.submission, t.sending, t.error = request, true, nil
  changed(t)
  turns.send(for_root(t.root).client.request, {
    thread = t.id, client_id = id, steer = steer, parts = { { text = input } },
    plan = t.plan_mode, model = t.model, effort = t.effort,
  }, function(receipt, err, state)
    if t.submission ~= request then return end
    if receipt then
      accept(t, request, receipt.turn, receipt.started_at)
    elseif state == "unknown" then
      t.sending, request.state = false, "unknown"
      t.error = "Submission unconfirmed · " .. (err or "Invalid turn response")
      changed(t)
      vim.schedule(function() M.reconcile(t) end)
    else
      t.submission, t.sending = nil, false
      t.error = "Submission failed · " .. err
      changed(t)
      callback(t.error)
    end
  end)
end

-- A resumed or observed turn alone does not establish ownership.
function M.local_turns()
  local turns, starting = {}, false
  for _, p in pairs(projects) do
    for _, t in pairs(p.threads) do
      if t.busy and t.turn_id and (t.owned_operation == t.turn_id or (t.sent and t.sent[t.turn_id])) then
        turns[t] = t.turn_id
      elseif t.sending then
        starting = true
      end
    end
  end
  return turns, starting
end

function M.interrupt(t, callback)
  if not t.turn_id then return callback("No active turn to interrupt") end
  t.queued = nil
  turns.interrupt(for_root(t.root).client.request, t.id, t.turn_id, function(err) callback(err) end)
end

function M.goal(t, action, objective, callback)
  local params = { threadId = t.id }
  local method = action
  if action ~= "get" then params.origin = "user" end
  if action == "edit" then
    method, params.objective = "set", objective
  elseif action == "pause" or action == "resume" or action == "set" then
    method = "set"
    params.status = action == "pause" and "paused" or "active"
    params.objective = objective
  end
  for_root(t.root).client.request("thread/goal/" .. method, params, function(result, err)
    if err then return callback(err) end
    if type(result) ~= "table" then return callback("Invalid goal response") end
    if method == "clear" then
      if result.cleared ~= true then return callback("Goal was not cleared") end
    elseif not (method == "get" and result.goal == vim.NIL) then
      local goal = result.goal
      if type(goal) ~= "table" or type(goal.status) ~= "string" or type(goal.objective) ~= "string"
          or (goal.threadId and goal.threadId ~= t.id) then return callback("Invalid goal response") end
    end
    t.goal = type(result.goal) == "table" and result.goal or nil
    changed(t)
    callback()
  end)
end

function M.setup(opts, on_change, on_status)
  launch = require("codex_workbench.launch").new(opts)
  options, changed, stopping = opts, on_change, false
  refresh_status = on_status
end

function M.stop()
  stopping = true
  for _, p in pairs(projects) do if p.client then p.client.stop() end end
end

return M
