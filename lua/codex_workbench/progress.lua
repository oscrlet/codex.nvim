-- Read the same buffer owner as the transcript. Only the scheduled window
-- observer can start a usage request, never a statusline or title redraw.
local M = {}
local api = vim.api
local document = require("codex_workbench.document")
local requests = require("codex_workbench.requests")
local usage = require("codex_workbench.usage")
local running, owner = {}, nil
local count, ticking, pending_count = 0, false, 0
-- Instance-local display preferences. These affect neither thread state nor
-- the timers driving inline activity in the document.
local defaults = {
  model = true, effort = true, context = true, pending = true,
  weekly = true, thread = false, tokens = false, others = false,
}
local visible = vim.deepcopy(defaults)

function M.fields()
  return vim.deepcopy(visible)
end

function M.toggle_field(field)
  if field then visible[field] = not visible[field] else visible = vim.deepcopy(defaults) end
  vim.cmd.redrawstatus()
end

local function binding(win, buf)
  if not owner or not win or not api.nvim_win_is_valid(win) then return end
  local current = api.nvim_win_get_buf(win)
  if buf and buf ~= current then return end
  local t = owner(current)
  if t and not t.retired then return t end
end

function M.title()
  local win = api.nvim_get_current_win()
  local t = api.nvim_win_get_config(win).relative == "" and binding(win)
  if not t then return "Neovim" end
  return "Codex · " .. vim.fs.basename(t.root) .. " · " .. (t.id and t.id:sub(-8) or "New thread")
end

local function tick()
  ticking = count > 0
  if not ticking then return end
  for t in pairs(running) do document.tick(t) end
  vim.defer_fn(tick, 1000)
end

function M.update(t)
  -- Closed transcripts have no document render to redraw the global counter.
  local pending = requests.count()
  if pending ~= pending_count then
    pending_count = pending
    vim.cmd.redrawstatus()
  end
  if not t.id then return end
  local active = t.busy or t.sending or false
  if (running[t] == true) == active then return end
  count = count + (active and 1 or -1)
  running[t] = active or nil
  if active and not ticking then
    ticking = true
    vim.defer_fn(tick, 1000)
  end
end

-- Pending requests belong to the whole instance. Everything else requires
-- a live chat binding that still matches this exact window and buffer.
function M.snapshot(win, buf)
  local t = buf and binding(win, buf)
  local pending = visible.pending and requests.count() or 0
  if not t and pending == 0 then return end
  local result = {}
  if pending > 0 then result.pending = pending end
  if not t then return result end

  if visible.others then
    local others = count - (running[t] and 1 or 0)
    if others > 0 then result.others = others end
  end
  local model = usage.model(t)
  if visible.model then result.model = model.model end
  if visible.effort then result.effort = model.effort end
  if visible.thread and t.id then result.thread = t.id:sub(-8) end
  -- nil means disabled, false means enabled with no valid measurement yet.
  if visible.weekly then result.weekly = usage.remaining(t) or false end
  local u = t.token_usage
  if type(u) == "table" then
    local used = type(u.last) == "table" and u.last.totalTokens
    local limit = u.modelContextWindow
    if visible.context and type(used) == "number" and used >= 0 and type(limit) == "number" and limit > 0
        and (not t.token_usage_model or t.token_usage_model == t.model) then
      result.used, result.limit = used, limit
    end
    local total = type(u.total) == "table" and u.total.totalTokens
    if visible.tokens and type(total) == "number" and total >= 0 then result.tokens = total end
  end
  return result
end

function M.setup(group, resolve, watch)
  owner = resolve
  local scheduled = false
  local function refresh()
    if scheduled then return end
    scheduled = true
    vim.schedule(function()
      scheduled = false
      if vim.v.exiting ~= vim.NIL then return end
      for _, win in ipairs(api.nvim_tabpage_list_wins(0)) do
        if watch and api.nvim_win_get_config(win).relative == "" then
          local t = binding(win)
          if t then watch(t) end
        end
      end
      vim.cmd.redrawstatus()
    end)
  end
  api.nvim_create_autocmd({ "BufWinEnter", "BufEnter", "BufFilePost", "WinEnter", "TabEnter", "DirChanged", "FocusGained" },
    { group = group, callback = refresh })
  api.nvim_create_autocmd("User", { group = group,
    pattern = { "WorkspaceSessionLoaded", "WorkspaceSessionSaved", "WorkspaceSessionRenamed", "WorkspaceSessionDeleted",
      "WorkspaceTabActiveChanged", "WorkspaceTabProjectAdded", "WorkspaceTabProjectRemoved",
      "WorkspaceProjectUpdated", "WorkspaceProjectUnregistered" },
    callback = refresh })
  refresh()
  M.refresh = refresh
end

return M
