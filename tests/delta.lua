-- Stream an actual editable buffer. Compare every cached section, row,
-- fence and draft boundary against a separate full parse after each write.
vim.opt.runtimepath:prepend(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h"))
vim.env.XDG_STATE_HOME = vim.fn.tempname()
local api = vim.api
local doc = require("codex_workbench.document")
local activity = require("codex_workbench.activity")

local function run(format)
  local buf = api.nvim_create_buf(true, true)
  api.nvim_set_current_buf(buf)
  vim.bo[buf].buftype = "acwrite"
  vim.b[buf].codex_document_format = format
  local reply = { id = "a", role = "Codex", text = "Initial", turn_id = "t2" }
  local t = { id = format, root = vim.env.XDG_STATE_HOME, transcript = buf, turns = { "t1", "t2" },
    turn_id = "t2", contexts = {}, messages = {
      { id = "q1", role = "你", text = "first", turn_id = "t1" },
      { id = "a1", role = "Codex", text = "past", turn_id = "t1" },
      { id = "q2", role = "你", text = "second", turn_id = "t2" }, reply,
    } }
  doc.load(t, buf)
  activity.turn(t, { id = "t1", status = "completed", durationMs = 500 })
  activity.turn(t, { id = "t2", status = "inProgress" })
  local function flush(fast)
    local dirty = t.activity_dirty
    t.activity_dirty = nil
    local parsed, _, reused = doc.render(t, buf, { "thread" }, true, dirty)
    assert(parsed and (reused == true) == fast, "unexpected path: " .. tostring(reused))
    assert(vim.deep_equal(doc.parse(buf), parsed), "incremental document diverged from the buffer")
    return parsed
  end
  local parsed = flush(false)
  local labels = api.nvim_get_namespaces().CodexDocumentLabels
  local function summary()
    for _, mark in ipairs(api.nvim_buf_get_extmarks(buf, labels, 0, -1, { details = true })) do
      local lines = mark[4].virt_lines
      if lines and lines[1][1][1]:find("Completed", 1, true) then return mark end
    end
    error("missing prior turn summary")
  end
  local mark = summary()
  assert(mark[2] == parsed.history[3].row - 1 and not mark[4].virt_lines_above)
  vim.bo[buf].modified = false
  local draft = api.nvim_buf_get_lines(buf, parsed.draft.row, parsed.draft.row + 1, false)[1]
  for i, text in ipairs({ " 中文", "\n", "\n\n", draft:sub(1, 4), draft:sub(5), "!", "\n``", "`md\n",
      draft, "\n\n``", "`", "\n~~~~\n", draft .. "\n~~~~\n", "\\" .. draft, "\n\n" }) do
    reply.text = reply.text .. text
    parsed = flush(true)
    assert(parsed.history[4].text == reply.text, "delta lost at " .. i)
    assert(not vim.bo[buf].modified and not doc.different(t, parsed))
    assert(summary()[1] == mark[1], "unchanged summary was recreated")
    if format == "markdown-callouts" and i == 8 then assert(vim.b[buf].codex_fence_guard == "open") end
  end
  if format == "markdown-callouts" then
    assert(vim.b[buf].codex_fence_guard == "closing")
    doc.preview_ready(buf)
  end
  doc.set_draft(buf, parsed, "keep\n草稿")
  reply.text = reply.text .. "more"
  parsed = flush(true)
  assert(vim.bo[buf].modified and parsed.draft.text == "keep\n草稿")
  activity.item(t, "t2", { id = "check", type = "commandExecution", command = "verify", status = "inProgress" })
  local tick = api.nvim_buf_get_changedtick(buf)
  flush(true)
  assert(api.nvim_buf_get_changedtick(buf) == tick)
  vim.cmd("let &l:undolevels = &l:undolevels")
  api.nvim_win_set_cursor(0, { parsed.history[2].body_start + 1, 0 })
  api.nvim_feedkeys(vim.keycode("Alocal<Esc>"), "nx", false)
  parsed = flush(false)
  assert(doc.different(t, parsed) == 2)
  vim.cmd("silent undo")
  parsed = flush(false)
  assert(not doc.different(t, parsed))
  -- Mutate the live message locally. Later deltas extend it, but never
  -- become an implicit submission of the user's edited context.
  local at = parsed.history[4].body_start
  api.nvim_buf_set_lines(buf, at, at + 1, false, { "local" })
  flush(false)
  reply.text = reply.text .. "!"
  parsed = flush(true)
  assert(vim.startswith(parsed.history[4].text, "local") and doc.different(t, parsed) == 4)
  t.messages[2].text = "late history correction"
  parsed = flush(false)
  assert(parsed.history[2].text == t.messages[2].text)
  api.nvim_buf_set_lines(buf, parsed.draft.body_start, -1, false, { draft })
  reply.text = reply.text .. "deferred"
  assert(not doc.render(t, buf, {}, true), "ambiguous draft was accepted")
  doc.set_draft(buf, parsed, "safe")
  parsed = flush(false)
  assert(vim.endswith(parsed.history[4].text, "deferred") and parsed.draft.text == "safe")
  activity.turn(t, { id = "t2", status = "completed" })
  t.turn_id = nil
  flush(false)
  api.nvim_buf_delete(buf, { force = true })
end

run("markdown-callouts")
run("markdown")
print("PASS: document delta")
