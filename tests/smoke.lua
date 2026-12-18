-- nvim --headless -u NONE -i NONE -l tests/smoke.lua
local api = vim.api
local file = debug.getinfo(1, "S").source:sub(2)
local path = vim.fs.dirname(vim.fs.normalize(vim.fn.fnamemodify(file, ":p")))
dofile(path .. "/runtime.lua")
local project_root = assert(vim.uv.fs_mkdtemp(vim.fn.tempname() .. "XXXXXX"))
vim.env.XDG_STATE_HOME = project_root .. "/state"
local source = project_root .. "/file.lua"
vim.fn.writefile({ "local source = true" }, source)
vim.cmd.edit(vim.fn.fnameescape(source))
vim.cmd.tcd(vim.fn.fnameescape(project_root))
local source_win = api.nvim_get_current_win()
local registered = {}
local provider
local layout
local home
package.loaded["workbench.documents"] = {
  is_canvas = function(win) return api.nvim_win_get_config(win).relative == "" end,
  canvas_window = function() if not home then return source_win end end,
  observe = function() end,
  register = function(buf, item) registered[buf] = item end,
  register_provider = function(_, spec) provider = spec end,
}
package.loaded.workbench = {
  close_home = function()
    if not home then return end
    api.nvim_win_close(home, true)
    home = nil
  end,
}
package.loaded["workspace.snapshot"] = {
  register_layout_view = function(_, spec) layout = spec end,
}
package.loaded.router = { register_subtree = function() end, register_source = function() end }

local plugin = require("codex_workbench")
local chat = require("codex_workbench.chat")
local commands = require("codex_workbench.commands")
local role_tags = vim.env.NVIM_CODEX_ROLE_TAGS == "1"
local role_callouts = vim.env.NVIM_CODEX_ROLE_CALLOUTS == "1"
local inline_activity = vim.env.NVIM_CODEX_INLINE_ACTIVITY == "1"
plugin.setup({ command = { vim.v.progpath, "-l", path .. "/app_server.lua" }, timeout = 1200,
  role_tags = role_tags, role_callouts = role_callouts, inline_activity = inline_activity })

local format = role_callouts and "markdown-callouts" or (role_tags and "markdown-tags" or "markdown")
local markers = {
  markdown = { assistant = "## Codex <!-- codex:assistant -->" },
  ["markdown-tags"] = { assistant = "#codex/assistant", user = "#codex/user", draft = "#codex/draft" },
  ["markdown-callouts"] = { assistant = "> [!CODEX-ASSISTANT] Codex", user = "> [!CODEX-USER] You",
    draft = "> [!CODEX-DRAFT] Draft" },
}

local function expect(pred)
  assert(vim.wait(4000, pred, 10), "condition timed out")
end

local document = require("codex_workbench.document")
local function activity_marks(t, text)
  local marks = {}
  local ns = api.nvim_get_namespaces().CodexDocumentLabels
  for _, mark in ipairs(api.nvim_buf_get_extmarks(t.transcript, ns, 0, -1, { details = true })) do
    local lines = mark[4].virt_lines
    if lines and #lines == 1 and lines[1][1][1]:find(text, 1, true) then marks[#marks + 1] = mark end
  end
  return marks
end

local function expect_activity_tail(t, text, highlight)
  expect(function()
    local marks = activity_marks(t, text)
    if #marks ~= 1 then return false end
    local mark = marks[1]
    return mark[2] == api.nvim_buf_line_count(t.transcript) - 1
      and not mark[4].virt_lines_above and mark[4].virt_lines[1][1][2] == highlight
  end)
end

local function body(t)
  return assert(document.parse(t.transcript)).draft.text
end
local function edit(t, text)
  document.set_draft(t.transcript, assert(document.parse(t.transcript)), text)
end
local function send(text, t)
  edit(t, text)
  vim.cmd.CodexSend()
end

