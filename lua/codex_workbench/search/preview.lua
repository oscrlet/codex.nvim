local M = {}
local api = vim.api
local match = require("codex_workbench.search.match")
local history = require("codex_workbench.search.history")
local chat = require("codex_workbench.chat")
local ns = api.nvim_create_namespace("CodexTurnSearch")

local function paint(ctx, row, lines)
  if not row.alive() or not api.nvim_buf_is_valid(ctx.buf) then return end
  local out = { row.owner, row.root, "" }
  if row.locked then out[1] = "In use · Read only · " .. out[1] end
  if row.archived then out[1] = "Archived · Read only · " .. out[1] end
  vim.list_extend(out, lines)
  ctx.preview:set_lines(out)
  api.nvim_buf_clear_namespace(ctx.buf, ns, 0, -1)
  local function mark(i, first, last, group)
    api.nvim_buf_set_extmark(ctx.buf, ns, i - 1, first, { end_col = last, hl_group = group })
  end
  mark(1, 0, #out[1], "WorkbenchTextSecondary")
  mark(2, 0, #out[2], "WorkbenchTextMuted")
  for i = 4, #out do
    local line = out[i]
    if line == "You" or line == "Codex" then mark(i, 0, #line, "WorkbenchAccentFocus") end
    if row.query.re then
      local start, finish = row.query.re:match_str(line)
      if start then mark(i, start, finish, "Search") end
    end
  end
  for _, win in ipairs(vim.fn.win_findbuf(ctx.buf)) do
    api.nvim_win_set_cursor(win, { 1, 0 })
    vim.wo[win].wrap, vim.wo[win].number, vim.wo[win].relativenumber = true, false, false
  end
end

local function excerpt(lines, user, batch)
  if #lines > 0 then lines[#lines + 1] = "" end
  lines[#lines + 1] = user and "You" or "Codex"
  for _, line in ipairs(batch) do lines[#lines + 1] = line end
end

function M.render(ctx)
  local row = ctx.item
  if not row or not row.alive or not row.alive() then return end
  local ticket = row.select_preview()
  if row.disabled and not row.turn_id then
    api.nvim_buf_clear_namespace(ctx.buf, ns, 0, -1)
    return ctx.preview:set_lines({ row.text })
  end
  local lines = {}
  if row.local_buf then
    local t = chat.current(row.local_buf)
    local turn, hit
    if t and t.id == row.thread_id then turn, hit = match.locate(t, row) end
    if not turn then return paint(ctx, row, { "Turn changed. Search again." }) end
    if hit and not hit.user and turn.user then excerpt(lines, true, { turn.title }) end
    for _, part in ipairs(turn.parts) do
      if not hit or hit.row >= part.first and hit.row < part.last then
        local first = hit and math.max(part.first, hit.row - 3) or part.first
        excerpt(lines, part.user, api.nvim_buf_get_lines(row.local_buf, first,
          math.min(part.last, first + 60), false))
        if hit or #lines >= 64 then break end
      end
    end
  elseif row.cursor then
    paint(ctx, row, { row.hit.text })
    ticket.cancel = history.preview(row.host, row, function(text, user, title)
      if ticket.stale or not row.alive() then return end
      if not text then return paint(ctx, row, { "Match unavailable. Search again." }) end
      local batch = vim.split(text, "\n", { plain = true })
      for i, line in ipairs(batch) do
        if row.query.re:match_str(line) then
          local result = {}
          if not user and title then excerpt(result, true, { title }) end
          excerpt(result, user, vim.list_slice(batch, math.max(1, i - 3), math.min(#batch, i + 35)))
          return paint(ctx, row, result)
        end
      end
    end)
    return
  else
    lines = { row.title or "", "", row.hit and row.hit.text or row.answer or "" }
  end
  paint(ctx, row, lines)
end

return M
