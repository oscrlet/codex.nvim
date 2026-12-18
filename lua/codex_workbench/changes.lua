local M = {}
local ui = require("codex_workbench.ui")
local api = vim.api

local escapes = { a = "\a", b = "\b", f = "\f", n = "\n", r = "\r", t = "\t", v = "\v", ['"'] = '"', ['\\'] = '\\' }

local function path(value)
  value = value:match("^[^\t]+") or value
  if value == "/dev/null" then return nil end
  if value:sub(1, 1) == '"' and value:sub(-1) == '"' then
    value = value:sub(2, -2):gsub("\\([0-7]?[0-7]?.)", function(escaped)
      if escaped:match("^[0-3][0-7][0-7]$") then return string.char(tonumber(escaped, 8)) end
      return escapes[escaped]
    end)
  end
  value = value:gsub("^[ab]/", "")
  local portable = value:gsub("\\", "/")
  if portable:match("^/") or portable:match("^%a:") or value:find("%z")
    or ("/" .. portable .. "/"):find("/../", 1, true) then
    return nil
  end
  return value ~= "" and value or nil
end

function M.items(t)
  local snapshot = t and t.changes
  if not snapshot then return {} end
  if snapshot.items then return snapshot.items end
  local items, groups, file, current = {}, {}, {}, nil
  for _, line in ipairs(vim.split(snapshot.diff, "\n", { plain = true })) do
    if vim.startswith(line, "diff --git ") then
      file, current = {}, nil
    elseif not current and vim.startswith(line, "index ") then
      file.old_blob, file.new_blob = line:match("^index (%x+)%.%.(%x+)")
    elseif not current and vim.startswith(line, "--- ") then
      file.old_path = path(line:sub(5))
    elseif not current and vim.startswith(line, "+++ ") then
      file.path = path(line:sub(5))
    elseif vim.startswith(line, "@@ ") and (file.path or file.old_path) then
      local old, new = line:match("^@@ %-(%d+)[^ ]* %+(%d+)[^ ]* @@")
      if old and new then
        local name = (file.path or file.old_path):gsub("[%c]", " ")
        if not file.items then
          file.items = {}
          file.id, file.name = snapshot.turn_id .. ":file:" .. (#groups + 1), name
          groups[#groups + 1] = file
        end
        current = {
          id = snapshot.turn_id .. ":hunk:" .. (#items + 1), label = name .. "  " .. line,
          path = file.path, old_path = file.old_path, row = tonumber(new), old_row = tonumber(old),
          root = t.root, thread_id = t.id, turn_id = snapshot.turn_id,
          old_blob = file.old_blob, new_blob = file.new_blob, patch = { line },
        }
        items[#items + 1] = current
        file.items[#file.items + 1] = current
      end
    elseif current and line ~= "" then
      current.patch[#current.patch + 1] = line
    end
  end
  for _, item in ipairs(items) do
    item.text = table.concat({ item.label, item.old_path or "", table.concat(item.patch, "\n") }, "\n")
  end
  snapshot.items, snapshot.files = items, groups
  return items
end

function M.files(t)
  M.items(t)
  return t and t.changes and t.changes.files or {}
end

function M.patch_position(item, index)
  local old, new = item.old_row, item.row
  for row = 2, index do
    local marker = (item.patch[row] or ""):sub(1, 1)
    local uses_old, uses_new = marker == " " or marker == "-", marker == " " or marker == "+"
    if row == index then
      if uses_new and item.path then return { path = item.path, side = "after", line = new } end
      if uses_old and item.old_path then return { path = item.old_path, side = "before", line = old } end
      return nil
    end
    if uses_old then old = old + 1 end
    if uses_new then new = new + 1 end
  end
end

local function comment_patch(item, win)
  local mode = api.nvim_get_mode().mode
  local first, last = vim.fn.getpos("."), vim.fn.getpos(".")
  local text = api.nvim_get_current_line()
  if mode == "v" or mode == "V" or mode == "\22" then
    local options = { type = mode, exclusive = vim.o.selection == "exclusive" }
    local anchor = vim.fn.getpos("v")
    local bounds = vim.fn.getregionpos(anchor, last, options)
    text = table.concat(vim.fn.getregion(anchor, last, options), "\n")
    if #bounds > 0 then first, last = bounds[1][1], bounds[#bounds][2] end
  end
  local start = M.patch_position(item, first[2] - 2)
  local finish = M.patch_position(item, last[2] - 2)
  if not start or not finish then return ui.notify("Select a line in the patch body") end
  local same_side = start.path == finish.path and start.side == finish.side
  if mode == "v" or mode == "V" or mode == "\22" then
    api.nvim_feedkeys(api.nvim_replace_termcodes("<Esc>", true, false, true), "nx", false)
  end
  if ui.valid(win) then api.nvim_win_close(win, true) end
  return require("codex_workbench").attach_context({
    kind = "hunk", root = item.root, thread_id = item.thread_id, turn_id = item.turn_id,
    path = start.path, side = same_side and start.side or "patch", text = text,
    range = {
      start = { line = start.line, col = math.max(first[3] - 1, 1) },
      finish = { line = same_side and finish.line or start.line, col = math.max(last[3] - 1, 1) },
    },
  })
end

function M.open(item)
  if not item then return end
  if require("codex_workbench.diff_review").open(item) then return end
  local buf = ui.scratch("diff")
  vim.bo[buf].bufhidden = "wipe"
  api.nvim_buf_set_lines(buf, 0, -1, false, vim.list_extend({ item.label, "" }, item.patch))
  vim.bo[buf].modifiable = false
  local width = math.max(1, math.min(120, vim.o.columns - 4))
  local height = math.max(1, math.min(#item.patch + 2, vim.o.lines - 6))
  local win = api.nvim_open_win(buf, true, {
    relative = "editor", border = "single", title = " Codex · Hunk ", title_pos = "left", style = "minimal",
    row = math.max(0, math.floor((vim.o.lines - height) / 2) - 1),
    col = math.max(0, math.floor((vim.o.columns - width) / 2) - 1),
    width = width, height = height, zindex = 54,
  })
  ui.window(win, false)
  for _, key in ipairs({ "q", "<Esc>" }) do
    vim.keymap.set("n", key, function() if ui.valid(win) then api.nvim_win_close(win, true) end end,
      { buffer = buf, desc = "Close patch" })
  end
  vim.keymap.set({ "n", "x" }, "<leader>as", function() comment_patch(item, win) end,
    { buffer = buf, desc = "Codex comment on patch" })
  if item.path then
    vim.keymap.set("n", "gf", function()
      if ui.valid(win) then api.nvim_win_close(win, true) end
      local thread = require("codex_workbench.threads").lookup(item.root, item.thread_id)
      ui.open_file(vim.fs.joinpath(item.root, item.path), item.row, nil, thread)
    end, { buffer = buf, desc = "Go to the start of this hunk" })
  end
end

return M
