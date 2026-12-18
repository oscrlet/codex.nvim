local threads = require("codex_workbench.threads")
local scope = require("codex_workbench.scope")
local document = require("codex_workbench.document")
local ui = require("codex_workbench.ui")
local resume = require("codex_workbench.slash.resume")
local M = {}

local function notice(text)
  vim.notify(text, vim.log.levels.INFO, { title = "Codex" })
end

local function update(t, root, id, label)
  require("codex_workbench.catalog").update(root, id, label)
  require("codex_workbench.archive").update_thread(root, id, label)
  if t then
    require("codex_workbench.chat").changed(t)
  else
    vim.api.nvim_exec_autocmds("User", { pattern = "CodexWorkbenchChanged", data = { root = root, thread_id = id } })
  end
end

-- A notification can precede the acknowledgement or arrive for a closed
-- document. Never use the current buffer to determine the target.
function M.renamed(t, params, root)
  local id, name = params.threadId, params.threadName
  root = root or t and t.root
  if type(id) ~= "string" or id == "" or not root then return end
  if t and (t.retired or t.id ~= id or t.root ~= root) then return end
  if type(name) ~= "string" then name = nil end
  if t then
    local pending = t.renaming
    if pending and pending.name then pending.observed = name or false end
    if t.meta.name == name then return end
    t.meta.name = name
  end
  update(t, root, id, threads.label(t and t.meta or { id = id, name = name }))
end

local function set_name(t, request, name, callback)
  local root, id = t.root, t.id
  local pending = { name = name }
  t.renaming = pending
  local function finish(err)
    if t.renaming ~= pending then return end
    t.renaming = nil
    if err then return callback(err) end
    if t.id ~= id or t.root ~= root or pending.observed ~= nil and pending.observed ~= name then
      return callback("Thread or title changed. Check and try again.")
    end
    t.local_name = nil
    if pending.observed == nil then M.renamed(t, { threadId = id, threadName = name }, root) end
    callback()
  end
  request("thread/name/set", { threadId = id, name = name }, function(result, err, detail)
    if not err and type(result) == "table" then return finish() end
    if err and (not detail or detail.kind == "server" or not detail.written) then return finish(err) end
    -- Never retry a write with an unknown outcome. A metadata read can
    -- confirm it without adding a turn, resuming, or moving focus.
    request("thread/read", { threadId = id, includeTurns = false }, function(read, read_err)
      local meta = type(read) == "table" and read.thread
      if not read_err and type(meta) == "table" and meta.id == id and scope.root(meta.cwd) == root
          and meta.name == name then return finish() end
      finish("Rename not confirmed · " .. (read_err or err or "Invalid response"))
    end)
  end)
end

-- First submission already created a thread. Sync the draft title separately
-- and never start or retry the user's turn on behalf of a rename.
function M.promoted(t, request)
  if not t.local_name then return end
  local name = t.local_name
  set_name(t, request, name, function(err)
    if err then return ui.notify("Draft title not synced · " .. err .. " · Retry with /rename " .. name) end
    if t.transcript and vim.api.nvim_buf_is_loaded(t.transcript) and not vim.bo[t.transcript].modified then
      require("codex_workbench.chat").save_document(t)
    end
  end)
end

local function rename(c, arg)
  local t = c.thread
  local function apply(value)
    local name = vim.trim(value)
    if name == "" or name:find("%c") then return c.fail("Enter a nonempty single-line title") end
    if t.renaming or t.session_mutation or t.loading or t.retired then return c.fail("Cannot rename this thread right now") end
    if not t.id then
      t.meta.name, t.local_name = name, name
      c.done()
      return notice("Local draft named · " .. name)
    end
    if not t.loaded then return c.fail(select(2, ui.history_status(t))) end
    set_name(t, c.request, name, function(err)
      if err then return c.fail(err) end
      c.done()
      notice("Renamed · " .. name)
    end)
  end
  if arg ~= "" then return apply(arg) end
  local name = t.local_name or t.meta.name
  if type(name) ~= "string" and type(t.meta.preview) == "string" then name = threads.label(t.meta) end
  c.input({ prompt = "Codex · Conversation name", default = type(name) == "string" and name or "" }, apply)
end

