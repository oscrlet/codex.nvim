local scope = require("codex_workbench.scope")
local service = require("codex_workbench.slash.service_rpc")
local sessions = require("codex_workbench.slash.sessions")

local function pwd(c)
  c.report("Working directory", {
    "Codex · " .. service.cwd(c),
    "Project · " .. c.thread.root,
    "Neovim window · " .. vim.fn.getcwd(),
  })
end

local function resolve(c, path)
  path = vim.trim(path)
  if path == "" or path:find("%c") then return end
  if path == "~" or path:sub(1, 2) == "~/" then path = vim.uv.os_homedir() .. path:sub(2) end
  if not vim.startswith(path, "/") then path = vim.fs.joinpath(service.cwd(c), path) end
  return scope.root(path)
end

-- The project root keys RPC ownership, documents and snapshots. Changing a
-- loaded thread's cwd in place would make its next resume belong to two roots.
local function focus(root)
  local projects = require("workspace.project")
  local session = require("workspace.session")
  local tab = require("workspace.tab")
  local project = projects.find_by_root(root) or projects.register({ path = root })
  if vim.list_contains(session.projects(), project.id) then
    session.focus_project(project.id)
  else
    tab.add_project(nil, project.id)
    tab.switch_active(project.id)
  end
  if tab.current().active_project_id ~= project.id or scope.root(project.root) ~= root then
    error("Workspace did not switch to the target project")
  end
end

local function open(c, root, id)
  if not c.current() then return end
  if vim.fn.isdirectory(root) ~= 1 then return c.fail("Target directory is no longer available") end
  local ok, err = pcall(focus, root)
  if not ok then return c.fail("Could not switch projects · " .. tostring(err)) end
  local opened
  if id then opened = c.actions.activate(root, id) else opened = c.actions.new_project(root) end
  if not opened then return c.fail("Project switched but chat could not open" .. (id and " · /resume " .. id or "")) end
  c.done()
end

local function cd(c, arg)
  local function change(path)
    local root = resolve(c, path)
    if not root or vim.fn.isdirectory(root) ~= 1 then return c.fail("Working directory does not exist") end
    if root == c.thread.root then return service.success(c, "Already in this project · " .. root) end
    c.confirm("Switch to workspace project " .. root .. " and open its draft? Keep the original thread and directory.", function()
      open(c, root)
    end)
  end
  if arg ~= "" then return change(arg) end
  c.input({ prompt = "Working directory", default = service.cwd(c) .. "/", completion = "dir" }, change)
end

local function git(c, args, callback)
  if vim.fn.executable("git") == 0 then return c.fail("git not found") end
  local cmd = vim.list_extend({ "git", "-C", service.cwd(c), "worktree" }, args)
  vim.system(cmd, {}, vim.schedule_wrap(function(result)
    if result.code ~= 0 then return c.fail("git worktree failed · " .. vim.trim(result.stderr or "")) end
    callback(result.stdout or "")
  end))
end

local function choose(c, root, create)
  local choices = { "Open a chat draft in the target project" }
  if c.thread.id then choices[2] = "Fork from this thread's server history" end
  local prompt = (create and "Create a detached worktree at HEAD and switch projects · " or "Switch worktree project · ") .. root
  c.select(choices, { prompt = prompt }, function(_, index)
    local function proceed()
      if not c.current() then return end
      if index == 2 then return sessions.fork(c, root, function(id) open(c, root, id) end) end
      open(c, root)
    end
    if not create then return proceed() end
    if vim.uv.fs_lstat(root) then return c.fail("Target already exists. Worktree not created.") end
    git(c, { "add", "--detach", "--", root, "HEAD" }, function()
      vim.notify("Created Git worktree · " .. root, vim.log.levels.INFO, { title = "Codex" })
      proceed()
    end)
  end)
end

local function worktree(c, arg)
  git(c, { "list", "--porcelain", "-z" }, function(raw)
    if not c.current() then return end
    local items = {}
    for _, block in ipairs(vim.split(raw, "\0\0", { plain = true, trimempty = true })) do
      local path = block:match("^worktree ([^%z]+)")
      if path and not path:find("%c") and not block:find("%zbare") and not block:find("%zprunable") then
        local branch = block:match("%zbranch refs/heads/([^%z]+)") or "HEAD"
        items[#items + 1] = { root = scope.root(path), label = branch .. " · " .. path }
      end
    end
    local function target(value)
      local root = resolve(c, value)
      if not root then return c.fail("Invalid worktree path") end
      for _, item in ipairs(items) do
        if item.root == root then return choose(c, root, false) end
      end
      if vim.uv.fs_lstat(root) then return c.fail("Target exists outside this repository's worktrees") end
      choose(c, root, true)
    end
    if arg ~= "" then return target(arg) end
    table.insert(items, 1, { label = "New worktree" })
    c.select(items, { prompt = "Git worktrees", format_item = function(item) return item.label end }, function(item)
      if item.root then return choose(c, item.root, false) end
      c.input({ prompt = "New worktree directory", default = c.thread.root .. "-codex" }, target)
    end)
  end)
end

local function exit(c)
  local t = c.thread
  if t.busy or t.sending or t.submission or t.submitting or t.pending_label or t.approval or t.queued or t.loading
      or t.setting_model or t.session_mutation or t.applying_context or t.context_transaction then
    return c.fail("Finish running tasks or pending requests first. Use /interrupt to stop the current turn.")
  end
  if t.storage_error or vim.bo[c.buf].modified then return c.fail("Chat has unsaved changes. Window kept open.") end
  local docs = require("workbench.documents")
  local fallback
  for _, item in ipairs(docs.buffer_items(c.win)) do
    if item.buf ~= c.buf then fallback = item.buf; break end
  end
  -- Keep the live snapshot available to Router, even for a never-sent draft.
  if fallback then
    local ok, err = docs.go(fallback, c.win)
    if not ok then return c.fail(err or "Could not leave this chat") end
  else
    -- Empty, unnamed buffers are intentionally excluded from Documents.
    vim.api.nvim_win_set_buf(c.win, vim.api.nvim_create_buf(true, false))
  end
  c.done()
  if #vim.fn.win_findbuf(c.buf) == 0 then vim.bo[c.buf].buflisted = false end
end

return {
  { label = "/pwd", description = "Show thread, project and window directories", run = pwd },
  { label = "/cd", description = "Switch projects and open a draft, keeping the original thread [directory]", arguments = true, run = cd },
  { label = "/worktree", description = "Select or create a Git worktree and open a draft or fork [directory]", arguments = true, run = worktree },
  { label = "/exit", description = "Close chat view and keep the editor, draft and history", run = exit },
}
