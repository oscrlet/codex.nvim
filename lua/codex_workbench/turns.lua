-- The server owns turn identity. Bind only to surviving document anchors.
-- All row offsets are zero based and finish is exclusive.
local M = {}
local api = vim.api
local positions = api.nvim_create_namespace("CodexDocumentItems")
local numbers = api.nvim_create_namespace("CodexTurnNumbers")
local indices = {}
local foldtext = "v:lua.require'codex_workbench.turns'.foldtext()"

-- Resume can omit intermediate replies preserved by the local snapshot.
-- Only unchanged, anchored replies absent from both live and injected history
-- can bridge a gap between two known messages of the same turn.
local function retained_replies(t, buf, parsed)
  local candidates, ends = {}, {}
  for id, saved in pairs(t.document.seen) do
    if saved.mark and saved.role == "Codex" then candidates[id] = saved end
  end
  for _, item in ipairs(t.messages) do candidates[item.id] = nil end
  for _, block in ipairs(t.injected or {}) do
    for _, item in ipairs(block.items) do candidates[item.id] = nil end
  end
  for _, saved in pairs(candidates) do
    local mark = api.nvim_buf_get_extmark_by_id(buf, positions, saved.mark, { details = true })
    local section = parsed.by_row[mark[1]]
    if section and not mark[3].invalid and section.role == saved.role and section.text == saved.text then
      ends[section.row] = section
    end
  end
  return ends
end

