-- Keep picker pages metadata-only. Only the selected document is resumed,
-- using its own project connection and the ordinary Workspace activator.
local scope = require("codex_workbench.scope")
local threads = require("codex_workbench.threads")
local requests = require("codex_workbench.requests")

local function preview(c, item)
  c.request("thread/turns/list", { threadId = item.id, limit = 3, sortDirection = "desc", itemsView = "full" },
    function(result, err)
      if not c.current() then return end
      if err then return c.fail(err) end
      if type(result) ~= "table" or not vim.islist(result.data) then return c.fail("Invalid preview response") end
      local lines = { "# " .. item.label, "", item.root, item.id, "" }
      local function append(role, text)
        if type(text) ~= "string" then return end
        lines[#lines + 1] = "## " .. role
        lines[#lines + 1] = ""
        vim.list_extend(lines, vim.split(text, "\n", { plain = true }))
        lines[#lines + 1] = ""
      end
      for i = #result.data, 1, -1 do
        local turn = result.data[i]
        if type(turn) ~= "table" or not vim.islist(turn.items) then return c.fail("Could not load preview messages") end
        for _, message in ipairs(turn.items) do
          if type(message) ~= "table" then return c.fail("Could not load preview messages") end
          if message.type == "agentMessage" then append("Codex", message.text) end
          if message.type == "userMessage" and vim.islist(message.content) then
            for _, input in ipairs(message.content) do
              if type(input) == "table" then append("You", requests.readable(input.text)) end
            end
          end
        end
      end
      if #lines == 5 then lines[#lines + 1] = "No text messages" end
      c.report("Last three turns · " .. item.id:sub(-8), lines, "markdown")
    end)
end

local function open(c, item, archived)
  local catalog = require("codex_workbench.catalog")
  local root, id = item.root, item.id
  local function activate()
    if not c.current() then return end
    if not catalog.includes(c.thread, root) then return c.fail("Project is no longer in this workspace") end
    threads.attach(root, id, function(t, err)
      if not c.current() then return end
      if err then return c.fail((archived and "Unarchived but could not open · " or "") .. err) end
      if t.root ~= root or t.id ~= id or not c.actions.activate(root, id) then
        return c.fail("Could not open a chat in this project")
      end
      c.done()
    end)
  end
  local t = threads.lookup(root, id)
  if t and (t.retired == "delete" or t.session_mutation) then return c.fail("Thread deleted or updating") end
  if not archived then
    if t and t.retired then return c.fail("Thread archived. Use /resume --archived to restore it.") end
    return activate()
  end
  c.confirm("Unarchive and open · " .. item.label .. "?", function()
    if not catalog.includes(c.thread, root) then return c.fail("Project is no longer in this workspace") end
    c.request("thread/unarchive", { threadId = id }, function(result, err)
      if err then return c.fail(err) end
      local meta = type(result) == "table" and result.thread
      if type(meta) ~= "table" or meta.id ~= id or scope.root(meta.cwd) ~= root then
        return c.fail("Unarchive not confirmed")
      end
      if t then t.retired = nil end
      catalog.update(root, id, threads.label(meta), meta.updatedAt)
      activate()
    end)
  end)
end

local switches = {
  { key = "all", label = "Scope", off = "Current project", on = "Entire workspace" },
  { key = "archived", label = "Status", off = "Active", on = "Archived" },
  { key = "created", label = "Sort", off = "Last updated", on = "Created" },
  { key = "preview", label = "Action", off = "Open", on = "Preview last three turns" },
}

local function resume(c, arg)
  local catalog = require("codex_workbench.catalog")
  local options = {}
  while vim.startswith(arg, "--") do
    local flag, rest = arg:match("^%-%-(%S*)%s*(.*)$")
    arg = rest
    if flag == "" then break end
    if not vim.iter(switches):any(function(s) return s.key == flag end) then
      return c.fail("/resume does not support --" .. flag)
    end
    options[flag] = true
  end
  local params = { limit = 100, sortDirection = "desc" }
  if #arg == 36 and arg:match("^%x+%-%x+%-%x+%-%x+%-%x+$") then
    params.includedThreadIds = { arg }
  elseif arg ~= "" then
    params.searchTerm = arg
  end
  local pages = {}
  local function page(cursor)
    params.cursor = cursor
    params.cwd = options.all and catalog.roots(c.thread) or c.thread.root
    params.sortKey = options.created and "created_at" or "updated_at"
    params.archived = options.archived or false
    local roots = type(params.cwd) == "table" and params.cwd or { params.cwd }
    c.request("thread/list", vim.deepcopy(params), function(result, err)
      if not c.current() then return end
      if err then return c.fail(err) end
      if type(result) ~= "table" or not vim.islist(result.data) then return c.fail("Invalid thread list response") end
      local rows = {}
      for _, meta in ipairs(result.data) do
        if type(meta) ~= "table" or type(meta.id) ~= "string" or meta.id == "" or type(meta.cwd) ~= "string" then
          return c.fail("Invalid thread summary")
        end
        local root = scope.root(meta.cwd)
        if vim.list_contains(roots, root) then
          local stamp = options.created and meta.createdAt or meta.updatedAt
          local date = type(stamp) == "number" and os.date("%m-%d %H:%M · ", stamp) or ""
          local project = options.all and vim.fs.basename(root) .. " · " or ""
          local label = date .. project .. meta.id:sub(-8) .. " · " .. threads.label(meta)
          rows[#rows + 1] = { label = label, id = meta.id, root = root }
        end
      end
      local more = result.nextCursor
      if type(more) == "string" and more ~= "" then
        if more == cursor or vim.list_contains(pages, more) then return c.fail("Repeated thread pagination cursor") end
        rows[#rows + 1] = { label = "Next page", next_page = more }
      end
      if cursor then rows[#rows + 1] = { label = "Previous page", previous = true } end
      local title = { "Codex", #rows == 0 and "No matches" or "History" }
      for _, switch in ipairs(switches) do
        title[#title + 1] = options[switch.key] and switch.on or switch.off
        local target = options[switch.key] and switch.off or switch.on
        rows[#rows + 1] = { label = switch.label .. " → " .. target, switch = switch.key }
      end
      c.select(rows, { prompt = table.concat(title, " · "), format_item = function(item) return item.label end },
        function(item)
          if item.switch then
            options[item.switch] = not options[item.switch]
            pages = {}
            return page()
          end
          if item.next_page then
            pages[#pages + 1] = cursor or false
            return page(item.next_page)
          end
          if item.previous then return page(table.remove(pages) or nil) end
          if not catalog.includes(c.thread, item.root) then return c.fail("Project is no longer in this workspace") end
          if options.preview then return preview(c, item) end
          open(c, item, options.archived)
        end)
    end)
  end
  page()
end

return {
  label = "/resume", description = "Resume a conversation [options] [title or full ID]", arguments = true, run = resume,
  options = vim.tbl_map(function(s) return { label = "/resume --" .. s.key, description = s.on } end, switches),
}
