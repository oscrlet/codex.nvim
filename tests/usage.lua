-- S19. Drive the real thread events with deliberately reordered RPC replies.
dofile(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h") .. "/runtime.lua")
local calls, events, refreshed = {}, nil, 0
local function request(method, params, reply)
  calls[#calls + 1] = { method = method, params = params, reply = reply }
end
package.loaded["codex_workbench.rpc"] = { new = function(opts)
  events = opts
  return { request = request }
end }
local usage = require("codex_workbench.usage")
local threads = require("codex_workbench.threads")
local progress = require("codex_workbench.progress")
threads.setup({}, function() end, function() refreshed = refreshed + 1 end)
local function take(id)
  local call = assert(table.remove(calls, 1))
  assert(call.method == "account/rateLimits/read" and call.params.excludeResetCreditDetails and call.params.threadId == id)
  return call.reply
end
local function window(used, minutes, reset)
  return { usedPercent = used, windowDurationMins = minutes or 10080, resetsAt = reset or vim.NIL }
end
local function push(limits)
  events.on_message("account/rateLimits/updated", { rateLimits = limits })
end

local root = vim.uv.cwd()
local draft = { root = root }
threads.watch_status(draft)
threads.watch_status(draft)
local config = table.remove(calls, 1)
assert(config.method == "config/read" and config.params.cwd == root and #calls == 0)
config.reply({ config = { model = "configured", model_provider = vim.NIL, model_reasoning_effort = "high", secret = "secret" } })
assert(threads.model_label(draft) == "configured · high" and not draft.model and not draft.id)
assert(not vim.inspect(draft):find("secret"))
local slow = take(nil)
local a, b = threads.get(root, "A"), threads.get(root, "B")
for _, t in ipairs({ a, b }) do
  t.loaded, t.model_provider, t.model = true, "openai", "active"
  threads.watch_status(t)
end
assert(#calls == 0, "duplicated the in-flight query")
push({ limitId = "codex", primary = vim.NIL, secondary = window(40) })
slow({ rateLimits = { primary = window(1) } })
push({ primary = window(30, 300), secondary = vim.NIL })
push({ limitId = "other", primary = window(2) })
assert(usage.remaining(a) == 60 and usage.remaining(b) == 60 and usage.remaining(draft) == 60)
local win, buf = vim.api.nvim_get_current_win(), vim.api.nvim_get_current_buf()
progress.setup(vim.api.nvim_create_augroup("Usage", {}), function() return a end)
assert(vim.wait(500, function() return progress.title():find("A$") end))
local title = "Codex · " .. threads.label(a.meta)
assert(title == "Codex · A")
assert(vim.deep_equal(progress.snapshot(win, buf), { model = "active", weekly = 60 }))
a.retired = true
assert(progress.snapshot(win, buf) == nil and progress.title() == "Neovim")
a.retired = nil
for _ = 1, 100 do
  assert(progress.snapshot(win, buf).weekly == 60)
  threads.watch_status(a)
end
assert(#calls == 0)
local function report(result, err)
  local done
  usage.report(a, request, function(_, error) done = error or true end)
  take(a.id)(result, err)
  assert(done == (err or true))
end
report({ rateLimitsByLimitId = { codex = { primary = window(100) } }, rateLimits = { primary = window(7) } })
assert(progress.snapshot(win, buf).weekly == 0)
report({ rateLimits = { primary = window(0, 300), secondary = window(10, vim.NIL) } })
assert(not usage.remaining(a) and progress.snapshot(win, buf).weekly == false)
report({ rateLimits = { secondary = window(1, 10080, os.time() - 10) } })
threads.watch_status(b)
assert(not usage.remaining(b) and #calls == 0, "expired snapshots must not cause repeated reads")
report(nil, "unavailable")
assert(not usage.remaining(a) and not a.error)
report({ rateLimits = { primary = window(20) } })
events.on_message("thread/settings/updated", { threadId = b.id,
  threadSettings = { model = "another", modelProvider = "other", effort = "low" } })
take(b.id)({ rateLimits = { secondary = window(10) } })
push({ primary = window(3) })
assert(usage.remaining(a) == 80 and usage.remaining(b) == 90)
threads.watch_status(b)
local stale = take(b.id)
events.on_message("account/updated", {})
stale({ rateLimits = { primary = window(0) } })
assert(refreshed == 1 and not usage.remaining(a) and not usage.remaining(b))
threads.watch_status(a)
take(a.id)({ rateLimits = { primary = window(0) } })
assert(usage.remaining(a) == 100)
events.on_disconnect("gone", 1)
threads.watch_status(a)
assert(not usage.remaining(a) and #calls == 0 and not a.loaded)
print("PASS: status usage, shared reads, push ordering, reset, account and provider isolation")
