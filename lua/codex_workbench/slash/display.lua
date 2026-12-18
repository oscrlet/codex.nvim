local api = vim.api
local progress = require("codex_workbench.progress")
local rpc = require("codex_workbench.slash.service_rpc")

local function success(c, message)
  c.done()
  vim.notify(message, vim.log.levels.INFO, { title = "Codex" })
end

-- The managed CLI daemon and each project's stdio service have different
-- lifetimes. Never interrupt a project RPC in response to /daemon.
local function daemon(c)
  local choices = { "Show version", "Start daemon", "Restart daemon", "Stop daemon" }
  c.select(choices, { prompt = "Shared Codex daemon · Project stdio runs independently" }, function(label, i)
    local action = ({ "version", "start", "restart", "stop" })[i]
    local function run()
      local spec, err = require("codex_workbench.threads").launch(c.thread.root, "daemon", action)
      if not spec then return c.fail(err) end
      local opts = { cwd = c.thread.root, env = spec.env, text = true, timeout = 30000 }
      local ok = pcall(vim.system, spec.command, opts, vim.schedule_wrap(function(result)
        if i == 1 and not c.current() then return end
        if i == 1 and result.code ~= 0 and (result.stderr or ""):find("No such file or directory", 1, true) then
          return c.report("Shared Codex daemon", { "Control socket not found. The daemon may be stopped.", "Project stdio runs independently" })
        end
        if result.code ~= 0 then return c.fail("Daemon operation not confirmed · " .. action .. " · Check codex app-server daemon") end
        if i ~= 1 then return success(c, "Executed · " .. label) end
        local decoded, data = pcall(vim.json.decode, result.stdout)
        if not decoded or type(data) ~= "table" then return c.fail("Could not read local CLI and daemon versions") end
        local lines = {}
        for key, value in vim.spairs(data) do
          if type(key) == "string" and (key:lower():find("version", 1, true) or key == "cli" or key == "daemon") then
            lines[#lines + 1] = key .. " · " .. (type(value) == "string" and value or "Not running")
          end
        end
        if #lines == 0 then return c.fail("This version did not report a daemon version") end
        c.report("Shared Codex daemon", lines)
      end))
      if not ok then c.fail("Could not start codex app-server daemon") end
    end
    if i == 1 then return run() end
    c.confirm(label .. " · Affects all connected clients. Restarting or stopping may interrupt tasks.", run)
  end)
end

local function keymap(c)
  local maps, aliases = {}, {}
  local prefix = "Codex temporary · "
  for _, mode in ipairs({ "n", "i", "x" }) do
    for _, map in ipairs(api.nvim_get_keymap(mode)) do
      if (map.desc or ""):find("Codex", 1, true) or map.lhs:lower() == "<c-s>" then
        maps[#maps + 1] = mode .. "  " .. map.lhs .. "  " .. (map.desc or "")
      end
    end
    for _, map in ipairs(api.nvim_buf_get_keymap(c.buf, mode)) do
      if vim.startswith(map.desc or "", prefix) then aliases[#aliases + 1] = map end
      if (map.desc or ""):find("Codex", 1, true) or map.lhs == "K" then
        maps[#maps + 1] = mode .. "  " .. map.lhs .. "  " .. (map.desc or "")
      end
    end
  end
  local choices = { "View active keymaps", "Add a normal mode mapping for this chat", "Edit TUI keymaps in the CLI" }
  if #aliases > 0 then choices[4] = "Remove temporary keymap" end
  c.select(choices, { prompt = "Codex keymaps" }, function(_, i)
    if i == 1 then
      table.sort(maps)
      table.insert(maps, 1, ":write  Save and process the current draft")
      return c.report("Neovim · Codex keymaps", maps)
    end
    if i == 3 then return c.native("/keymap", "Edit native TUI keymaps") end
    if i == 4 then
      return c.select(aliases, { prompt = "Remove a temporary keymap from this chat",
        format_item = function(map) return map.lhs .. "  " .. map.desc end }, function(map)
        local actual = vim.fn.maparg(map.lhs, "n", false, true)
        if actual.desc ~= map.desc or actual.rhs ~= map.rhs or actual.buffer ~= 1 then
          return c.fail("Keymap changed. Select again.")
        end
        vim.keymap.del("n", map.lhs, { buffer = c.buf })
        success(c, "Removed · " .. map.lhs)
      end)
    end
    local actions = { "write", "CodexPending", "CodexHunks", "CodexResume", "CodexOpenReference", "CodexAttachments" }
    c.select(actions, { prompt = "Choose a command" }, function(action)
      c.input({ prompt = "Normal mode keymap · This chat only" }, function(lhs)
        if vim.trim(lhs) == "" or lhs:find("%c") or vim.fn.mapcheck(lhs, "n") ~= "" then
          return c.fail("Invalid key or mapping already exists")
        end
        c.confirm("Map only in this chat " .. lhs .. " to :" .. action, function()
          local ok = pcall(vim.keymap.set, "n", lhs, "<Cmd>" .. action .. "<CR>",
            { buffer = c.buf, silent = true, unique = true, desc = prefix .. action })
          if not ok then return c.fail("Could not add keymap. Check for conflicts.") end
          success(c, "Added · " .. lhs)
        end)
      end)
    end)
  end)
end

local function vim_mode(c)
  c.select({ "Stay in normal mode", "Enter insert mode at the end of the draft", "Toggle Vim mode in the CLI" },
    { prompt = "Chat uses native Neovim modes" }, function(_, i)
      if i == 3 then return c.native("/vim", "Change input mode in the native CLI") end
      if i == 2 then return c.replace("") end
      vim.cmd.stopinsert()
      c.done()
    end)
end

local original_title
local function title(c)
  local choices = { "Follow source thread and project", "Current filename", "Restore original settings" }
  c.select(choices, { prompt = "Terminal title · This Neovim session" }, function(label, i)
    original_title = original_title or { enabled = vim.o.title, value = vim.o.titlestring }
    if i == 3 then
      vim.o.titlestring, vim.o.title = original_title.value, original_title.enabled
      original_title = nil
    else
      vim.o.titlestring = i == 1 and "%{v:lua.require'codex_workbench.progress'.title()}" or "%t · Neovim"
      vim.o.title = true
    end
    success(c, "Terminal title · " .. label)
  end)
end

local function statusline(c)
  local fields = {
    { "model", "Model" }, { "effort", "Reasoning effort" }, { "context", "Context used / window" },
    { "pending", "Pending requests" }, { "thread", "Thread ID" }, { "weekly", "Weekly limit remaining" },
    { "tokens", "Thread tokens" }, { "others", "Other running tasks" },
  }
  local choices, visible = {}, progress.fields()
  for i, field in ipairs(fields) do
    choices[i] = (visible[field[1]] and "● " or "○ ") .. field[2]
  end
  choices[#choices + 1] = "Restore defaults"
  c.select(choices, { prompt = "Toggle Codex statusline fields · This Neovim session" }, function(_, i)
    local field = fields[i]
    progress.toggle_field(field and field[1])
    success(c, field and ((visible[field[1]] and "Hidden · " or "Shown · ") .. field[2]) or "Default statusline restored")
  end)
end

local function theme(c)
  c.select({ "Dark", "Light" }, { prompt = "Workbench theme · This Neovim session" }, function(label, i)
    local mode = i == 1 and "dark" or "light"
    if vim.o.background ~= mode then
      local ok, workbench = pcall(require, "workbench")
      if not ok then return c.fail("Workbench theme is not loaded") end
      local called, changed = pcall(workbench.toggle_theme)
      if not called or not changed then return c.fail("Could not change the Workbench theme") end
    end
    success(c, "Workbench · " .. label)
  end)
end

local function voice(c, arg)
  if not arg or arg == "" then return c.native("/voice", "Use voice input") end
  if arg ~= "settings" then return c.fail("Usage · /voice or /voice settings") end
  rpc.request(c, "account/voiceSettings/read", vim.empty_dict(), function(result)
    if not vim.islist(result.voices) or #result.voices == 0 then return c.fail("No voices available for this account") end
    rpc.pick(c, "Account voice settings", result.voices, function(item)
      local accent = type(item.accent) == "string" and " · " .. rpc.text(item.accent) or ""
      return (item.voice == result.selected and "● " or "○ ") .. rpc.text(item.name, item.voice) .. accent
        .. " · " .. rpc.text(item.description, item.voice)
    end, function(item)
      if item.voice == result.selected then return rpc.success(c, "This voice is already selected") end
      local label = rpc.text(item.name, item.voice)
      c.confirm("Change account voice · " .. label, function()
        rpc.commit(c, "account/voiceSettings/write", { voice = item.voice }, function()
          rpc.success(c, "Account voice updated · " .. label)
        end)
      end)
    end)
  end)
end

local function native(label, description)
  return { label = label, description = "Separate CLI · " .. description, run = function(c) c.native(label, description) end }
end

return {
  { label = "/daemon", description = "Manage the shared daemon independently of project stdio", run = daemon },
  { label = "/keymap", description = "View keymaps and set temporary mappings for this chat", run = keymap },
  { label = "/vim", description = "Choose an editor mode or change CLI input mode", run = vim_mode },
  { label = "/title", description = "Set the terminal title for this session", run = title },
  { label = "/statusline", description = "Choose Codex statusline fields", run = statusline },
  { label = "/theme", description = "Toggle the Workbench light or dark theme", run = theme },
  { label = "/voice", description = "Use voice in a separate CLI or select an account voice here with settings", arguments = true, run = voice,
    options = { { label = "/voice settings", description = "Choose the voice for this Codex account" } } },
  native("/tui", "Set the next CLI startup mode"),
  native("/pets", "Choose or hide a terminal pet"),
}