-- Search uses buffer ranges, never a second copy of the transcript.
local function searchable(turn, section, id)
  if section.role ~= "你" and section.role ~= "Codex" then return end
  local parts = turn.parts
  parts[#parts + 1] = { user = section.role == "你", first = section.body_start, last = section.body_end, id = id }
end

local function build(t, buf, parsed)
  local entries, by_id, starts = {}, {}, {}
  local index = { entries = entries, by_id = by_id, starts = starts, active = t.turn_id, document = t.document }
  if not parsed or not t.turns or #t.turns == 0 then return index end
  index.draft = parsed.draft.row
  local marks, turns = {}, {}
  local retained
  for n, id in ipairs(t.turns) do turns[id] = { id = id, number = n, count = 0, parts = {} } end
  for _, item in ipairs(t.messages) do
    local turn = turns[item.turn_id]
    if turn then
      turn.count = turn.count + 1
      local seen = t.document.seen[item.id]
      if seen and seen.mark then marks[seen.mark] = { role = item.role, turn = turn, id = item.id } end
    end
  end
  for _, mark in ipairs(api.nvim_buf_get_extmarks(buf, positions, 0, -1, { details = true })) do
    local item = marks[mark[1]]
    local section = parsed.by_row[mark[2]]
    if item and section and not mark[4].invalid and section.role == item.role then
      local turn = item.turn
      if not turn.row then
        turn.row = section.row
        entries[#entries + 1], by_id[turn.id], starts[turn.row] = turn, turn, turn
      elseif turn.finish ~= section.row then
        retained = retained or retained_replies(t, buf, parsed)
        local next_row = turn.finish
        while retained[next_row] do
          searchable(turn, retained[next_row])
          next_row = retained[next_row].finish
        end
        if next_row ~= section.row then turn.split = true end
      end
      searchable(turn, section, item.id)
      turn.finish, turn.count = section.finish, turn.count - 1
      if not turn.user then
        local title = section.text:match("%S[^\n]*")
        if title and (not turn.title or section.role == "你") then
          turn.title, turn.user = vim.fn.strcharpart(title, 0, 160), section.role == "你"
        end
      end
    end
  end
  for _, turn in ipairs(entries) do
    local activity = t.activity and t.activity[turn.id]
    turn.title = turn.title or "Conversation"
    turn.fold = turn.count == 0 and not turn.split and turn.id ~= t.turn_id
      and not (activity and activity.status == "inProgress") and turn.finish > turn.row + 1
  end
  return index
end

-- TextChanged is coalesced in chat. If the user jumps immediately after
-- an edit above the draft, validate the changed anchors before navigating.
local function current(buf)
  local index = indices[buf]
  if index and index.dirty then
    local thread = require("codex_workbench.chat").current(buf)
    if thread then M.update(thread, buf, (require("codex_workbench.document").parse(buf))) end
    return indices[buf]
  end
  return index
end

function M.get(buf)
  local index = current(buf)
  return index and index.entries or {}
end

local function locate(index, row)
  local lo, hi = 1, #index.entries
  while lo <= hi do
    local mid = math.floor((lo + hi) / 2)
    if index.entries[mid].row <= row then lo = mid + 1 else hi = mid - 1 end
  end
  return hi, index.entries[hi]
end

function M.find(buf, id)
  local index = current(buf)
  return index and index.by_id[id]
end

function M.at(buf, row)
  local index = current(buf)
  if not index then return end
  local _, turn = locate(index, row)
  if turn and not turn.split and row < turn.finish then return turn end
end

function M.foldtext()
  local index = indices[api.nvim_get_current_buf()]
  local turn = index and index.starts[vim.v.foldstart - 1]
  if not turn then return vim.fn.foldtext() end
  -- Neovim clips chunks to the window's actual text width.
  return { { ("  ▸ %03d   "):format(turn.number), "WorkbenchTextMuted" },
    { turn.title, "WorkbenchTextSecondary" }, { string.rep(" ", api.nvim_win_get_width(0)), "Folded" } }
end

-- A split's native za/zM/zR state belongs to that window. Sample it only
-- when rebuilding structural folds or saving the workspace.
local function sample(index, updated)
  local choices = {}
  for _, turn in ipairs(index.entries) do
    local at = updated and updated.by_id[turn.id] or turn
    if turn.fold then choices[turn.id] = vim.fn.foldclosed(at.row + 1) ~= -1 end
  end
  return choices
end

local function add_fold(turn, closed)
  vim.cmd(("%d,%dfold"):format(turn.row + 1, turn.finish))
  if not closed then vim.cmd(("silent! %dfoldopen"):format(turn.row + 1)) end
end

local function install(index, choices)
  local options = vim.wo[0][0]
  options.foldmethod, options.foldtext = "manual", foldtext
  options.foldenable, options.foldminlines = true, 0
  vim.cmd("silent keepjumps normal! zE")
  for n, turn in ipairs(index.entries) do
    if turn.fold then
      local closed = choices and choices[turn.id]
      add_fold(turn, closed == true or (closed == nil and n <= #index.entries - 3))
    end
  end
end

function M.capture(win, buf)
  local index = indices[buf]
  if not index or #index.entries == 0 then return end
  return api.nvim_win_call(win, function() return sample(index) end)
end

function M.restore(win, buf, choices)
  local index = indices[buf]
  if not index or type(choices) ~= "table" then return end
  if #index.entries == 0 then
    -- The workspace can mount the snapshot before server history arrives.
    index.pending = index.pending or {}
    index.pending[win] = choices
  else
    api.nvim_win_call(win, function() install(index, choices) end)
  end
end

-- Appending items and completing the active turn leave previous native
-- folds intact. Only rebuild when earlier boundaries actually moved.
local function reusable(old, new)
  -- Reload replaces every number mark even if all message rows stayed put.
  if old and old.document ~= new.document then return end
  if not old or #old.entries == 0 or #old.entries > #new.entries then return end
  local start = #old.entries + 1
  for n, prior in ipairs(old.entries) do
    local entry = new.entries[n]
    if prior.id ~= entry.id or prior.number ~= entry.number or prior.row ~= entry.row then return end
    if prior.fold and (not entry.fold or prior.finish ~= entry.finish) then return end
    if not prior.fold and entry.fold then start = math.min(start, n) end
  end
  return start
end

function M.update(t, buf, parsed, fast)
  local old = indices[buf]
  if fast and old and parsed and old.active == t.turn_id then
    local last = old.entries[#old.entries]
    if last and last.finish == old.draft then
      local tail = last.parts[#last.parts]
      if tail and tail.last == old.draft - 1 then tail.last = parsed.draft.row - 1 end
      last.finish = parsed.draft.row
    end
    old.draft, old.dirty = parsed.draft.row, nil
    return
  end
  local index = build(t, buf, parsed)
  indices[buf] = index
  index.pending = old and old.pending
  local start = reusable(old, index)
  if start and start > #index.entries then return end
  if not start then api.nvim_buf_clear_namespace(buf, numbers, 0, -1) end
  for i = start and #old.entries + 1 or 1, #index.entries do
    local turn = index.entries[i]
    api.nvim_buf_set_extmark(buf, numbers, turn.row, 0, {
      virt_text = { { ("  ▾ %03d"):format(turn.number), "WorkbenchTextMuted" } },
      invalidate = true, end_col = 1,
    })
  end
  if #index.entries == 0 and (not old or #old.entries == 0) then return end
  for _, win in ipairs(vim.fn.win_findbuf(buf)) do
    if api.nvim_win_get_config(win).relative == "" then
      api.nvim_win_call(win, function()
        local saved = index.pending and index.pending[win]
        if saved then index.pending[win] = nil end
        if start and not saved and vim.wo.foldtext == foldtext then
          for i = start, #index.entries do
            local entry = index.entries[i]
            if entry.fold and not (old.entries[i] and old.entries[i].fold) then add_fold(entry, false) end
          end
        else
          install(index, saved or (old and sample(old, index)))
        end
      end)
    end
  end
end

local function move(row)
  if api.nvim_win_get_cursor(0)[1] ~= row + 1 then
    vim.cmd("normal! m'")
    api.nvim_win_set_cursor(0, { row + 1, 0 })
  end
end

function M.jump(buf, id, row)
  local index = current(buf)
  local turn = index and index.by_id[id]
  if not turn or api.nvim_get_current_buf() ~= buf then return false end
  move(row and row >= turn.row and row < turn.finish and row or turn.row)
  vim.cmd("normal! zv")
  return true
end

local function navigate(buf, direction)
  local index = current(buf)
  if not index or #index.entries == 0 then return end
  local row = api.nvim_win_get_cursor(0)[1] - 1
  local n, current = locate(index, row)
  if direction == 0 then
    if current then move(current.row) end
    return
  end
  if direction < 0 and current and row >= current.finish then n = n + 1 end
  local target = index.entries[n + direction]
  if target then
    move(target.row)
  elseif direction > 0 and row < index.draft then
    move(api.nvim_buf_line_count(buf) - 1)
  end
end

-- Expression mappings must not rebuild folds under textlock. The existing
-- number mark follows the first role line even before TextChanged settles.
local function fold_or_indent(buf, key)
  local line = vim.fn.line(".")
  local closed = vim.fn.foldclosed(line)
  local at = { (closed == -1 and line or closed) - 1, 0 }
  local mark = api.nvim_buf_get_extmarks(buf, numbers, at, at, { details = true, limit = 1 })[1]
  if not mark or mark[4].invalid then return key end
  if key == ">" then return closed ~= -1 and "zo" or "" end
  return closed == -1 and vim.fn.foldlevel(line) > 0 and "zc" or ""
end

function M.attach(buf)
  local index = indices[buf]
  if index and #index.entries > 0 then
    for _, win in ipairs(vim.fn.win_findbuf(buf)) do
      api.nvim_win_call(win, function() install(index) end)
    end
  end
  for key, action in pairs({
    ["<leader>ab"] = { 0, "Start of current Codex turn" },
    ["<leader>i"] = { -1, "Previous Codex turn" },
    ["<leader>k"] = { 1, "Next Codex turn" },
  }) do
    vim.keymap.set("n", key, function() navigate(buf, action[1]) end, { buffer = buf, desc = action[2] })
  end
  for key, desc in pairs({ ["<"] = "Collapse Codex turn", [">"] = "Expand Codex turn" }) do
    vim.keymap.set("n", key, function() return fold_or_indent(buf, key) end,
      { buffer = buf, expr = true, replace_keycodes = false, desc = desc .. " at header or indent" })
  end
  api.nvim_buf_attach(buf, false, { on_lines = function(_, _, _, first)
    local active = indices[buf]
    if active and active.draft and first <= active.draft then active.dirty = true end
  end })
  api.nvim_create_autocmd("BufWinLeave", { buffer = buf, callback = function()
    local active, win = indices[buf], api.nvim_get_current_win()
    if not active or #active.entries == 0 or api.nvim_get_current_buf() ~= buf then return end
    active.pending = active.pending or {}
    active.pending[win] = sample(active)
  end })
  api.nvim_create_autocmd("BufWinEnter", { buffer = buf, callback = function()
    local active, win = indices[buf], api.nvim_get_current_win()
    if not active or #active.entries == 0 or api.nvim_get_current_buf() ~= buf then return end
    local saved = active.pending and active.pending[win]
    if saved then active.pending[win] = nil end
    if saved or vim.wo.foldtext ~= foldtext then install(active, saved) end
  end })
  api.nvim_create_autocmd("BufWipeout", { buffer = buf, callback = function() indices[buf] = nil end })
end

return M
