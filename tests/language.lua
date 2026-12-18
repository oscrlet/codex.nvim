-- Load pre-English snapshots without touching the original message text.
local api = vim.api
vim.opt.runtimepath:prepend(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h"))
vim.env.XDG_STATE_HOME = vim.fn.tempname()
local document = require("codex_workbench.document")
local function marker(format, id, title)
  if format == "markdown" then return "## " .. title .. " <!-- codex:" .. id .. " -->" end
  if format == "markdown-tags" then return "#codex/" .. id end
  return "> [!CODEX-" .. id:upper() .. "] " .. title
end

local function roundtrip(source, target)
  local buf = api.nvim_create_buf(false, true)
  vim.b[buf].codex_document_format = target
  local t = { root = vim.uv.cwd(), id = source .. target, messages = {}, contexts = {} }
  t.transcript = buf
  document.load(t, buf)
  local path = t.document.path
  local data = { format = source, lines = {}, seen = {}, local_name = "项目 · 草稿",
    contexts = { { path = "目录/文件.lua", excerpt = "print('原文')" } } }
  -- The old draft marker is escaped as message content. The English one
  -- used to be plain text. Neither should introduce a new section.
  local old = marker(source, "draft", "草稿")
  local literal = marker(target, "draft", "Draft")
  local user = "你\n" .. old .. "\n" .. literal
  local reply = "保留原文和代码\n~~~md\n> [!CODEX-DRAFT] 草稿\n~~~"
  local function section(id, role, text, lines)
    data.seen[id] = { row = #data.lines, role = role, text = text }
    vim.list_extend(data.lines, { marker(source, id, role), "" })
    vim.list_extend(data.lines, lines)
    table.insert(data.lines, "")
    table.insert(t.messages, { id = id, role = role, text = text })
  end
  section("user", "你", user, { "你", "\\" .. old, literal })
  section("assistant", "Codex", reply, vim.split(reply, "\n"))
  section("plan", "计划", "计划正文", { "计划正文" })
  section("error", "错误", "原始错误", { "原始错误" })
  data.draft_row = #data.lines
  vim.list_extend(data.lines, { old, "", "未发送的草稿", "", "  结束  " })
  vim.fn.mkdir(vim.fs.dirname(path), "p")
  local original = vim.json.encode(data)
  assert(vim.fn.writefile({ original }, path, "b") == 0)
  for pass = 1, 2 do
    document.load(t, buf)
    if pass == 1 then assert(vim.fn.readfile(path)[1] == original, "load wrote to the snapshot") end
    local parsed = assert(document.render(t, buf, {}, false))
    assert(#parsed.sections == 5 and not document.different(t, parsed))
    assert(parsed.history[1].text == user and parsed.history[2].text == reply)
    assert(parsed.sections[3].text == "计划正文" and parsed.sections[4].text == "原始错误")
    assert(parsed.draft.text == "未发送的草稿\n\n  结束  ")
    assert(t.local_name == data.local_name and vim.deep_equal(t.contexts, data.contexts))
    for i, id in ipairs({ "user", "assistant", "plan", "error", "draft" }) do
      local label = ({ "You", "Codex", "Plan", "Error", "Draft" })[i]
      local at = parsed.sections[i].row
      assert(api.nvim_buf_get_lines(buf, at, at + 1, false)[1] == marker(target, id, label))
      assert(document.callouts["codex_" .. id].rendered:find(label, 1, true))
    end
    if pass == 1 then assert(document.save(t)) end
  end
  api.nvim_buf_delete(buf, { force = true })
end

for _, old in ipairs({ "markdown", "markdown-callouts" }) do
  for _, new in ipairs({ "markdown", "markdown-callouts", "markdown-tags" }) do roundtrip(old, new) end
end
print("PASS: English labels, legacy snapshots, original messages and drafts")
