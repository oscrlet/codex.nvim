-- nvim --headless -u NONE -i NONE -l tests/slash_display.lua
-- Real Neovim options, mappings and statusline. Replace daemon and CLI launches.
dofile(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h") .. "/runtime.lua")
local api, commands = vim.api, {}
for _, item in ipairs(require("codex_workbench.slash.display")) do commands[item.label] = item.run end
local t = { root = "/project/example", id = "thread-12345678", model = "model-a", effort = "high",
  token_usage = { total = { totalTokens = 12345 }, last = { totalTokens = 7200 }, modelContextWindow = 256000 }, meter = { week = { remaining = 76 } } }
local buf, win = api.nvim_get_current_buf(), api.nvim_get_current_win()
local progress = require("codex_workbench.progress")
progress.setup(api.nvim_create_augroup("CodexDisplayTest", {}), function() return t end)
assert(vim.wait(100, function() return progress.title():find("12345678") end))
require("codex_workbench.threads").setup({ executable = vim.v.progpath }, function() end)
local system_calls, command = 0, nil
vim.system = function(argv, opts, callback)
  assert(opts.cwd == t.root and opts.timeout)
  command = argv
  system_calls = system_calls + 1
  callback({ code = 0, stdout = '{"cliVersion":"0.1","daemonVersion":null,"sensitive":"SECRET"}' })
end
vim.notify = function() end
package.loaded.workbench = { toggle_theme = function()
  vim.o.background = vim.o.background == "light" and "dark" or "light"
  return true
end }
local function run(name, choices, text, ok, arg, request)
  local c = { thread = t, buf = buf, win = win }
  c.current = function() return not c.stale end
  c.done = function() assert(not c.error and not c.executed); c.executed = true end
  c.fail = function(reason) assert(not c.executed); c.error = reason end
  c.report = function(_, lines) c.lines = table.concat(lines, "\n"); c.done() end
  c.replace = function(value) c.replaced = value end
  c.select = function(items, _, choose)
    assert(not vim.inspect(items):find("SECRET", 1, true))
    local i = table.remove(choices, 1)
    if i then choose(assert(items[i], name), i) end
  end
  c.input = function(_, choose) if text then choose(text) end end
  c.confirm = function(prompt, confirm) c.question = prompt; if ok then confirm() end end
  c.native = function(cmd, detail) c.native_name, c.detail = cmd, detail end
  c.request = request
  commands[name](c, arg or "")
  return c
end

local title, enabled = vim.o.titlestring, vim.o.title
assert(run("/title", { 1 }).executed and vim.o.title)
assert(api.nvim_eval_statusline(vim.o.titlestring, {}).str:find("example · 12345678"))
assert(run("/title", { 2 }).executed and vim.o.titlestring:find("%%t"))
assert(run("/title", { 3 }).executed and vim.o.title == enabled and vim.o.titlestring == title)
local function fields() return progress.snapshot(win, buf) end
local default = { model = "model-a", effort = "high", weekly = 76, used = 7200, limit = 256000 }
assert(vim.deep_equal(fields(), default))
for i, key in ipairs({ "model", "effort", "used" }) do
  assert(run("/statusline", { i }).executed and not fields()[key])
end
assert(run("/statusline", { 6 }).executed and vim.tbl_isempty(fields()))
assert(run("/statusline", { 5 }).executed and fields().thread == "12345678")
assert(run("/statusline", { 6 }).executed and fields().weekly == 76)
assert(run("/statusline", { 7 }).executed and fields().tokens == 12345)
assert(run("/statusline", { 9 }).executed and vim.deep_equal(fields(), default))
assert(not progress.snapshot(win, buf + 1))
t.token_usage.last.totalTokens = 0
assert(fields().used == 0)
t.token_usage.last = vim.NIL
assert(not fields().used and not fields().limit)
t.token_usage.last, t.token_usage.modelContextWindow = { totalTokens = 999 }, vim.NIL
assert(not fields().used and not fields().limit)
assert(run("/theme", { 2 }).executed and vim.o.background == "light")
assert(run("/theme", { 1 }).executed and vim.o.background == "dark")

local lhs = "<F10>"
assert(run("/keymap", { 1 }).lines:find(":write"))
assert(run("/keymap", { 2, 1 }, lhs).question and vim.fn.maparg(lhs, "n") == "")
assert(run("/keymap", { 2, 1 }, lhs, true).executed and vim.fn.maparg(lhs, "n"):find("write"))
assert(run("/keymap", { 2, 1 }, lhs, true).error)
assert(run("/keymap", { 4, 1 }).executed and vim.fn.maparg(lhs, "n") == "")
assert(run("/vim", { 1 }).executed and run("/vim", { 2 }).replaced == "")
assert(run("/vim", { 3 }).native_name == "/vim")
for _, label in ipairs({ "/voice", "/pets", "/tui" }) do
  local c = run(label)
  assert(c.native_name == label and c.detail and not c.executed)
end

local writes = 0
local function voice_request(method, params, cb)
  if method == "account/voiceSettings/read" then
    return cb({ selected = "a", voices = {
      { voice = "a", name = "Alpha", accent = vim.NIL }, { voice = "b", name = "Beta", previewUrl = "SECRET" },
    } })
  end
  assert(method == "account/voiceSettings/write" and vim.deep_equal(params, { voice = "b" }))
  writes = writes + 1
  cb({})
end
assert(run("/voice", {}, nil, false, "unknown").error)
assert(run("/voice", { 1 }, nil, true, "settings", voice_request).executed and writes == 0)
assert(run("/voice", { 2 }, nil, false, "settings", voice_request).question and writes == 0)
assert(run("/voice", { 2 }, nil, true, "settings", voice_request).executed and writes == 1)
assert(run("/daemon", { 4 }).question and system_calls == 0)
local c = run("/daemon", { 1 })
assert(vim.wait(100, function() return c.executed end))
assert(c.lines:find("0.1") and not c.lines:find("SECRET"))
local restart = run("/daemon", { 3 }, nil, true)
assert(vim.wait(100, function() return restart.executed end))
assert(system_calls == 2 and vim.deep_equal(command, { vim.v.progpath, "app-server", "daemon", "restart" }))
print("slash display · 9 commands, native boundaries, reversible options and keymaps OK")
