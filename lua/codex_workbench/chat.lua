local M = {}
local api = vim.api
local ui = require("codex_workbench.ui")
local threads = require("codex_workbench.threads")
local commands = require("codex_workbench.commands")
local completion = require("codex_workbench.completion")
local attachments = require("codex_workbench.attachments")
local document = require("codex_workbench.document")
local turns = require("codex_workbench.turns")
local activity_view = require("codex_workbench.activity_view")
local buffers, actions = {}, nil
local write_intents = {}

function M.current(buf)
  return buffers[buf or api.nvim_get_current_buf()]
end

function M.is_transcript(win, t)
  if not ui.valid(win) or api.nvim_win_get_config(win).relative ~= "" then return false end
  local owner = M.current(api.nvim_win_get_buf(win))
  return owner ~= nil and (not t or owner == t)
end

function M.document_id(t)
  return "codex:" .. vim.fn.sha256(t.root) .. ":" .. (t.id or t.draft_key)
end

function M.status(t)
  if t.applying_context then return "Applying context" end
  if t.context_transaction then return "Restore context" end
  if t.approval then return t.pending_label or "Approval needed" end
  if t.busy and t.activity_wait then return t.activity_wait end
  if t.submission and t.submission.state == "unknown" then return "Unconfirmed" end
  if t.sending or t.submitting then return "Sending" end
  if t.setting_model then return "Switching model" end
  if t.queued then return "Queued" end
  if t.busy then return "Running" end
  local history = ui.history_status(t)
  if history then return history end
  if t.error or t.storage_error then return "Error" end
  if t.loading then return "Loading history" end
  if t.context_dirty then return "Context edited" end
end

local function register(t, buf)
  local docs = require("workbench.documents")
  if docs.register then
    docs.register(buf, {
      id = M.document_id(t), kind = "codex", root = t.root, thread_id = t.id,
      name = function()
        return "Codex · " .. (threads.title(t.meta) or (t.id and "Untitled" or "New thread"))
      end,
      status = function() return M.status(t) end,
      include = function(ctx) return actions.include_document(t, ctx) end,
    })
  end
end

local function sync_name(t, buf)
  local name = "codex://" .. vim.fn.sha256(t.root):sub(1, 16) .. "/" .. (t.id or t.draft_key)
  if api.nvim_buf_get_name(buf) ~= name then
    api.nvim_buf_set_name(buf, name)
    register(t, buf)
  end
end

local function live_buffer(t)
  local buf = t.transcript
  if buf and api.nvim_buf_is_valid(buf) and api.nvim_buf_is_loaded(buf) then return buf end
end

