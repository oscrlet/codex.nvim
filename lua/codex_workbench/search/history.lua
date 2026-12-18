-- All requests use the invoking project's connection. Searching and previewing
-- never resume, subscribe to, or create a thread.
local M = {}
local match = require("codex_workbench.search.match")
local threads = require("codex_workbench.threads")
local scope = require("codex_workbench.scope")
local sources = { "cli", "vscode", "exec", "appServer", "subAgent", "subAgentReview",
  "subAgentCompact", "subAgentThreadSpawn", "subAgentOther", "unknown" }

local function page(result)
  return type(result) == "table" and type(result.data) == "table" and vim.islist(result.data)
end

local function unsupported(err, detail)
  local message = type(err) == "string" and err:lower() or ""
  return detail and detail.code == -32601 or message:find("unknown method", 1, true)
    or message:find("unknown variant `thread/", 1, true)
end

function M.recent(host, callback)
  return threads.request(host, "thread/list", { currentAccountOnly = true, limit = 50,
    includeAttachedThreads = true, sourceKinds = sources, sortKey = "updated_at" }, function(result)
    if not page(result) then return callback(nil) end
    local rows = {}
    for _, meta in ipairs(result.data) do
      local root = scope.root(meta.cwd)
      if root and type(meta.id) == "string" then
        local name = vim.fn.strcharpart(threads.label(meta), 0, 80)
        local label = vim.fs.basename(root) .. " · " .. name
        rows[#rows + 1] = { id = meta.id, text = label, label = label, owner = label,
          root = root, title = "Enter to browse turns", preview_title = "Recent thread",
          target = { cwd = root, id = meta.id, name = name }, preview_key = {} }
      end
    end
    callback(rows)
  end)
end

function M.scan(host, query, skip, add, done, target)
  local cancelled, requests, failures = false, {}, 0
  local function request(method, params, callback)
    if cancelled then return end
    local ticket = {}
    requests[ticket] = method
    ticket.cancel = threads.request(host, method, params, function(result, err, detail)
      requests[ticket] = nil
      if cancelled then return end
      vim.schedule(function()
        if not cancelled then callback(result, err, detail) end
      end)
    end)
  end

  local function pages(method, params, consume, finish)
    local cursors = {}
    local function next_page(cursor)
      params.cursor = cursor
      request(method, params, function(result, err, detail)
        if err or not page(result) then return finish(true, unsupported(err, detail)) end
        for _, item in ipairs(result.data) do consume(item) end
        local more = result.nextCursor
        if type(more) ~= "string" or more == "" then return finish() end
        if cursors[more] then return finish(true) end
        cursors[more] = true
        next_page(more)
      end)
    end
    next_page()
  end

  local function read_turns(meta, complete)
    local number = 0
    pages("thread/turns/list", { threadId = meta.id, itemsView = "full", sortDirection = "asc", limit = 12 },
      function(turn)
        number = number + 1
        local row = match.remote(meta, turn, query, number, not target)
        if row then add(row) end
      end, complete)
  end
  local function occurrences(meta, complete)
    pages("thread/searchOccurrences", { threadId = meta.id, searchTerm = query.text, limit = 64 },
      function(hit)
        if type(hit.turnId) ~= "string" or type(hit.itemId) ~= "string" or type(hit.snippet) ~= "string"
            or type(hit.turnCursor) ~= "string" then return end
        local range = hit.snippetMatchRange
        local col = type(range) == "table" and type(range.start) == "number"
          and vim.str_byteindex(hit.snippet, "utf-16", range.start, false) or nil
        local row = match.row(meta, hit.turnId, nil, nil, { text = hit.snippet, col = col, item = hit.itemId }, true)
        row.cursor = hit.turnCursor
        add(row)
      end, function(err, missing)
        if missing then return read_turns(meta, complete) end
        complete(err)
      end)
  end

  local queue, head, active, listed = {}, 1, 0, false
  local function pump()
    if cancelled then return end
    while active < 2 and head <= #queue do
      local meta = queue[head]
      active, head = active + 1, head + 1
      occurrences(meta, function(err)
        active = active - 1
        if err then failures = failures + 1 end
        pump()
      end)
    end
    if listed and active == 0 then done(failures) end
  end
  local function list(method, archived)
    local params = { limit = 100, currentAccountOnly = true, archived = archived,
      includeAttachedThreads = true, sourceKinds = sources }
    if method ~= "thread/list" then params.searchTerm = query.text end
    pages(method, params, function(result)
      local meta = result.thread or result
      if type(meta.id) ~= "string" or skip[meta.id] then return end
      local root = scope.root(meta.cwd)
      if not root then failures = failures + 1; return end
      skip[meta.id] = true
      queue[#queue + 1] = { id = meta.id, name = threads.label(meta), cwd = root, archived = archived }
      pump()
    end, function(err, missing)
      if missing and method ~= "thread/list" then
        return list(method == "thread/search/stream" and "thread/search" or "thread/list", archived)
      end
      if err then failures = failures + 1 end
      if not archived then return list(method, true) end
      listed = true
      pump()
    end)
  end
  if target then
    read_turns(target, function(err) done(err and 1 or 0) end)
  else
    list("thread/search/stream", false)
  end
  return function()
    cancelled = true
    for ticket, method in pairs(requests) do
      if ticket.cancel then ticket.cancel(method == "thread/search/stream" and "thread/search/stream/cancel" or nil) end
    end
  end
end

function M.preview(host, row, callback)
  return threads.request(host, "thread/turns/list", { threadId = row.thread_id, cursor = row.cursor,
    itemsView = "full", limit = 1 }, function(result)
    local turn = page(result) and result.data[1]
    if turn and turn.id == row.turn_id then
      local title
      for _, item in ipairs(turn.items or {}) do
        if not title and item.type == "userMessage" then
          title = vim.fn.strcharpart(threads.visible_message(item):match("[^\n]+") or "", 0, 96)
        end
        if item.id == row.hit.item then
          local text, user = threads.visible_message(item)
          if text and row.query.re:match_str(text) then return callback(text, user, title) end
        end
      end
    end
    callback(nil)
  end)
end

return M
