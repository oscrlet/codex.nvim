-- nvim --headless -u NONE -i NONE -l tests/requests.lua
vim.opt.runtimepath:prepend(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h"))
local requests = require("codex_workbench.requests")
local input, approve = "item/tool/requestUserInput", "item/commandExecution/requestApproval"
local a = { root = "/work/one", id = "A", finished = { closed = true } }
local b = { root = "/work/two", id = "B" }
local picker
vim.notify = function() end
vim.ui.select = function(items, opts, cb)
  picker = { items = items, opts = opts, choose = function(index) cb(items[index], index) end }
end

local function client()
  local c = { sent = {}, epoch = 1 }
  c.generation = function() return c.epoch end
  c.reply = function(id, result, err)
    if c.blocked then return false end
    c.sent[#c.sent + 1] = { id = id, result = result, code = err and err.code }
    return true
  end
  return c
end
local ca, cb = client(), client()
local function push(c, t, id, method, params)
  params.turnId = params.turnId or "live"
  requests.push(t, method, params, id, c, function(changed) assert(t == changed) end)
end
local function open(t)
  picker = nil
  requests.open(t and t.root, t and t.id)
  return assert(picker)
end
local question = { id = "target", question = "Which file?", options = {
  { label = "A", description = "A.lua" }, { label = "B", description = "B.lua" },
} }
local ask = { questions = { question } }
local command = { kind = "writeStdin", command = "run", availableDecisions = { "cancel", "accept" } }

-- Malformed, secret and unsupported requests must not crash, prompt, or authorize a fallback.
for _, payload in ipairs({ { questions = vim.NIL }, { questions = { question, question } },
    { questions = { vim.tbl_extend("force", question, { isSecret = true }) } },
    { questions = { vim.tbl_extend("force", question, { options = { vim.NIL } }) } } }) do
  local count = #ca.sent
  push(ca, a, "bad", input, payload)
  assert(#ca.sent == count + 1 and ca.sent[#ca.sent].code == -32601)
end
push(ca, a, "unsupported", approve, { availableDecisions = { "accept" } })
assert(ca.sent[#ca.sent].code == -32601)
push(ca, a, "late", input, { turnId = "closed", questions = { question } })
assert(ca.sent[#ca.sent].code == -32600 and not picker and requests.count() == 0)
ca.sent = {}

-- Same request id on separate clients. Dismissing a picker leaves its request available.
push(ca, a, "same", input, ask)
push(ca, a, "same", input, ask)
push(cb, b, "same", approve, command)
assert(requests.count() == 2 and a.pending_label == "Input needed" and b.pending_label == "Approval needed")
assert(not picker)
local queue = open()
assert(queue.opts.kind == "codex_pending" and queue.opts.codex.context == "2")
local queued = queue.opts.codex.describe(queue.items[1])
local approval = queue.opts.codex.describe(queue.items[2])
assert(queued.label:find("one", 1, true) and queued.label:find(question.question, 1, true))
assert(queued.detail:find(a.root, 1, true) and queued.detail:find("A.lua", 1, true))
assert(approval.label:find("two", 1, true) and approval.label:find("run", 1, true))
assert(approval.detail:find(b.root, 1, true) and approval.detail:find("writeStdin", 1, true))
queue.choose(1)
assert(picker.opts.kind == "codex_question")
assert(picker.opts.codex.heading == question.question and picker.opts.codex.context == "one · A · 1/1")
assert(vim.deep_equal(picker.opts.codex.describe(picker.items[1]), question.options[1]))
assert(picker.opts.format_item(picker.items[1]) == "A · A.lua")
picker.choose(nil)
assert(#ca.sent == 0 and requests.count() == 2)
local old = open(b)
assert(old.opts.prompt:find("writeStdin", 1, true) and #old.items == 2)
assert(old.opts.codex.heading == "Codex command approval" and old.opts.codex.context == "two · B")
local cancel, allow = old.opts.codex.describe(old.items[1]), old.opts.codex.describe(old.items[2])
assert(cancel.label == "Cancel operation" and allow.label == "Allow once")
assert(cancel.detail == allow.detail and cancel.detail:find("Command\nrun", 1, true))
assert(old.opts.format_item(old.items[2]) == allow.label)
requests.invalidate(cb, function(entry) return entry.id == "same" end)
old.choose(2)
assert(#cb.sent == 0 and requests.count() == 1 and not b.pending_label and a.pending_label)
local answer = open(a)
answer.choose(2)
answer.choose(1)
assert(vim.deep_equal(ca.sent, { { id = "same", result = { answers = { target = { answers = { "B" } } } } } }))
assert(not a.pending_label and requests.count() == 0)

-- A response cannot cross a reconnect. A failed write keeps the original request actionable.
push(cb, b, 17, approve, command)
local stale = open(b)
cb.epoch = cb.epoch + 1
stale.choose(2)
assert(#cb.sent == 0)
requests.invalidate(cb, function(entry) return entry.generation == 1 end)
push(cb, b, 17, approve, command)
cb.blocked = true
open(b).choose(2)
assert(requests.count() == 1 and #cb.sent == 0)
cb.blocked = false
open(b).choose(1)
assert(vim.deep_equal(cb.sent, { { id = 17, result = { decision = "cancel" } } }))
push(cb, b, 18, approve, { availableDecisions = { "decline" } })
local decline = open(b)
assert(#decline.items == 1)
decline.choose(1)
assert(cb.sent[2].id == 18 and cb.sent[2].result.decision == "decline" and requests.count() == 0)

-- Display strings can contain literal separators, line breaks and tabs.
-- Only the compact fallback is flattened. The server gets the raw label.
do
  local c = client()
  local label = "Open · two\n\t选项"
  local description = "More than one line\n  第二行"
  local body = "Which · source?\nKeep formatting"
  local options = { { label = label, description = description } }
  push(c, a, 19, input, { questions = { { id = "raw", header = "Scope", question = body, options = options } } })
  local cmd, reason = "printf '%s' text\n  echo done", "Read\na file"
  push(c, b, 20, approve, { command = cmd, reason = reason, cwd = "/work/cwd" })
  push(c, b, 21, "item/fileChange/requestApproval", { grantRoot = "/work/write" })
  local p = open(a)
  assert(p.opts.codex.heading == body and vim.deep_equal(p.opts.codex.describe(p.items[1]), options[1]))
  assert(not a.approval:find("\n") and not p.opts.format_item(p.items[1]):find("\n"))
  assert(not p.opts.prompt:find("\n") and p.opts.prompt:find("Which", 1, true))
  local preview, previous = nil, vim.lsp.util.open_floating_preview
  vim.lsp.util.open_floating_preview = function(lines)
    for _, line in ipairs(lines) do assert(not line:find("\n")) end
    preview = table.concat(lines, "\n")
  end
  requests.preview()
  vim.lsp.util.open_floating_preview = previous
  for _, value in ipairs({ "Scope", body, label, description, cmd, reason, "/work/cwd", "/work/write" }) do
    assert(preview:find(value, 1, true), value)
  end
  assert(#c.sent == 0 and requests.count() == 3)
  p.choose(1)
  assert(c.sent[1].result.answers.raw.answers[1] == label)
  open(b).choose(1)
  local detail = picker.opts.codex.describe(picker.items[1]).detail
  for _, value in ipairs({ cmd, reason, "/work/cwd", b.root }) do assert(detail:find(value, 1, true)) end
  picker.choose(1)
  local file = open(b)
  assert(file.opts.codex.heading == "Codex file change approval")
  assert(file.opts.codex.describe(file.items[1]).detail:find("/work/write", 1, true))
  file.choose(1)
  assert(c.sent[2].result.decision == "decline" and c.sent[3].result.decision == "decline" and requests.count() == 0)
end

-- A dismissed step can be reopened without resubmitting a previous answer.
local prompt
vim.ui.input = function(opts, callback) prompt = { title = opts.prompt, answer = callback } end
local function drain()
  local done = false
  vim.schedule(function() done = true end)
  assert(vim.wait(500, function() return done end))
end
local several = { itemId = "multiple", questions = {
  question, { id = "format", question = "How?", options = { { label = "A" } }, isOther = true },
  { id = "notes", question = "Note?", options = vim.NIL },
} }
local cc = client()
push(cc, a, 20, input, several)
local q1 = open(a)
q1.choose(2)
q1.choose(1)
drain()
assert(#cc.sent == 0 and picker.opts.prompt:find("2/3") and picker.items[2].label == "Custom answer")
assert(picker.opts.codex.heading == "How?" and picker.opts.codex.context == "one · A · 2/3")
assert(picker.opts.codex.describe(picker.items[2]).description == "")
picker.choose(2)
drain()
local q2 = prompt
q2.answer(nil)
push(cb, b, 30, approve, command)
local resumed = open()
local active = resumed.opts.codex.describe(resumed.items[1])
assert(active.label:find("How?", 1, true) and active.detail:find("How?", 1, true))
assert(not active.detail:find("Which file?", 1, true))
resumed.choose(nil)
requests.invalidate(cb, function(entry) return entry.id == 30 end)
local again = open(a)
q2.answer("stale")
assert(again.opts.prompt:find("2/3") and #cc.sent == 0)
again.choose(2)
drain()
prompt.answer("manual")
prompt.answer("double")
drain()
assert(prompt.title:find("3/3") and #cc.sent == 0)
prompt.answer("extra")
prompt.answer("second")
assert(requests.count() == 0 and #cc.sent == 1)
assert(vim.deep_equal(cc.sent[1].result.answers, {
  target = { answers = { "B" } }, format = { answers = { "manual" } }, notes = { answers = { "extra" } },
}))

-- Expiry between steps must not open the next picker. A stale input must
-- not be able to reply to the next connection reusing a request id.
push(cc, a, 21, input, several)
local first = open(a)
first.choose(1)
requests.invalidate(cc, function(entry) return entry.id == 21 end)
drain()
assert(first == picker and not a.pending_label)
local free = { questions = { several.questions[3] } }
push(cc, a, 21, input, free)
requests.open(a.root, a.id)
local stale_input = prompt
cc.epoch = cc.epoch + 1
stale_input.answer("stale")
requests.invalidate(cc, function(entry) return entry.generation == 1 end)
push(cc, a, 21, input, free)
requests.open(a.root, a.id)
assert(prompt ~= stale_input and #cc.sent == 1)
requests.invalidate(cc, function(entry) return entry.id == 21 end)
prompt.answer("expired")
assert(#cc.sent == 1 and requests.count() == 0)

-- Hosted answers share the question's presentation, never its display text.
-- Multi-line input stays intact, including whitespace around the answer.
do
  local c, editors, closed = client(), {}, 0
  requests.setup(function(spec, answer)
    editors[#editors + 1] = { spec = spec, answer = answer }
    return function()
      closed = closed + 1
      answer("stale on close")
    end
  end)
  local title = "Restore windows?\nKeep drafts?"
  push(c, a, 22, input, { questions = {
    { id = "scope", question = title, isOther = true, options = { { label = "Default" } } },
    { id = "note", question = "Note?" },
  } })
  local choices = open(a)
  assert(choices.items[2].custom)
  choices.choose(2)
  drain()
  assert(editors[1].spec == choices.opts.codex and editors[1].spec.heading == title)
  assert(editors[1].spec.context == "one · A · 1/2")
  local text = "  visible only\n\n\t保留草稿  "
  editors[1].answer(text)
  editors[1].answer("duplicate")
  drain()
  assert(#editors == 2 and editors[2].spec.heading == "Note?" and editors[2].spec.context == "one · A · 2/2")
  editors[2].answer(nil)
  requests.open(a.root, a.id)
  editors[2].answer("stale")
  assert(#editors == 3 and #c.sent == 0)
  editors[3].answer("note")
  assert(closed == 0 and requests.count() == 0 and #c.sent == 1)
  assert(vim.deep_equal(c.sent[1].result.answers, {
    scope = { answers = { text } }, note = { answers = { "note" } },
  }))

  -- Close only the revoked editor. Its close event must not reply, even
  -- if another connection has a live question with the same request id.
  local other = client()
  push(c, a, 23, input, free)
  push(other, b, 23, input, free)
  requests.open(a.root, a.id)
  requests.open(b.root, b.id)
  requests.invalidate(c, function(entry) return entry.id == 23 end)
  editors[4].answer("late")
  assert(closed == 1 and #c.sent == 1 and requests.count() == 1)
  editors[5].answer("current")
  assert(closed == 1 and #other.sent == 1 and requests.count() == 0)

  -- Losing the connection before the provider returns must not orphan it.
  requests.setup(function(_, answer)
    c.epoch = c.epoch + 1
    requests.invalidate(c, function(entry) return entry.generation == 1 end)
    return function() closed = closed + 1; answer("late") end
  end)
  push(c, a, 24, input, free)
  requests.open(a.root, a.id)
  assert(closed == 2 and #c.sent == 1 and requests.count() == 0)

  -- An editor that fails to open must release the ticket for retry. A
  -- synchronous reply completes before the provider returns its handle.
  push(c, a, 25, input, free)
  requests.setup(function() error("cannot open") end)
  assert(not pcall(requests.open, a.root, a.id) and requests.count() == 1)
  requests.setup(function(_, answer)
    answer("now")
    return function() closed = closed + 1 end
  end)
  requests.open(a.root, a.id)
  assert(closed == 2 and #c.sent == 2 and requests.count() == 0)
  requests.setup(nil)
end

-- A live assistant question has no server RPC id. Item ids are local to a
-- thread and turn. Never reply to the RPC transport for these questions.
local messages = {}
local function project(t, turn)
  requests.message(t, { id = "same", delivery = "async", questions = { { title = "Pick", options = { "one", "two" } } } },
    turn, cc, function() end, function(text, finish)
      messages[#messages + 1] = { text = text, finish = finish, thread = t }
    end)
end
project(a, "live")
project(a, "live")
project(b, "live")
project(a, "closed")
assert(requests.count() == 2)
local projected = open(b)
assert(projected.opts.codex.heading == "Pick" and projected.opts.codex.describe(projected.items[2]).label == "two")
projected.choose(2)
projected.choose(1)
assert(#messages == 1 and requests.readable(messages[1].text) == "Pick\ntwo" and messages[1].thread == b)
messages[1].finish(false)
assert(requests.count() == 2)
local retry = open(b)
messages[1].finish(true)
assert(requests.count() == 2)
retry.choose(1)
messages[2].finish(true)
assert(#cc.sent == 1 and requests.count() == 1 and not b.pending_label)

-- A real request supersedes the projection, including its open picker.
local outdated = open(a)
push(cc, a, "message:same", input, { itemId = "same", questions = { question } })
outdated.choose(1)
project(a, "live")
assert(requests.count() == 1 and #messages == 2)
open(a).choose(2)
assert(cc.sent[2].id == "message:same" and requests.count() == 0)
project(a, "only-here")
project(a, "newer")
assert(requests.count() == 2)
requests.invalidate(cc, function(entry) return entry.turn_id == "only-here" end)
local pending = open(a)
requests.invalidate(cc, function() return true end)
pending.choose(1)
assert(#messages == 2 and #cc.sent == 2 and not a.pending_label)

-- Wire content uses the real call id and zero-based position. Only recognized
-- replies are projected to readable text, including after history hydration.
local item = { id = "call_fixture", questions = {
  { title = "选项", options = { "甲", "乙" } }, { title = "补充", options = vim.NIL },
} }
local text
local function receive(value, finish) text = value; finish(true) end
requests.message(a, item, "live", cc, function() end, receive)
assert(requests.count() == 0)
item.delivery = "async"
requests.message(a, item, "live", cc, function() end, receive)
open(a).choose(2)
drain()
prompt.answer("两行\n内容")
local prefix = "<send_user_message_question_reply>\n"
local suffix = "\n</send_user_message_question_reply>"
assert(vim.startswith(text, prefix) and vim.endswith(text, suffix) and requests.count() == 0)
local payload = vim.json.decode(text:sub(#prefix + 1, -#suffix - 1))
assert(vim.deep_equal(payload, {
  { answer = "乙", question = "选项", questionItemId = '["request_user_input_async","call_fixture",0]' },
  { answer = "两行\n内容", question = "补充", questionItemId = '["request_user_input_async","call_fixture",1]' },
}))
assert(requests.readable(text) == "选项\n乙\n\n补充\n两行\n内容")
payload[1].questionItemId = '["unrecognized","call_fixture",0]'
for _, original in ipairs({ "普通文本", text .. "x", "x" .. text, prefix .. "invalid" .. suffix,
    prefix .. "[]" .. suffix, prefix .. vim.json.encode(payload) .. suffix }) do
  assert(requests.readable(original) == original)
end
print("PASS: pending requests")
