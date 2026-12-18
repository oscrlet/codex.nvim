-- Only an outstanding request on the issuing connection can be answered.
-- A picker is a transient view. Closing it never consumes the request.
local M, pending = {}, {}
local answer_input

-- The host may provide an editor for free answers and return a function
-- that dismisses it if the request expires while the user is typing.
function M.setup(provider)
  answer_input = provider
end

local labels = {
  ["item/commandExecution/requestApproval"] = "Codex command approval",
  ["item/fileChange/requestApproval"] = "Codex file change approval",
}
local approval_fields = {
  { "command", "Command" }, { "cwd", "Directory" }, { "reason", "Reason" },
  { "grantRoot", "Grant root" }, { "kind", "Kind" },
}

-- Only compact destinations need a single line. Never use this projection
-- for the answer sent to the server or for the full question/option text.
local function inline(text)
  return (text:gsub("%c", " "))
end

local function decode(method, params)
  if method == "item/tool/requestUserInput" then
    local questions, seen, items = params.questions, {}, {}
    if type(questions) ~= "table" or not vim.islist(questions) or #questions == 0 then return end
    for _, q in ipairs(questions) do
      if type(q) ~= "table" or q.isSecret or type(q.id) ~= "string" or q.id == "" or seen[q.id]
          or type(q.question) ~= "string" or vim.trim(q.question) == "" then return end
      seen[q.id] = true
      local options = q.options ~= vim.NIL and q.options or {}
      if type(options) ~= "table" or not vim.islist(options) then return end
      local choices = {}
      for _, option in ipairs(options) do
        if type(option) ~= "table" or type(option.label) ~= "string" or vim.trim(option.label) == "" then return end
        local desc = type(option.description) == "string" and option.description or ""
        choices[#choices + 1] = { label = option.label, description = desc, value = option.label }
      end
      if #choices > 0 and q.isOther then choices[#choices + 1] = { label = "Custom answer", custom = true } end
      items[#items + 1] = { id = q.id, detail = q.question, choices = choices,
        header = type(q.header) == "string" and q.header or nil }
    end
    return { title = "Codex question", detail = items[1].detail, questions = items, question = true,
      index = 1, answers = {} }
  end
  local title = labels[method]
  if not title then return end
  local details, fields, choices = {}, {}, {}
  for _, field in ipairs(approval_fields) do
    local value = params[field[1]]
    if type(value) == "string" and value ~= "" then
      details[#details + 1] = value
      fields[#fields + 1] = field[2] .. "\n" .. value
    end
  end
  local function allowed(decision)
    return type(params.availableDecisions) ~= "table" or vim.tbl_contains(params.availableDecisions, decision)
  end
  if allowed("decline") then
    choices[1] = { label = "Decline", result = { decision = "decline" } }
  elseif allowed("cancel") then
    choices[1] = { label = "Cancel operation", result = { decision = "cancel" } }
  else
    return
  end
  if allowed("accept") then
    choices[2] = { label = "Allow once", result = { decision = "accept" } }
  end
  return { title = title, detail = table.concat(details, " · "), fields = fields, choices = choices }
end

local function refresh(t, changed)
  local first
  for _, entry in ipairs(pending) do
    if entry.thread == t then first = entry break end
  end
  t.pending_label = first and (first.question and "Input needed" or "Approval needed")
  t.approval = first and first.title .. " · " .. inline(first.detail)
  t.approval_turn_id = first and first.turn_id
  t.activity_dirty = true
  changed(t)
end

function M.invalidate(client, matches)
  for i = #pending, 1, -1 do
    local entry = pending[i]
    if entry.client == client and matches(entry) then
      entry.expired = true
      local ticket = entry.open
      entry.open = nil
      table.remove(pending, i)
      if ticket and ticket.cancel then pcall(ticket.cancel) end
      refresh(entry.thread, entry.changed)
    end
  end
end

function M.push(t, method, params, id, client, changed, respond)
  local entry = decode(method, params)
  if respond and (not t or not entry) then return end
  if not t or not entry then
    client.reply(id, nil, { code = -32601, message = "Unsupported Codex request: " .. method })
    vim.notify("Unsupported Codex request · " .. method, vim.log.levels.WARN)
    return
  end
  local generation = client.generation()
  for _, other in ipairs(pending) do
    local same_connection = other.client == client and other.generation == generation
    if same_connection and not respond and not other.respond and other.id == id then return end
    if same_connection and params.itemId and other.item_id == params.itemId
        and other.thread == t and other.turn_id == params.turnId and other.question and entry.question then
      if respond then return end
      -- A real server request takes precedence over a message projection.
      if other.respond then M.invalidate(client, function(it) return it == other end); break end
    end
  end
  if t.finished and t.finished[params.turnId] then
    if respond then return end
    client.reply(id, nil, { code = -32600, message = "Codex turn already finished" })
    return
  end
  entry.item_id, entry.respond = params.itemId, respond
  entry.client, entry.generation, entry.id = client, generation, id
  entry.thread, entry.turn_id, entry.changed = t, params.turnId, changed
  pending[#pending + 1] = entry
  refresh(t, changed)
end

local opening, closing = "<send_user_message_question_reply>\n", "\n</send_user_message_question_reply>"
local function decode_reply(text)
  local replies = vim.json.decode(text:sub(#opening + 1, -#closing - 1))
  if not vim.islist(replies) or #replies == 0 then return end
  local lines = {}
  for _, entry in ipairs(replies) do
    if type(entry) ~= "table" or type(entry.question) ~= "string" or type(entry.answer) ~= "string"
        or type(entry.questionItemId) ~= "string" then return end
    local id = vim.json.decode(entry.questionItemId)
    if not vim.islist(id) or #id ~= 3 or id[1] ~= "request_user_input_async"
        or type(id[2]) ~= "string" or type(id[3]) ~= "number" or id[3] < 0 or id[3] % 1 ~= 0 then return end
    lines[#lines + 1] = entry.question .. "\n" .. entry.answer
  end
  return table.concat(lines, "\n\n")
end

function M.readable(text)
  if type(text) ~= "string" or not vim.startswith(text, opening) or not vim.endswith(text, closing) then return text end
  local ok, display = pcall(decode_reply, text)
  return ok and display or text
end

-- Client-side questions are live, turn-scoped messages. Their call id is
-- embedded in the reply content, never used as a server request id.
function M.message(t, item, turn, client, changed, send)
  if item.delivery ~= "async" or type(item.questions) ~= "table" or #item.questions == 0
      or type(item.id) ~= "string" or item.id == "" then return end
  local questions = {}
  for i, question in ipairs(item.questions) do
    if type(question) ~= "table" or type(question.title) ~= "string" then return end
    local q = { id = tostring(i), question = question.title, isOther = true, options = {} }
    for _, option in ipairs(type(question.options) == "table" and question.options or {}) do
      q.options[#q.options + 1] = { label = option }
    end
    questions[i] = q
  end
  M.push(t, "item/tool/requestUserInput", { itemId = item.id, turnId = turn, questions = questions },
    nil, client, changed, function(answers, finish)
      local replies = {}
      for i, q in ipairs(questions) do
        replies[i] = { question = q.question, answer = answers[q.id].answers[1],
          questionItemId = vim.json.encode({ "request_user_input_async", item.id, i - 1 }) }
      end
      send(opening .. vim.json.encode(replies) .. closing, finish)
    end)
end

function M.count() return #pending end

function M.each(fn)
  for _, entry in ipairs(pending) do fn(entry.thread) end
end

local function context(entry)
  local identity = vim.fs.basename(entry.thread.root) .. " · " .. entry.thread.id:sub(-8)
  if entry.question then identity = identity .. (" · %d/%d"):format(entry.index, #entry.questions) end
  return inline(identity)
end

local function option_text(choice)
  local desc = choice.description
  return choice.label .. (desc and desc ~= "" and " · " .. desc or "")
end

local function approval_detail(entry)
  local fields = vim.list_extend({}, entry.fields)
  fields[#fields + 1] = "Project\n" .. entry.thread.root
  return table.concat(fields, "\n\n")
end

-- The queue starts with the current step. :CodexPending! also shows earlier
-- questions in their original order. Neither projection includes answers.
local function request_detail(entry, all)
  local lines = { entry.title .. " · " .. context(entry) }
  if entry.question then
    lines[#lines + 1] = entry.thread.root
    for i = all and 1 or entry.index, #entry.questions do
      local q = entry.questions[i]
      lines[#lines + 1] = ""
      if q.header and q.header ~= "" then lines[#lines + 1] = q.header end
      lines[#lines + 1] = q.detail
      for _, choice in ipairs(q.choices) do lines[#lines + 1] = "  " .. option_text(choice) end
    end
  else
    lines[#lines + 1] = approval_detail(entry)
  end
  return table.concat(lines, "\n")
end

-- A picker callback belongs to a single step. A late callback after Esc
-- must not advance a reopened question or reply to an expired request.
local function once(callback)
  local used = false
  return function(value)
    if used then return end
    used = true
    return callback(value)
  end
end

local function choose(entry)
  if not entry or entry.expired or entry.open then return end
  local ticket = {}
  entry.open = ticket
  local function valid()
    return entry.open == ticket and not entry.expired and entry.client.generation() == entry.generation
  end
  local function submit(result)
    if not valid() then return end
    local function finish(ok)
      if not valid() then return end
      entry.open = nil
      if ok then
        M.invalidate(entry.client, function(other) return other == entry end)
      else
        vim.notify("Reply not delivered. Check the connection.", vim.log.levels.WARN)
      end
    end
    if entry.respond then return entry.respond(result.answers, finish) end
    finish(entry.client.reply(entry.id, result))
  end
  local function step(continuation)
    if not valid() then return end
    local q = entry.question and entry.questions[entry.index] or entry
    local source = context(entry)
    local prompt = entry.title .. " · " .. source .. " · " .. inline(q.detail)
    -- Keep the same spec when a picker hands off to a custom answer. The
    -- host can retain layout information without putting it on the request.
    local spec = { heading = entry.question and q.detail or entry.title, context = source, continuation = continuation }
    if entry.question then
      spec.project = inline(vim.fs.basename(entry.thread.root))
      spec.step = ("%d/%d"):format(entry.index, #entry.questions)
    end
    local function answer(text)
      if not valid() then return end
      if not text or vim.trim(text) == "" then entry.open = nil; return end
      entry.answers[q.id] = { answers = { text } }
      if entry.index == #entry.questions then return submit({ answers = entry.answers }) end
      entry.index = entry.index + 1
      entry.detail = entry.questions[entry.index].detail
      refresh(entry.thread, entry.changed)
      -- Hand off focus before queued typing can reach the source window.
      if answer_input then return step(true) end
      vim.schedule(step)
    end
    local function input()
      if not valid() then return end
      if not answer_input then return vim.ui.input({ prompt = prompt .. " " }, once(answer)) end
      local completed = false
      local ok, cancel = pcall(answer_input, spec, once(function(text)
        completed, ticket.cancel = true, nil
        answer(text)
      end))
      if not ok then
        if not completed and valid() then entry.open = nil end
        error(cancel)
      end
      -- A provider may answer synchronously, or the connection may close
      -- while it opens. Only a live, unanswered step owns a cancel handle.
      if not completed and type(cancel) == "function" then
        if valid() then ticket.cancel = cancel else pcall(cancel) end
      end
    end
    if #q.choices == 0 then return input() end
    local detail = not entry.question and approval_detail(entry) or nil
    spec.describe = function(choice)
      return { label = choice.label, description = choice.description or "", detail = detail }
    end
    vim.ui.select(q.choices, {
      kind = entry.question and "codex_question" or "codex_approval",
      prompt = prompt,
      format_item = function(choice) return inline(option_text(choice)) end,
      codex = spec,
    }, once(function(choice)
      if not valid() then return end
      if not choice then entry.open = nil; return end
      if not entry.question then return submit(choice.result) end
      if choice.custom then
        if answer_input then return input() end
        return vim.schedule(input)
      end
      answer(choice.value)
    end))
  end
  step()
end

function M.preview()
  if #pending == 0 then return vim.notify("No pending requests") end
  local records = {}
  for _, entry in ipairs(pending) do records[#records + 1] = request_detail(entry, true) end
  local lines = vim.split(table.concat(records, "\n\n"), "\n", { plain = true })
  vim.lsp.util.open_floating_preview(lines, "text", {
    border = "rounded", focus_id = "codex_pending", focusable = true,
    max_width = math.max(20, vim.o.columns - 8), max_height = math.max(4, vim.o.lines - 6),
  })
end

function M.open(root, id)
  local entries = vim.tbl_filter(function(entry)
    return (not root or entry.thread.root == root) and (not id or entry.thread.id == id)
  end, pending)
  if #entries == 0 then return vim.notify("No pending requests") end
  if #entries == 1 then return choose(entries[1]) end
  local heading = "Codex pending requests"
  vim.ui.select(entries, {
    kind = "codex_pending", prompt = heading,
    format_item = function(entry) return entry.title .. " · " .. context(entry) .. " · " .. inline(entry.detail) end,
    codex = {
      heading = heading, context = tostring(#entries),
      describe = function(entry)
        local project = vim.fs.basename(entry.thread.root)
        local kind = entry.question and "" or entry.title:gsub("^Codex ", "") .. " · "
        local label = inline(project .. " · " .. kind .. entry.detail)
        return { label = label, description = "", detail = request_detail(entry) }
      end,
    },
  }, once(choose))
end

return M
