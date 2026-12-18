local M = {}
local commands = require("codex_workbench.commands")
local api = vim.api
local source_name = "codex_draft"
local registered
local drafts = {}

local function slash_prefix(row, draft_row, before)
  if row ~= draft_row then return end
  local start, prefix = before:match("^%s*()(/.*)$")
  if prefix and not vim.startswith(prefix, "//") then return start, prefix end
end

local function edit(line, start, finish, replacement)
  return {
    newText = replacement,
    range = { start = { line = line, character = start }, ["end"] = { line = line, character = finish } },
  }
end

local function path_items(paths, prefix, line, start, finish)
  local items, seen = {}, {}
  for _, path in ipairs(paths) do
    if not seen[path] and vim.startswith(path, prefix) and not path:find("[%c]") then
      seen[path] = true
      local insert = path:find("[%s\"']") and vim.json.encode(path) or path
      items[#items + 1] = {
        label = "@" .. path, filterText = "@" .. path, kind = 17,
        textEdit = edit(line, start, finish, "@" .. insert),
      }
      if #items >= 100 then break end
    end
  end
  return items
end

local function files(root, callback)
  if vim.fn.executable("git") == 1 then
    vim.system({ "git", "-C", root, "ls-files", "-z", "--cached", "--others", "--exclude-standard" }, { text = false },
      function(result)
        vim.schedule(function()
          if result.code == 0 then
            callback(vim.split(result.stdout, "\0", { plain = true, trimempty = true }))
          else
            local paths = {}
            for name, kind in vim.fs.dir(root) do
              if kind == "file" then paths[#paths + 1] = name end
            end
            callback(paths)
          end
        end)
      end)
  else
    local paths = {}
    for name, kind in vim.fs.dir(root) do
      if kind == "file" then paths[#paths + 1] = name end
    end
    callback(paths)
  end
end

M.files = files

local source = {}
function source:get_trigger_characters() return { "/", "@" } end
function source:get_position_encoding_kind() return "utf-8" end
function source:get_keyword_pattern() return [[\%(^\s*\)\@<=\/.*\|@\S*]] end
function source:is_available()
  local buf = api.nvim_get_current_buf()
  local draft = drafts[buf]
  local row = draft and draft.first_row(buf)
  return row and api.nvim_win_get_cursor(0)[1] >= row or false
end
function source:complete(request, callback)
  local ctx = request.context
  local draft = drafts[ctx.bufnr]
  local draft_row = draft and draft.first_row(ctx.bufnr)
  if not draft_row or ctx.cursor.row < draft_row then return callback({ items = {} }) end
  local before = ctx.cursor_before_line or ""
  local line = ctx.cursor.row - 1
  local start, prefix = slash_prefix(ctx.cursor.row, draft_row, before)
  if prefix then
    return commands.complete(draft.thread, prefix, function(items)
      callback({ isIncomplete = true, items = vim.tbl_map(function(item)
        return {
          label = item.label, documentation = item.description, kind = vim.lsp.protocol.CompletionItemKind.Keyword,
          textEdit = edit(line, start - 1, #before, item.label),
        }
      end, items) })
    end)
  end

  start, prefix = before:match("()@([^%s@]*)$")
  if not prefix then return callback({ items = {} }) end
  files(draft.thread.root, function(paths) callback({ items = path_items(paths, prefix, line, start - 1, #before) }) end)
end

function M.attach(buf, thread, first_row)
  drafts[buf] = { thread = thread, first_row = first_row }
  api.nvim_create_autocmd("BufWipeout", {
    buffer = buf, once = true, callback = function() drafts[buf] = nil end,
  })
  local ok, cmp = pcall(require, "cmp")
  if not ok then return end
  if not registered then
    cmp.register_source(source_name, source)
    registered = true
  end
  local function enabled()
    return vim.bo[buf].modifiable and not vim.b[buf].cmp_off and vim.b[buf].completion ~= false
  end
  api.nvim_buf_call(buf, function()
    cmp.setup.buffer({
      enabled = enabled,
      sources = { { name = source_name, keyword_length = 1 } },
    })
  end)
  local previous
  api.nvim_create_autocmd({ "InsertEnter", "TextChangedI" }, {
    buffer = buf,
    callback = function(event)
      if event.event == "InsertEnter" then previous = nil; return end
      local cursor = api.nvim_win_get_cursor(0)
      local contiguous = previous and previous[1] == cursor[1] and previous[2] + 1 == cursor[2]
      previous = cursor
      if contiguous or not enabled() then return end
      local draft_row = first_row(buf)
      if not draft_row or cursor[1] < draft_row then return end
      -- nvim-cmp skips the first change in a buffer and cursor jumps from multi-byte edits or paste.
      local before = api.nvim_get_current_line():sub(1, cursor[2])
      if slash_prefix(cursor[1], draft_row, before) or before:match("@[^%s@]*$") then cmp.complete() end
    end,
  })
end

return M
