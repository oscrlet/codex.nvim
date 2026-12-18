local api = vim.api
local uv = vim.uv
local document = require("codex_workbench.document")
local attachments = require("codex_workbench.attachments")
local service = require("codex_workbench.slash.service_rpc")

local function mention(c, path)
  local root = c.thread.root
  local function insert(file)
    local ref = attachments.inline_reference(root, file)
    if not ref then return c.fail("File not found in this project · " .. file) end
    local name = ref.relative
    c.replace("@" .. (name:find("[%s\"']") and vim.json.encode(name) or name) .. " ")
  end
  if path ~= "" then
    if path:sub(1, 1) == '"' then
      local ok, value = pcall(vim.json.decode, path)
      if not ok or type(value) ~= "string" then return c.fail("Invalid double quotes in reference path") end
      path = value
    end
    return insert(path)
  end
  require("codex_workbench.completion").files(root, function(paths)
    if #paths == 0 then return c.fail("No files found in this project") end
    c.select(paths, { prompt = "Reference a project file" }, insert)
  end)
end

local function ide(c)
  local t = c.thread
  local refs = {}
  for _, buf in ipairs(api.nvim_list_bufs()) do
    if api.nvim_buf_is_loaded(buf) and vim.bo[buf].buflisted and vim.bo[buf].buftype == "" then
      local path = api.nvim_buf_get_name(buf)
      if path ~= "" and attachments.in_project(t.root, path) then
        local win = vim.fn.bufwinid(buf)
        local pos = win ~= -1 and api.nvim_win_get_cursor(win) or api.nvim_buf_get_mark(buf, '"')
        local row = math.min(api.nvim_buf_line_count(buf), math.max(1, pos[1]))
        local ref = { root = t.root, path = path, row = row, col = pos[2] + 1 }
        if vim.bo[buf].modified then ref.excerpt = api.nvim_buf_get_lines(buf, row - 1, row, false)[1] end
        refs[#refs + 1] = ref
      end
    end
  end
  if #refs == 0 then return c.fail("No source files open in this project. Use /mention or select code and press <Space>as.") end
  c.select(refs, { prompt = "Attach a location · Use <Space>as in source to send a selection", format_item = function(ref)
    return attachments.label(ref) .. (ref.excerpt and " · Includes unsaved line" or "")
  end },
    function(ref)
      if not attachments.in_project(t.root, ref.path) then return c.fail("File is no longer in this project") end
      for _, current in ipairs(t.contexts) do
        if vim.deep_equal(current, ref) then return c.fail("Location already attached") end
      end
      table.insert(t.contexts, ref)
      service.success(c, "Attached · " .. attachments.label(ref))
    end)
end

local function copy(c, arg)
  local history = document.parse(c.buf).history
  local response
  for i = #history, 1, -1 do
    if history[i].role == "Codex" then response = history[i].text; break end
  end
  if not response or response == "" then return c.fail("No reply to copy") end
  if arg ~= "" then
    local a, b = arg:match("^(%d+)%-(%d+)$")
    local lines = vim.split(response, "\n", { plain = true })
    if not a or tonumber(a) < 1 or tonumber(b) < tonumber(a) or tonumber(b) > #lines then
      return c.fail("Usage · /copy or /copy 1-3 · Lines start at 1 in the latest reply")
    end
    response = table.concat(lines, "\n", tonumber(a), tonumber(b))
  end
  vim.fn.setreg('"', response, "v")
  if vim.fn.has("clipboard") == 1 then vim.fn.setreg("+", response, "v") end
  service.success(c, "Copied to register")
end

local function transcript(buf, markdown)
  local lines = {}
  for _, item in ipairs(document.parse(buf).history) do
    vim.list_extend(lines, { (markdown and "## " or "") .. document.role_title(item.role), "" })
    vim.list_extend(lines, item.lines)
    table.insert(lines, "")
  end
  return lines
end

local function export(c, arg)
  local function write(path)
    if vim.trim(path) == "" or path:find("%c") then return c.fail("Enter an export filename") end
    if not vim.startswith(path, "/") then path = vim.fs.joinpath(c.thread.root, path) end
    local lines = transcript(c.buf, true)
    if #lines == 0 then return c.fail("No conversation to export yet") end
    local fd, err = uv.fs_open(path, "wx", 384)
    if not fd then return c.fail("Export requires a new file · " .. tostring(err)) end
    local text = table.concat(lines, "\n")
    local n, reason = uv.fs_write(fd, text, 0)
    local closed = uv.fs_close(fd)
    if not closed or n ~= #text then
      return c.fail("Export incomplete. Check the file · " .. (reason or path))
    end
    service.success(c, "Exported local chat · " .. path)
  end
  if arg ~= "" then return write(arg) end
  c.input({ prompt = "Export local chat · Excludes draft and activity", completion = "file",
    default = vim.fs.joinpath(c.thread.root, "codex-" .. os.date("%Y%m%d-%H%M%S") .. ".md") }, write)
end

return {
  { label = "/mention", description = "Pick or enter a project path to insert an @ reference", arguments = true, run = mention },
  { label = "/ide", description = "Attach a location from an open project file", run = ide },
  { label = "/copy", description = "Copy the latest reply or a line range such as 1-3", arguments = true, run = copy },
  { label = "/export", description = "Export the local conversation to a new Markdown file without the draft", arguments = true, run = export },
  { label = "/raw", description = "Open the conversation as plain text. Press q to return.",
    run = function(c) c.report("Raw conversation", transcript(c.buf, false), "text") end },
  require("codex_workbench.slash.presets"),
}