local function available(t)
  if not t.id then return "Send a message from the local draft first" end
  if not t.loaded then return select(2, ui.history_status(t)) end
  if t.renaming or t.session_mutation or t.busy or t.sending or t.submission or t.submitting or t.pending_label
      or t.queued or t.approval or t.setting_model or t.applying_context or t.context_transaction or t.loading or t.retired then
    return "Finish the current thread operation first"
  end
end

local function remove(c, action)
  local t = c.thread
  local root, id = t.root, t.id
  local function check()
    local err = available(t)
    if err then return err end
    if t.id ~= id or t.root ~= root then return "Thread changed" end
    if t.context_dirty or t.storage_error or #t.contexts > 0 then return "Resolve local context edits and source attachments first" end
  end
  local problem = check()
  if problem then return c.fail(problem) end
  local deleting = action == "delete"
  local verb = deleting and "Permanently delete" or "Archive"
  local prompt = ("%s · %s · %s? Local snapshot will be kept%s · %s · %s"):format(verb, vim.fs.basename(root), id:sub(-8),
    deleting and ". Remote deletion cannot be undone" or ". Restore with /resume --archived", threads.label(t.meta), root)
  c.confirm(prompt, function()
    local err = check()
    if err then return c.fail(err) end
    t.session_mutation = { action = action }
    c.request("thread/" .. action, { threadId = id }, function(result, failure)
      t.session_mutation = nil
      if failure or type(result) ~= "table" then return c.fail(failure or verb .. " not confirmed") end
      local here = c.current()
      c.done()
      t.retired, t.loaded = action, false
      if here then c.actions.new() end
      -- Never wipe a transcript, change another window, or unlink a snapshot.
      if t.transcript and vim.api.nvim_buf_is_loaded(t.transcript) and not vim.bo[t.transcript].modified
          and not document.has_draft(t) then
        vim.bo[t.transcript].buflisted = false
      end
      update(t, root, id, nil)
      notice((deleting and "Deleted · " or "Archived · ") .. id:sub(-8))
    end)
  end)
end

-- A regular fork and a worktree fork share the same ownership rules. Use
-- the destination server so resume reuses its writer without moving the source.
function M.fork(c, root, open)
  local t, id = c.thread, c.thread.id
  local err = available(t)
  if err then return c.fail(err) end
  t.session_mutation = { action = "fork" }
  threads.request({ root = root }, "thread/fork",
    { threadId = id, cwd = root, excludeTurns = true, deferGoalContinuation = true },
    function(result, failure)
      t.session_mutation = nil
      local meta = type(result) == "table" and result.thread
      if failure then return c.fail(failure) end
      if type(meta) ~= "table" or type(meta.id) ~= "string" or meta.id == "" or meta.id == id
          or scope.root(meta.cwd) ~= root or type(meta.forkedFromId) == "string" and meta.forkedFromId ~= id then
        return c.fail("Invalid fork response. Check the thread history first.")
      end
      require("codex_workbench.catalog").update(root, meta.id, threads.label(meta), meta.updatedAt)
      local here = c.current()
      if here and open then return open(meta.id) end
      c.done()
      if not here or not c.actions.activate(root, meta.id) then
        notice("Fork created · " .. root .. " · /resume " .. meta.id)
      end
    end)
end

local function new(c)
  if not c.actions.new() then return c.fail("Could not open a new draft") end
  c.done()
  local t = require("codex_workbench.chat").current()
  if t and document.has_draft(t) then notice("Unsent draft kept for this project") end
end

M[1] = { label = "/new", description = "Open a new thread draft and keep unsent text", run = new }
M[2] = { label = "/clear", description = "Switch to a new chat and keep the original thread and local draft", run = new }
M[3] = resume
M[4] = { label = "/rename", description = "Rename the current chat or local draft [title]", arguments = true, run = rename }
M[5] = { label = "/fork", description = "Fork this thread from its server history",
  run = function(c) M.fork(c, c.thread.root) end }
M[6] = { label = "/archive", description = "Archive this thread. Use /resume to restore it.",
  run = function(c) remove(c, "archive") end }
M[7] = { label = "/delete", description = "Permanently delete the remote thread after confirmation and keep a local snapshot",
  run = function(c) remove(c, "delete") end }
return M
