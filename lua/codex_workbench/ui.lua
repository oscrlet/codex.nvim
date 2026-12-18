local M = {}
local api = vim.api

function M.scratch(filetype)
  local buf = api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = "hide"
  vim.bo[buf].filetype = filetype
  vim.b[buf].workbench_tool = true
  return buf
end

function M.valid(win)
  return win and api.nvim_win_is_valid(win)
end

function M.window(win, wrap, colors)
  local opts = vim.wo[win]
  opts.wrap, opts.linebreak = wrap, wrap
  opts.cursorline = false
  opts.spell = false
  local groups = vim.tbl_extend("force", {
    Normal = "WorkbenchPanel", NormalNC = "WorkbenchPanelInactive", NormalFloat = "WorkbenchPanel",
    EndOfBuffer = "WorkbenchPanel", FloatBorder = "WorkbenchPanelSeparator", FloatTitle = "WorkbenchToolTabActive",
    CursorLine = "WorkbenchFocus", WinBar = "WorkbenchToolStrip", WinBarNC = "WorkbenchToolStripInactive",
    Pmenu = "WorkbenchOverlay", PmenuSel = "WorkbenchFocus",
  }, colors or {})
  local highlights = {}
  for name, group in pairs(groups) do
    highlights[#highlights + 1] = name .. ":" .. group
  end
  opts.winhighlight = table.concat(highlights, ",")
end

function M.notify(err)
  if err then vim.notify(err, vim.log.levels.WARN, { title = "Codex" }) end
end

-- The original RPC error stays on the thread. A manual retry can be
-- in flight while the previous failure is still present.
function M.history_status(t, failure)
  if not t.id or t.loaded then return end
  if t.loading and not failure then return "Loading history", "Loading thread history. Try again shortly." end
  local err = failure or t.error
  if not err then return nil, "Thread history has not loaded. Run :CodexChat here to retry." end
  if err:find("already has an active writer", 1, true) then
    return "In use", "Another client is writing to this thread. Once it releases the thread, run :CodexChat here to retry."
  end
  return "Load failed", "Could not load thread history · " .. err .. "\nRun :CodexChat here to retry."
end

function M.canvas()
  local docs = require("workbench.documents")
  local win = api.nvim_get_current_win()
  local owner = vim.w[win].workbench_canvas_win
  if M.valid(owner) and api.nvim_win_get_tabpage(owner) == api.nvim_get_current_tabpage() then return owner end
  if docs.is_canvas(win) then return win end
  if api.nvim_win_get_config(win).relative == "" and vim.bo[api.nvim_win_get_buf(win)].buftype == "" then return win end
  return docs.canvas_window()
end

function M.focus(win)
  if M.valid(win) and api.nvim_win_get_tabpage(win) == api.nvim_get_current_tabpage() then
    api.nvim_set_current_win(win)
  end
end

function M.open_file(path, line, column, thread)
  path = vim.fs.normalize(path)
  local canvas = M.canvas()
  for _, win in ipairs(api.nvim_tabpage_list_wins(0)) do
    if api.nvim_win_get_config(win).relative == "" and api.nvim_buf_get_name(api.nvim_win_get_buf(win)) == path then
      canvas = win
      break
    end
  end
  if not canvas then return M.notify("No canvas available") end
  if vim.fn.filereadable(path) ~= 1 and vim.fn.bufnr(path) < 0 then
    return M.notify("Source file unavailable · " .. path)
  end
  M.focus(canvas)
  -- Never :edit the same file again. It can be modified in this window.
  if api.nvim_buf_get_name(api.nvim_win_get_buf(canvas)) ~= path then
    local ok, err = pcall(api.nvim_cmd, { cmd = "edit", args = { path } }, {})
    if not ok then return M.notify(err) end
  end
  local buf = api.nvim_win_get_buf(canvas)
  if api.nvim_buf_get_name(buf) ~= path then return end
  local row = math.max(1, math.min(line or 1, api.nvim_buf_line_count(buf)))
  local text = api.nvim_buf_get_lines(buf, row - 1, row, false)[1] or ""
  api.nvim_win_set_cursor(canvas, { row, math.min(math.max((column or 1) - 1, 0), #text) })
  require("codex_workbench.origin").bind(canvas, thread)
  require("workbench.documents").observe(buf, canvas)
  vim.cmd("normal! zvzz")
end

return M