local function title(t)
  local lines = { "Codex · " .. threads.label(t.meta), t.root }
  if t.model then lines[#lines + 1] = "Model · " .. threads.model_label(t) end
  if t.plan_mode then lines[#lines + 1] = "Plan mode · /plan off to exit" end
  if t.goal then lines[#lines + 1] = ("Goal · %s · %s"):format(t.goal.status or "", t.goal.objective or "") end
  if t.approval then lines[#lines + 1] = t.approval end
  if t.error then
    local _, hint = ui.history_status(t)
    lines[#lines + 1] = hint or t.error
  end
  if t.storage_error then lines[#lines + 1] = t.storage_error end
  return lines
end

function M.flush(t)
  local activity_dirty = t.activity_dirty
  if actions.inline_activity then activity_view.refresh(t) end
  local buf = live_buffer(t)
  if not buf then return end
  sync_name(t, buf)
  local parsed, items, fast = document.render(t, buf, title(t), actions.inline_activity, activity_dirty)
  turns.update(t, buf, parsed, fast)
  if actions.inline_activity then document.reveal_activity_tail(t, buf) end
  -- Appending the same suffix to the local and remote tail preserves their
  -- equality. Only a full reconciliation can change the context-edit flag.
  if (not fast or t.context_dirty == nil) and (not t.id or t.loaded) then
    t.context_dirty = parsed and document.different(t, parsed, items) ~= nil or not parsed
  end
  -- Pre-mount and background flushes must not synchronously redraw the
  -- previously focused window. That queues obsolete Tree-sitter work.
  if api.nvim_get_current_buf() == buf then vim.cmd.redrawstatus() end
end

function M.changed(t)
  if t.render_pending then return end
  t.render_pending = true
  vim.defer_fn(function()
    t.render_pending = nil
    if vim.v.exiting ~= vim.NIL then return end
    M.flush(t)
    api.nvim_exec_autocmds("User", {
      pattern = "CodexWorkbenchChanged", data = { root = t.root, thread_id = t.id },
    })
  end, 35)
end

local function reference(value, root, markdown)
  value = vim.trim(value):gsub("^<", ""):gsub(">$", "")
  if value:match("^%a[%w+.-]*://") and not value:match("^file://") then return end
  value = value:gsub("^file://localhost/", "/"):gsub("^file://", "")
  local path, row = value:match("^(.-)#L(%d+)")
  local col
  if not path then path, row, col = value:match("^(.-):(%d+):(%d+)$") end
  if not path then path, row = value:match("^(.-):(%d+)") end
  if not path and markdown then path = value end
  if not path or path == "" then return end
  path = path:gsub("%%(%x%x)", function(hex) return string.char(tonumber(hex, 16)) end)
  if path:find("[%z\r\n]") then return end
  if path:sub(1, 1) ~= "/" and not path:match("^%a:[/\\]") then path = vim.fs.joinpath(root, path) end
  return vim.fs.normalize(path), tonumber(row), tonumber(col)
end

local function goto_reference(t, native_key)
  local line = api.nvim_get_current_line()
  local col = api.nvim_win_get_cursor(0)[2] + 1
  local target, row, column
  for first, link, last in line:gmatch("()%b[]%((.-)%)()") do
    if first <= col and col < last then target, row, column = reference(link, t.root, true) break end
  end
  if not target then
    for first, word, last in line:gmatch("()([^%s" .. string.char(96) .. "]+)()") do
      if first <= col and col < last then target, row, column = reference(word, t.root) break end
    end
  end
  if target then return ui.open_file(target, row, column, t) end
  if not native_key then return ui.notify("No source location under the cursor") end
  vim.cmd.normal({ bang = true, args = { native_key } })
  if vim.bo.buftype == "" then require("codex_workbench.origin").bind(api.nvim_get_current_win(), t) end
end

local function save(t, buf)
  local path, err = document.save(t)
  if not path then error(err, 0) end
  vim.bo[buf].modified = false
end

local function persist(t, buf)
  local ok, err = pcall(save, t, buf)
  if not ok then ui.notify(err) end
  return ok
end

function M.save_document(t)
  local buf = live_buffer(t)
  return buf and persist(t, buf)
end

local function consume_draft(t, buf, snapshot, sent)
  if live_buffer(t) ~= buf then return end
  local parsed = document.parse(buf)
  if not parsed then return end
  local submitted = {}
  for _, ref in ipairs(sent or {}) do submitted[ref] = true end
  t.contexts = vim.tbl_filter(function(ref) return not submitted[ref] end, t.contexts)
  if parsed.draft.text == snapshot then
    local modified = vim.bo[buf].modified
    document.set_draft(buf, parsed, "")
    if not modified then persist(t, buf) end
  end
  M.changed(t)
end

local function dispatch(t, buf, draft, input, text, sent, current)
  if t.setting_model then return ui.notify("Model change is awaiting confirmation") end
  if t.applying_context or t.context_transaction then return ui.notify("Finish :CodexApplyContext first") end
  if t.submitting or t.sending or t.submission then return ui.notify("Waiting for the current submission") end
  local function send(steer)
    if live_buffer(t) ~= buf or not t.loaded or t.applying_context or t.context_transaction then return end
    threads.send(t, input, function(err)
      if err then return ui.notify(err) end
      consume_draft(t, buf, draft, sent)
    end, text, sent, steer)
  end
  if t.busy then
    local turn = t.turn_id
    if not turn then return ui.notify("Turn not confirmed. Draft saved.") end
    return vim.ui.select({ "Steer now", "Queue for next turn", "Save only" }, {
      prompt = "Codex · " .. t.id:sub(-8) .. (t.queued and " · Replaces the queued message" or " · Running"),
      kind = "codex_send",
      codex_title = "Write draft · " .. vim.fs.basename(t.root) .. " · " .. t.id:sub(-8),
    }, function(_, choice)
      if not current() then return end
      t.write_choice = nil
      if not choice then return end
      local parsed = document.parse(buf)
      if t.turn_id ~= turn or not parsed or parsed.draft.text ~= draft or not vim.deep_equal(sent, t.contexts) then
        return ui.notify("Turn or draft changed. Message not sent.")
      end
      t.queued = nil
      if choice == 1 then send(turn) end
      if choice == 2 then t.queued = { turn = turn, submit = send } end
      M.changed(t)
    end)
  end
  t.submitting = true
  M.changed(t)
  actions.ensure(t, function(active, err)
    t.submitting = false
    if err then M.changed(t); return ui.notify(err) end
    if live_buffer(t) ~= buf then return end
    send()
  end)
end

local function send_saved(t, buf, draft, sent, intent)
  local function current()
    return intent == t.write_choice and intent.busy == t.busy and intent.turn == t.turn_id
      and live_buffer(t) == buf and api.nvim_get_current_buf() == buf
  end
  if not current() then return end
  if t.retired or t.session_mutation then return ui.notify("Thread closed or changing. Draft saved.") end
  M.flush(t)
  local text, command = commands.input(draft.lines)
  if command then
    -- RPC pagination and chained selectors should not rescan a long unchanged transcript.
    local checked_tick
    return commands.run(t, text, actions, function()
      if t.write_choice == intent then consume_draft(t, buf, draft.text) end
    end, function()
      if intent ~= t.write_choice or live_buffer(t) ~= buf or api.nvim_get_current_buf() ~= buf then return false end
      local tick = api.nvim_buf_get_changedtick(buf)
      if tick == checked_tick then return true end
      local parsed = document.parse(buf)
      if not parsed or parsed.draft.text ~= draft.text then return false end
      checked_tick = tick
      return true
    end)
  end
  local input = attachments.input(text, sent, t.root)
  if input == "" then return end
  if t.context_transaction then return ui.notify("Finish :CodexApplyContext first") end
  if t.id and not t.loaded then
    local _, hint = ui.history_status(t)
    return ui.notify("Message not sent. Draft saved locally.\n" .. hint)
  end
  -- History edits stay local until :CodexApplyContext. Sending uses only
  -- the saved draft and its attachments against the active thread.
  return dispatch(t, buf, draft.text, input, text, sent, current)
end

local function arm_write(buf)
  local intent = {}
  write_intents[buf] = intent
  vim.schedule(function()
    if write_intents[buf] == intent then write_intents[buf] = nil end
  end)
end

function M.send(t)
  local buf = live_buffer(t)
  if not buf or api.nvim_get_current_buf() ~= buf then return end
  arm_write(buf)
  local ok, err = pcall(vim.cmd.write)
  if not ok then
    write_intents[buf] = nil
    ui.notify(err)
  end
end

local function apply(t, buf, tx)
  if t.applying_context or t.busy or t.submitting or t.sending or t.submission or t.setting_model then
    return ui.notify("An operation is still running on this thread")
  end
  local parsed = document.parse(buf)
  if not parsed or not vim.deep_equal(document.text_history(parsed), tx.history) then
    return ui.notify("History changed. Save your edits and restore the text you confirmed before applying.")
  end
  if not tx.backup then
    local backup, err = document.save(t, true)
    if not backup then return ui.notify(err) end
    tx.backup = backup
  end
  local original = t.context_transaction
  local snapshot = document.capture(t)
  t.context_transaction = tx
  local function checkpoint() return document.save(t, false, snapshot) end
  local staged, stage_err = checkpoint()
  if not staged then t.context_transaction = original; return ui.notify(stage_err) end
  t.applying_context, vim.bo[buf].modifiable = true, false
  M.changed(t)
  threads.rewrite(t, tx, checkpoint, function(err)
    t.applying_context = nil
    local active = live_buffer(t)
    if active then vim.bo[active].modifiable = true end
    if err then
      if tx.phase == "prepared" then
        t.context_transaction = nil
        local _, clear_err = checkpoint()
        if clear_err then ui.notify(clear_err) end
      end
      M.changed(t)
      return ui.notify(err)
    end
    document.apply(t, tx)
    t.context_transaction = nil
    snapshot.seen = document.index(t, parsed)
    if active then document.rebind(t, active, snapshot.seen) end
    local saved, commit_err = checkpoint()
    if not saved then ui.notify(commit_err) elseif active then vim.bo[active].modified = false end
    M.changed(t)
    vim.notify("Context applied · " .. t.id, vim.log.levels.INFO, { title = "Codex" })
  end)
end

function M.apply_context(t)
  if t.retired or t.session_mutation then return ui.notify("Thread closed or changing") end
  local buf = live_buffer(t)
  if not buf then return end
  if t.id and not t.loaded then
    local _, hint = ui.history_status(t)
    return ui.notify(hint)
  end
  local parsed, err = document.parse(buf)
  if not parsed then return ui.notify(err) end
  M.flush(t)
  parsed = document.parse(buf)
  if not parsed then return end
  local tx = t.context_transaction
  if not tx then tx, err = document.plan(t, parsed) end
  if not tx then return ui.notify(err) end
  local action = ("Apply to this thread · Keep %d turns · Rebuild %d text blocks"):format(#tx.retained, #tx.items)
  vim.ui.select({ "Cancel", action }, {
    prompt = tx.before and ("Rebuild context from turn " .. tx.before:sub(-8) .. " on this thread") or "Append to conversation history",
  }, function(_, choice)
    if choice ~= 2 or live_buffer(t) ~= buf or api.nvim_get_current_buf() ~= buf then return end
    if t.id then return apply(t, buf, tx) end
    actions.ensure(t, function(_, create_err)
      if create_err then return ui.notify(create_err) end
      if live_buffer(t) == buf then apply(t, buf, tx) end
    end)
  end)
end

local function manage(t)
  if #t.contexts == 0 then return ui.notify("No source attachments in this draft") end
  vim.ui.select(t.contexts, { prompt = "Codex attachments", format_item = attachments.label }, function(ref)
    if not ref then return end
    local choices = { "Go to source", "Remove attachment" }
    if ref.excerpt then table.insert(choices, 1, "View captured text") end
    vim.ui.select(choices, { prompt = attachments.label(ref) }, function(action)
      if action == "View captured text" then
        vim.notify(ref.excerpt, vim.log.levels.INFO, { title = attachments.label(ref) })
      elseif action == "Go to source" and M.current() == t then
        ui.open_file(ref.path, ref.row, ref.col, t)
      elseif action == "Remove attachment" then
        local buf = live_buffer(t)
        if not buf or not vim.list_contains(t.contexts, ref) then return end
        t.contexts = vim.tbl_filter(function(item) return item ~= ref end, t.contexts)
        vim.bo[buf].modified = true
        M.changed(t)
      end
    end)
  end)
end

function M.focus_draft(t, win)
  if not M.is_transcript(win, t) then return false end
  local ok, err = document.focus_draft(t, win)
  if not ok then ui.notify(err) end
  return ok
end

local function setup_buffer(t, buf)
  turns.attach(buf)
  api.nvim_buf_call(buf, function() vim.opt_local.path:prepend({ t.root }) end)
  if actions.inline_activity then
    local function open_activity(split, promote)
      local cursor = api.nvim_win_get_cursor(0)[1] - 1
      local turn = turns.at(buf, cursor)
      return activity_view.open(t, turn and turn.id or document.activity_at(t, buf, cursor), split, nil, promote)
    end
    vim.keymap.set("n", "K", function()
      if not open_activity(false, true) then vim.cmd.normal({ bang = true, args = { "K" } }) end
    end, { buffer = buf, desc = "Preview turn details. Press K again to open a split." })
    api.nvim_buf_create_user_command(buf, "CodexActivity", function(args)
      if not open_activity(args.bang) then ui.notify("No turn details at the cursor") end
    end, { bang = true, desc = "View turn details or use ! to open output in a split below" })
  end
  for _, key in ipairs({ "gf", "gF" }) do
    vim.keymap.set("n", key, function() goto_reference(t, key) end,
      { buffer = buf, desc = "Open Codex source reference" })
  end
  api.nvim_buf_create_user_command(buf, "CodexOpenReference", function() goto_reference(t) end, {
    desc = "Follow Codex source link",
  })
  api.nvim_buf_create_user_command(buf, "CodexAttachments", function(args)
    if not args.bang then return manage(t) end
    if #t.contexts == 0 then return end
    t.contexts = {}
    vim.bo[buf].modified = true
    M.changed(t)
  end, { bang = true, desc = "View attachments or use ! to clear them" })
  api.nvim_buf_create_user_command(buf, "CodexRetryDraft", function()
    local failure = t.retry
    if not failure then return ui.notify("No failed Codex draft to restore") end
    local parsed, err = document.parse(buf)
    if not parsed then return ui.notify(err) end
    if parsed.draft.text ~= "" or #t.contexts > 0 then return ui.notify("Save the current draft before restoring the failed request") end
    document.set_draft(buf, parsed, failure.text)
    t.contexts = vim.list_extend({}, failure.contexts)
    vim.bo[buf].modified = true
    M.changed(t)
    M.focus_draft(t, api.nvim_get_current_win())
  end, { desc = "Restore failed Codex draft" })
  api.nvim_buf_create_user_command(buf, "CodexSend", function() M.send(t) end, {})
  api.nvim_buf_create_user_command(buf, "CodexApplyContext", function() M.apply_context(t) end, {})
  api.nvim_create_autocmd("BufReadCmd", { buffer = buf, callback = function()
    if t.applying_context then error("Applying context. Wait for the operation to finish.", 0) end
    t.contexts = {}
    document.load(t, buf)
    vim.bo[buf].modified = false
    M.flush(t)
  end })
  api.nvim_create_autocmd("BufWriteCmd", { buffer = buf, callback = function(event)
    local intent = write_intents[buf]
    write_intents[buf] = nil
    if event.match == api.nvim_buf_get_name(buf) then
      save(t, buf)
      -- Freeze before scheduling. A completed turn must never turn a busy
      -- write into an unconditional send, even if the draft did not change.
      t.write_choice = intent
      if intent then
        intent.busy, intent.turn = t.busy, t.turn_id
        local parsed, err = document.parse(buf)
        local sent = vim.list_extend({}, t.contexts)
        vim.schedule(function()
          if not parsed then return ui.notify(err) end
          send_saved(t, buf, parsed.draft, sent, intent)
        end)
      end
      return
    end
    if vim.uv.fs_stat(event.match) and vim.v.cmdbang == 0 then error("File already exists · " .. event.match, 0) end
    if vim.fn.writefile(api.nvim_buf_get_lines(buf, 0, -1, false), event.match) ~= 0 then
      error("Could not export Codex chat · " .. event.match, 0)
    end
  end })
  completion.attach(buf, t, function() return document.draft_row(buf, t) end)
end

local function transcript_buffer(t)
  local buf = live_buffer(t)
  if buf then
    vim.bo[buf].buflisted = true
    register(t, buf)
    return buf
  end
  if t.transcript and api.nvim_buf_is_valid(t.transcript) then
    api.nvim_buf_delete(t.transcript, { force = true })
  end
  buf = api.nvim_create_buf(true, true)
  buffers[buf], t.transcript = t, buf
  vim.b[buf].codex_document_format = actions.document_format
  vim.bo[buf].buftype = "acwrite"
  vim.bo[buf].bufhidden = "hide"
  vim.bo[buf].swapfile = false
  sync_name(t, buf)
  document.load(t, buf)
  vim.bo[buf].modified = false
  M.flush(t)
  if t.applying_context then vim.bo[buf].modifiable = false end
  return buf, true
end

function M.mount(t, win)
  if not ui.valid(win) or api.nvim_win_get_config(win).relative ~= "" then return false end
  local buf, created = transcript_buffer(t)
  api.nvim_win_set_buf(win, buf)
  if created then
    vim.bo[buf].filetype = "markdown"
    -- The host skips Tree-sitter on acwrite buffers. Request the ordinary
    -- Markdown highlighter after the renderer has a window to attach to.
    pcall(vim.treesitter.start, buf, "markdown")
    setup_buffer(t, buf)
  end
  require("workbench.documents").observe(buf, win)
  return buf
end

function M.open(t, target)
  local win
  local tab = api.nvim_get_current_tabpage()
  if M.is_transcript(api.nvim_get_current_win(), t) then win = api.nvim_get_current_win() end
  if not win and live_buffer(t) then
    for _, candidate in ipairs(vim.fn.win_findbuf(t.transcript)) do
      if api.nvim_win_get_tabpage(candidate) == tab and M.is_transcript(candidate, t) then win = candidate; break end
    end
  end
  win = win or target or ui.canvas()
  if not M.mount(t, win) then return ui.notify("No Codex chat window available") end
  ui.focus(win)
  return win
end

function M.setup(group, handlers)
  actions = handlers
  if actions.inline_activity then
    api.nvim_create_autocmd({ "CursorMoved", "CursorMovedI", "WinEnter", "WinResized" }, {
      group = group, callback = function()
        local buf = api.nvim_get_current_buf()
        local t = buffers[buf]
        if t then document.reveal_activity_tail(t, buf) end
      end,
    })
  end
  api.nvim_create_autocmd("CmdlineLeave", {
    group = group, pattern = ":", callback = function()
      if vim.v.event.abort then return end
      local buf = api.nvim_get_current_buf()
      if not buffers[buf] then return end
      local text = vim.trim(vim.fn.getcmdline())
      if text == "w" or text == "write" then arm_write(buf) end
    end,
  })
  api.nvim_create_autocmd({ "TextChanged", "TextChangedI", "TextChangedP", "InsertLeave" }, {
    group = group,
    callback = function(event)
      local t = buffers[event.buf]
      if not t then return end
      if event.event == "InsertLeave" and not t.editing_draft then return end
      if event.event == "TextChangedI" or event.event == "TextChangedP" then
        -- Draft keystrokes only move the tail. A server update still takes
        -- the normal render path, as do edits above the draft boundary.
        local first = document.draft_row(event.buf, t)
        if first and api.nvim_win_get_cursor(0)[1] >= first then
          t.editing_draft = true
          document.tick(t)
          return
        end
      end
      t.editing_draft = nil
      M.changed(t)
    end,
  })
  if actions.document_format == "markdown-tags" then
    api.nvim_create_autocmd({ "ModeChanged", "CursorMovedI", "BufLeave" }, {
      group = group, callback = function(event)
        local buf = event.buf
        local t = buffers[buf]
        if not t or document.format(buf) ~= "markdown-tags" then return end
        local row = event.event ~= "BufLeave" and document.editing_role(buf) or nil
        if row ~= t.editing_role then
          t.editing_role = row
          M.changed(t)
        end
      end,
    })
  end
  api.nvim_create_autocmd("BufWipeout", {
    group = group, callback = function(event)
      buffers[event.buf], write_intents[event.buf] = nil, nil
    end,
  })
end

return M