home = api.nvim_open_win(api.nvim_create_buf(false, true), true, {
  relative = "editor", row = 2, col = 2, width = 20, height = 3,
})
vim.cmd.CodexChat()
assert(not home and api.nvim_get_current_win() == source_win)
local transcript = api.nvim_get_current_buf()
local thread = assert(chat.current())
assert(registered[transcript].kind == "codex" and vim.bo[transcript].buflisted and vim.bo[transcript].modifiable)
assert(vim.bo[transcript].buftype == "acwrite" and vim.bo[transcript].filetype == "markdown")
assert(document.format(transcript) == format)
assert(api.nvim_win_get_config(source_win).relative == "")
assert(#api.nvim_tabpage_list_wins(0) == 1)
local normal_keys, leader = {}, vim.g.mapleader or "\\"
for _, mapping in ipairs(api.nvim_buf_get_keymap(transcript, "n")) do normal_keys[mapping.lhs] = true end
assert(vim.deep_equal(normal_keys, { gf = true, gF = true, K = inline_activity or nil,
  ["<lt>"] = true, [">"] = true, [leader .. "i"] = true, [leader .. "k"] = true, [leader .. "ab"] = true }))
assert(#api.nvim_buf_get_keymap(transcript, "c") == 0)
edit(thread, "local draft")
vim.cmd.wall()
assert(not thread.id and vim.bo.modified == false and body(thread) == "local draft")
edit(thread, "discard this local edit")
vim.cmd.edit({ bang = true })
assert(not thread.id and not vim.bo.modified and body(thread) == "local draft")
local local_ref = layout.capture(source_win, transcript)
assert(local_ref.draft_key and not local_ref.thread_id)

-- Quoted paths form one token. An embedded @ must not silently attach a
-- different file when the requested path is missing or outside the project.
do
  local attachments = require("codex_workbench.attachments")
  local name = 'a "quote" @file.lua'
  local quoted = "@" .. vim.json.encode(name)
  vim.fn.writefile({ "fixture" }, project_root .. "/" .. name)
  vim.fn.writefile({ "literal" }, project_root .. "/$USER.lua")
  assert(vim.uv.fs_symlink(path .. "/app_server.lua", project_root .. "/external.lua"))
  local refs = attachments.inline_references(project_root, "@file.lua " .. quoted .. " @file.lua @external.lua")
  assert(#refs == 2 and refs[1].path == source and refs[2].relative == name)
  assert(#attachments.inline_references(project_root, '@"missing @file.lua"') == 0)
  assert(attachments.input("@$USER.lua", {}, project_root) == "@$USER.lua\n\n文件引用 · $USER.lua")
  send("/mention " .. vim.json.encode(project_root .. "/" .. name), thread)
  expect(function() return body(thread) == quoted .. " " end)
  local done = false
  send("/mention missing @file.lua", thread)
  vim.schedule(function() done = true end)
  expect(function() return done end)
  assert(body(thread) == "/mention missing @file.lua" and not thread.id)
end

local command_names = vim.tbl_map(function(item) return item.label end, commands.items("/"))
assert(vim.list_contains(command_names, "/model") and vim.list_contains(command_names, "/status"))
local catalog, searched
commands.complete(thread, "/model ", function(items) catalog = items end)
commands.complete(thread, "/model fixture-b", function(items) searched = items end)
expect(function() return catalog and searched end)
assert(#catalog == 2 and #searched == 1 and searched[1].label == "/model fixture-beta")
local original_select = vim.ui.select
vim.ui.select = function(items, opts, cb)
  if opts.prompt:find("Codex model", 1, true) then
    assert(#items == 2 and items[2].model == "fixture-beta")
  else
    assert(opts.prompt:find("Reasoning effort", 1, true) and items[2].reasoningEffort == "high")
  end
  cb(items[2], 2)
end
send("/model", thread)
expect(function() return thread.model == "fixture-beta" and thread.effort == "high" end)
vim.ui.select = original_select
assert(not thread.id and #thread.messages == 0)
edit(thread, "first")
api.nvim_feedkeys(api.nvim_replace_termcodes(":w<CR>", true, false, true), "nx", false)
edit(thread, "newer edit")
expect(function() return thread.id ~= nil and #thread.messages == 1 and not thread.busy end)
assert(api.nvim_get_current_win() == source_win and body(thread) == "newer edit")
expect(function() return registered[transcript].id == chat.document_id(thread) end)
assert(layout.capture(source_win, transcript).thread_id == thread.id)
assert(provider.items({ canvas = source_win })[1].id == registered[transcript].id)
assert(plugin.current_thread() == thread)
assert(thread.model == "fixture-beta" and thread.effort == "high")

local legacy = {
  lines = { "── 你 ──", "first", "── 草稿 ──", "## Codex", "", "```lua", "return true", "```", "" },
  seen = { [thread.messages[1].id] = { row = 0, role = "你", text = "first" } },
}
assert(vim.fn.writefile({ vim.json.encode(legacy) }, thread.document.path) == 0)
vim.cmd.edit({ bang = true })
local migrated = assert(document.parse(transcript))
assert(#migrated.history == 1 and migrated.history[1].text == "first" and not thread.context_dirty)
assert(migrated.draft.text == "## Codex\n\n```lua\nreturn true\n```\n")
assert(document.draft_row(transcript) == migrated.draft.body_start + 1)
assert(document.restore_view(thread, { lnum = 4, topline = 2 }).lnum == migrated.draft.body_start + 1)
local exact_marker = markers[format].assistant
edit(thread, "\n```markdown\n" .. exact_marker .. "\n```\n\n")
assert(body(thread) == "\n```markdown\n" .. exact_marker .. "\n```\n\n")
vim.cmd.write()
assert(vim.json.decode(vim.fn.readfile(thread.document.path)[1]).format == document.format(transcript))

local effort_items
commands.complete(thread, "/model fixture-alpha --rea", function(items) effort_items = items end)
expect(function() return effort_items end)
assert(#effort_items == 2 and effort_items[2].label == "/model fixture-alpha --reasoning=high")
local id = thread.id
send("/model fixture-alpha --reasoning=high", thread)
expect(function() return thread.model == "fixture-alpha" and not thread.setting_model and body(thread) == "" end)
assert(thread.id == id and thread.effort == "high" and #thread.messages == 1)

send("stream", thread)
local response
expect(function()
  local parsed = document.parse(transcript)
  response = parsed and parsed.history[3]
  return response and response.text == "first"
end)
api.nvim_buf_set_lines(transcript, response.body_start, response.body_end, false, { "custom" })
edit(thread, "unsubmitted")
expect(function()
  local parsed = document.parse(transcript)
  return not thread.busy and parsed.history[3].text == "custom second"
end)
assert(body(thread) == "unsubmitted" and thread.context_dirty)
local stream_id = thread.turns[2]
if inline_activity then assert(thread.activity[stream_id].status == "completed") end
-- Only an explicit context rewrite asks for confirmation.
local confirmed_choice
vim.ui.select = function(items, opts, cb)
  assert(opts.prompt:find("Rebuild context", 1, true))
  confirmed_choice = true
  cb(items[1], 1)
end
vim.cmd.CodexApplyContext()
expect(function() return confirmed_choice end)
assert(#thread.turns == 2 and not thread.context_transaction and body(thread) == "unsubmitted")
vim.ui.select = function(items, opts, cb)
  assert(opts.prompt:find("Rebuild context", 1, true))
  cb(items[2], 2)
end
vim.cmd.CodexApplyContext()
expect(function() return not thread.applying_context and thread.context_transaction end)
assert(thread.context_transaction.phase == "reverted" and thread.context_transaction.backup)
assert(vim.uv.fs_stat(thread.context_transaction.backup))
vim.cmd.CodexApplyContext()
expect(function() return thread.context_transaction.phase == "injecting" end)
api.nvim_buf_delete(transcript, { force = true })
assert(plugin.open())
transcript = thread.transcript
expect(function() return not thread.applying_context and not thread.context_transaction and not thread.context_dirty end)
vim.ui.select = original_select
assert(thread.id == id and #thread.turns == 1 and body(thread) == "unsubmitted")
if inline_activity then assert(not thread.activity[stream_id]) end
local parsed = assert(document.parse(transcript))
assert(parsed.history[1].text == "first" and parsed.history[3].text == "custom second")

send("reconcile this", thread)
expect(function() return not thread.submission and #thread.messages == 2 end)
assert(not thread.busy and api.nvim_get_current_win() == source_win)
send("fail", thread)
expect(function() return thread.retry ~= nil and not thread.submission end)
local failure = thread.messages[#thread.messages].text
assert(thread.retry.text == "fail" and failure:find("workspace routing discovery failed", 1, true))
assert(failure:find("NVIM_CODEX_HTTPS_PROXY", 1, true))
assert(body(thread) == "")
assert(chat.is_transcript(source_win, thread) and #api.nvim_tabpage_list_wins(0) == 1)
if inline_activity then expect_activity_tail(thread, "Failed", "WorkbenchStateDanger") end

send("replace draft before confirmation", thread)
expect(function() return thread.submission and not thread.busy end)
edit(thread, "replacement survives")
vim.cmd.write()
api.nvim_buf_delete(transcript, { force = true })
assert(plugin.open())
transcript = thread.transcript
assert(body(thread) == "replacement survives")
expect(function() return not thread.submitting and not thread.submission end)
assert(body(thread) == "replacement survives")
assert(document.parse(transcript).history[3].text == "custom second")

assert(provider.activate({ thread_id = "another-thread", root = project_root }, { canvas = source_win }))
local other = assert(plugin.current_thread())
assert(other ~= thread)
expect(function() return other.loaded end)
assert(plugin.attach_context({
  kind = "hunk", root = project_root, thread_id = thread.id, turn_id = "first-turn",
  path = source, side = "after", text = "local source = true",
  range = { start = { line = 1, col = 1 }, finish = { line = 1, col = 19 } },
}))
assert(api.nvim_get_current_buf() == thread.transcript and #thread.contexts == 1 and #other.contexts == 0)
vim.cmd.stopinsert()

api.nvim_win_set_buf(source_win, vim.fn.bufnr(source))
assert(layout.restore(source_win, { root = project_root, thread_id = thread.id }, { lnum = 1, topline = 1 }))
vim.api.nvim_exec_autocmds("User", { pattern = "WorkspaceSessionLoaded" })
expect(function() return chat.is_transcript(source_win, thread) end)
assert(vim.api.nvim_win_get_buf(source_win) == transcript)

vim.cmd.vsplit(vim.fn.fnameescape(source))
local other_win = api.nvim_get_current_win()
assert(layout.restore(source_win, { root = project_root, thread_id = "lazy-thread" }, { lnum = 1, topline = 1 }))
local lazy_buf = api.nvim_win_get_buf(source_win)
local lazy_thread = assert(chat.current(lazy_buf))
vim.wait(75)
assert(not lazy_thread.loading and not lazy_thread.loaded)
assert(registered[lazy_buf].include({ canvas = other_win, tab = api.nvim_get_current_tabpage() }))
api.nvim_win_set_buf(other_win, lazy_buf)
expect(function() return lazy_thread.loaded end)
assert(api.nvim_win_get_buf(other_win) == lazy_buf)

vim.api.nvim_exec_autocmds("User", { pattern = "WorkspaceSessionLoaded" })
api.nvim_win_set_buf(source_win, vim.fn.bufnr(source))
api.nvim_win_set_buf(other_win, vim.fn.bufnr(source))
assert(registered[lazy_buf].include({ canvas = other_win, tab = api.nvim_get_current_tabpage() }))
assert(vim.iter(provider.items({ canvas = other_win })):any(function(item) return item.thread_id == lazy_thread.id end))
api.nvim_win_set_buf(source_win, transcript)
api.nvim_win_set_buf(other_win, lazy_buf)
assert(plugin.current_thread() == lazy_thread and plugin.current_thread(source_win) == thread)

local foreign_root = project_root .. "/foreign"
vim.fn.mkdir(foreign_root, "p")
vim.cmd.tabnew()
vim.cmd.tcd(vim.fn.fnameescape(foreign_root))
assert(not registered[lazy_buf].include({ canvas = api.nvim_get_current_win(), tab = api.nvim_get_current_tabpage() }))
assert(not provider.activate({ thread_id = lazy_thread.id, root = project_root }, { canvas = api.nvim_get_current_win() }))

if format ~= "markdown" then
  local example = require("codex_workbench.threads").get(foreign_root, "role-layout-fixture")
  example.loaded, example.meta.cwd, example.turns = true, foreign_root, { "fixture" }
  local partial = "```md\n" .. markers[format].assistant .. "\n" .. markers[format].draft
  local message = { id = "md", role = "Codex", turn_id = "fixture", text = partial }
  example.messages = { message }
  assert(chat.open(example, api.nvim_get_current_win()))
  local buf = example.transcript
  local doc = assert(document.parse(buf))
  assert(#doc.sections == 2 and doc.history[1].text == partial and doc.draft.text == "")
  assert(api.nvim_buf_get_lines(buf, doc.history[1].body_start + 1, doc.history[1].body_end, false)[1] == exact_marker)
  message.text = partial .. "\n```\n\n" .. markers[format].user .. "\n\n正文。"
  chat.flush(example)
  doc = assert(document.parse(buf))
  assert(#doc.sections == 2 and doc.history[1].text == message.text)
  if format == "markdown-tags" then
    local ns = api.nvim_get_namespaces().CodexDocumentLabels
    assert(vim.iter(api.nvim_buf_get_extmarks(buf, ns, 0, -1, { details = true })):any(function(mark)
      local text = mark[4].virt_text
      return mark[2] == doc.history[1].row and text and text[1][1] == " #Codex "
    end))
  end
  local draft = "保留这一段草稿"
  edit(example, draft)
  vim.cmd.write()
  for _, target in ipairs({ "markdown", "markdown-tags", "markdown-callouts", format }) do
    vim.b[buf].codex_document_format = target
    vim.cmd.edit({ bang = true })
    local parsed = assert(document.parse(buf))
    assert(document.format(buf) == target)
    assert(#parsed.sections == 2 and parsed.history[1].text == message.text and parsed.draft.text == draft)
    assert(api.nvim_buf_get_lines(buf, 0, 1, false)[1] == markers[target].assistant)
    vim.cmd.write()
  end
end

if inline_activity then
  -- Some providers report a completed tool call even if its process failed.
  local activity = require("codex_workbench.activity")
  local sample = { turn_id = "live" }
  activity.turn(sample, { id = "live", status = "inProgress" })
  activity.item(sample, "live", { id = "cmd", type = "commandExecution", status = "inProgress" })
  assert(vim.list_contains(activity.details(sample, "live").lines, "Command · In progress"))
  activity.item(sample, "live", { id = "cmd", type = "commandExecution", status = "completed",
    command = "check", exitCode = 2, durationMs = 1000, aggregatedOutput = "  reason" })
  activity.item(sample, "live", { id = "failure", type = "commandExecution", status = "failed" })
  activity.turn(sample, { id = "live", status = "failed" })
  local failure = activity.details(sample, "live", true)
  local danger = {}
  for _, mark in ipairs(failure.highlights) do
    if mark.group == "WorkbenchStateDanger" then danger[failure.lines[mark.row]] = true end
  end
  assert(danger["Command · 1s · Exit 2"] and danger["Command · Failed"])
  assert(vim.list_contains(failure.lines, "  reason"))
  vim.cmd.CodexNew()
  local current = assert(chat.current())
  local approve
  vim.ui.select = function(items, opts, cb)
    assert(opts.kind == "codex_approval")
    approve = function() cb(items[2], 2) end
  end
  edit(current, "activity")
  api.nvim_feedkeys(api.nvim_replace_termcodes(":w<CR>", true, false, true), "nx", false)
  expect_activity_tail(current, "Running · smoke test", "Comment")
  expect_activity_tail(current, "Approval needed", "WorkbenchStateAttention")
  assert(not approve, "approval must not steal focus")
  vim.cmd.CodexPending()
  assert(approve)
  assert(chat.status(current) == "Approval needed")
  local draft = "后续草稿\n继续编辑"
  edit(current, draft)
  chat.flush(current)
  expect_activity_tail(current, "Approval needed", "WorkbenchStateAttention")
  approve()
  local summary = "Completed · 42s · Explored 2 · Ran 1 · Edited 1"
  expect_activity_tail(current, summary, "Comment")
  local doc = assert(document.parse(current.transcript))
  assert(doc.history[1].text == "activity" and doc.history[2].text == "## 验证\n\n检查已完成。")
  assert(doc.draft.text == draft and not current.context_dirty)
  vim.cmd.wall()
  local saved = vim.json.decode(vim.fn.readfile(current.document.path)[1])
  assert(not table.concat(saved.lines, "\n"):find(summary, 1, true))
  api.nvim_buf_delete(current.transcript, { force = true })
  current.activity, current.loaded = nil, false
  assert(chat.open(current, api.nvim_get_current_win()))
  local restored, restore_error
  require("codex_workbench.threads").attach(current.root, current.id, function(t, err)
    restored, restore_error = t, err
  end)
  expect(function() return restored or restore_error end)
  assert(restored == current, restore_error)
  expect_activity_tail(current, summary, "Comment")
  assert(body(current) == draft and not vim.bo[current.transcript].modified)
  send("interrupt fixture", current)
  expect_activity_tail(current, "Interrupted", "Comment")
  local earlier = activity_marks(current, summary)
  local history = assert(document.parse(current.transcript)).history
  assert(#earlier == 1 and earlier[1][2] == history[3].row - 1 and not earlier[1][4].virt_lines_above)

  local canvas = api.nvim_get_current_win()
  vim.cmd.normal({ bang = true, args = { "G" } })
  api.nvim_feedkeys("K", "mx", false)
  assert(api.nvim_get_current_win() == canvas)
  local latest = vim.b[current.transcript].lsp_floating_preview
  assert(api.nvim_win_is_valid(latest) and api.nvim_win_get_config(latest).relative ~= "")
  assert(api.nvim_buf_get_lines(api.nvim_win_get_buf(latest), 1, 2, false)[1] == "Interrupted")
  api.nvim_win_set_cursor(canvas, { history[2].body_start + 1, 0 })
  api.nvim_feedkeys("K", "mx", false)
  local hover = vim.b[current.transcript].lsp_floating_preview
  local hover_buf = api.nvim_win_get_buf(hover)
  local choices = table.concat(api.nvim_buf_get_lines(hover_buf, 0, -1, false), "\n")
  assert(hover ~= latest and not api.nvim_win_is_valid(latest) and not vim.bo[hover_buf].modifiable)
  for _, expected in ipairs({ "Search fixture · .", "Read file.lua", "smoke test", "File changes" }) do
    assert(choices:find(expected, 1, true), expected)
  end
  assert(not choices:find("Exit 0", 1, true) and not choices:find(" · Completed", 1, true))
  assert(not choices:find("fixture output", 1, true))
  vim.cmd.CodexActivity()
  assert(api.nvim_get_current_win() == hover)
  vim.cmd.CodexActivity({ bang = true })
  local split = api.nvim_get_current_win()
  local split_buf = api.nvim_get_current_buf()
  assert(split ~= canvas and api.nvim_win_get_config(split).relative == "" and not api.nvim_win_is_valid(hover))
  assert(vim.b[split_buf].workspace_layout_transient and not vim.bo[split_buf].modifiable)
  assert(vim.fn.search("all checks passed", "w") > 0)
  api.nvim_feedkeys("q", "mx", false)
  assert(api.nvim_get_current_win() == canvas and not api.nvim_win_is_valid(split))
  api.nvim_feedkeys("KK", "mx", false)
  assert(api.nvim_get_current_win() ~= canvas and api.nvim_win_get_config(0).relative == "")
  assert(vim.b.workspace_layout_transient and vim.fn.search("all checks passed", "w") > 0)
  api.nvim_feedkeys("q", "mx", false)
  assert(api.nvim_get_current_win() == canvas)
  vim.ui.select = original_select
end

api.nvim_create_autocmd("VimLeave", { once = true, callback = function() vim.fn.delete(project_root, "rf") end })
print("Editable Codex buffer, write, streaming, context rewrite, hunk scope and Workspace smoke test passed")
