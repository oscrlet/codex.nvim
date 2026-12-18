-- Human acknowledgement is distinct from reading history or answering an
-- App Server request. Only IDs of outstanding results belong to the Workspace.
local M = {}
local scope = require("codex_workbench.scope")
local owners = setmetatable({}, { __mode = "k" })

local function workspace()
  return scope.session() or ""
end

-- The project client may finish a turn after its Workspace loses focus.
function M.begin(t, id)
  local owner = owners[t]
  if not id or not owner or (owner.id and owner.id ~= id) then
    owner = { session = workspace() }
    owners[t] = owner
  end
  owner.id = id
end

function M.setup(group)
  local previous = workspace()
  vim.api.nvim_create_autocmd("User", {
    group = group,
    pattern = { "WorkspaceSessionSaved", "WorkspaceSessionLoaded", "WorkspaceSessionRenamed", "WorkspaceSessionDeleted" },
    callback = function(event)
      local data, current = event.data or {}, workspace()
      for _, owner in pairs(owners) do
        if event.match == "WorkspaceSessionSaved" and owner.session == previous then
          owner.session = current
        elseif event.match == "WorkspaceSessionRenamed" and owner.session == data.from then
          owner.session = data.to
        elseif event.match == "WorkspaceSessionDeleted" and owner.session == data.name then
          owner.session = nil
        end
      end
      previous = current
    end,
  })
end

local function outstanding(t)
  if not t.id or t.retired then return {} end
  return scope.reviews(scope.session(), t.root, t.id)
end

function M.latest(t)
  local ids = outstanding(t)
  return ids[#ids]
end

function M.pending(t, turn)
  return turn ~= nil and vim.list_contains(outstanding(t), turn)
end

function M.state(t)
  if (t.busy or t.sending or t.submitting) and not (t.pending_label or t.approval or t.activity_wait) then return "working" end
  return M.latest(t) and "review" or "quiet"
end

-- In a streamed response the completion envelope can omit all items.
local function has_result(t, turn)
  for _, item in ipairs(turn.items or {}) do
    if item.type == "fileChange" or item.type == "commandExecution" or item.type == "exitedReviewMode"
        or (item.type == "agentMessage" or item.type == "plan") and type(item.text) == "string" and item.text:find("%S") then
      return true
    end
  end
  local entry = t.activity and t.activity[turn.id]
  if entry and next(entry.items) then return true end
  local messages = t.messages or {}
  for i = #messages, 1, -1 do
    local message = messages[i]
    if message.turn_id ~= turn.id then break end
    if (message.role == "Codex" or message.role == "计划") and message.text:find("%S") then return true end
  end
end

function M.completed(t, turn)
  local owner = owners[t]
  if owner and owner.id and owner.id ~= turn.id then return end
  owners[t] = nil
  if not t.id or t.retired or type(turn.id) ~= "string" or turn.status ~= "completed"
      or (turn.error and turn.error ~= vim.NIL) or not has_result(t, turn) then return end
  if owner and owner.session == nil then return end
  local session = owner and owner.session or workspace()
  if session == "" then session = nil end
  local prior = scope.reviews(session, t.root, t.id)
  if vim.list_contains(prior, turn.id) then return end
  local ids = vim.list_extend({}, prior)
  ids[#ids + 1] = turn.id
  scope.set_reviews(session, t.root, t.id, ids)
end

function M.confirm(t, turn)
  if not M.pending(t, turn) then return false, "This result is no longer awaiting review" end
  local ids = vim.tbl_filter(function(id) return id ~= turn end, outstanding(t))
  if not scope.set_reviews(scope.session(), t.root, t.id, ids) then return false, "Could not save review" end
  t.activity_dirty = true
  vim.api.nvim_exec_autocmds("User", {
    pattern = "CodexWorkbenchChanged", data = { root = t.root, thread_id = t.id },
  })
  return true
end

return M
