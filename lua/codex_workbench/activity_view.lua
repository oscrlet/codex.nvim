local M = {}
local api = vim.api
local activity = require("codex_workbench.activity")
local ui = require("codex_workbench.ui")
local scope = require("codex_workbench.scope")
local review = require("codex_workbench.review")
local namespace = api.nvim_create_namespace("CodexActivityDetails")
local side_padding = 2
local padding = string.rep(" ", side_padding)

local function visible(view)
  return ui.valid(view.win) and api.nvim_win_get_buf(view.win) == view.buf
end

local function close(view)
  if visible(view) then api.nvim_win_close(view.win, true) end
end

local function content(detail, split)
  if split then return detail.lines end
  local lines = vim.list_extend({ " " }, detail.lines)
  lines[#lines + 1] = " "
  return lines
end

local function decorate(buf, detail, split)
  api.nvim_buf_clear_namespace(buf, namespace, 0, -1)
  local offset = split and 0 or 1
  for _, style in ipairs(detail.highlights) do
    local row = style.row - 1 + offset
    api.nvim_buf_set_extmark(buf, namespace, row, style.col or 0, {
      end_col = style.group and (style.end_col or #detail.lines[style.row]) or nil,
      hl_group = style.group, line_hl_group = style.surface,
      -- Keep the action searchable and separate from identical command output.
      virt_text = style.row == detail.review_row and { { "›  ", style.group } } or nil,
      virt_text_pos = "inline",
    })
  end
end

local function write(buf, detail, split)
  vim.bo[buf].modifiable = true
  api.nvim_buf_set_lines(buf, 0, -1, false, content(detail, split))
  vim.bo[buf].modifiable = false
  vim.bo[buf].modified = false
  decorate(buf, detail, split)
end

local function turn_title(t, turn)
  for i = #(t.turns or {}), 1, -1 do
    if t.turns[i] == turn then return ("Turn %02d"):format(i) end
  end
  return "Turn"
end

local function style_window(win, split, title)
  local surface = split and "WorkbenchPanel" or "WorkbenchOverlay"
  ui.window(win, true, {
    Normal = surface, NormalNC = surface, NormalFloat = surface, EndOfBuffer = surface,
    LineNr = surface, SignColumn = surface,
  })
  local opts = vim.wo[win]
  opts.number, opts.relativenumber, opts.signcolumn, opts.foldcolumn = false, false, "no", "0"
  opts.statuscolumn = padding
  local hint = split and "gf  Source    q  Close" or "K  Split"
  local label = "   Activity"
  if api.nvim_win_get_width(win) <= #title + #label + #hint + 2 * side_padding then hint = "" end
  opts.winbar = "%#WorkbenchToolTabActive#" .. padding .. title
    .. "%<%#WorkbenchTabActive#" .. label .. "%#WorkbenchToolStrip#%=" .. hint .. padding
end

local function details(t, turn, split)
  return activity.details(t, turn, split, review.pending(t, turn))
end

-- Use row metadata, never text matching. Output itself can say "Mark reviewed".
local function action_at(view, row)
  return visible(view) and view.detail.review_row == row - (view.split and 0 or 1)
end

-- The first click in an unfocused preview is delivered to the source buffer.
-- Only observe input while a review action is visible and never map the source.
local left_click = vim.keycode("<LeftMouse>")
local reviewers = {}
local function on_mouse(key)
  if key ~= left_click then return end
  local mouse = vim.fn.getmousepos()
  local view = reviewers[mouse.winid]
  if not view or not action_at(view, mouse.line) then return end
  -- Neovim can clamp clicks in the gutter or past EOL to a buffer column.
  local label = view.detail.lines[view.detail.review_row]
  if mouse.column < 1 or mouse.column > #label then return end
  -- The first cell includes the inline review prefix.
  local cell = vim.fn.screenpos(view.win, mouse.line, mouse.column)
  if mouse.screenrow == cell.row and mouse.screencol >= cell.col and mouse.screencol <= cell.endcol then
    vim.schedule(view.confirm)
    return ""
  end
end

local function unbind_review(view)
  if not reviewers[view.win] then return end
  reviewers[view.win] = nil
  if not next(reviewers) then vim.on_key(nil, namespace) end
  if visible(view) then vim.keymap.del("n", "<CR>", { buffer = view.buf }) end
end

local function bind_review(t, view)
  if not view.detail.review_row then return unbind_review(view) end
  if reviewers[view.win] then return end
  function view.confirm()
    -- CursorMoved may dismiss the preview between the click and this callback.
    if view.session ~= scope.session() or not view.detail.review_row then return end
    if not review.pending(t, view.turn) then return end
    local ok, err = review.confirm(t, view.turn)
    if not ok then return ui.notify(err) end
    if not view.split then close(view) end
    M.refresh(t)
  end
  vim.keymap.set("n", "<CR>", function()
    if api.nvim_get_current_win() == view.win and action_at(view, api.nvim_win_get_cursor(0)[1]) then
      return view.confirm()
    end
    vim.cmd.normal({ bang = true, args = { vim.keycode("<CR>") } })
  end, { buffer = view.buf, desc = "Confirm on the Mark reviewed row" })
  if not next(reviewers) then vim.on_key(on_mouse, namespace) end
  reviewers[view.win] = view
end

function M.refresh(t)
  if not t.activity_dirty then return end
  t.activity_dirty = nil
  for _, view in pairs(t.activity_views or {}) do
    local detail = visible(view) and view.session == scope.session() and details(t, view.turn, view.split)
    if not detail then
      close(view)
    elseif not vim.deep_equal(detail, view.detail) then
      api.nvim_win_call(view.win, function()
        local saved = vim.fn.winsaveview()
        write(view.buf, detail, view.split)
        vim.fn.winrestview(saved)
      end)
      view.detail = detail
      bind_review(t, view)
    end
  end
end

function M.open(t, turn, split, origin, promote)
  local detail = turn and details(t, turn, split)
  if not detail then return false end
  origin = origin or api.nvim_get_current_win()
  if not ui.valid(origin) or api.nvim_win_get_buf(origin) ~= t.transcript then return false end

  t.activity_views = t.activity_views or {}
  local session = scope.session()
  local previous, preview
  for _, view in pairs(t.activity_views) do
    if view.origin == origin and visible(view) then
      if view.split == split then
        previous = view
      elseif split then
        preview = view
      end
    end
  end
  if previous then
    if previous.turn == turn and previous.session == session then
      if promote and not split then return M.open(t, turn, true, origin) end
      if preview then close(preview) end
      ui.focus(previous.win)
      return true
    end
    close(previous)
  end

  local title = turn_title(t, turn)
  local buf, win
  if split then
    buf = ui.scratch("codex_activity")
    vim.b[buf].workspace_layout_transient = true
    vim.bo[buf].bufhidden = "wipe"
    write(buf, detail, true)
    local height = math.max(1, math.floor(api.nvim_win_get_height(origin) * 0.45))
    local ok, result = pcall(api.nvim_open_win, buf, true, { win = origin, split = "below", height = height })
    if not ok then
      api.nvim_buf_delete(buf, { force = true })
      ui.notify(result)
      return true
    end
    win = result
    if preview then close(preview) end
  else
    local width = 54
    for _, line in ipairs(detail.lines) do width = math.max(width, vim.fn.strdisplaywidth(line) + 2 * side_padding) end
    width = math.max(1, math.min(80, api.nvim_win_get_width(origin) - 2, width))
    -- Leave the cursor and its following inline activity row visible.
    local row = vim.fn.winline()
    local above, below = row - 1, api.nvim_win_get_height(origin) - row - 1
    local room = math.max(above, below)
    if room < 3 then
      ui.notify("Not enough room to preview activity. Use :CodexActivity! for a split.")
      return true
    end
    buf, win = vim.lsp.util.open_floating_preview(content(detail, false), nil, {
      border = "none", anchor_bias = above >= below and "above" or "below",
      offset_y = above >= below and 0 or 1,
      width = width, wrap_at = math.max(1, width - side_padding),
      max_height = math.min(16, room),
    })
    decorate(buf, detail, false)
  end

  style_window(win, split, title)
  vim.w[win].workbench_canvas_win = origin
  local view = { buf = buf, win = win, turn = turn, split = split, origin = origin, detail = detail, session = session }
  t.activity_views[win] = view
  bind_review(t, view)
  api.nvim_create_autocmd("BufWinLeave", {
    buffer = buf, once = true, callback = function()
      unbind_review(view)
      t.activity_views[win] = nil
    end,
  })
  for _, key in ipairs({ "q", "<Esc>" }) do
    vim.keymap.set("n", key, function() close(view) end, { buffer = buf, desc = "Close turn details" })
  end
  local function open_reference()
    local row = api.nvim_win_get_cursor(win)[1] - (split and 0 or 1)
    local ref = view.detail.references[row]
    if not ref then return ui.notify("This activity has no source location") end
    local path = ref.path
    if not path:match("^/") and not path:match("^%a:[/\\]") then path = vim.fs.joinpath(ref.cwd or t.root, path) end
    if not split then close(view) end
    ui.open_file(path, ref.row, nil, t)
  end
  vim.keymap.set("n", "gf", open_reference, { buffer = buf, desc = "Open source for this activity" })
  api.nvim_buf_create_user_command(buf, "CodexOpenReference", open_reference, { desc = "Open source for this activity" })
  if not split then
    local function expand()
      if not M.open(t, turn, true, origin) then ui.notify("The original chat window has closed or changed") end
    end
    vim.keymap.set("n", "K", expand, { buffer = buf, desc = "Open turn details in a split below" })
    api.nvim_buf_create_user_command(buf, "CodexActivity", function(args)
      if args.bang then expand() end
    end, { bang = true, desc = "Use ! to open output in a split below" })
  end
  return true
end

return M
