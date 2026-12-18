-- nvim --headless -u NONE -i NONE -l tests/slash_tasks.lua
dofile(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h") .. "/runtime.lua")
local calls, event = {}, nil
local function request(method, params, callback)
  calls[#calls + 1] = { method = method, params = params, callback = callback }
end
package.loaded["codex_workbench.rpc"] = { new = function(opts)
  event = opts.on_message
  return { request = request }
end }
vim.notify = function() end
local threads = require("codex_workbench.threads")
threads.setup({ inline_activity = true }, function() end)
local root = vim.fn.tempname() .. " fixture"
assert(vim.fn.mkdir(root, "p") == 1)
local t = threads.get(root, "thread-A")
t.meta.cwd, t.loaded, t.turns, t.model = root, true, { "first" }, "model-A"
local commands = {}
for _, module in ipairs({ "tasks", "review" }) do
  for _, entry in ipairs(require("codex_workbench.slash." .. module)) do
    commands[entry.label] = entry.run
  end
end

local function reply(method, result, err)
  local call = assert(table.remove(calls, 1), "缺少 " .. method)
  assert(call.method == method, call.method .. " != " .. method)
  call.callback(result, err)
  return call.params
end

local function run(line, options)
  assert(#calls == 0, "上一条命令仍有请求")
  local name, arg = line:match("^(%S+)%s*(.*)$")
  local c = options or {}
  c.request, c.thread = request, c.thread or t
  c.current = function() return not c.stale end
  c.done = function() assert(not c.accepted and not c.error); c.accepted = true end
  c.fail = function(reason) assert(not c.accepted); c.error = assert(reason) end
  c.report = function(title, lines)
    c.done()
    c.title, c.lines = title, lines
    if c.detail then
      c.buf = vim.api.nvim_create_buf(false, true)
      vim.api.nvim_set_current_buf(c.buf)
      vim.api.nvim_buf_set_lines(c.buf, 0, -1, false, lines)
      return c.buf
    end
  end
  c.confirm = function(question, fn)
    c.question = question
    if c.ok then fn() end
  end
  c.input = function(opts, fn)
    c.default = opts.default
    if c.text then fn(c.text) end
  end
  c.select = function(items, opts, fn)
    c.labels = vim.tbl_map(opts.format_item or function(item) return item end, items)
    if c.index then fn(items[c.index], c.index) end
  end
  c.prompt = function(prompt) c.sent = prompt end
  c.ensure = function(fn) fn(c.thread) end
  c.actions = {
    open_thread = function(thread, id) c.opened = { thread, id } end,
    open_side = function(thread, id, draft) c.side = { thread, id, draft } end,
  }
  assert(commands[name], name)(c, arg)
  return c
end

-- A stop cannot interrupt a turn or clear queued work. The explicit interrupt can.
t.busy, t.turn_id, t.queued = true, "current", { turn = "current" }
local ps = run("/ps")
reply("thread/backgroundTerminals/list", { data = { { processId = "P1", cwd = root, command = "foo" } },
  nextCursor = "next" })
assert(not ps.accepted)
assert(reply("thread/backgroundTerminals/list", { data = { { processId = "P2", cwd = root, command = "bar" } } }).cursor == "next")
assert(table.concat(ps.lines):find("foo") and table.concat(ps.lines):find("bar"))
local cancelled = run("/stop")
assert(cancelled.question:find("/interrupt") and not cancelled.accepted)
local stop = run("/stop", { ok = true })
assert(not stop.accepted)
assert(reply("thread/backgroundTerminals/clean", {}).threadId == t.id)
assert(stop.accepted and t.busy and t.queued)
local interrupt = run("/interrupt")
assert(reply("turn/interrupt", {}).turnId == "current")
assert(interrupt.accepted and not t.queued)
assert(run("/plan").error)
t.busy, t.turn_id = false, nil

-- Goal editing must read first and preserve the paused state.
local goal = { objective = "旧目标", status = "paused", tokensUsed = 42, tokenBudget = 100, timeUsedSeconds = 8 }
assert(run("/goal edit", { thread = { root = root } }).error)
local edit = run("/goal edit")
reply("thread/goal/get", { goal = goal })
assert(edit.default == "旧目标" and not edit.accepted)
edit = run("/goal edit", { text = "新目标" })
reply("thread/goal/get", { goal = goal })
local params = reply("thread/goal/set", { goal = vim.tbl_extend("force", goal, { objective = "新目标" }) })
assert(params.objective == "新目标" and params.origin == "user" and not params.status and edit.accepted)
local summary = run("/goal")
reply("thread/goal/get", { goal = goal })
assert(table.concat(summary.lines):find("42") and table.concat(summary.lines):find("100"))
assert(run("/goal edit typo").error and not run("/goal clear").accepted)
local clear = run("/goal clear", { ok = true })
assert(reply("thread/goal/clear", { cleared = true }).origin == "user")
assert(clear.accepted and not t.goal)
for arg, status in pairs({ ["目标 A"] = "active", pause = "paused", resume = "active" }) do
  local result = run("/goal " .. arg)
  local p = reply("thread/goal/set", { goal = goal })
  assert(result.accepted and p.status == status and p.origin == "user")
end

assert(run("/plan").accepted and t.plan_mode)
assert(run("/plan 新方案").sent == "新方案" and t.plan_mode)
assert(run("/plan off").accepted and not t.plan_mode)
t.token_usage = { total = { totalTokens = 25, inputTokens = 20, outputTokens = 5 } }
local status = run("/status")
reply("account/rateLimits/read", { rateLimits = { primary = { usedPercent = 18, windowDurationMins = 300 } } })
assert(table.concat(status.lines):find("25") and table.concat(status.lines):find("18%%"))
local stale = run("/status")
stale.stale = true
reply("account/rateLimits/read", nil, "fixture error")
assert(not stale.accepted)

local agents = run("/agents", { index = 1 })
assert(agents.opened[1] == t and agents.opened[2] == t.id)
local child = { id = "child-1", cwd = root, status = { type = "active" } }
local children = run("/subagents", { index = 1, detail = true })
assert(reply("thread/list", { data = { child } }).ancestorThreadId == t.id)
local turn = { id = "child-turn", status = "completed", items = {
  { type = "fileChange", id = "file-item", status = "completed", changes = { { path = "dir/a.lua" } } },
  { type = "agentMessage", id = "msg", text = "child answer" },
} }
assert(reply("thread/turns/list", { data = { turn } }).threadId == child.id)
local path, owner
require("codex_workbench.ui").open_file = function(file, _, _, parent) path, owner = file, parent end
for row, line in ipairs(children.lines) do
  if line:find("dir/a.lua", 1, true) then
    vim.api.nvim_win_set_cursor(0, { row, 0 })
    vim.cmd("normal gf")
    break
  end
end
assert(path == root .. "/dir/a.lua" and owner == t and table.concat(children.lines):find("child answer"))
vim.api.nvim_buf_delete(children.buf, { force = true })
local side = run("/side 另一个问题")
local fork = reply("thread/fork", { thread = { id = "other", attachedToThreadId = t.id } })
assert(fork.attachToSource and fork.threadId == t.id and side.side[2] == "other" and side.side[3] == "另一个问题")
side = run("/side", { index = 2 })
assert(reply("thread/list", { data = { { id = "other", name = "Side" } } }).attachedToThreadId == t.id)
assert(side.side[2] == "other")
side = run("/side 问题")
reply("thread/fork", { thread = { id = "unexpected", attachedToThreadId = "wrong" } })
assert(side.error and not side.side)

local recap = run("/recap")
assert(reply("thread/sample", { text = "摘要", sourceTurnId = "first" }).expectedTurnId == "first")
assert(recap.lines[1] == "摘要" and #t.messages == 0)
assert(not run("/compact").accepted)
local compact = run("/compact", { ok = true })
reply("thread/compact/start", nil, "failed")
assert(compact.error and not compact.accepted)
assert(not run("/review").accepted)
assert(run("/review", { index = 3, text = "--not-a-commit" }).error)
for index, kind in ipairs({ "uncommittedChanges", "baseBranch", "commit", "custom" }) do
  local context = run("/review", { index = index, text = index == 3 and "c0ffee" or "main" })
  local review = reply("review/start", nil, "cancelled")
  assert(context.error and review.target.type == kind and review.threadId == t.id)
end
local review = run("/review 检查错误处理")
local started = { id = "review-turn", status = "inProgress", items = {} }
event("turn/started", { threadId = t.id, turn = started })
local review_request = reply("review/start", { reviewThreadId = t.id, turn = started })
assert(review.accepted and review_request.target.instructions == "检查错误处理" and review_request.delivery == "inline")
assert(threads.local_turns()[t] == started.id)
event("turn/completed", { threadId = t.id, turn = {
  id = started.id, status = "completed", items = { { type = "exitedReviewMode", id = "review", review = "结果" } },
} })
assert(t.messages[#t.messages].text == "结果" and not t.busy)

-- A missing, late or malformed receipt cannot leave an operation permanently busy.
local late = run("/review late")
local old_turn = { id = "already-ended", status = "completed", items = {} }
event("turn/completed", { threadId = t.id, turn = old_turn })
reply("review/start", { reviewThreadId = t.id, turn = old_turn })
assert(late.accepted and not t.sending and not t.busy and not t.operation)
local malformed = run("/review malformed")
reply("review/start", { reviewThreadId = "other", turn = started })
assert(malformed.error and not t.sending and not t.busy and not t.operation)
local early = run("/review early")
local next_turn = { id = "new-operation", status = "inProgress", items = {} }
reply("review/start", { reviewThreadId = t.id, turn = next_turn })
assert(early.accepted and threads.local_turns()[t] == next_turn.id)
event("turn/completed", { threadId = t.id, turn = { id = next_turn.id, status = "completed", items = {} } })
local noop = run("/goal clear", { ok = true })
reply("thread/goal/clear", { cleared = false })
assert(noop.error and not noop.accepted)

assert(run("/init", { ok = true }).sent:find("AGENTS.md", 1, true))
local file = root .. "/AGENTS.md"
vim.fn.writefile({ "original" }, file)
local existing = run("/init", { ok = true })
assert(existing.error and not existing.sent and vim.fn.readfile(file)[1] == "original")
package.loaded.diffview = { open = function(args)
  assert(vim.list_contains(args, "-C" .. root) and vim.list_contains(args, "--untracked-files=all"))
  vim.cmd.tabnew()
end }
assert(run("/diff").accepted and vim.t.workspace_layout_transient)
vim.cmd.tabclose()
assert(#calls == 0)
vim.fn.delete(root, "rf")
print("PASS: slash tasks")
