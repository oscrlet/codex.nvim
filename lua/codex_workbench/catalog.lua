-- Metadata only. Opening the Router starts discovery, rendering it never
-- creates a thread or resumes one. Open buffers always win over list summaries.
local M = {}
local api = vim.api
local document = require("codex_workbench.document")
local scope = require("codex_workbench.scope")
local threads = require("codex_workbench.threads")
local chat = require("codex_workbench.chat")
local activity = require("codex_workbench.activity")
local review = require("codex_workbench.review")
local requests = require("codex_workbench.requests")
local index = {}

local function roots(ctx)
  local result = {}
  if package.loaded.workspace then
    for _, path in ipairs(require("workspace.scope").session_roots()) do
      result[scope.root(path)] = true
    end
  end
  if not next(result) then result[ctx.root] = true end
  return result
end

function M.roots(ctx)
  local paths = vim.tbl_keys(roots(ctx))
  table.sort(paths)
  return paths
end

-- A list request may have captured a stale title, or a thread that has
-- since been archived/deleted. Replay concurrent changes at page commit.
function M.update(root, id, label, updated)
  local cached = index[root]
  if not cached then return end
  local old = cached.items[id]
  local item = label and { name = label, updated = updated or old and old.updated }
  cached.items[id] = item
  if cached.changes then cached.changes[id] = item or false end
end

function M.includes(ctx, root)
  return roots(ctx)[root] == true
end

