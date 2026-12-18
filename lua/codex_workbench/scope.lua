local M = {}
local uv = vim.uv
local function empty()
  return { projects = {}, opened = {}, drafts = {}, reviews = {} }
end
local unnamed = empty()

function M.root(path)
  if type(path) ~= "string" or path == "" then return nil end
  path = vim.fs.normalize(vim.fn.fnamemodify(path, ":p")):gsub("/+$", "")
  if path == "" then return "/" end
  return uv.fs_realpath(path) or path
end

function M.project(canvas)
  local ok, tab = pcall(require, "workspace.tab")
  if ok then
    if canvas and vim.api.nvim_win_is_valid(canvas) then
      local buf = vim.api.nvim_win_get_buf(canvas)
      local file = vim.bo[buf].buftype == "" and M.root(vim.api.nvim_buf_get_name(buf))
      local best
      if file then
        for _, path in ipairs(require("workspace.scope").tab_roots()) do
          local root = M.root(path)
          if root and vim.fs.relpath(root, file) and (not best or #root > #best) then best = root end
        end
      end
      if best then return best end
    end
    local current = tab.current()
    local id = current and current.active_project_id
    local project = id and require("workspace.project").get(id)
    if project then return M.root(project.root) end
  end
  local cwd = vim.fn.getcwd()
  return M.root(vim.fs.root(cwd, ".git") or cwd)
end

function M.session()
  local ok, session = pcall(require, "workspace.session")
  return ok and session.current() or nil
end

local function filename(name)
  return vim.fn.stdpath("state") .. "/codex-workbench/sessions/" .. vim.fn.sha256(name) .. ".json"
end

-- Active project bindings and the archive are read in the same render pass.
-- Keep one read-only snapshot, invalidated by atomic replacement or external edits.
local last
local function read(name)
  if not name then return unnamed end
  local path = filename(name)
  local stat = uv.fs_stat(path)
  if not stat then return empty() end
  if last and last.name == name and last.stat.ino == stat.ino and last.stat.size == stat.size
      and vim.deep_equal(last.stat.mtime, stat.mtime) then return last.record end
  local ok, lines = pcall(vim.fn.readfile, path)
  local record
  if ok then ok, record = pcall(vim.json.decode, table.concat(lines, "\n")) end
  if not ok or type(record) ~= "table" then return empty() end
  if type(record.projects) ~= "table" then record.projects = {} end
  if type(record.opened) ~= "table" then record.opened = {} end
  if type(record.drafts) ~= "table" then record.drafts = {} end
  if type(record.reviews) ~= "table" then record.reviews = {} end
  last = { name = name, stat = stat, record = record }
  return record
end

local review_cache
local function write(name, record)
  last, review_cache = nil, nil
  local path = filename(name)
  vim.fn.mkdir(vim.fs.dirname(path), "p", 448)
  local temp = ("%s.%d.%s.tmp"):format(path, uv.os_getpid(), tostring(uv.hrtime()))
  local ok, result = pcall(vim.fn.writefile, { vim.json.encode(record) }, temp, "bs")
  if ok and result == 0 then ok = uv.fs_rename(temp, path) ~= nil else ok = false end
  if ok then return true end
  uv.fs_unlink(temp)
  vim.notify("Could not save workspace thread references", vim.log.levels.ERROR)
  return false
end

-- One snapshot per Workspace, shared by every document in a drawer pass.
function M.reviews(name, root, id)
  if not review_cache or review_cache.name ~= name then
    review_cache = { name = name, data = read(name).reviews }
  end
  local project = review_cache.data[root]
  local ids = type(project) == "table" and project[id]
  return type(ids) == "table" and vim.islist(ids) and ids or {}
end

function M.set_reviews(name, root, id, ids)
  local record = read(name)
  local project = type(record.reviews[root]) == "table" and record.reviews[root] or {}
  project[id] = #ids > 0 and ids or nil
  record.reviews[root] = next(project) and project or nil
  return not name or write(name, record)
end

function M.bindings(name)
  return read(name).projects
end

function M.opened(name, root)
  local opened = read(name).opened
  if not root then return opened end
  return opened[root] or {}
end

function M.draft_key(name, root)
  local value = read(name).drafts[root]
  -- Older snapshots and unnamed drafts use a bare key.
  local key = type(value) == "table" and value.key or value
  if type(key) == "string" and key:match("^draft%-%x+$") then
    return key, type(value) == "table" and type(value.name) == "string" and value.name or nil
  end
end

function M.update_opened(name, documents, drafts)
  local record = read(name)
  local changed = false
  for root, entries in pairs(documents) do
    local saved = record.opened[root] or {}
    for id, entry in pairs(entries) do
      if not vim.deep_equal(saved[id], entry) then
        saved[id], changed = entry, true
      end
    end
    record.opened[root] = saved
  end
  for root, value in pairs(drafts or {}) do
    local key = value or nil
    if not vim.deep_equal(key, record.drafts[root]) then record.drafts[root], changed = key, true end
  end
  return not name or not changed or write(name, record)
end

-- Update only existing references. A title notification must never make a
-- historical thread active or mark an unopened document as previously open.
function M.update_thread(name, root, id, label)
  local record = read(name)
  local opened = record.opened[root]
  local entry = opened and opened[id]
  local changed = false
  if entry and label and entry.name ~= label then
    entry.name, changed = label, true
  elseif not label then
    if entry then opened[id], changed = nil, true end
    local reviews = record.reviews[root]
    if type(reviews) == "table" and reviews[id] then reviews[id], changed = nil, true end
    if record.projects[root] == id then record.projects[root], changed = nil, true end
  end
  return not name or not changed or write(name, record)
end

function M.binding(name, root)
  local id = M.bindings(name)[root]
  return type(id) == "string" and id or nil
end

function M.bind(name, root, id)
  local record = read(name)
  if record.projects[root] == id then return end
  record.projects[root] = id
  if name then write(name, record) end
end

function M.setup(group, changed)
  local previous = M.session()
  vim.api.nvim_create_autocmd("User", {
    group = group,
    pattern = { "WorkspaceSessionSaved", "WorkspaceSessionLoaded", "WorkspaceSessionRenamed", "WorkspaceSessionDeleted" },
    callback = function(event)
      review_cache = nil
      local data = event.data or {}
      if event.match == "WorkspaceSessionSaved" and data.name and not uv.fs_stat(filename(data.name)) then
        local roots = require("workspace.scope").session_roots()
        local source = read(previous)
        local record = empty()
        roots[#roots + 1] = M.project()
        for _, path in ipairs(roots) do
          local root = M.root(path)
          if root then
            record.projects[root], record.opened[root] = source.projects[root], source.opened[root]
            record.drafts[root] = source.drafts[root]
            record.reviews[root] = source.reviews[root]
          end
        end
        if next(record.projects) or next(record.opened) or next(record.drafts) or next(record.reviews) then write(data.name, record) end
      elseif event.match == "WorkspaceSessionRenamed" and data.from and data.to and uv.fs_stat(filename(data.from)) then
        local ok = uv.fs_rename(filename(data.from), filename(data.to))
        if not ok then vim.notify("Could not rename workspace thread references", vim.log.levels.ERROR) end
      elseif event.match == "WorkspaceSessionDeleted" and data.name and uv.fs_stat(filename(data.name)) then
        local ok = uv.fs_unlink(filename(data.name))
        if not ok then vim.notify("Could not delete workspace thread references", vim.log.levels.ERROR) end
      end
      previous = M.session()
      changed(event.match)
    end,
  })
end

return M
