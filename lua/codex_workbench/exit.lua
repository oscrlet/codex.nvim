-- An interactive exit is a request to leave, not permission to abandon
-- an ongoing turn. Keep the editor open while the server acknowledges stop.
local threads = require("codex_workbench.threads")
local M = {}
local all = { qall = true, quitall = true, wqall = true, xall = true }
local last = { quit = true, wq = true, xit = true, exit = true }

local function leaving()
  local name = vim.fn.getcmdline():match("^%s*([a-z]+)%s*$")
  if not name or vim.v.event.abort then return false end
  local cmd = vim.fn.fullcommand(name)
  if all[cmd] then return true end
  if not last[cmd] or #vim.api.nvim_list_tabpages() > 1 then return false end
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    if win ~= vim.api.nvim_get_current_win() and vim.api.nvim_win_get_config(win).relative == "" then
      return false
    end
  end
  return true
end

function M.setup(group)
  vim.api.nvim_create_autocmd("CmdlineLeave", { group = group, pattern = ":", callback = function()
    if not leaving() then return end
    local turns, starting = threads.local_turns()
    if not next(turns) and not starting then return end
    vim.cmd("let v:event.abort = v:true")
    vim.schedule(function()
      if not next(turns) then
        vim.notify("Codex is sending a message. Wait for confirmation before quitting.")
        return
      end
      vim.ui.select({ "Stay in Neovim", "Stop local tasks and quit manually when done" }, {
        kind = "codex_pending", prompt = ("Codex · %d local tasks running"):format(vim.tbl_count(turns)),
      }, function(_, index)
        if index ~= 2 then return end
        local live = threads.local_turns()
        for thread, id in pairs(turns) do
          if live[thread] == id then
            threads.interrupt(thread, function(err)
              if err then vim.notify("Could not stop Codex · " .. err, vim.log.levels.WARN) end
            end)
          end
        end
      end)
    end)
  end })
end

return M
