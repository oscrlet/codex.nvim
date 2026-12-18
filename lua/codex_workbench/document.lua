local M = {}
local api, uv = vim.api, vim.uv
local activity = require("codex_workbench.activity")
local timeline = require("codex_workbench.timeline")
local positions = api.nvim_create_namespace("CodexDocumentItems")
local labels = api.nvim_create_namespace("CodexDocumentLabels")
local guards = api.nvim_create_namespace("CodexFenceGuards")
-- Role keys are persisted in history, pending edits and snapshots. Keep
-- those keys stable and only use the English title for presentation.
local roles = {
  ["你"] = { id = "user", title = "You", icon = "󰋽", highlight = "CodexRoleUser" },
  Codex = { id = "assistant", title = "Codex", icon = "󰌶", highlight = "CodexRoleAssistant" },
  ["草稿"] = { id = "draft", title = "Draft", icon = "󰅾", highlight = "CodexRoleDraft" },
  ["错误"] = { id = "error", title = "Error", icon = "󱐌", highlight = "CodexRoleError" },
  ["计划"] = { id = "plan", title = "Plan", icon = "󰗡", highlight = "CodexRolePlan" },
}

function M.role_title(key)
  return roles[key].title
end

local function layout(marker, opts)
  local result = opts or {}
  result.markers, result.roles = {}, {}
  for key, role in pairs(roles) do
    local line = marker(key, role)
    result.markers[key], result.roles[line] = line, key
  end
  return result
end

local function heading(title, role)
  return "## " .. title .. " <!-- codex:" .. role.id .. " -->"
end

local function callout(role)
  return "[!CODEX-" .. role.id:upper() .. "]"
end

M.callouts = {}
for _, role in pairs(roles) do
  M.callouts["codex_" .. role.id] = {
    raw = callout(role), rendered = role.icon .. " " .. role.title, highlight = role.highlight,
  }
end

local layouts = {
  markdown = layout(function(_, role) return heading(role.title, role) end),
  ["markdown-callouts"] = layout(function(_, role) return "> " .. callout(role) .. " " .. role.title end, { fences = true }),
  ["markdown-tags"] = layout(function(_, role) return "#codex/" .. role.id end, { fences = true, tags = true }),
  legacy = layout(function(key) return "── " .. key .. " ──" end, { legacy = true }),
}

-- Read the previous syntax only for old snapshots. A literal marker in
-- either language must round-trip as message text in the other syntax.
local previous_layouts = {
  markdown = layout(heading),
  ["markdown-callouts"] = layout(function(key, role) return "> " .. callout(role) .. " " .. key end, { fences = true }),
}

function M.format(buf)
  return vim.b[buf].codex_document_format or "markdown"
end

local function layout_for(buf)
  return layouts[M.format(buf)]
end

local function advance_fence(fence, line)
  local indent, run, trailing = line:match("^( *)(`+)(.*)$")
  if not run then indent, run, trailing = line:match("^( *)(~+)(.*)$") end
  if not run or #indent > 3 or #run < 3 then return fence end
  if fence then
    if run:sub(1, 1) == fence:sub(1, 1) and #run >= #fence and trailing:match("^%s*$") then return nil end
    return fence
  end
  if run:sub(1, 1) == "`" and trailing:find("`", 1, true) then return end
  return run
end

local function role_rows(lines, layout, trusted)
  local found, fence = {}, nil
  for index, line in ipairs(lines) do
    local role = layout.roles[line]
    if role and (not layout.fences or not fence or trusted[index - 1]) then
      found[index] = role
      fence = nil
    elseif layout.fences then
      fence = advance_fence(fence, line)
    end
  end
  return found
end

local function escape(line, layout, fence)
  if layout.fences and fence then return line end
  return layout.roles[(line:gsub("^\\+", ""))] and ("\\" .. line) or line
end

local function unescape(line, layout, fence)
  if layout.fences and fence then return line end
  if line:sub(1, 1) == "\\" and layout.roles[(line:gsub("^\\+", ""))] then return line:sub(2) end
  return line
end

local function body(text, layout)
  local lines, fence = vim.split(text, "\n", { plain = true }), nil
  for index, line in ipairs(lines) do
    lines[index] = escape(line, layout, fence)
    if layout.fences then fence = advance_fence(fence, line) end
  end
  return lines
end

local function spaced_body(text, layout)
  return vim.list_extend({ "" }, body(text, layout))
end

local function missing_draft(layout)
  return "Missing final draft marker · " .. layout.markers["草稿"]
end

