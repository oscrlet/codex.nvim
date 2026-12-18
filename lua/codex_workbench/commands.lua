local M = {}
local models = require("codex_workbench.models")
local context = require("codex_workbench.slash.context")
local ui = require("codex_workbench.ui")
local registry, index = {}, {}

local function register(group, commands)
  for _, item in ipairs(commands) do
    assert(not index[item.label] and type(item.run) == "function", item.label)
    item.group = group
    registry[#registry + 1], index[item.label] = item, item
  end
end

local function help(c, arg)
  local lines, group = {}
  local name = arg ~= "" and "/" .. arg:gsub("^/", "") or nil
  for _, item in ipairs(registry) do
    if not name or name == item.label then
      if item.group ~= group then
        group = item.group
        vim.list_extend(lines, { "", "## " .. group, "" })
      end
      lines[#lines + 1] = ("- %s  %s"):format(item.label, item.description)
      for _, option in ipairs(item.options or {}) do
        lines[#lines + 1] = ("  - %s  %s"):format(option.label, option.description)
      end
    end
  end
  if #lines == 0 then return c.fail("Command not found · " .. name) end
  c.report("Codex · / to complete, :w to run, // for a literal slash, q to return", lines, "markdown")
end

register("Session", require("codex_workbench.slash.sessions"))
register("Project", require("codex_workbench.slash.project"))
register("Tasks", require("codex_workbench.slash.tasks"))
register("Source and review", require("codex_workbench.slash.review"))
register("Input and output", {
  { label = "/model", description = "Choose a model and reasoning effort", arguments = true, complete = models.complete,
    run = function(c, arg) models.run(c.thread, arg, c.actions, c.done, c.current) end },
})
register("Input and output", require("codex_workbench.slash.editor"))
register("Services", require("codex_workbench.slash.services"))
register("Extensions", require("codex_workbench.slash.extensions"))
register("Interface", require("codex_workbench.slash.display"))
register("Neovim", {
  { label = "/changes", description = "View this turn's patch", run = function(c) c.actions.hunks(); c.done() end },
  { label = "/help", description = "Browse commands or look up a command", arguments = true, run = help },
})

function M.items(prefix)
  local items = {}
  local children = prefix:find("%s")
  for _, command in ipairs(registry) do
    if vim.startswith(command.label, prefix) then items[#items + 1] = command end
    if children then
      for _, option in ipairs(command.options or {}) do
        if vim.startswith(option.label, prefix) then items[#items + 1] = option end
      end
    end
  end
  return items
end

function M.complete(t, prefix, callback)
  local name, args = prefix:match("^(/%S+)%s+(.*)$")
  local command = index[name]
  if command and command.complete then return command.complete(t, args, callback) end
  if name == "/help" then
    local items = {}
    for _, item in ipairs(M.items("/" .. args:gsub("^/", ""))) do
      items[#items + 1] = { label = "/help " .. item.label:sub(2), description = item.description }
    end
    return callback(items)
  end
  callback(M.items(prefix))
end

function M.input(lines)
  local text = table.concat(lines, "\n")
  local trimmed = vim.trim(text)
  if vim.startswith(trimmed, "/") and not vim.startswith(trimmed, "//") then return trimmed, true end
  return (text:gsub("^(%s*)//", "%1/", 1)), false
end

function M.run(t, text, actions, done, is_current)
  if text:find("[\r\n]") then return ui.notify("Use one line per command. Start with // to send a literal slash.") end
  local name, args = text:match("^(/%S+)%s*(.*)$")
  local cmd = index[name]
  if not cmd then return ui.notify("Unknown command · " .. (name or "/") .. " · See /help") end
  if not cmd.arguments and args ~= "" then return ui.notify(name .. " takes no arguments") end
  local c = context.new(t, actions, done, is_current)
  if c.current() then cmd.run(c, args) end
end

return M
