-- Offline capability probes for the design review. See docs/harness/README.md for the expected failures.
local script = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p")
local mode = arg[1]
assert(mode == "input" or mode == "control" or mode == "late", "Choose input, control or late")
local thread_id = "sample-thread"

local function fixture()
  local function send(data)
    io.stdout:write(vim.json.encode(data), "\n")
    io.stdout:flush()
  end
  local function event(name, data)
    data.threadId = thread_id
    send({ method = name, params = data })
  end
  local function turn(id, status)
    local n = vim.NIL
    event(status == "completed" and "turn/completed" or "turn/started", {
      turn = { id = id, status = status, items = {}, itemsView = "full", error = n,
        clientTurnId = n, rootTurnId = n, startedAt = n, completedAt = n, durationMs = n },
    })
  end
  local function patch(id)
    local path = id .. ".lua"
    local diff = ("diff --git a/%s b/%s\n--- a/%s\n+++ b/%s\n@@ -1 +1 @@\n-old\n+new\n"):format(path, path, path, path)
    event("turn/diff/updated", { turnId = id, diff = diff })
  end
  for line in io.lines() do
    local r = vim.json.decode(line)
    if r.method == "initialize" then
      send({ id = r.id, result = vim.empty_dict() })
    elseif r.method == "thread/start" then
      send({ id = r.id, result = { thread = { id = thread_id, cwd = r.params.cwd, turns = {} } } })
      if mode == "input" then
        turn("B", "inProgress")
        event("thread/status/changed", { status = { type = "active", activeFlags = { "waitingOnUserInput" } } })
        send({ id = "ask", method = "item/tool/requestUserInput", params = {
          threadId = thread_id, turnId = "B", itemId = "question", isBlocking = true, autoResolutionMs = vim.NIL,
          questions = { { id = "target", header = "Target", question = "Which file?", isOther = false,
            isSecret = false, options = { { label = "B", description = "B.lua" }, { label = "A", description = "A.lua" } } } },
        } })
      else
        turn("A", "inProgress")
        patch("A")
        turn("A", "completed")
        turn("B", "inProgress")
        patch("B")
        if mode == "late" then patch("A") end -- Deliberate fault injection.
        turn("B", "completed")
      end
    elseif r.id == "ask" and not r.method then
      assert(vim.fn.writefile({ vim.json.encode(r) }, "response.tmp") == 0)
      assert(vim.uv.fs_rename("response.tmp", "response.json"))
    end
  end
end
if arg[2] == "fixture" then return fixture() end

dofile(vim.fs.dirname(script) .. "/runtime.lua")
local threads = require("codex_workbench.threads")
local chat = require("codex_workbench.chat")
local changes = require("codex_workbench.changes")
local root = assert(vim.uv.fs_mkdtemp(vim.fn.tempname() .. "XXXXXX"))
local reply_path = root .. "/response.json"
local snapshots = {}
local function observe(t)
  if not t.busy then return end
  local entry = changes.items(t)[1]
  local state = ("turn=%s hunk=%s status=%s"):format(t.turn_id, entry and entry.path or "-", chat.status(t))
  if snapshots[#snapshots] ~= state then snapshots[#snapshots + 1] = state end
end

local function run()
  -- The fixture offers B first. This exercises the adapter, not an actual UI.
  vim.ui.select = function(items, _, cb) cb(items[1], 1) end
  threads.setup({ inline_activity = true, command = { vim.v.progpath, "-l", script, mode, "fixture" },
    timeout = 2000 }, observe)
  local t, err
  threads.attach(root, nil, function(thread, reason) t, err = thread, reason end)
  local done = vim.wait(3500, function()
    if err then return true end
    if mode == "input" then
      local requests = require("codex_workbench.requests")
      if requests.count() > 0 then requests.open() end
      return vim.uv.fs_stat(reply_path) ~= nil
    end
    return t and t.finished and t.finished.B ~= nil
  end, 10)
  for _, state in ipairs(snapshots) do print(state) end
  assert(not err, err)
  assert(done, "No response or completion observed")
  if mode == "input" then
    local reply = vim.json.decode(vim.fn.readfile(reply_path)[1])
    print("client response: " .. vim.json.encode(reply))
    assert(vim.deep_equal(vim.tbl_get(reply, "result", "answers", "target", "answers"), { "B" }),
      "The request did not receive the selected answer")
  else
    local entry = changes.items(t)[1]
    assert(entry and entry.turn_id == "B" and entry.path == "B.lua", "Latest Hunks must belong to turn B")
  end
end

local ok, err = xpcall(run, debug.traceback)
threads.stop()
vim.fn.delete(root, "rf")
assert(ok, err)
print("PASS: probe " .. mode)
