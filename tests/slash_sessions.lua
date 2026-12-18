-- Real document/write, routing and metadata paths, no Codex process.
-- TMPDIR=/var/tmp nvim --headless -u NONE -i NONE -l tests/slash_sessions.lua
local api = vim.api
dofile(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h") .. "/runtime.lua")
local base = vim.fn.tempname()
local root, other = base .. "/A", base .. "/B"
vim.fn.mkdir(root, "p")
vim.fn.mkdir(other, "p")
vim.env.XDG_STATE_HOME = base .. "/state"
vim.env.CODEX_HOME = base .. "/codex"
vim.cmd.tcd(root)
local provider, client, picker, prompt
local calls, notices = {}, {}
vim.notify = function(message) notices[#notices + 1] = message end
vim.ui.select = function(items, opts, cb)
  assert(not picker)
  picker = { items = items, opts = opts, cb = cb }
end
vim.ui.input = function(opts, cb) prompt = { default = opts.default, cb = cb } end
package.loaded.workspace = {}
package.loaded["workspace.scope"] = { session_roots = function() return { root, other } end }
package.loaded["workspace.session"] = { current = function() return "fixture" end }
package.loaded["workbench.documents"] = {
  is_canvas = function() return true end, observe = function() end,
  register_provider = function(_, spec) provider = spec end,
}
package.loaded.router = { register_subtree = function() end, register_source = function() end }
package.loaded["codex_workbench.rpc"] = { new = function(opts)
  client = opts
  return { stop = function() end, request = function(method, params, cb)
    calls[#calls + 1] = { method = method, params = params, reply = cb }
  end }
end }

local plugin = require("codex_workbench")
local chat = require("codex_workbench.chat")
local document = require("codex_workbench.document")
local scope = require("codex_workbench.scope")
local threads = require("codex_workbench.threads")
local catalog = require("codex_workbench.catalog")
plugin.setup({ role_callouts = true, command = { base .. "/unavailable" } })
local function sync()
  local done = false
  vim.schedule(function() done = true end)
  assert(vim.wait(500, function() return done end))
end
local function take(method)
  local request = table.remove(calls, 1)
  assert(request and request.method == method, method .. " expected, got " .. vim.inspect(request or notices))
  return request
end
local function body(t) return assert(document.parse(t.transcript)).draft.text end
local function edit(t, text)
  document.set_draft(t.transcript, assert(document.parse(t.transcript)), text)
end
local function submit(text)
  edit(assert(chat.current()), text)
  vim.cmd.CodexSend()
  sync()
end
local function choose(index)
  local menu = assert(picker, vim.inspect(notices))
  picker = nil
  menu.cb(index and assert(menu.items[index]), index)
  sync()
end
local function meta(id, name) return { id = id, cwd = root, name = name or "同名" } end
local function named(id, name)
  client.on_message("thread/name/updated", { threadId = id, threadName = name })
end
local function saved()
  api.nvim_exec_autocmds("User", { pattern = "WorkspaceSessionSaved", data = { name = "fixture" } })
end
local function record(id)
  for _, item in ipairs(provider.items({ canvas = api.nvim_get_current_win() })) do
    if item.thread_id == id then return item end
  end
end

assert(plugin.new())
local t = chat.current()
submit("/rename 草稿 A")
assert(not t.id and t.local_name == "草稿 A" and #calls == 0 and body(t) == "")
saved()
local key, title = scope.draft_key("fixture", root)
assert(key == t.draft_key and title == t.local_name and record(nil).name == "Codex · 草稿 A")
vim.cmd.edit({ bang = true })
assert(t.local_name == "草稿 A")
submit("first")
take("thread/start").reply({ thread = meta("a1") })
local initial = take("thread/name/set")
assert(vim.deep_equal(initial.params, { threadId = "a1", name = "草稿 A" }))
local sent = take("turn/start")
initial.reply({})
named("a1", "草稿 A")
sent.reply({ turn = { id = "one" } })
client.on_message("turn/completed", { threadId = "a1", turn = { id = "one", status = "completed" } })
chat.flush(t)
assert(not t.local_name and t.id == "a1" and t.meta.name == "草稿 A" and #t.turns == 1 and body(t) == "")
saved()
assert(not scope.draft_key("fixture", root))
local uri = api.nvim_buf_get_name(t.transcript)
submit("/rename")
assert(prompt.default == "草稿 A")
prompt.cb(nil)
sync()
assert(#calls == 0 and body(t) == "/rename")
submit("/rename")
prompt.cb("   ")
sync()
assert(#calls == 0 and body(t) == "/rename")

-- Race an old history page, a duplicate event and a focus switch.
scope.update_opened("fixture", { [root] = { hidden = { name = "旧", has_draft = true } } })
catalog.discover(t)
local stale = take("thread/list")
named("hidden", "隐藏")
submit("/rename 项目 A")
local rename = take("thread/name/set")
assert(rename.params.name == "项目 A" and rename.params.threadId == "a1")
local draft = assert(plugin.new()) and chat.current()
edit(draft, "don't replace")
named("a1", "项目 A")
named("a1", "项目 A")
stale.reply({ data = { meta("a1"), meta("hidden") } })
rename.reply({})
assert(chat.current() == draft and body(draft) == "don't replace" and body(t) == "")
assert(t.meta.name == "项目 A" and t.id == "a1" and #t.turns == 1 and api.nvim_buf_get_name(t.transcript) == uri)
assert(record("a1").name == "Codex · 项目 A" and record("hidden").name == "Codex · 隐藏")
assert(record("hidden").draft and not threads.lookup(root, "hidden"))
assert(scope.opened("fixture", root).a1.name == "项目 A")
assert(scope.opened("fixture", root).hidden.name == "隐藏")
local function show(thread)
  chat.open(thread, api.nvim_get_current_win())
  sync()
end
show(t)
submit("/rename 拒绝")
take("thread/name/set").reply(nil, "no")
assert(t.meta.name == "项目 A" and body(t) == "/rename 拒绝")
submit("/rename 回读")
take("thread/name/set").reply(nil, "timeout", { written = true, kind = "timeout" })
local read = take("thread/read")
assert(read.params.threadId == "a1" and read.params.includeTurns == false)
read.reply({ thread = meta("a1", "回读") })
assert(t.meta.name == "回读" and body(t) == "")
submit("/rename 未确认")
take("thread/name/set").reply(nil, "timeout", { written = true, kind = "timeout" })
take("thread/read").reply({ thread = meta("wrong", "未确认") })
assert(t.meta.name == "回读" and body(t) == "/rename 未确认")

submit("/resume")
take("thread/list").reply(nil, "offline")
assert(body(t) == "/resume" and not picker)
submit("/resume --all --created 同名")
local history = take("thread/list")
assert(vim.deep_equal(history.params.cwd, { root, other }) and history.params.sortKey == "created_at")
assert(history.params.searchTerm == "同名" and not history.params.archived)
history.reply({ data = { meta("a2"), { id = "outside", cwd = base } }, nextCursor = "next" })
assert(picker.items[1].id == "a2" and picker.items[2].next_page == "next")
choose(2)
local page = take("thread/list")
assert(page.params.cursor == "next" and page.params.searchTerm == "同名")
page.reply({ data = {} })
assert(picker.items[1].previous)
choose(1)
local first = take("thread/list")
assert(not first.params.cursor)
first.reply({ data = { meta("a2") } })
choose(nil)
assert(body(t) == "/resume --all --created 同名" and not threads.lookup(root, "a2"))
submit("/resume --preview")
take("thread/list").reply({ data = { meta("a2") } })
choose(1)
local preview = take("thread/turns/list")
assert(preview.params.threadId == "a2" and preview.params.limit == 3)
preview.reply({ data = { { items = { { type = "agentMessage", text = "preview" } } } } })
assert(not threads.lookup(root, "a2") and body(t) == "")
show(t)
submit("/resume")
take("thread/list").reply({ data = { meta("a2") } })
choose(1)
take("thread/resume").reply(nil, "already has an active writer")
assert(chat.current() == t and body(t) == "/resume")
submit("/fork")
take("thread/fork").reply({ thread = { id = "wrong", cwd = other } })
assert(chat.current() == t and body(t) == "/fork" and not threads.lookup(other, "wrong"))
submit("/fork")
local fork = take("thread/fork")
assert(fork.params.threadId == t.id and fork.params.cwd == t.root and fork.params.deferGoalContinuation)
fork.reply({ thread = meta("fork") })
local function hydrate()
  local request = take("thread/resume")
  assert(request.params.threadId == "fork")
  request.reply({ thread = meta("fork") })
  take("thread/turns/list").reply({ data = {} })
  sync()
end
hydrate()
local branch = chat.current()
assert(branch.id == "fork" and t.id == "a1" and #t.turns == 1 and body(t) == "")
saved()
submit("/archive")
choose(nil)
assert(#calls == 0 and body(branch) == "/archive")
submit("/archive")
choose(2)
take("thread/archive").reply({})
assert(branch.retired and chat.current() == draft and body(draft) == "don't replace" and not record("fork"))
assert(scope.binding("fixture", root) ~= "fork" and not scope.opened("fixture", root).fork)
show(t)
submit("/resume --archived")
local archived = take("thread/list")
assert(archived.params.archived)
archived.reply({ data = { meta("fork") } })
choose(1)
choose(2)
take("thread/unarchive").reply({ thread = meta("fork") })
hydrate()
assert(chat.current() == branch and not branch.retired and body(t) == "")
saved()
branch.busy = true
submit("/delete")
branch.busy = false
assert(not picker and #calls == 0)
branch.contexts = { { row = 1 } }
submit("/delete")
branch.contexts = {}
assert(not picker and #calls == 0)
submit("/delete")
assert(picker.opts.prompt:find("fork", 1, true))
choose(nil)
assert(#calls == 0 and body(branch) == "/delete")
submit("/delete")
choose(2)
local deletion = take("thread/delete")
assert(vim.deep_equal(deletion.params, { threadId = "fork" }))
deletion.reply(nil, "refused")
assert(not branch.retired and body(branch) == "/delete" and record("fork"))
submit("/delete")
choose(2)
take("thread/delete").reply({})
assert(branch.retired == "delete" and not record("fork") and record("a1") and record("hidden"))
assert(chat.current() == draft and body(draft) == "don't replace" and vim.uv.fs_stat(branch.document.path))
api.nvim_set_current_buf(branch.transcript)
sync()
saved()
assert(not record("fork") and not scope.opened("fixture", root).fork and scope.binding("fixture", root) ~= "fork")
for _, command in ipairs({ "/new", "/clear" }) do
  show(t)
  submit(command)
  assert(chat.current() == draft and body(draft) == "don't replace" and body(t) == "" and #t.turns == 1)
end
assert(#calls == 0)
vim.fn.delete(base, "rf")
print("PASS: slash_sessions")
