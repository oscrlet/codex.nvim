local M = {}
local ui = require("codex_workbench.ui")

-- Workspace selection belongs to confirmation, never to a search or preview.
function M.enter(ctx, root, valid, open)
  if not valid() then return end
  if root == ctx.root or require("codex_workbench.catalog").includes(ctx, root) then return open() end
  if vim.fn.isdirectory(root) ~= 1 then return ui.notify("Project unavailable · " .. root) end
  local projects = require("workspace.project")
  local sessions = require("workspace.session")
  local store = require("workspace.session.store")
  local project = projects.find_by_root(root)
  local options = {}
  for _, info in ipairs(project and sessions.list() or {}) do
    local snap = info.name ~= ctx.session and store.read(info.name)
    for _, tab in ipairs(snap and snap.tabs or {}) do
      if vim.list_contains(tab.project_ids or {}, project.id) then
        local verb = ctx.session and "Save and switch to " or "Name this workspace and switch to "
        options[#options + 1] = { label = verb .. info.name, name = info.name }
        break
      end
    end
  end
  options[#options + 1] = { label = "Open project in a new tab" }
  options[#options + 1] = { label = "Cancel", cancel = true }
  vim.ui.select(options, { prompt = root, format_item = function(o) return o.label end }, function(choice)
    if not choice or choice.cancel then return end
    vim.schedule(function()
      if not valid() then return end
      if choice.name then
        local function switch(name)
          if not name or name == "" or not valid() then return end
          if not ctx.session and sessions.exists(name) then return ui.notify("Workspace already exists") end
          local saved, err = sessions.save(name)
          if not saved then return ui.notify(err) end
          local ok, failure = sessions.load(choice.name, { force = true })
          if not ok then return ui.notify(failure) end
          open()
        end
        if ctx.session then return switch(ctx.session) end
        return vim.ui.input({ prompt = "Save current workspace as " }, function(name)
          if not name then return end
          if name:find("[/%c]") or name:find("\\", 1, true) then return ui.notify("Invalid workspace name") end
          vim.schedule(function() switch(vim.trim(name)) end)
        end)
      end
      local p = projects.find_by_root(root) or projects.register({ path = root })
      require("workspace.workspace").new_tab({ project_id = p.id, cwd = root })
      open()
    end)
  end)
end

return M
