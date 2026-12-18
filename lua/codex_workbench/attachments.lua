local M = {}
local api = vim.api

-- New buffers may not be on disk yet. Resolve the nearest existing
-- ancestor so a symlinked directory cannot silently change the project.
function M.in_project(root, path)
  if not vim.fs.relpath(root, path) then return false end
  while path and path ~= root do
    local real = vim.uv.fs_realpath(path)
    if real then return vim.fs.relpath(root, real) ~= nil end
    if vim.uv.fs_lstat(path) then return false end
    path = vim.fs.dirname(path)
  end
  return path == root
end

function M.capture(buf, visual, root)
  local file = api.nvim_buf_get_name(buf)
  if file == "" or vim.bo[buf].buftype ~= "" then return nil end
  if not M.in_project(root, file) then return nil, "Source file is outside the current project" end
  local head, tail = vim.fn.getpos("."), vim.fn.getpos("v")
  if not visual then
    local excerpt = vim.bo[buf].modified and api.nvim_get_current_line() or nil
    return { root = root, path = file, row = head[2], col = head[3], excerpt = excerpt }
  end
  local mode = api.nvim_get_mode().mode
  local opts = { type = mode, exclusive = vim.o.selection == "exclusive" }
  local excerpt = table.concat(vim.fn.getregion(tail, head, opts), "\n")
  local bounds = vim.fn.getregionpos(tail, head, opts)
  local first = bounds[1] and bounds[1][1] or head
  local last = bounds[#bounds] and bounds[#bounds][2] or tail
  return { root = root, path = file, row = first[2], col = math.max(first[3], 1),
    end_row = last[2], end_col = math.max(last[3], 1), excerpt = excerpt }
end

function M.label(ref)
  local path = vim.fs.relpath(ref.root, ref.path) or ref.path
  local location = ("%s:%d:%d"):format(path, ref.row, ref.col or 1)
  if ref.end_row then location = ("%s–%d:%d"):format(location, ref.end_row, ref.end_col) end
  return location
end

-- Resolve literal filenames. vim.fs.relpath expands environment variables,
-- so it can turn a file named "$USER.lua" into a different reference.
function M.inline_reference(root, path)
  if path == "" or path:find("[%z\r\n]") then return end
  local prefix = root == "/" and "/" or root .. "/"
  local full = vim.startswith(path, "/") and path or vim.fs.joinpath(root, path)
  full = vim.fs.normalize(full, { expand_env = false })
  if not vim.startswith(full, prefix) then return end
  local real = vim.uv.fs_realpath(full)
  if not real or not vim.startswith(real, prefix) then return end
  local info = vim.uv.fs_stat(real)
  if info and info.type == "file" then
    return { root = root, path = full, relative = full:sub(#prefix + 1) }
  end
end

function M.inline_references(root, text)
  local seen, result, cursor = {}, {}, 1
  while true do
    local at = text:find("@", cursor, true)
    if not at then break end
    local start, path = at + 1
    cursor = start
    if text:sub(start, start) == '"' then
      -- Consume the entire quoted token, even if missing or malformed. An
      -- embedded @ never names a second file. Resume after a broken line.
      cursor = start + 1
      while cursor <= #text do
        local char = text:sub(cursor, cursor)
        cursor = cursor + 1
        if char == '"' then
          local ok, value = pcall(vim.json.decode, text:sub(start, cursor - 1))
          if ok then path = value end
          break
        elseif char == "\n" then break
        elseif char == "\\" then cursor = cursor + 1 end
      end
    else
      cursor = text:find("[%s\"']", start) or (#text + 1)
      path = text:sub(start, cursor - 1)
    end
    local ref = path and M.inline_reference(root, path)
    if ref and not seen[ref.path] then
      seen[ref.path] = true
      result[#result + 1] = ref
    end
  end
  return result
end

function M.input(text, refs, root)
  local parts = {}
  if vim.trim(text) ~= "" then parts[#parts + 1] = text end
  for _, ref in ipairs(refs) do
    local piece = "源码位置 · " .. M.label(ref)
    if ref.kind == "hunk" then
      piece = ("改动位置 · 轮次 %s · %s · %s"):format(ref.turn_id, ref.side, M.label(ref))
    end
    if ref.excerpt then piece = piece .. "\n" .. ref.excerpt end
    parts[#parts + 1] = piece
  end
  for _, ref in ipairs(M.inline_references(root, text)) do
    parts[#parts + 1] = "文件引用 · " .. ref.relative
  end
  return table.concat(parts, "\n\n")
end

return M