function M.discover(ctx)
  local requested, grouped = {}, {}
  for root in pairs(roots(ctx)) do
    local prior = index[root]
    if (not prior or prior.time and vim.uv.now() - prior.time > 60000) and vim.fn.isdirectory(root) == 1 then
      requested[#requested + 1] = root
      index[root] = { items = prior and prior.items or {}, changes = {} }
      grouped[root] = {}
    end
  end
  if not next(grouped) then return end
  -- Codex's cwd filter accepts a list. Use one connection for every page,
  -- leaving all other projects dormant until a user opens a conversation.
  local host = grouped[ctx.root] and ctx.root or requested[1]
  local cursors = {}
  local function page(cursor)
    threads.list(host, cursor, function(list, err, more)
      for _, meta in ipairs(list or {}) do
        local root = grouped[meta.cwd] and meta.cwd or scope.root(meta.cwd)
        if grouped[root] and type(meta.id) == "string" and meta.id ~= "" then
          grouped[root][meta.id] = { name = threads.label(meta), updated = meta.updatedAt }
        end
      end
      if not err and more and more ~= "" then
        if not cursors[more] then
          cursors[more] = true
          return page(more)
        end
        err = "Repeated thread list cursor"
      end
      for root, items in pairs(grouped) do
        if not err then
          for id, change in pairs(index[root].changes) do items[id] = change or nil end
          index[root].items = items
        end
        index[root].changes = nil
        index[root].time = vim.uv.now()
      end
      for root in pairs(roots(ctx)) do
        if grouped[root] then
          if err then vim.notify("Could not refresh Codex history · " .. err, vim.log.levels.WARN) end
          api.nvim_exec_autocmds("User", { pattern = "CodexWorkbenchChanged", data = { history = true } })
          break
        end
      end
    end, requested)
  end
  page()
end

local function describe(item, t, mounted_drawer)
  if not t.id then
    item.name = "Codex · " .. (t.local_name or "Local draft")
    item.untitled = not t.local_name
    item.draft_key, item.draft, item.work_state = t.draft_key, document.has_draft(t), "quiet"
    return item
  end
  -- A freshly enumerated buffer already carries its drawer title and
  -- status. Router retains the thread-ID fallback for unnamed results.
  if not mounted_drawer then
    local title = threads.title(t.meta)
    item.name = "Codex · " .. (title or threads.label(t.meta))
    item.untitled = not title
    item.status = chat.status(t)
  end
  item.work_state = review.state(t)
  item.pending = t.pending_label ~= nil
  if t.transcript and api.nvim_buf_is_loaded(t.transcript) then
    item.opened = true
    item.draft = document.has_draft(t)
  end
  local _, elapsed = activity.latest(t)
  item.elapsed = elapsed
  return item
end

function M.decorate(item, mounted_drawer)
  local t = item.buf and chat.current(item.buf) or nil
  if not t and item.thread_id then t = threads.lookup(item.root, item.thread_id) end
  if t and not t.retired and t.root == item.root and t.id == item.thread_id then return describe(item, t, mounted_drawer) end
end

-- Workbench passes a copy of each descriptor. Mounted buffers still need
-- their inventory metadata. A single changed row can also be refreshed in place.
local attention = { Error = true, ["Load failed"] = true, ["In use"] = true, Unconfirmed = true }

function M.title(name)
  return (name:gsub("^Codex · ", ""))
end

function M.project(item, drawer, refresh)
  if refresh then
    if not M.decorate(item) then return end
  elseif not item.provider then
    M.decorate(item, drawer and item.buf ~= nil)
  end
  item.name = M.title(item.name)
  local draft = (item.draft or item.modified) and "Draft"
  local opened = item.opened and "Opened"
  if drawer then
    if item.untitled then item.name = item.thread_id and "Untitled" or "New thread" end
    if not item.work_state and not item.pending and (item.status == "Running" or item.status == "Sending") then
      item.work_state = "working"
    end
    item.attention = attention[item.status]
  else
    item.badge = item.status or draft or opened
    item.foreground = item.buf ~= nil or item.active == true or item.status ~= nil or item.draft == true
  end
  item.search_text = table.concat({ item.name, item.kind, item.root or "", item.path or "", item.thread_id or "",
    item.status or "", draft or "", opened or "", item.pending and "Pending" or "", item.elapsed or "" }, " ")
  return item
end

-- Mounted documents win. The archive, history pages and pending requests
-- may each report the same thread, even without a Workbench inventory.
local function first_occurrence(ctx)
  local seen = {}
  return function(id)
    if seen[id] or (ctx.has_document and ctx.has_document(id)) then return false end
    seen[id] = true
    return true
  end
end

-- The drawer must be independent of both the saved index and the Router cache.
-- Keep cross-project activation with the provider, even if the buffer exists.
function M.open_items(ctx, each_open)
  local result, projects, include = {}, roots(ctx), first_occurrence(ctx)
  local function append(t, pending_only)
    local id = chat.document_id(t)
    if not include(id) then return end
    local item = describe({
      id = id, kind = "codex", root = t.root, thread_id = t.id, pending_only = pending_only,
    }, t)
    if not pending_only and t.root == ctx.root then item.buf = t.transcript end
    result[#result + 1] = item
  end
  each_open(ctx.session, function(t)
    if projects[t.root] then append(t, false) end
  end)
  -- Requests outside the open list contribute only an action.
  requests.each(function(t) append(t, true) end)
  return result
end

function M.items(ctx, known, local_draft)
  local result, include, prefix = {}, first_occurrence(ctx), {}
  local bindings = scope.bindings(ctx.session)
  local saved = scope.opened(ctx.session)
  local function append(root, id, meta, external)
    prefix[root] = prefix[root] or ("codex:" .. vim.fn.sha256(root) .. ":")
    local uid = prefix[root] .. id
    if not include(uid) then return end
    local prior = saved[root] and saved[root][id]
    local t = threads.lookup(root, id)
    if t and t.retired then return end
    local record = {
      id = uid, thread_id = id, root = root, kind = "codex",
      name = "Codex · " .. (meta and meta.name or prior and prior.name or id:sub(-8)),
      draft = prior and prior.has_draft, opened = prior ~= nil or t and t.transcript ~= nil,
      active = root == ctx.root and bindings[root] == id, pending_only = external,
      updated = meta and tonumber(meta.updated) or 0,
    }
    if t then
      describe(record, t)
      if root == ctx.root and t.transcript and api.nvim_buf_is_loaded(t.transcript)
          and vim.bo[t.transcript].buflisted then record.buf = t.transcript end
    end
    result[#result + 1] = record
  end
  local projects = roots(ctx)
  for root in pairs(projects) do
    local draft_key, open, name
    if local_draft then draft_key, open, name = local_draft(ctx.session, root, true) end
    local uid = draft_key and "codex:" .. vim.fn.sha256(root) .. ":" .. draft_key
    if uid and include(uid) then
      result[#result + 1] = {
        id = uid, kind = "codex", root = root,
        draft_key = draft_key, name = "Codex · " .. (name or "Local draft"), draft = not open or document.has_draft(open),
        opened = true, active = false, updated = 0,
      }
    end
    local cached = index[root]
    local function add(id) append(root, id, cached and cached.items[id]) end
    if bindings[root] then add(bindings[root]) end
    for id in pairs(known(ctx.session, root) or {}) do add(id) end
    for id in pairs(saved[root] or {}) do add(id) end
    if cached then for id in pairs(cached.items) do add(id) end end
  end
  requests.each(function(t) append(t.root, t.id, nil, not projects[t.root]) end)
  table.sort(result, function(a, b)
    if a.active ~= b.active then return a.active end
    if a.updated ~= b.updated then return a.updated > b.updated end
    return a.id < b.id
  end)
  return result
end

return M