local function parse_from(buf, start)
  local layout = layout_for(buf)
  local sections, by_row, current = {}, {}, nil
  local lines = api.nvim_buf_get_lines(buf, start, -1, false)
  local trusted = {}
  if layout.fences then
    -- Existing delimiters still bound a message while its last fence streams.
    for _, mark in ipairs(api.nvim_buf_get_extmarks(buf, positions, { start, 0 }, -1, { details = true })) do
      if not mark[4].invalid then trusted[mark[2] - start] = true end
    end
  end
  local markers = role_rows(lines, layout, trusted)
  for index, line in ipairs(lines) do
    local role = markers[index]
    if role then
      if current and current.role == "草稿" then return nil, "Use exactly one draft marker at the end" end
      if current then current.finish = index - 1 end
      current = { role = role, row = index - 1 }
      sections[#sections + 1] = current
    elseif not current and line:match("%S") then
      return nil, "Line " .. index .. " is missing a role marker"
    end
  end
  if not current or current.role ~= "草稿" then return nil, missing_draft(layout) end
  current.finish = #lines
  local history = {}
  for _, section in ipairs(sections) do
    local first, last = section.row + 1, section.finish
    -- The first and last empty rows separate Markdown blocks. Keep additional
    -- whitespace in the message, including blank lines around fenced code.
    if first < last and lines[first + 1] == "" then first = first + 1 end
    if section.role ~= "草稿" and first < last and lines[last] == "" then last = last - 1 end
    section.row, section.finish = section.row + start, section.finish + start
    by_row[section.row] = section
    section.body_start, section.body_end = first + start, last + start
    section.lines = {}
    local fence
    for index = first + 1, last do
      if index == last then section.last_fence = fence end
      local line = unescape(lines[index], layout, fence)
      section.lines[#section.lines + 1] = line
      if layout.fences then fence = advance_fence(fence, line) end
    end
    section.open_fence = fence
    section.text = table.concat(section.lines, "\n")
    if section.role == "你" or section.role == "Codex" then history[#history + 1] = section end
  end
  return { by_row = by_row, sections = sections, history = history, draft = current }
end

function M.parse(buf)
  return parse_from(buf, 0)
end

function M.set_draft(buf, parsed, text)
  api.nvim_buf_set_lines(buf, parsed.draft.row + 1, -1, false, spaced_body(text, layout_for(buf)))
end

local function anchor(buf, at, role)
  return api.nvim_buf_set_extmark(buf, positions, at, 0, {
    end_row = at, end_col = #layout_for(buf).markers[role], right_gravity = true, invalidate = true,
  })
end

function M.focus_draft(t, win)
  local buf = t.transcript
  local layout = layout_for(buf)
  local parsed, err = M.parse(buf)
  if not parsed then
    if err ~= missing_draft(layout) then return nil, err end
    local count = api.nvim_buf_line_count(buf)
    local start = count == 1 and api.nvim_buf_get_lines(buf, 0, 1, false)[1] == "" and 0 or count
    local marker = layout.markers["草稿"]
    local lines = start > 0 and { "", marker, "", "" } or { marker, "", "" }
    api.nvim_buf_set_lines(buf, start, -1, false, lines)
    t.document.draft_mark = anchor(buf, start > 0 and start + 1 or start, "草稿")
    parsed, err = M.parse(buf)
    if not parsed then return nil, err end
  end
  if parsed.draft.body_start == api.nvim_buf_line_count(buf) then M.set_draft(buf, parsed, "") end
  local row = api.nvim_buf_line_count(buf)
  api.nvim_win_set_cursor(win, { row, #api.nvim_buf_get_lines(buf, row - 1, row, false)[1] })
  vim.cmd.startinsert({ bang = true })
  return true
end

local function storage(t)
  local key = t.id and ("thread:" .. t.id) or t.draft_key
  return vim.fn.stdpath("state") .. "/codex-workbench/documents/" .. vim.fn.sha256(t.root .. "\0" .. key) .. ".json"
end

local function read(path)
  local ok, lines = pcall(vim.fn.readfile, path)
  if ok then return table.concat(lines, "\n") end
end

local function row(buf, mark)
  local found = mark and api.nvim_buf_get_extmark_by_id(buf, positions, mark, { details = true })
  if found and found[1] and not found[3].invalid then return found[1] end
end

-- Completion asks on every keystroke. The anchor moves with earlier edits.
-- Only writes and history operations need a validated parse of every section.
function M.draft_row(buf, t)
  local at = t and t.document and row(buf, t.document.draft_mark)
  if at then
    local header = api.nvim_buf_get_lines(buf, at, at + 2, false)
    if header[1] == layout_for(buf).markers["草稿"] then
      return at + (header[2] == "" and 3 or 2)
    end
  end
  local parsed = M.parse(buf)
  return parsed and parsed.draft.body_start + 1 or nil
end

-- Documents only needs a marker. Never parse the history to populate a list.
function M.has_draft(t)
  if t.contexts and #t.contexts > 0 then return true end
  local buf = t.transcript
  if not buf or not t.document or not api.nvim_buf_is_loaded(buf) then return false end
  local at = row(buf, t.document.draft_mark)
  if not at then return vim.bo[buf].modified end
  for _, line in ipairs(api.nvim_buf_get_lines(buf, at + 1, -1, false)) do
    if line:find("%S") then return true end
  end
  return false
end

local function migrate(data, source, target)
  local trusted = {}
  for _, item in pairs(data.seen or {}) do if item.row then trusted[item.row] = true end end
  if data.draft_row then trusted[data.draft_row] = true end
  local markers = role_rows(data.lines, source, trusted)
  local lines, rows, in_section, fence = {}, {}, false, nil
  for index, line in ipairs(data.lines) do
    local role = markers[index]
    if role and source.legacy and in_section then lines[#lines + 1] = "" end
    rows[index] = #lines + 1
    if role then
      lines[#lines + 1] = target.markers[role]
      if source.legacy then lines[#lines + 1] = "" end
      if role == "草稿" then data.draft_row = rows[index] - 1 end
      in_section = true
      fence = nil
    else
      local content = unescape(line, source, fence)
      lines[#lines + 1] = escape(content, target, fence)
      fence = advance_fence(fence, content)
    end
  end
  for _, item in pairs(data.seen or {}) do
    local mapped = item.row and rows[item.row + 1]
    item.row = mapped and mapped - 1 or nil
  end
  data.lines = lines
  if source.legacy then data.legacy_rows = rows end
end

function M.load(t, buf)
  local layout = layout_for(buf)
  local path = storage(t)
  local saved = read(path)
  t.storage_error = nil
  api.nvim_buf_clear_namespace(buf, positions, 0, -1)
  local ok, data
  if saved then ok, data = pcall(vim.json.decode, saved) end
  if saved and (not ok or type(data) ~= "table" or not vim.islist(data.lines)
      or (data.format and not layouts[data.format])) then
    t.storage_error = "Could not read local Codex document · " .. path
  end
  local view = { seen = {}, path = path, written = saved, format = M.format(buf) }
  t.document = view
  -- Only the renderer can reuse the last known prefix. Edits to a marker
  -- or to history (including undo) and reloads revoke that permission.
  local function invalidate() view.stream = nil end
  api.nvim_buf_attach(buf, false, {
    on_lines = function(_, _, _, first)
      if t.document ~= view then return true end
      local stream = view.stream
      if not stream then return end
      if first <= stream.parsed.draft.row then invalidate() else stream.draft_dirty = true end
    end,
    on_reload = invalidate,
    on_detach = invalidate,
  })
  if t.storage_error or not ok then
    api.nvim_buf_set_lines(buf, 0, -1, false, { layout.markers["草稿"], "", "" })
    view.draft_mark = anchor(buf, 0, "草稿")
    return
  end
  if type(data.local_name) == "string" then
    t.local_name = data.local_name
    if not t.id then t.meta.name = data.local_name end
  end
  local source = (not data.marker_version and previous_layouts[data.format]) or layouts[data.format or "legacy"]
  if source ~= layout then migrate(data, source, layout) end
  view.legacy_rows = data.legacy_rows
  t.contexts, t.injected = data.contexts or {}, data.injected or {}
  if not t.applying_context then t.context_transaction = data.context_transaction end
  if not t.id then t.model, t.effort = data.model, data.effort end
  api.nvim_buf_set_lines(buf, 0, -1, false, data.lines)
  for id, saved in pairs(data.seen or {}) do
    local mark
    if saved.row and layout.markers[saved.role] == data.lines[saved.row + 1] then mark = anchor(buf, saved.row, saved.role) end
    view.seen[id] = { text = saved.text, role = saved.role, mark = mark }
  end
  if data.draft_row and data.lines[data.draft_row + 1] == layout.markers["草稿"] then
    view.draft_mark = anchor(buf, data.draft_row, "草稿")
  end
end

function M.restore_view(t, saved, format)
  local rows = t.document and t.document.legacy_rows
  if not saved or format or not rows then return saved end
  local view = vim.tbl_extend("force", {}, saved)
  view.lnum = rows[view.lnum] or view.lnum
  view.topline = rows[view.topline] or view.topline
  return view
end

function M.capture(t)
  local buf, view = t.transcript, t.document
  local seen = {}
  for id, item in pairs(view.seen) do seen[id] = { role = item.role, text = item.text, row = row(buf, item.mark) } end
  return { lines = api.nvim_buf_get_lines(buf, 0, -1, false), seen = seen, draft_row = row(buf, view.draft_mark) }
end

function M.save(t, backup, snapshot)
  local view = t.document
  if t.storage_error then return nil, t.storage_error end
  local path = storage(t)
  if not backup and read(path) ~= (view.path == path and view.written or nil) then
    return nil, "Another instance changed this document's local snapshot · " .. path
  end
  local data = vim.tbl_extend("force", snapshot or M.capture(t), {
    format = view.format, marker_version = 2, legacy_rows = view.legacy_rows, local_name = t.local_name,
    contexts = t.contexts, injected = t.injected, context_transaction = t.context_transaction,
    model = not t.id and t.model or nil, effort = not t.id and t.effort or nil,
  })
  local suffix = (".%d.%s"):format(uv.os_getpid(), tostring(uv.hrtime()))
  if backup then
    path = path .. ".before-apply" .. suffix
    data.original_history, data.original_turns = M.items(t), t.turns
  end
  local tmp = path .. suffix .. ".tmp"
  local encoded
  local ok, err = pcall(function()
    vim.fn.mkdir(vim.fs.dirname(path), "p", 448)
    encoded = vim.json.encode(data)
    assert(vim.fn.writefile({ encoded }, tmp, "bs") == 0)
    assert(uv.fs_chmod(tmp, 384))
    assert(uv.fs_rename(tmp, path))
  end)
  if not ok then
    uv.fs_unlink(tmp)
    return nil, "Could not save local Codex document · " .. tostring(err)
  end
  if not backup then
    if view.path ~= path and view.written then
      if read(view.path) == view.written then uv.fs_unlink(view.path) end
    end
    view.path, view.written = path, encoded
  end
  return path
end

function M.items(t)
  local result, after, messages = {}, {}, {}
  for _, block in ipairs(t.injected or {}) do
    local key = block.after or ""
    after[key] = after[key] or {}
    for _, item in ipairs(block.items) do
      after[key][#after[key] + 1] = { id = item.id, role = item.role, text = item.text, injected = true, after = block.after }
    end
  end
  vim.list_extend(result, after[""] or {})
  for _, item in ipairs(t.messages) do
    local key = item.turn_id or ""
    messages[key] = messages[key] or {}
    messages[key][#messages[key] + 1] = item
  end
  for _, id in ipairs(t.turns or {}) do
    vim.list_extend(result, messages[id] or {})
    vim.list_extend(result, after[id] or {})
  end
  vim.list_extend(result, messages[""] or {})
  return result
end

local role_highlights = {
  ["你"] = "WorkbenchAccentContext", Codex = "WorkbenchAccentFocus", ["草稿"] = "WorkbenchPrompt",
  ["错误"] = "WorkbenchStateDanger", ["计划"] = "WorkbenchTextMuted",
}

function M.editing_role(buf)
  if api.nvim_get_current_buf() ~= buf or api.nvim_get_mode().mode:sub(1, 1) ~= "i" then return end
  if layout_for(buf).roles[api.nvim_get_current_line()] then return api.nvim_win_get_cursor(0)[1] - 1 end
end

local function message_section(t, buf, parsed, item)
  local saved = t.document.seen[item.id]
  local at = saved and row(buf, saved.mark)
  local section = at and parsed.by_row[at]
  if section and section.role == item.role then return section end
end

function M.activity_at(t, buf, cursor)
  local at = row(buf, t.document.draft_mark)
  local parsed
  if not at or cursor < at or api.nvim_buf_get_lines(buf, at, at + 1, false)[1] ~= layout_for(buf).markers["草稿"] then
    parsed = M.parse(buf)
    if not parsed then return end
    at = parsed.draft.row
  end
  if cursor >= at then
    if t.turn_id then return t.turn_id end
    local tail = t.document.activity_tail_turn
    local latest = require("codex_workbench.review").latest(t)
    if not latest or latest == tail then return tail end
    -- Preserve K on a new failure or interruption when the older result
    -- still has a message of its own. A reverted result has no such anchor.
    local entry = t.activity and t.activity[tail]
    if entry and (entry.status == "interrupted" or entry.status == "failed") then
      for _, item in ipairs(t.messages) do
        if item.turn_id == latest then return tail end
      end
    end
    return latest
  end
  for _, item in ipairs(t.messages) do
    local section = message_section(t, buf, parsed, item)
    if section and section.row <= cursor and cursor < section.finish then
      return item.turn_id
    end
  end
end

local function show(buf, at, text, highlight, above, mark)
  return api.nvim_buf_set_extmark(buf, labels, at, 0, {
    id = mark, virt_lines = { { { "  " .. text, highlight } } }, virt_lines_above = above,
  })
end

-- Refresh inline time without parsing or redrawing history on idle ticks.
function M.tick(t)
  local view, buf = t.document, t.transcript
  if not view or not view.activity_tail or not t.turn_id or t.turn_id ~= view.activity_tail_turn then return end
  if not buf or not api.nvim_buf_is_loaded(buf) or vim.fn.bufwinid(buf) == -1 then return end
  local text, hl = activity.label(t, t.turn_id)
  if text then show(buf, api.nvim_buf_line_count(buf) - 1, text, hl, false, view.activity_tail) end
end

local function activity_lines(t, buf, parsed)
  local ends, anchors = {}, {}
  for _, item in ipairs(t.messages) do
    local id = item.turn_id
    if t.activity and t.activity[id] then
      local section = message_section(t, buf, parsed, item)
      if section then
        ends[id] = math.max(ends[id] or 0, section.finish)
        if id == t.turn_id then anchors[item.id] = section.finish end
      end
    end
  end

  local active, tail, tail_hl, tail_turn = t.turn_id
  local entry = t.activity and t.activity[active]
  if entry and entry.status == "inProgress" and not entry.disconnected then
    for at, lines in pairs(timeline.rows(entry, anchors, ends[active] or parsed.draft.row)) do
      lines[#lines + 1] = { { "" } }
      api.nvim_buf_set_extmark(buf, labels, at, 0, { virt_lines = lines, virt_lines_above = true })
    end
  end
  if not active then
    if t.submission and t.submission.state == "unknown" then
      tail, tail_hl = "Submission unconfirmed", "WorkbenchStateAttention"
    elseif t.submitting or t.sending then
      tail, tail_hl = "Sending", "Comment"
    end
  end

  local turns = t.turns or {}
  for index = #turns, 1, -1 do
    local id = turns[index]
    local at = ends[id]
    local text, highlight = activity.label(t, id)
    if text and (at or id == active) then
      if not tail and (not active or id == active) then
        tail, tail_hl, tail_turn = text, highlight, id
      elseif at then
        show(buf, at - 1, text, highlight, false)
      end
    end
  end
  if tail then
    return show(buf, parsed.draft.finish - 1, tail, tail_hl, false), tail_turn
  end
end

function M.reveal_activity_tail(t, buf)
  if not t.document.activity_tail or api.nvim_get_current_buf() ~= buf then return end
  if api.nvim_win_get_cursor(0)[1] ~= api.nvim_buf_line_count(buf) then return end
  local height = api.nvim_win_get_height(0)
  if height < 2 then return end
  local view = vim.fn.winsaveview()
  local text_height = api.nvim_win_text_height(0, { start_row = view.topline - 1, start_vcol = view.skipcol })
  if text_height.all == height + 1 then
    -- Neovim's EOF scrolling accounts for the last editable line only.
    -- :normal clamps an insert-mode EOL cursor to the last character.
    -- Preserve the byte offset when streaming in a short split.
    local inserting = api.nvim_get_mode().mode:sub(1, 1) == "i"
    vim.cmd.normal({ bang = true, args = { "\005" } })
    if inserting then api.nvim_win_set_cursor(0, { view.lnum, view.col }) end
  end
end

-- An unfinished code block consumes the next delimiter through EOF. Keep
-- the trusted role visible without appending a synthetic fence to the text.
local function guard_roles(buf, parsed, layout)
  local guarded = false
  for index, section in ipairs(parsed.sections) do
    local following = section.open_fence and parsed.sections[index + 1]
    if following then
      if not guarded then api.nvim_buf_clear_namespace(buf, guards, 0, -1) end
      guarded = true
      local role = roles[following.role]
      api.nvim_buf_set_extmark(buf, guards, following.row, 0, {
        virt_text = { { "│ " .. role.icon .. " " .. role.title, role.highlight },
          { string.rep(" ", #layout.markers[following.role]), "Normal" } },
        virt_text_win_col = 0, priority = 200, virt_text_hide = true,
      })
    end
  end
  if guarded then
    vim.b[buf].codex_fence_guard = "open"
  elseif vim.b[buf].codex_fence_guard == "open" then
    vim.b[buf].codex_fence_guard = "closing"
  end
end

-- Releasing on the closing token itself would expose one frame of raw syntax.
function M.preview_ready(buf)
  api.nvim_buf_clear_namespace(buf, guards, 0, -1)
  vim.b[buf].codex_fence_guard = nil
end

-- The renderer receives only the transcript contract. Region selection is
-- a host preference and may change while a long conversation is open.
function M.markdown_stream(regions_enabled)
  return {
    callouts = M.callouts,
    matches = function(buf) return M.format(buf) == "markdown-callouts" end,
    anchors = function()
      if not regions_enabled or regions_enabled() then return positions end
    end,
    rendered = function(buf)
      if vim.b[buf].codex_fence_guard == "closing" then M.preview_ready(buf) end
    end,
  }
end

local function labels_for(t, buf, parsed, title, inline_activity)
  api.nvim_buf_clear_namespace(buf, labels, 0, -1)
  t.document.activity_tail, t.document.activity_tail_turn = nil, nil
  local metadata = {}
  for _, text in ipairs(title) do
    for _, line in ipairs(vim.split(text, "\n", { plain = true })) do
      metadata[#metadata + 1] = { { line, "WorkbenchTextMuted" } }
    end
  end
  api.nvim_buf_set_extmark(buf, labels, 0, 0, { virt_lines = metadata, virt_lines_above = true })
  if not parsed then
    M.preview_ready(buf)
    return
  end
  if inline_activity then
    t.document.activity_tail, t.document.activity_tail_turn = activity_lines(t, buf, parsed)
  end
  local layout = layout_for(buf)
  if layout == layouts["markdown-callouts"] then guard_roles(buf, parsed, layout) end
  if layout.tags then
    for _, section in ipairs(parsed.sections) do
      if section.row ~= t.editing_role then
        local label = " #" .. M.role_title(section.role) .. " "
        local surface = section.role == "草稿" and "WorkbenchFocus" or "MdPreviewInline"
        local spaces = string.rep(" ", math.max(0, #layout.markers[section.role] - vim.fn.strdisplaywidth(label)))
        -- Overlay the source row so preview styling follows the buffer without
        -- changing its Markdown text or relying on conceal options.
        api.nvim_buf_set_extmark(buf, labels, section.row, 0, {
          virt_text = { { label, { surface, role_highlights[section.role] } }, { spaces, "Normal" } },
          virt_text_pos = "overlay", virt_text_hide = true, priority = 150,
        })
      end
    end
  end
  if #t.contexts > 0 then
    api.nvim_buf_set_extmark(buf, labels, parsed.draft.row, 0, {
      virt_text = { { "  Attachments · " .. #t.contexts .. "  :CodexAttachments", "WorkbenchAccentContext" } },
    })
  end
end

-- Do not replace an entire message for each delta. A line replacement
-- relocates Markdown decorations (and user marks) to the end of the range.
-- Compare encoded rows so escaping and an unfinished fence remain correct.
local function update_body(buf, section, lines)
  local first, last = section.body_start, section.body_end
  local before = api.nvim_buf_get_lines(buf, first, last, false)
  local prefix = 0
  while prefix < #before and before[prefix + 1] == lines[prefix + 1] do prefix = prefix + 1 end
  if prefix == #before and prefix == #lines then return end
  local old, new = #before, #lines
  while old > prefix and new > prefix and before[old] == lines[new] do
    old, new = old - 1, new - 1
  end
  local changed = vim.list_slice(lines, prefix + 1, new)
  if old == prefix + 1 and changed[1] and vim.startswith(changed[1], before[old]) then
    local col = #before[old]
    changed[1] = changed[1]:sub(col + 1)
    api.nvim_buf_set_text(buf, first + prefix, col, first + prefix, col, changed)
  else
    api.nvim_buf_set_lines(buf, first + prefix, first + old, false, changed)
  end
end

-- A live reply has one mutable message followed by the user's draft.
-- The prefix can include local edits. Compare incoming message identity
-- and version against the last reconciliation, never against local prose.
local function remember_stream(t, buf, parsed, items, title, inline)
  local n = #items
  local last = items[n]
  if not parsed or not last or not t.turn_id or last.turn_id ~= t.turn_id
      or last.role ~= "Codex" or #parsed.sections ~= n + 1
      or layout_for(buf).tags or #(t.injected or {}) > 0 then return end
  local view = t.document
  local stream = { parsed = parsed, title = title, inline = inline, contexts = #t.contexts,
    turns = vim.list_extend({}, t.turns), turn = t.turn_id, order = {} }
  for i, item in ipairs(items) do
    local saved, section = view.seen[item.id], parsed.sections[i]
    if item ~= t.messages[i] or section.role ~= item.role or not saved
        or row(buf, saved.mark) ~= section.row then return end
    stream.order[i] = { id = item.id, turn = item.turn_id, seen = saved }
  end
  view.stream = stream
end

-- A partial last line can turn into a delimiter, stop being one, or
-- complete a fence. Re-encode that line and new text with its entry state.
local function append_delta(buf, layout, parsed, delta)
  local draft = parsed.draft
  local current = parsed.sections[#parsed.sections - 1]
  local n = #current.lines
  if n == 0 or current.body_end ~= draft.row - 1 or current.body_start ~= current.row + 2 then return end
  local lines = vim.split(current.lines[n] .. delta, "\n", { plain = true })
  local encoded, fence = {}, current.last_fence
  for i, line in ipairs(lines) do
    current.lines[n + i - 1] = line
    encoded[i] = escape(line, layout, fence)
    if i == #lines then current.last_fence = fence end
    if layout.fences then fence = advance_fence(fence, line) end
  end
  local modified = vim.bo[buf].modified
  update_body(buf, { body_start = current.body_end - 1, body_end = current.body_end }, encoded)
  if not modified then vim.bo[buf].modified = false end
  current.text = current.text .. delta
  local shifted = #lines - 1
  if shifted > 0 then
    current.body_end, current.finish = current.body_end + shifted, current.finish + shifted
    parsed.by_row[draft.row] = nil
    draft.row, draft.finish = draft.row + shifted, draft.finish + shifted
    draft.body_start, draft.body_end = draft.body_start + shifted, draft.body_end + shifted
    parsed.by_row[draft.row] = draft
  end
  local changed = current.open_fence ~= fence
  current.open_fence = fence
  if changed and layout == layouts["markdown-callouts"] then guard_roles(buf, parsed, layout) end
  return true
end

local function render_stream(t, buf, title, inline, activity_dirty)
  local view = t.document
  local stream = view.stream
  local items, n = t.messages, #t.messages
  if not stream or stream.turn ~= t.turn_id or #stream.order ~= n or stream.inline ~= inline
      or t.context_transaction or not vim.bo[buf].modifiable or #(t.injected or {}) > 0
      or not t.turns or #t.turns ~= #stream.turns or M.format(buf) ~= view.format then return end
  for i, id in ipairs(t.turns) do
    if stream.turns[i] ~= id then return end
  end
  for i, item in ipairs(items) do
    local prior = stream.order[i]
    if prior.id ~= item.id or prior.turn ~= item.turn_id or prior.seen.role ~= item.role
        or (i < n and prior.seen.text ~= item.text) then return end
  end
  local parsed = stream.parsed
  if stream.draft_dirty then
    local tail = parse_from(buf, parsed.draft.row)
    if not tail or #tail.sections ~= 1 then return end
    parsed.draft, parsed.sections[n + 1], parsed.by_row[tail.draft.row] = tail.draft, tail.draft, tail.draft
    stream.draft_dirty = nil
  end
  local item = items[n]
  local saved = view.seen[item.id]
  if saved.text ~= item.text then
    if not vim.startswith(item.text, saved.text) then return end
    if not append_delta(buf, layout_for(buf), parsed, item.text:sub(#saved.text + 1)) then return end
    saved.text = item.text
  end
  view.stream = stream
  if activity_dirty or not vim.deep_equal(stream.title, title) or stream.contexts ~= #t.contexts then
    labels_for(t, buf, parsed, title, inline)
    stream.title, stream.contexts = title, #t.contexts
  elseif inline then
    M.tick(t)
  end
  return parsed
end

function M.render(t, buf, title, inline_activity, activity_dirty)
  local stream = render_stream(t, buf, title, inline_activity, activity_dirty or t.activity_dirty)
  if stream then return stream, t.messages, true end
  t.document.stream = nil
  local parsed = M.parse(buf)
  local layout = layout_for(buf)
  if not parsed or t.context_transaction or not vim.bo[buf].modifiable then
    labels_for(t, buf, parsed, title, inline_activity)
    return parsed
  end
  local tick = api.nvim_buf_get_changedtick(buf)
  if row(buf, t.document.draft_mark) ~= parsed.draft.row then
    if t.document.draft_mark then api.nvim_buf_del_extmark(buf, positions, t.document.draft_mark) end
    t.document.draft_mark = anchor(buf, parsed.draft.row, "草稿")
  end
  local modified = vim.bo[buf].modified
  local seen = t.document.seen
  local items = M.items(t)
  -- Walk backwards so contiguous new items can be inserted at a stable boundary.
  local next_row = parsed.draft.row
  for index = #items, 1, -1 do
    local item = items[index]
    local saved = seen[item.id]
    local at = saved and row(buf, saved.mark)
    local current = at and parsed.by_row[at]
    if not saved then
      local block = vim.list_extend({ layout.markers[item.role] }, spaced_body(item.text, layout))
      block[#block + 1] = ""
      api.nvim_buf_set_lines(buf, next_row, next_row, false, block)
      seen[item.id] = { text = item.text, role = item.role, mark = anchor(buf, next_row, item.role) }
    elseif current and current.role == item.role and saved.text ~= item.text then
      local text
      if current.text == saved.text then
        text = item.text
      elseif vim.startswith(item.text, saved.text) then
        text = current.text .. item.text:sub(#saved.text + 1)
      end
      if text then update_body(buf, current, body(text, layout)) end
      saved.text = item.text
    end
    if at then next_row = at end
  end
  if not modified then vim.bo[buf].modified = false end
  if tick ~= api.nvim_buf_get_changedtick(buf) then parsed = M.parse(buf) end
  labels_for(t, buf, parsed, title, inline_activity)
  remember_stream(t, buf, parsed, items, title, inline_activity)
  return parsed, items
end

function M.index(t, parsed)
  local by_role = { ["你"] = {}, Codex = {}, ["错误"] = {}, ["计划"] = {} }
  for _, section in ipairs(parsed.sections) do
    if by_role[section.role] then table.insert(by_role[section.role], section) end
  end
  local seen = {}
  for _, item in ipairs(M.items(t)) do
    local section = table.remove(by_role[item.role], 1)
    seen[item.id] = { role = item.role, text = item.text, row = section and section.row or nil }
  end
  return seen
end

function M.rebind(t, buf, seen)
  t.document.stream = nil
  local draft_at = row(buf, t.document.draft_mark)
  api.nvim_buf_clear_namespace(buf, positions, 0, -1)
  t.document.draft_mark = draft_at and anchor(buf, draft_at, "草稿") or nil
  t.document.seen = {}
  for id, item in pairs(seen) do
    t.document.seen[id] = { text = item.text, role = item.role,
      mark = item.row and anchor(buf, item.row, item.role) or nil }
  end
end

function M.different(t, parsed, items)
  local prior = vim.tbl_filter(function(item) return item.role == "你" or item.role == "Codex" end, items or M.items(t))
  for index = 1, math.max(#prior, #parsed.history) do
    local old, new = prior[index], parsed.history[index]
    if not old or not new or old.role ~= new.role or old.text ~= new.text then return index, prior end
  end
end

function M.text_history(parsed)
  return vim.tbl_map(function(item) return { role = item.role, text = item.text } end, parsed.history)
end

function M.plan(t, parsed)
  local first, prior = M.different(t, parsed)
  if not first then return nil, "No context edits to apply" end
  local history = M.text_history(parsed)
  local old = prior[first]
  local before = old and (old.turn_id or old.after)
  if old and not before then
    return nil, "No earlier native turn to revert to. You can keep these edits locally."
  end
  local expected = vim.list_extend({}, t.turns or {})
  local retained = {}
  for _, id in ipairs(expected) do
    if id == before then break end
    retained[#retained + 1] = id
  end
  if before then
    if #retained == #expected then return nil, "Could not locate the native turn boundary" end
    for index = 1, first do
      if prior[index].turn_id == before then first = index; break end
    end
  end
  local after = retained[#retained]
  local retained_blocks = vim.tbl_filter(function(block)
    return not before or not block.after or vim.list_contains(retained, block.after)
  end, t.injected or {})
  local items = {}
  local nonce = tostring(uv.hrtime())
  for index = first, #history do
    local item = history[index]
    items[#items + 1] = { id = "edit-" .. nonce .. "-" .. index, role = item.role, text = item.text }
  end
  return { phase = "prepared", before = before, expected = expected, retained = retained,
    after = after, blocks = retained_blocks, items = items, history = history }
end

function M.apply(t, tx)
  t.injected = tx.blocks
  if #tx.items > 0 then t.injected[#t.injected + 1] = { after = tx.after, items = tx.items } end
end

return M
