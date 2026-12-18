-- An origin belongs to a source view. Two windows can share the same
-- buffer but point back to different conversations. No transcript reads
-- or project discovery are allowed on the statusline lookup path.
local M = {}
local api = vim.api
local attachments = require("codex_workbench.attachments")
local views = {}

function M.bind(win, thread)
  local buf = api.nvim_win_get_buf(win)
  local name = api.nvim_buf_get_name(buf)
  views[win] = nil
  if thread and vim.bo[buf].buftype == "" and name ~= "" and attachments.in_project(thread.root, name) then
    views[win] = { buf = buf, name = name, thread = thread }
  end
  api.nvim_exec_autocmds("User", { pattern = "CodexSourceChanged", data = { win = win, buf = buf } })
end

function M.thread(win, root)
  local view = views[win]
  if view and view.thread.root == root and api.nvim_win_is_valid(win)
      and api.nvim_win_get_buf(win) == view.buf and api.nvim_buf_get_name(view.buf) == view.name then
    return view.thread
  end
end

function M.setup(group)
  api.nvim_create_autocmd({ "BufEnter", "BufFilePost" }, {
    group = group, callback = function()
      local win = api.nvim_get_current_win()
      local view = views[win]
      if view and not M.thread(win, view.thread.root) then views[win] = nil end
    end,
  })
  api.nvim_create_autocmd("WinClosed", {
    group = group, callback = function(event) views[tonumber(event.match)] = nil end,
  })
  api.nvim_create_autocmd("User", {
    group = group, pattern = "WorkspaceSessionLoaded", callback = function() views = {} end,
  })
end

return M
