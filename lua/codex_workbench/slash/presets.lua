-- Presets live outside the repository. Invoking one only fills the draft.
local uv = vim.uv
local service = require("codex_workbench.slash.service_rpc")

local function presets(c, arg)
  local dir = vim.fs.joinpath(vim.fn.stdpath("state"), "codex-workbench", "presets")
  local path = vim.fs.joinpath(dir, vim.fn.sha256(c.thread.root) .. ".json")
  local function read()
    if not uv.fs_stat(path) then return "" end
    return table.concat(vim.fn.readfile(path, "b"), "\n")
  end
  local ok, original = pcall(read)
  if not ok then return c.fail("Could not read project presets") end
  local valid, data = pcall(vim.json.decode, original == "" and "{}" or original)
  if not valid or type(data) ~= "table" then return c.fail("Invalid project preset file · " .. path) end
  for key, value in pairs(data) do
    if type(key) ~= "string" or type(value) ~= "string" then return c.fail("Invalid preset contents · " .. path) end
  end

  local function save(name, value)
    local tmp = path .. "." .. tostring(uv.hrtime())
    local saved, err = pcall(function()
      vim.fn.mkdir(dir, "p", 448)
      if read() ~= original then error("Presets changed in another window. Reopen the list.") end
      data[name] = value
      local fd = assert(uv.fs_open(tmp, "wx", 384))
      local text = vim.json.encode(data)
      local written = uv.fs_write(fd, text, 0)
      assert(uv.fs_close(fd) and written == #text)
      assert(uv.fs_rename(tmp, path))
    end)
    if not saved then uv.fs_unlink(tmp); return c.fail("Could not save preset · " .. tostring(err)) end
    service.success(c, (value and "Saved · " or "Removed · ") .. name)
  end
  local function create()
    c.input({ prompt = "Project preset name" }, function(name)
      name = vim.trim(name)
      if name == "" or name:find("%c") or data[name] then return c.fail("Preset name is empty, already used or invalid") end
      c.input({ prompt = "Prompt or slash command" }, function(value)
        if vim.trim(value) == "" then return c.fail("Content cannot be empty") end
        save(name, value)
      end)
    end)
  end
  if arg ~= "" then
    if not data[arg] then return c.fail("Project preset not found · " .. arg) end
    return c.replace(data[arg])
  end
  local names = vim.fn.sort(vim.tbl_keys(data))
  table.insert(names, 1, "New preset")
  c.select(names, { prompt = "Current project · Presets" }, function(name, index)
    if index == 1 then return create() end
    c.select({ "Fill draft", "Edit", "Remove" }, { prompt = name }, function(_, action)
      if action == 1 then return c.replace(data[name]) end
      if action == 3 then return c.confirm("Remove preset '" .. name .. "'?", function() save(name) end) end
      c.input({ prompt = name, default = data[name] }, function(text)
        if vim.trim(text) == "" then return c.fail("Content cannot be empty") end
        save(name, text)
      end)
    end)
  end)
end

return { label = "/presets", description = "Manage project presets and fill the draft by name for review", arguments = true, run = presets }
