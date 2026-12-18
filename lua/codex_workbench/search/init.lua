local M = {}
local api = vim.api
local history = require("codex_workbench.search.history")
local match = require("codex_workbench.search.match")
local threads = require("codex_workbench.threads")
local turns = require("codex_workbench.turns")
local chat = require("codex_workbench.chat")
local preview = require("codex_workbench.search.preview")
local ui = require("codex_workbench.ui")

local function mounted(t)
  return t and t.id and not t.retired and t.transcript and api.nvim_buf_is_loaded(t.transcript)
    and chat.current(t.transcript) == t and (t.loaded or #turns.get(t.transcript) > 0)
end

local function find(data, all, pattern, publish)
  local query = match.query(pattern)
  local host = { root = data.ctx.root }
  local stopped, stop_remote, ticket
  local function alive() return not stopped end
  local function select_preview()
    if ticket then
      ticket.stale = true
      if ticket.cancel then ticket.cancel() end
    end
    ticket = {}
    return ticket
  end
  local function cancel()
    stopped = true
    select_preview()
    if stop_remote then stop_remote() end
  end

  local questions, answers, seen = {}, {}, {}
  local function add(row)
    if seen[row.id] then return end
    seen[row.id] = true
    if data.locked then row.disabled, row.locked = true, true end
    row.host, row.query, row.alive, row.select_preview = host, query, alive, select_preview
    local dst = row.hit and not row.hit.user and answers or questions
    dst[#dst + 1] = row
  end
  local pending, finished
  local function display(note)
    if stopped then return end
    local rows = vim.list_extend(vim.list_extend({}, questions), answers)
    if not note and #rows == 0 then note = "No matching turns" end
    if note then
      rows[#rows + 1] = { disabled = true, text = note, label = note, alive = alive,
        select_preview = select_preview, preview_key = note }
    end
    publish(rows, not all and query.text == "" and data.initial or nil)
  end
  local function progress()
    if pending then return end
    pending = true
    vim.defer_fn(function()
      pending = false
      if not finished then display("Searching…") end
    end, 45)
  end
  local function done(errors)
    finished = true
    display(errors and errors > 0 and ("Partial results · %d failed"):format(errors) or nil)
  end
  if all and query.number then
    display("Choose This thread to search by turn number")
    return cancel
  end
  if all and query.text == "" then
    display("Loading recent threads…")
    stop_remote = history.recent(host, function(rows)
      if stopped then return end
      for _, row in ipairs(rows or {}) do add(row) end
      display(rows and "Type to search all history" or "Could not load recent threads")
    end)
    return cancel
  end
  local selected = data.thread_id and threads.lookup(data.root, data.thread_id)
  if not all and not selected and not data.target then
    add({ id = "choose", resume = true, text = "Choose a thread · Alt-s for all history",
      title = "Enter to open thread history", owner = "No linked thread", root = host.root })
    display()
    return cancel
  end
  local skip, deadline = {}, 0
  local function pause()
    if vim.uv.hrtime() >= deadline then coroutine.yield() end
  end
  local function local_search(t)
    if not mounted(t) or skip[t.id] then return end
    skip[t.id] = true
    match.local_rows(t, query, all, add, pause)
  end
  local scan = coroutine.create(function()
    local_search(selected)
    if all then
      for _, t in ipairs(threads.opened()) do local_search(t) end
    end
  end)
  local function step()
    if stopped then return end
    deadline = vim.uv.hrtime() + 4000000
    local ok, err = coroutine.resume(scan)
    if not ok then
      ui.notify("Could not search local turns · " .. tostring(err))
      return done(1)
    end
    if coroutine.status(scan) ~= "dead" then
      progress()
      return vim.schedule(step)
    end
    if not all and skip[data.thread_id] then return done() end
    display("Searching…")
    vim.defer_fn(function()
      if stopped then return end
      local target = not all and (data.target or match.meta(selected)) or nil
      stop_remote = history.scan(host, query, skip, function(row)
        add(row)
        progress()
      end, done, target)
    end, 120)
  end
  step()
  return cancel
end

function M.node(all, recent)
  return {
    title = recent and "Thread" or all and "All history" or "Codex · Turns",
    scopeable = not recent,
    scopes = { { id = "codex_turns", label = "This thread" }, { id = "codex_all_turns", label = "All history" } },
    parent_scope = all and "codex_turns" or nil,
    items = {},
    preview = preview.render,
    picker_opts = function(ctx)
      local data = ctx.codex_turn_search[1]
      if recent then
        local target = ctx.codex_search_target[1]
        data = { ctx = data.ctx, thread_id = target.id, root = target.cwd, target = target, locked = data.locked }
      end
      return { hints = { mode = "hidden" }, live_finder = function(pattern, publish)
        return find(data, all, pattern, publish)
      end }
    end,
    on_confirm = function(row, ctx)
      if not row or row.disabled or not row.alive() then return end
      if row.target then
        ctx.codex_search_target = { row.target }
        return "codex_history_turns"
      end
      local data = ctx.codex_turn_search[1]
      vim.schedule(function() data.open(row) end)
    end,
  }
end

function M.open(ctx, t, open)
  local buf = api.nvim_win_get_buf(ctx.canvas)
  local here = t and t.transcript == buf and turns.at(buf, api.nvim_win_get_cursor(ctx.canvas)[1] - 1)
  local data = { ctx = ctx, root = ctx.root, thread_id = t and t.id, open = open,
    initial = here and t.id and t.id .. "/" .. here.id or nil }
  require("router").open("codex_turns", { codex_turn_search = { data } })
end

-- A rejected resume must never retry implicitly. Reopen the matching result
-- using only read APIs and allow other turns in that thread to be inspected.
function M.in_use(ctx, row)
  local target = { cwd = row.root, id = row.thread_id }
  require("router").open("codex_history_turns", {
    codex_turn_search = { { ctx = ctx, locked = true } }, codex_search_target = { target },
  }, { prompt = row.query.text, selected_id = row.id }, { breadcrumb_label = "In use · Read only" })
end

function M.jump(t, row)
  local turn, hit = match.locate(t, row)
  if not turn or not turns.jump(t.transcript, turn.id, hit and hit.row) then
    return ui.notify("Turn changed. Search again.")
  end
  if hit then api.nvim_win_set_cursor(0, { hit.row + 1, hit.col }) end
  vim.cmd("normal! zz")
end

return M
