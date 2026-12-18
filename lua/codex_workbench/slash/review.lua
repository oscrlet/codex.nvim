local service = require("codex_workbench.slash.service_rpc")
local threads = require("codex_workbench.threads")

local function diff(c)
  local before = vim.api.nvim_get_current_tabpage()
  local ok, err = pcall(function()
    require("diffview").open({ "-C" .. service.cwd(c), "--untracked-files=all" })
  end)
  if not ok then return c.fail("Could not open Diffview · " .. err) end
  if vim.api.nvim_get_current_tabpage() == before then return c.fail("Could not open worktree diff. Check the Git project.") end
  vim.t.workspace_layout_transient = true
  c.done()
end

local function idle(c)
  local t = c.thread
  if t.busy or t.sending or t.submission or t.applying_context or t.context_transaction then
    c.fail("Session running or awaiting confirmation. Try again later.")
    return false
  end
  return true
end

local function start(c, method, params, receipt)
  c.ensure(function(t)
    if not idle(c) then return end
    params.threadId = t.id
    threads.start_operation(t, method, params, function(err)
      if err then return c.fail(err) end
      service.success(c, receipt)
    end)
  end)
end

local function review(c, arg)
  if not idle(c) then return end
  local function submit(target)
    start(c, "review/start", { target = target, delivery = "inline" }, "Review started")
  end
  if arg ~= "" then return submit({ type = "custom", instructions = arg }) end
  c.select({ "Uncommitted changes", "Compare against a base branch", "Specific commit", "Custom review instructions" },
    { prompt = "Codex · Review scope" }, function(_, index)
      if index == 1 then return submit({ type = "uncommittedChanges" }) end
      local prompt = ({ [2] = "Base branch", [3] = "Commit SHA", [4] = "Review instructions" })[index]
      c.input({ prompt = prompt }, function(text)
        text = vim.trim(text)
        if text == "" then return c.fail(prompt .. " cannot be empty") end
        if index == 2 then
          if text:match("^%-") or text:find("%s") then return c.fail("Invalid base branch name") end
          submit({ type = "baseBranch", branch = text })
        elseif index == 3 then
          if not text:match("^%x+$") or #text < 4 or #text > 64 then return c.fail("Invalid commit SHA") end
          submit({ type = "commit", sha = text, title = vim.NIL })
        else
          submit({ type = "custom", instructions = text })
        end
      end)
    end)
end

local function compact(c)
  if not idle(c) then return end
  if not c.thread.id then return c.fail("No conversation to compact in this draft") end
  c.confirm("Compact model context for this thread and keep the local chat and draft?", function()
    start(c, "thread/compact/start", {}, "Context compaction requested")
  end)
end

local function recap(c)
  local t = c.thread
  if not t.id then return c.fail("Start a conversation first") end
  c.ensure(function()
    local turn = t.turn_id or (t.turns and t.turns[#t.turns])
    if not turn then return c.fail("No turns to recap yet") end
    -- Sample the selected turn without writing a message, changing history or compacting.
    c.request("thread/sample", {
      threadId = t.id, expectedTurnId = turn, allowInProgressTurn = true, disableMcp = true,
      prompt = "仅根据现有对话，用用户的语言简要回顾目标、已完成的工作、重要决定和下一步。只回复摘要，不调用工具。",
    }, function(result, err)
      if err then return c.fail(err) end
      if not c.current() then return end
      if type(result) ~= "table" or result.sourceTurnId ~= turn or type(result.text) ~= "string"
          or vim.trim(result.text) == "" then
        return c.fail("Could not get the recap")
      end
      c.report("Conversation recap", vim.split(result.text, "\n", { plain = true }), "markdown")
    end)
  end)
end

local function init(c)
  local path = vim.fs.joinpath(service.cwd(c), "AGENTS.md")
  local stat, _, code = vim.uv.fs_lstat(path)
  if stat then return c.fail(path .. " already exists. Use /mention to request revisions.") end
  if code ~= "ENOENT" then return c.fail("Could not check whether the file exists · " .. path) end
  c.confirm("Ask Codex to inspect this project and create " .. path .. "? Use /diff to review the result.", function()
    if vim.uv.fs_lstat(path) then return c.fail("AGENTS.md already exists. Creation canceled.") end
    c.prompt("检查当前项目的目录、构建和测试命令、编码规范及已有贡献指南，"
      .. "在当前工作目录新建简明、适用于本项目的 AGENTS.md。只写有依据的内容。"
      .. "如果该文件已存在请停止，不得覆盖。只修改此文件，完成后说明依据与待确认项。")
  end)
end

return {
  { label = "/diff", description = "Show worktree and untracked files in Diffview", run = diff },
  { label = "/review", description = "Choose a review scope or provide review instructions", arguments = true, run = review },
  { label = "/compact", description = "Compact this thread's model context", run = compact },
  { label = "/recap", description = "Summarize the conversation without changing history", run = recap },
  { label = "/init", description = "Ask Codex to create AGENTS.md for this project", run = init },
}
