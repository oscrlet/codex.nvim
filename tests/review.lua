-- Real thread dispatch with a fake transport. A result belongs to the
-- Workspace that started its turn, independent of the currently visible tab.
dofile(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h") .. "/runtime.lua")
local root, name, events = vim.uv.cwd(), "A"
local function result(id)
  return { type = "agentMessage", id = "answer:" .. id, text = "A result" }
end
local client = { generation = function() return 1 end }
function client.request(method, _, reply)
  if method == "thread/resume" then
    reply({ thread = { id = "chat", cwd = root } })
  else
    assert(method == "thread/turns/list")
    reply({ data = { { id = "old", status = "completed", items = { result("old") } } } })
  end
end
package.loaded["workspace.session"] = { current = function() return name end }
package.loaded["workspace.scope"] = { session_roots = function() return { root } end }
package.loaded["codex_workbench.rpc"] = { new = function(opts) events = opts return client end }
local threads = require("codex_workbench.threads")
local review = require("codex_workbench.review")
local scope = require("codex_workbench.scope")
local requests = require("codex_workbench.requests")
local group = vim.api.nvim_create_augroup("TestReview", {})
scope.setup(group, function() end)
review.setup(group)
threads.setup({ inline_activity = true }, function() end)
local t
threads.attach(root, "chat", function(thread, err) t = assert(thread, err) end)
local function workspace(to, event, data)
  name = to
  vim.api.nvim_exec_autocmds("User", { pattern = event or "WorkspaceSessionLoaded", data = data or { name = to } })
end
local function start(id)
  events.on_message("turn/started", { threadId = t.id, turn = { id = id } })
  assert(review.state(t) == "working")
end
local function finish(id, status, items)
  events.on_message("turn/completed", { threadId = t.id,
    turn = { id = id, status = status or "completed", items = items or { result(id) } } })
end

assert(t.loaded and #t.messages == 1 and review.state(t) == "quiet")
finish("old")
assert(not review.latest(t), "history replay lit the indicator")
start("one")
events.on_message("thread/status/changed", { threadId = t.id,
  status = { type = "active", activeFlags = { "waitingOnUserInput" } } })
assert(review.state(t) == "quiet" and requests.count() == 0, "status alone is not an actionable request")
finish("one")
assert(review.state(t) == "review" and review.latest(t) == "one")
start("two")
events.on_message("item/agentMessage/delta", { threadId = t.id, turnId = "two", itemId = "delta", delta = "Second" })
finish("two", nil, {})
assert(review.pending(t, "one") and review.latest(t) == "two")
start("three")
requests.push(t, "item/commandExecution/requestApproval", { turnId = "three" }, 2, client, function() end)
assert(t.pending_label and review.state(t) == "review")
assert(review.confirm(t, "one") and not review.confirm(t, "one"))
finish("one")
assert(not review.pending(t, "one") and review.pending(t, "two") and requests.count() == 1)
requests.invalidate(client, function() return true end)
assert(review.state(t) == "working" and review.latest(t) == "two")
finish("three", "interrupted")
assert(review.confirm(t, "two") and review.state(t) == "quiet")
start("failed")
finish("failed", "failed")
start("empty")
finish("empty", nil, { { type = "userMessage", id = "user", content = {} } })
assert(not review.latest(t))

start("background")
workspace("B")
finish("background")
assert(not review.latest(t))
workspace("A")
assert(review.latest(t) == "background")
start("ongoing")
workspace("C", "WorkspaceSessionRenamed", { from = "A", to = "C" })
finish("ongoing")
assert(review.pending(t, "background") and review.latest(t) == "ongoing")
-- A second reader has no access to the first one's in-memory cache.
package.loaded["codex_workbench.scope"] = nil
local fresh = require("codex_workbench.scope")
assert(vim.deep_equal(fresh.reviews("C", root, t.id), { "background", "ongoing" }))
assert(#fresh.reviews("A", root, t.id) == 0 and #fresh.reviews("C", root, "other") == 0)
assert(review.confirm(t, "ongoing") and review.latest(t) == "background")
workspace(nil, "WorkspaceSessionDeleted", { name = "C" })
assert(#scope.reviews("C", root, t.id) == 0)
-- The local client lost the start reply. Reconciliation finds the result
-- by clientId and a late stream event must not mark it twice.
workspace("D")
local submission
function client.request(method, params, reply)
  if method == "turn/start" then
    submission = params.clientUserMessageId
    reply(nil, "timeout", { written = true })
  elseif method == "thread/resume" then
    reply({ thread = { id = "chat", cwd = root } })
  else
    assert(method == "thread/turns/list")
    reply({ data = {
      { id = "found", status = "completed", items = {
        { type = "userMessage", id = "msg", clientId = submission, content = {} }, result("found"),
      } },
      { id = "running", status = "inProgress", items = {} },
    } })
  end
end
threads.send(t, "find me", function(err) assert(not err) end)
assert(vim.wait(500, function() return review.latest(t) == "found" end))
assert(review.confirm(t, "found"))
finish("found")
assert(not review.latest(t))
t.loaded = false
threads.attach(root, t.id, function(thread, err) assert(thread == t, err) end)
assert(t.turn_id == "running" and review.state(t) == "working")
workspace("E")
finish("running")
assert(not review.latest(t))
workspace("D")
assert(review.latest(t) == "running")
print("PASS: review state")
