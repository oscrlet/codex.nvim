-- Workspace owns the layout. Only documents actually opened here belong
-- to this index; listing server history must never allocate a transcript.
local M = {}
local api = vim.api
local scope = require("codex_workbench.scope")
local chat = require("codex_workbench.chat")
local document = require("codex_workbench.document")
local threads = require("codex_workbench.threads")
local tracked = {}
local discard_on_exit = false

-- Workspace also saves the layout during VimLeavePre, after ExitPre.
function M.discarding()
  return discard_on_exit and vim.v.exiting ~= vim.NIL
end

function M.track(session, t)
  local key = session or ""
  tracked[key] = tracked[key] or {}
  local projects = tracked[key]
  projects[t.root] = projects[t.root] or {}
  -- A draft keeps its table identity when assigned a server thread id.
  projects[t.root][t] = true
end

local function documents(session, root)
  local projects = tracked[session or ""]
  return projects and projects[root] or {}
end

function M.contains(session, t)
  return documents(session, t.root)[t] == true
end

function M.known(session, root)
  local ids = {}
  for t in pairs(documents(session, root)) do
    if t.id then ids[t.id] = true end
  end
  return ids
end

-- A thread can belong to more than one open Workspace. Update their
-- existing records even if the user switched away before the RPC returned.
function M.update_thread(root, id, label)
  local current = scope.session()
  scope.update_thread(current, root, id, label)
  for key, projects in pairs(tracked) do
    local docs = projects[root]
    if docs then
      if key ~= (current or "") then scope.update_thread(key ~= "" and key or nil, root, id, label) end
      if not label then
        for t in pairs(docs) do if t.id == id then docs[t] = nil end end
      end
    end
  end
end

local function live(t)
  local buf = t.transcript
  return buf and api.nvim_buf_is_loaded(buf) and chat.current(buf) == t
end

-- Before its first send a document has a local key, never a server id.
-- Keep this key through Save As and ignore a stale pointer after promotion.
function M.draft(session, root, include_open)
  local key, name = scope.draft_key(session, root)
  for t in pairs(documents(session, root)) do
    if t.draft_key and (t.id or live(t)) then
      if not t.id and ((include_open and vim.bo[t.transcript].buflisted) or document.has_draft(t) or t.local_name) then
        return t.draft_key, t, t.local_name
      end
      if t.draft_key == key then key = nil end
    end
  end
  return key, nil, key and name
end

local function each(session, visit)
  for _, project in pairs(tracked[session or ""] or {}) do
    for t in pairs(project) do visit(t) end
  end
end

function M.each_open(session, visit)
  each(session, function(t)
    if live(t) and vim.bo[t.transcript].buflisted then visit(t) end
  end)
end

local function save(session)
  local records, drafts, ok = {}, {}, true
  each(session, function(t)
    if not live(t) then return end
    -- This is a local document write, never a user submission.
    if vim.bo[t.transcript].modified and not chat.save_document(t) then
      ok = false
      return
    end
    if t.id then
      records[t.root] = records[t.root] or {}
      records[t.root][t.id] = { name = threads.label(t.meta), has_draft = document.has_draft(t) }
    end
    if t.draft_key and drafts[t.root] == nil then
      local key, _, name = M.draft(session, t.root)
      drafts[t.root] = name and { key = key, name = name } or key or false
    end
  end)
  if not ok or not next(records) and not next(drafts) then return ok end
  return scope.update_opened(session, records, drafts)
end

function M.setup(group)
  local previous = scope.session()
  api.nvim_create_autocmd("User", {
    group = group,
    pattern = { "WorkspaceSessionSaved", "WorkspaceSessionLoaded", "WorkspaceSessionRenamed", "WorkspaceSessionDeleted" },
    callback = function(event)
      local session, data = scope.session(), event.data or {}
      if event.match == "WorkspaceSessionSaved" then
        if previous ~= session then
          each(previous, function(t) M.track(session, t) end)
        end
        if not M.discarding() then save(session) end
      elseif event.match == "WorkspaceSessionLoaded" then
        if previous ~= session then save(previous) end
      elseif event.match == "WorkspaceSessionRenamed" and data.from and data.to then
        tracked[data.to], tracked[data.from] = tracked[data.from], nil
      elseif event.match == "WorkspaceSessionDeleted" and data.name then
        tracked[data.name] = nil
      end
      previous = session
    end,
  })
  -- ExitPre doesn't expose :quit's bang. Only bypass the snapshot for an
  -- explicit standalone discard command, never :wq! or a command chain.
  local discard, force = { q = true, quit = true, qa = true, qall = true, quitall = true }, false
  api.nvim_create_autocmd("CmdlineLeave", { group = group, pattern = ":", callback = function()
    force = not vim.v.event.abort and discard[vim.fn.getcmdline():match("^%s*(%a+)!%s*$")]
    if force then vim.schedule(function() force = false end) end
  end })
  -- ExitPre runs before :qa's modified-buffer check and skips ordinary
  -- split closes. Preserve the current window even on a snapshot conflict.
  api.nvim_create_autocmd("ExitPre", { group = group, callback = function()
    discard_on_exit = force
    if not force and not save(scope.session()) then error("Could not save the local Codex document", 0) end
  end })
end

return M
